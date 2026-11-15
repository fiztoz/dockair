# 09. Troubleshooting & Frequently Asked Questions (FAQ)

This document provides solutions for common errors, debugging techniques, performance tuning tips, and architectural FAQs when running **Apple Container** (`apple/container`) on Apple Silicon.

---

## 🛠 Top Troubleshooting Runbooks

### 1. Diagnosing Guest MicroVM Boot Failures & Kernel Panics

#### Symptom:
A container fails to start with `Error: Failed to boot microVM` or exits immediately with code 1.

#### Diagnosis:
Inspect the low-level Linux guest kernel boot logs and `vminitd` startup messages:
```bash
container logs --boot-logs <container-id-or-name>
```

#### Common Causes & Fixes:
1. **Invalid Architecture / Non-ARM64 Image**:
   * If running an `x86_64` (AMD64) image without Rosetta 2 enabled:
     ```bash
     # Verify Rosetta is active on host:
     arch -x86_64 /usr/bin/true
     # Run with explicit platform flag:
     container run --rm --platform linux/amd64 <image>
     ```
2. **Empty Image `ENTRYPOINT` (Fixed in v1.5.0)**:
   * Prior to **v1.5.0**, commands could fail to run when an image had an empty `ENTRYPOINT`. Upgrade to Apple Container **1.5.0+** (`#2296`; current release is **1.7.1**) or pass `--entrypoint` explicitly on older versions.
3. **Damaged Guest Kernel or Stale Resources**:
   * Clean unused resources (`container clean` added in v1.4.1+) or prune and restart the service:
     ```bash
     container clean
     container system prune -a
     container system start
     ```
   * **Known 1.6.0 caveat**: `container image prune` can treat an in-use infrastructure image as unused when it is stored under a different (aliased) reference than the one the running container uses, for example a short builder-image reference combined with `[registry] domain` (open upstream issue `#2030`). Avoid `container image prune --all` while the builder is running if you use such aliased references.
4. **`container build -q` Hangs (Open in 1.6.0 and 1.7.1)**:
   * Upstream `container build -q` / `--quiet` can hang indefinitely (`#2387`). Omit the flag and silence the output in your shell (`container build ... >/dev/null`) instead.

---

### 2. Container Killed with Exit Code 137 (OOM Killer)

#### Symptom:
A heavy compilation task, Node.js build, or database crashes abruptly with exit code **137**.

#### Explanation:
Exit code 137 indicates the Linux guest kernel Out-Of-Memory (OOM) killer terminated the process because it exceeded the microVM's assigned `--memory` limit.

#### Solutions:
1. **Increase Container Memory Limit**:
   ```bash
   container run -d --memory 4g --cpus 4 postgres:16-alpine
   ```
2. **Adjust Default Memory in `~/.config/container/config.toml`**:
   ```toml
   [container]
   memory = "4096M"
   cpus = 4
   ```
3. **Flush Guest Page Cache**:
   For long-running development microVMs where the Linux kernel caches heavy disk I/O:
   ```bash
   container exec <name> sh -c "sync && echo 3 > /proc/sys/vm/drop_caches"
   ```

---

### 3. Local DNS Lookup Failures (`*.test` or `*.opossum` not resolving)

#### Symptom:
`curl http://web.test` or `curl http://api.opossum:5000` returns `Could not resolve host`.

#### Diagnosis & Fix:
1. **Check `/etc/resolver/` Registration**:
   ```bash
   ls -la /etc/resolver/
   cat /etc/resolver/test 2>/dev/null || cat /etc/resolver/opossum 2>/dev/null
   ```
2. **Re-register the Domain Resolver**:
   ```bash
   sudo container system dns create test
   # Or for Opossum:
   sudo container system dns create opossum
   ```
3. **Flush macOS DNS Cache**:
   macOS `mDNSResponder` caches negative DNS responses aggressively. Flush it with:
   ```bash
   sudo dscacheutil -flushcache; sudo killall -HUP mDNSResponder
   ```

---

### 4. Rosetta 2 `binfmt_misc` ELF Registration Failure

#### Symptom:
Running an x86_64 binary inside an Apple Container microVM outputs `cannot execute binary file: Exec format error`.

#### Solution:
1. Ensure host Rosetta 2 is installed and license is accepted:
   ```bash
   softwareupdate --install-rosetta --agree-to-license
   ```
2. Enable Rosetta in `~/.config/container/config.toml`:
   ```toml
   [build]
   rosetta = true
   ```
3. Verify that the Rosetta share is mounted inside the microVM:
   ```bash
   container run --rm --platform linux/amd64 alpine cat /proc/sys/fs/binfmt_misc/rosetta
   # Output should indicate 'enabled'
   ```

---

### 5. Named Volume Multi-Attach Write Locking Conflicts

#### Symptom:
When starting two containers sharing a named volume (e.g. `web` and `worker`), the second container fails with `device or resource busy` or `volume lock held by another process`.

#### Root Cause:
Apple Container named volumes backed by block/sparse disk images cannot be attached with write permissions to multiple microVMs simultaneously due to block corruption risks.

#### Solution:
Convert the shared volume to a **host directory bind mount** via `virtiofs`:
```bash
# In docker-compose.yml or CLI:
mkdir -p $(pwd)/data/shared
container run -d --name web -v $(pwd)/data/shared:/app/data web-app
container run -d --name worker -v $(pwd)/data/shared:/app/data worker-app
```
`virtiofs` handles concurrent host directory read/write access seamlessly across multiple microVMs.

---

### 6. File Watching Delays & Missed `inotify` Events (Vite / Next.js / Nodemon)

#### Symptom:
Editing files on the host Mac in VS Code does not trigger immediate hot module reload (HMR) inside the container dev server.

#### Solutions:
1. **Enable Polling Mode**:
   ```bash
   container run -e CHOKIDAR_USEPOLLING=1 -e WATCHPACK_POLLING=true -v $(pwd):/app node-dev-server
   ```
2. **In Vite (`vite.config.ts`)**:
   ```typescript
   export default defineConfig({
     server: {
       watch: {
         usePolling: true,
         interval: 100,
       },
     },
   });
   ```
3. **Exclude Heavy Dependency Folders from Mounts**:
   Keep `node_modules` inside the microVM disk rather than syncing thousands of files over `virtiofs`:
   ```bash
   container run -v $(pwd):/app -v /app/node_modules my-node-app
   ```

---

### 7. Builder MicroVM Out of Memory or Disk Space

#### Symptom:
`container build` fails during heavy compilation with `buildkitd: no space left on device` or `connection reset by peer`.

#### Solution:
Tear down the builder microVM, re-size it, and prune old build cache:
```bash
# Stop active builder
container builder stop

# Prune old cached build layers
container system prune -a

# Restart builder with larger resources
container builder start --cpus 4 --memory 8g
```

---

## ❓ Frequently Asked Questions (FAQ)

### Q1: Can Apple Container completely replace Docker Desktop today?
**A**: For **single-container microservices, local databases, Server-Side Swift, and AI agent sandboxing**, YES—it boots in `< 500ms` with **0 MB idle RAM drain**. For complex multi-container stacks, use **Opossum** (`brew install suruseas/opossum/opossum`). For environments heavily reliant on legacy `/var/run/docker.sock` tools (like unshimmed Testcontainers or VS Code Dev Containers), a socket forwarding bridge or persistent `container machine` is recommended.

### Q2: Why does Apple Container not support native GPU / Metal passthrough?
**A**: Apple's `Virtualization.framework` does not provide Metal GPU or Neural Engine virtualization registers to Linux guest kernels. Linux containers execute ML inference on ARM64 vCPUs. To achieve 100% Metal GPU speed, use the **Host MLX Sidecar Proxy** pattern: run MLX/Ollama natively on macOS and proxy inference requests from the microVM via `192.168.64.1:11434`.

### Q3: Why is macOS 26 (Tahoe) recommended over macOS 15 (Sequoia)?
**A**: While macOS 15 supports running isolated microVMs, **macOS 26 (Tahoe)** introduces first-class container-to-container networking (`container network create`), custom subnets, and native macOS resolver domain routing, enabling multi-container Compose stacks to communicate without port collisions.

### Q4: How is Apple Container different from OrbStack?
**A**: OrbStack is a commercial, proprietary product that runs containers inside an optimized shared Linux VM. Apple Container is an **open-source (Apache 2.0)** Apple project implementing **hardware-isolated microVMs per container** with zero idle memory consumption and sub-second boot times.

### Q5: How do I completely uninstall Apple Container and free all disk space?
```bash
# Stop background services
container system stop
container builder stop

# Delete all images, machines, volumes, and caches
rm -rf ~/Library/Containers/com.apple.container/
rm -rf ~/.config/container/
sudo rm -f /etc/resolver/test /etc/resolver/opossum
```
