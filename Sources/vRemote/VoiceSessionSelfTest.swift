#if DEBUG
import CoreAudio
import Foundation

enum VoiceSessionSelfTest {
    private final class FakeDoubaoState: DoubaoAudioStateProviding {
        var onSnapshotChanged: ((DoubaoAudioStateMonitor.Snapshot) -> Void)?
        private(set) var snapshot: DoubaoAudioStateMonitor.Snapshot

        init(state: DoubaoAudioStateMonitor.State = .inactive) {
            snapshot = Self.makeSnapshot(state)
        }

        func start() {}
        func stop() {}

        func snapshotNow() -> DoubaoAudioStateMonitor.Snapshot {
            snapshot
        }

        func emit(_ state: DoubaoAudioStateMonitor.State) {
            snapshot = Self.makeSnapshot(state)
            onSnapshotChanged?(snapshot)
        }

        private static func makeSnapshot(
            _ state: DoubaoAudioStateMonitor.State
        ) -> DoubaoAudioStateMonitor.Snapshot {
            DoubaoAudioStateMonitor.Snapshot(
                state: state,
                pid: 123,
                processObjectID: 456,
                inputDeviceIDs: state == .active ? [789] : [],
                inputDeviceNames: state == .active ? ["vRemoteDr 2ch"] : []
            )
        }
    }

    private final class Harness {
        let doubao: FakeDoubaoState
        let coordinator: X6SessionCoordinator
        var clock = Date(timeIntervalSince1970: 1_000)
        var triggerTapCount = 0
        var routeChanges = [AudioPipe.Route]()
        var openRequests = [(VoiceRemoteID, Bool)]()
        var closeRequestCount = 0
        var openResults = [RemoteMicrophoneOpenResult]()
        var preferredRemote: VoiceRemoteID? = .chromecast

        init(initialState: DoubaoAudioStateMonitor.State = .inactive) {
            doubao = FakeDoubaoState(state: initialState)
            var routeSink: ((AudioPipe.Route) -> Void)?
            var triggerSink: (() -> Void)?
            var nowSink: (() -> Date)?
            coordinator = X6SessionCoordinator(
                doubaoState: doubao,
                setRoute: { routeSink?($0) },
                triggerTap: { triggerSink?() },
                now: { nowSink?() ?? Date(timeIntervalSince1970: 0) }
            )
            routeSink = { [weak self] active in
                self?.routeChanges.append(active)
            }
            triggerSink = { [weak self] in
                self?.triggerTapCount += 1
            }
            nowSink = { [weak self] in
                self?.clock ?? Date(timeIntervalSince1970: 0)
            }
            coordinator.preferredRemoteProvider = { [weak self] in
                self?.preferredRemote
            }
            coordinator.onMicrophoneOpenRequested = {
                [weak self] remote, bypass in
                guard let self else { return .unavailable }
                self.openRequests.append((remote, bypass))
                return self.openResults.isEmpty
                    ? .sent
                    : self.openResults.removeFirst()
            }
            coordinator.onMicrophoneCloseRequested = { [weak self] in
                self?.closeRequestCount += 1
            }
            coordinator.start()
        }

        func advance(_ seconds: TimeInterval) {
            clock = clock.addingTimeInterval(seconds)
        }

        func beginChromecastPress() {
            coordinator.remoteAudioStarted(
                remote: .chromecast,
                reason: 0x03,
                supportsPhysicalHoldGesture: true
            )
        }

        func endChromecastPress() {
            coordinator.remoteAudioStopped(remote: .chromecast, reason: 0x02)
        }

        func siri(_ down: Bool, macEnabled: Bool = true) {
            coordinator.siriButtonChanged(isDown: down, macInputEnabled: macEnabled)
        }
    }

    private final class CheckContext {
        private(set) var failures = 0

        func expect(
            _ condition: @autoclosure () -> Bool,
            _ message: String
        ) {
            if condition() {
                VoiceSessionSelfTest.emit("[SELF-TEST] PASS \(message)")
            } else {
                failures += 1
                VoiceSessionSelfTest.emit("[SELF-TEST] FAIL \(message)")
            }
        }
    }

    private static func emit(_ message: String) {
        FileHandle.standardError.write(Data((message + "\n").utf8))
    }

    static func run() -> Bool {
        let checks = CheckContext()
        MainActor.assumeIsolated {
            testConsoleSelection(checks)
            testPermissionChanges(checks)
        }
        #if VR_DEV_VOICE
        let direct = Harness(initialState: .unavailable)
        checks.expect(!direct.coordinator.claimA2540(), "Doubao mode still requires a ready IME")
        checks.expect(direct.coordinator.claimA2540(direct: true), "Skydive can start without Doubao")
        checks.expect(!direct.coordinator.claimA2540(direct: true), "Skydive never double claims")
        direct.coordinator.remoteAudioStarted(remote: .x6, reason: 0)
        direct.coordinator.remoteAudioStarted(remote: .chromecast, reason: 0)
        direct.coordinator.releaseA2540()
        checks.expect(direct.openRequests.isEmpty && direct.routeChanges.isEmpty && direct.triggerTapCount == 0,
                      "Direct voice does not start a keyboard trigger, Mac mix, X6 or Chromecast")
        direct.doubao.emit(.active)
        checks.expect(!direct.coordinator.claimA2540(direct: true), "Direct voice rejects active Doubao recording")
        let mix = Harness()
        checks.expect(mix.coordinator.reserveDirectMix(), "reserve one continuous Mac route")
        checks.expect(!mix.coordinator.reserveDirectMix() && !mix.coordinator.claimA2540(),
                      "no duplicate reservations or Doubao adoption")
        for _ in 0..<2 {
            checks.expect(mix.coordinator.claimA2540(direct: true), "Siri joins an existing Skydive mix")
            mix.coordinator.releaseA2540()
        }
        mix.doubao.emit(.active)
        mix.coordinator.triggerDownObserved(isSynthetic: false)
        mix.coordinator.remoteAudioStarted(remote: .x6, reason: 0)
        mix.coordinator.remoteAudioStarted(remote: .chromecast, reason: 0)
        checks.expect(!mix.coordinator.claimA2540(direct: true) &&
                      mix.routeChanges.isEmpty && mix.openRequests.isEmpty, "no second reader or BLE takeover between holds")
        mix.doubao.emit(.inactive)
        mix.coordinator.endDirectMix()
        checks.expect(mix.coordinator.claimA2540(), "Doubao resumes after Skydive closes")
        mix.coordinator.releaseA2540()
        let mic = Harness()
        checks.expect(mic.coordinator.claimA2540(), "A2540 claims idle route")
        checks.expect(!mic.coordinator.claimA2540(), "A2540 cannot double claim")
        mic.doubao.emit(.active)
        mic.coordinator.triggerDownObserved(isSynthetic: true)
        mic.coordinator.remoteAudioStarted(remote: .x6, reason: 0)
        mic.coordinator.remoteAudioStarted(remote: .chromecast, reason: 0)
        mic.coordinator.releaseA2540()
        mic.doubao.emit(.active)
        checks.expect(mic.openRequests.isEmpty && mic.routeChanges.isEmpty &&
                      mic.triggerTapCount == 0, "A2540 snapshots do not start BLE, Mac mix or a second trigger")
        mic.doubao.emit(.inactive)
        mic.coordinator.triggerDownObserved(isSynthetic: false)
        checks.expect(!mic.coordinator.claimA2540() && !mic.openRequests.isEmpty,
                      "physical keyboard route resumes and rejects overlapping A2540 holds")
        mic.coordinator.stop()
        #endif
        testActiveBeforeRelease(checks)
        testStopBeforeActive(checks)
        testSecondTapCloses(checks)
        testLongPressCloses(checks)
        testKeyboardOpenRemoteClose(checks)
        testRemoteOpenKeyboardClose(checks)
        testX6ReasonZeroOpens(checks)
        testChromecastReasonZeroWhileClosedIsIgnored(checks)
        testIndependentRemoteStops(checks)
        testDebouncedRetry(checks)
        testSiriMapping(checks)
        testSiriToggle(checks)
        testSiriHoldAndCancel(checks)
        testSiriIsolation(checks)
        testSiriCloseVerification(checks)
        emit("[SELF-TEST] completed failures=\(checks.failures)")
        return checks.failures == 0
    }

    @MainActor private static func testConsoleSelection(_ c: CheckContext) {
        let suite = "vRemoter.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = ConsoleViewModel(defaults: defaults)
        model.connections.x6 = .init(hid: true, ble: true, voiceReady: true)
        c.expect(model.selectedDevice == .x6 && model.ready, "single X6 is selected automatically")
        model.connections.chromecast = .init(ble: true, voiceReady: true)
        model.connections.siriRemote = .detected
        model.selectedPage = .mapping
        model.selectDevice(.siriRemote2)
        model.selectedPage = .mixer
        #if VR_DEV_VOICE
        let legacyOnly = false
        #else
        let legacyOnly = true
        #endif
        c.expect(model.selectedStatus == .siriRemote(.detected) && model.ready != legacyOnly && model.macOnly == legacyOnly,
                 "selected passive Siri takes precedence over Chromecast ATVV and ready X6")
        model.selectedPage = .mapping
        c.expect(model.selectedDevice == .siriRemote2, "returning to mapping retains Siri")
        model.selectedPage = .mixer
        for state in [SiriRemoteConnection.offline, .blocked, .noSiriKey, .mapped] {
            model.connections.siriRemote = state
            c.expect(model.selectedStatus == .siriRemote(state) && model.connectionLabel.contains(state.label),
                     "selected Siri state follows \(state)")
        }
        c.expect(model.ready && model.remoteInputEnabled, "Siri preview preserves the BLE mic setting")
        model.macInputEnabled = false
        c.expect(model.ready != legacyOnly, "only legacy Siri depends on the global Mac microphone")
        model.connections.chromecast.streaming = true
        c.expect(!model.macOnly && model.recording && model.selectedDevice == .siriRemote2,
                 "actual BLE recording owns meters without stealing the selection")
        model.connections.chromecast.streaming = false
        c.expect(model.macOnly == legacyOnly && !model.recording && model.audioDevice == .siriRemote2,
                 "meters return to selected Siri after BLE recording")
        c.expect(ConsoleViewModel(defaults: defaults).selectedDevice == .siriRemote2, "selection survives console recreation")
        model.selectDevice(.chromecast)
        c.expect(model.selectedStatus == .voiceOnly && !model.ready, "Chromecast cannot borrow X6 HID")
        model.connections.chromecast.hid = true
        c.expect(model.ready && model.connectionLabel.contains("Chromecast"), "Chromecast HID recovery")
        model.selectDevice(.x6)
        model.connections.x6.ble = false
        c.expect(model.selectedStatus == .buttonsOnly && !model.ready, "X6 cannot borrow Chromecast voice")
        model.connections.siriRecording = true
        c.expect(model.macOnly && model.selectedDevice == .x6, "live Siri overrides meters, not X6 selection")
        #if VR_DEV_VOICE
        model.connections.siriMixerActive = true
        c.expect(!model.macOnly && model.recording && model.audioDevice == .siriRemote2 &&
                 model.selectedDevice == .x6, "active A2540 mix overrides meters without touching the X6 selection")
        #endif
    }

    @MainActor private static func testPermissionChanges(_ c: CheckContext) {
        let suite = "vRemoter.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(false, forKey: "remoteInputEnabled")
        AppStorage.migrateDevPreferences([
            "remoteMappingEnabled.chromecast": true, "macInputEnabled": true, "remoteInputEnabled": true,
            "remoteMapping.x6.k2A": "disabled", "recordingEnabled": true, "accessibilityGranted": true
        ], to: defaults)
        c.expect(defaults.bool(forKey: "remoteMappingEnabled.chromecast") &&
                 defaults.string(forKey: "remoteMapping.x6.k2A") == "disabled", "legacy dev mapping preferences migrate")
        c.expect(!defaults.bool(forKey: "remoteInputEnabled") && defaults.bool(forKey: "macInputEnabled"),
                 "migration does not replace existing dev choices")
        c.expect(!defaults.bool(forKey: "recordingEnabled") && !defaults.bool(forKey: "accessibilityGranted"),
                 "recording and permission state never migrate")
        AppStorage.migrateDevPreferences(["inputTriggerKey": "shift"], to: defaults)
        c.expect(defaults.object(forKey: "inputTriggerKey") == nil, "dev import is one-time")

        let model = ConsoleViewModel(defaults: defaults)
        model.microphoneGranted = true
        model.connections.siriRemote = .mapped
        var changes = [InputPermissions]()
        model.onInputPermissionsChanged = { changes.append($0) }
        let axOnly = InputPermissions(accessibility: true, post: false, listen: false)
        let canSend = InputPermissions(accessibility: true, post: true, listen: false)
        let granted = InputPermissions(accessibility: true, post: true, listen: true)
        model.updateInputPermissions(axOnly)
        c.expect(model.accessibilityGranted && !model.inputPermissions.post && model.needsPermissions,
                 "AX trust does not imply permission to send shortcuts")
        model.updateInputPermissions(canSend)
        c.expect(!model.inputMonitoringGranted && model.selectedStatus == .siriRemote(.mapped),
                 "global listening and Siri HID status stay independent")
        model.updateInputPermissions(granted)
        model.updateInputPermissions(granted)
        c.expect(!model.needsPermissions && changes == [axOnly, canSend, granted],
                 "live permission refresh handles a grant once")
        model.updateInputPermissions(.unavailable)
        c.expect(model.needsPermissions && !model.accessibilityGranted && !model.inputMonitoringGranted,
                 "permission revocation is visible without stale grants")
    }

    private static func testSiriMapping(_ c: CheckContext) {
        let profile = RemoteProfiles.buttons(for: .siriRemote2)
        c.expect(profile.count == 13 && Set(profile.map(\.id)).count == 13, "Siri has 13 unique keys")
        c.expect(profile.filter(\.voiceControlled).map(\.id) == ["voice"], "only Siri is reserved")
        c.expect(SiriRemoteButton.voice.definition.defaultTarget == .doubaoVoice, "Siri targets Doubao")
        c.expect(SiriRemoteButton.power.definition.defaultTarget == .disabled, "power defaults to disabled")
        c.expect(SiriRemoteButton.playPause.definition.defaultTarget == .playPause, "play/pause default")
    }

    private static func testSiriToggle(_ c: CheckContext) {
        let h = Harness()
        h.siri(true)
        h.siri(true)
        h.advance(0.12)
        h.siri(false)
        h.doubao.emit(.active)
        h.siri(false)
        c.expect(h.triggerTapCount == 1 && h.coordinator.debugSnapshot.phase == "open", "Siri short press latches")
        c.expect(h.routeChanges == [.macOnly], "Siri uses only the Mac, even with a preferred Chromecast")
        c.expect(h.coordinator.debugSnapshot.sessionRemote == nil && h.openRequests.isEmpty, "no ATVV for Siri")
        h.siri(true)
        h.advance(0.13)
        h.siri(false)
        h.doubao.emit(.active)
        c.expect(h.triggerTapCount == 2 && h.coordinator.debugSnapshot.phase == "closing", "second Siri tap closes once")
        h.doubao.emit(.inactive)
        c.expect(h.routeChanges == [.macOnly, .inactive] && !h.coordinator.usesMacMicOnly, "Siri route released")
        h.coordinator.triggerDownObserved(isSynthetic: false)
        c.expect(h.routeChanges.last == .mixed && h.openRequests.first?.0 == .chromecast, "keyboard restores preferred remote")
    }

    private static func testSiriHoldAndCancel(_ c: CheckContext) {
        let h = Harness()
        h.siri(true)
        h.doubao.emit(.active)
        h.advance(0.7)
        h.siri(false)
        h.coordinator.cancelSiriSession()
        c.expect(h.triggerTapCount == 2 && h.openRequests.isEmpty, "Siri hold closes on release without BLE")
        h.doubao.emit(.inactive)
        h.siri(true, macEnabled: false)
        h.siri(false, macEnabled: false)
        c.expect(h.triggerTapCount == 2 && h.coordinator.debugSnapshot.phase == "closed", "muted Mac prevents Siri start")
        for held in [true, false] {
            let disconnected = Harness()
            disconnected.siri(true)
            disconnected.doubao.emit(.active)
            if !held { disconnected.siri(false) }
            disconnected.coordinator.cancelSiriSession()
            disconnected.siri(false)
            disconnected.coordinator.cancelSiriSession()
            c.expect(disconnected.triggerTapCount == 2, "disconnect closes held=\(held) Siri once")
        }
    }

    private static func testSiriIsolation(_ c: CheckContext) {
        let h = Harness()
        h.siri(true)
        h.doubao.emit(.active)
        h.coordinator.remoteAudioStarted(remote: .chromecast, reason: 0)
        h.coordinator.remoteAudioStopped(remote: .chromecast, reason: 0)
        h.coordinator.remoteDisconnected(.chromecast)
        c.expect(h.coordinator.debugSnapshot.streamingRemotes.isEmpty && h.openRequests.isEmpty, "late BLE cannot take over Siri")
        h.coordinator.triggerDownObserved(isSynthetic: false)
        h.advance(0.8)
        h.siri(false)
        c.expect(h.triggerTapCount == 1, "keyboard close ignores stale Siri release")
        h.doubao.emit(.inactive)
        h.coordinator.triggerDownObserved(isSynthetic: false)
        h.doubao.emit(.active)
        h.coordinator.cancelSiriSession()
        c.expect(h.coordinator.debugSnapshot.phase == "open" && h.triggerTapCount == 1, "Siri loss leaves keyboard session open")
        h.siri(true)
        h.siri(false)
        c.expect(h.triggerTapCount == 2 && h.coordinator.debugSnapshot.phase == "closing", "Siri can stop a keyboard session")
    }

    private static func testSiriCloseVerification(_ c: CheckContext) {
        let existing = Harness(initialState: .active)
        existing.siri(true)
        existing.siri(false)
        c.expect(existing.triggerTapCount == 1 && existing.openRequests.isEmpty &&
                 existing.coordinator.debugSnapshot.phase == "closing",
                 "Siri stops an existing recording before the first CoreAudio notification")
        existing.doubao.emit(.inactive)

        let h = Harness()
        h.siri(true)
        h.doubao.emit(.active)
        h.siri(false)
        h.coordinator.cancelSiriSession()
        c.expect(h.routeChanges.last == .inactive, "Siri disconnect stops the audio route immediately")
        // Doubao fails to acknowledge the close. Never open another microphone.
        RunLoop.current.run(until: Date().addingTimeInterval(1.35))
        c.expect(h.routeChanges.last == .inactive && h.coordinator.debugSnapshot.phase == "closed" &&
                 h.openRequests.isEmpty && h.triggerTapCount == 2,
                 "stale active snapshot cannot restart a disconnected Siri session or BLE")
    }

    private static func testActiveBeforeRelease(_ c: CheckContext) {
        let h = Harness()
        h.beginChromecastPress()
        h.doubao.emit(.active)
        c.expect(h.openRequests.isEmpty, "active-before-release waits for physical STOP")
        h.advance(0.18)
        h.endChromecastPress()
        c.expect(h.triggerTapCount == 1, "first short tap sends one trigger")
        c.expect(h.openRequests.count == 1, "physical STOP immediately requests persistent stream")
        c.expect(h.openRequests.first?.0 == .chromecast, "recovery targets Chromecast")
        c.expect(h.openRequests.first?.1 == true, "recovery bypasses transport debounce")
        c.expect(h.coordinator.debugSnapshot.phase == "open", "active-before-release remains open")
    }

    private static func testStopBeforeActive(_ c: CheckContext) {
        let h = Harness()
        h.beginChromecastPress()
        h.advance(0.12)
        h.endChromecastPress()
        c.expect(h.openRequests.count == 1, "stop-before-active also opens without fixed delay")
        h.doubao.emit(.active)
        c.expect(h.openRequests.count == 1, "active confirmation does not duplicate MIC_OPEN")
        c.expect(h.coordinator.debugSnapshot.phase == "open", "late active completes opening")
    }

    private static func testSecondTapCloses(_ c: CheckContext) {
        let h = Harness()
        h.beginChromecastPress()
        h.advance(0.15)
        h.endChromecastPress()
        h.doubao.emit(.active)
        h.coordinator.remoteAudioStarted(remote: .chromecast, reason: 0x00)
        h.beginChromecastPress()
        h.advance(0.16)
        h.endChromecastPress()
        c.expect(h.triggerTapCount == 2, "second short tap sends exactly one close trigger")
        c.expect(h.openRequests.count == 1, "second tap never reopens microphone")
        c.expect(h.coordinator.debugSnapshot.phase == "closing", "second tap enters closing")
    }

    private static func testLongPressCloses(_ c: CheckContext) {
        let h = Harness()
        h.beginChromecastPress()
        h.doubao.emit(.active)
        h.advance(0.70)
        h.endChromecastPress()
        c.expect(h.triggerTapCount == 2, "long release sends one close trigger")
        c.expect(h.openRequests.isEmpty, "long release never requests persistent reopen")
        c.expect(h.coordinator.debugSnapshot.phase == "closing", "long release enters closing")
    }

    private static func testKeyboardOpenRemoteClose(_ c: CheckContext) {
        let h = Harness()
        h.coordinator.triggerDownObserved(isSynthetic: false)
        h.coordinator.triggerUpObserved(isSynthetic: false)
        c.expect(h.triggerTapCount == 0, "physical keyboard open is not replayed")
        c.expect(h.openRequests.first?.0 == .chromecast, "keyboard open selects preferred remote")
        h.doubao.emit(.active)
        h.coordinator.remoteAudioStarted(remote: .chromecast, reason: 0x00)
        h.beginChromecastPress()
        h.advance(0.14)
        h.endChromecastPress()
        c.expect(h.triggerTapCount == 1, "remote can close keyboard-opened session")
        c.expect(h.coordinator.debugSnapshot.phase == "closing", "cross-close enters closing")
    }

    private static func testRemoteOpenKeyboardClose(_ c: CheckContext) {
        let h = Harness()
        h.beginChromecastPress()
        h.advance(0.16)
        h.endChromecastPress()
        h.doubao.emit(.active)
        h.coordinator.remoteAudioStarted(remote: .chromecast, reason: 0x00)
        h.coordinator.triggerDownObserved(isSynthetic: false)
        h.coordinator.triggerUpObserved(isSynthetic: false)
        h.doubao.emit(.active)
        RunLoop.current.run(until: Date().addingTimeInterval(0.22))
        c.expect(h.triggerTapCount == 1, "keyboard close does not synthesize another trigger")
        c.expect(h.openRequests.count == 1, "stale active cannot reopen transport")
        c.expect(h.coordinator.debugSnapshot.phase == "closing", "stale active keeps closing phase")
        h.doubao.emit(.inactive)
        c.expect(h.coordinator.debugSnapshot.phase == "closed", "inactive completes keyboard close")
    }

    private static func testIndependentRemoteStops(_ c: CheckContext) {
        let h = Harness()
        h.coordinator.remoteAudioStarted(remote: .x6, reason: 0x00)
        h.coordinator.remoteAudioStarted(
            remote: .chromecast,
            reason: 0x03,
            supportsPhysicalHoldGesture: true
        )
        c.expect(h.triggerTapCount == 1, "second remote start does not toggle Doubao twice")
        c.expect(
            h.coordinator.debugSnapshot.streamingRemotes == Set([.x6, .chromecast]),
            "both remote transports are tracked independently"
        )
        h.coordinator.remoteAudioStopped(remote: .x6, reason: 0x00)
        c.expect(
            h.coordinator.debugSnapshot.streamingRemotes == Set([.chromecast]),
            "one remote STOP does not erase the other"
        )
    }

    private static func testX6ReasonZeroOpens(_ c: CheckContext) {
        let h = Harness()
        h.coordinator.remoteAudioStarted(remote: .x6, reason: 0x00)
        c.expect(h.triggerTapCount == 1, "X6 physical reason-0 sends one open trigger")
        c.expect(h.coordinator.debugSnapshot.phase == "opening", "X6 reason-0 begins opening")
        c.expect(
            h.coordinator.debugSnapshot.streamingRemotes == Set([.x6]),
            "X6 reason-0 keeps its physical stream"
        )
    }

    private static func testChromecastReasonZeroWhileClosedIsIgnored(
        _ c: CheckContext
    ) {
        let h = Harness()
        h.coordinator.remoteAudioStarted(remote: .chromecast, reason: 0x00)
        c.expect(h.triggerTapCount == 0, "stale Chromecast reason-0 sends no trigger")
        c.expect(h.coordinator.debugSnapshot.phase == "closed", "stale Chromecast reason-0 stays closed")
        c.expect(
            h.coordinator.debugSnapshot.streamingRemotes.isEmpty,
            "stale Chromecast reason-0 is closed locally"
        )
    }

    private static func testDebouncedRetry(_ c: CheckContext) {
        let h = Harness()
        h.openResults = [.retryAfter(0.02), .sent]
        h.beginChromecastPress()
        h.advance(0.13)
        h.endChromecastPress()
        c.expect(h.coordinator.debugSnapshot.openRequestedRemote == nil, "debounced request is not marked sent")
        RunLoop.current.run(until: Date().addingTimeInterval(0.08))
        c.expect(h.openRequests.count == 2, "debounced open receives a bounded retry")
        c.expect(
            h.coordinator.debugSnapshot.openRequestedRemote == .chromecast,
            "only the sent retry becomes pending"
        )
    }
}
#endif
