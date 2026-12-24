// Small COM and WASAPI helpers shared by the audio layer.
#pragma once
#include <windows.h>
#include <audioclient.h>
#include <audiopolicy.h>
#include <mmdeviceapi.h>
#include <wrl/client.h>

using Microsoft::WRL::ComPtr;

constexpr DWORD kEngineRate = 48000;
constexpr UINT32 kFrame = 480; // vc_frame_length()

// Joins the multithreaded apartment on threads we own; on a caller's STA thread COM is already up.
class ComScope {
public:
    ComScope() : hr_(CoInitializeEx(nullptr, COINIT_MULTITHREADED)) {}
    ~ComScope() { if (SUCCEEDED(hr_)) CoUninitialize(); }
    ComScope(const ComScope &) = delete;
    ComScope &operator=(const ComScope &) = delete;

private:
    HRESULT hr_;
};

inline ComPtr<IMMDeviceEnumerator> CreateEnumerator() {
    ComPtr<IMMDeviceEnumerator> e;
    CoCreateInstance(__uuidof(MMDeviceEnumerator), nullptr, CLSCTX_ALL, IID_PPV_ARGS(&e));
    return e;
}

// Interleaved float at the engine rate.
inline WAVEFORMATEX FloatFormat(WORD channels) {
    WAVEFORMATEX f{};
    f.wFormatTag = WAVE_FORMAT_IEEE_FLOAT;
    f.nChannels = channels;
    f.nSamplesPerSec = kEngineRate;
    f.wBitsPerSample = 32;
    f.nBlockAlign = WORD(channels * sizeof(float));
    f.nAvgBytesPerSec = kEngineRate * f.nBlockAlign;
    return f;
}

// Shared mode, event driven. Windows converts between our format and the engine's mix format, so
// the device's own format is never changed.
constexpr DWORD kStreamFlags = AUDCLNT_STREAMFLAGS_EVENTCALLBACK | AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM |
                               AUDCLNT_STREAMFLAGS_SRC_DEFAULT_QUALITY | AUDCLNT_STREAMFLAGS_NOPERSIST;

struct RenderStream {
    ComPtr<IAudioClient> client;
    ComPtr<IAudioRenderClient> render;
    UINT32 buffer_frames = 0;
    UINT32 period_frames = kFrame; // how often Windows asks for more
};

// Opens a stereo float stream at full session volume that Windows does not lower during calls.
// `low_latency` asks for the shortest period the device offers instead of the usual 10 ms.
HRESULT OpenRenderStream(IMMDevice *device, HANDLE event, bool low_latency, RenderStream &stream);

struct EventHandle {
    HANDLE h;
    explicit EventHandle(bool manual) : h(CreateEventW(nullptr, manual, FALSE, nullptr)) {}
    ~EventHandle() { if (h) CloseHandle(h); }
    EventHandle(const EventHandle &) = delete;
    EventHandle &operator=(const EventHandle &) = delete;
};
