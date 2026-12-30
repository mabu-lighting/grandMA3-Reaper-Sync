-- @description MA3 Timecode Sync – Marker als Main-Sequenz, MIDI-Noten als Bumps, live nach grandMA3
-- @version 4.11.1
-- @about
--   Reaper-Marker werden zu Cues einer Main-Sequenz (Go+/Goto im Timecode),
--   MIDI-Noten zu Bumps auf Sequenzen: Press am Note-Anfang, Unpress (Loslassen oder ein anderer Trigger) am Ende.
--   Übertragung über einen eigenen UDP-Socket an das grandMA3-Plugin "ReaperSync".
--
-- Dieses Script ist nur Oberfläche und Schleife. Song-Zustand und Sync: ma3ts/songs.lua.

local SCRIPT_DIR = debug.getinfo(1, "S").source:match("^@(.*[/\\])") or ""

-- Version aus dem Kopf dieses Scripts ("-- @version"), dieselbe Angabe, die Installer und ReaPack lesen
local SCRIPT_VERSION = (function()
  local fh = io.open(debug.getinfo(1, "S").source:sub(2))
  local head = fh and fh:read(300) or ""
  if fh then fh:close() end
  return head:match("@version%s+(%S+)") or "?"
end)()
package.path = SCRIPT_DIR .. "?.lua;" .. package.path
local core = require("ma3ts.core")
local protocol = require("ma3ts.protocol")
local netlib = require("ma3ts.net")
local artnet = require("ma3ts.artnet")
local adapters = require("ma3ts.adapters")
local tc = require("ma3ts.tc")
local palette = require("ma3ts.palette")
local settings = require("ma3ts.settings")
local project = require("ma3ts.project")
local songs = require("ma3ts.songs")
local flags = require("ma3ts.flags")
local field = require("ma3ts.field")
local autostart = require("ma3ts.autostart")
local plugin_files = require("ma3ts.plugin_files")

if not reaper.ImGui_CreateContext then
  reaper.MB("Dieses Skript braucht die Erweiterung ReaImGui (über ReaPack installieren).", "MA3 Timecode Sync", 0)
  return
end

-- Natives ReaImGui-API: ImGui.Begin → reaper.ImGui_Begin, Konstanten als Werte
local ImGui = setmetatable({}, {
  __index = function(t, k)
    local v = reaper["ImGui_" .. k]
    if v == nil then error("ReaImGui kennt " .. k .. " nicht – bitte ReaImGui aktualisieren.", 2) end
    -- Konstanten (Col_…, StyleVar_…, TableFlags_…) sind Funktionen ohne Argumente; Objekt-Methoden nicht
    local fn_prefix = k:match("^(%w+)_")
    if type(v) == "function" and fn_prefix and fn_prefix ~= "DrawList" and fn_prefix ~= "ListClipper"
        and fn_prefix ~= "Viewport" and fn_prefix ~= "TextFilter" and fn_prefix ~= "Image" and fn_prefix ~= "Function" then
      v = v()
    end
    rawset(t, k, v)
    return v
  end,
})

---------------------------------------------------------------------------
-- Verbindung, Song, Art-Net, Transport
---------------------------------------------------------------------------

local socket = netlib.load_socket(SCRIPT_DIR, reaper.GetResourcePath())
local net = socket and netlib.new(socket, reaper.time_precise)
  or netlib.offline("LuaSocket fehlt", "MA3 Timecode Sync neu installieren (bringt LuaSocket mit)")
local song = songs.new({ settings = settings, project = project, net = net, flags = flags, clock = reaper.time_precise })
local G = settings.load_global() -- globale Einstellungen (Verbindung, Art-Net): gehören der Oberfläche
local an = artnet.sender(socket)
local net_adapters = adapters.new(adapters.reaper_run)

-- Reaper-Aktionen zu den Transport-Befehlen aus den MA-Macros (Namen und Beschriftung: protocol.TRANSPORT)
local TRANSPORT_ACTION = {
  playpause = 40073, -- Transport: Play/pause
  forward   = 40085, -- Transport: Fast forward a little bit
  back      = 40084, -- Transport: Rewind a little bit
}
local remote = { text = nil, time = 0 }

net.on_transport = function(cmd)
  local t, id = protocol.TRANSPORT_BY_NAME[cmd], TRANSPORT_ACTION[cmd]
  if not (t and id) then return end
  reaper.Main_OnCommand(id, 0)
  remote.text, remote.time = "MA: " .. t.label, reaper.time_precise()
end

---------------------------------------------------------------------------
-- Gestaltung
---------------------------------------------------------------------------

-- ImGui-Farben sind 0xRRGGBBAA
local function rgba(rgb) return (rgb << 8) | 0xFF end
local C = {}
for k, v in pairs(palette) do C[k] = rgba(v) end
local TRIG_COLOR = {
  ["Top"] = C.green, ["Go+"] = C.blue, ["Go-"] = C.blue, ["Goto"] = C.accent, ["Temp"] = C.warn,
  ["Flash"] = rgba(0xFF8A3D), ["Swop"] = rgba(0xFF5C8A), ["Black"] = rgba(0x8A909C), ["On"] = rgba(0x9BE15D),
  ["Off"] = rgba(0x8A909C), ["Toggle"] = rgba(0xB18CFF), ["Pause"] = rgba(0xB18CFF), ["Kill"] = rgba(0xFF5C8A),
}
local TRIG_HINT = {
  ["Top"] = "Startet die Sequenz beim ersten Cue", ["Go+"] = "Nächster Cue", ["Go-"] = "Voriger Cue",
  ["Goto"] = "Springt auf einen festen Cue",
  ["Temp"] = "An, solange gedrückt", ["Flash"] = "Flash, solange gedrückt", ["Swop"] = "Swop, solange gedrückt",
  ["Black"] = "Dunkel, solange gedrückt",
  ["On"] = "Schaltet ein", ["Off"] = "Schaltet aus", ["Toggle"] = "Schaltet um", ["Pause"] = "Hält die Sequenz an",
  ["Kill"] = "Schaltet die Sequenz ein und alle anderen aus",
}
local function trig_color(name) return TRIG_COLOR[name] or C.dim end
local function needs_cue(trigger) local t = protocol.TRIGGER[trigger]; return t ~= nil and t.cue == true end
local CUE_W = 54 -- Breite des Ziel-Cue-Felds neben einer Auswahl (Goto)

local ctx = ImGui.CreateContext("MA3 Timecode Sync")
local F = { regular = ImGui.CreateFont("sans-serif"), bold = ImGui.CreateFont("sans-serif", ImGui.FontFlags_Bold) }
ImGui.Attach(ctx, F.regular)
ImGui.Attach(ctx, F.bold)

local function with_alpha(col, a) return (col & 0xFFFFFF00) | math.floor(a * 255) end

local function push_theme()
  local cols = {
    { ImGui.Col_WindowBg, C.bg }, { ImGui.Col_ChildBg, 0 }, { ImGui.Col_PopupBg, C.panel2 },
    { ImGui.Col_Border, C.border }, { ImGui.Col_Text, C.text }, { ImGui.Col_TextDisabled, C.dim },
    { ImGui.Col_FrameBg, C.panel2 }, { ImGui.Col_FrameBgHovered, C.panel3 }, { ImGui.Col_FrameBgActive, C.panel3 },
    { ImGui.Col_Button, C.panel2 }, { ImGui.Col_ButtonHovered, C.panel3 }, { ImGui.Col_ButtonActive, C.border },
    { ImGui.Col_Header, C.panel3 }, { ImGui.Col_HeaderHovered, C.panel3 }, { ImGui.Col_HeaderActive, C.border },
    { ImGui.Col_Tab, C.bg }, { ImGui.Col_TabHovered, C.panel2 }, { ImGui.Col_TabSelected, C.panel },
    { ImGui.Col_TableHeaderBg, C.panel }, { ImGui.Col_TableRowBg, 0 }, { ImGui.Col_TableRowBgAlt, 0xFFFFFF06 },
    { ImGui.Col_TableBorderLight, C.border }, { ImGui.Col_TableBorderStrong, C.border },
    { ImGui.Col_TitleBg, C.bg }, { ImGui.Col_TitleBgActive, C.bg }, { ImGui.Col_CheckMark, C.accent },
    { ImGui.Col_SliderGrab, C.accent }, { ImGui.Col_Separator, C.border }, { ImGui.Col_ScrollbarBg, 0 },
    { ImGui.Col_ScrollbarGrab, C.panel3 }, { ImGui.Col_NavCursor, C.accent },
  }
  for _, c in ipairs(cols) do ImGui.PushStyleColor(ctx, c[1], c[2]) end
  local vars = {
    { ImGui.StyleVar_WindowPadding, 16, 14 }, { ImGui.StyleVar_FramePadding, 9, 6 },
    { ImGui.StyleVar_ItemSpacing, 8, 8 }, { ImGui.StyleVar_CellPadding, 8, 6 },
    { ImGui.StyleVar_FrameRounding, 6 }, { ImGui.StyleVar_ChildRounding, 10 }, { ImGui.StyleVar_PopupRounding, 8 },
    { ImGui.StyleVar_TabRounding, 6 }, { ImGui.StyleVar_GrabRounding, 6 }, { ImGui.StyleVar_ScrollbarRounding, 6 },
    { ImGui.StyleVar_WindowRounding, 8 }, { ImGui.StyleVar_FrameBorderSize, 0 }, { ImGui.StyleVar_PopupBorderSize, 1 },
  }
  for _, v in ipairs(vars) do ImGui.PushStyleVar(ctx, v[1], v[2], v[3]) end
  ImGui.PushFont(ctx, F.regular, 14)
  return #cols, #vars
end

local function text_dim(s) ImGui.TextColored(ctx, C.dim, s) end

local function bold(s, size, col)
  ImGui.PushFont(ctx, F.bold, size or 14)
  if col then ImGui.TextColored(ctx, col, s) else ImGui.Text(ctx, s) end
  ImGui.PopFont(ctx)
end

local function hint(s)
  if s and s ~= "" and ImGui.IsItemHovered(ctx) then ImGui.SetTooltip(ctx, s) end
end

local LABEL_W = 78
local function row_label(s, x0)
  ImGui.AlignTextToFramePadding(ctx)
  text_dim(s)
  ImGui.SameLine(ctx, x0 + LABEL_W)
end

local function section(title, first)
  if not first then ImGui.Dummy(ctx, 0, 8) end
  bold(title, 14)
end

local function status_dot(col)
  local x, y = ImGui.GetCursorScreenPos(ctx)
  local h = ImGui.GetTextLineHeight(ctx)
  ImGui.DrawList_AddCircleFilled(ImGui.GetWindowDrawList(ctx), x + 5, y + h / 2, 4, col)
  ImGui.Dummy(ctx, 12, h)
  ImGui.SameLine(ctx, 0, 6)
end

-- Breite eines Etiketts (pill): Text, Punkt links und Rand
local function pill_width(label) return ImGui.CalcTextSize(ctx, label) + 34 end

-- Rundes Etikett mit Punkt; gibt true bei Klick zurück
local function pill(id, label, col)
  local _, th = ImGui.CalcTextSize(ctx, label)
  local w, h = pill_width(label), th + 12
  local x, y = ImGui.GetCursorScreenPos(ctx)
  local clicked = ImGui.InvisibleButton(ctx, id, w, h)
  local dl = ImGui.GetWindowDrawList(ctx)
  local hov = ImGui.IsItemHovered(ctx)
  ImGui.DrawList_AddRectFilled(dl, x, y, x + w, y + h, hov and C.panel3 or C.panel2, h / 2)
  ImGui.DrawList_AddCircleFilled(dl, x + 14, y + h / 2, 4.5, col)
  ImGui.DrawList_AddCircleFilled(dl, x + 14, y + h / 2, 8, with_alpha(col, 0.18))
  ImGui.DrawList_AddText(dl, x + 26, y + 6, C.text, label)
  return clicked
end

-- Laufende Werte wie ein Timecode in festen Zellen: Die Schrift hat verschieden breite Ziffern, sonst wandert
-- bei jedem Frame alles daneben. Ziffern und "-" (Platzhalter für Ziffern) teilen eine Zelle, ebenso : ; .
local function cell_of(ch)
  if ch:match("^[%d%-]$") then return "digit" end
  if ch:match("^[:;%.]$") then return "sep" end
  return nil
end

local function cell_widths()
  local w = { digit = ImGui.CalcTextSize(ctx, "-"), sep = 0 }
  for d = 0, 9 do w.digit = math.max(w.digit, (ImGui.CalcTextSize(ctx, tostring(d)))) end
  for _, c in ipairs({ ":", ";", "." }) do w.sep = math.max(w.sep, (ImGui.CalcTextSize(ctx, c))) end
  return w
end

local function fixed_width(s)
  local cw, w = cell_widths(), 0
  for ch in s:gmatch(utf8.charpattern) do w = w + (cw[cell_of(ch)] or ImGui.CalcTextSize(ctx, ch)) end
  return w
end

local function draw_fixed(dl, x, y, col, s)
  local cw = cell_widths()
  for ch in s:gmatch(utf8.charpattern) do
    local tw = ImGui.CalcTextSize(ctx, ch)
    local w = cw[cell_of(ch)] or tw
    ImGui.DrawList_AddText(dl, x + (w - tw) / 2, y, col, ch)
    x = x + w
  end
end

local SWITCH_W, SWITCH_H, SWITCH_GAP = 36, 20, 10
local function switch_width(label)
  return SWITCH_W + (label and SWITCH_GAP + ImGui.CalcTextSize(ctx, label) or 0)
end

-- Schalter mit Beschriftung; gibt (geändert, neuer Wert) zurück
local function switch(id, value, label)
  local h, w = SWITCH_H, SWITCH_W
  local x, y = ImGui.GetCursorScreenPos(ctx)
  local clicked = ImGui.InvisibleButton(ctx, id, switch_width(label), h)
  if clicked then value = not value end
  local dl = ImGui.GetWindowDrawList(ctx)
  ImGui.DrawList_AddRectFilled(dl, x, y, x + w, y + h, value and C.accent or C.panel3, h / 2)
  ImGui.DrawList_AddCircleFilled(dl, value and (x + w - h / 2) or (x + h / 2), y + h / 2, h / 2 - 3, value and C.on_accent or C.dim)
  if label then ImGui.DrawList_AddText(dl, x + w + SWITCH_GAP, y + 2, C.text, label) end
  return clicked, value
end

-- Schalter in einer Zeile mit Feldern und Knöpfen: senkrecht mittig zur Feldhöhe. y = Oberkante der Zeile
-- (ohne Angabe die aktuelle Zeile).
local function row_switch(id, value, label, y)
  ImGui.SetCursorPosY(ctx, (y or ImGui.GetCursorPosY(ctx)) + (ImGui.GetFrameHeight(ctx) - SWITCH_H) / 2)
  return switch(id, value, label)
end

local function segmented(id, options, current)
  local changed, value = false, current
  ImGui.PushID(ctx, id)
  for i, opt in ipairs(options) do
    if i > 1 then ImGui.SameLine(ctx, 0, 2) end
    local sel = opt == current
    ImGui.PushStyleColor(ctx, ImGui.Col_Button, sel and C.accent or C.panel2)
    ImGui.PushStyleColor(ctx, ImGui.Col_ButtonHovered, sel and C.accent or C.panel3)
    ImGui.PushStyleColor(ctx, ImGui.Col_Text, sel and C.on_accent or C.text)
    if ImGui.Button(ctx, opt) and not sel then changed, value = true, opt end
    ImGui.PopStyleColor(ctx, 3)
  end
  ImGui.PopID(ctx)
  return changed, value
end

-- segmented() über Paare {Wert, Beschriftung}
local function choice(id, pairs_, current)
  local labels, cur = {}, nil
  for i, p in ipairs(pairs_) do labels[i] = p[2]; if p[1] == current then cur = p[2] end end
  local c, l = segmented(id, labels, cur or labels[1])
  if c then for _, p in ipairs(pairs_) do if p[2] == l then return true, p[1] end end end
  return false, current
end

local function primary_button(label, w, h, enabled)
  ImGui.PushStyleColor(ctx, ImGui.Col_Button, enabled and C.accent or C.panel2)
  ImGui.PushStyleColor(ctx, ImGui.Col_ButtonHovered, enabled and C.accent_hi or C.panel2)
  ImGui.PushStyleColor(ctx, ImGui.Col_ButtonActive, enabled and C.accent_lo or C.panel2)
  ImGui.PushStyleColor(ctx, ImGui.Col_Text, enabled and C.on_accent or C.faint)
  ImGui.PushFont(ctx, F.bold, 15)
  local clicked = ImGui.Button(ctx, label, w, h)
  ImGui.PopFont(ctx)
  ImGui.PopStyleColor(ctx, 4)
  return clicked and enabled
end

local function card_begin(id, bg)
  ImGui.PushStyleColor(ctx, ImGui.Col_ChildBg, bg or C.panel)
  ImGui.PushStyleVar(ctx, ImGui.StyleVar_WindowPadding, 14, 12)
  return ImGui.BeginChild(ctx, id, 0, 0,
    ImGui.ChildFlags_AlwaysUseWindowPadding | ImGui.ChildFlags_AutoResizeY, ImGui.WindowFlags_NoScrollbar)
end
local function card_end(visible)
  if visible then ImGui.EndChild(ctx) end
  ImGui.PopStyleVar(ctx)
  ImGui.PopStyleColor(ctx)
end

---------------------------------------------------------------------------
-- Oberfläche. Pro Frame: S, R = Song-Einstellungen und Analyse des aktiven Songs; G = globale Einstellungen.
-- edited = S in diesem Frame geändert (am Ende des Frames speichert und analysiert song:changed()),
-- edited_global = G geändert (am Ende des Frames settings.save_global). Eingabefelder ändern S und G erst beim
-- Verlassen (committed).
---------------------------------------------------------------------------

local S, R
local edited, edited_global = false, false
local TAB_SETTINGS = 3
local ui = { tab = 1, show_warn = false }

-- Aktion dieses Scripts ("_RS…") für den Autostart; nil, wenn es nicht über die Aktionsliste läuft
local ACTION = (function()
  local _, _, section, cmd = reaper.get_action_context()
  return autostart.action_of(section, cmd)
end)()
ui.autostart = autostart.enabled(ACTION)

-- Eingabefeld, das erst beim Verlassen gilt: siehe ma3ts/field.lua. widget = ImGui-Aufruf des Felds.
-- owner = song.key (Felder in S) oder GLOBAL (Felder in G).
local fields = field.new()
local GLOBAL = "global"
local function committed(key, owner, value, widget)
  return fields:edit(key, owner, value, function(shown)
    local _, v = widget(shown)
    return v, ImGui.IsItemActive(ctx), ImGui.IsItemDeactivatedAfterEdit(ctx)
  end)
end

local function text_input(key, owner, id, hint_text, value, flags)
  return committed(key, owner, value, function(shown) return ImGui.InputTextWithHint(ctx, id, hint_text, shown, flags) end)
end

-- Knopf, der einen Sync sendet: gesperrt, solange keiner möglich ist (song:can_sync)
local function sync_button(label, small)
  ImGui.BeginDisabled(ctx, not song:can_sync())
  local clicked
  if small then clicked = ImGui.SmallButton(ctx, label) else clicked = ImGui.Button(ctx, label) end
  ImGui.EndDisabled(ctx)
  return clicked
end

-- Besitzer eines Listeneintrags, wenn er zu einem anderen Projekt gehört: dessen Name, sonst nil
local function foreign_owner(owner)
  return owner and owner.id ~= S.project_id and tostring(owner.project) or nil
end

-- Beschriftung einer Pool-Nummer; new_name = Name, den MA für eine neue Nummer anlegt
local function pool_label(what, no, new_name)
  if not no then return "– wählen –" end
  local n = net:entry(what, no)
  if n then return string.format("%d  %s", no, n) end
  local known = net:list_complete(what)
  if known and new_name ~= "" then return string.format("%d  (neu: %s)", no, new_name) end
  return string.format("%d  %s", no, known and "(neu)" or new_name)
end

local picker = { filter = "" }
-- Höchstens so viele Zeilen je Frame: Jede Zeile kostet Zeit (ohne ListClipper), mehr liest niemand; die Suche grenzt ein.
local PICK_MAX = 400

-- Popup mit Suche über die MA-Liste what (protocol.LISTS); gibt (geändert, nummer) zurück.
-- suggest() → freie Nummer für die Zeile „Auto“ ganz oben, oder nil
local function pool_picker(id, what, current, width, new_name, suggest)
  local changed, value = false, current
  local label = pool_label(what, current, new_name)
  ImGui.PushStyleVar(ctx, ImGui.StyleVar_ButtonTextAlign, 0, 0.5)
  if ImGui.Button(ctx, label .. "##" .. id, width or -1) then
    picker.filter = ""
    ImGui.OpenPopup(ctx, "pick" .. id)
  end
  ImGui.PopStyleVar(ctx)
  ImGui.SetNextWindowSizeConstraints(ctx, 320, 120, 420, 420)
  if ImGui.BeginPopup(ctx, "pick" .. id) then
    if ImGui.IsWindowAppearing(ctx) then ImGui.SetKeyboardFocusHere(ctx) end
    ImGui.SetNextItemWidth(ctx, -1)
    local _, f = ImGui.InputTextWithHint(ctx, "##filter", "Suchen oder Nummer eingeben …", picker.filter)
    picker.filter = f
    local num = tonumber(f)
    if num and num >= 1 and num <= protocol.MAX_POOL then
      local exists = net:entry(what, math.floor(num))
      local new_txt = new_name ~= "" and ("neu anlegen als \"" .. new_name .. "\"") or "neu anlegen"
      if ImGui.Selectable(ctx, string.format("%d  %s", math.floor(num), exists or new_txt), false) then
        changed, value = true, math.floor(num)
      end
      ImGui.Separator(ctx)
    end
    local auto = f == "" and suggest and suggest() or nil
    if auto then
      ImGui.PushStyleColor(ctx, ImGui.Col_Text, C.accent)
      if ImGui.Selectable(ctx, string.format("Auto: %d  %s", auto, new_name), false) then changed, value = true, auto end
      ImGui.PopStyleColor(ctx)
      hint(net:list_complete(what) and "Nächste freie Nummer dieses Songs"
        or "Nächste Nummer dieses Songs. Nicht geprüft, ob sie in MA schon belegt ist: Die Liste aus MA fehlt noch.")
      ImGui.Separator(ctx)
    end
    local keys = {}
    local fl = f:lower()
    for _, e in ipairs(net:entries(what)) do
      if fl == "" or tostring(e.no):find(fl, 1, true) or tostring(e.name):lower():find(fl, 1, true) then keys[#keys + 1] = e end
    end
    if #keys == 0 then
      text_dim(net.connected and "Keine Treffer" or "MA nicht verbunden – Nummer eingeben")
    end
    local row_h = ImGui.GetTextLineHeightWithSpacing(ctx)
    if #keys > 0 and ImGui.BeginChild(ctx, "list", 0, math.min(#keys, 12) * row_h + 4) then
      for i = 1, math.min(#keys, PICK_MAX) do
        local e = keys[i]
        local owner = foreign_owner(e.owner)
        local suffix = owner and ("   [" .. owner .. "]") or ""
        if ImGui.Selectable(ctx, string.format("%-5d %s%s", e.no, tostring(e.name), suffix), e.no == current) then changed, value = true, e.no end
      end
      if #keys > PICK_MAX then text_dim(string.format("… %d weitere, Suche verfeinern", #keys - PICK_MAX)) end
      ImGui.EndChild(ctx)
    end
    if changed then ImGui.CloseCurrentPopup(ctx) end
    ImGui.EndPopup(ctx)
  end
  return changed, value
end

local function connection_popup()
  ImGui.SetNextItemWidth(ctx, 170)
  local c1, ip = text_input("ip", GLOBAL, "IP", "127.0.0.1", G.ip)
  if c1 then G.ip = ip; edited_global = true end
  ImGui.SetNextItemWidth(ctx, 170)
  local c2, port = committed("port", GLOBAL, G.port, function(v) return ImGui.InputInt(ctx, "Port", v, 0) end)
  if c2 then G.port = math.min(65535, math.max(1, port)); edited_global = true end
  ImGui.SetNextItemWidth(ctx, 170)
  local done, typed = text_input("key", GLOBAL, "Schlüssel", "ohne", G.key, ImGui.InputTextFlags_Password)
  local key = typed:gsub("^%s+", ""):gsub("%s+$", "")
  local problem = protocol.key_problem(key)
  if done then
    if not problem then G.key = key; edited_global = true end
  elseif problem then
    ImGui.TextColored(ctx, C.red, problem)
  end
  if net.connected and net.info then
    local txt = string.format("MA %s  ·  Plugin %s  ·  Script %s", tostring(net.info.ma), tostring(net.info.plugin), SCRIPT_VERSION)
    if tostring(net.info.plugin) == SCRIPT_VERSION then text_dim(txt)
    else
      ImGui.TextColored(ctx, C.warn, txt)
      hint("Plugin und Script haben verschiedene Versionen. In MA das Plugin aus der Bibliothek neu importieren und starten.")
    end
  else
    text_dim("Script " .. SCRIPT_VERSION .. "  ·  " .. (net.remedy or "onPC: Menu › Network › MA-Net Interface setzen"))
  end
end

local function header_row(x0, w)
  row_label("Projekt", x0)
  ImGui.SetNextItemWidth(ctx, math.min(260, w * 0.45))
  local done, typed = text_input("pname", song.key, "##pname", "z. B. Opening", S.project_name)
  if done then
    local clean = protocol.clean(typed)
    if clean ~= "" then S.project_name = clean; edited = true end
  end

  local label, col
  if net.connected then label, col = "MA · " .. tostring(net.info and net.info.show or "verbunden"), C.green
  elseif net.problem then label, col = net.problem, C.red
  else label, col = "Keine Verbindung", C.red end
  if remote.text and reaper.time_precise() - remote.time < 1.5 then label, col = remote.text, C.blue end
  ImGui.SameLine(ctx, x0 + w - pill_width(label))
  if pill("conn", label, col) then ImGui.OpenPopup(ctx, "conn_popup") end
  if ImGui.BeginPopup(ctx, "conn_popup") then
    connection_popup()
    ImGui.EndPopup(ctx)
  end
end

-- Entscheidung bei alten Projekten, Kopien und unlesbaren Einstellungen; bis dahin ist der Sync gesperrt
local function project_banner()
  if not S._pending then return end
  local vis = card_begin("pending", with_alpha(C.accent, 0.14))
  if vis then
    if S._pending == "unreadable" then
      bold("Einstellungen unlesbar", 15, C.accent)
      text_dim("Die gespeicherten Einstellungen dieses Projekts lassen sich nicht lesen.")
      text_dim("Sie bleiben unverändert bis „Neu einrichten“. Bis dahin wird nichts gesendet.")
      if primary_button("Neu einrichten", 150, 30, true) then song:new_song() end
    elseif S._pending == "legacy" then
      bold("Einstellungen prüfen", 15, C.accent)
      text_dim("Dieses Projekt stammt aus einer älteren Version. Bis zur Bestätigung wird nichts gesendet.")
      if primary_button("Einstellungen stimmen", 190, 30, true) then song:confirm() end
    else
      bold("Neuer Song oder dasselbe Projekt?", 15, C.accent)
      text_dim("Die Datei liegt an einem neuen Ort. Bis zur Antwort wird nichts gesendet.")
      hint("Zuletzt gespeichert unter: " .. tostring(S.project_path))
      if primary_button("Neuer Song", 130, 30, true) then song:new_song() end
      ImGui.SameLine(ctx)
      if ImGui.Button(ctx, "Dasselbe Projekt", 150, 30) then song:confirm() end
    end
  end
  card_end(vis)
  ImGui.Spacing(ctx)
end

-- Eine Zeile: was gerade Sache ist. Details stecken im Tooltip.
local function status_line()
  if S._pending then return end
  local result = song.result
  if an.err then
    status_dot(C.red); ImGui.TextColored(ctx, C.red, "Art-Net Timecode: " .. an.err)
  end
  if not net.connected and net.problem then
    status_dot(C.red); ImGui.Text(ctx, net.problem .. "  ·  " .. (net.remedy or "Verbindung oben rechts prüfen"))
  elseif not net.connected then
    status_dot(C.faint); text_dim("In MA starten:  Plugin \"ReaperSync\"")
  elseif song:is_sending() then
    status_dot(C.accent); text_dim("Sende …")
  elseif not S.tc_no then
    status_dot(C.accent); ImGui.Text(ctx, "Timecode wählen")
  elseif result and result.conflict then
    for _, c in ipairs(result.conflicts or {}) do
      status_dot(C.warn)
      ImGui.Text(ctx, string.format("%s %d %s", c.kind, c.no,
        c.owner and ("gehört zu " .. tostring(c.owner)) or "gehört noch keinem Projekt"))
    end
    if sync_button("Für " .. S.project_name .. " übernehmen") then song:takeover() end
    hint("Das Ziel gehört danach zu diesem Projekt, die Tracks der gesendeten Sequenzen werden ersetzt.")
  elseif result and not result.ok then
    status_dot(C.red)
    ImGui.PushStyleColor(ctx, ImGui.Col_Text, C.red)
    ImGui.TextWrapped(ctx, result.msg or "Fehler")
    ImGui.PopStyleColor(ctx)
  elseif result then
    local current = song:is_current()
    status_dot(current and C.green or C.accent)
    ImGui.Text(ctx, current and ("Aktuell  ·  " .. result.time) or "Geändert, noch nicht gesendet")
    hint(result.msg)
    local nw = result.warnings and #result.warnings or 0
    if nw > 0 then
      ImGui.SameLine(ctx, 0, 12)
      ImGui.PushStyleColor(ctx, ImGui.Col_Text, C.warn)
      if ImGui.SmallButton(ctx, nw == 1 and "1 Hinweis" or (nw .. " Hinweise")) then ui.show_warn = not ui.show_warn end
      ImGui.PopStyleColor(ctx)
    end
    if ui.show_warn then
      for _, wtx in ipairs(result.warnings or {}) do ImGui.TextColored(ctx, C.warn, wtx) end
    end
  else
    status_dot(C.faint); text_dim("Bereit")
  end
  if not song:is_saved() then
    text_dim("Projekt speichern, sonst gehen die Einstellungen verloren")
  end
end

-- Nachfrage für Marker ohne Follow (kein "++", Einstellung aus), deren Follow-Cue noch in MA steht: einzeln, bei vielen
-- (Einstellung „Follow-Cue für alle Marker“ ausgeschaltet) in einer Zeile
local FOLLOW_SINGLE_MAX = 3
local function follow_prompt()
  if S._pending then return end
  local list = song:unfollowed()
  if #list > FOLLOW_SINGLE_MAX then
    local ids, names = {}, {}
    for i, f in ipairs(list) do ids[i], names[i] = f.id, string.format("%s  %s", f.cue, f.name) end
    status_dot(C.warn)
    ImGui.Text(ctx, string.format("%d Marker ohne Follow: Follow-Cues in MA löschen?", #list))
    hint(table.concat(names, "\n"))
    ImGui.SameLine(ctx, 0, 12)
    if sync_button("Alle löschen", true) then song:drop_follow(ids) end
    hint("Löscht diese Follow-Cues in MA. Programmierte Werte darin gehen verloren.")
    ImGui.SameLine(ctx)
    if ImGui.SmallButton(ctx, "Alle behalten") then song:keep_follow(ids) end
    hint("Die Cues bleiben in MA, mit Trigger Follow.")
    return
  end
  for _, f in ipairs(list) do
    status_dot(C.warn)
    ImGui.Text(ctx, string.format('"%s" ohne ++: Follow-Cue %s in MA löschen?', f.name, f.cue))
    ImGui.SameLine(ctx, 0, 12)
    if sync_button("Löschen##drop" .. f.id, true) then song:drop_follow({ f.id }) end
    hint("Löscht den Cue in MA. Programmierte Werte darin gehen verloren.")
    ImGui.SameLine(ctx)
    if ImGui.SmallButton(ctx, "Behalten##keep" .. f.id) then song:keep_follow({ f.id }) end
    hint("Der Cue bleibt in MA, mit Trigger Follow. Reaper fragt wieder, wenn der Marker erneut ++ bekommt und verliert.")
  end
end

-- Action als Text für die Oberfläche: "Temp~" → "Temp loslassen", "" → "–"
local function action_text(a)
  local token, on, cue = protocol.parse_action(a)
  if not token then return "–" end
  return token .. (on and "" or " loslassen") .. (cue and (" " .. protocol.num_text(cue)) or "")
end

local adopt_note = nil -- Hinweis nach "Alle übernehmen": was Reaper nicht abbilden kann

local function skipped_note(skipped)
  if #skipped == 0 then return nil end
  local names = {}
  for i, d in ipairs(skipped) do names[i] = string.format("%s: %s", d.name, action_text(d.ma)) end
  return "Nicht übernommen, Reaper kennt die Action nicht: " .. table.concat(names, ", ")
end

-- In MA geändert (Fade/Delay der Cues, Actions der Bumps): alles übernehmen oder alles wieder aus Reaper schreiben.
-- Einzeln: Tabellen in den Tabs Main und Bumps.
local function drift_prompt()
  if S._pending then return end
  local drifts, bdrifts = song:drifts(), song:bump_drifts()
  if #drifts + #bdrifts == 0 then
    adopt_note = nil
    return
  end
  local parts = {}
  if #drifts == 1 then parts[1] = string.format('"%s": Fade/Delay', drifts[1].name)
  elseif #drifts > 1 then parts[1] = string.format("%d Cues: Fade/Delay", #drifts) end
  if #bdrifts == 1 then
    local d = bdrifts[1]
    parts[#parts + 1] = string.format('"%s": %s %s statt %s', d.name, d.unpress and "Unpress" or "Press", action_text(d.ma), action_text(d.want))
  elseif #bdrifts > 1 then
    parts[#parts + 1] = string.format("%d Bump-Actions", #bdrifts)
  end
  status_dot(C.warn)
  ImGui.Text(ctx, table.concat(parts, " · ") .. " in MA geändert")
  ImGui.SameLine(ctx, 0, 12)
  if ImGui.SmallButton(ctx, (#drifts + #bdrifts > 1 and "Alle übernehmen" or "Übernehmen") .. "##adopt_all") then
    adopt_note = skipped_note(song:adopt_all())
  end
  hint("Schreibt die Werte aus MA nach Reaper: Fade/Delay in die Marker (in Sekunden), Actions in die Bumps.")
  ImGui.SameLine(ctx)
  if sync_button((#drifts + #bdrifts > 1 and "Alle aus Reaper schreiben" or "Aus Reaper schreiben") .. "##write_all", true) then
    song:write_all()
  end
  hint("Schreibt die Werte aus Reaper nach MA und ersetzt die Änderungen in MA.")
  if adopt_note then ImGui.TextColored(ctx, C.warn, adopt_note) end
end

-- Song-Nummer: füllt die leeren Ziele nach dem Schema der Show (core.song_targets). Steht nur da, solange ein Ziel
-- fehlt. Die Vorschau folgt dem getippten Wert, gefüllt wird beim Verlassen des Felds oder mit „Eintragen“.
local function song_row(x0)
  if S._pending or not core.targets_missing(core.song_targets(S, 1, R.pitches)) then return end
  row_label("Song-Nr.", x0)
  ImGui.SetNextItemWidth(ctx, 90)
  local done, typed = text_input("song_no", song.key, "##song_no", "z. B. 13", S.song_no and tostring(S.song_no) or "")
  local n = core.song_no(typed)
  if done and n then song:fill_targets(n); return end
  ImGui.SameLine(ctx)
  ImGui.AlignTextToFramePadding(ctx)
  if not n then
    text_dim(string.format("füllt leere Ziele: TC n · Main n01 · Bumps ab n02 · Page n+%d", core.SONG_PAGE_OFFSET))
    return
  end
  local t = core.song_targets(S, n, R.pitches)
  local parts, taken = {}, {}
  local function check(text, what, no)
    local name, owner = net:entry(what, no)
    local other = foreign_owner(owner)
    if other then taken[#taken + 1] = string.format("%s gehört in MA zu %s", text, other)
    elseif name and not owner then taken[#taken + 1] = string.format('%s gibt es in MA schon: "%s"', text, name) end
  end
  if t.tc then parts[#parts + 1] = "TC " .. t.tc; check("TC " .. t.tc, "tc", t.tc) end
  if t.main then parts[#parts + 1] = "Main " .. t.main; check("Sequenz " .. t.main, "seq", t.main) end
  local nb = #t.bumps
  if nb > 0 then
    parts[#parts + 1] = nb == 1 and ("Bump " .. t.bumps[1].seq) or string.format("Bumps %d–%d", t.bumps[1].seq, t.bumps[nb].seq)
    for _, e in ipairs(t.bumps) do check("Sequenz " .. e.seq, "seq", e.seq) end
  end
  if t.page then parts[#parts + 1] = "Page " .. t.page end
  text_dim("→ " .. table.concat(parts, "  ·  "))
  if S.song_no == n then
    ImGui.SameLine(ctx, 0, 12)
    if ImGui.SmallButton(ctx, "Eintragen") then song:fill_targets(n) end
    hint("Füllt die leeren Ziele. Gesetzte Ziele bleiben.")
  end
  for _, w in ipairs(taken) do ImGui.SetCursorPosX(ctx, x0 + LABEL_W); ImGui.TextColored(ctx, C.warn, w) end
end

-- Uhr des Art-Net Timecodes: eigene Zeile, die immer da ist. So verschiebt das Einschalten nichts.
local function clock_row(x0)
  row_label("Art-Net TC", x0)
  local on = G.artnet.enabled
  ImGui.PushFont(ctx, F.bold, 15)
  local x, y = ImGui.GetCursorScreenPos(ctx)
  local fh = ImGui.GetFrameHeight(ctx)
  draw_fixed(ImGui.GetWindowDrawList(ctx), x, y + (fh - ImGui.GetTextLineHeight(ctx)) / 2, on and C.text or C.faint, an.text)
  ImGui.Dummy(ctx, fixed_width(an.text), fh)
  ImGui.PopFont(ctx)
  ImGui.SameLine(ctx, 0, 14)
  ImGui.AlignTextToFramePadding(ctx)
  local dest = an.dest
  if not on then text_dim("aus")
  elseif not dest then text_dim("wird nicht gesendet")
  elseif dest.adapter then text_dim(string.format("Broadcast über %s", dest.adapter.name)); hint("an " .. dest.ip)
  else text_dim("an " .. dest.ip) end
end

local function sync_card()
  local vis = card_begin("sync")
  if vis then
    local w = ImGui.GetContentRegionAvail(ctx)
    local x0 = ImGui.GetCursorPosX(ctx)
    header_row(x0, w)

    row_label("Timecode", x0)
    local live_w, art_w = switch_width("Live"), switch_width("Art-Net TC")
    local sync_w, gap = 104, 18
    local right = live_w + art_w + sync_w + gap * 3
    local c1, no = pool_picker("tc", "tc", S.tc_no, math.max(120, w - LABEL_W - right), S.project_name)
    if c1 then S.tc_no = no; edited = true end
    ImGui.SameLine(ctx, x0 + w - right + gap)
    local y = ImGui.GetCursorPosY(ctx)
    local c2, live = row_switch("live", S.live, "Live", y)
    if c2 then song:set_live(live) end
    ImGui.SameLine(ctx, x0 + w - sync_w - gap - art_w)
    local ca, an_on = row_switch("artnet", G.artnet.enabled, "Art-Net TC", y)
    if ca then G.artnet.enabled = an_on; edited_global = true end
    hint("Art-Net Timecode senden. Ziel: Einstellungen › Art-Net Timecode")
    ImGui.SameLine(ctx, x0 + w - sync_w)
    ImGui.SetCursorPosY(ctx, y)
    if primary_button(song:is_sending() and "Sende …" or "Sync", sync_w, ImGui.GetFrameHeight(ctx), song:can_sync()) then song:sync() end
    clock_row(x0)
    song_row(x0)

    ImGui.Spacing(ctx)
    status_line()
    follow_prompt()
    drift_prompt()
  end
  card_end(vis)
end

local FADE_UNITS = { { "keep", "Unverändert" } }
for _, u in ipairs(core.UNITS) do FADE_UNITS[#FADE_UNITS + 1] = { u.id, u.label } end

-- Schalter für die Fade-Fahnen (ma3ts.flags) am Ende der Fade-Zeile
local function flags_switch()
  ImGui.SameLine(ctx, 0, 22)
  if not flags.available() then
    ImGui.AlignTextToFramePadding(ctx); text_dim("Fahnen: braucht REAPER mit Ruler-Lanes")
    return
  end
  local c, on = row_switch("mflags", S.main.flags, "Fahnen")
  if c then S.main.flags = on; edited = true end
  hint("Fade und Delay jedes Main-Cues als Regionen in der Ruler-Lane „" .. flags.LANE_NAME .. "“")
end

-- Standard-Fade der Main-Cues: Beats und Takte nach dem Tempo an der Stelle des Markers
local function fade_row()
  ImGui.AlignTextToFramePadding(ctx); text_dim("Fade"); ImGui.SameLine(ctx, 0, 34)
  local c1, unit = choice("mfade", FADE_UNITS, S.main.fade_unit)
  if c1 then S.main.fade_unit = unit; edited = true end
  if S.main.fade_unit == "keep" then
    ImGui.SameLine(ctx); ImGui.AlignTextToFramePadding(ctx)
    text_dim("nur Marker mit /f oder /d")
    flags_switch()
    return
  end
  ImGui.SameLine(ctx)
  ImGui.SetNextItemWidth(ctx, 64)
  local done, typed = text_input("mfade", song.key, "##mfade", "0", core.num_text(S.main.fade))
  if done then
    local n = core.parse_number(typed)
    if n then S.main.fade = n; edited = true end
  end
  hint("Standard für jeden Main-Cue. Delay ist dann 0. Marker mit /f oder /d haben eigene Zeiten.")
  flags_switch()
end

local TIME_CELL_W = 136

local function sec_text(x) return core.num_text(x, "%.2f") .. " s" end

-- Wert aus MA {i=, o=}: "3,00 s", mit eigenem Out "3,00 s / Out 5,00 s", Timing-Master mit Namen
local function ma_text(v)
  local function one(x) return type(x) == "number" and sec_text(x) or tostring(x or "?") end
  local txt = one(v.i)
  local out_same = v.o == nil or v.o == protocol.OUT_FOLLOWS_IN or protocol.time_is(v, v.i)
  return out_same and txt or (txt .. " / Out " .. one(v.o))
end

-- Eingabefeld für tk aus protocol.TIMES: zeigt die eigene Zeit des Markers ("2b"), sonst als Platzhalter den Standard oder den Wert aus MA.
-- Daneben die Sekunden, bei einer Änderung in MA deren Wert. Eine Eingabe schreibt "/f…" bzw. "/d…" in den Marker.
-- Das Feld füllt die Spalte bis auf diesen Text: eine breiter gezogene Spalte gibt dem Feld mehr Platz.
local TIME_INPUT_MIN = 36
local function time_cell(m, tk, ma_now, ma_drift)
  local own, spec, sec = m.own[tk.short], m.spec[tk.short], m[tk.key]
  local placeholder = spec and core.spec_text(spec) or (ma_now and ma_text(ma_now)) or "–"
  local note, note_col
  if ma_drift then note, note_col = "MA " .. ma_text(ma_drift), C.warn
  elseif sec and spec.unit ~= "s" then note, note_col = sec_text(sec), C.dim end
  local note_w = note and (ImGui.CalcTextSize(ctx, note) + 6) or 0
  ImGui.SetNextItemWidth(ctx, math.max(TIME_INPUT_MIN, ImGui.GetContentRegionAvail(ctx) - note_w))
  local done, txt = text_input(tk.short .. m.id, song.key, "##" .. tk.short, placeholder, own and core.spec_text(spec) or "")
  if not own then hint(spec and "Standard aus den Einstellungen. Eigene Zeit eintragen: 2b, 1t, 2,6"
    or "In MA unverändert. Eigene Zeit eintragen: 2b, 1t, 2,6") end
  if done then
    local new = core.parse_spec(txt)
    local same = own and new and core.same_spec(new, spec)
    if new ~= nil and (new or own) and not same then song:set_time(m.id, tk.short, new) end
  end
  if not note then return end
  ImGui.SameLine(ctx, 0, 6)
  ImGui.AlignTextToFramePadding(ctx)
  ImGui.TextColored(ctx, note_col, note)
  if ma_drift then hint("In MA geändert. Reaper: " .. (sec and sec_text(sec) or "–")) end
end

-- Name eines Markers als Eingabefeld ohne Rahmen (sieht aus wie Text, Rahmen beim Darüberfahren). Eine Änderung
-- benennt den Marker um; Befehle (/f, /d) und "++" bleiben. Ein leerer Name wird nicht übernommen.
local function name_cell(m)
  local follow = "+ Follow"
  local follow_w = m.follow and (ImGui.CalcTextSize(ctx, follow) + 8) or 0
  ImGui.SetNextItemWidth(ctx, math.max(60, ImGui.GetContentRegionAvail(ctx) - follow_w))
  ImGui.PushStyleColor(ctx, ImGui.Col_FrameBg, 0)
  local done, txt = text_input("n" .. m.id, song.key, "##name", "", m.name)
  ImGui.PopStyleColor(ctx)
  hint("Klicken zum Umbenennen. Befehle wie /f2b und ++ bleiben im Marker.")
  if done then
    local new = protocol.clean(txt)
    if new ~= "" and new ~= m.name then song:set_name(m.id, new) end
  end
  if m.follow then
    ImGui.SameLine(ctx, 0, 8)
    ImGui.AlignTextToFramePadding(ctx)
    ImGui.TextColored(ctx, C.accent, follow)
  end
end

local function tab_main()
  local y = ImGui.GetCursorPosY(ctx)
  local c1, en = row_switch("main_en", S.main.enabled, "Aktiv", y)
  if c1 then S.main.enabled = en; edited = true end
  if not S.main.enabled then return end
  ImGui.SameLine(ctx, 0, 22)
  ImGui.SetCursorPosY(ctx, y)
  ImGui.AlignTextToFramePadding(ctx); text_dim("Sequenz"); ImGui.SameLine(ctx)
  local c2, no = pool_picker("main", "seq", S.main.seq, 260, core.main_name(S.project_name))
  if c2 then S.main.seq = no; edited = true end
  ImGui.SameLine(ctx, 0, 22)
  ImGui.AlignTextToFramePadding(ctx); text_dim("Trigger"); ImGui.SameLine(ctx)
  local c3, trig = segmented("mtrig", protocol.MAIN_TRIGGERS, S.main.trigger)
  if c3 then S.main.trigger = trig; edited = true end
  fade_row()
  ImGui.Spacing(ctx)

  if #R.markers == 0 then
    text_dim("Keine Marker im Projekt")
    return
  end
  local drift = {}
  for _, d in ipairs(song:drifts()) do drift[d.id] = d.ma end
  -- Spaltenbreiten mit der Maus ziehbar (Rechtsklick auf die Kopfzeile: auf Inhalt anpassen); ReaImGui merkt sie sich
  local tflags = ImGui.TableFlags_RowBg | ImGui.TableFlags_ScrollY | ImGui.TableFlags_BordersInnerH | ImGui.TableFlags_PadOuterX
    | ImGui.TableFlags_Resizable | ImGui.TableFlags_BordersInnerV
  if ImGui.BeginTable(ctx, "markers", 5, tflags, 0, -ImGui.GetTextLineHeightWithSpacing(ctx) - 4) then
    ImGui.TableSetupScrollFreeze(ctx, 0, 1)
    ImGui.TableSetupColumn(ctx, "Timecode", ImGui.TableColumnFlags_WidthFixed, 100)
    ImGui.TableSetupColumn(ctx, "Marker", ImGui.TableColumnFlags_WidthStretch)
    ImGui.TableSetupColumn(ctx, "Fade", ImGui.TableColumnFlags_WidthFixed, TIME_CELL_W)
    ImGui.TableSetupColumn(ctx, "Delay", ImGui.TableColumnFlags_WidthFixed, TIME_CELL_W)
    ImGui.TableSetupColumn(ctx, "Cue", ImGui.TableColumnFlags_WidthFixed, 70)
    ImGui.TableHeadersRow(ctx)
    local rate = tc.rate_for(R.fps)
    local known = song:has_times()
    for _, m in ipairs(R.markers) do
      local cue, ma = song:cue_of(m.id), drift[m.id]
      ImGui.PushID(ctx, m.id)
      ImGui.TableNextRow(ctx)
      ImGui.TableNextColumn(ctx); ImGui.AlignTextToFramePadding(ctx); text_dim(tc.text(m.t + R.offset, rate))
      ImGui.TableNextColumn(ctx); name_cell(m)
      if ma then -- der Wert aus MA steht orange in der Zeit-Spalte
        ImGui.PushStyleColor(ctx, ImGui.Col_Text, C.warn)
        if ImGui.SmallButton(ctx, "Übernehmen") then song:adopt({ m.id }) end
        ImGui.PopStyleColor(ctx)
        hint("In MA geändert. Schreibt den Wert aus MA in den Marker (in Sekunden).")
        ImGui.SameLine(ctx)
        if sync_button("In Cue", true) then song:write_times({ m.id }) end
        hint("In MA geändert. Schreibt den Wert aus Reaper in den Cue und ersetzt den Wert aus MA.")
      end
      for _, tk in ipairs(protocol.TIMES) do
        ImGui.TableNextColumn(ctx)
        time_cell(m, tk, cue and cue[tk.short], ma and ma[tk.key])
      end
      ImGui.TableNextColumn(ctx); ImGui.AlignTextToFramePadding(ctx)
      if cue then ImGui.Text(ctx, cue.n and (cue.n .. (cue.fn and (" → " .. cue.fn) or "")) or "?")
      else text_dim(known and "neu" or "–") end
      ImGui.PopID(ctx)
    end
    ImGui.EndTable(ctx)
  end
  ImGui.TextColored(ctx, C.faint, "Fade/Delay: 2b = 2 Beats, 1t = 1 Takt, 2,6 = Sekunden, leer = Standard  ·  im Marker: \"Name /f2b /d1t ++\"")
end

-- Auswahl der Press-Action (alle Trigger)
local function trigger_combo(id, current)
  local changed, value = false, current
  ImGui.PushStyleColor(ctx, ImGui.Col_Text, trig_color(current))
  ImGui.SetNextItemWidth(ctx, needs_cue(current) and -CUE_W or -1)
  local open = ImGui.BeginCombo(ctx, "##" .. id, current or "Trigger")
  ImGui.PopStyleColor(ctx)
  if open then
    for _, t in ipairs(protocol.TRIGGERS) do
      ImGui.PushStyleColor(ctx, ImGui.Col_Text, trig_color(t.name))
      if ImGui.Selectable(ctx, t.name, t.name == current) then changed, value = true, t.name end
      ImGui.PopStyleColor(ctx)
      hint(TRIG_HINT[t.name] or t.name)
    end
    ImGui.EndCombo(ctx)
  end
  return changed, value
end

-- Unpress-Action (core.off_of): Loslassen (nur bei Triggern mit Release), nichts oder ein Trigger
local function off_text(b, off)
  if off == core.OFF_NONE then return "–" end
  if off == core.OFF_RELEASE then return "Loslassen" end
  if protocol.TRIGGER[off] then return off end
  return action_text(off)
end

local function off_combo(id, b)
  local current = core.off_of(b)
  local changed, value = false, current
  local cue = protocol.TRIGGER[current] and protocol.TRIGGER[current].cue
  local tok = protocol.TRIGGER[current] and current or b.trigger
  ImGui.PushStyleColor(ctx, ImGui.Col_Text, current == core.OFF_NONE and C.dim or trig_color(tok))
  ImGui.SetNextItemWidth(ctx, cue and -CUE_W or -1)
  local open = ImGui.BeginCombo(ctx, "##" .. id, off_text(b, current))
  ImGui.PopStyleColor(ctx)
  if open then
    local rel = protocol.TRIGGER[b.trigger] and protocol.TRIGGER[b.trigger].release
    local choices = { core.OFF_NONE }
    if rel then choices[#choices + 1] = core.OFF_RELEASE end
    if current ~= core.OFF_NONE and current ~= core.OFF_RELEASE and not protocol.TRIGGER[current] then choices[#choices + 1] = current end
    for _, t in ipairs(protocol.TRIGGERS) do choices[#choices + 1] = t.name end
    for _, c in ipairs(choices) do
      ImGui.PushStyleColor(ctx, ImGui.Col_Text, c == core.OFF_NONE and C.dim or trig_color(protocol.TRIGGER[c] and c or b.trigger))
      if ImGui.Selectable(ctx, off_text(b, c), c == current) then changed, value = true, c end
      ImGui.PopStyleColor(ctx)
      if c == core.OFF_NONE then hint("Am Note-Ende passiert nichts")
      elseif c == core.OFF_RELEASE then hint("Lässt die Taste am Note-Ende los (Release)")
      elseif protocol.TRIGGER[c] then hint((TRIG_HINT[c] or c) .. "  (am Note-Ende gedrückt)") end
    end
    ImGui.EndCombo(ctx)
  end
  return changed, value
end

-- Ziel-Cue neben der Auswahl (Goto)
local function cue_input(key, value)
  ImGui.SameLine(ctx, 0, 4)
  ImGui.SetNextItemWidth(ctx, CUE_W - 4)
  return committed(key, song.key, value or core.DEFAULT_CUE, function(v) return ImGui.InputDouble(ctx, "##" .. key, v, 0, 0, "%g") end)
end

-- Unter der Auswahl: die Action aus MA mit Übernehmen und In MA (protocol.action_state "drift")
local function bump_drift_line(d)
  if not d then return end
  ImGui.AlignTextToFramePadding(ctx)
  ImGui.TextColored(ctx, C.warn, "MA " .. action_text(d.ma) .. (d.mixed and string.format(" (%d von %d)", d.k, d.n) or ""))
  hint(d.mixed and "In MA nur bei einem Teil der Events geändert. Übernehmen gilt für alle Noten."
    or "In MA geändert. Reaper: " .. action_text(d.want))
  ImGui.SameLine(ctx, 0, 6)
  if songs.adoptable(d) then
    if ImGui.SmallButton(ctx, "Übernehmen##a" .. d.role) then song:adopt_bumps({ d.role }) end
    hint("Schreibt die Action aus MA in den Bump.")
  else
    ImGui.BeginDisabled(ctx, true); ImGui.SmallButton(ctx, "Übernehmen##a" .. d.role); ImGui.EndDisabled(ctx)
    hint("Diese Action kennt Reaper nicht.")
  end
  ImGui.SameLine(ctx)
  if sync_button("In MA##w" .. d.role, true) then song:write_bumps({ d.role }) end
  hint("Schreibt die Action aus Reaper nach MA und ersetzt die Änderung in MA.")
end

-- Vorschlag „Auto“ für die Sequenz eines Bumps
local function next_bump_seq()
  return core.next_seq(S, function(no) return net:entry("seq", no) ~= nil end)
end

local function tab_bumps()
  local list, seen = {}, {}
  for p in pairs(R.pitches) do list[#list + 1] = p; seen[p] = true end
  for p in pairs(S.bumps) do if not seen[p] then list[#list + 1] = p end end
  table.sort(list)
  if #list == 0 then
    text_dim("Keine MIDI-Noten im Projekt")
    return
  end
  local drift = {}
  for _, d in ipairs(song:bump_drifts()) do drift[d.role] = d end
  local tflags = ImGui.TableFlags_RowBg | ImGui.TableFlags_ScrollY | ImGui.TableFlags_BordersInnerH | ImGui.TableFlags_PadOuterX
  if ImGui.BeginTable(ctx, "bumps2", 5, tflags, 0, -1) then
    ImGui.TableSetupScrollFreeze(ctx, 0, 1)
    ImGui.TableSetupColumn(ctx, "", ImGui.TableColumnFlags_WidthFixed, 40)
    ImGui.TableSetupColumn(ctx, "Note", ImGui.TableColumnFlags_WidthStretch, 1.0)
    ImGui.TableSetupColumn(ctx, "Sequenz", ImGui.TableColumnFlags_WidthStretch, 1.3)
    ImGui.TableSetupColumn(ctx, "Press", ImGui.TableColumnFlags_WidthStretch, 0.9)
    ImGui.TableSetupColumn(ctx, "Unpress", ImGui.TableColumnFlags_WidthStretch, 0.9)
    ImGui.TableHeadersRow(ctx)
    for _, p in ipairs(list) do
      local info = R.pitches[p]
      local b = S.bumps[p] or { enabled = true }
      local function put() S.bumps[p] = b; edited = true end
      ImGui.PushID(ctx, p)
      ImGui.TableNextRow(ctx)
      ImGui.TableNextColumn(ctx)
      local c1, en = row_switch("en", core.bump_active(b))
      if c1 then b.enabled = en; put() end
      ImGui.TableNextColumn(ctx)
      ImGui.AlignTextToFramePadding(ctx)
      local name = core.bump_label(p, info and info.label, b.label)
      local pitch = core.pitch_name(p)
      ImGui.Text(ctx, name)
      ImGui.SameLine(ctx)
      if not info then text_dim("nicht im Projekt")
      elseif name ~= pitch then text_dim(string.format("%s  %d×", pitch, info.count))
      else text_dim(string.format("%d×", info.count)) end
      ImGui.TableNextColumn(ctx)
      local c2, no = pool_picker("b" .. p, "seq", b.seq, nil, core.seq_name(name, S.project_name), next_bump_seq)
      if c2 then b.seq = no; b.label = name; put() end
      ImGui.TableNextColumn(ctx)
      local c3, trig = trigger_combo("t" .. p, b.trigger)
      if c3 then b.trigger = trig; put() end
      if needs_cue(b.trigger) then
        local c4, cue = cue_input("cue" .. p, b.cue)
        if c4 then b.cue = cue; put() end
      end
      bump_drift_line(drift[core.press_role(p)])
      ImGui.TableNextColumn(ctx)
      if protocol.TRIGGER[b.trigger] then
        local c5, off = off_combo("o" .. p, b)
        if c5 then b.off = off; put() end
        if needs_cue(core.off_of(b)) then
          local c6, cue = cue_input("ocue" .. p, b.off_cue)
          if c6 then b.off_cue = cue; put() end
        end
        bump_drift_line(drift[core.unpress_role(p)])
      end
      ImGui.PopID(ctx)
    end
    ImGui.EndTable(ctx)
  end
end

local SLOT_LABEL = { keep = "Unverändert", internal = "Internal", selected = "Selected" }
local SLOT_CHOICES = { "keep" }
for _, s in ipairs(protocol.SLOTS) do SLOT_CHOICES[#SLOT_CHOICES + 1] = s end
local function slot_label(s) return SLOT_LABEL[s] or ("Slot " .. s) end

local OFFSET_MODES = { { "keep", "Unverändert" }, { "start", "Startzeit" }, { "custom", "Eigener" } }
local ARTNET_TARGETS = { { "ma", "MA-IP" }, { "broadcast", "Broadcast" }, { "custom", "Eigene IP" } }
local ARTNET_RATES = { { "auto", "Auto" } }
for _, r in ipairs(tc.RATES) do ARTNET_RATES[#ARTNET_RATES + 1] = { r.id, r.label } end
local WING_CHOICES = {}
for i = 1, protocol.WINGS do WING_CHOICES[i] = tostring(i) end

-- "Main → 3.201 (2 hoch)  ·  Bumps → 3.101–3.105" nach protocol.exec_plan, wie das Plugin sie verteilt
-- (Page und Wing aus S, Main und Bumps aus der letzten Analyse)
local function exec_preview()
  local plan = protocol.exec_plan(R.doc, { page = S.exec_page, wing = S.exec_wing })
  local parts = {}
  if plan.main then parts[#parts + 1] = string.format("Main → %d.%d (%d hoch)", plan.page, plan.main, protocol.MAIN_HEIGHT) end
  local first, last, short
  for _, e in ipairs(plan.bumps) do
    if e.no then first, last = first or e.no, e.no else short = true end
  end
  if last then
    parts[#parts + 1] = first == last and string.format("Bump → %d.%d", plan.page, last)
      or string.format("Bumps → %d.%d–%d", plan.page, first, last)
  end
  if short then parts[#parts + 1] = "Reihe 1xx zu kurz für alle Bumps" end
  return #parts > 0 and table.concat(parts, "  ·  ") or "Keine Main-Sequenz und keine Bumps"
end

---------------------------------------------------------------------------
-- Tab Einstellungen: erst alles, was im Projekt steht, dann alles, was für diesen Mac gilt. Die Karte oben und die Tabs
-- Main und Bumps enthalten, was man je Song immer braucht.
---------------------------------------------------------------------------

-- Überschrift einer Gruppe: für welchen Bereich gelten die Abschnitte darunter?
local function group(title, note, first)
  if not first then ImGui.Dummy(ctx, 0, 16) end
  ImGui.PushStyleColor(ctx, ImGui.Col_Text, C.accent)
  bold(title, 15)
  ImGui.PopStyleColor(ctx)
  ImGui.SameLine(ctx, 0, 10)
  text_dim(note)
  ImGui.Separator(ctx)
  ImGui.Dummy(ctx, 0, 2)
end

local function timecode_section()
  section("Timecode", true)
  local x0 = ImGui.GetCursorPosX(ctx)
  row_label("Startzeit", x0)
  local c1, mode = choice("tcmode", { { "auto", "Automatisch" }, { "manual", "Manuell" } }, S.tc_mode)
  if c1 then S.tc_mode = mode; edited = true end
  ImGui.SameLine(ctx)
  if S.tc_mode == "manual" then
    ImGui.SetNextItemWidth(ctx, 110)
    local c2, v = text_input("tcm", song.key, "##tcm", "hh:mm:ss:ff", S.tc_manual)
    if c2 then S.tc_manual = v; edited = true end
  else
    ImGui.AlignTextToFramePadding(ctx)
    text_dim(string.format("%s  aus %s", tc.text(R.offset, tc.rate_for(R.fps)), R.tc_src))
  end
  row_label("Bildrate", x0)
  local c3, rate = choice("an_r", ARTNET_RATES, S.artnet_rate)
  if c3 then S.artnet_rate = rate; edited = true end
  ImGui.SameLine(ctx); ImGui.AlignTextToFramePadding(ctx)
  text_dim(S.artnet_rate == "auto" and tc.rate_for(R.fps).label .. " fps, für Art-Net Timecode" or "für Art-Net Timecode")
  row_label("Offset", x0)
  local c4, ov = choice("tcoff", OFFSET_MODES, S.tc_offset_mode)
  if c4 then S.tc_offset_mode = ov; edited = true end
  ImGui.SameLine(ctx)
  if S.tc_offset_mode == "custom" then
    ImGui.SetNextItemWidth(ctx, 110)
    local c5, v = text_input("tcoffc", song.key, "##tcoffc", "hh:mm:ss:ff", S.tc_offset_custom)
    if c5 then S.tc_offset_custom = v; edited = true end
    ImGui.SameLine(ctx)
  end
  ImGui.AlignTextToFramePadding(ctx); text_dim("in MA")
  row_label("TC-Slot", x0)
  ImGui.SetNextItemWidth(ctx, 150)
  if ImGui.BeginCombo(ctx, "##tcslot", slot_label(S.tc_slot)) then
    for _, sl in ipairs(SLOT_CHOICES) do
      if ImGui.Selectable(ctx, slot_label(sl), sl == S.tc_slot) then S.tc_slot = sl; edited = true end
    end
    ImGui.EndCombo(ctx)
  end
  ImGui.SameLine(ctx); ImGui.AlignTextToFramePadding(ctx); text_dim("in MA")
end

local function exec_section()
  section("Executors in MA")
  local x0 = ImGui.GetCursorPosX(ctx)
  row_label("Page", x0)
  ImGui.SetNextItemWidth(ctx, 110)
  local c20, pg = committed("ex_page", song.key, S.exec_page or 0, function(v) return ImGui.InputInt(ctx, "##ex_page", v, 1) end)
  if c20 then S.exec_page = pg >= 1 and math.min(pg, protocol.MAX_PAGE) or nil; edited = true end
  ImGui.SameLine(ctx); ImGui.AlignTextToFramePadding(ctx)
  text_dim(S.exec_page and "0 = aus" or "0 = aus: Executors in MA bleiben, wie sie sind")
  if S.exec_page then
    row_label("Wing", x0)
    local c21, w = segmented("ex_wing", WING_CHOICES, tostring(S.exec_wing))
    if c21 then S.exec_wing = tonumber(w); edited = true end
    ImGui.SetCursorPosX(ctx, x0 + LABEL_W)
    text_dim(exec_preview())
    ImGui.SetCursorPosX(ctx, x0 + LABEL_W)
    text_dim("Tasten der Bumps wie ihr Trigger. Fremd belegte Executors bleiben unverändert.")
    ImGui.SetCursorPosX(ctx, x0 + LABEL_W)
    local y = ImGui.GetCursorPosY(ctx)
    local c22, auto = row_switch("ex_auto", S.exec_auto, "Bei jedem Sync zuweisen", y)
    if c22 then S.exec_auto = auto; edited = true end
    hint("Aus: Sync ändert keine Executors. Zuweisen nur mit „Sync + Executors“.")
    if not S.exec_auto then
      ImGui.SameLine(ctx, 0, 18)
      ImGui.SetCursorPosY(ctx, y)
      if primary_button("Sync + Executors", 170, ImGui.GetFrameHeight(ctx), song:can_sync()) then song:sync_executors() end
      hint("Sendet einen Sync und legt dabei Main und Bumps auf die Executors dieser Page.")
    end
  end
end

local function adapter_label(e) return string.format("%s  ·  %s", e.name, e.ip) end

-- Netzwerkadapter für Broadcast: die Adresse folgt aus dem Adapter
local function adapter_combo()
  local a = G.artnet
  local current = adapters.pick(net_adapters.list, a)
  local label = current and adapter_label(current)
    or a.adapter and ("Fehlt: " .. (a.adapter_name or a.adapter)) or "Netzwerkadapter wählen"
  ImGui.SetNextItemWidth(ctx, 280)
  if ImGui.BeginCombo(ctx, "##an_adapter", label) then
    if ImGui.IsWindowAppearing(ctx) then net_adapters:refresh(reaper.time_precise()) end
    if #net_adapters.list == 0 then text_dim("Kein Netzwerkadapter verbunden") end
    for i, e in ipairs(net_adapters.list) do
      if ImGui.Selectable(ctx, adapter_label(e) .. "##" .. i, e == current) then adapters.choose(a, e); edited_global = true end
    end
    ImGui.EndCombo(ctx)
  end
  if current then hint("Sendet an " .. current.broadcast) end
end

local function artnet_section()
  section("Art-Net Timecode", true)
  local x0 = ImGui.GetCursorPosX(ctx)
  row_label("Ziel", x0)
  local c1, target = choice("an_t", ARTNET_TARGETS, G.artnet.target)
  if c1 then G.artnet.target = target; edited_global = true end
  ImGui.SameLine(ctx)
  if G.artnet.target == "broadcast" then adapter_combo()
  elseif G.artnet.target == "custom" then
    ImGui.SetNextItemWidth(ctx, 150)
    local c2, ip = text_input("an_ip", GLOBAL, "##an_ip", "192.168.1.10", G.artnet.custom)
    if c2 then G.artnet.custom = ip; edited_global = true end
  else
    ImGui.AlignTextToFramePadding(ctx); text_dim(G.ip)
  end
  row_label("Stream ID", x0)
  ImGui.SetNextItemWidth(ctx, 110)
  local c3, sid = committed("an_sid", GLOBAL, G.artnet.stream, function(v) return ImGui.InputInt(ctx, "##an_sid", v, 1) end)
  if c3 then G.artnet.stream = artnet.stream_id(sid); edited_global = true end
  ImGui.SameLine(ctx); ImGui.AlignTextToFramePadding(ctx)
  text_dim("0 = Master. In MA dieselbe Stream ID (Art-Net, Tab Timecode)")
  local c4, sc = switch("an_s", G.artnet.scrub, "Im Stopp die Cursor-Position senden")
  if c4 then G.artnet.scrub = sc; edited_global = true end
end

-- MA-Plugin für die Konsole speichern (ma3ts/plugin_files.lua). ui.export = {ok=, text=} nach dem letzten Versuch,
-- ui.choosing = offene Ordner-Auswahl
local function export_plugin(dir)
  local src = plugin_files.source(SCRIPT_DIR, SCRIPT_VERSION)
  if not src then
    ui.export = { ok = false, text = "Plugin-Dateien fehlen: MA3 Timecode Sync neu installieren" }
    return
  end
  local ok, err = plugin_files.save(src, dir)
  ui.export = { ok = ok, text = ok and ("Gespeichert in " .. dir) or ("Nicht gespeichert: " .. err) }
end

local function plugin_section()
  section("grandMA3-Plugin")
  if ImGui.Button(ctx, "Auf USB-Stick speichern") then
    ui.export, ui.sticks = nil, plugin_files.sticks()
    if #ui.sticks == 1 then export_plugin(plugin_files.target(ui.sticks[1].path))
    elseif #ui.sticks > 1 then ImGui.OpenPopup(ctx, "sticks")
    else ui.export = { ok = false, text = "Kein USB-Stick mit dem Ordner grandMA3 gefunden. „Speichern unter …“ legt ihn auf einem Stick an." } end
  end
  hint("Legt das Plugin auf den Stick, dorthin, wo MA es beim Import sucht: " .. plugin_files.STICK)
  if ImGui.BeginPopup(ctx, "sticks") then
    text_dim("Auf welchen Stick?")
    for _, st in ipairs(ui.sticks) do
      if ImGui.Selectable(ctx, st.name .. "##" .. st.path) then export_plugin(plugin_files.target(st.path)) end
    end
    ImGui.EndPopup(ctx)
  end
  ImGui.SameLine(ctx)
  ImGui.BeginDisabled(ctx, ui.choosing ~= nil)
  if ImGui.Button(ctx, "Speichern unter …") then
    local choice_, err = plugin_files.choose_folder()
    ui.choosing, ui.export = choice_, not choice_ and { ok = false, text = "Nicht gespeichert: " .. err } or nil
  end
  ImGui.EndDisabled(ctx)
  hint("Ordner frei wählen. Auf der Hauptebene eines Laufwerks oder in einem MA-Ordner kommt das Plugin in "
    .. plugin_files.LIBRARY .. ", sonst direkt in den Ordner.")
  if ui.export then
    ImGui.PushStyleColor(ctx, ImGui.Col_Text, ui.export.ok and C.green or C.red)
    ImGui.TextWrapped(ctx, ui.export.text)
    ImGui.PopStyleColor(ctx)
  else
    text_dim("Version " .. SCRIPT_VERSION .. ": " .. table.concat(plugin_files.FILES, ", "))
  end
end

-- Was aus REAPER gelesen wird
local function source_section()
  section("Marker und Noten")
  local c1, v1 = switch("follow_all", S.main.follow_all, "Follow-Cue für alle Marker anlegen")
  if c1 then S.main.follow_all = v1; edited = true end
  hint("Jeder Marker bekommt einen Follow-Cue, als stünde ++ am Ende.")
  local c2, v2 = switch("skh", S.skip_hash_markers, "Marker ignorieren, die mit # beginnen")
  if c2 then S.skip_hash_markers = v2; edited = true end
  local c3, v3 = switch("skm", S.skip_muted, "Gemutete Items und Noten ignorieren")
  if c3 then S.skip_muted = v3; edited = true end
  local c4, v4 = switch("skt", S.skip_muted_tracks, "Gemutete Spuren ignorieren")
  if c4 then S.skip_muted_tracks = v4; edited = true end
  row_label("Spurfilter", ImGui.GetCursorPosX(ctx))
  ImGui.SetNextItemWidth(ctx, 220)
  local c5, f = text_input("filter", song.key, "##filter", "alle Spuren", S.track_filter)
  if c5 then S.track_filter = f; edited = true end
  hint("Nur Noten von Spuren, deren Name diesen Text enthält.")
end

local function names_section()
  section("Namen in MA")
  local x0 = ImGui.GetCursorPosX(ctx)
  row_label("Tag", x0)
  ImGui.SetNextItemWidth(ctx, 220)
  local done, typed = text_input("tag", song.key, "##tag", "kein Tag", S.tag)
  if done then S.tag = protocol.clean(typed); edited = true end
  hint("Wird jeder Sequenz dieses Projekts in MA zugewiesen; ein geänderter Tag ersetzt den alten.")
  if S.project_name ~= "" and S.tag == "" then
    ImGui.SameLine(ctx)
    if ImGui.SmallButton(ctx, "= " .. S.project_name) then S.tag = S.project_name; edited = true end
  end
  ImGui.SetCursorPosX(ctx, x0)
  if sync_button("Alle Namen neu setzen") then song:rename_all() end
  hint("Benennt Timecode und Sequenzen dieses Projekts nach dem Schema \"Name - Projekt\", auch von Hand vergebene Namen.")
end

local function window_section()
  section("Fenster")
  if not ACTION then
    text_dim("Beim Start von REAPER wieder öffnen: Script über die Aktionsliste starten")
    return
  end
  local c7, v7 = switch("autostart", ui.autostart, "Dieses Fenster beim Start von REAPER wieder öffnen")
  if c7 then
    local ok, err = autostart.set(ACTION, v7)
    ui.autostart = autostart.enabled(ACTION)
    ui.autostart_err = not ok and tostring(err) or nil
  end
  hint("War das Fenster beim Beenden von REAPER offen, öffnet es sich beim nächsten Start wieder. Dafür steht oben in "
    .. "Scripts/__startup.lua ein eigener Abschnitt; andere Zeilen der Datei bleiben. Position und Größe merkt sich ReaImGui.")
  if ui.autostart_err then ImGui.TextColored(ctx, C.red, "__startup.lua: " .. ui.autostart_err) end
end

local function tab_settings()
  group("Dieser Song", "im Reaper-Projekt gespeichert", true)
  timecode_section()
  source_section()
  exec_section()
  names_section()
  group("Alle Songs", "auf diesem Mac gespeichert")
  artnet_section()
  plugin_section()
  window_section()
end

local function tab_button(i, label, count)
  local sel = ui.tab == i
  local txt = count and string.format("%s  %d", label, count) or label
  ImGui.PushStyleColor(ctx, ImGui.Col_Button, 0)
  ImGui.PushStyleColor(ctx, ImGui.Col_ButtonHovered, C.panel)
  ImGui.PushStyleColor(ctx, ImGui.Col_ButtonActive, C.panel)
  ImGui.PushStyleColor(ctx, ImGui.Col_Text, sel and C.text or C.dim)
  ImGui.PushFont(ctx, sel and F.bold or F.regular, 14)
  if ImGui.Button(ctx, txt) then ui.tab = i end
  ImGui.PopFont(ctx)
  ImGui.PopStyleColor(ctx, 4)
  if sel then
    local x1, _ = ImGui.GetItemRectMin(ctx)
    local x2, y2 = ImGui.GetItemRectMax(ctx)
    ImGui.DrawList_AddRectFilled(ImGui.GetWindowDrawList(ctx), x1 + 8, y2 - 2, x2 - 8, y2, C.accent, 1)
  end
end

local function draw()
  S, R = song.S, song.R
  project_banner()
  sync_card()
  ImGui.Spacing(ctx)
  local nb = 0
  for _ in pairs(R.pitches) do nb = nb + 1 end
  tab_button(1, "Main", #R.markers); ImGui.SameLine(ctx, 0, 4)
  tab_button(2, "Bumps", nb); ImGui.SameLine(ctx, 0, 4)
  tab_button(TAB_SETTINGS, "Einstellungen")
  ImGui.Spacing(ctx)
  if ui.tab == 1 then tab_main() elseif ui.tab == 2 then tab_bumps() else tab_settings() end
end

---------------------------------------------------------------------------
-- Schleife
---------------------------------------------------------------------------

local function frame()
  local now = reaper.time_precise()
  local proj, path = reaper.EnumProjects(-1)
  song:tick(proj, path, reaper.GetProjectStateChangeCount(0))
  net:set_target(G.ip, G.port); net:set_key(G.key); net:poll()
  local state = reaper.GetPlayState()
  local playing = (state & 1) == 1 or (state & 4) == 4
  local pos = playing and reaper.GetPlayPosition() or reaper.GetCursorPosition()
  if G.artnet.target == "broadcast" and (G.artnet.enabled or ui.tab == TAB_SETTINGS) then
    net_adapters:tick(now, G.artnet.enabled and an.err ~= nil)
    -- ohne Wahl gefunden (eindeutig oder bisherige Adresse): merken, damit ein weiterer Adapter daran nichts ändert
    local found = not G.artnet.adapter and adapters.pick(net_adapters.list, G.artnet)
    if found then adapters.choose(G.artnet, found); edited_global = true end
  end
  an:tick(now, pos + song.R.offset - song.R.time0, playing, tc.rate(song.S.artnet_rate, song.R.fps), G, net_adapters.list)
  if ui.choosing then
    local done, folder = plugin_files.poll(ui.choosing)
    if done then ui.choosing = nil end
    if folder then export_plugin(plugin_files.target(folder)) end
  end

  local ncol, nvar = push_theme()
  ImGui.SetNextWindowSize(ctx, 760, 680, ImGui.Cond_FirstUseEver)
  ImGui.SetNextWindowSizeConstraints(ctx, 620, 480, 4000, 4000)
  local visible, open = ImGui.Begin(ctx, "MA3 Timecode Sync", true, ImGui.WindowFlags_NoCollapse)
  if visible then
    draw()
    ImGui.End(ctx)
  end
  ImGui.PopFont(ctx)
  ImGui.PopStyleVar(ctx, nvar)
  ImGui.PopStyleColor(ctx, ncol)
  if edited_global then
    edited_global = false
    settings.save_global(G)
  end
  if edited then
    edited = false
    song:changed()
  end
  return open
end

local function loop()
  -- beim Schließen nichts speichern: jede Änderung wurde schon im richtigen Projekt gespeichert
  if frame() then
    reaper.defer(loop)
  else
    autostart.mark_open(false) -- vom Benutzer geschlossen: beim nächsten Start von REAPER nicht öffnen
    net:close()
    an:close()
  end
end

if MA3TS_TEST then
  local function in_ui_font(f, ...) ImGui.PushFont(ctx, F.regular, 14); local r = f(...); ImGui.PopFont(ctx); return r end
  MA3TS_TEST.api = { song = song, net = net, G = G, artnet = an, frame = frame, set_tab = function(i) ui.tab = i end, ui = ui,
    fixed_width = function(s) return in_ui_font(fixed_width, s) end, adapters = net_adapters,
    text_width = function(s) return in_ui_font(function() return (ImGui.CalcTextSize(ctx, s)) end) end }
  return
end
autostart.mark_open(true)
reaper.defer(loop)
