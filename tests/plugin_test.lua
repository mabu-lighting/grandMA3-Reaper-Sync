-- tests/plugin_test.lua: grandMA3-Plugin gegen die nachgebaute MA-API
local protocol = require("ma3ts.protocol")
local json = require("ma3ts.json")
local core = require("ma3ts.core")
local T = require("lib")
local check, eq, mentions = T.check, T.eq, T.mentions
local mock = require("ma_mock")
local MA, obj, SOCK = mock.MA, mock.obj, mock.SOCK
local events_of, cues_of, track_for = mock.events_of, mock.cues_of, mock.track_for
local writes, on, inside = mock.writes, mock.on, mock.inside

local clock
_G.Time = function() return clock end
local P, seq, server -- je Abschnitt neu

-- Jeder Abschnitt: leere Show, frische Sockets, Uhr auf 1000, frisch geladenes Plugin ohne Show-Variablen und
-- ohne Dialog. Danach: kein Befehl, den MA nicht kennt (Tippfehler oder fremde Befehle fallen sonst nicht auf).
local function section(name, fn)
  seq = mock.reset()
  clock, server = 1000, nil
  _G.GlobalVars, _G.GetVar, _G.SetVar, _G.MessageBox = nil, nil, nil, nil
  P = mock.load_plugin()
  fn()
  eq(table.concat(MA.unknown, " | "), "", name .. ": nur Befehle, die MA kennt")
end

-- Sync-Dokument wie aus Reaper: aktuelle Protokollversion; ohne Angabe Projekt "Test" und Übernahme an
-- (der Besitz-Schutz hat eigene Abschnitte)
local function sync_doc(d)
  d.v = protocol.VERSION
  d.project = d.project or { id = "{TEST}", name = "Test" }
  if d.takeover == nil then d.takeover = true end
  return d
end

local function has_warning(r, ...)
  for _, w in ipairs(r.warnings or {}) do if mentions(w, ...) then return true end end
  return false
end

local function cue_at(s, no)
  for _, c in ipairs(s.kids) do if c.no == math.floor(tonumber(no) * 1000 + 0.5) then return c end end
end

-- " G<GUID>" in der Cue-Notiz: die GUID des Cue-Teils ohne Leerzeichen
local function G(c) return " G" .. (c.kids[1].guid:gsub(" ", "")) end

-- Eigener Cue des Users, an der richtigen Stelle der Sequenz (wie in MA mit Cue-Teil 0 und eigener GUID)
local function user_cue(s, no, name)
  local c = obj("Cue", name or "eigener Cue", s); c.no = math.floor(no * 1000 + 0.5)
  local part = obj("Part", "Part 0", c); part.guid = mock.new_guid(); c.kids[1] = part
  local at = #s.kids + 1
  for i, x in ipairs(s.kids) do if x.no and x.no > c.no then at = i; break end end
  table.insert(s.kids, at, c)
  return c
end

---------------------------------------------------------------- Server wie in MA (Plugin-Argument START im Coroutine)
local function start_server()
  server = coroutine.create(function() P.Main(nil, "START") end)
  assert(coroutine.resume(server))
end
-- MA setzt das Plugin nach jeder Pause fort; hier ohne Wartezeit, bis die Schleife leer läuft
local function run_server()
  for _ = 1, 20 do if coroutine.status(server) == "suspended" then assert(coroutine.resume(server)) end end
end
-- Pakete an das Plugin; gibt die Antworten (JSON) zurück
local function deliver(packets, ip, port)
  if not server then start_server() end
  local n = #SOCK.sent
  for _, d in ipairs(packets) do SOCK.inbox[#SOCK.inbox + 1] = { d, ip or "10.0.0.9", port or 5000 } end
  run_server()
  local out = {}
  for i = n + 1, #SOCK.sent do
    local ok, m = pcall(json.decode, SOCK.sent[i][1])
    if ok then out[#out + 1] = m end
  end
  return out
end
local function last(out, t) for i = #out, 1, -1 do if out[i].t == t then return out[i] end end end

-- Besitzer {id=, project=}, wie Reaper ihn aus der list-Antwort des Plugins liest (what = "tc" | "seq")
local function owner(what, no)
  local from = 0
  while from do
    local page = last(deliver({ json.encode({ t = "list", what = what, from = from }) }), "list")
    for _, it in ipairs(page.items) do
      local n, _, o = protocol.read_list_item(it)
      if n == no then return o or {} end
    end
    from = page.next
  end
  return {}
end

---------------------------------------------------------------- Neuer Timecode, neue Main-Sequenz
section("Neuer Timecode", function()
  seq(25, "Kick 1")
  local markers = { { id = "{A}", name = "TC Start", t = 0 }, { id = "{B}", name = "small swall", t = 3.085 }, { id = "{C}", name = "Beat", t = 9 } }
  local doc = sync_doc({ tc = { no = 60, name = "Test", offset = 10800, duration = 100 },
    main = { seq = 40, name = "Main", trigger = "Go+", markers = markers },
    bumps = { { seq = 25, ev = { { 1, "Top", 1, "r" } } }, { seq = 41, ev = { { 2, "Temp", 1, "r" }, { 3, "Temp", 0, "r" } } }, { seq = 40, ev = { { 5, "Top", 1, "r" } } } } })
  local r = P.apply(doc)
  eq(r.ok, true, "Sync ok: " .. tostring(r.msg))
  eq(cues_of(MA.seqs[40]), "1:TC Start 2:small swall 3:Beat", "ein Main-Cue je Marker")
  eq(r.times.seq, 40, "Cue-Zeiten der Main-Sequenz zurückgemeldet")
  local cues = r.times.cues
  eq(cues["{A}"].n .. " " .. cues["{B}"].n .. " " .. cues["{C}"].n, "1 2 3", "Cue-Nummer je Marker zurückgemeldet")
  check(cues["{B}"].f.i == 0 and cues["{B}"].f.o == "CueTiming" and cues["{B}"].b == nil,
    "Fade aus MA; ohne Zeiten aus Reaper nichts gemerkt")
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
  check(named["Main"] and #events_of(named["Main"]) == 3, "Main-Track mit 3 Events (Bump auf der Main-Sequenz nicht dabei)")
  eq(events_of(named["Main"])[2].props.CueDestination, cue_at(MA.seqs[40], 2), "Cue-Destination auf Cue 2")
  check(named["Kick 1"] and #events_of(named["Kick 1"]) == 1, "Bump Kick")
  local o = owner("seq", 40)
  check(o.id == "{TEST}" and o.project == "Test", "Main gehört dem Projekt (list-Antwort)")
  check(named["Sequence 41"] ~= nil, "fehlende Sequenz 41 angelegt")
  local empty_default = 0
  for _, t in ipairs(g.kids) do if t.class == "Track" and not t.props.Target then empty_default = empty_default + 1 end end
  eq(empty_default, 0, "leerer Standard-Track wiederverwendet")
  check(has_warning(r, "40"), "Bump auf der Main-Sequenz: Hinweis nennt Sequenz 40")

  -- zweiter Sync: B umbenannt, C verschoben, neuer Marker E zwischen A und B, A gelöscht
  doc.main.markers = { { id = "{E}", name = "NEU", t = 1 }, { id = "{B}", name = "small swall RENAMED", t = 3.085 }, { id = "{C}", name = "Beat", t = 20 } }
  doc.bumps = { doc.bumps[1] }
  local r2 = P.apply(doc)
  eq(r2.ok, true, "zweiter Sync ok: " .. tostring(r2.msg))
  eq(cues_of(MA.seqs[40]), "0.1:NEU 1:TC Start 2:small swall RENAMED 3:Beat", "Cues stabil, neuer Cue 0.1 vor B, Umbenennung")
  check(r2.times.cues["{E}"].n == "0.1" and r2.times.cues["{B}"].n == "2", "Marker behalten ihre Cues")
  eq(#events_of(named["Main"]), 3, "Main-Track ersetzt")
  eq(events_of(named["Main"])[3].time, "20.000", "verschobener Marker")
  eq(#events_of(named["Sequence 41"]), 0, "nicht mehr gesendeter Bump geleert")
  eq(#g.kids, 4, "keine doppelten Tracks (Marker + 3)")
end)

---------------------------------------------------------------- Follow-Cues
section("Follow-Cues", function()
  local main = seq(40, "Main")
  local markers = { { id = "{A}", name = "Intro", t = 0 }, { id = "{B}", name = "Hit", t = 5, follow = true }, { id = "{C}", name = "Outro", t = 9 } }
  local doc = sync_doc({ tc = { no = 60, name = "T", offset = 0, duration = 20 }, main = { seq = 40, trigger = "Go+", markers = markers }, bumps = {} })
  local r = P.apply(doc)
  eq(r.ok, true, "Sync mit Follow ok: " .. tostring(r.msg))
  eq(cues_of(main), "1:Intro 2:Hit 2.1:++Hit 3:Outro", "Follow-Cue 2.1 \"++Hit\"")
  eq(cue_at(main, 2.1).props.TrigType, "Follow", "Trigger Follow gesetzt")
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
  check(cues_of(main):find("2.1:", 1, true), "Follow-Cue ohne ++ bleibt stehen")
  eq(r3.unfollowed and r3.unfollowed["{B}"], "2.1", "Follow-Cue ohne ++ an Reaper gemeldet")
  eq(r3.unfollowed["{A}"], nil, "Marker ohne Follow-Cue nicht gemeldet")
  -- Antwort auf die Nachfrage: löschen (nur Marker ohne ++ mit Follow-Cue)
  doc.drop_follow = { "{B}", "{A}" }
  local r4 = P.apply(doc)
  eq(cues_of(main), "1:Intro 2:Big Hit 3:Outro", "Follow-Cue gelöscht, sonst nichts")
  eq(r4.unfollowed, nil, "danach nichts mehr gemeldet")
  check(mentions(r4.msg, "2.1"), "Meldung nennt den gelöschten Cue 2.1: " .. tostring(r4.msg))
  -- wieder ++: neuer Follow-Cue auf der frei gewordenen Nummer; Lösch-Liste gilt dann nicht
  markers[2].follow = true
  local r5 = P.apply(doc)
  check(cues_of(main):find("2.1:++Big Hit", 1, true) and r5.times.cues["{B}"].fn == "2.1", "wieder ++: Follow-Cue 2.1 neu, trotz Lösch-Liste")
  -- MA löscht den Cue nicht: Hinweis, weiter gemeldet
  markers[2].follow = nil
  MA.locked_cues = true
  local r6 = P.apply(doc)
  check(has_warning(r6, "2.1"), "nicht gelöscht: Hinweis nennt Cue 2.1")
  eq(r6.unfollowed and r6.unfollowed["{B}"], "2.1", "nicht gelöschter Follow-Cue weiter gemeldet")
end)

---------------------------------------------------------------- In MA kopierte Cues tragen die Verknüpfung mit
-- Wie MA (onPC 2.5.1.1): Copy Cue kopiert Name und Notiz, die Kopie bekommt eine neue GUID
local function copy_cue(main, no, at)
  local src = cue_at(main, no)
  local c = user_cue(main, at, src.name)
  c.props.Note = src.props.Note
  return c
end

section("Kopierte Cues: GUID", function()
  local main = seq(40, "Main")
  local markers = { { id = "{A}", name = "Intro", t = 0 }, { id = "{B}", name = "Chorus", t = 4, follow = true },
    { id = "{C}", name = "Outro", t = 8 } }
  local doc = sync_doc({ tc = { no = 60, name = "T", offset = 0, duration = 20 }, main = { seq = 40, trigger = "Go+", markers = markers }, bumps = {} })
  P.apply(doc)
  eq(cues_of(main), "1:Intro 2:Chorus 2.1:++Chorus 3:Outro", "Ausgang: Cues 1, 2, 2.1, 3")
  eq(cue_at(main, 2.1).props.Note, "RS:{B}+F" .. G(cue_at(main, 2.1)), "Follow-Cue: Notiz mit GUID")
  -- Kopien genau dort, wo die Reihenfolge allein sie wählen würde
  local c05, c25, c26 = copy_cue(main, 1, 0.5), copy_cue(main, 3, 2.5), copy_cue(main, 2.1, 26)
  local c30 = copy_cue(main, 2, 30)
  c30.props.Note = c30.props.Note .. "\nLicht aus"
  local q = P.times_reply({ id = "q1", seq = 40 })
  check(q.cues["{A}"].n == "1" and q.cues["{B}"].fn == "2.1" and q.cues["{C}"].n == "3",
    "Abfrage times vor dem Sync: die GUID entscheidet")
  local r = P.apply(doc)
  eq(r.ok, true, "Sync ok: " .. tostring(r.msg))
  local cues = r.times.cues
  eq(cues["{A}"].n .. " " .. cues["{B}"].n .. " " .. cues["{B}"].fn .. " " .. cues["{C}"].n, "1 2 2.1 3",
    "Originale bleiben, auch wenn eine Kopie besser in die Reihenfolge passt")
  local evs = events_of(track_for(MA.tcs[60], main))
  check(evs[1].props.CueDestination == cue_at(main, 1) and evs[2].props.CueDestination == cue_at(main, 2)
    and evs[3].props.CueDestination == cue_at(main, 3), "Events zeigen auf die Originale")
  check(c05.props.Note == "" and c25.props.Note == "" and c26.props.Note == "", "Kopien ohne Verknüpfung")
  eq(c30.props.Note, "Licht aus", "Kopie 30: Text des Users bleibt")
  check(has_warning(r, "Cue 0.5", "Cue 1", "Intro") and has_warning(r, "Cue 2.5", "Cue 3", "Outro")
    and has_warning(r, "Cue 26", "Cue 2.1") and has_warning(r, "Cue 30", "Cue 2", "Chorus"), "Hinweis je Kopie")
  eq(cues_of(main), "0.5:Intro 1:Intro 2:Chorus 2.1:++Chorus 2.5:Outro 3:Outro 26:++Chorus 30:Chorus",
    "keine Cues gelöscht oder umbenannt")
  eq(#P.apply(doc).warnings, 0, "nächster Sync ohne Hinweis")
  -- Original gelöscht: die Kopie trägt dann als einzige die Verknüpfung und übernimmt
  local c40 = copy_cue(main, 3, 40)
  for i, c in ipairs(main.kids) do if c == cue_at(main, 3) then table.remove(main.kids, i) end end
  r = P.apply(doc)
  eq(r.times.cues["{C}"].n, "40", "einzige Kopie übernimmt den Marker")
  eq(c40.props.Note, "RS:{C}" .. G(c40), "ihre eigene GUID steht in der Notiz")
  eq(#r.warnings, 0, "ohne Hinweis")
end)

section("Kopie auf einen vorhandenen Cue: GUID aus Reaper", function()
  local main = seq(40, "Main")
  local markers = { { id = "{A}", name = "Intro", t = 0 }, { id = "{B}", name = "Chorus", t = 4, follow = true },
    { id = "{C}", name = "Outro", t = 8 } }
  local doc = sync_doc({ tc = { no = 60, name = "T", offset = 0, duration = 20 }, main = { seq = 40, trigger = "Go+", markers = markers }, bumps = {} })
  local r = P.apply(doc)
  local cues = r.times.cues
  check(cues["{A}"].g == G(cue_at(main, 1)):sub(3) and cues["{B}"].fg == G(cue_at(main, 2.1)):sub(3),
    "Ergebnis meldet die GUIDs von Cue und Follow-Cue")
  -- Reaper merkt sich die GUIDs und sendet sie mit
  for _, m in ipairs(markers) do m.g, m.fg = cues[m.id].g, cues[m.id].fg end
  -- wie MA: Copy Cue 1 At Cue 2 überschreibt Name und Notiz von Cue 2 (die GUID bleibt), ebenso 2 auf 2.1
  local c1, c2, c21, c3 = cue_at(main, 1), cue_at(main, 2), cue_at(main, 2.1), cue_at(main, 3)
  c2.name, c2.props.Note = c1.name, c1.props.Note .. "\nvon Cue 1"
  c21.name, c21.props.Note = c2.name, c1.props.Note
  c3.props.Note = "nur mein Text" -- Verknüpfung von Hand gelöscht
  local q = P.times_reply({ id = "q1", seq = 40 })
  check(q.cues["{A}"].n == "1" and q.cues["{B}"] == nil, "Abfrage times ohne Marker: Cue 2 zählt nicht für Chorus")
  r = P.apply(doc)
  eq(r.ok, true, "Sync ok: " .. tostring(r.msg))
  cues = r.times.cues
  eq(cues["{A}"].n .. " " .. cues["{B}"].n .. " " .. cues["{B}"].fn .. " " .. cues["{C}"].n, "1 2 2.1 3",
    "jeder Marker findet seinen Cue über die GUID")
  eq(cues_of(main), "1:Intro 2:Chorus 2.1:++Chorus 3:Outro", "kein neuer Cue, Namen wieder vom Marker")
  eq(c2.props.Note, "RS:{B}" .. G(c2) .. "\nvon Cue 1", "Cue 2: Verknüpfung neu, Text dahinter bleibt")
  eq(c21.props.Note, "RS:{B}+F" .. G(c21), "Follow-Cue 2.1: Verknüpfung neu")
  eq(c3.props.Note, "RS:{C}" .. G(c3) .. "\nnur mein Text", "Cue 3: Verknüpfung vor den Text des Users")
  eq(c1.props.Note, "RS:{A}" .. G(c1), "Cue 1 unverändert")
  local evs = events_of(track_for(MA.tcs[60], main))
  check(evs[2].props.CueDestination == c2 and evs[3].props.CueDestination == c3, "Events zeigen auf 2 und 3")
  eq(#r.warnings, 0, "ohne Hinweis")
  eq(#P.apply(doc).warnings, 0, "nächster Sync ohne Hinweis")
  -- Ohne GUID aus Reaper (Reaper kennt sie noch nicht): Cue 2 gilt als Kopie von Cue 1, Chorus bekommt einen neuen Cue
  for _, m in ipairs(markers) do m.g, m.fg = nil, nil end
  c2.props.Note = c1.props.Note
  r = P.apply(doc)
  check(has_warning(r, "Cue 2", "Intro", "Cue 1"), "ohne GUID: Cue 2 als Kopie von Cue 1 gelöst")
  eq(r.times.cues["{B}"].n, "1.1", "ohne GUID: neuer Cue für Chorus")
end)

section("Kopierte Cues: Notiz ohne GUID", function()
  local main = seq(40, "Main")
  local markers = { { id = "{A}", name = "Intro", t = 0 }, { id = "{B}", name = "Chorus", t = 4, follow = true },
    { id = "{C}", name = "Outro", t = 8 } }
  local doc = sync_doc({ tc = { no = 60, name = "T", offset = 0, duration = 20 }, main = { seq = 40, trigger = "Go+", markers = markers }, bumps = {} })
  P.apply(doc)
  -- Notizen wie von Plugin 4.10.1 (ohne GUID), danach kopiert
  for _, c in ipairs(main.kids) do if c.props.Note then c.props.Note = c.props.Note:gsub(" G%x+", "") end end
  local c25 = copy_cue(main, 2, 25)
  c25.props.Note = c25.props.Note .. "\nLicht aus"
  local c15, c26 = copy_cue(main, 3, 1.5), copy_cue(main, 2.1, 26)
  local q = P.times_reply({ id = "q1", seq = 40 })
  check(q.cues["{B}"].n == "2" and q.cues["{B}"].fn == "2.1" and q.cues["{C}"].n == "1.5",
    "vor dem Sync ohne GUID: kleinste Nummer je Verknüpfung (Abfrage times)")
  local r = P.apply(doc)
  eq(r.ok, true, "Sync ok: " .. tostring(r.msg))
  local cues = r.times.cues
  eq(cues["{A}"].n .. " " .. cues["{B}"].n .. " " .. cues["{B}"].fn .. " " .. cues["{C}"].n, "1 2 2.1 3",
    "ohne GUID: der Cue, der zur Reihenfolge passt")
  eq(c25.props.Note, "Licht aus", "Kopie 25: Verknüpfung entfernt, Text des Users bleibt")
  check(c15.props.Note == "" and c26.props.Note == "", "Kopien 1.5 und 26 ohne Verknüpfung")
  check(has_warning(r, "Cue 25", "Cue 2", "Chorus") and has_warning(r, "Cue 1.5", "Cue 3", "Outro")
    and has_warning(r, "Cue 26", "Cue 2.1"), "Hinweis je Kopie: Nummer, Original und Marker")
  eq(cue_at(main, 2).props.Note, "RS:{B}" .. G(cue_at(main, 2)), "Original bekommt seine GUID")
  eq(#P.apply(doc).warnings, 0, "nächster Sync ohne Hinweis")
end)

section("Follow-Cues: freie Nummer", function()
  local function setup(seq_no, tc_no)
    local s = seq(seq_no, "Main")
    local d = sync_doc({ tc = { no = tc_no, name = "T", offset = 0, duration = 20 },
      main = { seq = seq_no, trigger = "Go+", markers = { { id = "{B}", name = "Hit", t = 1 }, { id = "{C}", name = "Weiter", t = 2 } } }, bumps = {} })
    P.apply(d) -- Cues 1 und 2
    return s, d
  end
  local main, d = setup(40, 61)
  user_cue(main, 1.1)
  d.main.markers[1].follow = true
  eq(P.apply(d).times.cues["{B}"].fn, "1.01", "1.1 von Hand belegt → Follow-Cue 1.01")
  local main2, d2 = setup(41, 62)
  user_cue(main2, 1.1); user_cue(main2, 1.01)
  d2.main.markers[1].follow = true
  eq(P.apply(d2).times.cues["{B}"].fn, "1.001", "1.1 und 1.01 belegt → 1.001")
end)

---------------------------------------------------------------- Vorhandener Timecode des Users
section("Vorhandener Timecode", function()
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
  local doc = sync_doc({ tc = { no = 2, name = "AMG Reveal", offset = 10800, duration = 262 },
    bumps = { { seq = 25, ev = { { 67.937, "Temp", 1, "r" }, { 68.2, "Temp", 0, "r" } } }, { seq = 26, ev = { { 68.604, "Top", 1, "r" } } } } })
  local r
  eq(writes(function() r = P.apply(doc) end, inside(mt)), 0, "Master-Track (MArkers) unberührt")
  eq(r.ok, true, "Sync in vorhandenen Timecode ok: " .. tostring(r.msg))
  eq(#events_of(mt), 56, "Master-Track behält seine Events")
  eq(#events_of(kt), 2, "Kick: Aufnahme ersetzt")
  eq(events_of(kt)[2].props.Status, "Off", "Kick: Release")
  eq(#events_of(st), 1, "vorbereiteter Snare-Track befüllt")
  eq(#tc.kids, 1, "keine neue TrackGroup")
  eq(kt.name, "<Kick 1>", "Trackname bleibt")
  tc.props.OffsetTCSlot = "2h59m00:00"
  P.apply(doc)
  eq(events_of(kt)[1].time, "2m07.937", "abweichender Offset ausgeglichen")
end)

---------------------------------------------------------------- Neue Bump-Sequenz bekommt den Notennamen
section("Bump-Namen", function()
  local b = core.build_bumps({ { pitch = 3, start = 1, stop = 2 }, { pitch = 4, start = 1, stop = 2, label = "aus Note" } },
    { [3] = { seq = 44, trigger = "Top", label = 'Boom1-3' }, [4] = { seq = 26, trigger = "Top" } })
  seq(26, "Snare 1") -- existiert schon
  local r = P.apply(sync_doc(core.make_doc({ tc_no = 60 }, nil, b)))
  eq(r.ok, true, "Sync ok: " .. tostring(r.msg))
  eq(MA.seqs[44] and MA.seqs[44].name, "Boom1-3", "neue Sequenz 44 heißt Boom1-3")
  eq(MA.seqs[26].name, "Snare 1", "bestehende Sequenz nicht umbenannt")
  check(mentions(r.msg, "44", "Boom1-3"), "Meldung nennt die benannte Sequenz: " .. tostring(r.msg))

  -- Sequenz existiert schon unbenannt ("Sequence 12", z. B. von einem früheren Sync): bekommt jetzt den Namen
  seq(12, "Sequence 12"); seq(13, "Mein Clap")
  local b2 = core.build_bumps({ { pitch = 0, start = 1, stop = 2 }, { pitch = 1, start = 1, stop = 2 } },
    { [0] = { seq = 12, trigger = "Go+", label = "Hearbeat 1" }, [1] = { seq = 13, trigger = "Top", label = "Clap" } })
  local r2 = P.apply(sync_doc(core.make_doc({ tc_no = 61 }, nil, b2)))
  eq(MA.seqs[12].name, "Hearbeat 1", "unbenannte Sequence 12 bekommt den Notennamen")
  eq(MA.seqs[13].name, "Mein Clap", "selbst benannte Sequenz bleibt")
  eq(#r2.warnings, 0, "keine Hinweise")
end)

---------------------------------------------------------------- TC-Slot und Offset TC Slot
section("TC-Slot", function()
  seq(25, "Kick 1")
  Cmd("Store Timecode 2 /NoConfirm")
  local tc = MA.tcs[2]; tc.props.OffsetTCSlot = "3h00m00:00"; tc.props.TCSlot = "-1"
  local g = obj("TrackGroup", "G", tc); tc.kids = { g }
  local ev = { { 10, "Top", 1, "r" } }
  local function doc(t) return sync_doc({ tc = t, bumps = { { seq = 25, ev = ev } } }) end
  -- Slot 1 + Offset = Startzeit (4h): Offset wird gesetzt, Events nicht verschoben
  local r = P.apply(doc({ no = 2, name = "x", offset = 14400, duration = 100, slot = "1", slot_offset = 14400 }))
  eq(tc.props.TCSlot, "1", "Slot 1 = MA-Wert 1")
  eq(tc.props.OffsetTCSlot, "4h00m00.000", "Offset 4h gesetzt")
  eq(#r.warnings, 0, "keine Hinweise: " .. table.concat(r.warnings, " / "))
  check(mentions(r.msg, "4h00m00.000"), "Meldung nennt den Offset: " .. tostring(r.msg))
  local function first_event() local t = track_for(tc, MA.seqs[25]); return t and events_of(t)[1] end
  eq(first_event() and first_event().time, "10.000", "Event nicht verschoben")
  -- eigener Offset 3h59m00 bei TC-Start 4h: Events um 60 s nach hinten
  P.apply(doc({ no = 2, name = "x", offset = 14400, duration = 100, slot = "internal", slot_offset = 14340 }))
  eq(tc.props.TCSlot, "-1", "Internal = -1")
  eq(first_event() and first_event().time, "1m10.000", "eigener Offset: Event verschoben")
  -- ohne Slot im Dokument: nichts gesetzt
  tc.props.TCSlot = "5"
  P.apply(doc({ no = 2, name = "x", offset = 14340, duration = 100 }))
  eq(tc.props.TCSlot, "5", "Slot unverändert")
  -- Selected darf nie als Internal landen
  P.apply(doc({ no = 2, name = "AMG Reveal", offset = 0, duration = 10, slot = "selected" }))
  eq(tc.props.TCSlot, "0", "Selected setzt Wert 0")
  P.apply(doc({ no = 2, name = "AMG Reveal", offset = 0, duration = 10, slot = "16" }))
  eq(tc.props.TCSlot, "16", "Slot 16 setzt Wert 16")
end)

---------------------------------------------------------------- Projekt-Besitz (Fall aus der Zeiss-Show)
local OPENING_ID, LASER = "{OPENING}", { id = "{LASER}", name = "Laser" }
local function owned_doc(project, tc_no, main_no, markers, bumps)
  return sync_doc({ project = project, takeover = false, tc = { no = tc_no, name = project.name, offset = 0, duration = 100 },
    main = main_no and { seq = main_no, name = "Main - " .. project.name, trigger = "Go+", markers = markers } or nil,
    bumps = bumps or {} })
end
local m1 = { { id = "{A}", name = "Start", t = 0 }, { id = "{B}", name = "Hit", t = 5 } }

section("Projekt-Besitz", function()
  local OPENING = { id = OPENING_ID, name = "Opening" }
  local bump = { { seq = 12, name = "Clap - Opening", note = "Clap", ev = { { 1, "Top", 1, "r" } } } }

  -- Opening richtet sich ein: alles neu, gehört Opening, Namen nach Schema
  local r = P.apply(owned_doc(OPENING, 1, 11, m1, bump))
  eq(r.ok, true, "Opening ok: " .. tostring(r.msg))
  eq(MA.tcs[1].name, "Opening", "Timecode heißt wie das Projekt")
  eq(MA.seqs[11].name, "Main - Opening", "Main heißt Main - Opening")
  eq(MA.seqs[12].name, "Clap - Opening", "Bump heißt Clap - Opening")
  eq(owner("tc", 1).id, "{OPENING}", "Timecode gehört Opening")
  eq(owner("seq", 11).id, "{OPENING}", "Main gehört Opening")
  eq(owner("seq", 12).id, "{OPENING}", "Bump gehört Opening")
  local function main_track(tcno, sq) return track_for(MA.tcs[tcno], MA.seqs[sq]) end
  eq(#events_of(main_track(1, 11)), 2, "Main-Track Opening hat 2 Events")
  local n_cues = #MA.seqs[11].kids

  -- Genau der Fehler aus der Show: Laser ohne Marker mit den Zielen von Opening
  local c
  eq(writes(function() c = P.apply(owned_doc(LASER, 1, 11, {}, {})) end), 0, "Konflikt: kein einziger Schreibvorgang")
  eq(c.ok, false, "Laser auf Opening-Timecode abgelehnt")
  eq(c.conflict, true, "als Konflikt gemeldet")
  eq(c.conflicts[1].owner, "Opening", "Konflikt nennt den Besitzer")
  eq(#events_of(main_track(1, 11)), 2, "Main-Events von Opening bleiben")
  eq(#MA.seqs[11].kids, n_cues, "keine fremden Cues")

  -- Laser in eigenen Timecode, aber fremde Main-Sequenz: ebenfalls abgelehnt, nichts angelegt
  local c2 = P.apply(owned_doc(LASER, 2, 11, m1, {}))
  eq(c2.conflict, true, "fremde Main-Sequenz abgelehnt")
  eq(MA.tcs[2], nil, "Timecode 2 wurde nicht angelegt")
  -- fremde Bump-Sequenz: ebenfalls
  local c3 = P.apply(owned_doc(LASER, 2, nil, nil, { { seq = 12, name = "X - Laser", note = "X", ev = { { 1, "Top", 1, "r" } } } }))
  eq(c3.conflict, true, "fremde Bump-Sequenz abgelehnt")
  eq(c3.conflicts[1].owner, "Opening", "Konflikt nennt den Besitzer der Bump-Sequenz")

  -- Laser mit eigenen Zielen läuft und berührt Opening nicht
  local r2 = P.apply(owned_doc(LASER, 2, 21, m1, {}))
  eq(r2.ok, true, "Laser mit eigenen Zielen ok: " .. tostring(r2.msg))
  eq(MA.seqs[21].name, "Main - Laser", "Main - Laser")
  eq(#events_of(main_track(1, 11)), 2, "Opening weiter unberührt")

  -- Aufräumen nur eigene Tracks: fremder Track im selben Timecode bleibt nach Übernahme stehen
  local d4 = owned_doc(LASER, 1, nil, nil, { { seq = 22, name = "Y - Laser", note = "Y", ev = { { 2, "Top", 1, "r" } } } })
  d4.takeover = true
  eq(P.apply(d4).ok, true, "Übernahme ok")
  eq(owner("tc", 1).id, "{LASER}", "Timecode 1 übernommen")
  eq(#events_of(main_track(1, 11)), 2, "Tracks des alten Besitzers werden nicht geleert")

  -- Projekt umbenannt: alles Verwaltete zieht mit
  local d5 = owned_doc(OPENING, 3, 31, m1, { { seq = 32, name = "Clap - Show", note = "Clap", ev = { { 1, "Top", 1, "r" } } } })
  OPENING.name = "Show"; d5.main.name = "Main - Show"; d5.tc.name = "Show"
  P.apply(d5)
  eq(MA.seqs[31].name, "Main - Show", "neu")
  OPENING.name = "Finale"; d5.main.name = "Main - Finale"; d5.tc.name = "Finale"
  d5.bumps[1].name = "Clap - Finale"
  P.apply(d5)
  eq(MA.seqs[31].name, "Main - Finale", "Main zieht beim Umbenennen mit")
  eq(MA.seqs[32].name, "Clap - Finale", "Bump zieht mit")
  eq(MA.tcs[3].name, "Finale", "Timecode zieht mit")
  eq(owner("seq", 31).project, "Finale", "Besitz nennt den neuen Projektnamen")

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

  -- eigener Notiztext des Users bleibt; die einzige Prüfung des Formats der Besitz-Notiz
  MA.seqs[32].props.Note = "Mein Text\n" .. MA.seqs[32].props.Note
  P.apply(d5)
  eq(MA.seqs[32].props.Note, "Mein Text\n[ReaperSync:{OPENING}|Finale|Clap - Finale]",
    "Notiz: eigener Text bleibt, Besitz einmal als [ReaperSync:<ID>|<Projekt>|<Name>]")
  eq(owner("seq", 32).id, "{OPENING}", "Besitz neben eigenem Text lesbar")
end)

-- Speichert MA Zeilenenden und Leerraum in Notizen anders, ist das kein Fehler: geprüft wird die Bedeutung
section("Notizen: MA speichert Leerraum anders", function()
  MA.note_store = function(t) return t:gsub("\n", "\r\n") .. "\n" end
  seq(32, "Sequence 32").props.Note = "Mein  Text\n"
  local d = sync_doc({ project = { id = "{N}", name = "Probe" }, tc = { no = 9, name = "Probe", offset = 0, duration = 10 },
    main = { seq = 31, name = "Main - Probe", trigger = "Go+", markers = { { id = "{A}", name = "Hit", t = 1, fade = 1.5 } } },
    bumps = { { seq = 32, name = "Clap - Probe", ev = { { 1, "Top", 1, "r" } } } } })
  local r = P.apply(d)
  eq(r.ok, true, "Sync ok: " .. tostring(r.msg))
  eq(#r.warnings, 0, "keine Hinweise: " .. table.concat(r.warnings, " / "))
  check(MA.seqs[32].props.Note:find("Mein  Text", 1, true) ~= nil, "eigener Text des Users bleibt")
  eq(owner("seq", 32).id, "{N}", "Besitz neben eigenem Text und Zeilenenden lesbar")
  eq(#P.apply(d).warnings, 0, "zweiter Sync ebenso ohne Hinweise")
  -- MA verliert den eigenen Text: das ist ein Fehler
  MA.note_store = function(t) return (t:gsub("^.-(%[ReaperSync)", "%1")) end
  check(has_warning(P.apply(d), "32"), "eigener Text verloren: Hinweis nennt Sequenz 32")
end)

section("Besitz: vorhandene Show-Objekte", function()
  local OPENING = { id = OPENING_ID, name = "Opening" }
  Cmd("Store Timecode 5 /NoConfirm")
  local sub = MA.tcs[5]:Append("TrackGroup"):Append("Track"):Append("TimeRange"):Append("CmdSubTrack")
  sub:Append("CmdEvent").time = "1"
  local u = P.apply(owned_doc(OPENING, 5, nil, nil, {}))
  eq(u.conflict, true, "fremder Timecode mit Inhalt ohne Besitzer: erst fragen")
  eq(u.conflicts[1].owner, nil, "noch keinem Projekt zugeordnet")
  local ms = seq(40, "Eigene Main")
  user_cue(ms, 1, "Programmiert")
  eq(P.apply(owned_doc(OPENING, 6, 40, m1, {})).conflict, true, "programmierte Sequenz ohne Besitzer: erst fragen")

  -- Show vor 3.0: Main-Sequenz mit den Cues der eigenen Marker, aber ohne Besitz-Notiz; von Hand benannt
  P.apply(owned_doc(OPENING, 7, 41, m1, {}))
  Cmd('Label Sequence 41 "Alte Main"')
  MA.seqs[41].props.Note = nil
  local mig = P.apply(owned_doc(OPENING, 7, 41, m1, {}))
  eq(mig.ok, true, "Main mit Cues der eigenen Marker: kein Konflikt")
  eq(MA.seqs[41].name, "Alte Main", "selbst benannte Main bleibt")
  eq(owner("seq", 41).id, "{OPENING}", "danach dem Projekt zugeordnet")

  -- Bump ohne Besitzer und von Hand benannt: wird zugeordnet, Name bleibt
  seq(50, "Kick 1"); seq(51, "Sequence 51"); seq(52, "Clap")
  P.apply(owned_doc(OPENING, 8, nil, nil, {
    { seq = 50, name = "Kick - Finale", note = "Kick", ev = { { 1, "Top", 1, "r" } } },
    { seq = 51, name = "Snare - Finale", note = "Snare", ev = { { 1, "Top", 1, "r" } } },
    { seq = 52, name = "Clap - Finale", note = "Clap", ev = { { 1, "Top", 1, "r" } } } }))
  eq(MA.seqs[50].name, "Kick 1", "Handname bleibt")
  eq(MA.seqs[51].name, "Snare - Finale", "Standardname wird ersetzt")
  eq(MA.seqs[52].name, "Clap - Finale", "früherer reiner Notenname wird ersetzt")
  eq(owner("seq", 50).id, "{OPENING}", "trotzdem zugeordnet")
end)

---------------------------------------------------------------- Durchsicht: Namen, Tags, Eingaben, Schutz
section("Namen wie MA", function()
  -- verbotene Zeichen weg, sonst würde nach jedem Sync erneut benannt
  local mk = { { id = "{A}", name = "Intro 1.5", t = 1 }, { id = "{B}", name = "Hit 2.0", t = 2, follow = true } }
  local d = sync_doc({ project = { id = "{N}", name = "Probe" }, tc = { no = 70, name = "Probe", offset = 0, duration = 10 },
    main = { seq = 71, name = "Main 1.5 - Probe", trigger = "Go+", markers = mk },
    bumps = { { seq = 72, name = "Clap 2.0 - Probe", note = "Clap 2.0", ev = { { 1, "Top", 1, "r" } } } } })
  local r = P.apply(d)
  eq(r.ok, true, "Sync mit Punkten im Namen ok")
  eq(#r.warnings, 0, "keine Warnung wegen bereinigter Namen")
  eq(MA.seqs[71].name, "Main 15 - Probe", "Main-Name wie MA")
  local main = MA.seqs[71]
  local named = on(main, MA.seqs[72], MA.tcs[70], cue_at(main, r.times.cues["{A}"].n), cue_at(main, r.times.cues["{B}"].n))
  local r2
  eq(writes(function() r2 = P.apply(d) end, named), 0, "zweiter Sync schreibt nichts an Sequenzen, Timecode und Main-Cues")
  eq(#r2.warnings, 0, "auch beim zweiten Sync keine Warnung")
end)

section("Altes Namensschema und Tags", function()
  local mk = { { id = "{A}", name = "Intro", t = 1 }, { id = "{B}", name = "Hit", t = 2, follow = true } }
  -- altes Schema "Opening - Main" wird beim nächsten Sync zu "Main - Opening"
  local o = sync_doc({ project = { id = "{O}", name = "Opening" }, tc = { no = 1, name = "Opening", offset = 0, duration = 10 },
    main = { seq = 11, name = "Opening - Main", trigger = "Go+", markers = mk },
    bumps = { { seq = 12, name = "Opening - Clap", note = "Clap", ev = { { 1, "Top", 1, "r" } } } } })
  P.apply(o)
  o.main.name, o.bumps[1].name = "Main - Opening", "Clap - Opening"
  P.apply(o)
  eq(MA.seqs[11].name, "Main - Opening", "alter Main-Name zieht aufs neue Schema um")
  eq(MA.seqs[12].name, "Clap - Opening", "alter Bump-Name zieht aufs neue Schema um")

  -- Tags
  MA.tags[#MA.tags + 1] = { name = "Fremd" }
  Cmd('Assign Tag "Fremd" At Sequence 12')
  o.tag = "Opening"
  P.apply(o)
  local function has(no, tag) return ((MA.seqs[no].props.Tags or "") .. ","):find(tag .. ":0,", 1, true) ~= nil end
  check(has(11, "Opening") and has(12, "Opening"), "Tag an Main und Bump")
  check(has(12, "Fremd"), "fremder Tag bleibt")
  eq(writes(function() P.apply(o) end, on(MA.seqs[11], MA.seqs[12])), 0, "zweiter Sync: nichts an den Sequenzen")
  eq(#MA.tags, 2, "Tag einmal angelegt")
  o.tag = "Show"
  P.apply(o)
  check(has(11, "Show") and not has(11, "Opening"), "neuer Tag ersetzt den alten")
  check(has(12, "Fremd"), "fremder Tag bleibt beim Wechsel")
  o.tag = nil
  P.apply(o)
  check(not has(11, "Show") and not has(12, "Show"), "ohne Tag wird der Projekt-Tag entfernt")
  -- Übernahme durch ein anderes Projekt: dessen Tag ersetzt den alten
  o.tag = "Opening"; P.apply(o)
  P.apply(sync_doc({ project = { id = "{L}", name = "Laser" }, tag = "Laser",
    tc = { no = 2, name = "Laser", offset = 0, duration = 10 }, bumps = { { seq = 12, name = "Clap - Laser", note = "Clap", ev = { { 1, "Top", 1, "r" } } } } }))
  check(has(12, "Laser") and not has(12, "Opening"), "Übernahme tauscht den Projekt-Tag")
end)

section("Eingaben und Schutz", function()
  -- Eingaben aus dem Netz prüfen, bevor irgendetwas geändert wird (welche Dokumente: protocol_test)
  local rb
  local bad = sync_doc({ tc = { no = 1, name = "x", offset = 0, duration = 10 },
    bumps = { { seq = 12, ev = { { 1, "Top", 1, "r" } } }, { seq = 13, ev = { { 1, "Top; Delete", 1, "r" } } } } })
  eq(writes(function() rb = P.apply(bad) end), 0, "abgelehntes Dokument: kein Schreibvorgang, auch nicht für den gültigen Teil")
  eq(rb.ok, false, "abgelehntes Dokument gemeldet")

  local O = { id = "{O}", name = "Opening" }
  -- Tracks älterer Versionen ohne Projekt-ID werden nicht mehr geleert
  seq(80, "Alt")
  Cmd("Store Timecode 5 /NoConfirm")
  local g = MA.tcs[5]:Append("TrackGroup")
  local old = g:Append("Track"); old.props.Note = "ReaperSync"; old.props.Target = MA.seqs[80]
  old:Append("TimeRange"):Append("CmdSubTrack"):Append("CmdEvent").time = "1"
  P.apply(sync_doc({ project = O, tc = { no = 5, name = "x", offset = 0, duration = 10 },
    bumps = { { seq = 81, name = "Kick - Opening", note = "Kick", ev = { { 2, "Top", 1, "r" } } } } }))
  eq(#events_of(old), 1, "alter Track eines unbekannten Projekts bleibt gefüllt")

  -- eigener Track hat Vorrang vor einem von Hand angelegten Track mit demselben Ziel
  local own = track_for(MA.tcs[5], MA.seqs[81])
  local hand = obj("TrackGroup", "Hand", MA.tcs[5]); table.insert(MA.tcs[5].kids, 1, hand)
  local ht = hand:Append("Track"); ht.props.Target = MA.seqs[81]
  ht:Append("TimeRange"):Append("CmdSubTrack"):Append("CmdEvent").time = "7"
  P.apply(sync_doc({ project = O, tc = { no = 5, name = "x", offset = 0, duration = 10 },
    bumps = { { seq = 81, name = "Kick - Opening", note = "Kick", ev = { { 2, "Top", 1, "r" }, { 3, "Top", 1, "r" } } } } }))
  eq(#events_of(ht), 1, "Hand-Track bleibt unverändert")
  eq(#events_of(own), 2, "eigener Track bekommt die Events")

  -- Ziel per Handle, wenn MA den Namenspfad nicht auflöst
  local rs = P.apply(sync_doc({ project = O, tc = { no = 6, name = "x", offset = 0, duration = 10 },
    bumps = { { seq = 82, name = "AC/DC - Opening", note = "AC/DC", ev = { { 1, "Top", 1, "r" } } } } }))
  eq(rs.ok, true, "Sync mit / im Namen ok")
  check(track_for(MA.tcs[6], MA.seqs[82]) ~= nil, "Track-Ziel per Handle gesetzt")

  -- Sequenzen nie per Store anlegen (würde den Programmer speichern); hier legt Create nichts an
  local keep = MA.pool
  MA.pool = setmetatable({}, { __index = function(_, k)
    if k == "Create" then return function() end end
    if k == "Children" then return function() return {} end end
    return MA.seqs[k]
  end })
  local rf
  local stores = writes(function()
    rf = P.apply(sync_doc({ project = O, tc = { no = 5, name = "x", offset = 0, duration = 10 },
      bumps = { { seq = 99, name = "X - Opening", note = "X", ev = { { 1, "Top", 1, "r" } } } } }))
  end, function(e) return e.op == "Cmd" and e.text:find("^Store Sequence") ~= nil end)
  MA.pool = keep
  eq(stores, 0, "kein Store Sequence")
  check(has_warning(rf, "99"), "Hinweis nennt die Sequenz, die sich nicht anlegen lässt")
end)

---------------------------------------------------------------- vergebene Namen: nur einmal melden
section("Vergebene Namen", function()
  seq(90, "Clap - Opening") -- Name schon vergeben
  local d = sync_doc({ project = { id = "{O}", name = "Opening" }, tc = { no = 1, name = "Opening", offset = 0, duration = 10 },
    bumps = { { seq = 91, name = "Clap - Opening", note = "Clap", ev = { { 1, "Top", 1, "r" } } } } })
  P.apply(d)
  MA.seqs[91].name = "Clap - Opening#2" -- wie MA bei doppeltem Namen
  local r
  eq(writes(function() r = P.apply(d) end, on(MA.seqs[91])), 0, "eindeutig gemachter Name wird nicht bei jedem Sync neu gesetzt")
  eq(#r.warnings, 0, "und nicht jedes Mal gemeldet")
  d.force_names = true
  check(writes(function() P.apply(d) end, on(MA.seqs[91])) > 0, "Alle Namen neu setzen versucht es erneut")

  -- "Name 2" macht MA nie daraus (gemessen: nur "#2"): von Hand vergeben, bleibt auch beim Umbenennen des Projekts
  d.force_names = nil
  MA.seqs[91].name = "Clap - Opening 2"
  d.project.name = "Show"
  d.bumps[1].name = "Clap - Show"
  P.apply(d)
  eq(MA.seqs[91].name, "Clap - Opening 2", "von Hand vergebener Name mit Zahl bleibt")
end)

---------------------------------------------------------------- Meldung an Reaper: Listen geändert
section("Listen geändert", function()
  -- MA meldet, wann sich Namen oder Besitzer geändert haben
  local d = sync_doc({ project = { id = "{LC}", name = "Opening" }, tc = { no = 1, name = "Opening", offset = 0, duration = 10 },
    bumps = { { seq = 12, name = "Clap - Opening", note = "Clap", ev = { { 1, "Top", 1, "r" } } } } })
  eq(P.apply(d).lists_changed, true, "erster Sync: Listen geändert")
  eq(P.apply(d).lists_changed, nil, "gleicher Sync: Listen unverändert")
  d.project.name = "Show"
  eq(P.apply(d).lists_changed, true, "Projekt umbenannt: Listen geändert")
end)

---------------------------------------------------------------- Server: Nachrichten, Teile, Wiederholungen, Grenzen
section("Server", function()
  local st = protocol.session("", "test")
  local function packets(msg)
    local t = {}
    for _, m in ipairs(protocol.split(st, json, msg)) do t[#t + 1] = protocol.pack(st, json, m) end
    return t
  end
  local function send(msg) return deliver(packets(msg)) end
  local function results(out) local n = 0 for _, m in ipairs(out) do if m.t == "result" then n = n + 1 end end return n end

  local hello = last(send({ t = "hello", v = protocol.VERSION }), "hello")
  eq(hello and hello.v, protocol.VERSION, "hello beantwortet, mit Protokollversion")

  -- großer Sync in Teilen, Teile rückwärts; der Sync schreibt Events, eine erneute Anwendung fiele auf
  local doc = sync_doc({ project = { id = "{P}", name = "x" }, tc = { no = 9, name = "x", offset = 0, duration = 10 },
    bumps = { { seq = 30, ev = { { 1, "Top", 1, "r" } } } }, pad = string.rep("x", 20000) })
  local parts = packets({ t = "sync", id = "abc", doc = doc })
  check(#parts > 1, "großer Sync geteilt")
  local backwards = {}
  for i = #parts, 1, -1 do backwards[#backwards + 1] = parts[i] end
  local res = last(deliver(backwards), "result")
  eq(res and res.ok, true, "Sync aus Teilen ok")
  local again
  eq(writes(function() again = last(deliver(parts), "result") end), 0, "Wiederholung desselben Syncs wird nicht erneut angewendet")
  eq(again and again.id, "abc", "zwischengespeichertes Ergebnis erneut gesendet")

  clock = clock + 10
  eq(last(send({ t = "sync", id = "v4", doc = { v = 4 } }), "result").ok, false, "falsche Protokollversion abgelehnt")
  eq(last(deliver({ json.encode({ t = "sync", id = "alt" }) }), "result").ok, false, "Sync ohne Dokument abgelehnt")
  eq(#deliver({ "kein json" }), 0, "kaputtes Paket ohne Antwort")
  local neg = last(send({ t = "list", what = "seq", from = -5 }), "list")
  eq(neg and neg.from, 0, "negative Listen-Position: Liste ab 0")

  -- fehlende Teile: nach 0,6 s fordert MA sie an
  local big = packets({ t = "sync", id = "gap", doc = doc })
  deliver({ big[2] })
  clock = clock + 1
  local miss = last(deliver({}), "missing")
  check(miss and miss.id == "gap" and miss.parts[1] == 1, "fehlende Teile angefordert")

  -- Ratenbegrenzung: 5 Syncs am Stück, danach einer pro Sekunde
  clock = clock + 10
  local batch = {}
  for i = 1, 7 do
    for _, p in ipairs(packets({ t = "sync", id = "rate" .. i, doc = { v = protocol.VERSION } })) do batch[#batch + 1] = p end
  end
  eq(results(deliver(batch)), 5, "nur 5 von 7 Syncs sofort ausgeführt")
  clock = clock + 1
  eq(results(send({ t = "sync", id = "rate8", doc = { v = protocol.VERSION } })), 1, "nach 1 s wieder einer")

  -- Wiederholungen: ein neuer Sync wird ausgeführt (schreibt), eine Wiederholung nur beantwortet.
  -- Der Speicher dafür ist begrenzt: ein sehr alter Sync wird wieder ausgeführt.
  local executed, answered = 0, 0
  for i = 1, 30 do
    clock = clock + 1
    local out
    if writes(function() out = send({ t = "sync", id = "d" .. i, doc = doc }) end) > 0 then executed = executed + 1 end
    answered = answered + results(out)
  end
  check(executed == 30 and answered == 30, "30 neue Syncs ausgeführt und beantwortet")
  clock = clock + 1
  local out
  eq(writes(function() out = send({ t = "sync", id = "d30", doc = doc }) end), 0, "Wiederholung des letzten nicht ausgeführt")
  eq(results(out), 1, "Wiederholung beantwortet")
  check(writes(function() send({ t = "sync", id = "d1", doc = doc }) end) > 0, "sehr alter Sync nicht mehr im Speicher: erneut ausgeführt")
end)

---------------------------------------------------------------- Netzwerk-Dialog und Einstellungen
section("Netzwerk-Dialog", function()
  local VARS = {}
  _G.GlobalVars = function() return VARS end
  _G.GetVar = function(v, k) return v[k] end
  _G.SetVar = function(v, k, x) v[k] = x end
  -- Antworten nennen den Knopf: der Test hängt nicht an den Werten der Knöpfe. Der eigene MA-Dialog fehlt hier,
  -- das Plugin nimmt die MessageBox.
  local boxes, answers = {}, {}
  _G.MessageBox = function(t)
    boxes[#boxes + 1] = t
    local a = table.remove(answers, 1)
    if a then for _, c in ipairs(t.commands) do if c.name == a.button then a.result = c.value end end end
    return a
  end

  local ips = {}
  for _, it in ipairs(P.local_interfaces()) do ips[#ips + 1] = it.ip end
  eq(table.concat(ips, " "), "0.0.0.0 192.168.1.11 10.0.0.5 127.0.0.1", "Interfaces: alle, Hostname, Standardroute, lokal")

  local function save(inputs, iface)
    answers[#answers + 1] = { success = true, button = "Nur speichern", inputs = inputs, selectors = { Interface = iface } }
    P.Main(nil, nil)
  end
  save({ ["Port"] = "99999" }, 1)
  eq(VARS.ReaperSync_Port, nil, "ungültiger Port: nichts gespeichert")
  save({ ["Port"] = "9400", ["Nur von Reaper-IP"] = "192.168.1.20" }, 2)
  eq(VARS.ReaperSync_BindIP, "192.168.1.11", "Interface aus Auswahl")
  eq(VARS.ReaperSync_Port, "9400", "Port in Show gespeichert")
  eq(VARS.ReaperSync_AllowIP, "192.168.1.20", "Reaper-IP-Filter gespeichert")
  save({ ["Port"] = "9400", ["Eigene IP (optional)"] = "10.1.2.3" }, 2)
  eq(VARS.ReaperSync_BindIP, "10.1.2.3", "eigene IP schlägt Auswahl")
  save({ ["Port"] = "9400", ["Eigene IP (optional)"] = "10.1.2" }, 2)
  eq(VARS.ReaperSync_BindIP, "10.1.2.3", "ungültige eigene IP abgelehnt")
  save({ ["Port"] = "9400", ["Eigene IP (optional)"] = "10.1.2.3", ["Schlüssel"] = "kurz" }, 2)
  eq(VARS.ReaperSync_Key, "", "Schlüssel unter 8 Zeichen abgelehnt")
  save({ ["Port"] = "9400", ["Eigene IP (optional)"] = "10.1.2.3", ["Schlüssel"] = "  lang-genug-1  " }, 2)
  eq(VARS.ReaperSync_Key, "lang-genug-1", "Schlüssel gespeichert, Leerzeichen entfernt")
  save({ ["Port"] = "9400", ["Eigene IP (optional)"] = "10.1.2.3", ["Schlüssel"] = "" }, 2)
  eq(VARS.ReaperSync_Key, "", "leerer Schlüssel schaltet ab")
  -- ein frisch geladenes Plugin bindet mit den Werten aus der Show
  P = mock.load_plugin()
  local co0 = coroutine.create(function() P.Main(nil, "START") end)
  assert(coroutine.resume(co0))
  eq(SOCK.binds[#SOCK.binds], "10.1.2.3:9400", "Interface und Port aus der Show geladen")
  P.Main(nil, "STOP"); assert(coroutine.resume(co0))
  answers[1] = { success = true, button = "Reaper-Macros" }
  P.Main(nil, nil)
  local nm = 0
  for _ in pairs(MA.macros) do nm = nm + 1 end
  eq(nm, 3, "Knopf Reaper-Macros im Ersatzdialog legt die drei Macros an")

  -- Start über den Dialog, Neu-Binden im laufenden Betrieb, Stop
  VARS.ReaperSync_BindIP, VARS.ReaperSync_AllowIP = "0.0.0.0", ""
  local function start(port, button, more)
    local inputs = { ["Port"] = port }
    for k, v in pairs(more or {}) do inputs[k] = v end
    return { success = true, button = button or "Übernehmen", inputs = inputs, selectors = { Interface = 1 } }
  end
  local hello = json.encode({ t = "hello", v = protocol.VERSION })
  answers[1] = start("9300", "Server starten")
  local nbox = #boxes
  local co = coroutine.create(function() P.Main(nil, nil) end)
  assert(coroutine.resume(co))
  eq(coroutine.status(co), "suspended", "Server über Dialog gestartet")
  eq(SOCK.binds[#SOCK.binds], "0.0.0.0:9300", "auf 0.0.0.0:9300 gebunden")
  eq(boxes[nbox + 1].commands[1].name, "Server starten", "Dialog bietet Start an")
  SOCK.inbox[1] = { hello, "192.168.1.20", 5555 }
  assert(coroutine.resume(co))
  answers[1] = start("9301")
  P.Main(nil, nil)
  check(mentions(boxes[#boxes].message, "0.0.0.0:9300"), "Status im Dialog nennt die Adresse")
  check(mentions(boxes[#boxes].message, "192.168.1.20"), "letzter Reaper im Dialog")
  eq(boxes[#boxes].commands[2].name, "Server stoppen", "Dialog bietet Stoppen an")
  assert(coroutine.resume(co))
  eq(SOCK.binds[#SOCK.binds], "0.0.0.0:9301", "neu gebunden")
  eq(coroutine.status(co), "suspended", "ohne Neustart")
  SOCK.busy["0.0.0.0:9302"] = true
  answers[1] = start("9302")
  P.Main(nil, nil)
  local nb = #SOCK.binds
  assert(coroutine.resume(co))
  check(#SOCK.binds == nb + 1 and SOCK.binds[#SOCK.binds] == "0.0.0.0:9301", "belegter Port: wieder auf dem alten Port")
  eq(VARS.ReaperSync_Port, "9301", "belegter Port: Show behält den alten Port")
  answers[1] = start("9301", nil, { ["Nur von Reaper-IP"] = "192.168.1.20" })
  P.Main(nil, nil)
  local before = #SOCK.sent
  SOCK.inbox[1] = { hello, "192.168.1.99", 5555 }
  assert(coroutine.resume(co))
  eq(#SOCK.sent, before, "Paket von fremder IP ignoriert")
  SOCK.inbox[1] = { hello, "192.168.1.20", 5555 }
  assert(coroutine.resume(co))
  eq(#SOCK.sent, before + 1, "Paket von der eingetragenen IP beantwortet")
  answers[1] = { success = true, button = "Server stoppen" }
  P.Main(nil, nil)
  assert(coroutine.resume(co))
  eq(coroutine.status(co), "dead", "Server gestoppt")
  local n_boxes = #boxes
  local co2 = coroutine.create(function() P.Main(nil, "START") end)
  assert(coroutine.resume(co2))
  eq(#boxes, n_boxes, "START öffnet keinen Dialog")
  eq(coroutine.status(co2), "suspended", "START startet Server")
  P.Main(nil, "STOP"); assert(coroutine.resume(co2))
  eq(coroutine.status(co2), "dead", "STOP beendet")
end)

---------------------------------------------------------------- Reaper-Macros und Transport
section("Reaper-Macros und Transport", function()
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
  start_server()
  P.Main(nil, "REAPER PLAYPAUSE")
  eq(#transports(), 0, "ohne Reaper-Kontakt kein Versand")
  SOCK.inbox[1] = { json.encode({ t = "hello", v = protocol.VERSION }), "192.168.1.20", 50123 }
  run_server()
  P.Main(nil, "REAPER PLAYPAUSE"); P.Main(nil, "REAPER FORWARD"); P.Main(nil, "REAPER BACK"); P.Main(nil, "REAPER JUMP")
  local t = transports()
  eq(#t, 3, "drei Befehle gesendet, unbekannter nicht")
  eq(t[1] and t[1][1], "playpause", "Befehl playpause")
  eq(t[1] and t[1][2], "192.168.1.20:50123", "an letzten Reaper-Absender")
  eq(t[2][1] .. "," .. t[3][1], "forward,back", "vor/zurück")
  P.Main(nil, "STOP"); run_server()
  eq(coroutine.status(server), "dead", "Server gestoppt")
end)

---------------------------------------------------------------- MA lässt einen neuen Track zunächst leer
section("Leerer neuer Track", function()
  seq(25, "Kick 1")
  local doc = sync_doc({ tc = { no = 70, name = "T", offset = 0, duration = 20 }, bumps = { { seq = 25, ev = { { 1, "Top", 1, "r" }, { 2, "Top", 1, "r" } } } } })
  MA.lost_fills = 1
  local r = P.apply(doc)
  eq(#events_of(track_for(MA.tcs[70], MA.seqs[25])), 2, "leer gebliebener Track beim nächsten Versuch befüllt")
  eq(#r.warnings, 0, "dann ohne Hinweis")
  MA.lost_fills = 10
  r = P.apply(doc)
  eq(r.ok, false, "bleibt er leer: Sync nicht ok")
  check(has_warning(r, "Kick 1", "0", "2"), "Hinweis nennt Track und Anzahl (0 von 2)")
end)

---------------------------------------------------------------- Fade und Delay der Main-Cues
section("Fade und Delay", function()
  local main = seq(30, "Main")
  local markers = { { id = "{A}", name = "Intro", t = 0 }, { id = "{B}", name = "Chorus", t = 4, fade = 1.5, delay = 0.5 },
    { id = "{C}", name = "Drop", t = 8, fade = 2 } }
  local doc = sync_doc({ tc = { no = 72, name = "T", offset = 0, duration = 20 }, main = { seq = 30, trigger = "Go+", markers = markers } })
  local function part(no) return cue_at(main, no).kids[1].props end
  local function action(r, id, what)
    local e = r.times.cues[id]
    local short = what == "fade" and "f" or "d"
    local m = { ["{A}"] = markers[1], ["{B}"] = markers[2], ["{C}"] = markers[3] }
    return protocol.time_action(m[id][what], e[short], e.b and e.b[short])
  end
  local r
  -- ein Sync; Schreibvorgänge an den Cues mit diesen Nummern
  local function written(...)
    local filters = {}
    for i, no in ipairs({ ... }) do filters[i] = inside(cue_at(main, no)) end
    return writes(function() r = P.apply(doc) end, function(e)
      for _, f in ipairs(filters) do if f(e) then return true end end
      return false
    end)
  end
  r = P.apply(doc)
  local b, c = part(2), part(3)
  check(b.CueInFade == 1.5 and b.CueOutFade == "CueTiming" and b.CueInDelay == 0.5 and b.CueOutDelay == "CueTiming",
    "Chorus: Fade 1,5 s und Delay 0,5 s (MA nimmt je Befehl nur ein Paar), Out folgt In")
  check(c.CueInFade == 2 and c.CueInDelay == 0, "Drop: nur Fade gesetzt")
  eq(part(1).CueInFade, 0, "Intro ohne Zeiten unverändert")
  eq(#r.warnings, 0, "ohne Hinweis")
  eq(cue_at(main, 2).props.Note, "RS:{B}" .. G(cue_at(main, 2)) .. " F1.5 D0.5",
    "Cue-Notiz im festen Format: Marker-ID, GUID des Cues und zuletzt geschriebene Zeiten")
  eq(r.times.cues["{B}"].b.f, 1.5, "Rückmeldung: zuletzt geschriebenes Fade")
  eq(written(1, 2, 3), 0, "gleiche Zeiten: kein Schreibvorgang an den Cues (Live)")

  -- Reaper ändert, MA unverändert: schreiben
  markers[2].fade = 3
  check(written(2) > 0, "geänderte Zeit in Reaper: Cue geschrieben")
  eq(part(2).CueInFade, 3, "neues Fade")
  eq(part(2).CueInDelay, 0.5, "Delay bleibt")
  eq(action(r, "{B}", "fade"), "same", "danach keine Abweichung")

  -- in MA geändert (Out getrennt, dann In): bleibt stehen, Reaper sieht die Abweichung
  part(2).CueOutFade = 7
  eq(written(2), 0, "Out in MA getrennt eingestellt: Cue bleibt unberührt")
  eq(part(2).CueOutFade, 7, "Wert aus MA bleibt")
  eq(action(r, "{B}", "fade"), "drift", "Reaper erkennt die Abweichung beim Fade")
  eq(action(r, "{B}", "delay"), "same", "Delay unverändert")
  part(2).CueOutFade, part(2).CueInFade = "CueTiming", 4
  markers[2].fade = 2.5 -- beide geändert: MA gewinnt, bis jemand entscheidet
  eq(written(2), 0, "beide geändert: Cue bleibt unberührt")
  eq(action(r, "{B}", "fade"), "drift", "Abweichung bleibt sichtbar")

  -- "In Cue schreiben": force_times
  doc.force_times = { "{B}" }
  check(written(2) > 0, "überschreiben: Cue geschrieben")
  doc.force_times = nil
  eq(part(2).CueInFade, 2.5, "Wert aus Reaper in MA")
  eq(action(r, "{B}", "fade"), "same", "keine Abweichung mehr")

  -- "Übernehmen": Reaper bekommt den Wert aus MA; danach gilt er als zuletzt geschrieben
  part(2).CueInDelay = 1
  r = P.apply(doc)
  eq(action(r, "{B}", "delay"), "drift", "Delay in MA geändert")
  markers[2].delay = 1
  r = P.apply(doc)
  eq(part(2).CueInDelay, 1, "übernommener Wert bleibt in MA")
  eq(action(r, "{B}", "delay"), "same", "keine Abweichung mehr")
  markers[2].delay = 3
  P.apply(doc)
  eq(part(2).CueInDelay, 3, "nach dem Übernehmen schreibt eine Änderung in Reaper wieder")

  -- die eine Notiz älterer Versionen (ohne Zeiten): Reaper gewinnt wie bisher
  cue_at(main, 3).props.Note, part(3).CueInFade = "RS:{C}", 9
  r = P.apply(doc)
  eq(part(3).CueInFade, 2, "ohne gemerkten Wert schreibt Reaper")
  eq(r.times.cues["{C}"].b.f, 2, "danach gemerkt")

  -- Out getrennt, aber gleich dem Wert: zählt als gleich
  part(2).CueOutDelay = 3
  eq(written(2), 0, "Out mit gleicher Zahl: Cue bleibt unberührt")

  -- MA setzt nicht: Hinweis, der gemerkte Wert bleibt
  markers[3].fade = 4
  MA.locked_times = true
  local r2 = P.apply(doc)
  check(has_warning(r2, "3", "2"), "MA setzt nicht: Hinweis nennt Cue 3 und den Wert aus MA (2): " .. tostring(r2.warnings[1]))
  eq(r2.times.cues["{C}"].b.f, 2, "gemerkter Wert unverändert")
  MA.locked_times = false
  P.apply(doc)
  eq(part(3).CueInFade, 4, "nächster Sync schreibt")
end)

---------------------------------------------------------------- Cue-Notiz: nur die erste Zeile gehört dem Plugin
section("Cue-Notiz: Text des Users", function()
  local main = seq(30, "Main")
  local markers = { { id = "{A}", name = "Intro", t = 0 }, { id = "{B}", name = "Chorus", t = 4, fade = 1.5, delay = 0.5 } }
  local doc = sync_doc({ tc = { no = 72, name = "T", offset = 0, duration = 20 }, main = { seq = 30, trigger = "Go+", markers = markers } })
  local function notes_written(c, fn)
    return writes(fn, function(e) return e.obj == c and e.op == "Set" and e.text == "Note" end)
  end
  P.apply(doc)
  local a, b = cue_at(main, 1), cue_at(main, 2)
  local user = "\nLicht: Szene D3 prüfen"

  -- Notiz von vor 4.10.2 (ohne GUID): die GUID kommt dazu, der Text des Users bleibt
  a.props.Note = "RS:{A}" .. user
  local r
  eq(notes_written(a, function() r = P.apply(doc) end), 1, "alte Notiz: erste Zeile einmal neu")
  eq(a.props.Note, "RS:{A}" .. G(a) .. user, "GUID ergänzt, Text des Users unverändert")
  -- Main-Cue ohne Zeiten: Notiz bleibt, wie sie ist; "D3" im Text des Users ist kein Delay
  eq(notes_written(a, function() r = P.apply(doc) end), 0, "erste Zeile stimmt: Notiz nicht geschrieben")
  eq(a.props.Note, "RS:{A}" .. G(a) .. user, "Text des Users bleibt unverändert")
  eq(r.times.cues["{A}"].b, nil, "kein gemerkter Wert aus dem Text des Users")

  -- Main-Cue mit Zeiten: gleiche Zeiten (auch anders geschrieben), kein Schreiben
  b.props.Note = "RS:{B}" .. G(b) .. " F1.50 D0.5" .. user
  eq(notes_written(b, function() r = P.apply(doc) end), 0, "gleiche Zeiten: Notiz nicht geschrieben")
  eq(b.props.Note, "RS:{B}" .. G(b) .. " F1.50 D0.5" .. user, "Text des Users bleibt")
  eq(r.times.cues["{B}"].b.d, 0.5, "Delay aus der ersten Zeile, nicht aus dem Text")
  eq(protocol.time_action(0.5, r.times.cues["{B}"].d, r.times.cues["{B}"].b.d), "same", "keine Abweichung")

  -- neue Zeiten: erste Zeile neu, Text des Users bleibt
  markers[2].fade, markers[2].delay = 2, 1
  r = P.apply(doc)
  eq(b.props.Note, "RS:{B}" .. G(b) .. " F2 D1" .. user, "F/D in der ersten Zeile neu, zweite Zeile unverändert")
  eq(r.times.cues["{B}"].b.f, 2, "neues Fade gemerkt")

  -- erste Zeile ohne Delay: "D3" im Text gilt nicht als gemerkter Wert, eine neue Zeit aus Reaper ist keine Abweichung
  b.props.Note = "RS:{B}" .. G(b) .. " F2" .. user
  markers[2].delay = 1.5
  r = P.apply(doc)
  eq(b.kids[1].props.CueInDelay, 1.5, "Delay geschrieben statt als Abweichung stehen gelassen")
  eq(b.props.Note, "RS:{B}" .. G(b) .. " F2 D1.5" .. user, "erste Zeile mit Delay, zweite Zeile unverändert")
end)

---------------------------------------------------------------- MA lehnt das Cue-Ziel zuerst ab (Besitz)
section("Cue-Ziel abgelehnt", function()
  seq(30, "Main")
  local markers = { { id = "{A}", name = "TC Start", t = 0 }, { id = "{B}", name = "Intro", t = 3.8 } }
  local doc = sync_doc({ tc = { no = 71, name = "T", offset = 0, duration = 20 }, main = { seq = 30, name = "Main", trigger = "Go+", markers = markers } })
  MA.busy_sets = 2
  local r = P.apply(doc)
  local evs = events_of(track_for(MA.tcs[71], MA.seqs[30]))
  check(evs[1].props.CueDestination ~= nil and evs[2].props.CueDestination ~= nil, "Cue-Ziele beim nächsten Versuch gesetzt")
  check(evs[1].props.CueDestination ~= evs[2].props.CueDestination, "jedes Event auf seinen Cue")
  eq(#r.warnings, 0, "dann ohne Hinweis")
  MA.busy_sets = 100
  r = P.apply(doc)
  check(has_warning(r, "Main", "0", "2", "Cannot get ownership"), "bleibt es abgelehnt: Hinweis mit Anzahl und Grund von MA: " .. tostring(r.warnings[1]))
end)

---------------------------------------------------------------- Executors: Main auf 2xx (zwei hoch), Bumps ab 1xx
section("Executors", function()
  local foreign = seq(99, "Fremd")
  local function bump(no, key) return { seq = no, key = key, ev = { { 1, key, 1, "r" }, { 2, key, 0, "r" } } } end
  local markers = { { id = "{A}", name = "Start", t = 0 } }
  local doc = sync_doc({ tc = { no = 80, name = "T", offset = 0, duration = 20 },
    main = { seq = 40, name = "Main", trigger = "Go+", markers = markers },
    bumps = { bump(25, "Temp"), bump(41, "Flash"), bump(42, "Swop") }, exec = { page = 3, wing = 1 } })
  local function at(no) return MA.exec(3, no) end

  local r = P.apply(doc)
  eq(r.ok, true, "Sync ok: " .. tostring(r.msg))
  check(MA.pages[3] ~= nil, "Page 3 angelegt")
  eq(at(201) and at(201).props.Object, MA.seqs[40], "Main auf 3.201")
  eq(at(201).props.Height, 2, "Main zwei hoch")
  eq(at(101).props.Object, MA.seqs[25], "erster Bump auf 3.101")
  eq(at(101).props.Key, "Temp", "Taste Temp wie in Reaper")
  eq(at(102).props.Key, "Flash", "Taste Flash")
  eq(at(103).props.Key, "Swap", "Swop heißt in MA Swap")
  eq(#r.warnings, 0, "keine Hinweise: " .. table.concat(r.warnings, " / "))
  eq(MA.pages[3].name, "Test", "neue Page heißt wie das Projekt")

  eq(writes(function() r = P.apply(doc) end, inside(MA.pages[3])), 0, "gleicher Stand: nichts an Page 3")
  MA.pages[3].name = "Von Hand"
  P.apply(doc)
  eq(MA.pages[3].name, "Von Hand", "Name von Hand bleibt")
  doc.force_names = true
  P.apply(doc)
  doc.force_names = nil
  eq(MA.pages[3].name, "Test", "Alle Namen neu setzen: Page heißt wieder wie das Projekt")
  doc.project = { id = doc.project.id, name = "Neu" }
  P.apply(doc)
  eq(MA.pages[3].name, "Neu", "Projekt umbenannt: Page folgt")
  doc.project = { id = doc.project.id, name = "Test" }
  P.apply(doc)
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
  check(has_warning(r, "3.102", "Fremd"), "Hinweis nennt den belegten Executor: " .. tostring(r.warnings[1]))
  MA.pages[3].name = "Page 3"
  P.apply(doc)
  eq(MA.pages[3].name, "Page 3", "Page mit fremdem Executor behält ihren Namen")

  -- weniger Bumps: eigener Executor wird gelöst, die Sequenz bleibt; eigene Sequenz außerhalb des Bereichs bleibt
  MA.put_exec(3, 401, MA.seqs[25])
  doc.bumps = { bump(25, "Flash") }
  P.apply(doc)
  eq(at(103), nil, "nicht mehr gebrauchter eigener Executor gelöst")
  check(MA.seqs[43] ~= nil, "Sequenz bleibt")
  eq(at(102).props.Object, foreign, "fremder Executor bleibt beim Aufräumen")
  eq(at(401).props.Object, MA.seqs[25], "eigene Sequenz auf 4xx (von Hand) bleibt")

  -- 3xx fremd: Main nur einfach hoch
  MA.put_exec(3, 201, MA.seqs[40], { Height = 1 })
  MA.put_exec(3, 301, foreign)
  r = P.apply(doc)
  eq(at(201).props.Height, 1, "3.301 belegt: Main bleibt einfach hoch")
  check(has_warning(r, "3.301"), "Hinweis nennt 3.301")

  -- fremder Executor, der zwei breit ist, belegt auch das Feld rechts daneben
  MA.put_exec(3, 104, foreign, { Width = 2 })
  doc.bumps = { bump(25, "Flash"), bump(41, "Temp"), bump(42, "Temp"), bump(43, "Temp"), bump(44, "Temp") }
  r = P.apply(doc)
  eq(at(105), nil, "3.105 liegt unter dem breiten fremden Executor: nichts zugewiesen")
  check(has_warning(r, "3.105"), "Hinweis nennt 3.105")

  -- ohne exec ändert sich nichts an Executors
  doc.exec = nil
  eq(writes(function() P.apply(doc) end, inside(MA.pages[3])), 0, "ohne Page: nichts an Executors")
end)

---------------------------------------------------------------- Bump-Actions: Press und Unpress, Änderungen in MA
section("Bump-Actions", function()
  local s25 = seq(25, "Kick")
  user_cue(s25, 1, "Eins"); user_cue(s25, 2, "Zwei")
  local tc_doc = { no = 90, name = "T", offset = 0, duration = 30 }
  -- Kick (Note 60): Press Temp, Unpress Loslassen; Snare (Note 62): Press Goto 1, Unpress Goto 2, auf Sequenz 26
  local function doc_with(kick, snare)
    return sync_doc({ tc = tc_doc, bumps = {
      { seq = 25, key = "Temp", ev = kick },
      { seq = 26, key = "Goto", ev = snare or { { 1, "Goto", 1, "62p", 1 }, { 1.5, "Goto", 1, "62u", 2 } } } } })
  end
  local kick = { { 1, "Temp", 1, "60p" }, { 2, "Temp", 0, "60u" }, { 3, "Temp", 1, "60p" }, { 4, "Temp", 0, "60u" } }
  local s26 = seq(26, "Snare")
  user_cue(s26, 1, "A"); user_cue(s26, 2, "B")
  local r = P.apply(doc_with(kick))
  eq(r.ok, true, "Sync ok: " .. tostring(r.msg))
  local tc = MA.tcs[90]
  local function tokens(s)
    local t = {}
    for _, e in ipairs(events_of(track_for(tc, s))) do
      t[#t + 1] = string.format("%s:%s%s", e.time, e.props.Token, e.props.Status == "Off" and "~" or "")
    end
    return table.concat(t, " ")
  end
  eq(tokens(s25), "1.000:Temp 2.000:Temp~ 3.000:Temp 4.000:Temp~", "Press und Release")
  local snare = events_of(track_for(tc, s26))
  eq(snare[1].props.CueDestination, cue_at(s26, 1), "Press: Goto Cue 1")
  eq(snare[2].props.CueDestination, cue_at(s26, 2), "Unpress: Goto Cue 2")
  check(mentions(track_for(tc, s25).props.Note, "[ReaperSync-Act:60p=Temp;60u=Temp~]"), "Track-Notiz trägt die geschriebenen Actions")

  -- Abfrage: Actions der eigenen Bump-Tracks
  local q = P.times_reply({ id = "q1", tc = 90, pid = "{TEST}" })
  eq(q.tc, 90, "Abfrage nennt den Timecode")
  eq(table.concat(q.bumps["25"].ev["Temp~"], ","), "2000,4000", "Release-Events in ms")
  eq(table.concat(q.bumps["26"].ev["Goto 2"], ","), "1500", "Goto mit Ziel-Cue")
  eq(q.bumps["25"].b["60u"], "Temp~", "zuletzt geschrieben")
  eq(P.times_reply({ id = "q2", tc = 90, pid = "{ANDERS}" }).bumps["25"], nil, "fremdes Projekt: keine Bumps")

  -- in MA geändert: Press → Top, Release → Go+ (wie im Timecode-Editor)
  local ev = events_of(track_for(tc, s25))
  MA.set_token(ev[1], "Top"); MA.set_token(ev[3], "Top")
  MA.set_token(ev[2], "Go+"); MA.set_token(ev[4], "Go+")
  local facts = protocol.bump_facts(kick, P.times_reply({ id = "q3", tc = 90, pid = "{TEST}" }).bumps["25"], 0)
  eq(facts["60p"].ma .. " " .. facts["60u"].ma, "Top Go+", "Reaper erkennt die Änderung")
  eq(protocol.action_state(facts["60u"]), "drift", "als Änderung in MA")

  r = P.apply(doc_with(kick))
  eq(tokens(s25), "1.000:Top 2.000:Go+ 3.000:Top 4.000:Go+", "der Sync überschreibt die Änderung in MA nicht")
  check(mentions(r.msg, "2 Bump-Actions in MA geändert"), "Meldung nennt die Änderung: " .. r.msg)
  check(mentions(track_for(tc, s25).props.Note, "60u=Temp~"), "zuletzt geschrieben bleibt")

  -- Reaper verschiebt eine Note und fügt eine hinzu: die Action aus MA gilt auch dafür
  local moved = { { 1, "Temp", 1, "60p" }, { 2, "Temp", 0, "60u" }, { 3.5, "Temp", 1, "60p" }, { 4.5, "Temp", 0, "60u" },
    { 6, "Temp", 1, "60p" }, { 7, "Temp", 0, "60u" } }
  P.apply(doc_with(moved))
  eq(tokens(s25), "1.000:Top 2.000:Go+ 3.500:Top 4.500:Go+ 6.000:Top 7.000:Go+", "neue Events bekommen die Action aus MA")

  -- nur ein Event in MA geändert: gemischt, dieses eine bleibt
  P.apply(sync_doc({ tc = tc_doc, force_bumps = { "60p", "60u" }, bumps = { { seq = 25, key = "Temp", ev = kick } } }))
  eq(tokens(s25), "1.000:Temp 2.000:Temp~ 3.000:Temp 4.000:Temp~", "force_bumps schreibt die Actions aus Reaper")
  ev = events_of(track_for(tc, s25))
  MA.set_token(ev[4], "Go-")
  facts = protocol.bump_facts(kick, P.times_reply({ id = "q4", tc = 90, pid = "{TEST}" }).bumps["25"], 0)
  check(facts["60u"].mixed and facts["60u"].ma == "Go-" and facts["60u"].k == 1 and facts["60u"].n == 2, "gemischt: 1 von 2 geändert")
  P.apply(doc_with(kick))
  eq(tokens(s25), "1.000:Temp 2.000:Temp~ 3.000:Temp 4.000:Go-", "das geänderte Event bleibt, die anderen aus Reaper")

  -- Reaper ändert die Action, MA hat noch die zuletzt geschriebene: schreiben
  P.apply(sync_doc({ tc = tc_doc, force_bumps = { "60u" }, bumps = { { seq = 25, key = "Temp", ev = kick } } }))
  local top_go = { { 1, "Top", 1, "60p" }, { 2, "Go+", 1, "60u" }, { 3, "Top", 1, "60p" }, { 4, "Go+", 1, "60u" } }
  r = P.apply(doc_with(top_go))
  eq(tokens(s25), "1.000:Top 2.000:Go+ 3.000:Top 4.000:Go+", "Änderung in Reaper wird geschrieben")
  check(not mentions(r.msg, "Bump-Action"), "keine Meldung über Änderungen in MA")
  check(mentions(track_for(tc, s25).props.Note, "60p=Top;60u=Go+"), "neue Actions in der Track-Notiz")

  -- Track von vor 4.10.0 (ohne Actions in der Notiz): eine Abweichung gilt als Änderung in MA
  local t25 = track_for(tc, s25)
  t25.props.Note = t25.props.Note:gsub("\n?%[ReaperSync%-Act:[^%]]*%]", "")
  r = P.apply(doc_with(kick))
  eq(tokens(s25), "1.000:Top 2.000:Go+ 3.000:Top 4.000:Go+", "ohne zuletzt geschriebene Actions nichts überschrieben")
  check(mentions(t25.props.Note, "[ReaperSync-Act:]"), "keine Rolle mit bekannter Action: " .. t25.props.Note)

  -- fehlender Ziel-Cue: Hinweis
  r = P.apply(doc_with(kick, { { 1, "Goto", 1, "62p", 7 } }))
  check(has_warning(r, "Sequenz 26", "Cue 7", "Goto"), "Hinweis: Ziel-Cue fehlt")

  -- Swop heißt in MA Swap, als Token im Timecode wie als Taste
  P.apply(sync_doc({ tc = tc_doc, force_bumps = { "60p", "60u" },
    bumps = { { seq = 25, key = "Swop", ev = { { 1, "Swop", 1, "60p" }, { 2, "Swop", 0, "60u" } } } } }))
  eq(tokens(s25), "1.000:Swap 2.000:Swap~", "Swop als Swap geschrieben")
  -- Event ohne Token (alte Version schrieb "Swop", MA setzt ihn nicht): zählt nicht als Änderung in MA
  for _, e in ipairs(events_of(track_for(tc, s25))) do e.props.Token, e.props.Status = nil, nil end
  t25 = track_for(tc, s25)
  t25.props.Note = t25.props.Note:gsub("\n?%[ReaperSync%-Act:[^%]]*%]", "")
  P.apply(sync_doc({ tc = tc_doc, bumps = { { seq = 25, key = "Swop", ev = { { 1, "Swop", 1, "60p" }, { 2, "Swop", 0, "60u" } } } } }))
  eq(tokens(s25), "1.000:Swap 2.000:Swap~", "Events ohne Token neu geschrieben")
  q = P.times_reply({ id = "q5", tc = 90, pid = "{TEST}" })
  check(q.bumps["25"].ev["Swop"] ~= nil and q.bumps["25"].ev["Swop~"] ~= nil, "und als Swop zurückgemeldet")
end)
