-- tests/protocol_test.lua: gemeinsames Protokoll (ma3ts/protocol.lua) und seine Kopie im Plugin
local protocol = require("ma3ts.protocol")
local json = require("ma3ts.json")
local T = require("lib")
local check, eq = T.check, T.eq

---------------------------------------------------------------- SHA-256 und HMAC (offizielle Prüfvektoren)
eq(protocol.sha256_hex("abc"), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad", "SHA-256 abc")
eq(protocol.sha256_hex(""), "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855", "SHA-256 leer")
eq(protocol.sha256_hex(string.rep("a", 1000)), "41edece42d63e8d9bf515a9ba6932e1c20cbc9f5a5d134645adb5db1b9737ea3", "SHA-256 1000 a")
eq(protocol.hmac_hex("Jefe", "what do ya want for nothing?"), "5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843", "HMAC RFC 4231 Fall 2")
eq(protocol.hmac_hex(string.rep("\170", 131), "Test Using Larger Than Block-Size Key - Hash Key First"),
  "60e431591ee0b67f0d8a26aacbf5b77f8e0bc6213728c5140546040f0ee37f54", "HMAC RFC 4231 Fall 6 (langer Schlüssel)")

---------------------------------------------------------------- Das Plugin enthält genau diese Datei
do
  local function read(p) local f = assert(io.open(p)); local s = f:read("a"); f:close(); return s end
  local embedded = read("grandma3/ReaperSync.lua"):match("local PROTOCOL = %(function%(%)\n(.-)end%)%(%)\n%-%- END ma3ts/protocol.lua")
  check(embedded == read("reaper/ma3ts/protocol.lua"), "Plugin-Kopie von protocol.lua ist aktuell (sonst: lua tools/embed_shared.lua)")
end

---------------------------------------------------------------- Pakete mit Schlüssel
do
  local r, m = protocol.session("geheim-123", "r"), protocol.session("geheim-123", "m")
  local pk = protocol.pack(r, json, { t = "sync", id = "x" }, m.sid)
  check(pk:sub(1, 4) == "RS1 ", "Paket mit Signatur")
  local got = protocol.unpack(m, json, pk)
  check(got and got.t == "sync" and got.p == m.sid and got.s == r.sid, "gültiges Paket angenommen")
  local again, why = protocol.unpack(m, json, pk)
  eq(again, nil, "dasselbe Paket ein zweites Mal abgewiesen"); eq(why, "replay", "Grund: Wiederholung")
  eq(select(2, protocol.unpack(m, json, (pk:gsub('"x"', '"y"')))), "bad_mac", "verändertes Paket abgewiesen")
  local other = protocol.session("anderer-schluessel", "o")
  eq(select(2, protocol.unpack(m, json, protocol.pack(other, json, { t = "sync" }, m.sid))), "bad_mac", "falscher Schlüssel abgewiesen")
  eq(select(2, protocol.unpack(m, json, json.encode({ t = "sync" }))), "unsigned", "Paket ohne Signatur abgewiesen")
  local p1, p2 = protocol.pack(r, json, { t = "a" }, m.sid), protocol.pack(r, json, { t = "b" }, m.sid)
  check(protocol.unpack(m, json, p2) and protocol.unpack(m, json, p1), "vertauschte Reihenfolge im Fenster angenommen")
  local old = protocol.pack(r, json, { t = "alt" }, m.sid)
  for _ = 1, protocol.WINDOW + 5 do protocol.unpack(m, json, protocol.pack(r, json, { t = "n" }, m.sid)) end
  eq(select(2, protocol.unpack(m, json, old)), "replay", "zu altes Paket abgewiesen")
  local plain = protocol.session("", "p")
  check(protocol.unpack(plain, json, pk) ~= nil, "ohne eigenen Schlüssel: signiertes Paket lesbar")
  check(protocol.unpack(plain, json, json.encode({ t = "x" })) ~= nil, "ohne eigenen Schlüssel: reines JSON lesbar")
end

---------------------------------------------------------------- Teilen und Zusammensetzen
do
  for _, key in ipairs({ "", "geheim-123" }) do
    local st, rx = protocol.session(key, "a"), protocol.session(key, "b")
    local label = key == "" and " (ohne Schlüssel)" or " (mit Schlüssel)"
    -- viele Anführungszeichen und Backslashes: JSON verdoppelt sie beim Einpacken
    local nasty = string.rep('{"a":"\\\\x\\\\y","b":"q"},', 900)
    local msg = { t = "sync", id = "s1", doc = { blob = nasty } }
    local parts = protocol.split(st, json, msg, rx.sid)
    check(#parts > 1, "große Nachricht geteilt" .. label)
    local asm, full = protocol.assembler(), nil
    for i = #parts, 1, -1 do
      local packet = protocol.pack(st, json, parts[i], rx.sid)
      check(#packet <= protocol.MAX_DGRAM, "Paket ≤ " .. protocol.MAX_DGRAM .. " Bytes" .. label .. " (" .. #packet .. ")")
      local m = protocol.unpack(rx, json, packet)
      full = full or asm:add(json, m, 0)
    end
    check(full and full.doc.blob == nasty and full.id == "s1", "Teile in beliebiger Reihenfolge ergeben die Nachricht" .. label)
    local small = protocol.split(st, json, { t = "hello" }, rx.sid)
    check(#small == 1 and small[1].t == "hello", "kleine Nachricht bleibt ganz" .. label)
  end

  -- {"t":"x"} in zwei Teilen
  local function part(id, i, d, n) return { t = "part", id = id, i = i, n = n or 2, d = d } end
  local asm = protocol.assembler()
  eq(asm:add(json, part("x", 1, '{"t":', 1e9), 0), nil, "riesige Teilezahl ignoriert")
  eq(asm:add(json, part("x", 0, '{"t":'), 0), nil, "Teil 0 ignoriert")
  eq(asm:add(json, part("x", 1, 5), 0), nil, "Nicht-Text ignoriert")
  eq(asm:add(json, part("x", 2, '"x"}'), 0), nil, "ungültige Teile zählen nicht")
  local whole = asm:add(json, part("x", 1, '{"t":'), 0)
  check(whole and whole.t == "x", "mit gültigem Teil 1 vollständig")

  -- begrenzt offene Nachrichten; nach PART_TIMEOUT werden sie verworfen und neue passen wieder
  local full = protocol.assembler()
  for i = 1, protocol.MAX_OPEN do full:add(json, part("o" .. i, 1, '{"t":'), 0) end
  full:add(json, part("neu", 1, '{"t":'), 1)
  eq(full:add(json, part("neu", 2, '"x"}'), 1), nil, "bei " .. protocol.MAX_OPEN .. " offenen Nachrichten keine weitere")
  local t = protocol.PART_TIMEOUT + 1
  full:add(json, part("neu", 1, '{"t":'), t)
  local late = full:add(json, part("neu", 2, '"x"}'), t)
  check(late and late.t == "x", "nach dem Zeitlimit wieder Platz, ohne stale()")

  -- Nachrichten ohne id: jede Teilung bekommt eine eigene id (Listen-Seiten kollidieren nicht)
  local st = protocol.session("", "a")
  local big = { t = "list", what = "seq", items = { string.rep("y", 20000) } }
  local p1, p2 = protocol.split(st, json, big, nil), protocol.split(st, json, big, nil)
  check(#p1 > 1 and p1[1].id ~= p2[1].id, "zwei Teilungen ohne id: verschiedene ids")
  local s3 = protocol.split(st, json, { t = "sync", id = "s9", doc = { blob = string.rep("z", 20000) } }, nil)
  eq(s3[1].id, "s9", "Teilung mit id behält sie (für Nachforderungen)")

  -- fehlende Teile melden, nach PART_TIMEOUT verwerfen
  local a2, asked = protocol.assembler(), {}
  a2:add(json, { t = "part", id = "m", i = 2, n = 3, d = "b" }, 0, "von")
  a2:stale(0.3, 0.6, function(id) asked[#asked + 1] = id end)
  eq(#asked, 0, "vor 0,6 s keine Nachforderung")
  a2:stale(1, 0.6, function(id, miss, from) asked[#asked + 1] = id .. ":" .. table.concat(miss, ",") .. ":" .. from end)
  eq(asked[1], "m:1,3:von", "fehlende Teile 1 und 3 nachgefordert")
  asked = {}
  a2:stale(protocol.PART_TIMEOUT + 1, 0.6, function(id) asked[#asked + 1] = id end)
  eq(#asked, 0, "nach dem Zeitlimit verworfen: keine Nachforderung mehr")
end

---------------------------------------------------------------- Schlüssel
do
  eq(protocol.key_problem(""), nil, "leer = ohne Schlüssel")
  eq(protocol.key_problem(string.rep("k", protocol.KEY_MIN)), nil, "Mindestlänge reicht")
  check(protocol.key_problem(string.rep("k", protocol.KEY_MIN - 1)) ~= nil, "zu kurz")
  check(protocol.key_problem(string.rep("k", protocol.KEY_MAX + 1)) ~= nil, "zu lang")
end

---------------------------------------------------------------- Cue-Zeiten: wer hat geändert?
do
  local CT = protocol.OUT_FOLLOWS_IN
  check(protocol.time_is({ i = 2, o = CT }, 2), "In 2, Out folgt In")
  check(protocol.time_is({ i = 2.003, o = 2 }, 2), "Out getrennt, aber gleich (Toleranz)")
  check(not protocol.time_is({ i = 2, o = 5 }, 2), "Out getrennt und anders")
  check(not protocol.time_is({ i = "Master 1", o = CT }, 2), "Timing-Master ist keine Zahl")
  check(not protocol.time_is(nil, 2) and not protocol.time_is({ i = 2, o = CT }, nil), "ohne Wert nie gleich")
  local ma3 = { i = 3, o = CT }
  eq(protocol.time_action(nil, ma3, 2), "same", "Reaper verwaltet die Zeit nicht")
  eq(protocol.time_action(3, ma3, 2), "same", "gleich: nichts zu tun (auch nach Übernehmen)")
  eq(protocol.time_action(4, ma3, nil), "write", "nichts gemerkt: Reaper schreibt")
  eq(protocol.time_action(4, ma3, 3), "write", "MA wie zuletzt geschrieben: Reaper schreibt")
  eq(protocol.time_action(2, ma3, 2), "drift", "MA geändert, Reaper nicht")
  eq(protocol.time_action(4, ma3, 2), "drift", "beide geändert: MA bleibt")
  eq(protocol.time_action(4, ma3, 2, true), "write", "überschreiben auf Wunsch")
  local doc = { v = protocol.VERSION, project = { id = "{P}" }, tc = { no = 1 }, force_times = { "{A}" } }
  eq(protocol.check_doc(doc), nil, "Dokument mit force_times angenommen")
  doc.force_times = { "" }
  check(protocol.check_doc(doc) ~= nil, "force_times ohne Marker-ID abgelehnt")
end
