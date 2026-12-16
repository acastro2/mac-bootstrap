#!/usr/bin/env bash
# ec2-home-volume.sh — keep the EC2 workspace home on a separate EBS volume.
# Runs on the EC2 Ubuntu guest as root (or with passwordless sudo).
#
#   sudo bash vm/ec2-home-volume.sh status
#   sudo bash vm/ec2-home-volume.sh init DEVICE [--yes] [--force]
#   sudo bash vm/ec2-home-volume.sh mount DEVICE|UUID=...|LABEL=... [--force]
#
# The data volume mounts at /home/ubuntu by UUID in /etc/fstab with noatime.
# The hardcoded compatibility symlink /home/acastro20.guest -> /home/ubuntu
# is recreated too. `init` formats an empty device ext4 with label den-data and
# then mounts it. `mount` never formats. Without --force it refuses to hide a
# non-empty root-disk /home/ubuntu directory.
set -euo pipefail

say() { printf 'ec2-home-volume: %s\n' "$*" >&2; }
out() { printf '%s\n' "$*"; }
die() { say "$*"; exit 1; }

HOME_DIR="/home/ubuntu"
GUEST_LINK="/home/acastro20.guest"
LABEL="den-data"

usage() {
  cat <<'EOF'
ec2-home-volume — persistent home volume for the Den EC2 workstation.

Usage:
  sudo bash vm/ec2-home-volume.sh status
      Read-only check: /home/ubuntu is a separate ext4 mount, fstab has its
      UUID, and /home/acastro20.guest points at /home/ubuntu.

  sudo bash vm/ec2-home-volume.sh init DEVICE [--yes] [--force]
      Confirm DEVICE is not the root disk, format it ext4 label den-data,
      copy any existing /home/ubuntu contents (including .ssh) onto it, add
      its UUID to /etc/fstab, mount it at /home/ubuntu and create the guest
      symlink. Requires --yes. Use mount for an existing data volume; --force
      wipes a filesystem already on DEVICE.

  sudo bash vm/ec2-home-volume.sh mount DEVICE|UUID=...|LABEL=... [--force]
      Add the existing filesystem's UUID to /etc/fstab when missing, mount it
      at /home/ubuntu (without formatting), and create the guest symlink.
      Refuses to hide a non-empty root /home/ubuntu unless --force is given.
      Use --force in cloud-init when replacing an instance around an existing
      data volume.
EOF
}

root_prefix() {
  if [ "$(id -u)" = 0 ]; then
    ROOT=""
  elif command -v sudo >/dev/null 2>&1 && sudo -n true 2>/dev/null; then
    ROOT="sudo -n"
  else
    die "run as root or with passwordless sudo"
  fi
}

run_root() {
  if [ -n "${ROOT:-}" ]; then
    # shellcheck disable=SC2086  # ROOT is empty or the fixed word sudo -n.
    $ROOT "$@"
  else
    "$@"
  fi
}

blkid_get() { run_root blkid "$@"; }

resolve_device() { # resolve_device SPEC -> prints /dev/...
  local spec=$1 dev=""
  case $spec in
    UUID=*) dev=$(blkid_get -U "${spec#UUID=}" 2>/dev/null || true) ;;
    LABEL=*) dev=$(blkid_get -L "${spec#LABEL=}" 2>/dev/null || true) ;;
    /dev/*) dev=$spec ;;
    *) die "device must be /dev/..., UUID=..., or LABEL=..." ;;
  esac
  [ -n "$dev" ] || die "no block device matches $spec"
  [ -b "$dev" ] || die "$spec resolves to $dev, which is not a block device"
  printf '%s' "$dev"
}

root_disk() {
  local src pk
  src=$(findmnt -n -o SOURCE / | head -n 1)
  [ -n "$src" ] || return 0
  src=$(readlink -f -- "$src" 2>/dev/null || printf '%s' "$src")
  pk=$(lsblk -no PKNAME "$src" 2>/dev/null | head -n 1 || true)
  if [ -n "$pk" ]; then
    printf '/dev/%s' "$pk"
  else
    printf '%s' "$src"
  fi
}

device_disk() {
  local dev=$1 pk
  pk=$(lsblk -no PKNAME "$dev" 2>/dev/null | head -n 1 || true)
  if [ -n "$pk" ]; then
    printf '/dev/%s' "$pk"
  else
    printf '%s' "$dev"
  fi
}

fstab_has_uuid() {
  local uuid=$1
  grep -Eq "^[[:space:]]*UUID=${uuid}[[:space:]]+${HOME_DIR}[[:space:]]" /etc/fstab 2>/dev/null
}

add_fstab_uuid() {
  local uuid=$1 backup
  fstab_has_uuid "$uuid" && return 0
  backup="/etc/fstab.den-data.bak.$(date +%Y%m%d%H%M%S)"
  run_root cp -a /etc/fstab "$backup"
  printf '\n# den-data-home: persistent home volume\nUUID=%s %s ext4 defaults,noatime 0 2\n' \
    "$uuid" "$HOME_DIR" | run_root tee -a /etc/fstab >/dev/null
  say "added UUID=$uuid to /etc/fstab (backup $backup)"
}

ensure_symlink() {
  local force=${1:-0}
  if [ -L "$GUEST_LINK" ]; then
    [ "$(readlink "$GUEST_LINK")" = "$HOME_DIR" ] && return 0
  fi
  if [ -e "$GUEST_LINK" ] || [ -L "$GUEST_LINK" ]; then
    [ "$force" = 1 ] || die "$GUEST_LINK exists and is not a symlink to $HOME_DIR"
    run_root rm -f "$GUEST_LINK"
  fi
  run_root ln -s "$HOME_DIR" "$GUEST_LINK"
  say "created $GUEST_LINK -> $HOME_DIR"
}

mount_existing() { # mount_existing DEVICE FORCE
  local dev=$1 force=$2 fstype uuid cur rootdev disk
  fstype=$(blkid_get -s TYPE -o value "$dev" 2>/dev/null || true)
  [ "$fstype" = ext4 ] || die "$dev is not ext4 (found ${fstype:-none}); refusing to mount"
  uuid=$(blkid_get -s UUID -o value "$dev" 2>/dev/null || true)
  [ -n "$uuid" ] || die "cannot read filesystem UUID on $dev"
  rootdev=$(findmnt -n -o SOURCE "$HOME_DIR" 2>/dev/null || true)
  if [ -n "$rootdev" ] && [ "$rootdev" != "$dev" ]; then
    die "$HOME_DIR is already mounted from $rootdev, not $dev"
  fi
  if [ "$rootdev" = "$dev" ]; then
    out "home_mount=already-mounted"
  else
    if [ -e "$HOME_DIR" ] && [ ! -d "$HOME_DIR" ]; then
      die "$HOME_DIR exists and is not a directory"
    fi
    if [ -d "$HOME_DIR" ] && [ -n "$(ls -A "$HOME_DIR" 2>/dev/null || true)" ] && [ "$force" != 1 ]; then
      die "$HOME_DIR has root-disk files; refusing to hide them (use --force for replacement cloud-init)"
    fi
    run_root mkdir -p "$HOME_DIR"
    run_root chmod 0750 "$HOME_DIR"
    add_fstab_uuid "$uuid"
    run_root mount "$HOME_DIR"
    out "home_mount=mounted"
  fi
  cur=$(findmnt -n -o SOURCE "$HOME_DIR" 2>/dev/null || true)
  [ "$cur" = "$dev" ] || die "mount check failed: $HOME_DIR is on ${cur:-nothing}, expected $dev"
  ensure_symlink "$force"
  out "home_device=$dev"
  out "home_uuid=$uuid"
  out "home_mount=$HOME_DIR"
}

cmd_status() {
  local src fstype uuid rootdisk disk fstab_link symlink_ok=no
  src=$(findmnt -n -o SOURCE "$HOME_DIR" 2>/dev/null || true)
  [ -n "$src" ] || die "$HOME_DIR is not a separate mount"
  rootdisk=$(root_disk)
  disk=$(device_disk "$src")
  [ "$disk" != "$rootdisk" ] || die "$HOME_DIR is still on the root disk ($rootdisk)"
  fstype=$(findmnt -n -o FSTYPE "$HOME_DIR" 2>/dev/null || true)
  [ "$fstype" = ext4 ] || die "$HOME_DIR filesystem is ${fstype:-unknown}, expected ext4"
  uuid=$(blkid_get -s UUID -o value "$src" 2>/dev/null || true)
  [ -n "$uuid" ] || die "cannot read filesystem UUID for $src"
  fstab_link=no
  fstab_has_uuid "$uuid" && fstab_link=yes
  if [ -L "$GUEST_LINK" ] && [ "$(readlink "$GUEST_LINK")" = "$HOME_DIR" ]; then
    symlink_ok=yes
  fi
  out "home_source=$src"
  out "home_device=$disk"
  out "root_device=$rootdisk"
  out "home_fstype=$fstype"
  out "home_uuid=$uuid"
  out "home_fstab=$fstab_link"
  out "guest_symlink=$symlink_ok"
  if [ "$fstab_link" != yes ] || [ "$symlink_ok" != yes ]; then
    return 1
  fi
  return 0
}

cmd_init() {
  local dev="" orig_dev confirm=0 force=0 fstype pttype children mounts devtype disk rootdisk
  while [ $# -gt 0 ]; do
    case $1 in
      --yes) confirm=1 ;;
      --force) force=1 ;;
      -*) die "unknown init option: $1" ;;
      *) [ -z "$dev" ] || die "init takes one DEVICE"; dev=$1 ;;
    esac
    shift
  done
  [ -n "$dev" ] || die "init needs DEVICE"
  [ "$confirm" = 1 ] || die "init formats a disk; re-run with --yes"
  [ "$(id -u)" = 0 ] || command -v sudo >/dev/null 2>&1 || die "run as root"

  # Canonicalize first so symlinks and /dev/disk/by-id links cannot bypass
  # block-device or root-disk checks.
  orig_dev=$dev
  dev=$(readlink -f -- "$orig_dev" 2>/dev/null || true)
  [ -n "$dev" ] && [ -b "$dev" ] || die "$orig_dev (${dev:-unresolved}) is not a block device"

  rootdisk=$(root_disk)
  [ -n "$rootdisk" ] || die "cannot determine root disk"
  disk=$(device_disk "$dev")
  disk=$(readlink -f -- "$disk" 2>/dev/null || printf '%s' "$disk")
  if [ "$dev" = "$rootdisk" ] || [ "$disk" = "$rootdisk" ]; then
    die "refusing to format the root disk ($rootdisk)"
  fi

  devtype=$(lsblk -dn -o TYPE "$dev" 2>/dev/null | head -n 1 || true)
  [ "$devtype" = disk ] || die "$dev is not a whole disk (type: ${devtype:-unknown})"

  if ! mounts=$(lsblk -n -o MOUNTPOINT "$dev" 2>/dev/null); then
    die "cannot inspect mount state of $dev"
  fi
  mounts=$(printf '%s\n' "$mounts" | grep -v '^[[:space:]]*$' || true)
  if [ -n "$mounts" ] || findmnt -n -S "$dev" >/dev/null 2>&1; then
    die "$dev (or a partition on it) is mounted; unmount it first"
  fi

  fstype=$(blkid_get -s TYPE -o value "$dev" 2>/dev/null || true)
  pttype=$(blkid_get -s PTTYPE -o value "$dev" 2>/dev/null || true)
  children=$(lsblk -rno NAME "$dev" 2>/dev/null | sed '1d' | tr '\n' ' ' | sed 's/[[:space:]]*$//' || true)
  if [ -n "$fstype" ] || [ -n "$pttype" ] || [ -n "$children" ]; then
    if [ "$force" != 1 ]; then
      die "$dev is not empty (filesystem=${fstype:-none}, partition_table=${pttype:-none}, children=${children:-none}; use mount for an existing data volume, or --force to wipe)"
    fi
    say "wiping existing filesystem/signatures on $dev (--force)"
    run_root wipefs -a "$dev" >/dev/null
  fi
  say "formatting $dev ext4 label $LABEL"
  run_root mkfs.ext4 -F -L "$LABEL" -m 1 "$dev" >/dev/null
  run_root tune2fs -o discard "$dev" >/dev/null 2>&1 || true
  # Preserve the existing root-disk home (including .ssh/authorized_keys) before
  # mounting the new volume over /home/ubuntu, so a fresh instance stays reachable.
  local tmpmnt="/mnt/den-home-init"
  run_root mkdir -p "$tmpmnt"
  run_root mount "$dev" "$tmpmnt"
  if [ -d "$HOME_DIR" ] && [ -n "$(ls -A "$HOME_DIR" 2>/dev/null || true)" ]; then
    say "copying existing $HOME_DIR onto $dev"
    if ! {
      if command -v rsync >/dev/null 2>&1; then
        run_root rsync -aHAX "$HOME_DIR/" "$tmpmnt/"
      else
        run_root cp -a "$HOME_DIR/." "$tmpmnt/"
      fi
    }; then
      run_root umount "$tmpmnt" || true
      run_root rmdir "$tmpmnt" || true
      die "could not copy $HOME_DIR onto $dev; nothing was mounted over home"
    fi
  fi
  run_root umount "$tmpmnt"
  run_root rmdir "$tmpmnt"
  mount_existing "$dev" 1
  cmd_status
}

cmd_mount() {
  local spec="" force=0 dev
  while [ $# -gt 0 ]; do
    case $1 in
      --force) force=1 ;;
      -*) die "unknown mount option: $1" ;;
      *) [ -z "$spec" ] || die "mount takes one DEVICE|UUID=...|LABEL=..."; spec=$1 ;;
    esac
    shift
  done
  [ -n "$spec" ] || die "mount needs DEVICE|UUID=...|LABEL=..."
  dev=$(resolve_device "$spec")
  mount_existing "$dev" "$force"
}

root_prefix
case ${1:-} in
  status)
    shift
    [ $# -eq 0 ] || die "status takes no arguments"
    cmd_status
    ;;
  init)
    shift
    cmd_init "$@"
    ;;
  mount)
    shift
    cmd_mount "$@"
    ;;
  help|-h|--help|'')
    usage
    ;;
  *)
    usage >&2
    die "unknown command: $1"
    ;;
esac
