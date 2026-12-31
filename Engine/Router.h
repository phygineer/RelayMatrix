#ifndef RELAY_ROUTER_H
#define RELAY_ROUTER_H
#include <CoreAudio/CoreAudio.h>
#include <stdint.h>
#define RM_MAX_ENDPOINTS 12
typedef struct RMEngine RMEngine;
// Hold selected hardware inputs open while Bluetooth negotiates duplex mode.
RMEngine *rm_prime_inputs(const AudioDeviceID *inputs,uint32_t count,int32_t *error);
// Return a stopped, fully configured graph, or NULL with failing OSStatus.
RMEngine *rm_engine_create(const AudioDeviceID *inputs, const AudioObjectID *tapIDs, uint32_t inputCount,
                          const AudioDeviceID *outputs, uint32_t outputCount, int32_t *error);
int32_t rm_engine_start(RMEngine *e);
void rm_engine_destroy(RMEngine *e);
void rm_engine_gain(RMEngine *e,uint32_t source,uint32_t destination,float gain);
void rm_engine_master(RMEngine *e,uint32_t destination,float gain);
float rm_engine_input_peak(RMEngine *e,uint32_t source);
float rm_engine_output_peak(RMEngine *e,uint32_t destination);
uint64_t rm_engine_xruns(RMEngine *e);
// Recording state: 0 = off, 1 = recording, 2 = paused.
// Recording mode: 0 = output bus (destination index), 1 = source group mix (48 kHz, source_mask bitmask).
void rm_engine_rec_set(RMEngine *e,int32_t state,int32_t mode,uint32_t destination,uint32_t source_mask);
uint32_t rm_engine_rec_drain(RMEngine *e,float *stereo,uint32_t max_frames);
double rm_engine_rec_rate(RMEngine *e,int32_t mode,uint32_t destination);
// Independent multi-source 48 kHz tap for on-device transcription.
void rm_engine_tr_set(RMEngine *e,int32_t active,uint32_t source_mask);
uint32_t rm_engine_tr_drain(RMEngine *e,float *stereo,uint32_t max_frames);
#endif
