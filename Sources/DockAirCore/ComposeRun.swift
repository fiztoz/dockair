import Foundation

public struct ComposeRunOptions: Sendable {
    public var command: [String] = []
    public var entrypoint: [String]?
    public var environment: [String: String] = [:]
    public var user: String?
    public var workdir: String?
    public var name: String?
    public var autoRemove = false
    public var noDeps = false
    public var servicePorts = false
    public var useAliases = false
    public var interactive = true
    public var tty = false
    public var build: ComposeBuildMode = .automatic

    public init() {}

    /// Docker Compose 5.8 uses go-shellwords.Parse for this CLI option. It splits
    /// argv without executing a shell, expanding variables, or processing comments.
    public mutating func setEntrypoint(_ value: String) throws {
        var words: [String] = []
        var word = ""
        var closing: Unicode.Scalar?
        var escaped = false
        var quoted = false
        var hasWord = false
        var afterDollar = false
        let syntaxError = invalid("invalid command line string for --entrypoint")

        func finishWord() {
            if hasWord { words.append(word) }
            word = ""
            quoted = false
            hasWord = false
        }
        parse: for scalar in value.unicodeScalars {
            let followsDollar = afterDollar
            afterDollar = false
            let inSubstitution = closing == ")" || closing == "`"
            if escaped {
                escaped = false
                quoted = true
                hasWord = true
                if inSubstitution {
                    word.append("\\")
                    word.unicodeScalars.append(scalar)
                } else {
                    switch scalar {
                    case "n": word.append("\n")
                    case "t": word.append("\t")
                    default: word.unicodeScalars.append(scalar)
                    }
                }
                continue
            }
            if scalar == "\\" && closing != "'" {
                escaped = true
                continue
            }
            if let end = closing {
                if scalar == end {
                    if inSubstitution { word.unicodeScalars.append(scalar) }
                    closing = nil
                } else {
                    if end == ")" && scalar == "(" { throw syntaxError }
                    word.unicodeScalars.append(scalar)
                }
                continue
            }
            switch scalar {
            case " ", "\r", "\t", "\n":
                finishWord()
                continue
            case "'", "\"":
                closing = scalar
                quoted = true
                hasWord = true
                continue
            case "`":
                closing = scalar
            case "(":
                guard followsDollar else { throw syntaxError }
                closing = ")"
            case ")":
                throw syntaxError
            case ";", "&", "|", "<", ">":
                // Parse returns the first command only. An unquoted file descriptor
                // immediately preceding an output redirect is not part of argv.
                if scalar == ">", !quoted, !word.isEmpty, word.utf8.allSatisfy({ (48...57).contains($0) }) {
                    hasWord = false
                }
                break parse
            default:
                afterDollar = scalar == "$"
            }
            hasWord = true
            word.unicodeScalars.append(scalar)
        }
        guard !escaped, closing == nil else { throw syntaxError }
        finishWord()
        entrypoint = words
    }
}

struct ComposeOneOff {
    let service: String
    let name: String
    let config: JSON
    let noDeps: Bool

    init(project: ComposeProject, service: ComposeService, options: ComposeRunOptions) throws {
        self.service = service.name
        noDeps = options.noDeps
        let slug = newID()
        name = options.name ?? "\(project.name)-\(service.name)-run-\(slug.prefix(12))"
        try checkName(name, limit: nil)
        guard name.count >= 2, !name.contains(where: \.isNewline) else {
            throw invalid("a one-off container name requires at least two valid characters")
        }
        if options.name != nil {
            // An explicitly named one-off cannot occupy a service's canonical or staging slot.
            let folded = name.lowercased()
            let base = folded.hasSuffix("-next") ? String(folded.dropLast(5)) : folded
            for declared in project.services {
                let canonical = declared.containerName.lowercased()
                if folded == canonical || folded == canonical + "-next" {
                    throw conflict("name \(name) belongs to a Compose service")
                }
                let prefix = "\(project.name)-\(declared.name)-".lowercased()
                if !declared.hasCustomContainerName, base.hasPrefix(prefix),
                    let index = Int(base.dropFirst(prefix.count)), index > 0,
                    declared.instanceName(index).lowercased() == base
                {
                    throw conflict("name \(name) belongs to a Compose service")
                }
            }
        }
        var body = service.containerConfig(index: -1)
        if !options.command.isEmpty { body["Cmd"] = .strings(options.command) }
        if let entrypoint = options.entrypoint {
            body["Entrypoint"] = .strings(entrypoint)
            if options.command.isEmpty { body["Cmd"] = [] }
        }
        if let user = options.user, !user.isEmpty { body["User"] = .string(user) }
        if let directory = options.workdir, !directory.isEmpty { body["WorkingDir"] = .string(directory) }
        if !options.environment.isEmpty {
            for (key, value) in options.environment {
                guard !key.isEmpty, !key.contains("="), !key.contains("\0"), !value.contains("\0") else {
                    throw invalid("invalid one-off environment variable")
                }
            }
            let inherited = body["Env"].strings.filter { entry in
                let key = String(entry.prefix(while: { $0 != "=" }))
                return options.environment[key] == nil
            }
            body["Env"] = .strings(
                inherited + options.environment.sorted(by: { $0.key < $1.key }).map { "\($0.key)=\($0.value)" })
        }
        body["Tty"] = .bool(options.tty)
        body["OpenStdin"] = .bool(options.interactive)
        body["AttachStdin"] = .bool(options.interactive)
        body["StdinOnce"] = .bool(options.interactive)
        body["HostConfig"]["AutoRemove"] = .bool(options.autoRemove)
        body["HostConfig"]["RestartPolicy"] = ["Name": "no"]
        if !options.servicePorts {
            body["HostConfig"]["PortBindings"] = [:]
            body["ExposedPorts"] = .object(service.explicitlyExposedPorts)
        }
        for network in body["NetworkingConfig"]["EndpointsConfig"].object.keys {
            var aliases =
                options.useAliases ? body["NetworkingConfig"]["EndpointsConfig"][network]["Aliases"].strings : []
            // Docker adds the one-off's own name in both modes. Long Docker names may
            // exceed a DNS label, in which case only valid service aliases can resolve.
            if discoveryName(name) != nil, !aliases.contains(name) { aliases.insert(name, at: 0) }
            body["NetworkingConfig"]["EndpointsConfig"][network]["Aliases"] = .strings(aliases)
        }
        body["Labels"]["com.docker.compose.oneoff"] = "True"
        body["Labels"]["com.docker.compose.slug"] = .string(slug)
        body["Labels"]["com.docker.compose.project"] = .string(project.name)
        body["Labels"]["com.docker.compose.service"] = .string(service.name)
        try validateCreate(body)
        config = body
    }
}
