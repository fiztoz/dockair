import Foundation
import Testing

@testable import DockAirCore

private let digestFixtureRoot = "sha256:" + String(repeating: "a", count: 64)
private let digestFixtureOther = "sha256:" + String(repeating: "b", count: 64)

private func digestFixtureDescriptor(_ digest: String = digestFixtureRoot) -> JSON {
    ["digest": .string(digest), "size": 5, "mediaType": "application/vnd.oci.image.index.v1+json"]
}

private func digestFixtureImage(
    _ reference: String, descriptor: JSON = digestFixtureDescriptor(), name: String = "display:latest"
) -> JSON {
    ["buildReference": .string(reference), "configuration": ["name": .string(name), "descriptor": descriptor]]
}

private func digestFixtureAttribute(_ number: Int, _ key: String, _ value: String) -> BuildKitField {
    .init(number: number, wire: 2, bytes: BuildKitField.encode([.string(1, key), .string(2, value)]))
}

private func digestFixtureSolve(
    _ session: String = "digest-session", ref: String = "digest-build", frontend: String = "dockerfile.v0"
) -> Data {
    BuildKitField.encode([
        .string(1, ref), .string(5, session), .string(6, frontend),
        digestFixtureAttribute(7, "context:local", "local:caller-context"),
        digestFixtureAttribute(7, "build-arg:BASE", "caller-value"),
        .init(number: 501, wire: 0, bytes: BuildKitField.varint(123)),
        .init(number: 502, wire: 2, bytes: Data([0, 255, 17])),
    ])
}

private struct DigestFixtureRule {
    let pattern: String
    let identifier: String
    let attributes: [String: String]
}

// Decode the production policy wire format, not a reference parser.
private func digestFixturePolicy(_ message: Data) throws -> (Data, [DigestFixtureRule]) {
    let fields = try BuildKitField.parse(message)
    let policies = fields.filter { $0.number == 12 && $0.wire == 2 }
    #expect(policies.count == 1)
    let bytes = try #require(policies.first).bytes
    let policy = try BuildKitField.parse(bytes)
    #expect(policy.first { $0.number == 1 }?.bytes == BuildKitField.varint(1))
    let rules = try policy.filter { $0.number == 2 }.map { field in
        let rule = try BuildKitField.parse(field.bytes)
        #expect(rule.first { $0.number == 1 }?.bytes == BuildKitField.varint(2))
        let selector = try BuildKitField.parse(#require(rule.first { $0.number == 2 }).bytes)
        #expect(selector.first { $0.number == 2 }?.bytes == BuildKitField.varint(2))
        let update = try BuildKitField.parse(#require(rule.first { $0.number == 3 }).bytes)
        let entries = try update.filter { $0.number == 2 }.map { try BuildKitField.parse($0.bytes) }
        #expect(entries.count == 2)
        var attributes: [String: String] = [:]
        for entry in entries {
            let key = try #require(entry.first { $0.number == 1 }).string
            let value = try #require(entry.first { $0.number == 2 }).string
            #expect(attributes[key] == nil)
            attributes[key] = value
        }
        return DigestFixtureRule(
            pattern: try #require(selector.first { $0.number == 1 }).string,
            identifier: try #require(update.first { $0.number == 1 }).string,
            attributes: attributes)
    }
    #expect(!rules.isEmpty)
    return (bytes, rules)
}

private func digestFixtureMatches(_ rules: [DigestFixtureRule], _ source: String) throws -> Bool {
    let identifier = "docker-image://" + source
    return try rules.contains {
        try NSRegularExpression(pattern: $0.pattern).firstMatch(
            in: identifier, range: NSRange(identifier.startIndex..., in: identifier)) != nil
    }
}

private func digestFixtureAssertSources(_ rules: [DigestFixtureRule], _ sources: [String]) throws {
    let expected = Set(sources.map { "^" + NSRegularExpression.escapedPattern(for: "docker-image://" + $0) + "$" })
    #expect(rules.count == expected.count)
    #expect(Set(rules.map(\.pattern)) == expected)
    for source in sources { #expect(try digestFixtureMatches(rules, source)) }
}

@Test func digestQualifiedPolicyIsExactAndPreservesSolveFields() async throws {
    let repository = "localhost:5000/team/base.v1"
    let canonical = repository + "@" + digestFixtureRoot
    let boundaryRepository = String(repeating: "r", count: 4096 - 1 - digestFixtureRoot.utf8.count)
    for (reference, repo) in [
        (canonical, repository), (repository + ":release@" + digestFixtureRoot, repository),
        (boundaryRepository + "@" + digestFixtureRoot, boundaryRepository),
    ] {
        let images = BuildKitImages()
        let original = digestFixtureSolve()
        let (rewritten, session) = try await images.rewrite(original, images: [digestFixtureImage(reference)])
        #expect(session == "digest-session")
        let fields = try BuildKitField.parse(rewritten)
        #expect(BuildKitField.encode(fields.filter { $0.number != 12 }) == original)
        let (_, rules) = try digestFixturePolicy(rewritten)
        let pinned = repo + "@" + digestFixtureRoot
        try digestFixtureAssertSources(rules, [reference, pinned])
        let store = try #require(rules.first?.attributes["oci.store"])
        #expect(store.hasPrefix("dockair-native-"))
        for rule in rules {
            #expect(rule.identifier == "oci-layout://" + pinned)
            #expect(rule.attributes == ["oci.session": "digest-session", "oci.store": store])
        }
        #expect(
            try await images.descriptor(session: "digest-session", storeID: store, digest: digestFixtureRoot)
                == digestFixtureDescriptor())
        for rejected in [
            repo, repo + ":latest", repo + ":release", repo + "@" + digestFixtureOther,
            reference + "@" + digestFixtureRoot, reference + "suffix", "prefix" + reference,
            "other/" + reference, reference.replacingOccurrences(of: "base.v1", with: "baseXv1"),
        ] where rejected != reference {
            #expect(try !digestFixtureMatches(rules, rejected))
        }
        await images.finish(session)
    }
}

@Test func digestAndTaggedAliasesDeduplicateInEitherOrderWithoutTagLeakage() async throws {
    let repo = "docker.io/team/base"
    let tagged = repo + ":release"
    let pinned = repo + "@" + digestFixtureRoot
    let taggedPinned = tagged + "@" + digestFixtureRoot
    for references in [[pinned, taggedPinned], [tagged, pinned, taggedPinned], [taggedPinned, pinned, tagged]] {
        let images = BuildKitImages()
        let (message, session) = try await images.rewrite(
            digestFixtureSolve(), images: references.map { digestFixtureImage($0) })
        let (_, rules) = try digestFixturePolicy(message)
        try digestFixtureAssertSources(
            rules, references.contains(tagged) ? [tagged, pinned, taggedPinned] : [pinned, taggedPinned])
        #expect(try digestFixtureMatches(rules, tagged) == references.contains(tagged))
        #expect(try !digestFixtureMatches(rules, repo + ":latest"))
        #expect(Set(rules.map(\.identifier)) == ["oci-layout://" + pinned])
        #expect(Set(rules.compactMap { $0.attributes["oci.store"] }).count == 1)
        await images.finish(session)
    }
}

@Test func invalidDigestReferencesAndRootsNeverAuthorizeOrReserveSession() async throws {
    let root = digestFixtureDescriptor()
    let valid = "team/base@" + digestFixtureRoot
    let badReferences = [
        "", digestFixtureRoot, "@" + digestFixtureRoot, ":tag@" + digestFixtureRoot,
        "team/base@@" + digestFixtureRoot, valid + "@" + digestFixtureRoot,
        "team/base:@" + digestFixtureRoot,
        "team/base@" + digestFixtureOther, "team/base@" + digestFixtureRoot.uppercased(),
        "team/base@sha256:abc", "team/base@sha512:" + String(repeating: "a", count: 64),
        "team/ba*se@" + digestFixtureRoot, "team/ba?se@" + digestFixtureRoot,
        "team/ba se@" + digestFixtureRoot,
        "team/base\t@" + digestFixtureRoot, valid + "\n", "team/base\0@" + digestFixtureRoot,
        "team/base\u{0001}@" + digestFixtureRoot, "team/base\u{007f}@" + digestFixtureRoot,
        "team/base\u{00a0}@" + digestFixtureRoot,
        String(repeating: "r", count: 4097 - 1 - digestFixtureRoot.utf8.count) + "@" + digestFixtureRoot,
    ]
    var invalidImages = badReferences.map { digestFixtureImage($0, name: $0) }
    for (key, value) in [
        ("digest", JSON.string(digestFixtureOther)), ("digest", .string("sha256:bad")),
        ("mediaType", .string("")), ("size", .integer(-1)),
        ("size", .integer((64 << 30) + 1)), ("size", .number(5)),
    ] {
        var descriptor = root
        descriptor[key] = value
        invalidImages.append(digestFixtureImage(valid, descriptor: descriptor))
    }
    for image in invalidImages {
        let images = BuildKitImages()
        let original = digestFixtureSolve()
        let (unchanged, skipped) = try await images.rewrite(original, images: [image])
        #expect(unchanged == original)
        #expect(skipped == nil)
        // A valid, different root reveals the real store; the skipped root must
        // not become readable through that store, even in a mixed request.
        let sibling = digestFixtureImage(
            "team/allowed@" + digestFixtureOther, descriptor: digestFixtureDescriptor(digestFixtureOther))
        let (message, session) = try await images.rewrite(original, images: [image, sibling])
        #expect(session == "digest-session")
        let (_, rules) = try digestFixturePolicy(message)
        try digestFixtureAssertSources(rules, ["team/allowed@" + digestFixtureOther])
        let store = try #require(rules.first?.attributes["oci.store"])
        #expect(
            try await images.descriptor(session: "digest-session", storeID: store, digest: digestFixtureOther)
                == digestFixtureDescriptor(digestFixtureOther))
        await #expect(throws: APIError.self) {
            try await images.descriptor(session: "digest-session", storeID: store, digest: digestFixtureRoot)
        }
        await images.finish(session)
    }
}

@Test func digestNativeBuildReferenceWinsAndOnlyAnchoredRegistryAliasChanges() async throws {
    for (native, display, expected) in [
        (
            "registry-1.docker.io/team/base@" + digestFixtureRoot, "wrong:latest",
            "docker.io/team/base@" + digestFixtureRoot
        ),
        (
            "mirror/registry-1.docker.io/team/base@" + digestFixtureRoot, "wrong:latest",
            "mirror/registry-1.docker.io/team/base@" + digestFixtureRoot
        ),
        ("base@" + digestFixtureRoot, "docker.io/library/wrong:latest", "base@" + digestFixtureRoot),
        ("", "registry-1.docker.io/team/base@" + digestFixtureRoot, "docker.io/team/base@" + digestFixtureRoot),
    ] {
        let images = BuildKitImages()
        let (message, session) = try await images.rewrite(
            digestFixtureSolve(), images: [digestFixtureImage(native, name: display)])
        let (_, rules) = try digestFixturePolicy(message)
        try digestFixtureAssertSources(rules, [expected])
        #expect(rules.first?.identifier == "oci-layout://" + expected)
        #expect(try !digestFixtureMatches(rules, "docker.io/library/base@" + digestFixtureRoot))
        if !native.isEmpty { #expect(try !digestFixtureMatches(rules, display)) }
        await images.finish(session)
    }
    let images = BuildKitImages()
    let original = digestFixtureSolve()
    let (message, session) = try await images.rewrite(
        original, images: [digestFixtureImage("team/base@" + digestFixtureOther, name: "valid:latest")])
    #expect(message == original)
    #expect(session == nil)  // Invalid native reference must not fall back to display name.
}

@Test func digestSolveBypassesPullCustomPolicyAndUnsupportedFrontend() async throws {
    let images = BuildKitImages()
    let original = digestFixtureSolve()
    let custom = Data([8, 1])
    let bypasses = [
        original + digestFixtureAttribute(7, "image-resolve-mode", "pull").encoded,
        original + BuildKitField(number: 12, wire: 2, bytes: custom).encoded,
        original + BuildKitField(number: 2, wire: 2, bytes: custom).encoded,
        digestFixtureSolve(frontend: "custom.frontend"),
        digestFixtureSolve(frontend: "gateway.v0") + digestFixtureAttribute(7, "source", "custom.frontend").encoded,
    ]
    for request in bypasses {
        let (message, session) = try await images.rewrite(
            request, images: [digestFixtureImage("team/base@" + digestFixtureRoot)])
        #expect(message == request)
        #expect(session == nil)
    }
    // Bypasses did not reserve the session/build reference; supported variants still work.
    for request in [
        original, digestFixtureSolve(frontend: ""),
        digestFixtureSolve(frontend: "gateway.v0") + digestFixtureAttribute(7, "source", "dockerfile.v0").encoded,
    ] {
        let (message, session) = try await images.rewrite(
            request, images: [digestFixtureImage("team/base@" + digestFixtureRoot)])
        #expect(session == "digest-session")
        let (_, rules) = try digestFixturePolicy(message)
        try digestFixtureAssertSources(rules, ["team/base@" + digestFixtureRoot])
        await images.finish(session)
    }
}

@Test func digestPolicyPropagatesToNestedFrontendWithoutOverridingCallerPolicyOrPull() async throws {
    let images = BuildKitImages()
    let (message, session) = try await images.rewrite(
        digestFixtureSolve(), images: [digestFixtureImage("team/base:release@" + digestFixtureRoot)])
    let (policy, rules) = try digestFixturePolicy(message)
    try digestFixtureAssertSources(rules, ["team/base:release@" + digestFixtureRoot, "team/base@" + digestFixtureRoot])
    for (method, policyField, pullField) in [
        ("Solve", 15, 3), ("ResolveSourceMeta", 8, 4), ("ResolveImageConfig", 8, 3),
    ] {
        let path = buildKitFrontendPrefix + method
        let request = BuildKitField.string(501, "caller-owned").encoded
        let adapted = try await images.rewriteFrontend(request, path: path, buildRef: "digest-build")
        let fields = try BuildKitField.parse(adapted)
        #expect(fields.filter { $0.number == policyField }.count == 1)
        #expect(fields.first { $0.number == policyField }?.bytes == policy)
        #expect(BuildKitField.encode(fields.filter { $0.number != policyField }) == request)
        let custom = request + BuildKitField(number: policyField, wire: 2, bytes: Data([8, 1])).encoded
        #expect(try await images.rewriteFrontend(custom, path: path, buildRef: "digest-build") == custom)
        let pull =
            request
            + (method == "Solve"
            ? digestFixtureAttribute(pullField, "image-resolve-mode", "pull") : .string(pullField, "pull")).encoded
        #expect(try await images.rewriteFrontend(pull, path: path, buildRef: "digest-build") == pull)
        #expect(try await images.rewriteFrontend(request, path: path, buildRef: "unknown-build") == request)
        await images.finish(nil)  // Must not tear down the active session.
        #expect(try await images.rewriteFrontend(request, path: path, buildRef: "digest-build") == adapted)
    }
    let unknown = BuildKitField.string(501, "caller-owned").encoded
    #expect(
        try await images.rewriteFrontend(unknown, path: buildKitFrontendPrefix + "Other", buildRef: "digest-build")
            == unknown)
    await images.finish(session)
    #expect(
        try await images.rewriteFrontend(unknown, path: buildKitFrontendPrefix + "Solve", buildRef: "digest-build")
            == unknown)
}

@Test func digestSessionsIsolateStoresRejectCollisionsAndRevokeRootsOnFinish() async throws {
    let images = BuildKitImages()
    let image = digestFixtureImage("team/base@" + digestFixtureRoot)
    let (first, firstSession) = try await images.rewrite(
        digestFixtureSolve("first", ref: "first-build"), images: [image])
    let (_, firstRules) = try digestFixturePolicy(first)
    let firstStore = try #require(firstRules.first?.attributes["oci.store"])
    for request in [digestFixtureSolve("first", ref: "other-build"), digestFixtureSolve("other", ref: "first-build")] {
        await #expect(throws: APIError.self) { try await images.rewrite(request, images: [image]) }
    }
    let (second, secondSession) = try await images.rewrite(
        digestFixtureSolve("second", ref: "second-build"), images: [image])
    let (_, secondRules) = try digestFixturePolicy(second)
    let secondStore = try #require(secondRules.first?.attributes["oci.store"])
    #expect(firstStore != secondStore)
    #expect(firstRules.first?.attributes["oci.session"] == "first")
    #expect(secondRules.first?.attributes["oci.session"] == "second")
    for (session, store) in [("first", secondStore), ("second", firstStore)] {
        await #expect(throws: APIError.self) {
            try await images.descriptor(session: session, storeID: store, digest: digestFixtureRoot)
        }
    }
    await images.finish(firstSession)
    await #expect(throws: APIError.self) {
        try await images.descriptor(session: "first", storeID: firstStore, digest: digestFixtureRoot)
    }
    #expect(
        try await images.descriptor(session: "second", storeID: secondStore, digest: digestFixtureRoot)
            == digestFixtureDescriptor())
    let (reused, reusedSession) = try await images.rewrite(
        digestFixtureSolve("first", ref: "first-build"), images: [image])
    let (_, reusedRules) = try digestFixturePolicy(reused)
    let reusedStore = try #require(reusedRules.first?.attributes["oci.store"])
    #expect(reusedStore != firstStore)
    #expect(
        try await images.descriptor(session: "first", storeID: reusedStore, digest: digestFixtureRoot)
            == digestFixtureDescriptor())
    await #expect(throws: APIError.self) {
        try await images.descriptor(session: "first", storeID: firstStore, digest: digestFixtureRoot)
    }
    await images.finish(reusedSession)
    await images.finish(secondSession)
    await #expect(throws: APIError.self) {
        try await images.descriptor(session: "second", storeID: secondStore, digest: digestFixtureRoot)
    }
}
