# Mic Enhancer — architecture and contracts

A macOS menu bar utility that takes a physical microphone, processes it
(input gain → noise suppression → automatic gain control → peak limiter) and
exposes the result as a virtual microphone named **Enhanced Microphone** that
any app can select.

Target: Apple Silicon, macOS 14+ (developed on macOS 27, Xcode 27, Swift 6).
No notarization; distributed as an ad-hoc-signed Homebrew cask (see Distribution).

## Hard requirements

1. **Processing order is fixed:** input gain first, then denoise, then AGC,
   then limiter. The denoiser erases speech that is too quiet, so the gain must
   come before it (verified: DF3 on a raw −20 dBFS-peak recording returned
   silence; with +18 dB pre-gain it returned −11 dBFS peaks).
2. **Never use Apple Voice Processing IO** (`kAudioUnitSubType_VoiceProcessingIO`,
   `AVAudioInputNode.setVoiceProcessingEnabled`). It ducks and alters other audio.
3. **Never change a physical device's nominal sample rate, format or volume.**
   If the input device does not run at 48 kHz, resample in the app.
4. **Never touch the system default output device.** The app may set the
   system default *input* only when the user presses an explicit button.
5. No BlackHole or any third-party driver; the project ships its own HAL plug-in.
   Windows is the exception: it uses VB-CABLE (see Windows).

## Repository layout

```
docs/ARCHITECTURE.md      this file (the contract)
scripts/bootstrap.sh      clones pinned vendor deps into vendor/
vendor/                   git-ignored: DeepFilterNet, libASPL
driver/                   HAL AudioServerPlugIn (C++17, libASPL, CMake)
engine/                   DSP chain (C/C++17 static lib + CLI, CMake)
app/                      menu bar app (Swift, AppKit + SwiftUI, xcodegen)
windows/                  Windows version (C++ WASAPI core, WPF app, Inno Setup)
Makefile                  top-level build/install/release targets
packaging/homebrew/       Homebrew cask (template; scripts/release/gen-cask.sh stamps it)
packaging/macos/          selfsign.sh (ships in the app bundle), driver pkg scripts
scripts/release/          release build: archive, driver pkg, stamped cask
```

Pinned vendor commits:
- DeepFilterNet `7b14b895fe7fc42cab72b4a4c1e49c982bd6404b` (MIT/Apache-2.0)
- libASPL `633e0f70203edd87d320fc5a3cae901e1363aac5` (MIT)

DeepFilterNet C library: built with
`cargo build --release -p deep_filter --no-default-features --features capi --lib`
in `vendor/DeepFilterNet`, producing `target/release/libdf.a` and `libdf.dylib`.
The `capi` feature embeds the default DFN3 model, but `df_create(path, atten_lim,
log_level)` still loads from a model path; ship
`vendor/DeepFilterNet/models/DeepFilterNet3_onnx.tar.gz` as an app resource and
pass its path. Frame length is 480 samples at 48 kHz (10 ms). Mono only.

## Component 1 — driver (`driver/`)

One AudioServerPlugIn bundle, `MicEnhancer.driver`, bundle id
`dev.micenhancer.driver`, built with libASPL (vendored, CMake). It publishes
two devices that share one in-process lock-free ring buffer:

| | Visible mic | Hidden sink |
|---|---|---|
| Name | `Enhanced Microphone` | `Mic Enhancer Sink` |
| Device UID | `dev.micenhancer.mic` | `dev.micenhancer.sink` |
| Direction | input only | output only |
| Hidden (`kAudioDevicePropertyIsHidden`) | no | **yes** |
| CanBeDefault / ForSystemSounds | yes / no | no / no |
| Format | 48000 Hz, 2 ch, Float32 interleaved | 48000 Hz, 2 ch, Float32 interleaved |
| Manufacturer | `Mic Enhancer` | `Mic Enhancer` |

Behaviour:
- Audio the app plays into the sink appears on the mic input.
- The ring buffer holds ≥ 1 s. The reader keeps a small target latency
  (≈ one IO buffer, ~10–20 ms). Underrun → output silence (never stale or
  repeated audio). Overrun → drop the oldest samples. When the sink has not
  been written for > 100 ms, the mic outputs silence.
- No allocations or locks on the IO path.
- Install: copy to `/Library/Audio/Plug-Ins/HAL/`, owner `root:wheel`, then
  `sudo killall coreaudiod`. Ad-hoc code signing.
- `driver/README.md` documents build, install, uninstall and a loopback test
  (e.g. play a tone into the sink with
  `ffmpeg -f lavfi -i sine=440 -t 3 -f audiotoolbox -audio_device_index N -`
  and record from `Enhanced Microphone` with
  `ffmpeg -f avfoundation -i ":Enhanced Microphone" -t 3 out.wav`).

## Component 2 — engine (`engine/`)

C API in `engine/include/voice_chain.h`; implementation in C or C++17;
static library `engine/build/libvoicechain.a`. Links against `libdf.a`.

```c
typedef struct vc_chain vc_chain;

typedef struct {
    float input_gain_db;        // pre-gain before denoise, 0..+36, default +18
    int   denoise_enabled;      // 1/0, default 1
    float denoise_atten_db;     // DF3 attenuation limit, 6..100, default 100
    int   agc_enabled;          // 1/0, default 1
    float agc_target_dbfs;      // speech RMS target, default -20
    float agc_max_gain_db;      // default +18
    float limiter_ceiling_dbfs; // default -1
} vc_params;

typedef struct {               // levels of the last processed frame, dBFS (-120 = silence)
    float raw_peak_dbfs, raw_rms_dbfs; // input as passed in
    float boosted_rms_dbfs;     // after gain + high-pass, delayed to line up with denoised_rms_dbfs
    float denoised_rms_dbfs;    // after DF3 (or its bypass)
    float out_peak_dbfs, out_rms_dbfs; // final output
    float agc_gain_db;          // 0 when AGC is off
    int   speech;               // AGC speech gate decision for the frame
} vc_frame_meters;

void       vc_default_params(vc_params *out);
vc_chain  *vc_create(const char *df_model_path, const vc_params *params); // NULL on failure
void       vc_set_params(vc_chain *c, const vc_params *params); // any thread; applied at next frame
size_t     vc_frame_length(const vc_chain *c);                  // 480
void       vc_process_frame(vc_chain *c, const float *in, float *out); // mono, 48 kHz, one frame
void       vc_get_meters(const vc_chain *c, float *in_peak_dbfs, float *out_peak_dbfs, float *agc_gain_db); // any thread
void       vc_get_frame_meters(const vc_chain *c, vc_frame_meters *out); // DSP thread, right after vc_process_frame
int        vc_latency_samples(const vc_chain *c);
void       vc_reset(vc_chain *c);
void       vc_destroy(vc_chain *c);
```

Chain per frame: input gain (smoothed when changed) → DC/high-pass ~80 Hz →
DF3 (`df_process_frame`, attenuation limit from params; bypass DF3 when
disabled but keep latency constant) → speech-gated AGC (raises gain only on
speech frames, decided by DF3 local SNR and/or energy; slow release; never
raises gain during pauses so the noise floor does not pump) → peak limiter
with a short look-ahead or soft knee at `limiter_ceiling_dbfs`, no clipping.

`vc_process_frame` must not allocate after `vc_create` returns (DF3 internals
excepted) and must not block. Meters are atomics. `vc_get_frame_meters` copies
plain per-frame values computed inside `vc_process_frame` (no allocation); call
it on the processing thread after each frame.

Also provide:
- `engine/build/voicechain-cli in.wav out.wav [--gain DB] [--atten DB] [--no-denoise] [--no-agc]`
  reading/writing mono 48 kHz WAV (resample or reject other rates), printing
  input/output peak and RMS.
- `engine/Engine.xcconfig` with `HEADER_SEARCH_PATHS`, `LIBRARY_SEARCH_PATHS`
  and `OTHER_LDFLAGS` (including the system frameworks/libs the Rust static
  lib needs) for the app target.

Acceptance on sample recordings of a quiet USB headset mic (speech peaks
−24…−33 dBFS): with defaults, speech peaks land between −12 and −3 dBFS,
no sample exceeds the ceiling, and the pauses stay at or below the input noise
floor plus 3 dB.

## Component 3 — app (`app/`)

Swift menu bar app `Mic Enhancer.app`, bundle id `dev.micenhancer.app`,
`LSUIElement = YES`, generated with `xcodegen` from `app/project.yml`,
includes `engine/Engine.xcconfig`, bundles the DF3 model tar.gz in Resources.
Use `NSStatusItem` + `NSPopover` (or a menu) hosting SwiftUI views; do not rely
on `MenuBarExtra`.

Audio path: HAL input (AUHAL `kAudioUnitSubType_HALOutput`, input enabled,
output disabled) on the selected physical device → take channel 0 (or mix to
mono) → convert to 48 kHz if needed → lock-free SPSC ring → processing thread
(high priority) runs `vc_process_frame` per 480 samples → lock-free ring → HAL
output (AUHAL, output only) bound to the device with UID
`dev.micenhancer.sink`, writing the mono signal to both channels. After each
frame the processing thread also pushes `vc_get_frame_meters` into a lock-free
meter history (one record per 10 ms, newest wins) and offers the frame's input
and output to the mic test recorder (preallocated, lock-free). Neither allocates
or locks on that thread.

The pipeline runs on demand. The app listens to
`kAudioDevicePropertyDeviceIsRunningSomewhere` on the device with UID
`dev.micenhancer.mic`. Demand = some client records from Enhanced Microphone
OR the status panel is visible (live monitoring) OR a mic test is recording.
While there is demand (and the switch is on) capture and output run; when the
demand ends, the app waits a 1.5 s grace period and then stops both AUHAL units,
releasing the physical microphone. The app itself only opens the sink, so it never counts as
a client of the mic. The DSP chain (`vc_chain` with the loaded DF3 model) is
created once and kept across runs. When the app goes idle after a run in which
a client recorded (standby, off, device lost), a clean spare chain is loaded on
a background queue and swapped in at the next start, so a run never carries a
client's audio over from the previous one and a start never waits for a model
load. Runs only for live monitoring or a mic test skip the spare load: they
carry over only the user's own recent mic signal. `vc_reset` is not used.
Restarts while still in use (device switch, sample rate change, stall, wake)
keep the current chain.

UI (borderless status panel under the status item, kept inside the screen):
- Header: app icon, "Mic Enhancer", status line with a dot (In use by <app> /
  Monitoring / Recording a test / Standby / Off / problem text) and the on/off
  switch (off = stop processing, the virtual mic outputs silence). Client app
  names come from the HAL process objects (`kAudioHardwarePropertyProcessObjectList`,
  `kAudioProcessPropertyIsRunningInput`, `kAudioProcessPropertyDevices`, PID/bundle
  ID → running app, macOS 14.2+), excluding the app itself; otherwise "In use".
- Live card: a scrolling 4 s strip (before noise removal, after noise removal,
  removed noise), the smoothed noise removed outside speech (pre-DF vs post-DF
  level), a Voice/Silence badge from the speech gate, and Details (mic level,
  after boost, after noise removal, auto-volume gain, output peak, latency).
  Drawn with `Canvas` in `TimelineView(.animation(minimumInterval: 1/30, paused: !visible))`
  from the meter history; the 100 Hz meter stream never goes through observation.
- Test your mic: 5 s recording with a countdown (cancelable) of the original chain
  input and the final output, time-aligned by `vc_latency_samples`; then play
  either on the default output (AVAudioEngine, no device changes) with an A/B
  switch at the same position, a tiny envelope and a voice/noise level scale.
  The take is kept only in memory.
- Microphone picker (physical input devices only; hide our own devices) and
  Input boost slider (0…+36 dB, default +18) with the live level inside the track.
- Noise reduction on/off (`denoise_enabled`) and strength Light / Balanced /
  Strong / Max = `denoise_atten_db` 12 / 24 / 40 / 100 (default Max; older stored
  values migrate to the nearest step). Auto volume (AGC) on/off.
- "Use as system microphone" (sets default input to Enhanced Microphone), or a
  note when it already is.
- Launch at login (`SMAppService.mainApp`), Quit (⌘Q).
- Clicking the status item toggles the panel; Escape or a click elsewhere closes it.
  No UI timers or redraws while the panel is closed.

Settings persist in `UserDefaults`. Recover automatically when the selected
device disappears/reappears or after sleep/wake (only while a client is
recording; recovery never starts the pipeline in standby). Request microphone permission
(`NSMicrophoneUsageDescription`).

## Windows (`windows/`)

The same behaviour and panel as Component 3; `windows/README.md` lists the differences. Contracts:

- `mic_enhancer_core.dll` compiles `engine/src/voice_chain.cpp` and the C helpers in `app/Sources/Audio` unchanged,
  so changes there affect both platforms. `core/audio_core.h` and `app/Audio/Native.cs` must match.
- The cable is found by hardware ID (`VBAudioVACWDM`), never by name. The app records nothing from it, so every
  active stream on its capture side is a client.
- The physical microphone is opened in shared mode, as a raw stream when it supports one, so Windows and vendor
  effects do not run before the chain. Its format and volume are never changed.
- The app sets the default input only on "Use as system microphone". The driver setup puts back the default devices
  and the SteelSeries Sonar channels that move when the cable appears.
- The driver setup renames and removes only a cable it installed itself (`HKLM\SOFTWARE\Mic Enhancer`).

## Distribution (`packaging/`, `scripts/release/`)

- Homebrew cask `mic-enhancer` in the tap `dmytro-yevs/homebrew-mic-enhancer`.
  The cask in `packaging/homebrew/` is the source of truth; it carries version
  `0.0.0` and an all-zero sha256 until `gen-cask.sh` stamps a copy for a release.
- Release asset: `MicEnhancer-v<version>-macos-arm64.zip` with `Mic Enhancer.app`
  (ad-hoc signed, DF3 model and `selfsign.sh` in Resources,
  `CFBundleShortVersionString` = `CFBundleVersion` = version) and
  `MicEnhancerDriver.pkg`. Both bundles carry `LICENSE.md` and
  `THIRD_PARTY_NOTICES.md` (generated by `scripts/release/third-party-notices.sh`)
  in `Contents/Resources`, and both binaries have minimum macOS 14.0. The package is an unsigned component package (identifier
  `dev.micenhancer.driver`, not relocatable, installs `MicEnhancer.driver` into
  `/Library/Audio/Plug-Ins/HAL` as root:wheel; preinstall removes an older copy,
  postinstall restarts coreaudiod).
- Install: `pkg` (Homebrew runs `installer` with sudo), `app`, then
  `postflight_steps` runs `selfsign.sh`, which removes quarantine from the bundle
  and re-signs it with a per-machine self-signed identity kept in a dedicated
  keychain under `~/Library/Application Support/dev.micenhancer.app/signing`.
  The designated requirement becomes `identifier "dev.micenhancer.app" and
  certificate root = H"..."`, so the Microphone (TCC) grant survives upgrades.
- Uninstall: quit `dev.micenhancer.app`, `pkgutil` + delete of the driver, then
  restart coreaudiod (`uninstall_postflight_steps`, sudo). `zap` also resets TCC
  and removes the support directory with the signing identity.
- `.github/workflows/release.yml` (tags `v*`) runs `make release` on macOS arm64 and
  `windows/build.ps1 -Installer` on Windows, and uploads the zip, the Windows setup
  program, their `.sha256` files and the stamped `mic-enhancer.rb` as one release. No
  secrets: the tap's own sync workflow reads the public release.

## Verification

1. `make` builds driver, engine and app from a clean checkout after
   `scripts/bootstrap.sh`.
2. Driver loopback test passes (tone in sink → tone in Enhanced Microphone).
3. Engine acceptance criteria above pass on the sample recordings.
4. End to end: with the app running on a physical mic, record simultaneously
   from that mic and `Enhanced Microphone`; the enhanced
   recording meets the engine acceptance levels and the headphone output is
   unaffected.
