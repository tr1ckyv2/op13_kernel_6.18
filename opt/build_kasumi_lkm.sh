#!/usr/bin/env bash
# opt/build_kasumi_lkm.sh —— Kasumi Next LKM'sini bu çekirdeğin ağacı ve .config'i ile derler.
#
# Kullanım: bash opt/build_kasumi_lkm.sh [kasumi-next kaynak dizini] [çıktı dizini]
# Önkoşul: daha önce mode=full çalışmış olmalı (src/common, out/gki/vmlinux,
# out/gki/Module.symvers, out/gki/include/config/kernel.release).
# Çıktı: out/kasumi-lkm/android17-6.18_arm64_kasumi_next_lkm.ko + .revision + build.log
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# shellcheck source=../scripts/env.sh
. "$ROOT/scripts/env.sh"

KASUMI_SRC=${1:-$ROOT/src/kasumi-next}
OUT_DIR=${2:-$ROOT/out/kasumi-lkm}
BUILD_DIR=$ROOT/out/kasumi-lkm-build
KO_NAME=android17-6.18_arm64_kasumi_next_lkm.ko
CHECK=$ROOT/opt/check_lkm.py

fail() { echo "build_kasumi_lkm: $*"; exit 1; }

[ -f "$KASUMI_SRC/src/Makefile" ] && [ -f "$KASUMI_SRC/src/include/kasumi_uapi.h" ] \
    || fail "Kasumi Next kaynağı yok: $KASUMI_SRC (src/Makefile ve src/include/kasumi_uapi.h gerekli)"
[ -f "$O/vmlinux" ] && [ -f "$O/Module.symvers" ] && [ -f "$O/include/config/kernel.release" ] \
    || fail "çekirdek derleme ağacı yok: $O/vmlinux / $O/Module.symvers / kernel.release (önce mode=full çalıştırın)"

rm -rf "$BUILD_DIR" "$OUT_DIR"
mkdir -p "$BUILD_DIR" "$OUT_DIR"
cp -a "$KASUMI_SRC/." "$BUILD_DIR/"
rm -rf "$BUILD_DIR/.git" "$BUILD_DIR/.claude"

# Yerel Kasumi Next yamaları (upstream kaynağı değişmeden, kopyaya uygulanır).
for patch_file in "$ROOT"/opt/kasumi-next-patches/*.patch; do
    [ -e "$patch_file" ] || continue
    if ! (cd "$BUILD_DIR" && patch -p1 --forward --batch < "$patch_file") >> "$BUILD_DIR/.patches.log" 2>&1; then
        cat "$BUILD_DIR/.patches.log"
        fail "Kasumi Next yaması uygulanamadı: $(basename "$patch_file")"
    fi
done

if git -C "$KASUMI_SRC" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    revision=$(git -C "$KASUMI_SRC" rev-parse HEAD)
    version="0.1.$(( $(git -C "$KASUMI_SRC" rev-list --count HEAD) + 200 ))"
else
    revision=unknown
    version=0.1.local
fi

MOD=$BUILD_DIR/src
LOG=$OUT_DIR/build.log

# Linux 6.18'de dış modül için M= ve MO= birlikte verilir (kasumi-next/src/Makefile ile aynı).
# KASUMI_VERSION, Kagami'nin DDK derlemesiyle aynı biçimde (0.1.<commit sayısı + 200>).
if ! "${KMAKE[@]}" M="$MOD" MO="$MOD" CC=clang \
        CFLAGS_MODULE="-DKASUMI_VERSION=\\\"${version}\\\"" \
        -j"$J" modules > "$LOG" 2>&1; then
    grep -E ': (fatal )?error: |^ERROR: modpost|^WARNING: modpost: .*undefined|\*\*\* ' "$LOG" \
        | awk -F: '!seen[$0]++' | head -40 || true
    tail -30 "$LOG" || true
    fail "Kasumi Next derlemesi başarısız (bkz. $LOG)"
fi

KO_SRC=$MOD/kasumi_next_lkm.ko
[ -s "$KO_SRC" ] || fail "kasumi_next_lkm.ko üretilmedi (bkz. $LOG)"

# Sembol/versiyon kontrolü: bizim çekirdek CONFIG_MODVERSIONS=n, __versions boş/olmayan olmalı.
python3 -I "$CHECK" "$KO_SRC" "$O/vmlinux" || fail "sembol/__versions kontrolü başarısız"

cp "$KO_SRC" "$OUT_DIR/$KO_NAME"
llvm-strip --strip-debug -o "$OUT_DIR/$KO_NAME" "$KO_SRC" 2>/dev/null || true
cp "$KASUMI_SRC/KASUMI-NOTICE" "$OUT_DIR/KASUMI-NOTICE" 2>/dev/null || cp "$KASUMI_SRC/NOTICE" "$OUT_DIR/KASUMI-NOTICE"
cp "$KASUMI_SRC/LICENSE-GPL-2.0" "$OUT_DIR/KASUMI-LICENSE-GPL-2.0"
printf '%s\n' "$revision" > "$OUT_DIR/android17-6.18.revision"

ver=$(strings "$OUT_DIR/$KO_NAME" | grep -m1 '^vermagic=' || true)
krel=$(cat "$O/include/config/kernel.release")
case "$ver" in
    "vermagic=$krel "*) ;;
    *) fail "vermagic yanlış: '$ver', beklenen 'vermagic=$krel ...'" ;;
esac
echo "build_kasumi_lkm: $OUT_DIR/$KO_NAME ($(du -h "$OUT_DIR/$KO_NAME" | cut -f1)), $ver, rev $revision ($version)"
