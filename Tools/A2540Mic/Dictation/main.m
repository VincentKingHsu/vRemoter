#import "dictation.m"
#import "boundary-tests.h"

// The launcher's private FIFO is opened before authorization. Only its
// anonymous handles remain by the time the Apple command starts.
static int attachPipe(const char *name) {
    struct stat st;
    if (strncmp(name,"/private/tmp/a2540-ime.",strlen("/private/tmp/a2540-ime.")) ||
        lstat(name,&st) || !S_ISFIFO(st.st_mode) || st.st_uid!=getuid() || (st.st_mode&077)) return 1;
    int fd=open(name,O_RDONLY|O_NONBLOCK|O_NOFOLLOW);
    if (fd<0 || fstat(fd,&st) || !S_ISFIFO(st.st_mode) || st.st_uid!=getuid() || (st.st_mode&077)) return 1;
    if (dup2(fd,STDIN_FILENO)<0) return 1;
    if (fd!=STDIN_FILENO) close(fd);
    puts("Reader ready.");
    signal(SIGALRM,interrupt);
    alarm(75);
    BOOL ok=pkWait(&inputPipe);
    alarm(0);
    return ok?0:1;
}
static void offlineTests(void) {
    assert(sideSeconds==4 && sideTakes==2);
    assert(!roomForTake(dictationBudget(0,1)));
    assert(roomForTake(dictationBudget(20,39)) && !roomForTake(dictationBudget(20,40)));
    assert(dictationBudget(20,45)==0 && roomForTake(4.25) && !roomForTake(4.24));
    CGEventSourceRef source=CGEventSourceCreate(kCGEventSourceStateHIDSystemState);
    assert(source);
    for (int mode=0;mode<=1;mode++) for (int pressed=0;pressed<=1;pressed++) {
        holdFn=mode;
        CGEventRef e=triggerEdge(source,pressed);
        assert(e && CGEventGetType(e)==kCGEventFlagsChanged);
        assert(CGEventGetIntegerValueField(e,kCGKeyboardEventKeycode)==(holdFn?kVK_Function:kVK_Option));
        assert(CGEventGetIntegerValueField(e,kCGEventSourceUserData)==0x4D495242);
        assert(!!(CGEventGetFlags(e)&kCGEventFlagMaskAlternate)==(pressed&&!holdFn));
        assert(!!(CGEventGetFlags(e)&NX_DEVICELALTKEYMASK)==(pressed&&!holdFn));
        assert(!!(CGEventGetFlags(e)&kCGEventFlagMaskSecondaryFn)==(pressed&&holdFn));
        CFRelease(e);
    }
    CFRelease(source);
    assert(matchFlags(@"小猫坐在窗边。",0)==7);
    assert(matchFlags(@"明天，去公园！",1)==7);
    assert(matchFlags(@"猫坐在窗边",0)==2 && matchFlags(@"小猫坐在窗",0)==1);
    assert(matchFlags(@"明早去公园",1)==3 && matchFlags(@"",1)==0);
    assert(canStart(YES,YES,DBIdle,0,NO));
    assert(!canStart(NO,YES,DBIdle,0,NO) && !canStart(YES,NO,DBIdle,1,NO));
    assert(!canStart(YES,YES,DBIdle,1,YES) && !canStart(YES,YES,DBTarget,1,NO));
    assert(!canStart(YES,YES,DBForeign,0,NO) && !canStart(YES,YES,DBUnknown,0,NO));
    DTurn t={.requested=YES,.upAt=5};
    assert(!needsClose(t,DBTarget,5.01) && !needsClose(t,DBIdle,5.1));
    assert(needsClose(t,DBTarget,5.1) && !needsClose(t,DBTarget,7));
    t.closing=YES;
    assert(!needsClose(t,DBTarget,5.2));
    puts("PASS phrase boundaries, punctuation, duplicate toggle, route/focus guards.");
}
int main(int argc,const char **argv) {
    @autoreleasepool {
        if (!geteuid()) return 2;
        setvbuf(stdout,NULL,_IOLBF,0);
        if (argc==2 && !strcmp(argv[1],"--test")) {
            offlineTests(); boundaryTests(); return [[MicLive new] test];
        }
        if (argc>1 && !strcmp(argv[argc-1],"--option")) { holdFn=NO; argc--; }
        printf("Trigger=%s\n",triggerName());
        BOOL sessionMode=argc==3 && !strcmp(argv[1],"--session");
        if (!sessionMode && argc!=1) return 2;
        if (sessionMode) {
            if (!mayPost() || !imePID() || !liveIdle(liveDevice()) || sideConflict()) {
                puts("Preflight rejected. Check app permission, IME, audio device and mapping."); return 1;
            }
            signal(SIGTERM,interrupt); signal(SIGINT,interrupt);
            holdMode=packetMode=YES;
            if (attachPipe(argv[2])) { puts("No live input."); return 1; }
        }
        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
        NS_VALID_UNTIL_END_OF_SCOPE id<NSApplicationDelegate> app=sessionMode?(id)[Dictation new]:(id)[CheckIME new];
        NSApp.delegate=app;
        [NSApp run];
    }
    return 0;
}
