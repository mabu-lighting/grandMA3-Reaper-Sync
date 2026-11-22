-- lua tests/test_core_and_plugin.lua   (aus dem Projektordner)
-- Testet die Kernlogik und das grandMA3-Plugin gegen eine nachgebaute MA-API.

package.path = "reaper/?.lua;" .. package.path
local core = require("ma3sync_core")

local failures, passed = 0, 0
local function check(cond, msg)
  if cond then passed = passed + 1 else failures = failures + 1; print("FAIL: " .. msg) end
end
local function eq(a, b, msg) check(a == b, string.format("%s (erwartet %s, bekommen %s)", msg, tostring(b), tostring(a))) end

local zones = core.default_zones()
local function ev_str(t)
  local out = {}
  for _, e in ipairs(t.events) do out[#out + 1] = string.format("%.3f %s %s", e.time, e.token, e.on and "on" or "off") end
  return table.concat(out, ", ")
end

---------------------------------------------------------------- Velocity-Zonen
eq(core.token_for_velocity(zones, 1), "Go+", "vel 1")
eq(core.token_for_velocity(zones, 31), "Go+", "vel 31")
eq(core.token_for_velocity(zones, 32), "Temp", "vel 32")
eq(core.token_for_velocity(zones, 80), "Flash", "vel 80")
eq(core.token_for_velocity(zones, 127), "Top", "vel 127")
eq(core.token_for_velocity(zones, 0), nil, "vel 0")
eq(core.zone_velocity(zones[2]), 48, "Mitte Temp-Zone")

---------------------------------------------------------------- Einzelne Noten
do
  local tracks, st = core.build({
    { pitch = 0, vel = 40, start = 1.0, stop = 1.5 },  -- Temp
    { pitch = 1, vel = 10, start = 2.0, stop = 2.5 },  -- Go+
    { pitch = 2, vel = 70, start = 3.0, stop = 3.25 }, -- Flash
    { pitch = 3, vel = 100, start = 4.0, stop = 4.1 }, -- Top
  }, {}, zones, { seq_base = 101 })
  eq(#tracks, 4, "4 Tracks")
  eq(tracks[1].seq, 101, "Note 0 → Seq 101")
  eq(tracks[4].seq, 104, "Note 3 → Seq 104")
  eq(ev_str(tracks[1]), "1.000 Temp on, 1.500 Temp off", "Temp Press/Release")
  eq(ev_str(tracks[2]), "2.000 Go+ on", "Go+ nur Press")
  eq(ev_str(tracks[3]), "3.000 Flash on, 3.250 Flash off", "Flash Press/Release")
  eq(ev_str(tracks[4]), "4.000 Top on", "Top nur Press")
  eq(st.events, 6, "Event-Anzahl")
end

---------------------------------------------------------------- Direkt aufeinanderfolgende Temp-Noten
do
  local tracks = core.build({
    { pitch = 0, vel = 40, start = 1.0, stop = 2.0 },
    { pitch = 0, vel = 40, start = 2.0, stop = 3.0 },
  }, {}, zones)
  eq(ev_str(tracks[1]), "1.000 Temp on, 1.980 Temp off, 2.000 Temp on, 3.000 Temp off", "Release vor erneutes Press gezogen")
end

---------------------------------------------------------------- Überlappende Temp-Noten auf derselben Sequenz
do
  local tracks = core.build({
    { pitch = 0, vel = 40, start = 1.0, stop = 3.0 },
    { pitch = 0, vel = 40, start = 2.0, stop = 2.5 },
  }, {}, zones)
  eq(ev_str(tracks[1]), "1.000 Temp on, 2.000 Temp on, 3.000 Temp off", "Überlappung: nur ein Release am Ende")
end

---------------------------------------------------------------- Mapping: Override, deaktiviert, zwei Noten → eine Sequenz
do
  local mapping = {
    [0] = { seq = 250, token = "auto", label = "Kick" },
    [1] = { seq = 250, token = "Flash" },
    [2] = { enabled = false },
  }
  local tracks, st = core.build({
    { pitch = 0, vel = 10, start = 1.0, stop = 1.1 },
    { pitch = 1, vel = 10, start = 2.0, stop = 2.2 },
    { pitch = 2, vel = 10, start = 3.0, stop = 3.1 },
  }, mapping, zones)
  eq(#tracks, 1, "zwei Noten → eine Sequenz, deaktivierte fehlt")
  eq(tracks[1].seq, 250, "Override-Sequenz")
  eq(tracks[1].label, "Kick", "Label aus Mapping")
  eq(ev_str(tracks[1]), "1.000 Go+ on, 2.000 Flash on, 2.200 Flash off", "fester Token schlägt Velocity")
  eq(st.skipped, 1, "1 Note ignoriert")
end

---------------------------------------------------------------- time0 + Rundung
do
  local tracks = core.build({ { pitch = 5, vel = 40, start = 10.12345, stop = 10.5 } }, {}, zones, { time0 = 10 })
  eq(ev_str(tracks[1]), "0.123 Temp on, 0.500 Temp off", "time0 abgezogen und auf ms gerundet")
end

---------------------------------------------------------------- Persistenz
do
  local m = { [0] = { seq = 101, enabled = true, token = "auto", label = "Kick: \"x\";y" }, [13] = { seq = 7, enabled = false, token = "Temp" } }
  local m2 = core.parse_mapping(core.serialize_mapping(m))
  eq(m2[0].seq, 101, "Mapping seq")
  eq(m2[0].label, "Kick x y", "Mapping Label bereinigt")
  eq(m2[13].enabled, false, "Mapping enabled")
  eq(m2[13].token, "Temp", "Mapping token")
  local z2 = core.parse_zones(core.serialize_zones(zones))
  eq(#z2, 4, "Zonen Roundtrip")
  eq(z2[3].token, "Flash", "Zonen Token")
  eq(core.parse_tc("03:00:00:00"), 10800, "parse_tc")
  eq(core.parse_tc("00:00:01:12", 25), 1.48, "parse_tc frames")
  eq(core.format_tc(10800 + 67.937, 25), "03:01:07:23", "format_tc")
end

---------------------------------------------------------------- OSC
do
  local msg = core.osc_message("/cmd", 'Plugin "ReaperSync" "B|x"')
  eq(#msg % 4, 0, "OSC 4-Byte-Ausrichtung")
  eq(msg:sub(1, 8), "/cmd\0\0\0\0", "OSC Adresse")
  eq(msg:sub(9, 12), ",s\0\0", "OSC Typetag")
  eq(core.osc_address("gma3"), "/gma3/cmd", "Prefix")
  eq(core.osc_address("/gma3/"), "/gma3/cmd", "Prefix mit Slashes")
  eq(core.command("ReaperSync", "X"), 'Plugin "ReaperSync" "X"', "Befehl mit Name")
  eq(core.command("12", "X"), 'Plugin 12 "X"', "Befehl mit Nummer")
end

---------------------------------------------------------------- MA-Mock
-- Nachbau der benutzten MA-Objekt-API. Import hängt (wie MA bei leeren Objekten) die XML-Kinder an,
-- Track-Targets werden über den Sequenznamen aufgelöst.
local MA = {}
local addr_counter = 0
local function new_obj(class, name, parent)
  addr_counter = addr_counter + 1
  local o = { class = class, name = name, kids = {}, parent = parent, props = {}, addr = "obj" .. addr_counter }
  function o:Count() return #self.kids end
  function o:Delete(i) table.remove(self.kids, i) end
  function o:Children() return self.kids end
  function o:GetClass() return self.class end
  function o:Parent() return self.parent end
  function o:Addr() return self.addr end
  function o:Get(k) if k == "Name" then return self.name end return self.props[k] end
  function o:Set(k, v) if k == "Name" then self.name = v else self.props[k] = v end end
  function o:Append(cls)
    local c = new_obj(cls, cls .. " " .. (#self.kids + 1), self)
    self.kids[#self.kids + 1] = c
    return c
  end
  function o:Import(dir, file)
    local fh = io.open(dir .. "/" .. file); local xml = fh:read("a"); fh:close()
    MA.imports[#MA.imports + 1] = { obj = self, xml = xml }
    -- Mini-XML-Parser: Wurzel (unter <GMA3>) wird auf self abgebildet
    local stack, depth = { self }, 0
    for close, tag, attrs, selfclose in xml:gmatch("<(/?)([%w]+)([^>]-)(/?)>") do
      if tag ~= "GMA3" and tag ~= "xml" then
        if close == "/" then
          table.remove(stack)
        else
          local at = {}
          for k, v in attrs:gmatch('(%w+)="([^"]*)"') do at[k] = v end
          depth = depth + 1
          local target
          if #stack == 1 and depth == 1 then
            target = self                                   -- Wurzel
          elseif tag == "RealtimeCmd" then
            local ev = stack[#stack]; ev.props.Status = at.Status; ev.props.ExecToken = at.ExecToken
          else
            target = new_obj(tag, at.Name or tag, stack[#stack])
            table.insert(stack[#stack].kids, target)
          end
          if target then
            if at.Name and target ~= self then target.name = at.Name end
            if at.Name and target == self and tag ~= "Timecode" then self.name = at.Name end
            if at.Time then target.time = at.Time end
            if at.OffsetTCSlot then target.props.OffsetTCSlot = at.OffsetTCSlot end
            if at.Target then
              local sname = at.Target:match("Sequences%.(.+)$")
              for _, q in pairs(MA.seqs) do if q.name == sname then target.props.Target = q end end
            end
            if selfclose ~= "/" then stack[#stack + 1] = target end
          end
        end
      end
    end
    return true
  end
  return o
end

local function reset_ma()
  MA.root = new_obj("DataPools", "DataPools")
  MA.dp = new_obj("DataPool", "Default", MA.root)
  MA.seqpool = new_obj("Sequences", "Sequences", MA.dp)
  MA.tcpool = new_obj("Timecodes", "Timecodes", MA.dp)
  MA.seqs, MA.tcs, MA.cmds, MA.out, MA.errs, MA.imports = {}, {}, {}, {}, {}, {}
  MA.seqs[101] = new_obj("Sequence", "Kick Seq", MA.seqpool)
  MA.seqs[102] = new_obj("Sequence", "Snare", MA.seqpool)
end

local tmpdir = os.getenv("TMPDIR") or "/tmp"
_G.Printf = function(f, ...) MA.out[#MA.out + 1] = string.format(f, ...) end
_G.ErrPrintf = function(f, ...) MA.errs[#MA.errs + 1] = string.format(f, ...) end
_G.GetPath = function() return tmpdir:gsub("/$", "") end
_G.GetPathSeparator = function() return "/" end
_G.Version = function() return "2.5.1.0" end
_G.Enums = { PathType = { Library = 1 } }
_G.DataPool = function() return { Sequences = MA.seqs, Timecodes = MA.tcs } end
_G.Cmd = function(c)
  MA.cmds[#MA.cmds + 1] = c
  local n = c:match("^Store Sequence (%d+)")
  if n then MA.seqs[tonumber(n)] = new_obj("Sequence", "Sequence " .. n, MA.seqpool) end
  n = c:match("^Store Timecode (%d+)")
  if n then MA.tcs[tonumber(n)] = new_obj("Timecode", "Timecode " .. n, MA.tcpool) end
  local no, label = c:match('^Label Timecode (%d+) "(.*)"$')
  if no then MA.tcs[tonumber(no)].name = label end
  n = c:match("^Delete Timecode (%d+)")
  if n then MA.tcs[tonumber(n)] = nil end
end

local function load_plugin()
  return assert(loadfile("grandma3/ReaperSync.lua"))("ReaperSync", "ReaperSync", {}, nil)
end

local function events_of(obj)
  local out = {}
  local function walk(o) for _, c in ipairs(o.kids) do if c.class == "CmdEvent" then out[#out + 1] = c else walk(c) end end end
  walk(obj)
  return out
end

local function send(main, tracks, info)
  for _, p in ipairs((core.make_payloads(tracks, info))) do main(nil, p) end
end

---------------------------------------------------------------- Rundlauf Reaper → Plugin (neuer Timecode)
do
  reset_ma()
  local main = load_plugin()
  local notes = {}
  for i = 0, 199 do
    notes[#notes + 1] = { pitch = i % 3, vel = (i % 2 == 0) and 40 or 100, start = i * 0.5, stop = i * 0.5 + 0.25, label = ({ "Kick", "Snare", "3 Kick" })[i % 3 + 1] }
  end
  local tracks, st = core.build(notes, {}, zones, { seq_base = 101 })
  local payloads = core.make_payloads(tracks, { tc_no = 7, tc_name = 'AMG "Reveal"', offset = 10800, duration = 120 })
  check(#payloads > 4, "Events auf mehrere Nachrichten verteilt")
  for _, p in ipairs(payloads) do
    check(#p <= core.MAX_PAYLOAD, "Payload <= MAX_PAYLOAD")
    check(not p:find('"'), "keine Anführungszeichen in Payload")
    main(nil, p)
  end
  eq(#MA.errs, 0, "keine Fehler im Plugin: " .. table.concat(MA.errs, " / "))
  eq(#MA.imports, 1, "ein Import")
  local xml = MA.imports[1].xml
  local n_ev = select(2, xml:gsub("<CmdEvent ", ""))
  eq(n_ev, st.events, "alle Events im XML")
  eq(#events_of(MA.tcs[7]), st.events, "alle Events im Timecode")
  check(xml:find('OffsetTCSlot="3h00m00.000"', 1, true), "Offset 3h")
  check(xml:find('Name="AMG Reveal"', 1, true), "TC-Name bereinigt")
  check(xml:find('Target="ShowData.DataPools.Default.Sequences.Kick Seq"', 1, true), "Target per Sequenzname")
  check(xml:find('Status="Off" IsRealtime', 1, true) and xml:find('ExecToken="Temp"', 1, true), "Temp Release im XML")
  check(xml:find('Time="1m39.500"', 1, true), "Zeitformat m/s")
  check(MA.cmds[1] == "Store Sequence 103 /NoConfirm", "fehlende Sequenz 103 angelegt")
  check(table.concat(MA.out, "\n"):find("Neue leere Sequenzen angelegt: 103", 1, true), "Hinweis neue Sequenz")
  local f = io.open("tests/out_plugin.xml", "w"); f:write(xml); f:close()

  -- zweiter Sync auf denselben (jetzt vorhandenen) Timecode: Tracks werden ersetzt, nicht verdoppelt
  local n_before = MA.tcs[7]:Count()
  send(main, { tracks[1] }, { tc_no = 7, tc_name = "AMG", offset = 10800, duration = 10 })
  eq(MA.tcs[7]:Count(), n_before, "keine zusätzliche TrackGroup")
  local kick = MA.tcs[7].kids[1].kids[2]
  eq(#events_of(kick), #tracks[1].events, "Kick-Track ersetzt statt verdoppelt")
  eq(#events_of(MA.tcs[7].kids[1].kids[3]), 0, "Snare (nicht mehr gesendet, von uns befüllt) geleert")
  eq(#MA.errs, 0, "keine Fehler beim zweiten Sync: " .. table.concat(MA.errs, " / "))
end

---------------------------------------------------------------- Bestehender Timecode des Users (wie AMG Reveal / TC 2)
do
  reset_ma()
  MA.seqs[39] = new_obj("Sequence", "AMG Master", MA.seqpool)
  MA.seqs[103] = new_obj("Sequence", "3 Kick", MA.seqpool)
  Cmd("Store Timecode 2 /NoConfirm")
  local tc = MA.tcs[2]
  tc.name = "AMG Reveal"; tc.props.OffsetTCSlot = "3h00m00:00"
  local g = tc:Append("TrackGroup"); g.name = "MArkers"
  g:Append("MarkerTrack")
  local function user_track(seq, n_events)
    local t = g:Append("Track"); t.name = "<" .. seq.name .. ">"; t.props.Target = seq
    local sub = t:Append("TimeRange"):Append("CmdSubTrack")
    for i = 1, n_events do local e = sub:Append("CmdEvent"); e.time = tostring(i) end
    return t
  end
  local master = user_track(MA.seqs[39], 3)
  local kick = user_track(MA.seqs[101], 36)   -- aufgenommene Events
  local snare = user_track(MA.seqs[102], 0)   -- vorbereitet, leer
  local n_group = g:Count()

  local main = load_plugin()
  local tracks = core.build({
    { pitch = 0, vel = 40, start = 67.937, stop = 68.2, label = "Kick" },
    { pitch = 1, vel = 100, start = 68.604, stop = 68.7, label = "Snare" },
    { pitch = 2, vel = 100, start = 69.103, stop = 69.2, label = "3 Kick" },
  }, {}, zones, { seq_base = 101 })
  send(main, tracks, { tc_no = 2, tc_name = "AMG Reveal", offset = 10800, duration = 262 })
  eq(#MA.errs, 0, "keine Fehler: " .. table.concat(MA.errs, " / "))
  eq(#events_of(master), 3, "Master-Track (nicht gemappt) unverändert")
  eq(#events_of(kick), 2, "Kick: alte Aufnahme ersetzt durch Temp On/Off")
  eq(events_of(kick)[1].time, "1m07.937", "Kick: richtige Zeit")
  eq(events_of(kick)[2].props.Status, "Off", "Kick: Release vorhanden")
  eq(#events_of(snare), 1, "vorbereiteter Snare-Track befüllt")
  eq(g:Count(), n_group, "MArkers-Gruppe: keine Tracks dazu oder weg")
  eq(kick.name, "<Kick Seq>", "Name des vorhandenen Tracks bleibt")
  eq(tc.name, "AMG Reveal", "Timecode-Name bleibt")
  eq(tc:Count(), 2, "neue TrackGroup Reaper für die Sequenz ohne Track")
  local rg = tc.kids[2]
  eq(rg.name, "Reaper", "TrackGroup heißt Reaper")
  eq(rg.kids[1].props.Target, MA.seqs[103], "neuer Track zeigt auf Sequenz 103")
  eq(#events_of(rg.kids[1]), 1, "neuer Track hat sein Event")
  eq(kick.props.Note, "ReaperSync", "befüllter Track markiert")
  eq(master.props.Note, nil, "Master-Track nicht markiert")
  check(MA.out[#MA.out]:find("2 vorhandene Tracks befüllt, 1 neu", 1, true), "Meldung nennt befüllte/neue Tracks")

  -- zweiter Sync ohne Snare: Snare-Track wird geleert, nicht gelöscht; neue Gruppe nicht verdoppelt
  send(main, { tracks[1], tracks[3] }, { tc_no = 2, tc_name = "AMG Reveal", offset = 10800, duration = 262 })
  eq(#events_of(snare), 0, "Snare geleert")
  eq(g:Count(), n_group, "Snare-Track bleibt stehen")
  eq(tc:Count(), 2, "keine zweite Reaper-Gruppe")
  eq(#rg.kids, 1, "kein doppelter Track in Reaper-Gruppe")
  eq(#events_of(master), 3, "Master weiter unverändert")

  -- abweichender Offset im Timecode: Events werden verschoben
  tc.props.OffsetTCSlot = "2h59m00:00"
  send(main, { tracks[1] }, { tc_no = 2, tc_name = "AMG Reveal", offset = 10800, duration = 262 })
  eq(events_of(kick)[1].time, "2m07.937", "Offset-Differenz von 60 s ausgeglichen")
  check(table.concat(MA.out, "\n"):find("weicht von Reaper", 1, true), "Hinweis auf Offset-Differenz")
end

---------------------------------------------------------------- Unvollständiger Sync (Paketverlust)
do
  reset_ma()
  local main = load_plugin()
  local tracks = core.build({ { pitch = 0, vel = 40, start = 1, stop = 2 } }, {}, zones)
  local payloads = core.make_payloads(tracks, { tc_no = 3, tc_name = "x", offset = 0, duration = 10 })
  for i, p in ipairs(payloads) do if not p:match("^E") then main(nil, p) end end
  eq(#MA.imports, 0, "kein Import bei fehlenden Events")
  check(MA.errs[1] and MA.errs[1]:find("unvollständig", 1, true), "Fehlermeldung Paketverlust")
end

---------------------------------------------------------------- LOAD aus Datei, ohne Sequenz-Anlage
do
  reset_ma()
  local main = load_plugin()
  local tracks = core.build({ { pitch = 0, vel = 40, start = 1, stop = 2 }, { pitch = 50, vel = 40, start = 1, stop = 2 } }, {}, zones)
  local payloads = core.make_payloads(tracks, { tc_no = 4, tc_name = "file", offset = 0, duration = 10 })
  local path = tmpdir .. "/reaper_sync_test.txt"
  local fh = io.open(path, "w"); fh:write("# kommentar\n", table.concat(payloads, "\r\n"), "\n"); fh:close()
  main(nil, "LOAD " .. path)
  eq(#MA.imports, 1, "LOAD importiert")
  os.remove(path)
  main(nil, "")
  check(MA.out[#MA.out]:find("Letzter Sync: Timecode 4", 1, true), "Status zeigt letzten Sync")
end

---------------------------------------------------------------- Replay echter UDP-Pakete (optional)
-- lua tests/test_core_and_plugin.lua <packets.bin>   (Format: 4 Byte Länge + OSC-Paket)
if arg and arg[1] then
  reset_ma()
  local main = load_plugin()
  local fh = assert(io.open(arg[1], "rb"))
  local data = fh:read("a"); fh:close()
  local pos, n_packets, syncs = 1, 0, 0
  local function osc_str(s, i)
    local z = s:find("\0", i, true)
    local str = s:sub(i, z - 1)
    return str, i + ((z - i) // 4 + 1) * 4
  end
  while pos <= #data do
    local len = string.unpack(">I4", data, pos)
    local pkt = data:sub(pos + 4, pos + 3 + len)
    pos = pos + 4 + len
    n_packets = n_packets + 1
    local addr, i = osc_str(pkt, 1)
    local tags; tags, i = osc_str(pkt, i)
    local cmd = osc_str(pkt, i)
    eq(addr, "/cmd", "OSC-Adresse im Paket")
    eq(tags, ",s", "OSC-Typetag im Paket")
    eq(i == #pkt + 1 or #pkt % 4 == 0, true, "Paketlänge ausgerichtet")
    local plugin, payload = cmd:match('^Plugin "([^"]+)" "([^"]*)"$')
    check(plugin == "ReaperSync", "Befehlsformat: " .. cmd:sub(1, 60))
    if payload then
      if payload:match("^C|") then syncs = syncs + 1 end
      main(nil, payload)
    end
  end
  print(string.format("Replay: %d Pakete, %d Syncs, %d Importe, Fehler: %s", n_packets, syncs, #MA.imports,
    #MA.errs > 0 and table.concat(MA.errs, " / ") or "keine"))
  local applied = 0
  for _, o in ipairs(MA.out) do if o:find("aktualisiert", 1, true) then applied = applied + 1 end end
  eq(applied, syncs, "jeder Sync angewendet")
  eq(#MA.errs, 0, "keine Plugin-Fehler beim Replay")
  for _, o in ipairs(MA.out) do print("  MA> " .. o) end
  local f = io.open("tests/out_replay.xml", "w"); f:write(MA.imports[1] and MA.imports[1].xml or ""); f:close()
end

print(string.format("%d Checks bestanden, %d fehlgeschlagen", passed, failures))
os.exit(failures == 0 and 0 or 1)
