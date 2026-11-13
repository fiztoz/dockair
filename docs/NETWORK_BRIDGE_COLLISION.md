# Native networking: bridge reuse across networks (mechanism observed)

Status: **mechanism observed on this host; not fixed upstream; opt-in
mitigation for the built-in bridge implemented**. This supersedes the "overlapping startup" framing in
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

## Upstream state (checked 2026-11-13)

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

## Consequences for DockAir

- Starting workloads sequentially is **not** a sufficient control. The
  [Phase 2 profile](PHASE2.md)'s ordering has not been re-examined against this
  mechanism, so its pass should not be read as evidence that sequencing is safe.
- Any flow that empties a network and later reuses it while another network is
  active can break both networks. Using `default` after a user network has
  started is the common case.
- Keeping one idle guest attached to every network avoids the failure in the
  probes. DockAir applies this as described next.

## Mitigation in DockAir

Managed networks already have an anchor in practice: the
[service DNS](SERVICE_DNS.md) helper starts before the first workload that
selects the network as its primary and stays attached until the network is
removed. The built-in bridge has no helper, so it is the exposed network.

Set `DOCKAIR_DEFAULT_NETWORK_ANCHOR=1` in the gateway's environment to keep one
idle helper VM, `dockair-anchor-default`, attached to the built-in network:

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
- Starting the gateway without the variable removes a helper it owns.

The helper is **not started** while other networks have running guests and the
built-in network has none, because starting the built-in network's first guest
is itself the step that can take over another network's bridge. Status then
reports it as deferred and the gateway retries every five seconds. Enable the
option while no other network has running guests, for example after
`docker compose down`.

Not covered:

- A managed network used only as a secondary attachment has no service DNS
  helper and so no anchor.
- Guests started by other clients of the runtime, and native networks DockAir
  did not create.
- A helper that exits while it is its network's only guest leaves a short gap
  before reconciliation restarts it.
- State that had already collided before the helper started.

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
