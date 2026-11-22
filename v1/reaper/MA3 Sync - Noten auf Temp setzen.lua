-- Markierte Noten auf Temp setzen (Velocity = Mitte der Temp-Zone)
local dir = debug.getinfo(1, "S").source:match("^@(.*[/\\])") or ""
dofile(dir .. "ma3sync_setvel.lua")("Temp")
