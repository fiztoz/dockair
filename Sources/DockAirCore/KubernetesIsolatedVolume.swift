import ContainerAPIClient
import ContainerResource
import Foundation

struct IsolatedVolumeRuntime: Sendable {
    var create: @Sendable (String, String) async throws -> VolumeConfiguration
    var list: @Sendable () async throws -> [VolumeConfiguration]
    var delete: @Sendable (String) async throws -> Void

    static let apple = Self(
        create: { id, owner in
            try await ClientVolume.create(
                name: id, driverOpts: ["size": "1g"], labels: [IsolatedVolume.label: owner])
        },
        list: { try await ClientVolume.list() },
        delete: { try await ClientVolume.delete(name: $0) })
}

struct IsolatedVolume: Codable, Sendable, Equatable {
    static let label = "io.dockair.isolated-volume"
    let name: String
    let nonce: UUID
    var created: Date?
    var id: String { "dockair-disk-" + nonce.uuidString.lowercased() }

    func source(_ root: String) -> String { root + "/volumes/" + id + "/volume.img" }
    func owner(_ record: Kubernetes.Record) -> String { record.id + "." + nonce.uuidString.lowercased() }

    func matches(_ disk: VolumeConfiguration, _ record: Kubernetes.Record) -> Bool {
        disk.name == id && disk.creationDate == created && disk.labels[Self.label] == owner(record)
            && disk.driver == "local" && disk.format == "ext4" && disk.source == source(record.root)
            && disk.sizeInBytes == 1 << 30 && !disk.isAnonymous
    }

    func checkUnused(_ live: KubernetesRuntime.Inventory, except vm: String? = nil) throws {
        for (key, node) in live.nodes where key != vm {
            if node.mounts.contains(where: { $0.volumeName == id || $0.source == source(live.root) }) {
                throw conflict("isolated volume is already attached: " + name)
            }
        }
    }
}

extension Kubernetes {
    public enum VolumeAction: Sendable {
        case create(String)
        case list
        case delete(String)
    }

    public func isolatedVolume(_ name: String, action: VolumeAction) async throws -> String {
        try prepare(readOnly: true)
        guard let disks = runtime.volumeRuntime else { throw unsupported("isolated volumes") }
        let original = try record(name)
        if case .list = action {
            let live = try await runtime.inventory()
            guard live.root == original.root else { throw conflict("cluster runtime changed") }
            let native = try await disks.list()
            var rows = ["NAME\tSTATE\tNATIVE VOLUME"]
            for disk in (original.volumes ?? [:]).values.sorted(by: { $0.name < $1.name }) {
                let found = native.filter { $0.name == disk.id }
                let valid = found.count == 1 && disk.matches(found[0], original)
                let state = valid ? "verified" : (found.isEmpty ? "missing" : "unverified")
                rows.append("\(disk.name)\t\(state)\t\(disk.id)")
            }
            return rows.joined(separator: "\n")
        }
        return try await exclusive {
            var records = try load()
            let live = try await runtime.inventory()
            guard let record = records[name], record.uuid == original.uuid, record.isolated == nil,
                record.owned(live)
            else { throw conflict("expected an owned cluster without a pending isolated job") }
            var volumes = record.volumes ?? [:]
            let result: String
            switch action {
            case .list: throw invalid("unexpected list operation")
            case .create(let key):
                guard key.utf8.count <= 63, key.wholeMatch(of: /[a-z0-9](?:[a-z0-9-]*[a-z0-9])?/) != nil else {
                    throw invalid("use 1–63 lowercase letters, digits or internal hyphens for the volume name")
                }
                guard volumes[key] == nil else { throw conflict("isolated volume already recorded: " + key) }
                var disk = IsolatedVolume(name: key, nonce: UUID())
                guard try await !disks.list().contains(where: { $0.name == disk.id }) else {
                    throw conflict("native volume name collision")
                }
                // Save intent first. A lost reply must not authorize adoption or a second create.
                volumes[key] = disk
                records[name]?.volumes = volumes
                try save(records)
                let actual = try await disks.create(disk.id, disk.owner(record))
                disk.created = actual.creationDate
                guard disk.matches(actual, record) else { throw conflict("unexpected isolated volume configuration") }
                volumes[key] = disk
                result = "Created isolated volume " + key
            case .delete(let key):
                guard let disk = volumes[key], disk.name == key else { throw missing("isolated volume", key) }
                try disk.checkUnused(live)
                let found = try await disks.list().filter { $0.name == disk.id }
                if !found.isEmpty {
                    guard found.count == 1, disk.matches(found[0], record) else {
                        throw conflict("refusing to delete unverified volume: " + disk.id)
                    }
                    try await disks.delete(disk.id)
                    guard try await !disks.list().contains(where: { $0.name == disk.id }) else {
                        throw conflict("isolated volume removal not confirmed")
                    }
                }
                volumes[key] = nil
                result = "Removed isolated volume " + key
            }
            records[name]?.volumes = volumes.isEmpty ? nil : volumes
            try save(records)
            return result
        }
    }

    func verifyVolume(
        _ disk: IsolatedVolume, _ record: Record, _ live: KubernetesRuntime.Inventory, except vm: String? = nil
    ) async throws {
        guard let disks = runtime.volumeRuntime, record.volumes?[disk.name] == disk else {
            throw conflict("isolated volume receipt changed")
        }
        try disk.checkUnused(live, except: vm)
        let found = try await disks.list().filter { $0.name == disk.id }
        guard found.count == 1, disk.matches(found[0], record) else {
            throw conflict("missing or changed isolated volume: " + disk.name)
        }
    }

    func verifyMount(_ job: IsolatedPod, _ record: Record, _ live: KubernetesRuntime.Inventory) async throws {
        guard let mounts = live.nodes[job.vm]?.mounts else { throw conflict("isolated VM missing") }
        guard let disk = job.volume else {
            guard mounts.isEmpty else { throw conflict("unexpected isolated VM mount") }
            return
        }
        guard mounts.count == 1, let mount = mounts.first, mount.destination == "/data", mount.options.isEmpty,
            mount.type == .volume(name: disk.id, format: "ext4", cache: .on, sync: .fsync),
            mount.source == disk.source(record.root)
        else { throw conflict("isolated VM has an unexpected volume mount") }
        try await verifyVolume(disk, record, live, except: job.vm)
    }
}
