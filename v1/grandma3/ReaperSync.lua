-- ReaperSync – grandMA3 Plugin
-- Empfängt MIDI-Noten-Events aus Reaper (per OSC /cmd → Plugin "ReaperSync" "<payload>")
-- und schreibt sie in einen Timecode: ein Track pro Sequenz.
-- Existiert der Timecode schon, werden nur die Tracks befüllt, deren Target eine gesendete Sequenz ist
-- (egal in welcher TrackGroup). Alles andere im Timecode bleibt unverändert. Sequenzen ohne Track
-- bekommen einen neuen Track in der TrackGroup "Reaper".
--
-- Aufrufe:
--   Plugin "ReaperSync"                       → Status / Hilfe
--   Plugin "ReaperSync" "B|..." / "T|..." …   → Protokoll (kommt von Reaper)
--   Plugin "ReaperSync" "LOAD"                → reaper_sync.txt aus gma3_library laden
--   Plugin "ReaperSync" "LOAD /pfad/datei.txt"
--   Plugin "ReaperSync" "REAPPLY"             → letzten Stand erneut aufbauen

local pluginName, componentName, signalTable, myHandle = select(1, ...)

local CFG = {
  -- Fehlende Sequenzen anlegen (leer, mit Notenname beschriftet). false = Track überspringen.
  CREATE_MISSING_SEQUENCES = true,
  -- Name der TrackGroup im Timecode
  GROUP_NAME = "Reaper",
  -- Dateiname für LOAD (relativ zu gma3_library)
  LOAD_FILE = "reaper_sync.txt",
  -- Kennzeichnung (Track-Notiz) für Tracks, die dieses Plugin befüllt
  TRACK_NOTE = "ReaperSync",
  -- Detaillierte Ausgabe im Command Line History
  VERBOSE = false,
}

local PROTOCOL_VERSION = 1

local job = nil   -- gerade empfangener Sync
local last = nil  -- zuletzt erfolgreich angewendeter Sync

local function log(fmt, ...) Printf("[ReaperSync] " .. fmt, ...) end
local function err(fmt, ...) ErrPrintf("[ReaperSync] " .. fmt, ...) end
local function dbg(fmt, ...) if CFG.VERBOSE then log(fmt, ...) end end

local function split(s, sep)
  local out = {}
  for part in (s .. sep):gmatch("(.-)" .. sep:gsub("%p", "%%%0")) do out[#out + 1] = part end
  return out
end

---------------------------------------------------------------------------
-- XML
---------------------------------------------------------------------------

local function esc(s)
  return (tostring(s):gsub("&", "&amp;"):gsub("<", "&lt;"):gsub(">", "&gt;"):gsub('"', "&quot;"))
end

-- 3723.5 → "1h02m03.500", 83.25 → "1m23.250", 4.1 → "4.100"
local function ma_time(t)
  local ms = math.floor(t * 1000 + 0.5)
  local h = ms // 3600000
  local m = (ms // 60000) % 60
  local s = (ms % 60000) / 1000
  if h > 0 then return string.format("%dh%02dm%06.3f", h, m, s) end
  if m > 0 then return string.format("%dm%06.3f", m, s) end
  return string.format("%.3f", s)
end

local function data_version()
  local ok, v = pcall(function() return Version() end)
  if ok and type(v) == "string" and v:match("^%d+%.%d+") then return v end
  return "2.3.1.1"
end

local RT_ATTRS = 'Type="Key" Source="Original" UserProfile="0" User="0" Status="%s" IsRealtime="0" IsXFade="0" '
  .. 'IgnoreFollow="0" IgnoreCommand="0" Assert="0" IgnoreNetwork="0" FromTriggerNode="0" IgnoreExecTime="0" '
  .. 'IssuedByTimecode="0" FromLocalHardwareFader="1" IgnoreExecXFade="0" IsExecXFade="0" ExecToken="%s"'

local function add_events(add, events, indent)
  for _, e in ipairs(events) do
    add(string.format('%s<CmdEvent Name="%s" Time="%s">', indent, esc(e.token), ma_time(e.time)))
    add(indent .. '  <RealtimeCmd ' .. string.format(RT_ATTRS, e.on and "On" or "Off", esc(e.token)) .. '/>')
    add(indent .. '</CmdEvent>')
  end
end

local function xml_doc(body)
  local x = { '<?xml version="1.0" encoding="UTF-8"?>', string.format('<GMA3 DataVersion="%s">', data_version()) }
  body(function(s) x[#x + 1] = s end)
  x[#x + 1] = '</GMA3>'
  return table.concat(x, "\n") .. "\n"
end

-- Kompletter neuer Timecode. tracks: { {target=, name=, events={ {time=, token=, on=} } } }
local function timecode_xml(j, tracks)
  return xml_doc(function(add)
    add(string.format('  <Timecode Name="%s" Duration="%s" OffsetTCSlot="%s">',
      esc(j.tc_name), ma_time(j.duration), ma_time(j.offset)))
    add(string.format('    <TrackGroup Name="%s" Play="" Rec="No">', esc(CFG.GROUP_NAME)))
    add('      <MarkerTrack Name="Marker"/>')
    for _, tr in ipairs(tracks) do
      add(string.format('      <Track Name="%s" Target="%s" Play="" Rec="">', esc(tr.name), esc(tr.target)))
      add('        <TimeRange Duration="To End" Play="" Rec="">')
      add('          <CmdSubTrack>')
      add_events(add, tr.events, '            ')
      add('          </CmdSubTrack>')
      add('        </TimeRange>')
      add('      </Track>')
    end
    add('    </TrackGroup>')
    add('  </Timecode>')
  end)
end

-- Ein einzelner Track (für neue Tracks in einem bestehenden Timecode)
local function track_xml(tr)
  return xml_doc(function(add)
    add(string.format('  <Track Name="%s" Target="%s" Play="" Rec="">', esc(tr.name), esc(tr.target)))
    add('    <TimeRange Duration="To End" Play="" Rec="">')
    add('      <CmdSubTrack>')
    add_events(add, tr.events, '        ')
    add('      </CmdSubTrack>')
    add('    </TimeRange>')
    add('  </Track>')
  end)
end

-- Nur die Events (für einen vorhandenen Track: Import direkt in dessen CmdSubTrack)
local function subtrack_xml(events)
  return xml_doc(function(add)
    add('  <CmdSubTrack>')
    add_events(add, events, '    ')
    add('  </CmdSubTrack>')
  end)
end

-- "3h00m00:00", "58m00.00", "1m07.917", "-59m29:07", "12.5" → Sekunden (":ff" = Frames, 25 fps angenommen)
local function parse_ma_time(s)
  s = tostring(s or ""):gsub("%s", "")
  local sign = 1
  if s:sub(1, 1) == "-" then sign, s = -1, s:sub(2) end
  local h = tonumber(s:match("(%d+)h")) or 0
  local m = tonumber(s:match("(%d+)m")) or 0
  local rest = s:match("m([%d:%.]*)$") or (not s:find("[hm]") and s) or s:match("h([%d:%.]*)$") or ""
  local sec, frames = rest:match("^(%d+):(%d+)$")
  local secs
  if sec then secs = tonumber(sec) + tonumber(frames) / 25 else secs = tonumber(rest) or 0 end
  return sign * (h * 3600 + m * 60 + secs)
end

---------------------------------------------------------------------------
-- Show-Objekte
---------------------------------------------------------------------------

local function sequence_target(seq)
  -- gleiches Format wie im Timecode-Export: ShowData.DataPools.<Pool>.Sequences.<Name>
  local dp = seq:Parent():Parent()
  return string.format("ShowData.DataPools.%s.Sequences.%s", dp.name, seq.name)
end

local function get_sequence(no, label)
  local seq = DataPool().Sequences[no]
  if seq or not CFG.CREATE_MISSING_SEQUENCES then return seq, false end
  Cmd(string.format("Store Sequence %d /NoConfirm", no))
  seq = DataPool().Sequences[no]
  if seq and label and label ~= "" then
    Cmd(string.format('Label Sequence %d "%s"', no, label))
  end
  return seq, seq ~= nil
end

local function count_events(obj)
  local n = 0
  local kids = obj:Children() or {}
  for _, c in ipairs(kids) do
    if c:GetClass() == "CmdEvent" then n = n + 1 else n = n + count_events(c) end
  end
  return n
end

local function children_of(obj, class)
  local out = {}
  for _, c in ipairs(obj:Children() or {}) do
    if c:GetClass() == class then out[#out + 1] = c end
  end
  return out
end

local function target_addr(track)
  local ok, t = pcall(function() return track:Get("Target") end)
  if ok and t and type(t) ~= "string" then return t:Addr() end
  return nil
end

local function is_ours(track)
  local ok, n = pcall(function() return track:Get("Note") end)
  return ok and n == CFG.TRACK_NOTE
end

local function mark_ours(track)
  pcall(function() track:Set("Note", CFG.TRACK_NOTE) end)
end

-- Nur Cmd-Events des Tracks entfernen; TimeRanges und andere Subtracks bleiben.
local function clear_cmd_events(track)
  for _, rng in ipairs(children_of(track, "TimeRange")) do
    for _, sub in ipairs(children_of(rng, "CmdSubTrack")) do
      for i = sub:Count(), 1, -1 do sub:Delete(i) end
    end
  end
end

local function first_cmd_subtrack(track)
  local rng = children_of(track, "TimeRange")[1] or track:Append("TimeRange")
  return children_of(rng, "CmdSubTrack")[1] or rng:Append("CmdSubTrack")
end

local function write_file(dir, file, text)
  local fh = io.open(dir .. GetPathSeparator() .. file, "w")
  if not fh then return false end
  fh:write(text)
  fh:close()
  return true
end

---------------------------------------------------------------------------
-- Anwenden
---------------------------------------------------------------------------

-- Neuer Timecode: komplett per XML anlegen (inkl. Offset und Dauer).
local function apply_new(j, tracks, dir)
  Cmd(string.format("Store Timecode %d /NoConfirm", j.tc_no))
  local tc = DataPool().Timecodes[j.tc_no]
  if not tc then
    err("Timecode %d konnte nicht angelegt werden.", j.tc_no)
    return nil
  end
  if j.tc_name ~= "" then Cmd(string.format('Label Timecode %d "%s"', j.tc_no, j.tc_name)) end
  local file = "reapersync_timecode.xml"
  if not write_file(dir, file, timecode_xml(j, tracks)) then
    err("Kann %s nicht schreiben.", dir)
    return nil
  end
  if not tc:Import(dir, file) then
    err("Import fehlgeschlagen (%s%s%s).", dir, GetPathSeparator(), file)
    return nil
  end
  for _, g in ipairs(children_of(tc, "TrackGroup")) do
    for _, t in ipairs(children_of(g, "Track")) do mark_ours(t) end
  end
  return count_events(tc)
end

-- Vorhandener Timecode: nur die Tracks der gesendeten Sequenzen neu befüllen, alles andere bleibt.
local function apply_existing(j, tc, tracks, dir)
  -- Offset des Timecodes übernehmen: Event-Zeiten passend verschieben
  local tc_offset = parse_ma_time(tc:Get("OffsetTCSlot"))
  local shift = j.offset - tc_offset
  if math.abs(shift) < 0.5 then
    shift = 0
  else
    log("Offset TC Slot von Timecode %d (%s) weicht von Reaper (%s) ab - Events um %s verschoben.",
      j.tc_no, ma_time(math.max(tc_offset, 0)), ma_time(j.offset), ma_time(math.abs(shift)))
  end

  local by_target, ours = {}, {}
  for _, g in ipairs(children_of(tc, "TrackGroup")) do
    for _, t in ipairs(children_of(g, "Track")) do
      local a = target_addr(t)
      if a and not by_target[a] then by_target[a] = t end
      if is_ours(t) then ours[#ours + 1] = t end
    end
  end

  local group
  local function reaper_group()
    if group then return group end
    for _, g in ipairs(children_of(tc, "TrackGroup")) do
      if g.name == CFG.GROUP_NAME then group = g; return g end
    end
    group = tc:Append("TrackGroup")
    group:Set("Name", CFG.GROUP_NAME)
    return group
  end

  local touched, filled, added = {}, 0, 0
  local got = 0
  for _, tr in ipairs(tracks) do
    local events = tr.events
    if shift ~= 0 then
      events = {}
      for i, e in ipairs(tr.events) do events[i] = { time = math.max(0, e.time + shift), token = e.token, on = e.on } end
    end
    local track = by_target[tr.seq:Addr()]
    if track then
      clear_cmd_events(track)
      local sub = first_cmd_subtrack(track)
      write_file(dir, "reapersync_events.xml", subtrack_xml(events))
      sub:Import(dir, "reapersync_events.xml")
      filled = filled + 1
    else
      track = reaper_group():Append("Track")
      write_file(dir, "reapersync_track.xml", track_xml({ name = tr.name, target = tr.target, events = events }))
      track:Import(dir, "reapersync_track.xml")
      added = added + 1
    end
    mark_ours(track)
    touched[track:Addr()] = true
    got = got + count_events(track)
  end

  -- Tracks aus früheren Syncs, deren Note jetzt fehlt oder deaktiviert ist: leeren
  local emptied = 0
  for _, t in ipairs(ours) do
    if not touched[t:Addr()] and count_events(t) > 0 then
      clear_cmd_events(t)
      emptied = emptied + 1
    end
  end
  if emptied > 0 then log("%d Track(s) aus früheren Syncs geleert (Note entfernt oder deaktiviert).", emptied) end
  dbg("%d vorhandene Tracks befüllt, %d neu angelegt.", filled, added)
  return got, filled, added
end

local function apply(j)
  local tracks, created, missing = {}, {}, {}
  for i = 1, j.n_tracks do
    local t = j.tracks[i]
    local seq, was_created = get_sequence(t.seq, t.label)
    if was_created then created[#created + 1] = t.seq end
    if not seq then
      missing[#missing + 1] = t.seq
    elseif #t.events > 0 then
      local name = t.label ~= "" and string.format("%d %s", t.seq, t.label) or tostring(t.seq)
      tracks[#tracks + 1] = { seq = seq, target = sequence_target(seq), name = name, events = t.events }
    end
  end
  local expected = 0
  for _, t in ipairs(tracks) do expected = expected + #t.events end

  local dir = GetPath("temp", true)
  local tc = DataPool().Timecodes[j.tc_no]
  local got, detail
  if tc then
    local filled, added
    got, filled, added = apply_existing(j, tc, tracks, dir)
    detail = string.format("%d vorhandene Tracks befüllt, %d neu", filled, added)
  else
    got = apply_new(j, tracks, dir)
    if not got then return false end
    detail = "neu angelegt"
  end

  if got ~= expected then
    err("Timecode %d: %d von %d Events angekommen. XML liegt in %s", j.tc_no, got, expected, dir)
  else
    log("Timecode %d \"%s\": %d Tracks, %d Events aktualisiert (%s).",
      j.tc_no, DataPool().Timecodes[j.tc_no].name, #tracks, got, detail)
  end
  if #created > 0 then log("Neue leere Sequenzen angelegt: %s", table.concat(created, ", ")) end
  if #missing > 0 then err("Sequenzen fehlen (übersprungen): %s", table.concat(missing, ", ")) end
  return true
end

---------------------------------------------------------------------------
-- Protokoll
---------------------------------------------------------------------------

local function handle(payload)
  local f = split(payload, "|")
  local kind, sid = f[1], f[2]

  if kind == "B" then
    if tonumber(f[3]) ~= PROTOCOL_VERSION then
      err("Protokollversion %s passt nicht zum Plugin (%d). Plugin und Reaper-Skript aktualisieren.", tostring(f[3]), PROTOCOL_VERSION)
      job = nil
      return
    end
    job = {
      sid = sid, tc_no = tonumber(f[4]), tc_name = f[5] or "",
      offset = tonumber(f[6]) or 0, duration = tonumber(f[7]) or 0,
      tracks = {}, n_tracks = 0, n_events = 0,
    }
    dbg("Sync %s gestartet -> Timecode %d", sid, job.tc_no)
    return
  end

  if not job or job.sid ~= sid then
    dbg("Nachricht %s ohne passenden Sync-Start verworfen.", kind)
    return
  end

  if kind == "T" then
    local idx = tonumber(f[3])
    job.tracks[idx] = { seq = tonumber(f[4]), label = f[5] or "", events = {} }
    job.n_tracks = math.max(job.n_tracks, idx)
  elseif kind == "E" then
    for ev in (f[3] or ""):gmatch("%S+") do
      local idx, token, on, t = ev:match("^(%d+),([^,]+),([01]),([%d%.]+)$")
      local tr = idx and job.tracks[tonumber(idx)]
      if tr then
        tr.events[#tr.events + 1] = { token = token, on = on == "1", time = tonumber(t) }
        job.n_events = job.n_events + 1
      end
    end
  elseif kind == "C" then
    local n_tracks, n_events = tonumber(f[3]), tonumber(f[4])
    local complete = job.n_tracks == n_tracks and job.n_events == n_events
    for i = 1, n_tracks do complete = complete and job.tracks[i] ~= nil end
    if not complete then
      err("Sync %s unvollständig (%d/%d Tracks, %d/%d Events) - in Reaper erneut senden.",
        sid, job.n_tracks, n_tracks, job.n_events, n_events)
      job = nil
      return
    end
    local j = job
    job = nil
    if apply(j) then last = j end
  end
end

local function load_file(path)
  if not path or path == "" then
    path = GetPath(Enums.PathType.Library) .. GetPathSeparator() .. CFG.LOAD_FILE
  end
  local fh = io.open(path, "r")
  if not fh then
    err("Datei nicht gefunden: %s", path)
    return
  end
  for raw in fh:lines() do
    local line = raw:gsub("\r$", "")
    if line ~= "" and not line:match("^#") then handle(line) end
  end
  fh:close()
end

local function Main(display, arg)
  arg = arg and arg:gsub("^%s+", ""):gsub("%s+$", "") or ""
  if arg == "" then
    log("Bereit. Protokoll v%d, TrackGroup \"%s\".", PROTOCOL_VERSION, CFG.GROUP_NAME)
    if last then
      log("Letzter Sync: Timecode %d \"%s\", %d Tracks, %d Events.", last.tc_no, last.tc_name, last.n_tracks, last.n_events)
    else
      log("Noch kein Sync empfangen. In Reaper: MA3_ReaperSync.lua -> Senden.")
    end
    return
  end
  local cmd, rest = arg:match("^(%u+)%s*(.*)$")
  if cmd == "LOAD" then
    load_file(rest)
  elseif cmd == "REAPPLY" then
    if last then apply(last) else err("Noch kein Sync vorhanden.") end
  else
    handle(arg)
  end
end

return Main
