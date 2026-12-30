-- lua tests/run.lua   (aus dem Projektordner): alle Tests
package.path = "reaper/?.lua;tests/?.lua;" .. package.path
local T = require("lib")
local files = { "core_test", "artnet_test", "field_test", "protocol_test", "plugin_test", "net_test", "songs_test", "flags_test", "autostart_test", "plugin_files_test" }
for _, f in ipairs(arg[1] and { arg[1] } or files) do
  local before_p, before_f = T.passed, T.failed
  local ok, e = pcall(dofile, "tests/" .. f .. ".lua")
  if not ok then T.failed = T.failed + 1; print("ABBRUCH in " .. f .. ": " .. tostring(e)) end
  print(string.format("%-14s %4d ok, %d fehlgeschlagen", f, T.passed - before_p, T.failed - before_f))
end
print(string.format("%d Checks bestanden, %d fehlgeschlagen", T.passed, T.failed))
os.exit(T.failed == 0 and 0 or 1)
