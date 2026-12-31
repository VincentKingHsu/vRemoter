// AppKit lifecycle for the isolated external tests. The ordinary foreground
// controls never enable these tests, and the panel does not take key focus.
@interface TrialPanel : NSPanel
@end
@implementation TrialPanel
- (BOOL)canBecomeKeyWindow { return NO; }
- (BOOL)canBecomeMainWindow { return NO; }
@end

@implementation Simulator (AppTesting)
- (void)syncDesktop {
    if (!desktop) return;
    [self syncDesktopPID:NSWorkspace.sharedWorkspace.frontmostApplication.processIdentifier];
}
- (void)syncDesktopPID:(pid_t)pid {
    if (desktop.currentPID==pid) return;
    desktop.currentPID=pid;
    desktop.menuUntil=0;
    if (!desktop.armed) return;
    // The old owner's input must end before the next owner can get input.
    [self yieldContact:"app-switch"];
    hold.pending=HoldNone;
    [desktop clearKey];
    double now=NSProcessInfo.processInfo.systemUptime;
    desktop.settleUntil=now+.5;
    protectAfterMotion(&tap,now);
    desktop.switches++;
    printf("Desktop switch #%u at %.1fs held=%d\n",desktop.switches,now-pointer.started,dragOutput.held);
}
- (void)resignApp {
    // Launching the fixture transfers focus before any output is enabled.
    if (desktop) { [self syncDesktop]; return; }
    if (!trial || trial.armed) [self stopPointer];
}
- (void)checkActiveApp {
    if (desktop) { [self syncDesktop]; return; }
    if (!trial.ready || [trial front]) return;
    if (trial.armed) {
        puts("App trial: another app activated while armed.");
        [self pauseInput];
    } else {
        trialArm.enabled=NO;
        trialInfo.stringValue=[NSString stringWithFormat:@"输出关闭 · 请返回 %@ 的测试内容",trialName(trial.kind)];
    }
}
- (void)endTrial {
#ifdef VR_DEV_MOUSE
    dragCount=trial.drags;
    escaped=trial.armed && escape.tripped;
    escapedWhileHeld=escaped && escape.releasedDrag;
#endif
    [dragOutput releaseFor:"trial-stop"];
    object=(ObjectDrag){0};
    if (desktop.armed) {
        double elapsed=NSProcessInfo.processInfo.systemUptime-pointer.started;
        double cpu=(double)(clock()-cpuStart)/CLOCKS_PER_SEC;
        printf("Stage12 OFF: right=%u objects=%u cpu=%.3fs avg=%.2f%% one-core\n",
               rightClicks,objectDrags,cpu,100*cpu/fmax(.001,elapsed));
    }
    if (desktop.armed)
        printf("Desktop OFF: elapsed=%.1fs switches=%u held=%d\n",
               NSProcessInfo.processInfo.systemUptime-pointer.started,desktop.switches,dragOutput.held);
    [remoteKeys close];
    remoteKeys=nil;
    hold=(ButtonHold){0};
    keyNotice=nil;
    keyNoticeUntil=blockTouchUntil=0;
    checkCopy=NO;
    [escape close];
    if (localInputWatch) [NSEvent removeMonitor:localInputWatch];
    localInputWatch=nil;
    if (trialActivity) [NSProcessInfo.processInfo endActivity:trialActivity];
    trialActivity=nil;
    if (trial.stick && trial.armed)
        printf("Stick selection: left=%u right=%u up=%u down=%u neutralFrames=%u\n",
               trial.left,trial.right,trial.up,trial.down,trial.neutralFrames);
    printf("App trial OFF kind=%ld armed=%d observed=%u clicks=%u wheel-up=%u wheel-down=%u "
           "drags=%u steps=%u held=%d\n",(long)trial.kind,trial.armed,observedMoves,postedClicks,
           postedUp,postedDown,trial.drags,trial.steps,dragOutput.held);
    [trialPanel orderOut:nil];
    trialPanel=nil;
    trialInfo=nil;
    trialArm=nil;
    examples=nil;
    dragExamples=nil;
    fixtureFile=fixtureDestination=nil;
    desktop=nil;
    escape=nil;
    trial=nil;
    areaOnly.state=NSControlStateValueOn;
    status=@"实测停止 · 仅预览";
}
- (void)watchEscape {
    [escape close];
    __weak Simulator *weakSelf=self;
    escape=[[TrialEscape alloc] initWithOutput:dragOutput notify:^(TrialEscape *watch) {
        Simulator *view=weakSelf;
        if (!view || view->escape!=watch || !view->trial) return;
        if (!view->escapeVerified && view->trial.ready && !view->trial.armed &&
            [view->trial front] && !NSApp.isActive) {
            view->escapeVerified=YES;
#ifdef VR_DEV_MOUSE
            if (view->jointStart) {
                view->trialInfo.stringValue=@"Esc 校验通过 · 松开后打开授权终端";
                return;
            }
#endif
            puts("Background Escape verified in preview. No output armed.");
            view->trialInfo.stringValue=view->desktop ? @"Esc 校验通过 · 松开后可点「开启后台」" :
                @"Esc 校验通过 · 松开按键后，点「开启本轮」";
            return;
        }
        puts("Background Escape: stopping all input.");
        [view pauseInput];
    }];
    [escape start];
}
#ifndef VR_DEV_MOUSE
- (void)openExamples {
    if (!desktop || trial.armed || !examples.enabled) return;
    examples.enabled=NO;
    // Deliberately separate this optional convenience from the output gate.
    // The user can instead bring any ordinary app to the foreground.
    for (NSNumber *kind in @[@(TrialText),@(TrialSafari)]) {
        AppTrial *sample=[[AppTrial alloc] initWithKind:kind.integerValue];
        sample.stick=YES;
        if (![sample open]) puts("Desktop: example unavailable.");
    }
}
#endif
- (void)openTrial:(NSButton *)sender {
    if (checkingCenter || trial || receiver || nativeActive || pointer.enabled || ![self foreground] ||
        sender.tag<TrialFinder || sender.tag>TrialText) return;
    if (!CGPreflightPostEventAccess() || !AXIsProcessTrusted() || !isRemoteTouch(device)) {
        status=@"请检查权限和连接";
        puts("App trial blocked: access or device missing.");
        self.needsDisplay=YES;
        return;
    }
    if (sim.down || sim.blocked || competingInput() || escapeDown()) {
        status=@"先抬指并松开按键";
        self.needsDisplay=YES;
        return;
    }
    if (sender==desktopButton) {
        desktop=[DesktopTrial new];
        trial=desktop;
        escapeVerified=NO;
        [self syncDesktop];
    } else {
        trial=[[AppTrial alloc] initWithKind:(TrialKind)sender.tag];
        trial.stick=sender==stickButton && trial.kind==TrialText;
    }
    requestedMoves=observedMoves=postedClicks=confirmedClicks=0;
    postedUp=postedDown=receivedUp=receivedDown=0;
    areaOnly.state=desktop ? NSControlStateValueOff : NSControlStateValueOn;
    status=@"正在打开 · 输出关闭";
    if (![trial open]) {
        [self endTrial];
        status=@"无法打开临时测试";
        [self refreshSwitch];
        return;
    }
    NSRect visible=(self.window.screen ?: NSScreen.mainScreen).visibleFrame;
#ifdef VR_DEV_MOUSE
    CGFloat extra=0;
#else
    CGFloat extra=desktop ? 212 : 0;
#endif
    NSRect rect=NSMakeRect(NSMidX(visible)-319-extra/2,NSMaxY(visible)-57,638+extra,49);
    trialPanel=[[TrialPanel alloc] initWithContentRect:rect
        styleMask:NSWindowStyleMaskBorderless|NSWindowStyleMaskNonactivatingPanel
        backing:NSBackingStoreBuffered defer:NO];
    trialPanel.hidesOnDeactivate=NO;
    trialPanel.becomesKeyOnlyIfNeeded=YES;
    trialPanel.level=NSFloatingWindowLevel;
    trialPanel.collectionBehavior=NSWindowCollectionBehaviorCanJoinAllSpaces |
        NSWindowCollectionBehaviorFullScreenAuxiliary;
    trialPanel.backgroundColor=color(panel);
    trialPanel.appearance=self.appearance;
    trialPanel.hasShadow=YES;
    trialInfo=[NSTextField labelWithString:desktop ? @"输出关闭 · 请打开样例或切换到目标应用" :
               @"正在核对测试窗口 · 鼠标输出关闭"];
    trialInfo.frame=NSMakeRect(16,14,427,22);
    trialInfo.font=[NSFont systemFontOfSize:14 weight:NSFontWeightMedium];
    trialInfo.textColor=color(mint);
    [trialPanel.contentView addSubview:trialInfo];
#ifndef VR_DEV_MOUSE
    if (desktop) {
        examples=[NSButton buttonWithTitle:@"打开样例" target:self action:@selector(openExamples)];
        examples.frame=NSMakeRect(443,6,104,36);
        examples.toolTip=@"打开临时文本编辑文档和本地 Safari 页面，不会开启输出。";
        [trialPanel.contentView addSubview:examples];
        dragExamples=[NSButton buttonWithTitle:@"拖动样例" target:self action:@selector(openDragExamples)];
        dragExamples.frame=NSMakeRect(549,6,104,36);
        dragExamples.toolTip=@"在访达打开临时样例文件和目标文件夹。仅手动测试，不自动移动文件。";
        [trialPanel.contentView addSubview:dragExamples];
    }
#else
    trialInfo.stringValue=@"vRemoter · 切到普通应用，先校验 Esc";
#endif
    trialArm=[NSButton buttonWithTitle:desktop ? @"开启后台" : @"开启本轮" target:self action:@selector(armTrial)];
    trialArm.frame=NSMakeRect(443+extra,6,93,36);
    trialArm.enabled=NO;
    [trialPanel.contentView addSubview:trialArm];
    NSButton *stop=[NSButton buttonWithTitle:@"停止 Esc" target:self action:@selector(pauseInput)];
    stop.frame=NSMakeRect(535+extra,6,95,36);
    stop.bezelColor=color(0xBE3B42);
    [trialPanel.contentView addSubview:stop];
    [trialPanel orderFrontRegardless];
    trialActivity=[NSProcessInfo.processInfo beginActivityWithOptions:NSActivityUserInitiatedAllowingIdleSystemSleep
        reason:@"A2540 临时测试期间响应 Esc 和抬指"];
    [self watchEscape];
    [self refreshSwitch];
}
- (BOOL)hasButtonSource {
#ifdef VR_DEV_MOUSE
    if (routedKeys) return YES;
#endif
    return remoteKeys!=nil;
}
- (void)buttonChanged:(HoldAction)action value:(int)value age:(double)age {
    if (![self hasButtonSource] || !pointer.enabled) return;
    if (action==CenterButton) { [self onCenter:value age:age]; return; }
    if (!action) {
        hold=(ButtonHold){0};
        keyNotice=@"实体键已断开";
        keyNoticeUntil=INFINITY;
        puts("Buttons: disconnected or input error.");
        if (centerEnabled) [self failCenter:@"实体键连接中断 · 请重新检测"];
        else if (desktop) [self pauseInput];
        return;
    }
    if (!trial.armed || !trial.stick) return;
    cancelCenter(&center);
    if (desktop) [self syncDesktop];
    double now=NSProcessInfo.processInfo.systemUptime;
    unsigned mask=1u<<action;
    if ((value==0 && !(hold.pressed & mask)) || (value==1 && (hold.pressed & mask))) return;
    BOOL dragging=dragOutput.held || drag.route==DragActive || object.phase;
    if (sim.down || dragging) [self yieldContact:"physical-button"];
    blockTouchUntil=now+.15;
    double eventTime=now-age;
    BOOL valid=!center.down && !dragging && !competingInput() && !escapeDown() && age>=0 && age<=.25 &&
        eventTime>=pointer.started+.4 && pointerAllowed(&pointer,now,[self foreground]);
    if (desktop) {
        if (eventTime<desktop.settleUntil || ![desktop front] || sim.down || sim.blocked) valid=NO;
        if (value==1 && valid && !hold.pressed) {
            Position pos=desktopCursor();
            valid=[desktop beginKeyAt:CGPointMake(pos.x,pos.y)];
        }
        if (valid) pointerActivity(&pointer,now);
    }
    double duration=eventTime-hold.began;
#ifdef VR_DEV_MOUSE
    if (routedKeys && value==0)
        shortRelease=duration>=0 && duration<.65 && stampOwner==desktop.currentPID &&
            stampSwitch==desktop.switches && !dragging && !otherKeyHeld;
    if (routedKeys && value==1) {
        stampOwner=desktop.currentPID;
        stampSwitch=desktop.switches;
    }
#endif
    HoldAction fire=holdChange(&hold,action,value,eventTime,valid);
    const char *name=action==HoldCopy ? "copy" : "paste";
    if (value==1) {
        printf("Buttons: %s down valid=%d age=%.0fms\n",name,valid,age*1000);
        [self refreshTrialState];
        return;
    }
    // Re-check the original target on release, including focus in desktop mode.
    pid_t target=fire ? [trial stickTarget] : 0;
    if (target>0 && fire==HoldCopy)
        copyGeneration=NSPasteboard.generalPasteboard.changeCount;
    BOOL sent=target>0 && sendShortcut(fire,target,^BOOL{
        Position pos=desktopCursor();
        return self->trial.armed && self->trial.stick && [self hasButtonSource] &&
            (self->desktop ? [self->desktop keyAt:CGPointMake(pos.x,pos.y)] :
                             [self->trial contains:CGPointMake(pos.x,pos.y)]) &&
            isRemoteTouch(self->device) &&
            CGPreflightPostEventAccess() && AXIsProcessTrusted() && [self->trial front] &&
            !self->dragOutput.held && !competingInput() && !stopping && !self->paused &&
            NSProcessInfo.processInfo.systemUptime-eventTime<=.35 &&
            pointerAllowed(&self->pointer,NSProcessInfo.processInfo.systemUptime,YES) &&
            self->escape && !self->escape.tripped && !escapeDown();
    },CGEventPostToPid);
    [desktop clearKey];
    printf("Buttons: %s release duration=%.0fms valid=%d sent=%d\n",name,duration*1000,valid,sent);
#ifdef VR_DEV_MOUSE
    if (sent) { if (fire==HoldCopy) ++copyCount; else ++pasteCount; }
#endif
    checkCopy=sent && fire==HoldCopy;
    keyNotice=sent ? (checkCopy ? @"已发送复制" : @"已发送粘贴") :
        valid && duration<.65 ? @"短按 · 未发快捷键" : @"已取消快捷键";
    keyNoticeUntil=now+2.5;
    [self refreshTrialState];
}
- (void)startButtons {
    if (!pointer.enabled || remoteKeys || receiver || (trial && !trial.armed)) return;
#ifdef VR_DEV_MOUSE
    centerEnabled=wantCenter && centerVerified && !otherCenterMapping();
    if (routedKeys) return; // No second HID open while remapping.
    uint32_t c=wantShortcuts ? 0x10086 : 0, p=wantShortcuts ? 0xc0060 : 0;
#else
    uint32_t c=trial.stick ? (uint32_t)copyPicker.selectedTag : 0;
    uint32_t p=trial.stick ? (uint32_t)pastePicker.selectedTag : 0;
    centerEnabled=centerVerified && !otherCenterMapping();
#endif
    if (!centerEnabled && !c && !p) return;
    __weak Simulator *weakSelf=self;
    remoteKeys=[RemoteButtons new];
    if (![remoteKeys openCopy:c paste:p center:centerEnabled
                      changed:^(HoldAction action,int value,double age) {
        [weakSelf buttonChanged:action value:value age:age];
    }]) {
        remoteKeys=nil;
        centerEnabled=centerVerified=NO;
        centerStatus=@"实体键不可用 · 请重新检测";
        keyNotice=@"实体键不可用";
        keyNoticeUntil=INFINITY;
    }
}
- (void)armTrial {
#ifdef VR_DEV_MOUSE
    if (voiceStandby || jointStart) return;
#endif
    if (desktop) {
        [self syncDesktop];
        if (![desktop front] || NSApp.isActive) return;
    }
    if (!trial.ready || trial.armed || !escapeVerified || !escape || escape.tripped ||
        escapeDown() || sim.down || sim.blocked || competingInput() || ![trial checkWindow:YES] ||
        !CGPreflightPostEventAccess() || !AXIsProcessTrusted() || !isRemoteTouch(device)) return;
    trial.armed=YES;
    [self togglePointer];
    if (!pointer.enabled || escape.tripped) { [self pauseInput]; return; }
    // Joystick selection changes only the active drag, not the other routes.
    if (touchOption.state==NSControlStateValueOn) armTaps(&tap,pointer.started);
    else tap=(TapGate){0};
    wheel=(WheelGate){.enabled=true};
    drag=(DragGate){.enabled=true,.textSelection=trial.kind==TrialText,
                    .stick={.enabled=trial.stick},.notBefore=pointer.started+.4};
    dragDowns=dragMoves=dragUps=drops=0;
    receivedPress=NO;
    tile=NSZeroRect;
    dragStatus=desktop ? @"跨应用操作 · Esc 急停" : @"仅作用于临时测试内容";
    examples.enabled=NO;
    dragExamples.enabled=NO;
    dragExamples.toolTip=@"实体圆心按约 1 秒松开打开右键菜单。Finder 和标题栏轻放圆心至就绪后直接拖动。";
    trialArm.enabled=NO;
    trialArm.title=@"运行中";
    [self startButtons];
#ifdef VR_DEV_MOUSE
    if ((wantCenter && !centerEnabled) || (wantShortcuts && ![self hasButtonSource]) ||
        otherKeyHeld || otherCenterMapping()) {
        centerStatus=@"按键不可用或存在冲突，已停止";
        [self pauseInput];
        return;
    }
#endif
    if (desktop) {
        dragExamples.title=@"轻放拖动";
        examples.toolTip=dragExamples.toolTip;
        printf("Stage12 ON: extended=%d\n",centerEnabled);
    }
    printf("Stage11 ON: center=%d touchClick=%d hybrid=%d\n",centerEnabled,tap.enabled,
           hybridOption.state==NSControlStateValueOn);
    __weak Simulator *weakSelf=self;
    // Mouse-only observation. Ordinary physical input is never suppressed.
    NSEventMask mask=NSEventMaskLeftMouseDown|NSEventMaskRightMouseDown|NSEventMaskOtherMouseDown|NSEventMaskScrollWheel;
    if (desktop) mask|=NSEventMaskMouseMoved;
    localInputWatch=[NSEvent addGlobalMonitorForEventsMatchingMask:mask
        handler:^(NSEvent *event) {
            Simulator *v=weakSelf;
            if (!v || !v->trial.armed) return;
            if (event.type==NSEventTypeMouseMoved && !v->hold.pressed && !v->center.down &&
                !v->object.phase) return;
            CGEventRef cg=event.CGEvent;
            int64_t tag=cg ? CGEventGetIntegerValueField(cg,kCGEventSourceUserData) : 0;
            if (tag!=dragTag && tag!=clickTag && tag!=wheelTag) {
                if (v->desktop) v->blockTouchUntil=NSProcessInfo.processInfo.systemUptime+.18;
                v->hold.pending=HoldNone;
                [v yieldContact:"local-mouse"];
            }
        }];
    if (!desktop) printf("App trial ON kind=%ld, %s, fixture only.\n",(long)trial.kind,
           trial.stick ? "all four modes with stick selection" : "all four modes");
    [self refreshSwitch];
    [self updateTrial];
}
- (void)updateTrial {
    double now=NSProcessInfo.processInfo.systemUptime;
    [self syncDesktop];
    if (desktop.armed) {
        if (object.phase && object.phase!=ObjectLive &&
            (now>=object.expires || competingInput() || !sameCursor(object.anchor,desktopCursor()))) {
            [self yieldContact:"object-timeout-or-takeover"];
            keyNotice=@"拖动已取消";
            keyNoticeUntil=now+1;
        }
        if (now>=pointerDeadline(&pointer) || !trialPanel.isVisible) {
            puts("Desktop: idle deadline reached or panel hidden.");
#ifdef VR_DEV_MOUSE
            // An ordinary idle pause must not shorten a separately authorized
            // voice session. Escape, a hidden HUD or explicit stop still wins.
            voiceMouseIdleStop=pointer.enabled && pointer.idleDeadline && trialPanel.visible &&
                escape && !escape.tripped && !escapeDown();
            if (voiceMouseIdleStop && jointSession && !dragOutput.held && !center.down &&
                !hold.pressed && !otherKeyHeld && !sim.down && !sim.blocked) {
                // Idle is still a hard cutoff for mouse output. Only a new,
                // confirmed side press in an eligible field can resume it.
                voiceMouseIdleStop=NO;
                [self suspendForAuthorization];
                return;
            }
#endif
            [self pauseInput];
            return;
        }
        if (now>=desktop.nextReport) {
            printf("Desktop heartbeat: %.1fs switches=%u moves=%u clicks=%u wheel=%u drags=%u held=%d\n",
                now-pointer.started,desktop.switches,observedMoves,postedClicks,postedUp+postedDown,
                desktop.drags,dragOutput.held);
            desktop.nextReport=now+60;
        }
    }
    double previewBegan=trial.opened;
#ifdef VR_DEV_MOUSE
    previewBegan=fmax(previewBegan,voiceParkedAt);
    if (jointSession && voiceStandby) previewBegan=now;
#endif
    if (!trial.armed && now-previewBegan>180) {
        puts("App trial: timed out in preview.");
#ifdef VR_DEV_MOUSE
        voiceMouseIdleStop=voiceStandby && trialPanel.visible && escape && !escape.tripped && !escapeDown();
#endif
        [self pauseInput];
        return;
    }
#ifdef VR_DEV_MOUSE
    if (!trial.armed && voiceStandby) {
        if (!trialPanel.isVisible || escape.tripped || !AXIsProcessTrusted() || !CGPreflightPostEventAccess()) {
            [self pauseInput];
            return;
        }
        trialArm.enabled=NO;
        trialInfo.stringValue=@"鼠标待命 · 授权后点正文，底部就绪时按住 Siri";
        return;
    }
#endif
    if (!trial.armed && (NSApp.isActive || ![trial checkWindow:YES] || (desktop && ![desktop front]))) {
        trialArm.enabled=NO;
        trialInfo.stringValue=desktop ? (examples ? @"输出关闭 · 点「打开样例」或切到普通应用，先校验 Esc" :
            @"vRemoter · 输出关闭，切到普通应用，先校验 Esc") :
            [NSString stringWithFormat:@"输出关闭 · 等待 %@ 的 A2540 测试窗口",trialName(trial.kind)];
        return;
    }
    if (!trial.ready) {
        trial.ready=YES;
        puts("App trial ready. Waiting for explicit arm.");
    }
    if (![trial checkWindow:NO] || !CGPreflightPostEventAccess() || !AXIsProcessTrusted()) {
        puts("App trial: lost window, foreground or access.");
        [self pauseInput];
        return;
    }
    if (!trial.armed) {
        if (!escapeVerified) {
#ifdef VR_DEV_MOUSE
            if (jointStart) {
                trialInfo.stringValue=@"鼠标＋听写 · 按住 Mac 的 Esc 半秒校验，松开后打开授权终端";
                return;
            }
#endif
            trialInfo.stringValue=@"输出关闭 · 请先按住 Mac 的 Esc 约半秒，校验后台急停";
            return;
        }
        if (escapeDown()) return;
        if (escape.tripped) [self watchEscape];
#ifdef VR_DEV_MOUSE
        if (jointStart) {
            trialArm.enabled=NO;
            trialArm.title=@"联动准备";
            trialInfo.stringValue=@"Esc 已就绪 · 请松开所有按键并抬指";
            return;
        }
#endif
        trialArm.enabled=!sim.down && !sim.blocked && !competingInput();
        NSString *clicks=centerVerified ? @"圆心实体键" : @"实体单击关";
        trialInfo.stringValue=[NSString stringWithFormat:@"%@ · Esc 已就绪 · %@ · 轻点%@",
            desktop ? @"后台模式" : trial.stick ? @"摇杆选字" : trialName(trial.kind),
            clicks,touchOption.state==NSControlStateValueOn ? @"开" : @"关"];
        return;
    }
    if (escape.tripped) { [self pauseInput]; return; }
    if (desktop && hold.pressed && now-hold.began>4.5) {
        puts("Desktop: missing button release or excessive hold.");
        [self pauseInput];
        return;
    }
    if (hold.pending && (competingInput() || now-hold.began>4)) hold.pending=HoldNone;
    if (checkCopy) {
        BOOL updated=NSPasteboard.generalPasteboard.changeCount!=copyGeneration;
        if (updated || now>keyNoticeUntil-1.5) {
            checkCopy=NO;
            keyNotice=updated ? @"剪贴板已更新" : @"复制未确认";
            keyNoticeUntil=now+2.5;
            printf("Buttons: clipboard change observed=%d\n",updated);
        }
    }
    [self refreshTrialState];
}
// Refresh on drag transitions as well as the periodic check. Drawing
// the status must not introduce a synchronous AX query on the touch path.
- (void)refreshTrialState {
    if (!trial.armed) return;
    double now=NSProcessInfo.processInfo.systemUptime;
    Position pos=desktop ? (Position){0} : desktopCursor();
    BOOL inside=desktop ? [desktop front] : [trial contains:CGPointMake(pos.x,pos.y)];
    BOOL held=dragOutput.held;
    NSString *state = !inside ? @"移至内容中央" : pointer.yieldUntilLift ? @"请抬指" :
        held ? @"左键按住" : drag.route==DragReady ? @"已就绪" :
        drag.route==DragPending ? @"轻放中" : drag.route==DragPointer ? @"移动中" :
        wheel.route==WheelActive ? (wheel.direction>0 ? @"向上滚动" : @"向下滚动") :
        wheel.route==WheelPending ? @"画圈中" : wheel.route==WheelCancelled ? @"请抬指" :
        tap.enabled && now-tap.motionAt<tapAfterMotion ? @"防误点" : @"可操作";
    if (inside && !held && !pointer.yieldUntilLift && hybrid.route==HybridCruise)
        state=[NSString stringWithFormat:@"连续移动 %.0f pt/s · 回中或抬指停止",hybrid.rate];
    if (hybrid.route==HybridBrake) state=@"已停住 · 回中微调";
    if (center.down) state=@"圆心按下";
    if (held && drag.textSelection) {
        double left=fmin(pointerDeadline(&pointer),drag.firstArrival+dragLimit(&drag))-now;
        state=[NSString stringWithFormat:@"左键按住 %.0fs",ceil(fmax(0,left))];
    }
    NSColor *tint=color(held ? 0xFF9388 : inside ? mint : gold);
    if (![trialInfo.textColor isEqual:tint]) trialInfo.textColor=tint;
    if (trial.stick) {
        if (held) {
            NSString *direction=(@[@"回中停住",@"← 向左",@"→ 向右",@"↑ 向上",@"↓ 向下"])[drag.stick.direction];
            state=[NSString stringWithFormat:@"%@  ·  %@  ·  抬指放开",state,direction];
        } else if (inside && !pointer.yieldUntilLift && drag.route==DragReady) {
            state=@"已就绪 · 向一侧偏移并保持";
        }
        NSString *notice=nil;
        if (hold.pressed) {
            NSString *verb=hold.pending==HoldCopy ? @"复制" : @"粘贴";
            notice=!hold.pending ? @"已取消 · 请松开" :
                [NSString stringWithFormat:now-hold.began<.65 ? @"长按%@…" : @"松开%@",verb];
        } else if (now<keyNoticeUntil) notice=keyNotice;
        if (desktop) {
            if (!inside) state=@"请切到普通应用";
            else if (!held && now<desktop.settleUntil) state=@"切换中 · 请抬指";
            else if (object.phase==ObjectLive && held)
                state=[NSString stringWithFormat:@"拖动中 · %@ · 抬指放下 · Esc 停止",
                       object.speed>0 ? @"左键按住" : @"回中停住"];
            else if (object.phase) state=@"拖动已就绪 · 向任意方向偏移并保持";
            else if (center.down) {
                double age=now-center.began;
                int action=centerLongAction(age);
                state=(!center.eligible || age>1.45) ? @"已取消 · 请松开" :
                    action==CenterRight ? @"松开打开右键菜单" : @"圆心按下 · 1 秒右键";
            }
            else if (notice && !held) state=notice;
            else if (pointerDeadline(&pointer)-now<=30)
                state=[NSString stringWithFormat:@"空闲 %.0f 秒后暂停",ceil(pointerDeadline(&pointer)-now)];
            NSInteger seconds=(NSInteger)(now-pointer.started);
            NSString *line=[NSString stringWithFormat:@"后台 %02ld:%02ld  ·  %@",
                (long)(seconds/60),(long)(seconds%60),state];
            if (![trialInfo.stringValue isEqual:line]) trialInfo.stringValue=line;
            NSString *title=centerEnabled ? @"1 秒右键" :
                [NSString stringWithFormat:@"切换 %u 次",desktop.switches];
            if (![examples.title isEqual:title]) examples.title=title;
            return;
        }
        NSString *counts=held || drag.route==DragReady ? @"" : notice ?
            [@"   ·   " stringByAppendingString:notice] :
            [NSString stringWithFormat:@"   移 %u   点 %u   ↑%u ↓%u   拖 %u",
             observedMoves,postedClicks,postedUp,postedDown,trial.drags];
        trialInfo.stringValue=[NSString stringWithFormat:@"摇杆选字  %.0fs  ·  %@%@",
                               ceil(fmax(0,pointer.started+pointerSeconds-now)),state,counts];
        return;
    }
    trialInfo.stringValue=[NSString stringWithFormat:@"%@  %.0fs  ·  %@   移 %u   点 %u   ↑%u ↓%u   拖 %u",
        trialName(trial.kind),ceil(fmax(0,pointer.started+pointerSeconds-now)),state,
        observedMoves,postedClicks,postedUp,postedDown,trial.drags];
}
@end
