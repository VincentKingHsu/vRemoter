#ifdef VR_DEV_MOUSE
#import "A2540Mouse.h"
#include "../../Tools/a2540-mouse-runtime.h"

// The app owns the session and the HUD, never a second NSApplication,
// simulator window or child process. No A2540 audio interface is opened.
@interface Simulator (DeveloperMode)
- (void)prepareMapped:(BOOL)mapped center:(BOOL)useCenter shortcuts:(BOOL)keys tap:(BOOL)touch;
- (void)poll;
- (BOOL)running;
- (BOOL)armed;
- (void)requestJointStart;
- (BOOL)readyForAuthorization;
- (BOOL)parked;
- (BOOL)parkForVoice;
- (void)suspendForAuthorization;
- (BOOL)startWithVoice;
- (void)cancelPark;
- (void)voiceActivity;
- (NSString *)message;
- (NSString *)summary;
- (void)otherButton:(BOOL)held;
- (BOOL)route:(HoldAction)key down:(BOOL)down age:(double)age;
@end

static BOOL anotherOwner(void) {
    return [NSRunningApplication runningApplicationsWithBundleIdentifier:@"local.vremoter.A2540Test"].count ||
        [NSRunningApplication runningApplicationsWithBundleIdentifier:@"local.simaqingfeng.vRemote.dev"].count>1 ||
        otherCenterMapping();
}

@implementation Simulator (DeveloperMode)
- (void)prepareMapped:(BOOL)mapped center:(BOOL)useCenter shortcuts:(BOOL)keys tap:(BOOL)touch {
    routedKeys=mapped;
    wantCenter=useCenter;
    wantShortcuts=keys;
    touchOption.state=touch ? NSControlStateValueOn : NSControlStateValueOff;
    if (anotherOwner()) { status=@"请先退出独立鼠标工具或其他按键映射程序"; return; }
    if (!AXIsProcessTrusted() || !CGPreflightPostEventAccess()) {
        status=@"请在辅助功能中允许 vRemote Dev";
        return;
    }
    [self connect];
    if (!device) return;
    if (!routedKeys && wantCenter) {
        [self detectCenter];
        if (!checkingCenter) [self pauseInput];
    } else {
        centerVerified=wantCenter && routedKeys;
        [self openTrial:desktopButton];
        if (!desktop) [self pauseInput];
    }
}
- (BOOL)running { return device && !paused && (checkingCenter || desktop); }
- (BOOL)armed { return [self running] && desktop.armed && pointer.enabled && !escape.tripped; }
- (void)requestJointStart {
    if ([self running] && !desktop.armed && !voiceStandby) jointStart=YES;
}
- (BOOL)readyForAuthorization {
    return jointStart && [self running] && desktop && !trial.armed && trial.ready &&
        trialPanel.visible && escapeVerified && escape && !escape.tripped && !escapeDown() &&
        !sim.down && !sim.blocked && !competingInput() && !otherKeyHeld && !center.down &&
        !hold.pressed && !NSApp.isActive && [desktop front] && [trial checkWindow:YES];
}
- (BOOL)parked { return voiceStandby && [self running] && escape && !escape.tripped; }
- (BOOL)parkForVoice {
    if (![self running] || !desktop || !escapeVerified || !escape || escape.tripped ||
        !trial.ready || !trialPanel.isVisible || escapeDown() || otherKeyHeld ||
        center.down || hold.pressed || !isRemoteTouch(device)) return NO;
    if (jointStart && ![self readyForAuthorization]) return NO;
    jointSession=jointStart;
    jointStart=NO;
    [self suspendForAuthorization];
    return YES;
}
- (void)suspendForAuthorization {
    // Keep only the verified device, panel and Esc monitor. There is no
    // output while authorizing and no automatic restart on a focus change.
    voiceStandby=YES;
    voiceParkedAt=NSProcessInfo.processInfo.systemUptime;
    trial.armed=NO;
    [self yieldContact:"terminal-auth"];
    if (pointer.enabled) pointerOff(&pointer);
    [remoteKeys close]; remoteKeys=nil;
    if (localInputWatch) [NSEvent removeMonitor:localInputWatch];
    localInputWatch=nil;
    [desktop clearKey];
    [self stopDrag]; [self stopWheel]; [self stopTaps];
    areaOnly.state=NSControlStateValueOff;
    centerEnabled=NO; center=(CenterPress){0}; hold=(ButtonHold){0};
    checkCopy=NO; keyNotice=nil; keyNoticeUntil=blockTouchUntil=0;
    trialArm.title=@"开启后台";
    trialArm.enabled=NO;
}
- (BOOL)startWithVoice {
    if (!voiceStandby || ![self running] || !trialPanel.isVisible || anotherOwner()) return NO;
    voiceStandby=NO;
    [self armTrial]; // same foreground, permissions, neutral input and Esc gates
    if ([self armed]) return YES;
    voiceStandby=YES;
    return NO;
}
- (void)cancelPark {
    if (voiceStandby) voiceParkedAt=NSProcessInfo.processInfo.systemUptime;
    voiceStandby=jointSession=jointStart=NO;
}
- (void)voiceActivity {
    // A real press counts as remote activity. Polls and standby do not.
    if ([self armed]) pointerActivity(&pointer,NSProcessInfo.processInfo.systemUptime);
}
- (void)poll {
    if (![self running]) return;
    if (checkingCenter && escapeDown()) { [self pauseInput]; return; }
    BOOL wasProbing=checkingCenter;
    [self tick];
    if (wasProbing && !checkingCenter && !paused && device) {
        if (centerVerified) [self openTrial:desktopButton];
        if (!desktop) [self pauseInput];
    }
    if (desktop && !trialPanel.visible) [self pauseInput];
}
- (NSString *)message {
    if (voiceStandby) return @"鼠标待命 · 就绪后按住 Siri";
    if (checkingCenter && probeQuiet) return @"检测圆心中 · 请完全抬指";
    if (checkingCenter) return @"保持本窗口在前台，短按一次实体圆心检测冲突";
    if (jointStart) return @"切到普通应用，按提示校验 Esc，松开后打开授权终端";
    if (desktop.armed) return @"鼠标已开启 · Esc 停止并释放左键";
    if (desktop) return @"切到目标应用，按浮条提示校验 Esc 并开启";
    if (escaped) return @"Esc 已停止 · 左键已释放";
    if (centerStatus && !centerVerified) return centerStatus;
    return paused ? @"鼠标已停止 · 已恢复原按键" : (status ?: @"鼠标已关闭");
}
- (NSString *)summary {
    return [NSString stringWithFormat:@"mapped=%d center=%d shortcuts=%d tap=%d moves=%u left=%u doubles=%u right=%u up=%u down=%u drags=%u esc=%d escUp=%d held=%d copies=%u pastes=%u",
        routedKeys,wantCenter,wantShortcuts,tap.enabled,observedMoves,centerClicks,doubleClicks,
        rightClicks,postedUp,postedDown,desktop ? desktop.drags : dragCount,escaped,escapedWhileHeld,dragOutput.held,copyCount,pasteCount];
}
- (void)otherButton:(BOOL)held {
    if (!routedKeys) return;
    otherKeyHeld=held;
    if (![self armed]) return;
    [self yieldContact:"mapped-button"];
    hold.pending=HoldNone;
    blockTouchUntil=NSProcessInfo.processInfo.systemUptime+.15;
}
- (BOOL)route:(HoldAction)key down:(BOOL)down age:(double)age {
    if (!routedKeys || ![self armed]) return NO;
    BOOL shortKey=!down && (key==HoldCopy || key==HoldPaste) && hold.pressed==(1u<<key) &&
        !otherKeyHeld && !center.down && age<=.25 && !escapeDown();
    double duration=NSProcessInfo.processInfo.systemUptime-age-hold.began;
    unsigned switches=desktop.switches;
    shortRelease=NO;
    [self buttonChanged:key value:down age:age];
    if (otherKeyHeld) { cancelCenter(&center); hold.pending=HoldNone; }
    // Use the same event clock as holdChange. A long, stale, interrupted or
    // overlapping hold must not fall through to an ordinary mapped action.
    return shortKey && [self armed] && !escapeDown() && !competingInput() &&
        switches==desktop.switches && duration>=0 && shortRelease;
}
@end

void VRMousePrepare(BOOL mapped, BOOL center, BOOL shortcuts, BOOL tap) {
    if (viewer) return;
    voiceMouseIdleStop=NO;
    viewer=[[Simulator alloc] initWithFrame:NSZeroRect];
    [viewer prepareMapped:mapped center:center shortcuts:shortcuts tap:tap];
}
void VRMouseSyncDesktop(void) { [viewer syncDesktop]; }
BOOL VRMouseParkForVoice(void) { return [viewer parkForVoice]; }
BOOL VRMouseStartWithVoice(void) { return [viewer startWithVoice]; }
void VRMouseCancelPark(void) { [viewer cancelPark]; }
void VRMouseVoiceActivity(void) { [viewer voiceActivity]; }
void VRMouseTick(void) { [viewer poll]; }
BOOL VRMouseRunning(void) { return [viewer running]; }
BOOL VRMouseArmed(void) { return [viewer armed]; }
void VRMouseRequestJointStart(void) { [viewer requestJointStart]; }
BOOL VRMouseReadyForAuthorization(void) { return [viewer readyForAuthorization]; }
BOOL VRMouseParked(void) { return [viewer parked]; }
BOOL VRMouseStoppedForIdle(void) { return voiceMouseIdleStop; }
NSString *VRMouseStatus(void) { return [viewer message] ?: @""; }
static NSString *lastSummary;
NSString *VRMouseSummary(void) { return [viewer summary] ?: lastSummary ?: @""; }
void VRMouseStop(void) {
    [viewer pauseInput];
    lastSummary=[viewer summary];
    viewer=nil;
}
void VRMouseSetSpeaking(BOOL speaking) {
    if (voiceHold==speaking) return;
    voiceHold=speaking;
    [viewer yieldContact:"siri-hold"];
}
void VRMouseOtherKey(BOOL held) { [viewer otherButton:held]; }
BOOL VRMousePress(int key, BOOL down, uint64_t timestamp) {
    mach_timebase_info_data_t scale;
    mach_timebase_info(&scale);
    uint64_t now=mach_absolute_time();
    double age=timestamp && timestamp<=now ? (now-timestamp)*(1e-9*scale.numer/scale.denom) : INFINITY;
    return [viewer route:(HoldAction)key down:down age:age];
}
#endif
