// C API of the Windows audio layer (WASAPI). The app calls it through P/Invoke; the signatures
// here and in app/Native.cs must match. Strings are UTF-16 and always terminated.
#pragma once
#include <stdint.h>
#include <windows.h>

#ifdef __cplusplus
extern "C" {
#endif

#include "MeterHistory.h"
#include "TakeRecorder.h"
#include "voice_chain.h"

enum { ME_ID_CHARS = 128, ME_NAME_CHARS = 128, ME_MODEL_CHARS = 256 };

// ---- Endpoints (endpoints.cpp). Callable from any thread; each call may take a few ms. ----

enum { ME_KIND_OTHER = 0, ME_KIND_BUILT_IN = 1, ME_KIND_BLUETOOTH = 2 };

typedef struct {
    wchar_t id[ME_ID_CHARS];
    wchar_t name[ME_NAME_CHARS];
    wchar_t model[ME_MODEL_CHARS]; // hardware, product and input name; unlike the id it survives another USB port
    int32_t kind;
} me_microphone;

// Active capture endpoints of physical devices (virtual devices are left out).
int32_t me_list_microphones(me_microphone *out, int32_t capacity);

typedef struct {
    wchar_t mic_id[ME_ID_CHARS];   // capture side: what other apps record from
    wchar_t sink_id[ME_ID_CHARS];  // playback side: what this app writes into
    wchar_t extra_id[ME_ID_CHARS]; // second (16 channel) playback side, empty when absent or hidden
} me_cable;

// Finds the VB-CABLE endpoints by hardware ID, so renaming them does not matter.
// Returns 1 when both sides exist.
int32_t me_find_cable(me_cable *out);

// 1 when the VB-CABLE driver is present, even if its endpoints are disabled or did not appear yet.
int32_t me_cable_installed(void);

// Default endpoint for a flow (0 render, 1 capture) and role (0 console, 1 multimedia,
// 2 communications). The buffers hold ME_ID_CHARS and ME_NAME_CHARS.
int32_t me_default_endpoint(int32_t flow, int32_t role, wchar_t *id, wchar_t *name);
HRESULT me_set_default_endpoint(const wchar_t *id, int32_t role);
HRESULT me_set_endpoint_visible(const wchar_t *id, int32_t visible);

// Process IDs with an active stream on an endpoint. Returns the number of active streams,
// which can be larger than the number of known process IDs written to `pids`.
int32_t me_active_clients(const wchar_t *id, uint32_t *pids, int32_t capacity, int32_t *pid_count);

// ---- Change notifications (watcher.cpp) ----

typedef void(__stdcall *me_change_callback)(void);

// Calls back on a worker thread when devices, defaults or the streams on the cable's capture
// side change. Bursts are merged. One watcher per process.
int32_t me_watch_start(me_change_callback callback);
void me_watch_stop(void);

// ---- Pipeline (pipeline.cpp): microphone -> chain -> cable ----

typedef struct me_pipeline me_pipeline;
enum { ME_STREAM_STARTING = 0, ME_STREAM_RUNNING = 1, ME_STREAM_FAILED = 2 };

// Returns at once; the streams open on their own threads. The chain, history and recorder must
// outlive the pipeline.
me_pipeline *me_pipeline_start(const wchar_t *mic_id, const wchar_t *sink_id, vc_chain *chain,
                               me_meter_history *history, me_take_recorder *recorder);
// Returns the state. Ticks count processed device callbacks. `error` and `step` describe a failure.
int32_t me_pipeline_status(const me_pipeline *p, int32_t *input_ticks, int32_t *output_ticks,
                           HRESULT *error, wchar_t *step, int32_t step_capacity);
void me_pipeline_stop(me_pipeline *p); // joins the threads and frees the pipeline

// ---- Mic test playback (take_player.cpp): two mono 48 kHz signals in sync on the default output ----

typedef struct me_take_player me_take_player;

// Copies both signals and starts at `start`; only `audible` (0 or 1) is heard. NULL on failure.
me_take_player *me_take_player_start(const float *first, const float *second, int32_t length,
                                     int32_t start, int32_t audible);
void me_take_player_select(me_take_player *p, int32_t audible);
int32_t me_take_player_position(const me_take_player *p); // frames heard so far, counted from 0
int32_t me_take_player_finished(const me_take_player *p); // 1 at the end or when the output went away
void me_take_player_stop(me_take_player *p);              // joins the thread and frees the player

#ifdef __cplusplus
}
#endif
