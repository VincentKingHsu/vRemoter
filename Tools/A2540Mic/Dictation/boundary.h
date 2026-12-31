// All decisions run on the main thread. The Core Audio callback only sees
// the bounded single-producer buffer and the current hold deadline.
enum { headLimit=liveRate*80/1000 };
static const double tailLimit=.240, quietPeriod=.070;

// An allowance, never a sleep. Finish as soon as the final sample and
// silence are acknowledged. Esc and the independent hard cutoff win.
static double tailBudget(unsigned queued) {
#ifdef VR_DEV_VOICE
    // Include the 70 ms quiet period plus callback and main-loop jitter.
    return fmax(tailLimit,fmin(queued,liveQueueLimit)/liveRate+.160);
#else
    (void)queued;
    return tailLimit;
#endif
}

typedef struct {
    unsigned token,atLift,queued;
    double lift;
    bool pending,muted;
} DictationTail;
typedef enum { TailWait, TailComplete, TailAbort } TailStep;

static bool publishHead(LiveWriter *writer,unsigned token,const float *wave,unsigned used) {
    unsigned keep=used>headLimit?headLimit:used;
    return !keep || livePush(writer,token,wave+used-keep,keep);
}
static DictationTail freezeTail(LiveWriter *writer,unsigned token,double now) {
    DictationTail tail={0};
    if (!token || token>liveTakes || atomic_load(&writer->active)!=token ||
        atomic_load(&writer->fault)) return tail;
    LiveTake *audio=&writer->takes[token-1];
    unsigned end=atomic_load(&audio->published),pos=atomic_load(&audio->read);
    if (!end || pos>end) return tail;
    return (DictationTail){.token=token,.atLift=end,.queued=end-pos,.lift=now,.pending=true};
}

static double hostSeconds(uint64_t stamp) {
    return AudioConvertHostTimeToNanos(stamp)*1e-9;
}
// Only the consumer can confirm the last sample and subsequent silence.
// Sending a modifier-up before that can truncate the loopback in the IME.
static TailStep advanceTail(DictationTail *tail,LiveWriter *writer,double now,bool safe) {
    unsigned token=tail->token;
    if (!tail->pending || !token || token>liveTakes) return TailAbort;
    LiveTake *audio=&writer->takes[token-1];
    unsigned pos=atomic_load(&audio->read);
    if (!safe || now-tail->lift>=tailBudget(tail->queued) || atomic_load(&writer->fault) ||
        atomic_load(&audio->published)!=tail->atLift || pos>tail->atLift ||
        atomic_load(&writer->active)!=(tail->muted?0:token)) {
        liveMute(writer,token);
        return TailAbort;
    }
    if (pos<tail->atLift) return TailWait;
    if (!tail->muted) {
        liveMute(writer,token);
        tail->muted=true;
    }
    uint64_t zero=atomic_load(&audio->quietHost);
    if (!zero || now-hostSeconds(zero)<quietPeriod) return TailWait;
    return TailComplete;
}
