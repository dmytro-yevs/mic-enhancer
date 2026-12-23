#include "MeterHistory.h"
#include <stdlib.h>
#include <string.h>

struct me_meter_history {
    uint64_t count; // atomic: records written
    uint32_t mask;
    vc_frame_meters *records;
};

me_meter_history *me_meter_history_create(uint32_t capacity) {
    uint32_t size = 1;
    while (size < capacity) size <<= 1;
    me_meter_history *h = calloc(1, sizeof *h);
    if (!h) return NULL;
    h->records = calloc(size, sizeof *h->records);
    if (!h->records) { free(h); return NULL; }
    h->mask = size - 1;
    return h;
}

void me_meter_history_destroy(me_meter_history *h) {
    if (!h) return;
    free(h->records);
    free(h);
}

void me_meter_history_push(me_meter_history *h, const vc_frame_meters *record) {
    const uint64_t n = __atomic_load_n(&h->count, __ATOMIC_RELAXED);
    h->records[n & h->mask] = *record;
    __atomic_store_n(&h->count, n + 1, __ATOMIC_RELEASE);
}

uint64_t me_meter_history_count(const me_meter_history *h) {
    return __atomic_load_n(&h->count, __ATOMIC_ACQUIRE);
}

uint32_t me_meter_history_latest(const me_meter_history *h, vc_frame_meters *dst, uint32_t n, uint64_t *end_count) {
    const uint64_t end = __atomic_load_n(&h->count, __ATOMIC_ACQUIRE);
    const uint64_t capacity = (uint64_t)h->mask + 1;
    // Keep a margin of slots the writer may fill while we copy.
    const uint64_t usable = capacity > 64 ? capacity - 64 : capacity / 2;
    uint64_t take = n;
    if (take > end) take = end;
    if (take > usable) take = usable;
    const uint64_t start = end - take;
    for (uint64_t i = 0; i < take; ++i) dst[i] = h->records[(start + i) & h->mask];
    // Records the writer overwrote during the copy are unreliable: drop them from the front.
    __atomic_thread_fence(__ATOMIC_ACQUIRE);
    const uint64_t now = __atomic_load_n(&h->count, __ATOMIC_RELAXED);
    // The writer may be rewriting the slot of record `now` (which held `now - capacity`).
    const uint64_t oldest_valid = now >= capacity ? now - capacity + 1 : 0;
    uint64_t drop = oldest_valid > start ? oldest_valid - start : 0;
    if (drop > take) drop = take;
    if (drop > 0) memmove(dst, dst + drop, (size_t)(take - drop) * sizeof *dst);
    if (end_count) *end_count = end;
    return (uint32_t)(take - drop);
}

void me_meter_history_clear(me_meter_history *h) {
    __atomic_store_n(&h->count, 0, __ATOMIC_RELEASE);
}
