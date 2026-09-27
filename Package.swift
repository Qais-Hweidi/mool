// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Mool",
    // 15.2: SCContentFilter.includedDisplays / includedWindows (system picker).
    platforms: [.macOS("15.2")],
    targets: [
        .executableTarget(
            name: "Mool",
            dependencies: ["MoolKeychainProtocol"],
            path: "Sources/Mool",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .target(name: "MoolKeychainProtocol"),
        .executableTarget(name: "MoolKeychainService", dependencies: ["MoolKeychainProtocol"]),
        .testTarget(name: "MoolTests", dependencies: ["Mool"], resources: [.copy("Fixtures")])
    ]
)
