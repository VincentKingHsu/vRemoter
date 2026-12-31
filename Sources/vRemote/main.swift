// vRemote for macOS.
//
// 1. Supported remote voice key → matching Option toggle semantics
// 2. Remote ATVV + Mac microphone → aligned mix → vRemoteDr 2ch → Doubao
// 3. A physical Mac Option key controls the same remote microphone session
//
// macOS-only. Requires:
//   * X6, Chromecast or Siri Remote (A2540) paired in System Settings → Bluetooth
//   * Accessibility permission (System Settings → Privacy & Security →
//     Accessibility) for Option observation and Search suppression
//   * vRemoteDriver.driver installed and visible as vRemoteDr 2ch in
//     System Settings → Sound → Input/Output
//   * Doubao IME configured for Option-as-voice-mode trigger
//
// Run the development app via Start-vRemoter-Dev.command for app-scoped permissions.
// Quit:  menu bar icon → 退出, or Ctrl+C

import AppKit
import CoreGraphics
import Darwin
import Foundation

// MARK: - Menu bar UI

final class AppController: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private var headerLabel: NSMenuItem!
    private var launchAtLoginItem: NSMenuItem!
    private var loggingToggleItem: NSMenuItem!
    private var logSizeItem: NSMenuItem!
    private var recordingToggleItem: NSMenuItem!
    private var recordingSizeItem: NSMenuItem!
    private var languageItems: [AppLanguage: NSMenuItem] = [:]

    private var connections = RemoteConnections()

    private var lastVoiceRemote: VoiceRemoteID?

    private let x6 = X6HIDBridge()
    private let chromecastHID = ChromecastRemoteHIDBridge()
    private let siriHID = SiriRemoteHIDBridge()
    private let x6SearchSuppressor = X6SearchSuppressor()
    private let doubaoAudioState = DoubaoAudioStateMonitor()
    private lazy var x6Session = X6SessionCoordinator(
        doubaoState: doubaoAudioState
    )
    private let debugWindow = DebugWindowController()
    private let updateWindow = UpdateWindowController()
    private let x6BLE = BLEBridge(
        nameHint: "X6-Remote",
        savedUUIDFilename: "x6-uuid.txt",
        recordingPrefix: "x6-voice",
        logTag: "X6-BLE",
        resetSessionOnConnect: true
    )
    private let chromecastBLE = BLEBridge(
        nameHint: "Chromecast Remote",
        savedUUIDFilename: "chromecast-remote-uuid.txt",
        recordingPrefix: "chromecast-remote-voice",
        logTag: "CAST-BLE",
        resetSessionOnConnect: true
    )

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        AppStorage.prepare()
        AppAnalytics.configure()
        // Keep one continuous diagnostic history while X6 is being tuned.
        // Log.swift rotates at 5 MB; only the explicit menu action clears it.
        Log.setEnabled(true)
        #if DEBUG
        let appVersion = BuildVersion.label
        print("[PERMISSIONS] pid=\(ProcessInfo.processInfo.processIdentifier) bundle=\(Bundle.main.bundleIdentifier ?? "unbundled") path=\(Bundle.main.bundlePath)")
        if Bundle.main.bundleIdentifier == nil {
            print("[PERMISSIONS] 未打包的进程可能沿用终端权限。请通过 Start-vRemoter-Dev.command 打开 vRemote Dev.app。")
        }
        #else
        let appVersion = BuildVersion.current
        #endif
        print("[APP] ===== vRemoter \(appVersion) started =====")

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let statusImage = LogoAsset.image.copy() as? NSImage
        statusImage?.size = NSSize(width: 18, height: 18)
        statusItem.button?.image = statusImage
        statusItem.button?.imagePosition = .imageOnly
        statusItem.button?.title = ""
        NSApp.applicationIconImage = LogoAsset.image

        let menu = NSMenu()
        menu.delegate = self
        let header = NSMenuItem(
            title: L10n.text("状态 · 启动中", "Status · Starting"),
            action: nil,
            keyEquivalent: ""
        )
        header.isEnabled = false
        menu.addItem(header)
        headerLabel = header

        let launch = NSMenuItem(
            title: L10n.text("登录时自动启动", "Launch at login"),
            action: #selector(toggleLaunchAtLogin),
            keyEquivalent: ""
        )
        launch.target = self
        menu.addItem(launch)
        launchAtLoginItem = launch

        menu.addItem(.separator())
        menu.addItem(makeControlMenu())
        menu.addItem(makeLogMenu())
        menu.addItem(makeRecordingMenu())
        menu.addItem(makeLanguageMenu())

        menu.addItem(.separator())
        let updates = NSMenuItem(
            title: L10n.text("版本与更新…", "Version & Updates…"),
            action: #selector(openVersionUpdates),
            keyEquivalent: ""
        )
        updates.target = self
        menu.addItem(updates)

        let donation = NSMenuItem(
            title: L10n.text("打赏", "Buy me a coffee"),
            action: #selector(openDonation),
            keyEquivalent: ""
        )
        donation.target = self
        menu.addItem(donation)

        menu.addItem(.separator())
        let quit = NSMenuItem(
            title: L10n.text("退出", "Quit"),
            action: #selector(quit),
            keyEquivalent: "q"
        )
        quit.target = self
        menu.addItem(quit)
        statusItem.menu = menu
        refreshMenuState()
        wireDebugWindow()

        // X6 HID observation and ATVV audio are independent connections.
        x6.onConnectionChanged = { [weak self] connected in
            self?.connections.x6.hid = connected
            AppAnalytics.signal(
                connected ? "Remote.HID.connected" : "Remote.HID.disconnected"
            )
            self?.updateStatus()
        }
        // X6 does not emit a dependable HID edge on its first short press.
        // HID remains observation/search-suppression only; immediate voice
        // session control comes from AUDIO_START/AUDIO_STOP below.
        x6.onShortPress = { [weak self] in
            self?.x6Session.remoteHIDShortPress()
        }
        x6.onLongPressEnded = { [weak self] in
            self?.x6Session.remoteHIDLongPressEnded()
        }
        x6.onNativeSearchEdge = { [weak self] in
            self?.x6SearchSuppressor.arm()
        }
        x6SearchSuppressor.onTriggerDownObserved = { [weak self] synthetic in
            self?.x6Session.triggerDownObserved(isSynthetic: synthetic)
        }
        x6SearchSuppressor.onTriggerUpObserved = { [weak self] synthetic in
            self?.x6Session.triggerUpObserved(isSynthetic: synthetic)
        }
        x6BLE.onConnectionChanged = { [weak self] connected in
            self?.connections.x6.ble = connected
            AppAnalytics.signal(
                connected ? "Remote.BLE.connected" : "Remote.BLE.disconnected"
            )
            if !connected {
                self?.connections.x6.streaming = false
                self?.x6Session.remoteDisconnected(.x6)
            }
            self?.updateStatus()
        }
        x6BLE.onVoiceReadinessChanged = { [weak self] ready in
            self?.connections.x6.voiceReady = ready
            self?.updateStatus()
        }
        x6BLE.onStreamingChanged = { [weak self] streaming, _ in
            self?.connections.x6.streaming = streaming
            AppAnalytics.signal(streaming ? "Voice.started" : "Voice.stopped")
            self?.updateStatus()
        }
        x6BLE.onAudioStarted = { [weak self] reason, _ in
            self?.lastVoiceRemote = .x6
            self?.x6Session.remoteAudioStarted(
                remote: .x6,
                reason: reason
            )
        }
        x6BLE.onAudioStopped = { [weak self] reason in
            self?.x6Session.remoteAudioStopped(remote: .x6, reason: reason)
        }
        x6BLE.onMicrophoneOpenFailed = { [weak self] code in
            self?.x6Session.remoteMicrophoneOpenFailed(
                remote: .x6,
                code: code
            )
        }
        x6BLE.onLevel = { [weak self] db, _ in
            guard AudioPipe.shared.isRemoteInputEnabled else { return }
            self?.debugWindow.updateRemoteLevel(db)
        }
        chromecastHID.onConnectionChanged = { [weak self] connected in
            self?.connections.chromecast.hid = connected
            AppAnalytics.signal(
                connected
                    ? "Remote.Chromecast.HID.connected"
                    : "Remote.Chromecast.HID.disconnected"
            )
            self?.updateStatus()
        }
        chromecastBLE.onConnectionChanged = { [weak self] connected in
            self?.connections.chromecast.ble = connected
            AppAnalytics.signal(
                connected
                    ? "Remote.Chromecast.BLE.connected"
                    : "Remote.Chromecast.BLE.disconnected"
            )
            if !connected {
                self?.connections.chromecast.streaming = false
                self?.x6Session.remoteDisconnected(.chromecast)
            }
            self?.updateStatus()
        }
        chromecastBLE.onVoiceReadinessChanged = { [weak self] ready in
            self?.connections.chromecast.voiceReady = ready
            self?.updateStatus()
        }
        chromecastBLE.onStreamingChanged = { [weak self] streaming, _ in
            self?.connections.chromecast.streaming = streaming
            AppAnalytics.signal(
                streaming
                    ? "Voice.Chromecast.started"
                    : "Voice.Chromecast.stopped"
            )
            self?.updateStatus()
        }
        chromecastBLE.onAudioStarted = { [weak self] reason, _ in
            self?.lastVoiceRemote = .chromecast
            self?.x6Session.remoteAudioStarted(
                remote: .chromecast,
                reason: reason,
                supportsPhysicalHoldGesture: true
            )
        }
        chromecastBLE.onAudioStopped = { [weak self] reason in
            self?.x6Session.remoteAudioStopped(
                remote: .chromecast,
                reason: reason
            )
        }
        chromecastBLE.onMicrophoneOpenFailed = { [weak self] code in
            self?.x6Session.remoteMicrophoneOpenFailed(
                remote: .chromecast,
                code: code
            )
        }
        chromecastBLE.onLevel = { [weak self] db, _ in
            guard AudioPipe.shared.isRemoteInputEnabled else { return }
            self?.debugWindow.updateRemoteLevel(db)
        }
        siriHID.onConnectionChanged = { [weak self] state in
            self?.connections.siriRemote = state
            self?.updateStatus()
        }
        siriHID.onVoiceChanged = { [weak self] isDown in
            self?.x6Session.siriButtonChanged(
                isDown: isDown, macInputEnabled: AudioPipe.shared.isMacInputEnabled
            )
        }
        siriHID.onVoiceCancelled = { [weak self] in
            self?.x6Session.cancelSiriSession()
        }
        x6Session.preferredRemoteProvider = { [weak self] in
            self?.preferredVoiceRemote()
        }
        x6Session.onMicrophoneCloseRequested = { [weak self] in
            self?.closeAllRemoteMicrophones()
        }
        x6Session.onMicrophoneOpenRequested = {
            [weak self] remote, bypassDebounce in
            guard AudioPipe.shared.isRemoteInputEnabled else {
                print("[AUDIO] 遥控器未勾选，跳过主动开麦")
                return .unavailable
            }
            return self?.openRemoteMicrophone(
                remote,
                bypassDebounce: bypassDebounce
            ) ?? .unavailable
        }
        x6Session.onStateChanged = { [weak self] status in
            self?.headerLabel.title = "状态 · \(status)"
            self?.updateStatus()
        }
        x6Session.start()
        x6SearchSuppressor.start()
        x6.start()
        x6BLE.start()
        chromecastHID.start()
        chromecastBLE.start()
        #if VR_DEV_MOUSE
        SiriRemoteMouse.shared.bridge = siriHID
        #if VR_DEV_VOICE
        SiriRemoteVoice.shared.bridge = siriHID
        SiriRemoteVoice.shared.coordinator = x6Session
        SiriRemoteVoice.shared.mixerInFront = { [weak self] in self?.debugWindow.siriMixerInFront == true }
        SiriRemoteVoice.shared.onActivityChanged = { [weak self] in self?.updateStatus() }
        #endif
        #endif
        siriHID.start()

        // Start the loopback engine eagerly so device binding is verified
        // before the first BLE audio packet arrives.
        _ = AudioPipe.shared
        AudioPipe.shared.onMacLevel = { [weak self] db in
            self?.debugWindow.updateMacLevel(db)
        }
        AudioPipe.shared.onRouteChanged = { [weak self] _ in
            self?.updateStatus()
        }

        DispatchQueue.main.async { [weak self] in
            self?.debugWindow.show()
        }
        if CommandLine.arguments.contains("--purchase-demo") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                self?.debugWindow.showPurchase()
            }
        } else if CommandLine.arguments.contains("--update-available-demo") {
            print("[UPDATE] update-available demo requested")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                self?.updateWindow.showDemoUpdate()
            }
        } else if CommandLine.arguments.contains("--update-current-demo") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                self?.updateWindow.showUpToDateDemo()
            }
        } else if CommandLine.arguments.contains("--updates-window-demo") {
            print("[UPDATE] updates-window demo requested")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                self?.updateWindow.show()
            }
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self] in
                self?.updateWindow.checkAutomatically()
            }
        }
    }

    func menuWillOpen(_ menu: NSMenu) {
        refreshMenuState()
    }

    private func makeLogMenu() -> NSMenuItem {
        let root = NSMenuItem(title: L10n.text("日志", "Logs"), action: nil, keyEquivalent: "")
        let submenu = NSMenu(title: L10n.text("日志", "Logs"))

        let toggle = NSMenuItem(
            title: L10n.text("记录日志", "Record logs"),
            action: #selector(toggleLogging),
            keyEquivalent: ""
        )
        toggle.target = self
        submenu.addItem(toggle)
        loggingToggleItem = toggle

        let size = NSMenuItem(title: L10n.text("占用 · 0 字节", "Size · 0 bytes"), action: nil, keyEquivalent: "")
        size.isEnabled = false
        submenu.addItem(size)
        logSizeItem = size

        let refresh = NSMenuItem(
            title: L10n.text("刷新占用大小", "Refresh size"),
            action: #selector(refreshStorageSizes),
            keyEquivalent: ""
        )
        refresh.target = self
        submenu.addItem(refresh)

        let open = NSMenuItem(
            title: L10n.text("打开日志文件夹", "Open logs folder"),
            action: #selector(openLogFolder),
            keyEquivalent: ""
        )
        open.target = self
        submenu.addItem(open)

        let clear = NSMenuItem(
            title: L10n.text("清空日志", "Clear logs"),
            action: #selector(clearLog),
            keyEquivalent: ""
        )
        clear.target = self
        submenu.addItem(clear)

        root.submenu = submenu
        return root
    }

    private func makeControlMenu() -> NSMenuItem {
        let root = NSMenuItem(title: L10n.text("控制台", "Console"), action: nil, keyEquivalent: "")
        let submenu = NSMenu(title: L10n.text("控制台", "Console"))

        let open = NSMenuItem(
            title: L10n.text("打开前台控制台", "Open console"),
            action: #selector(openDebugWindow),
            keyEquivalent: ""
        )
        open.target = self
        submenu.addItem(open)

        let stop = NSMenuItem(
            title: L10n.text("关闭麦克风", "Stop microphone"),
            action: #selector(stopMicrophone),
            keyEquivalent: ""
        )
        stop.target = self
        submenu.addItem(stop)

        let restart = NSMenuItem(
            title: L10n.text("重启 App", "Restart app"),
            action: #selector(restartApp),
            keyEquivalent: ""
        )
        restart.target = self
        submenu.addItem(restart)

        root.submenu = submenu
        return root
    }

    private func makeRecordingMenu() -> NSMenuItem {
        let root = NSMenuItem(title: L10n.text("调试录音", "Debug recordings"), action: nil, keyEquivalent: "")
        let submenu = NSMenu(title: L10n.text("调试录音", "Debug recordings"))

        let toggle = NSMenuItem(
            title: L10n.text("保存 WAV 与原始数据", "Save WAV and raw data"),
            action: #selector(toggleRecording),
            keyEquivalent: ""
        )
        toggle.target = self
        submenu.addItem(toggle)
        recordingToggleItem = toggle

        let size = NSMenuItem(title: L10n.text("占用 · 0 字节", "Size · 0 bytes"), action: nil, keyEquivalent: "")
        size.isEnabled = false
        submenu.addItem(size)
        recordingSizeItem = size

        let refresh = NSMenuItem(
            title: L10n.text("刷新占用大小", "Refresh size"),
            action: #selector(refreshStorageSizes),
            keyEquivalent: ""
        )
        refresh.target = self
        submenu.addItem(refresh)

        let open = NSMenuItem(
            title: L10n.text("打开录音文件夹", "Open recordings folder"),
            action: #selector(openRecordingFolder),
            keyEquivalent: ""
        )
        open.target = self
        submenu.addItem(open)

        let clear = NSMenuItem(
            title: L10n.text("清空录音文件", "Clear recordings"),
            action: #selector(clearRecordings),
            keyEquivalent: ""
        )
        clear.target = self
        submenu.addItem(clear)

        root.submenu = submenu
        return root
    }

    private func makeLanguageMenu() -> NSMenuItem {
        let root = NSMenuItem(
            title: L10n.text("语言", "Language"),
            action: nil,
            keyEquivalent: ""
        )
        let submenu = NSMenu(title: L10n.text("语言", "Language"))
        let options: [(AppLanguage, String, Selector)] = [
            (.system, L10n.text("跟随系统", "System Default"), #selector(selectSystemLanguage)),
            (.simplifiedChinese, "简体中文", #selector(selectSimplifiedChinese)),
            (.english, "English", #selector(selectEnglish))
        ]
        for (language, title, selector) in options {
            let item = NSMenuItem(title: title, action: selector, keyEquivalent: "")
            item.target = self
            item.state = AppLanguage.selected == language ? .on : .off
            submenu.addItem(item)
            languageItems[language] = item
        }
        root.submenu = submenu
        return root
    }

    private func updateStatus() {
        let doubaoSnapshot = doubaoAudioState.snapshotNow()
        #if VR_DEV_VOICE
        let voice = SiriRemoteVoice.shared
        let remoteMic = voice.sending
        let direct = voice.useSkydive
        connections.siriMixerActive = remoteMic
        #else
        let remoteMic = false
        let direct = false
        #endif
        connections.siriRecording = remoteMic || (x6Session.usesMacMicOnly && doubaoSnapshot.isRecording)
        let doubaoUsesVRemote = doubaoSnapshot.inputDeviceNames.contains("vRemoteDr 2ch")
        let statusText: String
        if remoteMic && direct {
            statusText = L10n.text("A2540 · Skydive 送音中", "A2540 · Sending to Skydive")
        } else if doubaoSnapshot.isRecording && !doubaoUsesVRemote {
            statusText = L10n.text("豆包输入设备错误", "Incorrect Doubao input")
        } else if remoteMic && connections.siriRecording {
            statusText = L10n.text("A2540 · 遥控器听写中", "A2540 · Dictating")
        } else if connections.siriRecording {
            statusText = L10n.text("Siri Remote · Mac 麦克风录音中", "Siri Remote · Recording via Mac mic")
        } else if connections.streaming {
            statusText = L10n.text("遥控器录音中", "Remote recording")
        } else if let selected = debugWindow.preferredDevice {
            statusText = connections.connectionLabel(for: selected, macEnabled: AudioPipe.shared.isMacInputEnabled)
        } else {
            statusText = connections.status.label
        }
        statusItem.button?.toolTip = "vRemoter · \(statusText)"
        headerLabel.title = L10n.text("状态 · \(statusText)", "Status · \(statusText)")
        debugWindow.update(
            status: statusText,
            connections: connections,
            macInputEnabled: AudioPipe.shared.isMacInputEnabled,
            remoteInputEnabled: AudioPipe.shared.isRemoteInputEnabled,
            doubaoIsRecording: doubaoSnapshot.isRecording,
            doubaoInput: doubaoSnapshot.deviceSummary,
            driverAvailable: AudioPipe.shared.isOutputDeviceAvailable,
            macLevelDB: nil,
            remoteLevelDB: nil
        )
    }

    private func wireDebugWindow() {
        debugWindow.onSelectionChanged = { [weak self] in self?.updateStatus() }
        debugWindow.onInputPermissionsChanged = { [weak self] access in
            print("[PERMISSIONS] accessibility=\(access.accessibility) post=\(access.post) listen=\(access.listen)")
            // The first start may have preceded the user's permission grant.
            if access.accessibility {
                self?.x6SearchSuppressor.start()
            } else {
                self?.x6SearchSuppressor.stop()
            }
        }
        debugWindow.onStopMicrophone = { [weak self] in
            #if VR_DEV_VOICE
            if SiriRemoteVoice.shared.running { SiriRemoteVoice.shared.stop(); return }
            #endif
            self?.stopMicrophoneNow()
        }
        debugWindow.onRestartApp = { [weak self] in
            self?.restartAppNow()
        }
        debugWindow.onMacInputEnabledChanged = { [weak self] enabled in
            if !enabled { self?.x6Session.cancelSiriSession() }
            let audio = AudioPipe.shared
            audio.setInputEnabled(
                mac: enabled,
                remote: audio.isRemoteInputEnabled
            )
            self?.updateStatus()
        }
        debugWindow.onRemoteInputEnabledChanged = { [weak self] enabled in
            let audio = AudioPipe.shared
            audio.setInputEnabled(
                mac: audio.isMacInputEnabled,
                remote: enabled
            )
            if !enabled {
                self?.x6BLE.closeMicrophone(force: true)
                self?.chromecastBLE.closeMicrophone(force: true)
                self?.debugWindow.updateRemoteLevel(-120)
            } else if self?.x6Session.usesMacMicOnly == false,
                      self?.doubaoAudioState.snapshotNow().isRecording == true {
                self?.openPreferredRemoteMicrophone()
            }
            self?.updateStatus()
        }
        debugWindow.onInputTriggerChanged = { [weak self] in
            self?.x6SearchSuppressor.triggerConfigurationDidChange()
        }
        debugWindow.onRemoteMappingEnabledChanged = { [weak self] remote, enabled in
            switch remote {
            case .x6:
                self?.x6.setRemappingEnabled(enabled)
            case .chromecast:
                self?.chromecastHID.setRemappingEnabled(enabled)
            case .siriRemote2:
                self?.siriHID.setRemappingEnabled(enabled)
            }
        }
    }

    @objc private func openDebugWindow() {
        debugWindow.show()
    }

    @objc private func openDonation() {
        debugWindow.showDonation()
    }

    @objc private func openVersionUpdates() {
        updateWindow.show()
    }

    @objc private func selectSystemLanguage() {
        setLanguageAndRestart(.system)
    }

    @objc private func selectSimplifiedChinese() {
        setLanguageAndRestart(.simplifiedChinese)
    }

    @objc private func selectEnglish() {
        setLanguageAndRestart(.english)
    }

    private func setLanguageAndRestart(_ language: AppLanguage) {
        guard AppLanguage.selected != language else { return }
        AppLanguage.selected = language
        restartAppNow()
    }

    @objc private func stopMicrophone() {
        stopMicrophoneNow()
    }

    private func stopMicrophoneNow() {
        if x6Session.usesMacMicOnly {
            x6Session.cancelSiriSession()
            return
        }
        x6Session.forceClose()
        x6BLE.closeMicrophone(force: true)
        chromecastBLE.closeMicrophone(force: true)
        AudioPipe.shared.setRoute(.inactive)
        updateStatus()
    }

    @objc private func restartApp() {
        restartAppNow()
    }

    private func restartAppNow() {
        stopMicrophoneNow()
        let bundleURL = Bundle.main.bundleURL
        // `NSWorkspace.openApplication` may reuse the current instance for an
        // accessory app. Use `/usr/bin/open -n` so macOS creates a genuinely
        // new process before this one exits.
        let launcher = Process()
        launcher.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        launcher.arguments = ["-n", bundleURL.path]
        do {
            try launcher.run()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                NSApp.terminate(nil)
            }
        } catch {
            print("[APP] 重启失败: \(error.localizedDescription)")
        }
    }

    private func preferredVoiceRemote() -> VoiceRemoteID? {
        if let lastVoiceRemote {
            switch lastVoiceRemote {
            case .x6 where connections.x6.ble:
                return .x6
            case .chromecast where connections.chromecast.ble:
                return .chromecast
            default:
                break
            }
        }
        if connections.x6.ble { return .x6 }
        if connections.chromecast.ble { return .chromecast }
        return nil
    }

    private func openRemoteMicrophone(
        _ remote: VoiceRemoteID,
        bypassDebounce: Bool
    ) -> RemoteMicrophoneOpenResult {
        switch remote {
        case .x6:
            guard connections.x6.ble else { return .unavailable }
            return x6BLE.openMicrophone(bypassDebounce: bypassDebounce)
        case .chromecast:
            guard connections.chromecast.ble else { return .unavailable }
            return chromecastBLE.openMicrophone(
                bypassDebounce: bypassDebounce
            )
        }
    }

    private func openPreferredRemoteMicrophone() {
        guard let remote = preferredVoiceRemote() else { return }
        _ = openRemoteMicrophone(remote, bypassDebounce: false)
    }

    private func closeAllRemoteMicrophones() {
        x6BLE.closeMicrophone(force: true)
        chromecastBLE.closeMicrophone(force: true)
    }

    private func refreshMenuState() {
        launchAtLoginItem?.state = LaunchAtLogin.isEnabled ? .on : .off
        loggingToggleItem?.state = Log.isEnabled ? .on : .off
        recordingToggleItem?.state = AppStorage.recordingEnabled ? .on : .off
        refreshSizeLabels()
    }

    private func refreshSizeLabels() {
        logSizeItem?.title = L10n.text("占用", "Size")
            + " · \(AppStorage.formattedSize(Log.byteSize))"
        let recordingBytes = AppStorage.byteSize(
            of: AppStorage.recordingsDirectory
        )
        recordingSizeItem?.title = L10n.text("占用", "Size")
            + " · \(AppStorage.formattedSize(recordingBytes))"
    }

    @objc private func toggleLaunchAtLogin() {
        do {
            try LaunchAtLogin.setEnabled(!LaunchAtLogin.isEnabled)
        } catch {
            headerLabel.title = L10n.text(
                "状态 · 登录启动设置失败",
                "Status · Launch-at-login failed"
            )
        }
        refreshMenuState()
    }

    @objc private func toggleLogging() {
        Log.setEnabled(!Log.isEnabled)
        if Log.isEnabled {
            print("[APP] 日志已由用户开启")
        }
        refreshMenuState()
    }

    @objc private func toggleRecording() {
        let enabled = !AppStorage.recordingEnabled
        AppStorage.recordingEnabled = enabled
        x6BLE.setRecordingEnabled(enabled)
        chromecastBLE.setRecordingEnabled(enabled)
        refreshMenuState()
    }

    @objc private func refreshStorageSizes() {
        refreshSizeLabels()
    }

    @objc private func openLogFolder() {
        AppStorage.ensureDirectory(AppStorage.logsDirectory)
        NSWorkspace.shared.open(AppStorage.logsDirectory)
    }

    @objc private func openRecordingFolder() {
        AppStorage.ensureDirectory(AppStorage.recordingsDirectory)
        NSWorkspace.shared.open(AppStorage.recordingsDirectory)
    }

    @objc private func clearLog() {
        Log.clear()
        refreshSizeLabels()
    }

    @objc private func clearRecordings() {
        x6BLE.clearRecordings()
        refreshSizeLabels()
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }

    func applicationWillTerminate(_ notification: Notification) {
        #if VR_DEV_MOUSE
        #if VR_DEV_VOICE
        SiriRemoteVoice.shared.stop()
        #endif
        SiriRemoteMouse.shared.stop()
        #endif
        x6.stop()
        chromecastHID.stop()
        siriHID.stop()
        Key.finishTriggerTap()
        x6SearchSuppressor.stop()
        x6Session.stop()
        x6BLE.stop()
        chromecastBLE.stop()
        AudioPipe.shared.stop()
        // 切换器会话若还挂着 ⌘ 虚按住状态，退出时收尾。
        AppSwitcherSession.shared.cancel()
    }
}

// MARK: - Entry

#if DEBUG
// Invoke via LaunchServices on the packaged app to test the same responsible
// identity as the UI. Exit before preferences, HID, audio or event taps start.
if CommandLine.arguments.contains("--permission-check") {
    let permissions = InputPermissions.current()
    Swift.print("dev=\(BuildVersion.label) pid=\(ProcessInfo.processInfo.processIdentifier)")
    Swift.print("bundle=\(Bundle.main.bundleIdentifier ?? "unbundled") path=\(Bundle.main.bundlePath)")
    Swift.print("accessibility=\(permissions.accessibility) post=\(permissions.post) listen=\(permissions.listen)")
    exit(EXIT_SUCCESS)
}
if CommandLine.arguments.contains("--siri-remote-check") {
    exit(SiriRemoteHIDBridge.checkButtons() ? EXIT_SUCCESS : EXIT_FAILURE)
}
if CommandLine.arguments.contains("--voice-session-self-test") {
    exit(VoiceSessionSelfTest.run() ? EXIT_SUCCESS : EXIT_FAILURE)
}
if Bundle.main.bundleIdentifier == "local.simaqingfeng.vRemote.dev",
   let old = UserDefaults.standard.persistentDomain(forName: "vRemote") {
    AppStorage.migrateDevPreferences(old, to: .standard)
}
#endif

let app = NSApplication.shared
let delegate = AppController()
app.delegate = delegate

// Convert SIGTERM (including `kill`/`pkill`) into a normal AppKit
// termination so Option and the CoreAudio IOProc are always released.
signal(SIGTERM, SIG_IGN)
let terminationSignal = DispatchSource.makeSignalSource(
    signal: SIGTERM,
    queue: .main
)
terminationSignal.setEventHandler {
    NSApp.terminate(nil)
}
terminationSignal.resume()

app.run()
