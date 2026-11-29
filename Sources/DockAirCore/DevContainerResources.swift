import Foundation

/// Apple Container's built-in VM size (`ContainerConfig`) when config.toml sets no `[container]` defaults.
let appleDefaultMemory: Int64 = 1 << 30
let appleDefaultCPUs: Int64 = 4

public struct VMSize: Sendable, Equatable {
    public var memory: Int64
    public var cpus: Int64
}

/// The smallest VM a Dev Container gets when nothing sets its size. Docker shares the engine's
/// memory with every container; Apple's 1 GiB stopped minikube (it needs 1800 MiB) and had the
/// guest kill `yarn` in the official TypeScript template.
let devContainerMinimumMemory: Int64 = 4 << 30

extension ContainerRuntime {
    public var defaultVMSize: VMSize { VMSize(memory: appleDefaultMemory, cpus: appleDefaultCPUs) }
}

/// A VM size DockAir chose for a container that set no limit. Nil fields keep Apple's default.
struct RequirementSize: Codable, Sendable, Equatable {
    var memory: Int64?
    var cpus: Int64?
    enum CodingKeys: String, CodingKey {
        case memory = "Memory"
        case cpus = "CPUs"
    }
}

/// `hostRequirements` from the `devcontainer.metadata` label that the Dev Containers CLI writes
/// on the image or container: one object, or an array merged from the image, its Features and
/// devcontainer.json. Like the CLI's merge, the largest stated minimum wins. Memory follows the
/// schema's `^\d+([tgmk]b)?$` with 1024-based units; storage and gpu do not size a VM.
func devContainerHostRequirements(_ labels: JSON) -> (memory: Int64?, cpus: Int64?) {
    guard let metadata = devContainerMetadata(labels) else { return (nil, nil) }
    let entries: [JSON]
    switch metadata {
    case .array(let values): entries = values
    case .object: entries = [metadata]
    default: return (nil, nil)
    }
    var memory: Int64?
    var cpus: Int64?
    for requirements in entries.map({ $0["hostRequirements"] }) {
        if requirements["cpus"].int > 0 { cpus = max(cpus ?? 0, requirements["cpus"].int) }
        if let bytes = requirementBytes(requirements["memory"].string) { memory = max(memory ?? 0, bytes) }
    }
    return (memory, cpus)
}

/// The Dev Containers CLI and VS Code label the containers they create, and the images they build
/// or pull carry the same label.
func devContainerMetadata(_ labels: JSON) -> JSON? {
    guard let text = labels["devcontainer.metadata"].optionalString,
        let metadata = try? JSON.decode(Data(text.utf8))
    else { return nil }
    switch metadata {
    case .array, .object: return metadata
    default: return nil
    }
}

private func requirementBytes(_ text: String) -> Int64? {
    let units: [String: Int64] = ["": 1, "kb": 1 << 10, "mb": 1 << 20, "gb": 1 << 30, "tb": 1 << 40]
    guard let match = text.wholeMatch(of: /(\d{1,15})([tgmk]b)?/), let count = Int64(match.output.1),
        let unit = units[String(match.output.2 ?? "")]
    else { return nil }
    let (bytes, overflow) = count.multipliedReportingOverflow(by: unit)
    return overflow ? .max : bytes
}

/// Docker ignores `hostRequirements` because its containers share all of the engine's memory.
/// A DockAir container is its own VM, so one without a limit would get the configured default
/// (1 GiB and 4 CPUs unless config.toml says otherwise) whatever its Dev Container needs. A Dev
/// Container without a limit gets at least `devContainerMinimumMemory`, more when its
/// `hostRequirements` ask, bounded by the Mac, with a create warning. An explicit `--memory` or
/// `--cpus` always wins, and nothing here shrinks the configured default.
func devContainerVMSize(
    _ config: JSON, defaults: VMSize = VMSize(memory: appleDefaultMemory, cpus: appleDefaultCPUs),
    physicalMemory: UInt64 = ProcessInfo.processInfo.physicalMemory,
    hostCPUs: Int = ProcessInfo.processInfo.activeProcessorCount
) -> (size: RequirementSize?, warning: String?) {
    let host = config["HostConfig"]
    guard devContainerMetadata(config["Labels"]) != nil else { return (nil, nil) }
    let (required, cpus) = devContainerHostRequirements(config["Labels"])
    let memory = max(required ?? 0, devContainerMinimumMemory)
    var size = RequirementSize()
    var capped = false
    if host["Memory"].int == 0, memory > defaults.memory {
        let limit = Int64(clamping: physicalMemory)
        if limit > defaults.memory { size.memory = min(memory, limit) }
        capped = memory > limit
    }
    if host["NanoCpus"].int == 0, let cpus, cpus > defaults.cpus {
        if Int64(hostCPUs) > defaults.cpus { size.cpus = min(cpus, Int64(hostCPUs)) }
        capped = capped || cpus > Int64(hostCPUs)
    }
    guard size != RequirementSize() else { return (nil, nil) }
    let memoryText = formatVMMemory(size.memory ?? defaults.memory)
    let cpuText = "\(size.cpus ?? defaults.cpus) CPUs"
    return (
        size,
        "DockAir sized this Dev Container's VM to \(memoryText) and \(cpuText)"
            + (capped ? ", capped at this Mac's capacity" : "")
            + ": Dev Containers get at least \(formatVMMemory(devContainerMinimumMemory)), more when hostRequirements ask."
            + " Without a limit Apple Container gives \(formatVMMemory(defaults.memory)) and \(defaults.cpus) CPUs;"
            + " set --memory or --cpus to choose a size"
    )
}

func formatVMMemory(_ bytes: Int64) -> String {
    bytes % (1 << 30) == 0 ? "\(bytes >> 30) GiB" : "\(bytes >> 20) MiB"
}
