#if VR_DEV_MOUSE
import AppKit
import A2540Mouse
import SwiftUI

/// A session is deliberately transient. Neither launch, wake, reconnect, a
/// preference change nor a previously held button can enable mouse output.
final class SiriRemoteMouse: ObservableObject {
    static let shared = SiriRemoteMouse()
    @Published private(set) var running = false
    @Published private(set) var armed = false
    @Published private(set) var awaitingVoice = false
    @Published private(set) var status = ""
    @Published var center = !RemoteMappingStore.shared.isEnabled(.siriRemote2)
    @Published var shortcuts = false
    @Published var tap = false
    weak var bridge: SiriRemoteHIDBridge?
    private var timer: Timer?
    private var keyWatch: Any?
    private var buttons = SiriMouseButtons()
    private var otherKeys: Set<SiriRemoteButton> = []
    private var mapped = false

    private init() {
        let workspace = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.sessionDidResignActiveNotification,
                     NSWorkspace.screensDidSleepNotification] {
            workspace.addObserver(self, selector: #selector(interrupted), name: name, object: nil)
        }
        workspace.addObserver(self, selector: #selector(appLaunched(_:)),
                              name: NSWorkspace.didLaunchApplicationNotification, object: nil)
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(interrupted),
            name: NSNotification.Name("com.apple.screenIsLocked"), object: nil)
        workspace.addObserver(self, selector: #selector(foregroundChanged),
                              name: NSWorkspace.didActivateApplicationNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(interrupted),
                                               name: NSApplication.didHideNotification, object: nil)
    }

    @objc private func interrupted(_ note: Notification) { stop() }

    @objc private func foregroundChanged(_ note: Notification) {
        if running { VRMouseSyncDesktop() }
    }

    @objc private func appLaunched(_ note: Notification) {
        guard running, let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              app.processIdentifier != getpid(),
              ["local.vremoter.A2540Test", "local.simaqingfeng.vRemote.dev",
               "local.simaqingfeng.vRemote"].contains(app.bundleIdentifier ?? "") else { return }
        stop()
    }

    func prepare(together: Bool = false) {
        guard !running else { return }
        guard let bridge, bridge.readyForMouse else {
            status = L10n.text("请连接 A2540 并松开按键，检查接口占用", "Connect A2540, release all keys and check for conflicts")
            return
        }
        mapped = bridge.mouseUsesMapping
        VRMousePrepare(mapped, center, shortcuts, tap)
        status = VRMouseStatus()
        print("[A2540-MOUSE] prepare running=\(VRMouseRunning()) \(VRMouseSummary())")
        guard VRMouseRunning() else { VRMouseStop(); return }
        running = true
        #if VR_DEV_VOICE
        if together {
            awaitingVoice = true
            VRMouseRequestJointStart()
        }
        #endif
        // Observe local Return during the shared-HID conflict check only.
        // Let every original physical key continue to its normal destination.
        keyWatch = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            if event.keyCode == 53 {
                self.stop()
            } else if !self.armed && (event.keyCode == 36 || event.keyCode == 76) {
                self.stop()
                self.status = L10n.text("检测到回车，已取消鼠标模式", "Return detected, mouse mode cancelled")
            }
            return event
        }
        let timer = Timer(timeInterval: 0.08, repeats: true) { [weak self] _ in self?.update() }
        timer.tolerance = 0.01
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func update() {
        VRMouseTick()
        let message = VRMouseStatus()
        if status != message {
            status = message
            print("[A2540-MOUSE] \(message)")
        }
        guard VRMouseRunning() else { stop(keepMessage: true); return }
        #if VR_DEV_VOICE
        if awaitingVoice && VRMouseReadyForAuthorization() {
            awaitingVoice = false
            let voice = SiriRemoteVoice.shared
            guard !voice.running else { stop(); return }
            voice.prepare(together: true)
            if !voice.running { stop() }
            return
        }
        #endif
        if armed != VRMouseArmed() {
            armed = VRMouseArmed()
            print("[A2540-MOUSE] armed=\(armed) \(VRMouseSummary())")
        }
    }

    func stop(keepMessage: Bool = false) {
        guard running else { return }
        timer?.invalidate()
        timer = nil
        if let keyWatch { NSEvent.removeMonitor(keyWatch) }
        keyWatch = nil
        buttons.cancel()
        otherKeys.removeAll()
        VRMouseStop()
        print("[A2540-MOUSE] stopped \(VRMouseSummary())")
        if !keepMessage { status = L10n.text("已停止 · 已恢复原按键", "Stopped · Original buttons restored") }
        armed = false
        awaitingVoice = false
        running = false
    }

    func receive(_ button: SiriRemoteButton, down: Bool, stamp: UInt64) -> Bool {
        guard running, mapped else { return false }
        let active = VRMouseArmed()
        #if VR_DEV_VOICE
        // A parked mouse has no active button actions. The voice bridge owns
        // this down, which may be the explicit request to re-arm the mouse.
        if !active && down && button == .voice && SiriRemoteVoice.shared.running { return false }
        #endif
        let used = active && buttons.handle(button, down: down, center: center, shortcuts: shortcuts,
            original: { RemoteMappingStore.shared.resolvedAction(for: button.definition, remote: .siriRemote2) },
            send: { VRMousePress($0.rawValue, $1, stamp) })
        if !used {
            if down { otherKeys.insert(button) } else { otherKeys.remove(button) }
            VRMouseOtherKey(!otherKeys.isEmpty)
        }
        return used
    }
}

struct SiriRemoteMouseControls: View {
    @ObservedObject private var mouse = SiriRemoteMouse.shared
    let mapped: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label(L10n.text("遥控鼠标", "Remote mouse"), systemImage: "cursorarrow.motionlines")
                    .font(.system(size: 12, weight: .semibold))
                Spacer()
                Button(mouse.running ? L10n.text("停止并释放", "Stop & release") : L10n.text("准备鼠标", "Prepare mouse")) {
                    if mouse.running { mouse.stop() } else { mouse.prepare() }
                }
                .buttonStyle(.borderedProminent)
                .tint(mouse.running ? Color.red : Color.accentColor)
                .controlSize(.small)
            }
            HStack(spacing: 12) {
                Toggle(L10n.text("圆心改鼠标", "Center clicks"), isOn: $mouse.center)
                Toggle(L10n.text("长按复制粘贴", "Hold to copy/paste"), isOn: $mouse.shortcuts)
                Toggle(L10n.text("轻点单击", "Tap"), isOn: $mouse.tap)
            }
            .toggleStyle(.checkbox)
            .disabled(mouse.running)
            Text(mouse.status.isEmpty ? L10n.text("滑动移动 · 画圈滚动 · 轻放圆心后偏移拖动", "Slide to move · Circle to scroll · Rest then tilt to drag") : mouse.status)
                .foregroundStyle(mouse.armed ? Color.green : Color.primary)
            if mouse.center || mouse.shortcuts {
                Text(mapped
                    ? L10n.text("仅运行时接管勾选的键。圆心按 1 秒为右键。返回、TV 短按仍用原映射。", "Checked keys change only while active. Short Back/TV presses map on release.")
                    : L10n.text("共享读取，不拦截系统原动作。圆心按 1 秒为右键，长按返回复制、TV 粘贴。", "Shared input. System actions may also fire. Hold center for right click, Back/TV for copy/paste."))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .font(.system(size: 11))
        .padding(.bottom, 4)
    }
}
#endif
