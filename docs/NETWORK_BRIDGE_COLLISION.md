# Native networking: bridge reuse across networks (mechanism observed)

Status: **reproduced on macOS 27.0.1; fix verified on macOS 27.3 with the same Apple Container 1.7.1**. This supersedes the "overlapping startup" framing in
[NETWORK_STARTUP.md](NETWORK_STARTUP.md): concurrency is not required. The fault
is in the native Apple Container / vmnet stack, not in DockAir.

Host: Apple Silicon, macOS 27.0.1 (26A434), Apple Container 1.7.1 (`a15b460`),
vminit 0.54.0. Observed 2026-11-13 against the installed stock runtime, with no
service restart, helper substitution, route change or security change. Runtime
inventory and host interfaces returned to baseline after every run.

## Trigger

A network that once had a guest, dropped to zero guests, and later gets a guest
again **while another network is using the bridge name it used before**.

The host bridge (`bridge100`, `bridge101`, …) exists only while a network has at
least one attached guest. A network that has already had a bridge comes back on
the same bridge name, even when another network now owns it.

## Minimal sequential reproduction

Two fresh user networks A and B, two Alpine guests, one operation at a time
(`history-b-first` in the probe script, identical on a repeat run):

| Step | Host bridge state | Effect |
|---|---|---|
| start a1 on A | `bridge100` = A's gateway, member `vmenet0` | fine |
| remove a1 | no bridge | — |
| start b1 on B | `bridge100` = B's gateway, member `vmenet0` | fine |
| start a2 on A | `bridge100` = **A's gateway**, member `vmenet1`; b1's `vmenet0` is in no bridge; B's route is gone | b1 loses its gateway and host access |
| remove b1 | **`bridge100` destroyed**; a2's `vmenet1` is in no bridge; A's route is gone | a2 loses its gateway and host access |

Controls, same script:

| Sequence | Result |
|---|---|
| a1 running on A, then b1 on B (`control-a-first`) | A on `bridge100`, B on `bridge101`; all checks pass, including after removing b1 |
| A and B fresh, b1 first, then a1 (`fresh-b-first`) | B on `bridge100`, A on `bridge101`; all checks pass |
| builtin `default` in place of A, b1 first, then a guest on `default` (`default-b-first`) | same failure as the minimal reproduction |

So prior bridge history on the returning network is required; overlap is not.
The fresh-network control shows that guest start order alone does not trigger it.

## How this explains the original report

The instrumented resolver-first run of the published reproducer shows the same
transition:

1. Resolver starts: `bridge100` = 192.168.65.1 (peer network), member `vmenet0`.
2. App (`default`) and client (peer) start: `bridge100` = 192.168.64.1, members
   `vmenet1` and `vmenet2`; the resolver's `vmenet0` is in no bridge and the
   192.168.65 route is gone. The client cannot ARP the resolver.
3. Resolver restarts: its new interface joins `bridge100`, so DNS recovers.
4. Resolver is deleted (last peer guest): `bridge100` is destroyed while the
   app's interface still exists. The host route for the app's address falls to
   `en0`, host ping fails, and the published port fails. The guest still serves
   HTTP locally.

The app-first control has `default` on `bridge100` and the peer on `bridge101`
throughout. `default` had bridge history in both runs; what differed is whether
its old bridge name was free when it came back.

In step 2 the peer-network client and the default-network app were members of
the same host bridge. Traffic between them was not tested; this is an observed
membership, not a demonstrated isolation bypass.

## What the container source does

From the 1.7.1 source (trace in `.build/temp/bridge-collision/source-trace.md`):

- Each network has one `container-network-vmnet` helper. It calls
  `vmnet_network_create` once at helper start and holds the reference for its
  lifetime (`Sources/Services/NetworkVmnet/Server/ReservedVmnetNetwork.swift`).
- Each guest start passes a serialized copy to the per-container runtime helper,
  which attaches it with `VZVmnetNetworkDeviceAttachment`.
- The repository never creates, names or destroys bridges. Bridge lifetime and
  naming are entirely inside vmnet.
- A published port is a listener in the runtime helper that makes a plain host
  TCP connect to the guest address. It depends on the host route through the
  bridge, which is why it fails when the bridge disappears.

Where the remembered bridge name is stored inside vmnet is not visible from the
source or from these probes.

## Upstream state

Contributors reported a macOS fix in the [27.3 beta](https://github.com/apple/container/issues/2051#issuecomment-6927002929)
and [release candidate](https://github.com/apple/container/issues/2051#issuecomment-7660806540).
On December 21, 2026, issue #2051 and [PR #2357](https://github.com/apple/container/pull/2357)
were still open. No patched helper or Container upgrade was needed here.

On [macOS 27.3 (26C62)](https://developer.apple.com/news/releases/release-20261214e/)
with stock Container 1.7.1, A released `bridge101`, B took it, and A returned
on **`bridge102`**. Both teardown orders passed twice, including outbound TCP.
The existing default anchor occupied only `bridge100`. With that anchor retired,
the [resolver-first regression](NETWORK_STARTUP.md#repeat-the-opt-in-regression)
also passed, including host HTTP after deleting the peer network.

### November 13 investigation

- [Issue #2051](https://github.com/apple/container/issues/2051) is open, labelled
  `stability` and assigned, with no maintainer comment. An August comment there
  measured the same reconfigure-then-destroy sequence on 1.2.1. These probes
  confirm it on 1.7.1 with a smaller sequential case.
- [PR #2357](https://github.com/apple/container/pull/2357) is open and
  unreviewed, head unchanged at `9381f300`. It holds a vmnet interface per
  network for the helper's lifetime. It passed the reproducers here; see the
  test section below.
- 1.7.1 is the latest release. `main` has no networking change since the tag.
- Closed issue #953 describes a similar symptom and was attributed to vmnet.

## Consequences for DockAir on affected hosts

- Starting workloads sequentially is **not** a sufficient control. The
  [Phase 2 profile](PHASE2.md)'s ordering has not been re-examined against this
  mechanism, so its pass should not be read as evidence that sequencing is safe.
- Any flow that empties a network and later reuses it while another network is
  active can break both networks. Using `default` after a user network has
  started is the common case.
- Keeping one idle guest attached to every network avoids the failure in the
  probes. DockAir applies this as described next.

## Mitigation in DockAir

The CLI selects the policy at gateway startup. On macOS 27.3 or newer it skips
the built-in anchor and the bridge-history and mixed-start checks. The owner
can retire its old anchor even with guests on other networks, still subject
to the ownership and lease checks below. Set `DOCKAIR_DEFAULT_NETWORK_ANCHOR=1`
to force the earlier policy. Embedded gateways retain their existing opt-in API.

On all versions, DockAir keeps a service DNS helper on each managed network selected by a workload,
including secondary attachments. The resolver file still points to the primary
network. A new network records its first helper start before the native RPC.
Older records with unknown bridge history get the same conservative handling as
previously used networks. Under the earlier policy, if such a network is empty while another network has
running guests, DockAir defers the helper start. Recreating the empty network
gives it a fresh native identity.

The CLI gateway keeps an idle helper VM, `dockair-anchor-default`, attached to
the built-in network by default **before macOS 27.3**:

- It is ensured on every reconciliation pass, before supervision or service DNS
  can start a guest elsewhere, so it is up before the gateway accepts requests.
- It runs the pinned CoreDNS image bound to guest loopback only, with a
  read-only root, one vCPU and a 200 MiB limit. Idle resident memory was
  80–165 MB in the probes.
- Like service DNS helpers it appears in native `container list` but not in
  Docker lists, counts or network membership, and it keeps running while the
  gateway is stopped.
- `dockair status` prints its state; `GET /dockair/status` reports it as
  `defaultNetworkAnchor`.
- Setting `DOCKAIR_DEFAULT_NETWORK_ANCHOR=0` opts the CLI out. On reconciliation,
  it retires only an anchor whose config mount belongs to the same state directory.
  Gateways sharing that helper hold a shared file lock on its mounted configuration
  directory. The owner must acquire an exclusive lock and recheck the native
  container before removing it. It also defers removal if the helper is the last
  built-in network attachment while another network has running guests.
  `dockair status` explains a deferred removal. The opted-out owner retries
  while running. macOS releases a gateway's shared lock when its process exits.
  Embedded gateways opt in with `anchorDefaultNetwork: true`.
- A helper whose creating store no longer exists has no owner left to start or
  retire it, and no gateway can lock its missing configuration directory. An
  enabled gateway deletes such a helper and creates its own. A stopped helper
  is deleted without force; a running one only when no other network has running
  guests (status explains the deferral). If the creating store still exists,
  only its owner may restart it, even when its anchor directory is gone.
  Private verifier gateways started through `runtime/pod/verification_gateway.py`
  default to `DOCKAIR_DEFAULT_NETWORK_ANCHOR=0`, so they no longer leave one behind.

The helper is **not started** while other networks have running guests and the
built-in network has none, because starting the built-in network's first guest
is itself the step that can take over another network's bridge. Status then
reports it as deferred and the gateway retries every five seconds. With protection
enabled, a default-network workload start also checks live attachments and returns
a conflict if it would make that unsafe transition. Retry once the other networks
are idle or the built-in network is safely anchored.

Not covered:

- Reattachment by an independent Apple client or an older DockAir gateway that
  does not participate in the shared lock. Each DockAir store still tracks its
  own managed-network history. Native networks DockAir did not create remain
  outside this protection.
- A helper that exits while it is its network's only guest leaves a short gap
  until reconciliation can safely restart it.
- State that had already collided before the helper started.

### Opossum on a fresh project network

On November 22, two fresh Opossum 1.1.0 projects used the same checked-in application and cached images on stock Apple Container 1.7.1. Opossum's dry run showed that it initializes each named database volume with a temporary container on the built-in network, then starts that database on the project network. This sequence crosses the two networks while services are starting. [Four-service example](../examples/compose-opossum/README.md)

| Observation | Opossum alone | DockAir default anchor started first |
| --- | --- | --- |
| PostgreSQL and Redis inside their guests | Ready on loopback | Ready on loopback |
| Python API to the actual database IPs | TCP timed out for PostgreSQL and Redis | Authenticated `SELECT 1` returned `1` and Redis `PING` returned `PONG` |
| Guest lookup of `postgres`, `cache` and the project-qualified PostgreSQL name | Temporary resolution failure | Name did not resolve |
| Project startup | API stayed unhealthy until the verifier interrupted startup at 150 seconds. Nginx never started. | Opossum started the three requested backend services in 4.69 seconds. |

In each run Apple's host DNS server on `127.0.0.1:2053` returned the project-qualified IPs. The guest used its vmnet gateway as its nameserver. The Mac had no registered Opossum domain. With the anchor running, `bridge100` held the default gateway `192.168.64.1` and one guest. `bridge101` held `192.168.65.1` and all three Opossum guests. Host routes for both database IPs used `bridge101`. The unanchored peer timeouts were recorded while the backends were ready. The unanchored host route snapshot was collected after rollback, so it cannot identify the interface in use at the time of those timeouts.

On affected hosts, run `dockair start` first and confirm `Default network anchor: running` with `dockair status`. Name-based ingress through Nginx also needs a macOS resolver that sends the selected domain to Apple’s container DNS server. Opossum’s default domain can be registered once with `sudo container system dns create opossum`. [Opossum 1.1.0 DNS setup](https://github.com/suruseas/opossum/tree/v1.1.0#setup-once)

Both runs removed their project resources. The anchored comparison also retired its private anchor and restored the original CLI inventory, including one stopped builder, the built-in network, zero volumes and 38 CLI-visible image references. The two local receipts are `.build/temp/developer-opossum-hQ4ZlW1i/upstream-x2gt0zpj/` and `.build/temp/developer-opossum-hQ4ZlW1i/anchored-teqvrux3/`.

In a third run, the ordinary macOS resolver routed `dockair.test` to `127.0.0.1:2053` and DockAir’s normal default anchor held the built-in bridge. Opossum 1.1.0 started all four services. macOS resolved Nginx’s project-qualified hostname to its guest IP. Both that hostname and the published loopback port served the health response containing the authenticated PostgreSQL result and Redis `PONG`. The Redis counter advanced from zero to one through Nginx. Teardown restored the starting native inventory. The single `nativeUpstreamOpossumIngress` case passed in 13.378 seconds. Its local xUnit receipt is `.build/temp/attended-interop-2DTZLGAS/resolver-opossum-56cyakea/ingress-swift-testing.xml`. [Reproduce the upstream check](../examples/compose-opossum/README.md#verify-upstream-ingress-on-a-configured-mac)

### Two DockAir gateways sharing the built-in bridge

On stock Apple Container 1.7.1, two separately launched release CLI processes
used different sockets and state directories. The first created the helper.
The second started a service on a managed network and resolved its network
alias. With the pre-change binary, restarting the first gateway with
`DOCKAIR_DEFAULT_NETWORK_ANCHOR=0` removed the helper while the second was
still running. Both controls observed the loss.

With the current release, the helper kept its native start time. The second
gateway started an HTTP service on the built-in bridge, served the expected
body on its published Mac loopback port, and resolved the managed service
alias again. After removing both workloads, the second gateway alone still
held the helper. Its exit let the opted-out owner retire the helper. The test
restored the starting native inventory and passed in 12.757 s.

To repeat, use a started stock runtime, cached Python and CoreDNS images, and
an initially absent `dockair-anchor-default` so the fixture can create its own
helper. The executable comes from the current release build.

```sh
make build
DOCKAIR_TEST_SHARED_ANCHOR=1 make test-native FILTER=nativeTwoGatewaysShareDefaultBridgeUntilLastConsumerExits
```

### Earlier single-gateway comparison

Verified natively through a private gateway on 2026-11-13, two runs: with the
option off, a peer-network container lost its gateway when a container started
on the built-in bridge, and that container lost host access when the peer was
removed. With it on, both stayed reachable through the same sequence, the
helper stayed out of `docker ps -a` and `docker network inspect bridge`,
survived gateway shutdown, and was removed by the next start without the
option. Six unit tests cover start, deferral, joining an occupied built-in
network, restart, foreign-name refusal and opt-out.

## Anchor-guest probes

One idle Alpine guest per network, started before the network's other guests
and removed last:

| Scenario | Result |
|---|---|
| Anchors on A and B, then the minimal failing sequence (`anchor-history-b-first`) | A stays on `bridge100`, B on `bridge101`; every gateway and host check passes |
| Anchors on `default` and B, then the `default` failing sequence (`anchor-default-b-first`) | same; all checks pass |
| Anchor on `default` only; B empties, C starts, B returns (`anchor-default-only`) | B and C collide on `bridge101`; `default` is unaffected |

So the anchor has to cover every network, not just `default`. Each scenario ran
once.

Cost seen in these runs: an anchor's VM process was 200–355 MB resident shortly
after boot and 80–165 MB once idle, per network, with a 256 MB guest limit.
Start-up adds about two seconds per network.

An anchor must start while its network's old bridge name is free. Starting one
on a network with bridge history while another network holds that name would
itself trigger the collision, which is why the gateway defers in that state.

## Upstream PR #2357 tested (2026-11-13)

At the PR author's request the patch was run against the reproducers. Result,
posted as
[a reply on #2051](https://github.com/apple/container/issues/2051#issuecomment-6855674625):

| Network helper (with a locally built stock runtime helper) | Minimal sequence | `default` variant | Published resolver-first script |
|---|---|---|---|
| Local build, unpatched | fails as the installed build does (1 run) | not run | not run |
| Local build with the PR's three-file diff on 1.7.1 | passes (2 runs) | passes (1 run) | passes (1 run) |

With the patch each network holds its own bridge from creation, `default`
included, and no bridge or `vmenet` interface remained after network deletion
or `container system stop`. Immediately after `network create` the anchor's
`vmenet` was visible before its bridge. Crash paths, the stranded-subnet limit
the PR describes, `main` and macOS 26 were not tested.

How it was run, for a future repeat:

- The API server loads plugins from `/usr/local/libexec/container-plugins`
  before the installed ones and skips a later plugin of the same name. A
  symlink there to a user-owned folder (one `sudo`) lets locally built
  `container-network-vmnet` and `container-runtime-linux` replace the installed
  plugins after a `container system stop` / `start`, without modifying
  installed files or data.
- A plugin under a different name does not work for guests: the runtime helper
  only attaches to a plugin named `container-network-vmnet`.
- The installed helpers were restored by emptying that folder and restarting.
  A control run passed afterwards and containers, networks, volumes, CLI-visible
  images, the launch plist and the installed helper hash matched the pre-trial
  record.

### Standalone LinuxPod on a stock managed network

On November 23 a standalone LinuxPod and a stock container requested
addresses on one disposable network created by the release-signed Apple
Container 1.7.1 service. The supervisor used the pinned Containerization
0.54.0 SDK and ad-hoc signing with the virtualization entitlement. The
network helper allocated both addresses and its serialized vmnet reference
deserialized successfully. VZ created the pod on macOS 27.2.1.

Inside the pod, `eth0` reported carrier 0 and the TCP connection to the
stock peer's verified listener failed with `EHOSTUNREACH`. At VM creation
InternetSharing recorded `client and network are in different security domains`.
The same signed binary reproduced the denial from both the checkout under
Desktop and a temporary directory under `/var/tmp`. Closing the pod released
its address while the peer kept its allocation.
Removing the peer and network released the helper and restored the original
inventory. This blocks a standalone ad-hoc supervisor from joining the
stock managed bridge through this attachment path on the tested Mac.

On the same host, two independent opt-in VMs communicated successfully on
a separate, project-owned `VmnetNetwork`. When launched from Desktop,
network creation failed with `VMNET_FAILURE` (1001). The pinned SDK's
`ctr-example` guide recommends `/var/tmp` for this error. From that
location the byte-identical executable created a host-only network using
the virtualization entitlement. Both guests reported carrier 1, distinct
boot IDs and different MAC addresses. Each initiated its own TCP connection
and verified a response to a fresh challenge. Teardown removed the two
interfaces, bridge, subnet route and private disks.

DockAir now uses project-owned vmnet networks in the opt-in
`dockair compose pod up --project-networking` mode. Docker Compose's
four-service upstream fixture ran across three VMs and four such networks.
The Mac reached both published ports. Guest DNS, shared database loopback
and isolation between services on disjoint networks passed on the same run.
[Compose networking and teardown results](VERIFICATION.md#four-service-compose-project-networking)

## Rebuilt-helper blocker (resolved)

The earlier trials failed because a locally built network helper was paired
with Apple's release-signed runtime helper. vmnet refuses that pairing: the
guest starts and gets its address, no `vmenet` interface or bridge is created,
and the InternetSharing daemon logs

```
netrbCreateInterface: client and network are in different security domains
```

SDK version, build configuration, executable location and the private app
root were not the cause. An unmodified copy of the installed helper worked from
the user-plugin folder, the rebuilt stock helper failed there with the installed
runtime helper, and the same rebuilt helper worked once the runtime helper came
from the same local build.

## Daemon-side signature of the collision

For the unpatched helper, the InternetSharing daemon logs this within a few
milliseconds of the interface request for the returning network's guest:

```
mis_bridge_create: <private> already exists, deleting
```

`.build/temp/bridge-collision/trial-networksharing-log.txt` holds the extract.
Use `/usr/bin/log`; `log` alone is a zsh builtin.

## Evidence

Local, ignored, in `.build/temp/bridge-collision/`:

- `bridge_probe.py` — the sequential probe; `probe-*.jsonl` are its runs.
- `instrumented_repro.py` — observation-only wrapper for the published
  reproducer; `snap-*.jsonl` and `run-*.log` are its runs; `summarize.py`
  prints the per-stage bridge state.
- `source-trace.md`, `helper-comparison.md`, `upstream-status.md` — delegated
  read-only reports.
- `cli_repro.sh` — the plain-CLI sequence, run once as written.
- `upstream-followup-comment.md` — the follow-up
  [posted on issue #2051](https://github.com/apple/container/issues/2051#issuecomment-6849268148).
- `verify_anchor.py`, `verify-anchor.jsonl` — the native gateway check of the
  mitigation and its run.

Run the probe alone on an idle runtime with `alpine:3.22` and the init image
cached:

```sh
python3 .build/temp/bridge-collision/bridge_probe.py /private/tmp/probe.jsonl history-b-first
```

It disrupts only its own two guests, checks ownership before deleting, and
leaves no bridge behind.
