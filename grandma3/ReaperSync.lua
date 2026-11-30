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
--   * Bumps: pro Sequenz ein Track mit den Trigger-Events (Temp/Flash/Swop mit Release).
-- Vorhandene Tracks (egal in welcher TrackGroup) werden befüllt, alles andere im Timecode bleibt unverändert.

local pluginName, componentName, signalTable, myHandle = select(1, ...)

local VERSION = "4.6.1"

-- Einstellungen des Servers; in der Show gespeichert (Show-Variablen ReaperSync_*, siehe SETTINGS)
local CFG = {
  PORT = 9300,
  BIND_IP = "0.0.0.0",
  ALLOW_IP = "", -- leer = alle
  KEY = "",      -- leer = ohne Schlüssel
}

local GROUP_NAME = "Reaper"            -- TrackGroup für neue Tracks
local CUE_PREFIX = "RS:"               -- Cue-Notiz "RS:<Marker-ID>"
local LEGACY_TRACK_NOTE = "ReaperSync" -- Track-Notiz von Versionen vor 3.0
local SYNC_BURST, SYNC_PER_S = 5, 1    -- höchstens 5 Syncs am Stück, danach einer pro Sekunde
local DONE_KEEP = 20                   -- so viele Ergebnisse für Wiederholungen aufheben

local socket_ok, socket = pcall(require, "socket")
local json_ok, json = pcall(require, "json")

-- BEGIN ma3ts/protocol.lua (tools/embed_shared.lua schreibt diesen Abschnitt; nur reaper/ma3ts/protocol.lua ändern)
local PROTOCOL = (function()
-- ma3ts/protocol.lua
-- Das Protokoll zwischen dem Reaper-Script und dem grandMA3-Plugin "ReaperSync" (reines Lua 5.3+).
-- Eine Quelle für beide Seiten: Das Plugin enthält diese Datei unverändert (tools/embed_shared.lua),
-- tests/protocol_test.lua prüft die Kopie.
--
-- Nachrichten sind JSON-Tabellen mit Feld t. Eine Nachricht über MAX_DGRAM Bytes geht in Teilen
-- {t="part", id, i, n, d}; der Empfänger setzt sie mit assembler() wieder zusammen.
--
-- Mit Schlüssel ist jedes Paket "RS1 <HMAC-SHA256 als Hex> <JSON>", im JSON zusätzlich
-- s = Sitzung des Absenders, c = Zähler des Absenders, p = Sitzung des Empfängers:
--   * Ohne den Schlüssel lässt sich kein gültiges Paket bauen.
--   * Jeder Zähler gilt nur einmal (Fenster von WINDOW Paketen, auch bei vertauschter Reihenfolge).
--   * p bindet ein Paket an die aktuelle Sitzung des Empfängers: Nach einem Neustart sind alte Pakete wertlos.
-- Ohne Schlüssel (key = "") ist jedes Paket reines JSON.

local M = {}

M.VERSION = 6

-- LuaSocket liest ohne Größenangabe nur 8192 Bytes, macOS sendet höchstens 9216 Bytes je Paket (gemessen)
M.MAX_DGRAM = 8000

-- Trigger, die grandMA3 im Timecode als Token kennt.
-- release: Note-Ende erzeugt ein Release (Taste loslassen). cue: braucht eine Ziel-Cue-Nummer.
M.TRIGGERS = {
  { name = "Top" }, { name = "Go+" }, { name = "Goto", cue = true },
  { name = "Temp", release = true }, { name = "Flash", release = true }, { name = "Swop", release = true },
  { name = "On" }, { name = "Off" }, { name = "Toggle" },
}
M.TRIGGER = {}
for _, t in ipairs(M.TRIGGERS) do M.TRIGGER[t.name] = t end
M.MAIN_TRIGGERS = { "Go+", "Goto" } -- [1] ist der Standard
M.MAIN_TRIGGER = {}
for _, t in ipairs(M.MAIN_TRIGGERS) do M.MAIN_TRIGGER[t] = true end

-- TC-Slot des Timecodes in MA
M.SLOTS = { "internal", "selected" }
for i = 1, 16 do M.SLOTS[#M.SLOTS + 1] = tostring(i) end
M.SLOT = {}
for _, s in ipairs(M.SLOTS) do M.SLOT[s] = true end

-- Executors auf einer Page: Main auf 2xx, zwei hoch (belegt 3xx mit), Bumps ab 1xx in der Reihenfolge des Dokuments.
-- Ein Wing hat 15 Spalten (Wing 1: 101/201, Wing 2: 116/216 ...), eine Reihe 90 (MA: 101-190).
M.MAX_PAGE, M.WINGS, M.WING_COLUMNS, M.ROW_COLUMNS = 9999, 6, 15, 90

-- {main=2xx, main_top=3xx, bumps={1xx | false, ...}}; false = kein Platz mehr in der Reihe
function M.exec_layout(wing, n_bumps)
  local col = (wing - 1) * M.WING_COLUMNS + 1
  local bumps = {}
  for i = 1, n_bumps do
    local c = col + i - 1
    bumps[i] = c <= M.ROW_COLUMNS and (100 + c) or false
  end
  return { main = 200 + col, main_top = 300 + col, bumps = bumps }
end

-- Cue-Zeiten (Fade, Delay) eines Main-Cues. MA meldet je Zeit In und Out: {i=, o=}, jeweils Sekunden, "CueTiming"
-- (Out folgt In) oder der Name eines Timing-Masters. Das Plugin merkt sich in der Cue-Notiz den zuletzt geschriebenen
-- Wert (base). Daraus erkennen beide Seiten gleich, wer eine Zeit geändert hat.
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

-- Transport-Befehle aus den MA-Macros an Reaper
M.TRANSPORT = { "playpause", "forward", "back" }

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
    if st.npeers >= 32 then st.peers, st.npeers = {}, 0 end
    pr = { max = 0, seen = {} }
    st.peers[s], st.npeers = pr, st.npeers + 1
  end
  if c <= pr.max - M.WINDOW or pr.seen[c] then return nil, "replay" end
  pr.seen[c] = true
  if c > pr.max then
    pr.max = c
    if c % 128 == 0 then for k in pairs(pr.seen) do if k <= c - M.WINDOW then pr.seen[k] = nil end end end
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
-- Sync-Dokument (Aufbau: ma3ts/core.lua make_doc). Das Plugin prüft es vor jeder Änderung,
-- Reaper vor dem Senden. nil oder Fehlermeldung.
---------------------------------------------------------------------------

local function pool_no(v) return type(v) == "number" and v == math.floor(v) and v >= 1 and v <= M.MAX_POOL end
local function time_ok(t) return type(t) == "number" and t == t and t >= 0 and t <= 1e6 end
local function list_ok(v, max) return v == nil or (type(v) == "table" and #v <= max) end
local function int_in(v, lo, hi) return type(v) == "number" and v == math.floor(v) and v >= lo and v <= hi end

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
    if mn.trigger ~= nil and not M.MAIN_TRIGGER[mn.trigger] then return "Ungültiger Main-Trigger " .. tostring(mn.trigger) end
    if not list_ok(mn.markers, 5000) then return "Zu viele Marker" end
    for _, m in ipairs(mn.markers or {}) do
      if type(m.id) ~= "string" or m.id == "" then return "Marker ohne ID" end
      if not time_ok(m.t) then return "Ungültige Marker-Zeit" end
      if m.fade ~= nil and not time_ok(m.fade) then return "Ungültige Fade-Zeit" end
      if m.delay ~= nil and not time_ok(m.delay) then return "Ungültige Delay-Zeit" end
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
  local ex = doc.exec
  if ex ~= nil then
    if type(ex) ~= "table" or not int_in(ex.page, 1, M.MAX_PAGE) then return "Ungültige Page " .. tostring(type(ex) == "table" and ex.page) end
    if not int_in(ex.wing, 1, M.WINGS) then return "Ungültiger Wing " .. tostring(ex.wing) end
  end
  if not list_ok(doc.bumps, 1000) then return "Zu viele Bumps" end
  for _, b in ipairs(doc.bumps or {}) do
    if not pool_no(b.seq) then return "Ungültige Bump-Sequenz " .. tostring(b.seq) end
    if b.cue ~= nil and (type(b.cue) ~= "number" or b.cue <= 0 or b.cue > M.MAX_POOL) then return "Ungültige Cue-Nummer" end
    if b.key ~= nil and not M.TRIGGER[b.key] then return "Unbekannter Trigger " .. tostring(b.key) end
    if not list_ok(b.ev, 20000) then return "Zu viele Events" end
    for _, e in ipairs(b.ev or {}) do
      if type(e) ~= "table" or not time_ok(e[1]) then return "Ungültige Event-Zeit" end
      if not M.TRIGGER[e[2]] then return "Unbekannter Trigger " .. tostring(e[2]) end
    end
  end
  return nil
end

return M
end)()
-- END ma3ts/protocol.lua

local function log(fmt, ...) Printf("[ReaperSync] " .. fmt, ...) end
local function err(fmt, ...) ErrPrintf("[ReaperSync] " .. fmt, ...) end
local function now() return Time() end

---------------------------------------------------------------------------
-- Namen, Zeit und XML
---------------------------------------------------------------------------

-- MA entfernt diese Zeichen beim Benennen still (in onPC 2.5.1.1 gemessen: aus "Hit 1.5" wird "Hit 15").
-- Namen deshalb vorher genauso bereinigen, sonst weicht der Name nach jedem Sync ab und wird erneut gesetzt.
-- Anführungszeichen und Steuerzeichen fallen ebenfalls weg: Namen landen in Befehlen zwischen "...".
local function ma_name(s)
  s = tostring(s or ""):gsub("%c", " "):gsub('"', "'"):gsub("[%.;%*,\\|{}&%$%?~]", "")
  s = s:gsub("%s+", " "):gsub("^%s+", ""):gsub("%s+$", "")
  if #s > 120 then s = s:sub(1, 120) end
  return s
end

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

-- "3h00m00:00", "58m00.00", "1m07.917", "-59m29:07", "12.5" → Sekunden (":ff" = Frames, 25 fps angenommen)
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
  -- der Import verlangt eine DataVersion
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

-- events: { {t=, trigger=, on=} }
local function subtrack_xml(events)
  return xml_doc(function(add)
    add('  <CmdSubTrack>')
    for _, e in ipairs(events) do
      add(string.format('    <CmdEvent Name="%s" Time="%s">', esc(e.trigger), ma_time(e.t)))
      add('      <RealtimeCmd ' .. string.format(RT_ATTRS, e.on and "On" or "Off", esc(e.trigger)) .. '/>')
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

local file_counter = 0
local function import_xml(obj, text)
  local dir = GetPath("temp", true)
  file_counter = file_counter + 1
  local file = string.format("reapersync_%d.xml", file_counter % 50)
  local fh = io.open(dir .. GetPathSeparator() .. file, "w")
  if not fh then return false end
  fh:write(text)
  fh:close()
  local ok, r = pcall(function() return obj:Import(dir, file) end)
  return ok and r
end

-- Kurz an MA abgeben (geht nur im Coroutine des Plugins). Gemessen: neue Tracks ohne diese Pause bleiben
-- beim Befüllen zufällig leer (siehe write_jobs).
local function settle(t) if coroutine.isyieldable() then coroutine.yield(t) end end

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
-- Besitz: Notiz "[ReaperSync:<Projekt-ID>|<Projektname>|<zuletzt vergebener Name>|<Tag>]"
-- an Timecode, Sequenzen und Tracks. Eigener Text in der Notiz bleibt erhalten.
---------------------------------------------------------------------------

local OWNER_PAT = "%[ReaperSync:([^|%]]*)|?([^|%]]*)|?([^|%]]*)|?([^%]]*)%]"

local function owner_text(v) return (tostring(v or ""):gsub("[%]|%c]", " ")) end

-- {id, project, name, tag} oder nil
local function owner_of(obj)
  local note = get_prop(obj, "Note")
  if type(note) ~= "string" then return nil end
  local id, project, name, tag = note:match(OWNER_PAT)
  if id and id ~= "" then return { id = id, project = project, name = name, tag = tag or "" } end
  return nil
end

-- Schreibt den Besitz; gibt true zurück, wenn sich Projekt oder Projektname geändert haben
local function claim(obj, project, name, tag)
  local before = owner_of(obj)
  local note = get_prop(obj, "Note")
  note = type(note) == "string" and note or ""
  if note == LEGACY_TRACK_NOTE then note = "" end
  note = note:gsub("\n?" .. OWNER_PAT, ""):gsub("^%s+", "")
  local mark = string.format("[ReaperSync:%s|%s|%s]", owner_text(project.id), owner_text(project.name), owner_text(name))
  if tag and tag ~= "" then mark = mark:sub(1, -2) .. "|" .. owner_text(tag) .. "]" end
  pcall(function() obj:Set("Note", note ~= "" and (note .. "\n" .. mark) or mark) end)
  return not before or before.id ~= project.id or before.project ~= owner_text(project.name)
end

---------------------------------------------------------------------------
-- Namen: ein von Hand vergebener Name bleibt. Geändert wird nur ein MA-Standardname ("Sequence 12"; bei
-- Pool-Objekten), der zuletzt vom Plugin vergebene Name, legacy oder alles bei force.
-- Gibt den Namen zurück, den das Plugin ab jetzt verwaltet ("" = von Hand benannt).
---------------------------------------------------------------------------

local function manage_name(obj, desired, force, legacy, rep)
  local cur = tostring(obj.name or "")
  desired = ma_name(desired)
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
  local was_legacy = legacy and ma_name(legacy) == cur
  if not (force or default or managed or was_legacy) then return "" end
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

-- Name, Tag (nur Sequenzen) und Besitz eines Pool-Objekts des Projekts. Gibt den Namen vor diesem Sync zurück.
local function claim_object(obj, desired, created, legacy, ctx, tag)
  local old = obj.name
  local before = owner_of(obj)
  local managed = manage_name(obj, desired, ctx.force_names or created, legacy, ctx.rep)
  if tag and sync_tag(obj, tag, before and before.tag or "", ctx.rep) then ctx.rep.tagged = ctx.rep.tagged + 1 end
  if claim(obj, ctx.project, managed, tag) or created or obj.name ~= old then ctx.rep.lists_changed = true end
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

local function fmt_cue(n) return (string.format("%.3f", n):gsub("0+$", ""):gsub("%.$", "")) end

-- Cue-Nummern auf Tausendstel, wie MA sie speichert
local function milli(x) return math.floor(x * 1000 + 0.5) end

local FOLLOW_SUFFIX = "+F"

local function fmt_sec(x) return (string.format("%.3f", x):gsub("0+$", ""):gsub("%.$", "")) end

-- Cue-Notiz "RS:<Marker-ID>[ F<Fade>][ D<Delay>]" (Follow-Cue: "RS:<Marker-ID>+F"). Sie verknüpft den Cue mit dem
-- Marker und hält die zuletzt geschriebenen Zeiten in Sekunden (PROTOCOL.time_action). {id=, f=, d=} oder nil.
local function cue_link(c)
  local note = get_prop(c, "Note")
  if type(note) ~= "string" or note:sub(1, #CUE_PREFIX) ~= CUE_PREFIX then return nil end
  local id = note:match("^%S+", #CUE_PREFIX + 1)
  if not id then return nil end
  return { id = id, f = tonumber(note:match(" F([%d%.]+)")), d = tonumber(note:match(" D([%d%.]+)")) }
end

local function link_note(id, base)
  return CUE_PREFIX .. id .. (base.f and (" F" .. fmt_sec(base.f)) or "") .. (base.d and (" D" .. fmt_sec(base.d)) or "")
end

local function cue_marker_id(c)
  local link = cue_link(c)
  return link and link.id
end

-- freie Cue-Nummer zwischen lo und hi (hi = nil: offen nach oben)
local function choose_number(lo, hi, taken)
  for _, step in ipairs({ 1, 0.1, 0.01, 0.001 }) do
    local c = milli((math.floor(lo / step + 1e-6) + 1) * step) / 1000
    while (not hi or c < hi - 1e-9) do
      if not taken[milli(c)] then return c end
      c = milli(c + step) / 1000
      if step == 1 and hi == nil and c > lo + 10000 then break end
    end
  end
  return nil
end

-- Follow-Cue direkt hinter dem Cue, frei und vor dem nächsten Cue
local function follow_number(base, next_no, taken)
  for _, step in ipairs({ 0.1, 0.01, 0.001 }) do
    local c = milli(base + step) / 1000
    if not taken[milli(c)] and (not next_no or c < next_no - 1e-9) then return c end
  end
  return nil
end

-- Cue-Zeiten in Sekunden (nil = unverändert), im Cue-Teil 0. "CueFade x" setzt CueInFade = x und CueOutFade =
-- "CueTiming" (Out folgt In); "CueDelay" ebenso (MA-Systemtest time_key_auto, an der Konsole bestätigt).
-- Gemessen in onPC 2.5.1.1: "Set … Property" übernimmt nur das erste Paar ("CueFade" 1 "CueDelay" 2 setzt nur das
-- Fade), und von zwei Befehlen mit ";" in einem Cmd nur einen. Darum ein Cmd je Zeit.
-- Je Zeit: In-Schlüssel, Out-Schlüssel, Kürzel in der Cue-Notiz, Befehl
local TIMES = {
  { what = "fade", i = "CueInFade", o = "CueOutFade", short = "f", cmd = "CueFade" },
  { what = "delay", i = "CueInDelay", o = "CueOutDelay", short = "d", cmd = "CueDelay" },
}

-- Wert aus dem Cue-Teil 0: Sekunden, "CueTiming", Name eines Timing-Masters oder nil
local function cue_time(c, k)
  local ok, part = pcall(function() return c:Ptr(1) end)
  if not ok or not part then return nil end
  local okv, v = pcall(function() return part[k] end)
  if not okv or v == nil then v = get_prop(part, k) end
  return tonumber(v) or v
end

local function cue_fact(c, tk) return { i = cue_time(c, tk.i), o = cue_time(c, tk.o) } end

local function cue_times_text(c)
  local function v(k)
    local x = cue_time(c, k)
    if type(x) == "number" then return fmt_sec(x) end
    if x == PROTOCOL.OUT_FOLLOWS_IN then return "wie In" end
    return x and tostring(x) or "?"
  end
  return string.format("Fade %s/%s, Delay %s/%s", v("CueInFade"), v("CueOutFade"), v("CueInDelay"), v("CueOutDelay"))
end

-- jobs: { {c=Cue, id=Marker-ID, fade=, delay=} }. Schreibt, was PROTOCOL.time_action verlangt: Eine in MA geänderte
-- Zeit bleibt stehen, außer force[Marker-ID]. Die geschriebenen Zeiten kommen in die Cue-Notiz.
-- Gibt die Zahl der Cues mit Befehl und die Zahl der Cues mit Änderung in MA zurück.
local function set_cue_times(seq, jobs, force, rep)
  local sent, drifted = 0, 0
  for _, j in ipairs(jobs) do
    local link = cue_link(j.c)
    local base = { f = link.f, d = link.d }
    local written, drift = {}, false
    for _, tk in ipairs(TIMES) do
      local want = j[tk.what]
      local act = PROTOCOL.time_action(want, cue_fact(j.c, tk), base[tk.short], force[j.id])
      if act == "write" then
        Cmd(string.format('Set Sequence %d Cue %s Property "%s" %s', seq.no, fmt_cue(cue_no(j.c)), tk.cmd, fmt_sec(want)))
        written[#written + 1] = tk
      elseif act == "drift" then
        drift = true
      elseif want ~= nil then
        base[tk.short] = want
      end
    end
    if #written > 0 then
      sent = sent + 1
      local failed = false
      for _, tk in ipairs(written) do
        if PROTOCOL.time_is(cue_fact(j.c, tk), j[tk.what]) then base[tk.short] = j[tk.what] else failed = true end
      end
      if failed then
        rep.warn(string.format("Cue %s: Fade/Delay ließ sich nicht setzen (MA meldet %s)", fmt_cue(cue_no(j.c)), cue_times_text(j.c)))
      end
    end
    if drift then drifted = drifted + 1 end
    local note = link_note(link.id, base)
    if note ~= get_prop(j.c, "Note") then pcall(function() j.c:Set("Note", note) end) end
  end
  return sent, drifted
end

-- Cues der Main-Sequenz je Marker-ID: {n="4", fn="4.1" (Follow-Cue), f={i=, o=}, d={i=, o=}, b={f=, d=}}
-- (b = zuletzt geschriebene Zeiten). Grundlage für Cue-Spalte und Abgleich in Reaper.
local function cue_facts(seq)
  local out = {}
  for _, c in ipairs(children_of(seq, "Cue")) do
    local n, link = cue_no(c), cue_link(c)
    if n and link then
      local follow = link.id:sub(-#FOLLOW_SUFFIX) == FOLLOW_SUFFIX
      local id = follow and link.id:sub(1, -#FOLLOW_SUFFIX - 1) or link.id
      local e = out[id] or {}
      out[id] = e
      if follow then
        e.fn = fmt_cue(n)
      else
        e.n, e.f, e.d = fmt_cue(n), cue_fact(c, TIMES[1]), cue_fact(c, TIMES[2])
        e.b = (link.f or link.d) and { f = link.f, d = link.d } or nil
      end
    end
  end
  return out
end

local function set_follow_trigger(c)
  pcall(function() c:Set("TrigType", "Follow") end)
  local ok, v = pcall(function() return c:Get("TrigType") end)
  return ok and tostring(v):lower():find("follow") ~= nil
end

-- Ein Cue pro Marker (Follow-Cue für "Name++"), mit Fade und Delay des Markers (nil = unverändert).
-- Gibt cues[i], unfollowed[id], Zählung zurück.
-- Cues, deren Marker es nicht mehr gibt, bleiben stehen: sie könnten programmiert sein.
-- Hat ein Marker kein "++" mehr, bleibt sein Follow-Cue ebenso stehen und steht in unfollowed[Marker-ID]
-- (Cue-Nummer); Reaper fragt dann nach. Steht die Marker-ID in drop, wird der Follow-Cue gelöscht.
-- force[Marker-ID]: Fade und Delay auch dann schreiben, wenn sie in MA geändert wurden (set_cue_times).
local function sync_main_cues(seq, markers, drop, force, rep)
  local by_id, taken, max_no = {}, {}, 0
  for _, c in ipairs(children_of(seq, "Cue")) do
    local n = cue_no(c)
    if n then
      taken[milli(n)] = true
      if n > max_no then max_no = n end
      local id = cue_marker_id(c)
      if id then by_id[id] = c end
    end
  end

  local function label(c, name) Cmd(string.format('Label Sequence %d Cue %s "%s"', seq.no, fmt_cue(cue_no(c)), name)) end
  local function insert_cue(no, note, name)
    local idx
    for i, cc in ipairs(seq:Children()) do
      local n = cue_no(cc)
      if n and n > no then idx = i; break end
    end
    local c = idx and seq:Insert(idx) or seq:Append("Cue")
    c:Set("No", fmt_cue(no))
    local got = cue_no(c)
    if not got then error(string.format("Sequenz %d: Cue %s ließ sich nicht anlegen", seq.no, fmt_cue(no))) end
    if milli(got) ~= milli(no) then
      rep.warn(string.format("Cue %s ließ sich nicht setzen (bekam %s)", fmt_cue(no), fmt_cue(got)))
    end
    taken[milli(got)] = true
    if got > max_no then max_no = got end
    c:Set("Note", CUE_PREFIX .. note)
    label(c, name)
    by_id[note] = c
    return c
  end
  local function next_cue_after(no)
    local best
    for m in pairs(taken) do
      local n = m / 1000
      if n > no + 1e-9 and (not best or n < best) then best = n end
    end
    return best
  end

  local cues, unfollowed, timing = {}, {}, {}
  local count = { created = 0, renamed = 0, orphaned = 0, timed = 0, drifted = 0, deleted = {} }
  -- zuerst löschen: die Nummer ist danach frei für neue Cues
  for _, m in ipairs(markers) do
    local fid = m.id .. FOLLOW_SUFFIX
    local fc = by_id[fid]
    if fc and not m.follow and drop[m.id] then
      local no = cue_no(fc)
      Cmd(string.format("Delete Sequence %d Cue %s /NC", seq.no, fmt_cue(no)))
      local still = false
      for _, c in ipairs(children_of(seq, "Cue")) do if cue_marker_id(c) == fid then still = true end end
      if still then
        rep.warn(string.format("Follow-Cue %s ließ sich nicht löschen", fmt_cue(no)))
      else
        by_id[fid], taken[milli(no)] = nil, nil
        count.deleted[#count.deleted + 1] = fmt_cue(no)
      end
    end
  end

  local prev = 0
  for k, m in ipairs(markers) do
    local name = ma_name(m.name)
    local c = by_id[m.id]
    if c then
      if c.name ~= name then label(c, name); count.renamed = count.renamed + 1 end
    else
      local hi
      for j = k + 1, #markers do
        local cj = by_id[markers[j].id]
        if cj then hi = cue_no(cj); break end
      end
      local no = (hi == nil or hi > prev) and choose_number(prev, hi, taken) or nil
      c = insert_cue(no or choose_number(max_no, nil, taken), m.id, name)
      count.created = count.created + 1
    end
    prev = math.max(prev, cue_no(c))
    cues[k] = c
    if m.fade or m.delay then timing[#timing + 1] = { c = c, id = m.id, fade = m.fade, delay = m.delay } end

    if m.follow then
      local fid, fname = m.id .. FOLLOW_SUFFIX, "++" .. name
      local fc = by_id[fid]
      if fc then
        if fc.name ~= fname then label(fc, fname); count.renamed = count.renamed + 1 end
      else
        local fno = follow_number(cue_no(c), next_cue_after(cue_no(c)), taken)
        if fno then
          fc = insert_cue(fno, fid, fname)
          count.created = count.created + 1
        else
          rep.warn(string.format("Kein Platz für Follow-Cue nach Cue %s (\"%s\")", fmt_cue(cue_no(c)), m.name))
        end
      end
      if fc then
        if not set_follow_trigger(fc) then
          rep.warn(string.format("Cue %s: Trigger Follow ließ sich nicht setzen", fmt_cue(cue_no(fc))))
        end
        prev = math.max(prev, cue_no(fc))
      end
    elseif by_id[m.id .. FOLLOW_SUFFIX] then
      unfollowed[m.id] = fmt_cue(cue_no(by_id[m.id .. FOLLOW_SUFFIX]))
    end
  end

  count.timed, count.drifted = set_cue_times(seq, timing, force, rep)

  local live = {}
  for _, m in ipairs(markers) do
    live[m.id] = true
    if m.follow then live[m.id .. FOLLOW_SUFFIX] = true end
  end
  for id in pairs(by_id) do if not live[id] then count.orphaned = count.orphaned + 1 end end
  return cues, unfollowed, count
end

---------------------------------------------------------------------------
-- Tracks und Events
---------------------------------------------------------------------------

-- Nur die Projekt-ID zählt: Tracks älterer Versionen (Notiz "ReaperSync") können von jedem Projekt
-- stammen und werden deshalb nie automatisch geleert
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

-- Neuer Track in der Gruppe "Reaper"; leere Standard-Tracks von MA (ohne Ziel und Events) zuerst nutzen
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
  import_xml(track, track_xml(seq.name, sequence_target(seq)))
  -- Der Pfad im XML hängt am Namen; passt er nicht (Sonderzeichen), Ziel direkt setzen
  if target_addr(track) ~= seq:Addr() then pcall(function() track:Set("Target", seq) end) end
  if target_addr(track) ~= seq:Addr() then
    ctx.rep.warn(string.format("Track für Sequenz %d: Ziel ließ sich nicht setzen", seq.no))
  end
  return track
end

-- Der Track-Name folgt dem Sequenznamen
local function ensure_track(ctx, seq, old_seq_name)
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
  claim(track, ctx.project, managed)
  ctx.touched[track:Addr()] = true
  return track
end

local function fill_events(track, events)
  clear_cmd_events(track)
  import_xml(first_cmd_subtrack(track), subtrack_xml(events))
  return count_events(track) == #events
end

-- Cue-Destination der Events mit dest. Der Import löst Cue-Namen nicht auf, darum Set nach dem Import.
-- Beobachtet (Konsole im Netzwerk, Plugin 4.0.0): MA lehnte Set direkt nach dem Import mit
-- "Cannot get ownership for ..." ab. Darum wie beim Befüllen bis zu drei weitere Versuche mit längerer Pause.
local function set_destinations(ctx, jobs)
  local open = {}
  for _, j in ipairs(jobs) do
    local evs = cmd_events(j.track)
    for k, e in ipairs(j.events) do
      if e.dest then open[#open + 1] = { job = j, ev = evs[k], dest = e.dest } end
    end
  end
  local want, missed, why = {}, {}, {}
  for _, o in ipairs(open) do want[o.job] = (want[o.job] or 0) + 1 end
  for attempt = 0, 3 do
    if #open == 0 then break end
    if attempt > 0 then settle(0.1 * attempt) end
    local again = {}
    for _, o in ipairs(open) do
      local ok, err = false, "Event fehlt"
      if o.ev then ok, err = pcall(function() o.ev:Set("CueDestination", o.dest) end) end
      if not ok then again[#again + 1] = o; why[o.job] = tostring(err) end
    end
    open = again
  end
  for _, o in ipairs(open) do missed[o.job] = (missed[o.job] or 0) + 1 end
  for _, j in ipairs(jobs) do
    if missed[j] then
      ctx.rep.warn(string.format("%s: Cue-Destination nur für %d von %d Events gesetzt (MA: %s)",
        j.label, want[j] - missed[j], want[j], (why[j]:gsub("^.-:%d+: ", ""))))
    end
  end
end

-- jobs: { {track=, events={ {t, trigger, on, dest?} }, label=} }; Events mit dest bekommen ihre Cue-Destination.
-- Die Ziele werden über die Reihenfolge zugeordnet: Events deshalb hier nach Zeit sortieren (stabil).
-- Gemessen (onPC 2.5): neu angelegte Tracks bleiben ohne Pause zufällig leer. Darum nach neuen Tracks eine
-- Pause und für Tracks mit falscher Event-Zahl bis zu drei Versuche mit längerer Pause.
local function write_jobs(ctx, jobs)
  for _, j in ipairs(jobs) do
    local pos = {}
    for i, e in ipairs(j.events) do pos[e] = i end
    table.sort(j.events, function(a, b) if a.t ~= b.t then return a.t < b.t end return pos[a] < pos[b] end)
  end
  if ctx.added > 0 then settle(0.1) end
  local failed = jobs
  for attempt = 0, 3 do
    if #failed == 0 then break end
    if attempt > 0 then settle(0.1 * attempt) end
    local again = {}
    for _, j in ipairs(failed) do
      if not fill_events(j.track, j.events) then again[#again + 1] = j end
    end
    failed = again
  end
  for _, j in ipairs(failed) do
    ctx.rep.warn(string.format("%s: %d von %d Events geschrieben", j.label, count_events(j.track), #j.events))
  end
  set_destinations(ctx, jobs)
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
          local cid = cue_marker_id(c)
          if cid and cid:sub(-#FOLLOW_SUFFIX) == FOLLOW_SUFFIX then cid = cid:sub(1, -#FOLLOW_SUFFIX - 1) end
          if cid and mine[cid] then known = true end
        end
      end
      if cues > 0 and not known then add("Sequenz", main_no, seq) end
    end
  end
  for _, b in ipairs(doc.bumps or {}) do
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

local function set_time(obj, key, label, t, rep)
  pcall(function() obj:Set(key, ma_time(t)) end)
  local got = get_prop(obj, key)
  if math.abs(parse_ma_time(got) - t) > 0.05 then
    rep.warn(string.format("%s %s ließ sich nicht setzen (MA meldet %s)", label, ma_time(t), tostring(got)))
  end
end

-- Ein neuer Timecode entsteht über Store, damit MA die Store Preferences des Users übernimmt (Preferences and
-- Timing → Timecodes: Auto Stop, Switch Off, Loop, Anzeige …). Darum kein XML-Import über den Timecode: MA ersetzt
-- dabei das ganze Objekt, und jede nicht genannte Einstellung bekommt den MA-Grundwert (Konsole: Auto Stop an,
-- Switch Off „Playbacks Off"). Die TrackGroup legt new_track an.
local function prepare_timecode(tcd, ctx)
  local dp = DataPool()
  local tc = dp.Timecodes[tcd.no]
  local created = false
  if not tc then
    Cmd(string.format("Store Timecode %d /NoConfirm", tcd.no))
    tc = dp.Timecodes[tcd.no]
    if not tc then return nil end
    created = true
  end
  claim_object(tc, tcd.name, created, nil, ctx)
  if created and tcd.duration then set_time(tc, "Duration", "Duration", tcd.duration, ctx.rep) end

  if tcd.slot then
    local want = SLOT_VALUE[tostring(tcd.slot)]
    pcall(function() tc:Set("TCSlot", want) end)
    local got = slot_label(get_prop(tc, "TCSlot"))
    if got ~= slot_label(want) then
      ctx.rep.warn(string.format("TC-Slot %s ließ sich nicht setzen (MA meldet %s)", tostring(tcd.slot), got))
    end
  end
  -- Ein neuer Timecode beginnt beim Projekt-Offset, sonst verschiebt time_shift alle Events
  local offset = tcd.slot_offset
  if offset == nil and created then offset = tcd.offset or 0 end
  if offset then set_time(tc, "OffsetTCSlot", "Offset TC Slot", offset, ctx.rep) end
  return tc, created
end

-- Der Offset des Timecodes gilt; Reaper-Zeiten werden bei Abweichung verschoben
local function time_shift(tc, tcd, rep)
  local shift = (tcd.offset or 0) - parse_ma_time(get_prop(tc, "OffsetTCSlot"))
  if math.abs(shift) < 0.5 then return 0 end
  rep.warn(string.format("Offset TC Slot weicht von Reaper ab, Events um %s verschoben", ma_time(math.abs(shift))))
  return shift
end

local function plan_main(mn, ctx, result)
  local seq, created = get_sequence(mn.seq, ctx.rep)
  if not seq then return nil end
  local old = claim_object(seq, mn.name, created, nil, ctx, ctx.tag)
  local markers = mn.markers or {}
  local drop, force = {}, {}
  for _, id in ipairs(ctx.drop_follow or {}) do drop[id] = true end
  for _, id in ipairs(ctx.force_times or {}) do force[id] = true end
  local cues, unfollowed, count = sync_main_cues(seq, markers, drop, force, ctx.rep)
  if next(unfollowed) then result.unfollowed = unfollowed end
  if #count.deleted > 0 then result.follow_deleted = count.deleted end
  local trigger = mn.trigger or PROTOCOL.MAIN_TRIGGERS[1]
  local events = {}
  for i, m in ipairs(markers) do events[i] = { t = ctx.at(m.t), trigger = trigger, on = true, dest = cues[i] } end
  result.times = { seq = seq.no, cues = cue_facts(seq) }
  result.stats.main = { seq = seq.no, name = seq.name, markers = #markers, created = count.created, renamed = count.renamed,
    orphaned = count.orphaned, deleted = #count.deleted, timed = count.timed, drifted = count.drifted }
  return { track = ensure_track(ctx, seq, old), events = events, label = seq.name }
end

local function plan_bump(b, ctx)
  local seq, created = get_sequence(b.seq, ctx.rep)
  if not seq then return nil end
  local old = claim_object(seq, b.name, created, b.note, ctx, ctx.tag)
  local goto_cue
  if b.cue then
    for _, c in ipairs(children_of(seq, "Cue")) do
      if cue_no(c) and milli(cue_no(c)) == milli(b.cue) then goto_cue = c end
    end
    if not goto_cue then ctx.rep.warn(string.format("Sequenz %d: Cue %s für Goto fehlt", seq.no, fmt_cue(b.cue))) end
  end
  local events = {}
  for i, e in ipairs(b.ev or {}) do
    events[i] = { t = ctx.at(e[1]), trigger = e[2], on = e[3] == 1, dest = PROTOCOL.TRIGGER[e[2]].cue and goto_cue or nil }
  end
  return { track = ensure_track(ctx, seq, old), events = events, label = seq.name }
end

---------------------------------------------------------------------------
-- Executors: Main und Bumps auf einer Page (Aufteilung: PROTOCOL.exec_layout)
-- Gemessen in onPC 2.5.1.1 (Test-Show, Page 99): "Store Page P" legt die Page an. ObjectList("Page P.N") ist leer
-- oder liefert den Executor; Page:Children() liefert nur vorhandene Executors (no = Nummer). Object, Key, Width und
-- Height lassen sich lesen und mit Set setzen. Assign über einen belegten Executor ersetzt das Objekt und behält
-- die Taste. "Delete Page P.N /NC" löst den Executor, die Sequenz bleibt. Height 2 auf 2xx belegt 3xx mit (nach
-- oben), auch wenn dort schon etwas liegt: das prüft das Plugin selbst. Die Tastenfunktion "Swop" kennt MA nicht.
---------------------------------------------------------------------------

local KEY_FUNCTION = { Swop = "Swap" }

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

local function set_exec(ex, key, value, where, rep)
  local ok, err
  for attempt = 0, 3 do
    if attempt > 0 then settle(0.1 * attempt) end -- im Netzwerk kann MA den Besitz kurz verweigern (wie bei Cue-Zielen)
    ok, err = pcall(function() ex:Set(key, value) end)
    if same_value(get_prop(ex, key), value) then return true end
  end
  rep.warn(string.format("Executor %s: %s %s ließ sich nicht setzen (MA meldet %s%s)", where, key, tostring(value),
    tostring(get_prop(ex, key)), ok and "" or (", " .. tostring(err))))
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
-- die im verwalteten Bereich (Main-Feld, 1xx ab dem Wing) nicht mehr gebraucht werden, werden gelöst.
-- Rückgabe: {page=, main=no|nil, bumps=n, first=, last=, skipped=n, released=n} oder nil
local function assign_executors(doc, ctx)
  local cfg, rep, project = doc.exec, ctx.rep, doc.project
  local page_no = cfg.page
  local pages, seqs = DataPool().Pages, DataPool().Sequences
  if not pages[page_no] then pcall(Cmd, string.format("Store Page %d", page_no)) end
  local page = pages[page_no]
  if not page then rep.warn(string.format("Page %d ließ sich nicht anlegen", page_no)); return nil end

  local main_seq = doc.main and seqs[doc.main.seq]
  local bumps = {}
  for _, b in ipairs(doc.bumps or {}) do
    local s = seqs[b.seq]
    if s and s ~= main_seq then bumps[#bumps + 1] = { seq = s, key = b.key and (KEY_FUNCTION[b.key] or b.key) } end
  end
  local layout = PROTOCOL.exec_layout(cfg.wing, #bumps)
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

  if main_seq and not blocked(layout.main, "Main") then
    local ex = place_sequence(page_no, layout.main, main_seq, rep)
    if ex then
      wanted[layout.main], done.main = true, layout.main
      local height = 2
      if cell_owner(cells[layout.main_top], project) == "foreign" then
        height = 1
        rep.warn(string.format("Executor %d.%d ist belegt - Main nur einfach hoch", page_no, layout.main_top))
      end
      if not same_value(get_prop(ex, "Height"), height) then set_exec(ex, "Height", height, page_no .. "." .. layout.main, rep) end
    end
  end
  for i, b in ipairs(bumps) do
    local no = layout.bumps[i]
    if not no then
      rep.warn(string.format('Kein Executor mehr frei in der Reihe 1xx - Bump "%s" nicht zugewiesen', tostring(b.seq.name)))
      done.skipped = done.skipped + 1
    elseif not blocked(no, string.format('Bump "%s"', tostring(b.seq.name))) then
      local ex = place_sequence(page_no, no, b.seq, rep)
      if ex then
        wanted[no] = true
        done.bumps, done.first, done.last = done.bumps + 1, done.first or no, no
        if b.key and not same_value(get_prop(ex, "Key"), b.key) then set_exec(ex, "Key", b.key, page_no .. "." .. no, rep) end
      end
    end
  end

  local first_col = (cfg.wing - 1) * PROTOCOL.WING_COLUMNS + 1
  local release = {}
  for _, ex in ipairs(page:Children() or {}) do
    local no = math.tointeger(tonumber(ex.no))
    local managed = no and ((no // 100 == 1 and no % 100 >= first_col) or no == layout.main)
    if managed and not wanted[no] and cell_owner(ex, project) == "ours" then release[#release + 1] = no end
  end
  for _, no in ipairs(release) do
    pcall(Cmd, string.format("Delete Page %d.%d /NC", page_no, no))
    done.released = done.released + 1
  end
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
  local ctx = { project = doc.project, tag = ma_name(doc.tag or ""), force_names = doc.force_names, rep = rep,
    drop_follow = doc.drop_follow, force_times = doc.force_times, touched = {}, filled = 0, added = 0 }
  local tcd = doc.tc
  local tc, tc_created = prepare_timecode(tcd, ctx)
  if not tc then return { ok = false, msg = string.format("Timecode %d konnte nicht angelegt werden", tcd.no) } end
  local shift = time_shift(tc, tcd, rep)
  ctx.at = function(t) return math.max(0, t + shift) end
  ctx.tc = tc
  local ours
  ctx.by_target, ours = track_index(tc, doc.project)

  local result = { ok = true, warnings = rep.warnings, stats = {} }
  local jobs = {}
  local main_no = doc.main and doc.main.seq
  if doc.main then jobs[#jobs + 1] = plan_main(doc.main, ctx, result) end
  for _, b in ipairs(doc.bumps or {}) do
    if b.seq == main_no then
      rep.warn(string.format("Sequenz %d ist die Main-Sequenz und kann nicht zusätzlich als Bump dienen", b.seq))
    else
      jobs[#jobs + 1] = plan_bump(b, ctx)
    end
  end

  write_jobs(ctx, jobs)
  local execs = doc.exec and assign_executors(doc, ctx)

  -- der Track selbst bleibt stehen
  local emptied = 0
  for _, t in ipairs(ours) do
    if not ctx.touched[t:Addr()] and count_events(t) > 0 then clear_cmd_events(t); emptied = emptied + 1 end
  end

  local expected, written = 0, 0
  for _, j in ipairs(jobs) do expected, written = expected + #j.events, written + count_events(j.track) end
  local slot, offset = slot_label(get_prop(tc, "TCSlot")), tostring(get_prop(tc, "OffsetTCSlot"))
  result.stats.tc = { no = tcd.no, name = tc.name, created = tc_created, filled = ctx.filled, added = ctx.added,
    emptied = emptied, slot = slot, offset = offset }
  result.stats.events = written
  result.lists_changed = rep.lists_changed or nil
  if written ~= expected then
    result.ok = false
    result.msg = string.format("%d von %d Events im Timecode", written, expected)
    return result
  end
  result.msg = string.format("Timecode %d \"%s\": %d Events, %d Tracks befüllt, %d neu", tcd.no, tc.name, written, ctx.filled, ctx.added)
  if #rep.named > 0 then result.msg = result.msg .. "; benannt: " .. table.concat(rep.named, ", ") end
  if result.follow_deleted then result.msg = result.msg .. "; Follow-Cue gelöscht: " .. table.concat(result.follow_deleted, ", ") end
  local drifted = result.stats.main and result.stats.main.drifted or 0
  if drifted > 0 then
    result.msg = result.msg .. string.format("; %d Cue%s in MA geändert, nicht überschrieben", drifted, drifted == 1 and "" or "s")
  end
  if rep.tagged > 0 then
    result.msg = result.msg .. string.format('; Tag "%s" an %d Sequenz%s', ctx.tag, rep.tagged, rep.tagged == 1 and "" or "en")
  end
  if tcd.slot or tcd.slot_offset then result.msg = result.msg .. string.format("; %s, Offset %s", slot, offset) end
  if execs then result.stats.exec = execs; result.msg = result.msg .. "; " .. exec_text(execs) end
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

-- Token-Eimer: Reaper sendet einen abgewiesenen Sync nach 2,5 s erneut
local function sync_allowed()
  local t = now()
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

local function list_page(what, from)
  local pool = what == "tc" and DataPool().Timecodes or DataPool().Sequences
  local all = {}
  for _, o in ipairs(pool:Children()) do
    local ok, no, name = pcall(function() return o.no, o.name end)
    if ok and no then all[#all + 1] = { no, name, o } end
  end
  table.sort(all, function(a, b) return a[1] < b[1] end)
  -- eine Seite passt meist in ein Paket (geschätzt: Name plus 12 Bytes, mit Besitz 60); sonst teilt send() sie
  local items, size, i = {}, 0, from + 1
  while i <= #all and size < PROTOCOL.MAX_DGRAM * 0.7 do
    local o = owner_of(all[i][3])
    items[#items + 1] = o and { all[i][1], all[i][2], o.id, o.project } or { all[i][1], all[i][2] }
    size = size + #tostring(all[i][2]) + (o and 60 or 12)
    i = i + 1
  end
  return { t = "list", what = what, from = from, items = items, next = (i <= #all) and (i - 1) or nil }
end

-- Cue-Zeiten einer Main-Sequenz für die Anzeige in Reaper (nur lesen, cue_facts)
local function times_reply(msg)
  local no = math.tointeger(tonumber(msg.seq))
  local seq = no and no >= 1 and no <= PROTOCOL.MAX_POOL and DataPool().Sequences[no] or nil
  return { t = "times", id = msg.id, seq = no, cues = seq and cue_facts(seq) or {} }
end

local function on_sync(msg, ip, port, peer)
  local id = tostring(msg.id)
  if server.done[id] then send(ip, port, server.done[id], peer); return end
  if not sync_allowed() then return end
  local res
  if type(msg.doc) ~= "table" then
    res = { ok = false, msg = string.format("Reaper-Script ist älter als Plugin %s (Protokoll %d): Script aktualisieren", VERSION, PROTOCOL.VERSION) }
  else
    local ok, r = pcall(apply, msg.doc)
    res = ok and r or { ok = false, msg = "Fehler: " .. tostring(r) }
  end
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
  server.last_client = { ip = ip, port = port, time = now(), sid = peer }
  if msg.t == "part" then
    msg = server.inbox:add(json, msg, now(), { ip = ip, port = port, peer = peer })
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
  for _ = 1, 100 do
    local data, ip, port = server.sock:receivefrom(65535) -- ohne Größe liest LuaSocket nur 8192 Bytes
    if not data then break end
    local ok, e = pcall(handle, data, ip, port)
    if not ok then err("%s", tostring(e)) end
  end
  server.inbox:stale(now(), 0.6, function(id, parts, from)
    send(from.ip, from.port, { t = "missing", id = id, parts = parts }, from.peer)
  end)
end

---------------------------------------------------------------------------
-- Einstellungen (in der Show, damit sie mit der Show reisen) und Socket
---------------------------------------------------------------------------

local VAR_PREFIX = "ReaperSync_"

local function valid_ip(s) return type(s) == "string" and s:match("^(%d+)%.(%d+)%.(%d+)%.(%d+)$") ~= nil end
local function trim(s) return (tostring(s or ""):gsub("^%s+", ""):gsub("%s+$", "")) end

-- Jede Einstellung: Show-Variable und Prüfung (Text → Wert oder nil, Fehlermeldung).
-- Gilt für Show-Variablen und Dialog-Eingaben gleich.
local SETTINGS = {
  { cfg = "PORT", var = "Port", parse = function(v)
      local n = tonumber(trim(v))
      if n and n >= 1 and n <= 65535 and n == math.floor(n) then return math.floor(n) end
      return nil, "Ungültiger Port: " .. trim(v)
    end },
  { cfg = "BIND_IP", var = "BindIP", parse = function(v)
      v = trim(v):gsub("%s", "")
      if valid_ip(v) then return v end
      return nil, "Ungültige eigene IP: " .. v
    end },
  { cfg = "ALLOW_IP", var = "AllowIP", parse = function(v)
      v = trim(v):gsub("%s", "")
      if v == "" or valid_ip(v) then return v end
      return nil, "Ungültige Reaper-IP: " .. v
    end },
  { cfg = "KEY", var = "Key", parse = function(v)
      v = trim(v)
      local problem = PROTOCOL.key_problem(v)
      if problem then return nil, problem end
      return v
    end },
}
local SETTING = {}
for _, st in ipairs(SETTINGS) do SETTING[st.cfg] = st end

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
    local u = socket.udp4 and socket.udp4() or socket.udp()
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
  if myHandle and IsObjectValid then
    local ok, valid = pcall(IsObjectValid, myHandle)
    if ok and not valid then return "Plugin-Objekt wurde ersetzt" end
  end
  return nil
end

local function bind_socket(ip, port)
  local stale = rawget(_G, GLOBAL_SOCK)
  if stale and stale ~= server.sock then pcall(function() stale:close() end); rawset(_G, GLOBAL_SOCK, nil) end
  local sock = socket.udp4 and socket.udp4() or socket.udp()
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

local TRANSPORT_LABEL = { playpause = "Reaper Play/Pause", forward = "Reaper vor", back = "Reaper zurück" }
local function macro_label(action) return TRANSPORT_LABEL[action] or ("Reaper " .. action) end
local IS_TRANSPORT = {}
for _, a in ipairs(PROTOCOL.TRANSPORT) do IS_TRANSPORT[a] = true end

local function send_reaper(arg)
  local action = tostring(arg):lower()
  if not IS_TRANSPORT[action] then
    err("Unbekannter Reaper-Befehl %s (%s)", tostring(arg), table.concat(PROTOCOL.TRANSPORT, ", "):upper())
    return false
  end
  if not (server.running and server.sock) then err("Server läuft nicht - Reaper kann nicht erreicht werden."); return false end
  local c = server.last_client
  if not c or now() - c.time > 10 then err("Reaper ist nicht verbunden."); return false end
  send(c.ip, c.port, { t = "transport", cmd = action }, c.sid)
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
  for _, action in ipairs(PROTOCOL.TRANSPORT) do if not by_name[macro_label(action)] then missing = missing + 1 end end
  local start = 1
  while missing > 0 do
    local free = true
    for k = 0, missing - 1 do if used[start + k] then free = false; break end end
    if free then break end
    start = start + 1
  end
  local made, updated, failed = {}, {}, {}
  local plugin = tostring(pluginName or "ReaperSync")
  for _, action in ipairs(PROTOCOL.TRANSPORT) do
    local name = macro_label(action)
    local m = by_name[name]
    if m then
      for i = m:Count(), 1, -1 do pcall(function() m:Delete(i) end) end
      updated[#updated + 1] = m.no
    else
      local no = start
      start = start + 1
      -- gemessen (onPC 2.5.1.1): Macros:Create meldet keinen Fehler, legt aber nichts an; dann Store
      pcall(function() pool:Create(no) end)
      if not pool[no] then Cmd(string.format("Store Macro %d /NoConfirm", no)) end
      m = pool[no]
      if m then made[#made + 1] = no end
    end
    if m then
      import_xml(m, macro_xml(name, string.format('Plugin "%s" "REAPER %s"', plugin, action:upper())))
      if m:Count() < 1 then failed[#failed + 1] = name end
    else
      failed[#failed + 1] = name
    end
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

-- Eingabefelder beider Dialoge. "Eigene IP" (BIND_IP) startet leer: leer = die IP aus der Interface-Liste.
local FIELDS = {
  { cfg = "BIND_IP", label = "Eigene IP (optional)",
    filter = "0123456789.", max = 15, vk = "IP4Prefix", empty = "überschreibt die Auswahl" },
  { cfg = "PORT", label = "Port", filter = "0123456789", max = 5, vk = "NumericInput" },
  { cfg = "ALLOW_IP", label = "Nur von Reaper-IP", filter = "0123456789.", max = 15, vk = "IP4Prefix", empty = "alle zulassen" },
  { cfg = "KEY", label = "Schlüssel", max = PROTOCOL.KEY_MAX,
    empty = string.format("leer = ohne Schlüssel (mind. %d Zeichen)", PROTOCOL.KEY_MIN) },
}
local function field_value(f) return f.cfg == "BIND_IP" and "" or tostring(CFG[f.cfg]) end

local function status_lines()
  local lines = {}
  if server.running and server.bound then
    lines[1] = string.format("Status: läuft auf %s:%d (UDP)", server.bound.ip, server.bound.port)
  else
    lines[1] = "Status: gestoppt"
  end
  local c = server.last_client
  local reaper = c and string.format("Reaper zuletzt: %s vor %d s", c.ip, math.floor(now() - c.time + 0.5))
    or "Reaper: noch keine Verbindung"
  lines[2] = string.format("%s   ·   Plugin %s   ·   Schlüssel %s", reaper, VERSION, key_state())
  return lines
end

-- Eingaben übernehmen (values[cfg] = Text, Interface-Index). Erst alles prüfen, dann speichern.
-- Gibt (ok, Fehlermeldung) zurück.
local function apply_dialog(values, iface, ifaces)
  local new = {}
  for _, f in ipairs(FIELDS) do
    local raw = values[f.cfg] or ""
    if f.cfg == "BIND_IP" and trim(raw) == "" then raw = iface and ifaces[iface] and ifaces[iface].ip or CFG.BIND_IP end
    local v, problem = SETTING[f.cfg].parse(raw)
    if v == nil then return false, problem end
    new[f.cfg] = v
  end
  for k, v in pairs(new) do CFG[k] = v end
  save_settings()
  return true
end

local CMD = { CANCEL = 0, APPLY = 1, STOP = 2, SAVE = 3, MACROS = 4 }

-- Rückgabe wie custom_dialog: nil | "stop" | "apply" | "save"
local function settings_dialog()
  local ifaces = local_interfaces()
  local values, selected = {}, 1
  for i, it in ipairs(ifaces) do
    values[string.format("%s  (%s)", it.ip, it.label)] = i
    if it.ip == CFG.BIND_IP then selected = i end
  end
  local commands
  if server.running then
    commands = { { value = CMD.APPLY, name = "Übernehmen" }, { value = CMD.STOP, name = "Server stoppen" }, { value = CMD.MACROS, name = "Reaper-Macros" }, { value = CMD.CANCEL, name = "Schließen" } }
  else
    commands = { { value = CMD.APPLY, name = "Server starten" }, { value = CMD.SAVE, name = "Nur speichern" }, { value = CMD.MACROS, name = "Reaper-Macros" }, { value = CMD.CANCEL, name = "Abbrechen" } }
  end
  local inputs = {}
  for _, f in ipairs(FIELDS) do
    inputs[#inputs + 1] = { name = f.label, value = field_value(f), whiteFilter = f.filter, vkPlugin = f.vk, maxTextLength = f.max }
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
  if not res or not res.success or res.result == CMD.CANCEL then return nil end
  if res.result == CMD.STOP then return "stop" end
  if res.result == CMD.MACROS then
    create_macros()
    return nil
  end
  local got = {}
  for _, f in ipairs(FIELDS) do got[f.cfg] = (res.inputs or {})[f.label] end
  local ok, e = apply_dialog(got, (res.selectors or {}).Interface, ifaces)
  if not ok then
    err("%s - nichts geändert.", e)
    return nil
  end
  return res.result == CMD.SAVE and "save" or "apply"
end

local UI = { open = false, base = nil, overlay = nil } -- base = eigenes Fenster im ScreenOverlay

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

local function line_edit(parent, anchors, f)
  local e = parent:Append("LineEdit")
  e.Anchors, e.Content = anchors, field_value(f)
  e.Filter = f.filter or ""
  e.MaxTextLength = f.max or 0
  e.EmptyText = f.empty or ""
  e.VKPluginName = f.vk or ""
  e.TextAlignmentH = "Left"
  return e
end

-- Öffnet das eigene Fenster und wartet, bis es geschlossen ist. Rückgabe: nil | "stop" | "apply" | "save"
local function custom_dialog()
  local ifaces = local_interfaces()
  local selected = 1
  for i, it in ipairs(ifaces) do if it.ip == CFG.BIND_IP then selected = i end end

  -- Zeilen im Rahmen: Status, "Interface", je Interface, je Feld, Abstand
  local IF_ROW, FIELD_ROW = 44, 50
  local rows = { 70, 36 }
  for _ = 1, #ifaces do rows[#rows + 1] = IF_ROW end
  for _ = 1, #FIELDS do rows[#rows + 1] = FIELD_ROW end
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
    cb.Clicked = "ReaperSyncIface"
    boxes[i] = cb
  end
  local edits = {}
  for k, f in ipairs(FIELDS) do
    local r = 1 + #ifaces + k
    ui_label(fr, string.format("0,%d", r), f.label)
    edits[f.cfg] = line_edit(fr, string.format("1,%d", r), f)
  end

  local grid = base:Append("UILayoutGrid")
  grid.Anchors, grid.Columns, grid.Rows = "0,2", 4, 1
  local function button(col, text, signal)
    local b = grid:Append("Button")
    b.Anchors, b.Text, b.Font = string.format("%d,0", col), text, "Regular20"
    b.HasHover, b.TextAlignmentH = "Yes", "Centre"
    b.PluginComponent = myHandle
    b.Clicked = signal
    return b
  end
  if server.running then
    button(0, "Übernehmen", "ReaperSyncApply"); button(1, "Server stoppen", "ReaperSyncStop")
  else
    button(0, "Server starten", "ReaperSyncApply"); button(1, "Nur speichern", "ReaperSyncSave")
  end
  button(2, "Reaper-Macros", "ReaperSyncMacros")
  button(3, "Schließen", "ReaperSyncClose")

  local action, done, errmsg, info = nil, false, nil, nil
  local function finish(a) action, done = a, true end
  signalTable.ReaperSyncIface = function(caller)
    for i, cb in ipairs(boxes) do
      if cb == caller then selected = i end
      cb.State = (cb == caller) and 1 or 0
    end
  end
  local function try_apply(kind)
    local values = {}
    for key, e in pairs(edits) do values[key] = e.Content end
    local ok, e = apply_dialog(values, selected, ifaces)
    if ok then finish(kind) else errmsg = e end
  end
  signalTable.ReaperSyncApply = function() try_apply("apply") end
  signalTable.ReaperSyncSave = function() try_apply("save") end
  signalTable.ReaperSyncStop = function() finish("stop") end
  signalTable.ReaperSyncClose = function() finish(nil) end
  signalTable.ReaperSyncMacros = function()
    local ok, text = create_macros()
    if ok then info, errmsg = text, nil else errmsg = text end
  end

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
  local rcmd = arg:match("^REAPER%s+(%u+)$")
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

-- Test-Hook (tests/): in MA immer nil
if REAPERSYNC_TEST then
  local T = REAPERSYNC_TEST
  T.apply, T.handle, T.step, T.server, T.CFG, T.Main = apply, handle, step, server, CFG, Main
  T.local_interfaces, T.load_settings = local_interfaces, load_settings
end

return Main
