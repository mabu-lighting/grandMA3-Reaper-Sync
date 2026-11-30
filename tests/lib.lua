-- tests/lib.lua: Prüfhilfen für alle Testdateien
local T = { passed = 0, failed = 0 }
function T.check(c, msg)
  if c then T.passed = T.passed + 1 else T.failed = T.failed + 1; print("FAIL: " .. msg) end
end
function T.eq(a, b, msg)
  T.check(a == b, string.format("%s (erwartet %s, bekommen %s)", msg, tostring(b), tostring(a)))
end

-- Nennt der Text jedes Stück (Zahl, ID, Name) als ganzes Wort? "3" passt nicht in "13" und nicht in "3.1".
local function has_token(text, tok)
  local from = 1
  while true do
    local a, b = text:find(tok, from, true)
    if not a then return false end
    local before, after = text:sub(a - 1, a - 1), text:sub(b + 1, b + 2)
    if not before:match("[%w%.]") and not after:match("^%w") and not after:match("^%.%d") then return true end
    from = a + 1
  end
end
function T.mentions(text, ...)
  if type(text) ~= "string" then return false end
  for _, tok in ipairs({ ... }) do if not has_token(text, tostring(tok)) then return false end end
  return true
end
return T
