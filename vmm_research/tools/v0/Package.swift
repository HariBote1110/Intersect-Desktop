// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "v0",
    platforms: [
        .macOS(.v15)
    ],
    targets: [
        .executableTarget(
            name: "v0",
            linkerSettings: [
                .linkedFramework("Hypervisor")
            ]
        )
    ]
)
