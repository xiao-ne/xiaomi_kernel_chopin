# SUSFS / KernelSU-Next 集成修复记录（2026-12-13 → 2026-12-18）

设备：Redmi Note 10 Pro 5G / POCO X3 GT（chopin，MT6891Z）
系统：HyperOS V816.0.16.0.ULGCNXM（Android 14，`UP1A.231005.007`）
分支：`backport-4.14.336-A17`
引擎：KernelSU-Next `legacy`（build.sh 固定上报 **33355** / tag `v3.4.0-legacy` / UAPI **5**，`CONFIG_KSU_MANUAL_HOOK=y`）+ SUSFS v2.0.0 NON-GKI

## 1. 2026-12-13：v3 镜像实测通过的接入修复

A17 分支的 SUSFS 原来有四处接入缺陷，prctl 命令全部返回 `ret=0 err=0` 但实际不生效。修复后 v3 镜像（`4.14.336-Clang14-SUSFS #8`，sha256 `6ec9c217…`）在真机上验证：

| 功能 | 修复点 | v3 实测 |
| --- | --- | --- |
| uname 伪造 | `kernel/sys.c` 的 `newuname()` else 分支调用 `susfs_spoof_uname()`（保留 A17 bpf loader 的定向分支） | ✅ |
| 路径隐藏 `sus_path` | 子模块 `setuid_hook.c` 在 setresuid 后给 app 打 `TIF_PROC_UMOUNTED`；`fs/namei.c` 的 `do_filp_open()` 改用 `susfs_is_current_proc_umounted_app()` | ✅ |
| 文件重定向 `open_redirect` | 方向修正；`target_ino` 由工具 `stat()` 填 | ✅ |
| `kstat` 伪造 | 同上（`target_ino` 由工具填） | ✅ |
| 映射隐藏 `sus_map` | 接入 `show_map()`，对 `AS_FLAGS_SUS_MAP` + umounted app 整行跳过 | ✅ |
| `cmdline` 伪造 | 原有实现 | ✅ |

`hide_mnts` / `avc_spoof` 命令被接受，但没有真实 sus 挂载 / KSU 模块场景可验证，仍属未实测。

细节与复现命令：Windows 项目目录 `文档与补丁/SUSFS完整功能修复-2026-12-13.md`。

## 2. 2026-12-16：rebase 后的六个提交（`d121e4774`..`4db279af9`）

| 提交 | 内容 |
| --- | --- |
| `d121e4774` | build: 保留 preinit runner 构建、固定 Debian 工具链、安装 UAPI 头 |
| `efe633d46` | bpf: 修越界检查失效与 map/ringbuf 释放竞态 |
| `e590f73b8` | config: 启用 `CONFIG_KSU_SUSFS=y`，修 conninfra obj-y 与 cmdline 同名参数覆盖 |
| `c49049810` | ksu: execve 不再重复调用 `ksu_handle_execveat()` |
| `a28a4445f` | susfs: 路径字段补 NUL 结尾，两处 `kmalloc` 改 `kzalloc` |
| `4db279af9` | susfs: 补齐 uname/redirect，修好 sus_map 与 umounted 标记 |

## 3. 2026-12-18：审查修复（`a1f6669b7`、`c25c42684` + 子模块 `cbe232f9`）

### `a1f6669b7` sched / susfs / bpf

- **sched**：`SCHED_FLAG_KEEP_PARAMS` 原来在 `__setscheduler_params()` 里提前 return，改策略时 `p->policy` 永远不更新；改为在 `sched_setattr()` 入口用 `get_params()` 把任务现行参数回填进 `struct sched_attr` 后走常规流程。uclamp 只校验带 flag 的一侧，min/max 同设时在同一个 `uclamp_mutex` 内一次校验并应用（`__util_clamp_update()`）。`init_opp_capacity_tbl()` 在 `system_opp_count() <= 0` 时直接返回，避免 `tbl[count - 1]` 越界。
- **susfs**：`susfs_get_redirected_path()` 持锁查表并拷贝路径，解锁后才 `getname_kernel()`（防与 `susfs_add_open_redirect()` 并发读到半插入节点、锁内睡眠）。
- **susfs**：`susfs_sus_ino_for_generic_fillattr()` 改为返回是否命中；`generic_fillattr()` 未命中时回落正常填充，避免 dev/ino/size/时间等字段未赋值。
- **susfs**：`susfs_update_sus_kstat()` 锁内取快照、锁外 `kern_path()`/`kmalloc()`、重新持锁替换，修掉锁内睡眠与无锁遍历；`susfs_update_sus_kstat_inode()` 错误路径返回真实 `err`。
- **susfs**：`susfs_set_uname()` 强制末尾 NUL 并改 `strscpy`；`susfs_set_cmdline_or_bootconfig()` / `susfs_get_enabled_features()` 的 `kzalloc` 失败分支不再解引用 NULL `info->err`。
- **SUS_MAP**：pagemap 改为在 pmd / pte_hole / hugetlb 回调里逐 VMA 判断隐藏并按页输出零条目；跨 VMA 不再泄露真实 PFN，也不再永久清掉 `pm.show_pfn`。
- **BPF verifier**：`bpf_reg_state.mem_size` 移入与 `raw` 同一 union，helper 返回 `PTR_TO_MEM` 前先清 `raw`，避免标量寄存器残留 `mem_size` 经指针运算放大边界。

### `c25c42684` susfs / exec + 子模块 `cbe232f9`

- **`sus_path_loop`**：`susfs_run_sus_path_loop()` 原来全树无调用点；现在 `CMD_SUSFS_ADD_SUS_PATH_LOOP` 加入条目后 `queue_delayed_work(system_long_wq, ...)`，列表非空时每 5 秒重打 `AS_FLAGS_SUS_PATH`（FUSE/overlayfs inode 重建后可重新命中）；遍历改为逐项持锁拷贝路径、锁外 `kern_path()`。
- **execve 门控**：`CONFIG_KSU_MANUAL_HOOK` 下原来在 `fs/exec.c` 开头直接调完整 `ksu_handle_execveat()`，既绕过 SUSFS 的 umounted 门控，也让 `ksud_integration` 对同一次 execve 重复 `task_work_add`。现在拆成 `ksu_handle_execveat_ksud_only()`（无条件执行 ksud 集成）+ 门控之后按 allow uid 调 `ksu_handle_execveat_sucompat()`。
- **子模块 `cbe232f9`**：`TIF_PROC_UMOUNTED` 不再无条件给所有 appuid，改为 isolated 进程或 `(appuid && ksu_uid_should_umount)` 才打标；已授权 root 的 App 与管理器不带该标志（否则会被 execve 的 sucompat 门控跳过、无法 su）。
- **`.gitignore`**：增加 `/out-*/`、`/BakaSU/`。

## 4. 构建与产物（2026-12-19）

- 工具链：Ubuntu clang 14.0.6 + GNU ld 2.42。**不要用 clang-15 + LLD-15**：编出的内核在 chopin 极早期崩溃。
- 保留 `out/` 的增量构建（与 `build.sh` 同款环境）：

```bash
cd /home/xiaone/xiaomi_kernel_chopin
export ARCH=arm64 SUBARCH=arm64 \
  CROSS_COMPILE=aarch64-linux-gnu- CROSS_COMPILE_ARM32=arm-linux-gnueabi- \
  CLANG_TRIPLE=aarch64-linux-gnu-
sed -i 's/^CONFIG_LOCALVERSION=.*/CONFIG_LOCALVERSION="-Clang14-SUSFS"/' out/.config
make O=out CC="ccache clang-14" olddefconfig
make O=out ARCH=arm64 CC="ccache clang-14" headers_install
make O=out -j4 CC="ccache clang-14" KCFLAGS="-w" \
  KSU_VERSION_OVERRIDE=33355 KSU_VERSION_TAG_OVERRIDE=v3.4.0-legacy Image
```

- 产物：`out/arch/arm64/boot/Image`（`4.14.336-Clang14-SUSFS #5 SMP PREEMPT Sat Dec 19 19:55:10 CST 2026`，45,373,456 B）；`out/vmlinux` 含 `.BTF`；`out/drivers/kernelsu/kernel/preinit/runner.elf` 存在（preinit enabled）；KSU 报 33355 / `v3.4.0-legacy`；`out/System.map` 含 `ksu_handle_execveat_ksud_only` 等新符号。
- 打包：`镜像与固件/HyperOS-V816/repack_hyperos.py` 以 `boot_a_backup_20261212.img` 为模板，产出 `MY-Chopin-A17-c14-SUSFS-v4.img`（128 MiB，sha256 `5dfa73380f440596d81e25b22c70b9b1be4f395d229a9e6c6bba2a82e127ba1d`）。独立校验：kernel gzip 解压 45,373,456 B、ramdisk 40,914,021 B、dtb 201,848 B，AVB footer 在尾部。
- **2026-12-19 已刷入 `boot_a` 并验证**：`fastboot flash boot_a` 成功（8.06 s），重启约 24 s 后 `sys.boot_completed=1`；`uname -r` = `4.14.336-Clang14-SUSFS`；`boot_a` 回读 sha256 = `5dfa7338…`（与镜像一致）；KSU `ksud debug info` 报 `33355 / uapi 5 / built-in`；SUSFS 版本与 9 项特性齐全。
- **SUSFS 功能实测（2026-12-19，v4）**：`set_uname`（app/root 均读到伪造串，`default` 可恢复）、`sus_path`（app 隐藏后 ENOENT，root 仍可读）、`open_redirect`（app 读 DECOY，root 读 REAL）、`sus_map`（app 看不到映射，root 可见）、`kstat`（app 读到 size=12345，root 读真实 11）、`set_cmdline`（root 读到伪造串）全部通过；测试后已重启清空内存规则。

## 5. 尚未验证 / 已知风险

- v4 已刷入并完成上述基础/功能验证（2026-12-19）；设备 `boot_a` 为 v4 镜像（sha256 `5dfa7338…`）。
- **`TIF_PROC_UMOUNTED` 没有清除路径**：只在 setresuid 设置。如果某个 App 启动时是普通 app（已打标），之后在管理器被授予 root 而进程没有重启，它的 `su` 仍会被 execve 门控跳过。普通 App（uid 10999 经 `assu`）的隐藏路径已在 v4 上验证；但「已授权 root 的 App 运行中授权、不重启仍 `su`」这一边界尚未用真实管理器授权流程复测，下次授权时留意。
- 自定义 non-root profile 若把 `umount_modules` 显式设为 false，该 App 不会被隐藏（策略预期，不是 bug）。
- `hide_mnts` / `avc_spoof` 仍需装 KSU 模块 / 真实 sus 挂载后复测。
- `sus_path_loop` 的 5 秒周期 work 会在列表非空时常驻唤醒；开 `enable_log=1` 时每 5 秒会刷日志，长期功耗与日志量需观察。
- `sched_setattr()` 的 clamp 是「先校验 → `__sched_setscheduler()` → 再持锁应用」，并发修改 clamp 的极端情况下可能出现策略已改而 clamp 应用返回 `-EINVAL` 的半应用窗口；需压测/实机关注。

## 6. 设备巡检基线（2026-12-19 刷入 v4 后）

- 运行中：`4.14.336-Clang14-SUSFS #5 SMP PREEMPT Sat Dec 19 19:55:10 CST 2026`，`boot_a` sha256 `5dfa7338…`；`sys.boot_completed=1`，SELinux Enforcing，`su` 为 `u:r:ksu:s0`。
- KSU：`ksud debug info` → `version: 33355, uapi_version: 5, runtime_mode: built-in`；管理器 `com.rifsxd.ksunext` v3.4.2（33355）。
- SUSFS：`v2.0.0`，9 个特性已启用。
- 稳定性：每次启动 dmesg 有 12 条厂商/配置既有 warning（tee sysfs 重名、`param_sysfs_init`、cfg80211 空 `db.txt`、`/proc/mtk_usb` 重名、充电 i2c 路径的 `rcu_note_context_switch`），`tainted=516`（v3 启动时同样带 W taint）；无 Oops/panic、无 hung task / soft lockup / RCU stall、无 F2FS/ext4/I/O error。
