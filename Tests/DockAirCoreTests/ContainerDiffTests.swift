import Foundation
import Testing

@testable import DockAirCore

private func diffRecord() -> ContainerRecord {
    ContainerRecord(
        id: "diff-owner", name: "diff", runtimeName: "diff", created: nowString(), config: [:], platform: "linux/arm64",
        mounts: [])
}

private func diffNative(_ state: String = "stopped") -> JSON {
    ["configuration": ["labels": ["io.dockair.id": "diff-owner"]], "status": ["state": .string(state)]]
}

@Test func containerDiffValidatesKindsPathsAndBytewiseUnicodeIdentity() throws {
    let changes: [JSON] = [
        ["Path": "/z", "Kind": 2], ["Path": "/e\u{0301}", "Kind": 1],
        ["Path": "/é", "Kind": 0], ["Path": "/a/line\nwith spaces", "Kind": 1],
    ]
    let result = try validatedContainerChanges(changes, excluding: [])
    #expect(result.array.count == 4)
    #expect(
        result.array.map { Data($0["Path"].string.utf8) }
            == changes.map { Data($0["Path"].string.utf8) }.sorted { $0.lexicographicallyPrecedes($1) })
    #expect(try validatedContainerChanges([], excluding: []) == [])
    for path in [
        "relative", "/", "/../outside", "/a/./b", "/a//b", "/a/", "/a\0b", "/" + String(repeating: "a", count: 4096),
    ] {
        #expect(throws: APIError.self) {
            try validatedContainerChanges([["Path": .string(path), "Kind": 1]], excluding: [])
        }
    }
    let invalidKinds: [JSON] = [-1, 3, true, "1", .number(1.5), .null]
    for kind in invalidKinds {
        #expect(throws: APIError.self) { try validatedContainerChanges([["Path": "/a", "Kind": kind]], excluding: []) }
    }
    let invalidChanges: [[JSON]] = [
        [["Path": "/a", "Kind": 1], ["Path": "/a", "Kind": 2]],
        [["Path": "/dev/hidden", "Kind": 1]], [["Path": "/dev", "Kind": 0]],
        [["Path": "/a"]], [["Path": "/a", "Kind": 1, "extra": true]], ["not an object"],
    ]
    for changes in invalidChanges {
        #expect(throws: APIError.self) { try validatedContainerChanges(changes, excluding: ["/dev"]) }
    }
    #expect(try validatedContainerChanges([["Path": "/device", "Kind": 1]], excluding: ["/dev"]).array.count == 1)
}

@Test func containerDiffBoundsRowsAndEncodedResponseBytes() throws {
    let row: JSON = ["Path": "/a", "Kind": 1]
    #expect(throws: APIError.self) {
        try validatedContainerChanges(Array(repeating: row, count: 100001), excluding: [])
    }
    let large: [JSON] = (0..<2200).map {
        ["Path": .string("/\($0)-" + String(repeating: "x", count: 4000)), "Kind": 1]
    }
    #expect(throws: APIError.self) { try validatedContainerChanges(large, excluding: []) }
}

@Test func containerDiffExcludesMountTargetsWithoutUnicodeFoldingOrHostSources() throws {
    var record = diffRecord()
    record.mounts = [
        .init(type: "bind", name: "", source: "/private/host-data", destination: "/data/", rw: true, anonymous: false)
    ]
    record.config = ["HostConfig": ["Tmpfs": ["/temporary": "size=1m"]]]
    var native = diffNative()
    native["configuration"]["mounts"] = [
        ["destination": "/extra//mount/"], ["destination": "/é"], ["destination": "/e\u{0301}"],
    ]
    let ignored = try containerDiffExclusions(record, native: native)
    #expect(ignored.contains("/data") && ignored.contains("/temporary") && ignored.contains("/extra/mount"))
    #expect(!ignored.contains("/private/host-data"))
    #expect(ignored.map { Data($0.utf8) }.contains(Data("/é".utf8)))
    #expect(ignored.map { Data($0.utf8) }.contains(Data("/e\u{0301}".utf8)))
    #expect(ignored.count == 11)
    #expect(!diffPathIsExcluded("/é/child", excluding: ["/e\u{0301}"]))
    for destination in ["/", "relative", "/a/../b", "/a/./b", "/a\0b"] {
        native["configuration"]["mounts"] = [["destination": .string(destination)]]
        #expect(throws: APIError.self) { try containerDiffExclusions(record, native: native) }
    }
}

@Test func containerDiffRequiresStableOwnershipRunAndConfigurationButAllowsStoppedTargets() throws {
    var record = diffRecord()
    try validateContainerDiffTarget(record, native: diffNative())
    try validateContainerDiffTarget(record, native: diffNative("running"))
    #expect(throws: APIError.self) { try validateContainerDiffTarget(record, native: diffNative("starting")) }
    var replaced = diffNative()
    replaced["configuration"]["labels"]["io.dockair.id"] = "other"
    #expect(throws: APIError.self) { try validateContainerDiffTarget(record, native: replaced) }
    var before = diffNative("running")
    before["status"]["startedDate"] = "first-run"
    var current = before
    current["status"]["startedDate"] = "second-run"
    #expect(throws: APIError.self) { try validateContainerDiffTarget(record, native: current, before: before) }
    current = before
    current["configuration"]["image"] = "new-image"
    #expect(throws: APIError.self) { try validateContainerDiffTarget(record, native: current, before: before) }
    record.restartPending = true
    #expect(throws: APIError.self) { try validateContainerDiffTarget(record, native: before) }
}

@Test func containerDiffGatewaySupportsVersionedStoppedRequestsAndRejectsBadInputsBeforeWork() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = FixtureRuntime()
    let store = try Store(directory: directory)
    let gateway = Gateway(store: store, runtime: runtime)
    #expect(
        await gateway.handle(try Request(method: "GET", uri: "/containers/missing/changes?unsupported=1")).status == 501
    )
    #expect(await gateway.handle(try Request(method: "GET", uri: "/containers/missing/changes")).status == 404)
    #expect(await runtime.changeRequests.isEmpty)
    try #require(
        await gateway.handle(
            try Request(
                method: "POST", uri: "/containers/create?name=diff-api",
                body: JSON.object(["Image": "alpine:3.22"]).data())
        ).status == 201)
    await runtime.useContainerChanges([["Path": "/proof", "Kind": 1]])
    let response = await gateway.handle(try Request(method: "GET", uri: "/v1.45/containers/diff-api/changes/"))
    #expect(response.status == 200, "\(String(decoding: response.body, as: UTF8.self))")
    #expect(try JSON.decode(response.body) == [["Path": "/proof", "Kind": 1]])
    let call = try #require(await runtime.changeRequests.last)
    #expect(call.record.name == "diff-api")
    #expect(call.directory == store.directory)
    #expect(call.excluded.contains("/dev"))
    await runtime.useContainerChanges([["Path": "/proc/unsafe", "Kind": 1]])
    #expect(await gateway.handle(try Request(method: "GET", uri: "/containers/diff-api/changes")).status == 502)
    var replaced = try await runtime.container("diff-api")
    replaced["configuration"]["labels"]["io.dockair.id"] = "other"
    await runtime.replaceSnapshot("diff-api", with: replaced)
    #expect(await gateway.handle(try Request(method: "GET", uri: "/containers/diff-api/changes")).status == 409)
    #expect(await runtime.changeRequests.count == 2)
    await gateway.closeStreams()
}

@Test func containerDiffCaptureNeverUsesAShellAndRejectsMalformedOrOversizedInspectorOutput() async throws {
    let runtime = FixtureRuntime()
    await runtime.probe(code: 0, output: Data("[{\"Path\":\"/proof\",\"Kind\":1}]".utf8))
    #expect(
        try await captureContainerDiff(runtime, helper: "private-helper", excluding: ["/data;not-a-command"]) == [
            ["Path": "/proof", "Kind": 1]
        ])
    let request = try #require(await runtime.executedRequests.last)
    #expect(request["Cmd"].strings.prefix(4) == ["/usr/local/bin/python3", "-I", "-B", "-c"])
    #expect(request["Cmd"].strings[4] == containerDiffScript)
    #expect(request["AttachStdout"] == true && request["AttachStderr"] == true && request["Tty"] == false)
    #expect(try JSON.decode(Data(request["Cmd"].strings.last!.utf8)) == ["/data;not-a-command"])
    for output in ["", "{}", "null", "[{\"Path\":\"/../outside\",\"Kind\":1}]"] {
        await runtime.probe(code: 0, output: Data(output.utf8))
        await #expect(throws: APIError.self) {
            try await captureContainerDiff(runtime, helper: "private-helper", excluding: [])
        }
    }
    for (code, status): (Int32, Int) in [(60, 413), (61, 501), (62, 502), (2, 502)] {
        await runtime.probe(code: code, stderr: Data("bounded failure".utf8))
        do {
            _ = try await captureContainerDiff(runtime, helper: "private-helper", excluding: [])
            Issue.record("unexpected inspector success")
        } catch let error as APIError { #expect(error.status == status) }
    }
    await runtime.probe(code: 0, output: Data(repeating: 65, count: containerDiffMaximumBytes + 1))
    await #expect(throws: APIError.self) {
        try await captureContainerDiff(runtime, helper: "private-helper", excluding: [])
    }
    await runtime.probe(code: 0, output: Data("[]".utf8), delay: .seconds(60))
    let work = Task { try await captureContainerDiff(runtime, helper: "private-helper", excluding: []) }
    try await eventually { await runtime.startedExecutions >= 11 }
    work.cancel()
    do {
        _ = try await work.value
        Issue.record("cancelled diff completed")
    } catch {}
    #expect(await runtime.cancelledExecutions >= 1)
}
