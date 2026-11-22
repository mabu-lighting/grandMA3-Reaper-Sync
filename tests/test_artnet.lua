-- lua tests/test_artnet.lua
package.path = "reaper/?.lua;" .. package.path
local A = require("ma3ts.artnet")
local passed, failed = 0, 0
local function eq(a, b, msg) if a == b then passed = passed + 1 else failed = failed + 1; print(string.format("FAIL: %s (erwartet %s, bekommen %s)", msg, tostring(b), tostring(a))) end end
local function tc(sec, id) local r = A.RATE[id]; return A.format(A.to_tc(sec, r)) end

eq(tc(10800 + 67.937, "25"), "03:01:07:23", "25 fps")
eq(tc(3599.99, "25"), "00:59:59:24", "25 fps letzter Frame der Stunde")
eq(tc(1.5, "24"), "00:00:01:12", "24 fps")
eq(tc(1.5, "30"), "00:00:01:15", "30 fps")
eq(tc(25 * 3600, "25"), "01:00:00:00", "Überlauf nach 24 h")
-- Drop-Frame: 1 Minute Realzeit-Frames 1800 → 00:01:00;02 (Frames 0,1 übersprungen)
eq(tc(1800 * 1001 / 30000, "29.97"), "00:01:00:02", "DF: Sprung nach Minute 1")
eq(tc(1799 * 1001 / 30000, "29.97"), "00:00:59:29", "DF: letzter Frame Minute 0")
eq(tc(17982 * 1001 / 30000, "29.97"), "00:10:00:00", "DF: 10 Minuten ohne Sprung")
eq(tc(3600, "29.97"), "01:00:00:00", "DF: 1 h Realzeit = 01:00:00;00")
eq(A.rate_for(29.97).id, "29.97", "Rate 29,97")
eq(A.rate_for(25).type, 1, "Art-Net-Typ EBU 25")
local p = A.packet(3, 1, 7, 23, A.RATE["25"])
eq(#p, 19, "Paketlänge 19")
eq(p:sub(1, 8), "Art-Net\0", "ID")
eq(p:byte(9) + p:byte(10) * 256, 0x9700, "OpCode 0x9700 little endian")
eq(p:byte(12), 14, "Protokollversion 14")
eq(p:byte(15), 23, "Frames")
eq(p:byte(18), 3, "Stunden")
eq(p:byte(19), 1, "Typ")
print(string.format("%d Checks bestanden, %d fehlgeschlagen", passed, failed))
os.exit(failed == 0 and 0 or 1)
