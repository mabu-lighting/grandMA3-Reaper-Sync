-- tests/ui_smoke.lua: läuft in REAPER (über tests/ui_smoke.sh). Legt Noten und Marker an, zeichnet alle Tabs
-- in vielen Zuständen (Ziele, Goto, Art-Net, Kopie, unlesbar, Altprojekt, Konflikt, Hinweise, Follow-Nachfrage, Cue-Zeiten,
-- Bump-Actions) und
-- protokolliert Fehler.
local repo = os.getenv("MA3TS_REPO") or "."
local log = assert(io.open(os.getenv("MA3TS_UI_LOG") or "/tmp/ma3ts_ui_smoke.txt", "w"))
local function L(fmt, ...) log:write(string.format(fmt, ...), "\n"); log:flush() end

-- LuaSocket wie im Installer (lib/ neben dem Script), hier aus installer/vendor
package.path = repo .. "/installer/vendor/luasocket/?.lua;" .. package.path
package.cpath = repo .. "/installer/vendor/luasocket/?.so;" .. package.cpath

reaper.InsertTrackAtIndex(0, false)
local item = reaper.CreateNewMIDIItemInProj(reaper.GetTrack(0, 0), 0, 20, false)
local take = reaper.GetActiveTake(item)
for i, p in ipairs({ 60, 62, 64 }) do
  reaper.MIDI_InsertNote(take, false, false, reaper.MIDI_GetPPQPosFromProjTime(take, i),
    reaper.MIDI_GetPPQPosFromProjTime(take, i + 0.5), 0, p, 100, true)
end
reaper.MIDI_Sort(take)
for i, n in ipairs({ "Start", "Intro", "Hit++", "Drop /f2b /d1t ++", "Ende /f=2,6" }) do reaper.AddProjectMarker(0, false, i * 4, 0, n, -1) end

MA3TS_TEST = {}
local ok, e = pcall(dofile, repo .. "/reaper/MA3_TimecodeSync.lua")
if not ok then L("LADEN FEHLGESCHLAGEN %s", tostring(e)); log:close(); reaper.Main_OnCommand(40004, 0); return end
local api = MA3TS_TEST.api
L("LuaSocket: %s", tostring(api.net ~= nil))
-- anderer Port als 6454: ein MA auf diesem Rechner (onPC) bekommt keinen Timecode aus dem Test
package.loaded["ma3ts.artnet"].PORT = 16454

local n, fails = 0, 0
local function expect(ok, fmt, ...) if not ok then fails = fails + 1; L("FEHLER " .. fmt, ...) end end

local STEPS = {
  -- kein Plugin-Port: Abfragen aus dem Test erreichen kein MA (nach dem ersten Frame, der die Einstellungen lädt)
  [2] = function() api.G.port = 19300 end,
  -- Song-Nummer: erst die Vorschau (Zeile mit Song 7), dann füllen
  [6] = function(song) song.S.song_no = 7 end,
  [12] = function(song)
    song:fill_targets(7)
    local S, b = song.S, {}
    for _, p in ipairs({ 60, 62, 64 }) do b[#b + 1] = tostring(S.bumps[p] and S.bumps[p].seq) end
    local got = string.format("TC %s Main %s Bumps %s Page %s", S.tc_no, S.main.seq, table.concat(b, ","), S.exec_page)
    L("Song-Nr. 7: %s", got)
    expect(got == "TC 7 Main 701 Bumps 702,703,704 Page 17", "Ziele aus Song-Nr. 7: %s", got)
  end,
  [20] = function(song)
    local S = song.S
    S.main.seq, S.tc_no, S.tc_slot, S.tc_offset_mode, S.tc_mode = 11, 1, "selected", "custom", "manual"
    S.exec_page, S.exec_wing = 3, 2
    S.bumps = { [62] = { seq = 12, trigger = "Goto", enabled = true }, [64] = { seq = 13, trigger = "Flash" } }
    song:changed()
  end,
  [30] = function(song) song.S.main.fade_unit, song.S.main.fade = "t", 1; song:changed() end,
  -- Art-Net nur an diesen Rechner und an Port 16454: der Test sendet nie ins Netz
  [40] = function() api.G.artnet.enabled, api.G.artnet.target, api.G.artnet.custom = true, "custom", "127.0.0.1" end,
  [50] = function() api.G.artnet.stream = 9 end,
  [55] = function(song) song.S.artnet_rate = "29.97" end,
  [70] = function(song) song.S._pending = "copy" end,
  [80] = function(song) song.S._pending = "unreadable" end,
  [85] = function(song) song.S._pending = "legacy" end,
  [95] = function(song)
    song.S._pending = nil
    song.result = { ok = false, conflict = true, conflicts = { { kind = "Timecode", no = 1, owner = "Laser" } }, msg = "x", time = "12:00:00" }
  end,
  [105] = function(song) song.result = { ok = true, msg = "ok", time = "12:00:00", warnings = { "w1" }, cues = {} } end,
  [110] = function(song) -- Marker ohne ++, Follow-Cue in MA: Nachfrage
    song.result = { ok = true, msg = "ok", time = "12:00:00", cues = {}, unfollowed = { [song.R.markers[1].id] = "4.1" } }
  end,
  [115] = function(song) song.result = { ok = false, msg = "Fehler", time = "12:00:00" } end,
}

-- Fade-Fahnen: Regionen in der Ruler-Lane "MA3 Fades"; Marker des Projekts zählen mit (dürfen sich nicht ändern)
local function flag_state()
  local lane
  for i = 0, reaper.GetSetProjectInfo(0, "RULER_LANE_COUNT", 0, false) - 1 do
    local _, nm = reaper.GetSetProjectInfo_String(0, "RULER_LANE_NAME:" .. i, "", false)
    if nm == "MA3 Fades" then lane = i end
  end
  local names, markers = {}, 0
  for i = 0, reaper.GetNumRegionsOrMarkers(0) - 1 do
    local rm = reaper.GetRegionOrMarker(0, i, "")
    local function v(k) return reaper.GetRegionOrMarkerInfo_Value(0, rm, k) end
    if v("B_ISREGION") ~= 1 then markers = markers + 1
    elseif v("I_LANENUMBER") == lane then
      local _, nm = reaper.GetSetRegionOrMarkerInfo_String(0, rm, "P_NAME", "", false)
      names[#names + 1] = string.format("%s@%.2f-%.2f", nm, v("D_STARTPOS"), v("D_ENDPOS"))
    end
  end
  local hidden = lane and reaper.GetSetProjectInfo(0, "RULER_LANE_HIDDEN:" .. lane, 0, false) or -1
  return lane, table.concat(names, ", "), markers, hidden
end
local FLAGS_ON = "Fade 1t@4.00-6.00, Fade 1t@8.00-10.00, Fade 1t@12.00-14.00, Delay 1t@16.00-18.00, "
  .. "Fade 2b@18.00-19.00, Fade 2,6 s@20.00-22.60"

STEPS[117] = function()
  local lane, names, markers, hidden = flag_state()
  L("Fahnen an: Lane %s, versteckt %s, %s; Marker %d; Undo %s", tostring(lane), tostring(hidden), names, markers,
    tostring(reaper.Undo_CanUndo2(0)))
  expect(names == FLAGS_ON, "Fahnen: erwartet %s", FLAGS_ON)
  expect(markers == 5, "Marker des Projekts: %d statt 5", markers)
  -- Executors: Page und Wing aus den Song-Einstellungen (echte Analyse); Taste je Bump = Trigger
  local R = api.song.R
  local keys = {}
  for _, b in ipairs(R.doc.bumps) do keys[#keys + 1] = b.seq .. "=" .. tostring(b.key) end
  L("Executors: Page %s, Wing %s, im Dokument %s, Bumps %s", tostring(R.exec and R.exec.page), tostring(R.exec and R.exec.wing),
    tostring(R.doc.exec ~= nil), table.concat(keys, " "))
  expect(R.exec and R.exec.page == 3 and R.exec.wing == 2, "Executors nicht vorbereitet")
  expect(table.concat(keys, " ") == "12=Goto 13=Flash", "Tasten der Bumps: %s", table.concat(keys, " "))
end
STEPS[119] = function(song) song.S.exec_auto = true; song:changed() end
STEPS[118] = function(song) song.S.main.flags = false; song:changed() end
STEPS[121] = function()
  local lane, names, _, hidden = flag_state()
  L("Fahnen aus: Lane %s, versteckt %s, Regionen \"%s\"", tostring(lane), tostring(hidden), names)
  expect(names == "" and hidden == 1, "ausgeschaltete Fahnen nicht leer und versteckt")
end

-- Fade/Delay: Abweichung in MA anzeigen, Tabelle und Übernehmen benennen die Marker um
local function marker_names()
  local t = {}
  for i = 0, reaper.CountProjectMarkers(0) - 1 do
    local _, isrgn, _, _, name = reaper.EnumProjectMarkers3(0, i)
    if not isrgn then t[#t + 1] = name end
  end
  return table.concat(t, " | ")
end
STEPS[122] = function(song)
  local CT, ms = "CueTiming", song.R.markers
  api.net.connected, api.net.last_rx = true, reaper.time_precise() + 1000
  song.times = { seq = song.S.main.seq, cues = {
    [ms[1].id] = { n = "1", f = { i = 5, o = CT }, d = { i = 0, o = CT }, b = { f = 2, d = 0 } },
    [ms[3].id] = { n = "3", fn = "3.1", f = { i = 2, o = CT }, d = { i = 0, o = CT }, b = { f = 2, d = 0 } } } }
end
STEPS[124] = function(song)
  local d = song:drifts()
  L("Abweichungen: %d (%s)", #d, d[1] and d[1].name or "-")
end
STEPS[126] = function(song)
  song:set_time(song.R.markers[2].id, "f", { n = 2, unit = "b" })
  song:adopt({ song.R.markers[1].id })
  song:set_name(song.R.markers[5].id, "Finale")
  song:changed()
end
STEPS[128] = function(song)
  local names = marker_names()
  L("Marker nach Tabelle, Name und Übernehmen: %s; Undo %s; Autostart-Aktion %s", names, tostring(reaper.Undo_CanUndo2(0)),
    tostring(api.ui.autostart))
  expect(names == "Start /f5 | Intro /f2b | Hit++ | Drop /f2b /d1t ++ | Finale /f=2,6", "Markernamen: %s", names)
  expect(song.R.markers[1].fade == 5 and song.R.markers[1].own.f, "übernommener Wert gilt in Reaper")
  api.net.connected = false
end

-- Bump-Actions: Press/Unpress mit Ziel-Cues, Abweichung in MA im Tab Bumps (Frames 135-149), Alle übernehmen
STEPS[132] = function(song)
  song.S.bumps = { [62] = { seq = 12, trigger = "Goto", cue = 1, off = "Goto", off_cue = 2, enabled = true },
    [64] = { seq = 13, trigger = "Flash", enabled = true } }
  song:changed()
end
local protocol = require("ma3ts.protocol")
STEPS[134] = function(song)
  api.net.connected, api.net.last_rx = true, reaper.time_precise() + 1000
  local doc, reps = song.R.doc, {}
  local change = { Flash = "Top", ["Flash~"] = "Go+" } -- in MA geändert
  for _, b in ipairs(doc.bumps) do
    local ev, base = {}, {}
    for _, e in ipairs(b.ev) do
      local a = protocol.ev_action(e)
      base[e[4]] = a
      a = change[a] or a
      ev[a] = ev[a] or {}
      table.insert(ev[a], math.floor(e[1] * 1000 + 0.5))
    end
    reps[tostring(b.seq)] = { b = base, ev = ev }
  end
  song.times = { seq = song.S.main.seq, cues = {}, tc = song.S.tc_no, off = doc.tc.offset, bumps = reps }
  local evs = {}
  for _, b in ipairs(doc.bumps) do for _, e in ipairs(b.ev) do evs[#evs + 1] = b.seq .. ":" .. protocol.ev_action(e) .. "@" .. e[4] end end
  L("Bump-Events: %s", table.concat(evs, " "))
  expect(table.concat(evs, " ") == "12:Goto 1@62p 12:Goto 2@62u 13:Flash@64p 13:Flash~@64u", "Bump-Events: %s", table.concat(evs, " "))
end
STEPS[138] = function(song)
  local d, t = song:bump_drifts(), {}
  for i, x in ipairs(d) do t[i] = x.name .. " " .. x.role .. " " .. x.ma end
  L("Bump-Abweichungen: %s", table.concat(t, ", "))
  expect(#d == 2 and d[1].ma == "Top" and d[2].ma == "Go+", "Bump-Abweichungen: %s", table.concat(t, ", "))
end
STEPS[146] = function(song)
  song:adopt_all()
  local b = song.S.bumps[64]
  L("Nach Alle übernehmen: Press %s, Unpress %s, Abweichungen %d", tostring(b.trigger), tostring(b.off), #song:bump_drifts())
  expect(b.trigger == "Top" and b.off == "Go+" and #song:bump_drifts() == 0, "Alle übernehmen: %s/%s", tostring(b.trigger), tostring(b.off))
  api.net.connected = false
end

local function tick()
  n = n + 1
  local tab = math.floor(n / 15) % 4 + 1
  api.set_tab(tab)
  if STEPS[n] then STEPS[n](api.song) end
  local okf, ef = pcall(api.frame)
  if not okf then
    fails = fails + 1
    if fails < 5 then L("FEHLER Tab %d Frame %d: %s", tab, n, tostring(ef)) end
  end
  if n < 160 then reaper.defer(tick) return end
  -- Der Art-Net-Schalter darf nicht wandern: gleiche Breite für jede Zeit, auch bei schmalen Ziffern wie 1
  L("Schrift: \"11\" %.1f px, \"00\" %.1f px", api.text_width("11"), api.text_width("00"))
  local w0 = api.switch_width("Art-Net", "00:00:00:00")
  for _, t in ipairs({ "11:11:11:11", "--:--:--:--", "01;23;45;29", "23:59:59:24" }) do
    local w = api.switch_width("Art-Net", t)
    if math.abs(w - w0) > 0.01 then fails = fails + 1; L("FEHLER Art-Net-Schalter %s: %.2f px statt %.2f px", t, w, w0) end
  end
  L("ENDE %d Frames, %d Fehler, Art-Net %s", n, fails, tostring(api.artnet.text))
  log:close()
  reaper.Main_OnCommand(40004, 0) -- REAPER beenden
end
reaper.defer(tick)
