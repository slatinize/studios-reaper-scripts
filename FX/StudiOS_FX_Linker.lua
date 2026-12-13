-- @description StudiOS FX Linker
-- @author Ruslan Slatin
-- @version 2.2
-- @changelog
--   v2.2 - Renamed to StudiOS FX Linker; restored Knobs Only mode with smart 3-way auto-detection
--          + smart Auto (FX automation envelope sync auto-ON for clean Mirror groups)
--          + updated hoverable info tooltip.
--   v2.1 - Smart auto-mode + StudiOS orange-outlined CTA
--   v2.0 - StudiOS UI redesign + UI/UX Pro Max polish
-- @about
--   StudiOS FX Linker — link a master track's FX to one or more follower tracks,
--   organised into independent groups, each with its own mode (Mirror / Keep FX / Knobs Only),
--   pause state, and live automation sync. Designed for StudiOS.
-- @provides
--   [main] .
--   [main] StudiOS_FX_Linker_Autostart.lua
--   StudiOS_FX_Linker_Engine.lua
--   studios-logo.png
--   StudiOS_FX_Linker_Manual.pdf
-- @link https://studios.audio

------------------------------------------------------------------------
-- Requirements
------------------------------------------------------------------------
if not reaper.ImGui_GetBuiltinPath then
  reaper.ShowMessageBox(
    'This script requires ReaImGui.\n\n' ..
    'Install it via ReaPack:\n' ..
    'Extensions > ReaPack > Browse packages >\n' ..
    '"ReaImGui: ReaScript binding for Dear ImGui".',
    'StudiOS FX Linker', 0)
  return
end

package.path = reaper.ImGui_GetBuiltinPath() .. '/?.lua;' .. package.path
local ImGui = require('imgui')('0.9')

------------------------------------------------------------------------
-- Paths & StudiOS Theme Tokens (dark mode >= 4.5:1 text contrast)
------------------------------------------------------------------------
local SCRIPT_DIR   = ({ reaper.get_action_context() })[2]:match('^(.*)[/\\]') or ''
local ENGINE_PATH  = SCRIPT_DIR .. '/StudiOS_FX_Linker_Engine.lua'
local LOGO_PNG     = SCRIPT_DIR .. '/studios-logo.png'
local FONT_REG_TTF = SCRIPT_DIR .. '/Satoshi-Regular.ttf'
local FONT_MED_TTF = SCRIPT_DIR .. '/Satoshi-Medium.ttf'

local COL_BG0        = 0x121214FF
local COL_PANEL      = 0x1A1A1EFF
local COL_PANEL_DIM  = 0x16161AFF
local COL_CARD       = 0x242429FF
local COL_CARD_HOV   = 0x2E2E35FF
local COL_LINE       = 0x2E2E35FF
local COL_HI         = 0xF9F9F9FF
local COL_HI_HOV     = 0xE6E6EAFF
local COL_MID        = 0x94949EFF -- >= 5.5:1 on #1A1A1E
local COL_ORANGE     = 0xF2603EFF -- StudiOS brand mark & primary outline
local COL_ORANGE_BG  = 0x1F1816FF -- subtle warm dark surface for CTA
local COL_ORANGE_HOV = 0x2B1E1AFF -- CTA hover
local COL_ORANGE_ACT = 0x36241EFF -- CTA active
local COL_GREEN      = 0x42BA6AFF -- Engine running / active
local COL_YELLOW     = 0xF0C265FF -- Paused / Auto active / Add preserve hint
local COL_RED        = 0xFF737BFF -- Engine stopped / delete confirm
local COL_RED_BG     = 0x3D1E22FF
local COL_RED_HOV    = 0x52252BFF
local COL_YEL_BG     = 0x332A18FF
local COL_YEL_HOV    = 0x44371EFF
local COL_TRANSP     = 0x00000000

------------------------------------------------------------------------
-- Constants & State
------------------------------------------------------------------------
local SECTION = 'StudiOS_FX_Linker'
local LEGACY_SECTION = 'Slatin_FX_Linker'
local HB_SECTION, HB_KEY = 'StudiOS_FX_Linker', 'engine_hb'

local MODE_PARAMS, MODE_ADD, MODE_MIRROR = 1, 2, 3

local groups = {}
local curProj = reaper.EnumProjects(-1)
local needSave = false

-- Pending actions (executed safely outside ImGui frame)
local actLinkNew = false
local actAddToGroup = nil      -- group index
local actRemoveGroup = nil     -- group index
local actRemoveSlave = nil     -- { gi, si }
local actPromoteSlave = nil    -- { gi, si }

-- 2-step inline delete confirmation: { gi = index, expires = time_precise }
local confirmDel = nil

-- Brief status toast: { text = "...", col = COL_HI, expires = time_precise }
local toast = nil

local TT = {
  info    = 'StudiOS FX Linker v2.2\n\n' ..
            'HOW IT WORKS\n' ..
            '• Topmost selected track in REAPER becomes Master; the rest follow.\n' ..
            '• Mode is auto-picked on link based on existing FX (hover any button for details).\n' ..
            '• Click any track name to select & scroll to it in REAPER.\n' ..
            '• Groups save automatically inside your .RPP project.\n' ..
            '• The background Engine keeps syncing even when this window is closed.\n\n' ..
            'Built by Ruslan Slatin · StudiOS',
  engine  = 'Background sync engine.\nKeeps syncing your linked tracks even after you close this window.',
  link    = 'Create a new group from selected tracks (top track = Master).\nAuto-picks Mirror, Keep FX, or Knobs Only based on existing FX on the tracks.',
  mirror  = 'MIRROR — exact 1:1 chain sync.\nCopies plugins, matches exact slot order, and removes extra FX on followers.',
  add     = 'KEEP FX — safe sync, keeps follower-only FX.\nCopies new Master plugins to followers and syncs knobs without deleting anything.',
  params  = 'KNOBS ONLY — knob-follow on shared plugins.\nSyncs knobs for plugins already on both tracks. Never copies Master-only FX or deletes follower FX.',
  auto    = 'AUTO — live FX automation envelope sync.\nCopies drawn FX automation lanes/curves from Master onto followers (overwrites follower automation).',
  pause   = 'Temporarily pause syncing for this group without deleting it.',
  delgrp  = 'Delete this group (click twice to confirm).',
  promote = 'Make this track the Master of the group (swaps with current Master).',
  unlink  = 'Remove this follower track from the group.',
  focus   = 'Click to select and scroll to this track in REAPER.',
  addsel  = 'Add currently selected REAPER tracks as followers in this group.',
}

------------------------------------------------------------------------
-- ImGui Context, Fonts & Logo
------------------------------------------------------------------------
local ctx = ImGui.CreateContext('StudiOS FX Linker')
local font_reg, font_med, font_title, font_sm, logo_img = nil, nil, nil, nil, nil

local function initAssets()
  local create_font = ImGui.CreateFontFromFile or ImGui.CreateFont
  if create_font then
    local f1 = io.open(FONT_REG_TTF, 'r')
    if f1 then
      f1:close()
      local ok, fr = pcall(create_font, FONT_REG_TTF, 13)
      if ok and fr then ImGui.Attach(ctx, fr); font_reg = fr end
      local ok2, fs = pcall(create_font, FONT_REG_TTF, 11)
      if ok2 and fs then ImGui.Attach(ctx, fs); font_sm = fs end
    end
    local f2 = io.open(FONT_MED_TTF, 'r')
    if f2 then
      f2:close()
      local ok1, fm = pcall(create_font, FONT_MED_TTF, 13)
      if ok1 and fm then ImGui.Attach(ctx, fm); font_med = fm end
      local ok2, ft = pcall(create_font, FONT_MED_TTF, 15)
      if ok2 and ft then ImGui.Attach(ctx, ft); font_title = ft end
    end
  end
  local lf = io.open(LOGO_PNG, 'r')
  if lf then
    lf:close()
    local ok, img = pcall(ImGui.CreateImage, LOGO_PNG)
    if ok and img then ImGui.Attach(ctx, img); logo_img = img end
  end
end
initAssets()

------------------------------------------------------------------------
-- Helpers
------------------------------------------------------------------------
local function setToast(text, col)
  toast = { text = text, col = col or COL_HI, expires = reaper.time_precise() + 3.0 }
end

local function valid(t)
  return t ~= nil and reaper.ValidatePtr(t, 'MediaTrack*')
end

local function trackName(t)
  if not valid(t) then return '(missing)' end
  local _, n = reaper.GetTrackName(t)
  if not n or n == '' then
    local idx = math.floor(reaper.GetMediaTrackInfo_Value(t, 'IP_TRACKNUMBER'))
    return 'Track ' .. tostring(idx)
  end
  return n
end

local function truncate(s, maxLen)
  if #s <= maxLen then return s end
  return s:sub(1, maxLen - 1) .. '…'
end

local function trackColorU32(t)
  if not valid(t) then return COL_MID end
  local col = reaper.GetTrackColor(t)
  if col == 0 then return COL_MID end
  local r, g, b = reaper.ColorFromNative(col)
  return (r << 24) | (g << 16) | (b << 8) | 0xFF
end

local function focusTrackInReaper(t)
  if not valid(t) then return end
  reaper.Main_OnCommand(40297, 0) -- Unselect all tracks
  reaper.SetTrackSelected(t, true)
  reaper.Main_OnCommand(40913, 0) -- Vertical scroll selected tracks into view
  setToast('Selected ' .. trackName(t), COL_MID)
end

local function tip(text)
  if ImGui.IsItemHovered(ctx) then
    ImGui.PushStyleColor(ctx, ImGui.Col_PopupBg, COL_CARD)
    ImGui.PushStyleColor(ctx, ImGui.Col_Border, COL_LINE)
    ImGui.PushStyleColor(ctx, ImGui.Col_Text, COL_HI)
    ImGui.SetTooltip(ctx, text)
    ImGui.PopStyleColor(ctx, 3)
  end
end

-- Returns true if track has any FX parameter automation envelope with points
local function trackHasFXAutomation(t)
  if not valid(t) then return false end
  local fc = reaper.TrackFX_GetCount(t)
  for fx = 0, fc - 1 do
    local pc = reaper.TrackFX_GetNumParams(t, fx)
    for p = 0, pc - 1 do
      local env = reaper.GetFXEnvelope(t, fx, p, false)
      if env and reaper.CountEnvelopePoints(env) > 0 then
        return true
      end
    end
  end
  return false
end

-- Returns true if slave has any FX that would be overwritten/deleted by Mirror
local function slaveHasOwnFX(master, slave)
  local sc = reaper.TrackFX_GetCount(slave)
  if sc == 0 then return false end
  local mc = reaper.TrackFX_GetCount(master)
  if sc ~= mc then return true end
  for i = 0, sc - 1 do
    local _, mn = reaper.TrackFX_GetFXName(master, i)
    local _, sn = reaper.TrackFX_GetFXName(slave, i)
    if sn ~= mn then return true end
  end
  return false
end

-- Returns true if master and slave share at least one plugin by name
local function hasSharedFX(master, slave)
  local mset = {}
  for i = 0, reaper.TrackFX_GetCount(master) - 1 do
    local _, mn = reaper.TrackFX_GetFXName(master, i)
    mset[mn] = true
  end
  for i = 0, reaper.TrackFX_GetCount(slave) - 1 do
    local _, sn = reaper.TrackFX_GetFXName(slave, i)
    if mset[sn] then return true end
  end
  return false
end

-- Smart mode + Auto picker:
--   - Clean/matching followers -> Mirror (+ Auto ON unless follower already has FX automation)
--   - Different chains on both Master & Follower that share >= 1 plugin -> Params (knobs only)
--   - Follower has existing FX (no shared chain conflict) -> Add (keeps existing FX)
local function chooseSmartLink(master, slaves)
  local anyOwnFX = false
  local anyShared = false
  local anySlaveAuto = false
  local mc = reaper.TrackFX_GetCount(master)

  for _, s in ipairs(slaves) do
    if valid(s) then
      if slaveHasOwnFX(master, s) then anyOwnFX = true end
      if mc > 0 and hasSharedFX(master, s) then anyShared = true end
      if trackHasFXAutomation(s) then anySlaveAuto = true end
    end
  end

  if not anyOwnFX then
    return MODE_MIRROR, (not anySlaveAuto), (not anySlaveAuto and 'Mirror + Auto' or 'Mirror')
  elseif anyShared and mc > 0 then
    return MODE_PARAMS, false, 'Knobs Only · shared FX'
  else
    return MODE_ADD, false, 'Keep FX'
  end
end

local function isSlaveElsewhere(track, ignoreGroupIdx)
  for gi, g in ipairs(groups) do
    if gi ~= ignoreGroupIdx then
      for _, s in ipairs(g.slaves) do
        if s == track then return true, trackName(g.master) end
      end
    end
  end
  return false, nil
end

local function isInGroup(g, track)
  if g.master == track then return true end
  for _, s in ipairs(g.slaves) do
    if s == track then return true end
  end
  return false
end

local function getAddableSelectedTracks(gi)
  local g = groups[gi]
  if not g then return {} end
  local list = {}
  local n = reaper.CountSelectedTracks(0)
  for i = 0, n - 1 do
    local t = reaper.GetSelectedTrack(0, i)
    if valid(t) and not isInGroup(g, t) then
      local busy = isSlaveElsewhere(t, gi)
      if not busy then list[#list + 1] = t end
    end
  end
  return list
end

------------------------------------------------------------------------
-- Background Engine Control
------------------------------------------------------------------------
local function engineAlive()
  local hb = tonumber(reaper.GetExtState(HB_SECTION, HB_KEY))
  return hb ~= nil and (reaper.time_precise() - hb) < 3
end

local function startEngine()
  local cmd = reaper.AddRemoveReaScript(true, 0, ENGINE_PATH, true)
  if cmd and cmd ~= 0 then
    reaper.Main_OnCommand(cmd, 0)
    setToast('Engine started', COL_GREEN)
  end
end

------------------------------------------------------------------------
-- Persistence (backward-compatible with Engine v1.1 & v1.2)
------------------------------------------------------------------------
local function saveState()
  local _, v = reaper.GetProjExtState(0, SECTION, 'ver')
  local newVer = (tonumber(v) or 0) + 1
  reaper.SetProjExtState(0, SECTION, '', '')
  local n = 0
  for _, g in ipairs(groups) do
    if valid(g.master) and #g.slaves > 0 then
      n = n + 1
      local parts = {
        g.name or trackName(g.master),
        reaper.GetTrackGUID(g.master),
        tostring(g.mode or MODE_MIRROR),
        g.auto and '1' or '0',
      }
      for _, s in ipairs(g.slaves) do
        if valid(s) then parts[#parts + 1] = reaper.GetTrackGUID(s) end
      end
      reaper.SetProjExtState(0, SECTION, tostring(n), table.concat(parts, '\31'))
      if g.paused then
        reaper.SetProjExtState(0, SECTION, 'p' .. tostring(n), '1')
      end
    end
  end
  reaper.SetProjExtState(0, SECTION, 'nGroups', tostring(n))
  reaper.SetProjExtState(0, SECTION, 'ver', tostring(newVer))
  reaper.MarkProjectDirty(0)
end

local function buildGuidMap()
  local map = {}
  for i = 0, reaper.CountTracks(0) - 1 do
    local t = reaper.GetTrack(0, i)
    map[reaper.GetTrackGUID(t)] = t
  end
  return map
end

local function loadState()
  groups = {}
  confirmDel = nil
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
        local mode = tonumber(parts[3]) or MODE_MIRROR
        local g = {
          name   = parts[1] or '',
          master = master,
          slaves = {},
          mode   = mode,
          auto   = (parts[4] == '1'),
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

local function cleanupGroups()
  local changed = false
  local kept = {}
  for _, g in ipairs(groups) do
    if valid(g.master) then
      local ks = {}
      for _, s in ipairs(g.slaves) do
        if valid(s) then ks[#ks + 1] = s else changed = true end
      end
      g.slaves = ks
      if #g.slaves > 0 then kept[#kept + 1] = g else changed = true end
    else
      changed = true
    end
  end
  if changed then
    groups = kept
    saveState()
  end
end

------------------------------------------------------------------------
-- Actions
------------------------------------------------------------------------
local function linkSelected()
  local n = reaper.CountSelectedTracks(0)
  if n < 2 then return end

  local master = reaper.GetSelectedTrack(0, 0)
  local slaves = {}
  local skipped = 0

  for i = 1, n - 1 do
    local t = reaper.GetSelectedTrack(0, i)
    local busy = isSlaveElsewhere(t, nil)
    if busy then
      skipped = skipped + 1
    else
      slaves[#slaves + 1] = t
    end
  end

  if #slaves == 0 then
    setToast('Selected followers are already linked in another group', COL_YELLOW)
    return
  end

  local smartMode, smartAuto, modeTag = chooseSmartLink(master, slaves)

  groups[#groups + 1] = {
    name   = trackName(master),
    master = master,
    slaves = slaves,
    mode   = smartMode,
    auto   = smartAuto,
    paused = false,
  }
  saveState()

  local msg = string.format('Linked %s → %d track%s (%s)',
    truncate(trackName(master), 20), #slaves, #slaves == 1 and '' or 's', modeTag)
  if skipped > 0 then
    msg = msg .. string.format(' · %d skipped', skipped)
  end
  setToast(msg, smartMode == MODE_MIRROR and COL_GREEN or COL_YELLOW)
end

local function addSelectedToGroup(gi)
  local g = groups[gi]
  if not g then return end
  local addable = getAddableSelectedTracks(gi)
  if #addable == 0 then return end

  local switchedToAdd = false
  if g.mode == MODE_MIRROR then
    for _, t in ipairs(addable) do
      if slaveHasOwnFX(g.master, t) then
        g.mode = MODE_ADD
        switchedToAdd = true
        break
      end
    end
  end

  for _, t in ipairs(addable) do
    g.slaves[#g.slaves + 1] = t
  end
  saveState()

  if switchedToAdd then
    setToast(string.format('Added %d follower%s · switched to Keep FX to protect existing plugins',
      #addable, #addable == 1 and '' or 's'), COL_YELLOW)
  else
    setToast(string.format('Added %d follower%s to %s',
      #addable, #addable == 1 and '' or 's', truncate(trackName(g.master), 20)), COL_GREEN)
  end
end

local function removeSlave(gi, si)
  local g = groups[gi]
  if not g or not g.slaves[si] then return end
  local removedName = trackName(g.slaves[si])
  table.remove(g.slaves, si)
  if #g.slaves == 0 then
    table.remove(groups, gi)
    setToast('Unlinked ' .. truncate(removedName, 22) .. ' · group removed', COL_MID)
  else
    setToast('Unlinked ' .. truncate(removedName, 24), COL_MID)
  end
  saveState()
end

local function promoteSlave(gi, si)
  local g = groups[gi]
  if not g or not g.slaves[si] then return end
  local oldMaster = g.master
  local newMaster = g.slaves[si]
  g.master = newMaster
  g.slaves[si] = oldMaster
  g.name = trackName(newMaster)
  saveState()
  setToast('Master swapped to ' .. truncate(trackName(newMaster), 24), COL_HI)
end

------------------------------------------------------------------------
-- UI Components
------------------------------------------------------------------------
local function drawColorDot(col, radius)
  local dl = ImGui.GetWindowDrawList(ctx)
  local x, y = ImGui.GetCursorScreenPos(ctx)
  local r = radius or 4
  local lh = ImGui.GetTextLineHeight(ctx)
  ImGui.DrawList_AddCircleFilled(dl, x + r + 1, y + lh * 0.5, r, col)
  ImGui.Dummy(ctx, r * 2 + 4, lh)
end

local function drawModeToggle(g)
  local modes = {
    { id = MODE_MIRROR, label = 'Mirror',     tt = TT.mirror, w = 50 },
    { id = MODE_ADD,    label = 'Keep FX',    tt = TT.add,    w = 56 },
    { id = MODE_PARAMS, label = 'Knobs Only', tt = TT.params, w = 72 },
  }
  ImGui.PushStyleVar(ctx, ImGui.StyleVar_ItemSpacing, 2, 0)
  for idx, m in ipairs(modes) do
    local active = (g.mode == m.id)
    if active then
      ImGui.PushStyleColor(ctx, ImGui.Col_Button, g.paused and COL_CARD_HOV or COL_HI)
      ImGui.PushStyleColor(ctx, ImGui.Col_ButtonHovered, g.paused and COL_CARD_HOV or COL_HI_HOV)
      ImGui.PushStyleColor(ctx, ImGui.Col_ButtonActive, COL_HI)
      ImGui.PushStyleColor(ctx, ImGui.Col_Text, g.paused and COL_HI or COL_BG0)
      ImGui.PushStyleColor(ctx, ImGui.Col_Border, g.paused and COL_LINE or COL_HI)
    else
      ImGui.PushStyleColor(ctx, ImGui.Col_Button, COL_CARD)
      ImGui.PushStyleColor(ctx, ImGui.Col_ButtonHovered, COL_CARD_HOV)
      ImGui.PushStyleColor(ctx, ImGui.Col_ButtonActive, COL_CARD_HOV)
      ImGui.PushStyleColor(ctx, ImGui.Col_Text, COL_MID)
      ImGui.PushStyleColor(ctx, ImGui.Col_Border, COL_LINE)
    end
    if font_med and active then ImGui.PushFont(ctx, font_med) end
    if ImGui.Button(ctx, m.label .. '##m' .. m.id, m.w, 24) then
      if g.mode ~= m.id then
        g.mode = m.id
        needSave = true
        setToast(truncate(trackName(g.master), 20) .. ' → ' .. m.label .. ' mode', COL_HI)
      end
    end
    if font_med and active then ImGui.PopFont(ctx) end
    ImGui.PopStyleColor(ctx, 5)
    tip(m.tt)
    if idx < #modes then ImGui.SameLine(ctx) end
  end
  ImGui.PopStyleVar(ctx, 1)
end

local function renderHeader()
  if logo_img then
    local _, cy = ImGui.GetCursorPos(ctx)
    ImGui.SetCursorPosY(ctx, cy + 3)
    ImGui.Image(ctx, logo_img, 24, 13)
    ImGui.SameLine(ctx, 0, 8)
    ImGui.SetCursorPosY(ctx, cy)
  end
  if font_title then ImGui.PushFont(ctx, font_title) end
  ImGui.TextColored(ctx, COL_HI, 'FX Linker')
  if font_title then ImGui.PopFont(ctx) end

  -- Hoverable info badge explaining all modes
  ImGui.SameLine(ctx, 0, 8)
  ImGui.PushStyleVar(ctx, ImGui.StyleVar_FrameRounding, 10)
  ImGui.PushStyleColor(ctx, ImGui.Col_Button, COL_PANEL)
  ImGui.PushStyleColor(ctx, ImGui.Col_ButtonHovered, COL_CARD_HOV)
  ImGui.PushStyleColor(ctx, ImGui.Col_ButtonActive, COL_CARD_HOV)
  ImGui.PushStyleColor(ctx, ImGui.Col_Text, COL_MID)
  ImGui.PushStyleColor(ctx, ImGui.Col_Border, COL_LINE)
  if font_sm then ImGui.PushFont(ctx, font_sm) end
  ImGui.Button(ctx, 'i##modeinfo', 18, 18)
  if font_sm then ImGui.PopFont(ctx) end
  ImGui.PopStyleColor(ctx, 5)
  ImGui.PopStyleVar(ctx, 1)
  tip(TT.info)

  local alive = engineAlive()
  local pillW = alive and 76 or 106
  local winW = ImGui.GetWindowWidth(ctx)
  ImGui.SameLine(ctx, winW - pillW - 44)

  if alive then
    ImGui.PushStyleColor(ctx, ImGui.Col_Button, COL_PANEL)
    ImGui.PushStyleColor(ctx, ImGui.Col_ButtonHovered, COL_PANEL)
    ImGui.PushStyleColor(ctx, ImGui.Col_ButtonActive, COL_PANEL)
    ImGui.PushStyleColor(ctx, ImGui.Col_Text, COL_GREEN)
    ImGui.PushStyleColor(ctx, ImGui.Col_Border, COL_LINE)
    ImGui.Button(ctx, '● Engine', pillW, 22)
    ImGui.PopStyleColor(ctx, 5)
    tip(TT.engine)
  else
    ImGui.PushStyleColor(ctx, ImGui.Col_Button, COL_RED_BG)
    ImGui.PushStyleColor(ctx, ImGui.Col_ButtonHovered, COL_RED_HOV)
    ImGui.PushStyleColor(ctx, ImGui.Col_ButtonActive, COL_RED_HOV)
    ImGui.PushStyleColor(ctx, ImGui.Col_Text, COL_RED)
    ImGui.PushStyleColor(ctx, ImGui.Col_Border, COL_RED)
    if ImGui.Button(ctx, '● Start Engine', pillW, 22) then
      startEngine()
    end
    ImGui.PopStyleColor(ctx, 5)
    tip(TT.engine)
  end

  ImGui.SameLine(ctx, winW - 36)
  ImGui.PushStyleColor(ctx, ImGui.Col_Button, COL_TRANSP)
  ImGui.PushStyleColor(ctx, ImGui.Col_ButtonHovered, COL_CARD)
  ImGui.PushStyleColor(ctx, ImGui.Col_ButtonActive, COL_CARD_HOV)
  ImGui.PushStyleColor(ctx, ImGui.Col_Border, COL_TRANSP)
  ImGui.PushStyleColor(ctx, ImGui.Col_Text, COL_MID)
  local closeClicked = ImGui.Button(ctx, '×##closewin', 22, 22)
  ImGui.PopStyleColor(ctx, 5)
  return closeClicked
end

local cachedSelKey = nil
local cachedSmartMode, cachedSmartAuto, cachedSmartTag = MODE_MIRROR, true, 'Mirror + Auto'

local function getSmartLinkPreview(master, slaves)
  local parts = { tostring(reaper.GetProjectStateChangeCount(0)), tostring(master) }
  for _, s in ipairs(slaves) do parts[#parts + 1] = tostring(s) end
  local key = table.concat(parts, '|')
  if key ~= cachedSelKey then
    cachedSelKey = key
    cachedSmartMode, cachedSmartAuto, cachedSmartTag = chooseSmartLink(master, slaves)
  end
  return cachedSmartMode, cachedSmartAuto, cachedSmartTag
end

local function renderActionBar()
  local selCount = reaper.CountSelectedTracks(0)
  local canLink = selCount >= 2

  ImGui.Dummy(ctx, 0, 4)

  if canLink then
    local master = reaper.GetSelectedTrack(0, 0)
    local previewSlaves = {}
    for i = 1, selCount - 1 do
      previewSlaves[#previewSlaves + 1] = reaper.GetSelectedTrack(0, i)
    end
    local _, _, modeTag = getSmartLinkPreview(master, previewSlaves)

    local mName = truncate(trackName(master), 22)
    local followers = selCount - 1
    local label = string.format('+ Link: %s  →  +%d track%s   (%s)##linkcta',
      mName, followers, followers == 1 and '' or 's', modeTag)

    -- StudiOS dark surface + orange 1px outline
    ImGui.PushStyleColor(ctx, ImGui.Col_Button, COL_ORANGE_BG)
    ImGui.PushStyleColor(ctx, ImGui.Col_ButtonHovered, COL_ORANGE_HOV)
    ImGui.PushStyleColor(ctx, ImGui.Col_ButtonActive, COL_ORANGE_ACT)
    ImGui.PushStyleColor(ctx, ImGui.Col_Text, COL_HI)
    ImGui.PushStyleColor(ctx, ImGui.Col_Border, COL_ORANGE)
    if font_med then ImGui.PushFont(ctx, font_med) end
    if ImGui.Button(ctx, label, -1, 34) then
      actLinkNew = true
    end
    if font_med then ImGui.PopFont(ctx) end
    ImGui.PopStyleColor(ctx, 5)
    tip(TT.link)
  else
    ImGui.BeginDisabled(ctx, true)
    ImGui.PushStyleColor(ctx, ImGui.Col_Button, COL_PANEL)
    ImGui.PushStyleColor(ctx, ImGui.Col_Text, COL_MID)
    ImGui.PushStyleColor(ctx, ImGui.Col_Border, COL_LINE)
    ImGui.Button(ctx, 'Select 2+ tracks in REAPER to link  (top track = Master)##linkdis', -1, 34)
    ImGui.PopStyleColor(ctx, 3)
    ImGui.EndDisabled(ctx)
  end

  ImGui.Dummy(ctx, 0, 4)
end

local function renderGroupCard(gi, g)
  ImGui.PushID(ctx, 'grp_' .. gi)

  local addable = getAddableSelectedTracks(gi)
  local showAddFooter = #addable > 0
  local cardBg = g.paused and COL_PANEL_DIM or COL_PANEL

  local cardH = 12 + 26 + 10 + (#g.slaves * 26) + (showAddFooter and 30 or 0) + 10

  ImGui.PushStyleColor(ctx, ImGui.Col_ChildBg, cardBg)
  ImGui.PushStyleVar(ctx, ImGui.StyleVar_WindowPadding, 12, 10)
  local childFlags = ImGui.ChildFlags_Borders or 1

  if ImGui.BeginChild(ctx, 'card', 0, cardH, childFlags) then
    local innerW = ImGui.GetContentRegionAvail(ctx)

    -- Card Header: Left (Master track)
    drawColorDot(g.paused and COL_MID or trackColorU32(g.master), 4.5)
    ImGui.SameLine(ctx, 0, 6)

    local mLabel = truncate(trackName(g.master), 24)
    ImGui.PushStyleColor(ctx, ImGui.Col_Button, COL_TRANSP)
    ImGui.PushStyleColor(ctx, ImGui.Col_ButtonHovered, COL_CARD)
    ImGui.PushStyleColor(ctx, ImGui.Col_ButtonActive, COL_CARD_HOV)
    ImGui.PushStyleColor(ctx, ImGui.Col_Border, COL_TRANSP)
    ImGui.PushStyleColor(ctx, ImGui.Col_Text, g.paused and COL_MID or COL_HI)
    if font_med then ImGui.PushFont(ctx, font_med) end
    if ImGui.Button(ctx, mLabel .. '##mbtn', 0, 24) then
      focusTrackInReaper(g.master)
    end
    if font_med then ImGui.PopFont(ctx) end
    ImGui.PopStyleColor(ctx, 5)
    tip(TT.focus)

    ImGui.SameLine(ctx, 0, 6)
    if font_sm then ImGui.PushFont(ctx, font_sm) end
    if g.paused then
      ImGui.TextColored(ctx, COL_YELLOW, 'PAUSED')
    else
      ImGui.TextColored(ctx, COL_MID, 'MASTER')
    end
    if font_sm then ImGui.PopFont(ctx) end

    -- Card Header: Right (Mirror / Keep FX / Knobs Only + Auto + Pause + Delete)
    local isConfirming = confirmDel and confirmDel.gi == gi and reaper.time_precise() < confirmDel.expires
    local delW = isConfirming and 56 or 24
    local pauseW = g.paused and 58 or 50
    local autoW = g.auto and 58 or 44
    local segW = 50 + 2 + 56 + 2 + 72 -- 182
    local rightBlockW = segW + 8 + autoW + 6 + pauseW + 6 + delW

    local startX = math.max(ImGui.GetCursorPosX(ctx) + 8, 12 + innerW - rightBlockW)
    ImGui.SameLine(ctx, startX)

    drawModeToggle(g)

    -- Auto toggle
    ImGui.SameLine(ctx, 0, 8)
    if g.auto then
      ImGui.PushStyleColor(ctx, ImGui.Col_Button, COL_YEL_BG)
      ImGui.PushStyleColor(ctx, ImGui.Col_ButtonHovered, COL_YEL_HOV)
      ImGui.PushStyleColor(ctx, ImGui.Col_ButtonActive, COL_YEL_HOV)
      ImGui.PushStyleColor(ctx, ImGui.Col_Text, COL_YELLOW)
      ImGui.PushStyleColor(ctx, ImGui.Col_Border, COL_YELLOW)
    else
      ImGui.PushStyleColor(ctx, ImGui.Col_Button, COL_CARD)
      ImGui.PushStyleColor(ctx, ImGui.Col_ButtonHovered, COL_CARD_HOV)
      ImGui.PushStyleColor(ctx, ImGui.Col_ButtonActive, COL_CARD_HOV)
      ImGui.PushStyleColor(ctx, ImGui.Col_Text, COL_MID)
      ImGui.PushStyleColor(ctx, ImGui.Col_Border, COL_LINE)
    end
    if ImGui.Button(ctx, (g.auto and 'Auto ●' or 'Auto') .. '##auto', autoW, 24) then
      g.auto = not g.auto
      needSave = true
      setToast(truncate(trackName(g.master), 20) .. (g.auto and ' · Auto sync ON' or ' · Auto sync OFF'),
        g.auto and COL_YELLOW or COL_MID)
    end
    ImGui.PopStyleColor(ctx, 5)
    tip(TT.auto)

    -- Pause / Resume toggle
    ImGui.SameLine(ctx, 0, 6)
    if g.paused then
      ImGui.PushStyleColor(ctx, ImGui.Col_Button, COL_YEL_BG)
      ImGui.PushStyleColor(ctx, ImGui.Col_ButtonHovered, COL_YEL_HOV)
      ImGui.PushStyleColor(ctx, ImGui.Col_ButtonActive, COL_YEL_HOV)
      ImGui.PushStyleColor(ctx, ImGui.Col_Text, COL_YELLOW)
      ImGui.PushStyleColor(ctx, ImGui.Col_Border, COL_YELLOW)
    else
      ImGui.PushStyleColor(ctx, ImGui.Col_Button, COL_CARD)
      ImGui.PushStyleColor(ctx, ImGui.Col_ButtonHovered, COL_CARD_HOV)
      ImGui.PushStyleColor(ctx, ImGui.Col_ButtonActive, COL_CARD_HOV)
      ImGui.PushStyleColor(ctx, ImGui.Col_Text, COL_MID)
      ImGui.PushStyleColor(ctx, ImGui.Col_Border, COL_LINE)
    end
    if ImGui.Button(ctx, (g.paused and 'Resume' or 'Pause') .. '##pause', pauseW, 24) then
      g.paused = not g.paused
      needSave = true
      setToast((g.paused and 'Paused ' or 'Resumed ') .. truncate(trackName(g.master), 22),
        g.paused and COL_YELLOW or COL_GREEN)
    end
    ImGui.PopStyleColor(ctx, 5)
    tip(TT.pause)

    -- 2-step Delete button
    ImGui.SameLine(ctx, 0, 6)
    if isConfirming then
      ImGui.PushStyleColor(ctx, ImGui.Col_Button, COL_RED_BG)
      ImGui.PushStyleColor(ctx, ImGui.Col_ButtonHovered, COL_RED_HOV)
      ImGui.PushStyleColor(ctx, ImGui.Col_ButtonActive, COL_RED_HOV)
      ImGui.PushStyleColor(ctx, ImGui.Col_Text, COL_RED)
      ImGui.PushStyleColor(ctx, ImGui.Col_Border, COL_RED)
      if ImGui.Button(ctx, 'Delete?##del', delW, 24) then
        actRemoveGroup = gi
        confirmDel = nil
      end
      ImGui.PopStyleColor(ctx, 5)
    else
      ImGui.PushStyleColor(ctx, ImGui.Col_Button, COL_TRANSP)
      ImGui.PushStyleColor(ctx, ImGui.Col_ButtonHovered, COL_RED_BG)
      ImGui.PushStyleColor(ctx, ImGui.Col_ButtonActive, COL_RED_HOV)
      ImGui.PushStyleColor(ctx, ImGui.Col_Text, COL_MID)
      ImGui.PushStyleColor(ctx, ImGui.Col_Border, COL_TRANSP)
      if ImGui.Button(ctx, '×##del', delW, 24) then
        confirmDel = { gi = gi, expires = reaper.time_precise() + 3.0 }
      end
      ImGui.PopStyleColor(ctx, 5)
    end
    tip(TT.delgrp)

    -- Divider
    ImGui.Dummy(ctx, 0, 2)
    ImGui.Separator(ctx)
    ImGui.Dummy(ctx, 0, 2)

    -- Follower Rows
    for si, s in ipairs(g.slaves) do
      if valid(s) then
        ImGui.PushID(ctx, 'sl_' .. si)
        ImGui.Indent(ctx, 10)

        drawColorDot(g.paused and COL_MID or trackColorU32(s), 3.5)
        ImGui.SameLine(ctx, 0, 6)

        ImGui.PushStyleColor(ctx, ImGui.Col_Button, COL_TRANSP)
        ImGui.PushStyleColor(ctx, ImGui.Col_ButtonHovered, COL_CARD)
        ImGui.PushStyleColor(ctx, ImGui.Col_ButtonActive, COL_CARD_HOV)
        ImGui.PushStyleColor(ctx, ImGui.Col_Border, COL_TRANSP)
        ImGui.PushStyleColor(ctx, ImGui.Col_Text, g.paused and COL_MID or COL_HI)
        if ImGui.Button(ctx, truncate(trackName(s), 44) .. '##sbtn', 0, 22) then
          focusTrackInReaper(s)
        end
        ImGui.PopStyleColor(ctx, 5)
        tip(TT.focus)

        -- Right-aligned follower controls
        local rowRightW = 56 + 6 + 22
        ImGui.SameLine(ctx, 12 + innerW - rowRightW)

        ImGui.PushStyleColor(ctx, ImGui.Col_Button, COL_TRANSP)
        ImGui.PushStyleColor(ctx, ImGui.Col_ButtonHovered, COL_CARD)
        ImGui.PushStyleColor(ctx, ImGui.Col_ButtonActive, COL_CARD_HOV)
        ImGui.PushStyleColor(ctx, ImGui.Col_Border, COL_LINE)
        ImGui.PushStyleColor(ctx, ImGui.Col_Text, COL_MID)
        if font_sm then ImGui.PushFont(ctx, font_sm) end
        if ImGui.Button(ctx, '↑ Master##prom', 56, 20) then
          actPromoteSlave = { gi = gi, si = si }
        end
        if font_sm then ImGui.PopFont(ctx) end
        ImGui.PopStyleColor(ctx, 5)
        tip(TT.promote)

        ImGui.SameLine(ctx, 0, 6)
        ImGui.PushStyleColor(ctx, ImGui.Col_Button, COL_TRANSP)
        ImGui.PushStyleColor(ctx, ImGui.Col_ButtonHovered, COL_RED_BG)
        ImGui.PushStyleColor(ctx, ImGui.Col_ButtonActive, COL_RED_HOV)
        ImGui.PushStyleColor(ctx, ImGui.Col_Border, COL_TRANSP)
        ImGui.PushStyleColor(ctx, ImGui.Col_Text, COL_MID)
        if ImGui.Button(ctx, '×##unlk', 22, 20) then
          actRemoveSlave = { gi = gi, si = si }
        end
        ImGui.PopStyleColor(ctx, 5)
        tip(TT.unlink)

        ImGui.Unindent(ctx, 10)
        ImGui.PopID(ctx)
      end
    end

    -- Optional footer: + Add selected tracks to this group
    if showAddFooter then
      ImGui.Dummy(ctx, 0, 2)
      ImGui.Indent(ctx, 10)
      local addLbl = string.format('+ Add %d selected track%s to %s##addsel',
        #addable, #addable == 1 and '' or 's', truncate(trackName(g.master), 20))
      ImGui.PushStyleColor(ctx, ImGui.Col_Button, COL_CARD)
      ImGui.PushStyleColor(ctx, ImGui.Col_ButtonHovered, COL_CARD_HOV)
      ImGui.PushStyleColor(ctx, ImGui.Col_ButtonActive, COL_CARD_HOV)
      ImGui.PushStyleColor(ctx, ImGui.Col_Border, COL_LINE)
      ImGui.PushStyleColor(ctx, ImGui.Col_Text, COL_HI)
      if font_sm then ImGui.PushFont(ctx, font_sm) end
      if ImGui.Button(ctx, addLbl, 0, 22) then
        actAddToGroup = gi
      end
      if font_sm then ImGui.PopFont(ctx) end
      ImGui.PopStyleColor(ctx, 5)
      tip(TT.addsel)
      ImGui.Unindent(ctx, 10)
    end

    ImGui.EndChild(ctx)
  end

  ImGui.PopStyleVar(ctx, 1)
  ImGui.PopStyleColor(ctx, 1)
  ImGui.PopID(ctx)
end

local function renderFooter()
  local now = reaper.time_precise()
  if toast and now >= toast.expires then toast = nil end

  ImGui.Dummy(ctx, 0, 2)
  if font_sm then ImGui.PushFont(ctx, font_sm) end
  if toast then
    ImGui.TextColored(ctx, toast.col, '● ' .. toast.text)
  else
    local totalFollowers = 0
    for _, g in ipairs(groups) do totalFollowers = totalFollowers + #g.slaves end
    local summary = string.format('%d group%s  ·  %d follower%s  ·  Smart Mirror / Keep FX / Knobs Only',
      #groups, #groups == 1 and '' or 's',
      totalFollowers, totalFollowers == 1 and '' or 's')
    ImGui.TextColored(ctx, COL_MID, summary)
  end
  if font_sm then ImGui.PopFont(ctx) end
end

local function render()
  local closeClicked = renderHeader()
  renderActionBar()

  local _, availH = ImGui.GetContentRegionAvail(ctx)
  local listH = math.max(80, availH - 24)

  ImGui.PushStyleColor(ctx, ImGui.Col_ChildBg, COL_TRANSP)
  if ImGui.BeginChild(ctx, 'groups_scroll', 0, listH, 0) then
    if #groups == 0 then
      ImGui.PushStyleColor(ctx, ImGui.Col_ChildBg, COL_PANEL)
      ImGui.PushStyleVar(ctx, ImGui.StyleVar_WindowPadding, 16, 18)
      local cf = ImGui.ChildFlags_Borders or 1
      if ImGui.BeginChild(ctx, 'empty_card', 0, 92, cf) then
        if font_med then ImGui.PushFont(ctx, font_med) end
        ImGui.TextColored(ctx, COL_HI, 'No linked groups yet')
        if font_med then ImGui.PopFont(ctx) end
        ImGui.Dummy(ctx, 0, 4)
        ImGui.TextColored(ctx, COL_MID, '1. Select 2 or more tracks in REAPER (top track becomes Master).')
        ImGui.TextColored(ctx, COL_MID, '2. Click Link — auto-picks Mirror, Keep FX, or Knobs Only based on existing FX.')
        ImGui.EndChild(ctx)
      end
      ImGui.PopStyleVar(ctx, 1)
      ImGui.PopStyleColor(ctx, 1)
    else
      for gi, g in ipairs(groups) do
        renderGroupCard(gi, g)
        if gi < #groups then ImGui.Dummy(ctx, 0, 6) end
      end
    end
    ImGui.EndChild(ctx)
  end
  ImGui.PopStyleColor(ctx, 1)

  renderFooter()
  return closeClicked
end

------------------------------------------------------------------------
-- Main Loop
------------------------------------------------------------------------
local function loop()
  local p = reaper.EnumProjects(-1)
  if p ~= curProj then
    curProj = p
    loadState()
  end
  cleanupGroups()

  if confirmDel and reaper.time_precise() >= confirmDel.expires then
    confirmDel = nil
  end

  ImGui.SetNextWindowSize(ctx, 660, 460, ImGui.Cond_FirstUseEver)
  ImGui.SetNextWindowSizeConstraints(ctx, 590, 260, 1100, 1200)

  -- StudiOS dark styling (4/8px spacing rhythm)
  ImGui.PushStyleVar(ctx, ImGui.StyleVar_WindowRounding, 14)
  ImGui.PushStyleVar(ctx, ImGui.StyleVar_WindowPadding, 16, 14)
  ImGui.PushStyleVar(ctx, ImGui.StyleVar_WindowBorderSize, 1)
  ImGui.PushStyleVar(ctx, ImGui.StyleVar_ChildRounding, 10)
  ImGui.PushStyleVar(ctx, ImGui.StyleVar_FrameRounding, 7)
  ImGui.PushStyleVar(ctx, ImGui.StyleVar_FrameBorderSize, 1)
  ImGui.PushStyleVar(ctx, ImGui.StyleVar_FramePadding, 8, 4)
  ImGui.PushStyleVar(ctx, ImGui.StyleVar_ItemSpacing, 8, 6)

  ImGui.PushStyleColor(ctx, ImGui.Col_WindowBg, COL_BG0)
  ImGui.PushStyleColor(ctx, ImGui.Col_ChildBg, COL_PANEL)
  ImGui.PushStyleColor(ctx, ImGui.Col_Border, COL_LINE)
  ImGui.PushStyleColor(ctx, ImGui.Col_Text, COL_HI)
  ImGui.PushStyleColor(ctx, ImGui.Col_Button, COL_CARD)
  ImGui.PushStyleColor(ctx, ImGui.Col_ButtonHovered, COL_CARD_HOV)
  ImGui.PushStyleColor(ctx, ImGui.Col_ButtonActive, COL_CARD_HOV)
  ImGui.PushStyleColor(ctx, ImGui.Col_Separator, COL_LINE)

  if font_reg then ImGui.PushFont(ctx, font_reg) end

  local flags = ImGui.WindowFlags_NoTitleBar
  local visible, open = ImGui.Begin(ctx, 'StudiOS FX Linker###StudiOSFXLinker', true, flags)
  if visible then
    local closeClicked = render()
    if closeClicked then open = false end
    ImGui.End(ctx)
  end

  if font_reg then ImGui.PopFont(ctx) end
  ImGui.PopStyleColor(ctx, 8)
  ImGui.PopStyleVar(ctx, 8)

  -- Process deferred state mutations safely outside ImGui frame
  if actLinkNew then
    actLinkNew = false
    linkSelected()
  end
  if actAddToGroup then
    local gi = actAddToGroup
    actAddToGroup = nil
    addSelectedToGroup(gi)
  end
  if actRemoveGroup then
    local g = groups[actRemoveGroup]
    local nm = g and trackName(g.master) or 'group'
    table.remove(groups, actRemoveGroup)
    actRemoveGroup = nil
    saveState()
    setToast('Deleted ' .. truncate(nm, 24) .. ' group', COL_MID)
  end
  if actRemoveSlave then
    local a = actRemoveSlave
    actRemoveSlave = nil
    removeSlave(a.gi, a.si)
  end
  if actPromoteSlave then
    local a = actPromoteSlave
    actPromoteSlave = nil
    promoteSlave(a.gi, a.si)
  end
  if needSave then
    needSave = false
    saveState()
  end

  if open then
    reaper.defer(loop)
  end
end

if not engineAlive() then startEngine() end
loadState()
reaper.defer(loop)
