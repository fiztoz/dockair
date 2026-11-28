# Compose development application

This example builds a Python HTTP application with Docker-driver Buildx, mounts its source from the host and connects to PostgreSQL by Compose service name. PostgreSQL stores its data in a journaled Linux ext4 volume. Both services have health checks; the app starts after the database is healthy and retries its idempotent initialization for up to 30 seconds while service DNS converges. HTTP writes are attempted once.

### Open in VS Code

Start DockAir, select its Docker context or socket, and open `examples/compose-development`
in VS Code with the Dev Containers extension installed. Choose **Dev Containers: Reopen in
Container**. The checked-in configuration opens the app at `/app` and starts PostgreSQL.
The editor configuration gives the app 2 GiB for the VS Code server. In the integrated
terminal, run the following command to read the app’s response. Edit `message.txt`,
save it, and run the command again to see the new message.

```sh
python3 -c "from urllib.request import urlopen; print(urlopen('http://127.0.0.1:8080/').read().decode())"
```

### Run with DockAir Compose

Start the gateway, select its Docker context, and run these commands from the repository root.

```sh
dockair compose -p dockair-development -f examples/compose-development/compose.yaml up -d --build --wait
docker port dockair-development-app-1 8080/tcp
docker volume inspect dockair-development_database --format '{{json .Options}}'
```

The PostgreSQL volume requests `type: ext4` and `size: 1G`. Use the loopback address printed by `docker port` to POST to `/visits`. Run ordinary `down` and `up -d --wait` to recreate the services; a GET to `/` at the newly reported port returns the saved count. Changing the backing type or capacity on an existing volume makes `up` report a conflict and preserves the database. To remove the database and its local disk when finished, run:

```sh
dockair compose -p dockair-development -f examples/compose-development/compose.yaml down --volumes
```

On Apple Container 1.7.1, the signed DockAir release ran this checkout in 44.041 seconds. The app incremented the visit count over HTTP. After ordinary `down` and `up` created a new PostgreSQL container, both HTTP and a direct SQL query returned the saved count. The test also tried to change the volume from 1 GiB to 2 GiB while it was in use, verified the original app still served requests, and confirmed that `down --volumes` removed the backing file.

Reproduce the check with `make build`, then `DOCKAIR_TEST_BUILD=1 DOCKAIR_TEST_COMPOSE_DEVELOPMENT=1 make test-native FILTER=nativeDockAirComposeDevelopment`.

### Run with the Docker CLI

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
