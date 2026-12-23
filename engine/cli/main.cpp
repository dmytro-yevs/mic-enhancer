// voicechain-cli: runs a mono 48 kHz WAV file through the voice chain and prints level statistics.
#include "voice_chain.h"

#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
#include <time.h>
#include <vector>

#ifndef VC_DEFAULT_MODEL_PATH
#define VC_DEFAULT_MODEL_PATH ""
#endif

namespace {

uint32_t u32(const uint8_t *p) { return p[0] | p[1] << 8 | p[2] << 16 | uint32_t(p[3]) << 24; }
uint16_t u16(const uint8_t *p) { return uint16_t(p[0] | p[1] << 8); }

// Reads PCM 16/24/32-bit or float32 WAV; multi-channel input is mixed to mono.
bool read_wav(const char *path, std::vector<float> &out, int &rate) {
    FILE *f = std::fopen(path, "rb");
    if (!f) return false;
    std::vector<uint8_t> d;
    uint8_t buf[65536];
    size_t n;
    while ((n = std::fread(buf, 1, sizeof buf, f)) > 0) d.insert(d.end(), buf, buf + n);
    std::fclose(f);
    if (d.size() < 12 || std::memcmp(d.data(), "RIFF", 4) || std::memcmp(d.data() + 8, "WAVE", 4)) return false;

    int fmt = 0, ch = 0, bits = 0;
    const uint8_t *data = nullptr;
    size_t data_len = 0;
    for (size_t pos = 12; pos + 8 <= d.size();) {
        const uint8_t *chunk = d.data() + pos;
        size_t len = std::min<size_t>(u32(chunk + 4), d.size() - pos - 8);
        if (!std::memcmp(chunk, "fmt ", 4) && len >= 16) {
            fmt = u16(chunk + 8);
            ch = u16(chunk + 10);
            rate = int(u32(chunk + 12));
            bits = u16(chunk + 22);
            if (fmt == 0xFFFE && len >= 26) fmt = u16(chunk + 32); // WAVE_FORMAT_EXTENSIBLE sub-format
        } else if (!std::memcmp(chunk, "data", 4)) {
            data = chunk + 8;
            data_len = len;
        }
        pos += 8 + len + (len & 1);
    }
    const bool ok_fmt = (fmt == 1 && (bits == 16 || bits == 24 || bits == 32)) || (fmt == 3 && bits == 32);
    if (!data || ch < 1 || !ok_fmt) return false;

    const size_t bps = bits / 8, frames = data_len / (bps * ch);
    out.assign(frames, 0.0f);
    for (size_t i = 0; i < frames; ++i) {
        float sum = 0;
        for (int c = 0; c < ch; ++c) {
            const uint8_t *s = data + (i * ch + c) * bps;
            float v;
            if (fmt == 3) std::memcpy(&v, s, 4);
            else if (bits == 16) v = int16_t(u16(s)) / 32768.0f;
            else if (bits == 24) v = float(int32_t(uint32_t(s[0]) << 8 | uint32_t(s[1]) << 16 | uint32_t(s[2]) << 24) >> 8) / 8388608.0f;
            else v = float(int32_t(u32(s)) / 2147483648.0);
            sum += v;
        }
        out[i] = sum / ch;
    }
    return true;
}

// Writes mono float32 WAV.
bool write_wav(const char *path, const std::vector<float> &x, int rate) {
    FILE *f = std::fopen(path, "wb");
    if (!f) return false;
    auto w32 = [&](uint32_t v) { std::fwrite(&v, 4, 1, f); };
    auto w16 = [&](uint16_t v) { std::fwrite(&v, 2, 1, f); };
    const uint32_t bytes = uint32_t(x.size() * 4);
    std::fwrite("RIFF", 1, 4, f); w32(36 + bytes); std::fwrite("WAVE", 1, 4, f);
    std::fwrite("fmt ", 1, 4, f); w32(16); w16(3); w16(1); w32(rate); w32(rate * 4); w16(4); w16(32);
    std::fwrite("data", 1, 4, f); w32(bytes);
    std::fwrite(x.data(), 4, x.size(), f);
    return std::fclose(f) == 0;
}

float db(double lin) { return float(20.0 * std::log10(std::max(lin, 1e-9))); }
float pdb(double pow) { return float(10.0 * std::log10(std::max(pow, 1e-18))); }

double peak(const std::vector<float> &x) {
    double p = 0;
    for (float v : x) p = std::max(p, double(std::fabs(v)));
    return p;
}

double mean_pow(const std::vector<float> &x) {
    double e = 0;
    for (float v : x) e += double(v) * v;
    return x.empty() ? 0 : e / x.size();
}

void usage() {
    std::fprintf(stderr, "usage: voicechain-cli in.wav out.wav [--gain DB] [--atten DB] [--no-denoise] [--no-agc] [--model PATH]\n");
}

} // namespace

int main(int argc, char **argv) {
    if (argc < 3) { usage(); return 2; }
    const char *in_path = argv[1], *out_path = argv[2];
    std::string model = std::getenv("VC_MODEL_PATH") ? std::getenv("VC_MODEL_PATH") : VC_DEFAULT_MODEL_PATH;
    vc_params p;
    vc_default_params(&p);
    for (int i = 3; i < argc; ++i) {
        std::string a = argv[i];
        if (a == "--gain" && i + 1 < argc) p.input_gain_db = std::strtof(argv[++i], nullptr);
        else if (a == "--atten" && i + 1 < argc) p.denoise_atten_db = std::strtof(argv[++i], nullptr);
        else if (a == "--no-denoise") p.denoise_enabled = 0;
        else if (a == "--no-agc") p.agc_enabled = 0;
        else if (a == "--model" && i + 1 < argc) model = argv[++i];
        else { usage(); return 2; }
    }

    std::vector<float> in;
    int rate = 0;
    if (!read_wav(in_path, in, rate)) { std::fprintf(stderr, "cannot read WAV: %s\n", in_path); return 1; }
    if (rate != 48000) { std::fprintf(stderr, "unsupported sample rate %d (need 48000)\n", rate); return 1; }

    vc_chain *chain = vc_create(model.c_str(), &p);
    if (!chain) { std::fprintf(stderr, "cannot load DF3 model: %s\n", model.c_str()); return 1; }
    const size_t frame = vc_frame_length(chain);
    const size_t latency = size_t(vc_latency_samples(chain));

    // Pad by the latency so the trimmed output lines up with the input sample for sample.
    std::vector<float> padded(in);
    padded.resize((in.size() + latency + frame - 1) / frame * frame, 0.0f);
    std::vector<float> processed(padded.size());
    // Wall time includes preemption by other processes; thread CPU time does not.
    std::vector<double> wall_us, cpu_us;
    auto cpu_now = [] { return double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)) / 1000.0; };
    for (size_t pos = 0; pos < padded.size(); pos += frame) {
        auto t0 = std::chrono::steady_clock::now();
        const double c0 = cpu_now();
        vc_process_frame(chain, padded.data() + pos, processed.data() + pos);
        cpu_us.push_back(cpu_now() - c0);
        wall_us.push_back(std::chrono::duration<double, std::micro>(std::chrono::steady_clock::now() - t0).count());
    }
    vc_destroy(chain);
    std::vector<float> out(processed.begin() + latency, processed.begin() + latency + in.size());
    if (!write_wav(out_path, out, rate)) { std::fprintf(stderr, "cannot write WAV: %s\n", out_path); return 1; }

    // Classify 10 ms input frames against the input noise floor (10th percentile of frame RMS):
    // speech = floor + 12 dB or more; pause = runs of >= 200 ms at floor + 6 dB or less,
    // skipping the first 50 ms of each run (speech decay).
    const size_t nf = in.size() / frame;
    std::vector<double> e_in(nf, 0), e_out(nf, 0);
    std::vector<float> frame_db(nf);
    for (size_t k = 0; k < nf; ++k) {
        for (size_t i = 0; i < frame; ++i) {
            e_in[k] += double(in[k * frame + i]) * in[k * frame + i];
            e_out[k] += double(out[k * frame + i]) * out[k * frame + i];
        }
        frame_db[k] = pdb(e_in[k] / frame);
    }
    std::vector<float> sorted(frame_db);
    std::sort(sorted.begin(), sorted.end());
    const float floor_db = sorted.empty() ? -120 : sorted[sorted.size() / 10];
    double sp_in = 0, sp_out = 0, pa_in = 0, pa_out = 0;
    size_t n_sp = 0, n_pa = 0;
    for (size_t k = 0; k < nf;) {
        if (frame_db[k] >= floor_db + 12) { sp_in += e_in[k]; sp_out += e_out[k]; ++n_sp; }
        if (frame_db[k] > floor_db + 6) { ++k; continue; }
        size_t end = k;
        while (end < nf && frame_db[end] <= floor_db + 6) ++end;
        if (end - k >= 20)
            for (size_t j = k + 5; j < end; ++j) { pa_in += e_in[j]; pa_out += e_out[j]; ++n_pa; }
        k = end;
    }
    const double ceiling = std::pow(10.0, p.limiter_ceiling_dbfs / 20.0);
    size_t over = 0;
    for (float v : out) over += std::fabs(v) > ceiling;

    auto timing = [](const char *name, std::vector<double> t) {
        std::sort(t.begin(), t.end());
        double sum = 0;
        for (double v : t) sum += v;
        std::printf("timing: %-4s mean %4.0f us  p99 %5.0f us  max %5.0f us per 10 ms frame (%zu frames)\n", name,
                    sum / t.size(), t[t.size() * 99 / 100], t.back(), t.size());
    };

    std::printf("input : peak %6.1f dBFS  rms %6.1f dBFS  speech rms %6.1f  pause rms %6.1f\n",
                db(peak(in)), pdb(mean_pow(in)), n_sp ? pdb(sp_in / (n_sp * frame)) : -180.0f,
                n_pa ? pdb(pa_in / (n_pa * frame)) : -180.0f);
    std::printf("output: peak %6.1f dBFS  rms %6.1f dBFS  speech rms %6.1f  pause rms %6.1f\n",
                db(peak(out)), pdb(mean_pow(out)), n_sp ? pdb(sp_out / (n_sp * frame)) : -180.0f,
                n_pa ? pdb(pa_out / (n_pa * frame)) : -180.0f);
    std::printf("frames: %zu speech, %zu pause of %zu; samples over %.1f dBFS ceiling: %zu\n",
                n_sp, n_pa, nf, p.limiter_ceiling_dbfs, over);
    timing("cpu", cpu_us);
    timing("wall", wall_us);
    std::printf("latency: %zu samples\n", latency);
    return 0;
}
