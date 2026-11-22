-- @description MA3 Reaper Sync – MIDI-Noten als Sequenz-Tasten in einen grandMA3-Timecode
-- @version 1.0
-- @about
--   Jede MIDI-Note wird einer Sequenz zugeordnet, die Velocity entscheidet die Taste
--   (Go+, Temp, Flash, Top …). Note-Start = Press, Note-Ende = Release (bei Temp/Flash/Swop).
--   Übertragung live per OSC an das grandMA3-Plugin "ReaperSync" oder als Datei.

local SCRIPT_DIR = debug.getinfo(1, "S").source:match("^@(.*[/\\])") or ""
package.path = SCRIPT_DIR .. "?.lua;" .. package.path
local core = require("ma3sync_core")

if not reaper.ImGui_CreateContext then
  reaper.MB("Dieses Skript braucht die Erweiterung ReaImGui (über ReaPack installieren).", "MA3 Reaper Sync", 0)
  return
end
-- Natives ReaImGui-API: ImGui.Begin → reaper.ImGui_Begin, Konstanten (Cond_…, TableFlags_…) als Werte.
-- Bewusst ohne das imgui.lua aus ReaPack, das nicht jede Installation mitbringt.
local ImGui = setmetatable({}, {
  __index = function(t, k)
    local v = reaper["ImGui_" .. k]
    if v == nil then error("ReaImGui kennt " .. k .. " nicht – bitte ReaImGui aktualisieren.", 2) end
    if type(v) == "function" and k:find("_") then v = v() end -- Konstante
    rawset(t, k, v)
    return v
  end,
})

local SECTION = "MA3Sync"
local SEP = package.config:sub(1, 1)

---------------------------------------------------------------------------
-- UDP-Versand
---------------------------------------------------------------------------

local udp, transport = nil, "keiner"
do
  local res = reaper.GetResourcePath()
  local dirs = {
    SCRIPT_DIR,
    SCRIPT_DIR .. "lib" .. SEP,
    res .. "/Scripts/MArkers/v7/requirements/",            -- LuaSocket aus MA Tools MArkers
    res .. "/Scripts/Mavriq ReaScript Repository/Various/Mavriq-Lua-Sockets/",
  }
  for _, d in ipairs(dirs) do
    package.path = package.path .. ";" .. d .. "?.lua"
    package.cpath = package.cpath .. ";" .. d .. "?.so;" .. d .. "?.dll"
  end
  local ok, socket = pcall(require, "socket")
  if not ok then ok, socket = pcall(require, "socket.core") end
  if ok and socket and socket.udp then
    udp = socket.udp()
    transport = "LuaSocket"
    core.sleep = socket.sleep
  elseif SEP == "/" then
    transport = "nc (ohne LuaSocket)"
  end
end

local function shell_quote(s) return "'" .. tostring(s):gsub("'", "'\\''") .. "'" end

local function send_packets(ip, port, packets)
  if udp then
    for i, p in ipairs(packets) do
      local ok, e = udp:sendto(p, ip, port)
      if not ok then return false, "UDP-Fehler: " .. tostring(e) end
      if i < #packets and core.sleep then core.sleep(0.003) end
    end
    return true
  end
  if transport == "keiner" then return false, "Kein UDP-Versand möglich (LuaSocket fehlt)." end
  -- Fallback ohne LuaSocket (macOS/Linux): Pakete als Hex-Zeilen, ein Shell-Skript schickt sie
  -- im Hintergrund der Reihe nach mit nc raus (macOS bringt nc und xxd mit).
  local hex = os.tmpname()
  local fh = io.open(hex, "w")
  if not fh then return false, "Temp-Datei nicht schreibbar." end
  for _, p in ipairs(packets) do fh:write((p:gsub(".", function(c) return string.format("%02x", c:byte()) end)), "\n") end
  fh:close()
  local sh = hex .. ".sh"
  fh = io.open(sh, "w")
  fh:write("while read l; do printf '%s' \"$l\" | xxd -r -p | nc -u -w0 ", shell_quote(ip), " ", math.floor(port),
    "; done < ", shell_quote(hex), "\nrm -f ", shell_quote(hex), " ", shell_quote(sh), "\n")
  fh:close()
  os.execute("/bin/sh " .. shell_quote(sh) .. " >/dev/null 2>&1 &")
  return true
end

---------------------------------------------------------------------------
-- Einstellungen
---------------------------------------------------------------------------

local S -- aktuelle Einstellungen

local DEFAULTS = {
  ip = "127.0.0.1", port = 8000, prefix = "", plugin = "ReaperSync",
  tc_no = 101, tc_name = "", seq_base = 101, track_filter = "", skip_muted = true, skip_muted_tracks = false,
  tc_mode = "auto", tc_manual = "00:00:00:00", live = false,
  file_path = "",
}
local GLOBAL_KEYS = { ip = true, port = true, prefix = true, plugin = true }

local function proj_name()
  local name = reaper.GetProjectName(0, "")
  return (name:gsub("%.[Rr][Pp][Pp]$", ""))
end

local function load_settings()
  S = {}
  for k, v in pairs(DEFAULTS) do
    local raw
    if GLOBAL_KEYS[k] then
      raw = reaper.GetExtState(SECTION, k)
    else
      local _, r = reaper.GetProjExtState(0, SECTION, k)
      raw = r
    end
    if raw == nil or raw == "" then
      S[k] = v
    elseif type(v) == "number" then
      S[k] = tonumber(raw) or v
    elseif type(v) == "boolean" then
      S[k] = raw == "1"
    else
      S[k] = raw
    end
  end
  if S.tc_name == "" then S.tc_name = proj_name() end
  local _, z = reaper.GetProjExtState(0, SECTION, "zones")
  S.zones = core.parse_zones(z)
  local _, m = reaper.GetProjExtState(0, SECTION, "mapping")
  S.mapping = core.parse_mapping(m)
end

local function save_settings()
  for k, v in pairs(DEFAULTS) do
    local val = S[k]
    if type(v) == "boolean" then val = val and "1" or "0" end
    if GLOBAL_KEYS[k] then
      reaper.SetExtState(SECTION, k, tostring(val), true)
    else
      reaper.SetProjExtState(0, SECTION, k, tostring(val))
    end
  end
  reaper.SetProjExtState(0, SECTION, "zones", core.serialize_zones(S.zones))
  reaper.SetProjExtState(0, SECTION, "mapping", core.serialize_mapping(S.mapping))
end

---------------------------------------------------------------------------
-- Projekt lesen
---------------------------------------------------------------------------

local NOTE_NAMES = { "C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B" }
local function pitch_name(p) return NOTE_NAMES[p % 12 + 1] .. (p // 12 - 1) end

-- Sucht ein LTC-Generator-Item: Projektzeit → Timecode
local function detect_ltc()
  for i = 0, reaper.CountMediaItems(0) - 1 do
    local item = reaper.GetMediaItem(0, i)
    local take = reaper.GetActiveTake(item)
    local typ = take and reaper.GetMediaSourceType(reaper.GetMediaItemTake_Source(take), "") or ""
    if not (typ == "MIDI" or typ == "MIDIPOOL" or typ == "VIDEO" or typ == "WAVE" or typ == "MP3"
        or typ == "FLAC" or typ == "OGG" or typ == "VORBIS" or typ == "OPUS" or typ == "EMPTY") then
      local _, chunk = reaper.GetItemStateChunk(item, "", false)
      local start = chunk:match("<SOURCE LTC.-STARTTIME ([%d%.]+)")
      if start then
        local fps = tonumber(chunk:match("<SOURCE LTC.-FRAMERATE ([%d%.]+)")) or 25
        local pos = reaper.GetMediaItemInfo_Value(item, "D_POSITION")
        return tonumber(start) - pos, fps
      end
    end
  end
  return nil
end

-- Liefert Offset (Timecode bei Projektzeit 0), Framerate und Quelle
local function tc_offset()
  local fps = 25
  if S.tc_mode == "manual" then return core.parse_tc(S.tc_manual, fps), fps, "manuell" end
  local off, ltc_fps = detect_ltc()
  if off then return off, ltc_fps, "LTC-Item" end
  local frate = reaper.TimeMap_curFrameRate(0)
  return reaper.GetProjectTimeOffset(0, false), (frate and frate > 0) and frate or fps, "Projekt-Offset"
end

local function collect_notes()
  local notes, pitches = {}, {}
  local filter = S.track_filter:lower()
  for ti = 0, reaper.CountTracks(0) - 1 do
    local tr = reaper.GetTrack(0, ti)
    local _, tname = reaper.GetTrackName(tr)
    local track_ok = (filter == "" or tname:lower():find(filter, 1, true))
      and not (S.skip_muted_tracks and reaper.GetMediaTrackInfo_Value(tr, "B_MUTE") == 1)
    for ii = 0, track_ok and reaper.CountTrackMediaItems(tr) - 1 or -1 do
      local item = reaper.GetTrackMediaItem(tr, ii)
      local take = reaper.GetActiveTake(item)
      if take and reaper.TakeIsMIDI(take)
          and not (S.skip_muted and reaper.GetMediaItemInfo_Value(item, "B_MUTE") == 1) then
        local pos = reaper.GetMediaItemInfo_Value(item, "D_POSITION")
        local item_end = pos + reaper.GetMediaItemInfo_Value(item, "D_LENGTH")
        local looped = reaper.GetMediaItemInfo_Value(item, "B_LOOPSRC") == 1
        local src_len, is_qn = reaper.GetMediaSourceLength(reaper.GetMediaItemTake_Source(take))
        local ppq_per_qn = reaper.MIDI_GetPPQPosFromProjQN(take, 1) - reaper.MIDI_GetPPQPosFromProjQN(take, 0)
        local src_ppq = is_qn and src_len * ppq_per_qn or 0
        local _, n_notes = reaper.MIDI_CountEvts(take)
        local k = 0
        while true do
          local off = k * src_ppq
          if k > 0 and (not looped or src_ppq <= 0
              or reaper.MIDI_GetProjTimeFromPPQPos(take, off) >= item_end - core.EPS or k > 10000) then
            break
          end
          for ni = 0, n_notes - 1 do
            local _, _, muted, sp, ep, chan, pitch, vel = reaper.MIDI_GetNote(take, ni)
            if not (muted and S.skip_muted) then
              local s = reaper.MIDI_GetProjTimeFromPPQPos(take, sp + off)
              local e = reaper.MIDI_GetProjTimeFromPPQPos(take, ep + off)
              if s >= pos - core.EPS and s < item_end - core.EPS then
                local label = reaper.GetTrackMIDINoteNameEx(0, tr, pitch, chan)
                notes[#notes + 1] = { pitch = pitch, vel = vel, start = s, stop = math.min(e, item_end), label = label }
                local p = pitches[pitch]
                if not p then
                  p = { count = 0, label = label, tracks = {}, vmin = 127, vmax = 0 }
                  pitches[pitch] = p
                end
                p.count = p.count + 1
                p.label = p.label or label
                p.tracks[tname ~= "" and tname or ("Spur " .. (ti + 1))] = true
                p.vmin, p.vmax = math.min(p.vmin, vel), math.max(p.vmax, vel)
              end
            end
          end
          k = k + 1
        end
      end
    end
  end
  return notes, pitches
end

---------------------------------------------------------------------------
-- Zustand
---------------------------------------------------------------------------

local R = {      -- Ergebnis der letzten Analyse
  tracks = {}, stats = { notes = 0, events = 0, skipped = 0 }, pitches = {},
  offset = 0, fps = 25, tc_source = "", time0 = 0, payloads = {}, signature = "",
}
local status = { text = "", ok = true, time = 0 }
local last_sent_sig = nil

local function set_status(ok, fmt, ...)
  status.ok, status.text, status.time = ok, string.format(fmt, ...), reaper.time_precise()
end

local function analyze()
  local notes, pitches = collect_notes()
  local offset, fps, src = tc_offset()
  local time0 = 0
  if offset < 0 then time0, offset = -offset, 0 end -- LTC beginnt erst nach Projektstart
  local tracks, stats = core.build(notes, S.mapping, S.zones, { seq_base = S.seq_base, time0 = time0 })
  local dur = math.max(reaper.GetProjectLength(0) - time0, 1)
  for _, t in ipairs(tracks) do
    local last = t.events[#t.events]
    if last and last.time + 1 > dur then dur = last.time + 1 end
  end
  local info = { tc_no = S.tc_no, tc_name = S.tc_name, offset = offset, duration = dur, sid = "000000" }
  local payloads = core.make_payloads(tracks, info)
  R.tracks, R.stats, R.pitches = tracks, stats, pitches
  R.offset, R.fps, R.tc_source, R.time0, R.duration = offset, fps, src, time0, dur
  R.signature = table.concat(payloads, "\n")
end

local function fresh_payloads()
  local info = { tc_no = S.tc_no, tc_name = S.tc_name, offset = R.offset, duration = R.duration }
  return core.make_payloads(R.tracks, info)
end

local function send_now()
  local payloads, sid = fresh_payloads()
  local addr = core.osc_address(S.prefix)
  local packets = {}
  for i, p in ipairs(payloads) do packets[i] = core.osc_message(addr, core.command(S.plugin, p)) end
  local ok, e = send_packets(S.ip, S.port, packets)
  if ok then
    last_sent_sig = R.signature
    set_status(true, "%s  gesendet: %d Tracks, %d Events (%d Pakete, %s) → %s:%d",
      os.date("%H:%M:%S"), #R.tracks, R.stats.events, #packets, sid, S.ip, S.port)
  else
    set_status(false, "%s", e)
  end
end

local function send_ping()
  local p = core.osc_message(core.osc_address(S.prefix), (core.command(S.plugin, ""):gsub(' ""$', "")))
  local ok, e = send_packets(S.ip, S.port, { p })
  if ok then set_status(true, "Test gesendet – im MA Command Line History sollte \"[ReaperSync] Bereit\" stehen.")
  else set_status(false, "%s", e) end
end

local function default_file_path()
  local home = os.getenv("HOME") or ""
  local lib = home .. "/MALightingTechnology/gma3_library"
  if reaper.EnumerateSubdirectories(lib, 0) then
    return lib .. "/reaper_sync.txt"
  end
  local dir = reaper.GetProjectPath("")
  return dir .. SEP .. "reaper_sync.txt"
end

local function write_file()
  local path = S.file_path ~= "" and S.file_path or default_file_path()
  local payloads = fresh_payloads()
  local fh = io.open(path, "w")
  if not fh then return set_status(false, "Kann %s nicht schreiben.", path) end
  fh:write("# MA3 Reaper Sync – ", proj_name(), " – ", os.date("%Y-%m-%d %H:%M:%S"), "\n")
  fh:write("# In grandMA3: Plugin \"ReaperSync\" \"LOAD\"  (Datei in gma3_library)\n")
  for _, p in ipairs(payloads) do fh:write(p, "\n") end
  fh:close()
  set_status(true, "Datei geschrieben: %s", path)
end

---------------------------------------------------------------------------
-- UI
---------------------------------------------------------------------------

local ctx = ImGui.CreateContext("MA3 Reaper Sync")
local COL_OK, COL_ERR, COL_DIM = 0x7FD17FFF, 0xFF6B6BFF, 0x9A9A9AFF
local TOKEN_COLORS = {
  ["Go+"] = 0x5BC0EBFF, Temp = 0xFDE74CFF, Flash = 0xFA7921FF, Top = 0x9BC53DFF,
  Swop = 0xE55934FF, Toggle = 0xC792EAFF, ["Go-"] = 0x5B8BEBFF, On = 0xA0E0A0FF, Off = 0xE0A0A0FF,
}

local changed = false
local function mark(rv) if rv then changed = true end return rv end

local function token_combo(id, current, allow_auto)
  local preview = current == "auto" and "Auto (Velocity)" or current
  local result = current
  ImGui.SetNextItemWidth(ctx, -1)
  if ImGui.BeginCombo(ctx, id, preview) then
    if allow_auto and ImGui.Selectable(ctx, "Auto (Velocity)", current == "auto") then result = "auto" end
    for _, t in ipairs(core.TOKENS) do
      local lbl = t.name .. (t.release and "  (Press + Release)" or "")
      if ImGui.Selectable(ctx, lbl, current == t.name) then result = t.name end
    end
    ImGui.EndCombo(ctx)
  end
  return result ~= current, result
end

local function draw()
  changed = false
  ImGui.TextColored(ctx, COL_DIM, string.format("Versand: %s   ·   Projekt: %s", transport, proj_name()))

  -- Verbindung
  if ImGui.CollapsingHeader(ctx, "Verbindung zu grandMA3", nil, ImGui.TreeNodeFlags_DefaultOpen) then
    local rv
    ImGui.SetNextItemWidth(ctx, 150); rv, S.ip = ImGui.InputText(ctx, "IP", S.ip); mark(rv)
    ImGui.SameLine(ctx)
    ImGui.SetNextItemWidth(ctx, 100); rv, S.port = ImGui.InputInt(ctx, "Port", S.port, 0); mark(rv)
    ImGui.SameLine(ctx)
    ImGui.SetNextItemWidth(ctx, 90); rv, S.prefix = ImGui.InputText(ctx, "OSC-Prefix", S.prefix); mark(rv)
    ImGui.SameLine(ctx)
    ImGui.SetNextItemWidth(ctx, 110); rv, S.plugin = ImGui.InputText(ctx, "Plugin", S.plugin); mark(rv)
    ImGui.SameLine(ctx)
    if ImGui.Button(ctx, "Test") then send_ping() end
    ImGui.TextColored(ctx, COL_DIM, "MA: Menu › In & Out › OSC: Enable Input, Zeile mit Port, Mode UDP, Receive Command = Yes.")
  end

  -- Timecode
  if ImGui.CollapsingHeader(ctx, "Timecode", nil, ImGui.TreeNodeFlags_DefaultOpen) then
    local rv
    ImGui.SetNextItemWidth(ctx, 100); rv, S.tc_no = ImGui.InputInt(ctx, "Timecode-Nr.", S.tc_no, 0); mark(rv)
    if ImGui.IsItemHovered(ctx) then
      ImGui.SetTooltip(ctx, "Vorhandener Timecode: nur die Tracks der gemappten Sequenzen werden befüllt, alles andere bleibt.\n"
        .. "Neuer Timecode: wird mit Offset, Dauer und TrackGroup \"Reaper\" angelegt.")
    end
    ImGui.SameLine(ctx)
    ImGui.SetNextItemWidth(ctx, 220); rv, S.tc_name = ImGui.InputText(ctx, "Name", S.tc_name); mark(rv)

    ImGui.SetNextItemWidth(ctx, 200)
    if ImGui.BeginCombo(ctx, "TC-Start", S.tc_mode == "manual" and "Manuell" or "Automatisch") then
      if ImGui.Selectable(ctx, "Automatisch (LTC-Item / Projekt-Offset)", S.tc_mode ~= "manual") then S.tc_mode = "auto"; changed = true end
      if ImGui.Selectable(ctx, "Manuell", S.tc_mode == "manual") then S.tc_mode = "manual"; changed = true end
      ImGui.EndCombo(ctx)
    end
    ImGui.SameLine(ctx)
    if S.tc_mode == "manual" then
      ImGui.SetNextItemWidth(ctx, 120); rv, S.tc_manual = ImGui.InputText(ctx, "hh:mm:ss:ff bei Projektzeit 0", S.tc_manual); mark(rv)
    else
      ImGui.Text(ctx, string.format("%s @ %g fps  (%s)", core.format_tc(R.offset, R.fps), R.fps, R.tc_source))
    end
    if R.time0 > 0 then
      ImGui.TextColored(ctx, COL_DIM, string.format("LTC startet bei Projektzeit %.3f s – davor liegende Noten landen auf 0.", R.time0))
    end

    ImGui.SetNextItemWidth(ctx, 200); rv, S.track_filter = ImGui.InputText(ctx, "Spurfilter (Name enthält)", S.track_filter); mark(rv)
    ImGui.SameLine(ctx)
    rv, S.skip_muted = ImGui.Checkbox(ctx, "Gemutete Items/Noten ignorieren", S.skip_muted); mark(rv)
    ImGui.SameLine(ctx)
    rv, S.skip_muted_tracks = ImGui.Checkbox(ctx, "Gemutete Spuren ignorieren", S.skip_muted_tracks); mark(rv)
    if ImGui.IsItemHovered(ctx) then
      ImGui.SetTooltip(ctx, "MIDI-Spuren für Licht sind oft stumm geschaltet – deshalb standardmäßig aus.")
    end
  end

  -- Velocity-Zonen
  if ImGui.CollapsingHeader(ctx, "Velocity → Taste", nil, ImGui.TreeNodeFlags_DefaultOpen) then
    local flags = ImGui.TableFlags_Borders | ImGui.TableFlags_RowBg
    if ImGui.BeginTable(ctx, "zones", 4, flags) then
      ImGui.TableSetupColumn(ctx, "von", ImGui.TableColumnFlags_WidthFixed, 70)
      ImGui.TableSetupColumn(ctx, "bis", ImGui.TableColumnFlags_WidthFixed, 70)
      ImGui.TableSetupColumn(ctx, "Taste", ImGui.TableColumnFlags_WidthStretch)
      ImGui.TableSetupColumn(ctx, "", ImGui.TableColumnFlags_WidthFixed, 24)
      ImGui.TableHeadersRow(ctx)
      local remove
      for i, z in ipairs(S.zones) do
        ImGui.PushID(ctx, "z" .. i)
        ImGui.TableNextRow(ctx)
        ImGui.TableNextColumn(ctx); ImGui.SetNextItemWidth(ctx, -1)
        local rv, v = ImGui.InputInt(ctx, "##min", z.min, 0)
        if rv then z.min = math.max(1, math.min(127, v)); changed = true end
        ImGui.TableNextColumn(ctx); ImGui.SetNextItemWidth(ctx, -1)
        rv, v = ImGui.InputInt(ctx, "##max", z.max, 0)
        if rv then z.max = math.max(1, math.min(127, v)); changed = true end
        ImGui.TableNextColumn(ctx)
        local rv2, tok = token_combo("##tok", z.token, false)
        if rv2 then z.token = tok; changed = true end
        ImGui.TableNextColumn(ctx)
        if ImGui.SmallButton(ctx, "x") then remove = i end
        ImGui.PopID(ctx)
      end
      ImGui.EndTable(ctx)
      if remove then table.remove(S.zones, remove); changed = true end
    end
    if ImGui.SmallButton(ctx, "+ Zone") then
      S.zones[#S.zones + 1] = { min = 1, max = 1, token = "Go+" }; changed = true
    end
    ImGui.SameLine(ctx)
    if ImGui.SmallButton(ctx, "Standard") then S.zones = core.default_zones(); changed = true end
    ImGui.SameLine(ctx)
    ImGui.TextColored(ctx, COL_DIM, "Temp/Flash/Swop: Note-Start = Press, Note-Ende = Release")
  end

  -- Noten → Sequenzen
  if ImGui.CollapsingHeader(ctx, "Noten → Sequenzen", nil, ImGui.TreeNodeFlags_DefaultOpen) then
    local rv
    ImGui.SetNextItemWidth(ctx, 100); rv, S.seq_base = ImGui.InputInt(ctx, "Sequenz für Note 0 (Standard = Basis + Notennummer)", S.seq_base, 0); mark(rv)

    local list = {}
    local seen = {}
    for p in pairs(R.pitches) do list[#list + 1] = p; seen[p] = true end
    for p in pairs(S.mapping) do if not seen[p] then list[#list + 1] = p end end
    table.sort(list)

    local flags = ImGui.TableFlags_Borders | ImGui.TableFlags_RowBg | ImGui.TableFlags_ScrollY
    local h = math.min(28 + 26 * #list, 320)
    if #list == 0 then
      ImGui.TextColored(ctx, COL_DIM, "Keine MIDI-Noten gefunden.")
    elseif ImGui.BeginTable(ctx, "map", 6, flags, 0, h) then
      ImGui.TableSetupScrollFreeze(ctx, 0, 1)
      ImGui.TableSetupColumn(ctx, "Aktiv", ImGui.TableColumnFlags_WidthFixed, 40)
      ImGui.TableSetupColumn(ctx, "Note", ImGui.TableColumnFlags_WidthStretch)
      ImGui.TableSetupColumn(ctx, "Anzahl", ImGui.TableColumnFlags_WidthFixed, 50)
      ImGui.TableSetupColumn(ctx, "Velocity", ImGui.TableColumnFlags_WidthFixed, 65)
      ImGui.TableSetupColumn(ctx, "Sequenz", ImGui.TableColumnFlags_WidthFixed, 80)
      ImGui.TableSetupColumn(ctx, "Taste", ImGui.TableColumnFlags_WidthFixed, 170)
      ImGui.TableHeadersRow(ctx)
      for _, p in ipairs(list) do
        local info = R.pitches[p]
        local m = S.mapping[p] or { enabled = true, token = "auto" }
        ImGui.PushID(ctx, "p" .. p)
        ImGui.TableNextRow(ctx)
        ImGui.TableNextColumn(ctx)
        local en
        rv, en = ImGui.Checkbox(ctx, "##en", m.enabled ~= false)
        if rv then m.enabled = en; S.mapping[p] = m; changed = true end
        ImGui.TableNextColumn(ctx)
        local name = string.format("%3d  %-4s  %s", p, pitch_name(p), (info and info.label) or m.label or "")
        if info then
          ImGui.Text(ctx, name)
          if ImGui.IsItemHovered(ctx) then
            local tr = {}
            for t in pairs(info.tracks) do tr[#tr + 1] = t end
            ImGui.SetTooltip(ctx, "Spuren: " .. table.concat(tr, ", "))
          end
        else
          ImGui.TextColored(ctx, COL_DIM, name .. "  (nicht im Projekt)")
        end
        ImGui.TableNextColumn(ctx)
        ImGui.Text(ctx, info and tostring(info.count) or "–")
        ImGui.TableNextColumn(ctx)
        ImGui.Text(ctx, info and (info.vmin == info.vmax and tostring(info.vmin) or (info.vmin .. "–" .. info.vmax)) or "–")
        ImGui.TableNextColumn(ctx); ImGui.SetNextItemWidth(ctx, -1)
        local seq
        rv, seq = ImGui.InputInt(ctx, "##seq", m.seq or (S.seq_base + p), 0)
        if rv then m.seq = math.max(1, seq); S.mapping[p] = m; changed = true end
        ImGui.TableNextColumn(ctx)
        local rv2, tok = token_combo("##tok", m.token or "auto", true)
        if rv2 then m.token = tok; S.mapping[p] = m; changed = true end
        if info and info.label then m.label = info.label end
        ImGui.PopID(ctx)
      end
      ImGui.EndTable(ctx)
    end
  end

  -- Vorschau
  if ImGui.CollapsingHeader(ctx, string.format("Vorschau: %d Tracks · %d Events · %d Noten%s###preview",
      #R.tracks, R.stats.events, R.stats.notes,
      R.stats.skipped > 0 and (" · " .. R.stats.skipped .. " ignoriert") or "")) then
    for _, t in ipairs(R.tracks) do
      if ImGui.TreeNode(ctx, string.format("Sequenz %d  %s  (%d Events)###t%d", t.seq, t.label, #t.events, t.seq)) then
        for _, e in ipairs(t.events) do
          ImGui.TextColored(ctx, TOKEN_COLORS[e.token] or 0xFFFFFFFF,
            string.format("%s   %-6s %s", core.format_tc(e.time + R.offset, R.fps), e.token, e.on and "Press" or "Release"))
        end
        ImGui.TreePop(ctx)
      end
    end
  end

  ImGui.Separator(ctx)
  if ImGui.Button(ctx, "Jetzt an MA senden") then send_now() end
  ImGui.SameLine(ctx)
  local rv
  rv, S.live = ImGui.Checkbox(ctx, "Live-Sync", S.live); mark(rv)
  if rv and S.live then last_sent_sig = nil end
  ImGui.SameLine(ctx)
  if ImGui.Button(ctx, "Datei schreiben") then write_file() end
  ImGui.SameLine(ctx)
  ImGui.SetNextItemWidth(ctx, -1)
  rv, S.file_path = ImGui.InputTextWithHint(ctx, "##file", default_file_path(), S.file_path); mark(rv)

  if status.text ~= "" then
    ImGui.TextColored(ctx, status.ok and COL_OK or COL_ERR, status.text)
  end
  if S.live and last_sent_sig == R.signature then
    ImGui.TextColored(ctx, COL_DIM, "Live-Sync aktiv – MA ist auf dem Stand des Projekts.")
  end
end

---------------------------------------------------------------------------
-- Loop
---------------------------------------------------------------------------

local cur_proj, last_change, dirty_since = nil, -1, nil

-- Ein UI-Frame; gibt false zurück, wenn das Fenster geschlossen wurde.
local function frame()
  local proj = reaper.EnumProjects(-1)
  if proj ~= cur_proj then
    if cur_proj and S then save_settings() end
    cur_proj = proj
    load_settings()
    last_change, last_sent_sig = -1, nil
  end

  local now = reaper.time_precise()
  local sc = reaper.GetProjectStateChangeCount(0)
  if sc ~= last_change then last_change, dirty_since = sc, now end

  ImGui.SetNextWindowSize(ctx, 760, 720, ImGui.Cond_FirstUseEver)
  local visible, open = ImGui.Begin(ctx, "MA3 Reaper Sync", true)
  if visible then
    draw()
    ImGui.End(ctx)
  end
  if changed then
    changed = false
    save_settings()
    dirty_since = now
  end

  -- Analyse entprellt, damit Ziehen im MIDI-Editor nicht dauernd sendet
  if dirty_since and now - dirty_since > 0.25 then
    dirty_since = nil
    analyze()
    if S.live and R.signature ~= last_sent_sig then send_now() end
  end
  return open
end

local function loop()
  if frame() then
    reaper.defer(loop)
  else
    save_settings()
  end
end

load_settings()
analyze()

-- Test-Hook (tests/reaper_e2e.lua); im normalen Betrieb nil
if MA3SYNC_TEST then
  MA3SYNC_TEST.api = {
    S = function() return S end, R = R, analyze = analyze, send_now = send_now, write_file = write_file,
    frame = frame, save_settings = save_settings, status = status, transport = transport,
    force_fallback = function() udp = nil; transport = "nc (ohne LuaSocket)" end,
  }
  return
end

reaper.defer(loop)
