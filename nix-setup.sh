#!/usr/bin/env bash
# Shared macOS host helpers for build.sh and deploy.sh. Source this file.

NIX_IMAGE="${NIX_IMAGE:-docker.io/nixos/nix:latest}"
CONTAINER="${CONTAINER:-nixbuild}"
NIX=(nix --extra-experimental-features 'nix-command flakes')

stage_local_files() {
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

  # Nix flakes only see files tracked by git. Stage the config files, then
  # stage the ignored env files only for the duration of the build/deploy.
  git add -- flake.nix flake.lock configuration.nix meshtastic.nix 2>/dev/null || true
  git add -f -- wifi.env ssh.env
}

unstage_local_files() {
  git rm --cached --quiet -- wifi.env ssh.env 2>/dev/null || true
}

ensure_nixbuild_container() {
  if ! podman machine inspect --format '{{.State}}' 2>/dev/null | grep -qi running; then
    podman machine start
  fi

  if ! podman container exists "$CONTAINER" 2>/dev/null; then
    podman run -d --name "$CONTAINER" --security-opt label=disable \
      -v "$PWD:/work" -w /work "$NIX_IMAGE" sleep infinity
  elif ! podman inspect --format '{{.State.Running}}' "$CONTAINER" | grep -qi true; then
    podman start "$CONTAINER"
  fi
}
