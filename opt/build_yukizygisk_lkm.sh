#!/usr/bin/env bash
# opt/build_yukizygisk_lkm.sh —— YukiZygisk LKM'sini bu çekirdeğin ağacı ve .config'i ile derler.
#
# Kullanım: bash opt/build_yukizygisk_lkm.sh [YukiZygisk kaynak dizini] [çıktı dizini]
# Önkoşul: daha önce mode=full çalışmış olmalı (src/common, out/gki/vmlinux,
# out/gki/Module.symvers, out/gki/include/config/kernel.release).
# Kaynak dizininde build/viola/viola_build.h ve build/viola/viola_loader.h hazır olmalıdır.
# Çıktı: out/yukizygisk-lkm/android17-6.18-kg6_yukizygisk.ko + .revision + build.log
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# shellcheck source=../scripts/env.sh
. "$ROOT/scripts/env.sh"

YUKI_SRC=${1:-$ROOT/src/yukizygisk}
OUT_DIR=${2:-$ROOT/out/yukizygisk-lkm}
BUILD_DIR=$ROOT/out/yukizygisk-lkm-build
KMI_ID=${VIOLA_KMI_ID:-9}
KO_NAME=android17-6.18-kg6_yukizygisk.ko
CHECK=$ROOT/opt/check_lkm.py

fail() { echo "build_yukizygisk_lkm: $*"; exit 1; }

[ -f "$YUKI_SRC/kernel/Kbuild" ] && [ -f "$YUKI_SRC/uapi/yukizygisk.h" ] \
    || fail "YukiZygisk kaynağı yok: $YUKI_SRC (kernel/Kbuild ve uapi/yukizygisk.h gerekli)"
[ -f "$YUKI_SRC/build/viola/viola_build.h" ] && [ -f "$YUKI_SRC/build/viola/viola_loader.h" ] \
    || fail "Viola derleme bağlamı yok: $YUKI_SRC/build/viola (viola_build.h ve viola_loader.h gerekli)"
[ -f "$O/vmlinux" ] && [ -f "$O/Module.symvers" ] && [ -f "$O/include/config/kernel.release" ] \
    || fail "çekirdek derleme ağacı yok: $O/vmlinux / $O/Module.symvers / kernel.release (önce mode=full çalıştırın)"

rm -rf "$BUILD_DIR" "$OUT_DIR"
mkdir -p "$BUILD_DIR" "$OUT_DIR"
cp -a "$YUKI_SRC/." "$BUILD_DIR/"
rm -rf "$BUILD_DIR/.git" "$BUILD_DIR/.github"

if git -C "$YUKI_SRC" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    revision=$(git -C "$YUKI_SRC" rev-parse HEAD)
else
    revision=unknown
fi

MOD=$BUILD_DIR/kernel
LOG=$OUT_DIR/build.log

# Android 17 / 6.18'de bilinmeyen generation (bizim 6.18.68-oneplus13-4k-porno17)
# YukiZygisk tarafından kg6 (VIOLA_KMI_ID=9) olarak seçilir.
# Linux 6.18'de dış modül için M= ve MO= birlikte verilir.
if ! "${KMAKE[@]}" M="$MOD" MO="$MOD" CC=clang \
        VIOLA_KMI_ID="$KMI_ID" VIOLA_BUILD_DIR="$BUILD_DIR/build/viola" \
        -j"$J" modules > "$LOG" 2>&1; then
    grep -E ': (fatal )?error: |^ERROR: modpost|^WARNING: modpost: .*undefined|\*\*\* ' "$LOG" \
        | awk -F: '!seen[$0]++' | head -50 || true
    tail -30 "$LOG" || true
    fail "YukiZygisk derlemesi başarısız (bkz. $LOG)"
fi

KO_SRC=$MOD/yukizygisk.ko
[ -s "$KO_SRC" ] || fail "yukizygisk.ko üretilmedi (bkz. $LOG)"

# Sembol/versiyon kontrolü: bizim çekirdek CONFIG_MODVERSIONS=n, __versions boş/olmayan olmalı.
python3 -I "$CHECK" "$KO_SRC" "$O/vmlinux" || fail "sembol/__versions kontrolü başarısız"

cp "$KO_SRC" "$OUT_DIR/$KO_NAME"
llvm-strip --strip-debug -o "$OUT_DIR/$KO_NAME" "$KO_SRC" 2>/dev/null || true
cp "$YUKI_SRC/NOTICE" "$OUT_DIR/NOTICE" 2>/dev/null || true
cp "$YUKI_SRC/LICENSE" "$OUT_DIR/LICENSE" 2>/dev/null || true
cp "$YUKI_SRC/LICENSE-GPL-2.0" "$OUT_DIR/LICENSE-GPL-2.0" 2>/dev/null || true
printf '%s\n' "$revision" > "$OUT_DIR/android17-6.18-kg6.revision"

ver=$(strings "$OUT_DIR/$KO_NAME" | grep -m1 '^vermagic=' || true)
krel=$(cat "$O/include/config/kernel.release")
case "$ver" in
    "vermagic=$krel "*) ;;
    *) fail "vermagic yanlış: '$ver', beklenen 'vermagic=$krel ...'" ;;
esac
echo "build_yukizygisk_lkm: $OUT_DIR/$KO_NAME ($(du -h "$OUT_DIR/$KO_NAME" | cut -f1)), $ver, KMI=$KMI_ID, rev $revision"
