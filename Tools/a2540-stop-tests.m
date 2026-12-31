// AppKit regression test. Neither opens hardware nor posts system events.
// xcrun clang -std=gnu11 -fobjc-arc -fblocks Tools/a2540-stop-tests.m \
//   -framework Cocoa -framework IOKit -framework CoreGraphics -framework Carbon -o "$dir/stop-tests"
#define main simulatorEntry
#include "a2540-simulator.m"
#undef main
#include <assert.h>

// Capture in process only. Never pass the fixture to CGEventPost.
static unsigned downs, ups, dragged;
static int64_t eventNumber;
static void recordDrag(CGEventTapLocation where, CGEventRef event) {
    assert(where == kCGHIDEventTap);
    assert(CGEventGetIntegerValueField(event,kCGEventSourceUserData) == dragTag);
    assert(CGEventGetIntegerValueField(event,kCGMouseEventButtonNumber) == kCGMouseButtonLeft);
    assert(CGEventGetIntegerValueField(event,kCGMouseEventClickState) == 1);
    assert(!CGEventGetFlags(event));
    int64_t number = CGEventGetIntegerValueField(event,kCGMouseEventNumber);
    switch (CGEventGetType(event)) {
        case kCGEventLeftMouseDown:
            assert(downs == ups);
            eventNumber = number;
            downs++;
            break;
        case kCGEventLeftMouseDragged:
            assert(downs == ups+1 && number == eventNumber);
            dragged++;
            break;
        case kCGEventLeftMouseUp:
            assert(downs == ups+1 && number == eventNumber);
            ups++;
            break;
        default: assert(0);
    }
}

static BOOL startTestDrag(DragOutput *out, BOOL allowed) {
    return [out beginAt:(Position){90,70} to:(Position){98,73}
                 until:NSProcessInfo.processInfo.systemUptime+2 check:^BOOL{ return allowed; }];
}

// Deliberately different from the foreground application. No AX reads.
@interface InactiveTrial : AppTrial
@end
@implementation InactiveTrial
- (BOOL)front { return NO; }
@end

static int shortcuts;
static void recordShortcut(pid_t pid,CGEventRef event) {
    assert(pid==123);
    assert(CGEventGetType(event)==(shortcuts%2 ? kCGEventKeyUp : kCGEventKeyDown));
    assert(CGEventGetFlags(event)==kCGEventFlagMaskCommand);
    assert(CGEventGetIntegerValueField(event,kCGKeyboardEventKeycode)==(shortcuts<2 ? 8 : 9));
    shortcuts++;
}

static int clickEvents;
static void recordClick(CGEventTapLocation where, CGEventRef event) {
    assert(where==kCGHIDEventTap && !CGEventGetFlags(event));
    assert(CGEventGetIntegerValueField(event,kCGEventSourceUserData)==clickTag);
    assert(CGEventGetType(event)==(clickEvents%2 ? kCGEventLeftMouseUp : kCGEventLeftMouseDown));
    assert(CGEventGetIntegerValueField(event,kCGMouseEventClickState)==1+clickEvents/2);
    clickEvents++;
}

static int rightEvents;
static void recordRight(CGEventTapLocation where, CGEventRef event) {
    assert(where==kCGHIDEventTap && !CGEventGetFlags(event));
    assert(CGEventGetIntegerValueField(event,kCGEventSourceUserData)==clickTag);
    assert(CGEventGetIntegerValueField(event,kCGMouseEventButtonNumber)==kCGMouseButtonRight);
    assert(CGEventGetType(event)==(rightEvents ? kCGEventRightMouseUp : kCGEventRightMouseDown));
    assert(CGEventGetIntegerValueField(event,kCGMouseEventClickState)==1);
    rightEvents++;
}

@implementation Simulator (StopChecks)
- (void)checkButtons {
    assert(!centerVerified && !centerEnabled && !checkingCenter && !tap.enabled);
    assert(!touchOption.state && hybridOption.state==NSControlStateValueOn);
    assert(![copyPicker.menu itemWithTag:centerCode] && ![pastePicker.menu itemWithTag:centerCode]);
    checkingCenter=YES;
    [self localReturn];
    assert(!checkingCenter && !centerVerified && !centerEnabled);
    Position pt={55,65};
    assert(!clickPair(pt,1,^BOOL{ return NO; },recordClick));
    assert(!clickPair(pt,3,^BOOL{ return YES; },recordClick));
    assert(clickPair(pt,1,^BOOL{ return YES; },recordClick));
    assert(clickPair(pt,2,^BOOL{ return YES; },recordClick));
    assert(clickEvents==4);
    assert(!mousePair(pt,1,true,^BOOL{ return NO; },recordRight));
    assert(!mousePair(pt,2,true,^BOOL{ return YES; },recordRight));
    assert(mousePair(pt,1,true,^BOOL{ return YES; },recordRight));
    assert(rightEvents==2 && clickEvents==4);
    puts("Right click passed: exactly one tagged pair, no left or right double.");
    puts("Center pairs passed: default settings, conflict, cancellation, paired 1 and 2.");
    assert(copyPicker.selectedTag==0x10086 && pastePicker.selectedTag==0xc0060);
    [pastePicker selectItemWithTag:0x10086];
    [self pickButton:pastePicker];
    assert(!copyPicker.selectedTag && pastePicker.selectedTag==0x10086);
    [pastePicker selectItemWithTag:0];
    [self startButtons];
    assert(!remoteKeys);
    BOOL (^yes)(void)=^BOOL{ return YES; };
    assert(!sendShortcut(HoldCopy,0,yes,recordShortcut));
    assert(!sendShortcut(HoldNone,123,yes,recordShortcut));
    assert(!sendShortcut(HoldPaste,123,^BOOL{ return NO; },recordShortcut));
    assert(!shortcuts && sendShortcut(HoldCopy,123,yes,recordShortcut));
    assert(shortcuts==2 && sendShortcut(HoldPaste,123,yes,recordShortcut));
    assert(shortcuts==4);
    puts("Shortcut tests passed: default keys, duplicate, disabled, paired and scoped events.");
}
- (void)checkWheelPreview {
    assert(!pointer.enabled && !wheel.enabled && !device && !atomic_load(&activeSource));
    for (int direction=-1; direction<=1; direction+=2) {
        for (int i=0; i<=90; i++) {
            double theta=direction*i*M_PI/45, t=i*.015+direction+2;
            ContactPrefix c={.state=4,.path=3,.x=.5+.25*cos(theta),.y=.5+.25*sin(theta)};
            [self consume:c count:1 time:t arrival:t];
        }
        double end=direction+3.365;
        [self consume:(ContactPrefix){0} count:0 time:end arrival:end];
        assert(wheelPreview.route==WheelActive && wheelPreview.direction==direction);
        assert((direction>0 ? wheelPreview.up : wheelPreview.down)>=16);
        assert(!(direction>0 ? wheelPreview.down : wheelPreview.up));
        assert(fabs(sim.lastTurn+direction*360)<3);
        assert(!wheel.enabled && !pointer.enabled && !requestedMoves && !postedClicks);
        assert(!postedUp && !postedDown && !dragOutput.held);
    }
    [self centerCursor];
    assert(!wheelPreview.enabled && !wheelPreview.up && !wheelPreview.down);
    puts("Wheel preview passed: two directions with all output off.");
}
- (void)checkTrialFocus {
    trial=[[InactiveTrial alloc] initWithKind:TrialSafari];
    trial.ready=YES;
    [self checkActiveApp];
    [self updateTrial];
    assert(trial && !trial.armed && !pointer.enabled && !paused);
    [self armTestDrag];
    trial.armed=YES;
    [self checkActiveApp];
    assert(paused && !pointer.enabled && !dragOutput.held && !trial && downs==ups);
}
- (void)checkNativeCancel {
    [self armTestDrag];
    nativeActive = YES;
    [self finishCrossOperation:NSDragOperationNone];
    assert(paused && !pointer.enabled && !dragOutput.held && !nativeActive && !drops);
    assert(downs==ups && !crossButton.enabled);
}
- (void)checkDesktopSwitch {
    assert(desktopButton!=stickButton && !desktopButton.enabled);
    desktop=[DesktopTrial new];
    trial=desktop;
    trial.ready=YES;
    assert(trial.stick && ![trial stickTarget]);
    [self armTestDrag];
    double now=NSProcessInfo.processInfo.systemUptime;
    pointer.started=now-120;
    pointer.idleDeadline=now+200;
    trial.armed=YES;
    holdChange(&hold,HoldPaste,1,now-1,true);
    centerChange(&center,1,now-.1,(Position){0},12,.5,true);
    hybrid.route=HybridCruise;
    desktop.currentPID=-1; // simulate a transition to a different foreground app
    object.phase=ObjectLive;
    desktop.menuUntil=now+12;
    [self checkActiveApp];
    assert(!object.phase && !desktop.menuUntil);
    assert(desktop.switches==1 && desktop.settleUntil>now && !dragOutput.held);
    assert(pointer.enabled && pointer.yieldUntilLift && drag.route==DragCancelled);
    assert(!hold.pending && !holdChange(&hold,HoldPaste,0,now,true));
    assert(hybrid.route==HybridRelative && !center.eligible && !center.previous);
    assert(trial.armed && !paused && ![trial stickTarget]);
    [self resignApp];
    assert(trial.armed && pointer.enabled);
    pointer.idleDeadline=now-1;
    [self updateTrial];
    assert(paused && !desktop && !trial && !pointer.enabled && !dragOutput.held);
    puts("Desktop switch passed: release drag, cancel paste, preserve session, disarm on idle.");
}
- (void)checkBackgroundEscape:(BOOL)stick {
    [self armTestDrag];
    trial=desktop ?: [[AppTrial alloc] initWithKind:TrialText];
    trial.stick=drag.stick.enabled=stick;
    drag.textSelection=true;
    if (stick) {
        assert(stickButton.tag==TrialText && stickButton!=appButtons[TrialText]);
        holdChange(&hold,HoldCopy,1,1,true);
        drag.stick.direction=StickRight;
        assert(([dragOutput advanceTo:(Position){120,73}]));
    }
    trial.armed=YES;
    trial.ready=YES;
    escapeVerified=YES;
    escape=[[TrialEscape alloc] initWithOutput:dragOutput notify:nil];
    TrialEscape *watch=escape;
    dispatch_semaphore_t done=dispatch_semaphore_create(0);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED,0), ^{
        [watch sample:NO];
        [watch sample:YES];
        [watch sample:YES];
        dispatch_semaphore_signal(done);
    });
    // Even when the main thread is waiting, the original drag must release.
    assert(!dispatch_semaphore_wait(done,dispatch_time(DISPATCH_TIME_NOW,NSEC_PER_SEC)));
    assert(watch.tripped && !dragOutput.held && ups==downs);
    assert((![dragOutput advanceTo:(Position){122,73}]));
    [self stopPointer];
    assert(paused && !pointer.enabled && !trial && !escape);
    assert(!drag.stick.enabled && !stickButton.enabled);
    assert(!hold.pending && !hold.pressed && !remoteKeys);
    assert(startTestDrag(dragOutput,YES));
    [watch sample:YES];  // old trial cannot release a newer contact
    assert(dragOutput.held);
    assert([dragOutput releaseFor:"test-end"]);
}
- (void)checkDesktopEscape {
    desktop=[DesktopTrial new];
    CGRect frame=CGRectMake(100,200,720,450);
    assert(freeDragRegion(YES,frame,CGPointMake(370,440)));
    assert(freeDragRegion(NO,frame,CGPointMake(370,220)));
    assert(!freeDragRegion(NO,frame,CGPointMake(120,220)));
    assert(!freeDragRegion(NO,frame,CGPointMake(350,320)));
    assert(!freeDragRegion(YES,frame,CGPointMake(0,90)));
    object.phase=ObjectTracking;
    [self yieldContact:"local-mouse"];
    assert(!object.phase && !dragOutput.held);
    object.phase=ObjectLive;
    center.down=center.eligible=YES;
    hybrid.route=HybridCruise;
    [self checkBackgroundEscape:YES];
    assert(!object.phase);
    assert(!center.down && !center.eligible && hybrid.route==HybridRelative);
    assert(!desktop && !hold.pending && !dragOutput.held && !pointer.enabled);
    puts("Desktop Escape passed: release while main thread is busy.");
}
- (void)armTestDrag {
    dragOutput = [[DragOutput alloc] initWithPost:recordDrag];
    pointerOn(&pointer,1,&sim);
    touchSimulation(&sim,(Sample){.5,.5,1},1);
    drag = (DragGate){.enabled=true,.route=DragActive};
    assert(startTestDrag(dragOutput,YES));
}
- (void)checkStop:(int)index {
    [self armTestDrag];
    switch (index) {
        case 0: [self windowDidResignKey:[NSNotification notificationWithName:
                    NSWindowDidResignKeyNotification object:self.window]]; break;
        case 1: [self disconnect]; break;
        case 2: [self stopDrag]; break;
        case 3: [self yieldContact:"physical-input"]; break;
        case 4: [self consume:(ContactPrefix){0} count:0 time:1.2 arrival:1.2]; break;
        case 5: [self consume:(ContactPrefix){0} count:2 time:1.2 arrival:1.2]; break;
        case 6: [self consume:(ContactPrefix){.state=2} count:1 time:1.2 arrival:1.2]; break;
        case 7: pointerOff(&pointer); [self stopPointer]; break;
        case 8: [self centerCursor]; break;
    }
    assert(!dragOutput.held && downs==ups);
    [self stopPointer];
    assert(![dragOutput releaseFor:"duplicate"]);
}
- (void)checkEscape:(BOOL)armed {
    assert(!device && !atomic_load(&activeSource));
    if (armed) {
        [self armTestDrag];
        armTaps(&tap,1);
        tap.candidate = true;
        wheel = (WheelGate){.enabled = true, .route = WheelActive, .angle = 100};
    }
    [self refreshSwitch];
    [self.window makeFirstResponder:sliders[0]];
    NSEvent *key = [NSEvent keyEventWithType:NSEventTypeKeyDown location:NSZeroPoint
        modifierFlags:0 timestamp:1 windowNumber:self.window.windowNumber context:nil
        characters:@"\033" charactersIgnoringModifiers:@"\033" isARepeat:NO keyCode:53];
    // Direct method call on our offscreen window, including repeated Esc.
    [self.window sendEvent:key];
    [self.window sendEvent:key];
    assert(paused && !pointer.enabled && !pointerButton.enabled);
    assert(!tap.enabled && !tap.candidate && !tapButton.enabled && !postedClicks);
    assert(!wheel.enabled && wheel.route == WheelIdle && !wheelButton.enabled);
    assert(!drag.enabled && !dragButton.enabled && !dragOutput.held && downs==ups);
    assert(!postedUp && !postedDown);
    assert([connectButton.title isEqualToString:@"恢复预览"]);
    unsigned prior = received;
    [self consume:(ContactPrefix){.state=4,.x=.5,.y=.4} count:1 time:1 arrival:1];
    assert(received == prior && !requestedMoves);
}
@end

int main(void) {
    @autoreleasepool {
        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyProhibited];
        NSPoint tilePoint = NSMakePoint(315,252), target = NSMakePoint(370,252);
        assert(crossPathAllowed(tilePoint,target,YES,YES));
        assert(!crossPathAllowed(tilePoint,target,YES,NO));
        assert(!crossPathAllowed(target,tilePoint,YES,YES));
        assert(!crossPathAllowed(tilePoint,NSMakePoint(900,252),NO,YES));
        assert(!crossPathAllowed(NSMakePoint(30,20),tilePoint,NO,YES));
        assert(crossPathAllowed(target,tilePoint,NO,NO));
        TilePromise *promise = [TilePromise new];
        NSPasteboardItem *item = [NSPasteboardItem new];
        [promise pasteboard:nil item:item provideDataForType:dropType];
        assert(!acceptsTile(nil,[item stringForType:dropType],@"marker"));
        promise.value = @"marker";
        [promise pasteboard:nil item:item provideDataForType:dropType];
        assert(acceptsTile(nil,[item stringForType:dropType],@"marker"));
        assert(!acceptsTile(promise,@"marker",@"marker"));
        assert(!acceptsTile(nil,@"marker",@"other"));
        puts("Cross-app checks passed: source bounds, destination lane and private marker.");
        for (int line=-1;line<=1;line+=2) {
            CGEventRef event = createWheelLine(line,(Position){50,60});
            assert(event && CGEventGetType(event) == kCGEventScrollWheel);
            assert(CGEventGetIntegerValueField(event,kCGScrollWheelEventDeltaAxis1) == line);
            assert(!CGEventGetIntegerValueField(event,kCGScrollWheelEventDeltaAxis2));
            assert(!CGEventGetIntegerValueField(event,kCGScrollWheelEventDeltaAxis3));
            assert(CGEventGetIntegerValueField(event,kCGEventSourceUserData) == wheelTag);
            CFRelease(event);
        }
        NSRect frame = NSMakeRect(0,0,viewWidth,viewHeight);
        TestWindow *window = [[TestWindow alloc] initWithContentRect:frame
            styleMask:NSWindowStyleMaskTitled backing:NSBackingStoreBuffered defer:NO];
        viewer = [[Simulator alloc] initWithFrame:frame];
        window.contentView = viewer;
        [viewer checkButtons];
        [viewer checkWheelPreview];
        for (int armed=0;armed<=1;armed++) {
            viewer = [[Simulator alloc] initWithFrame:frame];
            window.contentView = viewer;
            [viewer checkEscape:armed];
        }
        for (int i=0;i<9;i++) {
            viewer = [[Simulator alloc] initWithFrame:frame];
            window.contentView = viewer;
            [viewer checkStop:i];
        }
        DragOutput *out = [[DragOutput alloc] initWithPost:recordDrag];
        assert(!startTestDrag(out,NO) && !out.held && downs==10);
        assert(startTestDrag(out,YES) && !startTestDrag(out,YES));
        assert(([out advanceTo:(Position){100,75}]));
        // Block the main thread beyond the stale-frame deadline.
        [NSThread sleepForTimeInterval:.55];
        assert((!out.held && ![out advanceTo:(Position){110,84}]));
        assert(![out releaseFor:"after-watchdog"] && downs==11 && ups==11 && dragged==12);
        viewer = [[Simulator alloc] initWithFrame:frame];
        window.contentView = viewer;
        [viewer checkNativeCancel];
        assert(downs==12 && ups==12);
        viewer=[[Simulator alloc] initWithFrame:frame];
        window.contentView=viewer;
        [viewer checkBackgroundEscape:NO];
        assert(downs==14 && ups==14);
        viewer=[[Simulator alloc] initWithFrame:frame];
        window.contentView=viewer;
        [viewer checkTrialFocus];
        assert(downs==15 && ups==15);
        viewer=[[Simulator alloc] initWithFrame:frame];
        window.contentView=viewer;
        [viewer checkBackgroundEscape:YES];
        assert(downs==17 && ups==17);
        viewer=[[Simulator alloc] initWithFrame:frame];
        window.contentView=viewer;
        [viewer checkDesktopSwitch];
        assert(downs==18 && ups==18);
        viewer=[[Simulator alloc] initWithFrame:frame];
        window.contentView=viewer;
        [viewer checkDesktopEscape];
        assert(downs==20 && ups==20);
        CGRect area=CGRectMake(-1000,50,880,600);
        for (int k=TrialFinder;k<=TrialText;k++) {
            CGRect safe=trialBody(k,area);
            CGPoint p=CGPointMake(-500,380);
            assert(withinTrial(safe,p,71,71));
            assert(!withinTrial(safe,p,71,72));
            assert(!withinTrial(safe,CGPointMake(-500,67),71,71));
            assert(!withinTrial(safe,CGPointMake(-995,302),71,71));
            assert(!withinTrial(safe,CGPointMake(-300,655),71,71));
            assert(!withinTrial(safe,CGPointMake(NAN,300),71,71));
            assert(CGRectIsEmpty(trialBody(k,CGRectMake(0,0,125,85))));
        }
        puts("Background stop and scoped window geometry passed.");
        puts("Passed: repeated Esc, late frames, all stop paths, watchdog and paired drag events.");
    }
    return 0;
}
