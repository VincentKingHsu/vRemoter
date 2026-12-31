// Shared AppKit touch and Quartz output runtime. Exactly one owner per process.
// The developer build excludes the standalone canvas and sample windows.
#import <Cocoa/Cocoa.h>
#import <CoreGraphics/CoreGraphics.h>
#include <signal.h>
#include <stdatomic.h>
#include <string.h>
#include "a2540-device.h"
#include "a2540-wheel.h"
#include "a2540-drop.h"
#include "a2540-app-trial.h"
#include "a2540-desktop.h"
#include "a2540-buttons.h"
#include "a2540-center.h"
#include "a2540-hybrid.h"
#include "a2540-object-drag.h"
#include <time.h>

enum { viewWidth = 972, viewHeight = 696 };
static const NSRect testArea = {{24,74},{boardWidth,boardHeight}};
static const int64_t clickTag = 0x4132353430544150LL;
static const int64_t wheelTag = 0x4132353430534352LL;
static const int ink = 0xEBF3FA, muted = 0x9AAFC3, mint = 0x64E2C4;
static const int blue = 0x80BEFF, gold = 0xF4BC76, panel = 0x192530;

static NSColor *color(int c) {
    return [NSColor colorWithSRGBRed:(c >> 16) / 255. green:((c >> 8) & 255) / 255.
                               blue:(c & 255) / 255. alpha:1];
}
#ifndef VR_DEV_MOUSE
static void box(NSRect r, CGFloat radius, int fill) {
    [color(fill) setFill];
    [[NSBezierPath bezierPathWithRoundedRect:r xRadius:radius yRadius:radius] fill];
}
static void dot(CGFloat x, CGFloat y, CGFloat r, int fill) {
    [color(fill) setFill];
    [[NSBezierPath bezierPathWithOvalInRect:NSMakeRect(x-r,y-r,2*r,2*r)] fill];
}
static void segment(double x, double y, double xx, double yy, int c, double width) {
    NSBezierPath *p = [NSBezierPath bezierPath];
    [p moveToPoint:NSMakePoint(x,y)];
    [p lineToPoint:NSMakePoint(xx,yy)];
    p.lineWidth = width;
    [color(c) setStroke];
    [p stroke];
}
static void label(NSString *s, double x, double y, double size, int c, NSFontWeight weight) {
    [s drawAtPoint:NSMakePoint(x,y) withAttributes:@{
        NSFontAttributeName: [NSFont systemFontOfSize:size weight:weight],
        NSForegroundColorAttributeName: color(c)
    }];
}
static void number(NSString *s, double x, double y, double size, int c, BOOL alignRight) {
    NSDictionary *style = @{
        NSFontAttributeName: [NSFont monospacedDigitSystemFontOfSize:size weight:NSFontWeightMedium],
        NSForegroundColorAttributeName: color(c)
    };
    if (alignRight) x -= [s sizeWithAttributes:style].width;
    [s drawAtPoint:NSMakePoint(x,y) withAttributes:style];
}
static void cursorAt(NSPoint tip) {
    // The arrow is a filled shape inside our drawing area.
    NSBezierPath *p = [NSBezierPath bezierPath];
    [p moveToPoint:tip];
    const NSPoint offsets[] = {{2,23},{8,17},{13,26},{18,23},{13,14},{22,13}};
    double sx = tip.x > 614 ? -1 : 1, sy = tip.y > 400 ? -1 : 1;
    for (unsigned i=0; i<sizeof offsets / sizeof offsets[0]; i++)
        [p lineToPoint:NSMakePoint(tip.x + sx*offsets[i].x,tip.y + sy*offsets[i].y)];
    [p closePath];
    p.lineJoinStyle = NSLineJoinStyleRound;
    p.lineWidth = 4;
    [color(0x091921) setStroke];
    [p stroke];
    [color(ink) setFill];
    [p fill];
}
static void plot(const Simulation *s, BOOL pad, double x, double y, double scale) {
    if (!s->count) return;
    NSBezierPath *p = [NSBezierPath bezierPath];
    NSPoint pt = NSZeroPoint;
    int tint = pad ? gold : mint;
    for (unsigned i = 0; i < s->count; i++) {
        pt = pad ? NSMakePoint(x + scale*s->raw[i].x, y + scale*(1-s->raw[i].y))
                 : NSMakePoint(x + s->path[i].x, y + boardHeight - s->path[i].y);
        if (i == 0) {
            [p moveToPoint:pt];
            dot(pt.x, pt.y, pad ? 2.6 : 4, tint);
        } else {
            [p lineToPoint:pt];
        }
    }
    p.lineWidth = pad ? 1.8 : 2.6;
    p.lineJoinStyle = NSLineJoinStyleRound;
    p.lineCapStyle = NSLineCapStyleRound;
    [color(tint) setStroke];
    [p stroke];
    if (pad) dot(pt.x, pt.y, s->down ? 5 : 3.5, ink);
}
static void metric(double x, NSString *name, NSString *value, int accent) {
    box(NSMakeRect(x, 446, 196, 88), 14, panel);
    dot(x + 19, 469, 3, accent);
    label(name, x + 30, 460, 13, muted, NSFontWeightMedium);
    number(value, x + 16, 485, 24, accent, NO);
}

#endif
static volatile sig_atomic_t stopping;
#ifndef VR_DEV_MOUSE
static void stopOnSignal(int sig) { (void)sig; stopping = 1; }
#endif
static void onFrame(Device, const void *, size_t, double, size_t, void *);
static atomic_uintptr_t activeSource;
static atomic_uintptr_t session;

// Snapshot only. Coordinates remain in memory and never go into the log.
static Position desktopCursor(void) {
    CGEventRef snapshot = CGEventCreate(NULL);
    if (!snapshot) return (Position){NAN, NAN};
    CGPoint p = CGEventGetLocation(snapshot);
    CFRelease(snapshot);
    return (Position){p.x, p.y};
}

#include "a2540-drag-output.h"
#include "a2540-escape.h"

static BOOL modifiersHeld(void) {
    NSEventModifierFlags mods = NSEventModifierFlagCommand | NSEventModifierFlagControl |
                                NSEventModifierFlagShift | NSEventModifierFlagOption;
    return (NSEvent.modifierFlags & mods) != 0;
}

#ifdef VR_DEV_MOUSE
static BOOL voiceHold;
static BOOL voiceMouseIdleStop;
#endif
static BOOL competingInput(void) {
#ifdef VR_DEV_MOUSE
    if (voiceHold) return YES;
#endif
    return NSEvent.pressedMouseButtons || modifiersHeld();
}

// Build a complete pair first. Never keep a synthetic button held between
// callbacks, never suppress physical input, and never retry an unconfirmed click.
static bool mousePair(Position pos, int count, bool right, BOOL (^allowed)(void),
                      void (*postEvent)(CGEventTapLocation,CGEventRef)) {
    if ((count!=1 && (right || count!=2)) || !postEvent || !allowed) return false;
    CGEventSourceRef source = CGEventSourceCreate(kCGEventSourceStatePrivate);
    if (!source) return false;
    CGEventSourceSetLocalEventsSuppressionInterval(source, 0);
    CGEventSourceSetUserData(source, clickTag);
    CGPoint point = CGPointMake(pos.x, pos.y);
    CGMouseButton button=right ? kCGMouseButtonRight : kCGMouseButtonLeft;
    CGEventRef down = CGEventCreateMouseEvent(source,right ? kCGEventRightMouseDown : kCGEventLeftMouseDown,point,button);
    CGEventRef up = CGEventCreateMouseEvent(source,right ? kCGEventRightMouseUp : kCGEventLeftMouseUp,point,button);
    bool post = down && up && allowed();
    if (post) {
        CGEventSetIntegerValueField(down,kCGMouseEventClickState,count);
        CGEventSetIntegerValueField(up,kCGMouseEventClickState,count);
        CGEventSetFlags(down,0);
        CGEventSetFlags(up,0);
        postEvent(kCGHIDEventTap,down);
        postEvent(kCGHIDEventTap,up);
    }
    if (down) CFRelease(down);
    if (up) CFRelease(up);
    CFRelease(source);
    return post;
}

static bool clickPair(Position pos, int count, BOOL (^allowed)(void),
                      void (*postEvent)(CGEventTapLocation,CGEventRef)) {
    return mousePair(pos,count,false,allowed,postEvent);
}

static bool postClick(Position pos, TrialEscape *escape, int count) {
    BOOL (^check)(void)=^BOOL{
        return !stopping && !competingInput() && sameCursor(pos,desktopCursor()) &&
            !escape.tripped && !escapeDown();
    };
    return count==CenterRight ? mousePair(pos,1,true,check,CGEventPost) :
        clickPair(pos,count,check,CGEventPost);
}

// A single vertical detent. No synthetic momentum, deferred events or drag.
static CGEventRef createWheelLine(int line, Position pos) {
    if (line != 1 && line != -1) return NULL;
    CGEventSourceRef source = CGEventSourceCreate(kCGEventSourceStatePrivate);
    if (!source) return NULL;
    CGEventSourceSetLocalEventsSuppressionInterval(source,0);
    CGEventSourceSetUserData(source,wheelTag);
    CGEventRef event = CGEventCreateScrollWheelEvent2(source,kCGScrollEventUnitLine,1,line,0,0);
    if (event) {
        CGEventSetFlags(event,0);
        CGEventSetLocation(event,CGPointMake(pos.x,pos.y));
    }
    CFRelease(source);
    return event;
}

// Promise the marker only on a valid finger lift. A watchdog up, physical
// takeover or Esc must release the mouse without authorizing a drop.
@interface TilePromise : NSObject <NSPasteboardItemDataProvider>
@property(atomic,copy) NSString *value;
@end
@implementation TilePromise
- (void)pasteboard:(NSPasteboard *)board item:(NSPasteboardItem *)item
        provideDataForType:(NSPasteboardType)type {
    (void)board;
    if ([type isEqualToString:dropType]) [item setString:self.value ?: @"" forType:type];
}
@end

@interface Simulator : NSView
#ifndef VR_DEV_MOUSE
    <NSWindowDelegate, NSDraggingSource>
#endif
{
#ifdef VR_DEV_MOUSE
    BOOL routedKeys, wantCenter, wantShortcuts, otherKeyHeld;
    BOOL escaped, escapedWhileHeld;
    unsigned dragCount, copyCount, pasteCount, stampSwitch;
    pid_t stampOwner;
    BOOL shortRelease;
#endif
    Simulation sim;
    PointerTest pointer;
    TapGate tap;
    WheelGate wheel, wheelPreview;
    DragGate drag;
    DragOutput *dragOutput;
    NSButton *dragButton;
    NSButton *crossButton;
    NSButton *appButtons[3], *trialArm, *stickButton;
    NSButton *desktopButton, *examples, *dragExamples;
    DesktopTrial *desktop;
    ObjectDrag object;
    CGRect sourceFrame;
    NSURL *fixtureFile, *fixtureDestination;
    unsigned rightClicks, objectDrags, canvasFrame;
    double nextCanvasUpdate;
    clock_t cpuStart;
    NSPopUpButton *copyPicker, *pastePicker;
    RemoteButtons *remoteKeys;
    NSButton *probeButton, *hybridOption, *touchOption;
    CenterPress center;
    BOOL checkingCenter, centerVerified, centerEnabled;
    NSString *centerStatus;
    double probeDeadline, probeQuiet;
    unsigned centerClicks, doubleClicks, receivedDoubles;
    HybridMotion hybrid;
    unsigned cruises;
    double cruiseTravel;
    ButtonHold hold;
    double blockTouchUntil, keyNoticeUntil;
    NSString *keyNotice;
    NSInteger copyGeneration;
    BOOL checkCopy;
    AppTrial *trial;
    TrialEscape *escape;
    NSPanel *trialPanel;
    NSTextField *trialInfo;
    id localInputWatch, trialActivity;
    BOOL escapeVerified;
#ifdef VR_DEV_MOUSE
    BOOL voiceStandby, jointStart, jointSession;
    double voiceParkedAt;
#endif
    NSTask *receiver;
    NSString *marker;
    TilePromise *promise;
    BOOL nativeActive, cleanLift;
    NSString *dragStatus;
    NSRect tile;
    NSPoint grabOffset;
    BOOL receivedPress, grabbed, movedTile;
    unsigned dragDowns, dragMoves, dragUps, drops;
    Position previousDragPoint;
    double lastDragMove;
    NSButton *wheelButton;
    unsigned postedUp, postedDown, receivedUp, receivedDown;
    unsigned movesAtStart, clicksAtStart;
    NSString *wheelStatus;
    NSButton *tapButton, *areaOnly;
    NSString *tapStatus;
    unsigned postedClicks, confirmedClicks;
    BOOL taggedDown;
    double lastCheck;
    NSButton *pointerButton, *resetButton;
    unsigned requestedMoves, observedMoves;
    double observedDistance;
    NSSlider *sliders[3];
    NSButton *connectButton;
    NSString *status;
    Device device;
    BOOL demo, paused;
    unsigned received, completed;
    double lastInput, contactArrival;
}
- (void)connect;
- (void)disconnect;
- (void)stopPointer;
- (void)yieldContact:(const char *)reason;
- (void)pauseInput;
#ifndef VR_DEV_MOUSE
- (void)demonstrate;
#endif
- (void)consume:(ContactPrefix)contact count:(size_t)n time:(double)t arrival:(double)arrival;
- (void)tick;
@end

#ifdef VR_DEV_MOUSE
@interface Simulator (VoiceParking)
- (void)suspendForAuthorization;
@end
#endif

@interface Simulator (CenterTesting)
- (void)detectCenter;
- (void)checkCenterStatus;
- (void)failCenter:(NSString *)reason;
- (void)onCenter:(int)value age:(double)age;
- (void)localReturn;
@end

@interface Simulator (AppTesting)
- (void)openTrial:(NSButton *)sender;
- (void)endTrial;
- (void)updateTrial;
- (void)refreshTrialState;
- (void)resignApp;
- (void)checkActiveApp;
- (void)startButtons;
- (void)syncDesktop;
- (void)syncDesktopPID:(pid_t)pid;
@end

@interface Simulator (ObjectTesting)
#ifndef VR_DEV_MOUSE
- (void)openDragExamples;
#endif
- (void)moveObjectFrom:(Position)cursor arrival:(double)arrival;
- (void)checkObjectResult;
@end

#ifndef VR_DEV_MOUSE
// The emergency stop belongs only to our window. Handle physical Escape
// before a focused slider/button can consume it. Never bind Esc to a toggle.
@interface TestWindow : NSWindow
@end
@implementation TestWindow
- (void)cancelOperation:(id)sender {
    (void)sender;
    [(Simulator *)self.contentView pauseInput];
}
- (void)sendEvent:(NSEvent *)event {
    if (event.type==NSEventTypeKeyDown && (event.keyCode==36 || event.keyCode==76))
        [(Simulator *)self.contentView localReturn];
    if (event.type == NSEventTypeKeyDown && event.keyCode == 53) {
        [self cancelOperation:self];
        return;
    }
    // Only observe events routed to this window. Pass local input through.
    switch (event.type) {
        case NSEventTypeLeftMouseDown: case NSEventTypeLeftMouseDragged: case NSEventTypeLeftMouseUp:
        case NSEventTypeRightMouseDown: case NSEventTypeOtherMouseDown: case NSEventTypeScrollWheel: {
            CGEventRef cg = event.CGEvent;
            int64_t tag = cg ? CGEventGetIntegerValueField(cg,kCGEventSourceUserData) : 0;
            if (tag != dragTag && tag != clickTag && tag != wheelTag)
                [(Simulator *)self.contentView yieldContact:"physical-input"];
            break;
        }
        case NSEventTypeFlagsChanged:
            if (modifiersHeld()) [(Simulator *)self.contentView yieldContact:"modifier"];
            break;
        default: break;
    }
    [super sendEvent:event];
}
@end

#endif
static Simulator *viewer;
@implementation Simulator
#ifndef VR_DEV_MOUSE
- (BOOL)isFlipped { return YES; }
- (BOOL)isOpaque { return YES; }

- (NSButton *)button:(NSString *)title at:(NSRect)frame action:(SEL)action {
    NSButton *b = [NSButton buttonWithTitle:title target:self action:action];
    b.frame = frame;
    b.font = [NSFont systemFontOfSize:13 weight:NSFontWeightMedium];
    [self addSubview:b];
    return b;
}

- (void)pickButton:(NSPopUpButton *)sender {
    NSPopUpButton *other=sender==copyPicker ? pastePicker : copyPicker;
    if (sender.selectedTag && sender.selectedTag==other.selectedTag)
        [other selectItemWithTag:0];
}

- (instancetype)initWithFrame:(NSRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    self.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
    sim = newSimulation();
    status = @"未连接";
    pointerButton = [self button:@"开启真实光标" at:NSMakeRect(375, 17, 175, 38)
                           action:@selector(togglePointer)];
    pointerButton.enabled = NO;
    connectButton = [self button:@"重新连接" at:NSMakeRect(854, 19, 98, 34) action:@selector(connect)];
    [self button:@"预览居中" at:NSMakeRect(749, 19, 99, 34) action:@selector(centerCursor)];
    resetButton = [self button:@"恢复默认" at:NSMakeRect(845, 267, 91, 32) action:@selector(defaultTuning)];
    tapButton = [self button:@"开启轻点单击" at:NSMakeRect(28,548,144,36) action:@selector(toggleTaps)];
    tapButton.enabled = NO;
    wheelButton = [self button:@"开启外圈滚动" at:NSMakeRect(177,548,144,36) action:@selector(toggleWheel)];
    wheelButton.enabled = NO;
    dragOutput = [[DragOutput alloc] initWithPost:CGEventPost];
    dragButton = [self button:@"开启拖拽" at:NSMakeRect(326,548,111,36) action:@selector(toggleDrag)];
    dragButton.enabled = NO;
    crossButton = [self button:@"跨应用拖拽" at:NSMakeRect(803,597,145,36) action:@selector(startCross)];
    crossButton.enabled = NO;
    for (int i=0;i<3;i++) {
        appButtons[i] = [self button:trialName(i) at:NSMakeRect(362+105*i,597,104,36)
                                     action:@selector(openTrial:)];
        appButtons[i].tag=i;
        appButtons[i].enabled=NO;
        appButtons[i].toolTip=@"打开临时内容。实体单击需通过圆心检测，轻点默认关闭。";
    }
    stickButton = [self button:@"摇杆选字" at:NSMakeRect(677,597,116,36) action:@selector(openTrial:)];
    stickButton.tag = TrialText;
    stickButton.enabled = NO;
    desktopButton=[self button:@"后台模式" at:NSMakeRect(805,643,135,36) action:@selector(openTrial:)];
    desktopButton.tag=TrialText;
    desktopButton.enabled=NO;
    desktopButton.toolTip=@"校验 Esc 并手动开启。按约 1 秒松开为右键。Finder 和窗口标题栏轻放圆心至就绪后可斜向拖动。";
    copyPicker=buttonPicker(NSMakeRect(104,647,140,30),self,@selector(pickButton:),NO);
    pastePicker=buttonPicker(NSMakeRect(326,647,140,30),self,@selector(pickButton:),YES);
    [self addSubview:copyPicker];
    [self addSubview:pastePicker];
    stickButton.toolTip = @"文本编辑示例。直接滑动移动光标，外圈滚动。圆心轻放至就绪后偏移，回中暂停，抬指结束选字。";
    probeButton=[self button:@"圆心检测" at:NSMakeRect(680,643,117,36) action:@selector(detectCenter)];
    probeButton.toolTip=@"先只读检查圆心实体键与回车冲突。通过后，真实光标及应用测试才接受实体单击和双击。";
    centerStatus=@"先点「圆心检测」验证实体键 · 默认关闭轻点";
    hybridOption=[NSButton checkboxWithTitle:@"混合移动" target:nil action:NULL];
    hybridOption.state=NSControlStateValueOn;
    hybridOption.frame=NSMakeRect(479,646,98,30);
    hybridOption.toolTip=@"直接从中心滑向边缘，保持约 0.15 秒连续移动，回中或抬指停止。";
    [self addSubview:hybridOption];
    touchOption=[NSButton checkboxWithTitle:@"允许轻点" target:nil action:NULL];
    touchOption.frame=NSMakeRect(580,646,98,30);
    touchOption.state=NSControlStateValueOff;
    touchOption.toolTip=@"仅用于外部应用测试。启用后仍保留滑后轻点保护。";
    [self addSubview:touchOption];
    areaOnly = [NSButton checkboxWithTitle:@"仅限左侧测试区" target:nil action:NULL];
    areaOnly.frame = NSMakeRect(446,552,139,30);
    areaOnly.state = NSControlStateValueOn;
    [self addSubview:areaOnly];
    tapStatus = @"轻点单击已关闭";
    wheelStatus = @"外圈滚动已关闭";
    double min[] = {80, 0, 0}, max[] = {600, 1.5, 100};
    NSArray *names = @[@"移动速度", @"加速度", @"平滑时间"];
    for (int i = 0; i < 3; i++) {
        NSSlider *bar = [NSSlider sliderWithValue:min[i] minValue:min[i] maxValue:max[i]
                                           target:self action:@selector(adjust)];
        bar.frame = NSMakeRect(677, 337 + 73*i, 254, 25);
        bar.continuous = YES;
        bar.trackFillColor = color(mint);
        bar.accessibilityLabel = names[i];
        sliders[i] = bar;
        [self addSubview:bar];
    }
    [self defaultTuning];
    return self;
}

#else
- (instancetype)initWithFrame:(NSRect)frame {
    if (!(self=[super initWithFrame:frame])) return nil;
    sim=newSimulation();
    dragOutput=[[DragOutput alloc] initWithPost:CGEventPost];
    hybridOption=[NSButton checkboxWithTitle:@"" target:nil action:NULL];
    hybridOption.state=NSControlStateValueOn;
    touchOption=[NSButton checkboxWithTitle:@"" target:nil action:NULL];
    desktopButton=[NSButton new];
    desktopButton.tag=TrialText;
    return self;
}
- (void)defaultTuning { sim.tuning=baseline; }
- (void)centerCursor { sim=newSimulation(); }
- (void)refreshSwitch {}
#endif
- (BOOL)foreground {
    if (stopping || !device || demo || paused || NSApp.isHidden) return NO;
    if (desktop) {
        if (!trialPanel.isVisible || !trial.armed || !escapeVerified || !escape ||
            escape.tripped) return NO;
        NSRunningApplication *app=NSWorkspace.sharedWorkspace.frontmostApplication;
        if (!safeSessionApp(app)) return NO;
        [self syncDesktopPID:app.processIdentifier];
        return !escape.tripped;
    }
#ifdef VR_DEV_MOUSE
    // Preparation and the shared-button probe run from the developer console.
    if (!trial) return NSApp.isActive;
#endif
    if (!self.window.isVisible || self.window.isMiniaturized) return NO;
    if (trial) return trial.armed && escapeVerified && escape && !escape.tripped &&
                      [trial checkWindow:NO] && !escape.tripped;
    return NSApp.isActive && self.window.isKeyWindow;
}

#ifndef VR_DEV_MOUSE
- (void)refreshSwitch {
    pointerButton.enabled = device && !demo && !paused && !checkingCenter && (!trial || pointer.enabled);
    pointerButton.title = paused ? @"已暂停" : pointer.enabled ? @"全部停止  (Esc)" : @"开启真实光标";
    if (!demo) connectButton.title = paused ? @"恢复预览" : @"重新连接";
    pointerButton.bezelColor = pointer.enabled ? color(0xBE3B42) : nil;
    for (int i = 0; i < 3; i++) {
        sliders[i].enabled = !pointer.enabled && !paused && !trial;
        appButtons[i].enabled = pointerButton.enabled && !pointer.enabled && !nativeActive && !trial;
    }
    stickButton.enabled = appButtons[TrialText].enabled;
    desktopButton.enabled=stickButton.enabled;
    probeButton.enabled=device && !demo && !paused && !trial && !pointer.enabled && !receiver;
    probeButton.title=checkingCenter ? @"取消检测" : centerVerified ? @"圆心已通过" : @"圆心检测";
    probeButton.bezelColor=centerVerified ? color(0x21775F) : nil;
    hybridOption.enabled=touchOption.enabled=copyPicker.enabled=pastePicker.enabled=
        !demo && !trial && !pointer.enabled && !receiver && !checkingCenter;
    resetButton.enabled = !pointer.enabled && !paused && !trial;
    connectButton.enabled = !trial;
    crossButton.enabled = pointerButton.enabled && !pointer.enabled && !nativeActive;
    crossButton.title = receiver ? @"跨应用测试中" : @"跨应用拖拽";
    tapButton.enabled = device && !demo && !paused && !receiver && !trial && !checkingCenter;
    tapButton.title = tap.enabled ? @"关闭轻点单击" : @"开启轻点单击";
    tapButton.bezelColor = tap.enabled ? color(0xBE3B42) : nil;
    wheelButton.enabled = tapButton.enabled;
    wheelButton.title = wheel.enabled ? @"关闭外圈滚动" : @"开启外圈滚动";
    wheelButton.bezelColor = wheel.enabled ? color(0xBE3B42) : nil;
    dragButton.enabled = tapButton.enabled;
    dragButton.title = drag.enabled ? @"关闭拖拽" : @"开启拖拽";
    dragButton.bezelColor = drag.enabled ? color(0xBE3B42) : nil;
    areaOnly.enabled = tapButton.enabled && !tap.enabled && !wheel.enabled && !drag.enabled;
    self.needsDisplay = YES;
}

#endif
- (void)stopTaps {
    if (tap.enabled)
        printf("Tap OFF: posted=%u confirmed-in-area=%u\n",postedClicks,confirmedClicks);
    tap = (TapGate){0};
    taggedDown = NO;
    if (!wheel.enabled && !drag.enabled) areaOnly.state = NSControlStateValueOn;
    tapStatus = @"轻点单击已关闭";
}

- (void)stopWheel {
    if (wheel.enabled) {
        printf("Wheel OFF: sent up=%u down=%u, received in area up=%u down=%u\n",
               postedUp,postedDown,receivedUp,receivedDown);
        if (sim.down) {
            pointer.yieldUntilLift = true;
            rejectTap(&tap,"wheel-disabled");
        }
    }
    wheel = (WheelGate){0};
    wheelStatus = @"外圈滚动已关闭";
    if (!tap.enabled && !drag.enabled) areaOnly.state = NSControlStateValueOn;
}

- (void)yieldContact:(const char *)reason {
    [dragOutput releaseFor:reason];
    [escape setDragging:NO];
    if (object.phase) {
        printf("Object cancelled: %s phase=%d\n",reason,object.phase);
        object=(ObjectDrag){0};
    }
    hybrid=(HybridMotion){0};
    if (strcmp(reason,"physical-button")) cancelCenter(&center);
    if (!pointer.enabled || !sim.down) return;
    if (receiver && drag.route != DragCancelled) printf("Cross interrupted: %s\n",reason);
    pointer.yieldUntilLift = true;
    rejectTap(&tap,reason);
    if (drag.enabled) {
        drag.route = DragCancelled;
        dragStatus = @"本笔已停止 · 请抬指";
    }
    self.needsDisplay = YES;
}

- (void)stopDrag {
    [dragOutput releaseFor:"stop"];
    if (receiver) {
        promise.value = nil;
        if (receiver.running) [receiver terminate];
        receiver = nil;
        marker = nil;
        cleanLift = NO;
        printf("Cross OFF: receiver closed. active=%d key=%d\n",NSApp.active,self.window.keyWindow);
    }
    if (drag.enabled) {
        if (sim.down) [self yieldContact:"drag-disabled"];
        printf("Drag OFF: area down=%u dragged=%u up=%u drops=%u held=%d\n",
               dragDowns,dragMoves,dragUps,drops,dragOutput.held);
    }
    drag = (DragGate){0};
    grabbed = movedTile = NO;
    dragStatus = nil;
    if (!tap.enabled && !wheel.enabled) areaOnly.state = NSControlStateValueOn;
}

- (void)stopPointer {
    if (!paused && trial.armed && (desktop || escape.tripped)) {
        [self pauseInput];
        return;
    }
    if (checkingCenter) [self failCenter:@"检测已取消 · 请重新检测"];
    if (pointer.enabled) printf("Stage11 OFF: center=%u doubles=%u cruises=%u cruiseTravel=%.0fpt\n",
        centerClicks,doubleClicks,cruises,cruiseTravel);
    if (trial) [self endTrial];
    [remoteKeys close];
    remoteKeys=nil;
    centerEnabled=NO;
    center=(CenterPress){0};
    object=(ObjectDrag){0};
    hybrid=(HybridMotion){0};
    blockTouchUntil=0;
    [self stopDrag];
    [self stopWheel];
    [self stopTaps];
    if (!pointer.enabled) { [self refreshSwitch]; return; }
    pointerOff(&pointer);
    status = @"已连接 · 仅预览";
    [self refreshSwitch];
    printf("Pointer OFF: requests=%u observed=%u distance=%.1fpt\n",
           requestedMoves, observedMoves, observedDistance);
}

- (void)pauseInput {
    if (demo || paused) return;
    paused = YES;
    // Disarm first, invalidate queued frames and release the MT listener.
    // Only "恢复预览" reconnects, always with system output disabled.
    [self disconnect];
    status = @"已暂停 · 监听关闭";
    [self refreshSwitch];
    puts("PAUSED: touch listener detached, pointer OFF.");
}

- (void)togglePointer {
    if (pointer.enabled) { [self pauseInput]; return; }
    if (checkingCenter || ![self foreground] || !isRemoteTouch(device)) {
        status = @"未开启 · 检查前台和连接";
        self.needsDisplay = YES;
        puts("Pointer not armed: window inactive or device unavailable.");
        return;
    }
    [self defaultTuning];
    wheelPreview = (WheelGate){0};
    requestedMoves = observedMoves = 0;
    observedDistance = 0;
    pointerOn(&pointer, NSProcessInfo.processInfo.systemUptime, &sim);
    centerClicks=doubleClicks=receivedDoubles=cruises=0;
    cruiseTravel=0;
    if (!trial && !receiver && centerVerified) {
        postedClicks=confirmedClicks=0;
        [self startButtons];
    }
    [self refreshSwitch];
    if (desktop) {
        rightClicks=objectDrags=0;
        cpuStart=clock();
        nextCanvasUpdate=0;
        canvasFrame=received;
        pointer.idleDeadline=pointer.started+backgroundIdleSeconds;
        desktop.settleUntil=pointer.started+.6;
        desktop.nextReport=pointer.started+60;
        puts("Desktop ON: manual activation, idle timeout 300s.");
        return;
    }
    printf("Pointer ON: %.0f/%.2f/%.0f, %s, max %ds\n",
           baseline.speed, baseline.acceleration, baseline.smoothingMS,
           trial ? "locked external fixture" : "foreground only",pointerSeconds);
}

#ifndef VR_DEV_MOUSE
- (void)toggleTaps {
    if (receiver) return;
    if (tap.enabled) {
        [self stopTaps];
    } else if ([self foreground] && isRemoteTouch(device)) {
        if (!CGPreflightPostEventAccess()) {
            tapStatus = @"需在「辅助功能」中允许 A2540-Test";
            puts("Tap OFF: posting access required.");
        } else if (sim.down || sim.blocked) {
            tapStatus = @"请先抬指，再开启轻点单击";
        } else {
            if (!pointer.enabled) [self togglePointer];
            if (!pointer.enabled) return;
            armTaps(&tap, NSProcessInfo.processInfo.systemUptime);
            postedClicks = confirmedClicks = 0;
            tapStatus = @"已开启 · 请把系统箭头移到测试区";
            printf("Tap ON: area-only=%d\n",areaOnly.state == NSControlStateValueOn);
        }
    }
    [self refreshSwitch];
}

- (void)toggleWheel {
    if (receiver) return;
    if (wheel.enabled) {
        [self stopWheel];
    } else if ([self foreground] && isRemoteTouch(device)) {
        if (!CGPreflightPostEventAccess()) {
            wheelStatus = @"请在「辅助功能」中允许 A2540-Test";
        } else if (sim.down || sim.blocked) {
            wheelStatus = @"请先抬指，再开启外圈滚动";
        } else {
            if (!pointer.enabled) [self togglePointer];
            if (!pointer.enabled) return;
            wheel = (WheelGate){.enabled=true};
            postedUp = postedDown = receivedUp = receivedDown = 0;
            wheelStatus = @"顺时针向下 · 逆时针向上";
            printf("Wheel ON: area-only=%d\n",areaOnly.state == NSControlStateValueOn);
        }
    }
    [self refreshSwitch];
}

- (void)toggleDrag {
    if (receiver) return;
    if (drag.enabled) {
        [self stopDrag];
    } else if ([self foreground] && isRemoteTouch(device)) {
        if (!CGPreflightPostEventAccess()) {
            dragStatus = @"开启拖拽需在「辅助功能」中允许 A2540-Test";
        } else if (sim.down || sim.blocked || competingInput()) {
            dragStatus = @"请先抬指并松开按键，再开启拖拽";
        } else {
            if (!pointer.enabled) [self togglePointer];
            if (!pointer.enabled) return;
            drag = (DragGate){.enabled=true,.notBefore=NSProcessInfo.processInfo.systemUptime+.30};
            dragDowns = dragMoves = dragUps = drops = 0;
            receivedPress = NO;
            tile = NSMakeRect(263,216,138,72);
            dragStatus = @"把系统箭头放在色块中央";
            printf("Drag ON: area-only=%d\n",areaOnly.state == NSControlStateValueOn);
        }
    }
    [self refreshSwitch];
}

// Only an explicit click from preview starts the second app. Its non-key
// panel lies in the existing board. Never enable background mouse control.
- (void)startCross {
    if (checkingCenter || pointer.enabled || nativeActive || receiver || ![self foreground]) return;
    areaOnly.state = NSControlStateValueOn;
    [self toggleDrag];
    if (!drag.enabled) return;
    [remoteKeys close];
    remoteKeys=nil;
    centerEnabled=NO;
    NSRect rect = [self.window convertRectToScreen:[self convertRect:dropFrame toView:nil]];
    NSURL *url = [NSBundle.mainBundle.bundleURL URLByAppendingPathComponent:
        @"Contents/Helpers/A2540-Drop.app/Contents/MacOS/A2540-Drop"];
    marker = NSUUID.UUID.UUIDString;
    receiver = [NSTask new];
    receiver.executableURL = url;
    receiver.arguments = @[marker,@(rect.origin.x).stringValue,@(rect.origin.y).stringValue];
    NSError *error = nil;
    if (![receiver launchAndReturnError:&error]) {
        fprintf(stderr,"Receiver launch failed (%ld).\n",(long)error.code);
        [self stopPointer];
        status = @"接收端未启动 · 已停止";
        return;
    }
    tile = crossTile;
    dragStatus = @"箭头放在色块右侧圆点";
    printf("Cross ON: source=%d destination=%d drag only\n",
           NSProcessInfo.processInfo.processIdentifier,receiver.processIdentifier);
    [self refreshSwitch];
}

// A native drag can consume Esc and mouse-up before they reach TestWindow.
// Cancellation while still held therefore also goes through pauseInput.
- (NSDragOperation)draggingSession:(NSDraggingSession *)session
        sourceOperationMaskForDraggingContext:(NSDraggingContext)context {
    (void)session;
    return receiver && context == NSDraggingContextOutsideApplication ?
        NSDragOperationCopy : NSDragOperationNone;
}
- (void)draggingSession:(NSDraggingSession *)session endedAtPoint:(NSPoint)point
              operation:(NSDragOperation)operation {
    (void)session; (void)point;
    [self finishCrossOperation:operation];
}
- (void)finishCrossOperation:(NSDragOperation)operation {
    BOOL held = dragOutput.held;
    BOOL accepted = receiver && cleanLift && operation == NSDragOperationCopy;
    nativeActive = NO;
    promise = nil;
    grabbed = movedTile = receivedPress = NO;
    if (accepted) drops++;
    printf("Cross ended: copy=%d clean-lift=%d held=%d confirmed=%u\n",
           operation==NSDragOperationCopy,cleanLift,held,drops);
    if (held) [self pauseInput];
    else if (receiver) dragStatus = accepted ? @"独立应用已接收" : @"未投递 · 请从圆点重试";
    [self refreshSwitch];
}

- (void)beginCrossDrag:(NSEvent *)event {
    if (nativeActive || !grabbed || !dragOutput.held || !receiver.running) return;
    NSPasteboardItem *payload = [NSPasteboardItem new];
    promise = [TilePromise new];
    if (![payload setDataProvider:promise forTypes:@[dropType]]) {
        [self yieldContact:"pasteboard"];
        return;
    }
    NSDraggingItem *item = [[NSDraggingItem alloc] initWithPasteboardWriter:payload];
    NSImage *chip = [NSImage imageWithSize:NSMakeSize(52,36) flipped:YES
        drawingHandler:^BOOL(NSRect r) {
            box(r,9,mint);
            dot(26,18,6,0x10202A);
            return YES;
        }];
    NSPoint p = [self convertPoint:event.locationInWindow fromView:nil];
    [item setDraggingFrame:NSMakeRect(p.x-26,p.y-18,52,36) contents:chip];
    nativeActive = YES;
    cleanLift = NO;
    puts("Cross: starting native drag session.");
    NSDraggingSession *session = [self beginDraggingSessionWithItems:@[item] event:event source:self];
    session.animatesToStartingPositionsOnCancelOrFail = NO;
}

// All posting modes share the same area switch. The tool's controls are
// never targets, including in unrestricted mode.
#endif
- (BOOL)allowedAt:(NSPoint)screen inWindow:(BOOL *)ownWindow {
    if (trial) {
        *ownWindow=NO;
        return [self foreground] && [trial contains:fromQuartz(screen)];
    }
    NSPoint local = [self convertPoint:[self.window convertPointFromScreen:screen] fromView:nil];
    NSInteger top = [NSWindow windowNumberAtPoint:screen belowWindowWithWindowNumber:0];
    *ownWindow = top == self.window.windowNumber;
    if (*ownWindow) return NSPointInRect(local, NSInsetRect(testArea,4,4));
    return areaOnly.state == NSControlStateValueOff;
}

- (BOOL)outputTargetAllowed:(BOOL *)ownWindow {
    return [self allowedAt:NSEvent.mouseLocation inWindow:ownWindow];
}

- (void)sendWheelLine:(int)line at:(Position)cursor {
    BOOL ownWindow = NO;
    if (![self outputTargetAllowed:&ownWindow]) {
        wheelStatus = @"箭头不在测试区 · 请抬指重试";
        cancelWheel(&wheel);
        return;
    }
    if (!CGPreflightPostEventAccess() || !isRemoteTouch(device)) {
        [self stopPointer];
        status = @"请检查权限或连接";
        return;
    }
    CGEventRef event = createWheelLine(line,cursor);
    if (event && pointerAllowed(&pointer,NSProcessInfo.processInfo.systemUptime,[self foreground]) &&
        !competingInput() && sameCursor(cursor,desktopCursor()) && !escape.tripped) {
        CGEventPost(kCGHIDEventTap,event);
        if (line > 0) postedUp++;
        else postedDown++;
        wheelStatus = ownWindow ? @"正在滚动 · 抬指即停" : @"已发送 · 测试区外";
    } else {
        cancelWheel(&wheel);
        wheelStatus = @"已停止本次滚动 · 请抬指";
    }
    if (event) CFRelease(event);
}

#ifndef VR_DEV_MOUSE
- (void)scrollWheel:(NSEvent *)event {
    CGEventRef cg = event.CGEvent;
    if (!cg || CGEventGetIntegerValueField(cg,kCGEventSourceUserData) != wheelTag) {
        // Yield a concurrent gesture to the physical mouse or trackpad.
        if (sim.down && pointer.enabled) pointer.yieldUntilLift = true;
        [super scrollWheel:event];
        return;
    }
    if (!wheel.enabled || ![self foreground] ||
        !NSPointInRect([self convertPoint:event.locationInWindow fromView:nil],testArea)) return;
    int64_t lines = CGEventGetIntegerValueField(cg,kCGScrollWheelEventDeltaAxis1);
    if (lines > 0) receivedUp += (unsigned)lines;
    else if (lines < 0) receivedDown += (unsigned)-lines;
    self.needsDisplay = YES;
}

#endif
- (void)finishTapAt:(double)time arrival:(double)arrival validLift:(BOOL)valid {
    if (!tap.enabled) return;
    Position cursor = desktopCursor();
    double now = NSProcessInfo.processInfo.systemUptime;
    double motionGap = tap.motionAt > 0 ? 1000*(contactArrival-tap.motionAt) : -1;
    if (!finishTap(&tap,&pointer,&sim,time,arrival,now,cursor,valid,
                   [self foreground],competingInput())) {
        tapStatus = tap.rejection && !strncmp(tap.rejection,"after-motion",12) ?
            @"滑动后保护 · 未单击" : @"已过滤 · 未单击";
        printf("Tap filtered: %s samples=%u duration=%.0fms reach=%.3f travel=%.3f gap=%.0fms\n",
               tap.rejection ?: "no-contact",sim.count,1000*(time-sim.stroke.startTime),
               sim.stroke.reach,sim.stroke.travel,motionGap);
        return;
    }
    BOOL ownWindow = NO;
    if (desktop ? ![desktop canTap:CGPointMake(cursor.x,cursor.y)] : ![self outputTargetAllowed:&ownWindow]) {
        tapStatus = @"已过滤 · 箭头不在测试区";
        puts("Tap rejected: outside test area.");
        return;
    }
    if (!CGPreflightPostEventAccess() || !isRemoteTouch(device) ||
        (trial && (![trial checkWindow:YES] || NSProcessInfo.processInfo.systemUptime-arrival > .10)) ||
        !pointerAllowed(&pointer, NSProcessInfo.processInfo.systemUptime, [self foreground]) ||
        center.down || (desktop && (pointer.yieldUntilLift || ![desktop front])) ||
        !postClick(cursor,escape,1)) {
        if (trial) { [self stopPointer]; return; }
        [self stopTaps];
        tapStatus = @"未发送 · 单击已关闭，请检查权限或输入";
        [self refreshSwitch];
        puts("Tap rejected: delivery guard. Tap OFF.");
        return;
    }
    cancelCenter(&center);
    postedClicks++;
    tapStatus = ownWindow ? @"已发送 · 等待测试区确认" : @"已发送 · 测试区外";
    printf("Tap sent #%u in-area=%d duration=%.0fms reach=%.3f travel=%.3f gap=%.0fms\n",
           postedClicks,ownWindow,1000*(time-sim.stroke.startTime),sim.stroke.reach,sim.stroke.travel,motionGap);
}

// Count actual returns from the window server, never ordinary trackpad clicks.
#ifndef VR_DEV_MOUSE
- (BOOL)taggedClick:(NSEvent *)event {
    CGEventRef cg = event.CGEvent;
    return cg && CGEventGetIntegerValueField(cg,kCGEventSourceUserData) == clickTag &&
        NSPointInRect([self convertPoint:event.locationInWindow fromView:nil],testArea);
}
- (BOOL)taggedDrag:(NSEvent *)event {
    CGEventRef cg = event.CGEvent;
    return cg && CGEventGetIntegerValueField(cg,kCGEventSourceUserData) == dragTag;
}
- (void)mouseDown:(NSEvent *)event {
    if ([self taggedDrag:event]) {
        NSPoint p = [self convertPoint:event.locationInWindow fromView:nil];
        receivedPress = YES;
        dragDowns++;
        grabbed = drag.enabled && NSPointInRect(p,tile);
        movedTile = NO;
        grabOffset = NSMakePoint(p.x-tile.origin.x,p.y-tile.origin.y);
        printf("Drag received DOWN #%u tile=%d\n",dragDowns,grabbed);
        self.needsDisplay = YES;
        return;
    }
    taggedDown = (tap.enabled || centerEnabled) && [self taggedClick:event];
    if (!taggedDown && sim.down) pointer.yieldUntilLift = true;
}
- (void)mouseDragged:(NSEvent *)event {
    if (![self taggedDrag:event]) { [super mouseDragged:event]; return; }
    if (!receivedPress || !drag.enabled) return;
    dragMoves++;
    if (receiver) { [self beginCrossDrag:event]; return; }
    if (grabbed) {
        NSPoint p = [self convertPoint:event.locationInWindow fromView:nil];
        tile.origin.x = fmin(484,fmax(42,p.x-grabOffset.x));
        tile.origin.y = fmin(295,fmax(136,p.y-grabOffset.y));
        movedTile = YES;
    }
    self.needsDisplay = YES;
}
- (void)mouseUp:(NSEvent *)event {
    if ([self taggedDrag:event]) {
        if (receivedPress) {
            dragUps++;
            if (grabbed && movedTile) drops++;
            printf("Drag received UP #%u: dragged=%u drops=%u held=%d\n",
                   dragUps,dragMoves,drops,dragOutput.held);
        }
        grabbed = movedTile = receivedPress = NO;
        self.needsDisplay = YES;
        return;
    }
    if (taggedDown && (tap.enabled || centerEnabled) && [self taggedClick:event] && confirmedClicks < postedClicks) {
        if (event.clickCount==2) receivedDoubles++;
        printf("Center area received: clickCount=%ld doubles=%u\n",(long)event.clickCount,receivedDoubles);
        confirmedClicks++;
        tapStatus = @"左键单击已确认";
        printf("Tap confirmed #%u: window received left down + up.\n",confirmedClicks);
        self.needsDisplay = YES;
    }
    taggedDown = NO;
}

#endif
// Dragged events move the cursor themselves. Do not warp or replay a queued
// displacement during a drag. Check both endpoints before pressing or moving.
- (BOOL)dragFrom:(Position)start by:(Position)delta begin:(BOOL)begin arrival:(double)arrival {
    Position end = {start.x+delta.x,start.y+delta.y};
    if (drag.stick.enabled && (!trial.armed || !trial.stick || trial.kind!=TrialText)) return NO;
    BOOL own = NO;
    NSPoint here = desktop ? NSZeroPoint : NSEvent.mouseLocation;
    NSPoint there = NSMakePoint(here.x+delta.x,here.y-delta.y);
    if (desktop) {
        // Test both endpoints once against the same foreground document.
        if (![desktop contains:CGPointMake(start.x,start.y)] ||
            ((delta.x || delta.y) && ![desktop contains:CGPointMake(end.x,end.y)])) return NO;
    } else if (receiver) {
        if (begin && ![self allowedAt:here inWindow:&own]) return NO;
        NSPoint local = [self convertPoint:[self.window convertPointFromScreen:here] fromView:nil];
        NSPoint next = NSMakePoint(local.x+delta.x,local.y+delta.y);
        if (!receiver.running || !crossPathAllowed(local,next,begin,own)) return NO;
    } else if (![self allowedAt:here inWindow:&own] || ![self allowedAt:there inWindow:&own]) {
        return NO;
    }
    if (!CGPreflightPostEventAccess() || ((!desktop || begin) && !isRemoteTouch(device)) ||
        (trial && begin && ![trial checkWindow:YES])) return NO;
    double now = NSProcessInfo.processInfo.systemUptime;
    if (!pointerAllowed(&pointer,now,[self foreground]) || now-arrival > .10) return NO;
    BOOL ok;
    if (begin) {
        double expiry = fmin(pointerDeadline(&pointer),drag.firstArrival+dragLimit(&drag));
        ok = [dragOutput beginAt:start to:end until:expiry check:^BOOL{
            return [self foreground] && !self->pointer.yieldUntilLift &&
                (!self->desktop || [self->desktop contains:CGPointMake(start.x,start.y)]) &&
                !competingInput() && sameCursor(start,desktopCursor()) &&
                NSProcessInfo.processInfo.systemUptime-arrival <= .10;
        }];
    } else {
        ok = [dragOutput advanceTo:end];
    }
    if (ok && trial && begin) {
        trial.drags++;
        [escape setDragging:YES];
    }
    if (ok && trial.stick) {
        if (delta.x>0) trial.right+=(unsigned)delta.x;
        if (delta.x<0) trial.left+=(unsigned)-delta.x;
        if (delta.y>0) trial.down+=(unsigned)delta.y;
        if (delta.y<0) trial.up+=(unsigned)-delta.y;
        if (drag.stick.direction==StickNeutral) trial.neutralFrames++;
    }
    if (ok && (delta.x || delta.y)) {
        if (trial) trial.steps++;
        previousDragPoint = start;
        lastDragMove = now;
        pointer.previous = end;
    }
    return ok;
}

- (void)moveIfArmed:(double)arrival {
    if (!pointer.enabled || pointer.yieldUntilLift) {
        [dragOutput releaseFor:"disarmed"];
        return;
    }
    double now = NSProcessInfo.processInfo.systemUptime;
    if (!pointerAllowed(&pointer,now,[self foreground])) { [self stopPointer]; return; }
#ifdef VR_DEV_MOUSE
    if (otherKeyHeld || voiceHold) { [self yieldContact:"mapped-button"]; return; }
#endif
    if (pointer.yieldUntilLift || center.down || hold.pressed || now<blockTouchUntil) {
        [self yieldContact:"physical-button"];
        return;
    }
    Position before = desktopCursor();
    if (desktop) {
        if (arrival<desktop.settleUntil || ![desktop front] || escapeDown()) {
            [self yieldContact:"desktop-switch"];
            return;
        }
        if (sim.count==1) [desktop startTouch:CGPointMake(before.x,before.y)];
    }
    if (trial && ((!desktop && ![trial contains:CGPointMake(before.x,before.y)]) || modifiersHeld() ||
                  (sim.count==1 && arrival < pointer.started+.40))) {
        [self yieldContact:"outside-or-arming"];
        return;
    }
    BOOL active = drag.route == DragActive;
    if (active) {
        if (!dragOutput.held) { [self yieldContact:"watchdog"]; return; }
        // Quartz can deliver the next sensor frame before the last posted
        // move has reached the desktop. Only accept the immediately prior point.
        if (now-lastDragMove < .045 && sameCursor(before,previousDragPoint))
            before = pointer.previous;
    }
    NSUInteger buttons = NSEvent.pressedMouseButtons;
    if (active) buttons &= ~(NSUInteger)1;
    Position delta = pointerStep(&pointer, &sim, before, arrival, now, YES,
                                 buttons != 0);
    if (pointer.yieldUntilLift) { [self yieldContact:"pointer-guard"]; return; }
    if (desktop) pointerActivity(&pointer,now);
    if (object.phase) {
        rejectTap(&tap,"object");
        [self moveObjectFrom:before arrival:arrival];
        return;
    }
    int line;
    if (!active && routeToWheel(&wheel,&tap,&sim,&pointer,before,competingInput(),&line)) {
        if (line) { cancelCenter(&center); [self sendWheelLine:line at:before]; }
        return;
    }
    BOOL settling=drag.route==DragPending;
    DragRoute route = dragStep(&drag,&sim,&pointer,before,arrival,
                               modifiersHeld() || buttons,&delta);
    if (route == DragCancelled) { [self yieldContact:"drag-guard"]; return; }
    if (route == DragPending) dragStatus = @"圆心轻放 · 等待就绪";
    else if (route == DragReady || route == DragActive) {
        cancelCenter(&center);
        rejectTap(&tap,"drag");
        if (route == DragReady) {
            dragStatus = @"已就绪 · 滑动开始拖拽";
            if (desktop.armed && settling) {
                NSInteger source=[desktop freeDragWindow:CGPointMake(before.x,before.y)];
                if (source>0) {
                    object=prepareObject(&drag,source,desktop.currentPID,arrival);
                    if (!object.phase) { [self yieldContact:"invalid-dwell"]; return; }
                    puts("Object ready: centre dwell, no mouse button down.");
                }
            }
        } else if ([self dragFrom:before by:delta begin:!active arrival:arrival]) {
            dragStatus = @"左键按住 · 抬指或 Esc 释放";
            if (!active && drag.textSelection)
                printf("Text selection: start=%.0fms horizontal=%d first=%.0fpt\n",
                       1000*(arrival-drag.firstArrival),drag.horizontal,hypot(delta.x,delta.y));
        } else {
            [self yieldContact:"drag-target-or-access"];
        }
        return;
    } else if (drag.enabled) dragStatus = receiver ? @"请先在圆心轻放" : @"普通滑动 · 不拖拽";
    if (receiver) return; // Only the cross-app drop test is drag-only.
    if (centerEnabled && !drag.enabled && !tap.enabled && sim.stroke.reach<=.035 &&
        hypot(sim.raw[0].x-.5,sim.raw[0].y-.5)<.2) return;
    if (tap.enabled && !pointer.yieldUntilLift)
        delta = filterTapMotion(&tap,&sim,before,delta,arrival,competingInput());
    if (hybridOption.state==NSControlStateValueOn && route==DragPointer) {
        HybridRoute prior=hybrid.route;
        delta=hybridStep(&hybrid,&sim,arrival,delta,wheel.rimStart);
        if (hybrid.route==HybridCruise && prior!=HybridCruise) {
            cruises++;
            rejectTap(&tap,"continuous");
            printf("Cruise ON #%u, radius=%.3f\n",cruises,
                   hypot(sim.stroke.x-.5,sim.stroke.y-.5));
        }
        if (prior!=hybrid.route && trial.armed) [self refreshTrialState];
    }
    if (delta.x == 0 && delta.y == 0) return;
    if (stopping || NSEvent.pressedMouseButtons) {
        pointer.yieldUntilLift = true;
        return;
    }
    // A warp moves the cursor without posting a
    // mouse event or changing the association with physical input devices.
    CGPoint destination = CGPointMake(before.x + delta.x, before.y + delta.y);
    if (hybrid.route==HybridCruise) {
        // Stop sustained travel at the screen boundary instead of repeatedly
        // warping into an off-screen area. Adjacent displays remain reachable.
        CGDirectDisplayID display;
        uint32_t n=0;
        if (CGGetDisplaysWithPoint(destination,1,&display,&n)!=kCGErrorSuccess || !n) {
            [self yieldContact:"screen-boundary"];
            return;
        }
    }
    if (trial && ((!desktop && ![trial contains:destination]) || ![self foreground] ||
                  (desktop && (pointer.yieldUntilLift || ![desktop front])) ||
                  NSProcessInfo.processInfo.systemUptime-arrival > .1 || escape.tripped)) {
        [self yieldContact:"motion-boundary"];
        return;
    }
    CGError error = CGWarpMouseCursorPosition(destination);
    requestedMoves++;
    Position after = desktopCursor();
    if (error != kCGErrorSuccess || !isfinite(after.x) || !isfinite(after.y)) {
        [self stopPointer];
        status = @"移动失败 · 已停止";
        fprintf(stderr, "Cursor position unavailable or warp failed (%d).\n",error);
        return;
    }
    pointer.previous = after;
    double moved = hypot(after.x-before.x, after.y-before.y);
    if (moved > 0 && hypot(after.x-destination.x, after.y-destination.y) <= 1) {
        if (hybrid.route==HybridCruise) cruiseTravel+=moved;
        if (center.previous && hypot(after.x-center.lastPoint.x,after.y-center.lastPoint.y)>4)
            cancelCenter(&center);
        observedMoves++;
        observedDistance += moved;
    } else if (moved > 0) {
        pointer.yieldUntilLift = true;
    }
}

#ifndef VR_DEV_MOUSE
- (void)windowDidResignKey:(NSNotification *)note {
    (void)note;
    [self resignApp];
}
- (void)windowDidMove:(NSNotification *)note {
    (void)note;
    if (receiver) {
        puts("Cross: source window moved.");
        [self stopPointer]; // The receiver has a fixed screen frame.
    }
}

- (void)adjust {
    retune(&sim, (Tuning){round(sliders[0].doubleValue),
                         round(sliders[1].doubleValue * 100)/100,
                         round(sliders[2].doubleValue)});
    self.needsDisplay = YES;
}

- (void)defaultTuning {
    sliders[0].doubleValue = baseline.speed;
    sliders[1].doubleValue = baseline.acceleration;
    sliders[2].doubleValue = baseline.smoothingMS;
    [self adjust];
}

- (void)centerCursor {
    if (paused) return;
    [self yieldContact:"recenter"];
    dragLift(&drag,NSProcessInfo.processInfo.systemUptime);
    Tuning current = sim.tuning;
    BOOL touching = sim.down || sim.blocked;
    sim = newSimulation();
    sim.tuning = current;
    sim.blocked = touching;
    wheelPreview = (WheelGate){0};
    self.needsDisplay = YES;
}

- (void)demonstrate {
    [self stopPointer];
    demo = YES;
    [self refreshSwitch];
    connectButton.title = @"重置示例";
    connectButton.action = @selector(demonstrate);
    status = @"离线示例";
    [self centerCursor];
    // Each example goes through the live input model. No device is opened.
    for (int i = 0; i <= 50; i++)
        touchSimulation(&sim, (Sample){.5,.16 + .013*i,.016*i}, 1);
    liftSimulation(&sim);
    for (int i = 0; i <= 90; i++) {
        double a = 1.57 - i * .068;
        touchSimulation(&sim, (Sample){.5 + .42*cos(a),.5 + .42*sin(a),i*.016}, 2);
    }
    liftSimulation(&sim);
    sim.motion.cursor = (Position){205,115};
    for (int i = 0; i <= 96; i++) {
        double f = i / 96.;
        touchSimulation(&sim, (Sample){.09+.82*f,.24+.48*f+.14*sin(f*7.8),i*.016}, 3);
    }
    liftSimulation(&sim);
    self.needsDisplay = YES;
}

// Only wheel events actually returned by the window server move this scale.
- (void)drawWheelBoard {
    box(testArea,16,blue);
    box(NSInsetRect(testArea,2,2),14,0x0D1B26);
    label(@"滚轮测试区",45,91,14,blue,NSFontWeightSemibold);
    label(@"顺时针 ↓   逆时针 ↑",476,91,13,muted,NSFontWeightMedium);
    int row = 50 + (int)receivedDown - (int)receivedUp;
    for (int i=-3; i<=3; i++) {
        double y = 247 + 34*i;
        if (i == 0) box(NSMakeRect(44,y-16,576,32),7,0x1B394D);
        int shade = i == 0 ? blue : muted;
        number([NSString stringWithFormat:@"%03d",row+i],102,y-10,15,shade,YES);
        segment(120,y,590,y,i == 0 ? blue : 0x2B4355,i == 0 ? 2 : 1);
        if ((row+i)%5 == 0) dot(598,y,3,shade);
    }
    label(@"将箭头移入框内，指尖从半径中段开始画圈",46,385,13,ink,NSFontWeightMedium);
    number([NSString stringWithFormat:@"区内收到   ↑ %u    ↓ %u",receivedUp,receivedDown],
           617,383,15,mint,YES);
}

// Only tagged mouse events returned by the window server move the tile.
- (void)drawDragBoard {
    BOOL held = dragOutput.held;
    int accent = held ? 0xFF9388 : drag.route == DragReady ? mint : gold;
    box(testArea,16,accent);
    box(NSInsetRect(testArea,2,2),14,0x0D1B26);
    label(receiver ? @"跨应用拖拽  ·  A2540-Test" : @"左键拖拽测试区",
          44,91,14,accent,NSFontWeightSemibold);
    label(dragStatus,343,90,15,accent,NSFontWeightSemibold);
    for (int x=62; x<625; x+=27)
        for (int y=142; y<369; y+=27) dot(x,y,1,0x324B5A);
    box(tile,14,accent);
    for (int x=0;x<2;x++)
        for (int y=0;y<3;y++) dot(tile.origin.x+19+x*6,tile.origin.y+29+y*7,1.6,0x3B4549);
    NSString *title = grabbed ? @"拖拽中" : drag.route == DragReady ? @"已就绪" : @"拖动我";
    label(title,tile.origin.x+43,tile.origin.y+23,18,0x10202A,NSFontWeightBold);
    if (receiver) {
        dot(315,252,9,0x10202A);
        dot(315,252,3,accent);
        label(@"从圆点向右拖",192,182,14,ink,NSFontWeightSemibold);
        label(@"圆心轻放至变绿，再右滑到 A2540-Drop 提示「抬指放下」。Esc 停止。",44,384,13,ink,NSFontWeightMedium);
    } else {
        label(@"圆心轻放约 0.6 秒，看到「已就绪」再滑动。抬指放下，Esc 停止。",44,384,13,ink,NSFontWeightMedium);
    }
}

- (void)drawRect:(NSRect)dirtyRect {
    (void)dirtyRect;
    [color(0x101922) setFill];
    NSRectFill(self.bounds);
    box(NSMakeRect(24,20,34,34),10,0x1B413E);
    dot(41,37,10,mint);
    dot(41,37,8,0x1B413E);
    dot(41,37,3.5,mint);
    label(@"遥控器测试", 70, 22, 21, ink, NSFontWeightSemibold);
    label(@"A2540   /   Siri Remote", 197, 28, 13, muted, NSFontWeightMedium);
    int tint = pointer.enabled ? 0xFF9388 : device ? mint : gold;
    dot(573, 37, 4, tint);
    double remaining = pointerDeadline(&pointer) - NSProcessInfo.processInfo.systemUptime;
    NSString *state = desktop && pointer.enabled ? @"跨应用 · 运行中" : pointer.enabled ?
        [NSString stringWithFormat:@"%@ · %.0f 秒",pointer.yieldUntilLift ? @"抬指再试" : @"已开启",
         ceil(fmax(0,remaining))] : status;
    label(state, 585, 27, 13, tint, NSFontWeightMedium);

    NSRect board = testArea;
    BOOL clickArea=tap.enabled || (centerEnabled && !trial);
    box(board, 16, clickArea ? mint : 0x213647);
    box(NSInsetRect(board,2,2), 15, 0x0D1B26);
    [NSGraphicsContext saveGraphicsState];
    [[NSBezierPath bezierPathWithRoundedRect:board xRadius:16 yRadius:16] addClip];
    for (int x = -12; x <= 12; x++)
        for (int y = -7; y <= 7; y++)
            dot(332 + x*24, 252 + y*24, 1, 0x284052);
    segment(332, 92, 332, 412, 0x233848, 1);
    segment(42, 252, 622, 252, 0x233848, 1);
    segment(325, 252, 339, 252, 0x577589, 1.5);
    segment(332, 245, 332, 259, 0x577589, 1.5);
    plot(&sim, NO, 24, 74, 1);
    [NSGraphicsContext restoreGraphicsState];
    label(clickArea ? @"左键测试区" : @"预览轨迹", 42, 89, 13,
          clickArea ? mint : muted,NSFontWeightMedium);
    if (clickArea) {
        label(centerEnabled ? @"箭头停在框内，按下圆心实体键" : @"把系统箭头停在框内，轻点圆盘",227,353,14,ink,NSFontWeightMedium);
        number([NSString stringWithFormat:@"左键 %u 次   ·   双击 %u 组",confirmedClicks,receivedDoubles],224,381,18,mint,NO);
    }
    if (sim.motion.clipped)
        label(@"轨迹已触边，可降低速度或将光标居中", 143, 89, 12, gold, NSFontWeightMedium);
    number([NSString stringWithFormat:@"X  %.0f    Y  %.0f", sim.motion.cursor.x,
            boardHeight-sim.motion.cursor.y], 621, 89, 13, muted, YES);
    NSPoint tip = NSMakePoint(24 + sim.motion.cursor.x,430 - sim.motion.cursor.y);
    if (demo) cursorAt(tip);
    else {
        dot(tip.x,tip.y,7,mint);
        dot(tip.x,tip.y,4,0x0D1B26);
    }
    if (drag.enabled) [self drawDragBoard];
    else if (wheel.enabled) [self drawWheelBoard];
    if (paused) {
        box(board,16,0x10202A);
        label(@"已暂停",290,201,26,gold,NSFontWeightSemibold);
        label(@"监听与鼠标输出均已关闭",254,251,14,ink,NSFontWeightMedium);
        label(@"点击右上角「恢复预览」重新连接",222,278,14,muted,NSFontWeightRegular);
    }

    Stroke *s = &sim.stroke;
    BOOL preview = !pointer.enabled && !paused && sim.count && !sim.blocked;
    const WheelGate *ring = preview ? &wheelPreview : &wheel;
    BOOL previewRing = preview && ring->rimStart && ring->route != WheelPointer;
    BOOL liveRing = sim.down && (ring->enabled ? ring->rimStart && ring->route != WheelPointer :
                                s->travel > 0 && s->rimTravel >= .75*s->travel);
    BOOL liveScroll = sim.down && !liveRing && s->closest <= .30 &&
                      fabs(s->y-s->y0) > 1.7*fabs(s->x-s->x0);
    double scroll = liveScroll ? (s->y-s->y0)*boardHeight : sim.lastScroll;
    double turn = liveRing || previewRing ? -(ring->enabled ? ring->angle : s->angle) : sim.lastTurn;
    if (receiver) {
        metric(24, @"起拖次数", [NSString stringWithFormat:@"%u",dragDowns], mint);
        metric(234, @"工具左键", dragOutput.held ? @"按住" : @"松开",blue);
        metric(444, @"跨应用投递成功", [NSString stringWithFormat:@"%u 次",drops],gold);
    } else if (drag.enabled) {
        metric(24, @"区内收到 · 按下 / 松开",
               [NSString stringWithFormat:@"%u  /  %u",dragDowns,dragUps], mint);
        metric(234, @"区内收到 · 拖动事件",
               [NSString stringWithFormat:@"%u",dragMoves],blue);
        metric(444, @"成功放下色块",
               [NSString stringWithFormat:@"%u 次",drops],gold);
    } else if (wheel.enabled) {
        metric(24, @"实际光标行程", [NSString stringWithFormat:@"%.1f pt",observedDistance], mint);
        metric(234, @"已发送滚轮格数", [NSString stringWithFormat:@"↑ %u   ↓ %u",postedUp,postedDown],blue);
    } else {
        metric(24, @"预览光标行程", [NSString stringWithFormat:@"%.1f pt",sim.motion.distance], mint);
        if (previewRing)
            metric(234, @"模拟滚轮 · 本笔", [NSString stringWithFormat:@"↑ %u   ↓ %u",ring->up,ring->down],blue);
        else
            metric(234, liveScroll ? @"纵向滚动 · 预览" : @"上次纵向滚动",
                   [NSString stringWithFormat:@"%@ %.1f pt", scroll>0?@"↑":scroll<0?@"↓":@"", fabs(scroll)], blue);
    }
    if (!drag.enabled) metric(444, liveRing || previewRing ? @"外圈旋转 · 本笔" : @"上次外圈旋转",
           [NSString stringWithFormat:@"%@ %.0f°", turn>0?@"↻":turn<0?@"↺":@"", fabs(turn)], gold);

    box(NSMakeRect(660,74,288,169),14,panel);
    dot(744,159,64,0x46596A);
    dot(744,159,63,0x0D1B26);
    CGFloat inner = 126 * wheelStartRadius;
    dot(744,159,inner+1,ring->route == WheelActive ? mint : 0x526B80);
    dot(744,159,inner,0x172734);
    for (int i = 0; i < 4; i++)
        dot(744 + 50*cos(i*M_PI_2),159 + 50*sin(i*M_PI_2),2.5,0x53697B);
    dot(744,159,1.8,muted);
    plot(&sim, YES, 681, 96, 126);
    label(@"圆盘触控", 830, 100, 13, muted, NSFontWeightMedium);
    NSArray *results = @[@"自由移动",@"向左滑动",@"向右滑动",@"向上滑动",@"向下滑动",@"顺时针",@"逆时针"];
    NSString *gesture = results[sim.result];
    if (paused) gesture = @"已暂停";
    else if (drag.route == DragActive && dragOutput.held) gesture = @"拖拽中";
    else if (drag.route == DragReady) gesture = @"已就绪";
    else if (drag.route == DragPending) gesture = @"轻放中";
    else if (ring->route == WheelActive) gesture = ring->direction > 0 ? @"向上滚动" : @"向下滚动";
    else if (ring->route == WheelPending) gesture = sim.down ? @"外圈判定中" : @"未触发滚动";
    else if (ring->route == WheelCancelled) gesture = @"已过滤";
    else if (sim.down) gesture = @"触控中";
    else if (s->cancelled) gesture = @"已过滤";
    else if (!sim.count) gesture = @"等待触控";
    else if (s->reach < .05) gesture = @"轻触 / 停留";
    label(gesture,830,124,17,ink,NSFontWeightSemibold);
    number([NSString stringWithFormat:@"%u 点", sim.count],830,157,13,muted,NO);
    number([NSString stringWithFormat:@"增益  %.2f×", sim.count?sim.motion.gain:1.],
           830,183,13,muted,NO);

    box(NSMakeRect(660,258,288,276),14,panel);
    label(@"移动参数",680,273,16,ink,NSFontWeightSemibold);
    NSArray *titles = @[@"移动速度",@"加速度",@"平滑时间"];
    NSArray *values = @[[NSString stringWithFormat:@"%.0f pt / 直径",sim.tuning.speed],
                        [NSString stringWithFormat:@"+%.0f%%",100*sim.tuning.acceleration],
                        [NSString stringWithFormat:@"%.0f ms",sim.tuning.smoothingMS]];
    for (int i = 0; i < 3; i++) {
        label(titles[i],680,314 + 73*i,13,ink,NSFontWeightMedium);
        number(values[i],928,314 + 73*i,13,mint,YES);
    }
    box(NSMakeRect(24,543,924,48),12,panel);
    box(NSMakeRect(24,638,924,47),12,panel);
    label(@"长按复制",39,652,13,ink,NSFontWeightMedium);
    label(@"长按粘贴",260,652,13,ink,NSFontWeightMedium);
    double sinceMotion = NSProcessInfo.processInfo.systemUptime-tap.motionAt;
    NSString *tapInfo = centerEnabled && !tap.enabled ? @"实体单击 / 双击 · 轻点关" : tapStatus;
    if (tap.enabled && tap.motionAt > 0 && sinceMotion < tapStrictPeriod)
        tapInfo = sinceMotion < tapAfterMotion ? @"滑动保护中 · 暂停单击" : @"滑动保护中 · 仅快速轻点";
    label(tapInfo,594,547,12,tap.enabled ? mint : muted,NSFontWeightMedium);
    label(wheelStatus,594,568,12,wheel.enabled ? blue : muted,NSFontWeightMedium);
    number([NSString stringWithFormat:@"单击 %u   ·   区内确认 %u",postedClicks,confirmedClicks],
           928,547,12,ink,YES);
    number([NSString stringWithFormat:@"滚轮 %u   ·   区内确认 %u",postedUp+postedDown,receivedUp+receivedDown],
           928,568,12,ink,YES);
    if (pointer.enabled) {
        label(desktop ? @"跨应用操作中 · Esc 急停 · 空闲 5 分钟自动暂停" :
              trial ? @"外部测试窗口已锁定 · 按 Esc 停止并释放左键" :
              !drag.enabled && dragStatus ? dragStatus :
              @"Esc 停止并释放 · 失焦或超时自动停止",
              24,606,13,0xFFAB9C,NSFontWeightMedium);
        if (!receiver && !trial && !(dragStatus && !drag.enabled))
            number([NSString stringWithFormat:@"%.1f pt",observedDistance],348,606,12,mint,YES);
    } else if (paused) {
        label(@"已暂停 · 恢复预览后需手动开启输出",24,606,13,gold,NSFontWeightMedium);
    } else {
        label(demo ? @"离线示例   ·   无法开启真实光标" :
              centerStatus,24,606,12,centerVerified ? mint : gold,NSFontWeightRegular);
    }
}

#endif
- (void)connect {
    [self disconnect];
    paused = NO;
    [self centerCursor];
    int result = copyRemoteTouch(&device);
    if (result) {
        status = result == 2 ? @"未找到唯一 A2540" : @"触控服务不可用";
    } else {
        uintptr_t tag = atomic_fetch_add(&session, 1) + 1;
        atomic_store(&activeSource, (uintptr_t)device);
        MTRegisterContactFrameCallbackWithRefcon(device, onFrame, (void *)tag);
        int32_t err = MTDeviceStart(device, 0);
        if (err) {
            atomic_store(&activeSource, 0);
            MTUnregisterContactFrameCallback(device, onFrame);
            CFRelease(device);
            device = NULL;
            status = @"触控监听启动失败";
            fprintf(stderr, "MTDeviceStart failed: 0x%08x\n", (unsigned)err);
        } else {
            status = @"已连接 · 仅预览";
            puts("Ready: A2540 preview. Pointer OFF.");
            printf("Event posting access=%d AX=%d. Tap, wheel and drag OFF.\n",
                   CGPreflightPostEventAccess(),AXIsProcessTrusted());
        }
    }
    [self refreshSwitch];
}

- (void)disconnect {
    [self stopPointer];
    if (!device) return;
    atomic_store(&activeSource, 0);
    MTUnregisterContactFrameCallback(device, onFrame);
    int32_t err = MTDeviceStop(device);
    if (err) fprintf(stderr,"MTDeviceStop failed: 0x%08x\n",(unsigned)err);
    CFRelease(device);
    device = NULL;
    if (sim.down) cancelSimulation(&sim, "stopped");
    sim.blocked = false;
    status = @"连接中断";
    [self refreshSwitch];
    printf("Stopped: frames=%u finished=%u\n",received,completed);
}

- (void)consume:(ContactPrefix)c count:(size_t)n time:(double)t arrival:(double)arrival {
    if (paused) return;
    if (desktop.armed && !n && !sim.down && !sim.blocked && !pointer.yieldUntilLift &&
        !dragOutput.held) return;
    received++;
    lastInput = NSProcessInfo.processInfo.systemUptime;
    if (desktop.armed && (!n || c.state>=5 || c.state==0)) [self syncDesktop];
    if (n > 1) {
        [self yieldContact:"ambiguous"];
        cancelSimulation(&sim, "ambiguous");
    } else if (!n || c.state == 0 || (c.state >= 5 && c.state <= 7)) {
        if (hybrid.route==HybridCruise || hybrid.route==HybridBrake)
            printf("Cruise lift, total=%.0fpt\n",cruiseTravel);
        hybrid=(HybridMotion){0};
        BOOL report = sim.down || sim.blocked;
        BOOL validLift = !n || (c.state == 5 && c.path == sim.contact);
        BOOL deliver = nativeActive && receiver.running && dragOutput.held && validLift &&
            sim.down && !sim.blocked && !pointer.yieldUntilLift && !modifiersHeld() &&
            pointerAllowed(&pointer,lastInput,[self foreground]) &&
            lastInput >= arrival && lastInput-arrival <= .10 &&
            t >= sim.stroke.time && t-sim.stroke.time <= .12;
        if (deliver) promise.value = marker;
        BOOL released = [dragOutput releaseFor:"lift"];
        [escape setDragging:NO];
        if (object.phase && report) {
            if (released && object.phase==ObjectLive) [self checkObjectResult];
            object=(ObjectDrag){0};
        }
        if (nativeActive && report) {
            cleanLift = deliver && released;
            if (!cleanLift) promise.value = nil;
        }
        if (report && drag.enabled) {
            if (!desktop.armed || released) printf("Drag contact: route=%d release=%d samples=%u duration=%.0fms reach=%.3f travel=%.3f\n",
                   drag.route,released,sim.count,1000*(sim.count ? t-sim.stroke.startTime :
                                                       fmax(0,arrival-contactArrival)),
                   sim.stroke.reach,sim.stroke.travel);
            if (released) dragStatus = @"已抬指 · 左键已释放";
            else if (drag.route == DragReady || drag.route == DragPending)
                dragStatus = @"未拖拽 · 没有按下左键";
            else dragStatus = @"圆心轻放 · 就绪后滑动";
            dragLift(&drag,lastInput);
        }
        if (report && tap.enabled)
            [self finishTapAt:t arrival:arrival validLift:validLift];
        if (report && !pointer.enabled && wheelPreview.rimStart && sim.count) {
            printf("Wheel preview: arc=%+.1f up=%u down=%u startR=%.3f minR=%.3f route=%d\n",
                   wheelPreview.angle,wheelPreview.up,wheelPreview.down,
                   wheelPreview.startRadius,wheelPreview.minRadius,wheelPreview.route);
        }
        if (report && wheel.enabled) {
            if (!desktop.armed || wheel.up || wheel.down) printf("Wheel contact: rim=%d arc=%+.1f up=%u down=%u moves=%u clicks=%u "
                   "startR=%.3f minR=%.3f route=%d\n",
                   wheel.rimStart,wheel.angle,wheel.up,wheel.down,
                   requestedMoves-movesAtStart,postedClicks-clicksAtStart,
                   wheel.startRadius,wheel.minRadius,wheel.route);
            if (wheel.route == WheelActive) wheelStatus = @"已抬指 · 滚动停止";
            else if (wheel.route == WheelPending) wheelStatus = @"外圈短触已过滤";
            if (wheel.rimStart && wheel.route != WheelPointer) {
                sim.motion = (Motion){.cursor=sim.origin,.target=sim.origin};
            }
        }
        const WheelGate *result = pointer.enabled ? &wheel : &wheelPreview;
        if (pointer.enabled) pointerLift(&pointer);
        liftSimulation(&sim);
        if (report && sim.count && result->route == WheelActive) {
            sim.lastTurn = -result->angle;
            sim.result = result->direction > 0 ? Counterclockwise : Clockwise;
        }
        wheelLift(&wheel);
        if (report && trial.armed) [self refreshTrialState];
        if (report) completed++;
        if (report && !desktop.armed) {
            printf("  system pointer=%s requests=%u observed=%u\n",
                   pointer.enabled ? "on" : "off", requestedMoves, observedMoves);
            printf("#%u n=%u %s dx=%+.3f dy=%+.3f travel=%.1fpt scroll=%+.1fpt turn=%+.1fdeg "
                   "gain=%.2f settings=%.0f/%.2f/%.0f\n",
                   completed, sim.count, sim.stroke.cancelled ?: gestureNames[sim.result],
                   sim.stroke.x-sim.stroke.x0,sim.stroke.y-sim.stroke.y0,sim.motion.distance,
                   sim.lastScroll,sim.lastTurn,sim.motion.gain,sim.tuning.speed,
                   sim.tuning.acceleration,sim.tuning.smoothingMS);
            if (sim.count) {
                // Same points, origin and speed. Compare without disturbing
                // the live cursor. Flag any path limited by the board edges.
                Simulation replay = sim;
                retune(&replay, (Tuning){sim.tuning.speed, 0, 0});
                double plain = replay.motion.distance;
                retune(&replay, (Tuning){sim.tuning.speed, sim.tuning.acceleration, 0});
                printf("  plain=%.1f accelerated=%.1f smoothed=%.1f pt boundary=%s\n",
                       plain,replay.motion.distance,sim.motion.distance,sim.motion.clipped ? "yes" : "no");
            }
        }
    } else if (c.state == 3 || c.state == 4) {
        if (!sim.down) {
            contactArrival = arrival;
            movesAtStart = requestedMoves;
            clicksAtStart = postedClicks;
        }
        DragRoute previous = drag.route;
        StickDirection direction = drag.stick.direction;
        double limit = previous == DragActive ? dragLimit(&drag) :
            (hybrid.route==HybridCruise || hybrid.route==HybridBrake) ? 8. : 5.;
        touchSimulationWithLimit(&sim, (Sample){c.x,c.y,t}, c.path, limit);
        if (!pointer.enabled && sim.down) {
            // Preview only the geometry. No desktop reads, output events or
            // changes to the state used when real pointer control is armed.
            if (sim.count == 1) wheelPreview = (WheelGate){.enabled=true};
            PointerTest sample = {.enabled=true, .samples=sim.count};
            (void)wheelStep(&wheelPreview,&sim,&sample,(Position){0},false);
        }
        [self moveIfArmed:arrival];
        if (trial.armed && (drag.route != previous || drag.stick.direction != direction))
            [self refreshTrialState];
    } else if (sim.down) {
        [self yieldContact:"lost"];
        cancelSimulation(&sim, "lost");
    }
    if (!desktop.armed) self.needsDisplay = YES;
}

- (void)tick {
#ifndef VR_DEV_MOUSE
    if (stopping) { [NSApp terminate:nil]; return; }
#endif
    if (!device) return;
    [self checkCenterStatus];
    if (!device) return;
    if (trial) [self updateTrial];
    if (!device) return; // An expired target can detach the listener above.
    double now = NSProcessInfo.processInfo.systemUptime;
    if (now - lastCheck > 1 && !tap.enabled && !pointer.enabled) {
        lastCheck = now;
        BOOL allowed = CGPreflightPostEventAccess();
        NSString *message = allowed ? @"轻点单击已关闭 · 权限就绪" : @"需在「辅助功能」中允许 A2540-Test";
        if (![tapStatus isEqualToString:message]) {
            tapStatus = message;
            printf("Event posting access=%d. Tap OFF.\n",allowed);
            self.needsDisplay = YES;
        }
    }
    if (pointer.enabled) {
        if (receiver && !receiver.running) {
            [self stopPointer];
            status = @"接收端退出 · 已停止";
        }
        if (!pointerAllowed(&pointer, NSProcessInfo.processInfo.systemUptime, [self foreground]))
            [self stopPointer];
        if (drag.route == DragActive && (!dragOutput.held || !CGPreflightPostEventAccess()))
            [self yieldContact:"watchdog-or-access"];
        if (!desktop.armed || (canvasFrame!=received && now>=nextCanvasUpdate &&
            (self.window.occlusionState & NSWindowOcclusionStateVisible))) {
            nextCanvasUpdate=now+1.;
            canvasFrame=received;
            self.needsDisplay = YES;
        }
    }
    if (sim.down && NSProcessInfo.processInfo.systemUptime - lastInput > .4) {
        [self yieldContact:"timeout"];
        cancelSimulation(&sim, "timeout");
        self.needsDisplay = YES;
    }
    // A stale service is never replaced automatically by another pad.
    if (device && !isRemoteTouch(device)) {
        centerVerified=NO;
        centerStatus=@"遥控器连接中断 · 请重新检测";
        [self disconnect];
    }
}
#ifndef VR_DEV_MOUSE
- (void)windowWillClose:(NSNotification *)note {
    (void)note;
    [self stopPointer];
    [NSApp terminate:nil];
}
#endif
@end

#include "a2540-center-ui.h"
#include "a2540-object-ui.h"
#include "a2540-trial-ui.h"

// Copy only this contact while the private callback's buffer is valid.
// AppKit, tuning and simulation state belong to the main thread.
static void onFrame(Device source, const void *data, size_t n, double t, size_t frame, void *tag) {
    (void)frame;
    uintptr_t token = (uintptr_t)tag, sender = (uintptr_t)source;
    if (!sender || token != atomic_load(&session) || sender != atomic_load(&activeSource)) return;
    double arrival = NSProcessInfo.processInfo.systemUptime;
    ContactPrefix c = {0};
    if (n == 1 && data) memcpy(&c, data, sizeof c);
    else if (n) n = 2;
    // The AppKit drag tracker may enter a nested event-tracking loop.
    CFRunLoopPerformBlock(CFRunLoopGetMain(), kCFRunLoopCommonModes, ^{
        if (token == atomic_load(&session) && sender == atomic_load(&activeSource))
            [viewer consume:c count:n time:t arrival:arrival];
    });
    CFRunLoopWakeUp(CFRunLoopGetMain());
}
