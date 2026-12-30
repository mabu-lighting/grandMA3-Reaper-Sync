-- ma3ts/songs.lua
-- Der Song im aktiven Reaper-Tab: Einstellungen, Analyse, Fahnen, Sync und Live. Die Oberfläche liest S, R, result
-- und ruft die Aktionen hier auf.
-- Je Song (Projekt-ID) bleibt der letzte Sync-Stand erhalten, auch über Tab-Wechsel hinweg.
--
-- deps: clock() → Sekunden, settings (load, save, new_song, main_active), project (analyze, rename_markers),
--       net (ready, connected, start_sync, watch_times, on_result, on_times; ma3ts/net.lua oder net.offline),
--       flags (plan, sync; ma3ts/flags.lua)

local protocol = require("ma3ts.protocol")
local core = require("ma3ts.core")

local M = {}
M.__index = M

M.DEBOUNCE = 0.25    -- s nach einer Änderung im Projekt, bis neu analysiert wird
M.LIVE_RECHECK = 1.0 -- s: bei Live zusätzlich, weil nicht jede Änderung den Änderungszähler erhöht

-- Reaper behält dieselbe Projekt-Adresse, wenn eine Datei in einem offenen Tab geöffnet wird:
-- ein Wechsel zählt deshalb über Adresse UND Pfad.
local function tab_key(proj, path) return tostring(proj) .. "|" .. tostring(path) end

function M.new(deps)
  local song = setmetatable({
    deps = deps,
    key = nil, proj = nil, path = "",
    S = nil, R = nil,
    last_sig = nil,  -- Signatur des zuletzt gesendeten Dokuments (Live sendet dasselbe nicht noch einmal)
    result = nil,    -- letztes Ergebnis von MA
    times = nil,     -- Stand in MA: {seq=, cues={[Marker-ID]={n, fn, f, d, b}}, tc=, off=, bumps=}
                     -- (protocol.lua: TIMES, Bump-Actions)
    live_base = nil, -- Stand beim Betreten: bis er sich ändert, sendet Live nichts (Tab-Wechsel sendet nie)
    memory = {},     -- [Projekt-ID] = {sig, result, live_off}
    sending_pid = nil, -- Projekt-ID des laufenden Syncs
    last_change = -1, dirty_at = nil, last_analyze = 0,
  }, M)
  deps.net.on_result = function(res) song:on_result(res) end
  deps.net.on_times = function(t) song.times = t end
  return song
end

function M:main_active() return self.deps.settings.main_active(self.S) end

-- Neue Analyse; danach die Fahnen auf ihren Stand
local function analyze(self)
  self.last_analyze = self.deps.clock()
  self.R = self.deps.project.analyze(self.S)
  local fl, main = self.deps.flags, self.S.main
  fl.sync(self.proj, (main.enabled and main.flags) and fl.plan(self.R.markers, self.R.time0) or nil)
end

function M:save() self.deps.settings.save(self.proj, self.S, self.path) end

-- Beim Wechsel wird nur geladen, nie fremd gespeichert.
function M:enter(proj, path)
  if self.S and self.S.project_id then self.memory[self.S.project_id] = { sig = self.last_sig, result = self.result } end
  self.key, self.proj, self.path = tab_key(proj, path), proj, path
  self.S = self.deps.settings.load(proj, self.path)
  local m = self.S.project_id and self.memory[self.S.project_id] or {}
  self.last_sig, self.result, self.times = m.sig, m.result, nil
  self.last_change = -1
  analyze(self)
  self.live_base = self.R.sig
  local S = self.S
  if m.live_off and S.live then S.live = false; self:save() end
  -- vor dem ersten Speichern eingerichtet: Pfad nachtragen, sonst fiele eine spätere Kopie nicht auf
  if S.project_id and not S._pending and S.project_path == "" and self.path ~= "" then self:save() end
end

-- Hat das Projekt eine Datei? Sonst gehen die Einstellungen beim Schließen verloren.
function M:is_saved() return self.path ~= "" end

function M:is_sending() return self.sending_pid ~= nil end

-- Analysieren, Fahnen abgleichen, bei Live senden
function M:refresh()
  analyze(self)
  if self.live_base and self.R.sig ~= self.live_base then self.live_base = nil end
  if self.S.live and not self.live_base and self.R.sig ~= self.last_sig then self:sync() end
end

-- Nach jeder Eingabe in der Oberfläche
function M:changed()
  self:save()
  self:refresh()
end

function M:can_sync()
  local S = self.S
  return self.deps.net:ready() and not S._pending and S.project_id
    and S.tc_no and S.tc_no > 0 and S.project_name ~= "" and true or false
end

function M:is_current() return self.last_sig ~= nil and self.last_sig == self.R.sig end

-- extra: Felder für diesen einen Sync (protocol.lua, Sync-Dokument: takeover, force_names, drop_follow, force_times,
-- force_bumps, exec). Prüft das Dokument wie das Plugin; was MA ablehnen würde, wird gar nicht erst gesendet.
local function send(self, extra)
  if not self:can_sync() then return end
  local doc = {}
  for k, v in pairs(self.R.doc) do doc[k] = v end
  for k, v in pairs(extra or {}) do doc[k] = v end
  self.last_sig = self.R.sig
  local problem = protocol.check_doc(doc)
  if problem then
    self.result = { ok = false, msg = problem, time = os.date("%H:%M:%S") }
  else
    self.sending_pid = self.S.project_id
    self.deps.net:start_sync(doc)
  end
end

function M:sync() send(self) end
-- Ziele trotz anderem Besitzer übernehmen
function M:takeover() send(self, { takeover = true }) end
-- Alle Namen neu setzen, auch von Hand vergebene
function M:rename_all() send(self, { force_names = true }) end
-- Executors zuweisen, auch ohne S.exec_auto
function M:sync_executors() send(self, { exec = self.R.exec }) end

-- GUIDs der Cues je Marker aus der Meldung von MA merken (S.cue_guids, protocol.lua: TIMES g/fg). Nur Marker des
-- Projekts; fehlt g in der Meldung, bleibt der gemerkte Wert. Gibt true zurück, wenn sich etwas geändert hat.
local function learn_guids(self, cues)
  local old, new, changed = self.S.cue_guids, {}, false
  for _, m in ipairs(self.R.markers) do
    local e, o = cues[m.id], old[m.id]
    local n = (e and e.g) and { c = e.g, f = e.fg } or o
    new[m.id] = n
    if (n and n.c) ~= (o and o.c) or (n and n.f) ~= (o and o.f) then changed = true end
  end
  for id in pairs(old) do if new[id] == nil then changed = true end end
  if changed then self.S.cue_guids = new end
  return changed
end

-- Hat MA das Dokument abgelehnt, sendet Live es erst nach einer Änderung wieder (sonst jede Sekunde dieselbe
-- Ablehnung); ohne Antwort von MA sendet Live es erneut. Ein Konflikt schaltet Live aus.
function M:on_result(res)
  res.time = os.date("%H:%M:%S")
  local pid = self.sending_pid
  self.sending_pid = nil
  if pid ~= self.S.project_id then
    -- Antwort für einen Song, dessen Tab inzwischen nicht mehr aktiv ist: gilt beim Zurückkehren
    if pid then
      local m = self.memory[pid] or {}
      self.memory[pid] = { result = res, sig = not res.timeout and m.sig or nil, live_off = m.live_off or res.conflict }
    end
    return
  end
  self.result = res
  if res.times then self.times = res.times end
  if res.timeout then self.last_sig = nil end
  -- Neue GUIDs ändern das Dokument; was MA gerade bestätigt hat, gilt trotzdem als gesendet
  if res.ok and res.times and res.times.cues and learn_guids(self, res.times.cues) then
    local current = self:is_current()
    self:save()
    analyze(self)
    if current then self.last_sig = self.R.sig end
  end
  -- "Behalten" gilt, solange MA den Follow-Cue als verwaist meldet (danach fragt Reaper wieder)
  if res.ok and next(self.S.keep_follow) then
    local uf, cleared = res.unfollowed or {}, false
    for id in pairs(self.S.keep_follow) do
      if not uf[id] then self.S.keep_follow[id], cleared = nil, true end
    end
    if cleared then self:save() end
  end
  if res.conflict and self.S.live then
    self.S.live = false
    self:save()
  end
end

-- Follow-Cues in MA, deren Marker kein "++" mehr hat und die nicht behalten werden sollen:
-- { {id=, name=, cue=}, ... } in Marker-Reihenfolge (Grundlage: letztes Ergebnis von MA)
function M:unfollowed()
  local out, uf = {}, self.result and self.result.unfollowed
  if not uf then return out end
  for _, m in ipairs(self.R.markers) do
    if uf[m.id] and not m.follow and not self.S.keep_follow[m.id] then
      out[#out + 1] = { id = m.id, name = m.name, cue = uf[m.id] }
    end
  end
  return out
end

-- Antwort auf die Nachfrage: löschen (ein Sync mit Lösch-Liste) oder behalten
function M:drop_follow(ids) send(self, { drop_follow = ids }) end

function M:keep_follow(ids)
  for _, id in ipairs(ids) do self.S.keep_follow[id] = true end
  self:changed()
end

---------------------------------------------------------------------------
-- Fade und Delay: Tabelle in Reaper und Abgleich mit MA
---------------------------------------------------------------------------

-- Sind die Cues der Main-Sequenz aus MA bekannt (verbunden, Abfrage für diese Sequenz beantwortet)?
function M:has_times()
  local t = self.times
  return t ~= nil and self.deps.net.connected == true and self:main_active() and t.seq == self.S.main.seq
end

function M:cue_of(id)
  return self:has_times() and self.times.cues and self.times.cues[id] or nil
end

-- Zeiten, die in MA geändert wurden (protocol.time_state "drift"):
-- { {id=, name=, ma={fade={i=, o=}|nil, delay=...}}, ... } in Marker-Reihenfolge
function M:drifts()
  local out = {}
  for _, m in ipairs(self.R.markers) do
    local e = self:cue_of(m.id)
    if e then
      local ma, any = {}, false
      for _, tk in ipairs(protocol.TIMES) do
        if protocol.time_state(m, e, tk) == "drift" then ma[tk.key], any = e[tk.short], true end
      end
      if any then out[#out + 1] = { id = m.id, name = m.name, ma = ma } end
    end
  end
  return out
end

-- Benennt Marker um (ein Undo-Schritt) und analysiert neu. Gibt die Zahl der geänderten Marker zurück.
local function rename(self, fns, undo_label)
  local n = self.deps.project.rename_markers(fns, undo_label)
  self:refresh()
  return n
end

-- Fade oder Delay eines Markers aus der Tabelle: what = Kürzel aus protocol.TIMES, spec = {n=, unit=} oder false
-- (eigene Zeit entfernen). Schreibt den Befehl in den Markernamen.
function M:set_time(id, what, spec)
  return rename(self, { [id] = function(name)
    return core.marker_with_times(name, { [what] = spec })
  end }, "MA3: Fade/Delay im Marker")
end

-- Name eines Markers aus der Tabelle; Befehle (/f, /d) und "++" bleiben
function M:set_name(id, name)
  return rename(self, { [id] = function(raw)
    return core.marker_with_name(raw, name)
  end }, "MA3: Markername")
end

-- "Übernehmen": die in MA geänderten Zeiten (In-Wert in Sekunden) in die Markernamen schreiben
function M:adopt(ids)
  local want, fns = {}, {}
  for _, id in ipairs(ids) do want[id] = true end
  for _, d in ipairs(self:drifts()) do
    if want[d.id] then
      local changes = {}
      for _, tk in ipairs(protocol.TIMES) do
        local v = d.ma[tk.key]
        if v and type(v.i) == "number" then changes[tk.short] = { n = v.i, unit = "s" } end
      end
      if next(changes) then fns[d.id] = function(name) return core.marker_with_times(name, changes) end end
    end
  end
  return rename(self, fns, "MA3: Zeiten aus MA übernehmen")
end

-- Leere Ziele aus der Song-Nummer n füllen (core.song_targets); gesetzte Ziele bleiben
function M:fill_targets(n)
  local S, pitches = self.S, self.R.pitches
  local t = core.song_targets(S, n, pitches)
  S.song_no = n
  S.tc_no = S.tc_no or t.tc
  S.main.seq = S.main.seq or t.main
  S.exec_page = S.exec_page or t.page
  for _, e in ipairs(t.bumps) do
    local b = S.bumps[e.pitch] or { enabled = true }
    b.seq, b.label = e.seq, core.bump_label(e.pitch, pitches[e.pitch].label, b.label)
    S.bumps[e.pitch] = b
  end
  self:changed()
end

-- "In Cue schreiben": Zeiten aus Reaper über die Änderung in MA schreiben
function M:write_times(ids) send(self, { force_times = ids }) end

---------------------------------------------------------------------------
-- Bump-Actions: Abgleich mit MA (protocol.lua: Bump-Actions)
---------------------------------------------------------------------------

-- Bump-Actions in MA geändert (protocol.action_state "drift"), je Rolle:
-- { {role=, pitch=, unpress=bool, name=, want=, ma=, k=, n=, mixed=true|nil}, ... } nach Tonhöhe, Press vor Unpress.
-- Leer ohne Verbindung oder ohne Antwort für den Timecode des Songs.
function M:bump_drifts()
  local out, t = {}, self.times
  if not (t and self.deps.net.connected == true and t.tc == self.S.tc_no and type(t.bumps) == "table") then return out end
  local shift = protocol.tc_shift(self.R.doc.tc.offset, t.off)
  for _, b in ipairs(self.R.doc.bumps) do
    local rep = t.bumps[tostring(b.seq)]
    for role, f in pairs(rep and protocol.bump_facts(b.ev, rep, shift) or {}) do
      if protocol.action_state(f) == "drift" then
        local pitch = math.tointeger(tonumber(role:sub(1, -2)))
        local info = pitch and self.R.pitches[pitch]
        out[#out + 1] = { role = role, pitch = pitch, unpress = role:sub(-1) == "u",
          name = core.bump_label(pitch, info and info.label, self.S.bumps[pitch] and self.S.bumps[pitch].label),
          want = f.want, ma = f.ma, k = f.k, n = f.n, mixed = f.mixed }
      end
    end
  end
  table.sort(out, function(a, b)
    if a.pitch ~= b.pitch then return (a.pitch or -1) < (b.pitch or -1) end
    return not a.unpress and b.unpress
  end)
  return out
end

-- Kann Reaper die Action eines Eintrags aus bump_drifts übernehmen? (Token bekannt; Release nur am Note-Ende)
function M.adoptable(d)
  local token, on = protocol.parse_action(d.ma)
  local trig = token and protocol.TRIGGER[token]
  if not trig then return false end
  if d.unpress then return on or trig.release == true end
  return on
end

-- Die Action aus MA in den Eintrag b schreiben. false, wenn Reaper sie nicht abbilden kann (Token, den Reaper nicht
-- kennt; Release als Press). Ein Press ändert nicht, was am Note-Ende passiert: ohne eigene Wahl wird die bisherige
-- Unpress-Action fest eingetragen.
local function adopt_action(b, d)
  if not M.adoptable(d) then return false end
  local token, on, cue = protocol.parse_action(d.ma)
  local trig = protocol.TRIGGER[token]
  if not d.unpress then
    if b.off == nil then
      local off = core.off_of(b)
      b.off = off == core.OFF_RELEASE and protocol.action(b.trigger, false) or off
    end
    b.trigger, b.cue = token, trig.cue and (cue or core.DEFAULT_CUE) or b.cue
    if b.off == protocol.action(token, false) then b.off = core.OFF_RELEASE end
    return true
  end
  if on then
    b.off, b.off_cue = token, trig.cue and (cue or core.DEFAULT_CUE) or b.off_cue
  else
    b.off = token == b.trigger and core.OFF_RELEASE or protocol.action(token, false)
  end
  return true
end

-- "Übernehmen": die Actions aus MA für diese Rollen in die Bumps schreiben (Press vor Unpress).
-- Gibt die Einträge aus bump_drifts zurück, die Reaper nicht abbilden kann.
function M:adopt_bumps(roles)
  local want, skipped, any = {}, {}, false
  for _, r in ipairs(roles) do want[r] = true end
  for _, d in ipairs(self:bump_drifts()) do
    local b = want[d.role] and d.pitch and self.S.bumps[d.pitch]
    if b then
      if adopt_action(b, d) then any = true else skipped[#skipped + 1] = d end
    end
  end
  if any then self:changed() end
  return skipped
end

-- "In MA schreiben": Actions aus Reaper über die Änderung in MA schreiben
function M:write_bumps(roles) send(self, { force_bumps = roles }) end

-- Alles, was in MA geändert wurde (Fade/Delay und Bump-Actions), auf einmal
local function all_ids(self)
  local ids, roles = {}, {}
  for _, d in ipairs(self:drifts()) do ids[#ids + 1] = d.id end
  for _, d in ipairs(self:bump_drifts()) do roles[#roles + 1] = d.role end
  return ids, roles
end

function M:adopt_all()
  local ids, roles = all_ids(self)
  if #ids > 0 then self:adopt(ids) end
  return #roles > 0 and self:adopt_bumps(roles) or {}
end

function M:write_all()
  local ids, roles = all_ids(self)
  send(self, { force_times = #ids > 0 and ids or nil, force_bumps = #roles > 0 and roles or nil })
end

function M:set_live(on)
  self.S.live = on
  if on then self.last_sig, self.live_base = nil, nil end
  self:changed()
end

function M:confirm()
  self.S._pending = nil
  self:changed()
end

function M:new_song()
  self.deps.settings.new_song(self.proj, self.S)
  self.last_sig, self.result = nil, nil
  self:changed()
end

-- Einmal pro Frame: Projektwechsel erkennen, entprellt neu analysieren, Live senden
function M:tick(proj, path, change_count)
  local now = self.deps.clock()
  if tab_key(proj, path) ~= self.key then self:enter(proj, path) end
  if change_count ~= self.last_change then self.last_change, self.dirty_at = change_count, now end
  local S = self.S
  self.deps.net:watch_times({ seq = self:main_active() and S.main.seq or nil, tc = S.tc_no, pid = S.project_id })
  if (self.dirty_at and now - self.dirty_at > M.DEBOUNCE) or (self.S.live and now - self.last_analyze > M.LIVE_RECHECK) then
    self.dirty_at = nil
    self:refresh()
  end
end

return M
