import CoreAudio
import Foundation

/// The installed BlackHole upstream and the derived loopback can coexist.
/// Resolve only the derived UID and never use a default or a name-based fallback.
struct VRemoteAudioDevice: Equatable {
    let id: AudioDeviceID
    let sampleRate: Double
    private static let uid = "vRemoteDr2ch_UID"

    static func current() -> Self? {
        // Read DeviceUID directly. BlackHole 0.7.1's internal UID translator
        // rejects a CFString-sized qualifier even when the device is present.
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let system = AudioObjectID(kAudioObjectSystemObject)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr,
              size > 0 else { return nil }
        let stride = MemoryLayout<AudioDeviceID>.stride
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / stride)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &ids) == noErr,
              let id = ids.prefix(Int(size) / stride).first(where: hasTargetUID),
              property(id, kAudioDevicePropertyDeviceIsAlive, into: UInt32()) == 1,
              property(id, kAudioDevicePropertyTransportType, into: UInt32()) == kAudioDeviceTransportTypeUSB,
              let rate = streamRate(id, scope: kAudioObjectPropertyScopeOutput),
              streamRate(id, scope: kAudioObjectPropertyScopeInput) == rate
        else { return nil }
        return Self(id: id, sampleRate: rate)
    }

    private static func hasTargetUID(_ id: AudioDeviceID) -> Bool {
        guard let ref = property(id, kAudioDevicePropertyDeviceUID, into: Optional<Unmanaged<CFString>>.none),
              let value = ref else { return false }
        return value.takeRetainedValue() as String == uid
    }

    private static func streamRate(_ id: AudioDeviceID, scope: AudioObjectPropertyScope) -> Double? {
        guard let stream = property(id, kAudioDevicePropertyStreams, scope: scope, into: AudioStreamID()),
              let format = property(stream, kAudioStreamPropertyVirtualFormat, into: AudioStreamBasicDescription()),
              format.mFormatID == kAudioFormatLinearPCM,
              format.mFormatFlags & kAudioFormatFlagIsFloat != 0,
              format.mFormatFlags & kAudioFormatFlagIsBigEndian == 0,
              format.mBitsPerChannel == 32, format.mChannelsPerFrame == 2,
              format.mBytesPerFrame == (format.mFormatFlags & kAudioFormatFlagIsNonInterleaved == 0 ? 8 : 4),
              format.mSampleRate.isFinite, format.mSampleRate > 0
        else { return nil }
        return format.mSampleRate
    }

    private static func property<T>(
        _ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal, into initial: T
    ) -> T? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain
        )
        var value = initial
        var size = UInt32(MemoryLayout<T>.size)
        let status = withUnsafeMutablePointer(to: &value) { pointer in
            AudioObjectGetPropertyData(object, &address, 0, nil, &size, pointer)
        }
        return status == noErr && size == MemoryLayout<T>.size ? value : nil
    }
}
