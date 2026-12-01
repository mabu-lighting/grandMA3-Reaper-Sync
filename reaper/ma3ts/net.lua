-- ma3ts/net.lua
-- UDP-Client zum grandMA3-Plugin "ReaperSync". Nachrichten, Dokument und Schlüssel: ma3ts/protocol.lua (Kopf).
--
-- Nicht blockierend: poll() läuft in der defer-Schleife. Zeiten und Listen: protocol.HEARTBEAT, PEER_TIMEOUT,
-- SYNC_RETRY, SYNC_TRIES, LISTS.
--
-- Felder für die Oberfläche (nur lesen):
--   connected  true, solange MA antwortet
--   info       {show, ma, plugin} aus dem letzten hello von MA, sonst nil
--   problem    Text, warum keine Verbindung möglich ist (Schlüssel, Version, Senden, LuaSocket fehlt), sonst nil
--   remedy     was dagegen hilft, wenn es nicht an der Verbindung liegt (nur offline), sonst nil
-- Rückrufe (zuweisen): on_result(res), on_times({seq, cues, tc, off, bumps}), on_transport(cmd)
-- offline(problem, remedy) liefert ein Objekt mit derselben Schnittstelle, das nie verbindet.

local json = require("ma3ts.json")
local protocol = require("ma3ts.protocol")

local M = {}

M.LIST_RETRY = 1.5
M.LIST_REFRESH = 30 -- s: nach einem Sync die Listen spätestens dann neu laden, auch ohne gemeldete Änderung
M.TIMES_EVERY = 2.0 -- s: Cue-Zeiten und Bump-Actions abfragen (eine Änderung in MA meldet sonst niemand)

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
  for _, list in ipairs(protocol.LISTS) do l[list.name] = {} end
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
    ip = "127.0.0.1", port = protocol.DEFAULT_PORT,
    connected = false, info = nil, problem = nil,
    last_rx = -1, last_hello = -1,
    lists = empty_lists(),  -- [what][no] = {name=, owner={id, project}|nil}
    list_state = {},        -- what → {from, asked, done}
    lists_at = -1,
    sync = nil,             -- laufender Sync: {id, parts, sent, tries}
    times_q = nil, times_key = nil, times_req = nil, times_at = -1, -- Abfrage der Cue-Zeiten und Bump-Actions (watch_times)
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

function M:ready() return self.connected and not self.sync end

-- Eintrag der MA-Liste what ("tc" | "seq"): Name und Besitzer {id, project} oder nil
function M:entry(what, no)
  local e = self.lists[what][no]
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

-- Alle TIMES_EVERY Sekunden abfragen: q = {seq = Main-Sequenz | nil, tc = Timecode | nil, pid = Projekt-ID | nil}
-- (nil = nichts). Antwort über on_times({seq=, cues=, tc=, off=, bumps=}) (protocol.lua: TIMES, Bump-Actions);
-- während eines Syncs keine Abfrage, das Ergebnis des Syncs bringt alles mit.
function M:watch_times(q)
  if q and not (q.seq or (q.tc and q.pid)) then q = nil end
  local key = q and string.format("%s|%s|%s", tostring(q.seq), tostring(q.tc), tostring(q.pid)) or nil
  if key ~= self.times_key then self.times_q, self.times_key, self.times_req, self.times_at = q, key, nil, -1 end
end

local function new_id() return string.format("%08x", math.random(0, 0x7fffffff)) end

-- Ergebnis über on_result: die Antwort von MA oder {ok=false, timeout=true, msg} nach SYNC_TRIES Versuchen
function M:start_sync(doc)
  local id = new_id()
  self.times_req = nil -- eine Antwort von vor dem Sync wäre veraltet
  local parts = protocol.split(self.auth, json, { t = "sync", id = id, doc = doc }, self.peer_sid)
  self.sync = { id = id, parts = parts, sent = self.clock(), tries = 1 }
  send_all(self)
end

local function finish_sync(self, res)
  self.sync = nil
  self.times_at = self.clock()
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
      local no, name, owner = protocol.read_list_item(it)
      list[no] = { name = name, owner = owner }
    end
    if msg.next then request_list(self, msg.what, msg.next) else self.list_state[msg.what] = { done = true } end
  elseif t == "missing" and self.sync and msg.id == self.sync.id then
    send_parts(self, msg.parts or {})
  elseif t == "result" and self.sync and msg.id == self.sync.id then
    finish_sync(self, msg)
  elseif t == "times" and self.times_req and msg.id == self.times_req then
    self.times_req = nil
    if self.on_times then
      self.on_times({ seq = msg.seq, cues = msg.cues or {}, tc = msg.tc, off = msg.off, bumps = msg.bumps })
    end
  elseif t == "transport" then
    -- nur vom eingetragenen MA-Plugin (MA-IP und MA-Port)
    if from_ip == self.ip and from_port == self.port and self.on_transport then self.on_transport(msg.cmd) end
  end
end

function M:poll()
  local now = self.clock()
  for _ = 1, 200 do
    local data, from_ip, from_port = self.udp:receivefrom(protocol.RECV_SIZE)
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
  if now - self.last_hello >= protocol.HEARTBEAT then
    self.last_hello = now
    self:send({ t = "hello", v = protocol.VERSION })
  end
  if self.connected and now - self.last_rx > protocol.PEER_TIMEOUT then self.connected = false end
  local q = self.times_q
  if self.connected and q and not self.sync and now - self.times_at >= M.TIMES_EVERY then
    self.times_at, self.times_req = now, new_id()
    self:send({ t = "times", id = self.times_req, seq = q.seq, tc = q.tc, pid = q.pid })
  end
  if self.connected then
    for _, list in ipairs(protocol.LISTS) do
      local st = self.list_state[list.name]
      if not st then request_list(self, list.name, 0)
      elseif not st.done and now - st.asked > M.LIST_RETRY then request_list(self, list.name, st.from) end
    end
  end
  local s = self.sync
  if s and now - s.sent > protocol.SYNC_RETRY then
    if s.tries >= protocol.SYNC_TRIES then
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

-- Ersatz ohne Netz (LuaSocket fehlt): dieselbe Schnittstelle, nie verbunden, problem und remedy bleiben stehen
function M.offline(problem, remedy)
  local function none() end
  return {
    connected = false, info = nil, problem = problem, remedy = remedy,
    ready = function() return false end, entry = function() return nil end, entries = function() return {} end,
    list_complete = function() return false end,
    poll = none, set_target = none, set_key = none, watch_times = none, close = none, start_sync = none,
  }
end

return M
