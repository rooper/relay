// swift-tools-version: 6.0
import PackageDescription

// RelayUI and RelayLab are Swift 6 language mode (data races are compile
// errors); RelayCore and the app stay Swift 5 until they're ported.
let package = Package(
    name: "Relay",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "Relay", targets: ["Relay"]),
        .executable(name: "RelayLabRunner", targets: ["RelayLabRunner"]),
    ],
    dependencies: [
        .package(url: "https://github.com/groue/GRDB.swift.git", from: "7.0.0"),
    ],
    targets: [
        .target(
            name: "RelayCore",
            dependencies: [.product(name: "GRDB", package: "GRDB.swift")],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .target(
            name: "RelayUI",
            dependencies: ["RelayCore"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .target(
            name: "RelayLab",
            dependencies: ["RelayCore"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .executableTarget(
            name: "RelayLabRunner",
            dependencies: ["RelayCore", "RelayUI", "RelayLab"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .executableTarget(
            name: "Relay",
            dependencies: ["RelayCore", "RelayUI", "RelayLab"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "RelayCoreTests",
            dependencies: ["RelayCore", "RelayLab"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "RelayUITests",
            dependencies: ["RelayCore", "RelayUI", "RelayLab"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
    ]
)
