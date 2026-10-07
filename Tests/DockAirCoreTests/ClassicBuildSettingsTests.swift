import Testing

@testable import DockAirCore

@Test func classicBuildPreservesSharedBuilderSettings() throws {
    let builder: JSON = [
        "configuration": [
            "resources": ["cpus": 4, "memoryInBytes": 4_294_967_296],
            "initProcess": ["environment": ["PATH=/bin", "BUILDKIT_COLORS=run=green"]],
            "ssh": true,
        ]
    ]
    let settings = try classicBuildSettings(
        builder: builder,
        environment: ["NO_COLOR": "1", "BUILDKIT_COLORS": "run=red", "SSH_AUTH_SOCK": "/tmp/agent", "PATH": "/usr/bin"])
    #expect(settings.arguments == ["--cpus", "4", "--memory", "4294967296", "--ssh", "default"])
    #expect(settings.environment["NO_COLOR"] == nil)
    #expect(settings.environment["BUILDKIT_COLORS"] == "run=green")
    #expect(settings.environment["PATH"] == "/usr/bin")
    #expect(throws: APIError.self) { try classicBuildSettings(builder: builder, environment: [:]) }

    var noSSH = builder
    noSSH["configuration"]["ssh"] = false
    noSSH["configuration"]["initProcess"]["environment"] = ["NO_COLOR=true"]
    let colored = try classicBuildSettings(builder: noSSH, environment: ["BUILDKIT_COLORS": "run=red"])
    #expect(colored.environment == ["NO_COLOR": "true"])
    #expect(!colored.arguments.contains("--ssh"))
}
