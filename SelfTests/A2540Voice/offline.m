// No physical device, keyboard event, PacketLogger or CoreAudio client.
#define VR_DEV_VOICE 1
#include "../../Sources/A2540Voice/A2540Voice.m"
#include <assert.h>
#include <pthread.h>

// Optional wall-clock soak, without a device. Run the HAL consumer and
// the decoder-side producer on separate threads. Exercise the real stop
// deadline and a stalled upstream pump that delivers batches on recovery.
typedef struct {
    RemoteFeed *feed;
    double start;
    atomic_bool done;
} Soak;
static void waitUntil(double time) {
    double left;
    while ((left=time-liveTime())>0)
        usleep((useconds_t)fmin(10000.,left*1.e6));
}
static void *consume(void *arg) {
    Soak *s=arg;
    float out[960];
    AudioBufferList list={1,{{2,sizeof out,out}}};
    for (unsigned block=0;!atomic_load(&s->done);block++) {
        waitUntil(s->start+block*.010);
        assert(VRVoiceRender(s->feed,77,&list));
        for (unsigned j=0;j<480;j++)
            assert(isfinite(out[2*j]) && out[2*j]==out[2*j+1]);
    }
    return NULL;
}

static int testPrivateInput(void) {
    NSString *path=[NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    assert(!mkfifo(path.fileSystemRepresentation,0600));
    int fd=open(path.fileSystemRepresentation,O_RDONLY|O_NONBLOCK|O_CLOEXEC);
    assert(fd>=0 && !unlink(path.fileSystemRepresentation) && privateInput(fd));
    return fd;
}

// A command-line self-test has no LaunchServices app (pid -1). Model
// the console's own PID without launching or activating a real window.
@interface TestConsoleIdentity : NSObject
@end
@implementation TestConsoleIdentity
- (pid_t)processIdentifier { return getpid(); }
@end

static void testRelayGate(void) {
    VRVoiceEngine *engine=[VRVoiceEngine new];
    NSRunningApplication *console=(id)[TestConsoleIdentity new];
    assert(!ordinaryApp(console));
    engine.mixerInFront=^BOOL{ return YES; };
    assert(![engine skyForeground:console]); // Doubao still requires an external editable target.
    engine.skydive=YES;
    assert([engine skyForeground:console] && ![engine skyReady]); // no reader
    engine.mixerInFront=^BOOL{ return NO; };
    assert(![engine skyForeground:console]);
    engine.mixerInFront=nil;
    assert(![engine skyForeground:console]);
    puts("PASS foreground: local mixer for Skydive only, still requires verified reader");
    VRReader quiet={.state=VRQuiet}, relay={VRSole,8,901,YES};
    VRReader direct={VRSole,9,123,NO};
    VRReader other={VRSole,10,801,NO};
    VRSkyGate g={0};
    // Both unmute attempts on the Mac had a transient unknown reader.
    // Preserve a quiet baseline only, with no click target in the gap.
    VRReader unknown={.state=VRUnknown};
    VRSkyGate gap={0};
    observeReaderAt(&gap,123,quiet,YES,1);
    observeReaderAt(&gap,123,unknown,YES,1.2);
    observeReaderAt(&gap,123,unknown,YES,3);
    assert(!approveReplay(&gap,123,relay,YES,YES));
    VRSkyGate pending=gap;
    observeReaderAt(&gap,123,relay,YES,3.2);
    assert(!readerMatches(gap,123,relay,YES));
    assert(approveReplay(&gap,123,relay,YES,YES));
    observeReaderAt(&gap,123,unknown,YES,3.3);
    observeReaderAt(&gap,123,relay,YES,3.4);
    assert(!readerMatches(gap,123,relay,YES) && !approveReplay(&gap,123,relay,YES,YES));
    VRReader interrupted[]={other,{.state=VRBusy},unknown,unknown,unknown};
    for (unsigned i=0;i<sizeof interrupted/sizeof *interrupted;i++) {
        gap=pending;
        observeReaderAt(&gap,i==2 ? 124 : 123,interrupted[i],i!=3,3.1);
        observeReaderAt(&gap,123,relay,YES,i==4 ? 5 : 3.3);
        assert(!approveReplay(&gap,123,relay,YES,YES));
    }
    // Already recording at startup, unknown app, unverified signature,
    // stale click, wrong device or missing explicit approval never suffice.
    observeReader(&g,123,relay,YES);
    assert(!approveReplay(&g,123,relay,YES,YES));
    observeReader(&g,123,quiet,YES);
    observeReader(&g,123,relay,YES);
    assert(!readerMatches(g,123,relay,YES));
    assert(!approveReplay(&g,123,other,YES,YES));
    assert(!approveReplay(&g,124,relay,YES,YES));
    assert(!approveReplay(&g,123,relay,NO,YES));
    assert(!approveReplay(&g,123,relay,YES,NO));
    assert(approveReplay(&g,123,relay,YES,YES));
    assert(readerMatches(g,123,relay,YES));
    observeReader(&g,123,relay,YES);
    assert(readerMatches(g,123,relay,YES));
    assert(!readerMatches(g,123,relay,NO));
    assert(!readerMatches(g,0,relay,YES));
    assert(!readerMatches(g,123,other,YES));
    VRReader changes[]={quiet,other,{.state=VRBusy},{.state=VRUnknown},
                        {VRSole,9,901,YES},{VRSole,8,902,YES}};
    for (unsigned i=0;i<sizeof changes/sizeof *changes;i++) {
        VRSkyGate revoked=g;
        observeReader(&revoked,123,changes[i],YES);
        observeReader(&revoked,123,relay,YES);
        assert(!readerMatches(revoked,123,relay,YES));
    }
    observeReader(&g,124,relay,YES);
    assert(!approveReplay(&g,124,relay,YES,YES));
    observeReader(&g,123,direct,NO);
    assert(readerMatches(g,123,direct,NO) && !readerMatches(g,123,relay,YES));
    puts("PASS replay gate: quiet edge, confirmation, process/device changes, extra reader and direct client");
}

@implementation VRVoiceEngine (Offline)
- (void)testMix {
    audio.writer.port.id=77;
    float mac[]={.2f,.6f,NAN,2},out[8];
    AudioBufferList list={1,{{2,sizeof out,out}}};
    VRVoicePushMac(self.feed,mac,4);
    assert(!VRVoiceRender(self.feed,77,&list));
    allowMac(&audio.mix,mach_absolute_time());
    assert(VRVoiceRender(self.feed,77,&list) && out[0]==0); // no pre-roll
    VRVoicePushMac(self.feed,mac,4);
    assert(VRVoiceRender(self.feed,77,&list));
    assert(out[0]==.2f && out[2]==.6f && out[4]==0 && out[6]==1);
    assert(liveArm(&audio.writer,1,60));
    atomic_store(&audio.selected,true);
    LiveTake *take=&audio.writer.takes[0];
    take->pcm[0]=.4f; take->pcm[1]=-.6f;
    atomic_store(&take->published,2);
    VRVoicePushMac(self.feed,mac,4);
    assert(VRVoiceRender(self.feed,77,&list));
    assert(fabsf(out[0]-.3f)<1e-6 && out[1]==out[0] && !out[2] && !out[3] && out[6]==1);
    assert(take->read==2 && audio.mix.bothFrames==2 && audio.mix.macFrames==8);
    VRVoiceLevels meter=VRVoiceReadLevels(self.feed);
    assert(meter.mac==1 && meter.output==1 && meter.remote==.6f);
    assert(!VRVoiceReadLevels(self.feed).output);
    liveMute(&audio.writer,1);
    VRVoicePushMac(self.feed,mac,4);
    assert(VRVoiceRender(self.feed,77,&list) && out[0]==.2f && take->quietHost);
    // A stale block must never reappear after an expired lease or mute.
    VRVoicePushMac(self.feed,mac,4);
    atomic_store(&audio.mix.until,1);
    assert(VRVoiceRender(self.feed,77,&list) && !out[0]);
    allowMac(&audio.mix,mach_absolute_time());
    assert(VRVoiceRender(self.feed,77,&list) && !out[0]);
    VRVoicePushMac(self.feed,mac,4);
    [self inputInvalidated];
    assert(!VRVoiceMacActive(self.feed));
    allowMac(&audio.mix,mach_absolute_time());
    assert(VRVoiceRender(self.feed,77,&list) && !out[0]);
    VRVoicePushMac(self.feed,mac,4);
    [self cancelByEscape];
    assert(!VRVoiceMacActive(self.feed) && VRVoiceRender(self.feed,77,&list) && !out[0]);
    [self stop];
    puts("PASS mix: held average, independent release, Mac-only continuity, level, stale queue, expiry, mute and Escape");
}
- (void)testRelayInvalidation {
    self.skydive=YES;
    VRReader relay={VRSole,8,901,YES};
    receiver=(VRSkyGate){.sky=123,.candidate=relay,.confirmed=YES};
    token=1;
    audio.writer.port.id=77;
    assert(liveArm(&audio.writer,1,60) && [self startReceiver]);
    assert(usedReplay && !fnDown && !fnUp && !fnToken);
    atomic_store(&audio.selected,true);
    [self inputInvalidated];
    assert(self.finished && !self.canRepeat && !receiver.confirmed && !self.speaking);
    assert(!atomic_load(&audio.selected) && !atomic_load(&audio.writer.active));
}
- (void)testDirectVoice:(DBState)route {
    self.skydive=YES;
    assert(![self skyReady]); // no connected app, no physical device
    LiveWriter *w=&audio.writer;
    w->port.id=77;
    token=1;
    deadline=liveTime()+60;
    assert(liveArm(w,1,60));
    atomic_store(&audio.selected,true);
    startLimit=liveTime()+2;
    assert([self startReceiver] && state==Speaking && delivered==0);
    assert(![self.message containsString:@"请说"]);
    assert(!fnToken && !fnDown && !fnUp && !pendingUp);
    double now=liveTime();
    [self observeRoute:route at:now];
    if (route!=DBTarget) {
        assert(self.finished && !w->active && !atomic_load(&audio.selected) && !self.canRepeat);
        return;
    }
    float samples[960],out[1920];
    for (unsigned i=0;i<960;i++) samples[i]=.2*sin(.19*i);
    AudioBufferList list={1,{{2,sizeof out,out}}};
    [self appendSamples:samples count:960];
    [self observeRoute:DBTarget at:now];
    assert(w->takes[0].published==960 && delivered==1 && [self.message containsString:@"请说"]);
    [self drainAt:now];
    assert(tail.pending && state==Draining);
    assert(VRVoiceRender(self.feed,77,&list));
    assert(w->takes[0].read==960 && w->takes[0].audible>0);
    [self observeRoute:DBTarget at:now+.02];
    assert(tail.muted && VRVoiceRender(self.feed,77,&list));
    w->takes[0].quietHost=AudioConvertNanosToHostTime((uint64_t)((now+.03)*1e9));
    [self observeRoute:DBTarget at:now+.12];
    assert(state==Stopping && !w->active && !atomic_load(&audio.selected));
    [self observeRoute:DBTarget at:now+.14]; // Skydive itself may keep listening
    assert(completed==1 && self.canRepeat && !fnToken && !fnDown && !fnUp);
    int fd=testPrivateInput();
    assert([self resetForNextInput:fd] && self.skydive && !self.speaking);
    assert(liveArm(w,++token,60) && [self startReceiver]);
    atomic_store(&audio.selected,true);
    [self appendSamples:samples count:960];
    [self cancelByEscape];
    assert(VRVoiceRender(self.feed,77,&list) && !w->active && !fnDown && !fnUp);
    for (unsigned j=0;j<1920;j++) assert(out[j]==0);
    [self stop]; close(fd);
    assert(self.escaped && self.finished && !self.canRepeat);
}
- (void)testQuietLaunch {
    assert(!canPrime(NO,YES,NO,1));
    assert(!canPrime(YES,NO,NO,1));
    assert(!canPrime(YES,YES,NO,.44));
    assert(!canPrime(YES,YES,NO,2));
    assert(canPrime(YES,YES,NO,.45));
    assert(canPrime(NO,YES,YES,.2));
    self.skydive=YES;
    token=1;
    startLimit=liveTime()+2;
    assert(liveArm(&audio.writer,1,60) && [self startReceiver]);
    [self observeRoute:DBTarget at:startLimit-.01];
    assert(!self.finished && !packets && !delivered);
    [self observeRoute:DBTarget at:startLimit];
    assert(self.finished && !audio.writer.active && !fnToken && !fnDown && !fnUp);
    puts("PASS quiet launch: current acknowledgement, deliberate hold, no false ready and no-data cutoff");
}
- (void)testWallMinute {
    LiveWriter *w=&audio.writer;
    LiveTake *take=&w->takes[0];
    w->port.id=77;
    token=1; state=Speaking;
    Soak soak={.feed=&audio,.start=liveTime()};
    deadline=soak.start+60;
    assert(liveArm(w,1,60));
    atomic_store(&audio.selected,true);
    pthread_t worker;
    assert(!pthread_create(&worker,NULL,consume,&soak));
    float samples[960];
    for (unsigned i=0;i<960;i++) samples[i]=.2*sin(.19*i);
    unsigned stalls=0;
    while (![self drainIfDue:liveTime()]) {
        double elapsed=liveTime()-soak.start;
        if (elapsed>=5+10*stalls && stalls<6) {
            stalls++;
            usleep(190000);
            continue;
        }
        while ((packets+1)*.02<=elapsed) {
            [self appendSamples:samples count:960];
            assert(!formatError && !w->fault);
        }
        usleep(3000);
    }
    assert(atLimit && tail.pending && tail.lift-soak.start>59.4);
    TailStep step;
    while ((step=advanceTail(&tail,w,liveTime(),true))==TailWait) usleep(5000);
    atomic_store(&soak.done,true);
    assert(!pthread_join(worker,NULL));
    assert(step==TailComplete && stalls==6 && take->read==take->published);
    assert(take->read==packets*960 && take->peakQueued>liveRate*150/1000);
    assert(!w->fault && !w->active && liveTime()-soak.start<=60);
    waitUntil(soak.start+60);
    printf("PASS 60s wall-clock simulation, %u stalls, peak=%.2f ms, cutoff=%.3f s, written=read=%u, fault=0\n",
           stalls,take->peakQueued*1000./liveRate,tail.lift-soak.start,take->read);
    [self stop];
}
- (void)testMinuteOfPackets {
    // Two ACL fragments per synthetic silence frame, including a sequence
    // wrap. Use the developer decoder and the actual virtual-output callback.
    assert(!sideConverter(&decoder));
    token=1; state=Speaking;
    audio.writer.port.id=77;
    assert(liveArm(&audio.writer,1,60));
    atomic_store(&audio.selected,true);
    float out[1920];
    AudioBufferList list={1,{{2,sizeof out,out}}};
    uint8_t pdu[107]={103,0,4,0,0x1b,42,0,0,0,0,0,93,0xb8,0xff,0xfe};
    for (unsigned i=0;i<3000;i++) {
        uint16_t seq=(uint16_t)(65534+i);
        pdu[9]=seq; pdu[10]=seq>>8;
        unsigned split=30+i%57;
        for (unsigned j=0;j<2;j++) {
            unsigned size=j?107-split:split;
            const uint8_t *part=j?pdu+split:pdu;
            char row[512];
            size_t n=snprintf(row,sizeof row,"Nov 14 22:13:20.000\t%s Receive\tRECV\t02 %02X %02X 00 ",
                              j?"ACL":"L2CAP",j?0x10:0x20,size);
            for (unsigned k=0;k<size;k++)
                n+=snprintf(row+n,sizeof row-n,"%02X%c",part[k],k+1==size?'\t':' ');
            row[n++]='\n';
            assert(pkTextFeed(&stream.text,(uint8_t *)row,n,1+i*.02+j*.001,voicePacket,(__bridge void *)self));
        }
        if (i>=2) assert(VRVoiceRender(self.feed,77,&list));
    }
    for (unsigned j=0;j<2;j++) assert(VRVoiceRender(self.feed,77,&list));
    assert(stream.text.stream.reassembled==3000 && packets==3000 && !formatError);
    assert(!stats.bad && !stats.missing && stats.good==3000 && !audio.writer.fault);
    unsigned count=audio.writer.takes[0].published;
    assert((count==liveLimit || count==liveLimit-120) && audio.writer.takes[0].read==count);
    printf("PASS 6000 synthetic fragments -> 3000 Opus packets -> %u samples. No device I/O.\n",count);
    [self stop];
}
- (void)testSideStart {
    assert(launchStep(0,10,YES,YES,NO,NO)==NoPress);
    assert(launchStep(10,10.1,YES,YES,NO,NO)==Debouncing);
    assert(launchStep(10,10.15,YES,YES,NO,NO)==RequestProducer);
    assert(launchStep(10,10.2,YES,YES,YES,NO)==AwaitTraffic);
    assert(launchStep(10,10.2,YES,YES,YES,YES)==StartCapture);
    assert(launchStep(10,10.2,NO,YES,YES,YES)==DropPress);
    assert(launchStep(10,10.2,YES,NO,YES,YES)==DropPress);
    assert(launchStep(10,12,YES,YES,YES,YES)==DropPress);
    gate.down=true;
    self.acceptsSideStart=YES;
    assert(!self.acceptsSideStart && !self.startConfirmed);
    gate.down=false;
    self.acceptsSideStart=YES;
    assert(self.acceptsSideStart && !self.pendingStart);
    assert(!sideEdge(&gate,1,gate.earliest+.01,.05)); // queued before offer
    assert(sideEdge(&gate,0,gate.earliest+.05,0));
    gate.down=true; pendingSince=liveTime();
    [self edge:NO stamp:0];
    assert(!self.pendingStart && !gate.down && !token && !mic.armed);
    gate.down=true; pendingSince=liveTime();
    [self beginCapture:63.7];
    assert(!self.acceptsSideStart && self.pendingStart);
    [self edge:NO stamp:0];
    assert(!self.pendingStart && !self.startConfirmed && !mic.armed);
    [self cancelByEscape]; [self stop];
    assert(self.escaped && !self.canRepeat && !self.pendingStart);
}
- (void)longTake {
    LiveWriter *w=&audio.writer;
    w->port.id=77;
    assert(micHoldSeconds==60 && liveLimit==2880000 && liveTakes==1);
    assert(sizeof audio+sizeof wave < 100000);
    assert(holdBudget(63)==60 && holdBudget(6.25)==6 && holdBudget(4.25)==4);
    assert(!holdBudget(4.24) && !holdBudget(-.05));
    assert(!liveArm(w,1,60.01) && liveArm(w,1,60));
    atomic_store(&audio.selected,true);
    token=1; state=Speaking;
    float samples[960],out[1920];
    AudioBufferList list={1,{{2,sizeof out,out}}};
    double x=0,y=0,a=exp(-2*M_PI*65/liveRate);
    // Burst delivery and mismatched HAL blocks wrap the ring repeatedly.
    // Verify every sample rather than just the final read cursor.
    unsigned consumed=0;
    for (unsigned i=0,batch=0;i<3000;batch++) {
        unsigned burst=1+batch%16;
        if (i+burst>3000) burst=3000-i;
        for (unsigned k=0;k<burst;k++,i++) {
            for (int j=0;j<960;j++) samples[j]=.25*sin(.11*(i*960+j));
            [self appendSamples:samples count:960];
            assert(used==144 && !formatError);
        }
        while (consumed<i*960) {
            unsigned n=MIN(512u,i*960-consumed);
            list.mBuffers[0].mDataByteSize=n*2*sizeof(float);
            assert(VRVoiceRender(self.feed,77,&list));
            for (unsigned j=0;j<n;j++,consumed++) {
                float sample=.25*sin(.11*consumed);
                y=a*(y+sample-x); x=sample;
                double expected=y*.8*fmin(1.,consumed/192.);
                assert(fabs(out[2*j]-expected)<1e-6 && out[2*j]==out[2*j+1]);
            }
        }
    }
    assert(w->takes[0].read==2880000 && w->takes[0].audible>2800000 && packets==3000);
    assert(w->takes[0].peakQueued==liveQueueLimit);
    assert(!livePush(w,1,samples,1) && w->fault==LiveLengthFault && !w->active);
    puts("PASS 2,880,000 samples, 20-320 ms bursts, exact stereo output and hard sample limit");
    [self stop];
}
- (void)testBacklog {
    LiveWriter *w=&audio.writer;
    LiveTake *take=&w->takes[0];
    w->port.id=77;
    assert(liveArm(w,1,60));
    atomic_store(&audio.selected,true);
    token=1; state=Speaking;
    float samples[960],out[1920];
    for (unsigned i=0;i<960;i++) samples[i]=.2*sin(.19*i);
    AudioBufferList list={1,{{2,sizeof out,out}}};
    for (unsigned i=0;i<42;i++) {
        [self appendSamples:samples count:960];
        if (i<35) assert(VRVoiceRender(self.feed,77,&list));
    }
    list.mBuffers[0].mDataByteSize=256*2*sizeof(float);
    assert(VRVoiceRender(self.feed,77,&list));
    assert(take->published==40320 && take->read==33856);
    [self appendSamples:samples count:960];
    assert(take->peakQueued==7424 && !w->fault && !formatError && w->active);
    assert([self.metrics containsString:@"peakMs=154.67"]);
    // Pad to the maximum allowed queue and simulate release. The old
    // 240 ms guard would abort before the last sample had been read.
    for (unsigned i=0;i<8;i++) [self appendSamples:samples count:960];
    assert(livePush(w,1,samples,256));
    double now=liveTime();
    deadline=now+.51;
    assert(![self drainIfDue:now-.02]);
    assert([self drainIfDue:now] && atLimit);
    assert(tail.queued==liveQueueLimit && deadline-now>.47 && deadline-now<.49);
    assert(advanceTail(&tail,w,now+.25,true)==TailWait);
    list.mBuffers[0].mDataByteSize=sizeof out;
    for (unsigned i=0;i<16;i++) assert(VRVoiceRender(self.feed,77,&list));
    assert(take->published==take->read && !w->fault);
    assert(advanceTail(&tail,w,now+.32,true)==TailWait);
    assert(VRVoiceRender(self.feed,77,&list));
    take->quietHost=AudioConvertNanosToHostTime((uint64_t)((now+.33)*1e9));
    assert(advanceTail(&tail,w,now+.36,true)==TailWait);
    assert(advanceTail(&tail,w,now+.41,true)==TailComplete);
    puts("PASS replay 40320/33856 + 960, 154.67 ms accepted; 320 ms queued at cutoff, all delivered before Fn release");
    [self stop];
}
- (void)testStalledOutput:(BOOL)overflow {
    LiveWriter *w=&audio.writer;
    assert(liveArm(w,1,60));
    token=1; state=Speaking;
    float samples[960]={0};
    for (unsigned i=0;i<16;i++) assert(livePush(w,1,samples,960));
    if (overflow) {
        assert(!livePush(w,1,samples,1) && w->fault==LiveQueueFault);
    } else {
        double now=liveTime();
        deadline=now+.45;
        [self drainAt:now];
        assert(deadline==now+.45);
        assert(advanceTail(&tail,w,now+.49,true)==TailAbort);
    }
    assert(!w->active && !w->takes[0].read && w->takes[0].published==liveQueueLimit);
    [self stop];
}
- (void)testAfterTranscript:(double)seconds {
    int fd=testPrivateInput();
    double now=liveTime();
    heldSeconds=seconds; state=Stopping; tail.pending=true;
    [self observeRoute:DBIdle at:now];
    assert(self.canRepeat && completed && !retryAfterTimeout);
    assert([self resetForNextInput:fd]);
    self.acceptsSideStart=YES;
    if (seconds>=30) {
        assert(readyAfter==now+1 && !self.acceptsSideStart);
        [self edge:YES stamp:mach_absolute_time()];
        assert(self.sideHeld && !self.pendingStart);
        readyAfter=0;
        self.acceptsSideStart=YES;
        assert(!self.acceptsSideStart);
        [self edge:NO stamp:0];
    } else assert(self.acceptsSideStart);
    assert(!self.pendingStart && !self.speaking && !audio.writer.active);
    [self stop];
    close(fd);
}
- (void)testStartTimeout:(DBState)route {
    double now=liveTime();
    token=1; state=Starting; startLimit=now; deadline=now+58;
    gate.down=true; claimed=YES; expires=now+60;
    __block unsigned releases=0;
    self.relinquish=^{ releases++; };
    assert(liveArm(&audio.writer,1,60));
    atomic_store(&audio.selected,true);
    float samples[960]={.1};
    [self appendSamples:samples count:960];
    assert(!delivered && used==960 && !audio.writer.takes[0].published);
    [self observeRoute:DBIdle at:now-.01];
    assert(!self.captureEnded && self.speaking);
    [self observeRoute:route at:now];
    if (route!=DBIdle) {
        assert(self.finished && !self.canRepeat && releases==1);
        return;
    }
    assert(startTimedOut && self.captureEnded && !self.speaking && !self.finished);
    assert(!audio.writer.active && !audio.selected && !deadline && !fnToken);
    [self observeRoute:DBIdle at:stopAt+.1];
    assert(!self.canRepeat && !releases);
    [self observeRoute:DBIdle at:stopAt+.3];
    assert(self.canRepeat && !completed && releases==1 && !self.finished);
    int fd=testPrivateInput();
    assert([self resetForNextInput:fd] && self.sideHeld && !startTimedOut);
    assert(!used && !wave[0] && !self.pendingStart && !audio.selected);
    self.acceptsSideStart=YES;
    assert(!self.acceptsSideStart);
    [self edge:NO stamp:0];
    self.acceptsSideStart=YES;
    assert(!self.acceptsSideStart && !self.pendingStart);
    readyAfter=0;
    self.acceptsSideStart=YES;
    assert(self.acceptsSideStart && !self.pendingStart && !self.startConfirmed);
    [self cancelByEscape]; [self stop];
    assert(self.escaped && releases==1);
    close(fd);
}
- (void)testFreshInput {
    // Keep the side gate across multiple takes. The FIFO contains no data.
    int fd=testPrivateInput();
    assert(![self resetForNextInput:fd]);
    LiveWriter *w=&audio.writer;
    w->port.id=77;
    float samples[960],out[1920];
    AudioBufferList list={1,{{2,sizeof out,out}}};
    for (unsigned i=0;i<960;i++) samples[i]=.2*sin(.19*i);
    for (int take=1;take<=40;take++) {
        assert(!self.canRepeat && !self.pendingStart && !w->active && !w->takes[0].read);
        assert(!w->takes[0].peakQueued && !atLimit && !formatError);
        assert(!used && !stream.firstTraffic && !stream.text.stream.used && !stream.text.used);
        assert(!VRVoiceRender(self.feed,77,&list));
        assert(liveArm(w,1,60));
        atomic_store(&audio.selected,true);
        token=1; state=Starting;
        // More than 80ms before the IME starts, then a tail spanning a wrap.
        for (unsigned i=0;i<15;i++) [self appendSamples:samples count:960];
        assert(used==headLimit && !formatError && publishHead(w,1,wave,used));
        for (int i=0;i<4;i++) assert(VRVoiceRender(self.feed,77,&list));
        state=Speaking;
        for (int i=0;i<4;i++) {
            [self appendSamples:samples count:960];
            assert(VRVoiceRender(self.feed,77,&list));
        }
        [self appendSamples:samples count:960];
        double now=liveTime();
        deadline=now+1;
        gate.down=true;
        [self drainAt:now];
        assert(self.captureEnded && tail.pending && tail.queued==960 && state==Draining);
        assert(VRVoiceRender(self.feed,77,&list));
        assert(advanceTail(&tail,w,liveTime(),true)==TailWait);
        assert(VRVoiceRender(self.feed,77,&list));
        assert(advanceTail(&tail,w,liveTime()+.08,true)==TailComplete);
        assert(w->takes[0].read==8640);
        atomic_store(&audio.selected,false);
        deadline=0; self.canRepeat=YES; state=Stopping; atLimit=YES;
        stream.firstTraffic=1; stream.text.used=5; stream.text.stream.used=14;
        assert(![self resetForNextInput:-1] && [self resetForNextInput:fd]);
        assert(w->port.id==77 && self.sideHeld && !self.speaking);
        self.acceptsSideStart=YES;
        assert(!self.acceptsSideStart);
        [self edge:NO stamp:0];
        assert(!self.sideHeld && gate.earliest>=now && !self.pendingStart);
    }
    [self cancelByEscape];
    self.canRepeat=YES;
    assert(![self resetForNextInput:fd]);
    [self stop];
    close(fd);
}
- (void)exercise {
    LiveWriter *w=&audio.writer;
    w->port.id=77;
    float samples[960],out[1024];
    for (unsigned i=0;i<960;i++) samples[i]=.2*sin(.19*i);
    AudioBufferList list={1,{{2,sizeof out,out}}};
    assert(!VRVoiceRender(self.feed,77,&list));
    assert(liveArm(w,1,60));
    atomic_store(&audio.selected,true);
    assert(publishHead(w,1,samples,960));
    assert(VRVoiceRender(self.feed,77,&list));
    assert(w->takes[0].read==512 && w->takes[0].audible>100);
    for (unsigned i=0;i<15;i++) assert(livePush(w,1,samples,960));
    DictationTail frozen=freezeTail(w,1,liveTime());
    assert(frozen.queued==14848);
    [self cancelByEscape];
    [self cancelByEscape];
    assert(self.escaped && !atomic_load(&w->active));
    assert(VRVoiceRender(self.feed,77,&list));
    for (int j=0;j<1024;j++) assert(out[j]==0);
    assert(w->takes[0].read==512 && !livePush(w,1,samples,16));
    [self stop]; [self stop];
    assert(self.finished && !VRVoiceRender(self.feed,77,&list));
}
@end
int main(int argc, const char *argv[]) {
    @autoreleasepool {
        if (argc==2 && !strcmp(argv[1],"--soak")) {
            [[VRVoiceEngine new] testWallMinute];
            return 0;
        }
        [[VRVoiceEngine new] exercise];
        [[VRVoiceEngine new] testMix];
        testRelayGate();
        [[VRVoiceEngine new] testRelayInvalidation];
        [[VRVoiceEngine new] testQuietLaunch];
        for (int route=DBUnknown;route<=DBForeign;route++)
            [[VRVoiceEngine new] testDirectVoice:(DBState)route];
        puts("PASS direct voice: no Fn, tail, repeat, Esc mute, missing/idle/foreign input");
        [[VRVoiceEngine new] testMinuteOfPackets];
        [[VRVoiceEngine new] testFreshInput];
        [[VRVoiceEngine new] longTake];
        [[VRVoiceEngine new] testBacklog];
        [[VRVoiceEngine new] testStalledOutput:YES];
        [[VRVoiceEngine new] testStalledOutput:NO];
        [[VRVoiceEngine new] testAfterTranscript:45.84];
        [[VRVoiceEngine new] testAfterTranscript:3.26];
        [[VRVoiceEngine new] testStartTimeout:DBIdle];
        [[VRVoiceEngine new] testStartTimeout:DBUnknown];
        [[VRVoiceEngine new] testStartTimeout:DBForeign];
        puts("PASS: IME start timeout discards one idle take, fresh hold required; unknown/foreign routes stop");
        [[VRVoiceEngine new] testSideStart];
        VRVoiceEngine *rejected=[VRVoiceEngine new];
        assert(![rejected prepare:-1 device:0 mapped:NO] && rejected.finished);
        SideGate g={.earliest=1};
        assert(!sideEdge(&g,1,1.01,.5));
        assert(sideEdge(&g,0,2,INFINITY));
        assert(sideEdge(&g,1,2.5,.01) && !sideEdge(&g,1,2.6,.01));
        assert(sideEdge(&g,0,2.9,.8) && !sideEdge(&g,0,3,.01));
        puts("PASS: side start debounce, handoff, lift, expiry, FIFO rejection, edge ownership, head/tail, 60s ring, 40 resets, Esc silence");
    }
    return 0;
}
