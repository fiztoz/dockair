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

# Check the status of the service, active microVMs, and plugins
container system status

# View detailed system info (kernel version, memory limits, hypervisor backend)
container system info

# Stop the background service and gracefully shut down all active microVMs
container system stop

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
# Or short alias:
container system property ls
```

---

## 3. Container Lifecycle Commands

### `container run`
Creates and starts a dedicated microVM running the specified container image.

```bash
container run [OPTIONS] IMAGE [COMMAND] [ARG...]
```

#### Common Options:
| Flag | Short | Description |
| :--- | :--- | :--- |
| `--detach` | `-d` | Run container in background and print microVM ID |
| `--name` | | Assign a custom name to the container |
| `--publish` | `-p` | Publish a container port to the host (`hostPort:containerPort`) |
| `--volume` | `-v` | Mount a host directory via `virtiofs` (`hostPath:containerPath[:ro]`) |
| `--env` | `-e` | Set environment variables (`KEY=value`) |
| `--env-file` | | Read environment variables from a file |
| `--cpus` | | Number of virtual CPUs to assign to the microVM (default: host cores or 2) |
| `--memory` | `-m` | Memory limit for the microVM (e.g., `512m`, `2g`, `4g`) |
| `--platform` | | Target platform (`linux/arm64`, `linux/amd64` for Rosetta translation) |
| `--rm` | | Automatically remove the container and tear down microVM upon exit |
| `--interactive`| `-i` | Keep STDIN open |
| `--tty` | `-t` | Allocate a pseudo-TTY (virtio-console) |
| `--workdir` | `-w` | Set working directory inside container |
| `--entrypoint` | | Overwrite the default ENTRYPOINT of the image |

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

### Container Inspection & Management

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

# Inspect low-level JSON configuration, IP address, and virtiofs mounts
container inspect web

# Stop a running container microVM
container stop web

# Start a stopped container
container start web

# Remove a stopped container (or use -f to force remove running container)
container rm web
```

---

## 4. Image Management (`container image` & `container build`)

Apple Container adheres to the **OCI Image Specification (v1.0+)**, allowing direct integration with Docker Hub, GitHub Packages, and private registries.

### Building Container Images
```bash
# Build an image from a Dockerfile in current directory
container build -t my-app:v1.0 .

# Build with build-time arguments
container build --build-arg NODE_ENV=production -t api-service:latest -f Dockerfile.prod .

# Build for x86_64 target
container build --platform linux/amd64 -t my-app:amd64 .
```

### Image Repository Operations
```bash
# Pull an image from Docker Hub or GHCR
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
Apple Container delegates complex multi-stage Dockerfile parsing and layer caching to a dedicated BuildKit microVM daemon connected via `apple/container-builder-shim`:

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

In addition to ephemeral microVM containers, Apple Container introduces **Container Machines**: persistent, full-featured Linux virtual environments equipped with `systemd`, package managers, and automatic host directory sharing.

```
+-------------------------------------------------------------------------------+
| macOS Host (Home: /Users/username)                                            |
|                                                                               |
|   container machine shell                                                     |
|            │                                                                  |
|            ▼                                                                  |
|   +------------------------------------------------------------------------+  |
|   | Container Machine (Persistent Linux VM)                                |  |
|   |  - PID 1: systemd                                                      |  |
|   |  - Ubuntu / Fedora / Debian Userspace                                  |  |
|   |  - Automatic virtiofs Mount: /Users/username -> /mnt/mac               |  |
|   |  - Persistent Ext4 / APFS virtual disk image                           |  |
|   |  - System Services: Docker, Podman, K3s, apt, dnf, systemctl            |  |
|   +------------------------------------------------------------------------+  |
+-------------------------------------------------------------------------------+
```

### Machine Commands:
```bash
# Initialize a new persistent Linux development machine (defaults to Ubuntu)
container machine init --name dev-box --cpus 4 --memory 8g

# Start the machine
container machine start dev-box

# Drop directly into an interactive SSH / terminal session
container machine shell dev-box

# Stop the persistent machine
container machine stop dev-box

# List all machines
container machine ls

# Delete the machine and reclaim virtual disk space
container machine rm dev-box
```

---

## 6. Network & Volume Management

### Network Management (`container network`)
On macOS 26 (Tahoe), Apple Container introduces isolated virtual switch management via `vmnet`:

```bash
# Create an isolated user-defined network bridge
container network create --subnet 192.168.100.0/24 my-network

# List all active virtual networks
container network ls

# Inspect network subnet, gateway IP, and connected microVMs
container network inspect my-network

# Run a container connected to a specific network
container run -d --name backend --network my-network nginx:alpine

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

## 7. File Locations & Declarative Configuration (`config.toml`)

In Apple Container v1.0.0+, system settings are managed declaratively in `~/.config/container/config.toml`.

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

### Production `~/.config/container/config.toml` Specification:
```toml
# Default settings for container microVMs
[container]
cpus = 2
memory = "2048M"
kernel = "/opt/container/kernel/vmlinux"

# Dedicated BuildKit builder settings
[build]
cpus = 4
memory = "4096M"
rosetta = true
image = "docker.io/moby/buildkit:latest"

# Local DNS domain for macOS /etc/resolver integration
[dns]
domain = "test"

# Network configuration defaults
[network]
default_subnet = "192.168.64.0/24"

# Image registry defaults and mirrors
[registry]
domain = "docker.io"
insecure = false

# Minimal Swift guest PID 1 agent image
[vminit]
image = "ghcr.io/apple/vminitd:latest"
```
