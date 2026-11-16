// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "IntersectDesktop",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "IntersectCore", targets: ["IntersectCore"])
    ],
    targets: [
        .target(name: "IntersectCore"),
        .testTarget(name: "IntersectCoreTests", dependencies: ["IntersectCore"])
    ]
)
