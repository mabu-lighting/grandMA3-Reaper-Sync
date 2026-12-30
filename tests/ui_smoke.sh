#!/bin/bash
# bash tests/ui_smoke.sh   (aus dem Projektordner): Oberfläche in einer eigenen REAPER-Instanz zeichnen
# Braucht REAPER und ReaImGui. Eigener, leerer Ressourcen-Ordner: die eigene REAPER-Einrichtung bleibt unberührt.
set -u
cd "$(dirname "$0")/.."
APP=/Applications/REAPER.app/Contents/MacOS/REAPER
RES="$HOME/Library/Application Support/REAPER"
IMGUI=$(ls "$RES/UserPlugins/"reaper_imgui*.dylib 2>/dev/null | head -1)
if [ ! -x "$APP" ] || [ -z "$IMGUI" ]; then echo "REAPER oder ReaImGui fehlt"; exit 1; fi
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/res/UserPlugins"
cp "$IMGUI" "$TMP/res/UserPlugins/"
# ohne Lizenz und Installationsstand wartet REAPER beim Start auf einen Dialog
for f in reaper-license.rk reaper-reginfo2.ini reaper-install-rev.txt; do [ -f "$RES/$f" ] && cp "$RES/$f" "$TMP/res/"; done
# Start ohne Dialoge: kein Audiogerät (sonst fragt REAPER danach und wartet), keine Suche nach einer neuen Version
printf '%s\n' '[REAPER]' splashwnd=0 verchk=0 audiodriver=0 coreaudiobs=512 'coreaudioindevnew=<none>' \
  'coreaudiooutdevnew=<none>' > "$TMP/res/reaper.ini"
mkdir -p "$TMP/Volumes/STICK/grandMA3"
export MA3TS_UI_LOG="$TMP/log.txt" MA3TS_REPO="$PWD" MA3TS_VOLUMES="$TMP/Volumes"
"$APP" -newinst -nosplash -ignoreerrors -cfgfile "$TMP/res/reaper.ini" "$PWD/tests/ui_smoke.lua" >/dev/null 2>&1 &
pid=$!
for _ in $(seq 1 "${UI_WAIT:-90}"); do
  grep -q '^ENDE\|^LADEN' "$TMP/log.txt" 2>/dev/null && break
  sleep 1
done
sleep 1
kill "$pid" 2>/dev/null
cat "$TMP/log.txt" 2>/dev/null || echo "kein Protokoll (REAPER nicht gestartet?)"
grep -q '^ENDE .*, 0 Fehler' "$TMP/log.txt" 2>/dev/null
