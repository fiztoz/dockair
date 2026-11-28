import Foundation

struct ComposePullImage: Sendable {
    let reference: String
    let platform: String
    var onlyIfMissing: Bool
    var buildable: Bool
}

/// The image-only projection of a normalized Compose model. Pull does not
/// create project resources, open service env files or run build recipes.
/// Pass the targeted `docker compose config --format json -- SERVICE...` output:
/// like `docker compose pull`, it enables the profiles of the named services,
/// which an untargeted model omits.
public struct ComposeImagePullPlan: Sendable {
    let images: [ComposePullImage]

    public init(
        config: Data, services: [String], includeDependencies: Bool, ignoreBuildable: Bool,
        policy: String?, defaultPlatform: String
    ) throws {
        let model = try ComposeProject.model(config)
        let active = model["services"].object
        let selected = Set(services)
        if let unknown = selected.subtracting(active.keys).sorted().first {
            throw invalid("unknown Compose service " + unknown)
        }
        if let policy { _ = try ComposePullPolicy(policy) }
        var targets: [ComposePullImage] = []
        var positions: [String: Int] = [:]
        func add(_ ref: String, policy: ComposePullPolicy, platform: String, buildable: Bool) throws {
            guard !ref.isEmpty, policy != .never, policy != .build else { return }
            try checkReference(ref)
            let canonical = try canonicalImageReference(ref)
            let platform = try ComposePlatformScope.runtime.normalize(platform)
            let key = canonical + "|" + platform
            let onlyIfMissing = policy == .missing && !canonical.hasSuffix(":latest")
            if let index = positions[key] {
                targets[index].onlyIfMissing = targets[index].onlyIfMissing && onlyIfMissing
                targets[index].buildable = targets[index].buildable && buildable
            } else {
                positions[key] = targets.count
                targets.append(
                    ComposePullImage(
                        reference: ref, platform: platform, onlyIfMissing: onlyIfMissing, buildable: buildable))
            }
        }
        // Docker Compose pulls only the named services unless --include-deps adds
        // everything they transitively depend on. Normalized depends_on already
        // carries the links, volumes_from and network_mode, ipc and pid service:
        // edges. Walk them even though a targeted model is limited to this closure:
        // a model can hold other services, and an optional edge can name an
        // inactive service that the model omits.
        var chosen = selected
        var pending = includeDependencies ? Array(selected) : []
        while let name = pending.popLast() {
            for dependency in active[name]!["depends_on"].object.keys
            where active[dependency] != nil && chosen.insert(dependency).inserted {
                pending.append(dependency)
            }
        }
        for name in active.keys.sorted() where selected.isEmpty || chosen.contains(name) {
            let service = active[name]!
            if service["provider"] != .null { throw unsupported("Compose image provider for " + name) }
            let ref = service["image"].string
            let buildable = service["build"] != .null
            let configured = policy ?? service["pull_policy"].string
            // An explicitly requested pull refreshes an implicit/moving tag
            // and overrides the time window of daily, weekly and every_*.
            let pullPolicy = configured.isEmpty ? .always : try ComposePullPolicy(configured)
            if !ignoreBuildable || !buildable {
                try add(
                    ref, policy: pullPolicy, platform: service["platform"].optionalString ?? defaultPlatform,
                    buildable: buildable)
            }
            for hook in service["pre_start"].array {
                let hookImage = hook["image"].string
                if hookImage != ref {
                    try add(
                        hookImage, policy: pullPolicy == .build ? .missing : pullPolicy,
                        platform: defaultPlatform, buildable: false)
                }
            }
        }
        images = targets
    }

    public func run(socket: String, docker: ProcessRunner, quiet: Bool, ignoreFailures: Bool) async throws {
        var failures: [String] = []
        for image in images {
            try Task.checkCancellation()
            if image.onlyIfMissing {
                let query = image.platform.isEmpty ? "" : "?platform=" + image.platform
                let result = try await requestDaemon(
                    socket: socket, path: "/images/" + image.reference + "/json" + query)
                if result.status == 200 { continue }
                guard result.status == 404 else {
                    throw APIError(result.status, try JSON.decode(result.body)["message"].string)
                }
            }
            var args = ["--host", "unix://" + socket, "pull", "--quiet"]
            if !image.platform.isEmpty { args += ["--platform", image.platform] }
            do {
                _ = try await docker.checked(args + ["--", image.reference], timeout: .seconds(1800))
                if !quiet { FileHandle.standardError.write(Data(("Pulled " + image.reference + "\n").utf8)) }
            } catch {
                try Task.checkCancellation()
                let message = image.reference + ": " + String(describing: error)
                if !ignoreFailures && !image.buildable { throw CommandError(code: 1, description: message) }
                if ignoreFailures {
                    FileHandle.standardError.write(Data((message + "\n").utf8))
                } else {
                    failures.append(message)
                }
            }
        }
        if !failures.isEmpty { throw CommandError(code: 1, description: failures.joined(separator: "\n")) }
    }
}
