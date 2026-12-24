import ContainerizationOCI
import Darwin
import Foundation

/// An explicit legacy Engine token. Its ORAS configuration and OAuth request only travel on pipes.
struct DockerRegistryToken: Sendable {
    let binary: String
    let value: String
    let refresh: Bool

    static func validateSecret(_ secret: String) throws {
        guard !secret.isEmpty, secret.utf8.count <= 48 * 1024,
            secret.utf8.allSatisfy({ (33...126).contains($0) })
        else {
            throw invalid("invalid registry token")
        }
    }

    static func executable(_ path: String) throws -> String {
        guard path.hasPrefix("/"), !path.contains("\0") else {
            throw invalid("DOCKAIR_ORAS requires an absolute executable path")
        }
        guard let physical = realpath(path, nil) else { throw invalid("DOCKAIR_ORAS executable does not exist") }
        defer { free(physical) }
        let resolved = String(cString: physical)
        var info = stat()
        guard lstat(resolved, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
            info.st_uid == 0 || info.st_uid == geteuid(), info.st_mode & 0o022 == 0, access(resolved, X_OK) == 0
        else { throw invalid("DOCKAIR_ORAS must identify a trusted executable owned by this user or root") }
        // Resolving a symlink once is insufficient when another unprivileged user can replace
        // a resolved ancestor between the version check and a credential-bearing invocation.
        var directory = ""
        for component in resolved.split(separator: "/").dropLast() {
            directory += "/" + component
            guard lstat(directory, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
                info.st_uid == 0 || info.st_uid == geteuid()
            else { throw invalid("untrusted DOCKAIR_ORAS installation directory: \(directory)") }
            let sticky = info.st_mode & S_ISVTX != 0
            // Homebrew's Cellar can be group-writable by the macOS admin group (GID 80).
            if !sticky && (info.st_mode & 0o002 != 0 || (info.st_mode & 0o020 != 0 && ![0, 80].contains(info.st_gid))) {
                throw invalid("writable DOCKAIR_ORAS installation directory")
            }
        }
        return resolved
    }

    private func tool(_ workspace: ArchiveWorkspace) async throws -> ProcessRunner {
        let runner = ProcessRunner(
            binary: binary,
            environment: [
                "DOCKER_CONFIG": workspace.directory, "XDG_CONFIG_HOME": workspace.directory, "PATH": "/usr/bin:/bin",
            ])
        let result = try await runner.run(["version"], timeout: .seconds(5))
        guard result.code == 0, Self.supports(version: String(decoding: result.stdout, as: UTF8.self)) else {
            throw unsupported("the ORAS version in DOCKAIR_ORAS (use 1.4.x or 1.5.x)")
        }
        return runner
    }

    /// Reads the answer of `oras version`. After adding a minor version here, run
    /// scripts/verify-registry-credentials.py --challenge tokens with it before a release.
    static func supports(version output: String) -> Bool {
        output.range(
            of: #"(?m)^Version:[ \t]+1\.[45]\.[0-9]+(?:\+[^\r\n]+)?\r?$"#, options: .regularExpression) != nil
    }

    func client(_ reference: String, actions: String, workspace: ArchiveWorkspace) async throws -> ORASRegistryClient {
        let ref = try Reference.parse(reference)
        guard let host = ref.resolvedDomain else { throw invalid("missing token registry authority") }
        let runner = try await tool(workspace)
        let access = try await accessToken(host, scope: "repository:" + ref.path + ":" + actions)
        return try ORASRegistryClient(host: host, name: ref.path, token: access, runner: runner, workspace: workspace)
    }

    func login(_ host: String) async throws {
        let workspace = try ArchiveWorkspace(parent: NSTemporaryDirectory())
        _ = try await tool(workspace)
        let access = try await accessToken(host, scope: nil)
        let check = try await registryHTTP(
            "https://" + host + "/v2/", options: ["--header", "@-"],
            input: Data(("Authorization: Bearer " + access + "\n").utf8))
        guard check.status == 200 else {
            throw APIError([401, 403].contains(check.status) ? 401 : 502, "registry rejected token login")
        }
    }

    private func accessToken(_ host: String, scope: String?) async throws -> String {
        guard refresh else { return value }
        let challenge = try await registryHTTP("https://" + host + "/v2/", options: [], input: Data())
        guard challenge.status == 401 else {
            throw unsupported("registry must issue a Bearer challenge for refresh-token exchange")
        }
        let realm = try Self.realm(challenge.headers, registry: host)
        var fields = ["grant_type": "refresh_token", "refresh_token": value, "client_id": "docker"]
        fields["service"] = realm.service
        fields["scope"] = scope
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        let form = fields.sorted { $0.key < $1.key }.map {
            $0.key + "=" + ($0.value.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")
        }.joined(separator: "&")
        let result = try await registryHTTP(
            realm.url, options: ["--data-binary", "@-", "--header", "Content-Type: application/x-www-form-urlencoded"],
            input: Data(form.utf8))
        guard result.status == 200 else {
            throw APIError(
                [400, 401, 403].contains(result.status) ? 401 : 502, "registry refresh-token exchange failed")
        }
        guard let body = try? JSON.decode(result.body),
            let token = body["access_token"].optionalString ?? body["token"].optionalString
        else { throw APIError(502, "registry returned no access token") }
        try Self.validateSecret(token)
        return token
    }

    /// Accept one unambiguous quoted Bearer challenge. Refresh tokens are bound to the
    /// exact HTTPS authority, with Docker Hub's explicit registry/issuer pair as the exception.
    static func realm(_ headers: [String], registry: String) throws -> (url: String, service: String?) {
        let challenges = headers.filter { $0.lowercased().hasPrefix("bearer ") }
        guard challenges.count == 1, let challenge = challenges.first else {
            throw invalid("expected one Bearer challenge")
        }
        let scanner = Scanner(string: String(challenge.dropFirst(7)))
        scanner.charactersToBeSkipped = .whitespaces
        var params: [String: String] = [:]
        while !scanner.isAtEnd {
            guard let key = scanner.scanCharacters(from: .alphanumerics)?.lowercased(), scanner.scanString("=") != nil,
                scanner.scanString("\"") != nil
            else { throw invalid("invalid registry Bearer challenge") }
            let value = scanner.scanUpToString("\"") ?? ""
            guard scanner.scanString("\"") != nil, !value.contains("\\"),
                !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
                params.updateValue(value, forKey: key) == nil,
                scanner.isAtEnd || scanner.scanString(",") != nil
            else { throw invalid("invalid registry Bearer challenge") }
        }
        guard let url = params["realm"], let realm = URLComponents(string: url),
            let expected = URLComponents(string: "https://" + registry),
            realm.scheme?.lowercased() == "https", let host = realm.host?.lowercased(), !host.isEmpty,
            realm.user == nil, realm.password == nil, realm.query == nil, realm.fragment == nil,
            !url.contains("\\"), let authority = expected.host?.lowercased(),
            (host == authority && (realm.port ?? 443) == (expected.port ?? 443))
                || (authority == "registry-1.docker.io" && host == "auth.docker.io" && (realm.port ?? 443) == 443
                    && (expected.port ?? 443) == 443)
        else { throw invalid("registry refresh-token realm is outside the permitted HTTPS authority") }
        return (url, params["service"])
    }
}

func registryCAOptions(_ option: String) -> [String] {
    guard let path = ProcessInfo.processInfo.environment["SSL_CERT_FILE"], !path.isEmpty else { return [] }
    return [option, path]
}

/// Disable curl configuration and redirects. Credentials are passed as a form or header on stdin.
private func registryHTTP(_ url: String, options: [String], input: Data) async throws -> (
    status: Int, headers: [String], body: Data
) {
    let runner = ProcessRunner(binary: "/usr/bin/curl", environment: ["PATH": "/usr/bin:/bin"])
    let args =
        [
            "-q", "--silent", "--globoff", "--proto", "=https", "--max-time", "30", "--max-filesize", "131072",
            "--dump-header", "-", "--header", "Expect:",
        ] + registryCAOptions("--cacert") + options + ["--url", url]
    let result = try await withRegistryStdin(input) { try await runner.run(args, timeout: .seconds(32), stdin: $0) }
    guard result.code == 0, let split = result.stdout.range(of: Data("\r\n\r\n".utf8)) else {
        throw APIError(502, "HTTPS registry request failed")
    }
    let lines = String(decoding: result.stdout[..<split.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
    guard let status = lines.first?.split(separator: " ").dropFirst().first.flatMap({ Int($0) }) else {
        throw APIError(502, "invalid registry HTTP response")
    }
    let headers = lines.dropFirst().compactMap { line -> String? in
        let parts = line.split(separator: ":", maxSplits: 1)
        guard parts.count == 2, parts[0].lowercased() == "www-authenticate" else { return nil }
        return parts[1].trimmingCharacters(in: .whitespaces)
    }
    return (status, headers, Data(result.stdout[split.upperBound...]))
}

func withRegistryStdin<T: Sendable>(_ bytes: Data, _ run: (FileHandle) async throws -> T) async throws -> T {
    let pipe = Pipe()
    let input = pipe.fileHandleForReading
    let output = pipe.fileHandleForWriting
    guard fcntl(output.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else { throw POSIXError(.EIO) }
    let writer = Task.detached {
        defer { try? output.close() }
        try output.write(contentsOf: bytes)
    }
    do {
        let result = try await run(input)
        try input.close()
        try await writer.value
        return result
    } catch {
        try? input.close()
        _ = await writer.result
        throw error
    }
}
