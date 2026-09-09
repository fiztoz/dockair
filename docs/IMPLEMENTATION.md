# Implementation architecture

DockAir 0.2 is a Swift package. The CLI uses Swift Argument Parser, the Docker HTTP server uses SwiftNIO, and the runtime adapter links Apple Container 1.3.1 and Containerization 0.42.0. Package.resolved locks the full dependency graph.

```text
Docker CLI / compatible API client
             │ HTTP over private Unix socket
             ▼
SwiftNIO → Gateway actor → validation and Docker translation
                   │              │
                   │          Store / volume broker
                   ▼
        ContainerRuntime protocol
                   │
         NativeRuntime (Swift)
                   │ XPC
        Apple's container-apiserver
                   │
          Linux microVMs / images / networks

POST /build → bounded tar extraction → Swift ProcessRunner
                   │
          Apple's Swift container build → BuildKit
```

## Why Swift

DockAir targets macOS and Apple's container stack. Swift lets it use public native clients and configuration types directly, including ClientProcess.wait for exit observation. It removes the separate Go runtime and the CLI JSON parsing boundary for container lifecycle operations. Builds retain Apple's command implementation because a Docker BuildKit session proxy is a separate roadmap feature. The upstream dependency graph includes C/C++ libraries; DockAir's application source and tests are Swift.

## Source map

| Source | Responsibility |
| --- | --- |
| Sources/DockAirCLI/DockAir.swift | Background/foreground daemon, diagnostics, environment, builds and sandbox commands |
| Sources/DockAirCore/HTTP.swift | Private Unix sockets, bounded HTTP requests, response streams and local client |
| Gateway.swift, Containers.swift | Routing, lifecycle, ownership and exit observation |
| Runtime.swift | Apple Swift/XPC clients, native configuration, images, networks and exec |
| JSON.swift, Translation.swift | Sendable JSON values, validation and Docker response mapping |
| Store.swift, Volumes.swift | Atomic state, exclusive lock, shared directories and reference checks |
| Streams.swift | Docker multiplexing, logs, exec sessions and live events |
| Images.swift, Networks.swift | Docker image, network and volume routes |
| Build.swift, ProcessRunner.swift | Archive validation and bounded native builder invocation |
| Sandbox.swift | Native disposable workload, cancellation and independent cleanup |
| Tests/DockAirCoreTests | Swift contract tests and opt-in real Docker/microVM integration |

## Ownership and concurrency

Docker IDs are random 64-character identifiers mapped to native container names. Only owned containers are exposed for Docker lifecycle operations. Image storage is shared with Apple's service. The existing schema-1 metadata format remains readable, including the prototype's null mount arrays.

A Gateway actor owns exec sessions, event subscriptions and exit monitors. A Mutex-backed gate serializes mutations across suspension points so `handle` can `defer` release; actor isolation alone would allow reference-count transactions to interleave. The Store protects value-semantic snapshots with a Swift Mutex. It commits updates through an exclusive temporary file, fsync and atomic rename before publishing the new snapshot.

Long-running response streams release the mutation gate. Build archive extraction runs off the Gateway actor. Log tailing opens the native handle inside the stream so a cancelled client cannot leak it. Pipe reads use Dispatch workers, and output awaits NIO writes to apply backpressure. Each Docker frame is written as one header-and-payload buffer. Slow event subscribers are disconnected when their bounded queue fills.

Pipe reads use POSIX `read` so available bytes are delivered without waiting for a full buffer or process exit. Foundation subprocess termination is registered before launch and buffered in an AsyncStream, preventing missed exits from short commands.

## Exit status

Starting a container obtains Apple's ClientProcess and registers a wait task even if persisting `runID` fails, so a live daemon never drops observation. The result is stored with a run identifier and the native start timestamp. Waiters also observe an in-memory completion table, so a `state.json` write failure cannot hang `/wait`. A stale monitor cannot overwrite a later run. Completed results survive a daemon restart. Runs that finish while observation is absent remain explicitly unknown; DockAir does not synthesize successful exit codes or reconstruct missed native events. Store records whose native VM is gone are listed and inspected as `dead` until removed.

## Failure handling

Runtime errors become Docker JSON errors. Unsupported meaningful options fail before native creation. Container creation records metadata only after the native operation succeeds; ordinary save failures trigger native cleanup before newly allocated volumes are rolled back. A crash between the native and metadata operations can require manual reconciliation. Untracked resources are never deleted automatically.

Build archives are bounded by encoded size, expanded size and entry count. Absolute paths, traversal, links, special files, duplicate files and invalid checksums are rejected before BuildKit runs. POSIX tar and per-entry PAX metadata are supported; global PAX metadata is rejected. The validated Dockerfile is passed as an absolute path.

Sandboxing uses native Swift clients, no network attachment, and a read-only directory containing only the submitted file. Timeout or signal cancellation kills the guest process, and an independent task explicitly deletes the VM. Apple XPC operations are cooperative: pending image preparation may delay cancellation until the service responds. Cleanup failures report the native resource name.

The adapter pins and corrects three upstream 1.3.1 behaviors: the package's vminit default, the omitted `useInit` initializer assignment, and string encoding for process-kill signals. These corrections stay at the Swift/XPC boundary; see the [verification record](VERIFICATION.md).

## Build and CI

`make check` runs Swift formatting and tests using the installed full Xcode. It does not change global xcode-select settings. `make build` produces the release binary in bin/dockair. The CI job uses GitHub's [macOS 26 runner](https://github.com/actions/runner-images), which can run the contract suite; native virtualization tests remain an explicit local check.
