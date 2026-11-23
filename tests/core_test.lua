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
