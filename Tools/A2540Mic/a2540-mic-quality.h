// Side-key trials only. Use float until the last conversion to WAV so
// decoder overshoots do not need to be hard-clipped before level control.
#ifndef A2540_MIC_QUALITY
#define A2540_MIC_QUALITY
#include <limits.h>
#include "a2540-mic-timing.h"
enum { sideSeconds=micHoldSeconds, sideLimit=sideSeconds*micRate, sideTakes=2 };
typedef struct {
    double peak, rms, processedPeak, gain;
    unsigned full, discontinuities, padded;
} SideLevel;

static OSStatus sideConverter(AudioConverterRef *out) {
    AudioStreamBasicDescription opus={.mSampleRate=micRate,.mFormatID=kAudioFormatOpus,
        .mFramesPerPacket=micSamples,.mChannelsPerFrame=1};
    AudioStreamBasicDescription pcm={.mSampleRate=micRate,.mFormatID=kAudioFormatLinearPCM,
        .mFormatFlags=kAudioFormatFlagsNativeFloatPacked,.mBitsPerChannel=32,
        .mFramesPerPacket=1,.mBytesPerFrame=4,.mBytesPerPacket=4,.mChannelsPerFrame=1};
    return AudioConverterNew(&opus,&pcm,out);
}

static OSStatus sideDecode(AudioConverterRef c,MicPacket packet,float *output,
                           bool first,unsigned *count) {
    MicInput in={(void *)packet.bytes,1,packet.length,{0,micSamples,packet.length}};
    UInt32 n=micSamples;
    AudioBufferList list={1,{{1,micSamples*sizeof(float),output}}};
    OSStatus rc=AudioConverterFillComplexBuffer(c,micSupply,&in,&n,&list,NULL);
    if (rc && !(rc==micNeedPacket && first && n==840)) return rc;
    if ((n!=micSamples && !(first && n==840)) || in.packets ||
        list.mBuffers[0].mDataByteSize!=n*sizeof(float)) return kAudioConverterErr_InvalidOutputSize;
    for (unsigned i=0;i<n;i++) if (!isfinite(output[i])) return kAudioConverterErr_InvalidOutputSize;
    *count=n;
    return noErr;
}

// Preserve the duration of up to 3 lost frames per gap, 6 per take.
// Fade the boundary rather than repeat speech or hide loss counters.
static bool sideAppendWithin(float *buf,unsigned capacity,unsigned *used,SideLevel *q,float *pcm,unsigned n,unsigned lost) {
    if (n>micSamples || n>capacity || *used>capacity-n) return false;
    if (lost && *used) {
        q->discontinuities++;
        unsigned edge=144;
        if (edge>n) edge=n;
        if (edge>*used) edge=*used;
        for (unsigned i=0;i<edge;i++) {
            float w=(float)i/edge;
            buf[*used-1-i]*=w;
            pcm[i]*=w;
        }
        unsigned pad=lost>3?0:lost*micSamples;
        if (q->padded+pad<=6*micSamples && pad<=capacity-*used-n) {
            memset(buf+*used,0,pad*sizeof(float));
            *used+=pad; q->padded+=pad;
        }
    }
    memcpy(buf+*used,pcm,n*sizeof(float)); *used+=n;
    return true;
}

static bool sideAppend(float *buf,unsigned *used,SideLevel *q,float *pcm,unsigned n,unsigned lost) {
    return sideAppendWithin(buf,sideLimit,used,q,pcm,n,lost);
}

static int16_t sideSample(double v) {
    return (int16_t)lrint(fmax(-32768.,fmin(32767.,v*32768.)));
}

// Offline, per take: gentle 65 Hz high pass, 4 ms edge fades, fixed gain
// for -2 dBFS ceiling. No boosting of quiet passages or gating of words.
static void sideRender(float *buf,unsigned count,SideLevel *q,int16_t *dry,int16_t *wet) {
    // Only the gap counters come from assembly. Derive every level from
    // this clip alone, even if the caller reused the previous result.
    q->peak=q->processedPeak=0;
    q->rms=-120; q->gain=1; q->full=0;
    if (!count) return;
    double square=0,x=0,y=0,peak=0,a=exp(-2*acos(-1.)*65/micRate);
    for (unsigned i=0;i<count;i++) {
        double v=buf[i];
        dry[i]=sideSample(v);
        if (fabs(v)>=1.) q->full++;
        q->peak=fmax(q->peak,fabs(v)); square+=v*v;
        y=a*(y+v-x); x=v;
        unsigned edge=i<count-1-i?i:count-1-i;
        double w=edge<192?.5-.5*cos(acos(-1.)*edge/192.):1;
        buf[i]=(float)(w*y);
        peak=fmax(peak,fabs(buf[i]));
    }
    q->rms=10*log10(fmax(square/count,1e-12));
    q->gain=peak>.794328 ? .794328/peak : 1;
    for (unsigned i=0;i<count;i++) {
        wet[i]=sideSample(buf[i]*q->gain);
        q->processedPeak=fmax(q->processedPeak,fabs(wet[i]/32768.));
    }
    memset(buf,0,count*sizeof(float));
}
#endif
