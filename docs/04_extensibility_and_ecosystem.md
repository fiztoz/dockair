# 04. Extensibility & Ecosystem

This document outlines how **Apple Container** and the **`apple/containerization` Framework** can be extended, integrated with existing developer toolchains, and evolved into advanced orchestration platforms.

---

## 1. Direct Programmatic Swift API Integration

The `apple/containerization` framework is distributed as a Swift package, allowing developers to embed microVM-isolated container execution directly into native macOS applications, developer tools, or server daemons.

### Architecture Example: Running a Container from Swift (v1.0.0 API)

```swift
import Foundation
import Containerization
import Virtualization

@main
struct AgentSandboxRunner {
    static func main() async throws {
        print("🚀 Initializing Apple Containerization VMM...")
        
        // 1. Configure container resources, mounts, and network
        let configuration = ContainerConfiguration(
            cpuCount: 2,
            memorySize: 512 * 1024 * 1024, // 512 MB
            mounts: [
                ContainerMount(
                    hostPath: "/Users/developer/scripts",
                    guestPath: "/workspace",
                    isReadOnly: true
                )
            ],
            networkConfiguration: .automatic
        )
        
        // 2. Instantiate isolated Linux microVM container
        let container = try Container(
            image: "docker.io/library/python:3.12-alpine",
            configuration: configuration
        )
        
        // 3. Cold boot dedicated microVM
        try await container.start()
        print("✅ MicroVM booted in < 500ms!")
        
        // 4. Execute untrusted script via vminitd gRPC vsock bridge
        let processResult = try await container.exec(
            command: "/usr/local/bin/python3",
            arguments: ["/workspace/untrusted_agent_code.py"]
        )
        
        print("🏁 Execution finished with exit code: \(processResult.exitCode)")
        for line in processResult.standardOutput {
            print("[Guest stdout]: \(line)")
        }
        
        // 5. Tear down microVM and immediately release memory
        try await container.stop()
    }
}
```

---

## 2. Writing Custom XPC Plugins for `container-apiserver`

`container-apiserver` discovers modular plugins in `/usr/local/libexec/container/plugins/` using macOS **Mach IPC / XPC protocols**.

Since **v1.6.0**, Apple itself uses the same extension model for the CLI: `container build` and `container builder` were extracted into a CLI plugin (`#2298`), backed by the reusable `ContainerBuild` library (`#2370`), alongside the existing `k8s` and `machine` plugins.

```
+-------------------------------------------------------------------------------+
|                             container-apiserver                               |
+-------------------------------------------------------------------------------+
         |                                |                                |
         | (XPC Service)                  | (XPC Service)                  | (XPC Service)
         ▼                                ▼                                ▼
┌──────────────────────┐        ┌──────────────────────┐        ┌──────────────────────┐
│ container-core-images│        │ container-network-   │        │ custom-security-     │
│ - OCI Pull/Push      │        │  vmnet               │        │  telemetry           │
│ - APFS Reflink Layer │        │ - Virtual Switch     │        │ - eBPF Audit Export  │
│ - Keychain Auth      │        │ - NAT / Port Forward │        │ - Threat Detection   │
└──────────────────────┘        └──────────────────────┘        └──────────────────────┘
```

### Potential Custom Plugins:
1. **Custom Storage Plugin (`container-storage-s3`)**: Mount remote S3 or distributed block stores directly into microVM root filesystems via `virtiofs`.
2. **Mesh Networking Plugin (`container-network-tailscale`)**: Automatically assign each container a dedicated Tailscale node IP on a private tailnet.
3. **Audit & Compliance Plugin (`container-telemetry-audit`)**: Stream all microVM process execution logs and socket connections to Datadog or OpenTelemetry collectors.

---

## 3. Docker Compatibility Shims (`docker.sock` Emulation)

Because vast portions of the software ecosystem depend on the standard Docker CLI and Docker Engine REST API, projects such as **DockAir** (shipped in this repository at v0.20.0, targeting Apple Container 1.6.x) build **gateways** on top of Apple Container:

```
┌────────────────────────────────────────────────────────┐
│  VS Code Dev Containers / Testcontainers / Docker CLI   │
└───────────────────────────┬────────────────────────────┘
                            │ (Speaks Docker REST API over ~/.dockair/docker.sock)
                            ▼
┌────────────────────────────────────────────────────────┐
│             DockAir Swift Gateway                      │
│   (Translates Docker API requests into XPC calls)       │
└───────────────────────────┬────────────────────────────┘
                            │ (XPC IPC)
                            ▼
┌────────────────────────────────────────────────────────┐
│                  container-apiserver                   │
└────────────────────────────────────────────────────────┘
```

* **Testcontainers Integration**: Allows automated test suites (verified with Node.js Testcontainers, Ryuk 0.14.0 cleanup, and Postgres/Redis on ext4 volumes) to spin up ephemeral microVMs seamlessly.
* **VS Code Dev Containers**: Allows Visual Studio Code and `@devcontainers/cli` to build, attach, and run remote development environments inside Apple Container microVMs.

---

## 4. Multi-Container Orchestration (Opossum, DockAir & Compose Bridges)

While Apple Container CLI focuses on individual microVM lifecycle, developers rely on orchestration tools or Docker API gateways to run `docker-compose.yaml` files across coordinated Apple Container instances.

### 4.1. Opossum: The Native Apple Container Orchestrator
**Opossum** (`suruseas/opossum`) is an open-source orchestrator developed specifically for Apple Container on macOS 26 (Tahoe):

```bash
# 1. Install Opossum via Homebrew
brew install suruseas/opossum/opossum

# 2. Register Opossum's local DNS domain with macOS
container system start
sudo container system dns create opossum

# 3. Launch any standard docker-compose.yml stack
opossum up -d

# 4. Monitor and inspect services
opossum ps
opossum logs -f

# 5. Tear down stack and release all microVM memory
opossum down
```

#### How Opossum Operates:
1. **Dependency Graph**: Parses `depends_on`, `ports`, and `volumes` in `docker-compose.yml`.
2. **DNS & Networking**: Attaches containers to user-defined `vmnet` subnets and registers each service name with the `opossum` domain (e.g. `postgres.opossum`, `api.opossum`).
3. **Volume Safety**: Converts shared named volumes into directory-based APFS `virtiofs` shares to avoid single-writer block device corruption across microVMs.

### 4.2. Additional Community Bridges
* **`DockAir` (this repository)**: Exposes a Docker Engine v1.41–1.45 socket so standard `docker compose up/down` works directly with CoreDNS service discovery, health dependency DAGs, and shared/ext4 volumes.
* **`Container-Compose` (`Mcrich23/Container-Compose`)**: Python/Swift-based Compose translator for local development stacks.
* **`Mocker` (`us/mocker`)**: A Docker CLI drop-in alias wrapper translating standard `docker` commands to `container` syntax.

---

## 5. Kubernetes Integration: Native `container k8s` & CRI

### 5.1. Built-in Turnkey Kubernetes (`container k8s` in v1.2.0 – v1.6.0)
Starting in **Apple Container 1.2.0** and expanded through **v1.6.0**, Apple ships a native Kubernetes cluster manager (`ContainerK8s` target / `k8s` plugin):
* **Instant Multi-Cluster Lifecycle**: `container k8s create [--name <cluster>] [--cpus <n>] [--memory <size>]` provisions lightweight Linux worker VMs (`LinuxWorker`), configures control-plane components matching the node image version (`#2271`), and sanitizes/merges the cluster context into `~/.kube/config` (`GHSA-44v5-vx46-ghv6`).
* **Custom CNI Support (v1.5.0)**: `container k8s create --cni <manifest.yaml>` allows deploying custom CNI plugins (e.g., Cilium, Calico, Flannel) using the node's configured `iptables` backend (`#2145`) alongside `--read-only-path` and `--masked-path` runtime primitives.
* **Multi-Worker Clusters (v1.6.0)**: `container k8s create --workers <n>` adds dedicated worker nodes next to the control plane (`#2276`); `container k8s load-image` loads into every node by default or into specific nodes with `--node`, and `--cni NONE` skips CNI installation so you can apply your own.
* **Direct Local Image Loading**: Images built locally with `container build` can be loaded directly into the cluster without pushing to an external registry.

### 5.2. Apple Container as a Kata-like MicroVM CRI Runtime
For pod-per-microVM isolation, a lightweight CRI shim (e.g., `cri-apple-container`) can also map Kubernetes **CRI (Container Runtime Interface)** gRPC calls so individual pods run as hardware-isolated microVMs rather than shared-kernel containers.

---

## 6. GUI Management: Orchard & Container Desktop

Native macOS desktop interfaces provide visual management for Apple Container:

* **Orchard (`andrew-waters/orchard`)**:
  * Visual management for Apple microVMs and local AI model sandboxes.
  * Real-time metrics: Live CPU, memory, and disk I/O graphs per microVM.
  * Menu Bar integration: One-click start/stop controls with zero battery drain when stopped.
* **Container Desktop (`PenningLabs/container-desktop`)**:
  * Native SwiftUI desktop application providing Docker Desktop-like ergonomics.
  * Comprehensive management for containers, OCI images, persistent volumes, and network bridges.
  * Integrated terminal shell embedding directly into running microVMs.

---

## 7. Cross-Platform Portability: Linux Cloud-Hypervisor Backend

The `apple/containerization` Swift package is not limited to macOS:
* On Linux, it switches the backend hypervisor implementation from `Virtualization.framework` to **`cloud-hypervisor`** with **KVM**.
* This enables Swift backend developers to build server-side Swift services on Linux clouds (AWS, GCP, Hetzner) that orchestrate lightweight microVMs with identical Swift APIs.

---

## 8. Hardware Acceleration: Host Metal & MLX Sidecar Architecture

Because macOS `Virtualization.framework` does not provide native GPU or Apple Neural Engine (ANE) passthrough to Linux guests, direct Metal compute is unavailable inside the microVM.

### The Host MLX / Metal Sidecar Proxy Pattern
To run hardware-accelerated AI models alongside sandboxed microVMs:

```
┌─────────────────────────────────────────────────────────┐
│                       macOS Host                        │
│                                                         │
│  +───────────────────────────────────────────────────+  │
│  | MLX Inference Server (Metal GPU / Apple Silicon)  |  │
│  |  - Python / C++ (mlx_lm.server / Ollama macOS)    |  │
│  |  - Listens on: 192.168.64.1:11434 / vsock         |  │
│  +───────────────────────────────────────────────────+  │
│                           ▲                             │
│                           │ (HTTP / gRPC vsock Stream)  │
│                           │                             │
│  +────────────────────────┼──────────────────────────+  │
│  | MicroVM Container      │                          |  │
│  |  - AI Agent Workload   │                          |  │
│  |  - curl / openai SDK ──┘                          |  │
│  |  - Untrusted Python Execution Sandbox             |  │
│  +───────────────────────────────────────────────────+  │
└─────────────────────────────────────────────────────────┘
```

1. **Host-Native Compute**: The ML model executes natively on macOS using Apple Silicon Unified Memory and the Metal GPU/ANE.
2. **Isolated MicroVM Agent**: The agent runs inside the disposable microVM, submitting prompts/tasks over `vsock` or the internal gateway IP.
3. **Best of Both Worlds**: Full hardware Metal GPU speed with zero risk of untrusted code compromising the host system.
