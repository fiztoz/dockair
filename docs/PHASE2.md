# Phase 2: single-gateway daily-development baseline

> **Known limitation — not native concurrency certification:** running the
> independently managed native DNS resolver test and Compose Watch at the same
> time reliably fails both. A [smaller reproduction](NETWORK_STARTUP.md)
> reproduces the DNS/ARP failure and later host HTTP loss using **only Apple's
> CLI for VM/network operations**, with no DockAir gateway or Watch. The
> mechanism has since been observed in Apple Container 1.7.1: a network that
> empties and later gets a guest again can take over the host bridge another
> network is using ([bridge reuse](NETWORK_BRIDGE_COLLISION.md)). Overlap is not
> required, so sequential execution is a baseline constraint, not a sufficient
> control. Case 14 uses one project network, kept attached by its DNS helper,
> and never the built-in bridge; the ordering of the other cases has not been
> re-examined against this mechanism. This profile does **not** certify
> multiclient shared-runtime concurrency or stress behavior.

## Run

```sh
make test-phase2
```

With Apple Container already running and the required images cached, no extra
variables are needed. The default init image is
`ghcr.io/apple/containerization/vminit:0.54.0`; `DOCKAIR_INIT_IMAGE` can select
another image explicitly. The runner checks required tools, versions and cached
images before starting VMs. It does not install or pull anything, prune builds,
change a shared builder, edit global Docker configuration, or change services.
A DNS check may resolve `example.com` and therefore require network access.

The runner compiles Swift tests locally, uses private configuration and a private
Compose plugin link, and executes named cases serially. Host Python 3 (standard
library only) validates each pass's Swift xUnit report: exactly one expected,
unskipped, successful test must have executed. Missing, zero-test or skipped
reports fail even when Swift exits zero. It is fail-fast. If a
baseline exists, failure still triggers a read-only postflight inventory check
and preserves the original failure exit status. On a failed guard or
cancellation, the private 0700 baseline directory is retained for investigation;
there is no automatic global cleanup. A missing baseline means there is nothing
to compare, so no postflight guard can establish preservation.

## Covered native cases

The profile runs these 14 cases, plus SDK inventory preflight and postflight:

1. `nativeSupervisionAndCompose` — Compose supervision and health.
2. `nativeServiceDNSAndCompose` — Compose service DNS.
3. `nativeMultipleNetworksAndCompose` — Compose multiple networks.
4. `nativeGatewayRestartRecovery` — gateway crash/restart recovery.
5. `nativeServiceDNSResolverFileRecovery` — resolver-file recovery.
6. `nativeDockerLinuxVolumes` — ext4 persistence.
7. `nativeComposeWatch` — nonroot Compose Watch.
8. `nativePublishedPortSurvivesOtherNetworkLifecycle` — published HTTP across
   two other network/client/helper lifecycles on the same gateway.
9. `nativeArchiveOwnershipKeepsIncomingIDsWithoutConfiguredUser`.
10. `nativeArchiveOwnershipOverridesIncomingIDsWithConfiguredNumericUser`.
11. `nativeArchiveOwnershipResolvesNamedUserFromWorkloadPasswd`.
12. `nativeArchiveOwnershipReadsStoppedTargetPasswdNotHelperImage`.
13. `nativeArchiveOwnershipLeavesExistingDestinationParentAlone`.
14. `nativeComposeStack` — build-free web app + PostgreSQL + Redis stack.

Watch covers edit, create, delete, rename and atomic save (ignore the temporary
file, then rename), ignored paths, and nested transfer verified by explicit guest
reads. Its application uses flat, nonrecursive inotify; the test also verifies a
guest-generated event and no host per-request polling. It covers sync+restart
in the same container with a new boot, and replacement of the private gateway
while the Watch process survives.

For archive copies, `copyUIDGID=true` preserves incoming IDs when `Config.User`
is absent. Numeric or named `Config.User` overrides them using the workload's
account database, including for a stopped target. Host staging is sanitized;
there is no host `chown`. Compose 5.7 had returned UID 501 before the fix.
The existing `no-same-owner` behavior for false/default remains an explicit
Docker deviation. Implicit new parents are root-owned: precreate writable nested
directories when a nonroot workload needs them.

The [stack](../examples/compose-stack/README.md) starts PostgreSQL and Redis on
ext4 volumes and a nonroot app gated on both health checks, all from cached
images on one project network. Compose Watch `sync` delivers the app's code and
SQL migrations; its inotify dev server reloads the worker and applies each
migration once without a container restart, because Compose 5.7.0's initial
sync never restarts a service. The case covers writes through service DNS,
Redis caching, a code edit, a new migration, `restart app`, private gateway
replacement while the stack and Watch run, persistence of both stores across
`down`/`up`, and `down --volumes`. Its fixture also requires an unchanged
native inventory, and the Compose Watch case now uses the same fixture.

## Verified evidence and inventory

`.build/temp/compose-stack-phase2-profile.log` records a successful
`make test-phase2` on 2026-11-13: all 14 native cases and SDK pre/postflight
passed in 370 s using stock vminit 0.54.0; `nativeComposeStack` took 41.6 s.
The earlier 13-case pass is `.build/temp/phase2-profile-final.log`.
Environment: macOS 27.0.1 arm64, Swift 6.4.2, Apple Container 1.7.1, Docker
29.9.3, Compose 5.7.0 and Node 26.2.0.

The guarded inventory was unchanged: one stopped BuildKit container, one
network, zero native volumes, and 30 SDK image reference/digest pairs. The CLI
list/inspect view hid current infrastructure and showed 28 images; the full
30-image SDK guard uses both `buildReference` and digest. This is evidence for
this run and inventory, not a promise about every machine or workload.

## Scope and related documents

This is a named **single-gateway daily-development baseline**, using standard
Compose rather than a custom engine. It does not establish full native
certification or complete every historical Phase 2 aspiration. It adds no
coverage claim for an FSEvents–vsock bridge, 25 MB ballooning, cross-image
framework certification, BuildKit/rebuild, DevContainers or Testcontainers,
host integration, or public release readiness.

- [Compose](COMPOSE.md) and [compatibility](COMPATIBILITY.md)
- [Verification](VERIFICATION.md)
- [Compose Watch example](../examples/compose-watch/README.md)
- [Web app + PostgreSQL + Redis stack](../examples/compose-stack/README.md)
- [Original strategic roadmap](08_big_picture_and_strategic_roadmap.md)
