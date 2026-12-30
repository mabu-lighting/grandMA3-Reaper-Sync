-- ma3ts/project.lua
-- Liest das aktive Reaper-Projekt (Marker, MIDI-Noten, TC-Start) und baut daraus das Sync-Dokument.

local core = require("ma3ts.core")
local settings = require("ma3ts.settings")
local tc = require("ma3ts.tc")

local M = {}

-- s: Noten am Rand eines Items zählen noch dazu (Rundung der PPQ-Umrechnung)
local ITEM_EPS = 0.0005

local NO_LTC = { MIDI = true, MIDIPOOL = true, VIDEO = true, WAVE = true, MP3 = true, FLAC = true, OGG = true,
  VORBIS = true, OPUS = true, EMPTY = true }

-- TC-Start aus einem LTC-Item: Sekunden bei Projektzeit 0 und Bildrate
local function detect_ltc()
  for i = 0, reaper.CountMediaItems(0) - 1 do
    local item = reaper.GetMediaItem(0, i)
    local take = reaper.GetActiveTake(item)
    local typ = take and reaper.GetMediaSourceType(reaper.GetMediaItemTake_Source(take), "") or ""
    if not NO_LTC[typ] then
      local _, chunk = reaper.GetItemStateChunk(item, "", false)
      local start = chunk:match("<SOURCE LTC.-STARTTIME ([%d%.]+)")
      if start then
        local fps = tonumber(chunk:match("<SOURCE LTC.-FRAMERATE ([%d%.]+)")) or tc.DEFAULT_FPS
        return tonumber(start) - reaper.GetMediaItemInfo_Value(item, "D_POSITION"), fps
      end
    end
  end
end

local function project_fps()
  local fr = reaper.TimeMap_curFrameRate(0)
  return (fr and fr > 0) and fr or tc.DEFAULT_FPS
end

-- Timecode bei Projektzeit 0, Bildrate, Quelle
local function tc_offset(S)
  if S.tc_mode == "manual" then
    local fps = project_fps()
    return tc.parse_tc(S.tc_manual, fps), fps, "manuell"
  end
  local off, fps = detect_ltc()
  if off then return off, fps, "LTC-Item" end
  return reaper.GetProjectTimeOffset(0, false), project_fps(), "Projekt-Offset"
end

-- MIDI-Noten (auch in geloopten Items); pitches[pitch] = {count, label}
local function collect_notes(S)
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
        local ppq_qn = reaper.MIDI_GetPPQPosFromProjQN(take, 1) - reaper.MIDI_GetPPQPosFromProjQN(take, 0)
        local src_ppq = is_qn and src_len * ppq_qn or 0
        local _, n_notes = reaper.MIDI_CountEvts(take)
        local k = 0
        while true do
          local off = k * src_ppq
          if k > 0 and (not looped or src_ppq <= 0 or k > 10000
              or reaper.MIDI_GetProjTimeFromPPQPos(take, off) >= item_end - ITEM_EPS) then break end
          for ni = 0, n_notes - 1 do
            local _, _, muted, sp, ep, chan, pitch = reaper.MIDI_GetNote(take, ni)
            if not (muted and S.skip_muted) then
              local s = reaper.MIDI_GetProjTimeFromPPQPos(take, sp + off)
              local e = reaper.MIDI_GetProjTimeFromPPQPos(take, ep + off)
              if s >= pos - ITEM_EPS and s < item_end - ITEM_EPS then
                local label = reaper.GetTrackMIDINoteNameEx(0, tr, pitch, chan)
                notes[#notes + 1] = { pitch = pitch, start = s, stop = math.min(e, item_end) }
                local p = pitches[pitch]
                if not p then p = { count = 0, label = label }; pitches[pitch] = p end
                p.count = p.count + 1
                p.label = p.label or label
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

-- Tempo an Projektzeit t: Schläge pro Minute in der Einheit der Taktart (6/8: Achtel) und Schläge pro Takt
local function tempo_at(t)
  local per_bar = reaper.TimeMap_GetTimeSigAtTime(0, t)
  return reaper.TimeMap2_GetDividedBpmAtTime(0, t), per_bar
end

-- Alle Marker (ohne Regionen): fn(Index, Marker-ID, Name, Position, Nummer, Farbe)
local function each_marker(fn)
  local i = 0
  while true do
    local rv, isrgn, pos, _, name, num, color = reaper.EnumProjectMarkers3(0, i)
    if rv == 0 then break end
    if not isrgn then
      local _, guid = reaper.GetSetProjectInfo_String(0, "MARKER_GUID:" .. i, "", false)
      fn(i, guid ~= "" and guid or ("idx" .. num), name, pos, num, color)
    end
    i = i + 1
  end
end

local function collect_markers(S)
  local out = {}
  each_marker(function(_, id, name, pos, num)
    if not (S.skip_hash_markers and name:sub(1, 1) == "#") then out[#out + 1] = { id = id, name = name, t = pos, num = num } end
  end)
  return out
end

-- Benennt Marker in einem Undo-Schritt um: rename[Marker-ID] = function(Name) → neuer Name. Position, Farbe und
-- GUID bleiben (gemessen in REAPER 7.79). Gibt die Zahl der geänderten Marker zurück.
function M.rename_markers(rename, undo_label)
  local todo = {}
  each_marker(function(i, id, name, pos, num, color)
    local new = rename[id] and rename[id](name)
    if new and new ~= name then todo[#todo + 1] = { i, pos, num, new, color } end
  end)
  if #todo == 0 then return 0 end
  reaper.Undo_BeginBlock()
  for _, t in ipairs(todo) do reaper.SetProjectMarkerByIndex2(0, t[1], false, t[2], 0, t[3], t[4], t[5], 0) end
  reaper.Undo_EndBlock(undo_label, -1)
  return #todo
end

-- Liest das aktive Projekt mit den Song-Einstellungen S. R.doc ist das Sync-Dokument, R.sig seine Signatur,
-- R.exec die Executor-Zuweisung (im Dokument nur bei exec_auto).
-- Zeitbezug: R.offset = Timecode an time0 (nie negativ), R.time0 = Projektzeit, die im Timecode 0 ist (bei negativem
-- Offset). Projektzeit t hat damit den Timecode t + offset - time0.
function M.analyze(S)
  local offset, fps, src = tc_offset(S)
  local time0 = math.max(0, -offset)
  offset = math.max(0, offset)
  local notes, pitches = collect_notes(S)
  local fade = S.main.fade_unit ~= "keep" and core.time_spec(S.main.fade, S.main.fade_unit) or nil
  local markers = core.prepare_markers(collect_markers(S), { time0 = time0, tempo = tempo_at, fade = fade,
    follow_all = S.main.follow_all })
  for _, m in ipairs(markers) do
    local g = S.cue_guids[m.id]
    if g then m.g, m.fg = g.c, g.f end
  end
  local mapping = {}
  for pi, b in pairs(S.bumps) do
    local m = {}
    for k, v in pairs(b) do m[k] = v end
    m.label = core.bump_label(pi, pitches[pi] and pitches[pi].label, b.label)
    mapping[pi] = m
  end
  local bumps = core.build_bumps(notes, mapping, { time0 = time0 })
  local main = settings.main_active(S) and S.main.seq or nil
  local slot_offset = (S.tc_offset_mode == "start" and offset) or (S.tc_offset_mode == "custom" and tc.parse_tc(S.tc_offset_custom, fps)) or nil
  -- Executors: bei jedem Sync (exec_auto) oder nur mit "Sync + Executors" (songs:sync_executors)
  local exec = S.exec_page and { page = S.exec_page, wing = S.exec_wing } or nil
  local doc = core.make_doc({
    project_id = S.project_id, project_name = S.project_name, tag = S.tag,
    tc_no = S.tc_no, offset = offset, duration = math.max(reaper.GetProjectLength(0) - time0, 1),
    tc_slot = (S.tc_slot and S.tc_slot ~= "keep") and S.tc_slot or nil, slot_offset = slot_offset,
    main_seq = main, main_trigger = S.main.trigger,
    exec = S.exec_auto and exec or nil,
  }, main and markers or nil, bumps)
  return { pitches = pitches, markers = markers, time0 = time0, offset = offset, fps = fps,
    tc_src = src, doc = doc, sig = core.signature(doc), exec = exec }
end

return M
