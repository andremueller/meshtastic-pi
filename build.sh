#!/usr/bin/env bash
# Build the Raspberry Pi 3 SD image in an aarch64 Linux container on macOS.
# Usage: ./build.sh [--update]   (--update bumps flake inputs first)
# Output: images/nixos-meshtastic-pi3.img.zst
set -euo pipefail
cd "$(dirname "$0")"
source ./nix-setup.sh

stage_local_files
trap unstage_local_files EXIT
ensure_nixbuild_container

ATTR='.#nixosConfigurations.pi3.config.system.build.sdImage'

if [[ "${1:-}" == "--update" ]]; then
  podman exec "$CONTAINER" "${NIX[@]}" flake update
  git add -- flake.lock 2>/dev/null || true
fi

out=$(podman exec "$CONTAINER" "${NIX[@]}" build --no-link --print-out-paths \
  --option sandbox false "$ATTR" | tail -n 1)
mkdir -p images
podman cp "$CONTAINER:$out/sd-image/." images/
# Nix store paths have epoch mtimes; stamp the host copy with the build time.
touch images/*.img.zst
ls -lh images/*.img.zst
