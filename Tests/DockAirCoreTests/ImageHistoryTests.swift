import Foundation
import Testing

@testable import DockAirCore

let historyFixtureID = "sha256:" + String(repeating: "a", count: 64)
let historyFixtureName = "docker.io/library/history:latest"

func historyFixtureImage(name: String = historyFixtureName, id: String = historyFixtureID) -> JSON {
    [
        "configuration": ["name": .string(name), "descriptor": ["digest": .string(id)]],
        "variants": [
            [
                "platform": ["os": "linux", "architecture": "arm64"], "size": 333,
                "layers": [["size": 111], ["size": 222]],
                "config": [
                    "config": [:],
                    "history": [
                        ["created": "1970-01-01T00:00:01Z", "created_by": "ADD base /", "comment": "base"],
                        ["created_by": "LABEL version=1", "empty_layer": true],
                        ["created": "1970-01-01T00:00:03.123Z", "created_by": "RUN install", "empty_layer": false],
                        ["created": "1970-01-01T00:00:04+00:00", "created_by": "CMD [\"serve\"]", "empty_layer": true],
                    ],
                ],
            ]
        ],
    ]
}

@Test func imageHistoryReversesHistoryWithoutShiftingLayerSizes() throws {
    let rows = try imageHistoryRows(historyFixtureImage())
    #expect(rows.map { $0["CreatedBy"].string } == ["CMD [\"serve\"]", "RUN install", "LABEL version=1", "ADD base /"])
    #expect(rows.map { $0["Size"].int } == [0, 222, 0, 111])
    #expect(rows.map { $0["Created"].int } == [4, 3, 0, 1])
    #expect(rows.map { $0["Comment"].string } == ["", "", "", "base"])
    #expect(rows.allSatisfy { $0["Id"] == "<missing>" && $0["Tags"] == .null })
}

@Test func imageHistoryPreservesCommandWhitespace() throws {
    var image = historyFixtureImage()
    var variant = image["variants"].array[0]
    let command = "RUN\tinstall\n  && clean"
    variant["config"]["history"] = [["created_by": .string(command), "empty_layer": true]]
    image["variants"] = [variant]
    #expect(try imageHistoryRows(image).first?["CreatedBy"].string == command)
}

@Test func imageHistoryHandlesAbsentHistoryAndTimestamps() throws {
    var image = historyFixtureImage()
    var variant = image["variants"].array[0]
    for history in [JSON.null, []] {
        variant["config"]["history"] = history
        image["variants"] = [variant]
        #expect(try imageHistoryRows(image).isEmpty)
    }
    variant["config"]["history"] = [
        ["empty_layer": true],
        ["created": "1969-12-31T23:59:59.500Z", "empty_layer": true],
    ]
    variant["layers"] = .null
    image["variants"] = [variant]
    let rows = try imageHistoryRows(image)
    #expect(rows.map { $0["Created"].int } == [-1, 0])
    #expect(rows.allSatisfy { $0["CreatedBy"] == "" && $0["Size"] == 0 })
    // Without an arm64 variant, the amd64 one is used, as for create.
    variant["platform"]["architecture"] = "amd64"
    image["variants"] = [variant]
    #expect(try imageHistoryRows(image).count == 2)
    variant["platform"]["architecture"] = "s390x"
    image["variants"] = [variant]
    #expect(throws: APIError.self) { try imageHistoryRows(image) }
}

@Test func imageHistoryRejectsInvalidMetadataInsteadOfInventingValues() throws {
    var badVariants: [JSON] = []
    let original = historyFixtureImage()["variants"].array[0]
    for history in [
        JSON.string("bad"), [123], [["empty_layer": "true"]], [["created_by": 1]], [["comment": false]],
        [["created": "not-a-date"]],
    ] {
        var variant = original
        variant["config"]["history"] = history
        badVariants.append(variant)
    }
    for layers in [JSON.null, [], [["size": -1]], [["size": "111"]], [["size": .number(1.5)]]] {
        var variant = original
        variant["layers"] = layers
        badVariants.append(variant)
    }
    for variant in badVariants {
        var image = historyFixtureImage()
        image["variants"] = [variant]
        do {
            _ = try imageHistoryRows(image)
            Issue.record("invalid history metadata should fail")
        } catch let error as APIError {
            #expect(error.status == 502)
        }
    }
}

@Test func imageHistoryResolvesRoutesAndMergesOnlyMatchingTags() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = FixtureRuntime()
    await runtime.addImage(historyFixtureImage())
    await runtime.addImage(historyFixtureImage(name: "example/history:v1"))
    await runtime.addImage(historyFixtureImage(name: "example/history:v1"))
    await runtime.addImage(historyFixtureImage(name: "example/history@" + historyFixtureID))
    await runtime.addImage(historyFixtureImage(name: "other:tag", id: "sha256:" + String(repeating: "b", count: 64)))
    let gateway = Gateway(store: try Store(directory: directory), runtime: runtime)
    for uri in [
        "/images/" + historyFixtureName + "/history",
        "/v1.41/images/docker.io%2Flibrary%2Fhistory%3Alatest/history",
        "/v1.45/images/" + historyFixtureID + "/history",
        "/images/aaaaaaaaaaaa/history",
    ] {
        let response = await gateway.handle(try Request(method: "GET", uri: uri))
        #expect(response.status == 200, "\(String(decoding: response.body, as: UTF8.self))")
        let rows = try JSON.decode(response.body).array
        #expect(rows.count == 4)
        #expect(rows.first?["Id"].string == historyFixtureID)
        #expect(rows.first?["Tags"].strings == [historyFixtureName, "example/history:v1"])
        #expect(rows.dropFirst().allSatisfy { $0["Id"] == "<missing>" && $0["Tags"] == .null })
        #expect(rows.map { $0["Size"].int } == [0, 222, 0, 111])
    }
    #expect(await runtime.imageLookups == Array(repeating: historyFixtureName, count: 4))
    #expect(await runtime.savedImageReferences.isEmpty)
    #expect(await runtime.executionCount == 0)
}

@Test func imageHistoryValidatesBeforeImageLookup() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = FixtureRuntime()
    let gateway = Gateway(store: try Store(directory: directory), runtime: runtime)
    for (method, uri, body, status) in [
        ("GET", "/images/test/history?platform=linux/amd64", Data(), 501),
        ("GET", "/images/test/history?platform=x&platform=y", Data(), 400),
        ("GET", "/images/test/history?quiet=true", Data(), 400),
        ("GET", "/images/test/history?quiet=true&quiet=false", Data(), 400),
        ("GET", "/images/test/history", Data("{}".utf8), 400),
        ("GET", "/images//history", Data(), 400),
        ("POST", "/images/test/history", Data(), 501),
        ("GET", "/v1.48/images/test/history", Data(), 400),
    ] {
        let response = await gateway.handle(try Request(method: method, uri: uri, body: body))
        #expect(response.status == status, "\(uri): \(String(decoding: response.body, as: UTF8.self))")
    }
    #expect(await runtime.imageLookups.isEmpty)
}

@Test func imageHistoryMissingAndAmbiguousIDs() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = FixtureRuntime()
    await runtime.addImage(historyFixtureImage())
    await runtime.addImage(
        historyFixtureImage(name: "other:latest", id: "sha256:" + String(repeating: "a", count: 63) + "b"))
    let gateway = Gateway(store: try Store(directory: directory), runtime: runtime)
    let missing = await gateway.handle(try Request(method: "GET", uri: "/images/cccccccccccc/history"))
    #expect(missing.status == 404)
    let ambiguous = await gateway.handle(try Request(method: "GET", uri: "/images/aaaaaaaaaaaa/history"))
    #expect(ambiguous.status == 409)
    #expect(await runtime.imageLookups.isEmpty)
}
