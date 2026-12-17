// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "BrilliantKit",
    platforms: [
        .iOS(.v17),
        .macOS(.v14)
    ],
    products: [
        .library(
            name: "BrilliantKit",
            targets: ["BrilliantKit"]
        ),
        // Optional: spoken conversations with Google's Gemini Live through the glasses.
        .library(
            name: "BrilliantGemini",
            targets: ["BrilliantGemini"]
        ),
        // Optional: spoken conversations with an ElevenLabs agent through the glasses.
        .library(
            name: "BrilliantElevenLabs",
            targets: ["BrilliantElevenLabs"]
        )
    ],
    targets: [
        // Google liblc3, vendored unmodified (Sources/CLC3/VENDORED.md). Apache-2.0.
        .target(
            name: "CLC3",
            path: "Sources/CLC3",
            exclude: ["LICENSE", "VENDORED.md"],
            sources: ["src"],
            publicHeadersPath: "include",
            cSettings: [
                .define("LC3_PLUS", to: "0"),     // Bluetooth LC3 only: no 2.5/5 ms frames
                .define("LC3_PLUS_HR", to: "0")   // no 48k/96k high-resolution mode
            ]
        ),
        .target(
            name: "BrilliantKit",
            dependencies: ["CLC3"],
            path: "Sources/BrilliantKit",
            resources: [.copy("Resources/halo_app.lua"), .copy("Resources/sdk-lua")]
        ),
        // Internal, not a product: the glasses side of a spoken conversation that every
        // voice service shares (reply routing, the iPhone's audio, the lens, the
        // microphone, photos). Its API is `package` access, so apps never see it.
        .target(
            name: "BrilliantVoiceCore",
            dependencies: ["BrilliantKit"],
            path: "Sources/BrilliantVoiceCore"
        ),
        .target(
            name: "BrilliantGemini",
            dependencies: ["BrilliantKit", "BrilliantVoiceCore"],
            path: "Sources/BrilliantGemini"
        ),
        .target(
            name: "BrilliantElevenLabs",
            dependencies: ["BrilliantKit", "BrilliantVoiceCore"],
            path: "Sources/BrilliantElevenLabs"
        ),
        .testTarget(
            name: "BrilliantKitTests",
            dependencies: ["BrilliantKit", "BrilliantVoiceCore", "BrilliantGemini", "BrilliantElevenLabs", "CLC3"],
            path: "Tests/BrilliantKitTests",
            exclude: ["Fixtures"]
        )
    ]
)
