-- ma3ts/autostart.lua
-- Fenster beim Start von REAPER wieder öffnen. REAPER führt beim Start Scripts/__startup.lua aus; das Script trägt
-- dort oben einen eigenen Abschnitt ein. Der Abschnitt startet die Aktion des Scripts, wenn das Fenster beim Beenden
-- von REAPER offen war (ExtState window_open). Andere Zeilen der Datei bleiben unverändert.
-- Gemessen in REAPER 7.79 (eigene Instanz): Der Abschnitt startet die Aktion bei window_open = "1", sonst nicht; ein
-- Fehler weiter unten in der Datei stört ihn nicht. ReverseNamedCommandLookup liefert den Namen ohne "_".

local M = {}

M.BEGIN = "-- BEGIN MA3 Timecode Sync: Fenster wieder öffnen (vom Script verwaltet)"
M.END = "-- END MA3 Timecode Sync"
M.SECTION, M.KEY = "MA3TimecodeSync", "window_open"

-- Aktion ("_RS…") zu einer Aktionsnummer; nil, wenn das Script nicht über eine Aktion im Hauptbereich läuft
function M.action_of(section, cmd, reverse_lookup)
  if section ~= 0 or type(cmd) ~= "number" or cmd <= 0 then return nil end
  local named = reverse_lookup(cmd)
  if type(named) ~= "string" or named == "" then return nil end
  return named:sub(1, 1) == "_" and named or ("_" .. named)
end

function M.block(action)
  return table.concat({
    M.BEGIN,
    "pcall(function()",
    string.format('  if reaper.GetExtState("%s", "%s") ~= "1" then return end', M.SECTION, M.KEY),
    string.format('  local id = reaper.NamedCommandLookup("%s")', action),
    "  if id ~= 0 then reaper.Main_OnCommand(id, 0) end",
    "end)",
    M.END,
  }, "\n") .. "\n"
end

-- Text ohne den Abschnitt (alle Vorkommen)
function M.remove(text)
  while true do
    local s = text:find(M.BEGIN, 1, true)
    if not s then return text end
    local _, e = text:find(M.END, s, true)
    if not e then return text end
    if text:sub(e + 1, e + 1) == "\n" then e = e + 1 end
    text = text:sub(1, s - 1) .. text:sub(e + 1)
  end
end

-- Text mit dem Abschnitt ganz oben: so läuft er auch, wenn eine spätere Zeile der Datei scheitert
function M.insert(text, action) return M.block(action) .. M.remove(text) end

-- Aktion im Abschnitt oder nil
function M.action_in(text)
  local s = text:find(M.BEGIN, 1, true)
  if not s then return nil end
  return text:match('NamedCommandLookup%("([^"]+)"%)', s)
end

---------------------------------------------------------------------------
-- Datei und Zustand
---------------------------------------------------------------------------

function M.path() return reaper.GetResourcePath() .. "/Scripts/__startup.lua" end

local function read(p)
  local f = io.open(p, "rb")
  if not f then return "" end
  local t = f:read("a")
  f:close()
  return t
end

-- Steht der Abschnitt für diese Aktion in __startup.lua?
function M.enabled(action) return action ~= nil and M.action_in(read(M.path())) == action end

-- Abschnitt eintragen oder entfernen. Bleibt die Datei danach leer, wird sie gelöscht. true oder nil, Fehler.
function M.set(action, on)
  local p = M.path()
  local text = read(p)
  local new = on and M.insert(text, action) or M.remove(text)
  if new == text then return true end
  if new:match("^%s*$") then
    os.remove(p)
    return true
  end
  local tmp = p .. ".tmp"
  local f, err = io.open(tmp, "wb")
  if not f then return nil, err end
  f:write(new)
  f:close()
  local ok, rerr = os.rename(tmp, p)
  if not ok then os.remove(tmp); return nil, rerr end
  return true
end

-- Fenster offen merken: beim Start "1", beim Schließen durch den Benutzer "0". Beim Beenden von REAPER bleibt "1".
function M.mark_open(open) reaper.SetExtState(M.SECTION, M.KEY, open and "1" or "0", true) end

return M
