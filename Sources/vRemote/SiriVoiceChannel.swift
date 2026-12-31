#if VR_DEV_VOICE
import Foundation

private final class VoiceFIFO {
    private let path: String
    private(set) var fd: Int32 = -1
    private var writer: Int32 = -1
    private var linked = false
    enum Role { case requests, events, localInput }

    init(_ folder: URL, _ name: String, _ role: Role) throws {
        path = folder.appendingPathComponent(name).path
        guard mkfifo(path, 0o600) == 0 else { throw CocoaError(.fileWriteUnknown) }
        linked = true
        let flags = O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW
        fd = open(path, (role == .requests ? O_RDWR : O_RDONLY) | flags)
        if role != .requests { writer = open(path, O_WRONLY | flags) }
        guard fd >= 0, role == .requests || writer >= 0 else {
            dispose()
            throw CocoaError(.fileReadUnknown)
        }
        // The decoder gets a private, already unlinked FIFO for every press.
        // The privileged process never opens any of these files.
        if role == .localInput {
            guard unlink(path) == 0 else { dispose(); throw CocoaError(.fileWriteUnknown) }
            linked = false
        }
    }

    func checkWriter() {
        if linked && writer >= 0 && access(path, F_OK) != 0 && errno == ENOENT {
            linked = false
            close(writer)
            writer = -1
        }
    }

    func append(_ p: UnsafeRawPointer, count: Int) -> Int {
        write(writer, p, count)
    }

    func dispose() {
        if linked { _ = unlink(path); linked = false }
        if fd >= 0 { close(fd); fd = -1 }
        if writer >= 0 { close(writer); writer = -1 }
    }
    deinit { dispose() }
}

// Only G (fresh hold), S (end of this press) H (liveness) and Q (quit) go to the
// supervisor. A heartbeat never starts a producer or extends either deadline.
final class SiriVoiceChannel {
    let command: URL
    let localOnly: Bool
    private let folder: URL
    private var events: VoiceFIFO!
    private var request: VoiceFIFO!
    private var input: VoiceFIFO?
    private(set) var offered = 0
    private(set) var requested = 0
    private(set) var closed = false
    private(set) var expires: Double = 0
    private(set) var captureEnd: Double = 0
    private var nextHeartbeat: Double = 0
    private var receiving = false
    private var launchSeen = false
    var producerLaunched: Bool { !closed && receiving && launchSeen }
    private var frame = [UInt8](repeating: 0, count: 4098)
    private var received = 0
    private var forwarded = 0
    var fd: Int32 { closed ? -1 : input?.fd ?? -1 }
    var ready: Bool { !receiving && fd >= 0 && captureEnd == 0 && offered == requested + 1 }

    init(resources: URL? = Bundle.main.resourceURL, localOnly: Bool = false) throws {
        self.localOnly = localOnly
        var template = Array("/private/tmp/vremote-voice.XXXXXXXX".utf8CString)
        guard let resources, mkdtemp(&template) != nil else { throw CocoaError(.fileWriteUnknown) }
        folder = URL(fileURLWithPath: String(cString: template), isDirectory: true)
        command = folder.appendingPathComponent("A2540-Voice.command")
        do {
            // Mac-only mode uses the same press state machine but never
            // prepares a privileged executable or a Bluetooth producer.
            if localOnly {
                input = try VoiceFIFO(folder, "input", .localInput)
                offered = 1
                expires = ProcessInfo.processInfo.systemUptime + 28800
                return
            }
            let fm = FileManager.default
            for name in ["A2540-Voice.command", "packetlogger-verify.zsh"] {
                try fm.copyItem(at: resources.appendingPathComponent(name), to: folder.appendingPathComponent(name))
            }
            let helper = resources.deletingLastPathComponent().appendingPathComponent("Helpers/vRemoteVoice")
            guard fm.isExecutableFile(atPath: helper.path) else { throw CocoaError(.fileReadNoSuchFile) }
            try fm.createSymbolicLink(at: folder.appendingPathComponent("session"), withDestinationURL: helper)
            events = try VoiceFIFO(folder, "events", .events)
            request = try VoiceFIFO(folder, "request", .requests)
            input = try VoiceFIFO(folder, "input", .localInput)
        } catch {
            invalidate()
            throw error
        }
    }

    @discardableResult private func send(_ command: UInt8) -> Bool {
        var byte = command
        guard !closed, write(request.fd, &byte, 1) == 1 else { closed = true; return false }
        return true
    }

    func poll(at now: Double) {
        guard !closed else { return }
        if localOnly { closed = now >= expires; return }
        events.checkWriter()
        if offered > 0 && now >= nextHeartbeat {
            guard now < expires, send(72) else { closed = true; return }
            nextHeartbeat = now + 2
        }
        // Split headers, split payloads and a temporarily full decoder FIFO
        // survive across ticks. Bound work and memory even under heavy traffic.
        for _ in 0..<128 {
            let launched = received == 2 && frame[0] == 255 && frame[1] == 255
            let size = received < 2 || launched ? 2 : 2 + (Int(frame[0]) << 8) + Int(frame[1])
            guard size <= frame.count else { closed = true; return }
            if received < size {
                let count = frame.withUnsafeMutableBytes {
                    read(events.fd, $0.baseAddress! + received, size - received)
                }
                if count < 0 && (errno == EAGAIN || errno == EINTR) { return }
                guard count > 0 else { closed = true; return }
                received += count
                continue
            }
            if launched {
                // A release can overtake a launch. It must never revive a press.
                guard offered == requested, requested > 0, !launchSeen else { closed = true; return }
                launchSeen = true
            } else if size == 2 {
                guard offered == requested, !receiving else { closed = true; return }
                launchSeen = false
                if offered == 0 { expires = now + 28798; nextHeartbeat = now + 2 }
                offered += 1
            } else if receiving, let input {
                guard launchSeen else { closed = true; return }
                let count = frame.withUnsafeBytes {
                    input.append($0.baseAddress! + 2 + forwarded, count: size - 2 - forwarded)
                }
                if count < 0 && (errno == EAGAIN || errno == EINTR) { return }
                guard count > 0 else { closed = true; return }
                forwarded += count
                if forwarded < size - 2 { continue }
            } else if offered != requested || requested == 0 {
                // A late frame before the stop acknowledgement is discarded.
                // Payload while idle or after acknowledgement is invalid.
                closed = true
                return
            }
            _ = frame.withUnsafeMutableBytes { $0.initializeMemory(as: UInt8.self, repeating: 0) }
            received = 0
            forwarded = 0
        }
    }

    func begin(at now: Double) -> Bool {
        guard ready, expires - now >= 6, localOnly || send(71) else { return false }
        requested += 1
        receiving = true
        captureEnd = min(now + 63.7, expires - 1)
        return true
    }

    func closeInput() {
        guard receiving else { return }
        receiving = false
        input = nil
        if localOnly { offered += 1 } else { send(83) }
    }

    func nextInput() -> Bool {
        guard !closed, captureEnd > 0 else { return false }
        closeInput()
        captureEnd = 0
        input = try? VoiceFIFO(folder, "input", .localInput)
        return !closed && input != nil
    }

    func invalidate() {
        if !closed && request != nil { send(81) }
        closed = true
        request?.dispose()
        events?.dispose()
        input = nil
        _ = frame.withUnsafeMutableBytes { $0.initializeMemory(as: UInt8.self, repeating: 0) }
        _ = unlink(command.path)
        _ = unlink(folder.appendingPathComponent("session").path)
        _ = unlink(folder.appendingPathComponent("packetlogger-verify.zsh").path)
        _ = rmdir(folder.path)
    }
    deinit { invalidate() }
}
#endif
