-- tests/songs_test.lua: Song-Steuerung (ma3ts/songs.lua) mit Einstellungen (ma3ts/settings.lua)
-- gegen nachgebaute Reaper-Tabs, Projekte und Verbindung
local json = require("ma3ts.json")
local protocol = require("ma3ts.protocol")
local netlib = require("ma3ts.net")
local T = require("lib")
local check, eq, mentions = T.check, T.eq, T.mentions

-- Reaper-Tabs: jedes Projekt hat Adresse (Tabelle), Datei und ProjExtState; alles je Song-Aufbau (env)
local env
_G.reaper = {
  GetProjectName = function(p) return p.name end,
  GetProjExtState = function(p, sec, key) local v = p.ext[sec .. "/" .. key]; return v and 1 or 0, v or "" end,
  SetProjExtState = function(p, sec, key, v) p.ext[sec .. "/" .. key] = v end,
  ValidatePtr = function(p) for _, t in ipairs(env.tabs) do if t == p then return true end end return false end,
  genGuid = function() return string.format("{GUID-%d}", math.random(1, 1e9)) end,
  GetExtState = function(sec, key) return env.ext_global[sec .. "/" .. key] or "" end,
  SetExtState = function(sec, key, v) env.ext_global[sec .. "/" .. key] = v end,
}
local settings = require("ma3ts.settings")
local songs = require("ma3ts.songs")
local KEY = settings.SECTION .. "/settings"

-- Verbindung, wie songs.lua sie braucht (Vertrag: letzter Abschnitt)
local function fake_net()
  local net = { started = {}, connected = false }
  function net:ready() return true end
  function net:start_sync(doc)
    self.started[#self.started + 1] = { id = doc.project.id, takeover = doc.takeover, drop_follow = doc.drop_follow,
      force_times = doc.force_times, force_bumps = doc.force_bumps, exec = doc.exec }
  end
  function net:watch_times(seq) self.watched = seq end
  return net
end

-- Neuer Song-Aufbau: leere Tabs, Uhr auf 100, Verbindung net (sonst fake_net)
local function fresh_song(net)
  local E = { tabs = {}, ext_global = {}, clock = 100, changes = 0, active = nil, net = net or fake_net() }
  env = E
  -- Analyse: Inhalt des aktiven Projekts plus Einstellungen
  E.project = { analyze = function(S)
    local exec = S.exec_page and { page = S.exec_page, wing = S.exec_wing } or nil
    local doc = { v = protocol.VERSION, project = S.project_id and { id = S.project_id, name = S.project_name } or nil,
      tc = { no = S.tc_no }, content = E.active.content, exec = S.exec_auto and exec or nil }
    return { doc = doc, sig = json.encode(doc), markers = E.active.markers or {}, pitches = E.active.pitches or {}, exec = exec }
  end }
  -- Fade-Fahnen: E.flags = letzter Stand der Lane (Liste aus plan oder nil = leer und versteckt)
  local flags = { plan = function(markers) return { n = #markers } end, sync = function(_, want) E.flags = want or false end }
  E.song = songs.new({ settings = settings, project = E.project, net = E.net, flags = flags, clock = function() return E.clock end })
  function E.tab(path, name)
    local p = { path = path, name = name, ext = {}, content = "" }
    E.tabs[#E.tabs + 1] = p
    return p
  end
  -- ein Frame im Tab t (sonst im aktiven); edit = Änderung im Projekt (erhöht Reapers Änderungszähler)
  function E.frame(edit, t)
    E.active = t or E.active
    if edit then E.active.content = E.active.content .. edit; E.changes = E.changes + 1 end
    for _ = 1, 2 do
      E.clock = E.clock + 0.3
      E.song:tick(E.active, E.active.path, E.changes)
    end
  end
  function E.setup(name, tc) E.song.S.project_name, E.song.S.tc_no = name, tc; E.song:changed() end
  -- Zahl der Syncs, die fn startet
  function E.sends(fn) local n = #E.net.started; fn(); return #E.net.started - n end
  function E.last() return E.net.started[#E.net.started] end
  function E.saved(t) return json.decode(t.ext[KEY]) end
  -- Tab A, eingerichtet als "Opening" auf Timecode 1, Live an, letzter Sync ok
  function E.live_a()
    local A = E.tab("/songs/A.RPP", "A")
    E.frame(nil, A)
    E.setup("Opening", 1)
    E.song:set_live(true)
    E.song:on_result({ ok = true, msg = "ok" })
    return A
  end
  return E
end

---------------------------------------------------------------- neues Projekt
do
  local E = fresh_song()
  local song = E.song
  E.frame(nil, E.tab("/songs/A.RPP", "A"))
  check(song.S.project_id == nil and song.S.tc_no == nil and song.S.live == false, "neues Projekt: keine ID, kein Ziel, Live aus")
  check(not song:can_sync(), "ohne Ziel kein Sync")
  E.setup("Opening", 1)
  check(song.S.project_id ~= nil, "ID nach der Einrichtung")
  eq(song.S.project_path, "/songs/A.RPP", "Pfad gespeichert")
  eq(E.sends(function() song:set_live(true) end), 1, "Live an sendet sofort")
  eq(E.sends(function() E.frame("Marker 1") end), 1, "Live sendet nach einer Änderung")
  eq(E.last().id, song.S.project_id, "für dieses Projekt")
  song:on_result({ ok = true, msg = "ok" })
  check(song:is_current(), "nach dem Ergebnis aktuell")
end

---------------------------------------------------------------- Fade-Fahnen folgen jeder Analyse
do
  local E = fresh_song()
  local A = E.tab("/songs/A.RPP", "A")
  A.markers = { { id = "{M}", name = "Chorus" } }
  E.frame(nil, A)
  eq(E.flags and E.flags.n, 1, "Main an, Fahnen an: Lane mit den Fahnen der Marker")
  E.song.S.main.flags = false
  E.song:changed()
  eq(E.flags, false, "Fahnen aus: Lane leer")
  E.song.S.main.flags, E.song.S.main.enabled = true, false
  E.song:changed()
  eq(E.flags, false, "Main aus: Lane leer")
end

---------------------------------------------------------------- zweiter Tab
do
  local E = fresh_song()
  local song = E.song
  local A = E.live_a()
  local B = E.tab("/songs/B.RPP", "B")
  E.frame(nil, B)
  check(song.S.project_id == nil and song.S.live == false and song.S.tc_no == nil, "B übernimmt nichts von A")
  eq(song.result, nil, "kein Ergebnis von A in B")
  E.setup("Laser", 2)
  eq(E.sends(function() E.frame("Laser 1") end), 0, "B mit Live aus sendet nichts")
  local back = E.sends(function() E.frame(nil, A); E.frame(); E.frame() end)
  check(song.S.project_name == "Opening" and song.S.tc_no == 1 and song.S.live == true, "A behält alles, Live an")
  eq(song.result and song.result.msg, "ok", "Ergebnis von A wieder da")
  eq(back, 0, "reiner Tab-Wechsel sendet nichts")
  eq(E.sends(function() E.frame("Hit") end), 1, "Änderung in A sendet")
end

---------------------------------------------------------------- Ergebnis kommt nach dem Tab-Wechsel
do
  local E = fresh_song()
  local song = E.song
  local A = E.live_a()
  local B = E.tab("/songs/B.RPP", "B")
  E.frame("Hit")
  E.frame(nil, B)
  song:on_result({ ok = true, msg = "für A" })
  eq(song.result, nil, "Ergebnis von A landet nicht in B")
  E.frame(nil, A)
  eq(song.result and song.result.msg, "für A", "Ergebnis von A beim Zurückkehren da")
end

---------------------------------------------------------------- Konflikt schaltet Live aus
do
  local E = fresh_song()
  local song = E.song
  local A = E.live_a()
  E.frame("Konflikt")
  song:on_result({ ok = false, conflict = true, conflicts = {}, msg = "gehört zu Laser" })
  eq(song.S.live, false, "Konflikt schaltet Live aus")
  eq(E.saved(A).live, false, "Live aus gespeichert")
  eq(E.sends(function() E.frame("weiter") end), 0, "danach sendet Live nicht mehr")
  song:takeover()
  eq(E.last().takeover, true, "Übernahme gesendet")
end

---------------------------------------------------------------- Konflikt kommt nach dem Tab-Wechsel
do
  local E = fresh_song()
  local song = E.song
  local A = E.live_a()
  local B = E.tab("/songs/B.RPP", "B")
  E.frame("Konflikt 2")
  local n = E.sends(function()
    E.frame(nil, B)
    song:on_result({ ok = false, conflict = true, conflicts = {}, msg = "gehört zu Laser" })
    E.frame(nil, A)
  end)
  check(n == 0 and song.S.live == false, "Konflikt für A schaltet Live in A aus, auch nach dem Tab-Wechsel")
  eq(E.saved(A).live, false, "Live aus in A gespeichert")
end

---------------------------------------------------------------- was MA ablehnen würde, wird nicht gesendet
do
  local E = fresh_song()
  local song = E.song
  E.frame(nil, E.tab("/songs/A.RPP", "A"))
  E.setup("Opening", protocol.MAX_POOL + 1)
  eq(E.sends(function() song:sync() end), 0, "ungültige Timecode-Nummer nicht gesendet")
  check(song.result and not song.result.ok and mentions(song.result.msg, protocol.MAX_POOL + 1), "Meldung nennt die Nummer statt zu senden")
end

---------------------------------------------------------------- MA lehnt ab: Live sendet erst nach einer Änderung neu
do
  local E = fresh_song()
  local song = E.song
  E.live_a()
  E.frame("Fehler")
  E.net.on_result({ ok = false, msg = "Sequenz gesperrt" }) -- songs hängt sich selbst an die Verbindung
  eq(E.sends(function()
    for _ = 1, 6 do E.clock = E.clock + songs.LIVE_RECHECK + 0.1; song:tick(E.active, E.active.path, E.changes) end
  end), 0, "abgelehntes Dokument nicht jede Sekunde neu gesendet")
  eq(E.sends(function() E.frame("behoben") end), 1, "nach einer Änderung wieder gesendet")
  song:on_result({ ok = false, timeout = true, msg = "Keine Antwort von MA" })
  eq(E.sends(function()
    E.clock = E.clock + songs.LIVE_RECHECK + 0.1; song:tick(E.active, E.active.path, E.changes)
  end), 1, "ohne Antwort von MA sendet Live dasselbe erneut")
end

---------------------------------------------------------------- Marker ohne ++, Follow-Cue in MA: Nachfrage
do
  local E = fresh_song()
  local song = E.song
  local A = E.tab("/songs/A.RPP", "A")
  E.frame(nil, A)
  E.setup("Opening", 1)
  A.markers = { { id = "{M}", name = "Chorus" }, { id = "{N}", name = "Bridge", follow = true } }
  song:changed()
  local function answer(res) song:sync(); song:on_result(res) end -- Antwort von MA auf einen Sync
  answer({ ok = true, msg = "ok", unfollowed = { ["{M}"] = "22.1" } })
  local q = song:unfollowed()
  check(#q == 1 and q[1].id == "{M}" and q[1].name == "Chorus" and q[1].cue == "22.1", "Nachfrage für Chorus und Cue 22.1")
  song:drop_follow({ "{M}" })
  check(E.last().drop_follow and E.last().drop_follow[1] == "{M}", "Löschen sendet die Marker-ID")
  song:on_result({ ok = true, msg = "gelöscht" })
  eq(#song:unfollowed(), 0, "nach dem Löschen keine Nachfrage")
  -- Behalten: keine Nachfrage mehr, im Projekt gespeichert
  answer({ ok = true, msg = "ok", unfollowed = { ["{M}"] = "22.1" } })
  song:keep_follow({ "{M}" })
  eq(#song:unfollowed(), 0, "behalten: keine Nachfrage")
  eq(E.saved(A).keep_follow["{M}"], true, "Behalten im Projekt gespeichert")
  answer({ ok = true, msg = "ok", unfollowed = { ["{M}"] = "22.1" } })
  eq(song.S.keep_follow["{M}"], true, "solange MA ihn meldet, bleibt Behalten")
  -- Marker wieder mit ++: MA meldet ihn nicht mehr, Behalten gilt nicht mehr
  answer({ ok = true, msg = "ok" })
  eq(song.S.keep_follow["{M}"], nil, "nicht mehr gemeldet: Behalten vergessen")
  eq(E.saved(A).keep_follow["{M}"], nil, "auch im Projekt")
  answer({ ok = true, msg = "ok", unfollowed = { ["{N}"] = "30.1" } })
  eq(#song:unfollowed(), 0, "Marker mit ++: keine Nachfrage")
end

---------------------------------------------------------------- Fade/Delay: Tabelle und Abweichung in MA
do
  local E = fresh_song()
  local song, net = E.song, E.net
  local CT = protocol.OUT_FOLLOWS_IN
  local A = E.tab("/songs/A.RPP", "A")
  E.frame(nil, A)
  E.setup("Opening", 1)
  song.S.main.seq = 40
  A.markers = { { id = "{M1}", name = "Eins", fade = 2, delay = 0 }, { id = "{M2}", name = "Zwei", fade = 1 }, { id = "{M3}", name = "Drei" } }
  song:changed()
  E.frame()
  eq(net.watched.seq, 40, "fragt die Cue-Zeiten der Main-Sequenz ab")
  net.connected = true
  net.on_times({ seq = 40, cues = {
    ["{M1}"] = { n = "1", f = { i = 5, o = CT }, d = { i = 0, o = CT }, b = { f = 2, d = 0 } },
    ["{M2}"] = { n = "2", fn = "2.1", f = { i = 1, o = CT }, d = { i = 0, o = CT }, b = { f = 1 } },
    ["{M3}"] = { n = "3", f = { i = 4, o = CT }, d = { i = 0, o = CT } } } })
  local d = song:drifts()
  check(#d == 1 and d[1].id == "{M1}" and d[1].name == "Eins", "eine Abweichung: Fade von Eins in MA geändert")
  check(d[1].ma.fade.i == 5 and d[1].ma.delay == nil, "mit dem Wert aus MA, Delay unverändert")
  check(song:cue_of("{M2}").n == "2" and song:cue_of("{M2}").fn == "2.1", "Cue und Follow-Cue aus MA")

  local renamed
  E.project.rename_markers = function(r, label)
    renamed = { r = r, label = label }
    local n = 0
    for _ in pairs(r) do n = n + 1 end
    return n
  end
  eq(song:adopt({ "{M1}", "{M3}" }), 1, "Übernehmen: nur der Marker mit Abweichung")
  eq(renamed.r["{M1}"]("Eins /f2b ++"), "Eins /f5 ++", "Wert aus MA in Sekunden im Marker")
  song:set_time("{M2}", "d", { n = 1, unit = "t" })
  eq(renamed.r["{M2}"]("Zwei /f1"), "Zwei /f1 /d1t", "Tabelle schreibt den Befehl in den Marker")
  song:set_name("{M2}", "Zwo")
  eq(renamed.r["{M2}"]("Zwei /f1 ++"), "Zwo /f1 ++", "Name aus der Tabelle, Befehle bleiben")
  check(renamed.label ~= nil and renamed.label ~= "", "eigener Undo-Schritt")
  song:set_time("{M2}", "f", false)
  eq(renamed.r["{M2}"]("Zwei /f1 /d1t"), "Zwei /d1t", "leere Zelle entfernt die eigene Zeit")
  song:write_times({ "{M1}" })
  eq(E.last().force_times[1], "{M1}", "In Cue schreiben: Sync mit force_times")
  song:on_result({ ok = true, msg = "ok", times = { seq = 40, cues = {} } })
  check(song:has_times() and #song:drifts() == 0, "Ergebnis des Syncs ersetzt die Zeiten")

  net.on_times({ seq = 41, cues = { ["{M1}"] = { n = "9", f = { i = 5, o = CT }, b = { f = 2 } } } })
  check(not song:has_times() and song:cue_of("{M1}") == nil, "Zeiten einer anderen Sequenz gelten nicht")
  net.on_times({ seq = 40, cues = { ["{M1}"] = { n = "1", f = { i = 5, o = CT }, b = { f = 2 } } } })
  song.S.main.enabled = false
  eq(#song:drifts(), 0, "Main aus: keine Abweichung")
  song.S.main.enabled = true
  net.connected = false
  eq(#song:drifts(), 0, "ohne Verbindung keine Abweichung")

  -- Executors: nur mit "Sync + Executors", außer bei jedem Sync eingeschaltet
  song.S.exec_page, song.S.exec_wing = 3, 2
  song:changed()
  song:sync()
  eq(E.last().exec, nil, "Sync ohne Executors")
  song:sync_executors()
  local ex = E.last().exec
  check(ex and ex.page == 3 and ex.wing == 2, "Sync + Executors: Page und Wing")
  song.S.exec_auto = true
  song:changed()
  song:sync()
  eq(E.last().exec and E.last().exec.page, 3, "bei jedem Sync zuweisen")
end

---------------------------------------------------------------- gespeicherte Einstellungen ergänzen die Standardwerte
do
  local E = fresh_song()
  local old = E.tab("/songs/Teil.RPP", "Teil")
  old.ext[KEY] = json.encode({ project_id = "{T}", project_path = "/songs/Teil.RPP", main = { seq = 5 } })
  local S = settings.load(old, old.path)
  check(S.main.seq == 5 and S.main.enabled == true and S.main.trigger == protocol.MAIN_TRIGGERS[1], "main ohne enabled bleibt aktiv")
  eq(S.tc_slot, "keep", "fehlende Felder aus den Standardwerten")
  E.ext_global[settings.SECTION .. "/global"] = json.encode({ ip = "10.0.0.2", artnet = { enabled = true } })
  local G = settings.load_global()
  check(G.ip == "10.0.0.2" and G.artnet.enabled and G.artnet.target == "ma" and G.artnet.scrub == true, "teilweise gespeichertes artnet ergänzt")
  eq(G.artnet.stream, 0, "gespeichert ohne Stream ID: Master-Stream")
  E.ext_global[settings.SECTION .. "/global"] = json.encode({ artnet = "kaputt" })
  eq(type(settings.load_global().artnet), "table", "kaputter Wert ersetzt keine Tabelle")
end

---------------------------------------------------------------- andere Datei im selben Tab (gleiche Adresse)
do
  local E = fresh_song()
  local song = E.song
  local A = E.live_a()
  local id_a = song.S.project_id
  local saved = A.ext[KEY]
  A.path, A.name, A.ext = "/songs/C.RPP", "C", {}
  E.frame()
  check(song.S.project_id == nil and song.S.tc_no == nil, "C im Tab von A erbt nichts")
  A.path, A.name, A.ext[KEY] = "/songs/A.RPP", "A", saved
  E.frame()
  eq(song.S.project_id, id_a, "A wieder geöffnet: eigene Einstellungen")
end

---------------------------------------------------------------- Kopie und Altprojekt
do
  local E = fresh_song()
  local song = E.song
  local A = E.live_a()
  local id_a = song.S.project_id
  local copy = E.tab("/songs/Kopie.RPP", "Kopie")
  copy.ext[KEY] = A.ext[KEY]
  E.frame(nil, copy)
  eq(song.S._pending, "copy", "Kopie erkannt")
  check(not song:can_sync(), "Kopie gesperrt")
  song:new_song()
  check(song.S._pending == nil and song.S.tc_no == nil, "neuer Song: keine Ziele")
  check(song.S.project_id ~= id_a, "neuer Song: neue ID")
  eq(song.S.project_name, "Kopie", "neuer Song heißt wie die Datei")

  local legacy = E.tab("/songs/Alt.RPP", "Alt")
  legacy.ext[KEY] = json.encode({ project_name = "Alt", tc_no = 7, live = true })
  E.frame(nil, legacy)
  eq(song.S._pending, "legacy", "Altprojekt ohne ID erkannt")
  eq(song.S.live, false, "Altprojekt: Live aus")
  check(not song:can_sync(), "Altprojekt gesperrt")
  song:confirm()
  check(song:can_sync() and song.S.project_id ~= nil, "nach Bestätigung: ID und Sync möglich")
end

---------------------------------------------------------------- Ziele aus der Song-Nummer
do
  local E = fresh_song()
  local song = E.song
  local t = E.tab("/songs/02-13_Wunder.RPP", "02-13_Wunder")
  t.pitches = { [36] = { count = 4, label = "Kick" }, [38] = { count = 2 } }
  E.frame(nil, t)
  song.S.bumps[38] = { enabled = true, seq = 77, trigger = "Flash" }
  song:fill_targets(13)
  local S = song.S
  eq(string.format("%s %s %s", S.tc_no, S.main.seq, S.exec_page), "13 1301 23", "TC, Main und Page aus Song 13")
  eq(S.bumps[36].seq, 1302, "leere Note bekommt 1302")
  eq(S.bumps[36].label, "Kick", "Name der Note gemerkt (wie bei der Auswahl von Hand)")
  eq(S.bumps[38].seq, 77, "gesetzte Bump-Sequenz bleibt")
  local saved = E.saved(t)
  eq(saved.song_no, 13, "Song-Nummer gespeichert")
  eq(saved.tc_no, 13, "Ziele gespeichert")
  check(song:can_sync(), "danach Sync möglich")

  S.tc_no = 4
  t.pitches[40] = { count = 1 }
  E.frame("neue Note")
  song:fill_targets(13)
  eq(S.tc_no, 4, "zweites Mal: von Hand gesetzte TC bleibt")
  eq(S.bumps[40].seq, 1303, "neue Note bekommt die nächste freie Nummer")
  song:new_song()
  eq(song.S.song_no, nil, "neuer Song: keine Song-Nummer")
end

---------------------------------------------------------------- unlesbare Einstellungen werden nicht still überschrieben
do
  local E = fresh_song()
  local song = E.song
  local bad = E.tab("/songs/Kaputt.RPP", "Kaputt")
  bad.ext[KEY] = '{"project_id":"{X}","tc_no":'
  E.frame(nil, bad)
  eq(song.S._pending, "unreadable", "unlesbar erkannt")
  check(not song:can_sync(), "unlesbar: gesperrt")
  song.S.tc_no = 4
  song:changed()
  eq(bad.ext[KEY], '{"project_id":"{X}","tc_no":', "Änderung vor der Entscheidung: alter Text bleibt")
  song:new_song()
  check(song.S._pending == nil and E.saved(bad).project_id ~= nil, "Neu einrichten: neue Einstellungen gespeichert")
end

---------------------------------------------------------------- altes Projekt laden und speichern: Form bleibt
do
  local E = fresh_song()
  local song = E.song
  local old = E.tab("/songs/Alt.RPP", "Alt")
  local bump = { seq = 12, trigger = "Temp", enabled = true, cue = 2 }
  -- gespeichert von einer früheren Version: Bump-Schlüssel als Text, viele Felder fehlen
  old.ext[KEY] = json.encode({ project_id = "{OLD}", project_name = "Alt", project_path = "/songs/Alt.RPP", tc_no = 5,
    bumps = { ["60"] = bump } })
  E.frame(nil, old)
  eq(song.S.bumps[60] and song.S.bumps[60].seq, 12, "im Speicher: Zahl als Schlüssel")
  song:changed()
  local saved = E.saved(old)
  local keys = {}
  for k in pairs(saved.bumps) do keys[#keys + 1] = string.format("%q", k) end
  eq(table.concat(keys, ","), '"60"', "gespeichert: Schlüssel wieder als Text")
  local b = saved.bumps["60"]
  check(b.seq == 12 and b.trigger == "Temp" and b.enabled == true and b.cue == 2, "Werte des Bumps gleich")
  check(saved.tc_no == 5 and saved.project_id == "{OLD}" and saved.project_name == "Alt", "übrige Werte gleich")
  check(saved.main and saved.main.enabled == true, "fehlende Felder mit Standardwerten ergänzt")
end

---------------------------------------------------------------- GUIDs der Cues aus MA merken
do
  local E = fresh_song()
  local base_analyze = E.project.analyze
  E.project.analyze = function(S)
    local R = base_analyze(S)
    local g = {}
    for id, v in pairs(S.cue_guids) do g[#g + 1] = id .. "=" .. v.c .. "/" .. tostring(v.f) end
    table.sort(g)
    R.doc.guids = table.concat(g, ",")
    R.sig = json.encode(R.doc)
    return R
  end
  local A = E.live_a()
  A.markers = { { id = "{M1}" }, { id = "{M2}" } }
  E.frame("x")
  local song = E.song
  local function answer(res) song:sync(); song:on_result(res) end -- Antwort von MA auf einen Sync
  local G1, G2, F1 = string.rep("1", 32), string.rep("2", 32), string.rep("F", 32)
  answer({ ok = true, msg = "ok", times = { seq = 40, cues = {
    ["{M1}"] = { n = "1", g = G1, fg = F1 }, ["{M2}"] = { n = "2" }, ["{ALT}"] = { n = "9", g = G2 } } } })
  check(song.S.cue_guids["{M1}"].c == G1 and song.S.cue_guids["{M1}"].f == F1, "GUID von Cue und Follow-Cue gemerkt")
  eq(song.S.cue_guids["{M2}"], nil, "ohne GUID in der Meldung nichts gemerkt")
  eq(song.S.cue_guids["{ALT}"], nil, "nur Marker des Projekts")
  eq(E.saved(A).cue_guids["{M1}"].c, G1, "im Projekt gespeichert")
  check(song.R.doc.guids:find(G1, 1, true) ~= nil, "nächstes Dokument trägt die GUID")
  check(song:is_current(), "gilt als gesendet: Live schickt nicht noch einmal")
  eq(E.sends(function() E.frame() end), 0, "kein zweiter Sync wegen der GUIDs")
  answer({ ok = true, msg = "ok", times = { seq = 40, cues = { ["{M2}"] = { n = "2", g = G2 } } } })
  check(song.S.cue_guids["{M1}"].c == G1 and song.S.cue_guids["{M2}"].c == G2, "fehlt ein Marker in der Meldung, bleibt seine GUID")
  answer({ ok = false, msg = "abgelehnt", times = { seq = 40, cues = { ["{M1}"] = { n = "5", g = G2 } } } })
  eq(song.S.cue_guids["{M1}"].c, G1, "abgelehnter Sync ändert nichts")
  A.markers = { { id = "{M2}" } }
  E.frame("y")
  answer({ ok = true, msg = "ok", times = { seq = 40, cues = {} } })
  check(song.S.cue_guids["{M1}"] == nil and song.S.cue_guids["{M2}"].c == G2, "gelöschter Marker: GUID vergessen")
end

---------------------------------------------------------------- vor dem ersten Speichern eingerichtet
do
  local E = fresh_song()
  local song = E.song
  local unsaved = E.tab("", "unbenannt")
  E.frame(nil, unsaved)
  E.setup("Neu", 3)
  eq(song.S.project_path, "", "ohne Datei kein Pfad")
  unsaved.path, unsaved.name = "/songs/Neu.RPP", "Neu"
  E.frame()
  eq(E.saved(unsaved).project_path, "/songs/Neu.RPP", "Pfad nach dem ersten Speichern nachgetragen")
end

---------------------------------------------------------------- Vertrag mit ma3ts/net.lua
-- Was songs.lua von der Verbindung nutzt, steht im Quelltext (deps.net:Methode(…), deps.net.Feld; Zuweisungen wie
-- on_result setzt songs selbst). Beide echten Verbindungen müssen es anbieten; der Fake oben ist kein Maßstab.
local function used_by_songs()
  local f = assert(io.open("reaper/ma3ts/songs.lua"))
  local methods, fields = {}, {}
  for line in f:lines() do
    if not line:match("^%s*%-%-") then
      for m in line:gmatch("deps%.net:([%w_]+)%(") do methods[m] = true end
      for k, op in line:gmatch("deps%.net%.([%w_]+)%s*(=?=?)") do if op ~= "=" then fields[k] = true end end
    end
  end
  f:close()
  return methods, fields
end

do
  local q, out = {}, {}
  local socket = { udp4 = function() return {
    settimeout = function() end, setsockname = function() end, close = function() end,
    sendto = function(_, d) out[#out + 1] = json.decode(d); return #d end,
    receivefrom = function() local x = table.remove(q, 1); if x then return x, "127.0.0.1", protocol.DEFAULT_PORT end end } end }
  local clock = 0
  local real = netlib.new(socket, function() return clock end)
  local methods, fields = used_by_songs()
  check(methods.ready and methods.start_sync and fields.connected and not fields.on_result,
    "Quelltext gelesen: Methoden und gelesene Felder gefunden, gesetzte Rückrufe nicht")
  for name, net in pairs({ ["net.new"] = real, ["net.offline"] = netlib.offline("x") }) do
    for m in pairs(methods) do check(type(net[m]) == "function", name .. " bietet " .. m) end
    for k in pairs(fields) do check(net[k] ~= nil, name .. " bietet " .. k) end
  end

  -- die echte Verbindung ruft die Rückrufe, die songs setzt
  local E = fresh_song(real)
  E.clock = clock
  local function poll() clock = E.clock; real:poll() end
  local function last_sent(t) for i = #out, 1, -1 do if out[i].t == t then return out[i] end end end
  q[1] = json.encode({ t = "hello", v = protocol.VERSION })
  poll()
  check(real.connected, "echte Verbindung: verbunden")
  E.frame(nil, E.tab("/songs/A.RPP", "A"))
  E.setup("Opening", 1)
  E.song:sync()
  q[1] = json.encode({ t = "result", id = last_sent("sync").id, ok = true, msg = "von MA" })
  poll()
  eq(E.song.result and E.song.result.msg, "von MA", "net ruft on_result von songs")
  E.song.S.main.seq = 40
  E.song:changed()
  E.clock = E.clock + netlib.TIMES_EVERY + 1
  E.frame()
  poll()
  local ask = last_sent("times")
  q[1] = json.encode({ t = "times", id = ask and ask.id, seq = 40, cues = {} })
  poll()
  eq(E.song.times and E.song.times.seq, 40, "net ruft on_times von songs")
end

---------------------------------------------------------------- Bump-Actions: Abweichung in MA, Übernehmen, Schreiben
do
  local core = require("ma3ts.core")
  local E = fresh_song()
  local song, net = E.song, E.net
  local base_analyze = E.project.analyze
  E.project.analyze = function(S)
    local R = base_analyze(S)
    local doc = core.make_doc({ project_id = S.project_id, tc_no = S.tc_no }, nil, core.build_bumps(E.active.notes or {}, S.bumps))
    R.doc.bumps, R.doc.tc.offset = doc.bumps, 0
    return R
  end
  local A = E.tab("/songs/A.RPP", "A")
  A.notes = { { pitch = 60, start = 1, stop = 2 }, { pitch = 60, start = 3, stop = 4 } }
  A.pitches = { [60] = { label = "Kick", count = 2 } }
  E.frame(nil, A)
  E.setup("Opening", 7)
  local function temp() song.S.bumps[60] = { seq = 25, trigger = "Temp", enabled = true }; song:changed() end
  temp()
  local function report(ev, b)
    net.on_times({ tc = 7, off = 0, bumps = { ["25"] = { b = b or { ["60p"] = "Temp", ["60u"] = "Temp~" }, ev = ev } } })
  end
  eq(#song:bump_drifts(), 0, "ohne Verbindung keine Abweichung")
  net.connected = true
  report({ Temp = { 1000, 3000 }, ["Temp~"] = { 2000, 4000 } })
  eq(#song:bump_drifts(), 0, "MA wie Reaper: keine Abweichung")

  report({ Top = { 1000, 3000 }, ["Go+"] = { 2000, 4000 } })
  local d = song:bump_drifts()
  check(#d == 2 and d[1].role == "60p" and d[1].ma == "Top" and d[2].role == "60u" and d[2].ma == "Go+", "Press und Unpress in MA geändert")
  check(d[1].name == "Kick" and not d[1].unpress and d[2].unpress, "mit Name und Art")
  check(songs.adoptable(d[1]) and songs.adoptable(d[2]), "beide übernehmbar")

  -- nur den Press übernehmen: am Note-Ende bleibt das Loslassen von Temp
  eq(#song:adopt_bumps({ "60p" }), 0, "übernommen")
  eq(song.S.bumps[60].trigger, "Top", "Press aus MA")
  eq(song.S.bumps[60].off, "Temp~", "Unpress bleibt Temp loslassen")
  d = song:bump_drifts()
  check(#d == 1 and d[1].role == "60u", "Unpress weiter abweichend")
  song:adopt_bumps({ "60u" })
  eq(song.S.bumps[60].off, "Go+", "Unpress aus MA")
  eq(#song:bump_drifts(), 0, "danach keine Abweichung")
  check(mentions(E.saved(A).bumps["60"].off, "Go+"), "gespeichert im Projekt")

  -- Goto mit Ziel-Cue; Release als Press und unbekannte Tokens kann Reaper nicht übernehmen
  temp()
  report({ ["Goto 2"] = { 1000, 3000 }, Learn = { 2000, 4000 } })
  local skipped = song:adopt_all()
  eq(song.S.bumps[60].trigger .. " " .. song.S.bumps[60].cue, "Goto 2", "Goto mit Cue aus MA")
  check(#skipped == 1 and skipped[1].role == "60u" and skipped[1].ma == "Learn", "Learn kennt Reaper nicht")
  temp()
  report({ ["Temp~"] = { 1000, 2000, 3000, 4000 } }, {})
  d = song:bump_drifts()
  eq(songs.adoptable(d[1]), false, "Release als Press: nicht übernehmbar")

  -- In MA schreiben: force_bumps, einzeln oder alle
  temp()
  report({ Top = { 1000, 3000 }, ["Go+"] = { 2000, 4000 } })
  eq(E.sends(function() song:write_bumps({ "60u" }) end), 1, "In MA: ein Sync")
  eq(table.concat(E.last().force_bumps, ","), "60u", "mit force_bumps")
  song:on_result({ ok = true, msg = "ok" })
  song:write_all()
  eq(table.concat(E.last().force_bumps, ","), "60p,60u", "Alle aus Reaper schreiben")
  eq(E.last().force_times, nil, "ohne Cue-Abweichung keine force_times")

  -- Antwort für einen anderen Timecode zählt nicht
  net.on_times({ tc = 8, off = 0, bumps = { ["25"] = { ev = { Top = { 1000 } } } } })
  eq(#song:bump_drifts(), 0, "anderer Timecode: keine Abweichung")
  E.frame()
  eq(net.watched.tc .. " " .. tostring(net.watched.pid), "7 " .. song.S.project_id, "fragt Timecode und Projekt ab")
end
