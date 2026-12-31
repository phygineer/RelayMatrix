#ifndef RELAY_DSP_H
#define RELAY_DSP_H
#include <stdint.h>
#include <stdatomic.h>
#include <stdbool.h>
#define RM_RING_CAPACITY 32768u
typedef struct {
    _Atomic uint64_t write, read;
    _Atomic uint64_t dropped, underruns;
    float samples[RM_RING_CAPACITY * 2];
    double phase;
    bool primed;
    float lastGain;
} RMRing;
RMRing *rm_ring_new(void);
void rm_ring_free(RMRing *r);
void rm_ring_push(RMRing *r, const float *in, uint32_t frames, uint32_t channels);
uint32_t rm_ring_pop(RMRing *r, float *stereo, uint32_t max_frames);
void rm_ring_mix(RMRing *r, float *stereo, uint32_t frames, double inputRate, double outputRate, float gain);
float rm_clip(float x);
#endif
