-- Markierte Noten auf Flash setzen (Velocity = Mitte der Flash-Zone)
local dir = debug.getinfo(1, "S").source:match("^@(.*[/\\])") or ""
dofile(dir .. "ma3sync_setvel.lua")("Flash")
