-- lua tools/embed_shared.lua [--check]   (aus dem Projektordner)
-- Schreibt in grandma3/ReaperSync.lua:
--   * reaper/ma3ts/protocol.lua unverändert in den Abschnitt "ma3ts/protocol.lua",
--   * die Version aus dem Kopf von reaper/MA3_TimecodeSync.lua ("-- @version") nach local VERSION.
-- Das MA-Plugin muss eine einzige Datei bleiben; so gibt es Protokoll und Version trotzdem nur einmal.
-- --check schreibt nichts und endet mit Fehler, wenn das Plugin veraltet ist.
local function read(p) local f = assert(io.open(p)); local s = f:read("a"); f:close(); return s end
local plugin, src = read("grandma3/ReaperSync.lua"), read("reaper/ma3ts/protocol.lua")
local version = assert(read("reaper/MA3_TimecodeSync.lua"):match("%-%- @version%s+(%S+)"), "@version fehlt im Script")
local head = "local PROTOCOL = (function()\n"
local tail = "end)()\n-- END ma3ts/protocol.lua"
local a = assert(plugin:find(head, 1, true), "Anfang des Abschnitts fehlt")
local b = assert(plugin:find(tail, a, true), "Ende des Abschnitts fehlt")
local out = plugin:sub(1, a + #head - 1) .. src .. plugin:sub(b)
local n
out, n = out:gsub('\nlocal VERSION = "[^"]*"\n', '\nlocal VERSION = "' .. version .. '"\n', 1)
assert(n == 1, "local VERSION fehlt im Plugin")
if arg[1] == "--check" then
  if out ~= plugin then io.stderr:write("grandma3/ReaperSync.lua veraltet (lua tools/embed_shared.lua)\n"); os.exit(1) end
elseif out ~= plugin then
  local f = assert(io.open("grandma3/ReaperSync.lua", "w")); f:write(out); f:close()
  print("grandma3/ReaperSync.lua aktualisiert")
else
  print("grandma3/ReaperSync.lua ist aktuell")
end
