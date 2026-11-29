// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "IntersectDesktop",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "IntersectCore", targets: ["IntersectCore"]),
        .library(name: "IntersectVZ", targets: ["IntersectVZ"]),
        .library(name: "IntersectQEMU", targets: ["IntersectQEMU"]),
        .library(name: "IntersectAgent", targets: ["IntersectAgent"]),
        .library(name: "IntersectRuntime", targets: ["IntersectRuntime"]),
        .library(name: "IntersectAppModel", targets: ["IntersectAppModel"]),
        .library(name: "SecantCore", targets: ["SecantCore"]),
        .library(name: "SecantNAT", targets: ["SecantNAT"]),
        .library(name: "SecantMachine", targets: ["SecantMachine"]),
        .library(name: "SecantDisplay", targets: ["SecantDisplay"]),
        .library(name: "SecantVirgl", targets: ["SecantVirgl"]),
        .executable(name: "intersect", targets: ["intersect"]),
        .executable(name: "IntersectApp", targets: ["IntersectApp"]),
        .executable(name: "secant", targets: ["secant"]),
        .executable(name: "secant-restart-check", targets: ["secant-restart-check"])
    ],
    targets: [
        .target(name: "IntersectCore"),
        .target(name: "IntersectAgent"),
        .target(name: "IntersectVZ", dependencies: ["IntersectCore"]),
        .target(name: "IntersectQEMU", dependencies: ["IntersectCore"]),
        .target(
            name: "IntersectRuntime",
            dependencies: ["IntersectCore", "IntersectQEMU", "IntersectSecant", "SecantMachine"],
            linkerSettings: [.linkedFramework("Hypervisor")]
        ),
        .target(name: "IntersectAppModel", dependencies: ["IntersectCore", "IntersectRuntime", "IntersectUnattend"]),
        // Plans Secant launches from a VM bundle (I1), used by IntersectRuntime (I2).
        .target(name: "IntersectSecant", dependencies: ["IntersectCore", "SecantMachine"]),
        .target(name: "IntersectCLI", dependencies: ["IntersectCore", "IntersectQEMU", "IntersectRuntime", "IntersectSecant"]),
        .executableTarget(
            name: "IntersectApp",
            dependencies: ["IntersectAppModel", "IntersectRuntime", "IntersectCore", "SecantDisplay", "SecantMachine", "IntersectUnattend"]
        ),
        .executableTarget(name: "intersect", dependencies: ["IntersectCLI"]),
        // Secant Engine: our own VMM. Pure Swift parts are testable without Hypervisor.framework.
        .target(name: "SecantCore"),
        // User-mode NAT written in Swift, replacing libslirp (no external dependency).
        .target(name: "SecantNAT"),
        // Machine options as a value type, shared by the CLI and later by the app.
        .target(
            name: "SecantMachine",
            dependencies: ["SecantCore", "SecantNAT", "SecantTPM", "SecantVirgl"],
            linkerSettings: [.linkedFramework("Hypervisor")]
        ),
        // Display window and clipboard bridge (S9). Used by the CLI and, later, by the app's main thread.
        .target(
            name: "SecantDisplay",
            dependencies: ["SecantCore", "SecantMachine"]
        ),
        .executableTarget(
            name: "secant",
            dependencies: ["SecantCore", "SecantNAT", "SecantMachine", "SecantDisplay"],
            linkerSettings: [.linkedFramework("Hypervisor")]
        ),
        // Builds, starts and stops two machines in one process (S7). Run by hand only.
        .executableTarget(
            name: "secant-restart-check",
            dependencies: ["SecantMachine"],
            linkerSettings: [.linkedFramework("Hypervisor")]
        ),
        .testTarget(name: "IntersectCoreTests", dependencies: ["IntersectCore"]),
        .testTarget(name: "IntersectAgentTests", dependencies: ["IntersectAgent"]),
        .testTarget(name: "IntersectVZTests", dependencies: ["IntersectVZ", "IntersectCore"]),
        .testTarget(name: "IntersectQEMUTests", dependencies: ["IntersectQEMU", "IntersectCore"]),
        .testTarget(
            name: "IntersectRuntimeTests",
            dependencies: ["IntersectRuntime", "IntersectCore", "IntersectQEMU", "IntersectSecant", "SecantMachine"]
        ),
        .testTarget(
            name: "IntersectAppModelTests",
            dependencies: ["IntersectAppModel", "IntersectRuntime", "IntersectCore", "IntersectUnattend"]
        ),
        .testTarget(
            name: "IntersectCLITests",
            dependencies: ["IntersectCLI", "IntersectCore", "IntersectQEMU", "IntersectRuntime", "IntersectSecant"]
        ),
        .testTarget(
            name: "IntersectSecantTests",
            dependencies: ["IntersectSecant", "IntersectCore", "SecantMachine"]
        ),
        .testTarget(name: "SecantCoreTests", dependencies: ["SecantCore"]),
        .testTarget(name: "SecantNATTests", dependencies: ["SecantNAT"]),
        .testTarget(name: "SecantMachineTests", dependencies: ["SecantMachine"]),
        .testTarget(name: "SecantDisplayTests", dependencies: ["SecantDisplay", "SecantCore"]),
        // C shim that dlopens virglrenderer, libEGL and libGLESv2 from a prefix (E3, U1). No link-time dependency.
        .target(name: "CVirglShim", path: "Sources/CVirglShim", publicHeadersPath: "include"),
        // 3D renderer behind GPU3DBackend: virglrenderer + ANGLE, loaded at run time (E3, U1).
        .target(name: "SecantVirgl", dependencies: ["SecantCore", "CVirglShim"]),
        .testTarget(name: "SecantVirglTests", dependencies: ["SecantVirgl", "SecantCore"]),
        // Vendored TPM 2.0 reference (v1.83r1) with OpenSSL, built by tools/tpm/build-secant-tpm-core.sh.
        .binaryTarget(name: "SecantTPMCore", path: "Vendor/SecantTPMCore.xcframework"),
        // Swift face of the Secant TPM engine (T2): one engine per process, state saved atomically.
        .target(name: "SecantTPM", dependencies: ["SecantTPMCore"]),
        .testTarget(name: "SecantTPMTests", dependencies: ["SecantTPM", "SecantCore"]),
        // Windows unattended-install answer file and first-logon script (W3). Pure Swift, no dependencies.
        .target(name: "IntersectUnattend"),
        .testTarget(name: "IntersectUnattendTests", dependencies: ["IntersectUnattend"])
    ]
)
