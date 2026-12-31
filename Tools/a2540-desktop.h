// Stage 10. Motion may cross windows. A click, scroll or selection is
// bound to the window under the pointer at contact start. A shortcut is
// also bound to the focused app, window and control at key-down.
#ifndef A2540_DESKTOP_H
#define A2540_DESKTOP_H
#import <Carbon/Carbon.h>

static BOOL ordinaryTarget(NSRunningApplication *app) {
    if (!app || app.terminated || app.processIdentifier<=0 ||
        app.processIdentifier==getpid() || app.activationPolicy!=NSApplicationActivationPolicyRegular)
        return NO;
    NSString *identifier=app.bundleIdentifier;
    return ![identifier isEqual:@"com.apple.loginwindow"] &&
           ![identifier isEqual:@"com.apple.SecurityAgent"] &&
           ![identifier isEqual:@"com.apple.systempreferences"];
}

static NSInteger windowAtCursor(CGPoint p) {
    if (!isfinite(p.x) || !isfinite(p.y)) return 0;
    return [NSWindow windowNumberAtPoint:fromQuartz(p) belowWindowWithWindowNumber:0];
}

static pid_t windowOwnerAtLayer(NSInteger number, int layer, CGRect *bounds) {
    if (number<=0) return 0;
    NSArray *windows=CFBridgingRelease(CGWindowListCopyWindowInfo(
        kCGWindowListOptionIncludingWindow,(CGWindowID)number));
    NSDictionary *hit=windows.firstObject;
    if (!hit || [hit[(__bridge id)kCGWindowLayer] intValue]!=layer) return 0;
    if (bounds && (!hit[(__bridge id)kCGWindowBounds] ||
        !CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)hit[(__bridge id)kCGWindowBounds],bounds)))
        return 0;
    pid_t owner=[hit[(__bridge id)kCGWindowOwnerPID] intValue];
    return owner>0 && ordinaryTarget([NSRunningApplication runningApplicationWithProcessIdentifier:owner])
        ? owner : 0;
}
static pid_t ordinaryOwner(NSInteger number) { return windowOwnerAtLayer(number,0,NULL); }

static BOOL safeSessionApp(NSRunningApplication *app) {
    return !IsSecureEventInputEnabled() && ![app.bundleIdentifier isEqual:@"com.apple.loginwindow"] &&
           ![app.bundleIdentifier isEqual:@"com.apple.SecurityAgent"];
}

static BOOL freeDragRegion(BOOL finder, CGRect frame, CGPoint p) {
    if (!CGRectContainsPoint(frame,p) || frame.size.width<120 || frame.size.height<55)
        return NO;
    if (finder) return YES;
    // Other apps retain axis locking in the document. Only the upper
    // title strip, clear of the traffic lights and resize edges, qualifies.
    return p.y>=CGRectGetMinY(frame)+3 && p.y<=CGRectGetMinY(frame)+42 &&
        p.x>=CGRectGetMinX(frame)+78 && p.x<=CGRectGetMaxX(frame)-12;
}

@interface DesktopTrial : AppTrial {
    NSInteger contactWindow, keyWindow;
    pid_t contactOwner, keyOwner;
    id keyFocus, keyDocument;
}
@property(nonatomic) pid_t currentPID;
@property(nonatomic) double settleUntil, nextReport;
@property(nonatomic) unsigned switches;
@property(nonatomic) double menuUntil;
@property(nonatomic) pid_t menuOwner;
- (BOOL)menuAt:(NSInteger)number;
- (NSInteger)freeDragWindow:(CGPoint)p;
- (void)startTouch:(CGPoint)p;
- (BOOL)canTap:(CGPoint)p;
- (BOOL)beginKeyAt:(CGPoint)p;
- (void)clearKey;
- (BOOL)keyAt:(CGPoint)p;
@end

@implementation DesktopTrial
- (instancetype)init {
    if (!(self=[super initWithKind:TrialText])) return nil;
    self.stick=YES;
    return self;
}
- (BOOL)open { return YES; } // No app or document is opened automatically.
- (BOOL)front {
    NSRunningApplication *app=NSWorkspace.sharedWorkspace.frontmostApplication;
    return ordinaryTarget(app) && app.processIdentifier==_currentPID;
}
- (BOOL)checkWindow:(BOOL)force {
    (void)force;
    // Foreground changes cancel a stroke, not the whole session. Secure
    // input and the login window, on the other hand, disarm everything.
    return safeSessionApp(NSWorkspace.sharedWorkspace.frontmostApplication);
}
- (BOOL)menuAt:(NSInteger)number {
    return _menuOwner>0 && _menuOwner==_currentPID && _menuUntil>NSProcessInfo.processInfo.systemUptime &&
        [self front] && windowOwnerAtLayer(number,CGWindowLevelForKey(kCGPopUpMenuWindowLevelKey),NULL)==_menuOwner;
}
- (void)startTouch:(CGPoint)p {
    contactWindow=windowAtCursor(p);
    contactOwner=ordinaryOwner(contactWindow);
}
- (BOOL)canTap:(CGPoint)p {
    // A deliberate tap may activate a different normal app. A wheel or
    // drag requires the original window to belong to the foreground app.
    return contactOwner>0 && contactWindow>0 && [self front] &&
           contactWindow==windowAtCursor(p) && ordinaryOwner(contactWindow)==contactOwner;
}
- (BOOL)contains:(CGPoint)p {
    return contactOwner>0 && contactOwner==_currentPID && contactWindow>0 &&
           [self front] && contactWindow==windowAtCursor(p);
}
- (NSInteger)freeDragWindow:(CGPoint)p {
    if (![self contains:p]) return 0;
    CGRect bounds;
    if (windowOwnerAtLayer(contactWindow,0,&bounds)!=contactOwner) return 0;
    NSRunningApplication *owner=[NSRunningApplication runningApplicationWithProcessIdentifier:contactOwner];
    BOOL finder=[owner.bundleIdentifier isEqualToString:@"com.apple.finder"];
    if (!freeDragRegion(finder,bounds,p)) return 0;
    // Read the role only, once per dwell. Keep text selection for edits,
    // including renaming in Finder. Never read the text or window title.
    AXUIElementRef app=AXUIElementCreateApplication(contactOwner);
    if (!app) return 0;
    AXUIElementSetMessagingTimeout(app,.04);
    AXUIElementRef hit=NULL;
    AXError err=AXUIElementCopyElementAtPosition(app,p.x,p.y,&hit);
    CFRelease(app);
    if (!hit) return finder ? contactWindow : 0;
    AXUIElementSetMessagingTimeout(hit,.04);
    id role=err==kAXErrorSuccess ? trialAttribute(hit,kAXRoleAttribute) : nil;
    CFRelease(hit);
    if ([@[@"AXTextField",@"AXTextArea",@"AXComboBox",@"AXSearchField",@"AXButton",
           @"AXPopUpButton",@"AXSlider",@"AXScrollBar"] containsObject:role ?: @""]) return 0;
    if (!finder && ![@[@"AXWindow",@"AXToolbar",@"AXGroup",@"AXStaticText",@"AXSplitGroup"]
                       containsObject:role ?: @""]) return 0;
    return contactWindow;
}
- (void)clearKey {
    keyFocus=nil; keyDocument=nil;
    keyWindow=0; keyOwner=0;
}
- (BOOL)verifyFocus:(BOOL)capture {
    if (![self front] || ![self checkWindow:YES] || keyOwner!=_currentPID || keyOwner<=0) return NO;
    AXUIElementRef app=AXUIElementCreateApplication(keyOwner);
    if (!app) return NO;
    AXUIElementSetMessagingTimeout(app,.05);
    id doc=trialAttribute(app,kAXFocusedWindowAttribute);
    id focus=trialAttribute(app,kAXFocusedUIElementAttribute);
    CFRelease(app);
    if (!doc || !focus || CFGetTypeID((__bridge CFTypeRef)focus)!=AXUIElementGetTypeID() ||
        CFGetTypeID((__bridge CFTypeRef)doc)!=AXUIElementGetTypeID()) return NO;
    AXUIElementRef element=(__bridge AXUIElementRef)focus;
    AXUIElementSetMessagingTimeout(element,.05);
    if ([trialAttribute(element,kAXSubroleAttribute) isEqual:(__bridge NSString *)kAXSecureTextFieldSubrole])
        return NO;
    AXUIElementRef windowRef=(__bridge AXUIElementRef)doc;
    AXUIElementSetMessagingTimeout(windowRef,.05);
    if ([trialAttribute(windowRef,kAXModalAttribute) boolValue]) return NO;
    // Confirm that the window under the pointer is the focused window,
    // even in an application with several open documents.
    CGRect rect;
    if (!trialRect(windowRef,&rect)) return NO;
    CGPoint point=CGPointMake(CGRectGetMidX(rect),CGRectGetMidY(rect));
    if (windowAtCursor(point)!=keyWindow) return NO;
    if (capture) {
        keyDocument=doc;
        keyFocus=focus;
    }
    return [keyDocument isEqual:doc] && [keyFocus isEqual:focus] && [self front];
}
- (BOOL)beginKeyAt:(CGPoint)p {
    [self clearKey];
    keyWindow=windowAtCursor(p);
    keyOwner=ordinaryOwner(keyWindow);
    return [self verifyFocus:YES];
}
- (BOOL)keyAt:(CGPoint)p {
    return keyFocus && keyOwner==_currentPID && [self front] && keyWindow==windowAtCursor(p) &&
        [self checkWindow:YES];
}
- (pid_t)stickTarget {
    return self.armed && keyFocus && [self verifyFocus:NO] ? keyOwner : 0;
}
@end
#endif
