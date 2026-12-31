// Stage 16. Ordinary Core Bluetooth metadata only. No scanning, pairing,
// subscriptions, GATT writes, capture, audio playback or diagnostic APIs.
#import <Cocoa/Cocoa.h>
#import <CoreBluetooth/CoreBluetooth.h>
#include <assert.h>
#include <unistd.h>
#include "a2540-mic-device.h"

static CBUUID *uuid(NSString *s) { return [CBUUID UUIDWithString:s]; }
static BOOL reportCandidate(id value,CBCharacteristicProperties props) {
    if (![value isKindOfClass:NSData.class] || [value length]!=2) return NO;
    const uint8_t *ref=[value bytes];
    return ref[0]==0xfa && ref[1]==1 &&
           (props & (CBCharacteristicPropertyNotify|CBCharacteristicPropertyIndicate));
}

@interface LinkCheck : NSObject <NSApplicationDelegate,NSWindowDelegate,CBCentralManagerDelegate,CBPeripheralDelegate> {
    NSWindow *panel;
    NSTextField *status,*message;
    NSButton *run;
    CBCentralManager *central;
    CBPeripheral *target;
    NSUUID *identity;
    NSString *product;
    BOOL done,queried;
    unsigned reports,notifies,descriptors,matched,errors,pending;
}
@end

@implementation LinkCheck
- (void)cleanup {
    if (done) return;
    done=YES;
    target.delegate=nil;
    if (target && central.state==CBManagerStatePoweredOn) [central cancelPeripheralConnection:target];
    central.delegate=nil;
    central=nil; target=nil; product=nil; identity=nil;
}
- (void)end:(NSString *)result reason:(const char *)reason {
    if (done) return;
    [self cleanup];
    status.stringValue=result;
    message.stringValue=[NSString stringWithFormat:@"HID 报告 %u   ·   可通知 %u   ·   FA 候选 %u   ·   错误 %u",
                         reports,notifies,matched,errors];
    printf("Link finished=%s reports=%u notifiable=%u references=%u FA=%u errors=%u\n",
        reason,reports,notifies,descriptors,matched,errors);
}
- (void)cancel {
    [self cleanup];
    [NSApp terminate:nil];
}
- (void)check {
    if (central || done) return;
    run.enabled=NO;
    MicDevices m={0};
    if (!micFind(&m,NO)) { [self end:@"请唤醒 A2540 后重新打开" reason:"no-remote"]; return; }
    id idString=micProperty(m.control,CFSTR("PhysicalDeviceUniqueID"));
    if ([idString isKindOfClass:NSString.class]) identity=[[NSUUID alloc] initWithUUIDString:idString];
    id label=micProperty(m.control,CFSTR("Product"));
    if ([label isKindOfClass:NSString.class] && [label length]>=8) product=[label copy];
    micDispose(&m);
    if (!identity) { [self end:@"没有可比对的设备标识" reason:"no-uuid"]; return; }
    status.stringValue=@"等待系统蓝牙权限与连接状态…";
    printf("Link check started, HID UUID present. Authorization=%ld\n",(long)CBManager.authorization);
    central=[[CBCentralManager alloc] initWithDelegate:self queue:nil options:@{CBCentralManagerOptionShowPowerAlertKey:@NO}];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,60*NSEC_PER_SEC),dispatch_get_main_queue(),^{
        if (!self->queried) [self end:@"等待蓝牙权限超时" reason:"authorization-timeout"];
    });
}
- (void)centralManagerDidUpdateState:(CBCentralManager *)manager {
    if (done || manager!=central) return;
    printf("CoreBluetooth state=%ld authorization=%ld\n",(long)manager.state,(long)CBManager.authorization);
    if (manager.state==CBManagerStateUnknown && !queried) return;
    if (manager.state!=CBManagerStatePoweredOn) {
        [self end:manager.state==CBManagerStateUnauthorized?@"未获蓝牙权限":@"蓝牙不可用" reason:"unavailable"];
        return;
    }
    if (queried) return;
    queried=YES;
    status.stringValue=@"正在核对已连接的 A2540…";
    // PhysicalDeviceUniqueID may be in a different UUID namespace. Never
    // initiate a connection based only on a product name or a nearby device.
    NSArray *known=[manager retrievePeripheralsWithIdentifiers:@[identity]];
    NSMutableSet *names=[NSMutableSet set];
    CBPeripheral *candidate=nil;
    for (CBPeripheral *p in known) if ([identity isEqual:p.identifier]) candidate=p;
    printf("Exact UUID lookup=%d\n",candidate!=nil);
    for (NSString *service in @[@"1812",@"180A",@"180F"]) {
        BOOL uuidHit=NO,nameHit=NO;
        for (CBPeripheral *p in [manager retrieveConnectedPeripheralsWithServices:@[uuid(service)]]) {
            if ([identity isEqual:p.identifier]) { candidate=p; uuidHit=YES; }
            if (product && [product isEqualToString:p.name]) { [names addObject:p.identifier]; nameHit=YES; }
        }
        printf("Connected service=%s uuidMatch=%d labelMatch=%d\n",service.UTF8String,uuidHit,nameHit);
    }
    if (!candidate) {
        [self end:names.count?@"仅名称相符，未连接":@"未找到匹配的 Core Bluetooth 外设"
           reason:names.count?"label-only":"not-visible"];
        return;
    }
    if (names.count && ![names containsObject:identity]) {
        [self end:@"设备标识与名称冲突，已停止" reason:"conflict"]; return;
    }
    MicDevices current={0};
    if (!micFind(&current,NO)) { [self end:@"遥控器已断开" reason:"lost"]; return; }
    id idString=micProperty(current.control,CFSTR("PhysicalDeviceUniqueID"));
    BOOL same=[idString isKindOfClass:NSString.class] &&
        [identity isEqual:[[NSUUID alloc] initWithUUIDString:idString]];
    micDispose(&current);
    if (!same) { [self end:@"设备标识已变化" reason:"changed"]; return; }
    target=candidate; target.delegate=self;
    [central connectPeripheral:target options:nil];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,8*NSEC_PER_SEC),dispatch_get_main_queue(),^{
        [self end:@"服务检查超时" reason:"query-timeout"];
    });
}
- (void)centralManager:(CBCentralManager *)m didConnectPeripheral:(CBPeripheral *)p {
    if (done || m!=central || p!=target) return;
    puts("Connected to exact UUID.");
    [p discoverServices:nil];
}
- (void)centralManager:(CBCentralManager *)m didFailToConnectPeripheral:(CBPeripheral *)p error:(NSError *)error {
    if (m==central && p==target) { errors++; [self end:@"本地连接未成功" reason:"connect-error"]; }
}
- (void)centralManager:(CBCentralManager *)m didDisconnectPeripheral:(CBPeripheral *)p error:(NSError *)error {
    if (m==central && p==target) [self end:@"本地连接已断开" reason:"disconnected"];
}
- (void)peripheral:(CBPeripheral *)p didDiscoverServices:(NSError *)error {
    if (done || p!=target) return;
    if (error) { errors++; [self end:@"服务查询失败" reason:"service-error"]; return; }
    unsigned vendor=0;
    for (CBService *s in p.services) {
        if (s.UUID.data.length==16) vendor++;
        if ([s.UUID isEqual:uuid(@"1812")]) {
            pending++;
            [p discoverCharacteristics:@[uuid(@"2A4D")] forService:s];
        }
    }
    printf("Services=%lu custom128=%u HID=%u\n",(unsigned long)p.services.count,vendor,pending);
    if (!pending) [self end:@"服务列表未公开 HID" reason:"no-hid-service"];
}
- (void)completeRequest {
    if (pending && --pending==0) [self end:matched?@"发现可通知的语音候选报告":
        errors?@"部分查询失败，不能确认":@"未发现可通知的 FA 语音报告" reason:"checked"];
}
- (void)peripheral:(CBPeripheral *)p didDiscoverCharacteristicsForService:(CBService *)s error:(NSError *)error {
    if (done || p!=target) return;
    if (error) errors++;
    else for (CBCharacteristic *c in s.characteristics) {
        if (![c.UUID isEqual:uuid(@"2A4D")]) continue;
        reports++;
        if (c.properties & (CBCharacteristicPropertyNotify|CBCharacteristicPropertyIndicate)) {
            notifies++; pending++; [p discoverDescriptorsForCharacteristic:c];
        }
    }
    [self completeRequest];
}
- (void)peripheral:(CBPeripheral *)p didDiscoverDescriptorsForCharacteristic:(CBCharacteristic *)c error:(NSError *)error {
    if (done || p!=target) return;
    if (error) errors++;
    else for (CBDescriptor *d in c.descriptors) if ([d.UUID isEqual:uuid(@"2908")]) {
        pending++; [p readValueForDescriptor:d];
    }
    [self completeRequest];
}
- (void)peripheral:(CBPeripheral *)p didUpdateValueForDescriptor:(CBDescriptor *)d error:(NSError *)error {
    if (done || p!=target || ![d.UUID isEqual:uuid(@"2908")]) return;
    if (error || ![d.value isKindOfClass:NSData.class] || [d.value length]!=2) errors++;
    else { descriptors++; if (reportCandidate(d.value,d.characteristic.properties)) matched++; }
    [self completeRequest];
}
- (void)applicationDidFinishLaunching:(NSNotification *)n {
    panel=[[NSWindow alloc] initWithContentRect:NSMakeRect(0,0,530,195)
        styleMask:NSWindowStyleMaskTitled|NSWindowStyleMaskClosable backing:NSBackingStoreBuffered defer:NO];
    panel.title=@"A2540-Link · 免诊断接口检查"; panel.delegate=self; panel.releasedWhenClosed=NO;
    status=[NSTextField labelWithString:@"仅核对已连接的 A2540"];
    status.font=[NSFont boldSystemFontOfSize:20]; status.frame=NSMakeRect(24,138,490,32);
    message=[NSTextField labelWithString:@"仅需普通蓝牙权限。不开麦、不改配对、不写入设备。"];
    message.frame=NSMakeRect(24,92,490,30);
    run=[NSButton buttonWithTitle:@"检查蓝牙接口" target:self action:@selector(check)];
    run.frame=NSMakeRect(20,25,160,36);
    NSButton *close=[NSButton buttonWithTitle:@"关闭  Esc" target:self action:@selector(cancel)];
    close.keyEquivalent=@"\e"; close.frame=NSMakeRect(363,25,144,36);
    for (NSView *v in @[status,message,run,close]) [panel.contentView addSubview:v];
    [panel center]; [panel makeKeyAndOrderFront:nil]; [NSApp activateIgnoringOtherApps:YES];
    puts("A2540-Link ready, waiting for manual request.");
}
- (void)windowWillClose:(NSNotification *)n { [self cancel]; }
- (void)applicationWillTerminate:(NSNotification *)n { [self cleanup]; }
@end

int main(int argc,const char **argv) {
    @autoreleasepool {
        if (!getuid() || !geteuid()) return 1;
        if (argc==2 && !strcmp(argv[1],"--test")) {
            NSData *hit=[NSData dataWithBytes:"\xfa\x01" length:2];
            assert(reportCandidate(hit,CBCharacteristicPropertyNotify));
            assert(!reportCandidate(hit,CBCharacteristicPropertyRead));
            assert(!reportCandidate([NSData dataWithBytes:"\xfb\x01" length:2],CBCharacteristicPropertyNotify));
            assert(!reportCandidate([NSData dataWithBytes:"\xfa\x03" length:2],CBCharacteristicPropertyNotify));
            assert(!reportCandidate([NSData data],CBCharacteristicPropertyNotify));
            assert(!reportCandidate(@"FA01",CBCharacteristicPropertyNotify));
            puts("PASS only notifiable FA input candidates."); return 0;
        }
        if (argc!=1) return 2;
        setvbuf(stdout,NULL,_IOLBF,0);
        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
        NS_VALID_UNTIL_END_OF_SCOPE LinkCheck *app=[LinkCheck new];
        NSApp.delegate=app;
        [NSApp run];
    }
}
