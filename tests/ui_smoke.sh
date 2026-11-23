#!/bin/bash
# bash tests/ui_smoke.sh   (aus dem Projektordner): Oberfläche in einer eigenen REAPER-Instanz zeichnen
# Braucht REAPER und ReaImGui. Eigener, leerer Ressourcen-Ordner: die eigene REAPER-Einrichtung bleibt unberührt.
# REAPER fragt beim ersten Start nach einem Audiogerät: mit "No" antworten, dann läuft der Test weiter.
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
printf '[REAPER]\nsplashwnd=0\naudiodriver=0\n' > "$TMP/res/reaper.ini"
export MA3TS_UI_LOG="$TMP/log.txt" MA3TS_REPO="$PWD"
"$APP" -newinst -nosplash -ignoreerrors -cfgfile "$TMP/res/reaper.ini" "$PWD/tests/ui_smoke.lua" >/dev/null 2>&1 &
pid=$!
for _ in $(seq 1 90); do
  grep -q '^ENDE\|^LADEN' "$TMP/log.txt" 2>/dev/null && break
  sleep 1
done
sleep 1
kill "$pid" 2>/dev/null
cat "$TMP/log.txt" 2>/dev/null || echo "kein Protokoll (REAPER nicht gestartet?)"
grep -q '^ENDE .*, 0 Fehler' "$TMP/log.txt" 2>/dev/null
