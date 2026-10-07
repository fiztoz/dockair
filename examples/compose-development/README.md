# Compose development application

This example builds a Python HTTP application with Docker-driver Buildx, mounts its source from the host and connects to PostgreSQL by Compose service name. PostgreSQL stores its data in a journaled Linux ext4 volume. Both services have health checks; the app starts after the database is healthy and retries its idempotent initialization for up to 30 seconds while service DNS converges. HTTP writes are attempted once.

Start DockAir and select its Docker socket as described in the repository [quick start](../../README.md#quick-start), then run:

```sh
docker compose -p dockair-development -f examples/compose-development/compose.yaml up -d --build --wait
docker compose -p dockair-development -f examples/compose-development/compose.yaml port app 8080
```

The second command prints an automatically allocated address such as `127.0.0.1:54321`. Use that address below:

```sh
curl http://127.0.0.1:54321/
curl -X POST http://127.0.0.1:54321/visits
```

The first request returns the message and visit count; POST increments the count. Edit `message.txt` on the host, then GET again to see the new text. The app reads this file on each request. After editing Python code, restart the app with `docker compose ... restart app`.

Recreate the app while keeping the database running:

```sh
docker compose -p dockair-development -f examples/compose-development/compose.yaml up -d --force-recreate --no-deps --wait app
docker compose -p dockair-development -f examples/compose-development/compose.yaml port app 8080
```

An automatic port can change when its container is recreated, so query it again. `down` removes containers and the network while preserving the database volume; the next `up -d --wait` uses the existing data. To remove this example and its database data:

```sh
docker compose -p dockair-development -f examples/compose-development/compose.yaml down --volumes --rmi local
```

The fixed database password is for this local development fixture. Only the app's HTTP port is published, on host loopback. The two workloads request 256 MiB and 512 MiB respectively; DockAir adds a 256 MiB service DNS helper, and Buildx uses Apple's shared builder.

The dependency-free Node verifier copies the source into a temporary workspace, uses a unique project and checks HTTP, database writes, host edits, app recreation and database persistence across `down`/`up`. It removes its project, volume and built app image afterward:

```sh
node examples/compose-development/verify.mjs
```

The corresponding isolated-gateway Swift regression is:

```sh
make test-native FILTER=nativeComposeDevelopment DOCKAIR_TEST_BUILD=1
```

Docker CLI, Compose, Buildx, Node and an already running Apple Container service are required. The native test keeps Docker configuration private and does not change the selected Docker context. See the [Compose matrix](../../docs/COMPOSE.md) and [verification record](../../docs/VERIFICATION.md).
