import Testing

@testable import DockAirCore

@Test func transferEventNamesKeepTheSuppliedTagOrDigest() {
    let digest = "sha256:" + String(repeating: "a", count: 64)
    for (raw, full, repository) in [
        ("library/alpine", "alpine", "alpine"),
        ("index.docker.io/library/alpine:v1", "alpine:v1", "alpine"),
        ("docker.io/library/alpine@" + digest, "alpine@" + digest, "alpine"),
        ("localhost:5000/test/name:v1@" + digest, "localhost:5000/test/name:v1@" + digest, "localhost:5000/test/name"),
    ] {
        let actual = imageEventReference(raw)
        #expect(actual.full == full && actual.repository == repository)
    }
    #expect(imageEventAttributes(nil, name: "alpine") == ["name": "alpine"])
}
