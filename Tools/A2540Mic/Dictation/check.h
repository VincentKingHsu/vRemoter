// No remote input or audio I/O. A paired trigger test requires a user click.
@interface CheckIME : NSObject <NSApplicationDelegate, NSWindowDelegate> {
    NSWindow *panel;
    NSTextView *box;
    NSTextField *info,*access;
    NSButton *test;
    AudioDeviceID expected;
    DBState previous;
    BOOL seen,priorTrust,priorInput,initial;
    BOOL pending,sent,closing,confirmed,passed;
    pid_t owner;
    double startAt,activeAt,stopAt;
}
@end
@implementation CheckIME
- (BOOL)focused {
    return owner && imePID()==owner && NSApp.active && panel.keyWindow &&
        panel.firstResponder==box && imeSelected() && mayPost() && !IsSecureEventInputEnabled();
}
- (void)tryTrigger:(id)sender {
    (void)sender;
    if (pending || !panel.keyWindow || !liveIdle(expected) || !imeSelected()) return;
    [panel makeFirstResponder:box];
    owner=imePID();
    if (![self focused] || imeState(owner,expected)!=DBIdle) return;
    test.enabled=NO;
    sent=closing=confirmed=passed=NO;
    pending=YES;
    startAt=liveTime()+.25;
    info.stringValue=@"测试中 · 请保持窗口在前台";
}
- (void)advance:(DBState)route {
    double now=liveTime();
    if (!sent) {
        if (now<startAt) return;
        if (![self focused] || !liveIdle(expected) || route!=DBIdle || !startTrigger()) {
            pending=NO; info.stringValue=@"未发送 · 请检查焦点和虚拟设备"; return;
        }
        printf("%s check start.\n",triggerName());
        sent=YES; startAt=now; return;
    }
    if (route==DBTarget && !confirmed) {
        confirmed=YES; activeAt=now;
        printf("%s check target=1 delay=%.3f\n",triggerName(),now-startAt);
        info.stringValue=@"已确认 vRemoteDr 2ch · 等待自动停止";
    }
    BOOL closeNow=(route==DBTarget && now-activeAt>=.55) || route==DBForeign;
    if (!closing && holdFn && (closeNow || ![self focused] || now-startAt>2 ||
        (confirmed && route!=DBTarget))) {
        BOOL expectedClose=confirmed && route==DBTarget && [self focused] && now-activeAt>=.55;
        BOOL released=releaseTrigger(0);
        if (!expectedClose || !released) confirmed=NO;
        closing=YES; stopAt=now;
        printf("Fn check up=%d confirmed=%d\n",released,confirmed);
    } else if (!closing && !holdFn && closeNow && [self focused] && startTrigger()) {
        closing=YES; stopAt=now;
        puts("Option check stop.");
    }
    if (closing && route==DBIdle) {
        pending=NO; passed=confirmed;
        printf("%s check pass=%d stopped=1 delay=%.3f\n",triggerName(),passed,now-stopAt);
    } else if ((now-startAt>3.5) || (closing && now-stopAt>1.5) ||
               (!confirmed && !closing && now-startAt>2)) {
        pending=NO;
        releaseTrigger(0);
        printf("%s check incomplete state=%d confirmed=%d closing=%d\n",triggerName(),route,confirmed,closing);
    }
}
- (void)probe {
    BOOL trust=mayPost(),selected=imeSelected();
    pid_t pid=imePID();
    DBState route=imeState(pid,expected);
    if (!initial || previous!=route || priorTrust!=trust || priorInput!=selected) {
        printf("Check ime=%d selected=%d AX=%d post=%d device=%d route=%d\n",pid>0,selected,
            AXIsProcessTrusted(),CGPreflightPostEventAccess(),expected!=0,route);
        initial=YES; previous=route; priorTrust=trust; priorInput=selected;
    }
    access.stringValue=[NSString stringWithFormat:@"辅助功能%@   ·   %@   ·   %@",
        trust?@"已就绪":@"未授权",selected?@"豆包输入法已选":@"请切到豆包输入法",
        expected?@"vRemoteDr 2ch":@"未检测到虚拟设备"];
    if (route==DBTarget) seen=YES;
    if (pending) { [self advance:route]; return; }
    test.enabled=trust && selected && route==DBIdle && liveIdle(expected) && panel.keyWindow;
    info.textColor=route==DBForeign?NSColor.systemRedColor:NSColor.labelColor;
    info.stringValue=route==DBForeign?@"设备不符 · 请立即停止豆包录音":
        route==DBTarget?(holdFn?@"已确认 vRemoteDr 2ch · 请松开 Fn":@"已确认 vRemoteDr 2ch · 请再按 Option 停止"):
        passed?(holdFn?@"通过 · Fn 已自动启动并停止豆包":@"通过 · Option 已自动启动并停止豆包"):
        sent?@"未确认自动启停 · 请检查豆包录音指示":
        seen && route==DBIdle?@"豆包已停录":holdFn?@"点击下方按钮测试 Fn，保持窗口在前台":@"在下方框内单按 Option，等确认后再按一次";
}
- (void)applicationDidFinishLaunching:(NSNotification *)note {
    (void)note;
    expected=liveDevice();
    panel=[[NSWindow alloc] initWithContentRect:NSMakeRect(0,0,565,265)
        styleMask:NSWindowStyleMaskTitled|NSWindowStyleMaskClosable backing:NSBackingStoreBuffered defer:NO];
    panel.title=@"A2540-Dictation · 豆包输入检查"; panel.releasedWhenClosed=NO;
    panel.delegate=self;
    info=[NSTextField labelWithString:@""];
    info.font=[NSFont boldSystemFontOfSize:19]; info.frame=NSMakeRect(20,213,534,32);
    access=[NSTextField labelWithString:@""]; access.frame=NSMakeRect(20,179,530,28);
    box=[[NSTextView alloc] initWithFrame:NSMakeRect(20,100,525,70)];
    box.richText=NO; box.font=[NSFont systemFontOfSize:18];
    test=[NSButton buttonWithTitle:holdFn?@"测试 Fn 自动启停":@"测试 Option 自动启停" target:self action:@selector(tryTrigger:)];
    test.frame=NSMakeRect(18,52,200,36);
    NSTextField *noteText=[NSTextField labelWithString:@"测试时豆包会短暂录音。无需说话。此窗口不启动蓝牙诊断或遥控器麦克风。"];
    noteText.frame=NSMakeRect(20,14,525,28);
    for (NSView *v in @[info,access,box,noteText,test]) [panel.contentView addSubview:v];
    [panel center]; [panel makeKeyAndOrderFront:nil]; [panel makeFirstResponder:box];
    [NSApp activateIgnoringOtherApps:YES];
    [self probe];
    [NSTimer scheduledTimerWithTimeInterval:.1 repeats:YES block:^(NSTimer *t) { (void)t; [self probe]; }];
}
- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)app { (void)app; return YES; }
- (void)windowDidResignKey:(NSNotification *)n {
    (void)n;
    if (pending && holdFn) { releaseTrigger(0); pending=NO; passed=NO; }
}
- (void)applicationWillTerminate:(NSNotification *)n { (void)n; releaseTrigger(0); }
@end
