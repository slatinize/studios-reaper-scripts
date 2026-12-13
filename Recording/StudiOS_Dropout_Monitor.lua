-- @description StudiOS Dropout Monitor
-- @author Ruslan Slatin (StudiOS)
-- @version 1.1
-- @changelog
--   v1.1 - Universal setup support: works with any track name, any sample rate/buffer size (reads REAPER's live BSIZE), detects both digital-silence and analog treble-gap dropouts, and supports Windows/macOS/Linux.
--   v1.0 - Initial StudiOS release: zero-JSFX live dropout and xrun monitor with -1s preview, Erase, and per-project Ignore.
-- @provides
--   [main] .
--   dropout_helper.py
--   studios-logo.png
--   StudiOS_Dropout_Monitor_Manual.pdf
-- @link https://studios.audio
-- @about
--   Watches for audio dropouts and REAPER xruns while recording with zero JSFX overhead.
--   - Idle: ~0% CPU, completely hidden.
--   - Recording: spawns a low-priority background file watcher + reads REAPER's xrun counter,
--     drops markers at each hit, and shows a compact StudiOS status pop-up.
--   - After recording: runs a full-file check. Closes automatically if 0 dropouts;
--     stays open for quick -1s preview, Erase, or per-project Ignore if any were found.

local SCRIPT_DIR   = ({ reaper.get_action_context() })[2]:match("^(.*)[/\\]")
local HELPER_PY    = SCRIPT_DIR .. "/dropout_helper.py"
local LOGO_PNG     = SCRIPT_DIR .. "/studios-logo.png"
local FONT_REG_TTF = SCRIPT_DIR .. "/Satoshi-Regular.ttf"
local FONT_MED_TTF = SCRIPT_DIR .. "/Satoshi-Medium.ttf"

local function find_python()
  local env_py = os.getenv("STUDIOS_PYTHON")
  if env_py and env_py ~= "" then return env_py end
  local candidates = {
    "/opt/homebrew/bin/python3",
    "/usr/local/bin/python3",
    "/usr/bin/python3",
  }
  for _, p in ipairs(candidates) do
    local f = io.open(p, "r")
    if f then f:close(); return p end
  end
  return "python3"
end
local PYTHON_BIN = find_python()

-- StudiOS palette (matches SLATIN Render Card)
local COL_BG0      = 0x121214FF
local COL_PANEL    = 0x1A1A1EFF
local COL_CARD     = 0x242429FF
local COL_CARD_HOV = 0x2E2E35FF
local COL_LINE     = 0x2E2E35FF
local COL_HI       = 0xF9F9F9FF
local COL_MID      = 0x8A8A93FF
local COL_ORANGE   = 0xF2603EFF -- StudiOS brand + active playback
local COL_RED      = 0xFF737BFF
local COL_YELLOW   = 0xF0C265FF
local COL_GREEN    = 0x42BA6AFF
local COL_SEL      = 0xFAFAFA1CFF

local PRE_ROLL_SEC   = 1.0    -- jump 1 second before dropout when clicking Play
local DEDUP_SEC      = 0.25   -- merge xrun + audio hit within 250ms into one marker
local IGNORE_WIN_SEC = 0.35   -- skip any hit within 350ms of an ignored timeline spot
local POLL_INTERVAL  = 0.25   -- read helper log every 250ms while recording
local FINAL_TIMEOUT  = 15.0   -- max seconds to wait for post-stop full scan
local INCLUDE_XRUNS  = true   -- also catch REAPER's built-in audio/media underruns
local RUN_FINAL_SCAN = true   -- run full-file check on stop to catch quiet dropouts
local PROJ_EXT_SEC   = "StudiOS_DropoutMonitor"

-- Check ReaImGui availability
if not reaper.ImGui_GetBuiltinPath then
  reaper.MB(
    "ReaImGui extension is required (install via ReaPack: ReaImGui).",
    "StudiOS Dropout Monitor",
    0
  )
  return
end

package.path = reaper.ImGui_GetBuiltinPath() .. "/?.lua;" .. package.path
local ImGui = require("imgui")("0.9")

-- Toggle state / single-instance setup
local _, _, SECTION_ID, CMD_ID = reaper.get_action_context()
if reaper.set_action_options then
  reaper.set_action_options(1 | 2) -- terminate previous instance on re-run
end
reaper.SetToggleCommandState(SECTION_ID, CMD_ID, 1)
reaper.RefreshToolbar2(SECTION_ID, CMD_ID)

-- Runtime state
local ctx            = nil
local font_reg       = nil
local font_med       = nil
local font_title     = nil
local logo_img       = nil
local is_recording   = false
local waiting_final  = false
local final_wait_t0  = 0
local show_window    = false
local status_text    = "Idle"
local rec_start_pos  = 0
local rec_origin_pos = nil    -- exact timeline pos of WAV sample 0 (refined on stop)
local prev_a_xrun, prev_m_xrun = reaper.GetUnderrunTime()

local session_id     = nil
local log_path       = nil
local stop_path      = nil
local pid_path       = nil
local log_offset     = 0
local last_poll_t    = 0

-- List of detected dropouts for current/last take:
-- { id, pos, file_t, severity ("red"|"yellow"|"xrun"), source, detail, marker_id }
local hits           = {}
local next_hit_id    = 1
local active_hit_id  = nil

-- Helpers
local function shell_quote(s)
  return "'" .. tostring(s):gsub("'", "'\\''") .. "'"
end

local function fmt_time(sec)
  if sec < 0 then sec = 0 end
  local m = math.floor(sec / 60)
  local s = sec - m * 60
  return string.format("%d:%06.3f", m, s)
end

local function sev_rank(sev)
  if sev == "red" then return 3 end
  if sev == "yellow" then return 2 end
  return 1 -- xrun
end

local function marker_style(sev)
  if sev == "red" then
    return "DROPOUT", reaper.ColorToNative(230, 50, 45) | 0x1000000
  elseif sev == "yellow" then
    return "dropout?", reaper.ColorToNative(235, 190, 40) | 0x1000000
  else
    return "xrun", reaper.ColorToNative(245, 130, 40) | 0x1000000
  end
end

local function is_our_marker_name(name)
  return name == "DROPOUT" or name == "dropout?" or name == "xrun"
end

-- Per-project ignored timeline positions (persisted inside .RPP)
local function load_ignored()
  local list = {}
  local ok, raw = reaper.GetProjExtState(0, PROJ_EXT_SEC, "ignored")
  if ok > 0 and raw and raw ~= "" then
    for tok in raw:gmatch("[^,]+") do
      local v = tonumber(tok)
      if v then list[#list + 1] = v end
    end
  end
  return list
end

local function save_ignored(list)
  local parts = {}
  for _, v in ipairs(list) do
    parts[#parts + 1] = string.format("%.4f", v)
  end
  reaper.SetProjExtState(0, PROJ_EXT_SEC, "ignored", table.concat(parts, ","))
end

local function is_ignored_pos(pos)
  for _, t in ipairs(load_ignored()) do
    if math.abs(t - pos) <= IGNORE_WIN_SEC then return true end
  end
  return false
end

local function add_ignored_pos(pos)
  local list = load_ignored()
  for _, t in ipairs(list) do
    if math.abs(t - pos) <= IGNORE_WIN_SEC then return end
  end
  list[#list + 1] = pos
  table.sort(list)
  save_ignored(list)
end

local function clear_ignored()
  reaper.SetProjExtState(0, PROJ_EXT_SEC, "ignored", "")
end

local function find_existing_our_marker(pos)
  local _, num_markers, num_regions = reaper.CountProjectMarkers(0)
  local total = num_markers + num_regions
  for i = 0, total - 1 do
    local retval, isrgn, mpos, _, name, idx = reaper.EnumProjectMarkers3(0, i)
    if retval > 0 and not isrgn and is_our_marker_name(name) and math.abs(mpos - pos) <= DEDUP_SEC then
      return idx
    end
  end
  return nil
end

local function add_marker(pos, sev)
  local label, color = marker_style(sev)
  local existing_id = find_existing_our_marker(pos)
  if existing_id then
    reaper.SetProjectMarker3(0, existing_id, false, pos, 0, label, color)
    return existing_id
  end
  return reaper.AddProjectMarker2(0, false, pos, 0, label, -1, color)
end

local function update_marker(marker_id, pos, sev)
  if not marker_id or marker_id < 0 then return end
  local label, color = marker_style(sev)
  reaper.SetProjectMarker3(0, marker_id, false, pos, 0, label, color)
end

local function delete_marker_safe(hit)
  if not hit or not hit.marker_id or hit.marker_id < 0 then return end
  -- Verify marker still matches our ID and approximate position so we never delete user markers
  local _, num_markers, num_regions = reaper.CountProjectMarkers(0)
  local total = num_markers + num_regions
  for i = 0, total - 1 do
    local retval, isrgn, pos, _, _, idx = reaper.EnumProjectMarkers3(0, i)
    if retval > 0 and not isrgn and idx == hit.marker_id and math.abs(pos - hit.pos) < 1.0 then
      reaper.DeleteProjectMarkerByIndex(0, i)
      reaper.UpdateTimeline()
      return
    end
  end
end

local function add_or_merge_hit(pos, file_t, sev, source, detail)
  -- Skip false alarms the user previously marked as Ignore in this project
  if is_ignored_pos(pos) then return end

  -- Merge with an existing hit within DEDUP_SEC
  for _, h in ipairs(hits) do
    if math.abs(h.pos - pos) <= DEDUP_SEC then
      if sev_rank(sev) > sev_rank(h.severity) then
        h.severity = sev
        h.pos = pos
        if file_t then h.file_t = file_t end
        update_marker(h.marker_id, h.pos, h.severity)
      end
      if not h.detail:find(detail, 1, true) then
        h.detail = h.detail .. " + " .. detail
      end
      return
    end
  end

  local mid = add_marker(pos, sev)
  hits[#hits + 1] = {
    id        = next_hit_id,
    pos       = pos,
    file_t    = file_t,
    severity  = sev,
    source    = source,
    detail    = detail,
    marker_id = mid,
  }
  next_hit_id = next_hit_id + 1
  table.sort(hits, function(a, b) return a.pos < b.pos end)
  reaper.UpdateTimeline()
end

local IS_WIN = reaper.GetOS():match("^Win") ~= nil

local function temp_dir()
  local d = os.getenv("TMPDIR") or os.getenv("TEMP") or os.getenv("TMP") or "/tmp"
  return d:gsub("[/\\]+$", "")
end

local function get_device_bsize()
  if reaper.GetAudioDeviceInfo then
    local ok, val = reaper.GetAudioDeviceInfo("BSIZE")
    if ok then
      local n = tonumber(val)
      if n and n > 0 then return math.floor(n) end
    end
  end
  return 0
end

local function kill_helper()
  if pid_path then
    local f = io.open(pid_path, "r")
    if f then
      local pid = tonumber(f:read("*a") or "")
      f:close()
      if pid and pid > 1 then
        if IS_WIN then
          os.execute('taskkill /PID ' .. tostring(pid) .. ' /F >NUL 2>&1')
        else
          os.execute("kill " .. tostring(pid) .. " >/dev/null 2>&1 &")
        end
      end
    end
  end
end

local function cleanup_temp_files()
  if log_path  then os.remove(log_path)  end
  if stop_path then os.remove(stop_path) end
  if pid_path  then os.remove(pid_path)  end
  log_path, stop_path, pid_path = nil, nil, nil
  log_offset = 0
end

local function get_recording_dir()
  local dir = reaper.GetProjectPath()
  if dir and dir ~= "" then return dir end
  return reaper.GetResourcePath()
end

local function start_helper()
  kill_helper()
  cleanup_temp_files()

  local tdir = temp_dir()
  local sep  = IS_WIN and "\\" or "/"
  session_id = tostring(os.time()) .. "_" .. tostring(math.random(1000, 9999))
  log_path   = tdir .. sep .. "studios_dropout_" .. session_id .. ".log"
  stop_path  = tdir .. sep .. "studios_dropout_" .. session_id .. ".stop"
  pid_path   = tdir .. sep .. "studios_dropout_" .. session_id .. ".pid"
  log_offset = 0

  -- Create empty log file
  local f = io.open(log_path, "w")
  if f then f:close() end

  local rec_dir = get_recording_dir()
  local bsize = get_device_bsize()
  local final_flag = RUN_FINAL_SCAN and " --final-scan" or ""
  local cmd
  if IS_WIN then
    cmd = string.format(
      'start "" /b /low "%s" "%s" --rec-dir "%s" --out "%s" --stop-file "%s" --pid-file "%s" --since %d --bsize %d%s',
      PYTHON_BIN, HELPER_PY, rec_dir, log_path, stop_path, pid_path, os.time(), bsize, final_flag
    )
  else
    cmd = string.format(
      "nice -n 19 %s %s --rec-dir %s --out %s --stop-file %s --pid-file %s --since %d --bsize %d%s </dev/null >/dev/null 2>&1 &",
      shell_quote(PYTHON_BIN),
      shell_quote(HELPER_PY),
      shell_quote(rec_dir),
      shell_quote(log_path),
      shell_quote(stop_path),
      shell_quote(pid_path),
      os.time(),
      bsize,
      final_flag
    )
  end
  os.execute(cmd)
end

local function find_last_recorded_item()
  -- REAPER automatically selects the item(s) it just recorded
  local n = reaper.CountSelectedMediaItems(0)
  for i = 0, n - 1 do
    local it = reaper.GetSelectedMediaItem(0, i)
    local tk = it and reaper.GetActiveTake(it)
    if tk and not reaper.TakeIsMIDI(tk) then
      local src = reaper.GetMediaItemTake_Source(tk)
      local path = src and reaper.GetMediaSourceFileName(src) or ""
      if path ~= "" then
        local it_pos  = reaper.GetMediaItemInfo_Value(it, "D_POSITION")
        local it_offs = reaper.GetMediaItemTakeInfo_Value(tk, "D_STARTOFFS")
        return path, it_pos - it_offs
      end
    end
  end
  return nil, nil
end

local function realign_audio_hits(exact_origin)
  if not exact_origin then return end
  rec_origin_pos = exact_origin
  local changed = false
  for _, h in ipairs(hits) do
    if h.file_t then
      local new_pos = exact_origin + h.file_t
      if math.abs(new_pos - h.pos) > 0.002 then
        h.pos = new_pos
        update_marker(h.marker_id, h.pos, h.severity)
        changed = true
      end
    end
  end
  if changed then
    table.sort(hits, function(a, b) return a.pos < b.pos end)
    reaper.UpdateTimeline()
  end
end

local function signal_helper_stop(final_wav_path)
  if not stop_path then return end
  local f = io.open(stop_path, "w")
  if f then
    f:write(final_wav_path or "")
    f:close()
  end
end

local function poll_helper_log()
  if not log_path then return end
  local f = io.open(log_path, "r")
  if not f then return end
  f:seek("set", log_offset)
  local chunk = f:read("*a")
  log_offset = f:seek()
  f:close()

  if not chunk or chunk == "" then return end

  for line in chunk:gmatch("[^\r\n]+") do
    local parts = {}
    for field in (line .. "\t"):gmatch("([^\t]*)\t") do
      parts[#parts + 1] = field
    end
    local kind = parts[1]
    if kind == "STATUS" then
      local msg = parts[2] or ""
      if msg:sub(1, 5) == "file:" then
        status_text = "Watching " .. msg:sub(6)
      elseif msg == "final-scan" then
        status_text = "Checking finished file..."
      elseif msg == "watching" then
        status_text = "Watching for recording..."
      end
    elseif kind == "HIT" then
      local src     = parts[2] or "audio"
      local sev     = parts[3] or "red"
      local file_t  = tonumber(parts[4]) or 0
      local len_ms  = tonumber(parts[5]) or 0
      local fall_db = tonumber(parts[6]) or 0
      local origin  = rec_origin_pos or rec_start_pos
      local pos     = origin + file_t
      local detail  = string.format("%.1f ms  -%.0f dB", len_ms, fall_db)
      add_or_merge_hit(pos, file_t, sev, src, detail)
    elseif kind == "FINAL_DONE" then
      waiting_final = false
      cleanup_temp_files()
      if #hits == 0 then
        -- Clean take: close pop-up automatically!
        show_window = false
        reset_ui_ctx()
        status_text = "Idle"
      else
        status_text = "Review (" .. tostring(#hits) .. " detected)"
      end
    end
  end
end

local function preview_hit(hit)
  local target = math.max(0, hit.pos - PRE_ROLL_SEC)
  active_hit_id = hit.id
  reaper.OnStopButton()
  reaper.SetEditCurPos(target, true, false)
  reaper.OnPlayButton()
end

local function ignore_hit(index)
  local h = hits[index]
  if not h then return end
  add_ignored_pos(h.pos)
  delete_marker_safe(h)
  table.remove(hits, index)
  if not is_recording and not waiting_final and #hits == 0 then
    show_window = false
  end
end

local function erase_hit(index)
  local h = hits[index]
  if not h then return end
  delete_marker_safe(h)
  table.remove(hits, index)
  if not is_recording and not waiting_final and #hits == 0 then
    show_window = false
  end
end

local function erase_all_hits()
  for i = #hits, 1, -1 do
    delete_marker_safe(hits[i])
  end
  hits = {}
  active_hit_id = nil
  if not is_recording and not waiting_final then
    show_window = false
  end
end

local function reset_ui_ctx()
  ctx, font_reg, font_med, font_title, logo_img = nil, nil, nil, nil, nil
end

local function init_ui_ctx()
  ctx = ImGui.CreateContext("StudiOS Dropout Monitor")
  local create_font = ImGui.CreateFontFromFile or ImGui.CreateFont
  if create_font then
    local f1 = io.open(FONT_REG_TTF, "r")
    if f1 then
      f1:close()
      local ok, fr = pcall(create_font, FONT_REG_TTF, 13)
      if ok and fr then ImGui.Attach(ctx, fr); font_reg = fr end
    end
    local f2 = io.open(FONT_MED_TTF, "r")
    if f2 then
      f2:close()
      local ok1, fm = pcall(create_font, FONT_MED_TTF, 13)
      if ok1 and fm then ImGui.Attach(ctx, fm); font_med = fm end
      local ok2, ft = pcall(create_font, FONT_MED_TTF, 15)
      if ok2 and ft then ImGui.Attach(ctx, ft); font_title = ft end
    end
  end
  local lf = io.open(LOGO_PNG, "r")
  if lf then
    lf:close()
    local ok, img = pcall(ImGui.CreateImage, LOGO_PNG)
    if ok and img then ImGui.Attach(ctx, img); logo_img = img end
  end
end

local function draw_ui()
  if not ctx then init_ui_ctx() end

  local win_h = (is_recording and #hits == 0) and 112 or (waiting_final and #hits == 0) and 112 or 268
  ImGui.SetNextWindowSize(ctx, 480, win_h, ImGui.Cond_FirstUseEver)

  -- StudiOS dark styling
  ImGui.PushStyleVar(ctx, ImGui.StyleVar_WindowRounding, 14)
  ImGui.PushStyleVar(ctx, ImGui.StyleVar_WindowPadding, 14, 12)
  ImGui.PushStyleVar(ctx, ImGui.StyleVar_WindowBorderSize, 1)
  ImGui.PushStyleVar(ctx, ImGui.StyleVar_ChildRounding, 9)
  ImGui.PushStyleVar(ctx, ImGui.StyleVar_FrameRounding, 7)
  ImGui.PushStyleVar(ctx, ImGui.StyleVar_FrameBorderSize, 1)
  ImGui.PushStyleVar(ctx, ImGui.StyleVar_FramePadding, 9, 4)
  ImGui.PushStyleVar(ctx, ImGui.StyleVar_ItemSpacing, 8, 7)

  ImGui.PushStyleColor(ctx, ImGui.Col_WindowBg, COL_BG0)
  ImGui.PushStyleColor(ctx, ImGui.Col_ChildBg, COL_PANEL)
  ImGui.PushStyleColor(ctx, ImGui.Col_Border, COL_LINE)
  ImGui.PushStyleColor(ctx, ImGui.Col_Text, COL_HI)
  ImGui.PushStyleColor(ctx, ImGui.Col_Button, COL_CARD)
  ImGui.PushStyleColor(ctx, ImGui.Col_ButtonHovered, COL_CARD_HOV)
  ImGui.PushStyleColor(ctx, ImGui.Col_ButtonActive, COL_SEL)
  ImGui.PushStyleColor(ctx, ImGui.Col_Separator, COL_LINE)

  if font_reg then ImGui.PushFont(ctx, font_reg) end

  local flags = ImGui.WindowFlags_NoTitleBar | ImGui.WindowFlags_NoFocusOnAppearing
  local visible, open = ImGui.Begin(ctx, "StudiOS Dropout Monitor###StudiOSDropout", true, flags)
  if visible then
    -- Custom StudiOS header bar (draggable anywhere on empty window bg)
    if logo_img then
      ImGui.Image(ctx, logo_img, 24, 13)
      ImGui.SameLine(ctx, 0, 8)
    end
    if font_title then ImGui.PushFont(ctx, font_title) end
    ImGui.TextColored(ctx, COL_HI, "Dropout Monitor")
    if font_title then ImGui.PopFont(ctx) end

    ImGui.SameLine(ctx)
    local mode_tag = is_recording and "REC" or waiting_final and "CHECKING" or "REVIEW"
    local mode_col = is_recording and (#hits > 0 and COL_RED or COL_GREEN)
      or waiting_final and COL_YELLOW or COL_MID
    ImGui.TextColored(ctx, mode_col, "· " .. mode_tag)

    -- Right-aligned close button
    local avail_w = ImGui.GetContentRegionAvail(ctx)
    if avail_w > 28 then
      ImGui.SameLine(ctx, ImGui.GetWindowWidth(ctx) - 36)
    else
      ImGui.SameLine(ctx)
    end
    ImGui.PushStyleColor(ctx, ImGui.Col_Button, 0x00000000)
    ImGui.PushStyleColor(ctx, ImGui.Col_Border, 0x00000000)
    ImGui.PushStyleColor(ctx, ImGui.Col_Text, COL_MID)
    if ImGui.SmallButton(ctx, "×") then
      open = false
    end
    ImGui.PopStyleColor(ctx, 3)

    -- Status card panel
    ImGui.Dummy(ctx, 0, 2)
    local panel_flags = ImGui.ChildFlags_Borders or 1
    if ImGui.BeginChild(ctx, "status_card", 0, 48, panel_flags) then
      local verdict_col = is_recording and (#hits == 0 and COL_GREEN or COL_RED)
        or waiting_final and COL_YELLOW or COL_RED
      local headline = is_recording and (#hits == 0 and "Recording clean" or (tostring(#hits) .. " dropout(s) detected"))
        or waiting_final and "Checking finished recording…"
        or (tostring(#hits) .. " dropout(s) to check")
      local subline = is_recording and status_text
        or waiting_final and "Running full-file check for quiet dropouts"
        or "Click Play to audition 1 s before each spot"

      if font_med then ImGui.PushFont(ctx, font_med) end
      ImGui.TextColored(ctx, verdict_col, "● ")
      ImGui.SameLine(ctx, 0, 2)
      ImGui.TextColored(ctx, COL_HI, headline)
      if font_med then ImGui.PopFont(ctx) end
      ImGui.TextColored(ctx, COL_MID, "   " .. subline)
      ImGui.EndChild(ctx)
    end

    -- Action bar + list (when there are hits)
    if #hits > 0 then
      local playing = (reaper.GetPlayState() & 1) == 1
      if playing then
        ImGui.PushStyleColor(ctx, ImGui.Col_Button, COL_ORANGE)
        ImGui.PushStyleColor(ctx, ImGui.Col_ButtonHovered, COL_ORANGE)
        ImGui.PushStyleColor(ctx, ImGui.Col_Text, COL_BG0)
        if ImGui.Button(ctx, "■ Stop") then
          reaper.OnStopButton()
        end
        ImGui.PopStyleColor(ctx, 3)
        ImGui.SameLine(ctx)
      end

      if ImGui.Button(ctx, "Erase All") then
        erase_all_hits()
      end

      if not is_recording and not waiting_final then
        ImGui.SameLine(ctx)
        ImGui.PushStyleColor(ctx, ImGui.Col_Button, COL_HI)
        ImGui.PushStyleColor(ctx, ImGui.Col_ButtonHovered, 0xE2E2E6FF)
        ImGui.PushStyleColor(ctx, ImGui.Col_Text, COL_BG0)
        if ImGui.Button(ctx, "Keep & Close") then
          open = false
        end
        ImGui.PopStyleColor(ctx, 3)
      end

      local ignored_count = #load_ignored()
      if ignored_count > 0 then
        ImGui.SameLine(ctx)
        ImGui.PushStyleColor(ctx, ImGui.Col_Text, COL_MID)
        if ImGui.Button(ctx, "Reset Ignored (" .. tostring(ignored_count) .. ")") then
          clear_ignored()
        end
        ImGui.PopStyleColor(ctx, 1)
      end

      -- Scrollable StudiOS list panel
      if ImGui.BeginChild(ctx, "hits_list", 0, 0, panel_flags) then
        local remove_idx, ignore_idx = nil, nil
        for i, h in ipairs(hits) do
          ImGui.PushID(ctx, h.id)
          local is_active = (active_hit_id == h.id) and playing

          -- Verdict pill / dot
          local b_col = h.severity == "red" and COL_RED
            or h.severity == "yellow" and COL_YELLOW or COL_ORANGE
          local b_txt = h.severity == "red" and "● RED"
            or h.severity == "yellow" and "▲ YEL" or "◆ XRUN"
          ImGui.TextColored(ctx, b_col, b_txt)
          ImGui.SameLine(ctx, 64)

          -- Timestamp & details
          if font_med then ImGui.PushFont(ctx, font_med) end
          ImGui.TextColored(ctx, is_active and COL_ORANGE or COL_HI, fmt_time(h.pos))
          if font_med then ImGui.PopFont(ctx) end
          ImGui.SameLine(ctx, 134)
          ImGui.TextColored(ctx, COL_MID, h.detail)

          -- Right-side action buttons
          ImGui.SameLine(ctx, 272)
          if not is_recording then
            if is_active then
              ImGui.PushStyleColor(ctx, ImGui.Col_Button, COL_ORANGE)
              ImGui.PushStyleColor(ctx, ImGui.Col_ButtonHovered, COL_ORANGE)
              ImGui.PushStyleColor(ctx, ImGui.Col_Text, COL_BG0)
            end
            if ImGui.SmallButton(ctx, "▶ -1s") then
              preview_hit(h)
            end
            if is_active then ImGui.PopStyleColor(ctx, 3) end
            ImGui.SameLine(ctx)
          end

          if ImGui.SmallButton(ctx, "Erase") then
            remove_idx = i
          end
          ImGui.SameLine(ctx)
          ImGui.PushStyleColor(ctx, ImGui.Col_Text, COL_MID)
          if ImGui.SmallButton(ctx, "Ignore") then
            ignore_idx = i
          end
          ImGui.PopStyleColor(ctx, 1)

          ImGui.PopID(ctx)
        end

        if ignore_idx then
          ignore_hit(ignore_idx)
        elseif remove_idx then
          erase_hit(remove_idx)
        end

        ImGui.EndChild(ctx)
      end
    end

    ImGui.End(ctx)
  end

  if font_reg then ImGui.PopFont(ctx) end
  ImGui.PopStyleColor(ctx, 8)
  ImGui.PopStyleVar(ctx, 8)

  if not open or not show_window then
    show_window = false
    reset_ui_ctx()
  end
end

-- Main lightweight defer loop
local function loop()
  local now = reaper.time_precise()
  local play_state = reaper.GetPlayState()
  local rec_now = (play_state & 4) == 4

  -- 1. Recording just started
  if rec_now and not is_recording then
    is_recording   = true
    waiting_final  = false
    show_window    = true
    hits           = {}
    active_hit_id  = nil
    rec_start_pos  = reaper.GetPlayPosition2()
    rec_origin_pos = nil
    prev_a_xrun, prev_m_xrun = reaper.GetUnderrunTime()
    status_text    = "Starting watcher..."
    start_helper()
  end

  -- 2. While recording: check REAPER xruns (0.001ms) + poll helper log every 0.25s
  if rec_now then
    if INCLUDE_XRUNS then
      local a, m, cur = reaper.GetUnderrunTime()
      if a > 0 and a ~= prev_a_xrun then
        local at = reaper.GetPlayPosition2() - (cur - a) / 1000.0
        add_or_merge_hit(at, nil, "xrun", "xrun", "audio xrun")
      end
      if m > 0 and m ~= prev_m_xrun then
        local at = reaper.GetPlayPosition2() - (cur - m) / 1000.0
        add_or_merge_hit(at, nil, "xrun", "xrun", "media xrun")
      end
      prev_a_xrun, prev_m_xrun = a, m
    end

    if now - last_poll_t >= POLL_INTERVAL then
      last_poll_t = now
      poll_helper_log()
    end
  end

  -- 3. Recording just stopped
  if is_recording and not rec_now then
    is_recording = false
    poll_helper_log() -- drain any pending lines

    local wav_path, exact_origin = find_last_recorded_item()
    realign_audio_hits(exact_origin)
    signal_helper_stop(wav_path)

    if RUN_FINAL_SCAN and wav_path then
      waiting_final = true
      final_wait_t0 = now
      status_text   = "Checking finished file..."
    else
      waiting_final = false
      cleanup_temp_files()
      if #hits == 0 then
        show_window = false
        reset_ui_ctx()
      end
    end
  end

  -- 4. Waiting for post-stop full-file check to finish
  if waiting_final then
    if now - last_poll_t >= 0.15 then
      last_poll_t = now
      poll_helper_log()
    end
    if waiting_final and (now - final_wait_t0 > FINAL_TIMEOUT) then
      waiting_final = false
      kill_helper()
      cleanup_temp_files()
      if #hits == 0 then
        show_window = false
        reset_ui_ctx()
      end
    end
  end

  -- 5. Render UI ONLY when recording, checking, or reviewing dropouts
  if show_window then
    draw_ui()
  end

  reaper.defer(loop)
end

reaper.atexit(function()
  kill_helper()
  cleanup_temp_files()
  reaper.SetToggleCommandState(SECTION_ID, CMD_ID, 0)
  reaper.RefreshToolbar2(SECTION_ID, CMD_ID)
end)

loop()
