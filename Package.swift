// swift-tools-version: 6.0

import PackageDescription
import Foundation

// Regression suites stay local; public checkouts build without their directories.
let packageRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
let localTestTargets: [Target] = ["DogSCApp", "RecorderCore"].compactMap { module in
    let name = "\(module)Tests"
    let path = "Tests/\(name)"
    guard FileManager.default.fileExists(atPath: packageRoot.appendingPathComponent(path).path) else {
        return nil
    }
    return .testTarget(name: name, dependencies: [.byName(name: module)], path: path)
}

// SwiftUI's initial layout touches thousands of concrete types. On this
// compiler the direct accessors save ~350 ms on the first editor load.
// This frontend option is toolchain-specific. Re-measure on the next Swift.
#if compiler(>=6.4) && compiler(<6.5)
let editorBuildSettings: [SwiftSetting] = [
    .unsafeFlags(
        ["-Xfrontend", "-disable-concrete-type-metadata-mangled-name-accessors"],
        .when(configuration: .release)
    ),
]
#else
let editorBuildSettings: [SwiftSetting] = []
#endif

let package = Package(
    name: "DogSC",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "RecorderCore", targets: ["RecorderCore"]),
        .executable(name: "DogSC", targets: ["DogSCApp"]),
        .executable(name: "dogsc-mcp", targets: ["DogSCMCP"]),
    ],
    dependencies: [
        .package(
            url: "https://github.com/sparkle-project/Sparkle",
            exact: "2.9.4"
        ),
    ],
    targets: [
        .target(
            name: "RecorderCore",
            path: "Sources/RecorderCore"
        ),
        .target(name: "MotionPixels"),
        .target(
            name: "DogSCAgentProtocol",
            path: "Sources/DogSCAgentProtocol"
        ),
        .executableTarget(
            name: "DogSCApp",
            dependencies: [
                "RecorderCore",
                "DogSCAgentProtocol",
                "MotionPixels",
                .product(name: "Sparkle", package: "Sparkle"),
            ],
            path: "Sources/DogSCApp",
            swiftSettings: editorBuildSettings,
            linkerSettings: [
                .unsafeFlags([
                    "-Xlinker",
                    "-rpath",
                    "-Xlinker",
                    "@executable_path/../Frameworks",
                ]),
            ]
        ),
        .executableTarget(
            name: "DogSCMCP",
            dependencies: ["DogSCAgentProtocol"],
            path: "Sources/DogSCMCP",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ] + localTestTargets,
    swiftLanguageModes: [.v6]
)
