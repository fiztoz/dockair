# DockAir handoff — 0.27.0 candidate (unreleased)

## Current baseline

DockAir targets Apple Silicon, macOS 26+ and Apple Container 1.8.x. The Swift package pins apple/container 1.8.0 and apple/containerization 0.60.1. The gateway exposes Docker API 1.41–1.45 and reports Engine 26.1.0. [Compatibility](docs/COMPATIBILITY.md) is the support contract; the [roadmap](docs/08_big_picture_and_strategic_roadmap.md) includes research, not promises.

- 0.22.1 fixed reconnection following XPC invalidation and restart handling for undated native stops. Recreate clients per operation; never replay a mutation whose result is unknown.
- 0.22.2 added storage, Helm and opt-in HTTP Ingress verification and fixed oversized chunked uploads and the initial NodePort connection race.
- 0.23.0 added one optional worker, worker-only and two-node recovery, and disk flushes before successful create, load and start. Worker-local volumes are not replicated. Independent image pulls and unsynced application writes do not inherit those guarantees.
- 0.24.0 added [experimental foreground jobs](docs/KUBERNETES.md#run-an-offline-job-in-a-separate-vm) to the macOS CLI. The 0.24.0 package and archive did not install [Cloud](docs/CLOUD.md) or [Desktop](docs/DESKTOP.md). See [verification evidence](docs/VERIFICATION.md) and the [release procedure](docs/RELEASING.md).

- 0.25.0 added foreground runtime waiting, readiness-aware background startup, recovery after interrupted waits with preserved start times, `resources`, `k8s doctor` and durable isolated-job results. [Verification](docs/VERIFICATION.md) distinguishes simulated interruptions from actual host sleep or reboot. [Preview recovery](docs/RELEASING.md#when-only-the-installer-could-not-acquire-a-mac) never applies to release tags.
- 0.26.0 adds isolated-job logs, attached exec, loopback forwarding and [named disks](docs/KUBERNETES.md#keep-data-across-isolated-jobs), hardens Pod admission and adds [local LoadBalancer access](docs/KUBERNETES.md#open-a-local-loadbalancer). The pull watchdog now claims a stall atomically with the progress sample.
- 0.27.0 pairs Desktop and the CLI in the [unified installer](docs/INSTALLATION.md#unified-mac-installer-unreleased). LinuxPod helpers are optional. The archive omits Desktop, and Cloud remains separate. Use a matching gateway for Docker Hub image inspection. For GUI fixtures, launch the app executable directly, not through an `exec` wrapper.

## Invariants to preserve

Use private stores, sockets and explicit kubeconfigs. Never fall back to the default Kubernetes context. XPC inventory preserves sub-second creation dates and sees cluster nodes hidden by the CLI. Check the runtime root, cluster identity, node roles and dates, and the entire worker prefix before deletion. Keep endpoint recovery addresses until both nodes are verified. Never use 0.22.2 or older to mutate a store with a two-node cluster.

Normal Pods share a node VM. The isolated runner accepts a host-supplied command, not work from arbitrary cluster users. Check the scheduling gate, UID, native configuration, ownership label and creation date. Never adopt a VM by name or replay an ambiguous start. Keep the receipt and use the same version and data directory for recovery. Finish or clean every job before downgrading to 0.23.0 or earlier; older writers discard isolated-job receipts. Never let 0.25.0 or earlier rewrite a store with named disks. Cleanup retains disks. Verify the original receipt, creation time, mount and other attachments; deletion is explicit and destructive.

## Next verification

Before tagging, verify the reviewed commit and version on `main`, passing CI and an unsigned preview that upgrades the published v0.26.0 CLI to 0.27.0. The earlier installer pass upgraded v0.25.0 to a development 0.26.0 build. Hosted Developer ID signing and notarization still need verification on the authorized tag. See [release checks](docs/RELEASING.md).

A [two-node interruption test](docs/VERIFICATION.md#isolated-jobs-across-a-two-node-outage-0260) verified synced disk recovery, not a real Mac reboot. Test host sleep or restart only with explicit permission. Keep the local LoadBalancer read-only: no external IP or cloud controller is provisioned.

1. Run the [native Linux test](docs/CLOUD.md#opt-in-kvm-verification) on an authorized KVM host with a known guest kernel and marker-producing initramfs. The ARM64 Linux build and 12 socket tests passed; a real VMM boot has not been verified.
2. Verify [View in Orchard](docs/DESKTOP.md#view-in-orchard) before and after renaming a disposable DockAir container. The model and generated link passed; GUI navigation has not been observed.
3. Keep full CRI integration separate from the offline prototype. A RuntimeClass alone does not provide VM isolation. Reproduce intermittent Helm reader and progress-deadline failures before changing timeouts.

Run `make check` before each commit and the Python pod suite before packaging. Use [filtered native tests](docs/VERIFICATION.md) with the default network anchor disabled. Do not prune shared images, signal host VM processes, change the global Xcode selection or stop the Apple service to simulate an outage. Consult [AGENTS.md](AGENTS.md) for development safeguards.
