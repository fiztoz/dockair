import Darwin
import Foundation
import Testing

@testable import DockAirCore

private let app = KubernetesRuntime.Image(reference: "docker.io/lab/app:dev", id: "sha256:a")
private let web = KubernetesRuntime.Image(reference: "docker.io/lab/web:latest", id: "sha256:b")

@Test func kubernetesLoadsLocalImagesAndLeavesNoArchive() async throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: root) }
    let fixture = ClusterFixture()
    let client = fixture.client(root)
    _ = try await client.run(createDev)
    await fixture.stock(["lab/app:dev": app, "lab/web": web], announceAfter: 2)
    let files = try FileManager.default.contentsOfDirectory(atPath: root + "/k8s").sorted()
    // The node learns of the image a moment after the import returns.
    #expect(try await client.load("dev", images: ["lab/app:dev"]) == "Loaded docker.io/lab/app:dev into dev")
    let both = try await client.load("dev", images: ["lab/app:dev", "lab/web"])
    #expect(both.contains("Loaded docker.io/lab/app:dev into dev\nLoaded docker.io/lab/web:latest into dev\n"))
    #expect(both.contains("imagePullPolicy: IfNotPresent"))
    #expect(await fixture.imports == [Data("lab/app:dev".utf8), Data("lab/app:dev lab/web".utf8)])
    #expect(try FileManager.default.contentsOfDirectory(atPath: root + "/k8s").sorted() == files)
}

@Test func kubernetesLoadRefusesWhatPodsCouldNotRun() async throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: root) }
    let fixture = ClusterFixture()
    let client = fixture.client(root)
    await fixture.stock(["lab/app:dev": app])
    func refusal(_ images: [String], _ name: String = "dev") async -> String {
        do { return "loaded: " + (try await client.load(name, images: images)) } catch { return "\(error)" }
    }
    #expect(await refusal(["lab/app:dev"]) == "No such DockAir Kubernetes cluster: dev")
    _ = try await client.run(createDev)
    let digest = String(repeating: "a", count: 64)
    #expect(await refusal([]).contains("at least one image"))
    for name in [digest, "sha256:" + digest, "lab/app@sha256:" + digest, "lab/app:dev@sha256:" + digest] {
        #expect(await refusal([name]).contains("by name and tag"))
    }
    #expect(await refusal(["lab/app:dev", "lab/absent:1"]) == "No such image: lab/absent:1")
    #expect(await fixture.imports.isEmpty)

    let live = await fixture.live
    let id = await fixture.id
    var stopped = live
    stopped.clusters[id] = .init(
        created: try #require(live.clusters[id]).created, version: "v1.35.5", state: "stopped", nodes: [id],
        shared: false)
    var replaced = live
    replaced.nodes[id] = .init(created: Date(), isCluster: true, address: nil)
    for (inventory, state) in [(stopped, "stopped"), (replaced, "changed"), (.init(root: live.root), "missing")] {
        await fixture.replace(inventory)
        #expect(await refusal(["lab/app:dev"]) == "cannot load images into dev: \(state)")
    }
    #expect(await fixture.imports.isEmpty)
}

/// A build that retags the name during the load would otherwise report the old image as loaded.
@Test func kubernetesLoadReportsAnImageThatChangedOnTheWay() async throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: root) }
    let fixture = ClusterFixture()
    let client = fixture.client(root)
    _ = try await client.run(createDev)
    await fixture.stock(["lab/app:dev": app], announceAfter: 100)
    await #expect(throws: APIError.self) { try await client.load("dev", images: ["lab/app:dev"]) }
    #expect(try FileManager.default.contentsOfDirectory(atPath: root + "/k8s").count == 2)
}

@Test func kubernetesStreamsArchivesToTheNodeAndExplainsFailures() async throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: root) }
    let script = """
        #!/bin/sh
        case "$*" in
        system*) echo '{"status":"running","client":{"version":"1.8.0"},"server":{"version":"1.8.0"},"paths":{"appRoot":"/r"}}' ;;
        *crictl*gone*) exit 1 ;;
        *crictl*) echo sha256:a ;;
        *) echo "$*" > '\(root)/args'; cat > '\(root)/seen'; echo 'unpacking' >&2; echo 'ctr: no space left on device' >&2
           test ! -e '\(root)/full' ;;
        esac
        """
    try script.write(toFile: root + "/container", atomically: true, encoding: .utf8)
    try #require(chmod(root + "/container", 0o700) == 0)
    let runtime = KubernetesRuntime.apple(root + "/container", environment: ["PATH": "/usr/bin:/bin"])
    // Larger than a pipe buffer, which a write without a reader would block on.
    let archive = URL(fileURLWithPath: root + "/images.tar")
    let data = Data(repeating: 7, count: 1 << 20)
    try data.write(to: archive)
    try await runtime.importImages(FileHandle(forReadingFrom: archive), "node", "/r")
    #expect(try Data(contentsOf: URL(fileURLWithPath: root + "/seen")) == data)
    let args = try String(contentsOfFile: root + "/args", encoding: .utf8)
    #expect(args == "exec -i node ctr --namespace k8s.io images import --local --snapshotter native -\n")
    #expect(try await runtime.imageID("docker.io/lab/app:dev", "node", "/r") == "sha256:a")
    #expect(try await runtime.imageID("docker.io/lab/gone:dev", "node", "/r") == nil)

    try Data().write(to: URL(fileURLWithPath: root + "/full"))
    let error = await #expect(throws: APIError.self) {
        try await runtime.importImages(FileHandle(forReadingFrom: archive), "node", "/r")
    }
    #expect(error?.message.hasSuffix("ctr: no space left on device") == true)
}
