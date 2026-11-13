# Compose web app + PostgreSQL + Redis stack

A representative daily-development stack that runs entirely from cached images: no Dockerfile build, no shared builder and no pulls (`pull_policy: never` on every service).

| Service | Image | Data | Health |
| --- | --- | --- | --- |
| `app` | `python:3.12-alpine`, user `1000:1000` | code under `/tmp/app`, delivered by Compose Watch | `GET /health` reaches PostgreSQL and Redis by service name |
| `db` | `postgres:17.6-alpine` | named ext4 volume `database` (1 GiB) | `pg_isready` over TCP |
| `cache` | `redis:7.4.5-alpine`, append-only file on | named ext4 volume `cache` (256 MiB) | `redis-cli ping` |

The app starts only after both stores are healthy. Its runtime is a read-only bind mount of [`bootstrap/`](bootstrap):

- `migrate.py` applies pending files from `migrations/` once, in order, each in a transaction recorded in `schema_migrations`. The service command runs it before the dev server (`migrate && runserver`);
- `devserver.py` is a reloader, like `nodemon -w src -w migrations -x 'migrate && serve'`: one flat Linux inotify watch each on the synced `src/` and `migrations/` directories. When `.py` or `.sql` files change, it stops the worker, runs `migrate.py` if a migration changed and starts a new worker process, without restarting the container;
- `worker.py` serves `/health` and `/state` itself and hands every other route to the synced [`src/routes.py`](src/routes.py);
- `stackdb.py` holds small standard-library PostgreSQL (SCRAM-SHA-256, extended query protocol) and Redis (RESP2) clients, because the base image ships neither and this example installs nothing.

Application code and migrations reach the guest only through [Compose Watch](https://docs.docker.com/compose/how-tos/file-watch/) `sync` rules with `initial_sync`. Migrations deliberately do not use `sync+restart`: Compose 5.7.0's initial sync copies files without restarting the service, even for that action, so a fresh `up` followed by `watch` would leave the first migrations unapplied until a manual restart. Only the app's HTTP port is published, on host loopback with an automatically allocated port.

## Run it

Start DockAir and select its Docker socket as described in the repository [quick start](../../README.md#quick-start). The commands below edit files, so work on a copy:

```sh
cp -R examples/compose-stack /tmp/compose-stack && cd /tmp/compose-stack
docker compose -p dockair-stack up -d --wait
docker compose -p dockair-stack watch --no-up    # leave running in a second terminal
docker compose -p dockair-stack port app 8080
```

The last command prints an address such as `127.0.0.1:54321`:

```sh
curl http://127.0.0.1:54321/state
curl -X POST -H 'content-type: application/json' -d '{"body":"hello"}' http://127.0.0.1:54321/notes
curl http://127.0.0.1:54321/notes
```

`/state` reports the dev server's boot token, the worker generation and pid, the loaded code `VERSION`, the last migration run's status, applied migrations, the note count from PostgreSQL and the created-note counter from Redis. `GET /notes` reads PostgreSQL and caches the list in Redis per code version (`"cached": true` on a hit); `POST /notes` inserts a note, invalidates the cache and increments the counter.

Then work the way you would on a real project:

1. Edit `VERSION` in `src/routes.py` and save. `/state` shows the new version, a higher `generation` and a new `pid`, with the same `boot` token: the worker reloaded, the container did not restart.
2. Add the next migration: `cp changes/0002_add_note_tag.sql migrations/`. Watch syncs it, the dev server applies it and starts a new worker; `/state` lists both migrations with the same `boot` token. Existing notes receive the default tag.
3. Ship the code that uses it: `cp changes/routes.py src/routes.py`. `POST /notes` now accepts `"tag"` and `GET /notes` returns it.
4. `docker compose -p dockair-stack restart app` gives a new `boot` token, keeps the synced code and applies no migration again: `schema_migrations` keeps the original `applied_at` values.

`down` keeps both volumes; the next `up -d --wait` creates new containers that find the same notes, migration history and Redis counter. Code delivered by Watch lives in the old container's filesystem, so a recreated app reports `"code": null` until `watch` syncs `src/` again. To remove the stack and its data:

```sh
docker compose -p dockair-stack down --volumes
```

The fixed database password is for this local fixture only. The three workloads request 256, 512 and 256 MiB, and DockAir adds a 256 MiB service DNS helper for the project network.

## Networking

All three services use the project network, and its service DNS helper stays attached until `down`, so that network keeps its host bridge while the stack runs. The built-in bridge is not used. Apple Container 1.7.1 can still hand one network's host bridge to another when a network empties and later gets a guest again; see [bridge reuse](../../docs/NETWORK_BRIDGE_COLLISION.md) before running other workloads on the built-in bridge alongside this stack, and consider `DOCKAIR_DEFAULT_NETWORK_ANCHOR=1`.

## Verification

The dependency-free Node verifier copies this example into a private workdir, mints a unique project and drives the workflow above against a private DockAir gateway. It is started by the native fixture, which also replaces its private gateway once on request:

```sh
DOCKAIR_TEST_COMPOSE_STACK=1 make test-native FILTER=nativeComposeStack
```

It is also case 14 of the sequential [Phase 2 profile](../../docs/PHASE2.md) (`make test-phase2`). The verifier checks, in order:

| Stage | Evidence |
| --- | --- |
| `up -d --wait` | Both stores healthy before the app; the app healthy only once it reaches both by service name |
| Boot | `inotify` reloader armed; no code, no migration and no notes table before Watch runs |
| Initial sync | Code `v1` loaded and `0001_create_notes` applied through a worker reload, with the same boot token |
| Writes | Two notes in PostgreSQL with increasing ids; Redis counter `2`; list served from PostgreSQL, then from the Redis cache |
| Code reload | New worker pid and generation with the same boot token, container ID and `StartedAt`; the new version gets its own cache entry |
| Migration | `0002_add_note_tag` applied by the dev server with a new worker and the same boot token and `StartedAt`; `0001` keeps its `applied_at` |
| Code using it | Tagged note stored; existing rows have the default tag |
| App restart | New boot token and `StartedAt` in the same container; synced code kept; migration history unchanged; data intact |
| Gateway recovery | Private gateway replaced while the stack and the owned watch process run; container IDs, boot token and worker pid unchanged; writes through service DNS and a further code reload still work |
| Recreate | `down` keeps exactly the two project volumes; `up` creates three new containers; notes, migration history and the Redis counter are intact |
| Teardown | `down --volumes` leaves no project containers or volumes |

The native fixture additionally requires an empty private store afterwards and an unchanged native inventory: container states, networks, native volumes, and every image reference and digest, including infrastructure images Apple's CLI hides. `scripts/tests/compose-stack.test.mjs` covers the clients against scripted PostgreSQL and Redis peers (including the RFC 7677 SCRAM vector), migration naming, the dev server's change filter, the verifier's owned names and fixture gate, and this Compose file's cached-image contract offline.

Not covered: Dockerfile builds and the Watch `rebuild` action, real driver libraries such as psycopg or redis-py, framework reloaders, recursive watching, concurrent clients of the same runtime, and power-loss durability.
