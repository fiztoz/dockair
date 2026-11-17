# Testcontainers for .NET on DockAir

Six sequential smoke scenarios using **Testcontainers 4.17.0**, **Docker.DotNet.Enhanced 4.3.3**,
**Npgsql 10.0.0** and the default privileged **Ryuk 0.14.0** reaper. Dependencies and their content
hashes are pinned by `packages.lock.json`. Requires the .NET 10 SDK on `PATH`.

From the repository root, against your own gateway:

```sh
eval "$(./bin/dockair env)"
dotnet run --project examples/testcontainers-dotnet -p:RestoreLockedMode=true
```

The example refuses a missing/non-Unix `DOCKER_HOST` and checks `/info` for DockAir before creating
anything. It exercises nginx lifecycle, combined port/HTTP/log waits, pre-start injection, separate
exec streams, file round-trip/mode, restart, network aliases, a one-shot nonzero exit, a PostgreSQL
host query and Redis host PING. The final scenario intentionally leaves a container, network and
mounted volume for Ryuk; **leave the gateway running until cleanup completes**.

For automatic cleanup verification, use the private-gateway Swift harness instead:

```sh
DOCKAIR_TEST_RUNTIME="$(command -v container)" DOCKAIR_TEST_TESTCONTAINERS=1 \
  make test FILTER=nativeTestcontainersDotNet
```

This starts no global DockAir daemon and changes no Docker context. The harness strips inherited
Docker/Testcontainers settings, uses a private HOME and Docker config, verifies every scenario's
success marker, waits for Ryuk to remove all its resources (including itself), and compares native
container identities with the baseline. Its fallback cleanup is scoped to the private gateway's
records and checks native container ownership. The first run restores NuGet packages and pulls
images if they are not cached. Package/image caches remain after the test.

Apple supplies one combined, untimestamped log, reported as stdout. Explicit log reads therefore
use `timestampsEnabled: false`. .NET's log waits work because their `since` is at or before container
creation; later time bounds and timestamped output still return `501`. This is a bounded smoke
slice, not certification of all .NET modules, Dockerfile builds, reuse, arbitrary wait strategies
or SIGKILL cleanup for the .NET client. See [the compatibility matrix](../../docs/TESTCONTAINERS.md).
