# 07. Building a Foundation Wrapper for Apple Container: 100% Docker, BuildKit & Compose Compatibility

> **Proposal, not shipped guarantees.** The runnable **DockAir 0.21.0** implementation is available in this repository. See [implementation architecture](IMPLEMENTATION.md) and the [compatibility contract](COMPATIBILITY.md). DockAir 0.21.0 uses Swift and Apple’s public XPC clients (targeting Apple Container 1.7.x, the current upstream release), shipping Docker API v1.41–1.45, Buildx remote/Docker drivers, CoreDNS service discovery, shared/ext4 volume brokering, Compose recreation, Testcontainers (Node.js + Ryuk) and Dev Containers subsets. The checkout adds an opt-in [FSEvents-to-inotify guest mirror](../guest/README.md) and an [experimental memory balloon runtime](../runtime/balloon/README.md). The original 25 MiB live-worker goal is a longer-term research target. The host Metal/MLX sidecar remains proposed.

This document provides a comprehensive technical blueprint and architectural specification for building an open-source foundation platform (named **`DockAir`** / **`apple-container-bridge`**) that wraps around Apple Container (`apple/container` and `apple/containerization`).

The objective is to **eliminate all architectural weaknesses** and provide **100% drop-in compatibility** with the Docker ecosystem—including the Docker CLI, Docker Engine REST API, `/var/run/docker.sock`, `docker buildx` / BuildKit, and `docker compose`—while retaining Apple Container's **zero-idle battery drain**, **sub-second boot times**, and **hardware-level microVM isolation**.

---

## 1. High-Level Architecture Overview

```
+---------------------------------------------------------------------------------------------------+
|                                            macOS HOST                                             |
|                                                                                                   |
|   Standard Developer Tooling:                                                                     |
|   [ Docker CLI ]  [ docker compose ]  [ Testcontainers ]  [ VS Code Dev Containers ]  [ IntelliJ ]|
|          │                │                   │                       │                    │      |
|          └────────────────┴───────────────────┼───────────────────────┴────────────────────┘      |
|                                               ▼ (Speaks Docker REST API v1.45)                    |
|                         [ /var/run/docker.sock | ~/.docker/run/docker.sock ]                      |
|                                               │                                                   |
|  +--------------------------------------------┼------------------------------------------------+  |
|  | DOCKAIR FOUNDATION LAYER (Swift Daemon     )                                                |  |
|  |  +---------------------------------------------------------------------------------------+  |  |
|  |  | 1. Docker REST API Translation Gateway (HTTP Engine <-> XPC / Swift Containerization)  |  |  |
|  |  +---------------------------------------------------------------------------------------+  |  |
|  |  | 2. Multi-Container Orchestrator & Native DNS Engine (vmnet subnets & /etc/resolver)    |  |  |
|  |  +---------------------------------------------------------------------------------------+  |  |
|  |  | 3. Dynamic BuildKit MicroVM Proxy (apple/container-builder-shim on-demand routing)     |  |  |
|  |  +---------------------------------------------------------------------------------------+  |  |
|  |  | 4. Volume Brokering Subsystem (APFS virtiofs directory shares for multi-attach)        |  |  |
|  |  +---------------------------------------------------------------------------------------+  |  |
|  |  | 5. Host Metal / MLX AI Proxy (vsock bridge for Apple Silicon GPU inference)            |  |  |
|  |  +---------------------------------------------------------------------------------------+  |  |
|  |  | 6. FSEvents -> inotify File Sync Daemon (Live reload over virtio-vsock)                 |  |  |
|  |  +---------------------------------------------------------------------------------------+  |  |
|  |  | 7. Dynamic Memory Ballooning & Guest Page Cache Manager (VZMemoryBalloonDevice)         |  |  |
|  |  +---------------------------------------------------------------------------------------+  |  |
|  +--------------------------------------------┼------------------------------------------------+  |
|                                               │ (Mach IPC / Swift API)                            |
|                                               ▼                                                   |
|  +---------------------------------------------------------------------------------------------+  |
|  |                         Apple Container (container-apiserver)                               |  |
|  +---------------------------------------------------------------------------------------------+  |
|                         │                                                │                        |
|                         ▼                                                ▼                        |
|  +--------------------------------------------+    +--------------------------------------------+ |
|  |           App MicroVM (e.g. API)           |    |           App MicroVM (e.g. DB)            | |
|  |  - IP: 192.168.64.10                       |    |  - IP: 192.168.64.11                       | |
|  |  - DNS: api.project.local                  |    |  - DNS: db.project.local                   | |
|  |  - vsock: inotify & MLX GPU proxy          |    |  - Shared Volume: virtiofs APFS ref        | |
|  +--------------------------------------------+    +--------------------------------------------+ |
|  |                   macOS Virtualization.framework (Apple Silicon Hardware)                   | |
+--+---------------------------------------------------------------------------------------------+--+
```

---

## 2. Core Subsystems & Technical Implementations

### Subsystem 1: Docker REST API Translation Gateway (`/var/run/docker.sock`)

#### Problem Solved
Tools like Testcontainers, VS Code, and the standard Docker CLI expect an HTTP/REST server listening on a Unix domain socket.

#### Architecture & Implementation
The Gateway daemon creates a Unix socket at `/var/run/docker.sock` and implements the standard Docker Engine v1.45 API routes:

```
Endpoint                          Translation Action
─────────────────────────────────────────────────────────────────────────────
GET  /_ping                       Returns HTTP 200 "OK"
GET  /v1.45/version               Returns Docker-compatible Engine version payload
GET  /v1.45/containers/json       Translates to `container ls --format json`
POST /v1.45/containers/create     Translates to `container create` / Swift VZ config
POST /v1.45/containers/{id}/start Translates to `container start {id}`
POST /v1.45/containers/{id}/stop  Translates to `container stop {id}`
POST /v1.45/containers/{id}/exec  Establishes interactive gRPC vsock stream
GET  /v1.45/containers/{id}/logs  Streams stdout/stderr using Docker multiplex frame
POST /v1.45/build                 Routes build context to BuildKit microVM
```

#### Docker Multiplexed Stream Implementation (Swift)
Docker CLI expects binary stream frames with an 8-byte header: `[STREAM_TYPE, 0, 0, 0, SIZE_BYTES_BE]`.

```swift
// DockerStreamMuxer.swift
import Foundation

public enum DockerStreamType: UInt8 {
    case stdin = 0
    case stdout = 1
    case stderr = 2
}

public struct DockerStreamMuxer {
    public static func encodeFrame(type: DockerStreamType, payload: Data) -> Data {
        var header = Data(count: 8)
        header[0] = type.rawValue
        var size = UInt32(payload.count).bigEndian
        withUnsafeBytes(of: &size) { rawBytes in
            header.replaceSubrange(4..<8, with: rawBytes)
        }
        return header + payload
    }
}
```

---

### Subsystem 2: Multi-Container Networking & Embedded DNS Engine

#### Problem Solved
Apple Container gives each microVM an independent IP on `vmnet`, but lacks inter-container hostname resolution for Docker Compose service names (e.g., `web` -> `db`).

#### Architecture: The `vmnet` Embedded DNS Forwarder
1. The Foundation Gateway starts a lightweight DNS server on `192.168.64.1:53` (the `vmnet` host gateway IP).
2. When containers or compose stacks are created, the gateway registers:
   * `<service_name>` -> `<microVM_IP>` (e.g., `db` -> `192.168.64.11`)
   * `<service_name>.<project_name>.local` -> `<microVM_IP>`
   * `host.docker.internal` -> `192.168.64.1` (macOS host)
3. MicroVMs are booted with DNS configured to `nameserver 192.168.64.1`.
4. Any standard non-local lookup (e.g., `google.com`) is forwarded upstream to macOS system DNS.

```
                  ┌──────────────────────────────────────────────┐
                  │          MicroVM 1: Web App                  │
                  │  curl http://database:5432                   │
                  └──────────────────────┬───────────────────────┘
                                         │ DNS Query: "database"
                                         ▼
                  ┌──────────────────────────────────────────────┐
                  │ DockAir Embedded DNS (192.168.64.1:53)       │
                  │ Maps "database" -> 192.168.64.11             │
                  └──────────────────────┬───────────────────────┘
                                         │ Returns 192.168.64.11
                                         ▼
                  ┌──────────────────────────────────────────────┐
                  │ Direct TCP Connection: 192.168.64.11:5432    │
                  │ MicroVM 2: PostgreSQL Database               │
                  └──────────────────────────────────────────────┘
```

---

### Subsystem 3: Advanced Docker BuildKit MicroVM Daemon

#### Problem Solved
Standard `container build` only handles base OCI builds, missing advanced BuildKit syntax (`--mount=type=cache`, `--mount=type=secret`, `--mount=type=ssh`).

#### Architecture: On-Demand BuildKit MicroVM
1. The Foundation Gateway maintains an on-demand, ephemeral BuildKit microVM running official `moby/buildkit:latest`.
2. When the user or IDE executes `docker build` / `docker buildx build`:
   * The Gateway intercepts `POST /v1.45/build` or gRPC `POST /moby.buildkit.v1.Control/Session`.
   * It proxies the build context directly over `virtio-vsock` into the BuildKit microVM.
3. BuildKit performs the build utilizing native Apple Silicon hardware acceleration and Rosetta 2 translation for x86 targets.
4. The output OCI tarball is committed directly to Apple Container's local store (`container-core-images`).
5. The original design proposed suspending the builder after ten idle minutes. DockAir starts Apple’s shared builder on demand and keeps it available for later builds. [Builder lifecycle](BUILDKIT.md)

---

### Subsystem 4: Volume Brokering Subsystem (Multi-Container Concurrent VirtioFS Shares)

#### Problem Solved
Docker Compose and multi-service stacks frequently mount the same named volume into multiple containers (e.g. `shared-data:/var/www/uploads`). In raw Apple Container, named volumes backed by block/sparse disk images cannot be attached concurrently with write permissions to multiple microVMs.

#### Architecture: Host Directory Broker
1. DockAir intercepts `POST /v1.45/volumes/create` and volume mount specifications.
2. Instead of creating raw virtual disk images, DockAir allocates a host directory under `~/.dockair/volumes/<volume_name>` on APFS.
3. When containers start, DockAir attaches this directory as an independent `VZVirtioFileSystemDeviceConfiguration` share.
4. Multiple microVMs can read and write to the shared directory simultaneously with native APFS speed and zero disk-locking corruption.

---

### Subsystem 5: Host Metal & AI Accelerator Proxy Subsystem

#### Problem Solved
Linux containers running inside `Virtualization.framework` cannot access the Apple Silicon GPU or Neural Engine directly, causing AI models (PyTorch, llama.cpp, Ollama) to run on slow CPU.

#### Architecture: The vsock-to-Metal Bridge
1. DockAir embeds an accelerated AI inference server natively on macOS using Apple's **MLX** framework.
2. DockAir exposes an internal OpenAI-compatible REST/gRPC endpoint over `virtio-vsock` (Port 11434).
3. Containers running AI workloads route inference requests to `http://host.docker.internal:11434` or `/var/run/dockair/ai.sock`.
4. Inference runs on Apple Silicon unified memory at full GPU/ANE hardware speeds while the container application logic remains completely quarantined inside the microVM sandbox.

---

### Subsystem 6: High-Fidelity `FSEvents` -> `inotify` File Synchronization

#### Problem Solved
Live-reloading tools (Vite, Webpack, Nodemon, Cargo Watch) drop file change notifications when editing files on macOS host mounts over `virtiofs`.

#### Architecture: The vsock Event Bridge
```
macOS Host: Developer edits file in VS Code
    │
    ▼
macOS Kernel: FSEvents fires
    │
    ▼
DockAir Host Watcher (FSEventStreamCreate)
    │ (Encodes JSON: {"path": "/app/src/index.ts", "event": "MODIFY"})
    ▼
virtio-vsock Bridge (Port 4040)
    │
    ▼
Guest MicroVM: vminitd / dockair-guest-agent
    │ (Injects synthetic inotify / touch event on guest path)
    ▼
Linux Kernel inotify subsystem fires
    │
    ▼
Dev Server (Vite / Nodemon / Air) triggers instant hot reload (< 50ms)
```

---

### Subsystem 7: Dynamic Memory Ballooning & Resource Balancer

#### Problem Solved
Preventing memory accumulation and managing guest page cache when running 20+ microVMs concurrently.

#### Architecture
The stock Apple Container runtime is DockAir’s default. An opt-in runtime for networkless workloads attaches a `VZVirtioTraditionalMemoryBalloonDevice`, samples guest memory telemetry over vsock, and requests unused memory after a quiet period. When demand rises, the controller restores the boot allowance asynchronously. [Controller and recovery protocol](../runtime/balloon/README.md)

On the stock runtime with DockAir’s opt-in 16 KiB read-ahead guest, one worker measured 184.04 MiB cold and 256.47 MiB after 30 idle minutes following a 96 MiB allocation. It then verified another 96 MiB allocation without an OOM. These measurements give future runtime changes a baseline. [Warm worker measurement](IDLE_MEMORY.md#thirty-minute-hold-with-the-promoted-guest-on-stock-apple-container)

---

## 3. Project Directory Structure & Blueprint

```
dockair/
├── Package.swift                             # Swift Package Manager configuration
├── Sources/
│   ├── DockAirDaemon/                        # Docker REST API Server (/var/run/docker.sock)
│   │   ├── main.swift
│   │   ├── Router.swift                      # Docker Engine v1.45 HTTP router
│   │   ├── StreamMuxer.swift                 # Stdout/Stderr binary multiplexer
│   │   └── ContainerizationBridge.swift      # Bridge to apple/containerization APIs
│   ├── DockAirDNS/                           # Embedded vmnet DNS Server
│   │   ├── DNSServer.swift                   # UDP/53 DNS listener
│   │   └── HostRegistry.swift                # Dynamic container hostname table
│   ├── DockAirVolumeBroker/                  # Multi-container shared volume broker
│   │   ├── VolumeBroker.swift                # Allocates APFS host directory shares
│   │   └── VirtioFSManager.swift             # Configures VZVirtioFileSystem devices
│   ├── DockAirMetalSidecar/                  # Host Apple Silicon GPU AI Proxy
│   │   ├── MLXInferenceServer.swift          # Metal-accelerated inference backend
│   │   └── VsockAIBridge.swift               # Bridges container requests over vsock
│   ├── DockAirFSNotify/                      # FSEvents to inotify vsock bridge
│   │   ├── HostWatcher.swift                 # macOS FSEvents listener
│   │   └── VsockNotifier.swift               # vsock client
│   ├── DockAirBuildKit/                      # BuildKit MicroVM manager
│   │   ├── BuildKitProxy.swift               # Routes to apple/container-builder-shim
│   │   └── ImageImporter.swift
│   └── DockAirCLI/                           # User-facing control CLI (`dockair start/stop`)
│       └── CLI.swift
├── Guest/
│   └── dockair-guest-agent/                  # Lightweight static Swift agent running in microVM
│       └── main.swift                        # Receives vsock inotify triggers
└── Tests/
    ├── TestcontainersTests/                  # Integration test suite against Testcontainers
    └── ComposeTests/                         # Multi-container compose verification
```

---

## 4. Verification Matrix for the Foundation Wrapper

Once implemented, the Foundation Wrapper enables standard Docker workflows without modifying existing scripts:

```bash
# 1. Start the DockAir Foundation Gateway
dockair start

# 2. Standard Docker CLI works out-of-the-box
export DOCKER_HOST="unix:///var/run/docker.sock"
docker ps
docker run -d --name web -p 8080:80 nginx:alpine
docker logs -f web

# 3. Native Docker Compose works transparently
docker compose up -d
# -> Embedded DNS resolves inter-container names automatically!

# 4. Advanced Docker Buildx works with cache mounts
docker buildx build --load -t my-app:latest .

# 5. Testcontainers test suites in Java/Go/Python execute without errors!
mvn test
pytest tests/
```

---

## 5. Summary of Architectural Achievements

| Capability | Raw Apple Container | With DockAir Foundation Wrapper |
| :--- | :--- | :--- |
| **`/var/run/docker.sock`** | ❌ None (XPC only) | **✅ 100% Docker Engine v1.45 REST API** |
| **`docker compose`** | ❌ No native support | **✅ Full support with dynamic inter-container DNS** |
| **`Testcontainers`** | ❌ Incompatible | **✅ 100% Compatible** |
| **Advanced BuildKit** | ❌ Standard OCI only | **✅ Full BuildKit syntax via on-demand microVM** |
| **Named Volume Multi-Attach** | ❌ Block-level single-writer lock | **✅ APFS directory virtiofs broker (concurrent RW)** |
| **AI / GPU Acceleration** | ❌ CPU only (No Metal in guest) | **✅ Full Apple Silicon Metal/ANE speed (vsock proxy)**|
| **File Watching (`inotify`)** | ⚠️ Occasional virtiofs lag | **✅ Sub-50ms FSEvents vsock bridge** |
| **Multi-VM Memory Scaling** | One VZ worker per running container | Stock Apple runtime by default, experimental balloon control for networkless workloads |
| **Security Isolation** | **✅ Hardware ARM EL2 VM** | **✅ Hardware ARM EL2 VM (Preserved!)** |
