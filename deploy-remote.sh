#!/bin/sh
# Remote half of deploy.sh. Runs as root on the Pi; reads tar streams on stdin
# for install-store/install-boot/install-config. The SD card stays mounted
# read-only except while a phase is writing; failures remount it read-only.
#
# /mnt/sd/nix/store is shadowed by a separate read-only mount (the source of
# the /nix/store bind mount), so writes go through a private bind mount of
# /mnt/sd that exposes the underlying ext4 filesystem without that submount.
set -eu

SD=/mnt/sd
BIND=/run/meshtastic-deploy-sd
STORE="$BIND/nix/store"
BOOT="$BIND/boot"
STAGE_STORE="$STORE/.deploy-store"
STAGE_BOOT="$BIND/.deploy-boot"
READ_WRITE=0

remount_ro() {
  if [ "$READ_WRITE" = 1 ]; then
    sync
    umount "$BIND" 2>/dev/null || umount -l "$BIND" 2>/dev/null || true
    rmdir "$BIND" 2>/dev/null || true
    mount -o remount,ro "$SD" 2>/dev/null || true
    READ_WRITE=0
  fi
}

cleanup() {
  rc=$?
  trap - EXIT HUP INT TERM
  remount_ro
  exit "$rc"
}
trap cleanup EXIT HUP INT TERM

remount_rw() {
  if [ "$READ_WRITE" = 0 ]; then
    mount -o remount,rw "$SD"
    if mountpoint -q "$BIND"; then
      umount "$BIND" 2>/dev/null || umount -l "$BIND" 2>/dev/null || true
    fi
    mkdir -p "$BIND"
    mount --bind "$SD" "$BIND"
    READ_WRITE=1
  fi
}

remove_stage() {
  if [ -e "$1" ]; then
    chmod -R u+w "$1" 2>/dev/null || true
    rm -rf -- "$1"
  fi
}

prepare() {
  min_kb="${1:-0}"
  [ -b /dev/disk/by-label/NIXOS_SD ] || {
    echo "error: /dev/disk/by-label/NIXOS_SD not found" >&2
    exit 1
  }
  root_part=$(readlink -f /dev/disk/by-label/NIXOS_SD)
  mountpoint -q "$SD" || {
    echo "error: $SD is not mounted" >&2
    exit 1
  }

  remount_rw
  remove_stage "$STAGE_STORE"
  remove_stage "$SD/.deploy-store"
  remove_stage "$STAGE_BOOT"

  disk=$(lsblk -npo PKNAME "$root_part" | head -n 1)
  part_num=$(cat "/sys/class/block/${root_part##*/}/partition")
  disk_sectors=$(cat "/sys/class/block/${disk##*/}/size")
  part_start=$(cat "/sys/class/block/${root_part##*/}/start")
  part_size=$(cat "/sys/class/block/${root_part##*/}/size")

  if [ $((part_start + part_size)) -lt "$disk_sectors" ]; then
    echo "Growing $root_part to fill $disk"
    printf ',+,\n' | sfdisk -N"$part_num" --no-reread "$disk" >/dev/null
    partprobe "$disk" >/dev/null 2>&1 || true
    # BLKRRPART can fail while partitions are mounted; update the kernel's
    # partition size online with partx when available.
    if [ -x /run/current-system/sw/bin/partx ]; then
      /run/current-system/sw/bin/partx -u "$disk" >/dev/null 2>&1 || true
    fi
    i=0
    while [ "$(cat "/sys/class/block/${root_part##*/}/size")" = "$part_size" ] && [ "$i" -lt 10 ]; do
      i=$((i + 1))
      sleep 1
    done
    if [ "$(cat "/sys/class/block/${root_part##*/}/size")" = "$part_size" ]; then
      echo "error: kernel did not pick up the grown partition size" >&2
      exit 1
    fi
    resize2fs "$root_part"
  fi

  avail_kb=$(df -Pk "$SD" | awk 'NR == 2 { print $4 }')
  if [ "$avail_kb" -lt "$min_kb" ]; then
    echo "error: insufficient space on $SD: ${avail_kb} KiB available, ${min_kb} KiB required" >&2
    exit 1
  fi
  echo "SD free space: ${avail_kb} KiB"
}

install_store() {
  remount_rw
  remove_stage "$STAGE_STORE"
  mkdir -p "$STAGE_STORE"
  tar -C "$STAGE_STORE" -xf -

  moved=0
  for path in "$STAGE_STORE"/*; do
    [ -e "$path" ] || continue
    name=${path##*/}
    case "$name" in
      .*|*/*)
        echo "error: invalid store path name '$name'" >&2
        exit 1
        ;;
    esac
    if [ -e "$STORE/$name" ]; then
      echo "Store path already present, skipping: $name" >&2
    else
      mv "$path" "$STORE/$name"
      moved=$((moved + 1))
    fi
  done
  remove_stage "$STAGE_STORE"
  echo "Installed $moved store path(s)"
}

install_boot() {
  remount_rw
  remove_stage "$STAGE_BOOT"
  mkdir -p "$STAGE_BOOT" "$BOOT/nixos"
  tar -C "$STAGE_BOOT" -xf -

  moved=0
  for path in "$STAGE_BOOT"/*; do
    [ -e "$path" ] || continue
    name=${path##*/}
    case "$name" in
      .*|*/*)
        echo "error: invalid boot file name '$name'" >&2
        exit 1
        ;;
    esac
    if [ -e "$BOOT/nixos/$name" ]; then
      echo "Boot file already present, skipping: $name" >&2
    else
      mv "$path" "$BOOT/nixos/$name"
      moved=$((moved + 1))
    fi
  done
  remove_stage "$STAGE_BOOT"
  echo "Installed $moved boot file(s)"
}

install_config() {
  remount_rw
  tmp="$BOOT/extlinux/extlinux.conf.deploy.$$"
  cat > "$tmp"
  if [ ! -s "$tmp" ] ||
    ! grep -q '^DEFAULT nixos-default' "$tmp" ||
    ! grep -q '^LABEL nixos-default' "$tmp"; then
    rm -f -- "$tmp"
    echo "error: invalid extlinux.conf received" >&2
    exit 1
  fi
  mv -f -- "$tmp" "$BOOT/extlinux/extlinux.conf"
  echo "Updated extlinux.conf"
}

phase=${1:-}
case "$phase" in
  prepare)
    shift
    prepare "${1:-0}"
    ;;
  install-store)
    install_store
    ;;
  install-boot)
    install_boot
    ;;
  install-config)
    install_config
    ;;
  *)
    echo "usage: $0 prepare <min-free-kb> | install-store | install-boot | install-config" >&2
    exit 2
    ;;
esac
