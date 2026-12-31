// The existing AudioPipe lock serializes submit, render and detach. The
// authorization/watchdog side touches only atomics, never the audio queue.
#pragma once
enum { macCapacity = 1536 }; // 32 ms at 48 kHz. Drop old samples, never catch up.
typedef struct {
    _Atomic uint64_t until;
    _Atomic unsigned epoch;
    unsigned queuedEpoch, head, count;
    float pcm[macCapacity];
    _Atomic float macPeak, remotePeak, outputPeak;
    _Atomic uint64_t macFrames, bothFrames, macSignal, mixedSignal;
} SiriMix;

typedef struct {
    LiveWriter writer;
    atomic_bool selected;
    SiriMix mix;
} RemoteFeed;

static void muteMac(SiriMix *mix) {
    if (atomic_exchange(&mix->until,0)) atomic_fetch_add(&mix->epoch,1);
}

static void allowMac(SiriMix *mix,uint64_t now) {
    // A stalled control thread cannot keep a continuous microphone live.
    uint64_t end=now+AudioConvertNanosToHostTime(150000000);
    if (now>=atomic_load(&mix->until)) atomic_fetch_add(&mix->epoch,1);
    atomic_store(&mix->until,end);
}

BOOL VRVoiceMacActive(void *context) {
    RemoteFeed *feed=context;
    return feed && mach_absolute_time()<atomic_load(&feed->mix.until);
}

void VRVoicePushMac(void *context,const float *input,unsigned n) {
    if (!context || !input || !n) return;
    SiriMix *m=&((RemoteFeed *)context)->mix;
    unsigned epoch=atomic_load(&m->epoch);
    if (!VRVoiceMacActive(context)) return;
    if (m->queuedEpoch!=epoch) {
        m->queuedEpoch=epoch;
        m->head=m->count=0;
    }
    if (n>macCapacity) { input+=n-macCapacity; n=macCapacity; }
    if (n+m->count>macCapacity) {
        m->head=(m->head+m->count+n-macCapacity)%macCapacity;
        m->count=macCapacity-n;
    }
    for (unsigned i=0;i<n;i++)
        m->pcm[(m->head+m->count+i)%macCapacity]=isfinite(input[i]) ? fminf(1,fmaxf(-1,input[i])) : 0;
    m->count+=n;
}

static void meter(_Atomic float *peak,float value) {
    float prev=atomic_load(peak);
    while (value>prev && !atomic_compare_exchange_weak(peak,&prev,value)) {}
}

VRVoiceLevels VRVoiceReadLevels(void *context) {
    SiriMix *m=&((RemoteFeed *)context)->mix;
    return (VRVoiceLevels){atomic_exchange(&m->macPeak,0),atomic_exchange(&m->remotePeak,0),
                           atomic_exchange(&m->outputPeak,0)};
}

BOOL VRVoiceRender(void *context,AudioDeviceID device,AudioBufferList *out) {
    RemoteFeed *feed=context;
    if (!feed) return NO;
    SiriMix *m=&feed->mix;
    BOOL selected=atomic_load(&feed->selected);
    BOOL mac=VRVoiceMacActive(feed);
    if (!selected && !mac) return NO;
    unsigned frames=liveLayout(out);
    if (!frames || device!=feed->writer.port.id) {
        liveZero(out);
        muteMac(m);
        atomic_store(&feed->writer.fault,LiveLayoutFault);
        atomic_store(&feed->writer.active,0);
        return YES;
    }
    // liveRender remains the sole remote consumer. Its read cursor and
    // quiet acknowledgement are independent of the Mac stream.
    LiveTake *take=&feed->writer.takes[0];
    unsigned before=atomic_load(&take->read);
    if (selected) liveRender(device,NULL,NULL,NULL,out,NULL,&feed->writer);
    else liveZero(out);
    unsigned remote=atomic_load(&take->read)-before;
    unsigned epoch=atomic_load(&m->epoch);
    unsigned local=mac && m->queuedEpoch==epoch ? MIN(frames,m->count) : 0;
    unsigned stride=out->mNumberBuffers==1?2:1;
    float *l=out->mBuffers[0].mData, *r=stride==2?l+1:out->mBuffers[1].mData;
    float mp=0,rp=0,op=0;
    unsigned macSignal=0,mixedSignal=0;
    for (unsigned j=0;j<MAX(local,remote);j++) {
        float a=j<local ? m->pcm[(m->head+j)%macCapacity] : 0;
        float b=j<remote ? l[j*stride] : 0;
        float sum=(j<local && j<remote) ? .5f*(a+b) : a+b;
        float v=fmaxf(-1,fminf(1,sum));
        if (fabsf(a)>.001f) {
            macSignal++;
            if (fabsf(b)>.001f) mixedSignal++;
        }
        mp=fmaxf(mp,fabsf(a)); rp=fmaxf(rp,fabsf(b)); op=fmaxf(op,fabsf(v));
        l[j*stride]=r[j*stride]=v;
    }
    m->head=(m->head+local)%macCapacity;
    m->count-=local;
    if ((local && (!VRVoiceMacActive(feed) || atomic_load(&m->epoch)!=epoch)) ||
        (remote && !atomic_load(&feed->writer.active)) || atomic_load(&feed->writer.fault)) {
        liveZero(out);
        return YES;
    }
    meter(&m->macPeak,mp); meter(&m->remotePeak,rp); meter(&m->outputPeak,op);
    atomic_fetch_add(&m->macFrames,local);
    atomic_fetch_add(&m->bothFrames,MIN(local,remote));
    atomic_fetch_add(&m->macSignal,macSignal);
    atomic_fetch_add(&m->mixedSignal,mixedSignal);
    return YES;
}
