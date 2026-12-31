#include "../Engine/DSP.h"
#include <assert.h>
#include <math.h>
#include <stdio.h>
#include <string.h>

#define FRAMES 256
static void fill(float *p, unsigned n, float l,float r){for(unsigned i=0;i<n;i++){p[i*2]=l;p[i*2+1]=r;}}
static void close_to(float actual,float expected){assert(fabsf(actual-expected)<.015f);}
int main(void) {
    float a[FRAMES*2],b[FRAMES*2],out1[FRAMES*2],out2[FRAMES*2],out3[FRAMES*2];
    fill(a,FRAMES,.2f,.3f);fill(b,FRAMES,.5f,.6f);
    // Independent ring per source × destination, like the macOS engine.
    RMRing *ra[3],*rb[3];
    for(int d=0;d<3;d++){ra[d]=rm_ring_new();rb[d]=rm_ring_new();assert(ra[d]&&rb[d]);
        for(int i=0;i<8;i++){rm_ring_push(ra[d],a,FRAMES,2);rm_ring_push(rb[d],b,FRAMES,2);}}
    memset(out1,0,sizeof(out1));memset(out2,0,sizeof(out2));memset(out3,0,sizeof(out3));
    rm_ring_mix(ra[0],out1,FRAMES,48000,48000,0);rm_ring_mix(rb[0],out1,FRAMES,48000,48000,1);
    rm_ring_mix(ra[1],out2,FRAMES,48000,48000,1);rm_ring_mix(rb[1],out2,FRAMES,48000,48000,0);
    rm_ring_mix(ra[2],out3,FRAMES,48000,48000,.5f);rm_ring_mix(rb[2],out3,FRAMES,48000,48000,.5f);
    close_to(out1[(FRAMES-1)*2],.5f);close_to(out1[(FRAMES-1)*2+1],.6f);
    close_to(out2[(FRAMES-1)*2],.2f);close_to(out2[(FRAMES-1)*2+1],.3f);
    close_to(out3[(FRAMES-1)*2],.35f);close_to(out3[(FRAMES-1)*2+1],.45f);
    for(int d=0;d<3;d++){rm_ring_free(ra[d]);rm_ring_free(rb[d]);}
    puts("PASS: independent sends, stereo, exclusion and summed monitor.");

    RMRing *r=rm_ring_new();float mono[FRAMES];for(int i=0;i<FRAMES;i++)mono[i]=.25f;
    memset(out1,0,sizeof(out1));rm_ring_mix(r,out1,FRAMES,44100,48000,1);
    assert(out1[0]==0&&out1[FRAMES*2-1]==0);
    for(int i=0;i<8;i++)rm_ring_push(r,mono,FRAMES,1);
    rm_ring_mix(r,out1,FRAMES,44100,48000,1);
    close_to(out1[FRAMES*2-2],.25f);close_to(out1[FRAMES*2-1],.25f);
    // Simulate 44.1kHz source and 48kHz destination at approximately 100 ppm skew.
    double clock=0;
    for(int i=0;i<2000;i++){
        clock+=FRAMES*(44100.0/48000.0)*1.0001;
        unsigned n=(unsigned)clock;clock-=n;
        rm_ring_push(r,mono,n,1);memset(out1,0,sizeof(out1));
        rm_ring_mix(r,out1,FRAMES,44100,48000,1);
        close_to(out1[FRAMES*2-1],.25f);
    }
    assert(atomic_load(&r->underruns)==0);
    rm_ring_free(r);puts("PASS: mono duplication, 44.1/48 kHz conversion, simulated clock drift.");

    r=rm_ring_new();
    for(int i=0;i<300;i++)rm_ring_push(r,a,FRAMES,2);
    assert(atomic_load(&r->write)-atomic_load(&r->read)<=RM_RING_CAPACITY);
    assert(atomic_load(&r->dropped)>0);
    memset(out1,0,sizeof(out1));rm_ring_mix(r,out1,FRAMES,48000,48000,1);
    assert(atomic_load(&r->write)-atomic_load(&r->read)<10000);
    for(int i=0;i<100;i++){memset(out1,0,sizeof(out1));rm_ring_mix(r,out1,FRAMES,48000,48000,1);}
    assert(isfinite(out1[0]) && out1[0]==0);
    assert(rm_clip(3)==1&&rm_clip(-3)==-1&&rm_clip(NAN)==0);
    rm_ring_free(r);
    puts("PASS: bounded backlog, underrun silence, clipping, non-finite handling.");
    return 0;
}
