#!/usr/bin/env bash
# Build the Raspberry Pi 3 SD image in an aarch64 Linux container on macOS.
# Usage: ./build.sh [--update]   (--update bumps flake inputs first)
# Output: images/nixos-meshtastic-pi3.img.zst
set -euo pipefail
cd "$(dirname "$0")"

# Nix flakes only see files tracked by git in a git checkout.
git add -- flake.nix flake.lock configuration.nix meshtastic.nix 2>/dev/null || true

# wifi.env (Wi-Fi PSK) and ssh.env (root authorized_keys) are git-ignored but
# configuration.nix reads both. Stage them with -f just for the build and
# unstage them again on exit.
if [[ ! -f wifi.env ]]; then
  echo "error: wifi.env missing (cp wifi.env.example wifi.env, then set WIFI_PSK=...)" >&2
  exit 1
fi
if [[ ! -f ssh.env ]]; then
  echo "error: ssh.env missing (cp ssh.env.example ssh.env, then set SSH_AUTHORIZED_KEY=...)" >&2
  exit 1
fi
if grep -q 'REPLACE_WITH_' ssh.env; then
  echo "error: ssh.env still contains REPLACE_WITH_ placeholders" >&2
  exit 1
fi
if ! grep -Eq '^[[:space:]]*SSH_AUTHORIZED_KEY([_][A-Za-z0-9_]+)?=[^[:space:]]' ssh.env; then
  echo "error: ssh.env has no SSH_AUTHORIZED_KEY entry" >&2
  exit 1
fi
git add -f -- wifi.env ssh.env
trap 'git rm --cached --quiet -- wifi.env ssh.env 2>/dev/null || true' EXIT

CONTAINER=nixbuild
NIX_IMAGE=docker.io/nixos/nix:latest
ATTR='.#nixosConfigurations.pi3.config.system.build.sdImage'
NIX=(nix --extra-experimental-features 'nix-command flakes')

if ! podman machine inspect --format '{{.State}}' 2>/dev/null | grep -qi running; then
  podman machine start
fi

if ! podman container exists "$CONTAINER" 2>/dev/null; then
  podman run -d --name "$CONTAINER" --security-opt label=disable \
    -v "$PWD:/work" -w /work "$NIX_IMAGE" sleep infinity
elif ! podman inspect --format '{{.State.Running}}' "$CONTAINER" | grep -qi true; then
  podman start "$CONTAINER"
fi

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
