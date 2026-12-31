// Synthetic messages only. No live service, authorization or microphones.
#define main appEntry
#import "a2540-mic-probe.m"
#undef main
#include <assert.h>

static void testPacketGate(void) {
    int original=dup(STDIN_FILENO);
    assert(original>=0);
    for (int i=0;i<4;i++) {
        int pair[2];
        assert(!pipe(pair));
        assert(dup2(pair[0],STDIN_FILENO)==STDIN_FILENO);
        close(pair[0]);
        const char *rows[]={"","Bluetooth Profile Required\n","Error: requires root privileges\n",
            "Nov 14 22:13:20.000\tATT Receive\tRECV\t02 20 01 00 00\t\n"};
        assert(write(pair[1],rows[i],strlen(rows[i]))==(ssize_t)strlen(rows[i]));
        if (i<3) close(pair[1]);
        MicPipe source={0};
        assert(pkWait(&source)==(i==3));
        assert(source.text.stream.profile==(i==1) && source.text.denied==(i==2));
        if (i==3) {
            assert(source.firstTraffic>0);
            double start=source.firstTraffic;
            close(pair[1]);
            pkRead(&source,false,ignoreVoice,NULL);
            assert(source.done && !source.error && !source.text.stream.accepted && source.firstTraffic==start);
        } else assert(!source.firstTraffic);
    }
    assert(dup2(original,STDIN_FILENO)==STDIN_FILENO);
    close(original);
    puts("PASS PacketLogger empty stream, profile, permission, readiness and EOF.");
}

@implementation MicDiagnostic (FakeReply)
- (void)testReply:(int)mode {
    started=uptime();
    xpc_object_t reply=xpc_dictionary_create_empty();
    if (mode==2) {
        const char reason[]="Bluetooth Profile Required";
        xpc_dictionary_set_data(reply,"packet",reason,sizeof reason);
    } else xpc_dictionary_set_bool(reply,"RequiresAuth",mode==1);
    [self message:reply];
    assert([self canRecord]==(mode==0));
    [self shutdown];
    assert(![self canRecord]);
}
@end
@implementation MicProbe (FocusTest)
- (void)testStop {
    diagnostic=[MicDiagnostic new];
    consentDeadline=uptime()+25;
    [self windowDidResignKey:[NSNotification notificationWithName:NSWindowDidResignKeyNotification object:nil]];
    assert(!finishedDiagnostic && !capturing);
    consentDeadline=0;
    waiting=YES;
    [self windowDidResignKey:[NSNotification notificationWithName:NSWindowDidResignKeyNotification object:nil]];
    assert(finishedDiagnostic && !waiting && !capturing);
}
@end

// No device is attached and dev.armed remains false for the entire test.
@implementation MicHold (SideTest)
- (void)testClips {
    assert(!sideConverter(&decoder));
    assert(!sideConverter(&secondDecoder));
    for (unsigned i=0;i<2;i++) {
        assert(decoder);
        ready=waiting=capturing=YES;
        began=edgeTime=uptime();
        deadline=began+4;
        [self resetTake];
        assert(!quality.full && !quality.peak && !quality.processedPeak && !quality.gain);
        assert(!stats.good && !firstDecode && !releaseTime && !pendingLoss && !used);
        uint8_t silence[100]={0,0,0,0,93,0xb8,0xff,0xfe};
        for (unsigned j=0;j<12;j++) {
            silence[2]=j+(i && j>=5);
            [self receive:silence length:100 report:0xfa result:0];
        }
        assert(stats.good==12 && stats.missing==(unsigned)i);
        assert(quality.padded==i*micSamples);
        if (i==0) {
            for (unsigned k=0;k<used;k++) wave[k]=1.25f*sin(2*acos(-1.)*650*k/micRate);
            releaseTime=uptime();
            [self releaseKey];
            assert(draining);
            [self completeTake];
            assert(quality.full && quality.peak>1.2 && quality.gain<1);
            assert([takeInfo[0] containsString:@"缺 0 帧"]);
        } else {
            // End the second, quiet clip without a physical key-up.
            [self finish:"stream-end"];
            assert(ended && !releaseTime && !quality.full && quality.peak<.001 && quality.gain==1);
            assert([takeInfo[1] containsString:@"补静音 20 ms"]);
            assert([takeInfo[0] containsString:@"缺 0 帧"]);
        }
        assert(!capturing && !draining && !dev.armed);
        assert(clean[i].length==2*used && original[i].length==clean[i].length);
    }
    printf("Synthetic two-take lengths=%lu,%lu\n",clean[0].length,clean[1].length);
    assert(clean[0]!=clean[1] && clean[1].length==clean[0].length+2*micSamples);
    for (int j=0;j<2;j++) {
        NSUInteger frames=clean[j].length/2-j*micSamples;
        assert(frames==12*micSamples || frames==12*micSamples-120);
    }
    [self stop];
    assert(ended && !decoder && !secondDecoder && take==2);
    puts("PASS loud/quiet separation, float decode, one gap, release and stream cutoff.");
}
- (void)testCancel:(int)reason {
    ready=waiting=capturing=YES;
    expire=conflictCheck=uptime()+8;
    began=edgeTime=uptime();
    deadline=began-.01;
    if (!reason) [self stop];
    if (reason==1) [self tick];
    if (reason==2) [self windowDidResignKey:[NSNotification notificationWithName:NSWindowDidResignKeyNotification object:nil]];
    assert(ended && !ready && !capturing && !dev.armed);
}
@end
int main(void) {
    @autoreleasepool {
        assert(fabs(sideBudget(10,11)-7.7)<1e-6);
        assert(sideBudget(10,17)>1 && sideBudget(10,17)<2);
        assert(sideBudget(10,19)==0);
        [[MicHold new] testClips];
        for (int i=0;i<3;i++) [[MicHold new] testCancel:i];
        SideGate gate={.earliest=1.0};
        assert(!sideEdge(&gate,1,1.01,.02));
        assert(!sideEdge(&gate,1,1.1,0));
        assert(sideEdge(&gate,0,1.2,.5));
        assert(!sideEdge(&gate,1,1.3,0));
        assert(sideEdge(&gate,0,1.35,.01));
        assert(!sideEdge(&gate,1,2,.5));
        assert(sideEdge(&gate,0,2.01,0));
        assert(sideEdge(&gate,1,2.5,.01));
        assert(!sideEdge(&gate,1,2.51,.01));
        assert(sideEdge(&gate,0,3,INFINITY));
        assert(!sideEdge(&gate,0,3.5,.1));
        puts("PASS held, stale, duplicate, rebound and delayed-up Siri key filtering.");
        testPacketGate();
        for (int i=0;i<3;i++) [[MicDiagnostic new] testReply:i];
        [[MicProbe new] testStop];
        puts("PASS synthetic replies, profile stop, dialog focus changes and cancellation.");
    }
}
