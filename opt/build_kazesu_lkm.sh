#!/usr/bin/env bash
# opt/build_kazesu_lkm.sh —— 构建 KazeSU 的可加载模块（LKM），由 build-local.yml 在 GKI 编译之后调用。
#
# 从 src/KazeSU（KazeSU/KazeSU，opt/pins.conf 跟 main，当前 v1.0.2）对着本内核的树与 .config 编译：
#   out/kazesu-lkm/android17-6.18_kernelsu.ko   KPM + stealth + KPROBES_HIDE + tracepoint hook
# 不构建 SUSFS guard LKM，并在编译前移除 KazeSU 的 SUSFS extension 注册与对象文件（opt/kazesu_nosusfs.py）；
# 本 fork 内核和 kernelsu.ko 都不带 SUSFS。模块清空 Module.symvers（`__versions` 为空/不存在），
# 由 KazeSU 的 ksuinit / ksud insmod 在加载前从 /proc/kallsyms 重定位符号；opt/check_lkm.py 逐符号对照本内核 vmlinux 检查。
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# shellcheck source=../scripts/env.sh
. "$ROOT/scripts/env.sh"

KAZE_REPO=$ROOT/src/KazeSU
KSU_DIR=$KAZE_REPO/kernel
OUT_DIR=$ROOT/out/kazesu-lkm
KO_KSU=$OUT_DIR/android17-6.18_kernelsu.ko
CHECK=$ROOT/opt/check_lkm.py

fail() { echo "build_kazesu_lkm: $*"; exit 1; }

[ -f "$KSU_DIR/Kbuild" ] || fail "$KSU_DIR/Kbuild missing（先跑 mode=full 拉取 src/KazeSU）"
[ -f "$CHECK" ] || fail "$CHECK missing"
[ -f "$O/vmlinux" ] && [ -f "$O/Module.symvers" ] \
    || fail "build the kernel first (scripts/build_gki.sh): $O/vmlinux / Module.symvers missing"

rm -rf "$OUT_DIR"
mkdir -p "$OUT_DIR"

# KERNEL_SU_RC 里加上 HMBird 管理器关闭（opt/ksu_rc.py；一加 13 的 ROM 没有其插件，6.18 上崩溃循环）。
# src/KazeSU 跨 run 保留，先还原改动文件，上次的改动不能叠加：
#   ksud_integration.c → ksu_rc.py；Kbuild/extension.c → kazesu_nosusfs.py（移除 SUSFS extension）；
#   core/init.c → kazesu_vfsns.py（补 Android GKI VFS 命名空间导入，6.18 modpost 需要）
git -C "$KAZE_REPO" checkout -q -- kernel/runtime/ksud_integration.c kernel/Kbuild kernel/extension/extension.c kernel/core/init.c
if ! python3 -I "$ROOT/opt/ksu_rc.py" "$KAZE_REPO" > "$OUT_DIR/ksu_rc.log" 2>&1; then
    cat "$OUT_DIR/ksu_rc.log" || true
    fail "opt/ksu_rc.py failed"
fi
cat "$OUT_DIR/ksu_rc.log"
if ! python3 -I "$ROOT/opt/kazesu_nosusfs.py" "$KAZE_REPO" > "$OUT_DIR/kazesu_nosusfs.log" 2>&1; then
    cat "$OUT_DIR/kazesu_nosusfs.log" || true
    fail "opt/kazesu_nosusfs.py failed"
fi
cat "$OUT_DIR/kazesu_nosusfs.log"
if ! python3 -I "$ROOT/opt/kazesu_vfsns.py" "$KAZE_REPO" > "$OUT_DIR/kazesu_vfsns.log" 2>&1; then
    cat "$OUT_DIR/kazesu_vfsns.log" || true
    fail "opt/kazesu_vfsns.py failed"
fi
cat "$OUT_DIR/kazesu_vfsns.log"

# UAPI headers for KazeSU's preinit runner
if [ ! -f "$O/usr/include/linux/unistd.h" ]; then
    if ! "${KMAKE[@]}" headers_install INSTALL_HDR_PATH="$O/usr" > "$OUT_DIR/headers.log" 2>&1; then
        tail -20 "$OUT_DIR/headers.log" || true
        fail "headers_install failed"
    fi
fi

build_one() {
    local label=$1 dir=$2 mod=$3 outko=$4
    shift 4
    local extra=("$@")
    local build_log="$OUT_DIR/${label}-build.log"
    local modpost_log="$OUT_DIR/${label}-modpost.log"

    "${KMAKE[@]}" M="$dir" ${extra[@]+"${extra[@]}"} clean > /dev/null 2>&1 || true

    # pass 1: 编译全部对象，并记录 Kbuild 的最终链接命令（.cmd）
    if ! "${KMAKE[@]}" M="$dir" ${extra[@]+"${extra[@]}"} KBUILD_MODPOST_WARN=1 -j"$J" modules \
            > "$build_log" 2>&1; then
        grep -E ': (fatal )?error: |\*\*\* ' "$build_log" | head -30 || true
        tail -20 "$build_log" || true
        fail "$label: build failed (see $build_log)"
    fi
    [ -f "$dir/$mod.ko" ] || fail "$label: $dir/$mod.ko was not produced (see $build_log)"

    # pass 2: 用空的 Module.symvers 重跑 modpost，模块的 __versions 保持为空/不生成；
    # 内核自己的 Module.symvers 无论成功失败都放回去
    cp -a "$O/Module.symvers" "$OUT_DIR/Module.symvers.bak"
    trap 'mv -f "$OUT_DIR/Module.symvers.bak" "$O/Module.symvers"' EXIT
    : > "$O/Module.symvers"
    rm -f "$dir/$mod.mod.c" "$dir/$mod.mod.o" "$dir/$mod.ko"
    "${KMAKE[@]}" M="$dir" ${extra[@]+"${extra[@]}"} KBUILD_MODPOST_WARN=1 -j"$J" modules \
        > "$modpost_log" 2>&1 || true
    mv -f "$OUT_DIR/Module.symvers.bak" "$O/Module.symvers"
    trap - EXIT
    [ -f "$dir/$mod.mod.c" ] || {
        tail -20 "$modpost_log" || true
        fail "$label: modpost produced no $mod.mod.c"
    }
    # 6.18 extended modversions 会留下 `= ;` 占位，改成合法的 `{};`
    sed -i 's/^;$/{};/' "$dir/$mod.mod.c"
    (
        cd "$dir"
        eval "$(sed -n "s/^savedcmd_${mod}\.mod\.o := //p" ".${mod}.mod.o.cmd")"
        eval "$(sed -n "s/^savedcmd_${mod}\.ko := //p" ".${mod}.ko.cmd")"
    ) || fail "$label: relink failed"
    [ -f "$dir/$mod.ko" ] || fail "$label: relink produced no $mod.ko"

    python3 -I "$CHECK" "$dir/$mod.ko" "$O/vmlinux" || fail "$label: symbol/__versions check failed"
    llvm-strip --strip-debug -o "$outko" "$dir/$mod.ko" || fail "$label: llvm-strip failed"
    [ -s "$outko" ] || fail "$label: $outko missing or empty"
    local ver krel
    ver=$(strings "$outko" | grep -m1 -E '^vermagic=' || true)
    krel=$(cat "$O/include/config/kernel.release")
    case "$ver" in
        "vermagic=$krel "*) ;;
        *) fail "$label: vermagic mismatch (got '$ver', want 'vermagic=$krel ...')" ;;
    esac
    echo "build_kazesu_lkm: $label $(du -h "$outko" | cut -f1), $ver"
}

# KazeSU 的 Kbuild 在 LKM 模式下只把 CONFIG_KSU_STEALTH / CONFIG_KSU_KPROBES_HIDE 当 make 变量（对象列表），
# C 代码里的 #ifdef 需要 -D 宏；KCFLAGS 会进入 KBUILD_CFLAGS（kernel/Makefile）。CONFIG_KPM 与
# CONFIG_KSU_TRACEPOINT_HOOK 由 Kbuild 自己加 -D，不用重复。
# CURL_BIN=false：跳过 Kbuild 里对 KazeSU 自建 Forgejo 的 release API 请求（版本号改用本地完整 git 历史/tag）。
# REPO_BRANCH=HEAD：版本号按当前 checkout 的提交数算（与管理器对它自己 HEAD 的 rev-list --count 一致），
# 不按 origin/main（pins=upstream 时可能比主分支旧，版本号会对不上管理器）。
KSU_MAKE_FLAGS=(
    CONFIG_KSU=m
    CONFIG_KSU_TRACEPOINT_HOOK=y
    CONFIG_KPM=y
    CONFIG_KSU_STEALTH=y
    CONFIG_KSU_KPROBES_HIDE=y
    "KCFLAGS=-DCONFIG_KSU_STEALTH=1 -DCONFIG_KSU_KPROBES_HIDE=1"
    CURL_BIN=false
    REPO_BRANCH=HEAD
)

build_one kernelsu "$KSU_DIR" kernelsu "$KO_KSU" "${KSU_MAKE_FLAGS[@]}"

# 确认 stealth 与 KPM 真的编进了 kernelsu.ko（漏了 -D 宏时 stealth.o 会编成空壳）
command -v llvm-nm > /dev/null || fail "llvm-nm not found (needed for stealth/KPM assertions)"
llvm-nm "$KO_KSU" > "$OUT_DIR/kernelsu.nm" || fail "llvm-nm failed"
grep -qE ' [Tt] ksu_stealth_set$' "$OUT_DIR/kernelsu.nm" \
    || fail "stealth not compiled in: ksu_stealth_set missing from kernelsu.ko (CONFIG_KSU_STEALTH macro?)"
grep -qE ' [Tt] do_kpm$' "$OUT_DIR/kernelsu.nm" \
    || fail "KPM not compiled in: do_kpm missing from kernelsu.ko"
grep -qE ' [Tt] sukisu_kpm_bridge$' "$OUT_DIR/kernelsu.nm" \
    || fail "KPM not compiled in: sukisu_kpm_bridge missing from kernelsu.ko"
# KPROBES_HIDE：do_get_hook_type() 只保留 "Tracepoint"，不再编进详细的 hook 类型字符串
if grep -aq 'Tracepoint Syscall Redirect' "$KO_KSU"; then
    fail "KPROBES_HIDE not compiled in: kernelsu.ko still has the detailed hook type string"
fi
# 确认 kernelsu.ko 里没有任何 SUSFS 符号或字符串（extension 注册已由 opt/kazesu_nosusfs.py 移除）
if llvm-nm "$KO_KSU" | grep -qi 'susfs'; then
    llvm-nm "$KO_KSU" | grep -i 'susfs' | head -10 || true
    fail "SUSFS symbol still present in kernelsu.ko"
fi
if strings "$KO_KSU" | grep -qi 'susfs'; then
    strings "$KO_KSU" | grep -i 'susfs' | head -10 || true
    fail "SUSFS string still present in kernelsu.ko"
fi

KAZE_COMMIT=$(git -C "$KAZE_REPO" rev-parse --short HEAD)
KAZE_TAG=$(git -C "$KAZE_REPO" describe --tags --abbrev=0 2>/dev/null || echo unknown)
echo "build_kazesu_lkm: KazeSU $KAZE_TAG ($KAZE_COMMIT) -> $KO_KSU"
echo "build_kazesu_lkm: install via KazeSU manager 'Use local LKM file' (no KMI selection needed)"
