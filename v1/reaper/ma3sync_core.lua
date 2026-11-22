-- ma3sync_core.lua
-- Reine Logik für Reaper → grandMA3 Timecode-Sync (ohne Reaper-API, testbar mit plain Lua).
--
--  * Noten  → Events (Token je Velocity-Zone, Press/Release)
--  * Events → Protokoll-Nachrichten (Payload für  Plugin "ReaperSync" "<payload>")
--  * Payload → OSC-Paket (/cmd ,s)

local M = {}

M.PROTOCOL_VERSION = 1

-- Tokens, die grandMA3 im Timecode als ExecToken kennt.
-- release = true: Note-Ende erzeugt ein Event mit Status Off (Taste loslassen).
M.TOKENS = {
  { name = "Go+",    release = false },
  { name = "Temp",   release = true  },
  { name = "Flash",  release = true  },
  { name = "Top",    release = false },
  { name = "Swop",   release = true  },
  { name = "Toggle", release = false },
  { name = "Go-",    release = false },
  { name = "On",     release = false },
  { name = "Off",    release = false },
}

M.TOKEN_BY_NAME = {}
for i, t in ipairs(M.TOKENS) do
  t.index = i
  M.TOKEN_BY_NAME[t.name] = t
end

-- Standard-Velocity-Zonen: 1–31 Go+, 32–63 Temp, 64–95 Flash, 96–127 Top
function M.default_zones()
  return {
    { min = 1,  max = 31,  token = "Go+"   },
    { min = 32, max = 63,  token = "Temp"  },
    { min = 64, max = 95,  token = "Flash" },
    { min = 96, max = 127, token = "Top"   },
  }
end

-- Mittlere Velocity einer Zone (für die "Note auf Typ setzen"-Aktionen)
function M.zone_velocity(zone)
  return math.floor((zone.min + zone.max) / 2 + 0.5)
end

function M.token_for_velocity(zones, vel)
  for _, z in ipairs(zones) do
    if vel >= z.min and vel <= z.max then return z.token end
  end
  return nil
end

-- Abstand, um den ein Release vor ein direkt folgendes Press desselben Tracks gezogen wird.
-- 20 ms = halbes Frame bei 25 fps; MA löst Events in ms auf.
M.RELEASE_GAP = 0.020
M.EPS = 0.0005

local function round_ms(t) return math.floor(t * 1000 + 0.5) / 1000 end

--[[
 notes:   { {pitch=, vel=, start=sec, stop=sec, label=?}, ... }   (Projektzeit, schon gefiltert)
 mapping: [pitch] = { seq = n, enabled = bool, token = "auto"|tokenname, label = "..." }
 zones:   Velocity-Zonen
 opts:    { seq_base = 101 }   -- Default-Sequenz = seq_base + pitch, falls kein Mapping
 time0:   Projektzeit, die im MA-Timecode 0 entspricht (meist 0)

 Rückgabe: tracks = { {seq=, label=, events={ {time=, token=, on=bool}, ... }}, ... } (nach seq sortiert),
           stats  = { notes=, events=, skipped= }
]]
function M.build(notes, mapping, zones, opts)
  opts = opts or {}
  local seq_base = opts.seq_base or 101
  local time0 = opts.time0 or 0
  local stats = { notes = 0, events = 0, skipped = 0 }

  -- 1) Noten → (seq, token, start, stop)
  local per_seq = {}   -- seq → { label=, items = { {token=, start=, stop=} } }
  local order = {}
  for _, n in ipairs(notes) do
    local m = mapping[n.pitch] or {}
    local enabled = m.enabled ~= false
    local seq = m.seq or (seq_base + n.pitch)
    local token = m.token
    if not token or token == "auto" then token = M.token_for_velocity(zones, n.vel) end
    local tdef = token and M.TOKEN_BY_NAME[token]
    if not enabled or not tdef or not seq or seq < 1 then
      stats.skipped = stats.skipped + 1
    else
      stats.notes = stats.notes + 1
      local s = per_seq[seq]
      if not s then
        s = { label = m.label or n.label, items = {} }
        per_seq[seq] = s
        order[#order + 1] = seq
      end
      if not s.label or s.label == "" then s.label = m.label or n.label end
      s.items[#s.items + 1] = {
        token = token, release = tdef.release,
        start = math.max(0, n.start - time0), stop = math.max(0, n.stop - time0),
      }
    end
  end
  table.sort(order)

  -- 2) pro Sequenz Events bauen
  local tracks = {}
  for _, seq in ipairs(order) do
    local s = per_seq[seq]
    table.sort(s.items, function(a, b)
      if a.start ~= b.start then return a.start < b.start end
      return a.stop < b.stop
    end)

    local events = {}
    -- Release-Tokens: überlappende Noten gleichen Tokens zu einem gehaltenen Bereich verschmelzen,
    -- damit ein frühes Release nicht eine noch gehaltene Note abschaltet.
    local open = {} -- token → Ende des aktuell gehaltenen Bereichs
    for _, it in ipairs(s.items) do
      events[#events + 1] = { time = it.start, token = it.token, on = true }
      if it.release then
        local r = open[it.token]
        if r and r > it.start + M.EPS then
          -- überlappt: Region verlängern, kein Release dazwischen
          if it.stop > r then open[it.token] = it.stop end
        else
          if r then
            -- endet genau dort / kurz vor dem neuen Press: Release davor ziehen
            local t = math.min(r, it.start - M.RELEASE_GAP)
            events[#events + 1] = { time = math.max(0, t), token = it.token, on = false }
          end
          open[it.token] = it.stop
        end
      end
    end
    for tok, stop in pairs(open) do events[#events + 1] = { time = stop, token = tok, on = false } end

    for _, e in ipairs(events) do e.time = round_ms(e.time) end
    table.sort(events, function(a, b)
      if a.time ~= b.time then return a.time < b.time end
      if a.on ~= b.on then return not a.on end -- Off vor On
      return a.token < b.token
    end)
    stats.events = stats.events + #events
    tracks[#tracks + 1] = { seq = seq, label = s.label or "", events = events }
  end
  return tracks, stats
end

---------------------------------------------------------------------------
-- Protokoll
--
--   B|sid|ver|tcNo|tcName|offsetSec|durationSec
--   T|sid|trackIdx|seqNo|label
--   E|sid|trackIdx,token,1|0,time trackIdx,token,1|0,time ...
--   C|sid|nTracks|nEvents
--
-- Alles landet in  Plugin "<name>" "<payload>" – Payload darf daher keine " enthalten.
---------------------------------------------------------------------------

function M.sanitize(s)
  s = tostring(s or "")
  s = s:gsub('[%c"|\\]', " "):gsub("%s+", " "):gsub("^%s+", ""):gsub("%s+$", "")
  return s
end

local function fmt_time(t) return string.format("%.3f", t) end

M.MAX_PAYLOAD = 400

function M.make_payloads(tracks, info)
  local sid = info.sid or string.format("%06x", math.random(0, 0xffffff))
  local out = {}
  out[#out + 1] = table.concat({ "B", sid, M.PROTOCOL_VERSION, info.tc_no, M.sanitize(info.tc_name),
    fmt_time(info.offset or 0), fmt_time(info.duration or 0) }, "|")
  local n_events = 0
  for i, tr in ipairs(tracks) do
    out[#out + 1] = table.concat({ "T", sid, i, tr.seq, M.sanitize(tr.label) }, "|")
  end
  local head = "E|" .. sid .. "|"
  local buf = {}
  local len = #head
  local function flush()
    if #buf > 0 then out[#out + 1] = head .. table.concat(buf, " ") end
    buf = {}; len = #head
  end
  for i, tr in ipairs(tracks) do
    for _, e in ipairs(tr.events) do
      local s = string.format("%d,%s,%d,%s", i, e.token, e.on and 1 or 0, fmt_time(e.time))
      if len + #s + 1 > M.MAX_PAYLOAD then flush() end
      buf[#buf + 1] = s
      len = len + #s + 1
      n_events = n_events + 1
    end
  end
  flush()
  out[#out + 1] = table.concat({ "C", sid, #tracks, n_events }, "|")
  return out, sid
end

-- Vollständiger MA-Befehl für eine Payload
function M.command(plugin_name, payload)
  local p = tostring(plugin_name)
  if not p:match("^%d+$") then p = '"' .. M.sanitize(p) .. '"' end
  return "Plugin " .. p .. ' "' .. payload .. '"'
end

---------------------------------------------------------------------------
-- OSC
---------------------------------------------------------------------------

local function osc_string(s)
  s = s .. "\0"
  local pad = (4 - #s % 4) % 4
  return s .. string.rep("\0", pad)
end

function M.osc_message(address, str_arg)
  return osc_string(address) .. osc_string(",s") .. osc_string(str_arg)
end

function M.osc_address(prefix)
  prefix = (prefix or ""):gsub("^/+", ""):gsub("/+$", "")
  if prefix == "" then return "/cmd" end
  return "/" .. prefix .. "/cmd"
end

---------------------------------------------------------------------------
-- Persistenz (einfache Strings für Reaper-ExtState)
---------------------------------------------------------------------------

-- mapping → "pitch:seq:enabled:token:label;..."
function M.serialize_mapping(mapping)
  local keys = {}
  for k in pairs(mapping) do keys[#keys + 1] = k end
  table.sort(keys)
  local parts = {}
  for _, k in ipairs(keys) do
    local m = mapping[k]
    parts[#parts + 1] = table.concat({ k, m.seq or "", m.enabled == false and 0 or 1, m.token or "auto",
      M.sanitize((tostring(m.label or ""):gsub("[:;]", " "))) }, ":")
  end
  return table.concat(parts, ";")
end

function M.parse_mapping(s)
  local mapping = {}
  for part in (s or ""):gmatch("[^;]+") do
    local p, seq, en, tok, label = part:match("^(%d+):(%d*):([01]):([^:]*):?(.*)$")
    if p then
      mapping[tonumber(p)] = {
        seq = tonumber(seq), enabled = en == "1",
        token = (tok ~= "" and tok) or "auto", label = label ~= "" and label or nil,
      }
    end
  end
  return mapping
end

function M.serialize_zones(zones)
  local parts = {}
  for _, z in ipairs(zones) do parts[#parts + 1] = z.min .. ":" .. z.max .. ":" .. z.token end
  return table.concat(parts, ";")
end

function M.parse_zones(s)
  local zones = {}
  for part in (s or ""):gmatch("[^;]+") do
    local a, b, t = part:match("^(%d+):(%d+):(.+)$")
    if a and M.TOKEN_BY_NAME[t] then zones[#zones + 1] = { min = tonumber(a), max = tonumber(b), token = t } end
  end
  if #zones == 0 then return M.default_zones() end
  return zones
end

-- "03:00:00:00" / "3:00:00" / "10800" → Sekunden
function M.parse_tc(s, fps)
  fps = fps or 25
  s = tostring(s or ""):gsub("%s", "")
  if s:match("^[%d%.]+$") then return tonumber(s) end
  local parts = {}
  for p in s:gmatch("[^:;%.]+") do parts[#parts + 1] = tonumber(p) or 0 end
  local h, m, sec, f = parts[1] or 0, parts[2] or 0, parts[3] or 0, parts[4] or 0
  return h * 3600 + m * 60 + sec + f / fps
end

function M.format_tc(sec, fps)
  fps = fps or 25
  sec = math.max(0, sec or 0)
  local total_frames = math.floor(sec * fps + 0.5)
  local f = total_frames % fps
  local s = math.floor(total_frames / fps)
  return string.format("%02d:%02d:%02d:%02d", s // 3600, (s // 60) % 60, s % 60, f)
end

return M
