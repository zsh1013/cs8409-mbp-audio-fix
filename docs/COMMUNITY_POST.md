# 8 个字节引发的血案：我在 Ubuntu 7.0 内核上修好了 MacBook Pro 的声卡

> 一台 2017 款 MacBookPro14,2，Ubuntu 24.04 + HWE 7.0 内核，没声音。
> 从"外置功放没初始化"一路查到"结构体偏移错了 8 字节"，最后一行代码解决。
> 记录一下思路，因为这套排查方法比结论本身更值钱。

## 现象：软件层全是绿的，就是没声音

先是常规检查。PipeWire 在跑，sink 没静音，`pw-play` 退出码 0；ALSA PCM 流是激活的，DAC 在转换；输出引脚也都被正确识别成 OUT（喇叭 0x24/0x25，耳机 0x2c）。看起来一切正常。

但是：

```bash
$ cat /proc/asound/cards
no soundcards found...
```

PipeWire 老实退回 **Dummy Output**。内核日志里翻来覆去都是这个：

```
UBSAN: array-index-out-of-bounds
  sound/hda/codecs/generic.c:3294
  sound/hda/common/auto_parser.c:579, 582, 583, 588, 589
  -> cs8409_drv_probe [snd_hda_codec_cs8409]
```

这台机器的声卡是 Cirrus Logic CS8409——它只是个 HDA 桥接芯片，本身不放大，喇叭靠外置 I2C 功放驱动，需要驱动在 probe 时写一大串初始化序列。而 Linux 自带的 `snd_hda_codec_cs8409` 偏偏不做这件事。所以第一反应很自然：**外置功放没上电**。

## 弯路一：换驱动，三个都崩在同一个地方

社区里做这件事的有几个项目，我依次试了：

1. **davidjo/snd_hda_macbookpro** —— 最常被推荐那个。它的安装脚本要 `linux-source-7.0.0.tar.bz2`，但 Ubuntu 对 HWE 内核根本不提供这个源码包（apt 里只有 6.8 的）。手动拿主线 v7.0 的 `sound/hda` 打包骗过脚本，DKMS 编译过了，重启……崩。
2. **egorenar/snd-hda-codec-cs8409** —— master 分支在 7.0 上直接编译失败。6.13 起 HDA 驱动 API 大改：`codec->patch_ops` 没了、`.free` 回调没了、`HDA_CODEC_ENTRY` 也废了。
3. **daviddoll/kernel-6.17-hda-compat** —— 正好做了上面这些 API 移植，7.0 上干净编译。Apple 路径也正确触发了（`trying APPLE`），结果……还是同一个 UBSAN。

三个不同的驱动，同一个崩溃点。这就很说明问题了：大概率不是"某个驱动没初始化功放"，而是有个更底层的共性问题。

## 弯路二：一个听起来很合理的错误结论

当时最像样的解释是：Ubuntu 的 HWE 内核带大量 backport，结构体布局和主线不一样；社区模块按主线布局填，内核模块按 HWE 布局读，于是错位。社区驱动自己的注释里也警告过 HWE 内核。

于是我甚至准备好了切回 GA 6.8 内核的完整方案。但在动手换内核之前，我想先验证一下这个假设。

## 转折：BTF 把假设打了脸

Linux 内核把已加载模块的真实类型信息导出在 `/sys/kernel/btf/` 里。`bpftool` 可以直接把它 dump 出来。我把社区模块和内核自带的 `snd_hda_codec_generic` 逐个结构体对比：

| 结构体 | 模块 | 内核 | 结论 |
|---|---|---|---|
| `auto_pin_cfg` | 368 字节 / 15 字段 | 368 字节 / 15 字段 | 一样 |
| `auto_pin_cfg_item` | 16 字节 / 6 字段 | 16 字节 / 6 字段 | 一样 |
| `hda_gen_spec` | 6008 字节 / 119 字段 | 6008 字节 / 119 字段 | 一样 |
| `inputs[]` | 18 项 | 18 项 | 一样 |

全都一样。"HWE 布局不同"这个理论当场破产——而且 UBSAN 报的 `index 18 out of range for ... [18]` 就更矛盾了，两边都是 18 项，越的哪门子界？

> **教训一**：对比结构体，**总大小相等不等于字段偏移相等**。我一开始就是只看大小，得出了错误结论。

## 一把缩小范围：让内核自己说话

UBSAN 报在 `snd_hda_gen_parse_auto_config()` 里面。我在调用前后加了临时 `printk`，重新编译装上去，重启看日志：

```
WB-DIAG enter gen_parse: num_inputs=2
WB-DIAG input[0] pin=0x44 type=0
WB-DIAG input[1] pin=0x3c type=0
```

关键细节：**既没有 `gen_parse OK`，也没有 `FAILED`**。也就是说执行流进去之后根本没回来。同时 `num_inputs=2` 完全正常（内部麦克风 0x44 + 麦克风 0x3c），"输入太多导致越界"的猜测也排除了。

## 真相：反汇编 + BTF 偏移对不上，差 8 字节

这里有个容易忽略的点：驱动自己构造 `struct cs8409_spec`，但 `snd_hda_gen_parse_auto_config()` **并不在这个模块里**——它是个未定义符号，加载时从 `snd_hda_codec_generic.ko` 解析。两边要能正确协作，前提是**对每个共享字段使用相同的偏移**。

反汇编编译产物里调用点的偏移：

```
lea 0x858(%r14), %r13     ; 传给 parse_auto_config 的 autocfg 地址
```

内核 BTF 里 `autocfg` 的偏移是 `bits_offset = 17152`，换算成字节是 `2144 = 0x860`。

**差了 8 个字节。** `num_inputs` 也一样：模块 `0x88c`，内核 `0x894`。

## 8 字节从哪来

out-of-tree 模块用不了内核内部的 HDA 头文件，所以这个驱动自带了一份 `hda_local.h`。它里面的 `struct hda_multi_out` 是 96 字节、17 个字段。而 7.0 内核里的版本末尾多了一个指针：

```c
struct snd_kcontrol *share_spdif_kctl;   /* 8 字节 */
```

`multiout` 在 `hda_gen_spec` 里位置靠前，`autocfg` 在它后面。少了这 8 字节，模块编译出来的**后面所有字段全部前移 8 字节**。内核的 generic 代码按自己的偏移去读 `autocfg`、`inputs[]`、`input_labels[]`，读到的是错位内存，索引乱飞，UBSAN 报警，probe 卡死。

这也解释了为什么前面整体 BTF 对比看着都正常：`hda_gen_spec` 两边总大小都是 6008，模块在别处"补"回来了。大小一样，中间字段错位。

## 修复：一行代码

```diff
         u64 spdif_formats;
+        struct snd_kcontrol *share_spdif_kctl;
 };
```

重新编译，反汇编确认 `lea 0x860(%r14)`、`num_inputs` 在 `0x894(%r14)`——和内核 BTF 完全一致。重启后：

```
WB-DIAG gen_parse OK
（无 UBSAN）
/proc/asound/cards: 0 [PCH]: HDA-Intel - HDA Intel PCH
codec: Cirrus Logic CS8409/CS42L83
wpctl: 真实 sink "Built-in Audio Analog Stereo"
```

播放测试音，**听到了**。麦克风采集也正常。最后把调试 `printk` 删掉重编译，用 DKMS 管理，内核升级自动重建。

## 可复用的排查方法

1. out-of-tree 模块调用内核函数时，**光对齐结构体大小不够，必须逐字段对齐偏移**。
2. `bpftool btf dump file /sys/kernel/btf/<模块> format raw` 看已加载模块的真实类型，这是最快的事实来源。
3. `objdump -dr xxx.o` 看调用点，能拿到模块**实际编译进去**的偏移，和 BTF 一比就知道差多少。
4. UBSAN 报在内核代码里，也可能是**你的模块**传了错位的数据进去——别只看堆栈顶，找到两边交界的地方。
5. 诊断模块只加 `printk`、不改逻辑，一次重启就能拿到关键数据，比反复猜快得多。

## 关于"Ubuntu HWE 布局特殊"

网上常见说法是 HWE 内核和主线布局不同。这次实测不是这么回事：真正不匹配的是驱动那份**过时的头文件副本**，而且在任何带 `share_spdif_kctl` 的内核上都会出问题，主线也一样。所以这是源码级问题，修复是可移植的，不需要为了声卡去换旧内核。

## 代码

打包成了 DKMS 仓库，含一行补丁、一键安装/卸载脚本、根因分析文档和许可说明：

`cs8409-mbp-audio-fix`（https://github.com/zsh1013/cs8409-mbp-audio-fix）

底层驱动来自 [egorenar](https://github.com/egorenar/snd-hda-codec-cs8409) 和 [daviddoll](https://github.com/daviddoll/snd-hda-codec-cs8409) 的 6.17+ 适配分支，GPL-2.0-or-later。

---

**适合发布的平台**：知乎、少数派、V2EX、Ubuntu 中文论坛、掘金。技术向社区（V2EX/论坛）可以直接发；知乎/少数派建议把"弯路"部分再口语化一点，标题可考虑《为了 8 个字节，我把内核模块反汇编了》。
