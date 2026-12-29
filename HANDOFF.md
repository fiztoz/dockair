# DockAir handoff — 0.25.0

## Current baseline

DockAir targets Apple Silicon, macOS 26+ and Apple Container 1.8.x. The Swift package pins apple/container 1.8.0 and apple/containerization 0.60.1. The gateway exposes Docker API 1.41–1.45 and reports Engine 26.1.0. [Compatibility](docs/COMPATIBILITY.md) is the support contract; the [roadmap](docs/08_big_picture_and_strategic_roadmap.md) includes research, not promises.

- 0.22.1 fixed reconnection following XPC invalidation and restart handling for undated native stops. Recreate clients per operation; never replay a mutation whose result is unknown.
- 0.22.2 added storage, Helm and opt-in HTTP Ingress verification and fixed oversized chunked uploads and the initial NodePort connection race.
- 0.23.0 added one optional worker, worker-only and two-node recovery, and disk flushes before successful create, load and start. Worker-local volumes are not replicated. Independent image pulls and unsynced application writes do not inherit those guarantees.
- 0.24.0 added [experimental foreground jobs](docs/KUBERNETES.md#run-an-offline-job-in-a-separate-vm) to the macOS CLI. [Cloud](docs/CLOUD.md) and [Desktop](docs/DESKTOP.md) are separate source builds, not installed by the package or archive. See [verification evidence](docs/VERIFICATION.md) and the [release procedure](docs/RELEASING.md).

- 0.25.0 adds foreground runtime waiting, readiness-aware background startup, recovery after interrupted waits with preserved start times, `resources`, `k8s doctor` and durable isolated-job results. [Verification](docs/VERIFICATION.md) distinguishes simulated interruptions from actual host sleep or reboot. [Preview recovery](docs/RELEASING.md#when-only-the-installer-could-not-acquire-a-mac) never applies to release tags.

## Invariants to preserve

Use private stores, sockets and explicit kubeconfigs. Never fall back to the default Kubernetes context. XPC inventory preserves sub-second creation dates and sees cluster nodes hidden by the CLI. Check the runtime root, cluster identity, node roles and dates, and the entire worker prefix before deletion. Keep endpoint recovery addresses until both nodes are verified. Never use 0.22.2 or older to mutate a store with a two-node cluster.

Normal Pods share a node VM. The isolated runner accepts a host-supplied command, not work from arbitrary cluster users. Check the scheduling gate, UID, native configuration, ownership label and creation date. Never adopt a VM by name or replay an ambiguous start. Keep the receipt and use the same version and data directory for recovery. Finish or clean every job before downgrading to 0.23.0 or earlier; older writers discard isolated-job receipts.

## Next verification

For 0.26.0, prioritize Kubernetes parity: investigate isolated job logs and exec, controlled networking and storage without falling back to a shared node runtime. Keep external load balancing and general runtime integration separate from the verified local forwarding path. Test host sleep and restart only with explicit permission.

1. Run the [native Linux test](docs/CLOUD.md#opt-in-kvm-verification) on an authorized KVM host with a known guest kernel and marker-producing initramfs. The ARM64 Linux build and 12 socket tests passed; a real VMM boot has not been verified.
2. Verify [View in Orchard](docs/DESKTOP.md#view-in-orchard) before and after renaming a disposable DockAir container. The model and generated link passed; GUI navigation has not been observed.
3. Keep full CRI integration separate from the offline prototype. A RuntimeClass alone does not provide VM isolation. Reproduce intermittent Helm reader and progress-deadline failures before changing timeouts.

Run `make check` before each commit and the Python pod suite before packaging. Use [filtered native tests](docs/VERIFICATION.md) with the default network anchor disabled. Do not prune shared images, signal host VM processes, change the global Xcode selection or stop the Apple service to simulate an outage. Consult [AGENTS.md](AGENTS.md) for development safeguards.
