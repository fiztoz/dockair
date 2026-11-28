import Foundation
import Testing

@testable import DockAirCore

@Test(
    .enabled(
        if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil
            && ProcessInfo.processInfo.environment["DOCKAIR_TEST_DOCKER_DRIVER_RUN"] == "1"))
func nativeDockerDriverExecutesBothPlatformBuildSteps() async throws {
    let runtime = try await NativeRuntime()
    let baseline = try await capturePhase2Profile(runtime)
    let initial = try #require(baseline.containers["buildkit"], "Configure the managed Apple builder first")
    try #require(["running", "stopped"].contains(initial))
    let configuration = try await runtime.container("buildkit")["configuration"]
    print(
        "Managed worker: \(configuration["image"]["reference"].string), rosetta=\(configuration["rosetta"].bool), \(initial)"
    )
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
    let binary =
        ProcessInfo.processInfo.environment["DOCKAIR_TEST_BINARY"] ?? root.appendingPathComponent("bin/dockair").path
    _ = try await ProcessRunner(binary: "/usr/bin/codesign").checked(["--verify", "--strict", binary])
    let directory = try temporaryDirectory()
    let context = directory + "/context"
    let socket = directory + "/docker.sock"
    let token = newID()
    let owner = "test.dockair.platform-run"
    let tag = "dockair.invalid/driver-run-\(token.prefix(16)):proof"
    try #require(!baseline.images.contains { $0.hasPrefix(tag + "|") })
    try privateDirectory(context)
    let source = """
        package main
        import ("fmt"; "os"; "runtime"; "strings"; "syscall")
        func read(path string) string {
            data, err := os.ReadFile(path)
            if err != nil { panic(err) }
            return string(data)
        }
        func main() {
            if len(os.Args) == 2 && os.Args[1] == "build" {
                proof := read("/invocation") + " " + runtime.GOARCH + " " + read("/proc/sys/kernel/random/uuid")
                if err := os.WriteFile("/proof", []byte(proof), 0644); err != nil { panic(err) }
                fmt.Print("build-receipt ", proof)
                return
            }
            var info syscall.Utsname
            if err := syscall.Uname(&info); err != nil { panic(err) }
            var machine []byte
            for _, c := range info.Machine { if c == 0 { break }; machine = append(machine, byte(c)) }
            fmt.Println(strings.TrimSpace(read("/proof")), runtime.GOARCH, string(machine))
        }
        """
    try await compileLinuxProbes(source, directory: directory, context: context)
    try Data(token.utf8).write(to: URL(fileURLWithPath: context + "/invocation"))
    let dockerfile = """
        FROM scratch AS execute
        ARG TARGETARCH
        COPY probe-$TARGETARCH /probe
        COPY invocation /invocation
        RUN ["/probe", "build"]
        FROM scratch
        COPY --from=execute /proof /proof
        COPY --from=execute /probe /probe
        LABEL \(owner)="\(token)"
        ENTRYPOINT ["/probe"]

        """
    try Data(dockerfile.utf8).write(to: URL(fileURLWithPath: context + "/Dockerfile"))
    let docker = try isolatedBuildxClient(directory: directory, socket: socket)
    var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("DOCKAIR_") }
    environment["DOCKAIR_DEFAULT_NETWORK_ANCHOR"] = "0"
    let cli = ProcessRunner(binary: binary, environment: environment)
    let endpoint = ["--socket", socket, "--data-dir", directory + "/state"]
    func cleanup() async throws {
        var failures: [String] = []
        do {
            let selected = try await docker.checked([
                "ps", "--no-trunc", "-aq", "--filter", "label=" + owner + "=" + token,
            ])
            for id in String(decoding: selected, as: UTF8.self).split(whereSeparator: \.isWhitespace) {
                _ = try await docker.checked(["rm", "--force", String(id)], timeout: .seconds(45))
            }
        } catch { failures.append("remove fixture containers: \(error)") }
        do { _ = try await cli.checked(["stop"] + endpoint) } catch {
            failures.append("stop fixture gateway: \(error)")
        }
        do {
            for row in try await runtime.images() {
                let key = row["buildReference"].string
                let digest = row["configuration"]["descriptor"]["digest"].string
                guard key == tag || key == "untagged@" + digest,
                    !baseline.images.contains(try phase2ImageIdentity(image: row)),
                    imageVariant(row)?["config"]["config"]["Labels"][owner].string == token
                else { continue }
                try await runtime.untagImage(key)
            }
        } catch { failures.append("remove fixture image: \(error)") }
        if initial == "stopped", containerState(try await runtime.container("buildkit")) == "running" {
            try await runtime.stop("buildkit", seconds: 10, signal: nil)
        }
        let current = try await runtime.container("buildkit")["configuration"]
        try #require(current == configuration, "Managed builder configuration changed")
        let after = try await capturePhase2Profile(runtime)
        try #require(after == baseline && failures.isEmpty, "Cleanup at \(directory): \(failures)")
    }
    _ = try await cli.checked(["start"] + endpoint)
    do {
        let info = try await docker.checked(["buildx", "inspect", "--bootstrap"], timeout: .seconds(90))
        let lines = String(decoding: info, as: UTF8.self).split(separator: "\n").map {
            $0.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        }
        try #require(lines.contains("Driver: docker"))
        print(try #require(lines.first { $0.hasPrefix("Platforms:") }))
        let built = try await docker.run(
            [
                "buildx", "build", "--platform", "linux/arm64,linux/amd64", "--network=none", "--no-cache",
                "--progress=plain", "--load", "--tag", tag, context,
            ], timeout: .seconds(180))
        let transcript = built.stdout + built.stderr
        try transcript.write(to: URL(fileURLWithPath: directory + "/build.log"))
        try #require(built.code == 0, "\(String(decoding: transcript.suffix(4096), as: UTF8.self))")
        let log = String(decoding: transcript, as: UTF8.self)
        let image = try await runtime.image(tag)
        var receipts = Set<UUID>()
        for arch in ["arm64", "amd64"] {
            let platform = "linux/" + arch
            try #require(imageVariant(image, platform: platform)?["config"]["config"]["Labels"][owner].string == token)
            let ran = try await docker.checked(
                [
                    "run", "--pull=never", "--platform", platform, "--network=none", "--memory=256m", "--cpus=1",
                    "--label", owner + "=" + token, tag,
                ], timeout: .seconds(90))
            let receipt = String(decoding: ran, as: UTF8.self).split(whereSeparator: \.isWhitespace).map(String.init)
            let machine = arch == "arm64" ? "aarch64" : "x86_64"
            try #require(receipt.count == 5 && receipt[0] == token && receipt[1] == arch)
            try #require(receipt[3] == arch && receipt[4] == machine)
            let uuid = try #require(UUID(uuidString: receipt[2]))
            let buildReceipt = "build-receipt " + receipt.prefix(3).joined(separator: " ")
            try #require(log.split(separator: "\n").contains { $0.hasSuffix(buildReceipt) })
            let distinct = receipts.insert(uuid).inserted
            try #require(distinct)
            print("\(tag) built and ran \(platform), retained build UUID \(uuid), runtime uname.machine=\(machine)")
        }
    } catch {
        print("Retained managed Docker driver fixture and build diagnostics at " + directory)
        do { try await cleanup() } catch let failure { Issue.record("Managed worker cleanup failed: \(failure)") }
        throw error
    }
    try await cleanup()
    try FileManager.default.removeItem(atPath: directory)
}
