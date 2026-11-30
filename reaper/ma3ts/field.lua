-- ma3ts/field.lua
-- Eingabefelder der Oberfläche, die erst beim Verlassen gelten (ImGui: IsItemDeactivatedAfterEdit).
-- Solange ein Feld aktiv ist, steht der getippte Wert nur hier. Einstellungen, Analyse und MA sehen ihn erst beim
-- Übernehmen: "1" auf dem Weg zu "12" kommt nie an. Ein Wert, den der Aufrufer ablehnt, verschwindet von selbst,
-- denn danach zeigt das Feld wieder den gespeicherten Wert.
-- owner = Song, dem das Feld gehört (songs: key); nil für globale Felder. Wechselt der Song während der Eingabe,
-- gilt sie nicht: sie gehört zum vorigen Projekt.

local M = {}
M.__index = M

function M.new() return setmetatable({ cells = {} }, M) end

-- draw(shown) zeichnet das Feld mit dem Wert shown und gibt (Wert im Feld, aktiv?, verlassen nach Änderung?) zurück.
-- Rückgabe: (übernehmen?, Wert im Feld)
function M:edit(key, owner, value, draw)
  local c = self.cells[key]
  local v, active, done = draw(c and c.v or value)
  local mine = c == nil or c.owner == owner
  self.cells[key] = active and { v = v, owner = c and c.owner or owner } or nil
  return done and mine, v
end

return M
