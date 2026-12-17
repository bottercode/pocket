// swift-tools-version: 6.2
import PackageDescription

let mainActor: [SwiftSetting] = [.defaultIsolation(MainActor.self)]

let package = Package(
    name: "CaseKit",
    platforms: [.macOS("26.0")],
    products: [
        .library(name: "CaseKit", targets: [
            "CaseCore", "Safety", "Brain", "Notes", "Embeddings", "Capture",
            "Meetings", "Hands", "Connections", "Tools", "Input", "NotchUI", "Setup", "Cleanup", "Knowledge", "PhoneLink",
        ]),
    ],
    dependencies: [
        .package(url: "https://github.com/groue/GRDB.swift", from: "7.12.0"),
        .package(url: "https://github.com/ml-explore/mlx-swift-lm", .upToNextMinor(from: "3.33.0"), traits: []),
        .package(url: "https://github.com/huggingface/swift-transformers", from: "1.4.0"),
        .package(url: "https://github.com/FluidInference/FluidAudio", .upToNextMinor(from: "0.18.5")),
        .package(path: "../TranscribeCpp"),
        .package(path: "../PocketKit"),
    ],
    targets: [
        .target(name: "CaseCore"),
        .target(name: "Safety", dependencies: ["CaseCore"]),
        .target(name: "Brain", dependencies: ["CaseCore"]),
        .target(name: "Embeddings", dependencies: [
            "CaseCore",
            .product(name: "MLXEmbedders", package: "mlx-swift-lm"),
            .product(name: "MLXLMCommon", package: "mlx-swift-lm"),
            .product(name: "Tokenizers", package: "swift-transformers"),
        ]),
        .target(name: "Notes", dependencies: ["CaseCore", "Safety", .product(name: "GRDB", package: "GRDB.swift")]),
        .target(name: "Capture", dependencies: ["Hands"]),
        .target(name: "Meetings", dependencies: ["CaseCore", "Input", "Safety", .product(name: "FluidAudio", package: "FluidAudio")]),
        .target(name: "Knowledge", dependencies: ["CaseCore", "Safety", "Brain"]),
        .target(name: "Cleanup", dependencies: ["CaseCore"]),
        .target(name: "Hands", dependencies: ["CaseCore", "Safety"]),
        .target(name: "Connections", dependencies: ["CaseCore", "Hands"]),
        .target(name: "Tools", dependencies: [
            "CaseCore", "Brain", "Notes", "Meetings", "Hands", "Connections", "Safety", "Knowledge",
        ]),
        .target(name: "Input", dependencies: ["CaseCore", "Cleanup", .product(name: "TranscribeCpp", package: "TranscribeCpp")], swiftSettings: mainActor),
        .target(name: "NotchUI", dependencies: ["CaseCore"], swiftSettings: mainActor),
        .target(name: "PhoneLink", dependencies: ["CaseCore", "Brain", .product(name: "PocketKit", package: "PocketKit")], swiftSettings: mainActor),
        .target(name: "Setup", dependencies: ["CaseCore", "Safety", "Brain", "Hands", "NotchUI", "Knowledge"], swiftSettings: mainActor),

        .testTarget(name: "CaseCoreTests", dependencies: ["CaseCore"]),
        .testTarget(name: "MeetingsTests", dependencies: ["Meetings", "Input", "CaseCore"]),
        .testTarget(name: "BrainTests", dependencies: ["Brain"], resources: [.copy("Fixtures")]),
        .testTarget(name: "SafetyTests", dependencies: ["Safety"]),
        .testTarget(name: "HandsTests", dependencies: ["Hands", "CaseCore"]),
        .testTarget(name: "ConnectionsTests", dependencies: ["Connections", "Hands", "CaseCore"]),
        .testTarget(name: "InputTests", dependencies: ["Input"]),
        .testTarget(name: "CleanupTests", dependencies: ["Cleanup"], resources: [.copy("Fixtures")]),
        .testTarget(name: "NotesTests", dependencies: ["Notes", "CaseCore"]),
        .testTarget(name: "EmbeddingsTests", dependencies: ["Embeddings", "CaseCore", "Notes"]),
        .testTarget(name: "CaptureTests", dependencies: ["Capture", "Hands"]),
        .testTarget(name: "ToolsTests", dependencies: ["Tools", "Brain", "CaseCore", "Hands", "Connections", "Notes", "Meetings", "Knowledge"]),
        .testTarget(name: "KnowledgeTests", dependencies: ["Knowledge", "CaseCore"]),
        .testTarget(name: "NotchUITests", dependencies: ["NotchUI"], swiftSettings: mainActor),
        .testTarget(name: "PhoneLinkTests", dependencies: ["PhoneLink", "Brain", "CaseCore", .product(name: "PocketKit", package: "PocketKit")], swiftSettings: mainActor),
        .testTarget(name: "SetupTests", dependencies: ["Setup", "Brain", "CaseCore", "Hands", "NotchUI", "Knowledge"], swiftSettings: mainActor),
    ]
)
