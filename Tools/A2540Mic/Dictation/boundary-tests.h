// Offline: no window, device, keyboard posting, actual IME or diagnostic feed.
@interface TailFixture : Dictation {
    unsigned releases;
}
- (void)exercise:(BOOL)escape;
@end

@implementation TailFixture
- (BOOL)releaseFn { releases++; return YES; }
- (BOOL)tailSafe { return YES; }
- (void)exercise:(BOOL)escape {
    writer.port.id=77;
    float out[1024];
    AudioBufferList list={1,{{2,sizeof out,out}}};
    for (unsigned i=0;i<2;i++) {
        count=session=i+1; capturing=YES;
        [self resetTake];
        began=edgeTime=uptime(); deadline=began+sideSeconds;
        assert(liveArm(&writer,session,4));
        turn[i].requested=YES;
        for (unsigned j=0;j<4800;j++) wave[j]=.3*sin(.11*j);
        used=960;
        [self publishFrom:0];
        assert(!writer.takes[i].published);
        assert(publishHead(&writer,session,wave,used));
        turn[i].confirmed=YES;
        unsigned before=used; used+=960;
        [self publishFrom:before];
        assert(writer.takes[i].published==1920);
        liveRender(77,NULL,NULL,NULL,&list,NULL,&writer);
        releaseTime=uptime();
        [self releaseKey];
        assert(!dev.armed && draining && tail.pending && tail.queued==1408);
        [self publishFrom:0]; // a late notification cannot add audio
        assert(releases==i && writer.takes[i].published==1920);
        if (escape) {
            [self finish:"escape"];
            liveRender(77,NULL,NULL,NULL,&list,NULL,&writer);
            for (unsigned j=0;j<1024;j++) assert(!out[j]);
            assert(ended && !tail.pending && !writer.active && releases==1);
            assert(writer.takes[0].read==512);
            [self finish:"duplicate-stop"];
            assert(releases==1);
            return;
        }
        for (int k=0;k<4;k++) {
            liveRender(77,NULL,NULL,NULL,&list,NULL,&writer);
            [self serviceTail];
            assert(releases==i);
        }
        assert(!writer.active && writer.takes[i].read==1920 && writer.takes[i].quietHost);
        usleep(80000);
        [self serviceTail];
        assert(!tail.pending && releases==i+1);
        [self completeTake];
        assert(take==i+1 && !draining && !capturing);
    }
    [self finish:"offline-sequence"];
    assert(releases==2);
}
@end

static void boundaryTests(void) {
    holdFn=YES;
    LiveWriter *w=calloc(1,sizeof *w);
    float samples[headLimit+960];
    for (unsigned j=0;j<headLimit+960;j++) samples[j]=j<960?NAN:.2f;
    for (unsigned test=0;test<4;test++) {
        memset(w,0,sizeof *w);
        assert(liveArm(w,1,4));
        assert(!freezeTail(w,1,0).pending);
        assert(publishHead(w,1,samples,headLimit+960));
        DictationTail t=freezeTail(w,1,10);
        assert(t.pending && t.atLift==headLimit && !w->fault);
        if (test==2) w->fault=1;
        if (test==3) w->takes[0].published++;
        assert(advanceTail(&t,w,test==1?10.25:10.01,test!=0)==TailAbort && !w->active);
        assert(liveArm(w,2,4)==(test!=2));
        liveMute(w,1);
        assert(test==2 || w->active==2);
    }
    free(w);
    [[TailFixture new] exercise:NO];
    [[TailFixture new] exercise:YES];
    puts("PASS bounded head, frozen tail, quiet before Fn, two holds, timeout, loss, mutation, emergency mute and release.");
}
