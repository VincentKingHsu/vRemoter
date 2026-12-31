// Quartz output for the standalone simulator. The pending up is the sole
// ownership token. The main thread and the watchdog take the same lock.
#ifndef A2540_DRAG_OUTPUT_H
#define A2540_DRAG_OUTPUT_H

#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#include "a2540-drag.h"

static const int64_t dragTag = 0x4132353430445247LL;
typedef void (*DragPost)(CGEventTapLocation, CGEventRef);

@interface DragOutput : NSObject {
    CGEventRef pendingUp, movement;
    DragPost post;
    Position lastPoint;
    double deadline, limit;
    unsigned generation;
}
- (instancetype)initWithPost:(DragPost)send;
- (BOOL)beginAt:(Position)start to:(Position)end until:(double)expiry
          check:(BOOL (^)(void))valid;
- (BOOL)advanceTo:(Position)end;
- (BOOL)releaseFor:(const char *)reason;
- (BOOL)held;
@end

@implementation DragOutput
- (instancetype)initWithPost:(DragPost)send {
    if (!(self = [super init])) return nil;
    post = send;
    return self;
}
- (BOOL)held {
    @synchronized (self) { return pendingUp != NULL; }
}

- (void)send:(CGEventRef)event to:(Position)end {
    CGEventSetLocation(event,CGPointMake(end.x,end.y));
    CGEventSetTimestamp(event,(CGEventTimestamp)(NSProcessInfo.processInfo.systemUptime * 1e9));
    CGEventSetIntegerValueField(event,kCGMouseEventDeltaX,llround(end.x-lastPoint.x));
    CGEventSetIntegerValueField(event,kCGMouseEventDeltaY,llround(end.y-lastPoint.y));
    post(kCGHIDEventTap,event);
    lastPoint = end;
}

// No focus, permission, connection, or button-state check on this path.
// A timeout must also work if AppKit is busy or touch callbacks have ceased.
- (BOOL)releaseFor:(const char *)reason {
    @synchronized (self) {
        if (!pendingUp) return NO;
        CGEventRef up = pendingUp;
        pendingUp = NULL;
        Position here = desktopCursor();
        if (!isfinite(here.x) || !isfinite(here.y)) here = lastPoint;
        [self send:up to:here];
        CFRelease(up);
        CFRelease(movement);
        movement = NULL;
        printf("Drag UP #%u: %s\n",generation,reason);
        return YES;
    }
}

- (void)checkDeadline:(unsigned)token {
    @synchronized (self) {
        if (!pendingUp || token != generation) return;
        double left = deadline - NSProcessInfo.processInfo.systemUptime;
        if (left <= 0 || stopping) {
            [self releaseFor:"watchdog"];
            return;
        }
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,(int64_t)(left * NSEC_PER_SEC)),
                       dispatch_get_global_queue(QOS_CLASS_USER_INITIATED,0), ^{
            [self checkDeadline:token];
        });
    }
}

- (BOOL)beginAt:(Position)start to:(Position)end until:(double)expiry
          check:(BOOL (^)(void))valid {
    @synchronized (self) {
        if (pendingUp || !post || hypot(end.x-start.x,end.y-start.y) < 6) return NO;
        CGEventSourceRef source = CGEventSourceCreate(kCGEventSourceStatePrivate);
        if (!source) return NO;
        CGEventSourceSetUserData(source,dragTag);
        CGEventSourceSetLocalEventsSuppressionInterval(source,0);
        CGEventSourceSetLocalEventsFilterDuringSuppressionState(source,
            kCGEventFilterMaskPermitAllEvents,kCGEventSuppressionStateSuppressionInterval);
        CGEventSourceSetLocalEventsFilterDuringSuppressionState(source,
            kCGEventFilterMaskPermitAllEvents,kCGEventSuppressionStateRemoteMouseDrag);
        // Allocate all three before pressing. No allocation is needed to
        // create an up if a later packet is lost.
        CGEventType types[] = {kCGEventLeftMouseDown,kCGEventLeftMouseDragged,kCGEventLeftMouseUp};
        CGEventRef events[3] = {0};
        for (int i=0; i<3; i++) {
            events[i] = CGEventCreateMouseEvent(source,types[i],CGPointMake(start.x,start.y),
                                                kCGMouseButtonLeft);
            if (!events[i]) break;
            CGEventSetFlags(events[i],0);
            CGEventSetIntegerValueField(events[i],kCGMouseEventClickState,1);
            CGEventSetIntegerValueField(events[i],kCGMouseEventNumber,generation+1);
        }
        CFRelease(source);
        if (!events[2] || !valid() || stopping || NSProcessInfo.processInfo.systemUptime >= expiry) {
            for (int i=0; i<3; i++) if (events[i]) CFRelease(events[i]);
            return NO;
        }
        movement = events[1];
        pendingUp = events[2];
        lastPoint = start;
        limit = expiry;
        deadline = fmin(limit,NSProcessInfo.processInfo.systemUptime+.30);
        [self send:events[0] to:start];
        CFRelease(events[0]);
        [self send:movement to:end];
        [self checkDeadline:++generation];
        printf("Drag DOWN #%u + first movement\n",generation);
        return pendingUp != NULL;
    }
}

- (BOOL)advanceTo:(Position)end {
    @synchronized (self) {
        if (!pendingUp) return NO; // A timed-out drag cannot restart.
        double now = NSProcessInfo.processInfo.systemUptime;
        if (now >= deadline || stopping) {
            [self releaseFor:"expired"];
            return NO;
        }
        deadline = fmin(limit,now+.30);
        if (!sameCursor(lastPoint,end)) [self send:movement to:end];
        return YES;
    }
}
@end
#endif
