# engine — voice processing chain

A static library (`build/libvoicechain.a`, C API in `include/voice_chain.h`) and a CLI
(`build/voicechain-cli`). Mono, 48 kHz, 480-sample (10 ms) frames.

Per frame:

1. **Input gain**, 0…+36 dB (default +18), smoothed with a 20 ms one-pole when changed.
2. **High-pass** at 80 Hz (2nd-order Butterworth) to remove DC and rumble.
3. **DeepFilterNet3** (`df_process_frame`, attenuation limit = `denoise_atten_db`, post filter
   beta 0.02). When disabled, a 1440-sample delay line replaces it, so latency never changes;
   switching cross-fades over 40 ms, and DF3 runs 60 ms silently before it is faded back in.
4. **Speech-gated AGC.** A frame is speech when the pre-denoise level is ≥ 9 dB above a
   tracked noise floor, the denoised level is above −60 dBFS and DF3's local SNR is > 5 dB.
   Only speech frames update the speech level (~300 ms power average) and move the gain:
   up at 5 dB/s (25 dB/s during the first 0.5 s of speech), down at 50 dB/s, within
   −12…`agc_max_gain_db`. The gain also keeps the speech peak envelope 4 dB below the
   limiter ceiling, and drops within 1 ms on a sudden loud syllable. In pauses the gain is
   held. A 1:2 downward expander (up to −12 dB, closes at 100 dB/s, opens at once) stops
   the AGC from lifting frames more than 25 dB below the speech level (DF3 residue, decay).
5. **Look-ahead peak limiter** at `limiter_ceiling_dbfs`: 2 ms window minimum of the
   required gain, 50 ms release, then a box filter of the same length, so the gain reaches its
   minimum exactly at the peak. No sample exceeds the ceiling. Each delayed sample keeps the
   ceiling it entered with, so a ceiling change takes effect 2 ms later without hard clipping.

Total latency: `vc_latency_samples()` = 1440 (DF3) + 96 (limiter) = 1536 samples (32 ms).

### Per-frame meters

`vc_get_frame_meters(chain, &m)` copies the levels of the frame the last `vc_process_frame`
call produced (`vc_frame_meters`, dBFS with a −120 floor): raw input peak and RMS, RMS after
input gain and high-pass (delayed by the DF3 latency so it lines up with the denoised level),
RMS after DF3, output peak and RMS, the AGC gain and the AGC speech gate decision. The
difference `boosted_rms_dbfs − denoised_rms_dbfs` on non-speech frames is the noise the
denoiser removes. Call it on the processing thread right after `vc_process_frame`; it does not
allocate or lock. `vc_get_meters` (decaying peaks, any thread) stays for compatibility.

`vc_process_frame` does not allocate or lock (DF3 internals do allocate). Parameters are
atomics read at the start of each frame; meters are atomics (peak meters fall at 12 dB/s).
`vc_reset` reloads the DF3 model, so call it only while processing is stopped.
`vc_create` returns NULL when the model path is not a readable file. A corrupt model
still aborts inside `df_create`, because that function panics.

## Build

```sh
# 1. DeepFilterNet C library (vendor/DeepFilterNet/target/release/libdf.a)
(cd vendor/DeepFilterNet && cargo build --release -p deep_filter --no-default-features --features capi --lib)
# 2. Engine (from the repository root)
cmake -S engine -B engine/build && cmake --build engine/build
```

The libdf header is hand-written (`src/deep_filter.h`, only the functions we use).

### Link flags

`rustc --print native-static-libs` gives `-lSystem -lc -lm` for the Rust static library. All
three are part of libSystem, which is always linked. A trial link of the CLI and a Swift test
binary confirmed that nothing else is needed. The engine itself needs `-lc++`. Link
`libdf.a` by full path, because `target/release` also contains `libdf.dylib` and `-ldf`
would pick the dylib.

`Engine.xcconfig` (for the app target, `SRCROOT` = `app/`) sets `HEADER_SEARCH_PATHS`,
`SWIFT_INCLUDE_PATHS` (Swift can `import VoiceChain` through `include/module.modulemap`),
`LIBRARY_SEARCH_PATHS`, `OTHER_LDFLAGS` and `VC_DF_MODEL` (the model to bundle).

You may see `ld: warning: object file ... was built for newer 'macOS' version (27.3) than being
linked (14.0)`. These warnings come from tract's assembly kernels inside libdf.a, which cargo
compiled for the host OS version. They are harmless. To remove them, build libdf with
`MACOSX_DEPLOYMENT_TARGET=14.0` in the environment.

## CLI

```sh
engine/build/voicechain-cli in.wav out.wav [--gain DB] [--atten DB] [--no-denoise] [--no-agc] [--model PATH]
```

The CLI reads PCM 16/24/32-bit or float WAV files and mixes multi-channel input to mono. It
rejects any rate other than 48 kHz. It writes mono float32 WAV, trimmed by the latency so the
output lines up with the input. By default it loads
`vendor/DeepFilterNet/models/DeepFilterNet3_onnx.tar.gz`; `--model` or `VC_MODEL_PATH`
overrides that path. It prints:

- peak, overall RMS, speech RMS and pause RMS for the input and the output. Speech frames
  are input frames at least 12 dB above the input noise floor (the 10th percentile of 10 ms
  frame RMS). Pauses are runs of at least 200 ms at no more than floor + 6 dB, skipping the
  first 50 ms of each run.
- the number of output samples above the ceiling.
- per-frame CPU and wall time.

## Results on sample recordings (defaults)

The recordings are not distributed.

| recording | in peak | out peak | in → out speech RMS | in → out pause RMS | over ceiling |
|---|---|---|---|---|---|
| quiet speech A | −24.3 | −4.0 | −43.8 → −21.1 | −63.7 → −99.9 | 0 |
| quiet speech B | −33.2 | −3.8 | −47.8 → −20.2 | −62.8 → −61.9 | 0 |
| quiet speech C | −26.9 | −3.0 | −43.9 → −20.6 | −60.4 → −71.6 | 0 |
| near-silent take | −38.9 | −93.4 | (barely any speech; DF3 removes it as noise) | — | 0 |

Processing cost on an Apple Silicon M-series Mac (M4): about 1.5–2.0 ms of CPU per 10 ms frame (p99 < 3 ms).
