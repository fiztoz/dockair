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

@Test func thirtyTwoBitImagesAreRefusedWithTheRosettaReason() throws {
    func image(_ architectures: [String]) -> JSON {
        ["variants": .array(architectures.map { ["platform": ["os": "linux", "architecture": .string($0)]] })]
    }
    #expect(variantPlatform(try runnableImageVariant(image(["amd64", "arm64"]), platform: "")) == "linux/arm64")
    #expect(variantPlatform(try runnableImageVariant(image(["amd64"]), platform: "")) == "linux/amd64")
    do {
        _ = try runnableImageVariant(image(["386"]), platform: "")
        Issue.record("a 386-only image was accepted")
    } catch let error as APIError {
        #expect(error.status == 501 && error.message.contains("platform linux/386 (32-bit x86)"))
    }
    // A requested platform the image lacks stays Moby's 404, which makes the CLI pull it.
    #expect(throws: APIError.self) { try runnableImageVariant(image(["arm64"]), platform: "linux/amd64") }
}
