# AGENTS.md — chopin 内核仓库协作指南

本仓库是 Redmi Note 10 Pro 5G / POCO X3 GT（**chopin**，MT6891Z）的 Linux 4.14.336 内核树（`backport-4.14.336-A17` 分支），集成 Android 17 BPF 能力、KernelSU-Next（`legacy` 子模块）与 SUSFS v2.0.0，并适配 HyperOS / LineageOS 打包。

## 工作位置

- 源码与构建在 WSL `Ubuntu-24.04`：`/home/xiaone/xiaomi_kernel_chopin`（不要用 Windows 路径直接编译）。
- 子模块：`drivers/kernelsu` → `xiao-ne/KernelSU-Next` 的 `legacy` 分支。
- Windows 侧资料（文档、镜像、打包脚本、adb/fastboot）在 `D:\应用数据\AIAgent\MiMoDeskTop\内核开发\`。临时文件放这里并在用完后清理。

## 工具链与构建（硬约束）

- **必须 clang-14 + GNU ld**（`clang-14`，`aarch64-linux-gnu-ld`，`pahole >= 116`）。**不要用 clang-15 + LLD-15**：chopin 极早期崩溃且 pstore 无内核日志。
- `PATH` 里不要出现 `/opt/binutils238`。
- 优先用 `build.sh`：`CHOPIN_NONINTERACTIVE=1 CHOPIN_SKIP_SETUP=1 CHOPIN_MODE=2 CHOPIN_VERSION=<版本名> bash build.sh`。注意 `build_kernel()` 每次都会 `make mrproper && rm -rf out/`（全量重编）。
- 要保留 `out/` 做增量构建时，按 `build.sh` 同款环境手动 `make O=out ... Image`，并显式传 `KSU_VERSION_OVERRIDE=33355 KSU_VERSION_TAG_OVERRIDE=v3.4.0-legacy`（详见 `docs/susfs-integration-fixes.md` 第 4 节）。**不要漏 `headers_install`**，否则 KernelSU preinit runner 不会编出。
- 构建后必须确认：`out/arch/arm64/boot/Image` 最新、`out/vmlinux` 含 `.BTF`、`out/drivers/kernelsu/kernel/preinit/runner.elf` 存在、日志有 `KernelSU: ./usr/include: preinit enabled`，且 `.config` 满足 `PANIC_TIMEOUT=0`、`PANIC_ON_OOPS` 未开、`DEBUG_INFO_BTF=y`、`KSU=y`、`KSU_MANUAL_HOOK=y`、`KSU_SUSFS=y`。
- 打包 HyperOS boot 镜像用 `镜像与固件/HyperOS-V816/repack_hyperos.py <Image> <输出名>`（模板 `boot_a_backup_20261212.img`，128 MiB）。

## 设备与刷机

- 设备序列号 `bqh6eiby7hcmjf8x`，adb/fastboot 在 `镜像与固件/AxionOS-2.4-chopin/`（`adb.exe` / `fastboot.exe`）。
- **只刷 `boot_a`**，绝不刷其他分区。回滚镜像 `镜像与固件/HyperOS-V816/boot_a_backup_20261212.img`（sha256 `959877d3a286a074608d545a02e009284b74ff54219b6a11d57643e42959b39a`）。
- 流程：`adb -s bqh6eiby7hcmjf8x reboot bootloader` → 等约 12 秒 → `fastboot -s bqh6eiby7hcmjf8x flash boot_a <镜像>` → `fastboot -s bqh6eiby7hcmjf8x reboot`。刷前先和用户确认时间与预期收益。
- 设备有锁屏密码：需要按键/解锁时给单步指令让用户配合，不要假设 `input swipe` 能解锁。
- 验证要点：`sys.boot_completed=1`、`uname -r`、`ksud debug info`、`/data/local/tmp/ksusfs show features`、6 项 SUSFS 功能（uname/cmdline/sus_path/open_redirect/kstat/sus_map）、KSU 管理器识别驱动。
- 崩溃现场先看 `/sys/fs/pstore/console-ramoops`（只有 256KB 尾巴）与当前 `dmesg`。

## Git / 推送约束

- 未经用户明确要求**不 `git push`**；不 `--force`、不改写已推送到远端的历史、不动他人提交。
- 推送顺序：先子模块 `drivers/kernelsu`（`HEAD:refs/heads/legacy`），再主仓库 `backport-4.14.336-A17`，必须 fast-forward。
- 认证只能用 SSH：Windows `C:\Users\xiaone\.ssh\id_ed25519` 临时拷入 WSL（chmod 600）并在用完后删除；`~/.git-credentials` 里的 PAT 只有读权限（403）。
- 不提交 `out/`、`out-*/`、`BakaSU/`、`release/`、`patches/`、`*.log` 等构建/临时产物；`.gitignore` 已覆盖。

## 文档索引

- `docs/kernel-feature-changelog.md` — 按功能线汇总全部改动（先看这个）。
- `docs/susfs-integration-fixes.md` — 2026-12-13 ~ 12-18 的 SUSFS / KernelSU 接入与审查修复、构建方法、待验证项。
- `docs/permissive-persist.md`、`docs/ksu-feature-audit.md`、`docs/android17-bpf-port.md`、`docs/boot-recovery-reboot.md`、`docs/lineageos-adaptation.md`、`docs/a17-vibrator.md` 等专题文档。
- `HANDOFF.md` — 当前状态与下一步交接。
- 根目录 `HANDOFF-chopin-6.6-2026-11-07.md` 是旧 6.6 内核线的历史文档，与当前 4.14 工作无关。
