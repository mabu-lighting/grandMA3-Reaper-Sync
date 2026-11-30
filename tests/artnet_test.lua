-- tests/artnet_test.lua: Art-Net-Timecode (ma3ts/artnet.lua) und Timecode-Rechnung (ma3ts/tc.lua)
local artnet = require("ma3ts.artnet")
local tc = require("ma3ts.tc")
local T = require("lib")
local check, eq = T.check, T.eq

local function tct(sec, id) return tc.text(sec, tc.RATE[id]) end

eq(tct(10800 + 67.937, "25"), "03:01:07:23", "25 fps")
eq(tct(3599.99, "25"), "00:59:59:24", "25 fps letzter Frame der Stunde")
eq(tct(1.5, "24"), "00:00:01:12", "24 fps")
eq(tct(1.5, "30"), "00:00:01:15", "30 fps")
eq(tct(25 * 3600, "25"), "01:00:00:00", "Überlauf nach 24 h")
-- Drop-Frame: 1 Minute Realzeit-Frames 1800 → 00:01:00;02 (Frames 0,1 übersprungen)
eq(tct(1800 * 1001 / 30000, "29.97"), "00:01:00;02", "DF: Sprung nach Minute 1")
eq(tct(1799 * 1001 / 30000, "29.97"), "00:00:59;29", "DF: letzter Frame Minute 0")
eq(tct(17982 * 1001 / 30000, "29.97"), "00:10:00;00", "DF: 10 Minuten ohne Sprung")
eq(tct(3600, "29.97"), "01:00:00;00", "DF: 1 h Realzeit = 01:00:00;00")
eq(tc.rate_for(29.97).id, "29.97", "Rate 29,97")
-- gebrochene Bildraten aus Reaper (TimeMap_curFrameRate, LTC-Item)
eq(tc.text(100, tc.rate_for(29.97)), "00:01:39;29", "29,97 aus dem Projekt: Drop-Frame")
eq(tc.rate_for(23.976).id, "24", "23,976 → 24")
eq(tc.text(1.5, tc.rate_for(23.976)), "00:00:01:12", "23,976 ohne Fehler")
eq(tc.rate_for(25).type, 1, "Art-Net-Typ EBU 25")
local p = artnet.packet(3, 1, 7, 23, tc.RATE["25"], 0)
eq(#p, 19, "Paketlänge 19")
eq(p:sub(1, 8), "Art-Net\0", "ID")
eq(p:byte(9) + p:byte(10) * 256, 0x9700, "OpCode 0x9700 little endian")
eq(p:byte(12), 14, "Protokollversion 14")
eq(p:byte(15), 23, "Frames")
eq(p:byte(18), 3, "Stunden")
eq(p:byte(19), 1, "Typ")
eq(p:byte(14), 0, "Master-Stream 0")
eq(artnet.packet(3, 1, 7, 23, tc.RATE["25"], 7):byte(14), 7, "Stream ID in Byte 13")
eq(artnet.packet(3, 1, 7, 23, tc.RATE["25"], 255):byte(14), 255, "größte Stream ID 255")
eq(artnet.stream_id(256), 255, "Stream ID über 255: auf 255 begrenzt")
eq(artnet.stream_id(-1), 0, "negative Stream ID: Master")
eq(artnet.stream_id("3"), 3, "Stream ID als Text")
eq(artnet.stream_id(2.5), 0, "keine ganze Zahl: Master")
eq(tc.rate("30", 25).id, "30", "feste Wahl schlägt Projekt")
eq(tc.rate("auto", 24).id, "24", "auto aus Projekt")
local G = { ip = "10.0.0.5", artnet = { target = "ma", broadcast = "2.255.255.255", custom = "10.0.0.9" } }
eq(artnet.target(G), "10.0.0.5", "Ziel MA-IP")
G.artnet.target = "broadcast"; eq(artnet.target(G), "2.255.255.255", "Ziel Broadcast")
G.artnet.target = "custom"; eq(artnet.target(G), "10.0.0.9", "Ziel eigene IP")

---------------------------------------------------------------- Sender
-- Globale Einstellungen wie in Reaper; Ziel ist die eigene IP (G.artnet.custom)
local function G_with(ip, more)
  local a = { enabled = true, target = "custom", custom = ip, broadcast = "2.255.255.255", scrub = true, stream = 0 }
  for k, v in pairs(more or {}) do a[k] = v end
  return { ip = "10.0.0.5", artnet = a }
end
do
  local sent = {}
  local broadcast
  local s = artnet.sender({ udp = function() return {
    settimeout = function() end, setsockname = function() end, close = function() end,
    setoption = function(_, k, v) if k == "broadcast" then broadcast = v end end,
    sendto = function(_, d, ip, port) sent[#sent + 1] = { d, ip, port }; return #d end } end })
  eq(broadcast, true, "Socket darf an Broadcast-Adressen senden")
  local r25 = tc.RATE["25"]
  local o = G_with("2.255.255.255")
  s:tick(0, 10, true, r25, o)
  s:tick(0.01, 10.01, true, r25, o)
  eq(#sent, 1, "gleiches Frame beim Abspielen: ein Paket")
  s:tick(0.05, 10.05, true, r25, o)
  eq(#sent, 2, "neues Frame: neues Paket")
  eq(sent[2][3], 6454, "Port 6454")
  eq(sent[2][2], "2.255.255.255", "an das Ziel aus den Einstellungen")
  s:tick(1.2, 10.05, true, r25, o)
  eq(#sent, 3, "Lebenszeichen nach 1 s")
  s:tick(2, 20, false, r25, o)
  eq(#sent, 4, "Stopp mit Cursor-Sprung: ein Paket")
  s:tick(2.5, 20, false, r25, o)
  eq(#sent, 4, "Stopp ohne Bewegung: nichts")
  s:tick(3, 30, false, r25, G_with("2.255.255.255", { scrub = false }))
  eq(#sent, 4, "ohne Cursor-Senden: im Stopp nichts")
  s:tick(4, 40, true, r25, G_with("2.255.255.255", { enabled = false }))
  eq(#sent, 4, "aus: nichts")
  eq(s.text, "00:00:40:00", "Anzeige läuft auch ausgeschaltet")
  s:tick(5, 50, true, r25, G_with("kein.ziel"))
  eq(s.err, "Keine gültige Ziel-IP", "ungültige IP gemeldet")

  -- im Stopp: jede Änderung der Einstellungen geht sofort raus
  local n = #sent
  s:tick(6, 60, false, r25, G_with("kein.ziel"))
  s:tick(6.1, 60, false, r25, o)
  eq(#sent, n + 1, "korrigierte IP im Stopp sofort gesendet")
  eq(s.err, nil, "Fehler danach weg")
  s:tick(6.2, 60, false, tc.RATE["30"], o)
  eq(#sent, n + 2, "andere Bildrate im Stopp sofort gesendet")
  s:tick(6.3, 60, false, tc.RATE["30"], G_with("2.255.255.255", { enabled = false }))
  s:tick(6.4, 60, false, tc.RATE["30"], o)
  eq(#sent, n + 3, "wieder eingeschaltet: sofort gesendet")
  s:tick(6.5, 60, false, tc.RATE["30"], G_with("2.255.255.255", { stream = 4 }))
  eq(#sent, n + 4, "andere Stream ID im Stopp sofort gesendet")
  eq(sent[#sent][1]:byte(14), 4, "mit der eingestellten Stream ID")
  s:tick(6.6, 60, false, tc.RATE["30"], G_with("2.255.255.255", { stream = 300 }))
  eq(sent[#sent][1]:byte(14), 255, "gespeicherte Stream ID über 255: auf 255 begrenzt gesendet")

  -- der Fehler bleibt nicht stehen
  s:tick(7, 70, true, r25, G_with("kein.ziel"))
  check(s.err ~= nil, "ungültige IP: Fehler")
  s:tick(7.1, 70, true, r25, G_with("kein.ziel", { enabled = false }))
  eq(s.err, nil, "ausgeschaltet: Fehler weg")
  s:tick(7.2, 70, true, r25, G_with("kein.ziel"))
  check(s.err ~= nil, "wieder an: Fehler wieder da")
  n = #sent
  s:tick(7.3, 70, false, r25, G_with("2.255.255.255", { scrub = false }))
  eq(#sent, n, "im Stopp ohne Cursor-Senden: nichts gesendet")
  eq(s.err, nil, "anderes Ziel: alter Fehler weg, auch ohne Senden")
end

-- ohne LuaSocket: nur die Anzeige; das Fehlen meldet net.offline (sonst stünde es zweimal in der Statuszeile)
do
  local s = artnet.sender(nil)
  s:tick(0, 10, true, tc.RATE["25"], G_with("2.255.255.255"))
  eq(s.err, nil, "kein eigener Fehler")
  eq(s.text, "00:00:10:00", "Anzeige läuft")
end
