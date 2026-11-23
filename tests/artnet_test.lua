-- tests/artnet_test.lua: Art-Net-Timecode (ma3ts/artnet.lua)
local artnet = require("ma3ts.artnet")
local T = require("lib")
local check, eq = T.check, T.eq

local function tc(sec, id) return artnet.text(sec, artnet.RATE[id]) end

eq(tc(10800 + 67.937, "25"), "03:01:07:23", "25 fps")
eq(tc(3599.99, "25"), "00:59:59:24", "25 fps letzter Frame der Stunde")
eq(tc(1.5, "24"), "00:00:01:12", "24 fps")
eq(tc(1.5, "30"), "00:00:01:15", "30 fps")
eq(tc(25 * 3600, "25"), "01:00:00:00", "Überlauf nach 24 h")
-- Drop-Frame: 1 Minute Realzeit-Frames 1800 → 00:01:00;02 (Frames 0,1 übersprungen)
eq(tc(1800 * 1001 / 30000, "29.97"), "00:01:00;02", "DF: Sprung nach Minute 1")
eq(tc(1799 * 1001 / 30000, "29.97"), "00:00:59;29", "DF: letzter Frame Minute 0")
eq(tc(17982 * 1001 / 30000, "29.97"), "00:10:00;00", "DF: 10 Minuten ohne Sprung")
eq(tc(3600, "29.97"), "01:00:00;00", "DF: 1 h Realzeit = 01:00:00;00")
eq(artnet.rate_for(29.97).id, "29.97", "Rate 29,97")
-- gebrochene Bildraten aus Reaper (TimeMap_curFrameRate, LTC-Item)
eq(artnet.text(100, artnet.rate_for(29.97)), "00:01:39;29", "29,97 aus dem Projekt: Drop-Frame")
eq(artnet.rate_for(23.976).id, "24", "23,976 → 24")
eq(artnet.text(1.5, artnet.rate_for(23.976)), "00:00:01:12", "23,976 ohne Fehler")
eq(artnet.rate_for(25).type, 1, "Art-Net-Typ EBU 25")
local p = artnet.packet(3, 1, 7, 23, artnet.RATE["25"])
eq(#p, 19, "Paketlänge 19")
eq(p:sub(1, 8), "Art-Net\0", "ID")
eq(p:byte(9) + p:byte(10) * 256, 0x9700, "OpCode 0x9700 little endian")
eq(p:byte(12), 14, "Protokollversion 14")
eq(p:byte(15), 23, "Frames")
eq(p:byte(18), 3, "Stunden")
eq(p:byte(19), 1, "Typ")
eq(p:byte(14), 0, "ohne Stream ID: Master-Stream 0")
eq(artnet.packet(3, 1, 7, 23, artnet.RATE["25"], 7):byte(14), 7, "Stream ID in Byte 13")
eq(artnet.packet(3, 1, 7, 23, artnet.RATE["25"], 255):byte(14), 255, "größte Stream ID 255")
eq(artnet.stream_id(256), 0, "Stream ID über 255: Master")
eq(artnet.stream_id(-1), 0, "negative Stream ID: Master")
eq(artnet.stream_id("3"), 3, "Stream ID als Text")
eq(artnet.stream_id(2.5), 0, "keine ganze Zahl: Master")
eq(artnet.rate("30", 25).id, "30", "feste Wahl schlägt Projekt")
eq(artnet.rate("auto", 24).id, "24", "auto aus Projekt")

---------------------------------------------------------------- Sender
do
  local sent = {}
  local broadcast
  local s = artnet.sender({ udp = function() return {
    settimeout = function() end, setsockname = function() end, close = function() end,
    setoption = function(_, k, v) if k == "broadcast" then broadcast = v end end,
    sendto = function(_, d, ip, port) sent[#sent + 1] = { d, ip, port }; return #d end } end })
  eq(broadcast, true, "Socket darf an Broadcast-Adressen senden")
  local r25 = artnet.RATE["25"]
  local o = { enabled = true, ip = "2.255.255.255", scrub = true }
  s:tick(0, 10, true, r25, o)
  s:tick(0.01, 10.01, true, r25, o)
  eq(#sent, 1, "gleiches Frame beim Abspielen: ein Paket")
  s:tick(0.05, 10.05, true, r25, o)
  eq(#sent, 2, "neues Frame: neues Paket")
  eq(sent[2][3], 6454, "Port 6454")
  s:tick(1.2, 10.05, true, r25, o)
  eq(#sent, 3, "Lebenszeichen nach 1 s")
  s:tick(2, 20, false, r25, o)
  eq(#sent, 4, "Stopp mit Cursor-Sprung: ein Paket")
  s:tick(2.5, 20, false, r25, o)
  eq(#sent, 4, "Stopp ohne Bewegung: nichts")
  s:tick(3, 30, false, r25, { enabled = true, ip = "2.255.255.255", scrub = false })
  eq(#sent, 4, "ohne Cursor-Senden: im Stopp nichts")
  s:tick(4, 40, true, r25, { enabled = false, ip = "2.255.255.255" })
  eq(#sent, 4, "aus: nichts")
  eq(s.text, "00:00:40:00", "Anzeige läuft auch ausgeschaltet")
  s:tick(5, 50, true, r25, { enabled = true, ip = "kein.ziel" })
  eq(s.err, "Keine gültige Ziel-IP", "ungültige IP gemeldet")

  -- im Stopp: jede Änderung der Einstellungen geht sofort raus
  local n = #sent
  s:tick(6, 60, false, r25, { enabled = true, ip = "kein.ziel", scrub = true })
  s:tick(6.1, 60, false, r25, o)
  eq(#sent, n + 1, "korrigierte IP im Stopp sofort gesendet")
  eq(s.err, nil, "Fehler danach weg")
  s:tick(6.2, 60, false, artnet.RATE["30"], o)
  eq(#sent, n + 2, "andere Bildrate im Stopp sofort gesendet")
  s:tick(6.3, 60, false, artnet.RATE["30"], { enabled = false, ip = o.ip, scrub = true })
  s:tick(6.4, 60, false, artnet.RATE["30"], o)
  eq(#sent, n + 3, "wieder eingeschaltet: sofort gesendet")
  s:tick(6.5, 60, false, artnet.RATE["30"], { enabled = true, ip = o.ip, scrub = true, stream = 4 })
  eq(#sent, n + 4, "andere Stream ID im Stopp sofort gesendet")
  eq(sent[#sent][1]:byte(14), 4, "mit der eingestellten Stream ID")
end
