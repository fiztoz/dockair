#!/usr/bin/env bash
# Diagnose the implemented DockAir gateway and its actual runtime prerequisites.
set -euo pipefail
project_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
if [[ ! -x "$project_dir/bin/dockair" ]]; then
  echo "Build DockAir first: make -C '$project_dir' build" >&2
  exit 1
fi
exec "$project_dir/bin/dockair" doctor "$@"
