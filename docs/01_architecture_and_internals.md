# 01. Architecture & Internals of Apple Container

This document presents a comprehensive, low-level technical exploration of the **Apple Container** runtime (`apple/container`) and the underlying **Apple Containerization Framework** (`apple/containerization`).

---

## 1. Architectural Philosophy: The MicroVM-per-Container Paradigm

Traditional container engines on macOS (such as classic Docker Desktop, Colima, or Podman using QEMU/Lima) operate on a **Monolithic Shared-VM** model:
1. macOS starts a single Linux virtual machine allocating static resources (e.g., 4 vCPUs, 8 GB RAM).
2. Inside that single VM, a standard Linux kernel runs a container daemon (e.g., `dockerd`, `containerd`, or `crun`).
3. Individual containers run as isolated Linux namespaces (`cgroups`, `pid`, `mount`, `net`, `user`) inside that one shared kernel.

### The Problem with the Shared-VM Model
* **Resource Waste & Battery Drain**: The shared VM remains running even when no containers are active, continuously consuming memory and CPU wakeups.
* **Blast Radius & Security**: If a container escapes via a Linux kernel exploit (e.g., Dirty COW, `io_uring` privilege escalation), it compromises the entire Linux VM and all sibling containers.
* **Kernel Pollution**: Containers share the same kernel modules, sysctls, and network stack.

### The Apple Container Architecture: MicroVM-per-Container
Apple Container replaces the shared VM with **independent, hardware-isolated microVMs for every single container**.

```
+---------------------------------------------------------------------------------------------------+
|                                            macOS HOST                                             |
|                                                                                                   |
|  +---------------------------------------------------------------------------------------------+  |
|  |                                     container CLI (Swift)                                   |  |
|  +---------------------------------------------------------------------------------------------+  |
|                                                  | (Mach IPC / XPC)                               |
|  +---------------------------------------------------------------------------------------------+  |
|  |                                  container-apiserver Daemon                                 |  |
|  |                                                                                             |  |
|  |   +--------------------------+  +--------------------------+  +--------------------------+  |  |
|  |   |  container-core-images   |  |  container-network-vmnet |  |  container-runtime-linux |  |  |
|  |   |  - OCI Layer Store       |  |  - vmnet Framework      |  |  - VZ Instance Manager   |  |  |
|  |   |  - macOS Keychain Auth   |  |  - IP/DHCP & NAT         |  |  - Lifecycle Management  |  |  |
|  |   +--------------------------+  +--------------------------+  +--------------------------+  |  |
|  +---------------------------------------------------------------------------------------------+  |
|                         |                                                |                        |
|                         v                                                v                        |
|  +--------------------------------------------+    +--------------------------------------------+ |
|  |         MicroVM 1 (Web Service)            |    |          MicroVM 2 (Database)              | |
|  |                                            |    |                                            | |
|  |  +--------------------------------------+  |    |  +--------------------------------------+  | |
|  |  |             Linux Kernel             |  |    |  |             Linux Kernel             |  | |
|  |  +--------------------------------------+  |    |  +--------------------------------------+  | |
|  |  |  vminitd (Swift PID 1 Agent)         |  |    |  |  vminitd (Swift PID 1 Agent)         |  | |
|  |  |  [gRPC over virtio-vsock :1024]      |  |    |  |  [gRPC over virtio-vsock :1024]      |  | |
|  |  +--------------------------------------+  |    |  +--------------------------------------+  | |
|  |  |  Container Workload (Node.js/Nginx)  |  |    |  |  Container Workload (PostgreSQL)     |  | |
|  |  +--------------------------------------+  |    |  +--------------------------------------+  | |
|  |                                            |    |                                            | |
|  |  virtiofs Storage  |  Rosetta 2 Translation|    |  virtiofs Storage  |  Rosetta 2 Translation| |
|  |  virtio-net        |  virtio-console       |    |  virtio-net        |  virtio-console       | |
|  +--------------------------------------------+    +--------------------------------------------+ |
|  |       macOS Virtualization.framework       |    |       macOS Virtualization.framework       | |
+--+--------------------------------------------+----+--------------------------------------------+-+
|                                    Apple Silicon Hardware                                         |
+---------------------------------------------------------------------------------------------------+
```

---

## 2. Component Deep Dive

### 2.1. `container` CLI & `container-apiserver` (XPC Architecture)
The architecture is structured around Apple's native inter-process communication (IPC) technology: **XPC**.

1. **`container` CLI**: A Swift-based executable invoking XPC calls to request container lifecycle operations. It does not speak Docker REST API over HTTP/TCP; instead, it uses typed Swift/Objective-C protocols mapped over Mach ports.
2. **`container-apiserver`**: A background Launch Agent (`launchd` managed) activated via `container system start`. It acts as the orchestration controller, coordinating state across storage, networking, and virtual machine instances.
3. **Security Boundary**: The CLI can run unprivileged, while `container-apiserver` interacts with macOS system entitlements required for `Virtualization.framework` and `vmnet.framework`.

### 2.2. The Modular Plugin Subsystem
`container-apiserver` delegates specialized responsibilities to pluggable XPC helpers and library targets installed under `/usr/local/libexec/container/plugins/`:

* **`container-core-images`**:
  * Manages OCI image pulling, layer decompression, and local blob caching.
  * Interfaces with the **macOS Keychain** to retrieve and store registry credentials (supporting Docker Hub, GitHub Packages, AWS ECR, GCP Artifact Registry).
  * Assembles OCI root filesystems using APFS copy-on-write mechanisms.
* **`container-network-vmnet`**:
  * Manages virtual network interfaces using Apple's native `vmnet.framework`.
  * Configures virtual MAC addresses, DHCP leases, local NAT, and host port forwarding (in v1.5.0, the TCP port forwarder immediately closes the backend channel when a frontend disconnects, and bounds pre-connect buffering).
* **`container-runtime-linux.<container-id>`**:
  * For every running container, an isolated helper process is spawned.
  * Manages the lifecycle of the container's microVM, monitoring exit codes and forwarding I/O streams.
* **`ContainerK8s` (`container k8s` Plugin, v1.2.0–1.6.0)**:
  * Provisions turnkey local Kubernetes clusters inside lightweight Linux worker VMs (`LinuxWorker` / `WorkerProvisioner` protocol), supporting custom CNI manifests (`--cni` in v1.5.0), multi-worker clusters (v1.6.0), matching control-plane versions to node images, and sanitizing guest kubeconfig values (`GHSA-44v5-vx46-ghv6`) before merging with host `~/.kube/config`.

### 2.3. The Builder Subsystem (`apple/container-builder-shim`)
Image construction via `container build` is decoupled from individual app microVMs. Apple introduced a dedicated **BuildKit builder microVM** managed via `container builder`. As of v1.6.0, `container build` and `container builder` ship as CLI plugins (`#2298`), with the builder logic extracted into a reusable `ContainerBuild` library (`#2370`):
* **`apple/container-builder-shim` (`0.13.2` in v1.6.0; `0.13.1` in v1.5.0)**: An open-source Swift bridge that connects host CLI commands over vsock (default port `8088`) to an isolated BuildKit daemon (`buildkitd`) running inside its own microVM.
* **Independent Resource Allocation**: The builder microVM can be independently allocated vCPUs and RAM (e.g., `container builder start --cpus 4 --memory 8g`) so compilation loads do not impact running container services.
* **Build cache and client sessions**. The builder stores build cache on its disk. A build can request a client-supplied secret or SSH agent socket for a particular `RUN` instruction. The selected exporter determines where the output goes. [DockAir Buildx usage](BUILDKIT.md)

---

## 3. The `apple/containerization` Framework

`apple/containerization` (**v0.52.1** in Apple Container 1.6.0, up from **v0.47.0** in 1.5.0; upstream tags up to **0.53.0**) is the core open-source Swift package that abstracts hypervisors, OCI content stores, ext4 filesystems (`ContainerizationEXT4`), and container mechanics into clean Swift protocols. Default microVMs in v1.3.0–1.6.0 boot the **Kata Containers 3.32.0 debug kernel (`vmlinux-6.18.35-197-debug`)**. Containerization 0.47.0 and later (including the 0.52.1 pinned by 1.6.0) also include the fix for socket-forwarding hangs and shared `vminitd` I/O stalls (`apple/containerization#933`).

### Virtualization Backends
The framework abstracts the hypervisor through the `VirtualMachineManager` protocol:

```swift
public protocol VirtualMachineManager {
    func createVirtualMachine(configuration: VMConfiguration) throws -> VirtualMachineInstance
}

public protocol VirtualMachineInstance {
    func start() async throws
    func stop() async throws
    func signal(pid: Int32, signal: Int32) async throws
    func vsockConnect(port: UInt32) async throws -> VsockStream
}
```

* **macOS Implementation (`VZVirtualMachineManager`)**:
  * Implements the backend using macOS `Virtualization.framework`.
  * Configures `VZVirtualMachineConfiguration`, `VZLinuxBootLoader`, `VZVirtioFileSystemDeviceConfiguration`, and `VZVirtioNetworkDeviceConfiguration`.
* **Linux Implementation (`CloudHypervisorManager`)**:
  * Implements the backend for Linux systems using **Cloud-Hypervisor** (the Rust-based VMM backed by KVM).
  * Enables Swift developers to run the exact same containerization logic on Linux servers.

---

## 4. `vminitd`: The Swift-Based PID 1 Guest Agent

Inside each container's microVM, traditional Linux init systems (such as `systemd`, `sysvinit`, or `openrc`) and heavy helper daemons are completely absent. Instead, Apple engineered **`vminitd`**.

### Characteristics of `vminitd`
1. **Written in Swift**: Compiled natively using the **Swift Static Linux SDK** (fully static binary with zero external `.so` dependencies).
2. **Minimalist Footprint**: Binary size is only ~3 MB. It contains no shell, no coreutils, and no package manager.
3. **Direct Kernel Boot**: The Linux kernel boots with `init=/sbin/vminitd`.

```
Linux Kernel Boot
       │
       ▼
 ┌───────────────┐
 │   vminitd     │  (PID 1)
 └───────┬───────┘
         │
         ├─► 1. Mounts pseudofs (/proc, /sys, /dev, /dev/pts, /dev/shm)
         ├─► 2. Configures virtio-net eth0 & IP address
         ├─► 3. Establishes virtio-vsock listener on Port 1024
         ├─► 4. Registers Rosetta 2 binfmt_misc handler (if enabled)
         ├─► 5. Receives gRPC 'ExecProcess' request from macOS Host
         │
         ▼
 ┌───────────────┐
 │ OCI Workload  │  (App Process: e.g., nginx, node, python)
 └───────────────┘
```

### The Host-to-Guest Control Plane (`vsock` + gRPC)
* Communication between the macOS host (`container-runtime-linux`) and `vminitd` occurs over **`virtio-vsock`** (AF_VSOCK) on port **1024**.
* Over this private channel, host and guest exchange **gRPC** messages for:
  * `CreateContainer(ContainerSpec)`
  * `ExecProcess(ProcessSpec, stdin, stdout, stderr)`
  * `SignalProcess(pid, signal)`
  * `ResizeTTY(rows, cols)`
  * `GetContainerStats()`

Because communication is point-to-point over virtual hardware sockets (`vsock`), no container network ports are exposed to host management traffic.

---

## 5. Storage & Filesystem Subsystem

### 5.1. `virtiofs` Shared Filesystem
Apple Container uses **`virtiofs`** (`VZVirtioFileSystemDeviceConfiguration`) to expose filesystems from macOS APFS to the Linux guest.

* **Rootfs Mounting**: The root directory of the container image is mounted directly into the microVM via `virtiofs`.
* **Host Volume Mounts (`-v /path:/path`)**: Local Mac directories are shared into the container via dedicated `virtiofs` tags without network file sharing (like NFS or Samba) overhead.

### 5.2. APFS Copy-on-Write Layering
Instead of relying on Linux `overlayfs` inside the guest, Apple Container leverages macOS **APFS native Copy-on-Write (reflink/clonefile)**:
* When pulling an OCI image, layers are decompressed into the local content store (`~/Library/Containers/com.apple.container/...` or `/var/db/container`).
* Creating a new container clones the base rootfs using APFS instant directory cloning.
* Read/write layers are managed on the host APFS volume, delivering near-native NVMe read/write speeds.

### 5.3. Memory Management & Guest Page Cache Dynamics
Apple Container attaches a virtio memory balloon device (`VZVirtioTraditionalMemoryBalloonDeviceConfiguration`) to each microVM:
* **Static Allocation vs Dynamic Usage**: MicroVMs boot with an assigned memory limit (`--memory <size>`).
* **Guest Page Cache Retention**: Inside Linux, the kernel naturally utilizes free memory to cache file blocks and inode entries (`pagecache`). Because macOS `Virtualization.framework` does not force aggressive guest page eviction during runtime, a microVM's resident memory (RSS) will grow to its allocated limit during heavy disk I/O and remain held by the host process.
* **Instant Reclaim on Exit**: Unlike monolithic VMs that run persistently for days, ephemeral Apple Container microVMs terminate when their task finishes, immediately returning 100% of physical RAM to macOS unified memory.

---

## 6. Networking Subsystem & Service Discovery

Networking is managed through **`vmnet.framework`** and virtio network devices:

```
[ macOS Network Stack / Wi-Fi / Ethernet ]
                     │
                     ▼
          [ vmnet.framework Bridge/NAT ]
          (Default Subnet: 192.168.64.0/24)
           │                        │
           ├────────────────────────┼────────────────────────┐
           │                        │                        │
           ▼                        ▼                        ▼
  [ eth0 (MicroVM 1) ]     [ eth0 (MicroVM 2) ]     [ eth0 (MicroVM 3) ]
     192.168.64.2             192.168.64.3             192.168.64.4
```

* **Dedicated IP per Container**: Each microVM receives a distinct IP address on the internal `vmnet` subnet.
* **macOS 26 Tahoe Network Isolation**: macOS 26 introduces first-class container-to-container network isolation (`container network create <name>`), allowing user-defined subnets and bridging between microVMs without exposing ports to the host.
* **macOS Native DNS Integration (`/etc/resolver`) & Egress Resilience**:
  * Using `sudo container system dns create <domain>` (e.g., `test` or `opossum`), `container-apiserver` registers an authoritative DNS forwarder with macOS at `/etc/resolver/<domain>`.
  * The host Mac can resolve `<container-name>.<domain>` directly to the microVM's IP address without editing `/etc/hosts`.
  * In **v1.5.0**, container egress automatically recovers after macOS localhost DNS changes without dropping outbound connectivity.
  * In **v1.6.0**, a network attachment can carry DNS aliases (`alias=` inside `--network`, `#2390`), so a container is also resolvable under additional names on that network.

---

## 7. Rosetta 2 Linux Binary Emulation

One of the standout features of Apple Container on Apple Silicon is native **Rosetta 2 Linux translation**:

1. macOS exposes the Rosetta binary translation runtime to the Linux guest using `VZLinuxRosettaDirectoryShare`.
2. Inside the microVM, `vminitd` mounts the Rosetta share and registers Rosetta as the binary format handler in Linux:
   ```bash
   echo ':rosetta:M::\x7fELF\x02\x01\x01\x00\x00\x00\x00\x00\x00\x00\x00\x00\x02\x00\x3e\x00:\xff\xff\xff\xff\xff\xfe\xfe\x00\xff\xff\xff\xff\xff\xff\xff\xff\xfe\xff\xff\xff:/rosetta/rosetta:POCF' > /proc/sys/fs/binfmt_misc/register
   ```
3. When an `x86_64` (AMD64) Linux binary executes, the Linux kernel invokes the Rosetta JIT compiler on Apple Silicon hardware, providing **70–90% native performance**—vastly superior to QEMU software emulation.

---

## 8. Hardware Acceleration & GPU/Metal Boundary

A key architectural reality of the macOS `Virtualization.framework` is the **absence of native GPU/Metal passthrough to Linux guests**:
* **No Direct Metal Access**: Guest Linux kernels do not have access to Apple Silicon GPU registers or the Metal framework. Linux container runtimes cannot run CUDA, ROCm, or native Metal compute pipelines inside the microVM.
* **Apple Neural Engine (ANE)**: The ANE is not virtualized in `Virtualization.framework`; machine learning inference inside Linux containers executes strictly on ARM64 vCPUs using NEON/AMX instructions.
* **Host Sidecar Pattern**: For high-performance AI inference requiring Apple Silicon unified memory GPU/ANE acceleration, applications use a **Host Sidecar Proxy**: the container microVM delegates model inference calls over a `virtio-vsock` channel to a host-native Swift/MLX process running natively on macOS.

---

## 9. Security Architecture & Threat Model

| Security Dimension | Traditional Docker on macOS | Apple Container (v1.6.0) |
| :--- | :--- | :--- |
| **Isolation Boundary** | Linux Kernel Namespaces (`cgroups`, `chroot`) | **Hardware Virtualization (ARM EL2 Hypervisor)** |
| **Kernel Exploitation** | Compromises entire shared Linux VM | **Contained strictly within the single microVM** |
| **Host Privilege Level** | Often requires root helper daemon | **Rootless by default, unprivileged XPC** |
| **Credential Storage** | Plaintext JSON or Docker Desktop helper | **macOS Native Keychain Services (`https` default since v1.3)** |
| **Guest PID 1 Attack Surface** | Full `systemd` / shell / coreutils | **Static `vminitd` (no shell, no libc, no tools)** |
| **Host-Guest Communication** | Network TCP or Unix socket | **Hardware `virtio-vsock` via Mach IPC** |

### Upstream Security Hardening (v1.2.0 – v1.6.0)
* **v1.6.0 (`GHSA-vgrw-36j7-r93w`, `GHSA-fqxg-rrf3-358v`)**: Verifies that a registry returns the pinned digest when pulling an image by digest, and prevents `container build` from serving files outside the build context when a symlink is swapped during a read.
* **v1.5.0 (`GHSA-44v5-vx46-ghv6`)**: Sanitizes guest-supplied kubeconfig values in the `k8s` plugin before merging with host `~/.kube/config`.
* **v1.4.1 (`GHSA-4587-w9mm-xxvh`, `GHSA-rgqp-277h-gcwj`)**: Rejects symlink traversal for `oci-layout` and `index.json` during OCI image loads, and bounds `UnixType.init(path:)` to the exact `sockaddr_un.sun_path` buffer length.
* **v1.3.1 (`GHSA-x7pf-2jmj-pgcq`, `GHSA-f689-h8m7-3jp2`, `GHSA-r3h2-rgqf-9hv9`, `CVE-2026-65388`)**: Validates container/process identifiers, OCI descriptor digests, `WWW-Authenticate` realm hosts/schemes, and extended-attribute/filename lengths during layer unpacking.
* **v1.2.0 (`CVE-2026-64786`, `CVE-2026-64773`, `CVE-2026-64777`)**: Prevents bare-name `Config.Env` host environment leaks, bounds pre-connect TCP forwarder buffers, blocks build-context symlink escapes, and strips special permission bits on archive extraction.
