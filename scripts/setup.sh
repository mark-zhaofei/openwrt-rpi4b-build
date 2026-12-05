#!/usr/bin/env bash
# Install OpenWRT build dependencies on Ubuntu / Debian.
set -euo pipefail

if ! command -v sudo >/dev/null 2>&1; then
  SUDO=""
else
  SUDO="sudo"
fi

$SUDO apt-get update
$SUDO apt-get install -y --no-install-recommends \
  build-essential clang flex bison g++ gawk gcc-multilib g++-multilib \
  gettext git libncurses-dev libssl-dev python3 python3-setuptools \
  rsync swig unzip zlib1g-dev file wget ccache libelf-dev

echo "Build dependencies installed."
