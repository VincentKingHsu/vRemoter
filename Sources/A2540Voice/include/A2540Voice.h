#import <Foundation/Foundation.h>
#import <CoreAudio/CoreAudio.h>

NS_ASSUME_NONNULL_BEGIN
// All control calls are main-thread only. AudioPipe holds its existing
// state lock while using the feed and detaches it before engine teardown.
FOUNDATION_EXPORT BOOL VRVoiceRender(void *feed, AudioDeviceID device, AudioBufferList *out);
typedef struct { float mac,remote,output; } VRVoiceLevels;
FOUNDATION_EXPORT VRVoiceLevels VRVoiceReadLevels(void *feed);
FOUNDATION_EXPORT BOOL VRVoiceMacActive(void *feed);
FOUNDATION_EXPORT void VRVoicePushMac(void *feed, const float *input, unsigned frames);
@interface VRVoiceEngine : NSObject
@property(nonatomic,readonly) NSString *message;
@property(nonatomic,readonly) NSString *metrics;
@property(nonatomic,readonly) BOOL finished, speaking, escaped, canRepeat;
@property(nonatomic,readonly) BOOL pendingStart, startConfirmed, captureEnded, sideHeld;
@property(nonatomic) BOOL acceptsSideStart;
@property(nonatomic) BOOL skydive;
// True only while the A2540 audio console itself is the active window.
@property(nonatomic,copy,nullable) BOOL (^mixerInFront)(void);
@property(nonatomic) BOOL includeMac, remoteMuted;
- (void)refreshMac;
@property(nonatomic) BOOL producerLaunched;
@property(nonatomic,readonly) BOOL needsReplayConfirmation;
- (BOOL)confirmReplay;
- (void)cancelPendingStart;
@property(nonatomic,readonly) NSString *targetHint;
@property(nonatomic,readonly) void *feed;
@property(nonatomic,copy) BOOL (^claim)(void);
@property(nonatomic,copy) void (^relinquish)(void);
- (BOOL)prepare:(int)fd device:(AudioDeviceID)device mapped:(BOOL)mapped NS_SWIFT_NAME(prepare(fd:device:mapped:));
- (void)edge:(BOOL)pressed stamp:(uint64_t)stamp NS_SWIFT_NAME(edge(pressed:stamp:));
- (void)beginCapture:(double)seconds;
// The caller must exclude rendering and capture while resetting the ring.
- (BOOL)resetForNextInput:(int)fd NS_SWIFT_NAME(resetForNextInput(_:));
- (void)tick;
- (void)stop;
- (void)cancelByEscape;
@end
NS_ASSUME_NONNULL_END
