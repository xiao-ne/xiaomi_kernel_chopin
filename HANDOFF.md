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
- 设备（2026-12-19 已刷入 v4）：
  - adb 在线（`bqh6eiby7hcmjf8x`），运行 `4.14.336-Clang14-SUSFS #5 SMP PREEMPT Sat Dec 19 19:55:10 CST 2026`，`boot_a` sha256 `5dfa7338…`（= v4 镜像）；`sys.boot_completed=1`，SELinux Enforcing，`su` → `u:r:ksu:s0`。
  - KSU `ksud debug info`：`version 33355 / uapi 5 / built-in`；管理器 `com.rifsxd.ksunext` v3.4.2（33355）。设备上仍装着无用的 `com.resukisu.resukisu`。
  - SUSFS v2.0.0，9 个特性启用；六项功能（uname/cmdline/sus_path/open_redirect/kstat/sus_map）已用 uid 10999 与 root 对比实测通过，测试后已重启清空规则。
  - 稳定性：启动 dmesg 12 条厂商/配置既有 warning（v3 启动同样带 W taint），无 Oops/panic/hung task/soft lockup/RCU stall/文件系统 I/O 错误。

## 已完成（2026-12-19）

- 已刷入 `boot_a`：`MY-Chopin-A17-c14-SUSFS-v4.img`（sha256 `5dfa7338…`）；`fastboot flash boot_a` 成功，重启 24 s 后 `sys.boot_completed=1`，`boot_a` 回读 sha256 与镜像一致。
- 已验证：`uname -r` = `4.14.336-Clang14-SUSFS`；KSU 33355 / UAPI 5 / built-in；SUSFS 9 特性；uname/cmdline/sus_path/open_redirect/kstat/sus_map 六项功能（app 隐藏/伪造、root 真实）；测试后重启清空规则。

## 仍待办

1. 用真实管理器授权流程验证：已授权 root 的 App 能正常 `su`（先授权再启动；运行中授权后重启 App），普通未授权 App 隐藏不回退。
2. 可选：装 KSU 模块验证 `hide_mnts` / `avc_spoof`；卸载 `com.resukisu.resukisu`。
3. 观察长期稳定性（`sus_path_loop` 5 秒周期 work、调度/BPF 改动无 pstore Oops）。

## 重要提醒

- 工具链必须 clang-14 + GNU ld（clang-15/LLD-15 起不来）。
- 只刷 `boot_a`；未经用户明确同意不推送到远程（本轮已获用户「继续，并完善仓库」授权完成推送，后续动作仍需确认）。
- 刷机前告知用户预期收益；需要解锁/按键时给单步指令让用户配合。
- 构建/文档细节见 `AGENTS.md`、`docs/kernel-feature-changelog.md`、`docs/susfs-integration-fixes.md`。
