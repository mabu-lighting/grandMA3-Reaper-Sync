-- ReaperSync 2 – grandMA3 Plugin
-- Gegenstück zu "MA3 Timecode Sync" in Reaper. Läuft als kleiner UDP-Server (eigener Socket, JSON).
--
--   Plugin "ReaperSync"          → Netzwerk-Dialog (Interface, Port, Start/Stop, Status)
--   Plugin "ReaperSync" "START"  → Server ohne Dialog starten (z. B. im Startup-Macro)
--   Plugin "ReaperSync" "STOP"   → Server beenden
--   Plugin "ReaperSync" "REAPER PLAYPAUSE" | "REAPER FORWARD" | "REAPER BACK" → Reaper-Transport
--   Plugin "ReaperSync" "MACROS" → Macros für diese drei Befehle anlegen
--
-- Ein Sync aus Reaper schreibt in einen Timecode:
--   * Main-Sequenz: ein Cue pro Reaper-Marker (über die Marker-ID dauerhaft verknüpft, Inhalt bleibt erhalten),
--     im Timecode ein Go+/Goto-Event mit fester Cue-Destination pro Marker.
--   * Bumps: pro Sequenz ein Track mit den Trigger-Events (Temp/Flash/Swop mit Release).
-- Vorhandene Tracks (egal in welcher TrackGroup) werden befüllt, alles andere im Timecode bleibt unverändert.

local pluginName, componentName, signalTable, myHandle = select(1, ...)

local CFG = {
  PORT = 9300,                  -- UDP-Port, auf dem MA lauscht (Standard, im Dialog änderbar)
  BIND_IP = "0.0.0.0",          -- Interface (0.0.0.0 = alle)
  ALLOW_IP = "",                -- nur Pakete von dieser IP annehmen (leer = alle)
  KEY = "",                     -- gemeinsamer Schlüssel mit Reaper (leer = ohne Schlüssel)
  GROUP_NAME = "Reaper",        -- TrackGroup für Tracks, die es noch nicht gibt
  TRACK_NOTE = "ReaperSync",    -- Notiz an Tracks, die dieses Plugin befüllt
  CUE_NOTE_PREFIX = "RS:",      -- Notiz an Cues der Main-Sequenz: RS:<Marker-ID>
  CREATE_MISSING_SEQUENCES = true,
  VERBOSE = false,
  MAX_DGRAM = 8000,             -- Bytes je UDP-Paket: unter der LuaSocket-Grenze (8192) und dem macOS-Limit (9216)
  SYNC_BURST = 5,               -- so viele Syncs am Stück ...
  SYNC_PER_S = 1,               -- ... danach höchstens einer pro Sekunde (Schutz vor Paketfluten)
}

local VERSION = "3.3.0"
local PROTOCOL = 4

local socket_ok, socket = pcall(require, "socket")
local json_ok, json = pcall(require, "json")

-- BEGIN ma3ts/auth.lua (Kopie aus reaper/ma3ts/auth.lua, nur dort ändern; tests/test_v2.lua prüft die Gleichheit)
local AUTH = (function()
-- ma3ts/auth.lua
-- Gemeinsamer Schlüssel für den UDP-Verkehr zwischen Reaper und grandMA3 (reines Lua 5.3+).
-- Das grandMA3-Plugin enthält eine Kopie dieses Codes (Abschnitt "Schlüssel"); beide müssen gleich bleiben.
--
-- Paket mit Schlüssel:  "RS1 <HMAC-SHA256 als Hex> <JSON>"
--   Im JSON stehen zusätzlich s = Sitzung des Absenders, c = Zähler des Absenders, p = Sitzung des Empfängers.
--   * Ohne den Schlüssel lässt sich kein gültiges Paket bauen.
--   * Jeder Zähler gilt nur einmal (Fenster von WINDOW Paketen, auch bei vertauschter Reihenfolge).
--   * p bindet ein Paket an die aktuelle Sitzung des Empfängers: Nach einem Neustart sind alte Pakete wertlos.
-- Ohne Schlüssel (key = "") bleibt alles reines JSON wie bisher.

local M = {}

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
function M.new(key, seed)
  local src = table.concat({ tostring(seed), tostring(os.time()), tostring(os.clock()), tostring({}), tostring(math.random()) }, "|")
  return { key = key or "", sid = M.sha256_hex(src):sub(1, 16), ctr = 0, peers = {}, npeers = 0 }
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

return M
end)()
-- END ma3ts/auth.lua

local function log(fmt, ...) Printf("[ReaperSync] " .. fmt, ...) end
local function err(fmt, ...) ErrPrintf("[ReaperSync] " .. fmt, ...) end
local function dbg(fmt, ...) if CFG.VERBOSE then log(fmt, ...) end end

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

local function data_version()
  local ok, v = pcall(function() return Version() end)
  if ok and type(v) == "string" and v:match("^%d+%.%d+") then return v end
  return "2.3.1.1"
end

local RT_ATTRS = 'Type="Key" Source="Original" UserProfile="0" User="0" Status="%s" IsRealtime="0" IsXFade="0" '
  .. 'IgnoreFollow="0" IgnoreCommand="0" Assert="0" IgnoreNetwork="0" FromTriggerNode="0" IgnoreExecTime="0" '
  .. 'IssuedByTimecode="0" FromLocalHardwareFader="1" IgnoreExecXFade="0" IsExecXFade="0" ExecToken="%s"'

-- events: { {t=, trigger=, on=} }
local function add_events(add, events, indent)
  for _, e in ipairs(events) do
    add(string.format('%s<CmdEvent Name="%s" Time="%s">', indent, esc(e.trigger), ma_time(e.t)))
    add(indent .. '  <RealtimeCmd ' .. string.format(RT_ATTRS, e.on and "On" or "Off", esc(e.trigger)) .. '/>')
    add(indent .. '</CmdEvent>')
  end
end

local function xml_doc(body)
  local x = { '<?xml version="1.0" encoding="UTF-8"?>', string.format('<GMA3 DataVersion="%s">', data_version()) }
  body(function(s) x[#x + 1] = s end)
  x[#x + 1] = '</GMA3>'
  return table.concat(x, "\n") .. "\n"
end

local function timecode_xml(tc)
  return xml_doc(function(add)
    add(string.format('  <Timecode Name="%s" Duration="%s" OffsetTCSlot="%s">',
      esc(tc.name), ma_time(tc.duration or 0), ma_time(tc.offset or 0)))
    add(string.format('    <TrackGroup Name="%s" Play="" Rec="No">', esc(CFG.GROUP_NAME)))
    add('      <MarkerTrack Name="Marker"/>')
    add('    </TrackGroup>')
    add('  </Timecode>')
  end)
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

local function subtrack_xml(events)
  return xml_doc(function(add)
    add('  <CmdSubTrack>')
    add_events(add, events, '    ')
    add('  </CmdSubTrack>')
  end)
end

---------------------------------------------------------------------------
-- Show-Objekte
---------------------------------------------------------------------------

local function children_of(obj, class)
  local out = {}
  for _, c in ipairs(obj:Children() or {}) do
    local ok, cls = pcall(function() return c:GetClass() end)
    if ok and cls == class then out[#out + 1] = c end
  end
  return out
end

local function count_events(obj)
  local n = 0
  for _, c in ipairs(obj:Children() or {}) do
    local ok, cls = pcall(function() return c:GetClass() end)
    if ok then
      if cls == "CmdEvent" then n = n + 1 else n = n + count_events(c) end
    end
  end
  return n
end

-- MA entfernt diese Zeichen beim Benennen still (in onPC 2.5.1.1 gemessen: aus "Hit 1.5" wird "Hit 15").
-- Namen deshalb vorher genauso bereinigen, sonst weicht der Name nach jedem Sync ab und wird erneut gesetzt.
-- Anführungszeichen und Steuerzeichen fallen ebenfalls weg: Namen landen in Befehlen zwischen "...".
local function ma_name(s)
  s = tostring(s or ""):gsub("%c", " "):gsub('"', "'"):gsub("[%.;%*,\\|{}&%$%?~]", "")
  s = s:gsub("%s+", " "):gsub("^%s+", ""):gsub("%s+$", "")
  if #s > 120 then s = s:sub(1, 120) end
  return s
end

local function get_prop(obj, k)
  local ok, v = pcall(function() return obj:Get(k) end)
  if ok then return v end
  return nil
end

local function sequence_target(seq)
  local dp = seq:Parent():Parent()
  return string.format("ShowData.DataPools.%s.Sequences.%s", dp.name, seq.name)
end

local function write_file(dir, file, text)
  local fh = io.open(dir .. GetPathSeparator() .. file, "w")
  if not fh then return false end
  fh:write(text)
  fh:close()
  return true
end

---------------------------------------------------------------------------
-- Projekt-Besitz: Notiz "[ReaperSync:<Projekt-ID>|<Projektname>|<zuletzt vergebener Name>|<Tag>]"
-- an Timecode, Sequenzen und Tracks. Eigener Text in der Notiz bleibt erhalten.
---------------------------------------------------------------------------

local OWNER_PAT = "%[ReaperSync:([^|%]]*)|?([^|%]]*)|?([^|%]]*)|?([^%]]*)%]"

local function owner_text(v) return (tostring(v or ""):gsub("[%]|%c]", " ")) end

local function read_owner(obj)
  local note = get_prop(obj, "Note")
  if type(note) ~= "string" then return nil end
  local id, project, name, tag = note:match(OWNER_PAT)
  if id and id ~= "" then return { id = id, project = project, name = name, tag = tag or "" } end
  return nil
end

local function write_owner(obj, project, name, tag)
  local note = get_prop(obj, "Note")
  note = type(note) == "string" and note or ""
  if note == CFG.TRACK_NOTE then note = "" end -- Markierung älterer Versionen
  note = note:gsub("\n?" .. OWNER_PAT, ""):gsub("^%s+", "")
  local mark = string.format("[ReaperSync:%s|%s|%s]", owner_text(project.id), owner_text(project.name), owner_text(name))
  if tag and tag ~= "" then mark = mark:sub(1, -2) .. "|" .. owner_text(tag) .. "]" end
  pcall(function() obj:Set("Note", note ~= "" and (note .. "\n" .. mark) or mark) end)
end

local named = {} -- in diesem Sync benannte Objekte (für die Rückmeldung)

-- Benennt ein Objekt des Projekts. Ein von Hand vergebener Name bleibt, außer force ist gesetzt:
-- geändert wird nur der MA-Standardname, der zuletzt vom Plugin vergebene Name oder legacy_name.
-- Gibt den Namen zurück, den das Plugin ab jetzt verwaltet ("" = von Hand benannt).
local function sync_name(kind, no, obj, desired, force, legacy_name, warnings)
  local cur = tostring(obj.name or "")
  desired = ma_name(desired)
  legacy_name = legacy_name and ma_name(legacy_name) or nil
  if desired == "" then return "" end
  if cur == desired then return desired end
  -- MA hat den Namen schon einmal eindeutig gemacht ("Probe#2"): nicht bei jedem Sync erneut versuchen
  -- (der Hinweis kam beim ersten Mal; "Alle Namen neu setzen" versucht es wieder)
  local uniq = cur:sub(1, #desired) == desired and cur:sub(#desired + 1):match("^[# ]%d+$") ~= nil
  if uniq and not force then return desired end
  local o = read_owner(obj)
  local default = cur == "" or cur:match("^" .. kind .. " %d+$") ~= nil
  -- MA macht doppelte Namen eindeutig ("Laser#2", "Opening - Clap 2"): gilt weiter als verwaltet
  local base = cur:gsub("#%d+$", ""):gsub(" %d+$", "")
  local managed = o and o.name ~= "" and (owner_text(cur) == o.name or base == o.name)
  if not (force or default or managed or (legacy_name and cur == legacy_name)) then return "" end
  Cmd(string.format('Label %s %d "%s"', kind, no, desired))
  if tostring(obj.name) == desired then
    named[#named + 1] = string.format("%d %s", no, desired)
    return desired
  end
  local now = tostring(obj.name)
  local taken = now:sub(1, #desired) == desired and now:sub(#desired + 1):match("^[# ]%d+$") ~= nil
  warnings[#warnings + 1] = taken
    and string.format('%s %d: Name "%s" ist schon vergeben, heißt "%s"', kind, no, desired, now)
    or string.format('%s %d: Name "%s" nicht übernommen (heißt "%s")', kind, no, desired, now)
  return taken and desired or ""
end

-- Sequenz holen oder leer anlegen. Nur über Lua: "Store Sequence" würde einen gefüllten Programmer
-- in die neue Sequenz speichern.
local function get_sequence(no, warnings)
  local pool = DataPool().Sequences
  local seq = pool[no]
  if seq then return seq, false end
  if not CFG.CREATE_MISSING_SEQUENCES then return nil, false end
  pcall(function() pool:Create(no) end)
  seq = pool[no]
  if not seq then warnings[#warnings + 1] = string.format("Sequenz %d ließ sich nicht anlegen", no) end
  return seq, seq ~= nil
end

---------------------------------------------------------------------------
-- Tags: ein Tag pro Projekt an allen Sequenzen des Projekts
---------------------------------------------------------------------------

local function tag_names(obj) -- zugewiesene Tags; MA liefert "Name:0,Name2:0"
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

-- Tag des Projekts an eine Sequenz hängen, den früher vom Projekt vergebenen (prev) entfernen.
-- Gibt true zurück, wenn der Tag neu zugewiesen wurde.
local function sync_tag(seq, no, tag, prev, warnings)
  if prev ~= "" and prev ~= tag and tag_names(seq)[prev] then
    Cmd(string.format('Assign Off Tag "%s" At Sequence %d', prev, no))
  end
  if tag == "" or tag_names(seq)[tag] then return false end
  if not find_tag(tag) then Cmd(string.format('Store Tag "%s" /NoConfirm', tag)) end
  if not find_tag(tag) then
    warnings[#warnings + 1] = string.format('Tag "%s" ließ sich nicht anlegen', tag)
    return false
  end
  Cmd(string.format('Assign Tag "%s" At Sequence %d', tag, no))
  if not tag_names(seq)[tag] then
    warnings[#warnings + 1] = string.format('Tag "%s" ließ sich Sequenz %d nicht zuweisen', tag, no)
    return false
  end
  return true
end

---------------------------------------------------------------------------
-- Main-Sequenz: ein Cue pro Marker, verknüpft über die Cue-Notiz "RS:<Marker-ID>"
---------------------------------------------------------------------------

local function cue_no(c) -- Cue-Nummer als Zahl (MA speichert ×1000), nil für OffCue
  local ok, n = pcall(function() return c.no end)
  if ok and type(n) == "number" and n > 0 then return n / 1000 end
  return nil
end

local function fmt_cue(n) return (string.format("%.3f", n):gsub("0+$", ""):gsub("%.$", "")) end

-- freie Cue-Nummer zwischen lo und hi (hi = nil: offen nach oben)
local function choose_number(lo, hi, taken)
  for _, step in ipairs({ 1, 0.1, 0.01, 0.001 }) do
    local c = (math.floor(lo / step + 1e-6) + 1) * step
    c = math.floor(c * 1000 + 0.5) / 1000
    while (not hi or c < hi - 1e-9) do
      if not taken[math.floor(c * 1000 + 0.5)] then return c end
      c = math.floor((c + step) * 1000 + 0.5) / 1000
      if step == 1 and hi == nil and c > lo + 10000 then break end
    end
  end
  return nil
end

local FOLLOW_SUFFIX = "+F"

-- Follow-Cue direkt hinter einem Cue: base + 0.1, sonst 0.01, sonst 0.001 (frei und vor dem nächsten Cue)
local function follow_number(base, next_no, taken)
  for _, step in ipairs({ 0.1, 0.01, 0.001 }) do
    local c = math.floor((base + step) * 1000 + 0.5) / 1000
    if not taken[math.floor(c * 1000 + 0.5)] and (not next_no or c < next_no - 1e-9) then return c end
  end
  return nil
end

local function set_follow_trigger(c)
  pcall(function() c:Set("TrigType", "Follow") end)
  local ok, v = pcall(function() return c:Get("TrigType") end)
  return ok and tostring(v):lower():find("follow") ~= nil
end

local function sync_main_cues(seq, markers, warnings)
  local by_id, taken, max_no = {}, {}, 0
  local prefix = CFG.CUE_NOTE_PREFIX
  for _, c in ipairs(children_of(seq, "Cue")) do
    local n = cue_no(c)
    if n then
      taken[math.floor(n * 1000 + 0.5)] = true
      if n > max_no then max_no = n end
      local note = get_prop(c, "Note")
      local id = type(note) == "string" and note:sub(1, #prefix) == prefix and note:sub(#prefix + 1) or nil
      if id and id ~= "" then by_id[id] = c end
    end
  end

  local cues, created, renamed, followed = {}, 0, 0, {}
  local prev = 0
  local function insert_cue(no)
    local idx
    for i, cc in ipairs(seq:Children()) do
      local n = cue_no(cc)
      if n and n > no then idx = i; break end
    end
    local c = idx and seq:Insert(idx) or seq:Append("Cue")
    c:Set("No", fmt_cue(no))
    if math.abs((cue_no(c) or -1) - no) > 0.0005 then
      warnings[#warnings + 1] = string.format("Cue %s ließ sich nicht setzen (bekam %s)", fmt_cue(no), tostring(cue_no(c)))
    end
    taken[math.floor(cue_no(c) * 1000 + 0.5)] = true
    if cue_no(c) > max_no then max_no = cue_no(c) end
    return c
  end
  local function next_cue_after(no)
    local best
    for n_milli in pairs(taken) do
      local n = n_milli / 1000
      if n > no + 1e-9 and (not best or n < best) then best = n end
    end
    return best
  end
  for k, m in ipairs(markers) do
    local c = by_id[m.id]
    local mname = ma_name(m.name)
    if c then
      if c.name ~= mname then
        Cmd(string.format('Label Sequence %d Cue %s "%s"', seq.no, fmt_cue(cue_no(c)), mname))
        renamed = renamed + 1
      end
    else
      local hi
      for j = k + 1, #markers do
        local cj = by_id[markers[j].id]
        if cj then hi = cue_no(cj); break end
      end
      local no = (hi == nil or hi > prev) and choose_number(prev, hi, taken) or nil
      if not no then no = choose_number(max_no, nil, taken) end -- keine Lücke: hinten anhängen
      -- an der richtigen Stelle einfügen, damit die Reihenfolge stimmt
      c = insert_cue(no)
      c:Set("Note", prefix .. m.id)
      Cmd(string.format('Label Sequence %d Cue %s "%s"', seq.no, fmt_cue(cue_no(c)), mname))
      by_id[m.id] = c
      created = created + 1
    end
    prev = math.max(prev, cue_no(c))
    cues[k] = c

    -- Follow-Cue für Marker mit "++"
    if m.follow then
      local fid = m.id .. FOLLOW_SUFFIX
      local fc = by_id[fid]
      local fname = "++" .. mname
      if fc then
        if fc.name ~= fname then
          Cmd(string.format('Label Sequence %d Cue %s "%s"', seq.no, fmt_cue(cue_no(fc)), fname))
          renamed = renamed + 1
        end
      else
        local fno = follow_number(cue_no(c), next_cue_after(cue_no(c)), taken)
        if not fno then
          warnings[#warnings + 1] = string.format("Kein Platz für Follow-Cue nach Cue %s (\"%s\")", fmt_cue(cue_no(c)), m.name)
        else
          fc = insert_cue(fno)
          fc:Set("Note", prefix .. fid)
          Cmd(string.format('Label Sequence %d Cue %s "%s"', seq.no, fmt_cue(cue_no(fc)), fname))
          by_id[fid] = fc
          created = created + 1
        end
      end
      if fc then
        if not set_follow_trigger(fc) then
          warnings[#warnings + 1] = string.format("Cue %s: Trigger Follow ließ sich nicht setzen", fmt_cue(cue_no(fc)))
        end
        prev = math.max(prev, cue_no(fc))
        followed[m.id] = fc
      end
    end
  end

  -- Cues, deren Marker es nicht mehr gibt: bleiben stehen (könnten programmiert sein)
  local live = {}
  for _, m in ipairs(markers) do
    live[m.id] = true
    if m.follow then live[m.id .. FOLLOW_SUFFIX] = true end
  end
  local orphaned = 0
  for id in pairs(by_id) do if not live[id] then orphaned = orphaned + 1 end end
  return cues, created, renamed, orphaned, followed
end

---------------------------------------------------------------------------
-- Tracks
---------------------------------------------------------------------------

local function target_addr(track)
  local t = get_prop(track, "Target")
  if t and type(t) ~= "string" then
    local ok, a = pcall(function() return t:Addr() end)
    if ok then return a end
  end
  return nil
end

-- Gehört der Track diesem Projekt? Nur die Projekt-ID zählt: Tracks älterer Versionen (Notiz "ReaperSync")
-- können von jedem Projekt stammen und werden deshalb nie automatisch geleert.
local function is_ours(track, project)
  local o = read_owner(track)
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

local function cmd_events(track)
  local out = {}
  for _, rng in ipairs(children_of(track, "TimeRange")) do
    for _, sub in ipairs(children_of(rng, "CmdSubTrack")) do
      for _, e in ipairs(children_of(sub, "CmdEvent")) do out[#out + 1] = e end
    end
  end
  return out
end

local file_counter = 0
local function import_xml(obj, dir, text)
  file_counter = file_counter + 1
  local file = string.format("reapersync_%d.xml", file_counter % 50)
  if not write_file(dir, file, text) then return false end
  local ok, r = pcall(function() return obj:Import(dir, file) end)
  return ok and r
end

local function fill_events(track, dir, events)
  clear_cmd_events(track)
  import_xml(first_cmd_subtrack(track), dir, subtrack_xml(events))
  return count_events(track) == #events
end

-- MA registriert neu angelegte Objekte erst im nächsten Frame: kurz abgeben (nur im Plugin-Coroutine möglich)
local function settle(t) pcall(coroutine.yield, t or 0.05) end

-- Track für eine Sequenz holen oder anlegen (noch ohne Events)
local function ensure_track(ctx, seq, name)
  local track = ctx.by_target[seq:Addr()]
  if track then
    ctx.filled = ctx.filled + 1
  else
    track = ctx.new_track()
    import_xml(track, ctx.dir, track_xml(name, sequence_target(seq)))
    -- Der Pfad im XML hängt am Namen; passt er nicht (Sonderzeichen), Ziel direkt setzen
    if target_addr(track) ~= seq:Addr() then pcall(function() track:Set("Target", seq) end) end
    if target_addr(track) ~= seq:Addr() then
      ctx.warn(string.format("Track für Sequenz %d: Ziel ließ sich nicht setzen", seq.no))
    end
    ctx.by_target[seq:Addr()] = track
    ctx.added = ctx.added + 1
  end
  write_owner(track, ctx.project, "")
  local old = ctx.renamed[seq:Addr()]
  if old and track.name == old then pcall(function() track:Set("Name", seq.name) end) end
  ctx.touched[track:Addr()] = true
  return track
end

-- jobs: { {track=, events=, label=} } → schreibt alle, wiederholt Fehlschläge nach einer Pause
local function fill_all(ctx, jobs)
  local failed = {}
  for _, j in ipairs(jobs) do
    if not fill_events(j.track, ctx.dir, j.events) then failed[#failed + 1] = j end
  end
  for attempt = 1, 3 do
    if #failed == 0 then break end
    settle(0.1 * attempt)
    local again = {}
    for _, j in ipairs(failed) do
      if not fill_events(j.track, ctx.dir, j.events) then again[#again + 1] = j end
    end
    failed = again
  end
  for _, j in ipairs(failed) do
    ctx.warn(string.format("%s: %d von %d Events geschrieben", j.label, count_events(j.track), #j.events))
  end
end

---------------------------------------------------------------------------
-- Sync anwenden
---------------------------------------------------------------------------

-- TC-Slot: Set("-2") = Internal, "-1" = Link Selected, "0" = Slot 1, "1" = Slot 2 ...
-- Nachgelesen (in onPC 2.5.1 gemessen): 254 = Internal, 255 = Selected, 256 = Slot 1, 1 = Slot 2, 2 = Slot 3 ...
-- In onPC 2.5.1.1 an der MA-Oberfläche abgelesen (Wert setzen → Anzeige → gelesener Wert):
--   -2 → "No Slot" (254), -1 → <Internal> (255), 0 → <Selected> (256), n → TCSlot n (n), bis 16
local SLOT_VALUE = { internal = "-1", selected = "0" }
for i = 1, 16 do SLOT_VALUE[tostring(i)] = tostring(i) end

local function slot_label(got)
  local n = tonumber(got)
  if n == 254 or n == -2 then return "No Slot" end
  if n == 255 or n == -1 then return "Internal" end
  if n == 256 or n == 0 then return "Selected" end
  if n then return "Slot " .. n end
  return tostring(got)
end

local function slot_matches(got, want)
  local label = slot_label(got)
  if want == "internal" then return label == "Internal" end
  if want == "selected" then return label == "Selected" end
  return label == ("Slot " .. want)
end

-- Vor jeder Änderung: gehört ein Ziel einem anderen Projekt oder noch keinem (und hat schon Inhalt)?
local function find_conflicts(doc)
  local id = doc.project.id
  local dp = DataPool()
  local list = {}
  local function add(kind, no, obj, owner)
    list[#list + 1] = { kind = kind, no = no, name = tostring(obj.name), owner = owner and owner.project or nil }
  end
  local tc = dp.Timecodes[doc.tc.no]
  if tc then
    local o = read_owner(tc)
    if o then if o.id ~= id then add("Timecode", doc.tc.no, tc, o) end
    elseif count_events(tc) > 0 then add("Timecode", doc.tc.no, tc) end
  end
  local main_no = doc.main and doc.main.seq
  if main_no and dp.Sequences[main_no] then
    local seq = dp.Sequences[main_no]
    local o = read_owner(seq)
    if o then
      if o.id ~= id then add("Sequenz", main_no, seq, o) end
    else
      -- ohne Besitzer: Cues mit Inhalt schützen, außer sie gehören erkennbar zu den Markern dieses Projekts
      local mine, cues = {}, 0
      for _, m in ipairs(doc.main.markers or {}) do mine[m.id] = true end
      local known = false
      for _, c in ipairs(children_of(seq, "Cue")) do
        if cue_no(c) then
          cues = cues + 1
          local note = get_prop(c, "Note")
          local cid = type(note) == "string" and note:match("^" .. CFG.CUE_NOTE_PREFIX .. "(.-)%+?F?$") or nil
          if cid and mine[cid] then known = true end
        end
      end
      if cues > 0 and not known then add("Sequenz", main_no, seq) end
    end
  end
  for _, b in ipairs(doc.bumps or {}) do
    local seq = dp.Sequences[b.seq]
    local o = seq and read_owner(seq)
    if o and o.id ~= id then add("Sequenz", b.seq, seq, o) end
  end
  return list
end

-- Ganze Zahl im erlaubten Bereich (Nummern aus dem Netz nie ungeprüft in Befehle)
local function pool_no(v) return type(v) == "number" and v == math.floor(v) and v >= 1 and v <= 99999 end

local KNOWN_TRIGGERS = { Top = true, ["Go+"] = true, Goto = true, Temp = true, Flash = true, Swop = true, On = true, Off = true, Toggle = true }

-- Prüft ein Sync-Dokument aus dem Netz. Gibt nil oder eine Fehlermeldung zurück.
local function check_doc(doc)
  local p = doc.project
  if type(p) ~= "table" or type(p.id) ~= "string" or p.id == "" then return "Sync ohne Projekt-ID abgelehnt" end
  local tcd = doc.tc
  if type(tcd) ~= "table" or not tcd.no then return "Kein Ziel-Timecode gewählt" end
  if not pool_no(tcd.no) then return "Ungültige Timecode-Nummer " .. tostring(tcd.no) end
  for _, k in ipairs({ "offset", "duration", "slot_offset" }) do
    if tcd[k] ~= nil and (type(tcd[k]) ~= "number" or tcd[k] ~= tcd[k] or math.abs(tcd[k]) > 1e6) then return "Ungültige Zeitangabe " .. k end
  end
  local function times_ok(list, field)
    for _, e in ipairs(list or {}) do
      local t = field and e[field] or e[1]
      if type(t) ~= "number" or t ~= t or t < 0 or t > 1e6 then return false end
    end
    return true
  end
  if doc.main ~= nil then
    if type(doc.main) ~= "table" or not pool_no(doc.main.seq) then return "Ungültige Main-Sequenz" end
    if type(doc.main.markers or {}) ~= "table" or #(doc.main.markers or {}) > 5000 then return "Zu viele Marker" end
    if not times_ok(doc.main.markers, "t") then return "Ungültige Marker-Zeit" end
    for _, m in ipairs(doc.main.markers or {}) do
      if type(m.id) ~= "string" or m.id == "" then return "Marker ohne ID" end
    end
  end
  if type(doc.bumps or {}) ~= "table" or #(doc.bumps or {}) > 1000 then return "Zu viele Bumps" end
  for _, b in ipairs(doc.bumps or {}) do
    if not pool_no(b.seq) then return "Ungültige Bump-Sequenz " .. tostring(b.seq) end
    if b.cue ~= nil and (type(b.cue) ~= "number" or b.cue <= 0 or b.cue > 99999) then return "Ungültige Cue-Nummer" end
    if type(b.ev or {}) ~= "table" or #(b.ev or {}) > 20000 then return "Zu viele Events" end
    if not times_ok(b.ev) then return "Ungültige Event-Zeit" end
    for _, e in ipairs(b.ev or {}) do
      if not KNOWN_TRIGGERS[e[2]] then return "Unbekannter Trigger " .. tostring(e[2]) end
    end
  end
  return nil
end

local function apply(doc)
  named = {}
  local bad = check_doc(doc)
  if bad then return { ok = false, msg = bad } end
  local project = doc.project
  local tcd = doc.tc
  local tag = ma_name(doc.tag or "")

  -- Schutz: nichts ändern, solange ein Ziel einem anderen Projekt gehört
  if not doc.takeover then
    local conflicts = find_conflicts(doc)
    if #conflicts > 0 then
      local c = conflicts[1]
      local who = c.owner and ('gehört zu "' .. c.owner .. '"') or "gehört noch keinem Projekt und hat Inhalt"
      return { ok = false, conflict = true, conflicts = conflicts,
        msg = string.format('%s %d "%s" %s - nichts geändert', c.kind, c.no, c.name, who) }
    end
  end

  local result = { ok = true, warnings = {}, cues = {}, stats = {} }
  local W = result.warnings
  local dp = DataPool()
  local dir = GetPath("temp", true)

  -- Timecode holen oder anlegen
  local tc = dp.Timecodes[tcd.no]
  local tc_created = false
  local lists_changed = false -- Namen oder Besitzer in den Pools geändert: Reaper lädt die Listen neu
  if not tc then
    Cmd(string.format("Store Timecode %d /NoConfirm", tcd.no))
    tc = dp.Timecodes[tcd.no]
    if not tc then return { ok = false, msg = string.format("Timecode %s konnte nicht angelegt werden", tostring(tcd.no)) } end
    if ma_name(tcd.name) ~= "" then Cmd(string.format('Label Timecode %d "%s"', tcd.no, ma_name(tcd.name))) end
    import_xml(tc, dir, timecode_xml(tcd))
    tc_created = true
  end
  local tc_before = read_owner(tc)
  if tc_created or not tc_before or tc_before.id ~= project.id or tc_before.project ~= owner_text(project.name) then lists_changed = true end
  write_owner(tc, project, sync_name("Timecode", tcd.no, tc, tcd.name, doc.force_names or tc_created, nil, W))

  -- TC-Slot und Offset aus Reaper übernehmen (nur wenn dort nicht "Unverändert" gewählt ist)
  if tcd.slot then
    local want = SLOT_VALUE[tostring(tcd.slot)]
    if want then
      pcall(function() tc:Set("TCSlot", want) end)
      local got = tostring(get_prop(tc, "TCSlot"))
      if not slot_matches(got, tostring(tcd.slot)) then
        W[#W + 1] = string.format("TC-Slot %s ließ sich nicht setzen (MA meldet %s)", tostring(tcd.slot), slot_label(got))
      end
    end
  end
  if tcd.slot_offset then
    pcall(function() tc:Set("OffsetTCSlot", ma_time(math.max(0, tcd.slot_offset))) end)
    if math.abs(parse_ma_time(get_prop(tc, "OffsetTCSlot")) - tcd.slot_offset) > 0.05 then
      W[#W + 1] = string.format("Offset TC Slot %s ließ sich nicht setzen (MA meldet %s)", ma_time(tcd.slot_offset), tostring(get_prop(tc, "OffsetTCSlot")))
    end
  end

  -- Offset des Timecodes gilt; Reaper-Zeiten ggf. verschieben
  local shift = (tcd.offset or 0) - parse_ma_time(get_prop(tc, "OffsetTCSlot"))
  if math.abs(shift) < 0.5 then shift = 0
  else W[#W + 1] = string.format("Offset TC Slot weicht von Reaper ab, Events um %s verschoben", ma_time(math.abs(shift))) end
  local function at(t) return math.max(0, t + shift) end

  -- vorhandene Tracks nach Target; gibt es für eine Sequenz einen eigenen Track, hat er Vorrang
  local by_target, ours = {}, {}
  for _, g in ipairs(children_of(tc, "TrackGroup")) do
    for _, t in ipairs(children_of(g, "Track")) do
      local a = target_addr(t)
      local mine = is_ours(t, project)
      if a and (not by_target[a] or (mine and not is_ours(by_target[a], project))) then by_target[a] = t end
      if mine then ours[#ours + 1] = t end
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
  local ctx = {
    dir = dir, by_target = by_target, touched = {}, filled = 0, added = 0, project = project, renamed = {},
    warn = function(w) W[#W + 1] = w end,
    -- neuer Track: leere Standard-Tracks von MA (ohne Target, ohne Events) zuerst wiederverwenden
    new_track = function()
      local g = reaper_group()
      for _, t in ipairs(children_of(g, "Track")) do
        if not target_addr(t) and count_events(t) == 0 and not read_owner(t) then return t end
      end
      return g:Append("Track")
    end,
  }

  local expected, written = 0, 0

  -- Name, Tag und Besitz einer Sequenz setzen (Name zuerst: das Track-Target nutzt ihn)
  local tagged = 0
  local function claim_sequence(seq, no, desired, created, legacy_name)
    local old = seq.name
    local before = read_owner(seq)
    local managed = sync_name("Sequence", no, seq, desired, doc.force_names or created, legacy_name, W)
    if seq.name ~= old then ctx.renamed[seq:Addr()] = old end
    if created or seq.name ~= old or not before or before.id ~= project.id or before.project ~= owner_text(project.name) then
      lists_changed = true
    end
    if sync_tag(seq, no, tag, before and before.tag or "", W) then tagged = tagged + 1 end
    write_owner(seq, project, managed, tag)
  end

  local jobs = {}
  local main_job

  -- Main-Sequenz: Cues pflegen, Track sicherstellen
  if doc.main and doc.main.seq then
    local mn = doc.main
    local seq, created = get_sequence(mn.seq, W)
    if not seq then
      W[#W + 1] = string.format("Main-Sequenz %d fehlt", mn.seq)
    else
      if created then
        -- frisch angelegte Sequenz: automatisch erzeugten leeren Cue 1 entfernen
        for i, c in ipairs(seq:Children()) do
          if cue_no(c) == 1 and (get_prop(c, "Note") or "") == "" then pcall(function() seq:Delete(i) end) break end
        end
      end
      claim_sequence(seq, mn.seq, mn.name, created)
      local markers = mn.markers or {}
      local cues, c_new, c_ren, c_orph, followed = sync_main_cues(seq, markers, W)
      local trigger = (mn.trigger == "Goto") and "Goto" or "Go+"
      local order = {}
      for i = 1, #markers do order[i] = i end
      table.sort(order, function(a, b) return markers[a].t < markers[b].t end)
      local events = {}
      for k, i in ipairs(order) do events[k] = { t = at(markers[i].t), trigger = trigger, on = true } end
      main_job = { track = ensure_track(ctx, seq, seq.name), events = events, label = seq.name,
        cues = cues, order = order, markers = markers }
      jobs[#jobs + 1] = main_job
      for i, m in ipairs(markers) do
        result.cues[m.id] = fmt_cue(cue_no(cues[i]))
        if followed[m.id] then result.cues[m.id] = result.cues[m.id] .. " → " .. fmt_cue(cue_no(followed[m.id])) end
      end
      result.stats.main = { seq = seq.no, name = seq.name, markers = #markers, created = c_new, renamed = c_ren, orphaned = c_orph }
    end
  end

  -- Bumps: Tracks sicherstellen
  local missing = {}
  local main_no = doc.main and doc.main.seq
  for _, b in ipairs(doc.bumps or {}) do
    if b.seq == main_no then
      W[#W + 1] = string.format("Sequenz %d ist die Main-Sequenz und kann nicht zusätzlich als Bump dienen", b.seq)
    else
      local seq, created = get_sequence(b.seq, W)
      if not seq then
        missing[#missing + 1] = b.seq
      else
        claim_sequence(seq, b.seq, b.name, created, b.note)
        local events = {}
        for i, e in ipairs(b.ev or {}) do events[i] = { t = at(e[1]), trigger = e[2], on = e[3] == 1 } end
        jobs[#jobs + 1] = { track = ensure_track(ctx, seq, seq.name), events = events, label = seq.name, seq = seq, cue = b.cue }
      end
    end
  end
  if #missing > 0 then W[#W + 1] = "Sequenzen fehlen: " .. table.concat(missing, ", ") end

  -- Events schreiben (neue Objekte vorher kurz setzen lassen)
  if ctx.added > 0 then settle(0.1) end
  fill_all(ctx, jobs)

  -- Cue-Destinations setzen (MA löst sie im XML nicht über den Namen auf)
  if main_job then
    -- Events nach Zeit (MA liefert Sekunden als Text); bei gleicher Zeit bleibt die Import-Reihenfolge
    local evs = cmd_events(main_job.track)
    local pos = {}
    for i, e in ipairs(evs) do pos[e] = i end
    local function ev_t(e) local v = e.time; return tonumber(v) or parse_ma_time(v) end
    table.sort(evs, function(a, b)
      local ta, tb = ev_t(a), ev_t(b)
      if math.abs(ta - tb) > 1e-6 then return ta < tb end
      return pos[a] < pos[b]
    end)
    local dest_ok = 0
    for k, i in ipairs(main_job.order) do
      local ev = evs[k]
      if ev and pcall(function() ev:Set("CueDestination", main_job.cues[i]) end) then dest_ok = dest_ok + 1 end
    end
    if dest_ok ~= #main_job.markers then
      W[#W + 1] = string.format("Cue-Destination nur für %d von %d Markern gesetzt", dest_ok, #main_job.markers)
    end
  end
  for _, j in ipairs(jobs) do
    if j.cue then
      local target
      for _, c in ipairs(children_of(j.seq, "Cue")) do
        if cue_no(c) and math.abs(cue_no(c) - j.cue) < 0.0005 then target = c end
      end
      if target then
        for _, ev in ipairs(cmd_events(j.track)) do
          if ev.name == "Goto" then pcall(function() ev:Set("CueDestination", target) end) end
        end
      else
        W[#W + 1] = string.format("Sequenz %d: Cue %s für Goto fehlt", j.seq.no, fmt_cue(j.cue))
      end
    end
    expected = expected + #j.events
    written = written + count_events(j.track)
  end

  -- Tracks aus früheren Syncs, die jetzt nicht mehr vorkommen: leeren
  local emptied = 0
  for _, t in ipairs(ours) do
    if not ctx.touched[t:Addr()] and count_events(t) > 0 then clear_cmd_events(t); emptied = emptied + 1 end
  end

  result.stats.tc = { no = tcd.no, name = tc.name, created = tc_created, filled = ctx.filled, added = ctx.added, emptied = emptied,
    slot = slot_label(get_prop(tc, "TCSlot")), offset = tostring(get_prop(tc, "OffsetTCSlot")) }
  result.stats.events = written
  result.lists_changed = lists_changed or #named > 0 or nil
  if written ~= expected then
    result.ok = false
    result.msg = string.format("%d von %d Events im Timecode", written, expected)
  else
    result.msg = string.format("Timecode %d \"%s\": %d Events, %d Tracks befüllt, %d neu", tcd.no, tc.name, written, ctx.filled, ctx.added)
    if #named > 0 then result.msg = result.msg .. "; benannt: " .. table.concat(named, ", ") end
    if tagged > 0 then result.msg = result.msg .. string.format('; Tag "%s" an %d Sequenz%s', tag, tagged, tagged == 1 and "" or "en") end
    if tcd.slot or tcd.slot_offset then
      result.msg = result.msg .. string.format("; %s, Offset %s", result.stats.tc.slot, result.stats.tc.offset)
    end
  end
  return result
end

---------------------------------------------------------------------------
-- UDP-Server
---------------------------------------------------------------------------

local server = { running = false, sock = nil, syncs = {}, done = {}, done_order = {}, rebind = false, bound = nil, last_client = nil }
local MAX_PARTS, MAX_OPEN, MAX_DONE = 500, 8, 20 -- Grenzen gegen kaputte oder fremde Pakete

-- Schlüssel-Zustand (Sitzung, Zähler); neu, sobald sich der Schlüssel ändert
local function auth_state()
  if not server.auth or server.auth.key ~= CFG.KEY then server.auth = AUTH.new(CFG.KEY, tostring(server) .. tostring(myHandle)) end
  return server.auth
end

-- Text in Stücke teilen, deren fertiges Paket (encode(stück, i, n)) höchstens CFG.MAX_DGRAM Bytes hat.
-- JSON verdoppelt Anführungszeichen und Backslashes, dazu kommt die Signatur; deshalb wird gemessen statt geschätzt.
local function split_text(text, encode)
  local size = CFG.MAX_DGRAM - 1000
  while true do
    local parts, fits = {}, true
    for i = 1, math.max(1, #text), size do parts[#parts + 1] = text:sub(i, i + size - 1) end
    for i, p in ipairs(parts) do
      if #encode(p, i, #parts) > CFG.MAX_DGRAM then fits = false; break end
    end
    if fits or size <= 256 then return parts end
    size = math.floor(size * 0.75)
  end
end

-- Antwort senden (mit Schlüssel signiert, an die Sitzung peer gebunden);
-- eine große Antwort (z. B. Ergebnis mit vielen Markern) geht in Teilen ("result_part")
local function reply(ip, port, msg, peer)
  local st = auth_state()
  local packet = AUTH.pack(st, json, msg, peer, true)
  if #packet <= CFG.MAX_DGRAM then server.sock:sendto(AUTH.pack(st, json, msg, peer), ip, port); return end
  local function part(p, i, n) return { t = "result_part", id = msg.id, i = i, n = n, d = p } end
  local parts = split_text(json.encode(msg), function(p, i, n) return AUTH.pack(st, json, part(p, i, n), peer, true) end)
  for i, p in ipairs(parts) do server.sock:sendto(AUTH.pack(st, json, part(p, i, #parts), peer), ip, port) end
end

-- Hinweis ohne Signatur (nur Text für die Anzeige in Reaper, löst dort nichts aus)
local function reply_plain(ip, port, msg) server.sock:sendto(json.encode(msg), ip, port) end

-- Ratenbegrenzung für Syncs (Token-Eimer): Reaper sendet einen abgewiesenen Sync nach 2,5 s erneut
local function sync_allowed()
  local now = Time and Time() or os.clock()
  local b = server.bucket
  if not b then b = { tokens = CFG.SYNC_BURST, at = now }; server.bucket = b end
  b.tokens = math.min(CFG.SYNC_BURST, b.tokens + (now - b.at) * CFG.SYNC_PER_S)
  b.at = now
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
  local items, size, i = {}, 0, from + 1
  while i <= #all and size < 5500 do
    local o = read_owner(all[i][3])
    items[#items + 1] = o and { all[i][1], all[i][2], o.id, o.project } or { all[i][1], all[i][2] }
    size = size + #tostring(all[i][2]) + (o and 60 or 12)
    i = i + 1
  end
  return { t = "list", what = what, items = items, total = #all, next = (i <= #all) and (i - 1) or nil }
end

local function handle(data, ip, port)
  if CFG.ALLOW_IP ~= "" and ip ~= CFG.ALLOW_IP then return end
  local st = auth_state()
  local msg, why, hint = AUTH.unpack(st, json, data)
  if not msg then
    -- Auf ein hello ohne passenden Schlüssel antwortet MA mit einem Hinweis, damit Reaper ihn anzeigen kann.
    -- Alles andere ohne gültigen Schlüssel wird still verworfen.
    if hint and hint.t == "hello" and (why == "unsigned" or why == "bad_mac") then
      reply_plain(ip, port, { t = "auth", reason = why == "unsigned" and "key_required" or "bad_key" })
    end
    if why ~= "json" then dbg("Paket von %s verworfen: %s", tostring(ip), tostring(why)) end
    return
  end
  -- mit Schlüssel: Pakete aus einer früheren Sitzung dieses Servers gelten nicht (außer hello)
  if st.key ~= "" and msg.t ~= "hello" and msg.p ~= st.sid then return end
  local peer = type(msg.s) == "string" and msg.s or nil
  server.last_client = { ip = ip, port = port, time = Time and Time() or os.clock(), sid = peer }
  if msg.t == "hello" then
    reply(ip, port, { t = "hello", v = PROTOCOL, show = show_name(), ma = data_version(), plugin = VERSION, key = st.key ~= "" or nil }, peer)
  elseif msg.t == "list" then
    reply(ip, port, list_page(msg.what, math.max(0, math.floor(tonumber(msg.from) or 0))), peer)
  elseif msg.t == "sync" then
    local id = tostring(msg.id)
    if server.done[id] then reply(ip, port, server.done[id], peer); return end
    local n, i = msg.n, msg.i
    if type(n) ~= "number" or n ~= math.floor(n) or n < 1 or n > MAX_PARTS
        or type(i) ~= "number" or i ~= math.floor(i) or i < 1 or i > n or type(msg.d) ~= "string" then
      return
    end
    local s = server.syncs[id]
    if not s then
      local open = 0
      for _ in pairs(server.syncs) do open = open + 1 end
      if open >= MAX_OPEN then return end
      s = { n = n, parts = {}, got = 0, first = Time and Time() or os.clock() }
      server.syncs[id] = s
    end
    if s.n ~= n then return end
    if not s.parts[msg.i] then s.parts[msg.i] = msg.d; s.got = s.got + 1 end
    s.ip, s.port, s.last = ip, port, (Time and Time() or os.clock())
    if s.got == s.n then
      server.syncs[id] = nil
      if not sync_allowed() then
        dbg("Sync %s abgewiesen: zu viele Syncs in kurzer Zeit", id)
        return
      end
      local okd, doc = pcall(json.decode, table.concat(s.parts))
      local res
      if not okd or type(doc) ~= "table" then
        res = { ok = false, msg = "Sync-Daten unlesbar" }
      elseif doc.v ~= PROTOCOL then
        res = { ok = false, msg = string.format("Protokoll %s passt nicht zu Plugin %s", tostring(doc.v), VERSION) }
      else
        local okA, r = pcall(apply, doc)
        res = okA and r or { ok = false, msg = "Fehler: " .. tostring(r) }
      end
      res.t, res.id = "result", id
      server.done[id] = res
      server.done_order[#server.done_order + 1] = id
      if #server.done_order > MAX_DONE then server.done[table.remove(server.done_order, 1)] = nil end
      reply(ip, port, res, peer)
      if res.ok then log("%s", res.msg) else err("%s", tostring(res.msg)) end
      for _, w in ipairs(res.warnings or {}) do log("Hinweis: %s", w) end
    end
  end
end

-- fehlende Teile eines unvollständigen Syncs anfordern
local function check_incomplete()
  local now = Time and Time() or os.clock()
  for id, s in pairs(server.syncs) do
    if now - s.last > 0.6 then
      local miss = {}
      for i = 1, s.n do if not s.parts[i] then miss[#miss + 1] = i end end
      reply(s.ip, s.port, { t = "missing", id = id, parts = miss })
      s.last = now
      if now - s.first > 20 then server.syncs[id] = nil end
    end
  end
end

---------------------------------------------------------------------------
-- Netzwerk-Einstellungen (in der Show gespeichert, damit sie mit der Show reisen)
---------------------------------------------------------------------------

local VAR_PREFIX = "ReaperSync_"

local function load_settings()
  local ok, vars = pcall(GlobalVars)
  if not ok or not vars then return end
  local function get(k) local o, v = pcall(GetVar, vars, VAR_PREFIX .. k); return o and v or nil end
  local port = tonumber(get("Port"))
  if port and port >= 1 and port <= 65535 then CFG.PORT = math.floor(port) end
  local ip = get("BindIP")
  if type(ip) == "string" and ip:match("^%d+%.%d+%.%d+%.%d+$") then CFG.BIND_IP = ip end
  local key = get("Key")
  if type(key) == "string" then CFG.KEY = key end
  local allow = get("AllowIP")
  if type(allow) == "string" and (allow == "" or allow:match("^%d+%.%d+%.%d+%.%d+$")) then CFG.ALLOW_IP = allow end
end

local function save_settings()
  local ok, vars = pcall(GlobalVars)
  if not ok or not vars then return end
  pcall(SetVar, vars, VAR_PREFIX .. "Port", tostring(CFG.PORT))
  pcall(SetVar, vars, VAR_PREFIX .. "BindIP", CFG.BIND_IP)
  pcall(SetVar, vars, VAR_PREFIX .. "AllowIP", CFG.ALLOW_IP)
  pcall(SetVar, vars, VAR_PREFIX .. "Key", CFG.KEY)
end

local function valid_ip(s) return type(s) == "string" and s:match("^(%d+)%.(%d+)%.(%d+)%.(%d+)$") ~= nil end

-- IPv4-Adressen dieses Rechners: alle, lokal, über den Hostnamen und das Interface mit der Standardroute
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
local function release_stale_socket()
  local old = rawget(_G, GLOBAL_SOCK)
  if old and old ~= server.sock then pcall(function() old:close() end) end
  rawset(_G, GLOBAL_SOCK, nil)
end

local function bind_socket(ip, port)
  release_stale_socket()
  local sock = socket.udp4 and socket.udp4() or socket.udp()
  local ok, e = sock:setsockname(ip, port)
  if not ok then sock:close(); return nil, e end
  sock:settimeout(0)
  rawset(_G, GLOBAL_SOCK, sock)
  return sock
end

---------------------------------------------------------------------------
-- Server-Schleife
---------------------------------------------------------------------------

local function serve()
  local sock, e = bind_socket(CFG.BIND_IP, CFG.PORT)
  if not sock then
    err("%s:%d nicht verfügbar (%s). Einstellungen: Plugin \"%s\"", CFG.BIND_IP, CFG.PORT, tostring(e), tostring(pluginName))
    return
  end
  server.sock, server.running, server.rebind = sock, true, false
  server.bound = { ip = CFG.BIND_IP, port = CFG.PORT }
  log("Server läuft auf %s:%d (UDP), Schlüssel %s. Einstellungen/Stoppen: Plugin \"%s\"", CFG.BIND_IP, CFG.PORT,
    CFG.KEY ~= "" and "an" or "aus", tostring(pluginName))
  while server.running do
    local why = superseded()
    if why then
      log("Server beendet: %s.", why)
      break
    end
    if server.rebind then
      server.rebind = false
      local ns, ne = bind_socket(CFG.BIND_IP, CFG.PORT)
      if ns then
        server.sock:close()
        server.sock = ns
        server.bound = { ip = CFG.BIND_IP, port = CFG.PORT }
        log("Server neu gebunden auf %s:%d.", CFG.BIND_IP, CFG.PORT)
      else
        err("%s:%d nicht verfügbar (%s) - bleibe auf %s:%d.", CFG.BIND_IP, CFG.PORT, tostring(ne), server.bound.ip, server.bound.port)
        CFG.BIND_IP, CFG.PORT = server.bound.ip, server.bound.port
        save_settings()
      end
    end
    for _ = 1, 100 do
      local data, ip, port = server.sock:receivefrom(65535) -- ohne Größe liest LuaSocket nur 8192 Bytes
      if not data then break end
      local okh, eh = pcall(handle, data, ip, port)
      if not okh then err("%s", tostring(eh)) end
    end
    check_incomplete()
    coroutine.yield(0.02)
  end
  server.sock:close()
  server.sock, server.bound = nil, nil
  log("Server gestoppt.")
end

---------------------------------------------------------------------------
-- Dialog
---------------------------------------------------------------------------

local CMD = { CANCEL = 0, APPLY = 1, STOP = 2, SAVE = 3, MACROS = 4 }
local create_macros -- weiter unten definiert

local function status_text()
  local lines = {}
  if server.running and server.bound then
    lines[#lines + 1] = string.format("Status: läuft auf %s:%d (UDP)", server.bound.ip, server.bound.port)
  else
    lines[#lines + 1] = "Status: gestoppt"
  end
  local c = server.last_client
  if c then
    local now = Time and Time() or os.clock()
    lines[#lines + 1] = string.format("Reaper zuletzt: %s vor %d s", c.ip, math.floor(now - c.time + 0.5))
  else
    lines[#lines + 1] = "Reaper zuletzt: noch keine Verbindung"
  end
  lines[#lines + 1] = string.format("Plugin %s · Protokoll %d · Schlüssel %s", VERSION, PROTOCOL, CFG.KEY ~= "" and "an" or "aus")
  lines[#lines + 1] = ""
  lines[#lines + 1] = "In Reaper als Ziel eintragen: IP dieses Rechners und den Port."
  lines[#lines + 1] = "\"Eigene IP\" überschreibt die Interface-Auswahl."
  return table.concat(lines, "\n")
end

-- Ergebnis des Dialogs in die Einstellungen übernehmen. Gibt (ok, Fehlermeldung) zurück.
local function apply_dialog(res, ifaces)
  local inputs, selectors = res.inputs or {}, res.selectors or {}
  local port = tonumber(inputs["Port"])
  if not port or port < 1 or port > 65535 or port ~= math.floor(port) then
    return false, string.format("Ungültiger Port: %s", tostring(inputs["Port"]))
  end
  local custom = (inputs["Eigene IP"] or ""):gsub("%s", "")
  local bind
  if custom ~= "" then
    if not valid_ip(custom) then return false, "Ungültige eigene IP: " .. custom end
    bind = custom
  else
    local sel = selectors["Interface"]
    bind = sel and ifaces[sel] and ifaces[sel].ip or CFG.BIND_IP
  end
  local allow = (inputs["Nur von Reaper-IP"] or ""):gsub("%s", "")
  if allow ~= "" and not valid_ip(allow) then return false, "Ungültige Reaper-IP: " .. allow end
  local key = inputs["Schlüssel"]
  key = key == nil and CFG.KEY or tostring(key):gsub("^%s+", ""):gsub("%s+$", "")
  if key ~= "" and #key < 8 then return false, "Schlüssel: mindestens 8 Zeichen (leer = ohne Schlüssel)" end
  CFG.PORT, CFG.BIND_IP, CFG.ALLOW_IP, CFG.KEY = math.floor(port), bind, allow, key
  save_settings()
  return true
end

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
  local res = MessageBox({
    title = "ReaperSync - Netzwerk",
    icon = "object_smart",
    backColor = "Window.Plugins",
    message = status_text(),
    commands = commands,
    selectors = { { name = "Interface", selectedValue = selected, type = 1, values = values } },
    inputs = {
      { name = "Port", value = tostring(CFG.PORT), whiteFilter = "0123456789", vkPlugin = "NumericInput", maxTextLength = 5 },
      { name = "Eigene IP", value = "", whiteFilter = "0123456789.", vkPlugin = "IP4Prefix", maxTextLength = 15 },
      { name = "Nur von Reaper-IP", value = CFG.ALLOW_IP, whiteFilter = "0123456789.", vkPlugin = "IP4Prefix", maxTextLength = 15 },
      { name = "Schlüssel", value = CFG.KEY, maxTextLength = 64 },
    },
    autoCloseOnInput = false,
  })
  if not res or not res.success or res.result == CMD.CANCEL then return nil end
  if res.result == CMD.STOP then return "stop" end
  if res.result == CMD.MACROS then
    local ok, text = create_macros()
    if not ok then err("%s", text) end
    return nil
  end
  local ok, e = apply_dialog(res, ifaces)
  if not ok then
    err("%s - nichts geändert.", e)
    return nil
  end
  if res.result == CMD.SAVE then
    log("Gespeichert: %s:%d%s", CFG.BIND_IP, CFG.PORT, CFG.ALLOW_IP ~= "" and (" (nur von " .. CFG.ALLOW_IP .. ")") or "")
    return nil
  end
  return "apply"
end

---------------------------------------------------------------------------
-- Reaper fernsteuern (Transport) und passende Macros anlegen
---------------------------------------------------------------------------

-- Befehl im Plugin-Aufruf → Aktion, die das Reaper-Skript ausführt
local REAPER_CMDS = {
  { arg = "PLAYPAUSE", action = "playpause", name = "Reaper Play/Pause" },
  { arg = "FORWARD",   action = "forward",   name = "Reaper vor" },
  { arg = "BACK",      action = "back",      name = "Reaper zurück" },
}

-- Sendet einen Transport-Befehl an den Reaper-Rechner, der sich zuletzt gemeldet hat
local function send_reaper(arg)
  local cmd
  for _, c in ipairs(REAPER_CMDS) do if c.arg == arg then cmd = c end end
  if not cmd then err("Unbekannter Reaper-Befehl %s (PLAYPAUSE, FORWARD, BACK)", tostring(arg)); return false end
  if not (server.running and server.sock) then err("Server läuft nicht - Reaper kann nicht erreicht werden."); return false end
  local c = server.last_client
  local now = Time and Time() or os.clock()
  if not c or now - c.time > 10 then err("Reaper ist nicht verbunden."); return false end
  server.sock:sendto(AUTH.pack(auth_state(), json, { t = "transport", cmd = cmd.action }, c.sid), c.ip, c.port)
  dbg("Reaper: %s → %s", cmd.action, c.ip)
  return true
end

local function macro_xml(name, command)
  return xml_doc(function(add)
    add(string.format('  <Macro Name="%s">', esc(name)))
    add(string.format('    <MacroLine Command="%s"/>', esc(command)))
    add('  </Macro>')
  end)
end

-- Legt die Reaper-Macros an bzw. aktualisiert gleichnamige. Gibt (ok, Text) zurück.
function create_macros()
  local pool = DataPool().Macros
  local by_name, used = {}, {}
  for _, m in ipairs(pool:Children() or {}) do
    local ok, no, name = pcall(function() return m.no, m.name end)
    if ok and no then used[no] = true; by_name[name] = m end
  end
  -- erster freier Block für die noch fehlenden Macros
  local missing = 0
  for _, c in ipairs(REAPER_CMDS) do if not by_name[c.name] then missing = missing + 1 end end
  local start = 1
  while missing > 0 do
    local free = true
    for k = 0, missing - 1 do if used[start + k] then free = false; break end end
    if free then break end
    start = start + 1
  end
  local dir = GetPath("temp", true)
  local made, updated, failed = {}, {}, {}
  local plugin = tostring(pluginName or "ReaperSync")
  for _, c in ipairs(REAPER_CMDS) do
    local command = string.format('Plugin "%s" "REAPER %s"', plugin, c.arg)
    local m = by_name[c.name]
    local no
    if m then
      for i = m:Count(), 1, -1 do pcall(function() m:Delete(i) end) end
      no = m.no
      updated[#updated + 1] = no
    else
      no = start
      start = start + 1
      pcall(function() pool:Create(no) end)
      if not pool[no] then Cmd(string.format("Store Macro %d /NoConfirm", no)) end
      m = pool[no]
      if m then made[#made + 1] = no end
    end
    if m then
      import_xml(m, dir, macro_xml(c.name, command))
      if m:Count() < 1 then failed[#failed + 1] = c.name end
    else
      failed[#failed + 1] = c.name
    end
  end
  local parts = {}
  if #made > 0 then parts[#parts + 1] = "angelegt: Macro " .. table.concat(made, ", ") end
  if #updated > 0 then parts[#parts + 1] = "aktualisiert: Macro " .. table.concat(updated, ", ") end
  if #failed > 0 then return false, "Macros fehlgeschlagen: " .. table.concat(failed, ", ") end
  local text = "Reaper-Macros " .. table.concat(parts, "; ")
  log("%s", text)
  return true, text
end

---------------------------------------------------------------------------
-- Eigener Dialog aus MA-UI-Elementen (BaseInput im ScreenOverlay)
---------------------------------------------------------------------------

local UI = { open = false }

local function fixed_rows(obj, sizes)
  obj.Rows = #sizes
  for i, h in ipairs(sizes) do
    obj[1][i].SizePolicy = "Fixed"
    obj[1][i].Size = h
  end
end

local function label(parent, anchors, text, align)
  local l = parent:Append("UIObject")
  l.Anchors, l.Text = anchors, text
  l.HasHover = "No"
  l.TextAlignmentH = align or "Left"
  return l
end

local function line_edit(parent, anchors, content, opts)
  local e = parent:Append("LineEdit")
  e.Anchors, e.Content = anchors, content or ""
  e.Filter = opts.filter or ""
  e.MaxTextLength = opts.max or 0
  e.EmptyText = opts.empty or ""
  e.VKPluginName = opts.vk or ""
  e.TextAlignmentH = "Left"
  return e
end

-- Öffnet den Dialog und wartet, bis er geschlossen ist. Rückgabe wie settings_dialog: nil | "stop" | "apply"
local function custom_dialog()
  local ifaces = local_interfaces()
  local selected = 1
  for i, it in ipairs(ifaces) do if it.ip == CFG.BIND_IP then selected = i end end

  local disp = GetFocusDisplay()
  local overlay = disp.ScreenOverlay
  local base = overlay:Append("BaseInput")
  base.Name = "ReaperSyncDialog"
  local IF_ROW, FIELD_ROW = 44, 50
  local frame_h = 70 + 36 + #ifaces * IF_ROW + 4 * FIELD_ROW + 24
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
  local rows = { 70, 36 }
  for _ = 1, #ifaces do rows[#rows + 1] = IF_ROW end
  for _ = 1, 4 do rows[#rows + 1] = FIELD_ROW end
  rows[#rows + 1] = 24
  fixed_rows(fr, rows)

  local status = label(fr, "0,0,1,0", "", "Left")
  label(fr, "0,1,1,1", "Interface", "Left")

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
  local r = 2 + #ifaces
  label(fr, string.format("0,%d", r), "Eigene IP (optional)")
  local own = line_edit(fr, string.format("1,%d", r), "", { filter = "0123456789.", max = 15, empty = "überschreibt die Auswahl", vk = "IP4Prefix" })
  label(fr, string.format("0,%d", r + 1), "Port")
  local port = line_edit(fr, string.format("1,%d", r + 1), tostring(CFG.PORT), { filter = "0123456789", max = 5, vk = "NumericInput" })
  label(fr, string.format("0,%d", r + 2), "Nur von Reaper-IP")
  local allow = line_edit(fr, string.format("1,%d", r + 2), CFG.ALLOW_IP, { filter = "0123456789.", max = 15, empty = "alle zulassen", vk = "IP4Prefix" })
  label(fr, string.format("0,%d", r + 3), "Schlüssel")
  local keyf = line_edit(fr, string.format("1,%d", r + 3), CFG.KEY, { max = 64, empty = "leer = ohne Schlüssel (mind. 8 Zeichen)" })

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
  local function collect()
    return {
      inputs = { ["Port"] = port.Content, ["Eigene IP"] = own.Content, ["Nur von Reaper-IP"] = allow.Content, ["Schlüssel"] = keyf.Content },
      selectors = { Interface = selected },
    }
  end
  signalTable.ReaperSyncIface = function(caller)
    for i, cb in ipairs(boxes) do
      if cb == caller then selected = i end
      cb.State = (cb == caller) and 1 or 0
    end
  end
  local function try_apply(kind)
    local ok, e = apply_dialog(collect(), ifaces)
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
    local lines = {}
    if errmsg then lines[1] = "Fehler: " .. errmsg
    elseif info then lines[1] = info
    elseif server.running and server.bound then lines[1] = string.format("Status: läuft auf %s:%d (UDP)", server.bound.ip, server.bound.port)
    else lines[1] = "Status: gestoppt" end
    local c = server.last_client
    if c then
      local now = Time and Time() or os.clock()
      lines[2] = string.format("Reaper zuletzt: %s vor %d s   ·   Plugin %s", c.ip, math.floor(now - c.time + 0.5), VERSION)
    else
      lines[2] = string.format("Reaper: noch keine Verbindung   ·   Plugin %s", VERSION)
    end
    lines[2] = lines[2] .. "   ·   Schlüssel " .. (CFG.KEY ~= "" and "an" or "aus")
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
  UI.open = false
  if IsObjectValid(base) then pcall(function() overlay:Remove(base:Index()) end) end
  if IsObjectValid(base) then pcall(function() overlay:ClearUIChildren() end) end

  if action == "save" then
    log("Gespeichert: %s:%d%s", CFG.BIND_IP, CFG.PORT, CFG.ALLOW_IP ~= "" and (" (nur von " .. CFG.ALLOW_IP .. ")") or "")
    return nil
  end
  return action
end

-- Plugin "ReaperSync"          → Dialog (Interface, Port, Start/Stop; eigener MA-Dialog, sonst MessageBox)
-- Plugin "ReaperSync" "START"  → Server ohne Dialog starten (z. B. im Startup-Macro)
-- Plugin "ReaperSync" "STOP"   → Server beenden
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
    UI.open = false
    dbg("Eigener Dialog nicht verfügbar (%s), nutze MessageBox.", tostring(action))
    pcall(function() GetFocusDisplay().ScreenOverlay:ClearUIChildren() end)
    action = settings_dialog()
  end
  if action == "stop" then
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

-- Test-Hook (tests/test_v2.lua); in MA immer nil
if REAPERSYNC_TEST then
  REAPERSYNC_TEST.apply, REAPERSYNC_TEST.handle, REAPERSYNC_TEST.server, REAPERSYNC_TEST.CFG = apply, handle, server, CFG
  REAPERSYNC_TEST.choose_number, REAPERSYNC_TEST.parse_ma_time = choose_number, parse_ma_time
  REAPERSYNC_TEST.Main, REAPERSYNC_TEST.apply_dialog, REAPERSYNC_TEST.local_interfaces = Main, apply_dialog, local_interfaces
  REAPERSYNC_TEST.load_settings, REAPERSYNC_TEST.custom_dialog = load_settings, custom_dialog
  REAPERSYNC_TEST.create_macros, REAPERSYNC_TEST.send_reaper = create_macros, send_reaper
  REAPERSYNC_TEST.slot_matches, REAPERSYNC_TEST.slot_label = slot_matches, slot_label
  REAPERSYNC_TEST.read_owner, REAPERSYNC_TEST.write_owner = read_owner, write_owner
  REAPERSYNC_TEST.ma_name, REAPERSYNC_TEST.settings_dialog = ma_name, settings_dialog
  REAPERSYNC_TEST.split_text, REAPERSYNC_TEST.reply = split_text, reply
  REAPERSYNC_TEST.AUTH, REAPERSYNC_TEST.auth_state = AUTH, auth_state
end

return Main
