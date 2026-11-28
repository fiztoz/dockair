#!/usr/bin/env bash
# Phase 2 regression profile: one named native case per sequential swift-test pass.
#
# Why sequential: the selected cases share Apple's system image store and its
# network/volume services. Two gateways writing at once have intermittently
# interfered through that shared native state. Separate processes serialize the
# passes; this works around the interference and does not fix it.
#
# This profile only uses an already started service and already cached images.
# It never installs, pulls, builds, starts a service, prunes or resets anything.
# Cleanup is limited to the private profile root this script creates; no native
# container, network, volume, image or store entry is ever removed here, not even
# after a failed pass or a drifted inventory.
#
# Postflight is a guard, not a bonus check. `nativePhase2ProfilePreflight`
# records the baseline inventory and `nativePhase2ProfilePostflight` proves the
# passes left it alone. A failed native case would otherwise exit before the
# guard ever ran, so after the first failing pass this profile stops starting new
# cases and still runs the read-only postflight. The original failure status is
# what the script exits with, and the private root is only deleted once the
# postflight has written its receipt proving preservation.
#
# An exit status of 0 is not evidence that a case ran either: a filter that
# matches no test prints a warning and exits 0, and a case disabled by its own
# trait is reported as skipped while the pass still exits 0. So every pass also
# has Swift write a machine-readable report into the private root, and
# `scripts/verify-phase2-result.py` must find exactly the one selected case,
# reported once, passed and not skipped. A report that is missing, empty,
# malformed, skipped, failing, holding a different case or holding extra cases
# fails the pass exactly like a failing case: no further case is started, and
# the read-only postflight still runs when a baseline exists.
set -euo pipefail

project_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$project_dir"

die() {
  printf 'phase2: %s\n' "$*" >&2
  exit 1
}

# The operator may deliberately select two inputs. Everything else that looks
# like a test knob belongs to the caller's environment, not to this profile.
selected_runtime="${DOCKAIR_TEST_RUNTIME:-}"
selected_init="${DOCKAIR_INIT_IMAGE:-ghcr.io/apple/containerization/vminit:0.54.0}"

# Snapshot the exported names before unsetting any of them. The per-case report
# base is among the names cleared here: it is always chosen by this script, never
# by the caller.
exported_names="$(compgen -e)"
while IFS= read -r name; do
  case "$name" in
    DOCKER_* | DOCKAIR_* | COMPOSE_* | BUILDX_*) unset "$name" ;;
  esac
done <<<"$exported_names"

# Read-only prerequisite probes only: version checks, no daemon mutation.
command -v node >/dev/null 2>&1 || die "Node.js 26 is required"
node_major="$(node -p 'process.versions.node.split(".")[0]' 2>/dev/null || true)"
[[ "$node_major" == "26" ]] || die "Node.js 26 is required (found '${node_major:-none}')"
command -v docker >/dev/null 2>&1 || die "Docker CLI is required"
docker --version >/dev/null 2>&1 || die "Docker CLI is not runnable"
# Compose Watch calls the standalone executable by name, so a plugin-only
# installation is not enough for this selection.
command -v docker-compose >/dev/null 2>&1 || die "Docker Compose is required"
docker-compose version >/dev/null 2>&1 || die "Docker Compose is not runnable"
# Each pass is proved from the report Swift writes, parsed by a small
# standard-library helper. The Xcode command line tools ship Python 3, so this
# adds no new dependency; the probe is read-only.
command -v python3 >/dev/null 2>&1 || die "Python 3 is required to prove each case ran"
python3 -c 'import xml.etree.ElementTree' >/dev/null 2>&1 \
  || die "Python 3 is required to prove each case ran"

if [[ -z "$selected_runtime" ]]; then
  command -v container >/dev/null 2>&1 || die "Apple Container is missing; see README.md for installation"
  selected_runtime="$(command -v container)"
fi
[[ -x "$selected_runtime" ]] || die "DOCKAIR_TEST_RUNTIME must name an executable"

export DOCKAIR_TEST_RUNTIME="$selected_runtime"
export DOCKAIR_INIT_IMAGE="$selected_init"

# Same Xcode selection as the Makefile: never change the global xcode-select.
if [[ -z "${DEVELOPER_DIR:-}" && -d /Applications/Xcode.app/Contents/Developer ]]; then
  export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi

tmp_base="${TMPDIR:-/tmp}"
tmp_base="${tmp_base%/}"
root="$(mktemp -d "$tmp_base/dockair-phase2.XXXXXX")" || die "cannot create a private profile root"
case "$root" in
  "$tmp_base"/dockair-phase2.*) ;;
  *) die "unexpected profile root; refusing to continue" ;;
esac
chmod 0700 "$root"

# Metadata-only paths inside the private root. Both are created by the meta
# passes, never by this script: `baseline.json` proves the preflight ran, and
# `postflight-receipt.json` proves the postflight compared and found no drift.
baseline_path="$root/baseline.json"
receipt_path="$root/postflight-receipt.json"

# Set when the inventory could not be verified. The root then holds the only
# evidence of what the passes did, so it is handed back to the operator instead
# of being deleted.
preserve_root=0

# Remove only the root this script created. Native resources belong to the
# gateway cases and are never cleaned up here.
cleanup() {
  case "$root" in
    "$tmp_base"/dockair-phase2.*) ;;
    *) return 0 ;;
  esac
  if ((preserve_root)); then
    chmod 0700 "$root" 2>/dev/null || true
    printf 'phase2: kept %s (private, 0700) with its preflight baseline for investigation\n' "$root" >&2
    return 0
  fi
  rm -rf -- "$root"
}
trap cleanup EXIT

# An interrupted run has not proven preservation either, and bash defers a trap
# until the foreground pass it is waiting on has been reaped. So the interrupt
# path cannot delete the root, or start a pass, while a native case is alive: it
# only records that the evidence is unverified and reports the interrupt.
interrupted() {
  preserve_root=1
  printf 'phase2: interrupted; no further pass was started and the private root is kept\n' >&2
  exit "$1"
}
trap 'interrupted 130' INT
trap 'interrupted 143' TERM
trap 'interrupted 129' HUP

printf '{"kind":"dockair-phase2-profile","version":1}\n' >"$root/marker.json"
chmod 0600 "$root/marker.json"

# The only place this script lets Swift write: one private, freshly removed
# report base per case, inside the root the cleanup policy already owns. Nothing
# is written to the project tree, and no other file in the root is touched.
proof_dir="$root/xunit"
mkdir "$proof_dir"
chmod 0700 "$proof_dir"

# A private Docker config with no credentials. Native supervision and DNS tests
# read this config only for plugin discovery, so give them plugin links and an
# empty config; the caller's config is never copied or modified.
docker_config="$root/docker-config"
mkdir -p "$docker_config/cli-plugins"
chmod 0700 "$docker_config" "$docker_config/cli-plugins"
printf '{}\n' >"$docker_config/config.json"
chmod 0600 "$docker_config/config.json"
ln -s "$(command -v docker-compose)" "$docker_config/cli-plugins/docker-compose"

export DOCKER_CONFIG="$docker_config"
export DOCKAIR_PHASE2_ROOT="$root"

run_pass() {
  local filter="$1"
  shift
  # Start every pass from a clean gate set, then add exactly what this pass needs.
  unset DOCKAIR_TEST_BUILD DOCKAIR_TEST_STRESS DOCKAIR_TEST_RETAG \
    DOCKAIR_TEST_DEVCONTAINERS DOCKAIR_TEST_TESTCONTAINERS DOCKAIR_TEST_COMPOSE_WATCH \
    DOCKAIR_TEST_ARCHIVE_OWNERSHIP DOCKAIR_TEST_PHASE2_NETWORK DOCKAIR_TEST_COMPOSE_STACK DOCKAIR_TEST_DEFAULT_ANCHOR \
    DOCKAIR_PHASE2_STAGE
  local assignment
  for assignment in "$@"; do
    export "$assignment"
  done
  local gate
  for gate in DOCKAIR_TEST_BUILD DOCKAIR_TEST_STRESS DOCKAIR_TEST_RETAG \
    DOCKAIR_TEST_DEVCONTAINERS DOCKAIR_TEST_TESTCONTAINERS; do
    [[ -z "${!gate:-}" ]] || die "$gate must stay unset for $filter"
  done
  printf '\n[phase2] %s\n' "$filter"
  # A fresh report base named after this one case. Both names Swift may use are
  # removed first, so a stale report from an earlier case can never stand in as
  # proof for this one.
  local report_base="$proof_dir/$filter.xml"
  rm -f -- "$report_base" "${report_base%.xml}-swift-testing.xml"
  export DOCKAIR_PHASE2_XUNIT="$report_base"
  local pass_status=0
  # Foreground by design: verify-native.sh execs xcrun, so bash reaps the whole
  # native pass before this function can return. Cancellation therefore cannot
  # leave a native child running behind the driver, and the postflight below can
  # never start while a case is still in flight.
  FILTER="$filter" ./scripts/verify-native.sh || pass_status=$?
  unset DOCKAIR_PHASE2_XUNIT
  # A failing case keeps its own status: the report is only consulted when the
  # pass claims success, and then only to prove the claim.
  ((pass_status == 0)) || return "$pass_status"
  local proof_status=0
  python3 "$project_dir/scripts/verify-phase2-result.py" \
    --expect "$filter" --report "$report_base" || proof_status=$?
  if ((proof_status != 0)); then
    printf 'phase2: %s exited 0 without proof that it ran and passed\n' "$filter" >&2
    return "$proof_status"
  fi
  return 0
}

# One spec per pass: "<filter>|<assignments>". The archive ownership cases share
# a single gate, so they are generated instead of written out five times.
passes=(
  "nativePhase2ProfilePreflight|DOCKAIR_PHASE2_STAGE=preflight"
  "nativeSupervisionAndCompose|"
  "nativeServiceDNSAndCompose|"
  "nativeMultipleNetworksAndCompose|"
  "nativeGatewayRestartRecovery|"
  "nativeServiceDNSResolverFileRecovery|"
  "nativeDockerLinuxVolumes|"
  "nativeComposeWatch|DOCKAIR_TEST_COMPOSE_WATCH=1"
  "nativePublishedPortSurvivesOtherNetworkLifecycle|DOCKAIR_TEST_PHASE2_NETWORK=1"
)
for name in \
  nativeArchiveOwnershipKeepsIncomingIDsWithoutConfiguredUser \
  nativeArchiveOwnershipOverridesIncomingIDsWithConfiguredNumericUser \
  nativeArchiveOwnershipResolvesNamedUserFromWorkloadPasswd \
  nativeArchiveOwnershipReadsStoppedTargetPasswdNotHelperImage \
  nativeArchiveOwnershipLeavesExistingDestinationParentAlone; do
  passes+=("$name|DOCKAIR_TEST_ARCHIVE_OWNERSHIP=1")
done
passes+=("nativeComposeStack|DOCKAIR_TEST_COMPOSE_STACK=1")
passes+=("nativeAnchoredDefaultNetworkPreservesDNSAndPublishedPort|DOCKAIR_TEST_DEFAULT_ANCHOR=1")
passes+=("nativePhase2ProfilePostflight|DOCKAIR_PHASE2_STAGE=postflight")

status=0
failed_filter=""
for spec in "${passes[@]}"; do
  filter="${spec%%|*}"
  assignments="${spec#*|}"
  pass_status=0
  if [[ -n "$assignments" ]]; then
    run_pass "$filter" "$assignments" || pass_status=$?
  else
    run_pass "$filter" || pass_status=$?
  fi
  if ((pass_status != 0)); then
    # Stop starting new cases; the read-only inventory guard runs below.
    status=$pass_status
    failed_filter="$filter"
    break
  fi
  if [[ "$filter" == nativePhase2ProfilePreflight ]]; then
    # A meta pass that never recorded a baseline cannot guard anything. This is
    # the script's own check, not a test-harness `#expect`, so a silently skipped
    # preflight cannot look like a green profile.
    [[ -f "$baseline_path" && -s "$baseline_path" ]] \
      || die "preflight exited 0 without recording its baseline; there is nothing to guard"
  fi
done

if ((status == 0)); then
  # Same rule for the postflight: only a receipt written after a verified match
  # proves preservation. "The filter passed" is not evidence.
  if [[ ! -s "$receipt_path" ]]; then
    preserve_root=1
    die "postflight exited 0 without recording a receipt; preservation is unverified"
  fi
  printf '\n[phase2] 15 native cases and both profile checks passed\n'
  exit 0
fi

printf '\n[phase2] %s failed with status %s\n' "$failed_filter" "$status" >&2

if [[ "$failed_filter" == nativePhase2ProfilePostflight ]]; then
  # The guard itself failed, so its own read-only comparison is the last thing
  # that happened. Drift and an unavailable runtime are indistinguishable here,
  # and both are investigation state, so keep the baseline.
  preserve_root=1
  exit "$status"
fi

if [[ ! -f "$baseline_path" || ! -s "$baseline_path" ]]; then
  # Defensive only: the preflight check above already fails a pass that records
  # no baseline. Without one there is no inventory to compare against.
  printf 'phase2: no preflight baseline; skipping the read-only postflight guard\n' >&2
  exit "$status"
fi

printf 'phase2: running the read-only postflight inventory guard before exiting\n' >&2
postflight_status=0
run_pass nativePhase2ProfilePostflight DOCKAIR_PHASE2_STAGE=postflight || postflight_status=$?
if ((postflight_status != 0)); then
  preserve_root=1
  printf 'phase2: postflight could not verify the native inventory (status %s); the baseline is kept\n' \
    "$postflight_status" >&2
elif [[ ! -s "$receipt_path" ]]; then
  preserve_root=1
  printf 'phase2: postflight reported no drift but wrote no receipt; preservation is unverified\n' >&2
else
  printf 'phase2: postflight verified the native inventory was preserved\n' >&2
fi

# Report the case that failed first, never the guard's status, and never try to
# "repair" native state: nothing outside the private root is touched.
exit "$status"