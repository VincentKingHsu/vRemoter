import Foundation

func require(_ condition: @autoclosure () -> Bool, _ message: String) {
    guard condition() else {
        FileHandle.standardError.write(Data("FAIL: \(message)\n".utf8))
        exit(1)
    }
}

do {
    let versionFile = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("VERSION")
    let expected = try String(contentsOf: versionFile, encoding: .utf8)
        .trimmingCharacters(in: .whitespacesAndNewlines)
    require(BuildVersion.number == expected, "debug build did not read the project VERSION")
    require(BuildVersion.current == expected, "update version must exclude the dev label")
    require(BuildVersion.label == "\(expected) dev", "console must identify the debug build")
    require(BuildVersion.parseProjectVersion(" 1.0.0-beta.1\r\n") == "1.0.0-beta.1", "prerelease version")
    for invalid in ["", "  ", "development", "1.2.3 dev", "1.2.3\n4.5.6"] {
        require(BuildVersion.parseProjectVersion(invalid) == nil, "invalid version: \(invalid)")
    }
    print("PASS: debug version matches VERSION and keeps the dev suffix out of comparisons")

    var links = RemoteConnections()
    require(links.status == .offline, "initial connection")
    links.chromecast.ble = true
    require(links.status == .bluetoothOnly, "BLE connection precedes voice discovery")
    var voice = ATVVReadiness()
    voice.capabilitiesAccepted = true
    voice.audioSubscribed = true
    require(!voice.ready, "missing control notifications")
    voice.controlSubscribed = true
    require(voice.ready, "successful negotiation and both subscriptions")
    links.chromecast.voiceReady = voice.ready
    require(links.status == .voiceOnly, "Chromecast voice works without a registered HID device")
    links.x6.hid = true
    require(links.status == .split, "different models must not produce a false ready state")
    links.chromecast.streaming = true
    require(links.status == .voiceOnly, "active Chromecast still lacks buttons")
    links.x6.ble = true
    links.x6.voiceReady = true
    require(links.status == .voiceOnly, "idle X6 cannot mask an active Chromecast HID failure")
    links.chromecast.hid = true
    require(links.status == .ready, "HID arrival during streaming")
    links.x6 = .init()
    links.chromecast.streaming = false
    voice.audioSubscribed = false
    links.chromecast.voiceReady = voice.ready
    require(links.status == .buttonsOnly, "lost audio subscription")
    links.chromecast.ble = false
    require(links.status == .buttonsOnly, "independent HID survives BLE disconnect")
    links.chromecast.hid = false
    require(links.status == .offline, "both transports disconnected")
    voice = ATVVReadiness(audioSubscribed: true, controlSubscribed: true)
    require(!voice.ready, "reconnection must negotiate fresh capabilities")
    voice.capabilitiesAccepted = true
    require(voice.ready, "notifications may arrive before capabilities")
    print("PASS: voice handshake, HID, partial connections, simultaneous models and reconnection")

    require(SiriRemoteButton.vendorID == 0x004C && SiriRemoteButton.productID == 0x0314, "A2540 identity")
    let usages: [(UInt32, UInt32, SiriRemoteButton)] = [
        (12, 0x42, .up), (12, 0x43, .down), (12, 0x44, .left), (12, 0x45, .right),
        (12, 0x80, .select), (1, 0x86, .back), (12, 0x60, .tv), (12, 0x04, .voice),
        (12, 0xCD, .playPause), (12, 0xE2, .mute), (12, 0xE9, .volumeUp),
        (12, 0xEA, .volumeDown), (12, 0x30, .power)
    ]
    require(Set(usages.map { $0.2 }) == Set(SiriRemoteButton.allCases), "missing Siri button test")
    for (page, usage, button) in usages {
        require(SiriRemoteButton(page: page, usage: usage) == button, "wrong HID key for \(button)")
    }
    for page: UInt32 in [0xFF00, 0x0D, 0x20, 0x07] {
        require(SiriRemoteButton(page: page, usage: 4) == nil, "non-consumer event toggled Siri")
    }
    var input = SiriRemoteInput<Int>()
    require(!input.changed(.voice, on: 1, value: 0), "unmatched release")
    require(!input.changed(.voice, on: 1, value: 2), "non-binary value")
    require(input.changed(.voice, on: 1, value: 1), "first Siri down")
    require(!input.changed(.voice, on: 1, value: 1), "repeat")
    require(!input.changed(.voice, on: 2, value: 1), "mirrored Siri down")
    require(input.changed(.up, on: 1, value: 1), "independent ring press")
    require(input.remove(1) == [.up], "disconnect releases only keys without mirrors")
    require(input.changed(.voice, on: 2, value: 0), "final Siri up")
    require(input.remove(2).isEmpty, "no duplicate release")
    require(input.changed(.voice, on: 2, value: 1), "reconnected Siri down")
    require(input.remove(2) == [.voice], "cancel held voice on loss")
    links.siriRemote = .detected
    require(links.status == .siriRemote(.detected) && !links.streaming, "passive connection")
    links.siriRemote = .mapped
    require(links.status == .siriRemote(.mapped), "Siri doesn't need an ATVV handshake")
    links.x6 = .init(hid: true, ble: true, voiceReady: true)
    require(links.status == .ready, "Siri connection must not hide an idle ready X6")
    links.siriRecording = true
    require(links.status == .siriRemote(.mapped) && !links.streaming, "Mac mic does not mean BLE audio")
    links.siriRecording = false
    links.x6.hid = false
    links.x6.streaming = true
    require(links.status == .voiceOnly, "Siri does not supply missing X6 buttons")
    print("PASS: A2540 button usages, duplicate events, disconnects and Mac-only status")

    let protocolHandler = ATVVProtocol()
    try protocolHandler.acceptCapabilities(
        ATVVCapabilities(
            version: .v10,
            codecs: ATVVCodec.adpcm16k.rawValue,
            interactionModel: 0,
            frameSize: 120
        )
    )

    let packet = Data([0x12, 0x34, 0xAB, 0xCD, 0x56, 0x78])
    protocolHandler.beginAudioStream(codec: .adpcm16k)
    let first = protocolHandler.decodeAudio(packet)
    require(first != nil, "first stream did not decode")

    _ = protocolHandler.decodeAudio(Data(repeating: 0x77, count: 24))
    protocolHandler.endAudioStream()
    protocolHandler.beginAudioStream(codec: .adpcm16k)
    let second = protocolHandler.decodeAudio(packet)

    require(second != nil, "second stream did not decode")
    require(first?.samples == second?.samples, "ADPCM state was not reset")
    require(first?.sequence == 0, "first stream sequence did not start at zero")
    require(second?.sequence == 0, "second stream sequence did not restart")

    // AUDIO_SYNC is allowed on either side of AUDIO_START. Verify that START
    // no longer erases a sync received during MIC_OPEN.
    protocolHandler.prepareForAudioStream()
    protocolHandler.applyAudioSync(
        codec: .adpcm16k,
        sequence: 42,
        predictor: 1_234,
        stepIndex: 20
    )
    protocolHandler.beginAudioStream(codec: .adpcm16k)
    let synced = protocolHandler.decodeAudio(Data([0x12, 0x34]))
    require(synced?.sequence == 42, "AUDIO_START erased AUDIO_SYNC sequence")
    require(
        synced?.samples.first != first?.samples.first,
        "AUDIO_START erased AUDIO_SYNC decoder state"
    )

    // A sync applied during one active stream must not become the initializer
    // for the next stream.
    protocolHandler.applyAudioSync(
        codec: .adpcm16k,
        sequence: 70,
        predictor: -2_000,
        stepIndex: 30
    )
    _ = protocolHandler.decodeAudio(Data([0x77, 0x77]))
    protocolHandler.endAudioStream()
    protocolHandler.beginAudioStream(codec: .adpcm16k)
    let afterActiveSync = protocolHandler.decodeAudio(packet)
    require(
        afterActiveSync?.samples == first?.samples,
        "active-stream AUDIO_SYNC leaked into the next stream"
    )
    require(
        afterActiveSync?.sequence == 0,
        "new unsynchronized stream sequence did not reset"
    )

    print("PASS: repeated AUDIO_START resets unsynchronized streams")
    print("PASS: AUDIO_START preserves a fresh AUDIO_SYNC")
    print("PASS: active-stream AUDIO_SYNC does not leak into next stream")
} catch {
    FileHandle.standardError.write(Data("FAIL: \(error)\n".utf8))
    exit(1)
}
