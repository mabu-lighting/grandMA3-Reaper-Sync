-- tests/core_test.lua: Song → Sync-Dokument (ma3ts/core.lua)
local core = require("ma3ts.core")
local T = require("lib")
local check, eq = T.check, T.eq

local function evs(b)
  local t = {}
  for _, e in ipairs(b.events) do t[#t + 1] = string.format("%.3f %s %s", e.t, e.trigger, e.on and "on" or "off") end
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
  eq(b[3].cue, 3, "Goto-Cue")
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
  local doc = core.make_doc({ tc_no = 1, main_seq = 5 }, m, {})
  eq(doc.main.markers[1].follow, true, "Follow im Dokument")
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
  eq(core.parse_tc("03:00:00:00"), 10800, "parse_tc")
  eq(core.parse_tc("00:00:01:15", 29.97), 1 + 15 / 29.97, "parse_tc mit gebrochener Bildrate")
  eq(core.parse_tc("01.00.00.00"), 3600, "parse_tc mit Punkten")
  eq(core.parse_tc("."), 0, "parse_tc: Unlesbares zählt als 0")
  eq(core.parse_tc("12.5"), 12.5, "parse_tc: Sekunden")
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
  eq(doc.bumps[1].cue, core.DEFAULT_CUE, "Goto ohne eingetragene Cue bekommt die Standard-Cue")
  eq(doc.bumps[2].cue, nil, "Trigger ohne Cue sendet keine Cue")
  eq(doc.main.name, "Main - Opening", "Main-Name: Projekt hinten")
  doc.tc.no = protocol.MAX_POOL + 1
  check(protocol.check_doc(doc) ~= nil, "Timecode-Nummer über dem Pool-Bereich abgelehnt")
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
  for _, bad in ipairs({ { page = 0, wing = 1 }, { page = 10000, wing = 1 }, { page = 1.5, wing = 1 }, { page = 1, wing = 7 }, { page = 1 } }) do
    doc.exec = bad
    check(protocol.check_doc(doc) ~= nil, string.format("Page %s / Wing %s abgelehnt", tostring(bad.page), tostring(bad.wing)))
  end
  doc.exec = nil
  doc.bumps[1].key = "Blink"
  check(protocol.check_doc(doc) ~= nil, "unbekannte Taste abgelehnt")

  local l = protocol.exec_layout(1, 3)
  eq(string.format("%d %d %d %d %d", l.main, l.main_top, l.bumps[1], l.bumps[2], l.bumps[3]), "201 301 101 102 103", "Wing 1")
  l = protocol.exec_layout(2, 1)
  eq(string.format("%d %d %d", l.main, l.main_top, l.bumps[1]), "216 316 116", "Wing 2 beginnt bei Spalte 16")
  l = protocol.exec_layout(6, 16)
  eq(l.main, 276, "Wing 6 beginnt bei Spalte 76"); eq(l.bumps[15], 190, "letzter Platz 190"); eq(l.bumps[16], false, "dahinter kein Platz")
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
  check(ms[1].own_times and not ms[4].own_times, "eigene Zeiten markiert")
  check(ms[1].own_f and ms[1].own_d and ms[2].own_f and not ms[2].own_d, "eigene Zeiten je Fade und Delay markiert")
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

  local doc = core.make_doc({ project_id = "{P}", project_name = "P", tc_no = 1, main_seq = 5 }, ms, {})
  check(doc.main.markers[1].fade == 1 and doc.main.markers[1].delay == 2, "Zeiten im Sync-Dokument")
  eq(doc.main.markers[1].fade_spec, nil, "nur Sekunden gehen an MA")
  local protocol = require("ma3ts.protocol")
  doc.v = protocol.VERSION
  eq(protocol.check_doc(doc), nil, "Dokument mit Zeiten angenommen")
  doc.main.markers[1].fade = -1
  check(protocol.check_doc(doc) ~= nil, "negative Fade-Zeit abgelehnt")
  doc.main.markers[1].fade, doc.main.markers[1].delay = 1, 0 / 0
  check(protocol.check_doc(doc) ~= nil, "ungültige Delay-Zeit abgelehnt")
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
