#if VR_DEV_MOUSE
// Runs after the HID bridge has collapsed duplicate interfaces. A press
// belongs to one route for its entire lifetime. No saved target is changed.
struct SiriMouseButtons {
    typealias Action = (Bool) -> Void
    enum Key: Int32 { case back = 1, tv, center }
    private struct Press {
        let key: Key
        var shortAction: Action?
    }
    private var pending: [SiriRemoteButton: Press] = [:]

    func key(for button: SiriRemoteButton, center: Bool, shortcuts: Bool) -> Key? {
        switch button {
        case .select where center: return .center
        case .back where shortcuts: return .back
        case .tv where shortcuts: return .tv
        default: return nil
        }
    }

    mutating func cancel() { pending.removeAll() }

    // A chord can never become a delayed short press.
    mutating func interrupt() {
        for button in pending.keys { pending[button]?.shortAction = nil }
    }

    mutating func handle(_ button: SiriRemoteButton, down: Bool, center: Bool, shortcuts: Bool,
                         original: () -> Action, send: (Key, Bool) -> Bool) -> Bool {
        if down {
            guard let key = key(for: button, center: center, shortcuts: shortcuts) else {
                interrupt()
                return false
            }
            let clean = pending.isEmpty
            if !clean { interrupt() }
            pending[button] = Press(key: key, shortAction: clean && key != .center ? original() : nil)
            _ = send(key, true)
            return true
        }
        guard let press = pending.removeValue(forKey: button) else { return false }
        if send(press.key, false), let action = press.shortAction {
            action(true)
            action(false)
        }
        return true
    }
}
#endif
