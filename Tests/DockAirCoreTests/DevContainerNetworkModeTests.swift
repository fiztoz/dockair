import Foundation
import Testing

@testable import DockAirCore

/// Ten official Compose Dev Container templates put the editor in the database's network with
/// `network_mode: service:db`, which Docker Compose sends as `container:<id>`.
@Test func sharedNetworkRefusalNamesThePodGatewayForTheComposeProject() throws {
    func refusal(_ labels: JSON) -> String {
        var config: JSON = ["HostConfig": ["NetworkMode": "container:0123abcd"], "Labels": labels]
        do {
            // Only the request's own label counts; a Compose-built image carries one too.
            let project = labels["com.docker.compose.project"].optionalString
            _ = try resolveContainerNetwork(&config, networks: [:], composeProject: project)
            return "accepted"
        } catch {
            return (error as? APIError)?.message ?? "\(error)"
        }
    }
    let compose = refusal(["com.docker.compose.project": "postgres_devcontainer"])
    #expect(compose.hasPrefix("DockAir \(dockAirVersion) does not support container network sharing"))
    #expect(compose.contains("DOCKAIR_ENGINE_POD_PROJECT=postgres_devcontainer"), "\(compose)")
    #expect(refusal([:]).contains("host networking or container network sharing"))
    // A project name a pod cannot use gets the plain refusal rather than a hint that would fail.
    #expect(!refusal(["com.docker.compose.project": "Upper"]).contains("DOCKAIR_ENGINE_POD_PROJECT"))
}
