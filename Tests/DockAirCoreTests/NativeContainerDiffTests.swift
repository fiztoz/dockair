import ContainerAPIClient
import Foundation
import Testing

@testable import DockAirCore

/// Scoped cached-image proof: one 256 MiB workload, transient 512 MiB networkless inspectors,
/// one random test-only image alias, and no changes to services, contexts or shared images.
@Test(
    .enabled(
        if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil
            && ProcessInfo.processInfo.environment["DOCKAIR_TEST_CONTAINER_DIFF"] == "1"))
func nativeDockerContainerDiff() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = try await NativeRuntime()
    let cached = try await ClientImage.list()
    let base = try #require(cached.first { $0.reference == "docker.io/library/alpine:3.22" })
    let replacement = try #require(cached.first { $0.reference == containerDiffHelperImage })
    try await runtime.verifyDiffHelperPrerequisites()
    let baseline = Set(try await runtime.containers().map { $0["id"].string })
    let store = try Store(directory: directory + "/state")
    let gateway = Gateway(store: store, runtime: runtime)
    var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("DOCKER_") }
    environment["DOCKER_CONFIG"] = directory + "/docker-config"
    try privateDirectory(environment["DOCKER_CONFIG"]!)
    let server = try await GatewayServer.start(gateway: gateway, socket: directory + "/docker.sock")
    environment["DOCKER_HOST"] = "unix://" + server.socket
    let docker = try ProcessRunner(binary: executablePath("docker"), environment: environment)
    let name = "dockair-diff-check-" + newID().prefix(12)
    let alias = "docker.io/library/dockair-diff-base-" + newID().prefix(12) + ":test"
    var ownedIDs: Set<String> = []
    func cleanup() async {
        for record in store.snapshot().containers.values {
            _ = try? await docker.run(["rm", "-f", record.id], timeout: .seconds(30))
            if !baseline.contains(record.runtimeName),
                let native = try? await runtime.container(record.runtimeName),
                native["configuration"]["labels"]["io.dockair.id"].string == record.id
            {
                try? await runtime.delete(record.runtimeName, force: true)
            }
        }
        if let containers = try? await runtime.containers() {
            for native in containers where !baseline.contains(native["id"].string) {
                let labels = native["configuration"]["labels"]
                if ownedIDs.contains(labels["io.dockair.diff.parent"].string), !labels["io.dockair.id"].string.isEmpty {
                    try? await runtime.delete(native["id"].string, force: true)
                }
            }
        }
        await server.stop()
        if let images = try? await ClientImage.list(), let image = images.first(where: { $0.reference == alias }),
            [base.descriptor.digest, replacement.descriptor.digest].contains(image.descriptor.digest)
        {
            try? await runtime.deleteImage(alias)
        }
    }
    do {
        try await runtime.tag(base.reference, target: alias)
        let created = try await docker.run(
            [
                "create", "--pull=never", "--name", String(name), "--network", "none", "--memory", "256m", "--cpus",
                "1", alias, "sleep", "300",
            ],
            timeout: .seconds(60))
        try #require(created.code == 0, "\(String(decoding: created.stderr, as: UTF8.self))")
        let record = try store.container(String(name))
        ownedIDs.insert(record.id)
        let initial = try await docker.run(["diff", String(name)], timeout: .seconds(180))
        try #require(initial.code == 0, "\(String(decoding: initial.stderr, as: UTF8.self))")
        #expect(initial.stdout.isEmpty, "\(String(decoding: initial.stdout, as: UTF8.self))")
        let started = try await docker.run(["start", String(name)], timeout: .seconds(60))
        try #require(started.code == 0, "\(String(decoding: started.stderr, as: UTF8.self))")
        // Retag only our unique alias. The container must still compare against Alpine A, not Python B.
        try await runtime.tag(replacement.reference, target: alias)
        let edited = try await docker.run(
            [
                "exec", String(name), "sh", "-c",
                """
                set -eu
                mkdir -p /dockair-diff-proof/sub /dockair-diff-proof/private
                printf 'private\\n' > /dockair-diff-proof/private/hidden
                chown 123:456 /dockair-diff-proof/private
                chmod 000 /dockair-diff-proof/private
                printf 'added\\n' > /dockair-diff-proof/added
                printf 'nested\\n' > /dockair-diff-proof/sub/file
                ln /dockair-diff-proof/added /dockair-diff-proof/hardlink
                ln -s /etc /dockair-diff-proof/link
                mkfifo /dockair-diff-proof/fifo
                printf 'owned diff test\\n' >> /etc/issue
                chmod 600 /etc/passwd
                rm /etc/alpine-release
                """,
            ], timeout: .seconds(30))
        try #require(edited.code == 0, "\(String(decoding: edited.stderr, as: UTF8.self))")
        let diff = try await docker.run(["diff", String(name)], timeout: .seconds(180))
        try #require(diff.code == 0, "\(String(decoding: diff.stderr, as: UTF8.self))")
        let lines = Set(String(decoding: diff.stdout, as: UTF8.self).split(separator: "\n").map(String.init))
        for line in [
            "A /dockair-diff-proof", "A /dockair-diff-proof/added", "A /dockair-diff-proof/fifo",
            "A /dockair-diff-proof/hardlink", "A /dockair-diff-proof/link", "A /dockair-diff-proof/sub/file",
            "A /dockair-diff-proof/private/hidden", "C /etc/issue", "C /etc/passwd", "D /etc/alpine-release",
        ] {
            #expect(lines.contains(line), "missing \(line): \(lines.sorted())")
        }
        #expect(!lines.contains { $0.contains("/link/passwd") || $0.contains("/usr/local/bin/python") })
        let response = await gateway.handle(try Request(method: "GET", uri: "/v1.45/containers/\(record.id)/changes/"))
        try #require(response.status == 200, "\(String(decoding: response.body, as: UTF8.self))")
        let changes = try JSON.decode(response.body).array
        #expect(changes.contains(["Path": "/dockair-diff-proof/fifo", "Kind": 1]))
        #expect(changes.contains(["Path": "/etc/alpine-release", "Kind": 2]))
        #expect(
            !changes.contains {
                diffPathIsExcluded(
                    $0["Path"].string,
                    excluding: ["/proc", "/sys", "/dev", "/etc/hosts", "/etc/hostname", "/etc/resolv.conf"])
            })
        let intact = try await docker.run([
            "exec", String(name), "sh", "-c",
            "test -p /dockair-diff-proof/fifo && test -L /dockair-diff-proof/link && test ! -e /dockair-diff-base && test ! -e /dockair-diff-current",
        ])
        #expect(intact.code == 0, "diff inspection changed the workload filesystem")
        #expect(Set(try await runtime.containers().map { $0["id"].string }) == baseline.union([record.runtimeName]))
        #expect(
            try FileManager.default.contentsOfDirectory(atPath: store.directory).allSatisfy { !$0.hasPrefix("diff-") })
        let stopped = try await docker.run(["stop", "--time", "2", String(name)], timeout: .seconds(30))
        try #require(stopped.code == 0)
        let stoppedDiff = await gateway.handle(try Request(method: "GET", uri: "/containers/\(record.id)/changes"))
        if stoppedDiff.status == 200 {
            #expect(try JSON.decode(stoppedDiff.body).array.contains(["Path": "/dockair-diff-proof/added", "Kind": 1]))
            print("native diff stopped snapshot: clean, compared successfully")
        } else {
            #expect(
                stoppedDiff.status == 409
                    && String(decoding: stoppedDiff.body, as: UTF8.self).contains("clean ext4 snapshot"),
                "\(String(decoding: stoppedDiff.body, as: UTF8.self))")
            print("native diff stopped snapshot: unclean, correctly refused without recovery")
        }
        let removed = try await docker.run(["rm", String(name)], timeout: .seconds(30))
        #expect(removed.code == 0)
        await cleanup()
        #expect(store.snapshot().containers.isEmpty)
        #expect(Set(try await runtime.containers().map { $0["id"].string }) == baseline)
        #expect(!(try await ClientImage.list()).contains { $0.reference == alias })
    } catch {
        await cleanup()
        throw error
    }
}
