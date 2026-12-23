// Lock-free single-producer / single-consumer ring of Float32 samples.
// One thread may write and one other thread may read concurrently.
// Neither side allocates, locks or blocks.
#pragma once
#include <stdint.h>

typedef struct me_ring me_ring;

me_ring *me_ring_create(uint32_t capacity); // capacity is rounded up to a power of two
void me_ring_destroy(me_ring *r);

uint32_t me_ring_available(const me_ring *r); // samples ready to read
uint32_t me_ring_space(const me_ring *r);     // samples that can be written

// Writer side. Writes as much as fits and returns the count written (excess is dropped).
uint32_t me_ring_write(me_ring *r, const float *src, uint32_t n);

// Reader side. Reads up to n samples and returns the count read.
uint32_t me_ring_read(me_ring *r, float *dst, uint32_t n);
// Reader side. Discards up to n of the oldest samples and returns the count discarded.
uint32_t me_ring_skip(me_ring *r, uint32_t n);
