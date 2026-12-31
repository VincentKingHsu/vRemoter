// Standalone A2540 audio experiment. Match only the management and voice
// collections, never the consumer keys, digitizer, Mac mic or an audio device.
#import <Foundation/Foundation.h>
#import <IOKit/hid/IOHIDManager.h>

typedef struct {
    IOHIDDeviceRef control, voice;
    BOOL connected, armed;
} MicDevices;

static id micProperty(IOHIDDeviceRef d, CFStringRef key) {
    return (__bridge id)IOHIDDeviceGetProperty(d,key);
}

static BOOL micElements(IOHIDDeviceRef d, BOOL control, BOOL verbose) {
    NSArray *fields=CFBridgingRelease(IOHIDDeviceCopyMatchingElements(d,NULL,0));
    BOOL found=NO;
    for (id field in fields) {
        IOHIDElementRef e=(__bridge IOHIDElementRef)field;
        IOHIDElementType kind=IOHIDElementGetType(e);
        if (kind==kIOHIDElementTypeCollection) continue;
        uint32_t report=IOHIDElementGetReportID(e);
        unsigned bits=IOHIDElementGetReportSize(e)*IOHIDElementGetReportCount(e);
        if (verbose) printf("  type=%d id=%02x usage=%x:%x bits=%u\n",kind,report,
            IOHIDElementGetUsagePage(e),IOHIDElementGetUsage(e),bits);
        // macOS advertises a generic 0xff envelope on both interfaces.
        // The Apple management command is not itself a descriptor ID.
        if (control ? kind==kIOHIDElementTypeFeature && report==0xff && bits==1664 :
            kind<=kIOHIDElementTypeInput_ScanCodes && report==0xff && bits==1664) found=YES;
    }
    return found;
}

static BOOL micFind(MicDevices *m, BOOL verbose) {
    IOHIDManagerRef manager=IOHIDManagerCreate(NULL,kIOHIDManagerOptionIndependentDevices);
    if (!manager) return NO;
    NSMutableArray *filters=[NSMutableArray array];
    for (NSArray *pair in @[@[@0xff00,@11],@[@12,@4]]) {
        [filters addObject:@{@kIOHIDVendorIDKey:@0x4c,@kIOHIDProductIDKey:@0x314,
            @kIOHIDPrimaryUsagePageKey:pair[0],@kIOHIDPrimaryUsageKey:pair[1],
            @kIOHIDTransportKey:@"Bluetooth Low Energy"}];
    }
    IOHIDManagerSetDeviceMatchingMultiple(manager,(__bridge CFArrayRef)filters);
    NSSet *devices=CFBridgingRelease(IOHIDManagerCopyDevices(manager));
    CFRelease(manager);
    printf("A2540 BLE 004c:0314, management + audio collections=%lu\n",(unsigned long)devices.count);
    IOHIDDeviceRef control=NULL, voice=NULL;
    for (id item in devices) {
        IOHIDDeviceRef d=(__bridge IOHIDDeviceRef)item;
        BOOL isControl=[micProperty(d,CFSTR(kIOHIDPrimaryUsagePageKey)) intValue]==0xff00;
        NSNumber *interface=micProperty(d,CFSTR("bInterfaceNumber"));
        if (verbose) printf("%s interface=%d maxInput=%d maxFeature=%d\n",
            isControl ? "control" : "voice",interface ? interface.intValue : -1,
            [micProperty(d,CFSTR(kIOHIDMaxInputReportSizeKey)) intValue],
            [micProperty(d,CFSTR(kIOHIDMaxFeatureReportSizeKey)) intValue]);
        if (!micElements(d,isControl,verbose)) continue;
        if (!interface || [micProperty(d,CFSTR(kIOHIDMaxInputReportSizeKey)) intValue]!=209) continue;
        if (isControl && interface.intValue==0) control=d;
        else if (!isControl && interface.intValue==5) voice=d;
    }
    if (devices.count!=2 || !control || !voice) return NO;
    BOOL same=NO;
    for (NSString *key in @[@"PhysicalDeviceUniqueID",@"SerialNumber"]) {
        id a=micProperty(control,(__bridge CFStringRef)key);
        id b=micProperty(voice,(__bridge CFStringRef)key);
        if (![a isKindOfClass:NSString.class] || ![a length] || !b) continue;
        if (![a isEqual:b]) return NO;
        same=YES;
    }
    printf("Matched descriptors. Same physical source=%d\n",same);
    if (!same) return NO;
    m->control=(IOHIDDeviceRef)CFRetain(control);
    m->voice=(IOHIDDeviceRef)CFRetain(voice);
    return YES;
}

static BOOL micOpen(MicDevices *m) {
    if (!micFind(m,NO)) return NO;
    IOReturn v=IOHIDDeviceOpen(m->voice,kIOHIDOptionsTypeNone);
    IOReturn c=v==kIOReturnSuccess ? IOHIDDeviceOpen(m->control,kIOHIDOptionsTypeNone) : kIOReturnNotReady;
    printf("Shared open voice=%08x management=%08x\n",v,c);
    if (!v && c) IOHIDDeviceClose(m->voice,kIOHIDOptionsTypeNone);
    m->connected=!v && !c;
    return m->connected;
}

static void micDispose(MicDevices *m) {
    if (m->connected) {
        IOHIDDeviceClose(m->control,kIOHIDOptionsTypeNone);
        IOHIDDeviceClose(m->voice,kIOHIDOptionsTypeNone);
    }
    if (m->voice) CFRelease(m->voice);
    if (m->control) CFRelease(m->control);
    *m=(MicDevices){0};
}
