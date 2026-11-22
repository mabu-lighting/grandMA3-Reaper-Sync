-- Setzt die Velocity der markierten Noten im aktiven MIDI-Editor auf die Zone eines Tokens.
-- Wird von den Skripten "MA3 Sync - Noten auf … setzen.lua" aufgerufen.
local SCRIPT_DIR = debug.getinfo(1, "S").source:match("^@(.*[/\\])") or ""
package.path = SCRIPT_DIR .. "?.lua;" .. package.path
local core = require("ma3sync_core")

return function(token)
  local _, z = reaper.GetProjExtState(0, "MA3Sync", "zones")
  local zone
  for _, zz in ipairs(core.parse_zones(z)) do
    if zz.token == token then zone = zz; break end
  end
  if not zone then
    reaper.MB("Keine Velocity-Zone für \"" .. token .. "\" eingerichtet (MA3_ReaperSync.lua → Velocity → Taste).", "MA3 Sync", 0)
    return
  end
  local vel = core.zone_velocity(zone)

  local editor = reaper.MIDIEditor_GetActive()
  local takes = {}
  if editor then
    local i = 0
    while true do
      local take = reaper.MIDIEditor_EnumTakes(editor, i, true)
      if not take then break end
      takes[#takes + 1] = take
      i = i + 1
    end
  else
    for i = 0, reaper.CountSelectedMediaItems(0) - 1 do
      local take = reaper.GetActiveTake(reaper.GetSelectedMediaItem(0, i))
      if take and reaper.TakeIsMIDI(take) then takes[#takes + 1] = take end
    end
  end

  reaper.Undo_BeginBlock()
  local n = 0
  for _, take in ipairs(takes) do
    local idx = reaper.MIDI_EnumSelNotes(take, -1)
    while idx ~= -1 do
      reaper.MIDI_SetNote(take, idx, nil, nil, nil, nil, nil, nil, vel, true)
      n = n + 1
      idx = reaper.MIDI_EnumSelNotes(take, idx)
    end
    reaper.MIDI_Sort(take)
  end
  reaper.Undo_EndBlock(string.format("MA3 Sync: %d Noten auf %s (Velocity %d)", n, token, vel), -1)
end
