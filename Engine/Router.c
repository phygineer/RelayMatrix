#include "Router.h"
#include "DSP.h"
#include <AudioToolbox/AudioToolbox.h>
#include <stdlib.h>
#include <string.h>
#include <math.h>

#define MAX_FRAMES 8192
#define MAX_CHANNELS 64
typedef struct {
    struct RMEngine *engine;
    AudioUnit unit;
    AudioDeviceIOProcID proc;
    bool isTap;
    AudioDeviceID device;
    uint32_t index, channels;
    double rate;
    float *buffer;
    float *mix;
    _Atomic float peak;
    bool started, initialized;
} Endpoint;
typedef struct {
    RMRing *ring;
    _Atomic float gain;
} Route;
struct RMEngine {
    uint32_t ni,no;
    Endpoint in[RM_MAX_ENDPOINTS], out[RM_MAX_ENDPOINTS];
    Route routes[RM_MAX_ENDPOINTS][RM_MAX_ENDPOINTS];
    _Atomic float master[RM_MAX_ENDPOINTS];
    _Atomic uint64_t errors;
    RMRing *rec_ring;
    RMRing *rec_src[RM_MAX_ENDPOINTS];
    RMRing *tr_src[RM_MAX_ENDPOINTS];
    _Atomic int32_t rec_state;
    _Atomic int32_t rec_mode;
    _Atomic uint32_t rec_dest;
    _Atomic uint32_t rec_mask;
    _Atomic int32_t tr_active;
    _Atomic uint32_t tr_mask;
};
static AudioObjectPropertyAddress addr(AudioObjectPropertySelector s,AudioObjectPropertyScope scope){
    return (AudioObjectPropertyAddress){s,scope,kAudioObjectPropertyElementMain};
}
static OSStatus device_info(AudioDeviceID dev,bool input,uint32_t *ch,double *rate){
    AudioObjectPropertyAddress a=addr(kAudioDevicePropertyNominalSampleRate,kAudioObjectPropertyScopeGlobal);
    UInt32 size=sizeof(*rate);
    OSStatus st=AudioObjectGetPropertyData(dev,&a,0,NULL,&size,rate);
    if(st)return st;
    a=addr(kAudioDevicePropertyStreamConfiguration,input?kAudioObjectPropertyScopeInput:kAudioObjectPropertyScopeOutput);
    st=AudioObjectGetPropertyDataSize(dev,&a,0,NULL,&size); if(st)return st;
    AudioBufferList *list=malloc(size); if(!list)return -108;
    st=AudioObjectGetPropertyData(dev,&a,0,NULL,&size,list);
    *ch=0;
    if(!st)for(UInt32 b=0;b<list->mNumberBuffers;b++)*ch+=list->mBuffers[b].mNumberChannels;
    free(list);
    if(st)return st;
    if(!*ch||*ch>MAX_CHANNELS||*rate<=0)return kAudio_ParamError;
    return noErr;
}
static AudioStreamBasicDescription format(double rate,uint32_t channels){
    return (AudioStreamBasicDescription){.mSampleRate=rate,.mFormatID=kAudioFormatLinearPCM,
        .mFormatFlags=kAudioFormatFlagsNativeFloatPacked,.mBytesPerPacket=channels*sizeof(float),
        .mFramesPerPacket=1,.mBytesPerFrame=channels*sizeof(float),.mChannelsPerFrame=channels,.mBitsPerChannel=32};
}
// Keep the loudest callback until the UI consumes the meter.
static void publish_peak(Endpoint *ep, float peak) {
    float old=atomic_load_explicit(&ep->peak,memory_order_relaxed);
    if (peak>old) atomic_store_explicit(&ep->peak,peak,memory_order_relaxed);
}
static void distribute(Endpoint *ep,const float *data,uint32_t n,uint32_t channels){
    RMEngine *e=ep->engine;
    float peak=0;
    for(uint32_t i=0;i<n;i++){
        float l=data[i*channels],r=channels>1?data[i*channels+1]:l;
        if(isfinite(l))peak=fmaxf(peak,fabsf(l));
        if(isfinite(r))peak=fmaxf(peak,fabsf(r));
    }
    publish_peak(ep,peak);
    for(uint32_t d=0;d<e->no;d++)rm_ring_push(e->routes[ep->index][d].ring,data,n,channels);
    if(e->rec_src[ep->index] &&
       atomic_load_explicit(&e->rec_state,memory_order_relaxed)==1 &&
       atomic_load_explicit(&e->rec_mode,memory_order_relaxed)==1 &&
       (atomic_load_explicit(&e->rec_mask,memory_order_relaxed)&(1u<<ep->index))){
        rm_ring_push(e->rec_src[ep->index],data,n,channels);
    }
    if(e->tr_src[ep->index] &&
       atomic_load_explicit(&e->tr_active,memory_order_relaxed)==1 &&
       (atomic_load_explicit(&e->tr_mask,memory_order_relaxed)&(1u<<ep->index))){
        rm_ring_push(e->tr_src[ep->index],data,n,channels);
    }
}
static OSStatus capture(void *ctx,AudioUnitRenderActionFlags *flags,const AudioTimeStamp *ts,
                         UInt32 bus,UInt32 n,AudioBufferList *ignored){
    (void)bus;(void)ignored;
    Endpoint *ep=ctx; RMEngine *e=ep->engine;
    if(n>MAX_FRAMES){atomic_fetch_add_explicit(&e->errors,1,memory_order_relaxed);return kAudio_ParamError;}
    AudioBufferList abl={.mNumberBuffers=1,.mBuffers={{ep->channels,n*ep->channels*sizeof(float),ep->buffer}}};
    OSStatus st=AudioUnitRender(ep->unit,flags,ts,1,n,&abl);
    if(st){atomic_fetch_add_explicit(&e->errors,1,memory_order_relaxed);return st;}
    const float *data=abl.mBuffers[0].mData;
    if(data)distribute(ep,data,n,ep->channels);
    return noErr;
}
static OSStatus tapped(AudioObjectID dev,const AudioTimeStamp *now,const AudioBufferList *in,
                       const AudioTimeStamp *it,AudioBufferList *out,const AudioTimeStamp *ot,void *ctx){
    (void)dev;(void)now;(void)it;(void)ot;
    Endpoint *ep=ctx;
    if(out)for(UInt32 i=0;i<out->mNumberBuffers;i++)if(out->mBuffers[i].mData)memset(out->mBuffers[i].mData,0,out->mBuffers[i].mDataByteSize);
    if(!in||!in->mNumberBuffers)return noErr;
    AudioBuffer b=in->mBuffers[0];
    if(!b.mData||!b.mNumberChannels)return noErr;
    uint32_t n=b.mDataByteSize/(sizeof(float)*b.mNumberChannels);
    if(n>MAX_FRAMES){atomic_fetch_add_explicit(&ep->engine->errors,1,memory_order_relaxed);return noErr;}
    if(b.mNumberChannels>=2 || in->mNumberBuffers==1){
        distribute(ep,b.mData,n,b.mNumberChannels);
    }else {
        AudioBuffer r=in->mBuffers[1];
        if(!r.mData||!r.mNumberChannels||r.mDataByteSize/(sizeof(float)*r.mNumberChannels)<n)return noErr;
        const float *left=b.mData,*right=r.mData;
        for(uint32_t i=0;i<n;i++){ep->buffer[2*i]=left[i];ep->buffer[2*i+1]=right[i*r.mNumberChannels];}
        distribute(ep,ep->buffer,n,2);
    }
    return noErr;
}
static OSStatus setup_tap(Endpoint *ep,RMEngine *e,AudioDeviceID dev,AudioObjectID tap,uint32_t index){
    ep->engine=e;ep->device=dev;ep->index=index;ep->isTap=true;atomic_init(&ep->peak,0);
    AudioStreamBasicDescription fmt={0};UInt32 size=sizeof(fmt);
    AudioObjectPropertyAddress a=addr(kAudioTapPropertyFormat,kAudioObjectPropertyScopeGlobal);
    OSStatus st=AudioObjectGetPropertyData(tap,&a,0,NULL,&size,&fmt);
    if(st)return st;
    if(fmt.mFormatID!=kAudioFormatLinearPCM || !(fmt.mFormatFlags&kAudioFormatFlagIsFloat) || fmt.mBitsPerChannel!=32 || fmt.mSampleRate<=0)return kAudio_ParamError;
    ep->rate=fmt.mSampleRate;ep->channels=fmt.mChannelsPerFrame;
    ep->buffer=calloc(MAX_FRAMES*2,sizeof(float));if(!ep->buffer)return -108;
    return AudioDeviceCreateIOProcID(dev,tapped,ep,&ep->proc);
}
static OSStatus playback(void *ctx,AudioUnitRenderActionFlags *flags,const AudioTimeStamp *ts,
                          UInt32 bus,UInt32 n,AudioBufferList *data){
    (void)ts;(void)bus;(void)flags;
    Endpoint *ep=ctx; RMEngine *e=ep->engine;
    if(!data)return kAudio_ParamError;
    if(n>MAX_FRAMES||data->mNumberBuffers!=1||data->mBuffers[0].mNumberChannels!=ep->channels){
        for(UInt32 b=0;b<data->mNumberBuffers;b++) if(data->mBuffers[b].mData)memset(data->mBuffers[b].mData,0,data->mBuffers[b].mDataByteSize);
        atomic_fetch_add_explicit(&e->errors,1,memory_order_relaxed);return kAudio_ParamError;
    }
    memset(ep->mix,0,n*2*sizeof(float));
    for(uint32_t s=0;s<e->ni;s++){
        Route *route=&e->routes[s][ep->index];
        float gain=atomic_load_explicit(&route->gain,memory_order_relaxed);
        rm_ring_mix(route->ring,ep->mix,n,e->in[s].rate,ep->rate,gain);
    }
    float master=atomic_load_explicit(&e->master[ep->index],memory_order_relaxed),peak=0;
    size_t bytes=n*ep->channels*sizeof(float);
    if(data->mBuffers[0].mData && data->mBuffers[0].mDataByteSize<bytes){
        memset(data->mBuffers[0].mData,0,data->mBuffers[0].mDataByteSize);return kAudio_ParamError;
    }
    float *out=data->mBuffers[0].mData?data->mBuffers[0].mData:ep->buffer;
    data->mBuffers[0].mData=out;data->mBuffers[0].mDataByteSize=(UInt32)bytes;
    for(uint32_t i=0;i<n;i++){
        float l=rm_clip(ep->mix[2*i]*master),r=rm_clip(ep->mix[2*i+1]*master);
        ep->mix[2*i]=l; ep->mix[2*i+1]=r;
        peak=fmaxf(peak,fmaxf(fabsf(l),fabsf(r)));
        if(ep->channels==1)out[i]=(l+r)*.5f;
        else {
            out[i*ep->channels]=l;out[i*ep->channels+1]=r;
            for(uint32_t c=2;c<ep->channels;c++)out[i*ep->channels+c]=0;
        }
    }
    if(e->rec_ring && atomic_load_explicit(&e->rec_state,memory_order_relaxed)==1 &&
       atomic_load_explicit(&e->rec_mode,memory_order_relaxed)==0 &&
       atomic_load_explicit(&e->rec_dest,memory_order_relaxed)==ep->index){
        rm_ring_push(e->rec_ring,ep->mix,n,2);
    }
    publish_peak(ep,peak);
    return noErr;
}
static OSStatus setup(Endpoint *ep,RMEngine *e,AudioDeviceID dev,uint32_t index,bool input){
    ep->engine=e;ep->device=dev;ep->index=index;atomic_init(&ep->peak,0);
    OSStatus st=device_info(dev,input,&ep->channels,&ep->rate);if(st)return st;
    ep->buffer=calloc(MAX_FRAMES*ep->channels,sizeof(float)); ep->mix=calloc(MAX_FRAMES*2,sizeof(float));
    if(!ep->buffer||!ep->mix)return -108;
    AudioComponentDescription desc={kAudioUnitType_Output,kAudioUnitSubType_HALOutput,kAudioUnitManufacturer_Apple,0,0};
    AudioComponent c=AudioComponentFindNext(NULL,&desc); if(!c)return -108;
    if((st=AudioComponentInstanceNew(c,&ep->unit)))return st;
    UInt32 enabled=1,disabled=0;
    st=AudioUnitSetProperty(ep->unit,kAudioOutputUnitProperty_EnableIO,kAudioUnitScope_Input,1,
                            input?&enabled:&disabled,sizeof(enabled));if(st)return st;
    st=AudioUnitSetProperty(ep->unit,kAudioOutputUnitProperty_EnableIO,kAudioUnitScope_Output,0,
                            input?&disabled:&enabled,sizeof(enabled));if(st)return st;
    st=AudioUnitSetProperty(ep->unit,kAudioOutputUnitProperty_CurrentDevice,kAudioUnitScope_Global,0,&dev,sizeof(dev));if(st)return st;
    AudioStreamBasicDescription fmt=format(ep->rate,ep->channels);
    st=AudioUnitSetProperty(ep->unit,kAudioUnitProperty_StreamFormat,input?kAudioUnitScope_Output:kAudioUnitScope_Input,
                             input?1:0,&fmt,sizeof(fmt));if(st)return st;
    UInt32 max=MAX_FRAMES;
    (void)AudioUnitSetProperty(ep->unit,kAudioUnitProperty_MaximumFramesPerSlice,kAudioUnitScope_Global,0,&max,sizeof(max));
    AURenderCallbackStruct callback={input?capture:playback,ep};
    st=AudioUnitSetProperty(ep->unit,input?kAudioOutputUnitProperty_SetInputCallback:kAudioUnitProperty_SetRenderCallback,
                            input?kAudioUnitScope_Global:kAudioUnitScope_Input,0,&callback,sizeof(callback));if(st)return st;
    st=AudioUnitInitialize(ep->unit);if(!st)ep->initialized=true;
    return st;
}
// No output buses: capture is discarded, never stored or forwarded.
RMEngine *rm_prime_inputs(const AudioDeviceID *inputs,uint32_t count,int32_t *error){
    if(!inputs || !count || count>RM_MAX_ENDPOINTS || !error)return NULL;
    RMEngine *e=calloc(1,sizeof(*e));
    if(!e){*error=-108;return NULL;}
    e->ni=count;
    atomic_init(&e->errors,0);
    for(uint32_t i=0;i<count;i++){
        *error=setup(&e->in[i],e,inputs[i],i,true);
        if(*error)goto fail;
    }
    *error=rm_engine_start(e);
    if(!*error)return e;
fail:
    rm_engine_destroy(e);
    return NULL;
}
RMEngine *rm_engine_create(const AudioDeviceID *inputs,const AudioObjectID *tapIDs,uint32_t ni,const AudioDeviceID *outputs,uint32_t no,int32_t *error){
    if(error)*error=0;
    if(!inputs||!outputs||!ni||!no||ni>RM_MAX_ENDPOINTS||no>RM_MAX_ENDPOINTS){if(error)*error=kAudio_ParamError;return NULL;}
    RMEngine *e=calloc(1,sizeof(*e));if(!e){if(error)*error=-108;return NULL;}
    e->ni=ni;e->no=no;atomic_init(&e->errors,0);
    atomic_init(&e->rec_state,0);atomic_init(&e->rec_mode,0);atomic_init(&e->rec_dest,0);atomic_init(&e->rec_mask,0);
    atomic_init(&e->tr_active,0);atomic_init(&e->tr_mask,0);
    e->rec_ring=rm_ring_new();if(!e->rec_ring){if(error)*error=-108;free(e);return NULL;}
    for(uint32_t s=0;s<ni;s++){
        e->rec_src[s]=rm_ring_new();
        e->tr_src[s]=rm_ring_new();
        if(!e->rec_src[s]||!e->tr_src[s]){if(error)*error=-108;rm_engine_destroy(e);return NULL;}
    }
    OSStatus st=0;
    for(uint32_t d=0;d<no;d++)atomic_init(&e->master[d],1);
    for(uint32_t s=0;s<ni;s++)for(uint32_t d=0;d<no;d++){
        Route *r=&e->routes[s][d];atomic_init(&r->gain,0); r->ring=rm_ring_new();
        if(!r->ring){st=-108;goto fail;}
    }
    for(uint32_t s=0;s<ni;s++)if((st=(tapIDs&&tapIDs[s]?setup_tap(&e->in[s],e,inputs[s],tapIDs[s],s):setup(&e->in[s],e,inputs[s],s,true))))goto fail;
    for(uint32_t d=0;d<no;d++)if((st=setup(&e->out[d],e,outputs[d],d,false)))goto fail;
    return e;
fail: if(error)*error=st; rm_engine_destroy(e); return NULL;
}
int32_t rm_engine_start(RMEngine *e){
    if(!e)return kAudio_ParamError;
    OSStatus st;
    for(uint32_t s=0;s<e->ni;s++){
        if((st=(e->in[s].isTap?AudioDeviceStart(e->in[s].device,e->in[s].proc):AudioOutputUnitStart(e->in[s].unit))))return st;
        e->in[s].started=true;
    }
    for(uint32_t d=0;d<e->no;d++){
        if((st=AudioOutputUnitStart(e->out[d].unit)))return st;
        e->out[d].started=true;
    }
    return noErr;
}
static void dispose(Endpoint *ep) {
    if(ep->proc){if(ep->started)AudioDeviceStop(ep->device,ep->proc);AudioDeviceDestroyIOProcID(ep->device,ep->proc);}
    if(ep->unit){
        if(ep->started)AudioOutputUnitStop(ep->unit);
        if(ep->initialized)AudioUnitUninitialize(ep->unit);
        AudioComponentInstanceDispose(ep->unit);
    }
    free(ep->buffer);free(ep->mix);
}
void rm_engine_destroy(RMEngine *e){
    if(!e)return;
    // Stop every producer/consumer before freeing the route rings.
    for(uint32_t d=0;d<e->no;d++)dispose(&e->out[d]);
    for(uint32_t s=0;s<e->ni;s++)dispose(&e->in[s]);
    for(uint32_t s=0;s<e->ni;s++)for(uint32_t d=0;d<e->no;d++)rm_ring_free(e->routes[s][d].ring);
    for(uint32_t s=0;s<e->ni;s++){rm_ring_free(e->rec_src[s]);rm_ring_free(e->tr_src[s]);}
    rm_ring_free(e->rec_ring);
    free(e);
}
void rm_engine_gain(RMEngine *e,uint32_t s,uint32_t d,float g){if(e&&s<e->ni&&d<e->no)atomic_store_explicit(&e->routes[s][d].gain,isfinite(g)?fmaxf(0,fminf(2,g)):0,memory_order_relaxed);}
void rm_engine_master(RMEngine *e,uint32_t d,float g){if(e&&d<e->no)atomic_store_explicit(&e->master[d],isfinite(g)?fmaxf(0,fminf(1,g)):0,memory_order_relaxed);}
float rm_engine_input_peak(RMEngine *e,uint32_t s){return e&&s<e->ni?atomic_exchange_explicit(&e->in[s].peak,0,memory_order_relaxed):0;}
float rm_engine_output_peak(RMEngine *e,uint32_t d){return e&&d<e->no?atomic_exchange_explicit(&e->out[d].peak,0,memory_order_relaxed):0;}
uint64_t rm_engine_xruns(RMEngine *e){if(!e)return 0;uint64_t n=atomic_load_explicit(&e->errors,memory_order_relaxed);for(uint32_t s=0;s<e->ni;s++)for(uint32_t d=0;d<e->no;d++)if(atomic_load_explicit(&e->routes[s][d].gain,memory_order_relaxed)>0)n+=atomic_load_explicit(&e->routes[s][d].ring->underruns,memory_order_relaxed);return n;}
void rm_engine_rec_set(RMEngine *e,int32_t state,int32_t mode,uint32_t dest,uint32_t source_mask){
    if(!e)return;
    if(mode==0 && dest>=e->no)return;
    atomic_store_explicit(&e->rec_mode,mode,memory_order_relaxed);
    atomic_store_explicit(&e->rec_dest,dest,memory_order_relaxed);
    atomic_store_explicit(&e->rec_mask,source_mask,memory_order_relaxed);
    atomic_store_explicit(&e->rec_state,state,memory_order_release);
}
uint32_t rm_engine_rec_drain(RMEngine *e,float *stereo,uint32_t max_frames){
    if(!e||!stereo||max_frames==0)return 0;
    int32_t mode=atomic_load_explicit(&e->rec_mode,memory_order_relaxed);
    if(mode==0){
        if(!e->rec_ring)return 0;
        return rm_ring_pop(e->rec_ring,stereo,max_frames);
    }
    uint32_t mask=atomic_load_explicit(&e->rec_mask,memory_order_relaxed);
    memset(stereo,0,(size_t)max_frames*2*sizeof(float));
    for(uint32_t s=0;s<e->ni;s++){
        if((mask&(1u<<s)) && e->rec_src[s] && e->in[s].rate>0){
            rm_ring_mix(e->rec_src[s],stereo,max_frames,e->in[s].rate,48000.0,1.0f);
        }
    }
    for(uint32_t i=0;i<max_frames*2;i++)stereo[i]=rm_clip(stereo[i]);
    return max_frames;
}
double rm_engine_rec_rate(RMEngine *e,int32_t mode,uint32_t dest){
    if(!e)return 0;
    if(mode==1)return 48000.0;
    if(dest>=e->no)return 0;
    return e->out[dest].rate;
}
void rm_engine_tr_set(RMEngine *e,int32_t active,uint32_t source_mask){
    if(!e)return;
    atomic_store_explicit(&e->tr_mask,source_mask,memory_order_relaxed);
    atomic_store_explicit(&e->tr_active,active,memory_order_release);
}
uint32_t rm_engine_tr_drain(RMEngine *e,float *stereo,uint32_t max_frames){
    if(!e||!stereo||max_frames==0)return 0;
    uint32_t mask=atomic_load_explicit(&e->tr_mask,memory_order_relaxed);
    memset(stereo,0,(size_t)max_frames*2*sizeof(float));
    for(uint32_t s=0;s<e->ni;s++){
        if((mask&(1u<<s)) && e->tr_src[s] && e->in[s].rate>0){
            rm_ring_mix(e->tr_src[s],stereo,max_frames,e->in[s].rate,48000.0,1.0f);
        }
    }
    for(uint32_t i=0;i<max_frames*2;i++)stereo[i]=rm_clip(stereo[i]);
    return max_frames;
}
