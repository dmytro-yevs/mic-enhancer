# Mic Enhancer driver

HAL AudioServerPlugIn (`MicEnhancer.driver`, bundle id `dev.micenhancer.driver`)
built with the vendored [libASPL](../vendor/libASPL). It publishes two devices
that share one in-process lock-free ring buffer:

| Device | UID | Direction | Hidden |
|---|---|---|---|
| `Enhanced Microphone` | `dev.micenhancer.mic` | input | no |
| `Mic Enhancer Sink` | `dev.micenhancer.sink` | output | yes |

Both run at 48000 Hz, 2 channels, Float32 interleaved, in one clock domain.
Whatever is played into the sink comes out of the microphone with about one
reader buffer plus one writer buffer of latency (about 21 ms with 512-frame
buffers). Underruns produce silence. When the reader falls too far behind, it
drops the oldest audio. If nothing has been written to the sink for more than
100 ms, the microphone outputs silence.

Sources:
- `src/Driver.cpp` sets up the devices and IO handlers and holds the entry point.
- `src/LoopbackRing.hpp` is the SPSC ring.
- `test/sinkcheck.swift` is a test helper. It is built as `build/sinkcheck`.

## Build

Requires Xcode command line tools and CMake. Run `scripts/bootstrap.sh` first.

```sh
cmake -S driver -B driver/build
cmake --build driver/build
```

The output is `driver/build/MicEnhancer.driver`, signed ad-hoc. To use a real
identity, add `-DCODESIGN_ID="Developer ID ..."`. To log libASPL operations to
syslog, add `-DMICENHANCER_TRACE=ON`.

## Install

```sh
sudo rm -rf /Library/Audio/Plug-Ins/HAL/MicEnhancer.driver
sudo cp -R driver/build/MicEnhancer.driver /Library/Audio/Plug-Ins/HAL/
sudo chown -R root:wheel /Library/Audio/Plug-Ins/HAL/MicEnhancer.driver
sudo killall coreaudiod   # audio drops out for a second while it restarts
```

## Uninstall

```sh
sudo rm -rf /Library/Audio/Plug-Ins/HAL/MicEnhancer.driver
sudo killall coreaudiod
```

## Test

Check both devices:

```sh
driver/build/sinkcheck info
system_profiler SPAudioDataType | grep -A6 "Enhanced Microphone"
```

Expected: the mic has `hidden=0 listed=true inStreams=1`. The sink has
`hidden=1 listed=false outStreams=1`. Both report `48000Hz/2ch/32bit-float`.
The sink does not appear in `system_profiler`, in ffmpeg device lists, or in
System Settings.

Loopback test: play a 1 kHz tone into the sink and record the microphone at the
same time. The sink is hidden, so it is not in `kAudioHardwarePropertyDevices`
and `ffmpeg -f audiotoolbox -audio_device_index` cannot select it.
`sinkcheck tone` opens it by UID instead.

```sh
driver/build/sinkcheck tone 8 1000 -6 &   # seconds, Hz, dBFS
sleep 1
ffmpeg -f avfoundation -i ":Enhanced Microphone" -t 5 -c:a pcm_f32le rec.wav
wait
ffmpeg -i rec.wav -af "atrim=start=0.5,astats=measure_perchannel=none" -f null - 2>&1 | grep -E "Peak level|RMS level"
# Look for gaps: the RMS of every 10 ms window should be the same (-9.01 dB for a -6 dBFS sine)
ffmpeg -i rec.wav -af "atrim=start=0.5,pan=mono|c0=c0,asetnsamples=n=480:p=0,astats=metadata=1:reset=1,ametadata=print:key=lavfi.astats.Overall.RMS_level:file=-" -f null - 2>/dev/null \
  | awk -F= '/RMS/{v=$2+0; if(!n||v<mn)mn=v; if(!n||v>mx)mx=v; n++} END{print n" windows, min "mn" dB, max "mx" dB"}'
```

Expected: the peak is -6.00 dB, the RMS is -9.01 dB, and every 10 ms window has
the same RMS. Before the tone starts and after it stops, the microphone is
digital silence.
