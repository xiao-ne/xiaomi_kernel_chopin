# Android 13 -> 17 兼容性审计报告

> 2026-12-04 执行更新：已在 `codex/android13-17-unified` 修复构建、panic、BTF、EROFS、AVB、cmdline 和 ramdisk 相关问题，并补上 `init_fatal_reboot_target=normal`。全部分支/镜像基线的复查矩阵见 `docs/all-baselines-audit-android13-17.md`，最终产物与刷机说明见 `docs/a13-a17-unified-build-report.md`。以下内容保留为修复前审计基线。

- 审计日期：2026-12-04
- 设备：Redmi Note 10 Pro（chopin / MT6891Z）
- 仓库：`xiao-ne/xiaomi_kernel_chopin`
- 范围：Android 13 到 17 的版本适配层、构建/打包脚本、defconfig、KernelSU、EROFS/AVB、BTF/BPF 和已有诊断文档
- 说明：本报告覆盖定制适配面和已发现的构建/启动风险，不等同于对 8 万个上游内核文件逐行审计。

## 结论摘要

当前分支链不能直接视为一个统一的 Android 13-17 内核：

1. A13 两个分支声明了 `CONFIG_KSU=y`，但没有可用的 KernelSU 子模块；A13 base 的 `drivers/kernelsu` 只是指向仓库外 `../KernelSU/kernel` 的符号链接。
2. A13 backport、A15、A16、A17 的真实配置仍是 `CONFIG_PANIC_ON_OOPS=y` 和 `CONFIG_PANIC_TIMEOUT=1`，与诊断文档声称的“关闭 oops 重启、timeout=0”相反。
3. A17 的 `CONFIG_DEBUG_INFO_BTF=y` 依赖 pahole，但 BTF 生成失败只打印警告并继续；CI 和本地 `setup_once()` 都没有安装 pahole。
4. EROFS fstab 注入没有 `ENABLE_EROFS_FSTAB` 开关，所有分支都会无条件执行，和文档中的“默认关闭”相反。
5. A15/A16/A17 的 stock boot 适配仍有 AVB 目录条目丢失和 cmdline 修补失败不中止的问题，可能生成“日志成功、实际不可启动”的镜像。

## 版本矩阵

| 分支 | 内核 | KernelSU | panic 配置 | stock boot 适配 | 状态 |
| --- | --- | --- | --- | --- | --- |
| `4.14.186-A13` | 4.14.186 | 配置为 y；`drivers/kernelsu` 是指向 `../KernelSU/kernel` 的链接 | `PANIC_ON_OOPS` 未设置，timeout=1 | 无 | 不能直接作为 KSU 分支使用 |
| `backport-4.14.328-A13` | 4.14.328 | 配置为 y；没有 `drivers/kernelsu` 条目 | panic=y，timeout=1 | 无 | KSU 构建阻塞 |
| `backport-4.14.336-A15-etc` | 4.14.336 | 子模块 `27c191da`（v3.2.0） | panic=y，timeout=1 | 有，但不完整 | 当前工作分支 |
| `backport-4.14.336-A16` | 4.14.336 | 子模块 `27c191da` | panic=y，timeout=1 | 与 A15 完全相同 | `git diff A15 A16` 为空，不是独立验证分支 |
| `backport-4.14.336-A17` | 4.14.336 | 子模块 `625159a`（v3.4.0-legacy） | panic=y，timeout=1 | 有 base 检测、路径修复、CI | 功能最多，但仍有启动/构建风险 |
| `fix/su-any-path` | A13 线 | 子模块 `2bfd698` | panic=y，timeout=1 | 无 | 有 KSU 和 ramdisk 重压修复，但未合并进 A15+ |

## P0 缺陷

### P0-1 A13 分支的 KernelSU 无法从干净仓库构建

受影响：`4.14.186-A13`、`backport-4.14.328-A13`。

证据：

- `4.14.186-A13` 的 `drivers/kernelsu` 是 mode `120000` 的符号链接，内容为 `../KernelSU/kernel`；仓库根目录没有对应的 `KernelSU` 目录。
- `backport-4.14.328-A13` 完全没有 `drivers/kernelsu` 树条目，但 `chopin_defconfig` 仍设置 `CONFIG_KSU=y`。
- `fix/su-any-path` 增加了 `drivers/kernelsu` 子模块（`2bfd698`），但该分支的构建脚本仍是旧的 A13 方案，没有 A15/A16/A17 的 stock boot 适配。

影响：新克隆、CI 或换机恢复后，A13 配置无法读取 `drivers/kernelsu/kernel/Kconfig`，构建会失败。

建议：所有目标分支统一使用 git submodule，固定 KernelSU 提交，并在 README/构建脚本中加入 `git submodule update --init --recursive`。A13 不应继续依赖仓库外符号链接。

### P0-2 panic-on-oops 回归导致日志丢失和重启循环

受影响：`backport-4.14.328-A13`、`backport-4.14.336-A15-etc`、`backport-4.14.336-A16`、`backport-4.14.336-A17`；`4.14.186-A13` 虽然未开 panic-on-oops，但 timeout 仍为 1。

证据：

- A13 backport、A15、A16、A17 的 `chopin_defconfig` 都有 `CONFIG_PANIC_ON_OOPS=y`。
- 上述分支都有 `CONFIG_PANIC_TIMEOUT=1`。
- `docs/boot-diagnosis.md` 声称已经改成 `PANIC_ON_OOPS` 未设置、`PANIC_TIMEOUT=0`，但实际 defconfig 没有对应修改；`build.sh` 也没有在配置阶段关闭它。
- A17 实际解析出的 `.config` 仍为 `CONFIG_PANIC_ON_OOPS=y`、`CONFIG_PANIC_TIMEOUT=1`。

影响：一次 Oops 会在 1 秒内重启，pstore/ramoops 来不及落盘，表现为“能开机概率低、没有日志、无限重启”。这与现有诊断文档描述的历史故障链一致。

建议：在 defconfig 和构建脚本中同时设置 `# CONFIG_PANIC_ON_OOPS is not set`、`CONFIG_PANIC_TIMEOUT=0`，并在构建后检查 `out/.config` 和 `System.map`，防止 `olddefconfig` 再覆盖。

### P0-3 A17 可以在没有 BTF 的情况下“成功”构建

受影响：`backport-4.14.336-A17` 及使用其 CI 的产物。

证据：

- A17 `chopin_defconfig` 第 457 行：`CONFIG_DEBUG_INFO_BTF=y`。
- `scripts/link-vmlinux.sh` 第 404-415 行明确写着 BTF 生成失败不是致命错误，会删除产物并继续构建。
- `.github/workflows/build-kernel.yml` 第 41-46 行没有安装 `dwarves`/`pahole`。
- A17 `build.sh` 的 `setup_once()` 包列表也没有 `dwarves`/`pahole`。
- `docs/android17-bpf-port.md` 声称“必须有 pahole，否则构建直接失败”，与实际脚本相反。

影响：CI 可能产出没有 `/sys/kernel/btf/vmlinux` 的内核；Android 17 的 bpfloader/netd 在早期启动阶段依赖 BTF，可能直接失败或进入重启循环。构建日志只有一条 warning，容易被忽略。

建议：安装 `dwarves`（或固定版本 pahole，文档记录的是 1.25），并在 `CONFIG_DEBUG_INFO_BTF=y` 时把 BTF 生成失败改成致命错误；构建后断言 BTF 节存在，产物包含预期类型数量。

### P0-4 EROFS 注入没有版本开关，和文档默认行为冲突

受影响：所有已审计分支。

证据：

- `build.sh` 中 `add_erofs_to_fstab` 无条件被调用，A13、A15、A16、A17 都没有读取 `ENABLE_EROFS_FSTAB`。
- `docs/boot-diagnosis.md` 声称默认 `ENABLE_EROFS_FSTAB=0`，只有显式设为 1 才注入。
- 文档同时说明 A13 的 ext4 system/vendor 被强插 erofs 且没有 `nofail` 时会 first_stage 挂载失败并循环重启。

影响：把同一个内核包用于 A13 ext4 ROM 时，可能因为错误的 erofs 优先挂载而无法开机；A15/A16/A17 的 ext4 兼容性也没有被可靠验证。

建议：实现显式开关或自动检测实际 ROM 文件系统；只有确认 ROM 使用 erofs 时才注入。保留 ext4 fallback 或为可失败分区加 `nofail`，并在打包日志中打印决策依据。

## P1 缺陷

### P1-1 新增 AVB 公钥缺少父目录条目

受影响：A15、A16、A17 的 stock boot 适配。

证据：

- 当前 `build.sh` 第 337-341 行只把 `first_stage_ramdisk/avb` 下的文件追加到 cpio 名字列表，没有追加 `first_stage_ramdisk/avb` 目录本身。
- 当前 `init/initramfs.c` 第 344 行对普通文件调用 `sys_open()`，不会自动创建缺失的父目录。
- 最小 cpio 实验已确认：只把文件路径交给 `cpio -o`，归档中没有对应目录条目。

影响：原厂 ramdisk 本来没有 `/avb` 目录时，公钥文件会在内核解包阶段被静默跳过；随后 erofs system 的 AVB 校验失败，可能回落到第一屏重启。

建议：在追加文件之前先追加 `first_stage_ramdisk/avb` 目录条目，并递归补齐父目录；打包后真正解包产物，确认目录和三个 q/r/s 公钥都在。

### P1-2 cmdline 修补失败仍然产出成功镜像

受影响：A15、A16、A17。

证据：

- A15/A16 `build.sh` 第 359-360 行使用 `|| echo`，A17 第 392-394 行使用 `|| warn`。
- `scripts/patch_boot_cmdline.py` 对 header v3/v4 返回 0，只打印“跳过”。
- 脚本只处理 header v0-v2 的 header cmdline，不支持 bootconfig/vendor_boot。

影响：header 格式不支持、cmdline 过长或写入失败时，脚本可能返回成功或只被降级成 warning，最终仍 `ok "boot.img"`。缺少 `androidboot.selinux=enforcing` 的包可能无法进入 first stage。

建议：修补失败必须中止打包；增加 header v3/v4、bootconfig、vendor_boot 的处理或明确拒绝；打包后回读 cmdline 做断言。

### P1-3 A13/A15/A16 构建脚本路径不可移植

受影响：`4.14.186-A13`、`backport-4.14.328-A13`、A15、A16、`fix/su-any-path`。

证据：

- 这些分支的 `build.sh` 用 `KERNEL_DIR="$HOME/xiaomi_kernel_chopin"`。
- 当前 WSL 的 `$HOME=/root`，实际仓库在 `/home/xiaomi_kernel_chopin`。
- A17 已改成从 `BASH_SOURCE` 推导源码目录，但该修复没有回移。

影响：在非标准 home 目录、CI checkout、移动仓库后，编译和打包直接找不到源码。

建议：所有分支使用：

```bash
KERNEL_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
```

### P1-4 依赖安装失败仍写入 setup 完成标记

受影响：A13、A15、A16、A17 本地脚本。

证据：

- `setup_once()` 没有 `set -e`，`apt-get install` 失败后仍会继续并执行 `touch "$SETUP_FLAG"`。
- Ubuntu 24.04 默认源没有 `clang-13`；`apt-get install -s clang-13` 直接报 `Unable to locate package`。
- A17 实际 BTF 文档记录使用 Clang 14.0.6 + pahole 1.25，但脚本仍固定 `CLANG_VERSION=13`。

影响：第一次运行可能“安装完成”，第二次跳过安装，随后在编译阶段报 `clang-13: not found` 或 `pahole` 缺失。

建议：安装命令逐个失败即退出；安装后验证每个命令和版本；只在整个工具链验证通过后写标记；明确固定一套实际验证过的 Clang/pahole 组合。

### P1-5 A17 无条件重压 ramdisk

受影响：`backport-4.14.336-A17`。

证据：

- A17 `build.sh` 第 367-383 行无论 fstab/AVB 是否变化都会重新归档 ramdisk。
- A15/A16 旧逻辑有 `_changed` 判断；A17 文档也声称“只在 fstab 真变了才重打包”。

影响：无谓改动 ramdisk 的条目顺序、权限、mtime/xattr，增加“看起来成功但首次启动失败”的风险。

建议：恢复“只在真正修改后重压”的判断；重压后检查条目数量、关键目录和文件、所有者，并解包复验。

### P1-6 fstab erofs 选项替换逻辑基本不生效

受影响：所有含 `add_erofs_to_fstab` 的分支。

证据：

- 当前 `build.sh` 第 229 行使用 `sed "s| ${part} | ${mount} erofs ${opts}|"`。
- fstab 行通常以 `system` 开头，前面没有空格，因此该替换不会匹配。
- 后面的 `ext4 -> erofs` 替换仍会让结果包含 `erofs`，所以第 232 行的 fallback 不会触发。

影响：硬编码的 `avb_keys`、`logical`、`first_stage_mount` 等 erofs 选项没有真正写入；如果原 ext4 行缺少对应选项，生成包可能无法挂载。

建议：用 `awk`/字段解析构造目标行，或明确以原行选项为基础，只替换文件系统字段；对每个分区打印最终行并做 fstab 语法检查。

### P1-7 A17 base 检测策略与文档冲突

受影响：`backport-4.14.336-A17`。

证据：

- `_base_is_stock()` 检测到 `ro.build.type=user` 或 `ro.debuggable=0` 时返回成功，并进入 `adapt_stock=1`。
- A17 `docs/boot-diagnosis.md` 的“底包校验”章节却声称原厂 user 包应当 abort，必须提供 eng/userdebug 底包。
- `_base_ok()` 实际只检查 ramdisk 里的 user 标记，没有检查 cmdline 中的 `androidboot.selinux=enforcing`，但错误信息却称缺这个参数。

影响：用户无法从文档判断 stock boot.img 到底应被适配还是拒绝；`BASE_IMG` 的“安全检查”不会检查它声称检查的 cmdline。

建议：明确两种模式：

1. `STOCK_ADAPT`：允许原厂 user ramdisk，自动补 fstab/AVB/cmdline；
2. `KNOWN_GOOD_BASE`：必须验证 cmdline、ramdisk 结构和启动标记。

同步更新文档、CI 和错误信息。

## P2 缺陷与兼容性风险

### P2-1 KernelSU 管理器版本无法同时覆盖 A13-A17

- A15/A16 的 fallback 是 v3.2.0，KSU 版本约 33131。
- A17 文档记录 v3.4.0-legacy，版本约 33305；管理器必须不高于内核引擎版本。
- 因此同一个管理器版本不能同时满足旧分支和新分支：旧管理器在 A17 会因 app_profile VER 4 失败，新管理器在旧内核会显示 `Kernel update required`。

建议：统一 KSU 子模块和引擎版本，或输出明确的“内核版本 -> 管理器版本”矩阵。

### P2-2 A15 和 A16 内容完全相同

`git diff --stat origin/backport-4.14.336-A15-etc origin/backport-4.14.336-A16` 为空。A16 不是独立适配分支，任何修复都必须重复提交，且目前没有独立 A16 验证证据。

建议：合并为一条主线，或用 patch series/CI matrix 区分 A15/A16。

### P2-3 BPF_EVENTS 配置与构建注释冲突

A15/A16/A17 的 defconfig 都设置 `CONFIG_BPF_EVENTS=y`，但 `build.sh` 注释说该配置已在 Kconfig 中设为 default n，用于避免宏/探针展开不匹配。A17 解析后的 `.config` 也确认 `CONFIG_BPF_EVENTS=y`。

建议：确认 A17 BPF 是否真的需要它；需要则删除误导注释并增加编译验证，不需要则关闭并回归 A17 bpfloader。

### P2-4 Kconfig 中存在字面量 `+` 前缀

`drivers/input/touchscreen/hxchipset/Kconfig` 多个配置项以 `+config`、`+choice` 开头，`defconfig` 解析时产生大量“ignoring unsupported character '+'”和“choice value used outside its choice group”警告。当前 chopin 配置未启用 Himax，所以暂不影响当前启动，但会掩盖真实 Kconfig 错误。

建议：删除这些 `+`，重新跑 `defconfig` 确保 warning 清零。

### P2-5 A17 已知仍未解决的运行时限制

以下来自 A17 文档，不是本次推断：

- A17 DSU 首屏 SurfaceFlinger 可能因 `sys_ptrace` 被拒而 abort，permissive 不能解决，需要 A17 sepolicy。
- `adb remount` 在 user 构建 + dm-verity 下不可用。
- `Restrict shell root to ADB` 内核不支持。
- 宽容模式下 `selinux_hide` 会跳过，隐藏功能不完整。
- A17 stock ramdisk 的完整实机开机仍属于交接记录中的待办/测试缺口。

这些限制意味着“能编译 A17”不等于“A13-A17 全功能可用”。

## 已验证

- 审计开始时当前工作区 `git fsck --full` 通过且工作区干净；本次只新增本报告。
- A17 隔离 worktree 的 `tools/verify_sources.py`：80,267 个跟踪条目，不一致 0，缺失 0。
- A17 `make O=/tmp/... ARCH=arm64 chopin_defconfig` 成功；仍有 Himax Kconfig 和 defconfig override 警告。
- A17 解析后的配置确认：KSU、SUSFS、EROFS、PSI、cgroup controllers 存在；`PANIC_ON_OOPS=y`、`PANIC_TIMEOUT=1`、`DEBUG_INFO_BTF=y`、`BPF_EVENTS=y`、`SECURITY_SELINUX_DEVELOP=y`。
- `bash -n build.sh`、Python 语法检查通过；ShellCheck 没有 error 级问题，但有 quoting/local/cd 类 warning。
- 未进行完整 Image 构建和真机刷机：本机缺 Clang-13、Pahole 和交叉 GCC，且当前 WSL 的 `$HOME` 与仓库路径不匹配。

## 建议修复顺序

1. 统一 KernelSU 子模块和引擎版本，先修复 A13 的 KSU 构建，再统一管理器版本矩阵。
2. 修正所有分支的 panic-on-oops / timeout 配置，并加入构建后断言。
3. 统一构建入口：从脚本目录定位源码、安装并验证 Clang/pahole/交叉 GCC、失败即退出。
4. 重做 stock boot 适配：EROFS 开关、AVB 目录条目、cmdline 硬失败、base 策略、仅变更时重压。
5. 修正 fstab 行构造和 A17 BTF 失败处理。
6. 建立 CI/真机矩阵：A13 ext4、A13 erofs、A15、A16、A17 DSU、A17 stock；每次检查 `/sys/kernel/btf/vmlinux`、fstab、AVB、pstore、KSU 版本和实际开机。

