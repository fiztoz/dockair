import Testing

@testable import DockAirCore

@Test func eventImageRepositoryNormalizationChecksTheEntireObservedReference() {
    let longName = String(repeating: "a", count: 255 - "docker.io/library/".count)
    let maxTag = String(repeating: "T", count: 128)
    let maxDigest = "sha512:" + String(repeating: "f", count: 128)
    let cases: [(String, String?)] = [
        ("index.docker.io/library/" + longName + ":" + maxTag + "@" + maxDigest, longName),
        (longName + "a", nil), ("alpine:" + maxTag + "T", nil),
        ("library/team/base:v1", "library/team/base"), ("docker.io/team/base:v1", "team/base"),
        ("[::1]:5000/team/base:v2", "[::1]:5000/team/base"), ("LOCAL/team:v1", "LOCAL/team"),
        ("alpine@sha384:" + String(repeating: "a", count: 96), "alpine"),
        ("bad/Upper:tag", nil), ("alpine::3.22", nil), ("alpine:3.22\n", nil),
        ("a@:" + maxDigest, nil), ("a@sha256:abc", nil), ("a@sha1:" + String(repeating: "b", count: 40), nil),
        ("a@sha256:" + String(repeating: "F", count: 64), nil), ("abc/", nil),
    ]
    for (observed, expected) in cases {
        #expect(eventFamiliarRepository(observed) == expected, "observed reference: \(observed)")
    }
}
