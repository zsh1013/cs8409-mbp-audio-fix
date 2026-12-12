# Root cause: an 8-byte ABI shift that made CS8409 probe crash

## Symptom

On Ubuntu 24.04 with `linux-hwe-7.0` (`7.0.0-44-generic`), a MacBookPro14,2
had no sound. Software layers all looked healthy:

- `pw-play` exited 0; PipeWire sink unmuted.
- ALSA PCM stream active, DACs converting.
- Output pins correctly tagged `OUT` (speaker 0x24/0x25, headphone 0x2c).

But `/proc/asound/cards` said `no soundcards` and PipeWire fell back to
**Dummy Output**. Kernel log:

```
UBSAN: array-index-out-of-bounds
  sound/hda/codecs/generic.c:3294  (create_input_ctls)
  sound/hda/common/auto_parser.c:579,582,583,588,589
  -> cs8409_drv_probe [snd_hda_codec_cs8409]
```

## The misleading first diagnosis

The obvious story for Intel Macs is "the external amp isn't powered on" —
CS8409 is only an HDA bridge; the speakers are driven by an external I2C amp
(MAX98706 / SSM3515 class) that needs an init sequence from macOS. The stock
`snd_hda_codec_cs8409` does not run that sequence. So I first tried the community
drivers that do: `davidjo/snd_hda_macbookpro`, then `egorenar/snd-hda-codec-cs8409`,
then `daviddoll/kernel-6.17-hda-compat`.

They all hit the **same UBSAN crash**, which pointed somewhere else entirely.

Along the way, a plausible but **wrong** theory was: "Ubuntu HWE 7.0 is heavily
backported, so its struct layout differs from mainline — the out-of-tree module
fills structs with the mainline layout and the kernel reads them with the HWE
layout." The community driver even warns about HWE kernels. This sounded right,
and justified switching to GA 6.8.

## Why BTF disproved it

`bpftool btf dump file /sys/kernel/btf/<module> format raw` gives the *actual*
compiled type layout of a loaded module. Comparing the community module against
the kernel's own `snd_hda_codec_generic`:

| Struct | module | kernel | verdict |
|---|---|---|---|
| `auto_pin_cfg` | size 368, vlen 15 | size 368, vlen 15 | identical |
| `auto_pin_cfg_item` | size 16, vlen 6 | size 16, vlen 6 | identical |
| `hda_gen_spec` | size 6008, vlen 119 | size 6008, vlen 119 | identical |
| `inputs[]` | 18 entries | 18 entries | identical |

So the layouts were **not** different, and "index 18 out of range for
`auto_pin_cfg_item[18]`" could not be explained by a size mismatch — both sides
had 18 entries. The ABI theory, at least in that form, was dead.

**Lesson:** comparing struct *total sizes* is not enough. Equal sizes can hide
per-field offset differences. Compare offsets field by field.

## Narrowing it with a diagnostic module

The crash was inside `snd_hda_gen_parse_auto_config()`, so I added temporary
`printk`s around the call and rebuilt. The boot log:

```
WB-DIAG enter gen_parse: num_inputs=2
WB-DIAG input[0] pin=0x44 type=0
WB-DIAG input[1] pin=0x3c type=0
```

Crucially there was **neither `gen_parse OK` nor `FAILED`** — execution never
returned from the kernel function. And `num_inputs=2` was perfectly normal
(Internal Mic 0x44, Mic 0x3c), ruling out the "too many inputs" hypothesis.

## The decisive evidence: disassembly vs BTF offsets

Here is the key subtlety. The driver builds `struct cs8409_spec` itself, but
`snd_hda_gen_parse_auto_config()` is **not compiled into the module** — it is an
undefined symbol resolved at load time from `snd_hda_codec_generic.ko`. For the
two to agree, they must use *the same offsets* for every shared field.

Disassembling the compiled module's call site showed:

```
lea 0x858(%r14), %r13     ; address of autocfg passed to parse_auto_config
```

Kernel BTF said `autocfg` sits at `bits_offset = 17152`, i.e. byte `2144 = 0x860`.

**An 8-byte shift.** Same for `num_inputs`: module `0x88c`, kernel `0x894`.

## Where the 8 bytes came from

The module carries its own `hda_local.h`, because ALSA's internal HDA headers
are not exported to out-of-tree modules. Its `struct hda_multi_out` was:

```c
struct hda_multi_out {
        ...
        unsigned int spdif_rates;
        unsigned int spdif_maxbps;
        u64 spdif_formats;
};                                    /* 96 bytes, 17 fields */
```

Linux 7.0's in-tree version has one more trailing member:

```c
        struct snd_kcontrol *share_spdif_kctl;   /* +8 bytes -> 104 bytes */
```

`multiout` is a field near the front of `struct hda_gen_spec`, and `autocfg`
comes after it. Missing those 8 bytes shifted **every later field 8 bytes low**
in the module's compiled code. The kernel's generic code then read `autocfg`,
`inputs[]` and `input_labels[]` from the wrong memory, walked bogus indices, and
UBSAN fired — probe never completed.

This also explains why the earlier whole-struct BTF comparison looked fine:
the *total* `hda_gen_spec` size was 6008 on both sides, because the module
compensated with other differences elsewhere. Same total size, wrong internal
offsets.

## The fix

One line in `hda_local.h`:

```diff
         u64 spdif_formats;
+        struct snd_kcontrol *share_spdif_kctl; /* 7.0 kernel ABI */
 };
```

After rebuilding, disassembly showed `lea 0x860(%r14)` and `num_inputs` at
`0x894(%r14)` — matching kernel BTF exactly. Result:

```
WB-DIAG gen_parse OK
(no UBSAN)
/proc/asound/cards: 0 [PCH]: HDA-Intel - HDA Intel PCH
codec: Cirrus Logic CS8409/CS42L83
srcversion: 8A24EE797660742EFE6F8A3   (build-derived; yours may differ)
wpctl: real sink "Built-in Audio Analog Stereo"
```

Test tone audible; microphone capture (`CS8409/CS42L83 Analog:capture_FL/FR`)
also working. The diagnostic `printk`s were then removed and the clean module
packaged with DKMS.

## Reproducing the offset check

```bash
# Offsets the module was compiled with:
objdump -dr snd-hda-codec-cs8409.o | grep -B6 'snd_hda_gen_parse_auto_config'

# Offsets the running kernel expects:
bpftool btf dump file /sys/kernel/btf/snd_hda_codec_generic format raw \
  | awk "/STRUCT 'hda_gen_spec'/{p=1} p{print} p&&/^\$/{exit}" \
  | grep -E "autocfg|num_inputs"
# autocfg bits_offset / 8 should equal the lea displacement.
```

## Other routes investigated

| Route | Outcome | Reason |
|---|---|---|
| `davidjo` + manually supplied 7.0 `sound/hda` source | DKMS built, probe crashed | Same ABI shift |
| Switch to GA 6.8 kernel | Would work | 6.8 `hda_multi_out` matches the driver copy; but requires older kernel |
| `egorenar` master | Build failure | 6.13+ HDA API: `hda_codec_ops.free`, `codec->patch_ops`, `HDA_CODEC_ENTRY` removed |
| `daviddoll/kernel-6.17-hda-compat` | Built, probe crashed (before fix) | Same ABI shift; after the one-line fix: works on 7.0 |

Note on the common advice that "the Ubuntu HWE kernel's layout differs from
mainline": that is not what happened here. The mismatch was against the
driver's **stale header copy**, and it exists on any kernel carrying
`share_spdif_kctl`, mainline included. The fix is source-level and portable.

## Takeaways

1. For an out-of-tree module calling in-tree functions, matching struct *sizes*
   is not enough — match every field **offset**.
2. BTF (`bpftool btf dump file /sys/kernel/btf/<mod> format raw`) is the fastest
   way to see the ground truth of a loaded module's types.
3. `objdump -dr` on the call site reveals the offsets the module actually used.
4. A UBSAN report in *kernel* code can still be caused by *your* module writing
   or passing misaligned data — read the trace, then find the boundary.
5. Sparse clones (`git clone --filter=blob:none --no-checkout --sparse`) make it
   cheap to fetch just the kernel headers you need for this kind of comparison.
