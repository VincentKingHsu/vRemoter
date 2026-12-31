import Foundation

enum BuildVersion {
    // Resolve once per launch so the UI and update checks use the same version.
    #if DEBUG
    static let number: String? = {
        // Anchor to Sources/vRemote, even when launched from another directory.
        let file = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("../../VERSION")
            .standardizedFileURL
        guard let contents = try? String(contentsOf: file, encoding: .utf8) else { return nil }
        return parseProjectVersion(contents)
    }()

    static func parseProjectVersion(_ contents: String) -> String? {
        let value = contents.trimmingCharacters(in: .whitespacesAndNewlines)
        // VERSION uses x.y.z, optionally followed by a prerelease such as -beta.1.
        let pattern = #"^[0-9]+\.[0-9]+\.[0-9]+(?:-[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)*)?$"#
        guard value.range(of: pattern, options: .regularExpression) != nil else { return nil }
        return value
    }
    #else
    static let number = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
    #endif

    static let current = number ?? "development"

    static var label: String {
        #if DEBUG
        return number.map { "\($0) dev" } ?? "dev"
        #else
        let suffix = Bundle.main.object(forInfoDictionaryKey: "VRemoterBetaSuffix") as? String ?? ""
        return (number ?? "dev") + suffix
        #endif
    }
}
