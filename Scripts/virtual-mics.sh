#!/bin/bash
# Builds independent, GPLv3 two-channel HAL plugins from BlackHole's source.
# No system modifications until the explicitly requested install/uninstall step.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
HAL="/Library/Audio/Plug-Ins/HAL"
OUT="$ROOT/build/virtual-mics"
TAG="v0.6.1"
COMMIT="4fdd55ca3dcd5207caa57ccafa09587d28669fa9"
UPSTREAM="https://github.com/ExistentialAudio/BlackHole.git"
mode="${1:-help}"
count="${2:-2}"
usage() {
  cat <<'TXT'
Usage: ./Scripts/virtual-mics.sh <build|install|uninstall|add|remove|reload|list> [count|slot]
  build N       Build N separate stereo loopback drivers locally (no sudo).
  install N     Build and install RelayMic01 ... RelayMicNN (1–12); explicit sudo.
  uninstall N   Remove only RelayMic01 ... RelayMicNN owned by this project.
  add [slot]    Build and install a single RelayMic slot (1–12, default next free).
  remove <slot> Remove a single RelayMic slot (1–12).
  reload        Restart coreaudiod so installed/removed HAL drivers take effect immediately.
  list          List this project's installed drivers.
Reboot (or run reload) after installing or removing drivers. This does NOT change your system
defaults or uninstall any existing BlackHole devices. Apple’s Command Line Tools package is required
to build drivers; the source is downloaded from the official repository.
TXT
}
[[ "$mode" != help && "$mode" != -h && "$mode" != --help ]] || { usage; exit 0; }
[[ "$(uname -s)" == Darwin && "$(uname -m)" == arm64 ]] || { echo "An Apple Silicon Mac is required." >&2; exit 1; }
name_for() { printf 'RelayMic%02d' "$1"; }
id_for() { printf 'com.phygineer.relaymatrix.virtual.%02d' "$1"; }
read_id() { /usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$1/Contents/Info.plist"; }
if [[ "$mode" == reload ]]; then
  sudo /usr/bin/killall -9 coreaudiod 2>/dev/null || true
  echo "Reloaded coreaudiod."
  exit 0
fi
if [[ "$mode" == list ]]; then
  for i in {1..12}; do
    name="$(name_for "$i")"; path="$HAL/$name.driver"
    if [[ -d "$path" ]] && [[ "$(read_id "$path" 2>/dev/null || true)" == "$(id_for "$i")" ]]; then echo "$path"; fi
  done
  exit 0
fi
if [[ "$mode" == remove ]]; then
  slot="${2:-}"
  [[ "$slot" =~ ^([1-9]|1[0-2])$ ]] || { echo "Slot must be 1 through 12." >&2; exit 1; }
  name="$(name_for "$slot")"; dest="$HAL/$name.driver"; id="$(id_for "$slot")"
  if [[ -e "$dest" || -L "$dest" ]]; then
    [[ ! -L "$dest" && "$(read_id "$dest" 2>/dev/null || true)" == "$id" ]] || { echo "Refusing to remove unexpected bundle: $dest" >&2; exit 1; }
    sudo /bin/rm -rf "$dest"
    echo "Removed $dest"
  else
    echo "Not installed: $dest"
  fi
  exit 0
fi
if [[ "$mode" == add ]]; then
  slot="${2:-}"
  if [[ -z "$slot" ]]; then
    for i in {1..12}; do
      if [[ ! -d "$HAL/$(name_for "$i").driver" ]]; then slot="$i"; break; fi
    done
    [[ -n "$slot" ]] || { echo "All 12 RelayMic slots are already installed." >&2; exit 1; }
  fi
  [[ "$slot" =~ ^([1-9]|1[0-2])$ ]] || { echo "Slot must be 1 through 12." >&2; exit 1; }
  name="$(name_for "$slot")"; id="$(id_for "$slot")"; dest="$HAL/$name.driver"
  if [[ -d "$dest" ]]; then echo "Already installed: $dest"; exit 0; fi
  if [[ ! -d "$OUT/$name.driver" ]]; then
    "$0" build "$slot"
  fi
  sudo mkdir -p "$HAL"
  sudo ditto "$OUT/$name.driver" "$dest"
  sudo chown -R root:wheel "$dest"
  sudo chmod -R go-w "$dest"
  codesign --verify --strict "$dest"
  echo "Installed $dest"
  exit 0
fi
[[ "$count" =~ ^([1-9]|1[0-2])$ ]] || { echo "Count must be 1 through 12." >&2; exit 1; }
if [[ "$mode" == uninstall ]]; then
  echo "Close voice/audio apps and select a normal physical mic/output before removal."
  for ((i=1;i<=count;i++)); do
    name="$(name_for "$i")"; dest="$HAL/$name.driver"; id="$(id_for "$i")"
    if [[ -e "$dest" || -L "$dest" ]]; then
      [[ ! -L "$dest" && "$(read_id "$dest" 2>/dev/null || true)" == "$id" ]] || { echo "Refusing to remove unexpected bundle: $dest" >&2; exit 1; }
      sudo /bin/rm -rf "$dest"
      echo "Removed $dest"
    fi
  done
  echo "Reboot the Mac to unload the removed drivers."
  exit 0
fi
[[ "$mode" == build || "$mode" == install ]] || { usage; exit 1; }
xcrun clang --version
mkdir -p "$OUT"
TMP="$(mktemp -d "$OUT/work.XXXXXXXX")"
trap 'rm -rf "$TMP"' EXIT
git clone --depth 1 --branch "$TAG" "$UPSTREAM" "$TMP/source"
revision="$(git -C "$TMP/source" rev-parse HEAD)"
[[ "$revision" == "$COMMIT" ]] || { echo "Unexpected upstream tag revision: $revision" >&2; exit 1; }
echo "Building upstream BlackHole $TAG ($revision). Review upstream GPLv3 source at $UPSTREAM."
for ((i=1;i<=count;i++)); do
  name="$(name_for "$i")"; id="$(id_for "$i")"
  product="$TMP/product-$i"; mkdir -p "$product"
  # Unique driver name produces distinct BlackHole device, box and model UIDs.
  # A separate plugin binary is required for each independent ring; do not expose
  # a mirrored second endpoint of the same plugin (it would share audio).
  src="$TMP/source/BlackHole"
  bundle="$product/$name.driver"
  mkdir -p "$bundle/Contents/MacOS" "$bundle/Contents/Resources"
  cp "$src/BlackHole.icns" "$bundle/Contents/Resources/"
  # Give each factory a stable UUID as well as a distinct bundle ID.
  sed -e 's/${EXECUTABLE_NAME}/'"$name"'/g' -e 's/${PRODUCT_NAME}/'"$name"'/g' \
      -e 's/$(PRODUCT_BUNDLE_IDENTIFIER)/'"$id"'/g' -e 's/$(MARKETING_VERSION)/0.6.1/g' \
      -e "s/e395c745-4eea-4d94-bb92-46224221047c/af39ffe1-c744-4f0e-82ac-7e21961308${name#RelayMic}/g" \
      "$src/BlackHole.plist" > "$bundle/Contents/Info.plist"
  plutil -lint "$bundle/Contents/Info.plist"
  xcrun clang -bundle -arch arm64 -mmacosx-version-min=14.2 -O2 -fblocks \
    -DkDriver_Name="\"$name\"" -DkPlugIn_BundleID="\"$id\"" -DkNumber_Of_Channels=2 \
    -DkDevice_IsHidden=false -DkDevice_HasInput=true -DkDevice_HasOutput=true -DkDevice2_IsHidden=true \
    "$src/BlackHole.c" -framework CoreAudio -framework CoreFoundation -framework Accelerate \
    -o "$bundle/Contents/MacOS/$name"
  [[ "$(read_id "$bundle")" == "$id" ]] || { echo "Unexpected built identifier, refusing to install." >&2; exit 1; }
  executable="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$bundle/Contents/Info.plist")"
  binary="$bundle/Contents/MacOS/$executable"
  strings "$binary" > "$TMP/strings-$i.txt"
  grep -Eq "${name}.*_UID" "$TMP/strings-$i.txt" || { echo "A name-specific UID string is missing in the driver. Refusing to install." >&2; exit 1; }
  codesign --force --sign - "$bundle"
  codesign --verify --strict "$bundle"
  output="$OUT/$name.driver"
  if [[ -e "$output" || -L "$output" ]]; then
    [[ ! -L "$output" && "$(read_id "$output" 2>/dev/null || true)" == "$id" ]] || { echo "Unexpected existing local bundle: $output" >&2; exit 1; }
    rm -rf "$output"
  fi
  ditto "$bundle" "$output"
  echo "Built $output"
done
printf '%s %s\n' "$TAG" "$revision" > "$OUT/UPSTREAM_VERSION.txt"
if [[ "$mode" == build ]]; then exit 0; fi
echo "Admin authorization installs these local audio drivers into $HAL."
echo "Existing drivers with identical project IDs are left alone; unexpected collisions abort."
# Preflight every destination before privileged changes.
for ((i=1;i<=count;i++)); do
  name="$(name_for "$i")"; dest="$HAL/$name.driver"; id="$(id_for "$i")"
  if [[ -e "$dest" || -L "$dest" ]]; then
    [[ ! -L "$dest" && "$(read_id "$dest" 2>/dev/null || true)" == "$id" ]] || { echo "Unexpected installed bundle: $dest" >&2; exit 1; }
  fi
done
sudo -v
sudo mkdir -p "$HAL"
for ((i=1;i<=count;i++)); do
  name="$(name_for "$i")"; dest="$HAL/$name.driver"
  if [[ -e "$dest" || -L "$dest" ]]; then echo "Already installed: $dest"; continue; fi
  sudo ditto "$OUT/$name.driver" "$dest"
  sudo chown -R root:wheel "$dest"
  sudo chmod -R go-w "$dest"
  codesign --verify --strict "$dest"
  echo "Installed $dest"
done
echo "Reboot to load all new virtual devices; open Audio MIDI Setup and verify distinct RelayMic devices."
