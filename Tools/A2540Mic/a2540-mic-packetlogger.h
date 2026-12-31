// Unprivileged stdin reader. No process launch, password handling, file
// output, system configuration or microphone control in this module.
#include "a2540-mic-pklg.h"
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <sys/stat.h>
#include <unistd.h>

typedef struct {
    PKText text;
    size_t total;
    double firstTraffic;
    bool done,error;
} MicPipe;

static void pkSummary(MicPipe *pipe,bool binary) {
    PKText *t=&pipe->text;
    PKStream *s=&t->stream;
    printf("Lengths ATT<=32:%u ATT33-89:%u ATT>110:%u outsideSplit=%u continuation=%u "
           "oversizedACL=%u otherMedium=%u otherVoiceLength=%u\n",
           s->shortValue,s->midValue,s->longValue,s->otherSplit,s->continuations,
           t->tooLong,t->otherMedium,t->otherSize);
    printf("Input received=%u ACLorATT=%u L2CAP=%u skippedLines=%u notifications=%u sizeMatch=%u markerB8=%u\n",
           t->received,t->known,t->l2cap,t->oversize,s->notifications,s->voiceSize,s->voiceMarker);
    if (s->broken) printf("Rejected fragments expired=%u replaced=%u oversizedTail=%u other=%u\n",
        s->expired,s->replaced,s->overshot,s->broken-s->expired-s->replaced-s->overshot);
    printf("PacketLogger bytes=%zu rows=%u formatted=%u records=%u incoming=%u "
           "fragments=%u joined=%u merged=%u unmatched=%u broken=%u "
           "candidates=%u accepted=%u profile=%d denied=%d invalid=%d partial=%d error=%d\n",
           pipe->total,t->lines,t->formatted,s->records,s->incoming,s->fragments,s->reassembled,
           s->merged,s->unmatched,s->broken,s->candidates,s->accepted,s->profile,t->denied,
           s->invalid,binary?s->used!=0:t->used!=0,pipe->error);
}

static void ignoreVoice(void *ctx,const uint8_t *bytes,size_t n,double stamp) {
    (void)ctx; (void)bytes; (void)n; (void)stamp;
}

// Nonblocking live reads. The launcher separately time-limits the producer.
// EOF, profile requests, corruption and volume limits stop the consumer.
static void pkReadFrom(int fd,MicPipe *pipe,bool binary,PKVoice deliver,void *ctx) {
    uint8_t buf[4096];
    for (unsigned i=0;!pipe->done && i<16;i++) {
        ssize_t n=read(fd,buf,sizeof buf);
        if (n<0 && (errno==EAGAIN || errno==EINTR)) return;
        if (n<=0) { pipe->error=n<0; pipe->done=true; break; }
        pipe->total+=(size_t)n;
        PKText *t=&pipe->text;
        if (pipe->total>16*1024*1024) t->stream.invalid=pipe->done=true;
        else if (binary) pipe->done=!pkFeed(&t->stream,buf,(size_t)n,deliver,ctx);
        else {
            double now=uptime();
            pipe->done=!pkTextFeed(t,buf,(size_t)n,now,deliver,ctx);
            if (!pipe->firstTraffic && t->traffic) pipe->firstTraffic=now;
        }
        memset(buf,0,sizeof buf);
    }
}

#ifndef VR_DEV_VOICE
static void pkRead(MicPipe *pipe,bool binary,PKVoice deliver,void *ctx) {
    pkReadFrom(STDIN_FILENO,pipe,binary,deliver,ctx);
}

static BOOL pkWait(MicPipe *pipe) {
    struct stat info;
    if (geteuid()==0 || fstat(STDIN_FILENO,&info) || !S_ISFIFO(info.st_mode)) return NO;
    int flags=fcntl(STDIN_FILENO,F_GETFL);
    if (flags<0 || fcntl(STDIN_FILENO,F_SETFL,flags|O_NONBLOCK)) return NO;
    struct pollfd fd={STDIN_FILENO,POLLIN,0};
    while (!quitting && !pipe->done && !pipe->text.traffic) {
        int ready=poll(&fd,1,150);
        if (ready<0 && errno!=EINTR) return NO;
        if (ready>0) pkRead(pipe,false,ignoreVoice,NULL);
    }
    return !pipe->done && !quitting && pipe->text.traffic;
}

// Offline verification of an explicitly supplied trace. Output is limited
// to counters. No HID, playback, virtual microphone or app initialization.
typedef struct { AudioConverterRef decoder; MicMetrics stats; } PKCheck;
static void pkDecode(void *ctx,const uint8_t *value,size_t n,double stamp) {
    PKCheck *test=ctx;
    MicPacket packet;
    int16_t pcm[micSamples];
    unsigned produced;
    MicMetrics *m=&test->stats;
    if (m->packets>=450 || !micParse(value,n,&packet) || !micSequence(m,packet.seq,stamp)) return;
    if (micDecode(test->decoder,packet,pcm,!m->good,&produced)) m->bad++;
    else micLevel(m,pcm,produced);
    memset(pcm,0,sizeof pcm);
}
static int pkOffline(bool binary) {
    if (isatty(STDIN_FILENO) || geteuid()==0) return 2;
    PKCheck check={0};
    if (micConverter(&check.decoder,false)) return 2;
    MicPipe pipe={0};
    while (!pipe.done && !quitting) pkRead(&pipe,binary,pkDecode,&check);
    pkSummary(&pipe,binary);
    MicMetrics m=check.stats;
    printf("Offline parsed=%u decoded=%u bad=%u missing=%u repeated=%u backwards=%u samples=%u peak=%.4f\n",
           m.packets,m.good,m.bad,m.missing,m.duplicates,m.backwards,m.samples,m.peak);
    AudioConverterDispose(check.decoder);
    PKStream *s=&pipe.text.stream;
    if (s->profile || pipe.text.denied) return 3;
    if (quitting || pipe.error || s->invalid || (binary?s->used:pipe.text.used) ||
        s->accepted>450) return 2;
    return m.good && !m.bad ? 0 : 1;
}

#endif
