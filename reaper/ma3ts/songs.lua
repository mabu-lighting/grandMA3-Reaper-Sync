-- ma3ts/songs.lua
-- Der Song im aktiven Reaper-Tab: Einstellungen, Analyse, Sync und Live.
-- Je Song (Projekt-ID) bleibt der letzte Sync-Stand erhalten, auch über Tab-Wechsel hinweg.
--
-- deps: settings (load, save, load_global, save_global, new_song), project (analyze),
--       net (ready, start_sync, on_result; oder nil)

local protocol = require("ma3ts.protocol")

local M = {}
M.__index = M

M.DEBOUNCE = 0.25    -- s nach einer Änderung, bis neu analysiert wird
M.LIVE_RECHECK = 1.0 -- s: bei Live zusätzlich, weil nicht jede Änderung den Änderungszähler erhöht

function M.new(deps)
  local song = setmetatable({
    deps = deps,
    key = nil, proj = nil, path = "",
    S = nil, G = deps.settings.load_global(), R = nil,
    last_sig = nil,  -- Signatur des zuletzt gesendeten Dokuments (Live sendet dasselbe nicht noch einmal)
    result = nil,    -- letztes Ergebnis von MA
    live_base = nil, -- Stand beim Betreten: bis er sich ändert, sendet Live nichts (Tab-Wechsel sendet nie)
    memory = {},     -- [Projekt-ID] = {sig, result, live_off}
    sending_pid = nil, -- Projekt-ID des laufenden Syncs
    last_change = -1, dirty_at = nil, last_analyze = 0,
    generation = 0,  -- zählt bei jedem Projektwechsel und neuem Song (Eingabefelder neu befüllen)
  }, M)
  if deps.net then deps.net.on_result = function(res) song:on_result(res) end end
  return song
end

function M:analyze() self.R = self.deps.project.analyze(self.S) end

function M:save()
  self.deps.settings.save(self.proj, self.S, self.path)
  self.deps.settings.save_global(self.G)
end

-- Reaper behält dieselbe Projekt-Adresse, wenn eine Datei in einem offenen Tab geöffnet wird:
-- ein Wechsel zählt deshalb über Adresse UND Pfad. Beim Wechsel wird nur geladen, nie fremd gespeichert.
function M:enter(proj, path)
  if self.S and self.S.project_id then self.memory[self.S.project_id] = { sig = self.last_sig, result = self.result } end
  self.key, self.proj, self.path = tostring(proj) .. "|" .. tostring(path), proj, path or ""
  self.S = self.deps.settings.load(proj, self.path)
  self.G = self.deps.settings.load_global()
  local m = self.S.project_id and self.memory[self.S.project_id] or {}
  self.last_sig, self.result = m.sig, m.result
  self.last_change = -1
  self:analyze()
  self.live_base = self.R.sig
  self.generation = self.generation + 1
  local S = self.S
  if m.live_off and S.live then S.live = false; self:save() end
  -- vor dem ersten Speichern eingerichtet: Pfad nachtragen, sonst fiele eine spätere Kopie nicht auf
  if S.project_id and not S._pending and S.project_path == "" and self.path ~= "" then self:save() end
end

-- Hat das Projekt eine Datei? Sonst gehen die Einstellungen beim Schließen verloren.
function M:is_saved() return self.path ~= "" end

function M:is_sending() return self.sending_pid ~= nil end

-- Nach jeder Eingabe in der Oberfläche
function M:changed(now)
  self:save()
  self:analyze()
  self.dirty_at = now
end

function M:can_sync()
  local net, S = self.deps.net, self.S
  return net and net:ready() and not S._pending and S.project_id
    and S.tc_no and S.tc_no > 0 and S.project_name ~= "" and true or false
end

function M:is_current() return self.last_sig ~= nil and self.last_sig == self.R.sig end

-- opts: takeover = Ziele trotz anderem Besitzer übernehmen, force_names = alle Namen neu setzen,
--       drop_follow = Marker-IDs, deren Follow-Cue MA löschen soll
-- Prüft das Dokument wie das Plugin und sendet es; was MA ablehnen würde, wird gar nicht erst gesendet.
function M:sync(opts)
  if not self:can_sync() then return end
  local doc = {}
  for k, v in pairs(self.R.doc) do doc[k] = v end
  doc.takeover = opts and opts.takeover or nil
  doc.force_names = opts and opts.force_names or nil
  doc.drop_follow = opts and opts.drop_follow or nil
  self.last_sig = self.R.sig
  local problem = protocol.check_doc(doc)
  if problem then
    self.result = { ok = false, msg = problem, time = os.date("%H:%M:%S") }
  else
    self.sending_pid = self.S.project_id
    self.deps.net:start_sync(doc)
  end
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
  if res.timeout then self.last_sig = nil end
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
function M:drop_follow(ids) self:sync({ drop_follow = ids }) end

function M:keep_follow(id, now)
  self.S.keep_follow[id] = true
  self:changed(now)
end

function M:set_live(on, now)
  self.S.live = on
  if on then self.last_sig, self.live_base = nil, nil end
  self:changed(now)
end

function M:confirm(now)
  self.S._pending = nil
  self:changed(now)
end

function M:new_song(now)
  self.deps.settings.new_song(self.proj, self.S)
  self.last_sig, self.result = nil, nil
  self.generation = self.generation + 1
  self:changed(now)
end

-- Einmal pro Frame: Projektwechsel erkennen, entprellt neu analysieren, Live senden
function M:tick(now, proj, path, change_count)
  if tostring(proj) .. "|" .. tostring(path) ~= self.key then self:enter(proj, path) end
  if change_count ~= self.last_change then self.last_change, self.dirty_at = change_count, now end
  if (self.dirty_at and now - self.dirty_at > M.DEBOUNCE) or (self.S.live and now - self.last_analyze > M.LIVE_RECHECK) then
    self.dirty_at, self.last_analyze = nil, now
    self:analyze()
    if self.live_base and self.R.sig ~= self.live_base then self.live_base = nil end
    if self.S.live and not self.live_base and self.R.sig ~= self.last_sig then self:sync() end
  end
end

return M
