// The drag is performed by the receiving application. Never move files via
// filesystem APIs or reposition another application's windows through AX.
static BOOL objectDestinationAllowed(Position p, NSPanel *panel) {
    NSPoint point=fromQuartz(CGPointMake(p.x,p.y));
    if (NSPointInRect(point,panel.frame)) return NO;
    for (NSScreen *screen in NSScreen.screens)
        if (NSPointInRect(point,NSInsetRect(screen.visibleFrame,2,2))) return YES;
    return NO;
}

@implementation Simulator (ObjectTesting)
#ifndef VR_DEV_MOUSE
- (void)openDragExamples {
    if (!desktop || trial.armed || !dragExamples.enabled) return;
    NSFileManager *files=NSFileManager.defaultManager;
    NSString *name=[@"A2540-Drag-" stringByAppendingString:NSUUID.UUID.UUIDString];
    NSURL *folder=[[NSURL fileURLWithPath:NSTemporaryDirectory()] URLByAppendingPathComponent:name];
    NSURL *target=[folder URLByAppendingPathComponent:@"02 放到这里"];
    NSURL *sample=[folder URLByAppendingPathComponent:@"01 拖动我.txt"];
    NSDictionary *mode=@{NSFilePosixPermissions:@0700};
    if (![files createDirectoryAtURL:folder withIntermediateDirectories:NO attributes:mode error:nil] ||
        ![files createDirectoryAtURL:target withIntermediateDirectories:NO attributes:mode error:nil] ||
        ![@"A2540 临时拖放样例\n" writeToURL:sample atomically:YES encoding:NSUTF8StringEncoding error:nil] ||
        ![NSWorkspace.sharedWorkspace openURL:folder]) {
        dragExamples.title=@"重试样例";
        puts("Object fixture failed to open.");
        return;
    }
    fixtureFile=sample;
    fixtureDestination=[target URLByAppendingPathComponent:sample.lastPathComponent];
    dragExamples.enabled=NO;
    puts("Object fixture opened: new temporary Finder folder, one file and one target.");
}

- (void)checkObjectResult {
    CGRect initial=sourceFrame;
    ObjectDrag finished=object;
    NSURL *file=fixtureFile, *destination=fixtureDestination;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,500*NSEC_PER_MSEC),dispatch_get_main_queue(),^{
        CGRect finalFrame;
        BOOL known=windowOwnerAtLayer(finished.window,0,&finalFrame)==finished.owner;
        BOOL moved=known && hypot(finalFrame.origin.x-initial.origin.x,finalFrame.origin.y-initial.origin.y)>2;
        BOOL diagonal=moved && fabs(finalFrame.origin.x-initial.origin.x)>2 &&
            fabs(finalFrame.origin.y-initial.origin.y)>2;
        NSFileManager *files=NSFileManager.defaultManager;
        BOOL transferred=file && destination && ![files fileExistsAtPath:file.path] &&
            [files fileExistsAtPath:destination.path];
        printf("Object check: sourceKnown=%d windowMoved=%d bothAxes=%d sampleMoved=%d\n",
               known,moved,diagonal,transferred);
        if (transferred && file==self->fixtureFile) self->fixtureFile=self->fixtureDestination=nil;
    });
}

#else
- (void)checkObjectResult {}
#endif
- (void)moveObjectFrom:(Position)cursor arrival:(double)arrival {
    BOOL begin=object.phase!=ObjectLive;
    Position delta;
    if (!desktop.armed || object.owner!=desktop.currentPID ||
        !objectStep(&object,&sim,cursor,arrival,&delta)) {
        [self yieldContact:"object-guard"];
        return;
    }
    if (object.phase!=ObjectLive) return;
    Position end={cursor.x+delta.x,cursor.y+delta.y};
    if (!objectDestinationAllowed(end,trialPanel) || !CGPreflightPostEventAccess() ||
        ![desktop front] || escape.tripped || escapeDown() || stopping ||
        NSProcessInfo.processInfo.systemUptime-arrival>.10) {
        [self yieldContact:"object-boundary"];
        return;
    }
    BOOL ok;
    if (begin) {
        // Verify the original window again just before down. During a real
        // drag the pointer may cross windows or be under a Finder drag image.
        CGPoint p=CGPointMake(cursor.x,cursor.y);
        if (!isRemoteTouch(device) || !AXIsProcessTrusted() ||
            !objectDestinationAllowed(cursor,trialPanel) || ![desktop contains:p] ||
            windowAtCursor(p)!=object.window ||
            windowOwnerAtLayer(object.window,0,&sourceFrame)!=object.owner) {
            [self yieldContact:"object-source"];
            return;
        }
        double limit=fmin(pointerDeadline(&pointer),object.first+dragLimit(&drag));
        ok=[dragOutput beginAt:cursor to:end until:limit check:^BOOL{
            return [self foreground] && self->object.phase==ObjectLive && !self->pointer.yieldUntilLift &&
                [self->desktop front] && windowAtCursor(p)==self->object.window &&
                sameCursor(cursor,desktopCursor()) && !competingInput() && !escapeDown() &&
                !self->escape.tripped && NSProcessInfo.processInfo.systemUptime-arrival<=.10;
        }];
        if (ok) {
            [escape setDragging:YES];
            drag.route=DragActive;
            trial.drags++;
            printf("Object drag #%u started, diagonal=%d.\n",++objectDrags,delta.x && delta.y);
        }
    } else ok=[dragOutput advanceTo:end];
    if (!ok) { [self yieldContact:"object-output"]; return; }
    if (delta.x || delta.y) {
        trial.steps++;
        previousDragPoint=cursor;
        lastDragMove=NSProcessInfo.processInfo.systemUptime;
        pointer.previous=end;
    }
}
@end
