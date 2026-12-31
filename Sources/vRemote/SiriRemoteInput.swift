// A2540 (Lightning). macOS publishes the button states as HID elements.
// Match the Bluetooth identifiers, never the unit's name or serial number.
enum SiriRemoteButton: String, CaseIterable {
    case up, down, left, right, select, back, tv, voice
    case playPause, mute, volumeUp, volumeDown, power

    static let vendorID = 0x004C
    static let productID = 0x0314

    init?(page: UInt32, usage: UInt32) {
        switch (page, usage) {
        case (0x0C, 0x42): self = .up
        case (0x0C, 0x43): self = .down
        case (0x0C, 0x44): self = .left
        case (0x0C, 0x45): self = .right
        case (0x0C, 0x80), (0x0C, 0x41): self = .select
        case (0x01, 0x86), (0x0C, 0x40), (0x0C, 0x224): self = .back
        case (0x0C, 0x60), (0x0C, 0x223): self = .tv
        case (0x0C, 0x04): self = .voice
        case (0x0C, 0xCD): self = .playPause
        case (0x0C, 0xE2): self = .mute
        case (0x0C, 0xE9): self = .volumeUp
        case (0x0C, 0xEA): self = .volumeDown
        case (0x0C, 0x30), (0x01, 0x81): self = .power
        default: return nil
        }
    }
}

/// Several HID interfaces can mirror a button. Emit one down for the first
/// press and one up when the last reporting interface releases or disappears.
struct SiriRemoteInput<Interface: Hashable> {
    private var held: [SiriRemoteButton: Set<Interface>] = [:]

    var isIdle: Bool { held.isEmpty }
    #if VR_DEV_VOICE
    var onlySiriHeld: Bool { held.count == 1 && held[.voice] != nil }
    #endif

    mutating func changed(_ button: SiriRemoteButton, on source: Interface, value: Int) -> Bool {
        switch value {
        case 1:
            return held[button, default: []].insert(source).inserted && held[button]?.count == 1
        case 0:
            guard held[button]?.remove(source) != nil, held[button]?.isEmpty == true else {
                return false
            }
            held[button] = nil
            return true
        default:
            return false
        }
    }

    mutating func remove(_ source: Interface) -> [SiriRemoteButton] {
        SiriRemoteButton.allCases.filter { changed($0, on: source, value: 0) }
    }
}
