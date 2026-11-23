-- tests/ui_smoke.lua: läuft in REAPER (über tests/ui_smoke.sh). Legt Noten und Marker an, zeichnet alle Tabs
-- in vielen Zuständen (Ziele, Goto, Art-Net, Kopie, Altprojekt, Konflikt, Hinweise, Follow-Nachfrage, Cue-Zeiten) und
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
for i, n in ipairs({ "Start", "Intro", "Hit++", "Drop /f=2b /d=1t ++", "Ende /f=2,6" }) do reaper.AddProjectMarker(0, false, i * 4, 0, n, -1) end

MA3TS_TEST = {}
local ok, e = pcall(dofile, repo .. "/reaper/MA3_TimecodeSync.lua")
if not ok then L("LADEN FEHLGESCHLAGEN %s", tostring(e)); log:close(); reaper.Main_OnCommand(40004, 0); return end
local api = MA3TS_TEST.api
L("LuaSocket: %s", tostring(api.net ~= nil))
-- anderer Port als 6454: ein MA auf diesem Rechner (onPC) bekommt keinen Timecode aus dem Test
package.loaded["ma3ts.artnet"].PORT = 16454

local STEPS = {
  [20] = function(song)
    local S = song.S
    S.main.seq, S.tc_no, S.tc_slot, S.tc_offset_mode, S.tc_mode = 11, 1, "selected", "custom", "manual"
    S.bumps = { ["62"] = { seq = 12, trigger = "Goto", enabled = true }, ["64"] = { seq = 13, trigger = "Flash" } }
    song:changed(reaper.time_precise())
  end,
  [30] = function(song) song.S.main.fade_unit, song.S.main.fade = "t", 1; song:changed(reaper.time_precise()) end,
  -- Art-Net nur an diesen Rechner und an Port 16454: der Test sendet nie ins Netz
  [40] = function(song) song.G.artnet.enabled, song.G.artnet.target, song.G.artnet.custom = true, "custom", "127.0.0.1" end,
  [50] = function(song) song.G.artnet.stream = 9 end,
  [55] = function(song) song.S.artnet_rate = "29.97" end,
  [70] = function(song) song.S._pending = "copy" end,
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

local n, fails = 0, 0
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
  if n < 130 then reaper.defer(tick) return end
  L("ENDE %d Frames, %d Fehler, Art-Net %s", n, fails, tostring(api.artnet.text))
  log:close()
  reaper.Main_OnCommand(40004, 0) -- REAPER beenden
end
reaper.defer(tick)
