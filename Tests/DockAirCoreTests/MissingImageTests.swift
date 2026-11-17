import Testing

@testable import DockAirCore

/// Moby's `ErrImageDoesNotExist`: the familiar name with its default tag. docker-py raises
/// `ImageNotFound`, and pulls, only when a 404 says "no such image" (docker/errors.py).
@Test(arguments: [
    ("testcontainers/ryuk:0.8.1", "testcontainers/ryuk:0.8.1"),
    ("alpine", "alpine:latest"),
    ("docker.io/library/alpine:3.22", "alpine:3.22"),
    ("docker.io/testcontainers/ryuk", "testcontainers/ryuk:latest"),
    ("ghcr.io/apple/containerization/vminit", "ghcr.io/apple/containerization/vminit:latest"),
    ("localhost:5000/app", "localhost:5000/app:latest"),
    ("bad reference", "bad reference"),
])
func missingImageIsNamedAsMobyNamesIt(reference: String, name: String) {
    let error = missingImage(reference)
    #expect(error.status == 404)
    #expect(error.message == "No such image: " + name)
}
