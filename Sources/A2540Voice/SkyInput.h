// Internal to the developer voice engine. Read Core Audio metadata only.
// A single replayd can serve multiple clients. Its signature alone is never
// proof that the person intends to share audio with Skydive.
#pragma once
#import <Security/Security.h>
// Check the current guest, not an application selected by path.
static BOOL signedAudioClient(pid_t pid,CFStringRef rule) {
    if (pid<=0) return NO;
    NSDictionary *guest=@{(__bridge NSString *)kSecGuestAttributePid:@(pid)};
    SecCodeRef code=NULL;
    SecRequirementRef requirement=NULL;
    BOOL valid=SecCodeCopyGuestWithAttributes(NULL,(__bridge CFDictionaryRef)guest,kSecCSDefaultFlags,&code)==errSecSuccess &&
        SecRequirementCreateWithString(rule,kSecCSDefaultFlags,&requirement)==errSecSuccess &&
        SecCodeCheckValidity(code,kSecCSDefaultFlags,requirement)==errSecSuccess;
    if (requirement) CFRelease(requirement);
    if (code) CFRelease(code);
    return valid;
}
static BOOL signedSkydive(pid_t pid) {
    return signedAudioClient(pid,CFSTR("anchor apple generic and identifier \"com.openai.sky.dive\" and certificate leaf[subject.OU] = \"2DC432GLL2\""));
}
static BOOL signedReplay(pid_t pid) {
    return signedAudioClient(pid,CFSTR("anchor apple and identifier \"com.apple.replayd\""));
}

typedef enum { VRUnknown, VRQuiet, VRSole, VRBusy } VRReadState;
typedef struct {
    VRReadState state;
    AudioObjectID object;
    pid_t pid;
    BOOL replay;
} VRReader;

static BOOL defaultIsLoopback(AudioDeviceID device) {
    AudioDeviceID current=0;
    return device && liveRead(kAudioObjectSystemObject,kAudioHardwarePropertyDefaultInputDevice,
        kAudioObjectPropertyScopeGlobal,&current,sizeof current) && current==device;
}

// Exclude this process's duplex IOProc. Reject ambiguity, multiple inputs,
// truncated device lists and readers whose identity could not be established.
static VRReader virtualReader(AudioDeviceID device) {
    const VRReader unknown={.state=VRUnknown},busy={.state=VRBusy};
    if (@available(macOS 14.2,*)) {
        AudioObjectPropertyAddress list={kAudioHardwarePropertyProcessObjectList,
            kAudioObjectPropertyScopeGlobal,kAudioObjectPropertyElementMain};
        AudioObjectID clients[512];
        UInt32 size=sizeof clients;
        if (!device || AudioObjectGetPropertyData(kAudioObjectSystemObject,&list,0,NULL,&size,clients)
            || !size || size>sizeof clients || size%sizeof(*clients)) return unknown;
        VRReader result={.state=VRQuiet};
        for (UInt32 i=0; i<size/sizeof(*clients); i++) {
            UInt32 active=0;
            if (!liveRead(clients[i],kAudioProcessPropertyIsRunningInput,list.mScope,&active,sizeof active)) return unknown;
            if (!active) continue;
            pid_t pid=0;
            if (!liveRead(clients[i],kAudioProcessPropertyPID,list.mScope,&pid,sizeof pid)) return unknown;
            if (pid==getpid()) continue;
            AudioObjectPropertyAddress inputs={kAudioProcessPropertyDevices,kAudioObjectPropertyScopeInput,
                kAudioObjectPropertyElementMain};
            AudioDeviceID ids[32];
            UInt32 bytes=sizeof ids;
            if (AudioObjectGetPropertyData(clients[i],&inputs,0,NULL,&bytes,ids)
                || !bytes || bytes>sizeof ids || bytes%sizeof(*ids)) return unknown;
            for (UInt32 j=0;j<bytes/sizeof(*ids);j++) {
                if (ids[j]!=device) continue;
                if (pid<=0 || result.state!=VRQuiet || bytes!=sizeof(*ids)) return busy;
                CFStringRef bundle=NULL;
                BOOL replay=liveRead(clients[i],kAudioProcessPropertyBundleID,list.mScope,&bundle,sizeof bundle)
                    && bundle && CFEqual(bundle,CFSTR("com.apple.replayd"));
                if (bundle) CFRelease(bundle);
                result=(VRReader){VRSole,clients[i],pid,replay};
            }
        }
        return result;
    }
    return unknown;
}

typedef struct {
    pid_t sky;
    double quietUntil;
    VRReader candidate;
    BOOL confirmed;
} VRSkyGate;

static BOOL sameReader(VRReader a,VRReader b) {
    return a.state==VRSole && b.state==VRSole && a.object && a.pid>0 &&
        a.pid==b.pid && a.object==b.object && a.replay==b.replay;
}

// Core Audio can report an active client without a device list for ~2 s
// during unmute. Keep only the recent idle observation across that gap.
// An unknown reader can neither become a candidate nor retain consent.
static void observeReaderAt(VRSkyGate *g,pid_t verifiedApp,VRReader r,BOOL isDefault,double now) {
    if (verifiedApp!=g->sky || !verifiedApp) *g=(VRSkyGate){.sky=verifiedApp};
    if (!verifiedApp) return;
    if (r.state==VRQuiet) {
        *g=(VRSkyGate){.sky=verifiedApp,.quietUntil=isDefault ? now+4 : 0};
    } else if (r.state==VRUnknown && isDefault && now<g->quietUntil) {
        *g=(VRSkyGate){.sky=verifiedApp,.quietUntil=g->quietUntil};
    } else if (r.state==VRSole && r.pid==verifiedApp && !r.replay) {
        *g=(VRSkyGate){.sky=verifiedApp,.candidate=r};
    } else if (r.state==VRSole && r.replay && r.pid!=verifiedApp && r.pid>0 && r.object && isDefault &&
               (now<g->quietUntil || sameReader(g->candidate,r))) {
        g->candidate=r;
        g->quietUntil=0;
    } else {
        *g=(VRSkyGate){.sky=verifiedApp};
    }
}
static void observeReader(VRSkyGate *g,pid_t verifiedApp,VRReader r,BOOL isDefault) {
    observeReaderAt(g,verifiedApp,r,isDefault,liveTime());
}
static BOOL readerMatches(VRSkyGate g,pid_t app,VRReader r,BOOL isDefault) {
    if (!app || g.sky!=app || !sameReader(g.candidate,r)) return NO;
    return r.replay ? isDefault && g.confirmed : r.pid==app;
}
static BOOL approveReplay(VRSkyGate *g,pid_t app,VRReader r,BOOL isDefault,BOOL verified) {
    if (!verified || !isDefault || !app || g->sky!=app || !r.replay || !sameReader(g->candidate,r))
        return NO;
    g->confirmed=YES;
    return YES;
}
