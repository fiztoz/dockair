// swift-tools-version: 6.3
import PackageDescription

// Build Apple's vmexec and its Linux runtime support directly from the pinned
// source trees staged by build.py. Image transport and guest RPC live in PID 1.
let logging: Target.Dependency = .product(name: "Logging", package: "swift-log")
let system: Target.Dependency = .product(name: "SystemPackage", package: "swift-system")

let package = Package(
    name: "DockAirGuestExecution",
    products: [.executable(name: "vmexec", targets: ["vmexec"])],
    dependencies: [
        .package(path: "dependencies/swift-argument-parser"),
        .package(path: "dependencies/swift-log"),
        .package(path: "dependencies/swift-system"),
    ],
    targets: [
        .target(name: "CShim"),
        .target(name: "ContainerizationError"),
        .target(
            name: "ContainerizationOS",
            dependencies: ["CShim", "ContainerizationError", logging, system],
            exclude: ["README.md"]
        ),
        .target(name: "ContainerizationOCI", dependencies: ["ContainerizationError", "ContainerizationOS"]),
        .target(name: "LCShim", path: "vminitd/Sources/LCShim"),
        .target(
            name: "Cgroup",
            dependencies: ["ContainerizationOCI", "ContainerizationOS", "LCShim", logging, system],
            path: "vminitd/Sources/Cgroup"
        ),
        .executableTarget(
            name: "vmexec",
            dependencies: [
                "ContainerizationError", "ContainerizationOCI", "ContainerizationOS", "Cgroup", "LCShim",
                logging, system, .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ],
            path: "vminitd/Sources/vmexec"
        ),
    ]
)
