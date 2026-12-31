// AudioConverter is used as a codec only. No Core Audio device or file I/O.
#include <AudioToolbox/AudioToolbox.h>
#include <math.h>
#include <stdint.h>
#include <stdbool.h>
#include <stdio.h>
#include <string.h>

enum { micRate=48000, micSamples=960, micBytes=209, micNeedPacket=0x6d6f7265 };
typedef struct {
    const uint8_t *bytes;
    unsigned length;
    uint16_t seq;
} MicPacket;

// ATT value layout: two prefix bytes, LE sequence, byte count, Opus.
// Accept only known bounds, with or without a macOS HID report prefix.
static bool micParse(const uint8_t *b, size_t n, MicPacket *packet) {
    if (!b || !packet || n<7 || n>micBytes) return false;
    for (size_t k=0;k<=2;k++) {
        if (k==1 && b[0]!=0xff && b[0]!=0xfa && b[0]!=0xf1) continue;
        if (k==2 && (b[0]!=0xa1 || b[1]!=0xfa)) continue;
        if (n<k+7 || b[k+5]!=0xb8) continue;
        size_t length=b[k+4];
        if (length<2 || length>n-k-5) continue;
        if (k+5+length!=n && n!=208 && n!=209) {
            if (n-k!=99 && n-k!=100) continue;
            bool zero=true;
            for (size_t j=k+5+length;j<n;j++) if (b[j]) zero=false;
            if (!zero) continue;
        }
        *packet=(MicPacket){b+k+5,(unsigned)length,(uint16_t)(b[k+2]|b[k+3]<<8)};
        return true;
    }
    return false;
}

typedef struct {
    void *data;
    UInt32 packets, bytes;
    AudioStreamPacketDescription desc;
} MicInput;

static OSStatus micSupply(AudioConverterRef ref, UInt32 *count, AudioBufferList *list,
                          AudioStreamPacketDescription **desc, void *ctx) {
    (void)ref;
    MicInput *in=ctx;
    if (!in->packets) {
        *count=0;
        return micNeedPacket;
    }
    if (*count<in->packets) {
        *count=0;
        return kAudioConverterErr_InvalidInputSize;
    }
    list->mNumberBuffers=1;
    list->mBuffers[0]=(AudioBuffer){1,in->bytes,in->data};
    *count=in->packets;
    if (desc) *desc=in->desc.mDataByteSize ? &in->desc : NULL;
    in->packets=0;
    return noErr;
}

static OSStatus micConverter(AudioConverterRef *codec, bool encode) {
    AudioStreamBasicDescription pcm={.mSampleRate=micRate,.mFormatID=kAudioFormatLinearPCM,
        .mFormatFlags=kAudioFormatFlagIsSignedInteger|kAudioFormatFlagIsPacked,
        .mBytesPerPacket=2,.mFramesPerPacket=1,.mBytesPerFrame=2,.mChannelsPerFrame=1,
        .mBitsPerChannel=16};
    AudioStreamBasicDescription opus={.mSampleRate=micRate,.mFormatID=kAudioFormatOpus,
        .mFramesPerPacket=micSamples,.mChannelsPerFrame=1};
    if (encode) { // Offline wideband fixture only.
        pcm.mSampleRate=opus.mSampleRate=16000;
        opus.mFramesPerPacket=320;
    }
    return AudioConverterNew(encode ? &pcm : &opus,encode ? &opus : &pcm,codec);
}

static OSStatus micDecode(AudioConverterRef codec, MicPacket packet, int16_t *pcm,
                          bool first, unsigned *produced) {
    *produced=0;
    MicInput source={(void *)packet.bytes,1,packet.length,{0,micSamples,packet.length}};
    UInt32 count=micSamples;
    AudioBufferList list={1,{{1,2*micSamples,pcm}}};
    OSStatus err=AudioConverterFillComplexBuffer(codec,micSupply,&source,&count,&list,NULL);
    // Some versions withhold 120 samples on the first packet. Do not
    // count padding as sound, or mask any error from the decoder itself.
    if (err && !(err==micNeedPacket && first && count==840)) return err;
    if ((count!=micSamples && !(first && count==840)) || source.packets ||
        list.mBuffers[0].mDataByteSize!=2*count) return kAudioConverterErr_InvalidOutputSize;
    *produced=count;
    return noErr;
}

typedef struct {
    unsigned packets, good, bad, missing, duplicates, backwards, clipped, samples;
    uint16_t sequence;
    double power, peak, last, gap;
} MicMetrics;

static bool micSequence(MicMetrics *s,uint16_t seq,double now) {
    if (s->packets) {
        uint16_t step=(uint16_t)(seq-s->sequence);
        if (!step) { s->duplicates++; return false; }
        if (step>=0x8000) { s->backwards++; return false; }
        s->missing+=step-1;
        s->gap=fmax(s->gap,now-s->last);
    }
    s->packets++;
    s->sequence=seq;
    s->last=now;
    return true;
}

static double micLevel(MicMetrics *s,const int16_t *pcm,unsigned n) {
    double square=0;
    for (unsigned i=0;i<n;i++) {
        double a=pcm[i]/32768.;
        square+=a*a;
        s->peak=fmax(s->peak,fabs(a));
        if (pcm[i]==INT16_MIN || pcm[i]==INT16_MAX) s->clipped++;
    }
    s->good++;
    s->samples+=n;
    s->power+=square;
    return 10*log10(fmax(square/n,1e-12));
}
