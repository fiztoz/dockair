# Networking blocker: overlapping native VM startup

Status: **reproduced without a DockAir gateway; not fixed**. A verified,
standalone native-CLI [follow-up was posted on existing upstream issue #2051](https://github.com/apple/container/issues/2051#issuecomment-6813681000).
The public comment contains no project branding or personal paths. Upstream
[PR #2357](https://github.com/apple/container/pull/2357) proposes a fix, but has
not been tested here. This record does not claim that the reported bridge-ifnet
collision mechanism has been independently confirmed on this host.

## Observed behavior

On Apple Silicon, macOS **27.0.1 (26A434)**, Apple Container CLI/server **1.7.1**,
and stock guest init **0.54.0**, three small guests reproduce the problem:

- A Python HTTP app on the native `default` network, published on an automatically
  selected **loopback-only** host port.
- A CoreDNS resolver on a separate disposable native network, answering only a
  static `probe` record. No external DNS is needed.
- An unprivileged, read-only Alpine client on the resolver's network. Its
  `/etc/resolv.conf` is a read-only bind of a private file, updated in place when
  the resolver moves after restart.

The resolver starts first. Starting the app and client **concurrently** then
produces this sequence:

1. The app's published HTTP endpoint becomes reachable.
2. The client's DNS lookup times out. Its address and connected route match the
   resolver's subnet, but its neighbor entry for the resolver becomes `FAILED`
   after six ARP probes. SDK metadata reports distinct IP and MAC addresses;
   the app and resolver networks do not overlap. CoreDNS has announced its
   version and listener.
3. Restarting the resolver, then updating the existing resolver file, restores
   the client's lookup.
4. Deleting the client leaves the app reachable.
5. **Deleting the resolver breaks the app's published HTTP**, before the peer
   network itself is deleted. The app still responds on loopback inside its
   own guest, and its interface remains up. Deleting the now-unused peer network
   does not restore host HTTP.

A control with the **same resources and operations**, but with the app already
HTTP-ready before the peer starts, passes both DNS lookups and every HTTP probe,
including after peer teardown. This corrects an earlier confound: the passing
same-gateway control was also sequential, so client count alone was never an
established explanation. The native-only control also changes when the peer
network is created: app-first creates it only after the app is HTTP-ready.
Consequently this comparison does not isolate overlapping startup as the sole
cause or establish that concurrency is necessary.

## Evidence ledger

| Run | Outcome / inference |
|---|---|
| Earlier concurrent resolver-file test + Compose Watch, init 0.52.1 and 0.54.0 | DNS timeout and later host HTTP loss; neither an init-version explanation nor a verified gateway fix. |
| New Swift discriminator, serial | Passed in 7.785 s and again in 8.039 s with the final guards; independent direct-native peer operations alone are insufficient to trigger the failure. |
| New Swift discriminator, overlapping startup | DNS failed through ten probes over roughly 53 s; not just a single missed startup packet. |
| Short overlapping discriminator, one lookup per phase | Reproduced both symptoms in 12.755 s; ARP failure precedes resolver restart, host HTTP loss follows resolver deletion. |
| **Native-CLI-only control, serial** | All DNS and HTTP probes passed. No DockAir gateway participated. |
| **Native-CLI-only control, overlapping startup (two runs)** | Both reproduced the same ARP failure, recovery after resolver restart, and host HTTP loss after resolver deletion. No DockAir gateway participated. |

In the native-CLI-only runs, every create/start/stop/exec/delete and network
operation used Apple's `container` executable. DockAir's Swift harness was used
**only for read-only SDK inventory bookends**. Both postflight checks passed,
including the failing overlap experiment: the existing stopped builder, one
network, zero native volumes and all 30 exact image-reference/digest pairs were
preserved. No services, runtime defaults, Docker contexts or shared builder were
changed. No images were pulled or pruned.

Retained local evidence (ignored build artifacts, not release assets):

- `.build/temp/network-repro-serial-2.log`
- `.build/temp/network-repro-overlap-2.log`
- `.build/temp/network-repro-overlap-3.log`
- `.build/temp/network-native-cli-serial.log`
- `.build/temp/network-native-cli-overlap.log`
- `.build/temp/network-native-cli-overlap-repeat.log`
- `.build/temp/network-repro-serial-final.log`
- `.build/temp/network-startup-offline-check.log`
- `.build/temp/repro-native-cli-network.py` — the local native-only control used
  for the report. It has not been promoted to a supported public script.

## Repeat the opt-in regression

Run alone against an already-running runtime with the required images cached:

```sh
DOCKAIR_TEST_NETWORK_REPRO=1 \
DOCKAIR_TEST_NETWORK_REPRO_MODE=serial \
DOCKAIR_INIT_IMAGE=ghcr.io/apple/containerization/vminit:0.54.0 \
make test-native FILTER=nativeConcurrentNetworkStartupIsolation
```

Repeat with `DOCKAIR_TEST_NETWORK_REPRO_MODE=overlap`. The latter is an
**expected reproducer of the open failure**, not a green acceptance case; it is
not included in `make test-phase2`. It uses private gateway/configuration/state,
records peer ownership, awaits active tasks before teardown, refuses deletion
when ownership or attachment checks fail, and compares the native inventory on
both success and failure. Uncertain cleanup retains its private ownership ledger
and baseline; do not broadly prune resources to recover from a failed check.

During harness validation, an incorrectly unstripped CIDR and an unconsumed
throwing task group initially masked a setup error. Those were fixture defects,
not evidence of the networking bug; the serial/overlap results above were taken
after correcting them. The task group now consumes child results explicitly.

## What this establishes — and what it does not

The failure does **not require Compose Watch, archive uploads, Docker API
translation, or a DockAir gateway**. The remaining fault lies in the behavior of
the native Apple Container/networking stack or its host environment. The exact
implementation mechanism has not been established; this record does not assign
blame to vmnet, Virtualization.framework, address allocation, or a specific
upstream source function.

The local source path reviewed is runtime bootstrap → native network allocation
→ `NonisolatedInterfaceStrategy` → `NATNetworkInterface.device()` →
`VZVmnetNetworkDeviceAttachment`. No speculative patch, global startup lock,
service reset, or system configuration workaround has been applied.

The verified operational control is to start workloads sequentially and wait for
readiness before starting the next peer. This is **not** a guarantee for arbitrary
Compose stacks or other clients, and an invocation-local parallelism limit would
not coordinate every client of Apple's runtime. The [Phase 2 profile](PHASE2.md)
remains a bounded sequential acceptance result.

The published standalone script was validated app-first → resolver-first →
app-first: **7.673 s pass / 11.608 s reproduced failure / 7.676 s pass**, without
service restarts. All three restored the CLI-inspected identities/states; this
standalone inventory excludes hidden infrastructure image references and must
not be confused with the earlier full SDK bookends. Local artifacts:
`.build/temp/upstream-network-repro.py`, `.build/temp/upstream-network-comment.md`,
and `.build/temp/upstream-standalone-*.log`.

Next: follow the upstream investigation or separately authorize a trial of the
proposed fix. No candidate patch, service restart, reinstall or broader host
diagnostic collection was performed as part of posting the follow-up.
