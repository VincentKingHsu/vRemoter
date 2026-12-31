#pragma once
#include "live-device.h"

// One producer on the main thread, one consumer in the HAL render callback.
// Each press gets its own bounded buffer, never reused by the next press.
// The consumer publishes counters only. No locks, allocations or logging in I/O.
enum { LiveLayoutFault=1, LiveQueueFault=2, LiveSampleFault=3, LiveLengthFault=4 };
typedef struct {
    _Atomic unsigned published,read,shortages,audible;
    _Atomic uint64_t firstHost,lastHost,quietHost;
#ifdef VR_DEV_VOICE
    unsigned peakQueued; // producer only, including a rejected burst
#endif
    double x,y;
    float pcm[liveCapacity];
} LiveTake;
typedef struct {
    LiveIO port;
    _Atomic unsigned active,callbacks,fault;
    uint64_t endHost[liveTakes];
    LiveTake takes[liveTakes];
} LiveWriter;

static bool liveArm(LiveWriter *w,unsigned token,double seconds) {
    if (!token || token>liveTakes || !(seconds>0 && seconds<=micHoldSeconds) || atomic_load(&w->fault) ||
        atomic_load(&w->active) || atomic_load(&w->takes[token-1].published)) return false;
    w->endHost[token-1]=mach_absolute_time()+AudioConvertNanosToHostTime((uint64_t)(seconds*1e9));
    atomic_store(&w->active,token);
    return true;
}
static void liveMute(LiveWriter *w,unsigned token) {
    atomic_compare_exchange_strong(&w->active,&token,0);
}
static bool livePush(LiveWriter *w,unsigned token,const float *samples,unsigned n) {
    if (!token || token>liveTakes || token!=atomic_load(&w->active) || !samples || !n) return false;
    LiveTake *t=&w->takes[token-1];
    unsigned start=atomic_load(&t->published);
    // Monotonic counters keep the length limit separate from the ring size.
    // A slot can be reused only after the HAL has published its read cursor.
    _Static_assert(liveCapacity >= liveQueueLimit, "insufficient queue capacity");
    if (start>liveLimit || n>liveLimit-start) {
        liveMute(w,token); atomic_store(&w->fault,LiveLengthFault); return false;
    }
    unsigned pending=start+n-atomic_load(&t->read);
#ifdef VR_DEV_VOICE
    if (pending>t->peakQueued) t->peakQueued=pending;
#endif
    if (pending>liveQueueLimit) {
        liveMute(w,token); atomic_store(&w->fault,LiveQueueFault); return false;
    }
    // 65 Hz high-pass and soft knee, no remote-specific X6 boost or Mac mix.
    const double a=exp(-2*M_PI*65/liveRate);
    for (unsigned i=0;i<n;i++) {
        double v=samples[i];
        if (!isfinite(v)) { liveMute(w,token); atomic_store(&w->fault,LiveSampleFault); return false; }
        t->y=a*(t->y+v-t->x); t->x=v;
        double y=t->y*.8;
        if (fabs(y)>.65) y=copysign(.65+.14*tanh((fabs(y)-.65)/.14),y);
        t->pcm[(start+i)%liveCapacity]=(float)(y*fmin(1.,(start+i)/192.));
    }
    atomic_store(&t->published,start+n);
    return true;
}
static OSStatus liveRender(AudioDeviceID d,const AudioTimeStamp *now,const AudioBufferList *input,
                          const AudioTimeStamp *inTime,AudioBufferList *out,const AudioTimeStamp *outTime,void *ctx) {
    (void)now; (void)input; (void)inTime; (void)outTime;
    LiveWriter *w=ctx;
    liveZero(out);
    unsigned frames=liveLayout(out);
    if (d!=w->port.id || !frames) {
        atomic_store(&w->fault,LiveLayoutFault); atomic_store(&w->active,0); return noErr;
    }
    atomic_fetch_add(&w->callbacks,1);
    uint64_t clock=mach_absolute_time();
    unsigned token=atomic_load(&w->active);
    if (!token) {
        for (unsigned i=0;i<liveTakes;i++) {
            LiveTake *p=&w->takes[i];
            if (atomic_load(&p->lastHost) && !atomic_load(&p->quietHost)) atomic_store(&p->quietHost,clock);
        }
        return noErr;
    }
    if (clock>=w->endHost[token-1]) { liveMute(w,token); return noErr; }
    LiveTake *t=&w->takes[token-1];
    unsigned pos=atomic_load(&t->read),count=atomic_load(&t->published)-pos;
    if (!count) { if (pos) atomic_fetch_add(&t->shortages,frames); return noErr; }
    unsigned stride=out->mNumberBuffers==1?2:1;
    float *l=out->mBuffers[0].mData;
    float *r=stride==2?l+1:out->mBuffers[1].mData;
    unsigned n=frames<count?frames:count,signal=0;
    for (unsigned j=0;j<n;j++) {
        float value=t->pcm[(pos+j)%liveCapacity];
        l[j*stride]=r[j*stride]=value;
        signal+=fabsf(value)>.001f;
    }
    // A concurrent key-up or watchdog invalidates even a partial block.
    if (token!=atomic_load(&w->active) || atomic_load(&w->fault)) { liveZero(out); return noErr; }
    if (!pos) atomic_store(&t->firstHost,clock);
    atomic_store(&t->lastHost,clock);
    atomic_fetch_add(&t->audible,signal);
    if (n<frames) atomic_fetch_add(&t->shortages,frames-n);
    atomic_store(&t->read,pos+n);
    return noErr;
}
static bool liveStart(LiveWriter *w,AudioDeviceID id) {
    if (!liveOpen(&w->port,id,liveRender,w,true)) return false;
    for (int i=0;i<60 && !atomic_load(&w->callbacks) && !atomic_load(&w->fault);i++) usleep(5000);
    if (atomic_load(&w->callbacks) && !atomic_load(&w->fault)) return true;
    liveClose(&w->port); return false;
}
static void liveStop(LiveWriter *w) {
    atomic_store(&w->active,0);
    liveClose(&w->port);
    for (unsigned i=0;i<liveTakes;i++) memset(w->takes[i].pcm,0,sizeof w->takes[i].pcm);
}
