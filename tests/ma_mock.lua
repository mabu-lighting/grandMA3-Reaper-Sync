-- tests/ma_mock.lua
-- Nachgebaute grandMA3-API (Objekte, DataPool, Cmd, XML-Import, LuaSocket) für die Plugin-Tests.
-- Verhält sich in den gemessenen Punkten wie MA 2.5.1 (siehe Kommentare).

local json = require("ma3ts.json")
package.preload["json"] = function() return json end

local MA = {}
local uid = 0
local function obj(class, name, parent)
  uid = uid + 1
  local o = { class = class, name = name, kids = {}, parent = parent, props = {}, uid = uid }
  local mt = {}
  function o:Count() return #self.kids end
  function o:Children() return self.kids end
  function o:Ptr(i) return self.kids[i] end
  function o:GetClass() return self.class end
  function o:Parent() return self.parent end
  function o:Addr() return "obj" .. self.uid end
  function o:Delete(i) if self.class ~= "Track" then table.remove(self.kids, i) end end -- wie MA: TimeRange nicht löschbar
  function o:Get(k) return self.props[k] end
  function o:Set(k, v)
    if k == "Name" then self.name = v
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
    elseif k == "CueDestination" and MA.busy_sets > 0 then
      -- wie MA auf der Konsole im Netzwerk (beobachtet): Besitz noch nicht da, Set scheitert mit Fehler
      MA.busy_sets = MA.busy_sets - 1
      error("Cannot get ownership for " .. self:Addr())
    else self.props[k] = v end
  end
  local function new_child(self, cls, at)
    local c = obj(cls, cls .. " " .. (#self.kids + 1), self)
    if cls == "TrackGroup" then c:Append("MarkerTrack"); c:Append("Track") end -- MA-Standardinhalt
    if cls == "Cue" then c.no = ((self.kids[#self.kids] and self.kids[#self.kids].no or 0) // 1000 + 1) * 1000 end
    if cls == "Cue" then -- wie MA: Cue-Teil 0 mit den Cue-Zeiten
      local part = obj("Part", "Part 0", c)
      part.props = { CueInFade = 0, CueOutFade = "CueTiming", CueInDelay = 0, CueOutDelay = "CueTiming" } -- Out folgt In
      c.kids[1] = part
    end
    if at then table.insert(self.kids, at, c) else self.kids[#self.kids + 1] = c end
    return c
  end
  function o:Append(cls) return new_child(self, cls) end
  function o:Insert(i) local c = new_child(self, "Cue", i); c.no = -1000; return c end
  function o:Import(dir, file)
    local fh = io.open(dir .. "/" .. file); local xml = fh:read("a"); fh:close()
    MA.imports = MA.imports + 1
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
          elseif tag == "RealtimeCmd" then stack[#stack].props.Status = at.Status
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

local function reset()
  MA.dp = obj("DataPool", "Default")
  MA.seqpool = obj("Sequences", "Sequences", MA.dp)
  MA.seqs, MA.cmds, MA.imports, MA.tags, MA.lost_fills, MA.busy_sets, MA.locked_cues, MA.locked_times = {}, {}, 0, {}, 0, 0, false, false
  MA.store_prefs = { AutoStop = "No", SwitchOff = "Keep Playbacks" }
  MA.pages = {}
  -- Timecode-Pool: Index nach Nummer, Children() wie in MA
  MA.tcs = setmetatable({}, { __index = { Children = function(self)
    local t = {} for _, v in pairs(self) do t[#t + 1] = v end return t
  end } })
  local pool = setmetatable({}, { __index = function(_, k)
    if k == "Children" then return function() local t = {} for _, s in pairs(MA.seqs) do t[#t + 1] = s end return t end end
    if k == "Create" then return function(_, no)
      local s = obj("Sequence", "Sequence " .. no, MA.seqpool); s.no = no
      s.kids = { obj("Cue", "OffCue", s), obj("Cue", "CueZero", s) }; s.kids[2].no = 0
      MA.seqs[no] = s
    end end
    return MA.seqs[k]
  end })
  MA.pool = pool
  MA.macros = {}
  MA.macropool = setmetatable({}, { __index = function(_, k)
    if k == "Children" then return function() local t = {} for _, m in pairs(MA.macros) do t[#t + 1] = m end return t end end
    if k == "Create" then return function(_, no) local m = obj("Macro", "Macro " .. no); m.no = no; MA.macros[no] = m end end
    return MA.macros[k]
  end })
  local function seq(no, name)
    local s = obj("Sequence", name, MA.seqpool); s.no = no
    s.kids = { obj("Cue", "OffCue", s), obj("Cue", "CueZero", s) }; s.kids[2].no = 0
    MA.seqs[no] = s
    return s
  end
  return seq
end

local tmp = (os.getenv("TMPDIR") or "/tmp"):gsub("/$", "")
_G.Printf, _G.ErrPrintf = function() end, function() end
_G.GetPath = function() return tmp end
_G.GetPathSeparator = function() return "/" end
_G.Version = function() return "2.5.1.0" end
_G.DataPool = function() return { Sequences = MA.pool, Timecodes = MA.tcs, Macros = MA.macropool, Pages = MA.pages } end
MA.KEYS = { Top = true, ["Go+"] = true, Goto = true, Temp = true, Flash = true, Swap = true, On = true, Off = true, Toggle = true }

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
-- wie MA beim Benennen (in onPC gemessen): diese Zeichen fallen still weg
local function ma_strip(s) return (s:gsub("[%.;%*,\\|{}&%$%?~]", "")) end
MA.tags = {}
_G.ShowData = function()
  return { Tags = { Children = function() return MA.tags end } }
end
local function seq_tags(q) local t = {} for nm in (q.props.Tags or ""):gmatch("([^,]+):%d") do t[#t + 1] = nm end return t end
_G.Cmd = function(c)
  MA.cmds[#MA.cmds + 1] = c
  local tg = c:match('^Store Tag "(.*)" /NoConfirm$')
  if tg then MA.tags[#MA.tags + 1] = { name = ma_strip(tg) } end
  local off, atag, ano = c:match('^Assign (O?f?f? ?)Tag "(.*)" At Sequence (%d+)$')
  if atag then
    local q = MA.seqs[tonumber(ano)]
    local known = false
    for _, t in ipairs(MA.tags) do if t.name == atag then known = true end end
    local list, out = seq_tags(q), {}
    for _, nm in ipairs(list) do if nm ~= atag then out[#out + 1] = nm .. ":0" end end
    if off == "" and known then out[#out + 1] = atag .. ":0" end
    q.props.Tags = table.concat(out, ",")
  end
  local pg = c:match("^Store Page (%d+)$")
  if pg and not MA.pages[tonumber(pg)] then local p = obj("Page", "Page " .. pg); p.no = tonumber(pg); MA.pages[p.no] = p end
  local asq, ap, an = c:match("^Assign Sequence (%d+) At Page (%d+)%.(%d+)$")
  if asq and MA.pages[tonumber(ap)] and MA.seqs[tonumber(asq)] then MA.put_exec(tonumber(ap), tonumber(an), MA.seqs[tonumber(asq)]) end
  local dp_, dn = c:match("^Delete Page (%d+)%.(%d+) /NC$")
  if dp_ and MA.pages[tonumber(dp_)] then
    local kids = MA.pages[tonumber(dp_)].kids
    for i = #kids, 1, -1 do if kids[i].no == tonumber(dn) then table.remove(kids, i) end end
  end
  local n = c:match("^Store Timecode (%d+)")
  if n then -- wie MA: Store übernimmt die Store Preferences des Users (Preferences and Timing → Timecodes)
    local t = obj("Timecode", "Timecode " .. n); t.no = tonumber(n); MA.tcs[tonumber(n)] = t
    for k, v in pairs(MA.store_prefs) do t.props[k] = v end
  end
  local tno, tlabel = c:match('^Label Timecode (%d+) "(.*)"$')
  if tno then MA.tcs[tonumber(tno)].name = ma_strip(tlabel) end
  local tno2, tcue, tprops = c:match('^Set Sequence (%d+) Cue ([%d%.]+) Property (.+)$')
  if tno2 and not MA.locked_times then
    for _, q in ipairs(MA.seqs[tonumber(tno2)].kids) do
      if q.no == math.floor(tonumber(tcue) * 1000 + 0.5) then
        local part = q.kids[1].props
        -- wie MA (onPC 2.5.1.1 gemessen): nur das erste Paar gilt; In bekommt den Wert, Out folgt In ("CueTiming")
        local k, v = tprops:match('^"(%w+)" ([%d%.]+)')
        if k == "CueFade" then part.CueInFade, part.CueOutFade = tonumber(v), "CueTiming" end
        if k == "CueDelay" then part.CueInDelay, part.CueOutDelay = tonumber(v), "CueTiming" end
        if k == "CueInFade" then part.CueInFade = tonumber(v) end
        if k == "CueInDelay" then part.CueInDelay = tonumber(v) end
      end
    end
  end
  local dno, dcue = c:match('^Delete Sequence (%d+) Cue ([%d%.]+) /NC$')
  if dno and not MA.locked_cues then
    local kids = MA.seqs[tonumber(dno)].kids
    for i = #kids, 1, -1 do if kids[i].no == math.floor(tonumber(dcue) * 1000 + 0.5) then table.remove(kids, i) end end
  end
  local sno, cno, clabel = c:match('^Label Sequence (%d+) Cue ([%d%.]+) "(.*)"$')
  if sno then
    for _, q in ipairs(MA.seqs[tonumber(sno)].kids) do if q.no == math.floor(tonumber(cno) * 1000 + 0.5) then q.name = ma_strip(clabel) end end
  else
    local sno2, slabel = c:match('^Label Sequence (%d+) "(.*)"$')
    if sno2 then MA.seqs[tonumber(sno2)].name = ma_strip(slabel) end
  end
end

-- Fake-LuaSocket: merkt sich Bindungen, liefert vorgegebene Pakete
local SOCK = { binds = {}, inbox = {}, sent = {}, busy = {} }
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


local M = { MA = MA, obj = obj, reset = reset, SOCK = SOCK }

function M.events_of(o)
  local out = {}
  local function walk(x) for _, c in ipairs(x.kids) do if c.class == "CmdEvent" then out[#out + 1] = c else walk(c) end end end
  walk(o)
  return out
end

function M.cues_of(s)
  local t = {}
  for _, c in ipairs(s.kids) do if c.no and c.no > 0 then t[#t + 1] = string.format("%g:%s:%s", c.no / 1000, c.name, tostring(c.props.Note)) end end
  return table.concat(t, " ")
end

-- Besitz-Notiz so, wie sie in der Show steht: "[ReaperSync:<ID>|<Projekt>|<Name>|<Tag>]"
function M.owner(o)
  local n = o.props.Note
  if type(n) ~= "string" then return nil end
  local id, project, name, tag = n:match("%[ReaperSync:([^|%]]*)|?([^|%]]*)|?([^|%]]*)|?([^%]]*)%]")
  if id and id ~= "" then return { id = id, project = project, name = name, tag = tag } end
  return nil
end

-- Track des Timecodes, der auf eine Sequenz zeigt
function M.track_for(tc, seq)
  for _, g in ipairs(tc.kids) do for _, t in ipairs(g.kids) do if t.props.Target == seq then return t end end end
end

-- Lädt das Plugin frisch (eigene Instanz, eigener Server-Zustand)
function M.load_plugin()
  REAPERSYNC_TEST = {}
  assert(loadfile("grandma3/ReaperSync.lua"))("ReaperSync", "ReaperSync", {}, nil)
  local P = REAPERSYNC_TEST
  REAPERSYNC_TEST = nil
  return P
end

return M
