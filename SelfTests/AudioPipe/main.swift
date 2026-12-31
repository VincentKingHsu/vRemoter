import CoreAudio
import Foundation

// Stand in for preferences. Never call AppStorage.prepare() or change real defaults.
enum AppStorage {
    static var macInputEnabled = true
    static var remoteInputEnabled = true
}

func render(_ pipe: AudioPipe, frames: Int, expected: Float) {
    var output = [Float](repeating: .nan, count: frames * 2)
    output.withUnsafeMutableBytes { bytes in
        var data = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
            mNumberChannels: 2, mDataByteSize: UInt32(bytes.count), mData: bytes.baseAddress
        ))
        pipe.renderOffline(&data)
    }
    precondition(output.allSatisfy { abs($0 - expected) < 0.000001 }, "Unexpected stereo mix")
}

for rate in [48_000.0, 44_100.0] {
    let frames = Int(rate / 100) // 10 ms
    let pipe = AudioPipe(offlineRate: rate)
    precondition(!pipe.isOutputDeviceAvailable)
    pipe.setRoute(.mixed)
    // 120 ms of Mac data must remain queued until the next 10 ms arrives.
    pipe.injectMac(Array(repeating: 0.25, count: 5760), rate: 48_000)
    render(pipe, frames: frames, expected: 0)
    for remoteRate in [8_000.0, 16_000.0] {
        pipe.injectMac(Array(repeating: 0.25, count: 480), rate: 48_000)
        for _ in 0..<2 {
            pipe.feed(samples: Array(repeating: 2048, count: Int(remoteRate / 200)),
                      inputSampleRate: remoteRate)
        }
        render(pipe, frames: frames, expected: (0.25 + 0.625) / 2)
        render(pipe, frames: frames, expected: 0)
    }
    // Siri uses Mac immediately, even with the remote toggle enabled and
    // stale BLE packets in flight. Switching back restores the normal delay.
    pipe.setRoute(.macOnly)
    pipe.injectMac(Array(repeating: -0.25, count: frames), rate: rate)
    pipe.feed(samples: Array(repeating: Int16.max, count: 160), inputSampleRate: 16_000)
    render(pipe, frames: frames, expected: -0.25)
    precondition(pipe.isRemoteInputEnabled && AppStorage.remoteInputEnabled)
    pipe.setRoute(.mixed)
    pipe.injectMac(Array(repeating: 0.5, count: frames), rate: rate)
    render(pipe, frames: frames, expected: 0)
    print("PASS: \(rate) Hz Siri Remote Mac-only route, BLE isolation and mixer restore")
    pipe.setRoute(.inactive)
    pipe.setInputEnabled(mac: true, remote: false)
    pipe.setRoute(.mixed)
    pipe.injectMac(Array(repeating: -0.5, count: frames), rate: rate)
    pipe.feed(samples: [8192], inputSampleRate: 16_000)
    render(pipe, frames: frames, expected: -0.5)
    pipe.setInputEnabled(mac: false, remote: true)
    pipe.feed(samples: Array(repeating: Int16.max, count: 160), inputSampleRate: 16_000)
    render(pipe, frames: frames, expected: 1)
    pipe.feed(samples: Array(repeating: 2048, count: 160), inputSampleRate: 16_000)
    pipe.setRoute(.inactive)
    render(pipe, frames: frames, expected: 0)
    AppStorage.macInputEnabled = true
    print("PASS: \(rate) Hz stereo, Mac + BLE 8/16 kHz, solo inputs, limiting, silence and queue reset")
}
