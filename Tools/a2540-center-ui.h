// Only read the A2540 mapping switch. Never change another program's
// configuration, take the interface exclusively or suppress Return.
static BOOL otherCenterMapping(void) {
    for (NSString *domain in @[@"local.simaqingfeng.vRemote.dev",@"local.simaqingfeng.vRemote",@"vRemote"]) {
#ifdef VR_DEV_MOUSE
        // This process owns its own mapped button route. A stale legacy
        // preference alone does not identify a running second process.
        if ([domain isEqual:NSBundle.mainBundle.bundleIdentifier]) continue;
        if ([domain isEqual:@"vRemote"]) continue;
#endif
        if (!CFPreferencesGetAppBooleanValue(CFSTR("remoteMappingEnabled.siriRemote2"),
                                              (__bridge CFStringRef)domain,NULL)) continue;
        if ([domain isEqualToString:@"vRemote"] ||
            [NSRunningApplication runningApplicationsWithBundleIdentifier:domain].count) return YES;
    }
    return NO;
}

static BOOL returnPressed(void) {
    return CGEventSourceKeyState(kCGEventSourceStateCombinedSessionState,36) ||
           CGEventSourceKeyState(kCGEventSourceStateCombinedSessionState,76);
}

@implementation Simulator (CenterTesting)
- (void)failCenter:(NSString *)reason {
    if (checkingCenter) {
        [remoteKeys close];
        remoteKeys=nil;
    }
    checkingCenter=centerVerified=centerEnabled=NO;
    center=(CenterPress){0};
    centerStatus=reason;
    printf("Center disabled: %s\n",reason.UTF8String);
    if (pointer.enabled) [self pauseInput];
    [self refreshSwitch];
}
- (void)localReturn {
    if (checkingCenter || (centerEnabled && center.down))
        [self failCenter:@"检测到回车冲突 · 未开启实体单击"];
}
- (void)detectCenter {
    if (checkingCenter) { [self failCenter:@"已取消检测"]; return; }
    if (trial || pointer.enabled || receiver || ![self foreground] || sim.down || sim.blocked ||
        !isRemoteTouch(device)) return;
    if (otherCenterMapping() || returnPressed()) {
        [self failCenter:@"已有按键映射或回车按下 · 实体单击关闭"];
        return;
    }
    checkingCenter=YES;
    centerVerified=NO;
    probeDeadline=NSProcessInfo.processInfo.systemUptime+45;
    probeQuiet=0;
    center=(CenterPress){0};
    [self.window makeFirstResponder:nil];
    __weak Simulator *weakSelf=self;
    remoteKeys=[RemoteButtons new];
    if (![remoteKeys openCopy:0 paste:0 center:YES changed:^(HoldAction action,int value,double age) {
        Simulator *v=weakSelf;
        if (!v || !v->checkingCenter) return;
        if (action!=CenterButton) { [v failCenter:@"按键接口断开 · 请重新检测"]; return; }
        [v onCenter:value age:age];
    }]) {
        [self failCenter:@"按键不可用或已被占用 · 实体单击关闭"];
        return;
    }
    centerStatus=@"只读检测中 · 在本窗口按一下实体圆心后松开";
    puts("Center probe ready. No mouse output.");
    [self refreshSwitch];
}
- (void)checkCenterStatus {
    double now=NSProcessInfo.processInfo.systemUptime;
    if (checkingCenter) {
        if (![self foreground] || otherCenterMapping() || returnPressed()) {
            [self failCenter:@"检测中断或有映射冲突 · 实体单击关闭"];
        } else if (now>=probeDeadline) {
            [self failCenter:@"未收到完整圆心按键 · 请检查占用后重试"];
        } else if (probeQuiet && now>=probeQuiet && !center.down) {
#ifdef VR_DEV_MOUSE
            if (sim.down || sim.blocked || competingInput()) return;
#endif
            [remoteKeys close];
            remoteKeys=nil;
            center=(CenterPress){0};
            checkingCenter=NO;
            centerVerified=YES;
            centerStatus=@"圆心已通过 · 后台按 1 秒右键，轻放就绪后拖动";
            puts("Center probe passed: clean FB 0C:80, no local Return observed.");
            [self refreshSwitch];
        }
    } else if (centerEnabled && center.down) {
        if (returnPressed()) {
            [self failCenter:@"检测到回车冲突 · 请重新检测"];
        } else if (now-center.began>(desktop ? 4.5 : 2.)) {
            [self failCenter:@"圆心按住过久或未收到释放 · 请重新检测"];
        } else if (now-center.began>(desktop ? 1.61 : .65) || competingInput() ||
                   !sameCursor(center.point,desktopCursor())) cancelCenter(&center);
    }
}
- (void)onCenter:(int)value age:(double)age {
    if (!checkingCenter && !centerEnabled) return;
    if (otherCenterMapping() || returnPressed()) {
        [self failCenter:@"检测到映射或回车冲突 · 实体单击关闭"];
        return;
    }
    double now=NSProcessInfo.processInfo.systemUptime, stamp=now-age;
    BOOL fresh=age>=0 && age<=.15 && !competingInput() && !escapeDown();
    if (checkingCenter) {
        if (value==1) probeQuiet=0;
        int click=centerChange(&center,value,stamp,(Position){0},1,NSEvent.doubleClickInterval,
                               fresh && [self foreground] && stamp>=probeDeadline-45);
        if (click) probeQuiet=now+.35;
        printf("Center probe value=%d eligible=%d complete=%d\n",value,center.eligible,click);
        return;
    }
    if (!pointer.enabled || !device || paused || stopping || (value!=0 && value!=1)) return;
    if ((value==1 && center.down) || (value==0 && !center.down)) return;
    [self syncDesktop];
    BOOL busy=receiver || dragOutput.held || drag.route==DragActive || wheel.route==WheelActive ||
        hybrid.route==HybridCruise || sim.blocked || hold.pressed;
    hold.pending=HoldNone;
    [self yieldContact:"physical-button"];
    blockTouchUntil=now+.12;
    Position p=desktopCursor();
    CGPoint pt=CGPointMake(p.x,p.y);
    NSInteger target=windowAtCursor(pt);
    BOOL own=NO, menu=NO;
    BOOL valid=fresh && !busy && stamp>=pointer.started+.4 &&
        pointerAllowed(&pointer,now,[self foreground]) && !escape.tripped;
    if (desktop) {
        if (value==1) [desktop startTouch:pt];
        menu=[desktop menuAt:target];
        valid=valid && stamp>=desktop.settleUntil && (menu || [desktop canTap:pt]);
    } else {
        valid=valid && [self outputTargetAllowed:&own] && (trial || own);
    }
    int count=centerChangeMode(&center,value,stamp,p,target,NSEvent.doubleClickInterval,valid,
                               desktop.armed && !menu);
    if (value==1) {
        printf("Center down eligible=%d busy=%d\n",center.eligible,busy);
        if (desktop) { keyNoticeUntil=0; [self refreshTrialState]; }
        return;
    }
    BOOL allowed=count && centerVerified && centerEnabled && isRemoteTouch(device) &&
        CGPreflightPostEventAccess() && AXIsProcessTrusted() &&
        (!trial || [trial checkWindow:YES]) &&
        (!desktop || (menu ? [desktop menuAt:target] : [desktop canTap:pt])) &&
        pointerAllowed(&pointer,NSProcessInfo.processInfo.systemUptime,[self foreground]) &&
        (!desktop || (stamp>=desktop.settleUntil && [desktop front])) &&
        windowAtCursor(pt)==target && NSProcessInfo.processInfo.systemUptime-stamp<=.15 &&
        !returnPressed() && !escape.tripped && !escapeDown() && !competingInput() &&
        sameCursor(p,desktopCursor());
    if (count==CenterRight)
        allowed=allowed && desktop.armed && !menu && [desktop contains:pt] &&
            ordinaryOwner(target)==desktop.currentPID && [desktop front] &&
            !escape.tripped && !escapeDown() && NSProcessInfo.processInfo.systemUptime-stamp<=.15;
    BOOL sent=allowed && postClick(p,escape,count);
    if (sent) {
        if (count==CenterRight) {
            rightClicks++;
            desktop.menuOwner=desktop.currentPID;
            desktop.menuUntil=now+12;
            printf("Right click #%u sent, no left click.\n",rightClicks);
        } else {
            desktop.menuUntil=0;
            postedClicks++;
            centerClicks++;
            if (count==2) doubleClicks++;
        }
        pointerActivity(&pointer,now);
        tap.readyAt=fmax(tap.readyAt,now+.25);
    } else cancelCenter(&center);
    keyNotice=!sent ? @"实体按键已过滤" : count==CenterRight ? @"已发送右键 · Esc 退出并暂停" :
        count==2 ? @"实体双击" : @"实体单击";
    keyNoticeUntil=now+.8;
    printf("Center up duration=%.0fms count=%d sent=%d\n",1000*(stamp-center.began),count,sent);
    [self refreshTrialState];
    if (!desktop.armed) self.needsDisplay=YES;
}
@end
