#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
echo "Close apps using RelayMic inputs. This test sends live mic audio to both devices and plays soft test tones."
mkdir -p build
swiftc Tests/player.swift -o build/player
for src in Router DSP; do
  clang -O2 -c "Engine/$src.c" -o "build/$src.o"
done
a=build/Probe.app
mkdir -p "$a/Contents/MacOS"
cp Sources/Info.plist "$a/Contents/"
plutil -replace CFBundleIdentifier -string org.audiorelay.localprobe "$a/Contents/Info.plist"
plutil -replace CFBundleDisplayName -string "Relay Matrix Test" "$a/Contents/Info.plist"
swiftc -parse-as-library -import-objc-header Engine/Router.h Sources/{AudioHardware,RouterModel}.swift Tests/live.swift build/{Router,DSP}.o -framework AudioToolbox -o "$a/Contents/MacOS/RelayMatrix"
codesign -fs - "$a"
: > build/live
open -W --stdout "$PWD/build/live" --stderr "$PWD/build/liveerr" "$a"
cat build/live build/liveerr
grep -q '^PASS: live mix-minus' build/live
