-- tests/field_test.lua: Eingabefelder, die erst beim Verlassen gelten (ma3ts/field.lua), wie die Oberfläche sie nutzt
local field = require("ma3ts.field")
local T = require("lib")
local eq = T.eq

-- Ein Zahlenfeld Frame für Frame, typed = was der User gerade eintippt (nil = nichts), dazu der Zustand des Felds in
-- ImGui. Der Aufrufer übernimmt jeden Wert, den field.lua zum Übernehmen freigibt (store.v).
local function number_field(fields, store, owner)
  return function(typed, active, done)
    local commit, v = fields:edit("num", owner(), store.v, function(shown) return typed or shown, active, done end)
    if commit then store.v = v end
    return v
  end
end

do -- "12" tippen: erst beim Verlassen gilt 12, nie das halbe "1"
  local store, fields = { v = 0 }, field.new()
  local frame = number_field(fields, store, function() return "A" end)
  frame(1, true, false)
  eq(store.v, 0, "erste Ziffer getippt: noch nicht übernommen")
  eq(frame(nil, true, false), 1, "Feld zeigt weiter das Getippte")
  frame(12, true, false)
  eq(store.v, 0, "zweite Ziffer getippt: noch nicht übernommen")
  frame(nil, false, true)
  eq(store.v, 12, "beim Verlassen: 12 übernommen")
  eq(frame(nil, false, false), 12, "danach zeigt das Feld den gespeicherten Wert")
end

do -- abgelehnter Text: das Feld zeigt danach wieder den gespeicherten Wert
  local fields, typed = field.new(), "3x"
  local function frame(active, done)
    return fields:edit("ip", nil, "10.0.0.1", function(v) return typed or v, active, done end)
  end
  local commit, shown = frame(true, false)
  eq(commit, false, "Text während der Eingabe nicht übernommen")
  eq(shown, "3x", "Text während der Eingabe sichtbar")
  typed = nil
  commit, shown = frame(false, true)
  eq(commit and shown, "3x", "beim Verlassen zur Prüfung übergeben")
  commit, shown = frame(false, false)
  eq(shown, "10.0.0.1", "abgelehnt: Feld zeigt wieder den gespeicherten Wert")
end

do -- Projektwechsel während der Eingabe: die Eingabe gehört zum vorigen Song und gilt nicht
  local A, B = { v = 1 }, { v = 7 }
  local fields, song = field.new(), "A"
  number_field(fields, A, function() return song end)(5, true, false)
  song = "B"
  number_field(fields, B, function() return song end)(nil, false, true)
  eq(A.v, 1, "Song A unverändert")
  eq(B.v, 7, "Song B bekommt die Eingabe aus A nicht")
end
