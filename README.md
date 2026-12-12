# CS8409 audio fix for Intel Macs on Linux 6.17+ / Ubuntu HWE 7.0

Working, DKMS-managed sound driver for **MacBookPro14,2 (2017 15")** and similar
2016–2019 Intel Macs with the **Cirrus Logic CS8409** HDA bridge, on modern kernels
where the mainline community driver otherwise crashes during probe.

If your `journalctl -k` shows `UBSAN: array-index-out-of-bounds` from
`snd_hda_codec_generic`, `/proc/asound/cards` says `no soundcards`, and PipeWire
falls back to **Dummy Output** — this is for you.

> This is a **one-line ABI fix** on top of an existing community driver, packaged
> for DKMS. See [the root-cause writeup](docs/ROOT_CAUSE.md) for the full story.

## TL;DR

The out-of-tree CS8409 driver ships its own copy of `hda_local.h`. On Linux 7.0
the in-tree `struct hda_multi_out` gained a trailing pointer
(`share_spdif_kctl`); the driver's copy didn't. Every field after it — including
`autocfg` — was compiled at an offset **8 bytes too low**, while the kernel
functions that read those fields (`snd_hda_gen_parse_auto_config`) use the
kernel's offsets. The result: out-of-bounds array access, probe failure, no sound.

Adding back that one pointer realigns the struct and fixes it.

## Status / tested environment

| Item | Value |
|---|---|
| Machine | MacBookPro14,2 (2017 15", Touch Bar) |
| OS | Ubuntu 24.04 |
| Kernel | `7.0.0-44-generic` (HWE) |
| Codec | CS8409 + CS42L83 external amp, Apple path |
| Base driver | [`daviddoll/kernel-6.17-hda-compat`](https://github.com/daviddoll/snd-hda-codec-cs8409) @ `14e00de` |
| Result | Real ALSA sink, audible output, no UBSAN, mic capture works |

The same one-line fix should help any kernel where `struct hda_multi_out` carries
`share_spdif_kctl` (Linux 6.13+); it is a no-op on older kernels that lack it.

## Install

Run in a real terminal with root. This clones the compatible upstream branch,
applies [the patch](patches/0001-fix-hda-multi-out-abi-linux-7.0.patch), and
registers the result with DKMS so it survives kernel upgrades.

```bash
git clone https://github.com/<YOUR-USER>/cs8409-mbp-audio-fix.git
cd cs8409-mbp-audio-fix
sudo ./install.sh
sudo reboot
```

Verify after reboot:

```bash
dkms status | grep -i cs8409                        # ...: installed
modinfo snd_hda_codec_cs8409 | grep filename        # .../updates/dkms/...ko
cat /sys/module/snd_hda_codec_cs8409/srcversion     # see note below
cat /proc/asound/cards                              # HDA Intel PCH
wpctl status                                        # real sink, not Dummy Output
journalctl -k -b | grep -i UBSAN                    # empty
```

`srcversion` is a build-derived checksum. On the tested machine it was
`8A24EE797660742EFE6F8A3`; your value may differ with a different compiler —
what matters is that the loaded value matches `modinfo srcversion` from disk.

Then play a tone with the volume **at 30% first** (the external amp can be loud):

```bash
wpctl set-volume @DEFAULT_AUDIO_SINK@ 30%
python3 gen_test_tone.py --play        # or: pw-play test-tone.wav
```

## Manual install (if you prefer)

```bash
sudo apt install -y build-essential dkms linux-headers-$(uname -r) git patch

git clone -b kernel-6.17-hda-compat \
    https://github.com/daviddoll/snd-hda-codec-cs8409.git
cd snd-hda-codec-cs8409
git apply /path/to/cs8409-mbp-audio-fix/patches/0001-fix-hda-multi-out-abi-linux-7.0.patch

sudo cp dkms.conf .
sudo cp -r . /usr/src/snd-hda-codec-cs8409-1.0
sudo dkms add    -m snd-hda-codec-cs8409 -v 1.0
sudo dkms build  -m snd-hda-codec-cs8409 -v 1.0 -k $(uname -r)
sudo dkms install -m snd-hda-codec-cs8409 -v 1.0 -k $(uname -r)
sudo depmod -a
sudo reboot
```

Note: build with the tree's own `Makefile` (never bare
`make -C /lib/modules/.../build M=$(pwd) modules`) — it sets required defines
such as `APPLE_CODECS` via `KBUILD_EXTRA_CFLAGS`.

## Uninstall / roll back

```bash
sudo ./uninstall.sh
sudo reboot
```

This removes the DKMS module so the kernel's in-tree driver takes over again.

## Why not just use `davidjo/snd_hda_macbookpro`?

That project is the usual recommendation for Intel Mac audio, but its installer
needs `linux-source-<ver>.tar.bz2`, which Ubuntu does not ship for HWE kernels —
and on HWE 7.0 its module crashes during probe for the ABI reason above. Switching
to the GA 6.8 kernel avoids the crash but means running an older kernel. This repo
keeps you on HWE 7.0 with a one-line fix. See
[the writeup](docs/ROOT_CAUSE.md#other-routes-investigated) for the alternatives
that were tried and why they failed.

## Known limitations

- Sound quality is not identical to macOS (CoreAudio DSP filters are not reproduced).
- Raw ALSA devices such as `hw:0,0` have no volume control and can be very loud — use PipeWire.
- After deep sleep (S3) the CS8409 can lose power and go silent again until reboot.

## Credits & license

This repo contains **only a patch and packaging scripts**. The actual codec driver
is not copied here; it comes from:

- [egorenar/snd-hda-codec-cs8409](https://github.com/egorenar/snd-hda-codec-cs8409) — original out-of-tree driver
- [daviddoll/snd-hda-codec-cs8409](https://github.com/daviddoll/snd-hda-codec-cs8409) `kernel-6.17-hda-compat` — Linux 6.17+ HDA API port (base of this fix)
- Cirrus Logic and Takashi Iwai / the ALSA project — underlying HDA codec code

All driver code is **GPL-2.0-or-later** (see SPDX headers in the upstream files).
This patch and the scripts in this repo are released under the same license.
Copyright notices in the upstream sources remain intact.
