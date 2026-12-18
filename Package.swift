// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "Reticle",
    platforms: [
        .macOS(.v14),
    ],
    products: [
        .library(name: "ReticleCore", targets: ["ReticleCore"]),
        .library(name: "ReticleInspect", targets: ["ReticleInspect"]),
        .library(name: "ReticleMCPCore", targets: ["ReticleMCPCore"]),
        .executable(name: "ReticleApp", targets: ["ReticleApp"]),
        .executable(name: "reticle", targets: ["ReticleCLI"]),
        .executable(name: "reticle-mcp", targets: ["ReticleMCP"]),
    ],
    targets: [
        .target(
            name: "ReticleCore",
            dependencies: [],
            swiftSettings: [
                .swiftLanguageMode(.v6),
            ]
        ),
        .target(
            name: "ReticleInspect",
            dependencies: ["ReticleCore"],
            swiftSettings: [
                .swiftLanguageMode(.v6),
            ]
        ),
        .executableTarget(
            name: "ReticleApp",
            dependencies: ["ReticleCore", "ReticleInspect"],
            swiftSettings: [
                .swiftLanguageMode(.v6),
            ]
        ),
        .executableTarget(
            name: "ReticleCLI",
            dependencies: ["ReticleCore", "ReticleInspect"],
            swiftSettings: [
                .swiftLanguageMode(.v6),
            ]
        ),
        .target(
            name: "ReticleMCPCore",
            dependencies: ["ReticleCore"],
            swiftSettings: [
                .swiftLanguageMode(.v6),
            ]
        ),
        .executableTarget(
            name: "ReticleMCP",
            dependencies: ["ReticleCore", "ReticleMCPCore"],
            swiftSettings: [
                .swiftLanguageMode(.v6),
            ]
        ),
        .testTarget(
            name: "ReticleCoreTests",
            dependencies: ["ReticleCore"],
            swiftSettings: [
                .swiftLanguageMode(.v6),
            ]
        ),
        .testTarget(
            name: "ReticleInspectTests",
            dependencies: ["ReticleCore", "ReticleInspect"],
            swiftSettings: [
                .swiftLanguageMode(.v6),
            ]
        ),
        .testTarget(
            name: "ReticleMCPTests",
            dependencies: ["ReticleCore", "ReticleMCPCore"],
            swiftSettings: [
                .swiftLanguageMode(.v6),
            ]
        ),
        .testTarget(
            name: "ReticleUITests",
            dependencies: ["ReticleApp", "ReticleCore", "ReticleInspect"],
            path: "Tests/UI",
            swiftSettings: [
                .swiftLanguageMode(.v6),
            ]
        ),
    ]
)
