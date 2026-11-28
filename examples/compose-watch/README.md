# Compose Watch application

This example runs with either `dockair compose watch` or `docker compose watch`.
The service runs the already cached `python:3.12-alpine` base image with
`pull_policy: never`, so the shared builder, image store and BuildKit cache are
untouched. It uses `network_mode: bridge` so no project network or service DNS
helper is needed, requests one CPU and 256 MiB, and publishes its HTTP port on
host loopback with an automatic port.

Two things are deliberately separated:

* `bootstrap/app.py` is the only host bind mount (`:ro`), and it sits outside
  every watched path.
* `watch/content` and `watch/config` reach the container only through Compose
  Watch `sync` and `sync+restart` rules, which copy files into the guest
  filesystem. They are never host bind mounts. The service prepares writable
  target directories (including `/tmp/app/nested`), but content/configuration
  files arrive only when Compose Watch runs.

The service runs as `1000:1000` with `working_dir: /tmp` and creates
`/tmp/app` and `/tmp/config` itself. Sync therefore has to place files in a
directory an unprivileged user owns, instead of relying on a root-writable path
such as `/app` or `/config`.

The application is a standard-library Python HTTP server. It receives Linux
inotify events through `ctypes` (`inotify_init1`/`inotify_add_watch`, no pip and
no third-party packages), caches a content snapshot after those events, and
serves the cached snapshot. A request never reads the filesystem, so the
reported event counter is real kernel event delivery rather than per-request
polling. Configuration is read once at boot, so it only changes when a
`sync+restart` rule restarts the container.

The single watch is **not recursive**: it is armed on the content root only, and
the reported counter is evidence for the top-level demo files alone. A change
inside a nested directory is not reported, and this example never pretends
otherwise. Nested sync is verified by reading the guest filesystem directly, and
a framework that needs nested notifications has to arm a watch per directory
itself.

## Requirements

Docker CLI with the Compose plugin, Node.js 26, an already running Apple
Container service and an already present `python:3.12-alpine` image. Nothing is
pulled, built or installed.

## Run it by hand

To start the application and DockAir's watcher together, run this command from
the repository root with the gateway running.

```sh
dockair compose -p watchdemo -f examples/compose-watch/compose.yaml watch
```

In a second terminal, use the gateway's Docker context to run `docker port
watchdemo-app-1 8090/tcp`. Open the printed address to see the guest's inotify
snapshot. Edit `watch/content/message.txt` inside this example to change the
live content. Editing `watch/config/config.json` syncs the configuration and
restarts the application. Editing `watch/restart.txt` triggers a restart on
its own. Editing `watch/hook.txt` syncs the file and runs a command that writes
the guest UID and the edited content into the HTTP snapshot under `receipt.txt`.

Press Ctrl-C in the first terminal to leave the app running. Reattach with
`watch --no-up app`, or remove the project with
`dockair compose -p watchdemo -f examples/compose-watch/compose.yaml down`.

### Standard Docker Compose

Start DockAir and select its Docker socket as described in the repository
[quick start](../../README.md#quick-start), then run these from the repository
root:

```sh
docker compose -p dockair-watch -f examples/compose-watch/compose.yaml up -d --wait
docker compose -p dockair-watch -f examples/compose-watch/compose.yaml port app 8090
```

Use the printed `127.0.0.1:PORT` address, then run the watcher in a second
terminal:

```sh
docker compose -p dockair-watch -f examples/compose-watch/compose.yaml watch --no-up
```

The watcher performs the initial sync of both rules. Now:

```sh
curl http://127.0.0.1:PORT/          # boot token, event count, content map, config
```

The response is a JSON object with `boot` (a new token per process start),
`events` (inotify events counted so far), `eventKinds`, `recursive` (always
`false`), `watchRoot`, `content` (the cached snapshot: name, byte size, sha256
and text for regular files directly inside the root) and `config` (`present`,
`loadedAt: "boot"` and the parsed value). Edit `examples/compose-watch/watch/content/`
files to see the event counter and content change on the next request, and edit
`examples/compose-watch/watch/config/config.json` to watch the app restart with
a new boot token while the container identity is preserved. Files matching the
rules' `ignore` patterns (`*.ignored`) are never copied. Files under
`watch/content/nested/` reach the guest too, but check them with
`docker compose exec` rather than the counter.

Remove this example only:

```sh
docker compose -p dockair-watch -f examples/compose-watch/compose.yaml down --timeout 1 --volumes
```

## Verifier

The verifier is started by the native release-gateway test, not by hand, and it
takes no arguments. A positional project name is refused: every run mints its own
`dockair-watch-*` project so `down --volumes` can never reach a project this
verifier did not create.

The fixture supplies an already running DockAir plus these isolated inputs:

| Variable | Value |
| --- | --- |
| `DOCKAIR_VERIFY_ROOT` | private fixture directory owned by this user, mode `0700` |
| `DOCKER_HOST` | `unix://<root>/docker.sock` |
| `DOCKER_CONFIG` | `<root>/docker-config` (mode `0700`) |
| `TMPDIR` | `<root>/tmp` |
| `<root>/fixture.json` | `{"kind":"compose-watch","dataDir":"<root>/state","restartSupported":true}` |

The `restartSupported` marker is a promise from the native fixture: it is
willing to replace only its own private gateway when asked through the
handshake described below. The marker must be a boolean when present; a fixture
without it never gets the recovery stage, and the native test requires
`compose-watch-recovery-ok` in the output, so a native fixture cannot skip the
real exercise by dropping the marker.

Before the first `docker` command runs, the verifier proves that the root is an
owned private directory, that `docker.sock`, `docker-config`, `tmp` and
`fixture.json` are direct children of it (never symlinks), that `DOCKER_HOST`
addresses that socket, that `DOCKER_CONFIG` and `TMPDIR` are those paths and that
`DOCKER_CONTEXT` is unset. It then reads `/dockair/status` over that socket only
and requires a ready runtime reporting the fixture's `dataDir`. An ordinary
daemon, a named context, a symlinked socket, a shared root or a different data
directory is refused, and no workdir or docker command happens before that.

It copies `compose.yaml`, `bootstrap` and `watch` into a fresh private directory
under the fixture's `tmp`, and validates the generated model with
`docker compose config --quiet` before starting anything.

It then asserts, in order:

* the guest's top-level content-file snapshot is empty before Compose Watch
  runs, proving the watched paths are not host bind mounts; the app reports one flat
  (non-recursive) watch on that target;
* initial sync of both rules, including the kernel inotify watch being active;
* a host edit reaching the guest through an inotify event (content, event
  counter, unchanged boot token, unchanged container ID and `StartedAt`);
* create, delete and rename propagation from the host;
* an atomic editor save: write an ignored temporary file, then rename it over
  `message.txt`; the new content arrives without restarting the application;
* `*.ignored` files, present before and after watch starts, never reaching the
  guest;
* nested directory propagation (edit, new nested directory and file, rename,
  delete) through guest file reads and `stat`, never through the event counter;
* a guest write inside a nested directory raising **no** root event, which is
  what proves the example watcher is flat, followed by a top-level guest write
  that does raise the counter and does not restart the app;
* private gateway recovery, when the fixture declares `restartSupported`: the
  container ID, boot token, process id, `compose ps` and `compose exec` survive
  replacing the gateway on the same private socket, the owned watch process is
  still alive, and a further host edit still reaches the guest through inotify;
* `sync+restart` for configuration: same container ID, new `StartedAt`, new boot
  token, reloaded configuration, and synced content surviving the restart;
* a guest-side configuration write being invisible to the running process,
  which proves configuration is loaded at boot rather than per request.

An owned `docker compose watch` child that exits early aborts the run
immediately: waiting for a sync timeout that can never finish would hide the
failure. Only static exit code and signal metadata is reported; captured watch
output is never printed and never keyword-probed.

## Private gateway recovery

DockAir exposes no production control endpoint, and the verifier is not allowed
to restart a daemon through the Docker API it targets. Recovery is therefore
proven with a **test-only file handshake** inside `DOCKAIR_VERIFY_ROOT`:

1. the verifier removes `<root>/restart-request.json` and
   `<root>/restart-response.json`, then atomically writes a request carrying a
   freshly minted 32-hex-character identifier;
2. the native fixture answers that same identifier in
   `<root>/restart-response.json`, written atomically, once a replacement
   `GatewayServer` is listening on the same socket over the same `Store`;
3. the verifier then re-resolves the published port and requires the ordinary
   Docker API to answer again.

Only those two fixed file names cross the boundary: no command, callback,
endpoint or caller-chosen path is accepted in either direction, and a response
is ignored unless it carries exactly the identifier that was just written. The
guest VM and the container are never restarted, and the owned watch process is
never replaced, so the stage also proves that a further host edit still reaches
the guest through inotify. Both files are removed on success, failure and
cancellation. A fixture without the `restartSupported` marker skips this stage;
that is only acceptable for offline mocks.

Every command is bounded, watcher output is captured with a fixed size limit, and
diagnostics are static metadata only: the stage, exit code, signal, timeout flag,
the owned child's exit status, and which isolated inputs are set. Child output,
endpoint URLs, status bodies and raw error messages are never printed, because no
generic mask can make arbitrary text safe; captured text is internal parsing
material only.

Cancellation is cooperative and teardown happens exactly once, from a single
`finally` that owns a separate teardown signal. `SIGINT`/`SIGTERM` only abort the
pipeline, so the active `docker compose up` or the owned `docker compose watch`
child is terminated and reaped *before* the one `down --timeout 1 --volumes` runs
for this project. The verifier then checks that the project has no containers
left and removes only its own private workdir. It never removes images, builder
state, build cache or anything belonging to another project, and it refuses to
delete a workdir path that it does not own.

Host-side deletion and rename propagation are asserted rather than assumed:
Compose Watch sync uploads changed files only, so an installation that cannot
remove a deleted file fails this check with a message naming the still present
guest path instead of passing silently.

The verifier's helpers live in `verify-lib.mjs` and are covered offline, without
a daemon, a socket fixture, a package install or a build:

```sh
node --test scripts/tests/compose-watch.test.mjs
```

The native regression is opt-in, adds no build, pulls no image and selects no
other native test. It lives in its own file
`Tests/DockAirCoreTests/NativeComposeWatchTests.swift` and only needs the cached
`python:3.12-alpine` image:

```sh
make test-native FILTER=nativeComposeWatch DOCKAIR_TEST_COMPOSE_WATCH=1
```

The native test starts exactly one private `GatewayServer` for this run, owns it
through an actor (never a shared server reference), supervises it with a bounded
control task, and requires both `compose-watch-ok` and
`compose-watch-recovery-ok` in the verifier output. The control task is always
cancelled and awaited, the gateway is always stopped, and only records whose
`io.dockair.id` label matches this fresh private store authorize fallback
container cleanup. It writes `restartSupported: true` into `fixture.json`, so
the native path always exercises a real gateway replacement.

See the [Compose matrix](../../docs/COMPOSE.md) and
[verification record](../../docs/VERIFICATION.md).
