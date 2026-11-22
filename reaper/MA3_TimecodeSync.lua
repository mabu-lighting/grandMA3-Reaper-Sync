-- @description MA3 Timecode Sync – Marker als Main-Sequenz, MIDI-Noten als Bumps, live nach grandMA3
-- @version 2.0
-- @about
--   Reaper-Marker werden zu Cues einer Main-Sequenz (Go+/Goto im Timecode),
--   MIDI-Noten zu Bumps auf Sequenzen mit festem Trigger (Top, Go+, Goto, Temp, Flash, Swop, On, Off, Toggle).
--   Übertragung über einen eigenen UDP-Socket an das grandMA3-Plugin "ReaperSync".

local SCRIPT_DIR = debug.getinfo(1, "S").source:match("^@(.*[/\\])") or ""
package.path = SCRIPT_DIR .. "?.lua;" .. package.path
local core = require("ma3ts.core")
local json = require("ma3ts.json")
local netlib = require("ma3ts.net")
local artnet = require("ma3ts.artnet")

if not reaper.ImGui_CreateContext then
  reaper.MB("Dieses Skript braucht die Erweiterung ReaImGui (über ReaPack installieren).", "MA3 Timecode Sync", 0)
  return
end

-- Natives ReaImGui-API: ImGui.Begin → reaper.ImGui_Begin, Konstanten als Werte
local ImGui = setmetatable({}, {
  __index = function(t, k)
    local v = reaper["ImGui_" .. k]
    if v == nil then error("ReaImGui kennt " .. k .. " nicht – bitte ReaImGui aktualisieren.", 2) end
    -- Konstanten (Col_…, StyleVar_…, TableFlags_…) sind Funktionen ohne Argumente; Objekt-Methoden nicht
    local fn_prefix = k:match("^(%w+)_")
    if type(v) == "function" and fn_prefix and fn_prefix ~= "DrawList" and fn_prefix ~= "ListClipper"
        and fn_prefix ~= "Viewport" and fn_prefix ~= "TextFilter" and fn_prefix ~= "Image" and fn_prefix ~= "Function" then
      v = v()
    end
    rawset(t, k, v)
    return v
  end,
})

local SECTION = "MA3TimecodeSync"

---------------------------------------------------------------------------
-- Einstellungen
---------------------------------------------------------------------------

local S -- Einstellungen des aktiven Song-Projekts (im RPP gespeichert)
local G -- globale Einstellungen (Netzwerk: gelten für alle Songs am Ort)
local S_proj -- Projekt, zu dem S gehört

local function default_settings()
  return {
    project_id = nil,           -- eindeutige ID dieses Song-Projekts (auch in MA hinterlegt)
    project_name = "",          -- z. B. "Opening": ergibt "Main - Opening", "Clap - Opening"
    tag = "",                   -- Tag in MA für alle Sequenzen des Projekts ("" = keiner)
    project_path = "",          -- Dateipfad beim letzten Speichern (erkennt Kopien)
    tc_no = nil,                -- bewusst kein Standard: neue Projekte haben kein Ziel
    main = { enabled = true, seq = nil, trigger = "Go+" },
    bumps = {},                 -- ["pitch"] = { seq=, trigger=, cue=, enabled= }
    tc_mode = "auto", tc_manual = "00:00:00:00",
    track_filter = "", skip_muted = true, skip_muted_tracks = false, skip_hash_markers = true,
    live = false,
    artnet_rate = "auto",       -- Bildrate des Art-Net-Timecodes: auto | 24 | 25 | 29.97 | 30
    tc_slot = "keep",           -- TC-Slot des MA-Timecodes: keep | internal | selected | 1..16
    tc_offset_mode = "keep",    -- Offset TC Slot in MA: keep | start (TC-Start aus Reaper) | custom
    tc_offset_custom = "00:00:00:00",
  }
end

local function default_global()
  return {
    ip = "127.0.0.1", port = 9300,
    key = "",                   -- gemeinsamer Schlüssel mit dem MA-Plugin ("" = ohne Schlüssel)
    artnet = { enabled = false, target = "ma", broadcast = "2.255.255.255", custom = "", scrub = true },
  }
end

local function project_name(proj)
  return (reaper.GetProjectName(proj or 0, ""):gsub("%.[Rr][Pp][Pp]$", ""))
end

local function project_path(proj)
  for i = 0, 200 do
    local p, path = reaper.EnumProjects(i)
    if not p then return "" end
    if p == proj then return path or "" end
  end
  return ""
end

-- Lädt immer aus dem Projekt selbst. S._pending sperrt den Sync, bis der Nutzer entschieden hat:
--   "legacy": eingerichtet ohne Projekt-ID (ältere Version), Einstellungen könnten fremd sein
--   "copy":   Datei liegt woanders als beim letzten Speichern (Kopie, "Speichern unter", verschoben)
local function load_settings(proj)
  S_proj = proj or reaper.EnumProjects(-1)
  S = default_settings()
  local has, raw = reaper.GetProjExtState(S_proj, SECTION, "settings")
  local ok, saved = pcall(json.decode, (has > 0 and raw ~= "") and raw or "{}")
  local had_settings = ok and type(saved) == "table" and next(saved) ~= nil
  if had_settings then
    for k, v in pairs(saved) do S[k] = v end
  end
  if type(S.main) ~= "table" then S.main = { enabled = true, trigger = "Go+" } end
  if type(S.bumps) ~= "table" then S.bumps = {} end
  if S.project_name == "" then S.project_name = project_name(S_proj) end
  if had_settings and not S.project_id then
    S._pending, S.live = "legacy", false
  elseif S.project_id and S.project_path ~= "" and project_path(S_proj) ~= "" and S.project_path ~= project_path(S_proj) then
    S._pending = "copy"
  end
  G = default_global()
  local okg, gsaved = pcall(json.decode, reaper.GetExtState(SECTION, "global"))
  if okg and type(gsaved) == "table" then
    for k, v in pairs(gsaved) do
      if type(v) == "table" and type(G[k]) == "table" then for k2, v2 in pairs(v) do G[k][k2] = v2 end else G[k] = v end
    end
  else
    -- ältere Version: nur IP/Port
    local gip, gport = reaper.GetExtState(SECTION, "ip"), tonumber(reaper.GetExtState(SECTION, "port"))
    if gip ~= "" then G.ip = gip end
    if gport then G.port = gport end
  end
end

-- Speichert S immer in das Projekt, zu dem es gehört (nie in ein inzwischen aktives anderes Projekt)
local function save_settings()
  if S_proj and reaper.ValidatePtr(S_proj, "ReaProject*") then
    if not S._pending then
      S.project_id = S.project_id or reaper.genGuid("")
      local path = project_path(S_proj)
      if path ~= "" then S.project_path = path end
    end
    local copy = {}
    for k, v in pairs(S) do if k:sub(1, 1) ~= "_" then copy[k] = v end end
    reaper.SetProjExtState(S_proj, SECTION, "settings", json.encode(copy))
    S._loaded = true
  end
  reaper.SetExtState(SECTION, "global", json.encode(G), true)
end

local function bump(p) return S.bumps[tostring(p)] end
local function set_bump(p, b) S.bumps[tostring(p)] = b end

---------------------------------------------------------------------------
-- Projekt lesen
---------------------------------------------------------------------------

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
        return tonumber(start) - reaper.GetMediaItemInfo_Value(item, "D_POSITION"), fps
      end
    end
  end
end

local function tc_offset()
  if S.tc_mode == "manual" then return core.parse_tc(S.tc_manual, 25), 25, "manuell" end
  local off, fps = detect_ltc()
  if off then return off, fps, "LTC-Item" end
  local fr = reaper.TimeMap_curFrameRate(0)
  return reaper.GetProjectTimeOffset(0, false), (fr and fr > 0) and fr or 25, "Projekt-Offset"
end

local function collect_notes()
  local notes, pitches = {}, {}
  local filter = (S.track_filter or ""):lower()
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
        local ppq_qn = reaper.MIDI_GetPPQPosFromProjQN(take, 1) - reaper.MIDI_GetPPQPosFromProjQN(take, 0)
        local src_ppq = is_qn and src_len * ppq_qn or 0
        local _, n_notes = reaper.MIDI_CountEvts(take)
        local k = 0
        while true do
          local off = k * src_ppq
          if k > 0 and (not looped or src_ppq <= 0 or k > 10000
              or reaper.MIDI_GetProjTimeFromPPQPos(take, off) >= item_end - core.EPS) then break end
          for ni = 0, n_notes - 1 do
            local _, _, muted, sp, ep, chan, pitch = reaper.MIDI_GetNote(take, ni)
            if not (muted and S.skip_muted) then
              local s = reaper.MIDI_GetProjTimeFromPPQPos(take, sp + off)
              local e = reaper.MIDI_GetProjTimeFromPPQPos(take, ep + off)
              if s >= pos - core.EPS and s < item_end - core.EPS then
                local label = reaper.GetTrackMIDINoteNameEx(0, tr, pitch, chan)
                notes[#notes + 1] = { pitch = pitch, start = s, stop = math.min(e, item_end) }
                local p = pitches[pitch]
                if not p then p = { count = 0, label = label, first = s }; pitches[pitch] = p end
                p.count = p.count + 1
                p.label = p.label or label
                if s < p.first then p.first = s end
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

local function collect_markers()
  local out = {}
  local i = 0
  while true do
    local rv, isrgn, pos, _, name, num = reaper.EnumProjectMarkers3(0, i)
    if rv == 0 then break end
    if not isrgn then
      local _, guid = reaper.GetSetProjectInfo_String(0, "MARKER_GUID:" .. i, "", false)
      if not (S.skip_hash_markers and name:sub(1, 1) == "#") then
        out[#out + 1] = { id = guid ~= "" and guid or ("idx" .. num), name = name, t = pos, num = num }
      end
    end
    i = i + 1
  end
  return out
end

---------------------------------------------------------------------------
-- Zustand
---------------------------------------------------------------------------

local R = { notes = {}, pitches = {}, markers = {}, bumps = {}, stats = {}, offset = 0, fps = 25, tc_src = "", time0 = 0, sig = "" }
local net, net_error
local result, sending, last_sent_sig = nil, false, nil
-- Stand beim Betreten eines Projekts: bis er sich ändert, sendet Live nichts (reiner Tab-Wechsel sendet nie)
local live_base
local PS = {}            -- [Projekt-ID] = { sig =, result = }: letzter Sync je Projekt (für Tab-Wechsel)
local sending_pid = nil  -- Projekt, dessen Sync gerade unterwegs ist

local function analyze()
  local offset, fps, src = tc_offset()
  R.raw_offset = offset -- Timecode bei Projektzeit 0 (kann negativ sein)
  local time0 = 0
  if offset < 0 then time0, offset = -offset, 0 end
  local notes, pitches = collect_notes()
  local markers = core.prepare_markers(collect_markers(), { time0 = time0 })
  local mapping = {}
  for k, b in pairs(S.bumps) do
    local pi = tonumber(k)
    local m = {}
    for kk, vv in pairs(b) do m[kk] = vv end
    -- aktueller Notenname aus Reaper hat Vorrang (ergibt "<Projekt> - <Note>")
    if pi and pitches[pi] and pitches[pi].label and pitches[pi].label ~= "" then m.label = pitches[pi].label end
    if pi and (not m.label or m.label == "") then m.label = core.pitch_name(pi) end
    mapping[pi] = m
  end
  local bumps, stats = core.build_bumps(notes, mapping, { time0 = time0 })
  local dur = math.max(reaper.GetProjectLength(0) - time0, 1)
  R.notes, R.pitches, R.markers, R.bumps, R.stats = notes, pitches, markers, bumps, stats
  R.offset, R.fps, R.tc_src, R.time0, R.duration = offset, fps, src, time0, dur
  R.doc = core.make_doc({
    project_id = S.project_id, project_name = S.project_name,
    tc_no = S.tc_no, tc_name = S.project_name, offset = offset, duration = dur,
    tc_slot = (S.tc_slot and S.tc_slot ~= "keep") and S.tc_slot or nil,
    slot_offset = (S.tc_offset_mode == "start" and offset)
      or (S.tc_offset_mode == "custom" and core.parse_tc(S.tc_offset_custom, fps)) or nil,
    main_seq = S.main.enabled and S.main.seq or nil, main_name = core.seq_name("Main", S.project_name), main_trigger = S.main.trigger,
    tag = S.tag,
  }, S.main.enabled and S.main.seq and markers or nil, bumps)
  R.sig = json.encode(R.doc)
end

---------------------------------------------------------------------------
-- Art-Net Timecode
---------------------------------------------------------------------------

local AN = { sock = nil, last_key = nil, last_send = 0, text = "--:--:--:--", playing = false, sent = 0, err = nil }

local function artnet_rate()
  if S.artnet_rate and artnet.RATE[S.artnet_rate] then return artnet.RATE[S.artnet_rate] end
  return artnet.rate_for(R.fps)
end

local function artnet_target()
  local a = G.artnet
  if a.target == "broadcast" then return a.broadcast end
  if a.target == "custom" then return a.custom end
  return G.ip
end

local function valid_ipv4(ip) return type(ip) == "string" and ip:match("^%d+%.%d+%.%d+%.%d+$") ~= nil end

-- Jeden Frame aufrufen: beim Abspielen jedes neue Timecode-Frame senden,
-- im Stopp (Option) jede Cursor-Bewegung, dazu jede Sekunde ein Lebenszeichen der aktuellen Position.
local function artnet_tick(now)
  local state = reaper.GetPlayState()
  local playing = (state & 1) == 1 or (state & 4) == 4
  local pos = playing and reaper.GetPlayPosition() or reaper.GetCursorPosition()
  local rate = artnet_rate()
  local sec = pos + (R.raw_offset or 0)
  local h, m, s_, f = artnet.to_tc(sec, rate)
  AN.text = artnet.format(h, m, s_, f, rate.drop)
  AN.playing = playing
  if not (G.artnet.enabled and AN.sock) then AN.last_key = nil; return end
  if sec < 0 then return end
  local key = AN.text
  local send
  if playing then
    send = key ~= AN.last_key or now - AN.last_send > 1.0
  else
    send = G.artnet.scrub and (key ~= AN.last_key)
  end
  AN.last_key = key
  if not send then return end
  local ip = artnet_target()
  if not valid_ipv4(ip) then AN.err = "Keine gültige Ziel-IP"; return end
  local ok, e = AN.sock:sendto(artnet.packet(h, m, s_, f, rate), ip, artnet.PORT)
  if ok then AN.err, AN.last_send, AN.sent = nil, now, AN.sent + 1 else AN.err = tostring(e) end
end

local function can_sync()
  return net and net.connected and not net.sync and not S._pending and S.project_id
    and S.tc_no and S.tc_no > 0 and S.project_name ~= ""
end

-- opts: takeover = Ziele trotz anderem Besitzer übernehmen, force_names = alle Namen neu setzen
local function do_sync(opts)
  if not can_sync() then return end
  if not (R.doc and R.doc.project and R.doc.project.id == S.project_id) then analyze() end
  sending, sending_pid = true, S.project_id
  last_sent_sig = R.sig
  R.doc.takeover = opts and opts.takeover or nil
  R.doc.force_names = opts and opts.force_names or nil
  net:start_sync(R.doc, core.split_for_udp)
  R.doc.takeover, R.doc.force_names = nil, nil
end

-- Transport-Befehle aus MA (Macros "Reaper Play/Pause", "Reaper vor", "Reaper zurück")
local TRANSPORT = {
  playpause = { id = 40073, label = "Play/Pause" },  -- Transport: Play/pause
  forward   = { id = 40085, label = "vor" },         -- Transport: Fast forward a little bit
  back      = { id = 40084, label = "zurück" },      -- Transport: Rewind a little bit
}
local remote = { text = nil, time = 0 }

local function on_transport(cmd)
  local t = TRANSPORT[cmd]
  if not t then return end
  reaper.Main_OnCommand(t.id, 0)
  remote.text, remote.time = "MA: " .. t.label, reaper.time_precise()
end

local function on_result(res)
  sending = false
  res.time = os.date("%H:%M:%S")
  -- Listen nur neu laden, wenn MA Namen oder Besitzer geändert hat (sonst höchstens alle 30 s)
  if net and (res.lists_changed or reaper.time_precise() - (net.lists_at or -1) > 30) then net:refresh_lists() end
  -- Antwort gehört zum Projekt, das gesendet hat, auch wenn inzwischen der Tab gewechselt wurde
  if sending_pid ~= S.project_id then
    if sending_pid then PS[sending_pid] = { result = res, sig = res.ok and (PS[sending_pid] or {}).sig or nil } end
    return
  end
  result = res
  if not res.ok then last_sent_sig = nil end
  if res.conflict and S.live then
    -- Konflikt: Live anhalten, sonst käme die Meldung bei jeder Änderung erneut
    S.live = false
    save_settings()
  end
end

---------------------------------------------------------------------------
-- Gestaltung
---------------------------------------------------------------------------

local C = {
  bg = 0x12171BFF, panel = 0x1A2228FF, panel2 = 0x232D34FF, panel3 = 0x2D3A42FF, border = 0x2A363DFF,
  text = 0xE4ECEFFF, dim = 0x8B9AA3FF, faint = 0x5F6E77FF,
  accent = 0x3FB6C4FF, accent_hi = 0x62CBD7FF, accent_lo = 0x2F9BA8FF, on_accent = 0x06191DFF,
  green = 0x4FD1A1FF, red = 0xFF6B6BFF, blue = 0x6FB7E8FF, warn = 0xE8A95CFF,
}
local TRIG_COLOR = {
  ["Top"] = 0x4FD1A1FF, ["Go+"] = 0x6FB7E8FF, ["Goto"] = 0x3FB6C4FF, ["Temp"] = 0xE8A95CFF,
  ["Flash"] = 0xFF8A3DFF, ["Swop"] = 0xFF5C8AFF, ["On"] = 0x9BE15DFF, ["Off"] = 0x8A909CFF, ["Toggle"] = 0xB18CFFFF,
}

local ctx = ImGui.CreateContext("MA3 Timecode Sync")
local F = { regular = ImGui.CreateFont("sans-serif"), bold = ImGui.CreateFont("sans-serif", ImGui.FontFlags_Bold) }
ImGui.Attach(ctx, F.regular)
ImGui.Attach(ctx, F.bold)

local function with_alpha(col, a) return (col & 0xFFFFFF00) | math.floor(a * 255) end

local function push_theme()
  local cols = {
    { ImGui.Col_WindowBg, C.bg }, { ImGui.Col_ChildBg, 0 }, { ImGui.Col_PopupBg, C.panel2 },
    { ImGui.Col_Border, C.border }, { ImGui.Col_Text, C.text }, { ImGui.Col_TextDisabled, C.dim },
    { ImGui.Col_FrameBg, C.panel2 }, { ImGui.Col_FrameBgHovered, C.panel3 }, { ImGui.Col_FrameBgActive, C.panel3 },
    { ImGui.Col_Button, C.panel2 }, { ImGui.Col_ButtonHovered, C.panel3 }, { ImGui.Col_ButtonActive, C.border },
    { ImGui.Col_Header, C.panel3 }, { ImGui.Col_HeaderHovered, C.panel3 }, { ImGui.Col_HeaderActive, C.border },
    { ImGui.Col_Tab, C.bg }, { ImGui.Col_TabHovered, C.panel2 }, { ImGui.Col_TabSelected, C.panel },
    { ImGui.Col_TableHeaderBg, C.panel }, { ImGui.Col_TableRowBg, 0 }, { ImGui.Col_TableRowBgAlt, 0xFFFFFF06 },
    { ImGui.Col_TableBorderLight, C.border }, { ImGui.Col_TableBorderStrong, C.border },
    { ImGui.Col_TitleBg, C.bg }, { ImGui.Col_TitleBgActive, C.bg }, { ImGui.Col_CheckMark, C.accent },
    { ImGui.Col_SliderGrab, C.accent }, { ImGui.Col_Separator, C.border }, { ImGui.Col_ScrollbarBg, 0 },
    { ImGui.Col_ScrollbarGrab, C.panel3 }, { ImGui.Col_NavCursor, C.accent },
  }
  for _, c in ipairs(cols) do ImGui.PushStyleColor(ctx, c[1], c[2]) end
  local vars = {
    { ImGui.StyleVar_WindowPadding, 16, 14 }, { ImGui.StyleVar_FramePadding, 9, 6 },
    { ImGui.StyleVar_ItemSpacing, 8, 8 }, { ImGui.StyleVar_CellPadding, 8, 6 },
    { ImGui.StyleVar_FrameRounding, 6 }, { ImGui.StyleVar_ChildRounding, 10 }, { ImGui.StyleVar_PopupRounding, 8 },
    { ImGui.StyleVar_TabRounding, 6 }, { ImGui.StyleVar_GrabRounding, 6 }, { ImGui.StyleVar_ScrollbarRounding, 6 },
    { ImGui.StyleVar_WindowRounding, 8 }, { ImGui.StyleVar_FrameBorderSize, 0 }, { ImGui.StyleVar_PopupBorderSize, 1 },
  }
  for _, v in ipairs(vars) do ImGui.PushStyleVar(ctx, v[1], v[2], v[3]) end
  ImGui.PushFont(ctx, F.regular, 14)
  return #cols, #vars
end

local function text_dim(s) ImGui.TextColored(ctx, C.dim, s) end
local function wrap_dim(s)
  ImGui.PushStyleColor(ctx, ImGui.Col_Text, C.dim)
  ImGui.TextWrapped(ctx, s)
  ImGui.PopStyleColor(ctx)
end

local function bold(s, size, col)
  ImGui.PushFont(ctx, F.bold, size or 14)
  if col then ImGui.TextColored(ctx, col, s) else ImGui.Text(ctx, s) end
  ImGui.PopFont(ctx)
end

local function hint(s)
  if s and s ~= "" and ImGui.IsItemHovered(ctx) then ImGui.SetTooltip(ctx, s) end
end

-- Beschriftung links in einer Formularzeile; das Eingabefeld folgt in derselben Zeile
local LABEL_W = 78
local function row_label(s, x0)
  ImGui.AlignTextToFramePadding(ctx)
  text_dim(s)
  ImGui.SameLine(ctx, x0 + LABEL_W)
end

local function section(title, first)
  if not first then ImGui.Dummy(ctx, 0, 8) end
  bold(title, 14)
end

-- Farbpunkt vor einer Statuszeile
local function status_dot(col)
  local x, y = ImGui.GetCursorScreenPos(ctx)
  local h = ImGui.GetTextLineHeight(ctx)
  ImGui.DrawList_AddCircleFilled(ImGui.GetWindowDrawList(ctx), x + 5, y + h / 2, 4, col)
  ImGui.Dummy(ctx, 12, h)
  ImGui.SameLine(ctx, 0, 6)
end

-- Rundes Etikett mit Punkt (Statusanzeige); gibt true bei Klick zurück
local function pill(id, label, col)
  local tw, th = ImGui.CalcTextSize(ctx, label)
  local w, h = tw + 34, th + 12
  local x, y = ImGui.GetCursorScreenPos(ctx)
  local clicked = ImGui.InvisibleButton(ctx, id, w, h)
  local dl = ImGui.GetWindowDrawList(ctx)
  local hov = ImGui.IsItemHovered(ctx)
  ImGui.DrawList_AddRectFilled(dl, x, y, x + w, y + h, hov and C.panel3 or C.panel2, h / 2)
  ImGui.DrawList_AddCircleFilled(dl, x + 14, y + h / 2, 4.5, col)
  ImGui.DrawList_AddCircleFilled(dl, x + 14, y + h / 2, 8, with_alpha(col, 0.18))
  ImGui.DrawList_AddText(dl, x + 26, y + 6, C.text, label)
  return clicked
end

-- Schalter im iOS-Stil; gibt (geändert, neuer Wert) zurück
local function switch(id, value, label)
  local h = 20
  local w = 36
  local x, y = ImGui.GetCursorScreenPos(ctx)
  local tw = label and select(1, ImGui.CalcTextSize(ctx, label)) or 0
  local clicked = ImGui.InvisibleButton(ctx, id, w + (label and tw + 10 or 0), h)
  if clicked then value = not value end
  local dl = ImGui.GetWindowDrawList(ctx)
  ImGui.DrawList_AddRectFilled(dl, x, y, x + w, y + h, value and C.accent or C.panel3, h / 2)
  ImGui.DrawList_AddCircleFilled(dl, value and (x + w - h / 2) or (x + h / 2), y + h / 2, h / 2 - 3, value and C.on_accent or C.dim)
  if label then ImGui.DrawList_AddText(dl, x + w + 10, y + 2, C.text, label) end
  return clicked, value
end

-- Segmentierte Auswahl
local function segmented(id, options, current)
  local changed, value = false, current
  ImGui.PushID(ctx, id)
  for i, opt in ipairs(options) do
    if i > 1 then ImGui.SameLine(ctx, 0, 2) end
    local sel = opt == current
    ImGui.PushStyleColor(ctx, ImGui.Col_Button, sel and C.accent or C.panel2)
    ImGui.PushStyleColor(ctx, ImGui.Col_ButtonHovered, sel and C.accent or C.panel3)
    ImGui.PushStyleColor(ctx, ImGui.Col_Text, sel and C.on_accent or C.text)
    if ImGui.Button(ctx, opt) and not sel then changed, value = true, opt end
    ImGui.PopStyleColor(ctx, 3)
  end
  ImGui.PopID(ctx)
  return changed, value
end

local function primary_button(label, w, h, enabled)
  ImGui.PushStyleColor(ctx, ImGui.Col_Button, enabled and C.accent or C.panel2)
  ImGui.PushStyleColor(ctx, ImGui.Col_ButtonHovered, enabled and C.accent_hi or C.panel2)
  ImGui.PushStyleColor(ctx, ImGui.Col_ButtonActive, enabled and C.accent_lo or C.panel2)
  ImGui.PushStyleColor(ctx, ImGui.Col_Text, enabled and C.on_accent or C.faint)
  ImGui.PushFont(ctx, F.bold, 15)
  local clicked = ImGui.Button(ctx, label, w, h)
  ImGui.PopFont(ctx)
  ImGui.PopStyleColor(ctx, 4)
  return clicked and enabled
end

-- Karte (Hintergrundfläche) um einen Bereich
local function card_begin(id, bg)
  ImGui.PushStyleColor(ctx, ImGui.Col_ChildBg, bg or C.panel)
  ImGui.PushStyleVar(ctx, ImGui.StyleVar_WindowPadding, 14, 12)
  local visible = ImGui.BeginChild(ctx, id, 0, 0,
    ImGui.ChildFlags_AlwaysUseWindowPadding | ImGui.ChildFlags_AutoResizeY, ImGui.WindowFlags_NoScrollbar)
  return visible
end
local function card_end(visible)
  if visible then ImGui.EndChild(ctx) end
  ImGui.PopStyleVar(ctx)
  ImGui.PopStyleColor(ctx)
end

---------------------------------------------------------------------------
-- Auswahl: Sequenz / Timecode aus MA
---------------------------------------------------------------------------

local function ma_name(what, no)
  return net and no and net.lists[what][no] or nil
end

local function seq_label(no, new_name)
  if not no then return "– wählen –" end
  local n = ma_name("seq", no)
  if n then return string.format("%d  %s", no, n) end
  local known = net and net.connected and net.list_state.seq and net.list_state.seq.done
  if known and new_name and new_name ~= "" then return string.format("%d  (neu: %s)", no, new_name) end
  return string.format("%d  %s", no, known and "(neu)" or (new_name or ""))
end

local picker = { filter = "", number = "" }

-- Popup mit Suche über die MA-Liste; gibt (geändert, nummer) zurück
local function pool_picker(id, what, current, width, new_name)
  local changed, value = false, current
  local label = what == "seq" and seq_label(current, new_name)
    or (current and string.format("%d  %s", current, ma_name("tc", current) or "(neu)") or "– wählen –")
  ImGui.PushStyleVar(ctx, ImGui.StyleVar_ButtonTextAlign, 0, 0.5)
  if ImGui.Button(ctx, label .. "##" .. id, width or -1) then
    picker.filter, picker.number = "", ""
    ImGui.OpenPopup(ctx, "pick" .. id)
  end
  ImGui.PopStyleVar(ctx)
  ImGui.SetNextWindowSizeConstraints(ctx, 320, 120, 420, 420)
  if ImGui.BeginPopup(ctx, "pick" .. id) then
    if ImGui.IsWindowAppearing(ctx) then ImGui.SetKeyboardFocusHere(ctx) end
    ImGui.SetNextItemWidth(ctx, -1)
    local _, f = ImGui.InputTextWithHint(ctx, "##filter", "Suchen oder Nummer eingeben …", picker.filter)
    picker.filter = f
    local num = tonumber(f)
    if num and num >= 1 then
      local exists = ma_name(what, math.floor(num))
      local new_txt = new_name and new_name ~= "" and ("neu anlegen als \"" .. new_name .. "\"") or "neu anlegen"
      if ImGui.Selectable(ctx, string.format("%d  %s", math.floor(num), exists or new_txt), false) then
        changed, value = true, math.floor(num)
      end
      ImGui.Separator(ctx)
    end
    local list = net and net.lists[what] or {}
    local keys = {}
    local fl = f:lower()
    for no, name in pairs(list) do
      if fl == "" or tostring(no):find(fl, 1, true) or name:lower():find(fl, 1, true) then keys[#keys + 1] = no end
    end
    table.sort(keys)
    if #keys == 0 then
      text_dim(net and net.connected and "Keine Treffer" or "MA nicht verbunden – Nummer eingeben")
    end
    if #keys > 0 and ImGui.BeginChild(ctx, "list", 0, math.min(#keys, 12) * 26 + 4) then
      for i = 1, math.min(#keys, 400) do
        local no = keys[i]
        local own = net and net.owners[what][no]
        local suffix = (own and own.id ~= S.project_id) and ("   [" .. tostring(own.project) .. "]") or ""
        if ImGui.Selectable(ctx, string.format("%-5d %s%s", no, list[no], suffix), no == current) then changed, value = true, no end
      end
      if #keys > 400 then text_dim(string.format("… %d weitere, Suche verfeinern", #keys - 400)) end
      ImGui.EndChild(ctx)
    end
    if changed then ImGui.CloseCurrentPopup(ctx) end
    ImGui.EndPopup(ctx)
  end
  return changed, value
end

---------------------------------------------------------------------------
-- Oberfläche
---------------------------------------------------------------------------

local ui = { tab = 1, show_warn = false }
local changed = false

local function header_row(x0, w)
  -- Projektname: übernommen beim Verlassen des Felds, nicht bei jedem Buchstaben
  row_label("Projekt", x0)
  ImGui.SetNextItemWidth(ctx, math.min(260, w * 0.45))
  if ui.name_buf == nil then ui.name_buf = S.project_name end
  local _, nb_txt = ImGui.InputTextWithHint(ctx, "##pname", "z. B. Opening", ui.name_buf)
  ui.name_buf = nb_txt
  if ImGui.IsItemDeactivatedAfterEdit(ctx) then
    local clean = core.clean(ui.name_buf)
    if clean ~= "" then S.project_name = clean; changed = true end
    ui.name_buf = S.project_name
  end

  -- Verbindung rechts
  local label, col
  if net_error then label, col = "LuaSocket fehlt", C.red
  elseif net and net.connected then label, col = "MA · " .. tostring(net.info and net.info.show or "verbunden"), C.green
  elseif net and net.auth_problem then label, col = net.auth_problem, C.red
  else label, col = "Keine Verbindung", C.red end
  if remote.text and reaper.time_precise() - remote.time < 1.5 then label, col = remote.text, C.blue end
  local tw = ImGui.CalcTextSize(ctx, label)
  ImGui.SameLine(ctx, x0 + w - tw - 34)
  if pill("conn", label, col) then ImGui.OpenPopup(ctx, "conn_popup") end
  if ImGui.BeginPopup(ctx, "conn_popup") then
    ImGui.SetNextItemWidth(ctx, 170)
    local rv1, ip = ImGui.InputText(ctx, "IP", G.ip)
    ImGui.SetNextItemWidth(ctx, 170)
    local rv2, port = ImGui.InputInt(ctx, "Port", G.port, 0)
    if rv1 or rv2 then G.ip, G.port = ip, math.max(1, port); changed = true end
    -- Schlüssel: wirkt erst beim Verlassen des Felds; leer = ohne Schlüssel, sonst mindestens 8 Zeichen
    ImGui.SetNextItemWidth(ctx, 170)
    if ui.key_buf == nil then ui.key_buf = G.key or "" end
    local _, kb = ImGui.InputTextWithHint(ctx, "Schlüssel", "ohne", ui.key_buf, ImGui.InputTextFlags_Password)
    ui.key_buf = kb
    if ImGui.IsItemDeactivatedAfterEdit(ctx) then
      local k = ui.key_buf:gsub("^%s+", ""):gsub("%s+$", "")
      if k == "" or #k >= 8 then G.key = k; changed = true end
      ui.key_buf = G.key or ""
    end
    if #ui.key_buf > 0 and #ui.key_buf < 8 then ImGui.TextColored(ctx, C.red, "Mindestens 8 Zeichen") end
    if net and net.connected and net.info then
      text_dim(string.format("MA %s  ·  Plugin %s", tostring(net.info.ma), tostring(net.info.plugin)))
    else
      text_dim("onPC: Menu › Network › MA-Net Interface setzen")
    end
    ImGui.EndPopup(ctx)
  end
end

-- Entscheidung bei alten Projekten und Kopien; bis dahin ist der Sync gesperrt
local function project_banner()
  if not S._pending then return end
  local vis = card_begin("pending", with_alpha(C.accent, 0.14))
  if vis then
    if S._pending == "legacy" then
      bold("Einstellungen prüfen", 15, C.accent)
      text_dim("Dieses Projekt stammt aus einer älteren Version. Bis zur Bestätigung wird nichts gesendet.")
      if primary_button("Einstellungen stimmen", 190, 30, true) then
        S._pending = nil
        changed = true
      end
    else
      bold("Neuer Song oder dasselbe Projekt?", 15, C.accent)
      text_dim("Die Datei liegt an einem neuen Ort. Bis zur Antwort wird nichts gesendet.")
      hint("Zuletzt gespeichert unter: " .. tostring(S.project_path))
      if primary_button("Neuer Song", 130, 30, true) then
        -- neue Identität: Ziele leeren, Trigger der Bumps als Vorlage behalten
        S._pending, S.project_id, S.project_path = nil, nil, ""
        S.tc_no, S.main.seq, S.live = nil, nil, false
        S.project_name = project_name(S_proj)
        for _, b in pairs(S.bumps) do b.seq = nil end
        S.tag = ""
        last_sent_sig, result, ui.name_buf, ui.tag_buf = nil, nil, nil, nil
        changed = true
      end
      ImGui.SameLine(ctx)
      if ImGui.Button(ctx, "Dasselbe Projekt", 150, 30) then
        S._pending = nil
        changed = true
      end
    end
  end
  card_end(vis)
  ImGui.Spacing(ctx)
end

-- Eine Zeile: was gerade Sache ist. Details stecken im Tooltip.
local function status_line()
  if S._pending then return end
  if AN.err and G.artnet.enabled then
    status_dot(C.red); ImGui.TextColored(ctx, C.red, "Art-Net: " .. AN.err)
  end
  if net and not net.connected and net.auth_problem then
    status_dot(C.red); ImGui.Text(ctx, net.auth_problem .. "  ·  Schlüssel oben rechts in der Verbindung prüfen")
  elseif not (net and net.connected) then
    status_dot(C.faint); text_dim("In MA starten:  Plugin \"ReaperSync\"")
  elseif sending then
    status_dot(C.accent); text_dim("Sende …")
  elseif not S.tc_no then
    status_dot(C.accent); ImGui.Text(ctx, "Timecode wählen")
  elseif result and result.conflict then
    for _, c in ipairs(result.conflicts or {}) do
      status_dot(C.warn)
      ImGui.Text(ctx, string.format("%s %d %s", c.kind, c.no,
        c.owner and ("gehört zu " .. tostring(c.owner)) or "gehört noch keinem Projekt"))
    end
    if ImGui.Button(ctx, "Für " .. S.project_name .. " übernehmen") and can_sync() then
      result = nil
      do_sync({ takeover = true })
    end
    hint("Das Ziel gehört danach zu diesem Projekt, die Tracks der gesendeten Sequenzen werden ersetzt.")
  elseif result and not result.ok then
    status_dot(C.red)
    ImGui.PushStyleColor(ctx, ImGui.Col_Text, C.red)
    ImGui.TextWrapped(ctx, result.msg or "Fehler")
    ImGui.PopStyleColor(ctx)
  elseif result then
    local current = last_sent_sig == R.sig
    status_dot(current and C.green or C.accent)
    ImGui.Text(ctx, current and ("Aktuell  ·  " .. result.time) or "Geändert, noch nicht gesendet")
    hint(result.msg)
    local nw = result.warnings and #result.warnings or 0
    if nw > 0 then
      ImGui.SameLine(ctx, 0, 12)
      ImGui.PushStyleColor(ctx, ImGui.Col_Text, C.warn)
      if ImGui.SmallButton(ctx, nw == 1 and "1 Hinweis" or (nw .. " Hinweise")) then ui.show_warn = not ui.show_warn end
      ImGui.PopStyleColor(ctx)
    end
    if ui.show_warn then
      for _, wtx in ipairs(result.warnings or {}) do ImGui.TextColored(ctx, C.warn, wtx) end
    end
  else
    status_dot(C.faint); text_dim("Bereit")
  end
  if project_path(S_proj) == "" then
    text_dim("Projekt speichern, sonst gehen die Einstellungen verloren")
  end
end

local function sync_card()
  local vis = card_begin("sync")
  if vis then
    local w = ImGui.GetContentRegionAvail(ctx)
    local x0 = ImGui.GetCursorPosX(ctx)
    header_row(x0, w)

    row_label("Timecode", x0)
    local art_label = G.artnet.enabled and ("Art-Net  " .. AN.text) or "Art-Net"
    local live_w = 36 + 10 + ImGui.CalcTextSize(ctx, "Live")
    local art_w = 36 + 10 + ImGui.CalcTextSize(ctx, art_label)
    local sync_w, gap = 104, 18
    local right = live_w + art_w + sync_w + gap * 3
    local c1, no = pool_picker("tc", "tc", S.tc_no, math.max(120, w - LABEL_W - right))
    if c1 then S.tc_no = no; changed = true end
    local y = ImGui.GetCursorPosY(ctx) -- SameLine setzt gleich zurück
    ImGui.SameLine(ctx, x0 + w - right + gap)
    y = ImGui.GetCursorPosY(ctx)
    local fh = ImGui.GetFrameHeight(ctx)
    ImGui.SetCursorPosY(ctx, y + (fh - 20) / 2)
    local c2, live = switch("live", S.live, "Live")
    if c2 then S.live = live; changed = true; if live then last_sent_sig, live_base = nil, nil end end
    ImGui.SameLine(ctx, x0 + w - sync_w - gap - art_w)
    ImGui.SetCursorPosY(ctx, y + (fh - 20) / 2)
    local ca, an_on = switch("artnet", G.artnet.enabled, art_label)
    if ca then G.artnet.enabled = an_on; AN.last_key = nil; changed = true end
    ImGui.SameLine(ctx, x0 + w - sync_w)
    ImGui.SetCursorPosY(ctx, y)
    if primary_button(sending and "Sende …" or "Sync", sync_w, fh, can_sync()) then do_sync() end

    ImGui.Spacing(ctx)
    status_line()
  end
  card_end(vis)
end

local function tab_main()
  ImGui.SetCursorPosY(ctx, ImGui.GetCursorPosY(ctx) + 4)
  local c1, en = switch("main_en", S.main.enabled, "Aktiv")
  if c1 then S.main.enabled = en; changed = true end
  if not S.main.enabled then return end
  ImGui.SameLine(ctx, 0, 22)
  ImGui.SetCursorPosY(ctx, ImGui.GetCursorPosY(ctx) - 4)
  ImGui.AlignTextToFramePadding(ctx); text_dim("Sequenz"); ImGui.SameLine(ctx)
  local c2, no = pool_picker("main", "seq", S.main.seq, 260, core.seq_name("Main", S.project_name))
  if c2 then S.main.seq = no; changed = true end
  ImGui.SameLine(ctx, 0, 22)
  ImGui.AlignTextToFramePadding(ctx); text_dim("Trigger"); ImGui.SameLine(ctx)
  local c3, trig = segmented("mtrig", core.MAIN_TRIGGERS, S.main.trigger)
  if c3 then S.main.trigger = trig; changed = true end
  ImGui.Spacing(ctx)

  if #R.markers == 0 then
    text_dim("Keine Marker im Projekt")
    return
  end
  local flags = ImGui.TableFlags_RowBg | ImGui.TableFlags_ScrollY | ImGui.TableFlags_BordersInnerH | ImGui.TableFlags_PadOuterX
  if ImGui.BeginTable(ctx, "markers", 3, flags, 0, -ImGui.GetTextLineHeightWithSpacing(ctx) - 4) then
    ImGui.TableSetupScrollFreeze(ctx, 0, 1)
    ImGui.TableSetupColumn(ctx, "Timecode", ImGui.TableColumnFlags_WidthFixed, 100)
    ImGui.TableSetupColumn(ctx, "Marker", ImGui.TableColumnFlags_WidthStretch)
    ImGui.TableSetupColumn(ctx, "Cue", ImGui.TableColumnFlags_WidthFixed, 70)
    ImGui.TableHeadersRow(ctx)
    local cues = result and result.cues or {}
    for _, m in ipairs(R.markers) do
      ImGui.TableNextRow(ctx)
      ImGui.TableNextColumn(ctx); text_dim(core.format_tc(m.t + R.offset, R.fps))
      ImGui.TableNextColumn(ctx); ImGui.Text(ctx, m.name)
      if m.follow then
        ImGui.SameLine(ctx)
        ImGui.TextColored(ctx, C.accent, "+ Follow")
      end
      ImGui.TableNextColumn(ctx)
      if cues[m.id] then ImGui.Text(ctx, cues[m.id]) else text_dim("neu") end
    end
    ImGui.EndTable(ctx)
  end
  ImGui.TextColored(ctx, C.faint, "Marker \"Name++\" erzeugt zusätzlich einen Follow-Cue")
end

local function trigger_combo(id, current)
  local changed_, value = false, current
  local col = TRIG_COLOR[current] or C.dim
  ImGui.PushStyleColor(ctx, ImGui.Col_Text, current and col or C.dim)
  ImGui.SetNextItemWidth(ctx, -1)
  local open = ImGui.BeginCombo(ctx, "##" .. id, current or "Trigger")
  ImGui.PopStyleColor(ctx)
  if open then
    for _, t in ipairs(core.TRIGGERS) do
      ImGui.PushStyleColor(ctx, ImGui.Col_Text, TRIG_COLOR[t.name])
      if ImGui.Selectable(ctx, t.name, t.name == current) then changed_, value = true, t.name end
      ImGui.PopStyleColor(ctx)
      if ImGui.IsItemHovered(ctx) then ImGui.SetTooltip(ctx, t.hint .. (t.release and "  (Press + Release)" or "")) end
    end
    ImGui.EndCombo(ctx)
  end
  return changed_, value
end

local function tab_bumps()
  local list, seen = {}, {}
  for p in pairs(R.pitches) do list[#list + 1] = p; seen[p] = true end
  for k in pairs(S.bumps) do local p = tonumber(k); if p and not seen[p] then list[#list + 1] = p end end
  table.sort(list)
  if #list == 0 then
    text_dim("Keine MIDI-Noten im Projekt")
    return
  end
  -- Die Cue-Spalte braucht nur Goto
  local any_goto = false
  for _, p in ipairs(list) do local b = bump(p); if b and b.trigger == "Goto" then any_goto = true end end
  local flags = ImGui.TableFlags_RowBg | ImGui.TableFlags_ScrollY | ImGui.TableFlags_BordersInnerH | ImGui.TableFlags_PadOuterX
  if ImGui.BeginTable(ctx, any_goto and "bumps_cue" or "bumps", any_goto and 5 or 4, flags, 0, -1) then
    ImGui.TableSetupScrollFreeze(ctx, 0, 1)
    ImGui.TableSetupColumn(ctx, "", ImGui.TableColumnFlags_WidthFixed, 40)
    ImGui.TableSetupColumn(ctx, "Note", ImGui.TableColumnFlags_WidthStretch, 1.1)
    ImGui.TableSetupColumn(ctx, "Sequenz", ImGui.TableColumnFlags_WidthStretch, 1.4)
    ImGui.TableSetupColumn(ctx, "Trigger", ImGui.TableColumnFlags_WidthFixed, 96)
    if any_goto then ImGui.TableSetupColumn(ctx, "Cue", ImGui.TableColumnFlags_WidthFixed, 56) end
    ImGui.TableHeadersRow(ctx)
    for _, p in ipairs(list) do
      local info = R.pitches[p]
      local b = bump(p) or { enabled = true }
      ImGui.PushID(ctx, p)
      ImGui.TableNextRow(ctx)
      ImGui.TableNextColumn(ctx)
      ImGui.SetCursorPosY(ctx, ImGui.GetCursorPosY(ctx) + 4)
      local c1, en = switch("en", b.enabled ~= false and b.seq ~= nil and b.trigger ~= nil, nil)
      if c1 then b.enabled = en; set_bump(p, b); changed = true end
      ImGui.TableNextColumn(ctx)
      ImGui.AlignTextToFramePadding(ctx)
      local name = info and info.label or b.label or ""
      ImGui.Text(ctx, name ~= "" and name or core.pitch_name(p))
      ImGui.SameLine(ctx)
      if not info then text_dim("nicht im Projekt")
      elseif name ~= "" then text_dim(string.format("%s  %d×", core.pitch_name(p), info.count))
      else text_dim(string.format("%d×", info.count)) end
      ImGui.TableNextColumn(ctx)
      local c2, no = pool_picker("b" .. p, "seq", b.seq, nil, core.seq_name(name ~= "" and name or core.pitch_name(p), S.project_name))
      if c2 then b.seq = no; b.label = name; if b.enabled == nil then b.enabled = true end; set_bump(p, b); changed = true end
      ImGui.TableNextColumn(ctx)
      local c3, trig = trigger_combo("t" .. p, b.trigger)
      if c3 then b.trigger = trig; set_bump(p, b); changed = true end
      if any_goto then
        ImGui.TableNextColumn(ctx)
        if b.trigger == "Goto" then
          ImGui.SetNextItemWidth(ctx, -1)
          local c4, cue = ImGui.InputDouble(ctx, "##cue", b.cue or 1, 0, 0, "%g")
          if c4 then b.cue = cue; set_bump(p, b); changed = true end
        end
      end
      ImGui.PopID(ctx)
    end
    ImGui.EndTable(ctx)
  end
end

local function tab_timecode()
  section("Timecode in MA", true)
  local x0 = ImGui.GetCursorPosX(ctx)
  local SLOTS = { { "keep", "Unverändert" }, { "internal", "Internal" }, { "selected", "Selected" } }
  for i = 1, 16 do SLOTS[#SLOTS + 1] = { tostring(i), "Slot " .. i } end
  local slot_name = "Unverändert"
  for _, sl in ipairs(SLOTS) do if sl[1] == (S.tc_slot or "keep") then slot_name = sl[2] end end
  row_label("TC-Slot", x0)
  ImGui.SetNextItemWidth(ctx, 150)
  if ImGui.BeginCombo(ctx, "##tcslot", slot_name) then
    for _, sl in ipairs(SLOTS) do
      if ImGui.Selectable(ctx, sl[2], sl[1] == (S.tc_slot or "keep")) then S.tc_slot = sl[1]; changed = true end
    end
    ImGui.EndCombo(ctx)
  end
  row_label("Offset", x0)
  local OFF = { keep = "Unverändert", start = "Startzeit", custom = "Eigener" }
  local co, ov = segmented("tcoff", { "Unverändert", "Startzeit", "Eigener" }, OFF[S.tc_offset_mode or "keep"])
  if co then for k, v in pairs(OFF) do if v == ov then S.tc_offset_mode = k end end; changed = true end
  if S.tc_offset_mode == "custom" then
    ImGui.SameLine(ctx)
    ImGui.SetNextItemWidth(ctx, 110)
    local cc, v = ImGui.InputTextWithHint(ctx, "##tcoffc", "hh:mm:ss:ff", S.tc_offset_custom or "")
    if cc then S.tc_offset_custom = v; changed = true end
  end
  row_label("Startzeit", x0)
  local c1, mode = segmented("tcmode", { "Automatisch", "Manuell" }, S.tc_mode == "manual" and "Manuell" or "Automatisch")
  if c1 then S.tc_mode = mode == "Manuell" and "manual" or "auto"; changed = true end
  ImGui.SameLine(ctx)
  if S.tc_mode == "manual" then
    ImGui.SetNextItemWidth(ctx, 110)
    local c2, v = ImGui.InputTextWithHint(ctx, "##tcm", "hh:mm:ss:ff", S.tc_manual)
    if c2 then S.tc_manual = v; changed = true end
  else
    ImGui.AlignTextToFramePadding(ctx)
    text_dim(string.format("%s  aus %s", core.format_tc(R.offset, R.fps), R.tc_src))
  end

  section("Art-Net senden")
  row_label("Ziel", x0)
  local tnames = { ma = "MA-IP", broadcast = "Broadcast", custom = "Eigene IP" }
  local c10, tv = segmented("an_t", { "MA-IP", "Broadcast", "Eigene IP" }, tnames[G.artnet.target] or "MA-IP")
  if c10 then
    for k, v in pairs(tnames) do if v == tv then G.artnet.target = k end end
    changed = true
  end
  if G.artnet.target ~= "ma" then
    ImGui.SameLine(ctx)
    ImGui.SetNextItemWidth(ctx, 150)
    local key = G.artnet.target == "broadcast" and "broadcast" or "custom"
    local c11, ip = ImGui.InputTextWithHint(ctx, "##an_ip", key == "broadcast" and "2.255.255.255" or "192.168.1.10", G.artnet[key])
    if c11 then G.artnet[key] = ip; changed = true end
  end
  row_label("Bildrate", x0)
  local rate_ids = { "auto", "24", "25", "29.97", "30" }
  local rate_labels = { auto = "Auto", ["24"] = "24", ["25"] = "25", ["29.97"] = "29,97 DF", ["30"] = "30" }
  local labels = {}
  for i, id in ipairs(rate_ids) do labels[i] = rate_labels[id] end
  local c12, rl = segmented("an_r", labels, rate_labels[S.artnet_rate] or "Auto")
  if c12 then for id, l in pairs(rate_labels) do if l == rl then S.artnet_rate = id end end; changed = true end
  if S.artnet_rate == "auto" or not S.artnet_rate then
    ImGui.SameLine(ctx); ImGui.AlignTextToFramePadding(ctx); text_dim(artnet_rate().label .. " fps")
  end
  ImGui.SetCursorPosX(ctx, x0 + LABEL_W)
  local c13, sc = switch("an_s", G.artnet.scrub, "Im Stopp die Cursor-Position senden")
  if c13 then G.artnet.scrub = sc; AN.last_key = nil; changed = true end
end

local function tab_settings()
  section("MIDI", true)
  local x0 = ImGui.GetCursorPosX(ctx)
  row_label("Spurfilter", x0)
  ImGui.SetNextItemWidth(ctx, 220)
  local c3, f = ImGui.InputTextWithHint(ctx, "##filter", "alle Spuren", S.track_filter or "")
  if c3 then S.track_filter = f; changed = true end
  local c4, v4 = switch("skm", S.skip_muted, "Gemutete Items und Noten ignorieren")
  if c4 then S.skip_muted = v4; changed = true end
  local c5, v5 = switch("skt", S.skip_muted_tracks, "Gemutete Spuren ignorieren")
  if c5 then S.skip_muted_tracks = v5; changed = true end

  section("Marker")
  local c6, v6 = switch("skh", S.skip_hash_markers, "Marker ignorieren, die mit # beginnen")
  if c6 then S.skip_hash_markers = v6; changed = true end

  section("Namen und Tag in MA")
  local x1 = ImGui.GetCursorPosX(ctx)
  row_label("Tag", x1)
  ImGui.SetNextItemWidth(ctx, 220)
  if ui.tag_buf == nil then ui.tag_buf = S.tag or "" end
  local _, tb = ImGui.InputTextWithHint(ctx, "##tag", "kein Tag", ui.tag_buf)
  ui.tag_buf = tb
  if ImGui.IsItemDeactivatedAfterEdit(ctx) then
    S.tag = core.clean(ui.tag_buf); ui.tag_buf = S.tag; changed = true
  end
  hint("Wird jeder Sequenz dieses Projekts in MA zugewiesen; ein geänderter Tag ersetzt den alten.")
  if S.project_name ~= "" and (S.tag or "") == "" then
    ImGui.SameLine(ctx)
    if ImGui.SmallButton(ctx, "= " .. S.project_name) then S.tag = S.project_name; ui.tag_buf = S.tag; changed = true end
  end
  ImGui.SetCursorPosX(ctx, x1)
  if ImGui.Button(ctx, "Alle Namen neu setzen") and can_sync() then do_sync({ force_names = true }) end
  hint("Benennt Timecode und Sequenzen dieses Projekts nach dem Schema \"Name - Projekt\", auch von Hand vergebene Namen.")
end

local function tab_button(i, label, count)
  local sel = ui.tab == i
  local txt = count and string.format("%s  %d", label, count) or label
  ImGui.PushStyleColor(ctx, ImGui.Col_Button, 0)
  ImGui.PushStyleColor(ctx, ImGui.Col_ButtonHovered, C.panel)
  ImGui.PushStyleColor(ctx, ImGui.Col_ButtonActive, C.panel)
  ImGui.PushStyleColor(ctx, ImGui.Col_Text, sel and C.text or C.dim)
  ImGui.PushFont(ctx, sel and F.bold or F.regular, 14)
  if ImGui.Button(ctx, txt) then ui.tab = i end
  ImGui.PopFont(ctx)
  ImGui.PopStyleColor(ctx, 4)
  if sel then
    local x1, y1 = ImGui.GetItemRectMin(ctx)
    local x2, y2 = ImGui.GetItemRectMax(ctx)
    ImGui.DrawList_AddRectFilled(ImGui.GetWindowDrawList(ctx), x1 + 8, y2 - 2, x2 - 8, y2, C.accent, 1)
  end
end

local function draw()
  project_banner()
  sync_card()
  ImGui.Spacing(ctx)
  local nb = 0
  for _ in pairs(R.pitches) do nb = nb + 1 end
  tab_button(1, "Main", #R.markers); ImGui.SameLine(ctx, 0, 4)
  tab_button(2, "Bumps", nb); ImGui.SameLine(ctx, 0, 4)
  tab_button(3, "Timecode"); ImGui.SameLine(ctx, 0, 4)
  tab_button(4, "Einstellungen")
  ImGui.Spacing(ctx)
  if ui.tab == 1 then tab_main() elseif ui.tab == 2 then tab_bumps()
  elseif ui.tab == 3 then tab_timecode() else tab_settings() end
end

---------------------------------------------------------------------------
-- Schleife
---------------------------------------------------------------------------

local cur_key, last_change, dirty_since, last_analyze = nil, -1, nil, 0

local function frame()
  -- Reaper behält dieselbe Projekt-Adresse, wenn eine Datei in einem offenen Tab geöffnet wird:
  -- ein Wechsel zählt deshalb erst über Adresse UND Pfad als erkannt. Dabei wird nur geladen, nie gespeichert.
  local proj, proj_file = reaper.EnumProjects(-1)
  local key = tostring(proj) .. "|" .. tostring(proj_file)
  if key ~= cur_key then
    if cur_key and S and S.project_id then PS[S.project_id] = { sig = last_sent_sig, result = result } end
    cur_key = key
    load_settings(proj)
    if net then net:set_target(G.ip, G.port) end
    local st = S.project_id and PS[S.project_id] or {}
    last_sent_sig, result = st.sig, st.result
    last_change = -1
    ui.name_buf, ui.tag_buf = nil, nil
    analyze() -- sofort: Anzeige und Sync-Daten dürfen nie vom vorigen Projekt stammen
    live_base = R.sig
    -- vor dem ersten Speichern eingerichtet: Pfad nachtragen, sonst fiele eine spätere Kopie nicht auf
    if S.project_id and not S._pending and S.project_path == "" and project_path(S_proj) ~= "" then save_settings() end
  end
  local now = reaper.time_precise()
  local sc = reaper.GetProjectStateChangeCount(0)
  if sc ~= last_change then last_change, dirty_since = sc, now end

  if net then net:set_target(G.ip, G.port); net:set_key(G.key or ""); net:poll() end
  artnet_tick(now)

  local ncol, nvar = push_theme()
  ImGui.SetNextWindowSize(ctx, 760, 680, ImGui.Cond_FirstUseEver)
  ImGui.SetNextWindowSizeConstraints(ctx, 620, 480, 4000, 4000)
  local visible, open = ImGui.Begin(ctx, "MA3 Timecode Sync", true, ImGui.WindowFlags_NoCollapse)
  if visible then
    changed = false
    draw()
    ImGui.End(ctx)
  end
  ImGui.PopFont(ctx)
  ImGui.PopStyleVar(ctx, nvar)
  ImGui.PopStyleColor(ctx, ncol)

  if changed then
    changed = false
    save_settings()
    analyze() -- sofort, damit ein Sync nie Daten von vor der Änderung sendet
    dirty_since = now
  end
  -- neu analysieren: nach Änderungen (entprellt) und bei Live zusätzlich jede Sekunde,
  -- weil nicht jede Änderung (z. B. Marker per Skript) den Änderungszähler erhöht
  if (dirty_since and now - dirty_since > 0.25) or (S.live and now - last_analyze > 1.0) then
    dirty_since, last_analyze = nil, now
    analyze()
    if live_base and R.sig ~= live_base then live_base = nil end
    if S.live and not live_base and R.sig ~= last_sent_sig then do_sync() end
  end
  return open
end

local function loop()
  -- beim Schließen nichts speichern: jede Änderung wurde schon im richtigen Projekt gespeichert
  if frame() then reaper.defer(loop) else if net then net:close() end; if AN.sock then AN.sock:close() end end
end

-- Start
load_settings()
do
  local socket = netlib.load_socket(SCRIPT_DIR, reaper.GetResourcePath())
  if socket then
    net = netlib.new(socket, reaper.time_precise, G.key or "")
    net:set_target(G.ip, G.port)
    net.on_result = on_result
    net.on_transport = on_transport
    AN.sock = (socket.udp4 or socket.udp)()
    AN.sock:settimeout(0)
    AN.sock:setoption("broadcast", true)
    AN.sock:setsockname("0.0.0.0", 0)
  else
    net_error = true
  end
end
analyze()

if MA3TS_TEST then
  MA3TS_TEST.api = { S = function() return S end, G = function() return G end, R = R, net = function() return net end,
    analyze = analyze, do_sync = do_sync, frame = frame, save = save_settings,
    result = function() return result end, set_tab = function(i) ui.tab = i end, artnet = AN,
    load = load_settings, remote = remote, can_sync = can_sync, last_sig = function() return last_sent_sig end }
  return
end
reaper.defer(loop)
