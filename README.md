# Mic Enhancer

A macOS menu bar and Windows tray utility that makes a quiet microphone sound loud and clean in every app.

It captures a physical microphone, processes it and publishes the result as a virtual
microphone called **Enhanced Microphone**, which Zoom, Meet, Discord, Telegram, browsers
and any other app can select.

<p align="center">
  <img src="docs/images/panel.png" width="340" alt="Mic Enhancer menu bar panel: live waveform of the noise being removed, mic test, input boost, noise reduction strength and auto volume">
</p>

Processing chain, in this order:

1. **Input boost** (0…+36 dB, default +18 dB). It comes first so that the denoiser can
   tell a quiet voice from noise. Run on a very quiet mic without it, the denoiser
   erases the voice.
2. **Noise reduction** with [DeepFilterNet3](https://github.com/Rikorose/DeepFilterNet).
3. **Auto volume**: a speech-gated AGC that raises the level only while you talk, so
   the noise floor does not pump up in pauses.
4. **Peak limiter** at −1 dBFS.

On macOS it ships its own Core Audio HAL plug-in (built with
[libASPL](https://github.com/gavv/libASPL)), so BlackHole and other third-party drivers are
not needed; on Windows it uses [VB-CABLE](https://www.vb-cable.com). It never uses Apple Voice Processing IO and never changes the sample rate or
volume of your physical devices or your output device, so headphone playback is unaffected.

## Install on Windows

Requires Windows 11 (x64).

1. Download `MicEnhancer-Setup-v…-windows-x64.exe` from the
   [latest release](https://github.com/dmytro-yevs/mic-enhancer/releases/latest) and run it. It is not signed, so
   SmartScreen may stop it: choose **More info**, then **Run anyway**.
2. Confirm the administrator prompt for the VB-CABLE audio driver (donationware by VB-Audio). Sound can drop out for
   a few seconds.
3. Click the microphone icon in the notification area, and choose **Enhanced Microphone** in your apps (or press
   **Use as system microphone**).

Run a newer setup program to update. Uninstall from Windows Settings > Apps; this also removes the driver.
Details and differences from macOS: [windows/README.md](windows/README.md).

## Install on macOS with Homebrew

Requires an Apple Silicon Mac with macOS 14 or later.

```sh
brew install --cask dmytro-yevs/mic-enhancer/mic-enhancer
```

This installs `Mic Enhancer.app` into `/Applications` and the Enhanced Microphone driver
into `/Library/Audio/Plug-Ins/HAL`. Homebrew asks for your password for the driver and
restarts `coreaudiod`, so audio drops out for a second.

If you installed Mic Enhancer from source before, run `make uninstall` (or delete
`/Applications/Mic Enhancer.app`) first: Homebrew does not overwrite an existing app.
macOS asks for microphone access once more after the switch.

The app is not notarised (there is no Apple Developer ID). On install the cask removes
the quarantine attribute from `Mic Enhancer.app` only and re-signs it with a certificate
generated once on your Mac (kept in `~/Library/Application Support/dev.micenhancer.app`).
macOS ties the microphone permission to that signature, so every later version keeps the
permission instead of asking again.

```sh
brew update && brew upgrade --cask mic-enhancer   # upgrade, keeps the microphone permission
brew uninstall --cask mic-enhancer                # removes the app and the driver, restarts coreaudiod
brew uninstall --zap --cask mic-enhancer          # also removes the certificate, app data and the permission
```

`brew uninstall` keeps the certificate, so a later reinstall still has the permission.

If a first install stops at the signing step, Homebrew has already installed the driver
but does not record the cask, so `brew uninstall` cannot remove it. Remove it by hand:

```sh
sudo rm -rf /Library/Audio/Plug-Ins/HAL/MicEnhancer.driver
sudo pkgutil --forget dev.micenhancer.driver
sudo killall coreaudiod
```

Maintainers: `make release VERSION=x.y.z` builds `dist/MicEnhancer-vx.y.z-macos-arm64.zip`
(the app and `MicEnhancerDriver.pkg`) and the stamped cask `dist/mic-enhancer.rb` from a
clean checkout. Pushing a tag `vx.y.z` runs `.github/workflows/release.yml`, which publishes
both and the Windows setup program as a GitHub Release; the tap
([dmytro-yevs/homebrew-mic-enhancer](https://github.com/dmytro-yevs/homebrew-mic-enhancer))
copies the cask from the newest release with its own sync workflow.

## Build from source (macOS)

- Apple Silicon Mac, macOS 14 or later
- Xcode, [xcodegen](https://github.com/yonaskolb/XcodeGen), CMake, Rust (`brew install xcodegen cmake rust`)

### Build and install

```sh
scripts/bootstrap.sh   # clones pinned vendor deps and builds the DeepFilterNet C library
make                   # engine, driver and app
make install           # driver (asks for sudo, restarts coreaudiod) + app in /Applications
```

Then click the microphone icon in the menu bar, pick your physical microphone, and choose
**Enhanced Microphone** in your apps (or press **Use as system microphone**). Enable
**Launch at login**: while the app is not running, Enhanced Microphone outputs silence.

`make uninstall` removes the app and the driver.

## Layout

| Path | What |
|---|---|
| `driver/` | HAL plug-in: visible input device `Enhanced Microphone` and a hidden output sink the app writes into |
| `engine/` | DSP chain as a C API static library, plus `voicechain-cli` for offline WAV processing |
| `app/` | Swift menu bar app (AUHAL capture → engine → sink) |
| `windows/` | Windows version: WASAPI layer, WPF app and setup program around the same engine |
| `docs/ARCHITECTURE.md` | Design and contracts between the parts |

## License

[PolyForm Noncommercial 1.0.0](LICENSE.md): free to use, modify and share for any
noncommercial purpose; commercial use is not permitted. Release builds bundle third-party
code under its own licenses: the
DeepFilterNet library and DeepFilterNet3 model weights (MIT or Apache-2.0), its Rust
dependencies (permissive licenses), and libASPL (MIT, with Apple sample-code portions);
see `THIRD_PARTY_NOTICES.md` in `Mic Enhancer.app/Contents/Resources`, generated by
`scripts/release/third-party-notices.sh`.
