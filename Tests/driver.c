#include <CoreAudio/AudioServerPlugIn.h>
#include <dlfcn.h>
#include <assert.h>
#include <stdio.h>

// BlackHole v0.6.1 device 3, input stream 4, output stream 7.
int main(int argc, char **argv) {
    assert(argc==3);
    AudioServerPlugInDriverRef d[2];
    AudioServerPlugInIOCycleInfo t={0};
    t.mInputTime.mSampleTime=t.mOutputTime.mSampleTime=65520;
    float samples[128];
    for(int i=0;i<2;i++){
        void *lib=dlopen(argv[i+1],RTLD_NOW|RTLD_LOCAL);
        if(!lib){puts(dlerror());return 1;}
        void *(*create)(CFAllocatorRef,CFUUIDRef)=dlsym(lib,"BlackHole_Create");
        assert(create);
        d[i]=create(NULL,kAudioServerPlugInTypeUUID);
        assert(d[i]);
        AudioObjectPropertyAddress addr={kAudioDevicePropertyDeviceUID,kAudioObjectPropertyScopeGlobal,0};
        CFStringRef uid=NULL;
        UInt32 size=sizeof(uid);
        assert(!(*d[i])->GetPropertyData(d[i],3,0,&addr,0,NULL,size,&size,&uid));
        CFShow(uid);
        assert(CFEqual(uid,i?CFSTR("RelayMic022ch_UID"):CFSTR("RelayMic012ch_UID")));
        CFRelease(uid);
        assert(!(*d[i])->StartIO(d[i],3,1));
        for(int j=0;j<128;j++)samples[j]=(i?-1:1)*(j+1)/256.f;
        assert(!(*d[i])->DoIOOperation(d[i],3,7,1,kAudioServerPlugInIOOperationWriteMix,64,&t,samples,NULL));
    }
    for(int i=0;i<2;i++){
        memset(samples,0,sizeof samples);
        assert(!(*d[i])->DoIOOperation(d[i],3,4,1,kAudioServerPlugInIOOperationReadInput,64,&t,samples,NULL));
        for(int j=0;j<128;j++)assert(samples[j]==(i?-1:1)*(j+1)/256.f);
        assert(!(*d[i])->StopIO(d[i],3,1));
    }
    puts("PASS: distinct UIDs and isolated stereo buffers across ring wrap");
}
