#!/bin/bash
#
# Back up to a prepared pendrive when it is plugged in.
#
# Started by pendrive-backup@.service, which the udev rule 81-pendrive-backup.rules
# starts. The argument is the partition device, for example /dev/sdb1.
# For a test run, pass a folder instead of a device: it is used as the mount point.
#
# The pendrive is btrfs, mounted without compression. On its top level it has:
#   env.sh      TOKEN=..., and optionally DIRS=(...)
#   @main       subvolume, the folders are mirrored into it
#   @snapshots  subvolume, a read-only snapshot of @main is added after every good
#               backup, named by the UTC time, like 20261228T101530Z
# The desktop automount mounts the top level, so all three are visible under the
# mount point. Do not change the default subvolume of the pendrive.
#
# A pendrive is only used if it has an env.sh with the right TOKEN. That is just a
# guard against backing up to a stick that was not meant for it. env.sh can also
# set DIRS to back up a different list of folders to that pendrive. env.sh is read
# from the top level, outside both subvolumes, so it is not mirrored or snapshotted.
#
# To prepare a pendrive (this destroys everything on it, check lsblk first):
#
#   lsblk -o NAME,SIZE,MODEL,TRAN,MOUNTPOINTS
#   DISK=/dev/sdX                  # the whole disk, for example /dev/sdb
#   PART=${DISK}1
#
#   # Unmount what the desktop mounted, then make a GPT table with one partition.
#   sudo umount "$DISK"?* 2>/dev/null || true
#   sudo wipefs -a "$DISK"
#   sudo parted -s "$DISK" mklabel gpt mkpart backup btrfs 1MiB 100%
#   sudo partprobe "$DISK"
#   sudo udevadm settle
#
#   # btrfs, with metadata and data both DUP: every block is stored twice on the stick,
#   # so it holds half as much. Compression is only a mount option, so there is
#   # nothing to do for "no compression".
#   sudo mkfs.btrfs -f -m dup -d dup -L backup "$PART"
#
#   # Mount the top level, make the subvolumes, give them to the user who runs this.
#   sudo umount "$PART" 2>/dev/null || true      # in case it was automounted again
#   sudo mount "$PART" /mnt
#   sudo btrfs subvolume create /mnt/@main
#   sudo btrfs subvolume create /mnt/@snapshots
#   sudo chown "$USER": /mnt/@main /mnt/@snapshots
#
#   # env.sh on the top level, with the token of the installed script.
#   token=$(sed -n 's/^required_token="\(.*\)"$/\1/p' ~/.local/bin/pendrive-backup.sh)
#   printf 'TOKEN=%s\n' "$token" | sudo tee /mnt/env.sh >/dev/null
#   # Optional, another folder list for this stick. Single quotes: $HOME is read
#   # when env.sh is sourced.
#   # printf 'DIRS=(\n  "$HOME/Homebox/LocalBox"\n)\n' | sudo tee -a /mnt/env.sh >/dev/null
#
#   # Check: both inode numbers must be 256, and env.sh must show the token.
#   ls -la /mnt
#   stat -c '%i %n' /mnt/@main /mnt/@snapshots
#   cat /mnt/env.sh
#
#   sync
#   sudo umount /mnt
#
# While preparing, the udev rule does not start a backup: it only matches "add", and
# the partition has no filesystem yet at that point.
#
# If required_token below is changed, sticks with the old token are ignored until
# their env.sh is updated. That is also how to keep an old stick from being used.
#
# This script runs as the user, so it cannot delete old snapshots. As root:
#   btrfs subvolume delete <mount point>/@snapshots/<name>

export PATH="$HOME/.local/bin:/usr/local/bin:$PATH"

prog=$(basename "$0")
exec > >(logger -i -s -p user.info -t "$prog")
exec 2>&1

required_token="3274d5c7-8c1f-400f-a3aa-17481d07da2c"

# Missing folders are skipped, so they can be added later on this machine.
DIRS=(
  "$HOME/.local/share/icons/crystal"
  "$HOME/.local/share/icons/oxygen"
  "$HOME/Dropbox/Private/CloudBox"
  "$HOME/Dropbox/Private/CloudPass"
  "$HOME/Homebox/LocalBox"
  "$HOME/Homebox/LocalPass"
  "$HOME/Homebox/LocalWork"
  "$HOME/Homebox/PrivateLegacy"
)

target=${1:-}
if [[ -z "$target" ]]; then
  echo "usage: $prog <device or folder>"
  exit 1
fi

is_device=0
if [[ -b "$target" ]]; then
  is_device=1
elif [[ ! -d "$target" ]]; then
  echo "not a block device or a folder: $target"
  exit 1
fi

find_mount() {
  findmnt -n -o TARGET --source "$target" | head -n 1
}

mnt=$target
we_mounted=0
if (( is_device )); then
  mnt=$(find_mount)
  if [[ -z "$mnt" ]]; then
    # The desktop usually mounts it. If it has not yet, mount it here.
    if udisksctl mount -b "$target" --no-user-interaction; then
      we_mounted=1
    fi
    # If the desktop mounted it at the same moment, our mount fails but it is there.
    for _ in 1 2 3 4 5; do
      mnt=$(find_mount)
      [[ -n "$mnt" ]] && break
      sleep 1
    done
  fi
  if [[ -z "$mnt" ]]; then
    echo "$target could not be mounted, leaving it alone"
    exit 0
  fi
fi

unmount_if_ours() {
  if (( we_mounted )); then
    udisksctl unmount -b "$target" --no-user-interaction
  fi
}

# Read the token without running anything from the stick. Only after it matches
# is env.sh sourced, to pick up an optional DIRS list.
token=
if [[ -f "$mnt/env.sh" ]]; then
  token=$(sed -n 's/^TOKEN=//p' "$mnt/env.sh" | head -n 1 | tr -d "\"' \r")
fi
if [[ "$token" != "$required_token" ]]; then
  echo "$mnt is not a backup pendrive, leaving it alone"
  unmount_if_ours
  exit 0
fi
# shellcheck disable=SC1091
source "$mnt/env.sh"

notify-send "Start backup - $mnt"

main="$mnt/@main"
snapshots="$mnt/@snapshots"

# The root folder of every subvolume has inode number 256, and anyone can check that.
is_subvolume() {
  [[ -d "$1" && $(stat -c %i "$1") == 256 ]]
}

if ! is_subvolume "$main" || ! is_subvolume "$snapshots"; then
  echo "$mnt has no @main and @snapshots subvolumes on its top level"
  notify-send -u critical --icon dialog-error "No @main and @snapshots subvolumes on $mnt, check logs!"
  exit 1
fi
if [[ ! -w "$main" || ! -w "$snapshots" ]]; then
  echo "cannot write to @main or @snapshots on $mnt, they must be owned by $(id -un)"
  notify-send -u critical --icon dialog-error "Cannot write to $mnt, check logs!"
  exit 1
fi

failed=0
for src in "${DIRS[@]}"; do
  if [[ ! -e "$src" ]]; then
    echo "skip, not found: $src"
    continue
  fi
  # Old versions are kept by the snapshots, so there is no --backup-dir. A changed
  # file is written in place and only its changed blocks are sent, so a snapshot
  # and @main share the rest. If the run is cut short, the last snapshot is intact.
  if ! rsync -r -l -t -p -o -g -x -c -s --delete --inplace --no-whole-file \
      --info=NAME1,STATS,REMOVE,SKIP \
      --exclude='*.lock' "$src" "$main/"; then
    failed=1
    notify-send -u critical --icon dialog-error "Backup error in $src, check logs!"
  fi
done

sync

if (( failed )); then
  # No snapshot, so a half finished run is never kept as a good backup.
  # Leave the stick mounted so the problem can be looked at.
  exit 1
fi

snap="$snapshots/$(date -u +%Y%m%dT%H%M%SZ)"
if ! btrfs subvolume snapshot -r "$main" "$snap"; then
  notify-send -u critical --icon dialog-error "Cannot create snapshot $snap, check logs!"
  exit 1
fi
sync

if (( is_device )); then
  if udisksctl unmount -b "$target" --no-user-interaction; then
    notify-send "Backup done, you can remove the pendrive - $mnt"
  else
    notify-send -u critical --icon dialog-error "Backup done, but cannot unmount $mnt, check logs!"
  fi
else
  notify-send "Backup done - $mnt"
fi
