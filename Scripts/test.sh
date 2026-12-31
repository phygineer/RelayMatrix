#!/bin/bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
"${CC:-cc}" -std=c11 -O2 -Wall -Wextra -Werror "$ROOT/Engine/DSP.c" "$ROOT/Tests/test_dsp.c" -lm -o "$TMP/dsp-test"
"$TMP/dsp-test"
for file in "$ROOT"/Scripts/*.sh; do bash -n "$file"; done
echo "Shell syntax checks passed."
if [[ "$(uname -s)" == Darwin ]]; then
  cd "$ROOT"
  xcrun clang -std=c11 -c Engine/Router.c -o "$TMP/router.o"
  xcrun clang -std=c11 -c Engine/DSP.c -o "$TMP/dsp.o"
  xcrun swiftc -D ROUTER_TESTS -parse-as-library -import-objc-header Engine/Router.h \
    Sources/{AudioHardware,RouterModel}.swift Tests/model.swift "$TMP"/*.o \
    -framework AudioToolbox -o "$TMP/model"
  "$TMP/model"
  if [[ -d build/virtual-mics/RelayMic02.driver ]]; then
    xcrun clang Tests/driver.c -framework CoreFoundation -o "$TMP/drivers"
    "$TMP/drivers" build/virtual-mics/RelayMic01.driver/Contents/MacOS/RelayMic01 \
      build/virtual-mics/RelayMic02.driver/Contents/MacOS/RelayMic02
  fi
fi
