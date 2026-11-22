-- ma3ts/net.lua
-- UDP-Client zum grandMA3-Plugin "ReaperSync" (eigener Socket, JSON-Nachrichten).
--
--   Reaper → MA: hello | list {what, from} | sync {id, i, n, d}
--   MA → Reaper: hello {show, ma, plugin} | list {what, items, next, total} | missing {id, parts} | result {...}
--                | transport {cmd = playpause|forward|back}  (aus MA-Macros)
--
-- Alles nicht-blockierend; poll() wird aus der defer-Schleife aufgerufen.

local json = require("ma3ts.json")
local auth = require("ma3ts.auth")

local M = {}

M.HEARTBEAT = 2.0     -- s zwischen hello-Paketen
M.TIMEOUT = 6.0       -- s ohne Antwort → getrennt
M.SYNC_RETRY = 2.5    -- s ohne Ergebnis → alles erneut senden
M.SYNC_TRIES = 4

-- LuaSocket suchen: eigener lib-Ordner, MA Tools MArkers, Mavriq (ReaPack)
function M.load_socket(script_dir, resource_path)
  local sep = package.config:sub(1, 1)
  local dirs = {
    script_dir .. "lib" .. sep,
    resource_path .. "/Scripts/MArkers/v7/requirements/",
    resource_path .. "/Scripts/Mavriq ReaScript Repository/Various/Mavriq-Lua-Sockets/",
  }
  for _, d in ipairs(dirs) do
    package.path = package.path .. ";" .. d .. "?.lua"
    package.cpath = package.cpath .. ";" .. d .. "?.so;" .. d .. "?.dll"
  end
  local ok, socket = pcall(require, "socket")
  if not ok then ok, socket = pcall(require, "socket.core") end
  if ok and type(socket) == "table" and socket.udp then return socket end
  return nil
end

-- key: gemeinsamer Schlüssel mit dem MA-Plugin ("" = ohne Schlüssel)
function M.new(socket, clock, key)
  local c = {
    socket = socket, clock = clock,
    ip = "127.0.0.1", port = 9300,
    connected = false, info = nil,           -- info = {show=, ma=, plugin=}
    last_rx = -1, last_hello = -1,
    lists = { seq = {}, tc = {} },            -- [no] = name
    owners = { seq = {}, tc = {} },           -- [no] = {id=, project=} (Projekt, dem das Objekt gehört)
    list_state = {},                          -- what → {from=, asked=, done=}
    sync = nil,                               -- laufender Sync
    lists_at = -1,                            -- Zeitpunkt des letzten Neuladens der Listen
    on_result = nil,                          -- function(result)
    log = {},
    auth = auth.new(key or "", tostring(clock())),
    peer_sid = nil,                           -- Sitzung des MA-Plugins (aus dessen hello)
    auth_problem = nil,                       -- Text, wenn der Schlüssel nicht passt
  }
  -- IPv4 erzwingen: LuaSocket 3 bindet "*" sonst als IPv6 und kann dann nicht an 192.168.x.x senden
  c.udp = (socket.udp4 or socket.udp)()
  c.udp:settimeout(0)
  c.udp:setsockname("0.0.0.0", 0)
  return setmetatable(c, { __index = M })
end

function M:note(fmt, ...)
  self.log[#self.log + 1] = string.format(fmt, ...)
  if #self.log > 50 then table.remove(self.log, 1) end
end

function M:set_target(ip, port)
  if ip ~= self.ip or port ~= self.port then
    self.ip, self.port = ip, port
    self.connected, self.info, self.last_rx = false, nil, -1
    self.lists = { seq = {}, tc = {} }
    self.owners = { seq = {}, tc = {} }
    self.list_state = {}
    self.last_hello = -1
  end
end

-- Schlüssel ändern: neue Sitzung, Verbindung neu aufbauen
function M:set_key(key)
  key = key or ""
  if key == self.auth.key then return end
  self.auth = auth.new(key, tostring(self.clock()))
  self.connected, self.info, self.peer_sid, self.auth_problem, self.last_rx = false, nil, nil, nil, -1
  self.last_hello = -1
end

function M:send(msg)
  local ok, err = self.udp:sendto(auth.pack(self.auth, json, msg, self.peer_sid), self.ip, self.port)
  if not ok then self:note("Sendefehler: %s", tostring(err)) end
  return ok
end

function M:refresh_lists()
  self.lists_at = self.clock()
  self.lists = { seq = {}, tc = {} }
  self.owners = { seq = {}, tc = {} }
  self.list_state = {}
end

local function request_list(self, what, from)
  self.list_state[what] = { from = from, asked = self.clock(), done = false }
  self:send({ t = "list", what = what, from = from })
end

function M:handle(msg, from_ip, from_port)
  local t = msg.t
  if t == "transport" then
    -- nur vom eingetragenen MA-Plugin annehmen (Absender = MA-IP und MA-Port)
    local from_ma = from_port == self.port and (from_ip == self.ip or self.ip == "127.0.0.1" and from_ip == "127.0.0.1")
    if from_ma and self.on_transport then self.on_transport(msg.cmd, from_ip) end
    return
  end
  if t == "hello" then
    local first = not self.connected
    self.info = { show = msg.show, ma = msg.ma, plugin = msg.plugin, v = msg.v }
    self.connected = true
    if first then
      self:note("Verbunden mit %s (MA %s)", tostring(msg.show), tostring(msg.ma))
      self:refresh_lists()
    end
  elseif t == "list" then
    local what = msg.what
    if what ~= "seq" and what ~= "tc" then return end
    for _, it in ipairs(msg.items or {}) do
      self.lists[what][it[1]] = it[2]
      self.owners[what][it[1]] = it[3] and { id = it[3], project = it[4] } or nil
    end
    if msg.next then request_list(self, what, msg.next)
    else self.list_state[what] = { done = true } end
  elseif t == "missing" and self.sync and msg.id == self.sync.id then
    for _, i in ipairs(msg.parts or {}) do self:send_part(i) end
  elseif t == "result_part" and self.sync and msg.id == self.sync.id then
    -- große Antwort in Teilen: sammeln, dann wie ein normales Ergebnis behandeln
    local s = self.sync
    local n, i = tonumber(msg.n), tonumber(msg.i)
    if not n or not i or i < 1 or i > n or n > 500 or type(msg.d) ~= "string" then return end
    if not s.rparts or s.rparts.n ~= n then s.rparts = { n = n, got = 0 } end
    if not s.rparts[i] then s.rparts[i] = msg.d; s.rparts.got = s.rparts.got + 1 end
    if s.rparts.got == n then
      local ok, res = pcall(json.decode, table.concat(s.rparts, "", 1, n))
      s.rparts = nil
      if ok and type(res) == "table" and res.t == "result" then self:handle(res, from_ip, from_port) end
    end
  elseif t == "result" and self.sync and msg.id == self.sync.id then
    local s = self.sync
    self.sync = nil
    msg.duration = self.clock() - s.started
    if self.on_result then self.on_result(msg) end
  end
end

function M:send_part(i)
  local s = self.sync
  self:send({ t = "sync", id = s.id, i = i, n = #s.parts, d = s.parts[i] })
end

-- split(text, encode): teilt das Dokument so, dass jedes Paket unter der UDP-Grenze bleibt (core.split_for_udp)
function M:start_sync(doc, split)
  local id = string.format("%08x", math.random(0, 0x7fffffff))
  local text = json.encode(doc)
  local parts = split(text, function(p, i, n)
    return auth.pack(self.auth, json, { t = "sync", id = id, i = i, n = n, d = p }, self.peer_sid, true)
  end)
  self.sync = { id = id, parts = parts, started = self.clock(), sent = self.clock(), tries = 1, bytes = #text }
  for i = 1, #self.sync.parts do self:send_part(i) end
  return id, #self.sync.parts, #text
end

function M:poll()
  local now = self.clock()
  -- empfangen
  for _ = 1, 200 do
    local data, from_ip, from_port = self.udp:receivefrom(65535) -- ohne Größe liest LuaSocket nur 8192 Bytes
    if not data then break end
    local msg, why, hint = auth.unpack(self.auth, json, data)
    if msg and msg.t == "auth" then
      -- Hinweis des Plugins ohne Schlüssel (nur Anzeige)
      self.auth_problem = msg.reason == "bad_key" and "Schlüssel passt nicht zu MA" or "MA verlangt einen Schlüssel"
    elseif msg then
      -- mit Schlüssel: nur Pakete, die für diese Sitzung signiert sind
      if self.auth.key == "" or msg.p == self.auth.sid then
        self.last_rx = now
        self.auth_problem = nil
        if msg.t == "hello" and type(msg.s) == "string" then self.peer_sid = msg.s end
        self:handle(msg, from_ip, from_port)
      end
    elseif why == "auth" and hint then
      self.auth_problem = hint.reason == "bad_key" and "Schlüssel passt nicht zu MA" or "MA verlangt einen Schlüssel"
    elseif why == "unsigned" and hint and hint.t == "hello" then
      self.auth_problem = "MA hat keinen Schlüssel"
    end
  end
  -- Heartbeat / Verbindungsstatus
  if now - self.last_hello >= M.HEARTBEAT then
    self.last_hello = now
    self:send({ t = "hello", v = 4 })
  end
  if self.connected and now - self.last_rx > M.TIMEOUT then
    self.connected = false
    self:note("Verbindung zu MA verloren")
  end
  -- Listen nachladen (seitenweise)
  if self.connected then
    for _, what in ipairs({ "tc", "seq" }) do
      local st = self.list_state[what]
      if not st then request_list(self, what, 0)
      elseif not st.done and now - st.asked > 1.5 then request_list(self, what, st.from) end
    end
  end
  -- laufender Sync: ohne Ergebnis erneut senden
  local s = self.sync
  if s and now - s.sent > M.SYNC_RETRY then
    if s.tries >= M.SYNC_TRIES then
      self.sync = nil
      if self.on_result then self.on_result({ ok = false, msg = "Keine Antwort von MA (Plugin gestartet?)" }) end
    else
      s.tries, s.sent = s.tries + 1, now
      for i = 1, #s.parts do self:send_part(i) end
    end
  end
end

function M:close()
  if self.udp then self.udp:close(); self.udp = nil end
end

return M
