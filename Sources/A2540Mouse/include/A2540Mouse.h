// Private to the development app. All calls are made on the main thread.
#import <Foundation/Foundation.h>
NS_ASSUME_NONNULL_BEGIN
FOUNDATION_EXPORT void VRMousePrepare(BOOL mapped, BOOL center, BOOL shortcuts, BOOL tap);
FOUNDATION_EXPORT void VRMouseSyncDesktop(void);
FOUNDATION_EXPORT void VRMouseTick(void);
FOUNDATION_EXPORT BOOL VRMouseRunning(void);
FOUNDATION_EXPORT BOOL VRMouseArmed(void);
FOUNDATION_EXPORT void VRMouseRequestJointStart(void);
FOUNDATION_EXPORT BOOL VRMouseReadyForAuthorization(void);
FOUNDATION_EXPORT BOOL VRMouseParked(void);
FOUNDATION_EXPORT BOOL VRMouseStoppedForIdle(void);
FOUNDATION_EXPORT NSString *VRMouseStatus(void);
FOUNDATION_EXPORT NSString *VRMouseSummary(void);
FOUNDATION_EXPORT void VRMouseStop(void);
// Park an already calibrated session before the Terminal password prompt.
FOUNDATION_EXPORT BOOL VRMouseParkForVoice(void);
FOUNDATION_EXPORT BOOL VRMouseStartWithVoice(void);
FOUNDATION_EXPORT void VRMouseCancelPark(void);
FOUNDATION_EXPORT void VRMouseSetSpeaking(BOOL speaking);
FOUNDATION_EXPORT void VRMouseVoiceActivity(void);
FOUNDATION_EXPORT void VRMouseOtherKey(BOOL held);
// 1 = Back, 2 = TV, 3 = physical center. Return YES only for a short
// Back/TV release that should be forwarded to the original mapping.
FOUNDATION_EXPORT BOOL VRMousePress(int key, BOOL down, uint64_t timestamp);
NS_ASSUME_NONNULL_END
