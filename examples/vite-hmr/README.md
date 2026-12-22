# Vite, Nodemon and Next.js through the guest file mirror

Run Vite in an Alpine container, edit `app/message.js` on macOS and watch
the heading update in an open browser. DockAir mirrors `app/` into
`/.dockair-sync`. Only the installed dependencies use a read-only bind
mount. Vite's normal filesystem watcher and HMR WebSocket deliver the edit.
The same Compose service can run the Nodemon and Next.js fixtures. It picks
the framework from the entry point in the mirrored directory.

## Prepare

This example was verified on Apple Container 1.7.1 with a guest image built from
init 0.54.0. That image has not been verified on 1.8.0, which this checkout
requires; use the published DockAir 0.21.0 to reproduce the recorded results.

Use an Apple Silicon Mac with Apple Container 1.7.1 running, the Docker
CLI and Compose plugin, Node.js 26 and npm. From the repository root, build DockAir, load the
opt-in mirror image and install the pinned dependencies for the Linux guest.
Save the init reference printed on the first line of the guest build.

```sh
make build
python3 guest/build-image.py
container image load --input .build/guest/vminit-sync.tar
export DOCKAIR_INIT_IMAGE=localhost/dockair/vminit:0.54.0-sync-a20f62b59e98
container image pull --platform linux/arm64 node:22-alpine
npm ci --prefix examples/vite-hmr --os=linux --cpu=arm64 --libc=musl --include=optional --ignore-scripts
```

Use the printed tag if building a different guest revision. Each gateway
selects its own init image. [Guest build details](../../guest/README.md)

## Run in your browser

```sh
state=$(mktemp -d /private/tmp/dockair-vite-dev.XXXXXX)
bin/dockair start --data-dir "$state"
socket="unix://$state/docker.sock"
project="vite-$(basename "$state" | tr '[:upper:]' '[:lower:]' | tr '.' '-')"
bin/dockair compose --data-dir "$state" -f examples/vite-hmr/compose.yaml -p "$project" up -d --wait
docker --host "$socket" port "$project-web-1" 5173/tcp
bin/dockair watch --data-dir "$state" --source examples/vite-hmr/app "$project-web-1"
```

Visit the printed loopback address using HTTP. Edit and save the exported
message in `examples/vite-hmr/app/message.js`. Press Ctrl-C in the watch
terminal when finished, then remove the workload and stop its gateway.

```sh
bin/dockair compose --data-dir "$state" -f examples/vite-hmr/compose.yaml -p "$project" down
bin/dockair stop --data-dir "$state"
```

## Verify automatically

```sh
npm run --prefix examples/vite-hmr verify
npm run --prefix examples/vite-hmr verify -- nodemon
npm run --prefix examples/vite-hmr verify -- next
```

Each test creates its own gateway and Compose project and atomically saves
a temporary copy of a source file on macOS. The browser tests open a private
headless Chrome, Edge or Chromium window. Set `BROWSER_BIN` to select a
Chromium executable.

| Fixture | Observation after the edit |
|---|---|
| Vite | A JavaScript update frame arrives over its HMR WebSocket, and the existing page displays the new heading. |
| Nodemon | The HTTP response includes the new source text, a different Node process ID and a fresh per-process startup token. |
| Next.js | The open page displays the edited React component. Its counter retains the previous click, and a second click increments it again. This fixture runs the Pages Router with the webpack dev server. |

Both browser checks require the original document token to survive the edit.
All three compare the container ID, start time and Linux boot ID, then repeat
Compose `up` and check the original container and loopback port. The verifier
prints the observed host-edit latency, removes its project and stops its
private gateway.
