// Voice chain implementation. See docs/ARCHITECTURE.md (Component 2).
#include "voice_chain.h"
#include "deep_filter.h"

#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstring>
#include <filesystem>
#include <new>
#include <string>
#include <system_error>

namespace {

constexpr int kRate = 48000;
constexpr int kFrame = 480;
// DF3 delay: STFT overlap (fft 960 - hop 480) plus 2 frames of model look-ahead.
constexpr int kDfLatency = 1440;
// Limiter look-ahead window (2 ms); the limiter delays the signal by kLimWindow - 1.
constexpr int kLimWindow = 97;
constexpr int kLimDelay = kLimWindow - 1;
// Frames DF3 runs silently after being re-enabled before it is faded in.
constexpr int kDfWarmupFrames = 6;
constexpr int kDfFadeSamples = 4 * kFrame;
// DF3 post filter: slightly deeper attenuation of noisy bins (upstream suggests 0.02).
constexpr float kDfPostFilterBeta = 0.02f;

// AGC tuning (per 10 ms frame).
constexpr float kAgcMinGainDb = -12.0f;   // how far the AGC may turn speech down
constexpr float kAgcUpFastDb = 0.25f;     // 25 dB/s while the level estimate converges
constexpr float kAgcUpDb = 0.05f;         // 5 dB/s afterwards (slow release)
constexpr float kAgcDownDb = 0.5f;        // 50 dB/s when speech gets too loud
constexpr int kAgcFastFrames = 50;        // speech frames of fast convergence
constexpr int kAgcFastRamp = 48;          // 1 ms gain ramp for a sudden peak
constexpr float kAgcLevelAlpha = 1.0f / 30.0f; // ~300 ms speech level average
constexpr float kAgcPeakHeadroomDb = 4.0f;      // keep speech peaks this far below the ceiling
// Downward expander (part of the AGC stage): frames far below the speech level
// (DF3 residue, speech decay) are not lifted by the AGC. 1:2 below the threshold.
constexpr float kExpThresholdDb = 25.0f;  // below the speech level
constexpr float kExpDepthDb = 12.0f;
constexpr float kExpCloseDb = 1.0f;       // 100 dB/s closing; opens at once
constexpr float kNoiseFloorRiseDb = 0.01f;      // noise floor tracker rises 1 dB/s
constexpr float kSpeechOverFloorDb = 9.0f;      // pre-denoise frame must exceed the floor by this
constexpr float kSpeechMinLsnrDb = 5.0f;        // DF3 local SNR required for speech
constexpr float kSpeechMinDbfs = -60.0f;        // absolute level required for speech

constexpr int kDfLatencyFrames = kDfLatency / kFrame; // pre-DF levels are delayed this much
static_assert(kDfLatency % kFrame == 0, "DF3 latency must be a whole number of frames");
constexpr float kSilenceDb = -120.0f;

constexpr float kMeterDecay = 0.98628f; // 10^(-0.12/20): 12 dB/s peak meter fall-off

inline float db_to_lin(float db) { return std::pow(10.0f, db / 20.0f); }
inline float lin_to_db(float lin) { return 20.0f * std::log10(std::max(lin, 1e-6f)); }
inline float pow_to_db(float p) { return 10.0f * std::log10(std::max(p, 1e-12f)); }
// Level for the per-frame meters: -120 dBFS floor.
inline float meter_pow_db(float p) { return std::max(kSilenceDb, 10.0f * std::log10(std::max(p, 1e-12f))); }
inline float meter_lin_db(float lin) { return std::max(kSilenceDb, 20.0f * std::log10(std::max(lin, 1e-6f))); }

float frame_power(const float *x) {
    float e = 0.0f;
    for (int i = 0; i < kFrame; ++i) e += x[i] * x[i];
    return e / kFrame;
}

float frame_peak(const float *x) {
    float p = 0.0f;
    for (int i = 0; i < kFrame; ++i) p = std::max(p, std::fabs(x[i]));
    return p;
}

// Second-order Butterworth high-pass (RBJ cookbook), transposed direct form II.
struct HighPass {
    float b0 = 1, b1 = 0, b2 = 0, a1 = 0, a2 = 0, z1 = 0, z2 = 0;
    void design(float fc) {
        const float w = 2.0f * float(M_PI) * fc / kRate;
        const float alpha = std::sin(w) / (2.0f * float(M_SQRT1_2));
        const float cw = std::cos(w), a0 = 1.0f + alpha;
        b0 = (1.0f + cw) / 2.0f / a0;
        b1 = -(1.0f + cw) / a0;
        b2 = b0;
        a1 = -2.0f * cw / a0;
        a2 = (1.0f - alpha) / a0;
    }
    float process(float x) {
        const float y = b0 * x + z1;
        z1 = b1 * x - a1 * y + z2;
        z2 = b2 * x - a2 * y;
        return y;
    }
    void flush_denormals() {
        if (std::fabs(z1) < 1e-20f) z1 = 0;
        if (std::fabs(z2) < 1e-20f) z2 = 0;
    }
};

float clampf(float v, float lo, float hi) { return std::min(std::max(v, lo), hi); }

} // namespace

struct vc_chain {
    std::string model_path;
    DFState *df = nullptr;

    // Requested parameters, written by vc_set_params from any thread.
    std::atomic<float> p_gain_db, p_atten_db, p_target_dbfs, p_max_gain_db, p_ceiling_dbfs;
    std::atomic<int> p_denoise, p_agc;

    // Meters (linear peaks and AGC gain in dB).
    std::atomic<float> m_in_peak{0}, m_out_peak{0}, m_agc_db{0};

    // --- Processing state, touched only by vc_process_frame / vc_reset. ---
    float in_gain = 1.0f;       // smoothed linear input gain
    float in_gain_coef = 0.0f;  // one-pole smoothing coefficient
    HighPass hp;

    float applied_atten_db = -1.0f;
    float dry_delay[kDfLatency];
    int dry_pos = 0;
    float df_mix = 1.0f;        // 0 = bypass (delayed dry), 1 = denoised
    int df_warmup = 0;
    bool df_running = true;
    float df_in[kFrame], df_out[kFrame], work[kFrame];

    float noise_floor_db = -50.0f;
    float speech_pow = 0.0f;
    float speech_peak = 0.0f;
    int speech_frames = 0;
    float agc_db = 0.0f;        // AGC gain
    float exp_db = 0.0f;        // expander gain (<= 0)
    float agc_lin = 1.0f;       // applied linear gain at the end of the last frame

    float lim_greq[kLimWindow];
    float lim_box[kLimWindow];
    float lim_delay[kLimDelay];      // samples normalized to their ceiling
    float lim_ceil_delay[kLimDelay]; // ceiling in force when each sample entered
    int lim_pos = 0, lim_dpos = 0;
    float lim_hold = 1.0f;
    int lim_hold_age = 0;
    float lim_env = 1.0f;
    double lim_sum = kLimWindow;
    float lim_release = 0.0f;

    float in_peak = 0.0f, out_peak = 0.0f;

    // Per-frame meters of the last frame and the pre-DF frame powers waiting to line up with DF3.
    vc_frame_meters frame_meters{};
    float pre_pow_delay[kDfLatencyFrames];
    int pre_pow_pos = 0;
};

namespace {

void reset_state(vc_chain *c) {
    c->in_gain = db_to_lin(c->p_gain_db.load(std::memory_order_relaxed));
    c->hp.z1 = c->hp.z2 = 0;
    std::memset(c->dry_delay, 0, sizeof c->dry_delay);
    c->dry_pos = 0;
    c->df_running = c->p_denoise.load(std::memory_order_relaxed) != 0;
    c->df_mix = c->df_running ? 1.0f : 0.0f;
    c->df_warmup = 0;
    c->applied_atten_db = -1.0f;
    c->noise_floor_db = -50.0f;
    c->speech_pow = 0.0f;
    c->speech_peak = 0.0f;
    c->speech_frames = 0;
    c->agc_db = 0.0f;
    c->exp_db = 0.0f;
    c->agc_lin = 1.0f;
    std::fill(c->lim_greq, c->lim_greq + kLimWindow, 1.0f);
    std::fill(c->lim_box, c->lim_box + kLimWindow, 1.0f);
    std::memset(c->lim_delay, 0, sizeof c->lim_delay);
    std::fill(c->lim_ceil_delay, c->lim_ceil_delay + kLimDelay, 1.0f);
    c->lim_pos = c->lim_dpos = 0;
    c->lim_hold = 1.0f;
    c->lim_hold_age = 0;
    c->lim_env = 1.0f;
    c->lim_sum = kLimWindow;
    c->in_peak = c->out_peak = 0.0f;
    std::fill(c->pre_pow_delay, c->pre_pow_delay + kDfLatencyFrames, 0.0f);
    c->pre_pow_pos = 0;
    c->frame_meters = vc_frame_meters{kSilenceDb, kSilenceDb, kSilenceDb, kSilenceDb, kSilenceDb, kSilenceDb, 0.0f, 0};
    c->m_in_peak.store(0);
    c->m_out_peak.store(0);
    c->m_agc_db.store(0);
}

DFState *load_df(const char *path) {
    // The path is UTF-8 on every platform; df_create expects the same.
    std::error_code ec;
    if (!path || !std::filesystem::is_regular_file(std::filesystem::u8path(path), ec)) return nullptr;
    // df_create aborts the process on a corrupt model; a readable regular file is all we can check.
    DFState *df = df_create(path, 100.0f, nullptr);
    if (df) df_set_post_filter_beta(df, kDfPostFilterBeta);
    return df;
}

// AGC: speech-gated level estimate; gain moves only on speech frames, plus the expander.
// Returns true when the gain had to drop at once to keep this frame's peak in headroom.
// `speech` receives the speech gate decision for this frame.
bool update_agc(vc_chain *c, float pre_pow, float post_pow, float post_peak, float lsnr, bool lsnr_valid, bool *speech_out) {
    const float pre_db = pow_to_db(pre_pow);
    const float post_db = pow_to_db(post_pow);

    // Noise floor of the gained, unprocessed signal: falls fast, rises slowly.
    if (pre_db < c->noise_floor_db) c->noise_floor_db += 0.3f * (pre_db - c->noise_floor_db);
    else c->noise_floor_db += kNoiseFloorRiseDb;

    const bool speech = post_db > kSpeechMinDbfs &&
                        pre_db > c->noise_floor_db + kSpeechOverFloorDb &&
                        (!lsnr_valid || lsnr > kSpeechMinLsnrDb);
    *speech_out = speech;

    if (!c->p_agc.load(std::memory_order_relaxed)) {
        // AGC off: return to unity gain.
        c->agc_db = c->agc_db > 0 ? std::max(0.0f, c->agc_db - kAgcDownDb) : std::min(0.0f, c->agc_db + kAgcDownDb);
        c->exp_db = std::min(0.0f, c->exp_db + kAgcDownDb);
        return false;
    }

    if (c->speech_frames > 0) {
        const float below = post_db - (pow_to_db(c->speech_pow) - kExpThresholdDb);
        const float exp_target = below < 0 ? std::max(-kExpDepthDb, below) : 0.0f;
        c->exp_db = exp_target > c->exp_db ? exp_target : std::max(exp_target, c->exp_db - kExpCloseDb);
    }
    if (!speech) return false; // hold the AGC gain during pauses so the noise floor does not pump

    ++c->speech_frames;
    const float a = std::max(kAgcLevelAlpha, 1.0f / c->speech_frames);
    c->speech_pow += a * (post_pow - c->speech_pow);
    // Peak envelope: instant attack, decays ~9 dB per second of speech.
    c->speech_peak = std::max(post_peak, c->speech_peak * 0.99f);

    const float target = c->p_target_dbfs.load(std::memory_order_relaxed);
    const float max_gain = c->p_max_gain_db.load(std::memory_order_relaxed);
    const float ceiling = c->p_ceiling_dbfs.load(std::memory_order_relaxed);
    float want = target - pow_to_db(c->speech_pow);
    // Do not push typical speech peaks into the limiter.
    want = std::min(want, ceiling - kAgcPeakHeadroomDb - lin_to_db(c->speech_peak));
    want = clampf(want, kAgcMinGainDb, max_gain);

    const float up = c->speech_frames < kAgcFastFrames ? kAgcUpFastDb : kAgcUpDb;
    if (want > c->agc_db) c->agc_db = std::min(want, c->agc_db + up);
    else c->agc_db = std::max(want, c->agc_db - kAgcDownDb);

    // A sudden loud syllable: drop at once instead of leaving it all to the limiter.
    const float frame_limit = ceiling - kAgcPeakHeadroomDb - lin_to_db(post_peak);
    if (c->agc_db > frame_limit) {
        c->agc_db = std::max(kAgcMinGainDb, frame_limit);
        return true;
    }
    return false;
}

// Look-ahead peak limiter: windowed minimum of the required gain, release, then a
// box filter of the same length, so the gain reaches its minimum exactly at the peak.
// Runs on x / ceiling with a threshold of 1, and each delayed sample keeps the ceiling
// it entered with, so a ceiling change mid-stream never hard-clips delayed samples.
inline float limit_sample(vc_chain *c, float x, float ceiling) {
    const float xn = x / ceiling;
    const float ax = std::fabs(xn);
    const float greq = ax > 1.0f ? 1.0f / ax : 1.0f;

    c->lim_greq[c->lim_pos] = greq;
    if (greq <= c->lim_hold) {
        c->lim_hold = greq;
        c->lim_hold_age = 0;
    } else if (++c->lim_hold_age >= kLimWindow) {
        c->lim_hold = *std::min_element(c->lim_greq, c->lim_greq + kLimWindow);
        c->lim_hold_age = 0;
    }
    c->lim_env = std::min(c->lim_hold, c->lim_env + (1.0f - c->lim_env) * c->lim_release);

    c->lim_sum += double(c->lim_env) - double(c->lim_box[c->lim_pos]);
    c->lim_box[c->lim_pos] = c->lim_env;
    if (++c->lim_pos == kLimWindow) c->lim_pos = 0;
    const float g = float(c->lim_sum / kLimWindow);

    const float delayed = c->lim_delay[c->lim_dpos];
    const float delayed_ceiling = c->lim_ceil_delay[c->lim_dpos];
    c->lim_delay[c->lim_dpos] = xn;
    c->lim_ceil_delay[c->lim_dpos] = ceiling;
    if (++c->lim_dpos == kLimDelay) c->lim_dpos = 0;
    // The clamp only absorbs float rounding of the running sum.
    return clampf(delayed * g, -1.0f, 1.0f) * delayed_ceiling;
}

} // namespace

extern "C" {

void vc_default_params(vc_params *out) {
    if (!out) return;
    out->input_gain_db = 18.0f;
    out->denoise_enabled = 1;
    out->denoise_atten_db = 100.0f;
    out->agc_enabled = 1;
    out->agc_target_dbfs = -20.0f;
    out->agc_max_gain_db = 18.0f;
    out->limiter_ceiling_dbfs = -1.0f;
}

vc_chain *vc_create(const char *df_model_path, const vc_params *params) {
    DFState *df = load_df(df_model_path);
    if (!df) return nullptr;
    if (df_get_frame_length(df) != size_t(kFrame)) {
        df_free(df);
        return nullptr;
    }
    vc_chain *c = new (std::nothrow) vc_chain();
    if (!c) {
        df_free(df);
        return nullptr;
    }
    c->model_path = df_model_path;
    c->df = df;
    c->hp.design(80.0f);
    c->in_gain_coef = 1.0f - std::exp(-1.0f / (0.02f * kRate));   // 20 ms
    c->lim_release = 1.0f - std::exp(-1.0f / (0.05f * kRate));    // 50 ms
    vc_params p;
    vc_default_params(&p);
    vc_set_params(c, params ? params : &p);
    reset_state(c);
    return c;
}

void vc_set_params(vc_chain *c, const vc_params *p) {
    if (!c || !p) return;
    const auto r = std::memory_order_relaxed;
    c->p_gain_db.store(clampf(p->input_gain_db, 0.0f, 36.0f), r);
    c->p_atten_db.store(clampf(p->denoise_atten_db, 6.0f, 100.0f), r);
    c->p_target_dbfs.store(clampf(p->agc_target_dbfs, -40.0f, -6.0f), r);
    c->p_max_gain_db.store(clampf(p->agc_max_gain_db, 0.0f, 36.0f), r);
    c->p_ceiling_dbfs.store(clampf(p->limiter_ceiling_dbfs, -24.0f, 0.0f), r);
    c->p_agc.store(p->agc_enabled ? 1 : 0, r);
    c->p_denoise.store(p->denoise_enabled ? 1 : 0, std::memory_order_release);
}

size_t vc_frame_length(const vc_chain *) { return kFrame; }

int vc_latency_samples(const vc_chain *) { return kDfLatency + kLimDelay; }

void vc_process_frame(vc_chain *c, const float *in, float *out) {
    const auto r = std::memory_order_relaxed;
    const bool denoise = c->p_denoise.load(std::memory_order_acquire) != 0;
    const float gain_target = db_to_lin(c->p_gain_db.load(r));
    const float ceiling = db_to_lin(c->p_ceiling_dbfs.load(r));
    const float atten = c->p_atten_db.load(r);

    const float raw_peak = frame_peak(in);
    c->in_peak = std::max(raw_peak, c->in_peak * kMeterDecay);
    vc_frame_meters &fm = c->frame_meters;
    fm.raw_peak_dbfs = meter_lin_db(raw_peak);
    fm.raw_rms_dbfs = meter_pow_db(frame_power(in));

    // 1. Input gain (smoothed) and 2. high-pass.
    for (int i = 0; i < kFrame; ++i) {
        c->in_gain += (gain_target - c->in_gain) * c->in_gain_coef;
        c->df_in[i] = c->hp.process(in[i] * c->in_gain);
    }
    c->hp.flush_denormals();
    const float pre_pow = frame_power(c->df_in);
    // The pre-DF power of the frame that DF3 (or the dry delay) outputs now.
    const float pre_pow_aligned = c->pre_pow_delay[c->pre_pow_pos];
    c->pre_pow_delay[c->pre_pow_pos] = pre_pow;
    if (++c->pre_pow_pos == kDfLatencyFrames) c->pre_pow_pos = 0;

    // 3. DF3, with a constant-latency dry path for bypass and cross-fades.
    if (denoise && !c->df_running) {
        c->df_running = true;
        c->df_warmup = kDfWarmupFrames;
    }
    float lsnr = 0.0f;
    if (c->df_running) {
        if (atten != c->applied_atten_db) {
            df_set_atten_lim(c->df, atten);
            c->applied_atten_db = atten;
        }
        std::memcpy(c->work, c->df_in, sizeof c->work); // df_process_frame takes a mutable input
        lsnr = df_process_frame(c->df, c->work, c->df_out);
    }
    const bool fading_in = denoise && c->df_warmup == 0;
    if (c->df_warmup > 0) --c->df_warmup;
    const float mix_target = fading_in ? 1.0f : 0.0f;
    const float mix_step = 1.0f / kDfFadeSamples;
    for (int i = 0; i < kFrame; ++i) {
        const float dry = c->dry_delay[c->dry_pos];
        c->dry_delay[c->dry_pos] = c->df_in[i];
        if (++c->dry_pos == kDfLatency) c->dry_pos = 0;
        if (c->df_mix < mix_target) c->df_mix = std::min(mix_target, c->df_mix + mix_step);
        else if (c->df_mix > mix_target) c->df_mix = std::max(mix_target, c->df_mix - mix_step);
        const float wet = c->df_running ? c->df_out[i] : 0.0f;
        c->work[i] = dry + c->df_mix * (wet - dry);
    }
    const bool lsnr_valid = c->df_running && c->df_mix > 0.5f;
    if (!denoise && c->df_mix == 0.0f) c->df_running = false;

    // 4. Speech-gated AGC, gain interpolated across the frame.
    const float post_pow = frame_power(c->work);
    bool speech = false;
    const bool fast = update_agc(c, pre_pow, post_pow, frame_peak(c->work), lsnr, lsnr_valid, &speech);
    fm.boosted_rms_dbfs = meter_pow_db(pre_pow_aligned);
    fm.denoised_rms_dbfs = meter_pow_db(post_pow);
    fm.speech = speech ? 1 : 0;
    const float agc_from = c->agc_lin, agc_to = db_to_lin(c->agc_db + c->exp_db);
    const int ramp = fast ? kAgcFastRamp : kFrame;
    const float agc_step = (agc_to - agc_from) / ramp;

    // 5. Look-ahead limiter.
    float peak = 0.0f, out_energy = 0.0f;
    for (int i = 0; i < kFrame; ++i) {
        const float g = i < ramp ? agc_from + agc_step * (i + 1) : agc_to;
        const float y = limit_sample(c, c->work[i] * g, ceiling);
        peak = std::max(peak, std::fabs(y));
        out_energy += y * y;
        out[i] = y;
    }
    c->agc_lin = agc_to;
    fm.out_peak_dbfs = meter_lin_db(peak);
    fm.out_rms_dbfs = meter_pow_db(out_energy / kFrame);
    fm.agc_gain_db = c->p_agc.load(r) ? c->agc_db : 0.0f;

    c->out_peak = std::max(peak, c->out_peak * kMeterDecay);
    c->m_in_peak.store(c->in_peak, r);
    c->m_out_peak.store(c->out_peak, r);
    c->m_agc_db.store(c->p_agc.load(r) ? c->agc_db : 0.0f, r);
}

void vc_get_meters(const vc_chain *c, float *in_peak_dbfs, float *out_peak_dbfs, float *agc_gain_db) {
    if (!c) return;
    const auto r = std::memory_order_relaxed;
    if (in_peak_dbfs) *in_peak_dbfs = 20.0f * std::log10(std::max(c->m_in_peak.load(r), 1e-6f));
    if (out_peak_dbfs) *out_peak_dbfs = 20.0f * std::log10(std::max(c->m_out_peak.load(r), 1e-6f));
    if (agc_gain_db) *agc_gain_db = c->m_agc_db.load(r);
}

void vc_get_frame_meters(const vc_chain *c, vc_frame_meters *out) {
    if (!c || !out) return;
    *out = c->frame_meters;
}

void vc_reset(vc_chain *c) {
    if (!c) return;
    // DF3 has no reset entry point; a fresh instance clears its recurrent state.
    if (DFState *fresh = load_df(c->model_path.c_str())) {
        df_free(c->df);
        c->df = fresh;
    }
    reset_state(c);
}

void vc_destroy(vc_chain *c) {
    if (!c) return;
    df_free(c->df);
    delete c;
}

} // extern "C"
