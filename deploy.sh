#!/usr/bin/env bash
# Deploy the current NixOS configuration to a running Pi over SSH and reboot.
# Keeps the SD card read-only at runtime: only the deploy phases remount it
# read-write, add missing store/boot files, update extlinux.conf, then remount
# it read-only before rebooting into the new system.
#
# Usage: ./deploy.sh
# Environment: HOST (default root@192.168.0.13), or use a ~/.ssh/config alias.
set -euo pipefail
cd "$(dirname "$0")"
source ./nix-setup.sh

HOST="${HOST:-root@192.168.0.13}"
WORK=$(mktemp -d "${TMPDIR:-/tmp}/meshtastic-deploy.XXXXXX")
CONTROL_PATH="/tmp/meshtastic-deploy-ssh.$$"
POST_CONTROL_PATH="/tmp/meshtastic-deploy-post-ssh.$$"
CONTAINER_TMP=""
REMOTE_SCRIPT=/tmp/meshtastic-deploy-remote.sh

ssh_master() {
  ssh -C -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
    -o ConnectTimeout=10 -o ServerAliveInterval=15 \
    -o ControlMaster=auto -o ControlPersist=10m \
    -o "ControlPath=$CONTROL_PATH" "$HOST" "$@"
}

ssh_post() {
  ssh -C -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
    -o ConnectTimeout=5 -o ServerAliveInterval=15 \
    -o ControlMaster=auto -o ControlPersist=10m \
    -o "ControlPath=$POST_CONTROL_PATH" "$HOST" "$@"
}

cleanup() {
  rc=$?
  trap - EXIT HUP INT TERM
  set +e
  ssh -o "ControlPath=$CONTROL_PATH" -O exit "$HOST" >/dev/null 2>&1
  ssh -o "ControlPath=$POST_CONTROL_PATH" -O exit "$HOST" >/dev/null 2>&1
  if [[ -n "$CONTAINER_TMP" ]]; then
    podman exec "$CONTAINER" rm -rf "$CONTAINER_TMP" >/dev/null 2>&1
  fi
  unstage_local_files
  rm -rf "$WORK"
  exit "$rc"
}
trap cleanup EXIT HUP INT TERM

stage_local_files
ensure_nixbuild_container

echo "==> Building system closure"
toplevel=$(podman exec "$CONTAINER" "${NIX[@]}" build --no-link --print-out-paths \
  --option sandbox false '.#nixosConfigurations.pi3.config.system.build.toplevel' | tail -n 1)
echo "    $toplevel"

echo "==> Generating boot files for the new system"
CONTAINER_TMP=$(podman exec "$CONTAINER" mktemp -d /tmp/meshtastic-deploy.XXXXXX)
populate=$(podman exec "$CONTAINER" "${NIX[@]}" eval --raw --option sandbox false \
  '.#nixosConfigurations.pi3.config.boot.loader.generic-extlinux-compatible.populateCmd')
podman exec "$CONTAINER" sh -c "$populate -g 0 -c '$toplevel' -d '$CONTAINER_TMP'"
podman exec "$CONTAINER" cat "$CONTAINER_TMP/extlinux/extlinux.conf" > "$WORK/extlinux.new"
podman exec "$CONTAINER" nix-store -qR "$toplevel" > "$WORK/closure.txt"

echo "==> Connecting to $HOST"
ssh_master "cat > '$REMOTE_SCRIPT' && chmod 700 '$REMOTE_SCRIPT'" < deploy-remote.sh

echo "==> Comparing with the running Pi"
ssh_master 'ls -1 /mnt/sd/nix/store' > "$WORK/remote-store.txt"
ssh_master 'ls -1 /mnt/sd/boot/nixos' > "$WORK/remote-boot.txt"
ssh_master 'cat /mnt/sd/boot/extlinux/extlinux.conf 2>/dev/null || true' > "$WORK/extlinux.old"
running=$(ssh_master 'readlink -f /run/current-system')

: > "$WORK/missing-store.txt"
while IFS= read -r path; do
  [[ -n "$path" ]] || continue
  name=${path##*/}
  if ! grep -qxF -- "$name" "$WORK/remote-store.txt"; then
    printf '%s\n' "$name" >> "$WORK/missing-store.txt"
  fi
done < "$WORK/closure.txt"

awk '$1 == "LINUX" || $1 == "INITRD" || $1 == "FDT" || $1 == "FDTDIR" { print $2 }' \
  "$WORK/extlinux.new" \
  | sed 's|^\.\./nixos/||; s|/.*||' | sort -u > "$WORK/needed-boot.txt"

: > "$WORK/missing-boot.txt"
while IFS= read -r name; do
  [[ -n "$name" ]] || continue
  if ! grep -qxF -- "$name" "$WORK/remote-boot.txt"; then
    printf '%s\n' "$name" >> "$WORK/missing-boot.txt"
  fi
done < "$WORK/needed-boot.txt"

store_count=$(wc -l < "$WORK/missing-store.txt" | tr -d '[:space:]')
boot_count=$(wc -l < "$WORK/missing-boot.txt" | tr -d '[:space:]')
echo "    Running system: $running"
echo "    Store paths to add: $store_count; boot entries to add: $boot_count"

if [[ "$running" == "$toplevel" && "$store_count" -eq 0 && "$boot_count" -eq 0 ]]; then
  echo "Pi already runs $toplevel; nothing to deploy."
  exit 0
fi

# Keep the currently running system's boot entry as a manual fallback; the new
# system stays the default. Select the entry by its init path so this also
# works if a previous deploy updated the config but did not reboot.
cp "$WORK/extlinux.new" "$WORK/extlinux.final"
if [[ -s "$WORK/extlinux.old" && "$running" != "$toplevel" ]]; then
  awk -v target="init=$running/init" '
    function flush_entry() {
      if (captured && found && !printed) {
        for (i = 1; i <= count; i++) {
          if (i == 1) print "LABEL nixos-previous";
          else if (lines[i] ~ /^  MENU LABEL/) print "  MENU LABEL NixOS - Previous";
          else print lines[i];
        }
        printed = 1;
      }
      captured = 0; found = 0; count = 0;
    }
    /^LABEL / {
      if (captured) flush_entry();
      captured = 1; count = 1; lines[1] = $0; next;
    }
    {
      if (captured) {
        count++;
        lines[count] = $0;
        if (index($0, target) > 0) found = 1;
      }
    }
    END { if (captured) flush_entry(); }
  ' "$WORK/extlinux.old" > "$WORK/extlinux.previous"
  if [[ -s "$WORK/extlinux.previous" ]]; then
    printf '\n' >> "$WORK/extlinux.final"
    cat "$WORK/extlinux.previous" >> "$WORK/extlinux.final"
  else
    echo "    warning: no existing boot entry found for $running; not adding nixos-previous" >&2
  fi
fi

grep -q '^DEFAULT nixos-default' "$WORK/extlinux.final" || {
  echo "error: generated extlinux.conf has no DEFAULT nixos-default" >&2
  exit 1
}
grep -qF "APPEND init=$toplevel/init " "$WORK/extlinux.final" || {
  echo "error: generated extlinux.conf does not boot $toplevel" >&2
  exit 1
}

: > "$WORK/need-paths.nul"
while IFS= read -r name; do
  [[ -n "$name" ]] && printf '/nix/store/%s\0' "$name" >> "$WORK/need-paths.nul"
done < "$WORK/missing-store.txt"
while IFS= read -r name; do
  [[ -n "$name" ]] && printf '%s/nixos/%s\0' "$CONTAINER_TMP" "$name" >> "$WORK/need-paths.nul"
done < "$WORK/missing-boot.txt"
need_kb=$(podman exec -i "$CONTAINER" xargs -0 -r du -sk -- < "$WORK/need-paths.nul" \
  | awk '{ s += $1 } END { print s + 0 }')
min_kb=$((need_kb + 102400))
echo "    Space needed: $need_kb KiB (+100 MiB margin)"

echo "==> Preparing SD card on the Pi"
ssh_master "sh '$REMOTE_SCRIPT' prepare $min_kb"

if [[ "$store_count" -gt 0 ]]; then
  echo "==> Copying $store_count new store path(s)"
  tr '\n' '\000' < "$WORK/missing-store.txt" \
    | podman exec -i "$CONTAINER" tar -C /nix/store -cf - --null -T - \
    | ssh_master "sh '$REMOTE_SCRIPT' install-store"
fi

if [[ "$boot_count" -gt 0 ]]; then
  echo "==> Copying $boot_count new boot file(s)"
  tr '\n' '\000' < "$WORK/missing-boot.txt" \
    | podman exec -i "$CONTAINER" tar -C "$CONTAINER_TMP/nixos" -cf - --null -T - \
    | ssh_master "sh '$REMOTE_SCRIPT' install-boot"
fi

kernel_file=$(awk '$1 == "LINUX" { sub(/^\.\.\/nixos\//, "", $2); print $2; exit }' "$WORK/extlinux.new")
initrd_file=$(awk '$1 == "INITRD" { sub(/^\.\.\/nixos\//, "", $2); print $2; exit }' "$WORK/extlinux.new")
if [[ -z "$kernel_file" || -z "$initrd_file" ]]; then
  echo "error: generated extlinux.conf is missing LINUX or INITRD" >&2
  exit 1
fi

echo "==> Checking new store and boot files on the Pi"
ssh_master "test -x '$toplevel/init' && test -s '/mnt/sd/boot/nixos/$kernel_file' && test -s '/mnt/sd/boot/nixos/$initrd_file'"

echo "==> Updating extlinux.conf"
ssh_master "sh '$REMOTE_SCRIPT' install-config" < "$WORK/extlinux.final"

echo "==> Rebooting the Pi"
ssh_master 'sync; systemctl reboot --no-block' || true

echo "==> Waiting for the Pi to boot $toplevel"
sleep 5
up=0
i=0
while [[ "$i" -lt 90 ]]; do
  i=$((i + 1))
  running=$(ssh_post 'readlink -f /run/current-system' 2>/dev/null || true)
  if [[ "$running" == "$toplevel" ]]; then
    up=1
    break
  fi
  sleep 2
done
if [[ "$up" -ne 1 ]]; then
  echo "error: Pi did not boot the new system within 3 minutes" >&2
  echo "       the previous entry is available as 'nixos-previous' in the extlinux menu" >&2
  exit 1
fi

echo "==> Verifying services"
ready=0
i=0
while [[ "$i" -lt 30 ]]; do
  i=$((i + 1))
  if ssh_post 'systemctl is-active --quiet sshd && systemctl is-active --quiet meshtastic-serial2tcp && ss -ltn | grep -q ":4403 "' 2>/dev/null; then
    ready=1
    break
  fi
  sleep 2
done
if [[ "$ready" -ne 1 ]]; then
  echo "error: new system booted but sshd or meshtastic-serial2tcp is not ready" >&2
  exit 1
fi

init_path=$(ssh_post "sed -n 's/.*init=\([^ ]*\).*/\1/p' /proc/cmdline")
if [[ "$init_path" != "$toplevel/init" ]]; then
  echo "error: Pi booted with init=$init_path (expected $toplevel/init)" >&2
  exit 1
fi

echo "    $(ssh_post 'readlink -f /run/current-system')"
echo "    sshd: active"
echo "    meshtastic-serial2tcp: active, TCP 4403 listening"
if ssh_post 'ss -lun | grep -q ":5353 "' 2>/dev/null; then
  echo "    mDNS: UDP 5353 listening"
else
  echo "    warning: mDNS UDP 5353 is not listening" >&2
fi
echo "Deployed $toplevel to $HOST"
