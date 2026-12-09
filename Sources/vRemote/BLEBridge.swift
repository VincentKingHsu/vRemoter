// BLEBridge: CoreBluetooth connection to one ATVV-capable voice remote. It
// runs the voice-stream handshake and pumps decoded mono Int16 PCM into the
// AudioPipe.
//
// State machine (matches mi-ao's ATVV flow, simplified):
//   disconnected → connect → discoverServices → discoverChars
//   → send getCapabilities → wait for capabilities
//   → on .startSearch (voice-key press from remote): send micOpen
//   → audio frames flow on TX char → ADPCM decode → AudioPipe.feed

import CoreBluetooth
import Foundation

final class BLEBridge: NSObject {
    // ATVV service / characteristic UUIDs (Google Android TV Remote protocol).
    static let serviceUUID  = CBUUID(string: "AB5E0001-5A21-4F05-BC7D-AF01F617B664")
    static let commandUUID  = CBUUID(string: "AB5E0002-5A21-4F05-BC7D-AF01F617B664")  // host writes commands to remote
    static let audioUUID    = CBUUID(string: "AB5E0003-5A21-4F05-BC7D-AF01F617B664")  // remote sends voice data to host (notify)
    static let controlUUID  = CBUUID(string: "AB5E0004-5A21-4F05-BC7D-AF01F617B664")  // control events from remote
    static let hidServiceUUID = CBUUID(string: "1812")  // HID-over-GATT (system-connected remotes always expose this)

    // This V2 bridge owns one ATVV connection.
    private let nameHint: String?
    private let savedUUIDPath: String
    private let recordingPrefix: String
    private let logTag: String
    private let resetSessionOnConnect: Bool

    /// Where we persist a previously-discovered peripheral UUID so the next
    /// launch can attempt `retrievePeripherals` directly without scanning.
    private static let appSupportDirectory = NSString(
        string: "~/Library/Application Support/vRemote"
    ).expandingTildeInPath

    /// Called whenever the bridge produces or stops producing audio (true = streaming).
    var onStreamingChanged: ((Bool, Int /* sampleRate */) -> Void)?
    /// Raw ATVV session edges. Unlike `onStreamingChanged`, these preserve
    /// the protocol reason so X6 can distinguish a native hold-to-talk stream
    /// from a host-requested persistent stream.
    var onAudioStarted: ((UInt8 /* reason */, Int /* sampleRate */) -> Void)?
    var onAudioStopped: ((UInt8 /* reason */) -> Void)?
    var onMicrophoneOpenFailed: ((UInt16 /* code */) -> Void)?
    /// Called when the device ATVV voice service readiness changes.
    var onConnectionChanged: ((Bool) -> Void)?
    /// Audio level meter update; arg is dBFS in [-60, 0].
    var onLevel: ((Double, Int /* peak */) -> Void)?

    private var central: CBCentralManager!
    private var isStarted = false
    private var isPausedForSleep = false
    private var idleScanningSuppressed = false
    private var peripheral: CBPeripheral?
    private var audioChar: CBCharacteristic?
    private var commandChar: CBCharacteristic?
    private var controlChar: CBCharacteristic?
    private var connectedPeripheralID: UUID?
    private var cancellingPendingPeripheralID: UUID?
    private var connectTimeout: DispatchWorkItem?
    private var reconnectWorkItem: DispatchWorkItem?
    private var serviceDiscoveryTimeout: DispatchWorkItem?
    private var notifyFallbackWorkItem: DispatchWorkItem?
    private var capabilitiesRetryWorkItem: DispatchWorkItem?
    private var connectedPeripheralPoll: Timer?
    private var subscribedChars = Set<CBUUID>()
    private var notifyRetryCounts: [CBUUID: Int] = [:]
    private var capabilitiesReady = false
    private var capabilitiesAttempt = 0
    private var capabilitiesHandshakeScheduled = false
    private var consecutiveHandshakeFailures = 0

    var hasSavedUUID: Bool {
        readSavedUUID() != nil
    }

    private let protocolHandler = ATVVProtocol()
    private var streamID: UInt8 = 0
    private var isStreaming = false
    private var levelSumSq: Int64 = 0
    private var levelCount: Int = 0
    private var levelPeak: Int = 0
    private var levelLogAt = Date.distantPast
    private var diagFrameCount = 0
    private var streamFrameCount = 0
    private var streamSampleCount = 0
    private var streamPeak = 0
    private var streamSumSquares: Int64 = 0
    private var streamClippedSampleCount = 0
    private var pendingAudioSyncCount = 0
    private var streamAudioSyncCount = 0
    private var wavRecorder: WavRecorder?
    // Verbose PCM diagnostics are off unless explicitly requested.
    private static let diagnosticsEnabled =
        ProcessInfo.processInfo.environment["MIA_DIAGNOSTICS"] == "1"
    private var lastStartSearchAt = Date.distantPast
    private var lastMicOpenAt = Date.distantPast
    private var closeTimeoutWorkItem: DispatchWorkItem?
    private var hasResetSessionForConnection = false

    init(
        nameHint: String?,
        savedUUIDFilename: String,
        recordingPrefix: String,
        logTag: String,
        resetSessionOnConnect: Bool
    ) {
        self.nameHint = nameHint
        self.savedUUIDPath = URL(
            fileURLWithPath: Self.appSupportDirectory
        ).appendingPathComponent(savedUUIDFilename).path
        self.recordingPrefix = recordingPrefix
        self.logTag = logTag
        self.resetSessionOnConnect = resetSessionOnConnect
        super.init()
        central = CBCentralManager(delegate: self, queue: .main)
    }

    func start() {
        isStarted = true
        isPausedForSleep = false
        if central.state == .poweredOn {
            tryDirectConnect(reason: "start")
        } else {
            print("[\(logTag)] 等待蓝牙就绪…")
        }
    }

    func stop() {
        isStarted = false
        isPausedForSleep = false
        cancelAllConnectionTimers()
        closeTimeoutWorkItem?.cancel()
        closeTimeoutWorkItem = nil
        stopKeepAliveTimer()
        if central.isScanning {
            central.stopScan()
        }
        if isStreaming {
            if capabilitiesReady,
               let close = try? protocolHandler.micCloseCommand(streamID: streamID)
            {
                writeCommand(close)
                print("[\(logTag)] TX micClose before shutdown")
            }
            finishAudioStreamLocally(reason: 0xFD)
        }
        if let peripheral {
            cancellingPendingPeripheralID = peripheral.identifier
            central.cancelPeripheralConnection(peripheral)
        }
        resetConnectionState(notifyDisconnected: false)
    }

    func setIdleScanningSuppressed(_ suppressed: Bool) {
        guard idleScanningSuppressed != suppressed else { return }
        idleScanningSuppressed = suppressed
        if suppressed, !hasSavedUUID, connectedPeripheralID == nil {
            if central.isScanning {
                central.stopScan()
                print("[\(logTag)] 已暂停空闲全量扫描（等待 HID 接入时自动恢复）")
            }
            stopConnectedPeripheralPoll()
        } else if !suppressed, isStarted, !isPausedForSleep,
                  central.state == .poweredOn,
                  connectedPeripheralID == nil,
                  peripheral?.state != .connecting
        {
            tryDirectConnect(reason: "scan-unsuppressed")
        }
    }

    /// Externally nudge reconnection (e.g., when HID reports the remote is
    /// back online, or after macOS wakes from sleep).
    func nudgeReconnect(reason: String) {
        guard isStarted, !isPausedForSleep, central.state == .poweredOn else {
            return
        }
        consecutiveHandshakeFailures = 0
        if capabilitiesReady, connectedPeripheralID != nil,
           peripheral?.state == .connected
        {
            return
        }
        if let p = peripheral, p.state == .connecting {
            print("[\(logTag)] 收到 \(reason)，当前已在连接中，保持等待")
            return
        }
        if let p = peripheral, p.state == .connected,
           connectedPeripheralID == p.identifier, !capabilitiesReady
        {
            print("[\(logTag)] 收到 \(reason)，BLE 已连但 ATVV 未就绪，立即触发握手重试")
            maybeStartCapabilitiesHandshake(trigger: reason, forceSend: true)
            return
        }
        print("[\(logTag)] 收到 \(reason)，立即尝试重连语音服务")
        reconnectWorkItem?.cancel()
        reconnectWorkItem = nil
        if central.isScanning {
            central.stopScan()
        }
        tryDirectConnect(reason: reason)
    }

    func pauseForSleep() {
        guard isStarted else { return }
        isPausedForSleep = true
        cancelAllConnectionTimers()
        if central.isScanning {
            central.stopScan()
        }
        if let p = peripheral, p.state == .connecting {
            cancellingPendingPeripheralID = p.identifier
            central.cancelPeripheralConnection(p)
        }
        print("[\(logTag)] 系统休眠，暂停 BLE 重连与扫描")
    }

    func resumeFromWake() {
        guard isStarted else { return }
        isPausedForSleep = false
        consecutiveHandshakeFailures = 0
        print("[\(logTag)] 系统唤醒，1.2 秒后检查并恢复语音服务连接")
        reconnectWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.isStarted, !self.isPausedForSleep else { return }
            self.reconnectWorkItem = nil
            if self.central.state == .poweredOn {
                self.nudgeReconnect(reason: "system-wake")
            }
        }
        reconnectWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2, execute: work)
    }

    func setRecordingEnabled(_ enabled: Bool) {
        AppStorage.recordingEnabled = enabled
        if enabled, isStreaming, wavRecorder == nil {
            wavRecorder = WavRecorder.createNext(prefix: recordingPrefix)
        } else if !enabled, let recorder = wavRecorder {
            recorder.close()
            wavRecorder = nil
        }
    }

    @discardableResult
    func openMicrophone(
        bypassDebounce: Bool = false
    ) -> RemoteMicrophoneOpenResult {
        guard !isStreaming else { return .alreadyStreaming }
        guard capabilitiesReady, peripheral != nil, commandChar != nil else {
            print("[\(logTag)] micOpen waiting for ATVV handshake")
            return .retryAfter(0.15)
        }
        let now = Date()
        let elapsed = now.timeIntervalSince(lastMicOpenAt)
        guard bypassDebounce || elapsed >= 0.35 else {
            print("[\(logTag)] micOpen duplicate suppressed")
            return .retryAfter(max(0.01, 0.35 - elapsed))
        }
        do {
            protocolHandler.prepareForAudioStream()
            pendingAudioSyncCount = 0
            guard writeCommand(try protocolHandler.micOpenCommand()) else {
                return .retryAfter(0.15)
            }
            lastMicOpenAt = now
            print("[\(logTag)] TX micOpen requested by gesture")
            return .sent
        } catch {
            print(
                "[\(logTag)] micOpen gesture error: " +
                error.localizedDescription
            )
            return .failed(error.localizedDescription)
        }
    }

    func closeMicrophone(force: Bool = false) {
        // `isStreaming` is driven by the remote's AUDIO_START/AUDIO_STOP
        // notifications.  A lost stop packet must not make the close action
        // a no-op: the remote can still be sending frames and keep-alives.
        guard force || isStreaming else {
            print("[\(logTag)] micClose ignored; local stream already idle")
            return
        }
        if !isStreaming {
            // Keep the UI and AudioPipe honest even when the peripheral's
            // start/stop notifications were lost and only a forced reset is
            // available.
            onLevel?(-120, 0)
        }
        // Stop extending the session as soon as the user finishes a gesture.
        // X6 does not reliably stop ATVV by itself; leaving keep-alive active
        // saturates its BLE link and delays/drops ordinary HID keyboard data.
        stopKeepAliveTimer()
        guard capabilitiesReady, peripheral != nil, commandChar != nil else {
            if isStreaming {
                finishAudioStreamLocally(reason: 0xFD)
            }
            return
        }
        do {
            writeCommand(
                try protocolHandler.micCloseCommand(streamID: streamID)
            )
            print("[\(logTag)] TX micClose requested by gesture")
            closeTimeoutWorkItem?.cancel()
            let timeout = DispatchWorkItem { [weak self] in
                guard let self, self.isStreaming else { return }
                print("[\(self.logTag)] AUDIO_STOP timeout; forcing local cleanup")
                self.finishAudioStreamLocally(reason: 0xFE)
            }
            closeTimeoutWorkItem = timeout
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: timeout)
        } catch {
            print(
                "[\(logTag)] micClose gesture error: " +
                error.localizedDescription
            )
        }
    }

    func clearRecordings() {
        if let recorder = wavRecorder {
            recorder.close()
            wavRecorder = nil
        }
        AppStorage.clearFiles(in: AppStorage.recordingsDirectory)
    }

    private func readSavedUUID() -> UUID? {
        guard let uuidString = try? String(
            contentsOfFile: savedUUIDPath,
            encoding: .utf8
        ) else { return nil }
        return UUID(
            uuidString: uuidString.trimmingCharacters(
                in: .whitespacesAndNewlines
            )
        )
    }

    private func findSystemConnectedCandidate() -> CBPeripheral? {
        let atvvConnected = central.retrieveConnectedPeripherals(
            withServices: [Self.serviceUUID]
        )
        if let candidate = atvvConnected.first(where: matches) {
            return candidate
        }
        let hidConnected = central.retrieveConnectedPeripherals(
            withServices: [Self.hidServiceUUID]
        )
        if let candidate = hidConnected.first(where: matches) {
            return candidate
        }
        return nil
    }

    /// Ask CoreBluetooth for a system-connected or previously-seen peripheral
    /// before falling back to advertisement scanning. This works even when the
    /// remote is already HID-connected to macOS and no longer advertises.
    private func tryDirectConnect(reason: String = "direct") {
        guard isStarted, !isPausedForSleep, central.state == .poweredOn else {
            return
        }
        if capabilitiesReady, connectedPeripheralID != nil,
           peripheral?.state == .connected
        {
            return
        }

        // Prefer the currently connected physical device over a persisted
        // UUID. Checking both ATVV (AB5E0001) and HID (1812) catches remotes
        // whose ATVV service has not yet been cached after HID reconnect.
        if let candidate = findSystemConnectedCandidate() {
            print(
                "[\(logTag)] 系统已连接设备直接 connect (\(reason)): " +
                "\(candidate.name ?? "(no name)") \(candidate.identifier)"
            )
            connect(to: candidate, allowTimeoutFallback: true, timeoutSeconds: 8.0)
            return
        }

        if let uuid = readSavedUUID() {
            let known = central.retrievePeripherals(withIdentifiers: [uuid])
            if let candidate = known.first, matches(candidate) {
                print("[\(logTag)] 已存 UUID 直接 connect (\(reason)): \(candidate.identifier)")
                connect(to: candidate, allowTimeoutFallback: true, timeoutSeconds: 8.0)
                return
            }
        }

        if idleScanningSuppressed {
            print("[\(logTag)] 无已存 UUID/系统连接，空闲扫描已抑制")
            return
        }

        print("[\(logTag)] 无已存 UUID/系统连接，转扫描")
        beginScan()
    }

    private func beginScan() {
        guard isStarted, !isPausedForSleep, central.state == .poweredOn else {
            return
        }
        if idleScanningSuppressed && !hasSavedUUID {
            return
        }
        print("[\(logTag)] 扫描中（按名字 \(nameHint ?? "?") + ATVV/HID 轮询）")
        central.scanForPeripherals(
            withServices: nil,
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: false]
        )
        startConnectedPeripheralPoll()
    }

    private func startConnectedPeripheralPoll() {
        stopConnectedPeripheralPoll()
        connectedPeripheralPoll = Timer.scheduledTimer(
            withTimeInterval: 2.5,
            repeats: true
        ) { [weak self] _ in
            guard let self,
                  self.isStarted,
                  !self.isPausedForSleep,
                  self.central.state == .poweredOn,
                  self.connectedPeripheralID == nil,
                  self.peripheral?.state != .connecting
            else { return }
            if let candidate = self.findSystemConnectedCandidate() {
                print(
                    "[\(self.logTag)] 轮询发现系统已连接设备，直接 connect: " +
                    "\(candidate.name ?? "(no name)") \(candidate.identifier)"
                )
                self.connect(to: candidate, allowTimeoutFallback: true, timeoutSeconds: 8.0)
            }
        }
    }

    private func stopConnectedPeripheralPoll() {
        connectedPeripheralPoll?.invalidate()
        connectedPeripheralPoll = nil
    }

    private func cancelAllConnectionTimers() {
        connectTimeout?.cancel()
        connectTimeout = nil
        reconnectWorkItem?.cancel()
        reconnectWorkItem = nil
        serviceDiscoveryTimeout?.cancel()
        serviceDiscoveryTimeout = nil
        notifyFallbackWorkItem?.cancel()
        notifyFallbackWorkItem = nil
        capabilitiesRetryWorkItem?.cancel()
        capabilitiesRetryWorkItem = nil
        stopConnectedPeripheralPoll()
    }

    private func resetConnectionState(notifyDisconnected: Bool) {
        let wasConnectedOrReady = capabilitiesReady || connectedPeripheralID != nil
        connectedPeripheralID = nil
        capabilitiesReady = false
        capabilitiesAttempt = 0
        capabilitiesHandshakeScheduled = false
        subscribedChars.removeAll()
        notifyRetryCounts.removeAll()
        audioChar = nil
        commandChar = nil
        controlChar = nil
        hasResetSessionForConnection = false
        protocolHandler.resetHandshake()
        if notifyDisconnected && wasConnectedOrReady {
            onConnectionChanged?(false)
        }
    }

    fileprivate func saveUUID(_ id: UUID) {
        let path = savedUUIDPath
        let url = URL(fileURLWithPath: path)
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try? id.uuidString.write(to: url, atomically: true, encoding: .utf8)
        print("[\(logTag)] 已保存 UUID: \(id.uuidString)")
    }

    fileprivate func connect(
        to p: CBPeripheral,
        allowTimeoutFallback: Bool = false,
        timeoutSeconds: TimeInterval = 8.0
    ) {
        guard matches(p) else { return }
        connectTimeout?.cancel()
        connectTimeout = nil
        reconnectWorkItem?.cancel()
        reconnectWorkItem = nil
        stopConnectedPeripheralPoll()
        cancellingPendingPeripheralID = nil
        peripheral = p
        connectedPeripheralID = nil
        capabilitiesReady = false
        p.delegate = self
        if central.isScanning {
            central.stopScan()
        }
        central.connect(p, options: nil)
        saveUUID(p.identifier)
        print("[\(logTag)] 连接 \(p.name ?? "(no name)") (\(p.identifier))…")

        guard allowTimeoutFallback else { return }
        let id = p.identifier
        let work = DispatchWorkItem { [weak self, weak p] in
            guard let self, self.connectedPeripheralID != id else { return }
            print("[\(self.logTag)] 连接超时(\(Int(timeoutSeconds))s)，转为扫描+已连接轮询")
            if let p {
                self.cancellingPendingPeripheralID = id
                self.central.cancelPeripheralConnection(p)
            }
            self.beginScan()
        }
        connectTimeout = work
        DispatchQueue.main.asyncAfter(deadline: .now() + timeoutSeconds, execute: work)
    }

    private func matches(_ candidate: CBPeripheral) -> Bool {
        if let saved = readSavedUUID(), candidate.identifier == saved {
            return true
        }
        guard let nameHint else { return true }
        return candidate.name?.localizedCaseInsensitiveContains(nameHint)
            == true
    }

    private func scheduleReconnect(after delay: TimeInterval, reason: String) {
        guard isStarted, !isPausedForSleep else { return }
        reconnectWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.isStarted, !self.isPausedForSleep else { return }
            self.reconnectWorkItem = nil
            self.tryDirectConnect(reason: reason)
        }
        reconnectWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func maybeStartCapabilitiesHandshake(
        trigger: String,
        forceSend: Bool = false
    ) {
        guard isStarted,
              let p = peripheral,
              connectedPeripheralID == p.identifier,
              !capabilitiesReady,
              commandChar != nil
        else { return }

        if !forceSend {
            let audioNeedsNotify = audioChar.map {
                $0.properties.contains(.notify) || $0.properties.contains(.indicate)
            } ?? false
            let controlNeedsNotify = controlChar.map {
                $0.properties.contains(.notify) || $0.properties.contains(.indicate)
            } ?? false
            let commandNeedsNotify = commandChar.map {
                $0.properties.contains(.notify) || $0.properties.contains(.indicate)
            } ?? false

            let audioReady = !audioNeedsNotify
                || (audioChar?.isNotifying == true)
                || subscribedChars.contains(Self.audioUUID)
            let controlReady = !controlNeedsNotify
                || (controlChar?.isNotifying == true)
                || subscribedChars.contains(Self.controlUUID)
            let commandReady = !commandNeedsNotify
                || (commandChar?.isNotifying == true)
                || subscribedChars.contains(Self.commandUUID)

            guard audioReady && controlReady && commandReady else { return }
            guard !capabilitiesHandshakeScheduled else { return }
        }

        capabilitiesHandshakeScheduled = true
        notifyFallbackWorkItem?.cancel()
        notifyFallbackWorkItem = nil
        capabilitiesRetryWorkItem?.cancel()

        // Give the remote ~150ms after CCCD subscribe completes so
        // writeWithoutResponse(getCapabilities) never races ahead of notify.
        let delay: TimeInterval = forceSend ? 0.05 : 0.15
        let work = DispatchWorkItem { [weak self] in
            self?.sendGetCapabilitiesWithRetry(trigger: trigger)
        }
        capabilitiesRetryWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func sendGetCapabilitiesWithRetry(trigger: String) {
        guard isStarted,
              !isPausedForSleep,
              let p = peripheral,
              connectedPeripheralID == p.identifier,
              !capabilitiesReady
        else { return }

        capabilitiesAttempt += 1
        if capabilitiesAttempt > 6 {
            consecutiveHandshakeFailures += 1
            print(
                "[\(logTag)] ATVV capabilities 握手连续 \(capabilitiesAttempt - 1) 次无响应，" +
                "主动断开重连以自愈 (failures=\(consecutiveHandshakeFailures))"
            )
            central.cancelPeripheralConnection(p)
            return
        }

        // On retry, re-assert notification subscriptions if any char dropped out.
        if capabilitiesAttempt >= 2 {
            if let audio = audioChar, !audio.isNotifying {
                p.setNotifyValue(true, for: audio)
            }
            if let control = controlChar, !control.isNotifying {
                p.setNotifyValue(true, for: control)
            }
        }

        let wrote = writeCommand(protocolHandler.getCapabilitiesCommand)
        print(
            "[\(logTag)] TX getCapabilities (attempt=\(capabilitiesAttempt)/6, " +
            "via=\(trigger), wrote=\(wrote))"
        )

        capabilitiesRetryWorkItem?.cancel()
        let expectedID = p.identifier
        let retry = DispatchWorkItem { [weak self] in
            guard let self,
                  self.connectedPeripheralID == expectedID,
                  !self.capabilitiesReady
            else { return }
            self.sendGetCapabilitiesWithRetry(trigger: "retry")
        }
        capabilitiesRetryWorkItem = retry
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2, execute: retry)
    }

    private func completeCapabilitiesHandshake(
        _ caps: ATVVCapabilities,
        fallback: Bool
    ) {
        do {
            try protocolHandler.acceptCapabilities(caps)
            serviceDiscoveryTimeout?.cancel()
            serviceDiscoveryTimeout = nil
            notifyFallbackWorkItem?.cancel()
            notifyFallbackWorkItem = nil
            capabilitiesRetryWorkItem?.cancel()
            capabilitiesRetryWorkItem = nil
            consecutiveHandshakeFailures = 0

            let wasReady = capabilitiesReady
            capabilitiesReady = true
            print(
                "[\(logTag)] caps\(fallback ? " (fallback)" : "") ok v\(caps.version) " +
                "codec=\(protocolHandler.codec!) " +
                "interaction=0x\(String(format: "%02x", caps.interactionModel)) " +
                "frame=\(caps.frameSize)"
            )
            resetStaleSessionIfNeeded()
            if !wasReady {
                onConnectionChanged?(true)
            }
        } catch {
            print("[\(logTag)] caps\(fallback ? " fallback" : "") error: \(error.localizedDescription)")
        }
    }

    @discardableResult
    private func writeCommand(_ data: Data) -> Bool {
        guard let p = peripheral, let c = commandChar else { return false }
        if c.properties.contains(.write) {
            p.writeValue(data, for: c, type: .withResponse)
            return true
        } else if c.properties.contains(.writeWithoutResponse) {
            p.writeValue(data, for: c, type: .withoutResponse)
            return true
        } else {
            print("[\(logTag)] command characteristic is not writable")
            return false
        }
    }

    /// Send an ATVV keep-alive. Should be called every ~4 seconds while
    /// streaming to keep the device's audio stream open during long
    /// voice-key holds.
    private func sendKeepAlive() {
        guard isStreaming, let s = protocolHandler.codec else { return }
        do {
            let cmd = try protocolHandler.keepAliveCommand(streamID: streamID)
            writeCommand(cmd)
            // Quiet log; user only needs levels to debug.
        } catch {
            print("[\(logTag)] keep-alive error: \(error.localizedDescription)")
        }
        _ = s
    }

    /// Start a periodic timer that keeps the ATVV voice stream alive while
    /// the remote thinks the user is holding the voice button.
    private var keepAliveTimer: Timer?
    private func startKeepAliveTimer() {
        stopKeepAliveTimer()
        keepAliveTimer = Timer.scheduledTimer(
            withTimeInterval: 4.0,
            repeats: true
        ) { [weak self] _ in
            self?.sendKeepAlive()
        }
    }
    private func stopKeepAliveTimer() {
        keepAliveTimer?.invalidate()
        keepAliveTimer = nil
    }

    private func notifyStreaming(_ on: Bool) {
        let sr = (protocolHandler.codec == .adpcm16k) ? 16_000 : 8_000
        onStreamingChanged?(on, sr)
    }

    /// Completes the local side of an ATVV stream even when the peripheral
    /// drops the matching AUDIO_STOP notification.  This is deliberately
    /// idempotent so an eventual late AUDIO_STOP is harmless.
    private func finishAudioStreamLocally(reason: UInt8) {
        closeTimeoutWorkItem?.cancel()
        closeTimeoutWorkItem = nil
        let wasStreaming = isStreaming
        isStreaming = false
        protocolHandler.endAudioStream()
        stopKeepAliveTimer()
        if wasStreaming {
            notifyStreaming(false)
            onAudioStopped?(reason)
        }
        levelSumSq = 0
        levelCount = 0
        levelPeak = 0
        onLevel?(-120, 0)
        diagFrameCount = 0
        if let w = wavRecorder {
            w.close()
            print("[WAV] closed \(w.filename)")
            wavRecorder = nil
        }
        if wasStreaming {
            let streamRMS = streamSampleCount > 0
                ? sqrt(Double(streamSumSquares) / Double(streamSampleCount))
                : 0
            let streamDB = streamRMS > 0
                ? 20.0 * log10(streamRMS / 32768.0)
                : -120
            print(
                "[\(logTag)] AUDIO_SUMMARY streamID=\(streamID) " +
                "frames=\(streamFrameCount) samples=\(streamSampleCount) " +
                "peak=\(streamPeak) rms=\(Int(streamRMS.rounded())) " +
                "db=\(Int(streamDB.rounded())) " +
                "clipped=\(streamClippedSampleCount) syncs=\(streamAudioSyncCount)"
            )
            print("[\(logTag)] AUDIO_STOP reason=0x\(String(reason, radix: 16))")
        }
        streamFrameCount = 0
        streamSampleCount = 0
        streamPeak = 0
        streamSumSquares = 0
        streamClippedSampleCount = 0
        streamAudioSyncCount = 0
        pendingAudioSyncCount = 0
    }
}

// MARK: - CBCentralManagerDelegate

extension BLEBridge: CBCentralManagerDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        guard isStarted else { return }
        switch central.state {
        case .poweredOn:
            print("[\(logTag)] 蓝牙已就绪")
            guard !isPausedForSleep else {
                print("[\(logTag)] 休眠状态下跳过蓝牙自动重连")
                return
            }
            // Brief settle delay after Bluetooth turns on so macOS finishes
            // link/encryption setup before GATT discovery and handshake.
            scheduleReconnect(after: 0.4, reason: "bt-powered-on")
        case .poweredOff, .resetting:
            print("[\(logTag)] 蓝牙未开启(\(central.state.rawValue))")
            cancelAllConnectionTimers()
            if central.isScanning {
                central.stopScan()
            }
            closeTimeoutWorkItem?.cancel()
            closeTimeoutWorkItem = nil
            finishAudioStreamLocally(reason: 0xFC)
            resetConnectionState(notifyDisconnected: true)
        default:
            break
        }
    }

    func centralManager(_ central: CBCentralManager,
                        didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any],
                        rssi RSSI: NSNumber) {
        guard !isPausedForSleep else { return }
        let n = peripheral.name ?? "(no name)"
        let services = (advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] ?? [])
        let hasATVV = services.contains(Self.serviceUUID)
        let short = services.map { String($0.uuidString.prefix(8)) }
        // Match the configured device name as well as the shared ATVV service;
        // multiple voice remotes can advertise the same service UUID.
        if matches(peripheral) {
            print("[\(logTag)] 候选: \(n) (\(peripheral.identifier)), services=\(short), rssi=\(RSSI)")
            connect(to: peripheral, allowTimeoutFallback: true, timeoutSeconds: 8.0)
        }
        _ = hasATVV
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        connectTimeout?.cancel()
        connectTimeout = nil
        reconnectWorkItem?.cancel()
        reconnectWorkItem = nil
        stopConnectedPeripheralPoll()
        cancellingPendingPeripheralID = nil

        resetConnectionState(notifyDisconnected: false)
        self.peripheral = peripheral
        connectedPeripheralID = peripheral.identifier
        peripheral.delegate = self

        print("[\(logTag)] 已连接，开始发现 ATVV 服务并等待订阅就绪…")
        peripheral.discoverServices([Self.serviceUUID])

        // Guard against GATT service/char discovery hanging silently.
        let expectedID = peripheral.identifier
        let timeout = DispatchWorkItem { [weak self, weak peripheral] in
            guard let self,
                  self.connectedPeripheralID == expectedID,
                  !self.capabilitiesReady,
                  self.commandChar == nil
            else { return }
            print("[\(self.logTag)] ATVV 服务发现超时，断开重连")
            if let peripheral {
                self.central.cancelPeripheralConnection(peripheral)
            }
        }
        serviceDiscoveryTimeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 6.0, execute: timeout)
    }

    func centralManager(_ central: CBCentralManager,
                        didFailToConnect peripheral: CBPeripheral,
                        error: Error?) {
        connectTimeout?.cancel()
        connectTimeout = nil
        cancellingPendingPeripheralID = nil
        resetConnectionState(notifyDisconnected: true)
        print("[\(logTag)] 连接失败: \(error?.localizedDescription ?? "unknown")")
        scheduleReconnect(after: 2.0, reason: "connect-failed")
    }

    func centralManager(_ central: CBCentralManager,
                        didDisconnectPeripheral peripheral: CBPeripheral,
                        error: Error?) {
        let wasCancelledByTimeout = cancellingPendingPeripheralID == peripheral.identifier
        cancellingPendingPeripheralID = nil
        connectTimeout?.cancel()
        connectTimeout = nil
        serviceDiscoveryTimeout?.cancel()
        serviceDiscoveryTimeout = nil
        notifyFallbackWorkItem?.cancel()
        notifyFallbackWorkItem = nil
        capabilitiesRetryWorkItem?.cancel()
        capabilitiesRetryWorkItem = nil
        closeTimeoutWorkItem?.cancel()
        closeTimeoutWorkItem = nil

        print("[\(logTag)] 断开: \(error?.localizedDescription ?? "ok")")
        finishAudioStreamLocally(reason: 0xFC)
        resetConnectionState(notifyDisconnected: true)

        guard isStarted, !isPausedForSleep, central.state == .poweredOn else {
            return
        }
        if wasCancelledByTimeout {
            // Timeout handler already transitioned to scan + connected poll.
            return
        }

        // Back off gently if consecutive ATVV handshakes failed; otherwise
        // reconnect promptly using tryDirectConnect (which finds remotes that
        // macOS already reconnected as HID and stopped advertising).
        let delay: TimeInterval = consecutiveHandshakeFailures > 0
            ? min(15.0, Double(1 << min(consecutiveHandshakeFailures, 4)))
            : 1.5
        scheduleReconnect(after: delay, reason: "disconnect-recovery")
    }
}

// MARK: - CBPeripheralDelegate

extension BLEBridge: CBPeripheralDelegate {
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard peripheral.identifier == connectedPeripheralID else { return }
        guard error == nil, let services = peripheral.services, !services.isEmpty else {
            print("[\(logTag)] 服务发现失败或无 ATVV 服务: \(error?.localizedDescription ?? "empty")")
            central.cancelPeripheralConnection(peripheral)
            return
        }
        print("[\(logTag)] 发现 \(services.count) 个 service")
        for s in services {
            let tag = s.uuid == Self.serviceUUID ? " ←ATVV" : ""
            print("[\(logTag)]   svc \(s.uuid.uuidString.prefix(8))…\(tag)")
            // Discover ALL characteristics on every service so we can also
            // see HOGP (HID-over-GATT) button channels if they exist.
            peripheral.discoverCharacteristics(nil, for: s)
        }
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didDiscoverCharacteristicsFor service: CBService,
                    error: Error?) {
        guard peripheral.identifier == connectedPeripheralID else { return }
        if let error {
            print("[\(logTag)] 特征发现失败: \(error.localizedDescription)")
            central.cancelPeripheralConnection(peripheral)
            return
        }
        guard let chars = service.characteristics else { return }
        for c in chars {
            let props = describeProperties(c.properties)
            print("[\(logTag)]   char \(c.uuid.uuidString.prefix(8)) [\(props)]")
            switch c.uuid {
            case Self.audioUUID:
                audioChar = c
                if c.isNotifying { subscribedChars.insert(c.uuid) }
                peripheral.setNotifyValue(true, for: c)
                print("[\(logTag)]   → audio subscribed; isNotifying=\(c.isNotifying)")
            case Self.commandUUID:
                commandChar = c
                print("[\(logTag)]   → command stored")
                if c.properties.contains(.notify)
                    || c.properties.contains(.indicate)
                {
                    if c.isNotifying { subscribedChars.insert(c.uuid) }
                    peripheral.setNotifyValue(true, for: c)
                    print(
                        "[\(logTag)]   → command response subscribed; " +
                        "isNotifying=\(c.isNotifying)"
                    )
                }
            case Self.controlUUID:
                controlChar = c
                if c.isNotifying { subscribedChars.insert(c.uuid) }
                peripheral.setNotifyValue(true, for: c)
                print("[\(logTag)]   → control subscribed; isNotifying=\(c.isNotifying)")
            default:
                // Auto-subscribe to any notify-capable characteristic on this
                // service — we may find button events on HOGP here.
                if c.properties.contains(.notify) || c.properties.contains(.indicate) {
                    peripheral.setNotifyValue(true, for: c)
                    print("[\(logTag)]   → auto-subscribed (notify); isNotifying=\(c.isNotifying)")
                }
            }
        }

        if service.uuid == Self.serviceUUID, commandChar != nil {
            // Wait for didUpdateNotificationStateFor to confirm CCCD writes
            // before transmitting getCapabilities. Keep a 1.0s fallback in case
            // CoreBluetooth skips the callback for an already-notifying char.
            maybeStartCapabilitiesHandshake(trigger: "chars-already-notifying")
            if !capabilitiesHandshakeScheduled {
                notifyFallbackWorkItem?.cancel()
                let expectedID = peripheral.identifier
                let fallback = DispatchWorkItem { [weak self] in
                    guard let self,
                          self.connectedPeripheralID == expectedID,
                          !self.capabilitiesReady,
                          !self.capabilitiesHandshakeScheduled
                    else { return }
                    print("[\(self.logTag)] notify 确认等待超时(1.0s)，兜底发起 ATVV 握手")
                    self.maybeStartCapabilitiesHandshake(
                        trigger: "notify-fallback",
                        forceSend: true
                    )
                }
                notifyFallbackWorkItem = fallback
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: fallback)
            }
        }
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didUpdateNotificationStateFor characteristic: CBCharacteristic,
                    error: Error?) {
        guard peripheral.identifier == connectedPeripheralID else { return }
        let shortUUID = String(characteristic.uuid.uuidString.prefix(8))
        if let error {
            let retries = (notifyRetryCounts[characteristic.uuid] ?? 0) + 1
            notifyRetryCounts[characteristic.uuid] = retries
            print(
                "[\(logTag)] notify 订阅失败 \(shortUUID) (attempt=\(retries)): " +
                "\(error.localizedDescription)"
            )
            if retries <= 3 {
                let expectedID = peripheral.identifier
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self, weak peripheral] in
                    guard let self,
                          let peripheral,
                          self.connectedPeripheralID == expectedID
                    else { return }
                    peripheral.setNotifyValue(true, for: characteristic)
                }
            } else if characteristic.uuid == Self.audioUUID
                        || characteristic.uuid == Self.controlUUID
            {
                print("[\(logTag)] 关键 ATVV notify 连续失败，断开重连")
                central.cancelPeripheralConnection(peripheral)
            }
            return
        }

        print("[\(logTag)] notify 就绪 \(shortUUID) isNotifying=\(characteristic.isNotifying)")
        if characteristic.isNotifying {
            subscribedChars.insert(characteristic.uuid)
            maybeStartCapabilitiesHandshake(trigger: "notify-ready")
        }
    }

    private func describeProperties(_ p: CBCharacteristicProperties) -> String {
        var parts: [String] = []
        if p.contains(.read) { parts.append("read") }
        if p.contains(.write) { parts.append("write") }
        if p.contains(.writeWithoutResponse) { parts.append("writeNoResp") }
        if p.contains(.notify) { parts.append("notify") }
        if p.contains(.indicate) { parts.append("indicate") }
        return parts.joined(separator: ",")
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didUpdateValueFor characteristic: CBCharacteristic,
                    error: Error?) {
        if let error {
            print("[\(logTag)] char update error: \(error.localizedDescription)")
            return
        }
        guard let data = characteristic.value else { return }
        let len = data.count
        switch characteristic.uuid {
        case Self.controlUUID:
            handleControl(data)
        case Self.commandUUID:
            // Some ATVV remotes, including X6, return capabilities on the
            // bidirectional command characteristic rather than control.
            handleControl(data)
        case Self.audioUUID:
            handleAudio(data)
        default:
            print("[\(logTag)] unexpected char update \(characteristic.uuid.uuidString.prefix(8)), \(len)B")
        }
    }

    private func handleControl(_ data: Data) {
        let ev = protocolHandler.parseControl(data)
        switch ev {
        case .startSearch:
            // If already streaming, or if START_SEARCH repeats immediately,
            // keep the current session instead of opening it twice.
            let now = Date()
            if isStreaming { return }
            if now.timeIntervalSince(lastStartSearchAt) < 0.5 { return }
            lastStartSearchAt = now
            openMicrophone()
            print("[\(logTag)] TX micOpen (debounced)")
        case .capabilities(let caps):
            completeCapabilitiesHandshake(caps, fallback: false)
        case .audioStart(let reason, let codec, let sid):
            closeTimeoutWorkItem?.cancel()
            closeTimeoutWorkItem = nil
            protocolHandler.beginAudioStream(codec: codec)
            streamID = sid
            isStreaming = true
            notifyStreaming(true)
            onAudioStarted?(reason, codec.sampleRate)
            diagFrameCount = 0
            streamFrameCount = 0
            streamSampleCount = 0
            streamPeak = 0
            streamSumSquares = 0
            streamClippedSampleCount = 0
            streamAudioSyncCount = pendingAudioSyncCount
            pendingAudioSyncCount = 0
            wavRecorder = AppStorage.recordingEnabled
                ? WavRecorder.createNext(prefix: recordingPrefix)
                : nil
            startKeepAliveTimer()
            print(
                "[\(logTag)] AUDIO_START reason=" +
                String(format: "0x%02x", reason) +
                " streamID=\(sid)"
            )
        case .audioStop(let reason):
            finishAudioStreamLocally(reason: reason)
            /*
            isStreaming = false
            protocolHandler.endAudioStream()
            notifyStreaming(false)
            levelSumSq = 0
            levelCount = 0
            levelPeak = 0
            onLevel?(-120, 0)
            diagFrameCount = 0
            stopKeepAliveTimer()
            if let w = wavRecorder {
                w.close()
                print("[WAV] closed \(w.filename)")
                wavRecorder = nil
            }
            let streamRMS = streamSampleCount > 0
                ? sqrt(Double(streamSumSquares) / Double(streamSampleCount))
                : 0
            let streamDB = streamRMS > 0
                ? 20.0 * log10(streamRMS / 32768.0)
                : -120
            print(
                "[\(logTag)] AUDIO_SUMMARY streamID=\(streamID) " +
                "frames=\(streamFrameCount) samples=\(streamSampleCount) " +
                "peak=\(streamPeak) rms=\(Int(streamRMS.rounded())) " +
                "db=\(String(format: "%.1f", streamDB)) " +
                "clipped=\(streamClippedSampleCount) syncs=\(streamAudioSyncCount)"
            )
            print("[\(logTag)] AUDIO_STOP reason=0x\(String(format: "%02x", reason))")
            */
        case .audioSync(let codec, let sequence, let pred, let stepIndex):
            protocolHandler.applyAudioSync(
                codec: codec,
                sequence: sequence,
                predictor: pred,
                stepIndex: stepIndex
            )
            if isStreaming {
                streamAudioSyncCount += 1
            } else {
                pendingAudioSyncCount += 1
            }
            print(
                "[\(logTag)] AUDIO_SYNC codec=\(codec) sequence=\(sequence) " +
                "predictor=\(pred) step=\(stepIndex) " +
                "phase=\(isStreaming ? "streaming" : "opening")"
            )
        case .micOpenError(let code):
            print("[\(logTag)] MIC_OPEN 错误: 0x\(String(format: "%04x", code))")
            onMicrophoneOpenFailed?(code)
        case .unknown(let d):
            // Capabilities-handshake uses 0x0B on the control char sometimes;
            // absorb instead of failing noisily.
            if data.first == 0x0B {
                if let caps = ATVVProtocol.parseCapabilities(data) {
                    completeCapabilitiesHandshake(caps, fallback: true)
                }
            }
            // Silently ignore other unknown events.
            _ = d
        }
    }

    private func resetStaleSessionIfNeeded() {
        guard resetSessionOnConnect, !hasResetSessionForConnection else {
            return
        }
        hasResetSessionForConnection = true
        if let close = try? protocolHandler.micCloseCommand(streamID: 0) {
            writeCommand(close)
            print("[\(logTag)] TX micClose reset")
        }
    }

    private func handleAudio(_ data: Data) {
        guard isStreaming, let frame = protocolHandler.decodeAudio(data) else { return }
        if frame.samples.isEmpty { return }
        let framePeak = frame.samples.reduce(into: 0) {
            $0 = max($0, abs(Int($1)))
        }
        let frameSumSquares = frame.samples.reduce(into: Int64(0)) {
            $0 += Int64($1) * Int64($1)
        }
        streamFrameCount += 1
        streamSampleCount += frame.samples.count
        streamPeak = max(streamPeak, framePeak)
        streamSumSquares += frameSumSquares
        streamClippedSampleCount += frame.samples.reduce(into: 0) {
            if abs(Int($1)) >= 32_760 { $0 += 1 }
        }
        if streamFrameCount == 1 || streamFrameCount.isMultiple(of: 200) {
            print(
                "[\(logTag)] AUDIO_FRAMES count=\(streamFrameCount) " +
                "samples=\(streamSampleCount) recentPeak=\(framePeak)"
            )
        }

        // Diagnostic: dump first few raw bytes & first few decoded samples
        if Self.diagnosticsEnabled, diagFrameCount < 5 {
            let rawHex = data.prefix(16).map { String(format: "%02X", $0) }.joined(separator: " ")
            let samHex = frame.samples.prefix(8).map { String($0) }.joined(separator: ",")
            print("[AUDIO-DIAG] frame#\(diagFrameCount) raw[\(rawHex)] decoded[\(samHex)]")
            diagFrameCount += 1
        }

        // Optional developer-only recording. Production builds never create
        // a WAV because `recordingEnabled` is false.
        if let w = wavRecorder {
            w.appendSamples(frame.samples)
            w.appendRawBytes(data)
        }

        AudioPipe.shared.feed(samples: frame.samples)
        let needsLevel = onLevel != nil || Self.diagnosticsEnabled
        if needsLevel {
            levelSumSq += frame.samples.reduce(into: 0) {
                $0 += Int64($1) * Int64($1)
            }
            levelCount += frame.samples.count
            levelPeak = max(
                levelPeak,
                frame.samples.map { Int(abs(Int($0))) }.max() ?? 0
            )
        }
        if needsLevel, Date().timeIntervalSince(levelLogAt) >= 0.1 {
            let rms = levelCount > 0 ? sqrt(Double(levelSumSq) / Double(levelCount)) : 0
            let peak = levelPeak
            let db = rms > 0 ? 20.0 * log10(rms / 32768.0) : -120
            let bar = meterBar(level: db)
            if Self.diagnosticsEnabled {
                print(String(format: "[LVL] %@ ATVV rms=%.0f peak=%d  %.0f dBFS",
                             bar, rms, peak, db))
            }
            onLevel?(db, peak)
            levelSumSq = 0
            levelCount = 0
            levelPeak = 0
            levelLogAt = Date()
        }
    }

    /// Convert dBFS to a tiny ASCII bar for at-a-glance logs.
    private func meterBar(level: Double) -> String {
        let clamped = max(-60, min(0, level))
        let n = (clamped + 60) / 6   // 0..10 segments
        return "[" + String(repeating: "▓", count: Int(n)) +
                     String(repeating: "░", count: 10 - Int(n)) + "]"
    }
}
