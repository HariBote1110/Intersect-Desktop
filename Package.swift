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
        .executable(name: "intersect", targets: ["intersect"])
    ],
    targets: [
        .target(name: "IntersectCore"),
        .target(name: "IntersectAgent"),
        .target(name: "IntersectVZ", dependencies: ["IntersectCore"]),
        .target(name: "IntersectQEMU", dependencies: ["IntersectCore"]),
        .target(name: "IntersectCLI", dependencies: ["IntersectCore", "IntersectQEMU"]),
        .executableTarget(name: "intersect", dependencies: ["IntersectCLI"]),
        .testTarget(name: "IntersectCoreTests", dependencies: ["IntersectCore"]),
        .testTarget(name: "IntersectAgentTests", dependencies: ["IntersectAgent"]),
        .testTarget(name: "IntersectVZTests", dependencies: ["IntersectVZ", "IntersectCore"]),
        .testTarget(name: "IntersectQEMUTests", dependencies: ["IntersectQEMU", "IntersectCore"]),
        .testTarget(
            name: "IntersectCLITests",
            dependencies: ["IntersectCLI", "IntersectCore", "IntersectQEMU"]
        )
    ]
)
