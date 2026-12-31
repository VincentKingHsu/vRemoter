import Foundation

enum VoiceRemoteID: String, CaseIterable {
    case x6
    case chromecast
}

enum RemoteMicrophoneOpenResult: Equatable {
    case sent
    case alreadyStreaming
    case retryAfter(TimeInterval)
    case unavailable
    case failed(String)
}

protocol DoubaoAudioStateProviding: AnyObject {
    var onSnapshotChanged: ((DoubaoAudioStateMonitor.Snapshot) -> Void)? {
        get set
    }

    func start()
    func stop()
    func snapshotNow() -> DoubaoAudioStateMonitor.Snapshot
}

extension DoubaoAudioStateMonitor: DoubaoAudioStateProviding {}

/// Coordinates the input-method toggle, supported remote gestures, and each
/// remote's independent ATVV transport.
///
/// A transport START/STOP is never itself a keyboard toggle. A physical
/// keyboard trigger already reaches Doubao. A remote gesture synthesizes
/// exactly one trigger only when it changes the intended recognition state.
final class X6SessionCoordinator {
    private enum Phase: String {
        case closed
        case opening
        case open
        case closing
    }

    private enum Owner: String {
        case none
        case remote
        case keyboard
        case siriRemote
    }

    private struct PhysicalVoiceGesture {
        let beganAt: Date
        let recognitionWasOpen: Bool
        let generation: UInt64
    }

    struct DebugSnapshot: Equatable {
        let phase: String
        let generation: UInt64
        let sessionRemote: VoiceRemoteID?
        let streamingRemotes: Set<VoiceRemoteID>
        let openRequestedRemote: VoiceRemoteID?
    }

    private static let remoteHoldThreshold: TimeInterval = 0.55
    private static let openConfirmationTimeout: TimeInterval = 1.0
    private static let closeVerificationTimeout: TimeInterval = 1.2
    private static let maximumOpenAttempts = 3

    private let doubaoState: any DoubaoAudioStateProviding
    private let setRoute: (AudioPipe.Route) -> Void
    private let triggerTap: () -> Void
    private let now: () -> Date

    private var phase: Phase = .closed
    private var owner: Owner = .none
    private var generation: UInt64 = 0
    private var route = AudioPipe.Route.inactive
    private var siriGesture: PhysicalVoiceGesture?
    var usesMacMicOnly: Bool { owner == .siriRemote }
    #if VR_DEV_VOICE
    // A Fn hold started by the A2540 microphone must not be adopted as a
    // keyboard recording and open the preferred X6/Chromecast transport.
    private(set) var a2540Claimed = false
    private var waitingForIMEStop = false
    private var directMixReserved = false
    private var a2540Busy: Bool { a2540Claimed || waitingForIMEStop || directMixReserved }

    // Continuous Skydive input owns the virtual output even between holds.
    // A Doubao snapshot cannot silently route BLE audio to that receiver.
    func reserveDirectMix() -> Bool {
        guard !a2540Busy, claimA2540(direct: true) else { return false }
        directMixReserved = true
        a2540Claimed = false
        return true
    }

    func endDirectMix() {
        guard directMixReserved else { return }
        directMixReserved = false
        waitingForIMEStop = doubaoState.snapshotNow().isRecording
    }

    func claimA2540(direct: Bool = false) -> Bool {
        guard !a2540Claimed, !waitingForIMEStop, direct || !directMixReserved,
              phase == .closed, route == .inactive,
              siriGesture == nil, streamingRemotes.isEmpty, openRequestedRemote == nil,
              physicalVoiceGestures.isEmpty else { return false }
        let snapshot = doubaoState.snapshotNow()
        guard direct ? !snapshot.isRecording : snapshot.state == .inactive else { return false }
        a2540Claimed = true
        return true
    }

    func releaseA2540() {
        guard a2540Claimed else { return }
        a2540Claimed = false
        waitingForIMEStop = doubaoState.snapshotNow().isRecording
    }
    #endif
    private var sessionRemote: VoiceRemoteID?
    private var streamingRemotes = Set<VoiceRemoteID>()
    private var openRequestedRemote: VoiceRemoteID?
    private var physicalVoiceGestures = [VoiceRemoteID: PhysicalVoiceGesture]()

    private var routeCloseWorkItem: DispatchWorkItem?
    private var startVerificationWorkItem: DispatchWorkItem?
    private var closeVerificationWorkItem: DispatchWorkItem?
    private var openRetryWorkItem: DispatchWorkItem?
    private var openConfirmationWorkItem: DispatchWorkItem?

    var preferredRemoteProvider: (() -> VoiceRemoteID?)?
    var onMicrophoneOpenRequested:
        ((VoiceRemoteID, Bool) -> RemoteMicrophoneOpenResult)?
    var onMicrophoneCloseRequested: (() -> Void)?
    var onStateChanged: ((String) -> Void)?

    init(
        doubaoState: any DoubaoAudioStateProviding,
        setRoute: @escaping (AudioPipe.Route) -> Void = {
            AudioPipe.shared.setRoute($0)
        },
        triggerTap: @escaping () -> Void = { Key.triggerTap() },
        now: @escaping () -> Date = Date.init
    ) {
        self.doubaoState = doubaoState
        self.setRoute = setRoute
        self.triggerTap = triggerTap
        self.now = now
    }

    var debugSnapshot: DebugSnapshot {
        DebugSnapshot(
            phase: phase.rawValue,
            generation: generation,
            sessionRemote: sessionRemote,
            streamingRemotes: streamingRemotes,
            openRequestedRemote: openRequestedRemote
        )
    }

    func start() {
        doubaoState.onSnapshotChanged = { [weak self] snapshot in
            self?.handleDoubaoSnapshot(snapshot)
        }
        doubaoState.start()
    }

    // MARK: - ATVV transport

    func remoteAudioStarted(
        remote: VoiceRemoteID,
        reason: UInt8,
        supportsPhysicalHoldGesture: Bool = false
    ) {
        #if VR_DEV_VOICE
        if a2540Busy { return }
        #endif
        guard !usesMacMicOnly else {
            // An old MIC_OPEN acknowledgement must not take over Siri audio.
            closeAllRemoteTransports()
            return
        }
        let snapshot = doubaoState.snapshotNow()
        let inserted = streamingRemotes.insert(remote).inserted
        if openRequestedRemote == remote {
            openRequestedRemote = nil
            openConfirmationWorkItem?.cancel()
            openConfirmationWorkItem = nil
        }

        if phase == .closing {
            print(
                "[VOICE-SESSION] late AUDIO_START while closing " +
                "remote=\(remote.rawValue) reason=" +
                String(format: "0x%02x", reason)
            )
            closeAllRemoteTransports()
            return
        }

        if supportsPhysicalHoldGesture, reason == 0x03 {
            let recognitionWasOpen = phase == .open || snapshot.isRecording
            if physicalVoiceGestures[remote] == nil {
                physicalVoiceGestures[remote] = PhysicalVoiceGesture(
                    beganAt: now(),
                    recognitionWasOpen: recognitionWasOpen,
                    generation: generation
                )
            }
            print(
                "[VOICE-SESSION] physical ATVV DOWN " +
                "remote=\(remote.rawValue) " +
                "recognitionWasOpen=\(recognitionWasOpen)"
            )

            if recognitionWasOpen {
                sessionRemote = remote
                activateRemoteRoute()
                publish("遥控器按住录音中")
                return
            }
        }

        if !inserted {
            print(
                "[VOICE-SESSION] duplicate AUDIO_START ignored " +
                "remote=\(remote.rawValue) reason=" +
                String(format: "0x%02x", reason)
            )
            return
        }

        activateRemoteRoute()
        print(
            "[VOICE-SESSION] AUDIO_START remote=\(remote.rawValue) reason=" +
            String(format: "0x%02x", reason) +
            " phase=\(phase.rawValue) owner=\(owner.rawValue) " +
            "doubaoBefore=\(snapshot.state.rawValue) " +
            "device=\(snapshot.deviceSummary)"
        )

        switch phase {
        case .opening, .open:
            publish("豆包录音中 · 遥控器已接入")

        case .closed:
            // Chromecast reserves reason 0x03 for a physical voice press, so
            // a reason-0 stream while closed can only be a stale response to
            // an earlier host request. X6 is different: its verified physical
            // first press itself arrives as reason 0x00 and must remain a
            // valid open gesture.
            guard remote != .chromecast || reason != 0x00 else {
                print(
                    "[VOICE-SESSION] stale host AUDIO_START ignored " +
                    "remote=\(remote.rawValue)"
                )
                closeAllRemoteTransports()
                return
            }
            beginOpening(
                owner: .remote,
                remote: remote,
                sendTrigger: true,
                requestTransportImmediately: false
            )
            // beginOpening advances the session generation. Keep the
            // in-flight physical gesture attached to that new session so its
            // matching AUDIO_STOP can complete the tap/hold decision.
            if supportsPhysicalHoldGesture,
               reason == 0x03,
               let gesture = physicalVoiceGestures[remote]
            {
                physicalVoiceGestures[remote] = PhysicalVoiceGesture(
                    beganAt: gesture.beganAt,
                    recognitionWasOpen: gesture.recognitionWasOpen,
                    generation: generation
                )
            }

        case .closing:
            break
        }
    }

    func remoteAudioStopped(remote: VoiceRemoteID, reason: UInt8) {
        #if VR_DEV_VOICE
        if a2540Busy { return }
        #endif
        streamingRemotes.remove(remote)
        if openRequestedRemote == remote {
            openRequestedRemote = nil
            openConfirmationWorkItem?.cancel()
            openConfirmationWorkItem = nil
        }

        if reason == 0x02,
           let gesture = physicalVoiceGestures.removeValue(forKey: remote)
        {
            let duration = now().timeIntervalSince(gesture.beganAt)
            let wasHold = duration >= Self.remoteHoldThreshold
            print(
                String(
                    format:
                        "[VOICE-SESSION] physical ATVV UP remote=%@ " +
                        "duration=%.3fs kind=%@ recognitionWasOpen=%@",
                    remote.rawValue,
                    duration,
                    wasHold ? "HOLD" : "TAP",
                    gesture.recognitionWasOpen ? "true" : "false"
                )
            )

            guard gesture.generation == generation else {
                print(
                    "[VOICE-SESSION] stale physical release ignored " +
                    "remote=\(remote.rawValue)"
                )
                return
            }

            if wasHold || gesture.recognitionWasOpen {
                closeRecognitionFromRemote(
                    reason: wasHold
                        ? "ATVV HOLD release"
                        : "ATVV TAP toggle"
                )
                return
            }

            // First Chromecast short tap: the physical stream ends at button
            // release. Immediately request a persistent stream from that same
            // remote. BLEBridge has already marked its local stream idle
            // before invoking this callback, so no fixed delay is necessary.
            guard phase == .opening || phase == .open else { return }
            sessionRemote = remote
            requestRemoteTransportOpen(
                remote,
                bypassDebounce: true,
                attempt: 1
            )
            publish("豆包录音中 · 遥控器持续收音")
            return
        }

        print(
            "[VOICE-SESSION] AUDIO_STOP remote=\(remote.rawValue) reason=" +
            String(format: "0x%02x", reason) +
            " phase=\(phase.rawValue)"
        )

        // Do not automatically reopen a generic transport STOP. X6 may emit
        // it immediately before its HID toggle-off edge. Only the proven
        // Chromecast physical-tap path above performs an immediate recovery.
        if phase == .open || phase == .opening {
            publish("豆包仍开启 · 遥控器音频已停止")
        } else if streamingRemotes.isEmpty {
            scheduleRouteClose(after: 0.08)
        }
    }

    func remoteDisconnected(_ remote: VoiceRemoteID) {
        streamingRemotes.remove(remote)
        physicalVoiceGestures.removeValue(forKey: remote)
        if openRequestedRemote == remote {
            openRequestedRemote = nil
            openRetryWorkItem?.cancel()
            openRetryWorkItem = nil
            openConfirmationWorkItem?.cancel()
            openConfirmationWorkItem = nil
        }

        guard sessionRemote == remote else { return }
        sessionRemote = preferredRemoteProvider?()
        guard phase == .opening || phase == .open,
              let replacement = sessionRemote
        else { return }
        requestRemoteTransportOpen(
            replacement,
            bypassDebounce: false,
            attempt: 1
        )
    }

    func remoteMicrophoneOpenFailed(remote: VoiceRemoteID, code: UInt16) {
        guard openRequestedRemote == remote,
              phase == .opening || phase == .open
        else { return }
        openRequestedRemote = nil
        openConfirmationWorkItem?.cancel()
        openConfirmationWorkItem = nil
        print(
            "[VOICE-SESSION] MIC_OPEN failed remote=\(remote.rawValue) " +
            String(format: "code=0x%04x", code)
        )
        scheduleOpenRetry(remote: remote, after: 0.20, attempt: 2)
    }

    // MARK: - X6 HID completion

    func remoteHIDShortPress() {
        closeRecognitionFromRemote(reason: "HID SHORT")
    }

    func remoteHIDLongPressEnded() {
        closeRecognitionFromRemote(reason: "HID LONG release")
    }

    // MARK: - Siri Remote (HID trigger, no ATVV transport)

    func siriButtonChanged(isDown: Bool, macInputEnabled: Bool) {
        #if VR_DEV_VOICE
        if a2540Busy { return }
        #endif
        if isDown {
            guard siriGesture == nil, phase != .closing else { return }
            // The synchronous snapshot can lead the CoreAudio notification.
            // A tap on an already recording session should stop it without
            // requesting a preferred ATVV transport in the meantime.
            if phase == .closed, doubaoState.snapshotNow().isRecording {
                phase = .open
                owner = .keyboard
            }
            let wasOpen = phase != .closed
            if !wasOpen {
                guard macInputEnabled else {
                    print("[SIRI-HID] Mac input is muted, skipping voice start")
                    return
                }
                beginOpeningWithoutRemote(owner: .siriRemote)
            }
            siriGesture = PhysicalVoiceGesture(
                beganAt: now(), recognitionWasOpen: wasOpen, generation: generation
            )
            return
        }

        guard let gesture = siriGesture else { return }
        siriGesture = nil
        guard gesture.generation == generation,
              gesture.recognitionWasOpen || now().timeIntervalSince(gesture.beganAt) >= Self.remoteHoldThreshold
        else { return }
        closeRecognitionFromRemote(reason: "Siri release")
    }

    func cancelSiriSession() {
        siriGesture = nil
        guard usesMacMicOnly else { return }
        closeRecognitionFromRemote(reason: "Siri cancelled")
        routeCloseWorkItem?.cancel()
        routeCloseWorkItem = nil
        if route != .inactive { closeRouteAndTransports() }
    }

    // MARK: - Physical keyboard trigger

    /// Called before the real physical trigger reaches Doubao. It updates the
    /// remote transport only; it never synthesizes a second keyboard event.
    func triggerDownObserved(isSynthetic: Bool) {
        #if VR_DEV_VOICE
        if a2540Busy { return }
        #endif
        guard !isSynthetic else { return }
        let snapshot = doubaoState.snapshotNow()
        let shouldOpen: Bool
        switch phase {
        case .closed:
            shouldOpen = !snapshot.isRecording
        case .closing:
            // A second deliberate physical trigger reverses the user's last
            // intent even if CoreAudio has not published inactive yet.
            shouldOpen = true
        case .opening, .open:
            shouldOpen = false
        }

        print(
            "[TRIGGER] DOWN source=keyboard action=" +
            (shouldOpen ? "open" : "close") +
            " phase=\(phase.rawValue) " +
            "doubaoBefore=\(snapshot.state.rawValue) " +
            "device=\(snapshot.deviceSummary)"
        )

        if shouldOpen {
            guard let remote = preferredRemoteProvider?() else {
                beginOpeningWithoutRemote()
                return
            }
            beginOpening(
                owner: .keyboard,
                remote: remote,
                sendTrigger: false,
                requestTransportImmediately: true
            )
        } else {
            beginClosing(sendTrigger: false, reason: "keyboard trigger")
        }
    }

    func triggerUpObserved(isSynthetic: Bool) {
        #if VR_DEV_VOICE
        if a2540Busy { return }
        #endif
        guard !isSynthetic else { return }
        print(
            "[TRIGGER] UP source=keyboard phase=\(phase.rawValue) " +
            "owner=\(owner.rawValue)"
        )
        reconcileSoon(after: 0.03)
        reconcileSoon(after: 0.15)
    }

    // MARK: - Lifecycle / manual control

    func forceClose() {
        siriGesture = nil
        generation &+= 1
        cancelScheduledWork()
        phase = .closed
        owner = .none
        sessionRemote = nil
        physicalVoiceGestures.removeAll()
        closeRouteAndTransports()
        publish("已手动关闭")
    }

    func stop() {
        forceClose()
        doubaoState.stop()
    }

    // MARK: - Doubao observation

    private func handleDoubaoSnapshot(
        _ snapshot: DoubaoAudioStateMonitor.Snapshot
    ) {
        #if VR_DEV_VOICE
        if a2540Busy {
            if !snapshot.isRecording { waitingForIMEStop = false }
            publish(snapshot.isRecording ? "A2540 听写中" : "A2540 已停录")
            return
        }
        #endif
        switch snapshot.state {
        case .active:
            switch phase {
            case .opening:
                startVerificationWorkItem?.cancel()
                startVerificationWorkItem = nil
                phase = .open
                activateRemoteRoute()
                if let remote = sessionRemote,
                   !streamingRemotes.contains(remote),
                   openRequestedRemote != remote
                {
                    requestRemoteTransportOpen(
                        remote,
                        bypassDebounce: false,
                        attempt: 1
                    )
                }
                publish("豆包录音中 · \(snapshot.deviceSummary)")

            case .open:
                activateRemoteRoute()
                publish("豆包录音中 · \(snapshot.deviceSummary)")

            case .closing:
                // CoreAudio can remain active briefly after the trigger has
                // toggled Doubao off. Never reinterpret this stale edge as a
                // fresh external opening.
                print(
                    "[VOICE-SESSION] active snapshot ignored while closing"
                )

            case .closed:
                adoptExternalActivation(snapshot)
            }

        case .inactive:
            switch phase {
            case .opening:
                // The opening verification owns this transient idle window.
                break
            case .open, .closing:
                finalizeClosed(reason: "Doubao inactive")
            case .closed:
                if route != .inactive || !streamingRemotes.isEmpty {
                    closeRouteAndTransports()
                }
            }
            publish("豆包已就绪")

        case .unavailable:
            if phase != .opening {
                finalizeClosed(reason: "Doubao unavailable")
            }
            publish("等待豆包输入法")
        }
    }

    private func adoptExternalActivation(
        _ snapshot: DoubaoAudioStateMonitor.Snapshot
    ) {
        generation &+= 1
        cancelScheduledWork()
        phase = .open
        owner = .keyboard
        sessionRemote = preferredRemoteProvider?()
        activateRemoteRoute()
        print(
            "[VOICE-SESSION] Doubao external activation adopted " +
            "device=\(snapshot.deviceSummary)"
        )
        if let remote = sessionRemote {
            requestRemoteTransportOpen(
                remote,
                bypassDebounce: false,
                attempt: 1
            )
        }
        publish("豆包录音中 · \(snapshot.deviceSummary)")
    }

    // MARK: - State transitions

    private func beginOpeningWithoutRemote(owner: Owner = .keyboard) {
        generation &+= 1
        cancelScheduledWork()
        phase = .opening
        self.owner = owner
        sessionRemote = nil
        activateRemoteRoute()
        if usesMacMicOnly { triggerTap() }
        scheduleStartVerification(for: generation)
        publish(usesMacMicOnly ? "豆包正在启动 · Mac 麦克风" : "豆包正在启动 · 等待遥控器")
    }

    private func beginOpening(
        owner: Owner,
        remote: VoiceRemoteID,
        sendTrigger: Bool,
        requestTransportImmediately: Bool
    ) {
        generation &+= 1
        cancelScheduledWork()
        phase = .opening
        self.owner = owner
        sessionRemote = remote
        activateRemoteRoute()
        if sendTrigger {
            triggerTap()
        }
        if requestTransportImmediately {
            requestRemoteTransportOpen(
                remote,
                bypassDebounce: false,
                attempt: 1
            )
        }
        scheduleStartVerification(for: generation)
        publish(
            owner == .keyboard
                ? "豆包正在启动 · 遥控器已预热"
                : "遥控器已启动 · 正在打开豆包"
        )
    }

    private func closeRecognitionFromRemote(reason: String) {
        guard phase == .opening || phase == .open else {
            print(
                "[VOICE-SESSION] \(reason) ignored phase=\(phase.rawValue)"
            )
            return
        }
        beginClosing(sendTrigger: true, reason: reason)
    }

    private func beginClosing(sendTrigger: Bool, reason: String) {
        guard phase != .closed, phase != .closing else {
            print(
                "[VOICE-SESSION] close ignored phase=\(phase.rawValue) " +
                "reason=\(reason)"
            )
            return
        }

        generation &+= 1
        cancelScheduledWork()
        phase = .closing
        // Preserve the Mac-only policy through closing and verification.
        if !usesMacMicOnly { owner = .none }
        openRequestedRemote = nil
        if sendTrigger {
            triggerTap()
        }
        scheduleRouteClose(after: 0.10)
        scheduleCloseVerification(for: generation)
        publish("遥控器已结束 · 正在关闭豆包")
        print(
            "[VOICE-SESSION] begin closing reason=\(reason) " +
            "trigger=\(sendTrigger ? "synthetic" : "physical")"
        )
    }

    private func finalizeClosed(reason: String) {
        siriGesture = nil
        generation &+= 1
        cancelScheduledWork()
        phase = .closed
        owner = .none
        sessionRemote = nil
        physicalVoiceGestures.removeAll()
        closeRouteAndTransports()
        print("[VOICE-SESSION] closed reason=\(reason)")
    }

    // MARK: - Remote transport requests

    private func requestRemoteTransportOpen(
        _ remote: VoiceRemoteID,
        bypassDebounce: Bool,
        attempt: Int
    ) {
        guard phase == .opening || phase == .open,
              !streamingRemotes.contains(remote),
              openRequestedRemote != remote
        else { return }

        guard let request = onMicrophoneOpenRequested else {
            print(
                "[VOICE-SESSION] MIC_OPEN unavailable " +
                "remote=\(remote.rawValue)"
            )
            return
        }

        let result = request(remote, bypassDebounce)
        switch result {
        case .sent:
            openRequestedRemote = remote
            scheduleOpenConfirmation(
                remote: remote,
                attempt: attempt,
                generation: generation
            )
            print(
                "[VOICE-SESSION] MIC_OPEN sent remote=\(remote.rawValue) " +
                "attempt=\(attempt)"
            )

        case .alreadyStreaming:
            streamingRemotes.insert(remote)
            openRequestedRemote = nil
            print(
                "[VOICE-SESSION] MIC_OPEN already streaming " +
                "remote=\(remote.rawValue)"
            )

        case .retryAfter(let delay):
            scheduleOpenRetry(
                remote: remote,
                after: delay,
                attempt: attempt + 1
            )

        case .unavailable:
            print(
                "[VOICE-SESSION] MIC_OPEN target unavailable " +
                "remote=\(remote.rawValue)"
            )

        case .failed(let message):
            print(
                "[VOICE-SESSION] MIC_OPEN failed remote=\(remote.rawValue) " +
                "message=\(message)"
            )
            scheduleOpenRetry(
                remote: remote,
                after: 0.20,
                attempt: attempt + 1
            )
        }
    }

    private func scheduleOpenRetry(
        remote: VoiceRemoteID,
        after delay: TimeInterval,
        attempt: Int
    ) {
        guard attempt <= Self.maximumOpenAttempts else {
            print(
                "[VOICE-SESSION] MIC_OPEN retries exhausted " +
                "remote=\(remote.rawValue)"
            )
            return
        }
        openRetryWorkItem?.cancel()
        let expectedGeneration = generation
        let work = DispatchWorkItem { [weak self] in
            guard let self,
                  self.generation == expectedGeneration,
                  self.phase == .opening || self.phase == .open
            else { return }
            self.openRetryWorkItem = nil
            self.requestRemoteTransportOpen(
                remote,
                bypassDebounce: true,
                attempt: attempt
            )
        }
        openRetryWorkItem = work
        DispatchQueue.main.asyncAfter(
            deadline: .now() + max(0.01, delay),
            execute: work
        )
    }

    private func scheduleOpenConfirmation(
        remote: VoiceRemoteID,
        attempt: Int,
        generation expectedGeneration: UInt64
    ) {
        openConfirmationWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self,
                  self.generation == expectedGeneration,
                  self.openRequestedRemote == remote,
                  !self.streamingRemotes.contains(remote),
                  self.phase == .opening || self.phase == .open
            else { return }
            self.openRequestedRemote = nil
            self.openConfirmationWorkItem = nil
            print(
                "[VOICE-SESSION] MIC_OPEN confirmation timeout " +
                "remote=\(remote.rawValue) attempt=\(attempt)"
            )
            self.scheduleOpenRetry(
                remote: remote,
                after: 0.05,
                attempt: attempt + 1
            )
        }
        openConfirmationWorkItem = work
        DispatchQueue.main.asyncAfter(
            deadline: .now() + Self.openConfirmationTimeout,
            execute: work
        )
    }

    // MARK: - Verification and route lifecycle

    private func scheduleStartVerification(for expectedGeneration: UInt64) {
        startVerificationWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self,
                  self.generation == expectedGeneration,
                  self.phase == .opening
            else { return }
            self.startVerificationWorkItem = nil
            let snapshot = self.doubaoState.snapshotNow()
            if snapshot.isRecording {
                self.handleDoubaoSnapshot(snapshot)
                return
            }
            self.finalizeClosed(reason: "opening timeout")
            self.publish("豆包未启动 · 遥控器自动关闭")
        }
        startVerificationWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: work)
    }

    private func scheduleCloseVerification(for expectedGeneration: UInt64) {
        closeVerificationWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self,
                  self.generation == expectedGeneration,
                  self.phase == .closing
            else { return }
            self.closeVerificationWorkItem = nil
            let snapshot = self.doubaoState.snapshotNow()
            if snapshot.isRecording {
                // The requested close did not become observable. Follow the
                // real CoreAudio state without synthesizing another trigger.
                if self.usesMacMicOnly {
                    // Never re-enable Mac capture after a stop or disconnect
                    // just because the input method still reports active.
                    self.finalizeClosed(reason: "Siri stopped, Doubao still active")
                    self.publish("豆包仍在录音 · 请再次关闭")
                    return
                }
                self.phase = .open
                self.owner = .keyboard
                self.sessionRemote = self.preferredRemoteProvider?()
                self.activateRemoteRoute()
                if let remote = self.sessionRemote {
                    self.requestRemoteTransportOpen(
                        remote,
                        bypassDebounce: false,
                        attempt: 1
                    )
                }
                self.publish("豆包仍在录音 · 请再次关闭")
                print(
                    "[VOICE-SESSION] close not observed; restored open state"
                )
            } else {
                self.finalizeClosed(reason: "close verification")
                self.publish("豆包已就绪")
            }
        }
        closeVerificationWorkItem = work
        DispatchQueue.main.asyncAfter(
            deadline: .now() + Self.closeVerificationTimeout,
            execute: work
        )
    }

    private func reconcileSoon(after delay: TimeInterval) {
        let expectedGeneration = generation
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.generation == expectedGeneration else { return }
            self.handleDoubaoSnapshot(self.doubaoState.snapshotNow())
        }
    }

    private func activateRemoteRoute() {
        routeCloseWorkItem?.cancel()
        routeCloseWorkItem = nil
        let desired: AudioPipe.Route = usesMacMicOnly ? .macOnly : .mixed
        guard route != desired else { return }
        route = desired
        setRoute(desired)
        print(
            "[VOICE-SESSION] audio route ON phase=\(phase.rawValue) " +
            "owner=\(owner.rawValue)"
        )
    }

    private func scheduleRouteClose(after delay: TimeInterval) {
        routeCloseWorkItem?.cancel()
        let expectedGeneration = generation
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.generation == expectedGeneration else { return }
            self.routeCloseWorkItem = nil
            self.closeRouteAndTransports()
        }
        routeCloseWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func closeAllRemoteTransports() {
        onMicrophoneCloseRequested?()
        streamingRemotes.removeAll()
        openRequestedRemote = nil
        openRetryWorkItem?.cancel()
        openRetryWorkItem = nil
        openConfirmationWorkItem?.cancel()
        openConfirmationWorkItem = nil
    }

    private func closeRouteAndTransports() {
        let hadTransport =
            !streamingRemotes.isEmpty || openRequestedRemote != nil
        route = .inactive
        setRoute(.inactive)
        if hadTransport {
            closeAllRemoteTransports()
        }
        print("[VOICE-SESSION] audio route OFF")
    }

    private func cancelScheduledWork() {
        routeCloseWorkItem?.cancel()
        routeCloseWorkItem = nil
        startVerificationWorkItem?.cancel()
        startVerificationWorkItem = nil
        closeVerificationWorkItem?.cancel()
        closeVerificationWorkItem = nil
        openRetryWorkItem?.cancel()
        openRetryWorkItem = nil
        openConfirmationWorkItem?.cancel()
        openConfirmationWorkItem = nil
    }

    private func publish(_ status: String) {
        onStateChanged?(status)
    }
}
