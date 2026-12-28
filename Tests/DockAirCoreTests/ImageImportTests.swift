import CryptoKit
import Foundation
import Synchronization
import Testing

@testable import DockAirCore

let ustarMagic = "ustar\0" + "00"
let gnuMagic = "ustar  \0"

/// One ustar header and its padded body.
func rootfsTarEntry(
    _ name: String, type: UInt8 = 48, link: String = "", content: Data = Data(), mode: Int = 0o644, uid: Int = 0,
    major: Int = 0, minor: Int = 0, magic: String = ustarMagic
) -> Data {
    var header = Data(repeating: 0, count: 512)
    func put(_ text: String, _ offset: Int) {
        header.replaceSubrange(offset..<offset + text.utf8.count, with: text.utf8)
    }
    put(name, 0)
    put(String(format: "%07o", mode) + "\0", 100)
    put(String(format: "%07o", uid) + "\0", 108)
    put("0000000\0", 116)
    put(String(format: "%011o", content.count) + "\0", 124)
    put("00000000000\0", 136)
    header[156] = type
    put(link, 157)
    put(magic, 257)
    put(String(format: "%07o", major) + "\0", 329)
    put(String(format: "%07o", minor) + "\0", 337)
    for index in 148..<156 { header[index] = 32 }
    put(String(format: "%06o", header.reduce(0) { $0 + Int($1) }) + "\0 ", 148)
    return header + content + Data(repeating: 0, count: (512 - content.count % 512) % 512)
}

/// A header whose uid uses GNU's base-256 form, which reaches past the octal field's limit.
func rootfsTarEntryWithBase256Owner(_ name: String, uid: Int) -> Data {
    var entry = rootfsTarEntry(name)
    var field = Data([0x80, 0, 0, 0, 0, 0, 0, 0])
    for index in 0..<4 { field[7 - index] = UInt8(truncatingIfNeeded: uid >> (8 * index)) }
    entry.replaceSubrange(108..<116, with: field)
    for index in 148..<156 { entry[index] = 32 }
    let checksum = entry[0..<512].reduce(0) { $0 + Int($1) }
    entry.replaceSubrange(148..<156, with: Data((String(format: "%06o", checksum) + "\0 ").utf8))
    return entry
}

/// Edits the first header of `entry` and seals its checksum again.
func rootfsTarEntryEdited(_ entry: Data, _ edit: (inout Data) -> Void) -> Data {
    var result = entry
    edit(&result)
    for index in 148..<156 { result[index] = 32 }
    let checksum = result[0..<512].reduce(0) { $0 + Int($1) }
    result.replaceSubrange(148..<156, with: Data((String(format: "%06o", checksum) + "\0 ").utf8))
    return result
}

/// One pax record: the length counts its own digits.
private func paxRecord(_ key: String, _ value: String) -> Data {
    let body = " \(key)=\(value)\n"
    var length = body.utf8.count + 1
    while String(length).utf8.count + body.utf8.count != length { length = String(length).utf8.count + body.utf8.count }
    return Data("\(length)\(body)".utf8)
}

func rootfsPaxHeader(_ records: [(String, String)]) -> Data {
    rootfsTarEntry(
        "PaxHeader/entry", type: 120, content: records.map { paxRecord($0.0, $0.1) }.reduce(Data(), +))
}

func rootfsTar(_ entries: [Data]) -> Data { entries.reduce(Data(), +) + Data(repeating: 0, count: 1024) }

/// A small root filesystem: directories, a file, a symlink and a hardlink.
private func sampleRootfs() -> Data {
    rootfsTar([
        rootfsTarEntry("etc/", type: 53, mode: 0o755),
        rootfsTarEntry("etc/os-release", content: Data("ID=imported\n".utf8)),
        rootfsTarEntry("etc/release-link", type: 50, link: "os-release"),
        rootfsTarEntry("etc/release-hard", type: 49, link: "etc/os-release"),
    ])
}

/// A tar of one file, compressed by Python's `lzma`; Apple's macOS ships no xz tool to build it here.
private let xzRootfs = Data(
    base64Encoded:
        "/Td6WFoAAAFpIt42AgAhARYAAAB0L+Wj4Cf/AG5dADKdCIYUqFwnkme6RssZhkRI4lCOeZxfhOpYkLGy1WhO2TFauZf26Rw1CaYFqnjBPXEqOoYtXLNWGzri7d/F4b0HVNY99cXa49u2cM1qLDX7Ps0k0XJ9aM31x9AaDIKGGqUraCNRD7GzzSiORvYAAAAACEMM4QABhgGAUAAAI5I5tz4wDYsCAAAAAAFZWg=="
)!

private func compressed(_ data: Data, with tool: String, in directory: String) async throws -> Data {
    let input = directory + "/compress-input-" + newID()
    let output = input + ".out"
    try data.write(to: URL(fileURLWithPath: input))
    _ = try await ProcessRunner(binary: "/bin/sh").checked([
        "-c", "\"$1\" -c \"$2\" > \"$3\"", "sh", tool, input, output,
    ])
    return try Data(contentsOf: URL(fileURLWithPath: output))
}

private func sha256(_ data: Data) -> String {
    "sha256:" + SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

private struct ImportFixture: Sendable {
    let directory: String
    let store: Store
    let runtime: FixtureRuntime
    let gateway: Gateway

    func importImage(_ query: String = "fromSrc=-", body: Data) async throws -> Response {
        await gateway.handle(try Request(method: "POST", uri: "/v1.45/images/create?" + query, body: body))
    }

    func query(_ items: [(String, String)]) throws -> String {
        var components = URLComponents()
        components.queryItems = items.map { URLQueryItem(name: $0.0, value: $0.1) }
        return try #require(components.percentEncodedQuery)
    }

    var stagedDirectories: [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: directory + "/state")) ?? []).filter {
            $0.hasPrefix("archive-")
        }
    }

    /// Unpacks the OCI layout handed to the native loader.
    func layout(_ index: Int = 0) async throws -> (index: JSON, manifest: JSON, config: JSON, layer: Data) {
        let archive = try #require(await runtime.loadedImageArchives.dropFirst(index).first)
        let root = directory + "/layout-\(index)"
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        try archive.write(to: URL(fileURLWithPath: root + ".tar"))
        _ = try await ProcessRunner(binary: "/usr/bin/tar").checked(
            ["-xf", root + ".tar", "-C", root], timeout: .seconds(10))
        func blob(_ digest: String) throws -> Data {
            try Data(contentsOf: URL(fileURLWithPath: root + "/blobs/sha256/" + digest.dropFirst(7)))
        }
        let index = try JSON.decode(Data(contentsOf: URL(fileURLWithPath: root + "/index.json")))
        let manifest = try JSON.decode(blob(index["manifests"].array[0]["digest"].string))
        let config = try JSON.decode(blob(manifest["config"]["digest"].string))
        return (index, manifest, config, try blob(manifest["layers"].array[0]["digest"].string))
    }

    func listing(_ tar: Data) async throws -> [String] {
        let path = directory + "/listing-" + newID() + ".tar"
        try tar.write(to: URL(fileURLWithPath: path))
        let output = try await ProcessRunner(binary: "/usr/bin/tar").checked(["-tvf", path], timeout: .seconds(10))
        return String(decoding: output, as: UTF8.self).split(separator: "\n").map(String.init)
    }
}

private func withImportFixture(_ body: (ImportFixture) async throws -> Void) async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let store = try Store(directory: directory + "/state")
    let runtime = FixtureRuntime()
    let gateway = Gateway(store: store, runtime: runtime)
    await gateway.reconcile()
    do {
        try await body(ImportFixture(directory: directory, store: store, runtime: runtime, gateway: gateway))
        await gateway.closeStreams()
    } catch {
        await gateway.closeStreams()
        throw error
    }
}

private func message(_ response: Response) -> String { String(decoding: response.body, as: UTF8.self) }

extension FixtureRuntime {
    fileprivate func setImportReferences(_ references: [String]) { imageLoadReferences = references }
}

@Test(arguments: [
    ("", "", nil as String?), ("", "ignored", nil), ("busybox", "", "busybox:latest"),
    ("busybox:1.36", "", "busybox:1.36"), ("busybox:1.36", "stable", "busybox:stable"),
    ("busybox", "v_1.2-3", "busybox:v_1.2-3"), ("example.com/team/app", "", "example.com/team/app:latest"),
    ("localhost:5000/app", "v1", "localhost:5000/app:v1"), ("localhost:5000/app:v0", "", "localhost:5000/app:v0"),
    ("docker.io/library/busybox", "x", "docker.io/library/busybox:x"),
])
func importReferenceFollowsMobyRepoAndTag(repo: String, tag: String, expected: String?) throws {
    #expect(try importReference(repo: repo, tag: tag) == expected)
}

@Test(arguments: [
    ("Busybox", "", "invalid reference format: repository name (library/Busybox) must be lowercase"),
    ("Example.com/App", "", "invalid reference format: repository name (App) must be lowercase"),
    ("bad name", "", "invalid reference format"), ("busybox::1", "", "invalid reference format"),
    ("busybox@sha256:" + String(repeating: "a", count: 64), "", "cannot import digest reference"),
    ("busybox:1@sha256:" + String(repeating: "a", count: 64), "v2", "cannot import digest reference"),
    ("busybox", "bad tag", "invalid tag format"), ("busybox", ".dot", "invalid tag format"),
    ("busybox", String(repeating: "t", count: 129), "invalid tag format"),
    (
        String(repeating: "a", count: 64), "",
        "invalid repository name (" + String(repeating: "a", count: 64)
            + "), cannot specify 64-byte hexadecimal strings"
    ),
])
func importReferenceRejectsWhatMobyRejects(repo: String, tag: String, expected: String) {
    do {
        _ = try importReference(repo: repo, tag: tag)
        Issue.record("expected \(repo) to fail")
    } catch {
        #expect(runtimeError(error).status == 400)
        #expect(runtimeError(error).message == expected)
    }
}

@Test(arguments: [
    ("", "arm64", ""), ("linux", "arm64", ""), ("arm64", "arm64", ""), ("aarch64", "arm64", ""),
    ("linux/arm64", "arm64", ""), ("Linux/ARM64", "arm64", ""), ("linux/arm64/v8", "arm64", "v8"),
    ("linux/aarch64/8", "arm64", "v8"), ("amd64", "amd64", ""), ("x86_64", "amd64", ""),
    ("linux/amd64", "amd64", ""), ("linux/x86-64/v1", "amd64", ""),
])
func importPlatformAcceptsNativeLinuxPlatforms(value: String, architecture: String, variant: String) throws {
    let platform = try importPlatform(value)
    #expect(platform.architecture == architecture)
    #expect(platform.variant == variant)
}

@Test(arguments: [
    ("windows/amd64", 400, "operating system is not supported"), ("darwin", 400, "operating system is not supported"),
    ("linux/*", 400, "\"linux/*\": wildcards not yet supported: invalid argument"),
    ("linux/", 400, "\"\" is an invalid component of \"linux/\""),
    ("bogus!", 400, "\"bogus!\" is an invalid component of \"bogus!\""),
    ("nonsense", 400, "\"nonsense\": unknown operating system or architecture: invalid argument"),
    ("a/b/c/d", 400, "\"a/b/c/d\": cannot parse platform specifier: invalid argument"),
    ("linux/riscv64", 501, "does not support platform linux/riscv64"),
    ("linux/arm/v7", 501, "does not support platform linux/arm/v7"),
    ("linux/amd64/v3", 501, "does not support platform linux/amd64/v3"),
])
func importPlatformRejectsOtherPlatforms(value: String, status: Int, text: String) {
    do {
        _ = try importPlatform(value)
        Issue.record("expected \(value) to fail")
    } catch {
        #expect(runtimeError(error).status == status)
        #expect(runtimeError(error).message.contains(text), "\(runtimeError(error).message)")
    }
}

@Test func rootfsCompressionUsesMobyMagicNumbers() {
    #expect(detectRootfsCompression(Data([0x42, 0x5a, 0x68, 0x39])) == .bzip2)
    #expect(detectRootfsCompression(Data([0x1f, 0x8b, 0x08, 0x00])) == .gzip)
    #expect(detectRootfsCompression(Data([0xfd, 0x37, 0x7a, 0x58, 0x5a, 0x00])) == .xz)
    #expect(detectRootfsCompression(Data([0x28, 0xb5, 0x2f, 0xfd, 0x00])) == .zstd)
    #expect(detectRootfsCompression(Data([0x5a, 0x2a, 0x4d, 0x18, 0x00])) == .zstd)
    #expect(detectRootfsCompression(Data([0x1f, 0x8b, 0x07])) == .none)
    #expect(detectRootfsCompression(sampleRootfs()) == .none)
    #expect(detectRootfsCompression(Data()) == .none)
}

@Test func importBuildsASingleLayerImageWithMobysEmptyDefaults() async throws {
    try await withImportFixture { f in
        let tar = sampleRootfs()
        let response = try await f.importImage(body: tar)
        #expect(response.status == 200, "\(message(response))")
        #expect(response.headers["Content-Type"] == "application/json")
        // The CLI prints this status line as the new image's ID.
        #expect(try JSON.decode(response.body) == ["status": "sha256:fixture"])
        #expect(response.body.last == 10)
        let (index, manifest, config, layer) = try await f.layout()
        let descriptor = index["manifests"].array[0]
        let name = descriptor["annotations"]["org.opencontainers.image.ref.name"].string
        #expect(name == untaggedCommitRepository + "@" + descriptor["digest"].string)
        #expect(imageIsDangling(["configuration": ["name": .string(name)]]))
        #expect(descriptor["platform"] == ["architecture": "arm64", "os": "linux"])
        #expect(manifest["layers"].array.count == 1)
        #expect(manifest["layers"].array[0]["mediaType"] == "application/vnd.oci.image.layer.v1.tar")
        #expect(manifest["layers"].array[0]["digest"].string == sha256(layer))
        #expect(config["rootfs"] == ["type": "layers", "diff_ids": [.string(sha256(layer))]])
        #expect(config["architecture"] == "arm64")
        #expect(config["os"] == "linux")
        #expect(config["config"] == [:])
        #expect(config["comment"] == "Imported from -")
        // One entry that has no command and no author, like Moby's.
        let history = config["history"].array
        #expect(history.count == 1)
        #expect(history[0]["comment"] == "Imported from -")
        #expect(history[0].object["created_by"] == nil)
        #expect(history[0]["created"] == config["created"])
        #expect(config.object["author"] == nil)
        #expect(config.object["variant"] == nil)
        let created = try #require(parsedDate(config["created"].string))
        #expect(abs(created.timeIntervalSinceNow) < 60)
        let names = try await f.listing(layer)
        #expect(names.count == 4)
        #expect(names.contains { $0.hasSuffix("etc/os-release") })
        #expect(names.contains { $0.hasSuffix("etc/release-link -> os-release") })
        #expect(names.contains { $0.contains("etc/release-hard link to") })
        #expect(f.stagedDirectories.isEmpty)
    }
}

@Test func importTagsWithRepoAndTagAndAppliesMessageAndChanges() async throws {
    try await withImportFixture { f in
        await f.runtime.setImportReferences(["example.com/team/app:v2"])
        let query = try f.query([
            ("fromSrc", "-"), ("repo", "example.com/team/app:v1"), ("tag", "v2"), ("message", "from the CLI"),
            ("changes", #"CMD ["serve", "--port", "80"]"#), ("changes", #"ENV MODE=prod LEGACY="two words""#),
            ("changes", "LABEL team=blue"), ("changes", "EXPOSE 80 53/udp"), ("changes", "VOLUME /data"),
            ("changes", "WORKDIR app\nUSER 1000:1000"), ("changes", "STOPSIGNAL SIGTERM"),
            ("changes", "ONBUILD RUN make"), ("message", "ignored second value"),
        ])
        let response = try await f.importImage(query, body: sampleRootfs())
        #expect(response.status == 200, "\(message(response))")
        let (index, _, config, _) = try await f.layout()
        let annotations = index["manifests"].array[0]["annotations"]
        #expect(annotations["org.opencontainers.image.ref.name"] == "example.com/team/app:v2")
        #expect(annotations["com.apple.containerization.image.name"] == "example.com/team/app:v2")
        #expect(config["comment"] == "from the CLI")
        #expect(config["history"].array[0]["comment"] == "from the CLI")
        // Import starts from an empty configuration: nothing but the changes.
        #expect(
            config["config"] == [
                "Cmd": ["serve", "--port", "80"], "Env": ["MODE=prod", "LEGACY=two words"],
                "Labels": ["team": "blue"], "ExposedPorts": ["80/tcp": [:], "53/udp": [:]],
                "Volumes": ["/data": [:]], "WorkingDir": "/app", "User": "1000:1000", "StopSignal": "SIGTERM",
                "OnBuild": ["RUN make"],
            ])
    }
}

@Test func importEntrypointChangeClearsTheCommandAndKeepsAnEmptyOne() async throws {
    try await withImportFixture { f in
        let query = try f.query([
            ("fromSrc", "-"), ("changes", #"ENTRYPOINT ["/app"]"#),
        ])
        #expect(try await f.importImage(query, body: sampleRootfs()).status == 200)
        let withCommand = try f.query([
            ("fromSrc", "-"), ("changes", "CMD run"), ("changes", "ENTRYPOINT /init"),
        ])
        #expect(try await f.importImage(withCommand, body: sampleRootfs()).status == 200)
        let (_, _, first, _) = try await f.layout(0)
        #expect(first["config"] == ["Entrypoint": ["/app"]])
        let (_, _, second, _) = try await f.layout(1)
        #expect(second["config"] == ["Cmd": ["/bin/sh", "-c", "run"], "Entrypoint": ["/bin/sh", "-c", "/init"]])
    }
}

@Test func importOnlyAcceptsTheChangeInstructionsThatCommitAccepts() async throws {
    try await withImportFixture { f in
        for (change, status) in [
            ("RUN echo hi", 400), ("FROM alpine", 400), ("ADD a b", 400), ("COPY a b", 400), ("ARG A=1", 400),
            ("SHELL [\"/bin/sh\"]", 400), ("MAINTAINER me", 400), ("CMD", 400), ("EXPOSE 70000", 400),
            ("ONBUILD FROM alpine", 400), ("ONBUILD ONBUILD RUN x", 400), ("HEALTHCHECK NONE", 501),
        ] {
            let response = try await f.importImage(
                try f.query([("fromSrc", "-"), ("changes", change)]), body: sampleRootfs())
            #expect(response.status == status, "\(change): \(message(response))")
        }
        let unsupported = try await f.importImage(
            try f.query([("fromSrc", "-"), ("changes", "HEALTHCHECK NONE")]), body: sampleRootfs())
        #expect(message(unsupported).contains("import change HEALTHCHECK"))
        let bad = try await f.importImage(
            try f.query([("fromSrc", "-"), ("changes", "RUN echo hi")]), body: sampleRootfs())
        #expect(message(bad).contains("RUN is not a valid change command"))
        #expect(await f.runtime.loadedImageArchives.isEmpty)
        #expect(f.stagedDirectories.isEmpty)
    }
}

@Test func importPlatformSetsTheImageArchitectureAndRejectsOthersBeforeNativeWork() async throws {
    try await withImportFixture { f in
        for (platform, status) in [
            ("linux/amd64", 200), ("linux/arm64/v8", 200), ("windows/amd64", 400), ("linux/riscv64", 501),
            ("bogus!", 400),
        ] {
            let response = try await f.importImage(
                try f.query([("fromSrc", "-"), ("platform", platform)]), body: sampleRootfs())
            #expect(response.status == status, "\(platform): \(message(response))")
        }
        #expect(await f.runtime.loadedImageArchives.count == 2)
        let (amd, _, amdConfig, _) = try await f.layout(0)
        #expect(amd["manifests"].array[0]["platform"] == ["architecture": "amd64", "os": "linux"])
        #expect(amdConfig["architecture"] == "amd64")
        #expect(amdConfig.object["variant"] == nil)
        let (arm, _, armConfig, _) = try await f.layout(1)
        #expect(arm["manifests"].array[0]["platform"] == ["architecture": "arm64", "os": "linux", "variant": "v8"])
        #expect(armConfig["variant"] == "v8")
    }
}

@Test func importAcceptsPlainGzipBzip2AndXzArchives() async throws {
    try await withImportFixture { f in
        let tar = sampleRootfs()
        let inputs = [
            tar, try await compressed(tar, with: "/usr/bin/gzip", in: f.directory),
            try await compressed(tar, with: "/usr/bin/bzip2", in: f.directory),
        ]
        for body in inputs {
            let response = try await f.importImage(body: body)
            #expect(response.status == 200, "\(message(response))")
        }
        let response = try await f.importImage(body: xzRootfs)
        #expect(response.status == 200, "\(message(response))")
        // The layer is the decoded tar exactly as uploaded, whatever the compression.
        for index in 0..<3 { #expect(try await f.layout(index).layer == tar) }
        let xz = try await f.layout(3).layer
        #expect(xz.count == 10240)
        #expect(try await f.listing(xz).contains { $0.hasSuffix("etc/os-release") })
        #expect(await f.runtime.loadedImageArchives.count == 4)
    }
}

@Test func importIgnoresUnknownQueryKeysLikeMoby() async throws {
    try await withImportFixture { f in
        let response = try await f.importImage("fromSrc=-&unknown=1&quiet=1", body: sampleRootfs())
        #expect(response.status == 200, "\(message(response))")
    }
}

@Test func importRejectsZstdAndNonTarUploadsBeforeNativeWork() async throws {
    try await withImportFixture { f in
        let zstd = Data([0x28, 0xb5, 0x2f, 0xfd, 0x24, 0x00, 0x01, 0x00, 0x00, 0x99, 0xe9, 0xd8, 0x51])
        let zstdResponse = try await f.importImage(body: zstd)
        #expect(zstdResponse.status == 501)
        #expect(message(zstdResponse).contains("zstd-compressed import archives"))
        let gzip = try await compressed(sampleRootfs(), with: "/usr/bin/gzip", in: f.directory)
        let zip = Data("PK\u{3}\u{4}".utf8) + Data(repeating: 0x41, count: 600)
        let bodies: [(String, Data)] = [
            ("garbage", Data((0..<2048).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ 7) })),
            ("short", Data("not a tar".utf8)), ("zip", zip),
            ("truncated gzip", gzip.prefix(gzip.count / 2)),
            ("truncated tar", sampleRootfs().prefix(700)),
            ("corrupt gzip", Data([0x1f, 0x8b, 0x08, 0x00]) + Data(repeating: 0xff, count: 64)),
        ]
        for (name, body) in bodies {
            let response = try await f.importImage(body: body)
            #expect(response.status == 400, "\(name): \(response.status) \(message(response))")
        }
        #expect(await f.runtime.loadedImageArchives.isEmpty)
        #expect(f.stagedDirectories.isEmpty)
    }
}

@Test func importTreatsAnEmptyBodyAsAnEmptyLayer() async throws {
    try await withImportFixture { f in
        let response = try await f.importImage(body: Data())
        #expect(response.status == 200, "\(message(response))")
        let (_, _, config, layer) = try await f.layout()
        #expect(layer == Data(count: 1024))
        #expect(config["rootfs"]["diff_ids"] == [.string(sha256(Data(count: 1024)))])
        let end = try await f.importImage(body: Data(count: 1024))
        #expect(end.status == 200)
    }
}

@Test func importKeepsLinksDevicesFifosAndLongNamesInTheUploadedBytes() async throws {
    try await withImportFixture { f in
        let longName = "usr/" + String(repeating: "d", count: 120) + "/" + String(repeating: "f", count: 60)
        let tar = rootfsTar([
            rootfsTarEntry("./", type: 53, mode: 0o755),
            rootfsTarEntry("bin/sh", content: Data("#!".utf8), mode: 0o755, uid: 1000),
            rootfsTarEntry("bin/dash", type: 49, link: "bin/sh"),
            rootfsTarEntry("bin/rooted", type: 49, link: "/bin/sh"),
            rootfsTarEntry("bin/absolute", type: 50, link: "/usr/bin/target"),
            rootfsTarEntry("bin/dangling", type: 50, link: "../../outside"),
            rootfsTarEntry("dev/null", type: 51, mode: 0o666, major: 1, minor: 3),
            rootfsTarEntry("dev/sda", type: 52, mode: 0o660, major: 8, minor: 0),
            rootfsTarEntry("dev/pipe", type: 54, mode: 0o600),
            rootfsTarEntry("/absolute/name", content: Data("a".utf8)),
            rootfsTarEntry("././@LongLink", type: 76, content: Data((longName + "\0").utf8), magic: gnuMagic)
                + rootfsTarEntry(String(longName.prefix(99)), content: Data("long".utf8), magic: gnuMagic),
        ])
        let response = try await f.importImage(body: tar)
        #expect(response.status == 200, "\(message(response))")
        let (_, _, _, layer) = try await f.layout()
        // Nothing rewrites the tar: the layer is the upload.
        #expect(layer == tar)
        let names = try await f.listing(layer)
        #expect(names.contains { $0.hasPrefix("c") && $0.hasSuffix("dev/null") })
        #expect(names.contains { $0.hasPrefix("b") && $0.hasSuffix("dev/sda") })
        #expect(names.contains { $0.hasPrefix("p") && $0.hasSuffix("dev/pipe") })
        #expect(names.contains { $0.hasSuffix("bin/absolute -> /usr/bin/target") })
        #expect(names.contains { $0.hasSuffix("bin/dangling -> ../../outside") })
        #expect(names.contains { $0.contains("bin/dash link to bin/sh") })
        #expect(names.contains { $0.hasSuffix(longName) })

        let staged = f.directory + "/direct.tar"
        let input = f.directory + "/direct-input.tar"
        try tar.write(to: URL(fileURLWithPath: input))
        let summary = try await stageRootfsLayer(input, to: staged)
        // Absolute names and absolute hardlink targets are accepted: Apple's unpacker strips their root.
        #expect(
            summary
                == RootfsArchiveSummary(
                    entries: 11, files: 3, directories: 1, symlinks: 2, hardlinks: 2, devices: 2, fifos: 1))
    }
}

@Test(arguments: [
    ("parent traversal", [rootfsTarEntry("etc/../../escape", content: Data("x".utf8))]),
    ("leading parent", [rootfsTarEntry("../escape", content: Data("x".utf8))]),
    ("hardlink traversal", [rootfsTarEntry("a", type: 49, link: "../outside")]),
    ("owner out of range", [rootfsTarEntryWithBase256Owner("a", uid: 4_294_967_295)]),
])
func importRejectsUnsafeEntriesBeforeNativeWork(name: String, entries: [Data]) async throws {
    try await withImportFixture { f in
        let response = try await f.importImage(body: rootfsTar(entries))
        #expect(response.status == 400, "\(name): \(response.status) \(message(response))")
        #expect(await f.runtime.loadedImageArchives.isEmpty)
        #expect(f.stagedDirectories.isEmpty)
    }
}

@Test func importRejectsNamesThatAreNotUTF8() async throws {
    try await withImportFixture { f in
        // A Latin-1 e-acute in a plain ustar name.
        var entry = rootfsTarEntry("etc/caf_", content: Data())
        entry[7] = 0xe9
        for index in 148..<156 { entry[index] = 32 }
        let checksum = entry[0..<512].reduce(0) { $0 + Int($1) }
        entry.replaceSubrange(148..<156, with: Data((String(format: "%06o", checksum) + "\0 ").utf8))
        let response = try await f.importImage(body: rootfsTar([entry]))
        #expect(response.status == 400, "\(response.status) \(message(response))")
        #expect(message(response).contains("not UTF-8"))
        #expect(await f.runtime.loadedImageArchives.isEmpty)
    }
}

@Test func importBoundsDecompressedSizeAndEntryCount() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    func stage(_ body: Data, limit: Int = maxBuildBytes, entryLimit: Int = maxImportEntries) async throws
        -> RootfsArchiveSummary
    {
        let input = directory + "/input-" + newID()
        try body.write(to: URL(fileURLWithPath: input))
        return try await stageRootfsLayer(input, to: input + ".layer", limit: limit, entryLimit: entryLimit)
    }
    // A gzip bomb: 1 MiB of zeros compresses to a few kilobytes.
    let bomb = try await compressed(
        rootfsTar([rootfsTarEntry("zeros", content: Data(count: 1 << 20))]), with: "/usr/bin/gzip", in: directory)
    #expect(bomb.count < 8192)
    do {
        _ = try await stage(bomb, limit: 64 << 10)
        Issue.record("expected the decompression bomb to fail")
    } catch { #expect(runtimeError(error).status == 413) }
    // Whatever was written before the cap stopped it stays within the cap.
    for name in try FileManager.default.contentsOfDirectory(atPath: directory) where name.hasSuffix(".layer") {
        let size = try FileManager.default.attributesOfItem(atPath: directory + "/" + name)[.size] as? NSNumber
        #expect((size?.intValue ?? 0) <= 64 << 10)
    }
    // The same upload fits under a larger cap, and an uncompressed one is capped too.
    #expect(try await stage(bomb, limit: 4 << 20).files == 1)
    do {
        _ = try await stage(rootfsTar([rootfsTarEntry("zeros", content: Data(count: 1 << 20))]), limit: 64 << 10)
        Issue.record("expected the oversized tar to fail")
    } catch { #expect(runtimeError(error).status == 413) }

    let many = rootfsTar((0..<5).map { rootfsTarEntry("file-\($0)") })
    do {
        _ = try await stage(many, entryLimit: 4)
        Issue.record("expected the entry limit to fail")
    } catch {
        #expect(runtimeError(error).status == 400)
        #expect(runtimeError(error).message.contains("entry limit"))
    }
    #expect(try await stage(many, entryLimit: 5).entries == 5)
}

@Test func importRejectsRequestBodiesOverTheArchiveCapBeforeStaging() async throws {
    try await withImportFixture { f in
        let response = try await f.importImage(body: Data(count: maxBuildBytes + 1))
        #expect(response.status == 413)
        #expect(message(response).contains("512 MiB"))
        #expect(await f.runtime.loadedImageArchives.isEmpty)
        #expect(f.stagedDirectories.isEmpty)
    }
}

@Test func importRejectsUrlSourcesWithoutFetching() async throws {
    try await withImportFixture { f in
        for source in [
            "http://127.0.0.1:9/rootfs.tar", "https://example.com/rootfs.tar", "rootfs.tar", "file:///etc/passwd",
        ] {
            let response = try await f.importImage(
                try f.query([("fromSrc", source), ("repo", "app")]), body: sampleRootfs())
            #expect(response.status == 501, "\(source): \(message(response))")
            #expect(message(response).contains("image import from a URL"))
            #expect(message(response).contains("fromSrc=-"))
        }
        #expect(await f.runtime.loadedImageArchives.isEmpty)
        #expect(f.stagedDirectories.isEmpty)
    }
}

@Test func importRejectsBadRepositoriesAndTagsBeforeReadingTheBody() async throws {
    try await withImportFixture { f in
        for (repo, tag) in [("Bad", ""), ("app", "bad tag"), ("app@sha256:" + String(repeating: "a", count: 64), "")] {
            let response = try await f.importImage(
                try f.query([("fromSrc", "-"), ("repo", repo), ("tag", tag)]), body: Data("not a tar".utf8))
            #expect(response.status == 400, "\(repo): \(message(response))")
        }
        #expect(await f.runtime.loadedImageArchives.isEmpty)
    }
}

@Test func importRollsBackNativeFailures() async throws {
    try await withImportFixture { f in
        // The loader itself fails: nothing was created and staging is gone.
        await f.runtime.setImageLoadFailure()
        let failed = try await f.importImage(body: sampleRootfs())
        #expect(failed.status == 502, "\(message(failed))")
        #expect(message(failed).contains("fixture image load failure"))
        #expect(await f.runtime.loadedImageArchives.count == 1)
        #expect(await f.runtime.deletedImages.isEmpty)
        #expect(f.stagedDirectories.isEmpty)
    }
    try await withImportFixture { f in
        // The loader returned something unexpected: every returned reference is removed again.
        await f.runtime.setImportReferences(["docker.io/library/one:latest", "docker.io/library/two:latest"])
        let many = try await f.importImage(body: sampleRootfs())
        #expect(many.status == 502, "\(message(many))")
        #expect(await f.runtime.deletedImages == ["docker.io/library/one:latest", "docker.io/library/two:latest"])
        #expect(f.stagedDirectories.isEmpty)
    }
    try await withImportFixture { f in
        // The image cannot be read back with a valid identity.
        await f.runtime.setImportReferences(["docker.io/library/broken:latest"])
        await f.runtime.setImageLookupOverrides(["docker.io/library/broken:latest": ["configuration": [:]]])
        let broken = try await f.importImage(body: sampleRootfs())
        #expect(broken.status == 502, "\(message(broken))")
        #expect(await f.runtime.deletedImages == ["docker.io/library/broken:latest"])
        #expect(f.stagedDirectories.isEmpty)
    }
}

extension Gateway {
    fileprivate func importTestEvents() -> AsyncStream<JSON> {
        let (events, continuation) = AsyncStream<JSON>.makeStream(bufferingPolicy: .bufferingOldest(16))
        subscribers[newID()] = EventSubscriber(include: { _ in true }, continuation: continuation)
        return events
    }
}

@Test func importEmitsAnImageImportEventOnlyForSuccessfulImports() async throws {
    try await withImportFixture { f in
        let events = await f.gateway.importTestEvents()
        let reference = "example.com/events:latest"
        func identity(_ letter: String) -> JSON {
            ["configuration": ["descriptor": ["digest": .string("sha256:" + String(repeating: letter, count: 64))]]]
        }
        await f.runtime.setImportReferences([reference])
        await f.runtime.setImageLookupOverrides([reference: identity("a")])
        #expect(try await f.importImage(body: sampleRootfs()).status == 200)
        // A native readback failure and a malformed upload emit nothing.
        await f.runtime.setImageLookupOverrides([reference: ["configuration": [:]]])
        #expect(try await f.importImage(body: sampleRootfs()).status == 502)
        #expect(try await f.importImage(body: Data("not a tar".utf8)).status == 400)
        await f.runtime.setImageLookupOverrides([reference: identity("b")])
        #expect(try await f.importImage(body: sampleRootfs()).status == 200)
        var iterator = events.makeAsyncIterator()
        for letter in ["a", "b"] {
            let event = try #require(await iterator.next())
            let id = "sha256:" + String(repeating: letter, count: 64)
            #expect(event["Type"] == "image")
            #expect(event["Action"] == "import")
            #expect(event["Actor"]["ID"] == .string(id))
            #expect(event["Actor"]["Attributes"]["name"] == .string(id))
        }
    }
}

@Test(arguments: [
    ("busybox", "v1", "docker.io/library/busybox:v1", "busybox:v1"),
    ("team/app:2", "", "docker.io/team/app:2", "team/app:2"),
    ("example.com/team/app", "", "example.com/team/app:latest", "example.com/team/app:latest"),
])
func taggedImportEmitsMobysTagEventBeforeImport(repo: String, tag: String, native: String, familiar: String)
    async throws
{
    try await withImportFixture { f in
        let events = await f.gateway.importTestEvents()
        let id = "sha256:" + String(repeating: "c", count: 64)
        await f.runtime.setImportReferences([native])
        await f.runtime.setImageLookupOverrides([native: ["configuration": ["descriptor": ["digest": .string(id)]]]])
        let response = try await f.importImage(
            try f.query([("fromSrc", "-"), ("repo", repo), ("tag", tag)]), body: sampleRootfs())
        #expect(response.status == 200, "\(message(response))")
        var iterator = events.makeAsyncIterator()
        // `TagImage` logs the image ID with the familiar name, then `import` follows.
        let tagged = try #require(await iterator.next())
        #expect(tagged["Type"] == "image")
        #expect(tagged["Action"] == "tag")
        #expect(tagged["Actor"]["ID"] == .string(id))
        #expect(tagged["Actor"]["Attributes"]["name"] == .string(familiar))
        let imported = try #require(await iterator.next())
        #expect(imported["Action"] == "import")
        #expect(imported["Actor"]["ID"] == .string(id))
        #expect(imported["Actor"]["Attributes"]["name"] == .string(id))
    }
}

@Test func taggedImportEmitsNoTagEventWhenTheImportFails() async throws {
    try await withImportFixture { f in
        let events = await f.gateway.importTestEvents()
        let native = "docker.io/library/busybox:v1"
        await f.runtime.setImportReferences([native])
        await f.runtime.setImageLookupOverrides([native: ["configuration": [:]]])
        let query = try f.query([("fromSrc", "-"), ("repo", "busybox"), ("tag", "v1")])
        #expect(try await f.importImage(query, body: sampleRootfs()).status == 502)
        #expect(try await f.importImage(query, body: Data("not a tar".utf8)).status == 400)
        // Only the later untagged import produces events: `import` alone.
        let id = "sha256:" + String(repeating: "d", count: 64)
        await f.runtime.setImportReferences(["example.com/events:latest"])
        await f.runtime.setImageLookupOverrides([
            "example.com/events:latest": ["configuration": ["descriptor": ["digest": .string(id)]]]
        ])
        #expect(try await f.importImage(body: sampleRootfs()).status == 200)
        var iterator = events.makeAsyncIterator()
        #expect(try #require(await iterator.next())["Action"] == "import")
    }
}

@Test func imageCreateStillPullsAndImportNeedsFromSrcAndNoFromImage() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = FixtureRuntime()
    let gateway = Gateway(store: try Store(directory: directory + "/state"), runtime: runtime)
    let server = try await GatewayServer.start(gateway: gateway, socket: directory + "/docker.sock")
    let payload = directory + "/payload.tar"
    // Larger than the 1 MiB limit of ordinary bodies, which only imports raise.
    try rootfsTar([rootfsTarEntry("blob", content: Data(count: 2 << 20))]).write(to: URL(fileURLWithPath: payload))
    func post(_ query: String, body: String? = nil, headers: [String] = []) async throws -> (
        status: String, body: String, uploaded: Int?, curl: String
    ) {
        var arguments = [
            "--silent", "--show-error", "--unix-socket", server.socket, "--request", "POST",
            "--expect100-timeout", "10", "--write-out", "\n%{size_upload}\n%{http_code}",
        ]
        for header in headers { arguments += ["--header", header] }
        if let body { arguments += ["--data-binary", "@" + body] }
        let result = try await ProcessRunner(binary: "/usr/bin/curl").run(
            arguments + ["http://localhost/v1.45/images/create?" + query], timeout: .seconds(20))
        let lines = String(decoding: result.stdout, as: UTF8.self).split(
            separator: "\n", omittingEmptySubsequences: false)
        return (
            String(lines.last ?? ""), lines.dropLast(2).joined(separator: "\n"), Int(lines.dropLast().last ?? ""),
            "curl exited \(result.code): " + String(decoding: result.stderr, as: UTF8.self)
        )
    }
    do {
        let pull = try await post("fromImage=alpine&tag=3.22")
        #expect(pull.status == "200")
        #expect(pull.body.contains("Pulling alpine:3.22 with Apple Container"))
        #expect(pull.body.contains("Status: Image is up to date for alpine:3.22"))
        // Like Moby, fromImage wins over fromSrc.
        let both = try await post("fromImage=alpine&tag=3.22&fromSrc=-")
        #expect(both.body.contains("Status: Image is up to date for alpine:3.22"))
        #expect(await runtime.loadedImageArchives.isEmpty)
        let neither = try await post("")
        #expect(neither.status == "400")
        // A pull has no body to buffer beyond the ordinary limit.
        let oversized = try await post("fromImage=alpine", body: payload)
        #expect(oversized.status == "413", "received HTTP \(oversized.status); \(oversized.curl)")
        let declared = try await post("fromImage=alpine", body: payload, headers: ["Expect: 100-continue"])
        #expect(declared.status == "413", "received HTTP \(declared.status); \(declared.curl)")
        #expect(declared.uploaded == 0, "curl uploaded \(declared.uploaded ?? -1) bytes before the rejection")
        let chunked = try await post("fromImage=alpine", body: payload, headers: ["Transfer-Encoding: chunked"])
        #expect(chunked.status == "413", "received HTTP \(chunked.status); \(chunked.curl)")
        #expect((chunked.uploaded ?? 0) > 1 << 20)

        let imported = try await post("fromSrc=-&repo=app", body: payload)
        #expect(imported.status == "200", "\(imported.body)")
        #expect(imported.body.trimmingCharacters(in: .whitespacesAndNewlines) == #"{"status":"sha256:fixture"}"#)
        #expect(await runtime.loadedImageArchives.count == 1)
        let url = try await post("fromSrc=http://127.0.0.1:9/rootfs.tar")
        #expect(url.status == "501")
        await server.stop()
    } catch {
        await server.stop()
        throw error
    }
}

private let mtreeMarker = "DOCKAIR-MTREE-SECRET-4f1c9e\n"
private let mtreeXzSecret = "/private/tmp/dockair-mtree-xz-secret"
/// xz of an mtree spec reading `mtreeXzSecret`, made with Python's `lzma`.
private let mtreeXz = Data(
    base64Encoded:
        "/Td6WFoAAAFpIt42AgAhARYAAAB0L+Wj4ABPAE5dABGbSodGZ+64XvJzHnsjuGzUC/edwN3i7vyaV5l0X1uSU8PgBDjOpW5g+rVp2I6Ss8dHt+vZdKD3Yn0ub102UgHJbUn9VXw3m7Ns6gqWgAAAAFgUNXMAAWZQ/ihKeJBCmQ0BAAAAAAFZWg=="
)!

private func uuencoded(_ data: Data, in directory: String) async throws -> Data {
    let input = directory + "/uuencode-input-" + newID()
    try data.write(to: URL(fileURLWithPath: input))
    let output = try await ProcessRunner(binary: "/bin/sh").checked([
        "-c", "/usr/bin/uuencode \"$1\" rootfs.tar", "sh", input,
    ])
    return output
}

private func treeContains(_ marker: String, under root: String, excluding: Set<String>) -> Bool {
    guard let walker = FileManager.default.enumerator(atPath: root) else { return false }
    for case let relative as String in walker {
        let path = root + "/" + relative
        var directory: ObjCBool = false
        guard !excluding.contains(path), FileManager.default.fileExists(atPath: path, isDirectory: &directory),
            !directory.boolValue, let data = try? Data(contentsOf: URL(fileURLWithPath: path))
        else { continue }
        if data.range(of: Data(marker.utf8)) != nil { return true }
    }
    return false
}

/// bsdtar reads a mtree spec's `contents=` from the host; an upload must never reach a reader that
/// auto-detects formats and filters. Each body fails as 4xx, loads nothing and copies no host bytes.
@Test func importNeverHandsAnUploadToAnAutoDetectingReader() async throws {
    try await withImportFixture { f in
        let secret = f.directory + "/secret.txt"
        try Data(mtreeMarker.utf8).write(to: URL(fileURLWithPath: secret))
        try Data(mtreeMarker.utf8).write(to: URL(fileURLWithPath: mtreeXzSecret))
        defer { try? FileManager.default.removeItem(atPath: mtreeXzSecret) }
        let spec = Data("#mtree\nstolen type=file mode=0644 contents=\(secret)\n".utf8)
        let tar = sampleRootfs()
        func gzip(_ data: Data) async throws -> Data {
            try await compressed(data, with: "/usr/bin/gzip", in: f.directory)
        }
        let uuencodedTar = try await uuencoded(tar, in: f.directory)
        let bodies: [(String, Data)] = [
            ("mtree", spec), ("gzip mtree", try await gzip(spec)),
            ("bzip2 mtree", try await compressed(spec, with: "/usr/bin/bzip2", in: f.directory)),
            ("xz mtree", mtreeXz), ("gzip in gzip", try await gzip(try await gzip(tar))),
            ("uuencoded tar", uuencodedTar), ("gzip of uuencoded tar", try await gzip(uuencodedTar)),
        ]
        for (name, body) in bodies {
            let response = try await f.importImage(body: body)
            #expect((400..<500).contains(response.status), "\(name): \(response.status) \(message(response))")
            let input = f.directory + "/direct-" + newID()
            try body.write(to: URL(fileURLWithPath: input))
            do {
                try await stageRootfsLayer(input, to: input + ".layer")
                Issue.record("\(name): expected staging to fail")
            } catch { #expect((400..<500).contains(runtimeError(error).status), "\(name): \(error)") }
        }
        #expect(await f.runtime.loadedImageArchives.isEmpty)
        #expect(!treeContains(mtreeMarker, under: f.directory, excluding: [secret]))
    }
}

@Test func importReadsGNUTarLongNamesAndLongLinkTargets() async throws {
    try await withImportFixture { f in
        let root = f.directory + "/gnu-root"
        let directory = String(repeating: "d", count: 70) + "/" + String(repeating: "e", count: 70)
        try FileManager.default.createDirectory(atPath: root + "/" + directory, withIntermediateDirectories: true)
        let file = directory + "/" + String(repeating: "f", count: 40)
        try Data("long\n".utf8).write(to: URL(fileURLWithPath: root + "/" + file))
        let target = "/" + String(repeating: "t", count: 150)
        try FileManager.default.createSymbolicLink(atPath: root + "/long-link", withDestinationPath: target)
        try FileManager.default.linkItem(atPath: root + "/" + file, toPath: root + "/hard-to-long")
        let archive = f.directory + "/gnu.tar"
        // Trusted fixture input: tar writes the GNU dialect here.
        _ = try await ProcessRunner(binary: "/usr/bin/tar").checked(
            ["--format=gnutar", "-cf", archive, "-C", root, "."], timeout: .seconds(10))
        let tar = try Data(contentsOf: URL(fileURLWithPath: archive))
        var types = Set<UInt8>()
        for start in stride(from: 0, to: tar.count - 512, by: 512)
        where tar[start + 156] == 76 || tar[start + 156] == 75 {
            types.insert(tar[start + 156])
        }
        // The fixture really has GNU long name and long link entries, and GNU magic.
        #expect(types == [75, 76])
        #expect([UInt8](tar[257..<265]) == Array(gnuMagic.utf8))
        let response = try await f.importImage(body: tar)
        #expect(response.status == 200, "\(message(response))")
        let (_, _, _, layer) = try await f.layout()
        #expect(layer == tar)
        let names = try await f.listing(layer)
        #expect(names.contains { $0.contains(file) })
        #expect(names.contains { $0.hasSuffix("long-link -> " + target) })
        let input = f.directory + "/gnu-direct.tar"
        try tar.write(to: URL(fileURLWithPath: input))
        let summary = try await stageRootfsLayer(input, to: input + ".layer")
        #expect(summary.symlinks == 1 && summary.hardlinks == 1 && summary.files == 1)
    }
}

@Test func importValidatesEffectiveLongNamesAndTargets() async throws {
    try await withImportFixture { f in
        func gnuLong(_ type: UInt8, _ text: String) -> Data {
            rootfsTarEntry("././@LongLink", type: type, content: Data((text + "\0").utf8), magic: gnuMagic)
        }
        func base256Sized(_ size: [UInt8]) -> Data {
            rootfsTarEntryEdited(rootfsTarEntry("sized", magic: gnuMagic)) {
                $0.replaceSubrange(124..<136, with: Data([0x80] + size))
            }
        }
        let longPrefix = String(repeating: "p", count: 120)
        let bodies: [(String, Data, Int)] = [
            (
                "GNU long name with ..",
                rootfsTar([gnuLong(76, longPrefix + "/../../x"), rootfsTarEntry("short", magic: gnuMagic)]), 400
            ),
            (
                "GNU long link with ..",
                rootfsTar([
                    gnuLong(75, longPrefix + "/../x"), rootfsTarEntry("h", type: 49, link: "short", magic: gnuMagic),
                ]), 400
            ),
            ("pax path with ..", rootfsTar([rootfsPaxHeader([("path", "a/../../b")]), rootfsTarEntry("short")]), 400),
            (
                "pax link with ..",
                rootfsTar([rootfsPaxHeader([("linkpath", "../b")]), rootfsTarEntry("h", type: 49, link: "x")]), 400
            ),
            (
                "pax binary charset",
                rootfsTar([rootfsPaxHeader([("hdrcharset", "BINARY")]), rootfsTarEntry("short")]), 400
            ),
            ("pax sparse", rootfsTar([rootfsPaxHeader([("GNU.sparse.major", "1")]), rootfsTarEntry("short")]), 501),
            (
                "pax owner out of range",
                rootfsTar([rootfsPaxHeader([("uid", "4294967295")]), rootfsTarEntry("short")]), 400
            ),
            (
                "global pax",
                rootfsTar([rootfsTarEntry("g", type: 103, content: paxRecord("comment", "x")), rootfsTarEntry("short")]
                ), 501
            ),
            ("GNU long name without an entry", rootfsTar([gnuLong(76, longPrefix)]), 400),
            (
                "GNU long name in a ustar header",
                rootfsTar([
                    rootfsTarEntry("././@LongLink", type: 76, content: Data("x\0".utf8)), rootfsTarEntry("short"),
                ]), 400
            ),
            ("GNU sparse entry", rootfsTar([rootfsTarEntry("sparse", type: 83, magic: gnuMagic)]), 501),
            ("GNU multi-volume entry", rootfsTar([rootfsTarEntry("volume", type: 77, magic: gnuMagic)]), 501),
            (
                "v7 header without magic",
                rootfsTar([
                    rootfsTarEntryEdited(rootfsTarEntry("old")) { $0.replaceSubrange(257..<265, with: Data(count: 8)) }
                ]), 400
            ),
            (
                "garbage after one end block", rootfsTarEntry("a") + Data(count: 512) + Data(repeating: 1, count: 512),
                400
            ),
            (
                "hardlink with a body", rootfsTar([rootfsTarEntry("h", type: 49, link: "a", content: Data("x".utf8))]),
                400
            ),
            // Base-256 sizes that wrap to Int.min, to -1 and to Int.max.
            ("base-256 size wrapping negative", rootfsTar([base256Sized([0, 0, 0, 0x80, 0, 0, 0, 0, 0, 0, 0])]), 400),
            ("base-256 size of all ones", rootfsTar([base256Sized([UInt8](repeating: 0xff, count: 11))]), 400),
            (
                "base-256 size past the file",
                rootfsTar([base256Sized([0, 0, 0, 0x7f, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff])]), 400
            ),
            (
                "pax path with a GNU long name",
                rootfsTar([
                    gnuLong(76, longPrefix), rootfsPaxHeader([("path", "other")]),
                    rootfsTarEntry("short", magic: gnuMagic),
                ]), 400
            ),
            (
                "pax link with a GNU long link",
                rootfsTar([
                    rootfsPaxHeader([("linkpath", "other")]), gnuLong(75, longPrefix),
                    rootfsTarEntry("h", type: 50, link: "x", magic: gnuMagic),
                ]), 400
            ),
        ]
        for (name, body, status) in bodies {
            let response = try await f.importImage(body: body)
            #expect(response.status == status, "\(name): \(response.status) \(message(response))")
        }
        #expect(await f.runtime.loadedImageArchives.isEmpty)
        #expect(f.stagedDirectories.isEmpty)
    }
}

@Test func importNameOverridesExpireAfterOneEntry() throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let file = URL(fileURLWithPath: directory + "/input.tar")
    let pax = rootfsPaxHeader([("path", "safe")])
    let gnu = rootfsTarEntry("././@LongLink", type: 76, content: Data("safe\0".utf8), magic: gnuMagic)
    for metadata in [pax, gnu] {
        let first = rootfsTarEntry("../overridden", content: Data([1]))
        try rootfsTar([metadata, first, rootfsTarEntry("next")]).write(to: file)
        let summary = try validateRootfsArchive(file.path)
        #expect(summary.files == 2)
        try rootfsTar([metadata, first, rootfsTarEntry("../unsafe")]).write(to: file)
        #expect(throws: APIError.self) { try validateRootfsArchive(file.path) }
    }
}

@Test func importAcceptsPaxPathsGNUBase256SizesAndAbsoluteNames() async throws {
    try await withImportFixture { f in
        let longPath = "pax/" + String(repeating: "p", count: 150)
        let base256 = rootfsTarEntryEdited(rootfsTarEntry("sized", content: Data("12345".utf8), magic: gnuMagic)) {
            $0.replaceSubrange(124..<136, with: Data([0x80, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 5]))
        }
        let tar = rootfsTar([
            rootfsPaxHeader([("path", longPath), ("uid", "70000")]) + rootfsTarEntry("short", content: Data("p".utf8)),
            rootfsPaxHeader([("linkpath", "/" + longPath)]) + rootfsTarEntry("pax-link", type: 50, link: "x"),
            base256, rootfsTarEntry("/etc/absolute", content: Data("a".utf8)),
            rootfsTarEntry("hard-absolute", type: 49, link: "/etc/absolute"),
        ])
        let response = try await f.importImage(body: tar)
        #expect(response.status == 200, "\(message(response))")
        let (_, _, _, layer) = try await f.layout()
        #expect(layer == tar)
        let input = f.directory + "/mixed.tar"
        try tar.write(to: URL(fileURLWithPath: input))
        let summary = try await stageRootfsLayer(input, to: input + ".layer")
        #expect(summary == RootfsArchiveSummary(entries: 5, files: 3, directories: 0, symlinks: 1, hardlinks: 1))
    }
}
