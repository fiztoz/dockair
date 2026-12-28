// swift-tools-version: 6.2
import PackageDescription

let foundation = Package.Dependency.package(url: "https://github.com/apple/containerization.git", exact: "0.60.1")
let arguments = Package.Dependency.package(url: "https://github.com/apple/swift-argument-parser.git", from: "1.7.0")

let package = Package(
    name: "DockAir",
    platforms: [.macOS("26")],
    products: [
        .executable(name: "dockair", targets: ["DockAirCLI"]),
        .library(name: "DockAirCore", targets: ["DockAirCore"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/container.git", exact: "1.8.0"),
        foundation,
        .package(url: "https://github.com/apple/swift-nio.git", from: "2.80.0"),
        .package(url: "https://github.com/apple/swift-nio-http2.git", from: "1.42.0"),
        .package(url: "https://github.com/apple/swift-log.git", from: "1.10.1"),
        arguments,
        .package(url: "https://github.com/apple/swift-system.git", from: "1.6.4"),
    ],
    targets: [
        .target(
            name: "DockAirCore",
            dependencies: [
                .product(name: "ContainerAPIClient", package: "container"),
                .product(name: "ContainerClusterService", package: "container"),
                .product(name: "ContainerImagesService", package: "container"),
                .product(name: "ContainerXPC", package: "container"),
                .product(name: "TerminalProgress", package: "container"),
                .product(name: "ContainerResource", package: "container"),
                .product(name: "ContainerRuntimeClient", package: "container"),
                .product(name: "ContainerPersistence", package: "container"),
                .product(name: "Containerization", package: "containerization"),
                .product(name: "ContainerizationOCI", package: "containerization"),
                .product(name: "ContainerizationExtras", package: "containerization"),
                .product(name: "ContainerizationEXT4", package: "containerization"),
                .product(name: "ContainerizationArchive", package: "containerization"),
                .product(name: "SystemPackage", package: "swift-system"),
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOHTTP1", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "NIOHTTP2", package: "swift-nio-http2"),
                .product(name: "Logging", package: "swift-log"),
            ],
            swiftSettings: Context.environment["DOCKAIR_CI_SINGLE_FILE"] == "1"
                ? [.unsafeFlags(["-disable-batch-mode"], .when(configuration: .debug))] : nil),
        .executableTarget(
            name: "DockAirCLI",
            dependencies: [
                "DockAirCore", .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ]),
        .testTarget(name: "DockAirCoreTests", dependencies: ["DockAirCore"]),
    ]
)

// Only the standalone Cloud Hypervisor client is portable. Do not resolve Apple's XPC plugin on Linux.
#if os(Linux)
    package.products = []
    package.targets = []
    package.dependencies = [foundation, arguments]
#else
    package.products.append(.executable(name: "dockair-desktop", targets: ["DockAirDesktop"]))
    package.targets += [
        .executableTarget(name: "DockAirDesktop", dependencies: ["DockAirCore"]),
        .testTarget(name: "DockAirDesktopTests", dependencies: ["DockAirDesktop", "DockAirCore"]),
    ]
#endif
package.products.append(.executable(name: "dockair-cloud", targets: ["DockAirCloud"]))
package.targets += [
    .executableTarget(
        name: "DockAirCloud",
        dependencies: [
            .product(name: "CloudHypervisor", package: "containerization"),
            .product(name: "ArgumentParser", package: "swift-argument-parser"),
        ]),
    .testTarget(
        name: "DockAirCloudTests",
        dependencies: ["DockAirCloud", .product(name: "CloudHypervisor", package: "containerization")]),
]
