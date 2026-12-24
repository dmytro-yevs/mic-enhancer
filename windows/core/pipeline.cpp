// Real-time audio path:
//   microphone (WASAPI capture) -> channel 0 at 48 kHz -> vc_process_frame per 480 samples
//   -> lock-free ring -> VB-CABLE playback side (WASAPI render, mono copied to both channels).
// Two threads: capture + DSP, and render. After initialization neither allocates nor locks
// (DF3 internals excepted).
#include <initguid.h>

#include "audio_core.h"
#include "com_util.h"

extern "C" {
#include "SPSCRing.h"
}

#include <avrt.h>
#include <ks.h>
#include <ksmedia.h>
#include <pmmintrin.h>
#include <process.h>
#include <propsys.h>
#include <xmmintrin.h>

#include <algorithm>
#include <atomic>
#include <string>
#include <vector>

// Devices.AudioDevice.RawProcessingSupported
DEFINE_PROPERTYKEY(kRawSupported, 0x8943b373, 0x388c, 0x4395, 0xb5, 0x57, 0xbc, 0x6d, 0xba, 0xff, 0xaf, 0xdb, 2);

namespace {

bool IsStereoFloat(const WAVEFORMATEX *f) {
    const bool is_float = f->wFormatTag == WAVE_FORMAT_IEEE_FLOAT ||
                          (f->wFormatTag == WAVE_FORMAT_EXTENSIBLE &&
                           reinterpret_cast<const WAVEFORMATEXTENSIBLE *>(f)->SubFormat == KSDATAFORMAT_SUBTYPE_IEEE_FLOAT);
    return is_float && f->wBitsPerSample == 32 && f->nChannels == 2 && f->nSamplesPerSec == kEngineRate;
}

// Short periods work only in the device's own mix format.
HRESULT InitializeShortPeriod(IMMDevice *device, RenderStream &stream) {
    ComPtr<IAudioClient3> client;
    HRESULT hr = device->Activate(__uuidof(IAudioClient3), CLSCTX_ALL, nullptr, &client);
    if (FAILED(hr)) return hr;
    WAVEFORMATEX *mix = nullptr;
    hr = client->GetMixFormat(&mix);
    if (FAILED(hr)) return hr;
    UINT32 usual = 0, step = 0, shortest = 0, longest = 0;
    hr = IsStereoFloat(mix) ? client->GetSharedModeEnginePeriod(mix, &usual, &step, &shortest, &longest) : E_NOTIMPL;
    if (SUCCEEDED(hr)) hr = client->InitializeSharedAudioStream(AUDCLNT_STREAMFLAGS_EVENTCALLBACK, shortest, mix, nullptr);
    CoTaskMemFree(mix);
    if (FAILED(hr)) return hr;
    stream.period_frames = shortest;
    return client.As(&stream.client);
}

} // namespace

HRESULT OpenRenderStream(IMMDevice *device, HANDLE event, bool low_latency, RenderStream &stream) {
    HRESULT hr = low_latency ? InitializeShortPeriod(device, stream) : E_NOTIMPL;
    if (FAILED(hr)) {
        const WAVEFORMATEX format = FloatFormat(2);
        hr = device->Activate(__uuidof(IAudioClient), CLSCTX_ALL, nullptr, &stream.client);
        if (SUCCEEDED(hr)) hr = stream.client->Initialize(AUDCLNT_SHAREMODE_SHARED, kStreamFlags, 0, 0, &format, nullptr);
        REFERENCE_TIME period = 0;
        if (SUCCEEDED(hr) && SUCCEEDED(stream.client->GetDevicePeriod(&period, nullptr)) && period > 0)
            stream.period_frames = UINT32(period * kEngineRate / 10'000'000);
    }
    if (SUCCEEDED(hr)) hr = stream.client->SetEventHandle(event);
    if (SUCCEEDED(hr)) hr = stream.client->GetBufferSize(&stream.buffer_frames);
    if (SUCCEEDED(hr)) hr = stream.client->GetService(IID_PPV_ARGS(&stream.render));
    if (FAILED(hr)) return hr;
    // Windows lowers other apps' streams while a call runs. Ours carries the call's own voice.
    ComPtr<IAudioSessionControl> control;
    ComPtr<IAudioSessionControl2> control2;
    if (SUCCEEDED(stream.client->GetService(IID_PPV_ARGS(&control))) && SUCCEEDED(control.As(&control2)))
        control2->SetDuckingPreference(TRUE);
    ComPtr<ISimpleAudioVolume> volume;
    if (SUCCEEDED(stream.client->GetService(IID_PPV_ARGS(&volume)))) {
        volume->SetMasterVolume(1.0f, nullptr);
        volume->SetMute(FALSE, nullptr);
    }
    return S_OK;
}

struct me_pipeline {
    std::wstring mic_id, sink_id;
    vc_chain *chain = nullptr;
    me_meter_history *history = nullptr;
    me_take_recorder *recorder = nullptr;
    me_ring *ring = nullptr; // processed samples, DSP thread -> render thread
    EventHandle stop{true};
    HANDLE threads[2] = {};
    std::atomic<int32_t> input_ticks{0}, output_ticks{0}, open_streams{0};
    std::atomic<HRESULT> error{S_OK};
    std::atomic<const wchar_t *> step{L""};

    // The first failure wins; it also stops the other thread.
    void Fail(const wchar_t *what, HRESULT hr) {
        HRESULT none = S_OK;
        if (error.compare_exchange_strong(none, hr)) step = what;
        SetEvent(stop.h);
    }
};

namespace {

class ProAudioThread {
public:
    ProAudioThread() {
        DWORD index = 0;
        task_ = AvSetMmThreadCharacteristicsW(L"Pro Audio", &index);
        // Denormals in the denoiser's recurrent state are slow to compute and inaudible.
        _MM_SET_FLUSH_ZERO_MODE(_MM_FLUSH_ZERO_ON);
        _MM_SET_DENORMALS_ZERO_MODE(_MM_DENORMALS_ZERO_ON);
    }
    ~ProAudioThread() { if (task_) AvRevertMmThreadCharacteristics(task_); }
    ProAudioThread(const ProAudioThread &) = delete;
    ProAudioThread &operator=(const ProAudioThread &) = delete;

private:
    HANDLE task_;
};

bool SupportsRaw(IMMDevice *device) {
    ComPtr<IPropertyStore> store;
    PROPVARIANT v;
    PropVariantInit(&v);
    const bool raw = SUCCEEDED(device->OpenPropertyStore(STGM_READ, &store)) &&
                     SUCCEEDED(store->GetValue(kRawSupported, &v)) && v.vt == VT_BOOL && v.boolVal != VARIANT_FALSE;
    PropVariantClear(&v);
    return raw;
}

// A raw stream skips the effects Windows or the vendor put on the microphone: the chain needs the
// plain signal. The category stays "other", so opening it never lowers other apps' volume.
HRESULT OpenCapture(IMMDevice *device, bool raw, HANDLE event, ComPtr<IAudioClient2> &client, WORD &channels) {
    client.Reset();
    HRESULT hr = device->Activate(__uuidof(IAudioClient2), CLSCTX_ALL, nullptr, &client);
    if (FAILED(hr)) return hr;
    AudioClientProperties properties{};
    properties.cbSize = sizeof properties;
    properties.eCategory = AudioCategory_Other;
    properties.Options = raw ? AUDCLNT_STREAMOPTIONS_RAW : AUDCLNT_STREAMOPTIONS_NONE;
    hr = client->SetClientProperties(&properties);
    if (FAILED(hr)) return hr;
    WAVEFORMATEX *mix = nullptr;
    hr = client->GetMixFormat(&mix);
    if (FAILED(hr)) return hr;
    // Keeps the channel layout: we take channel 0, not a down-mix. More than two channels need the
    // extensible format.
    channels = mix->nChannels;
    WAVEFORMATEXTENSIBLE format{};
    format.Format = FloatFormat(channels);
    format.Format.wFormatTag = WAVE_FORMAT_EXTENSIBLE;
    format.Format.cbSize = sizeof format - sizeof format.Format;
    format.Samples.wValidBitsPerSample = 32;
    format.SubFormat = KSDATAFORMAT_SUBTYPE_IEEE_FLOAT;
    format.dwChannelMask = mix->wFormatTag == WAVE_FORMAT_EXTENSIBLE ? reinterpret_cast<WAVEFORMATEXTENSIBLE *>(mix)->dwChannelMask
                         : channels == 1 ? KSAUDIO_SPEAKER_MONO : KSAUDIO_SPEAKER_STEREO;
    CoTaskMemFree(mix);
    // 100 ms of capture buffer rides out a slow frame; it does not add latency.
    hr = client->Initialize(AUDCLNT_SHAREMODE_SHARED, kStreamFlags, 1'000'000, 0, &format.Format, nullptr);
    return SUCCEEDED(hr) ? client->SetEventHandle(event) : hr;
}

void ProcessFrame(me_pipeline *p, const float *in) {
    float out[kFrame];
    vc_process_frame(p->chain, in, out);
    me_ring_write(p->ring, out, kFrame);
    // Live meters and the mic test take: preallocated, lock-free.
    vc_frame_meters meters;
    vc_get_frame_meters(p->chain, &meters);
    me_meter_history_push(p->history, &meters);
    me_take_recorder_write(p->recorder, in, out, kFrame);
}

void Capture(me_pipeline *p) {
    ComScope com;
    EventHandle ready(false);
    const auto enumerator = CreateEnumerator();
    ComPtr<IMMDevice> device;
    ComPtr<IAudioClient2> client;
    ComPtr<IAudioCaptureClient> capture;
    WORD channels = 1;
    HRESULT hr = enumerator ? enumerator->GetDevice(p->mic_id.c_str(), &device) : E_FAIL;
    if (FAILED(hr)) return p->Fail(L"find the microphone", hr);
    hr = SupportsRaw(device.Get()) ? OpenCapture(device.Get(), true, ready.h, client, channels) : E_NOTIMPL;
    if (FAILED(hr)) hr = OpenCapture(device.Get(), false, ready.h, client, channels);
    if (SUCCEEDED(hr)) hr = client->GetService(IID_PPV_ARGS(&capture));
    if (SUCCEEDED(hr)) hr = client->Start();
    if (FAILED(hr)) return p->Fail(L"open the microphone", hr);
    ++p->open_streams;

    ProAudioThread priority;
    float frame[kFrame];
    UINT32 filled = 0;
    const HANDLE handles[] = {p->stop.h, ready.h};
    while (WaitForMultipleObjects(2, handles, FALSE, INFINITE) == WAIT_OBJECT_0 + 1) {
        UINT32 packet = 0;
        while (SUCCEEDED(hr = capture->GetNextPacketSize(&packet)) && packet > 0) {
            BYTE *data = nullptr;
            DWORD flags = 0;
            UINT32 frames = 0;
            hr = capture->GetBuffer(&data, &frames, &flags, nullptr, nullptr);
            if (hr != S_OK) break;
            const auto *samples = reinterpret_cast<const float *>(data);
            const bool silent = (flags & AUDCLNT_BUFFERFLAGS_SILENT) != 0;
            for (UINT32 i = 0; i < frames; ++i) {
                frame[filled++] = silent ? 0.0f : samples[size_t(i) * channels];
                if (filled == kFrame) {
                    ProcessFrame(p, frame);
                    filled = 0;
                }
            }
            capture->ReleaseBuffer(frames);
            ++p->input_ticks;
        }
        if (FAILED(hr)) {
            p->Fail(L"read the microphone", hr);
            break;
        }
    }
    client->Stop();
}

// Keeps one to three DSP frames queued ahead of the device. When the queue runs dry it plays
// silence and lets the queue refill instead of emitting fragments.
void FillFromRing(me_ring *ring, float *stereo, float *mono, UINT32 frames) {
    const UINT32 available = me_ring_available(ring);
    if (available > frames + 3 * kFrame) me_ring_skip(ring, available - (frames + kFrame));
    const UINT32 got = available >= frames ? me_ring_read(ring, mono, frames) : 0;
    std::fill(mono + got, mono + frames, 0.0f);
    for (UINT32 i = 0; i < frames; ++i) stereo[2 * i] = stereo[2 * i + 1] = mono[i];
}

void Render(me_pipeline *p) {
    ComScope com;
    EventHandle ready(false);
    const auto enumerator = CreateEnumerator();
    ComPtr<IMMDevice> device;
    RenderStream stream;
    HRESULT hr = enumerator ? enumerator->GetDevice(p->sink_id.c_str(), &device) : E_FAIL;
    if (SUCCEEDED(hr)) hr = OpenRenderStream(device.Get(), ready.h, true, stream);
    if (SUCCEEDED(hr)) hr = stream.client->Start();
    if (FAILED(hr)) return p->Fail(L"open Enhanced Microphone", hr);
    ++p->open_streams;

    // A few device periods queued in WASAPI are enough; a full buffer would only add latency.
    const UINT32 periods = stream.period_frames < kFrame ? 3 : 2;
    const UINT32 target = std::min(stream.buffer_frames, periods * stream.period_frames);
    std::vector<float> mono(stream.buffer_frames);

    ProAudioThread priority;
    const HANDLE handles[] = {p->stop.h, ready.h};
    while (WaitForMultipleObjects(2, handles, FALSE, INFINITE) == WAIT_OBJECT_0 + 1) {
        UINT32 padding = 0;
        BYTE *data = nullptr;
        hr = stream.client->GetCurrentPadding(&padding);
        if (SUCCEEDED(hr) && padding < target) {
            const UINT32 frames = target - padding;
            hr = stream.render->GetBuffer(frames, &data);
            if (SUCCEEDED(hr)) {
                FillFromRing(p->ring, reinterpret_cast<float *>(data), mono.data(), frames);
                hr = stream.render->ReleaseBuffer(frames, 0);
            }
        }
        if (FAILED(hr)) {
            p->Fail(L"write to Enhanced Microphone", hr);
            break;
        }
        ++p->output_ticks;
    }
    stream.client->Stop();
}

template <void (*Body)(me_pipeline *)> unsigned __stdcall ThreadMain(void *arg) {
    Body(static_cast<me_pipeline *>(arg));
    return 0;
}

} // namespace

me_pipeline *me_pipeline_start(const wchar_t *mic_id, const wchar_t *sink_id, vc_chain *chain,
                               me_meter_history *history, me_take_recorder *recorder) {
    auto *p = new me_pipeline;
    p->mic_id = mic_id;
    p->sink_id = sink_id;
    p->chain = chain;
    p->history = history;
    p->recorder = recorder;
    p->ring = me_ring_create(kEngineRate / 4);
    if (p->ring) {
        // The denoiser needs more stack than the default 1 MB.
        p->threads[0] = HANDLE(_beginthreadex(nullptr, 8 << 20, ThreadMain<Capture>, p, STACK_SIZE_PARAM_IS_A_RESERVATION, nullptr));
        p->threads[1] = HANDLE(_beginthreadex(nullptr, 0, ThreadMain<Render>, p, 0, nullptr));
    }
    if (!p->threads[0] || !p->threads[1]) {
        me_pipeline_stop(p);
        return nullptr;
    }
    return p;
}

int32_t me_pipeline_status(const me_pipeline *p, int32_t *input_ticks, int32_t *output_ticks,
                           HRESULT *error, wchar_t *step, int32_t step_capacity) {
    *input_ticks = p->input_ticks;
    *output_ticks = p->output_ticks;
    *error = p->error;
    const bool failed = FAILED(*error);
    wcsncpy_s(step, step_capacity, failed ? p->step.load() : L"", _TRUNCATE);
    return failed ? ME_STREAM_FAILED : p->open_streams == 2 ? ME_STREAM_RUNNING : ME_STREAM_STARTING;
}

void me_pipeline_stop(me_pipeline *p) {
    if (!p) return;
    SetEvent(p->stop.h);
    for (HANDLE t : p->threads) {
        if (!t) continue;
        WaitForSingleObject(t, INFINITE);
        CloseHandle(t);
    }
    me_ring_destroy(p->ring);
    delete p;
}
