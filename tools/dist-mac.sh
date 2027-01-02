#!/bin/bash
# dist-mac.sh <Linux package .tar.xz> <own.zip> <out.zip>: the version for Macs with the processor of this one, ready to run. The image is that of the Linux package, and own.zip is what
# tools/dist.sh has left in target/. Everything that runs is compiled here: the program, its window, and ANGLE from its source (tools/angle.py).
set -e
cd "$(dirname "$0")/.."; L=$(realpath "$1"); export TINYDROID_OWN=$(realpath "$2"); O=$(cd "$(dirname "$3")" && pwd)/$(basename "$3"); A=$(uname -m); T=$(mktemp -d); D=$T/tinydroid-macos-$A
# the oldest macOS that all of it is compiled for, ANGLE too
export MACOSX_DEPLOYMENT_TARGET=11.0
H=$(rustc -vV | sed -n 's/^host: //p')
cargo build --locked --release -p tinydroid --no-default-features --config "target.$H.rustflags=['--remap-path-prefix=${CARGO_HOME:-$HOME/.cargo}/registry/src=/cargo']"
mkdir "$D"; tar -C "$D" --strip-components 1 -xf "$L"
# (the file system of a Mac takes names that differ only in their case for one)
[ "$(tar -tf "$L" | wc -l)" -eq "$(find "$D" | wc -l)" ] || { echo "some files of the image are missing"; exit 1; }
cp target/release/tinydroid README.md LICENSE NOTICE "$D/"
xcrun swiftc -O -target "$A-apple-macos$MACOSX_DEPLOYMENT_TARGET" tools/TinyDroidWindow.swift -o "$D/TinyDroidWindow"
python3 -B tools/angle.py "$A" "$D"
# nobody has signed it. Apple silicon wants a signature all the same, and one that names nobody is enough
for f in tinydroid TinyDroidWindow libEGL.dylib libGLESv2.dylib; do codesign --force -s - "$D/$f"; lipo "$D/$f" -verify_arch "$A"; xcrun vtool -show-build "$D/$f" | grep -q "minos $MACOSX_DEPLOYMENT_TARGET" || { echo "$f is for a newer macOS"; exit 1; }; done
# (zip takes options out of a variable that is called ZIP, and makes another file then)
unset ZIP ZIPOPT; rm -f "$O"; (cd "$T" && find "${D##*/}" | LC_ALL=C sort | zip -q -9 -X -y -@ "$O"); [ "$(unzip -Z1 "$O" | wc -l)" -eq "$(find "$D" | wc -l)" ] || { echo "the package is not complete"; exit 1; }
rm -rf "$T"; ls -la "$O"
