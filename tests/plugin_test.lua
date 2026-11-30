-- tests/plugin_test.lua: grandMA3-Plugin gegen die nachgebaute MA-API
local protocol = require("ma3ts.protocol")
local json = require("ma3ts.json")
local core = require("ma3ts.core")
local T = require("lib")
local check, eq = T.check, T.eq
local mock = require("ma_mock")
local MA, obj, reset, SOCK = mock.MA, mock.obj, mock.reset, mock.SOCK
local events_of, cues_of, owner, track_for = mock.events_of, mock.cues_of, mock.owner, mock.track_for

local clock = 1000
_G.Time = function() return clock end
local P = mock.load_plugin()
-- Sync-Logik: Standardprojekt mit Übernahme; der Besitz-Schutz hat einen eigenen Abschnitt
local raw_apply = P.apply
P.apply = function(d)
  d.v = protocol.VERSION
  d.project = d.project or { id = "{TEST}", name = "Test" }
  if d.takeover == nil then d.takeover = true end
  return raw_apply(d)
end

---------------------------------------------------------------- Neuer Timecode, neue Main-Sequenz
do
  local seq = reset()
  seq(25, "Kick 1")
  local markers = { { id = "{A}", name = "TC Start", t = 0 }, { id = "{B}", name = "small swall", t = 3.085 }, { id = "{C}", name = "Beat", t = 9 } }
  local doc = { v = 2, tc = { no = 60, name = "Test", offset = 10800, duration = 100 },
    main = { seq = 40, name = "Main", trigger = "Go+", markers = markers },
    bumps = { { seq = 25, ev = { { 1, "Top", 1 } } }, { seq = 41, ev = { { 2, "Temp", 1 }, { 3, "Temp", 0 } } }, { seq = 40, ev = { { 5, "Top", 1 } } } } }
  local r = P.apply(doc)
  eq(r.ok, true, "Sync ok: " .. tostring(r.msg))
  eq(cues_of(MA.seqs[40]), "1:TC Start:RS:{A} 2:small swall:RS:{B} 3:Beat:RS:{C}", "Main-Cues mit Notiz")
  eq(r.times.seq, 40, "Cue-Zeiten der Main-Sequenz zurückgemeldet")
  eq(r.times.cues["{B}"].n, "2", "Cue-Nummer zurückgemeldet")
  check(r.times.cues["{B}"].f.i == 0 and r.times.cues["{B}"].f.o == "CueTiming" and r.times.cues["{B}"].b == nil,
    "Fade aus MA, ohne Zeiten aus Reaper keine Notiz dazu")
  local tc = MA.tcs[60]
  eq(tc.props.AutoStop, "No", "Auto Stop aus den Store Preferences des Users")
  eq(tc.props.SwitchOff, "Keep Playbacks", "Switch Off aus den Store Preferences des Users")
  eq(tc.props.Duration, "1m40.000", "Duration aus Reaper")
  eq(tc.props.OffsetTCSlot, "3h00m00.000", "Offset aus Reaper")
  eq(tc.name, "Test", "Name aus Reaper")
  local g = tc.kids[1]
  eq(g.name, "Reaper", "TrackGroup Reaper angelegt")
  local named = {}
  for _, t in ipairs(g.kids) do named[t.name] = t end
  check(named["Main"] and #events_of(named["Main"]) == 3, "Main-Track mit 3 Events")
  eq(events_of(named["Main"])[2].props.CueDestination, MA.seqs[40].kids[4], "Cue-Destination auf Cue 2")
  check(named["Kick 1"] and #events_of(named["Kick 1"]) == 1, "Bump Kick")
  eq(MA.seqs[40].props.Note, "[ReaperSync:{TEST}|Test|Main]", "Besitz-Notiz: Projekt-ID, Projekt, vergebener Name")
  check(named["Sequence 41"] ~= nil, "fehlende Sequenz 41 per Create angelegt")
  local empty_default = 0
  for _, t in ipairs(g.kids) do if t.class == "Track" and not t.props.Target then empty_default = empty_default + 1 end end
  eq(empty_default, 0, "leerer Standard-Track wiederverwendet")
  check(r.warnings[1] and r.warnings[1]:find("Main-Sequenz", 1, true), "Bump auf Main-Sequenz abgelehnt")
  for _, c in ipairs(MA.cmds) do check(not c:find("^Store Sequence"), "keine Sequenz per Store: " .. c) end

  -- zweiter Sync: B umbenannt, C verschoben, neuer Marker E zwischen A und B, A gelöscht
  doc.main.markers = { { id = "{E}", name = "NEU", t = 1 }, { id = "{B}", name = "small swall RENAMED", t = 3.085 }, { id = "{C}", name = "Beat", t = 20 } }
  doc.bumps = { doc.bumps[1] }
  local r2 = P.apply(doc)
  eq(r2.ok, true, "zweiter Sync ok: " .. tostring(r2.msg))
  eq(cues_of(MA.seqs[40]), "0.1:NEU:RS:{E} 1:TC Start:RS:{A} 2:small swall RENAMED:RS:{B} 3:Beat:RS:{C}", "Cues stabil, neuer Cue 0.1 vor B, Umbenennung")
  eq(r2.stats.main.orphaned, 1, "gelöschter Marker: Cue bleibt (verwaist)")
  eq(#events_of(named["Main"]), 3, "Main-Track ersetzt")
  eq(events_of(named["Main"])[3].time, "20.000", "verschobener Marker")
  eq(#events_of(named["Sequence 41"]), 0, "nicht mehr gesendeter Bump geleert")
  eq(#g.kids, 4, "keine doppelten Tracks (Marker + 3)")
end

---------------------------------------------------------------- Follow-Cues
do
  local seq = reset()
  local main = seq(40, "Main")
  local markers = { { id = "{A}", name = "Intro", t = 0 }, { id = "{B}", name = "Hit", t = 5, follow = true }, { id = "{C}", name = "Outro", t = 9 } }
  local doc = { v = 2, tc = { no = 60, name = "T", offset = 0, duration = 20 }, main = { seq = 40, trigger = "Go+", markers = markers }, bumps = {} }
  local r = P.apply(doc)
  eq(r.ok, true, "Sync mit Follow ok: " .. tostring(r.msg))
  eq(cues_of(main), "1:Intro:RS:{A} 2:Hit:RS:{B} 2.1:++Hit:RS:{B}+F 3:Outro:RS:{C}", "Follow-Cue 2.1 \"++Hit\"")
  local f
  for _, c in ipairs(main.kids) do if c.no == 2100 then f = c end end
  eq(f and f.props.TrigType, "Follow", "Trigger Follow gesetzt")
  check(r.times.cues["{B}"].n == "2" and r.times.cues["{B}"].fn == "2.1", "Rückmeldung Cue + Follow-Cue")
  eq(#r.warnings, 0, "keine Hinweise")
  local n = #main.kids
  P.apply(doc)
  eq(#main.kids, n, "erneuter Sync: keine doppelten Cues")
  -- Marker umbenannt: Follow-Cue folgt dem Namen
  markers[2].name = "Big Hit"
  P.apply(doc)
  check(cues_of(main):find("2.1:++Big Hit", 1, true), "Follow-Cue umbenannt")
  -- ++ entfernt: Follow-Cue bleibt (verwaist)
  markers[2].follow = nil
  local r3 = P.apply(doc)
  eq(r3.stats.main.orphaned, 1, "Follow-Cue ohne ++ verwaist")
  eq(r3.unfollowed and r3.unfollowed["{B}"], "2.1", "Follow-Cue ohne ++ an Reaper gemeldet")
  eq(r3.unfollowed["{A}"], nil, "Marker ohne Follow-Cue nicht gemeldet")
  -- Antwort auf die Nachfrage: löschen (nur Marker ohne ++ mit Follow-Cue)
  doc.drop_follow = { "{B}", "{A}" }
  local r4 = P.apply(doc)
  eq(cues_of(main), "1:Intro:RS:{A} 2:Big Hit:RS:{B} 3:Outro:RS:{C}", "Follow-Cue gelöscht, sonst nichts")
  eq(r4.unfollowed, nil, "danach nichts mehr gemeldet")
  check(r4.msg:find("Follow-Cue gelöscht: 2.1", 1, true), "Meldung nennt den gelöschten Cue: " .. tostring(r4.msg))
  -- wieder ++: neuer Follow-Cue auf der frei gewordenen Nummer; Lösch-Liste gilt dann nicht
  markers[2].follow = true
  P.apply(doc)
  check(cues_of(main):find("2.1:++Big Hit:RS:{B}+F", 1, true), "wieder ++: Follow-Cue 2.1 neu, trotz Lösch-Liste")
  -- MA löscht den Cue nicht: Hinweis, weiter gemeldet
  markers[2].follow = nil
  MA.locked_cues = true
  local r5 = P.apply(doc)
  check(r5.warnings[1] and r5.warnings[1]:find("2.1 ließ sich nicht löschen", 1, true), "nicht gelöscht: Hinweis")
  eq(r5.unfollowed and r5.unfollowed["{B}"], "2.1", "nicht gelöschter Follow-Cue weiter gemeldet")
  MA.locked_cues = false
end
do
  local seq = reset()
  local main = seq(40, "Main")
  local function cue(no, name) local c = obj("Cue", name, main); c.no = math.floor(no * 1000 + 0.5); main.kids[#main.kids + 1] = c; return c end
  local c11 = cue(11, "Hit"); c11.props.Note = "RS:{B}"
  cue(11.1, "eigener Cue")
  cue(12, "Weiter"); main.kids[#main.kids].props.Note = "RS:{C}"
  local doc = { v = 2, tc = { no = 61, name = "T", offset = 0, duration = 20 },
    main = { seq = 40, trigger = "Go+", markers = { { id = "{B}", name = "Hit", t = 1, follow = true }, { id = "{C}", name = "Weiter", t = 2 } } }, bumps = {} }
  P.apply(doc)
  check(cues_of(main):find("11.01:++Hit:RS:{B}+F", 1, true), "11.1 belegt → Follow 11.01")
  local main2 = seq(41, "Main2")
  local function cue2(no) local c = obj("Cue", "x", main2); c.no = math.floor(no * 1000 + 0.5); main2.kids[#main2.kids + 1] = c; return c end
  cue2(11).props.Note = "RS:{X}"; cue2(11.1); cue2(11.01); cue2(11.05).props.Note = "RS:{Y}"
  P.apply({ v = 2, tc = { no = 62, name = "T", offset = 0, duration = 20 },
    main = { seq = 41, trigger = "Go+", markers = { { id = "{X}", name = "A", t = 1, follow = true }, { id = "{Y}", name = "B", t = 2 } } }, bumps = {} })
  check(cues_of(main2):find("11.001:++A", 1, true), "11.1 und 11.01 belegt → 11.001")
end

---------------------------------------------------------------- Vorhandener Timecode des Users
do
  local seq = reset()
  local master, kick, snare = seq(39, "AMG Master"), seq(25, "Kick 1"), seq(26, "Snare 1")
  Cmd("Store Timecode 2 /NoConfirm")
  local tc = MA.tcs[2]; tc.name = "AMG Reveal"; tc.props.OffsetTCSlot = "3h00m00:00"
  local g = obj("TrackGroup", "MArkers", tc); tc.kids = { g }
  g:Append("MarkerTrack")
  local function user_track(s, n)
    local t = g:Append("Track"); t.name = "<" .. s.name .. ">"; t.props.Target = s
    local sub = t:Append("TimeRange"):Append("CmdSubTrack")
    for i = 1, n do sub:Append("CmdEvent").time = tostring(i) end
    return t
  end
  local mt, kt, st = user_track(master, 56), user_track(kick, 36), user_track(snare, 0)
  local doc = { v = 2, tc = { no = 2, name = "AMG Reveal", offset = 10800, duration = 262 },
    bumps = { { seq = 25, ev = { { 67.937, "Temp", 1 }, { 68.2, "Temp", 0 } } }, { seq = 26, ev = { { 68.604, "Top", 1 } } } } }
  local r = P.apply(doc)
  eq(r.ok, true, "Sync in vorhandenen Timecode ok: " .. tostring(r.msg))
  eq(#events_of(mt), 56, "Master-Track (MArkers) unverändert")
  eq(#events_of(kt), 2, "Kick: Aufnahme ersetzt")
  eq(events_of(kt)[2].props.Status, "Off", "Kick: Release")
  eq(#events_of(st), 1, "vorbereiteter Snare-Track befüllt")
  eq(#tc.kids, 1, "keine neue TrackGroup")
  eq(kt.name, "<Kick 1>", "Trackname bleibt")
  eq(mt.props.Note, nil, "Master nicht markiert")
  tc.props.OffsetTCSlot = "2h59m00:00"
  P.apply(doc)
  eq(events_of(kt)[1].time, "2m07.937", "abweichender Offset ausgeglichen")
end

---------------------------------------------------------------- Neue Bump-Sequenz bekommt den Notennamen
do
  local b = core.build_bumps({ { pitch = 3, start = 1, stop = 2 }, { pitch = 4, start = 1, stop = 2, label = "aus Note" } },
    { [3] = { seq = 44, trigger = "Top", label = 'Boom1-3' }, [4] = { seq = 26, trigger = "Top" } })
  local doc = core.make_doc({ tc_no = 60 }, nil, b)

  local seq = reset()
  seq(26, "Snare 1")  -- existiert schon
  local r = P.apply(doc)
  eq(r.ok, true, "Sync ok: " .. tostring(r.msg))
  eq(MA.seqs[44] and MA.seqs[44].name, "Boom1-3", "neue Sequenz 44 heißt Boom1-3")
  eq(MA.seqs[26].name, "Snare 1", "bestehende Sequenz nicht umbenannt")
  check(r.msg:find("benannt: 44 Boom1-3", 1, true), "Meldung nennt benannte Sequenz")

  -- Sequenz existiert schon unbenannt ("Sequence 12", z. B. von einem früheren Sync): bekommt jetzt den Namen
  local seq2 = reset()
  seq2(12, "Sequence 12"); seq2(13, "Mein Clap")
  local b2 = core.build_bumps({ { pitch = 0, start = 1, stop = 2 }, { pitch = 1, start = 1, stop = 2 } },
    { [0] = { seq = 12, trigger = "Go+", label = "Hearbeat 1" }, [1] = { seq = 13, trigger = "Top", label = "Clap" } })
  local r2 = P.apply(core.make_doc({ tc_no = 60 }, nil, b2))
  eq(MA.seqs[12].name, "Hearbeat 1", "unbenannte Sequence 12 bekommt den Notennamen")
  eq(MA.seqs[13].name, "Mein Clap", "selbst benannte Sequenz bleibt")
  eq(#r2.warnings, 0, "keine Hinweise")
end

---------------------------------------------------------------- TC-Slot und Offset TC Slot
do
  local seq = reset()
  seq(25, "Kick 1")
  Cmd("Store Timecode 2 /NoConfirm")
  local tc = MA.tcs[2]; tc.props.OffsetTCSlot = "3h00m00:00"; tc.props.TCSlot = "-1"
  local g = obj("TrackGroup", "G", tc); tc.kids = { g }
  local ev = { { 10, "Top", 1 } }
  -- Slot 1 + Offset = Startzeit (4h): Offset wird gesetzt, Events nicht verschoben
  local r = P.apply({ v = 2, tc = { no = 2, name = "x", offset = 14400, duration = 100, slot = "1", slot_offset = 14400 }, bumps = { { seq = 25, ev = ev } } })
  eq(tc.props.TCSlot, "1", "Slot 1 = MA-Wert 1")
  eq(tc.props.OffsetTCSlot, "4h00m00.000", "Offset 4h gesetzt")
  eq(#r.warnings, 0, "keine Hinweise: " .. table.concat(r.warnings, " / "))
  check(r.msg:find("Slot 1, Offset 4h00m00.000", 1, true), "Meldung nennt Slot und Offset")
  local function first_event() local t = track_for(tc, MA.seqs[25]); return t and events_of(t)[1] end
  local e1 = first_event()
  eq(e1 and e1.time, "10.000", "Event nicht verschoben")
  -- eigener Offset 3h59m00 bei TC-Start 4h: Events um 60 s nach hinten
  P.apply({ v = 2, tc = { no = 2, name = "x", offset = 14400, duration = 100, slot = "internal", slot_offset = 14340 }, bumps = { { seq = 25, ev = ev } } })
  eq(tc.props.TCSlot, "-1", "Internal = -1")
  e1 = first_event()
  eq(e1 and e1.time, "1m10.000", "eigener Offset: Event verschoben")
  -- Unverändert: nichts gesetzt
  tc.props.TCSlot = "5"
  P.apply({ v = 2, tc = { no = 2, name = "x", offset = 14340, duration = 100 }, bumps = { { seq = 25, ev = ev } } })
  eq(tc.props.TCSlot, "5", "Slot unverändert")
  -- was das Plugin wirklich setzt: Selected darf nie als Internal landen
  local d2 = { project = { id = "{TEST}", name = "Test" }, tc = { no = 2, name = "AMG Reveal", offset = 0, duration = 10, slot = "selected" }, bumps = {} }
  P.apply(d2); eq(tc.props.TCSlot, "0", "Selected setzt Wert 0")
  d2.tc.slot = "16"; P.apply(d2); eq(tc.props.TCSlot, "16", "Slot 16 setzt Wert 16")
end

---------------------------------------------------------------- Projekt-Besitz (Fall aus der Zeiss-Show)
do
  local seq = reset()
  local OPENING = { id = "{OPENING}", name = "Opening" }
  local LASER = { id = "{LASER}", name = "Laser" }
  local function doc(project, tc_no, main_no, markers, bumps)
    return { v = 3, project = project, takeover = false, tc = { no = tc_no, name = project.name, offset = 0, duration = 100 },
      main = main_no and { seq = main_no, name = "Main - " .. project.name, trigger = "Go+", markers = markers } or nil,
      bumps = bumps or {} }
  end
  local m1 = { { id = "{A}", name = "Start", t = 0 }, { id = "{B}", name = "Hit", t = 5 } }
  local bump = { { seq = 12, name = "Clap - Opening", note = "Clap", ev = { { 1, "Top", 1 } } } }

  -- Opening richtet sich ein: alles neu, gehört Opening, Namen nach Schema
  local r = P.apply(doc(OPENING, 1, 11, m1, bump))
  eq(r.ok, true, "Opening ok: " .. tostring(r.msg))
  eq(MA.tcs[1].name, "Opening", "Timecode heißt wie das Projekt")
  eq(MA.seqs[11].name, "Main - Opening", "Main heißt Main - Opening")
  eq(MA.seqs[12].name, "Clap - Opening", "Bump heißt Clap - Opening")
  eq(owner(MA.tcs[1]).id, "{OPENING}", "Timecode gehört Opening")
  eq(owner(MA.seqs[11]).id, "{OPENING}", "Main gehört Opening")
  eq(owner(MA.seqs[12]).id, "{OPENING}", "Bump gehört Opening")
  local function main_track(tcno, sq) return track_for(MA.tcs[tcno], MA.seqs[sq]) end
  eq(#events_of(main_track(1, 11)), 2, "Main-Track Opening hat 2 Events")
  local n_cues = #MA.seqs[11].kids

  -- Genau der Fehler aus der Show: Laser ohne Marker mit den Zielen von Opening
  local before_cmds = #MA.cmds
  local c = P.apply(doc(LASER, 1, 11, {}, {}))
  eq(c.ok, false, "Laser auf Opening-Timecode abgelehnt")
  eq(c.conflict, true, "als Konflikt gemeldet")
  eq(c.conflicts[1].owner, "Opening", "Konflikt nennt den Besitzer")
  check(c.msg:find("nichts geändert", 1, true), "Meldung sagt: nichts geändert")
  eq(#events_of(main_track(1, 11)), 2, "Main-Events von Opening bleiben")
  eq(#MA.seqs[11].kids, n_cues, "keine fremden Cues")
  eq(#MA.cmds, before_cmds, "kein einziger MA-Befehl")

  -- Laser in eigenen Timecode, aber fremde Main-Sequenz: ebenfalls abgelehnt, nichts angelegt
  local c2 = P.apply(doc(LASER, 2, 11, m1, {}))
  eq(c2.conflict, true, "fremde Main-Sequenz abgelehnt")
  eq(MA.tcs[2], nil, "Timecode 2 wurde nicht angelegt")
  -- fremde Bump-Sequenz: ebenfalls
  local c3 = P.apply(doc(LASER, 2, nil, nil, { { seq = 12, name = "X - Laser", note = "X", ev = { { 1, "Top", 1 } } } }))
  eq(c3.conflict, true, "fremde Bump-Sequenz abgelehnt")

  -- Laser mit eigenen Zielen läuft und berührt Opening nicht
  local r2 = P.apply(doc(LASER, 2, 21, m1, {}))
  eq(r2.ok, true, "Laser mit eigenen Zielen ok: " .. tostring(r2.msg))
  eq(MA.seqs[21].name, "Main - Laser", "Main - Laser")
  eq(#events_of(main_track(1, 11)), 2, "Opening weiter unberührt")

  -- Aufräumen nur eigene Tracks: fremder Track im selben Timecode bleibt nach Übernahme stehen
  local d4 = doc(LASER, 1, nil, nil, { { seq = 22, name = "Y - Laser", note = "Y", ev = { { 2, "Top", 1 } } } })
  d4.takeover = true
  local r4 = P.apply(d4)
  eq(r4.ok, true, "Übernahme ok")
  eq(owner(MA.tcs[1]).id, "{LASER}", "Timecode 1 übernommen")
  eq(#events_of(main_track(1, 11)), 2, "Tracks des alten Besitzers werden nicht geleert")

  -- Projekt umbenannt: alles Verwaltete zieht mit
  local d5 = doc(OPENING, 3, 31, m1, { { seq = 32, name = "Clap - Show", note = "Clap", ev = { { 1, "Top", 1 } } } })
  OPENING.name = "Show"; d5.main.name = "Main - Show"; d5.tc.name = "Show"
  P.apply(d5)
  eq(MA.seqs[31].name, "Main - Show", "neu")
  OPENING.name = "Finale"; d5.main.name = "Main - Finale"; d5.tc.name = "Finale"
  d5.bumps[1].name = "Clap - Finale"
  P.apply(d5)
  eq(MA.seqs[31].name, "Main - Finale", "Main zieht beim Umbenennen mit")
  eq(MA.seqs[32].name, "Clap - Finale", "Bump zieht mit")
  eq(MA.tcs[3].name, "Finale", "Timecode zieht mit")

  -- von MA eindeutig gemachter Name ("Finale#2") zieht beim Umbenennen trotzdem mit
  MA.tcs[3].name = "Finale#2"
  OPENING.name = "Finale2"; d5.tc.name = "Finale2"; d5.main.name = "Main - Finale2"; d5.bumps[1].name = "Clap - Finale2"
  P.apply(d5)
  eq(MA.tcs[3].name, "Finale2", "eindeutig gemachter Name zieht mit")
  OPENING.name = "Finale"; d5.tc.name = "Finale"; d5.main.name = "Main - Finale"; d5.bumps[1].name = "Clap - Finale"
  P.apply(d5)
  -- von Hand umbenannt: bleibt; "Alle Namen neu setzen" überschreibt
  Cmd('Label Sequence 32 "Mein Clap"')
  P.apply(d5)
  eq(MA.seqs[32].name, "Mein Clap", "Handname bleibt")
  d5.force_names = true
  P.apply(d5)
  eq(MA.seqs[32].name, "Clap - Finale", "Alle Namen neu setzen")
  d5.force_names = nil

  -- eigener Notiztext bleibt neben der ID
  MA.seqs[32].props.Note = "Mein Text\n" .. MA.seqs[32].props.Note
  P.apply(d5)
  check(MA.seqs[32].props.Note:find("Mein Text", 1, true), "eigener Notiztext bleibt")
  eq(owner(MA.seqs[32]).id, "{OPENING}", "ID weiter lesbar")
  local _, marks = MA.seqs[32].props.Note:gsub("%[ReaperSync:", "")
  eq(marks, 1, "ID nur einmal in der Notiz")

  -- vorhandene, noch niemandem gehörende Show-Objekte
  local seq2 = reset()
  Cmd("Store Timecode 5 /NoConfirm")
  local tc5 = MA.tcs[5]
  local g5 = tc5:Append("TrackGroup")
  local sub = g5:Append("Track"):Append("TimeRange"):Append("CmdSubTrack"); sub:Append("CmdEvent").time = "1"
  local u = P.apply(doc(OPENING, 5, nil, nil, {}))
  eq(u.conflict, true, "fremder Timecode mit Inhalt ohne Besitzer: erst fragen")
  eq(u.conflicts[1].owner, nil, "noch keinem Projekt zugeordnet")
  local ms = seq2(40, "Eigene Main")
  local cue = obj("Cue", "Programmiert", ms); cue.no = 1000; ms.kids[#ms.kids + 1] = cue
  eq(P.apply(doc(OPENING, 6, 40, m1, {})).conflict, true, "programmierte Sequenz ohne Besitzer: erst fragen")
  -- Altbestand mit eigenen Marker-Cues: wird ohne Rückfrage übernommen
  cue.props.Note = "RS:{A}"
  local mig = P.apply(doc(OPENING, 6, 40, m1, {}))
  eq(mig.ok, true, "Main mit eigenen Marker-Cues: kein Konflikt")
  eq(MA.seqs[40].name, "Eigene Main", "selbst benannte Main bleibt")
  -- Bump ohne Besitzer und von Hand benannt: wird zugeordnet, Name bleibt
  seq2(50, "Kick 1"); seq2(51, "Sequence 51"); seq2(52, "Clap")
  P.apply(doc(OPENING, 7, nil, nil, {
    { seq = 50, name = "Kick - Finale", note = "Kick", ev = { { 1, "Top", 1 } } },
    { seq = 51, name = "Snare - Finale", note = "Snare", ev = { { 1, "Top", 1 } } },
    { seq = 52, name = "Clap - Finale", note = "Clap", ev = { { 1, "Top", 1 } } } }))
  eq(MA.seqs[50].name, "Kick 1", "Handname bleibt")
  eq(MA.seqs[51].name, "Snare - Finale", "Standardname wird ersetzt")
  eq(MA.seqs[52].name, "Clap - Finale", "früherer reiner Notenname wird ersetzt")
  eq(owner(MA.seqs[50]).id, "{OPENING}", "trotzdem zugeordnet")

  -- ohne Projekt-ID wird nichts angenommen
  eq(raw_apply({ v = protocol.VERSION, tc = { no = 1 } }).ok, false, "ohne Projekt-ID abgelehnt")
  eq(raw_apply({ v = protocol.VERSION, project = OPENING, tc = {} }).ok, false, "ohne Timecode abgelehnt")
end

---------------------------------------------------------------- Durchsicht: Namen, Tags, Eingaben, Schutz
do
  -- Namen wie MA: verbotene Zeichen weg, sonst würde nach jedem Sync erneut benannt
  local seq = reset()
  local mk = { { id = "{A}", name = "Intro 1.5", t = 1 }, { id = "{B}", name = "Hit 2.0", t = 2, follow = true } }
  local d = { v = 4, project = { id = "{N}", name = "Probe" }, takeover = true, tc = { no = 70, name = "Probe", offset = 0, duration = 10 },
    main = { seq = 71, name = "Main 1.5 - Probe", trigger = "Go+", markers = mk },
    bumps = { { seq = 72, name = "Clap 2.0 - Probe", note = "Clap 2.0", ev = { { 1, "Top", 1 } } } } }
  local r = P.apply(d)
  eq(r.ok, true, "Sync mit Punkten im Namen ok")
  eq(#r.warnings, 0, "keine Warnung wegen bereinigter Namen")
  eq(MA.seqs[71].name, "Main 15 - Probe", "Main-Name wie MA")
  local before = #MA.cmds
  local r2 = P.apply(d)
  eq(#r2.warnings, 0, "auch beim zweiten Sync keine Warnung")
  local relabel = 0
  for i = before + 1, #MA.cmds do if MA.cmds[i]:find("^Label") then relabel = relabel + 1 end end
  eq(relabel, 0, "zweiter Sync benennt nichts neu (kein Dauer-Umbenennen)")
  eq(r2.stats.main.renamed, 0, "keine Cue-Umbenennung beim zweiten Sync")

  -- altes Schema "Opening - Main" wird beim nächsten Sync zu "Main - Opening"
  seq = reset()
  local o = { v = 4, project = { id = "{O}", name = "Opening" }, takeover = true, tc = { no = 1, name = "Opening", offset = 0, duration = 10 },
    main = { seq = 11, name = "Opening - Main", trigger = "Go+", markers = mk },
    bumps = { { seq = 12, name = "Opening - Clap", note = "Clap", ev = { { 1, "Top", 1 } } } } }
  P.apply(o)
  o.main.name, o.bumps[1].name = "Main - Opening", "Clap - Opening"
  P.apply(o)
  eq(MA.seqs[11].name, "Main - Opening", "alter Main-Name zieht aufs neue Schema um")
  eq(MA.seqs[12].name, "Clap - Opening", "alter Bump-Name zieht aufs neue Schema um")

  -- Tags
  MA.tags[#MA.tags + 1] = { name = "Fremd" }
  Cmd('Assign Tag "Fremd" At Sequence 12')
  o.tag = "Opening"
  local rt = P.apply(o)
  local function has(no, tag) return ((MA.seqs[no].props.Tags or "") .. ","):find(tag .. ":0,", 1, true) ~= nil end
  check(has(11, "Opening") and has(12, "Opening"), "Tag an Main und Bump")
  check(has(12, "Fremd"), "fremder Tag bleibt")
  check(rt.msg:find('Tag "Opening" an 2 Sequenzen', 1, true), "Meldung nennt den Tag")
  eq(#MA.tags, 2, "Tag einmal angelegt")
  eq(owner(MA.seqs[11]).tag, "Opening", "Tag in der Besitz-Notiz")
  before = #MA.cmds
  P.apply(o)
  local assigns = 0
  for i = before + 1, #MA.cmds do if MA.cmds[i]:find("Tag") then assigns = assigns + 1 end end
  eq(assigns, 0, "zweiter Sync: keine Tag-Befehle")
  o.tag = "Show"
  P.apply(o)
  check(has(11, "Show") and not has(11, "Opening"), "neuer Tag ersetzt den alten")
  check(has(12, "Fremd"), "fremder Tag bleibt beim Wechsel")
  o.tag = nil
  P.apply(o)
  check(not has(11, "Show") and not has(12, "Show"), "ohne Tag wird der Projekt-Tag entfernt")
  -- Übernahme durch ein anderes Projekt: dessen Tag ersetzt den alten
  o.tag = "Opening"; P.apply(o)
  local l = { v = 4, project = { id = "{L}", name = "Laser" }, takeover = true, tag = "Laser",
    tc = { no = 2, name = "Laser", offset = 0, duration = 10 }, bumps = { { seq = 12, name = "Clap - Laser", note = "Clap", ev = { { 1, "Top", 1 } } } } }
  P.apply(l)
  check(has(12, "Laser") and not has(12, "Opening"), "Übernahme tauscht den Projekt-Tag")

  -- Eingaben aus dem Netz prüfen, bevor irgendetwas geändert wird
  before = #MA.cmds
  local bad = {
    { tc = { no = 1.5 } }, { tc = { no = "1; Delete Sequence 1" } }, { tc = { no = 0 } },
    { tc = { no = 1 }, main = { seq = -3, markers = {} } },
    { tc = { no = 1 }, bumps = { { seq = 12, ev = { { 1, "Top; Delete", 1 } } } } },
    { tc = { no = 1 }, bumps = { { seq = 12, ev = { { -5, "Top", 1 } } } } },
    { tc = { no = 1, offset = 0 / 0 } },
    { tc = { no = 1 }, main = { seq = 11, markers = { { name = "x", t = 1 } } } },
    { tc = { no = 1 }, drop_follow = { 5 } }, { tc = { no = 1 }, drop_follow = "{A}" },
  }
  for i, b in ipairs(bad) do
    b.v, b.project, b.takeover = protocol.VERSION, { id = "{O}", name = "Opening" }, true
    eq(raw_apply(b).ok, false, "ungültiges Dokument " .. i .. " abgelehnt")
  end
  eq(#MA.cmds, before, "abgelehnte Dokumente ändern nichts")

  -- Tracks älterer Versionen ohne Projekt-ID werden nicht mehr geleert
  seq = reset()
  seq(80, "Alt")
  Cmd("Store Timecode 5 /NoConfirm")
  local g = MA.tcs[5]:Append("TrackGroup")
  local old = g:Append("Track"); old.props.Note = "ReaperSync"; old.props.Target = MA.seqs[80]
  old:Append("TimeRange"):Append("CmdSubTrack"):Append("CmdEvent").time = "1"
  P.apply({ v = 4, project = { id = "{O}", name = "Opening" }, takeover = true, tc = { no = 5, name = "x", offset = 0, duration = 10 },
    bumps = { { seq = 81, name = "Kick - Opening", note = "Kick", ev = { { 2, "Top", 1 } } } } })
  eq(#events_of(old), 1, "alter Track eines unbekannten Projekts bleibt gefüllt")

  -- eigener Track hat Vorrang vor einem von Hand angelegten Track mit demselben Ziel
  local own = track_for(MA.tcs[5], MA.seqs[81])
  local hand = obj("TrackGroup", "Hand", MA.tcs[5]); table.insert(MA.tcs[5].kids, 1, hand)
  local ht = hand:Append("Track"); ht.props.Target = MA.seqs[81]
  ht:Append("TimeRange"):Append("CmdSubTrack"):Append("CmdEvent").time = "7"
  P.apply({ v = 4, project = { id = "{O}", name = "Opening" }, takeover = true, tc = { no = 5, name = "x", offset = 0, duration = 10 },
    bumps = { { seq = 81, name = "Kick - Opening", note = "Kick", ev = { { 2, "Top", 1 }, { 3, "Top", 1 } } } } })
  eq(#events_of(ht), 1, "Hand-Track bleibt unverändert")
  eq(#events_of(own), 2, "eigener Track bekommt die Events")

  -- Ziel per Handle, wenn MA den Namenspfad nicht auflöst
  local rs = P.apply({ v = 4, project = { id = "{O}", name = "Opening" }, takeover = true, tc = { no = 6, name = "x", offset = 0, duration = 10 },
    bumps = { { seq = 82, name = "AC/DC - Opening", note = "AC/DC", ev = { { 1, "Top", 1 } } } } })
  eq(rs.ok, true, "Sync mit / im Namen ok")
  check(track_for(MA.tcs[6], MA.seqs[82]) ~= nil, "Track-Ziel per Handle gesetzt")

  -- Sequenzen nie per Store anlegen
  local keep = MA.pool
  MA.pool = setmetatable({}, { __index = function(_, k)
    if k == "Create" then return function() end end
    if k == "Children" then return function() return {} end end
    return MA.seqs[k]
  end })
  before = #MA.cmds
  local rf = P.apply({ v = 4, project = { id = "{O}", name = "Opening" }, takeover = true, tc = { no = 5, name = "x", offset = 0, duration = 10 },
    bumps = { { seq = 99, name = "X - Opening", note = "X", ev = { { 1, "Top", 1 } } } } })
  MA.pool = keep
  for i = before + 1, #MA.cmds do check(not MA.cmds[i]:find("^Store Sequence"), "kein Store Sequence: " .. MA.cmds[i]) end
  local warned = false
  for _, w in ipairs(rf.warnings or {}) do if w:find("ließ sich nicht anlegen", 1, true) then warned = true end end
  check(warned, "Hinweis, wenn eine Sequenz nicht angelegt werden kann")
end

---------------------------------------------------------------- vergebene Namen: nur einmal melden
do
  local seq = reset()
  seq(90, "Clap - Opening")  -- Name schon vergeben
  local d = { v = 4, project = { id = "{O}", name = "Opening" }, takeover = true, tc = { no = 1, name = "Opening", offset = 0, duration = 10 },
    bumps = { { seq = 91, name = "Clap - Opening", note = "Clap", ev = { { 1, "Top", 1 } } } } }
  P.apply(d)
  MA.seqs[91].name = "Clap - Opening#2" -- wie MA bei doppeltem Namen
  local before = #MA.cmds
  local r = P.apply(d)
  local labels = 0
  for i = before + 1, #MA.cmds do if MA.cmds[i]:find("^Label Sequence 91") then labels = labels + 1 end end
  eq(labels, 0, "eindeutig gemachter Name wird nicht bei jedem Sync neu gesetzt")
  eq(#r.warnings, 0, "und nicht jedes Mal gemeldet")
  d.force_names = true
  before = #MA.cmds
  P.apply(d)
  check(MA.cmds[before + 1] and MA.cmds[before + 1]:find("^Label Sequence 91"), "Alle Namen neu setzen versucht es erneut")

  -- "Name 2" macht MA nie daraus (gemessen: nur "#2"): von Hand vergeben, bleibt auch beim Umbenennen des Projekts
  d.force_names = nil
  MA.seqs[91].name = "Clap - Opening 2"
  d.project.name = "Show"
  d.bumps[1].name = "Clap - Show"
  P.apply(d)
  eq(MA.seqs[91].name, "Clap - Opening 2", "von Hand vergebener Name mit Zahl bleibt")
end

---------------------------------------------------------------- Meldung an Reaper: Listen geändert
do
  -- MA meldet, wann sich Namen oder Besitzer geändert haben
  reset()
  local d = { v = 4, project = { id = "{LC}", name = "Opening" }, takeover = true, tc = { no = 1, name = "Opening", offset = 0, duration = 10 },
    bumps = { { seq = 12, name = "Clap - Opening", note = "Clap", ev = { { 1, "Top", 1 } } } } }
  eq(P.apply(d).lists_changed, true, "erster Sync: Listen geändert")
  eq(P.apply(d).lists_changed, nil, "gleicher Sync: Listen unverändert")
  d.project.name = "Show"
  eq(P.apply(d).lists_changed, true, "Projekt umbenannt: Listen geändert")
end

---------------------------------------------------------------- Server: Nachrichten, Teile, Wiederholungen, Grenzen
do
  reset()
  local out = {}
  P.server.sock = { sendto = function(_, d, ip, port) out[#out + 1] = json.decode(d); return #d end }
  local st = protocol.session("", "test")
  local function send(msg) for _, m in ipairs(protocol.split(st, json, msg)) do P.handle(protocol.pack(st, json, m), "1.2.3.4", 5) end end
  local function results() local n = 0 for _, m in ipairs(out) do if m.t == "result" then n = n + 1 end end return n end

  send({ t = "hello", v = protocol.VERSION })
  eq(out[1].t, "hello", "hello beantwortet")
  eq(out[1].v, protocol.VERSION, "hello nennt die Protokollversion")

  -- großer Sync in Teilen, Teile rückwärts
  local doc = { v = protocol.VERSION, project = { id = "{P}", name = "x" }, takeover = true,
    tc = { no = 9, name = "x", offset = 0, duration = 10 }, bumps = {}, pad = string.rep("x", 20000) }
  local parts = protocol.split(st, json, { t = "sync", id = "abc", doc = doc })
  check(#parts > 1, "großer Sync geteilt")
  for i = #parts, 1, -1 do P.handle(protocol.pack(st, json, parts[i]), "1.2.3.4", 5) end
  eq(out[#out].t, "result", "Ergebnis nach dem letzten Teil")
  eq(out[#out].ok, true, "Sync aus Teilen ok")
  local n_imports = MA.imports
  for i = 1, #parts do P.handle(protocol.pack(st, json, parts[i]), "1.2.3.4", 5) end
  eq(MA.imports, n_imports, "Wiederholung desselben Syncs wird nicht erneut angewendet")
  eq(out[#out].id, "abc", "zwischengespeichertes Ergebnis erneut gesendet")

  clock = clock + 10
  send({ t = "sync", id = "v4", doc = { v = 4 } })
  eq(out[#out].ok, false, "falsche Protokollversion abgelehnt")
  check(tostring(out[#out].msg):find("Protokoll 4 passt nicht", 1, true), "Meldung nennt die Version")
  P.handle(json.encode({ t = "sync", id = "alt", i = 1, n = 1, d = "{}" }), "1.2.3.4", 5)
  check(tostring(out[#out].msg):find("Script ist älter", 1, true), "altes Reaper-Script bekommt einen klaren Hinweis")
  local n_out = #out
  check(pcall(P.handle, "kein json", "1.2.3.4", 5) and #out == n_out, "kaputtes Paket ohne Fehler und ohne Antwort")
  local okl = pcall(P.handle, json.encode({ t = "list", what = "seq", from = -5 }), "1.2.3.4", 5)
  check(okl, "negative Listen-Position ohne Fehler")

  -- fehlende Teile: nach 0,6 s fordert MA sie an
  out = {}
  local big = protocol.split(st, json, { t = "sync", id = "gap", doc = doc })
  P.handle(protocol.pack(st, json, big[2]), "1.2.3.4", 5)
  P.server.sock.receivefrom = function() return nil end
  clock = clock + 1
  P.step()
  check(out[1] and out[1].t == "missing" and out[1].id == "gap" and out[1].parts[1] == 1, "fehlende Teile angefordert")

  -- Ratenbegrenzung: 5 Syncs am Stück, danach einer pro Sekunde
  clock = clock + 10
  out = {}
  for i = 1, 7 do send({ t = "sync", id = "rate" .. i, doc = { v = protocol.VERSION } }) end
  eq(results(), 5, "nur 5 von 7 Syncs sofort ausgeführt")
  clock = clock + 1
  send({ t = "sync", id = "rate8", doc = { v = protocol.VERSION } })
  eq(results(), 6, "nach 1 s wieder einer")

  -- Wiederholungen: ein neuer Sync wird ausgeführt (MA meldet das Ergebnis), eine Wiederholung nur beantwortet.
  -- Der Speicher dafür ist begrenzt: ein sehr alter Sync wird wieder ausgeführt.
  local runs = 0
  local saved_err = _G.ErrPrintf
  _G.ErrPrintf = function() runs = runs + 1 end
  for i = 1, 30 do clock = clock + 1; send({ t = "sync", id = "d" .. i, doc = { v = protocol.VERSION } }) end
  eq(runs, 30, "30 neue Syncs ausgeführt")
  clock = clock + 1
  send({ t = "sync", id = "d30", doc = { v = protocol.VERSION } })
  eq(runs, 30, "Wiederholung des letzten nur beantwortet")
  send({ t = "sync", id = "d1", doc = { v = protocol.VERSION } })
  eq(runs, 31, "sehr alter Sync nicht mehr im Speicher: erneut ausgeführt")
  _G.ErrPrintf = saved_err
end

---------------------------------------------------------------- Netzwerk-Dialog und Einstellungen
do
  reset()
  local VARS = {}
  _G.GlobalVars = function() return VARS end
  _G.GetVar = function(v, k) return v[k] end
  _G.SetVar = function(v, k, x) v[k] = x end
  -- Antworten nennen den Knopf: der Test hängt nicht an den Werten der Knöpfe
  local boxes, answers = {}, {}
  _G.MessageBox = function(t)
    boxes[#boxes + 1] = t
    local a = table.remove(answers, 1)
    if a then for _, c in ipairs(t.commands) do if c.name == a.button then a.result = c.value end end end
    return a
  end

  local ifs = P.local_interfaces()
  local ips = {}
  for _, it in ipairs(ifs) do ips[#ips + 1] = it.ip end
  eq(table.concat(ips, " "), "0.0.0.0 192.168.1.11 10.0.0.5 127.0.0.1", "Interfaces: alle, Hostname, Standardroute, lokal")

  -- "Nur speichern" mit Eingaben; der eigene MA-Dialog fehlt hier, das Plugin nimmt die MessageBox
  local function save(inputs, iface)
    answers[#answers + 1] = { success = true, button = "Nur speichern", inputs = inputs, selectors = { Interface = iface } }
    P.Main(nil, nil)
  end
  save({ ["Port"] = "99999" }, 1)
  eq(P.CFG.PORT, 9300, "ungültiger Port abgelehnt")
  save({ ["Port"] = "9400", ["Nur von Reaper-IP"] = "192.168.1.20" }, 2)
  eq(P.CFG.BIND_IP, "192.168.1.11", "Interface aus Auswahl")
  eq(P.CFG.PORT, 9400, "Port übernommen")
  eq(VARS.ReaperSync_Port, "9400", "Port in Show gespeichert")
  eq(VARS.ReaperSync_AllowIP, "192.168.1.20", "Reaper-IP-Filter gespeichert")
  save({ ["Port"] = "9400", ["Eigene IP (optional)"] = "10.1.2.3" }, 2)
  eq(P.CFG.BIND_IP, "10.1.2.3", "eigene IP schlägt Auswahl")
  save({ ["Port"] = "9400", ["Eigene IP (optional)"] = "10.1.2" }, 2)
  eq(P.CFG.BIND_IP, "10.1.2.3", "ungültige eigene IP abgelehnt")
  save({ ["Port"] = "9400", ["Eigene IP (optional)"] = "10.1.2.3", ["Schlüssel"] = "kurz" }, 2)
  eq(P.CFG.KEY, "", "Schlüssel unter 8 Zeichen abgelehnt")
  save({ ["Port"] = "9400", ["Eigene IP (optional)"] = "10.1.2.3", ["Schlüssel"] = "  lang-genug-1  " }, 2)
  eq(P.CFG.KEY, "lang-genug-1", "Schlüssel übernommen, Leerzeichen entfernt")
  eq(VARS.ReaperSync_Key, "lang-genug-1", "Schlüssel in Show gespeichert")
  save({ ["Port"] = "9400", ["Eigene IP (optional)"] = "10.1.2.3", ["Schlüssel"] = "" }, 2)
  eq(P.CFG.KEY, "", "leerer Schlüssel schaltet ab")
  P.CFG.PORT, P.CFG.BIND_IP = 1, "1.1.1.1"
  P.load_settings()
  eq(P.CFG.PORT, 9400, "Port aus Show geladen")
  eq(P.CFG.BIND_IP, "10.1.2.3", "Interface aus Show geladen")
  answers[1] = { success = true, button = "Reaper-Macros" }
  local okm = pcall(P.Main, nil, nil)
  local nm = 0
  for _ in pairs(MA.macros) do nm = nm + 1 end
  check(okm and nm == 3, "Knopf Reaper-Macros im Ersatzdialog legt die drei Macros an")

  -- Start über den Dialog, Neu-Binden im laufenden Betrieb, Stop
  VARS.ReaperSync_BindIP = "0.0.0.0"; VARS.ReaperSync_AllowIP = ""
  local function start(port, button)
    return { success = true, button = button or "Übernehmen", inputs = { ["Port"] = port }, selectors = { Interface = 1 } }
  end
  answers[1] = start("9300", "Server starten")
  local nbox = #boxes
  local co = coroutine.create(function() P.Main(nil, nil) end)
  assert(coroutine.resume(co))
  eq(P.server.running, true, "Server über Dialog gestartet")
  eq(SOCK.binds[#SOCK.binds], "0.0.0.0:9300", "auf 0.0.0.0:9300 gebunden")
  eq(boxes[nbox + 1].commands[1].name, "Server starten", "Dialog bietet Start an")
  SOCK.inbox[1] = { json.encode({ t = "hello", v = protocol.VERSION }), "192.168.1.20", 5555 }
  assert(coroutine.resume(co))
  eq(P.server.last_client and P.server.last_client.ip, "192.168.1.20", "letzter Kontakt gemerkt")
  answers[1] = start("9301")
  P.Main(nil, nil)
  check(boxes[#boxes].message:find("läuft auf 0.0.0.0:9300", 1, true), "Status im Dialog")
  check(boxes[#boxes].message:find("192.168.1.20", 1, true), "letzter Reaper im Dialog")
  eq(boxes[#boxes].commands[2].name, "Server stoppen", "Dialog bietet Stoppen an")
  assert(coroutine.resume(co))
  eq(P.server.bound.port, 9301, "neu gebunden ohne Neustart")
  SOCK.busy["0.0.0.0:9302"] = true
  answers[1] = start("9302")
  P.Main(nil, nil)
  assert(coroutine.resume(co))
  eq(P.server.bound.port, 9301, "belegter Port: alter Port bleibt")
  P.CFG.ALLOW_IP = "192.168.1.20"
  local before = #SOCK.sent
  SOCK.inbox[1] = { json.encode({ t = "hello", v = protocol.VERSION }), "192.168.1.99", 5555 }
  assert(coroutine.resume(co))
  eq(#SOCK.sent, before, "Paket von fremder IP ignoriert")
  P.CFG.ALLOW_IP = ""
  answers[1] = { success = true, button = "Server stoppen" }
  P.Main(nil, nil)
  assert(coroutine.resume(co))
  eq(coroutine.status(co), "dead", "Server-Schleife beendet")
  eq(P.server.running, false, "Server gestoppt")
  local n_boxes = #boxes
  local co2 = coroutine.create(function() P.Main(nil, "START") end)
  assert(coroutine.resume(co2))
  eq(#boxes, n_boxes, "START öffnet keinen Dialog")
  eq(P.server.running, true, "START startet Server")
  P.Main(nil, "STOP"); coroutine.resume(co2)
  eq(P.server.running, false, "STOP beendet")
  _G.GlobalVars = nil
end

---------------------------------------------------------------- Reaper-Macros und Transport
do
  reset()
  -- belegte Macros 1, 2 und 4: erster freier Dreierblock ist 5-7
  for _, no in ipairs({ 1, 2, 4 }) do local m = obj("Macro", "Eigenes " .. no); m.no = no; MA.macros[no] = m end
  P.Main(nil, "MACROS")
  check(MA.macros[5] and MA.macros[6] and MA.macros[7], "Macros 5-7 im ersten freien Block")
  eq(MA.macros[5].name, "Reaper Play/Pause", "Name Play/Pause")
  eq(MA.macros[7].name, "Reaper zurück", "Name zurück")
  local line = MA.macros[5].kids[1]
  eq(line and line.class, "MacroLine", "eine Macro-Zeile")
  eq(line.props.Command, 'Plugin "ReaperSync" "REAPER PLAYPAUSE"', "Macro-Befehl Play/Pause")
  eq(MA.macros[6].kids[1].props.Command, 'Plugin "ReaperSync" "REAPER FORWARD"', "Macro-Befehl vor")
  -- erneut anlegen: aktualisiert statt doppelt
  P.Main(nil, "MACROS")
  local n = 0
  for _ in pairs(MA.macros) do n = n + 1 end
  eq(n, 6, "keine doppelten Macros")
  eq(#MA.macros[5].kids, 1, "Macro-Zeile ersetzt, nicht verdoppelt")

  -- Transport an Reaper: Server starten, Reaper meldet sich, Befehle aus den Macros
  local function transports()
    local t = {}
    for _, m in ipairs(SOCK.sent) do
      local ok, msg = pcall(json.decode, m[1])
      if ok and msg.t == "transport" then t[#t + 1] = { msg.cmd, m[2] .. ":" .. m[3] } end
    end
    return t
  end
  P.CFG.KEY, P.CFG.ALLOW_IP, P.CFG.PORT, P.CFG.BIND_IP = "", "", 9300, "0.0.0.0"
  SOCK.sent, SOCK.inbox = {}, {}
  clock = clock + 11 -- der letzte Reaper-Kontakt aus dem Dialog-Test ist damit zu alt
  local co = coroutine.create(function() P.Main(nil, "START") end)
  assert(coroutine.resume(co))
  P.Main(nil, "REAPER PLAYPAUSE")
  eq(#transports(), 0, "ohne Reaper-Kontakt kein Versand")
  SOCK.inbox[1] = { json.encode({ t = "hello", v = protocol.VERSION }), "192.168.1.20", 50123 }
  assert(coroutine.resume(co))
  P.Main(nil, "REAPER PLAYPAUSE"); P.Main(nil, "REAPER FORWARD"); P.Main(nil, "REAPER BACK"); P.Main(nil, "REAPER JUMP")
  local t = transports()
  eq(#t, 3, "drei Befehle gesendet, unbekannter nicht")
  eq(t[1] and t[1][1], "playpause", "Befehl playpause")
  eq(t[1] and t[1][2], "192.168.1.20:50123", "an letzten Reaper-Absender")
  eq(t[2][1] .. "," .. t[3][1], "forward,back", "vor/zurück")
  P.Main(nil, "STOP"); coroutine.resume(co)
  eq(coroutine.status(co), "dead", "Server gestoppt")
end

---------------------------------------------------------------- MA lässt einen neuen Track zunächst leer
do
  local seq = reset()
  seq(25, "Kick 1")
  local doc = { v = 2, tc = { no = 70, name = "T", offset = 0, duration = 20 }, bumps = { { seq = 25, ev = { { 1, "Top", 1 }, { 2, "Top", 1 } } } } }
  MA.lost_fills = 1
  local r = P.apply(doc)
  eq(#events_of(track_for(MA.tcs[70], MA.seqs[25])), 2, "leer gebliebener Track beim nächsten Versuch befüllt")
  eq(#r.warnings, 0, "dann ohne Hinweis")
  MA.lost_fills = 10
  r = P.apply(doc)
  check(r.warnings[1] and r.warnings[1]:find("0 von 2 Events", 1, true), "bleibt er leer: Hinweis mit Anzahl")
  MA.lost_fills = 0
end

---------------------------------------------------------------- Fade und Delay der Main-Cues
do
  local seq = reset()
  local main = seq(30, "Main")
  local markers = { { id = "{A}", name = "Intro", t = 0 }, { id = "{B}", name = "Chorus", t = 4, fade = 1.5, delay = 0.5 },
    { id = "{C}", name = "Drop", t = 8, fade = 2 } }
  local doc = { tc = { no = 72, name = "T", offset = 0, duration = 20 }, main = { seq = 30, trigger = "Go+", markers = markers } }
  local function sets() local n = 0 for _, c in ipairs(MA.cmds) do if c:find("^Set Sequence") then n = n + 1 end end return n end
  local function cue(no) for _, c in ipairs(main.kids) do if c.no == no * 1000 then return c end end end
  local function part(no) return cue(no).kids[1].props end
  local function action(r, id, what)
    local e = r.times.cues[id]
    local short = what == "fade" and "f" or "d"
    local m = { ["{A}"] = markers[1], ["{B}"] = markers[2], ["{C}"] = markers[3] }
    return protocol.time_action(m[id][what], e[short], e.b and e.b[short])
  end
  local r = P.apply(doc)
  local b, c = part(2), part(3)
  check(b.CueInFade == 1.5 and b.CueOutFade == "CueTiming" and b.CueInDelay == 0.5 and b.CueOutDelay == "CueTiming",
    "Chorus: Fade 1,5 s, Delay 0,5 s, Out folgt In")
  check(c.CueInFade == 2 and c.CueInDelay == 0, "Drop: nur Fade gesetzt")
  eq(part(1).CueInFade, 0, "Intro ohne Zeiten unverändert")
  eq(sets(), 3, "ein Befehl je Zeit: MA übernimmt nur das erste Paar je Befehl")
  eq(r.stats.main.timed, 2, "Zählung")
  eq(#r.warnings, 0, "ohne Hinweis")
  eq(cue(2).props.Note, "RS:{B} F1.5 D0.5", "Cue-Notiz merkt sich die geschriebenen Zeiten")
  eq(cue(3).props.Note, "RS:{C} F2", "nur das Fade verwaltet")
  eq(cue(1).props.Note, "RS:{A}", "ohne Zeiten bleibt die Notiz kurz")
  eq(r.times.cues["{B}"].b.f, 1.5, "Rückmeldung: zuletzt geschriebenes Fade")
  P.apply(doc)
  eq(sets(), 3, "gleiche Zeiten: kein neuer Befehl (Live)")

  -- Reaper ändert, MA unverändert: schreiben
  markers[2].fade = 3
  r = P.apply(doc)
  eq(sets(), 4, "geänderte Zeit in Reaper: ein Befehl")
  eq(part(2).CueInFade, 3, "neues Fade")
  check(MA.cmds[#MA.cmds]:find('Property "CueFade" 3$'), "nur das geänderte Fade gesendet: " .. MA.cmds[#MA.cmds])
  eq(cue(2).props.Note, "RS:{B} F3 D0.5", "Notiz mit dem neuen Fade")
  eq(action(r, "{B}", "fade"), "same", "danach keine Abweichung")

  -- in MA geändert (Out getrennt, dann In): bleibt stehen, Reaper sieht die Abweichung
  part(2).CueOutFade = 7
  r = P.apply(doc)
  eq(sets(), 4, "Out in MA getrennt eingestellt: kein Befehl")
  eq(part(2).CueOutFade, 7, "Wert aus MA bleibt")
  eq(r.stats.main.drifted, 1, "eine Abweichung gezählt")
  check(r.msg:find("1 Cue in MA geändert, nicht überschrieben", 1, true), "Meldung nennt die Abweichung: " .. r.msg)
  eq(action(r, "{B}", "fade"), "drift", "Reaper erkennt die Abweichung beim Fade")
  eq(action(r, "{B}", "delay"), "same", "Delay unverändert")
  part(2).CueOutFade, part(2).CueInFade = "CueTiming", 4
  markers[2].fade = 2.5 -- beide geändert: MA gewinnt, bis jemand entscheidet
  r = P.apply(doc)
  eq(sets(), 4, "beide geändert: kein Befehl")
  eq(action(r, "{B}", "fade"), "drift", "Abweichung bleibt sichtbar")
  eq(cue(2).props.Note, "RS:{B} F3 D0.5", "Notiz unverändert")

  -- "In Cue schreiben": force_times
  doc.force_times = { "{B}" }
  r = P.apply(doc)
  doc.force_times = nil
  eq(sets(), 5, "überschreiben: ein Befehl")
  eq(part(2).CueInFade, 2.5, "Wert aus Reaper in MA")
  eq(cue(2).props.Note, "RS:{B} F2.5 D0.5", "Notiz mit dem geschriebenen Wert")
  eq(action(r, "{B}", "fade"), "same", "keine Abweichung mehr")

  -- "Übernehmen": Reaper bekommt den Wert aus MA, dann nur die Notiz neu
  part(2).CueInDelay = 1
  r = P.apply(doc)
  eq(action(r, "{B}", "delay"), "drift", "Delay in MA geändert")
  markers[2].delay = 1
  r = P.apply(doc)
  eq(sets(), 5, "Reaper übernimmt den Wert aus MA: kein Befehl")
  eq(cue(2).props.Note, "RS:{B} F2.5 D1", "Notiz mit dem übernommenen Delay")
  eq(r.stats.main.drifted, 0, "keine Abweichung mehr")

  -- Notiz älterer Versionen ohne Zeiten: Reaper gewinnt wie bisher
  cue(3).props.Note, part(3).CueInFade = "RS:{C}", 9
  P.apply(doc)
  eq(part(3).CueInFade, 2, "ohne gemerkten Wert schreibt Reaper")
  eq(cue(3).props.Note, "RS:{C} F2", "danach mit Notiz")

  -- Out getrennt, aber gleich dem Wert: zählt als gleich
  part(2).CueOutDelay = 1
  P.apply(doc)
  eq(sets(), 6, "Out mit gleicher Zahl: kein Befehl")

  -- MA setzt nicht: Hinweis, die Notiz behält den alten Wert
  markers[3].fade = 4
  MA.locked_times = true
  local r2 = P.apply(doc)
  check(r2.warnings[1] and r2.warnings[1]:find("Fade/Delay ließ sich nicht setzen (MA meldet Fade 2/wie In", 1, true),
    "MA setzt nicht: Hinweis mit den Werten aus MA: " .. tostring(r2.warnings[1]))
  eq(cue(3).props.Note, "RS:{C} F2", "Notiz unverändert")
  MA.locked_times = false
  P.apply(doc)
  eq(part(3).CueInFade, 4, "nächster Sync schreibt")
end

---------------------------------------------------------------- MA lehnt das Cue-Ziel zuerst ab (Besitz)
do
  local seq = reset()
  seq(30, "Main")
  local markers = { { id = "{A}", name = "TC Start", t = 0 }, { id = "{B}", name = "Intro", t = 3.8 } }
  local doc = { tc = { no = 71, name = "T", offset = 0, duration = 20 }, main = { seq = 30, name = "Main", trigger = "Go+", markers = markers } }
  MA.busy_sets = 2
  local r = P.apply(doc)
  local evs = events_of(track_for(MA.tcs[71], MA.seqs[30]))
  check(evs[1].props.CueDestination ~= nil and evs[2].props.CueDestination ~= nil, "Cue-Ziele beim nächsten Versuch gesetzt")
  check(evs[1].props.CueDestination ~= evs[2].props.CueDestination, "jedes Event auf seinen Cue")
  eq(#r.warnings, 0, "dann ohne Hinweis")
  MA.busy_sets = 100
  r = P.apply(doc)
  local w = r.warnings[1] or ""
  check(w:find("0 von 2 Events", 1, true) and w:find("Cannot get ownership", 1, true), "bleibt es abgelehnt: Hinweis mit Grund von MA: " .. w)
  MA.busy_sets = 0
end


---------------------------------------------------------------- Executors: Main auf 2xx (zwei hoch), Bumps ab 1xx
do
  local seq = reset()
  local foreign = seq(99, "Fremd")
  local function bump(no, key) return { seq = no, key = key, ev = { { 1, key, 1 }, { 2, key, 0 } } } end
  local markers = { { id = "{A}", name = "Start", t = 0 } }
  local doc = { tc = { no = 80, name = "T", offset = 0, duration = 20 },
    main = { seq = 40, name = "Main", trigger = "Go+", markers = markers },
    bumps = { bump(25, "Temp"), bump(41, "Flash"), bump(42, "Swop") }, exec = { page = 3, wing = 1 } }
  local function at(no) return MA.exec(3, no) end
  local function assigns() local n = 0 for _, c in ipairs(MA.cmds) do if c:match("^Assign Sequence") then n = n + 1 end end return n end

  local r = P.apply(doc)
  eq(r.ok, true, "Sync ok: " .. tostring(r.msg))
  check(MA.pages[3] ~= nil, "Page 3 angelegt")
  eq(at(201) and at(201).props.Object, MA.seqs[40], "Main auf 3.201")
  eq(at(201).props.Height, 2, "Main zwei hoch")
  eq(at(101).props.Object, MA.seqs[25], "erster Bump auf 3.101")
  eq(at(101).props.Key, "Temp", "Taste Temp wie in Reaper")
  eq(at(102).props.Key, "Flash", "Taste Flash")
  eq(at(103).props.Key, "Swap", "Swop heißt in MA Swap")
  check(r.msg:find("Page 3: Main 201, 3 Bumps 101-103", 1, true), "Meldung nennt die Executors: " .. r.msg)
  eq(#r.warnings, 0, "keine Hinweise: " .. table.concat(r.warnings, " / "))

  check(at(301) ~= nil and at(301).props.Object == nil, "MA legt auf 3.301 einen leeren Executor an (wie gemessen)")
  local n = assigns()
  r = P.apply(doc)
  eq(assigns(), n, "gleicher Stand: kein Assign")
  eq(at(201).props.Height, 2, "zweiter Sync: Main bleibt zwei hoch (der leere Executor 3.301 gehört zu 3.201)")
  eq(#r.warnings, 0, "zweiter Sync ohne Hinweise: " .. table.concat(r.warnings, " / "))

  doc.bumps[1] = bump(25, "Flash")
  P.apply(doc)
  eq(at(101).props.Key, "Flash", "geänderter Trigger ändert die Taste")

  -- fremd belegt: Bump übersprungen, Fremdes bleibt; die übrigen rücken nicht nach
  MA.put_exec(3, 102, foreign)
  table.remove(doc.bumps, 2)
  doc.bumps[3] = bump(43, "Top")
  r = P.apply(doc)
  eq(at(102).props.Object, foreign, "fremder Executor bleibt")
  eq(at(103).props.Object, MA.seqs[43], "nächster Bump auf seinem Platz")
  check(r.warnings[1] and r.warnings[1]:find('Executor 3.102 ist belegt ("Fremd") - Bump', 1, true), "Hinweis auf belegten Executor: " .. tostring(r.warnings[1]))
  check(r.msg:find("1 belegt", 1, true), "Meldung zählt belegte: " .. r.msg)

  -- weniger Bumps: eigener Executor wird gelöst, die Sequenz bleibt; eigene Sequenz außerhalb des Bereichs bleibt
  MA.put_exec(3, 401, MA.seqs[25])
  doc.bumps = { bump(25, "Flash") }
  r = P.apply(doc)
  eq(at(103), nil, "nicht mehr gebrauchter eigener Executor gelöst")
  check(MA.seqs[43] ~= nil, "Sequenz bleibt")
  eq(at(102).props.Object, foreign, "fremder Executor bleibt beim Aufräumen")
  eq(at(401).props.Object, MA.seqs[25], "eigene Sequenz auf 4xx (von Hand) bleibt")
  check(r.msg:find("1 gelöst", 1, true), "Meldung zählt gelöste: " .. r.msg)

  -- 3xx fremd: Main nur einfach hoch
  MA.put_exec(3, 201, MA.seqs[40], { Height = 1 })
  MA.put_exec(3, 301, foreign)
  r = P.apply(doc)
  eq(at(201).props.Height, 1, "3.301 belegt: Main bleibt einfach hoch")
  check(table.concat(r.warnings, " "):find("Executor 3.301 ist belegt - Main nur einfach hoch", 1, true), "Hinweis zu 3.301")

  -- fremder Executor, der zwei breit ist, belegt auch das Feld rechts daneben
  MA.put_exec(3, 104, foreign, { Width = 2 })
  doc.bumps = { bump(25, "Flash"), bump(41, "Temp"), bump(42, "Temp"), bump(43, "Temp"), bump(44, "Temp") }
  r = P.apply(doc)
  eq(at(105), nil, "3.105 liegt unter dem breiten fremden Executor: nichts zugewiesen")
  check(table.concat(r.warnings, " "):find("Executor 3.105 ist belegt", 1, true), "Hinweis zu 3.105")

  -- Wing 2: Main 216, Bumps ab 116; ohne exec ändert sich nichts an Executors
  doc.exec = { page = 4, wing = 2 }
  doc.bumps = { bump(25, "Flash") }
  P.apply(doc)
  eq(MA.exec(4, 216).props.Object, MA.seqs[40], "Wing 2: Main auf 4.216")
  eq(MA.exec(4, 116).props.Object, MA.seqs[25], "Wing 2: Bump auf 4.116")
  doc.exec = nil
  n = assigns()
  P.apply(doc)
  eq(assigns(), n, "ohne Page: keine Executors")
end
