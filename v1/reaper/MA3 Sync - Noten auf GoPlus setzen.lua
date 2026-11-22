-- Markierte Noten auf Go+ setzen (Velocity = Mitte der Go+-Zone)
local dir = debug.getinfo(1, "S").source:match("^@(.*[/\\])") or ""
dofile(dir .. "ma3sync_setvel.lua")("Go+")
