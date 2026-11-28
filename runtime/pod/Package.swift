// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "DockAirPodProbe",
    platforms: [.macOS("26")],
    dependencies: [
        .package(url: "https://github.com/apple/containerization.git", exact: "0.54.0")
    ],
    targets: [
        .target(name: "PodStdio"),
        .executableTarget(
            name: "PodProbe",
            dependencies: [.product(name: "Containerization", package: "containerization")]),
        .executableTarget(
            name: "PodSupervisor",
            dependencies: [
                "PodStdio",
                .product(name: "Containerization", package: "containerization"),
                .product(name: "ContainerizationEXT4", package: "containerization"),
            ]),
    ])
