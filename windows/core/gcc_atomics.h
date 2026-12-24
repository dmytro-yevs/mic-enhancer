// The subset of the GCC atomic builtins that the shared C helpers use, for MSVC on x64.
// Aligned 32 and 64-bit accesses are atomic there, and /volatile:ms gives volatile loads
// acquire and volatile stores release semantics.
#pragma once
#if !defined(_M_X64)
#error "gcc_atomics.h relies on the x64 memory model"
#endif
#include <intrin.h>
#include <stdint.h>

#define __ATOMIC_RELAXED 0
#define __ATOMIC_ACQUIRE 2
#define __ATOMIC_RELEASE 3
#define __ATOMIC_ACQ_REL 4

#define __atomic_load_n(p, order) (*(const volatile __typeof__(*(p)) *)(p))
#define __atomic_store_n(p, value, order) ((void)(*(volatile __typeof__(*(p)) *)(p) = (value)))
#define __atomic_thread_fence(order) _ReadWriteBarrier() // x64 does not reorder loads

static __forceinline int me_cas_i32(volatile int32_t *p, int32_t *expected, int32_t desired) {
    const int32_t seen = (int32_t)_InterlockedCompareExchange((volatile long *)p, desired, *expected);
    if (seen == *expected) return 1;
    *expected = seen;
    return 0;
}
#define __atomic_compare_exchange_n(p, expected, desired, weak, success, failure) me_cas_i32((p), (expected), (desired))
