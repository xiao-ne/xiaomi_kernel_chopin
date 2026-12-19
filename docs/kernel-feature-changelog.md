# chopin 内核功能变更记录（2026-10-24 → 2026-12-18）

本文件按**功能线**而不是按提交时间罗列，方便回答「这个内核相对原厂/上游到底改了什么」。
逐条 commit 用 `git log --oneline` 看；每项末尾标注对应提交与验证文档。

基线：Xiaomi chopin（Redmi Note 10 Pro，MT6893）4.14.336，目标是把
Android 13 的原厂内核改到能跑 **Android 17（HyperOS 3）**，同时接入
**KernelSU-Next + SUSFS**。内核版本串 = `4.14.336-<build.sh 版本名输入>`
（如 `4.14.336-A13A17`），KernelSU 引擎版本由 build.sh 固定上报 33355
（`KSU_VERSION_OVERRIDE`，对应 v3.4.2 管理器）。

---

## 一、Android 17 BPF 网络栈（核心工作，最多提交的一条线）

A17 的 netd / 系统组件依赖一批 4.14 没有的 BPF 能力，缺一个就会在开机早期 abort
（典型现场：`netd1shot` 退出、`cgroup sockopt` 钩子不触发、`sk_storage` 建图失败）。
补的都是「让 A17 的 BPF 程序能通过 verifier 并真正跑起来」的最小集合：

| 能力 | 说明 | 提交 |
| --- | --- | --- |
| ring buffer map | `BPF_MAP_TYPE_RINGBUF` + `bpf_ringbuf_output/reserve/submit/discard`，新内核用它替代 perf buffer | `a3ab0e065` |
| `BPF_F_MMAPABLE` | array map 支持 mmap 给用户态直接读写 | `af3402a86` |
| `bpf_ktime_get_boot_ns` | 真实实现（原来只是占位） | `1283099ed` |
| `probe_read_kernel/user` | 别名到 `bpf_probe_read`，A17 程序按新名字调用 | `50aca5cc2` |
| verifier: PTR_TO_MEM | 支持可变偏移并做边界检查；支持 `BPF_ARSH`；给合成的 `sk_buff` 字段设 `target_size` | `93adb2aad` `972dce015` `00aaa091b` `eb33eda47` |
| `sk_storage` | 真实实现（含 `sk_fullsock` 守卫与 sock_common 修正）；子 socket 不继承 sk_storage | `528fa3b81` `d886a9ea3` `0fb83de5c` |
| cgroup/sock 程序 | 暴露 socket cookie、`sk_storage_get`；支持 cgroup/sock release hook（attach type 34）；`getsockopt`/`setsockopt` 真正触发 cgroup sockopt hook | `8bec71822` `dc856d4f1` `a95fadc33` |
| cgroup/skb 程序 | 允许调用 socket lookup helper；修正 LWT 的 `sk_lookup` 分派 | `74ef52829` `2b100b7e8` |
| defconfig | `arch/arm64/configs/chopin_a17_defconfig`（5677 行）纳入仓库 | `a1a12d3f5` |
| defconfig 合并 | 上面那份其实是整份 `.config` dump；与 `chopin_defconfig` 合并成单一 `chopin_defconfig`（618 行，解析结果与原 a17 只差 16 项已全部并入）。`CONFIG_MTK_AEE_IPANIC` 按实编结果改为 `is not set`，不再依赖 build.sh 的 sed 兜底 | 本次改动 |

细节与调试过程：`docs/android17-bpf-port.md`。

## 二、稳定性与配置

| 改动 | 原因 | 提交 |
| --- | --- | --- |
| `sched/uclamp` 不对已恢复的 free-group refcount 报 WARN | A17 运行中会刷屏 | `0e1d7db7b` |
| `blk_sync_queue` 不再取消未初始化的 `timeout_work` | 关机/卸载块设备时可能踩空 | `b4df15264` |
| 去掉只给 init 用的 `mdio_bus_init`/`xfrm4_protocol_init` 导出 | 模块导出符号不匹配导致加载失败 | `cb87d4827` |
| 只保留 aw8697 触感路径 | 原厂内核带多条 haptic 驱动，A17 参考内核只有 aw8697，多留会在 vibrator HAL 里选错设备 | `4378a90b6` → `docs/a17-vibrator.md` |
| uname 伪装 | 让部分检测看到期望的版本串 | `2b100b7e8` |
| `bpf: forward-declare struct poll_table_struct` | 编译期缺声明 | `f2e0877a4` |

## 三、KernelSU-Next 接入

引擎 `v3.4.0-legacy`（build.sh 固定上报 versionCode **33355** / tag `v3.4.0-legacy`、UAPI **5**、`CONFIG_KSU_MANUAL_HOOK=y`、SUSFS v2.0.0 NON-GKI）。管理器 versionCode 需 **≤ 内核上报值 33355**（当前管理器 v3.4.2 = 33355）。早期 33305 / UAPI 4 的表述已过时。

| 改动 | 说明 | 提交 |
| --- | --- | --- |
| 子模块指向 SUSFS 移植 fork | `drivers/kernelsu` → `v3.4.0-legacy` | `d374b8085` `99b3c3721` `f7f674cb6` `7070078ef` |
| **SELinux 宽容模式持久化** | 管理器那个开关只是运行期 `setenforce 0`，重启必回 Enforcing。内核加 `/data/adb/ksu/.permissive` 记录上次观察到的模式，开机 `/data` 就绪后按 flag 恢复；轮询器每 3 秒采样并落盘 | `a49d2ef2f` → `docs/permissive-persist.md` |
| **kernel_umount 配元模块修复** | meta-overlayfs 用 overlayfs 挂整个分区，从不调 `ksud kernel umount add` / `notify-module-mounted`，导致内核 `mount_list` 空 + `ksu_module_mounted` 为假，卸载逻辑全空转。补 `post-mount.d/01-ksu-umount.sh` 登记分区并 notify | `1550a3ef0` → `docs/ksu-feature-audit.md` |
| **ADB Root 在 manual-hook 内核上可用** | 原实现只有 kprobes / ≥4.17 syscall-table 两条调用点，本内核两条都不成立 → 开关是死代码。补 `ksu_adb_root_handle_execve_kargs()` 并在 `fs/exec.c` 的 manual-hook 分支调用，靠 `LD_PRELOAD=libadbroot.so` 让 adbd 以 root 运行 | `a6dcb2aaf` → `docs/ksu-feature-audit.md` |

管理器侧功能审计（哪些开关有效、哪些是内核不支持）见 `docs/ksu-feature-audit.md`。

### SUSFS 集成修复（2026-12-13 ~ 2026-12-18）

- **2026-12-13**：修复四处接入缺陷（`ksu_handle_setresuid()` 末尾打 `TIF_PROC_UMOUNTED`、`newuname()` else 分支调 `susfs_spoof_uname()`、`do_filp_open()` 改用 `susfs_is_current_proc_umounted_app()`、`show_map()` 跳过 `AS_FLAGS_SUS_MAP`），在 v3 镜像上实测 SUSFS 六项核心功能通过；细节见 `文档与补丁/SUSFS完整功能修复-2026-12-13.md`。
- **2026-12-16**（`d121e4774`..`4db279af9`，6 个提交）：build preinit/UAPI 头/交叉前缀、BPF 越界与 ringbuf 竞态、`CONFIG_KSU_SUSFS=y` 与 conninfra obj-y / cmdline 同名参数、execve 去重、susfs 路径字段 NUL 与 kzalloc、uname/redirect/sus_map/umounted 补齐。
- **2026-12-18**（`a1f6669b7`、`c25c42684`，子模块 `cbe232f9`）：调度 KEEP_PARAMS/uclamp 修复、open_redirect 加锁、SUS_KSTAT 未命中回落、SUS_MAP 逐 VMA 隐藏、BPF verifier `mem_size` 并入 union；接通 `sus_path_loop` 周期 re-flag；MANUAL_HOOK 下 execve 拆成 `ksud_only` + 门控后的 sucompat；`TIF_PROC_UMOUNTED` 只给 isolated 与 `ksu_uid_should_umount()` 的非 root 授权 App。

完整清单、每项根因与验证状态见 `docs/susfs-integration-fixes.md`。

## 四、关机路径与重启目标

这一条线是踩坑最多的：**「点重启到 Recovery / Bootloader 却回系统」有三个独立原因**，
必须全部解决才稳定。

| 问题 | 根因 | 处置 |
| --- | --- | --- |
| 重启到 Bootloader 回系统 | 一度以为是 BCB 命令写错。曾加过「把 `bootonce-bootloader` 改写成 `boot-fastboot`」的补丁，结果 LK 对 `boot-fastboot` 的语义是**引导内核进 fastboot 模式** = fastbootd，反而把"真 fastboot"降级了 | `b85d5273b` 加、`7393f688f` **revert** |
| 同上 | 真正原因之一：并存的第二个 adb server（`E:\应用\搞机助手\adb.exe` 起 `-L tcp:23973`）独占总线，导致采样看到的是假象 | 无代码改动，记入文档 `f3ed835cf` |
| 重启到 Recovery 回系统 | **关机时内核 panic**：`meta-overlayfs/post-mount.sh` 调 `ksud kernel nuke-ext4-sysfs` → `ext4_unregister_sysfs()` 释放 proc 条目但不清 `sbi->s_proc`；关机 `ext4_put_super()` 再摘一次 → UAF → MTK 看门狗硬复位 → reboot reason 丢失 | `6d8d3d521` **让 `ext4_unregister_sysfs()` 幂等** |

`fs/ext4/sysfs.c` 的修法（关键两行）：

```c
		remove_proc_entry(sb->s_id, ext4_proc_root);
		sbi->s_proc = NULL;              /* 别让第二次再摘一遍 */
	}
	if (sbi->s_kobj.state_in_sysfs)      /* kobject_del 同理只做一次 */
		kobject_del(&sbi->s_kobj);
```

为什么改 ext4 而不是改 KSU：`nuke_ext4_sysfs()` 只拿到 `struct super_block *`，
`s_proc` 是 `ext4_sb_info` 的私有字段；幂等责任放在 ext4 内部，任何"提前摘一次"的
调用者都自动安全，nuke（反检测，藏 `/proc/fs/ext4/loopNN`）可以继续长期启用。

完整证据链（栈、复现表、排查口诀、三种 BCB 串语义）：`docs/boot-recovery-reboot.md`。

另外两个菜单项（Download / EDL）原本**不是 bug，是平台固件没这功能**，第 11 轮已改成重定向
（见本节末尾），下面的取证仍然有效：

- 命令确实传到了内核：pstore 里 `init: Reboot start, reason: reboot,edl, reboot_target: edl`
  → `ARCH_RESET happen!!!` → `arch_reset: cmd = edl`。
- 卡在 `drivers/watchdog/mediatek/wdk/wd_api.c:659` 的 `arch_reset()`：cmd 白名单只有
  `charger` / `recovery` / `bootloader` / `dm-verity device corrupted` / `kpoc`，`edl` 与
  `download` 落到 `else` → `WD_SW_RESET_BYPASS_PWR_KEY`，等价于一次普通看门狗复位，
  PMIC spare register 里不留标记（`enum rtc_spare_enum` 也没有 DL/EDL 项）。
- LK 侧同样没有：`lk_a` 里 `edl` / `boot-edl` / `boot-download` / `downinit` 全 0，
  22 条 `oem` 命令无一能进；Preloader 里 `bootonce` / `boot-fastboot` / `boot-recovery` 全 0，
  只有 `download keys are pressed` 与 `emergency download mode(timeout: %ds)` —— 只认按键/工具握手。
- 旁证：`svc power reboot download` 之后 `persist.sys.boot.reason` 记成 `reboot,downinit`，
  但 `downinit` 这个字符串在内核、LK、init、framework 里一次都没出现过。

### 第 11 轮：把 Download / EDL 重定向到 LK fastboot

既然平台固件没有入口，而 LK 原生 fastboot 在这台机器上能刷全部分区（官方 `flash_all.bat`
39 条命令里连 `preloader_ab` 和 `lk_ab` 都走 fastboot），就把这两个 target 接到已验证可用的
那条路上：

```c
/* drivers/watchdog/mediatek/wdk/wd_api.c, arch_reset() */
} else if (cmd && (!strcmp(cmd, "download") || !strcmp(cmd, "edl") ||
                   !strcmp(cmd, "downinit"))) {
        pr_info("%s: %s has no firmware entry, booting LK fastboot instead\n",
                __func__, cmd);
        rtc_mark_fast();       /* 与 "bootloader" 完全同一条路 */
}
```

不写 BCB：`lk_a` 里 `bootonce` 搜索 0 次命中，LK 根本不认 Android 标准的
`bootonce-bootloader`，真正决定它停不停在 fastboot 的是 PMIC 的 `RTC_FAST_BOOT` 位。

日志直证抓不到（走 fastboot 分支时 ramoops 的 DRAM 区域不保留，`SYSTEM_LAST_KMSG` 与
`dmesg -w` 都断在 `init: Received sys.powerctl=` 那行），改用背靠背 A/B 证因果：先刷无分支的 `boot-KsExt4.img` 跑 `edl` → 回 Android；再刷有分支的 `boot-KsEdl.img` 跑同一命令
→ t=14s 进 `18D1:D00D`、`is-userspace: no`。两内核只差 `wd_api.c` 一个 hunk。

实测（`4.14.336-KsEdl` / `boot-KsEdl-20261110_183333.img`）：`svc power reboot edl` 与
`svc power reboot download` 都落到 `18D1:D00D` + `is-userspace: no`，稳定 40 秒以上；
而 `recovery`（`18D1:4E11`）、`bootloader`、普通重启三条回归全绿。

## 五、构建系统（`build.sh`）

原厂脚本只认它自己的打包流程，接官方 stock `boot.img` + Android 17 需要一串修补：

| 改动 | 说明 | 提交 |
| --- | --- | --- |
| 适配官方 stock boot.img | 原 `build.sh` 来自旧包，路径与镜像结构都不对 | `d27dfbc46` |
| **修 ramdisk 重打包** | 解包目录写错 + `$PWD` 漂移导致 fstab 修改静默不生效（打出来的包"看着成功、其实没改"） | `6ee78380d` → `b5efca720` |
| 底包校验 | 解包查 `ro.build.type`/`ro.debuggable`，拒绝不可开机的底包；默认走 A17 defconfig | `62db0e097` `9cc10eff9` `fb854f5ff` |
| 只在 fstab 真变了才重打包 ramdisk | 避免无谓改动导致校验失败 | `3e1a36e4d` |
| KSU 子模块健壮性 | 检测坏 gitlink（原脚本只在 `.git` 缺失时才报错，坏链接会静默通过）、处理 shallow 历史、相对 `build.sh` 定位内核树 | `50c39313e` `24f172dd1` |
| 产物只留最新 | release 目录不再堆积 | `14079dc8b` `ec5fbe778` |
| 其他 | 恢复 `build.sh` 可执行位、忽略 `build_fix_*.log`、把辅助脚本折进 `build.sh` | `7e621f4b9` `4960ad0a9` `6a62d50df` |
| 配置硬修收编 | 6 条 sed 全删：PANIC_ON_OOPS/TIMEOUT、AEE_IPANIC 已由 defconfig 行压住，MT81xx 时钟/pinctrl 符号在 ARCH_MEDIATEK 未开时不存在；改为 fail-loud 断言（谁打开缺源驱动谁 abort），产物 .config 零变化 | `8e8e7768f` |
| 警告体检 | KCFLAGS=-w 掩盖一切；对目标 .o 单点 `KCFLAGS=""` 重编检查。抓到并修复 types.h 注释重复（`3a37e0438`）；ext4/wd_api/core/sched、WLAN plat_priv 均零警告。整树开警告在本机会 OOM，禁止 | `3a37e0438` |

## 六、刷机与排查经验（不进代码，但每次都要用）

- **不能 `dd` 写 boot 分区**：`dd` 报成功，回读 `cmp` 报 `WRITE_LOST`，数据根本没落盘。必须 `fastboot flash boot_a`。
- **`adb reboot bootloader` 后立刻起 `fastboot flash`**，它会 `< waiting for any device >` 等着。
- USB 标识：`2717:FF48` = 系统（含 MTP/ADB 子接口）、`2717:FF08` = LK 阶段瞬时、`18D1:D00D` = fastboot 家族、`18D1:4E11` = recovery。
- 判 fastbootd vs LK：`fastboot getvar is-userspace`（`yes` = fastbootd）与 `getvar version-bootloader`（LK 有版本号，fastbootd 报 `unknown`）。
- **设备管理器正常但 `adb devices` 空 → 先查有没有第二个 adb server**（`Get-CimInstance Win32_Process -Filter "Name='adb.exe'"`），别折腾驱动。
- **重启没到预期目标，先翻 `/sys/fs/pstore/`**：`dmesg-ramoops-*` 里有 `Oops#1`/`Panic#2` 就说明关机时内核崩了，reboot reason 必然丢失。`console-ramoops` 会截断到 256KB，完整栈常常只在 `dmesg-ramoops-*`。
- 编译优先用 `build.sh`：菜单 `2` 仅编译、`3` 仅打包（菜单 3 不改 `LOCALVERSION`，版本串保持上次的）。注意 `build_kernel()` 每次会 `make mrproper && rm -rf out/` 全量重编；要保留已有 `out/` 做增量时，按 `build.sh` 的同款环境变量手动 `make O=out ...`（`ARCH/SUBARCH/CROSS_COMPILE/CROSS_COMPILE_ARM32/CLANG_TRIPLE` 与 `KSU_VERSION_OVERRIDE=33355 KSU_VERSION_TAG_OVERRIDE=v3.4.0-legacy` 必须一致）。
- PowerShell 会把 `|`、`"` 当自己的语法：检查脚本一律写成 **LF 结尾**的文件，用 `su -c 'sh /data/local/tmp/x.sh'` 跑；`Out-File -Encoding ASCII` 会写 CRLF 导致 `exit: bad number: 0\r`。

## 七、当前已知限制

| 项 | 状态 |
| --- | --- |
| 重启至 Download / EDL | **已重定向到 LK fastboot（`arch_reset()` 补丁）**。平台固件层本来没有这两个入口：`arch_reset()`（`drivers/watchdog/mediatek/wdk/wd_api.c:659`）的 cmd 白名单只有 `charger`/`recovery`/`bootloader`/`dm-verity device corrupted`/`kpoc`，其余落到 `WD_SW_RESET_BYPASS_PWR_KEY` 普通复位；LK（`lk_a`）里 `edl`/`boot-edl`/`boot-download`/`downinit` 全 0，Preloader 只认按键或工具握手。第 11 轮在 `bootloader` 分支后加了 `download`/`edl`/`downinit` 一支，直接调 `rtc_mark_fast()`，两个菜单项现在落到 `18D1:D00D` + `is-userspace: no` 的 LK 原生 fastboot（实测稳定 40s 以上），而该界面在此平台上能刷包括 preloader 与 LK 在内的全部分区，等价覆盖了 EDL 的救砖用途。详见 `docs/boot-recovery-reboot.md` 第 9 节 |命令能传到内核（pstore：`arch_reset: cmd = edl`），但 `drivers/watchdog/mediatek/wdk/wd_api.c:659 arch_reset()` 的 cmd 白名单只有 `charger`/`recovery`/`bootloader`/`dm-verity device corrupted`/`kpoc`，其余落到 `WD_SW_RESET_BYPASS_PWR_KEY` 普通复位；`enum rtc_spare_enum` 也没有 DL/EDL 项。LK（`lk_a`）里 `edl`/`boot-edl`/`boot-download`/`downinit` 全 0，22 条 `oem` 命令无一能进；Preloader 里 `bootonce`/`boot-fastboot`/`boot-recovery` 全 0，只有 `download keys are pressed` 与 `emergency download mode(timeout: %ds)` —— 只认按键/工具握手。详见 `docs/boot-recovery-reboot.md` 第 8 节 |
| `Restrict shell root to ADB` | 内核侧已支持：2026-12-06 的 KSU legacy 合并（子模块 `2bc500ba`，v3.4.2 ports）带回了 `KSU_FEATURE_SHELL_SU_ADB_ONLY`(=6) 和 `feature/shell_su_adb_only.c`，`core/init.c` 已注册 handler。旧表述「内核缺 feature 位」针对的是 33305 时代的子模块。管理器 3.4.2 开关的实机行为待复测 |
| `adb remount` | ROM 是 `user` 构建 + dm-verity，即使 adbd 已是 root 也不可用 |
| 宽容模式下的 selinux_hide | 旧限制已随 2026-12-06 的 KSU 合并消失：现在的 `feature/selinux_hide.c` 不再有 "skip not enforcing" 早退，宽容模式下照常准备 fake status page 并挂 hook。实机复测待做 |
| A17 DSU 首屏 | SurfaceFlinger 自我 abort（`sys_ptrace` 被拒导致 crash_dump64 无法产出 tombstone），permissive 救不了，需要补 A17 sepolicy |

> 设备状态（2026-12-19）：已刷入 v4 镜像 `MY-Chopin-A17-c14-SUSFS-v4.img`（sha256 `5dfa7338…`，`4.14.336-Clang14-SUSFS #5`）；开机、KSU 33355、SUSFS 六项功能与普通 App 隐藏实测通过，详见 `docs/susfs-integration-fixes.md`。

## 八、内存压缩与内存管理（第 15 轮起）

### 第 15 轮：zram 压缩算法升级 zstd（2026-12-12）

| 改动 | 说明 | 提交 |
| --- | --- | --- |
| zstd/lz4hc 后端编入 | 两个算法源码一直在树（`crypto/zstd.c`、`crypto/lz4hc.c`），但 `CONFIG_CRYPTO_ZSTD/LZ4HC` 从未打开，zram 只能用 lzo/lz4/deflate。同时开 `MIUI_ZRAM_MEMORY_TRACKING`（`/sys/block/zramX/` 页生命期统计，供 A/B 对比测量） | `ef0258377` |
| zram 默认压缩器 lz4 → zstd | 压缩率约为 lz4 两倍（设备实测 lz4 基线 4.3:1：80MB→19.8MB），MT6891 有算力余量；lz4 仍编入可运行时切回 | `7d4e1d99c` |
| **vendor lz4 覆盖反制** | Zstd1 实测 vendor rc 的 lz4 写入赢过驱动默认值 → 不编 `CRYPTO_LZ4`（ZRAM 去 select、defconfig 去行），vendor 写入失败，zstd 长期生效；A/B 对比用 Zstd1（lz4 生效）与 Zstd2（zstd 生效）两版镜像跨机比对，或回编一行 | `59401c1ef` |

**实机事实（决定设计的两条）**：
1. ~~vendor rc 会强制写 lz4~~ → **实锤并已反制**：`init.mt6893.rc:140` / `init.ago.rc:4` 在 Mount_END `write /sys/block/zram0/comp_algorithm lz4`，且该写入发生在 zram 初始化之前 → 会成功并盖过驱动默认值。Zstd1 实机验证 `[lz4]` 依旧生效，证实写入赢了。反制 = **C5：不编 CRYPTO_LZ4**（zram Kconfig 去 select + defconfig 去行），vendor 写入变成 unknown algorithm 失败，zstd 默认值长期生效；erofs 用 `LZ4_DECOMPRESS`（lib 直连）不受影响。回编 lz4 做对比 = defconfig 一行 + 重编。
2. **VM 调参无需动**：vendor 已经把 `/proc/sys/vm/swappiness` 设为 **100**、`watermark_scale_factor=55`、`min_free_kbytes=10582`（全是 zram-first 的合理值），内核默认保持原样。
3. **`MTK_GMO_RAM_OPTIMIZE` 评估后明确不开**：连锁 `select CC_OPTIMIZE_FOR_SIZE`（全内核 -Os）、悬空的 `select CRYPTO_LZ4K`（全树无实现）与 `MTK_ENABLE_AGO`，不是稳态改动，MIUI stock 亦未启用。
4. zram 现状：8GB zram swap 在用（fstab 55% 但实机 disksize=100%，说明挂载后 MIUI 侧守护重配过）。
5. **排障教训**：MIUI user 版对 su/ksu 域有 neverallow 级策略——`/sys/block/zram0/*` 写入、`swapon`、`mkswap` 在 permissive 下也一概 `Permission denied`，运行时切换压缩算法这条路走不通；一切 zram 重配只能内核侧或重启（重启走 MIUI 自建流程，swap 安全恢复）。

**CPU 调度线（mainline uclamp 移植）**：进行中，见下方第 16 轮小节（随切片落地补齐）。

## 十、驱动维护

### 第 17 轮：WLAN 模块构建链本地化（2026-12-12）

内核里 WLAN 驱动保持内建（正常开机走厂商启动序列）；recovery 没有该序列，
需要 `wmt_chrdev_wifi.ko` + `wlan_drv_gen4m.ko` 在运行时载入。此前只有 CI
会编这两个模块，本地 build.sh 的「模块化」承诺不成立。

`build.sh` 新增 `build_wlan_modules()`：同一 out/ 树（CONFIG_MODVERSIONS=y
要求 CRC 来自同一份 Module.symvers）→ vermagic 与内核 release 硬校验 →
strip 调试段（65MB→4.9MB，modversions 保留，strip 后复验）→ 归档
`release/wlan-modules/` + modules.dep。接入菜单 1/2，新增菜单 6。

两个坑记在注释里：`CC` 必须经 make 命令行传（Makefile 普通赋值覆盖环境变量，
否则静默落到 gcc 4.9 报 too old）；M= 构建顺带产出的 `conninfra.ko` 不可安装
（内核里 conninfra 内建，重复注册会 SError）。

## 九、CPU 调度现代化（第 16 轮起）

### 第 16 轮：sched_setattr() 利用率钳制 uapi（2026-12-12）

**侦察修正了方案**：原计划「4.19 引擎全量替换」，实测发现 4.14 老引擎已经带了
per-task 写入函数（`set_task_util_{min,max}`，FPSGO `fbt_cpu_platform.c:90` 与
WLAN `plat_priv.c:97` 现役调用）、`cpu.uclamp.*` cgroup 接口（非 SCHED_TUNE 路径）
和 sysctl——真正缺的只是**标准 `sched_setattr()` 没接线**。把 4.19 引擎整体换掉
会直接威胁 FPSGO/WLAN 两条现役路径，收益为零，故改为「**老引擎 + mainline uapi 门面**」：
对外提供与 v5.3 完全一致的 syscall 语义，对内复用既有 clamp-group 引擎。

| 改动 | 说明 | 提交 |
| --- | --- | --- |
| uapi 扩展 | `struct sched_attr` 增 `sched_util_{min,max}`（`SCHED_ATTR_SIZE_VER1`=56）；flag 编号对齐 mainline v5.3：`KEEP_POLICY=0x08 / KEEP_PARAMS=0x10 / UTIL_CLAMP_MIN=0x20 / UTIL_CLAMP_MAX=0x40`。`DL_OVERRUN(0x04)` 有意不定义（4.14 deadline 核心无法投递 overrun） | `c8599bfe3` |
| sched_setattr 接线 | min>max / >1024 上游校验前置（拒绝时任务完全不动）；跨用户目标要求 CAP_SYS_NICE（自钳制免费）；只应用带 flag 的钳制——**不带 flag 的钳制保持原值**，policy-only 调用不会碰 FPSGO/schedtune 的既有 boost | `c8599bfe3` |
| KEEP 语义 | `KEEP_POLICY`→SETPARAM_POLICY 保留现行 policy；`KEEP_PARAMS` 按 mainline 做法在 `sched_setattr()` 入口用 `get_params()` 把任务现行 nice/RT priority/deadline 回填进 `struct sched_attr` 后走常规校验与应用（不再提前 return，改策略时 `p->policy` 能正确更新）；clamp 按实际 flag 校验，min/max 同设时在同一把 `uclamp_mutex` 内一次性校验并应用 | `c8599bfe3` + `a1f6669b7` |
| OPP 容量表越界 | `system_opp_count()` 返回 0 时 `tbl[count - 1]` 越界写，改为 `count <= 0` 直接返回 | `a1f6669b7` |
| getattr 回读 | VER1 尺寸的调用者能读到任务请求的钳制值（VER0 老用户空间不受影响） | `c8599bfe3` |
| 引擎未动 | clamp-group/schedtune/`uclamp_task_effective_util` 全部原样——perfserv、FPSGO、`cpu.uclamp.*`、sysctl 四条既有路径零感知 | `c8599bfe3` |

验证工具：`tools/uclamp_test.c`（freestanding 静态 aarch64，7 项断言：设置/回读/
min>max 拒绝且不留副作用/VER0+clampflag 拒绝/跨用户 EPERM/KEEP_POLICY/复位）。
U1 判据 = 全 PASS + FPSGO 路径正常 + pstore 无 Oops。
