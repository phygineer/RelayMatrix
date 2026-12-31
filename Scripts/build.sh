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
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$OBJ"
cp "$ROOT/Sources/Info.plist" "$APP/Contents/Info.plist"
if [[ -f "$ROOT/Sources/AppIcon.icns" ]]; then
  cp "$ROOT/Sources/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
fi
cp "$ROOT/Scripts/virtual-mics.sh" "$APP/Contents/Resources/virtual-mics.sh"
chmod +x "$APP/Contents/Resources/virtual-mics.sh"
plutil -lint "$APP/Contents/Info.plist"
for src in DSP Router; do
  xcrun clang -std=c11 -O2 -arch arm64 -isysroot "$SDK" -mmacosx-version-min=14.2 \
      -Wall -Wextra -c "$ROOT/Engine/$src.c" -o "$OBJ/$src.o"
done
ENABLE_MCP="${ENABLE_MCP:-1}"
for arg in "$@"; do
  case "$arg" in
    --no-mcp) ENABLE_MCP=0 ;;
    --with-mcp) ENABLE_MCP=1 ;;
  esac
done

SWIFT_FLAGS=()
SWIFT_SOURCES=("$ROOT/Sources/AudioHardware.swift" "$ROOT/Sources/RouterModel.swift" "$ROOT/Sources/ActivityTools.swift" "$ROOT/Sources/RelayMatrixApp.swift")
FRAMEWORKS=(-framework CoreAudio -framework AudioToolbox -framework AVFoundation -framework AppKit -framework SwiftUI -framework Speech -framework UniformTypeIdentifiers)
if [[ "$ENABLE_MCP" == "1" ]]; then
  SWIFT_FLAGS+=(-D ENABLE_MCP)
  SWIFT_SOURCES+=("$ROOT/Sources/MCPServer.swift")
  FRAMEWORKS+=(-framework Network)
fi

xcrun swiftc -sdk "$SDK" -target arm64-apple-macosx14.2 -swift-version 5 -O -parse-as-library \
  ${SWIFT_FLAGS[@]+"${SWIFT_FLAGS[@]}"} \
  -import-objc-header "$ROOT/Engine/Router.h" \
  "${SWIFT_SOURCES[@]}" \
  "$OBJ/DSP.o" "$OBJ/Router.o" \
  "${FRAMEWORKS[@]}" \
  -o "$APP/Contents/MacOS/RelayMatrix"
# Local ad-hoc signing only, not a notarized distributable.
codesign --force --sign - "$APP"
codesign --verify --strict --verbose=2 "$APP"
echo "Built: $APP"
echo "Run: open \"$APP\""
