#!/bin/bash
# Install the CS8409 driver (with the 7.0 ABI fix) via DKMS.
# Usage:  sudo ./install.sh
# This is the all-in-one path: it clones the compatible upstream branch,
# applies the ABI patch, then registers/builds/installs with DKMS.
set -e

NAME="snd-hda-codec-cs8409"
VER="1.0"
KVER="$(uname -r)"
WORK="/usr/src/$NAME-$VER"
UPSTREAM_REPO="https://github.com/daviddoll/snd-hda-codec-cs8409.git"
UPSTREAM_BRANCH="kernel-6.17-hda-compat"
HERE="$(cd "$(dirname "$0")" && pwd)"

if [ "$(id -u)" -ne 0 ]; then
    echo "ERROR: run as root (sudo ./install.sh)" >&2
    exit 1
fi

echo "Kernel: $KVER"

# --- 0) prerequisites -------------------------------------------------------
echo "== [0/6] dependencies =="
if command -v apt-get >/dev/null 2>&1; then
    apt-get update -qq
    apt-get install -y -qq build-essential dkms patch git "linux-headers-$KVER"
fi

# --- 1) remove any manual / conflicting install ----------------------------
echo "== [1/6] remove old manual module =="
rm -f "/lib/modules/$KVER/updates/snd-hda-codec-cs8409.ko" \
      "/lib/modules/$KVER/updates/snd-hda-codec-cs8409.ko.bak-abi"
if dkms status -m "$NAME" -v "$VER" 2>/dev/null | grep -q installed; then
    echo "Removing existing DKMS instance..."
    dkms remove "$NAME/$VER" --all || true
fi

# --- 2) fetch upstream compatible branch ----------------------------------
echo "== [2/6] fetch upstream ($UPSTREAM_BRANCH) =="
rm -rf /tmp/cs8409-upstream
git clone --depth 1 -b "$UPSTREAM_BRANCH" "$UPSTREAM_REPO" /tmp/cs8409-upstream

# --- 3) prepare module source tree ----------------------------------------
echo "== [3/6] prepare source tree at $WORK =="
rm -rf "$WORK"
mkdir -p "$WORK"
cp /tmp/cs8409-upstream/*.c /tmp/cs8409-upstream/*.h /tmp/cs8409-upstream/Makefile "$WORK"/
rm -f "$WORK"/*.mod.c

# --- 4) apply the ABI fix --------------------------------------------------
echo "== [4/6] apply 7.0 ABI fix =="
cd "$WORK"
git init -q
git add -A
git -c user.email=fix@local -c user.name=fix commit -qm base
git apply "$HERE/patches/0001-fix-hda-multi-out-abi-linux-7.0.patch"
grep -q 'share_spdif_kctl' hda_local.h || { echo "patch did not apply!" >&2; exit 1; }
# DKMS does not need the temporary .git; drop it to keep the tree clean.
rm -rf "$WORK/.git"
cp "$HERE/dkms.conf" "$WORK/dkms.conf"
chown -R root:root "$WORK"
chmod 644 "$WORK"/*

# --- 5) DKMS add / build / install ----------------------------------------
echo "== [5/6] dkms add / build / install =="
dkms add -m "$NAME" -v "$VER"
dkms build -m "$NAME" -v "$VER" -k "$KVER"
dkms install -m "$NAME" -v "$VER" -k "$KVER" --force

# --- 6) refresh module deps ------------------------------------------------
echo "== [6/6] depmod =="
depmod -a

echo ""
echo "===== DONE ====="
dkms status -m "$NAME" -v "$VER"
modinfo snd_hda_codec_cs8409 | grep -E 'filename|srcversion'
echo ""
echo "Reboot to load the DKMS module:  sudo reboot"
echo "After reboot, see README.md 'Verify' section."
