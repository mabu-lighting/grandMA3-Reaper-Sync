-- ma3ts/net.lua
-- UDP-Client zum grandMA3-Plugin "ReaperSync". Nachrichten und Schlüssel: ma3ts/protocol.lua.
--
--   Reaper → MA: hello | list {what, from} | sync {id, doc} | times {id, seq} | Teile
--   MA → Reaper: hello {v, show, ma, plugin} | list {what, from, items, next} | missing {id, parts}
--                | result {id, ok, msg, times, ...} | times {id, seq, cues} | transport {cmd} | auth {reason} | Teile
--
-- Nicht blockierend: poll() läuft in der defer-Schleife.

local json = require("ma3ts.json")
local protocol = require("ma3ts.protocol")

local M = {}

M.HEARTBEAT = 2.0
M.TIMEOUT = 6.0
M.SYNC_RETRY = 2.5
M.SYNC_TRIES = 4
M.LIST_RETRY = 1.5
M.LIST_REFRESH = 30 -- s: nach einem Sync die Listen spätestens dann neu laden, auch ohne gemeldete Änderung
M.TIMES_EVERY = 2.0 -- s: Cue-Zeiten der Main-Sequenz abfragen (eine Änderung in MA meldet sonst niemand)

M.LISTS = { "tc", "seq" }

-- LuaSocket suchen: lib/ neben dem Script (Installer), MA Tools MArkers, ReaPack "Mavriq Lua Sockets"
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

local function empty_lists()
  local l = {}
  for _, what in ipairs(M.LISTS) do l[what] = {} end
  return l
end

local AUTH_TEXT = {
  [protocol.AUTH_REASON.bad_mac] = "Schlüssel passt nicht zu MA",
  [protocol.AUTH_REASON.unsigned] = "MA verlangt einen Schlüssel",
}
local function auth_text(reason) return AUTH_TEXT[reason] or AUTH_TEXT[protocol.AUTH_REASON.unsigned] end

function M.new(socket, clock)
  local c = setmetatable({
    clock = clock,
    ip = "127.0.0.1", port = 9300,
    connected = false,
    info = nil,             -- {show, ma, plugin}
    problem = nil,          -- Text, wenn keine Verbindung möglich ist (Schlüssel, Version, Senden)
    last_rx = -1, last_hello = -1,
    lists = empty_lists(),  -- [what][no] = {name=, owner={id, project}|nil}
    list_state = {},        -- what → {from, asked, done}
    lists_at = -1,
    sync = nil,             -- laufender Sync: {id, parts, started, sent, tries}
    times_seq = nil, times_req = nil, times_at = -1, -- Abfrage der Cue-Zeiten (watch_times)
    on_result = nil, on_transport = nil, on_times = nil,
    auth = protocol.session("", tostring(clock())),
    peer_sid = nil,
    inbox = protocol.assembler(),
  }, { __index = M })
  -- IPv4 erzwingen: LuaSocket 3 bindet "*" sonst als IPv6 und kann dann nicht an 192.168.x.x senden
  c.udp = (socket.udp4 or socket.udp)()
  c.udp:settimeout(0)
  c.udp:setsockname("0.0.0.0", 0)
  return c
end

-- Verbunden und frei für einen Sync
function M:ready() return self.connected and not self.sync end

-- Eintrag der MA-Liste what ("tc" | "seq"): Name und Besitzer {id, project} oder nil
function M:entry(what, no)
  local e = no and self.lists[what][no]
  if e then return e.name, e.owner end
  return nil
end

-- Alle geladenen Einträge, nach Nummer sortiert: { {no=, name=, owner=}, ... }
function M:entries(what)
  local out = {}
  for no, e in pairs(self.lists[what]) do out[#out + 1] = { no = no, name = e.name, owner = e.owner } end
  table.sort(out, function(a, b) return a.no < b.no end)
  return out
end

-- Liste vollständig von MA geladen: ein fehlender Eintrag ist dann wirklich neu
function M:list_complete(what)
  local st = self.list_state[what]
  return self.connected and st ~= nil and st.done == true
end

function M:disconnect()
  self.connected, self.info, self.peer_sid, self.last_rx, self.last_hello = false, nil, nil, -1, -1
  self:refresh_lists()
end

function M:set_target(ip, port)
  if ip == self.ip and port == self.port then return end
  self.ip, self.port = ip, port
  self.problem = nil
  self:disconnect()
end

function M:set_key(key)
  key = key or ""
  if key == self.auth.key then return end
  self.auth = protocol.session(key, tostring(self.clock()))
  self.problem = nil
  self:disconnect()
end

function M:send(msg)
  local ok, e = self.udp:sendto(protocol.pack(self.auth, json, msg, self.peer_sid), self.ip, self.port)
  if not ok then self.connected, self.problem = false, string.format("Senden an %s fehlgeschlagen (%s)", tostring(self.ip), tostring(e)) end
end

function M:refresh_lists()
  self.lists_at = self.clock()
  self.lists, self.list_state = empty_lists(), {}
end

local function request_list(self, what, from)
  self.list_state[what] = { from = from, asked = self.clock(), done = false }
  self:send({ t = "list", what = what, from = from })
end

local function send_parts(self, which)
  local s = self.sync
  for _, i in ipairs(which) do if s.parts[i] then self:send(s.parts[i]) end end
end

local function send_all(self)
  local all = {}
  for i = 1, #self.sync.parts do all[i] = i end
  send_parts(self, all)
end

-- Cue-Zeiten dieser Main-Sequenz alle TIMES_EVERY Sekunden abfragen (nil = keine). Antwort über
-- on_times({seq=, cues=}); während eines Syncs keine Abfrage, das Ergebnis des Syncs bringt die Zeiten mit.
function M:watch_times(seq)
  if seq ~= self.times_seq then self.times_seq, self.times_req, self.times_at = seq, nil, -1 end
end

local function new_id() return string.format("%08x", math.random(0, 0x7fffffff)) end

-- Ergebnis über on_result: die Antwort von MA oder {ok=false, timeout=true, msg} nach SYNC_TRIES Versuchen
function M:start_sync(doc)
  local id = new_id()
  self.times_req = nil -- eine Antwort von vor dem Sync wäre veraltet
  local parts = protocol.split(self.auth, json, { t = "sync", id = id, doc = doc }, self.peer_sid)
  self.sync = { id = id, parts = parts, started = self.clock(), sent = self.clock(), tries = 1 }
  send_all(self)
end

local function finish_sync(self, res)
  local s = self.sync
  self.sync = nil
  self.times_at = self.clock()
  res.duration = self.clock() - s.started
  -- MA meldet geänderte Listen; Änderungen von Hand in MA meldet niemand, deshalb auch nach LIST_REFRESH
  if res.lists_changed or self.clock() - self.lists_at > M.LIST_REFRESH then self:refresh_lists() end
  if self.on_result then self.on_result(res) end
end

-- Eine geprüfte Nachricht von MA
function M:handle(msg, from_ip, from_port)
  local t = msg.t
  if t == "part" then
    local full = self.inbox:add(json, msg, self.clock())
    if full then self:handle(full, from_ip, from_port) end
  elseif t == "hello" then
    if msg.v ~= protocol.VERSION then
      self.connected = false
      self.problem = string.format("MA-Plugin %s passt nicht (Protokoll %s statt %d)", tostring(msg.plugin), tostring(msg.v), protocol.VERSION)
      return
    end
    local first = not self.connected
    self.info = { show = msg.show, ma = msg.ma, plugin = msg.plugin }
    self.connected, self.problem = true, nil
    if first then self:refresh_lists() end
  elseif t == "list" then
    -- nur die angefragte Seite: eine Antwort aus der Zeit vor refresh_lists() fiele sonst mitten in die neue Liste
    local list, st = self.lists[msg.what], self.list_state[msg.what]
    if not (list and st and not st.done and msg.from == st.from) then return end
    for _, it in ipairs(msg.items or {}) do
      list[it[1]] = { name = it[2], owner = it[3] and { id = it[3], project = it[4] } or nil }
    end
    if msg.next then request_list(self, msg.what, msg.next) else self.list_state[msg.what] = { done = true } end
  elseif t == "missing" and self.sync and msg.id == self.sync.id then
    send_parts(self, msg.parts or {})
  elseif t == "result" and self.sync and msg.id == self.sync.id then
    finish_sync(self, msg)
  elseif t == "times" and self.times_req and msg.id == self.times_req then
    self.times_req = nil
    if self.on_times then self.on_times({ seq = msg.seq, cues = msg.cues or {} }) end
  elseif t == "transport" then
    -- nur vom eingetragenen MA-Plugin (MA-IP und MA-Port)
    if from_ip == self.ip and from_port == self.port and self.on_transport then self.on_transport(msg.cmd) end
  end
end

function M:poll()
  local now = self.clock()
  for _ = 1, 200 do
    local data, from_ip, from_port = self.udp:receivefrom(65535) -- ohne Größe liest LuaSocket nur 8192 Bytes
    if not data then break end
    local msg, why, hint = protocol.unpack(self.auth, json, data)
    if msg and msg.t == "auth" then
      self.problem = auth_text(msg.reason)
    elseif msg then
      self.last_rx = now
      if msg.t == "hello" and type(msg.s) == "string" then self.peer_sid = msg.s end
      self:handle(msg, from_ip, from_port)
    elseif why == "auth" and hint then
      self.problem = auth_text(hint.reason)
    elseif why == "unsigned" and hint and hint.t == "hello" then
      self.problem = "MA hat keinen Schlüssel"
    end
  end
  if now - self.last_hello >= M.HEARTBEAT then
    self.last_hello = now
    self:send({ t = "hello", v = protocol.VERSION })
  end
  if self.connected and now - self.last_rx > M.TIMEOUT then self.connected = false end
  if self.connected and self.times_seq and not self.sync and now - self.times_at >= M.TIMES_EVERY then
    self.times_at, self.times_req = now, new_id()
    self:send({ t = "times", id = self.times_req, seq = self.times_seq })
  end
  if self.connected then
    for _, what in ipairs(M.LISTS) do
      local st = self.list_state[what]
      if not st then request_list(self, what, 0)
      elseif not st.done and now - st.asked > M.LIST_RETRY then request_list(self, what, st.from) end
    end
  end
  local s = self.sync
  if s and now - s.sent > M.SYNC_RETRY then
    if s.tries >= M.SYNC_TRIES then
      finish_sync(self, { ok = false, timeout = true, msg = "Keine Antwort von MA (Plugin gestartet?)" })
    else
      s.tries, s.sent = s.tries + 1, now
      send_all(self)
    end
  end
end

function M:close()
  if self.udp then self.udp:close(); self.udp = nil end
end

return M
