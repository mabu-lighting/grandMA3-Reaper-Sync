-- tests/plugin_files_test.lua: MA-Plugin speichern (ma3ts/plugin_files.lua) in einem echten, temporären Ordner
local T = require("lib")
local check, eq = T.check, T.eq

local function sh(cmd) local p = assert(io.popen(cmd)); local out = p:read("a"); p:close(); return out end
local ROOT = sh("mktemp -d"):gsub("%s+$", "")
local function mkdir(p) os.execute("mkdir -p '" .. p .. "'") end
local function write(p, t) local f = assert(io.open(p, "wb")); f:write(t); f:close() end
local function read(p) local f = io.open(p, "rb"); if not f then return nil end; local t = f:read("a"); f:close(); return t end

local old_reaper = _G.reaper
_G.reaper = {
  EnumerateSubdirectories = function(path, i)
    if i < 0 then return nil end
    local list = {}
    for d in sh("cd '" .. path .. "' 2>/dev/null && ls -d */ 2>/dev/null"):gmatch("([^\n]+)/\n") do list[#list + 1] = d end
    return list[i + 1]
  end,
  RecursiveCreateDirectory = function(p) mkdir(p); return 1 end,
}
local pf = require("ma3ts.plugin_files")
local old_volumes = pf.VOLUMES
pf.VOLUMES = ROOT .. "/Volumes"

-- Quelle: nur Dateien in der Version des Scripts
local S = ROOT .. "/script/"
mkdir(S .. "grandMA3-Plugin")
eq(pf.source(S, "9.9.9"), nil, "keine Plugin-Dateien")
write(S .. "grandMA3-Plugin/ReaperSync.lua", '-- Plugin\nlocal VERSION = "9.9.9"\n')
eq(pf.source(S, "9.9.9"), nil, "XML fehlt")
write(S .. "grandMA3-Plugin/ReaperSync.xml", "<xml/>")
local src = pf.source(S, "9.9.9")
eq(src, S .. "grandMA3-Plugin/", "neben dem Script")
eq(pf.source(S, "9.9.8"), nil, "andere Version zählt nicht")
local version = read("reaper/MA3_TimecodeSync.lua"):match("@version%s+(%S+)")
eq(pf.source("reaper/", version), "reaper/../grandma3/", "im Projektordner: das echte Plugin in der Version des Scripts")

-- Sticks: nur Laufwerke mit grandMA3
for _, d in ipairs({ "Backup", "MA STICK/grandMA3", "FAT/GRANDMA3" }) do mkdir(pf.VOLUMES .. "/" .. d) end
local names = {}
for i, st in ipairs(pf.sticks()) do names[i] = st.name end
eq(table.concat(names, ","), "FAT,MA STICK", "Laufwerke mit grandMA3, Groß/Klein egal")

-- Zielordner
local V = pf.VOLUMES
local LIB = "gma3_library/datapools/plugins"
eq(pf.target(V .. "/MA STICK/"), V .. "/MA STICK/grandMA3/" .. LIB, "MA-Stick")
eq(pf.target(V .. "/Backup/"), V .. "/Backup/grandMA3/" .. LIB, "Hauptebene eines Laufwerks: Struktur wie MA")
eq(pf.target(V .. "/MA STICK/grandMA3"), V .. "/MA STICK/grandMA3/" .. LIB, "Ordner grandMA3 gewählt")
eq(pf.target(V .. "/X/gma3_library"), V .. "/X/" .. LIB, "Ordner gma3_library gewählt")
eq(pf.target(V .. "/X/" .. LIB .. "/"), V .. "/X/" .. LIB, "Plugin-Ordner selbst gewählt")
mkdir(ROOT .. "/MALightingTechnology/gma3_library"); mkdir(ROOT .. "/Dokumente/Show")
eq(pf.target(ROOT .. "/MALightingTechnology"), ROOT .. "/MALightingTechnology/" .. LIB, "Ordner von onPC")
eq(pf.target(ROOT .. "/Dokumente"), ROOT .. "/Dokumente", "anderer Ordner: direkt hinein")

-- Speichern: legt Ordner an, ersetzt eine alte Version, lässt andere Plugins in Ruhe
local dir = pf.target(V .. "/MA STICK")
eq(pf.save(src, dir), true, "gespeichert")
eq(read(dir .. "/ReaperSync.lua"), read(src .. "ReaperSync.lua"), "Lua-Datei gleich")
write(dir .. "/ReaperSync.xml", "alt und viel länger"); write(dir .. "/Anderes.lua", "x")
eq(pf.save(src, dir), true, "noch einmal gespeichert")
eq(read(dir .. "/ReaperSync.xml"), "<xml/>", "alte Version ersetzt")
eq(read(dir .. "/Anderes.lua"), "x", "andere Dateien bleiben")
os.execute("mkdir -p '" .. ROOT .. "/ro' && chmod 555 '" .. ROOT .. "/ro'")
local ok, err = pf.save(src, ROOT .. "/ro")
check(ok == nil and err ~= nil, "schreibgeschützt: Fehler statt Erfolg")

-- Auswahl: läuft in einem eigenen Prozess, das Ergebnis kommt als Datei
local cmd, wait
_G.reaper.ExecProcess = function(c, t) cmd, wait = c, t; return "" end
local choice = pf.choose_folder()
eq(wait, -1, "REAPER wartet nicht auf das Fenster")
check(cmd == '/bin/sh "' .. choice.file .. '"', "startet das Script")
eq((pf.poll(choice)), false, "Fenster noch offen")
write(choice.file .. ".out", "/Volumes/A B/\n")
local done, folder = pf.poll(choice)
check(done and folder == "/Volumes/A B/", "gewählter Ordner")
eq(read(choice.file), nil, "Hilfsdateien gelöscht")
choice = pf.choose_folder()
write(choice.file .. ".out", "")
done, folder = pf.poll(choice)
check(done and folder == nil, "abgebrochen: kein Ordner")

os.execute("chmod 755 '" .. ROOT .. "/ro'; rm -rf '" .. ROOT .. "'")
pf.VOLUMES = old_volumes
_G.reaper = old_reaper
