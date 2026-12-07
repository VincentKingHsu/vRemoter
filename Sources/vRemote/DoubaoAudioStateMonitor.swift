import AppKit
import Carbon
import CoreAudio
import Foundation

/// Reads the input-method's real CoreAudio capture state.
///
/// This is deliberately independent from the remote-button state machine.
/// `kAudioProcessPropertyIsRunningInput` is the source of truth for whether
/// Doubao is currently recording, and `kAudioProcessPropertyDevices` tells us
/// which input device it actually opened.
final class DoubaoAudioStateMonitor {
    enum State: String {
        case unavailable
        case inactive
        case active
    }

    struct Snapshot: Equatable {
        let state: State
        let pid: pid_t?
        let processObjectID: AudioObjectID?
        let inputDeviceIDs: [AudioDeviceID]
        let inputDeviceNames: [String]

        var isRecording: Bool { state == .active }

        var deviceSummary: String {
            inputDeviceNames.isEmpty
                ? "无"
                : inputDeviceNames.joined(separator: "、")
        }
    }

    private static let targetDeviceName = "vRemoteDr 2ch"

    /// Whether the macOS 14.2+ per-process capture API actually works on this
    /// system. The constants are present in older SDKs, but on macOS 13 the
    /// queries fail, so this is probed once against our own process.
    static let processAudioAPISupported: Bool = {
        let objectID = processObject(
            for: ProcessInfo.processInfo.processIdentifier
        )
        guard objectID != kAudioObjectUnknown else { return false }
        return uint32Property(
            object: objectID,
            selector: kAudioProcessPropertyIsRunningInput,
            scope: kAudioObjectPropertyScopeGlobal
        ) != nil
    }()

    /// Compatibility mode drives the voice session purely from remote and
    /// keyboard trigger events, because per-process capture detection is
    /// unavailable (macOS < 14.2). An explicit user default overrides the
    /// runtime probe.
    static var sessionCompatibilityActive: Bool {
        if UserDefaults.standard.object(forKey: AppStorage.voiceCompatibilityKey) != nil {
            return UserDefaults.standard.bool(forKey: AppStorage.voiceCompatibilityKey)
        }
        return !processAudioAPISupported
    }

    /// One CoreAudio process object per monitored input-method bundle ID.
    private struct Binding {
        let pid: pid_t
        let objectID: AudioObjectID
    }

    private let configuredHostProvider: () -> VoiceInputHost
    private let currentInputSourceProvider: () -> String?
    private let isBundleRunningProvider: (String) -> Bool

    private var started = false
    private var bindings = [String: Binding]()
    private var monitoredBundleIDs = [String]()
    private var lastSnapshot: Snapshot?
    private var compatPollTimer: Timer?
    private var inputSourceObserver: NSObjectProtocol?
    private var lastAutomaticAdoptedBundleID: String?

    init(
        configuredHost: @escaping () -> VoiceInputHost = { AppStorage.voiceInputHost },
        currentInputSource: @escaping () -> String? = {
            DoubaoAudioStateMonitor.currentInputSourceBundleID()
        },
        isBundleRunning: @escaping (String) -> Bool = { bundleID in
            NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
                .contains { !$0.isTerminated }
        }
    ) {
        self.configuredHostProvider = configuredHost
        self.currentInputSourceProvider = currentInputSource
        self.isBundleRunningProvider = isBundleRunning
    }

    /// Bundle ID of the input method that produced the current snapshot, when
    /// one is bound. Used for diagnostics and for the status line.
    private(set) var activeHostBundleID: String?

    var activeHostTitle: String? {
        activeHostBundleID.flatMap(VoiceInputHost.title(forBundleID:))
    }

    var onSnapshotChanged: ((Snapshot) -> Void)?

    /// Compatibility + automatic mode: the current input source switched to a
    /// supported input method. The app should adopt that host's trigger key
    /// and style, without changing the user's `automatic` selection.
    var onAutomaticHostAdopted: ((VoiceInputHost) -> Void)?

    private lazy var processListListener: AudioObjectPropertyListenerBlock = {
        [weak self] _, _ in
        DispatchQueue.main.async {
            self?.refreshBindingAndPublish(force: false)
        }
    }

    private lazy var inputStateListener: AudioObjectPropertyListenerBlock = {
        [weak self] _, _ in
        DispatchQueue.main.async {
            self?.publishCurrentSnapshot(force: false)
        }
    }

    func start() {
        guard !started else { return }
        started = true

        inputSourceObserver = DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name(
                kTISNotifySelectedKeyboardInputSourceChanged as String
            ),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self, self.started else { return }
            self.syncTriggerToCurrentInputSource()
            if Self.sessionCompatibilityActive {
                self.publishCurrentSnapshot(force: false)
            } else {
                self.refreshBindingAndPublish(force: false)
            }
        }

        guard !Self.sessionCompatibilityActive else {
            print(
                "[DOUBAO-STATE] 兼容模式：进程级 CoreAudio 检测不可用，" +
                "改为输入法进程存在性 + 按键事件驱动"
            )
            let timer = Timer(timeInterval: 2.0, repeats: true) { [weak self] _ in
                DispatchQueue.main.async {
                    self?.publishCurrentSnapshot(force: false)
                }
            }
            RunLoop.main.add(timer, forMode: .common)
            compatPollTimer = timer
            publishCurrentSnapshot(force: true)
            return
        }

        var address = Self.processListAddress
        let status = AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            .main,
            processListListener
        )
        if status != noErr {
            print("[DOUBAO-STATE] 无法监听音频进程列表: \(Self.describe(status))")
        }
        syncTriggerToCurrentInputSource()
        refreshBindingAndPublish(force: true)
    }

    func stop() {
        guard started else { return }
        started = false
        compatPollTimer?.invalidate()
        compatPollTimer = nil
        if let inputSourceObserver {
            DistributedNotificationCenter.default().removeObserver(inputSourceObserver)
            self.inputSourceObserver = nil
        }
        unbindAll()

        var address = Self.processListAddress
        AudioObjectRemovePropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            .main,
            processListListener
        )
        lastSnapshot = nil
    }

    /// Synchronous pre-event snapshot. The trigger event tap calls this before
    /// the key event reaches the input method, so the returned value is the old
    /// state that the trigger press is about to toggle.
    func snapshotNow() -> Snapshot {
        if Self.sessionCompatibilityActive {
            return readCompatSnapshot()
        }
        refreshBindingsIfNeeded()
        return readCurrentSnapshot()
    }

    private func refreshBindingAndPublish(force: Bool) {
        refreshBindingsIfNeeded()
        publishCurrentSnapshot(force: force)
    }

    private func refreshBindingsIfNeeded() {
        let wanted = configuredHostProvider().bundleIDs
        if wanted != monitoredBundleIDs {
            print("[DOUBAO-STATE] 监听目标变更 \(monitoredBundleIDs) → \(wanted)")
            unbindAll()
            monitoredBundleIDs = wanted
        }

        var live = Set<String>()
        for bundleID in monitoredBundleIDs {
            guard let app = NSRunningApplication.runningApplications(
                withBundleIdentifier: bundleID
            ).first(where: { !$0.isTerminated }) else { continue }

            let pid = app.processIdentifier
            let objectID = Self.processObject(for: pid)
            guard objectID != kAudioObjectUnknown else { continue }

            live.insert(bundleID)
            if let existing = bindings[bundleID] {
                if existing.objectID == objectID { continue }
                removeListeners(for: existing.objectID)
            }
            addListeners(for: objectID)
            bindings[bundleID] = Binding(pid: pid, objectID: objectID)
            print(
                "[DOUBAO-STATE] 已绑定 \(bundleID) pid=\(pid) " +
                "audioProcess=\(objectID)"
            )
        }

        for (bundleID, binding) in bindings where !live.contains(bundleID) {
            removeListeners(for: binding.objectID)
            bindings.removeValue(forKey: bundleID)
            print("[DOUBAO-STATE] 已解绑 \(bundleID)")
        }
    }

    private func addListeners(for objectID: AudioObjectID) {
        var runningAddress = Self.runningInputAddress
        let runningStatus = AudioObjectAddPropertyListenerBlock(
            objectID,
            &runningAddress,
            .main,
            inputStateListener
        )

        var devicesAddress = Self.inputDevicesAddress
        let devicesStatus = AudioObjectAddPropertyListenerBlock(
            objectID,
            &devicesAddress,
            .main,
            inputStateListener
        )

        if runningStatus != noErr || devicesStatus != noErr {
            print(
                "[DOUBAO-STATE] 监听注册异常 " +
                "\(Self.describe(runningStatus))/\(Self.describe(devicesStatus))"
            )
        }
    }

    private func removeListeners(for objectID: AudioObjectID) {
        var runningAddress = Self.runningInputAddress
        AudioObjectRemovePropertyListenerBlock(
            objectID,
            &runningAddress,
            .main,
            inputStateListener
        )
        var devicesAddress = Self.inputDevicesAddress
        AudioObjectRemovePropertyListenerBlock(
            objectID,
            &devicesAddress,
            .main,
            inputStateListener
        )
    }

    private func unbindAll() {
        for binding in bindings.values {
            removeListeners(for: binding.objectID)
        }
        bindings.removeAll()
        activeHostBundleID = nil
    }

    private func publishCurrentSnapshot(force: Bool) {
        guard started else { return }
        let snapshot = readCurrentSnapshot()
        guard force || snapshot != lastSnapshot else { return }
        lastSnapshot = snapshot
        print(
            "[DOUBAO-STATE] state=\(snapshot.state.rawValue) " +
            "pid=\(snapshot.pid.map(String.init) ?? "-") " +
            "devices=\(snapshot.deviceSummary)"
        )
        if snapshot.isRecording,
           !snapshot.inputDeviceNames.contains(Self.targetDeviceName)
        {
            print(
                "[DOUBAO-STATE] 警告：\(activeHostTitle ?? "输入法")正在录音，" +
                "但实际输入不是 \(Self.targetDeviceName)"
            )
        }
        onSnapshotChanged?(snapshot)
    }

    private func readCurrentSnapshot() -> Snapshot {
        if Self.sessionCompatibilityActive {
            return readCompatSnapshot()
        }

        guard !bindings.isEmpty else {
            activeHostBundleID = nil
            return emptySnapshot(state: .unavailable)
        }

        // Adopt whichever host is genuinely recording. Iterating in configured
        // order keeps the choice stable when several hosts are merely idle.
        var idle: (String, Binding, [AudioDeviceID])?
        for bundleID in monitoredBundleIDs {
            guard let binding = bindings[bundleID] else { continue }
            guard let running = Self.uint32Property(
                object: binding.objectID,
                selector: kAudioProcessPropertyIsRunningInput,
                scope: kAudioObjectPropertyScopeGlobal
            ) else { continue }

            let deviceIDs = Self.objectListProperty(
                object: binding.objectID,
                selector: kAudioProcessPropertyDevices,
                scope: kAudioObjectPropertyScopeInput
            )

            if running != 0 {
                activeHostBundleID = bundleID
                return Snapshot(
                    state: .active,
                    pid: binding.pid,
                    processObjectID: binding.objectID,
                    inputDeviceIDs: deviceIDs,
                    inputDeviceNames: deviceIDs.map(Self.deviceName)
                )
            }
            if idle == nil { idle = (bundleID, binding, deviceIDs) }
        }

        guard let (bundleID, binding, deviceIDs) = idle else {
            activeHostBundleID = nil
            return emptySnapshot(state: .unavailable)
        }

        activeHostBundleID = bundleID
        return Snapshot(
            state: .inactive,
            pid: binding.pid,
            processObjectID: binding.objectID,
            inputDeviceIDs: deviceIDs,
            inputDeviceNames: deviceIDs.map(Self.deviceName)
        )
    }

    /// Compatibility snapshot: on systems without the per-process capture API,
    /// "ready" can only mean the input-method process is alive. Whether it is
    /// actually capturing is unknowable, so the state machine must never use
    /// `.inactive` to close an open session.
    ///
    /// In `automatic` mode the host that matters is the input method the user
    /// is actually typing with, so the current keyboard input source is
    /// consulted first instead of always binding the first configured host.
    private func readCompatSnapshot() -> Snapshot {
        let configuredHost = configuredHostProvider()
        let inputSourceBundleID = currentInputSourceProvider()
        for bundleID in Self.preferredBundleIDs(
            for: configuredHost,
            currentInputSource: inputSourceBundleID
        ) {
            guard let app = NSRunningApplication.runningApplications(
                withBundleIdentifier: bundleID
            ).first(where: { !$0.isTerminated }) else { continue }
            if activeHostBundleID != bundleID {
                print(
                    "[DOUBAO-STATE] 兼容模式绑定输入法 host=\(bundleID) " +
                    "inputSource=\(inputSourceBundleID ?? "未知")"
                )
            }

            // Automatic mode must follow the input method the user actually
            // switched to. Adopting its defaults here keeps the trigger key,
            // trigger style and host binding in sync. Explicit host choices
            // and plain keyboard layouts are left alone.
            if let adopted = VoiceInputHost.automaticAdoption(
                configured: configuredHost,
                detectedBundleID: bundleID,
                inputSourceBundleID: inputSourceBundleID,
                lastAdoptedBundleID: lastAutomaticAdoptedBundleID
            ) {
                lastAutomaticAdoptedBundleID = bundleID
                print(
                    "[DOUBAO-STATE] 自动检测切换输入法 → \(adopted.title)，" +
                    "同步触发键/触发方式"
                )
                onAutomaticHostAdopted?(adopted)
            }

            if bundleID == VoiceInputHost.weType.bundleIDs.first,
               configuredHost != .automatic,
               AppStorage.inputTriggerKey != .function
            {
                print(
                    "[DOUBAO-STATE] ⚠️ 当前输入法为微信输入法，" +
                    "但触发键仍是 \(AppStorage.inputTriggerKey.title)；" +
                    "微信输入法只响应 Fn，且需要系统默认输入设备为 vRemoteDr 2ch"
                )
            }
            activeHostBundleID = bundleID
            return Snapshot(
                state: .inactive,
                pid: app.processIdentifier,
                processObjectID: nil,
                inputDeviceIDs: [],
                inputDeviceNames: []
            )
        }
        activeHostBundleID = nil
        return emptySnapshot(state: .unavailable)
    }

    /// Configured hosts, with the currently selected input source moved first
    /// when `automatic` mode covers it.
    static func preferredBundleIDs(
        for host: VoiceInputHost,
        currentInputSource: String? = currentInputSourceBundleID()
    ) -> [String] {
        let configured = host.bundleIDs
        guard host == .automatic,
              let current = currentInputSource,
              configured.contains(current)
        else { return configured }
        return [current] + configured.filter { $0 != current }
    }

    /// Clears cached automatic-adoption state after the user changes
    /// `voiceInputHost` (for example, switching from a fixed host back into
    /// `automatic`), then re-evaluates the active input source immediately.
    func handleVoiceInputHostChanged() {
        lastAutomaticAdoptedBundleID = nil
        if configuredHostProvider() == .automatic {
            syncTriggerToCurrentInputSource()
        }
        guard started else { return }
        if Self.sessionCompatibilityActive {
            publishCurrentSnapshot(force: false)
        } else {
            refreshBindingAndPublish(force: false)
        }
    }

    /// Called by the coordinator at the exact moment a voice session opens.
    /// Reads the live input source (never the 2s poll cache) and adopts the
    /// matching host's trigger before the first synthetic key is emitted.
    /// A plain keyboard layout is reported but never changes the trigger.
    func syncTriggerToCurrentInputSource() {
        guard configuredHostProvider() == .automatic else { return }

        let inputSource = currentInputSourceProvider()
        let detected = Self.preferredBundleIDs(
            for: .automatic,
            currentInputSource: inputSource
        ).first(where: isBundleRunningProvider)

        guard let detected else { return }
        if let adopted = VoiceInputHost.automaticAdoption(
            configured: .automatic,
            detectedBundleID: detected,
            inputSourceBundleID: inputSource,
            lastAdoptedBundleID: lastAutomaticAdoptedBundleID
        ) {
            lastAutomaticAdoptedBundleID = detected
            print(
                "[DOUBAO-STATE] 触发瞬间同步输入法 → \(adopted.title) " +
                "(inputSource=\(inputSource ?? "未知"))"
            )
            onAutomaticHostAdopted?(adopted)
            return
        }

        // The input source is a plain layout (ABC/U.S.) or the running host
        // does not match it. Keep the last usable trigger but make the
        // limitation explicit in the log; the menu bar warns as well.
        if let inputSource,
           VoiceInputHost.host(forBundleID: inputSource) == nil
        {
            print(
                "[DOUBAO-STATE] ⚠️ 当前输入源 \(inputSource) " +
                "不支持语音键触发，沿用上次的触发键/方式"
            )
        }
    }

    /// Bundle ID of the keyboard input source the user is currently typing
    /// with, or nil when it cannot be determined.
    static func currentInputSourceBundleID() -> String? {
        guard let source = TISCopyCurrentKeyboardInputSource()?
            .takeRetainedValue(),
            let pointer = TISGetInputSourceProperty(source, kTISPropertyBundleID)
        else { return nil }
        return Unmanaged<CFString>.fromOpaque(pointer).takeUnretainedValue()
            as String
    }

    private func emptySnapshot(state: State) -> Snapshot {
        Snapshot(
            state: state,
            pid: nil,
            processObjectID: nil,
            inputDeviceIDs: [],
            inputDeviceNames: []
        )
    }

    private static func processObject(for pid: pid_t) -> AudioObjectID {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var qualifier = pid
        var result = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = withUnsafePointer(to: &qualifier) { qualifierPointer in
            AudioObjectGetPropertyData(
                AudioObjectID(kAudioObjectSystemObject),
                &address,
                UInt32(MemoryLayout<pid_t>.size),
                qualifierPointer,
                &size,
                &result
            )
        }
        return status == noErr ? result : AudioObjectID(kAudioObjectUnknown)
    }

    private static func uint32Property(
        object: AudioObjectID,
        selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope
    ) -> UInt32? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioObjectGetPropertyData(
            object,
            &address,
            0,
            nil,
            &size,
            &value
        )
        return status == noErr ? value : nil
    }

    private static func objectListProperty(
        object: AudioObjectID,
        selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope
    ) -> [AudioObjectID] {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(
            object,
            &address,
            0,
            nil,
            &size
        ) == noErr, size > 0 else { return [] }

        var values = [AudioObjectID](
            repeating: 0,
            count: Int(size) / MemoryLayout<AudioObjectID>.size
        )
        guard AudioObjectGetPropertyData(
            object,
            &address,
            0,
            nil,
            &size,
            &values
        ) == noErr else { return [] }
        return values
    }

    private static func deviceName(_ deviceID: AudioDeviceID) -> String {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioObjectPropertyName,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var value: CFString = "未知设备" as CFString
        var size = UInt32(MemoryLayout<CFString>.size)
        let status = withUnsafeMutablePointer(to: &value) { pointer in
            AudioObjectGetPropertyData(
                deviceID,
                &address,
                0,
                nil,
                &size,
                pointer
            )
        }
        return status == noErr ? value as String : "设备 \(deviceID)"
    }

    private static func describe(_ status: OSStatus) -> String {
        status == noErr ? "OK" : String(status)
    }

    private static var processListAddress: AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
    }

    private static var runningInputAddress: AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyIsRunningInput,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
    }

    private static var inputDevicesAddress: AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyDevices,
            mScope: kAudioObjectPropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
    }
}
