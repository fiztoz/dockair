import ContainerizationEXT4
import Foundation
import SystemPackage
import Testing

@testable import DockAirCore

/// An imported root filesystem whose `/data` entries carry PAX `SCHILY.xattr` records, a file
/// capability among them. Apple's unpacker writes them into the container's ext4 rootfs, and
/// copy-up must carry them into a new ext4 volume.
@Test(.enabled(if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil))
func nativeCopyUpKeepsExtendedAttributes() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = try await NativeRuntime()
    let store = try Store(directory: directory + "/state")
    let server = try await GatewayServer.start(
        gateway: Gateway(store: store, runtime: runtime), socket: directory + "/docker.sock")
    var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("DOCKER_") }
    environment["DOCKER_HOST"] = "unix://" + server.socket
    environment["DOCKER_CONFIG"] = directory + "/docker-config"
    try privateDirectory(environment["DOCKER_CONFIG"]!)
    let docker = ProcessRunner(binary: try executablePath("docker"), environment: environment)
    let suffix = String(newID().prefix(10))
    let image = "dockair-xattr-" + suffix + ":1"
    let volume = "dockair-xattr-" + suffix
    func command(_ args: [String]) async throws -> String {
        let result = try await docker.run(args, timeout: .seconds(120))
        try #require(result.code == 0, "\(args): \(String(decoding: result.stdout + result.stderr, as: UTF8.self))")
        return String(decoding: result.stdout, as: UTF8.self)
    }
    @Sendable func cleanup() async {
        for record in store.snapshot().containers.values { try? await runtime.delete(record.runtimeName, force: true) }
        _ = try? await docker.run(["volume", "rm", "-f", volume])
        _ = try? await docker.run(["rmi", "-f", image])
        await server.stop()
    }
    let script = #"""
        import io, sys, tarfile
        capability = bytes([1, 0, 0, 2, 0, 0x20, 0, 0] + [0] * 12).decode("latin-1")
        with tarfile.open(sys.argv[1], "w", format=tarfile.PAX_FORMAT) as tar:
            for name, mode, xattrs in [("data", 0o755, {"user.dir": "top"}),
                                       ("data/nested", 0o750, {"user.dockair": "nested-dir"})]:
                entry = tarfile.TarInfo(name)
                entry.type, entry.mode = tarfile.DIRTYPE, mode
                entry.pax_headers = {"SCHILY.xattr." + k: v for k, v in xattrs.items()}
                tar.addfile(entry)
            entry = tarfile.TarInfo("data/nested/ping")
            entry.size, entry.mode = 5, 0o755
            entry.pax_headers = {"SCHILY.xattr.user.dockair": "file", "SCHILY.xattr.security.capability": capability}
            tar.addfile(entry, io.BytesIO(b"proof"))
        """#
    do {
        let archive = directory + "/rootfs.tar"
        let built = try await ProcessRunner(binary: "/usr/bin/python3").run(["-I", "-c", script, archive])
        try #require(built.code == 0, "\(String(decoding: built.stderr, as: UTF8.self))")
        _ = try await command(["import", archive, image])
        _ = try await command(["volume", "create", "--opt", "type=ext4", "--opt", "size=256M", volume])
        _ = try await command(["create", "-v", volume + ":/data", image, "/data/nested/ping"])
        let mount = try #require(store.snapshot().containers.values.first?.mounts.first)
        #expect(mount.filesystem == "ext4")
        let entries = try #require(try ImageTree(rootfs: mount.source).entries(at: "/"))
        let byPath = Dictionary(uniqueKeysWithValues: entries.map { ($0.path, $0) })
        let capability = Data([1, 0, 0, 2, 0, 0x20, 0, 0] + [UInt8](repeating: 0, count: 12))
        #expect(byPath["nested"]?.xattrs == ["user.dockair": Data("nested-dir".utf8)])
        #expect(
            byPath["nested/ping"]?.xattrs == ["user.dockair": Data("file".utf8), "security.capability": capability])
        #expect(
            try EXT4.EXT4Reader(blockDevice: FilePath(mount.source)).readFile(at: FilePath("/nested/ping"))
                == Data("proof".utf8))
        await cleanup()
    } catch {
        await cleanup()
        throw error
    }
}
