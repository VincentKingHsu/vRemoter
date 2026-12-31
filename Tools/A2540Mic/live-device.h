// All I/O is pinned to this one installed loopback. No default device,
// aggregate, sample rate change, system preference or driver installation.
#pragma once
#include <CoreAudio/CoreAudio.h>
#include <CoreFoundation/CoreFoundation.h>
#include <mach/mach_time.h>
#include <stdatomic.h>
#include <math.h>
#include <stdio.h>
#include <string.h>
#include <stdlib.h>
#include <unistd.h>

#include "a2540-mic-timing.h"
enum { liveRate=48000,liveLimit=micHoldSeconds*liveRate };
#ifdef VR_DEV_VOICE
// Monotonic cursors disambiguate full and empty. Allocate exactly the
// permitted 16-frame burst so the Mac channel fits the existing budget.
enum { liveTakes=1,liveQueueLimit=liveRate*320/1000,liveCapacity=liveQueueLimit };
#else
enum { liveTakes=2,liveCapacity=liveLimit,liveQueueLimit=liveRate*150/1000 };
#endif
static double liveTime(void) {
    return (double)AudioConvertHostTimeToNanos(mach_absolute_time())*1e-9;
}
static bool liveRead(AudioObjectID obj,UInt32 sel,UInt32 scope,void *value,UInt32 n) {
    AudioObjectPropertyAddress addr={sel,scope,kAudioObjectPropertyElementMain};
    UInt32 size=n;
    return !AudioObjectGetPropertyData(obj,&addr,0,NULL,&size,value) && size==n;
}
static bool liveStream(AudioDeviceID d,UInt32 scope) {
    AudioObjectPropertyAddress addr={kAudioDevicePropertyStreams,scope,kAudioObjectPropertyElementMain};
    UInt32 bytes=0;
    AudioStreamID s=0;
    AudioStreamBasicDescription f={0};
    if (AudioObjectGetPropertyDataSize(d,&addr,0,NULL,&bytes) || bytes!=sizeof s ||
        !liveRead(d,addr.mSelector,scope,&s,sizeof s) ||
        !liveRead(s,kAudioStreamPropertyVirtualFormat,kAudioObjectPropertyScopeGlobal,&f,sizeof f)) return false;
    return f.mFormatID==kAudioFormatLinearPCM && f.mSampleRate==liveRate &&
        (f.mFormatFlags&kAudioFormatFlagIsFloat) && !(f.mFormatFlags&kAudioFormatFlagIsBigEndian) &&
        f.mBitsPerChannel==32 && f.mChannelsPerFrame==2 && f.mFramesPerPacket==1 &&
        f.mBytesPerFrame==((f.mFormatFlags&kAudioFormatFlagIsNonInterleaved)?4:8);
}
static bool liveValid(AudioDeviceID d) {
    if (!d) return false;
    UInt32 v=0,scope=kAudioObjectPropertyScopeGlobal;
    CFStringRef uid=NULL;
    if (!liveRead(d,kAudioDevicePropertyDeviceUID,scope,&uid,sizeof uid) || !uid) return false;
    bool match=CFEqual(uid,CFSTR("vRemoteDr2ch_UID"));
    CFRelease(uid);
    return match && liveRead(d,kAudioDevicePropertyDeviceIsAlive,scope,&v,sizeof v) && v==1 &&
        liveRead(d,kAudioDevicePropertyTransportType,scope,&v,sizeof v) && v==kAudioDeviceTransportTypeUSB &&
        liveStream(d,kAudioObjectPropertyScopeInput) && liveStream(d,kAudioObjectPropertyScopeOutput);
}
static AudioDeviceID liveDevice(void) {
    AudioObjectPropertyAddress a={kAudioHardwarePropertyDevices,kAudioObjectPropertyScopeGlobal,kAudioObjectPropertyElementMain};
    AudioDeviceID list[256],hit=0;
    UInt32 size=sizeof list;
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject,&a,0,NULL,&size,list) ||
        size>sizeof list || size%sizeof(*list)) return 0;
    for (unsigned i=0;i<size/sizeof(*list);i++) if (liveValid(list[i])) {
        if (hit) return 0;
        hit=list[i];
    }
    return hit;
}
static bool liveIdle(AudioDeviceID d) {
    UInt32 running=1;
    return d && liveRead(d,kAudioDevicePropertyDeviceIsRunningSomewhere,kAudioObjectPropertyScopeGlobal,
                         &running,sizeof running) && !running;
}
typedef struct { AudioDeviceID id; AudioDeviceIOProcID proc; } LiveIO;
static void liveClose(LiveIO *io) {
    if (io->proc) {
        AudioDeviceStop(io->id,io->proc);
        AudioDeviceDestroyIOProcID(io->id,io->proc);
        io->proc=NULL;
    }
}
static bool liveOpen(LiveIO *io,AudioDeviceID d,AudioDeviceIOProc callback,void *ctx,bool output) {
    if (io->proc || !liveValid(d)) return false;
    io->id=d;
    OSStatus rc=AudioDeviceCreateIOProcID(d,callback,ctx,&io->proc);
    if (rc || !io->proc) { printf("HAL create=%d\n",(int)rc); return false; }
    // Configure only this client's IOProc. The writer never requests input.
    AudioObjectPropertyAddress a={kAudioDevicePropertyIOProcStreamUsage,
        output?kAudioObjectPropertyScopeInput:kAudioObjectPropertyScopeOutput,kAudioObjectPropertyElementMain};
    AudioHardwareIOProcStreamUsage usage={(void *)io->proc,1,{0}};
    rc=AudioObjectSetPropertyData(d,&a,0,NULL,sizeof usage,&usage);
    if (!rc) rc=AudioDeviceStart(d,io->proc);
    if (rc) {
        printf("HAL %s setup=%d\n",output?"output":"input",(int)rc);
        AudioDeviceDestroyIOProcID(d,io->proc); io->proc=NULL;
    }
    return !rc;
}
static unsigned liveLayout(const AudioBufferList *b) {
    if (!b || (b->mNumberBuffers!=1 && b->mNumberBuffers!=2)) return 0;
    unsigned channels=2/b->mNumberBuffers,bytes=b->mBuffers[0].mDataByteSize;
    if (!bytes || bytes%(4*channels) || bytes/(4*channels)>8192) return 0;
    for (unsigned j=0;j<b->mNumberBuffers;j++)
        if (!b->mBuffers[j].mData || b->mBuffers[j].mNumberChannels!=channels ||
            b->mBuffers[j].mDataByteSize!=bytes) return 0;
    return bytes/(4*channels);
}
static void liveZero(AudioBufferList *b) {
    if (b) for (unsigned j=0;j<b->mNumberBuffers;j++)
        if (b->mBuffers[j].mData) memset(b->mBuffers[j].mData,0,b->mBuffers[j].mDataByteSize);
}
