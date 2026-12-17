// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "BrilliantKit",
    platforms: [
        .iOS(.v17)
    ],
    products: [
        .library(
            name: "BrilliantKit",
            targets: ["BrilliantKit"]
        ),
        // Optional: spoken conversations with Google's Gemini Live through the glasses.
        .library(
            name: "BrilliantKitGemini",
            targets: ["BrilliantKitGemini"]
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
            resources: [.copy("Resources/halo_app.lua")]
        ),
        .target(
            name: "BrilliantKitGemini",
            dependencies: ["BrilliantKit"],
            path: "Sources/BrilliantKitGemini"
        ),
        .testTarget(
            name: "BrilliantKitTests",
            dependencies: ["BrilliantKit", "BrilliantKitGemini", "CLC3"],
            path: "Tests/BrilliantKitTests"
        )
    ]
)
