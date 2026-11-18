// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "IntersectDesktop",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "IntersectCore", targets: ["IntersectCore"]),
        .library(name: "IntersectVZ", targets: ["IntersectVZ"]),
        .library(name: "IntersectQEMU", targets: ["IntersectQEMU"]),
        .library(name: "IntersectAgent", targets: ["IntersectAgent"]),
        .library(name: "IntersectRuntime", targets: ["IntersectRuntime"]),
        .library(name: "IntersectAppModel", targets: ["IntersectAppModel"]),
        .executable(name: "intersect", targets: ["intersect"]),
        .executable(name: "IntersectApp", targets: ["IntersectApp"])
    ],
    targets: [
        .target(name: "IntersectCore"),
        .target(name: "IntersectAgent"),
        .target(name: "IntersectVZ", dependencies: ["IntersectCore"]),
        .target(name: "IntersectQEMU", dependencies: ["IntersectCore"]),
        .target(name: "IntersectRuntime", dependencies: ["IntersectCore", "IntersectQEMU"]),
        .target(name: "IntersectAppModel", dependencies: ["IntersectCore", "IntersectRuntime"]),
        .target(name: "IntersectCLI", dependencies: ["IntersectCore", "IntersectQEMU", "IntersectRuntime"]),
        .executableTarget(name: "IntersectApp", dependencies: ["IntersectAppModel", "IntersectRuntime", "IntersectCore"]),
        .executableTarget(name: "intersect", dependencies: ["IntersectCLI"]),
        .testTarget(name: "IntersectCoreTests", dependencies: ["IntersectCore"]),
        .testTarget(name: "IntersectAgentTests", dependencies: ["IntersectAgent"]),
        .testTarget(name: "IntersectVZTests", dependencies: ["IntersectVZ", "IntersectCore"]),
        .testTarget(name: "IntersectQEMUTests", dependencies: ["IntersectQEMU", "IntersectCore"]),
        .testTarget(
            name: "IntersectRuntimeTests",
            dependencies: ["IntersectRuntime", "IntersectCore", "IntersectQEMU"]
        ),
        .testTarget(
            name: "IntersectAppModelTests",
            dependencies: ["IntersectAppModel", "IntersectRuntime", "IntersectCore"]
        ),
        .testTarget(
            name: "IntersectCLITests",
            dependencies: ["IntersectCLI", "IntersectCore", "IntersectQEMU"]
        )
    ]
)
