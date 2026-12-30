#!/bin/bash
# installer/build_pkg.sh             → dist/MA3-Timecode-Sync-<Version>.pkg (macOS, nur für den angemeldeten Benutzer)
# installer/build_pkg.sh --payload D → nur die Dateien nach D, so wie sie im Benutzerordner landen (für Tests)
#
# Aufbau im Benutzerordner (installer/scripts/postinstall und reaper/ma3ts/net.lua load_socket verlassen sich darauf):
#   Library/Application Support/REAPER/Scripts/grandMA3 TimecodeTools/   Script, ma3ts/, lib/ (LuaSocket),
#                                                                       grandMA3-Plugin/ (für „Auf USB-Stick speichern“)
#   Library/Application Support/MA3 Timecode Sync/                      grandMA3-Plugin/, README.md
set -euo pipefail
cd "$(dirname "$0")/.."
# Plugin enthält protocol.lua und die Version des Scripts (tools/embed_shared.lua); für Tests nur prüfen, nichts schreiben
if [ "${1:-}" = "--payload" ]; then lua tools/embed_shared.lua --check; else lua tools/embed_shared.lua >/dev/null; fi
VERSION=$(sed -n 's/^-- @version \(.*\)/\1/p' reaper/MA3_TimecodeSync.lua)

payload() { # $1 = Zielordner (entspricht dem Benutzerordner)
  local S="$1/Library/Application Support/REAPER/Scripts/grandMA3 TimecodeTools"
  local M="$1/Library/Application Support/MA3 Timecode Sync"
  mkdir -p "$S/ma3ts" "$S/lib/socket" "$S/grandMA3-Plugin" "$M/grandMA3-Plugin"
  cp reaper/MA3_TimecodeSync.lua "$S/"
  cp reaper/ma3ts/*.lua "$S/ma3ts/"
  cp installer/vendor/luasocket/socket.lua "$S/lib/"
  cp installer/vendor/luasocket/socket/core.so "$S/lib/socket/"
  cp installer/vendor/luasocket/LICENSE-LuaSocket.txt "$S/lib/"
  cp grandma3/ReaperSync.lua grandma3/ReaperSync.xml "$S/grandMA3-Plugin/"
  cp grandma3/ReaperSync.lua grandma3/ReaperSync.xml "$M/grandMA3-Plugin/"
  cp README.md "$M/README.md"
}

if [ "${1:-}" = "--payload" ]; then payload "$2"; exit 0; fi

ID="de.mabulighting.ma3timecodesync"
BUILD="dist/build"
rm -rf "$BUILD"
P="$BUILD/payload"
payload "$P"
find "$P" -name .DS_Store -delete
xattr -cr "$P"
COPYFILE_DISABLE=1 pkgbuild --root "$P" --identifier "$ID" --version "$VERSION" --install-location "/" \
  --scripts installer/scripts "$BUILD/core.pkg" >/dev/null
cat > "$BUILD/distribution.xml" <<XML
<?xml version="1.0" encoding="utf-8"?>
<installer-gui-script minSpecVersion="2">
  <title>MA3 Timecode Sync $VERSION</title>
  <welcome file="welcome.html" mime-type="text/html"/>
  <conclusion file="conclusion.html" mime-type="text/html"/>
  <domains enable_anywhere="false" enable_currentUserHome="true" enable_localSystem="false"/>
  <options customize="never" require-scripts="false" hostArchitectures="arm64,x86_64"/>
  <choices-outline><line choice="main"/></choices-outline>
  <choice id="main" title="MA3 Timecode Sync"><pkg-ref id="$ID"/></choice>
  <pkg-ref id="$ID" version="$VERSION" onConclusion="none">core.pkg</pkg-ref>
</installer-gui-script>
XML
OUT="dist/MA3-Timecode-Sync-$VERSION.pkg"
productbuild --distribution "$BUILD/distribution.xml" --resources installer/resources --package-path "$BUILD" "$OUT" >/dev/null
echo "$OUT"
