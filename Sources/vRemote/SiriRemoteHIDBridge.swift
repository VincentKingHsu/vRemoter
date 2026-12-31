import Foundation
import IOKit.hid

/// The second-generation Siri Remote uses macOS HID elements for all of its
/// physical buttons, including Siri. No CoreBluetooth/ATVV session is needed.
final class SiriRemoteHIDBridge {
    var onConnectionChanged: ((SiriRemoteConnection) -> Void)?
    var onVoiceChanged: ((Bool) -> Void)?
    var onVoiceCancelled: (() -> Void)?

    private var manager: IOHIDManager?
    private var enabled = RemoteMappingStore.shared.isEnabled(.siriRemote2)
    private var detected = Set<IOHIDDevice>()
    private var opened = Set<IOHIDDevice>()
    private var voiceInterfaces = Set<IOHIDDevice>()
    private var input = SiriRemoteInput<IOHIDDevice>()
    private var actions: [SiriRemoteButton: (Bool) -> Void] = [:]
    private var connection = SiriRemoteConnection.offline

    #if VR_DEV_MOUSE
    var readyForMouse: Bool {
        input.isIdle && (enabled ? connection == .mapped : connection == .detected)
    }
    var mouseUsesMapping: Bool { enabled }
    #if VR_DEV_VOICE
    private var reservedSide = false
    var readyForSideStart: Bool {
        enabled ? connection == .mapped && reservedSide && input.onlySiriHeld :
            connection == .detected && input.isIdle
    }
    #endif
    #endif

    private static func discoveryManager() -> IOHIDManager {
        let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOHIDManagerOptions.independentDevices.rawValue)
        IOHIDManagerSetDeviceMatching(manager, [
            kIOHIDVendorIDKey: SiriRemoteButton.vendorID,
            kIOHIDProductIDKey: SiriRemoteButton.productID
        ] as CFDictionary)
        return manager
    }

    #if DEBUG
    // Inspect only descriptors. Do not open, seize or listen to any device.
    static func checkButtons() -> Bool {
        let manager = discoveryManager()
        let devices = IOHIDManagerCopyDevices(manager) as? Set<IOHIDDevice> ?? []
        Swift.print("A2540 (004C · 0314) HID interfaces: \(devices.count)")
        guard !devices.isEmpty else {
            Swift.print(L10n.text("请唤醒遥控器并检查 Mac 蓝牙连接。", "Wake the remote and check the Mac Bluetooth connection."))
            return false
        }
        let lists = devices.compactMap { buttons(on: $0) }
        guard lists.count == devices.count else {
            Swift.print(L10n.text(
                "已连接 A2540，但无法读取按键描述符。请检查运行环境和输入监控权限。",
                "A2540 connected, but button descriptors are unreadable. Check the environment and Input Monitoring."
            ))
            return false
        }
        let keys = Set(lists.joined())
        Swift.print("Recognized keys: \(keys.map(\.rawValue).sorted().joined(separator: ", "))")
        let missing = SiriRemoteButton.allCases.filter { !keys.contains($0) }
        if !missing.isEmpty { Swift.print("Missing keys: \(missing.map(\.rawValue).joined(separator: ", "))") }
        return keys.contains(.voice)
    }
    #endif

    func start() {
        guard manager == nil else { return }
        // Discovery is always passive. Open just the button interfaces, and
        // only while the user has enabled the mapping switch.
        let manager = Self.discoveryManager()
        self.manager = manager
        let context = Unmanaged.passUnretained(self).toOpaque()
        IOHIDManagerRegisterDeviceMatchingCallback(manager, { context, result, _, device in
            guard result == kIOReturnSuccess, let context else { return }
            Unmanaged<SiriRemoteHIDBridge>.fromOpaque(context).takeUnretainedValue().attach(device)
        }, context)
        IOHIDManagerRegisterDeviceRemovalCallback(manager, { context, _, _, device in
            guard let context else { return }
            Unmanaged<SiriRemoteHIDBridge>.fromOpaque(context).takeUnretainedValue().detach(device)
        }, context)
        IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
        // independentDevices keeps this open from claiming any device.
        let result = IOHIDManagerOpen(manager, 0)
        if result != kIOReturnSuccess {
            print(String(format: "[SIRI-HID] discovery failed 0x%08X", UInt32(bitPattern: result)))
            connection = .blocked
            onConnectionChanged?(connection)
        }
    }

    func stop() {
        #if VR_DEV_MOUSE
        #if VR_DEV_VOICE
        SiriRemoteVoice.shared.stop()
        #endif
        SiriRemoteMouse.shared.stop()
        #endif
        guard let manager else { return }
        IOHIDManagerUnscheduleFromRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
        for device in detected { detach(device) }
        updateConnection()
        IOHIDManagerClose(manager, 0)
        self.manager = nil
    }

    func setRemappingEnabled(_ enabled: Bool) {
        guard self.enabled != enabled else { return }
        stop()
        self.enabled = enabled
        start()
    }

    private static func button(for element: IOHIDElement) -> SiriRemoteButton? {
        switch IOHIDElementGetType(element) {
        case kIOHIDElementTypeInput_Button, kIOHIDElementTypeInput_Misc, kIOHIDElementTypeInput_ScanCodes:
            return SiriRemoteButton(page: IOHIDElementGetUsagePage(element), usage: IOHIDElementGetUsage(element))
        default:
            return nil
        }
    }

    // nil means macOS listed the button interface but denied descriptor
    // access. An empty set means an unrelated or unsupported interface.
    private static func buttons(on device: IOHIDDevice) -> Set<SiriRemoteButton>? {
        let page = IOHIDDeviceGetProperty(device, kIOHIDPrimaryUsagePageKey as CFString) as? Int
        let usage = IOHIDDeviceGetProperty(device, kIOHIDPrimaryUsageKey as CFString) as? Int
        // The separate Consumer/Microphone collection (0x0C/0x04) is
        // unrelated to the one-bit Siri key inside Consumer Control.
        guard page == 0x01 || (page == 0x0C && usage == 0x01) else { return [] }
        guard let elements = IOHIDDeviceCopyMatchingElements(device, nil, 0) as? [IOHIDElement]
        else { return nil }
        return Set(elements.compactMap(Self.button(for:)))
    }

    private func attach(_ device: IOHIDDevice) {
        let buttons = Self.buttons(on: device)
        guard buttons?.isEmpty != true, detected.insert(device).inserted else { return }
        #if VR_DEV_MOUSE
        // Never silently transfer a live stroke to a newly attached remote.
        #if VR_DEV_VOICE
        SiriRemoteVoice.shared.stop()
        #endif
        SiriRemoteMouse.shared.stop()
        #endif
        defer { updateConnection() }
        guard let buttons else {
            print("[SIRI-HID] A2540 button descriptors unavailable")
            return
        }
        guard enabled else { return }
        let result = IOHIDDeviceOpen(device, IOOptionBits(kIOHIDOptionsTypeSeizeDevice))
        guard result == kIOReturnSuccess else {
            print(String(format: "[SIRI-HID] A2540 open failed 0x%08X", UInt32(bitPattern: result)))
            return
        }
        opened.insert(device)
        if buttons.contains(.voice) { voiceInterfaces.insert(device) }
        IOHIDDeviceRegisterInputValueCallback(device, { context, result, _, value in
            guard result == kIOReturnSuccess, let context else { return }
            Unmanaged<SiriRemoteHIDBridge>.fromOpaque(context).takeUnretainedValue().receive(value)
        }, Unmanaged.passUnretained(self).toOpaque())
        IOHIDDeviceScheduleWithRunLoop(device, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
        print("[SIRI-HID] A2540 keys: \(buttons.map(\.rawValue).sorted().joined(separator: ", "))")
    }

    private func detach(_ device: IOHIDDevice) {
        guard detected.remove(device) != nil else { return }
        #if VR_DEV_MOUSE
        // Never silently transfer a live stroke to a newly attached remote.
        #if VR_DEV_VOICE
        SiriRemoteVoice.shared.stop()
        #endif
        SiriRemoteMouse.shared.stop()
        #endif
        defer { updateConnection() }
        guard opened.remove(device) != nil else { return }
        IOHIDDeviceRegisterInputValueCallback(device, nil, nil)
        IOHIDDeviceUnscheduleFromRunLoop(device, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
        IOHIDDeviceClose(device, 0)
        let released = input.remove(device)
        for button in released where button != .voice {
            actions.removeValue(forKey: button)?(false)
        }
        // Losing the interface during a press is cancellation, never a tap.
        // Also stop a latched session if the last Siri key has gone away.
        if voiceInterfaces.remove(device) != nil, voiceInterfaces.isEmpty || released.contains(.voice) {
            onVoiceCancelled?()
        }
    }

    private func updateConnection() {
        let next: SiriRemoteConnection
        if detected.isEmpty { next = .offline }
        else if !enabled { next = .detected }
        else if opened != detected { next = .blocked }
        else { next = voiceInterfaces.isEmpty ? .noSiriKey : .mapped }
        guard next != connection else { return }
        connection = next
        print("[SIRI-HID] A2540 \(next)")
        onConnectionChanged?(next)
    }

    private func receive(_ value: IOHIDValue) {
        let element = IOHIDValueGetElement(value)
        let device = IOHIDElementGetDevice(element)
        guard enabled, opened.contains(device),
              let button = Self.button(for: element),
              (1...4).contains(IOHIDValueGetLength(value))
        else { return }
        let state = IOHIDValueGetIntegerValue(value)
        guard input.changed(button, on: device, value: state) else { return }
        print("[SIRI-HID] \(button.rawValue) \(state == 1 ? "DOWN" : "UP")")
        #if VR_DEV_MOUSE
        if SiriRemoteMouse.shared.receive(button, down: state == 1, stamp: IOHIDValueGetTimeStamp(value)) { return }
        #endif
        if button == .voice {
            #if VR_DEV_VOICE
            // An up after Escape or timeout still belongs to the cancelled
            // hold. Never feed an orphan edge to the old Mac-mic gesture.
            if state == 1 { reservedSide = SiriRemoteVoice.shared.running }
            if reservedSide {
                SiriRemoteVoice.shared.press(state == 1, stamp: IOHIDValueGetTimeStamp(value))
                if state == 0 { reservedSide = false }
                return
            }
            #endif
            onVoiceChanged?(state == 1)
        } else if state == 1 {
            let action = RemoteMappingStore.shared.resolvedAction(for: button.definition, remote: .siriRemote2)
            actions[button] = action
            action(true)
        } else {
            actions.removeValue(forKey: button)?(false)
        }
    }
}
