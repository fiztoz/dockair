#!/bin/bash
# Prepare the offline Compose and Buildx tests on a fresh macOS runner.
set -euo pipefail

missing=()
for binary in docker docker-compose docker-buildx; do
  if ! command -v "$binary" >/dev/null; then
    missing+=("$binary")
  fi
done
if (( ${#missing[@]} )); then
  brew install "${missing[@]}"
fi

# Some tests clear DOCKER_CONFIG before invoking a child process. Register
# the standalone binaries in Docker's standard per-user plugin directory too.
plugins="$HOME/.docker/cli-plugins"
mkdir -p "$plugins"
for name in compose buildx; do
  binary=$(command -v "docker-$name")
  if [[ ! -e "$plugins/docker-$name" && ! -L "$plugins/docker-$name" ]]; then
    ln -s "$binary" "$plugins/docker-$name"
  fi
  env -u DOCKER_CONFIG docker "$name" version
done
