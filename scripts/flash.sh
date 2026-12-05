#!/usr/bin/env bash
# Write an OpenWRT SD-card image to a removable device.
# DANGER: choosing the wrong device destroys data. Read the prompts carefully.
set -euo pipefail

if [ "$(id -u)" -eq 0 ]; then
  SUDO=""
elif command -v sudo >/dev/null 2>&1; then
  SUDO="sudo"
else
  echo "Run as root or install sudo."
  exit 1
fi

usage() {
  echo "Usage: $0 <firmware.img.gz> <sd-device>"
  echo "Example: $0 openwrt-bcm27xx-bcm2711-rpi-4-sysupgrade.img.gz /dev/sdX"
  exit 1
}

[ $# -eq 2 ] || usage
IMAGE="$1"
DEV="$2"

[ -f "$IMAGE" ] || { echo "Image not found: $IMAGE"; exit 1; }

case "$DEV" in
  /dev/sd[a-z]|/dev/mmcblk[0-9]) ;;
  *) echo "Refusing: '$DEV' is not a typical removable device path."; exit 1 ;;
esac

[ -b "$DEV" ] || { echo "Not a block device: $DEV"; exit 1; }

if mount | grep -q "^${DEV}"; then
  echo "Refusing: $DEV appears to be mounted. Unmount it first."
  exit 1
fi

echo "============================================================"
echo " WARNING: this will ERASE ALL DATA on $DEV"
echo " Image : $IMAGE"
echo " Target: $DEV"
echo "============================================================"
read -r -p "Type YES to continue: " ANSWER
[ "$ANSWER" = "YES" ] || { echo "Aborted."; exit 1; }

zcat "$IMAGE" | "$SUDO" dd of="$DEV" bs=4M conv=fsync status=progress
sync
echo "Write complete. You can now insert the SD card into the RPi 4B."
