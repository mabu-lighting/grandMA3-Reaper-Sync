-- ma3ts/tc.lua
-- Timecode: Bildraten, Sekunden → Timecode (inkl. 29,97 Drop-Frame) und Timecode-Text → Sekunden.

local M = {}

-- Bildrate, wenn weder Projekt noch LTC-Item eine liefern
M.DEFAULT_FPS = 25

-- type = Art-Net-Typ: 0 = Film 24, 1 = EBU 25, 2 = DF 29,97, 3 = SMPTE 30
M.RATES = {
  { id = "24",    label = "24",       type = 0, fps = 24 },
  { id = "25",    label = "25",       type = 1, fps = 25 },
  { id = "29.97", label = "29,97 DF", type = 2, fps = 30, drop = true },
  { id = "30",    label = "30",       type = 3, fps = 30 },
}
M.RATE = {}
for _, r in ipairs(M.RATES) do M.RATE[r.id] = r end

-- Bildrate als Zahl (aus LTC-Item oder Projekt) → Eintrag aus RATES
function M.rate_for(fps)
  fps = fps or M.DEFAULT_FPS
  if math.abs(fps - 24) < 0.5 then return M.RATE["24"] end
  if math.abs(fps - 25) < 0.5 then return M.RATE["25"] end
  if math.abs(fps - 29.97) < 0.02 then return M.RATE["29.97"] end
  if math.abs(fps - 30) < 0.5 then return M.RATE["30"] end
  return M.rate_for(M.DEFAULT_FPS)
end

-- Feste Wahl ("24", "25", "29.97", "30") oder aus der Bildrate des Projekts ("auto")
function M.rate(choice, fps)
  return M.RATE[choice] or M.rate_for(fps)
end

-- Sekunden → h, m, s, f (Drop-Frame: Frame 0 und 1 jeder Minute entfallen, außer alle 10 Minuten)
function M.to_tc(sec, rate)
  sec = math.max(0, sec)
  local h, m, s, f
  if rate.drop then
    local frames = math.floor(sec * 30000 / 1001 + 1e-6)
    local per10 = 17982 -- Frames pro 10 Minuten bei 29,97 DF
    local per1 = 1798   -- Frames pro Minute (ohne die 10er-Minute)
    local d = frames // per10
    local r = frames % per10
    if r > 1 then frames = frames + 18 * d + 2 * ((r - 2) // per1)
    else frames = frames + 18 * d end
    f = frames % 30
    s = (frames // 30) % 60
    m = (frames // 1800) % 60
    h = (frames // 108000) % 24
  else
    local total = math.floor(sec * rate.fps + 1e-6)
    f = total % rate.fps
    local t = total // rate.fps
    s, m, h = t % 60, (t // 60) % 60, (t // 3600) % 24
  end
  return h, m, s, f
end

function M.format(h, m, s, f, drop)
  return string.format("%02d:%02d:%02d%s%02d", h, m, s, drop and ";" or ":", f)
end

-- Sekunden → "hh:mm:ss:ff" ("hh:mm:ss;ff" bei Drop-Frame)
function M.text(sec, rate)
  local h, m, s, f = M.to_tc(sec, rate)
  return M.format(h, m, s, f, rate.drop)
end

-- "hh:mm:ss:ff" (auch mit ; oder .) oder Sekunden → Sekunden; Unlesbares zählt als 0
function M.parse_tc(s, fps)
  fps = fps or M.DEFAULT_FPS
  s = tostring(s or ""):gsub("%s", "")
  local plain = s:match("^[%d%.]+$") and tonumber(s)
  if plain then return plain end
  local p = {}
  for x in s:gmatch("[^:;%.]+") do p[#p + 1] = tonumber(x) or 0 end
  return (p[1] or 0) * 3600 + (p[2] or 0) * 60 + (p[3] or 0) + (p[4] or 0) / fps
end

return M
