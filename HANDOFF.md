# HANDOFF — chopin 4.14.336 A17 内核（2026-12-19）

## 当前状态

- 分支：`backport-4.14.336-A17`；主仓库与子模块均已推送到远端（见 `git log -1` 与 `git ls-remote`）。
- 最新源码提交：
  - 主仓库 2026-12-18：`a1f6669b7`（sched/susfs/bpf 审查修复）、`c25c42684`（sus_path_loop、execve 门控、.gitignore）。
  - 子模块 `drivers/kernelsu`：`cbe232f9`（`TIF_PROC_UMOUNTED` 收窄 + `ksu_handle_execveat_ksud_only`），已推送到 `xiao-ne/KernelSU-Next` 的 `legacy`。
  - 本文件所在提交：文档补充（changelog 更新、`docs/susfs-integration-fixes.md`、`AGENTS.md`、`HANDOFF.md`）。
- 构建产物（2026-12-19）：
  - `out/arch/arm64/boot/Image`：`4.14.336-Clang14-SUSFS #5 SMP PREEMPT Sat Dec 19 19:55:10 CST 2026`，45,373,456 B；clang 14.0.6 + GNU ld 2.42；vmlinux 含 `.BTF`；preinit runner 存在；KSU 报 33355 / tag `v3.4.0-legacy`。
  - 已打包 `镜像与固件\HyperOS-V816\MY-Chopin-A17-c14-SUSFS-v4.img`（128 MiB，sha256 `5dfa73380f440596d81e25b22c70b9b1be4f395d229a9e6c6bba2a82e127ba1d`），校验过 kernel/ramdisk/dtb 与 AVB footer。
- 设备（2026-12-19 检查）：
  - adb 在线（`bqh6eiby7hcmjf8x`），**仍运行 2026-12-13 的 v3 镜像**：`4.14.336-Clang14-SUSFS #8 SMP PREEMPT Sun Dec 13 18:46:14 CST 2026`，`boot_a` sha256 `6ec9c217…`。
  - `sys.boot_completed=1`，SELinux Enforcing，`su` → `u:r:ksu:s0`；KSU `ksud debug info`：`version 35236 / uapi 5 / built-in`；管理器 `com.rifsxd.ksunext` v3.4.2（33355）。设备还装着无用的 `com.resukisu.resukisu`。
  - SUSFS v2.0.0，9 个特性启用。
  - 稳定性：dmesg 无 `WARNING|BUG|Oops|Call trace|panic`、无 hung task/soft lockup/RCU stall、无文件系统 I/O 错误；pstore 仅有一次主动重启记录；uptime 3 天 22 小时；load avg 高来自 32 个 D 状态内核线程，CPU 大量 idle。

## 下一步（待用户确认）

1. 与用户约时间刷 `boot_a`：`MY-Chopin-A17-c14-SUSFS-v4.img`（只刷 `boot_a`，回滚镜像 `boot_a_backup_20261212.img`，sha256 `959877d3…`）。
2. 刷后验证：
   - 开机 `sys.boot_completed=1`、`uname -r` = `4.14.336-Clang14-SUSFS`、KSU 管理器识别驱动（内核报 33355 / tag v3.4.0-legacy）。
   - SUSFS 六项：uname、cmdline、sus_path、open_redirect、kstat、sus_map（app 隐藏/伪造，root 直接可见）。
   - **重点回归**：已授权 root 的 App 能否 `su`（先授权再启动；运行中授权后需重启 App 再试）；普通未授权 App 的隐藏是否正常（`ksu_uid_should_umount()` 门控改动）。
   - 新增逻辑：`sus_path_loop` 周期 re-flag 是否生效；SUS_MAP pagemap 跨 VMA 隐藏是否正确；调度/BPF 改动无异常（无 pstore Oops、无回归）。
3. 可选：装 KSU 模块验证 `hide_mnts` / `avc_spoof`；卸载 `com.resukisu.resukisu`；更新相关文档。

## 重要提醒

- 工具链必须 clang-14 + GNU ld（clang-15/LLD-15 起不来）。
- 只刷 `boot_a`；未经用户明确同意不推送到远程（本轮已获用户「继续，并完善仓库」授权完成推送，后续动作仍需确认）。
- 刷机前告知用户预期收益；需要解锁/按键时给单步指令让用户配合。
- 构建/文档细节见 `AGENTS.md`、`docs/kernel-feature-changelog.md`、`docs/susfs-integration-fixes.md`。
