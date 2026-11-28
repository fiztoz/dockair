import Darwin
import Foundation
import SystemPackage

public struct ComposePullPolicy: RawRepresentable, Equatable, Sendable {
    public let rawValue: String
    private let refreshSeconds: Int64?

    public static let missing = Self("missing", seconds: nil)
    public static let never = Self("never", seconds: nil)
    public static let always = Self("always", seconds: nil)
    public static let build = Self("build", seconds: nil)

    private init(_ value: String, seconds: Int64?) {
        rawValue = value
        refreshSeconds = seconds
    }

    public init?(rawValue: String) {
        switch rawValue {
        case "missing", "never", "always", "build": self.init(rawValue, seconds: nil)
        case "refresh": self.init(rawValue, seconds: 0)
        case "daily": self.init(rawValue, seconds: 86_400)
        case "weekly": self.init(rawValue, seconds: 604_800)
        default:
            // The Compose 5.8 schema accepts integer components in weeks, days,
            // hours, minutes and seconds. Its duration type is signed nanoseconds.
            guard rawValue.hasPrefix("every_") else { return nil }
            var rest = rawValue.dropFirst(6)
            guard !rest.isEmpty else { return nil }
            let units: [Character: Int64] = ["w": 604_800, "d": 86_400, "h": 3600, "m": 60, "s": 1]
            let limit = Int64.max / 1_000_000_000
            var seconds: Int64 = 0
            while !rest.isEmpty {
                let digits = rest.prefix { $0.isASCII && $0.isNumber }
                rest = rest.dropFirst(digits.count)
                guard let count = Int64(digits), let unit = rest.first, let scale = units[unit],
                    count <= (limit - seconds) / scale
                else { return nil }
                seconds += count * scale
                rest.removeFirst()
            }
            self.init(rawValue, seconds: seconds)
        }
    }

    func requiresRefresh(_ image: JSON, now: Date = Date()) -> Bool {
        if self == .always { return true }
        guard let refreshSeconds else { return false }
        guard let last = imageCreationTimestamp(image["Metadata"]["LastTagTime"].string) else { return true }
        return now.timeIntervalSince1970 > Double(last.seconds + refreshSeconds) + Double(last.nanoseconds) / 1e9
    }

    init(_ value: String) throws {
        if value.isEmpty || value == "if_not_present" {
            self = .missing
            return
        }
        guard let policy = Self(rawValue: value) else { throw unsupported("Compose pull policy \(value)") }
        self = policy
    }
}

func validateComposeBuildTag(_ tag: String) throws {
    try checkSaveName(tag)
    guard !tag.contains("@"), !isDigestOnlyImageReference(tag) else {
        throw invalid("a Compose build needs a taggable image name")
    }
}

enum ComposePlatformScope {
    case runtime, build

    func normalize(_ value: String) throws -> String {
        // BuildKit can cross-build a 386 image without running it as an Apple Container VM.
        if self == .build && value == "linux/386" { return value }
        let platform = value == "linux/arm64/v8" ? "linux/arm64" : value
        _ = try nativePlatform(platform)
        return platform
    }
}

/// Input normalized by Compose. In particular, the context is already anchored
/// at the project file, while a relative Dockerfile is anchored at its context.
public struct ComposeBuild: Sendable, Equatable {
    private let context: String
    /// Standard input for `arguments(image:)` when the Compose file provides the Dockerfile itself.
    public let inlineDockerfile: Data?
    private let flags: [String]
    private let attestations: [String]
    private let secretFiles: [String]
    let contexts: [String: String]
    private let cacheGrants: Set<String>
    let tags: [String]

    init(
        _ build: JSON, servicePlatform: String, secrets: [String: String],
        platformScope: ComposePlatformScope = .runtime
    )
        throws
    {
        try composeFields(
            build,
            [
                "context", "dockerfile", "dockerfile_inline", "args", "target", "labels", "tags", "platforms",
                "no_cache", "pull", "network", "shm_size", "secrets", "provenance", "sbom", "cache_from", "cache_to",
                "ssh", "additional_contexts", "privileged", "entitlements",
            ], at: "build")
        try validateTypes(
            build, strings: ["context", "dockerfile", "dockerfile_inline", "target", "network", "shm_size"],
            bools: ["no_cache", "pull", "privileged"], arrays: ["secrets"], maps: ["args"],
            stringArrays: ["tags", "platforms", "cache_from", "cache_to", "ssh", "entitlements"],
            stringMaps: ["labels", "additional_contexts"])
        contexts = build["additional_contexts"].stringMap
        for (name, source) in contexts {
            guard !name.isEmpty, !name.contains("="), !name.contains("\0"), !source.isEmpty, !source.contains("\0")
            else {
                throw invalid("invalid Compose additional build context")
            }
        }
        let directory = build["context"].string
        guard directory.hasPrefix("/"), !directory.contains("\0") else {
            throw unsupported("Compose builds require an absolute local context from docker compose config")
        }
        context = FilePath(directory).lexicallyNormalized().string
        let file = build["dockerfile"].string
        let recipe = build["dockerfile_inline"].string
        let dockerfile: String
        if recipe.isEmpty {
            let path = build["dockerfile"].optionalString ?? "Dockerfile"
            guard !path.isEmpty, !path.contains("\0"), !path.contains("://") else {
                throw invalid("invalid local Compose Dockerfile")
            }
            dockerfile = FilePath(path.hasPrefix("/") ? path : context + "/" + path).lexicallyNormalized().string
            inlineDockerfile = nil
        } else {
            guard file.isEmpty else {
                throw invalid("Compose build dockerfile and dockerfile_inline are mutually exclusive")
            }
            // buildx build --file - reads only the Dockerfile from stdin. COPY still uses the local context.
            dockerfile = "-"
            inlineDockerfile = Data(recipe.utf8)
        }
        var attests: [String] = []
        for kind in ["provenance", "sbom"] {
            // Compose 5.8's toBakeAttest preserves the configured CSV options as one Buildx argument.
            let value: String
            switch build.object[kind] {
            case nil: value = ""
            case .bool(let flag): value = flag ? "true" : "false"
            case .string(let text) where !text.contains("\0"): value = text
            default: throw invalid("Compose build \(kind) must be a boolean or string")
            }
            if value.isEmpty { continue }
            let base = "type=" + kind
            switch value {
            case "true": attests += ["--attest", base]
            case "false": attests += ["--attest", base + ",disabled=true"]
            default: attests += ["--attest", base + "," + value]
            }
        }
        attestations = attests
        var options = ["--file", dockerfile]
        var seenPlatforms = Set<String>()
        let platforms = try build["platforms"].strings.map(platformScope.normalize).filter {
            seenPlatforms.insert($0).inserted
        }
        guard !platforms.contains("") else { throw invalid("empty Compose build platform") }
        if !platforms.isEmpty {
            guard servicePlatform.isEmpty || platforms.contains(servicePlatform) else {
                throw invalid("Compose build platforms must include the service platform")
            }
            options += ["--platform", platforms.joined(separator: ",")]
        } else if !servicePlatform.isEmpty {
            options += ["--platform", servicePlatform]
        }
        var grants = Set<String>()
        options += try composeCacheArguments(build["cache_from"].strings, flag: "--cache-from", grants: &grants)
        options += try composeCacheArguments(build["cache_to"].strings, flag: "--cache-to", grants: &grants)
        cacheGrants = grants
        for entry in build["ssh"].strings {
            guard !entry.isEmpty, !entry.contains("\0") else { throw invalid("invalid Compose build SSH grant") }
            // Compose's toBakeSSH emits the ID alone for an empty path. Keep other paths verbatim,
            // including spaces, '=' and comma-separated key files. Buildx owns the SSH session.
            let parts = entry.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let spec = parts.count == 2 && parts[1].isEmpty ? String(parts[0]) : entry
            options += ["--ssh", spec]
        }
        for (field, flag) in [("args", "--build-arg"), ("labels", "--label")] {
            for (key, value) in build[field].object.sorted(by: { $0.key < $1.key }) {
                guard !key.isEmpty, !key.contains("="), !key.contains("\0") else {
                    throw invalid("invalid Compose build \(field) key")
                }
                if value == .null && field == "args" {
                    options += [flag, key]
                } else {
                    guard case .string(let text) = value, !text.contains("\0") else {
                        throw invalid("invalid Compose build \(field) value")
                    }
                    options += [flag, key + "=" + text]
                }
            }
        }
        // Buildx uses CSV fields inside each --secret argument. Only the selected ID and
        // file path belong here. BuildKit obtains the bytes from the client's secret session.
        var secretPaths: [String: String] = [:]
        for grant in build["secrets"].array {
            try composeFields(grant, ["source", "target", "uid", "gid", "mode"], at: "build secret")
            try validateTypes(grant, strings: ["source", "target", "uid", "gid", "mode"])
            let key = grant["source"].string
            guard let source = secrets[key] else { throw invalid("undefined Compose build secret \(key)") }
            let id = grant["target"].string.isEmpty ? key : grant["target"].string
            guard !id.isEmpty, !id.contains("\0") else { throw invalid("invalid Compose build secret ID") }
            guard secretPaths[id] == nil || secretPaths[id] == source else {
                throw invalid("multiple Compose build secret sources for ID \(id)")
            }
            secretPaths[id] = source
        }
        for (id, source) in secretPaths.sorted(by: { $0.key < $1.key }) {
            let fields = ["id=" + id, "type=file", "src=" + source]
            options += [
                "--secret",
                fields.map { field in
                    guard field.contains(where: { ",\"\r\n".contains($0) }) else { return field }
                    return "\"" + field.replacingOccurrences(of: "\"", with: "\"\"") + "\""
                }.joined(separator: ","),
            ]
        }
        secretFiles = Set(secretPaths.values).sorted()
        let network = build["network"].string
        guard ["", "default", "none", "host"].contains(network) else {
            throw unsupported("Compose build network \(network)")
        }
        if !network.isEmpty { options += ["--network", network] }
        // Compose's privileged flag grants permission to request BuildKit's insecure mode.
        // The Dockerfile chooses which steps use it, and the selected builder must allow it.
        var entitlements = Set(build["entitlements"].strings)
        if build["privileged"].bool { entitlements.insert("security.insecure") }
        if network == "host" { entitlements.insert("network.host") }
        for entitlement in entitlements.sorted() {
            guard ["security.insecure", "network.host"].contains(entitlement) else {
                throw unsupported("Compose build entitlement \(entitlement)")
            }
            options += ["--allow", entitlement]
        }
        if let size = build["shm_size"].optionalString {
            guard let bytes = UInt64(size) else { throw invalid("invalid Compose build shm_size") }
            options += ["--shm-size", String(bytes)]
        }
        if let target = build["target"].optionalString, !target.isEmpty {
            guard !target.contains("\0") else { throw invalid("invalid Compose build target") }
            options += ["--target", target]
        }
        if build["pull"].bool { options.append("--pull") }
        if build["no_cache"].bool { options.append("--no-cache") }
        flags = options
        tags = build["tags"].strings
        for tag in tags { try validateComposeBuildTag(tag) }
    }

    public func arguments(image: String) -> [String] {
        arguments(image: image, builder: "default")
    }

    func arguments(image: String, builder: String) -> [String] {
        var seen = Set<String>()
        return arguments(tags: ([image] + tags).filter { seen.insert($0).inserted }, builder: builder)
    }

    func arguments(tags: [String], builder: String = "default") -> [String] {
        var result = ["buildx", "build", "--load", "--builder", builder] + attestations
        for tag in tags { result += ["--tag", tag] }
        for (name, source) in contexts.sorted(by: { $0.key < $1.key }) {
            result += ["--build-context", name + "=" + source]
        }
        return result + flags + [context]
    }

    func hasSameInputs(as other: Self) -> Bool {
        context == other.context && contexts == other.contexts && flags == other.flags
            && attestations == other.attestations
            && inlineDockerfile == other.inlineDockerfile
    }

    func validateSecretFiles() throws {
        for file in secretFiles {
            var info = stat()
            guard stat(file, &info) == 0 && info.st_mode & S_IFMT == S_IFREG else {
                throw invalid("Compose build secret at \(file) must be an existing regular file")
            }
        }
    }

    var serviceContexts: Set<String> {
        Set(contexts.values.compactMap { $0.hasPrefix("service:") ? String($0.dropFirst(8)) : nil })
    }

    // Bake links sibling services within one solve. Use the same validated options as
    // standalone builds, including values containing commas, dollar signs or spaces.
    func bakeTarget(tags: [String], names: [String: String], grants: inout Set<String>) throws -> JSON {
        var target: JSON = ["context": .string(context), "tags": .strings(tags), "output": ["type=docker"]]
        grants.insert("fs.read=" + context)
        grants.formUnion(cacheGrants)
        for file in secretFiles { grants.insert("fs.read=" + file) }
        for (name, source) in contexts {
            if source.hasPrefix("service:") {
                let service = String(source.dropFirst(8))
                guard let linked = names[service] else {
                    throw invalid("unknown Compose build context service \(service)")
                }
                target["contexts"][name] = .string("target:" + linked)
            } else {
                target["contexts"][name] = .string(source)
                if source.hasPrefix("/") { grants.insert("fs.read=" + source) }
                if source.hasPrefix("cwd://") { grants.insert("fs.read=" + source.dropFirst(6)) }
                if source.hasPrefix("oci-layout://") {
                    let layout = String(source.dropFirst("oci-layout://".count))
                    let path = layout.replacing(/(?:@sha256:[0-9a-f]{64}|:[\w][\w.-]{0,127})$/, with: "")
                    grants.insert("fs.read=" + path)
                }
            }
        }
        var options = (attestations + flags).makeIterator()
        while let flag = options.next() {
            if flag == "--pull" || flag == "--no-cache" {
                target[String(flag.dropFirst(2))] = true
                continue
            }
            guard let value = options.next() else { throw invalid("incomplete Compose build option \(flag)") }
            switch flag {
            case "--file":
                if let inlineDockerfile {
                    target["dockerfile-inline"] = .string(String(decoding: inlineDockerfile, as: UTF8.self))
                } else {
                    target["dockerfile"] = .string(value)
                    grants.insert("fs.read=" + value)
                }
            case "--build-arg", "--label":
                let parts = value.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                let key = String(parts[0])
                let text = parts.count > 1 ? String(parts[1]) : ProcessInfo.processInfo.environment[key]
                if let text { target[flag == "--label" ? "labels" : "args"][key] = .string(text) }
            case "--platform": target["platforms"] = .strings(value.components(separatedBy: ","))
            case "--network": target["network"] = .string(value)
            case "--allow":
                target["entitlements"] = .array(target["entitlements"].array + [.string(value)])
                grants.insert(value)
            case "--shm-size", "--target": target[String(flag.dropFirst(2))] = .string(value)
            case "--attest", "--secret", "--cache-from", "--cache-to", "--ssh":
                let key = String(flag.dropFirst(2))
                target[key] = .array(target[key].array + [.string(value)])
                if flag == "--ssh" {
                    if let equal = value.firstIndex(of: "=") {
                        for file in value[value.index(after: equal)...].split(separator: ",") {
                            grants.insert("fs.read=" + file)
                        }
                    } else {
                        grants.insert("ssh")
                    }
                }
            default: throw unsupported("Compose Bake option \(flag)")
            }
        }
        return target
    }
}

// Compose passes these strings to Bake. Buildx's build command accepts the same CSV grammar,
// but Bake additionally deduplicates parsed entries. Duplicate exports can fail a BuildKit solve.
private func composeCacheArguments(_ entries: [String], flag: String, grants: inout Set<String>) throws -> [String] {
    var arguments: [String] = []
    var seen = Set<[String: String]>()
    for (index, entry) in entries.enumerated() where !entry.isEmpty {
        let message = "invalid Compose build \(flag.dropFirst(2)) entry \(index + 1)"
        guard !entry.contains("\0") else { throw invalid(message + ": unexpected NUL") }
        var record = entry[...]
        if record.last == "\n" || record.last == "\r\n" { record = record.dropLast() }
        guard !record.isEmpty else { throw invalid(message + ": empty CSV record") }
        var fields: [String] = []
        while true {
            // One quoted field (with CSV double-quote escaping) or one unquoted field.
            guard let field = record.prefixMatch(of: /(?:"((?:""|[^"])*)"|([^",]*))(?=,|\z)/) else {
                throw invalid(message + ": invalid CSV quoting")
            }
            let value =
                field.output.1.map { $0.replacingOccurrences(of: "\"\"", with: "\"") }
                ?? String(field.output.2 ?? "")
            fields.append(value)
            record = record[field.range.upperBound...]
            if record.isEmpty { break }
            record.removeFirst()
        }
        if !entry.contains("=") {
            // Buildx accepts several registry references in a single ref-only entry.
            for ref in fields {
                guard !ref.isEmpty, !ref.contains(where: { $0 == "," || $0 == "\"" }) else {
                    throw invalid(message + ": invalid registry cache reference")
                }
                if seen.insert(["type": "registry", "ref": ref]).inserted { arguments += [flag, ref] }
            }
        } else {
            var attributes: [String: String] = [:]
            for field in fields {
                guard let equal = field.firstIndex(of: "=") else { throw invalid(message + ": expected key=value") }
                attributes[field[..<equal].lowercased()] = String(field[field.index(after: equal)...])
            }
            guard let type = attributes["type"], !type.isEmpty else { throw invalid(message + ": type required") }
            let exporting = flag == "--cache-to"
            if type == "local", let path = attributes[exporting ? "dest" : "src"], !path.isEmpty {
                grants.insert((exporting ? "fs.write=" : "fs.read=") + path)
            }
            // Keep all backend-specific options and the original quoting in one process argument.
            if seen.insert(attributes).inserted { arguments += [flag, entry] }
        }
    }
    return arguments
}

/// One local build can satisfy several services by publishing their declared image names and aliases.
struct ComposeBuildOutputs {
    struct Target {
        let build: ComposeBuild
        var tags: [String: String] = [:]  // Canonical reference to the spelling passed to Buildx.
        var primaryImages: Set<String> = []
    }

    var targets: [String: Target] = [:]
    var owner: [String: String] = [:]

    init(_ services: [ComposeService]) throws {
        for service in services {
            guard let build = service.build else { continue }
            let primary = try canonicalImageReference(service.image)
            let outputs = try ([service.image] + build.tags).map { (try canonicalImageReference($0), $0) }
            let prior = Set(outputs.compactMap { owner[$0.0] }).sorted()
            let key = prior.first ?? primary
            var target = targets[key] ?? Target(build: build)
            for (reference, _) in outputs {
                if let claimed = owner[reference], let previous = targets[claimed],
                    !build.hasSameInputs(as: previous.build)
                {
                    throw invalid("conflicting Compose build definitions for image \(reference)")
                }
            }
            // A third equivalent definition can connect two previously disjoint sets of tags.
            for previous in prior.dropFirst() {
                guard let merged = targets.removeValue(forKey: previous) else { continue }
                target.primaryImages.formUnion(merged.primaryImages)
                target.tags.merge(merged.tags) { first, _ in first }
                for reference in merged.tags.keys { owner[reference] = key }
            }
            target.primaryImages.insert(primary)
            for (reference, tag) in outputs {
                if target.tags[reference] == nil { target.tags[reference] = tag }
                owner[reference] = key
            }
            targets[key] = target
        }
    }
}
