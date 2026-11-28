import Foundation
import Testing

@testable import DockAirCore

private func watchModel(_ rules: [JSON], build: JSON = .null, loadIgnores: Bool = false) throws -> [ComposeWatchRule] {
    var service: JSON = ["image": "busybox:latest", "network_mode": "none", "develop": ["watch": .array(rules)]]
    if build != .null { service["build"] = build }
    let config: JSON = ["name": "watch-rules", "services": ["app": service]]
    return try ComposeProject(config: config.data(), loadWatchIgnores: loadIgnores).services[0].watch
}

@Test(.enabled(if: (try? executablePath("docker-compose")) != nil))
func composeWatchRuleReadsInstalledComposeNormalization() async throws {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
    let file = root.appendingPathComponent("examples/compose-watch/compose.yaml")
    let compose = ProcessRunner(
        binary: try executablePath("docker-compose"), environment: ProcessInfo.processInfo.environment)
    let actual = try await compose.checked(["-f", file.path, "-p", "model-watch", "config", "--format", "json"])
    let project = try ComposeProject(config: actual, loadWatchIgnores: true)
    let rules = try #require(project.services.first(where: { $0.name == "app" })).watch
    #expect(rules.map(\.action) == [.sync, .syncRestart, .restart, .syncExec])
    #expect(rules.map(\.initialSync) == [true, true, false, false])
    #expect(rules[0].path == file.deletingLastPathComponent().appendingPathComponent("watch/content").path)
    #expect(rules[0].target == "/tmp/app")
    #expect(!rules[0].matches(relativePath: "sample.ignored"))
    #expect(rules[0].matches(relativePath: "nested/sample.ignored"))
    #expect(rules[0].matches(relativePath: ""))
}

@Test func composeWatchRuleParsesActionsAndRejectsInapplicableFields() throws {
    let exec: JSON = [
        "action": "sync+exec", "path": "/project/src", "target": "/app",
        "exec": [
            "command": ["sh", "-c", "echo ready"], "user": "1000", "working_dir": "/app",
            "environment": ["B": "", "A": "a=b", "INHERITED": nil],
        ],
    ]
    let restart: JSON = ["action": "restart", "path": "/project/src", "exec": ["command": nil]]
    let rebuild: JSON = ["action": "rebuild", "path": "/project/src"]
    let rules = try watchModel([exec, restart, rebuild], build: ["context": "/project"])
    #expect(rules.map(\.action) == [.syncExec, .restart, .rebuild])
    #expect(rules[0].exec?.command == ["sh", "-c", "echo ready"])
    #expect(rules[0].exec?.environment == ["A=a=b", "B=", "INHERITED"])
    #expect(rules[0].exec?.workingDirectory == "/app")
    #expect(rules[0].exec?.user == "1000")
    #expect(rules[1].target == nil && rules[1].exec == nil)
    #expect(throws: APIError.self) { try watchModel([rebuild]) }
    for invalid: JSON in [
        ["action": "x", "path": "/src"], ["action": "sync", "path": "/src"],
        ["action": "sync", "path": "src", "target": "/app"],
        ["action": "sync", "path": "/src", "target": "/app/../../etc"],
        ["action": "restart", "path": "/src", "initial_sync": true],
        ["action": "restart", "path": "/src", "target": "/app"],
        ["action": "restart", "path": "/src", "exec": ["user": "root"]],
        ["action": "sync+exec", "path": "/src", "target": "/app", "exec": ["command": nil]],
        ["action": "sync+exec", "path": "/src", "target": "/app", "exec": ["command": ["id"], "privileged": true]],
        ["action": "watch", "path": "/src", "surprise": true],
        ["action": "restart", "path": "/src", "ignore": ["!"]],
        ["action": "restart", "path": "/src", "ignore": ["[bad"]],
    ] {
        #expect(throws: APIError.self) { try watchModel([invalid]) }
    }
}

@Test func composeWatchRuleRespectsScopedIgnoresIncludesAndDirectoryNegations() throws {
    let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let src = dir.appendingPathComponent("src")
    let build: JSON = ["context": .string(dir.path), "dockerfile": "Dockerfile.dev"]
    try Data("src/fallback/**\n".utf8).write(to: dir.appendingPathComponent(".dockerignore"))
    let specific = dir.appendingPathComponent("Dockerfile.dev.dockerignore")
    try Data("\u{feff}# header\r\nsrc/vendor\r\nsrc/cache\r\n!src/cache/keep[0-9].js\r\n".utf8).write(to: specific)
    let definition: JSON = [
        "action": "sync", "path": .string(src.path), "target": "/app",
        "include": ["**/*.js", "!**/old?/*"], "ignore": ["local", "cache/keep4.js", "**/tmp", "literal\\*.js"],
    ]
    var rule = try watchModel([definition], build: build, loadIgnores: true)[0]
    #expect(rule.matches(relativePath: "main.js"))
    #expect(rule.matches(relativePath: "a/b/main.js"))
    #expect(!rule.matches(relativePath: "main.ts"))
    #expect(!rule.matches(relativePath: "a/old2/hidden.js"))
    #expect(!rule.matches(relativePath: ""))  // Directories can be traversed without selecting them for delivery.
    #expect(rule.descends(into: ""))
    #expect(!rule.descends(into: "vendor"))
    #expect(!rule.matches(relativePath: "vendor/deeper/hidden.js"))
    #expect(rule.descends(into: "cache"))
    #expect(rule.matches(relativePath: "cache/keep2.js"))
    #expect(!rule.matches(relativePath: "cache/keep4.js"))
    #expect(!rule.descends(into: "local"))
    #expect(!rule.matches(relativePath: "a/tmp/ignored.js"))
    #expect(!rule.matches(relativePath: "literal*.js"))
    #expect(rule.matches(relativePath: "literal-wild.js"))
    #expect(rule.matches(relativePath: "fallback/ok.js"))  // Dockerfile-specific ignore file takes precedence.
    for name in ["a/.git", ".idea", "a/.#lock", "a/.file.swp", "#lock#", "note~", "x___jb_tmp___"] {
        #expect(!rule.descends(into: name))
    }
    for invalid in ["../outside.js", "a/../file.js", "/abs.js", "a//b.js", "a/./b.js"] {
        #expect(!rule.matches(relativePath: invalid))
    }
    try FileManager.default.removeItem(at: specific)
    rule = try watchModel([definition], build: build, loadIgnores: true)[0]
    #expect(!rule.matches(relativePath: "fallback/nested/changed.js"))
    #expect(rule.matches(relativePath: "vendor/kept.js"))
    let watchedFile = src.appendingPathComponent("fallback/data.js")
    let fileRule: JSON = ["action": "sync", "path": .string(watchedFile.path), "target": "/app/data.js"]
    let fileWithIgnores = try watchModel([fileRule], build: build, loadIgnores: true)[0]
    #expect(!fileWithIgnores.matches(relativePath: ""))
    let fileWithoutIgnores = try watchModel([fileRule])[0]
    #expect(fileWithoutIgnores.matches(relativePath: ""))
    var filePatterns = fileRule
    filePatterns["include"] = ["*.js"]
    let includedFile = try watchModel([filePatterns])[0]
    #expect(includedFile.matches(relativePath: ""))
    #expect(!includedFile.matches(relativePath: "", isDirectory: true))
    filePatterns["ignore"] = ["data.js"]
    let ignoredFile = try watchModel([filePatterns])[0]
    #expect(!ignoredFile.matches(relativePath: ""))
}
