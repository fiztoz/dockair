import CryptoKit
import Foundation

/// Untagged commits need a store name; `.invalid` never resolves or pushes, and
/// a digest-only reference is dangling, like Docker's `<none>` images.
let untaggedCommitRepository = "dockair.invalid/committed"

extension Gateway {
    /// `docker commit`: Apple's root filesystem export becomes one squashed
    /// layer over the source image's configuration, loaded as an OCI layout.
    /// Apple has no pause primitive; running containers are disk-snapshotted.
    func commitContainer(_ request: Request) async throws -> Response {
        let allowed: Set = ["container", "repo", "tag", "comment", "author", "pause", "changes"]
        for (key, values) in request.query {
            guard allowed.contains(key) else { throw invalid("commit does not accept query option \(key)") }
            guard key == "changes" || values.count == 1 else { throw invalid("commit accepts one \(key) value") }
        }
        let ref = request.value("container")
        guard !ref.isEmpty else { throw invalid("commit requires a container") }
        var body: JSON = [:]
        if !request.body.isEmpty {
            do { body = try JSON.decode(request.body) } catch { throw invalid("commit configuration must be JSON") }
            if body == .null { body = [:] }
            guard case .object = body else { throw invalid("commit configuration must be a JSON object") }
        }
        try checkFields(body, allowed: commitConfigKeys)
        var reference: String?
        if !request.value("repo").isEmpty {
            let tag = request.value("tag").isEmpty ? "latest" : request.value("tag")
            guard !tag.contains(where: { "/:@".contains($0) }) else { throw invalid("invalid commit tag \(tag)") }
            try checkReference(request.value("repo"))
            reference = try runtime.normalizeImageReference(request.value("repo") + ":" + tag)
        }
        let changed = try commitChanges(body, changes: request.query["changes"] ?? [])

        let (record, native) = try await lookup(ref)
        guard let native else { throw missing("native container", ref) }
        guard native["configuration"]["labels"]["io.dockair.id"].string == record.id else {
            throw conflict("commit container ownership changed")
        }
        guard ["running", "stopped"].contains(native["status"]["state"].string) else {
            throw conflict("commit requires a running or stopped container")
        }
        // A deleted source image leaves only the container's own settings.
        let source = try? await runtime.image(native["configuration"]["image"]["reference"].string)
        let variant = source.flatMap { imageVariant($0, platform: record.platform) } ?? .null
        let created = mergeCommitConfig(record.config, image: variant["config"]["config"])
        let config = mergeCommitConfig(changed, image: created)

        let workspace = try ArchiveWorkspace(parent: store.directory)
        let layout = workspace.directory + "/layout"
        let blobs = layout + "/blobs/sha256"
        try FileManager.default.createDirectory(atPath: blobs, withIntermediateDirectories: true)
        let staged = workspace.directory + "/rootfs.tar"
        try await exportRootfs(record, to: staged, running: native["status"]["state"].string == "running")
        let layer = try await Task.detached { try moveIntoBlobs(staged, blobs: blobs) }.value

        let now = ISO8601DateFormatter().string(from: Date())
        let platform = record.platform.split(separator: "/").map(String.init)
        var image: JSON = [
            "created": .string(now), "architecture": .string(platform.last ?? "arm64"),
            "os": .string(platform.first ?? "linux"), "config": config,
            "rootfs": ["type": "layers", "diff_ids": [.string(layer.digest)]],
            "history": [
                [
                    "created": .string(now),
                    "created_by": .string(
                        (config["Entrypoint"].strings + config["Cmd"].strings).joined(separator: " ")),
                    "comment": .string(request.value("comment")),
                ]
            ],
        ]
        let author = request.value("author").isEmpty ? variant["config"]["author"].string : request.value("author")
        if !author.isEmpty { image["author"] = .string(author) }
        if !variant["platform"]["variant"].string.isEmpty { image["variant"] = variant["platform"]["variant"] }
        let configBlob = try writeBlob(try image.data(), blobs: blobs)
        let manifest: JSON = [
            "schemaVersion": 2, "mediaType": "application/vnd.oci.image.manifest.v1+json",
            "config": [
                "mediaType": "application/vnd.oci.image.config.v1+json", "digest": .string(configBlob.digest),
                "size": .integer(configBlob.size),
            ],
            "layers": [
                [
                    "mediaType": "application/vnd.oci.image.layer.v1.tar", "digest": .string(layer.digest),
                    "size": .integer(layer.size),
                ]
            ],
        ]
        let manifestBlob = try writeBlob(try manifest.data(), blobs: blobs)
        let name = reference ?? (untaggedCommitRepository + "@" + manifestBlob.digest)
        let annotations: JSON = [
            "org.opencontainers.image.ref.name": .string(name), "io.containerd.image.name": .string(name),
            "com.apple.containerization.image.name": .string(name),
        ]
        var descriptor: JSON = [
            "mediaType": "application/vnd.oci.image.manifest.v1+json", "digest": .string(manifestBlob.digest),
            "size": .integer(manifestBlob.size), "annotations": annotations,
            "platform": ["architecture": image["architecture"], "os": image["os"]],
        ]
        if image["variant"] != .null { descriptor["platform"]["variant"] = image["variant"] }
        try JSON.object(["imageLayoutVersion": "1.0.0"]).data().write(to: URL(fileURLWithPath: layout + "/oci-layout"))
        try JSON.object(["schemaVersion": 2, "manifests": [descriptor]]).data()
            .write(to: URL(fileURLWithPath: layout + "/index.json"))
        let archive = workspace.directory + "/image.tar"
        _ = try await ProcessRunner(binary: "/usr/bin/tar").checked(
            [
                "--format=pax", "--no-xattrs", "--no-acls", "--no-fflags", "--no-mac-metadata",
                "-cf", archive, "-C", layout, ".",
            ], timeout: .seconds(600))
        let loaded = try await runtime.loadImages(from: archive)
        guard loaded.count == 1 else { throw APIError(502, "native image loader returned \(loaded.count) images") }
        let id = try await runtime.image(loaded[0])["configuration"]["descriptor"]["digest"].string
        var attributes: JSON = ["comment": .string(request.value("comment")), "imageID": .string(id)]
        if let reference { attributes["imageRef"] = .string(reference) }
        emit("container", "commit", record.id, labels: attributes)
        withExtendedLifetime(workspace) {}
        return try Response(201, json: ["Id": .string(id)])
    }
}

let commitConfigKeys: Set = [
    "Cmd", "Entrypoint", "Env", "Labels", "User", "WorkingDir", "ExposedPorts", "Volumes", "StopSignal",
    "Healthcheck", "Image", "Hostname", "Domainname", "AttachStdin", "AttachStdout", "AttachStderr", "Tty",
    "OpenStdin", "StdinOnce", "ArgsEscaped", "NetworkDisabled", "OnBuild", "Shell", "StopTimeout",
]

/// Moby's commit `merge`: settings the user left empty come from `image`;
/// environment variables, labels, ports and volumes are unioned by key.
func mergeCommitConfig(_ user: JSON, image: JSON) -> JSON {
    var result: JSON = [:]
    for key in ["Cmd", "Entrypoint", "Env", "Labels", "User", "WorkingDir", "ExposedPorts", "Volumes", "StopSignal"]
    where !user[key].isEmpty || (key == "Entrypoint" && user[key] != .null) {
        result[key] = user[key]
    }
    if result["User"].isEmpty, !image["User"].isEmpty { result["User"] = image["User"] }
    if result["WorkingDir"].isEmpty, !image["WorkingDir"].isEmpty { result["WorkingDir"] = image["WorkingDir"] }
    if result["StopSignal"].isEmpty, !image["StopSignal"].isEmpty { result["StopSignal"] = image["StopSignal"] }
    let keys = Set(result["Env"].strings.map { $0.split(separator: "=", maxSplits: 1).first.map(String.init) ?? $0 })
    let inherited = image["Env"].strings.filter {
        !keys.contains($0.split(separator: "=", maxSplits: 1).first.map(String.init) ?? $0)
    }
    if !(result["Env"].strings + inherited).isEmpty { result["Env"] = .strings(result["Env"].strings + inherited) }
    for key in ["Labels", "ExposedPorts", "Volumes"] {
        var merged = image[key].object
        for (name, value) in result[key].object { merged[name] = value }
        if !merged.isEmpty { result[key] = .object(merged) } else { result[key] = .null }
    }
    // An explicit entrypoint, even an empty one, keeps the user's command.
    if result["Entrypoint"].strings.isEmpty {
        if result["Cmd"].strings.isEmpty, !image["Cmd"].isEmpty { result["Cmd"] = image["Cmd"] }
        if result["Entrypoint"] == .null, !image["Entrypoint"].isEmpty { result["Entrypoint"] = image["Entrypoint"] }
    }
    if user["Healthcheck"].isEmpty {
        if !image["Healthcheck"].isEmpty { result["Healthcheck"] = image["Healthcheck"] }
    } else {
        result["Healthcheck"] = user["Healthcheck"]
    }
    result = .object(result.object.filter { $0.value != .null })
    // Commit preserves explicit triggers (including null/empty), but unlike
    // ordinary settings never inherits triggers from the source image.
    if let onBuild = user.object["OnBuild"] { result["OnBuild"] = onBuild }
    return result
}

/// The `--change` subset of Moby's `BuildFromConfig`, applied to `base`.
func commitChanges(_ base: JSON, changes: [String]) throws -> JSON {
    if let onBuild = base.object["OnBuild"], onBuild != .null {
        guard case .array(let triggers) = onBuild,
            triggers.allSatisfy({ if case .string = $0 { true } else { false } })
        else { throw invalid("OnBuild must be a JSON array of strings or null") }
    }
    var config = base
    var cmdSet = false
    // Swift treats CRLF as one Character, so a bare LF separator cannot split it.
    let lines = changes.flatMap { $0.replacingOccurrences(of: "\r\n", with: "\n").split(separator: "\n") }
    for line in lines {
        let text = line.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty || text.hasPrefix("#") { continue }
        let parts = text.split(maxSplits: 1, whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
        let instruction = parts[0].uppercased()
        let argument = parts.count > 1 ? parts[1].trimmingCharacters(in: .whitespaces) : ""
        if instruction == "HEALTHCHECK" { throw unsupported("commit change \(instruction)") }
        guard !argument.isEmpty else { throw invalid("\(instruction) requires an argument") }
        switch instruction {
        case "ONBUILD":
            config["OnBuild"] = .strings(config["OnBuild"].strings + [try commitOnBuildTrigger(argument)])
        case "CMD":
            config["Cmd"] = .strings(commandForm(argument))
            cmdSet = true
        case "ENTRYPOINT":
            config["Entrypoint"] = .strings(commandForm(argument))
            if !cmdSet { config["Cmd"] = .null }
        case "ENV":
            var env = config["Env"].strings
            for (key, value) in try nameValues(argument, instruction: instruction) {
                env.removeAll { $0 == key || $0.hasPrefix(key + "=") }
                env.append(key + "=" + value)
            }
            config["Env"] = .strings(env)
        case "LABEL":
            for (key, value) in try nameValues(argument, instruction: instruction) {
                config["Labels"][key] = .string(value)
            }
        case "EXPOSE":
            for port in try shellWords(argument) { config["ExposedPorts"][try exposedPort(port)] = [:] }
        case "VOLUME":
            let paths = argument.hasPrefix("[") ? try jsonStrings(argument) : try shellWords(argument)
            for path in paths {
                guard path.hasPrefix("/") else { throw invalid("VOLUME paths must be absolute") }
                config["Volumes"][path] = [:]
            }
        case "WORKDIR":
            // Moby's `normalizeWorkdir`: `filepath.Clean` of an absolute path, or
            // `filepath.Join("/", current, requested)`, so an empty current is "/".
            let current = config["WorkingDir"].string
            config["WorkingDir"] = .string(
                cleanedAbsolutePath(argument.hasPrefix("/") ? argument : "/" + current + "/" + argument))
        case "USER": config["User"] = .string(argument)
        case "STOPSIGNAL": config["StopSignal"] = .string(argument)
        default: throw invalid("\(parts[0]) is not a valid change command")
        }
    }
    return config
}

/// Validate only the ONBUILD wrapper, not the deferred instruction's semantics.
/// A full Dockerfile parser is intentionally out of scope for commit changes.
private func commitOnBuildTrigger(_ trigger: String) throws -> String {
    guard !trigger.contains(where: { $0.isNewline }) else { throw invalid("ONBUILD trigger must be one line") }
    let instruction =
        trigger.split(maxSplits: 1, whereSeparator: { $0 == " " || $0 == "\t" })
        .first.map(String.init) ?? ""
    guard !instruction.hasPrefix("--") else { throw invalid("ONBUILD does not accept flags") }
    guard !["ONBUILD", "FROM", "MAINTAINER"].contains(instruction.uppercased()) else {
        throw invalid("ONBUILD cannot trigger \(instruction)")
    }
    // Reject even quoted/literal heredoc markers conservatively: recognizing
    // their context requires Dockerfile parsing, not shell word splitting.
    guard !trigger.hasSuffix("\\"), !trigger.contains("<<") else {
        throw invalid("ONBUILD line continuations and heredocs are not supported in commit changes")
    }
    return trigger
}

/// Go's `filepath.Clean` for a slash-separated absolute path.
func cleanedAbsolutePath(_ path: String) -> String {
    var parts: [Substring] = []
    for part in path.split(separator: "/") {
        if part == "." { continue }
        if part == ".." {
            _ = parts.popLast()
        } else {
            parts.append(part)
        }
    }
    return "/" + parts.joined(separator: "/")
}

private func commandForm(_ argument: String) -> [String] {
    (try? jsonStrings(argument)) ?? ["/bin/sh", "-c", argument]
}

private func jsonStrings(_ text: String) throws -> [String] {
    guard case .array(let values) = try JSON.decode(Data(text.utf8)),
        values.allSatisfy({ if case .string = $0 { true } else { false } })
    else { throw invalid("expected a JSON array of strings") }
    return values.map(\.string)
}

/// Dockerfile word splitting: whitespace separates words; quotes group them
/// and backslashes escape outside single quotes.
func shellWords(_ text: String) throws -> [String] {
    var words: [String] = []
    var word = ""
    var quote: Character?
    var escaped = false
    var started = false
    for character in text {
        if escaped {
            word.append(character)
            escaped = false
        } else if character == "\\" && quote != "'" {
            escaped = true
            started = true
        } else if let open = quote {
            if character == open { quote = nil } else { word.append(character) }
        } else if character == "\"" || character == "'" {
            quote = character
            started = true
        } else if character.isWhitespace {
            if started { words.append(word) }
            word = ""
            started = false
        } else {
            word.append(character)
            started = true
        }
    }
    guard quote == nil, !escaped else { throw invalid("unterminated quote or escape in change") }
    if started { words.append(word) }
    return words
}

/// `KEY=value ...`, or the legacy single `KEY value with spaces` form.
private func nameValues(_ argument: String, instruction: String) throws -> [(String, String)] {
    let words = try shellWords(argument)
    guard let first = words.first, first.contains("=") else {
        let parts = argument.split(separator: " ", maxSplits: 1).map(String.init)
        guard parts.count == 2, !parts[0].isEmpty else { throw invalid("\(instruction) requires KEY=value") }
        return [(parts[0], parts[1].trimmingCharacters(in: .whitespaces))]
    }
    return try words.map { word in
        let pair = word.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        guard pair.count == 2, !pair[0].isEmpty else { throw invalid("\(instruction) requires KEY=value") }
        return (pair[0], pair[1])
    }
}

private func exposedPort(_ value: String) throws -> String {
    let parts = value.lowercased().split(separator: "/", omittingEmptySubsequences: false).map(String.init)
    guard (1...2).contains(parts.count), let port = Int(parts[0]), (1...65535).contains(port) else {
        throw invalid("invalid EXPOSE port \(value)")
    }
    let proto = parts.count == 2 ? parts[1] : "tcp"
    guard ["tcp", "udp", "sctp"].contains(proto) else { throw invalid("invalid EXPOSE protocol \(proto)") }
    return "\(port)/\(proto)"
}

/// Hashes a staged file in bounded chunks and renames it to its blob path.
private func moveIntoBlobs(_ path: String, blobs: String) throws -> (digest: String, size: Int64) {
    let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
    defer { try? handle.close() }
    var hasher = SHA256()
    var size: Int64 = 0
    while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
        hasher.update(data: chunk)
        size += Int64(chunk.count)
    }
    let hex = hasher.finalize().map { String(format: "%02x", $0) }.joined()
    try FileManager.default.moveItem(atPath: path, toPath: blobs + "/" + hex)
    return ("sha256:" + hex, size)
}

private func writeBlob(_ data: Data, blobs: String) throws -> (digest: String, size: Int64) {
    let hex = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    try data.write(to: URL(fileURLWithPath: blobs + "/" + hex))
    return ("sha256:" + hex, Int64(data.count))
}
