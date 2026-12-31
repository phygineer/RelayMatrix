#!/bin/bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
[[ "$(uname -s)" == Darwin ]] || { echo "Build requires macOS 14.2+ and Apple Command Line Tools." >&2; exit 1; }
[[ "$(uname -m)" == arm64 ]] || { echo "This project targets Apple Silicon. Run Terminal natively, not in Rosetta." >&2; exit 1; }
SDK="$(xcrun --sdk macosx --show-sdk-path)"
OUT="$ROOT/build"
APP="$OUT/Relay Matrix.app"
OBJ="$OUT/obj"
mkdir -p "$APP/Contents/MacOS" "$OBJ"
cp "$ROOT/Sources/Info.plist" "$APP/Contents/Info.plist"
plutil -lint "$APP/Contents/Info.plist"
for src in DSP Router; do
  xcrun clang -std=c11 -O2 -arch arm64 -isysroot "$SDK" -mmacosx-version-min=14.2 \
      -Wall -Wextra -c "$ROOT/Engine/$src.c" -o "$OBJ/$src.o"
done
xcrun swiftc -sdk "$SDK" -target arm64-apple-macosx14.2 -swift-version 5 -O -parse-as-library \
  -import-objc-header "$ROOT/Engine/Router.h" \
  "$ROOT/Sources/AudioHardware.swift" "$ROOT/Sources/RouterModel.swift" "$ROOT/Sources/RelayMatrixApp.swift" \
  "$OBJ/DSP.o" "$OBJ/Router.o" \
  -framework CoreAudio -framework AudioToolbox -framework AVFoundation -framework AppKit -framework SwiftUI \
  -o "$APP/Contents/MacOS/RelayMatrix"
# Local ad-hoc signing only, not a notarized distributable.
codesign --force --sign - "$APP"
codesign --verify --strict --verbose=2 "$APP"
echo "Built: $APP"
echo "Run: open \"$APP\""
