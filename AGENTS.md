# Working on DockAir

DockAir is a Docker Engine API gateway (API 1.41–1.45, reporting Engine 26.1.0) for Apple Container 1.8.x on Apple Silicon, written in Swift. These notes are for coding agents and contributors changing this repository. To *use* DockAir as a Docker engine, read the README and `docs/INSTALLATION.md`.

## Layout

- `Sources/DockAirCore`: gateway, Docker API handlers and the Apple Container adapter (XPC via `ContainerAPIClient`). `Sources/DockAirCLI`: the `dockair` command.
- `Tests/DockAirCoreTests`: Swift Testing suites. Tests named `native*` drive real microVMs and are opt-in.
- `scripts/`: verification and helper scripts (JavaScript on Node.js 26, TypeScript on Bun), `install-setup.sh`, and `release/`.
- `runtime/pod`: the opt-in LinuxPod backend (Python). `runtime/balloon`: memory research. `guest/`: the opt-in guest init (Go).
- `examples/`: runnable Compose, Dev Containers and Testcontainers projects used by native tests.
- `docs/`: `COMPATIBILITY.md` is the support contract. `IMPLEMENTATION.md` covers architecture, `VERIFICATION.md` the evidence log, `UPSTREAM.md` the Apple gaps, `RELEASING.md` the release process. `docs/0*.md` are research notes.

## Build and test

```sh
make build    # bin/dockair (also bin/dockair-pod with: make pod-bundle)
make check    # swift format lint, Swift tests, offline Node.js and Bun tests; no Apple service needed
make check FILTER=SomeTests   # one Swift suite or test
```

Native tests need the Apple service running (`container system start --disable-kernel-install --timeout 30`):

```sh
DOCKAIR_TEST_RUNTIME="$(command -v container)" make test-native FILTER=nativeSomething
```

Opt-in flags: `DOCKAIR_TEST_BUILD=1` (needs `container builder start`), `DOCKAIR_TEST_DEVCONTAINERS=1`, `DOCKAIR_TEST_TESTCONTAINERS=1`, `DOCKAIR_TEST_STRESS=1`. Run `DOCKAIR_TEST_IMAGE_RETAG=1` alone: its burst of creates starves other tests. `make test-phase2` runs the Phase 2 day-to-day profile. `DOCKAIR_TEST_K8S=1` runs `nativeKubernetesLifecycle`, `nativeKubernetesStartAfterPowerLoss` and `nativeKubernetesInterruptedCreate` (one temporary Apple Kubernetes node each; set `DOCKAIR_TEST_KUBECTL` to a real `kubectl`); `DOCKAIR_TEST_K8S_WORKER=1` with it also runs `nativeKubernetesDedicatedWorker` (two VMs); `DOCKAIR_TEST_K8S_RECOVERY=1` with `DOCKAIR_TEST_K8S=1` runs `nativeKubernetesTwoNodeRecovery` (power loss of both VMs and an interrupted start). `DOCKAIR_TEST_K8S=1 make test-k8s` is the separate Bun verifier.

For worker-local storage, set `DOCKAIR_TEST_K8S=1`, `DOCKAIR_TEST_K8S_STORAGE=1` and real `DOCKAIR_TEST_KUBECTL` and `DOCKAIR_TEST_HELM` paths. Run only `FILTER=nativeKubernetesTwoNodeStorage`: this installs the optional provisioner and Helm reader in a disposable cluster and powers off both VMs.

For isolated job recovery, set `DOCKAIR_TEST_K8S=1`, `DOCKAIR_TEST_K8S_JOB_RECOVERY=1` and real runtime and kubectl paths. Run only `FILTER=nativeKubernetesIsolatedRecovery`. It powers off both disposable guest nodes while an offline VM has a disk and active sessions. If it preserves a failed cluster, inspect the printed private directory with the same checkout CLI; never prune disks or delete an unverified VM by name.

Native-test cautions:
- Prefer `FILTER=`. The unfiltered native suite pulls images and garbage-collects Apple's shared image store, which the user's own images live in.
- Native tests create and remove their own containers and networks. Pulled base images (Alpine, Python, CoreDNS, PostgreSQL, …) stay cached on purpose; don't prune them.
- Private verifier gateways must not leave a `dockair-anchor-default` behind: start them with `DOCKAIR_DEFAULT_NETWORK_ANCHOR=0`, which `runtime/pod/verification_gateway.py` sets by default. DockAir 0.22.0 replaces an anchor whose creating store is gone. 0.21.0 does not: if `dockair status` says `stopped default network anchor belongs to a different DockAir store`, confirm the mount source no longer exists (`container inspect dockair-anchor-default`), then run `container delete dockair-anchor-default`. Also remove leftover `dockair-retag-*` / `dockair-race` tags after native runs.
- A connected corporate VPN blocks host→guest traffic (EPIPE / "Broken pipe"). If network tests fail that way, ask the user to disconnect before debugging DockAir.

## The installed gateway vs a development build

The user's everyday DockAir is installed at `~/.local/bin/dockair`, and its gateway serves `~/.dockair/docker.sock` (Docker context `dockair`). A development build in `bin/dockair` uses the same data directory by default.

- Test a dev build in isolation with a private data directory, whose socket defaults to `DATA_DIR/docker.sock`: `./bin/dockair serve --data-dir "$TMPDIR/dockair-dev"`. Keep socket paths under 103 bytes. Native tests already start their own private gateways.
- To swap the real gateway to a dev build: `dockair stop && ./bin/dockair start`. Running containers survive a gateway restart.
- After a change lands on `main`, refresh the installed copy with `./install.sh --binary bin/dockair --non-interactive`, then `dockair stop && dockair start`.

## How changes are made here

- **Match Moby, not memory.** Check Docker behavior against the Moby v26.1.0 source (API v1.45), and cite file and lines in docs or comments when the behavior isn't obvious.
- **One feature or fix per commit**, with its code, a test that fails without it, and docs together. Where the Docker CLI can drive it, prefer a test through the real CLI. Update `docs/COMPATIBILITY.md` whenever behavior changes, plus README, `IMPLEMENTATION.md` and `VERIFICATION.md` as relevant.
- **Run `make check` before every commit.** Mention any native tests you ran.
- **Unsupported options fail loudly:** return HTTP 501 naming the feature, never silently ignore a request. Values that merely restate the guest's defaults may be accepted.
- New verification scripts use TypeScript on Bun. Existing JavaScript stays on Node.js 26.
- CI builds on hosted runners with Xcode 27.2. Expressions that type-check instantly on a local toolchain have hung CI compilers before, so keep heavy literal and closure expressions explicitly typed. Check `gh run list` after pushing.
- Apple Container 1.8.x only. The adapter rejects other runtime versions; don't widen that guard without native verification. Ask the user before host-level changes: upgrading Apple Container, changing kernels, `container system stop` or reset.
- Never name the corporate VPN product in commits, docs, tests or logs. Describe it generically ("a corporate VPN").
- Commit the research notes (`docs/0*.md`, `docs/README.md`) only when the user asks.
- Releases follow `docs/RELEASING.md`: bump `Sources/DockAirCore/Version.swift`, check the unsigned preview, then tag `vX.Y.Z`.
