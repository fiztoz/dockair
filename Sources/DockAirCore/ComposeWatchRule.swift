import Foundation
import SystemPackage

public enum ComposeWatchAction: String, Sendable {
    case sync, restart, rebuild
    case syncRestart = "sync+restart"
    case syncExec = "sync+exec"

    public var synchronizes: Bool { self == .sync || self == .syncRestart || self == .syncExec }
}

public struct ComposeWatchExec: Sendable {
    public let command: [String]
    public let user: String?
    public let workingDirectory: String?
    public let environment: [String]

    fileprivate init(_ value: JSON) throws {
        try composeFields(value, ["command", "user", "working_dir", "environment", "privileged"], at: "watch exec")
        try validateTypes(
            value, strings: ["user", "working_dir"], bools: ["privileged"], maps: ["environment"],
            stringArrays: ["command"])
        guard !value["privileged"].bool else { throw unsupported("privileged Compose watch exec") }
        command = value["command"].strings
        guard let first = command.first, !first.isEmpty, !command.contains(where: { $0.contains("\0") }) else {
            throw invalid("Compose watch sync+exec requires a command")
        }
        user = value["user"].optionalString
        guard user?.contains("\0") != true else { throw invalid("invalid Compose watch exec user") }
        workingDirectory = try value["working_dir"].optionalString.map { try watchPath($0, field: "exec working_dir") }
        environment = try value["environment"].object.sorted(by: { $0.key < $1.key }).map { key, value in
            guard !key.isEmpty, !key.contains("="), !key.contains("\0") else {
                throw invalid("invalid Compose watch exec environment")
            }
            if value == .null { return key }  // docker exec --env KEY inherits the invoking environment.
            guard case .string(let text) = value, !text.contains("\0") else {
                throw invalid("invalid Compose watch exec environment value")
            }
            return key + "=" + text
        }
    }
}

public struct ComposeWatchRule: Sendable {
    public let action: ComposeWatchAction
    public let path: String
    public let target: String?
    public let initialSync: Bool
    public let exec: ComposeWatchExec?
    private let includes: [WatchPattern]
    private let ignores: [WatchPattern]
    private let buildIgnoreCount: Int

    static func rules(service: JSON, loadWatchIgnores: Bool) throws -> [Self] {
        let develop = service["develop"]
        if develop == .null { return [] }
        try composeFields(develop, ["watch"], at: "develop")
        try validateTypes(develop, arrays: ["watch"])
        let rules = develop["watch"].array
        let defaults = try loadWatchIgnores && !rules.isEmpty ? buildWatchIgnores(service["build"]) : []
        return try rules.map { try Self($0, hasBuild: service["build"] != .null, buildIgnores: defaults) }
    }

    private init(_ rule: JSON, hasBuild: Bool, buildIgnores: [WatchPattern]) throws {
        try composeFields(
            rule, ["action", "path", "target", "initial_sync", "exec", "include", "ignore"], at: "watch rule")
        try validateTypes(
            rule, strings: ["action", "path", "target"], bools: ["initial_sync"], maps: ["exec"],
            stringArrays: ["include", "ignore"])
        guard let action = ComposeWatchAction(rawValue: rule["action"].string) else {
            throw unsupported("Compose watch action \(rule["action"].string)")
        }
        self.action = action
        path = try watchPath(rule["path"].string, field: "source")
        target = try rule["target"].optionalString.map { try watchPath($0, field: "target") }
        guard action.synchronizes == (target != nil) else {
            throw invalid("only Compose watch sync actions require a target")
        }
        guard action != .rebuild || hasBuild else { throw invalid("Compose watch rebuild requires a service build") }
        initialSync = rule["initial_sync"].bool
        guard !initialSync || action.synchronizes else {
            throw invalid("initial_sync requires a Compose watch sync action")
        }
        if action == .syncExec {
            exec = try ComposeWatchExec(rule["exec"])
        } else {
            // Docker Compose config emits a null command placeholder even on a plain sync or restart rule.
            guard rule["exec"] == .null || rule["exec"].object.allSatisfy({ $0.key == "command" && $0.value == .null })
            else {
                throw invalid("Compose watch exec options require the sync+exec action")
            }
            exec = nil
        }
        let root = path
        buildIgnoreCount = buildIgnores.count
        includes = try rule["include"].strings.compactMap { try WatchPattern($0, root: root) }
        ignores = try buildIgnores + rule["ignore"].strings.compactMap { try WatchPattern($0, root: root) }
    }

    /// The empty relative path denotes the watched file or directory itself.
    public func matches(relativePath: String, isDirectory: Bool = false) -> Bool {
        guard let absolute = candidate(relativePath), !isEditorArtifact(absolute) else { return false }
        // A single-file watch has no children. Match its basename against rule-local
        // patterns; build ignore patterns still see the actual build-context-relative path.
        let scoped: String
        if relativePath.isEmpty, !isDirectory, let name = path.split(separator: "/").last {
            scoped = path + "/" + name
        } else {
            scoped = absolute
        }
        if !includes.isEmpty, includes.last(where: { $0.matches(scoped) })?.negated != false { return false }
        let last =
            ignores[buildIgnoreCount...].last(where: { $0.matches(scoped) })
            ?? ignores[..<buildIgnoreCount].last(where: { $0.matches(absolute) })
        return last?.negated != false
    }

    /// A directory that doesn't match an include can still contain selected children.
    public func descends(into relativePath: String) -> Bool {
        guard let directory = candidate(relativePath), !isEditorArtifact(directory) else { return false }
        guard let index = ignores.lastIndex(where: { $0.matches(directory) }), !ignores[index].negated else {
            return true
        }
        return ignores.suffix(from: index + 1).contains { $0.negated && $0.mightMatchChild(of: directory) }
    }

    private func candidate(_ relative: String) -> String? {
        if relative.isEmpty { return path }
        guard !relative.contains("\0"),
            relative.split(separator: "/", omittingEmptySubsequences: false)
                .allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." })
        else { return nil }
        return path == "/" ? "/" + relative : path + "/" + relative
    }
}

private func watchPath(_ raw: String, field: String) throws -> String {
    guard raw.hasPrefix("/"), !raw.contains("\0"), !raw.split(separator: "/").contains("..") else {
        throw invalid("Compose watch \(field) must be an absolute path without parent traversal")
    }
    return FilePath(raw).lexicallyNormalized().string
}

private func buildWatchIgnores(_ build: JSON) throws -> [WatchPattern] {
    guard let context = build["context"].optionalString else { return [] }
    let root = URL(fileURLWithPath: context, isDirectory: true)
    let dockerfile = URL(fileURLWithPath: build["dockerfile"].optionalString ?? "Dockerfile", relativeTo: root)
        .standardizedFileURL
    for file in [dockerfile.appendingPathExtension("dockerignore"), root.appendingPathComponent(".dockerignore")] {
        do {
            var contents = try String(contentsOf: file, encoding: .utf8)
            if contents.first == "\u{feff}" { contents.removeFirst() }
            return try contents.split(whereSeparator: \.isNewline).filter { !$0.hasPrefix("#") }
                .compactMap { try WatchPattern(String($0), root: FilePath(context).lexicallyNormalized().string) }
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile { continue }
    }
    return []
}

private func isEditorArtifact(_ path: String) -> Bool {
    path.split(separator: "/").contains { name in
        name == ".git" || name == ".idea" || name == "4913" || name.hasPrefix(".#")
            || (name.hasPrefix("#") && name.hasSuffix("#")) || name.hasSuffix("~")
            || name.hasSuffix("___jb_old___") || name.hasSuffix("___jb_tmp___") || name.hasSuffix("-go-tmp-umask")
            || (name.hasPrefix(".")
                && [".swp", ".swo", ".swn", ".swx", ".kate-swp"].contains(where: { name.hasSuffix($0) }))
    }
}

/// A Docker ignore pattern matches a path or one of its ancestors. Compile once, at rule setup.
private struct WatchPattern: Sendable {
    let negated: Bool
    private let expression: NSRegularExpression
    private let literalPrefix: String

    init?(_ raw: String, root: String) throws {
        var pattern = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !pattern.isEmpty else { return nil }
        negated = pattern.first == "!"
        if negated { pattern = pattern.dropFirst().trimmingCharacters(in: .whitespacesAndNewlines) }
        guard !pattern.isEmpty, !pattern.contains("\0") else { throw invalid("invalid Compose watch pattern \(raw)") }
        pattern = FilePath(pattern).lexicallyNormalized().string.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !pattern.isEmpty, pattern != "." else { return nil }
        guard !pattern.split(separator: "/").contains("..") else {
            throw invalid("Compose watch pattern outside its root: \(raw)")
        }
        let prefix = root == "/" ? "/" : root + "/"
        literalPrefix = prefix + pattern.prefix { !"*?[\\".contains($0) }
        let chars = Array(pattern)
        var regex = "\\A" + NSRegularExpression.escapedPattern(for: prefix)
        var i = 0
        while i < chars.count {
            switch chars[i] {
            case "*" where i + 1 < chars.count && chars[i + 1] == "*":
                i += 1
                if i + 1 < chars.count && chars[i + 1] == "/" { i += 1 }
                regex += i == chars.count - 1 ? ".*" : "(?:.*/)?"
            case "*": regex += "[^/]*"
            case "?": regex += "[^/]"
            case "[":
                i += 1
                var characterClass = ""
                if i < chars.count && chars[i] == "^" {
                    characterClass = "^"
                    i += 1
                }
                let firstMember = i
                while i < chars.count && chars[i] != "]" {
                    if chars[i] == "\\" {
                        i += 1
                        guard i < chars.count else { throw invalid("incomplete Compose watch class escape \(raw)") }
                        if "\\[]^-&".contains(chars[i]) { characterClass += "\\" }
                    } else if "[&".contains(chars[i]) {
                        characterClass += "\\"
                    }
                    characterClass.append(chars[i])
                    i += 1
                }
                guard i < chars.count, i > firstMember else {
                    throw invalid("invalid Compose watch character class \(raw)")
                }
                regex += "(?!/)[" + characterClass + "]"
            case "\\":
                i += 1
                guard i < chars.count else { throw invalid("incomplete Compose watch pattern escape \(raw)") }
                regex += NSRegularExpression.escapedPattern(for: String(chars[i]))
            default: regex += NSRegularExpression.escapedPattern(for: String(chars[i]))
            }
            i += 1
        }
        do {
            expression = try NSRegularExpression(pattern: regex + "(?:/|\\z)", options: .dotMatchesLineSeparators)
        } catch { throw invalid("invalid Compose watch pattern \(raw)") }
    }

    func matches(_ path: String) -> Bool {
        expression.firstMatch(in: path, range: NSRange(path.startIndex..., in: path)) != nil
    }

    func mightMatchChild(of directory: String) -> Bool {
        directory.hasPrefix(literalPrefix) || literalPrefix.hasPrefix(directory == "/" ? "/" : directory + "/")
    }
}
