-- ma3ts/core.lua
-- Reine Logik für MA3 Timecode Sync (ohne Reaper-API, mit plain Lua testbar):
--   * Marker  → Main-Sequenz (ein Cue pro Marker, stabil über die Marker-ID)
--   * Noten   → Bumps (jede Note = eine Sequenz mit festem Trigger)
--   * Sync-Dokument, Aufteilen in UDP-Pakete

local M = {}

M.PROTOCOL = 4

-- Trigger, die grandMA3 im Timecode als Token kennt.
-- release: Note-Ende erzeugt ein Release (Taste loslassen). cue: braucht eine Ziel-Cue-Nummer.
M.TRIGGERS = {
  { name = "Top",    release = false, hint = "Startet die Sequenz beim ersten Cue" },
  { name = "Go+",    release = false, hint = "Nächster Cue" },
  { name = "Goto",   release = false, cue = true, hint = "Springt auf einen festen Cue" },
  { name = "Temp",   release = true,  hint = "An, solange die Note läuft" },
  { name = "Flash",  release = true,  hint = "Flash, solange die Note läuft" },
  { name = "Swop",   release = true,  hint = "Swop, solange die Note läuft" },
  { name = "On",     release = false, hint = "Schaltet ein" },
  { name = "Off",    release = false, hint = "Schaltet aus" },
  { name = "Toggle", release = false, hint = "Schaltet um" },
}
M.TRIGGER = {}
for i, t in ipairs(M.TRIGGERS) do t.index = i; M.TRIGGER[t.name] = t end

M.MAIN_TRIGGERS = { "Go+", "Goto" }

-- Abstand, um den ein Release vor ein direkt folgendes Press derselben Sequenz gezogen wird
-- (20 ms = halbes Frame bei 25 fps), damit MA erst loslässt und dann neu drückt.
M.RELEASE_GAP = 0.020
M.EPS = 0.0005

local function round_ms(t) return math.floor(t * 1000 + 0.5) / 1000 end

---------------------------------------------------------------------------
-- Bumps
---------------------------------------------------------------------------

--[[
 notes:   { {pitch=, start=, stop=, label=?}, ... }   Projektzeit in Sekunden
 mapping: [pitch] = { seq = n, trigger = "Top", cue = n?, enabled = bool, label = "Name"? }
 opts:    { time0 = Sekunde, die im Timecode 0 ist }

 Rückgabe: bumps = { {seq=, cue=?, events={ {t=, trigger=, on=bool}, ... }}, ... } (nach seq sortiert),
           stats = { notes=, events=, unmapped=, pitches = {[pitch]=count} }
]]
function M.build_bumps(notes, mapping, opts)
  opts = opts or {}
  local time0 = opts.time0 or 0
  local stats = { notes = 0, events = 0, unmapped = 0 }
  local per_seq, order = {}, {}

  for _, n in ipairs(notes) do
    local m = mapping[n.pitch]
    local trig = m and M.TRIGGER[m.trigger or ""]
    if not m or m.enabled == false or not m.seq or m.seq < 1 or not trig then
      stats.unmapped = stats.unmapped + 1
    else
      stats.notes = stats.notes + 1
      local s = per_seq[m.seq]
      if not s then
        s = { items = {}, cue = nil }
        per_seq[m.seq] = s
        order[#order + 1] = m.seq
      end
      if trig.cue and m.cue then s.cue = m.cue end
      -- Notenname (z. B. "Boom1-3"), daraus wird der Sequenzname "<Note> - <Projekt>"
      if not s.name then
        local nm = M.clean(m.label or n.label or "")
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
    stats.events = stats.events + #events
    bumps[#bumps + 1] = { seq = seq, cue = s.cue, name = s.name, events = events }
  end
  return bumps, stats
end

---------------------------------------------------------------------------
-- Marker
---------------------------------------------------------------------------

-- markers: { {id=GUID, name=, t=Projektzeit}, ... } → nach Zeit sortiert, relativ zu time0
function M.prepare_markers(markers, opts)
  opts = opts or {}
  local time0 = opts.time0 or 0
  local out, seen = {}, {}
  for _, m in ipairs(markers) do
    if m.id and m.id ~= "" and not seen[m.id] then
      seen[m.id] = true
      local name = M.clean(m.name)
      -- "Hit++" → Cue "Hit" plus Follow-Cue "++Hit"
      local base = name:match("^(.-)%s*%+%+$")
      local follow = base ~= nil
      if follow then name = base end
      if name == "" then name = "Marker " .. tostring(m.num or (#out + 1)) end
      out[#out + 1] = { id = m.id, name = name, t = round_ms(math.max(0, m.t - time0)), num = m.num, follow = follow or nil }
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
 doc = {
   v = 4, project = { id=, name= }, tag = "Opening" | nil,
   tc = { no=, name=, offset=sek, duration=sek, slot="internal"|"selected"|"1".."16"|nil, slot_offset=sek|nil },
   main = { seq=, name=, trigger="Go+"|"Goto", markers={ {id=, name=, t=}, ... } } | nil,
   bumps = { {seq=, cue=?, ev={ {t, "Top", 1}, ... }}, ... },
 }
]]
function M.make_doc(info, markers, bumps)
  local doc = {
    v = M.PROTOCOL,
    project = info.project_id and { id = info.project_id, name = M.clean(info.project_name) } or nil,
    tag = (M.clean(info.tag) ~= "") and M.clean(info.tag) or nil,
    tc = { no = info.tc_no, name = M.clean(info.tc_name), offset = info.offset or 0, duration = info.duration or 0,
      slot = info.tc_slot, slot_offset = info.slot_offset },
    bumps = {},
  }
  if info.main_seq and markers then
    doc.main = { seq = info.main_seq, name = M.clean(info.main_name), trigger = info.main_trigger or "Go+", markers = {} }
    for i, m in ipairs(markers) do doc.main.markers[i] = { id = m.id, name = m.name, t = m.t, follow = m.follow } end
  end
  for i, b in ipairs(bumps or {}) do
    local ev = {}
    for k, e in ipairs(b.events) do ev[k] = { e.t, e.trigger, e.on and 1 or 0 } end
    -- Sequenzname: "<Note> - <Projekt>"; note erlaubt, frühere reine Notennamen zu erkennen
    local name = M.seq_name(b.name, info.project_name)
    doc.bumps[i] = { seq = b.seq, cue = b.cue, name = name, note = b.name, ev = ev }
  end
  return doc
end

-- Name einer Sequenz des Projekts: Projektname immer hinten ("Main - Opening", "Clap - Opening")
function M.seq_name(what, project)
  what, project = M.clean(what), M.clean(project)
  if what == "" then return nil end
  if project == "" then return what end
  return what .. " - " .. project
end

M.CHUNK = 7000     -- Start-Stückgröße in Bytes
M.MAX_DGRAM = 8000 -- Bytes je UDP-Paket: unter der LuaSocket-Grenze (8192) und dem macOS-Limit (9216)

-- Teilt text so, dass jede fertige Nachricht encode(stück, i, n) höchstens limit Bytes hat.
-- JSON verdoppelt Anführungszeichen und Backslashes; deshalb wird gemessen statt geschätzt.
function M.split_for_udp(text, encode, limit, size)
  limit, size = limit or M.MAX_DGRAM, size or M.CHUNK
  while true do
    local parts = M.chunks(text, size)
    local fits = true
    for i, p in ipairs(parts) do
      if #encode(p, i, #parts) > limit then fits = false; break end
    end
    if fits or size <= 256 then return parts end
    size = math.floor(size * 0.75)
  end
end

function M.chunks(str, size)
  size = size or M.CHUNK
  local parts = {}
  for i = 1, math.max(1, #str), size do parts[#parts + 1] = str:sub(i, i + size - 1) end
  return parts
end

---------------------------------------------------------------------------
-- Hilfen
---------------------------------------------------------------------------

local NOTE_NAMES = { "C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B" }
function M.pitch_name(p) return NOTE_NAMES[p % 12 + 1] .. (p // 12 - 1) end

function M.format_tc(sec, fps)
  fps = fps or 25
  sec = math.max(0, sec or 0)
  local frames = math.floor(sec * fps + 0.5)
  local s = frames // fps
  return string.format("%02d:%02d:%02d:%02d", s // 3600, (s // 60) % 60, s % 60, frames % fps)
end

function M.parse_tc(s, fps)
  fps = fps or 25
  s = tostring(s or ""):gsub("%s", "")
  if s:match("^[%d%.]+$") then return tonumber(s) end
  local p = {}
  for x in s:gmatch("[^:;%.]+") do p[#p + 1] = tonumber(x) or 0 end
  return (p[1] or 0) * 3600 + (p[2] or 0) * 60 + (p[3] or 0) + (p[4] or 0) / fps
end

function M.format_time(sec)
  sec = math.max(0, sec or 0)
  local m = math.floor(sec / 60)
  return string.format("%d:%06.3f", m, sec - m * 60)
end

return M
