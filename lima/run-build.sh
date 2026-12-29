#!/bin/bash
# Runs inside the Arch Linux ARM Lima VM (as the Lima user).
#   run-build.sh <steamos-recovery.img.bz2 basename in ~/steamos> [installer options...]
# Decompresses the official recovery image, clones the upstream project,
# applies the arm64/Rosetta patch and runs steamos-nvidia-installer.sh.
set -euo pipefail

BZ2_NAME="$1"; shift
SDIR="$HOME/steamos"
BZ2="$SDIR/$BZ2_NAME"
IMG="${BZ2%.bz2}"
REPO="$HOME/steamos-nvidia-installer"
PATCHER="${PATCHER:-/tmp/patch-installer.py}"

[ -f "$BZ2" ] || { echo "run-build: missing $BZ2" >&2; exit 1; }

if [ ! -f "$IMG" ]; then
  echo "== decompressing $(basename "$BZ2") -> $(basename "$IMG")"
  lbzip2 -dc "$BZ2" > "$IMG.part"
  mv "$IMG.part" "$IMG"
fi

if [ ! -d "$REPO/.git" ]; then
  git clone --depth 1 "${UPSTREAM_REPO:-https://github.com/28allday/steamos-nvidia-installer.git}" "$REPO"
else
  git -C "$REPO" pull --ff-only || echo "run-build: warning: could not update upstream checkout, using existing one"
fi

python3 "$PATCHER" "$REPO/steamos-nvidia-installer.sh"

LOG="$SDIR/install.log"
echo "== running: sudo ./steamos-nvidia-installer.sh $* $(basename "$IMG")"
cd "$REPO"
sudo ./steamos-nvidia-installer.sh "$@" "$IMG" 2>&1 | tee "$LOG"
