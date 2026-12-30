-- ma3ts/settings.lua
-- Einstellungen: je Song im Reaper-Projekt (ProjExtState), global für den Rechner (ExtState).
-- S._pending sperrt den Sync, bis der Nutzer entschieden hat:
--   "legacy": eingerichtet ohne Projekt-ID (vor Version 3), Einstellungen könnten aus einem anderen Projekt stammen
--   "copy":   Datei liegt woanders als beim letzten Speichern (Kopie, "Speichern unter", verschoben)
--   "unreadable": gespeicherte Einstellungen nicht lesbar. Bis "Neu einrichten" (new_song) speichert save nichts,
--             damit der alte Text erhalten bleibt.

local json = require("ma3ts.json")
local protocol = require("ma3ts.protocol")

local M = {}

M.SECTION = "MA3TimecodeSync"

function M.defaults()
  return {
    project_id = nil,     -- eindeutige ID des Songs (auch in MA hinterlegt)
    project_name = "",    -- "Opening" ergibt "Main - Opening", "Clap - Opening"
    project_path = "",    -- Dateipfad beim letzten Speichern (erkennt Kopien)
    tag = "",             -- Tag in MA für alle Sequenzen des Songs
    tc_no = nil,          -- neue Projekte haben bewusst kein Ziel
    main = { enabled = true, seq = nil, trigger = protocol.MAIN_TRIGGERS[1],
      fade_unit = "keep", fade = 0, -- Standard-Fade der Main-Cues: keep (in MA unverändert) | id aus core.UNITS
      follow_all = false,           -- true: jeder Marker bekommt einen Follow-Cue, auch ohne "++"
      flags = true },               -- Fade und Delay als Fahnen in der Ruler-Lane "MA3 Fades" (ma3ts.flags)
    bumps = {},           -- [Tonhöhe] = { seq=, trigger=, cue=, off=, off_cue=, enabled=, label= } (im Projekt: Schlüssel
                          -- als Text); trigger/cue = Press, off/off_cue = Unpress (core.off_of)
    tc_mode = "auto", tc_manual = "00:00:00:00",
    track_filter = "", skip_muted = true, skip_muted_tracks = false, skip_hash_markers = true,
    live = false,
    artnet_rate = "auto", -- auto | id aus tc.RATES
    tc_slot = "keep",     -- keep | protocol.SLOTS
    tc_offset_mode = "keep", -- keep | start (TC-Start aus Reaper) | custom
    tc_offset_custom = "00:00:00:00",
    keep_follow = {},     -- [Marker-ID] = true: Follow-Cue in MA behalten, obwohl der Marker kein "++" mehr hat
    cue_guids = {},       -- [Marker-ID] = {c = GUID des Cues, f = GUID des Follow-Cues | nil}, von MA gemeldet (times)
    exec_page = nil,      -- Page in MA für Main (2xx, protocol.MAIN_HEIGHT hoch) und Bumps (ab 1xx); nil = Executors nicht anfassen
    exec_wing = 1,        -- 1..protocol.WINGS (protocol.exec_plan)
    exec_auto = false,    -- true: bei jedem Sync zuweisen; false: nur mit "Sync + Executors"
    song_no = nil,        -- Song-Nummer, aus der die leeren Ziele kamen (core.song_targets)
  }
end

function M.global_defaults()
  return {
    ip = "127.0.0.1", port = protocol.DEFAULT_PORT,
    key = "", -- gemeinsamer Schlüssel mit dem MA-Plugin
    artnet = { enabled = false, target = "ma", custom = "", scrub = true,
      adapter = nil, adapter_ip = nil, adapter_name = nil, -- Netzwerkadapter für Broadcast (adapters.choose)
      stream = 0 }, -- stream: Art-Net-Stream-ID (artnet.stream_id), muss zur Eingangszeile in MA passen
  }
end

-- Main-Sequenz aktiv: eingeschaltet und mit Sequenz
function M.main_active(S) return not not (S.main.enabled and S.main.seq) end

function M.project_name(proj)
  return (reaper.GetProjectName(proj, ""):gsub("%.[Rr][Pp][Pp]$", ""))
end

-- Gespeichertes über die Standardwerte legen. Tabellen werden Feld für Feld ergänzt
-- (ein gespeichertes main ohne enabled behält enabled = true); was keine Tabelle ist, ersetzt keine.
local function merge(base, saved)
  for k, v in pairs(saved) do
    local d = base[k]
    if type(d) == "table" then
      if type(v) == "table" then for k2, v2 in pairs(v) do d[k2] = v2 end end
    else
      base[k] = v
    end
  end
  return base
end

-- Gespeicherter JSON-Text → Tabelle; "" = nichts gespeichert; nil = nicht lesbar
local function decode(raw)
  local ok, t = pcall(json.decode, raw ~= "" and raw or "{}")
  return ok and type(t) == "table" and t or nil
end

-- path = Datei des Projekts ("" = nie gespeichert)
function M.load(proj, path)
  local _, raw = reaper.GetProjExtState(proj, M.SECTION, "settings")
  local saved = decode(raw)
  if not saved then
    local S = M.defaults()
    S.project_name, S._pending = M.project_name(proj), "unreadable"
    return S
  end
  local had = next(saved) ~= nil
  local S = merge(M.defaults(), saved)
  local bumps = {}
  for k, b in pairs(S.bumps) do
    local pitch = math.tointeger(tonumber(k))
    if pitch and type(b) == "table" then bumps[pitch] = b end
  end
  S.bumps = bumps
  if S.project_name == "" then S.project_name = M.project_name(proj) end
  if had and not S.project_id then
    S._pending, S.live = "legacy", false
  elseif S.project_id and S.project_path ~= "" and path ~= "" and S.project_path ~= path then
    S._pending = "copy"
  end
  return S
end

-- Speichert in das Projekt, zu dem S gehört. Ohne offene Entscheidung bekommt der Song ID und Pfad.
function M.save(proj, S, path)
  if not (proj and reaper.ValidatePtr(proj, "ReaProject*")) or S._pending == "unreadable" then return end
  if not S._pending then
    S.project_id = S.project_id or reaper.genGuid("")
    if path ~= "" then S.project_path = path end
  end
  local copy = {}
  for k, v in pairs(S) do if k:sub(1, 1) ~= "_" then copy[k] = v end end
  copy.bumps = {}
  for pitch, b in pairs(S.bumps) do copy.bumps[tostring(pitch)] = b end
  reaper.SetProjExtState(proj, M.SECTION, "settings", json.encode(copy))
end

-- Kopie wird neuer Song: neue Identität, keine Ziele; Trigger der Bumps bleiben als Vorlage
function M.new_song(proj, S)
  S._pending, S.project_id, S.project_path = nil, nil, ""
  S.tc_no, S.main.seq, S.live, S.tag, S.song_no = nil, nil, false, "", nil
  S.project_name = M.project_name(proj)
  for _, b in pairs(S.bumps) do b.seq = nil end
end

function M.load_global()
  return merge(M.global_defaults(), decode(reaper.GetExtState(M.SECTION, "global")) or {})
end

function M.save_global(G)
  reaper.SetExtState(M.SECTION, "global", json.encode(G), true)
end

return M
