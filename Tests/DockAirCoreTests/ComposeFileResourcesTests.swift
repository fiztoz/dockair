import Foundation
import Testing

@testable import DockAirCore

@Test func composeFileGrantsTranslateOnlyAuthorizedSources() throws {
    var project: JSON = [
        "name": "demo", "configs": ["tuning": ["name": "demo_tuning", "file": "/host/config"]],
        "secrets": ["token": ["name": "other-name", "file": "/host/secret"]],
        "services": [
            "app": [
                "image": "alpine", "network_mode": "none", "configs": [["source": "tuning"]],
                "secrets": [["source": "token", "target": "db", "mode": "0444"]],
            ],
            "peer": ["image": "alpine", "network_mode": "none"],
        ],
    ]
    let model = try ComposeProject(config: project.data())
    let app = try #require(model.services.first { $0.name == "app" })
    #expect(model.hasLocalFileModes)
    #expect(
        app.config["HostConfig"]["Mounts"].array == [
            [
                "Type": "bind", "Target": "/run/secrets/db", "Source": "/host/secret", "ReadOnly": true,
                "BindOptions": ["CreateMountpoint": false],
            ],
            [
                "Type": "bind", "Target": "/tuning", "Source": "/host/config", "ReadOnly": true,
                "BindOptions": ["CreateMountpoint": false],
            ],
        ])
    #expect(model.services.first { $0.name == "peer" }?.config["HostConfig"]["Mounts"] == .null)
    let original = project
    for definition: JSON in [
        ["external": true], ["content": "literal"], ["environment": "TOKEN"], ["file": "relative"],
    ] {
        project = original
        project["secrets"]["token"] = definition
        #expect(throws: APIError.self) { try ComposeProject(config: project.data()) }
    }
    for grant: JSON in [
        ["source": "undeclared"], ["source": "token", "uid": "1000"], ["source": "token", "gid": "1000"],
        ["source": "token", "mode": "1777"], ["source": "token", "target": "/tuning"],
    ] {
        project = original
        project["services"]["app"]["secrets"] = .array([grant])
        #expect(throws: APIError.self) { try ComposeProject(config: project.data()) }
    }
}

@Test func composeFileGrantsCheckSourceTypeAndReadPermissions() throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: root) }
    let file = URL(fileURLWithPath: root + "/token")
    func grant(_ mode: UInt16?) -> ComposeFileGrant {
        ComposeFileGrant(source: file.path, target: "/run/secrets/token", mode: mode)
    }
    #expect(throws: APIError.self) { try grant(nil).fileIdentity() }
    #expect(throws: APIError.self) { try ComposeFileGrant(source: root, target: "/settings", mode: nil).fileIdentity() }
    try Data("a".utf8).write(to: file)
    try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
    _ = try grant(nil).fileIdentity()
    #expect(throws: APIError.self) { try grant(0o440).fileIdentity() }
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    for requested: UInt16? in [nil, 0o400, 0o440, 0o004] {
        do {
            _ = try grant(requested).fileIdentity()
            Issue.record("Accepted a per-user read restriction on a local file grant")
        } catch let error as APIError {
            #expect(error.status == 501)
            #expect(error.message.contains("mode: 0444") && error.message.contains("every process in this service"))
        }
    }
    let original = try grant(0o444).fileIdentity()
    let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
    #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
    let edit = try FileHandle(forWritingTo: file)
    try edit.write(contentsOf: Data("b".utf8))
    try edit.close()
    #expect(try grant(0o444).fileIdentity() == original)
    try Data("c".utf8).write(to: file, options: .atomic)
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    #expect(try grant(0o444).fileIdentity() != original)

    // Read-only bind semantics cannot grant execute on a nonexecutable file, or
    // make a host executable nonexecutable or executable by only certain guest UIDs.
    #expect(throws: APIError.self) { try grant(0o555).fileIdentity() }
    try FileManager.default.setAttributes([.posixPermissions: 0o744], ofItemAtPath: file.path)
    #expect(throws: APIError.self) { try grant(nil).fileIdentity() }
    #expect(throws: APIError.self) { try grant(0o544).fileIdentity() }
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
    _ = try grant(0o555).fileIdentity()
    #expect(throws: APIError.self) { try grant(0o444).fileIdentity() }
}
