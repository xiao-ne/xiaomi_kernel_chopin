#!/bin/bash

# ==================== 配置区 ====================
[ -f ~/.bashrc ] && source ~/.bashrc
[ -f ~/.profile ] && source ~/.profile

# 脚本所在目录即源码根：本地 ~/xiaomi_kernel_chopin 与 CI 的 checkout 路径都成立
KERNEL_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# 单一配置：原 chopin_a17_defconfig 已合并进 chopin_defconfig（见该文件末尾的合并说明）
DEFCONFIG="chopin_defconfig"
RELEASE_DIR="$KERNEL_DIR/release"

# Ubuntu 系统交叉编译工具链
CROSS_COMPILE_PATH="aarch64-linux-gnu-"
CROSS_COMPILE_ARM32_PATH="arm-linux-gnueabi-"

KERNEL_VERSION="Clang14"
CLANG_VERSION="14"

# 0 = keep the stock ext4 fstab, 1 = universal fstab (erofs first + ext4 fallback).
ENABLE_EROFS_FSTAB="${ENABLE_EROFS_FSTAB:-1}"
case "$ENABLE_EROFS_FSTAB" in
    0) EROFS_TAG="ext4" ;;
    1) EROFS_TAG="universal" ;;
    *) echo "ENABLE_EROFS_FSTAB must be 0 or 1" >&2; exit 2 ;;
esac

# ==================== 工具函数 ====================
abort() { echo "❌ $1"; exit 1; }
ok() { echo "✅ $1"; }
warn() { echo "⚠️  $1"; }

# ==================== 编译（详细错误日志） ====================
build_kernel() {
    echo "编译内核 (Clang $CLANG_VERSION)..."
    cd "$KERNEL_DIR" || abort "内核目录不存在"
    
    # 获取时间戳
    local log_ts=$(date +%Y%m%d_%H%M%S)
    local full_log="full_${log_ts}.log"
    local error_log="error_${log_ts}.log"
    local detail_log="error_detail_${log_ts}.log"

    # 清理旧的编译产物
    make mrproper 2>/dev/null || true
    rm -rf out/

    # 设置交叉编译环境
    export ARCH=arm64 SUBARCH=arm64
    export CROSS_COMPILE="$CROSS_COMPILE_PATH"
    export CROSS_COMPILE_ARM32="$CROSS_COMPILE_ARM32_PATH"
    export CLANG_TRIPLE=aarch64-linux-gnu-

    # 预生成 uapi asm-generic 包装头 (rm -rf out 后首次 defconfig 需要, 否则 'asm/types.h' not found)
    mkdir -p out/arch/arm64/include/generated/uapi out/arch/arm64/include/generated
    make -f scripts/Makefile.asm-generic src=uapi/asm obj=out/arch/arm64/include/generated/uapi/asm srctree=. SRCARCH=arm64 || abort "uapi asm 包装头生成失败"
    make -f scripts/Makefile.asm-generic src=asm obj=out/arch/arm64/include/generated/asm srctree=. SRCARCH=arm64 || abort "asm 包装头生成失败"

    # 配置内核
    make O=out CC="ccache clang-$CLANG_VERSION" "$DEFCONFIG" || abort "配置失败"

    make O=out olddefconfig 2>/dev/null

    # 注入自定义内核版本后缀
    if [ -n "$KERNEL_VERSION" ]; then
        sed -i "s/CONFIG_LOCALVERSION=.*/CONFIG_LOCALVERSION=\"-${KERNEL_VERSION}\"/" out/.config
        make O=out olddefconfig 2>/dev/null
    fi

    # The vendor defconfig names Android-prefixed binutils, but this build
    # environment installs the Debian GNU cross toolchain.  Keep the
    # defconfig from overriding CROSS_COMPILE and causing a missing
    # aarch64-linux-android-ld error.
    sed -i 's/^CONFIG_CROSS_COMPILE=.*/CONFIG_CROSS_COMPILE="aarch64-linux-gnu-"/' out/.config
    sed -i 's/^CONFIG_CROSS_COMPILE_ARM32=.*/CONFIG_CROSS_COMPILE_ARM32="arm-linux-gnueabi-"/' out/.config
    make O=out olddefconfig 2>/dev/null
    grep -qx 'CONFIG_CROSS_COMPILE="aarch64-linux-gnu-"' out/.config \
        || abort "无法设置 ARM64 交叉编译器前缀"

    # ========== 关键配置硬校验（fail loudly，绝不带病出包） ==========
    # 缺源文件的驱动（MT8168/MT8183 时钟、MT8183 pinctrl、AEE ipanic）和
    # panic-on-oops 的关闭现在都由 chopin_defconfig 负责（"is not set" 行），
    # 这里只做断言。旧版本用 sed 硬改 out/.config，那几条早已是死代码：
    # 2026-12-12 干净 defconfig 实测，这几个符号要么不满足依赖根本不存在，
    # 要么已被 defconfig 行压住 —— 再 sed 只是掩盖问题。
    local config="out/.config"
    if [ -f "$config" ]; then
        ! grep -qx 'CONFIG_PANIC_ON_OOPS=y' "$config" \
            || abort "CONFIG_PANIC_ON_OOPS 被打开了（关机路径需要 oops 不 panic）"
        grep -qx 'CONFIG_PANIC_TIMEOUT=0' "$config" \
            || abort "配置缺少 CONFIG_PANIC_TIMEOUT=0"
        ! grep -qE '^CONFIG_COMMON_CLK_MT8168=y|^CONFIG_COMMON_CLK_MT8183=y|^CONFIG_PINCTRL_MT8183=y' "$config" \
            || abort "缺源文件的 MT81xx 时钟/pinctrl 驱动被打开了，编译必失败"
        ! grep -qx 'CONFIG_MTK_AEE_IPANIC=y' "$config" \
            || abort "MTK_AEE_IPANIC 被打开了（缺源文件）"
        grep -qx 'CONFIG_DEBUG_INFO_BTF=y' "$config" \
            || abort "配置缺少 CONFIG_DEBUG_INFO_BTF=y"
        grep -qx 'CONFIG_KSU=y' "$config" \
            || abort "配置缺少 CONFIG_KSU=y"
        echo "  关键配置校验通过（panic/oops、缺源驱动、BTF、KSU）"
    fi

    # ========== 安装 UAPI 头到 out/usr/include ==========
    # KernelSU-Next 的 preinit runner 需要 $(objtree)/usr/include/linux/unistd.h
    # 才能编出来（drivers/kernelsu/kernel/Kbuild 里检查这个路径）。4.14 内核没有
    # CONFIG_HEADERS_INSTALL 选项，但 Makefile 里 INSTALL_HDR_PATH 默认就是
    # $(objtree)/usr，所以手动跑一次 headers_install 把头装到 out/usr/include。
    # 缺这一步的话 preinit 被禁用 → /data/adb/ksu/init 不生成 → 模块永远不挂载。
    make O=out ARCH=arm64 CC="ccache clang-$CLANG_VERSION" headers_install \
        || abort "UAPI 头安装失败（preinit runner 无法编译）"
    [ -f out/usr/include/linux/unistd.h ] \
        || abort "out/usr/include/linux/unistd.h 未生成，preinit 无法启用"
    ok "UAPI 头已安装: out/usr/include（preinit runner 可编译）"

    command -v "clang-$CLANG_VERSION" >/dev/null 2>&1 \
        || abort "缺少 clang-$CLANG_VERSION，请先安装工具链"
    command -v pahole >/dev/null 2>&1 \
        || abort "缺少 pahole，A17 BTF 构建不能继续"
    local pahole_ver
    pahole_ver=$(sh scripts/pahole-version.sh pahole) || abort "无法读取 pahole 版本"
    if [ -z "$pahole_ver" ] || [ "$pahole_ver" -lt 116 ]; then
        abort "pahole 版本过低：$pahole_ver，至少需要 116"
    fi
    ok "BTF 工具链: pahole $pahole_ver"

    # 管理器按 versionCode 配对，v3.4.2 是 33355。子模块按 30000+提交数+289 只算出
    # 33331（fork 的提交数比管理器仓库少），对不上，所以固定报 33355：legacy 这份
    # 已经带着 v3.4.2 的全部 backport，报这个数不算虚报，上游 Kbuild 留 OVERRIDE
    # 正是给这种 commit count 对不上 tag 的场合用的。管理器升级时这行要跟着改。
    local ksu_args="KSU_VERSION_OVERRIDE=33355 KSU_VERSION_TAG_OVERRIDE=v3.4.0-legacy"
    ok "KernelSU-Next 报 33355（v3.4.2 的 versionCode）"

    # 编译并保存完整日志（后台），同时实时显示错误
    echo "开始编译..."
    echo "📝 完整日志: $full_log"
    echo "📝 错误日志: $error_log"
    echo "📝 详细分析: $detail_log"
    
    # 编译并保存所有输出
    make O=out -j"${JOBS:-$(nproc)}" CC="ccache clang-$CLANG_VERSION" KCFLAGS="-w" $ksu_args Image 2>&1 | tee "$full_log"
    
    # 检查编译结果
    if [ ${PIPESTATUS[0]} -ne 0 ]; then
        # 提取错误和上下文
        echo "========================================" > "$detail_log"
        echo "编译错误详细分析" >> "$detail_log"
        echo "时间: $(date)" >> "$detail_log"
        echo "========================================" >> "$detail_log"
        echo "" >> "$detail_log"
        
        # 1. 提取所有错误行（带行号）
        echo "【错误列表】" >> "$detail_log"
        grep -n -E "(error:|Error:|ERROR:|undefined reference|failed:|致命错误)" "$full_log" >> "$detail_log"
        echo "" >> "$detail_log"
        
        # 2. 提取错误上下文（前后3行）
        echo "【错误上下文（前后3行）】" >> "$detail_log"
        grep -B3 -A3 -E "(error:|Error:|ERROR:|undefined reference|failed:|致命错误)" "$full_log" >> "$detail_log"
        echo "" >> "$detail_log"
        
        # 3. 提取未定义符号（链接错误）
        echo "【未定义符号】" >> "$detail_log"
        grep -E "undefined reference to" "$full_log" | sort -u >> "$detail_log"
        echo "" >> "$detail_log"
        
        # 4. 提取警告（可选，帮助诊断）
        echo "【相关警告】" >> "$detail_log"
        grep -E "(warning:|deprecated:|note:)" "$full_log" | head -50 >> "$detail_log"
        echo "" >> "$detail_log"
        
        # 5. 统计错误类型
        echo "【错误统计】" >> "$detail_log"
        local err_count=$(grep -c "error:" "$full_log" 2>/dev/null || echo 0)
        local undef_count=$(grep -c "undefined reference" "$full_log" 2>/dev/null || echo 0)
        local link_err=$(grep -c "ld:" "$full_log" 2>/dev/null || echo 0)
        echo "总错误数: $err_count" >> "$detail_log"
        echo "未定义符号: $undef_count" >> "$detail_log"
        echo "链接错误: $link_err" >> "$detail_log"
        echo "" >> "$detail_log"
        
        # 6. 提取第一个错误（往往最关键）
        echo "【首个错误】" >> "$detail_log"
        grep -m1 -B5 -A5 "error:" "$full_log" >> "$detail_log"
        echo "" >> "$detail_log"
        
        # 7. 提供修复建议
        echo "【修复建议】" >> "$detail_log"
        if grep -q "undefined reference to .*vfs_mkobj" "$full_log"; then
            echo "⚠️  vfs_mkobj 未定义 - 可能缺少相关头文件或内核版本不兼容" >> "$detail_log"
            echo "   修复: 确认 fs/ 目录代码完整，或检查 CONFIG_DEBUG_FS 是否开启" >> "$detail_log"
        fi
        if grep -q "undefined reference to .*bpf_ktime_get_boot_ns_proto" "$full_log"; then
            echo "⚠️  BPF 时间函数未定义 - 需要从 5.4+ 内核 backport bpf_ktime_get_boot_ns 到 4.14" >> "$detail_log"
            echo "   修复: 在 kernel/bpf/helpers.c 中添加 bpf_ktime_get_boot_ns 实现" >> "$detail_log"
        fi
        if grep -q "relocation R_AARCH64" "$full_log"; then
            echo "⚠️  重定位错误 - 可能是编译选项问题或工具链不匹配" >> "$detail_log"
            echo "   尝试: 更新交叉编译工具链或添加 -fPIC 编译选项" >> "$detail_log"
        fi
        if grep -q "No such file or directory" "$full_log"; then
            echo "⚠️  缺少头文件 - 检查内核源码是否完整" >> "$detail_log"
            echo "   尝试: 重新下载或同步内核源码" >> "$detail_log"
        fi
        echo "" >> "$detail_log"
        
        # 8. 显示错误摘要
        echo ""
        echo "==================== 错误摘要 ===================="
        echo ""
        echo "📊 统计: 错误 $err_count | 未定义符号 $undef_count | 链接错误 $link_err"
        echo ""
        echo "🔴 关键错误（前5个）:"
        grep -E "error:|undefined reference" "$full_log" | head -5
        echo ""
        echo "💡 查看详细分析: $detail_log"
        echo "📄 完整日志: $full_log"
        echo "=================================================="
        
        # 同时保存错误行到单独文件
        grep -E "(error:|Error:|ERROR:|undefined reference|failed:|致命错误)" "$full_log" > "$error_log"
        
        abort "编译失败"
    fi
    
    [ -s out/arch/arm64/boot/Image ] || abort "没有生成 out/arch/arm64/boot/Image"
    [ -s out/vmlinux ] || abort "没有生成 out/vmlinux，无法验证 BTF"
    readelf -S out/vmlinux 2>/dev/null | grep '\.BTF' >/dev/null \
        || abort "out/vmlinux 缺少 .BTF，A17 bpfloader 会失败"
    ok "编译成功，BTF 已生成"

    # ========== 校验 preinit runner 真的编进去了 ==========
    # preinit 被禁用时内核不会在 init 早期跑 ksud 的 preinit 阶段，
    # /data/adb/ksu/init 不生成 → 模块永远不挂载（ksud module list 里
    # mount 一直是 false）。这属于静默失效，必须在打包前拦住。
    if grep -q "preinit disabled" "$full_log"; then
        abort "KernelSU preinit 被禁用（构建日志有 'preinit disabled'），模块将无法挂载"
    fi
    [ -s out/drivers/kernelsu/kernel/preinit/runner.elf ] \
        || abort "preinit runner.elf 未生成，KernelSU preinit 未启用"
    if grep -q "preinit enabled" "$full_log"; then
        ok "KernelSU preinit 已启用（runner.elf 已编入内核）"
    else
        warn "构建日志未出现 'preinit enabled'，请人工确认 preinit 状态"
    fi
}

# ==================== WLAN 模块（recovery 加载用） ====================
# 正常开机走内核内建的 WLAN 驱动；recovery 没有厂商启动序列，需要把
# 驱动和它的字符设备作为 .ko 载入。CONFIG_MODVERSIONS=y 要求这些模块
# 与内核同树同配置、同一次构建产出（CRC 来自同一份 Module.symvers），
# 所以必须在 build_kernel 之后、同一个 out/ 里编。
build_wlan_modules() {
    echo "编译 WLAN 模块（recovery 加载用）..."
    cd "$KERNEL_DIR" || abort "内核目录不存在"

    local ko_chrdev="out/drivers/misc/mediatek/connectivity/wlan/adaptor/wmt_chrdev_wifi.ko"
    local ko_driver="out/drivers/misc/mediatek/connectivity/wlan/core/gen4m/wlan_drv_gen4m.ko"

    [ -s out/Module.symvers ] \
        || abort "out/Module.symvers 缺失 —— 先完整编译内核（菜单 2）再编模块"

    # CC 必须作为 make 命令行参数传：Makefile 的 'CC = $(CROSS_COMPILE)gcc'
    # 会覆盖环境变量，只有命令行优先级能压住（否则走 gcc 4.9 直接报 too old）
    env ARCH=arm64 SUBARCH=arm64 \
        CROSS_COMPILE="$CROSS_COMPILE_PATH" \
        CROSS_COMPILE_ARM32="$CROSS_COMPILE_ARM32_PATH" \
        make O=out -j"${JOBS:-$(nproc)}" \
            CC="ccache clang-$CLANG_VERSION" KCFLAGS="-w" \
            M=drivers/misc/mediatek/connectivity \
            WLAN_DRV_MODULES=1 modules 2>&1 | tail -40
    [ "${PIPESTATUS[0]}" -eq 0 ] || abort "WLAN 模块编译失败"

    [ -s "$ko_chrdev" ] || abort "没有产物: $ko_chrdev"
    [ -s "$ko_driver" ] || abort "没有产物: $ko_driver"

    # vermagic 与本次内核必须一致，宁可报错也不产出加载不了的模块
    local krel vermagic
    krel=$(cat out/include/config/kernel.release 2>/dev/null) \
        || abort "读不到 out/include/config/kernel.release"
    vermagic=$(modinfo -F vermagic "$ko_driver" 2>/dev/null | awk '{print $1}')
    [ "$vermagic" = "$krel" ] \
        || abort "模块 vermagic($vermagic) 与内核($krel) 不一致"

    local ko_dir="$RELEASE_DIR/wlan-modules"
    rm -rf "$ko_dir"
    mkdir -p "$ko_dir"
    cp "$ko_chrdev" "$ko_driver" "$ko_dir/" || abort "复制 WLAN 模块失败"
    # recovery 镜像体积：只去调试段，modversions/符号表必须保留
    if command -v aarch64-linux-gnu-strip >/dev/null 2>&1; then
        aarch64-linux-gnu-strip --strip-debug "$ko_dir"/*.ko \
            || abort "strip WLAN 模块失败"
        [ "$(modinfo -F vermagic "$ko_dir/wlan_drv_gen4m.ko" 2>/dev/null | awk '{print $1}')" = "$krel" ] \
            || abort "strip 后 vermagic 变化"
    else
        warn "缺少 aarch64-linux-gnu-strip，保留调试段（recovery 镜像会变大）"
    fi
    printf 'wmt_chrdev_wifi.ko:\nwlan_drv_gen4m.ko: wmt_chrdev_wifi.ko\n' > "$ko_dir/modules.dep"
    ok "WLAN 模块: $ko_dir ($(ls "$ko_dir" | tr '\n' ' ')) vermagic=$vermagic"
}


# ==================== EROFS fstab 检测与修复 ====================
# 检查 ramdisk 中的 fstab 是否有 erofs 条目，没有就添加
# erofs 条目必须在 ext4 之前（否则会 bootloop）
add_erofs_to_fstab() {
    local fstab_file="$1"
    [ -f "$fstab_file" ] || return 0
    [ "${ENABLE_EROFS_FSTAB:-0}" = "1" ] || return 0

    # 跳过没有 ext4 条目的 fstab（如 fstab.tuna）
    grep -qE "^(system|vendor|product|mi_ext|system_ext) .* ext4" "$fstab_file" 2>/dev/null || return 0

    echo "  🔧 检查 fstab: $(basename "$fstab_file")"

    local tmp_fstab="${fstab_file}.tmp"
    cp "$fstab_file" "$tmp_fstab"

    # 定义需要添加 erofs 的分区及其对应的 ext4 行匹配模式
    # 格式: "分区名|挂载点|erofs选项|匹配的ext4行关键词"
    local partitions=(
        "system|/system|ro wait,slotselect,avb=vbmeta_system,logical,first_stage_mount,avb_keys=/avb/q-gsi.avbpubkey:/avb/r-gsi.avbpubkey:/avb/s-gsi.avbpubkey,nofail|^system .* ext4"
        "vendor|/vendor|ro wait,slotselect,avb,logical,first_stage_mount,nofail|^vendor .* ext4"
        "product|/product|ro wait,slotselect,avb,logical,first_stage_mount,nofail|^product .* ext4"
        "mi_ext|/mnt/vendor/mi_ext|ro wait,slotselect,avb=vbmeta,logical,first_stage_mount,nofail|^mi_ext .* ext4"
        "system_ext|/system_ext|ro wait,avb,logical,first_stage_mount,slotselect,nofail|^system_ext .* ext4"
    )

    local modified=0
    for entry in "${partitions[@]}"; do
        IFS='|' read -r part mount opts _ <<< "$entry"

        # 检查该分区是否已有 erofs 条目
        if grep -q "^${part} .* erofs" "$tmp_fstab" 2>/dev/null; then
            continue
        fi

        # 查找对应的 ext4 行
        local ext4_line
        ext4_line=$(awk -v p="$part" '$1 == p && $3 == "ext4" { print; exit }' "$tmp_fstab")
        if [ -z "$ext4_line" ]; then
            continue
        fi

        # 保留原 ext4 选项，替换文件系统字段，并合并缺失的 erofs 选项。
        local erofs_line
        erofs_line=$(printf '%s\n' "$ext4_line" | awk -v mnt="$mount" -v extra="$opts" '
            {
                $2 = mnt;
                $3 = "erofs";
                n = split(extra, a, /[ ,]+/);
                for (i = 1; i <= n; i++) {
                    if (a[i] == "" || a[i] == "ro")
                        continue;
                    if (a[i] == "avb" && $5 ~ /(^|,)avb(=|,|$)/)
                        continue;
                    if (a[i] ~ /^avb_keys=/ && $5 ~ /(^|,)avb_keys=/)
                        continue;
                    if (index("," $5 ",", "," a[i] ",") == 0)
                        $5 = $5 (length($5) ? "," : "") a[i];
                }
                print;
            }')
        [ -n "$erofs_line" ] || return 1

        # 用 awk 插入到该分区第一条 ext4 行之前，避免 sed 对特殊字符的解释。
        local tmp_out="${tmp_fstab}.new"
        awk -v p="$part" -v line="$erofs_line" '
            $1 == p && $3 == "ext4" && !done {
                print line;
                done = 1;
            }
            { print }
        ' "$tmp_fstab" > "$tmp_out" || { rm -f "$tmp_out"; return 1; }
        mv -f "$tmp_out" "$tmp_fstab" || return 1
        modified=1
        echo "    + ${part}: ${erofs_line}"
    done

    if [ "$modified" -eq 1 ]; then
        cp "$tmp_fstab" "$fstab_file" || { rm -f "$tmp_fstab"; return 1; }
        echo "  ✅ fstab 修复完成"
    else
        echo "  ℹ️  fstab 已包含 erofs，无需修改"
    fi
    rm -f "$tmp_fstab"
}

# LOS 打包复验：ramdisk、dtb、cmdline 必须与底包逐字节一致，内核必须已经换掉。
# 这是给“只换内核”模式兜底的 —— 这类脚本补丁只有重跑并解包复验产物才算验证过。
_verify_los_repack() {
    local base="$1" out="$2"
    local mb="$KERNEL_DIR/boot/magiskboot"
    [ -x "$mb" ] || { echo "❌ 复验：缺少可执行的 $mb"; return 1; }

    local w1 w2 rc=0 f info1 info2 cmd1 cmd2
    w1=$(mktemp -d) || return 1
    w2=$(mktemp -d) || { rm -rf "$w1"; return 1; }
    info1=$( cd "$w1" && "$mb" unpack "$base" 2>&1 ) \
        || { echo "❌ 复验：底包解包失败"; rm -rf "$w1" "$w2"; return 1; }
    info2=$( cd "$w2" && "$mb" unpack "$out" 2>&1 ) \
        || { echo "❌ 复验：产物解包失败"; rm -rf "$w1" "$w2"; return 1; }

    for f in ramdisk.cpio dtb; do
        if [ -f "$w1/$f" ] || [ -f "$w2/$f" ]; then
            if ! cmp -s "$w1/$f" "$w2/$f" 2>/dev/null; then
                echo "❌ 复验：$f 与底包不一致"
                rc=1
            fi
        fi
    done

    # header v2 的 cmdline 内嵌在 boot header 里，magiskboot 不会落成 cmdline 文件，
    # 只能从 unpack 的信息输出里解析。不比对就等于漏掉“只换内核”最关键的一条。
    cmd1=$(printf '%s\n' "$info1" | sed -n 's/^CMDLINE *\[\(.*\)\]$/\1/p' | head -1)
    cmd2=$(printf '%s\n' "$info2" | sed -n 's/^CMDLINE *\[\(.*\)\]$/\1/p' | head -1)
    if [ "$cmd1" != "$cmd2" ]; then
        echo "❌ 复验：cmdline 与底包不一致"
        echo "    底包: [$cmd1]"
        echo "    产物: [$cmd2]"
        rc=1
    fi
    if [ -f "$w1/kernel" ] && [ -f "$w2/kernel" ] && cmp -s "$w1/kernel" "$w2/kernel"; then
        echo "❌ 复验：产物内核与底包完全相同（Image 没有被替换）"
        rc=1
    fi

    rm -rf "$w1" "$w2"
    if [ "$rc" -eq 0 ]; then
        echo "  ✅ 复验：ramdisk/dtb/cmdline 与底包逐字节一致，内核已替换"
    fi
    return $rc
}

# 在 fstab 行的 avb_keys= 列表末尾追加一把公钥（按行幂等，保留文件权限）。
# avb_keys 是冒号分隔列表；fs_mgr 会按顺序尝试每把钥匙，追加 testkey 不会影响
# 原有 q/r/s GSI 公钥的校验路径。
add_avb_key_ref() {
    local fstab_file="$1" key_name="$2" tmp
    tmp=$(mktemp) || return 1
    awk -v key="$key_name" '
        # 注释行不注入（grep -q avb_keys= 也会命中注释里的示例）
        $0 ~ /^[[:space:]]*#/ { print; next }
        {
            if ($0 ~ /avb_keys=/ && index($0, "/avb/" key) == 0) {
                match($0, /avb_keys=[^, ]*/)
                value = substr($0, RSTART, RLENGTH)
                sep = (substr(value, length(value)) == "=") ? "" : ":"
                $0 = substr($0, 1, RSTART + RLENGTH - 1) sep "/avb/" key substr($0, RSTART + RLENGTH)
            }
            print
        }
    ' "$fstab_file" > "$tmp" || { rm -f "$tmp"; return 1; }
    cat "$tmp" > "$fstab_file" || { rm -f "$tmp"; return 1; }
    rm -f "$tmp"
}

pack_img() {
    local img_dir="$KERNEL_DIR/out/arch/arm64/boot"
    local boot_dir="$KERNEL_DIR/boot"
    local tmp="$boot_dir/tmp_$$"
    local ts=$(date +%Y%m%d_%H%M%S)

    cd "$boot_dir" || abort "boot目录不存在"
    # 清掉上次异常退出留下的 tmp_* 残留（abort 不会走末尾的清理）
    rm -rf "$boot_dir"/tmp_* 2>/dev/null
    rm -rf "$tmp" && mkdir "$tmp" && cd "$tmp"

    # ========== 底包选择与校验 ==========
    # 原厂 user ramdisk 可以作为底包：下面的适配逻辑会补 AVB 公钥、可选 erofs
    # 条目和 androidboot.selinux。BASE_IMG 可指向 stock boot.img 或已验证底包。
    local base_img="${BASE_IMG:-$boot_dir/boot.img}"
    local adapt_stock=0
    # SKYWARD_BASE：用一份已经打好的 Skyward 镜像当底包 —— 它的 ramdisk 与
    # cmdline 原样保留，只把内核换成这次编出来的 Image。fstab/AVB 适配和
    # selinux=enforcing 的修补都不做，那些正是 Skyward 镜像里已经定好的。
    local skyward_mode=0
    if [ -n "${SKYWARD_BASE:-}" ]; then
        base_img="$SKYWARD_BASE"
        skyward_mode=1
    fi
    # LOS_BASE：LineageOS 原版 boot.img（chopin LOS 23.2 port）。语义与 Skyward
    # 相同 —— ramdisk/cmdline/dtb 全部沿用底包，只换内核；但额外保证：
    #   1) 不做 stock 模式的 fstab/AVB/selinux 修补（LOS ramdisk 自带 erofs 行
    #      和 q/r/s AVB 公钥，再补会重复/改错）；
    #   2) 不把 out/ 下的 dtb/dtbo 覆盖进 boot.img（LOS 的 dtb 来自它自己内核树，
    #      和设备上其它分区/固件配套）。
    local los_mode=0
    if [ -n "${LOS_BASE:-}" ]; then
        [ -f "$LOS_BASE" ] || abort "LOS_BASE=$LOS_BASE 不存在"
        [ "$skyward_mode" = "1" ] && warn "同时设置了 LOS_BASE 与 SKYWARD_BASE，按 LOS 模式处理"
        base_img="$LOS_BASE"
        los_mode=1
        skyward_mode=0
    fi
    # _base_is_stock：0 = 原厂 user ramdisk（进入适配模式），1 = 其他镜像。
    _base_is_stock() {
        local _img="$1" _work _rc=1
        [ -f "$_img" ] || return 1
        _work=$(mktemp -d) || return 1
        ( cd "$_work" && "$boot_dir/magiskboot" unpack "$_img" >/dev/null 2>&1 ) \
            || { rm -rf "$_work"; return 1; }
        if [ -f "$_work/ramdisk.cpio" ]; then
            if zcat -f "$_work/ramdisk.cpio" 2>/dev/null | strings -a \
                 | grep -qE 'ro\.build\.type=user|ro\.debuggable=0'; then
                _rc=0
            fi
        fi
        rm -rf "$_work"
        return $_rc
    }
    _base_ok() {
        local _img="$1" _work
        [ -f "$_img" ] || return 1
        _work=$(mktemp -d) || return 1
        ( cd "$_work" && "$boot_dir/magiskboot" unpack "$_img" >/dev/null 2>&1 ) \
            || { rm -rf "$_work"; return 1; }
        [ -f "$_work/ramdisk.cpio" ] || { rm -rf "$_work"; return 1; }
        rm -rf "$_work"
        return 0
    }
    if [ "$los_mode" = "1" ]; then
        _base_ok "$base_img" || abort "LOS_BASE=$base_img 不是可解包的 boot image（LOS 的 boot.img 必须带 ramdisk）"
        ok "LOS 模式：ramdisk/cmdline/dtb 全部取自 $base_img，只替换内核"
    elif [ "$skyward_mode" = "1" ]; then
        _base_ok "$base_img" || abort "SKYWARD_BASE=$base_img 不是可解包的 boot image"
        ok "Skyward 模式：ramdisk 与 cmdline 取自 $base_img，只替换内核"
    elif [ "${FORCE_BASE_IMG:-0}" = "1" ]; then
        warn "FORCE_BASE_IMG=1：跳过底包安全检查（仅对已验证底包使用）"
    elif _base_is_stock "$base_img"; then
        adapt_stock=1
        warn "底包是原厂 user ramdisk → 进入 stock 适配模式（补 AVB / 可选 erofs / cmdline）"
    elif ! _base_ok "$base_img"; then
        if [ -n "${BASE_IMG:-}" ]; then
            abort "BASE_IMG=$base_img 不是可解包的 Android boot image"
        fi
        warn "boot/boot.img 无法作为底包，自动寻找可用镜像"
        local cand
        for cand in "$boot_dir/boot.img.good" \
                    $(ls -t "$RELEASE_DIR"/boot-*.img 2>/dev/null); do
            if _base_ok "$cand"; then base_img="$cand"; break; fi
        done
        _base_ok "$base_img" || abort "找不到可解包底包：把 boot.img 放回 boot/boot.img，或 export BASE_IMG=/path/to/img"
    fi
    ok "底包: $base_img (EROFS=$ENABLE_EROFS_FSTAB)"

    ../magiskboot unpack "$base_img" || abort "解包失败"
    # 没编过就打包会静默用底包自带内核出包 —— 宁可报错（cp 失败时 kernel 会残留
    # 底包内核，repack 照样成功，跟空 ramdisk 那两只虫同一个模式）
    [ -s "$img_dir/Image" ] \
        || abort "out/arch/arm64/boot/Image 不存在或为空 —— 先编译（菜单 1/2）再打包"
    [ -f "$img_dir/Image.gz" ] && cp "$img_dir/Image.gz" kernel || cp "$img_dir/Image" kernel
    if [ "$los_mode" = "1" ]; then
        echo "  ℹ️  LOS 模式保留底包 dtb/dtbo，不拷贝 out/ 下的设备树"
    else
        [ -f "$img_dir/dtb" ] && cp "$img_dir/dtb" .
        [ -f "$img_dir/dtbo.img" ] && cp "$img_dir/dtbo.img" .
    fi

    # 显示 kernel 版本串（打包前最后确认，防 out/ 被别的构建污染刷错内核）
    local _kver _krel
    if file kernel | grep -q "gzip"; then
        _kver=$(zcat kernel 2>/dev/null | strings -a | grep -m1 "Linux version")
    else
        _kver=$(strings -a kernel | grep -m1 "Linux version")
    fi
    [ -n "$_kver" ] || abort "读不出内核版本串，Image 可能损坏 —— 重新编译"
    _krel=$(cat "$KERNEL_DIR/out/include/config/kernel.release" 2>/dev/null)
    [ -n "$_krel" ] || abort "读不到 out/include/config/kernel.release —— out/ 不完整，重新编译"
    printf '%s\n' "$_kver" | grep -qF "$_krel" \
        || abort "内核版本串与 kernel.release($_krel) 不一致 —— out/ 可能被旧构建污染"
    echo "🔍 kernel 版本: ${_kver:-未知}"

    # ========== ramdisk fstab / AVB 适配 ==========
    echo "🔍 检查 ramdisk：EROFS=${ENABLE_EROFS_FSTAB}，底包适配=${adapt_stock}"
    if [ "$skyward_mode" = "0" ] && [ "$los_mode" = "0" ] && [ -f ramdisk.cpio ]; then
        local rd_cpio="$PWD/ramdisk.cpio"
        local rd_tmp="$PWD/_rd_fix$$"
        local rd_ref="$PWD/_rd_ref$$"
        local _ff _f _b _k _nd _nf _keys _missing _need_avb _changed _entries
        rm -rf "$rd_tmp" "$rd_ref"
        mkdir -p "$rd_tmp" "$rd_ref/first_stage_ramdisk"
        ( cd "$rd_tmp" && cpio -idm --quiet --no-absolute-filenames < "$rd_cpio" ) \
            || abort "ramdisk 解包失败（cpio -idm 退出异常）"

        # 备份原始 fstab，后面只在内容真正变化时重压 ramdisk。
        for _ff in "$rd_tmp"/first_stage_ramdisk/fstab.*; do
            [ -f "$_ff" ] && cp -a "$_ff" "$rd_ref/first_stage_ramdisk/"
        done

        _changed=0
        if [ "$ENABLE_EROFS_FSTAB" = "1" ]; then
            for _ff in "$rd_tmp"/first_stage_ramdisk/fstab.*; do
                [ -f "$_ff" ] || continue
                add_erofs_to_fstab "$_ff" || abort "fstab erofs 注入失败: $_ff"
            done
        else
            echo "ℹ️ 保持原始 ext4 fstab（ENABLE_EROFS_FSTAB=0）"
        fi

        # 在 fstab 最终内容上检查 AVB 引用，避免 erofs 行新增 avb_keys 后漏拷贝公钥。
        _need_avb=0
        for _ff in "$rd_tmp"/first_stage_ramdisk/fstab.*; do
            [ -f "$_ff" ] && grep -q 'avb_keys=' "$_ff" && _need_avb=1
        done
        if [ "$_need_avb" = "1" ]; then
            # 公钥来源：scripts/avb_keys（q/r/s GSI + aosp-testkey）或 boot/avb_keys。
            # aosp-testkey 是 LineageOS/AOSP test-keys GSI 的 AVB 公钥（RSA2048），
            # DSU 装 Android 17 LineageOS 24 GSI 时必须能验过这把钥匙。
            _keys=""
            if ls "$KERNEL_DIR/scripts/avb_keys"/*.avbpubkey >/dev/null 2>&1; then
                _keys="$KERNEL_DIR/scripts/avb_keys"
            elif ls "$boot_dir/avb_keys"/*.avbpubkey >/dev/null 2>&1; then
                _keys="$boot_dir/avb_keys"
            fi
            if [ -n "$_keys" ]; then
                _missing=0
                for _f in "$_keys"/*.avbpubkey; do
                    _k=$(basename "$_f")
                    [ -s "$rd_tmp/first_stage_ramdisk/avb/$_k" ] || _missing=1
                done
                if [ "$_missing" = "1" ]; then
                    mkdir -p "$rd_tmp/first_stage_ramdisk/avb"
                    cp -f "$_keys"/*.avbpubkey "$rd_tmp/first_stage_ramdisk/avb/" \
                        || abort "复制 AVB 公钥失败"
                    _changed=1
                fi
                for _f in "$_keys"/*.avbpubkey; do
                    _k=$(basename "$_f")
                    [ -s "$rd_tmp/first_stage_ramdisk/avb/$_k" ] \
                        || abort "AVB 公钥不完整: $_k"
                done

                # 确保每条 avb_keys= 都引用全部公钥（erofs 行是注入时从 ext4 行
                # 复制的，所以这一步必须放在 erofs 注入之后、变更比对之前）。
                for _ff in "$rd_tmp"/first_stage_ramdisk/fstab.*; do
                    [ -f "$_ff" ] || continue
                    grep -q 'avb_keys=' "$_ff" || continue
                    for _f in "$_keys"/*.avbpubkey; do
                        _k=$(basename "$_f")
                        add_avb_key_ref "$_ff" "$_k" \
                            || abort "fstab avb_keys 追加失败: $_ff ($_k)"
                    done
                done
                ok "AVB 公钥: $(ls -1 "$rd_tmp/first_stage_ramdisk/avb" | tr '\n' ' ')"
            else
                warn "缺 GSI 公钥，改为从 fstab 移除 avb_keys="
                for _ff in "$rd_tmp"/first_stage_ramdisk/fstab.*; do
                    [ -f "$_ff" ] || continue
                    sed -i 's/,avb_keys=[^, ]*//g' "$_ff"
                done
                _need_avb=0
                _changed=1
            fi
        fi

        for _ff in "$rd_tmp"/first_stage_ramdisk/fstab.*; do
            [ -f "$_ff" ] || continue
            _b="$rd_ref/first_stage_ramdisk/$(basename "$_ff")"
            if [ -f "$_b" ]; then
                cmp -s "$_ff" "$_b" || _changed=1
            else
                _changed=1
            fi
        done

        if [ "$_changed" -eq 0 ]; then
            echo "ℹ️ fstab/AVB 无需修改，保留原 ramdisk"
        else
            local _names="$PWD/_names$$"
            ( cd "$rd_tmp" && cpio -it --quiet < "$rd_cpio" 2>/dev/null > "$_names" ) \
                || abort "读取 ramdisk 文件列表失败"

            # 新目录必须先于文件写入；内核 initramfs 不会自动创建父目录。
            for _nd in first_stage_ramdisk first_stage_ramdisk/avb; do
                [ -d "$rd_tmp/$_nd" ] || continue
                grep -qxF "$_nd" "$_names" || printf '%s\n' "$_nd" >> "$_names"
            done
            ( cd "$rd_tmp" && find first_stage_ramdisk/avb -type f 2>/dev/null \
                | while IFS= read -r _nf; do grep -qxF "$_nf" "$_names" || printf '%s\n' "$_nf"; done ) \
                >> "$_names" 2>/dev/null || true

            ( cd "$rd_tmp" && cpio -H newc -o -R 0:0 --quiet < "$_names" > "$rd_cpio.new" ) \
                || abort "ramdisk 重压失败"
            [ -s "$rd_cpio.new" ] || abort "ramdisk 重压产物为空"
            _entries=$(cpio -it --quiet < "$rd_cpio.new" 2>/dev/null) \
                || abort "无法读取新 ramdisk 条目"
            if [ "$_need_avb" = "1" ]; then
                printf '%s\n' "$_entries" | grep -qxF 'first_stage_ramdisk/avb' \
                    || abort "新 ramdisk 缺少 first_stage_ramdisk/avb 目录条目"
                for _f in "$_keys"/*.avbpubkey; do
                    _k=$(basename "$_f")
                    printf '%s\n' "$_entries" | grep -qxF "first_stage_ramdisk/avb/$_k" \
                        || abort "新 ramdisk 缺少 $_k"
                done
            fi
            mv -f "$rd_cpio.new" "$rd_cpio" || abort "替换 ramdisk.cpio 失败"
            rm -f "$_names"
            ok "ramdisk 已更新（保持原顺序 + root:root 属主）"
        fi
        rm -rf "$rd_tmp" "$rd_ref"
    fi

    local tag="$EROFS_TAG"
    [ "$skyward_mode" = "1" ] && tag="skyward"
    [ "$los_mode" = "1" ] && tag="lineage"
    local out="$RELEASE_DIR/boot-${tag}-${KERNEL_VERSION}-${ts}.img"
    ../magiskboot repack "$base_img" "$out" || abort "打包失败"
    [ -s "$out" ] || abort "打包产物不存在或为空: $out"
    if [ "$los_mode" = "1" ]; then
        _verify_los_repack "$base_img" "$out" \
            || abort "LOS 产物复验失败：ramdisk/dtb/cmdline 未保持底包原样，拒绝产出"
    fi

    if [ "$skyward_mode" = "1" ]; then
        ok "Skyward 模式：cmdline 保持底包的 androidboot.selinux=permissive"
    elif [ "$los_mode" = "1" ]; then
        ok "LOS 模式：cmdline 保持底包原样（不改 selinux / init_fatal_reboot_target）"
    else
        [ -f "$KERNEL_DIR/scripts/patch_boot_cmdline.py" ] \
            || abort "缺少 scripts/patch_boot_cmdline.py"
        python3 "$KERNEL_DIR/scripts/patch_boot_cmdline.py" "$out" \
            "androidboot.selinux=enforcing" \
            "androidboot.init_fatal_reboot_target=normal" \
            || abort "cmdline 修补失败，拒绝产出镜像"
    fi
    ok "boot.img: $out"
    cd "$boot_dir" && rm -rf "$tmp"
}

# ==================== LineageOS AnyKernel3 打包 ====================
# 目标：chopin 的 LineageOS 23.2 移植（非官方）。AK3 在刷机时解包设备当前的
# boot.img，只替换内核，ramdisk/dtb/cmdline 全部沿用 ROM 的 —— 和 LOS_BASE 模式
# 的策略一致，但不需要提前拿到 ROM 的 boot.img，也不依赖 fastboot。
AK3_DIR="$KERNEL_DIR/tools/AnyKernel3"

ak3_fetch() {
    [ -f "$AK3_DIR/tools/ak3-core.sh" ] && return 0
    command -v curl >/dev/null 2>&1 || abort "缺少 curl"
    command -v tar >/dev/null 2>&1 || abort "缺少 tar"

    # 固定到 2026-10-27 的 master（osm0sis/AnyKernel3），避免刷机行为随上游漂移。
    # 升级时改 AK3_REF（查询：https://api.github.com/repos/osm0sis/AnyKernel3/commits/master）。
    local ak3_ref="${AK3_REF:-41f04bdb4ee30a44e429c2c1131d5e8bb32b15f1}"
    local tmpd
    tmpd=$(mktemp -d) || abort "mktemp 失败"
    (
        cd "$tmpd" || exit 1
        curl -fsSL --retry 3 --max-time 180 -o ak3.tar.gz \
            "https://codeload.github.com/osm0sis/AnyKernel3/tar.gz/${ak3_ref}" || exit 1
        tar xzf ak3.tar.gz || exit 1
        mkdir -p "$KERNEL_DIR/tools" || exit 1
        rm -rf "$AK3_DIR"
        mv "AnyKernel3-${ak3_ref}" "$AK3_DIR" || exit 1
    ) || { rm -rf "$tmpd"; abort "AnyKernel3 下载/解包失败（也可手动放到 tools/AnyKernel3）"; }
    rm -rf "$tmpd"
    [ -f "$AK3_DIR/tools/ak3-core.sh" ] || abort "AnyKernel3 内容不完整: $AK3_DIR"
}

pack_ak3() {
    local img_dir="$KERNEL_DIR/out/arch/arm64/boot"
    local src_img="$img_dir/Image"
    [ -s "$src_img" ] || abort "out/arch/arm64/boot/Image 不存在或为空 —— 先编译（菜单 1/2）"
    command -v zip >/dev/null 2>&1 || abort "缺少 zip"
    command -v unzip >/dev/null 2>&1 || abort "缺少 unzip"

    # 与 pack_img 同款校验：out/ 被旧构建污染时，宁可 abort 也不产出错标包
    local _kver _krel
    _kver=$(strings -a "$src_img" | grep -m1 "Linux version")
    [ -n "$_kver" ] || abort "读不出 Image 版本串 —— Image 可能损坏，重新编译"
    _krel=$(cat "$KERNEL_DIR/out/include/config/kernel.release" 2>/dev/null)
    [ -n "$_krel" ] || abort "读不到 out/include/config/kernel.release —— out/ 不完整"
    printf '%s\n' "$_kver" | grep -qF "$_krel" \
        || abort "Image 版本串与 kernel.release($_krel) 不一致 —— out/ 可能被旧构建污染"

    ak3_fetch
    # 清掉上一次打包残留，避免把旧 Image/dtb 打进新包
    rm -f "$AK3_DIR"/Image "$AK3_DIR"/Image.gz "$AK3_DIR"/dtb "$AK3_DIR"/dtbo "$AK3_DIR"/dtbo.img

    # LOS 的 boot 里已经带了 ROM 自己内核树编出的 dtb；只给 Image.gz，让 AK3
    # 沿用设备上现有的 dtb。
    gzip -9 -c "$src_img" > "$AK3_DIR/Image.gz" || abort "Image.gz 生成失败"
    gzip -t "$AK3_DIR/Image.gz" || abort "Image.gz 校验失败"

    # 与 seriaTvT/kernel-builder-chopin 同一套 AK3 入口：
    # do.modules=0（vendor 无 .ko，驱动全内建）、PATCH_VBMETA_FLAG=auto（解锁
    # 设备上处理 vbmeta 校验标志）、只做 split_boot + flash_boot。
    cat > "$AK3_DIR/anykernel.sh" <<EOF
properties() { '
kernel.string=Chopin ${KERNEL_VERSION} LineageOS 23.2/24 kernel
do.devicecheck=1
device.name1=chopin
do.modules=0
do.systemless=1
do.cleanup=1
do.cleanuponabort=0
'; }

BLOCK=auto;
IS_SLOT_DEVICE=auto;
RAMDISK_COMPRESSION=auto;
PATCH_VBMETA_FLAG=auto;

. tools/ak3-core.sh;

split_boot;
flash_boot;
EOF

    local ts=$(date +%Y%m%d_%H%M%S)
    local out="$RELEASE_DIR/AnyKernel3-chopin-los-${KERNEL_VERSION}-${ts}.zip"
    ( cd "$AK3_DIR" && zip -q -r "$out" . ) || abort "AK3 打包失败"
    [ -s "$out" ] || abort "AK3 产物不存在或为空: $out"
    local listing
    listing=$(unzip -l "$out") || abort "AK3 产物无法读取"
    printf '%s\n' "$listing" | grep -q 'anykernel.sh' || abort "AK3 产物缺少 anykernel.sh"
    printf '%s\n' "$listing" | grep -q 'Image.gz' || abort "AK3 产物缺少 Image.gz"
    printf '%s\n' "$listing" | grep -q 'tools/ak3-core.sh' || abort "AK3 产物缺少 tools/ak3-core.sh"
    ok "LOS AnyKernel3 刷入包: $out（刷入时沿用设备当前 boot 的 ramdisk/dtb）"
}

# 菜单 8 专用：必须先指定 LOS 原版 boot.img，避免误走 stock 适配模式
pack_los_img() {
    if [ -z "${LOS_BASE:-}" ]; then
        if [ -n "${CHOPIN_NONINTERACTIVE:-}" ]; then
            abort "菜单 8 需要 LOS_BASE=LineageOS 原版 boot.img 路径"
        fi
        read -r -p "LineageOS 原版 boot.img 路径: " LOS_BASE
    fi
    [ -n "${LOS_BASE:-}" ] || abort "未提供 LOS 原版 boot.img"
    pack_img
}

# ==================== 一次性依赖安装 ====================
SETUP_FLAG="$HOME/.chopin_kernel_setup_done"

setup_once() {
    if [ -n "${CHOPIN_SKIP_SETUP:-}" ] || [ -f "$SETUP_FLAG" ]; then
        echo "依赖已安装，跳过设置"
        return
    fi

    echo "首次运行，安装依赖..."

    local sudo_cmd=()
    if [ "$(id -u)" -ne 0 ]; then
        command -v sudo >/dev/null 2>&1 || abort "非 root 用户且没有 sudo"
        sudo_cmd=(sudo)
    fi

    "${sudo_cmd[@]}" apt-get update -qq || abort "apt-get update 失败"
    local pkgs=(
        clang-14 lld-14 llvm-14 dwarves
        gcc-aarch64-linux-gnu binutils-aarch64-linux-gnu
        gcc-arm-linux-gnueabi binutils-arm-linux-gnueabi
        build-essential flex bison libssl-dev libelf-dev
        bc cpio rsync zip make python3 ccache
    )
    "${sudo_cmd[@]}" apt-get install -y --no-install-recommends "${pkgs[@]}" \
        || abort "构建依赖安装失败"

    local cmd
    for cmd in "clang-$CLANG_VERSION" ccache make python3 cpio pahole \
               aarch64-linux-gnu-gcc arm-linux-gnueabi-gcc; do
        command -v "$cmd" >/dev/null 2>&1 || abort "依赖安装后仍缺少: $cmd"
    done

    local pahole_ver
    pahole_ver=$(sh scripts/pahole-version.sh pahole) || abort "无法读取 pahole 版本"
    if [ -z "$pahole_ver" ] || [ "$pahole_ver" -lt 116 ]; then
        abort "pahole 版本过低：$pahole_ver，至少需要 116"
    fi

    # 标记完成
    touch "$SETUP_FLAG"
    ok "依赖安装完成（Clang $CLANG_VERSION / pahole $pahole_ver）"

    if [ -z "${CHOPIN_NONINTERACTIVE:-}" ]; then
        echo ""
        echo "按回车继续..."
        read
    fi
}

# ==================== 清理日志 ====================
clean_logs() {
    echo "清理旧日志..."
    find "$KERNEL_DIR" -maxdepth 1 -name "full_*.log" -mtime +3 -delete 2>/dev/null
    find "$KERNEL_DIR" -maxdepth 1 -name "error_*.log" -mtime +3 -delete 2>/dev/null
    find "$KERNEL_DIR" -maxdepth 1 -name "error_detail_*.log" -mtime +3 -delete 2>/dev/null
    ok "已清理超过3天的日志"
}

# ==================== 查看最近错误 ====================
show_error() {
    local latest_detail=$(ls -t "$KERNEL_DIR"/error_detail_*.log 2>/dev/null | head -1)
    local latest_error=$(ls -t "$KERNEL_DIR"/error_*.log 2>/dev/null | head -1)
    
    if [ -n "$latest_detail" ]; then
        echo "==================== 详细错误分析 ===================="
        cat "$latest_detail"
        echo ""
        echo "文件: $latest_detail"
    elif [ -n "$latest_error" ]; then
        echo "==================== 错误日志 ===================="
        cat "$latest_error"
    else
        echo "没有找到错误日志"
    fi
}

# ==================== 主流程 ====================
setup_once
mkdir -p "$RELEASE_DIR"
command -v ccache >/dev/null 2>&1 || abort "ccache 未安装"
ccache -M 32G || abort "ccache 初始化失败"

echo ""
echo "  Xiaomi chopin 内核编译"
echo ""

if [ -n "${CHOPIN_NONINTERACTIVE:-}" ]; then
    # CI / 脚本调用：CHOPIN_VERSION 当版本名，CHOPIN_MODE 当菜单号
    [ -n "${CHOPIN_VERSION:-}" ] && KERNEL_VERSION="$CHOPIN_VERSION"
    c="${CHOPIN_MODE:-1}"
    echo "非交互模式：版本名 $KERNEL_VERSION，菜单 $c"
else
    read -p "版本名 (默认 $KERNEL_VERSION): " v
    [ -n "$v" ] && KERNEL_VERSION="$v"

    echo ""
    echo "1) 编译+打包  2) 仅编译  3) 仅打包  4) 清理旧日志  5) 查看最近错误  6) 仅编 WLAN 模块"
    echo "7) 打包 LOS AnyKernel3  8) 打包 LOS boot.img（需 LOS_BASE=原版 boot.img）"
    read -p "选择: " c
fi

case $c in
    1) build_kernel && build_wlan_modules && pack_img ;;
    2) build_kernel && build_wlan_modules ;;
    3) pack_img ;;
    4) clean_logs ;;
    5) show_error ;;
    6) build_wlan_modules ;;
    7) pack_ak3 ;;
    8) pack_los_img ;;
    *) echo "无效选择" ;;
esac

echo ""
echo "输出: $RELEASE_DIR"
ls -lh "$RELEASE_DIR"/*.img "$RELEASE_DIR"/*.zip 2>/dev/null

# 显示日志文件
echo ""
echo "📋 日志文件:"
ls -lth "$KERNEL_DIR"/*_*.log 2>/dev/null | head -5
