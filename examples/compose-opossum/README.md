# Opossum Multi-Service Compose Example

This stack talks to **Apple Container directly through Opossum**. It is not a DockAir Compose demo. DockAir 0.5.0 still rejects the service DNS aliases this stack needs; use Opossum or Apple's CLI here, not `DOCKER_HOST` pointing at DockAir.

This example demonstrates how to orchestrate a production-style multi-service application (Nginx Reverse Proxy, Python Flask API, PostgreSQL Database, and Redis Cache) on **Apple Container** using **Opossum** (`suruseas/opossum`).

---

## 🛠 Prerequisites

1. **Apple Silicon Mac** running **macOS 26 (Tahoe)** (or macOS 15 with single-host bridge mode).
2. **Apple Container** installed and initialized:
   ```bash
   container system start
   ```
3. **Opossum** installed via Homebrew:
   ```bash
   brew install suruseas/opossum/opossum
   ```
4. **Register Opossum Local DNS**:
   ```bash
   sudo container system dns create opossum
   ```

---

## 🚀 Running the Stack

```bash
# 1. Navigate to this directory
cd examples/compose-opossum

# 2. Launch the multi-container stack in detached mode
opossum up -d

# 3. View running microVMs and their IP addresses
opossum ps

# 4. Stream application logs
opossum logs -f

# 5. Verify the reverse proxy and API response
curl http://localhost:8080/health
# Output: {"platform": "Apple Container / MicroVM", "status": "ok"}
```

---

## 💡 Key Architectural Details

1. **DNS Service Discovery**:
   * Services resolve each other by name via the registered DNS domain (e.g., `postgres.opossum`, `cache.opossum`, `api.opossum`).
   * Nginx proxies requests to `http://api.opossum:5000` directly without hardcoding IPs.

2. **Avoiding Volume Concurrency Locks**:
   * Standard Docker named volumes (`volumes: [ mydata: /path ]`) backed by block images cannot be attached with write permissions to multiple microVMs simultaneously.
   * This stack uses **host directory bind mounts** (`./data/postgres:/var/lib/postgresql/data`), which map via `virtiofs` to macOS APFS, enabling concurrent, high-throughput I/O.

3. **Zero Idle Resource Drain**:
   * When you are done working, run:
     ```bash
     opossum down
     ```
   * All 4 microVMs terminate completely, immediately releasing all memory and CPU back to macOS.
