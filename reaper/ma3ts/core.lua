-- ma3ts/core.lua
-- Song → Sync-Dokument, ohne Reaper-API:
--   * Marker → Main-Sequenz (ein Cue pro Marker, stabil über die Marker-ID)
--   * Noten  → Bumps (jede Note = eine Sequenz mit festem Trigger)

local M = {}

local protocol = require("ma3ts.protocol")

-- Abstand, um den ein Release vor ein direkt folgendes Press derselben Sequenz gezogen wird
-- (20 ms = halbes Frame bei 25 fps), damit MA erst loslässt und dann neu drückt.
M.RELEASE_GAP = 0.020
-- Notenzeiten, die weniger als eine halbe ms auseinander liegen, gelten als gleich (Event-Zeiten: auf ms gerundet)
M.EPS = 0.0005

-- Ziel-Cue eines Triggers mit Cue (Goto), solange keine eingetragen ist
M.DEFAULT_CUE = 1

local function round_ms(t) return math.floor(t * 1000 + 0.5) / 1000 end

---------------------------------------------------------------------------
-- Bumps
---------------------------------------------------------------------------

-- Unpress-Action (Note-Ende) eines Eintrags: OFF_RELEASE (die Taste des Press loslassen), OFF_NONE (nichts),
-- ein Trigger ("Go+") oder das Loslassen eines anderen Triggers mit Release ("Temp~", nur aus MA übernommen).
-- Ohne eigene Wahl (off = nil): Loslassen bei Triggern mit Release, sonst nichts. Was nicht geht, ist nichts.
M.OFF_RELEASE, M.OFF_NONE = "release", "none"
local function releasable(name) local t = protocol.TRIGGER[name]; return t ~= nil and t.release == true end
function M.off_of(m)
  local rel = releasable(m.trigger)
  local off = m.off
  if off == nil then return rel and M.OFF_RELEASE or M.OFF_NONE end
  if off == M.OFF_RELEASE then return rel and off or M.OFF_NONE end
  if off == M.OFF_NONE or protocol.TRIGGER[off] then return off end
  local token, on = protocol.parse_action(off)
  if on == false and releasable(token) then return token == m.trigger and M.OFF_RELEASE or off end
  return M.OFF_NONE
end

-- Rollen der Events einer Note (protocol.lua, Bump-Actions)
function M.press_role(pitch) return tostring(pitch) .. "p" end
function M.unpress_role(pitch) return tostring(pitch) .. "u" end

-- Actions eines Eintrags als protocol.action: press, unpress ("" = nichts)
function M.bump_actions(m)
  local press = protocol.TRIGGER[m.trigger]
  local function cue_of(t, c) return protocol.TRIGGER[t].cue and (c or M.DEFAULT_CUE) or nil end
  local p = protocol.action(m.trigger, true, cue_of(m.trigger, m.cue))
  local off = M.off_of(m)
  if off == M.OFF_NONE then return p, "" end
  if off == M.OFF_RELEASE then return p, protocol.action(press.name, false) end
  if not protocol.TRIGGER[off] then return p, off end -- Loslassen eines anderen Triggers
  return p, protocol.action(off, true, cue_of(off, m.off_cue))
end

-- Eintrag einer Note, der gesendet wird: eingeschaltet, mit Sequenz und bekanntem Trigger
function M.bump_active(m)
  return m ~= nil and m.enabled ~= false and type(m.seq) == "number" and m.seq >= 1 and protocol.TRIGGER[m.trigger] ~= nil
end

-- Name einer Note: Notenname aus Reaper, sonst der gespeicherte, sonst die Tonhöhe ("C3")
function M.bump_label(pitch, live, saved)
  local a, b = protocol.clean(live), protocol.clean(saved)
  if a ~= "" then return a end
  if b ~= "" then return b end
  return M.pitch_name(pitch)
end

--[[
 notes:   { {pitch=, start=, stop=}, ... }   Projektzeit in Sekunden
 mapping: [pitch] = { seq = n, trigger = "Top", cue = n?, off = off_of | nil, off_cue = n?, enabled = bool, label = "Name"? }
 opts:    { time0 = Sekunde, die im Timecode 0 ist }

 Je Note ein Press am Anfang und, je nach Unpress-Action (off_of), am Ende ein Release (Loslassen) oder ein
 weiterer Trigger. Überlappende Noten mit Loslassen sind ein gehaltener Bereich mit einem Release am Ende; ein
 Release direkt vor einem Press derselben Sequenz rückt um RELEASE_GAP nach vorn.
 Rückgabe: bumps = { {seq=, name=?, key=Trigger der ersten Note, events={ {t=, trigger=, on=bool, role=, cue=?}, ... }}, ... }
 (nach seq sortiert; Events nach Zeit, bei gleicher Zeit Note-Ende vor Note-Anfang)
]]
function M.build_bumps(notes, mapping, opts)
  opts = opts or {}
  local time0 = opts.time0 or 0
  local per_seq, order = {}, {}

  for _, n in ipairs(notes) do
    local m = mapping[n.pitch]
    if M.bump_active(m) then
      local s = per_seq[m.seq]
      if not s then
        s = { items = {}, key = m.trigger } -- key: Tastenfunktion des Executors (erste Note)
        per_seq[m.seq] = s
        order[#order + 1] = m.seq
      end
      if not s.name then
        local nm = protocol.clean(m.label)
        if nm ~= "" then s.name = nm end
      end
      local press, unpress = M.bump_actions(m)
      s.items[#s.items + 1] = { press = press, unpress = unpress, release = select(2, protocol.parse_action(unpress)) == false,
        pitch = n.pitch, start = math.max(0, n.start - time0), stop = math.max(0, n.stop - time0) }
    end
  end
  table.sort(order)

  local function event(t, action, role, edge)
    local token, on, cue = protocol.parse_action(action)
    return { t = t, trigger = token, on = on, role = role, cue = cue, edge = edge }
  end
  local bumps = {}
  for _, seq in ipairs(order) do
    local s = per_seq[seq]
    table.sort(s.items, function(a, b)
      if a.start ~= b.start then return a.start < b.start end
      return a.stop < b.stop
    end)
    local events, open = {}, {}
    for _, it in ipairs(s.items) do
      events[#events + 1] = event(it.start, it.press, M.press_role(it.pitch), 1)
      if it.release then
        local r = open[it.unpress]
        if r and r.stop > it.start + M.EPS then
          -- überlappende Noten: ein gehaltener Bereich, nur ein Release am Ende
          if it.stop > r.stop then r.stop = it.stop end
        else
          if r then
            events[#events + 1] = event(math.max(0, math.min(r.stop, it.start - M.RELEASE_GAP)), it.unpress, r.role, 0)
          end
          open[it.unpress] = { stop = it.stop, role = M.unpress_role(it.pitch) }
        end
      elseif it.unpress ~= "" then
        events[#events + 1] = event(it.stop, it.unpress, M.unpress_role(it.pitch), 0)
      end
    end
    for a, r in pairs(open) do events[#events + 1] = event(r.stop, a, r.role, 0) end
    for _, e in ipairs(events) do e.t = round_ms(e.t) end
    table.sort(events, function(a, b)
      if a.t ~= b.t then return a.t < b.t end
      if a.edge ~= b.edge then return a.edge < b.edge end -- Note-Ende vor Note-Anfang
      if a.trigger ~= b.trigger then return a.trigger < b.trigger end
      return a.role < b.role
    end)
    for _, e in ipairs(events) do e.edge = nil end
    bumps[#bumps + 1] = { seq = seq, name = s.name, key = s.key, events = events }
  end
  return bumps
end

---------------------------------------------------------------------------
-- Marker
---------------------------------------------------------------------------

-- Zeitangabe: Zahl (Komma oder Punkt) und Einheit, ohne Einheit Sekunden
M.UNITS = { { id = "s", label = "Sekunden" }, { id = "b", label = "Beats" }, { id = "t", label = "Takte" } }
local UNIT = {}
for _, u in ipairs(M.UNITS) do UNIT[u.id] = true end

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
  if not n or not UNIT[unit] then return nil end
  return { n = n, unit = unit }
end

-- Eingabe in der Tabelle: "2b", "1,5", "1 t", "0.5s" → {n=, unit=}; "" → false (keine eigene Zeit); Unlesbares → nil
function M.parse_spec(text)
  text = tostring(text or ""):gsub("%s", "")
  if text == "" then return false end
  local num, unit = text:match("^([%d%.,]+)(%a*)$")
  return num and M.time_spec(num, unit) or nil
end

-- Zahl mit Komma wie bei der Eingabe: 2.6 → "2,6"; fmt = Format für string.format (Standard "%g", "%.2f" → "2,60")
function M.num_text(n, fmt) return (string.format(fmt or "%g", n):gsub("%.", ",")) end

-- Anzeige in Tabelle und Fahne: {n=2, unit="b"} → "2b", {n=1, unit="t"} → "1t", {n=2.6, unit="s"} → "2,6 s"
function M.spec_text(spec)
  if spec.unit == "s" then return M.num_text(spec.n) .. " s" end
  return M.num_text(spec.n) .. spec.unit
end

function M.same_spec(a, b) return a.unit == b.unit and a.n == b.n end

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
-- Treffer: Leerraum davor, Befehl wie geschrieben, Kürzel (protocol.TIMES), Zahl, Einheit
local SHORTS = ""
for _, tk in ipairs(protocol.TIMES) do SHORTS = SHORTS .. tk.short .. tk.short:upper() end
local COMMAND = "(%s)(/([" .. SHORTS .. "])=?([%d%.,]+)(%a*))"
local FOLLOW = "++"
local FOLLOW_END = "^(.-)%s*" .. FOLLOW:gsub("%p", "%%%0") .. "$"

-- Name → Name ohne "++" am Ende, Follow?
local function split_follow(name)
  local base = name:match(FOLLOW_END)
  if base then return base, true end
  return name, false
end

function M.parse_marker(name)
  local times = {}
  name = (" " .. protocol.clean(name)):gsub(COMMAND, function(space, _, k, num, unit)
    local spec = M.time_spec(num, unit)
    if not spec then return nil end
    times[k:lower()] = spec
    return space
  end)
  local base, follow = split_follow(protocol.clean(name))
  return protocol.clean(base), follow, times
end

-- Befehl im Markernamen: {n=2, unit="b"} → "/f2b"; Sekunden ohne Einheit ("/d2,6")
function M.command_text(k, spec)
  return "/" .. k .. M.num_text(spec.n) .. (spec.unit == "s" and "" or spec.unit)
end

-- Markername mit neuem Namen: lesbare Befehle (/f, /d, so wie sie geschrieben sind) und "++" bleiben, der übrige
-- Text wird name. Unlesbare Befehle gehören zum angezeigten Namen und werden mit ihm ersetzt.
function M.marker_with_name(raw, name)
  raw = tostring(raw or "")
  local parts = { protocol.clean(name) }
  for _, token, _, num, unit in (" " .. raw):gmatch(COMMAND) do
    if M.time_spec(num, unit) then parts[#parts + 1] = token end
  end
  local _, follow = M.parse_marker(raw)
  if follow then parts[#parts + 1] = FOLLOW end
  return table.concat(parts, " ")
end

-- Markername mit neuen Zeiten: changes.f / changes.d = spec (setzen), false (entfernen) oder nil (lassen).
-- Lesbare Befehle der geänderten Zeiten fallen weg, die neuen stehen am Ende vor "++". Alles andere bleibt.
function M.marker_with_times(raw, changes)
  local name = (" " .. tostring(raw or "")):gsub(COMMAND, function(space, _, k, num, unit)
    if changes[k:lower()] == nil or not M.time_spec(num, unit) then return nil end
    return space
  end)
  name = name:gsub("%s%s+", " "):gsub("^%s+", ""):gsub("%s+$", "")
  local follow
  name, follow = split_follow(name)
  local parts = { name }
  for _, tk in ipairs(protocol.TIMES) do
    local spec = changes[tk.short]
    if spec then parts[#parts + 1] = M.command_text(tk.short, spec) end
  end
  if follow then parts[#parts + 1] = FOLLOW end
  return (table.concat(parts, " "):gsub("^%s+", ""))
end

--[[
 markers: { {id=GUID, name=, t=Projektzeit}, ... } → nach Zeit sortiert, relativ zu time0
 opts: time0; tempo(t) → bpm, per_bar an Projektzeit t (Standard 120, 4);
       fade = Standard-Fade {n=, unit=} oder nil (dann bleiben Fade und Delay ohne Steuerbefehl in MA unverändert);
       follow_all = true: jeder Marker gilt, als stünde "++" am Ende
 Rückgabe je Marker, Zeiten je tk aus protocol.TIMES:
   {id, name, t, follow, [tk.key] = Sekunden|nil (fade, delay: so gehen sie an MA),
    spec = {[tk.short] = {n=, unit=}}, own = {[tk.short] = true, wenn der Marker selbst /f bzw. /d hat}}
 Ein Standard-Fade bringt Delay 0 mit: Fade und Delay eines Cues gehören dann beide Reaper.
]]
function M.prepare_markers(markers, opts)
  opts = opts or {}
  local time0 = opts.time0 or 0
  local tempo = opts.tempo or function() return 120, 4 end
  local default = { f = opts.fade, d = opts.fade and { n = 0, unit = "s" } or nil }
  local out, seen = {}, {}
  for _, m in ipairs(markers) do
    if m.id and m.id ~= "" and not seen[m.id] then
      seen[m.id] = true
      local name, follow, times = M.parse_marker(m.name)
      if name == "" then name = "Marker " .. tostring(m.num or (#out + 1)) end
      local bpm, per_bar = tempo(m.t)
      local pm = { id = m.id, name = name, t = round_ms(math.max(0, m.t - time0)),
        follow = (follow or opts.follow_all) and true or nil, spec = {}, own = {} }
      for _, tk in ipairs(protocol.TIMES) do
        local spec = times[tk.short] or default[tk.short]
        pm.spec[tk.short], pm.own[tk.short] = spec, times[tk.short] and true or nil
        pm[tk.key] = spec and M.seconds(spec, bpm, per_bar)
      end
      out[#out + 1] = pm
    end
  end
  table.sort(out, function(a, b) if a.t ~= b.t then return a.t < b.t end return a.id < b.id end)
  return out
end

---------------------------------------------------------------------------
-- Sync-Dokument
---------------------------------------------------------------------------

-- Das Sync-Dokument, wie es an MA geht. Form und Prüfung: protocol.lua, Abschnitt "Sync-Dokument".
function M.make_doc(info, markers, bumps)
  local doc = {
    v = protocol.VERSION,
    project = info.project_id and { id = info.project_id, name = protocol.clean(info.project_name) } or nil,
    tag = (protocol.clean(info.tag) ~= "") and protocol.clean(info.tag) or nil,
    tc = { no = info.tc_no, name = protocol.clean(info.project_name), offset = info.offset or 0, duration = info.duration or 0,
      slot = info.tc_slot, slot_offset = info.slot_offset },
    bumps = {},
  }
  if info.main_seq and markers then
    doc.main = { seq = info.main_seq, name = M.main_name(info.project_name),
      trigger = info.main_trigger or protocol.MAIN_TRIGGERS[1], markers = {} }
    for i, m in ipairs(markers) do
      local dm = { id = m.id, name = m.name, t = m.t, follow = m.follow, g = m.g, fg = m.fg }
      for _, tk in ipairs(protocol.TIMES) do dm[tk.key] = m[tk.key] end
      doc.main.markers[i] = dm
    end
  end
  for i, b in ipairs(bumps) do
    local ev = {}
    for k, e in ipairs(b.events) do ev[k] = { e.t, e.trigger, e.on and 1 or 0, e.role, e.cue } end
    -- Migration für Shows von vor 3.0 (einzige Stelle in Reaper): Bump-Sequenzen hießen damals nur nach der Note.
    -- note trägt diesen Namen, damit das Plugin ihn als früher vergeben erkennt und ersetzt.
    doc.bumps[i] = { seq = b.seq, name = M.seq_name(b.name, info.project_name), note = b.name, key = b.key, ev = ev }
  end
  doc.exec = info.exec
  return doc
end

-- Name einer Sequenz des Projekts: Projektname immer hinten ("Main - Opening", "Clap - Opening")
function M.seq_name(what, project)
  what, project = protocol.clean(what), protocol.clean(project)
  if what == "" then return nil end
  if project == "" then return what end
  return what .. " - " .. project
end

function M.main_name(project) return M.seq_name("Main", project) end

---------------------------------------------------------------------------
-- Ziele aus der Song-Nummer
---------------------------------------------------------------------------

-- Schema der Show: Song n → Timecode n, Main-Sequenz n·100+1, Bumps ab n·100+2 (nach Tonhöhe), Page n+10.
-- Song 13 → TC 13, Main 1301, Bumps 1302…, Page 23.
M.SONG_BLOCK, M.SONG_PAGE_OFFSET = 100, 10
M.SONG_MAX = (protocol.MAX_POOL + 1) // M.SONG_BLOCK - 1

function M.song_no(v)
  v = math.tointeger(tonumber(v))
  return v and v >= 1 and v <= M.SONG_MAX and v or nil
end

-- Vorschläge für die leeren Ziele von S: {tc=, main=, page=, bumps={{pitch=, seq=}, ...}}; gesetzte Ziele bleiben
-- (Feld nil). pitches = Noten im Projekt ([Tonhöhe] = ...). Ausgeschaltete Bumps bekommen nichts. Bump-Nummern
-- überspringen Sequenzen, die der Song schon nutzt, und bleiben im Block des Songs.
function M.song_targets(S, n, pitches)
  local base = n * M.SONG_BLOCK
  local t = { bumps = {} }
  if not S.tc_no then t.tc = n end
  if S.main.enabled and not S.main.seq then t.main = base + 1 end
  if not S.exec_page then t.page = n + M.SONG_PAGE_OFFSET end
  local used = {}
  if S.main.seq or t.main then used[S.main.seq or t.main] = true end
  for _, b in pairs(S.bumps) do if b.seq then used[b.seq] = true end end
  local open = {}
  for p in pairs(pitches) do
    local b = S.bumps[p]
    if not (b and (b.seq or b.enabled == false)) then open[#open + 1] = p end
  end
  table.sort(open)
  local no = base + 2
  for _, p in ipairs(open) do
    while used[no] do no = no + 1 end
    if no >= base + M.SONG_BLOCK then break end
    t.bumps[#t.bumps + 1] = { pitch = p, seq = no }
    used[no] = true
  end
  return t
end

-- Nächste freie Bump-Sequenz: die kleinste Nummer über der Main-Sequenz im selben Hunderterblock (Main 1501 → 1502 bis
-- 1599), die kein Bump des Songs nutzt und die in MA nicht belegt ist. Ohne Main-Sequenz zählt die Song-Nummer, sonst
-- geht es nach dem höchsten Bump weiter. taken(no) → true, wenn es die Sequenz in MA schon gibt. nil = kein Vorschlag.
function M.next_seq(S, taken)
  local used, top = {}, nil
  for _, b in pairs(S.bumps) do
    if b.seq then used[b.seq], top = true, math.max(top or 0, b.seq) end
  end
  local base = S.main.seq or (S.song_no and S.song_no * M.SONG_BLOCK + 1) or top
  if not base then return nil end
  for no = base + 1, math.min(protocol.MAX_POOL, (base // M.SONG_BLOCK + 1) * M.SONG_BLOCK - 1) do
    if not used[no] and not taken(no) then return no end
  end
  return nil
end

-- Fehlt dem Song ein Ziel, das die Song-Nummer füllen kann? Die Page zählt nicht: 0 = aus ist eine Wahl.
function M.targets_missing(t) return (t.tc or t.main or t.bumps[1]) ~= nil end

---------------------------------------------------------------------------
-- Hilfen
---------------------------------------------------------------------------

local NOTE_NAMES = { "C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B" }
function M.pitch_name(p) return NOTE_NAMES[p % 12 + 1] .. (p // 12 - 1) end

-- Kanonischer Text eines Dokuments: Schlüssel sortiert, Listen in ihrer Reihenfolge. Gleicher Inhalt ergibt
-- gleichen Text (json.encode folgt pairs, dessen Reihenfolge Lua nicht festlegt).
function M.signature(v)
  local out = {}
  local function put(x)
    local t = type(x)
    if t == "table" then
      local n, keys = #x, {}
      for k in pairs(x) do
        if not (math.type(k) == "integer" and k >= 1 and k <= n) then keys[#keys + 1] = k end
      end
      table.sort(keys, function(a, b) return tostring(a) < tostring(b) end)
      out[#out + 1] = "{"
      for i = 1, n do put(x[i]); out[#out + 1] = "," end
      for _, k in ipairs(keys) do out[#out + 1] = string.format("%q:", tostring(k)); put(x[k]); out[#out + 1] = "," end
      out[#out + 1] = "}"
    elseif t == "number" then
      out[#out + 1] = string.format("%.17g", x)
    elseif t == "string" then
      out[#out + 1] = string.format("%q", x)
    else
      out[#out + 1] = tostring(x)
    end
  end
  put(v)
  return table.concat(out)
end

return M
