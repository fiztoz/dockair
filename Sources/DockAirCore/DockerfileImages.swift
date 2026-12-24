import ContainerizationOCI
import Foundation

/// An image that a classic build needs from the host.
struct BuildImage: Hashable {
    let name: String
    let platform: String
    /// Only `RUN --mount=from=` names it. The host supplies the digest and the configuration, and BuildKit
    /// fetches the layers in the guest without a login. So pulling the image first refreshes it, but cannot
    /// make a private one work.
    var mounted = false
}

/// Apple's CLI refuses a Dockerfile of this size (container 1.8.0 BuildOptions+LinuxBuild.swift:219).
let maxDockerfileBytes = 16 << 10

/// What reading one Dockerfile may cost. BuildKit has no such limit, but a Dockerfile can come from anyone,
/// and this one is read in the gateway.
final class DockerfileBudget {
    /// A step looks at one character of a value or a pattern. A real file takes a few thousand.
    private var steps = 4_000_000

    func spend(_ count: Int) throws {
        steps -= count
        guard steps >= 0 else { throw invalid("the patterns in the Dockerfile take too long to match") }
    }
}

private struct DockerfileStage {
    let name: String
    let base: String
    let platform: String?
    var copied: [String] = []
    var mounted: [String] = []
}

/// The images Apple's builder asks the host for: the base of every stage and every image of `COPY --from`,
/// whatever the target (container-builder-shim 0.13.3 pkg/build/frontend.go, `resolveStates` and
/// `preseedCopyFromSources`), and the images of `RUN --mount=from=` in the stages that the target needs.
///
/// Reading follows BuildKit 0.34.1 (frontend/dockerfile: parser, instructions and shell), so text in
/// a heredoc or a continued command is never taken for an instruction. This is not a validator: the
/// builder reports the errors in a Dockerfile.
func dockerfileImages(
    _ dockerfile: String, arguments: [String: String], platform: String, target: String
) throws -> [BuildImage] {
    let platform = builderPlatform(platform)
    let file = dockerfileInstructions(dockerfile)
    let budget = DockerfileBudget()
    var declared = arguments
    var stages: [DockerfileStage] = []
    for instruction in file.instructions {
        var words = DockerfileWords(instruction.arguments, escape: file.escape)
        switch instruction.name {
        case "arg" where stages.isEmpty:
            // buildopts.go expands a default from the arguments before it, always with `\` as the
            // escape character, and keeps the first default of a repeated name.
            while let word = words.next(raw: true) {
                let pair = word.unicodeScalars.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                    .map(String.init)
                guard declared[pair[0]] == nil else { continue }
                declared[pair[0]] = try expandDockerfileWord(
                    pair.count == 2 ? pair[1] : "", declared, escape: "\\", budget: budget)
            }
        case "from":
            let platform = words.flags()["platform"]?.last
            let fields = words.rest.split(whereSeparator: isBlank).map(String.init)
            guard let base = fields.first else { continue }
            let name = fields.count == 3 ? fields[2].lowercased() : ""
            stages.append(DockerfileStage(name: name, base: base, platform: platform))
        case "copy" where !stages.isEmpty:
            if let from = words.flags()["from"]?.last { stages[stages.count - 1].copied.append(from) }
        case "run" where !stages.isEmpty:
            for mount in words.flags()["mount"] ?? [] {
                let from = mount.split(separator: ",").last { $0.lowercased().hasPrefix("from=") }
                if let from { stages[stages.count - 1].mounted.append(String(from.dropFirst("from=".count))) }
            }
        default: continue
        }
    }
    let values = platformArguments(platform: platform, target: target).merging(declared) { _, new in new }
    var images: [BuildImage] = []
    var seen: Set<BuildImage> = []
    func add(_ name: String, _ platform: String, mounted: Bool = false) {
        guard !["", "scratch", "context"].contains(name.lowercased()),
            seen.insert(BuildImage(name: name, platform: platform)).inserted
        else { return }
        images.append(BuildImage(name: name, platform: platform, mounted: mounted))
    }
    var indices: [String: Int] = [:]
    var bases: [Int?] = []
    for (index, stage) in stages.enumerated() {
        func expanded(_ word: String) throws -> String {
            let text = try expandDockerfileWord(word, values, escape: file.escape, budget: budget)
            guard isASCII(text) else { throw invalid("an image or platform in the Dockerfile is not ASCII text") }
            return text
        }
        let base = try expanded(stage.base)
        let own = try stage.platform.map(expanded) ?? ""
        // Only an earlier stage can be a base. Otherwise the name is an image, as in `FROM node AS node`.
        bases.append(indices[base.lowercased()])
        if bases[index] == nil { add(base, own.isEmpty ? platform : builderPlatform(own)) }
        if !stage.name.isEmpty { indices[stage.name] = index }
    }
    func isImage(_ name: String) -> Bool {
        isASCII(name) && Int(name) == nil && indices[name.lowercased()] == nil
    }
    for stage in stages {
        for name in stage.copied where isImage(name) { add(name, platform) }
    }
    // BuildKit asks for a mounted image itself, if it needs the stage (dockerfile2llb/convert.go `allReachableStages`).
    var needed: Set<Int> = []
    var pending = [target.isEmpty ? stages.count - 1 : indices[target.lowercased()] ?? -1]
    while let index = pending.popLast() {
        guard stages.indices.contains(index), needed.insert(index).inserted else { continue }
        if let base = bases[index] { pending.append(base) }
        pending += stages[index].copied.compactMap { indices[$0.lowercased()] ?? Int($0) }
        pending += stages[index].mounted.compactMap { indices[$0.lowercased()] }
    }
    for index in needed.sorted() {
        for name in stages[index].mounted where isImage(name) { add(name, platform, mounted: true) }
    }
    return images
}

/// BuildKit refuses other text as the name of an image, a stage or a platform. Swift compares text by its
/// normal form, which can take a long time for many combining characters.
private func isASCII(_ text: String) -> Bool { text.utf8.allSatisfy { $0 < 0x80 } }

/// A platform as the builder reads it (containerd `platforms.Parse`) and names it to the host (Apple's
/// `Platform.description`): `amd64` means `linux/amd64`, `x86_64` is `amd64`, and `arm64/v8` is `arm64`.
private func builderPlatform(_ text: String) -> String {
    let text = text.lowercased()
    let full = text.contains("/") ? text : text == "linux" ? "linux/arm64" : "linux/" + text
    return (try? Platform(from: full))?.description ?? text
}

/// frontend.go `globalArgs`. The builder guest is always linux/arm64/v8.
private func platformArguments(platform: String, target: String) -> [String: String] {
    let parts = platform.split(separator: "/").map(String.init) + ["", "", ""]
    return [
        "BUILDPLATFORM": "linux/arm64/v8", "BUILDOS": "linux", "BUILDOSVERSION": "", "BUILDARCH": "arm64",
        "BUILDVARIANT": "v8", "TARGETPLATFORM": platform, "TARGETOS": parts[0], "TARGETOSVERSION": "",
        "TARGETARCH": parts[1], "TARGETVARIANT": parts[2], "TARGETSTAGE": target.isEmpty ? "default" : target,
    ]
}

private struct DockerfileInstruction {
    let name: String
    let arguments: String
}

/// parser.go `Parse`: joins continued lines, and drops comments, blank lines and heredoc bodies.
private func dockerfileInstructions(_ text: String) -> (
    escape: Unicode.Scalar, instructions: [DockerfileInstruction]
) {
    // Scalars, because "\r\n" is a single `Character`.
    var lines = text.unicodeScalars.split(separator: "\n", omittingEmptySubsequences: false).map {
        line -> String in
        var line = String(line)
        while line.unicodeScalars.last == "\r" { line.unicodeScalars.removeLast() }
        return line
    }[...]
    if let first = lines.first, first.unicodeScalars.first == "\u{FEFF}" {
        lines[0] = String(first.unicodeScalars.dropFirst())
    }
    var escape: Unicode.Scalar = "\\"
    var directives = true
    var instructions: [DockerfileInstruction] = []
    func isComment(_ line: String) -> Bool { line.unicodeScalars.first { !$0.properties.isWhitespace } == "#" }
    // The escape character continues a line when it is the last one, unless another precedes it.
    func continued(_ line: String) -> String? {
        var scalars = line.unicodeScalars[...]
        while scalars.last == " " || scalars.last == "\t" { scalars.removeLast() }
        guard scalars.popLast() == escape, scalars.last != escape else { return nil }
        return String(scalars)
    }
    while let line = lines.popFirst().map({ String($0.unicodeScalars.drop(while: \.properties.isWhitespace)) }) {
        if directives {
            // Directives come before everything else, including other comments (directives.go).
            let directive = dockerfileDirective(line)
            directives = directive != nil
            if let directive, directive == ("escape", "`") { escape = "`" }
        }
        if line.isEmpty || isComment(line) { continue }
        var command = line
        if var start = continued(line) {
            while let next = lines.popFirst() {
                if isComment(next) || next.unicodeScalars.allSatisfy(\.properties.isWhitespace) { continue }
                guard let more = continued(next) else {
                    start += next
                    break
                }
                start += more
            }
            command = start
        }
        // `splitCommand`: trims all white space, but splits only at these characters.
        let parts = trimmed(command).split(maxSplits: 1, whereSeparator: isBlank).map(String.init)
        guard let name = parts.first?.lowercased() else { continue }
        let instruction = DockerfileInstruction(name: name, arguments: parts.count == 2 ? parts[1] : "")
        instructions.append(instruction)
        guard ["run", "copy", "add", "onbuild"].contains(name) else { continue }
        for heredoc in heredocs(instruction.arguments) {
            // BuildKit refuses a file whose heredoc never ends, so in a valid one this was no heredoc.
            // This compares bytes, like Go. A comparison of strings can take quadratic time.
            let terminator = heredoc.terminator.utf8
            guard
                let end = lines.firstIndex(where: {
                    $0.utf8.drop { heredoc.trimsTabs && $0 == UInt8(ascii: "\t") }.elementsEqual(terminator)
                })
            else { break }
            lines = lines[(end + 1)...]
        }
    }
    return (escape, instructions)
}

private func trimmed(_ text: String) -> Substring.UnicodeScalarView {
    var scalars = text.unicodeScalars.drop(while: \.properties.isWhitespace)
    while scalars.last?.properties.isWhitespace == true { scalars.removeLast() }
    return scalars
}

/// `reWhitespace`. A no-break space, for example, is part of a word.
private func isBlank(_ scalar: Unicode.Scalar) -> Bool { "\t\u{B}\u{C}\r ".unicodeScalars.contains(scalar) }

/// directives.go `ParseLine`: `# name=value`.
private func dockerfileDirective(_ line: String) -> (name: String, value: String)? {
    guard line.hasPrefix("#"), let equals = line.firstIndex(of: "=") else { return nil }
    let name = line[..<equals].dropFirst().trimmingCharacters(in: .whitespaces).lowercased()
    let value = line[equals...].dropFirst().trimmingCharacters(in: .whitespaces)
    return ["syntax", "check", "escape"].contains(name) && !value.isEmpty ? (name, value) : nil
}

/// parser.go `heredocsFromLine`: words such as `<<EOF`, `<<-"EOF"` and `3<< EOF`.
private func heredocs(_ arguments: String) -> [(terminator: String, trimsTabs: Bool)] {
    guard arguments.unicodeScalars.contains("<<".unicodeScalars) else { return [] }
    var words = DockerfileWords(arguments, escape: "\\")
    var found: [(terminator: String, trimsTabs: Bool)] = []
    while var word = words.next(raw: true) {
        while word.hasSuffix("<<"), let next = words.next(raw: true) { word += next }
        // `reHeredoc`: ^(\d*)<<(-?)\s*([^<]*)$
        let parts = word.unicodeScalars.split(separator: "<", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[1].isEmpty, parts[0].allSatisfy({ ("0"..."9").contains($0) }) else { continue }
        let trimsTabs = parts[2].first == "-"
        let name = String(parts[2].dropFirst(trimsTabs ? 1 : 0))
        guard let terminator = try? expandDockerfileWord(name, nil, escape: "\\"), !terminator.isEmpty
        else { continue }
        found.append((terminator, trimsTabs))
    }
    return found
}

/// Words as BuildKit's parser splits them (line_parsers.go `parseWords`, split_command.go
/// `extractBuilderFlags`): quotes group, and the escape character protects the next character
/// outside single quotes. A raw word keeps both for a later expansion.
private struct DockerfileWords {
    private(set) var rest: Substring.UnicodeScalarView
    private let escape: Unicode.Scalar
    init(_ text: String, escape: Unicode.Scalar) {
        rest = text.unicodeScalars[...]
        self.escape = escape
    }

    private mutating func skipSpaces() { rest = rest.drop { $0.properties.isWhitespace } }
    mutating func next(raw: Bool) -> String? {
        skipSpaces()
        guard !rest.isEmpty else { return nil }
        var word = String.UnicodeScalarView()
        var quote: Unicode.Scalar?
        while let scalar = rest.first, quote != nil || !scalar.properties.isWhitespace {
            rest.removeFirst()
            if scalar == quote || (quote == nil && (scalar == "'" || scalar == "\"")) {
                quote = quote == nil ? scalar : nil
                if raw { word.append(scalar) }
            } else if scalar == escape, !(raw && quote == "'") {
                guard let literal = rest.popFirst() else { break }
                if raw { word.append(scalar) }
                word.append(literal)
            } else {
                word.append(scalar)
            }
        }
        return String(word)
    }
    /// The leading `--name=value` words. `--mount` can repeat.
    mutating func flags() -> [String: [String]] {
        var flags: [String: [String]] = [:]
        skipSpaces()
        while rest.starts(with: "--".unicodeScalars), let word = next(raw: false), word != "--" {
            let pair = word.dropFirst(2).split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            flags[String(pair[0]), default: []].append(pair.count == 2 ? String(pair[1]) : "")
            skipSpaces()
        }
        return flags
    }
}

/// shell/lex.go `ProcessWord`: resolves quotes, escapes and `$name` or `${name...}` in one word. Without
/// `values` it reads the name of a heredoc, which keeps `$name` and `${name}` (`SkipUnsetEnv`).
func expandDockerfileWord(
    _ word: String, _ values: [String: String]?, escape: Unicode.Scalar, budget: DockerfileBudget = DockerfileBudget()
) throws -> String {
    var expansion = DockerfileExpansion(
        rest: word.unicodeScalars[...], values: values, escape: escape, budget: budget)
    return try expansion.text(until: nil)
}

/// Adds a value, a replacement or quoted text. `ARG B=$A$A` doubles a value on every line, so the length has a
/// limit before anything is copied.
private func append(_ value: String, to result: inout String) throws {
    guard result.utf8.count + value.utf8.count < maxDockerfileBytes else {
        throw invalid("a value in the Dockerfile is too long")
    }
    result += value
}

private struct DockerfileExpansion {
    var rest: Substring.UnicodeScalarView
    let values: [String: String]?
    let escape: Unicode.Scalar
    let budget: DockerfileBudget
    var depth = 0

    /// `processStopOn`. `pattern` keeps escapes for `DockerfilePattern`.
    mutating func text(until stop: Unicode.Scalar?, pattern: Bool = false) throws -> String {
        // Nested variables take stack space.
        depth += 1
        defer { depth -= 1 }
        guard depth <= 50 else { throw invalid("the variables in the Dockerfile are nested too deeply") }
        var result = ""
        while let scalar = rest.first {
            if scalar == "$" {
                try append(try variable(), to: &result)
                continue
            }
            rest.removeFirst()
            if scalar == stop { return result }
            switch scalar {
            case "'":
                guard let end = rest.firstIndex(of: "'") else { throw invalid("unfinished quote in the Dockerfile") }
                for literal in rest[..<end] {
                    if pattern, literal == escape { result.unicodeScalars.append(escape) }
                    result.unicodeScalars.append(literal)
                }
                rest = rest[end...].dropFirst()
            case "\"":
                try append(try doubleQuoted(pattern: pattern), to: &result)
            case escape:
                if pattern { result.unicodeScalars.append(escape) }
                if let literal = rest.popFirst() { result.unicodeScalars.append(literal) }
            default:
                result.unicodeScalars.append(scalar)
            }
        }
        guard stop == nil else { throw invalid("unfinished variable in the Dockerfile") }
        return result
    }

    /// `processDoubleQuote`: the escape character protects only `"`, `$` and itself.
    private mutating func doubleQuoted(pattern: Bool) throws -> String {
        var result = ""
        while let scalar = rest.first {
            if scalar == "$" {
                try append(try variable(), to: &result)
                continue
            }
            rest.removeFirst()
            if scalar == "\"" { return result }
            var literal = scalar
            if scalar == escape {
                guard let next = rest.first else { break }
                let escapes = next == "\"" || next == "$" || next == escape
                if pattern { result.unicodeScalars.append(escape) }
                if escapes {
                    literal = next
                    rest.removeFirst()
                }
            }
            result.unicodeScalars.append(literal)
        }
        throw invalid("unfinished quote in the Dockerfile")
    }

    /// `processDollar`.
    private mutating func variable() throws -> String {
        rest.removeFirst()
        guard rest.first == "{" else {
            let name = variableName()
            return name.isEmpty ? "$" : values.map { $0[name] ?? "" } ?? "$" + name
        }
        rest.removeFirst()
        guard let first = rest.first, !"{}:".unicodeScalars.contains(first) else {
            throw invalid("bad variable in the Dockerfile")
        }
        let name = variableName()
        var value = values?[name]
        var modifier = rest.popFirst()
        if modifier == "}" { return values == nil ? "${" + name + "}" : value ?? "" }
        let colon = modifier == ":"
        if colon {
            modifier = rest.popFirst()
            if value == "" { value = nil }
        }
        guard let modifier, (colon ? "-+?" : "-+?#%/").unicodeScalars.contains(modifier) else {
            throw invalid("unsupported variable modifier in the Dockerfile")
        }
        // BuildKit loses the start of a word that has a modifier in it, `<<` included (`wordsBuffer`).
        if values == nil { throw invalid("a heredoc name in the Dockerfile has a variable modifier") }
        let all = modifier == "/" && rest.first == "/"
        if all { rest.removeFirst() }
        let matches = "#%/".unicodeScalars.contains(modifier)
        let word = try text(until: modifier == "/" ? "/" : "}", pattern: matches)
        let replacement = modifier == "/" ? try text(until: "}", pattern: true) : ""
        switch modifier {
        case "-": return value ?? word
        case "+": return value == nil ? "" : word
        case "?":
            guard let value else { throw invalid("\(name): \(word.isEmpty ? "is not set" : word)") }
            return value
        case "/":
            return try DockerfilePattern(word.unicodeScalars[...], budget).replacing(
                value ?? "", with: replacement, all: all)
        default:
            let longest = word.unicodeScalars.first == modifier
            return try DockerfilePattern(word.unicodeScalars.dropFirst(longest ? 1 : 0), budget).trimming(
                value ?? "", fromEnd: modifier == "%", longest: longest)
        }
    }

    /// `processName`: a number, one special parameter, or letters, digits and underscores of any script.
    private mutating func variableName() -> String {
        func isDigit(_ scalar: Unicode.Scalar) -> Bool { scalar.properties.generalCategory == .decimalNumber }
        func isLetter(_ scalar: Unicode.Scalar) -> Bool {
            switch scalar.properties.generalCategory {
            case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter: true
            default: false
            }
        }
        guard let first = rest.first else { return "" }
        if "@*#?-$!".unicodeScalars.contains(first) { return String(rest.removeFirst()) }
        let name = rest.prefix { isDigit($0) || !isDigit(first) && ($0 == "_" || isLetter($0)) }
        rest = rest[name.endIndex...]
        return String(name)
    }
}

/// A pattern as in `${name#pattern}`: `*` is any text in a line and `?` any character of it
/// (shell/lex.go `convertShellPatternToRegex`).
///
/// Go matches a regular expression in linear time, but Foundation can take exponential time. This
/// follows all possible ends of a match together instead.
private struct DockerfilePattern {
    private enum Element {
        case text, character
        case literal(Unicode.Scalar)
    }
    private var elements: [Element] = []
    private let budget: DockerfileBudget

    init(_ pattern: Substring.UnicodeScalarView, _ budget: DockerfileBudget) throws {
        self.budget = budget
        var rest = pattern
        while let scalar = rest.popFirst() {
            try budget.spend(1)
            switch scalar {
            case "*": elements.append(.text)
            case "?": elements.append(.character)
            case "\\":
                guard let next = rest.popFirst(), "}/*?\\".unicodeScalars.contains(next) else {
                    throw invalid("invalid escape in a pattern in the Dockerfile")
                }
                elements.append(.literal(next))
            default: elements.append(.literal(scalar))
            }
        }
    }

    private func scalars(_ value: String) throws -> [Unicode.Scalar] {
        let scalars = Array(value.unicodeScalars)
        try budget.spend(scalars.count)
        return scalars
    }

    /// Where a match at the start of `text` can end, shortest first.
    private func ends(in text: ArraySlice<Unicode.Scalar>) throws -> [Int] {
        try budget.spend(1)
        var ends = [text.startIndex]
        for element in elements where !ends.isEmpty {
            try budget.spend(ends.count)
            switch element {
            case .text:
                var reached: [Int] = []
                for end in ends where end > reached.last ?? -1 {
                    let line = end...(text[end...].firstIndex(of: "\n") ?? text.endIndex)
                    try budget.spend(line.count)
                    reached += line
                }
                ends = reached
            case .character:
                ends = ends.filter { $0 < text.endIndex && text[$0] != "\n" }.map { $0 + 1 }
            case .literal(let scalar):
                ends = ends.filter { $0 < text.endIndex && text[$0] == scalar }.map { $0 + 1 }
            }
        }
        return ends
    }

    /// `trimPrefix`, and `trimSuffix`, which reads both backwards.
    func trimming(_ value: String, fromEnd: Bool, longest: Bool) throws -> String {
        var pattern = self
        var text = try scalars(value)
        if fromEnd {
            pattern.elements.reverse()
            text.reverse()
        }
        let ends = try pattern.ends(in: text[...])
        guard let end = longest ? ends.last : ends.first else { return value }
        let kept = Array(text[end...])
        return String(String.UnicodeScalarView(fromEnd ? kept.reversed() : kept))
    }

    /// The first longest match, or `all` of them as Go's `ReplaceAllString` finds them.
    func replacing(_ value: String, with replacement: String, all: Bool) throws -> String {
        let text = try scalars(value)
        var result = ""
        var copied = 0
        var start = 0
        while start <= text.count {
            guard let end = try ends(in: text[start...]).last else {
                start += 1
                continue
            }
            // Go skips an empty match right after another match.
            if start == 0 || end > copied {
                result.unicodeScalars += text[copied..<start]
                try append(replacement, to: &result)
            }
            copied = end
            guard all else { break }
            start = max(end, start + 1)
        }
        result.unicodeScalars += text[copied...]
        return result
    }
}
