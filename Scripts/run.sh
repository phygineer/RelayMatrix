#!/bin/bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="$ROOT/build/Relay Matrix.app"
[[ -d "$APP" ]] || "$ROOT/Scripts/build.sh"
open "$APP"
