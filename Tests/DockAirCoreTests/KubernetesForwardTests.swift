import Darwin
import Foundation
import NIOCore
import NIOPosix
import Testing

@testable import DockAirCore

/// Sends back everything it received, but only once the client has finished sending.
private final class ReplyAfterEOF: ChannelInboundHandler {
    typealias InboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer
    private var received = ByteBuffer()
    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var bytes = unwrapInboundIn(data)
        received.writeBuffer(&bytes)
    }
    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        guard let event = event as? ChannelEvent, event == .inputClosed else { return }
        let channel = context.channel
        context.writeAndFlush(wrapOutboundOut(received)).whenComplete { _ in channel.close(promise: nil) }
    }
}

private struct Backend {
    let listener: any Channel
    let port: Int

    static func start(host: String = "127.0.0.1", port: Int = 0) async throws -> Backend {
        let listener = try await ServerBootstrap(group: .singletonMultiThreadedEventLoopGroup)
            .childChannelOption(ChannelOptions.allowRemoteHalfClosure, value: true)
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandler(ReplyAfterEOF())
                }
            }.bind(host: host, port: port).get()
        return Backend(listener: listener, port: try #require(listener.localAddress?.port))
    }
}

func connected(_ port: Int, receiveBuffer: Int32? = nil) throws -> Int32 {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    if var size = receiveBuffer {
        setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &size, socklen_t(MemoryLayout<Int32>.size))
    }
    var on: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
    var limit = timeval(tv_sec: 10, tv_usec: 0)
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
    var address = sockaddr_in()
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = UInt16(port).bigEndian
    address.sin_addr.s_addr = inet_addr("127.0.0.1")
    let result = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    guard result == 0 else {
        close(fd)
        throw POSIXError(.ECONNREFUSED)
    }
    return fd
}

/// Writes everything, half-closes, then reads the reply to the end, optionally starting late.
func exchange(_ port: Int, _ payload: Data, readAfter delay: TimeInterval = 0) async throws -> Data {
    try await withCheckedThrowingContinuation { continuation in
        DispatchQueue.global().async {
            continuation.resume(
                with: Result {
                    let fd = try connected(port, receiveBuffer: delay > 0 ? 8 << 10 : nil)
                    defer { close(fd) }
                    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
                    try? handle.write(contentsOf: payload)
                    shutdown(fd, SHUT_WR)
                    Thread.sleep(forTimeInterval: delay)
                    // A refused backend resets a client that has already sent data.
                    return (try? handle.readToEnd()) ?? Data()
                })
        }
    }
}

func refuses(_ port: Int) -> Bool {
    guard let fd = try? connected(port) else { return true }
    close(fd)
    return false
}

@Test func loopbackRelayKeepsHalfClosedConnectionsAndClosesOpenOnes() async throws {
    let backend = try await Backend.start()
    let relay = try await LoopbackRelay.start(port: 0, host: "127.0.0.1", targetPort: backend.port)
    let payload = Data((0..<(3 << 20)).map { UInt8(truncatingIfNeeded: $0 &* 31) })
    #expect(try await exchange(relay.port, payload) == payload)
    // The backend has replied and closed long before this client reads.
    for size in [100, 300, 500, 700, 900] {
        let part = payload.prefix(size << 10)
        #expect(try await exchange(relay.port, part, readAfter: 0.2).count == part.count)
    }
    let idle = try connected(relay.port)
    defer { close(idle) }
    await relay.stop()
    var byte: UInt8 = 0
    #expect(recv(idle, &byte, 1, 0) <= 0)
    #expect(refuses(relay.port))
    // The port must be usable again at once.
    let again = try await LoopbackRelay.start(port: relay.port, host: "127.0.0.1", targetPort: backend.port)
    #expect(try await exchange(again.port, Data("x".utf8)) == Data("x".utf8))
    await again.stop()
    try await backend.listener.close()
}

@Test func loopbackRelayReportsRefusalsAndNeverShadowsAnotherListener() async throws {
    let wildcard = try await Backend.start(host: "0.0.0.0")
    await #expect(throws: APIError.self) {
        try await LoopbackRelay.start(port: wildcard.port, host: "127.0.0.1", targetPort: 1)
    }
    try await wildcard.listener.close()
    let (refused, report) = AsyncStream.makeStream(of: Void.self)
    let relay = try await LoopbackRelay.start(port: 0, host: "127.0.0.1", targetPort: wildcard.port) { report.yield() }
    // Two connections: a refusal must not stop the listener.
    var refusals = refused.makeAsyncIterator()
    for _ in 0..<2 {
        #expect(try await exchange(relay.port, Data("x".utf8)).isEmpty)
        #expect(await refusals.next() != nil)
    }
    await relay.stop()
}

@Test func loopbackRelayReportsPersistentRefusalButCanStopDuringTheGracePeriod() async throws {
    let backend = try await Backend.start()
    let (failures, report) = AsyncStream.makeStream(of: Void.self)
    let short = try await LoopbackRelay.start(
        port: 0, host: "127.0.0.1", targetPort: backend.port, retryRefusedFor: .milliseconds(350)
    ) { report.yield() }
    let long = try await LoopbackRelay.start(
        port: 0, host: "127.0.0.1", targetPort: backend.port, retryRefusedFor: .seconds(10)
    ) { report.yield() }
    try await backend.listener.close()
    let fd = try connected(long.port)
    defer { close(fd) }
    #expect(try await exchange(short.port, Data("no backend".utf8)).isEmpty)
    await short.stop()
    await long.stop()
    report.finish()
    var count = 0
    for await _ in failures { count += 1 }
    #expect(count == 1, "Stopping the second relay must cancel its pending retry, not report a refusal")
}

private let clusterService: JSON = [
    "metadata": ["uid": "u-web"],
    "spec": [
        "type": "ClusterIP", "selector": ["app": "web"], "sessionAffinity": "None",
        "ports": [["port": 53, "protocol": "UDP"], ["port": 80, "targetPort": "http", "protocol": "TCP"]],
    ],
]

private struct ForwardSetup {
    let root: String
    let fixture = ClusterFixture()
    let backend: Backend
    var client: Kubernetes { fixture.client(root) }

    init() async throws {
        root = try temporaryDirectory()
        backend = try await Backend.start()
        _ = try await fixture.client(root).run(createDev)
        let nodePort: JSON = ["port": 80, "nodePort": .integer(Int64(backend.port)), "protocol": "TCP"]
        let direct: JSON = ["spec": ["type": "NodePort", "selector": ["app": "web"], "ports": [nodePort]]]
        let external: JSON = ["spec": ["type": "ClusterIP", "ports": [["port": 80, "protocol": "TCP"]]]]
        await fixture.serve(
            backend.port, ["default/direct": direct, "apps/web": clusterService, "default/external": external])
    }

    func open(_ service: String, _ namespace: String = "default", _ ports: String = ":80") async throws
        -> (task: Task<Void, any Error>, port: Int)
    {
        let request = try KubernetesForward(service: service, namespace: namespace, ports: ports)
        let (lines, line) = AsyncStream.makeStream(of: String.self)
        let client = client
        let task = Task {
            defer { line.finish() }
            try await client.forward("dev", request) { line.yield($0) }
        }
        guard let ready = await lines.first(where: { _ in true }) else {
            try await task.value
            throw APIError(500, "the forward ended before it was ready")
        }
        let port = ready.split(separator: " ")[0].split(separator: ":")[1]
        #expect(ready == "127.0.0.1:\(port) -> \(namespace)/\(service):80")
        return (task, Int(port) ?? 0)
    }

    func files() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: root + "/k8s").filter { $0.contains(".forward-") }
    }

    func finish() async throws {
        try? await backend.listener.close()
        try FileManager.default.removeItem(atPath: root)
    }
}

private func balancerService(_ first: Int, _ second: Int) -> JSON {
    let ports: JSON = [
        ["protocol": "TCP", "port": 80, "nodePort": .integer(Int64(first))],
        ["protocol": "TCP", "port": 443, "nodePort": .integer(Int64(second))],
    ]
    return [
        "metadata": ["namespace": "apps", "name": "web", "uid": .string(UUID().uuidString.lowercased())],
        "spec": ["type": "LoadBalancer", "ports": ports, "selector": ["app": "web"]],
    ]
}

private func openBalancer(_ client: Kubernetes) async throws -> (task: Task<Void, any Error>, ports: [Int]) {
    let (results, result) = AsyncStream.makeStream(of: [String].self)
    let task = Task {
        defer { result.finish() }
        try await client.loadBalancer("dev", service: "web", namespace: "apps", ephemeral: true) { result.yield($0) }
    }
    guard let mappings = await results.first(where: { _ in true }) else {
        try await task.value
        throw APIError(500, "load balancer ended before ready")
    }
    let ports = mappings.compactMap { Int($0.split(separator: " ")[0].split(separator: ":")[1]) }
    try #require(ports.count == 2 && ports[0] != ports[1])
    #expect(mappings == ["127.0.0.1:\(ports[0]) -> apps/web:80", "127.0.0.1:\(ports[1]) -> apps/web:443"])
    return (task, ports)
}

@Test func kubernetesLoadBalancerPinsServiceAcrossPorts() async throws {
    let setup = try await ForwardSetup()
    let second = try await Backend.start()
    let first = setup.backend.port
    let service = balancerService(first, second.port)
    await setup.fixture.serve(first, ["apps/web": service])
    let group = try await openBalancer(setup.client)
    defer { group.task.cancel() }
    for port in group.ports {
        #expect(try await exchange(port, Data([0, 255])) == Data([0, 255]))
    }
    let status = try await setup.client.run(.status("dev"))
    #expect(group.ports.allSatisfy { status.contains("Forward: 127.0.0.1:\($0) ") })
    // Same names and node ports, but a different UID: no traffic to the replacement.
    await setup.fixture.serve(first, ["apps/web": balancerService(first, second.port)])
    let reply = try? await exchange(group.ports[0], Data([1]))
    #expect(reply != Data([1]))
    try await eventually { group.ports.allSatisfy { refuses($0) } }
    await #expect(throws: APIError.self) { try await group.task.value }
    #expect(try setup.files().isEmpty)
    #expect(await setup.fixture.kubectlCalls.allSatisfy { $0[0] == "get" })
    try await second.listener.close()
    try await setup.finish()
}

@Test func kubernetesLoadBalancerClosesOnSpecChangeCancellationAndDeletion() async throws {
    let setup = try await ForwardSetup()
    let first = setup.backend.port
    var service = balancerService(first, first == 65535 ? first - 1 : first + 1)
    await setup.fixture.serve(first, ["apps/web": service])
    let idle = try await openBalancer(setup.client)
    defer { idle.task.cancel() }
    service["spec"]["selector"] = ["app": "other"]
    await setup.fixture.serve(first, ["apps/web": service])
    try await eventually { try setup.files().isEmpty }
    await #expect(throws: APIError.self) { try await idle.task.value }
    #expect(idle.ports.allSatisfy { refuses($0) })
    let cancelled = try await openBalancer(setup.client)
    cancelled.task.cancel()
    try await cancelled.task.value
    #expect(cancelled.ports.allSatisfy { refuses($0) })
    let deleted = try await openBalancer(setup.client)
    defer { deleted.task.cancel() }
    _ = try await setup.client.run(.delete("dev"))
    try await deleted.task.value
    #expect(deleted.ports.allSatisfy { refuses($0) })
    #expect(try setup.files().isEmpty)
    try await setup.finish()
}

@Test func kubernetesLoadBalancerMatchesUnprivilegedServicePort() async throws {
    let setup = try await ForwardSetup()
    let free = try await Backend.start()
    let host = free.port
    let node = setup.backend.port
    var service = balancerService(node, 30102)
    service["spec"]["ports"] = [["port": .integer(Int64(host)), "nodePort": .integer(Int64(node)), "protocol": "TCP"]]
    await setup.fixture.serve(node, ["apps/web": service])
    let client = setup.client
    let (opened, ready) = AsyncStream.makeStream(of: [String].self)
    try await free.listener.close()
    let task = Task {
        defer { ready.finish() }
        try await client.loadBalancer("dev", service: "web", namespace: "apps", ephemeral: false) { ready.yield($0) }
    }
    defer { task.cancel() }
    let mappings = await opened.first(where: { _ in true })
    try #require(mappings == ["127.0.0.1:\(host) -> apps/web:\(host)"])
    #expect(try await exchange(host, Data([42])) == Data([42]))
    task.cancel()
    try await task.value
    #expect(refuses(host))
    try await setup.finish()
}

@Test func kubernetesLoadBalancerRefusesUnsupportedServicesAndRollsBackBusyPort() async throws {
    let setup = try await ForwardSetup()
    let client = setup.client
    let valid = balancerService(30101, 30102)
    func reject(_ service: JSON, ephemeral: Bool = true) async throws {
        await setup.fixture.serve(setup.backend.port, ["apps/web": service])
        let task = Task {
            try await client.loadBalancer("dev", service: "web", namespace: "apps", ephemeral: ephemeral) { _ in
                Issue.record("unexpected LoadBalancer listener")
                withUnsafeCurrentTask { $0?.cancel() }
            }
        }
        await #expect(throws: APIError.self) { try await task.value }
        #expect(try setup.files().isEmpty)
    }
    try await reject(valid, ephemeral: false)
    let unsupported: [String: JSON] = [
        "type": "ClusterIP", "externalTrafficPolicy": "Local", "loadBalancerClass": "example.org/cloud",
        "selector": .null,
        "allocateLoadBalancerNodePorts": false, "loadBalancerSourceRanges": ["192.0.2.0/24"],
        "ports": [["port": 53, "nodePort": 30102, "protocol": "UDP"]],
    ]
    for (key, value) in unsupported {
        var service = valid
        service["spec"][key] = value
        try await reject(service)
    }
    var missing = valid
    missing["spec"]["ports"] = [["port": 8080, "protocol": "TCP"]]
    try await reject(missing)
    var deleting = valid
    deleting["metadata"]["deletionTimestamp"] = "2026-01-01T00:00:00Z"
    try await reject(deleting)
    var invalid = valid
    invalid["metadata"]["uid"] = .null
    try await reject(invalid)
    let free = try await Backend.start()
    var busy = valid
    busy["spec"]["ports"] = [
        ["port": .integer(Int64(free.port)), "nodePort": 30101, "protocol": "TCP"],
        ["port": .integer(Int64(setup.backend.port)), "nodePort": 30102, "protocol": "TCP"],
    ]
    try await free.listener.close()
    try await reject(busy, ephemeral: false)
    #expect(refuses(free.port))
    #expect(try await exchange(setup.backend.port, Data([42])) == Data([42]))
    try await setup.finish()
}

@Test func kubernetesForwardRelaysANodePortServiceWithoutChangingTheCluster() async throws {
    let setup = try await ForwardSetup()
    let (task, port) = try await setup.open("direct")
    #expect(try await exchange(port, Data("hello".utf8)) == Data("hello".utf8))
    #expect(try await setup.client.run(.status("dev")).hasSuffix("\nForward: 127.0.0.1:\(port) -> default/direct:80"))
    task.cancel()
    try await task.value
    #expect(refuses(port))
    #expect(try setup.files().isEmpty)
    #expect(try await !setup.client.run(.status("dev")).contains("Forward:"))
    #expect(await setup.fixture.kubectlCalls.allSatisfy { $0[0] == "get" })
    try await setup.finish()
}

/// The API allocates the NodePort before the node starts accepting connections.
@Test func kubernetesForwardKeepsTheFirstClientWhileTheTemporaryNodePortComesUp() async throws {
    let setup = try await ForwardSetup()
    let (task, port) = try await setup.open("web", "apps")
    try await setup.backend.listener.close()
    let fd = try connected(port)
    defer { close(fd) }
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
    let request = Data("first request".utf8)
    try handle.write(contentsOf: request)
    shutdown(fd, SHUT_WR)
    try await Task.sleep(for: .milliseconds(250))
    let backend = try await Backend.start(port: setup.backend.port)
    // This backend replies only after EOF. The original request must arrive exactly once.
    let reply = try? handle.readToEnd()
    task.cancel()
    try await task.value
    try await backend.listener.close()
    try await setup.finish()
    #expect(reply == request)
}

@Test func kubernetesForwardGivesAClusterIPServiceATemporaryNodePortTwin() async throws {
    let setup = try await ForwardSetup()
    let (task, port) = try await setup.open("web", "apps")
    #expect(try await exchange(port, Data("hello".utf8)) == Data("hello".utf8))
    let manifest = try #require(await setup.fixture.manifests.first)
    let name = manifest["metadata"]["name"].string
    #expect(name.hasPrefix("dockair-forward-") && name.count <= 63)
    #expect(manifest["metadata"]["namespace"] == "apps")
    let owner = try #require(manifest["metadata"]["ownerReferences"].array.first)
    #expect(owner == ["apiVersion": "v1", "kind": "Service", "name": "web", "uid": "u-web"])
    let spec: JSON = [
        "type": "NodePort", "selector": ["app": "web"], "sessionAffinity": "None",
        "ports": [["port": 80, "targetPort": "http", "protocol": "TCP"]],
    ]
    #expect(manifest["spec"] == spec)
    #expect(await setup.fixture.services["apps/" + name] != nil)
    task.cancel()
    try await task.value
    #expect(await setup.fixture.services["apps/" + name] == nil)
    #expect(await setup.fixture.services["apps/web"] == clusterService)
    try await setup.finish()
}

@Test func kubernetesDeleteClosesForwards() async throws {
    let setup = try await ForwardSetup()
    let first = try await setup.open("direct")
    let second = try await setup.open("web", "apps")
    // A refused deletion must leave them open.
    let live = try await setup.fixture.inventory()
    await setup.fixture.replace(.init(root: "/another"))
    await #expect(throws: APIError.self) { try await setup.client.run(.delete("dev")) }
    await setup.fixture.replace(live)
    #expect(try await exchange(first.port, Data("up".utf8)) == Data("up".utf8))
    #expect(try await setup.client.run(.delete("dev")) == "Deleted dev")
    #expect(refuses(first.port) && refuses(second.port))
    try await first.task.value
    try await second.task.value
    #expect(try FileManager.default.contentsOfDirectory(atPath: setup.root + "/k8s") == ["clusters.json"])
    try await setup.finish()
}

@Test func kubernetesFailedDeleteClosesForwardsButRemembersTheirServices() async throws {
    let setup = try await ForwardSetup()
    let first = try await setup.open("web", "apps")
    await setup.fixture.fail(.delete)
    await #expect(throws: APIError.self) { try await setup.client.run(.delete("dev")) }
    try await first.task.value
    #expect(refuses(first.port))
    #expect(await setup.fixture.services.count == 4)
    #expect(try setup.files().count == 1)
    #expect(try await !setup.client.run(.status("dev")).contains("Forward:"))
    let second = try await setup.open("direct")
    #expect(await setup.fixture.services.count == 3)
    #expect(try setup.files().count == 1)
    await setup.fixture.fail(.none)
    _ = try await setup.client.run(.delete("dev"))
    try await second.task.value
    #expect(try setup.files().isEmpty)
    try await setup.finish()
}

@Test func kubernetesDeleteWaitsForAForwardThatIsSlowToClose() async throws {
    let setup = try await ForwardSetup()
    let id = await setup.fixture.id
    let path = setup.root + "/k8s/" + id + ".forward-slow"
    let contents = #"{"namespace":"default","service":"direct","port":80,"hostPort":8080}"#
    try contents.write(toFile: path, atomically: true, encoding: .utf8)
    let fd = open(path, O_RDWR)
    try #require(fd >= 0 && flock(fd, LOCK_EX) == 0)
    #expect(try await setup.client.run(.status("dev")).contains("Forward: 127.0.0.1:8080 -> default/direct:80"))
    let deletion = Task { try await setup.client.run(.delete("dev")) }
    try await eventually { FileManager.default.fileExists(atPath: path + ".closing") }
    try await Task.sleep(for: .milliseconds(200))
    #expect(await setup.fixture.calls.count == 1)
    close(fd)
    #expect(try await deletion.value == "Deleted dev")
    #expect(try setup.files().isEmpty)
    try await setup.finish()
}

@Test func kubernetesStatusOmitsAForwardWhoseServiceIsStillBeingRemoved() async throws {
    let setup = try await ForwardSetup()
    let (gate, release) = AsyncStream.makeStream(of: Void.self)
    await setup.fixture.holdRemoval(gate)
    let (task, port) = try await setup.open("web", "apps")
    task.cancel()
    try await eventually { await setup.fixture.kubectlCalls.last?[0] == "delete" }
    #expect(refuses(port))
    #expect(try await !setup.client.run(.status("dev")).contains("Forward:"))
    release.finish()
    try await task.value
    #expect(try setup.files().isEmpty)
    try await setup.finish()
}

@Test func kubernetesForwardStopsWhenItsServiceIsGoneButNotWhenPodsAreNotReady() async throws {
    let setup = try await ForwardSetup()
    let (task, port) = try await setup.open("direct")
    try await setup.backend.listener.close()
    let before = await setup.fixture.kubectlCalls.count
    #expect(try await exchange(port, Data("x".utf8)).isEmpty)
    try await eventually { await setup.fixture.kubectlCalls.count > before }
    #expect(!refuses(port))
    await setup.fixture.serve(0, [:])
    try await eventually { refuses(port) }
    let result = await task.result
    #expect(String(describing: result).contains("default/direct no longer exists"))
    #expect(try setup.files().isEmpty)
    try await setup.finish()
}

/// The relay keeps the address it opened with, and the node can get another one when it starts again.
@Test func kubernetesForwardSaysThatTheClusterWasRestarted() async throws {
    let setup = try await ForwardSetup()
    let (task, port) = try await setup.open("direct")
    try await setup.backend.listener.close()
    var live = try await setup.fixture.inventory()
    await live.nodes[setup.fixture.id]?.address = "192.168.64.9"
    await setup.fixture.replace(live)
    #expect(try await exchange(port, Data("x".utf8)).isEmpty)
    try await eventually { refuses(port) }
    let result = await task.result
    #expect(String(describing: result).contains("cluster dev was restarted and has a new address"))
    #expect(try setup.files().isEmpty)
    try await setup.finish()
}

@Test func kubernetesForwardCleansUpAfterAKilledProcess() async throws {
    let setup = try await ForwardSetup()
    let id = await setup.fixture.id
    let left = setup.root + "/k8s/" + id + ".forward-dead"
    let contents = #"{"namespace":"apps","service":"web","port":80,"hostPort":8080,"companion":"dockair-forward-dead"}"#
    try contents.write(toFile: left, atomically: true, encoding: .utf8)
    await setup.fixture.serve(
        setup.backend.port, ["apps/web": clusterService, "apps/dockair-forward-dead": clusterService])
    #expect(try await !setup.client.run(.status("dev")).contains("Forward:"))
    let (task, _) = try await setup.open("web", "apps")
    #expect(!FileManager.default.fileExists(atPath: left))
    #expect(await setup.fixture.services["apps/dockair-forward-dead"] == nil)
    task.cancel()
    try await task.value
    #expect(await Array(setup.fixture.services.keys) == ["apps/web"])
    try await setup.finish()
}

@Test func kubernetesForwardRefusesWhatItCannotRelay() async throws {
    let setup = try await ForwardSetup()
    for ports in ["", ":", "0", "0:80", "80:", "80:0", "a:80", "-1:80", "1:2:3", "65536", "+80", ":80 "] {
        #expect(throws: APIError.self) { try KubernetesForward(service: "web", namespace: "default", ports: ports) }
    }
    #expect(throws: APIError.self) { try KubernetesForward(service: "--all", namespace: "default", ports: "80") }
    #expect(try KubernetesForward(service: "web", namespace: "default", ports: "80").hostPort == 80)
    for (service, namespace, ports) in [
        ("absent", "default", ":80"), ("direct", "default", ":81"), ("external", "default", ":80"),
        ("web", "apps", ":53"),
    ] {
        await #expect(throws: APIError.self) { try await setup.open(service, namespace, ports) }
    }
    #expect(await setup.fixture.manifests.isEmpty)
    // A taken port must not leave the twin behind.
    await #expect(throws: APIError.self) { try await setup.open("web", "apps", "\(setup.backend.port):80") }
    #expect(await setup.fixture.manifests.count == 1)
    #expect(await setup.fixture.services.count == 3)
    #expect(try setup.files().isEmpty)
    await setup.fixture.replace(.init(root: "/another"))
    await #expect(throws: APIError.self) { try await setup.open("direct") }
    try await setup.finish()
}
