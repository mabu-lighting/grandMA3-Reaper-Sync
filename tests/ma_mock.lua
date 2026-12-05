-- tests/ma_mock.lua
-- Nachgebaute grandMA3-API (Objekte, DataPool, Cmd, XML-Import, LuaSocket) für die Plugin-Tests.
-- Verhält sich in den gemessenen Punkten wie MA 2.5.1 (siehe Kommentare). Der Mock bildet MA nach, nicht das Plugin:
-- Er kennt weder die Notizen noch die Namensregeln des Plugins.
--
-- Schreib-Log: Jede Änderung an MA (Cmd, Set, Import, Create, Delete, Insert, Append) landet in MA.log als
-- {op=, obj=betroffenes Objekt oder nil, text=}. Ein Cmd, das der Mock nicht kennt, steht zusätzlich in MA.unknown.

local json = require("ma3ts.json")
package.preload["json"] = function() return json end

local MA = {}
local uid = 0
-- GUIDs wie MA sie anzeigt: 16 Bytes, hexadezimal mit Leerzeichen; jede neu
local guids = 0
local function new_guid()
  guids = guids + 1
  return string.format("5E 8C 20 A0 00 00 00 00 00 00 00 00 %02X %02X %02X %02X", guids >> 24 & 255, guids >> 16 & 255, guids >> 8 & 255, guids & 255)
end
local function wrote(op, o, text) MA.log[#MA.log + 1] = { op = op, obj = o, text = text } end

-- Tokens im Timecode, gemessen in onPC 2.5.1.1: Get("Token") liefert die Nummer, mit Enums.Roles.Display den Namen.
-- Status ("On"/"Off") gibt es nur bei Tokens mit Status; der Name des Events folgt dem Token ("Temp(Release)" bei
-- Status Off). Einen unbekannten Token ("Swop") setzt MA nicht.
MA.TOKENS = { Flash = 1, Black = 2, ["Go+"] = 3, ["Go-"] = 4, On = 7, Off = 8, Learn = 9, Temp = 13, Toggle = 14,
  Top = 15, Goto = 16, Load = 17, Pause = 18, Swap = 25, Kill = 29 }
MA.STATUS_TOKENS = { Flash = true, Black = true, Temp = true, Swap = true }
local function set_token(e, name, status)
  if not MA.TOKENS[name] then return end
  e.props.Token = name
  e.props.Status = MA.STATUS_TOKENS[name] and (status or "On") or nil
  e.name = name .. (e.props.Status == "Off" and "(Release)" or "")
end
MA.set_token = set_token

local function obj(class, name, parent)
  uid = uid + 1
  local o = { class = class, name = name, kids = {}, parent = parent, props = {}, uid = uid }
  -- wie MA (onPC 2.5.1.1): Eigenschaften lassen sich auch als Feld lesen (part.CueInFade)
  local mt = { __index = function(t, k) local p = rawget(t, "props"); return p and p[k] end }
  function o:Count() return #self.kids end
  function o:Children() return self.kids end
  function o:Ptr(i) return self.kids[i] end
  function o:GetClass() return self.class end
  function o:Parent() return self.parent end
  function o:Addr() return "obj" .. self.uid end
  function o:Delete(i)
    wrote("Delete", self, tostring(i))
    if self.class ~= "Track" then table.remove(self.kids, i) end -- wie MA: TimeRange nicht löschbar
  end
  function o:Get(k, role)
    -- wie MA (onPC 2.5.1.1): Der Cue-Teil eines eben angelegten Cues ist bis zum nächsten Befehl (Cmd) noch kein
    -- fertiges Objekt (Get fehlt); die GUID liefert Get nur mit Rolle, als "5E 8C 20 A0 …"
    if self.fresh then error("attempt to call a nil value (method 'Get')") end
    if self.class == "Part" and k == "Guid" then return role and self.guid or nil end
    if self.class == "CmdEvent" and k == "Token" then
      local name = self.props.Token
      if role == Enums.Roles.Display then return name or "" end
      return name and MA.TOKENS[name] or 0
    end
    return self.props[k]
  end
  function o:Set(k, v)
    wrote("Set", self, k)
    if k == "Name" then self.name = v
    elseif self.class == "CmdEvent" and k == "Token" then set_token(self, v)
    elseif self.class == "CmdEvent" and k == "Status" then
      if MA.STATUS_TOKENS[self.props.Token] then set_token(self, self.props.Token, v) end
    elseif self.class == "CmdEvent" and k == "Note" then -- wie MA (onPC 2.5.1.1): die Note eines Events bleibt leer
    elseif k == "No" then
      local n = math.floor(tonumber(v) * 1000 + 0.5)
      -- wie MA: angehängter Cue darf nicht kleiner als der Vorgänger werden
      local idx; for i, c in ipairs(self.parent.kids) do if c == self then idx = i end end
      local prev = idx and self.parent.kids[idx - 1]
      if prev and prev.no and prev.no >= n and idx == #self.parent.kids then n = (prev.no // 1000 + 1) * 1000 end
      self.no = n
    elseif self.class == "Executor" and k == "Key" and not MA.KEYS[v] then
      -- wie MA (onPC 2.5.1.1): eine unbekannte Tastenfunktion ("Swop") lässt die Taste unverändert
    elseif self.class == "Executor" and k == "Height" then
      -- wie MA (onPC 2.5.1.1): die überdeckten Felder darüber bekommen leere Executors ohne Objekt
      self.props.Height = v
      local kids = self.parent.kids
      for i = #kids, 1, -1 do if kids[i].proxy_of == self then table.remove(kids, i) end end
      for dy = 1, (tonumber(v) or 1) - 1 do
        local p = obj("Executor", "", self.parent); p.no, p.proxy_of = self.no + dy * 100, self
        p.props = { Key = "", Width = 1, Height = 1 }
        kids[#kids + 1] = p
      end
      table.sort(kids, function(a, b) return a.no < b.no end)
    elseif k == "Note" and MA.note_store then
      self.props.Note = MA.note_store(v)
    elseif k == "CueDestination" and MA.busy_sets > 0 then
      -- wie MA auf der Konsole im Netzwerk (beobachtet): Besitz noch nicht da, Set scheitert mit Fehler
      MA.busy_sets = MA.busy_sets - 1
      error("Cannot get ownership for " .. self:Addr())
    else self.props[k] = v end
  end
  local function new_child(self, cls, at)
    local c = obj(cls, cls .. " " .. (#self.kids + 1), self)
    if cls == "TrackGroup" then new_child(c, "MarkerTrack"); new_child(c, "Track") end -- MA-Standardinhalt
    if cls == "Cue" then c.no = ((self.kids[#self.kids] and self.kids[#self.kids].no or 0) // 1000 + 1) * 1000 end
    if cls == "Cue" then -- wie MA: Cue-Teil 0 mit den Cue-Zeiten
      local part = obj("Part", "Part 0", c)
      part.guid, part.fresh = new_guid(), true
      MA.fresh[#MA.fresh + 1] = part
      part.props = { CueInFade = 0, CueOutFade = "CueTiming", CueInDelay = 0, CueOutDelay = "CueTiming" } -- Out folgt In
      c.kids[1] = part
    end
    if at then table.insert(self.kids, at, c) else self.kids[#self.kids + 1] = c end
    return c
  end
  function o:Append(cls) wrote("Append", self, cls); return new_child(self, cls) end
  function o:Insert(i) wrote("Insert", self, tostring(i)); local c = new_child(self, "Cue", i); c.no = -1000; return c end
  function o:Import(dir, file)
    wrote("Import", self, file)
    local fh = io.open(dir .. "/" .. file); local xml = fh:read("a"); fh:close()
    -- wie MA bei einem gerade erst angelegten Track: Import meldet Erfolg, die Events fehlen
    if self.class == "CmdSubTrack" and MA.lost_fills > 0 then MA.lost_fills = MA.lost_fills - 1; return true end
    local stack, depth = { self }, 0
    for close, tag, attrs, selfclose in xml:gmatch("<(/?)([%w]+)([^>]-)(/?)>") do
      if tag ~= "GMA3" and tag ~= "xml" then
        if close == "/" then table.remove(stack)
        else
          local at = {}
          for k, v in attrs:gmatch('(%w+)="([^"]*)"') do at[k] = v end
          depth = depth + 1
          local target
          if depth == 1 then
            target = self
            -- wie MA (Konsole, Plugin 4.3.2): Import ersetzt den Timecode, fehlende Attribute bekommen MA-Grundwerte
            if tag == "Timecode" then self.props = { AutoStop = "Yes", SwitchOff = "Playbacks Off" } end
          elseif tag == "RealtimeCmd" then set_token(stack[#stack], at.ExecToken, at.Status)
          else
            target = obj(tag, at.Name or tag, stack[#stack])
            table.insert(stack[#stack].kids, target)
          end
          if target then
            if at.Name and tag ~= "Timecode" then target.name = at.Name end
            if at.Time then target.time = at.Time end
            if at.Command then target.props.Command = at.Command:gsub("&quot;", '"') end
            if at.OffsetTCSlot then target.props.OffsetTCSlot = at.OffsetTCSlot end
            if at.Target then
              local sname = at.Target:match("Sequences%.(.+)$")
              for _, q in pairs(MA.seqs) do if q.name == sname and not sname:find("/") then target.props.Target = q end end
            end
            if selfclose ~= "/" then stack[#stack + 1] = target end
          end
        end
      end
    end
    return true
  end
  return setmetatable(o, mt)
end

-- Fake-LuaSocket: merkt sich Bindungen, liefert vorgegebene Pakete (inbox), sammelt gesendete (sent)
local SOCK = { binds = {}, inbox = {}, sent = {}, busy = {} }

local function new_seq(no, name)
  local s = obj("Sequence", name, MA.seqpool); s.no = no
  s.kids = { obj("Cue", "OffCue", s), obj("Cue", "CueZero", s) }; s.kids[2].no = 0
  MA.seqs[no] = s
  return s
end

-- Neue, leere Show und frische Sockets. Gibt seq(no, name) zurück: legt eine Sequenz an (ohne Schreib-Log).
local function reset()
  MA.dp = obj("DataPool", "Default")
  MA.seqpool = obj("Sequences", "Sequences", MA.dp)
  MA.seqs, MA.tags, MA.lost_fills, MA.busy_sets, MA.locked_cues, MA.locked_times = {}, {}, 0, 0, false, false
  -- Test-Knopf, nicht gemessen: note_store(Text) → gespeicherte Notiz, falls MA Leerraum anders speichert
  MA.note_store = nil
  MA.log, MA.unknown, MA.fresh = {}, {}, {}
  MA.store_prefs = { AutoStop = "No", SwitchOff = "Keep Playbacks" }
  MA.pages = {}
  SOCK.binds, SOCK.inbox, SOCK.sent, SOCK.busy = {}, {}, {}, {}
  -- Timecode-Pool: Index nach Nummer, Children() wie in MA
  MA.tcs = setmetatable({}, { __index = { Children = function(self)
    local t = {} for _, v in pairs(self) do t[#t + 1] = v end return t
  end } })
  MA.pool = setmetatable({}, { __index = function(_, k)
    if k == "Children" then return function() local t = {} for _, s in pairs(MA.seqs) do t[#t + 1] = s end return t end end
    if k == "Create" then return function(_, no) wrote("Create", MA.seqpool, tostring(no)); new_seq(no, "Sequence " .. no) end end
    return MA.seqs[k]
  end })
  MA.macros = {}
  MA.macropool = setmetatable({}, { __index = function(_, k)
    if k == "Children" then return function() local t = {} for _, m in pairs(MA.macros) do t[#t + 1] = m end return t end end
    -- wie MA (onPC 2.5.1.1): meldet keinen Fehler, legt nichts an
    if k == "Create" then return function() wrote("Create", nil, "Macro") end end
    return MA.macros[k]
  end })
  return new_seq
end

local tmp = (os.getenv("TMPDIR") or "/tmp"):gsub("/$", "")
_G.Printf, _G.ErrPrintf = function() end, function() end
_G.GetPath = function() return tmp end
_G.GetPathSeparator = function() return "/" end
_G.Version = function() return "2.5.1.0" end
_G.Enums = { Roles = { Default = 0, Display = 1 } }
-- wie MA: ein lebendes Objekt ist gültig (das Plugin prüft damit sein eigenes Plugin-Objekt und sein Fenster)
_G.IsObjectValid = function(o) return type(o) == "table" end
_G.DataPool = function() return { Sequences = MA.pool, Timecodes = MA.tcs, Macros = MA.macropool, Pages = MA.pages } end
MA.KEYS = { Top = true, ["Go+"] = true, ["Go-"] = true, Goto = true, Temp = true, Flash = true, Swap = true, Black = true,
  On = true, Off = true, Toggle = true, Pause = true, Kill = true }

-- Executors wie in onPC 2.5.1.1 gemessen: Page:Children() nur vorhandene, no = Executor-Nummer, Name = Objektname
function MA.exec(page_no, no) for _, e in ipairs(MA.pages[page_no] and MA.pages[page_no].kids or {}) do if e.no == no then return e end end end
function MA.put_exec(page_no, no, object, props)
  local page = MA.pages[page_no]
  local e = MA.exec(page_no, no)
  if not e then
    e = obj("Executor", object.name, page); e.no = no
    e.props = { Key = "Go+", Fader = "Master", Width = 1, Height = 1 }
    page.kids[#page.kids + 1] = e
    table.sort(page.kids, function(a, b) return a.no < b.no end)
  end
  e.props.Object, e.name, e.proxy_of = object, object.name, nil -- Assign über einen belegten Executor behält die Taste
  for k, v in pairs(props or {}) do e.props[k] = v end
  return e
end
_G.ObjectList = function(addr)
  local p, n = addr:match("^Page (%d+)%.(%d+)$")
  local e = p and MA.exec(tonumber(p), tonumber(n))
  return e and { e } or {}
end

-- wie MA beim Benennen (in onPC 2.5.1.1 gemessen): diese Zeichen fallen still weg
local MA_STRIPPED = { ".", ";", "*", ",", "\\", "|", "{", "}", "&", "$", "?", "~" }
local STRIPPED = {}
for _, ch in ipairs(MA_STRIPPED) do STRIPPED[ch] = true end
local function ma_strip(s) return (s:gsub(".", function(ch) if STRIPPED[ch] then return "" end end)) end

_G.ShowData = function()
  return { Tags = { Children = function() return MA.tags end } }
end
local function seq_tags(q) local t = {} for nm in (q.props.Tags or ""):gmatch("([^,]+):%d") do t[#t + 1] = nm end return t end
local function milli(x) return math.floor(tonumber(x) * 1000 + 0.5) end
local function cue_in(q, no) for _, c in ipairs(q.kids) do if c.no == milli(no) then return c end end end

-- Befehle, die der Mock kennt: {Muster, Wirkung(Treffer...) → betroffenes Objekt}
local function assign_tag(q, tag, on)
  local known = false
  for _, t in ipairs(MA.tags) do if t.name == tag then known = true end end
  local out = {}
  for _, nm in ipairs(seq_tags(q)) do if nm ~= tag then out[#out + 1] = nm .. ":0" end end
  if on and known then out[#out + 1] = tag .. ":0" end
  q.props.Tags = table.concat(out, ",")
  return q
end
local COMMANDS = {
  { '^Store Tag "(.*)" /NoConfirm$', function(tg) MA.tags[#MA.tags + 1] = { name = ma_strip(tg) } end },
  { '^Assign Tag "(.*)" At Sequence (%d+)$', function(tg, no) return assign_tag(MA.seqs[tonumber(no)], tg, true) end },
  { '^Assign Off Tag "(.*)" At Sequence (%d+)$', function(tg, no) return assign_tag(MA.seqs[tonumber(no)], tg, false) end },
  { "^Store Macro (%d+) /NoConfirm$", function(no)
    local m = obj("Macro", "Macro " .. no); m.no = tonumber(no); MA.macros[m.no] = m; return m
  end },
  { "^Store Page (%d+)$", function(no)
    no = tonumber(no)
    if not MA.pages[no] then local p = obj("Page", "Page " .. no); p.no = no; MA.pages[no] = p end
    return MA.pages[no]
  end },
  { '^Label Page (%d+) "(.*)"$', function(n, label) local pg = MA.pages[tonumber(n)]; pg.name = ma_strip(label); return pg end },
  { "^Assign Sequence (%d+) At Page (%d+)%.(%d+)$", function(sq, p, n)
    sq, p, n = tonumber(sq), tonumber(p), tonumber(n)
    if MA.pages[p] and MA.seqs[sq] then return MA.put_exec(p, n, MA.seqs[sq]) end
  end },
  { "^Delete Page (%d+)%.(%d+) /NC$", function(p, n)
    local page = MA.pages[tonumber(p)]
    if not page then return end
    for i = #page.kids, 1, -1 do if page.kids[i].no == tonumber(n) then table.remove(page.kids, i) end end
    return page
  end },
  { "^Store Timecode (%d+) /NoConfirm$", function(n)
    -- wie MA: Store übernimmt die Store Preferences des Users (Preferences and Timing → Timecodes)
    local t = obj("Timecode", "Timecode " .. n); t.no = tonumber(n); MA.tcs[t.no] = t
    for k, v in pairs(MA.store_prefs) do t.props[k] = v end
    return t
  end },
  { '^Label Timecode (%d+) "(.*)"$', function(n, label) local t = MA.tcs[tonumber(n)]; t.name = ma_strip(label); return t end },
  { '^Set Sequence (%d+) Cue ([%d%.]+) Property (.+)$', function(sno, cno, props)
    local c = cue_in(MA.seqs[tonumber(sno)], cno)
    if c and not MA.locked_times then
      local part = c.kids[1].props
      -- wie MA (onPC 2.5.1.1 gemessen): nur das erste Paar gilt; In bekommt den Wert, Out folgt In ("CueTiming")
      local k, v = props:match('^"(%w+)" ([%d%.]+)')
      if k == "CueFade" then part.CueInFade, part.CueOutFade = tonumber(v), "CueTiming" end
      if k == "CueDelay" then part.CueInDelay, part.CueOutDelay = tonumber(v), "CueTiming" end
      if k == "CueInFade" then part.CueInFade = tonumber(v) end
      if k == "CueInDelay" then part.CueInDelay = tonumber(v) end
    end
    return c
  end },
  { '^Delete Sequence (%d+) Cue ([%d%.]+) /NC$', function(sno, cno)
    local q = MA.seqs[tonumber(sno)]
    if not MA.locked_cues then
      for i = #q.kids, 1, -1 do if q.kids[i].no == milli(cno) then table.remove(q.kids, i) end end
    end
    return q
  end },
  { "^Delete Sequence (%d+)$", function(sno) local q = MA.seqs[tonumber(sno)]; MA.seqs[tonumber(sno)] = nil; return q end },
  { "^Delete Sequence (%d+) /NC$", function(sno) local q = MA.seqs[tonumber(sno)]; MA.seqs[tonumber(sno)] = nil; return q end },
  { '^Label Sequence (%d+) Cue ([%d%.]+) "(.*)"$', function(sno, cno, label)
    local c = cue_in(MA.seqs[tonumber(sno)], cno)
    if c then c.name = ma_strip(label) end
    return c
  end },
  { '^Label Sequence (%d+) "(.*)"$', function(sno, label) local q = MA.seqs[tonumber(sno)]; q.name = ma_strip(label); return q end },
}

_G.Cmd = function(c)
  for _, p in ipairs(MA.fresh) do p.fresh = nil end
  MA.fresh = {}
  for _, h in ipairs(COMMANDS) do
    local m = { c:match(h[1]) }
    if m[1] then wrote("Cmd", h[2](table.unpack(m)), c); return end
  end
  wrote("Cmd", nil, c)
  MA.unknown[#MA.unknown + 1] = c
end

package.preload["socket"] = function()
  local function udp()
    local u = { closed = false }
    function u:setsockname(ip, port)
      if SOCK.busy[ip .. ":" .. port] then return nil, "address already in use" end
      self.ip, self.port = ip, port; SOCK.binds[#SOCK.binds + 1] = ip .. ":" .. port; return 1
    end
    function u:settimeout() end
    function u:setpeername() end
    function u:getsockname() return "10.0.0.5", 50000 end
    function u:receivefrom() local m = table.remove(SOCK.inbox, 1); if m then return m[1], m[2], m[3] end return nil, "timeout" end
    function u:sendto(d, ip, port) SOCK.sent[#SOCK.sent + 1] = { d, ip, port, self.port } return #d end
    function u:close() self.closed = true end
    return u
  end
  return { udp = udp, udp4 = udp, dns = {
    gethostname = function() return "console" end,
    getaddrinfo = function() return { { family = "inet", addr = "127.0.0.1" }, { family = "inet", addr = "192.168.1.11" },
      { family = "inet6", addr = "::1" } } end } }
end


local M = { MA = MA, obj = obj, reset = reset, SOCK = SOCK, new_guid = new_guid }

-- Zahl der Schreibvorgänge an MA, während fn läuft; filter(Eintrag) wählt aus (on, inside)
function M.writes(fn, filter)
  local from = #MA.log
  fn()
  local n = 0
  for i = from + 1, #MA.log do if not filter or filter(MA.log[i]) then n = n + 1 end end
  return n
end
-- Filter: Schreibvorgänge genau an diesen Objekten
function M.on(...)
  local set = {}
  for _, o in ipairs({ ... }) do set[o] = true end
  return function(e) return e.obj ~= nil and set[e.obj] == true end
end
-- Filter: Schreibvorgänge an o oder darunter
function M.inside(o)
  return function(e)
    local x = e.obj
    while x do if x == o then return true end x = x.parent end
    return false
  end
end

function M.events_of(o)
  local out = {}
  local function walk(x) for _, c in ipairs(x.kids) do if c.class == "CmdEvent" then out[#out + 1] = c else walk(c) end end end
  walk(o)
  return out
end

-- Cues einer Sequenz als "Nummer:Name ..." (ohne OffCue und CueZero)
function M.cues_of(s)
  local t = {}
  for _, c in ipairs(s.kids) do if c.no and c.no > 0 then t[#t + 1] = string.format("%g:%s", c.no / 1000, c.name) end end
  return table.concat(t, " ")
end

-- Track des Timecodes, der auf eine Sequenz zeigt
function M.track_for(tc, seq)
  for _, g in ipairs(tc.kids) do for _, t in ipairs(g.kids) do if t.props.Target == seq then return t end end end
end

-- Lädt das Plugin frisch (eigene Instanz, eigener Server-Zustand)
function M.load_plugin()
  REAPERSYNC_TEST = {}
  assert(loadfile("grandma3/ReaperSync.lua"))("ReaperSync", "ReaperSync", {}, obj("Plugin", "ReaperSync"))
  local P = REAPERSYNC_TEST
  REAPERSYNC_TEST = nil
  return P
end

return M
