-- tests/songs_test.lua: Song-Steuerung (ma3ts/songs.lua) mit Einstellungen (ma3ts/settings.lua)
-- gegen nachgebaute Reaper-Tabs, Projekte und Verbindung
local json = require("ma3ts.json")
local protocol = require("ma3ts.protocol")
local T = require("lib")
local check, eq = T.check, T.eq

-- Reaper-Tabs: jedes Projekt hat Adresse (Tabelle), Datei und ProjExtState
local tabs, active, ext_global = {}, nil, {}
local function new_tab(path, name) local p = { path = path, name = name, ext = {}, content = "" }; tabs[#tabs + 1] = p; return p end
_G.reaper = {
  GetProjectName = function(p) return p.name end,
  GetProjExtState = function(p, sec, key) local v = p.ext[sec .. "/" .. key]; return v and 1 or 0, v or "" end,
  SetProjExtState = function(p, sec, key, v) p.ext[sec .. "/" .. key] = v end,
  ValidatePtr = function(p) for _, t in ipairs(tabs) do if t == p then return true end end return false end,
  genGuid = function() return string.format("{GUID-%d}", math.random(1, 1e9)) end,
  GetExtState = function(sec, key) return ext_global[sec .. "/" .. key] or "" end,
  SetExtState = function(sec, key, v) ext_global[sec .. "/" .. key] = v end,
}
local settings = require("ma3ts.settings")
local songs = require("ma3ts.songs")

-- Analyse: Inhalt des aktiven Projekts plus Einstellungen
local project = { analyze = function(S)
  local doc = { v = protocol.VERSION, project = S.project_id and { id = S.project_id, name = S.project_name } or nil,
    tc = { no = S.tc_no }, content = active.content }
  return { doc = doc, sig = json.encode(doc), markers = active.markers or {}, pitches = {} }
end }

local clock = 100
local net = { started = {} }
function net:ready() return true end
function net:start_sync(doc)
  self.started[#self.started + 1] = { id = doc.project.id, content = doc.content, takeover = doc.takeover, drop_follow = doc.drop_follow }
end

local song = songs.new({ settings = settings, project = project, net = net })
local changes = 0
local function frame(edit) -- ein Frame; edit = Änderung im Projekt (erhöht Reapers Änderungszähler)
  if edit then active.content = active.content .. edit; changes = changes + 1 end
  clock = clock + 0.3
  song:tick(clock, active, active.path, changes)
  clock = clock + 0.3
  song:tick(clock, active, active.path, changes)
end
local function setup(name, tc) song.S.project_name, song.S.tc_no = name, tc; song:changed(clock) end

---------------------------------------------------------------- neues Projekt
local A = new_tab("/songs/A.RPP", "A")
active = A
frame()
check(song.S.project_id == nil and song.S.tc_no == nil and song.S.live == false, "neues Projekt: keine ID, kein Ziel, Live aus")
check(not song:can_sync(), "ohne Ziel kein Sync")
setup("Opening", 1)
check(song.S.project_id ~= nil, "ID nach der Einrichtung")
eq(song.S.project_path, "/songs/A.RPP", "Pfad gespeichert")
song:set_live(true, clock)
frame("Marker 1")
eq(#net.started, 1, "Live sendet nach einer Änderung")
eq(net.started[1].id, song.S.project_id, "für dieses Projekt")
song:on_result({ ok = true, msg = "ok" })
check(song:is_current(), "nach dem Ergebnis aktuell")
local id_a = song.S.project_id

---------------------------------------------------------------- zweiter Tab
local B = new_tab("/songs/B.RPP", "B")
active = B
frame()
check(song.S.project_id == nil and song.S.live == false and song.S.tc_no == nil, "B übernimmt nichts von A")
eq(song.result, nil, "kein Ergebnis von A in B")
setup("Laser", 2)
frame("Laser 1")
eq(#net.started, 1, "B mit Live aus sendet nichts")

active = A
frame()
check(song.S.project_name == "Opening" and song.S.tc_no == 1 and song.S.live == true, "A behält alles, Live an")
eq(song.result and song.result.msg, "ok", "Ergebnis von A wieder da")
frame(); frame()
eq(#net.started, 1, "reiner Tab-Wechsel sendet nichts")
frame("Hit")
eq(#net.started, 2, "Änderung in A sendet")

---------------------------------------------------------------- Ergebnis kommt nach dem Tab-Wechsel
active = B
frame()
song:on_result({ ok = true, msg = "für A" })
eq(song.result, nil, "Ergebnis von A landet nicht in B")
active = A
frame()
eq(song.result and song.result.msg, "für A", "Ergebnis von A beim Zurückkehren da")

---------------------------------------------------------------- Konflikt schaltet Live aus
frame("Konflikt")
song:on_result({ ok = false, conflict = true, conflicts = {}, msg = "gehört zu Laser" })
eq(song.S.live, false, "Konflikt schaltet Live aus")
eq(json.decode(A.ext["MA3TimecodeSync/settings"]).live, false, "Live aus gespeichert")
local n = #net.started
frame("weiter")
eq(#net.started, n, "danach sendet Live nicht mehr")
song:sync({ takeover = true })
eq(net.started[#net.started].takeover, true, "Übernahme gesendet")
song:on_result({ ok = true, msg = "übernommen" })

---------------------------------------------------------------- Konflikt kommt nach dem Tab-Wechsel
song:set_live(true, clock)
frame("Konflikt 2")
local sent_a = #net.started
active = B
frame()
song:on_result({ ok = false, conflict = true, conflicts = {}, msg = "gehört zu Laser" })
active = A
frame()
check(#net.started == sent_a and song.S.live == false, "Konflikt für A schaltet Live in A aus, auch nach dem Tab-Wechsel")
eq(json.decode(A.ext["MA3TimecodeSync/settings"]).live, false, "Live aus in A gespeichert")

---------------------------------------------------------------- was MA ablehnen würde, wird nicht gesendet
local before = #net.started
song.S.tc_no = protocol.MAX_POOL + 1
song:changed(clock)
song:sync()
eq(#net.started, before, "ungültige Timecode-Nummer nicht gesendet")
check(song.result and not song.result.ok and song.result.msg:find("Timecode", 1, true), "Meldung statt Senden")
song.S.tc_no = 1
song:changed(clock)

---------------------------------------------------------------- MA lehnt ab: Live sendet erst nach einer Änderung neu
song.S.live = true
frame("Fehler")
local tries = #net.started
net.on_result({ ok = false, msg = "Sequenz gesperrt" }) -- songs hängt sich selbst an die Verbindung
for _ = 1, 6 do clock = clock + songs.LIVE_RECHECK + 0.1; song:tick(clock, active, active.path, changes) end
eq(#net.started, tries, "abgelehntes Dokument nicht jede Sekunde neu gesendet")
frame("behoben")
eq(#net.started, tries + 1, "nach einer Änderung wieder gesendet")
song:on_result({ ok = false, timeout = true, msg = "Keine Antwort von MA" })
clock = clock + songs.LIVE_RECHECK + 0.1; song:tick(clock, active, active.path, changes)
eq(#net.started, tries + 2, "ohne Antwort von MA sendet Live dasselbe erneut")
song:on_result({ ok = true, msg = "ok" })
song.S.live = false
song:changed(clock)

---------------------------------------------------------------- Marker ohne ++, Follow-Cue in MA: Nachfrage
do
  active.markers = { { id = "{M}", name = "Chorus" }, { id = "{N}", name = "Bridge", follow = true } }
  song:changed(clock)
  local function answer(res) song:sync(); song:on_result(res) end -- Antwort von MA auf einen Sync
  answer({ ok = true, msg = "ok", unfollowed = { ["{M}"] = "22.1" } })
  local q = song:unfollowed()
  check(#q == 1 and q[1].id == "{M}" and q[1].name == "Chorus" and q[1].cue == "22.1", "Nachfrage für Chorus und Cue 22.1")
  song:drop_follow({ "{M}" })
  local last = net.started[#net.started]
  check(last.drop_follow and last.drop_follow[1] == "{M}", "Löschen sendet die Marker-ID")
  song:on_result({ ok = true, msg = "gelöscht" })
  eq(#song:unfollowed(), 0, "nach dem Löschen keine Nachfrage")
  -- Behalten: keine Nachfrage mehr, im Projekt gespeichert
  answer({ ok = true, msg = "ok", unfollowed = { ["{M}"] = "22.1" } })
  song:keep_follow("{M}", clock)
  eq(#song:unfollowed(), 0, "behalten: keine Nachfrage")
  eq(json.decode(A.ext["MA3TimecodeSync/settings"]).keep_follow["{M}"], true, "Behalten im Projekt gespeichert")
  answer({ ok = true, msg = "ok", unfollowed = { ["{M}"] = "22.1" } })
  eq(song.S.keep_follow["{M}"], true, "solange MA ihn meldet, bleibt Behalten")
  -- Marker wieder mit ++: MA meldet ihn nicht mehr, Behalten gilt nicht mehr
  answer({ ok = true, msg = "ok" })
  eq(song.S.keep_follow["{M}"], nil, "nicht mehr gemeldet: Behalten vergessen")
  eq(json.decode(A.ext["MA3TimecodeSync/settings"]).keep_follow["{M}"], nil, "auch im Projekt")
  answer({ ok = true, msg = "ok", unfollowed = { ["{N}"] = "30.1" } })
  eq(#song:unfollowed(), 0, "Marker mit ++: keine Nachfrage")
  active.markers = nil
  song:changed(clock)
end

---------------------------------------------------------------- gespeicherte Einstellungen ergänzen die Standardwerte
do
  local old = new_tab("/songs/Teil.RPP", "Teil")
  old.ext["MA3TimecodeSync/settings"] = json.encode({ project_id = "{T}", project_path = "/songs/Teil.RPP", main = { seq = 5 } })
  local S = settings.load(old, old.path)
  check(S.main.seq == 5 and S.main.enabled == true and S.main.trigger == protocol.MAIN_TRIGGERS[1], "main ohne enabled bleibt aktiv")
  eq(S.tc_slot, "keep", "fehlende Felder aus den Standardwerten")
  ext_global["MA3TimecodeSync/global"] = json.encode({ ip = "10.0.0.2", artnet = { enabled = true } })
  local G = settings.load_global()
  check(G.ip == "10.0.0.2" and G.artnet.enabled and G.artnet.target == "ma" and G.artnet.scrub == true, "teilweise gespeichertes artnet ergänzt")
  eq(G.artnet.stream, 0, "gespeichert ohne Stream ID: Master-Stream")
  ext_global["MA3TimecodeSync/global"] = json.encode({ artnet = "kaputt" })
  eq(type(settings.load_global().artnet), "table", "kaputter Wert ersetzt keine Tabelle")
end

---------------------------------------------------------------- andere Datei im selben Tab (gleiche Adresse)
A.path, A.name, A.ext = "/songs/C.RPP", "C", {}
frame()
check(song.S.project_id == nil and song.S.tc_no == nil, "C im Tab von A erbt nichts")
A.path, A.name = "/songs/A.RPP", "A"
A.ext["MA3TimecodeSync/settings"] = json.encode({ project_id = id_a, project_name = "Opening", project_path = "/songs/A.RPP", tc_no = 1 })
frame()
eq(song.S.project_id, id_a, "A wieder geöffnet: eigene Einstellungen")

---------------------------------------------------------------- Kopie und Altprojekt
local copy = new_tab("/songs/Kopie.RPP", "Kopie")
copy.ext["MA3TimecodeSync/settings"] = A.ext["MA3TimecodeSync/settings"]
active = copy
frame()
eq(song.S._pending, "copy", "Kopie erkannt")
check(not song:can_sync(), "Kopie gesperrt")
local gen = song.generation
song:new_song(clock)
check(song.S._pending == nil and song.S.tc_no == nil, "neuer Song: keine Ziele")
check(song.S.project_id ~= id_a, "neuer Song: neue ID")
eq(song.S.project_name, "Kopie", "neuer Song heißt wie die Datei")
check(song.generation > gen, "Eingabefelder werden neu befüllt")

local legacy = new_tab("/songs/Alt.RPP", "Alt")
legacy.ext["MA3TimecodeSync/settings"] = json.encode({ project_name = "Alt", tc_no = 7, live = true })
active = legacy
frame()
eq(song.S._pending, "legacy", "Altprojekt ohne ID erkannt")
eq(song.S.live, false, "Altprojekt: Live aus")
check(not song:can_sync(), "Altprojekt gesperrt")
song:confirm(clock)
check(song:can_sync() and song.S.project_id ~= nil, "nach Bestätigung: ID und Sync möglich")

---------------------------------------------------------------- vor dem ersten Speichern eingerichtet
local unsaved = new_tab("", "unbenannt")
active = unsaved
frame()
setup("Neu", 3)
eq(song.S.project_path, "", "ohne Datei kein Pfad")
unsaved.path, unsaved.name = "/songs/Neu.RPP", "Neu"
frame()
eq(json.decode(unsaved.ext["MA3TimecodeSync/settings"]).project_path, "/songs/Neu.RPP", "Pfad nach dem ersten Speichern nachgetragen")
