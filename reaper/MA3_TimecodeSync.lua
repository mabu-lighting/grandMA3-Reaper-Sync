-- @description MA3 Timecode Sync – Marker als Main-Sequenz, MIDI-Noten als Bumps, live nach grandMA3
-- @version 4.7.0
-- @about
--   Reaper-Marker werden zu Cues einer Main-Sequenz (Go+/Goto im Timecode),
--   MIDI-Noten zu Bumps auf Sequenzen mit festem Trigger (Top, Go+, Goto, Temp, Flash, Swop, On, Off, Toggle).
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
local settings = require("ma3ts.settings")
local project = require("ma3ts.project")
local songs = require("ma3ts.songs")
local flags = require("ma3ts.flags")
local autostart = require("ma3ts.autostart")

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
local net = socket and netlib.new(socket, reaper.time_precise) or nil
local song = songs.new({ settings = settings, project = project, net = net })
local an = artnet.sender(socket)

-- Reaper-Aktionen für die Transport-Befehle aus den MA-Macros (Namen: protocol.TRANSPORT)
local TRANSPORT = {
  playpause = { id = 40073, label = "Play/Pause" }, -- Transport: Play/pause
  forward   = { id = 40085, label = "vor" },        -- Transport: Fast forward a little bit
  back      = { id = 40084, label = "zurück" },     -- Transport: Rewind a little bit
}
local remote = { text = nil, time = 0 }

if net then
  net.on_transport = function(cmd)
    local t = TRANSPORT[cmd]
    if not t then return end
    reaper.Main_OnCommand(t.id, 0)
    remote.text, remote.time = "MA: " .. t.label, reaper.time_precise()
  end
end

local function artnet_target(G)
  local a = G.artnet
  if a.target == "broadcast" then return a.broadcast end
  if a.target == "custom" then return a.custom end
  return G.ip
end

---------------------------------------------------------------------------
-- Gestaltung
---------------------------------------------------------------------------

local C = {
  bg = 0x12171BFF, panel = 0x1A2228FF, panel2 = 0x232D34FF, panel3 = 0x2D3A42FF, border = 0x2A363DFF,
  text = 0xE4ECEFFF, dim = 0x8B9AA3FF, faint = 0x5F6E77FF,
  accent = 0x3FB6C4FF, accent_hi = 0x62CBD7FF, accent_lo = 0x2F9BA8FF, on_accent = 0x06191DFF,
  green = 0x4FD1A1FF, red = 0xFF6B6BFF, blue = 0x6FB7E8FF, warn = 0xE8A95CFF,
}
local TRIG_COLOR = {
  ["Top"] = 0x4FD1A1FF, ["Go+"] = 0x6FB7E8FF, ["Goto"] = 0x3FB6C4FF, ["Temp"] = 0xE8A95CFF,
  ["Flash"] = 0xFF8A3DFF, ["Swop"] = 0xFF5C8AFF, ["On"] = 0x9BE15DFF, ["Off"] = 0x8A909CFF, ["Toggle"] = 0xB18CFFFF,
}
local TRIG_HINT = {
  ["Top"] = "Startet die Sequenz beim ersten Cue", ["Go+"] = "Nächster Cue", ["Goto"] = "Springt auf einen festen Cue",
  ["Temp"] = "An, solange die Note läuft", ["Flash"] = "Flash, solange die Note läuft", ["Swop"] = "Swop, solange die Note läuft",
  ["On"] = "Schaltet ein", ["Off"] = "Schaltet aus", ["Toggle"] = "Schaltet um",
}
local function trig_color(name) return TRIG_COLOR[name or ""] or C.dim end
local function needs_cue(trigger) local t = protocol.TRIGGER[trigger or ""]; return t ~= nil and t.cue == true end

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

-- Beschriftung links in einer Formularzeile; das Eingabefeld folgt in derselben Zeile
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

-- Rundes Etikett mit Punkt; gibt true bei Klick zurück
local function pill(id, label, col)
  local tw, th = ImGui.CalcTextSize(ctx, label)
  local w, h = tw + 34, th + 12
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

-- Schalter mit Beschriftung und optional einem laufenden Wert dahinter (feste Zellen, siehe draw_fixed)
local SWITCH_W, SWITCH_H, SWITCH_GAP, TAIL_GAP = 36, 20, 10, 8
local function switch_width(label, tail)
  local w = SWITCH_W
  if label then w = w + SWITCH_GAP + ImGui.CalcTextSize(ctx, label) end
  if tail then w = w + TAIL_GAP + fixed_width(tail) end
  return w
end

-- gibt (geändert, neuer Wert) zurück
local function switch(id, value, label, tail)
  local h, w = SWITCH_H, SWITCH_W
  local x, y = ImGui.GetCursorScreenPos(ctx)
  local clicked = ImGui.InvisibleButton(ctx, id, switch_width(label, tail), h)
  if clicked then value = not value end
  local dl = ImGui.GetWindowDrawList(ctx)
  ImGui.DrawList_AddRectFilled(dl, x, y, x + w, y + h, value and C.accent or C.panel3, h / 2)
  ImGui.DrawList_AddCircleFilled(dl, value and (x + w - h / 2) or (x + h / 2), y + h / 2, h / 2 - 3, value and C.on_accent or C.dim)
  if label then
    ImGui.DrawList_AddText(dl, x + w + SWITCH_GAP, y + 2, C.text, label)
    if tail then draw_fixed(dl, x + w + SWITCH_GAP + ImGui.CalcTextSize(ctx, label) + TAIL_GAP, y + 2, C.text, tail) end
  end
  return clicked, value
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
-- Oberfläche. Pro Frame: S, R, G = Song-Einstellungen, Analyse, globale Einstellungen des aktiven Songs;
-- edited = in diesem Frame geändert (danach speichert und analysiert song:changed()).
---------------------------------------------------------------------------

local S, R, G
local edited = false
local ui = { tab = 1, show_warn = false, gen = -1, buf = {}, cell = {} }

-- Aktion dieses Scripts ("_RS…") für den Autostart; nil, wenn es nicht über die Aktionsliste läuft
local ACTION = (function()
  local _, _, section, cmd = reaper.get_action_context()
  return autostart.action_of(section, cmd, reaper.ReverseNamedCommandLookup)
end)()
ui.autostart = autostart.enabled(ACTION)

-- Text-Eingabe, die erst beim Verlassen des Felds übernommen wird. Puffer in ui.buf,
-- bei einem Projektwechsel alle neu befüllt. Gibt (übernehmen?, Text) zurück.
local function lazy_input(id, hint_text, key, value, flags)
  if ui.buf[key] == nil then ui.buf[key] = value end
  local _, txt = ImGui.InputTextWithHint(ctx, id, hint_text, ui.buf[key], flags)
  ui.buf[key] = txt
  return ImGui.IsItemDeactivatedAfterEdit(ctx), txt
end

local function list_name(what, no) return net and net:entry(what, no) or nil end

local function seq_label(no, new_name)
  if not no then return "– wählen –" end
  local n = list_name("seq", no)
  if n then return string.format("%d  %s", no, n) end
  local known = net and net:list_complete("seq")
  if known and new_name and new_name ~= "" then return string.format("%d  (neu: %s)", no, new_name) end
  return string.format("%d  %s", no, known and "(neu)" or (new_name or ""))
end

local picker = { filter = "" }

-- Popup mit Suche über die MA-Liste; gibt (geändert, nummer) zurück
local function pool_picker(id, what, current, width, new_name)
  local changed, value = false, current
  local label = what == "seq" and seq_label(current, new_name)
    or (current and string.format("%d  %s", current, list_name("tc", current) or "(neu)") or "– wählen –")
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
      local exists = list_name(what, math.floor(num))
      local new_txt = new_name and new_name ~= "" and ("neu anlegen als \"" .. new_name .. "\"") or "neu anlegen"
      if ImGui.Selectable(ctx, string.format("%d  %s", math.floor(num), exists or new_txt), false) then
        changed, value = true, math.floor(num)
      end
      ImGui.Separator(ctx)
    end
    local keys = {}
    local fl = f:lower()
    for _, e in ipairs(net and net:entries(what) or {}) do
      if fl == "" or tostring(e.no):find(fl, 1, true) or tostring(e.name):lower():find(fl, 1, true) then keys[#keys + 1] = e end
    end
    if #keys == 0 then
      text_dim(net and net.connected and "Keine Treffer" or "MA nicht verbunden – Nummer eingeben")
    end
    if #keys > 0 and ImGui.BeginChild(ctx, "list", 0, math.min(#keys, 12) * 26 + 4) then
      for i = 1, math.min(#keys, 400) do
        local e = keys[i]
        local suffix = (e.owner and e.owner.id ~= S.project_id) and ("   [" .. tostring(e.owner.project) .. "]") or ""
        if ImGui.Selectable(ctx, string.format("%-5d %s%s", e.no, tostring(e.name), suffix), e.no == current) then changed, value = true, e.no end
      end
      if #keys > 400 then text_dim(string.format("… %d weitere, Suche verfeinern", #keys - 400)) end
      ImGui.EndChild(ctx)
    end
    if changed then ImGui.CloseCurrentPopup(ctx) end
    ImGui.EndPopup(ctx)
  end
  return changed, value
end

local function connection_popup()
  ImGui.SetNextItemWidth(ctx, 170)
  local rv1, ip = ImGui.InputText(ctx, "IP", G.ip)
  ImGui.SetNextItemWidth(ctx, 170)
  local rv2, port = ImGui.InputInt(ctx, "Port", G.port, 0)
  if rv1 or rv2 then G.ip, G.port = ip, math.min(65535, math.max(1, port)); edited = true end
  ImGui.SetNextItemWidth(ctx, 170)
  local done, typed = lazy_input("Schlüssel", "ohne", "key", G.key, ImGui.InputTextFlags_Password)
  local key = typed:gsub("^%s+", ""):gsub("%s+$", "")
  local problem = protocol.key_problem(key)
  if done then
    if not problem then G.key = key; edited = true end
    ui.buf.key = G.key
  elseif problem then
    ImGui.TextColored(ctx, C.red, problem)
  end
  if net and net.connected and net.info then
    local txt = string.format("MA %s  ·  Plugin %s  ·  Script %s", tostring(net.info.ma), tostring(net.info.plugin), SCRIPT_VERSION)
    if tostring(net.info.plugin) == SCRIPT_VERSION then text_dim(txt)
    else
      ImGui.TextColored(ctx, C.warn, txt)
      hint("Plugin und Script haben verschiedene Versionen. In MA das Plugin aus der Bibliothek neu importieren und starten.")
    end
  else
    text_dim("Script " .. SCRIPT_VERSION .. "  ·  onPC: Menu › Network › MA-Net Interface setzen")
    text_dim("onPC: Menu › Network › MA-Net Interface setzen")
  end
end

local function header_row(x0, w)
  row_label("Projekt", x0)
  ImGui.SetNextItemWidth(ctx, math.min(260, w * 0.45))
  local done, typed = lazy_input("##pname", "z. B. Opening", "name", S.project_name)
  if done then
    local clean = core.clean(typed)
    if clean ~= "" then S.project_name = clean; edited = true end
    ui.buf.name = S.project_name
  end

  local label, col
  if not net then label, col = "LuaSocket fehlt", C.red
  elseif net.connected then label, col = "MA · " .. tostring(net.info and net.info.show or "verbunden"), C.green
  elseif net.problem then label, col = net.problem, C.red
  else label, col = "Keine Verbindung", C.red end
  if remote.text and reaper.time_precise() - remote.time < 1.5 then label, col = remote.text, C.blue end
  local tw = ImGui.CalcTextSize(ctx, label)
  ImGui.SameLine(ctx, x0 + w - tw - 34)
  if pill("conn", label, col) then ImGui.OpenPopup(ctx, "conn_popup") end
  if ImGui.BeginPopup(ctx, "conn_popup") then
    connection_popup()
    ImGui.EndPopup(ctx)
  end
end

-- Entscheidung bei alten Projekten und Kopien; bis dahin ist der Sync gesperrt
local function project_banner()
  if not S._pending then return end
  local now = reaper.time_precise()
  local vis = card_begin("pending", with_alpha(C.accent, 0.14))
  if vis then
    if S._pending == "legacy" then
      bold("Einstellungen prüfen", 15, C.accent)
      text_dim("Dieses Projekt stammt aus einer älteren Version. Bis zur Bestätigung wird nichts gesendet.")
      if primary_button("Einstellungen stimmen", 190, 30, true) then song:confirm(now) end
    else
      bold("Neuer Song oder dasselbe Projekt?", 15, C.accent)
      text_dim("Die Datei liegt an einem neuen Ort. Bis zur Antwort wird nichts gesendet.")
      hint("Zuletzt gespeichert unter: " .. tostring(S.project_path))
      if primary_button("Neuer Song", 130, 30, true) then song:new_song(now) end
      ImGui.SameLine(ctx)
      if ImGui.Button(ctx, "Dasselbe Projekt", 150, 30) then song:confirm(now) end
    end
  end
  card_end(vis)
  ImGui.Spacing(ctx)
end

-- Eine Zeile: was gerade Sache ist. Details stecken im Tooltip.
local function status_line()
  if S._pending then return end
  local result = song.result
  if an.err and G.artnet.enabled then
    status_dot(C.red); ImGui.TextColored(ctx, C.red, "Art-Net: " .. an.err)
  end
  if net and not net.connected and net.problem then
    status_dot(C.red); ImGui.Text(ctx, net.problem .. "  ·  Verbindung oben rechts prüfen")
  elseif not (net and net.connected) then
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
    if ImGui.Button(ctx, "Für " .. S.project_name .. " übernehmen") then song:sync({ takeover = true }) end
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

-- Nachfrage je Marker, der kein "++" mehr hat, dessen Follow-Cue aber noch in MA steht
local function follow_prompt()
  if S._pending then return end
  for _, f in ipairs(song:unfollowed()) do
    status_dot(C.warn)
    ImGui.Text(ctx, string.format('"%s" ohne ++: Follow-Cue %s in MA löschen?', f.name, f.cue))
    ImGui.SameLine(ctx, 0, 12)
    if ImGui.SmallButton(ctx, "Löschen##drop" .. f.id) and song:can_sync() then song:drop_follow({ f.id }) end
    hint("Löscht den Cue in MA. Programmierte Werte darin gehen verloren.")
    ImGui.SameLine(ctx)
    if ImGui.SmallButton(ctx, "Behalten##keep" .. f.id) then song:keep_follow(f.id, reaper.time_precise()) end
    hint("Der Cue bleibt in MA, mit Trigger Follow. Reaper fragt wieder, wenn der Marker erneut ++ bekommt und verliert.")
  end
end

-- Fade/Delay in MA geändert: alle übernehmen oder alle wieder aus Reaper schreiben (einzeln: Tabelle im Tab Main)
local function drift_prompt()
  if S._pending then return end
  local drifts = song:drifts()
  if #drifts == 0 then return end
  local ids = {}
  for i, d in ipairs(drifts) do ids[i] = d.id end
  status_dot(C.warn)
  ImGui.Text(ctx, #drifts == 1 and string.format('"%s": Fade/Delay in MA geändert', drifts[1].name)
    or string.format("%d Cues: Fade/Delay in MA geändert", #drifts))
  ImGui.SameLine(ctx, 0, 12)
  if ImGui.SmallButton(ctx, "Übernehmen##adopt_all") then song:adopt(ids); edited = true end
  hint("Schreibt die Werte aus MA in die Marker (in Sekunden).")
  ImGui.SameLine(ctx)
  ImGui.BeginDisabled(ctx, not song:can_sync())
  if ImGui.SmallButton(ctx, "In Cues schreiben##write_all") then song:write_times(ids) end
  ImGui.EndDisabled(ctx)
  hint("Schreibt die Werte aus Reaper in die Cues und ersetzt die Werte aus MA.")
end

local function sync_card()
  local vis = card_begin("sync")
  if vis then
    local w = ImGui.GetContentRegionAvail(ctx)
    local x0 = ImGui.GetCursorPosX(ctx)
    header_row(x0, w)

    row_label("Timecode", x0)
    local art_tc = G.artnet.enabled and an.text or nil
    local live_w = switch_width("Live")
    local art_w = switch_width("Art-Net", art_tc)
    local sync_w, gap = 104, 18
    local right = live_w + art_w + sync_w + gap * 3
    local c1, no = pool_picker("tc", "tc", S.tc_no, math.max(120, w - LABEL_W - right))
    if c1 then S.tc_no = no; edited = true end
    ImGui.SameLine(ctx, x0 + w - right + gap)
    local y = ImGui.GetCursorPosY(ctx)
    local fh = ImGui.GetFrameHeight(ctx)
    ImGui.SetCursorPosY(ctx, y + (fh - 20) / 2)
    local c2, live = switch("live", S.live, "Live")
    if c2 then song:set_live(live, reaper.time_precise()) end
    ImGui.SameLine(ctx, x0 + w - sync_w - gap - art_w)
    ImGui.SetCursorPosY(ctx, y + (fh - 20) / 2)
    local ca, an_on = switch("artnet", G.artnet.enabled, "Art-Net", art_tc)
    if ca then G.artnet.enabled = an_on; edited = true end
    ImGui.SameLine(ctx, x0 + w - sync_w)
    ImGui.SetCursorPosY(ctx, y)
    if primary_button(song:is_sending() and "Sende …" or "Sync", sync_w, fh, song:can_sync()) then song:sync() end

    ImGui.Spacing(ctx)
    status_line()
    follow_prompt()
    drift_prompt()
  end
  card_end(vis)
end

local FADE_UNITS = { { "keep", "Unverändert" }, { "s", "Sekunden" }, { "b", "Beats" }, { "t", "Takte" } }

local num_text = core.num_text

-- Schalter für die Fade-Fahnen (ma3ts.flags) am Ende der Fade-Zeile
local function flags_switch()
  ImGui.SameLine(ctx, 0, 22)
  if not flags.available() then
    ImGui.AlignTextToFramePadding(ctx); text_dim("Fahnen: braucht REAPER mit Ruler-Lanes")
    return
  end
  ImGui.SetCursorPosY(ctx, ImGui.GetCursorPosY(ctx) + (ImGui.GetFrameHeight(ctx) - SWITCH_H) / 2)
  local c, on = switch("mflags", S.main.flags, "Fahnen")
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
  local done, typed = lazy_input("##mfade", "0", "mfade", num_text(S.main.fade))
  if done then
    local n = core.parse_number(typed)
    if n then S.main.fade = n; edited = true end
    ui.buf.mfade = num_text(S.main.fade)
  end
  hint("Standard für jeden Main-Cue. Delay ist dann 0. Marker mit /f oder /d haben eigene Zeiten.")
  flags_switch()
end

-- Fade- und Delay-Zellen der Marker-Tabelle
local TIME_CELL_W = 136
local TIME_CELLS = { { key = "fade", short = "f", spec = "fade_spec" }, { key = "delay", short = "d", spec = "delay_spec" } }

local function sec_text(x) return (string.format("%.2f s", x):gsub("%.", ",")) end

-- Wert aus MA {i=, o=}: "3,00 s", mit eigenem Out "3,00 s / Out 5,00 s", Timing-Master mit Namen
local function ma_text(v)
  local function one(x) return type(x) == "number" and sec_text(x) or tostring(x or "?") end
  local txt = one(v.i)
  local out_same = v.o == nil or v.o == protocol.OUT_FOLLOWS_IN
    or (type(v.o) == "number" and type(v.i) == "number" and math.abs(v.o - v.i) <= protocol.TIME_EPS)
  return out_same and txt or (txt .. " / Out " .. one(v.o))
end

-- {n=2, unit="b"} → "2b", Sekunden "2,6s": so wie man es eintippt
local function cell_text(spec) return num_text(spec.n) .. spec.unit end

-- Eingabefeld: zeigt die eigene Zeit des Markers ("2b"), sonst als Platzhalter den Standard oder den Wert aus MA.
-- Daneben die Sekunden, bei einer Änderung in MA deren Wert. Eine Eingabe schreibt "/f…" bzw. "/d…" in den Marker.
-- Das Feld füllt die Spalte bis auf diesen Text: eine breiter gezogene Spalte gibt dem Feld mehr Platz.
local TIME_INPUT_MIN = 36
local function time_cell(m, tk, ma_now, ma_drift)
  local own, spec, sec = m["own_" .. tk.short], m[tk.spec], m[tk.key]
  local placeholder = spec and cell_text(spec) or (ma_now and ma_text(ma_now)) or "–"
  local id = tk.short .. m.id
  local note, note_col
  if ma_drift then note, note_col = "MA " .. ma_text(ma_drift), C.warn
  elseif sec and spec.unit ~= "s" then note, note_col = sec_text(sec), C.dim end
  local note_w = note and (ImGui.CalcTextSize(ctx, note) + 6) or 0
  ImGui.SetNextItemWidth(ctx, math.max(TIME_INPUT_MIN, ImGui.GetContentRegionAvail(ctx) - note_w))
  local _, txt = ImGui.InputTextWithHint(ctx, "##" .. tk.short, placeholder, ui.cell[id] or (own and cell_text(spec) or ""))
  local done = ImGui.IsItemDeactivatedAfterEdit(ctx)
  ui.cell[id] = ImGui.IsItemActive(ctx) and txt or nil
  if not own then hint(spec and "Standard aus den Einstellungen. Eigene Zeit eintragen: 2b, 1t, 2,6"
    or "In MA unverändert. Eigene Zeit eintragen: 2b, 1t, 2,6") end
  if done then
    local new = core.parse_spec(txt)
    local same = own and new and cell_text(new) == cell_text(spec)
    if new ~= nil and (new or own) and not same then song:set_time(m.id, tk.short, new); edited = true end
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
  local id = "n" .. m.id
  ImGui.SetNextItemWidth(ctx, math.max(60, ImGui.GetContentRegionAvail(ctx) - follow_w))
  ImGui.PushStyleColor(ctx, ImGui.Col_FrameBg, 0)
  local _, txt = ImGui.InputText(ctx, "##name", ui.cell[id] or m.name)
  ImGui.PopStyleColor(ctx)
  local done = ImGui.IsItemDeactivatedAfterEdit(ctx)
  ui.cell[id] = ImGui.IsItemActive(ctx) and txt or nil
  hint("Klicken zum Umbenennen. Befehle wie /f2b und ++ bleiben im Marker.")
  if done then
    local new = core.clean(txt)
    if new ~= "" and new ~= m.name then song:set_name(m.id, new); edited = true end
  end
  if m.follow then
    ImGui.SameLine(ctx, 0, 8)
    ImGui.AlignTextToFramePadding(ctx)
    ImGui.TextColored(ctx, C.accent, follow)
  end
end

local function tab_main()
  ImGui.SetCursorPosY(ctx, ImGui.GetCursorPosY(ctx) + 4)
  local c1, en = switch("main_en", S.main.enabled, "Aktiv")
  if c1 then S.main.enabled = en; edited = true end
  if not S.main.enabled then return end
  ImGui.SameLine(ctx, 0, 22)
  ImGui.SetCursorPosY(ctx, ImGui.GetCursorPosY(ctx) - 4)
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
    local rate = artnet.rate_for(R.fps)
    local known = song:has_times()
    for _, m in ipairs(R.markers) do
      local cue, ma = song:cue_of(m.id), drift[m.id]
      ImGui.PushID(ctx, m.id)
      ImGui.TableNextRow(ctx)
      ImGui.TableNextColumn(ctx); ImGui.AlignTextToFramePadding(ctx); text_dim(artnet.text(m.t + R.offset, rate))
      ImGui.TableNextColumn(ctx); name_cell(m)
      if ma then -- der Wert aus MA steht orange in der Zeit-Spalte
        ImGui.PushStyleColor(ctx, ImGui.Col_Text, C.warn)
        if ImGui.SmallButton(ctx, "Übernehmen") then song:adopt({ m.id }); edited = true end
        ImGui.PopStyleColor(ctx)
        hint("In MA geändert. Schreibt den Wert aus MA in den Marker (in Sekunden).")
        ImGui.SameLine(ctx)
        ImGui.BeginDisabled(ctx, not song:can_sync())
        if ImGui.SmallButton(ctx, "In Cue") then song:write_times({ m.id }) end
        ImGui.EndDisabled(ctx)
        hint("In MA geändert. Schreibt den Wert aus Reaper in den Cue und ersetzt den Wert aus MA.")
      end
      for _, tk in ipairs(TIME_CELLS) do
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

local function trigger_combo(id, current)
  local changed, value = false, current
  ImGui.PushStyleColor(ctx, ImGui.Col_Text, trig_color(current))
  ImGui.SetNextItemWidth(ctx, -1)
  local open = ImGui.BeginCombo(ctx, "##" .. id, current or "Trigger")
  ImGui.PopStyleColor(ctx)
  if open then
    for _, t in ipairs(protocol.TRIGGERS) do
      ImGui.PushStyleColor(ctx, ImGui.Col_Text, trig_color(t.name))
      if ImGui.Selectable(ctx, t.name, t.name == current) then changed, value = true, t.name end
      ImGui.PopStyleColor(ctx)
      hint((TRIG_HINT[t.name] or t.name) .. (t.release and "  (Press + Release)" or ""))
    end
    ImGui.EndCombo(ctx)
  end
  return changed, value
end

local function tab_bumps()
  local list, seen = {}, {}
  for p in pairs(R.pitches) do list[#list + 1] = p; seen[p] = true end
  for k in pairs(S.bumps) do local p = tonumber(k); if p and not seen[p] then list[#list + 1] = p end end
  table.sort(list)
  if #list == 0 then
    text_dim("Keine MIDI-Noten im Projekt")
    return
  end
  local any_cue = false
  for _, p in ipairs(list) do local b = S.bumps[tostring(p)]; if b and needs_cue(b.trigger) then any_cue = true end end
  local flags = ImGui.TableFlags_RowBg | ImGui.TableFlags_ScrollY | ImGui.TableFlags_BordersInnerH | ImGui.TableFlags_PadOuterX
  if ImGui.BeginTable(ctx, any_cue and "bumps_cue" or "bumps", any_cue and 5 or 4, flags, 0, -1) then
    ImGui.TableSetupScrollFreeze(ctx, 0, 1)
    ImGui.TableSetupColumn(ctx, "", ImGui.TableColumnFlags_WidthFixed, 40)
    ImGui.TableSetupColumn(ctx, "Note", ImGui.TableColumnFlags_WidthStretch, 1.1)
    ImGui.TableSetupColumn(ctx, "Sequenz", ImGui.TableColumnFlags_WidthStretch, 1.4)
    ImGui.TableSetupColumn(ctx, "Trigger", ImGui.TableColumnFlags_WidthFixed, 96)
    if any_cue then ImGui.TableSetupColumn(ctx, "Cue", ImGui.TableColumnFlags_WidthFixed, 56) end
    ImGui.TableHeadersRow(ctx)
    for _, p in ipairs(list) do
      local info = R.pitches[p]
      local b = S.bumps[tostring(p)] or { enabled = true }
      local function put() S.bumps[tostring(p)] = b; edited = true end
      ImGui.PushID(ctx, p)
      ImGui.TableNextRow(ctx)
      ImGui.TableNextColumn(ctx)
      ImGui.SetCursorPosY(ctx, ImGui.GetCursorPosY(ctx) + 4)
      local c1, en = switch("en", core.bump_active(b), nil)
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
      local c2, no = pool_picker("b" .. p, "seq", b.seq, nil, core.seq_name(name, S.project_name))
      if c2 then b.seq = no; b.label = name; put() end
      ImGui.TableNextColumn(ctx)
      local c3, trig = trigger_combo("t" .. p, b.trigger)
      if c3 then b.trigger = trig; put() end
      if any_cue then
        ImGui.TableNextColumn(ctx)
        if needs_cue(b.trigger) then
          ImGui.SetNextItemWidth(ctx, -1)
          local c4, cue = ImGui.InputDouble(ctx, "##cue", b.cue or core.DEFAULT_CUE, 0, 0, "%g")
          if c4 then b.cue = cue; put() end
        end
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
for _, r in ipairs(artnet.RATES) do ARTNET_RATES[#ARTNET_RATES + 1] = { r.id, r.label } end


local WING_CHOICES = { "1", "2", "3", "4", "5", "6" }

-- "Main → 3.201 (zwei hoch)  ·  Bumps → 3.101–3.105" nach protocol.exec_layout, wie das Plugin sie verteilt
local function exec_preview()
  local doc = R.doc
  local n = 0
  for _, b in ipairs(doc.bumps or {}) do if not (doc.main and b.seq == doc.main.seq) then n = n + 1 end end
  local l = protocol.exec_layout(S.exec_wing, n)
  local parts = {}
  if doc.main then parts[#parts + 1] = string.format("Main → %d.%d (zwei hoch)", S.exec_page, l.main) end
  local last
  for _, no in ipairs(l.bumps) do if no then last = no end end
  if last then
    parts[#parts + 1] = last == l.bumps[1] and string.format("Bump → %d.%d", S.exec_page, last)
      or string.format("Bumps → %d.%d–%d", S.exec_page, l.bumps[1], last)
  end
  if n > 0 and not l.bumps[n] then parts[#parts + 1] = "Reihe 1xx zu kurz für alle Bumps" end
  return #parts > 0 and table.concat(parts, "  ·  ") or "Keine Main-Sequenz und keine Bumps"
end

local function tab_timecode()
  section("Timecode in MA", true)
  local x0 = ImGui.GetCursorPosX(ctx)
  row_label("TC-Slot", x0)
  ImGui.SetNextItemWidth(ctx, 150)
  if ImGui.BeginCombo(ctx, "##tcslot", slot_label(S.tc_slot)) then
    for _, s in ipairs(SLOT_CHOICES) do
      if ImGui.Selectable(ctx, slot_label(s), s == S.tc_slot) then S.tc_slot = s; edited = true end
    end
    ImGui.EndCombo(ctx)
  end
  row_label("Offset", x0)
  local co, ov = choice("tcoff", OFFSET_MODES, S.tc_offset_mode)
  if co then S.tc_offset_mode = ov; edited = true end
  if S.tc_offset_mode == "custom" then
    ImGui.SameLine(ctx)
    ImGui.SetNextItemWidth(ctx, 110)
    local cc, v = ImGui.InputTextWithHint(ctx, "##tcoffc", "hh:mm:ss:ff", S.tc_offset_custom)
    if cc then S.tc_offset_custom = v; edited = true end
  end
  row_label("Startzeit", x0)
  local c1, mode = choice("tcmode", { { "auto", "Automatisch" }, { "manual", "Manuell" } }, S.tc_mode)
  if c1 then S.tc_mode = mode; edited = true end
  ImGui.SameLine(ctx)
  if S.tc_mode == "manual" then
    ImGui.SetNextItemWidth(ctx, 110)
    local c2, v = ImGui.InputTextWithHint(ctx, "##tcm", "hh:mm:ss:ff", S.tc_manual)
    if c2 then S.tc_manual = v; edited = true end
  else
    ImGui.AlignTextToFramePadding(ctx)
    text_dim(string.format("%s  aus %s", artnet.text(R.offset, artnet.rate_for(R.fps)), R.tc_src))
  end

  section("Executors in MA")
  row_label("Page", x0)
  ImGui.SetNextItemWidth(ctx, 110)
  local c20, pg = ImGui.InputInt(ctx, "##ex_page", S.exec_page or 0, 1)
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
    local fh = ImGui.GetFrameHeight(ctx)
    ImGui.SetCursorPosY(ctx, y + (fh - SWITCH_H) / 2)
    local c22, auto = switch("ex_auto", S.exec_auto, "Bei jedem Sync zuweisen")
    if c22 then S.exec_auto = auto; edited = true end
    hint("Aus: Sync ändert keine Executors. Zuweisen nur mit „Sync + Executors“.")
    if not S.exec_auto then
      ImGui.SameLine(ctx, 0, 18)
      ImGui.SetCursorPosY(ctx, y)
      if primary_button("Sync + Executors", 170, fh, song:can_sync()) then song:sync({ exec = true }) end
      hint("Sendet einen Sync und legt dabei Main und Bumps auf die Executors dieser Page.")
    end
  end

  section("Art-Net senden")
  row_label("Ziel", x0)
  local c10, tv = choice("an_t", ARTNET_TARGETS, G.artnet.target)
  if c10 then G.artnet.target = tv; edited = true end
  if G.artnet.target ~= "ma" then
    ImGui.SameLine(ctx)
    ImGui.SetNextItemWidth(ctx, 150)
    local key = G.artnet.target
    local c11, ip = ImGui.InputTextWithHint(ctx, "##an_ip", key == "broadcast" and "2.255.255.255" or "192.168.1.10", G.artnet[key])
    if c11 then G.artnet[key] = ip; edited = true end
  end
  row_label("Stream ID", x0)
  ImGui.SetNextItemWidth(ctx, 110)
  local c14, sid = ImGui.InputInt(ctx, "##an_sid", artnet.stream_id(G.artnet.stream), 1)
  if c14 then G.artnet.stream = math.max(0, math.min(artnet.STREAM_MAX, sid)); edited = true end
  ImGui.SameLine(ctx); ImGui.AlignTextToFramePadding(ctx)
  text_dim("0 = Master. In MA dieselbe Stream ID (Art-Net, Tab Timecode)")
  row_label("Bildrate", x0)
  local c12, rate = choice("an_r", ARTNET_RATES, S.artnet_rate)
  if c12 then S.artnet_rate = rate; edited = true end
  if S.artnet_rate == "auto" then
    ImGui.SameLine(ctx); ImGui.AlignTextToFramePadding(ctx); text_dim(artnet.rate("auto", R.fps).label .. " fps")
  end
  ImGui.SetCursorPosX(ctx, x0 + LABEL_W)
  local c13, sc = switch("an_s", G.artnet.scrub, "Im Stopp die Cursor-Position senden")
  if c13 then G.artnet.scrub = sc; edited = true end
end

local function tab_settings()
  section("MIDI", true)
  local x0 = ImGui.GetCursorPosX(ctx)
  row_label("Spurfilter", x0)
  ImGui.SetNextItemWidth(ctx, 220)
  local c3, f = ImGui.InputTextWithHint(ctx, "##filter", "alle Spuren", S.track_filter)
  if c3 then S.track_filter = f; edited = true end
  local c4, v4 = switch("skm", S.skip_muted, "Gemutete Items und Noten ignorieren")
  if c4 then S.skip_muted = v4; edited = true end
  local c5, v5 = switch("skt", S.skip_muted_tracks, "Gemutete Spuren ignorieren")
  if c5 then S.skip_muted_tracks = v5; edited = true end

  section("Marker")
  local c6, v6 = switch("skh", S.skip_hash_markers, "Marker ignorieren, die mit # beginnen")
  if c6 then S.skip_hash_markers = v6; edited = true end

  section("Namen und Tag in MA")
  local x1 = ImGui.GetCursorPosX(ctx)
  row_label("Tag", x1)
  ImGui.SetNextItemWidth(ctx, 220)
  local done, typed = lazy_input("##tag", "kein Tag", "tag", S.tag)
  if done then S.tag = core.clean(typed); ui.buf.tag = S.tag; edited = true end
  hint("Wird jeder Sequenz dieses Projekts in MA zugewiesen; ein geänderter Tag ersetzt den alten.")
  if S.project_name ~= "" and S.tag == "" then
    ImGui.SameLine(ctx)
    if ImGui.SmallButton(ctx, "= " .. S.project_name) then S.tag = S.project_name; ui.buf.tag = S.tag; edited = true end
  end
  ImGui.SetCursorPosX(ctx, x1)
  if ImGui.Button(ctx, "Alle Namen neu setzen") then song:sync({ force_names = true }) end
  hint("Benennt Timecode und Sequenzen dieses Projekts nach dem Schema \"Name - Projekt\", auch von Hand vergebene Namen.")

  section("REAPER")
  if not ACTION then
    text_dim("Fenster beim Start wieder öffnen: Script über die Aktionsliste starten")
    return
  end
  local c7, v7 = switch("autostart", ui.autostart, "Beim Start von REAPER wieder öffnen")
  if c7 then
    local ok, err = autostart.set(ACTION, v7)
    ui.autostart = autostart.enabled(ACTION)
    ui.autostart_err = not ok and tostring(err) or nil
  end
  hint("War das Fenster beim Beenden von REAPER offen, öffnet es sich beim nächsten Start wieder. Dafür steht oben in "
    .. "Scripts/__startup.lua ein eigener Abschnitt; andere Zeilen der Datei bleiben. Position und Größe merkt sich ReaImGui.")
  if ui.autostart_err then ImGui.TextColored(ctx, C.red, "__startup.lua: " .. ui.autostart_err) end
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
  S, R, G = song.S, song.R, song.G
  if ui.gen ~= song.generation then ui.gen, ui.buf = song.generation, {} end
  project_banner()
  sync_card()
  ImGui.Spacing(ctx)
  local nb = 0
  for _ in pairs(R.pitches) do nb = nb + 1 end
  tab_button(1, "Main", #R.markers); ImGui.SameLine(ctx, 0, 4)
  tab_button(2, "Bumps", nb); ImGui.SameLine(ctx, 0, 4)
  tab_button(3, "Timecode"); ImGui.SameLine(ctx, 0, 4)
  tab_button(4, "Einstellungen")
  ImGui.Spacing(ctx)
  if ui.tab == 1 then tab_main() elseif ui.tab == 2 then tab_bumps()
  elseif ui.tab == 3 then tab_timecode() else tab_settings() end
end

---------------------------------------------------------------------------
-- Schleife
---------------------------------------------------------------------------

-- Fahnen nach jeder neuen Analyse abgleichen (song.R ist dann eine neue Tabelle)
local flags_for
local function update_flags(proj)
  if song.R == flags_for then return end
  flags_for = song.R
  local on = song.S.main.enabled and song.S.main.flags
  flags.sync(proj, on and flags.plan(song.R.markers, song.R.time0) or nil)
end

local function frame()
  local now = reaper.time_precise()
  local proj, path = reaper.EnumProjects(-1)
  song:tick(now, proj, path, reaper.GetProjectStateChangeCount(0))
  update_flags(proj)
  local G_ = song.G
  if net then net:set_target(G_.ip, G_.port); net:set_key(G_.key); net:poll() end
  local state = reaper.GetPlayState()
  local playing = (state & 1) == 1 or (state & 4) == 4
  local pos = playing and reaper.GetPlayPosition() or reaper.GetCursorPosition()
  an:tick(now, pos + song.R.raw_offset, playing, artnet.rate(song.S.artnet_rate, song.R.fps),
    { enabled = G_.artnet.enabled, ip = artnet_target(G_), scrub = G_.artnet.scrub, stream = G_.artnet.stream })

  local ncol, nvar = push_theme()
  ImGui.SetNextWindowSize(ctx, 760, 680, ImGui.Cond_FirstUseEver)
  ImGui.SetNextWindowSizeConstraints(ctx, 620, 480, 4000, 4000)
  local visible, open = ImGui.Begin(ctx, "MA3 Timecode Sync", true, ImGui.WindowFlags_NoCollapse)
  if visible then
    edited = false
    draw()
    ImGui.End(ctx)
  end
  ImGui.PopFont(ctx)
  ImGui.PopStyleVar(ctx, nvar)
  ImGui.PopStyleColor(ctx, ncol)
  if edited then
    edited = false
    song:changed(now)
  end
  return open
end

local function loop()
  -- beim Schließen nichts speichern: jede Änderung wurde schon im richtigen Projekt gespeichert
  if frame() then
    reaper.defer(loop)
  else
    autostart.mark_open(false) -- vom Benutzer geschlossen: beim nächsten Start von REAPER nicht öffnen
    if net then net:close() end
    an:close()
  end
end

if MA3TS_TEST then
  local function in_ui_font(f, ...) ImGui.PushFont(ctx, F.regular, 14); local r = f(...); ImGui.PopFont(ctx); return r end
  MA3TS_TEST.api = { song = song, net = net, artnet = an, frame = frame, set_tab = function(i) ui.tab = i end, ui = ui,
    switch_width = function(label, tail) return in_ui_font(switch_width, label, tail) end,
    text_width = function(s) return in_ui_font(function() return (ImGui.CalcTextSize(ctx, s)) end) end }
  return
end
autostart.mark_open(true)
reaper.defer(loop)
