# Compose Watch rebuild fixture

This opt-in acceptance fixture proves that a watched file **baked into an image** can trigger an app rebuild and replacement without replacing or restarting its PostgreSQL and Redis dependencies. The app is a small non-root Python HTTP server; it deliberately has no database/cache client. The verifier seeds and queries both stores through `compose exec`.

## Requirements and execution

- Apple Container is already running, with an **already-running BuildKit** container. The fixture refuses to start or reconfigure it.
- Cached images: `python:3.12-alpine`, `postgres:17.6-alpine`, `redis:7.4.5-alpine`, DockAir's service-DNS image and the configured init/builder images. Cache misses fail before workload creation.
- Installed Docker, Compose, Buildx, Bun and the repository's Swift/Xcode toolchain.
- Consent to temporary VM/image/network/volume creation and shared BuildKit cache writes. Do not run concurrently with other native acceptance fixtures.

```sh
# Offline guardrails and mocked lifecycle tests; no builder or VMs:
bun test scripts/tests/compose-rebuild.test.ts

# One explicitly selected native case; builder must already be running:
DOCKAIR_TEST_RUNTIME="$(command -v container)" \
DOCKAIR_TEST_BUILD=1 DOCKAIR_TEST_COMPOSE_REBUILD=1 \
make test FILTER=nativeComposeRebuild
```

The expected native result is **one named, successful, unskipped test**, not merely exit status zero. The recorded acceptance also checks Swift Testing xUnit output; see [VERIFICATION.md](../../docs/VERIFICATION.md).

Do not run `verify.ts` against an ordinary Docker endpoint. The Swift wrapper supplies a guarded private socket, Store, client configuration, Compose/Buildx plugins, temporary directory and fixture marker. The verifier accepts no arguments, confirms `/dockair/status` belongs to that Store, creates its own random project/image identity and copies the example into private working storage. It never edits the repository's `message.txt`.

## Assertions

1. Build the initial image using the default Docker driver and cached base; start all services with image pulls disabled.
2. Seed PostgreSQL and Redis and record all container IDs/start times plus the initial HTTP response.
3. Wait for Compose's `Watch enabled` message, then change the copied build input.
4. Require a different app container ID and the updated HTTP content, resolving the published port again after recreation.
5. Require identical database/cache IDs and `StartedAt`, and unchanged seeded values.
6. Stop and reap Watch before ownership-checked project teardown. A bounded retry re-inspects ownership before each attempt to handle late creation/VM teardown.
7. Drain the private gateway, untag only the exact image bearing this run's owner label with garbage collection disabled, and compare the full SDK inventory with the baseline.

Project names leave room for Compose's temporary recreation prefix under DockAir's 63-character container-name limit. All services use whole-vCPU limits. The PostgreSQL password `local-dev` is synthetic fixture configuration; neither database nor cache exposes a host port. Do not expose this fixture to untrusted networks.

## Boundaries

This is separate from the **build-free Phase 2 profile**. It changes BuildKit cache contents and can leave unreferenced build/import blobs; it never prunes that shared cache/store, stops the shared builder, switches runtime services or changes global Docker configuration. Failure evidence, bounded Watch logs and private state are retained. Cleanup/inventory failures are reported, not treated as proof that resources vanished. If the verifier is forcibly killed, draining its private gateway is the barrier against later gateway mutations; that does not itself prove all descendant processes were reaped.

Native acceptance passed with Apple Container 1.7.1, Docker 29.9.3, Compose 5.7.1, Buildx 0.39.0 and Bun 1.4.4. It does not certify arbitrary Compose stacks, rebuilds during gateway replacement, simultaneous independent clients or long-running Watch sessions.
