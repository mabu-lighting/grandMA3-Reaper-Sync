-- ReaperSync – grandMA3 Plugin, Gegenstück zum Reaper-Script "MA3 Timecode Sync".
-- Ein kleiner UDP-Server; Nachrichten und Schlüssel: Abschnitt "ma3ts/protocol.lua" unten.
--
--   Plugin "ReaperSync"          → Netzwerk-Dialog (Interface, Port, Schlüssel, Start/Stop)
--   Plugin "ReaperSync" "START"  → Server ohne Dialog starten (z. B. im Startup-Macro)
--   Plugin "ReaperSync" "STOP"   → Server beenden
--   Plugin "ReaperSync" "MACROS" → Macros für die Reaper-Fernsteuerung anlegen
--   Plugin "ReaperSync" "REAPER PLAYPAUSE" | "REAPER FORWARD" | "REAPER BACK" → Reaper-Transport
--
-- Ein Sync aus Reaper schreibt in einen Timecode:
--   * Main-Sequenz: ein Cue pro Reaper-Marker (über die Marker-ID dauerhaft verknüpft, Inhalt bleibt erhalten),
--     im Timecode ein Go+/Goto-Event mit fester Cue-Destination pro Marker. Fade und Delay aus Reaper; eine in MA
--     geänderte Zeit bleibt stehen, Reaper zeigt die Abweichung (Abfrage "times").
--   * Bumps: pro Sequenz ein Track mit den Events der Noten: Press am Anfang, Unpress (Release oder ein anderer
--     Trigger) am Ende. Eine in MA geänderte Action bleibt stehen, Reaper zeigt die Abweichung (Abfrage "times").
-- Vorhandene Tracks (egal in welcher TrackGroup) werden befüllt, alles andere im Timecode bleibt unverändert.

local pluginName, componentName, signalTable, myHandle = select(1, ...)

local VERSION = "4.10.3"

local socket_ok, socket = pcall(require, "socket")
local json_ok, json = pcall(require, "json")

-- BEGIN ma3ts/protocol.lua (tools/embed_shared.lua schreibt diesen Abschnitt; nur reaper/ma3ts/protocol.lua ändern)
local PROTOCOL = (function()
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
end)()
-- END ma3ts/protocol.lua

-- Einstellungen des Servers; in der Show gespeichert (Show-Variablen ReaperSync_*, siehe SETTINGS)
local CFG = {
  PORT = PROTOCOL.DEFAULT_PORT,
  BIND_IP = "0.0.0.0",
  ALLOW_IP = "", -- leer = alle
  KEY = "",      -- leer = ohne Schlüssel
}

local GROUP_NAME = "Reaper"     -- TrackGroup für neue Tracks
local CUE_PREFIX = "RS:"        -- Cue-Notiz, siehe cue_link
-- Token-Eimer gegen Sync-Fluten: SYNC_BURST am Stück, danach SYNC_PER_S je Sekunde. Reaper wiederholt einen
-- unbeantworteten Sync nach PROTOCOL.SYNC_RETRY s; DONE_KEEP Ergebnisse bleiben für solche Wiederholungen.
local SYNC_BURST, SYNC_PER_S, DONE_KEEP = 5, 1, 20
-- Fehlen Teile einer Nachricht seit so vielen Sekunden, fordert das Plugin sie nach
local PART_ASK_AFTER = 0.6
-- Höchstens so viele Pakete je Durchlauf der Server-Schleife (alle 0,02 s): MA soll dazwischen weiterlaufen
local STEP_PACKETS = 100

local function log(fmt, ...) Printf("[ReaperSync] " .. fmt, ...) end
local function err(fmt, ...) ErrPrintf("[ReaperSync] " .. fmt, ...) end

---------------------------------------------------------------------------
-- Namen, Zeit und XML
---------------------------------------------------------------------------

local function esc(s)
  return (tostring(s):gsub("&", "&amp;"):gsub("<", "&lt;"):gsub(">", "&gt;"):gsub('"', "&quot;"))
end

-- Sekunden und Cue-Nummern auf Tausendstel, wie MA sie speichert
local function milli(x) return math.floor(x * 1000 + 0.5) end

-- 3723.5 → "1h02m03.500", 83.25 → "1m23.250", 4.1 → "4.100"
local function ma_time(t)
  local ms = milli(t)
  local h = ms // 3600000
  local m = (ms // 60000) % 60
  local s = (ms % 60000) / 1000
  if h > 0 then return string.format("%dh%02dm%06.3f", h, m, s) end
  if m > 0 then return string.format("%dm%06.3f", m, s) end
  return string.format("%.3f", s)
end

-- "3h00m00:00", "58m00.00", "1m07.917", "-59m29:07", "12.5" → Sekunden.
-- ":ff" sind Frames: MA meldet OffsetTCSlot so, die Bildrate der Show liest das Plugin aber nicht. Gerechnet wird mit
-- 25 fps. Der Fehler bleibt unter 0,2 s (30 fps, Frame 29) und damit unter PROTOCOL.SHIFT_MIN (time_shift).
local function parse_ma_time(s)
  s = tostring(s or ""):gsub("%s", "")
  local sign = 1
  if s:sub(1, 1) == "-" then sign, s = -1, s:sub(2) end
  local h = tonumber(s:match("(%d+)h")) or 0
  local m = tonumber(s:match("(%d+)m")) or 0
  local rest = s:match("m([%d:%.]*)$") or (not s:find("[hm]") and s) or s:match("h([%d:%.]*)$") or ""
  local sec, frames = rest:match("^(%d+):(%d+)$")
  local secs = sec and (tonumber(sec) + tonumber(frames) / 25) or tonumber(rest) or 0
  return sign * (h * 3600 + m * 60 + secs)
end

-- MA-Version ("2.5.1.1") oder nil
local function ma_version()
  local ok, v = pcall(Version)
  if ok and type(v) == "string" and v:match("^%d+%.%d+") then return v end
  return nil
end

local RT_ATTRS = 'Type="Key" Source="Original" UserProfile="0" User="0" Status="%s" IsRealtime="0" IsXFade="0" '
  .. 'IgnoreFollow="0" IgnoreCommand="0" Assert="0" IgnoreNetwork="0" FromTriggerNode="0" IgnoreExecTime="0" '
  .. 'IssuedByTimecode="0" FromLocalHardwareFader="1" IgnoreExecXFade="0" IsExecXFade="0" ExecToken="%s"'

local function xml_doc(body)
  -- Der Import verlangt eine DataVersion: die der laufenden MA. Der feste Wert ist nur ein Rückfall, falls Version()
  -- nichts Lesbares liefert (nie beobachtet); MA importiert Dateien älterer Versionen.
  local x = { '<?xml version="1.0" encoding="UTF-8"?>', string.format('<GMA3 DataVersion="%s">', ma_version() or "2.3.1.1") }
  body(function(s) x[#x + 1] = s end)
  x[#x + 1] = '</GMA3>'
  return table.concat(x, "\n") .. "\n"
end

-- Neuer Track ohne Events: MA sperrt den importierten TimeRange und verwirft einen mitgelieferten
-- CmdSubTrack (Fehlermeldung im System Monitor); first_cmd_subtrack legt ihn danach selbst an.
local function track_xml(name, target)
  return xml_doc(function(add)
    add(string.format('  <Track Name="%s" Target="%s" Play="" Rec="">', esc(name), esc(target)))
    add('    <TimeRange Duration="To End" Play="" Rec=""/>')
    add('  </Track>')
  end)
end

-- events: { {t=, trigger=, on=} }; trigger = Name in Reaper oder ein Token aus MA (PROTOCOL.ma_token)
local function subtrack_xml(events)
  return xml_doc(function(add)
    add('  <CmdSubTrack>')
    for _, e in ipairs(events) do
      local token = esc(PROTOCOL.ma_token(e.trigger))
      add(string.format('    <CmdEvent Name="%s" Time="%s">', token, ma_time(e.t)))
      add('      <RealtimeCmd ' .. string.format(RT_ATTRS, e.on and "On" or "Off", token) .. '/>')
      add('    </CmdEvent>')
    end
    add('  </CmdSubTrack>')
  end)
end

local function macro_xml(name, command)
  return xml_doc(function(add)
    add(string.format('  <Macro Name="%s">', esc(name)))
    add(string.format('    <MacroLine Command="%s"/>', esc(command)))
    add('  </Macro>')
  end)
end

-- XML über eine Datei im MA-Temp-Ordner in obj importieren. true oder false, Grund.
local IMPORT_FILE = "reapersync_import.xml"
local function import_xml(obj, text)
  local dir = GetPath("temp", true)
  local path = dir .. GetPathSeparator() .. IMPORT_FILE
  local fh, e = io.open(path, "w")
  if not fh then return false, tostring(e) end
  fh:write(text)
  fh:close()
  local ok, r = pcall(function() return obj:Import(dir, IMPORT_FILE) end)
  os.remove(path)
  if not ok then return false, tostring(r) end
  if r == false then return false, "Import abgelehnt" end
  return true
end

-- Kurz an MA abgeben. Im Server läuft das Plugin in einem Coroutine; apply lässt sich auch direkt aufrufen
-- (Lua-Befehl in MA, Tests), dann ohne Pause.
local function settle(t) if coroutine.isyieldable() then coroutine.yield(t) end end

-- Versucht try(item) für jedes Element: sofort, dann nach 0,1 / 0,2 / 0,3 s für die, die noch scheitern.
-- Gibt die Elemente zurück, die auch dann scheitern. Gemessen (onPC 2.5): neu angelegte Tracks bleiben ohne Pause
-- zufällig leer. Beobachtet (Konsole im Netzwerk, Plugin 4.0.0): MA verweigert ein Set direkt nach einem Import
-- mit "Cannot get ownership for ...".
local function retry_each(items, try)
  local open = items
  for attempt = 0, 3 do
    if #open == 0 then break end
    if attempt > 0 then settle(0.1 * attempt) end
    local again = {}
    for _, it in ipairs(open) do if not try(it) then again[#again + 1] = it end end
    open = again
  end
  return open
end

---------------------------------------------------------------------------
-- Show-Objekte
---------------------------------------------------------------------------

local function class_of(obj)
  local ok, cls = pcall(function() return obj:GetClass() end)
  return ok and cls or ""
end

local function children_of(obj, class)
  local out = {}
  for _, c in ipairs(obj:Children() or {}) do
    if class_of(c) == class then out[#out + 1] = c end
  end
  return out
end

local function count_events(obj)
  local n = 0
  for _, c in ipairs(obj:Children() or {}) do
    if class_of(c) == "CmdEvent" then n = n + 1 else n = n + count_events(c) end
  end
  return n
end

local function get_prop(obj, k)
  local ok, v = pcall(function() return obj:Get(k) end)
  if ok then return v end
  return nil
end

-- Gleicher Text, abgesehen von Leerraum und Zeilenenden
local function same_text(a, b) return PROTOCOL.clean(a) == PROTOCOL.clean(b) end

-- Setzt die Notiz und prüft danach ihre Bedeutung: means(gelesene Notiz) sagt, ob sie das Gewünschte trägt.
-- Speichert MA Leerraum oder Zeilenenden anders, ist das kein Fehler.
local function set_note(obj, note, means, what, rep)
  if get_prop(obj, "Note") == note then return true end
  pcall(function() obj:Set("Note", note) end)
  local got = get_prop(obj, "Note")
  if type(got) == "string" and means(got) then return true end
  rep.warn(string.format("%s: Notiz ließ sich nicht setzen", what))
  return false
end

-- Pool-Objekte haben eine Nummer, einen Standardnamen ("Sequence 12") und werden über "Label" benannt
local POOL_CLASS = { Sequence = true, Timecode = true }

-- MA macht doppelte Namen von Pool-Objekten eindeutig: aus "Probe" wird "Probe#2" (gemessen in onPC 2.5.1.1;
-- nie "Probe 2", ein solcher Name ist von Hand vergeben)
local function uniquified(cur, name)
  return cur:sub(1, #name) == name and cur:sub(#name + 1):match("^#%d+$") ~= nil
end

local function rename(obj, name)
  local cls = class_of(obj)
  if POOL_CLASS[cls] then
    Cmd(string.format('Label %s %d "%s"', cls, obj.no, name))
  else
    pcall(function() obj:Set("Name", name) end)
  end
end

local function target_addr(track)
  local t = get_prop(track, "Target")
  if t and type(t) ~= "string" then
    local ok, a = pcall(function() return t:Addr() end)
    if ok then return a end
  end
  return nil
end

---------------------------------------------------------------------------
-- Migration für Shows von vor 3.0 (einzige Stelle im Plugin). Damals trugen Tracks nur die Notiz "ReaperSync",
-- ohne Projekt-ID, und Bump-Sequenzen hießen nur nach der Note.
--   * claim ersetzt die alte Track-Notiz durch die Besitz-Notiz.
--   * is_ours zählt einen solchen Track nie: er kann von jedem Projekt stammen und wird nie automatisch geleert.
--   * Der Notenname (bump.note, Reaper sendet ihn mit) gilt als früher vom Plugin vergebener Name (manage_name).
---------------------------------------------------------------------------

local LEGACY = { TRACK_NOTE = "ReaperSync" }
function LEGACY.track_note(note) if note == LEGACY.TRACK_NOTE then return "" end return note end
function LEGACY.bump_name(b) return b.note end

---------------------------------------------------------------------------
-- Besitz: Notiz "[ReaperSync:<Projekt-ID>|<Projektname>|<zuletzt vergebener Name>|<Tag>]"
-- an Timecode, Sequenzen und Tracks. Eigener Text in der Notiz bleibt erhalten.
---------------------------------------------------------------------------

local OWNER_PAT = "%[ReaperSync:([^|%]]*)|?([^|%]]*)|?([^|%]]*)|?([^%]]*)%]"
local OWNER_FIELDS = { "id", "project", "name", "tag" }

local function owner_text(v) return (tostring(v or ""):gsub("[%]|%c]", " ")) end

-- Besitz aus einem Notiztext: {id, project, name, tag} oder nil
local function owner_in(note)
  if type(note) ~= "string" then return nil end
  local id, project, name, tag = note:match(OWNER_PAT)
  if id and id ~= "" then return { id = id, project = project, name = name, tag = tag } end
  return nil
end

local function owner_of(obj) return owner_in(get_prop(obj, "Note")) end

-- Am Bump-Track steht nach der Besitz-Notiz "[ReaperSync-Act:<Rolle>=<Action>;...]": die zuletzt geschriebene
-- Action je Rolle (PROTOCOL: Bump-Actions). Rollen und Actions enthalten weder ; = noch ].
local ACT_PAT = "%[ReaperSync%-Act:([^%]]*)%]"

local function acts_in(note)
  local body = type(note) == "string" and note:match(ACT_PAT)
  if not body then return nil end
  local acts = {}
  for role, a in body:gmatch("([^;=]+)=([^;]*)") do acts[role] = a end
  return acts
end

local function acts_mark(acts)
  if not acts then return nil end
  local roles = {}
  for r in pairs(acts) do roles[#roles + 1] = r end
  table.sort(roles)
  for i, r in ipairs(roles) do roles[i] = r .. "=" .. acts[r] end
  return "[ReaperSync-Act:" .. table.concat(roles, ";") .. "]"
end

-- Eigener Text des Users: die Notiz ohne Besitz- und Actions-Notiz
local function user_text(note)
  return (note:gsub("\n?" .. OWNER_PAT, ""):gsub("\n?" .. ACT_PAT, ""):gsub("^%s+", ""))
end

local function owner_mark(project, name, tag)
  local fields = { owner_text(project.id), owner_text(project.name), owner_text(name) }
  if tag and tag ~= "" then fields[4] = owner_text(tag) end
  return "[ReaperSync:" .. table.concat(fields, "|") .. "]"
end

-- Schreibt den Besitz; der eigene Text des Users bleibt davor stehen. acts: Actions je Rolle (nur Bump-Tracks),
-- nil = keine. Geprüft wird die Bedeutung: derselbe Besitz (owner_in), dieselben Actions und derselbe eigene Text.
-- Gibt true zurück, wenn sich Projekt oder Projektname geändert haben.
local function claim(obj, project, name, tag, rep, acts)
  local before = owner_of(obj)
  local note = get_prop(obj, "Note")
  local user = user_text(LEGACY.track_note(type(note) == "string" and note or ""))
  local mark = owner_mark(project, name, tag)
  local act = acts_mark(acts)
  local want = owner_in(mark)
  local function means(got)
    local o = owner_in(got)
    if not (o and same_text(user_text(got), user)) then return false end
    for _, k in ipairs(OWNER_FIELDS) do if not same_text(o[k], want[k]) then return false end end
    return acts_mark(acts_in(got)) == act
  end
  local text = mark .. (act and ("\n" .. act) or "")
  set_note(obj, user ~= "" and (user .. "\n" .. text) or text, means, string.format("%s %s", class_of(obj), tostring(obj.no or obj.name)), rep)
  return not before or before.id ~= project.id or before.project ~= owner_text(project.name)
end

---------------------------------------------------------------------------
-- Namen: ein von Hand vergebener Name bleibt. Geändert wird nur ein MA-Standardname ("Sequence 12"; bei
-- Pool-Objekten), der zuletzt vom Plugin vergebene Name (Besitz-Notiz), earlier (ein früher vom Plugin vergebener
-- Name, der nicht in der Notiz steht: Notenname vor 3.0 (Migration), Sequenzname beim Track) oder alles bei force.
-- Gibt den Namen zurück, den das Plugin ab jetzt verwaltet ("" = von Hand benannt).
---------------------------------------------------------------------------

local function manage_name(obj, desired, force, earlier, rep)
  local cur = tostring(obj.name or "")
  desired = PROTOCOL.ma_name(desired)
  if desired == "" then return "" end
  if cur == desired then return desired end
  -- MA hat den Namen schon eindeutig gemacht: nicht bei jedem Sync erneut versuchen
  -- (der Hinweis kam beim ersten Mal; "Alle Namen neu setzen" versucht es wieder)
  if uniquified(cur, desired) and not force then return desired end
  local o = owner_of(obj)
  local cls = class_of(obj)
  local pool_object = POOL_CLASS[cls] == true
  local default = pool_object and (cur == "" or cur:match("^" .. cls .. " %d+$") ~= nil)
  local managed = o and o.name ~= "" and (owner_text(cur) == o.name or uniquified(cur, o.name))
  local was_earlier = earlier and PROTOCOL.ma_name(earlier) == cur
  if not (force or default or managed or was_earlier) then return "" end
  rename(obj, desired)
  local got = tostring(obj.name)
  if got == desired then
    if pool_object then rep.named[#rep.named + 1] = string.format("%d %s", obj.no, desired) end
    return desired
  end
  local taken = uniquified(got, desired)
  rep.warn(taken and string.format('%s %s: Name "%s" ist schon vergeben, heißt "%s"', cls, tostring(obj.no), desired, got)
    or string.format('%s %s: Name "%s" nicht übernommen (heißt "%s")', cls, tostring(obj.no), desired, got))
  return taken and desired or ""
end

---------------------------------------------------------------------------
-- Tags: ein Tag pro Projekt an allen Sequenzen des Projekts
---------------------------------------------------------------------------

local function tag_names(obj) -- MA liefert "Name:0,Name2:0"
  local v, set = get_prop(obj, "Tags"), {}
  if type(v) == "string" then
    for item in v:gmatch("[^,]+") do set[item:match("^(.-):%d*$") or item] = true end
  end
  return set
end

local function find_tag(name)
  local ok, pool = pcall(function() return ShowData().Tags end)
  if not ok or not pool then return nil end
  for _, t in ipairs(pool:Children() or {}) do if t.name == name then return t end end
  return nil
end

-- Hängt den Tag an, entfernt den früher vom Projekt vergebenen (prev). true = neu zugewiesen.
local function sync_tag(seq, tag, prev, rep)
  if prev ~= "" and prev ~= tag and tag_names(seq)[prev] then
    Cmd(string.format('Assign Off Tag "%s" At Sequence %d', prev, seq.no))
  end
  if tag == "" or tag_names(seq)[tag] then return false end
  if not find_tag(tag) then Cmd(string.format('Store Tag "%s" /NoConfirm', tag)) end
  if not find_tag(tag) then
    rep.warn(string.format('Tag "%s" ließ sich nicht anlegen', tag))
    return false
  end
  Cmd(string.format('Assign Tag "%s" At Sequence %d', tag, seq.no))
  if not tag_names(seq)[tag] then
    rep.warn(string.format('Tag "%s" ließ sich Sequenz %d nicht zuweisen', tag, seq.no))
    return false
  end
  return true
end

---------------------------------------------------------------------------
-- Sequenzen
---------------------------------------------------------------------------

-- Nur über Lua anlegen: "Store Sequence" würde einen gefüllten Programmer in die neue Sequenz speichern
local function get_sequence(no, rep)
  local pool = DataPool().Sequences
  local seq = pool[no]
  if seq then return seq, false end
  pcall(function() pool:Create(no) end)
  seq = pool[no]
  if not seq then rep.warn(string.format("Sequenz %d ließ sich nicht anlegen", no)) end
  return seq, seq ~= nil
end

-- Name, Tag (nur Sequenzen: tag ~= nil) und Besitz eines Pool-Objekts des Projekts. force = jeden Namen neu setzen
-- (doc.force_names oder gerade angelegt). Gibt den Namen vor diesem Sync zurück.
local function claim_object(obj, desired, earlier, tag, project, force, rep)
  local old = obj.name
  local before = owner_of(obj)
  local managed = manage_name(obj, desired, force, earlier, rep)
  if tag and sync_tag(obj, tag, before and before.tag or "", rep) then rep.tagged = rep.tagged + 1 end
  -- neu angelegt: noch ohne Besitz, claim meldet die Änderung
  if claim(obj, project, managed, tag, rep) or obj.name ~= old then rep.lists_changed = true end
  return old
end

---------------------------------------------------------------------------
-- Main-Sequenz: ein Cue pro Marker, verknüpft über die Cue-Notiz "RS:<Marker-ID>"
---------------------------------------------------------------------------

local function cue_no(c) -- MA speichert die Cue-Nummer ×1000; nil für OffCue
  local ok, n = pcall(function() return c.no end)
  if ok and type(n) == "number" and n > 0 then return n / 1000 end
  return nil
end

-- Zahl ohne überflüssige Nullen: 4 → "4", 4.1 → "4.1", 1.5 → "1.5" (Cue-Nummern und Sekunden in MA-Befehlen)
local function fmt_num(n) return (string.format("%.3f", n):gsub("0+$", ""):gsub("%.$", "")) end

-- Die erste Zeile der Cue-Notiz "RS:<Marker-ID>[ G<GUID>][ F<Fade>][ D<Delay>]" verknüpft einen Main-Cue mit seinem
-- Marker, nennt die GUID des Cues (cue_guid) und hält die zuletzt geschriebenen Zeiten (PROTOCOL.time_state); der
-- Follow-Cue trägt "RS:<Marker-ID>+F[ G<GUID>]". Eine Kopie des Cues trägt dieselbe Zeile, hat aber eine andere GUID.
-- Alles nach der ersten Zeile ist Text des Users. Das Plugin liest ihn nicht und schreibt ihn unverändert zurück.
-- Link: {id=Marker-ID, follow=true|nil, guid=Hex|nil, base={[tk.short]=Sekunden}, rest=Text ab dem ersten Zeilenende}
-- (tk aus PROTOCOL.TIMES)
local FOLLOW_SUFFIX = "+F"

local function new_link(id, follow) return { id = id, follow = follow or nil, base = {}, rest = "" } end

-- GUID eines Cues: die seines Cue-Teils 0, als 32 Hex-Zeichen, oder nil. Gemessen in onPC 2.5.1.1: Get("Guid") liefert
-- nil, mit Enums.Roles.Display "5E 8C 20 A0 …" (wie im Export); Copy Cue gibt der Kopie eine neue GUID, Move behält sie.
local function cue_guid(c)
  local ok, v = pcall(function() return c:Ptr(1):Get("Guid", Enums.Roles.Display) end)
  if not ok or type(v) ~= "string" then return nil end
  local hex = v:gsub("%s", ""):upper()
  if #hex == 32 and hex:match("^%x+$") then return hex end
  return nil
end

-- Link aus einem Notiztext oder nil. Nur die erste Zeile zählt.
local function link_in(note)
  if type(note) ~= "string" or note:sub(1, #CUE_PREFIX) ~= CUE_PREFIX then return nil end
  local head = note:match("^[^\r\n]*")
  local key = head:match("^%S+", #CUE_PREFIX + 1)
  if not key then return nil end
  local follow = key:sub(-#FOLLOW_SUFFIX) == FOLLOW_SUFFIX
  local link = new_link(follow and key:sub(1, -#FOLLOW_SUFFIX - 1) or key, follow)
  link.guid = head:match(" G(%x+)")
  for _, tk in ipairs(PROTOCOL.TIMES) do link.base[tk.short] = tonumber(head:match(" " .. tk.short:upper() .. "([%d%.]+)")) end
  link.rest = note:sub(#head + 1)
  return link
end

local function cue_link(c) return link_in(get_prop(c, "Note")) end

local function link_note(link)
  local parts = { CUE_PREFIX .. link.id .. (link.follow and FOLLOW_SUFFIX or "") }
  if link.guid then parts[#parts + 1] = "G" .. link.guid end
  for _, tk in ipairs(PROTOCOL.TIMES) do
    local v = link.base[tk.short]
    if v then parts[#parts + 1] = tk.short:upper() .. fmt_num(v) end
  end
  return table.concat(parts, " ") .. link.rest
end

-- Trägt die Notiz got denselben Link (Marker, Follow, zuletzt geschriebene Zeiten auf ms)?
local function same_link(got, link)
  if not (got and got.id == link.id and not got.follow == not link.follow and got.guid == link.guid) then return false end
  for _, tk in ipairs(PROTOCOL.TIMES) do
    local a, b = got.base[tk.short], link.base[tk.short]
    if (a == nil) ~= (b == nil) or (a and milli(a) ~= milli(b)) then return false end
  end
  return true
end

-- Schreibt die Cue-Notiz zum Link; geprüft über link_in. Trägt die erste Zeile schon den Link, schreibt es nichts.
local function set_link(c, link, rep)
  local function means(got) return same_link(link_in(got), link) end
  local cur = get_prop(c, "Note")
  if type(cur) == "string" and means(cur) then return true end
  return set_note(c, link_note(link), means, "Cue " .. fmt_num(cue_no(c)), rep)
end

-- Nach oben offen sucht choose_number höchstens so viele ganze Nummern ab. Frei ist spätestens die Nummer nach so
-- vielen belegten, wie die Sequenz Cues hat; die Grenze schützt nur vor einer Endlosschleife.
local OPEN_SEARCH = 10000

-- freie Cue-Nummer zwischen lo und hi (hi = nil: offen nach oben)
local function choose_number(lo, hi, taken)
  for _, step in ipairs({ 1, 0.1, 0.01, 0.001 }) do
    local c = milli((math.floor(lo / step + 1e-6) + 1) * step) / 1000
    while (not hi or c < hi - 1e-9) do
      if not taken[milli(c)] then return c end
      c = milli(c + step) / 1000
      if step == 1 and hi == nil and c > lo + OPEN_SEARCH then break end
    end
  end
  return nil
end

local function follow_number(base, next_no, taken)
  for _, step in ipairs({ 0.1, 0.01, 0.001 }) do
    local c = milli(base + step) / 1000
    if not taken[milli(c)] and (not next_no or c < next_no - 1e-9) then return c end
  end
  return nil
end

-- Cue-Zeiten im Cue-Teil 0, je Zeit aus PROTOCOL.TIMES: In, Out und der Befehl. "CueFade x" setzt CueInFade = x und
-- CueOutFade = "CueTiming" (Out folgt In); "CueDelay" ebenso (MA-Systemtest time_key_auto, an der Konsole bestätigt).
-- Gemessen in onPC 2.5.1.1 (Sequenz 950): "Set … Property" übernimmt nur das erste Paar ("CueFade" 0.7 "CueDelay"
-- 0.3 setzt nur das Fade). Zwei vollständige Befehle mit ";" in einem Cmd setzen beide. Das Plugin schickt ein Cmd
-- je Zeit: einfach und ebenso gemessen.
local MA_TIME = {
  f = { i = "CueInFade", o = "CueOutFade", cmd = "CueFade" },
  d = { i = "CueInDelay", o = "CueOutDelay", cmd = "CueDelay" },
}

-- Wert aus dem Cue-Teil 0: Sekunden, "CueTiming", Name eines Timing-Masters oder nil
local function cue_time(c, k)
  local ok, v = pcall(function() return c:Ptr(1)[k] end)
  if not ok then return nil end
  return tonumber(v) or v
end

-- Zeit tk (PROTOCOL.TIMES) eines Cues, wie MA sie hat: {i=In, o=Out}
local function ma_fact(c, tk)
  local mk = MA_TIME[tk.short]
  return { i = cue_time(c, mk.i), o = cue_time(c, mk.o) }
end

-- Eintrag der Cue-Zeiten, wie Reaper ihn bekommt (PROTOCOL: times): {n=, f={i=, o=}, d={i=, o=}, b={f=, d=}|nil}
local function cue_entry(c, link)
  local e = { n = fmt_num(cue_no(c)) }
  for _, tk in ipairs(PROTOCOL.TIMES) do e[tk.short] = ma_fact(c, tk) end
  if next(link.base) then
    e.b = {}
    for _, tk in ipairs(PROTOCOL.TIMES) do e.b[tk.short] = link.base[tk.short] end
  end
  return e
end

local function cue_times_text(c)
  local parts = {}
  local function v(x)
    if type(x) == "number" then return fmt_num(x) end
    if x == PROTOCOL.OUT_FOLLOWS_IN then return "wie In" end
    return x and tostring(x) or "?"
  end
  for _, tk in ipairs(PROTOCOL.TIMES) do
    local f = ma_fact(c, tk)
    parts[#parts + 1] = string.format("%s %s/%s", tk.label, v(f.i), v(f.o))
  end
  return table.concat(parts, ", ")
end

-- jobs: { {c=Cue, link=cue_link, m=Marker} }, ein Job je Marker. Schreibt je Zeit, was PROTOCOL.time_state verlangt:
-- nichts ohne Zeit aus Reaper; eine in MA geänderte Zeit bleibt stehen, außer force[Marker-ID]. Die geschriebenen
-- Zeiten kommen in die Cue-Notiz.
-- Gibt die Zahl der Cues mit Änderung in MA zurück.
local function set_cue_times(seq, jobs, force, rep)
  local drifted = 0
  for _, j in ipairs(jobs) do
    local entry, base = cue_entry(j.c, j.link), j.link.base
    local failed, drift = false, false
    for _, tk in ipairs(PROTOCOL.TIMES) do
      local want, act = j.m[tk.key], PROTOCOL.time_state(j.m, entry, tk, force[j.m.id])
      if act == "write" then
        Cmd(string.format('Set Sequence %d Cue %s Property "%s" %s', seq.no, fmt_num(cue_no(j.c)), MA_TIME[tk.short].cmd, fmt_num(want)))
        if PROTOCOL.time_is(ma_fact(j.c, tk), want) then base[tk.short] = want else failed = true end
      elseif act == "drift" then
        drift = true
      elseif want ~= nil then
        base[tk.short] = want
      end
    end
    if failed then
      rep.warn(string.format("Cue %s: Fade/Delay ließ sich nicht setzen (MA meldet %s)", fmt_num(cue_no(j.c)), cue_times_text(j.c)))
    end
    if drift then drifted = drifted + 1 end
    set_link(j.c, j.link, rep)
  end
  return drifted
end

-- Verknüpfte Cues der Main-Sequenz: main_of[Marker-ID], follow_of[Marker-ID] = {c=Cue, link=, no=, guid=, verified=}.
-- want[Schlüssel] = GUID: der Cue, den Reaper für den Marker kennt (Schlüssel = Marker-ID, Follow-Cue: ID .. "+F").
-- Gibt es ihn, gilt er, was auch in seiner Notiz steht: Kopiert man in MA einen Cue auf einen vorhandenen, überschreibt
-- MA dessen Notiz, die GUID bleibt.
-- Sonst zählt die Notiz. Kopiert man in MA einen Cue, kopiert MA seine Notiz mit: dann tragen mehrere Cues dieselbe
-- Verknüpfung. Es gilt der Cue, dessen eigene GUID in der Notiz steht (verified). Hat keiner sie (Notiz von vor 4.10.2,
-- GUID nicht lesbar), gilt der Cue, der zur Reihenfolge passt: je Marker in order (Marker-IDs nach Zeit) die kleinste
-- Nummer über dem Cue des Markers davor, sonst und ohne order die kleinste.
-- Andere Cues mit derselben Verknüpfung stehen in copies: {c, link, no, keep=gültiger}.
-- Der gültige Cue bekommt seine GUID in link.guid; set_link schreibt sie in die Notiz.
local function linked_cues(seq, order, want)
  local all, by_guid = {}, {}
  for _, c in ipairs(children_of(seq, "Cue")) do
    local no = cue_no(c)
    if no then
      local x = { c = c, no = no, guid = cue_guid(c), link = cue_link(c) }
      all[#all + 1] = x
      if x.guid then by_guid[x.guid] = x end
    end
  end
  local chosen, pinned = {}, {}
  for key, g in pairs(want or {}) do
    local x = by_guid[g]
    if x and not pinned[x] then
      local follow = key:sub(-#FOLLOW_SUFFIX) == FOLLOW_SUFFIX
      local id = follow and key:sub(1, -#FOLLOW_SUFFIX - 1) or key
      local l = x.link
      if not (l and l.id == id and not l.follow == not follow) then
        local note = get_prop(x.c, "Note")
        local rest = l and l.rest or ((type(note) == "string" and note ~= "") and ("\n" .. note) or "")
        x.link = new_link(id, follow)
        x.link.rest = rest
      end
      chosen[key], pinned[x] = x, true
    end
  end
  local found = {}
  for _, x in ipairs(all) do
    if x.link and not pinned[x] then
      local key = x.link.id .. (x.link.follow and FOLLOW_SUFFIX or "")
      found[key] = found[key] or {}
      table.insert(found[key], x)
    end
  end
  for key, x in pairs(chosen) do found[key] = found[key] or {}; table.insert(found[key], x) end
  for _, list in pairs(found) do table.sort(list, function(a, b) return a.no < b.no end) end
  for key, list in pairs(found) do
    for _, x in ipairs(list) do
      if not chosen[key] and x.guid and x.link.guid == x.guid then chosen[key] = x; break end
    end
  end
  local function pick(key, above)
    local list = found[key]
    if not list then return nil end
    if chosen[key] then return chosen[key] end
    local best = list[1]
    for _, x in ipairs(list) do
      if x.no > above + 1e-9 then best = x; break end
    end
    chosen[key] = best
    return best
  end
  local prev = 0
  for _, id in ipairs(order or {}) do
    local m = pick(id, prev)
    if m then prev = math.max(prev, m.no) end
    local f = pick(id .. FOLLOW_SUFFIX, m and m.no or prev)
    if f then prev = math.max(prev, f.no) end
  end
  local main_of, follow_of, copies = {}, {}, {}
  for key, list in pairs(found) do
    local keep = chosen[key] or list[1]
    keep.verified = keep.guid ~= nil and keep.link.guid == keep.guid
    keep.link.guid = keep.guid
    local into = keep.link.follow and follow_of or main_of
    into[keep.link.id] = keep
    for _, x in ipairs(list) do
      if x ~= keep then x.keep = keep; copies[#copies + 1] = x end
    end
  end
  table.sort(copies, function(a, b) return a.no < b.no end)
  return main_of, follow_of, copies
end

-- Cues der Main-Sequenz je Marker-ID (PROTOCOL: times). Grundlage für Cue-Spalte und Abgleich in Reaper.
-- g/fg (GUID von Cue und Follow-Cue) nur, wenn die Notiz die eigene GUID des Cues trägt: Reaper merkt sie sich.
local function cue_facts(seq)
  local main_of, follow_of = linked_cues(seq)
  local out = {}
  for id, x in pairs(main_of) do
    out[id] = cue_entry(x.c, x.link)
    out[id].g = x.verified and x.guid or nil
  end
  for id, x in pairs(follow_of) do
    out[id] = out[id] or {}
    out[id].fn, out[id].fg = fmt_num(x.no), x.verified and x.guid or nil
  end
  return out
end

-- Entfernt die Verknüpfung (erste Zeile) aus der Notiz eines Cues, der nicht (mehr) zum Marker gehört; der Text des
-- Users bleibt.
local function unlink_copy(x, name_of, rep)
  local id, follow = x.link.id, x.link.follow
  local what = "Cue " .. fmt_num(x.no)
  pcall(function() x.c:Set("Note", (x.link.rest:gsub("^\r?\n", ""))) end)
  local l = cue_link(x.c) -- eine leere Notiz kann MA als nil liefern
  if l and l.id == id and not l.follow == not follow then
    rep.warn(string.format("%s: Notiz ließ sich nicht setzen", what))
    return false
  end
  local name = name_of[id]
  rep.warn(string.format("%s trug die Verknüpfung %s; dazu gehört Cue %s. Verknüpfung entfernt", what,
    name and string.format('von Marker "%s"', name) or "eines Markers", fmt_num(x.keep.no)))
  return true
end

local function set_follow_trigger(c)
  pcall(function() c:Set("TrigType", "Follow") end)
  local ok, v = pcall(function() return c:Get("TrigType") end)
  return ok and tostring(v):lower():find("follow") ~= nil
end

-- Ein Cue pro Marker (Follow-Cue für "Name++"), mit Fade und Delay des Markers (nil = unverändert).
-- Cues, deren Marker es nicht mehr gibt, bleiben stehen: sie könnten programmiert sein.
-- Hat ein Marker kein "++" mehr, bleibt sein Follow-Cue ebenso stehen und steht in unfollowed[Marker-ID]
-- (Cue-Nummer); Reaper fragt dann nach. Steht die Marker-ID in drop, wird der Follow-Cue gelöscht.
-- force[Marker-ID]: Fade und Delay auch dann schreiben, wenn sie in MA geändert wurden (set_cue_times).
-- Rückgabe: {cues = {[i] = Cue je Marker}, unfollowed = {[Marker-ID] = Cue-Nummer}, deleted = {Cue-Nummer}, drifted = n}
local function sync_main_cues(seq, markers, drop, force, rep)
  local taken, max_no, order, name_of = {}, 0, {}, {}
  for _, c in ipairs(children_of(seq, "Cue")) do
    local n = cue_no(c)
    if n then
      taken[milli(n)] = true
      if n > max_no then max_no = n end
    end
  end
  local want = {}
  for i, m in ipairs(markers) do
    order[i], name_of[m.id] = m.id, m.name
    want[m.id], want[m.id .. FOLLOW_SUFFIX] = m.g, m.fg
  end
  local main_of, follow_of, copies = linked_cues(seq, order, want)
  for _, x in ipairs(copies) do unlink_copy(x, name_of, rep) end

  -- name ist schon wie MA ihn speichert (PROTOCOL.ma_name); MA darf Leerraum anders halten
  local function labelled(c, name) return PROTOCOL.ma_name(c.name) == name end
  local function label(c, name)
    Cmd(string.format('Label Sequence %d Cue %s "%s"', seq.no, fmt_num(cue_no(c)), name))
    if not labelled(c, name) then rep.warn(string.format('Cue %s: Name "%s" nicht übernommen', fmt_num(cue_no(c)), name)) end
  end
  local function insert_cue(no, link, name)
    local idx
    for i, cc in ipairs(seq:Children()) do
      local n = cue_no(cc)
      if n and n > no then idx = i; break end
    end
    local c = idx and seq:Insert(idx) or seq:Append("Cue")
    c:Set("No", fmt_num(no))
    local got = cue_no(c)
    if not got then error(string.format("Sequenz %d: Cue %s ließ sich nicht anlegen", seq.no, fmt_num(no))) end
    if milli(got) ~= milli(no) then
      rep.warn(string.format("Cue %s ließ sich nicht setzen (bekam %s)", fmt_num(no), fmt_num(got)))
    end
    taken[milli(got)] = true
    if got > max_no then max_no = got end
    -- Gemessen in onPC 2.5.1.1: Der Cue-Teil eines eben angelegten Cues ist erst nach dem nächsten Befehl (Cmd)
    -- ein fertiges Objekt. Darum erst benennen (Cmd Label), dann die GUID lesen.
    label(c, name)
    link.guid = cue_guid(c)
    set_link(c, link, rep)
    return { c = c, link = link }
  end
  local function next_cue_after(no)
    local best
    for m in pairs(taken) do
      local n = m / 1000
      if n > no + 1e-9 and (not best or n < best) then best = n end
    end
    return best
  end

  local out = { cues = {}, unfollowed = {}, deleted = {} }
  -- zuerst löschen: die Nummer ist danach frei für neue Cues
  for _, m in ipairs(markers) do
    local f = follow_of[m.id]
    if f and not m.follow and drop[m.id] then
      local no = cue_no(f.c)
      Cmd(string.format("Delete Sequence %d Cue %s /NC", seq.no, fmt_num(no)))
      local still = false
      for _, c in ipairs(children_of(seq, "Cue")) do
        local l = cue_link(c)
        if l and l.follow and l.id == m.id then still = true end
      end
      if still then
        rep.warn(string.format("Follow-Cue %s ließ sich nicht löschen", fmt_num(no)))
      else
        follow_of[m.id], taken[milli(no)] = nil, nil
        out.deleted[#out.deleted + 1] = fmt_num(no)
      end
    end
  end

  local prev, timing = 0, {}
  for k, m in ipairs(markers) do
    local name = PROTOCOL.ma_name(m.name)
    local main = main_of[m.id]
    if main then
      if not labelled(main.c, name) then label(main.c, name) end
    else
      local hi
      for j = k + 1, #markers do
        local mj = main_of[markers[j].id]
        if mj then hi = cue_no(mj.c); break end
      end
      local no = (hi == nil or hi > prev) and choose_number(prev, hi, taken) or nil
      main = insert_cue(no or choose_number(max_no, nil, taken), new_link(m.id), name)
      main_of[m.id] = main
    end
    local c = main.c
    prev = math.max(prev, cue_no(c))
    out.cues[k] = c
    timing[k] = { c = c, link = main.link, m = m }

    local f = follow_of[m.id]
    if m.follow then
      local fname = "++" .. name
      if f then
        if not labelled(f.c, fname) then label(f.c, fname) end
        set_link(f.c, f.link, rep)
      else
        local fno = follow_number(cue_no(c), next_cue_after(cue_no(c)), taken)
        if fno then
          f = insert_cue(fno, new_link(m.id, true), fname)
          follow_of[m.id] = f
        else
          rep.warn(string.format("Kein Platz für Follow-Cue nach Cue %s (\"%s\")", fmt_num(cue_no(c)), m.name))
        end
      end
      if f then
        if not set_follow_trigger(f.c) then
          rep.warn(string.format("Cue %s: Trigger Follow ließ sich nicht setzen", fmt_num(cue_no(f.c))))
        end
        prev = math.max(prev, cue_no(f.c))
      end
    elseif f then
      set_link(f.c, f.link, rep)
      out.unfollowed[m.id] = fmt_num(cue_no(f.c))
    end
  end

  out.drifted = set_cue_times(seq, timing, force, rep)
  return out
end

---------------------------------------------------------------------------
-- Tracks und Events
---------------------------------------------------------------------------

-- Nur die Projekt-ID zählt (Tracks von vor 3.0: Abschnitt Migration)
local function is_ours(track, project)
  local o = owner_of(track)
  return o ~= nil and o.id == project.id
end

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

-- Events nach Zeit (MA liefert Sekunden als Text); bei gleicher Zeit bleibt die Import-Reihenfolge
local function cmd_events(track)
  local out = {}
  for _, rng in ipairs(children_of(track, "TimeRange")) do
    for _, sub in ipairs(children_of(rng, "CmdSubTrack")) do
      for _, e in ipairs(children_of(sub, "CmdEvent")) do out[#out + 1] = e end
    end
  end
  local pos = {}
  for i, e in ipairs(out) do pos[e] = i end
  local function t(e) return tonumber(e.time) or parse_ma_time(e.time) end
  table.sort(out, function(a, b)
    local ta, tb = t(a), t(b)
    if math.abs(ta - tb) > 1e-6 then return ta < tb end
    return pos[a] < pos[b]
  end)
  return out
end

-- Alle Tracks des Timecodes nach Ziel-Sequenz; der eigene Track hat Vorrang vor einem von Hand angelegten
local function track_index(tc, project)
  local by_target, ours = {}, {}
  for _, g in ipairs(children_of(tc, "TrackGroup")) do
    for _, t in ipairs(children_of(g, "Track")) do
      local a = target_addr(t)
      local mine = is_ours(t, project)
      if a and (not by_target[a] or (mine and not is_ours(by_target[a], project))) then by_target[a] = t end
      if mine then ours[#ours + 1] = t end
    end
  end
  return by_target, ours
end

local function sequence_target(seq)
  local dp = seq:Parent():Parent()
  return string.format("ShowData.DataPools.%s.Sequences.%s", dp.name, seq.name)
end

-- Leere Standard-Tracks von MA (ohne Ziel und Events) zuerst nutzen
local function new_track(ctx, seq)
  local group = ctx.group
  if not group then
    for _, g in ipairs(children_of(ctx.tc, "TrackGroup")) do if g.name == GROUP_NAME then group = g end end
    if not group then
      group = ctx.tc:Append("TrackGroup")
      group:Set("Name", GROUP_NAME)
    end
    ctx.group = group
  end
  local track
  for _, t in ipairs(children_of(group, "Track")) do
    if not track and not target_addr(t) and count_events(t) == 0 and not owner_of(t) then track = t end
  end
  track = track or group:Append("Track")
  local _, why = import_xml(track, track_xml(seq.name, sequence_target(seq)))
  -- Der Pfad im XML hängt am Namen; passt er nicht (Sonderzeichen), Ziel direkt setzen
  if target_addr(track) ~= seq:Addr() then pcall(function() track:Set("Target", seq) end) end
  if target_addr(track) ~= seq:Addr() then
    ctx.rep.warn(string.format("Track für Sequenz %d: Ziel ließ sich nicht setzen%s", seq.no, why and (" (" .. why .. ")") or ""))
  end
  return track
end

local function ensure_track(ctx, seq, old_seq_name, acts)
  local track = ctx.by_target[seq:Addr()]
  local created = track == nil
  if created then
    track = new_track(ctx, seq)
    ctx.by_target[seq:Addr()] = track
    ctx.added = ctx.added + 1
  else
    ctx.filled = ctx.filled + 1
  end
  local managed = manage_name(track, seq.name, created, old_seq_name, ctx.rep)
  claim(track, ctx.doc.project, managed, nil, ctx.rep, acts)
  ctx.touched[track:Addr()] = true
  return track
end

local function fill_events(track, events)
  clear_cmd_events(track)
  local _, why = import_xml(first_cmd_subtrack(track), subtrack_xml(events))
  return count_events(track) == #events, why
end

-- Cue-Destination der Events mit dest. Der Import löst Cue-Namen nicht auf, darum Set nach dem Import (retry_each).
local function set_destinations(jobs, rep)
  local open, want = {}, {}
  for _, j in ipairs(jobs) do
    local evs = cmd_events(j.track)
    for k, e in ipairs(j.events) do
      if e.dest then open[#open + 1] = { job = j, ev = evs[k], dest = e.dest }; want[j] = (want[j] or 0) + 1 end
    end
  end
  local missed = retry_each(open, function(o)
    local ok, why = false, "Event fehlt"
    if o.ev then ok, why = pcall(function() o.ev:Set("CueDestination", o.dest) end) end
    o.why = tostring(why)
    return ok
  end)
  local miss, why = {}, {}
  for _, o in ipairs(missed) do miss[o.job], why[o.job] = (miss[o.job] or 0) + 1, o.why end
  for _, j in ipairs(jobs) do
    if miss[j] then
      rep.warn(string.format("%s: Cue-Destination nur für %d von %d Events gesetzt (MA: %s)",
        j.label, want[j] - miss[j], want[j], (why[j]:gsub("^.-:%d+: ", ""))))
    end
  end
end

-- jobs: { {track=, events={ {t, trigger, on, dest?} }, label=} }; Events mit dest bekommen ihre Cue-Destination.
-- Die Ziele werden über die Reihenfolge zugeordnet: Events deshalb hier nach Zeit sortieren (stabil). MA behält bei
-- gleicher Zeit die Import-Reihenfolge (cmd_events). Nach neuen Tracks (fresh) erst eine Pause (retry_each).
local function write_jobs(jobs, fresh, rep)
  for _, j in ipairs(jobs) do
    local pos = {}
    for i, e in ipairs(j.events) do pos[e] = i end
    table.sort(j.events, function(a, b) if a.t ~= b.t then return a.t < b.t end return pos[a] < pos[b] end)
  end
  if fresh then settle(0.1) end
  local failed = retry_each(jobs, function(j)
    local ok, why = fill_events(j.track, j.events)
    j.why = why
    return ok
  end)
  for _, j in ipairs(failed) do
    rep.warn(string.format("%s: %d von %d Events geschrieben%s", j.label, count_events(j.track), #j.events,
      j.why and (" (MA: " .. j.why .. ")") or ""))
  end
  set_destinations(jobs, rep)
end

---------------------------------------------------------------------------
-- TC-Slot (in onPC 2.5.1.1 an der MA-Oberfläche abgelesen: Wert → Anzeige → gelesener Wert)
--   -2 → "No Slot" (254), -1 → <Internal> (255), 0 → <Selected> (256), n → TCSlot n (n), bis 16
---------------------------------------------------------------------------

local SLOT_VALUE = {}
for _, s in ipairs(PROTOCOL.SLOTS) do SLOT_VALUE[s] = (s == "internal" and "-1") or (s == "selected" and "0") or s end

local function slot_label(got)
  local n = tonumber(got)
  if n == 254 or n == -2 then return "No Slot" end
  if n == 255 or n == -1 then return "Internal" end
  if n == 256 or n == 0 then return "Selected" end
  if n then return "Slot " .. n end
  return tostring(got)
end


---------------------------------------------------------------------------
-- Konflikte: Ziele anderer Projekte (das Dokument selbst prüft PROTOCOL.check_doc)
---------------------------------------------------------------------------

-- Gehört ein Ziel einem anderen Projekt oder noch keinem (und hat schon Inhalt)?
local function find_conflicts(doc)
  local id = doc.project.id
  local dp = DataPool()
  local list = {}
  local function add(kind, no, obj, owner)
    list[#list + 1] = { kind = kind, no = no, name = tostring(obj.name), owner = owner and owner.project or nil }
  end
  local tc = dp.Timecodes[doc.tc.no]
  if tc then
    local o = owner_of(tc)
    if o then if o.id ~= id then add("Timecode", doc.tc.no, tc, o) end
    elseif count_events(tc) > 0 then add("Timecode", doc.tc.no, tc) end
  end
  local main_no = doc.main and doc.main.seq
  local seq = main_no and dp.Sequences[main_no]
  if seq then
    local o = owner_of(seq)
    if o then
      if o.id ~= id then add("Sequenz", main_no, seq, o) end
    else
      -- ohne Besitzer: Cues mit Inhalt schützen, außer sie gehören erkennbar zu den Markern dieses Projekts
      local mine, cues, known = {}, 0, false
      for _, m in ipairs(doc.main.markers or {}) do mine[m.id] = true end
      for _, c in ipairs(children_of(seq, "Cue")) do
        if cue_no(c) then
          cues = cues + 1
          local link = cue_link(c)
          if link and mine[link.id] then known = true end
        end
      end
      if cues > 0 and not known then add("Sequenz", main_no, seq) end
    end
  end
  for _, b in ipairs((PROTOCOL.bumps_of(doc))) do
    local bs = dp.Sequences[b.seq]
    local o = bs and owner_of(bs)
    if o and o.id ~= id then add("Sequenz", b.seq, bs, o) end
  end
  return list
end

---------------------------------------------------------------------------
-- Sync anwenden
---------------------------------------------------------------------------

local function new_report()
  local rep = { warnings = {}, named = {}, tagged = 0, lists_changed = false }
  rep.warn = function(w) rep.warnings[#rep.warnings + 1] = w end
  return rep
end

-- MA meldet eine gesetzte Zeit gerundet zurück (auf Hundertstel oder in Frames, siehe parse_ma_time); so viel
-- Abweichung ist kein Fehler
local SET_TIME_TOL = 0.05

local function set_time(obj, key, label, t, rep)
  pcall(function() obj:Set(key, ma_time(t)) end)
  local got = get_prop(obj, key)
  if math.abs(parse_ma_time(got) - t) > SET_TIME_TOL then
    rep.warn(string.format("%s %s ließ sich nicht setzen (MA meldet %s)", label, ma_time(t), tostring(got)))
  end
end

-- Ein neuer Timecode entsteht über Store, damit MA die Store Preferences des Users übernimmt (Preferences and
-- Timing → Timecodes: Auto Stop, Switch Off, Loop, Anzeige …). Darum kein XML-Import über den Timecode: MA ersetzt
-- dabei das ganze Objekt, und jede nicht genannte Einstellung bekommt den MA-Grundwert (Konsole: Auto Stop an,
-- Switch Off „Playbacks Off"). Die TrackGroup legt new_track an. force_names: doc.force_names.
local function prepare_timecode(tcd, project, force_names, rep)
  local dp = DataPool()
  local tc = dp.Timecodes[tcd.no]
  local created = false
  if not tc then
    Cmd(string.format("Store Timecode %d /NoConfirm", tcd.no))
    tc = dp.Timecodes[tcd.no]
    if not tc then return nil end
    created = true
  end
  claim_object(tc, tcd.name, nil, nil, project, force_names or created, rep)
  if created and tcd.duration then set_time(tc, "Duration", "Duration", tcd.duration, rep) end

  if tcd.slot then
    local want = SLOT_VALUE[tostring(tcd.slot)]
    pcall(function() tc:Set("TCSlot", want) end)
    local got = slot_label(get_prop(tc, "TCSlot"))
    if got ~= slot_label(want) then
      rep.warn(string.format("TC-Slot %s ließ sich nicht setzen (MA meldet %s)", tostring(tcd.slot), got))
    end
  end
  -- Ein neuer Timecode beginnt beim Projekt-Offset, sonst verschiebt time_shift alle Events
  local offset = tcd.slot_offset
  if offset == nil and created then offset = tcd.offset or 0 end
  if offset then set_time(tc, "OffsetTCSlot", "Offset TC Slot", offset, rep) end
  return tc
end

-- Der Offset des Timecodes gilt; Reaper-Zeiten werden bei Abweichung verschoben (PROTOCOL.tc_shift)
local function time_shift(tc, tcd, rep)
  local shift = PROTOCOL.tc_shift(tcd.offset, parse_ma_time(get_prop(tc, "OffsetTCSlot")))
  if shift == 0 then return 0 end
  rep.warn(string.format("Offset TC Slot weicht von Reaper ab, Events um %s verschoben", ma_time(math.abs(shift))))
  return shift
end

local function id_set(list)
  local set = {}
  for _, id in ipairs(list or {}) do set[id] = true end
  return set
end

-- Main-Sequenz: Cues, Track-Job und was Reaper davon erfährt ({unfollowed, deleted, drifted})
local function plan_main(mn, ctx)
  local doc = ctx.doc
  local seq, created = get_sequence(mn.seq, ctx.rep)
  if not seq then return nil end
  local old = claim_object(seq, mn.name, nil, ctx.tag, doc.project, doc.force_names or created, ctx.rep)
  local markers = mn.markers or {}
  local r = sync_main_cues(seq, markers, id_set(doc.drop_follow), id_set(doc.force_times), ctx.rep)
  local events = {}
  for i, m in ipairs(markers) do events[i] = { t = ctx.at(m.t), trigger = mn.trigger, on = true, dest = r.cues[i] } end
  local job = { track = ensure_track(ctx, seq, old), events = events, label = seq.name }
  return job, { unfollowed = next(r.unfollowed) and r.unfollowed or nil, deleted = r.deleted, drifted = r.drifted }
end

---------------------------------------------------------------------------
-- Bump-Actions (PROTOCOL: Bump-Actions). Gemessen in onPC 2.5.1.1: Get("Token") liefert eine Zahl,
-- Get("Token", Enums.Roles.Display) den Namen. Status ist "On"/"Off" bei Tokens mit Status (Temp, Flash, Swap,
-- Black), sonst nil. CueDestination ist der Ziel-Cue. Ändert man in MA den Token, folgt der Name des Events, und
-- Status passt sich an (aus "Temp(Release)" wird mit Token Go+ ein Go+ ohne Status).
---------------------------------------------------------------------------

local function token_name(e)
  local ok, v = pcall(function() return e:Get("Token", Enums.Roles.Display) end)
  return ok and v ~= nil and tostring(v) or ""
end

-- Ziel-Cue zählt nur bei Triggern mit Cue und bei Tokens, die Reaper nicht kennt
local function event_action(e)
  local token = PROTOCOL.token_of_ma(token_name(e))
  local t = PROTOCOL.TRIGGER[token]
  local cue
  if not t or t.cue then
    local dest = get_prop(e, "CueDestination")
    if dest and type(dest) ~= "string" then cue = cue_no(dest) end
  end
  return PROTOCOL.action(token, get_prop(e, "Status") ~= "Off", cue)
end

-- {b = zuletzt geschriebene Actions | nil, ev = {[Action] = {ms im Timecode, ...}}}. Ein Event ohne Token (z. B. "Swop"
-- aus Plugin-Versionen vor 4.10.0, MA setzt ihn nicht) fehlt: es gibt nichts zu schützen.
local function bump_report(track)
  local ev = {}
  for _, e in ipairs(cmd_events(track)) do
    local a = event_action(e)
    if a ~= "" then
      local list = ev[a] or {}
      list[#list + 1] = milli(tonumber(e.time) or parse_ma_time(e.time))
      ev[a] = list
    end
  end
  return { b = acts_in(get_prop(track, "Note")), ev = ev }
end

local function find_cue(seq, no)
  for _, c in ipairs(children_of(seq, "Cue")) do
    if cue_no(c) and milli(cue_no(c)) == milli(no) then return c end
  end
  return nil
end

-- Ein Bump: die Events aus Reaper. Eine in MA geänderte Action (PROTOCOL.action_state "drift") bleibt stehen, außer
-- ctx.force_bumps[Rolle]: Events mit Gegenstück in MA behalten dessen Action, neue bekommen die häufigste geänderte.
-- In die Track-Notiz kommt je Rolle die zuletzt aus Reaper geschriebene Action; bei "drift" bleibt die alte.
local function plan_bump(b, ctx)
  local seq, created = get_sequence(b.seq, ctx.rep)
  if not seq then return nil end
  local old = claim_object(seq, b.name, LEGACY.bump_name(b), ctx.tag, ctx.doc.project, ctx.doc.force_names or created, ctx.rep)
  local ev = b.ev or {}
  local before = ctx.by_target[seq:Addr()]
  local facts = before and PROTOCOL.bump_facts(ev, bump_report(before), ctx.shift) or {}
  local acts, drift = {}, {}
  for _, e in ipairs(ev) do
    local role, f = e[4], facts[e[4]]
    if f and PROTOCOL.action_state(f, ctx.force_bumps[role]) == "drift" then
      if not drift[role] then ctx.bumps_drifted = ctx.bumps_drifted + 1 end
      drift[role], acts[role] = f, f.b
    else
      acts[role] = PROTOCOL.ev_action(e)
    end
  end
  local events, cues, missing = {}, {}, {}
  for i, e in ipairs(ev) do
    local f = drift[e[4]]
    local token, on, cue
    if f then token, on, cue = PROTOCOL.parse_action(f.by[i] or f.ma) else token, on, cue = e[2], e[3] == 1, e[5] end
    if token then
      local dest
      if cue then
        dest = cues[cue] or find_cue(seq, cue)
        cues[cue] = dest
        if not dest and not missing[cue] then
          missing[cue] = true
          ctx.rep.warn(string.format("Sequenz %d: Cue %s für %s fehlt", seq.no, PROTOCOL.num_text(cue), token))
        end
      end
      events[#events + 1] = { t = ctx.at(e[1]), trigger = token, on = on, dest = dest }
    end
  end
  return { track = ensure_track(ctx, seq, old, acts), events = events, label = seq.name }
end

-- Stand für Reaper (Nachricht "times", Ergebnis eines Syncs): Cue-Zeiten der Main-Sequenz (PROTOCOL: TIMES) und die
-- Actions der Bump-Tracks des Projekts im Timecode (PROTOCOL: Bump-Actions)
local function facts_reply(seq_no, tc_no, project_id)
  local dp = DataPool()
  local seq = PROTOCOL.pool_no(seq_no) and dp.Sequences[seq_no] or nil
  local r = { seq = seq_no, cues = seq and cue_facts(seq) or {} }
  local tc = PROTOCOL.pool_no(tc_no) and dp.Timecodes[tc_no] or nil
  if not (tc and type(project_id) == "string" and project_id ~= "") then return r end
  r.tc, r.off, r.bumps = tc_no, parse_ma_time(get_prop(tc, "OffsetTCSlot")), {}
  local _, ours = track_index(tc, { id = project_id })
  for _, t in ipairs(ours) do
    local target = get_prop(t, "Target")
    local ok, no = pcall(function() return target.no end)
    if ok and PROTOCOL.pool_no(no) and no ~= seq_no then r.bumps[tostring(no)] = bump_report(t) end
  end
  return r
end

---------------------------------------------------------------------------
-- Executors: Main und Bumps auf einer Page (Aufteilung: PROTOCOL.exec_plan)
-- Gemessen in onPC 2.5.1.1 (Test-Show, Page 99): "Store Page P" legt die Page an. ObjectList("Page P.N") ist leer
-- oder liefert den Executor; Page:Children() liefert nur vorhandene Executors (no = Nummer). Object, Key, Width und
-- Height lassen sich lesen und mit Set setzen. Assign über einen belegten Executor ersetzt das Objekt und behält
-- die Taste. "Delete Page P.N /NC" löst den Executor, die Sequenz bleibt. Height 2 auf 2xx belegt 3xx mit (nach
-- oben), auch wenn dort schon etwas liegt: das prüft das Plugin selbst. Tastenfunktionen: PROTOCOL.ma_token.
---------------------------------------------------------------------------

local function same_value(a, b) return tostring(a) == tostring(b) or (tonumber(a) ~= nil and tonumber(a) == tonumber(b)) end

local function addr_of(o)
  if o == nil then return nil end
  local ok, a = pcall(function() return o:Addr() end)
  return ok and a or nil
end

local function exec_at(page_no, no)
  local ok, list = pcall(ObjectList, string.format("Page %d.%d", page_no, no))
  return ok and type(list) == "table" and list[1] or nil
end

local function exec_object(ex)
  local o = get_prop(ex, "Object")
  return (o ~= nil and type(o) ~= "string") and o or nil
end

-- [Executor-Nummer] = Executor für jedes Feld, das ein Executor belegt (Reihe = no // 100, Spalte = no % 100;
-- Width nach rechts, Height nach oben). Gemessen in onPC 2.5.1.1: Ein vergrößerter Executor bekommt auf den
-- überdeckten Feldern leere Executors ohne Objekt (201 mit Height 2: leerer Executor 301). Leere Executors zählen
-- darum nur dort, wo kein Executor mit Objekt liegt.
local function exec_cells(page)
  local cells, empty = {}, {}
  for _, ex in ipairs(page:Children() or {}) do
    local no = math.tointeger(tonumber(ex.no))
    if no and exec_object(ex) then
      local w = math.max(1, math.tointeger(tonumber(get_prop(ex, "Width")) or 1) or 1)
      local h = math.max(1, math.tointeger(tonumber(get_prop(ex, "Height")) or 1) or 1)
      for dy = 0, h - 1 do for dx = 0, w - 1 do cells[no + dy * 100 + dx] = ex end end
    elseif no then
      empty[no] = ex
    end
  end
  for no, ex in pairs(empty) do cells[no] = cells[no] or ex end
  return cells
end

-- nil = frei; "ours" = Executor mit einer Sequenz dieses Projekts; "foreign" = alles andere (auch ein Executor ohne Objekt)
local function cell_owner(ex, project)
  if not ex then return nil end
  local o = exec_object(ex)
  local ow = o and owner_of(o)
  if ow and ow.id == project.id then return "ours" end
  return "foreign"
end

-- Set mit Prüfung; im Netzwerk kann MA den Besitz kurz verweigern (retry_each)
local function set_exec(ex, key, value, where, rep)
  local why
  local failed = retry_each({ ex }, function()
    local ok, e = pcall(function() ex:Set(key, value) end)
    why = not ok and tostring(e) or nil
    return same_value(get_prop(ex, key), value)
  end)
  if #failed == 0 then return true end
  rep.warn(string.format("Executor %s: %s %s ließ sich nicht setzen (MA meldet %s%s)", where, key, tostring(value),
    tostring(get_prop(ex, key)), why and (", " .. why) or ""))
  return false
end

local function place_sequence(page_no, no, seq, rep)
  local ex = exec_at(page_no, no)
  if ex and addr_of(exec_object(ex)) == addr_of(seq) then return ex end
  pcall(Cmd, string.format("Assign Sequence %d At Page %d.%d", seq.no, page_no, no))
  ex = exec_at(page_no, no)
  if ex and addr_of(exec_object(ex)) == addr_of(seq) then return ex end
  rep.warn(string.format("Sequenz %d ließ sich nicht auf Executor %d.%d legen", seq.no, page_no, no))
  return nil
end

-- Legt Main und Bumps auf die Page. Fremde Executors bleiben unangetastet (Hinweis). Executors dieses Projekts,
-- die im verwalteten Bereich (plan.managed) nicht mehr gebraucht werden, werden gelöst.
-- Rückgabe: {page=, main=no|nil, bumps=n, first=, last=, skipped=n, released=n} oder nil
-- Page nach dem Projekt benennen, wenn darauf nur Sequenzen dieses Projekts liegen und sie noch den Namen von MA
-- ("Page 23") oder den früheren Projektnamen (earlier) trägt, oder mit force (doc.force_names). Eine geteilte Page
-- und ein Name von Hand bleiben.
local function name_page(page, page_no, project, earlier, force, done, rep)
  if not (done.main or done.bumps > 0) then return end
  for _, ex in ipairs(page:Children() or {}) do
    if exec_object(ex) and cell_owner(ex, project) == "foreign" then return end
  end
  local name, cur = PROTOCOL.ma_name(project.name), tostring(page.name or "")
  if name == "" or cur == name then return end
  local was = earlier and PROTOCOL.ma_name(earlier) == cur
  if not (force or was or cur == "" or cur:match("^Page %d+$")) then return end
  pcall(Cmd, string.format('Label Page %d "%s"', page_no, name))
  if page.name ~= name then rep.warn(string.format('Page %d ließ sich nicht "%s" nennen', page_no, name)) end
end

local function assign_executors(doc, earlier, rep)
  local plan, project = PROTOCOL.exec_plan(doc, doc.exec), doc.project
  local page_no = plan.page
  local pages, seqs = DataPool().Pages, DataPool().Sequences
  if not pages[page_no] then pcall(Cmd, string.format("Store Page %d", page_no)) end
  local page = pages[page_no]
  if not page then rep.warn(string.format("Page %d ließ sich nicht anlegen", page_no)); return nil end

  local cells = exec_cells(page)
  local done = { page = page_no, bumps = 0, skipped = 0, released = 0 }
  local wanted = {}
  local function blocked(no, what)
    if cell_owner(cells[no], project) ~= "foreign" then return false end
    local name = tostring(cells[no].name or "")
    rep.warn(string.format("Executor %d.%d ist belegt%s - %s nicht zugewiesen", page_no, no,
      name ~= "" and (' ("' .. name .. '")') or "", what))
    done.skipped = done.skipped + 1
    return true
  end

  local main_seq = plan.main and seqs[doc.main.seq]
  if main_seq and not blocked(plan.main, "Main") then
    local ex = place_sequence(page_no, plan.main, main_seq, rep)
    if ex then
      wanted[plan.main], done.main = true, plan.main
      local height = PROTOCOL.MAIN_HEIGHT
      if cell_owner(cells[plan.main_top], project) == "foreign" then
        height = 1
        rep.warn(string.format("Executor %d.%d ist belegt - Main nur einfach hoch", page_no, plan.main_top))
      end
      if not same_value(get_prop(ex, "Height"), height) then set_exec(ex, "Height", height, page_no .. "." .. plan.main, rep) end
    end
  end
  for _, pb in ipairs(plan.bumps) do
    local s = seqs[pb.bump.seq]
    if s then
      local key = pb.bump.key and PROTOCOL.ma_token(pb.bump.key)
      if not pb.no then
        rep.warn(string.format('Kein Executor mehr frei in der Reihe 1xx - Bump "%s" nicht zugewiesen', tostring(s.name)))
        done.skipped = done.skipped + 1
      elseif not blocked(pb.no, string.format('Bump "%s"', tostring(s.name))) then
        local ex = place_sequence(page_no, pb.no, s, rep)
        if ex then
          wanted[pb.no] = true
          done.bumps, done.first, done.last = done.bumps + 1, done.first or pb.no, pb.no
          if key and not same_value(get_prop(ex, "Key"), key) then set_exec(ex, "Key", key, page_no .. "." .. pb.no, rep) end
        end
      end
    end
  end

  local release = {}
  for _, ex in ipairs(page:Children() or {}) do
    local no = math.tointeger(tonumber(ex.no))
    if no and plan.managed(no) and not wanted[no] and cell_owner(ex, project) == "ours" then release[#release + 1] = no end
  end
  for _, no in ipairs(release) do
    pcall(Cmd, string.format("Delete Page %d.%d /NC", page_no, no))
    if cell_owner(exec_at(page_no, no), project) == "ours" then
      rep.warn(string.format("Executor %d.%d ließ sich nicht lösen", page_no, no))
    else
      done.released = done.released + 1
    end
  end
  name_page(page, page_no, project, earlier, doc.force_names, done, rep)
  return done
end

local function exec_text(d)
  local parts = {}
  if d.main then parts[#parts + 1] = "Main " .. d.main end
  if d.bumps > 0 then
    parts[#parts + 1] = d.bumps == 1 and ("1 Bump auf " .. d.first) or string.format("%d Bumps %d-%d", d.bumps, d.first, d.last)
  end
  if d.released > 0 then parts[#parts + 1] = d.released .. " gelöst" end
  if d.skipped > 0 then parts[#parts + 1] = d.skipped .. " belegt" end
  return string.format("Page %d: %s", d.page, #parts > 0 and table.concat(parts, ", ") or "nichts zugewiesen")
end

local function apply(doc)
  local bad = PROTOCOL.check_doc(doc)
  if bad then return { ok = false, msg = bad } end
  if not doc.takeover then
    local conflicts = find_conflicts(doc)
    if #conflicts > 0 then
      local c = conflicts[1]
      local who = c.owner and ('gehört zu "' .. c.owner .. '"') or "gehört noch keinem Projekt und hat Inhalt"
      return { ok = false, conflict = true, conflicts = conflicts,
        msg = string.format('%s %d "%s" %s - nichts geändert', c.kind, c.no, c.name, who) }
    end
  end

  local rep = new_report()
  local tcd = doc.tc
  -- Projektname beim letzten Sync, aus der Besitz-Notiz des Timecodes (vor prepare_timecode, das sie neu schreibt)
  local tc_before = DataPool().Timecodes[tcd.no]
  local was = tc_before and owner_of(tc_before)
  local earlier = was and was.id == doc.project.id and was.project or nil
  local tc = prepare_timecode(tcd, doc.project, doc.force_names, rep)
  if not tc then return { ok = false, msg = string.format("Timecode %d konnte nicht angelegt werden", tcd.no) } end
  local shift = time_shift(tc, tcd, rep)
  local by_target, ours = track_index(tc, doc.project)
  -- Stand für Sequenzen und Tracks: at = Zeit aus Reaper → Zeit im Timecode, by_target = Track je Sequenz-Adresse,
  -- touched = befüllte Tracks, filled/added = Zahl vorhandener/neuer Tracks, group = TrackGroup für neue (new_track)
  local ctx = { doc = doc, rep = rep, tc = tc, tag = PROTOCOL.ma_name(doc.tag), shift = shift,
    at = function(t) return math.max(0, t + shift) end, by_target = by_target, touched = {}, filled = 0, added = 0,
    group = nil, force_bumps = id_set(doc.force_bumps), bumps_drifted = 0 }

  local jobs, main = {}, nil
  if doc.main then
    local job
    job, main = plan_main(doc.main, ctx)
    jobs[#jobs + 1] = job
  end
  local bumps, on_main = PROTOCOL.bumps_of(doc)
  for _, b in ipairs(on_main) do
    rep.warn(string.format("Sequenz %d ist die Main-Sequenz und kann nicht zusätzlich als Bump dienen", b.seq))
  end
  for _, b in ipairs(bumps) do jobs[#jobs + 1] = plan_bump(b, ctx) end

  write_jobs(jobs, ctx.added > 0, rep)
  local execs = doc.exec and assign_executors(doc, earlier, rep)

  -- der Track selbst bleibt stehen
  for _, t in ipairs(ours) do
    if not ctx.touched[t:Addr()] and count_events(t) > 0 then clear_cmd_events(t) end
  end

  local result = { ok = true, warnings = rep.warnings, lists_changed = rep.lists_changed or nil }
  result.times = facts_reply(doc.main and doc.main.seq, tcd.no, doc.project.id)
  if main then result.unfollowed = main.unfollowed end
  local expected, written = 0, 0
  for _, j in ipairs(jobs) do expected, written = expected + #j.events, written + count_events(j.track) end
  if written ~= expected then
    result.ok, result.msg = false, string.format("%d von %d Events im Timecode", written, expected)
    return result
  end
  local slot, offset = slot_label(get_prop(tc, "TCSlot")), tostring(get_prop(tc, "OffsetTCSlot"))
  local msg = { string.format('Timecode %d "%s": %d Events, %d Tracks befüllt, %d neu', tcd.no, tc.name, written, ctx.filled, ctx.added) }
  if #rep.named > 0 then msg[#msg + 1] = "benannt: " .. table.concat(rep.named, ", ") end
  if main and #main.deleted > 0 then msg[#msg + 1] = "Follow-Cue gelöscht: " .. table.concat(main.deleted, ", ") end
  if main and main.drifted > 0 then
    msg[#msg + 1] = string.format("%d Cue%s in MA geändert, nicht überschrieben", main.drifted, main.drifted == 1 and "" or "s")
  end
  if ctx.bumps_drifted > 0 then
    msg[#msg + 1] = string.format("%d Bump-Action%s in MA geändert, nicht überschrieben", ctx.bumps_drifted,
      ctx.bumps_drifted == 1 and "" or "s")
  end
  if rep.tagged > 0 then msg[#msg + 1] = string.format('Tag "%s" an %d Sequenz%s', ctx.tag, rep.tagged, rep.tagged == 1 and "" or "en") end
  if tcd.slot or tcd.slot_offset then msg[#msg + 1] = string.format("%s, Offset %s", slot, offset) end
  if execs then msg[#msg + 1] = exec_text(execs) end
  result.msg = table.concat(msg, "; ")
  return result
end

---------------------------------------------------------------------------
-- UDP-Server
---------------------------------------------------------------------------

local server = { running = false, sock = nil, done = {}, done_order = {}, rebind = false, bound = nil,
  last_client = nil, inbox = PROTOCOL.assembler(), bucket = nil, session = nil }

local function session()
  if not server.session or server.session.key ~= CFG.KEY then
    server.session = PROTOCOL.session(CFG.KEY, tostring(server) .. tostring(myHandle))
  end
  return server.session
end

local function send(ip, port, msg, peer)
  local st = session()
  for _, m in ipairs(PROTOCOL.split(st, json, msg, peer)) do server.sock:sendto(PROTOCOL.pack(st, json, m, peer), ip, port) end
end

local function sync_allowed()
  local t = Time()
  local b = server.bucket
  if not b then b = { tokens = SYNC_BURST, at = t }; server.bucket = b end
  b.tokens = math.min(SYNC_BURST, b.tokens + (t - b.at) * SYNC_PER_S)
  b.at = t
  if b.tokens < 1 then return false end
  b.tokens = b.tokens - 1
  return true
end

local function show_name()
  local ok, n = pcall(function() return Root().ManetSocket.Showfile end)
  if ok and n then return n end
  ok, n = pcall(function() return ShowData().name end)
  return ok and n or "?"
end

-- Eine Seite der Liste what (PROTOCOL.LISTS); eine unbekannte Liste ist leer
local function list_page(what, from)
  local list = PROTOCOL.LIST[what]
  local pool = list and DataPool()[list.pool]
  local all = {}
  if not pool then return { t = "list", what = what, from = from, items = {} } end
  for _, o in ipairs(pool:Children()) do
    local ok, no, name = pcall(function() return o.no, o.name end)
    if ok and no then all[#all + 1] = { no, name, o } end
  end
  table.sort(all, function(a, b) return a[1] < b[1] end)
  -- Die Größe ist geschätzt: eine Seite passt meist in ein Paket, sonst teilt send() sie
  local items, size, i = {}, 0, from + 1
  while i <= #all and size < PROTOCOL.MAX_DGRAM * 0.7 do
    local o = owner_of(all[i][3])
    items[#items + 1] = PROTOCOL.list_item(all[i][1], all[i][2], o)
    size = size + #tostring(all[i][2]) + (o and 60 or 12)
    i = i + 1
  end
  return { t = "list", what = what, from = from, items = items, next = (i <= #all) and (i - 1) or nil }
end

-- Cue-Zeiten und Bump-Actions für die Anzeige in Reaper (nur lesen, facts_reply)
local function times_reply(msg)
  local r = facts_reply(math.tointeger(tonumber(msg.seq)), math.tointeger(tonumber(msg.tc)), msg.pid)
  r.t, r.id = "times", msg.id
  return r
end

local function on_sync(msg, ip, port, peer)
  local id = tostring(msg.id)
  if server.done[id] then send(ip, port, server.done[id], peer); return end
  if not sync_allowed() then return end
  local ok, r = pcall(apply, msg.doc)
  local res = ok and r or { ok = false, msg = "Fehler: " .. tostring(r) }
  res.t, res.id = "result", id
  server.done[id] = res
  server.done_order[#server.done_order + 1] = id
  if #server.done_order > DONE_KEEP then server.done[table.remove(server.done_order, 1)] = nil end
  send(ip, port, res, peer)
  if res.ok then log("%s", res.msg) else err("%s", tostring(res.msg)) end
  for _, w in ipairs(res.warnings or {}) do log("Hinweis: %s", w) end
end

local function handle(data, ip, port)
  if CFG.ALLOW_IP ~= "" and ip ~= CFG.ALLOW_IP then return end
  local st = session()
  local msg, why, hint = PROTOCOL.unpack(st, json, data)
  if not msg then
    -- Auf ein hello ohne passenden Schlüssel antwortet MA mit einem Hinweis (ohne Signatur, nur zur Anzeige).
    -- Alles andere ohne gültigen Schlüssel wird still verworfen.
    local reason = hint and hint.t == "hello" and PROTOCOL.AUTH_REASON[why]
    if reason then server.sock:sendto(json.encode({ t = "auth", reason = reason }), ip, port) end
    return
  end
  local peer = type(msg.s) == "string" and msg.s or nil
  server.last_client = { ip = ip, port = port, time = Time(), sid = peer }
  if msg.t == "part" then
    msg = server.inbox:add(json, msg, Time(), { ip = ip, port = port, peer = peer })
    if not msg then return end
  end
  if msg.t == "hello" then
    send(ip, port, { t = "hello", v = PROTOCOL.VERSION, show = show_name(), ma = ma_version() or "?", plugin = VERSION }, peer)
  elseif msg.t == "list" then
    send(ip, port, list_page(msg.what, math.max(0, math.floor(tonumber(msg.from) or 0))), peer)
  elseif msg.t == "sync" then
    on_sync(msg, ip, port, peer)
  elseif msg.t == "times" then
    send(ip, port, times_reply(msg), peer)
  end
end

local function step()
  for _ = 1, STEP_PACKETS do
    local data, ip, port = server.sock:receivefrom(PROTOCOL.RECV_SIZE)
    if not data then break end
    local ok, e = pcall(handle, data, ip, port)
    if not ok then err("%s", tostring(e)) end
  end
  server.inbox:stale(Time(), PART_ASK_AFTER, function(id, parts, from)
    send(from.ip, from.port, { t = "missing", id = id, parts = parts }, from.peer)
  end)
end

---------------------------------------------------------------------------
-- Einstellungen (in der Show, damit sie mit der Show reisen) und Socket
---------------------------------------------------------------------------

local VAR_PREFIX = "ReaperSync_"

local function valid_ip(s) return type(s) == "string" and s:match("^(%d+)%.(%d+)%.(%d+)%.(%d+)$") ~= nil end
local function trim(s) return (tostring(s or ""):gsub("^%s+", ""):gsub("%s+$", "")) end

-- Jede Einstellung: Show-Variable, Prüfung (Text → Wert oder nil, Fehlermeldung) und ihr Feld in beiden Dialogen.
-- Gilt für Show-Variablen und Dialog-Eingaben gleich. iface: das Feld startet leer, leer = die IP aus der
-- Interface-Liste des Dialogs.
local SETTINGS = {
  { cfg = "BIND_IP", var = "BindIP", iface = true, parse = function(v)
      v = trim(v):gsub("%s", "")
      if valid_ip(v) then return v end
      return nil, "Ungültige eigene IP: " .. v
    end,
    label = "Eigene IP (optional)", filter = "0123456789.", max = 15, vk = "IP4Prefix", empty = "überschreibt die Auswahl" },
  { cfg = "PORT", var = "Port", parse = function(v)
      local n = tonumber(trim(v))
      if n and n >= 1 and n <= 65535 and n == math.floor(n) then return math.floor(n) end
      return nil, "Ungültiger Port: " .. trim(v)
    end,
    label = "Port", filter = "0123456789", max = 5, vk = "NumericInput" },
  { cfg = "ALLOW_IP", var = "AllowIP", parse = function(v)
      v = trim(v):gsub("%s", "")
      if v == "" or valid_ip(v) then return v end
      return nil, "Ungültige Reaper-IP: " .. v
    end,
    label = "Nur von Reaper-IP", filter = "0123456789.", max = 15, vk = "IP4Prefix", empty = "alle zulassen" },
  { cfg = "KEY", var = "Key", parse = function(v)
      v = trim(v)
      local problem = PROTOCOL.key_problem(v)
      if problem then return nil, problem end
      return v
    end,
    label = "Schlüssel", max = PROTOCOL.KEY_MAX, empty = string.format("leer = ohne Schlüssel (mind. %d Zeichen)", PROTOCOL.KEY_MIN) },
}

local function load_settings()
  local ok, vars = pcall(GlobalVars)
  if not ok or not vars then return end
  for _, st in ipairs(SETTINGS) do
    local o, raw = pcall(GetVar, vars, VAR_PREFIX .. st.var)
    if o and raw ~= nil then
      local v, problem = st.parse(raw)
      if v ~= nil then CFG[st.cfg] = v else err("Show-Variable %s%s: %s", VAR_PREFIX, st.var, problem) end
    end
  end
end

local function save_settings()
  local ok, vars = pcall(GlobalVars)
  local failed = {}
  for _, st in ipairs(SETTINGS) do
    if not (ok and vars and pcall(SetVar, vars, VAR_PREFIX .. st.var, tostring(CFG[st.cfg]))) then failed[#failed + 1] = st.var end
  end
  if #failed > 0 then err("Nicht in der Show gespeichert: %s", table.concat(failed, ", ")) end
end

-- IPv4 erzwingen: LuaSocket 3 bindet "*" sonst als IPv6 (siehe reaper/ma3ts/net.lua)
local function new_udp() return socket.udp4 and socket.udp4() or socket.udp() end

local function local_interfaces()
  local list, seen = {}, {}
  local function add(ip, label)
    if valid_ip(ip) and not seen[ip] then seen[ip] = true; list[#list + 1] = { ip = ip, label = label } end
  end
  add("0.0.0.0", "Alle Interfaces")
  local okh, host = pcall(socket.dns.gethostname)
  if okh and host then
    local oka, infos = pcall(socket.dns.getaddrinfo, host)
    if oka and type(infos) == "table" then
      for _, a in ipairs(infos) do if a.family == "inet" and a.addr ~= "127.0.0.1" then add(a.addr, "Netzwerk") end end
    end
  end
  pcall(function()
    local u = new_udp()
    u:setpeername("192.0.2.1", 9) -- nur Routing-Abfrage, es wird nichts gesendet
    local ip = u:getsockname()
    u:close()
    add(ip, "Netzwerk (Standardroute)")
  end)
  add("127.0.0.1", "Nur dieser Rechner")
  if not seen[CFG.BIND_IP] then add(CFG.BIND_IP, "gespeichert, nicht gefunden") end
  return list
end

-- Socket auch global merken: Wird das Plugin bei laufendem Server neu importiert, endet die alte
-- Instanz, ohne ihren Socket zu schließen, und der Port bliebe bis zum Neustart belegt.
local GLOBAL_SOCK = "__ReaperSyncSocket"

-- Jede geladene Instanz zählt eine Generation hoch. Eine laufende Server-Schleife beendet sich,
-- sobald eine neuere Generation geladen wurde oder ihr Plugin-Objekt nicht mehr gültig ist
-- (z. B. nach einem Import über das laufende Plugin). Sonst hält sie den Port, und MA ruft die
-- neue Version nicht auf.
local GLOBAL_GEN = "__ReaperSyncGeneration"
local MY_GEN = (rawget(_G, GLOBAL_GEN) or 0) + 1
rawset(_G, GLOBAL_GEN, MY_GEN)

local function superseded()
  if rawget(_G, GLOBAL_GEN) ~= MY_GEN then return "neuere Plugin-Version geladen" end
  local ok, valid = pcall(IsObjectValid, myHandle)
  if ok and not valid then return "Plugin-Objekt wurde ersetzt" end
  return nil
end

local function bind_socket(ip, port)
  local stale = rawget(_G, GLOBAL_SOCK)
  if stale and stale ~= server.sock then pcall(function() stale:close() end); rawset(_G, GLOBAL_SOCK, nil) end
  local sock = new_udp()
  local ok, e = sock:setsockname(ip, port)
  if not ok then sock:close(); return nil, e end
  sock:settimeout(0)
  rawset(_G, GLOBAL_SOCK, sock)
  return sock
end

local function key_state() return CFG.KEY ~= "" and "an" or "aus" end

local function serve()
  local sock, e = bind_socket(CFG.BIND_IP, CFG.PORT)
  if not sock then
    err("%s:%d nicht verfügbar (%s). Einstellungen: Plugin \"%s\"", CFG.BIND_IP, CFG.PORT, tostring(e), tostring(pluginName))
    return
  end
  server.sock, server.running, server.rebind = sock, true, false
  server.bound = { ip = CFG.BIND_IP, port = CFG.PORT }
  log("Server läuft auf %s:%d (UDP), Schlüssel %s. Einstellungen/Stoppen: Plugin \"%s\"", CFG.BIND_IP, CFG.PORT, key_state(), tostring(pluginName))
  while server.running do
    local why = superseded()
    if why then
      log("Server beendet: %s.", why)
      break
    end
    if server.rebind then
      -- erst schließen: sonst blockiert der alte Socket z. B. denselben Port auf einem anderen Interface
      server.rebind = false
      local old = server.bound
      server.sock:close()
      local ns, ne = bind_socket(CFG.BIND_IP, CFG.PORT)
      if ns then
        server.bound = { ip = CFG.BIND_IP, port = CFG.PORT }
        log("Server neu gebunden auf %s:%d.", CFG.BIND_IP, CFG.PORT)
      else
        err("%s:%d nicht verfügbar (%s) - bleibe auf %s:%d.", CFG.BIND_IP, CFG.PORT, tostring(ne), old.ip, old.port)
        CFG.BIND_IP, CFG.PORT = old.ip, old.port
        save_settings()
        ns = bind_socket(old.ip, old.port)
        if not ns then
          err("%s:%d ist auch nicht mehr frei - Server gestoppt.", old.ip, old.port)
          server.sock, server.running = nil, false
          break
        end
      end
      server.sock = ns
    end
    step()
    coroutine.yield(0.02)
  end
  if server.sock then server.sock:close() end
  server.sock, server.bound = nil, nil
  log("Server gestoppt.")
end

---------------------------------------------------------------------------
-- Reaper fernsteuern (Transport) und passende Macros anlegen
---------------------------------------------------------------------------

-- Argument des Plugins für einen Transport-Befehl: Plugin "ReaperSync" "REAPER PLAYPAUSE"
local REMOTE_ARG = "REAPER"
local function macro_label(t) return "Reaper " .. t.label end

local function send_reaper(arg)
  local t = PROTOCOL.TRANSPORT_BY_NAME[tostring(arg):lower()]
  if not t then
    local names = {}
    for _, x in ipairs(PROTOCOL.TRANSPORT) do names[#names + 1] = x.name:upper() end
    err("Unbekannter Reaper-Befehl %s (%s)", tostring(arg), table.concat(names, ", "))
    return false
  end
  if not (server.running and server.sock) then err("Server läuft nicht - Reaper kann nicht erreicht werden."); return false end
  local c = server.last_client
  if not c or Time() - c.time > PROTOCOL.PEER_TIMEOUT then err("Reaper ist nicht verbunden."); return false end
  send(c.ip, c.port, { t = "transport", cmd = t.name }, c.sid)
  return true
end

-- Legt die Reaper-Macros an bzw. aktualisiert gleichnamige. Meldet das Ergebnis und gibt (ok, Text) zurück.
local function create_macros()
  local pool = DataPool().Macros
  local by_name, used = {}, {}
  for _, m in ipairs(pool:Children() or {}) do
    local ok, no, name = pcall(function() return m.no, m.name end)
    if ok and no then used[no] = true; by_name[name] = m end
  end
  local missing = 0
  for _, t in ipairs(PROTOCOL.TRANSPORT) do if not by_name[macro_label(t)] then missing = missing + 1 end end
  local start = 1
  while missing > 0 do
    local free = true
    for k = 0, missing - 1 do if used[start + k] then free = false; break end end
    if free then break end
    start = start + 1
  end
  local made, updated, failed = {}, {}, {}
  for _, t in ipairs(PROTOCOL.TRANSPORT) do
    local name = macro_label(t)
    local m, why = by_name[name], nil
    if m then
      for i = m:Count(), 1, -1 do pcall(function() m:Delete(i) end) end
      updated[#updated + 1] = m.no
    else
      -- gemessen (onPC 2.5.1.1): Macros:Create meldet keinen Fehler, legt aber nichts an; darum Store
      Cmd(string.format("Store Macro %d /NoConfirm", start))
      m = pool[start]
      if m then made[#made + 1] = start else why = string.format("Store Macro %d legt nichts an", start) end
      start = start + 1
    end
    if m then
      why = select(2, import_xml(m, macro_xml(name, string.format('Plugin "%s" "%s %s"', tostring(pluginName), REMOTE_ARG, t.name:upper()))))
      if m:Count() < 1 then why = why or "Macro bleibt leer" else why = nil end
    end
    if why then failed[#failed + 1] = string.format("%s (%s)", name, why) end
  end
  if #failed > 0 then
    local text = "Macros fehlgeschlagen: " .. table.concat(failed, ", ")
    err("%s", text)
    return false, text
  end
  local parts = {}
  if #made > 0 then parts[#parts + 1] = "angelegt: Macro " .. table.concat(made, ", ") end
  if #updated > 0 then parts[#parts + 1] = "aktualisiert: Macro " .. table.concat(updated, ", ") end
  local text = "Reaper-Macros " .. table.concat(parts, "; ")
  log("%s", text)
  return true, text
end

---------------------------------------------------------------------------
-- Dialog: eigenes MA-Fenster; wo es sich nicht aufbauen lässt, dieselben Felder als MessageBox
---------------------------------------------------------------------------

local function field_value(st) return st.iface and "" or tostring(CFG[st.cfg]) end

local function status_lines()
  local lines = {}
  if server.running and server.bound then
    lines[1] = string.format("Status: läuft auf %s:%d (UDP)", server.bound.ip, server.bound.port)
  else
    lines[1] = "Status: gestoppt"
  end
  local c = server.last_client
  local reaper = c and string.format("Reaper zuletzt: %s vor %d s", c.ip, math.floor(Time() - c.time + 0.5))
    or "Reaper: noch keine Verbindung"
  lines[2] = string.format("%s   ·   Plugin %s   ·   Schlüssel %s", reaper, VERSION, key_state())
  return lines
end

-- Eingaben übernehmen (values[cfg] = Text, Interface-Index). Erst alles prüfen, dann speichern.
-- Gibt (ok, Fehlermeldung) zurück.
local function apply_dialog(values, iface, ifaces)
  local new = {}
  for _, st in ipairs(SETTINGS) do
    local raw = values[st.cfg] or ""
    if st.iface and trim(raw) == "" then raw = iface and ifaces[iface] and ifaces[iface].ip or CFG[st.cfg] end
    local v, problem = st.parse(raw)
    if v == nil then return false, problem end
    new[st.cfg] = v
  end
  for k, v in pairs(new) do CFG[k] = v end
  save_settings()
  return true
end

-- Knöpfe beider Dialoge: {Text, Aktion}
local function dialog_buttons()
  local first = server.running and { { "Übernehmen", "apply" }, { "Server stoppen", "stop" } }
    or { { "Server starten", "apply" }, { "Nur speichern", "save" } }
  first[#first + 1] = { "Reaper-Macros", "macros" }
  first[#first + 1] = { "Schließen", "close" }
  return first
end

-- Ersatz, wo sich das eigene Fenster nicht aufbauen lässt: dieselben Felder als MessageBox.
-- Rückgabe wie custom_dialog: nil | "stop" | "apply" | "save"
local function settings_dialog()
  local ifaces = local_interfaces()
  local values, selected = {}, 1
  for i, it in ipairs(ifaces) do
    values[string.format("%s  (%s)", it.ip, it.label)] = i
    if it.ip == CFG.BIND_IP then selected = i end
  end
  local buttons, commands = dialog_buttons(), {}
  for i, b in ipairs(buttons) do commands[i] = { value = i, name = b[1] } end
  local inputs = {}
  for _, st in ipairs(SETTINGS) do
    inputs[#inputs + 1] = { name = st.label, value = field_value(st), whiteFilter = st.filter, vkPlugin = st.vk, maxTextLength = st.max }
  end
  local lines = status_lines()
  lines[#lines + 1] = ""
  lines[#lines + 1] = "In Reaper als Ziel eintragen: IP dieses Rechners und den Port."
  lines[#lines + 1] = "\"Eigene IP\" überschreibt die Interface-Auswahl."
  local res = MessageBox({
    title = "ReaperSync - Netzwerk", icon = "object_smart", backColor = "Window.Plugins",
    message = table.concat(lines, "\n"), commands = commands,
    selectors = { { name = "Interface", selectedValue = selected, type = 1, values = values } },
    inputs = inputs, autoCloseOnInput = false,
  })
  local action = res and res.success and buttons[res.result] and buttons[res.result][2]
  if action == "stop" then return "stop" end
  if action == "macros" then create_macros() end
  if action ~= "apply" and action ~= "save" then return nil end
  local got = {}
  for _, st in ipairs(SETTINGS) do got[st.cfg] = (res.inputs or {})[st.label] end
  local ok, e = apply_dialog(got, (res.selectors or {}).Interface, ifaces)
  if not ok then
    err("%s - nichts geändert.", e)
    return nil
  end
  return action
end

local UI = { open = false, base = nil, overlay = nil } -- base = eigenes Fenster im ScreenOverlay
local SIGNAL = "ReaperSync_" -- Signalnamen der Knöpfe: SIGNAL .. Aktion

-- Entfernt das eigene Fenster. Nur wenn das nicht geht, das ganze Overlay leeren (sonst bliebe es stehen).
local function close_dialog()
  local base, overlay = UI.base, UI.overlay
  UI.open, UI.base, UI.overlay = false, nil, nil
  if not (base and IsObjectValid(base)) then return end
  pcall(function() overlay:Remove(base:Index()) end)
  if IsObjectValid(base) then pcall(function() overlay:ClearUIChildren() end) end
end

local function fixed_rows(obj, sizes)
  obj.Rows = #sizes
  for i, h in ipairs(sizes) do
    obj[1][i].SizePolicy = "Fixed"
    obj[1][i].Size = h
  end
end

local function ui_label(parent, anchors, text)
  local l = parent:Append("UIObject")
  l.Anchors, l.Text = anchors, text
  l.HasHover = "No"
  l.TextAlignmentH = "Left"
  return l
end

local function line_edit(parent, anchors, st)
  local e = parent:Append("LineEdit")
  e.Anchors, e.Content = anchors, field_value(st)
  e.Filter = st.filter or ""
  e.MaxTextLength = st.max or 0
  e.EmptyText = st.empty or ""
  e.VKPluginName = st.vk or ""
  e.TextAlignmentH = "Left"
  return e
end

-- Öffnet das eigene Fenster und wartet, bis es geschlossen ist. Rückgabe: nil | "stop" | "apply" | "save"
local function custom_dialog()
  local ifaces = local_interfaces()
  local selected = 1
  for i, it in ipairs(ifaces) do if it.ip == CFG.BIND_IP then selected = i end end

  local IF_ROW, FIELD_ROW = 44, 50
  local rows = { 70, 36 }
  for _ = 1, #ifaces do rows[#rows + 1] = IF_ROW end
  for _ = 1, #SETTINGS do rows[#rows + 1] = FIELD_ROW end
  rows[#rows + 1] = 24
  local frame_h = 0
  for _, h in ipairs(rows) do frame_h = frame_h + h end

  local overlay = GetFocusDisplay().ScreenOverlay
  local base = overlay:Append("BaseInput")
  UI.base, UI.overlay = base, overlay
  base.Name = "ReaperSyncDialog"
  base.W, base.H = 720, 50 + frame_h + 70
  base.Columns, base.Rows = 1, 3
  base[1][1].SizePolicy, base[1][1].Size = "Fixed", 50
  base[1][2].SizePolicy, base[1][2].Size = "Fixed", frame_h
  base[1][3].SizePolicy, base[1][3].Size = "Fixed", 70
  base.AutoClose, base.CloseOnEscape = "No", "Yes"

  local tb = base:Append("TitleBar")
  tb.Columns, tb.Rows, tb.Anchors = 2, 1, "0,0"
  tb[2][2].SizePolicy, tb[2][2].Size = "Fixed", 50
  tb.Texture = "corner2"
  local title = tb:Append("TitleButton")
  title.Text, title.Anchors, title.Icon, title.Texture = "ReaperSync  ·  Netzwerk", "0,0", "object_smart", "corner1"
  local close = tb:Append("CloseButton")
  close.Anchors, close.Texture = "1,0", "corner2"

  local fr = base:Append("DialogFrame")
  fr.Anchors = "0,1"
  fr.Columns = 2
  fr[2][1].SizePolicy, fr[2][1].Size = "Fixed", 210
  fr[2][2].SizePolicy = "Stretch"
  fixed_rows(fr, rows)

  local status = ui_label(fr, "0,0,1,0", "")
  ui_label(fr, "0,1,1,1", "Interface")

  local boxes = {}
  for i, it in ipairs(ifaces) do
    local cb = fr:Append("CheckBox")
    cb.Anchors = string.format("0,%d,1,%d", 1 + i, 1 + i)
    cb.Text = string.format("%s      %s", it.ip, it.label)
    cb.TextAlignmentH = "Left"
    cb.State = (i == selected) and 1 or 0
    cb.PluginComponent = myHandle
    cb.Clicked = SIGNAL .. "iface"
    boxes[i] = cb
  end
  local edits = {}
  for k, st in ipairs(SETTINGS) do
    local r = 1 + #ifaces + k
    ui_label(fr, string.format("0,%d", r), st.label)
    edits[st.cfg] = line_edit(fr, string.format("1,%d", r), st)
  end

  local buttons = dialog_buttons()
  local grid = base:Append("UILayoutGrid")
  grid.Anchors, grid.Columns, grid.Rows = "0,2", #buttons, 1
  for col, bt in ipairs(buttons) do
    local b = grid:Append("Button")
    b.Anchors, b.Text, b.Font = string.format("%d,0", col - 1), bt[1], "Regular20"
    b.HasHover, b.TextAlignmentH = "Yes", "Centre"
    b.PluginComponent = myHandle
    b.Clicked = SIGNAL .. bt[2]
  end

  local action, done, errmsg, info = nil, false, nil, nil
  local function finish(a) action, done = a, true end
  local function try_apply(kind)
    local values = {}
    for key, e in pairs(edits) do values[key] = e.Content end
    local ok, e = apply_dialog(values, selected, ifaces)
    if ok then finish(kind) else errmsg = e end
  end
  -- MA ruft die Knöpfe über ihren Signalnamen in signalTable auf
  local handlers = {
    iface = function(caller)
      for i, cb in ipairs(boxes) do
        if cb == caller then selected = i end
        cb.State = (cb == caller) and 1 or 0
      end
    end,
    apply = function() try_apply("apply") end,
    save = function() try_apply("save") end,
    stop = function() finish("stop") end,
    close = function() finish(nil) end,
    macros = function()
      local ok, text = create_macros()
      if ok then info, errmsg = text, nil else errmsg = text end
    end,
  }
  for name, fn in pairs(handlers) do signalTable[SIGNAL .. name] = fn end

  local function refresh()
    local lines = status_lines()
    if errmsg then lines[1] = "Fehler: " .. errmsg elseif info then lines[1] = info end
    status.Text = table.concat(lines, "\n")
  end

  UI.open = true
  local t = 0
  while not done do
    if not IsObjectValid(base) then break end -- Schließen-Kreuz oder Escape
    if t % 5 == 0 then refresh() end
    t = t + 1
    coroutine.yield(0.1)
  end
  close_dialog()
  return action
end

local function Main(display, arg)
  arg = arg and arg:upper():gsub("^%s+", ""):gsub("%s+$", "") or ""
  if not socket_ok or not json_ok then
    err("LuaSocket/JSON nicht verfügbar - diese MA-Version wird nicht unterstützt.")
    return
  end
  load_settings()
  if arg == "STOP" then
    if server.running then server.running = false else log("Server läuft nicht.") end
    return
  end
  local rcmd = arg:match("^" .. REMOTE_ARG .. "%s+(%u+)$")
  if rcmd then send_reaper(rcmd); return end
  if arg == "MACROS" then create_macros(); return end
  if arg == "START" then
    if server.running then log("Server läuft bereits auf %s:%d.", server.bound.ip, server.bound.port) else serve() end
    return
  end
  if UI.open then log("Der Dialog ist bereits offen."); return end
  local okd, action = pcall(custom_dialog)
  if not okd then
    close_dialog()
    action = settings_dialog()
  end
  if action == "save" then
    log("Gespeichert: %s:%d%s", CFG.BIND_IP, CFG.PORT, CFG.ALLOW_IP ~= "" and (" (nur von " .. CFG.ALLOW_IP .. ")") or "")
  elseif action == "stop" then
    server.running = false
  elseif action == "apply" then
    if server.running then
      if server.bound.ip ~= CFG.BIND_IP or server.bound.port ~= CFG.PORT then server.rebind = true
      else log("Server läuft unverändert auf %s:%d.", CFG.BIND_IP, CFG.PORT) end
    else
      serve()
    end
  end
end

-- Test-Hook (tests/), in MA immer nil. Nur, was die Tests brauchen: apply (ein Sync ohne Netz), Main (so ruft MA das
-- Plugin auf), local_interfaces (Interface-Liste der Dialoge) und times_reply (Antwort auf die Abfrage "times").
if REAPERSYNC_TEST then
  REAPERSYNC_TEST.apply, REAPERSYNC_TEST.Main, REAPERSYNC_TEST.local_interfaces = apply, Main, local_interfaces
  REAPERSYNC_TEST.times_reply = times_reply
end

return Main
