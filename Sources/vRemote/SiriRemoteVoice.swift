#if VR_DEV_VOICE
import A2540Mouse
import A2540Voice
import AppKit
import SwiftUI
import AVFoundation

private final class VoicePanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

final class SiriRemoteVoice: NSObject, ObservableObject {
    static let shared = SiriRemoteVoice()
    @Published private(set) var running = false
    @Published private(set) var status = ""
    // Session choices survive tab changes, never start a session at launch.
    @Published var includeMouse = !CommandLine.arguments.contains("--skydive-voice-only")
    @Published var includeVoice = true
    @Published var useSkydive = CommandLine.arguments.contains("--skydive-voice-only")
    // Separate from the BLE preferences. Never opt someone into ambient
    // audio just because the legacy Mac microphone switch was left on.
    @Published var includeMac = false
    @Published var includeRemote = true
    @Published private(set) var macSending = false
    @Published private(set) var remoteSending = false
    struct Levels: Equatable {
        var mac = -120.0, remote = -120.0, output = -120.0
        static func db(_ level: Float) -> Double { level > 0.000001 ? 20 * log10(Double(level)) : -120 }
    }
    @Published private(set) var levels = Levels()
    @Published private(set) var remotePeakDB: Double?
    var mixerInFront: (() -> Bool)?
    var hasInput: Bool { includeMac || includeRemote }
    var sending: Bool { macSending || remoteSending }
    var onActivityChanged: (() -> Void)?
    private var nextMeter: Double = 0
    weak var coordinator: X6SessionCoordinator?
    weak var bridge: SiriRemoteHIDBridge?
    private var engine: VRVoiceEngine?
    private var pipe: SiriVoiceChannel?
    private var timer: Timer?
    private var escObserver: Any?
    private var panel: NSPanel?
    private var label: NSTextField?
    private var clockLabel: NSTextField?
    private var relayButton: NSButton?
    private var speaking = false
    private var mouseBlocked = false
    private var paired = false
    private var active = false
    private var updating = false
    private var previous = ""
    private var displayedSeconds = -1
    private var nextHint: Double = 0
    private var authDeadline: Double = 0
    private var authorizedAt: Double?
    private var returnTarget: NSRunningApplication?
    private var device: AudioDeviceID = 0
    private var now: Double { ProcessInfo.processInfo.systemUptime }

    private override init() {
        super.init()
        let workspace = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.sessionDidResignActiveNotification,
                     NSWorkspace.screensDidSleepNotification] {
            workspace.addObserver(self, selector: #selector(interrupted), name: name, object: nil)
        }
        workspace.addObserver(self, selector: #selector(switched), name: NSWorkspace.didActivateApplicationNotification, object: nil)
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(interrupted),
            name: NSNotification.Name("com.apple.screenIsLocked"), object: nil)
    }

    @objc private func interrupted(_ note: Notification) { stop() }
    @objc private func switched(_ note: Notification) {
        nextHint = 0
        engine?.acceptsSideStart = false
        if engine?.speaking == true { update() }
    }

    private func failed(_ message: String) {
        status = message
        print("[A2540-VOICE] \(message)")
    }

    private func attach(_ channel: SiriVoiceChannel) -> Bool {
        guard let bridge, bridge.readyForMouse,
              let coordinator else {
            failed("请连接 A2540，松开所有按键"); return false
        }
        let input = VRVoiceEngine()
        let direct = useSkydive
        input.skydive = direct
        input.mixerInFront = mixerInFront
        input.includeMac = includeMac
        input.remoteMuted = !includeRemote
        input.claim = { [weak coordinator] in coordinator?.claimA2540(direct: direct) ?? false }
        input.relinquish = { [weak coordinator] in coordinator?.releaseA2540() }
        guard input.prepare(fd: channel.fd, device: device, mapped: bridge.mouseUsesMapping) else {
            failed(input.message); return false
        }
        engine = input
        AudioPipe.shared.bindSiriFeed(input.feed)
        return true
    }

    func clearNotice() {
        if !running { status = ""; remotePeakDB = nil }
    }

    func prepare(together: Bool = false) {
        guard !running else { return }
        if together && !VRMouseReadyForAuthorization() { return }
        guard hasInput else { failed("请在音频页打开至少一个麦克风"); return }
        guard !includeMac || AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
            failed("请先允许 vRemote Dev 使用麦克风，或在音频页关闭 Mac 收音"); return
        }
        guard let output = AudioPipe.shared.siriOutputID else {
            failed("需要空闲的 vRemoteDr 2ch · 48 kHz"); return
        }
        let conflicts = ["A2540-Dictation", "A2540-Mic", "A2540-Live", "A2540-Daily", "A2540-Meter"]
        guard !NSWorkspace.shared.runningApplications.contains(where: {
            conflicts.contains($0.executableURL?.lastPathComponent ?? "")
        }) else { failed("请先退出独立收音或听写工具"); return }
        let channel: SiriVoiceChannel
        do { channel = try SiriVoiceChannel(localOnly: !includeRemote) } catch { failed("无法创建临时诊断管道，请检查开发包"); return }
        device = output
        guard attach(channel) else { return }
        paired = SiriRemoteMouse.shared.running
        if together && !paired { detach(); return }
        if paired && !VRMouseParkForVoice() {
            detach()
            failed("请先完成鼠标圆心检测和 Esc 校验，再准备听写")
            return
        }
        if useSkydive && includeMac && coordinator?.reserveDirectMix() != true {
            if paired { VRMouseCancelPark() }
            detach()
            failed("请先结束其他语音会话")
            return
        }
        remotePeakDB = nil
        pipe = channel
        returnTarget = together ? NSWorkspace.shared.frontmostApplication : nil
        authDeadline = now + 90 // Time to complete the Terminal prompt only.
        previous = ""
        displayedSeconds = -1
        nextHint = 0
        running = true
        showPanel()
        escObserver = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == 53 { self?.engine?.cancelByEscape(); self?.stop() }
            return event
        }
        let timer = Timer(timeInterval: 0.010, repeats: true) { [weak self] _ in self?.update() }
        timer.tolerance = 0.001
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
        display(channel.localOnly ? "仅 Mac · 正在准备" : "等待终端授权 · 未开始诊断")
        print("[A2540-VOICE] prepared direct=\(useSkydive) mac=\(includeMac) remote=\(includeRemote) mapped=\(bridge?.mouseUsesMapping == true) paired=\(paired) virtual=\(output)")
        if !channel.localOnly && !NSWorkspace.shared.open(channel.command) {
            stop()
            failed("无法打开本机终端")
        }
    }

    private func showPanel() {
        let screen = NSScreen.main?.visibleFrame ?? .zero
        let width: CGFloat = useSkydive ? 728 : 626
        let frame = NSRect(x: screen.midX - width/2, y: screen.minY + 20, width: width, height: 50)
        let hud = VoicePanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel],
                             backing: .buffered, defer: false)
        hud.level = .floating
        hud.hidesOnDeactivate = false
        hud.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        hud.appearance = NSAppearance(named: .darkAqua)
        hud.backgroundColor = NSColor(calibratedWhite: 0.12, alpha: 0.96)
        let text = NSTextField(labelWithString: "")
        text.font = .systemFont(ofSize: 13, weight: .medium)
        text.frame = NSRect(x: 15, y: 13, width: 375, height: 21)
        hud.contentView?.addSubview(text)
        let clock = NSTextField(labelWithString: "待授权")
        clock.font = .monospacedDigitSystemFont(ofSize: 13, weight: .medium)
        clock.alignment = .center
        clock.textColor = .secondaryLabelColor
        clock.frame = NSRect(x: 388, y: 13, width: 115, height: 21)
        hud.contentView?.addSubview(clock)
        clockLabel = clock
        if useSkydive {
            let confirm = NSButton(title: "确认传音", target: self, action: #selector(confirmReplay))
            confirm.bezelStyle = .rounded
            confirm.frame = NSRect(x: 505, y: 6, width: 107, height: 36)
            confirm.toolTip = "确认只有 Skydive 开启语音。系统录音代理可能被其他录屏程序共用。"
            confirm.isHidden = true
            hud.contentView?.addSubview(confirm)
            relayButton = confirm
        }
        let button = NSButton(title: useSkydive ? "停止传音" : "停止听写", target: self, action: #selector(stopButton))
        button.bezelStyle = .rounded
        button.frame = NSRect(x: width - 117, y: 6, width: 111, height: 36)
        hud.contentView?.addSubview(button)
        label = text
        panel = hud
        hud.orderFrontRegardless()
    }

    @objc private func stopButton() { stop() }

    @objc private func confirmReplay() {
        guard running, !active, let input = engine, input.skydive, !input.escaped,
              let channel = pipe, channel.ready, channel.expires - now >= 6 else { return }
        relayButton?.isHidden = true
        let accepted = input.confirmReplay()
        print("[A2540-VOICE] relay confirmed=\(accepted)")
        if accepted {
            nextHint = 0
            update()
        } else {
            display("输入状态已变化，请松开侧键并检查语音", attention: true)
            nextHint = now + 1.2
        }
    }

    // Only a fresh hold for the verified destination can start a producer.
    private func startCapture(_ channel: SiriVoiceChannel, _ input: VRVoiceEngine) {
        guard let authorizedAt, !active, !input.finished, !input.escaped, channel.ready,
              channel.expires - now >= 6, device == AudioPipe.shared.siriOutputID,
              bridge?.readyForSideStart == true, input.pendingStart else {
            input.cancelPendingStart()
            return
        }
        if paired && VRMouseParked() && !VRMouseStartWithVoice() {
            input.cancelPendingStart()
            display("请松开圆盘和按键，再按住 Siri", attention: true)
            nextHint = now + 1
            return
        }
        if useSkydive && channel.localOnly {
            // In Mac-only mode this deliberate hold only wakes a parked mouse.
            input.cancelPendingStart()
            nextHint = 0
            return
        }
        guard !paired || VRMouseArmed(), !input.escaped, channel.begin(at: now) else {
            stop(); failed("本句未启动，请检查授权有效期"); return
        }
        remotePeakDB = nil
        active = true
        input.beginCapture(channel.captureEnd - now)
        print("[A2540-VOICE] start take=\(channel.requested) mouse=\(VRMouseArmed()) via=side elapsed=\(Int(now - authorizedAt))")
    }

    private func advance(_ channel: SiriVoiceChannel, _ input: VRVoiceEngine) {
        let peak = remotePeakDB.map { String(format: "%.1f", $0) } ?? "none"
        print("[A2540-VOICE] take=\(channel.requested) \(input.message) · \(input.metrics) mouse=\(VRMouseArmed()) mixer=\(mixerInFront?() == true) remotePeakDB=\(peak)")
        guard !input.escaped, !channel.closed, channel.expires - now >= 6 else {
            stop()
            if !input.escaped { failed("听写已结束 · 需要继续时请重新准备") }
            return
        }
        // Keep the continuous Mac stream attached between holds. Only
        // the remote ring is reset, with render and capture excluded.
        guard channel.nextInput(), AudioPipe.shared.resetSiriTake(input, fd: channel.fd) else {
            stop()
            if !input.escaped { failed("无法准备下一句，请重新准备听写") }
            return
        }
        active = false
        nextHint = 0
        display("正在准备下一句 · 请先松开 Siri", attention: true)
    }

    func press(_ down: Bool, stamp: UInt64) {
        engine?.edge(pressed: down, stamp: stamp)
        update()
    }

    private func updateMix(_ input: VRVoiceEngine, time: Double) {
        input.refreshMac()
        let mac = VRVoiceMacActive(input.feed)
        let remote = includeRemote && input.speaking && !input.captureEnded
        if macSending != mac || remoteSending != remote {
            macSending = mac
            remoteSending = remote
            print("[A2540-VOICE] mix mac=\(mac) remote=\(remote)")
            nextHint = 0
            previous = ""
            onActivityChanged?()
        }
        guard time >= nextMeter || input.canRepeat else { return }
        nextMeter = time + 0.10
        let peaks = VRVoiceReadLevels(input.feed)
        updateLevels(mac: peaks.mac, remote: peaks.remote, output: peaks.output)
    }

    // Keep the previous hold's peak separate from the live bars. The
    // user may return here after dictating into another app.
    func updateLevels(mac: Float, remote: Float, output: Float) {
        let next = Levels(mac: Levels.db(mac), remote: Levels.db(remote), output: Levels.db(output))
        if next.remote > (remotePeakDB ?? -100) { remotePeakDB = next.remote }
        if levels != next { levels = next }
    }

    private func update() {
        guard !updating, let input = engine, let channel = pipe else { return }
        updating = true
        defer { updating = false }
        let time = now
        if device != AudioPipe.shared.siriOutputID || panel?.isVisible != true {
            stop(); return
        }
        channel.poll(at: time)
        if channel.producerLaunched { input.producerLaunched = true }
        if channel.offered > 0 {
            if authorizedAt == nil {
                authorizedAt = time
                if includeMac { AudioPipe.shared.setSiriCapture(true) }
                print(channel.localOnly ? "[A2540-VOICE] 仅 Mac · 无诊断" : "[A2540-VOICE] 授权窗口开始")
                // Only hand back focus if the user is still in the password
                // terminal. The voice engine rechecks the field and IME.
                if let target = returnTarget, !target.isTerminated,
                   NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.apple.Terminal" {
                    _ = target.activate(options: [])
                }
                returnTarget = nil
            }
            let seconds = max(0, Int(ceil(channel.expires - time)))
            if displayedSeconds != seconds {
                displayedSeconds = seconds
                clockLabel?.stringValue = String(format: "剩余 %d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
                clockLabel?.textColor = seconds <= 65 ? .systemOrange : .secondaryLabelColor
            }
        }
        if input.pendingStart, bridge?.readyForSideStart != true {
            input.cancelPendingStart()
        }
        input.tick()
        if input.finished { stop(); return }
        if authorizedAt != nil && !channel.closed { updateMix(input, time: time) }
        // There is no more useful input after lift. Close even if the
        // consumer still needs a short interval to finish audio delivery.
        if input.captureEnded { channel.closeInput() }
        if paired && (!VRMouseRunning() || (!VRMouseParked() && !VRMouseArmed())) {
            guard VRMouseStoppedForIdle(), !input.escaped else { stop(); return }
            paired = false
            print("[A2540-VOICE] 鼠标空闲已暂停 · 保留侧键听写")
        }
        if channel.closed && !input.captureEnded {
            stop()
            if !input.escaped { failed("终端已退出 · 检查授权后重新准备听写") }
            return
        }
        if !active && input.pendingStart {
            if channel.expires - time < 6 { stop(); failed("授权窗口已结束"); return }
            if input.startConfirmed {
                startCapture(channel, input)
                guard running, engine === input else { return }
            }
        }
        let block = input.speaking || (input.sideHeld && VRMouseArmed())
        if mouseBlocked != block {
            mouseBlocked = block
            VRMouseSetSpeaking(block)
        }
        if speaking != input.speaking {
            speaking = input.speaking
            if speaking && paired { VRMouseVoiceActivity() }
            print("[A2540-VOICE] speaking=\(speaking) mouse=\(VRMouseArmed())")
        }
        if input.canRepeat {
            advance(channel, input)
            return
        }
        if active || input.pendingStart {
            display(input.message)
            nextHint = 0
            return
        }
        // The separate Esc watchdog stays live. A dormant, closed microphone
        // does not need to wake the UI at the audio pump's 100 Hz.
        timer?.fireDate = Date(timeIntervalSinceNow: 0.04)
        guard time >= nextHint else { return }
        nextHint = time + 0.20
        if channel.offered == 0 {
            if time >= authDeadline { stop(); failed("授权等待超时") }
            return
        }
        guard channel.expires - time >= 6 else { stop(); failed("授权窗口已结束"); return }
        guard channel.ready else {
            display("正在关闭上次诊断 · 请等候", attention: true)
            return
        }
        let hint = input.targetHint
        relayButton?.isHidden = !input.needsReplayConfirmation || input.sideHeld
        let localSky = useSkydive && !includeRemote
        let wakeMouse = paired && VRMouseParked()
        input.acceptsSideStart = hint.isEmpty && (!localSky || wakeMouse)
        let ready = localSky ? (wakeMouse ? "按住 Siri 启动鼠标" : "仅 Mac · Esc 停止") :
            "第 \(channel.offered) 句就绪 · 按住 Siri，见「请说」开口"
        let message = hint.isEmpty ? ready : hint
        display(message, attention: !hint.isEmpty)
    }

    private func display(_ message: String, attention: Bool = false) {
        if message == previous { return }
        previous = message
        let prefix = useSkydive && macSending ? "Mac 持续送音 · " : (useSkydive ? "Skydive  ·  " : "A2540  ·  ")
        label?.stringValue = prefix + message
        label?.textColor = speaking || macSending ? .systemRed : (attention ? .systemOrange : .systemGreen)
        let summary = message.components(separatedBy: " · 剩 ").first ?? message
        if status != summary {
            status = summary
            print("[A2540-VOICE] \(summary)")
        }
    }

    private func detach() {
        guard let input = engine else { return }
        input.stop()
        AudioPipe.shared.bindSiriFeed(nil)
        status = input.message
        print("[A2540-VOICE] \(status) · \(input.metrics) mouse=\(VRMouseArmed())")
        speaking = false
        mouseBlocked = false
        active = false
        VRMouseSetSpeaking(false)
        engine = nil
    }

    func stop() {
        guard running else { return }
        timer?.invalidate()
        timer = nil
        if let escObserver { NSEvent.removeMonitor(escObserver) }
        escObserver = nil
        let escaped = engine?.escaped == true
        detach()
        AudioPipe.shared.setSiriCapture(false)
        coordinator?.endDirectMix()
        macSending = false
        remoteSending = false
        levels = Levels()
        onActivityChanged?()
        pipe?.invalidate()
        pipe = nil
        returnTarget = nil
        if let start = authorizedAt {
            print("[A2540-VOICE] 会话结束 elapsed=\(Int(now - start))")
            authorizedAt = nil
        }
        panel?.orderOut(nil)
        panel = nil
        clockLabel = nil
        label = nil
        relayButton = nil
        running = false
        let stillParked = paired && VRMouseParked()
        if paired { VRMouseCancelPark() }
        paired = false
        if escaped || stillParked { SiriRemoteMouse.shared.stop() }
    }
}
#endif
