// swift-tools-version: 6.0
import Foundation
import PackageDescription

let probeInfoPlistPath = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent()
    .appendingPathComponent("Resources/ProbeInfo.plist")
    .path

let package = Package(
    name: "VibeRemote",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(name: "VibeRemoteCore", targets: ["VibeRemoteCore"]),
        .executable(name: "VibeRemoteApp", targets: ["VibeRemoteApp"]),
        .executable(name: "vibe-remote-probe", targets: ["VibeRemoteProbe"])
    ],
    targets: [
        .target(
            name: "VibeRemoteCore",
            path: "Sources/VibeRemoteCore",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        .executableTarget(
            name: "VibeRemoteApp",
            dependencies: ["VibeRemoteCore"],
            path: "Sources/VibeRemoteApp",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("Carbon"),
                .linkedFramework("CoreBluetooth"),
                .linkedFramework("IOKit"),
                .linkedFramework("SwiftUI")
            ]
        ),
        .executableTarget(
            name: "VibeRemoteProbe",
            dependencies: ["VibeRemoteCore"],
            path: "Sources/VibeRemoteProbe",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ],
            linkerSettings: [
                .linkedFramework("CoreBluetooth"),
                .linkedFramework("Foundation"),
                .linkedFramework("IOKit"),
                .unsafeFlags([
                    "-Xlinker", "-sectcreate",
                    "-Xlinker", "__TEXT",
                    "-Xlinker", "__info_plist",
                    "-Xlinker", probeInfoPlistPath
                ])
            ]
        ),
        .testTarget(
            name: "VibeRemoteAppTests",
            dependencies: ["VibeRemoteApp"],
            path: "Tests/VibeRemoteAppTests",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "VibeRemoteCoreTests",
            dependencies: ["VibeRemoteCore"],
            path: "Tests/VibeRemoteCoreTests",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        )
    ]
)
