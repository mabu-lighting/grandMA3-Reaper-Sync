-- tests/core_test.lua: Song → Sync-Dokument (ma3ts/core.lua)
local core = require("ma3ts.core")
local T = require("lib")
local check, eq = T.check, T.eq

local function evs(b)
  local t = {}
  for _, e in ipairs(b.events) do t[#t + 1] = string.format("%.3f %s %s", e.t, e.trigger, e.on and "on" or "off") end
  return table.concat(t, ", ")
end

-- Events mit Rolle und Ziel-Cue: "1.000 Top 60p, 2.000 Goto 2 60u"
local function acts(b)
  local t = {}
  for _, e in ipairs(b.events) do
    t[#t + 1] = string.format("%.3f %s %s", e.t, require("ma3ts.protocol").action(e.trigger, e.on, e.cue), e.role)
  end
  return table.concat(t, ", ")
end

---------------------------------------------------------------- Bumps
do
  local map = {
    [0] = { seq = 25, trigger = "Top" }, [1] = { seq = 26, trigger = "Temp" },
    [2] = { seq = 27, trigger = "Flash", enabled = false }, [3] = { seq = 28, trigger = "Goto", cue = 3 },
    [4] = { seq = 29 },  -- ohne Trigger → ignoriert
  }
  local b = core.build_bumps({
    { pitch = 0, start = 1, stop = 1.2 }, { pitch = 1, start = 2, stop = 3 }, { pitch = 1, start = 3, stop = 4 },
    { pitch = 2, start = 5, stop = 6 }, { pitch = 3, start = 7, stop = 7.1 }, { pitch = 4, start = 8, stop = 9 },
    { pitch = 9, start = 8, stop = 9 },
  }, map)
  eq(#b, 3, "3 Bump-Sequenzen")
  eq(evs(b[1]), "1.000 Top on", "Top nur Press")
  eq(evs(b[2]), "2.000 Temp on, 2.980 Temp off, 3.000 Temp on, 4.000 Temp off", "Temp: Release vor erneutes Press")
  eq(b[3].seq, 28, "Goto-Sequenz")
  eq(b[3].events[1].cue, 3, "Goto-Cue am Event")
  eq(b[1].seq .. " " .. b[2].seq .. " " .. b[3].seq, "25 26 28", "deaktiviert/ohne Trigger/ohne Mapping ignoriert")
  local b2 = core.build_bumps({ { pitch = 1, start = 1, stop = 5 }, { pitch = 1, start = 2, stop = 3 } }, map)
  eq(evs(b2[1]), "1.000 Temp on, 2.000 Temp on, 5.000 Temp off", "Überlappung: ein Release am Ende")
  local b3 = core.build_bumps({ { pitch = 0, start = 10.12345, stop = 11 } }, map, { time0 = 10 })
  eq(evs(b3[1]), "0.123 Top on", "time0 + Rundung")
end

---------------------------------------------------------------- Marker
do
  local m = core.prepare_markers({
    { id = "{B}", name = "zwei", t = 5, num = 2 }, { id = "{A}", name = " eins ", t = 1, num = 1 },
    { id = "{A}", name = "doppelt", t = 9 }, { id = "{C}", name = "", t = 7, num = 7 }, { id = "", name = "ohne id", t = 3 },
  }, { time0 = 0.5 })
  eq(#m, 3, "Duplikate und Marker ohne ID entfernt")
  eq(m[1].id, "{A}", "nach Zeit sortiert")
  eq(m[1].name, "eins", "Name getrimmt")
  eq(m[1].t, 0.5, "time0 abgezogen")
  eq(m[3].name, "Marker 7", "leerer Name → Marker <Nr>")
end

---------------------------------------------------------------- Follow-Marker
do
  local m = core.prepare_markers({ { id = "{A}", name = "Hit++", t = 1 }, { id = "{B}", name = "Drop ++", t = 2 },
    { id = "{C}", name = "Plus+", t = 3 }, { id = "{D}", name = "++", t = 4, num = 9 } })
  eq(m[1].name, "Hit", "Hit++ → Name Hit")
  eq(m[1].follow, true, "Hit++ → Follow")
  eq(m[2].name, "Drop", "Leerzeichen vor ++")
  eq(m[3].follow, nil, "einzelnes + ist kein Follow")
  eq(m[4].name, "Marker 9", "nur ++ → Marker <Nr> mit Follow")
  eq(m[4].follow, true, "nur ++ → Follow")
  m[1].g, m[1].fg = string.rep("A", 32), string.rep("B", 32)
  local doc = core.make_doc({ tc_no = 1, main_seq = 5 }, m, {})
  eq(doc.main.markers[1].follow, true, "Follow im Dokument")
  check(doc.main.markers[1].g == m[1].g and doc.main.markers[1].fg == m[1].fg and doc.main.markers[2].g == nil,
    "Cue-GUIDs aus Reaper im Dokument")
end

---------------------------------------------------------------- Follow-Cue für alle Marker
do
  local raw = { { id = "{A}", name = "Intro", t = 1 }, { id = "{B}", name = "Hit /f2 ++", t = 2 } }
  local m = core.prepare_markers(raw, { follow_all = true })
  check(m[1].follow == true and m[2].follow == true, "follow_all: jeder Marker hat Follow")
  check(m[1].name == "Intro" and m[2].name == "Hit" and m[2].fade == 2, "Namen und Zeiten bleiben")
  m = core.prepare_markers(raw, { follow_all = false })
  check(m[1].follow == nil and m[2].follow == true, "aus: nur ++")
end

---------------------------------------------------------------- Nächste freie Bump-Sequenz
do
  local in_ma = {}
  local function next_seq(S) return core.next_seq(S, function(no) return in_ma[no] == true end) end
  local S = { main = { seq = 1501 }, bumps = { [60] = { seq = 1502 }, [61] = { seq = 1503 }, [62] = { seq = 1504 }, [63] = {} } }
  eq(next_seq(S), 1505, "Main 1501, Bumps 1502-1504 → 1505")
  in_ma[1505] = true
  eq(next_seq(S), 1506, "1505 in MA belegt → 1506")
  S.bumps[61].seq = nil
  eq(next_seq(S), 1503, "Lücke zuerst")
  in_ma[1503] = true
  eq(next_seq(S), 1506, "Lücke in MA belegt")
  eq(next_seq({ main = {}, song_no = 15, bumps = {} }), 1502, "ohne Main: aus der Song-Nummer")
  eq(next_seq({ main = {}, bumps = { [1] = { seq = 40 }, [2] = { seq = 7 } } }), 41, "nur Bumps: nach dem höchsten")
  eq(next_seq({ main = {}, bumps = {} }), nil, "kein Anhaltspunkt: kein Vorschlag")
  eq(next_seq({ main = { seq = 1598 }, bumps = { [1] = { seq = 1599 } } }), nil, "Block des Songs voll: kein Vorschlag aus dem nächsten Song")
end

---------------------------------------------------------------- Dokument + Pakete
do
  local doc = core.make_doc({ tc_no = 2, project_name = 'AMG "Reveal"', offset = 10800, duration = 262, main_seq = 39 },
    { { id = "{A}", name = "TC Start", t = 0 } }, { { seq = 25, events = { { t = 1, trigger = "Top", on = true } } } })
  eq(doc.tc.name, "AMG 'Reveal'", "Timecode heißt wie das Projekt, Anführungszeichen ersetzt")
  eq(doc.main.trigger, "Go+", "Main-Trigger Standard Go+")
  eq(doc.bumps[1].ev[1][2], "Top", "Event-Trigger")
  local nd = core.make_doc({ tc_no = 2, project_id = "{P}", project_name = "Opening", main_seq = 9 }, {},
    { { seq = 25, name = "Clap", events = {} } })
  eq(nd.project.id, "{P}", "Projekt-ID im Dokument")
  eq(nd.bumps[1].name, "Clap - Opening", "Bump-Name: Projekt hinten")
  eq(core.seq_name("Main", ""), "Main", "ohne Projektname nur der Name")
  eq(core.make_doc({ tc_no = 1, project_id = "{P}", project_name = "O", tag = ' Show "A" ' }, nil, {}).tag, "Show 'A'", "Tag im Dokument, bereinigt")
  eq(core.make_doc({ tc_no = 1, project_id = "{P}", project_name = "O", tag = "" }, nil, {}).tag, nil, "leerer Tag fehlt im Dokument")
  eq(nd.bumps[1].note, "Clap", "reiner Notenname zusätzlich")
  local tc = require("ma3ts.tc")
  eq(tc.parse_tc("03:00:00:00"), 10800, "parse_tc")
  check(math.abs(tc.parse_tc("00:00:01:15", 29.97) - 1.5005) < 1e-4, "parse_tc mit gebrochener Bildrate: 15 Bilder = 0,5005 s")
  eq(tc.parse_tc("01.00.00.00"), 3600, "parse_tc mit Punkten")
  eq(tc.parse_tc("."), 0, "parse_tc: Unlesbares zählt als 0")
  eq(tc.parse_tc("12.5"), 12.5, "parse_tc: Sekunden")
  local a, b = { x = 1, y = { 1, 2 } }, {}
  b.y = { 1, 2 }; b.x = 1
  eq(core.signature(a), core.signature(b), "Signatur unabhängig von der Reihenfolge der Schlüssel")
  check(core.signature({ y = { 2, 1 } }) ~= core.signature({ y = { 1, 2 } }), "Signatur: Reihenfolge in Listen zählt")
end

---------------------------------------------------------------- Bumps: Press und Unpress
do
  local function one(m, notes) return core.build_bumps(notes or { { pitch = 60, start = 1, stop = 2 } }, { [60] = m })[1] end
  eq(acts(one({ seq = 5, trigger = "Temp" })), "1.000 Temp 60p, 2.000 Temp~ 60u", "Temp: Loslassen ohne eigene Wahl")
  eq(acts(one({ seq = 5, trigger = "Top" })), "1.000 Top 60p", "Top: nichts am Note-Ende")
  eq(acts(one({ seq = 5, trigger = "Top", off = "Go+" })), "1.000 Top 60p, 2.000 Go+ 60u", "Top, am Ende Go+")
  eq(acts(one({ seq = 5, trigger = "Temp", off = "none" })), "1.000 Temp 60p", "Temp ohne Loslassen")
  eq(acts(one({ seq = 5, trigger = "Goto", cue = 1, off = "Goto", off_cue = 2 })), "1.000 Goto 1 60p, 2.000 Goto 2 60u",
    "Goto Cue 1, am Ende Goto Cue 2")
  eq(acts(one({ seq = 5, trigger = "Top", off = "Goto" })), "1.000 Top 60p, 2.000 Goto 1 60u", "Unpress Goto ohne Cue: Cue 1")
  eq(acts(one({ seq = 5, trigger = "Top", off = "release" })), "1.000 Top 60p", "Loslassen geht nur bei Triggern mit Release")
  eq(acts(one({ seq = 5, trigger = "Top", off = "Temp~" })), "1.000 Top 60p, 2.000 Temp~ 60u", "Loslassen eines anderen Triggers")
  eq(acts(one({ seq = 5, trigger = "Temp", off = "Temp~" })), "1.000 Temp 60p, 2.000 Temp~ 60u", "eigener Release wie Loslassen")
  eq(acts(one({ seq = 5, trigger = "Top", off = "Blink" })), "1.000 Top 60p", "unbekannte Unpress-Action: nichts")
  -- direkt folgende Noten: Unpress vor dem nächsten Press, Loslassen RELEASE_GAP davor
  local two = { { pitch = 60, start = 1, stop = 2 }, { pitch = 60, start = 2, stop = 3 } }
  eq(acts(one({ seq = 5, trigger = "Top", off = "Go+" }, two)), "1.000 Top 60p, 2.000 Go+ 60u, 2.000 Top 60p, 3.000 Go+ 60u",
    "gleiche Zeit: Note-Ende zuerst")
  eq(acts(one({ seq = 5, trigger = "Temp" }, two)), "1.000 Temp 60p, 1.980 Temp~ 60u, 2.000 Temp 60p, 3.000 Temp~ 60u",
    "Loslassen rückt vor das nächste Press")
  -- überlappende Noten mit Unpress-Trigger: jede Note hat ihr Ende
  local over = { { pitch = 60, start = 1, stop = 5 }, { pitch = 60, start = 2, stop = 3 } }
  eq(acts(one({ seq = 5, trigger = "Top", off = "Go+" }, over)), "1.000 Top 60p, 2.000 Top 60p, 3.000 Go+ 60u, 5.000 Go+ 60u",
    "Überlappung mit Unpress-Trigger")
  -- zwei Noten auf einer Sequenz: eigene Rollen
  local b = core.build_bumps({ { pitch = 60, start = 1, stop = 2 }, { pitch = 62, start = 1.5, stop = 3 } },
    { [60] = { seq = 5, trigger = "Top", off = "Go+" }, [62] = { seq = 5, trigger = "Temp" } })
  eq(acts(b[1]), "1.000 Top 60p, 1.500 Temp 62p, 2.000 Go+ 60u, 3.000 Temp~ 62u", "Rollen je Note")
  eq(b[1].key, "Top", "Taste: Trigger der ersten Note")
  -- Actions eines Eintrags
  local p, u = core.bump_actions({ trigger = "Goto", cue = 3, off = "Go+" })
  eq(p .. "|" .. u, "Goto 3|Go+", "bump_actions")
  eq(core.off_of({ trigger = "Flash" }), "release", "off_of: Standard bei Release")
  eq(core.off_of({ trigger = "Go+" }), "none", "off_of: Standard ohne Release")
  eq(core.off_of({ trigger = "Temp", off = "Swop~" }), "Swop~", "off_of: Loslassen eines anderen Triggers")
end

---------------------------------------------------------------- Dokument besteht die Prüfung des Plugins
do
  local protocol = require("ma3ts.protocol")
  local markers = core.prepare_markers({ { id = "{A}", name = "Intro", t = 1 }, { id = "{B}", name = "Hit++", t = 2 } })
  local bumps = core.build_bumps({ { pitch = 1, start = 1, stop = 2 }, { pitch = 2, start = 3, stop = 4 } },
    { [1] = { seq = 30, trigger = "Goto" }, [2] = { seq = 31, trigger = "Flash", cue = 4 } })
  local doc = core.make_doc({ project_id = "{P}", project_name = "Opening", tc_no = 2, offset = 3600, duration = 60,
    tc_slot = "selected", slot_offset = 3600, main_seq = 40, main_trigger = "Goto", tag = "Show" },
    markers, bumps)
  eq(protocol.check_doc(doc), nil, "vollständiges Dokument wird angenommen")
  eq(doc.bumps[1].ev[1][5], 1, "Goto ohne eingetragene Cue bekommt Cue 1")
  eq(doc.bumps[2].ev[1][5], nil, "Trigger ohne Cue sendet keine Cue")
  eq(doc.main.name, "Main - Opening", "Main-Name: Projekt hinten")
end

---------------------------------------------------------------- Executors: Taste je Bump, Page und Wing, Aufteilung
do
  local protocol = require("ma3ts.protocol")
  local bumps = core.build_bumps({ { pitch = 1, start = 1, stop = 2 }, { pitch = 2, start = 3, stop = 4 } },
    { [1] = { seq = 31, trigger = "Temp" }, [2] = { seq = 30, trigger = "Swop" } })
  local doc = core.make_doc({ project_id = "{P}", project_name = "O", tc_no = 2, main_seq = 40, exec = { page = 3, wing = 2 } }, {}, bumps)
  eq(doc.bumps[1].seq, 30, "Bumps nach Sequenz sortiert (= Reihenfolge auf den Executors)")
  eq(doc.bumps[1].key, "Swop", "Taste = Trigger aus Reaper"); eq(doc.bumps[2].key, "Temp", "Taste je Bump")
  eq(doc.exec.page, 3, "Page im Dokument"); eq(doc.exec.wing, 2, "Wing im Dokument")
  eq(protocol.check_doc(doc), nil, "Dokument mit Executors angenommen")
  eq(core.make_doc({ project_id = "{P}", tc_no = 2 }, nil, {}).exec, nil, "ohne Page keine Executors")

  local function plan(wing, n, with_main)
    local d = { main = with_main ~= false and { seq = 40 } or nil, bumps = {} }
    for i = 1, n do d.bumps[i] = { seq = 100 + i } end
    return protocol.exec_plan(d, { page = 3, wing = wing })
  end
  local l = plan(1, 3)
  eq(string.format("%d %d %d %d %d", l.main, l.main_top, l.bumps[1].no, l.bumps[2].no, l.bumps[3].no), "201 301 101 102 103", "Wing 1")
  l = plan(2, 1)
  eq(string.format("%d %d %d", l.main, l.main_top, l.bumps[1].no), "216 316 116", "Wing 2 beginnt bei Spalte 16")
  l = plan(6, 16)
  eq(l.main, 276, "Wing 6 beginnt bei Spalte 76"); eq(l.bumps[15].no, 190, "letzter Platz 190"); eq(l.bumps[16].no, false, "dahinter kein Platz")
  eq(plan(1, 1, false).main, nil, "ohne Main-Sequenz kein Main-Executor")
  local d = { main = { seq = 40 }, bumps = { { seq = 41 }, { seq = 40 }, { seq = 42 } } }
  l = protocol.exec_plan(d, { page = 3, wing = 1 })
  check(#l.bumps == 2 and l.bumps[2].bump.seq == 42 and l.bumps[2].no == 102, "Bump auf der Main-Sequenz bekommt keinen Executor, die anderen rücken auf")
  check(l.managed(201) and l.managed(105) and not l.managed(301) and not l.managed(205), "verwaltet: Main-Feld und Reihe 1xx")
  check(not plan(2, 1).managed(115) and plan(2, 1).managed(116), "verwaltet ab der ersten Spalte des Wings")
end

---------------------------------------------------------------- Steuerbefehle im Markernamen: Fade, Delay, Follow
do
  local function pm(s)
    local name, follow, t = core.parse_marker(s)
    local function f(x) return x and (tostring(x.n) .. x.unit) or "-" end
    return string.format("%s|%s|%s|%s", name, tostring(follow), f(t.f), f(t.d))
  end
  eq(pm("Chorus /f=2b /d=2b ++"), "Chorus|true|2b|2b", "Beispiel: Fade 2 Beats, Delay 2 Beats, Follow")
  eq(pm("Chorus ++ /d=2b /f=2b"), "Chorus|true|2b|2b", "Reihenfolge egal")
  eq(pm("/d=1t Chorus /f=2,6"), "Chorus|false|2.6s|1t", "Komma, Takte, Befehl vorne")
  eq(pm("Hit++ /f=0.5s"), "Hit|true|0.5s|-", "++ direkt am Namen, Sekunden mit s")
  eq(pm("Drop /F=4B"), "Drop|false|4b|-", "Großbuchstaben")
  eq(pm("Drop /f=2x"), "Drop /f=2x|false|-|-", "unbekannte Einheit bleibt im Namen")
  eq(pm("Drop /f=1,2,3"), "Drop /f=1,2,3|false|-|-", "unlesbare Zahl bleibt im Namen")
  eq(pm("Drop /x=2"), "Drop /x=2|false|-|-", "unbekannter Befehl bleibt im Namen")
  -- ohne "=" (ab 4.4.1)
  eq(pm("more /f3t /d2b"), "more|false|3t|2b", "Beispiel ohne =: Fade 3 Takte, Delay 2 Beats")
  eq(pm("more /d2b ++ /f3t"), "more|true|3t|2b", "ohne =: Reihenfolge egal, Follow")
  eq(pm("/d1t Chorus /f2,6"), "Chorus|false|2.6s|1t", "ohne =: Komma, Befehl vorne")
  eq(pm("Hit /f3t++"), "Hit|true|3t|-", "ohne =: ++ direkt am Befehl")
  eq(pm("Mix /f=2b /d1t"), "Mix|false|2b|1t", "mit und ohne = gemischt")
  eq(pm("Drop /f2x"), "Drop /f2x|false|-|-", "ohne =: unbekannte Einheit bleibt im Namen")
  eq(pm("AC/DC 1/F2"), "AC/DC 1/F2|false|-|-", "nur am Wortanfang: / mitten im Wort ist kein Befehl")
  eq(pm("Intro /f"), "Intro /f|false|-|-", "ohne Zahl kein Befehl")
  eq(pm("Intro"), "Intro|false|-|-", "ohne Befehle unverändert")

  -- Namen aus der Tabelle: Befehle und ++ bleiben
  local mn = core.marker_with_name
  eq(mn("Drop /f2b /d1t ++", "Big Drop"), "Big Drop /f2b /d1t ++", "Name ersetzt, Befehle und ++ bleiben")
  eq(mn("Hit++", "Hit 2"), "Hit 2 ++", "++ direkt am Namen bleibt")
  eq(mn("/d1t Chorus /f=2,6", "Refrain"), "Refrain /d1t /f=2,6", "Befehle vorne und mit = bleiben, wie geschrieben")
  eq(mn("Drop /f2x", "Drop"), "Drop", "unlesbarer Befehl gehört zum Namen")
  eq(mn("Intro", ' Big  "Intro" '), "Big 'Intro'", "Name bereinigt wie für MA")
  for _, raw in ipairs({ "Drop /f2b /d1t ++", "Hit++", "/d1t Chorus /f=2,6", "AC/DC 1/F2", "more /f3t /d2b" }) do
    local name, follow, t = core.parse_marker(raw)
    local name2, follow2, t2 = core.parse_marker(mn(raw, name))
    check(name2 == name and follow2 == follow and core.spec_text(t2.f or { n = 0, unit = "-" }) == core.spec_text(t.f or { n = 0, unit = "-" })
      and core.spec_text(t2.d or { n = 0, unit = "-" }) == core.spec_text(t.d or { n = 0, unit = "-" }), "gleicher Name ändert nichts an der Bedeutung: " .. raw)
  end

  -- Zeiten aus der Tabelle in den Markernamen schreiben
  local function mt(raw, f, d) return core.marker_with_times(raw, { f = f, d = d }) end
  local s2b, s1t, s26 = { n = 2, unit = "b" }, { n = 1, unit = "t" }, { n = 2.6, unit = "s" }
  eq(mt("Intro", s2b), "Intro /f2b", "neues Fade hinten")
  eq(mt("Drop /f2b /d1t ++", s1t), "Drop /d1t /f1t ++", "Fade ersetzt, Delay bleibt, ++ bleibt am Ende")
  eq(mt("Drop /f=2b /d1t ++", false, false), "Drop ++", "beide entfernt, auch mit =")
  eq(mt("Hit++", nil, s26), "Hit /d2,6 ++", "Sekunden ohne Einheit, mit Komma; ++ direkt am Namen")
  eq(mt("Drop /f2x", s2b), "Drop /f2x /f2b", "unlesbarer Befehl bleibt stehen")
  eq(mt("AC/DC  live /d1t", { n = 0, unit = "s" }), "AC/DC live /d1t /f0", "0 s; / mitten im Wort bleibt")
  eq(mt("/f1t Chorus", s2b), "Chorus /f2b", "Befehl vorne ersetzt")
  for _, raw in ipairs({ "Drop /f2b /d1t ++", "Hit++", "/d1t Chorus", "A /f=2,6" }) do
    local name, follow, t = core.parse_marker(raw)
    local name2, follow2, t2 = core.parse_marker(mt(raw, s1t, s26))
    check(name2 == name and follow2 == follow and t2.f.n == 1 and t2.f.unit == "t" and t2.d.n == 2.6,
      "umgeschrieben und wieder gelesen: " .. raw)
  end

  -- Tempo je Stelle: bis 10 s 120 BPM 4/4, danach 90 BPM 3/4
  local function tempo(t) if t < 10 then return 120, 4 end return 90, 3 end
  local ms = core.prepare_markers({
    { id = "{A}", name = "A /f=2b /d=1t", t = 2 }, { id = "{B}", name = "B /f=1t", t = 12 },
    { id = "{C}", name = "C /f=2,6", t = 14 }, { id = "{D}", name = "D", t = 16 } }, { tempo = tempo })
  check(ms[1].fade == 1 and ms[1].delay == 2, "120 BPM 4/4: 2 Beats = 1 s, 1 Takt = 2 s")
  eq(ms[2].fade, 2, "90 BPM 3/4: 1 Takt = 3 Beats = 2 s")
  eq(ms[3].fade, 2.6, "Sekunden unabhängig vom Tempo")
  check(ms[4].fade == nil and ms[4].delay == nil, "ohne Befehl und ohne Standard: MA unverändert")
  check(ms[2].delay == nil, "nur Fade angegeben: Delay unverändert")
  check(ms[1].own.f and next(ms[4].own) == nil, "eigene Zeiten markiert")
  check(ms[1].own.f and ms[1].own.d and ms[2].own.f and not ms[2].own.d, "eigene Zeiten je Fade und Delay markiert")
  check(core.same_spec(ms[1].spec.f, { n = 2, unit = "b" }) and core.same_spec(ms[1].spec.d, { n = 1, unit = "t" }),
    "Zeitangabe je Fade und Delay, wie geschrieben")
  local md = core.prepare_markers({ { id = "{A}", name = "A", t = 2 }, { id = "{B}", name = "B /f=1", t = 12 }, { id = "{C}", name = "C /d=1b", t = 12 } },
    { tempo = tempo, fade = core.time_spec("1", "t") })
  check(md[1].fade == 2 and md[1].delay == 0, "Standard 1 Takt bei 120 BPM 4/4: 2 s, Delay 0")
  check(md[2].fade == 1 and md[2].delay == 0, "eigenes Fade schlägt den Standard")
  check(md[3].fade == 2 and md[3].delay == 0.667, "Standard-Fade nach dem Tempo an der Stelle, eigenes Delay")
  eq(core.time_spec("2,5", "b").n, 2.5, "Standardwert mit Komma")
  eq(core.time_spec("2", "x"), nil, "unbekannte Einheit")
  local function ps(t) local v = core.parse_spec(t); return v == false and "leer" or v and (v.n .. v.unit) or "nil" end
  eq(ps("2b"), "2b", "Tabelle: Beats"); eq(ps(" 1 T "), "1t", "Tabelle: Takte mit Leerzeichen")
  eq(ps("2,6"), "2.6s", "Tabelle: Sekunden mit Komma"); eq(ps("0.5s"), "0.5s", "Tabelle: Sekunden mit s")
  eq(ps(""), "leer", "Tabelle: leer = keine eigene Zeit"); eq(ps("2x"), "nil", "Tabelle: unbekannte Einheit")
  eq(ps("b2"), "nil", "Tabelle: Einheit vorne")
  check(core.same_spec(core.parse_spec(core.spec_text(s26)), s26), "Feldtext wieder gelesen: gleiche Zeit")
  check(not core.same_spec({ n = 2, unit = "b" }, { n = 2, unit = "t" }), "andere Einheit: andere Zeit")

  local doc = core.make_doc({ project_id = "{P}", project_name = "P", tc_no = 1, main_seq = 5 }, ms, {})
  check(doc.main.markers[1].fade == 1 and doc.main.markers[1].delay == 2, "Zeiten im Sync-Dokument")
  check(doc.main.markers[1].spec == nil and doc.main.markers[1].own == nil, "nur Sekunden gehen an MA")
  local protocol = require("ma3ts.protocol")
  doc.v = protocol.VERSION
  eq(protocol.check_doc(doc), nil, "Dokument mit Zeiten angenommen")
end

---------------------------------------------------------------- Bump aktiv, Name einer Note
do
  check(core.bump_active({ seq = 3, trigger = "Top" }), "mit Sequenz und Trigger aktiv")
  check(not core.bump_active({ seq = 3, trigger = "Top", enabled = false }), "ausgeschaltet")
  check(not core.bump_active({ seq = 3 }), "ohne Trigger nicht aktiv")
  check(not core.bump_active({ trigger = "Top" }), "ohne Sequenz nicht aktiv")
  check(not core.bump_active({ seq = 3, trigger = "Unbekannt" }), "unbekannter Trigger nicht aktiv")
  eq(core.bump_label(60, "Kick", "Alt"), "Kick", "Notenname aus Reaper zuerst")
  eq(core.bump_label(60, "", "Alt"), "Alt", "sonst der gespeicherte Name")
  eq(core.bump_label(60, nil, ""), "C4", "sonst die Tonhöhe")
end

---------------------------------------------------------------- Namen neuer Bump-Sequenzen
do
  local b = core.build_bumps({ { pitch = 3, start = 1, stop = 2 }, { pitch = 4, start = 1, stop = 2 } },
    { [3] = { seq = 44, trigger = "Top", label = "Boom1-3" }, [4] = { seq = 26, trigger = "Top" } })
  eq(b[2].name, "Boom1-3", "Name aus Mapping")
  eq(b[1].name, nil, "ohne Namen im Mapping kein Name")
end

---------------------------------------------------------------- TC-Slot im Dokument
do
  local d = core.make_doc({ tc_no = 2, offset = 14400, tc_slot = "1", slot_offset = 14400 }, nil, {})
  eq(d.tc.slot, "1", "Slot im Dokument")
  eq(d.tc.slot_offset, 14400, "Slot-Offset im Dokument")
  eq(core.make_doc({ tc_no = 2 }, nil, {}).tc.slot, nil, "ohne Auswahl kein Slot")
end

---------------------------------------------------------------- Ziele aus der Song-Nummer
do
  local function S_with(f) local S = { main = { enabled = true }, bumps = {} }; for k, v in pairs(f or {}) do S[k] = v end; return S end
  local pitches = { [36] = {}, [38] = {}, [40] = {} }
  local function bumps(t) local o = {} for _, e in ipairs(t.bumps) do o[#o + 1] = e.pitch .. ">" .. e.seq end return table.concat(o, " ") end

  local t = core.song_targets(S_with(), 1, pitches)
  eq(string.format("%s %s %s", t.tc, t.main, t.page), "1 101 11", "Song 1: TC 1, Main 101, Page 11")
  eq(bumps(t), "36>102 38>103 40>104", "Bumps ab 102 nach Tonhöhe")
  t = core.song_targets(S_with(), 13, pitches)
  eq(string.format("%s %s %s %s", t.tc, t.main, t.bumps[1].seq, t.page), "13 1301 1302 23", "Song 13: TC 13, Main 1301, Bumps ab 1302, Page 23")
  check(core.targets_missing(t), "leere Ziele fehlen")

  -- gesetzte Ziele bleiben; neue Bumps nehmen keine Nummer, die der Song schon nutzt
  local S = S_with({ tc_no = 5, exec_page = 7, main = { enabled = true, seq = 1302 }, bumps = { [36] = { seq = 1303 } } })
  t = core.song_targets(S, 13, pitches)
  eq(tostring(t.tc) .. tostring(t.main) .. tostring(t.page), "nilnilnil", "gesetzte TC, Main und Page bleiben")
  eq(bumps(t), "38>1304 40>1305", "Bump-Nummern überspringen benutzte")

  -- ausgeschaltete Bumps und ausgeschaltete Main bekommen nichts
  S = S_with({ main = { enabled = false }, bumps = { [38] = { enabled = false } } })
  t = core.song_targets(S, 2, pitches)
  eq(t.main, nil, "Main aus: keine Main-Sequenz")
  eq(bumps(t), "36>202 40>203", "ausgeschaltete Note ohne Sequenz")

  -- alles gesetzt: nichts fehlt, auch wenn die Page aus ist
  S = S_with({ tc_no = 1, main = { enabled = true, seq = 101 }, bumps = { [36] = { seq = 102 } } })
  check(not core.targets_missing(core.song_targets(S, 1, { [36] = {} })), "alle Ziele gesetzt, Page 0 = aus: nichts fehlt")

  -- nur so viele Bumps, wie in den Block des Songs passen
  local many = {}
  for p = 0, 120 do many[p] = {} end
  t = core.song_targets(S_with(), 3, many)
  eq(t.bumps[#t.bumps].seq, 399, "Bumps bleiben im Block 302–399")

  eq(core.song_no("13"), 13, "Song-Nummer aus Text")
  eq(core.song_no("0"), nil, "0 ist keine Song-Nummer")
  eq(core.song_no("1.5"), nil, "keine ganze Zahl")
  eq(core.song_no(tostring(core.SONG_MAX + 1)), nil, "Block über dem Pool von MA")
  check(core.SONG_MAX * core.SONG_BLOCK + core.SONG_BLOCK - 1 <= require("ma3ts.protocol").MAX_POOL, "letzter Block passt in den Pool")
end
