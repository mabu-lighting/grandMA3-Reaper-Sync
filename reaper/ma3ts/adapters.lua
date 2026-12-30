-- ma3ts/adapters.lua
-- Netzwerkadapter dieses Macs für Art-Net Timecode als Broadcast: Die Wahl des Adapters legt die Broadcast-Adresse fest.
-- LuaSocket kennt keine Adapter, darum lesen wir ifconfig (Adressen) und networksetup (Namen wie in den
-- Systemeinstellungen). Beide laufen nur, wenn die Liste gebraucht wird: jeder Aufruf hält die Oberfläche kurz an.

local M = {}
M.__index = M

M.RETRY = 3.0 -- s: so oft neu lesen, solange der gewählte Adapter fehlt oder das Senden scheitert

-- Broadcast-Adresse des Art-Net-Netzes 2.x.x.x: Vorgabe bis Version 4.10, als die Adresse von Hand eingetragen wurde
local ARTNET_BROADCAST = "2.255.255.255"

-- Ausgabe von networksetup -listnetworkserviceorder → { {dev=, name=}, ... } in der Reihenfolge der Systemeinstellungen
local function parse_services(text)
  local out, name = {}, nil
  for line in tostring(text or ""):gmatch("[^\r\n]+") do
    local dev = line:match("^%(Hardware Port:.*Device:%s*(%S+)%)%s*$")
    if dev then
      if name then out[#out + 1] = { dev = dev, name = name } end
      name = nil
    else
      name = line:match("^%([%d%*]+%)%s*(.-)%s*$") or name
    end
  end
  return out
end

-- → { {dev="en5", name="USB LAN", ip=, broadcast=}, ... }: jede IPv4-Adresse eines Adapters, der Broadcast kann.
-- Ohne Namen (z. B. virtuelle Maschinen) steht der Gerätename da; diese kommen zuletzt.
function M.parse(ifconfig, services)
  local order, names = {}, {}
  for i, s in ipairs(parse_services(services)) do order[s.dev], names[s.dev] = order[s.dev] or i, names[s.dev] or s.name end
  local out, dev = {}, nil
  for line in tostring(ifconfig or ""):gmatch("[^\r\n]+") do
    dev = line:match("^(%S+): flags") or dev
    local ip, bc = line:match("^%s+inet (%d+%.%d+%.%d+%.%d+) .*broadcast (%d+%.%d+%.%d+%.%d+)")
    if dev and ip then out[#out + 1] = { dev = dev, name = names[dev] or dev, ip = ip, broadcast = bc, pos = #out } end
  end
  table.sort(out, function(a, b)
    local x, y = order[a.dev] or math.huge, order[b.dev] or math.huge
    if x ~= y then return x < y end
    return a.pos < b.pos
  end)
  return out
end

-- Adapter zu den Art-Net-Einstellungen a: der gewählte (dieselbe Adresse, sonst dasselbe Gerät mit neuer Adresse).
-- Noch keiner gewählt: der Adapter mit der bisherigen Broadcast-Adresse, sonst der einzige.
function M.pick(list, a)
  if a.adapter then
    local same_dev
    for _, e in ipairs(list) do
      if e.dev == a.adapter then
        if e.ip == a.adapter_ip then return e end
        same_dev = same_dev or e
      end
    end
    return same_dev
  end
  for _, e in ipairs(list) do if e.broadcast == (a.broadcast or ARTNET_BROADCAST) then return e end end
  return #list == 1 and list[1] or nil
end

-- Wahl in den Einstellungen merken; adapter_name nennt den Adapter auch, wenn er gerade fehlt
function M.choose(a, e) a.adapter, a.adapter_ip, a.adapter_name = e.dev, e.ip, e.name end

---------------------------------------------------------------------------
-- Liste mit Zwischenspeicher
---------------------------------------------------------------------------

-- run(Befehl) → Ausgabe als Text
function M.new(run) return setmetatable({ run = run, list = {}, at = nil }, M) end

-- Befehl über REAPER; die erste Zeile der Antwort ist der Exit-Code
function M.reaper_run(cmd)
  local out = reaper.ExecProcess(cmd, 2000)
  return out and out:match("^%-?%d+\r?\n(.*)$") or ""
end

function M:refresh(now)
  self.at = now
  self.list = M.parse(self.run("/sbin/ifconfig"), self.run("/usr/sbin/networksetup -listnetworkserviceorder"))
end

-- Jeden Frame, in dem die Liste gebraucht wird; failing = der Adapter fehlt oder das Senden scheitert
function M:tick(now, failing)
  if not self.at or (failing and now - self.at >= M.RETRY) then self:refresh(now) end
end

return M
