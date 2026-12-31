// Independent receiver. The only input is vRemoteDr 2ch. Retain energy
// and timing, never received samples. Calibration is explicitly user-started.
#import <Cocoa/Cocoa.h>
#import <AVFoundation/AVFoundation.h>
#include "live-output.h"

typedef struct {
    LiveIO port;
    _Atomic unsigned blocks,frames,sound,unbalanced,errors;
    _Atomic uint64_t lastSignal;
    _Atomic unsigned peak;
} Receiver;
static Receiver rx;
static LiveWriter tone;
static OSStatus measure(AudioDeviceID device,const AudioTimeStamp *now,const AudioBufferList *in,
                         const AudioTimeStamp *inTime,AudioBufferList *out,const AudioTimeStamp *outTime,void *ctx) {
    (void)now;(void)inTime;(void)out;(void)outTime;
    Receiver *m=ctx;
    unsigned frames=liveLayout(in);
    if (!frames || device!=m->port.id) { atomic_fetch_add(&m->errors,1); return noErr; }
    unsigned step=in->mNumberBuffers==1?2:1;
    const float *l=in->mBuffers[0].mData,*r=step==2?l+1:in->mBuffers[1].mData;
    float max=0;
    unsigned imbalance=0,signal=0;
    for (unsigned i=0;i<frames;i++) {
        float a=l[i*step],b=r[i*step];
        if (!isfinite(a) || !isfinite(b)) { atomic_fetch_add(&m->errors,1); return noErr; }
        imbalance+=fabsf(a-b)>.0001f;
        max=fmaxf(max,fmaxf(fabsf(a),fabsf(b)));
        signal+=fabsf(a)>.001f;
    }
    if (signal) atomic_store(&m->lastSignal,mach_absolute_time());
    atomic_fetch_add(&m->sound,signal); atomic_fetch_add(&m->unbalanced,imbalance);
    atomic_fetch_add(&m->frames,frames); atomic_fetch_add(&m->blocks,1);
    unsigned peak=(unsigned)(fminf(max,2)*100000),prior=atomic_load(&m->peak);
    while (prior<peak && !atomic_compare_exchange_weak(&m->peak,&prior,peak)) {}
    return noErr;
}
static BOOL receiver(BOOL idle) {
    AudioDeviceID d=liveDevice();
    if (!d || (idle && !liveIdle(d)) || [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio]!=AVAuthorizationStatusAuthorized)
        return NO;
    if (!liveOpen(&rx.port,d,measure,&rx,false)) return NO;
    for (int i=0;i<100 && !atomic_load(&rx.blocks);i++) usleep(5000);
    if (!atomic_load(&rx.blocks) || atomic_load(&rx.errors)) { liveClose(&rx.port); return NO; }
    return YES;
}
static BOOL calibrate(void) {
    if (!receiver(YES)) { puts("Calibration input unavailable or in use."); return NO; }
    BOOL started=liveStart(&tone,rx.port.id);
    usleep(160000);
    unsigned before=atomic_load(&rx.sound);
    BOOL ok=started && !before && liveArm(&tone,1,1.);
    if (ok) {
        float signal[960];
        for (int k=0;k<18;k++) {
            for (unsigned j=0;j<960;j++) signal[j]=.03f*sin(2*M_PI*650*j/liveRate);
            if (!livePush(&tone,1,signal,960)) { ok=NO; break; }
            usleep(20000);
        }
    }
    liveMute(&tone,1);
    usleep(160000);
    unsigned active=atomic_load(&rx.sound);
    usleep(200000);
    liveStop(&tone); liveClose(&rx.port);
    unsigned tail=atomic_load(&rx.sound)-active;
    printf("Calibration baseline=%u sent=%u inputAboveThreshold=%u afterMute=%u stereoDiff=%u errors=%u\n",
           before,atomic_load(&tone.takes[0].read),active,tail,atomic_load(&rx.unbalanced),atomic_load(&rx.errors));
    return ok && active>6000 && !tail && !atomic_load(&rx.unbalanced) && !atomic_load(&rx.errors);
}

@interface CheckMeter : NSObject <NSApplicationDelegate,NSWindowDelegate> {
    NSWindow *panel;
    NSTextField *title,*subtitle;
    NSButton *button;
}
@end
@implementation CheckMeter
- (void)run {
    button.enabled=NO;
    title.stringValue=@"等待麦克风权限 · 仅测 vRemoteDr 2ch";
    [AVCaptureDevice requestAccessForMediaType:AVMediaTypeAudio completionHandler:^(BOOL allowed) {
        dispatch_async(dispatch_get_main_queue(),^{
            if (!allowed) { self->title.stringValue=@"未获权限 · 已停止"; puts("Meter permission denied."); return; }
            if (!self->panel.isVisible) return;
            self->title.stringValue=@"正在测量虚拟设备…";
            [self->panel displayIfNeeded];
            BOOL ok=calibrate();
            self->title.stringValue=ok?@"通过 · 虚拟输入收到信号，停止后静音":@"未通过 · 请关闭窗口并核对计数";
            self->subtitle.stringValue=@"自检已停止。请关闭窗口，等待下一步。";
            printf("Calibration passed=%d\n",ok);
        });
    }];
}
- (void)quit { [NSApp terminate:nil]; }
- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)app { (void)app; return YES; }
- (void)applicationDidFinishLaunching:(NSNotification *)n {
    (void)n;
    panel=[[NSWindow alloc] initWithContentRect:NSMakeRect(0,0,550,215)
        styleMask:NSWindowStyleMaskTitled|NSWindowStyleMaskClosable backing:NSBackingStoreBuffered defer:NO];
    panel.title=@"A2540-Meter · 虚拟麦克风自检"; panel.releasedWhenClosed=NO;
    title=[NSTextField labelWithString:@"vRemoteDr 2ch   ·   48 kHz 双声道"];
    title.font=[NSFont boldSystemFontOfSize:20]; title.frame=NSMakeRect(24,155,508,32);
    subtitle=[NSTextField wrappingLabelWithString:@"仅向虚拟设备发送短测试音并测量回传电平。请先关闭使用该设备的应用。不会打开内置麦克风、播放声音或保存录音。"];
    subtitle.frame=NSMakeRect(24,79,498,63);
    subtitle.font=[NSFont systemFontOfSize:14];
    button=[NSButton buttonWithTitle:@"授权并自检" target:self action:@selector(run)];
    button.frame=NSMakeRect(20,24,145,36);
    NSButton *close=[NSButton buttonWithTitle:@"关闭  Esc" target:self action:@selector(quit)];
    close.keyEquivalent=@"\e"; close.frame=NSMakeRect(387,24,144,36);
    for (NSView *v in @[title,subtitle,button,close]) [panel.contentView addSubview:v];
    [panel center]; [panel makeKeyAndOrderFront:nil]; [NSApp activateIgnoringOtherApps:YES];
    puts("Meter waiting for manual calibration.");
}
@end

// Launched as the user's signed bundle. Never ask for permission from a
// terminal. A stop marker ends the level check even if the writer exits early.
static int watch(NSString *folder) {
    if (![folder.stringByDeletingLastPathComponent isEqual:@"/private/tmp"] ||
        ![folder.lastPathComponent hasPrefix:@"a2540-live."] ||
        !receiver(YES)) { puts("Meter unavailable or busy."); return 1; }
    NSString *stop=[folder stringByAppendingPathComponent:@"stop"];
    double began=liveTime(),next=began;
    unsigned previous=0,peak=0;
    BOOL ended=NO;
    printf("METER READY t=%.3f\n",began);
    while (liveTime()-began<45 && !ended) {
        usleep(100000);
        double now=liveTime();
        unsigned total=atomic_load(&rx.sound);
        unsigned high=atomic_exchange(&rx.peak,0);
        if (high>peak) peak=high;
        if (total!=previous || now>=next) {
            printf("Window t=%.3f signal=%u peak=%.5f\n",now,total-previous,high*.00001);
            next=now+.4;
        }
        previous=total;
        if (now>=began+.1 && (!liveValid(rx.port.id) || atomic_load(&rx.errors))) break;
        ended=[NSFileManager.defaultManager fileExistsAtPath:stop];
    }
    liveClose(&rx.port);
    double last=AudioConvertHostTimeToNanos(atomic_load(&rx.lastSignal))*1.e-9;
    printf("Meter end t=%.3f lastSignal=%.3f blocks=%u inputFrames=%u signal=%u peak=%.5f stereoDiff=%u errors=%u stop=%d\n",
        liveTime(),last,atomic_load(&rx.blocks),atomic_load(&rx.frames),atomic_load(&rx.sound),
        peak*.00001,atomic_load(&rx.unbalanced),atomic_load(&rx.errors),ended);
    return 0;
}
int main(int argc,const char **argv) {
    @autoreleasepool {
        if (!geteuid()) return 2;
        setvbuf(stdout,NULL,_IOLBF,0);
        if (argc==3 && !strcmp(argv[1],"--watch")) return watch([NSString stringWithUTF8String:argv[2]]);
        if (argc!=1) return 2;
        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
        NS_VALID_UNTIL_END_OF_SCOPE CheckMeter *app=[CheckMeter new];
        NSApp.delegate=app;
        [NSApp run];
    }
}
