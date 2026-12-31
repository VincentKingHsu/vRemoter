// One shared, filtered element. No event taps, button injection or seizing.
#import <mach/mach_time.h>

static BOOL sideConflict(void) {
    for (NSString *domain in @[@"local.simaqingfeng.vRemote.dev",@"local.simaqingfeng.vRemote"]) {
#ifdef VR_DEV_VOICE
        // In the development bundle the existing bridge is the only reader
        // while remapping. This exemption does not apply to standalone tools.
        if ([domain isEqual:NSBundle.mainBundle.bundleIdentifier]) continue;
#endif
        if (![NSRunningApplication runningApplicationsWithBundleIdentifier:domain].count) continue;
        Boolean known=false;
        if (CFPreferencesGetAppBooleanValue(CFSTR("remoteMappingEnabled.siriRemote2"),
                (__bridge CFStringRef)domain,&known) || !known) return YES;
    }
    return NO;
}

static BOOL sideElement(IOHIDElementRef e) {
    return e && IOHIDElementGetType(e)==kIOHIDElementTypeInput_Button &&
        IOHIDElementGetUsagePage(e)==12 && IOHIDElementGetUsage(e)==4 &&
        IOHIDElementGetReportID(e)==0xfb && IOHIDElementGetReportSize(e)==1 &&
        IOHIDElementGetReportCount(e)==1;
}

static IOHIDDeviceRef sideFind(MicDevices *m) {
    if (!m->control || sideConflict()) return NULL;
    IOHIDManagerRef manager=IOHIDManagerCreate(NULL,kIOHIDManagerOptionIndependentDevices);
    if (!manager) return NULL;
    IOHIDManagerSetDeviceMatching(manager,(__bridge CFDictionaryRef)@{
        @kIOHIDVendorIDKey:@0x4c,@kIOHIDProductIDKey:@0x314,
        @kIOHIDPrimaryUsagePageKey:@12,@kIOHIDPrimaryUsageKey:@1,
        @kIOHIDTransportKey:@"Bluetooth Low Energy"});
    NSSet *set=CFBridgingRelease(IOHIDManagerCopyDevices(manager));
    CFRelease(manager);
    if (set.count!=1) return NULL;
    NS_VALID_UNTIL_END_OF_SCOPE id object=set.anyObject;
    IOHIDDeviceRef d=(__bridge IOHIDDeviceRef)object;
    if ([micProperty(d,CFSTR("bInterfaceNumber")) intValue]!=2) return NULL;
    BOOL match=NO;
    for (NSString *key in @[@"PhysicalDeviceUniqueID",@"SerialNumber"]) {
        id v=micProperty(m->control,(__bridge CFStringRef)key);
        if (![v isKindOfClass:NSString.class] || ![v length]) continue;
        if (![v isEqual:micProperty(d,(__bridge CFStringRef)key)]) return NULL;
        match=YES;
    }
    if (!match) return NULL;
    NSArray *elements=CFBridgingRelease(IOHIDDeviceCopyMatchingElements(d,NULL,0));
    unsigned hits=0;
    for (id e in elements) if (sideElement((__bridge IOHIDElementRef)e)) hits++;
    return hits==1 ? (IOHIDDeviceRef)CFRetain(d) : NULL;
}

static double sideAge(uint64_t stamp) {
    uint64_t now=mach_absolute_time();
    mach_timebase_info_data_t b;
    mach_timebase_info(&b);
    return !stamp || stamp>now ? INFINITY : (now-stamp)*(1.e-9*b.numer/b.denom);
}

typedef struct {
    double earliest;
    bool down;
} SideGate;

// Reject held keys and stale presses. A release must always be honored.
static bool sideEdge(SideGate *gate,int value,double now,double age) {
    if (value==0) {
        bool wasDown=gate->down;
        gate->down=false;
        if (wasDown) gate->earliest=now+.20;
        return wasDown;
    }
    if (value!=1 || gate->down) return false;
    gate->down=true;
    return isfinite(age) && age>=0 && age<=.18 && now-age>=gate->earliest;
}
