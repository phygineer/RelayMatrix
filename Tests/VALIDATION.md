# Apple Silicon validation

Mac mini, macOS 27.2.1, Apple Command Line Tools, Swift 6.4.4 and macOS SDK 27.3. Local ad-hoc builds only.

## Completed checks

- Native arm64 app compiled, passed strict signature verification and launched. The two README images are captures of the SwiftUI workspace with audio stopped.
- DSP suite passed normally and under AddressSanitizer and UndefinedBehaviorSanitizer. Shell syntax, patch persistence, all nine cells of the paired mix, blocked self-sends and virtual cycle rejection passed.
- Two BlackHole v0.6.1 bundles built and loaded. Direct plug-in tests read distinct UIDs (`RelayMic012ch_UID` and `RelayMic022ch_UID`) and recovered opposite stereo sample patterns across a ring wrap. Core Audio reported two duplex stereo devices at 48 kHz after an authorized audio service restart.
- A local test app used the same Swift model and C engine. AirPods microphone capture and a separate afplay process tap each drove nonzero samples into AirPods playback at 24 kHz. Muting the destination reduced the output meter to zero while input remained active. Output meters measure samples delivered to the render callback. Acoustic playback quality was not measured.
- With two player processes, the AirPods microphone, both virtual destinations and an AirPods monitor, a second graph read back the two installed virtual inputs simultaneously. Its built-in speaker destination was muted. Six seconds of switching produced zero reported XRuns. The table shows representative linear peaks from that run.

| Sends active | RelayMic01 readback | RelayMic02 readback | AirPods render |
| --- | ---: | ---: | ---: |
| Both players to opposite mics and monitor | 0.00253 | 0.00358 | 0.000082 |
| Only second player to virtual input, both monitored | 0.00253 | 0 | 0.000359 |
| Only first player to virtual input, both monitored | 0 | 0.00358 | 0.000413 |
| Physical microphone only to both virtual inputs | 0.00066 | 0.00051 | 0 |
| All sends off | 0 | 0 | 0 |

## Repeat the live test

Quit apps listening to the virtual mics first. **This test transmits live microphone audio to both RelayMics** and plays quiet tones. Use AirPods as the default output, make their microphone available, and install slots 01 and 02. A built-in output must also be available. Run `./Scripts/live.sh` from the project root. Grant microphone and system audio access to Relay Matrix Test if prompted. Run again if permission delays outlast the tones. Make some sound near the microphone during the fifth second. The script uses two separate players at 400 and 650 Hz and checks signal presence and silence at five checkpoints. It does not perform spectral analysis. Generated tones and logs stay in the ignored build directory.

## Remaining checks

- Actual ChatGPT and Grok Bot voice sessions, application input selection and helper identity during voice playback. Controlled local players exercised the router without initiating calls or sending speech to external services.
- Multiple simultaneous physical microphones, USB interfaces, audible speaker output, Bluetooth profile transitions, unplug/reconnect and a 15-minute endurance run.
- Fresh boot, older macOS versions, driver uninstall and distribution signing.
