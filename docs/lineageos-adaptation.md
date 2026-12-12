# 给 LineageOS 23.2（chopin 非官方 port）适配内核

日期：2026-12-12
目标：把本仓库的 `4.14.336` 内核（KernelSU-Next、zstd zram、uclamp 等）用到
chopin 的 LineageOS 23.2 非官方移植上。

## 1. 目标 ROM / 内核基线（已核实）

chopin 没有 LineageOS 官方支持（官方 wiki 的 “Redmi Note 10 Pro” 是 `sweet`）。
当前可用的是社区 port。截至 2026-12-12 **没有找到公开发布的 chopin LOS 23.2
成品 ZIP**（seriaTvT 的仓库只有源码/清单，无 Release 资产）；ROM 需要按
`local_manifests/README.md` 自己编（参考机 12 线程 / 46 GB，全树约 330 GB），
或者从 port 的分发渠道拿现成包。

| 项目 | 仓库 / 分支 | 说明 |
|---|---|---|
| 本地清单 | `seriaTvT/local_manifests` @ `lineage-23.2` | chopin + ares 共用，LOS **23.2**（Android 16） |
| 设备树 | `seriaTvT/device_xiaomi_chopin` @ `lineage-23.2` | |
| 公共设备树 | `seriaTvT/device_xiaomi_mt6893-common` @ `lineage-23.2` | boot 布局、AVB、fstab |
| 内核 | `seriaTvT/kernel_mt6893` | 基线 **4.14.357-openela**；清单写的是 `chopin_kvm` 分支，但该分支已归档成 tag `archive/chopin-kvm`，仓库现在只有 `main`（两者 `chopin_defconfig` 相同） |

关键布局（`device_xiaomi_mt6893-common/BoardConfigCommon.mk`）：

- `BOARD_BOOT_HEADER_VERSION := 2`
- `BOARD_INCLUDE_DTB_IN_BOOTIMG := true`（dtb 打进 boot.img）
- **没有 vendor_boot**（`BOARD_USES_RECOVERY_AS_BOOT := true`，recovery 也在 boot）
- `BOARD_KERNEL_IMAGE_NAME := Image.gz`
- cmdline 仅 `bootopt=64S3,32N2,64N2 androidboot.serialconsole=0`
- AVB 用 AOSP test key（`testkey_rsa2048.pem`），`--set_hashtree_disabled_flag`
- vendor 分区文件系统：**erofs**
- `TARGET_KERNEL_CONFIG := chopin_defconfig` → 我们的 defconfig 同名，可直接被
  LOS 构建系统消费

LOS 自己的 `init/fstab.mt6893` 已经带 system/vendor/product 的 erofs 行和
`avb_keys=/avb/{q,r,s}-gsi.avbpubkey`，所以**不能**再套用我们 stock 模式的
fstab/AVB/selinux 修补，否则会重复注入。

## 2. 兼容性结论

已核实的事实：

1. **vendor 仓库里 0 个 `.ko`**（`vendor_xiaomi_mt6893-common` 与
   `vendor_xiaomi_chopin` 全树扫描）。驱动全部内建在 kernel Image 里，替换内核
   不存在 vendor 模块 vermagic 不匹配的问题。
2. LOS 内核的 `chopin_defconfig` 里 `CONFIG_WLAN_DRV_BUILD_IN=y`，WLAN 也是
   内建；我们的树同样内建。注意 `WLAN_DRV_BUILD_IN` **不是 Kconfig 符号**：
   它由 `drivers/misc/mediatek/connectivity/Makefile` 根据 `WLAN_DRV_MODULES`
   导出（默认 `y`，recovery 模块构建时 `n`），写进 defconfig 不会生效。
3. 我们的树已经带 **BPF ringbuf 全套**（`kernel/bpf/ringbuf.c` 的
   output/reserve/submit/discard/query + verifier `PTR_TO_MEM`），handoff 里
   “缺 131/132/133/134” 的记录已过时。
4. 两边 boot 都是 header v2 + dtb 进 boot、无 vendor_boot，`magiskboot` 可以直接
   解包/重打包。
5. LOS ramdisk 的 fstab 依赖的 erofs / AVB 公钥都在它自己的 ramdisk 里，保留即可。

与 LOS port 内核的主要**配置差异**（不是开机硬性要求，括号内是影响）：

| 符号 | LOS port | 我们 | 说明 |
|---|---|---|---|
| `CONFIG_KVM` | y | 无 | KVM/虚拟化（Droidspaces）；`arch/arm64/kvm` 源码在树内，缺少的是 defconfig 打开 + 实机验证，不是移植 |
| `CONFIG_LRU_GEN` | y | 无 | 多代 LRU，性能特性 |
| `CONFIG_DEFAULT_BBR2` | y | 无（默认 BBR） | TCP 拥塞控制默认值 |
| `CONFIG_EXFAT_FS` | y | 无源码 | 内核 exFAT；没有它 exFAT SD 卡挂不上 |
| `CONFIG_COMPAT_VDSO` | y | 无源码 | 32 位 vDSO；不影响 32 位进程运行 |
| `CONFIG_MTK_CONNFEM` | y | 无 | 连接 FEM，非开机必需 |
| `CONFIG_KSU` | 无 | y | 我们多出来的 KernelSU-Next |
| `CONFIG_DEBUG_INFO_BTF` | 无 | y | 我们多出来的 BTF |

> 2026-12-12 夜修复：`CONFIG_MTK_MCIF_WIFI_SUPPORT` / `CONFIG_MTK_MDDP_WH_SUPPORT`
> 原先在这棵树里没有任何 Kconfig 定义，defconfig 的两行会被静默丢掉，gen4m
> 永远按 `CFG_...=0` 编译。现已在 `drivers/misc/mediatek/connectivity/Kconfig`
> 定义为 bool 并保持 defconfig 为 `y`；**Wi-Fi/热点/投屏需要重新实机复测**。

内核 sublevel：我们 `4.14.336`，LOS port `4.14.357-openela`。差的 21 个 stable
版本主要是安全修复；首次移植不追平，先验证能不能开机。

已知未补（非开机必需，沿用 handoff）：

- BPF helper 126 `seq_printf`、158 `get_current_task_btf` 仍未实现；
- 182 未补；
- ringbuf 131～134 已可用。

## 3. 产物与用法

### 3.1 AnyKernel3 刷入包（推荐，不用提前拿 ROM）

```bash
cd ~/xiaomi_kernel_chopin
CHOPIN_SKIP_SETUP=1 CHOPIN_NONINTERACTIVE=1 CHOPIN_MODE=7 CHOPIN_VERSION=LOS1 \
  PATH="$HOME/toolchains/compat-bin:$HOME/toolchains/clang-14.0.6/bin:$PATH" bash build.sh
```

产物：`release/AnyKernel3-chopin-los-<版本>-<时间>.zip`

刷入时 AK3 会解包**设备当前 boot 分区**，只替换内核，ramdisk/dtb/cmdline 全部
沿用 ROM 的。入口与 `seriaTvT/kernel-builder-chopin` 相同：

```
do.modules=0        # vendor 没有 .ko
do.systemless=1
PATCH_VBMETA_FLAG=auto
split_boot; flash_boot;
```

因此刷之前设备必须**已经跑着 LOS 23.2**（ramdisk 是 LOS 的，不是 MIUI 的）。

### 3.2 LOS boot.img 重打包（需要 LOS 原版 boot.img）

拿到 LOS 原版 boot.img（两种来源）：

```bash
# A. 从 LOS ROM zip 里解出来（zip 内通常叫 boot.img）
unzip -o lineage-23.2-*.zip boot.img -d /tmp/los_rom

# B. 已经装好 LOS 且是 userdebug（adb root 可用）：
adb root && adb shell 'dd if=/dev/block/by-name/boot$(getprop ro.boot.slot_suffix) of=/sdcard/los_boot.img'
adb pull /sdcard/los_boot.img /tmp/los_boot.img
```

然后：

```bash
LOS_BASE=/tmp/los_boot.img CHOPIN_MODE=8 CHOPIN_VERSION=LOS1 \
  CHOPIN_SKIP_SETUP=1 CHOPIN_NONINTERACTIVE=1 \
  PATH="$HOME/toolchains/compat-bin:$HOME/toolchains/clang-14.0.6/bin:$PATH" bash build.sh
```

或交互模式选 `8`（会提示输入 LOS 原版 boot.img 路径）。产物：`release/boot-lineage-<版本>-<时间>.img`

LOS 模式的行为：

- 不做 fstab/AVB/selinux 修补；
- 不拷贝 `out/dtb`、`out/dtbo.img`，保留底包 dtb；
- cmdline 原样保留；
- 打包后自动解包复验：`ramdisk.cpio`、`dtb`、`cmdline` 与底包**逐字节一致**，
  内核必须不同，否则 abort 不出包。

### 3.3 刷入

```bash
# fastboot（boot.img；SLOT 用当前槽，通常 _a）
fastboot flash boot_a release/boot-lineage-LOS1-*.img
fastboot reboot
```

AK3 zip 走 recovery（TWRP / 允许未签名 sideload 的 recovery）：

```bash
adb sideload release/AnyKernel3-chopin-los-LOS1-*.zip
```

### 3.4 验证

```bash
adb shell uname -r                       # 期望 4.14.336-LOS1
adb shell getenforce                     # 期望 Enforcing
adb shell su -c id                       # KSU：uid=0 ... context=u:r:ksu:s0
adb shell dmesg | grep -iE 'panic|oops|BUG:' | head
```

KSU 管理器版本：内核 `KSU_VERSION_OVERRIDE=33355`（v3.4.2 的 versionCode）。
刷 LOS 会清数据，管理器 APK 要重装；先用 v3.4.2 (33355) 管理器，若它提示
`Kernel update required`，按 handoff 换 v3.4.0 (33294)。

### 3.5 回滚

保留 LOS 原版 `boot.img`（3.2 的 A/B 来源），出问题直接：

```bash
fastboot flash boot_a /tmp/los_rom/boot.img
```

LOS OTA 会覆盖 boot 分区 —— **每次 OTA 升级后要重新刷我们的内核**。

## 4. 风险与边界（如实）

- **首次实机验证未做**：本机只能验证打包链路和产物结构；LOS 的第一次安装会清
  数据，必须由用户确认后操作。
- boot.img 重打包后 AVB 签名失效。chopin 解锁状态下，MIUI 阶段的同类未签名
  boot.img 已验证可以开机；AK3 还会用 `PATCH_VBMETA_FLAG=auto` 改 vbmeta 标志，
  比裸 fastboot 刷 img 更稳。若 fastboot 刷入后卡第一屏，改用 AK3 或回滚。
- 我们的内核默认 `ENABLE_EROFS_FSTAB=1`、打包时补 `androidboot.selinux=enforcing`
   —— 这些只影响 stock 模式；LOS 模式全部跳过。
- 如果 LOS 首次启动失败，按 handoff 的排障路径收：pstore
  (`/sys/fs/pstore/`)、`/proc/last_kmsg`、dmesg；SELinux Enforcing 下 `su -c
  dmesg` 可能被拦，用 pstore。

## 5. 后续可做

1. 实机验证 LOS 23.2 + LOS1 内核（开机、WiFi、BT、相机、通话、KSU）。
2. 按需补 `fs/exfat` 回移（exFAT SD 卡）和 `vdso32`（32 位 vDSO）。
3. 若要 KVM/Droidspaces，先在 defconfig 打开 `CONFIG_VIRTUALIZATION` /
   `CONFIG_KVM`（`arch/arm64/kvm` 源码在树内）并实机验证；Droidspaces 额外的
   hypervisor/内核特性再按需从 `seriaTvT/kernel_mt6893` 移植，不是整个 KVM 移植。
4. 把 4.14.336 → 4.14.357 的 stable 补丁追平（安全修复，工作量中等）。

## 6. Android 17 路线（2026-12-12 追加）

### 6.1 chopin 的 LineageOS 24 源码快照

`seriaTvT/local_manifests` 的 `lineage-24.0` 分支是 **Android 17 / LineageOS 24**
的 pinned 快照（2026-11-04），README 明确说 tested device 是 chopin。它是**源码**
不是成品包：

- 1,255 个项目全部 pin 到 commit，含 `default.xml`（standalone 主清单）；
- chopin 设备树 pin 在 `lineage-23.2` 的 commit，公共设备树/公共 vendor 走
  `lineage-24.0`，内核 `kernel_mt6893` main；
- 全树约 330GB，参考构建机 12 线程 / 46GB；本机 3.7GB 内存无法构建；
- 需要 `vendor/lineage-priv/keys` 九对私钥（不公开），userdebug 也要。

复现命令（在足够大的机器上）：

```bash
mkdir los24 && cd los24
git lfs install
repo init -u https://github.com/seriaTvT/local_manifests -b lineage-24.0 --repo-rev=v2.71 --git-lfs
repo sync -c --fail-fast
bash patches/apply-patches.sh
lunch lineage_chopin_rn10pro-cp2a-user
m bacon
```

### 6.2 可下载的 LineageOS 24 GSI（Android 17，DSU 用）

公开的 Android 17 LineageOS 镜像是社区 GSI：
`eyzner/LineageOS-GSI` release `lineage-24.0-20261210`（2026-12-10）：

| 文件 | 大小 | sha256 |
|---|---|---|
| `lineage-24.0-20261210-UNOFFICIAL-EXT4-arm64_buN4.img.xz` | 1,262,122,748 | `ba4dceea…b02b` |
| `lineage-24.0-20261210-UNOFFICIAL-EROFS-arm64_buNE.img.xz` | 1,454,431,544 | `e8a6ae4c…b003` |

本机已下载 EXT4 版并校验/解压：

```
/home/ruker/downloads/los24-gsi-20261210/
  lineage-24.0-20261210-UNOFFICIAL-EXT4-arm64_buN4.img.xz   (1.26GB)
  lineage-24.0-20261210-UNOFFICIAL-EXT4-arm64_buN4.img      (3,122,057,216 B, raw ext4)
  SHA256SUMS.txt
```

GSI 信息：Android 17（`com.android.build.system.os_version=17`），
fingerprint `google/generic_system/.../test-keys`，AVB `SHA256_RSA2048`，
公钥 sha1 `cdbb77177f731920bbe0a0f94f84d9038ae0617d` —— 即 AOSP
`testkey_rsa2048`（RSA2048，520 字节公钥 blob）。

### 6.3 DSU 校验用的 AVB testkey

MIUI 原厂 ramdisk 的 fstab 只引用 q/r/s 三把 Google GSI 公钥；testkey 签名的
LineageOS GSI 会在挂载时校验失败。处理：

1. 从 GSI 的 vbmeta footer 抽出公钥 blob（不依赖外网）：
   `python3 -I tools/avbkeys/extract_vbmeta_pubkey.py <gsi.img> <out.avbpubkey>`
2. 存入 `scripts/avb_keys/aosp-testkey.avbpubkey`（520B，sha1 `cdbb7717…`）。
3. `build.sh` stock 适配现在会：
   - 把 `scripts/avb_keys/*.avbpubkey`（q/r/s + aosp-testkey）全部放进 ramdisk
     `/avb/`；
   - 把每把钥匙逐行追加到所有 `avb_keys=`（ext4/erofs 两类行都覆盖，幂等）。

### 6.4 DSU 启动镜像（已生成并复验）

```
release/boot-universal-LOS1-20261212_173806.img   (128M, header v2)
```

复验结果：`/avb/` 下 q/r/s + aosp-testkey 四把齐全；`fstab.emmc` /
`fstab.mt6893` 的 ext4 与 erofs 行均引用四把钥匙；cmdline 为
`bootopt=64S3,32N2,64N2 buildvariant=user androidboot.selinux=enforcing
androidboot.init_fatal_reboot_target=normal`；内核 `4.14.336-LOS1`。

### 6.5 DSU 安装步骤（需用户确认后执行）

```bash
# 1) 刷 DSU 启动镜像（解锁状态；当前槽 _a）
fastboot flash boot_a release/boot-universal-LOS1-20261212_173806.img
fastboot reboot
adb shell uname -r          # 4.14.336-LOS1

# 2) 推送 GSI（本机已推：/sdcard/lineage-24.0-20261210-EXT4-arm64_buN4.img，3.1GB）
adb push lineage-24.0-...img /sdcard/

# 3) 触发 DSU 安装
adb shell am start-activity \
  -a android.os.image.action.START_INSTALL \
  -d file:///sdcard/lineage-24.0-20261210-EXT4-arm64_buN4.img \
  --el KEY_SYSTEM_SIZE 3122057216 \
  --el KEY_USERDATA_SIZE 8589934592

# 4) 等待通知「Reboot to boot into DSU」→ 重启进 DSU
```

DSU 不写主机 data，退出 DSU 后 MIUI 用户数据保持原样；回滚只是重启回主系统
或「Discard」。

### 6.6 预期与风险

- GSI 是通用镜像，chopin 的 vendor 是 Android 11（VNDK 30），Android 17 GSI
  能否完整启动取决于 Treble 兼容性；上次 A17 DSU 实测卡在 **ROM 侧 sepolicy
  缺口**（handoff 第 517 行），不是内核崩溃。
- DSU 安装若报签名/校验失败，先抓
  `adb logcat -s DynamicSystemManager ImageManager DsuService`；
  确认当前 boot 的 ramdisk 已含 `aosp-testkey.avbpubkey`。
- 不要在 A13 主系统上刷 A17-ramdisk 包（handoff 的 bootloop 结论）；DSU 必须
  配 stock ramdisk 启动镜像。

## 7. 2026-12-12 验证记录

| 项目 | 结果 |
|---|---|
| 内核构建 `LOS1` | 0 warning / 0 error；`Image` 45,242,384 B；版本串 `Linux version 4.14.336-LOS1 ... #1 SMP PREEMPT Sat Dec 12 17:27:50 CST 2026`；KSU 字符串在 |
| WLAN 模块 | `release/wlan-modules/`：`wlan_drv_gen4m.ko` + `wmt_chrdev_wifi.ko` + `modules.dep` |
| AK3 包 | `release/AnyKernel3-chopin-los-LOS1-20261212_174101.zip`（18M）；含 `Image.gz`（15,515,773 B，版本串 LOS1）、`anykernel.sh`、`update-binary`、`ak3-core.sh` |
| LOS 模式自检 | 以 stock `boot/boot.img` 为底包：header v2；cmdline 原样；`ramdisk.cpio`、`dtb` 与底包 byte-identical；内核换为 LOS1；自动复验通过 |
| DSU 启动镜像 | 4 把 AVB 公钥、ext4/erofs 行全引用、cmdline 已补、内核 LOS1 |
| GSI 下载 | sha256 校验 OK；解压后 3,122,057,216 B raw ext4；AVB 公钥 sha1 `cdbb7717…` |
