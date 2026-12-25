import ContainerAPIClient
import Containerization
import ContainerizationExtras
import ContainerizationOCI
import Foundation

/// A Docker client's credentials belong to a single request and registry.
struct DockerRegistryCredentials: Sendable {
    let username: String
    let password: String
    let server: String?
    var token: DockerRegistryToken? = nil

    var authentication: BasicAuthentication { BasicAuthentication(username: username, password: password) }

    static func header(_ request: Request) throws -> Self? {
        guard let value = request.headers["x-registry-auth"], !value.isEmpty else { return nil }
        return try parse(decodeHeader(value))
    }

    static func decodeHeader(_ value: String, limit: Int = 65536) throws -> JSON {
        guard value.utf8.count <= limit else { throw APIError(413, "registry authentication header is too large") }
        var padded = value.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        padded += String(repeating: "=", count: (4 - padded.count % 4) % 4)
        guard let data = Data(base64Encoded: padded), let auth = try? JSON.decode(data) else {
            throw invalid("invalid registry authentication header")
        }
        return auth
    }

    static func parse(_ auth: JSON, oras: String? = ProcessInfo.processInfo.environment["DOCKAIR_ORAS"]) throws -> Self?
    {
        guard case .object(let fields) = auth else { throw invalid("expected a registry authentication object") }
        var values: [String: String] = [:]
        for (name, value) in fields {
            let key = name.lowercased()
            guard ["username", "password", "serveraddress", "identitytoken", "registrytoken", "auth"].contains(key)
            else { continue }
            // docker-java writes a field without a value as null, and Go reads null as an empty string.
            if case .null = value { continue }
            guard case .string(let text) = value, values.updateValue(text, forKey: key) == nil else {
                throw invalid("invalid registry authentication fields")
            }
        }
        let identity = values["identitytoken"] ?? ""
        let registry = values["registrytoken"] ?? ""
        let address = values["serveraddress"] ?? ""
        if !identity.isEmpty || !registry.isEmpty, let oras, !oras.isEmpty {
            guard identity.isEmpty || registry.isEmpty else {
                throw invalid("provide only one Engine registry token form")
            }
            let value = identity.isEmpty ? registry : identity
            try DockerRegistryToken.validateSecret(value)
            return Self(
                username: "", password: "", server: address.isEmpty ? nil : try authority(address),
                token: DockerRegistryToken(
                    binary: try DockerRegistryToken.executable(oras), value: value, refresh: !identity.isEmpty))
        }
        if !identity.isEmpty {
            throw APIError(
                501,
                "Unsupported Docker Engine IdentityToken (OAuth refresh-token exchange). Sign in with a registry username and access token."
            )
        }
        if !registry.isEmpty {
            throw APIError(
                501,
                "Unsupported Docker Engine RegistryToken (pre-issued bearer token). Sign in with a registry username and access token."
            )
        }
        var user = values["username"] ?? ""
        var secret = values["password"] ?? ""
        if user.isEmpty, secret.isEmpty, let encoded = values["auth"], !encoded.isEmpty {
            guard let bytes = Data(base64Encoded: encoded), let pair = String(data: bytes, encoding: .utf8),
                let split = pair.firstIndex(of: ":")
            else { throw invalid("invalid registry auth field") }
            user = String(pair[..<split])
            secret = String(pair[pair.index(after: split)...])
        }
        if user.isEmpty && secret.isEmpty { return nil }
        guard !user.isEmpty, !user.contains(":"), !secret.isEmpty else {
            throw invalid("registry authentication requires both username and password or access token")
        }
        return Self(username: user, password: secret, server: address.isEmpty ? nil : try authority(address))
    }

    /// Keep ports in the comparison. Docker CLI uses the historical Hub v1 URL for its credential key.
    static func authority(_ address: String) throws -> String {
        let url = address.contains("://") ? address : "https://" + address
        let label = #"[a-zA-Z0-9](?:[a-zA-Z0-9-]*[a-zA-Z0-9])?"#
        let pattern =
            #"\A(?i:https)://(?:"# + label + #"(?:\."# + label
            + #")*|\[[a-fA-F0-9:]+\])(?::[0-9]{1,5})?(?:/v[12])?/?\z"#
        guard url.range(of: pattern, options: .regularExpression) != nil,
            let parts = URLComponents(string: url), var host = parts.host?.lowercased()
        else {
            throw invalid("invalid HTTPS registry address")
        }
        if host.hasPrefix("[") {
            guard let address = try? IPv6Address(String(host.dropFirst().dropLast())) else {
                throw invalid("invalid IPv6 registry address")
            }
            host = "[" + address.description + "]"
        }
        if let port = parts.port, port != 443 {
            guard (1...65535).contains(port) else { throw invalid("invalid registry port") }
            return host + ":" + String(port)
        }
        return Reference.resolveDomain(domain: host == "index.docker.io" ? "docker.io" : host)
    }

    func matching(_ reference: String) throws -> String {
        try checkSaveName(reference)
        guard let domain = try Reference.parse(reference).resolvedDomain else { throw invalid("missing registry host") }
        if let server, try Self.authority(domain) != server {
            throw invalid("credential registry differs from the image registry")
        }
        return reference
    }

    /// The signed Apple image service looks up its own Keychain and has no per-transfer credential field.
    /// Pull into a private content store and hand one completed OCI archive to the normal native loader.
    func pull(
        _ reference: String, platform: String, parent: String, runtime: any ContainerRuntime,
        stallLimit: Duration = pullStallLimit, progress: @escaping @Sendable (ImagePullProgress) async -> Void
    ) async throws -> (platform: String, image: LoadedImage) {
        let workspace = try ArchiveWorkspace(parent: parent)
        let root = URL(fileURLWithPath: workspace.directory)
        let staging = try stageImageLayout(in: workspace)
        let content = try LocalContentStore(path: URL(fileURLWithPath: staging.layout))
        // Apple's registry client waits without a limit for an answer, and for the rest of a layer.
        let (rootDescriptor, selection) = try await withPullProgress(
            reference, stallLimit: stallLimit, progress: progress
        ) { update -> (descriptor: Descriptor, platform: String) in
            let handler = ContainerizationProgressAdapter.handler(from: update)
            if let token {
                let client = try await token.client(reference, actions: "pull", workspace: workspace)
                return try await client.pull(reference, platform: platform, content: content, progress: handler)
            }
            let images = try ImageStore(path: root.appendingPathComponent("refs"), contentStore: content)
            var selection = platform
            if selection.isEmpty {
                selection = try defaultPullPlatform(
                    try await images.platforms(reference: reference, auth: authentication).map(\.description))
            }
            let image = try await images.pull(
                reference: reference, platform: try imagePlatform(selection), auth: authentication, progress: handler)
            return (image.descriptor, selection)
        }
        // Retain the upstream index digest. Apple's loader supports indexes containing
        // platforms whose blobs were omitted from a single-platform transfer.
        var descriptor = try JSON.encode(rootDescriptor)
        descriptor["annotations"] = .object(
            descriptor["annotations"].object.merging([
                "org.opencontainers.image.ref.name": .string(reference), "io.containerd.image.name": .string(reference),
                "com.apple.containerization.image.name": .string(reference),
            ]) { _, new in new })
        let layout = URL(fileURLWithPath: staging.layout)
        try JSON.object(["imageLayoutVersion": "1.0.0"]).data().write(to: layout.appendingPathComponent("oci-layout"))
        try JSON.object(["schemaVersion": 2, "manifests": [descriptor]]).data().write(
            to: layout.appendingPathComponent("index.json"))
        try FileManager.default.removeItem(at: layout.appendingPathComponent("ingest"))
        let archive = try await packImageLayout(staging, in: workspace, timeout: .seconds(600))
        try Task.checkCancellation()
        let loaded = try await runtime.loadImageDescriptions(from: archive)
        guard let image = loaded.first(where: { $0.reference == reference }) else {
            throw APIError(502, "native loader did not return the requested image")
        }
        return (selection, image)
    }

    /// Registry responses and redirect URLs can contain server-supplied secrets.
    static func transferError(_ error: any Error) -> String {
        switch error {
        case RegistryClient.Error.invalidStatus(_, let status, _):
            return "HTTPS registry returned HTTP " + String(status.code)
        case RegistryClient.Error.insecureCredentialExchange:
            return "registry requested an insecure credential exchange"
        case let error as PullStalled:
            return error.description
        case let error as APIError:
            return "authenticated image transfer failed (DockAir HTTP " + String(error.status) + ")"
        default:
            return "authenticated image transfer failed"
        }
    }
}

func dockerRegistryLogin(_ request: Request) async throws -> Response {
    guard request.body.count <= 65536 else { throw APIError(413, "registry login request is too large") }
    guard let auth = try? JSON.decode(request.body) else { throw invalid("invalid registry login request") }
    guard let credentials = try DockerRegistryCredentials.parse(auth) else {
        throw invalid("registry login requires credentials")
    }
    let host = credentials.server ?? "registry-1.docker.io"
    if let token = credentials.token {
        try await token.login(host)
        return try Response(json: ["Status": "Login Succeeded", "IdentityToken": ""])
    }
    let client = try RegistryClient(
        reference: host + "/dockair/login:latest", auth: credentials.authentication,
        tlsConfiguration: TLSUtils.makeEnvironmentAwareTLSConfiguration())
    do {
        try await withTimeout(.seconds(30)) { try await client.ping() }
    } catch is DeadlineExceeded {
        throw APIError(504, "HTTPS registry login timed out")
    } catch RegistryClient.Error.invalidStatus(_, let status, _) where status.code == 401 || status.code == 403 {
        throw APIError(401, "registry rejected the supplied credentials")
    } catch {
        throw APIError(502, "could not authenticate with the HTTPS registry")
    }
    return try Response(json: ["Status": "Login Succeeded", "IdentityToken": ""])
}
