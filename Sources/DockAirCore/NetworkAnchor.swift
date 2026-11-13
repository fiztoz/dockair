import Foundation

let defaultAnchorName = "dockair-anchor-default"
/// Docker's ID for the built-in network, which has no stored record.
private let defaultAnchorID = "dockair-default"
// Answers nothing beyond the guest's own loopback; the helper only has to stay attached.
private let defaultAnchorCorefile = ". {\n  bind 127.0.0.1\n  errors\n}\n"

extension Gateway {
    /// Apple Container 1.7.1 removes a network's host bridge with its last guest, and a
    /// network returning from empty can take over a bridge another network now uses
    /// (docs/NETWORK_BRIDGE_COLLISION.md). Managed networks keep their service DNS helper
    /// attached; this opt-in idle helper does the same for the built-in network.
    func refreshDefaultAnchor(_ native: [String: JSON]) async {
        guard anchorDefaultNetwork else {
            // A helper left by an earlier opt-in is removed once per gateway run.
            guard !anchorRetired else { return }
            if let anchor = native[defaultAnchorName], ownsDefaultAnchor(anchor) {
                do { try await runtime.delete(defaultAnchorName, force: true) } catch {
                    if runtimeError(error).status != 404 { return }
                }
            }
            anchorRetired = true
            return
        }
        if let anchor = native[defaultAnchorName], ownsDefaultAnchor(anchor), containerState(anchor) == "running" {
            anchorError = nil
            return
        }
        if let retry = anchorRetryAfter, retry > Date() { return }
        do {
            try await ensureDefaultAnchor()
            anchorRetryAfter = nil
            anchorError = nil
        } catch {
            let message = String(describing: error)
            if anchorError != message {
                FileHandle.standardError.write(Data("DockAir: default network anchor: \(message)\n".utf8))
            }
            anchorError = message
            anchorRetryAfter = Date().addingTimeInterval(5)
        }
    }

    private func ensureDefaultAnchor() async throws {
        let containers = try await runtime.containers()
        let existing = containers.first { $0["id"].string == defaultAnchorName }
        if let existing {
            guard ownsDefaultAnchor(existing) else {
                throw conflict("default network anchor name belongs to another resource: \(defaultAnchorName)")
            }
            if containerState(existing) == "running" { return }
        }
        // Starting the first guest on the built-in network is itself the hazardous
        // step while another network may hold its previous bridge.
        let attached = Set(
            containers.filter { containerState($0) == "running" }.flatMap {
                $0["status"]["networks"].array.map { $0["network"].string }
            })
        guard attached.isEmpty || attached.contains("default") else {
            throw conflict(
                "deferred while other networks have running containers and the built-in network has none")
        }
        let directory = store.directory + "/anchor"
        try privateDirectory(directory)
        let corefile = directory + "/Corefile"
        let contents = Data(defaultAnchorCorefile.utf8)
        if (try? Data(contentsOf: URL(fileURLWithPath: corefile))) != contents {
            try contents.write(to: URL(fileURLWithPath: corefile), options: .atomic)
        }
        if existing == nil { try await runtime.create(defaultAnchorRecord(directory: directory), network: "default") }
        _ = try await runtime.start(defaultAnchorName)
    }
}

func ownsDefaultAnchor(_ native: JSON) -> Bool {
    let labels = native["configuration"]["labels"]
    return labels["io.dockair.id"].string == defaultAnchorID && labels["io.dockair.anchor"].string == "default"
}

func defaultAnchorRecord(directory: String) -> ContainerRecord {
    ContainerRecord(
        id: defaultAnchorID, name: defaultAnchorName, runtimeName: defaultAnchorName, created: nowString(),
        config: [
            "Image": .string(serviceDNSImage), "Entrypoint": ["/coredns"], "Cmd": ["-conf", "/config/Corefile"],
            "User": "0", "Labels": ["io.dockair.anchor": "default"],
            // 200 MiB is the smallest guest Apple Container 1.7 accepts.
            "HostConfig": ["Memory": 209_715_200, "NanoCpus": 1_000_000_000, "ReadonlyRootfs": true],
        ], platform: "linux/arm64",
        mounts: [
            ResolvedMount(
                type: "bind", name: "", source: directory, destination: "/config", rw: false, anonymous: false)
        ])
}
