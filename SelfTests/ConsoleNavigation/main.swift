import AppKit

enum AppAnalytics {
    static func signal(_ event: String, parameters: [String: String] = [:]) {}
}

private final class ScratchDefaults: UserDefaults {
    private var values: [String: Any] = [:]
    override func set(_ value: Any?, forKey key: String) { values[key] = value }
    override func string(forKey key: String) -> String? { values[key] as? String }
}

@MainActor private func testNavigation() {
    let app = NSApplication.shared
    app.setActivationPolicy(.prohibited)
    let model = ConsoleViewModel(defaults: ScratchDefaults())
    let controller = DebugWindowController(model: model)
    let window = controller.window!
    let view = window.contentView!
    model.microphoneGranted = true
    model.bluetoothGranted = true
    model.driverAvailable = true
    model.updateInputPermissions(.init(accessibility: true, post: true, listen: true))
    model.connections.chromecast = .init(ble: true, voiceReady: true)
    model.connections.x6 = .init(hid: true, ble: true, voiceReady: true)
    model.connections.siriRemote = .detected
    window.alphaValue = 0
    window.orderBack(nil)
    defer { window.orderOut(nil) }
    app.finishLaunching()

    func settle(_ seconds: Double) {
        window.layoutIfNeeded()
        view.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        let until = Date(timeIntervalSinceNow: seconds)
        while Date() < until {
            if let event = app.nextEvent(matching: .any, until: until, inMode: .default, dequeue: true) {
                app.sendEvent(event)
            }
            app.updateWindows()
        }
    }

    // Coordinates are relative to the 775 x 658 console, excluding the title bar.
    // Only this test process receives these events. No CGEvent.post or AX actions.
    func click(_ x: CGFloat, _ y: CGFloat) {
        let point = NSPoint(x: x, y: 658 - y)
        let time = ProcessInfo.processInfo.systemUptime
        func event(_ type: NSEvent.EventType, _ offset: Double) -> NSEvent {
            NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: time + offset,
                               windowNumber: window.windowNumber, context: nil, eventNumber: 1,
                               clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0)!
        }
        // Queue the release before dispatching the press for synchronous tracking loops.
        app.postEvent(event(.leftMouseUp, 0.01), atStart: true)
        app.sendEvent(event(.leftMouseDown, 0))
        settle(0.032)
    }

    func check(_ condition: Bool, _ message: String) {
        guard !condition else { return }
        FileHandle.standardError.write(Data("FAIL: \(message) on \(model.selectedPage), \(model.connectionLabel)\n".utf8))
        exit(1)
    }

    func snapshot(_ name: String) {
        guard CommandLine.arguments.contains("--snapshots") else { return }
        let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let url = URL(fileURLWithPath: ".build/console-navigation/\(name).png")
        try! bitmap.representation(using: .png, properties: [:])!.write(to: url)
    }

    settle(0.4)
    click(355, 54)
    check(model.selectedPage == .mapping, "initial mapping click")
    let cases: [(SupportedRemoteID, CGFloat, RemoteConnections.Status)] = [
        (.siriRemote2, 440, .siriRemote(.detected)), (.chromecast, 306, .voiceOnly), (.x6, 375, .ready)
    ]
    for (remote, row, expected) in cases {
        #if VR_DEV_VOICE
        click(116, model.selectedDevice == .siriRemote2 ? row - 130 : row)
        #else
        click(116, row)
        #endif
        check(model.preferredDevice == remote, "select \(remote) using device row")
        snapshot("\(remote.rawValue)-before")
        #if VR_DEV_MOUSE
        if remote == .siriRemote2 {
            let mouse = SiriRemoteMouse.shared
            check(!mouse.running && !mouse.tap && !mouse.shortcuts, "mouse defaults")
            #if VR_DEV_VOICE
            let voice = SiriRemoteVoice.shared
            check(!voice.useSkydive && voice.includeVoice && voice.includeMouse, "original default target")
            voice.useSkydive = true
            let otherDevices = model.connections.x6
            model.connections.x6 = .init()
            settle(0.08)
            snapshot("siriRemote2-skydive")
            model.connections.x6 = otherDevices
            check(mouse.status.isEmpty && !mouse.awaitingVoice && !voice.running, "joint mode defaults off")
            click(715, 171)
            check(!voice.includeMouse && voice.includeVoice, "voice only")
            click(715, 171)
            click(715, 235)
            check(voice.includeMouse && !voice.includeVoice, "mouse only")
            click(715, 235)
            check(voice.includeMouse && voice.includeVoice && voice.useSkydive, "joint Skydive choice")
            click(597, 316)
            check(!mouse.status.isEmpty && !mouse.running && !mouse.awaitingVoice && !voice.running,
                  "joint start without a bridge stops before authorization")
            click(541, 197)
            check(mouse.shortcuts, "hold shortcuts toggle")
            click(541, 197)
            check(!mouse.shortcuts, "hold shortcuts reset")
            voice.useSkydive = false
            #else
            click(542, 333)
            check(mouse.shortcuts, "hold shortcuts toggle")
            click(542, 333)
            check(!mouse.shortcuts, "hold shortcuts reset")
            click(705, 309)
            check(!mouse.status.isEmpty && !mouse.running, "prepare reports absent bridge without HID startup")
            #endif
        }
        #endif
        // Probe label, glyph, center, both margins and the top/bottom padding.
        for y: CGFloat in [42, 54, 66] {
            for x: CGFloat in [218, 225, 237, 247, 257, 261, 262, 263, 273, 283, 297, 305] {
                click(x, y)
                check(model.selectedPage == .mixer, "Audio click at \(x), \(y)")
                #if VR_DEV_VOICE
                let macOnly = false
                #else
                let macOnly = remote == .siriRemote2
                #endif
                check(model.selectedDevice == remote && model.selectedStatus == expected &&
                      model.connectionLabel.contains(remote.shortName) && model.macOnly == macOnly,
                      "Audio must describe \(remote)")
                click(x + 100, y)
                check(model.selectedPage == .mapping && model.selectedDevice == remote,
                      "Mapping click at \(x + 100), \(y)")
            }
        }
        snapshot("\(remote.rawValue)-return")
        #if VR_DEV_VOICE
        check(!model.canMonitorSiri, "no new side-key target on mapping page")
        #endif
        click(261, 54)
        snapshot("\(remote.rawValue)-audio")
        #if VR_DEV_VOICE
        check(model.canMonitorSiri == (remote == .siriRemote2), "only A2540 audio console")
        #endif
        if remote == .siriRemote2 {
            #if VR_DEV_VOICE
            let voice = SiriRemoteVoice.shared
            check(!voice.includeMac && voice.includeRemote && !voice.sending, "ambient audio requires an explicit choice")
            voice.includeMac = true
            voice.useSkydive = true
            settle(0.42)
            snapshot("siri-mix-skydive")
            model.activeModal = .donation
            check(!model.canMonitorSiri, "modal blocks foreground press")
            model.activeModal = nil
            voice.updateLevels(mac: 0.1, remote: 0.5, output: 0.3)
            settle(0.2)
            check(abs(voice.levels.remote + 6.02) < 0.01, "remote meter reads its own channel")
            voice.updateLevels(mac: 0.1, remote: 0, output: 0.1)
            settle(0.2)
            check(voice.levels.remote == -120 && abs((voice.remotePeakDB ?? 0) + 6.02) < 0.01,
                  "live remote bar clears, last peak remains")
            snapshot("siri-mix-peak")
            voice.updateLevels(mac: 0, remote: 0, output: 0)
            voice.clearNotice()
            check(voice.remotePeakDB == nil, "clear stale peak on source change")
            voice.useSkydive = false
            settle(0.42)
            check(voice.includeMac && voice.includeRemote, "same mixer for Doubao and Skydive")
            snapshot("siri-mix-doubao")
            voice.includeMac = false
            voice.includeRemote = false
            check(!voice.hasInput && !voice.running, "disabled inputs cannot send")
            voice.includeRemote = true
            #endif
            for state in [SiriRemoteConnection.offline, .blocked, .mapped, .detected] {
                model.connections.siriRemote = state
                settle(0.05)
                check(model.selectedStatus == .siriRemote(state) && model.connectionLabel.contains(state.label),
                      "Siri connection change \(state)")
            }
        }
        click(687, 506)
        check(model.selectedPage == .mapping && model.preferredDevice == remote, "Switch device button")
        print("PASS \(remote.rawValue) 36 Audio + 36 Mapping clicks, status and Switch device")
    }
    check(model.remoteInputEnabled && model.macInputEnabled && !model.recording,
          "navigation must leave mixer controls and recording unchanged")
}

MainActor.assumeIsolated { testNavigation() }
