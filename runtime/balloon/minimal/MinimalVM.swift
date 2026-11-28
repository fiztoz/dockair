import Darwin
import Foundation
import Virtualization

private struct Failure: Error, CustomStringConvertible {
    let description: String
    init(_ message: String) { description = message }
}

/// A standalone VZ driver. The benchmark harness sends one line at a time.
/// Linux writes its own measurements directly onto stdout via its virtio console.
@main
enum MinimalVM {
    @MainActor
    private static func run(_ args: [String]) async throws {
        guard args.count >= 4, let boot = UInt64(args[3]), boot > 0, boot <= 16384 else {
            throw Failure("usage: minimal-vz KERNEL INITRAMFS WORKDIR BOOT_MIB [--workload-devices] [kernel arguments]")
        }
        let loader = VZLinuxBootLoader(kernelURL: URL(fileURLWithPath: args[0]))
        loader.initialRamdiskURL = URL(fileURLWithPath: args[1])
        var kernelArgs = args.dropFirst(4)
        let workloadDevices = kernelArgs.first == "--workload-devices"
        if workloadDevices { kernelArgs = kernelArgs.dropFirst() }
        loader.commandLine =
            (["console=hvc0", "tsc=reliable", "rdinit=/init", "quiet", "panic=-1"] + kernelArgs)
            .joined(separator: " ")
        let config = VZVirtualMachineConfiguration()
        config.cpuCount = 1
        config.memorySize = boot << 20
        config.bootLoader = loader
        let input = Pipe()
        let serial = VZVirtioConsoleDeviceSerialPortConfiguration()
        serial.attachment = VZFileHandleSerialPortAttachment(
            fileHandleForReading: input.fileHandleForReading, fileHandleForWriting: .standardOutput)
        config.serialPorts = [serial]
        config.memoryBalloonDevices = [VZVirtioTraditionalMemoryBalloonDeviceConfiguration()]
        // This private disk identifies the VM worker while it is alive. Its contents
        // are never mounted or used for paging. The initramfs is the whole guest.
        let disk = URL(fileURLWithPath: args[2], isDirectory: true).appendingPathComponent("witness.raw")
        let attachment = try VZDiskImageStorageDeviceAttachment(url: disk, readOnly: true)
        config.storageDevices = [VZVirtioBlockDeviceConfiguration(attachment: attachment)]
        if workloadDevices {
            config.entropyDevices = [VZVirtioEntropyDeviceConfiguration()]
            config.socketDevices = [VZVirtioSocketDeviceConfiguration()]
            let filesystem = VZVirtioFileSystemDeviceConfiguration(tag: "virtiofs")
            filesystem.share = VZMultipleDirectoryShare(directories: [:])
            config.directorySharingDevices = [filesystem]
            let extra = disk.deletingLastPathComponent().appendingPathComponent("workload.raw")
            let backing = try VZDiskImageStorageDeviceAttachment(url: extra, readOnly: false)
            config.storageDevices.append(VZVirtioBlockDeviceConfiguration(attachment: backing))
        }
        try config.validate()
        let vm = VZVirtualMachine(configuration: config)
        try await vm.start()
        do {
            let commands = AsyncStream<String> { continuation in
                DispatchQueue.global().async {
                    while let line = readLine() {
                        continuation.yield(line)
                    }
                    continuation.finish()
                }
            }
            for await line in commands {
                let fields = line.split(separator: " ")
                guard let cmd = fields.first else { continue }
                if cmd == "stop" {
                    break
                } else if cmd == "target" {
                    guard fields.count == 2, let mib = UInt64(fields[1]), mib > 0, mib <= boot,
                        let balloon = vm.memoryBalloonDevices.first as? VZVirtioTraditionalMemoryBalloonDevice
                    else { throw Failure("invalid balloon target or missing device") }
                    balloon.targetVirtualMachineMemorySize = mib << 20
                    let actual = balloon.targetVirtualMachineMemorySize >> 20
                    try FileHandle.standardOutput.write(
                        contentsOf: Data("{\"phase\":\"target\",\"targetMiB\":\(actual)}\n".utf8))
                } else if ["sample", "burst", "hold", "release"].contains(cmd) {
                    try input.fileHandleForWriting.write(contentsOf: Data((line + "\n").utf8))
                } else {
                    throw Failure("unrecognized driver command")
                }
            }
            if vm.canStop { try await vm.stop() }
        } catch {
            if vm.canStop { try? await vm.stop() }
            throw error
        }
    }

    static func main() async {
        do {
            try await run(Array(CommandLine.arguments.dropFirst()))
        } catch {
            FileHandle.standardError.write(Data("minimal-vz: \(error)\n".utf8))
            exit(1)
        }
    }
}
