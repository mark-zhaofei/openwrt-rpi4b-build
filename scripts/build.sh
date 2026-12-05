#!/usr/bin/env bash
# Local OpenWRT build for Raspberry Pi 4B.
# Mirrors what .github/workflows/build.yml does on the runner.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OPENWRT_DIR="${OPENWRT_DIR:-$ROOT/openwrt}"
OPENWRT_REF="${OPENWRT_REF:-v24.10.8}"
JOBS="${JOBS:-$(nproc)}"

if [ ! -d "$OPENWRT_DIR/.git" ]; then
  echo "Cloning OpenWRT $OPENWRT_REF into $OPENWRT_DIR"
  git clone --depth 1 --branch "$OPENWRT_REF" https://github.com/openwrt/openwrt.git "$OPENWRT_DIR"
fi

cd "$OPENWRT_DIR"

echo "[1/5] Updating feeds"
./scripts/feeds update -a
./scripts/feeds install -a

echo "[2/5] Generating .config from config/diffconfig"
cp "$ROOT/config/diffconfig" .config
make defconfig

echo "[3/5] Installing rootfs overlay"
mkdir -p files
cp -a "$ROOT/files/." files/

echo "[4/5] Downloading sources"
make -j"$JOBS" download

echo "[5/5] Building firmware"
make -j"$JOBS"

echo ""
echo "Done. Firmware directory:"
echo "  $OPENWRT_DIR/bin/targets/bcm27xx/bcm2711/"
ls -lh "$OPENWRT_DIR/bin/targets/bcm27xx/bcm2711/"*.img.gz 2>/dev/null || true
