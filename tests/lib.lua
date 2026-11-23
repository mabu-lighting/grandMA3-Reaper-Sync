-- tests/lib.lua: Prüfhilfen für alle Testdateien
local T = { passed = 0, failed = 0 }
function T.check(c, msg)
  if c then T.passed = T.passed + 1 else T.failed = T.failed + 1; print("FAIL: " .. msg) end
end
function T.eq(a, b, msg)
  T.check(a == b, string.format("%s (erwartet %s, bekommen %s)", msg, tostring(b), tostring(a)))
end
return T
