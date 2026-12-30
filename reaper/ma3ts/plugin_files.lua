-- ma3ts/plugin_files.lua
-- Das grandMA3-Plugin für die Konsole speichern: auf einen USB-Stick mit MA-Ordnern oder in einen Ordner nach Wahl.
-- MA sucht Plugins auf einem Stick in grandMA3/gma3_library/datapools/plugins (Handbuch: Folder Structure).

local M = {}

M.FILES = { "ReaperSync.lua", "ReaperSync.xml" }
M.LIBRARY = "gma3_library/datapools/plugins"
M.STICK = "grandMA3/" .. M.LIBRARY
M.VOLUMES = "/Volumes"

local function read(p)
  local f = io.open(p, "rb")
  if not f then return nil end
  local t = f:read("a")
  f:close()
  return t
end

-- Ordner mit den Plugin-Dateien in der Version des Scripts: neben dem Script (Installer) oder im Projektordner.
-- nil, wenn es sie nicht gibt; ein altes Plugin passt nicht zum Script und zählt nicht.
function M.source(script_dir, version)
  for _, dir in ipairs({ script_dir .. "grandMA3-Plugin/", script_dir .. "../grandma3/" }) do
    local lua = read(dir .. M.FILES[1])
    if lua and lua:match('VERSION%s*=%s*"([^"]+)"') == version and read(dir .. M.FILES[2]) then return dir end
  end
  return nil
end

-- Unterordner von path (Index -1 verwirft den Zwischenspeicher von REAPER)
local function subdirs(path)
  local out = {}
  reaper.EnumerateSubdirectories(path, -1)
  while true do
    local d = reaper.EnumerateSubdirectories(path, #out)
    if not d then return out end
    out[#out + 1] = d
  end
end

-- Groß/Klein egal, wie auf einem FAT-Stick
local function has_subdir(path, name)
  for _, d in ipairs(subdirs(path)) do if d:lower() == name:lower() then return true end end
  return false
end

-- Eingesteckte Laufwerke mit einem Ordner grandMA3: { {name=, path=}, ... }. Beim ersten Zugriff auf einen Stick fragt
-- macOS einmal um Erlaubnis, darum nur auf Knopfdruck aufrufen.
function M.sticks()
  local out = {}
  for _, d in ipairs(subdirs(M.VOLUMES)) do
    local path = M.VOLUMES .. "/" .. d
    if has_subdir(path, "grandMA3") then out[#out + 1] = { name = d, path = path } end
  end
  return out
end

-- Gewählter Ordner → Ordner, in dem MA das Plugin findet. Hauptebene eines Laufwerks oder ein MA-Ordner: der
-- Plugin-Ordner darin (save legt ihn an). Jeder andere Ordner: er selbst.
function M.target(folder)
  folder = folder:gsub("/+$", "")
  local base = (folder:match("([^/]+)$") or ""):lower()
  if folder:lower():sub(-#M.LIBRARY) == M.LIBRARY then return folder end
  if base == "gma3_library" then return folder .. "/datapools/plugins" end
  if base == "grandma3" or has_subdir(folder, "gma3_library") then return folder .. "/" .. M.LIBRARY end
  local root = folder:sub(1, #M.VOLUMES + 1) == M.VOLUMES .. "/" and not folder:find("/", #M.VOLUMES + 2, true)
  if root or has_subdir(folder, "grandMA3") then return folder .. "/" .. M.STICK end
  return folder
end

-- Plugin-Dateien aus src nach dir schreiben und zurücklesen. true oder nil, Fehler
function M.save(src, dir)
  reaper.RecursiveCreateDirectory(dir, 0)
  for _, name in ipairs(M.FILES) do
    local data = read(src .. name)
    if not data then return nil, name .. " fehlt" end
    local f, err = io.open(dir .. "/" .. name, "wb")
    if not f then return nil, tostring(err) end
    local ok, werr = f:write(data)
    local closed, cerr = f:close()
    if not (ok and closed) then return nil, tostring(werr or cerr) end
    if read(dir .. "/" .. name) ~= data then return nil, name .. " ist nicht vollständig gespeichert" end
  end
  return true
end

---------------------------------------------------------------------------
-- Ordner wählen: Fenster von macOS in einem eigenen Prozess. REAPER läuft dabei weiter, auch der Art-Net Timecode.
---------------------------------------------------------------------------

local CHOOSE = [[
/usr/bin/osascript > "$0.part" 2>/dev/null <<'EOF'
use framework "AppKit"
use scripting additions
current application's NSApplication's sharedApplication()'s activateIgnoringOtherApps:true
set start_ to (POSIX file "/Volumes/") as alias
POSIX path of (choose folder with prompt "Ordner für das grandMA3-Plugin wählen" default location start_)
EOF
/bin/mv "$0.part" "$0.out"
]]

-- → Auswahl; poll(Auswahl) liefert später das Ergebnis. nil, Fehler, wenn sie nicht startet
function M.choose_folder()
  local tmp = os.tmpname()
  local f, err = io.open(tmp, "wb")
  if not f then return nil, tostring(err) end
  f:write(CHOOSE)
  f:close()
  reaper.ExecProcess('/bin/sh "' .. tmp .. '"', -1)
  return { file = tmp }
end

-- → fertig?, Ordner (nil = abgebrochen)
function M.poll(choice)
  local out = read(choice.file .. ".out")
  if not out then return false end
  os.remove(choice.file .. ".out")
  os.remove(choice.file)
  local folder = out:gsub("[\r\n]+$", "")
  return true, folder ~= "" and folder or nil
end

return M
