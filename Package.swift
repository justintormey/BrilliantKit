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
        )
    ],
    targets: [
        .target(
            name: "BrilliantKit",
            dependencies: [],
            path: "Sources/BrilliantKit",
            resources: [.copy("Resources/halo_app.lua")]
        ),
        .testTarget(
            name: "BrilliantKitTests",
            dependencies: ["BrilliantKit"],
            path: "Tests/BrilliantKitTests"
        )
    ]
)
