import Foundation
import Network

/// A published TCP port belongs to the project supervisor for the lifetime of its VMs.
/// The listener and both halves of every forwarded connection run on the same serial queue.
final class ProjectPortPublisher: @unchecked Sendable {
    private let listener: NWListener
    private let guest: NWEndpoint
    private let queue = DispatchQueue(label: "dockair.project-port")
    private var active: [ObjectIdentifier: ProjectTCPRelay] = [:]
    private var stopped = false
    private(set) var port: UInt16 = 0

    private init(listener: NWListener, guest: NWEndpoint) {
        self.listener = listener
        self.guest = guest
    }

    static func start(hostIP: String, hostPort: UInt16, guestIP: String, guestPort: UInt16) throws
        -> ProjectPortPublisher
    {
        guard let local = IPv4Address(hostIP), let remote = IPv4Address(guestIP), guestPort != 0 else {
            throw Failure("expected IPv4 addresses and a nonzero target TCP port")
        }
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(local), port: .init(rawValue: hostPort)!)
        let listener = try NWListener(using: parameters)
        let publisher = ProjectPortPublisher(
            listener: listener, guest: .hostPort(host: .ipv4(remote), port: .init(rawValue: guestPort)!))
        let ready = DispatchSemaphore(value: 0)
        listener.newConnectionHandler = { [weak publisher] connection in
            guard let publisher else {
                connection.cancel()
                return
            }
            publisher.accept(connection)
        }
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready, .waiting, .failed, .cancelled: ready.signal()
            default: break
            }
        }
        listener.start(queue: publisher.queue)
        guard ready.wait(timeout: .now() + 10) == .success else {
            publisher.stop()
            throw Failure("timed out binding TCP port \(hostIP):\(hostPort)")
        }
        do {
            publisher.port = try publisher.queue.sync {
                switch listener.state {
                case .ready:
                    guard let selected = listener.port, selected.rawValue != 0 else {
                        throw Failure("missing bound port for \(hostIP):\(hostPort)")
                    }
                    return selected.rawValue
                case .failed(let error), .waiting(let error):
                    throw Failure("bind TCP \(hostIP):\(hostPort): \(error)")
                default: throw Failure("TCP listener was cancelled during startup")
                }
            }
            return publisher
        } catch {
            publisher.stop()
            throw error
        }
    }

    private func accept(_ inbound: NWConnection) {
        guard !stopped else {
            inbound.cancel()
            return
        }
        let options = NWProtocolTCP.Options()
        options.connectionTimeout = 10
        let outbound = NWConnection(to: guest, using: .init(tls: nil, tcp: options))
        let key = ObjectIdentifier(inbound)
        let relay = ProjectTCPRelay(inbound, outbound, queue: queue) { [weak self] in
            self?.active.removeValue(forKey: key)
        }
        active[key] = relay
        relay.start()
    }

    func stop() {
        queue.sync {
            guard !stopped else { return }
            stopped = true
            listener.cancel()
            for relay in Array(active.values) { relay.close() }
        }
    }
}

private final class ProjectTCPRelay: @unchecked Sendable {
    private let inbound: NWConnection
    private let outbound: NWConnection
    private let queue: DispatchQueue
    private let finished: @Sendable () -> Void
    private var closed = false
    private var finishedWrites = 0

    init(
        _ inbound: NWConnection, _ outbound: NWConnection, queue: DispatchQueue,
        finished: @escaping @Sendable () -> Void
    ) {
        self.inbound = inbound
        self.outbound = outbound
        self.queue = queue
        self.finished = finished
    }

    func start() {
        for connection in [inbound, outbound] {
            connection.stateUpdateHandler = { [weak self] state in
                // A TCP endpoint may enter .failed after its FINs cross while
                // receive() still holds unread bytes. Drain via I/O completions.
                if case .waiting = state { self?.close() }
            }
            connection.start(queue: queue)
        }
        copy(from: inbound, to: outbound)
        copy(from: outbound, to: inbound)
    }

    private func copy(from source: NWConnection, to destination: NWConnection) {
        source.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, eof, error in
            guard let self, !self.closed else { return }
            guard error == nil || data?.isEmpty == false else {
                self.close()
                return
            }
            // Wait for each write before requesting more input. A FIN travels in
            // its original direction and the reverse stream can finish independently.
            destination.send(
                content: data, contentContext: eof ? .finalMessage : .defaultMessage, isComplete: true,
                completion: .contentProcessed { [weak self] writeError in
                    guard let self, !self.closed else { return }
                    if error != nil || writeError != nil {
                        self.close()
                    } else if eof {
                        self.finishedWrites += 1
                        if self.finishedWrites == 2 { self.close() }
                    } else {
                        self.copy(from: source, to: destination)
                    }
                })
        }
    }

    func close() {
        guard !closed else { return }
        closed = true
        inbound.cancel()
        outbound.cancel()
        finished()
    }
}
