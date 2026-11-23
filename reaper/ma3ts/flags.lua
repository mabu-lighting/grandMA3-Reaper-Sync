-- ma3ts/flags.lua
-- Fade-Fahnen: Fade und Delay der Main-Cues als Regionen in einer eigenen Ruler-Lane („MA3 Fades“).
-- Die Lane gehört dem Script: Es legt sie an, sperrt sie gegen Ziehen mit der Maus und gleicht ihre Regionen mit den
-- Markern ab. Andere Lanes, alle Marker und die Regionen anderer Lanes bleiben unberührt.
-- Gemessen in REAPER 7.79 (eigene Instanz): Lanes zählen ab 0. "RULER_LANE_ORDER:<Anzahl>" = -1 hängt eine Lane
-- an. AddRegionOrMarker gibt die Region zurück, I_LANENUMBER legt sie in die Lane (auch in eine gesperrte).
-- Keine dieser Änderungen legt einen Undo-Punkt an.

local core = require("ma3ts.core")

local M = {}

M.LANE_NAME = "MA3 Fades"
local EXT_SECTION, EXT_KEY = "MA3TS_FLAGS", "lane_guid"
local RGB = { own = { 63, 182, 196 }, default = { 139, 154, 163 }, delay = { 95, 110, 119 } }

--[[
 Fahnen zu vorbereiteten Markern (core.prepare_markers, Zeiten relativ zu time0): Delay ab dem Marker, Fade danach.
 Rückgabe in Projektzeit: { {start=, stop=, name="Fade 2b", kind="own"|"default"|"delay"}, ... }
 kind "own": der Marker hat eigene Zeiten (/f oder /d), "default": Standard-Fade aus den Einstellungen.
]]
function M.plan(markers, time0)
  local out = {}
  for _, m in ipairs(markers) do
    local t = (time0 or 0) + m.t
    local delay = m.delay or 0
    if delay > 0 then
      out[#out + 1] = { start = t, stop = t + delay, name = "Delay " .. core.spec_text(m.delay_spec), kind = "delay" }
    end
    if m.fade and m.fade > 0 then
      out[#out + 1] = { start = t + delay, stop = t + delay + m.fade, name = "Fade " .. core.spec_text(m.fade_spec),
        kind = m.own_times and "own" or "default" }
    end
  end
  return out
end

-- Ruler-Lanes und Regionen-API gibt es erst in neueren REAPER-Versionen
function M.available()
  return reaper.AddRegionOrMarker ~= nil and reaper.GetRegionOrMarker ~= nil and reaper.SetRegionOrMarkerInfo_Value ~= nil
end

local function color(kind)
  local c = RGB[kind]
  return reaper.ColorToNative(c[1], c[2], c[3]) | 0x1000000
end

local function key(start, stop, name, col)
  return string.format("%.4f|%.4f|%s|%d", start, stop, name, math.floor(col))
end

local function find_lane(proj)
  local _, guid = reaper.GetProjExtState(proj, EXT_SECTION, EXT_KEY)
  if guid == "" then return nil end
  local lane = math.tointeger(reaper.GetSetProjectInfo(proj, "RULER_LANE_FROM_GUID:" .. guid, 0, false))
  return lane and lane >= 0 and lane or nil
end

local function create_lane(proj)
  local n = math.tointeger(reaper.GetSetProjectInfo(proj, "RULER_LANE_COUNT", 0, false))
  reaper.GetSetProjectInfo(proj, "RULER_LANE_ORDER:" .. n, -1, true)
  if math.tointeger(reaper.GetSetProjectInfo(proj, "RULER_LANE_COUNT", 0, false)) ~= n + 1 then return nil end
  reaper.GetSetProjectInfo_String(proj, "RULER_LANE_NAME:" .. n, M.LANE_NAME, true)
  reaper.GetSetProjectInfo(proj, "RULER_LANE_LOCKED:" .. n, 1, true)
  local _, guid = reaper.GetSetProjectInfo_String(proj, "RULER_LANE_GUID:" .. n, "", false)
  reaper.SetProjExtState(proj, EXT_SECTION, EXT_KEY, guid)
  return n
end

-- Regionen der Lane: { {key=, index=} } (index = interner Index für DeleteProjectMarkerByIndex)
local function lane_regions(proj, lane)
  local list = {}
  for i = 0, reaper.GetNumRegionsOrMarkers(proj) - 1 do
    local rm = reaper.GetRegionOrMarker(proj, i, "")
    local function v(k) return reaper.GetRegionOrMarkerInfo_Value(proj, rm, k) end
    if rm and v("B_ISREGION") == 1 and v("I_LANENUMBER") == lane then
      local _, name = reaper.GetSetRegionOrMarkerInfo_String(proj, rm, "P_NAME", "", false)
      list[#list + 1] = { key = key(v("D_STARTPOS"), v("D_ENDPOS"), name, v("I_CUSTOMCOLOR")), index = v("I_INDEX") }
    end
  end
  return list
end

-- Nur ändern, was abweicht: überzählige Regionen löschen, fehlende anlegen
local function reconcile(proj, lane, want)
  local need = {}
  for _, f in ipairs(want) do
    f.key = key(f.start, f.stop, f.name, color(f.kind))
    need[f.key] = (need[f.key] or 0) + 1
  end
  local drop = {}
  for _, r in ipairs(lane_regions(proj, lane)) do
    if (need[r.key] or 0) > 0 then need[r.key] = need[r.key] - 1 else drop[#drop + 1] = r.index end
  end
  local add = {}
  for _, f in ipairs(want) do
    if (need[f.key] or 0) > 0 then need[f.key] = need[f.key] - 1; add[#add + 1] = f end
  end
  if #drop == 0 and #add == 0 then return end
  reaper.PreventUIRefresh(1)
  table.sort(drop, function(a, b) return a > b end) -- hinten anfangen, die vorderen Indizes bleiben gültig
  for _, idx in ipairs(drop) do reaper.DeleteProjectMarkerByIndex(proj, idx) end
  for _, f in ipairs(add) do
    local rm = reaper.AddRegionOrMarker(proj, true, f.start, f.stop, f.name, -1, color(f.kind))
    if rm then reaper.SetRegionOrMarkerInfo_Value(proj, rm, "I_LANENUMBER", lane) end
  end
  reaper.PreventUIRefresh(-1)
  reaper.UpdateTimeline()
end

-- Bringt die Lane auf den Stand von want (Liste aus M.plan). want = nil leert die Lane und blendet sie aus.
-- Rückgabe: false, wenn REAPER keine Ruler-Lanes kann
function M.sync(proj, want)
  if not M.available() then return false end
  local lane = find_lane(proj)
  if not want then
    if lane then
      reconcile(proj, lane, {})
      reaper.GetSetProjectInfo(proj, "RULER_LANE_HIDDEN:" .. lane, 1, true)
    end
    return true
  end
  lane = lane or create_lane(proj)
  if not lane then return false end
  if reaper.GetSetProjectInfo(proj, "RULER_LANE_HIDDEN:" .. lane, 0, false) ~= 0 then
    reaper.GetSetProjectInfo(proj, "RULER_LANE_HIDDEN:" .. lane, 0, true)
  end
  reconcile(proj, lane, want)
  return true
end

return M
