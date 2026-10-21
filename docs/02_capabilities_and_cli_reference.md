# 02. Capabilities & CLI Reference Guide

This document provides a comprehensive reference manual for the `container` command-line interface, configuration options, storage layouts, and operational capabilities.

---

## 1. Installation & Environment Setup

### System Requirements
* **Operating System**: macOS Sonoma (14.0+) or macOS Sequoia (15.0+) / macOS 26+.
* **Architecture**: Apple Silicon (M1, M2, M3, M4 series) or Intel Mac with VT-x (Apple Silicon strongly recommended for Rosetta 2 Linux features).
* **Entitlements**: Uses macOS `com.apple.security.virtualization` entitlement.

### Installation Methods
```bash
# Option A: Install via Homebrew (Official Tap)
brew install apple/container/container

# Option B: Build from Source using Swift Package Manager
git clone https://github.com/apple/container.git
cd container
swift build -c release
sudo cp .build/release/container /usr/local/bin/
sudo cp -r .build/release/plugins/* /usr/local/libexec/container/plugins/
```

---

## 2. System Service Lifecycle & Configuration (`container system`)

Before running containers, the background orchestration daemon (`container-apiserver`) must be initialized.

### Core Service Control
```bash
# Start the Apple Container background service (registers with launchd)
container system start

# Check the status of the service, host, client, paths, and resources (enhanced in v1.4.1+)
container system status

# View detailed system info (kernel version, memory limits, hypervisor backend)
container system info

# Stop the background service and gracefully shut down all active microVMs
container system stop

# Clean up unused resources across the container system (added in v1.4.1+)
container clean

# Prune unused images, stopped containers, and build cache
container system prune -a
```

### Local DNS Management (`container system dns`)
Apple Container provides native macOS `/etc/resolver` integration for seamless name-based resolution of containers from the host Mac:

```bash
# Register a local DNS resolution domain (requires sudo to write /etc/resolver/<domain>)
sudo container system dns create test

# List all active system DNS domains
container system dns list

# Delete a registered DNS domain
sudo container system dns delete test
```

### System Properties (`container system property`)
> [!NOTE]
> In Apple Container v1.0.0+, the legacy `set`, `get`, and `clear` subcommands have been replaced by the declarative `~/.config/container/config.toml` file.

```bash
# View the current merged system configuration (defaults merged with config.toml)
container system property list
# Or short alias (supports --format json, without escaped forward slashes in v1.4.1+):
container system property ls --format json
```

---

## 3. Container Lifecycle Commands

### `container run` & `container create`
Creates and starts (`run`) or stages (`create`) a dedicated microVM running the specified container image. In **v1.5.0**, commands execute properly even when the image's `ENTRYPOINT` is empty. In **v1.6.0**, `--network` accepts DNS aliases (`--network <name>,alias=<dns-name>`, repeatable).

```bash
container run [OPTIONS] IMAGE [COMMAND] [ARG...]
container create [OPTIONS] IMAGE [COMMAND] [ARG...]
```

#### Common Options (v1.6.0):
| Flag | Short | Description |
| :--- | :--- | :--- |
| `--detach` | `-d` | Run container in background and print microVM ID |
| `--name` | | Assign a custom name to the container |
| `--publish` | `-p` | Publish a container port to the host (`[host-ip:]hostPort:containerPort[/protocol]`) |
| `--publish-socket` | | Forward a Unix domain socket between host and container (`host_path:container_path`; supports non-root since v1.1.0) |
| `--volume` | `-v` | Mount a host directory or volume via `virtiofs` (`hostPath:containerPath[:ro]`) |
| `--mount` | | Structured mount (`type=...,source=...,target=...,readonly`) |
| `--tmpfs` | | Mount a `tmpfs` filesystem at the given container path |
| `--shm-size` | | Size of `/dev/shm` (e.g., `64M`, `1G`) |
| `--env` | `-e` | Set environment variables (`KEY=value`, or `KEY` to inherit from host) |
| `--env-file` | | Read environment variables from a file |
| `--cpus` | `-c` | Number of virtual CPUs to allocate to the microVM |
| `--memory` | `-m` | Memory limit for the microVM (`1MiByte` granularity; `K`, `M`, `G`, `T`, `P` suffixes) |
| `--ulimit` | | Set process resource limits (`<type>=<soft>[:<hard>]`) |
| `--platform` | | Target platform (`linux/arm64`, `linux/amd64` for Rosetta translation) |
| `--rosetta` | | Explicitly enable Rosetta 2 inside the container |
| `--rm`, `--remove` | | Automatically remove the container and tear down microVM upon exit |
| `--interactive`| `-i` | Keep STDIN open |
| `--tty` | `-t` | Allocate a pseudo-TTY (`virtio-console`) |
| `--workdir`, `--cwd` | `-w` | Set working directory inside container |
| `--entrypoint` | | Overwrite the default `ENTRYPOINT` of the image |
| `--init` | | Run an init process inside the container that forwards signals and reaps zombies |
| `--init-image` | | Use a custom `vminitd` boot image instead of the system default |
| `--kernel` | `-k` | Set a custom guest Linux kernel binary path |
| `--kernel-arg` | | Append a raw boot argument to the kernel command line (repeatable) |
| `--cap-add` / `--cap-drop` | | Add or drop Linux capabilities (e.g., `CAP_NET_RAW`, `ALL`) |
| `--read-only` | | Mount the container's root filesystem read-only |
| `--read-only-path` | | *Experimental (v1.2+):* Mark additional container paths read-only (or `NONE` to clear defaults) |
| `--masked-path` | | *Experimental (v1.2+):* Mask paths inside the container (or `NONE` to clear defaults) |
| `--ssh` | | Forward host SSH agent socket into the container |
| `--virtualization` | | Expose nested virtualization capabilities to the container (v1.1+) |
| `--scheme` | | Registry connection scheme: `https` (default since v1.3.0) or `http` |

#### Examples:
```bash
# 1. Run an interactive Ubuntu shell
container run --rm -it ubuntu:latest /bin/bash

# 2. Run Nginx web server in the background with port mapping
container run -d --name web -p 8080:80 nginx:alpine

# 3. Run Postgres with volume mount and memory limit
container run -d \
  --name local-db \
  -e POSTGRES_PASSWORD=secret \
  -p 5432:5432 \
  -v $(pwd)/data:/var/lib/postgresql/data \
  --memory 2g \
  postgres:16-alpine

# 4. Run an x86_64 image using Rosetta 2 translation
container run --rm --platform linux/amd64 alpine uname -m
# Output: x86_64
```

---

### Container Inspection, File Copy & Export

```bash
# List all running containers (and their microVM IP addresses)
container ls

# List all containers including stopped ones
container ls -a

# View container logs (stdout/stderr)
container logs -f web

# View hypervisor and microVM boot logs (debugging guest kernel boot)
container logs --boot-logs web

# Execute an interactive command inside a running microVM
container exec -it web /bin/sh

# Copy files/directories between host and container (relative paths supported since v1.1.0)
container cp ./config.json web:/etc/app/config.json

# Export a live container's filesystem as a tar archive (added in v1.2.0)
container export web -o web-rootfs.tar

# Create a new image from a container's filesystem (added in v1.6.0; a running container is snapshotted first)
container commit web my-web:snapshot

# Inspect low-level JSON configuration, IP address, and virtiofs mounts
container inspect web

# Stop, start, or remove a container microVM
container stop web
container start web
container rm web
```

---

## 4. Image Management (`container image` & `container build`)

Apple Container adheres to the **OCI Image Specification (v1.0+)**, allowing direct integration with Docker Hub, GitHub Packages, and private registries.

### Building Container Images (`container build`)
Reads a `Dockerfile` (or falls back to `Containerfile`) and builds inside the isolated BuildKit builder VM:
```bash
# Build an image from a Dockerfile in current directory
container build -t my-app:v1.0 .

# Build with build-time arguments, secrets, and SSH agent forwarding (v1.2.0+)
container build \
  --build-arg NODE_ENV=production \
  --secret id=npmrc,src=$HOME/.npmrc \
  --ssh default \
  -t api-service:latest -f Dockerfile.prod .

# Build for x86_64 target or export to a local directory/tarball
container build --platform linux/amd64 -o type=tar,dest=./app.tar -t my-app:amd64 .
```

### Image Repository Operations
```bash
# Pull an image from Docker Hub or GHCR (uses https by default since v1.3.0)
container image pull redis:7-alpine

# List locally cached OCI images
container image ls

# Inspect image layers, manifest, and environment config
container image inspect redis:7-alpine

# Tag an image for a private registry
container image tag my-app:v1.0 ghcr.io/username/my-app:v1.0

# Push an image to remote registry (uses macOS Keychain credentials)
container image push ghcr.io/username/my-app:v1.0

# Delete a locally cached image
container image rm redis:7-alpine
```

### Dedicated Builder Management (`container builder`)
Apple Container delegates complex multi-stage Dockerfile parsing and layer caching to a dedicated BuildKit microVM daemon connected via `apple/container-builder-shim` (`0.13.2` in v1.6.0, `0.13.1` in v1.5.0; default vsock port `8088`). As of v1.6.0, `container build` and `container builder` are distributed as CLI plugins (`#2298`) with the build logic extracted into a `ContainerBuild` library (`#2370`); the commands themselves are unchanged:

```bash
# Start the background builder microVM with custom CPU and memory resources
container builder start --cpus 4 --memory 8g

# Check builder status, resource allocation, and active build tasks
container builder status

# Stop the builder daemon to release CPU and unified memory
container builder stop
```

---

## 5. Container Machines (`container machine`)

In addition to ephemeral microVM containers, Apple Container provides **Container Machines**: persistent, highly integrated Linux environments based on standard OCI images with automatic macOS user and `$HOME` directory sharing. Since **v1.3.0**, default `maskedPaths` and `readonlyPaths` are relaxed on container machines for broader system service compatibility.

```
+-------------------------------------------------------------------------------+
| macOS Host (Home: /Users/username)                                            |
|                                                                               |
|   container machine run -n dev                                                |
|            │                                                                  |
|            ▼                                                                  |
|   +------------------------------------------------------------------------+  |
|   | Container Machine (Persistent Linux VM)                                |  |
|   |  - Runs image init system (e.g. systemd)                               |  |
|   |  - Alpine / Ubuntu / Debian / Fedora Userspace                         |  |
|   |  - Automatic virtiofs Mount: /Users/username & host username mapped    |  |
|   |  - Relaxed maskedPaths / readonlyPaths (v1.3.0+) & nested virt (v1.1+) |  |
|   +------------------------------------------------------------------------+  |
+-------------------------------------------------------------------------------+
```

### Machine Commands:
```bash
# Create a new persistent Linux development machine from an OCI image
container machine create alpine:latest --name dev

# Override the machine account (v1.6.0; defaults to the host user): --user, --uid, --gid, --home
container machine create alpine:latest --name dev2 --user builder --home /home/builder

# Run a single command inside the machine (auto-boots if stopped)
container machine run -n dev whoami
container machine run -n dev pwd

# Open an interactive shell inside the machine
container machine run -n dev

# Stop, list, or remove machines
container machine stop dev
container machine ls
container machine rm dev
```

---

## 6. Turnkey Local Kubernetes (`container k8s`)

Introduced in **v1.2.0** and refined through **v1.6.0**, Apple Container includes a native `k8s` plugin (`ContainerK8s`) for provisioning lightweight local Kubernetes clusters in seconds. Clusters automatically configure `~/.kube/config` (with guest kubeconfig sanitization in v1.5.0) and can directly run images built with `container build`.

```bash
# Create a default cluster (named 'k8s-dev'; uses 1/4 host CPUs and RAM by default)
container k8s create

# Create a customized cluster with custom CPU/RAM and a custom CNI manifest (v1.5.0)
container k8s create --name staging --cpus 4 --memory 8g --cni ./custom-cni.yaml

# Create a cluster with a control plane and three dedicated worker nodes (v1.6.0)
container k8s create --name multi --workers 3

# Create a cluster without installing any CNI (v1.6.0; apply your own with kubectl afterwards)
container k8s create --name bare --cni NONE

# List all active Kubernetes clusters and their status
container k8s list

# Interact using standard kubectl
kubectl --context staging cluster-info
kubectl --context staging get nodes

# Delete a cluster when finished
container k8s delete --name staging
```

> [!NOTE]
> In **v1.5.0**, `container k8s start` was removed (`#2290`). To restart a stopped cluster node, delete the cluster (`container k8s delete`) and create it again (`container k8s create`).

---

## 7. Network & Volume Management

### Network Management (`container network`)
On macOS 26 (Tahoe), Apple Container introduces isolated virtual switch management via `vmnet`:

```bash
# Create an isolated user-defined network bridge
container network create --subnet 192.168.100.0/24 my-network

# List all active virtual networks
container network ls

# Inspect network subnet, gateway IP, and connected microVMs
container network inspect my-network

# Run a container connected to a specific network (with optional MAC/MTU)
container run -d --name backend --network my-network,mtu=1500 nginx:alpine

# Give the container additional DNS names on that network (v1.6.0)
container run -d --name api --network my-network,alias=api.test nginx:alpine

# Remove an unused network
container network rm my-network
```

### Volume Management (`container volume`)
Apple Container manages persistent storage volumes mapped into microVMs via `virtiofs` or sparse APFS disk images:

```bash
# Create a named persistent volume
container volume create db-data

# List existing volumes and sizes
container volume ls

# Inspect volume host path and mount configuration
container volume inspect db-data

# Run container mounting the named volume
container run -d -v db-data:/var/lib/postgresql/data postgres:16-alpine

# Remove a volume and delete its data
container volume rm db-data
```

> [!WARNING]
> **Named Volume Multi-Attach Limitation**: Named volumes backed by block/sparse images cannot be attached with read-write permissions to multiple running microVMs simultaneously. For shared multi-container data, mount a host directory share via `virtiofs` (`-v /path:/path`).

---

## 8. File Locations & Declarative Configuration (`config.toml`)

In Apple Container v1.0.0–1.6.0, system settings are managed declaratively in `~/.config/container/config.toml` and inspected via `container system property list`.

### File Locations:
```
~/.config/container/
├── config.toml                     # Declarative system configuration (v1.0.0+)
└── networks.json                   # Preserved network configurations and subnets

~/Library/Containers/com.apple.container/
├── Data/
│   ├── cache/                      # OCI layer cache & blob storage
│   ├── machines/                   # Persistent virtual machine disks
│   ├── volumes/                    # Named volume sparse disk images
│   └── logs/                       # API server and guest console logs

/usr/local/libexec/container/plugins/
├── container-core-images           # Image pull/push & Keychain XPC helper
├── container-network-vmnet         # vmnet networking XPC helper
└── container-runtime-linux         # VZ microVM runtime supervisor

~/Library/LaunchAgents/
└── com.apple.container.apiserver.plist # Launchd service definition
```

### Default v1.6.0 `~/.config/container/config.toml` Schema (`ContainerSystemConfig`):
```toml
# Dedicated BuildKit builder VM resources and shim image
[build]
cpus = 2
memory = "2048mb"
rosetta = true
image = "ghcr.io/apple/container-builder-shim/builder:0.13.2"

# Default per-container microVM resources
[container]
cpus = 4
memory = "1gb"

# Default DNS domain for macOS /etc/resolver integration
[dns]
domain = "test"

# Guest kernel binary path, download archive URL, and SHA-256 digest (Kata 3.32.0 debug)
[kernel]
binaryPath = "opt/kata/share/kata-containers/vmlinux-6.18.35-197-debug"
url = "https://github.com/kata-containers/kata-containers/releases/download/3.32.0/kata-static-3.32.0-arm64.tar.zst"
digest = "sha256:8736c054d9223974735394f822000823baef509e1c33405ec798240fa9b6e4b5"

# Network configuration defaults
[network]

# Default image registry domain
[registry]
domain = "docker.io"

# Minimal Swift guest PID 1 agent image (Containerization 0.52.1 in v1.6.0)
[vminit]
image = "ghcr.io/apple/containerization/vminit:0.52.1"

# Optional plugin-scoped sections: [plugin.<id>]
```
