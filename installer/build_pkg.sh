#!/bin/bash
# Baut dist/MA3-Timecode-Sync-<Version>.pkg (Installer für macOS, nur für den angemeldeten Benutzer)
set -euo pipefail
cd "$(dirname "$0")/.."
VERSION=$(sed -n 's/^local VERSION = "\(.*\)"/\1/p' grandma3/ReaperSync.lua)
ID="de.mabulighting.ma3timecodesync"
BUILD="dist/build"
rm -rf "$BUILD"
P="$BUILD/payload"
S="$P/Library/Application Support/REAPER/Scripts/grandMA3 TimecodeTools"
M="$P/Library/Application Support/MA3 Timecode Sync"
mkdir -p "$S/ma3ts" "$S/lib/socket" "$M/grandMA3-Plugin"
cp reaper/MA3_TimecodeSync.lua "$S/"
cp reaper/ma3ts/*.lua "$S/ma3ts/"
cp installer/vendor/luasocket/socket.lua "$S/lib/"
cp installer/vendor/luasocket/socket/core.so "$S/lib/socket/"
cp installer/vendor/luasocket/LICENSE-LuaSocket.txt "$S/lib/"
cp grandma3/ReaperSync.lua grandma3/ReaperSync.xml "$M/grandMA3-Plugin/"
cp README.md "$M/README.md"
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
