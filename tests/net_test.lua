-- tests/net_test.lua: Reaper-Netzwerkmodul (ma3ts/net.lua) gegen das Plugin, über nachgebaute Sockets.
-- Das Plugin läuft wie in MA als Server (Plugin-Argument START im Coroutine); Pakete gehen über den Fake-LuaSocket.
local protocol = require("ma3ts.protocol")
local json = require("ma3ts.json")
local core = require("ma3ts.core")
local netlib = require("ma3ts.net")
local T = require("lib")
local check, eq, mentions = T.check, T.eq, T.mentions
local mock = require("ma_mock")
local MA, SOCK, writes = mock.MA, mock.SOCK, mock.writes

local clock
_G.Time = function() return clock end
local P, server, queues, pumped, sent

-- MA setzt das Plugin nach jeder Pause fort; hier ohne Wartezeit, bis die Schleife leer läuft
local function run_server()
  for _ = 1, 20 do if server and coroutine.status(server) == "suspended" then assert(coroutine.resume(server)) end end
end
-- Plugin laden und als Server starten; vars = Show-Variablen (z. B. Key). Neu geladen = neue Sitzung.
local function start_plugin(vars)
  local VARS = {}
  for k, v in pairs(vars or {}) do VARS["ReaperSync_" .. k] = v end
  _G.GlobalVars = function() return VARS end
  _G.GetVar = function(v, k) return v[k] end
  _G.SetVar = function(v, k, x) v[k] = x end
  P = mock.load_plugin()
  server = coroutine.create(function() P.Main(nil, "START") end)
  assert(coroutine.resume(server))
end
-- Jeder Abschnitt: leere Show, frische Sockets, Uhr auf 5000; mit Server (vars) oder ohne (false)
local function section(vars)
  mock.reset()
  clock, server, queues, pumped, sent = 5000, nil, {}, 0, {}
  if vars ~= false then start_plugin(vars) end
end

-- Pakete von MA an den Client mit diesem Port; jeder Client hat einen eigenen Port und eine eigene Warteschlange
local function pump()
  while pumped < #SOCK.sent do
    pumped = pumped + 1
    local m = SOCK.sent[pumped]
    local q = queues[m[3]]
    if q then q[#q + 1] = { m[1], "127.0.0.1", m[4] } end
  end
end
local function client(key, port)
  port = port or 55555
  queues[port] = {}
  local fake = { udp4 = function() return {
    settimeout = function() end, setsockname = function() end, close = function() end,
    sendto = function(_, d)
      sent[#sent + 1] = d
      SOCK.inbox[#SOCK.inbox + 1] = { d, "127.0.0.1", port }
      run_server()
      return #d
    end,
    receivefrom = function() pump(); local x = table.remove(queues[port], 1); if x then return x[1], x[2], x[3] end end } end }
  local c = netlib.new(fake, function() return clock end)
  c:set_key(key)
  return c
end
-- Paket an den Client, als käme es vom MA-Plugin
local function to_client(port, data) table.insert(queues[port], 1, { data, "127.0.0.1", protocol.DEFAULT_PORT }) end
local function sent_count(pattern)
  local n = 0
  for _, d in ipairs(sent) do if d:find(pattern, 1, true) then n = n + 1 end end
  return n
end
local function run(cl, n) for _ = 1, n or 3 do clock = clock + 2.1; cl:poll() end end
local function sync_doc(project, tc, markers)
  return core.make_doc({ project_id = project, project_name = "Key", tc_no = tc, main_seq = markers and 40 or nil },
    markers, { { seq = 30, name = "A", events = { { t = 1, trigger = "Top", on = true, role = "60p" } } } })
end

---------------------------------------------------------------- ohne Schlüssel: Verbindung, Listen, großer Sync
do
  section()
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
  local _, own = cl:entry("tc", 3)
  eq(own and own.id, "{BIG}", "Liste nennt den Besitzer")

  -- eine Seite, die vor dem Neuladen angefragt wurde, kommt zu spät: sie gehört nicht in die neue Liste
  cl:refresh_lists()
  cl:poll()
  to_client(55555, json.encode({ t = "list", what = "tc", from = 100, items = { { 500, "Alt" } } }))
  run(cl, 1)
  eq(cl:entry("tc", 500), nil, "verspätete Seite verworfen")
  check(cl:list_complete("tc") and cl:entry("tc", 3) == "Key", "Liste trotzdem vollständig geladen")
end

---------------------------------------------------------------- Cue-Zeiten abfragen: Änderung in MA erkennen
do
  section()
  local cl = client("")
  run(cl)
  local markers = { { id = "{T1}", name = "Eins", t = 1, fade = 2 }, { id = "{T2}", name = "Zwei", t = 3 } }
  local res, times
  cl.on_result = function(r) res = r end
  cl.on_times = function(t) times = t end
  cl:watch_times({ seq = 40 })
  cl:start_sync(sync_doc("{BIG}", 3, markers))
  run(cl, 1)
  check(res and res.ok and res.times.seq == 40 and res.times.cues["{T1}"].b.f == 2, "Sync bringt die Cue-Zeiten mit")
  local asks = sent_count('"t":"times"')
  clock = clock + 0.5; cl:poll()
  eq(sent_count('"t":"times"'), asks, "direkt nach dem Sync keine Abfrage")
  local no = math.floor(tonumber(res.times.cues["{T1}"].n) * 1000 + 0.5)
  for _, c in ipairs(MA.seqs[40].kids) do
    if c.no == no then c.kids[1].props.CueInFade = 5 end -- in MA geändert
  end
  clock = clock + netlib.TIMES_EVERY; cl:poll(); cl:poll()
  eq(sent_count('"t":"times"'), asks + 1, "nach TIMES_EVERY eine Abfrage")
  check(times and times.seq == 40 and times.cues["{T1}"].f.i == 5 and times.cues["{T2}"].n ~= nil, "Abfrage meldet Cues und Werte aus MA")

  -- eine Antwort, die erst nach dem Start eines Syncs ankommt, ist veraltet
  times = nil
  asks = sent_count('"t":"times"')
  clock = clock + netlib.TIMES_EVERY; cl:poll()
  eq(sent_count('"t":"times"'), asks + 1, "Abfrage gesendet, Antwort unterwegs")
  cl:start_sync(sync_doc("{BIG}", 3, markers))
  run(cl, 1)
  eq(times, nil, "Antwort von vor dem Sync verworfen")
  check(res.ok and res.times.cues["{T1}"].f.i == 5, "der Sync überschreibt die Änderung in MA nicht")

  cl:watch_times(nil)
  asks = sent_count('"t":"times"')
  clock = clock + 3 * netlib.TIMES_EVERY; cl:poll(); cl:poll()
  eq(sent_count('"t":"times"'), asks, "ohne Main-Sequenz keine Abfrage")
  cl:watch_times({ seq = 777 })
  clock = clock + netlib.TIMES_EVERY; cl:poll(); cl:poll()
  check(times and times.seq == 777 and next(times.cues) == nil, "Sequenz fehlt in MA: keine Cues")

  -- Bump-Actions: Abfrage mit Timecode und Projekt, auch ohne Main-Sequenz
  cl:watch_times({ tc = 3, pid = "{BIG}" })
  times = nil
  clock = clock + netlib.TIMES_EVERY; cl:poll(); cl:poll()
  check(times and times.tc == 3 and times.bumps and times.bumps["30"] ~= nil, "Abfrage meldet die Bump-Tracks des Projekts")
  eq(times and times.bumps["30"].ev.Top[1], 1000, "Event in ms")
  cl:watch_times({ tc = 3 })
  asks = sent_count('"t":"times"')
  clock = clock + 3 * netlib.TIMES_EVERY; cl:poll(); cl:poll()
  eq(sent_count('"t":"times"'), asks, "Timecode ohne Projekt-ID: keine Abfrage")
end

---------------------------------------------------------------- Protokollversion passt nicht
do
  section(false)
  local cl = client("")
  to_client(55555, json.encode({ t = "hello", v = 4, plugin = "3.3.0" }))
  cl:poll()
  check(not cl.connected, "altes Plugin: nicht verbunden")
  check(mentions(cl.problem, "3.3.0"), "Hinweis nennt die Plugin-Version")
end

---------------------------------------------------------------- mit Schlüssel
do
  section({ Key = "geheim-123" })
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
  P.Main(nil, "REAPER PLAYPAUSE")
  pump()
  local copy
  for _, x in ipairs(queues[55555]) do if x[1]:find('"t":"transport"', 1, true) then copy = x[1] end end
  check(copy ~= nil, "Transport an Reaper gesendet")
  run(cl, 1)
  eq(played, 1, "Transport mit Schlüssel ausgeführt")
  to_client(55555, copy)
  run(cl, 1)
  eq(played, 1, "wiederholtes Transport-Paket ohne Wirkung")
  to_client(55555, json.encode({ t = "transport", cmd = "playpause" }))
  run(cl, 1)
  eq(played, 1, "Transport ohne Signatur ohne Wirkung")

  -- Angreifer ohne Schlüssel; das Dokument selbst wäre gültig und würde schreiben
  local evil = { v = protocol.VERSION, project = { id = "{E}", name = "E" }, takeover = true, tc = { no = 4 }, bumps = {} }
  eq(protocol.check_doc(evil), nil, "gefälschtes Dokument an sich gültig")
  local replies = #SOCK.sent
  local wrong = protocol.session("falsch-falsch", "e")
  eq(writes(function()
    SOCK.inbox[#SOCK.inbox + 1] = { json.encode({ t = "sync", id = "evil1", doc = evil }), "6.6.6.6", 1 }
    SOCK.inbox[#SOCK.inbox + 1] = { protocol.pack(wrong, json, { t = "sync", id = "evil2", doc = evil }, cl.peer_sid), "6.6.6.6", 1 }
    run_server()
  end), 0, "gefälschte Syncs ändern nichts")
  eq(#SOCK.sent, replies, "keine Antwort auf gefälschte Syncs")
  -- aufgezeichnetes Paket aus einer früheren Sitzung: nach dem Neuladen des Plugins wertlos
  local rec = protocol.pack(cl.auth, json, { t = "sync", id = "rec1", doc = evil }, cl.peer_sid)
  start_plugin({ Key = "geheim-123" })
  clock = clock + 5
  eq(writes(function()
    SOCK.inbox[#SOCK.inbox + 1] = { rec, "127.0.0.1", 55555 }
    run_server()
  end), 0, "Paket einer alten Sitzung ändert nichts")

  -- Hinweise bei falschem oder fehlendem Schlüssel (der Text ist die Anzeige in Reaper)
  local wrong_cl = client("ganz-anders-99", 55556)
  run(wrong_cl)
  check(not wrong_cl.connected, "falscher Schlüssel: nicht verbunden")
  eq(wrong_cl.problem, "Schlüssel passt nicht zu MA", "Hinweis: Schlüssel passt nicht")
  local none = client("", 55557)
  run(none)
  check(not none.connected, "ohne Schlüssel: nicht verbunden")
  eq(none.problem, "MA verlangt einen Schlüssel", "Hinweis: MA verlangt einen Schlüssel")
  start_plugin({ Key = "" })
  local only_reaper = client("geheim-123", 55558)
  run(only_reaper)
  check(not only_reaper.connected, "Schlüssel nur in Reaper: nicht verbunden")
  eq(only_reaper.problem, "MA hat keinen Schlüssel", "Hinweis: MA hat keinen Schlüssel")
end

---------------------------------------------------------------- keine Antwort, Senden scheitert
do
  section(false) -- MA antwortet nie: kein Plugin läuft
  local cl = client("")
  local res
  cl.on_result = function(r) res = r end
  cl:start_sync(sync_doc("{X}", 3))
  for _ = 1, protocol.SYNC_TRIES - 1 do clock = clock + protocol.SYNC_RETRY + 0.1; cl:poll() end
  eq(res, nil, "vor dem letzten Versuch noch kein Ergebnis")
  clock = clock + protocol.SYNC_RETRY + 0.1; cl:poll()
  check(res and not res.ok and res.timeout, "nach allen Versuchen: ohne Antwort aufgegeben")

  local broken = netlib.new({ udp4 = function() return {
    settimeout = function() end, setsockname = function() end, close = function() end,
    sendto = function() return nil, "host unreachable" end, receivefrom = function() end } end }, function() return clock end)
  broken:poll()
  check(mentions(broken.problem, "host unreachable"), "Sendefehler wird angezeigt")
end

---------------------------------------------------------------- ohne LuaSocket: Ersatz mit derselben Schnittstelle
do
  local off = netlib.offline("LuaSocket fehlt", "neu installieren")
  check(not off.connected and off.info == nil and off.problem == "LuaSocket fehlt", "offline: nie verbunden, Grund steht da")
  eq(off.remedy, "neu installieren", "offline: Abhilfe steht da")
  check(not off:ready() and off:entry("tc", 1) == nil and #off:entries("seq") == 0 and not off:list_complete("tc"), "offline: keine Listen, kein Sync")
  for k, v in pairs(netlib) do
    if type(v) == "function" and k ~= "new" and k ~= "offline" and k ~= "load_socket" and k:sub(1, 1) ~= "_"
        and k ~= "send" and k ~= "handle" and k ~= "disconnect" and k ~= "refresh_lists" then
      check(type(off[k]) == "function", "offline kennt " .. k)
    end
  end
end
