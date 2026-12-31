// Optional, nonexclusive input for explicitly armed stick and desktop trials.
#ifndef A2540_BUTTONS_H
#define A2540_BUTTONS_H
#import <IOKit/hid/IOHIDManager.h>
#import <mach/mach_time.h>
#include "a2540-button-hold.h"

// A2540 report FB. The high word is the usage page. No power or Siri.
enum { centerCode=0xc0080 };
static const uint32_t buttonCodes[] = {
    0,0x10086,0xc0060,0xc00cd,0xc00e2,0xc00e9,0xc00ea,
    0xc0042,0xc0043,0xc0044,0xc0045
};
#ifndef VR_DEV_MOUSE
static NSPopUpButton *buttonPicker(NSRect frame, id target, SEL selector, BOOL paste) {
    NSPopUpButton *picker=[[NSPopUpButton alloc] initWithFrame:frame pullsDown:NO];
    [picker addItemsWithTitles:@[@"关闭",@"返回",@"TV",@"播放 / 暂停",@"静音",@"音量 +",@"音量 −",
                                 @"圆盘上",@"圆盘下",@"圆盘左",@"圆盘右"]];
    for (NSUInteger i=0;i<sizeof(buttonCodes)/sizeof(*buttonCodes);i++)
        [picker itemAtIndex:i].tag=buttonCodes[i];
    [picker selectItemAtIndex:paste ? 2 : 1];
    picker.accessibilityLabel=paste ? @"长按粘贴" : @"长按复制";
    picker.target=target;
    picker.action=selector;
    picker.toolTip=@"只在摇杆选字或后台模式中生效。短按不拦截，长按时原功能也可能触发。";
    return picker;
}

#endif
static uint32_t buttonCode(IOHIDElementRef element) {
    if (!element || IOHIDElementGetReportID(element)!=0xfb ||
        IOHIDElementGetReportSize(element)!=1) return 0;
    uint32_t usage=IOHIDElementGetUsage(element), page=IOHIDElementGetUsagePage(element);
    if (usage>0xffff || page>0xffff) return 0;
    return (page<<16)|usage;
}

typedef void (^ButtonChange)(HoldAction action, int value, double age);
@interface RemoteButtons : NSObject {
    IOHIDDeviceRef input;
    uint32_t copyCode, pasteCode;
    BOOL listenCenter;
    ButtonChange changed;
}
- (BOOL)openCopy:(uint32_t)c paste:(uint32_t)p center:(BOOL)center changed:(ButtonChange)block;
- (void)close;
@end

@implementation RemoteButtons
- (void)close {
    changed=nil;
    if (!input) return;
    IOHIDDeviceUnscheduleFromRunLoop(input,CFRunLoopGetMain(),kCFRunLoopCommonModes);
    IOHIDDeviceRegisterInputValueCallback(input,NULL,NULL);
    IOHIDDeviceRegisterRemovalCallback(input,NULL,NULL);
    IOHIDDeviceClose(input,kIOHIDOptionsTypeNone);
    CFRelease(input);
    input=NULL;
}
- (void)dealloc { [self close]; }
- (void)lost {
    ButtonChange notify=changed;
    [self close];
    if (notify) notify(HoldNone,0,0);
}
static void removedButtonDevice(void *context, IOReturn result, void *sender) {
    (void)result; (void)sender;
    [(__bridge RemoteButtons *)context lost];
}
static void buttonValue(void *context, IOReturn result, void *sender, IOHIDValueRef value) {
    (void)sender;
    RemoteButtons *keys=(__bridge RemoteButtons *)context;
    if (result!=kIOReturnSuccess || !value || IOHIDValueGetLength(value)>4) {
        [keys lost];
        return;
    }
    IOHIDElementRef element=IOHIDValueGetElement(value);
    uint32_t code=buttonCode(element);
    if (!code || !keys->changed || IOHIDElementGetDevice(element)!=keys->input) return;
    HoldAction action=code==centerCode && keys->listenCenter ? CenterButton :
        code==keys->copyCode ? HoldCopy : code==keys->pasteCode ? HoldPaste : HoldNone;
    if (!action) return;
    mach_timebase_info_data_t base;
    mach_timebase_info(&base);
    uint64_t now=mach_absolute_time(), stamp=IOHIDValueGetTimeStamp(value);
    double age=stamp && now>=stamp ? (now-stamp)*(1e-9*base.numer/base.denom) : INFINITY;
    keys->changed(action,(int)IOHIDValueGetIntegerValue(value),age);
}
- (BOOL)openCopy:(uint32_t)c paste:(uint32_t)p center:(BOOL)center changed:(ButtonChange)block {
    if (input || (c==p && (c || !center)) || c==centerCode || p==centerCode || !block) return NO;
    // Discover only. Never open the manager, seize a device or request access.
    IOHIDManagerRef manager=IOHIDManagerCreate(NULL,kIOHIDManagerOptionIndependentDevices);
    if (!manager) return NO;
    IOHIDManagerSetDeviceMatching(manager,(__bridge CFDictionaryRef)@{
        @kIOHIDVendorIDKey:@0x4c, @kIOHIDProductIDKey:@0x314,
        @kIOHIDPrimaryUsagePageKey:@12, @kIOHIDPrimaryUsageKey:@1 });
    NSSet *matches=CFBridgingRelease(IOHIDManagerCopyDevices(manager));
    CFRelease(manager);
    if (matches.count!=1) {
        printf("Buttons: consumer matches=%lu, disabled.\n",(unsigned long)matches.count);
        return NO;
    }
    NS_VALID_UNTIL_END_OF_SCOPE id candidate=matches.anyObject;
    IOHIDDeviceRef d=(__bridge IOHIDDeviceRef)candidate;
    NSString *transport=(__bridge NSString *)IOHIDDeviceGetProperty(d,CFSTR(kIOHIDTransportKey));
    if (![transport isEqualToString:@"Bluetooth Low Energy"]) return NO;
    NSArray *elements=CFBridgingRelease(IOHIDDeviceCopyMatchingElements(d,NULL,0));
    NSMutableArray *filters=[NSMutableArray array];
    BOOL foundCenter=NO;
    for (id item in elements) {
        uint32_t code=buttonCode((__bridge IOHIDElementRef)item);
        if (center && code==centerCode) {
            if (foundCenter) return NO;
            foundCenter=YES;
            [filters addObject:@{@kIOHIDElementUsagePageKey:@12,@kIOHIDElementUsageKey:@128}];
            continue;
        }
        if (!code || (code!=c && code!=p)) continue;
        for (size_t i=1;i<sizeof(buttonCodes)/sizeof(*buttonCodes);i++) {
            if (code!=buttonCodes[i]) continue;
            [filters addObject:@{@kIOHIDElementUsagePageKey:@(code>>16),
                                 @kIOHIDElementUsageKey:@(code&0xffff)}];
        }
    }
    if (foundCenter!=center || filters.count!=(NSUInteger)((c!=0)+(p!=0)+center)) {
        puts("Buttons: missing or ambiguous elements.");
        return NO;
    }
    IOReturn result=IOHIDDeviceOpen(d,kIOHIDOptionsTypeNone);
    if (result!=kIOReturnSuccess) {
        printf("Buttons: shared open failed 0x%08x.\n",result);
        return NO;
    }
    input=(IOHIDDeviceRef)CFRetain(d);
    copyCode=c; pasteCode=p; listenCenter=center;
    changed=[block copy];
    IOHIDDeviceSetInputValueMatchingMultiple(input,(__bridge CFArrayRef)filters);
    IOHIDDeviceRegisterInputValueCallback(input,buttonValue,(__bridge void *)self);
    IOHIDDeviceRegisterRemovalCallback(input,removedButtonDevice,(__bridge void *)self);
    IOHIDDeviceScheduleWithRunLoop(input,CFRunLoopGetMain(),kCFRunLoopCommonModes);
    printf("Buttons: shared A2540 report FB, copy=%05x paste=%05x center=%d.\n",c,p,center);
    return YES;
}
@end

// Construct both halves before posting. No standalone modifier down, no
// global keyboard event. A test can substitute a local event recorder.
static BOOL sendShortcut(HoldAction action, pid_t pid, BOOL (^allowed)(void),
                         void (*post)(pid_t,CGEventRef)) {
    if (pid<=0 || (action!=HoldCopy && action!=HoldPaste)) return NO;
    CGEventSourceRef source=CGEventSourceCreate(kCGEventSourceStatePrivate);
    if (!source) return NO;
    CGEventSourceSetLocalEventsSuppressionInterval(source,0);
    CGKeyCode code=action==HoldCopy ? 0x08 : 0x09;
    CGEventRef down=CGEventCreateKeyboardEvent(source,code,true);
    CGEventRef up=CGEventCreateKeyboardEvent(source,code,false);
    BOOL send=down && up && allowed();
    if (send) {
        CGEventSetFlags(down,kCGEventFlagMaskCommand);
        CGEventSetFlags(up,kCGEventFlagMaskCommand);
        post(pid,down);
        post(pid,up);
    }
    if (down) CFRelease(down);
    if (up) CFRelease(up);
    CFRelease(source);
    return send;
}
#endif
