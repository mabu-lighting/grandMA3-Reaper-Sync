-- tests/autostart_test.lua: Fenster beim Start von REAPER wieder öffnen (ma3ts/autostart.lua) gegen ein nachgebautes
-- REAPER und eine echte Datei in einem eigenen Ordner
local T = require("lib")
local check, eq = T.check, T.eq

local dir = os.tmpname()
os.remove(dir)
os.execute('mkdir -p "' .. dir .. '/Scripts"')
local ext, started = {}, {}
_G.reaper = {
  GetResourcePath = function() return dir end,
  SetExtState = function(sec, key, v) ext[sec .. "/" .. key] = v end,
  GetExtState = function(sec, key) return ext[sec .. "/" .. key] or "" end,
  NamedCommandLookup = function(name) return name == "_RSabc" and 53000 or 0 end,
  Main_OnCommand = function(id) started[#started + 1] = id end,
}
local autostart = require("ma3ts.autostart")
local function file() local f = io.open(autostart.path()); if not f then return nil end local t = f:read("a"); f:close(); return t end
local function put(t) local f = io.open(autostart.path(), "w"); f:write(t); f:close() end

---------------------------------------------------------------- Aktion des Scripts
do
  local function rev(cmd) return cmd == 53000 and "RSabc" or nil end
  eq(autostart.action_of(0, 53000, rev), "_RSabc", "Name aus REAPER ohne _ bekommt _")
  eq(autostart.action_of(0, 53000, function() return "_RSabc" end), "_RSabc", "Name mit _ bleibt")
  eq(autostart.action_of(32060, 53000, rev), nil, "nicht im Hauptbereich (MIDI-Editor): kein Autostart")
  eq(autostart.action_of(0, -1, rev), nil, "ohne Aktion (dofile, Test): kein Autostart")
  eq(autostart.action_of(0, 53001, rev), nil, "unbekannte Aktion")
end

---------------------------------------------------------------- Abschnitt im Text
do
  local user = "loadfile(reaper.GetResourcePath()..'/Scripts/MArkers/MArkersServer.lua')()\n"
  local t = autostart.insert(user, "_RSabc")
  eq(t:sub(1, #autostart.BEGIN), autostart.BEGIN, "Abschnitt steht oben")
  check(t:sub(-#user) == user, "Zeile des Users bleibt dahinter")
  eq(autostart.action_in(t), "_RSabc", "Aktion im Abschnitt")
  eq(autostart.remove(t), user, "Entfernen stellt den alten Text her")
  local t2 = autostart.insert(t, "_RSneu")
  eq(select(2, t2:gsub(autostart.BEGIN:gsub("%p", "%%%0"), "")), 1, "erneut eintragen: nur ein Abschnitt")
  eq(autostart.action_in(t2), "_RSneu", "neue Aktion ersetzt die alte")
  eq(autostart.action_in(user), nil, "ohne Abschnitt keine Aktion")
  eq(autostart.remove(user), user, "ohne Abschnitt bleibt der Text")
  eq(autostart.remove(autostart.BEGIN .. "\nkaputt"), autostart.BEGIN .. "\nkaputt", "ohne Ende nichts entfernen")
end

---------------------------------------------------------------- Abschnitt in REAPER ausführen
do
  local run = assert(load(autostart.block("_RSabc")))
  ext["MA3TimecodeSync/window_open"] = "1"
  run()
  eq(started[1], 53000, "Fenster war offen: Aktion gestartet")
  ext["MA3TimecodeSync/window_open"] = "0"
  run()
  eq(#started, 1, "Fenster war zu: nichts gestartet")
  ext["MA3TimecodeSync/window_open"] = "1"
  assert(load(autostart.block("_RSweg")))()
  eq(#started, 1, "Aktion gibt es nicht mehr: nichts, kein Fehler")
  reaper.GetExtState = nil
  local ok = pcall(run)
  check(ok, "Fehler im Abschnitt bricht __startup.lua nicht ab")
  reaper.GetExtState = function(sec, key) return ext[sec .. "/" .. key] or "" end
end

---------------------------------------------------------------- Datei
do
  eq(autostart.enabled("_RSabc"), false, "ohne Datei aus")
  check(autostart.set("_RSabc", true), "eintragen")
  check(file():find(autostart.BEGIN, 1, true) == 1, "Datei angelegt, Abschnitt oben")
  eq(autostart.enabled("_RSabc"), true, "an")
  eq(autostart.enabled("_RSanders"), false, "für eine andere Aktion aus")
  check(autostart.set("_RSabc", false), "entfernen")
  eq(file(), nil, "Datei nur mit dem Abschnitt: gelöscht")

  local user = "loadfile(reaper.GetResourcePath()..'/Scripts/MArkers/MArkersServer.lua')()\n"
  put(user)
  autostart.set("_RSabc", true)
  check(file():sub(-#user) == user, "eigene Zeile des Users bleibt")
  autostart.set("_RSabc", true)
  eq(select(2, file():gsub("BEGIN MA3 Timecode Sync", "")), 1, "zweimal an: ein Abschnitt")
  autostart.set("_RSabc", false)
  eq(file(), user, "aus: Datei wie vorher")
  eq(autostart.enabled(nil), false, "ohne Aktion aus")

  autostart.mark_open(true)
  eq(ext["MA3TimecodeSync/window_open"], "1", "Fenster offen gemerkt")
  autostart.mark_open(false)
  eq(ext["MA3TimecodeSync/window_open"], "0", "Fenster zu gemerkt")
end

os.remove(autostart.path())
os.execute('rmdir "' .. dir .. '/Scripts" "' .. dir .. '"')
