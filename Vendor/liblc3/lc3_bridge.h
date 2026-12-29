#ifndef MIC_AIR_LC3_BRIDGE_H
#define MIC_AIR_LC3_BRIDGE_H

#include <stdint.h>
#include <stddef.h>
#include <stdbool.h>
#include "lc3.h"

/* Lock-free single-producer single-consumer float ring buffer for CoreAudio IOProc.
 * Producer: Bluetooth LC3 decode serial queue.
 * Consumer: CoreAudio real-time output IOProc (zero locks, zero allocations). */
#define MIC_AIR_RING_CAPACITY 32768u /* power of 2 (~682 ms at 48 kHz mono) */
#define MIC_AIR_RING_MASK (MIC_AIR_RING_CAPACITY - 1u)

typedef struct MicAirAudioRing MicAirAudioRing;

MicAirAudioRing *mic_air_ring_create(void);
void mic_air_ring_destroy(MicAirAudioRing *ring);
/* Must only be called when the consumer IOProc is stopped. */
void mic_air_ring_reset(MicAirAudioRing *ring);
uint32_t mic_air_ring_available(const MicAirAudioRing *ring);
uint32_t mic_air_ring_write(MicAirAudioRing *ring, const float *samples, uint32_t count);
uint32_t mic_air_ring_read(MicAirAudioRing *ring, float *out_samples, uint32_t count);
/* Consumer-thread only: drop oldest excess samples when fill exceeds max_fill, keeping target_fill. */
uint32_t mic_air_ring_trim_to(MicAirAudioRing *ring, uint32_t max_fill, uint32_t target_fill);

#endif /* MIC_AIR_LC3_BRIDGE_H */
