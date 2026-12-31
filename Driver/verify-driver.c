// Private, process-local CoreAudio plug-in host. No HAL registration or system I/O.
#include <CoreAudio/AudioServerPlugIn.h>
#include <CoreFoundation/CoreFoundation.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define CHECK(test) do { if (!(test)) { \
    fprintf(stderr, "Driver verification failed at line %d: %s\n", __LINE__, #test); \
    exit(1); \
} } while (0)

static AudioServerPlugInDriverRef driver;
static OSStatus readStorage(AudioServerPlugInHostRef host, CFStringRef key, CFPropertyListRef *value) {
    *value = NULL;
    return kAudioHardwareUnspecifiedError;
}
static OSStatus writeStorage(AudioServerPlugInHostRef host, CFStringRef key, CFPropertyListRef value) {
    return noErr;
}
static OSStatus deleteStorage(AudioServerPlugInHostRef host, CFStringRef key) { return noErr; }
static OSStatus changed(AudioServerPlugInHostRef host, AudioObjectID obj, UInt32 count,
                        const AudioObjectPropertyAddress *addresses) { return noErr; }
static OSStatus configure(AudioServerPlugInHostRef host, AudioObjectID device, UInt64 action, void *info) {
    return (*driver)->PerformDeviceConfigurationChange(driver, device, action, info);
}
static AudioServerPlugInHostInterface host = {
    changed, readStorage, writeStorage, deleteStorage, configure
};

static void get(AudioObjectID obj, UInt32 selector, UInt32 scope, void *out, UInt32 size) {
    AudioObjectPropertyAddress address = {selector, scope, kAudioObjectPropertyElementMain};
    UInt32 written = 0;
    OSStatus result = (*driver)->GetPropertyData(driver, obj, getpid(), &address, 0, NULL,
                                                size, &written, out);
    if (result || written != size)
        fprintf(stderr, "Object %u selector %08x returned %d, %u bytes\n", obj, selector, result, written);
    CHECK(result == noErr && written == size);
}

static UInt32 number(AudioObjectID obj, UInt32 selector) {
    UInt32 n;
    get(obj, selector, kAudioObjectPropertyScopeGlobal, &n, sizeof(n));
    return n;
}

static void checkString(AudioObjectID obj, UInt32 selector, CFStringRef expected) {
    CFStringRef s = NULL;
    get(obj, selector, kAudioObjectPropertyScopeGlobal, &s, sizeof(s));
    if (s && !CFEqual(s, expected)) CFShow(s);
    CHECK(s && CFEqual(s, expected));
    CFRelease(s);
}

static AudioObjectID stream(AudioObjectID device, UInt32 scope, Float64 rate) {
    AudioObjectID id;
    get(device, kAudioDevicePropertyStreams, scope, &id, sizeof(id));
    AudioStreamBasicDescription f;
    get(id, kAudioStreamPropertyVirtualFormat, kAudioObjectPropertyScopeGlobal, &f, sizeof(f));
    CHECK(f.mFormatID == kAudioFormatLinearPCM && f.mSampleRate == rate &&
          f.mChannelsPerFrame == 2 && f.mBitsPerChannel == 32 && f.mBytesPerFrame == 8 &&
          (f.mFormatFlags & kAudioFormatFlagIsFloat));
    return id;
}

int main(int argc, char **argv) {
    CHECK(argc == 2);
    CFURLRef url = CFURLCreateFromFileSystemRepresentation(NULL, (const UInt8 *)argv[1],
                                                         strlen(argv[1]), true);
    CFPlugInRef plugin = CFPlugInCreate(NULL, url);
    CHECK(plugin && CFEqual(CFBundleGetIdentifier(CFPlugInGetBundle(plugin)),
                            CFSTR("audio.local.vRemoteDriver2chXX")));
    CFUUIDRef factory = CFUUIDCreateFromString(NULL, CFSTR("B7C4C615-9E72-4C83-A329-71C4E50E4A91"));
    CFArrayRef factories = CFPlugInFindFactoriesForPlugInTypeInPlugIn(kAudioServerPlugInTypeUUID, plugin);
    CHECK(factories && CFArrayGetCount(factories) == 1 &&
          CFEqual(CFArrayGetValueAtIndex(factories, 0), factory));
    driver = CFPlugInInstanceCreate(NULL, factory, kAudioServerPlugInTypeUUID);
    CHECK(driver && *driver && (*driver)->Initialize(driver, &host) == noErr);

    AudioObjectID box = number(kAudioObjectPlugInObject, kAudioPlugInPropertyBoxList);
    AudioObjectID device = number(kAudioObjectPlugInObject, kAudioPlugInPropertyDeviceList);
    CHECK(number(box, kAudioBoxPropertyTransportType) == kAudioDeviceTransportTypeVirtual);
    CHECK(number(device, kAudioDevicePropertyTransportType) == kAudioDeviceTransportTypeUSB);
    CHECK(number(device, kAudioDevicePropertyDeviceIsAlive) == 1);
    checkString(device, kAudioObjectPropertyName, CFSTR("vRemoteDr 2ch"));
    checkString(device, kAudioDevicePropertyDeviceUID, CFSTR("vRemoteDr2ch_UID"));
    checkString(device, kAudioDevicePropertyModelUID, CFSTR("vRemoteDr2ch_ModelUID"));
    Float64 rate;
    get(device, kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal, &rate, sizeof(rate));
    AudioObjectID input = stream(device, kAudioObjectPropertyScopeInput, rate);
    AudioObjectID output = stream(device, kAudioObjectPropertyScopeOutput, rate);
    CHECK(input != output);
    printf("vRemoteDr 2ch, vRemoteDr2ch_UID, Device USB / Box virtual, %.0f Hz Float32 stereo\n", rate);

    enum { frames = 256, samples = frames * 2 };
    Float32 sent[samples], received[samples];
    AudioServerPlugInIOCycleInfo cycle = {.mNominalIOBufferFrameSize = frames};
    CHECK((*driver)->StartIO(driver, device, 1) == noErr);
    for (int block = 0; block < 4; ++block) {
        cycle.mIOCycleCounter = block + 1;
        cycle.mCurrentTime.mSampleTime = block * frames;
        cycle.mInputTime.mSampleTime = cycle.mOutputTime.mSampleTime = (block + 1) * frames;
        for (int i = 0; i < samples; ++i) {
            sent[i] = block == 3 ? 0 : ((i * 17 + block) % 61 - 30) / 64.f;
            received[i] = NAN;
        }
        CHECK((*driver)->DoIOOperation(driver, device, output, 1, kAudioServerPlugInIOOperationWriteMix,
                                      frames, &cycle, sent, NULL) == noErr);
        CHECK((*driver)->DoIOOperation(driver, device, input, 1, kAudioServerPlugInIOOperationReadInput,
                                      frames, &cycle, received, NULL) == noErr);
        for (int i = 0; i < samples; ++i) CHECK(fabsf(received[i] - sent[i]) < 1e-6f);
    }
    CHECK((*driver)->StopIO(driver, device, 1) == noErr);
    puts("PASS: factory + identity + duplex streams + 1024 stereo frames including silence");
    return 0;
}
