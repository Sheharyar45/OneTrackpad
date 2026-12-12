#!/bin/bash
# ./build.sh        builds build/OneTrackpad.app and build/OneTrackpad.zip (Apple Silicon + Intel)
# ./build.sh test   builds and runs the tests
# ./build.sh bench  builds the delay-measuring tool, see Bench/run.sh
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p build
if [[ "${1:-}" == test ]]; then
  swiftc -swift-version 5 -o build/tests Sources/{Geometry,Wire,Receiver,Controller}.swift Tests/main.swift
  exec build/tests
fi
if [[ "${1:-}" == bench ]]; then
  PATH="$PATH:$HOME/.cargo/bin" cargo build --release --manifest-path core/Cargo.toml
  swiftc -O -swift-version 5 -import-objc-header core/include/onetrackpad.h -o build/bench \
    Sources/{Geometry,Wire}.swift Bench/*.swift core/target/release/libonetrackpad_core.a
  exec build/bench selftest
fi
app=build/OneTrackpad.app
rm -rf "$app" build/OneTrackpad.zip
mkdir -p "$app/Contents/MacOS"
cp Info.plist "$app/Contents/"
for arch in arm64 x86_64; do
  swiftc -O -swift-version 5 -parse-as-library -target "$arch-apple-macos13.0" -o "build/$arch" Sources/*.swift
done
lipo -create build/arm64 build/x86_64 -output "$app/Contents/MacOS/OneTrackpad"
rm build/arm64 build/x86_64
codesign --force --sign - "$app"
ditto -c -k --norsrc --noextattr --keepParent "$app" build/OneTrackpad.zip
echo "Built $PWD/$app"
