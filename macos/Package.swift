// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "KeySpend",
    platforms: [.macOS("26.0")],
    products: [
        .executable(name: "KeySpend", targets: ["KeySpend"]),
        .executable(name: "keyspend-selftest", targets: ["KeySpendTests"]),
    ],
    targets: [
        .target(
            name: "KeySpendKit",
            path: "Sources/KeySpendKit",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .executableTarget(
            name: "KeySpend",
            dependencies: ["KeySpendKit"],
            path: "Sources/KeySpend",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        // A plain executable rather than a .testTarget: neither XCTest nor
        // swift-testing ships with Command Line Tools, and requiring a full
        // Xcode install just to run assertions would undercut the goal of
        // building this from any editor. Run with: swift run keyspend-selftest
        .executableTarget(
            name: "KeySpendTests",
            dependencies: ["KeySpendKit"],
            path: "Sources/KeySpendTests",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
    ]
)
