enum SupportedRemoteID: String, CaseIterable, Identifiable, Codable {
    case chromecast, x6, siriRemote2

    var id: String { rawValue }

    var shortName: String {
        switch self {
        case .chromecast: "Chromecast"
        case .x6: "X6"
        case .siriRemote2: "Siri Remote"
        }
    }
}

// CoreBluetooth's didConnect precedes ATVV discovery. Track only the current
// link's successful handshake and notification confirmations, in either order.
struct ATVVReadiness: Equatable {
    var capabilitiesAccepted = false
    var audioSubscribed = false
    var controlSubscribed = false

    var ready: Bool { capabilitiesAccepted && audioSubscribed && controlSubscribed }
}

enum SiriRemoteConnection: Equatable {
    case offline, detected, mapped, noSiriKey, blocked

    var label: String {
        switch self {
        case .offline: L10n.text("按键未连接", "HID offline")
        case .detected: L10n.text("已连接 · 映射关闭", "Mapping off")
        case .mapped: L10n.text("按键已连接", "HID connected")
        case .noSiriKey: L10n.text("未识别 Siri 键", "No Siri key")
        case .blocked: L10n.text("无法接管按键", "HID unavailable")
        }
    }
}

struct RemoteConnections {
    struct Device {
        var hid = false
        var ble = false
        var voiceReady = false
        var streaming = false
    }

    var x6 = Device()
    var chromecast = Device()
    var siriRemote = SiriRemoteConnection.offline
    var siriRecording = false
    #if VR_DEV_VOICE
    var siriMixerActive = false
    #endif

    enum Status: Equatable {
        case offline, bluetoothOnly, buttonsOnly, voiceOnly, split, ready
        case siriRemote(SiriRemoteConnection)

        var label: String {
            switch self {
            case .offline: L10n.text("等待遥控器", "Waiting for remote")
            case .bluetoothOnly: L10n.text("蓝牙已连接 · 语音和按键未就绪", "Bluetooth connected · Voice and buttons unavailable")
            case .buttonsOnly: L10n.text("HID 按键已连接 · 语音未就绪", "HID connected · Voice unavailable")
            case .voiceOnly: L10n.text("语音已就绪 · HID 按键未连接", "Voice ready · HID buttons disconnected")
            case .split: L10n.text("语音和按键来自不同遥控器", "Voice and buttons on different remotes")
            case .ready: L10n.text("HID 按键和语音已就绪", "HID buttons and voice ready")
            case .siriRemote(let connection): "Siri Remote · \(connection.label)"
            }
        }
    }

    var streaming: Bool { x6.streaming || chromecast.streaming }

    // A live session owns the meters and Stop button, never the mapping selection.
    var recordingDevice: SupportedRemoteID? {
        if siriRecording { return .siriRemote2 }
        if x6.streaming { return .x6 }
        if chromecast.streaming { return .chromecast }
        return nil
    }

    func status(for remote: SupportedRemoteID) -> Status {
        let device: Device
        switch remote {
        case .siriRemote2: return .siriRemote(siriRemote)
        case .chromecast: device = chromecast
        case .x6: device = x6
        }
        if device.ble && device.voiceReady { return device.hid ? .ready : .voiceOnly }
        if device.hid { return .buttonsOnly }
        return device.ble ? .bluetoothOnly : .offline
    }

    // Until the first explicit choice, show a usable remote instead of an
    // offline Chromecast on a single-device setup.
    var suggestedDevice: SupportedRemoteID {
        if let recordingDevice { return recordingDevice }
        if status(for: .chromecast) == .ready { return .chromecast }
        if status(for: .x6) == .ready { return .x6 }
        if siriRemote == .mapped { return .siriRemote2 }
        if chromecast.ble || chromecast.hid { return .chromecast }
        if x6.ble || x6.hid { return .x6 }
        return siriRemote == .offline ? .chromecast : .siriRemote2
    }

    func connectionLabel(for remote: SupportedRemoteID, macEnabled: Bool) -> String {
        let state = status(for: remote)
        if case .siriRemote(let siri) = state {
            let mic = macEnabled ? L10n.text("Mac 收音", "Mac mic") : L10n.text("Mac 麦克风已关", "Mac mic off")
            return siri == .mapped ? "\(state.label) · \(mic)" : state.label
        }
        return "\(remote.shortName) · \(state.label)"
    }

    // Aggregate for callers without a device selection.
    var status: Status {
        if siriRecording { return .siriRemote(siriRemote) }
        // During recording report the streaming remote, even if the other
        // model has a complete but idle connection.
        let devices = [x6, chromecast].filter { !streaming || $0.streaming }
        let voice = devices.filter { $0.ble && $0.voiceReady }
        if voice.contains(where: { $0.hid }) { return .ready }
        let buttons = devices.contains { $0.hid }
        if !voice.isEmpty { return buttons ? .split : .voiceOnly }
        if !streaming, siriRemote != .offline { return .siriRemote(siriRemote) }
        if buttons { return .buttonsOnly }
        return devices.contains { $0.ble } ? .bluetoothOnly : .offline
    }
}
