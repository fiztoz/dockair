import Containerization
import ContainerizationExtras
import ContainerizationOCI
import CryptoKit
import Foundation
import NIOCore
import Synchronization

/// A request-scoped transport for Apple's OCI import/export operations. Each ORAS process
/// receives only an access token for this registry through its Docker config on stdin.
struct ORASRegistryClient: ContentClient {
    let host: String
    let name: String
    let runner: ProcessRunner
    let workspace: ArchiveWorkspace
    private let config: Data

    init(host: String, name: String, token: String, runner: ProcessRunner, workspace: ArchiveWorkspace) throws {
        self.host = host
        self.name = name
        self.runner = runner
        self.workspace = workspace
        let credential: JSON = ["registrytoken": .string(token)]
        var auths = [host: credential]
        if host == "registry-1.docker.io" { auths["https://index.docker.io/v1/"] = credential }
        config = try JSON.object(["auths": .object(auths)]).data()
    }

    private func command(_ arguments: [String]) -> [String] {
        arguments + ["--registry-config", "/dev/stdin"] + registryCAOptions("--ca-file")
    }

    private func checked(_ arguments: [String]) async throws -> Data {
        let result = try await withRegistryStdin(config) {
            try await runner.run(command(arguments), timeout: .seconds(600), stdin: $0)
        }
        guard result.code == 0 else { throw APIError(502, "ORAS registry transfer failed") }
        return result.stdout
    }

    private func target(_ name: String, ref: String) throws -> String {
        guard name == self.name else { throw invalid("token repository differs from transfer repository") }
        return host + "/" + name + (ref.hasPrefix("sha256:") ? "@" : ":") + ref
    }

    func resolve(_ ref: String) async throws -> Descriptor {
        let bytes = try await checked(["manifest", "fetch", "--descriptor", try target(name, ref: ref)])
        let descriptor = try JSONDecoder().decode(Descriptor.self, from: bytes)
        try validate(descriptor)
        if ref.hasPrefix("sha256:"), ref != descriptor.digest {
            throw APIError(502, "registry returned a different root digest")
        }
        return descriptor
    }

    private func validate(_ descriptor: Descriptor) throws {
        guard descriptor.size >= 0,
            descriptor.digest.range(of: #"\Asha256:[0-9a-f]{64}\z"#, options: .regularExpression) != nil
        else {
            throw invalid("invalid OCI descriptor")
        }
    }

    private func isManifest(_ descriptor: Descriptor) -> Bool {
        [MediaTypes.index, MediaTypes.imageManifest, MediaTypes.dockerManifest, MediaTypes.dockerManifestList].contains(
            descriptor.mediaType)
    }

    func pull(_ reference: String, platform: String, content: LocalContentStore, progress: ProgressHandler?)
        async throws -> (descriptor: Descriptor, platform: String)
    {
        let parsed = try Reference.parse(reference)
        guard let ref = parsed.digest ?? parsed.tag else { throw invalid("missing registry tag or digest") }
        let root = try await resolve(ref)
        var selection = platform
        if selection.isEmpty {
            let available: [String]
            switch root.mediaType {
            case MediaTypes.index, MediaTypes.dockerManifestList:
                let index: ContainerizationOCI.Index = try await fetch(name: name, descriptor: root)
                available = index.runnablePlatforms.map(\.description)
            case MediaTypes.imageManifest, MediaTypes.dockerManifest:
                let manifest: Manifest = try await fetch(name: name, descriptor: root)
                let config: ContainerizationOCI.Image = try await fetch(name: name, descriptor: manifest.config)
                available = [Platform(arch: config.architecture, os: config.os, variant: config.variant).description]
            default: throw unsupported("token transfer of this OCI media type")
            }
            selection = try defaultPullPlatform(available)
        }
        let ingest = try await content.newIngestSession()
        let operation = ImageStore.ImportOperation(
            name: name, contentStore: content, client: self, ingestDir: ingest.ingestDir, progress: progress)
        do {
            let descriptor = try await operation.import(
                root: root, matcher: createPlatformMatcher(for: nativePlatform(selection)))
            _ = try await content.completeIngestSession(ingest.id)
            return (descriptor, selection)
        } catch {
            try? await content.cancelIngestSession(ingest.id)
            throw error
        }
    }

    func fetch<T: Codable>(name: String, descriptor: Descriptor) async throws -> T {
        try JSONDecoder().decode(T.self, from: await fetchData(name: name, descriptor: descriptor))
    }

    func fetchData(name: String, descriptor: Descriptor) async throws -> Data {
        try validate(descriptor)
        guard descriptor.size <= 8 << 20 else { throw APIError(413, "registry metadata is larger than 8 MiB") }
        let data = Mutex(Data())
        _ = try await download(try target(name, ref: descriptor.digest), descriptor: descriptor, progress: nil) {
            chunk in
            data.withLock { $0.append(chunk) }
        }
        return data.withLock { $0 }
    }

    func fetchBlob(name: String, descriptor: Descriptor, into file: URL, progress: ProgressHandler?) async throws -> (
        Int64, SHA256.Digest
    ) {
        try validate(descriptor)
        let remote = try target(name, ref: descriptor.digest)
        guard FileManager.default.createFile(atPath: file.path, contents: nil) else { throw POSIXError(.EIO) }
        let output = try FileHandle(forWritingTo: file)
        defer { try? output.close() }
        return try await download(remote, descriptor: descriptor, progress: progress) {
            try output.write(contentsOf: $0)
        }
    }

    private func download(
        _ remote: String, descriptor: Descriptor, progress: ProgressHandler?,
        write: @escaping @Sendable (Data) throws -> Void
    ) async throws -> (Int64, SHA256.Digest) {
        let args = command([isManifest(descriptor) ? "manifest" : "blob", "fetch", "--output", "-", remote])
        let hashing = Mutex((count: Int64(0), hash: SHA256()))
        let code = try await withRegistryStdin(config) { input in
            try await runner.stream(args, timeout: .seconds(600), stdin: input) { stream, bytes in
                guard stream == 1 else { return }
                try hashing.withLock { state in
                    guard descriptor.size - state.count >= bytes.count else {
                        throw APIError(502, "OCI blob exceeded descriptor size")
                    }
                    try write(bytes)
                    state.count += Int64(bytes.count)
                    state.hash.update(data: bytes)
                }
                await progress?([.addSize(Int64(bytes.count))])
            }
        }
        let result = hashing.withLock { ($0.count, $0.hash.finalize()) }
        guard code == 0, result.0 == descriptor.size, result.1.digestString == descriptor.digest else {
            throw APIError(502, "OCI blob transfer failed")
        }
        return result
    }

    func push<T: Sendable & AsyncSequence>(
        name: String, ref: String, descriptor: Descriptor, streamGenerator: () throws -> T, progress: ProgressHandler?
    ) async throws where T.Element == ByteBuffer {
        try validate(descriptor)
        let manifest = isManifest(descriptor)
        let remote = try target(name, ref: manifest && !ref.isEmpty ? ref : descriptor.digest)
        // In particular, retries of a completed push must leave immutable tags untouched.
        if manifest, !ref.isEmpty, !ref.hasPrefix("sha256:"), let existing = try? await resolve(ref),
            existing.digest == descriptor.digest
        {
            return
        }
        try Task.checkCancellation()
        let file = URL(fileURLWithPath: workspace.directory).appendingPathComponent(UUID().uuidString)
        guard FileManager.default.createFile(atPath: file.path, contents: nil) else { throw POSIXError(.EIO) }
        defer { try? FileManager.default.removeItem(at: file) }
        let output = try FileHandle(forWritingTo: file)
        defer { try? output.close() }
        var hash = SHA256()
        var count: Int64 = 0
        for try await chunk in try streamGenerator() {
            try Task.checkCancellation()
            guard descriptor.size - count >= chunk.readableBytes else {
                throw APIError(502, "local content exceeded descriptor size")
            }
            let data = Data(chunk.readableBytesView)
            try output.write(contentsOf: data)
            hash.update(data: data)
            count += Int64(data.count)
        }
        guard count == descriptor.size, hash.finalize().digestString == descriptor.digest else {
            throw APIError(502, "local content differs from OCI descriptor")
        }
        let bytes = try await checked([
            manifest ? "manifest" : "blob", "push", "--descriptor", "--media-type", descriptor.mediaType, remote,
            file.path,
        ])
        let pushed = try JSONDecoder().decode(Descriptor.self, from: bytes)
        guard pushed.digest == descriptor.digest, pushed.size == descriptor.size else {
            throw APIError(502, "registry returned a different pushed descriptor")
        }
    }
}
