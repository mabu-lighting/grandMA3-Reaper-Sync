#!/bin/bash
# bash tests/postinstall_test.sh   (aus dem Projektordner): Installer-Skript gegen einen leeren Benutzerordner
set -u
cd "$(dirname "$0")/.."
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
fail=0
check() { if eval "$1"; then echo "ok   $2"; else echo "FAIL $2"; fail=1; fi; }
# Wie der Installer: Dateien aus build_pkg.sh --payload, dann postinstall
install_into() { # $1 = Benutzerordner, $2 = "läuft" oder "aus" (REAPER)
  local home="$1" bin="$TMP/bin-$2"
  mkdir -p "$bin" "$home/Library/Application Support/REAPER/Scripts/grandMA3 TimecodeTools/ma3ts"
  printf '#!/bin/bash\nexit %s\n' "$([ "$2" = läuft ] && echo 0 || echo 1)" > "$bin/pgrep"; chmod +x "$bin/pgrep"
  touch "$home/Library/Application Support/REAPER/Scripts/grandMA3 TimecodeTools/ma3ts/auth.lua" # von Version 3.3
  bash installer/build_pkg.sh --payload "$home" || return 1
  PATH="$bin:$PATH" bash installer/scripts/postinstall x "$home"
}
H1="$TMP/h1"; mkdir -p "$H1/MALightingTechnology/gma3_library/datapools/plugins"
install_into "$H1" aus; built=$?
check "[ $built = 0 ]" "Dateien gebaut (Plugin- und Script-Version passen)"
KB="$H1/Library/Application Support/REAPER/reaper-kb.ini"
SD="$H1/Library/Application Support/REAPER/Scripts/grandMA3 TimecodeTools"
check "[ -f '$SD/MA3_TimecodeSync.lua' ] && grep -q 'grandMA3 TimecodeTools/MA3_TimecodeSync.lua' '$KB'" "Aktion zeigt auf das installierte Script"
check "[ -f '$SD/lib/socket.lua' ] && [ -f '$SD/lib/socket/core.so' ]" "LuaSocket dort, wo net.load_socket sucht (lib/ neben dem Script)"
check "[ -f '$SD/ma3ts/protocol.lua' ] && [ -f '$SD/ma3ts/songs.lua' ]" "Module neben dem Script"
check "[ -f '$SD/grandMA3-Plugin/ReaperSync.lua' ] && [ -f '$SD/grandMA3-Plugin/ReaperSync.xml' ]" "MA-Plugin neben dem Script (Auf USB-Stick speichern)"
check "grep -q 'RS__MA3TimecodeSync' '$KB'" "REAPER beendet: Aktion angelegt"
check "[ -f '$H1/MALightingTechnology/gma3_library/datapools/plugins/ReaperSync.lua' ]" "onPC vorhanden: Plugin kopiert"
check "[ ! -f '$H1/Library/Application Support/REAPER/Scripts/grandMA3 TimecodeTools/ma3ts/auth.lua' ]" "veraltete auth.lua entfernt"
install_into "$H1" aus
check "[ \$(grep -c 'RS__MA3TimecodeSync' '$KB') = 1 ]" "zweite Installation: Aktion nicht doppelt"
H2="$TMP/h2"; mkdir -p "$H2"
install_into "$H2" läuft
check "[ ! -f '$H2/Library/Application Support/REAPER/reaper-kb.ini' ]" "REAPER läuft: reaper-kb.ini unberührt"
check "[ -f '$H2/Library/Application Support/MA3 Timecode Sync/action-not-registered' ]" "REAPER läuft: vermerkt"
check "grep -q 'ReaImGui fehlt' '$H2/Library/Application Support/MA3 Timecode Sync/install.log'" "fehlendes ReaImGui im Protokoll"
exit $fail
