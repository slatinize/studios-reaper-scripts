-- @description StudiOS FX Linker — Background Engine
-- @author Ruslan Slatin
-- @version 1.3
-- @changelog
--   v1.3 - Renamed to StudiOS FX Linker (with backward-compatible read from legacy project state).
--   v1.2 - Support per-group pause state (backward-compatible ProjExtState key 'p<i>').
--   v1.1 - Preserve REAPER's "Last Touched FX Parameter" across slave syncs:
--          (1) Added PARAM_EPS (1e-5) float tolerance in syncParams() so plugins with tiny
--              floating-point/meter drift stop firing TrackFX_SetParamNormalized every frame.
--          (2) Snapshot GetTouchedOrFocusedFX(0) before processLinks() and restore it whenever
--              a slave parameter write stole Last Touched FX, so pressing 'A' (41142: Show/hide
--              envelope for last touched FX parameter) always opens the envelope on the track
--              and parameter the user actually touched.
-- @about
--   Headless background engine for StudiOS FX Linker. Runs a defer loop that keeps every
--   group's slaves in sync with its master (FX chain + parameters + optional automation).
--   Reads the group data written by the UI (StudiOS_FX_Linker.lua) from the project.
-- @noindex

------------------------------------------------------------------------
-- Single-instance guard (heartbeat is refreshed every frame by the running engine)
------------------------------------------------------------------------
local HB_SECTION, HB_KEY = 'StudiOS_FX_Linker', 'engine_hb'
local existing = tonumber(reaper.GetExtState(HB_SECTION, HB_KEY))
if existing and (reaper.time_precise() - existing) < 3 then
  return -- another engine instance is already running
end

------------------------------------------------------------------------
-- Constants & state
------------------------------------------------------------------------
local SECTION = 'StudiOS_FX_Linker'
local LEGACY_SECTION = 'Slatin_FX_Linker'
local MODE_PARAMS, MODE_ADD, MODE_MIRROR = 1, 2, 3

local groups = {}
local lastProj = nil
local lastVer = nil

local lastAutoStateCount = -1
local lastAutoSyncTime = 0
local AUTO_INTERVAL = 0.4

local function valid(t)
  return reaper.ValidatePtr(t, 'MediaTrack*')
end

------------------------------------------------------------------------
-- Read the group data written by the UI
------------------------------------------------------------------------
local function buildGuidMap()
  local map = {}
  for i = 0, reaper.CountTracks(0) - 1 do
    local t = reaper.GetTrack(0, i)
    map[reaper.GetTrackGUID(t)] = t
  end
  return map
end

local function loadGroups()
  groups = {}
  local sec = SECTION
  local _, nStr = reaper.GetProjExtState(0, sec, 'nGroups')
  local n = tonumber(nStr) or 0
  if n == 0 then
    local _, legStr = reaper.GetProjExtState(0, LEGACY_SECTION, 'nGroups')
    local ln = tonumber(legStr) or 0
    if ln > 0 then sec = LEGACY_SECTION; n = ln else return end
  end
  local map = buildGuidMap()
  for i = 1, n do
    local _, s = reaper.GetProjExtState(0, sec, tostring(i))
    if s ~= '' then
      local parts = {}
      for field in (s .. '\31'):gmatch('(.-)\31') do parts[#parts + 1] = field end
      local master = map[parts[2] or '']
      if master then
        local _, pStr = reaper.GetProjExtState(0, sec, 'p' .. tostring(i))
        local g = {
          master = master,
          slaves = {},
          mode = tonumber(parts[3]) or MODE_MIRROR,
          auto = (parts[4] == '1'),
          paused = (pStr == '1'),
        }
        for j = 5, #parts do
          local sl = map[parts[j]]
          if sl then g.slaves[#g.slaves + 1] = sl end
        end
        if #g.slaves > 0 then groups[#groups + 1] = g end
      end
    end
  end
end

------------------------------------------------------------------------
-- FX engine
------------------------------------------------------------------------
local function applyChainAdd(master, slave)
  local slaveCounts = {}
  for i = 0, reaper.TrackFX_GetCount(slave) - 1 do
    local _, nm = reaper.TrackFX_GetFXName(slave, i)
    slaveCounts[nm] = (slaveCounts[nm] or 0) + 1
  end
  local seen = {}
  for i = 0, reaper.TrackFX_GetCount(master) - 1 do
    local _, nm = reaper.TrackFX_GetFXName(master, i)
    local occ = seen[nm] or 0
    seen[nm] = occ + 1
    if (slaveCounts[nm] or 0) <= occ then
      local dest = reaper.TrackFX_GetCount(slave)
      reaper.TrackFX_CopyToTrack(master, i, slave, dest, false)
      local _, cn = reaper.TrackFX_GetFXName(slave, dest)
      if cn ~= nm then
        reaper.TrackFX_Delete(slave, dest)
      else
        slaveCounts[nm] = (slaveCounts[nm] or 0) + 1
      end
    end
  end
end

local function applyChainMirror(master, slave)
  local mc = reaper.TrackFX_GetCount(master)
  for i = 0, mc - 1 do
    local _, mn = reaper.TrackFX_GetFXName(master, i)
    local match = false
    if i < reaper.TrackFX_GetCount(slave) then
      local _, sn = reaper.TrackFX_GetFXName(slave, i)
      match = (sn == mn)
    end
    if not match then
      reaper.TrackFX_CopyToTrack(master, i, slave, i, false)
    end
  end
  while reaper.TrackFX_GetCount(slave) > mc do
    reaper.TrackFX_Delete(slave, reaper.TrackFX_GetCount(slave) - 1)
  end
end

local PARAM_EPS = 1e-5 -- ignore tiny floating-point / meter jitter between master and slave

-- Capture REAPER's current "Last Touched FX Parameter" (supports both track FX and take FX).
local function captureLastTouched()
  if reaper.GetTouchedOrFocusedFX then
    local ok, trIdx, itemIdx, takeIdx, fxIdx, parm = reaper.GetTouchedOrFocusedFX(0)
    if ok then
      return { trIdx = trIdx, itemIdx = itemIdx, takeIdx = takeIdx, fxIdx = fxIdx, parm = parm }
    end
    return nil
  end
  local ok, trNum, fxNum, parm = reaper.GetLastTouchedFX()
  if ok then
    return { trIdx = trNum - 1, itemIdx = -1, takeIdx = -1, fxIdx = fxNum, parm = parm }
  end
  return nil
end

local function sameLastTouched(a, b)
  if a == nil and b == nil then return true end
  if a == nil or b == nil then return false end
  return a.trIdx == b.trIdx and a.itemIdx == b.itemIdx and a.takeIdx == b.takeIdx
     and a.fxIdx == b.fxIdx and a.parm == b.parm
end

-- Re-touch the original FX parameter with its own current value so REAPER's
-- "Last Touched FX Parameter" (used by action 41142 / key 'A') stays on the
-- parameter the user actually touched instead of the slave we just synced.
local function restoreLastTouched(snap)
  if not snap then return end
  local cur = captureLastTouched()
  if sameLastTouched(snap, cur) then return end

  local tr = (snap.trIdx == -1) and reaper.GetMasterTrack(0) or reaper.GetTrack(0, snap.trIdx)
  if not tr or not valid(tr) then return end

  if snap.itemIdx >= 0 then
    local item = reaper.GetTrackMediaItem(tr, snap.itemIdx)
    local take = item and reaper.GetMediaItemTake(item, snap.takeIdx)
    if take then
      local val = reaper.TakeFX_GetParamNormalized(take, snap.fxIdx, snap.parm)
      if val ~= nil then
        reaper.TakeFX_SetParamNormalized(take, snap.fxIdx, snap.parm, val)
      end
    end
  else
    local val = reaper.TrackFX_GetParamNormalized(tr, snap.fxIdx, snap.parm)
    if val ~= nil then
      reaper.TrackFX_SetParamNormalized(tr, snap.fxIdx, snap.parm, val)
    end
  end
end

local function indexTrackFX(track)
  local byName = {}
  local count = reaper.TrackFX_GetCount(track)
  for slot = 0, count - 1 do
    local _, fxName = reaper.TrackFX_GetFXName(track, slot)
    local slots = byName[fxName]
    if not slots then
      slots = {}
      byName[fxName] = slots
    end
    slots[#slots + 1] = slot
  end
  return byName
end

local function forEachMatchedFX(leader, follower, fn)
  local leaderSlots = indexTrackFX(leader)
  local followerSlots = indexTrackFX(follower)
  for fxName, lSlots in pairs(leaderSlots) do
    local fSlots = followerSlots[fxName]
    if fSlots then
      local pairCount = math.min(#lSlots, #fSlots)
      for idx = 1, pairCount do
        fn(lSlots[idx], fSlots[idx])
      end
    end
  end
end

local function syncParams(leader, follower)
  local wrote = false
  forEachMatchedFX(leader, follower, function(lSlot, fSlot)
    local numParams = reaper.TrackFX_GetNumParams(leader, lSlot)
    for param = 0, numParams - 1 do
      local srcVal = reaper.TrackFX_GetParamNormalized(leader, lSlot, param)
      local dstVal = reaper.TrackFX_GetParamNormalized(follower, fSlot, param)
      if math.abs(srcVal - dstVal) > PARAM_EPS then
        reaper.TrackFX_SetParamNormalized(follower, fSlot, param, srcVal)
        wrote = true
      end
    end
  end)
  return wrote
end

local function clearFollowerEnvelope(env)
  reaper.DeleteEnvelopePointRange(env, -(2 ^ 30), 2 ^ 30)
  reaper.Envelope_SortPoints(env)
  local ok, chunk = reaper.GetEnvelopeStateChunk(env, '', false)
  if ok then
    local nc, n = chunk:gsub('ACT %d+', 'ACT 0')
    if n > 0 then reaper.SetEnvelopeStateChunk(env, nc, false) end
  end
end

local function syncEnvelopes(leader, follower)
  forEachMatchedFX(leader, follower, function(lSlot, fSlot)
    local numParams = reaper.TrackFX_GetNumParams(leader, lSlot)
    for param = 0, numParams - 1 do
      local srcEnv = reaper.GetFXEnvelope(leader, lSlot, param, false)
      if srcEnv and reaper.CountEnvelopePoints(srcEnv) > 0 then
        local ok, chunk = reaper.GetEnvelopeStateChunk(srcEnv, '', false)
        if ok then
          local dstEnv = reaper.GetFXEnvelope(follower, fSlot, param, true)
          if dstEnv then reaper.SetEnvelopeStateChunk(dstEnv, chunk, false) end
        end
      else
        local dstEnv = reaper.GetFXEnvelope(follower, fSlot, param, false)
        if dstEnv and reaper.CountEnvelopePoints(dstEnv) > 0 then clearFollowerEnvelope(dstEnv) end
      end
    end
  end)
end

------------------------------------------------------------------------
-- Per-frame processing
------------------------------------------------------------------------
local function processLinks()
  if #groups == 0 then return end
  local lastTouchedBefore = captureLastTouched()
  local wroteAnySlave = false

  for _, g in ipairs(groups) do
    if not g.paused and valid(g.master) then
      for _, s in ipairs(g.slaves) do
        if valid(s) then
          if g.mode == MODE_ADD then
            applyChainAdd(g.master, s)
          elseif g.mode == MODE_MIRROR then
            applyChainMirror(g.master, s)
          end
          if syncParams(g.master, s) then
            wroteAnySlave = true
          end
        end
      end
    end
  end

  if wroteAnySlave and lastTouchedBefore then
    restoreLastTouched(lastTouchedBefore)
  end
end

local function anyAuto()
  for _, g in ipairs(groups) do if g.auto and not g.paused then return true end end
  return false
end

local function checkAutomation()
  if not anyAuto() then return end
  local count = reaper.GetProjectStateChangeCount(0)
  if count == lastAutoStateCount then return end
  local now = reaper.time_precise()
  if now - lastAutoSyncTime < AUTO_INTERVAL then return end
  for _, g in ipairs(groups) do
    if g.auto and not g.paused and valid(g.master) then
      for _, s in ipairs(g.slaves) do
        if valid(s) then syncEnvelopes(g.master, s) end
      end
    end
  end
  lastAutoSyncTime = reaper.time_precise()
  lastAutoStateCount = reaper.GetProjectStateChangeCount(0)
end

local function reloadIfChanged()
  local p = reaper.EnumProjects(-1)
  local _, ver = reaper.GetProjExtState(0, SECTION, 'ver')
  if p ~= lastProj or ver ~= lastVer then
    loadGroups()
    lastProj, lastVer = p, ver
    lastAutoStateCount = -1 -- force an automation pass after any edit
  end
end

------------------------------------------------------------------------
-- Toolbar toggle state + main loop
------------------------------------------------------------------------
local _, _, sectionID, cmdID = reaper.get_action_context()
reaper.SetToggleCommandState(sectionID, cmdID, 1)
reaper.RefreshToolbar2(sectionID, cmdID)

reaper.atexit(function()
  reaper.DeleteExtState(HB_SECTION, HB_KEY, false)
  reaper.SetToggleCommandState(sectionID, cmdID, 0)
  reaper.RefreshToolbar2(sectionID, cmdID)
end)

local function loop()
  reaper.SetExtState(HB_SECTION, HB_KEY, tostring(reaper.time_precise()), false)
  reloadIfChanged()
  processLinks()
  checkAutomation()
  reaper.defer(loop)
end

reloadIfChanged()
reaper.defer(loop)
