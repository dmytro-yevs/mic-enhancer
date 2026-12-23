#include "TakeRecorder.h"
#include <stdlib.h>
#include <string.h>

struct me_take_recorder {
    int32_t state;     // atomic
    uint32_t progress; // atomic, original samples recorded
    uint32_t capacity;
    // Written by the control side before ARMED is published.
    uint32_t length, delay;
    // DSP thread only.
    uint32_t take_length, original_n, processed_n, skip;
    float *original, *processed;
};

me_take_recorder *me_take_recorder_create(uint32_t capacity) {
    me_take_recorder *r = calloc(1, sizeof *r);
    if (!r) return NULL;
    r->original = calloc(capacity, sizeof(float));
    r->processed = calloc(capacity, sizeof(float));
    if (!r->original || !r->processed) { me_take_recorder_destroy(r); return NULL; }
    r->capacity = capacity;
    return r;
}

void me_take_recorder_destroy(me_take_recorder *r) {
    if (!r) return;
    free(r->original);
    free(r->processed);
    free(r);
}

void me_take_recorder_start(me_take_recorder *r, uint32_t length, uint32_t processed_delay) {
    r->length = length < r->capacity ? length : r->capacity;
    r->delay = processed_delay;
    __atomic_store_n(&r->progress, 0, __ATOMIC_RELAXED);
    __atomic_store_n(&r->state, ME_TAKE_ARMED, __ATOMIC_RELEASE);
}

void me_take_recorder_cancel(me_take_recorder *r) {
    __atomic_store_n(&r->state, ME_TAKE_IDLE, __ATOMIC_RELEASE);
    __atomic_store_n(&r->progress, 0, __ATOMIC_RELAXED);
}

int32_t me_take_recorder_state(const me_take_recorder *r) { return __atomic_load_n(&r->state, __ATOMIC_ACQUIRE); }
uint32_t me_take_recorder_length(const me_take_recorder *r) { return r->length; }
uint32_t me_take_recorder_progress(const me_take_recorder *r) { return __atomic_load_n(&r->progress, __ATOMIC_RELAXED); }
const float *me_take_recorder_original(const me_take_recorder *r) { return r->original; }
const float *me_take_recorder_processed(const me_take_recorder *r) { return r->processed; }

void me_take_recorder_write(me_take_recorder *r, const float *original, const float *processed, uint32_t n) {
    int32_t state = __atomic_load_n(&r->state, __ATOMIC_ACQUIRE);
    if (state == ME_TAKE_ARMED) {
        int32_t expected = ME_TAKE_ARMED;
        if (!__atomic_compare_exchange_n(&r->state, &expected, ME_TAKE_RECORDING, 0, __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE)) return;
        r->take_length = r->length;
        r->original_n = 0;
        r->processed_n = 0;
        r->skip = r->delay;
        state = ME_TAKE_RECORDING;
    }
    if (state != ME_TAKE_RECORDING) return;

    const uint32_t length = r->take_length;
    uint32_t k = length - r->original_n;
    if (k > n) k = n;
    memcpy(r->original + r->original_n, original, k * sizeof(float));
    r->original_n += k;

    uint32_t skipped = r->skip < n ? r->skip : n;
    r->skip -= skipped;
    uint32_t m = length - r->processed_n;
    if (m > n - skipped) m = n - skipped;
    memcpy(r->processed + r->processed_n, processed + skipped, m * sizeof(float));
    r->processed_n += m;

    __atomic_store_n(&r->progress, r->original_n, __ATOMIC_RELAXED);
    if (r->original_n == length && r->processed_n == length) {
        int32_t expected = ME_TAKE_RECORDING; // fails if the take was cancelled or re-armed meanwhile
        __atomic_compare_exchange_n(&r->state, &expected, ME_TAKE_DONE, 0, __ATOMIC_ACQ_REL, __ATOMIC_RELAXED);
    }
}
