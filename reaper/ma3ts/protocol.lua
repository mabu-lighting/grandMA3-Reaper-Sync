-- ma3ts/protocol.lua
-- Das Protokoll zwischen dem Reaper-Script und dem grandMA3-Plugin "ReaperSync" (reines Lua 5.3+).
-- Eine Quelle für beide Seiten: Das Plugin enthält diese Datei unverändert (tools/embed_shared.lua),
-- tests/protocol_test.lua prüft die Kopie.
--
-- Nachrichten sind JSON-Tabellen mit Feld t:
--   Reaper → MA: hello {v} | list {what, from} | sync {id, doc} | times {id, seq, tc, pid}
--   MA → Reaper: hello {v, show, ma, plugin} | list {what, from, items, next} | missing {id, parts}
--                | result {id, ok, msg, warnings, lists_changed, times, unfollowed, conflict, conflicts}
--                | times {id, seq, cues, tc, off, bumps} | transport {cmd} | auth {reason}
--   Listen: LISTS, Einträge list_item. Sync-Dokument (doc): Abschnitt "Sync-Dokument" unten. Cue-Zeiten (times,
--   cues): TIMES, dort auch unfollowed und conflicts. Bump-Actions (tc, off, bumps): Abschnitt "Bump-Actions".
--   Fehlende Teile (part) fordert MA mit missing an.
-- Eine Nachricht über MAX_DGRAM Bytes geht in Teilen {t="part", id, i, n, d}; der Empfänger setzt sie mit
-- assembler() wieder zusammen.
--
-- Mit Schlüssel ist jedes Paket "RS1 <HMAC-SHA256 als Hex> <JSON>", im JSON zusätzlich
-- s = Sitzung des Absenders, c = Zähler des Absenders, p = Sitzung des Empfängers:
--   * Ohne den Schlüssel lässt sich kein gültiges Paket bauen.
--   * Jeder Zähler gilt nur einmal (Fenster von WINDOW Paketen, auch bei vertauschter Reihenfolge).
--   * p bindet ein Paket an die aktuelle Sitzung des Empfängers: Nach einem Neustart sind alte Pakete wertlos.
-- Ohne Schlüssel (key = "") ist jedes Paket reines JSON.

local M = {}

M.VERSION = 7

-- LuaSocket liest ohne Größenangabe nur 8192 Bytes, macOS sendet höchstens 9216 Bytes je Paket (gemessen).
-- Darum lesen beide Seiten mit RECV_SIZE und senden höchstens MAX_DGRAM.
M.MAX_DGRAM, M.RECV_SIZE = 8000, 65535

-- Verbindung: Reaper sendet alle HEARTBEAT Sekunden ein hello; ohne Antwort seit PEER_TIMEOUT Sekunden gilt die
-- Gegenstelle als getrennt. Ein Sync ohne Ergebnis geht nach SYNC_RETRY Sekunden erneut, höchstens SYNC_TRIES mal.
M.DEFAULT_PORT = 9300
M.HEARTBEAT, M.PEER_TIMEOUT = 2.0, 6.0
M.SYNC_RETRY, M.SYNC_TRIES = 2.5, 4

-- Listen aus der Show zur Auswahl in Reaper: name = what in den Nachrichten, pool = Pool in MA (DataPool).
-- Ein Eintrag ist {Nummer, Name} oder {Nummer, Name, Projekt-ID, Projekt}.
M.LISTS = { { name = "tc", pool = "Timecodes" }, { name = "seq", pool = "Sequences" } }
M.LIST = {}
for _, l in ipairs(M.LISTS) do M.LIST[l.name] = l end
function M.list_item(no, name, owner)
  if owner then return { no, name, owner.id, owner.project } end
  return { no, name }
end
-- → Nummer, Name, Besitzer {id=, project=} oder nil
function M.read_list_item(it) return it[1], it[2], it[3] and { id = it[3], project = it[4] } or nil end

-- Namen für das Sync-Dokument: Steuerzeichen und Leerraum zusammengefasst, " wird ' (Namen landen in MA-Befehlen
-- zwischen "...").
function M.clean(s)
  s = tostring(s or ""):gsub("%c", " "):gsub('"', "'"):gsub("%s+", " "):gsub("^%s+", ""):gsub("%s+$", "")
  return s
end

-- Name, wie MA ihn speichert: MA entfernt beim Benennen still . ; * , \ | { } & $ ? ~ (in onPC 2.5.1.1 gemessen: aus
-- "Hit 1.5" wird "Hit 15"). Das Plugin bereinigt Namen vorher genauso, sonst weicht der Name nach jedem Sync ab.
-- Höchstens MA_NAME_MAX Bytes, gekürzt an einer Zeichengrenze (UTF-8: ein Folgebyte 10xxxxxx gehört zum Zeichen davor).
M.MA_NAME_MAX = 120
function M.ma_name(s)
  s = M.clean((tostring(s or ""):gsub("[%.;%*,\\|{}&%$%?~]", "")))
  if #s <= M.MA_NAME_MAX then return s end
  local cut = M.MA_NAME_MAX
  while cut > 0 and (s:byte(cut + 1) & 0xC0) == 0x80 do cut = cut - 1 end
  return (s:sub(1, cut):gsub("%s+$", ""))
end

-- Trigger, die grandMA3 im Timecode als Token kennt.
-- release: Token mit Status (Press = On, Release = Off); MA führt ihn aus, solange er gedrückt ist.
-- cue: braucht eine Ziel-Cue-Nummer. ma: Name des Tokens in MA, wenn er anders heißt.
-- Gemessen in onPC 2.5.1.1: Get("Token", Enums.Roles.Display) liefert den Namen; Status gibt es nur bei Flash,
-- Black, Temp und Swap. "Swop" kennt MA weder als Token noch als Tastenfunktion.
M.TRIGGERS = {
  { name = "Top" }, { name = "Go+" }, { name = "Go-" }, { name = "Goto", cue = true },
  { name = "Temp", release = true }, { name = "Flash", release = true }, { name = "Swop", release = true, ma = "Swap" },
  { name = "Black", release = true }, { name = "On" }, { name = "Off" }, { name = "Toggle" }, { name = "Pause" },
  { name = "Kill" },
}
M.TRIGGER, M.TRIGGER_OF_MA = {}, {}
for _, t in ipairs(M.TRIGGERS) do M.TRIGGER[t.name], M.TRIGGER_OF_MA[t.ma or t.name] = t, t end
function M.ma_token(name) local t = M.TRIGGER[name]; return t and t.ma or name end
-- Name in Reaper zu einem Token aus MA; ein Token, den Reaper nicht kennt, behält seinen Namen aus MA
function M.token_of_ma(ma) local t = M.TRIGGER_OF_MA[ma]; return t and t.name or ma end
M.MAIN_TRIGGERS = { "Go+", "Goto" } -- [1] ist der Standard
M.MAIN_TRIGGER = {}
for _, t in ipairs(M.MAIN_TRIGGERS) do M.MAIN_TRIGGER[t] = true end

-- TC-Slot des Timecodes in MA
M.SLOTS = { "internal", "selected" }
for i = 1, 16 do M.SLOTS[#M.SLOTS + 1] = tostring(i) end
M.SLOT = {}
for _, s in ipairs(M.SLOTS) do M.SLOT[s] = true end

-- Bumps des Dokuments mit eigener Sequenz, dazu die Bumps auf der Main-Sequenz (bekommen weder Track noch Executor;
-- das Plugin meldet sie)
function M.bumps_of(doc)
  local main_seq, ok, on_main = doc.main and doc.main.seq, {}, {}
  for _, b in ipairs(doc.bumps or {}) do
    if b.seq == main_seq then on_main[#on_main + 1] = b else ok[#ok + 1] = b end
  end
  return ok, on_main
end

-- Executors auf einer Page: Main auf 2xx, MAIN_HEIGHT hoch (belegt 3xx mit), Bumps ab 1xx in der Reihenfolge des
-- Dokuments. Ein Wing hat 15 Spalten (Wing 1: 101/201, Wing 2: 116/216 ...), eine Reihe 90 (MA: 101-190).
-- Executor-Nummer = Reihe * 100 + Spalte; Height wächst nach oben (+100), Width nach rechts (+1).
M.MAX_PAGE, M.WINGS, M.WING_COLUMNS, M.ROW_COLUMNS, M.MAIN_HEIGHT = 9999, 6, 15, 90, 2

--[[
 Plan für exec = {page=, wing=}: { page=, main = 2xx | nil (ohne Main-Sequenz), main_top = 3xx,
   bumps = { {bump = Bump aus doc.bumps, no = 1xx | false (kein Platz mehr in der Reihe)}, ... },
   managed(no) = true für die Felder, die das Projekt verwaltet (Main-Feld und Reihe 1xx ab dem Wing) }
]]
function M.exec_plan(doc, exec)
  local col = (exec.wing - 1) * M.WING_COLUMNS + 1
  local plan = { page = exec.page, main_top = 300 + col, bumps = {} }
  if doc.main then plan.main = 200 + col end
  for i, b in ipairs((M.bumps_of(doc))) do
    local c = col + i - 1
    plan.bumps[i] = { bump = b, no = c <= M.ROW_COLUMNS and (100 + c) or false }
  end
  function plan.managed(no) return (no // 100 == 1 and no % 100 >= col) or no == 200 + col end
  return plan
end

--[[
 Cue-Zeiten der Main-Cues. Marker im Dokument tragen fade/delay in Sekunden (nil: Reaper verwaltet die Zeit nicht).
 MA meldet die Cues je Marker-ID (Nachricht "times" und Ergebnis eines Syncs):
   { n = "4" (Cue), fn = "4.1" (Follow-Cue) | nil, f = {i=, o=}, d = {i=, o=}, b = {f=, d=} | nil,
     g = GUID des Cues | nil, fg = GUID des Follow-Cues | nil }
 i/o = In/Out: Sekunden, "CueTiming" (Out folgt In) oder der Name eines Timing-Masters.
 b = die Zeiten, die das Plugin zuletzt geschrieben hat (Cue-Notiz). Daraus erkennen beide Seiten gleich, wer eine
 Zeit geändert hat (time_state).
 g/fg: GUID (guid_ok) des Cues und Follow-Cues, nur wenn die Cue-Notiz sie bestätigt. Reaper merkt sie sich und sendet
 sie mit dem Marker zurück (Dokument: markers[i].g/fg). Das Plugin findet den Cue dann über die GUID, auch wenn in MA
 ein anderer Cue auf ihn kopiert wurde (die Notiz ist dann überschrieben, die GUID bleibt).
 Weitere Felder im Ergebnis eines Syncs (result):
   unfollowed = { [Marker-ID] = "4.1" (Cue-Nummer) } | nil: Follow-Cues, deren Marker kein "++" mehr hat.
     Sie bleiben in MA stehen; Reaper fragt nach (drop_follow im Dokument löscht sie).
   conflicts = { { kind = "Timecode" | "Sequenz", no = Nummer, name = Name in MA, owner = Projektname | nil }, ... }
     nur mit conflict = true: Ziele eines anderen Projekts (owner) oder ohne Projekt, aber mit Inhalt (owner = nil).
     Nichts wurde geändert; takeover im Dokument übernimmt die Ziele.
]]
M.TIMES = { { key = "fade", short = "f", label = "Fade" }, { key = "delay", short = "d", label = "Delay" } }
M.TIME_EPS = 0.005
M.OUT_FOLLOWS_IN = "CueTiming"

-- Steht in MA genau x Sekunden? (In = x, Out folgt In oder ist ebenfalls x)
function M.time_is(v, x)
  if type(v) ~= "table" or type(x) ~= "number" or type(v.i) ~= "number" or math.abs(v.i - x) > M.TIME_EPS then return false end
  return v.o == M.OUT_FOLLOWS_IN or (type(v.o) == "number" and math.abs(v.o - x) <= M.TIME_EPS)
end

-- want = Zeit aus Reaper (nil: Reaper verwaltet sie nicht), ma = Wert in MA, base = zuletzt geschrieben (nil: unbekannt),
-- force = trotz Änderung in MA schreiben. "same" | "write" | "drift" (in MA geändert: nicht überschreiben)
function M.time_action(want, ma, base, force)
  if want == nil or M.time_is(ma, want) then return "same" end
  if force or base == nil or M.time_is(ma, base) then return "write" end
  return "drift"
end

-- time_action für die Zeit tk (aus TIMES) des Markers m und seines Cue-Eintrags entry
function M.time_state(m, entry, tk, force)
  return M.time_action(m[tk.key], entry[tk.short], entry.b and entry.b[tk.short], force)
end

--[[
 Bump-Actions: Was ein Event in MA auslöst, als Text, den beide Seiten gleich vergleichen (action):
   "Top", "Goto 2" (mit Ziel-Cue), "Temp" (Press), "Temp~" (Release, Status Off), "" (nichts).
 Jedes Event im Dokument hat eine Rolle: Press oder Unpress einer Note ("60p", "60u"; Reaper vergibt sie).
 MA kann am Event nichts dazu speichern (gemessen in onPC 2.5.1.1: die Note eines CmdEvents bleibt leer, der Name
 folgt dem Token). Darum ordnet match_events die Events in MA über ihre Zeit den Events aus Reaper zu.
 MA meldet je eigenem Bump-Track (Nachricht "times" und Ergebnis eines Syncs, Feld times):
   tc = Timecode-Nummer, off = Offset TC Slot des Timecodes in Sekunden,
   bumps = { ["Sequenznummer"] = { b = {[Rolle] = Action, zuletzt vom Plugin geschrieben} | nil,
                                   ev = {[Action] = {Zeit in ms im Timecode, ...}} } }
 Aus b, den Events in MA und den Events aus Reaper erkennen beide Seiten gleich, wer eine Action geändert hat
 (bump_facts, action_state).
]]
M.RELEASE_MARK = "~"

local function num_text(n) return (string.format("%.3f", n):gsub("0+$", ""):gsub("%.$", "")) end
M.num_text = num_text

-- token = Name in Reaper (oder aus MA), on = Press (true) oder Release (false), cue = Ziel-Cue oder nil
function M.action(token, on, cue)
  if token == nil or token == "" then return "" end
  return token .. (on and "" or M.RELEASE_MARK) .. (cue and (" " .. num_text(cue)) or "")
end

-- → token, on, cue (Umkehrung von action); "" → nil
function M.parse_action(a)
  if type(a) ~= "string" or a == "" then return nil end
  local head, cue = a:match("^(.-) ([%d%.]+)$")
  head = head or a
  local on = head:sub(-#M.RELEASE_MARK) ~= M.RELEASE_MARK
  return on and head or head:sub(1, -#M.RELEASE_MARK - 1), on, tonumber(cue)
end

-- Action eines Events im Dokument {t, token, 1|0, Rolle, cue?}
function M.ev_action(e) return M.action(e[2], e[3] == 1, e[5]) end

-- Verschiebung Reaper-Zeit → Zeit im Timecode: weicht Offset TC Slot in MA um mindestens SHIFT_MIN von Reaper ab,
-- verschiebt das Plugin alle Events, damit sie zur Musik passen.
M.SHIFT_MIN = 0.5
function M.tc_shift(offset, ma_offset)
  local shift = (offset or 0) - (tonumber(ma_offset) or 0)
  if math.abs(shift) < M.SHIFT_MIN then return 0 end
  return shift
end

M.MATCH_MS = 2 -- Events in MA und aus Reaper gehören zusammen, wenn sie höchstens so viele ms auseinander liegen

--[[
 want = Events eines Bumps aus dem Dokument (nach Zeit sortiert), ma = ev aus der Meldung von MA,
 shift = tc_shift, base = b aus der Meldung (nil: unbekannt).
 Ordnet jedem Event aus Reaper höchstens ein Event in MA zu: das nächste in der Zeit, bei gleicher Zeit zuerst eines
 mit derselben Action wie in Reaper, dann eines mit der zuletzt geschriebenen. → by = {[i] = Action in MA}
]]
function M.match_events(want, ma, shift, base)
  local list = {}
  for a, times in pairs(ma or {}) do
    for _, ms in ipairs(times) do list[#list + 1] = { ms = ms, a = a } end
  end
  table.sort(list, function(x, y) if x.ms ~= y.ms then return x.ms < y.ms end return x.a < y.a end)
  local by, used, from = {}, {}, 1
  base = base or {}
  for i, e in ipairs(want) do
    local at = math.floor((e[1] + (shift or 0)) * 1000 + 0.5)
    while from <= #list and (used[from] or list[from].ms < at - M.MATCH_MS) do from = from + 1 end
    local own, last, pick = M.ev_action(e), base[e[4]], nil
    for k = from, #list do
      local c = list[k]
      if c.ms > at + M.MATCH_MS then break end
      if not used[k] then
        local rank = (c.a == own and 1) or (c.a == last and 2) or 3
        if not pick or rank < pick.rank or (rank == pick.rank and math.abs(c.ms - at) < math.abs(pick.c.ms - at)) then
          pick = { k = k, c = c, rank = rank }
        end
      end
    end
    if pick then used[pick.k], by[i] = true, pick.c.a end
  end
  return by
end

--[[
 Stand je Rolle eines Bumps: facts[Rolle] = { want = Action aus Reaper, ma = Action in MA, mixed = true | nil,
   n = zugeordnete Events, k = davon mit Action ma, b = zuletzt geschrieben | nil, by = {[i] = Action in MA} }
 ma ist die häufigste Action, die von Reaper abweicht; weicht keine ab, ist ma = want. Rollen ohne zugeordnetes Event
 fehlen (Notiz in MA verschoben oder gelöscht: dann gibt es nichts zu schützen).
]]
function M.bump_facts(want, report, shift)
  local by = M.match_events(want, report and report.ev, shift, report and report.b)
  local facts = {}
  for i, e in ipairs(want) do
    local a = by[i]
    if a then
      local f = facts[e[4]]
      if not f then
        f = { want = M.ev_action(e), n = 0, count = {}, b = report.b and report.b[e[4]] or nil, by = {} }
        facts[e[4]] = f
      end
      f.n, f.count[a], f.by[i] = f.n + 1, (f.count[a] or 0) + 1, a
    end
  end
  for _, f in pairs(facts) do
    local kinds = 0
    f.ma, f.k = f.want, f.count[f.want] or 0
    local best = 0
    for a, c in pairs(f.count) do
      kinds = kinds + 1
      if a ~= f.want and (c > best or (c == best and a < f.ma)) then f.ma, f.k, best = a, c, c end
    end
    f.mixed = kinds > 1 or nil
    f.count = nil
  end
  return facts
end

-- "same" | "write" | "drift" (in MA geändert: nicht überschreiben) für einen Eintrag aus bump_facts.
-- Ohne zuletzt geschriebene Action (Track von vor 4.10.0) gilt jede Abweichung als Änderung in MA.
function M.action_state(f, force)
  if f.ma == f.want then return "same" end
  if force or (f.b ~= nil and f.ma == f.b and not f.mixed) then return "write" end
  return "drift"
end

-- Transport-Befehle aus den MA-Macros an Reaper (Macro "Reaper Play/Pause" in MA, Anzeige "MA: Play/Pause" in Reaper)
M.TRANSPORT = { { name = "playpause", label = "Play/Pause" }, { name = "forward", label = "vor" }, { name = "back", label = "zurück" } }
M.TRANSPORT_BY_NAME = {}
for _, t in ipairs(M.TRANSPORT) do M.TRANSPORT_BY_NAME[t.name] = t end

-- Größte Pool-Nummer, die das Plugin annimmt
M.MAX_POOL = 99999

-- Gemeinsamer Schlüssel: leer = ohne Schlüssel. nil oder Fehlermeldung.
M.KEY_MIN, M.KEY_MAX = 8, 64
function M.key_problem(key)
  if key == "" then return nil end
  if #key < M.KEY_MIN then return string.format("Schlüssel: mindestens %d Zeichen (leer = ohne Schlüssel)", M.KEY_MIN) end
  if #key > M.KEY_MAX then return string.format("Schlüssel: höchstens %d Zeichen", M.KEY_MAX) end
  return nil
end

-- Antwort von MA auf ein hello, das am Schlüssel scheitert: {t="auth", reason=AUTH_REASON[Grund aus unpack]}
M.AUTH_REASON = { unsigned = "key_required", bad_mac = "bad_key" }

M.PREFIX = "RS1 "
M.WINDOW = 512
-- Zählerfenster für höchstens MAX_PEERS Sitzungen der Gegenseite; eine Flut neuer Sitzungen leert sie alle (jede
-- echte Gegenstelle baut ihre Sitzung mit dem nächsten hello neu auf). Alte Zähler fallen nur alle PRUNE_EVERY
-- Pakete heraus: das Aufräumen läuft über das ganze Fenster und kostet sonst bei jedem Paket.
M.MAX_PEERS, M.PRUNE_EVERY = 32, 128

local MASK = 0xffffffff
local K = {
  0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
  0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
  0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
  0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
  0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
  0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
  0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
  0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
}

-- SHA-256 als 32 Bytes
function M.sha256(msg)
  local len = #msg
  msg = msg .. "\128" .. string.rep("\0", (55 - len) % 64) .. string.pack(">I8", len * 8)
  local h0, h1, h2, h3 = 0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a
  local h4, h5, h6, h7 = 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19
  local w = {}
  for pos = 1, #msg, 64 do
    for i = 1, 16 do w[i] = string.unpack(">I4", msg, pos + (i - 1) * 4) end
    for i = 17, 64 do
      local x, y = w[i - 15], w[i - 2]
      local s0 = (((x >> 7) | (x << 25)) ~ ((x >> 18) | (x << 14)) ~ (x >> 3)) & MASK
      local s1 = (((y >> 17) | (y << 15)) ~ ((y >> 19) | (y << 13)) ~ (y >> 10)) & MASK
      w[i] = (w[i - 16] + s0 + w[i - 7] + s1) & MASK
    end
    local a, b, c, d, e, f, g, h = h0, h1, h2, h3, h4, h5, h6, h7
    for i = 1, 64 do
      local S1 = (((e >> 6) | (e << 26)) ~ ((e >> 11) | (e << 21)) ~ ((e >> 25) | (e << 7))) & MASK
      local ch = (e & f) ~ (~e & g)
      local t1 = (h + S1 + ch + K[i] + w[i]) & MASK
      local S0 = (((a >> 2) | (a << 30)) ~ ((a >> 13) | (a << 19)) ~ ((a >> 22) | (a << 10))) & MASK
      local maj = (a & b) ~ (a & c) ~ (b & c)
      local t2 = (S0 + maj) & MASK
      h, g, f, e, d, c, b, a = g, f, e, (d + t1) & MASK, c, b, a, (t1 + t2) & MASK
    end
    h0, h1, h2, h3 = (h0 + a) & MASK, (h1 + b) & MASK, (h2 + c) & MASK, (h3 + d) & MASK
    h4, h5, h6, h7 = (h4 + e) & MASK, (h5 + f) & MASK, (h6 + g) & MASK, (h7 + h) & MASK
  end
  return string.pack(">I4I4I4I4I4I4I4I4", h0, h1, h2, h3, h4, h5, h6, h7)
end

local function hex(s) return (s:gsub(".", function(ch) return string.format("%02x", ch:byte()) end)) end
function M.sha256_hex(msg) return hex(M.sha256(msg)) end

local function xor_pad(key, byte)
  local t = {}
  for i = 1, 64 do t[i] = string.char(((key:byte(i) or 0) ~ byte) & 0xff) end
  return table.concat(t)
end

-- HMAC-SHA256 als Hex (RFC 2104)
function M.hmac_hex(key, msg)
  if #key > 64 then key = M.sha256(key) end
  return hex(M.sha256(xor_pad(key, 0x5c) .. M.sha256(xor_pad(key, 0x36) .. msg)))
end

-- Vergleich ohne frühen Abbruch
local function same(a, b)
  if #a ~= #b then return false end
  local d = 0
  for i = 1, #a do d = d | (a:byte(i) ~ b:byte(i)) end
  return d == 0
end

-- Zustand einer Seite: eigener Schlüssel, eigene Sitzung, eigener Zähler, Zählerfenster je Gegenstelle
function M.session(key, seed)
  local src = table.concat({ tostring(seed), tostring(os.time()), tostring(os.clock()), tostring({}), tostring(math.random()) }, "|")
  return { key = key or "", sid = M.sha256_hex(src):sub(1, 16), ctr = 0, peers = {}, npeers = 0, nsplit = 0 }
end

-- Nachricht (Tabelle) → Paket. peer = Sitzung des Empfängers. dry = nur messen (Zähler bleibt).
function M.pack(st, json, msg, peer, dry)
  if st.key == "" then return json.encode(msg) end
  local c = st.ctr + 1
  if not dry then st.ctr = c end
  msg.s, msg.c, msg.p = st.sid, c, peer or ""
  local body = json.encode(msg)
  msg.s, msg.c, msg.p = nil, nil, nil
  return M.PREFIX .. M.hmac_hex(st.key, body) .. " " .. body
end

-- Paket → Nachricht oder nil, Grund, Hinweis
--   Gründe: "json" (unlesbar), "unsigned" (ohne Schlüssel gesendet), "bad_mac" (falscher Schlüssel oder verändert),
--           "stale" (für eine frühere Sitzung dieses Empfängers; hello ausgenommen, es baut die Sitzung auf),
--           "replay" (Zähler schon benutzt oder zu alt), "auth" (Hinweis der Gegenstelle zum Schlüssel)
--   Hinweis: die unsignierte Nachricht (nur zur Anzeige, nie zum Ausführen)
function M.unpack(st, json, data)
  local signed = data:sub(1, #M.PREFIX) == M.PREFIX
  local mac, body
  if signed then
    mac = data:sub(#M.PREFIX + 1, #M.PREFIX + 64)
    body = data:sub(#M.PREFIX + 66)
  end
  if st.key == "" then
    -- ohne eigenen Schlüssel: alles annehmen wie bisher (Signatur lässt sich nicht prüfen)
    local ok, m = pcall(json.decode, signed and body or data)
    if ok and type(m) == "table" then return m end
    return nil, "json"
  end
  if not signed then
    local ok, m = pcall(json.decode, data)
    m = (ok and type(m) == "table") and m or nil
    if m and m.t == "auth" then return nil, "auth", m end
    return nil, "unsigned", m
  end
  if not same(mac, M.hmac_hex(st.key, body)) then
    local ok, m = pcall(json.decode, body)
    return nil, "bad_mac", (ok and type(m) == "table") and m or nil
  end
  local ok, m = pcall(json.decode, body)
  if not ok or type(m) ~= "table" then return nil, "json" end
  local s, c = m.s, tonumber(m.c)
  if type(s) ~= "string" or not c or c ~= math.floor(c) or c < 1 then return nil, "json" end
  if m.t ~= "hello" and m.p ~= st.sid then return nil, "stale" end
  local pr = st.peers[s]
  if not pr then
    if st.npeers >= M.MAX_PEERS then st.peers, st.npeers = {}, 0 end
    pr = { max = 0, seen = {} }
    st.peers[s], st.npeers = pr, st.npeers + 1
  end
  if c <= pr.max - M.WINDOW or pr.seen[c] then return nil, "replay" end
  pr.seen[c] = true
  if c > pr.max then
    pr.max = c
    if c % M.PRUNE_EVERY == 0 then for k in pairs(pr.seen) do if k <= c - M.WINDOW then pr.seen[k] = nil end end end
  end
  return m
end


-- Nachricht → Liste zu sendender Nachrichten: die Nachricht selbst oder ihre Teile.
-- Gemessen wird das fertige Paket (JSON verdoppelt Anführungszeichen und Backslashes, dazu die Signatur).
-- Die Teile tragen msg.id (die Gegenstelle fordert fehlende Teile unter dieser id nach), sonst eine neue id.
function M.split(st, json, msg, peer)
  if #M.pack(st, json, msg, peer, true) <= M.MAX_DGRAM then return { msg } end
  st.nsplit = st.nsplit + 1
  local text, id = json.encode(msg), msg.id and tostring(msg.id) or (st.sid .. "." .. st.nsplit)
  local size = M.MAX_DGRAM - 1000
  while true do
    local parts, fits = {}, true
    for i = 1, #text, size do parts[#parts + 1] = { t = "part", id = id, i = #parts + 1, d = text:sub(i, i + size - 1) } end
    for _, p in ipairs(parts) do
      p.n = #parts
      if #M.pack(st, json, p, peer, true) > M.MAX_DGRAM then fits = false end
    end
    if fits or size <= 256 then return parts end
    size = math.floor(size * 0.75)
  end
end

-- Setzt Teile wieder zusammen. Grenzen gegen kaputte oder fremde Pakete.
local Assembler = {}
Assembler.__index = Assembler
M.MAX_PARTS, M.MAX_OPEN, M.PART_TIMEOUT = 500, 8, 20

function M.assembler() return setmetatable({ open = {} }, Assembler) end

local function expire(self, now)
  for id, a in pairs(self.open) do if now - a.first > M.PART_TIMEOUT then self.open[id] = nil end end
end

-- Gibt die ganze Nachricht zurück, sobald alle Teile da sind. from = beliebige Absenderangabe (für missing).
function Assembler:add(json, part, now, from)
  local id, n, i = tostring(part.id), part.n, part.i
  if type(n) ~= "number" or n ~= math.floor(n) or n < 1 or n > M.MAX_PARTS
      or type(i) ~= "number" or i ~= math.floor(i) or i < 1 or i > n or type(part.d) ~= "string" then
    return nil
  end
  expire(self, now)
  local a = self.open[id]
  if not a then
    local count = 0
    for _ in pairs(self.open) do count = count + 1 end
    if count >= M.MAX_OPEN then return nil end
    a = { n = n, parts = {}, got = 0, first = now }
    self.open[id] = a
  end
  if a.n ~= n then return nil end
  if not a.parts[i] then a.parts[i], a.got = part.d, a.got + 1 end
  a.last, a.from = now, from
  if a.got < n then return nil end
  self.open[id] = nil
  local ok, msg = pcall(json.decode, table.concat(a.parts, "", 1, n))
  if ok and type(msg) == "table" then return msg end
  return nil
end

-- Unvollständige Nachrichten, bei denen seit after Sekunden kein Teil kam: fn(id, fehlende Teile, from)
function Assembler:stale(now, after, fn)
  expire(self, now)
  for id, a in pairs(self.open) do
    if now - a.last > after then
      local miss = {}
      for i = 1, a.n do if not a.parts[i] then miss[#miss + 1] = i end end
      a.last = now
      fn(id, miss, a.from)
    end
  end
end

---------------------------------------------------------------------------
-- Sync-Dokument. Reaper baut es (ma3ts/core.lua make_doc) und prüft es vor dem Senden, das Plugin vor jeder Änderung
-- (check_doc: nil oder Fehlermeldung).
--
-- doc = {
--   v = VERSION, project = { id=, name= }, tag = "Opening" | nil,
--   tc = { no=, name=, offset=sek, duration=sek, slot=SLOTS | nil, slot_offset=sek | nil },
--   main = { seq=, name=, trigger=MAIN_TRIGGERS,
--            markers={ {id=, name=, t=, follow=true|nil, fade=sek|nil, delay=sek|nil, g=GUID|nil, fg=GUID|nil}, ... } }
--          | nil,
--   bumps = { {seq=, name="Clap - Opening"|nil, note="Clap"|nil, key="Temp", ev={ {t, "Top", 1|0, "60p", cue?}, ... }}, ... },
--   takeover = true | nil,      -- Ziele trotz anderem Besitzer übernehmen
--   force_names = true | nil,   -- alle Namen neu setzen, auch von Hand vergebene
--   drop_follow = { Marker-ID, ... } | nil,  -- Follow-Cues dieser Marker (ohne "++") löschen
--   force_times = { Marker-ID, ... } | nil,  -- Fade/Delay auch über eine Änderung in MA schreiben
--   force_bumps = { Rolle, ... } | nil,      -- Bump-Actions dieser Rollen auch über eine Änderung in MA schreiben
--   exec = { page=, wing=1..WINGS } | nil,   -- Executors zuweisen (exec_plan); bumps[i].key = Taste
-- }
-- Marker-Zeiten fade/delay: TIMES (nil = in MA unverändert).
-- Event: {Zeit, Trigger aus TRIGGERS, 1 = Press | 0 = Release, Rolle, Ziel-Cue (nur bei cue-Triggern, sonst nil)}.
-- Rolle: Abschnitt "Bump-Actions" (höchstens ROLE_MAX Zeichen).
-- bumps[i].note: Notenname allein, nur für Shows von vor 3.0 (Migration, siehe Plugin).
-- Timecode und Sequenzen heißen nach dem Projekt ("Opening", "Main - Opening", "Clap - Opening").
---------------------------------------------------------------------------

-- GUID eines Cues wie in der Cue-Notiz: 32 Hex-Zeichen (MA zeigt "5E 8C 20 A0 …")
function M.guid_ok(v) return type(v) == "string" and #v == 32 and v:match("^%x+$") ~= nil end

function M.pool_no(v) return type(v) == "number" and v == math.floor(v) and v >= 1 and v <= M.MAX_POOL end
local pool_no = M.pool_no
local function time_ok(t) return type(t) == "number" and t == t and t >= 0 and t <= 1e6 end
local function list_ok(v, max) return v == nil or (type(v) == "table" and #v <= max) end
local function int_in(v, lo, hi) return type(v) == "number" and v == math.floor(v) and v >= lo and v <= hi end
M.ROLE_MAX = 8
local function role_ok(r) return type(r) == "string" and r ~= "" and #r <= M.ROLE_MAX end
local function ids_ok(list, ok)
  for _, id in ipairs(list or {}) do if not ok(id) then return false end end
  return true
end

function M.check_doc(doc)
  if type(doc) ~= "table" then return "Kein Sync-Dokument" end
  if doc.v ~= M.VERSION then return string.format("Protokoll %s passt nicht (erwartet %d)", tostring(doc.v), M.VERSION) end
  local p = doc.project
  if type(p) ~= "table" or type(p.id) ~= "string" or p.id == "" then return "Sync ohne Projekt-ID abgelehnt" end
  local tcd = doc.tc
  if type(tcd) ~= "table" or not tcd.no then return "Kein Ziel-Timecode gewählt" end
  if not pool_no(tcd.no) then return "Ungültige Timecode-Nummer " .. tostring(tcd.no) end
  for _, k in ipairs({ "offset", "duration", "slot_offset" }) do
    if tcd[k] ~= nil and not time_ok(tcd[k]) then return "Ungültige Zeitangabe " .. k end
  end
  if tcd.slot ~= nil and not M.SLOT[tostring(tcd.slot)] then return "Ungültiger TC-Slot " .. tostring(tcd.slot) end
  local mn = doc.main
  if mn ~= nil then
    if type(mn) ~= "table" or not pool_no(mn.seq) then return "Ungültige Main-Sequenz" end
    if not M.MAIN_TRIGGER[mn.trigger] then return "Ungültiger Main-Trigger " .. tostring(mn.trigger) end
    if not list_ok(mn.markers, 5000) then return "Zu viele Marker" end
    for _, m in ipairs(mn.markers or {}) do
      if type(m.id) ~= "string" or m.id == "" then return "Marker ohne ID" end
      if not time_ok(m.t) then return "Ungültige Marker-Zeit" end
      if (m.g ~= nil and not M.guid_ok(m.g)) or (m.fg ~= nil and not M.guid_ok(m.fg)) then return "Ungültige Cue-GUID" end
      for _, tk in ipairs(M.TIMES) do
        if m[tk.key] ~= nil and not time_ok(m[tk.key]) then return "Ungültige " .. tk.label .. "-Zeit" end
      end
    end
  end
  if not list_ok(doc.drop_follow, 5000) then return "Zu viele Follow-Cues zum Löschen" end
  for _, id in ipairs(doc.drop_follow or {}) do
    if type(id) ~= "string" or id == "" then return "Follow-Cue zum Löschen ohne Marker-ID" end
  end
  if not list_ok(doc.force_times, 5000) then return "Zu viele Cues zum Überschreiben" end
  for _, id in ipairs(doc.force_times or {}) do
    if type(id) ~= "string" or id == "" then return "Cue zum Überschreiben ohne Marker-ID" end
  end
  if not list_ok(doc.force_bumps, 5000) or not ids_ok(doc.force_bumps, role_ok) then return "Ungültige Bump-Rollen zum Überschreiben" end
  local ex = doc.exec
  if ex ~= nil then
    if type(ex) ~= "table" or not int_in(ex.page, 1, M.MAX_PAGE) then return "Ungültige Page " .. tostring(type(ex) == "table" and ex.page) end
    if not int_in(ex.wing, 1, M.WINGS) then return "Ungültiger Wing " .. tostring(ex.wing) end
  end
  if not list_ok(doc.bumps, 1000) then return "Zu viele Bumps" end
  for _, b in ipairs(doc.bumps or {}) do
    if not pool_no(b.seq) then return "Ungültige Bump-Sequenz " .. tostring(b.seq) end
    if b.key ~= nil and not M.TRIGGER[b.key] then return "Unbekannter Trigger " .. tostring(b.key) end
    if not list_ok(b.ev, 20000) then return "Zu viele Events" end
    for _, e in ipairs(b.ev or {}) do
      if type(e) ~= "table" or not time_ok(e[1]) then return "Ungültige Event-Zeit" end
      if not M.TRIGGER[e[2]] then return "Unbekannter Trigger " .. tostring(e[2]) end
      if e[3] ~= 0 and e[3] ~= 1 then return "Event ohne Press/Release" end
      if not role_ok(e[4]) then return "Event ohne Rolle" end
      if e[5] ~= nil and (type(e[5]) ~= "number" or e[5] <= 0 or e[5] > M.MAX_POOL) then return "Ungültige Cue-Nummer" end
    end
  end
  return nil
end

return M
