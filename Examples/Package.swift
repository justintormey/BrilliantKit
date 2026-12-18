// swift-tools-version: 6.0
import PackageDescription

// brilliant_sdk's Python examples, ported to Swift on BrilliantKit. A Mac command-line
// tool: `swift run brilliant-examples list`. See README.md.
let package = Package(
    name: "BrilliantKitExamples",
    platforms: [.macOS(.v14)],
    dependencies: [.package(path: "..")],
    targets: [
        .executableTarget(
            name: "brilliant-examples",
            dependencies: [.product(name: "BrilliantKit", package: "BrilliantKit")],
            path: "Sources/brilliant-examples",
            resources: [.copy("Lua"), .copy("Images"), .copy("Audio")]
        )
    ]
)
