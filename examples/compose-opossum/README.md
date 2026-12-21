# Nginx, Python, PostgreSQL and Redis with DockAir or Opossum

Nginx publishes `127.0.0.1:8080` and forwards requests to `api:5000`. The Python service checks PostgreSQL and Redis on the private project network. The gateway waits for the API health check to pass before it starts.

From the repository root, run `cd examples/compose-opossum`. Use one engine at a time with port 8080 available.

## DockAir

Start Apple Container and the DockAir gateway, then start the four services.

```sh
container system start
dockair start
dockair compose -p opossum up -d --wait
```

DockAir configures the project network and DNS. The Compose file gives each service an explicit container name.

## Opossum

Opossum 1.1.0 reads the same Compose file and manages Apple containers directly. Install Opossum and register its DNS domain once on the Mac. Domain registration requires administrator access. [Opossum setup](https://github.com/suruseas/opossum/tree/v1.1.0#setup-once)

```sh
brew install suruseas/opossum/opossum
container system start
sudo container system dns create opossum
```

Before macOS 27.3, start DockAir with its default network anchor before creating the Opossum project. To repeat the anchored comparison on newer systems, start a stopped gateway with `DOCKAIR_DEFAULT_NETWORK_ANCHOR=1 dockair start`. Check that `dockair status` reports `Default network anchor: running`, then let Opossum start the services.

```sh
dockair start
dockair status
opossum -p opossum up
opossum -p opossum ps
```

Opossum generates its own container names and gives guests the project search domain. The application uses the service names `api`, `postgres` and `cache`.

The four-service stack passed through both DockAir Compose and upstream Opossum 1.1.0. In the upstream test, the Mac routed `dockair.test` to Apple’s DNS server at `127.0.0.1:2053`, with DockAir’s default bridge anchor running. Nginx served the PostgreSQL and Redis health results through both its project-qualified hostname and its published loopback port. The test incremented and read the Redis counter, restored the native inventory and passed in 13.378 seconds. [Measured bridge and DNS behavior](../../docs/NETWORK_BRIDGE_COLLISION.md#opossum-on-a-fresh-project-network)

### Verify upstream ingress on a configured Mac

With the four image tags cached, the default anchor running and the DNS domain already configured, run this command as your usual macOS user from the repository root. The test uses the installed Opossum CLI, a fresh project and a private loopback port.

```sh
DOCKAIR_TEST_UPSTREAM_OPOSSUM=1 make test-native FILTER=nativeUpstreamOpossumIngress
```

The test checks that macOS resolves the gateway's project-qualified name to its own guest IP. It fetches `/health` through both that hostname and the published loopback port, then increments and reads `/visits` through Nginx. It removes its own containers, network and volumes and compares the native inventory with its starting state. To select an existing Apple DNS domain or a specific Opossum binary, set `DOCKAIR_TEST_OPOSSUM_DOMAIN` or `DOCKAIR_TEST_OPOSSUM_BIN`. The defaults are `opossum` and the `opossum` executable on your PATH.

## Exercise the stack

These requests all reach the API through Nginx. The health response includes the result of an authenticated PostgreSQL query and the Redis ping reply. The visit count starts at zero on a fresh Redis volume.

```sh
curl -fsS http://127.0.0.1:8080/health
# {"status": "ok", "platform": "Apple Container / MicroVM", "postgres": 1, "redis": "PONG"}

curl -fsS -X POST http://127.0.0.1:8080/visits
# {"visits": 1}
curl -fsS http://127.0.0.1:8080/visits
# {"visits": 1}
```

The API mounts two Python files read-only and uses the standard library. After the four image tags are cached, startup needs no package downloads. If you copy the example out of this checkout, copy the shared database client beside `app.py` and change its bind source in the Compose file to `./stackdb.py`. [Database client](../compose-stack/bootstrap/stackdb.py)

PostgreSQL uses a `pgdata` subdirectory on its own named volume. Redis writes each counter increment to its append-only file on a separate volume. Run the command for the engine that started the stack. Both keep the database volumes for the next startup.

```sh
dockair compose -p opossum down
# or
opossum -p opossum down
```
