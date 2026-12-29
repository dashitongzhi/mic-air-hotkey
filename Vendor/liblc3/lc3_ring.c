#include "lc3_bridge.h"
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

struct MicAirAudioRing {
    _Atomic uint32_t write_idx;
    _Atomic uint32_t read_idx;
    float samples[MIC_AIR_RING_CAPACITY];
};

MicAirAudioRing *mic_air_ring_create(void) {
    MicAirAudioRing *ring = (MicAirAudioRing *)calloc(1, sizeof(MicAirAudioRing));
    if (!ring) return NULL;
    atomic_init(&ring->write_idx, 0u);
    atomic_init(&ring->read_idx, 0u);
    return ring;
}

void mic_air_ring_destroy(MicAirAudioRing *ring) {
    free(ring);
}

void mic_air_ring_reset(MicAirAudioRing *ring) {
    if (!ring) return;
    uint32_t w = atomic_load_explicit(&ring->write_idx, memory_order_acquire);
    atomic_store_explicit(&ring->read_idx, w, memory_order_release);
}

uint32_t mic_air_ring_available(const MicAirAudioRing *ring) {
    if (!ring) return 0u;
    uint32_t w = atomic_load_explicit(&ring->write_idx, memory_order_acquire);
    uint32_t r = atomic_load_explicit(&ring->read_idx, memory_order_acquire);
    return w - r;
}

uint32_t mic_air_ring_write(MicAirAudioRing *ring, const float *samples, uint32_t count) {
    if (!ring || !samples || count == 0u) return 0u;
    uint32_t w = atomic_load_explicit(&ring->write_idx, memory_order_relaxed);
    uint32_t r = atomic_load_explicit(&ring->read_idx, memory_order_acquire);
    uint32_t free_space = MIC_AIR_RING_CAPACITY - (w - r);
    uint32_t to_write = count < free_space ? count : free_space;
    if (to_write == 0u) return 0u;

    uint32_t start = w & MIC_AIR_RING_MASK;
    uint32_t first = MIC_AIR_RING_CAPACITY - start;
    if (first > to_write) first = to_write;
    memcpy(&ring->samples[start], samples, (size_t)first * sizeof(float));
    uint32_t second = to_write - first;
    if (second > 0u) {
        memcpy(&ring->samples[0], samples + first, (size_t)second * sizeof(float));
    }
    atomic_store_explicit(&ring->write_idx, w + to_write, memory_order_release);
    return to_write;
}

uint32_t mic_air_ring_read(MicAirAudioRing *ring, float *out_samples, uint32_t count) {
    if (!ring || !out_samples || count == 0u) return 0u;
    uint32_t r = atomic_load_explicit(&ring->read_idx, memory_order_relaxed);
    uint32_t w = atomic_load_explicit(&ring->write_idx, memory_order_acquire);
    uint32_t avail = w - r;
    uint32_t to_read = count < avail ? count : avail;
    if (to_read == 0u) return 0u;

    uint32_t start = r & MIC_AIR_RING_MASK;
    uint32_t first = MIC_AIR_RING_CAPACITY - start;
    if (first > to_read) first = to_read;
    memcpy(out_samples, &ring->samples[start], (size_t)first * sizeof(float));
    uint32_t second = to_read - first;
    if (second > 0u) {
        memcpy(out_samples + first, &ring->samples[0], (size_t)second * sizeof(float));
    }
    atomic_store_explicit(&ring->read_idx, r + to_read, memory_order_release);
    return to_read;
}

uint32_t mic_air_ring_trim_to(MicAirAudioRing *ring, uint32_t max_fill, uint32_t target_fill) {
    if (!ring || target_fill >= max_fill) return 0u;
    uint32_t r = atomic_load_explicit(&ring->read_idx, memory_order_relaxed);
    uint32_t w = atomic_load_explicit(&ring->write_idx, memory_order_acquire);
    uint32_t avail = w - r;
    if (avail <= max_fill) return 0u;
    uint32_t drop = avail - target_fill;
    atomic_store_explicit(&ring->read_idx, r + drop, memory_order_release);
    return drop;
}
