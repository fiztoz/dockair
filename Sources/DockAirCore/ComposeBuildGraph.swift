import Foundation

/// Build-context edges connect image recipes independently of the runtime depends_on graph.
struct ComposeBuildGraph {
    let outputs: ComposeBuildOutputs
    private let edges: [String: Set<String>]
    private let serviceNames: [String: String]
    private let targetNames: [String: String]

    init(services: [ComposeService], selecting roots: [ComposeService]) throws {
        let available = Dictionary(uniqueKeysWithValues: services.map { ($0.name, $0) })
        var recipes: [String: ComposeService] = [:]
        var pending = roots
        while let service = pending.popLast() {
            guard recipes[service.name] == nil else { continue }
            recipes[service.name] = service
            for name in service.build?.serviceContexts ?? [] {
                guard let dependency = available[name], dependency.build != nil else {
                    throw invalid("service \(service.name) requires buildable Compose context service \(name)")
                }
                pending.append(dependency)
            }
        }
        let ordered = recipes.values.sorted { $0.name < $1.name }
        let outputs = try ComposeBuildOutputs(ordered)
        self.outputs = outputs
        var owners: [String: String] = [:]
        var names: [String: String] = [:]
        var used = Set<String>()
        for service in ordered where service.build != nil {
            guard let owner = outputs.owner[try canonicalImageReference(service.image)] else {
                throw invalid("missing build output for Compose service \(service.name)")
            }
            owners[service.name] = owner
            if names[owner] == nil {
                var target = service.name.replacingOccurrences(of: ".", with: "_")
                while !used.insert(target).inserted { target += "_" }
                names[owner] = target
            }
        }
        targetNames = names
        serviceNames = owners.compactMapValues { names[$0] }
        var links: [String: Set<String>] = [:]
        for (key, target) in outputs.targets {
            links[key] = Set(target.build.serviceContexts.compactMap { owners[$0] })
        }
        edges = links
        var remaining = links
        while !remaining.isEmpty {
            let ready = remaining.filter { $0.value.isDisjoint(with: remaining.keys) }.keys
            guard !ready.isEmpty else {
                throw invalid(
                    "Compose build context cycle involving \(remaining.keys.compactMap { names[$0] }.sorted())")
            }
            for key in ready { remaining.removeValue(forKey: key) }
        }
    }

    /// Each connected component shares one Bake solve. Unrelated builds retain their direct
    /// buildx invocation. Only requested images and their transitive inputs are eligible.
    func execute(_ requested: Set<String>, builder: String = "default", docker: ([String], Data?) async throws -> Void)
        async throws
    {
        var included = requested
        var pending = Array(requested)
        while let key = pending.popLast() {
            for other in edges[key] ?? [] where included.insert(other).inserted { pending.append(other) }
        }
        var neighbors: [String: Set<String>] = [:]
        for key in included {
            for other in edges[key] ?? [] {
                neighbors[key, default: []].insert(other)
                neighbors[other, default: []].insert(key)
            }
            try outputs.targets[key]?.build.validateSecretFiles()
        }
        var remaining = included
        while let start = remaining.min() {
            pending = [start]
            remaining.remove(start)
            var component: [String] = []
            while let key = pending.popLast() {
                component.append(key)
                for other in neighbors[key] ?? [] where remaining.remove(other) != nil { pending.append(other) }
            }
            var targets: [String: JSON] = [:]
            var grants = Set<String>()
            for key in component.sorted() {
                guard let target = outputs.targets[key], let primary = target.tags[key], let name = targetNames[key]
                else {
                    throw invalid("missing Compose build target")
                }
                let tags = [primary] + target.tags.keys.sorted().filter { $0 != key }.compactMap { target.tags[$0] }
                if component.count == 1 {
                    try await docker(
                        target.build.arguments(tags: tags, builder: builder), target.build.inlineDockerfile)
                } else {
                    targets[name] = try target.build.bakeTarget(tags: tags, names: serviceNames, grants: &grants)
                }
            }
            if !targets.isEmpty {
                let plan: JSON = ["target": .object(targets)]
                var args = ["buildx", "bake", "--builder", builder, "--file", "-"]
                for grant in grants.sorted() { args += ["--allow", grant] }
                // JSON Bake definitions interpolate every string as an HCL template. All Compose
                // interpolation has already run. Escape template openings only inside the data.
                let text = String(decoding: try plan.data(), as: UTF8.self)
                    .replacingOccurrences(of: "${", with: "$${", options: .literal)
                    .replacingOccurrences(of: "%{", with: "%%{", options: .literal)
                try await docker(args + ["--"] + targets.keys.sorted(), Data(text.utf8))
            }
        }
    }
}
