#!/bin/bash
# ./build.sh        builds build/OneTrackpad.app and build/OneTrackpad.zip (Apple Silicon + Intel)
# ./build.sh test   builds and runs the tests
# ./build.sh bench  builds the delay-measuring tool, see Bench/run.sh
# Needs Apple's Command Line Tools and Rust.
set -euo pipefail
cd "$(dirname "$0")"
PATH="$PATH:$HOME/.cargo/bin"
export MACOSX_DEPLOYMENT_TARGET=13.0
# Keep the builder's home folder out of the paths Rust stores in the app.
export RUSTFLAGS="--remap-path-prefix=$HOME=~"
mkdir -p build
native=$(uname -m | sed 's/arm64/aarch64/')-apple-darwin

core() { cargo build --quiet --release --manifest-path core/Cargo.toml --target "$1"; }
swift() { swiftc -swift-version 5 -import-objc-header core/include/onetrackpad.h "$@"; }
lib() { echo "core/target/$1/release/libonetrackpad_core.a"; }

case "${1:-app}" in
test)
  cargo test --quiet --manifest-path core/Cargo.toml
  core "$native"
  swift -o build/tests Sources/{Geometry,Wire,Receiver,Controller}.swift Tests/main.swift "$(lib "$native")"
  exec build/tests
  ;;
bench)
  core "$native"
  swift -O -o build/bench Sources/{Geometry,Wire}.swift Bench/*.swift "$(lib "$native")"
  exec build/bench selftest
  ;;
app)
  app=build/OneTrackpad.app
  rm -rf "$app" build/OneTrackpad.zip
  mkdir -p "$app/Contents/MacOS"
  cp Info.plist "$app/Contents/"
  for arch in arm64 x86_64; do
    target=${arch/arm64/aarch64}-apple-darwin
    core "$target"
    swift -O -parse-as-library -target "$arch-apple-macos13.0" -o "build/$arch" Sources/*.swift "$(lib "$target")"
  done
  lipo -create build/arm64 build/x86_64 -output "$app/Contents/MacOS/OneTrackpad"
  rm build/arm64 build/x86_64
  codesign --force --sign - "$app"
  ditto -c -k --norsrc --noextattr --keepParent "$app" build/OneTrackpad.zip
  echo "Built $PWD/$app"
  ;;
*) echo "usage: ./build.sh [app|test|bench]"; exit 1 ;;
esac
