// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "vRemote",
    platforms: [.macOS(.v12)],
    dependencies: [
        .package(
            url: "https://github.com/TelemetryDeck/SwiftSDK.git",
            exact: "2.9.10"
        )
    ],
    targets: [
        // Only the developer build compiles the private touch adapter.
        .target(
            name: "A2540Mouse",
            cSettings: [
                .define("VR_DEV_MOUSE", .when(configuration: .debug)),
                .unsafeFlags(["-fobjc-arc", "-fblocks"], .when(configuration: .debug))
            ],
            linkerSettings: [.linkedFramework("Carbon", .when(configuration: .debug))]
        ),
        .target(
            name: "A2540Voice",
            cSettings: [
                .define("VR_DEV_VOICE", .when(configuration: .debug)),
                .unsafeFlags(["-fobjc-arc", "-fblocks"], .when(configuration: .debug))
            ],
            linkerSettings: [.linkedFramework("AudioToolbox", .when(configuration: .debug))]
        ),
        .executableTarget(
            name: "vRemote",
            dependencies: [
                "A2540Mouse", "A2540Voice",
                .product(name: "TelemetryDeck", package: "SwiftSDK")
            ],
            path: "Sources/vRemote",
            swiftSettings: [
                .define("VR_DEV_MOUSE", .when(configuration: .debug)),
                .define("VR_DEV_VOICE", .when(configuration: .debug)),
                .define("DEBUG", .when(configuration: .debug))
            ]
        )
    ]
)
