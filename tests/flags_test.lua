-- tests/flags_test.lua: Fade-Fahnen gegen eine nachgebaute Regionen- und Lane-API.
-- Die API verhält sich wie in REAPER 7.79 gemessen (siehe ma3ts/flags.lua): Lanes ab 0, ORDER:<Anzahl> = -1 hängt
-- eine Lane an, Regionen tragen I_LANENUMBER, interne Indizes sind die Position in der nach Zeit sortierten Liste.
local T = require("lib")
local eq, check = T.eq, T.check
local core = require("ma3ts.core")

local function fake_reaper(opts)
  opts = opts or {}
  local R = { lanes = {}, rm = {}, ext = {}, adds = 0, dels = 0, guid_n = 0 }
  local function new_lane(name)
    R.guid_n = R.guid_n + 1
    R.lanes[#R.lanes + 1] = { name = name or "", guid = string.format("{LANE-%d}", R.guid_n), hidden = 0, locked = 0 }
  end
  new_lane(); new_lane() -- REAPER-Standard: Lane 0 Regionen, Lane 1 Marker
  local function sort() table.sort(R.rm, function(a, b) return a.start < b.start end) end
  local api = {}
  function api.GetSetProjectInfo(_, k, v, set)
    if k == "RULER_LANE_COUNT" then return #R.lanes + 0.0 end
    local x = k:match("^RULER_LANE_ORDER:(%-?%d+)$")
    if x and set and v == -1 and tonumber(x) == #R.lanes then new_lane(); return v end
    local g = k:match("^RULER_LANE_FROM_GUID:(.+)$")
    if g then for i, l in ipairs(R.lanes) do if l.guid == g then return i - 1.0 end end return -1.0 end
    local prop, n = k:match("^RULER_LANE_(%u+):(%d+)$")
    local l = n and R.lanes[tonumber(n) + 1]
    if l and (prop == "HIDDEN" or prop == "LOCKED") then
      local f = prop:lower()
      if set then l[f] = v end
      return l[f] + 0.0
    end
    return 0.0
  end
  function api.GetSetProjectInfo_String(_, k, v, set)
    local prop, n = k:match("^RULER_LANE_(%u+):(%d+)$")
    local l = n and R.lanes[tonumber(n) + 1]
    if not l then return false, "" end
    if prop == "NAME" then if set then l.name = v end return true, l.name end
    if prop == "GUID" then return true, l.guid end
    return false, ""
  end
  function api.GetProjExtState(_, sec, key) return 1, R.ext[sec .. "/" .. key] or "" end
  function api.SetProjExtState(_, sec, key, v) R.ext[sec .. "/" .. key] = v end
  function api.GetNumRegionsOrMarkers() return #R.rm end
  function api.GetRegionOrMarker(_, i) return R.rm[i + 1] end
  function api.GetRegionOrMarkerInfo_Value(_, r, k)
    if k == "B_ISREGION" then return r.region and 1.0 or 0.0 end
    if k == "I_LANENUMBER" then return r.lane + 0.0 end
    if k == "D_STARTPOS" then return r.start end
    if k == "D_ENDPOS" then return r.stop end
    if k == "I_CUSTOMCOLOR" then return r.color + 0.0 end
    if k == "I_INDEX" then for i, x in ipairs(R.rm) do if x == r then return i - 1.0 end end end
    return 0.0
  end
  function api.SetRegionOrMarkerInfo_Value(_, r, k, v) if k == "I_LANENUMBER" then r.lane = v end return true end
  function api.GetSetRegionOrMarkerInfo_String(_, r, k) if k == "P_NAME" then return true, r.name end return false, "" end
  function api.AddRegionOrMarker(_, isrgn, pos, rend, name, _, col)
    R.adds = R.adds + 1
    local r = { region = isrgn, start = pos, stop = isrgn and rend or pos, name = name, color = col, lane = isrgn and 0 or 1 }
    R.rm[#R.rm + 1] = r; sort()
    return r
  end
  function api.DeleteProjectMarkerByIndex(_, idx) R.dels = R.dels + 1; table.remove(R.rm, math.tointeger(idx) + 1) end
  function api.ColorToNative(r, g, b) return (r << 16) | (g << 8) | b end
  function api.PreventUIRefresh() end
  function api.UpdateTimeline() end
  if opts.old then api.AddRegionOrMarker, api.GetRegionOrMarker, api.SetRegionOrMarkerInfo_Value = nil, nil, nil end
  _G.reaper = api
  package.loaded["ma3ts.flags"] = nil
  return R, require("ma3ts.flags")
end

local function in_lane(R, lane)
  local t = {}
  for _, r in ipairs(R.rm) do if r.region and r.lane == lane then t[#t + 1] = string.format("%s %.2f-%.2f", r.name, r.start, r.stop) end end
  return table.concat(t, " / ")
end

---------------------------------------------------------------- Plan aus Markern
do
  local _, flags = fake_reaper()
  local tempo = function() return 120, 4 end
  local ms = core.prepare_markers({
    { id = "{A}", name = "Chorus /f=2b /d=1t ++", t = 14 },
    { id = "{B}", name = "Verse", t = 20 },
    { id = "{C}", name = "Out /f=2,6", t = 30 },
  }, { time0 = 10, tempo = tempo, fade = core.time_spec("1", "t") })
  local p = flags.plan(ms, 10)
  eq(#p, 4, "Delay und Fade für Chorus, Fade für Verse und Out")
  eq(p[1].name, "Delay 1t", "Delay zuerst"); eq(p[1].start, 14, "Delay ab dem Marker (Projektzeit)"); eq(p[1].stop, 16, "1 Takt = 2 s")
  eq(p[2].name, "Fade 2b", "Fade nach dem Delay"); eq(p[2].start, 16, "Fade beginnt nach dem Delay"); eq(p[2].stop, 17, "2 Beats = 1 s")
  eq(p[2].kind, "own", "eigene Zeiten hell")
  eq(p[3].name, "Fade 1t", "Standard-Fade"); eq(p[3].kind, "default", "Standard-Fade grau"); eq(p[3].stop - p[3].start, 2, "1 Takt")
  eq(p[4].name, "Fade 2,6 s", "Sekunden mit Komma")

  local keep = core.prepare_markers({ { id = "{A}", name = "Verse", t = 1 }, { id = "{B}", name = "Hit /d=0,5", t = 2 } }, { tempo = tempo })
  local pk = flags.plan(keep, 0)
  eq(#pk, 1, "Unverändert: nur Marker mit eigenen Zeiten, Fade bleibt in MA")
  eq(pk[1].name, "Delay 0,5 s", "nur Delay")
  eq(#flags.plan(core.prepare_markers({ { id = "{A}", name = "Hit /f=0", t = 1 } }, { tempo = tempo }), 0), 0, "Fade 0 ohne Fahne")
end

---------------------------------------------------------------- Abgleich mit REAPER
do
  local R, flags = fake_reaper()
  reaper.AddRegionOrMarker(0, true, 50, 60, "User Region", -1, 0)
  reaper.AddRegionOrMarker(0, false, 3, 3, "User Marker", -1, 0)
  local want = { { start = 4, stop = 5, name = "Fade 2b", kind = "own" }, { start = 8, stop = 10, name = "Delay 1t", kind = "delay" } }
  eq(flags.sync(0, want), true, "Sync ok")
  eq(#R.lanes, 3, "eigene Lane angehängt")
  eq(R.lanes[3].name, "MA3 Fades", "Lane benannt"); eq(R.lanes[3].locked, 1, "Lane gesperrt")
  eq(in_lane(R, 2), "Fade 2b 4.00-5.00 / Delay 1t 8.00-10.00", "Fahnen in der eigenen Lane")
  eq(in_lane(R, 0), "User Region 50.00-60.00", "Region des Users bleibt")
  eq(#R.rm, 4, "Marker des Users bleibt")

  local adds, dels = R.adds, R.dels
  flags.sync(0, { { start = 4, stop = 5, name = "Fade 2b", kind = "own" }, { start = 8, stop = 10, name = "Delay 1t", kind = "delay" } })
  eq(R.adds - adds, 0, "gleicher Stand: nichts angelegt"); eq(R.dels - dels, 0, "gleicher Stand: nichts gelöscht")
  eq(#R.lanes, 3, "keine zweite Lane")

  adds, dels = R.adds, R.dels
  flags.sync(0, { { start = 4, stop = 5, name = "Fade 2b", kind = "own" }, { start = 9, stop = 11, name = "Delay 1t", kind = "delay" } })
  eq(R.adds - adds, 1, "verschobene Fahne neu"); eq(R.dels - dels, 1, "alte Fahne weg")
  eq(in_lane(R, 2), "Fade 2b 4.00-5.00 / Delay 1t 9.00-11.00", "Lane auf neuem Stand")

  flags.sync(0, { { start = 4, stop = 5, name = "Fade 2b", kind = "default" } })
  eq(in_lane(R, 2), "Fade 2b 4.00-5.00", "andere Farbe = neue Fahne, überzählige gelöscht")

  flags.sync(0, nil)
  eq(in_lane(R, 2), "", "ausgeschaltet: Lane leer")
  eq(R.lanes[3].hidden, 1, "ausgeschaltet: Lane versteckt")
  eq(in_lane(R, 0), "User Region 50.00-60.00", "Region des Users bleibt beim Ausschalten")
  flags.sync(0, want)
  eq(R.lanes[3].hidden, 0, "wieder an: Lane sichtbar")
  eq(#R.lanes, 3, "wieder an: dieselbe Lane")

  table.remove(R.lanes, 3) -- User löscht die Lane samt Regionen
  for i = #R.rm, 1, -1 do if R.rm[i].lane == 2 then table.remove(R.rm, i) end end
  flags.sync(0, want)
  eq(#R.lanes, 3, "gelöschte Lane neu angelegt")
  eq(in_lane(R, 2), "Fade 2b 4.00-5.00 / Delay 1t 8.00-10.00", "Fahnen in der neuen Lane")
end

do
  local R, flags = fake_reaper()
  eq(flags.sync(0, nil), true, "aus und nie an: ok")
  eq(#R.lanes, 2, "aus und nie an: keine Lane angelegt")
end

do
  local R, flags = fake_reaper({ old = true })
  eq(flags.available(), false, "altes REAPER ohne Regionen-API erkannt")
  eq(flags.sync(0, { { start = 1, stop = 2, name = "Fade 1t", kind = "own" } }), false, "altes REAPER: Sync meldet false")
  eq(#R.lanes, 2, "altes REAPER: nichts geändert")
end
