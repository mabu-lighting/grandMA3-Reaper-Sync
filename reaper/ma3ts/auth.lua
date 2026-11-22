-- ma3ts/auth.lua
-- Gemeinsamer Schlüssel für den UDP-Verkehr zwischen Reaper und grandMA3 (reines Lua 5.3+).
-- Das grandMA3-Plugin enthält eine Kopie dieses Codes (Abschnitt "Schlüssel"); beide müssen gleich bleiben.
--
-- Paket mit Schlüssel:  "RS1 <HMAC-SHA256 als Hex> <JSON>"
--   Im JSON stehen zusätzlich s = Sitzung des Absenders, c = Zähler des Absenders, p = Sitzung des Empfängers.
--   * Ohne den Schlüssel lässt sich kein gültiges Paket bauen.
--   * Jeder Zähler gilt nur einmal (Fenster von WINDOW Paketen, auch bei vertauschter Reihenfolge).
--   * p bindet ein Paket an die aktuelle Sitzung des Empfängers: Nach einem Neustart sind alte Pakete wertlos.
-- Ohne Schlüssel (key = "") bleibt alles reines JSON wie bisher.

local M = {}

M.PREFIX = "RS1 "
M.WINDOW = 512

local MASK = 0xffffffff
local K = {
  0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
  0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
  0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
  0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
  0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
  0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
  0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
  0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
}

-- SHA-256 als 32 Bytes
function M.sha256(msg)
  local len = #msg
  msg = msg .. "\128" .. string.rep("\0", (55 - len) % 64) .. string.pack(">I8", len * 8)
  local h0, h1, h2, h3 = 0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a
  local h4, h5, h6, h7 = 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19
  local w = {}
  for pos = 1, #msg, 64 do
    for i = 1, 16 do w[i] = string.unpack(">I4", msg, pos + (i - 1) * 4) end
    for i = 17, 64 do
      local x, y = w[i - 15], w[i - 2]
      local s0 = (((x >> 7) | (x << 25)) ~ ((x >> 18) | (x << 14)) ~ (x >> 3)) & MASK
      local s1 = (((y >> 17) | (y << 15)) ~ ((y >> 19) | (y << 13)) ~ (y >> 10)) & MASK
      w[i] = (w[i - 16] + s0 + w[i - 7] + s1) & MASK
    end
    local a, b, c, d, e, f, g, h = h0, h1, h2, h3, h4, h5, h6, h7
    for i = 1, 64 do
      local S1 = (((e >> 6) | (e << 26)) ~ ((e >> 11) | (e << 21)) ~ ((e >> 25) | (e << 7))) & MASK
      local ch = (e & f) ~ (~e & g)
      local t1 = (h + S1 + ch + K[i] + w[i]) & MASK
      local S0 = (((a >> 2) | (a << 30)) ~ ((a >> 13) | (a << 19)) ~ ((a >> 22) | (a << 10))) & MASK
      local maj = (a & b) ~ (a & c) ~ (b & c)
      local t2 = (S0 + maj) & MASK
      h, g, f, e, d, c, b, a = g, f, e, (d + t1) & MASK, c, b, a, (t1 + t2) & MASK
    end
    h0, h1, h2, h3 = (h0 + a) & MASK, (h1 + b) & MASK, (h2 + c) & MASK, (h3 + d) & MASK
    h4, h5, h6, h7 = (h4 + e) & MASK, (h5 + f) & MASK, (h6 + g) & MASK, (h7 + h) & MASK
  end
  return string.pack(">I4I4I4I4I4I4I4I4", h0, h1, h2, h3, h4, h5, h6, h7)
end

local function hex(s) return (s:gsub(".", function(ch) return string.format("%02x", ch:byte()) end)) end
function M.sha256_hex(msg) return hex(M.sha256(msg)) end

local function xor_pad(key, byte)
  local t = {}
  for i = 1, 64 do t[i] = string.char(((key:byte(i) or 0) ~ byte) & 0xff) end
  return table.concat(t)
end

-- HMAC-SHA256 als Hex (RFC 2104)
function M.hmac_hex(key, msg)
  if #key > 64 then key = M.sha256(key) end
  return hex(M.sha256(xor_pad(key, 0x5c) .. M.sha256(xor_pad(key, 0x36) .. msg)))
end

-- Vergleich ohne frühen Abbruch
local function same(a, b)
  if #a ~= #b then return false end
  local d = 0
  for i = 1, #a do d = d | (a:byte(i) ~ b:byte(i)) end
  return d == 0
end

-- Zustand einer Seite: eigener Schlüssel, eigene Sitzung, eigener Zähler, Zählerfenster je Gegenstelle
function M.new(key, seed)
  local src = table.concat({ tostring(seed), tostring(os.time()), tostring(os.clock()), tostring({}), tostring(math.random()) }, "|")
  return { key = key or "", sid = M.sha256_hex(src):sub(1, 16), ctr = 0, peers = {}, npeers = 0 }
end

-- Nachricht (Tabelle) → Paket. peer = Sitzung des Empfängers. dry = nur messen (Zähler bleibt).
function M.pack(st, json, msg, peer, dry)
  if st.key == "" then return json.encode(msg) end
  local c = st.ctr + 1
  if not dry then st.ctr = c end
  msg.s, msg.c, msg.p = st.sid, c, peer or ""
  local body = json.encode(msg)
  msg.s, msg.c, msg.p = nil, nil, nil
  return M.PREFIX .. M.hmac_hex(st.key, body) .. " " .. body
end

-- Paket → Nachricht oder nil, Grund, Hinweis
--   Gründe: "json" (unlesbar), "unsigned" (ohne Schlüssel gesendet), "bad_mac" (falscher Schlüssel oder verändert),
--           "replay" (Zähler schon benutzt oder zu alt), "auth" (Hinweis der Gegenstelle zum Schlüssel)
--   Hinweis: die unsignierte Nachricht (nur zur Anzeige, nie zum Ausführen)
function M.unpack(st, json, data)
  local signed = data:sub(1, #M.PREFIX) == M.PREFIX
  local mac, body
  if signed then
    mac = data:sub(#M.PREFIX + 1, #M.PREFIX + 64)
    body = data:sub(#M.PREFIX + 66)
  end
  if st.key == "" then
    -- ohne eigenen Schlüssel: alles annehmen wie bisher (Signatur lässt sich nicht prüfen)
    local ok, m = pcall(json.decode, signed and body or data)
    if ok and type(m) == "table" then return m end
    return nil, "json"
  end
  if not signed then
    local ok, m = pcall(json.decode, data)
    m = (ok and type(m) == "table") and m or nil
    if m and m.t == "auth" then return nil, "auth", m end
    return nil, "unsigned", m
  end
  if not same(mac, M.hmac_hex(st.key, body)) then
    local ok, m = pcall(json.decode, body)
    return nil, "bad_mac", (ok and type(m) == "table") and m or nil
  end
  local ok, m = pcall(json.decode, body)
  if not ok or type(m) ~= "table" then return nil, "json" end
  local s, c = m.s, tonumber(m.c)
  if type(s) ~= "string" or not c or c ~= math.floor(c) or c < 1 then return nil, "json" end
  local pr = st.peers[s]
  if not pr then
    if st.npeers >= 32 then st.peers, st.npeers = {}, 0 end
    pr = { max = 0, seen = {} }
    st.peers[s], st.npeers = pr, st.npeers + 1
  end
  if c <= pr.max - M.WINDOW or pr.seen[c] then return nil, "replay" end
  pr.seen[c] = true
  if c > pr.max then
    pr.max = c
    if c % 128 == 0 then for k in pairs(pr.seen) do if k <= c - M.WINDOW then pr.seen[k] = nil end end end
  end
  return m
end

return M
