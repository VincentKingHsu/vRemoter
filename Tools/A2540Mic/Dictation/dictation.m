// A foreground-only scratch pad. No files for text or audio, no event tap.
#define A2540_DICTATION 1
#import "../a2540-live.m"
#import "doubao.h"
#import "check.h"
#import "boundary.h"

typedef struct {
    BOOL requested,confirmed,closing,stopped,scored;
    double startAt,upAt,closeAt,idleAt;
    unsigned result;
} DTurn;

static BOOL canStart(BOOL local,BOOL noConflict,DBState route,unsigned index,BOOL pending) {
    return local && noConflict && route==DBIdle && index<2 && !pending;
}
static BOOL needsClose(DTurn t,DBState route,double now) {
    return t.requested && t.upAt && !t.stopped && !t.closing && now>=t.upAt+.08 &&
        now<t.upAt+1.1 && (route==DBTarget || route==DBForeign);
}

// The independent 24.7 s producer limit includes startup.
// Keep a 1 s startup margin and a complete hold plus its release interval.
static double dictationBudget(double first,double now) {
    return first>0?fmax(0,23.7-fmax(0,now-first)):0;
}
static BOOL roomForTake(double remaining) { return remaining>=sideSeconds+.25; }

@interface Dictation : MicLive {
    NSTextView *pad[2];
    NSTextField *result[2];
    DTurn turn[2];
    DictationTail tail;
    pid_t pid;
    unsigned count,obsMoves,obsClicks;
    double lastPoll,after;
    BOOL wrong,interrupted,settled;
    DBState lastRoute;
    id mouseObserver,escObserver;
}
@end

@implementation Dictation
- (BOOL)local:(unsigned)i {
    return i<2 && NSApp.active && window.keyWindow && window.firstResponder==pad[i] &&
        !IsSecureEventInputEnabled() && pid && pid==imePID() && imeSelected() && mayPost();
}
- (void)score:(unsigned)i {
    DTurn *t=&turn[i];
    if (!t->requested || !t->upAt || !pad[i] || [pad[i] hasMarkedText]) return;
    NSString *s=plain(pad[i].string);
    if (!s.length) return;
    unsigned flags=matchFlags(s,i);
    if (t->scored && flags==t->result) return;
    t->result=flags; t->scored=YES;
    result[i].stringValue=flags==7?@"逐字一致":(flags&3)==3?@"首尾在 · 中间不同":
        [NSString stringWithFormat:@"首字%@  尾字%@",flags&1?@"✓":@"×",flags&2?@"✓":@"×"];
    result[i].textColor=flags==7?NSColor.systemGreenColor:NSColor.systemOrangeColor;
    printf("Comparison take=%u chars=%lu first=%u last=%u full=%u afterUp=%.3f\n",
        i+1,(unsigned long)s.length,flags&1,(flags>>1)&1,(flags>>2)&1,liveTime()-t->upAt);
}
- (void)applicationDidFinishLaunching:(NSNotification *)note {
    [super applicationDidFinishLaunching:note];
    if (ended) return;
    pid=imePID();
    window.title=@"A2540-Dictation · 自然松手测试";
    NSView *view=window.contentView;
    for (NSView *v in view.subviews) {
        NSRect r=v.frame; r.origin.y+=184; v.frame=r;
    }
    [window setContentSize:NSMakeSize(568,502)];
    [window center];
    for (unsigned i=0;i<2;i++) {
        CGFloat y=100-89*i;
        NSTextField *label=[self line:[NSString stringWithFormat:@"%u   %@",i+1,phrase(i)] y:y+44 size:15 bold:YES];
        label.frame=NSMakeRect(28,y+50,295,24);
        result[i]=[self line:@"等待听写" y:y+44 size:14 bold:NO];
        result[i].frame=NSMakeRect(338,y+50,198,24); result[i].alignment=NSTextAlignmentRight;
        pad[i]=[[NSTextView alloc] initWithFrame:NSMakeRect(28,y,512,47)];
        pad[i].richText=NO; pad[i].font=[NSFont systemFontOfSize:20];
        pad[i].textContainerInset=NSMakeSize(8,9);
        pad[i].automaticSpellingCorrectionEnabled=NO;
        pad[i].automaticTextReplacementEnabled=NO;
        pad[i].allowsUndo=NO; pad[i].editable=i==0;
        [view addSubview:pad[i]];
    }
    [window makeFirstResponder:pad[0]];
    window.acceptsMouseMovedEvents=YES;
    __weak Dictation *weak=self;
    mouseObserver=[NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskMouseMoved|NSEventMaskLeftMouseDown|NSEventMaskScrollWheel
        handler:^NSEvent *(NSEvent *e) {
            Dictation *a=weak;
            if (a && e.window==a->window) {
                if (e.type==NSEventTypeMouseMoved) a->obsMoves++;
                else {
                    if (e.type==NSEventTypeLeftMouseDown) a->obsClicks++;
                    // A2540-Test marks its own clicks and wheel events.
                    CGEventRef cg=e.CGEvent;
                    int64_t tag=cg?CGEventGetIntegerValueField(cg,kCGEventSourceUserData):0;
                    if (tag==0x4132353430544150LL || tag==0x4132353430534352LL)
                        printf("Mouse kind=%s takes=%u held=%d fnFlag=%d ended=%d\n",
                               e.type==NSEventTypeLeftMouseDown?"click":"wheel",a->count,
                               a->capturing&&!a->draining,!!(e.modifierFlags&NSEventModifierFlagFunction),a->ended);
                }
            }
            return e;
        }];
    escObserver=[NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskKeyDown handler:^NSEvent *(NSEvent *e) {
        Dictation *a=weak;
        if (a && e.keyCode==53 && !a->ended) [a finish:"escape"];
        return e;
    }];
    printf("Pad ready selected=%d trusted=%d pidPresent=%d idle=%d\n",
           imeSelected(),mayPost(),pid>0,imeState(pid,writer.port.id)==DBIdle);
}
- (void)showBudget:(double)now {
    if (!ready || ended || now<budgetPaintAt) return;
    budgetPaintAt=now+.1;
    double left=dictationBudget(inputPipe.firstTraffic,now);
    detail.textColor=roomForTake(left)?NSColor.secondaryLabelColor:NSColor.systemOrangeColor;
    detail.stringValue=[NSString stringWithFormat:@"本轮预计剩 %.1f 秒 · 每句最多 4 秒 · Esc 停止",left];
}
- (void)prepareSide {
    [super prepareSide];
    if (ready) {
        expire=inputPipe.firstTraffic+23.7;
        state.stringValue=@"已就绪 · 按住 Siri 侧键读第 1 句";
        hint.stringValue=@"看到「请说」再读，尾字说完立即松手。等下一句就绪再按。";
    }
}
- (void)startTake {
    if (!roomForTake(dictationBudget(inputPipe.firstTraffic,uptime()))) {
        printf("Insufficient time for another hold.\n"); return;
    }
    unsigned i=take;
    DBState route=imeState(pid,writer.port.id);
    BOOL pending=count!=i || (i && (!turn[0].stopped || !turn[0].scored));
    BOOL local=[self local:i];
    if (!canStart(local,!sideConflict() && cleanModifiers(),route,i,pending) ||
        !ready || ended || capturing || draining || pad[i].string.length) {
        printf("Dictation refused slot=%u local=%d deviceState=%d pending=%d\n",i+1,local,route,pending);
        hint.stringValue=@"请确认豆包已选、没有正在录音，并点击空白听写框。";
        return;
    }
    tail=(DictationTail){0};
    [super startTake];
    if (ended || !capturing) return;
    if (![self local:i] || !startTrigger()) { [self finish:"no-trigger"]; return; }
    count=i+1;
    lastRoute=route;
    turn[i]=(DTurn){.requested=YES,.startAt=liveTime()};
    printf("%s start take=%u t=%.3f\n",triggerName(),i+1,turn[i].startAt);
    result[i].stringValue=@"正在启动豆包";
}
- (void)receive:(const uint8_t *)b length:(CFIndex)n report:(uint32_t)rid result:(IOReturn)rc {
    // Decode from the first locked packet, but never accept a new packet
    // after release. MicHold's wave is cleared and never replayed.
    if (take<2 && turn[take].requested && !turn[take].upAt && !wrong)
        [super receive:b length:n report:rid result:rc];
}
- (void)publishFrom:(unsigned)before {
    if (take<2 && turn[take].confirmed && !turn[take].upAt && !wrong)
        [super publishFrom:before];
}
- (BOOL)drainOnLift { return tail.pending; }
- (BOOL)releaseFn { return releaseTrigger(0); }
- (void)endTrigger {
    if (!count) return;
    DTurn *t=&turn[count-1];
    if (!t->upAt) t->upAt=liveTime();
    tail.pending=false;
    if (!holdFn || t->closeAt) return;
    liveMute(&writer,session);
    // Always release the same modifier, even when another window has focus,
    // secure input started or the input source is no longer selected.
    t->closing=[self releaseFn];
    t->closeAt=liveTime();
    printf("Fn finish take=%u released=%d delay=%.3f\n",count,t->closing,t->closeAt-t->upAt);
}
- (void)releaseKey {
    if (!capturing || draining || ended || !count) return;
    DTurn *t=&turn[count-1];
    t->upAt=liveTime();
    if (holdFn && releaseTime && t->confirmed && !wrong && !quitting && !removed &&
        deadline-uptime()>tailLimit) tail=freezeTail(&writer,session,t->upAt);
    if (!tail.pending) [self endTrigger];
    // stopOnLift sends OFF immediately. No waiting for the output queue.
    [super releaseKey];
    if (!tail.pending || ended || failed) return;
    drainUntil=fmin(deadline,uptime()+tailLimit+.04);
    state.stringValue=@"遥控器已关麦 · 正在送完尾音";
    printf("Frozen take=%u frames=%u queued=%u\n",count,tail.atLift,tail.queued);
    // Guard a stalled UI. Never release the next phrase's Fn.
    uint64_t token=generation;
    unsigned audioToken=session;
    double left=fmax(0,tailLimit-(liveTime()-t->upAt));
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,(int64_t)(left*NSEC_PER_SEC)),
        dispatch_get_global_queue(QOS_CLASS_USER_INITIATED,0),^{
            liveMute(&self->writer,audioToken);
            if (releaseTrigger(token)) puts("Fn tail deadline release.");
        });
}
- (BOOL)tailSafe {
    return !quitting && !removed && !failed && draining && count==take+1 &&
        !wrong && [self local:take] && imeState(pid,writer.port.id)==DBTarget &&
        uptime()<deadline && !sideConflict();
}
- (void)serviceTail {
    if (!tail.pending || ended) return;
    BOOL safe=[self tailSafe];
    TailStep step=advanceTail(&tail,&writer,liveTime(),safe);
    if (step==TailWait) return;
    if (step==TailAbort) { [self finish:"tail-abort"]; return; }
    [self endTrigger];
    if (!turn[take].closing) { [self finish:"fn-expired"]; return; }
    printf("Delivered take=%u frames=%u quietBeforeFn=%.4f\n",count,
        atomic_load(&writer.takes[take].read),
        turn[take].closeAt-hostSeconds(atomic_load(&writer.takes[take].quietHost)));
    drainUntil=uptime();
}
- (void)finish:(const char *)reason {
    if (ended) return;
    if (count && (!turn[count-1].upAt || tail.pending)) {
        [self endTrigger]; interrupted=YES;
    }
    [super finish:reason];
    after=liveTime()+5;
    if (!failed) {
        state.stringValue=count?@"虚拟输出已停止 · 等待豆包完成":@"未启动听写 · 已停音";
        hint.stringValue=@"请核对两句文字，关闭窗口即清空。";
    }
}
- (void)observe:(double)now {
    if (!count || settled) return;
    unsigned i=count-1;
    DTurn *t=&turn[i];
    DBState route=imeState(pid,writer.port.id);
    if (route!=lastRoute) {
        printf("Route take=%u state=%d elapsed=%.3f\n",i+1,route,now-t->startAt);
        lastRoute=route;
    }
    if (route==DBForeign && !wrong && !t->stopped) {
        wrong=YES; printf("Wrong input take=%u\n",i+1); [self finish:"different-input"];
    }
    if (!t->stopped && !t->upAt && route==DBTarget && !t->confirmed) {
        if (![self local:i] || !publishHead(&writer,session,wave,used)) {
            [self finish:"head-guard"]; return;
        }
        printf("Head take=%u decoded=%u sent=%u\n",i+1,used,MIN(used,(unsigned)headLimit));
        t->confirmed=YES;
        printf("Doubao active take=%u targetUID=1 delay=%.3f\n",i+1,now-t->startAt);
        result[i].stringValue=@"vRemoteDr 2ch 正在收音";
    }
    if (!t->upAt) {
        if ((!t->confirmed && now-t->startAt>2) || (t->confirmed && route!=DBTarget)) {
            [self finish:"lost-doubao-input"];
        }
        return;
    }
    if (tail.pending) return;
    if (!holdFn && needsClose(*t,route,now) && [self local:i] && startTrigger()) {
        t->closing=YES; t->closeAt=now;
        printf("Option finish take=%u delay=%.3f\n",i+1,now-t->upAt);
    }
    if (!t->stopped && route==DBIdle && (t->confirmed || t->closing)) {
        t->stopped=YES; t->idleAt=now;
        printf("Doubao stopped take=%u afterRelease=%.3f sentStop=%d\n",i+1,now-t->upAt,t->closing);
    }
    if (!t->stopped && now-t->upAt>1.1 && !ended) [self finish:"stop-unconfirmed"];
    if (t->stopped) [self score:i];
    if (!ended && i==0 && take==1 && t->stopped && t->scored && now-t->idleAt>.16 &&
        !pad[1].editable && window.keyWindow && NSApp.active) {
        pad[0].editable=NO; pad[1].editable=YES; [window makeFirstResponder:pad[1]];
        state.stringValue=@"第 2 句已就绪 · 按住侧键再读";
        hint.stringValue=@"等「请说」再读，尾字说完就松开侧键。";
    }
    if (ended && !failed) {
        if (route==DBTarget || route==DBForeign) {
            state.stringValue=now-t->upAt>1.1?@"豆包仍在录音 · 请在豆包中停止":@"正在结束豆包听写…";
        } else if (wrong) state.stringValue=@"豆包输入设备不符 · 已停止";
        else if (t->stopped && t->scored) state.stringValue=@"听写结束 · 请核对首尾文字";
        else if (!t->confirmed) state.stringValue=@"未确认豆包启动 · 检查录音指示";
        else if (now>after) state.stringValue=@"已停止 · 未能确认完整听写";
        if (interrupted) hint.stringValue=@"已提前停止，检查尾字及豆包录音指示。";
        if (now>after) settled=YES;
    }
}
- (void)tick {
    [self serviceTail];
    [super tick];
    double now=liveTime();
    if (now-lastPoll<.025) return;
    lastPoll=now;
    [self observe:now];
    if (ended || !ready || tail.pending) return;
    if (capturing && !draining && take<2) {
        if (![self local:take]) { [self finish:"input-focus"]; return; }
        state.stringValue=turn[take].confirmed?[NSString stringWithFormat:@"请说 · %@",phrase(take)]:@"等待豆包打开虚拟麦克风…";
        if (deadline-uptime()<.7) state.stringValue=@"本句即将超时 · 请松开侧键";
        hint.stringValue=@"说完立即松开，不用刻意停顿。Esc 立即静音并释放 Fn。";
    } else if (count && !pad[1].editable) {
        state.stringValue=@"已松开 · 等待豆包输入文字…";
    } else if (!roomForTake(dictationBudget(inputPipe.firstTraffic,uptime()))) {
        [self finish:"short-budget"];
        state.stringValue=@"剩余时间不足一整句 · 已结束";
    } else if (!imeSelected()) state.stringValue=@"请切换到豆包输入法";
    else if (take<2) state.stringValue=[NSString stringWithFormat:@"第 %u 句已就绪 · 按住 Siri 侧键",take+1];
}
- (void)applicationWillTerminate:(NSNotification *)n {
    [super applicationWillTerminate:n];
    if (mouseObserver) [NSEvent removeMonitor:mouseObserver];
    if (escObserver) [NSEvent removeMonitor:escObserver];
    releaseTrigger(0);
    for (unsigned i=0;i<count;i++) [self score:i];
    printf("Pad closed takes=%u moves=%u clicks=%u\n",count,obsMoves,obsClicks);
}
@end
