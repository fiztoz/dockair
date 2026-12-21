# Networking blocker: native bridge reuse (earlier startup-ordering record)

Status: **superseded on the cause; fixed on macOS 27.3 in local verification**. The mechanism has since
been observed on this host and is recorded in
[NETWORK_BRIDGE_COLLISION.md](NETWORK_BRIDGE_COLLISION.md): a network that loses
its last guest and later gets one again takes over the host bridge another
network is using. Overlapping startup is not required, and starting workloads
sequentially is not a sufficient control. This file is kept as the record of
the earlier investigation; where it attributes the failure to overlap or
ordering, read it with that correction.

Three comments are on upstream issue #2051: the original
[native-CLI reproduction](https://github.com/apple/container/issues/2051#issuecomment-6813681000),
a [sequential reproduction](https://github.com/apple/container/issues/2051#issuecomment-6849268148)
correcting it, and a
[test of PR #2357](https://github.com/apple/container/issues/2051#issuecomment-6855674625),
which passed both reproducers here. The public comments contain no project
branding or personal paths. [PR #2357](https://github.com/apple/container/pull/2357)
is not merged, and the locally hardened candidate has still not been executed
against native networking.

## Earlier deferred follow-up (both problems now explained)

This section paused the upstream patch evaluation and further service-switch
experiments on two problems that were unresolved at the time. Neither is a fix
or a claim of arbitrary multi-network stack support; preserve existing safety
checks and treat affected workload failures as failures.

1. **Native two-network lifetime failure:** bridge reuse, as described above.
   Resolver-first ordering produced it because the peer network took the
   bridge name `default` had used before. Upstream issue #2051 tracks it.
2. **Local stock-control blocker:** the rebuilt network helper was paired with
   Apple's release-signed runtime helper, and vmnet rejects that pairing. The
   InternetSharing daemon logs "client and network are in different security
   domains" and no guest interface is created. Linked-SDK metadata, the staging
   layout and the private data root were not the cause; a runtime helper built
   from the same tree resolves it.

The stock-only trial recorded here stopped at that gate. The original 1.7.1 runtime
was restored, its functional control passed, and full SDK postflight preserved
one stopped container, one network, zero native volumes and 30 exact image
reference/digest pairs. No private trial services remain; installed binaries
were not replaced. Local evidence is retained in
`.build/temp/pr2357-sdk-stock-control.md` and
`.build/temp/pr2357-sdk-stock-control-evidence/` (ignored artifacts).

**When evaluating a helper build again:** use the user-plugin method in
[NETWORK_BRIDGE_COLLISION.md](NETWORK_BRIDGE_COLLISION.md) rather than private
service roots, and pair the network helper with a runtime helper from the same
build. That method gave a valid stock control on 2026-11-13. The hardened
candidate remains unexecuted. Any further service switch requires a new,
explicitly approved window with ownership checks, resource bookends and verified
restoration. Do not change routes or security protections to force a pass.

## Same-machine handoff: retained artifacts

These paths were verified present when this handoff was written. Paths under
`.build/temp/` are relative to the repository root; `/private/tmp/` paths are
absolute. Both are local, untracked artifacts and may disappear after cleanup.
Their presence is not permission to restart the deferred experiments.

Read these records in order before resuming investigation:

1. `.build/temp/pr2357-sdk-stock-control.md` — latest native outcome,
   restoration proof and proposed next discriminator.
2. `.build/temp/pr2357-sdk-rebuild.md` and
   `.build/temp/pr2357-build-mismatch.md` — corrected build commands, artifact
   hashes, linked-SDK diagnosis and compile/fake-test evidence.
3. `.build/temp/pr2357-hardening.md`, `.build/temp/pr2357-hardening.json` and
   `.build/temp/pr2357-hardening.patch` — candidate design, lifecycle tests,
   limitations and the combined patch against the exact stock baseline.
4. `.build/temp/pr2357-native-trial.md` and
   `.build/temp/pr2357-native-trial-plan.md` — earlier control experiments,
   preservation guards and restoration procedure; historical plans are not
   current authorization.

Local workspace map:

| Path | Contents / role |
|---|---|
| `/private/tmp/container-pr2357-eval-w6iqxb8t/source-1.7.1-stock` | Unmodified stock 1.7.1 source control. |
| `/private/tmp/container-pr2357-eval-w6iqxb8t/source-1.7.1-hardened` | Candidate source and fake lifecycle/signal tests; not native-validated. |
| `/private/tmp/container-pr2357-eval-w6iqxb8t/sdk-corrected-jib1364c` | Corrected build outputs: `stock/out/Products/Debug/container-network-vmnet` and `hardened/out/Products/Debug/container-network-vmnet`. These build artifacts are distinct from deployment-signed trial copies. |
| `/private/tmp/container-pr2357-eval-w6iqxb8t/sdk-stock-control-paya1_ta` | Latest stock-only trial: private signed helper, execution record, controller/probe logs and SDK ledgers. |
| `/private/tmp/container-pr2357-trial-aq584ptb` | Earlier trial trees/evidence and the owned private `data/` store reused by the latest control. Its old staged helpers are historical SDK-15 builds, not current candidates. |

`.build/temp/pr2357-workspace.json`, `.build/temp/pr2357-sdk-rebuild.json` and
`.build/temp/pr2357-sdk-stock-control.json` provide the corresponding manifests.
The latest copied evidence packet is
`.build/temp/pr2357-sdk-stock-control-evidence/`; older trial evidence is in
`.build/temp/pr2357-native-trial-evidence/`.

Before any future execution, verify paths, ownership, artifact hashes, current
runtime roots and resource inventory again. Do not execute an old controller
merely because it contains a prior approval flag, reuse a historical SDK-15
helper accidentally, or delete the retained private store as generic temp
cleanup. If artifacts are missing, reconstruct a reviewed plan rather than
assuming the old environment still exists.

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
cause or establish that concurrency is necessary. Later sequential probes showed
it is not: the two orders differ in whether `default`'s previous bridge name was
still free when its guest started.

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

Repeat with `DOCKAIR_TEST_NETWORK_REPRO_MODE=overlap` on an idle runtime with
no anchor or other live guests. The test starts and stops the app first so the
built-in network has bridge history, then starts the resolver before the app
returns. Expect a pass on macOS 27.3; older hosts may reproduce the failure.
It is not included in `make test-phase2`. It uses private gateway/configuration/state,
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
the native Apple Container/networking stack or its host environment. When this
was written the implementation mechanism had not been established. It has since
been observed as host bridge reuse inside vmnet; see
[NETWORK_BRIDGE_COLLISION.md](NETWORK_BRIDGE_COLLISION.md).

The local source path reviewed is runtime bootstrap → native network allocation
→ `NonisolatedInterfaceStrategy` → `NATNetworkInterface.device()` →
`VZVmnetNetworkDeviceAttachment`. No candidate patch has been deployed to the
installed runtime, and no global startup lock, service reset, or host
networking/security workaround has been applied. The later private controls
summarized above temporarily switched services and verified restoration.

Starting workloads sequentially and waiting for readiness was the control
verified at the time. **It is not sufficient:** the sequential reproduction in
[NETWORK_BRIDGE_COLLISION.md](NETWORK_BRIDGE_COLLISION.md) fails with no overlap.
The app-first order passed because `default` took its bridge before the peer
network had a guest, not because the starts were serialized. The
[Phase 2 profile](PHASE2.md) remains a bounded sequential acceptance result; its
ordering has not been re-examined against this mechanism. The CLI gateway’s default bridge anchor
addresses the built-in bridge case.

The published standalone script was validated app-first → resolver-first →
app-first: **7.673 s pass / 11.608 s reproduced failure / 7.676 s pass**, without
service restarts. All three restored the CLI-inspected identities/states; this
standalone inventory excludes hidden infrastructure image references and must
not be confused with the earlier full SDK bookends. Local artifacts:
`.build/temp/upstream-network-repro.py`, `.build/temp/upstream-network-comment.md`,
and `.build/temp/upstream-standalone-*.log`.

Investigation resumed on 2026-11-13 and is recorded in
[NETWORK_BRIDGE_COLLISION.md](NETWORK_BRIDGE_COLLISION.md). The original public
follow-up itself involved no candidate patch deployment, service restart,
reinstall or broader host diagnostic collection; the later private controls
are recorded separately.
