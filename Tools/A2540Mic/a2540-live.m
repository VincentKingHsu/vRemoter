// Independent A2540 -> vRemoteDr trial. No microphone permission, default
// device selection, mapping edits, sample files or audio playback in this app.
#define main legacyProbeEntry
#import "a2540-mic-probe.m"
#undef main
#include "live-output.h"
#include <assert.h>

@interface MicLive : MicHold {
    LiveWriter writer;
    double routeCheck,lastProgress;
    unsigned lastBlocks;
    BOOL outputLost;
}
@end

@implementation MicLive
- (void)applicationDidFinishLaunching:(NSNotification *)note {
    [super applicationDidFinishLaunching:note];
    window.title=@"A2540 Live · vRemoteDr 2ch";
    start.hidden=choice.hidden=play.hidden=dryButton.hidden=YES;
    stop.frame=NSMakeRect(354,22,190,38);
    stop.title=@"停止并静音  Esc";
    if (ended || !dev.connected) return;
    state.stringValue=@"检查虚拟麦克风输出…";
    detail.stringValue=@"vRemoteDr 2ch   ·   48 kHz   ·   仅遥控器   ·   不保存录音";
    hint.stringValue=@"按住 Siri 侧键说话，松开静音。Esc 或离开窗口就停止。";
    if (!liveStart(&writer,liveDevice())) {
        outputLost=YES;
        [self finish:"no-live-output"];
        return;
    }
    lastProgress=liveTime(); routeCheck=lastProgress+.25;
    printf("Live output ready t=%.3f callbacks=%u\n",lastProgress,atomic_load(&writer.callbacks));
}
- (void)prepareSide {
    if (!writer.port.proc || outputLost || atomic_load(&writer.fault)) return;
    [super prepareSide];
    if (ready) {
        state.stringValue=@"已就绪 · 按住 Siri 侧键向虚拟麦克风说话";
        hint.stringValue=@"每次最多 4 秒。松开静音，Esc 或切换窗口结束。";
    }
}
- (void)startTake {
    if (!writer.port.proc || !liveValid(writer.port.id) || atomic_load(&writer.fault)) {
        outputLost=YES; [self finish:"route-change"]; return;
    }
    [super startTake];
    if (!capturing || ended || draining || !dev.armed) return;
    @synchronized(self) {
        if (!dev.armed || !liveArm(&writer,session,fmin(4.,deadline-uptime()))) {
            outputLost=YES; [self finish:"gate-rejected"]; return;
        }
    }
    printf("Gate down take=%u t=%.3f\n",take+1,liveTime()-(uptime()-edgeTime));
}
- (void)turnOff:(unsigned)token {
    // Called both synchronously on the key edge and by the original watchdog.
    // The generation check prevents a stale timeout from muting the next hold.
    liveMute(&writer,token);
    [super turnOff:token];
}
- (BOOL)drainOnLift { return NO; }
- (void)stopOnLift {
    // Only a normal physical release may leave pre-release PCM in flight.
    // Watchdog and emergency paths still go through turnOff: and mute.
    if ([self drainOnLift]) [super turnOff:session];
    else [self turnOff:session];
}
- (void)releaseKey {
    if (!capturing || ended || draining) return;
    printf("Gate up take=%u t=%.3f\n",take+1,liveTime());
    [super releaseKey];
    if (draining && !failed && ![self drainOnLift]) state.stringValue=@"已松开 · 虚拟输出静音";
}
- (void)publishFrom:(unsigned)before {
    livePush(&writer,session,wave+before,used-before);
}
- (void)receive:(const uint8_t *)b length:(CFIndex)n report:(uint32_t)rid result:(IOReturn)rc {
    if (!capturing || ended || draining || atomic_load(&writer.active)!=session || quitting) return;
    unsigned before=used;
    [super receive:b length:n report:rid result:rc];
    // The same frame parser, three-frame source lock and float decoder as the
    // audition tool. Publish each block as soon as decoded, never at key-up.
    if (used>before) [self publishFrom:before];
}
- (void)completeTake {
    if (!capturing) return;
    unsigned index=take;
    liveMute(&writer,session);
    // Skip the in-memory local replay path. No sound is routed to speakers.
    memset(wave,0,used*sizeof(float)); used=0;
    [super completeTake];
    LiveTake *t=&writer.takes[index];
    unsigned read=atomic_load(&t->read),written=atomic_load(&t->published);
    double first=AudioConvertHostTimeToNanos(atomic_load(&t->firstHost))*1e-9;
    double last=AudioConvertHostTimeToNanos(atomic_load(&t->lastHost))*1e-9;
    double zero=AudioConvertHostTimeToNanos(atomic_load(&t->quietHost))*1e-9;
    printf("Output take=%u written=%u rendered=%u cut=%u signal=%u underrun=%u first=%.3f last=%.3f silence=%.3f\n",
        index+1,written,read,written-read,atomic_load(&t->audible),atomic_load(&t->shortages),first,last,zero);
    takeState[index].stringValue=[NSString stringWithFormat:@"第 %u 次 · %@ · 已送 %.2f 秒",
        index+1,releaseTime?@"松开":@"自动停",read/(double)liveRate];
    if (!ended && !failed) {
        state.stringValue=read?@"已静音 · 可再按一次侧键":@"没有送出语音 · 可再按一次";
        hint.stringValue=@"下一次按下前保持静音。随时按 Esc 停止。";
    }
}
- (void)finish:(const char *)reason {
    if (ended) return;
    atomic_store(&writer.active,0);
    [super finish:reason];
    liveStop(&writer);
    printf("Live stopped t=%.3f routeLost=%d fault=%u callbacks=%u\n",
        liveTime(),outputLost,atomic_load(&writer.fault),atomic_load(&writer.callbacks));
    if (failed) return;
    state.stringValue=outputLost?@"虚拟设备不可用 · 已停止":@"已停止 · 虚拟输出已关闭";
    detail.stringValue=@"vRemoteDr 2ch   ·   本轮已结束";
    hint.stringValue=@"可以关闭窗口。今天开发结束后再移除蓝牙诊断描述文件。";
}
- (void)tick {
    if (!ended && writer.port.proc) {
        double now=liveTime();
        unsigned count=atomic_load(&writer.callbacks);
        if (count!=lastBlocks) { lastBlocks=count; lastProgress=now; }
        if (atomic_load(&writer.fault) || now-lastProgress>.25 ||
            (now>=routeCheck && !liveValid(writer.port.id))) {
            outputLost=YES; [self finish:"lost-output"]; return;
        }
        if (now>=routeCheck) routeCheck=now+.25;
    }
    [super tick];
    if (capturing && !draining && !ended) {
        hint.stringValue=@"正在发送至 vRemoteDr 2ch。松开立即静音。";
    }
}
@end

@implementation MicLive (Offline)
// Entire path after source selection, including a real Opus round trip.
// No physical device, diagnostic pipe, output client or permissions.
- (int)test {
    AudioConverterRef enc=NULL;
    if (micConverter(&enc,true) || sideConverter(&decoder)) return 2;
    UInt32 bitrate=64000;
    AudioConverterSetProperty(enc,kAudioConverterEncodeBitRate,sizeof bitrate,&bitrate);
    int16_t input[320];
    for (int i=0;i<320;i++) input[i]=(int16_t)(9000*sin(2*M_PI*i*650/16000));
    session=1;
    began=edgeTime=uptime();
    deadline=began+4;
    capturing=YES;
    writer.port.id=77;
    assert(liveArm(&writer,1,4));
    float out[1920];
    AudioBufferList list={1,{{2,sizeof out,out}}};
    unsigned accepted=0;
    for (int i=0;i<36;i++) {
        uint8_t frame[2056]={0};
        MicInput src={input,320,sizeof input,{0}};
        AudioBufferList encoded={1,{{1,2048,frame+5}}};
        AudioStreamPacketDescription desc={0};
        UInt32 n=1;
        assert(!AudioConverterFillComplexBuffer(enc,micSupply,&src,&n,&encoded,&desc) && n==1);
        if (desc.mDataByteSize>200 || frame[5]!=0xb8) continue;
        frame[2]=accepted++; frame[4]=desc.mDataByteSize;
        [self receive:frame length:desc.mDataByteSize+5 report:0xfa result:0];
        liveRender(77,NULL,NULL,NULL,&list,NULL,&writer);
        for (unsigned j=0;j<960;j++) assert(out[2*j]==out[2*j+1] && fabs(out[2*j])<.8);
    }
    assert(stats.good>20 && stats.good==accepted && atomic_load(&writer.takes[0].audible)>4000);
    releaseTime=uptime();
    [self releaseKey];
    liveRender(77,NULL,NULL,NULL,&list,NULL,&writer);
    for (unsigned i=0;i<1920;i++) assert(!out[i]);
    assert(!atomic_load(&writer.active) && draining);
    [self finish:"offline"];
    assert(ended && !dev.armed && !clean[0] && !original[0]);
    AudioConverterDispose(enc);
    puts("PASS generated Opus -> float -> live stereo -> key-up silence. No device I/O.");
    return 0;
}
@end

#ifndef A2540_DICTATION
int main(int argc,const char **argv) {
    @autoreleasepool {
        if (!geteuid()) return 2;
        setvbuf(stdout,NULL,_IOLBF,0);
        if (argc==2 && !strcmp(argv[1],"--test")) return [[MicLive new] test];
        if (argc==2 && !strcmp(argv[1],"--check")) {
            AudioDeviceID d=liveDevice();
            printf("vRemoteDr 2ch 48k exact format=%d idle=%d\n",d!=0,liveIdle(d));
            MicDevices m={0};
            IOHIDDeviceRef key=micFind(&m,NO)?sideFind(&m):NULL;
            BOOL ok=key && liveIdle(d);
            if (key) CFRelease(key);
            micDispose(&m);
            printf("Remote, side key and route preflight=%d\n",ok);
            return ok?0:1;
        }
        if (argc!=2 || strcmp(argv[1],"--live")) return 2;
        signal(SIGTERM,interrupt); signal(SIGINT,interrupt);
        holdMode=packetMode=YES;
        if (!pkWait(&inputPipe)) {
            pkSummary(&inputPipe,false);
            puts("未取得诊断数据，未开麦。");
            return 1;
        }
        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
        NS_VALID_UNTIL_END_OF_SCOPE MicLive *app=[MicLive new];
        NSApp.delegate=app;
        [NSApp run];
    }
    return 0;
}
#endif
