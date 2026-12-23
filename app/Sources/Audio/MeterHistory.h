// Lock-free history of per-frame meter records (vc_frame_meters), one record per DSP frame.
// One real-time thread pushes; any number of readers copy the newest records. Readers never
// block the writer: they re-check the write count after copying and drop records that were
// overwritten meanwhile. No allocations or locks after creation.
#pragma once
#include <stdint.h>
#include "voice_chain.h"

typedef struct me_meter_history me_meter_history;

me_meter_history *me_meter_history_create(uint32_t capacity); // rounded up to a power of two
void me_meter_history_destroy(me_meter_history *h);

// Writer (DSP thread).
void me_meter_history_push(me_meter_history *h, const vc_frame_meters *record);

// Records pushed since creation or the last clear.
uint64_t me_meter_history_count(const me_meter_history *h);

// Copies up to `n` of the newest records into `dst`, oldest first, and returns how many were
// copied. `*end_count` (optional) receives the write count the copy ends at.
uint32_t me_meter_history_latest(const me_meter_history *h, vc_frame_meters *dst, uint32_t n, uint64_t *end_count);

// Forgets all records. Call only while no thread pushes.
void me_meter_history_clear(me_meter_history *h);
