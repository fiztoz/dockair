import ContainerAPIClient
import ContainerPersistence
import ContainerResource
import ContainerRuntimeClient
import Foundation
import Testing

@testable import DockAirCore

private func replacementFixtureConfiguration() -> ContainerConfiguration {
    ContainerConfiguration(
        id: "original",
        image: .init(
            reference: "demo:latest",
            descriptor: .init(
                mediaType: "application/vnd.oci.image.index.v1+json",
                digest: "sha256:" + String(repeating: "a", count: 64), size: 8)),
        process: .init(executable: "/bin/app", arguments: ["--serve"], environment: ["GREETING=hello"]))
}

@Test func prestartReplacementPreservesGuestNameResourcesVolumeAndFixedPort() throws {
    let previous = ContainerRecord(
        id: newID(), name: "original", runtimeName: "original", created: "now", config: ["Hostname": "my-host"],
        platform: "linux/arm64", mounts: [])
    var next = previous
    next.runtimeName = "staged"
    next.serviceDNSPath = "/private/example/resolver"
    next.config["NetworkingConfig"] = ["EndpointsConfig": ["blue": ["Aliases": ["backend"]], "bridge": [:]]]
    var current = replacementFixtureConfiguration()
    current.labels = nativeLabels(previous)
    current.networks = [.init(network: "default", options: .init(hostname: "my-host.dockair-original.", mtu: 1300))]
    current.publishedPorts = try Parser.publishPorts(["127.0.0.1:49000:8080"])
    current.resources.cpus = 3
    current.mounts = [.block(format: "ext4", source: "/private/db.ext4", destination: "/var/lib/db", options: [])]
    current.dns = .init(nameservers: ["192.0.2.1"])
    let candidate = try NativeRuntime.networkReplacementConfiguration(
        current, from: previous, to: next, primary: "blue", system: .init())
    #expect(candidate.id == next.runtimeName)
    #expect(candidate.networks.map(\.network) == ["blue", "default"])
    #expect(Set(candidate.networks.map { $0.options.hostname }).count == 2)
    #expect(
        candidate.networks.allSatisfy {
            $0.options.hostname.hasPrefix("my-host.") && $0.options.hostname != "my-host.dockair-original."
        })
    #expect(candidate.networks.last?.options.mtu == 1300)
    #expect(candidate.dns == nil)
    #expect(try JSON.encode(candidate.mounts.first) == JSON.encode(current.mounts.first))
    #expect(candidate.mounts.last?.source == next.serviceDNSPath)
    #expect(candidate.mounts.last?.destination == "/etc/resolv.conf")
    #expect(try JSON.encode(candidate.publishedPorts) == JSON.encode(current.publishedPorts))
    #expect(try JSON.encode(candidate.resources) == JSON.encode(current.resources))
    #expect(try JSON.encode(candidate.initProcess) == JSON.encode(current.initProcess))
    #expect(try JSON.encode(candidate.image) == JSON.encode(current.image))
    #expect(candidate.labels == current.labels)

    // A new gateway can precede the original Docker primary in Apple's NIC list.
    // MTU and fixed hardware addresses belong to network identities across staging.
    next.config["NetworkingConfig"]["EndpointsConfig"]["blue"]["GwPriority"] = 10
    next.config["NetworkingConfig"]["EndpointsConfig"]["blue"]["MacAddress"] = "02:ab:00:00:00:01"
    next.config["NetworkingConfig"]["EndpointsConfig"]["bridge"]["MacAddress"] = "02:ab:00:00:00:02"
    let routed = try NativeRuntime.networkReplacementConfiguration(
        current, from: previous, to: next, primary: "default", system: .init())
    #expect(routed.networks.map(\.network) == ["blue", "default"])
    #expect(routed.networks.map { $0.options.macAddress?.description } == ["02:ab:00:00:00:01", "02:ab:00:00:00:02"])
    #expect(routed.networks.last?.options.mtu == 1300)
}

@Test func prestartReplacementCopiesUploadedRootAndPreviouslyClonedBootFiles() throws {
    let temporary = try ArchiveWorkspace(parent: FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path)
    let root = URL(fileURLWithPath: temporary.directory)
    func file(_ name: String, _ bytes: String) throws -> URL {
        let location = root.appendingPathComponent(name)
        try Data(bytes.utf8).write(to: location)
        return location
    }
    let seed = try file("seed.ext4", "original image root")
    let initDisk = try file("init-source.ext4", "original init")
    let kernel = try file("kernel-source", "original kernel")
    let filesystem = Filesystem.block(format: "ext4", source: seed.path, destination: "/", options: [])
    let initFS = Filesystem.block(format: "ext4", source: initDisk.path, destination: "/", options: ["ro"])
    let original = replacementFixtureConfiguration()
    let donor = try ContainerResource.Bundle.create(
        path: root.appendingPathComponent("original"), initialFilesystem: initFS,
        kernel: .init(path: kernel, platform: .current), containerConfiguration: original,
        containerRootFilesystem: filesystem)
    try Data("uploaded before connect".utf8).write(to: donor.containerRootfsBlock)
    try Data("updated kernel source".utf8).write(to: kernel)
    try Data("updated init source".utf8).write(to: initDisk)
    var next = original
    next.id = "candidate"
    let target = root.appendingPathComponent(next.id)
    try RuntimeConfiguration(
        path: target, initialFilesystem: initFS, kernel: .init(path: kernel, platform: .current),
        containerConfiguration: next, containerRootFilesystem: filesystem, options: .default
    ).writeRuntimeConfiguration()
    let initial = try ArchiveInitialBundle(path: target)
    let disk = try ArchiveDiskClone(
        original: donor.containerRootfsBlock.path, cloned: root.appendingPathComponent("cloned").path)
    let staged = try initial.stage(disk: disk, directory: root.path, preservingBootFilesFrom: donor)
    try initial.publish(staged)
    let result = ContainerResource.Bundle(path: target)
    #expect(try result.configuration.id == "candidate")
    #expect(try result.containerRootfs.source == result.containerRootfsBlock.path)
    #expect(try Data(contentsOf: result.containerRootfsBlock) == Data("uploaded before connect".utf8))
    #expect(try Data(contentsOf: result.kernel.path) == Data("original kernel".utf8))
    #expect(try Data(contentsOf: URL(fileURLWithPath: result.initialFilesystem.source)) == Data("original init".utf8))
    #expect(try Data(contentsOf: donor.containerRootfsBlock) == Data("uploaded before connect".utf8))
}

@Test func internalNetworkReplacementPublishesOnTheNewRoutedNIC() throws {
    let previous = ContainerRecord(
        id: newID(), name: "original", runtimeName: "original", internalAttachments: ["private-net"], created: "",
        config: [
            "HostConfig": ["NetworkMode": "private-net", "PortBindings": ["8080/tcp": [["HostPort": "41002"]]]],
            "NetworkingConfig": ["EndpointsConfig": ["private-net": ["GwPriority": 10]]],
        ], platform: "", mounts: [])
    var next = previous
    next.runtimeName = "staged"
    next.config["NetworkingConfig"]["EndpointsConfig"]["public-net"] = ["GwPriority": 1]
    var native = replacementFixtureConfiguration()
    native.networks = [.init(network: "private-net", options: .init(hostname: "guest."))]
    let staged = try NativeRuntime.networkReplacementConfiguration(
        native, from: previous, to: next, primary: "private-net", system: .init())
    #expect(staged.networks.map(\.network) == ["public-net", "private-net"])
    #expect(staged.publishedPorts.map(\.hostPort) == [41002])
    #expect(staged.publishedPorts.map(\.containerPort) == [8080])
    next.internalAttachments = ["private-net", "public-net"]
    let isolated = try NativeRuntime.networkReplacementConfiguration(
        native, from: previous, to: next, primary: "private-net", system: .init())
    #expect(isolated.publishedPorts.isEmpty)
}
