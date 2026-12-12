#!/bin/bash
# Roll back: remove the DKMS driver and let the kernel's built-in
# snd_hda_codec_cs8409 take over again.
# Usage: sudo ./uninstall.sh && sudo reboot
set -e

NAME="snd-hda-codec-cs8409"
VER="1.0"
KVER="$(uname -r)"

if [ "$(id -u)" -ne 0 ]; then
    echo "ERROR: run as root (sudo ./uninstall.sh)" >&2
    exit 1
fi

echo "Removing DKMS module..."
dkms remove "$NAME/$VER" --all || true
rm -rf "/usr/src/$NAME-$VER"
rm -f "/lib/modules/$KVER/updates/snd-hda-codec-cs8409.ko" \
      "/lib/modules/$KVER/updates/snd-hda-codec-cs8409.ko.bak-abi"
depmod -a

echo ""
echo "===== DONE ====="
echo "Kernel's built-in CS8409 driver will be used again after reboot."
echo "Reboot now:  sudo reboot"
