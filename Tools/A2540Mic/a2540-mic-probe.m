// Standalone, opt-in, bounded remote microphone trial. Only the hold
// modes observe the physical Siri button. No virtual output or Mac mic.
#import <Cocoa/Cocoa.h>
#include <signal.h>
#include "a2540-mic-device.h"
#include "a2540-mic-codec.h"

static volatile sig_atomic_t quitting;
static void interrupt(int s) { (void)s; quitting=1; }
static double uptime(void) { return NSProcessInfo.processInfo.systemUptime; }
#include "a2540-mic-diagnostic.h"
#include "a2540-mic-packetlogger.h"
static BOOL diagnosticMode,packetMode,holdMode;
static MicPipe inputPipe;
static const double duration=8;
static const unsigned maxSamples=micRate*9;

#include "a2540-mic-switch.h"

@interface MicProbe : NSObject <NSApplicationDelegate, NSWindowDelegate> {
    MicDevices dev;
    NSWindow *window;
    NSTextField *state,*detail,*totals,*hint;
    NSLevelIndicator *meter;
    NSButton *start,*stop,*play;
    NSSound *sound;
    MicDiagnostic *diagnostic;
    BOOL waiting,finishedDiagnostic;
    double consentDeadline;
    NSMutableData *memory;
    AudioConverterRef decoder;
    MicMetrics stats;
    uint8_t buffer[micBytes];
    unsigned reports, values, errors, b8, session, maxLength, blocks[8];
    uint32_t lastReport;
    double began,deadline,level,peakBlocks[8];
    BOOL capturing,removed,failed,finishing;
    IOReturn offStatus;
}
- (void)finish:(const char *)reason;
- (void)receive:(const uint8_t *)bytes length:(CFIndex)n report:(uint32_t)rid result:(IOReturn)result;
@end

static void micReport(void *ctx, IOReturn result, void *sender, IOHIDReportType type,
                      uint32_t report, uint8_t *bytes, CFIndex length) {
    (void)sender;
    if (!diagnosticMode && !packetMode && type==kIOHIDReportTypeInput)
        [(__bridge MicProbe *)ctx receive:bytes length:length report:report result:result];
}

@implementation MicProbe
static void micRemoved(void *ctx, IOReturn r, void *sender) {
    (void)r; (void)sender;
    MicProbe *p=(__bridge MicProbe *)ctx;
    p->removed=YES;
    [p finish:"disconnect"];
    p->start.enabled=NO;
    p->state.stringValue=@"连接已断开 · 请退出后重新启动";
}

static void micValue(void *ctx, IOReturn r, void *sender, IOHIDValueRef value) {
    (void)sender;
    MicProbe *p=(__bridge MicProbe *)ctx;
    if (!diagnosticMode && !packetMode && !r && p->capturing && value && uptime()<p->deadline) p->values++;
}

static void liveVoice(void *ctx,const uint8_t *bytes,size_t n,double stamp) {
    (void)stamp;
    [(__bridge MicProbe *)ctx receive:bytes length:(CFIndex)n report:0xfa result:noErr];
}

- (void)receive:(const uint8_t *)bytes length:(CFIndex)n report:(uint32_t)rid result:(IOReturn)result {
    double now=uptime();
    if (!capturing || now>=deadline || quitting) return;
    if (result || !bytes || n<=0 || n>micBytes) { errors++; return; }
    reports++;
    lastReport=rid;
    if ((unsigned)n>maxLength) maxLength=(unsigned)n;
    if (memchr(bytes,0xb8,n)) b8++;
    MicPacket pkt;
    if (!micParse(bytes,n,&pkt) || !micSequence(&stats,pkt.seq,now)) return;
    int16_t pcm[micSamples];
    unsigned produced=0;
    OSStatus err=micDecode(decoder,pkt,pcm,stats.good==0,&produced);
    if (err || stats.samples+produced>maxSamples) {
        if (!stats.bad++) printf("First decode error=%d\n",(int)err);
    } else {
        level=micLevel(&stats,pcm,produced);
        unsigned second=(unsigned)fmax(0,now-began);
        if (second<8) {
            blocks[second]++;
            peakBlocks[second]=fmax(peakBlocks[second],level);
        }
        [memory appendBytes:pcm length:produced*2];
    }
    memset(pcm,0,sizeof pcm);
}

- (void)clearAudio {
    [sound stop];
    sound=nil;
    play.enabled=NO;
    if (memory.length) [memory resetBytesInRange:NSMakeRange(0,memory.length)];
    memory=nil;
}
- (void)replay {
    if (capturing || !memory.length || !play.enabled) return;
    // Only an explicit local replay uses the current audio output.
    if (!sound) {
        uint32_t n=(uint32_t)memory.length;
        uint32_t header[]={0x46464952,n+36,0x45564157,0x20746d66,16,0x00010001,
                           micRate,micRate*2,0x00100002,0x61746164,n};
        NSMutableData *wav=[NSMutableData dataWithBytes:header length:sizeof header];
        [wav appendData:memory];
        sound=[[NSSound alloc] initWithData:wav];
    }
    [sound stop];
    if (![sound play]) hint.stringValue=@"无法试听 · 未切换设备";
}

- (void)turnOff:(unsigned)token {
    @synchronized(self) {
        if (!dev.armed || token!=session) return;
        offStatus=micSwitch(&dev,NO);
        if (offStatus) offStatus=micSwitch(&dev,NO);
        dev.armed=offStatus!=0;
    }
}
- (void)diagnosticMessage:(MicMessage)message data:(NSData *)data {
    if (finishedDiagnostic || removed || quitting) return;
    if (message==MicFrame) {
        if (capturing) [self receive:data.bytes length:data.length report:0xfa result:noErr];
        return;
    }
    if (message==MicReady) {
        // Let an immediately following profile-required record win.
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,150*NSEC_PER_MSEC),dispatch_get_main_queue(),^{
            if (self->finishedDiagnostic || ![self->diagnostic canRecord]) return;
            if (!self->waiting || !self->window.keyWindow || !NSApp.active) {
                [self finish:"inactive"]; return;
            }
            self->waiting=NO;
            puts("Diagnostic service responded, checking remote audio.");
            [self begin];
            if (!self->capturing) [self finish:"no-capture"];
        });
        return;
    }
    [self finish:"diagnostic-end"];
    NSString *reason=message==MicNeedsProfile ? @"系统要求蓝牙描述文件" :
        message==MicNotAllowed ? @"系统未允许蓝牙诊断" :
        message==MicNoResponse ? @"诊断服务未在 2 秒内确认" :
        message==MicLimit ? @"已达到诊断上限" : @"诊断服务不可用";
    if (!failed) state.stringValue=[reason stringByAppendingString:@" · 已停止"];
    printf("Diagnostic result=%s\n",reason.UTF8String);
}
- (void)requestDiagnostic {
    if (diagnostic || removed || !dev.connected || quitting) return;
    start.enabled=NO;
    diagnostic=[MicDiagnostic new];
    state.stringValue=@"等待系统授权 · 麦克风关闭";
    [window displayIfNeeded];
    if (![diagnostic authorize] || removed || quitting) {
        [diagnostic shutdown];
        state.stringValue=@"未获得授权或设备不可用 · 已停止";
        return;
    }
    // The system authentication sheet can cause delayed focus changes.
    // Do not connect until the user returns and explicitly starts a trial.
    consentDeadline=uptime()+25;
    start.title=@"开始本轮";
    start.action=@selector(connectDiagnostic);
    start.enabled=YES;
    stop.enabled=YES;
    state.stringValue=@"已授权 · 点「开始本轮」才连接";
    hint.stringValue=@"请在 25 秒内开始。按 Esc 可取消并释放临时授权。";
}
- (void)connectDiagnostic {
    if (!consentDeadline || finishedDiagnostic || removed || quitting ||
        !window.keyWindow || !NSApp.active || uptime()>=consentDeadline) {
        [self finish:"not-in-front"]; return;
    }
    start.enabled=NO;
    consentDeadline=0;
    __weak MicProbe *weak=self;
    BOOL ok=[diagnostic connectOnce:^(MicMessage message,NSData *data) {
        [weak diagnosticMessage:message data:data];
    }];
    if (ok && !removed && !quitting) {
        waiting=YES;
        stop.enabled=YES;
        state.stringValue=@"正在核对诊断服务 · 麦克风关闭";
        hint.stringValue=@"请等红色提示再说话。需要额外配置时自动停止。";
    } else {
        [diagnostic shutdown];
        state.stringValue=@"未获得授权或服务不可用 · 已停止";
    }
}
- (void)begin {
    if (capturing || removed || failed || finishing || !dev.connected || quitting) return;
    if (packetMode) {
        if (!waiting || finishedDiagnostic || !window.keyWindow || !NSApp.active) return;
        pkRead(&inputPipe,false,ignoreVoice,NULL);
        if (inputPipe.done) { [self finish:"stream-end"]; return; }
        // Do not count or replay anything from before the user's click.
        printf("Before start received=%u ACLorATT=%u L2CAP=%u skippedLines=%u\n",
               inputPipe.text.received,inputPipe.text.known,inputPipe.text.l2cap,inputPipe.text.oversize);
        inputPipe.text.l2cap=0;
        inputPipe.text.tooLong=inputPipe.text.otherMedium=inputPipe.text.otherSize=0;
        inputPipe.text.received=inputPipe.text.known=inputPipe.text.oversize=0;
        inputPipe.text.stream=(PKStream){0};
        if (inputPipe.text.used) inputPipe.text.skip=true;
        waiting=NO;
    }
    [self clearAudio];
    stats=(MicMetrics){0};
    reports=values=errors=lastReport=b8=maxLength=0;
    level=-120;
    for (int i=0;i<8;i++) { peakBlocks[i]=-120; blocks[i]=0; }
    OSStatus err=micConverter(&decoder,false);
    if (err) {
        if (packetMode) [self finish:"decoder-unavailable"];
        state.stringValue=@"无法创建系统 Opus 解码器";
        printf("Decoder unavailable err=%d\n",(int)err);
        return;
    }
    memory=[NSMutableData dataWithCapacity:maxSamples*2];
    start.enabled=NO;
    stop.enabled=YES;
    state.stringValue=@"正在请求开启 A2540 麦克风…";
    [window displayIfNeeded];
    unsigned token;
    IOReturn rc;
    @synchronized(self) {
        token=++session;
        offStatus=0;
        dev.armed=YES;
        began=uptime();
        deadline=began+duration;
        capturing=YES;
        // Cleanup also runs if the AppKit thread stalls. The token keeps an
        // older deadline from disarming a newer recording.
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,8*NSEC_PER_SEC),
                       dispatch_get_global_queue(QOS_CLASS_USER_INITIATED,0),^{
            [self turnOff:token];
        });
        printf("Trial %u started. Remote only, max 8 s.\n",token);
        rc=micSwitch(&dev,YES);
    }
    if (rc) { [self finish:"on-error"]; state.stringValue=@"开麦请求未成功 · 已停止"; return; }
    hint.stringValue=@"仅对着遥控器说话。前后各留约 1 秒安静时间。";
    [self tick];
}
- (void)stop { [self finish:"manual"]; }
- (void)finish:(const char *)reason {
    if (packetMode && !finishedDiagnostic) {
        finishedDiagnostic=YES;
        waiting=NO;
        close(STDIN_FILENO);
        start.enabled=stop.enabled=NO;
        pkSummary(&inputPipe,false);
        if (!capturing) {
            state.stringValue=inputPipe.text.stream.profile ? @"要求蓝牙描述文件 · 未开麦" :
                @"诊断已结束 · 未开麦";
            hint.stringValue=@"本轮已停止，未保存蓝牙数据。";
        }
        printf("PacketLogger stop=%s capture=%d\n",reason,capturing);
        memset(&inputPipe,0,sizeof inputPipe);
    }
    if (diagnostic && !finishedDiagnostic) {
        printf("Diagnostic stop: %s waiting=%d capture=%d\n",reason,waiting,capturing);
        consentDeadline=0;
        start.enabled=NO;
        if (!capturing) {
            state.stringValue=@"诊断已停止 · 未启用麦克风";
            hint.stringValue=@"本轮已结束，没有保存蓝牙数据。";
        }
        [diagnostic shutdown];
        finishedDiagnostic=YES;
        waiting=NO;
        stop.enabled=NO;
    }
    if (!capturing || finishing) return;
    finishing=YES;
    capturing=NO;
    [self turnOff:session];
    failed=offStatus!=0;
    double secs=uptime()-began;
    if (decoder) { AudioConverterDispose(decoder); decoder=NULL; }
    memset(buffer,0,sizeof buffer);
    printf("Trial %u end=%s elapsed=%.3fs off=%08x reports=%u values=%u errors=%u reportID=%02x maxLength=%u containsB8=%u\n",
           session,reason,secs,offStatus,reports,values,errors,lastReport,maxLength,b8);
    printf("Parsed=%u decoded=%u bad=%u missing=%u repeats=%u backwards=%u maxGap=%.1fms samples=%u peak=%.4f clipped=%u\n",
           stats.packets,stats.good,stats.bad,stats.missing,stats.duplicates,stats.backwards,
           stats.gap*1000,stats.samples,stats.peak,stats.clipped);
    if (stats.samples) {
        printf("RMS=%.1fdBFS per-second decoded/peak-dBFS:",10*log10(fmax(1e-12,stats.power/stats.samples)));
        for (int i=0;i<8;i++) printf(" %u/%.1f",blocks[i],peakBlocks[i]);
        puts("");
    }
    stop.enabled=NO;
    start.enabled=!failed && !removed && !diagnosticMode && !packetMode;
    play.enabled=stats.good>0 && !failed;
    meter.doubleValue=0;
    state.textColor=failed ? NSColor.systemRedColor : NSColor.labelColor;
    state.stringValue=failed ? @"关麦未确认 · 请断开遥控器" :
        stats.good ? @"已停止 · 可试听本轮声音" : reports ? @"已停止 · 未解出语音" :
        packetMode ? @"已停止 · 未找到连续的语音通知" : @"已停止 · 音频接口未收到报告";
    hint.stringValue=@"本轮只保留在内存中，重试或退出即清除。";
    [self counts];
    finishing=NO;
}
- (void)counts {
    totals.stringValue=[NSString stringWithFormat:@"%@  %u     Opus 帧  %u     已解码  %u     音频  %.2f 秒",
                        packetMode ? @"语音通知" : @"接口报告",reports,stats.packets,stats.good,stats.samples/(double)micRate];
}
- (void)tick {
    if (quitting) { [NSApp terminate:nil]; return; }
    if (packetMode && !finishedDiagnostic) {
        pkRead(&inputPipe,false,capturing ? liveVoice : ignoreVoice,(__bridge void *)self);
        if (inputPipe.done) {
            BOOL profile=inputPipe.text.stream.profile;
            [self finish:"stream-end"];
            if (profile && !failed) state.stringValue=@"系统要求蓝牙描述文件 · 已停止";
            return;
        }
    }
    if (consentDeadline && uptime()>=consentDeadline) {
        [self finish:"authorization-expired"];
        state.stringValue=@"已超时 · 授权释放，未连接";
    }
    if (!capturing) return;
    double remain=deadline-uptime();
    if (remain<=0) { [self finish:"timeout"]; return; }
    state.textColor=NSColor.systemRedColor;
    state.stringValue=[NSString stringWithFormat:@"正在测试遥控器麦克风   %@%.1f 秒",
                       packetMode ? @"最多 " : @"",remain];
    meter.doubleValue=uptime()-stats.last<.25 ? fmax(0,60+level) : 0;
    [self counts];
}
- (NSTextField *)line:(NSString *)title y:(CGFloat)y size:(CGFloat)size bold:(BOOL)bold {
    NSTextField *field=[NSTextField labelWithString:title];
    field.frame=NSMakeRect(28,y,515,32);
    field.font=[NSFont systemFontOfSize:size weight:bold ? NSFontWeightSemibold : NSFontWeightRegular];
    [window.contentView addSubview:field];
    return field;
}
- (NSButton *)button:(NSString *)title x:(CGFloat)x action:(SEL)action {
    NSButton *button=[NSButton buttonWithTitle:title target:self action:action];
    button.frame=NSMakeRect(x,24,164,38);
    button.enabled=NO;
    [window.contentView addSubview:button];
    return button;
}
- (void)applicationDidFinishLaunching:(NSNotification *)note {
    (void)note;
    window=[[NSWindow alloc] initWithContentRect:NSMakeRect(0,0,568,318)
        styleMask:NSWindowStyleMaskTitled|NSWindowStyleMaskClosable backing:NSBackingStoreBuffered defer:NO];
    window.releasedWhenClosed=NO;
    window.title=@"A2540 Mic · 独立测试";
    window.delegate=self;
    [window center];
    [self line:@"Siri Remote   /   A2540" y:260 size:22 bold:YES];
    detail=[self line:@"正在核对管理接口和音频接口…" y:229 size:14 bold:NO];
    detail.textColor=NSColor.secondaryLabelColor;
    state=[self line:@"未开启麦克风" y:188 size:19 bold:YES];
    meter=[[NSLevelIndicator alloc] initWithFrame:NSMakeRect(28,165,512,13)];
    meter.levelIndicatorStyle=NSLevelIndicatorStyleContinuousCapacity;
    meter.maxValue=60;
    [window.contentView addSubview:meter];
    totals=[self line:@"" y:118 size:15 bold:NO];
    [self counts];
    hint=[self line:@"点开始后再说话，无需按 Siri 键。不会启用 Mac 麦克风。" y:81 size:14 bold:NO];
    hint.textColor=NSColor.secondaryLabelColor;
    start=[self button:@"开始 8 秒测试" x:22 action:@selector(begin)];
    play=[self button:@"试听本轮" x:200 action:@selector(replay)];
    stop=[self button:@"停止  Esc" x:380 action:@selector(stop)];
    stop.keyEquivalent=@"\e";
    if (micOpen(&dev)) {
        IOHIDDeviceRegisterRemovalCallback(dev.voice,micRemoved,(__bridge void *)self);
        IOHIDDeviceRegisterRemovalCallback(dev.control,micRemoved,(__bridge void *)self);
        IOHIDDeviceRegisterInputReportCallback(dev.voice,buffer,sizeof buffer,micReport,(__bridge void *)self);
        IOHIDDeviceRegisterInputValueCallback(dev.voice,micValue,(__bridge void *)self);
        IOHIDDeviceScheduleWithRunLoop(dev.voice,CFRunLoopGetMain(),kCFRunLoopCommonModes);
        IOHIDDeviceScheduleWithRunLoop(dev.control,CFRunLoopGetMain(),kCFRunLoopCommonModes);
        detail.stringValue=@"仅使用遥控器  ·  共享接口 0 和 5  ·  不保存录音";
        start.enabled=YES;
        if (diagnosticMode) {
            start.title=@"请求系统授权";
            start.action=@selector(requestDiagnostic);
            detail.stringValue=@"一次性蓝牙诊断  ·  系统流量只在内存筛选  ·  最长 10 秒";
            hint.stringValue=@"授权后等红色提示再说话。若要求额外配置，测试自动停止。";
        } else if (packetMode) {
            waiting=YES;
            stop.enabled=YES;
            state.stringValue=@"已收到诊断数据 · 请按回车开始";
            start.title=@"开始本轮  ↩";
            start.keyEquivalent=@"\r";
            detail.stringValue=@"Apple PacketLogger  ·  系统诊断可能写入本机日志";
            hint.stringValue=@"看到红色提示再说话。诊断结束即关麦，最多录制 8 秒。";
        }
        puts("Ready for manual test. Mic OFF.");
    } else {
        if (packetMode) [self finish:"device-unavailable"];
        detail.stringValue=@"未找到唯一匹配的 A2540 或接口不可用。请退出后重试。";
    }
    [NSWorkspace.sharedWorkspace.notificationCenter addObserverForName:NSWorkspaceWillSleepNotification
        object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n) {
            (void)n; [self finish:"sleep"];
        }];
    NSTimer *timer=[NSTimer timerWithTimeInterval:holdMode ? .01 : packetMode ? .02 : .10 repeats:YES block:^(NSTimer *t) {
        (void)t; [self tick];
    }];
    [NSRunLoop.mainRunLoop addTimer:timer forMode:NSRunLoopCommonModes];
    [window makeKeyAndOrderFront:nil];
    [NSApp activateIgnoringOtherApps:YES];
}
- (void)windowDidResignKey:(NSNotification *)note {
    (void)note;
    if (capturing || waiting) [self finish:"focus-loss"];
    [sound stop];
}
- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)app {
    (void)app; return YES;
}
- (void)applicationWillTerminate:(NSNotification *)note {
    (void)note; [self finish:"quit"]; [self turnOff:session]; [self clearAudio];
    if (dev.connected) {
        IOHIDDeviceUnscheduleFromRunLoop(dev.voice,CFRunLoopGetMain(),kCFRunLoopCommonModes);
        IOHIDDeviceUnscheduleFromRunLoop(dev.control,CFRunLoopGetMain(),kCFRunLoopCommonModes);
    }
    @synchronized(self) { micDispose(&dev); }
    puts("Closed microphone probe.");
}
@end

#include "a2540-mic-hold.h"

int main(int argc,const char **argv) {
    @autoreleasepool {
        setvbuf(stdout,NULL,_IOLBF,0);
        if (argc==2 && !strcmp(argv[1],"--inspect")) {
            MicDevices m={0};
            BOOL ok=micFind(&m,YES);
            micDispose(&m);
            return ok ? 0 : 1;
        }
        signal(SIGTERM,interrupt); signal(SIGINT,interrupt);
        if (argc==2 && !strcmp(argv[1],"--pklg")) return pkOffline(true);
        if (argc==2 && !strcmp(argv[1],"--tpdr")) return pkOffline(false);
        if (argc==2 && !strcmp(argv[1],"--check-hold")) {
            MicDevices devices={0};
            IOHIDDeviceRef key=micFind(&devices,NO)?sideFind(&devices):NULL;
            BOOL ok=key!=NULL;
            if (key) CFRelease(key);
            micDispose(&devices);
            printf("Shared Siri descriptor matched, no known mapping conflict=%d\n",ok);
            return ok?0:1;
        }
        diagnosticMode=argc==2 && !strcmp(argv[1],"--diagnostic");
        holdMode=argc==2 && (!strcmp(argv[1],"--hold-hid") || !strcmp(argv[1],"--hold-packet"));
        packetMode=argc==2 && (!strcmp(argv[1],"--packetlogger") || !strcmp(argv[1],"--hold-packet"));
        if ((argc!=1 && !diagnosticMode && !packetMode && !holdMode) || (holdMode && geteuid()==0)) return 2;
        if (packetMode && !pkWait(&inputPipe)) {
            pkSummary(&inputPipe,false);
            puts(inputPipe.text.stream.profile ? "需要蓝牙描述文件，已停止，未开麦。" :
                 inputPipe.text.denied ? "未取得权限，未开麦。" : "没有可用的实时诊断流，未开麦。");
            return 1;
        }
        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
        NS_VALID_UNTIL_END_OF_SCOPE MicProbe *app=holdMode?[MicHold new]:[MicProbe new];
        NSApp.delegate=app;
        [NSApp run];
    }
    return 0;
}
