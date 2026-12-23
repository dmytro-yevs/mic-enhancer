// Voice processing chain: input gain -> high-pass -> DeepFilterNet3 -> AGC -> limiter.
// Mono, 48 kHz, fixed frames of vc_frame_length() samples.
#ifndef VOICE_CHAIN_H
#define VOICE_CHAIN_H

#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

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

// Levels of the frame that the last vc_process_frame call produced, in dBFS (-120 for silence).
// `boosted_rms_dbfs` is delayed by the denoiser latency so that it describes the same audio as
// `denoised_rms_dbfs`; the pair shows how much the denoiser removes. The raw and output levels
// describe the frame passed in and the frame returned by that call.
typedef struct {
    float raw_peak_dbfs;     // input frame as passed in, before any processing
    float raw_rms_dbfs;
    float boosted_rms_dbfs;  // after input gain and high-pass, aligned with denoised_rms_dbfs
    float denoised_rms_dbfs; // after DF3 (or its constant-latency bypass)
    float out_peak_dbfs;     // final output frame
    float out_rms_dbfs;
    float agc_gain_db;       // AGC gain (0 when AGC is off)
    int   speech;            // 1 when the AGC speech gate classified the frame as speech
} vc_frame_meters;

void       vc_default_params(vc_params *out);

// Loads the DF3 model (tar.gz). Returns NULL if the path is missing or unreadable.
vc_chain  *vc_create(const char *df_model_path, const vc_params *params);

// Any thread; applied at the next frame. Values are clamped to their ranges.
void       vc_set_params(vc_chain *c, const vc_params *params);

size_t     vc_frame_length(const vc_chain *c); // 480

// Real-time thread: no allocations (DF3 internals excepted), no locks.
// `in` and `out` may alias.
void       vc_process_frame(vc_chain *c, const float *in, float *out);

// Any thread. Peaks are decaying peak meters in dBFS; agc gain in dB (0 when AGC is off).
void       vc_get_meters(const vc_chain *c, float *in_peak_dbfs, float *out_peak_dbfs, float *agc_gain_db);

// Real-time thread: per-frame levels of the last processed frame. Call it on the thread that
// calls vc_process_frame, right after it returns. No allocations, no locks.
void       vc_get_frame_meters(const vc_chain *c, vc_frame_meters *out);

// Constant total latency in samples (same whether denoise is on or off).
int        vc_latency_samples(const vc_chain *c);

// Clears all state. Reloads the DF3 model, so call it only while no other
// thread is inside vc_process_frame.
void       vc_reset(vc_chain *c);

void       vc_destroy(vc_chain *c);

#ifdef __cplusplus
}
#endif

#endif
