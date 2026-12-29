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

  local optional_env_files=()
  if [[ -f kuma.env ]]; then
    if grep -q 'REPLACE_WITH_' kuma.env; then
      echo "error: kuma.env still contains REPLACE_WITH_ placeholders" >&2
      exit 1
    fi
    if ! grep -Eq '^[[:space:]]*KUMA_PUSH_URL="?https?://[^"[:space:]]+' kuma.env; then
      echo "error: kuma.env has no KUMA_PUSH_URL=https://... entry" >&2
      exit 1
    fi
    optional_env_files+=(kuma.env)
  fi
  if [[ -f beszel.env ]]; then
    if grep -q 'REPLACE_WITH_' beszel.env; then
      echo "error: beszel.env still contains REPLACE_WITH_ placeholders" >&2
      exit 1
    fi
    if ! grep -Eq '^[[:space:]]*HUB_URL="?https?://[^"[:space:]]+' beszel.env; then
      echo "error: beszel.env has no HUB_URL=https://... entry" >&2
      exit 1
    fi
    local key
    for key in KEY TOKEN; do
      if ! grep -Eq "^[[:space:]]*${key}=\"?[^\"[:space:]]" beszel.env; then
        echo "error: beszel.env has no ${key}=... entry" >&2
        exit 1
      fi
    done
    optional_env_files+=(beszel.env)
  fi

  # Nix flakes only see files tracked by git. Stage the config files, then
  # stage the ignored env files only for the duration of the build/deploy.
  git add -- flake.nix flake.lock configuration.nix meshtastic.nix monitoring.nix \
    patches kuma.env.example beszel.env.example 2>/dev/null || true
  git add -f -- wifi.env ssh.env
  if [[ ${#optional_env_files[@]} -gt 0 ]]; then
    git add -f -- "${optional_env_files[@]}"
  fi
}

unstage_local_files() {
  local file
  for file in wifi.env ssh.env kuma.env beszel.env; do
    git rm --cached --quiet -- "$file" 2>/dev/null || true
  done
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
