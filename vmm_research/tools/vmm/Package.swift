// swift-tools-version: 6.0
import PackageDescription

// Research code for stage V1 (boot Linux on a home-made VMM). Not part of the main package.
let package = Package(
    name: "vmm",
    platforms: [.macOS(.v15)],
    targets: [
        // Pure Swift parts (no Hypervisor.framework), testable with `swift test`.
        .target(name: "VMMCore", path: "Sources/VMMCore"),
        .executableTarget(
            name: "vmm",
            dependencies: ["VMMCore"],
            path: "Sources/vmm",
            linkerSettings: [.linkedFramework("Hypervisor")]
        ),
        .testTarget(name: "VMMCoreTests", dependencies: ["VMMCore"], path: "Tests/VMMCoreTests")
    ]
)
