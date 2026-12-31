// Two bounded press-to-talk takes. Reuse the existing window, management
// switch, shared audio interface, in-memory player and watchdog.
#include "a2540-mic-quality.h"
#include "a2540-mic-key.h"

// PacketLogger's 9.7 s timer starts outside this process, before the first
// formatted row. Reserve a second for startup. This estimate is for the UI
// only. Never extend either the real EOF limit or the per-press watchdog.
static double sideBudget(double firstTraffic,double now) {
    return fmax(0,8.7-fmax(0,now-firstTraffic));
}

@interface MicHold : MicProbe {
    IOHIDDeviceRef keyDevice;
    SideGate gate;
    AudioConverterRef secondDecoder;
    BOOL ready,ended,draining;
    unsigned take,used,pendingLoss;
    double firstDecode,edgeTime,releaseTime,drainUntil,expire,conflictCheck,paintAt;
    float wave[sideLimit];
    SideLevel quality;
    NSButton *dryButton;
    NSTextField *takeState[sideTakes];
    NSString *takeInfo[sideTakes];
    double budgetPaintAt;
    NSSegmentedControl *choice;
    NSMutableData *clean[sideTakes],*original[sideTakes];
}
- (void)key:(IOHIDValueRef)value;
- (void)releaseKey;
- (void)completeTake;
@end

static void sideValue(void *ctx,IOReturn result,void *sender,IOHIDValueRef value) {
    (void)sender;
    MicHold *app=(__bridge MicHold *)ctx;
    if (result || !value) [app finish:"key-error"];
    else [app key:value];
}

@implementation MicHold

- (void)showBudget:(double)now {
    if (!packetMode || ended || !ready || now<budgetPaintAt) return;
    budgetPaintAt=now+.10;
    double left=sideBudget(inputPipe.firstTraffic,now);
    detail.textColor=left<2.0?NSColor.systemOrangeColor:NSColor.secondaryLabelColor;
    detail.stringValue=left<.8 ? @"诊断即将结束 · 请松开侧键，等待试听" :
        [NSString stringWithFormat:@"诊断预计还剩 %.1f 秒 · %@ · Esc 停止",left,
            left<2.0 ? @"请尽快说完并松开" : @"每段建议 1–2 秒"];
}

- (void)showTake {
    NSInteger i=choice.selectedSegment;
    if (!ended || failed || i<0 || i>=sideTakes || !takeInfo[i]) return;
    detail.stringValue=takeInfo[i];
}

- (void)showHeld {
    if (draining || take>=sideTakes) return;
    NSTextField *field=takeState[take];
    field.textColor=NSColor.whiteColor;
    field.backgroundColor=NSColor.systemRedColor;
    field.stringValue=[NSString stringWithFormat:@"●  第 %u 次按住   %.1f 秒   %u 帧",
                       take+1,fmax(0,uptime()-edgeTime),stats.good];
}

- (void)detachKey {
    if (!keyDevice) return;
    IOHIDDeviceUnscheduleFromRunLoop(keyDevice,CFRunLoopGetMain(),kCFRunLoopCommonModes);
    IOHIDDeviceRegisterInputValueCallback(keyDevice,NULL,NULL);
    IOHIDDeviceRegisterRemovalCallback(keyDevice,NULL,NULL);
    IOHIDDeviceClose(keyDevice,kIOHIDOptionsTypeNone);
    CFRelease(keyDevice); keyDevice=NULL;
}

- (void)prepareSide {
    if (ready || ended || removed || quitting || !dev.connected || !window.keyWindow || !NSApp.active) return;
    start.enabled=NO;
    keyDevice=sideFind(&dev);
    if (!keyDevice || IOHIDDeviceOpen(keyDevice,kIOHIDOptionsTypeNone)!=kIOReturnSuccess) {
        if (keyDevice) { CFRelease(keyDevice); keyDevice=NULL; }
        [self finish:"side-unavailable"];
        state.stringValue=@"侧键不可共享或存在映射冲突 · 未开麦";
        return;
    }
    if (sideConverter(&decoder) || sideConverter(&secondDecoder)) {
        [self finish:"no-decoder"]; state.stringValue=@"浮点解码器不可用 · 未开麦"; return;
    }
    IOHIDDeviceSetInputValueMatching(keyDevice,(__bridge CFDictionaryRef)@{
        @kIOHIDElementUsagePageKey:@12,@kIOHIDElementUsageKey:@4});
    IOHIDDeviceRegisterInputValueCallback(keyDevice,sideValue,(__bridge void *)self);
    IOHIDDeviceRegisterRemovalCallback(keyDevice,micRemoved,(__bridge void *)self);
    IOHIDDeviceScheduleWithRunLoop(keyDevice,CFRunLoopGetMain(),kCFRunLoopCommonModes);
    ready=waiting=YES;
    gate.earliest=uptime();
    expire=gate.earliest+(packetMode?10:45);
    conflictCheck=gate.earliest+.5;
    stop.enabled=YES;
    state.textColor=NSColor.systemGreenColor;
    state.stringValue=@"已就绪 · 按住 Siri 侧键说话";
    hint.stringValue=@"每次最多 4 秒，松开关麦。两次间隔半秒。Esc 结束测试。";
    [self showBudget:gate.earliest];
    printf("Hold ready source=%s, shared IF2, microphone OFF.\n",packetMode?"PacketLogger":"direct-HID");
}

- (void)resetTake {
    stats=(MicMetrics){0}; quality=(SideLevel){0};
    reports=errors=values=used=pendingLoss=0;
    level=-120; firstDecode=releaseTime=0;
}

- (void)startTake {
    if (ended || !ready || capturing || draining || removed || !decoder || quitting ||
        !NSApp.active || !window.keyWindow || take>=sideTakes || uptime()>=expire) return;
    if (sideConflict()) { [self finish:"mapping-conflict"]; return; }
    if (packetMode) {
        // Drop the pre-press backlog and all old partial packets.
        pkRead(&inputPipe,false,ignoreVoice,NULL);
        if (inputPipe.done) { [self finish:"stream-before-press"]; return; }
        PKText *t=&inputPipe.text;
        t->stream=(PKStream){0};
        if (t->used) t->skip=true;
        t->known=t->received=t->l2cap=t->oversize=t->tooLong=t->otherMedium=t->otherSize=0;
    }
    [self resetTake];
    state.textColor=NSColor.systemRedColor;
    state.stringValue=[NSString stringWithFormat:@"第 %u 次已按下 · 正在请求开麦",take+1];
    // Paint on the key edge, before the synchronous BLE management call.
    [self showHeld];
    [window displayIfNeeded];
    if (ended || removed || !NSApp.active || !window.keyWindow || quitting) return;
    unsigned token;
    IOReturn rc;
    @synchronized(self) {
        token=++session;
        began=uptime(); deadline=fmin(expire,began+sideSeconds);
        if (began>=deadline) { [self finish:"expired"]; return; }
        capturing=dev.armed=YES;
        paintAt=0;
        offStatus=0;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,(int64_t)((deadline-began)*NSEC_PER_SEC)),
                       dispatch_get_global_queue(QOS_CLASS_USER_INITIATED,0),^{ [self turnOff:token]; });
        rc=micSwitch(&dev,YES);
    }
    printf("Hold %u downToSend=%.1fms onCall=%.1fms\n",take+1,(began-edgeTime)*1000,(uptime()-began)*1000);
    if (rc) { [self finish:"on-error"]; if (!failed) state.stringValue=@"开麦请求失败 · 已停止"; }
}

- (void)key:(IOHIDValueRef)value {
    if (ended || !ready) return;
    IOHIDElementRef e=IOHIDValueGetElement(value);
    if (!sideElement(e) || IOHIDElementGetDevice(e)!=keyDevice) return;
    if (IOHIDValueGetLength(value)>4) { [self finish:"key-format"]; return; }
    int v=(int)IOHIDValueGetIntegerValue(value);
    double now=uptime(),age=sideAge(IOHIDValueGetTimeStamp(value));
    if (v!=0 && v!=1) { [self finish:"key-invalid"]; return; }
    if (!sideEdge(&gate,v,now,age)) return;
    if (v && !draining) {
        edgeTime=now-age;
        [self startTake];
    } else if (!v && capturing && !draining) {
        releaseTime=isfinite(age) ? now-age : now;
        [self releaseKey];
    }
}

- (void)stopOnLift {
    [self turnOff:session];
}
- (void)releaseKey {
    if (!capturing || ended || draining) return;
    double sent=uptime();
    [self stopOnLift];
    printf("Hold %u upToSend=%.1fms offCall=%.1fms off=%08x\n",take+1,
           releaseTime?(sent-releaseTime)*1000:-1.,(uptime()-sent)*1000,offStatus);
    if (offStatus) { [self finish:"off-error"]; return; }
    // Hardware is off. Allow already queued notifications to arrive.
    draining=YES;
    drainUntil=fmin(deadline,uptime()+.10);
    state.textColor=NSColor.secondaryLabelColor;
    state.stringValue=@"已关麦 · 处理末尾数据";
    takeState[take].backgroundColor=NSColor.systemGrayColor;
    takeState[take].stringValue=[NSString stringWithFormat:@"第 %u 次已松开   %.2f 秒",take+1,
                                 fmax(0,releaseTime-edgeTime)];
}

- (void)receive:(const uint8_t *)bytes length:(CFIndex)n report:(uint32_t)rid result:(IOReturn)result {
    (void)rid;
    double now=uptime();
    if (!capturing || ended || now>=deadline || (draining && now>=drainUntil) || quitting) return;
    if (result || !bytes || n<=0 || n>micBytes) { errors++; return; }
    reports++;
    MicPacket pkt;
    if (!micParse(bytes,n,&pkt)) return;
    unsigned prior=stats.missing;
    if (!micSequence(&stats,pkt.seq,now)) return;
    pendingLoss+=stats.missing-prior;
    float samples[micSamples];
    unsigned count=0;
    OSStatus rc=sideDecode(decoder,pkt,samples,!stats.good,&count);
    if (rc) { stats.bad++; pendingLoss++; return; }
    if (!firstDecode) firstDecode=uptime();
    double square=0;
    for (unsigned j=0;j<count;j++) square+=(double)samples[j]*samples[j];
    level=10*log10(fmax(1e-12,square/count));
    if (sideAppend(wave,&used,&quality,samples,count,pendingLoss)) {
        stats.good++; stats.samples+=count;
    } else errors++;
    pendingLoss=0;
    memset(samples,0,sizeof samples);
}

- (void)completeTake {
    if (!capturing) return;
    capturing=draining=NO;
    [self turnOff:session];
    failed=offStatus!=0;
    if (packetMode) pkSummary(&inputPipe,false);
    if (used) {
        original[take]=[NSMutableData dataWithLength:used*2];
        clean[take]=[NSMutableData dataWithLength:used*2];
        sideRender(wave,used,&quality,original[take].mutableBytes,clean[take].mutableBytes);
        takeInfo[take]=[NSString stringWithFormat:
            @"第 %u 次 · 试听 %.2f 秒 · 首帧 %.0f ms · 缺 %u 帧 · 补静音 %.0f ms",
            take+1,used/(double)micRate,(firstDecode-edgeTime)*1000,stats.missing,
            quality.padded*1000./micRate];
        [choice setEnabled:YES forSegment:take];
        choice.selectedSegment=take;
    }
    printf("Hold %u received=%u decoded=%u bad=%u errors=%u missing=%u repeats=%u backwards=%u "
           "gapMax=%.1fms downToDecoded=%.1fms audioSamples=%u pad=%u breaks=%u off=%08x\n",take+1,
           reports,stats.good,stats.bad,errors,stats.missing,stats.duplicates,stats.backwards,
           stats.gap*1000,firstDecode?(firstDecode-edgeTime)*1000:-1.,stats.samples,
           quality.padded,quality.discontinuities,offStatus);
    if (used) printf("Float RMS=%.1fdBFS peak=%.4f fullScale=%u gain=%.4f processedPeak=%.4f\n",
                    quality.rms,quality.peak,quality.full,quality.gain,quality.processedPeak);
    double held=fmax(0,(releaseTime?releaseTime:uptime())-edgeTime);
    printf("Hold %u duration=%.3fs physicalRelease=%d\n",take+1,held,releaseTime>0);
    takeState[take].stringValue=[NSString stringWithFormat:@"第 %u 次%@  %.2f 秒  %u 帧",
                                take+1,releaseTime?@"已松开":@"自动停",held,stats.good];
    takeState[take].textColor=NSColor.labelColor;
    takeState[take].backgroundColor=[(stats.good && releaseTime && !failed?NSColor.systemGreenColor:NSColor.systemOrangeColor)
                                     colorWithAlphaComponent:.23];
    take++;
    if (take==1 && decoder) {
        AudioConverterDispose(decoder);
        decoder=secondDecoder;
        secondDecoder=NULL;
    }
    meter.doubleValue=0;
    if (!ended) {
        state.textColor=NSColor.systemGreenColor;
        state.stringValue=stats.good?@"已关麦 · 可再按一次侧键":@"已收到侧键，暂无音频 · 可再按一次";
        hint.stringValue=@"也可按 Esc 结束接收，试听已解码的声音。";
    }
}

- (void)finish:(const char *)reason {
    if (ended) return;
    ended=YES;
    ready=waiting=NO;
    [self completeTake];
    [self detachKey];
    if (packetMode) {
        if (!take) pkSummary(&inputPipe,false);
        close(STDIN_FILENO);
        memset(&inputPipe,0,sizeof inputPipe);
    }
    if (decoder) { AudioConverterDispose(decoder); decoder=NULL; }
    if (secondDecoder) { AudioConverterDispose(secondDecoder); secondDecoder=NULL; }
    memset(wave,0,sizeof wave); memset(buffer,0,sizeof buffer);
    start.enabled=stop.enabled=NO;
    BOOL available=clean[0].length || clean[1].length;
    play.enabled=dryButton.enabled=available && !failed;
    choice.enabled=available && !failed;
    detail.textColor=NSColor.secondaryLabelColor;
    detail.stringValue=@"本轮已结束 · 未保存录音";
    [self showTake];
    state.textColor=failed ? NSColor.systemRedColor : NSColor.labelColor;
    state.stringValue=failed ? @"关麦未确认 · 请断开遥控器" :
        available ? @"已关麦 · 选择录音对比试听" :
        take ? [NSString stringWithFormat:@"已关麦 · 识别 %u 次按键，未解出语音",take] : @"已停止 · 未开麦";
    hint.stringValue=available ? @"仅本机内存保留。关闭窗口后清除。原声可能比优化版响。" :
        @"未保存录音。关闭窗口后结束本轮。";
    if (packetMode && !failed) {
        BOOL interrupted=take && !releaseTime && !strcmp(reason,"stream-end");
        hint.stringValue=interrupted ? @"诊断先结束，末尾可能不完整。试听后请移除蓝牙描述文件。" :
            @"关闭窗口会清除试听音频。请及时移除蓝牙诊断描述文件。";
    }
    printf("Hold finished reason=%s takes=%u playback=%d\n",reason,take,available);
}

- (void)tick {
    if (quitting) { [NSApp terminate:nil]; return; }
    if (ended) return;
    if (packetMode && !ready && window.keyWindow && NSApp.active) [self prepareSide];
    if (ended) return;
    if (packetMode) {
        pkRead(&inputPipe,false,capturing ? liveVoice : ignoreVoice,(__bridge void *)self);
        if (inputPipe.done) { [self finish:"stream-end"]; return; }
    }
    if (!ready) return;
    double now=uptime();
    if (now>=expire) { [self finish:"session-limit"]; return; }
    [self showBudget:now];
    if (now>=conflictCheck) {
        conflictCheck=now+.5;
        if (sideConflict()) { [self finish:"mapping-conflict"]; return; }
    }
    if (!capturing) return;
    if (draining && now>=drainUntil) {
        [self completeTake];
        if (failed || take>=sideTakes) [self finish:"takes-complete"];
        return;
    }
    if (now>=deadline) { [self finish:"hold-limit"]; return; }
    if (draining || now<paintAt) return;
    paintAt=now+.05;
    [self showHeld];
    meter.doubleValue=now-stats.last<.25 ? fmax(0,60+level) : 0;
    NSString *status=stats.good?@"正在收音":@"已请求开麦 · 等待音频";
    double remaining=deadline-now;
    if (packetMode) remaining=fmin(remaining,sideBudget(inputPipe.firstTraffic,now));
    state.stringValue=packetMode && remaining<.8 ? @"请松开侧键 · 即将结束" :
        [NSString stringWithFormat:@"%@   本次约剩 %.1f 秒",status,remaining];
    hint.stringValue=@"请说话，建议离嘴约 15–20 厘米，松开即发送关麦请求。";
}

- (void)audition:(NSButton *)sender {
    NSInteger i=choice.selectedSegment;
    if (!ended || failed || i<0 || i>=sideTakes || !clean[i].length) return;
    [sound stop]; sound=nil;
    memory=sender==dryButton ? original[i] : clean[i];
    [super replay];
}
- (void)windowDidResignKey:(NSNotification *)note {
    if (packetMode && !ended) [self finish:"focus-loss"];
    [super windowDidResignKey:note];
}
- (void)applicationDidFinishLaunching:(NSNotification *)note {
    [super applicationDidFinishLaunching:note];
    window.title=@"A2540 Mic · 按住说话";
    if (ended || !dev.connected) return;
    state.stringValue=packetMode?@"正在核对侧键…":@"未开麦 · 请先准备侧键";
    detail.stringValue=packetMode?@"Apple 诊断 · 最多两次按住说话 · 可能产生系统日志":
        @"直读 HID · 无需蓝牙诊断 · 最多两次按住说话";
    hint.stringValue=@"只共享读取 Siri 侧键。测试窗口失焦或按 Esc 即停止。";
    totals.hidden=YES;
    for (int i=0;i<sideTakes;i++) {
        NSTextField *field=[NSTextField labelWithString:
            [NSString stringWithFormat:@"第 %d 次   ·   等待按下",i+1]];
        field.frame=NSMakeRect(28+i*262,117,250,29);
        field.alignment=NSTextAlignmentCenter;
        field.font=[NSFont monospacedDigitSystemFontOfSize:14 weight:NSFontWeightMedium];
        field.drawsBackground=YES;
        field.backgroundColor=NSColor.controlBackgroundColor;
        [window.contentView addSubview:field];
        takeState[i]=field;
    }
    start.title=packetMode?@"按住侧键":@"准备侧键";
    start.enabled=!packetMode;
    start.keyEquivalent=packetMode?@"":@"\r";
    start.action=@selector(prepareSide);
    play.title=@"试听优化版";
    play.action=@selector(audition:);
    dryButton=[self button:@"试听原声" x:278 action:@selector(audition:)];
    NSArray *buttons=@[start,play,dryButton,stop];
    for (int i=0;i<4;i++) ((NSButton *)buttons[i]).frame=NSMakeRect(21+i*133,23,128,38);
    choice=[NSSegmentedControl segmentedControlWithLabels:@[@"第 1 次",@"第 2 次"]
           trackingMode:NSSegmentSwitchTrackingSelectOne target:self action:@selector(showTake)];
    choice.frame=NSMakeRect(363,267,174,27);
    [choice setEnabled:NO forSegment:0]; [choice setEnabled:NO forSegment:1];
    choice.enabled=NO;
    [window.contentView addSubview:choice];
}
- (void)applicationWillTerminate:(NSNotification *)note {
    [super applicationWillTerminate:note];
    for (int i=0;i<sideTakes;i++) {
        [original[i] resetBytesInRange:NSMakeRange(0,original[i].length)];
        [clean[i] resetBytesInRange:NSMakeRange(0,clean[i].length)];
    }
}
@end
