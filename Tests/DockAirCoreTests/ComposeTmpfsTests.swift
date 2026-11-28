import Foundation
import Testing

@testable import DockAirCore

@Test(.enabled(if: (try? executablePath("docker-compose")) != nil))
func composeTmpfsTranslatesNormalizedSizesModesAndReadOnlyFlags() async throws {
    let compose = ProcessRunner(
        binary: try executablePath("docker-compose"),
        environment: ["DOCKER_CONFIG": "/var/empty", "DOCKER_HOST": "unix:///dev/null/disabled.sock"])
    let input = Pipe()
    defer { try? input.fileHandleForReading.close() }
    try input.fileHandleForWriting.write(
        contentsOf: Data(
            """
            services:
              app:
                image: alpine
                network_mode: none
                read_only: true
                shm_size: 12MiB
                tmpfs:
                  - /run
                  - /tmp:rw,nosuid,size=8m,mode=1777
                volumes:
                  - type: tmpfs
                    target: /mnt
                    read_only: true
                    tmpfs: {size: 4MiB, mode: 0555}
                  - type: tmpfs
                    target: /var/tmp
                    tmpfs: {size: 16MiB, mode: 01770}
                  - type: tmpfs
                    target: /media
            """.utf8))
    try input.fileHandleForWriting.close()
    let data = try await compose.checked(
        ["-p", "scratch", "-f", "-", "config", "--format", "json"], stdin: input.fileHandleForReading)
    let config = try #require(ComposeProject(config: data).services.first).config
    let host = config["HostConfig"]
    #expect(host["ReadonlyRootfs"] == true)
    #expect(host["ShmSize"] == 12_582_912)
    #expect(host["Tmpfs"] == ["/run": "", "/tmp": "rw,nosuid,size=8m,mode=1777"])
    let mounts = Dictionary(uniqueKeysWithValues: host["Mounts"].array.map { ($0["Target"].string, $0) })
    #expect(mounts["/mnt"]?["ReadOnly"] == true)
    #expect(mounts["/mnt"]?["TmpfsOptions"] == ["SizeBytes": 4_194_304, "Mode": 365])
    #expect(mounts["/var/tmp"]?["TmpfsOptions"] == ["SizeBytes": 16_777_216, "Mode": 1016])
    #expect(mounts["/media"]?["TmpfsOptions"] == .null)
    #expect(
        try Set(tmpfsMounts(config)) == [
            "/run", "/tmp:rw,nosuid,size=8m,mode=1777", "/mnt:ro,mode=555,size=4m", "/var/tmp:mode=1770,size=16m",
            "/media",
        ])
}

@Test func composeTmpfsChecksTargetsOptionsAndByteCountsBeforeCreatingResources() throws {
    func host(_ fields: [String: JSON]) throws -> JSON {
        var service: JSON = ["image": "alpine", "network_mode": "none"]
        for (key, value) in fields { service[key] = value }
        let model: JSON = ["name": "scratch", "services": ["app": service]]
        return try #require(ComposeProject(config: model.data()).services.first).config["HostConfig"]
    }
    #expect(try host(["read_only": false, "tmpfs": []]) == host([:]))
    #expect(try host(["tmpfs": ["/tmp:ro", "/tmp:rw"]])["Tmpfs"] == ["/tmp": "rw"])
    for fields: [String: JSON] in [
        ["read_only": "true"], ["tmpfs": "wrong shape"], ["tmpfs": [true]], ["tmpfs": [""]], ["tmpfs": ["/"]],
        ["tmpfs": ["relative:rw"]], ["tmpfs": ["/tmp:mode=7\0"]], ["tmpfs": ["/tmp", "/var/../tmp"]],
        ["shm_size": "-1"], ["shm_size": "9223372036854775808"], ["shm_size": true],
        ["volumes": [["type": "tmpfs", "target": "/tmp", "source": "/data"]]],
        ["volumes": [["type": "tmpfs", "target": "/tmp", "volume": [:]]]],
        ["volumes": [["type": "tmpfs", "target": "/tmp", "bind": [:]]]],
        ["volumes": [["type": "volume", "target": "/tmp", "tmpfs": ["size": "1024"]]]],
        ["volumes": [["type": "tmpfs", "target": "/tmp", "tmpfs": ["mode": 4096]]]],
        ["volumes": [["type": "tmpfs", "target": "/tmp", "tmpfs": ["mode": "1777"]]]],
        ["volumes": [["type": "tmpfs", "target": "/tmp", "tmpfs": ["size": "-1"]]]],
        ["volumes": [["type": "tmpfs", "target": "/tmp", "tmpfs": ["unknown": true]]]],
        ["tmpfs": ["/tmp"], "volumes": [["type": "tmpfs", "target": "/var/../tmp"]]],
        ["tmpfs": ["/tmp"], "volumes": [["type": "bind", "source": "/other", "target": "/tmp"]]],
    ] {
        #expect(throws: APIError.self) { try host(fields) }
    }
}
