// swift-tools-version: 6.0
import PackageDescription

// LanternKit holds everything that isn't SwiftUI: sources, compositor, audio,
// output, control and integrations. The Lantern app target links these
// libraries; the spike executables exercise one subsystem each (plan §8, M0).
//
// Dependencies are pinned to exact versions (plan §10). The only third-party
// code is HaishinKit; the NDI runtime is loaded at run time with dlopen, so
// the SDK isn't needed to build.

let strict: [SwiftSetting] = [
    .enableUpcomingFeature("ExistentialAny"),
]

// Spikes are throwaway (plan §8 M0), so they use the relaxed Swift 5 mode.
let spike: [SwiftSetting] = [.swiftLanguageMode(.v5)]

let package = Package(
    name: "LanternKit",
    platforms: [.macOS("27.0")],
    products: [
        .library(name: "LanternCore", targets: ["LanternCore"]),
        .library(name: "LanternSources", targets: ["LanternSources"]),
        .library(name: "LanternCompositor", targets: ["LanternCompositor"]),
        .library(name: "LanternAudio", targets: ["LanternAudio"]),
        .library(name: "LanternOutput", targets: ["LanternOutput"]),
        .library(name: "LanternControl", targets: ["LanternControl"]),
        .library(name: "LanternIntegrations", targets: ["LanternIntegrations"]),
        .library(name: "LanternEngine", targets: ["LanternEngine"]),
    ],
    dependencies: [
        .package(url: "https://github.com/HaishinKit/HaishinKit.swift", exact: "2.3.3"),
    ],
    targets: [
        .target(name: "LanternCore", swiftSettings: strict),
        .target(name: "CNDI"),
        .target(name: "LanternSources", dependencies: ["LanternCore", "CNDI"], swiftSettings: strict),
        .target(name: "LanternCompositor", dependencies: ["LanternCore", "LanternSources"], swiftSettings: strict),
        .target(name: "LanternAudio", dependencies: ["LanternCore"], swiftSettings: strict),
        .target(
            name: "LanternOutput",
            dependencies: [
                "LanternCore",
                "LanternAudio",
                .product(name: "HaishinKit", package: "HaishinKit.swift"),
                .product(name: "RTMPHaishinKit", package: "HaishinKit.swift"),
            ],
            swiftSettings: strict
        ),
        .target(name: "LanternControl", dependencies: ["LanternCore", "LanternSources"], swiftSettings: strict),
        .target(name: "LanternIntegrations", dependencies: ["LanternCore"], swiftSettings: strict),
        // Ties the program clock to the compositor, audio mix and outputs.
        .target(
            name: "LanternEngine",
            dependencies: ["LanternCore", "LanternSources", "LanternCompositor", "LanternAudio", "LanternOutput"],
            swiftSettings: strict
        ),

        // M0 spikes: small command-line tools, one per risky subsystem.
        .executableTarget(name: "spike-ndi", dependencies: ["LanternSources"], path: "Spikes/spike-ndi", swiftSettings: spike),
        .executableTarget(name: "spike-screen", dependencies: ["LanternSources"], path: "Spikes/spike-screen", swiftSettings: spike),
        .executableTarget(name: "spike-audio", dependencies: ["LanternAudio"], path: "Spikes/spike-audio", swiftSettings: spike),
        .executableTarget(name: "spike-level", dependencies: ["LanternAudio"], path: "Spikes/spike-level", swiftSettings: spike),
        .executableTarget(
            name: "spike-rtmp",
            dependencies: ["LanternEngine"],
            path: "Spikes/spike-rtmp", swiftSettings: spike
        ),
        .executableTarget(
            name: "spike-soak",
            dependencies: ["LanternEngine"],
            path: "Spikes/spike-soak", swiftSettings: spike
        ),

        .testTarget(name: "LanternCoreTests", dependencies: ["LanternCore"]),
        .testTarget(
            name: "LanternCompositorTests",
            dependencies: ["LanternCompositor", "LanternCore"],
            resources: [.copy("Golden")]
        ),
        .testTarget(name: "LanternAudioTests", dependencies: ["LanternAudio"]),
        .testTarget(name: "LanternControlTests", dependencies: ["LanternControl"]),
        .testTarget(name: "LanternEngineTests", dependencies: ["LanternEngine"]),
        .testTarget(name: "LanternIntegrationsTests", dependencies: ["LanternIntegrations"]),
        .testTarget(name: "LanternOutputTests", dependencies: ["LanternOutput", "LanternCore"]),
    ],
    swiftLanguageModes: [.v6]
)
