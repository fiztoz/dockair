# Service DNS

DockAir 0.6 adds container names, short container IDs and network aliases on DockAir-created networks. The [Compose DNS example](../examples/compose-dns/README.md) demonstrates a service reaching another service by name without published ports.

## Runtime and cost

The first container on a managed network starts one **256 MiB, one-vCPU CoreDNS helper VM**. DockAir pulls the pinned `coredns/coredns:1.14.7` image through Apple Container. The gateway remains unprivileged; it does not bind host port 53 or install a system DNS service. Default `bridge`, `network_mode: none` and native networks not created by DockAir retain their previous DNS behavior.

Helpers are infrastructure resources: they appear in native `container list`, but not in Docker container lists, counts or network membership. Each carries both the network ownership ID and a service-DNS label. Network deletion checks managed workload references, removes only the matching helper, then removes the network and its generated files. A stopped workload still keeps its network in use.

## Names and isolation

`ServiceDiscovery` constructs each network's address table from persisted metadata and current native snapshots. Both network and container ownership must match. Missing, ambiguous, replaced and stopped containers are excluded; an observed exit overrides a native snapshot still marked running during teardown.

Aliases are case-insensitive DNS names, including dotted names and Docker's underscore convention. Names are limited to 253 bytes, labels to 63 bytes and requests to 128 aliases. Several running containers may share an alias; the reply includes their IPv4 addresses in shuffled order. A name on one network does not contribute addresses to another network. Known names absent locally receive NXDOMAIN instead of being forwarded. Other queries go to the helper's native upstream resolver. Local names have A records; AAAA queries for them return an empty successful response.

Records update on the one-second reconciliation loop and CoreDNS's two-second configuration reload with one second of jitter. Changes normally converge within a few seconds; answers have a one-second TTL. Applications must tolerate this discovery delay and may apply their own DNS caching policies.

## Recovery and resolver files

Native helper IPv4 addresses change after restart. Each managed workload receives a read-only host-file mount at `/etc/resolv.conf`. DockAir updates that file when the helper moves, preserving its inode and length. Atomic replacement breaks Apple's single-file virtiofs export, so this derived file uses one in-place write followed by `fsync`. The separate CoreDNS configuration is shared as a directory and is replaced atomically.

Resolver files are readable by non-root guest users. Their host parent directories remain private, and writers reject symlinks, hard links, wrong ownership and unexpected file sizes. The original Docker DNS options and search domains determine each workload's resolver contents. The internal mount is not reported as a user-created Docker mount.

Reconciliation restarts stopped helpers and recreates missing helpers with matching persisted network ownership. Existing workloads receive the current helper address. `GET /dockair/status` reports repeated recovery errors in `serviceDNSErrors`; the gateway logs a changed error and retries after five seconds. Applications that retain their own nameserver configuration may need to reload it after a helper replacement.

Gateway shutdown preserves helpers and their last published records. While the gateway is offline, existing DNS service continues, but lifecycle changes are not reflected until it returns. Recovery requires the same data directory and native network. Containers created before 0.6 keep their original resolver configuration; recreate them to use service DNS.

## Limits

- One network per workload; no network connect/disconnect or static workload IPs.
- Custom `HostConfig.Dns` servers and mounts over `/etc` or `/etc/resolv.conf` are rejected on managed DNS networks. DNS search domains and options remain configurable.
- No DNS service on the built-in bridge and no host `host.docker.internal` synthesis.
- Helpers stay running until their network is removed, including while the gateway is stopped.
- General Docker/Compose compatibility remains defined by the [compatibility contract](COMPATIBILITY.md).

## Verification and references

`nativeServiceDNSAndCompose` covers default Compose networking, dotted aliases, shared aliases, two-network separation, stop/start and deletion updates, helper IP changes, read-only resolver files, gateway recovery, UDP/TCP queries, AAAA NODATA and external forwarding. `nativeServiceDNSResolverFileRecovery` covers resolver updates in a running non-root workload with a read-only root filesystem. Unit tests cover membership validation, alias validation and file identity protections.

The transport experiments ruled out an unprivileged host port-53 listener (macOS returned EACCES) and immediate use of native IPv6 addresses (guest SLAAC readiness lags process start). A native regression demonstrates why resolver-file replacement must preserve the exported inode.

Primary dependencies: [CoreDNS 1.14.7](https://github.com/coredns/coredns/releases/tag/v1.14.7), [hosts](https://coredns.io/plugins/hosts/), [template](https://coredns.io/plugins/template/), [reload](https://coredns.io/plugins/reload/) and [forward](https://coredns.io/plugins/forward/). Plugin execution order is pinned by [CoreDNS's configuration](https://github.com/coredns/coredns/blob/v1.14.7/plugin.cfg); template runs before hosts, so NXDOMAIN templates exclude names served locally.
