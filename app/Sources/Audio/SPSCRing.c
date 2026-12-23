#include "SPSCRing.h"
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

struct me_ring {
    float *buf;
    uint32_t mask;
    _Atomic uint64_t head; // total samples written (writer owns)
    _Atomic uint64_t tail; // total samples read (reader owns)
};

me_ring *me_ring_create(uint32_t capacity) {
    uint32_t cap = 1;
    while (cap < capacity) cap <<= 1;
    me_ring *r = calloc(1, sizeof *r);
    if (!r) return NULL;
    r->buf = calloc(cap, sizeof(float));
    if (!r->buf) { free(r); return NULL; }
    r->mask = cap - 1;
    atomic_init(&r->head, 0);
    atomic_init(&r->tail, 0);
    return r;
}

void me_ring_destroy(me_ring *r) {
    if (!r) return;
    free(r->buf);
    free(r);
}

uint32_t me_ring_available(const me_ring *r) {
    uint64_t h = atomic_load_explicit(&((me_ring *)r)->head, memory_order_acquire);
    uint64_t t = atomic_load_explicit(&((me_ring *)r)->tail, memory_order_acquire);
    return (uint32_t)(h - t);
}

uint32_t me_ring_space(const me_ring *r) {
    return r->mask + 1 - me_ring_available(r);
}

// Copies n samples between the ring and a linear buffer, handling wrap-around.
static void copy_wrapped(me_ring *r, uint64_t pos, float *linear, uint32_t n, int to_ring) {
    uint32_t start = (uint32_t)(pos & r->mask);
    uint32_t first = r->mask + 1 - start;
    if (first > n) first = n;
    if (to_ring) {
        memcpy(r->buf + start, linear, first * sizeof(float));
        memcpy(r->buf, linear + first, (n - first) * sizeof(float));
    } else {
        memcpy(linear, r->buf + start, first * sizeof(float));
        memcpy(linear + first, r->buf, (n - first) * sizeof(float));
    }
}

uint32_t me_ring_write(me_ring *r, const float *src, uint32_t n) {
    uint64_t h = atomic_load_explicit(&r->head, memory_order_relaxed);
    uint64_t t = atomic_load_explicit(&r->tail, memory_order_acquire);
    uint32_t space = r->mask + 1 - (uint32_t)(h - t);
    if (n > space) n = space;
    if (n == 0) return 0;
    copy_wrapped(r, h, (float *)src, n, 1);
    atomic_store_explicit(&r->head, h + n, memory_order_release);
    return n;
}

uint32_t me_ring_read(me_ring *r, float *dst, uint32_t n) {
    uint64_t t = atomic_load_explicit(&r->tail, memory_order_relaxed);
    uint64_t h = atomic_load_explicit(&r->head, memory_order_acquire);
    uint32_t avail = (uint32_t)(h - t);
    if (n > avail) n = avail;
    if (n == 0) return 0;
    copy_wrapped(r, t, dst, n, 0);
    atomic_store_explicit(&r->tail, t + n, memory_order_release);
    return n;
}

uint32_t me_ring_skip(me_ring *r, uint32_t n) {
    uint64_t t = atomic_load_explicit(&r->tail, memory_order_relaxed);
    uint64_t h = atomic_load_explicit(&r->head, memory_order_acquire);
    uint32_t avail = (uint32_t)(h - t);
    if (n > avail) n = avail;
    atomic_store_explicit(&r->tail, t + n, memory_order_release);
    return n;
}
