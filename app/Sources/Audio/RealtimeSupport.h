// Helpers for the real-time audio threads: Mach real-time scheduling and plain atomics
// that Swift can use without the Synchronization module (macOS 15+).
#pragma once
#include <stdint.h>

// Promotes the calling thread to the Mach time-constraint class. Times are in milliseconds.
// Returns 0 on success.
int me_thread_set_realtime(double period_ms, double computation_ms, double constraint_ms);

static inline int32_t me_atomic_load(const int32_t *p) { return __atomic_load_n(p, __ATOMIC_ACQUIRE); }
static inline void me_atomic_store(int32_t *p, int32_t v) { __atomic_store_n(p, v, __ATOMIC_RELEASE); }
static inline void me_atomic_increment(int32_t *p) { __atomic_fetch_add(p, 1, __ATOMIC_RELAXED); }
