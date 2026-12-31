// Stage 9. Only generated, named fixtures in a specific foreground app can
// accept remote input. Never enumerate other windows, files, or page content.
#ifndef A2540_APP_TRIAL_H
#define A2540_APP_TRIAL_H
#import <ApplicationServices/ApplicationServices.h>
#import <Cocoa/Cocoa.h>

typedef NS_ENUM(NSInteger, TrialKind) { TrialFinder, TrialSafari, TrialText };
static NSString *trialName(TrialKind kind) {
    return (@[@"Finder",@"Safari",@"文本编辑"])[kind];
}
#ifndef VR_DEV_MOUSE
static NSString *trialBundle(TrialKind kind) {
    return (@[@"com.apple.finder",@"com.apple.Safari",@"com.apple.TextEdit"])[kind];
}

static NSURL *makeTrialFile(TrialKind kind, NSString *mark, BOOL stick, NSError **error) {
    NSURL *root = [[NSURL fileURLWithPath:NSTemporaryDirectory()] URLByAppendingPathComponent:mark];
    if (![NSFileManager.defaultManager createDirectoryAtURL:root withIntermediateDirectories:NO
            attributes:@{NSFilePosixPermissions:@0700} error:error]) return nil;
    if (kind == TrialFinder) {
        for (int i=1;i<=96;i++) {
            NSString *name = [NSString stringWithFormat:@"A2540  %03d.txt",i];
            if (![@"A2540 · 临时选择测试\n" writeToURL:[root URLByAppendingPathComponent:name]
                   atomically:YES encoding:NSUTF8StringEncoding error:error]) return nil;
        }
        return root;
    }
    NSString *ext = kind == TrialSafari ? @"html" : @"txt";
    NSURL *file = [root URLByAppendingPathComponent:[mark stringByAppendingPathExtension:ext]];
    NSMutableString *body = [NSMutableString new];
    if (kind == TrialSafari) {
        NSURL *template = [NSBundle.mainBundle URLForResource:@"A2540-Page" withExtension:@"html"];
        if (!template) return nil;
        NSString *page = [NSString stringWithContentsOfURL:template encoding:NSUTF8StringEncoding error:error];
        if (!page) return nil;
        if (stick) page=[page stringByReplacingOccurrencesOfString:@"<!-- paste sample -->"
            withString:@"<textarea placeholder='跨应用粘贴测试 · 在这里轻点后长按 TV' autocomplete='off' spellcheck='false' style='display:block;width:100%;margin-top:14px;padding:12px;font:inherit;user-select:text'></textarea>"];
        [body appendString:[page stringByReplacingOccurrencesOfString:@"__MARK__" withString:mark]];
    } else if (stick) {
        for (int i=1;i<=180;i++)
            [body appendFormat:@"%03d　从这里开始向右选字，指尖保持偏移，观察选区能否越过第六个字。回到起点暂停，抬指结束。\n",i];
    } else {
        for (int i=1;i<=180;i++)
            [body appendFormat:@"%03d    A2540     轻点定位光标     从这里向右选择几个字     沿外圈滚动到下一行\n\n",i];
    }
    return [body writeToURL:file atomically:YES encoding:NSUTF8StringEncoding error:error] ? file : nil;
}

// All coordinates below are in Quartz screen points with +Y down. Exclude
// chrome, the Finder sidebar, edges and scrollbars. AX is only used to
// check the selected app's focused window, never to synthesize an action.
static CGRect trialBody(TrialKind kind, CGRect frame) {
    CGFloat top = kind==TrialSafari ? 156 : kind==TrialFinder ? 100 : 80;
    CGFloat left = kind==TrialFinder ? fmax(225,frame.size.width*.34) : 22;
    if (frame.size.width < left+145 || frame.size.height < top+125) return CGRectZero;
    return CGRectMake(frame.origin.x+left,frame.origin.y+top,
                      frame.size.width-left-28,frame.size.height-top-38);
}
static inline BOOL withinTrial(CGRect body, CGPoint point, NSInteger window, NSInteger top) {
    return window>0 && top==window && isfinite(point.x) && isfinite(point.y) &&
        CGRectContainsPoint(body,point);
}

#endif
static id trialAttribute(AXUIElementRef object, CFStringRef key) {
    CFTypeRef val = NULL;
    if (!object || AXUIElementCopyAttributeValue(object,key,&val)!=kAXErrorSuccess) return nil;
    return CFBridgingRelease(val);
}
static BOOL trialRect(AXUIElementRef win, CGRect *frame) {
    id pos = trialAttribute(win,kAXPositionAttribute), size = trialAttribute(win,kAXSizeAttribute);
    return pos && size && CFGetTypeID((__bridge CFTypeRef)pos)==AXValueGetTypeID() &&
        CFGetTypeID((__bridge CFTypeRef)size)==AXValueGetTypeID() &&
        AXValueGetValue((__bridge AXValueRef)pos,kAXValueTypeCGPoint,&frame->origin) &&
        AXValueGetValue((__bridge AXValueRef)size,kAXValueTypeCGSize,&frame->size);
}
static NSPoint fromQuartz(CGPoint point) {
    return NSMakePoint(point.x,NSMaxY(NSScreen.screens.firstObject.frame)-point.y);
}

@interface AppTrial : NSObject {
    NSString *mark;
    pid_t pid;
    NSInteger window;
    CGRect frame, body;
    AXUIElementRef ax;
    double lastCheck;
    NSInteger lastC, lastD, lastW;
    const char *lastFailure;
}
@property(nonatomic,readonly) TrialKind kind;
@property(nonatomic,readonly) double opened;
@property(nonatomic) BOOL ready, armed, stick;
@property(nonatomic) unsigned drags, steps;
@property(nonatomic) unsigned left, right, up, down, neutralFrames;
- (pid_t)stickTarget;
- (instancetype)initWithKind:(TrialKind)kind;
- (BOOL)open;
- (BOOL)front;
- (BOOL)checkWindow:(BOOL)force;
- (BOOL)contains:(CGPoint)point;
@end

@implementation AppTrial
- (instancetype)initWithKind:(TrialKind)kind {
    if (!(self=[super init])) return nil;
    _kind = kind;
    mark = [@"A2540-" stringByAppendingString:[NSUUID.UUID.UUIDString substringToIndex:8]];
    _opened = NSProcessInfo.processInfo.systemUptime;
    return self;
}
- (void)dealloc { if (ax) CFRelease(ax); }
- (BOOL)open {
#ifdef VR_DEV_MOUSE
    return NO;
#else
    NSError *error = nil;
    NSURL *file = makeTrialFile(_kind,mark,self.stick,&error);
    NSWorkspace *ws = NSWorkspace.sharedWorkspace;
    NSURL *app = [ws URLForApplicationWithBundleIdentifier:trialBundle(_kind)];
    if (!file || !app) {
        printf("Fixture unavailable: kind=%ld error=%ld\n",(long)_kind,(long)error.code);
        return NO;
    }
    printf("Opening fixture: kind=%ld marker=%s\n",(long)_kind,mark.UTF8String);
    if (_kind==TrialFinder) return [ws openURL:file];
    NSWorkspaceOpenConfiguration *config = [NSWorkspaceOpenConfiguration configuration];
    config.activates = YES;
    config.addsToRecentItems = NO;
    [ws openURLs:@[file] withApplicationAtURL:app configuration:config
        completionHandler:^(NSRunningApplication *appOpened, NSError *err) {
            if (!appOpened) printf("Target launch failed: %ld\n",(long)err.code);
        }];
    return YES;
#endif
}
#ifdef VR_DEV_MOUSE
- (BOOL)front { return NO; }
- (BOOL)checkWindow:(BOOL)force { return NO; }
- (BOOL)contains:(CGPoint)p { return NO; }
- (pid_t)stickTarget { return 0; }
#else
- (BOOL)front {
    NSRunningApplication *front = NSWorkspace.sharedWorkspace.frontmostApplication;
    return front && [front.bundleIdentifier isEqualToString:trialBundle(_kind)] &&
           (!pid || front.processIdentifier==pid);
}
- (BOOL)unavailable:(const char *)reason {
    if (!lastFailure || strcmp(reason,lastFailure)!=0)
        printf("Fixture check: %s\n",reason);
    lastFailure=reason;
    return NO;
}
- (BOOL)checkWindow:(BOOL)force {
    if (![self front]) return NO;
    double now = NSProcessInfo.processInfo.systemUptime;
    if (window && !force && now-lastCheck < .075) return YES;
    if (!ax) {
        pid = NSWorkspace.sharedWorkspace.frontmostApplication.processIdentifier;
        if (pid<=0 || ![self front]) return NO;
        ax = AXUIElementCreateApplication(pid);
        if (!ax) return NO;
        AXUIElementSetMessagingTimeout(ax,.06);
    }
    id focused = trialAttribute(ax,kAXFocusedWindowAttribute);
    if (!focused || CFGetTypeID((__bridge CFTypeRef)focused)!=AXUIElementGetTypeID())
        return [self unavailable:"no focused window"];
    AXUIElementRef win = (__bridge AXUIElementRef)focused;
    AXUIElementSetMessagingTimeout(win,.06);
    NSString *title = trialAttribute(win,kAXTitleAttribute);
    if (![title isKindOfClass:NSString.class] || ![title containsString:mark]) {
        NSString *document = trialAttribute(win,kAXDocumentAttribute);
        if (![document isKindOfClass:NSString.class] || ![document containsString:mark])
            return [self unavailable:"waiting for fixture title"];
    }
    CGRect rect = CGRectZero;
    if (!trialRect(win,&rect)) return [self unavailable:"unknown frame"];
    CGRect content = trialBody(_kind,rect);
    if (CGRectIsEmpty(content)) return [self unavailable:"window too small"];
    if (window) {
        if (!CGRectEqualToRect(rect,frame)) return [self unavailable:"frame changed"];
    } else {
        CGPoint center = CGPointMake(CGRectGetMidX(content),CGRectGetMidY(content));
        NSInteger top = [NSWindow windowNumberAtPoint:fromQuartz(center) belowWindowWithWindowNumber:0];
        if (top<=0) return [self unavailable:"no top window"];
        NSArray *info = CFBridgingRelease(CGWindowListCopyWindowInfo(kCGWindowListOptionIncludingWindow,
                                                                    (CGWindowID)top));
        NSDictionary *hit = info.firstObject;
        if ([hit[(__bridge id)kCGWindowOwnerPID] intValue]!=pid ||
            [hit[(__bridge id)kCGWindowLayer] intValue]!=0) return [self unavailable:"window covered"];
        CGRect bounds = CGRectZero;
        NSDictionary *value = hit[(__bridge id)kCGWindowBounds];
        if (!value || !CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)value,&bounds) ||
            !CGRectContainsRect(CGRectInset(bounds,-3,-3),content))
                return [self unavailable:"window bounds mismatch"];
        window=top;
        body=content;
        frame=rect;
        printf("Fixture matched: kind=%ld pid=%d window=%ld\n",(long)_kind,pid,(long)window);
    }
    if (_kind==TrialSafari && [title isKindOfClass:NSString.class] && [title hasPrefix:mark]) {
        long c=0,d=0,w=0;
        if (sscanf([title substringFromIndex:mark.length].UTF8String," C%ld D%ld W%ld",&c,&d,&w)==3 &&
            (c!=lastC || d!=lastD || w!=lastW)) {
            lastC=c; lastD=d; lastW=w;
            printf("Safari page receipt: clicks=%ld drags=%ld wheel-events=%ld\n",c,d,w);
        }
    }
    lastCheck=now;
    lastFailure=NULL;
    return [self front];
}
- (BOOL)contains:(CGPoint)p {
    if (!window || !CGRectContainsPoint(body,p)) return NO;
    NSInteger top=[NSWindow windowNumberAtPoint:fromQuartz(p) belowWindowWithWindowNumber:0];
    return withinTrial(body,p,window,top);
}
- (pid_t)stickTarget {
    if (!_armed || !_stick || _kind!=TrialText || ![self checkWindow:YES]) return 0;
    return pid;
}
#endif
@end
#endif
