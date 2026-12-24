# Mic Enhancer app

Menu bar app (`Mic Enhancer.app`, bundle id `dev.micenhancer.app`, `LSUIElement`) that
captures a physical microphone, runs it through the engine (`engine/`, C API in
`engine/include/voice_chain.h`) and plays the result into the hidden driver sink
`dev.micenhancer.sink`, which appears to other apps as **Enhanced Microphone**.
See `docs/ARCHITECTURE.md` for the full contract.

## Build

Requirements: Xcode, `xcodegen`, the vendored DF3 model
(`vendor/DeepFilterNet/models/DeepFilterNet3_onnx.tar.gz`, from `scripts/bootstrap.sh`)
and the built engine (`engine/build/libvoicechain.a` plus `engine/Engine.xcconfig`).

```sh
cd app
xcodegen generate
xcodebuild -project MicEnhancer.xcodeproj -scheme MicEnhancer -configuration Release \
  -derivedDataPath build CODE_SIGN_IDENTITY=- build
open "build/Build/Products/Release/Mic Enhancer.app"
```

The app is ad-hoc signed ("Sign to Run Locally"), not sandboxed, without hardened runtime.

## Audio path

```
physical mic --AUHAL input (channel 0, device rate)--> SPSC ring
  --> DSP thread (Mach real-time): AudioConverter to 48 kHz if needed, vc_process_frame per 480 samples
  --> SPSC ring --> AUHAL output on dev.micenhancer.sink (48 kHz, mono copied to every channel)
```

- No Voice Processing IO, no changes to any device's rate, format or volume, and the system
  default output is never touched. The default input changes only when "Use as system
  microphone" is pressed.
- Rings (`Sources/Audio/SPSCRing.c`) are lock-free single-producer/single-consumer. The render
  callbacks and the DSP thread do not allocate or lock.
- The sink side keeps one to three DSP frames queued (about 10 to 30 ms). When the queue runs dry
  it plays silence until the queue refills.

## Behaviour

- On demand: the pipeline runs only while some app records from Enhanced Microphone. The app
  listens to `kAudioDevicePropertyDeviceIsRunningSomewhere` on the driver's mic device
  (`dev.micenhancer.mic`); when it turns on, capture and output start, and 1.5 s after it turns off
  both AUHAL units stop and the physical microphone is released (no orange indicator, near-zero
  CPU). Meanwhile the status reads "Standby: waiting for an app to use Enhanced Microphone" and
  the meters are empty. The DSP chain and its DF3 model stay loaded between runs; when the app goes
  idle, a clean spare chain is loaded in the background and swapped in at the next start, so no
  start waits for a model load (`vc_reset` is not used). Restarts while still in use (device
  switch, rate change, stall, wake) keep the current chain. Switching the microphone
  while running restarts on the new device; in standby the choice is only stored.
- Popover controls: on/off, microphone picker (physical inputs only; our own, virtual and
  aggregate devices are hidden), input boost 0 to +36 dB, noise reduction on/off and strength
  (`denoise_atten_db`, 6 to 100 dB), auto volume, input/output meters (20 Hz, only while the
  popover is open), status line, "Use as system microphone", launch at login
  (`SMAppService.mainApp`), quit.
- Settings persist in `UserDefaults` (`defaults read dev.micenhancer.app`).
- Recovery: while running, the app restarts the pipeline when the device list, the selected
  device's sample rate or alive state changes, after sleep/wake, and when a 2 s health check finds
  the audio callbacks stalled. None of this starts the pipeline in standby. Status shows driver
  missing, device disconnected, permission denied, standby or running.
- Device identity: a USB device's UID includes its port location, so the same device can come
  back under a new UID. When the chosen UID is missing, a device with the same name and model UID
  (`kAudioDevicePropertyModelUID`) counts as the chosen one; the stored choice is not rewritten,
  and the exact UID wins once it is back. The same 2 s health check re-reads the device list, so
  devices whose input streams or alive state change without an add/remove notification are seen.
- Stand-in: while the chosen microphone is unavailable, another one is used, picked from earlier
  choices, then the built-in microphone, then the system default input, then any other. Bluetooth
  and Continuity microphones the user never chose come last, since opening them switches a
  headset to its call profile or takes over the iPhone. The status and the microphone card name
  the stand-in, and the app switches back as soon as the chosen microphone returns.
- Microphone permission is requested the first time capture is about to start.

## Logs

```sh
/usr/bin/log show --last 5m --info --predicate 'subsystem == "dev.micenhancer.app"'
```

The log includes the input device list, whether the driver was found, status changes and
pipeline start/stop.

## Known limitations

- The mic and the sink run on different clocks. Drift is handled by dropping or padding whole
  blocks, not by adaptive resampling, so a long session can have a rare click.
- Only input channel 0 is used (no down-mix of multi-channel mics).
