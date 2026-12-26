#!/usr/bin/env bash
# opt/build_finasu_lkm.sh —— Build the FinaSU LKM (kernelsu.ko) for this kernel.
#
# Usage: bash opt/build_finasu_lkm.sh [FinaSU source dir] [output dir]
# Prerequisite: a previous mode=full build (src/common, out/gki/vmlinux,
# out/gki/Module.symvers, out/gki/include/config/kernel.release).
# Output: out/finasu-lkm/android17-6.18_kernelsu.ko + build.log + revision
#
# FinaSU checks the manager APK signature in the kernel. The cert values below
# belong to the FinaSU v2.2.0 release APK (FinaSU_v2.2.0_33457-release.apk):
# X.509 DER cert size 0x02cc, sha256 2d89b50a...448458. Change them if another
# manager APK is used.
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# shellcheck source=../scripts/env.sh
. "$ROOT/scripts/env.sh"

FINA_SRC=${1:-$ROOT/src/FinaSU}
OUT_DIR=${2:-$ROOT/out/finasu-lkm}
KO_NAME=android17-6.18_kernelsu.ko
CHECK=$ROOT/opt/check_lkm.py

FINA_CERT_SIZE=0x02cc
FINA_CERT_HASH=2d89b50aaf1db013c2b6738f973f48b62ea21a3a8d7216bfec3521065d448458

fail() { echo "build_finasu_lkm: $*"; exit 1; }

[ -d "$FINA_SRC/kernel" ] || fail "FinaSU kernel source missing: $FINA_SRC/kernel"
# make -C src/common resolves M=/MO= relative to its own directory, so use an absolute path.
FINA_SRC=$(cd "$FINA_SRC" && pwd)
KSU_DIR=$FINA_SRC/kernel
[ -f "$KSU_DIR/Kbuild" ] || fail "FinaSU kernel source missing: $KSU_DIR/Kbuild"
[ -f "$CHECK" ] || fail "$CHECK missing"
[ -f "$O/vmlinux" ] && [ -f "$O/Module.symvers" ] && [ -f "$O/include/config/kernel.release" ] \
    || fail "kernel build tree missing: $O/vmlinux / Module.symvers / kernel.release (run mode=full first)"

rm -rf "$OUT_DIR"
mkdir -p "$OUT_DIR"

# Restore the persistent checkout and drop generated files from the last run.
if git -C "$FINA_SRC" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    git -C "$FINA_SRC" checkout -q -- kernel
    git -C "$FINA_SRC" clean -fdxq kernel
    revision=$(git -C "$FINA_SRC" rev-parse HEAD)
    version=$(git -C "$FINA_SRC" rev-list --count HEAD)
else
    revision=unknown
    version=0
fi

# FinaSU's preinit runner needs the target UAPI headers.
if [ ! -f "$O/usr/include/linux/unistd.h" ]; then
    if ! "${KMAKE[@]}" headers_install INSTALL_HDR_PATH="$O/usr" > "$OUT_DIR/headers.log" 2>&1; then
        tail -20 "$OUT_DIR/headers.log" || true
        fail "headers_install failed"
    fi
fi

FLAGS=(
    CONFIG_KSU=m
    CC=clang
    KSU_REQUIRE_PREINIT=1
    "KSU_EXPECTED_SIZE=$FINA_CERT_SIZE"
    "KSU_EXPECTED_HASH=$FINA_CERT_HASH"
)
BUILD_LOG=$OUT_DIR/build.log
MODPOST_LOG=$OUT_DIR/modpost.log

"${KMAKE[@]}" M="$KSU_DIR" MO="$KSU_DIR" "${FLAGS[@]}" clean > /dev/null 2>&1 || true

# Pass 1: compile everything and let Kbuild save its final link commands (.cmd).
if ! "${KMAKE[@]}" M="$KSU_DIR" MO="$KSU_DIR" "${FLAGS[@]}" KBUILD_MODPOST_WARN=1 -j"$J" modules \
        > "$BUILD_LOG" 2>&1; then
    grep -E ': (fatal )?error: |\*\*\* ' "$BUILD_LOG" | head -30 || true
    tail -25 "$BUILD_LOG" || true
    fail "build failed (see $BUILD_LOG)"
fi
[ -f "$KSU_DIR/kernelsu.ko" ] || fail "kernelsu.ko was not produced (see $BUILD_LOG)"

# Pass 2: rerun modpost with an empty Module.symvers so __versions stays empty
# (this kernel is CONFIG_MODVERSIONS=n; ksuinit/ksud resolve symbols from
# /proc/kallsyms). Restore the kernel's Module.symvers afterwards.
cp -a "$O/Module.symvers" "$OUT_DIR/Module.symvers.bak"
trap 'mv -f "$OUT_DIR/Module.symvers.bak" "$O/Module.symvers"' EXIT
: > "$O/Module.symvers"
rm -f "$KSU_DIR/kernelsu.mod.c" "$KSU_DIR/kernelsu.mod.o" "$KSU_DIR/kernelsu.ko"
"${KMAKE[@]}" M="$KSU_DIR" MO="$KSU_DIR" "${FLAGS[@]}" KBUILD_MODPOST_WARN=1 -j"$J" modules \
    > "$MODPOST_LOG" 2>&1 || true
mv -f "$OUT_DIR/Module.symvers.bak" "$O/Module.symvers"
trap - EXIT
[ -f "$KSU_DIR/kernelsu.mod.c" ] || {
    tail -20 "$MODPOST_LOG" || true
    fail "modpost produced no kernelsu.mod.c"
}
# 6.18 extended modversions leaves `= ;` placeholders; make them valid `{};`.
sed -i 's/^;$/{};/' "$KSU_DIR/kernelsu.mod.c"
(
    cd "$KSU_DIR"
    eval "$(sed -n "s/^savedcmd_kernelsu\.mod\.o := //p" .kernelsu.mod.o.cmd)"
    eval "$(sed -n "s/^savedcmd_kernelsu\.ko := //p" .kernelsu.ko.cmd)"
) || fail "relink failed"
[ -f "$KSU_DIR/kernelsu.ko" ] || fail "relink produced no kernelsu.ko"

python3 -I "$CHECK" "$KSU_DIR/kernelsu.ko" "$O/vmlinux" || fail "symbol/__versions check failed"
llvm-strip --strip-debug -o "$OUT_DIR/$KO_NAME" "$KSU_DIR/kernelsu.ko" || fail "llvm-strip failed"
[ -s "$OUT_DIR/$KO_NAME" ] || fail "$OUT_DIR/$KO_NAME missing or empty"

ver=$(strings "$OUT_DIR/$KO_NAME" | grep -m1 -E '^vermagic=' || true)
krel=$(cat "$O/include/config/kernel.release")
case "$ver" in
    "vermagic=$krel "*) ;;
    *) fail "vermagic mismatch (got '$ver', want 'vermagic=$krel ...')" ;;
esac
strings "$OUT_DIR/$KO_NAME" | grep -q "$FINA_CERT_HASH" \
    || fail "manager cert hash not embedded in $KO_NAME"

printf '%s\n' "$revision" > "$OUT_DIR/android17-6.18.revision"
echo "build_finasu_lkm: $OUT_DIR/$KO_NAME ($(du -h "$OUT_DIR/$KO_NAME" | cut -f1)), $ver, rev $revision (commits=$version)"
echo "build_finasu_lkm: install with FinaSU manager v2.2.0 -> 'Use local LKM file'"
