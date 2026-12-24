# Mic Enhancer for Windows

The Windows version of the menu bar app: the same panel and the same voice chain (`engine/`), in the
notification area. x64, Windows 11 (built for Windows 10 2004 and later, tested on Windows 11 only).

```
microphone --WASAPI capture (channel 0, 48 kHz)--> vc_process_frame per 480 samples
  --> lock-free ring --WASAPI render--> VB-CABLE playback side ==> "Enhanced Microphone"
```

## Differences from macOS

- **Virtual microphone.** Windows has no user-mode counterpart of the HAL plug-in, and an own kernel driver needs
  a paid certificate. The app uses [VB-CABLE](https://www.vb-cable.com) by VB-Audio (VB-CABLE is a donationware, all
  participations are welcome). The setup downloads it from the vendor, checks it against a pinned hash and renames it:
  apps see `Enhanced Microphone (VB-Audio Virtual Cable)`. Its playback side stays visible as
  `Mic Enhancer Feed (do not select)`, because Windows cannot hide a device that is in use.
- **Latency.** About 105 ms from the microphone to the recording app, measured with a USB headset: 32 ms for the
  chain, most of the rest inside the cable.
- **Look.** Inter and own icons replace San Francisco and SF Symbols, which are licensed for Apple platforms only.
  The background is a blurred copy of the desktop taken when the panel opens, not a live blur.
- **Unsigned.** There is no code-signing certificate, so SmartScreen warns about the setup program.

If VB-CABLE was already installed, the app uses it under its own name (`CABLE Output`) and never renames or
removes it. Do not use the cable for anything else at the same time.

SteelSeries Sonar routes all sound itself and moves to new devices. The driver setup excludes the cable from Sonar's
automatic switching and restores its channels (`app/SonarRouting.cs`).

## Build

Needs Git, Rust, Visual Studio 2022 Build Tools with C++ and CMake. The setup program also needs
[Inno Setup 6](https://jrsoftware.org/isinfo.php) and `jq`.

```powershell
windows\scripts\bootstrap.ps1                      # vendor deps, the DeepFilterNet library, a private .NET 10 SDK if needed
windows\build.ps1                                  # windows\build\publish\Mic Enhancer.exe
windows\build.ps1 -Version 0.2.0 -Installer        # dist\MicEnhancer-Setup-v0.2.0-windows-x64.exe
```

`"Mic Enhancer.exe" --install-driver` (elevated) installs VB-CABLE for a build without the setup program.

## Layout

| Path | What |
|---|---|
| `core/` | `mic_enhancer_core.dll`: WASAPI pipeline, device discovery and the engine behind a C API (`audio_core.h`) |
| `app/` | WPF app: `AppController` (state), `DriverSetup`, `UI/` (panel and tray icon) |
| `installer/` | Inno Setup script |
| `scripts/` | `bootstrap.ps1`; `test-setup.ps1`, the install test the release workflow runs |

Settings are in `%APPDATA%\Mic Enhancer\settings.json`, the log in `%LOCALAPPDATA%\Mic Enhancer\log.txt`.
