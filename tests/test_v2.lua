-- lua tests/test_v2.lua   (aus dem Projektordner)
-- Kernlogik (Reaper-Seite) und grandMA3-Plugin gegen eine nachgebaute MA-API.

package.path = "reaper/?.lua;" .. package.path
local core = require("ma3ts.core")
local json = require("ma3ts.json")
package.preload["json"] = function() return json end

local passed, failed = 0, 0
local function check(c, msg) if c then passed = passed + 1 else failed = failed + 1; print("FAIL: " .. msg) end end
local function eq(a, b, msg) check(a == b, string.format("%s (erwartet %s, bekommen %s)", msg, tostring(b), tostring(a))) end
local function evs(b)
  local t = {}
  for _, e in ipairs(b.events) do t[#t + 1] = string.format("%.3f %s %s", e.t, e.trigger, e.on and "on" or "off") end
  return table.concat(t, ", ")
end

---------------------------------------------------------------- Bumps
do
  local map = {
    [0] = { seq = 25, trigger = "Top" }, [1] = { seq = 26, trigger = "Temp" },
    [2] = { seq = 27, trigger = "Flash", enabled = false }, [3] = { seq = 28, trigger = "Goto", cue = 3 },
    [4] = { seq = 29 },  -- ohne Trigger → ignoriert
  }
  local b, st = core.build_bumps({
    { pitch = 0, start = 1, stop = 1.2 }, { pitch = 1, start = 2, stop = 3 }, { pitch = 1, start = 3, stop = 4 },
    { pitch = 2, start = 5, stop = 6 }, { pitch = 3, start = 7, stop = 7.1 }, { pitch = 4, start = 8, stop = 9 },
    { pitch = 9, start = 8, stop = 9 },
  }, map)
  eq(#b, 3, "3 Bump-Sequenzen")
  eq(evs(b[1]), "1.000 Top on", "Top nur Press")
  eq(evs(b[2]), "2.000 Temp on, 2.980 Temp off, 3.000 Temp on, 4.000 Temp off", "Temp: Release vor erneutes Press")
  eq(b[3].seq, 28, "Goto-Sequenz")
  eq(b[3].cue, 3, "Goto-Cue")
  eq(st.unmapped, 3, "deaktiviert/ohne Trigger/ohne Mapping ignoriert")
  local b2 = core.build_bumps({ { pitch = 1, start = 1, stop = 5 }, { pitch = 1, start = 2, stop = 3 } }, map)
  eq(evs(b2[1]), "1.000 Temp on, 2.000 Temp on, 5.000 Temp off", "Überlappung: ein Release am Ende")
  local b3 = core.build_bumps({ { pitch = 0, start = 10.12345, stop = 11 } }, map, { time0 = 10 })
  eq(evs(b3[1]), "0.123 Top on", "time0 + Rundung")
end

---------------------------------------------------------------- Marker
do
  local m = core.prepare_markers({
    { id = "{B}", name = "zwei", t = 5, num = 2 }, { id = "{A}", name = " eins ", t = 1, num = 1 },
    { id = "{A}", name = "doppelt", t = 9 }, { id = "{C}", name = "", t = 7, num = 7 }, { id = "", name = "ohne id", t = 3 },
  }, { time0 = 0.5 })
  eq(#m, 3, "Duplikate und Marker ohne ID entfernt")
  eq(m[1].id, "{A}", "nach Zeit sortiert")
  eq(m[1].name, "eins", "Name getrimmt")
  eq(m[1].t, 0.5, "time0 abgezogen")
  eq(m[3].name, "Marker 7", "leerer Name → Marker <Nr>")
end

---------------------------------------------------------------- Follow-Marker
do
  local m = core.prepare_markers({ { id = "{A}", name = "Hit++", t = 1 }, { id = "{B}", name = "Drop ++", t = 2 },
    { id = "{C}", name = "Plus+", t = 3 }, { id = "{D}", name = "++", t = 4, num = 9 } })
  eq(m[1].name, "Hit", "Hit++ → Name Hit")
  eq(m[1].follow, true, "Hit++ → Follow")
  eq(m[2].name, "Drop", "Leerzeichen vor ++")
  eq(m[3].follow, nil, "einzelnes + ist kein Follow")
  eq(m[4].name, "Marker 9", "nur ++ → Marker <Nr> mit Follow")
  eq(m[4].follow, true, "nur ++ → Follow")
  local doc = core.make_doc({ tc_no = 1, main_seq = 5 }, m, {})
  eq(doc.main.markers[1].follow, true, "Follow im Dokument")
end

---------------------------------------------------------------- Dokument + Pakete
do
  local doc = core.make_doc({ tc_no = 2, tc_name = 'AMG "Reveal"', offset = 10800, duration = 262, main_seq = 39, main_name = "Main" },
    { { id = "{A}", name = "TC Start", t = 0 } }, { { seq = 25, events = { { t = 1, trigger = "Top", on = true } } } })
  eq(doc.v, 4, "Protokoll 4")
  eq(doc.tc.name, "AMG 'Reveal'", "Anführungszeichen ersetzt")
  eq(doc.main.trigger, "Go+", "Main-Trigger Standard Go+")
  eq(doc.bumps[1].ev[1][2], "Top", "Event-Trigger")
  local nd = core.make_doc({ tc_no = 2, project_id = "{P}", project_name = "Opening", main_seq = 9, main_name = "Main - Opening" }, {},
    { { seq = 25, name = "Clap", events = {} } })
  eq(nd.project.id, "{P}", "Projekt-ID im Dokument")
  eq(nd.bumps[1].name, "Clap - Opening", "Bump-Name: Projekt hinten")
  eq(core.seq_name("Main", "Opening"), "Main - Opening", "Main-Name: Projekt hinten")
  eq(core.seq_name("Main", ""), "Main", "ohne Projektname nur der Name")
  eq(core.make_doc({ tc_no = 1, project_id = "{P}", project_name = "O", tag = ' Show "A" ' }, nil, {}).tag, "Show 'A'", "Tag im Dokument, bereinigt")
  eq(core.make_doc({ tc_no = 1, project_id = "{P}", project_name = "O", tag = "" }, nil, {}).tag, nil, "leerer Tag fehlt im Dokument")
  eq(nd.bumps[1].note, "Clap", "reiner Notenname zusätzlich")
  local big = { v = 2, tc = { no = 1 }, bumps = { { seq = 1, ev = {} } } }
  for i = 1, 3000 do big.bumps[1].ev[i] = { i * 0.1, "Temp", i % 2 } end
  local text = json.encode(big)
  local parts = core.chunks(text)
  check(#parts > 3, "großes Dokument in mehrere Pakete")
  for _, p in ipairs(parts) do check(#p <= core.CHUNK, "Paketgröße") end
  eq(table.concat(parts), text, "Pakete ergeben wieder das Dokument")
  eq(core.format_tc(10800 + 67.937, 25), "03:01:07:23", "format_tc")
  eq(core.parse_tc("03:00:00:00"), 10800, "parse_tc")
end

---------------------------------------------------------------- MA-Mock
local MA = {}
local uid = 0
local function obj(class, name, parent)
  uid = uid + 1
  local o = { class = class, name = name, kids = {}, parent = parent, props = {}, uid = uid }
  local mt = {}
  function o:Count() return #self.kids end
  function o:Children() return self.kids end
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
    else self.props[k] = v end
  end
  local function new_child(self, cls, at)
    local c = obj(cls, cls .. " " .. (#self.kids + 1), self)
    if cls == "TrackGroup" then c:Append("MarkerTrack"); c:Append("Track") end -- MA-Standardinhalt
    if cls == "Cue" then c.no = ((self.kids[#self.kids] and self.kids[#self.kids].no or 0) // 1000 + 1) * 1000 end
    if at then table.insert(self.kids, at, c) else self.kids[#self.kids + 1] = c end
    return c
  end
  function o:Append(cls) return new_child(self, cls) end
  function o:Insert(i) local c = new_child(self, "Cue", i); c.no = -1000; return c end
  function o:Import(dir, file)
    local fh = io.open(dir .. "/" .. file); local xml = fh:read("a"); fh:close()
    MA.imports = MA.imports + 1
    local stack, depth = { self }, 0
    for close, tag, attrs, selfclose in xml:gmatch("<(/?)([%w]+)([^>]-)(/?)>") do
      if tag ~= "GMA3" and tag ~= "xml" then
        if close == "/" then table.remove(stack)
        else
          local at = {}
          for k, v in attrs:gmatch('(%w+)="([^"]*)"') do at[k] = v end
          depth = depth + 1
          local target
          if depth == 1 then target = self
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
  MA.seqs, MA.tcs, MA.cmds, MA.imports, MA.tags = {}, {}, {}, 0, {}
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
_G.DataPool = function() return { Sequences = MA.pool, Timecodes = MA.tcs, Macros = MA.macropool } end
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
  local n = c:match("^Store Timecode (%d+)")
  if n then local t = obj("Timecode", "Timecode " .. n); t.no = tonumber(n); MA.tcs[tonumber(n)] = t end
  local tno, tlabel = c:match('^Label Timecode (%d+) "(.*)"$')
  if tno then MA.tcs[tonumber(tno)].name = ma_strip(tlabel) end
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

REAPERSYNC_TEST = {}
assert(loadfile("grandma3/ReaperSync.lua"))("ReaperSync", "ReaperSync", {}, nil)
local P = REAPERSYNC_TEST
-- Tests der Sync-Logik: Standardprojekt mit Übernahme; der Besitz-Schutz hat einen eigenen Abschnitt
local raw_apply = P.apply
P.apply = function(d)
  d.project = d.project or { id = "{TEST}", name = "Test" }
  if d.takeover == nil then d.takeover = true end
  return raw_apply(d)
end

local function cues_of(s)
  local t = {}
  for _, c in ipairs(s.kids) do if c.no and c.no > 0 then t[#t + 1] = string.format("%g:%s:%s", c.no / 1000, c.name, tostring(c.props.Note)) end end
  return table.concat(t, " ")
end
local function events_of(o)
  local out = {}
  local function walk(x) for _, c in ipairs(x.kids) do if c.class == "CmdEvent" then out[#out + 1] = c else walk(c) end end end
  walk(o)
  return out
end

---------------------------------------------------------------- choose_number / parse_ma_time
eq(P.choose_number(0, nil, {}), 1, "erste freie Nummer")
eq(P.choose_number(1, 2, {}), 1.1, "zwischen 1 und 2 → 1.1")
eq(P.choose_number(1, 1.1, {}), 1.01, "zwischen 1 und 1.1 → 1.01")
eq(P.choose_number(1, 3, { [2000] = true }), 1.1, "2 belegt → 1.1")
eq(P.choose_number(1, 1.001, {}), nil, "keine Lücke")
eq(P.parse_ma_time("3h00m00:00"), 10800, "Offset mit Frames")
eq(P.parse_ma_time("1m07.917"), 67.917, "m/s")

---------------------------------------------------------------- Neuer Timecode, neue Main-Sequenz
do
  local seq = reset()
  seq(25, "Kick 1")
  local markers = { { id = "{A}", name = "TC Start", t = 0 }, { id = "{B}", name = "small swall", t = 3.085 }, { id = "{C}", name = "Beat", t = 9 } }
  local doc = { v = 2, tc = { no = 60, name = "Test", offset = 10800, duration = 100 },
    main = { seq = 40, name = "Main", trigger = "Go+", markers = markers },
    bumps = { { seq = 25, ev = { { 1, "Top", 1 } } }, { seq = 41, ev = { { 2, "Temp", 1 }, { 3, "Temp", 0 } } }, { seq = 40, ev = { { 5, "Top", 1 } } } } }
  local r = P.apply(doc)
  eq(r.ok, true, "Sync ok: " .. tostring(r.msg))
  eq(cues_of(MA.seqs[40]), "1:TC Start:RS:{A} 2:small swall:RS:{B} 3:Beat:RS:{C}", "Main-Cues mit Notiz")
  eq(r.cues["{B}"], "2", "Cue-Nummer zurückgemeldet")
  local tc = MA.tcs[60]
  local g = tc.kids[1]
  local named = {}
  for _, t in ipairs(g.kids) do named[t.name] = t end
  check(named["Main"] and #events_of(named["Main"]) == 3, "Main-Track mit 3 Events")
  eq(events_of(named["Main"])[2].props.CueDestination, MA.seqs[40].kids[4], "Cue-Destination auf Cue 2")
  check(named["Kick 1"] and #events_of(named["Kick 1"]) == 1, "Bump Kick")
  check(named["Sequence 41"] ~= nil, "fehlende Sequenz 41 per Create angelegt")
  local empty_default = 0
  for _, t in ipairs(g.kids) do if t.class == "Track" and not t.props.Target then empty_default = empty_default + 1 end end
  eq(empty_default, 0, "leerer Standard-Track wiederverwendet")
  check(r.warnings[1] and r.warnings[1]:find("Main-Sequenz", 1, true), "Bump auf Main-Sequenz abgelehnt")
  for _, c in ipairs(MA.cmds) do check(not c:find("^Store Sequence"), "keine Sequenz per Store: " .. c) end

  -- zweiter Sync: B umbenannt, C verschoben, neuer Marker E zwischen A und B, A gelöscht
  doc.main.markers = { { id = "{E}", name = "NEU", t = 1 }, { id = "{B}", name = "small swall RENAMED", t = 3.085 }, { id = "{C}", name = "Beat", t = 20 } }
  doc.bumps = { doc.bumps[1] }
  local r2 = P.apply(doc)
  eq(r2.ok, true, "zweiter Sync ok: " .. tostring(r2.msg))
  eq(cues_of(MA.seqs[40]), "0.1:NEU:RS:{E} 1:TC Start:RS:{A} 2:small swall RENAMED:RS:{B} 3:Beat:RS:{C}", "Cues stabil, neuer Cue 0.1 vor B, Umbenennung")
  eq(r2.stats.main.orphaned, 1, "gelöschter Marker: Cue bleibt (verwaist)")
  eq(#events_of(named["Main"]), 3, "Main-Track ersetzt")
  eq(events_of(named["Main"])[3].time, "20.000", "verschobener Marker")
  eq(#events_of(named["Sequence 41"]), 0, "nicht mehr gesendeter Bump geleert")
  eq(#g.kids, 4, "keine doppelten Tracks (Marker + 3)")
end

---------------------------------------------------------------- Follow-Cues
do
  local seq = reset()
  local main = seq(40, "Main")
  local function cue(no, name) local c = obj("Cue", name, main); c.no = no * 1000; main.kids[#main.kids + 1] = c; return c end
  local markers = { { id = "{A}", name = "Intro", t = 0 }, { id = "{B}", name = "Hit", t = 5, follow = true }, { id = "{C}", name = "Outro", t = 9 } }
  local doc = { v = 2, tc = { no = 60, name = "T", offset = 0, duration = 20 }, main = { seq = 40, trigger = "Go+", markers = markers }, bumps = {} }
  local r = P.apply(doc)
  eq(r.ok, true, "Sync mit Follow ok: " .. tostring(r.msg))
  eq(cues_of(main), "1:Intro:RS:{A} 2:Hit:RS:{B} 2.1:++Hit:RS:{B}+F 3:Outro:RS:{C}", "Follow-Cue 2.1 \"++Hit\"")
  local f
  for _, c in ipairs(main.kids) do if c.no == 2100 then f = c end end
  eq(f and f.props.TrigType, "Follow", "Trigger Follow gesetzt")
  eq(r.cues["{B}"], "2 → 2.1", "Rückmeldung Cue + Follow")
  eq(#r.warnings, 0, "keine Hinweise")
  local n = #main.kids
  P.apply(doc)
  eq(#main.kids, n, "erneuter Sync: keine doppelten Cues")
  -- Marker umbenannt: Follow-Cue folgt dem Namen
  markers[2].name = "Big Hit"
  P.apply(doc)
  check(cues_of(main):find("2.1:++Big Hit", 1, true), "Follow-Cue umbenannt")
  -- ++ entfernt: Follow-Cue bleibt (verwaist)
  markers[2].follow = nil
  local r3 = P.apply(doc)
  eq(r3.stats.main.orphaned, 1, "Follow-Cue ohne ++ verwaist")
end
do
  local seq = reset()
  local main = seq(40, "Main")
  local function cue(no, name) local c = obj("Cue", name, main); c.no = math.floor(no * 1000 + 0.5); main.kids[#main.kids + 1] = c; return c end
  local c11 = cue(11, "Hit"); c11.props.Note = "RS:{B}"
  cue(11.1, "eigener Cue")
  cue(12, "Weiter"); main.kids[#main.kids].props.Note = "RS:{C}"
  local doc = { v = 2, tc = { no = 61, name = "T", offset = 0, duration = 20 },
    main = { seq = 40, trigger = "Go+", markers = { { id = "{B}", name = "Hit", t = 1, follow = true }, { id = "{C}", name = "Weiter", t = 2 } } }, bumps = {} }
  P.apply(doc)
  check(cues_of(main):find("11.01:++Hit:RS:{B}+F", 1, true), "11.1 belegt → Follow 11.01")
  local main2 = seq(41, "Main2")
  local function cue2(no) local c = obj("Cue", "x", main2); c.no = math.floor(no * 1000 + 0.5); main2.kids[#main2.kids + 1] = c; return c end
  cue2(11).props.Note = "RS:{X}"; cue2(11.1); cue2(11.01); cue2(11.05).props.Note = "RS:{Y}"
  local r = P.apply({ v = 2, tc = { no = 62, name = "T", offset = 0, duration = 20 },
    main = { seq = 41, trigger = "Go+", markers = { { id = "{X}", name = "A", t = 1, follow = true }, { id = "{Y}", name = "B", t = 2 } } }, bumps = {} })
  check(cues_of(main2):find("11.001:++A", 1, true), "11.1 und 11.01 belegt → 11.001")
end

---------------------------------------------------------------- Vorhandener Timecode des Users
do
  local seq = reset()
  local master, kick, snare = seq(39, "AMG Master"), seq(25, "Kick 1"), seq(26, "Snare 1")
  Cmd("Store Timecode 2 /NoConfirm")
  local tc = MA.tcs[2]; tc.name = "AMG Reveal"; tc.props.OffsetTCSlot = "3h00m00:00"
  local g = obj("TrackGroup", "MArkers", tc); tc.kids = { g }
  g:Append("MarkerTrack")
  local function user_track(s, n)
    local t = g:Append("Track"); t.name = "<" .. s.name .. ">"; t.props.Target = s
    local sub = t:Append("TimeRange"):Append("CmdSubTrack")
    for i = 1, n do sub:Append("CmdEvent").time = tostring(i) end
    return t
  end
  local mt, kt, st = user_track(master, 56), user_track(kick, 36), user_track(snare, 0)
  local doc = { v = 2, tc = { no = 2, name = "AMG Reveal", offset = 10800, duration = 262 },
    bumps = { { seq = 25, ev = { { 67.937, "Temp", 1 }, { 68.2, "Temp", 0 } } }, { seq = 26, ev = { { 68.604, "Top", 1 } } } } }
  local r = P.apply(doc)
  eq(r.ok, true, "Sync in vorhandenen Timecode ok: " .. tostring(r.msg))
  eq(#events_of(mt), 56, "Master-Track (MArkers) unverändert")
  eq(#events_of(kt), 2, "Kick: Aufnahme ersetzt")
  eq(events_of(kt)[2].props.Status, "Off", "Kick: Release")
  eq(#events_of(st), 1, "vorbereiteter Snare-Track befüllt")
  eq(#tc.kids, 1, "keine neue TrackGroup")
  eq(kt.name, "<Kick 1>", "Trackname bleibt")
  eq(mt.props.Note, nil, "Master nicht markiert")
  tc.props.OffsetTCSlot = "2h59m00:00"
  P.apply(doc)
  eq(events_of(kt)[1].time, "2m07.937", "abweichender Offset ausgeglichen")
end

---------------------------------------------------------------- Protokoll: Pakete, Duplikate, Fehler
do
  reset()
  local sent = {}
  P.server.sock = { sendto = function(_, data) sent[#sent + 1] = json.decode(data) end }
  P.handle(json.encode({ t = "hello", v = 2 }), "1.2.3.4", 5)
  eq(sent[1].t, "hello", "hello beantwortet")
  eq(sent[1].plugin, "3.3.0", "Plugin-Version")
  local doc = json.encode({ v = 4, project = { id = "{P}", name = "x" }, tc = { no = 9, name = "x", offset = 0, duration = 10 }, bumps = {} })
  local parts = core.chunks(doc, 20)
  for i = #parts, 1, -1 do P.handle(json.encode({ t = "sync", id = "abc", i = i, n = #parts, d = parts[i] }), "1.2.3.4", 5) end
  eq(sent[#sent].t, "result", "Ergebnis nach letztem Paket (Reihenfolge egal)")
  eq(sent[#sent].ok, true, "Sync aus Teilen ok")
  local n_imports = MA.imports
  P.handle(json.encode({ t = "sync", id = "abc", i = 1, n = #parts, d = parts[1] }), "1.2.3.4", 5)
  eq(MA.imports, n_imports, "Wiederholung desselben Syncs wird nicht erneut angewendet")
  eq(sent[#sent].id, "abc", "zwischengespeichertes Ergebnis erneut gesendet")
  P.handle(json.encode({ t = "sync", id = "v1", i = 1, n = 1, d = json.encode({ v = 2 }) }), "1.2.3.4", 5)
  eq(sent[#sent].ok, false, "falsche Protokollversion abgelehnt")
  P.handle("kein json", "1.2.3.4", 5)
  check(true, "kaputtes Paket ignoriert")
end

---------------------------------------------------------------- Netzwerk-Dialog und Einstellungen
do
  reset()
  local VARS = {}
  _G.GlobalVars = function() return VARS end
  _G.GetVar = function(v, k) return v[k] end
  _G.SetVar = function(v, k, x) v[k] = x end
  _G.Time = function() return os.clock() end
  local boxes, answers = {}, {}
  _G.MessageBox = function(t) boxes[#boxes + 1] = t; return table.remove(answers, 1) end

  local ifs = P.local_interfaces()
  local ips = {}
  for _, it in ipairs(ifs) do ips[#ips + 1] = it.ip end
  eq(table.concat(ips, " "), "0.0.0.0 192.168.1.11 10.0.0.5 127.0.0.1", "Interfaces: alle, Hostname, Standardroute, lokal")

  -- Dialog-Ergebnis übernehmen
  local ok, e = P.apply_dialog({ inputs = { ["Port"] = "99999", ["Eigene IP"] = "", ["Nur von Reaper-IP"] = "" }, selectors = { Interface = 1 } }, ifs)
  eq(ok, false, "ungültiger Port abgelehnt")
  ok = P.apply_dialog({ inputs = { ["Port"] = "9400", ["Eigene IP"] = "", ["Nur von Reaper-IP"] = "192.168.1.20" }, selectors = { Interface = 2 } }, ifs)
  eq(ok, true, "gültige Eingabe übernommen")
  eq(P.CFG.BIND_IP, "192.168.1.11", "Interface aus Auswahl")
  eq(P.CFG.PORT, 9400, "Port übernommen")
  eq(VARS.ReaperSync_Port, "9400", "Port in Show gespeichert")
  eq(VARS.ReaperSync_AllowIP, "192.168.1.20", "Reaper-IP-Filter gespeichert")
  ok = P.apply_dialog({ inputs = { ["Port"] = "9400", ["Eigene IP"] = "10.1.2.3", ["Nur von Reaper-IP"] = "" }, selectors = { Interface = 2 } }, ifs)
  eq(P.CFG.BIND_IP, "10.1.2.3", "eigene IP schlägt Auswahl")
  ok, e = P.apply_dialog({ inputs = { ["Port"] = "9400", ["Eigene IP"] = "10.1.2", ["Nur von Reaper-IP"] = "" }, selectors = {} }, ifs)
  eq(ok, false, "ungültige eigene IP abgelehnt")

  -- Einstellungen aus der Show laden
  P.CFG.PORT, P.CFG.BIND_IP = 1, "1.1.1.1"
  P.load_settings()
  eq(P.CFG.PORT, 9400, "Port aus Show geladen")
  eq(P.CFG.BIND_IP, "10.1.2.3", "Interface aus Show geladen")

  -- Start über den Dialog, dann Neu-Binden im laufenden Betrieb, dann Stop
  VARS.ReaperSync_BindIP = "0.0.0.0"; VARS.ReaperSync_AllowIP = ""
  answers[1] = { success = true, result = 1, inputs = { ["Port"] = "9300", ["Eigene IP"] = "", ["Nur von Reaper-IP"] = "" }, selectors = { Interface = 1 } }
  local co = coroutine.create(function() P.Main(nil, nil) end)
  assert(coroutine.resume(co))
  eq(P.server.running, true, "Server über Dialog gestartet")
  eq(SOCK.binds[#SOCK.binds], "0.0.0.0:9300", "auf 0.0.0.0:9300 gebunden")
  eq(boxes[1].commands[1].name, "Server starten", "Dialog bietet Start an")
  SOCK.inbox[1] = { json.encode({ t = "hello", v = 2 }), "192.168.1.20", 5555 }
  assert(coroutine.resume(co))
  eq(P.server.last_client and P.server.last_client.ip, "192.168.1.20", "letzter Kontakt gemerkt")
  -- zweiter Dialog während der Server läuft: Port ändern
  answers[1] = { success = true, result = 1, inputs = { ["Port"] = "9301", ["Eigene IP"] = "", ["Nur von Reaper-IP"] = "" }, selectors = { Interface = 1 } }
  P.Main(nil, nil)
  check(boxes[2].message:find("läuft auf 0.0.0.0:9300", 1, true), "Status im Dialog")
  check(boxes[2].message:find("192.168.1.20", 1, true), "letzter Reaper im Dialog")
  eq(boxes[2].commands[2].name, "Server stoppen", "Dialog bietet Stoppen an")
  assert(coroutine.resume(co))
  eq(P.server.bound.port, 9301, "neu gebunden ohne Neustart")
  -- Port belegt: bleibt auf altem Port
  SOCK.busy["0.0.0.0:9302"] = true
  answers[1] = { success = true, result = 1, inputs = { ["Port"] = "9302", ["Eigene IP"] = "", ["Nur von Reaper-IP"] = "" }, selectors = { Interface = 1 } }
  P.Main(nil, nil)
  assert(coroutine.resume(co))
  eq(P.server.bound.port, 9301, "belegter Port: alter Port bleibt")
  -- IP-Filter: fremde Pakete ignorieren
  P.CFG.ALLOW_IP = "192.168.1.20"
  local before = #SOCK.sent
  SOCK.inbox[1] = { json.encode({ t = "hello", v = 2 }), "192.168.1.99", 5555 }
  assert(coroutine.resume(co))
  eq(#SOCK.sent, before, "Paket von fremder IP ignoriert")
  P.CFG.ALLOW_IP = ""
  -- Stoppen über den Dialog
  answers[1] = { success = true, result = 2 }
  P.Main(nil, nil)
  assert(coroutine.resume(co))
  eq(coroutine.status(co), "dead", "Server-Schleife beendet")
  eq(P.server.running, false, "Server gestoppt")
  -- START ohne Dialog
  local n_boxes = #boxes
  local co2 = coroutine.create(function() P.Main(nil, "START") end)
  assert(coroutine.resume(co2))
  eq(#boxes, n_boxes, "START öffnet keinen Dialog")
  eq(P.server.running, true, "START startet Server")
  P.Main(nil, "STOP"); coroutine.resume(co2)
  eq(P.server.running, false, "STOP beendet")
end

---------------------------------------------------------------- Neue Bump-Sequenz bekommt den Notennamen
do
  local b = core.build_bumps({ { pitch = 3, start = 1, stop = 2 }, { pitch = 4, start = 1, stop = 2, label = "aus Note" } },
    { [3] = { seq = 44, trigger = "Top", label = 'Boom1-3' }, [4] = { seq = 26, trigger = "Top" } })
  eq(b[2].name, "Boom1-3", "Name aus Mapping")
  eq(b[1].name, "aus Note", "Name aus der Note, wenn im Mapping keiner steht")
  local doc = core.make_doc({ tc_no = 60 }, nil, b)
  eq(doc.bumps[2].name, "Boom1-3", "Name im Dokument")

  local seq = reset()
  seq(26, "Snare 1")  -- existiert schon
  local r = P.apply(doc)
  eq(r.ok, true, "Sync ok: " .. tostring(r.msg))
  eq(MA.seqs[44] and MA.seqs[44].name, "Boom1-3", "neue Sequenz 44 heißt Boom1-3")
  eq(MA.seqs[26].name, "Snare 1", "bestehende Sequenz nicht umbenannt")
  check(r.msg:find("benannt: 44 Boom1-3", 1, true), "Meldung nennt benannte Sequenz")

  -- Sequenz existiert schon unbenannt ("Sequence 12", z. B. von einem früheren Sync): bekommt jetzt den Namen
  local seq2 = reset()
  seq2(12, "Sequence 12"); seq2(13, "Mein Clap")
  local b2 = core.build_bumps({ { pitch = 0, start = 1, stop = 2 }, { pitch = 1, start = 1, stop = 2 } },
    { [0] = { seq = 12, trigger = "Go+", label = "Hearbeat 1" }, [1] = { seq = 13, trigger = "Top", label = "Clap" } })
  local r2 = P.apply(core.make_doc({ tc_no = 60 }, nil, b2))
  eq(MA.seqs[12].name, "Hearbeat 1", "unbenannte Sequence 12 bekommt den Notennamen")
  eq(MA.seqs[13].name, "Mein Clap", "selbst benannte Sequenz bleibt")
  eq(#r2.warnings, 0, "keine Hinweise")
end

---------------------------------------------------------------- TC-Slot und Offset TC Slot
do
  local d = core.make_doc({ tc_no = 2, offset = 14400, tc_slot = "1", slot_offset = 14400 }, nil, {})
  eq(d.tc.slot, "1", "Slot im Dokument")
  eq(d.tc.slot_offset, 14400, "Slot-Offset im Dokument")
  eq(core.make_doc({ tc_no = 2 }, nil, {}).tc.slot, nil, "ohne Auswahl kein Slot")

  local seq = reset()
  seq(25, "Kick 1")
  Cmd("Store Timecode 2 /NoConfirm")
  local tc = MA.tcs[2]; tc.props.OffsetTCSlot = "3h00m00:00"; tc.props.TCSlot = "-1"
  local g = obj("TrackGroup", "G", tc); tc.kids = { g }
  local ev = { { 10, "Top", 1 } }
  -- Slot 1 + Offset = Startzeit (4h): Offset wird gesetzt, Events nicht verschoben
  local r = P.apply({ v = 2, tc = { no = 2, name = "x", offset = 14400, duration = 100, slot = "1", slot_offset = 14400 }, bumps = { { seq = 25, ev = ev } } })
  eq(tc.props.TCSlot, "1", "Slot 1 = MA-Wert 1")
  eq(P.parse_ma_time(tc.props.OffsetTCSlot), 14400, "Offset 4h gesetzt")
  eq(#r.warnings, 0, "keine Hinweise: " .. table.concat(r.warnings, " / "))
  check(r.msg:find("Slot 1, Offset 4h00m00.000", 1, true), "Meldung nennt Slot und Offset")
  local function first_event()
    for _, gg in ipairs(tc.kids) do for _, t in ipairs(gg.kids) do if t.props.Target == MA.seqs[25] then return events_of(t)[1] end end end
  end
  local e1 = first_event()
  eq(e1 and e1.time, "10.000", "Event nicht verschoben")
  -- eigener Offset 3h59m00 bei TC-Start 4h: Events um 60 s nach hinten
  P.apply({ v = 2, tc = { no = 2, name = "x", offset = 14400, duration = 100, slot = "internal", slot_offset = 14340 }, bumps = { { seq = 25, ev = ev } } })
  eq(tc.props.TCSlot, "-1", "Internal = -1")
  e1 = first_event()
  eq(e1 and e1.time, "1m10.000", "eigener Offset: Event verschoben")
  -- Unverändert: nichts gesetzt
  tc.props.TCSlot = "5"
  P.apply({ v = 2, tc = { no = 2, name = "x", offset = 14340, duration = 100 }, bumps = { { seq = 25, ev = ev } } })
  eq(tc.props.TCSlot, "5", "Slot unverändert")
  -- an der MA-Oberfläche abgelesen: 254 No Slot, 255 Internal, 256 Selected, n TCSlot n
  eq(P.slot_matches("255", "internal"), true, "Internal als 255 erkannt")
  eq(P.slot_matches("256", "selected"), true, "Selected als 256 erkannt")
  eq(P.slot_matches("254", "internal"), false, "No Slot ist nicht Internal")
  eq(P.slot_matches("255", "selected"), false, "Internal ist nicht Selected")
  eq(P.slot_matches("1", "1"), true, "Slot 1 als 1 erkannt")
  eq(P.slot_matches("3", "3"), true, "Slot 3 als 3 erkannt")
  eq(P.slot_label("1"), "Slot 1", "Anzeige Slot 1")
  eq(P.slot_label("16"), "Slot 16", "Anzeige Slot 16")
  eq(P.slot_matches("256", "1"), false, "Selected ist nicht Slot 1")
  -- was das Plugin wirklich setzt: Selected darf nie als Internal landen
  local d2 = { v = 3, project = { id = "{TEST}", name = "Test" }, tc = { no = 2, name = "AMG Reveal", offset = 0, duration = 10, slot = "selected" }, bumps = {} }
  P.apply(d2); eq(tc.props.TCSlot, "0", "Selected setzt Wert 0")
  d2.tc.slot = "internal"; P.apply(d2); eq(tc.props.TCSlot, "-1", "Internal setzt Wert -1")
  d2.tc.slot = "16"; P.apply(d2); eq(tc.props.TCSlot, "16", "Slot 16 setzt Wert 16")
end

---------------------------------------------------------------- Projekt-Besitz (Fall aus der Zeiss-Show)
do
  local seq = reset()
  local OPENING = { id = "{OPENING}", name = "Opening" }
  local LASER = { id = "{LASER}", name = "Laser" }
  local function doc(project, tc_no, main_no, markers, bumps)
    return { v = 3, project = project, takeover = false, tc = { no = tc_no, name = project.name, offset = 0, duration = 100 },
      main = main_no and { seq = main_no, name = "Main - " .. project.name, trigger = "Go+", markers = markers } or nil,
      bumps = bumps or {} }
  end
  local m1 = { { id = "{A}", name = "Start", t = 0 }, { id = "{B}", name = "Hit", t = 5 } }
  local bump = { { seq = 12, name = "Clap - Opening", note = "Clap", ev = { { 1, "Top", 1 } } } }

  -- Opening richtet sich ein: alles neu, gehört Opening, Namen nach Schema
  local r = P.apply(doc(OPENING, 1, 11, m1, bump))
  eq(r.ok, true, "Opening ok: " .. tostring(r.msg))
  eq(MA.tcs[1].name, "Opening", "Timecode heißt wie das Projekt")
  eq(MA.seqs[11].name, "Main - Opening", "Main heißt Main - Opening")
  eq(MA.seqs[12].name, "Clap - Opening", "Bump heißt Clap - Opening")
  eq(P.read_owner(MA.tcs[1]).id, "{OPENING}", "Timecode gehört Opening")
  eq(P.read_owner(MA.seqs[11]).id, "{OPENING}", "Main gehört Opening")
  eq(P.read_owner(MA.seqs[12]).id, "{OPENING}", "Bump gehört Opening")
  local function main_track(tcno, sq)
    for _, g in ipairs(MA.tcs[tcno].kids) do for _, t in ipairs(g.kids) do if t.props.Target == MA.seqs[sq] then return t end end end
  end
  eq(#events_of(main_track(1, 11)), 2, "Main-Track Opening hat 2 Events")
  local n_cues = #MA.seqs[11].kids

  -- Genau der Fehler aus der Show: Laser ohne Marker mit den Zielen von Opening
  local before_cmds = #MA.cmds
  local c = P.apply(doc(LASER, 1, 11, {}, {}))
  eq(c.ok, false, "Laser auf Opening-Timecode abgelehnt")
  eq(c.conflict, true, "als Konflikt gemeldet")
  eq(c.conflicts[1].owner, "Opening", "Konflikt nennt den Besitzer")
  check(c.msg:find("nichts geändert", 1, true), "Meldung sagt: nichts geändert")
  eq(#events_of(main_track(1, 11)), 2, "Main-Events von Opening bleiben")
  eq(#MA.seqs[11].kids, n_cues, "keine fremden Cues")
  eq(#MA.cmds, before_cmds, "kein einziger MA-Befehl")

  -- Laser in eigenen Timecode, aber fremde Main-Sequenz: ebenfalls abgelehnt, nichts angelegt
  local c2 = P.apply(doc(LASER, 2, 11, m1, {}))
  eq(c2.conflict, true, "fremde Main-Sequenz abgelehnt")
  eq(MA.tcs[2], nil, "Timecode 2 wurde nicht angelegt")
  -- fremde Bump-Sequenz: ebenfalls
  local c3 = P.apply(doc(LASER, 2, nil, nil, { { seq = 12, name = "X - Laser", note = "X", ev = { { 1, "Top", 1 } } } }))
  eq(c3.conflict, true, "fremde Bump-Sequenz abgelehnt")

  -- Laser mit eigenen Zielen läuft und berührt Opening nicht
  local r2 = P.apply(doc(LASER, 2, 21, m1, {}))
  eq(r2.ok, true, "Laser mit eigenen Zielen ok: " .. tostring(r2.msg))
  eq(MA.seqs[21].name, "Main - Laser", "Main - Laser")
  eq(#events_of(main_track(1, 11)), 2, "Opening weiter unberührt")

  -- Aufräumen nur eigene Tracks: fremder Track im selben Timecode bleibt nach Übernahme stehen
  local d4 = doc(LASER, 1, nil, nil, { { seq = 22, name = "Y - Laser", note = "Y", ev = { { 2, "Top", 1 } } } })
  d4.takeover = true
  local r4 = P.apply(d4)
  eq(r4.ok, true, "Übernahme ok")
  eq(P.read_owner(MA.tcs[1]).id, "{LASER}", "Timecode 1 übernommen")
  eq(#events_of(main_track(1, 11)), 2, "Tracks des alten Besitzers werden nicht geleert")

  -- Projekt umbenannt: alles Verwaltete zieht mit
  local d5 = doc(OPENING, 3, 31, m1, { { seq = 32, name = "Clap - Show", note = "Clap", ev = { { 1, "Top", 1 } } } })
  OPENING.name = "Show"; d5.main.name = "Main - Show"; d5.tc.name = "Show"
  P.apply(d5)
  eq(MA.seqs[31].name, "Main - Show", "neu")
  OPENING.name = "Finale"; d5.main.name = "Main - Finale"; d5.tc.name = "Finale"
  d5.bumps[1].name = "Clap - Finale"
  P.apply(d5)
  eq(MA.seqs[31].name, "Main - Finale", "Main zieht beim Umbenennen mit")
  eq(MA.seqs[32].name, "Clap - Finale", "Bump zieht mit")
  eq(MA.tcs[3].name, "Finale", "Timecode zieht mit")

  -- von MA eindeutig gemachter Name ("Finale#2") zieht beim Umbenennen trotzdem mit
  MA.tcs[3].name = "Finale#2"
  OPENING.name = "Finale2"; d5.tc.name = "Finale2"; d5.main.name = "Main - Finale2"; d5.bumps[1].name = "Clap - Finale2"
  P.apply(d5)
  eq(MA.tcs[3].name, "Finale2", "eindeutig gemachter Name zieht mit")
  OPENING.name = "Finale"; d5.tc.name = "Finale"; d5.main.name = "Main - Finale"; d5.bumps[1].name = "Clap - Finale"
  P.apply(d5)
  -- von Hand umbenannt: bleibt; "Alle Namen neu setzen" überschreibt
  Cmd('Label Sequence 32 "Mein Clap"')
  P.apply(d5)
  eq(MA.seqs[32].name, "Mein Clap", "Handname bleibt")
  d5.force_names = true
  P.apply(d5)
  eq(MA.seqs[32].name, "Clap - Finale", "Alle Namen neu setzen")
  d5.force_names = nil

  -- eigener Notiztext bleibt neben der ID
  MA.seqs[32].props.Note = "Mein Text\n" .. MA.seqs[32].props.Note
  P.apply(d5)
  check(MA.seqs[32].props.Note:find("Mein Text", 1, true), "eigener Notiztext bleibt")
  eq(P.read_owner(MA.seqs[32]).id, "{OPENING}", "ID weiter lesbar")
  local _, marks = MA.seqs[32].props.Note:gsub("%[ReaperSync:", "")
  eq(marks, 1, "ID nur einmal in der Notiz")

  -- vorhandene, noch niemandem gehörende Show-Objekte
  local seq2 = reset()
  Cmd("Store Timecode 5 /NoConfirm")
  local tc5 = MA.tcs[5]
  local g5 = tc5:Append("TrackGroup")
  local sub = g5:Append("Track"):Append("TimeRange"):Append("CmdSubTrack"); sub:Append("CmdEvent").time = "1"
  local u = P.apply(doc(OPENING, 5, nil, nil, {}))
  eq(u.conflict, true, "fremder Timecode mit Inhalt ohne Besitzer: erst fragen")
  eq(u.conflicts[1].owner, nil, "noch keinem Projekt zugeordnet")
  local ms = seq2(40, "Eigene Main")
  local cue = obj("Cue", "Programmiert", ms); cue.no = 1000; ms.kids[#ms.kids + 1] = cue
  eq(P.apply(doc(OPENING, 6, 40, m1, {})).conflict, true, "programmierte Sequenz ohne Besitzer: erst fragen")
  -- Altbestand mit eigenen Marker-Cues: wird ohne Rückfrage übernommen
  cue.props.Note = "RS:{A}"
  local mig = P.apply(doc(OPENING, 6, 40, m1, {}))
  eq(mig.ok, true, "Main mit eigenen Marker-Cues: kein Konflikt")
  eq(MA.seqs[40].name, "Eigene Main", "selbst benannte Main bleibt")
  -- Bump ohne Besitzer und von Hand benannt: wird zugeordnet, Name bleibt
  seq2(50, "Kick 1"); seq2(51, "Sequence 51"); seq2(52, "Clap")
  P.apply(doc(OPENING, 7, nil, nil, {
    { seq = 50, name = "Kick - Finale", note = "Kick", ev = { { 1, "Top", 1 } } },
    { seq = 51, name = "Snare - Finale", note = "Snare", ev = { { 1, "Top", 1 } } },
    { seq = 52, name = "Clap - Finale", note = "Clap", ev = { { 1, "Top", 1 } } } }))
  eq(MA.seqs[50].name, "Kick 1", "Handname bleibt")
  eq(MA.seqs[51].name, "Snare - Finale", "Standardname wird ersetzt")
  eq(MA.seqs[52].name, "Clap - Finale", "früherer reiner Notenname wird ersetzt")
  eq(P.read_owner(MA.seqs[50]).id, "{OPENING}", "trotzdem zugeordnet")

  -- ohne Projekt-ID wird nichts angenommen
  eq(raw_apply({ v = 3, tc = { no = 1 } }).ok, false, "ohne Projekt-ID abgelehnt")
  eq(raw_apply({ v = 3, project = OPENING, tc = {} }).ok, false, "ohne Timecode abgelehnt")
end

---------------------------------------------------------------- Durchsicht: Namen, Tags, Eingaben, Schutz
do
  -- Namen wie MA: verbotene Zeichen weg, sonst würde nach jedem Sync erneut benannt
  eq(P.ma_name('Hit 1.5; a*b "x"'), "Hit 15 ab 'x'", "ma_name bereinigt wie MA")
  local seq = reset()
  local mk = { { id = "{A}", name = "Intro 1.5", t = 1 }, { id = "{B}", name = "Hit 2.0", t = 2, follow = true } }
  local d = { v = 4, project = { id = "{N}", name = "Probe" }, takeover = true, tc = { no = 70, name = "Probe", offset = 0, duration = 10 },
    main = { seq = 71, name = "Main 1.5 - Probe", trigger = "Go+", markers = mk },
    bumps = { { seq = 72, name = "Clap 2.0 - Probe", note = "Clap 2.0", ev = { { 1, "Top", 1 } } } } }
  local r = P.apply(d)
  eq(r.ok, true, "Sync mit Punkten im Namen ok")
  eq(#r.warnings, 0, "keine Warnung wegen bereinigter Namen")
  eq(MA.seqs[71].name, "Main 15 - Probe", "Main-Name wie MA")
  local before = #MA.cmds
  local r2 = P.apply(d)
  eq(#r2.warnings, 0, "auch beim zweiten Sync keine Warnung")
  local relabel = 0
  for i = before + 1, #MA.cmds do if MA.cmds[i]:find("^Label") then relabel = relabel + 1 end end
  eq(relabel, 0, "zweiter Sync benennt nichts neu (kein Dauer-Umbenennen)")
  eq(r2.stats.main.renamed, 0, "keine Cue-Umbenennung beim zweiten Sync")

  -- altes Schema "Opening - Main" wird beim nächsten Sync zu "Main - Opening"
  seq = reset()
  local o = { v = 4, project = { id = "{O}", name = "Opening" }, takeover = true, tc = { no = 1, name = "Opening", offset = 0, duration = 10 },
    main = { seq = 11, name = "Opening - Main", trigger = "Go+", markers = mk },
    bumps = { { seq = 12, name = "Opening - Clap", note = "Clap", ev = { { 1, "Top", 1 } } } } }
  P.apply(o)
  o.main.name, o.bumps[1].name = "Main - Opening", "Clap - Opening"
  P.apply(o)
  eq(MA.seqs[11].name, "Main - Opening", "alter Main-Name zieht aufs neue Schema um")
  eq(MA.seqs[12].name, "Clap - Opening", "alter Bump-Name zieht aufs neue Schema um")

  -- Tags
  MA.tags[#MA.tags + 1] = { name = "Fremd" }
  Cmd('Assign Tag "Fremd" At Sequence 12')
  o.tag = "Opening"
  local rt = P.apply(o)
  local function has(no, tag) return ((MA.seqs[no].props.Tags or "") .. ","):find(tag .. ":0,", 1, true) ~= nil end
  check(has(11, "Opening") and has(12, "Opening"), "Tag an Main und Bump")
  check(has(12, "Fremd"), "fremder Tag bleibt")
  check(rt.msg:find('Tag "Opening" an 2 Sequenzen', 1, true), "Meldung nennt den Tag")
  eq(#MA.tags, 2, "Tag einmal angelegt")
  eq(P.read_owner(MA.seqs[11]).tag, "Opening", "Tag in der Besitz-Notiz")
  before = #MA.cmds
  P.apply(o)
  local assigns = 0
  for i = before + 1, #MA.cmds do if MA.cmds[i]:find("Tag") then assigns = assigns + 1 end end
  eq(assigns, 0, "zweiter Sync: keine Tag-Befehle")
  o.tag = "Show"
  P.apply(o)
  check(has(11, "Show") and not has(11, "Opening"), "neuer Tag ersetzt den alten")
  check(has(12, "Fremd"), "fremder Tag bleibt beim Wechsel")
  o.tag = nil
  P.apply(o)
  check(not has(11, "Show") and not has(12, "Show"), "ohne Tag wird der Projekt-Tag entfernt")
  -- Übernahme durch ein anderes Projekt: dessen Tag ersetzt den alten
  o.tag = "Opening"; P.apply(o)
  local l = { v = 4, project = { id = "{L}", name = "Laser" }, takeover = true, tag = "Laser",
    tc = { no = 2, name = "Laser", offset = 0, duration = 10 }, bumps = { { seq = 12, name = "Clap - Laser", note = "Clap", ev = { { 1, "Top", 1 } } } } }
  P.apply(l)
  check(has(12, "Laser") and not has(12, "Opening"), "Übernahme tauscht den Projekt-Tag")

  -- Eingaben aus dem Netz prüfen, bevor irgendetwas geändert wird
  before = #MA.cmds
  local bad = {
    { tc = { no = 1.5 } }, { tc = { no = "1; Delete Sequence 1" } }, { tc = { no = 0 } },
    { tc = { no = 1 }, main = { seq = -3, markers = {} } },
    { tc = { no = 1 }, bumps = { { seq = 12, ev = { { 1, "Top; Delete", 1 } } } } },
    { tc = { no = 1 }, bumps = { { seq = 12, ev = { { -5, "Top", 1 } } } } },
    { tc = { no = 1, offset = 0 / 0 } },
    { tc = { no = 1 }, main = { seq = 11, markers = { { name = "x", t = 1 } } } },
  }
  for i, b in ipairs(bad) do
    b.v, b.project, b.takeover = 4, { id = "{O}", name = "Opening" }, true
    eq(P.apply(b).ok, false, "ungültiges Dokument " .. i .. " abgelehnt")
  end
  eq(#MA.cmds, before, "abgelehnte Dokumente ändern nichts")

  -- Tracks älterer Versionen ohne Projekt-ID werden nicht mehr geleert
  seq = reset()
  seq(80, "Alt")
  Cmd("Store Timecode 5 /NoConfirm")
  local g = MA.tcs[5]:Append("TrackGroup")
  local old = g:Append("Track"); old.props.Note = "ReaperSync"; old.props.Target = MA.seqs[80]
  old:Append("TimeRange"):Append("CmdSubTrack"):Append("CmdEvent").time = "1"
  P.apply({ v = 4, project = { id = "{O}", name = "Opening" }, takeover = true, tc = { no = 5, name = "x", offset = 0, duration = 10 },
    bumps = { { seq = 81, name = "Kick - Opening", note = "Kick", ev = { { 2, "Top", 1 } } } } })
  eq(#events_of(old), 1, "alter Track eines unbekannten Projekts bleibt gefüllt")

  -- eigener Track hat Vorrang vor einem von Hand angelegten Track mit demselben Ziel
  local own
  for _, gg in ipairs(MA.tcs[5].kids) do for _, t in ipairs(gg.kids) do if t.props.Target == MA.seqs[81] then own = t end end end
  local hand = obj("TrackGroup", "Hand", MA.tcs[5]); table.insert(MA.tcs[5].kids, 1, hand)
  local ht = hand:Append("Track"); ht.props.Target = MA.seqs[81]
  ht:Append("TimeRange"):Append("CmdSubTrack"):Append("CmdEvent").time = "7"
  P.apply({ v = 4, project = { id = "{O}", name = "Opening" }, takeover = true, tc = { no = 5, name = "x", offset = 0, duration = 10 },
    bumps = { { seq = 81, name = "Kick - Opening", note = "Kick", ev = { { 2, "Top", 1 }, { 3, "Top", 1 } } } } })
  eq(#events_of(ht), 1, "Hand-Track bleibt unverändert")
  eq(#events_of(own), 2, "eigener Track bekommt die Events")

  -- Ziel per Handle, wenn MA den Namenspfad nicht auflöst
  local rs = P.apply({ v = 4, project = { id = "{O}", name = "Opening" }, takeover = true, tc = { no = 6, name = "x", offset = 0, duration = 10 },
    bumps = { { seq = 82, name = "AC/DC - Opening", note = "AC/DC", ev = { { 1, "Top", 1 } } } } })
  eq(rs.ok, true, "Sync mit / im Namen ok")
  local tt
  for _, gg in ipairs(MA.tcs[6].kids) do for _, t in ipairs(gg.kids) do if t.props.Target == MA.seqs[82] then tt = t end end end
  check(tt ~= nil, "Track-Ziel per Handle gesetzt")

  -- Sequenzen nie per Store anlegen
  local keep = MA.pool
  MA.pool = setmetatable({}, { __index = function(_, k)
    if k == "Create" then return function() end end
    if k == "Children" then return function() return {} end end
    return MA.seqs[k]
  end })
  before = #MA.cmds
  local rf = P.apply({ v = 4, project = { id = "{O}", name = "Opening" }, takeover = true, tc = { no = 5, name = "x", offset = 0, duration = 10 },
    bumps = { { seq = 99, name = "X - Opening", note = "X", ev = { { 1, "Top", 1 } } } } })
  MA.pool = keep
  for i = before + 1, #MA.cmds do check(not MA.cmds[i]:find("^Store Sequence"), "kein Store Sequence: " .. MA.cmds[i]) end
  local warned = false
  for _, w in ipairs(rf.warnings or {}) do if w:find("ließ sich nicht anlegen", 1, true) then warned = true end end
  check(warned, "Hinweis, wenn eine Sequenz nicht angelegt werden kann")
end

---------------------------------------------------------------- vergebene Namen: nur einmal melden
do
  local seq = reset()
  seq(90, "Clap - Opening")  -- Name schon vergeben
  local d = { v = 4, project = { id = "{O}", name = "Opening" }, takeover = true, tc = { no = 1, name = "Opening", offset = 0, duration = 10 },
    bumps = { { seq = 91, name = "Clap - Opening", note = "Clap", ev = { { 1, "Top", 1 } } } } }
  P.apply(d)
  MA.seqs[91].name = "Clap - Opening#2" -- wie MA bei doppeltem Namen
  local before = #MA.cmds
  local r = P.apply(d)
  local labels = 0
  for i = before + 1, #MA.cmds do if MA.cmds[i]:find("^Label Sequence 91") then labels = labels + 1 end end
  eq(labels, 0, "eindeutig gemachter Name wird nicht bei jedem Sync neu gesetzt")
  eq(#r.warnings, 0, "und nicht jedes Mal gemeldet")
  d.force_names = true
  before = #MA.cmds
  P.apply(d)
  check(MA.cmds[before + 1] and MA.cmds[before + 1]:find("^Label Sequence 91"), "Alle Namen neu setzen versucht es erneut")
end

---------------------------------------------------------------- Netzwerk: kaputte und fremde Pakete
do
  local Srv = P.server
  Srv.sock = { sendto = function() return 1 end }
  local function syncs() local n = 0 for _ in pairs(Srv.syncs) do n = n + 1 end return n end
  local okh = pcall(P.handle, json.encode({ t = "sync", id = "big", i = 1, n = 1e9, d = "x" }), "1.2.3.4", 5)
  check(okh and syncs() == 0, "riesige Teilezahl wird ignoriert")
  P.handle(json.encode({ t = "sync", id = "z", i = 0, n = 2, d = "x" }), "1.2.3.4", 5)
  P.handle(json.encode({ t = "sync", id = "z", i = 1, n = 2, d = 5 }), "1.2.3.4", 5)
  eq(syncs(), 0, "Teil 0 und Nicht-Text werden ignoriert")
  for i = 1, 12 do P.handle(json.encode({ t = "sync", id = "open" .. i, i = 1, n = 2, d = "x" }), "1.2.3.4", 5) end
  check(syncs() <= 8, "höchstens 8 offene Syncs")
  Srv.syncs = {}
  P.CFG.SYNC_BURST, Srv.bucket = 1000, nil -- Ratenbegrenzung hier aus: der Ergebnis-Speicher soll voll werden
  for i = 1, 30 do P.handle(json.encode({ t = "sync", id = "d" .. i, i = 1, n = 1, d = "{}" }), "1.2.3.4", 5) end
  P.CFG.SYNC_BURST, Srv.bucket = 5, nil
  local nd = 0
  for _ in pairs(Srv.done) do nd = nd + 1 end
  check(nd <= 20, "Ergebnis-Speicher begrenzt (" .. nd .. ")")
  local okl = pcall(P.handle, json.encode({ t = "list", what = "seq", from = -5 }), "1.2.3.4", 5)
  check(okl, "negative Listen-Position ohne Fehler")
  -- MessageBox-Ersatzdialog: Macro-Knopf ruft create_macros (früher nil)
  local keepmb = _G.MessageBox
  _G.MessageBox = function() return { success = true, result = 4, inputs = {}, selectors = {} } end
  local okd, ed = pcall(P.settings_dialog)
  check(okd, "Ersatzdialog: Reaper-Macros ohne Fehler " .. tostring(ed))
  _G.MessageBox = keepmb
end

---------------------------------------------------------------- UDP-Grenzen: Teilen, große Antworten, Rate
do
  -- Reaper teilt so, dass jedes Paket unter 8000 Bytes bleibt, auch bei vielen Anführungszeichen und Backslashes
  local nasty = string.rep('{"a":"\\\\x\\\\y","b":"q"},', 900)
  local function enc(p, i, n) return json.encode({ t = "sync", id = "abcdef01", i = i, n = n, d = p }) end
  local parts = core.split_for_udp(nasty, enc)
  local maxlen = 0
  for i, p in ipairs(parts) do maxlen = math.max(maxlen, #enc(p, i, #parts)) end
  check(maxlen <= 8000, "Sync-Pakete ≤ 8000 Bytes trotz Escapes (" .. maxlen .. ")")
  eq(table.concat(parts), nasty, "Teile ergeben wieder das Dokument")
  local plain = core.split_for_udp(string.rep("x", 20000), enc)
  eq(#plain, 3, "normaler Text: Stücke zu 7000 Bytes")

  -- große Antwort von MA: in Teilen, jedes ≤ 8000 Bytes, zusammengesetzt wieder vollständig
  local Srv = P.server
  local out = {}
  Srv.sock = { sendto = function(_, d) out[#out + 1] = d; return #d end }
  local cues = {}
  for i = 1, 300 do cues[string.format("{%08X-0000-0000-0000-%012X}", i, i)] = tostring(i) end
  local big = { t = "result", id = "r1", ok = true, msg = "x", cues = cues, warnings = {} }
  P.reply("1.2.3.4", 5, big)
  check(#out > 1, "große Antwort in mehreren Paketen")
  local joined = {}
  for i, d in ipairs(out) do
    check(#d <= 8000, "Antwort-Paket ≤ 8000 Bytes")
    local m = json.decode(d)
    eq(m.t, "result_part", "Teil-Typ")
    joined[m.i] = m.d
  end
  local back = json.decode(table.concat(joined))
  local n = 0
  for _ in pairs(back.cues) do n = n + 1 end
  eq(n, 300, "zusammengesetzte Antwort enthält alle 300 Cues")
  out = {}
  P.reply("1.2.3.4", 5, { t = "hello", v = 4 })
  eq(#out, 1, "kleine Antwort bleibt ein Paket")
  eq(json.decode(out[1]).t, "hello", "kleine Antwort unverändert")

  -- Reaper setzt die Teile zusammen (net.lua mit Ersatz-Socket)
  local netlib = require("ma3ts.net")
  local fake = { udp4 = function() return { settimeout = function() end, setsockname = function() end,
    sendto = function() return 1 end, receivefrom = function() return nil end, close = function() end } end }
  local clock = 0
  local cl = netlib.new(fake, function() return clock end)
  local got
  cl.on_result = function(r) got = r end
  cl:start_sync({ v = 4, big = string.rep("y", 30000) }, core.split_for_udp)
  check(#cl.sync.parts >= 4, "großes Dokument in mehrere Sync-Pakete")
  big.id = cl.sync.id
  out = {}
  P.reply("1.2.3.4", 5, big)
  for k = #out, 1, -1 do cl:handle(json.decode(out[k]), "127.0.0.1", 9300) end -- Reihenfolge egal
  check(got ~= nil and got.ok == true, "Reaper bekommt das Ergebnis aus Teilen")
  local gn = 0
  for _ in pairs(got and got.cues or {}) do gn = gn + 1 end
  eq(gn, 300, "Reaper hat alle 300 Cues")
  eq(cl.sync, nil, "Sync abgeschlossen")

  -- Ratenbegrenzung: höchstens SYNC_BURST Syncs am Stück, der Rest wird abgewiesen
  P.CFG.SYNC_BURST, P.CFG.SYNC_PER_S, Srv.bucket = 3, 0, nil
  out = {}
  for i = 1, 6 do P.handle(json.encode({ t = "sync", id = "rate" .. i, i = 1, n = 1, d = "{}" }), "1.2.3.4", 5) end
  local results = 0
  for _, d in ipairs(out) do if json.decode(d).t == "result" then results = results + 1 end end
  eq(results, 3, "nur 3 von 6 Syncs ausgeführt")
  P.CFG.SYNC_BURST, P.CFG.SYNC_PER_S, Srv.bucket = 5, 1, nil

  -- MA meldet, wann sich Namen oder Besitzer geändert haben
  reset()
  local d = { v = 4, project = { id = "{LC}", name = "Opening" }, takeover = true, tc = { no = 1, name = "Opening", offset = 0, duration = 10 },
    bumps = { { seq = 12, name = "Clap - Opening", note = "Clap", ev = { { 1, "Top", 1 } } } } }
  eq(P.apply(d).lists_changed, true, "erster Sync: Listen geändert")
  eq(P.apply(d).lists_changed, nil, "gleicher Sync: Listen unverändert")
  d.project.name = "Show"
  eq(P.apply(d).lists_changed, true, "Projekt umbenannt: Listen geändert")
end

---------------------------------------------------------------- Schlüssel (HMAC-SHA256, Sitzungen, Zähler)
do
  local A = require("ma3ts.auth")
  eq(A.sha256_hex("abc"), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad", "SHA-256 abc")
  eq(A.sha256_hex(""), "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855", "SHA-256 leer")
  eq(A.sha256_hex(string.rep("a", 1000)), "41edece42d63e8d9bf515a9ba6932e1c20cbc9f5a5d134645adb5db1b9737ea3", "SHA-256 1000 a")
  eq(A.hmac_hex("Jefe", "what do ya want for nothing?"), "5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843", "HMAC RFC 4231 Fall 2")
  eq(A.hmac_hex(string.rep("\170", 131), "Test Using Larger Than Block-Size Key - Hash Key First"),
    "60e431591ee0b67f0d8a26aacbf5b77f8e0bc6213728c5140546040f0ee37f54", "HMAC RFC 4231 Fall 6 (langer Schlüssel)")

  -- Plugin enthält eine unveränderte Kopie von auth.lua
  local fh = io.open("grandma3/ReaperSync.lua"); local plug = fh:read("a"); fh:close()
  fh = io.open("reaper/ma3ts/auth.lua"); local src = fh:read("a"); fh:close()
  local embedded = plug:match("local AUTH = %(function%(%)\n(.-)end%)%(%)\n%-%- END ma3ts/auth.lua")
  eq(embedded, src, "Plugin-Kopie von auth.lua ist gleich")

  -- Paket-Ebene
  local r, m = A.new("geheim-123", "r"), A.new("geheim-123", "m")
  local pk = A.pack(r, json, { t = "sync", id = "x" }, m.sid)
  check(pk:sub(1, 4) == "RS1 ", "Paket mit Signatur")
  local got = A.unpack(m, json, pk)
  check(got and got.t == "sync" and got.p == m.sid and got.s == r.sid, "gültiges Paket angenommen")
  local again, why = A.unpack(m, json, pk)
  eq(again, nil, "dasselbe Paket ein zweites Mal abgewiesen"); eq(why, "replay", "Grund: Wiederholung")
  local forged = pk:gsub('"x"', '"y"')
  eq(select(2, A.unpack(m, json, forged)), "bad_mac", "verändertes Paket abgewiesen")
  local other = A.new("anderer-schluessel", "o")
  eq(select(2, A.unpack(m, json, A.pack(other, json, { t = "sync" }, m.sid))), "bad_mac", "falscher Schlüssel abgewiesen")
  eq(select(2, A.unpack(m, json, json.encode({ t = "sync" }))), "unsigned", "Paket ohne Signatur abgewiesen")
  local p1, p2 = A.pack(r, json, { t = "a" }, m.sid), A.pack(r, json, { t = "b" }, m.sid)
  check(A.unpack(m, json, p2) and A.unpack(m, json, p1), "vertauschte Reihenfolge im Fenster angenommen")
  local old = A.pack(r, json, { t = "alt" }, m.sid)
  for _ = 1, A.WINDOW + 5 do A.unpack(m, json, A.pack(r, json, { t = "n" }, m.sid)) end
  eq(select(2, A.unpack(m, json, old)), "replay", "zu altes Paket abgewiesen")
  local plain = A.new("", "p")
  check(A.unpack(plain, json, pk) ~= nil, "ohne eigenen Schlüssel: signiertes Paket lesbar")
  check(A.unpack(plain, json, json.encode({ t = "x" })) ~= nil, "ohne eigenen Schlüssel: reines JSON lesbar")

  -- Ende zu Ende: Reaper-Modul ↔ Plugin über Ersatz-Sockets
  local netlib = require("ma3ts.net")
  local Srv = P.server
  local inbox = {}
  Srv.sock = { sendto = function(_, d) inbox[#inbox + 1] = { d, "127.0.0.1", 9300 }; return #d end }
  local clock = 100
  local function client(key)
    local fake = { udp4 = function() return {
      settimeout = function() end, setsockname = function() end, close = function() end,
      sendto = function(_, d) pcall(P.handle, d, "127.0.0.1", 55555); return #d end, -- wie die Server-Schleife: Fehler abfangen
      receivefrom = function() local x = table.remove(inbox, 1); if x then return x[1], x[2], x[3] end end } end }
    return netlib.new(fake, function() return clock end, key)
  end
  local function run(cl, n) for _ = 1, n or 3 do clock = clock + 2.1; cl:poll() end end

  P.CFG.KEY, Srv.auth, Srv.done, Srv.done_order, Srv.bucket = "geheim-123", nil, {}, {}, nil
  local cl = client("geheim-123")
  run(cl)
  check(cl.connected, "gleicher Schlüssel: verbunden")
  eq(cl.auth_problem, nil, "kein Schlüssel-Hinweis")
  reset()
  local res
  cl.on_result = function(x) res = x end
  cl:start_sync({ v = 4, project = { id = "{K}", name = "Key" }, takeover = true,
    tc = { no = 3, name = "Key", offset = 0, duration = 10 }, bumps = { { seq = 30, name = "A - Key", note = "A", ev = { { 1, "Top", 1 } } } } },
    core.split_for_udp)
  run(cl, 1)
  check(res and res.ok, "Sync mit Schlüssel ausgeführt")

  -- Transport von MA nach Reaper: signiert, Wiederholung wirkungslos
  local played = 0
  cl.on_transport = function() played = played + 1 end
  inbox, Srv.running = {}, true
  check(P.send_reaper("PLAYPAUSE"), "Transport gesendet")
  Srv.running = false
  local copy = inbox[1][1]
  run(cl, 1)
  eq(played, 1, "Transport mit Schlüssel ausgeführt")
  inbox[1] = { copy, "127.0.0.1", 9300 }
  run(cl, 1)
  eq(played, 1, "wiederholtes Transport-Paket ohne Wirkung")
  inbox[1] = { json.encode({ t = "transport", cmd = "playpause" }), "127.0.0.1", 9300 }
  run(cl, 1)
  eq(played, 1, "Transport ohne Signatur ohne Wirkung")

  -- Angreifer ohne Schlüssel: Sync ohne Signatur und mit falschem Schlüssel ändern nichts
  local before = #MA.cmds
  inbox = {}
  P.handle(json.encode({ t = "sync", id = "evil1", i = 1, n = 1, d = json.encode({ v = 4, project = { id = "{E}", name = "E" }, takeover = true, tc = { no = 4 }, bumps = {} }) }), "6.6.6.6", 1)
  local ev = A.new("falsch-falsch", "e")
  P.handle(A.pack(ev, json, { t = "sync", id = "evil2", i = 1, n = 1, d = json.encode({ v = 4, project = { id = "{E}", name = "E" }, takeover = true, tc = { no = 4 }, bumps = {} }) }, Srv.auth.sid), "6.6.6.6", 1)
  eq(#MA.cmds, before, "gefälschte Syncs ändern nichts")
  eq(#inbox, 0, "keine Antwort auf gefälschte Syncs")
  -- aufgezeichnetes Paket aus einer früheren Server-Sitzung
  local rec = A.pack(cl.auth, json, { t = "sync", id = "rec1", i = 1, n = 1, d = json.encode({ v = 4, project = { id = "{E}", name = "E" }, takeover = true, tc = { no = 4 }, bumps = {} }) }, Srv.auth.sid)
  Srv.auth = nil; P.auth_state() -- Neustart des Servers: neue Sitzung
  P.handle(rec, "127.0.0.1", 55555)
  eq(#MA.cmds, before, "Paket einer alten Sitzung ändert nichts")

  -- Hinweise bei falschem oder fehlendem Schlüssel
  local wrong = client("ganz-anders-99")
  run(wrong)
  check(not wrong.connected, "falscher Schlüssel: nicht verbunden")
  eq(wrong.auth_problem, "Schlüssel passt nicht zu MA", "Hinweis: Schlüssel passt nicht")
  local none = client("")
  run(none)
  check(not none.connected, "ohne Schlüssel: nicht verbunden")
  eq(none.auth_problem, "MA verlangt einen Schlüssel", "Hinweis: MA verlangt einen Schlüssel")
  P.CFG.KEY, Srv.auth = "", nil
  local only_reaper = client("geheim-123")
  run(only_reaper)
  check(not only_reaper.connected, "Schlüssel nur in Reaper: nicht verbunden")
  eq(only_reaper.auth_problem, "MA hat keinen Schlüssel", "Hinweis: MA hat keinen Schlüssel")

  -- Dialog: zu kurzer Schlüssel wird abgelehnt, leerer schaltet ab
  local okk, ek = P.apply_dialog({ inputs = { Port = "9300", ["Schlüssel"] = "kurz" }, selectors = {} }, { { ip = "0.0.0.0" } })
  eq(okk, false, "Schlüssel unter 8 Zeichen abgelehnt"); check(tostring(ek):find("8 Zeichen", 1, true), "Meldung nennt 8 Zeichen")
  P.apply_dialog({ inputs = { Port = "9300", ["Schlüssel"] = "  lang-genug-1  " }, selectors = {} }, { { ip = "0.0.0.0" } })
  eq(P.CFG.KEY, "lang-genug-1", "Schlüssel übernommen, Leerzeichen entfernt")
  P.apply_dialog({ inputs = { Port = "9300", ["Schlüssel"] = "" }, selectors = {} }, { { ip = "0.0.0.0" } })
  eq(P.CFG.KEY, "", "leerer Schlüssel schaltet ab")
  Srv.auth, Srv.sock = nil, nil
end

---------------------------------------------------------------- Reaper-Macros und Transport
do
  reset()
  -- belegte Macros 1, 2 und 4: erster freier Dreierblock ist 5-7
  for _, no in ipairs({ 1, 2, 4 }) do local m = obj("Macro", "Eigenes " .. no); m.no = no; MA.macros[no] = m end
  local ok, text = P.create_macros()
  eq(ok, true, "Macros angelegt: " .. tostring(text))
  check(MA.macros[5] and MA.macros[6] and MA.macros[7], "Macros 5-7 im ersten freien Block")
  eq(MA.macros[5].name, "Reaper Play/Pause", "Name Play/Pause")
  eq(MA.macros[7].name, "Reaper zurück", "Name zurück")
  local line = MA.macros[5].kids[1]
  eq(line and line.class, "MacroLine", "eine Macro-Zeile")
  eq(line.props.Command, 'Plugin "ReaperSync" "REAPER PLAYPAUSE"', "Macro-Befehl Play/Pause")
  eq(MA.macros[6].kids[1].props.Command, 'Plugin "ReaperSync" "REAPER FORWARD"', "Macro-Befehl vor")
  -- erneut anlegen: aktualisiert statt doppelt
  P.create_macros()
  local n = 0
  for _ in pairs(MA.macros) do n = n + 1 end
  eq(n, 6, "keine doppelten Macros")
  eq(#MA.macros[5].kids, 1, "Macro-Zeile ersetzt, nicht verdoppelt")

  -- Transport an Reaper
  local sent = {}
  P.server.running = true
  P.server.sock = { sendto = function(_, d, ip, port) sent[#sent + 1] = { json.decode(d), ip, port } end }
  P.server.last_client = nil
  eq(P.send_reaper("PLAYPAUSE"), false, "ohne Reaper-Kontakt kein Versand")
  P.server.last_client = { ip = "192.168.1.20", port = 50123, time = Time() }
  eq(P.send_reaper("PLAYPAUSE"), true, "Play/Pause gesendet")
  eq(sent[1][1].cmd, "playpause", "Befehl playpause")
  eq(sent[1][2] .. ":" .. sent[1][3], "192.168.1.20:50123", "an letzten Reaper-Absender")
  P.send_reaper("FORWARD"); P.send_reaper("BACK")
  eq(sent[2][1].cmd .. "," .. sent[3][1].cmd, "forward,back", "vor/zurück")
  eq(P.send_reaper("JUMP"), false, "unbekannter Befehl abgelehnt")
  P.server.running = false
end

print(string.format("%d Checks bestanden, %d fehlgeschlagen", passed, failed))
os.exit(failed == 0 and 0 or 1)
