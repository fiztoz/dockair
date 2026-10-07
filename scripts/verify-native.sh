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
exec xcrun swift test -j "${JOBS:-8}" --filter "${FILTER:-native}"
