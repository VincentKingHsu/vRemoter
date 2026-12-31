#ifdef VR_DEV_VOICE
#import "A2540Voice.h"
#import <Cocoa/Cocoa.h>
#include "../../Tools/A2540Mic/a2540-mic-device.h"
#include "../../Tools/A2540Mic/a2540-mic-switch.h"
#include "../../Tools/A2540Mic/a2540-mic-key.h"
#include "../../Tools/A2540Mic/a2540-mic-codec.h"
#include "../../Tools/A2540Mic/a2540-mic-frames.h"
#include "../../Tools/A2540Mic/a2540-mic-quality.h"
#include "../../Tools/A2540Mic/live-output.h"
#include "../../Tools/A2540Mic/Dictation/doubao.h"
#include "../../Tools/A2540Mic/Dictation/boundary.h"
static double uptime(void) { return liveTime(); }
#include "../../Tools/A2540Mic/a2540-mic-packetlogger.h"

#include "SiriMix.h"

static id attribute(AXUIElementRef element, CFStringRef key) {
    CFTypeRef value=NULL;
    if (!element || AXUIElementCopyAttributeValue(element,key,&value)!=kAXErrorSuccess) return nil;
    return CFBridgingRelease(value);
}
// Never read text, selection, document name or clipboard. Bind each hold
// to the foreground app and the same non-secure editable control.
static id editableFocus(pid_t pid) {
    if (pid<=0 || pid==getpid() || IsSecureEventInputEnabled()) return nil;
    AXUIElementRef app=AXUIElementCreateApplication(pid);
    if (!app) return nil;
    AXUIElementSetMessagingTimeout(app,.04f);
    id field=attribute(app,kAXFocusedUIElementAttribute);
    CFRelease(app);
    if (!field || CFGetTypeID((__bridge CFTypeRef)field)!=AXUIElementGetTypeID()) return nil;
    AXUIElementRef ref=(__bridge AXUIElementRef)field;
    AXUIElementSetMessagingTimeout(ref,.04f);
    NSString *role=attribute(ref,kAXRoleAttribute);
    if (![@[@"AXTextArea",@"AXTextField",@"AXComboBox"] containsObject:role ?: @""] ||
        [attribute(ref,kAXSubroleAttribute) isEqual:(__bridge NSString *)kAXSecureTextFieldSubrole])
        return nil;
    Boolean editable=false;
    if (AXUIElementIsAttributeSettable(ref,kAXSelectedTextRangeAttribute,&editable)!=kAXErrorSuccess || !editable)
        return nil;
    return field;
}
static BOOL escapePressed(void) {
    return CGEventSourceKeyState(kCGEventSourceStateCombinedSessionState,kVK_Escape);
}
// The loopback is shared. Verify the named receiving process and check
// for other readers, without changing the default device or opening input.
static NSRunningApplication *skydiveApplication(void) {
    NSArray *apps=[NSRunningApplication runningApplicationsWithBundleIdentifier:@"com.openai.sky.dive"];
    NSRunningApplication *app=apps.count==1 ? apps.firstObject : nil;
    return app.terminated ? nil : app;
}
#include "SkyInput.h"

static BOOL idleVirtualInput(AudioDeviceID device) {
    return virtualReader(device).state==VRQuiet;
}
// Leave room for final delivery without extending the diagnostic window.
static double holdBudget(double remaining) {
    return remaining < 4.25 ? 0 : fmin(micHoldSeconds,remaining-.25);
}
// A quiet controller need not produce unrelated events before mic-on.
// Only the confirmed Skydive path may prime, and only after this press's
// launch response. The press, receiver and watchdog gates remain in force.
static BOOL canPrime(BOOL skydive,BOOL launched,BOOL traffic,double age) {
    return traffic || (skydive && launched && age>=.45 && age<2);
}
// Only a fresh down after this particular offer may request its producer.
// A delayed writer can never turn a tap or an old held key into speech.
typedef enum { NoPress, Debouncing, RequestProducer, AwaitTraffic, StartCapture, DropPress } LaunchStep;
static LaunchStep launchStep(double pressedAt, double now, BOOL down, BOOL valid,
                             BOOL requested, BOOL received) {
    if (!pressedAt) return NoPress;
    double age=now-pressedAt;
    if (!down || !valid || age<0 || age>=2) return DropPress;
    if (age<.14) return Debouncing;
    if (!requested) return RequestProducer;
    return received ? StartCapture : AwaitTraffic;
}
typedef enum { Waiting, Starting, Speaking, Draining, Stopping } VoiceState;
enum { waveCapacity=headLimit+4*micSamples }; // head plus one frame and at most three lost frames
@interface VRVoiceEngine () {
    MicDevices mic;
    IOHIDDeviceRef side;
    AudioConverterRef decoder;
    RemoteFeed audio;
    MicPipe stream;
    MicMetrics stats;
    SideLevel level;
    SideGate gate;
    DictationTail tail;
    VoiceState state;
    int input;
    pid_t ime,target;
    NSRunningApplication *sky;
    VRSkyGate receiver;
    AudioObjectPropertyAddress watchAddress;
    AudioObjectPropertyListenerBlock inputChanged;
    AudioObjectID watchedObject;
    uint64_t inputEpoch;
    id focus;
    float wave[waveCapacity];
    unsigned used,lost,token,completed,packets,delivered,fnDown,fnUp;
    unsigned long long fnToken;
    double expires,deadline,startLimit,stopAt,checkAt,routeAt,focusAt;
    double pendingSince,openedAt,heldSeconds,nextMacCheck;
    double readyAfter; // monotonic, survives the per-sentence reset
    BOOL usedReplay,trafficSeen;
    BOOL retryAfterTimeout;
    int displayedSeconds;
    BOOL claimed,shared,failedOff,formatError,atLimit,startTimedOut;
    atomic_bool aborted,escLatch;
    dispatch_source_t watchdog;
}
@property(nonatomic,readwrite,copy) NSString *message;
@property(nonatomic,readwrite) BOOL finished;
@property(nonatomic,readwrite) BOOL canRepeat;
- (BOOL)skyReady;
- (void)finish:(NSString *)reason;
- (void)decode:(const uint8_t *)bytes length:(size_t)length;
@end

static void voiceValue(void *ctx, IOReturn rc,void *sender,IOHIDValueRef value) {
    VRVoiceEngine *engine=(__bridge VRVoiceEngine *)ctx;
    if (rc || !value || IOHIDValueGetLength(value)>4) { [engine stop]; return; }
    IOHIDElementRef e=IOHIDValueGetElement(value);
    if (!sideElement(e) || IOHIDElementGetDevice(e)!=sender) return;
    CFIndex v=IOHIDValueGetIntegerValue(value);
    if (v==0 || v==1) [engine edge:v==1 stamp:IOHIDValueGetTimeStamp(value)];
    else [engine stop];
}
static void voiceLost(void *ctx,IOReturn rc,void *sender) {
    [(__bridge VRVoiceEngine *)ctx finish:@"A2540 已断开"];
}
static void voicePacket(void *ctx,const uint8_t *bytes,size_t length,double stamp) {
    [(__bridge VRVoiceEngine *)ctx decode:bytes length:length];
}

@implementation VRVoiceEngine
@synthesize acceptsSideStart=_acceptsSideStart;
- (void *)feed { return &audio; }
- (BOOL)speaking { return state==Starting || state==Speaking || state==Draining; }
- (BOOL)captureEnded { return state==Draining || state==Stopping || _canRepeat; }
- (BOOL)sideHeld { return gate.down; }
- (BOOL)escaped { return atomic_load(&escLatch); }
- (NSString *)metrics {
    unsigned written=0,read=0,signal=0;
    for (unsigned i=0;i<liveTakes;i++) {
        LiveTake *t=&audio.writer.takes[i];
        written+=atomic_load(&t->published);
        read+=atomic_load(&t->read);
        signal+=atomic_load(&t->audible);
    }
    @synchronized(self) {
        LiveTake *take=&audio.writer.takes[0];
        return [NSString stringWithFormat:@"macFrames=%llu bothFrames=%llu macSignal=%llu mixedSignal=%llu launch=%d traffic=%d relay=%d shared=%d presses=%u route=%u completed=%u packets=%u written=%u read=%u signal=%u fn=%u/%u micOff=%d esc=%d seconds=%.2f peakMs=%.2f tailMs=%.2f fault=%u formatError=%d missing=%u bad=%u atLimit=%d",
            (unsigned long long)atomic_load(&audio.mix.macFrames),(unsigned long long)atomic_load(&audio.mix.bothFrames),
            (unsigned long long)atomic_load(&audio.mix.macSignal),(unsigned long long)atomic_load(&audio.mix.mixedSignal),
            _producerLaunched,trafficSeen,usedReplay,shared,token,delivered,completed,packets,written,read,signal,fnDown,fnUp,!mic.armed && !failedOff,self.escaped,heldSeconds,
            take->peakQueued*1000./liveRate,tail.queued*1000./liveRate,atomic_load(&audio.writer.fault),
            formatError,stats.missing,stats.bad,atLimit];
    }
}
- (void)muteHardware {
    // Always called under the session lock. One retry on an unconfirmed off.
    if (mic.armed) {
        if (openedAt) { heldSeconds=liveTime()-openedAt; openedAt=0; }
        if (micSwitch(&mic,NO) && micSwitch(&mic,NO)) failedOff=YES;
        else mic.armed=NO;
    }
}
- (void)releaseFn {
    if (fnToken && releaseTrigger(fnToken)) fnUp++;
    fnToken=0;
}
- (void)killOutput {
    atomic_store(&aborted,true);
    muteMac(&audio.mix);
    atomic_store(&audio.writer.active,0);
    @synchronized(self) {
        [self releaseFn];
        [self muteHardware];
    }
}
- (void)cancelByEscape {
    atomic_store(&escLatch,true);
    [self killOutput];
}
// Esc and maximum hold time never depend on AppKit, AX, or a responsive IME.
- (void)checkWatchdog {
    if (escapePressed()) { [self cancelByEscape]; return; }
    @synchronized(self) {
        if (deadline && liveTime()>=deadline) [self killOutput];
    }
}
static BOOL privateInput(int fd) {
    struct stat s;
    int flags=fcntl(fd,F_GETFL);
    return geteuid()!=0 && fd>=0 && flags>=0 && (flags&O_NONBLOCK) &&
        (flags&O_ACCMODE)==O_RDONLY && !fstat(fd,&s) && S_ISFIFO(s.st_mode) &&
        s.st_uid==getuid() && !(s.st_mode&077);
}
- (BOOL)prepare:(int)fd device:(AudioDeviceID)device mapped:(BOOL)mapped {
    input=fd;
    shared=!mapped;
    if (!privateInput(fd) || (_remoteMuted && !_includeMac)) {
        [self finish:@"诊断管道不可用"]; return NO;
    }
    if (@available(macOS 14.2,*)) {} else { [self finish:@"听写需要 macOS 14.2 或更高版本"]; return NO; }
    if (!mayPost() || escapePressed()) { [self finish:@"请检查辅助功能授权并松开 Esc"]; return NO; }
    if (!device || device!=liveDevice()) { [self finish:@"请检查 48 kHz 虚拟麦克风"]; return NO; }
    DBState skyInput=imeState(skydiveApplication().processIdentifier,device);
    if (skyInput==DBTarget || (_skydive && skyInput==DBForeign)) {
        [self finish:@"请先在 Skydive 静音，完成本机授权后再开启语音"]; return NO;
    }
    VRReader initial=virtualReader(device);
    if (initial.state!=VRQuiet) {
        [self finish:initial.replay ? @"请先在 Skydive 静音，再启动遥控器" : @"请退出声音设置并暂停其他虚拟麦克风使用者"];
        return NO;
    }
    if (_skydive) {
        sky=skydiveApplication();
        if (sky && !signedSkydive(sky.processIdentifier)) { [self finish:@"无法验证 Skydive 签名"]; return NO; }
        observeReader(&receiver,sky.processIdentifier,initial,defaultIsLoopback(device));
    } else {
        ime=imePID();
        if (!ime) { [self finish:@"请先切换到豆包输入法"]; return NO; }
        if (imeState(ime,device)!=DBIdle) { [self finish:@"请确认豆包输入法已停止录音"]; return NO; }
    }
    audio.writer.port.id=device;
    if (sideConflict() || !micOpen(&mic)) { [self finish:@"请检查 A2540 连接或按键占用"]; return NO; }
    side=sideFind(&mic);
    if (!side || (!_remoteMuted && sideConverter(&decoder))) { [self finish:@"无法匹配侧键或初始化解码器"]; return NO; }
    if (shared) {
        if (IOHIDDeviceOpen(side,kIOHIDOptionsTypeNone)) {
            CFRelease(side); side=NULL;
            [self finish:@"侧键正在使用，请退出独立工具"]; return NO;
        }
        IOHIDDeviceSetInputValueMatching(side,(__bridge CFDictionaryRef)@{
            @kIOHIDElementUsagePageKey:@12,@kIOHIDElementUsageKey:@4});
        IOHIDDeviceRegisterInputValueCallback(side,voiceValue,(__bridge void *)self);
        IOHIDDeviceRegisterRemovalCallback(side,voiceLost,(__bridge void *)self);
        IOHIDDeviceScheduleWithRunLoop(side,CFRunLoopGetMain(),kCFRunLoopCommonModes);
    }
    _message=@"等待终端授权 · 不要按侧键";
    watchdog=dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER,0,0,
        dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE,0));
    __weak VRVoiceEngine *weakSelf=self;
    dispatch_source_set_timer(watchdog,DISPATCH_TIME_NOW,8*NSEC_PER_MSEC,1*NSEC_PER_MSEC);
    dispatch_source_set_event_handler(watchdog,^{ [weakSelf checkWatchdog]; });
    dispatch_resume(watchdog);
    return YES;
}
// Keep the same side-key edges and Esc watchdog across sentences. A held
// button, pending cancellation or stale packet cannot arm the next take.
- (BOOL)resetForNextInput:(int)fd {
    @synchronized(self) {
        if (!_canRepeat || _finished || atomic_load(&aborted) || deadline || claimed ||
            atomic_load(&audio.selected) || atomic_load(&audio.writer.active) ||
            mic.armed || failedOff || fnToken || !privateInput(fd)) return NO;
        input=fd;
        // The watchdog may still atomically mute writer.active. Never clear
        // that field with a bulk write, even with the HAL detached.
        memset(audio.writer.takes,0,sizeof audio.writer.takes);
        memset(audio.writer.endHost,0,sizeof audio.writer.endHost);
        atomic_store(&audio.writer.callbacks,0);
        atomic_store(&audio.writer.fault,0);
        tail=(DictationTail){0}; stats=(MicMetrics){0}; level=(SideLevel){0};
        memset(wave,0,sizeof wave);
        memset(&stream,0,sizeof stream);
        token=completed=packets=delivered=fnDown=fnUp=lost=used=0;
        expires=pendingSince=openedAt=heldSeconds=routeAt=focusAt=0;
        focus=nil; target=0; state=Waiting;
        formatError=atLimit=startTimedOut=usedReplay=trafficSeen=NO;
        _acceptsSideStart=NO; _canRepeat=NO; _producerLaunched=NO;
        _message=@"正在准备下一句";
        return YES;
    }
}
- (void)appendSamples:(float *)pcm count:(unsigned)n {
    unsigned old=used;
    if (!sideAppendWithin(wave,waveCapacity,&used,&level,pcm,n,lost)) { formatError=YES; return; }
    stats.good++;
    packets++;
    if (_skydive && packets==1) delivered++;
    if (state==Speaking && !livePush(&audio.writer,token,wave+old,used-old)) formatError=YES;
    // Before Fn is confirmed keep only the newest 80 ms. During streaming
    // retain just the history needed to fade a subsequent discontinuity.
    unsigned keep=state==Speaking ? 144 : headLimit;
    if (used>keep) {
        memmove(wave,wave+used-keep,keep*sizeof(float));
        used=keep;
    }
}
- (void)decode:(const uint8_t *)bytes length:(size_t)length {
    if ((state!=Starting && state!=Speaking) || atomic_load(&aborted) || formatError) return;
    MicPacket packet;
    if (!micParse(bytes,length,&packet)) return;
    unsigned missing=stats.missing;
    if (!micSequence(&stats,packet.seq,liveTime())) return;
    lost+=stats.missing-missing;
    float pcm[micSamples];
    unsigned n=0;
    if (sideDecode(decoder,packet,pcm,!stats.good,&n)) { stats.bad++; lost++; return; }
    [self appendSamples:pcm count:n];
    lost=0;
    memset(pcm,0,sizeof pcm);
}
- (void)forgetReceiver {
    muteMac(&audio.mix);
    if (inputChanged) {
        AudioObjectRemovePropertyListenerBlock(watchedObject,&watchAddress,dispatch_get_main_queue(),inputChanged);
        inputChanged=nil;
    }
    watchedObject=0;
    inputEpoch++;
    receiver=(VRSkyGate){0};
    _needsReplayConfirmation=NO;
    self.acceptsSideStart=NO;
}

- (void)inputInvalidated {
    [self forgetReceiver];
    if (self.speaking || (expires && state==Waiting)) [self finish:@"输入已变化 · 已停止传音"];
}

// In addition to polling each active batch, invalidate a consent on a
// short mute/unmute even if it occurs entirely between standby polls.
- (BOOL)watchReplay:(AudioObjectID)object {
    if (@available(macOS 14.2,*)) {
        if (inputChanged || !object) return NO;
        watchAddress=(AudioObjectPropertyAddress){kAudioProcessPropertyIsRunningInput,
            kAudioObjectPropertyScopeGlobal,kAudioObjectPropertyElementMain};
        __weak VRVoiceEngine *weakSelf=self;
        uint64_t epoch=++inputEpoch;
        AudioObjectPropertyListenerBlock block=^(UInt32 count,const AudioObjectPropertyAddress *addresses) {
            VRVoiceEngine *strongSelf=weakSelf;
            if (strongSelf && strongSelf->inputEpoch==epoch) [strongSelf inputInvalidated];
        };
        if (AudioObjectAddPropertyListenerBlock(object,&watchAddress,dispatch_get_main_queue(),block))
            return NO;
        inputChanged=block;
        watchedObject=object;
        return YES;
    }
    return NO;
}

- (BOOL)confirmReplay {
    if (!_skydive || !_needsReplayConfirmation || _finished || expires || gate.down || pendingSince ||
        state!=Waiting || atomic_load(&aborted) || escapePressed() || IsSecureEventInputEnabled()) return NO;
    _needsReplayConfirmation=NO;
    AudioDeviceID device=audio.writer.port.id;
    pid_t pid=sky.processIdentifier;
    VRReader reader=virtualReader(device);
    if (!sky || sky.terminated || !reader.replay || !sameReader(receiver.candidate,reader) ||
        !signedSkydive(pid) || !signedReplay(reader.pid) || ![self watchReplay:reader.object] ||
        !approveReplay(&receiver,pid,virtualReader(device),defaultIsLoopback(device),YES) ||
        ![self skyReady]) {
        [self forgetReceiver];
        return NO;
    }
    return YES;
}

- (DBState)skyRoute {
    if (!sky || sky.terminated || sky.processIdentifier<=0 || sky.processIdentifier!=receiver.sky ||
        receiver.candidate.state!=VRSole) return DBUnknown;
    AudioDeviceID device=audio.writer.port.id;
    if (receiver.candidate.replay) {
        if (!receiver.confirmed || !inputChanged || !defaultIsLoopback(device)) return DBUnknown;
    } else if (receiver.candidate.pid!=sky.processIdentifier) return DBUnknown;
    return imeState(receiver.candidate.pid,device);
}

- (BOOL)skyReady {
    AudioDeviceID device=audio.writer.port.id;
    BOOL ok=[self skyRoute]==DBTarget &&
        readerMatches(receiver,sky.processIdentifier,virtualReader(device),defaultIsLoopback(device));
    if (!ok && receiver.confirmed) [self forgetReceiver];
    return ok;
}

- (NSString *)skyHint {
    _needsReplayConfirmation=NO;
    AudioDeviceID device=audio.writer.port.id;
    NSRunningApplication *current=skydiveApplication();
    if (!current || sky.terminated || sky.processIdentifier!=current.processIdentifier) {
        [self forgetReceiver];
        sky=nil;
        if (!current) return @"请打开 ChatGPT 左栏的 Skydive";
        if (!signedSkydive(current.processIdentifier)) return @"无法验证 Skydive 签名";
        sky=current;
    }
    VRReader r=virtualReader(device);
    BOOL isDefault=defaultIsLoopback(device);
    if (inputChanged && (!sameReader(receiver.candidate,r) || !isDefault)) [self forgetReceiver];
    observeReader(&receiver,sky.processIdentifier,r,isDefault);
    if (r.state==VRUnknown) return receiver.quietUntil>liveTime()
        ? @"正在核对语音输入 · 请稍候" : @"暂时无法核对麦克风占用";
    if (r.state==VRBusy || (r.state==VRSole && !r.replay && r.pid!=sky.processIdentifier))
        return @"请退出声音设置，暂停其他录音";
    if (r.state==VRQuiet) {
        if (!isDefault || imeState(sky.processIdentifier,device)==DBForeign) return @"输入请选择 vRemoteDr 2ch";
        return @"请在 Skydive 点麦克风开启语音";
    }
    if (r.replay) {
        if (!isDefault) return @"输入请选择 vRemoteDr 2ch";
        if (!sameReader(receiver.candidate,r)) return @"先将 Skydive 静音 · 等待开麦提示";
        if (!receiver.confirmed) {
            _needsReplayConfirmation=YES;
            return @"仅 Skydive 开麦时，请点「确认传音」";
        }
    }
    if ([self skyRoute]!=DBTarget || !readerMatches(receiver,sky.processIdentifier,r,isDefault))
        return @"请重新核对语音输入";
    return @"";
}
- (BOOL)monitoringMixer {
    return _skydive && _mixerInFront && _mixerInFront();
}
- (BOOL)validTarget:(BOOL)checkFocus {
    return !atomic_load(&aborted) && !escapePressed() && !IsSecureEventInputEnabled() &&
        NSWorkspace.sharedWorkspace.frontmostApplication.processIdentifier==target &&
        (target!=getpid() || [self monitoringMixer]) &&
        (!checkFocus || (_skydive ? [self skyReady] : (imePID()==ime && imeSelected() && mayPost() &&
            [focus isEqual:editableFocus(target)])));
}
static BOOL ordinaryApp(NSRunningApplication *app) {
    return app && app.processIdentifier!=getpid() &&
        app.activationPolicy==NSApplicationActivationPolicyRegular &&
        ![@[@"com.apple.Terminal",@"com.apple.loginwindow",@"com.apple.SecurityAgent",@"com.apple.systempreferences"]
            containsObject:app.bundleIdentifier ?: @""];
}
// A Skydive press never posts Fn or types into the console. Keep Doubao's
// editable-focus rule and the receiver/secure-input checks independent.
- (BOOL)skyForeground:(NSRunningApplication *)app {
    if (!app || !_skydive) return NO;
    if (app.processIdentifier==getpid()) return [self monitoringMixer];
    return ordinaryApp(app) || (sky && app.processIdentifier==sky.processIdentifier);
}
// Only renew a short output window for the intended, verified receiver.
// A stalled main loop, revoked consent or Esc silences the Mac independently.
- (void)refreshMac {
    if (!_includeMac || _finished || atomic_load(&aborted)) return;
    double now=liveTime();
    if (now<nextMacCheck) return;
    nextMacCheck=now+.035;
    BOOL safe=!IsSecureEventInputEnabled() && !escapePressed() && !atomic_load(&audio.writer.fault);
    if (_skydive) {
        NSRunningApplication *app=NSWorkspace.sharedWorkspace.frontmostApplication;
        safe=safe && (ordinaryApp(app) || app.processIdentifier==getpid() ||
                      (sky && app.processIdentifier==sky.processIdentifier))
            && [self skyReady];
    } else {
        safe=safe && state==Speaking && fnToken && gate.down && [self validTarget:NO] &&
            imeState(ime,audio.writer.port.id)==DBTarget;
        if (safe) {
            VRReader reader=virtualReader(audio.writer.port.id);
            safe=reader.state==VRSole && reader.pid==ime;
        }
    }
    if (!safe) { muteMac(&audio.mix); return; }
    allowMac(&audio.mix,mach_absolute_time());
    if (atomic_load(&aborted)) muteMac(&audio.mix);
}

- (NSString *)targetHint {
    if (liveTime()<readyAfter)
        return retryAfterTimeout ? @"豆包未启动 · 本句已取消，请松开 Siri" : @"长句已结束 · 正在准备下一句";
    if (gate.down || escapePressed()) return @"请先松开侧键和 Esc";
    if (liveTime()<gate.earliest) return @"正在准备下一句";
    NSRunningApplication *app=NSWorkspace.sharedWorkspace.frontmostApplication;
    if (_skydive) {
        NSString *hint=[self skyHint];
        if (IsSecureEventInputEnabled() || ![self skyForeground:app]) {
            _needsReplayConfirmation=NO;
            return @"请切回 Skydive 或普通应用";
        }
        return hint;
    }
    if (!ordinaryApp(app) || IsSecureEventInputEnabled()) return @"请切回文稿并点击正文";
    if (!imeSelected()) return @"请切到豆包输入法（Control＋空格）";
    if (!editableFocus(app.processIdentifier)) return @"请点击可编辑的普通文字框";
    if (imeState(ime,audio.writer.port.id)!=DBIdle) return @"请等待豆包停止录音";
    if (!idleVirtualInput(audio.writer.port.id)) return @"请暂停其他使用虚拟麦克风的应用";
    return @"";
}
- (void)setAcceptsSideStart:(BOOL)allow {
    if (!allow) {
        _acceptsSideStart=NO;
        [self cancelPendingStart];
    } else if (!_acceptsSideStart && !expires && !gate.down && !_finished &&
               !atomic_load(&aborted) && liveTime()>=readyAfter) {
        _acceptsSideStart=YES;
        gate.earliest=fmax(gate.earliest,liveTime());
    }
}
- (BOOL)pendingStart { return pendingSince!=0; }
- (void)cancelPendingStart {
    if (!pendingSince) return;
    pendingSince=0;
    focus=nil;
    _message=@"未开麦 · 请松开后再按住 Siri";
}
- (BOOL)holdStillSafe {
    return gate.down && !atomic_load(&aborted) && [self validTarget:YES] &&
        cleanModifiers() && !sideConflict() && (_skydive || (imeState(ime,audio.writer.port.id)==DBIdle && idleVirtualInput(audio.writer.port.id)));
}
- (BOOL)startConfirmed {
    if (!_acceptsSideStart || _finished || expires ||
        launchStep(pendingSince,liveTime(),gate.down,YES,NO,NO)!=RequestProducer) return NO;
    if (![self holdStillSafe]) { [self cancelPendingStart]; return NO; }
    return YES;
}
- (void)beginCapture:(double)seconds {
    if (_finished || expires || state!=Waiting || !pendingSince || !gate.down ||
        !(seconds>=4.25 && seconds<=63.71)) {
        [self finish:@"本句未启动"]; return;
    }
    _acceptsSideStart=NO;
    expires=liveTime()+seconds;
    _message=@"继续按住 Siri · 正在连接";
}
- (BOOL)startReceiver {
    if (_skydive) {
        // The user already opened this input. Never synthesize Fn, toggle
        // Skydive or treat reaching its input as proof it understood speech.
        usedReplay=receiver.confirmed;
        state=Speaking;
        _message=@"遥控器已开麦 · 正在等音频";
        return YES;
    }
    if (!startTrigger()) return NO;
    fnToken=generation;
    fnDown++;
    state=Starting;
    _message=@"正在启动豆包 · 继续按住";
    return YES;
}
- (void)startPress {
    // Keep the exact AX object checked at the down edge. A late first
    // packet must never redirect a hold to a different field.
    if (state!=Waiting || token || !pendingSince || ![self holdStillSafe] ||
        launchStep(pendingSince,liveTime(),gate.down,YES,YES,YES)!=StartCapture) {
        [self cancelPendingStart]; return;
    }
    pendingSince=0;
    if (!self.claim || !self.claim()) { [self finish:@"其他语音会话正在使用"]; return; }
    claimed=YES;
    pkReadFrom(input,&stream,false,ignoreVoice,NULL);
    if (stream.done || atomic_load(&aborted)) { [self finish:@"诊断输入已停止"]; return; }
    PKText *t=&stream.text;
    t->stream=(PKStream){0};
    if (t->used) t->skip=true;
    stats=(MicMetrics){0}; level=(SideLevel){0}; tail=(DictationTail){0};
    used=lost=0;
    if (!_remoteMuted && AudioConverterReset(decoder)) { [self finish:@"无法重置解码器"]; return; }
    @synchronized(self) {
        if (atomic_load(&aborted) || ![self validTarget:NO]) { [self finish:@"焦点已变化"]; return; }
        double now=liveTime();
        double seconds=holdBudget(expires-now);
        if (!seconds) { [self finish:@"授权剩余时间不足"]; return; }
        deadline=now+seconds;
        startLimit=now+2;
        displayedSeconds=0;
        if (!liveArm(&audio.writer,++token,seconds)) { [self finish:@"输出未就绪"]; return; }
        atomic_store(&audio.selected,true);
        openedAt=now;
        mic.armed=!_remoteMuted;
        if ((!_remoteMuted && micSwitch(&mic,YES)) || atomic_load(&aborted) || ![self validTarget:_skydive] || ![self startReceiver]) {
            [self finish:_skydive ? @"开麦失败或 Skydive 输入已变化" : @"开麦或 Fn 启动失败"]; return;
        }
        routeAt=focusAt=0;
    }
}
- (void)edge:(BOOL)pressed stamp:(uint64_t)stamp {
    if (_finished || atomic_load(&aborted)) return;
    double now=liveTime();
    if (!sideEdge(&gate,pressed,now,sideAge(stamp))) return;
    if (pressed) {
        if (state==Waiting && _acceptsSideStart && !expires) {
            NSRunningApplication *app=NSWorkspace.sharedWorkspace.frontmostApplication;
            if (!app || !cleanModifiers() || escapePressed()) return;
            if (_skydive) {
                if (![self skyForeground:app] || ![self skyReady]) return;
            } else if (!ordinaryApp(app) || !imeSelected()) return;
            target=app.processIdentifier;
            focus=_skydive ? nil : editableFocus(target);
            if ((_skydive || focus) && [self validTarget:NO]) {
                pendingSince=now;
                _message=@"请继续按住 Siri";
            }
            return;
        }
        return;
    }
    [self cancelPendingStart];
    if (state!=Speaking && state!=Starting) return;
    [self drainAt:now];
}
- (void)drainAt:(double)now {
    @synchronized(self) {
        if (!_skydive) muteMac(&audio.mix);
        if (state==Speaking && now<deadline)
            tail=freezeTail(&audio.writer,token,now);
        deadline=fmin(deadline,now+tailBudget(tail.queued));
        [self muteHardware];
        if (failedOff) { [self finish:@"关麦未确认，请断开遥控器"]; return; }
        if (!tail.pending) {
            // A quick release while the IME starts consumes no further
            // audio. Wait for the same IME to settle before a new press.
            liveMute(&audio.writer,token);
            atomic_store(&audio.selected,false);
            deadline=0;
            [self releaseFn];
            state=Stopping;
            stopAt=liveTime();
            _message=_remoteMuted && delivered ? @"Mac 收音已结束" : _skydive ? @"已关麦 · 未送出音频" :
                (startTimedOut ? @"豆包未启动 · 已关麦，请松开 Siri" : @"松开过早 · 等待豆包停录");
            return;
        }
        state=Draining;
        _message=atLimit ? @"本句到时 · 已关麦，请松开 Siri" : @"已关麦 · 送完尾音";
    }
}
- (BOOL)drainIfDue:(double)now {
    if (state!=Speaking) return NO;
    unsigned queued=freezeTail(&audio.writer,token,now).queued;
    if (deadline-now>tailBudget(queued)+.04) return NO;
    atLimit=YES;
    [self drainAt:now];
    return YES;
}
- (void)tick {
    if (_finished) return;
    double now=liveTime();
    if (atomic_load(&aborted) || escapePressed()) {
        if (escapePressed()) [self cancelByEscape];
        [self finish:self.escaped ? @"Esc 已停止" : @"本句已到时限"]; return;
    }
    if (now>=checkAt) {
        checkAt=now+.25;
        if (!mayPost() || !liveValid(audio.writer.port.id) || (!_skydive && imePID()!=ime) || sideConflict()) {
            [self finish:@"权限、语音应用或设备发生变化"]; return;
        }
    }
    if (pendingSince && launchStep(pendingSince,now,gate.down,[self validTarget:NO],
                                  expires>0,NO)==DropPress)
        [self cancelPendingStart];
    // No diagnostic bytes or microphone requests before a deliberate start.
    if (!expires || _canRepeat) return;
    if (state==Waiting && !pendingSince) {
        _message=@"未开麦 · 请等就绪后重新按住";
        _canRepeat=YES;
        return;
    }
    BOOL accepting=state==Starting || state==Speaking;
    // Verify before publishing a new batch, including the first one. Never
    // reroute to another microphone if Skydive stops or changes devices.
    DBState directRoute=DBUnknown;
    if (_skydive && (accepting || state==Draining)) {
        directRoute=[self skyRoute];
        if (directRoute!=DBTarget) { [self finish:@"Skydive 输入已变化 · 已停止传音"]; return; }
    }
    if (state==Waiting || accepting)
        pkReadFrom(input,&stream,false,accepting ? voicePacket : ignoreVoice,(__bridge void *)self);
    trafficSeen=stream.firstTraffic!=0;
    unsigned fault=atomic_load(&audio.writer.fault);
    if (stream.done || formatError || fault) {
        NSString *message=stream.done ? @"诊断已退出 · 请检查授权后重新准备" : @"音频数据异常，已停止";
        if (fault==LiveQueueFault) message=@"虚拟麦克风输出积压，已停止";
        if (fault==LiveLengthFault) message=@"本句音频已达到采样上限";
        if (fault==LiveLayoutFault) message=@"虚拟麦克风输出格式已变化";
        if (stream.text.stream.profile) message=@"请检查 Apple 蓝牙诊断描述文件";
        if (stream.text.denied) message=@"诊断授权失效 · 请重新准备听写";
        [self finish:message]; return;
    }
    if (state==Waiting) {
        if (now>=expires) { [self finish:@"没有诊断数据，请检查蓝牙日志和遥控器"]; return; }
        if (!_remoteMuted && !canPrime(_skydive,_producerLaunched,stream.firstTraffic!=0,now-pendingSince)) return;
        if (launchStep(pendingSince,liveTime(),gate.down,YES,YES,YES)==StartCapture)
            [self startPress];
        else [self cancelPendingStart];
        return;
    }
    if (now>=expires && state!=Stopping) { [self finish:@"本句到时"]; return; }
    BOOL refresh=now>=focusAt;
    if (state!=Stopping && ![self validTarget:refresh]) {
        [self finish:_skydive ? @"前台或虚拟麦克风使用状态已变化" : @"输入焦点已变化"]; return;
    }
    if (refresh) focusAt=now+.12;
    // Include the just-decoded batch in the time reserved for playout.
    // No extension of the microphone, Fn or authorization deadlines.
    if ([self drainIfDue:liveTime()]) return;
    if (now<routeAt && state!=Draining && !refresh) return;
    routeAt=now+.02;
    DBState route=_skydive ? directRoute : imeState(ime,audio.writer.port.id);
    if (!_skydive && route==DBTarget && state!=Stopping && (state==Starting || refresh)) {
        VRReader reader=virtualReader(audio.writer.port.id);
        if (reader.state!=VRSole || reader.pid!=ime) {
            [self finish:@"虚拟麦克风使用状态已变化 · 已停止听写"]; return;
        }
    }
    [self observeRoute:route at:now];
}
- (void)observeRoute:(DBState)route at:(double)now {
    if (_skydive && state==Stopping) {
        if (claimed) self.relinquish();
        claimed=NO;
        completed=tail.pending ? 1 : 0;
        _canRepeat=YES;
        _message=completed ? @"本句已送出 · 遥控器已静音" : @"已关麦 · 未送出音频";
        return;
    }
    if (_skydive && route!=DBTarget) { [self finish:@"Skydive 输入已中断"]; return; }
    if (_skydive && !_remoteMuted && state==Speaking && !packets) {
        if (now>=startLimit) [self finish:@"未收到遥控器音频 · 已关麦"];
        return;
    }
    if (route==DBForeign) { [self finish:@"豆包输入设备不是 vRemoteDr 2ch"]; return; }
    if (state==Stopping) {
        if (route==DBIdle) {
            if (!tail.pending && now-stopAt<.25) return;
            if (startTimedOut && (fnDown!=fnUp || failedOff || mic.armed || atomic_load(&aborted))) {
                [self finish:@"本句未启动 · 停止未确认"]; return;
            }
            if (claimed) self.relinquish();
            claimed=NO;
            completed=(tail.pending || (_remoteMuted && delivered)) ? 1 : 0;
            _canRepeat=YES;
            // Core Audio idle can precede the IME finishing a long transcript.
            // Delay the ready prompt, never queue or replay a press during it.
            retryAfterTimeout=startTimedOut;
            if (startTimedOut || (completed && heldSeconds>=30)) readyAfter=now+1;
            if (startTimedOut) {
                _message=@"豆包未启动 · 本句已取消";
            } else {
                _message=completed ? @"本句结束 · 豆包已停录" : @"松开过早 · 豆包已停录";
            }
        } else if (now-stopAt>1.1) [self finish:@"停录未确认，请检查豆包"];
        return;
    }
    if (state==Starting) {
        if (route==DBTarget) {
            if (![self validTarget:YES] || !publishHead(&audio.writer,token,wave,used)) {
                [self finish:@"首段校验失败"]; return;
            }
            delivered++;
            state=Speaking;
        } else if (now>=startLimit) {
            // The previous transcript may still be settling. Only a verified
            // idle IME with zero published audio can abandon just this press.
            // Never retry Fn or a microphone request on the user's behalf.
            if (route!=DBIdle || delivered || atomic_load(&audio.writer.takes[0].published)) {
                [self finish:@"无法确认豆包输入状态，已停止"]; return;
            }
            startTimedOut=YES;
            [self drainAt:now];
        }
    } else if (route!=DBTarget) {
        [self finish:@"豆包输入中断"];
    } else if (state==Draining) {
        TailStep step=advanceTail(&tail,&audio.writer,now,!atomic_load(&aborted));
        if (step==TailAbort) { [self finish:@"尾音送出超时"]; return; }
        if (step==TailComplete) {
            @synchronized(self) {
                deadline=0;
                [self releaseFn];
                atomic_store(&audio.selected,false);
            }
            stopAt=liveTime();
            state=Stopping;
            _message=_skydive ? (_includeMac ? @"遥控器已关麦" : @"已停止传音 · 用完请在 Skydive 静音")
                              : @"Fn 已释放 · 等待豆包停录";
        }
    }
    if (state==Speaking) {
        int left=(int)ceil(deadline-liveTime());
        if (left>0 && left!=displayedSeconds) {
            displayedSeconds=left;
            _message=[NSString stringWithFormat:@"请说 · 松开 Siri 结束 · 剩 %d 秒",left];
        }
    }
}
- (void)finish:(NSString *)reason {
    if (_finished) return;
    _finished=YES;
    pendingSince=0;
    _acceptsSideStart=NO;
    if (watchdog) { dispatch_source_cancel(watchdog); watchdog=nil; }
    [self killOutput];
    if (_skydive) [self forgetReceiver];
    atomic_store(&audio.selected,false);
    @synchronized(self) {
        deadline=0;
        BOOL uncertain=mic.armed;
        micDispose(&mic);
        if (uncertain) failedOff=YES;
    }
    if (side) {
        if (shared) {
            IOHIDDeviceUnscheduleFromRunLoop(side,CFRunLoopGetMain(),kCFRunLoopCommonModes);
            IOHIDDeviceRegisterInputValueCallback(side,NULL,NULL);
            IOHIDDeviceRegisterRemovalCallback(side,NULL,NULL);
            IOHIDDeviceClose(side,kIOHIDOptionsTypeNone);
        }
        CFRelease(side); side=NULL;
    }
    if (decoder) { AudioConverterDispose(decoder); decoder=NULL; }
    if (claimed) self.relinquish();
    claimed=NO;
    focus=nil; state=Waiting;
    memset(&stream,0,sizeof stream);
    memset(wave,0,sizeof wave);
    _message=failedOff ? @"关麦未确认，请断开遥控器" : reason;
}
- (void)stop { [self finish:self.escaped ? @"Esc 已停止" : (_skydive ? @"已停止传音 · 请在 Skydive 静音" : @"已停止听写")]; }
- (void)dealloc {
    memset(audio.mix.pcm,0,sizeof audio.mix.pcm);
    for (unsigned i=0;i<liveTakes;i++) memset(audio.writer.takes[i].pcm,0,sizeof audio.writer.takes[i].pcm);
}
@end
#endif
