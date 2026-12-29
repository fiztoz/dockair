import Darwin
import Foundation

/// A Service port and the loopback port that relays to it.
public struct KubernetesForward: Sendable {
    public let service: String
    public let namespace: String
    /// 0 picks a free port.
    public let hostPort: Int
    public let port: Int

    /// `ports` follows `kubectl port-forward`: `HOST:PORT`, `PORT` for the same port on both sides, or
    /// `:PORT` for a free loopback port.
    public init(service: String, namespace: String, ports: String) throws {
        try Self.validateNames(service, namespace)
        self.service = service
        self.namespace = namespace
        (hostPort, port) = try Self.parsePorts(ports)
    }

    static func validateNames(_ service: String, _ namespace: String) throws {
        for name in [service, namespace] {
            guard name.utf8.count <= 63, name.wholeMatch(of: /[a-z0-9](?:[a-z0-9-]*[a-z0-9])?/) != nil else {
                throw invalid("invalid Kubernetes Service or namespace name: \(name)")
            }
        }
    }

    static func parsePorts(_ ports: String) throws -> (Int, Int) {
        let parts = ports.split(separator: ":", omittingEmptySubsequences: false)
        let numbers = parts.map { $0.allSatisfy(\.isASCII) && $0.first?.isNumber == true ? Int($0) ?? -1 : -1 }
        guard (1...2).contains(parts.count), let port = numbers.last, (1...65535).contains(port) else {
            throw invalid("use HOST:PORT, PORT or :PORT with ports from 1 to 65535")
        }
        let hostPort = parts.count == 2 && parts[0].isEmpty ? 0 : numbers[0]
        guard (0...65535).contains(hostPort), hostPort > 0 || parts[0].isEmpty else {
            throw invalid("use HOST:PORT, PORT or :PORT with ports from 1 to 65535")
        }
        return (hostPort, port)
    }
}

/// The record of one open host port, `DATA_DIR/k8s/<native name>.forward-<id>`. The forwarding process
/// holds its lock, which the kernel releases however that process ends. Renaming the file asks the
/// process to close the port. An unlocked file records a temporary Service that may still exist.
final class ForwardLease: Sendable {
    struct Contents: Codable {
        let namespace: String
        let service: String
        let port: Int
        /// 0 while the port is not open.
        var hostPort: Int
        /// The temporary NodePort Service to remove afterwards, recorded before it is created.
        var companion: String?

        var description: String { "127.0.0.1:\(hostPort) -> \(namespace)/\(service):\(port)" }
    }

    private let path: String
    private let fd: Int32

    private init(path: String, fd: Int32) {
        self.path = path
        self.fd = fd
    }

    deinit { unlockAndClose(fd) }

    static func create(_ path: String, _ contents: Contents) throws -> ForwardLease {
        let fd = open(path, O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw invalid("cannot record the Kubernetes forward") }
        let lease = ForwardLease(path: path, fd: fd)
        // `status` may briefly test the lock, so wait for it.
        guard flock(fd, LOCK_EX) == 0 else { throw POSIXError(.EIO) }
        try lease.update(contents)
        return lease
    }

    /// Takes over a file whose process is gone; nil while that process runs.
    static func abandoned(_ path: String) -> ForwardLease? {
        let fd = open(path, O_RDWR | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { return nil }
        let lease = ForwardLease(path: path, fd: fd)
        return flock(fd, LOCK_EX | LOCK_NB) == 0 ? lease : nil
    }

    /// Rewrites in place, because the lock and the close request belong to this inode. One write of a
    /// fixed size means that a process killed at any point leaves a readable record.
    func update(_ contents: Contents) throws {
        var data = try JSONEncoder().encode(contents)
        data.append(contentsOf: repeatElement(UInt8(ascii: " "), count: max(0, 1024 - data.count)))
        let written = data.withUnsafeBytes { pwrite(fd, $0.baseAddress, $0.count, 0) }
        guard written == data.count, fsync(fd) == 0 else { throw POSIXError(.EIO) }
    }

    static func read(_ path: String) -> Contents? {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else { return nil }
        return try? JSONDecoder().decode(Contents.self, from: data)
    }

    /// A shared probe, so that concurrent `status` commands do not mistake each other for a holder.
    static func held(_ path: String) -> Bool {
        let fd = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { return false }
        defer { unlockAndClose(fd) }
        return flock(fd, LOCK_SH | LOCK_NB) != 0
    }

    static let closing = ".closing"

    /// Asks the holder to close its port and waits until it has. The file stays, because its
    /// temporary Service exists until the cluster is gone, and a retry must wait again.
    static func requestClose(_ path: String) async throws {
        let closing = path.hasSuffix(Self.closing) ? path : path + Self.closing
        guard path == closing || rename(path, closing) == 0 || errno == ENOENT else { throw POSIXError(.EIO) }
        let deadline = ContinuousClock.now + .seconds(20)
        while held(closing) {
            guard ContinuousClock.now < deadline else {
                throw conflict("a dockair k8s forward process has not closed its port; stop it or retry")
            }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    var closeRequested: Bool { access(path, F_OK) != 0 }

    func remove() { unlink(path) }

    func onCloseRequest(_ action: @escaping @Sendable () -> Void) -> any DispatchSourceFileSystemObject {
        // The source needs a descriptor that stays open until its cancellation completes.
        let watched = fcntl(fd, F_DUPFD_CLOEXEC, 0)
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: watched, eventMask: [.rename, .delete], queue: .global())
        source.setEventHandler(handler: action)
        source.setCancelHandler { close(watched) }
        source.resume()
        return source
    }
}

/// A listener on 127.0.0.1 and everything it has to undo.
private struct OpenForward: Sendable {
    let record: Kubernetes.Record
    let request: KubernetesForward
    let address: String
    let nodePort: Int
    let contents: ForwardLease.Contents
    let lease: ForwardLease
    let relay: LoopbackRelay

    /// Clears the recorded port once it is closed, before any slower cleanup.
    func closePort() async {
        await relay.stop()
        var closed = contents
        closed.hostPort = 0
        try? lease.update(closed)
    }
}

/// The Mac reaches a node's own address, and so its node ports, but has no route to cluster addresses.
/// A NodePort Service is relayed directly. Any other Service with a selector gets a temporary NodePort
/// twin, owned by the original so that Kubernetes removes it if the original goes.
extension Kubernetes {
    /// Forwards until the task is cancelled, the cluster is deleted, or the Service becomes unreachable
    /// for good, which throws. `ready` receives a description of the open port.
    public func forward(
        _ name: String, _ request: KubernetesForward, ready: @Sendable (String) -> Void
    ) async throws {
        try prepare()
        let (wakes, wake) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        let forward = try await exclusive {
            try await start(name, request) { wake.yield() }
        }
        let watch = forward.lease.onCloseRequest { wake.yield() }
        defer { watch.cancel() }
        var failure: (any Error)?
        if !Task.isCancelled {
            ready(forward.contents.description)
            // The request may have come before the watch started.
            if forward.lease.closeRequested { wake.yield() }
            for await _ in wakes {
                if forward.lease.closeRequested { break }
                if let reason = await fault(forward, name) {
                    failure = conflict("stopped forwarding: \(reason)")
                    break
                }
                // Refused connections are normal while no pod is ready. Check at most once a second.
                try? await Task.sleep(for: .seconds(1))
            }
        }
        // Cleanup runs kubectl, which must not inherit the cancellation that ended the loop.
        let reason = failure
        try await Task {
            await forward.closePort()
            // `delete` removes the whole cluster, or keeps the file for the next forward if it cannot.
            if forward.lease.closeRequested { return }
            if let companion = forward.contents.companion {
                do { try await removeCompanion(companion, request.namespace, forward.record) } catch {
                    if let reason { throw reason }
                    throw conflict(
                        "the port is closed, but the temporary Service \(request.namespace)/\(companion) remains; "
                            + "the next dockair k8s forward for \(name) removes it (\(error))")
                }
            }
            forward.lease.remove()
            if let reason { throw reason }
        }.value
    }

    private func leases(_ record: Record) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: directory.path)
            .filter { $0.hasPrefix(record.id + ".forward-") }.sorted()
            .map { directory.appendingPathComponent($0).path }
    }

    func activeForwards(_ record: Record) throws -> [String] {
        try leases(record).compactMap { path in
            guard ForwardLease.held(path), let contents = ForwardLease.read(path), contents.hostPort > 0 else {
                return nil
            }
            return contents.description
        }
    }

    /// Closes the cluster's host ports before `delete` touches the cluster.
    func closeForwards(_ record: Record) async throws {
        for path in try leases(record) { try await ForwardLease.requestClose(path) }
    }

    func forgetForwards(_ record: Record) throws { for path in try leases(record) { unlink(path) } }

    private func start(
        _ name: String, _ request: KubernetesForward, unreachable: @escaping @Sendable () -> Void
    ) async throws -> OpenForward {
        let record = try record(name)
        let inventory = try await runtime.inventory()
        guard record.owned(inventory), let address = inventory.nodes[record.id]?.address else {
            throw conflict("cluster \(name) cannot forward ports: \(record.state(inventory))")
        }
        for path in try leases(record) {
            guard let stale = ForwardLease.abandoned(path) else { continue }
            if var contents = ForwardLease.read(path), let companion = contents.companion {
                contents.hostPort = 0
                try stale.update(contents)
                try await removeCompanion(companion, contents.namespace, record)
            }
            stale.remove()
        }

        let service = try await self.service(request.service, request.namespace, record)
        let ports = service["spec"]["ports"].array.filter { $0["port"].int == Int64(request.port) }
        guard let port = ports.first(where: { ["", "TCP"].contains($0["protocol"].string) }) else {
            throw ports.isEmpty
                ? invalid("Service \(request.namespace)/\(request.service) has no port \(request.port)")
                : unsupported("forwarding a \(ports[0]["protocol"].string) Service port")
        }
        var nodePort = Int(port["nodePort"].int)
        var contents = ForwardLease.Contents(
            namespace: request.namespace, service: request.service, port: request.port, hostPort: 0)
        if nodePort == 0 {
            guard !service["spec"]["selector"].isEmpty, service["spec"]["type"] != "ExternalName" else {
                throw unsupported("forwarding a Service without a selector")
            }
            contents.companion = "dockair-forward-" + newID().prefix(12)
        }
        let lease = try ForwardLease.create(
            directory.appendingPathComponent(record.id + ".forward-" + newID().prefix(12)).path, contents)
        do {
            if let companion = contents.companion {
                nodePort = try await createCompanion(companion, for: service, port, request, record)
            }
            // kube-proxy can take a sync cycle to install a just-created NodePort.
            let relay = try await LoopbackRelay.start(
                port: request.hostPort, host: address, targetPort: nodePort,
                retryRefusedFor: contents.companion == nil ? .seconds(0) : .seconds(2), unreachable: unreachable)
            contents.hostPort = relay.port
            do { try lease.update(contents) } catch {
                await relay.stop()
                throw error
            }
            return OpenForward(
                record: record, request: request, address: address, nodePort: nodePort, contents: contents,
                lease: lease, relay: relay)
        } catch {
            // If the cleanup fails too, the unlocked file lets the next forward finish it.
            var cleaned = true
            if let companion = contents.companion {
                cleaned = (try? await removeCompanion(companion, request.namespace, record)) != nil
            }
            if cleaned { lease.remove() }
            throw error
        }
    }

    /// Why a refused connection will not recover, or nil if it may.
    private func fault(_ forward: OpenForward, _ name: String) async -> String? {
        guard let inventory = try? await runtime.inventory() else { return nil }
        guard forward.record.owned(inventory), let address = inventory.nodes[forward.record.id]?.address else {
            return "cluster \(name) is \(forward.record.state(inventory))"
        }
        guard address == forward.address else {
            return "cluster \(name) was restarted and has a new address; run the forward again"
        }
        let request = forward.request
        let target = "Service \(request.namespace)/\(request.service)"
        do {
            let service = try await self.service(
                forward.contents.companion ?? request.service, request.namespace, forward.record)
            let ports = service["spec"]["ports"].array
            let unchanged = ports.contains { $0["nodePort"].int == Int64(forward.nodePort) }
            return unchanged ? nil : "\(target) changed its ports"
        } catch let error as APIError where error.status == 404 {
            return "\(target) no longer exists"
        } catch { return nil }
    }

    func service(_ name: String, _ namespace: String, _ record: Record) async throws -> JSON {
        do {
            let args = ["get", "service", name, "--namespace=" + namespace, "--output=json"]
            return try JSON.decode(try await runtime.kubectl(args, nil, record.id, record.root))
        } catch let error as APIError where error.status == 404 {
            throw missing("Kubernetes Service", "\(namespace)/\(name)")
        }
    }

    private func createCompanion(
        _ name: String, for service: JSON, _ port: JSON, _ request: KubernetesForward, _ record: Record
    ) async throws -> Int {
        let owner: JSON = [
            "apiVersion": "v1", "kind": "Service", "name": .string(request.service),
            "uid": service["metadata"]["uid"],
        ]
        let metadata: JSON = [
            "name": .string(name), "namespace": .string(request.namespace),
            "labels": ["app.kubernetes.io/managed-by": "dockair"], "ownerReferences": [owner],
        ]
        let target: JSON = ["port": port["port"], "targetPort": port["targetPort"], "protocol": "TCP"]
        var spec: JSON = ["type": "NodePort", "selector": service["spec"]["selector"], "ports": [target]]
        for key in ["publishNotReadyAddresses", "sessionAffinity", "sessionAffinityConfig"]
        where service["spec"][key] != .null {
            spec[key] = service["spec"][key]
        }
        let manifest: JSON = ["apiVersion": "v1", "kind": "Service", "metadata": metadata, "spec": spec]
        let args = ["create", "--filename=-", "--output=json"]
        let created = try JSON.decode(try await runtime.kubectl(args, try manifest.data(), record.id, record.root))
        guard let nodePort = created["spec"]["ports"].array.first?["nodePort"].int, nodePort > 0 else {
            throw APIError(502, "Kubernetes assigned no node port")
        }
        return Int(nodePort)
    }

    private func removeCompanion(_ name: String, _ namespace: String, _ record: Record) async throws {
        let args = ["delete", "service", name, "--namespace=" + namespace, "--ignore-not-found", "--wait=false"]
        _ = try await runtime.kubectl(args, nil, record.id, record.root)
    }
}
