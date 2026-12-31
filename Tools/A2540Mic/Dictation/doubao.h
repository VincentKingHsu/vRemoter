// Observe only the Doubao IME's CoreAudio input state. Never inspect an
// external text field, read microphone samples, or use the clipboard.
#import <ApplicationServices/ApplicationServices.h>
#import <Carbon/Carbon.h>
#import <IOKit/hidsystem/IOLLEvent.h>
#include "../a2540-mic-timing.h"
typedef enum { DBUnknown, DBIdle, DBTarget, DBForeign } DBState;
static NSString *const dbBundle=@"com.bytedance.inputmethod.doubaoime";
static pid_t imePID(void) {
    NSArray<NSRunningApplication *> *a=[NSRunningApplication runningApplicationsWithBundleIdentifier:dbBundle];
    return a.count==1 && !a.firstObject.terminated?a.firstObject.processIdentifier:0;
}
static BOOL imeSelected(void) {
    TISInputSourceRef src=TISCopyCurrentKeyboardInputSource();
    if (!src) return NO;
    NSString *bundle=(__bridge NSString *)TISGetInputSourceProperty(src,kTISPropertyBundleID);
    NSString *ident=(__bridge NSString *)TISGetInputSourceProperty(src,kTISPropertyInputSourceID);
    BOOL ok=[bundle isEqual:dbBundle] || [ident isEqual:dbBundle] || [ident hasPrefix:[dbBundle stringByAppendingString:@"."]];
    CFRelease(src); return ok;
}
static DBState imeState(pid_t pid,AudioDeviceID expected) {
    if (!pid || !expected) return DBUnknown;
    AudioObjectPropertyAddress a={kAudioHardwarePropertyTranslatePIDToProcessObject,kAudioObjectPropertyScopeGlobal,kAudioObjectPropertyElementMain};
    AudioObjectID process=0;
    UInt32 size=sizeof process,running=0;
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject,&a,sizeof pid,&pid,&size,&process) ||
        !process || !liveRead(process,kAudioProcessPropertyIsRunningInput,a.mScope,&running,sizeof running))
        return DBUnknown;
    if (!running) return DBIdle;
    a.mSelector=kAudioProcessPropertyDevices; a.mScope=kAudioObjectPropertyScopeInput;
    AudioDeviceID ids[16];
    size=sizeof ids;
    if (AudioObjectGetPropertyData(process,&a,0,NULL,&size,ids) || !size) return DBUnknown;
    return size==sizeof(*ids) && ids[0]==expected?DBTarget:DBForeign;
}
static BOOL mayPost(void) { return AXIsProcessTrusted() && CGPreflightPostEventAccess(); }
static BOOL cleanModifiers(void) {
    CGEventFlags mods=kCGEventFlagMaskShift|kCGEventFlagMaskControl|kCGEventFlagMaskAlternate|
        kCGEventFlagMaskCommand|kCGEventFlagMaskSecondaryFn;
    return !(CGEventSourceFlagsState(kCGEventSourceStateCombinedSessionState)&mods) &&
        !CGEventSourceButtonState(kCGEventSourceStateCombinedSessionState,kCGMouseButtonLeft) &&
        !CGEventSourceButtonState(kCGEventSourceStateCombinedSessionState,kCGMouseButtonRight);
}
// Session-local setting. Never write the IME or vRemoter preferences.
static BOOL holdFn=YES;
static const char *triggerName(void) { return holdFn?"Fn":"Option"; }
static CGEventRef pendingUp;
static uint64_t generation;
static BOOL releaseTrigger(uint64_t token) {
    @synchronized(dbBundle) {
        if (!pendingUp || (token && token!=generation)) return NO;
        CGEventPost(kCGHIDEventTap,pendingUp); CFRelease(pendingUp); pendingUp=NULL;
        return YES;
    }
}
static CGEventRef triggerEdge(CGEventSourceRef src,BOOL pressed) {
    CGEventRef e=CGEventCreateKeyboardEvent(src,holdFn?kVK_Function:kVK_Option,pressed);
    if (!e) return NULL;
    CGEventSetType(e,kCGEventFlagsChanged);
    CGEventFlags flags=holdFn?kCGEventFlagMaskSecondaryFn:(kCGEventFlagMaskAlternate|NX_DEVICELALTKEYMASK);
    CGEventSetFlags(e,pressed?flags:0);
    CGEventSetIntegerValueField(e,kCGEventSourceUserData,0x4D495242);
    return e;
}
// Reserve the matching up event before posting down. An independent,
// generation-specific deadline cannot release a later hold.
static BOOL startTrigger(void) {
    if (!mayPost() || !cleanModifiers() || IsSecureEventInputEnabled()) return NO;
    @synchronized(dbBundle) {
        if (pendingUp) return NO;
        CGEventSourceRef source=CGEventSourceCreate(kCGEventSourceStateHIDSystemState);
        if (!source) return NO;
        CGEventRef down=triggerEdge(source,YES);
        CGEventRef up=triggerEdge(source,NO);
        CFRelease(source);
        if (!up || !down) { if (down) CFRelease(down); if (up) CFRelease(up); return NO; }
        pendingUp=up;
        uint64_t token=++generation;
        CGEventPost(kCGHIDEventTap,down); CFRelease(down);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,(holdFn?micHoldSeconds*1000LL:85LL)*NSEC_PER_MSEC),
            dispatch_get_global_queue(QOS_CLASS_USER_INITIATED,0),^{
                if (releaseTrigger(token) && holdFn) puts("Fn deadline release.");
            });
        return YES;
    }
}
static NSString *phrase(unsigned i) { return i?@"明天去公园":@"小猫坐在窗边"; }
static NSString *plain(NSString *s) {
    NSMutableCharacterSet *ignore=[NSCharacterSet.punctuationCharacterSet mutableCopy];
    [ignore formUnionWithCharacterSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    return [[s componentsSeparatedByCharactersInSet:ignore] componentsJoinedByString:@""];
}
static unsigned matchFlags(NSString *text,unsigned index) {
    NSString *s=plain(text),*expected=phrase(index);
    return ([s hasPrefix:[expected substringToIndex:1]]?1:0) |
           ([s hasSuffix:[expected substringFromIndex:expected.length-1]]?2:0) |
           ([s isEqual:expected]?4:0);
}
