# Service DNS

DockAir resolves container names, short container IDs and network aliases on DockAir-created networks. Version 0.7 adds DNS visibility across a container's multiple attachments. The [Compose DNS example](../examples/compose-dns/README.md) uses one network; the [multiple-network example](../examples/compose-multinet/README.md) connects a client to frontend and backend services.

## Resolve a service from the Mac

Start the gateway with the optional Mac DNS listener, then run the Compose
example. The service listens on port 8080 inside its VM. This example leaves
all host ports unpublished.

```sh
dockair start --host-dns-domain dockair.test
dockair compose -p dnsdemo -f examples/compose-dns/compose.yaml up -d --wait
dig @127.0.0.1 -p 10553 web.dnsdemo.dockair.test A +short
dig @127.0.0.1 -p 10553 web.dnsdemo.dockair.test A +short +tcp
```

The domain must be a subdomain of `.test`. If the gateway is already running, start a companion listener with
`dockair host-dns serve --domain dockair.test --port 10553` in another
terminal. Pass `--socket` when using a private gateway. Both forms listen on
IPv4 loopback for UDP and TCP. To try HTTP immediately, use an IPv4 address
printed by `dig` in `curl --noproxy '*' http://<VM-IP>:8080/`.

DockAir uses the matching Compose project and service labels for
`<service>.<project>.dockair.test`. A container with a single-label Docker
name also has `<container-name>.dockair.test`. The built-in bridge and
DockAir-managed networks are supported. Each running replica supplies its
primary verified VM address. Network aliases such as this example's
`api.internal` remain available to the connected guests. Removing the
workload removes its answer.

To use the name with ordinary Mac applications, install the split resolver
for that specific domain and port. This changes `/etc/resolver/dockair.test`
and requires administrator access. The listener and gateway run as your user.

```sh
sudo "$(command -v dockair)" host-dns install --domain dockair.test --port 10553
dockair host-dns status --domain dockair.test --port 10553
curl --noproxy '*' http://web.dnsdemo.dockair.test:8080/
```

The expected response is `dns-ready`. Remove the project with
`dockair compose -p dnsdemo -f examples/compose-dns/compose.yaml down`.
Remove the split resolver with
`sudo "$(command -v dockair)" host-dns remove --domain dockair.test --port 10553`
when you finish using that domain.

To repeat the direct native check, use an idle Apple Container service with
`python:3.12-alpine` and the pinned CoreDNS helper image already cached.
This case uses an ephemeral listener and a private gateway.

```sh
make build
DOCKAIR_TEST_HOST_DNS=1 make test-native FILTER=nativeHostDNSCompose
```

The system-resolver case calls macOS `getaddrinfo` and ordinary `curl`
against the same service. It requires a split resolver installed for the
chosen test domain and a free loopback port matching its configuration.
It starts its own listener on that port for the duration of the test.

```sh
DOCKAIR_TEST_HOST_DNS=1 DOCKAIR_TEST_HOST_DNS_SYSTEM=1 \
  DOCKAIR_TEST_HOST_DNS_DOMAIN=dockair.test DOCKAIR_TEST_HOST_DNS_PORT=10553 \
  make test-native FILTER=nativeHostDNSSystemResolver
```

On 2026-11-22, the signed release passed the direct native case on stock Apple
Container 1.7.1 in **25.49 s**. Both DockAir Compose and Docker Compose 5.8.0
resolved the project-qualified service name over UDP and TCP. The Mac used the
returned VM address, `192.168.65.3`, to fetch different HTTP bodies from the
original and recreated workloads on their unpublished port 8080. Stopping
and deleting the service removed its answer. The private daemon also reported
its listener through `dockair status`, accepted a matching second start and
rejected a conflicting port. The full native inventory matched after cleanup.
This check used explicit DNS queries and direct HTTP to the returned address.

The system-resolver test also passed on this Mac in **20.845 s**. With a temporary
`/etc/resolver/dockair.test`, macOS `getaddrinfo` resolved the project-qualified
name and ordinary `curl` fetched `dockair-fresh` on unpublished port 8080. After
Docker Compose recreated the service, the same URL returned `docker-recreated`.
After the final `down`, macOS returned `ENOTFOUND`. Removing the resolver restored
the original directory and system DNS configuration. The TCP and UDP listener
ports were free and the Apple SDK inventory matched the starting inventory.

## Runtime and cost

On first use, each managed network starts one **256 MiB, one-vCPU CoreDNS helper VM**, including a network used only for secondary attachments. The helper stays attached until network removal to keep its host bridge occupied. DockAir pulls the pinned `coredns/coredns:1.14.7` image through Apple Container. The gateway remains unprivileged; it does not bind host port 53 or install a system DNS service. Default `bridge`, `network_mode: none` and native networks not created by DockAir retain their previous DNS behavior.

Helpers are infrastructure resources: they appear in native `container list`, but not in Docker container lists, counts or network membership. Each carries both the network ownership ID and a service-DNS label. Network deletion checks managed workload references, removes only the matching helper, then removes the network and its generated files. A stopped workload still keeps its network in use.

## Names and isolation

`ServiceDiscovery` constructs each network's address table from persisted metadata and current native snapshots. Both network and container ownership must match. Missing, ambiguous, replaced and stopped containers are excluded; an observed exit overrides a native snapshot still marked running during teardown.

Aliases are case-insensitive DNS names, including dotted names and Docker's underscore convention. Names are limited to 253 bytes, labels to 63 bytes and each endpoint to 128 aliases. Several running containers may share an alias and the reply includes their IPv4 addresses in shuffled order. Each endpoint publishes its own aliases on its own network. Known names outside the caller's scope receive NXDOMAIN. For other unknown names, an internal-only client receives SERVFAIL locally. A client using a routed managed network's helper can resolve names through that helper's native upstream. Local names have A records. AAAA queries for them return an empty successful response.

For a verified multi-network container, CoreDNS [views](https://coredns.io/plugins/view/) match its source IPv4 address on the receiving network and serve the union of records from all its attachments. Callers with the same memberships share a view. Single-network or unknown callers receive the receiving network's ordinary table. Every declared attachment must match a unique live attachment on an owned network; incomplete or replaced memberships do not create broader views. Ambiguous source addresses also fall back to the ordinary table. Shared names can resolve to several reachable addresses, with no preference between networks.

These are discovery scopes, not access controls. DNS does not prevent IP spoofing, forwarding by a multi-network guest, direct IP connections or stale cached answers. View updates have the same convergence and offline limits as other records.

A started container's own records are published before its start returns, as Docker's embedded DNS answers once a container starts: the start regenerates each of its networks' Corefiles (Apple may report the new attachment only after the process starts) and waits, up to five seconds, until every helper answers the container's name with its address. A dependent service started next, such as an nginx proxy resolving its upstream at startup, therefore finds it. This adds the wait for CoreDNS's next configuration reload (two seconds with one second of jitter) to each start on a service-DNS network: 0.4–2.1 s in native measurements. A timeout is logged and does not fail the start. `SIGUSR1` would reload sooner but races CoreDNS's own reload check and the Corefile's atomic replacement (`Restart failed: getting old listener file`), so it is not used.

Other changes, such as stops, removals and alias changes, update on the one-second reconciliation loop and that reload, normally within a few seconds; answers have a one-second TTL. Applications may apply their own DNS caching policies.

## Recovery and resolver files

A pre-start `docker network connect` preserves the Docker name and ID. The
underlying Apple container receives a new native name. Continue to use the
Docker name with `docker start`, `docker inspect` and `docker exec`. Staging
requires a local image reference for the original descriptor. If every such
reference has disappeared, connect reports a conflict and leaves the original
container available.

Native helper IPv4 addresses change after restart. Each managed workload
receives a read-only host-file mount at `/etc/resolv.conf`. When a workload
joins both an internal and a routed managed network, it uses a routed
network's helper so it can resolve public names as well as private peers.
The built-in bridge has no DockAir helper. For a workload that needs both
public DNS and private service aliases, put its routed attachment on a
managed network.

DockAir updates the resolver file when its helper moves, preserving its
inode and length. Apple's single-file VirtioFS export requires an in-place
write followed by `fsync`. The separate CoreDNS configuration is shared
as a directory and is replaced atomically.

Resolver files are readable by non-root guest users. Their host parent directories remain private, and writers reject symlinks, hard links, wrong ownership and unexpected file sizes. The original Docker DNS options and search domains determine each workload's resolver contents. The internal mount is not reported as a user-created Docker mount.

Before a helper is used, the gateway sends it a DNS query from the host for up to two seconds. If no answer arrives, creation fails with `service DNS helper did not become ready`. When the host could not even send the query, the error adds the helper address and the socket error, for example `the host cannot send to 192.168.65.2: Broken pipe; a VPN or firewall may be blocking traffic to container networks`. A connected corporate VPN that blocks local-network access has produced exactly that `EPIPE` for every host-to-guest send, on all Apple networks, while guest-to-host traffic still worked; disconnecting it restored service DNS. Workloads with `--network none` are unaffected.

Reconciliation restarts stopped helpers and recreates missing helpers with matching persisted network ownership. Existing workloads receive the current helper address. `GET /dockair/status` reports repeated recovery errors in `serviceDNSErrors`; the gateway logs a changed error and retries after five seconds. Applications that retain their own nameserver configuration may need to reload it after a helper replacement.

If a used network loses its last running guest, DockAir defers its helper restart while guests are running exclusively on other networks. The same check applies to older networks whose bridge history is unknown. Recreating the empty network gives it a fresh native identity. Gateway shutdown preserves helpers and their last published records. While the gateway is offline, existing DNS service continues, but lifecycle changes are not reflected until it returns. Recovery requires the same data directory and native network. Containers created before 0.6 keep their original resolver configuration; recreate them to use service DNS.

## Limits

- Up to four attachments across DockAir-managed networks and the built-in bridge. Select them at creation or use `docker network connect` before the first start. Only a managed network supports endpoint aliases. Gateway priority selects among eligible routed attachments. After the first start, recreate the container to change attachments. Disconnect, static workload IPs and combining an unmanaged Apple network with other networks remain unsupported.
- Custom `HostConfig.Dns` servers and mounts over `/etc` or `/etc/resolv.conf` are rejected on managed DNS networks. DNS search domains and options remain configurable.
- No DNS service on the built-in bridge and no host `host.docker.internal` synthesis.
- Helpers stay running until their network is removed, including while the gateway is stopped.
- General Docker/Compose compatibility remains defined by the [compatibility contract](COMPATIBILITY.md).

## Verification and references

`nativeServiceDNSAndCompose` covers default Compose networking, dotted aliases, shared aliases, two-network separation, stop/start and deletion updates, helper IP changes, read-only resolver files, gateway recovery, UDP/TCP queries, AAAA NODATA and external forwarding. `nativeMultipleNetworksAndCompose` covers combined views, endpoint aliases, single-network scope, repeated Compose up, lifecycle recovery and rejected attachment updates. `nativeServiceDNSResolverFileRecovery` covers resolver updates in a running non-root workload with a read-only root filesystem. Unit tests cover membership validation, alias validation and file identity protections.

Apple Container 1.6.0 added native DNS aliases on network attachments ([#2390](https://github.com/apple/container/pull/2390)). They were evaluated on 2026-10-22 and do not replace this helper: Apple requires every hostname and exact alias to be unique across all containers, running or stopped ([`AttachmentNameValidator`](https://github.com/apple/container/blob/1.6.0/Sources/Services/ContainerAPIService/Server/Containers/AttachmentNameValidator.swift)), so two Compose projects with a `db` service would collide; lookups search every network rather than the querying container's attachments ([`NetworksService.lookup`](https://github.com/apple/container/blob/1.6.0/Sources/Services/ContainerAPIService/Server/Networks/NetworksService.swift)), which would break single-network scope; and aliases need at least two labels ([`AliasPolicy`](https://github.com/apple/container/blob/1.6.0/Sources/DNSServer/AliasPolicy.swift)), so bare Compose service names resolve only with a global default DNS domain. DockAir therefore keeps the per-network CoreDNS helper and does not register native aliases.

The transport experiments ruled out an unprivileged host port-53 listener (macOS returned EACCES) and immediate use of native IPv6 addresses (guest SLAAC readiness lags process start). A native regression demonstrates why resolver-file replacement must preserve the exported inode.

Primary dependencies: [CoreDNS 1.14.7](https://github.com/coredns/coredns/releases/tag/v1.14.7), [hosts](https://coredns.io/plugins/hosts/), [template](https://coredns.io/plugins/template/), [reload](https://coredns.io/plugins/reload/) and [forward](https://coredns.io/plugins/forward/). Plugin execution order is pinned by [CoreDNS's configuration](https://github.com/coredns/coredns/blob/v1.14.7/plugin.cfg); template runs before hosts, so NXDOMAIN templates exclude names served locally.
