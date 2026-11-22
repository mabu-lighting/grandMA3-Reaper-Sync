-- Markierte Noten auf Top setzen (Velocity = Mitte der Top-Zone)
local dir = debug.getinfo(1, "S").source:match("^@(.*[/\\])") or ""
dofile(dir .. "ma3sync_setvel.lua")("Top")
