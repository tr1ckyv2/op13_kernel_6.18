#!/usr/bin/env bash
# Collect an instrumented PGO raw profile from the phone over adb.
#
# Run this on the PC after booting a pgo=gen (or pgo=csgen) kernel:
#   bash opt/pgo_collect.sh [-m MINUTES] [-o OUT.raw] [-k b1|cs]
#
# What it does:
#   1. waits for an adb device and checks /proc/pgo_reset + /proc/pgo_profraw
#   2. writes 1 to /proc/pgo_reset (zeroes the counters)
#   3. waits MINUTES (default 15) while you use the phone normally
#   4. dumps /proc/pgo_profraw to OUT.raw and checks its size and magic
#   5. if PGO_RUNNER (an ssh target) is set, copies the raw file to the runner
#      and runs opt/pgo_merge.sh there
#
# Environment:
#   ADB             adb binary (default: adb in PATH, then /c/platform-tools/adb.exe)
#   ANDROID_SERIAL  adb serial when more than one device is connected
#   PGO_RUNNER      optional ssh target, e.g. tr1ckyv2@runner-host
#   PGO_RUNNER_DIR  unused; pgo_merge.sh finds K618_CACHE itself
set -euo pipefail

usage() {
  sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'
  exit "${1:-0}"
}

MINUTES=15
OUT=""
KIND=b1
while getopts ":m:o:k:h" opt; do
  case "$opt" in
    m) MINUTES=$OPTARG ;;
    o) OUT=$OPTARG ;;
    k) KIND=$OPTARG ;;
    h) usage 0 ;;
    \?) echo "[pgo] unknown option: -$OPTARG" >&2; usage 2 ;;
    :) echo "[pgo] option -$OPTARG needs a value" >&2; usage 2 ;;
  esac
done
shift $((OPTIND - 1))

case "$KIND" in
  b1|cs) ;;
  *) echo "[pgo] -k must be b1 or cs" >&2; exit 2 ;;
esac
case "$MINUTES" in
  ''|*[!0-9]*) echo "[pgo] -m must be a number of minutes" >&2; exit 2 ;;
esac
[ "$MINUTES" -ge 1 ] || { echo "[pgo] -m must be at least 1" >&2; exit 2; }

if [ -z "${ADB:-}" ]; then
  if command -v adb >/dev/null 2>&1; then
    ADB=$(command -v adb)
  elif [ -x /c/platform-tools/adb.exe ]; then
    ADB=/c/platform-tools/adb.exe
  else
    echo "[pgo] adb not found; set ADB=/path/to/adb" >&2
    exit 1
  fi
fi
if [ -z "$OUT" ]; then
  OUT="${HOME:-.}/pgo-${KIND}-$(date +%Y%m%d-%H%M%S).raw"
fi

sh_root() {
  "$ADB" shell "su -c '$1'" | tr -d '\r'
}

echo "[pgo] adb: $ADB"
for i in $(seq 1 30); do
  if "$ADB" get-state 2>/dev/null | tr -d '\r' | grep -qx device; then
    break
  fi
  if [ "$i" = 30 ]; then
    echo "[pgo] no adb device in 'device' state" >&2
    "$ADB" devices >&2 || true
    exit 1
  fi
  sleep 1
done
echo "[pgo] device: $("$ADB" get-serialno 2>/dev/null | tr -d '\r')"
echo "[pgo] kernel: $(sh_root 'uname -r' | head -n 1)"

if [ "$(sh_root 'test -e /proc/pgo_profraw && test -e /proc/pgo_reset && echo yes || echo no' | tail -n 1)" != yes ]; then
  echo "[pgo] /proc/pgo_profraw or /proc/pgo_reset missing." >&2
  echo "[pgo] The booted kernel is not an instrumented PGO kernel (pgo=gen/csgen build)." >&2
  exit 1
fi

echo "[pgo] resetting counters..."
sh_root 'echo 1 > /proc/pgo_reset' >/dev/null

END=$(( $(date +%s) + MINUTES * 60 ))
echo "[pgo] counters reset. Use the phone normally for $MINUTES min (apps, scrolling, standby)."
while :; do
  NOW=$(date +%s)
  LEFT=$(( END - NOW ))
  [ "$LEFT" -le 0 ] && break
  if [ "$LEFT" -ge 60 ]; then
    echo "[pgo]   $(( (LEFT + 59) / 60 )) min left"
  fi
  sleep 30
done

TMP="${OUT}.part"
cleanup() {
  rm -f "$TMP"
}
trap cleanup EXIT

echo "[pgo] dumping /proc/pgo_profraw -> $OUT"
"$ADB" exec-out "su -c 'cat /proc/pgo_profraw'" > "$TMP" 2>/dev/null || true
if [ ! -s "$TMP" ]; then
  echo "[pgo] exec-out returned an empty file; retrying with adb shell"
  "$ADB" shell "su -c 'cat /proc/pgo_profraw'" > "$TMP" 2>/dev/null || true
fi
if [ ! -s "$TMP" ]; then
  echo "[pgo] ERROR: /proc/pgo_profraw gave no data" >&2
  exit 1
fi
mv -f "$TMP" "$OUT"

SIZE=$(stat -c %s "$OUT" 2>/dev/null || wc -c < "$OUT")
MAGIC=$(od -An -tx1 -N8 "$OUT" 2>/dev/null | tr -d ' \n' || true)
echo "[pgo] raw profile: $OUT ($SIZE bytes)"
echo "[pgo] magic: ${MAGIC:-unknown}"
if [ "$MAGIC" != 8172666f72706cff ]; then
  echo "[pgo] WARNING: first 8 bytes are not the expected LLVM raw profile magic (8172666f72706cff); file still kept." >&2
fi
sha256sum "$OUT" 2>/dev/null || true

if [ -n "${PGO_RUNNER:-}" ]; then
  REMOTE=/tmp/$(basename "$OUT")
  SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
  echo "[pgo] copying to $PGO_RUNNER ..."
  if scp -q "$OUT" "$PGO_RUNNER:$REMOTE" && \
     scp -q "$SCRIPT_DIR/pgo_merge.sh" "$PGO_RUNNER:/tmp/pgo_merge.sh" && \
     ssh "$PGO_RUNNER" "bash /tmp/pgo_merge.sh $KIND '$REMOTE'"; then
    echo "[pgo] merged on $PGO_RUNNER"
    exit 0
  fi
  echo "[pgo] WARNING: remote copy/merge failed; merge it by hand (commands below)" >&2
fi

cat <<EOF
[pgo] next step: merge on the runner
  1. copy $OUT to the runner (scp or any shared path)
  2. on the runner, in the repo workspace:
       bash opt/pgo_merge.sh $KIND <path-to-raw>
  (or rerun this script with PGO_RUNNER=<ssh-target> to do both steps)
EOF
