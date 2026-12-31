// Ordinary user session. Reuse MicHold's exact remote checks, side key,
// timer, decoder and in-memory player. Only main() below may launch.
#define main legacyProbeEntry
#import "a2540-mic-probe.m"
#undef main
#import "DailyHID-Swift.h"
#import <IOKit/hid/IOHIDQueue.h>
#include <assert.h>

enum { rawPath, queuePath, coreReportPath, coreValuePath, requestPath, pathCount };
typedef struct {
    unsigned seen,valid,errors;
    MicCandidate source;
} DailyPath;

static uint64_t registryID(IOHIDDeviceRef d) {
    uint64_t rid=0;
    if (d) IORegistryEntryGetRegistryEntryID(IOHIDDeviceGetService(d),&rid);
    return rid;
}

static uint64_t sideID(MicDevices *m) {
    IOHIDDeviceRef d=sideFind(m);
    uint64_t rid=registryID(d);
    if (d) CFRelease(d);
    return rid;
}

static IOHIDQueueRef inputQueue(IOHIDDeviceRef d) {
    NSArray *items=CFBridgingRelease(IOHIDDeviceCopyMatchingElements(d,NULL,0));
    for (id item in items) {
        IOHIDElementRef e=(__bridge IOHIDElementRef)item;
        if (IOHIDElementGetType(e)!=kIOHIDElementTypeInput_Misc ||
            IOHIDElementGetReportID(e)!=255 ||
            IOHIDElementGetReportSize(e)*IOHIDElementGetReportCount(e)!=1664) continue;
        IOHIDQueueRef q=IOHIDQueueCreate(NULL,d,32,kIOHIDOptionsTypeNone);
        if (!q) break;
        IOHIDQueueAddElement(q,e);
        if (!IOHIDQueueContainsElement(q,e)) { CFRelease(q); break; }
        IOHIDQueueStart(q);
        return q;
    }
    return NULL;
}

@interface Daily : MicHold {
    DailyMonitor *monitor;
    IOHIDQueueRef queue[2];
    uint8_t controlBuffer[micBytes];
    DailyPath path[2][pathCount];
    unsigned monitors,selected,sideUpdates;
    BOOL preparing;
}
- (void)input:(const uint8_t *)p size:(CFIndex)n slot:(unsigned)i path:(unsigned)j status:(IOReturn)r;
@end

static void management(void *ctx,IOReturn r,void *sender,IOHIDReportType type,uint32_t rid,
                       uint8_t *b,CFIndex n) {
    (void)sender; (void)rid;
    if (type==kIOHIDReportTypeInput)
        [(__bridge Daily *)ctx input:b size:n slot:0 path:rawPath status:r];
}

@implementation Daily
- (void)applicationDidFinishLaunching:(NSNotification *)note {
    [super applicationDidFinishLaunching:note];
    window.title=@"A2540-Daily · 普通权限收音";
    if (!dev.connected) return;
    detail.stringValue=@"共享监听管理与音频接口 · 无蓝牙诊断 · 不接入系统麦克风";
    state.stringValue=@"尚未开麦 · 点「准备侧键」后等绿色提示";
    puts("Daily ready for manual request. No diagnostic, microphone OFF.");
}
- (void)prepareSide {
    if (ended || ready || preparing || !dev.connected || !window.keyWindow || !NSApp.active) return;
    preparing=waiting=YES;
    start.enabled=NO; stop.enabled=YES;
    state.stringValue=@"正在准备共享输入…";
    uint64_t control=registryID(dev.control),voice=registryID(dev.voice),side=sideID(&dev);
    queue[0]=inputQueue(dev.control); queue[1]=inputQueue(dev.voice);
    if (!control || !voice || !side || voice==control || !queue[0] || !queue[1] || sideConflict()) {
        [self finish:"unavailable"];
        state.stringValue=@"接口不可共享或存在映射冲突 · 未开麦";
        return;
    }
    IOHIDDeviceRegisterInputReportCallback(dev.control,controlBuffer,sizeof controlBuffer,management,(__bridge void *)self);
    monitor=[DailyMonitor new];
    __weak Daily *weak=self;
    [monitor startControl:control voice:voice side:side handler:^(NSInteger i,NSInteger kind,NSData *data) {
        Daily *app=weak;
        if (!app || app->ended || i<0 || i>2) return;
        if (kind<0) { [app finish:"core-stopped"]; return; }
        if (!kind) {
            app->monitors|=1u<<i;
            return;
        }
        if (i==2) { app->sideUpdates++; return; }
        [app input:data.bytes size:data.length slot:(unsigned)i
              path:kind==1?coreReportPath:coreValuePath status:0];
    }];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,3*NSEC_PER_SEC),dispatch_get_main_queue(),^{
        if (self->preparing && !self->ended) [self finish:"core-timeout"];
    });
}
- (void)tick {
    if (preparing && !ended && monitors==7) {
        preparing=NO;
        puts("Daily shared IF0 + IF5: CoreHID, IOHID reports and queues ready.");
        [super prepareSide];
        if (!ready && !ended) [self finish:"not-active"];
    }
    if (!ended && (preparing || ready)) [self pollQueues];
    [super tick];
}
- (void)pollQueues {
    for (unsigned i=0;i<2;i++) for (int k=0;queue[i] && k<32;k++) {
        IOHIDValueRef v=IOHIDQueueCopyNextValueWithTimeout(queue[i],0);
        if (!v) break;
        if (capturing && sideAge(IOHIDValueGetTimeStamp(v))<=uptime()-began)
            [self input:IOHIDValueGetBytePtr(v) size:IOHIDValueGetLength(v) slot:i path:queuePath status:0];
        CFRelease(v);
    }
}
- (void)resetTake {
    [self pollQueues];
    [super resetTake];
    memset(path,0,sizeof path);
    selected=0;
}
- (void)startTake {
    [super startTake];
    if (!capturing || draining || ended) return;
    __weak Daily *weak=self;
    unsigned token=session;
    __block uint16_t last=0;
    __block BOOL seen=NO;
    [monitor readInput:^BOOL(NSData *data) {
        Daily *app=weak;
        if (!app || app->ended || !app->capturing || app->draining || token!=app->session ||
            uptime()>=app->deadline ||
            (app->selected && app->selected!=1+pathCount+requestPath)) return NO;
        if (!seen) printf("Core HID IF5 input FF response length=%lu\n",(unsigned long)data.length);
        [app input:data.bytes size:data.length slot:1 path:requestPath status:0];
        MicPacket p;
        if (!micParse(data.bytes,data.length,&p) || p.length<65 || p.length>103 ||
            (seen && last==p.seq)) return NO;
        seen=YES; last=p.seq;
        return YES;
    }];
}
- (void)releaseKey {
    [monitor cancelRead];
    [super releaseKey];
}
- (void)receive:(const uint8_t *)p length:(CFIndex)n report:(uint32_t)rid result:(IOReturn)r {
    (void)rid;
    [self input:p size:n slot:1 path:rawPath status:r];
}
- (void)input:(const uint8_t *)p size:(CFIndex)n slot:(unsigned)i path:(unsigned)j status:(IOReturn)r {
    double now=uptime();
    if (ended || !capturing || quitting || now>=deadline || (draining && now>=drainUntil) ||
        i>=2 || j>=pathCount) return;
    DailyPath *lane=&path[i][j];
    if (r || !p || n<1 || n>micBytes) { lane->errors++; return; }
    lane->seen++;
    MicPacket packet;
    if (!micParse(p,n,&packet) || packet.length<65 || packet.length>103) return;
    lane->valid++;
    unsigned key=1+i*pathCount+j;
    if (selected && selected!=key) return;
    if (!selected) {
        // Three consecutive reports on ONE lane. Store only validated Opus
        // frames, normalized without HID prefixes or 208-byte padding.
        unsigned count=packet.length+5;
        const uint8_t *frame=packet.bytes-5;
        MicNotification hit={1,1,frame,count,packet};
        if (!micLockStream(&lane->source,&hit)) return;
        selected=key;
        for (unsigned k=0;k<2;k++)
            [super receive:lane->source.frames[k] length:lane->source.lengths[k] report:0xfa result:0];
        for (unsigned a=0;a<2;a++) for (unsigned b=0;b<pathCount;b++) path[a][b].source=(MicCandidate){0};
    }
    [super receive:p length:n report:0xfa result:0];
}
- (void)completeTake {
    if (!capturing) return;
    [super completeTake];
    for (unsigned i=0;i<2;i++) {
        DailyPath *lane=path[i];
        printf("Daily take=%u IF%u raw=%u queue=%u CoreReport=%u CoreElement=%u request=%u valid=%u errors=%u selected=%u\n",
            take,i?5:0,lane[0].seen,lane[1].seen,lane[2].seen,lane[3].seen,
            lane[4].seen,lane[0].valid+lane[1].valid+lane[2].valid+lane[3].valid+lane[4].valid,
            lane[0].errors+lane[1].errors+lane[2].errors+lane[3].errors+lane[4].errors,selected);
    }
    memset(path,0,sizeof path);
}
- (void)finish:(const char *)reason {
    if (ended) return;
    [super finish:reason];
    printf("Core HID Siri element updates=%u\n",sideUpdates);
    preparing=NO;
    [monitor stop]; monitor=nil;
    for (unsigned i=0;i<2;i++) if (queue[i]) {
        IOHIDQueueStop(queue[i]); CFRelease(queue[i]); queue[i]=NULL;
    }
    if (dev.connected) IOHIDDeviceRegisterInputReportCallback(dev.control,controlBuffer,sizeof controlBuffer,NULL,NULL);
    memset(controlBuffer,0,sizeof controlBuffer);
    if (!failed && !take && dev.connected) state.stringValue=@"已停止 · 未开麦";
    if (!failed && take && !play.enabled)
        detail.stringValue=[NSString stringWithFormat:@"Core HID 侧键变化 %u 次 · 未收到可连续解码的语音帧",sideUpdates];
}
@end

// Synthetic data, with no HID opens. One source intentionally duplicates
// another. The selection must not combine lanes or pre-press samples.
@implementation Daily (Offline)
- (void)offline {
    if (sideConverter(&decoder)) {
        fputs("System Opus decoder unavailable. No device opened.\n",stderr);
        exit(2);
    }
    [self resetTake];
    uint8_t b[209]={0xff,0,0,0,0,93,0xb8,0xff,0xfe};
    deadline=uptime()+4;
    [self input:b size:209 slot:0 path:rawPath status:0];
    assert(!path[0][0].seen);
    capturing=YES; began=edgeTime=uptime();
    for (int k=0;k<6;k++) {
        b[3]=k;
        [self input:b size:209 slot:k%2 path:rawPath status:0];
        [self input:b+1 size:208 slot:1 path:coreValuePath status:0];
        [self input:b size:209 slot:1 path:queuePath status:0];
        if (k<2) assert(!selected && !stats.good);
    }
    assert(selected==1+pathCount+coreValuePath && stats.good==6 && !stats.duplicates && !stats.missing);
    [self finish:"offline"];
    assert(!capturing && ended && !path[1][3].seen && !dev.armed);
    puts("PASS daily source isolation, padded reports, deduplication and shutdown.");
}
@end

static int check(void) {
    MicDevices m={0};
    if (!micFind(&m,NO)) return 1;
    uint64_t a=registryID(m.control),b=registryID(m.voice),c=sideID(&m);
    micDispose(&m);
    if (!a || !b || !c || a==b) return 1;
    __block unsigned readyMask=0; __block BOOL failed=NO;
    DailyMonitor *monitor=[DailyMonitor new];
    [monitor startControl:a voice:b side:c handler:^(NSInteger i,NSInteger kind,NSData *data) {
        (void)data;
        if (kind<0) failed=YES;
        else if (kind==0) readyMask|=1u<<i;
    }];
    double end=uptime()+3;
    while (uptime()<end && !failed && readyMask!=7)
        CFRunLoopRunInMode(kCFRunLoopDefaultMode,.05,false);
    [monitor stop];
    printf("Core HID monitor IF0=%u IF5=%u Siri=%u error=%d. No switch requests.\n",
           readyMask&1,(readyMask>>1)&1,readyMask>>2,failed);
    return !failed && readyMask==7?0:1;
}

int main(int argc,const char **argv) {
    @autoreleasepool {
        if (!getuid() || !geteuid()) return 1;
        setvbuf(stdout,NULL,_IOLBF,0);
        holdMode=YES;
        if (argc==2 && !strcmp(argv[1],"--test")) { [[Daily new] offline]; return 0; }
        if (argc==2 && !strcmp(argv[1],"--check")) return check();
        if (argc!=1) return 2;
        signal(SIGTERM,interrupt); signal(SIGINT,interrupt);
        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
        NS_VALID_UNTIL_END_OF_SCOPE Daily *app=[Daily new];
        NSApp.delegate=app;
        [NSApp run];
    }
}
