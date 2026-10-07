# DockAir Compose example

Two services share a named volume with networking disabled. The worker writes a readiness file and runs a health check. Compose starts the reader after that check becomes healthy; the reader mounts the volume read-only.

Start Apple Container and DockAir, then select DockAir's socket or Docker context as described in the [project README](../../README.md).

```sh
docker compose -p dockair-demo up -d --wait
docker compose -p dockair-demo ps
docker compose -p dockair-demo exec reader cat /data/ready
# shared-ready

docker compose -p dockair-demo stop
docker compose -p dockair-demo start --wait
docker compose -p dockair-demo down -v
```

Run these commands from this directory. Each service has one vCPU and a 256 MiB memory limit. The worker's `unless-stopped` policy resumes unexpected exits while respecting manual stops. Health failures affect readiness only; they do not restart the container.

This example verifies a Compose subset with networking disabled. Default networking, scoped service DNS and aliases have separate examples in the [Compose matrix](../../docs/COMPOSE.md). See the [compatibility contract](../../docs/COMPATIBILITY.md) for supported behavior.
