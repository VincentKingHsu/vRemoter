#if DEBUG
import CoreAudio
import CoreGraphics
import Foundation

enum VoiceSessionSelfTest {
    private final class FakeDoubaoState: DoubaoAudioStateProviding {
        var onSnapshotChanged: ((DoubaoAudioStateMonitor.Snapshot) -> Void)?
        private(set) var snapshot: DoubaoAudioStateMonitor.Snapshot
        var activeHostTitle: String? { "豆包输入法" }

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
        var triggerEvents = [String]()
        // Mutable so a test can emulate an automatic host adoption that
        // rewrites the user defaults in the middle of a live session.
        var triggerKey: InputTriggerKey = .option
        var triggerStyle: VoiceTriggerStyle
        var routeChanges = [Bool]()
        var openRequests = [(VoiceRemoteID, Bool)]()
        var closeRequestCount = 0
        var openResults = [RemoteMicrophoneOpenResult]()
        var preferredRemote: VoiceRemoteID? = .chromecast
        var sessionWillOpenCount = 0

        init(
            initialState: DoubaoAudioStateMonitor.State = .inactive,
            compatibility: Bool = false,
            style: VoiceTriggerStyle = .tapToggle
        ) {
            doubao = FakeDoubaoState(state: initialState)
            triggerStyle = style
            var routeSink: ((Bool) -> Void)?
            var triggerSink: ((String) -> Void)?
            var keyProvider: (() -> InputTriggerKey)?
            var styleProvider: (() -> VoiceTriggerStyle)?
            var nowSink: (() -> Date)?
            coordinator = X6SessionCoordinator(
                doubaoState: doubao,
                setRemoteRouteActive: { routeSink?($0) },
                triggerTap: { triggerSink?("tap:\($0.rawValue)") },
                triggerDown: { triggerSink?("down:\($0.rawValue)") },
                triggerUp: { triggerSink?("up:\($0.rawValue)") },
                triggerKey: { keyProvider?() ?? .option },
                triggerStyle: { styleProvider?() ?? .tapToggle },
                compatibility: { compatibility },
                now: { nowSink?() ?? Date(timeIntervalSince1970: 0) }
            )
            routeSink = { [weak self] active in
                self?.routeChanges.append(active)
            }
            triggerSink = { [weak self] event in self?.record(event) }
            keyProvider = { [weak self] in self?.triggerKey ?? .option }
            styleProvider = { [weak self] in self?.triggerStyle ?? .tapToggle }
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
            coordinator.onSessionWillOpen = { [weak self] in
                self?.sessionWillOpenCount += 1
            }
            coordinator.start()
        }

        func advance(_ seconds: TimeInterval) {
            clock = clock.addingTimeInterval(seconds)
        }

        private func record(_ event: String) {
            triggerEvents.append(event)
            if event.hasPrefix("tap:") { triggerTapCount += 1 }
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
        testCompatOpenSurvivesVerification(checks)
        testCompatKeyboardPushToTalk(checks)
        testCompatComboCancelsOpening(checks)
        testDisconnectClosesSession(checks)
        testDisconnectKeepsSessionWithReplacement(checks)
        testAutomaticHostAdoption(checks)
        testSessionOpenHookFiresOnce(checks)
        testSessionLocksPushToTalkAgainstGlobalChange(checks)
        testSessionLocksTapToggleAgainstGlobalChange(checks)
        testRemoteStopUsesLockedPushToTalkStyle(checks)
        testManualTriggerPolicy(checks)
        testMonitorSyncAndHostSwitchCacheReset(checks)
        testSuppressorPreservesHeldKeyAcrossTriggerChange(checks)
        emit("[SELF-TEST] completed failures=\(checks.failures)")
        return checks.failures == 0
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

    private static func testCompatOpenSurvivesVerification(_ c: CheckContext) {
        let h = Harness(compatibility: true)
        h.beginChromecastPress()
        h.advance(0.15)
        h.endChromecastPress()
        c.expect(
            h.coordinator.debugSnapshot.phase == "opening",
            "compat tap begins opening"
        )
        RunLoop.current.run(until: Date().addingTimeInterval(1.35))
        c.expect(
            h.coordinator.debugSnapshot.phase == "open",
            "compat session survives the 1s capture verification"
        )
        h.doubao.emit(.inactive)
        c.expect(
            h.coordinator.debugSnapshot.phase == "open",
            "compat idle snapshot never closes a live session"
        )
        h.doubao.emit(.unavailable)
        c.expect(
            h.coordinator.debugSnapshot.phase == "closed",
            "compat unavailable snapshot closes the session"
        )
    }

    private static func testCompatKeyboardPushToTalk(_ c: CheckContext) {
        let h = Harness(compatibility: true, style: .pushToTalk)
        h.coordinator.triggerDownObserved(isSynthetic: false)
        c.expect(h.openRequests.count == 1, "compat keyboard push opens transport")
        h.coordinator.triggerUpObserved(isSynthetic: false)
        c.expect(
            h.triggerTapCount == 0,
            "compat push-to-talk release synthesizes no extra trigger"
        )
        c.expect(
            h.coordinator.debugSnapshot.phase == "closing",
            "compat push-to-talk release closes the session"
        )
        RunLoop.current.run(until: Date().addingTimeInterval(1.5))
        c.expect(
            h.coordinator.debugSnapshot.phase == "closed",
            "compat close verification finishes"
        )
    }
    private static func testCompatComboCancelsOpening(_ c: CheckContext) {
        let h = Harness(compatibility: true)
        h.coordinator.triggerDownObserved(isSynthetic: false)
        c.expect(
            h.coordinator.debugSnapshot.phase == "opening",
            "compat keyboard DOWN begins opening"
        )
        c.expect(h.routeChanges.last == true, "keyboard DOWN activates remote route")
        h.coordinator.triggerComboObserved()
        c.expect(
            h.coordinator.debugSnapshot.phase == "closed",
            "combo shortcut cancels the optimistic opening"
        )
        c.expect(
            h.routeChanges.last == false,
            "combo shortcut deactivates the remote route"
        )
        c.expect(
            h.triggerTapCount == 0,
            "combo shortcut synthesizes no extra trigger"
        )
        h.beginChromecastPress()
        h.advance(0.15)
        h.endChromecastPress()
        h.coordinator.remoteAudioStarted(remote: .chromecast, reason: 0x00)
        c.expect(
            h.coordinator.debugSnapshot.phase == "opening",
            "an ordinary gesture still opens after a cancelled combo"
        )
    }

    private static func testDisconnectClosesSession(_ c: CheckContext) {
        let h = Harness(compatibility: true)
        h.beginChromecastPress()
        h.advance(0.15)
        h.endChromecastPress()
        h.coordinator.remoteAudioStarted(remote: .chromecast, reason: 0x00)
        c.expect(
            h.coordinator.debugSnapshot.phase == "opening",
            "session is active before disconnect"
        )
        h.coordinator.remoteDisconnected(.chromecast)
        c.expect(
            h.coordinator.debugSnapshot.phase == "closing",
            "disconnect without a replacement begins closing"
        )
        c.expect(
            h.triggerTapCount == 2,
            "disconnect sends exactly one close trigger"
        )
        RunLoop.current.run(until: Date().addingTimeInterval(1.4))
        c.expect(
            h.coordinator.debugSnapshot.phase == "closed",
            "disconnect close verification finishes"
        )
        c.expect(
            h.routeChanges.last == false,
            "disconnect shuts down the remote route"
        )
    }

    private static func testDisconnectKeepsSessionWithReplacement(
        _ c: CheckContext
    ) {
        let h = Harness(compatibility: true)
        h.beginChromecastPress()
        h.advance(0.15)
        h.endChromecastPress()
        h.coordinator.remoteAudioStarted(remote: .chromecast, reason: 0x00)
        h.preferredRemote = .x6
        h.coordinator.remoteDisconnected(.chromecast)
        c.expect(
            h.coordinator.debugSnapshot.phase == "opening",
            "disconnect with a replacement keeps the session"
        )
        c.expect(
            h.openRequests.last?.0 == .x6,
            "replacement remote receives the open request"
        )
        c.expect(
            h.triggerTapCount == 1,
            "replacement does not synthesize another toggle"
        )
    }

    private static func testAutomaticHostAdoption(_ c: CheckContext) {
        let weType = VoiceInputHost.weType.bundleIDs.first!
        let doubao = VoiceInputHost.doubao.bundleIDs.first!

        c.expect(
            VoiceInputHost.automaticAdoption(
                configured: .automatic,
                detectedBundleID: weType,
                inputSourceBundleID: weType,
                lastAdoptedBundleID: nil
            ) == .weType,
            "automatic adopts WeChat Input Method when it is the input source"
        )
        c.expect(
            VoiceInputHost.automaticAdoption(
                configured: .automatic,
                detectedBundleID: weType,
                inputSourceBundleID: weType,
                lastAdoptedBundleID: weType
            ) == nil,
            "automatic does not re-adopt the same input method"
        )
        c.expect(
            VoiceInputHost.automaticAdoption(
                configured: .automatic,
                detectedBundleID: doubao,
                inputSourceBundleID: "com.apple.keyboardlayout.all",
                lastAdoptedBundleID: nil
            ) == nil,
            "plain keyboard layouts do not change the automatic host"
        )
        c.expect(
            VoiceInputHost.automaticAdoption(
                configured: .weType,
                detectedBundleID: weType,
                inputSourceBundleID: weType,
                lastAdoptedBundleID: nil
            ) == nil,
            "an explicit host selection is never overridden"
        )
        c.expect(
            VoiceInputDefaults.triggerKey(for: .weType) == .function
                && VoiceInputDefaults.triggerStyle(for: .weType) == .pushToTalk
                && VoiceInputDefaults.triggerKey(for: .doubao) == .option
                && VoiceInputDefaults.triggerStyle(for: .doubao) == .tapToggle,
            "adopted hosts carry the matching trigger defaults"
        )
    }

    private static func testSessionOpenHookFiresOnce(_ c: CheckContext) {
        let h = Harness()
        h.beginChromecastPress()
        c.expect(
            h.sessionWillOpenCount == 1,
            "session-open hook resolves the trigger exactly once"
        )
        h.endChromecastPress()
        c.expect(
            h.sessionWillOpenCount == 1,
            "session-open hook is not re-read when the session closes"
        )
    }

    /// Emulates the compatibility poller adopting a different host while a
    /// push-to-talk session is live: the closing edge must still be Fn UP.
    private static func testSessionLocksPushToTalkAgainstGlobalChange(
        _ c: CheckContext
    ) {
        let h = Harness(compatibility: true, style: .pushToTalk)
        h.triggerKey = .function
        h.beginChromecastPress()
        c.expect(
            h.triggerEvents == ["down:function"],
            "push-to-talk session opens with the locked Fn key"
        )

        h.triggerStyle = .tapToggle
        h.triggerKey = .option
        h.advance(0.70)
        h.endChromecastPress()
        c.expect(
            h.triggerEvents == ["down:function", "up:function"],
            "global style change mid-session still sends Fn UP, not a tap"
        )
        c.expect(
            h.triggerTapCount == 0,
            "no tap is emitted after a mid-session style change"
        )
    }

    /// Reverse direction: a tap-toggle session must not turn into a held Fn
    /// key when the global trigger switches to push-to-talk mid-session.
    private static func testSessionLocksTapToggleAgainstGlobalChange(
        _ c: CheckContext
    ) {
        let h = Harness(compatibility: true, style: .tapToggle)
        h.beginChromecastPress()
        c.expect(
            h.triggerEvents == ["tap:option"],
            "tap-toggle session opens with the locked Option key"
        )

        h.triggerStyle = .pushToTalk
        h.triggerKey = .function
        h.advance(0.70)
        h.endChromecastPress()
        c.expect(
            h.triggerEvents == ["tap:option", "tap:option"],
            "global style change mid-session still sends a paired Option tap"
        )
        c.expect(
            h.triggerTapCount == 2,
            "tap-toggle close sends exactly one additional tap"
        )
    }

    /// A remote AUDIO_STOP that is not a physical key release also has to use
    /// the locked style; otherwise the synthetic DOWN stays held forever.
    private static func testRemoteStopUsesLockedPushToTalkStyle(
        _ c: CheckContext
    ) {
        let h = Harness(compatibility: true, style: .pushToTalk)
        h.triggerKey = .function
        h.beginChromecastPress()
        h.triggerStyle = .tapToggle
        h.triggerKey = .option
        h.coordinator.remoteAudioStopped(remote: .chromecast, reason: 0x00)

        c.expect(
            h.triggerEvents == ["down:function", "up:function"],
            "remote STOP closes with the locked push-to-talk UP"
        )
        c.expect(
            h.coordinator.debugSnapshot.phase == "closing",
            "locked push-to-talk release enters closing"
        )

        h.doubao.emit(.unavailable)
        h.beginChromecastPress()
        c.expect(
            h.triggerEvents == ["down:function", "up:function", "tap:option"],
            "a new session uses the new global configuration after close"
        )
    }

    private static func testManualTriggerPolicy(_ c: CheckContext) {
        c.expect(
            !VoiceInputHost.automatic.allowsManualTriggerConfiguration,
            "automatic mode disallows manual trigger configuration"
        )
        c.expect(
            VoiceInputHost.doubao.allowsManualTriggerConfiguration
                && VoiceInputHost.weType.allowsManualTriggerConfiguration,
            "explicit host selections allow manual trigger configuration"
        )
    }

    private static func testMonitorSyncAndHostSwitchCacheReset(
        _ c: CheckContext
    ) {
        let doubao = VoiceInputHost.doubao.bundleIDs.first!
        var configuredHost: VoiceInputHost = .automatic
        var inputSource: String? = doubao
        var adoptedHosts = [VoiceInputHost]()

        let monitor = DoubaoAudioStateMonitor(
            configuredHost: { configuredHost },
            currentInputSource: { inputSource },
            isBundleRunning: { $0 == doubao }
        )
        monitor.onAutomaticHostAdopted = { adoptedHosts.append($0) }

        monitor.syncTriggerToCurrentInputSource()
        c.expect(
            adoptedHosts == [.doubao],
            "initial automatic sync adopts active Doubao host"
        )

        monitor.syncTriggerToCurrentInputSource()
        c.expect(
            adoptedHosts == [.doubao],
            "repeated sync without input-source change does not re-emit"
        )

        configuredHost = .weType
        monitor.handleVoiceInputHostChanged()
        configuredHost = .automatic
        monitor.handleVoiceInputHostChanged()
        c.expect(
            adoptedHosts == [.doubao, .doubao],
            "returning to automatic clears adoption cache and re-adopts Doubao"
        )

        inputSource = "com.apple.keyboardlayout.all"
        monitor.syncTriggerToCurrentInputSource()
        c.expect(
            adoptedHosts == [.doubao, .doubao],
            "plain keyboard layout does not trigger automatic host adoption"
        )
    }

    private static func testSuppressorPreservesHeldKeyAcrossTriggerChange(
        _ c: CheckContext
    ) {
        let savedKey = AppStorage.inputTriggerKey
        defer { AppStorage.inputTriggerKey = savedKey }

        AppStorage.inputTriggerKey = .option
        let suppressor = X6SearchSuppressor()
        var downCount = 0
        var upCount = 0
        suppressor.onTriggerDownObserved = { _ in downCount += 1 }
        suppressor.onTriggerUpObserved = { _ in upCount += 1 }

        if let downEvent = CGEvent(
            keyboardEventSource: nil,
            virtualKey: InputTriggerKey.option.primaryKeyCode,
            keyDown: true
        ) {
            downEvent.flags = .maskAlternate
            suppressor.observeTriggerEvent(
                type: .flagsChanged,
                event: downEvent,
                isSynthetic: false
            )
        }
        c.expect(
            downCount == 1,
            "physical Option press notifies trigger DOWN"
        )

        AppStorage.inputTriggerKey = .function
        suppressor.triggerConfigurationDidChange()

        if let upEvent = CGEvent(
            keyboardEventSource: nil,
            virtualKey: InputTriggerKey.option.primaryKeyCode,
            keyDown: false
        ) {
            upEvent.flags = []
            suppressor.observeTriggerEvent(
                type: .flagsChanged,
                event: upEvent,
                isSynthetic: false
            )
        }
        c.expect(
            upCount == 1,
            "releasing Option after mid-hold switch to Fn still notifies trigger UP"
        )
    }
}
#endif
