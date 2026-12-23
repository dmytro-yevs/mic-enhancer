// Records a fixed-length take of two signals on the DSP thread: the original input of the chain
// and its processed output, time-aligned by skipping the chain latency on the processed side.
// Buffers are allocated at creation; the DSP side does not allocate, lock or block.
#pragma once
#include <stdint.h>

typedef struct me_take_recorder me_take_recorder;

enum {
    ME_TAKE_IDLE = 0,
    ME_TAKE_ARMED = 1,     // requested; the DSP thread starts at its next frame
    ME_TAKE_RECORDING = 2,
    ME_TAKE_DONE = 3,      // both buffers hold `length` samples
};

me_take_recorder *me_take_recorder_create(uint32_t capacity);
void me_take_recorder_destroy(me_take_recorder *r);

// Control side (one thread, e.g. main). `length` is clamped to the capacity; the processed
// signal starts `processed_delay` samples later than the original.
void me_take_recorder_start(me_take_recorder *r, uint32_t length, uint32_t processed_delay);
void me_take_recorder_cancel(me_take_recorder *r);
int32_t me_take_recorder_state(const me_take_recorder *r);
uint32_t me_take_recorder_length(const me_take_recorder *r);
uint32_t me_take_recorder_progress(const me_take_recorder *r); // original samples recorded
// Valid to read only in ME_TAKE_DONE.
const float *me_take_recorder_original(const me_take_recorder *r);
const float *me_take_recorder_processed(const me_take_recorder *r);

// DSP thread: offers one block of the chain's input and the matching output block.
void me_take_recorder_write(me_take_recorder *r, const float *original, const float *processed, uint32_t n);
