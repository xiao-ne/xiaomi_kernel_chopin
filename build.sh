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

    # ========== 修复缺失的源文件配置 ==========
    # 禁用没有源文件的驱动配置
    local config="out/.config"
    if [ -f "$config" ]; then
        sed -i 's/^CONFIG_COMMON_CLK_MT8168=y/# CONFIG_COMMON_CLK_MT8168 is not set/' "$config"
        sed -i 's/^CONFIG_COMMON_CLK_MT8183=y/# CONFIG_COMMON_CLK_MT8183 is not set/' "$config"
        sed -i 's/^CONFIG_PINCTRL_MT8183=y/# CONFIG_PINCTRL_MT8183 is not set/' "$config"
        sed -i 's/^CONFIG_MTK_AEE_IPANIC=y/# CONFIG_MTK_AEE_IPANIC is not set/' "$config"
        sed -i 's/^CONFIG_PANIC_ON_OOPS=y/# CONFIG_PANIC_ON_OOPS is not set/' "$config"
        sed -i 's/^CONFIG_PANIC_TIMEOUT=.*/CONFIG_PANIC_TIMEOUT=0/' "$config"
        sed -i '/^CONFIG_PANIC_ON_OOPS_VALUE=/d' "$config"
        grep -qx '# CONFIG_PANIC_ON_OOPS is not set' "$config" \
            || abort "无法关闭 CONFIG_PANIC_ON_OOPS"
        grep -qx 'CONFIG_PANIC_TIMEOUT=0' "$config" \
            || abort "无法设置 CONFIG_PANIC_TIMEOUT=0"
        grep -qx 'CONFIG_DEBUG_INFO_BTF=y' "$config" \
            || abort "配置缺少 CONFIG_DEBUG_INFO_BTF=y"
        grep -qx 'CONFIG_KSU=y' "$config" \
            || abort "配置缺少 CONFIG_KSU=y"
        echo "  缺失源文件、panic 和 BPF 兼容配置已修正"
    fi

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
    if [ "$skyward_mode" = "1" ]; then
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
    [ -f "$img_dir/dtb" ] && cp "$img_dir/dtb" .
    [ -f "$img_dir/dtbo.img" ] && cp "$img_dir/dtbo.img" .

    # 显示 kernel 版本串（打包前最后确认，防 out/ 被别的构建污染刷错内核）
    local _kver
    if file kernel | grep -q "gzip"; then
        _kver=$(zcat kernel 2>/dev/null | strings -a | grep -m1 "Linux version")
    else
        _kver=$(strings -a kernel | grep -m1 "Linux version")
    fi
    [ -n "$_kver" ] || abort "读不出内核版本串，Image 可能损坏 —— 重新编译"
    echo "🔍 kernel 版本: ${_kver:-未知}"

    # ========== ramdisk fstab / AVB 适配 ==========
    echo "🔍 检查 ramdisk：EROFS=${ENABLE_EROFS_FSTAB}，底包适配=${adapt_stock}"
    if [ "$skyward_mode" = "0" ] && [ -f ramdisk.cpio ]; then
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
            _missing=0
            for _k in q r s; do
                [ -s "$rd_tmp/first_stage_ramdisk/avb/${_k}-gsi.avbpubkey" ] || _missing=1
            done
            if [ "$_missing" = "1" ]; then
                _keys=""
                [ -s "$KERNEL_DIR/scripts/avb_keys/q-gsi.avbpubkey" ] && _keys="$KERNEL_DIR/scripts/avb_keys"
                [ -z "$_keys" ] && [ -s "$boot_dir/avb_keys/q-gsi.avbpubkey" ] && _keys="$boot_dir/avb_keys"
                if [ -n "$_keys" ]; then
                    mkdir -p "$rd_tmp/first_stage_ramdisk/avb"
                    cp -f "$_keys"/*.avbpubkey "$rd_tmp/first_stage_ramdisk/avb/" \
                        || abort "复制 AVB 公钥失败"
                    for _k in q r s; do
                        [ -s "$rd_tmp/first_stage_ramdisk/avb/${_k}-gsi.avbpubkey" ] \
                            || abort "AVB 公钥不完整: ${_k}-gsi.avbpubkey"
                    done
                    _changed=1
                    ok "已补 GSI AVB 公钥: $(ls -1 "$rd_tmp/first_stage_ramdisk/avb" | tr '\n' ' ')"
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
                for _k in q r s; do
                    printf '%s\n' "$_entries" | grep -qxF "first_stage_ramdisk/avb/${_k}-gsi.avbpubkey" \
                        || abort "新 ramdisk 缺少 ${_k}-gsi.avbpubkey"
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
    local out="$RELEASE_DIR/boot-${tag}-${KERNEL_VERSION}-${ts}.img"
    ../magiskboot repack "$base_img" "$out" || abort "打包失败"
    [ -s "$out" ] || abort "打包产物不存在或为空: $out"

    if [ "$skyward_mode" = "1" ]; then
        ok "Skyward 模式：cmdline 保持底包的 androidboot.selinux=permissive"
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
    read -p "选择: " c
fi

case $c in
    1) build_kernel && build_wlan_modules && pack_img ;;
    2) build_kernel && build_wlan_modules ;;
    3) pack_img ;;
    4) clean_logs ;;
    5) show_error ;;
    6) build_wlan_modules ;;
    *) echo "无效选择" ;;
esac

echo ""
echo "输出: $RELEASE_DIR"
ls -lh "$RELEASE_DIR"/*.img 2>/dev/null

# 显示日志文件
echo ""
echo "📋 日志文件:"
ls -lth "$KERNEL_DIR"/*_*.log 2>/dev/null | head -5
