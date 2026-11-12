#!/usr/bin/env bash
# Run against a user-selected, already started Apple Container service.
set -euo pipefail
project_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$project_dir"
if [[ -z "${DOCKAIR_TEST_RUNTIME:-}" ]]; then
  if ! command -v container >/dev/null 2>&1; then
    echo "Apple Container is missing. See README.md for installation." >&2
    exit 1
  fi
  export DOCKAIR_TEST_RUNTIME="$(command -v container)"
fi
if [[ -z "${DEVELOPER_DIR:-}" && -d /Applications/Xcode.app/Contents/Developer ]]; then
  export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi
# The short-run stress test is a load generator. Overlapping it with the whole
# fully enabled matrix intermittently exceeded Apple's XPC timeouts on a 16 GiB,
# 10-core host, so the default selection runs it in its own pass afterwards.
if [[ "${DOCKAIR_TEST_STRESS:-}" == "1" && -z "${FILTER:-}" ]]; then
  status=0
  xcrun swift test -j "${JOBS:-8}" --filter native --skip nativeConcurrentShortRuns || status=$?
  xcrun swift test -j "${JOBS:-8}" --filter nativeConcurrentShortRuns || status=$?
  exit "$status"
fi
# One optional argument for the phase 2 profile only: when the caller asks for a
# report base, ask Swift for the machine-readable result of this selection. The
# default selection is unchanged and writes no report.
test_args=(swift test -j "${JOBS:-8}" --filter "${FILTER:-native}")
if [[ -n "${DOCKAIR_PHASE2_XUNIT:-}" ]]; then
  test_args+=(--xunit-output "$DOCKAIR_PHASE2_XUNIT")
fi
exec xcrun "${test_args[@]}"
