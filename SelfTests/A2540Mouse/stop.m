// Exercise the embedded build. No physical listener or system mouse events.
#define VR_DEV_MOUSE 1
#include "../../Sources/A2540Mouse/A2540Mouse.m"
#include <assert.h>

static int downCount, upCount;
static void record(CGEventTapLocation location, CGEventRef event) {
    (void)location;
    if (CGEventGetType(event)==kCGEventLeftMouseDown) ++downCount;
    if (CGEventGetType(event)==kCGEventLeftMouseUp) ++upCount;
}
@implementation Simulator (EmbeddedChecks)
- (void)checkRelease:(int)path {
    assert(!pointer.enabled && !tap.enabled && !device && !remoteKeys && !self.window);
    desktop=[DesktopTrial new];
    trial=desktop;
    trial.armed=YES;
    pointerOn(&pointer,NSProcessInfo.processInfo.systemUptime,&sim);
    dragOutput=[[DragOutput alloc] initWithPost:record];
    escape=[[TrialEscape alloc] initWithOutput:dragOutput notify:^(TrialEscape *w){ (void)w; }];
    assert(([dragOutput beginAt:(Position){1,1} to:(Position){11,1}
                         until:NSProcessInfo.processInfo.systemUptime+2 check:^BOOL{ return YES; }]));
    assert(dragOutput.held);
    if (path==0) {
        [escape sample:YES];
        [escape sample:YES];
        assert(!dragOutput.held && escape.releasedDrag);
    }
    if (path==1) {
        [self syncDesktopPID:123];
        assert(!dragOutput.held);
    }
    if (path==3) {
        sim.down=true;
        drag.enabled=true;
        VRMouseSetSpeaking(YES);
        VRMouseSetSpeaking(YES);
        assert(!dragOutput.held && competingInput() && pointer.yieldUntilLift);
        assert(pointer.enabled && drag.route==DragCancelled);
        VRMouseSetSpeaking(NO);
        assert(!voiceHold && pointer.yieldUntilLift && !dragOutput.held);
    }
    if (path==4) {
        [self suspendForAuthorization];
        assert(!dragOutput.held && !trial.armed && !pointer.enabled && voiceStandby);
        VRMouseCancelPark();
        assert(!voiceStandby && !pointer.enabled && !trial.armed);
        assert(!VRMouseStartWithVoice());
    }
    [self pauseInput];
    assert(!device && !desktop && !pointer.enabled && !dragOutput.held);
    assert(escapedWhileHeld==(path==0));
}
@end

int main(void) {
    @autoreleasepool {
        [NSApplication sharedApplication];
        for (int i=0;i<5;++i) {
            viewer=[[Simulator alloc] initWithFrame:NSZeroRect];
            [viewer checkRelease:i];
            VRMouseStop();
            VRMouseStop();
            assert(!VRMouseRunning() && !VRMouseArmed() && downCount==i+1 && upCount==downCount);
        }
        puts("PASS: embedded default off, Escape, app switch, dictation hold, auth pause, stop and exactly one up per down");
    }
    return 0;
}
