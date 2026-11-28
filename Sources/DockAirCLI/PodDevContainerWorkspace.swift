import Darwin
import DockAirCore
import Foundation

/// The workspace labels Dev Containers uses for `exec --workspace-folder`.
/// The original Compose service hash still describes the user's unmodified model.
struct PodDevContainerWorkspace: Equatable {
    let folder: URL
    let config: URL
    let service: String
    let composeFiles: [URL]

    func label(_ member: inout JSON) {
        guard member["name"].string == service else { return }
        let labels = ["devcontainer.local_folder": folder.path, "devcontainer.config_file": config.path]
        let existing = member["labels"].object
        guard labels.allSatisfy({ existing[$0.key] == nil || existing[$0.key] == .string($0.value) }) else { return }
        let additions = labels.filter { existing[$0.key] == nil }
        if !additions.isEmpty { member["workspaceLabels"] = .strings(additions) }
    }

    static func discover<Command>(
        options: ComposeProjectOptions<Command>, docker: ProcessRunner
    ) async throws -> Self? {
        let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
        let base = options.projectDirectory.map { URL(fileURLWithPath: $0, isDirectory: true, relativeTo: cwd) } ?? cwd
        var files = options.files
        if files.isEmpty {
            // Ask Compose for the effective selection, including .env and --env-file.
            // A nearby Dev Container declaration never supplies new input to Compose.
            let selection = try? await composeRunInheritedEnvironment(
                ["COMPOSE_FILE", "COMPOSE_PATH_SEPARATOR"], runner: docker,
                arguments: options.configArguments(services: []), input: nil)
            try Task.checkCancellation()
            guard let selection else { return nil }
            if let file = selection["COMPOSE_FILE"], !file.isEmpty {
                let separator = selection["COMPOSE_PATH_SEPARATOR"] ?? ":"
                guard !separator.isEmpty else { return nil }
                files = file.components(separatedBy: separator)
            } else {
                files = implicitFiles(from: base)
            }
        }
        guard !files.isEmpty, !files.contains(where: { $0.isEmpty || $0 == "-" || $0.contains("://") }) else {
            return nil
        }
        let selected = files.map { URL(fileURLWithPath: $0, relativeTo: cwd).absoluteURL.standardized }
        var folders = Set<URL>()
        // Only examine the standard Dev Container config locations near the project
        // or a selected Compose file. Resolving a config never runs its commands.
        for directory in [base] + selected.map({ $0.deletingLastPathComponent() }) {
            folders.insert(directory.absoluteURL.standardized)
            folders.insert(directory.deletingLastPathComponent().absoluteURL.standardized)
        }
        var matches: [Self] = []
        for folder in folders {
            for name in [".devcontainer/devcontainer.json", ".devcontainer.json"] {
                let file = folder.appendingPathComponent(name)
                guard let candidate = read(folder: folder, config: file) else { continue }
                let paths = candidate.composeFiles.map { $0.resolvingSymlinksInPath().path }
                guard paths == selected.map({ $0.resolvingSymlinksInPath().path }) else { continue }
                matches.append(candidate)
            }
        }
        return matches.count == 1 ? matches[0] : nil
    }

    private static func implicitFiles(from base: URL) -> [String] {
        var directory = base.absoluteURL.standardized
        let stems = ["compose", "docker-compose"]
        func existing(_ suffix: String) -> [String] {
            stems.flatMap { stem in
                ["yaml", "yml"].map { directory.appendingPathComponent(stem + suffix + "." + $0).path }
            }
            .filter { FileManager.default.fileExists(atPath: $0) }
        }
        while true {
            let primary = existing("")
            if !primary.isEmpty {
                let overrides = existing(".override")
                return primary.count == 1 && overrides.count <= 1 ? primary + overrides : []
            }
            let parent = directory.deletingLastPathComponent()
            if parent.path == directory.path { return [] }
            directory = parent
        }
    }

    private static func read(folder: URL, config: URL) -> Self? {
        let descriptor = open(config.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size <= 1_048_576,
            let data = try? file.read(upToCount: 1_048_577), data.count <= 1_048_576
        else { return nil }
        let decoder = JSONDecoder()
        decoder.allowsJSON5 = true
        guard let object = try? decoder.decode(JSON.self, from: data), !object["service"].string.isEmpty else {
            return nil
        }
        let selection = object["dockerComposeFile"]
        let paths: [String]
        if case .string(let path) = selection { paths = [path] } else { paths = selection.strings }
        guard !paths.isEmpty,
            paths.allSatisfy({ !$0.isEmpty && !$0.contains("\0") && $0 != "-" && !$0.contains("://") })
        else { return nil }
        let root = config.deletingLastPathComponent()
        let composeFiles = paths.map { URL(fileURLWithPath: $0, relativeTo: root).absoluteURL.standardized }
        return Self(folder: folder, config: config, service: object["service"].string, composeFiles: composeFiles)
    }
}
