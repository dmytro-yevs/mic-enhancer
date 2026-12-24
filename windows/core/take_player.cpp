// Plays the two signals of a mic test take in sync on the default output. Both always advance
// together; the A/B switch only selects which one is heard, so switching keeps the position.
#include "audio_core.h"
#include "com_util.h"

#include <algorithm>
#include <atomic>
#include <thread>
#include <vector>

struct me_take_player {
    std::vector<float> signals[2];
    int32_t length = 0;
    int32_t start = 0;
    std::atomic<int32_t> audible{0}, position{0}, finished{0};
    EventHandle stop{true};
    std::thread thread;
};

namespace {

void Play(me_take_player *p) {
    EventHandle ready(false);
    const auto enumerator = CreateEnumerator();
    ComPtr<IMMDevice> device;
    RenderStream stream;
    if (!enumerator || FAILED(enumerator->GetDefaultAudioEndpoint(eRender, eConsole, &device)) ||
        FAILED(OpenRenderStream(device.Get(), ready.h, false, stream))) return;

    constexpr float kFade = 1.0f / 240; // 5 ms: keeps the A/B switch free of clicks
    float gain[2] = {0, 0};
    gain[p->audible] = 1;
    int32_t next = p->start;
    bool started = false;
    const HANDLE handles[] = {p->stop.h, ready.h};
    for (;;) {
        UINT32 padding = 0;
        if (FAILED(stream.client->GetCurrentPadding(&padding))) break;
        p->position = std::clamp(next - int32_t(padding), p->start, p->length);
        if (next >= p->length && padding == 0) break;
        const UINT32 frames = std::min(stream.buffer_frames - padding, UINT32(p->length - next));
        if (frames > 0) {
            BYTE *data = nullptr;
            if (FAILED(stream.render->GetBuffer(frames, &data))) break;
            auto *out = reinterpret_cast<float *>(data);
            const int32_t audible = p->audible;
            for (UINT32 i = 0; i < frames; ++i) {
                for (int s = 0; s < 2; ++s) gain[s] = std::clamp(gain[s] + (s == audible ? kFade : -kFade), 0.0f, 1.0f);
                const size_t at = size_t(next) + i;
                out[2 * i] = out[2 * i + 1] = p->signals[0][at] * gain[0] + p->signals[1][at] * gain[1];
            }
            if (FAILED(stream.render->ReleaseBuffer(frames, 0))) break;
            next += int32_t(frames);
        }
        if (!started && FAILED(stream.client->Start())) break;
        started = true;
        // The timeout ends playback on a device that stopped calling back.
        if (WaitForMultipleObjects(2, handles, FALSE, 500) != WAIT_OBJECT_0 + 1) break;
    }
    stream.client->Stop();
}

} // namespace

me_take_player *me_take_player_start(const float *first, const float *second, int32_t length,
                                     int32_t start, int32_t audible) {
    if (length <= 0) return nullptr;
    auto *p = new me_take_player;
    p->signals[0].assign(first, first + length);
    p->signals[1].assign(second, second + length);
    p->length = length;
    p->start = std::clamp(start, 0, length - 1);
    p->position = p->start;
    p->audible = audible ? 1 : 0;
    p->thread = std::thread([p] {
        ComScope com;
        Play(p);
        p->finished = 1;
    });
    return p;
}

void me_take_player_select(me_take_player *p, int32_t audible) { p->audible = audible ? 1 : 0; }
int32_t me_take_player_position(const me_take_player *p) { return p->position; }
int32_t me_take_player_finished(const me_take_player *p) { return p->finished; }

void me_take_player_stop(me_take_player *p) {
    if (!p) return;
    SetEvent(p->stop.h);
    p->thread.join();
    delete p;
}
