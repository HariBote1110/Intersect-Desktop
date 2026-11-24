// swift-tools-version: 6.0
import PackageDescription

// Research code for stage V1 (boot Linux on a home-made VMM). Not part of the main package.
let package = Package(
    name: "vmm",
    platforms: [.macOS(.v15)],
    targets: [
        // Pure Swift parts (no Hypervisor.framework), testable with `swift test`.
        .target(name: "VMMCore", path: "Sources/VMMCore"),
        // libslirp (user-space NAT), found through pkg-config.
        .systemLibrary(
            name: "CSlirp",
            path: "Sources/CSlirp",
            pkgConfig: "slirp",
            providers: [.brew(["libslirp"])]
        ),
        .target(name: "VMMNet", dependencies: ["CSlirp", "VMMCore"], path: "Sources/VMMNet"),
        .executableTarget(
            name: "vmm",
            dependencies: ["VMMCore", "VMMNet"],
            path: "Sources/vmm",
            linkerSettings: [.linkedFramework("Hypervisor")]
        ),
        .testTarget(name: "VMMCoreTests", dependencies: ["VMMCore"], path: "Tests/VMMCoreTests"),
        .testTarget(name: "VMMNetTests", dependencies: ["VMMNet"], path: "Tests/VMMNetTests"),
        // User-mode NAT written in Swift, replacing libslirp (no external dependency).
        .target(name: "SecantNAT", path: "Sources/SecantNAT"),
        .testTarget(name: "SecantNATTests", dependencies: ["SecantNAT"], path: "Tests/SecantNATTests")
    ]
)
