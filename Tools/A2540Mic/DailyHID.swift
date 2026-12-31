// Shared public API. Only exact IORegistry IDs selected by the Objective-C
// control/voice checks and the single Siri control may become clients.
// No seizure or writes. The Siri element is a delivery check only.
import CoreHID
import Foundation

@MainActor @objc(DailyMonitor) public final class DailyMonitor: NSObject {
    private var discovery: Task<Void, Never>?
    private var streams: [Task<Void, Never>] = []
    private var voiceClient: HIDDeviceClient?
    private var readTask: Task<Void, Never>?

    @objc public func stop() {
        cancelRead()
        voiceClient = nil
        discovery?.cancel()
        discovery = nil
        streams.forEach { $0.cancel() }
        streams.removeAll()
    }

    @objc public func cancelRead() {
        readTask?.cancel()
        readTask = nil
    }

    // One request after the press. No polling unless complete voice-shaped
    // frames actually arrive. No feature or undocumented IDs are requested.
    @objc(readInput:)
    public func readInput(_ accept: @escaping (Data) -> Bool) {
        guard let client = voiceClient, let report = HIDReportID(rawValue: 255) else { return }
        cancelRead()
        readTask = Task {
            do {
                try await Task.sleep(nanoseconds: 250_000_000)
                for _ in 0..<175 {
                    try Task.checkCancellation()
                    let data = try await client.dispatchGetReportRequest(type: .input, id: report,
                                                                         timeout: .milliseconds(120))
                    try Task.checkCancellation()
                    guard accept(data) else { return }
                    try await Task.sleep(nanoseconds: 20_000_000)
                }
            } catch {
                if !Task.isCancelled {
                    let code = error as? HIDDeviceError
                    let reason: String
                    switch code {
                    case .unsupported: reason = "unsupported"
                    case .timeout: reason = "timeout"
                    case .notPermitted: reason = "not-permitted"
                    case .notPrivileged: reason = "not-privileged"
                    case .badArgument: reason = "invalid-argument"
                    case .exclusiveAccess: reason = "exclusive"
                    case .deviceError: reason = "device-error"
                    case .ioError: reason = "io-error"
                    case .notReady: reason = "not-ready"
                    case .notResponding: reason = "not-responding"
                    case .busy: reason = "busy"
                    case .unknown(let value): reason = "status-\(value)"
                    default: reason = "unavailable"
                    }
                    print("Core HID IF5 input FF request: \(reason)")
                }
            }
        }
    }

    // Kind 0 = listening, 1 = report, 2 = element, -1 = stopped.
    @objc(startControl:voice:side:handler:)
    public func start(control: UInt64, voice: UInt64, side: UInt64, handler: @escaping (Int, Int, Data) -> Void) {
        stop()
        discovery = Task { [weak self] in
            let manager = HIDDeviceManager()
            defer { withExtendedLifetime(manager) {} }
            let filter = HIDDeviceManager.DeviceMatchingCriteria(vendorID: 76, productID: 788)
            var seen = Set<UInt64>()
            do {
                let found = await manager.monitorNotifications(matchingCriteria: [filter])
                print("Core HID enumeration started.")
                for try await event in found {
                    guard !Task.isCancelled else { return }
                    guard case .deviceMatched(let ref) = event else { continue }
                    guard ref.deviceID == voice || ref.deviceID == control || ref.deviceID == side,
                          seen.insert(ref.deviceID).inserted else { continue }
                    print("Core HID matched exact interface.")
                    let slot = ref.deviceID == side ? 2 : (ref.deviceID == voice ? 1 : 0)
                    guard let client = HIDDeviceClient(deviceReference: ref) else {
                        handler(slot, -1, Data())
                        return
                    }
                    self?.streams.append(Task { [weak self] in
                        defer { withExtendedLifetime(client) {} }
                        do {
                            let inputs = await client.elements.filter {
                                guard $0.type == .input else { return false }
                                if slot == 2 {
                                    return $0.reportID?.rawValue == 0xfb && $0.usage == .consumer(.microphone)
                                }
                                return $0.reportID?.rawValue == 255
                            }
                            guard !inputs.isEmpty, slot != 2 || inputs.count == 1 else {
                                handler(slot, -1, Data())
                                return
                            }
                            let events = await client.monitorNotifications(reportIDsToMonitor: slot == 2 ? [] : [HIDReportID.allReports],
                                                                          elementsToMonitor: inputs)
                            guard !Task.isCancelled else { return }
                            if slot == 1 { self?.voiceClient = client }
                            handler(slot, 0, Data())
                            for try await update in events {
                                guard !Task.isCancelled else { return }
                                switch update {
                                case .inputReport(_, let data, _) where slot != 2: handler(slot, 1, data)
                                case .elementUpdates(let values):
                                    for value in values where inputs.contains(value.element) {
                                        handler(slot, 2, slot == 2 ? Data() : value.bytes)
                                    }
                                case .deviceRemoved, .deviceSeized:
                                    handler(slot, -1, Data())
                                    return
                                default: break
                                }
                            }
                        } catch {}
                        if !Task.isCancelled { handler(slot, -1, Data()) }
                    })
                    if seen.count == 3 { return }
                }
            } catch {
                if !Task.isCancelled { handler(0, -1, Data()) }
            }
        }
    }
}
