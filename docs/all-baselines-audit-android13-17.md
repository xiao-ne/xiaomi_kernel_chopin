# Android 13-17 全基线复查报告

- 复查日期：2026-12-04
- 设备：chopin / MT6891Z
- 范围：仓库全部分支基线、关键 boot.img 基线、MimoDesktop 对话涉及的 C02/OF-C02 基线，以及当前统一候选
- 结论：当前只有 `codex/android13-17-unified` 完成了本轮修复和实际编译；其余基线保留原状态，不能直接视为统一可交付版本。

## 分支基线矩阵

| 分支 | 内核 | KSU 提供方式 | panic | EROFS | BTF | 构建/打包状态 | 结论 |
| --- | --- | --- | --- | --- | --- | --- | --- |
| `4.14.186-A13` | 4.14.186 | `drivers/kernelsu` 指向仓库外 `../KernelSU/kernel` 的符号链接 | panic 关闭，timeout=1 | 有驱动 | 无 | `$HOME` 路径、无 cmdline/stock 适配 | FAIL：干净克隆缺 KSU |
| `backport-4.14.328-A13` | 4.14.328 | 配置 `CONFIG_KSU=y`，但没有 `drivers/kernelsu` 树 | panic=y，timeout=1 | 没有 `fs/erofs` 和 EROFS 配置 | 无 | `$HOME` 路径，仍无条件注入 erofs fstab | FAIL：KSU 缺失且 erofs 注入必然失败 |
| `backport-4.14.336-A15-etc` | 4.14.336 | 子模块 `27c191da` | panic=y，timeout=1 | 有 | 无 | stock 适配但无 base 检测/非交互；AVB 目录和 fstab 合并有缺陷 | FAIL：需修复后才能用 |
| `backport-4.14.336-A16` | 4.14.336 | 子模块 `27c191da` | panic=y，timeout=1 | 有 | 无 | 与 A15 文件内容完全相同 | FAIL：没有独立 A16 基线 |
| `backport-4.14.336-A17` | 4.14.336 | 子模块 `625159a` | panic=y，timeout=1 | 有 | 有 | 路径、base 检测、非交互已修；无 EROFS 开关；AVB 目录、fstab 合并、cmdline normal 仍有缺陷 | FAIL：需修复后才能作为统一基线 |
| `fix/su-any-path` | 4.14.336 | 子模块 `2bfd698` | panic=y，timeout=1 | 有 | 无 | 旧 A13 风格构建，`$HOME` 路径；补了 KSU 和 ramdisk 重压 | PARTIAL：可作 A13 修复起点，不是全版本基线 |
| `codex/android13-17-unified` | 4.14.336 | 子模块 `625159a`，固定引擎 33305 | panic 关闭，timeout=0 | 有，默认 universal | 有，失败硬中止 | 路径、stock 适配、非交互、AVB 目录、fstab、normal cmdline、erofs→ext4 回退已修 | PASS（构建/镜像级），KSU33305 与 C02 的 33355 不同 |

## 关键镜像矩阵

| 镜像 | cmdline | ramdisk | KernelSU | 判断 |
| --- | --- | --- | --- | --- |
| `boot-@Xiaonai-@小阮sensei_V02-20261011_221427.img` | `buildvariant=user`，无 selinux/normal | gzip | 未检出字符串 | A13 已知可用基线，但不是 A14 DSU 修复版 |
| `boot-@Xiaonai-@小阮sensei_B01.img` | `buildvariant=user`，无 selinux/normal | gzip | 未检出字符串 | 旧基线，不建议用于 A14/A17 |
| `boot-@Xiaonai-@小阮sensei_C02.img`（20:21:40） | `selinux=enforcing` + `init_fatal_reboot_target=normal` | gzip | 33355 | MimoDesktop 对话推荐的 A17 四项基线 |
| `boot-@Xiaonai-@小阮sensei_C02-A17-20261127_170724.img` | 同上 | gzip | 33355 | 与 20:21 C02 同一路线，备选 |
| `OF-C02-gzip.img` | `init_fatal_reboot_target=bootloader` + `buildvariant=eng` | gzip | 33355 | A14 DSU 会落 fastboot；必须先改 normal |
| `OF-C02-kernel.img` | `bootloader` + `eng` | lz4_legacy | 33355 | 同上，且 ramdisk 为 lz4 |
| `boot-KsKsu342b-20261127_135642.img` | `selinux=enforcing` + `normal` | gzip | 33355 | A17 侧另一个可用基线 |
| `A13A17Unified` 旧 133359 | 只有 `selinux=enforcing` | gzip | 33305 | 缺少 normal，已作废 |
| `A13A17Unified` 141524 ext4/erofs | `selinux=enforcing` + `normal` | gzip | 33305 | 文件系统分包，已被 universal 取代 |
| `A13A17Unified` universal 145022 | `selinux=enforcing` + `normal` | gzip | 33305 | 单一 universal 包：erofs 优先，ext4 回退 |

> F 盘测试目录里可能仍保留旧的 `133359`、`141524` 文件；它们已被 `145022 universal` 取代。请只刷 `boot-universal-A13A17Unified-normal-20261204_145022.img`。

## P0 问题

### P0-1 A13 backport 没有 EROFS，却仍注入 erofs fstab

`backport-4.14.328-A13` 的 `fs/erofs` 树为空，配置也没有 EROFS，但 `build.sh` 仍调用 `add_erofs_to_fstab`。这不是启动参数问题，而是内核根本不具备挂载 erofs 的能力。任何用该分支打出的 erofs 包都会在 first stage 失败。

处理：不要把该分支当 A15+ 文件系统基线；A13 优先使用 `fix/su-any-path` 或合并其 EROFS/KSU 修复。

### P0-2 A13 KSU 不能从干净仓库构建

- `4.14.186-A13`：`drivers/kernelsu` 是 `../KernelSU/kernel` 符号链接，仓库内没有目标。
- `backport-4.14.328-A13`：`CONFIG_KSU=y`，但完全没有 `drivers/kernelsu` gitlink。
- `fix/su-any-path`：增加了 `2bfd698` 子模块，是目前最接近可用的 A13 KSU 基线，但仍保留旧路径和旧 panic 配置。

### P0-3 A15/A16/A17 基线的 cmdline 缺少 normal

仓库原 A15/A16/A17 的 `patch_boot_cmdline.py` 调用只补 `androidboot.selinux=enforcing`，没有补 `androidboot.init_fatal_reboot_target=normal`。MimoDesktop 的 OF-C02 镜像验证了这个问题：

```text
androidboot.init_fatal_reboot_target=bootloader
buildvariant=eng
```

在 A14 DSU 中，init 崩溃会进入 fastboot，而不是 normal。C02 20:21 镜像和 `KsKsu342b` 则都带有 normal，说明修复方向正确。

## P1 问题

### P1-1 A17 BTF 失败不是构建期间硬失败

原 A17 的 `scripts/link-vmlinux.sh` 在 pahole 缺失或失败时只打印 warning，随后继续构建；CI 和本地 `setup_once()` 也没有安装 pahole。这样可能产出没有 BTF 的 A17 内核。当前统一候选已经改为硬失败并检查 `.BTF` 节。

### P1-2 A15/A16/A17 的 AVB 目录条目和 fstab 合并

原实现只把 `first_stage_ramdisk/avb` 下的文件追加到 cpio 名字列表，没有追加目录条目；内核 initramfs 不会自动创建父目录。原 fstab 合并也把第 5 字段的选项误写进第 4 字段，可能生成重复选项或漏掉 avb_keys。当前统一候选已修并做解包验证。

### P1-3 A13/A15/A16/fix 的 `$HOME` 路径

这些基线的 `KERNEL_DIR="$HOME/xiaomi_kernel_chopin"` 在当前 WSL（`$HOME=/root`，仓库在 `/home/xiaomi_kernel_chopin`）会直接找不到源码。A17 和当前统一候选已改为从脚本目录定位。

### P1-4 A15/A16 是重复基线

`git diff --stat origin/backport-4.14.336-A15-etc origin/backport-4.14.336-A16` 为空。A16 没有独立文件差异，也没有独立验证证据；不应把 A16 当作独立通过项。

## P2 问题

- 原 A15/A16/A17 的 `CONFIG_PANIC_ON_OOPS=y`、`CONFIG_PANIC_TIMEOUT=1` 与诊断文档声称的关闭/0 不一致。
- 原 A13/A15/A16/fix 的 EROFS 注入没有 `ENABLE_EROFS_FSTAB` 开关，默认行为不可控。
- 原 A17 会无条件重压 ramdisk，当前候选已恢复“仅在 fstab/AVB 变更时重压”。
- KernelSU 版本分裂：Mimo C02 是 33355，统一候选是 33305；管理器不能混用。
- Himax `hxchipset/Kconfig` 的 choice 组仍有一个非阻塞 warning；当前 chopin 配置未启用 Himax。

## 当前统一候选结论

当前候选已完成：

- Clang 14.0.6 + pahole 1.25 编译
- `4.14.336-A13A17Unified`
- 一个 universal boot 变体
- cmdline 包含 `androidboot.selinux=enforcing` 和 `androidboot.init_fatal_reboot_target=normal`
- erofs 行优先且全部带 `nofail`，同挂载点 ext4 行作为回退；AOSP 13 `mount_with_alternatives` 会按连续 fstab 条目逐个尝试
- BTF `.BTF` 节、AVB q/r/s 公钥、universal fstab 均已解包验证

当前候选与 Mimo C02 的差异只剩 KernelSU 版本：C02 是 33355，候选是 33305。若要严格复现 Mimo 基线，使用 C02 镜像；若要使用本轮统一构建，使用 `boot-universal-A13A17Unified-normal-20261204_145022.img`。

## 最终建议

1. A13 不要直接使用 base/backport；以 `fix/su-any-path` 为起点，再合并路径、panic、正常 cmdline 和 BTF 之外的构建修复。
2. A15/A16 不要在当前状态单独发布；直接把 A17/统一候选的修复回移，否则会重复 AVB、fstab、cmdline 问题。
3. A17 若要求 KSU33355，使用 C02 20:21 基线；若接受 KSU33305，使用本轮 `A13A17Unified universal`。
4. OF-C02 镜像不要直接做 A14 DSU 测试；必须先 patch `bootloader` 为 `normal`。
5. 真机刷入前核对四元组：内核线、KSU 版本、ramdisk 格式、cmdline normal/buildvariant。

