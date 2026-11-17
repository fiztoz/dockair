import Foundation
import Testing

@testable import DockAirCore

private func timeID(_ digit: String) -> String { "sha256:" + String(repeating: digit, count: 64) }
private func timeImage(_ name: String, _ digit: String, _ created: String?) -> JSON {
    [
        "buildReference": .string("docker.io/library/" + name),
        "configuration": [
            "name": .string("docker.io/library/" + name), "descriptor": ["digest": .string(timeID(digit))],
            "creationDate": created.map(JSON.string) ?? .null,
        ],
        "variants": [
            [
                "platform": ["os": "linux", "architecture": "arm64"], "size": 1024,
                "config": ["created": created.map(JSON.string) ?? .null, "config": ["Labels": ["team": "test"]]],
            ]
        ],
    ]
}
private func editTimeVariant(_ image: inout JSON, _ change: (inout JSON) -> Void) {
    var variants = image["variants"].array
    change(&variants[0])
    image["variants"] = .array(variants)
}
private let timeOld = "2026-09-08T00:00:00.000000001Z"
private let timeLow = "2026-09-08T00:00:01.100000001Z"
private let timeMiddle = "2026-09-08T00:00:01.100000002Z"
private let timeHigh = "2026-09-08T00:00:01.100000003Z"
private let timeNew = "2026-09-08T00:00:02.999999999Z"
private var timeImages: [JSON] {
    [
        timeImage("time:old", "a", timeOld), timeImage("time:low", "b", timeLow),
        timeImage("time:middle", "c", timeMiddle), timeImage("time:tie", "d", timeMiddle),
        timeImage("time:high", "e", timeHigh), timeImage("time:new", "f", timeNew),
    ]
}
private func timeRequest(_ filters: JSON) throws -> Request {
    let value = String(decoding: try filters.data(), as: UTF8.self)
    let encoded = try #require(value.addingPercentEncoding(withAllowedCharacters: .alphanumerics))
    return try Request(method: "GET", uri: "/v1.45/images/json?filters=" + encoded)
}
private func withTimeImages(
    _ images: [JSON], _ body: (Gateway, FixtureRuntime) async throws -> Void
) async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = FixtureRuntime()
    await runtime.setImageListSnapshots(images)
    let gateway = Gateway(store: try Store(directory: directory), runtime: runtime)
    do {
        try await body(gateway, runtime)
        await gateway.closeStreams()
    } catch {
        await gateway.closeStreams()
        throw error
    }
}
private func timeList(_ gateway: Gateway, _ filters: JSON) async throws -> Set<String> {
    let response = await gateway.handle(try timeRequest(filters))
    try #require(response.status == 200, "\(String(decoding: response.body, as: UTF8.self))")
    return Set(try JSON.decode(response.body).array.map { $0["Id"].string })
}

@Test func imageListTimeBoundariesAreStrictAndPreserveNanoseconds() async throws {
    try await withTimeImages(timeImages) { gateway, runtime async throws in
        #expect(try await timeList(gateway, ["before": ["time:middle"]]) == [timeID("a"), timeID("b")])
        #expect(try await timeList(gateway, ["since": ["time:middle"]]) == [timeID("e"), timeID("f")])
        #expect(
            try await timeList(gateway, ["since": ["time:low"], "before": ["time:high"]]) == [timeID("c"), timeID("d")])
        #expect(try await timeList(gateway, ["before": ["time:middle"], "since": ["time:middle"]]).isEmpty)
        #expect(await runtime.imagesCallCount == 4)
        #expect(await runtime.imageLookups.isEmpty)
        #expect(await runtime.diskUsageCalls == 0)
    }
}

@Test func imageListTimeMultipleAnchorsAndCutoffsAreANDed() async throws {
    try await withTimeImages(timeImages) { gateway, _ async throws in
        for values in [["time:new", "time:middle"], ["time:middle", "time:new", "time:middle"]] {
            #expect(try await timeList(gateway, ["before": .strings(values)]) == [timeID("a"), timeID("b")])
        }
        #expect(try await timeList(gateway, ["since": ["time:old", "time:middle"]]) == [timeID("e"), timeID("f")])
        #expect(
            try await timeList(gateway, ["until": [.string(timeNew), .string(timeMiddle)]]) == [
                timeID("a"), timeID("b"),
            ])
        #expect(
            try await timeList(gateway, ["before": ["time:new"], "until": [.string(timeMiddle)]]) == [
                timeID("a"), timeID("b"),
            ])
    }
    let now = Date(timeIntervalSince1970: 1700000000.125)
    let options = try ImageListTimeOptions(filters: ["until": ["1h", "2h", "0s"]], normalize: { $0 }, now: now)
    #expect(try options.resolve([:]).before == PruneTimestamp(seconds: 1_699_992_800, nanoseconds: 0))
    let zero = try ImageListTimeOptions(filters: ["until": ["0"]], normalize: { $0 }, now: now)
    #expect(try zero.resolve([:]).before == PruneTimestamp(seconds: 0, nanoseconds: 0))
}

@Test func imageListTimeResolvesAliasesNamesAndIDsFromOneUnfilteredSnapshot() async throws {
    let digest = "time@sha256:" + String(repeating: "1", count: 64)
    var anchor = timeImage("time:middle", "c", timeMiddle)
    editTimeVariant(&anchor) { $0["config"]["config"]["Labels"] = ["team": "anchor"] }
    var alias = anchor
    alias["configuration"]["name"] = .string("docker.io/library/" + digest)
    alias["buildReference"] = alias["configuration"]["name"]
    let images =
        timeImages.filter { $0["configuration"]["descriptor"]["digest"].string != timeID("c") } + [anchor, alias]
    for snapshot in [images, Array(images.reversed())] {
        try await withTimeImages(Array(snapshot)) { gateway, runtime async throws in
            for selector in [
                "time:middle", "docker.io/library/time:middle", timeID("c"), String(repeating: "c", count: 12), digest,
            ] {
                #expect(
                    try await timeList(
                        gateway,
                        [
                            "before": [.string(selector)], "label": ["team=test"],
                            "reference": ["docker.io/library/time:*"],
                        ]) == [timeID("a"), timeID("b")])
            }
            #expect(await runtime.imagesCallCount == 5)
            #expect(await runtime.imageLookups.isEmpty)
        }
    }
}

@Test func imageListTimeMissingAmbiguousAndInactiveAnchorsAreNotGuessed() async throws {
    var other = timeImage("other:tag", "a", timeNew)
    other["configuration"]["descriptor"]["digest"] = .string(
        "sha256:" + String(repeating: "a", count: 12) + String(repeating: "b", count: 52))
    try await withTimeImages([timeImages[0], other]) { gateway, runtime async throws in
        for (filter, status) in [
            (JSON.object(["before": ["does-not-exist:tag"]]), 404),
            (JSON.object(["since": [.string(String(repeating: "a", count: 12))]]), 409),
        ] {
            #expect(await gateway.handle(try timeRequest(filter)).status == status)
        }
        #expect(
            try await timeList(gateway, ["before": [], "since": ["missing:tag": false], "until": []]) == [
                timeID("a"), other["configuration"]["descriptor"]["digest"].string,
            ])
        #expect(await runtime.imagesCallCount == 3)
        #expect(await runtime.imageLookups.isEmpty)
    }
}

@Test func imageListTimeRejectsInvalidInputBeforeInventoryWork() async throws {
    try await withTimeImages(timeImages) { gateway, runtime async throws in
        let invalid: [JSON] = [
            ["before": [""]], ["since": ["bad reference"]], ["before": ["-option"]], ["before": ["bad\0name"]],
            ["until": [""]], ["until": ["nonsense"]], ["until": ["2026-02-30"]], ["until": ["1.1234567890"]],
            ["until": [.string(String(repeating: "x", count: 257))]],
        ]
        for filters in invalid {
            #expect(await gateway.handle(try timeRequest(filters)).status == 400)
        }
        #expect(await runtime.imagesCallCount == 0)
        #expect(await runtime.imageLookups.isEmpty)
    }
}

@Test func imageListTimeUnknownDatesAndMalformedMetadataAreNotEpochObservations() async throws {
    let unknown = timeImage("time:unknown", "a", nil)
    var fallback = timeImage("time:fallback", "b", nil)
    fallback["configuration"]["creationDate"] = "1970-01-01T00:00:00Z"
    let epoch = timeImage("time:epoch", "c", "1970-01-01T00:00:00Z")
    let known = timeImage("time:known", "d", timeMiddle)
    try await withTimeImages([unknown, fallback, epoch, known]) { gateway, _ async throws in
        #expect(try await timeList(gateway, ["before": ["time:unknown"]]).count == 4)
        #expect(try await timeList(gateway, ["until": [.string(timeNew)]]) == [timeID("c"), timeID("d")])
        #expect(try await timeList(gateway, ["since": ["time:epoch"]]) == [timeID("d")])
        #expect(try await timeList(gateway, ["until": ["0"]]).isEmpty)
    }
    var malformed = known
    editTimeVariant(&malformed) { $0["config"]["created"] = "not-a-date" }
    try await withTimeImages([malformed]) { gateway, _ async throws in
        #expect(await gateway.handle(try timeRequest(["until": [.string(timeNew)]])).status == 502)
    }
    #expect(throws: APIError.self) { try imageListGroupCreationTime([known, timeImage("time:alias", "d", timeNew)]) }
}

@Test func imageListTimeUsesEarliestOriginalVariantWithoutRoundingOrAliasOrderDependence() throws {
    var image = timeImage("time:multi", "a", timeHigh)
    var variant = image["variants"].array[0]
    variant["platform"]["architecture"] = "amd64"
    variant["config"]["created"] = .string(timeLow)
    image["variants"] = .array([image["variants"].array[0], variant])
    image["configuration"]["creationDate"] = "2026-09-08T00:00:01Z"  // Native Date encoding discarded fractions.
    #expect(try imageListCreationTime(image) == pruneCreationTime(timeLow))
    #expect(try imageListGroupCreationTime([image, image]) == pruneCreationTime(timeLow))
    var legacy = timeImage("time:legacy", "b", nil)
    legacy["configuration"]["creationDate"] = .string(timeMiddle)
    #expect(try imageListCreationTime(legacy) == pruneCreationTime(timeMiddle))
}

@Test func imageListTimeCreationDatesPreservePreEpochValues() async throws {
    #expect(
        try imageListCreationTime(timeImage("time:pre", "a", "1969-12-31T23:59:59.123456789Z"))
            == PruneTimestamp(seconds: -1, nanoseconds: 123_456_789))
    #expect(
        try imageListCreationTime(timeImage("time:zero", "a", "0001-01-01T00:00:00Z"))
            == PruneTimestamp(seconds: -62_135_596_800, nanoseconds: 0))
    #expect(
        try imageListCreationTime(timeImage("time:year0", "a", "0000-01-01T00:00:00Z"))
            == PruneTimestamp(seconds: -62_167_219_200, nanoseconds: 0))
    #expect(
        try imageListCreationTime(timeImage("time:last", "a", "9999-12-31T23:59:59.999999999Z"))
            == PruneTimestamp(seconds: 253_402_300_799, nanoseconds: 999_999_999))
    #expect(
        try imageListCreationTime(timeImage("time:leap", "a", "2000-02-29T00:00:00Z"))
            == PruneTimestamp(seconds: 951_782_400, nanoseconds: 0))
    #expect(
        try imageListCreationTime(timeImage("time:offset", "a", "1970-01-01T01:00:00+01:00"))
            == PruneTimestamp(seconds: 0, nanoseconds: 0))
    #expect(
        try imageListCreationTime(timeImage("time:precision", "a", "1970-01-01T00:00:00.1234567899Z"))
            == PruneTimestamp(seconds: 0, nanoseconds: 123_456_789))
    try await withTimeImages([
        timeImage("time:pre", "a", "1969-12-31T23:59:59Z"), timeImage("time:epoch", "b", "1970-01-01T00:00:00Z"),
        timeImage("time:gozero", "c", "0001-01-01T00:00:00Z"),
    ]) { gateway, _ async throws in
        #expect(try await timeList(gateway, ["before": ["time:epoch"]]) == [timeID("a"), timeID("c")])
        #expect(try await timeList(gateway, ["since": ["time:pre"]]) == [timeID("b")])
        #expect(try await timeList(gateway, ["before": ["time:gozero"]]).count == 3)
    }
}

@Test func imageListTimeSummaryUsesFloorSecondsAndAcceptsLongFractions() throws {
    #expect(imageSummary(timeImage("time:pre", "a", "1969-12-31T23:59:59.123Z"))["Created"] == -1)
    let long = "2026-09-08T00:00:01.123456789" + String(repeating: "7", count: 10000) + "Z"
    #expect(
        try imageListCreationTime(timeImage("time:long", "a", long))
            == PruneTimestamp(seconds: 1_788_825_601, nanoseconds: 123_456_789))
}

@Test func imageListTimeCreationDatesRejectAbbreviatedOrInvalidCalendars() {
    for bad in [
        "2026-09-08Z", "2026-09-08T12Z", "2026-09-08T12:30Z", "1900-02-29T00:00:00Z", "2026-02-30T00:00:00Z",
        "2026-09-08T00:00:60Z", "2026-09-08T00:00:00Z\n",
    ] {
        #expect(throws: APIError.self) { try imageListCreationTime(timeImage("time:bad", "a", bad)) }
    }
}

@Test(.enabled(if: (try? executablePath("docker")) != nil))
func imageListTimeDockerClient() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = FixtureRuntime()
    await runtime.setImageListSnapshots(timeImages)
    let gateway = Gateway(store: try Store(directory: directory + "/state"), runtime: runtime)
    let server = try await GatewayServer.start(gateway: gateway, socket: directory + "/docker.sock")
    var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("DOCKER_") }
    environment["DOCKER_HOST"] = "unix://" + server.socket
    environment["DOCKER_CONFIG"] = directory + "/docker-config"
    try privateDirectory(environment["DOCKER_CONFIG"]!)
    let docker = try ProcessRunner(binary: executablePath("docker"), environment: environment)
    do {
        for (filters, expected) in [
            (["before=time:middle"], Set([timeID("a"), timeID("b")])),
            (["since=time:middle"], Set([timeID("e"), timeID("f")])),
            (["until=" + timeMiddle], Set([timeID("a"), timeID("b")])),
            (["since=time:low", "before=time:high"], Set([timeID("c"), timeID("d")])),
        ] {
            let arguments = ["images", "--quiet", "--no-trunc"] + filters.flatMap { ["--filter", $0] }
            let result = try await docker.run(arguments, timeout: .seconds(20))
            try #require(result.code == 0, "\(String(decoding: result.stderr, as: UTF8.self))")
            #expect(
                Set(String(decoding: result.stdout, as: UTF8.self).split(separator: "\n").map(String.init)) == expected)
        }
        await server.stop()
    } catch {
        await server.stop()
        throw error
    }
}
