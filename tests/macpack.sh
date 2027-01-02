#!/bin/bash
# macpack.sh <package .zip> <program for tests> <folder>: does the package for Macs have all it needs? On GitHub, where the program of the package does not start because that Mac is a virtual
# one. A program for tests starts a device with the image and the window of the package, once without a window and once with it. The pictures go into the folder.
set -e
Z=$(realpath "$1"); P=$(realpath "$2"); mkdir -p "$3"; O=$(realpath "$3"); T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
unzip -q -d "$T" "$Z"; D=$(echo "$T"/tinydroid-macos-*); cd "$D"
for f in tinydroid TinyDroidWindow libEGL.dylib libGLESv2.dylib; do codesign -v "$f"; done
otool -L tinydroid TinyDroidWindow ./*.dylib | grep $'\t' | grep -vE '^\t(/usr/lib/|/System/Library/|@rpath/lib(EGL|GLESv2)\.dylib)' && { echo "it needs something that a Mac does not have"; exit 1; } || true
./TinyDroidWindow --test
r=0; ./tinydroid --serve 0 || r=$?; [ $r = 3 ] || { echo "code $r"; exit 1; }
"$P" --sys image --data "$T/a" --no-adb --script "until Home 30000; idle 5000; shot $O/home.png; mem" | tail -5
[ -s "$O/home.png" ]
TINYDROID_WINDOW=$D/TinyDroidWindow "$P" --sys image --data "$T/b" --no-adb > "$O/window.log" 2>&1 & p=$!
sleep 20; kill -0 $p || { echo "it has ended"; cat "$O/window.log"; exit 1; }
screencapture -x "$O/window.png"; ps -o rss=,comm= -p "$p" -p "$(pgrep -f "$D/TinyDroidWindow" | head -1)"; kill $p; wait $p || true
