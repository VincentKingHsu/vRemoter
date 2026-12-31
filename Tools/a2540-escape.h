// Monitor just the Escape key state during an explicit external trial.
// No keyboard event tap, shortcut registration or interception of input.
#ifndef A2540_ESCAPE_H
#define A2540_ESCAPE_H
static bool escapeDown(void) {
    return CGEventSourceKeyState(kCGEventSourceStateCombinedSessionState,53);
}

@interface TrialEscape : NSObject {
    dispatch_source_t timer;
    DragOutput *output;
    BOOL closed, latched, dragging;
    void (^notify)(TrialEscape *);
}
@property(atomic,readonly) BOOL tripped;
@property(atomic,readonly) BOOL releasedDrag;
- (instancetype)initWithOutput:(DragOutput *)out notify:(void (^)(TrialEscape *))handler;
- (void)start;
- (void)setDragging:(BOOL)held;
- (void)sample:(BOOL)pressed;
- (void)close;
@end
@implementation TrialEscape
- (instancetype)initWithOutput:(DragOutput *)out notify:(void (^)(TrialEscape *))handler {
    if (!(self=[super init])) return nil;
    output=out;
    notify=[handler copy];
    return self;
}
@synthesize releasedDrag=_releasedDrag;
- (BOOL)releasedDrag {
    @synchronized (self) { return _releasedDrag; }
}
- (BOOL)tripped {
    @synchronized (self) { return closed || latched; }
}
- (void)sample:(BOOL)pressed {
    if (!pressed) return;
    @synchronized (self) {
        if (closed || latched) return;
        latched=YES;
    }
    // Do this before waiting for AppKit or a slow target's AX reply.
    @synchronized (output) {
        @synchronized (self) { if (closed) return; }
        if ([output releaseFor:"background-escape"]) @synchronized (self) { _releasedDrag=YES; }
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self->notify) self->notify(self);
    });
}
// Reconfigure only on the main thread. While the synthetic button is
// owned use the original 4 ms deadline, independent of AppKit's run loop.
- (void)setDragging:(BOOL)held {
    if (!timer || closed || dragging==held) return;
    dragging=held;
    dispatch_source_set_timer(timer,DISPATCH_TIME_NOW,(held ? 4 : 10)*NSEC_PER_MSEC,
                              held ? NSEC_PER_MSEC/2 : NSEC_PER_MSEC);
}
- (void)start {
    if (timer || closed) return;
    timer=dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER,0,0,
        dispatch_queue_create("local.vremoter.A2540Test.escape",
            dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL,QOS_CLASS_USER_INTERACTIVE,0)));
    __weak TrialEscape *weakSelf=self;
    dragging=YES;
    [self setDragging:NO];
    dispatch_source_set_event_handler(timer,^{ [weakSelf sample:escapeDown()]; });
    dispatch_resume(timer);
}
- (void)close {
    @synchronized (self) { closed=YES; }
    notify=nil;
    if (timer) { dispatch_source_cancel(timer); timer=nil; }
}
@end
#endif
