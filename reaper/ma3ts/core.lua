-- ma3ts/core.lua
-- Song → Sync-Dokument, ohne Reaper-API:
--   * Marker → Main-Sequenz (ein Cue pro Marker, stabil über die Marker-ID)
--   * Noten  → Bumps (jede Note = eine Sequenz mit festem Trigger)

local M = {}

local protocol = require("ma3ts.protocol")
M.TRIGGER = protocol.TRIGGER

-- Abstand, um den ein Release vor ein direkt folgendes Press derselben Sequenz gezogen wird
-- (20 ms = halbes Frame bei 25 fps), damit MA erst loslässt und dann neu drückt.
M.RELEASE_GAP = 0.020
M.EPS = 0.0005

-- Ziel-Cue eines Triggers mit Cue (Goto), solange keine eingetragen ist
M.DEFAULT_CUE = 1

local function round_ms(t) return math.floor(t * 1000 + 0.5) / 1000 end

---------------------------------------------------------------------------
-- Bumps
---------------------------------------------------------------------------

-- Eintrag einer Note, der gesendet wird: eingeschaltet, mit Sequenz und bekanntem Trigger
function M.bump_active(m)
  return m ~= nil and m.enabled ~= false and type(m.seq) == "number" and m.seq >= 1 and M.TRIGGER[m.trigger or ""] ~= nil
end

-- Name einer Note: Notenname aus Reaper, sonst der gespeicherte, sonst die Tonhöhe ("C3")
function M.bump_label(pitch, live, saved)
  local a, b = M.clean(live), M.clean(saved)
  if a ~= "" then return a end
  if b ~= "" then return b end
  return M.pitch_name(pitch)
end

--[[
 notes:   { {pitch=, start=, stop=}, ... }   Projektzeit in Sekunden
 mapping: [pitch] = { seq = n, trigger = "Top", cue = n?, enabled = bool, label = "Name"? }
 opts:    { time0 = Sekunde, die im Timecode 0 ist }

 Rückgabe: bumps = { {seq=, cue=?, name=?, key=Trigger der ersten Note, events={ {t=, trigger=, on=bool}, ... }}, ... }
 (nach seq sortiert)
]]
function M.build_bumps(notes, mapping, opts)
  opts = opts or {}
  local time0 = opts.time0 or 0
  local per_seq, order = {}, {}

  for _, n in ipairs(notes) do
    local m = mapping[n.pitch]
    if M.bump_active(m) then
      local trig = M.TRIGGER[m.trigger]
      local s = per_seq[m.seq]
      if not s then
        s = { items = {}, cue = nil, key = trig.name } -- key: Tastenfunktion des Executors (erste Note)
        per_seq[m.seq] = s
        order[#order + 1] = m.seq
      end
      if trig.cue then s.cue = m.cue or M.DEFAULT_CUE end
      if not s.name then
        local nm = M.clean(m.label)
        if nm ~= "" then s.name = nm end
      end
      s.items[#s.items + 1] = {
        trigger = trig.name, release = trig.release,
        start = math.max(0, n.start - time0), stop = math.max(0, n.stop - time0),
      }
    end
  end
  table.sort(order)

  local bumps = {}
  for _, seq in ipairs(order) do
    local s = per_seq[seq]
    table.sort(s.items, function(a, b)
      if a.start ~= b.start then return a.start < b.start end
      return a.stop < b.stop
    end)
    local events, open = {}, {}
    for _, it in ipairs(s.items) do
      events[#events + 1] = { t = it.start, trigger = it.trigger, on = true }
      if it.release then
        local r = open[it.trigger]
        if r and r > it.start + M.EPS then
          -- überlappende Noten: ein gehaltener Bereich, nur ein Release am Ende
          if it.stop > r then open[it.trigger] = it.stop end
        else
          if r then
            events[#events + 1] = { t = math.max(0, math.min(r, it.start - M.RELEASE_GAP)), trigger = it.trigger, on = false }
          end
          open[it.trigger] = it.stop
        end
      end
    end
    for trig, stop in pairs(open) do events[#events + 1] = { t = stop, trigger = trig, on = false } end
    for _, e in ipairs(events) do e.t = round_ms(e.t) end
    table.sort(events, function(a, b)
      if a.t ~= b.t then return a.t < b.t end
      if a.on ~= b.on then return not a.on end -- Release vor Press
      return a.trigger < b.trigger
    end)
    bumps[#bumps + 1] = { seq = seq, cue = s.cue, name = s.name, key = s.key, events = events }
  end
  return bumps
end

---------------------------------------------------------------------------
-- Marker
---------------------------------------------------------------------------

-- Zeitangabe: Zahl (Komma oder Punkt) und Einheit s = Sekunden (Standard), b = Beats, t = Takte
M.TIME_UNITS = { "s", "b", "t" }
local TIME_UNIT = { s = true, b = true, t = true }

function M.parse_number(s)
  s = tostring(s or ""):gsub("%s", "")
  if not s:match("^%d*[%.,]?%d+$") and not s:match("^%d+[%.,]$") then return nil end
  return tonumber((s:gsub(",", ".")))
end

-- (Zahl, Einheit) → {n=, unit=} oder nil
function M.time_spec(num, unit)
  local n = M.parse_number(num)
  unit = (unit or ""):lower()
  if unit == "" then unit = "s" end
  if not n or not TIME_UNIT[unit] then return nil end
  return { n = n, unit = unit }
end

-- Eingabe in der Tabelle: "2b", "1,5", "1 t", "0.5s" → {n=, unit=}; "" → false (keine eigene Zeit); Unlesbares → nil
function M.parse_spec(text)
  text = tostring(text or ""):gsub("%s", "")
  if text == "" then return false end
  local num, unit = text:match("^([%d%.,]+)(%a*)$")
  return num and M.time_spec(num, unit) or nil
end

-- 2.6 → "2,6" (Komma wie bei der Eingabe)
function M.num_text(n) return (string.format("%g", n):gsub("%.", ",")) end

-- {n=2, unit="b"} → "2b", {n=1, unit="t"} → "1t", {n=2.6, unit="s"} → "2,6 s"
function M.spec_text(spec)
  if spec.unit == "s" then return M.num_text(spec.n) .. " s" end
  return M.num_text(spec.n) .. spec.unit
end

-- Dauer in Sekunden: Beats und Takte nach dem Tempo an der Stelle (bpm = Schläge pro Minute in der Einheit
-- der Taktart, per_bar = Schläge pro Takt)
function M.seconds(spec, bpm, per_bar)
  if spec.unit == "s" then return round_ms(spec.n) end
  local beats = spec.unit == "t" and spec.n * per_bar or spec.n
  return round_ms(beats * 60 / bpm)
end

-- Steuerbefehle im Markernamen, Reihenfolge beliebig, jeder als eigenes Wort: "/f3t" Cue-Fade, "/d2,6" Cue-Delay,
-- "=" erlaubt ("/f=3t"), "++" am Ende = Follow-Cue. "more /f3t /d2b ++" → "more", follow, {f={n=3,unit="t"}, d=...}.
-- Nur am Wortanfang: "AC/DC 1/F2" bleibt ein Name. Unlesbare Befehle bleiben im Namen stehen, damit sie in MA auffallen.
local COMMAND = "(%s)/([fdFD])=?([%d%.,]+)(%a*)"

function M.parse_marker(name)
  local times = {}
  name = (" " .. M.clean(name)):gsub(COMMAND, function(space, k, num, unit)
    local spec = M.time_spec(num, unit)
    if not spec then return nil end
    times[k:lower()] = spec
    return space
  end)
  name = M.clean(name)
  local base = name:match("^(.-)%s*%+%+$")
  if base then name = M.clean(base) end
  return name, base ~= nil, times
end

-- Befehl im Markernamen: {n=2, unit="b"} → "/f2b"; Sekunden ohne Einheit ("/d2,6")
function M.command_text(k, spec)
  return "/" .. k .. M.num_text(spec.n) .. (spec.unit == "s" and "" or spec.unit)
end

-- Markername mit neuem Namen: lesbare Befehle (/f, /d, so wie sie geschrieben sind) und "++" bleiben, der übrige
-- Text wird name. Unlesbare Befehle gehören zum angezeigten Namen und werden mit ihm ersetzt.
function M.marker_with_name(raw, name)
  raw = tostring(raw or "")
  local parts = { M.clean(name) }
  for _, token in (" " .. raw):gmatch("(%s)(/[fdFD]=?[%d%.,]+%a*)") do
    local num, unit = token:match("^/[fdFD]=?([%d%.,]+)(%a*)$")
    if M.time_spec(num, unit) then parts[#parts + 1] = token end
  end
  local _, follow = M.parse_marker(raw)
  if follow then parts[#parts + 1] = "++" end
  return table.concat(parts, " ")
end

-- Markername mit neuen Zeiten: changes.f / changes.d = spec (setzen), false (entfernen) oder nil (lassen).
-- Lesbare Befehle der geänderten Zeiten fallen weg, die neuen stehen am Ende vor "++". Alles andere bleibt.
function M.marker_with_times(raw, changes)
  local name = (" " .. tostring(raw or "")):gsub(COMMAND, function(space, k, num, unit)
    if changes[k:lower()] == nil or not M.time_spec(num, unit) then return nil end
    return space
  end)
  name = name:gsub("%s%s+", " "):gsub("^%s+", ""):gsub("%s+$", "")
  local base, follow = name:match("^(.-)%s*(%+%+)$")
  if follow then name = base end
  local parts = { name }
  for _, k in ipairs({ "f", "d" }) do
    if changes[k] then parts[#parts + 1] = M.command_text(k, changes[k]) end
  end
  if follow then parts[#parts + 1] = follow end
  return (table.concat(parts, " "):gsub("^%s+", ""))
end

--[[
 markers: { {id=GUID, name=, t=Projektzeit}, ... } → nach Zeit sortiert, relativ zu time0
 opts: time0; tempo(t) → bpm, per_bar an Projektzeit t (Standard 120, 4);
       fade = Standard-Fade {n=, unit=} oder nil (dann bleiben Fade und Delay ohne Steuerbefehl in MA unverändert)
 Rückgabe je Marker: {id, name, t, follow, fade = Sekunden|nil, delay = Sekunden|nil, fade_spec, delay_spec,
   own_f / own_d = true, wenn der Marker selbst /f bzw. /d hat, own_times = eins von beiden}
]]
function M.prepare_markers(markers, opts)
  opts = opts or {}
  local time0 = opts.time0 or 0
  local tempo = opts.tempo or function() return 120, 4 end
  local out, seen = {}, {}
  for _, m in ipairs(markers) do
    if m.id and m.id ~= "" and not seen[m.id] then
      seen[m.id] = true
      local name, follow, times = M.parse_marker(m.name)
      if name == "" then name = "Marker " .. tostring(m.num or (#out + 1)) end
      local fade_spec = times.f or opts.fade
      local delay_spec = times.d or (opts.fade and { n = 0, unit = "s" }) or nil
      local bpm, per_bar = tempo(m.t)
      out[#out + 1] = { id = m.id, name = name, t = round_ms(math.max(0, m.t - time0)), follow = follow or nil,
        fade = fade_spec and M.seconds(fade_spec, bpm, per_bar), delay = delay_spec and M.seconds(delay_spec, bpm, per_bar),
        fade_spec = fade_spec, delay_spec = delay_spec, own_f = times.f and true or nil, own_d = times.d and true or nil,
        own_times = (times.f or times.d) and true or nil }
    end
  end
  table.sort(out, function(a, b) if a.t ~= b.t then return a.t < b.t end return a.id < b.id end)
  return out
end

---------------------------------------------------------------------------
-- Sync-Dokument
---------------------------------------------------------------------------

function M.clean(s)
  s = tostring(s or "")
  s = s:gsub("%c", " "):gsub('"', "'"):gsub("%s+", " "):gsub("^%s+", ""):gsub("%s+$", "")
  return s
end

--[[
 Das Sync-Dokument, wie es an MA geht (Prüfung: protocol.check_doc):
 doc = {
   v = protocol.VERSION, project = { id=, name= }, tag = "Opening" | nil,
   tc = { no=, name=, offset=sek, duration=sek, slot=protocol.SLOTS | nil, slot_offset=sek | nil },
   main = { seq=, name=, trigger=protocol.MAIN_TRIGGERS,
            markers={ {id=, name=, t=, follow=true|nil, fade=sek|nil, delay=sek|nil}, ... } } | nil,
   bumps = { {seq=, cue=?, name="Clap - Opening"|nil, note="Clap"|nil, key="Temp", ev={ {t, "Top", 1}, ... }}, ... },
   takeover = true | nil, force_names = true | nil,   -- setzt songs:sync für einen Sync
   drop_follow = { Marker-ID, ... } | nil,            -- ebenso: Follow-Cues dieser Marker (ohne "++") löschen
   force_times = { Marker-ID, ... } | nil,            -- ebenso: Fade/Delay auch über eine Änderung in MA schreiben
   exec = { page=, wing=1..6 } | nil,                 -- Executors zuweisen (protocol.exec_layout); bumps[i].key = Taste
 }
 Timecode und Main heißen nach dem Projekt ("Opening", "Main - Opening").
]]
function M.make_doc(info, markers, bumps)
  local doc = {
    v = protocol.VERSION,
    project = info.project_id and { id = info.project_id, name = M.clean(info.project_name) } or nil,
    tag = (M.clean(info.tag) ~= "") and M.clean(info.tag) or nil,
    tc = { no = info.tc_no, name = M.clean(info.project_name), offset = info.offset or 0, duration = info.duration or 0,
      slot = info.tc_slot, slot_offset = info.slot_offset },
    bumps = {},
  }
  if info.main_seq and markers then
    doc.main = { seq = info.main_seq, name = M.main_name(info.project_name),
      trigger = info.main_trigger or protocol.MAIN_TRIGGERS[1], markers = {} }
    for i, m in ipairs(markers) do
      doc.main.markers[i] = { id = m.id, name = m.name, t = m.t, follow = m.follow, fade = m.fade, delay = m.delay }
    end
  end
  for i, b in ipairs(bumps or {}) do
    local ev = {}
    for k, e in ipairs(b.events) do ev[k] = { e.t, e.trigger, e.on and 1 or 0 } end
    -- note: reiner Notenname, damit MA Sequenzen älterer Versionen (nur Notenname) erkennt
    local name = M.seq_name(b.name, info.project_name)
    doc.bumps[i] = { seq = b.seq, cue = b.cue, name = name, note = b.name, key = b.key, ev = ev }
  end
  doc.exec = info.exec
  return doc
end

-- Name einer Sequenz des Projekts: Projektname immer hinten ("Main - Opening", "Clap - Opening")
function M.seq_name(what, project)
  what, project = M.clean(what), M.clean(project)
  if what == "" then return nil end
  if project == "" then return what end
  return what .. " - " .. project
end

function M.main_name(project) return M.seq_name("Main", project) end

---------------------------------------------------------------------------
-- Hilfen
---------------------------------------------------------------------------

local NOTE_NAMES = { "C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B" }
function M.pitch_name(p) return NOTE_NAMES[p % 12 + 1] .. (p // 12 - 1) end

-- "hh:mm:ss:ff" (auch mit ; oder .) oder Sekunden → Sekunden; Unlesbares zählt als 0
function M.parse_tc(s, fps)
  fps = fps or 25
  s = tostring(s or ""):gsub("%s", "")
  local plain = s:match("^[%d%.]+$") and tonumber(s)
  if plain then return plain end
  local p = {}
  for x in s:gmatch("[^:;%.]+") do p[#p + 1] = tonumber(x) or 0 end
  return (p[1] or 0) * 3600 + (p[2] or 0) * 60 + (p[3] or 0) + (p[4] or 0) / fps
end

return M
