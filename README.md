# Relay Matrix — local macOS audio patchbay

**Version 0.1.0 · Apple Silicon · macOS 14.2 or newer** · **[User Guide &amp; MCP Docs](https://phygineer.github.io/RelayMatrix/)** · **[Download Releases](https://github.com/phygineer/RelayMatrix/releases)**

A native SwiftUI audio router, not tied to any specific assistant or application. Select multiple microphones, input devices, and outgoing application-audio streams, then route their mixes independently to speakers, headphones, audio interfaces, and virtual microphones.

This source project includes the application, Core Audio routing engine, portable DSP tests and scripts that build/install independent virtual audio endpoints. It does not include a prebuilt signed application or a third-party driver binary. Tested on an Apple Silicon Mac mini with AirPods and two independently installed RelayMic drivers. See [validation results](Tests/VALIDATION.md) for the tested paths and remaining hardware checks.

![Relay Matrix native macOS routing matrix](Docs/matrix.png)

## What you can do

- **Native macOS 5-Tab Workspace (`Matrix | Apps | Activity | Relays | Setup`) + Menu Bar Mini-Widget:**
  - **Matrix:** Crisp macOS hairline routing grid with `.mini` switches, sliders, live peak meters, real `.app` icons, per-column master faders/mutes, and mix-minus exclusions.
  - **Apps (Application Picker):** Pick any running audio app to plug inputs into its virtual mic (auto-applying mix-minus), route its audio out, mute direct playback, or enable/disable all sends in one click.
  - **Activity & Live Widgets:** 3 toggleable live telemetry widgets (Signal & Routes, Engine Health, Speech & Control), filterable Event Log, and optional **100% on-device Transcription History** (`Speech.framework`).
  - **Relays (In-App Relay Manager):** Create (`RelayMic01`–`RelayMic12`), inspect, remove, and reload Core Audio HAL virtual microphones directly inside the app with macOS admin prompts—no reboot required.
  - **Setup (Permissions & Local MCP):** Unified permissions readiness panel (Microphone, System Audio Recording, Virtual Mics) plus an optional **Local MCP Server** (`127.0.0.1:47621`, off by default) for AI assistant control.
  - **Menu Bar Live Widget:** Instant status, Start/Pause/Stop, and Transcription toggle from the macOS menu bar.
- **Core Audio Engine & Bluetooth Auto-Recovery:**
  - Mix built-in, USB, Bluetooth, and virtual input devices (up to 12 sources × 12 destinations) alongside macOS 14.2+ per-app Core Audio process taps.
  - Automatic Bluetooth duplex priming (`rm_prime_inputs`) and seamless graph recovery when AirPods switch between 48 kHz and 24 kHz.
  - Instant **Pause / Resume** (`⌘P`), per-source mute (clickable mic icon) + **Mute All**, **Stop Audio** (`⌘.`), and real-time stereo WAV recording (**All Sources Group Mix**, custom source group, single source, or output bus).
- **Local MCP Server (30 Tools):** Optional loopback-only MCP server so AI agents can inspect endpoints, configure mix-minus, control routing, record WAVs, read event logs, and trigger on-device listening & transcription. See [Docs/MCP.md](Docs/MCP.md) for the full tool reference and client setup.

![Activity panel with live widgets, group WAV recorder, event log, and on-device conversation transcription](Docs/activity.png)

## Architecture

```
          SOURCES                    MATRIX                   DESTINATIONS
 ┌─────────────────────┐       independent gain +       ┌─────────────────────┐
 │ Microphone / USB    ├───┬─►  ring per source/bus  ───►│ AirPods / speakers  │
 │ Audio device        │   │                            ├─────────────────────┤
 ├─────────────────────┤   ├─►  mix + master gain   ───►│ Virtual mic 1       │
 │ App process tap     ├───┤                            ├─────────────────────┤
 ├─────────────────────┤   └─►  mix + master gain   ───►│ Virtual mic 2       │
 │ Another app / mic   ├──────►                         ├─────────────────────┤
 └─────────────────────┘                                │ Other audio output  │
                                                        └─────────────────────┘
```

- **UI:** SwiftUI, native AppKit window and Core Audio discovery; no Electron, browser UI, or package dependencies.
- **Hardware I/O:** one AUHAL audio unit per selected input/output; native sample rate; interleaved Float32 client format. Input channel 1 is treated as mono, channels 1–2 as stereo; output writes channels 1–2 (or sums stereo to mono), zeroes remaining channels.
- **Per-app capture:** CATapDescription with selected Core Audio process object IDs (not Unix PIDs), private tap and private tap-only aggregate device. A dedicated IOProc captures floating-point tap audio. Mute direct playback optionally while tapped.
- **DSP:** independent preallocated single-producer/single-consumer stereo ring for each source-to-destination send. Native callback rates are bridged using linear interpolation with small adaptive clock-drift correction. No allocation, locks, disk I/O, Swift or network calls in the real-time callbacks. Finite sample validation, gain ramps, output clamping, underrun silence and bounded backlog.
- **Virtual microphones:** individually built two-channel instances of the GPLv3 BlackHole Core Audio HAL plug-in. Each instance has a distinct driver name, bundle identifier, and UID namespace. Its output feeds its own input. The hidden mirror within a single driver is deliberately not used as a second independent microphone. The app does the mixing; BlackHole provides the actual system-visible endpoints.

### Why a driver is necessary

A normal application may enumerate, capture and render audio with Core Audio, but cannot publish arbitrary, durable system microphone devices simply by creating an AVAudioEngine mixer. A virtual HAL plug-in provides the actual devices which unrelated software can open as microphone inputs. Apple's process taps capture application output; they are not themselves writable virtual microphones.

Relay Matrix does not ship an experimental custom privileged driver. Instead it builds upstream BlackHole locally in independently named configurations so no separate third-party mixer is required. Driver installation is an explicit Terminal action, not a hidden app-side privilege prompt.

## Requirements

- Apple Silicon Mac running macOS 14.2+.
- Apple Command Line Tools with Swift, Clang and a recent macOS SDK. Verified with Swift 6.4.4 and SDK 27.3 on macOS 27.2.1. Full Xcode is optional. Check with `xcode-select -p`, `swift --version` and `xcrun --show-sdk-version`.
- Internet access to GitHub only when building virtual drivers. The app itself does not require network access.
- Administrator authentication only for installing/removing virtual HAL plug-ins. No kernel extension, DriverKit entitlement, SIP changes or reduced startup security.
- macOS permissions described below.

## Quick start — build/run

1. Clone the repository or enter your existing source directory.

   ```bash
   git clone https://github.com/phygineer/RelayMatrix.git
   cd RelayMatrix
   chmod +x Scripts/*.sh
   ./Scripts/test.sh
   ./Scripts/build.sh
   ./Scripts/run.sh
   ```

   The build script creates `build/Relay Matrix.app` with the bundled app icon (`Sources/AppIcon.icns`) and optional Local MCP server (`--with-mcp` by default, or `./Scripts/build.sh --no-mcp` to compile without MCP). It signs the app ad hoc for local development; no paid developer account is needed for a local build. A freshly built app can also be opened from Finder, or:

   ```bash
   open "build/Relay Matrix.app"
   ```

   To install for your account, quit the app and drag the bundle into `~/Applications`. Running directly from the build directory also works.

   Keep the built app at a stable path for permissions. If you move it, use Finder to move the entire .app bundle, not the executable.

   **No virtual driver is required** to test routing a physical microphone or a process tap to a physical speaker/headphone.

2. Choose the sources and destinations in the app, enable the sends you want, keep levels conservative, then Start routing. Headphones are safer than open speakers when a microphone is enabled.

3. If you need virtual microphones or loopback inputs, install them as below. Quit Relay Matrix and voice/audio apps before installing drivers; save work first.

![Empty workspace before adding endpoints](Docs/start.png)

## Install independent virtual microphone endpoints

This script downloads the official BlackHole repository at the pinned release tag v0.6.1 (checks the entire upstream release commit ID `4fdd55ca3dcd5207caa57ccafa09587d28669fa9`). It compiles the upstream C source directly with Clang and gives each plug-in its own factory UUID, name and bundle ID. Source is third-party GPLv3; review the upstream project before running it.

To build two drivers without touching the system:

```bash
./Scripts/virtual-mics.sh build 2
```

Inspect the output in `build/virtual-mics/`. To build and install two:

```bash
./Scripts/virtual-mics.sh install 2
```

The script builds separate instances, checks each compiled bundle's CFBundleIdentifier and unique-name UID string, signs them ad hoc, verifies signatures, then requests sudo to copy them to:

```text
/Library/Audio/Plug-Ins/HAL/RelayMic01.driver
/Library/Audio/Plug-Ins/HAL/RelayMic02.driver
```

It sets ownership to root:wheel and strips group/other write permissions. It refuses unrelated bundles at those paths and leaves existing matching installed bundles untouched. Restart macOS to load the drivers reliably. Open **Audio MIDI Setup → Window → Show Audio Devices**. Confirm two separate RelayMic devices (their displayed names may include the 2-channel suffix), each with 2 inputs and 2 outputs. If they appear as one device, stop: do not use the drivers as independent microphones. The manual isolation test below is required.

Install more using `./Scripts/virtual-mics.sh install 4`, up to 12. The number means the total desired numbered endpoint slots, not extra devices. Existing non-RelayMatrix drivers, including standard BlackHole installations, are not changed. No default audio input/output device is selected by these scripts.

If the build fails or coreaudiod does not load locally signed HAL bundles, do not disable system security. Use an independently installed official BlackHole variant or another trusted virtual audio driver for initial tests; different BlackHole variants are distinct devices but may have different channel counts. The two same-name mirrored endpoints of a single loopback driver are NOT independent mixes. The app can route to any installed Core Audio output.

## Permissions

- **Microphone:** a macOS prompt appears when you start a patch with an audio-device input. Allow Relay Matrix in System Settings → Privacy & Security → Microphone.
- **System Audio Recording:** when the private tap aggregate first starts, macOS requests system audio recording access. Allow Relay Matrix under Privacy & Security → Screen & System Audio Recording (the wording varies by OS). The app requests audio only; it does not capture the screen.
- App-process selection refers to Core Audio audio clients rather than every running GUI app. Play audio in the target app first, then Refresh. Select the client that actually renders the sound; helper processes may have different bundle IDs.
- Relaunch Relay Matrix after a permission change if the platform requires it. The OS may produce silence without a useful error when capture is denied. With a continuously playing test source, verify the meter responds.
- Each target voice/recording app also needs its own microphone permission.
- Rebuilding an ad-hoc signed app may invalidate the OS's prior permission record. Grant it again if necessary.

## Example: ChatGPT + Grok Bot + your microphone + AirPods

**Important:** macOS offers only one system-default input. Relay Matrix does NOT inject into other applications or override their own microphone selection, and it cannot make two apps using only the default input receive different inputs at once. Each target must support selecting its own input (or one can use default and the other must select explicitly). The general router works regardless of that app limitation. Check the actual available mic controls in your versions of the clients. A web client that exposes its own device selection can be used as an alternative, if supported.

1. Connect AirPods and your chosen mic. Using a separate USB microphone for speech usually helps maintain the AirPods' higher-quality playback mode; simultaneous AirPods mic + output may switch Bluetooth profiles or sample rates.
2. Install two virtual mic instances and confirm that both are active. Keep the system default output on AirPods. No need to set the default mic to a virtual device if both apps can select separately.
3. Start audio in the two voice apps so they appear in Relay Matrix's application source list (if browser-based, select the correct browser audio process, not unrelated tabs).
4. Use **Add source** three times: your actual mic, ChatGPT audio process, and Grok Bot audio process. Enable “Mute application's direct playback while routing” for both app-audio captures.
5. Use **Add destination** three times: RelayMic01, RelayMic02, and AirPods playback (or a different speaker).
6. With exactly those endpoints in that order, click **Mix-minus** and confirm to replace the sends and configure both exclusions automatically. Alternatively, set up the grid manually. In the RelayMic01 destination's **Mix-minus exclusion**, select ChatGPT. In RelayMic02, select Grok Bot.
7. Enable the sends shown below (all sends start OFF). Start with modest gains.

| Source | RelayMic01 (ChatGPT input) | RelayMic02 (Grok input) | AirPods monitor |
|---|---:|---:|---:|
| Your physical mic | ON | ON | OFF |
| ChatGPT output | BLOCKED | ON | ON |
| Grok Bot output | ON | BLOCKED | ON |

8. Select RelayMic01 as the ChatGPT mic and RelayMic02 as the Grok mic using the apps' own selectors, if offered. If one app has no selector, use its bus as the system default mic and select the other bus explicitly in the other app. If neither has a selector, the requested two-mic setup cannot be achieved through supported system APIs with those two clients.
9. Start routing. Check each meter independently. Keep the AirPods mic-to-AirPods send OFF unless you intentionally want sidetone.

The exclusions ensure each selected app output is not fed directly into its own virtual input through Relay Matrix. They do not prevent acoustic pickup or a receiving app's own internal loop/retransmission, and do not know which microphone a third-party app has actually opened. Use headphones, test one path at a time, and stop immediately if feedback occurs.

## General-purpose routing examples

- **Podcast monitoring:** add USB mic + other mic + selected app audio as sources, and headphones + virtual mic as destinations. Send all to the virtual mic; send only remote/app audio to headphones.
- **Speaker mixer:** add microphone and two application audio sources. Add two physical output devices as destinations. Choose independent sends and master gains for each speaker.
- **Loopback patchbay:** select an installed virtual loopback device as a source for audio sent from another app to that device's output. Route it to a different virtual microphone and/or physical playback device. Do not select the same virtual loopback device on both sides of a feedback path.
- To add or remove source/destination endpoints or change a process tap's mute-original option, stop the graph first. The gain/exclusion controls work live. Refresh after connecting a device or after app processes start/exit. Settings are kept locally; resetting the patch does not touch drivers.

## Validation checklist (important)

The DSP tests exercise independent send buses and exclusions, stereo summation, 44.1kHz-to-48kHz conversion, simulated relative clock skew, bounded ring overflow, underrun silence and clipping. The test script also checks all shell scripts' syntax.

On macOS, `./Scripts/test.sh` also tests saved patches and feedback prevention. After building two drivers it loads the plug-ins locally to test isolation. For an opt-in hardware test with AirPods and both installed drivers, read [the live test instructions](Tests/VALIDATION.md) first.

Use this checklist to validate your own devices and applications.

1. **Build:** `./Scripts/build.sh` compiles the C/Swift sources and verifies local signature. Launch the app. Confirm the input/output/device lists are populated.
2. **Hardware only:** route one physical mic to headphones at a low level, verify the input and output meters. Switch the send off and check output drops to silence. Then stop; mic indicator should go away when no other app is using it.
3. **Process tap:** play a local audio file in one application. Select that client as the only app source. Route to headphones with direct playback muted. Verify it stops when its send is disabled; enabling it restores audio through the selected destination only. Stop routing; original playback must resume. If no sound, check system-audio permission, process selection, and sample format.
4. **Independent virtual devices:** install two RelayMic instances; confirm Audio MIDI Setup lists both. Use two distinct steady test tones or spoken phrases from separate source apps. Route source A only to RelayMic01 and source B only to RelayMic02; keep both OFF in the monitor, or use headphones. In a recorder capable of selecting each input separately (e.g. QuickTime Player's New Audio Recording mic menu), verify each virtual device contains only its expected source. Test simultaneously with two independent-capable recorders if possible. Verify output from RelayMic01 does not appear on RelayMic02. No protected music is needed for this test.
5. **Mix-minus:** configure the table above; mute each app source in turn and verify only the opposite virtual bus responds. Verify no physical-mic send to monitor. Test exclusion toggles and all-sends-off.
6. **Stability:** run both routes for at least 15 minutes; listen for pops/dropouts, inspect XRuns, and unplug/reconnect a source. The app should stop if active device identity/rate/channel count or process IDs change, so you can refresh and restart. Test Bluetooth profile changes, too.
7. **Cleanup:** Stop, close the app, and confirm direct app playback works normally. Confirm no Relay Matrix private aggregate remains visible and only explicitly installed virtual devices remain.

## Known limitations

- Local developer build, not a notarized or production-hardened distribution. The installer is intentionally explicit; routine runtime is unprivileged.
- No app-specific input override, process injection, private API hooks, or default-device manipulation. If apps use the same default mic, two distinct virtual devices by themselves cannot fix that.
- Core Audio process IDs can change when apps restart or spawn helper clients. Relay Matrix detects changed groups while routing and stops; refresh and restart. Separate helper groups can be added as separate sources if necessary. Processes that share a single audio client (e.g. browser tabs in the same process) cannot be separated by that tap.
- Some application outputs or special/DRM-protected streams may not be capturable. Verify the source meter.
- Mono/stereo mixes (first two hardware channels) only. Surround/channel patching, multichannel mapping, EQ, recording, advanced limiters and automatic echo cancellation are not implemented.
- Different hardware clocks need buffering; approximate initial buffering target is 35 ms or two destination callback blocks, whichever is larger. Total latency also includes hardware and system buffers, Bluetooth transport and applications. The linear interpolator is intended for speech and general routing rather than studio-grade audiophile rate conversion.
- AirPods microphone+speaker use can force a lower-quality Bluetooth profile, trigger a format change, or make a connection unstable. A USB mic plus AirPods output is often easier; this is hardware/OS dependent.
- No guarantee against arbitrary feedback: direct recognized virtual self-sends are blocked and detected cycles involving selected virtual loopback devices are rejected. This cannot discover hidden routing inside third-party apps, unrecognized virtual/aggregate devices, or acoustical feedback. Route microphone signals to open speakers only at a safe volume.
- Device formats with more than 64 channels, unsupported formats, or oversized real-time callbacks will fail/return an error or silence. On changing rates, channels or device/process IDs the app stops and asks you to restart.
- XRuns is a diagnostic count, not a latency measurement; a silent process and short startup gaps may affect readings.
- Patches use stable hardware UIDs and bundle-based process keys. A process without a bundle identifier uses a temporary PID key; re-add it if restarting the application changes that PID.

## Safe uninstall

1. Stop Relay Matrix and quit it along with any application currently using RelayMic devices.
2. In System Settings → Sound, select a real microphone and speaker/headphones if you previously selected any RelayMic device.
3. Run (replace 2 with the highest installed RelayMic slot):

   ```bash
   ./Scripts/virtual-mics.sh list
   ./Scripts/virtual-mics.sh uninstall 2
   ```

   This removes only numbered driver bundles whose bundle ID matches this project's prefix. Reboot to unload drivers. Existing third-party HAL plugins are untouched.

4. Remove the app bundle, local build folder and optionally project directory.
5. Optional: clear saved patch/preferences with `defaults delete com.phygineer.relaymatrix.local` after quitting. Remove audio permissions in System Settings if desired.

Do not turn off SIP, disable Gatekeeper system-wide, clear unrelated HAL drivers, or manually modify protected system directories.

## Source tree

```text
RelayMatrix/
  Sources/
    RelayMatrixApp.swift    SwiftUI workspace, matrix, controls, device pickers
    RouterModel.swift       saved patch, validation, routing lifecycle
    AudioHardware.swift     Core Audio inventory and private process taps
    Info.plist              bundle metadata and capture permission usage strings
  Engine/
    Router.c / Router.h     AUHAL/IOProc real-time graph
    DSP.c / DSP.h           independent SPSC rings and sample rate correction
  Scripts/
    build.sh                native app build, ad-hoc signing
    run.sh                  launch app
    virtual-mics.sh         independent driver build/install/remove
    test.sh                 portable DSP and shell tests
  Tests/
    test_dsp.c              portable DSP tests
  LICENSE                   GNU GPL version 3
  README.md
```

## References

- Apple Developer: [Capturing system audio with Core Audio taps](https://developer.apple.com/documentation/CoreAudio/capturing-system-audio-with-core-audio-taps).
- Apple Developer: [Creating an Audio Server Driver Plug-in](https://developer.apple.com/documentation/coreaudio/creating-an-audio-server-driver-plug-in).
- Apple Technical Note TN2091: [Device input using the HAL Output Audio Unit](https://developer.apple.com/library/archive/technotes/tn2091/).
- Apple Support: [Change the sound input settings on Mac](https://support.apple.com/guide/mac-help/mchlp2567/mac).
- BlackHole: [official project and customizing build constants](https://github.com/ExistentialAudio/BlackHole).
- BlackHole: [running multiple driver instances](https://github.com/ExistentialAudio/BlackHole/wiki/Running-Multiple-BlackHole-Drivers).
- BlackHole: [v0.6.1 release](https://github.com/ExistentialAudio/BlackHole/releases/tag/v0.6.1).

## License

Relay Matrix source is licensed under GNU GPL version 3 or later. BlackHole is developed by Existential Audio and is an independent GPLv3 dependency; this project neither claims authorship of nor distributes BlackHole binaries or source. The virtual-mics script downloads official upstream source on your Mac. If distributing modified drivers or an integrated build, comply with the applicable GPL terms and upstream licensing requirements. See LICENSE.
