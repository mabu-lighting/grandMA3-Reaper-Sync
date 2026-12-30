-- ma3ts/artnet.lua
-- Art-Net Timecode (OpTimeCode 0x9700): Ziel, Paket und Sender. Timecode-Rechnung: ma3ts/tc.lua.

local tc = require("ma3ts.tc")
local adapters = require("ma3ts.adapters")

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

local ANY = "0.0.0.0"

local function valid_ipv4(ip) return type(ip) == "string" and ip:match("^%d+%.%d+%.%d+%.%d+$") ~= nil end

-- Ziel aus den globalen Einstellungen: MA-IP, Broadcast über einen Netzwerkadapter oder eigene IP.
-- list = Netzwerkadapter (ma3ts/adapters.lua). → {ip=, bind= eigene Adresse, adapter= Eintrag|nil} oder nil, Fehler
function M.target(G, list)
  local a = G.artnet
  if a.target == "broadcast" then
    local e = adapters.pick(list, a)
    if e then return { ip = e.broadcast, bind = e.ip, adapter = e } end
    if a.adapter then return nil, string.format("Netzwerkadapter „%s“ nicht verbunden", a.adapter_name or a.adapter) end
    return nil, #list == 0 and "Kein Netzwerkadapter verbunden" or "Netzwerkadapter wählen (Einstellungen)"
  end
  local ip = a.target == "custom" and a.custom or G.ip
  if not valid_ipv4(ip) then return nil, "Keine gültige Ziel-IP" end
  return { ip = ip, bind = ANY }
end

local Sender = {}
Sender.__index = Sender

-- socket = LuaSocket oder nil: dann wird nur die Anzeige berechnet. Das Fehlen meldet net.offline, nicht der Sender.
-- Felder für die Oberfläche: text = laufende Zeit, dest = Ziel (target) solange eingeschaltet, err = Fehler
function M.sender(socket)
  return setmetatable({ socket = socket, sock = nil, bind = nil, text = "--:--:--:--", dest = nil, err = nil,
    last_key = nil, last_cfg = nil, last_send = 0 }, Sender)
end

function Sender:close()
  if self.sock then self.sock:close() end
  self.sock, self.bind = nil, nil
end

-- Socket mit der eigenen Adresse bind: Bei Broadcast geht das Paket damit über den gewählten Adapter hinaus, auch wenn
-- zwei Adapter im selben Netz sind. true oder nil, Fehler
local function open(self, bind)
  if self.sock and self.bind == bind then return true end
  self:close()
  local sock = (self.socket.udp4 or self.socket.udp)()
  sock:settimeout(0)
  sock:setoption("broadcast", true)
  local ok, e = sock:setsockname(bind, 0)
  if not ok then sock:close(); return nil, tostring(e) end
  self.sock, self.bind = sock, bind
  return true
end

-- Jeden Frame aufrufen; G = globale Einstellungen (G.artnet: enabled, scrub, stream; Ziel: target), list = Netzwerkadapter.
-- Gesendet wird, sobald sich etwas ändert (Frame, Ziel, Bildrate, Einstellung): beim Abspielen zusätzlich jede
-- Sekunde ein Lebenszeichen, im Stopp nur mit scrub.
-- err = Fehler beim letzten Senden; weg, sobald Art-Net aus ist oder sich Ziel oder Einstellung ändern. Ein Fehler im
-- Ziel selbst (kein Adapter, ungültige IP) steht sofort da, auch ohne Senden.
function Sender:tick(now, sec, playing, rate, G, list)
  local a = G.artnet
  local h, m, s, f = tc.to_tc(sec, rate)
  self.text = tc.format(h, m, s, f, rate.drop)
  if not a.enabled then self.last_key, self.last_cfg, self.err, self.dest = nil, nil, nil, nil; return end
  local dest, problem = M.target(G, list)
  self.dest = dest
  if not self.socket then self.last_key = nil; return end
  if not dest then self.err, self.last_key, self.last_cfg = problem, nil, nil; return end
  if sec < 0 then self.last_key = nil; return end
  local stream = M.stream_id(a.stream)
  local cfg = table.concat({ dest.ip, dest.bind, rate.id, tostring(a.scrub), stream }, "|")
  if cfg ~= self.last_cfg then self.err, self.last_cfg = nil, cfg end
  local key = self.text .. "|" .. cfg
  local fresh = key ~= self.last_key
  self.last_key = key
  local send
  if playing then send = fresh or now - self.last_send > 1.0 else send = a.scrub and fresh end
  if not send then return end
  local ok, e = open(self, dest.bind)
  if ok then ok, e = self.sock:sendto(M.packet(h, m, s, f, rate, stream), dest.ip, M.PORT) end
  if ok then self.err, self.last_send = nil, now; return end
  -- im nächsten Frame mit neuem Socket noch einmal: die eigene Adresse kann sich geändert haben
  self.err, self.last_key = tostring(e), nil
  self:close()
end

return M
