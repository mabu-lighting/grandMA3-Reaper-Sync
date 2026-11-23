-- lua tools/embed_shared.lua [--check]   (aus dem Projektordner)
-- Schreibt reaper/ma3ts/protocol.lua unverändert in den Abschnitt "ma3ts/protocol.lua" von grandma3/ReaperSync.lua.
-- --check schreibt nichts und endet mit Fehler, wenn die Kopie veraltet ist.
-- Das MA-Plugin muss eine einzige Datei bleiben; so gibt es das Protokoll trotzdem nur einmal.
local function read(p) local f = assert(io.open(p)); local s = f:read("a"); f:close(); return s end
local plugin, src = read("grandma3/ReaperSync.lua"), read("reaper/ma3ts/protocol.lua")
local head = "local PROTOCOL = (function()\n"
local tail = "end)()\n-- END ma3ts/protocol.lua"
local a = assert(plugin:find(head, 1, true), "Anfang des Abschnitts fehlt")
local b = assert(plugin:find(tail, a, true), "Ende des Abschnitts fehlt")
local out = plugin:sub(1, a + #head - 1) .. src .. plugin:sub(b)
if arg[1] == "--check" then
  if out ~= plugin then io.stderr:write("grandma3/ReaperSync.lua: Kopie von protocol.lua veraltet (lua tools/embed_shared.lua)\n"); os.exit(1) end
elseif out ~= plugin then
  local f = assert(io.open("grandma3/ReaperSync.lua", "w")); f:write(out); f:close()
  print("grandma3/ReaperSync.lua aktualisiert")
else
  print("grandma3/ReaperSync.lua ist aktuell")
end
