#!/usr/bin/env bash
set -euo pipefail

# Find the partition by NTFS label "TOSHIBA EXT"
part=$(sudo blkid -L "TOSHIBA EXT" 2>/dev/null || true)

if [[ -z "$part" ]]; then
  echo "No partition with label 'TOSHIBA EXT' found."
  exit 1
fi

# Derive the parent disk (strip trailing digit(s), handle nvme-style p1)
disk=$(echo "$part" | sed 's/p\?[0-9]\+$//')

echo "Found: $part on $disk"

# Unmount if already mounted
if sudo umount "$part" 2>/dev/null; then
  echo "Unmounted $part."
fi

# Run ntfsfix
echo "Running ntfsfix..."
sudo ntfsfix -d "$part"

# Walk up the sysfs tree to find the USB device and cycle its power
echo "Cycling USB device..."
dev_sysfs=$(udevadm info -q path -n "$disk" 2>/dev/null || true)
usb_sys_path=""
if [[ -n "$dev_sysfs" ]]; then
  path="/sys$dev_sysfs"
  while [[ "$path" != "/sys" && "$path" != "/" ]]; do
    basename_path=$(basename "$path")
    if [[ -f "$path/authorized" && "$basename_path" != *:* ]]; then
      usb_sys_path="$path"
      break
    fi
    path=$(dirname "$path")
  done
fi

if [[ -n "$usb_sys_path" ]]; then
  echo 0 | sudo tee "$usb_sys_path/authorized" > /dev/null
  echo "USB device deauthorized. Waiting..."
  sleep 2
  echo 1 | sudo tee "$usb_sys_path/authorized" > /dev/null
  echo "USB device reauthorized. Waiting for re-enumeration..."
  sleep 5
else
  echo "Warning: could not find USB sysfs path — skipping cycle."
fi

# Wait for the partition to reappear by label (device node may change after re-enumeration)
echo "Waiting for 'TOSHIBA EXT' to reappear..."
new_part=""
for i in $(seq 1 30); do
  new_part=$(sudo blkid -L "TOSHIBA EXT" 2>/dev/null || true)
  if [[ -n "$new_part" && -b "$new_part" ]]; then
    echo "Device reappeared as $new_part."
    break
  fi
  if [[ $i -eq 30 ]]; then
    echo "Timeout: 'TOSHIBA EXT' did not reappear."
    exit 1
  fi
  sleep 1
done
part="$new_part"

# Mount via udisksctl (no sudo needed, auto-mounts to /media/$USER/<label>)
echo "Mounting..."
mount_point=$(udisksctl mount -b "$part" | grep -oP '(?<=at ).*')
echo "Mounted at $mount_point"

xdg-open "$mount_point" >/dev/null 2>&1 || true
echo "Done."
