// swift-tools-version: 6.0
import PackageDescription

// Research code for stage V1 (boot Linux on a home-made VMM). Not part of the main package.
let package = Package(
    name: "v1",
    platforms: [.macOS(.v15)],
    targets: [
        // Pure Swift parts (no Hypervisor.framework), testable with `swift test`.
        .target(name: "V1Core", path: "Sources/V1Core"),
        .executableTarget(
            name: "v1",
            dependencies: ["V1Core"],
            path: "Sources/v1",
            linkerSettings: [.linkedFramework("Hypervisor")]
        ),
        .testTarget(name: "V1CoreTests", dependencies: ["V1Core"], path: "Tests/V1CoreTests")
    ]
)
