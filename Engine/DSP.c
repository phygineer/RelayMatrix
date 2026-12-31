#include "DSP.h"
#include <stdlib.h>
#include <math.h>
#include <string.h>
RMRing *rm_ring_new(void) {
    RMRing *r = calloc(1,sizeof(*r));
    if (r) {
        atomic_init(&r->write,0); atomic_init(&r->read,0);
        atomic_init(&r->dropped,0); atomic_init(&r->underruns,0);
    }
    return r;
}
void rm_ring_free(RMRing *r) { free(r); }
void rm_ring_push(RMRing *r,const float *in,uint32_t n,uint32_t ch) {
    if (!r || !in || !ch) return;
    uint64_t w=atomic_load_explicit(&r->write,memory_order_relaxed);
    uint64_t rd=atomic_load_explicit(&r->read,memory_order_acquire);
    uint64_t space=RM_RING_CAPACITY-(w-rd);
    if(n>space){atomic_fetch_add_explicit(&r->dropped,n-space,memory_order_relaxed); n=(uint32_t)space;}
    for(uint32_t i=0;i<n;i++){
        uint32_t p=(uint32_t)((w+i)%RM_RING_CAPACITY)*2;
        float l=in[i*ch], rr=ch>1?in[i*ch+1]:l;
        r->samples[p]=isfinite(l)?l:0; r->samples[p+1]=isfinite(rr)?rr:0;
    }
    atomic_store_explicit(&r->write,w+n,memory_order_release);
}
uint32_t rm_ring_pop(RMRing *r,float *stereo,uint32_t max_frames) {
    if (!r || !stereo || max_frames==0) return 0;
    uint64_t rd=atomic_load_explicit(&r->read,memory_order_relaxed);
    uint64_t w=atomic_load_explicit(&r->write,memory_order_acquire);
    uint64_t avail=w-rd;
    if(avail==0) return 0;
    uint32_t n=(uint32_t)(avail<max_frames?avail:max_frames);
    for(uint32_t i=0;i<n;i++){
        uint32_t p=(uint32_t)((rd+i)%RM_RING_CAPACITY)*2;
        stereo[2*i]=r->samples[p];
        stereo[2*i+1]=r->samples[p+1];
    }
    atomic_store_explicit(&r->read,rd+n,memory_order_release);
    return n;
}
void rm_ring_mix(RMRing *r,float *out,uint32_t n,double ir,double orate,float gain) {
    if(!r || !out || ir<=0 || orate<=0 || n==0) return;
    uint64_t rd=atomic_load_explicit(&r->read,memory_order_relaxed);
    uint64_t w=atomic_load_explicit(&r->write,memory_order_acquire);
    double target=fmin(RM_RING_CAPACITY/3.0,fmax(ir*.035, n*ir/orate*2.0+2));
    if(w-rd > (uint64_t)(target*3 + 4)){
        // Consumer owns read index: safely discard backlog, bound latency.
        rd=w-(uint64_t)target; r->phase=0; r->primed=false;
        atomic_store_explicit(&r->read,rd,memory_order_release);
    }
    if(!r->primed){
        if(w-rd<(uint64_t)target){ r->lastGain=0; return; }
        r->primed=true; r->phase=0;
    }
    const double error=((double)(w-rd)-target)/target;
    const double correction=fmax(-.005,fmin(.005,error*.002));
    double step=(ir/orate)*(1+correction);
    double pos=r->phase;
    float start=gain==0?0:r->lastGain;
    uint32_t i=0;
    for(;i<n;i++){
        uint64_t j=(uint64_t)pos;
        if(j+1>=w-rd)break;
        float a=(float)(pos-j);
        uint32_t p=(uint32_t)((rd+j)%RM_RING_CAPACITY)*2;
        uint32_t q=(uint32_t)((rd+j+1)%RM_RING_CAPACITY)*2;
        float g=start+(gain-start)*((float)(i+1)/(float)n);
        out[2*i]+=(r->samples[p]+a*(r->samples[q]-r->samples[p]))*g;
        out[2*i+1]+=(r->samples[p+1]+a*(r->samples[q+1]-r->samples[p+1]))*g;
        pos+=step;
    }
    uint64_t used=(uint64_t)pos;
    if(used>w-rd) used=w-rd;
    atomic_store_explicit(&r->read,rd+used,memory_order_release);
    r->phase=pos-used; r->lastGain=gain;
    if(i<n){r->primed=false; r->phase=0; r->lastGain=0;
        atomic_fetch_add_explicit(&r->underruns,1,memory_order_relaxed);}
}
float rm_clip(float x){return !isfinite(x)?0:fmaxf(-1,fminf(1,x));}
