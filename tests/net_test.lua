-- tests/net_test.lua: Reaper-Netzwerkmodul (ma3ts/net.lua) gegen das Plugin, über nachgebaute Sockets
local protocol = require("ma3ts.protocol")
local json = require("ma3ts.json")
local core = require("ma3ts.core")
local netlib = require("ma3ts.net")
local T = require("lib")
local check, eq = T.check, T.eq
local mock = require("ma_mock")
local MA, reset = mock.MA, mock.reset

local clock = 5000
_G.Time = function() return clock end
local P = mock.load_plugin()

-- Pakete von MA an Reaper landen im Eingang des Clients; Pakete von Reaper gehen sofort an handle()
local inbox = {}
P.server.sock = { sendto = function(_, d) inbox[#inbox + 1] = { d, "127.0.0.1", 9300 }; return #d end }
local sent = {} -- alle Pakete von Reaper an MA
local function client(key)
  local fake = { udp4 = function() return {
    settimeout = function() end, setsockname = function() end, close = function() end,
    sendto = function(_, d) sent[#sent + 1] = d; pcall(P.handle, d, "127.0.0.1", 55555); return #d end, -- wie die Server-Schleife: Fehler abfangen
    receivefrom = function() local x = table.remove(inbox, 1); if x then return x[1], x[2], x[3] end end } end }
  local c = netlib.new(fake, function() return clock end)
  c:set_key(key)
  return c
end
local function sent_count(pattern)
  local n = 0
  for _, d in ipairs(sent) do if d:find(pattern, 1, true) then n = n + 1 end end
  return n
end
local function run(cl, n) for _ = 1, n or 3 do clock = clock + 2.1; cl:poll() end end
local function sync_doc(project, tc, markers)
  return core.make_doc({ project_id = project, project_name = "Key", tc_no = tc, main_seq = markers and 40 or nil },
    markers, { { seq = 30, name = "A", events = { { t = 1, trigger = "Top", on = true } } } })
end

---------------------------------------------------------------- ohne Schlüssel: Verbindung, Listen, großer Sync
do
  reset()
  P.CFG.KEY, P.server.session = "", nil
  local cl = client("")
  run(cl)
  check(cl.connected, "verbunden")
  local markers = {}
  for i = 1, 300 do markers[i] = { id = string.format("{%08X-0000-0000-0000-%012X}", i, i), name = "Marker " .. i, t = i * 1.5 } end
  local res
  cl.on_result = function(r) res = r end
  local before = #sent
  cl:start_sync(sync_doc("{BIG}", 3, markers))
  check(#sent - before > 1, "großer Sync in mehreren Paketen")
  check(not cl:ready(), "während des Syncs belegt")
  run(cl, 1)
  check(res and res.ok, "Ergebnis eines großen Syncs kommt an: " .. tostring(res and res.msg))
  local n = 0
  for _ in pairs(res and res.times and res.times.cues or {}) do n = n + 1 end
  eq(n, 300, "alle 300 Cues zurückgemeldet")
  check(res and res.lists_changed, "MA meldet geänderte Listen")
  check(cl:ready(), "Sync abgeschlossen")
  run(cl, 2)
  eq(cl:entry("tc", 3), "Key", "Listen nach gemeldeter Änderung neu geladen")
  check(cl:list_complete("tc") and cl:list_complete("seq"), "beide Listen vollständig")

  -- Listen nur bei Änderung neu laden, spätestens nach LIST_REFRESH
  local lists_before = sent_count('"t":"list"')
  cl:start_sync(sync_doc("{BIG}", 3, markers))
  run(cl, 2)
  check(res.ok and not res.lists_changed, "zweiter Sync ändert keine Listen")
  eq(sent_count('"t":"list"'), lists_before, "ohne Änderung keine neuen Listen")
  Cmd("Store Timecode 9 /NoConfirm"); Cmd("Store Timecode 1 /NoConfirm") -- von Hand in MA angelegt
  clock = clock + netlib.LIST_REFRESH + 1
  cl:start_sync(sync_doc("{BIG}", 3, markers))
  run(cl, 2)
  check(sent_count('"t":"list"') > lists_before, "nach LIST_REFRESH auch ohne Meldung neu geladen")
  local nos = {}
  for _, e in ipairs(cl:entries("tc")) do nos[#nos + 1] = e.no end
  eq(table.concat(nos, " "), "1 3 9", "Einträge nach Nummer sortiert")

  -- eine Seite, die vor dem Neuladen angefragt wurde, kommt zu spät: sie gehört nicht in die neue Liste
  cl:refresh_lists()
  cl:poll()
  table.insert(inbox, 1, { json.encode({ t = "list", what = "tc", from = 100, items = { { 500, "Alt" } } }), "127.0.0.1", 9300 })
  run(cl, 1)
  eq(cl:entry("tc", 500), nil, "verspätete Seite verworfen")
  check(cl:list_complete("tc") and cl:entry("tc", 3) == "Key", "Liste trotzdem vollständig geladen")
end

---------------------------------------------------------------- Cue-Zeiten abfragen: Änderung in MA erkennen
do
  local cl = client("")
  run(cl)
  local markers = { { id = "{T1}", name = "Eins", t = 1, fade = 2 }, { id = "{T2}", name = "Zwei", t = 3 } }
  local res, times
  cl.on_result = function(r) res = r end
  cl.on_times = function(t) times = t end
  cl:watch_times(40)
  cl:start_sync(sync_doc("{BIG}", 3, markers))
  run(cl, 1)
  check(res and res.ok and res.times.seq == 40 and res.times.cues["{T1}"].b.f == 2, "Sync bringt die Cue-Zeiten mit")
  local asks = sent_count('"t":"times"')
  clock = clock + 0.5; cl:poll()
  eq(sent_count('"t":"times"'), asks, "direkt nach dem Sync keine Abfrage")
  for _, c in ipairs(MA.seqs[40].kids) do
    if tostring(c.props.Note):find("{T1}", 1, true) then c.kids[1].props.CueInFade = 5 end -- in MA geändert
  end
  clock = clock + netlib.TIMES_EVERY; cl:poll(); cl:poll()
  eq(sent_count('"t":"times"'), asks + 1, "nach TIMES_EVERY eine Abfrage")
  check(times and times.seq == 40 and times.cues["{T1}"].f.i == 5 and times.cues["{T2}"].n ~= nil, "Abfrage meldet Cues und Werte aus MA")
  eq(protocol.time_action(2, times.cues["{T1}"].f, times.cues["{T1}"].b.f), "drift", "Reaper erkennt die Änderung in MA")

  -- eine Antwort, die erst nach dem Start eines Syncs ankommt, ist veraltet
  times = nil
  clock = clock + netlib.TIMES_EVERY; cl:poll()
  cl:start_sync(sync_doc("{BIG}", 3, markers))
  run(cl, 1)
  eq(times, nil, "Antwort von vor dem Sync verworfen")
  check(res.ok and res.times.cues["{T1}"].f.i == 5, "der Sync überschreibt die Änderung in MA nicht")

  cl:watch_times(nil)
  asks = sent_count('"t":"times"')
  clock = clock + 3 * netlib.TIMES_EVERY; cl:poll(); cl:poll()
  eq(sent_count('"t":"times"'), asks, "ohne Main-Sequenz keine Abfrage")
  cl:watch_times(777)
  clock = clock + netlib.TIMES_EVERY; cl:poll(); cl:poll()
  check(times and times.seq == 777 and next(times.cues) == nil, "Sequenz fehlt in MA: keine Cues")
end

---------------------------------------------------------------- Protokollversion passt nicht
do
  local cl = client("")
  inbox = { { json.encode({ t = "hello", v = 4, plugin = "3.3.0" }), "127.0.0.1", 9300 } }
  cl:poll()
  check(not cl.connected, "altes Plugin: nicht verbunden")
  check(cl.problem and cl.problem:find("3.3.0", 1, true), "Hinweis nennt die Plugin-Version")
end

---------------------------------------------------------------- mit Schlüssel
do
  reset()
  P.CFG.KEY, P.server.session, P.server.done, P.server.done_order = "geheim-123", nil, {}, {}
  local cl = client("geheim-123")
  run(cl)
  check(cl.connected, "gleicher Schlüssel: verbunden")
  eq(cl.problem, nil, "kein Hinweis")
  local res
  cl.on_result = function(x) res = x end
  clock = clock + 5
  cl:start_sync(sync_doc("{K}", 3))
  run(cl, 1)
  check(res and res.ok, "Sync mit Schlüssel ausgeführt")

  -- Transport von MA nach Reaper: signiert, Wiederholung wirkungslos
  local played = 0
  cl.on_transport = function() played = played + 1 end
  inbox, P.server.running = {}, true
  P.Main(nil, "REAPER PLAYPAUSE")
  P.server.running = false
  local copy = inbox[1] and inbox[1][1]
  run(cl, 1)
  eq(played, 1, "Transport mit Schlüssel ausgeführt")
  inbox[1] = { copy, "127.0.0.1", 9300 }
  run(cl, 1)
  eq(played, 1, "wiederholtes Transport-Paket ohne Wirkung")
  inbox[1] = { json.encode({ t = "transport", cmd = "playpause" }), "127.0.0.1", 9300 }
  run(cl, 1)
  eq(played, 1, "Transport ohne Signatur ohne Wirkung")

  -- Angreifer ohne Schlüssel
  local before = #MA.cmds
  inbox = {}
  local evil = { v = protocol.VERSION, project = { id = "{E}", name = "E" }, takeover = true, tc = { no = 4 }, bumps = {} }
  P.handle(json.encode({ t = "sync", id = "evil1", doc = evil }), "6.6.6.6", 1)
  local wrong = protocol.session("falsch-falsch", "e")
  P.handle(protocol.pack(wrong, json, { t = "sync", id = "evil2", doc = evil }, P.server.session.sid), "6.6.6.6", 1)
  eq(#MA.cmds, before, "gefälschte Syncs ändern nichts")
  eq(#inbox, 0, "keine Antwort auf gefälschte Syncs")
  -- aufgezeichnetes Paket aus einer früheren Server-Sitzung
  local rec = protocol.pack(cl.auth, json, { t = "sync", id = "rec1", doc = evil }, P.server.session.sid)
  P.server.session = nil -- Neustart des Servers: neue Sitzung
  clock = clock + 5
  P.handle(rec, "127.0.0.1", 55555)
  eq(#MA.cmds, before, "Paket einer alten Sitzung ändert nichts")

  -- Hinweise bei falschem oder fehlendem Schlüssel
  local wrong_cl = client("ganz-anders-99")
  run(wrong_cl)
  check(not wrong_cl.connected, "falscher Schlüssel: nicht verbunden")
  eq(wrong_cl.problem, "Schlüssel passt nicht zu MA", "Hinweis: Schlüssel passt nicht")
  local none = client("")
  run(none)
  check(not none.connected, "ohne Schlüssel: nicht verbunden")
  eq(none.problem, "MA verlangt einen Schlüssel", "Hinweis: MA verlangt einen Schlüssel")
  P.CFG.KEY, P.server.session = "", nil
  local only_reaper = client("geheim-123")
  run(only_reaper)
  check(not only_reaper.connected, "Schlüssel nur in Reaper: nicht verbunden")
  eq(only_reaper.problem, "MA hat keinen Schlüssel", "Hinweis: MA hat keinen Schlüssel")
end

---------------------------------------------------------------- keine Antwort, Senden scheitert
do
  P.server.sock = { sendto = function() return 1 end } -- MA antwortet nie
  local cl = client("")
  local res
  cl.on_result = function(r) res = r end
  cl:start_sync(sync_doc("{X}", 3))
  for _ = 1, netlib.SYNC_TRIES - 1 do clock = clock + netlib.SYNC_RETRY + 0.1; cl:poll() end
  eq(res, nil, "vor dem letzten Versuch noch kein Ergebnis")
  clock = clock + netlib.SYNC_RETRY + 0.1; cl:poll()
  check(res and not res.ok and res.timeout and res.msg:find("Keine Antwort", 1, true), "nach allen Versuchen: Keine Antwort von MA")

  local broken = netlib.new({ udp4 = function() return {
    settimeout = function() end, setsockname = function() end, close = function() end,
    sendto = function() return nil, "host unreachable" end, receivefrom = function() end } end }, function() return clock end)
  broken:poll()
  check(broken.problem and broken.problem:find("host unreachable", 1, true), "Sendefehler wird angezeigt")
end
