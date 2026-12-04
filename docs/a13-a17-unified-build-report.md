# Android 13-17 统一内核构建与刷机说明

- 日期：2026-12-04
- 分支：`codex/android13-17-unified`
- 基线：`backport-4.14.336-A17`（24aaf0cf8）
- 内核版本串：`4.14.336-A13A17Unified`
- 工具链：Clang 14.0.6、pahole 1.25、AArch64/ARM32 GCC 13.3
- KernelSU-Next：`v3.4.0-legacy`，引擎 `33305`

## 最终镜像

当前最终产物是一个 universal boot，基于原生 A13 user `boot/boot.img`。它先尝试 erofs，失败后由 fs_mgr 继续尝试同一挂载点的 ext4 条目；同时已补 AVB 公钥、`androidboot.selinux=enforcing`、`androidboot.init_fatal_reboot_target=normal`，并保留原 ramdisk 顺序。

| 变体 | 用途 | 路径 | SHA-256 |
| --- | --- | --- | --- |
| universal | A13 ext4、A15/A16/A17 erofs，以及混合 fstab 场景 | `release/boot-universal-A13A17Unified-normal-20261204_145022.img` | `e474f346d4786f683065240dec567f299aaf5680dcd4236e588951712292d694` |

镜像位于：

```text
\\wsl.localhost\Ubuntu-24.04\home\xiaomi_kernel_chopin\release
```

同时复制到：

```text
F:\刷机\boot\测试
```

## 刷入

先确认当前槽位：

```powershell
adb devices
adb reboot bootloader
fastboot getvar current-slot
```

当前测试机文档记录为 `a` 槽。只使用 fastboot 写 boot 分区，不要用 `dd`。

### A13-A17 通用

```powershell
fastboot flash boot_a "F:\刷机\boot\测试\boot-universal-A13A17Unified-normal-20261204_145022.img"
fastboot reboot
```

如果 `current-slot` 是 `b`，把 `boot_a` 改成 `boot_b`。

需要只保留 ext4 做诊断时，可用 `ENABLE_EROFS_FSTAB=0` 单独打 ext4 变体；正式 A13-A17 测试优先刷 universal。

## 开机后验证

```sh
uname -a
cat /proc/cmdline
getenforce
ls -l /sys/kernel/btf/vmlinux
mount | grep -E 'erofs|ext4'
su -c id
```

期望：

- `uname -a` 包含 `4.14.336-A13A17Unified`
- `/proc/cmdline` 包含 `androidboot.selinux=enforcing` 和 `androidboot.init_fatal_reboot_target=normal`
- `/sys/kernel/btf/vmlinux` 存在
- universal 包的 erofs 行在 ext4 行之前，且带 `nofail`；erofs 不存在时由 fs_mgr 尝试同一挂载点的 ext4 行
- `/avb/q-gsi.avbpubkey`、`r-gsi.avbpubkey`、`s-gsi.avbpubkey` 存在
- KernelSU 管理器使用 `v3.4.0 (33294)`；不要用高于内核引擎 `33305` 的 `v3.4.2 (33355)`

## 与 Mimo C02 基线的关系

MimoDesktop 对话推荐的 C02 20:21 镜像也是 stock gzip ramdisk + `normal` cmdline，但它的 KernelSU 是 `33355`；本构建的 KernelSU 是 `33305`。两套镜像不能交叉使用管理器：

- C02 / OF-C02 / C02-A17 基线：KSU 33355
- 本统一候选：KSU 33305，管理器建议 v3.4.0 (33294)

如果目标是复现 Mimo 的四项基线，直接使用 `F:\刷机\boot\测试\boot-@Xiaonai-@小阮sensei_C02.img`；本报告的 universal 镜像则是 A13A17Unified 的独立构建。

## 回滚

若刷入后无法进入系统，回到 fastboot 刷已知可用包：

```powershell
fastboot flash boot_a "F:\刷机\boot\测试\boot-@Xiaonai-@小阮sensei_V02-20261011_221427.img"
fastboot reboot
```

也可以使用原厂 A13 boot：

```text
F:\刷机\ROM包\RedmiNote10Pro\HyperOS1\[第3.1版]chopin_images_HyperOS1.0.22.0.TKTCNXM_13.0\FlashROM\images\boot.img
```

## 构建命令

仅编译 Image：

```bash
CHOPIN_SKIP_SETUP=1 CHOPIN_NONINTERACTIVE=1 \
CHOPIN_MODE=2 CHOPIN_VERSION=A13A17Unified \
ENABLE_EROFS_FSTAB=0 bash build.sh
```

打包 universal（默认 `ENABLE_EROFS_FSTAB=1`）：

```bash
CHOPIN_SKIP_SETUP=1 CHOPIN_NONINTERACTIVE=1 \
CHOPIN_MODE=3 CHOPIN_VERSION=A13A17Unified \
ENABLE_EROFS_FSTAB=1 bash build.sh
```

仅打 ext4 诊断包时把 `ENABLE_EROFS_FSTAB` 设为 `0`。

## 本次修复

- 构建固定 Clang 14 / pahole 1.25，安装失败或依赖缺失立即中止。
- `CONFIG_PANIC_ON_OOPS` 关闭，`CONFIG_PANIC_TIMEOUT=0`。
- `CONFIG_DEBUG_INFO_BTF=y` 时 BTF 生成失败会中止，构建后检查 `.BTF` 节。
- KernelSU 版本固定为 `33305`，与 `v3.4.0 (33294)` 管理器匹配。
- 默认生成 universal：erofs 行优先，所有 erofs 条目带 `nofail`，同挂载点的 ext4 行作为回退。
- universal 强制补 `androidboot.init_fatal_reboot_target=normal`，避免 A14 DSU init 失败后直接进入 fastboot。
- AVB 公钥补齐目录条目和 q/r/s 三把公钥。
- `panic`、`cmdline`、ramdisk 重压、fstab 字段合并均增加硬失败和产物验证。
- 删除 Himax Kconfig 的字面量 `+` 前缀。

## 已验证

- Image：`out/arch/arm64/boot/Image` 43 MB。
- vmlinux：297 MB，包含 `.BTF` 节（约 6.7 MB BTF 对象）。
- universal boot：header v2，cmdline 含 selinux + normal，erofs 行在 ext4 行之前且全部带 `nofail`，三把 AVB 公钥存在。
- universal boot 已由 magiskboot 重新解包验证，内核版本串和文件内容一致；fs_mgr 会按连续同挂载点条目尝试回退。
- `bash -n`、Python 语法、ShellCheck error 级检查、`git diff --check` 通过。

## 剩余非阻塞项

- Himax 触摸 Kconfig 仍有一个 choice 组警告。当前 chopin 配置未启用 Himax，不影响本次启动镜像；后续可单独清理该未使用驱动的 Kconfig。
- A17 DSU 首屏仍可能因 `sys_ptrace`/SurfaceFlinger sepolicy 问题 abort；这是 ROM sepolicy 缺口，不能靠本次内核构建单独解决。出现问题后从 `/sys/fs/pstore/` 取日志。
- 本次完成编译和镜像级验证，未在真机执行刷入测试；最终开机结论需要实机反馈。

