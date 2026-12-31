import Foundation

// Run the signed-bundle layout, transport, real supervisor loop and timeout
// against a synthetic binary. No sudo, Bluetooth, keyboard, audio or mouse.
let fm = FileManager.default
do {
    let local = try SiriVoiceChannel(localOnly: true)
    precondition(!fm.fileExists(atPath: local.command.path))
    let now = ProcessInfo.processInfo.systemUptime
    for _ in 0..<3 {
        precondition(local.ready && local.begin(at: now))
        local.poll(at: now + 1)
        precondition(!local.producerLaunched && !local.closed)
        local.closeInput()
        precondition(local.nextInput())
    }
    local.poll(at: local.expires)
    precondition(local.closed && !local.ready)
    print("PASS Mac only: no diagnostic launcher, no producer, bounded session")
}
let base = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
let contents = base.appendingPathComponent("vRemote Dev.app/Contents")
let resources = contents.appendingPathComponent("Resources", isDirectory: true)
let helper = contents.appendingPathComponent("Helpers/vRemoteVoice")
try fm.createDirectory(at: resources, withIntermediateDirectories: true)
try fm.createDirectory(at: helper.deletingLastPathComponent(), withIntermediateDirectories: true)
defer { try? fm.removeItem(at: base) }
let source = try String(contentsOfFile: "Scripts/A2540-Voice.command", encoding: .utf8)
precondition(source.components(separatedBy: "/usr/bin/sudo").count == 2)
precondition(source.contains("sudo -k -- /usr/bin/timeout -k 0.2 28799.7"))
let prefix = source.components(separatedBy: "/usr/bin/codesign")[0]
precondition(!prefix.contains("/usr/bin/sudo"))
let testScript = prefix + """
print A >> approval
[[ ! -e reject ]] || exit 1
exec "$helper" <&4 >&3 3>&- 4<&-
"""
try testScript.write(to: resources.appendingPathComponent("A2540-Voice.command"), atomically: false, encoding: .utf8)
try Data().write(to: resources.appendingPathComponent("packetlogger-verify.zsh"))

enum Scenario { case reject, many, standby, active, release, watchdog, timeout, expired }
func test(_ scenario: Scenario, _ program: String = "session") throws {
    if fm.fileExists(atPath: helper.path) { try fm.removeItem(at: helper) }
    try fm.copyItem(at: URL(fileURLWithPath: ".build/a2540-voice-tests/"+program), to: helper)
    let pipe = try SiriVoiceChannel(resources: resources)
    let root = pipe.command.deletingLastPathComponent()
    let count = root.appendingPathComponent("approval")
    if scenario == .reject { try Data().write(to: root.appendingPathComponent("reject")) }
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/bin/zsh")
    proc.arguments = ["-f",pipe.command.path]
    proc.standardOutput = FileHandle.nullDevice
    try proc.run()
    var clock = 100.0
    func wait(_ f: () -> Bool) {
        for _ in 0..<1800 {
            pipe.poll(at: clock)
            if f() { return }
            usleep(2000)
        }
        fatalError("wait: \(scenario) offers=\(pipe.offered) requests=\(pipe.requested) closed=\(pipe.closed)")
    }
    precondition(!pipe.begin(at: clock))
    wait { scenario == .reject ? pipe.closed : pipe.ready }
    if scenario == .many {
        precondition(pipe.expires == 28898 && !pipe.begin(at: 28892.1))
        for i in 1...105 {
            clock = 100 + 28792 * Double(i-1)/104
            let fd = pipe.fd
            precondition(pipe.ready && fd >= 0 && pipe.offered == i)
            pipe.poll(at: clock)
            precondition(pipe.begin(at: clock) && !pipe.begin(at: clock))
            precondition(!pipe.producerLaunched)
            precondition(pipe.captureEnd == min(clock+63.7,28897))
            var got = 0
            var bytes = [UInt8](repeating: 0, count: 1631)
            wait {
                let n = read(fd, &bytes, bytes.count)
                if n > 0 {
                    for j in 0..<n { precondition(bytes[j] == UInt8(truncatingIfNeeded: got+j)) }
                    got += n
                }
                return got == 24577
            }
            precondition(pipe.producerLaunched)
            pipe.closeInput()
            precondition(!pipe.producerLaunched)
            precondition(pipe.nextInput() && !pipe.ready && !pipe.nextInput())
            wait { pipe.ready }
            precondition(pipe.expires == 28898 && read(pipe.fd, &bytes, bytes.count) == -1 && errno == EAGAIN)
        }
    } else if scenario == .active || scenario == .timeout || scenario == .release {
        precondition(pipe.begin(at: clock))
        if scenario == .release {
            precondition(pipe.nextInput())
            wait { pipe.ready }
            precondition(pipe.begin(at:clock))
            usleep(50000)
            pipe.poll(at:clock)
            pipe.closeInput()
            precondition(pipe.nextInput())
            wait { pipe.ready }
            var byte = UInt8(0)
            precondition(read(pipe.fd,&byte,1) == -1 && errno == EAGAIN)
        } else if scenario == .timeout {
            var scratch = [UInt8](repeating: 0, count: 4096)
            wait {
                if !pipe.closed { _ = read(pipe.fd, &scratch, scratch.count) }
                return pipe.closed
            }
        } else {
            usleep(50000)
            pipe.poll(at:clock)
            precondition(!pipe.closed)
        }
    } else if scenario == .expired || scenario == .watchdog {
        wait {
            if scenario == .expired { clock += 1 }
            return pipe.closed
        }
        precondition(!pipe.begin(at: clock))
    }
    pipe.invalidate()
    wait { !proc.isRunning }
    if scenario == .active || scenario == .standby || scenario == .many || scenario == .release {
        precondition(proc.terminationStatus == 0, "\(scenario) code=\(proc.terminationStatus)")
    } else { precondition(proc.terminationStatus != 0) }
    let authCount = try String(contentsOf: count, encoding: .utf8)
    precondition(authCount == "A\n")
    try fm.removeItem(at: count)
    if scenario == .reject { try fm.removeItem(at: root.appendingPathComponent("reject")) }
    try fm.removeItem(at:root)
    print("PASS: \(scenario)")
}
try test(.reject)
try test(.standby)
try test(.active)
try test(.release)
try test(.many)
try test(.watchdog,"watchdog")
try test(.expired,"expired")
try test(.timeout,"limit")

// Unknown commands, duplicate starts and arguments must not be accepted
// as new diagnostics. Exercise the real parser without a shell or sudo.
func rejectRequest(_ message: String, arguments: [String] = []) throws {
    let child = Process()
    child.executableURL = URL(fileURLWithPath: ".build/a2540-voice-tests/session")
    child.arguments = arguments
    let requests = Pipe(), events = Pipe()
    child.standardInput = requests
    child.standardOutput = events
    try child.run()
    if arguments.isEmpty {
        let invitation = try events.fileHandleForReading.read(upToCount: 2)
        precondition(invitation == Data([0, 0]))
        try requests.fileHandleForWriting.write(contentsOf: Data(message.utf8))
    }
    let deadline = ProcessInfo.processInfo.systemUptime + 1.5
    while child.isRunning && ProcessInfo.processInfo.systemUptime < deadline { usleep(5000) }
    precondition(!child.isRunning && child.terminationStatus != 0)
    let trailing = try events.fileHandleForReading.readToEnd()
    precondition(trailing?.isEmpty != false)
}
try rejectRequest("S")
try rejectRequest("GG")
try rejectRequest("H/invalid")
try rejectRequest("", arguments: ["unexpected"])
print("PASS: no path, extra argument, out-of-order stop or overlapping command accepted")
print("PASS: 105 presses over 28792 simulated seconds, one approval, no live Bluetooth or credentials")
