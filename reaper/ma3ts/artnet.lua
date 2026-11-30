-- ma3ts/artnet.lua
-- Art-Net Timecode (OpTimeCode 0x9700): Ziel, Paket und Sender. Timecode-Rechnung: ma3ts/tc.lua.

local tc = require("ma3ts.tc")

local M = {}

M.PORT = 6454

-- Stream ID (Art-Net 4, Revision DK: Byte 13, früher Filler2): trennt mehrere Timecode-Streams, 0 = Master.
-- grandMA3 (ab 2.4) ordnet je Eingangszeile eine Stream ID einem Timecode-Slot zu und verwirft andere Streams.
M.STREAM_MAX = 255

-- Eingabe → gültige Stream ID: ganze Zahl, auf 0 bis STREAM_MAX begrenzt; keine ganze Zahl → 0 (Master)
function M.stream_id(v)
  v = math.tointeger(tonumber(v))
  if not v then return 0 end
  return math.max(0, math.min(M.STREAM_MAX, v))
end

-- ArtTimeCode-Paket (19 Bytes); stream = gültige Stream ID (stream_id)
function M.packet(h, m, s, f, rate, stream)
  return "Art-Net\0" .. string.char(0x00, 0x97, 0, 14, 0, stream, f, s, m, h, rate.type)
end

-- Ziel-IP aus den globalen Einstellungen: MA-IP, Broadcast oder eigene IP
function M.target(G)
  local a = G.artnet
  if a.target == "broadcast" then return a.broadcast end
  if a.target == "custom" then return a.custom end
  return G.ip
end

local function valid_ipv4(ip) return type(ip) == "string" and ip:match("^%d+%.%d+%.%d+%.%d+$") ~= nil end

local Sender = {}
Sender.__index = Sender

-- socket = LuaSocket oder nil: dann wird nur die Anzeige berechnet. Das Fehlen meldet net.offline, nicht der Sender.
function M.sender(socket)
  local sock
  if socket then
    sock = (socket.udp4 or socket.udp)()
    sock:settimeout(0)
    sock:setoption("broadcast", true)
    sock:setsockname("0.0.0.0", 0)
  end
  return setmetatable({ sock = sock, text = "--:--:--:--", err = nil, last_key = nil, last_cfg = nil, last_send = 0 }, Sender)
end

function Sender:close()
  if self.sock then self.sock:close(); self.sock = nil end
end

-- Jeden Frame aufrufen; G = globale Einstellungen (G.artnet: enabled, scrub, stream; Ziel: target).
-- Gesendet wird, sobald sich etwas ändert (Frame, Ziel, Bildrate, Einstellung): beim Abspielen zusätzlich jede
-- Sekunde ein Lebenszeichen, im Stopp nur mit scrub.
-- err = Fehler beim letzten Senden; weg, sobald Art-Net aus ist oder sich Ziel oder Einstellung ändern.
function Sender:tick(now, sec, playing, rate, G)
  local a = G.artnet
  local h, m, s, f = tc.to_tc(sec, rate)
  self.text = tc.format(h, m, s, f, rate.drop)
  if not a.enabled then self.last_key, self.last_cfg, self.err = nil, nil, nil; return end
  if sec < 0 or not self.sock then self.last_key = nil; return end
  local ip, stream = M.target(G), M.stream_id(a.stream)
  local cfg = table.concat({ tostring(ip), rate.id, tostring(a.scrub), stream }, "|")
  if cfg ~= self.last_cfg then self.err, self.last_cfg = nil, cfg end
  local key = self.text .. "|" .. cfg
  local fresh = key ~= self.last_key
  self.last_key = key
  local send
  if playing then send = fresh or now - self.last_send > 1.0 else send = a.scrub and fresh end
  if not send then return end
  if not valid_ipv4(ip) then self.err = "Keine gültige Ziel-IP"; return end
  local ok, e = self.sock:sendto(M.packet(h, m, s, f, rate, stream), ip, M.PORT)
  if ok then self.err, self.last_send = nil, now else self.err = tostring(e) end
end

return M
