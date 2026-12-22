#!/usr/bin/env bash
# Merge a raw PGO profile into the runner profile cache
# ($K618_CACHE/pgo/vmlinux.profdata), using LLVM 22's llvm-profdata.
#
# Usage (on the runner):
#   bash opt/pgo_merge.sh b1 RAW [RAW...]          # pgo=gen raw -> B1 profile
#   bash opt/pgo_merge.sh cs RAW [RAW...]          # pgo=csgen raw -> B1+CS profile
#   bash opt/pgo_merge.sh cs --base BASE.profdata RAW [RAW...]
#   bash opt/pgo_merge.sh show                      # print current profile stats
#
# b1 writes $K618_CACHE/pgo/vmlinux.profdata and keeps a copy in
# vmlinux-b1-only.profdata (the cs mode uses that copy as its base by default).
# The previous vmlinux.profdata is kept as vmlinux-prev.profdata.
# Do not pass -sparse: kernel profiles are merged without it.
set -euo pipefail

usage() {
  sed -n '2,19p' "$0" | sed 's/^# \{0,1\}//'
  exit "${1:-0}"
}

[ $# -ge 1 ] || usage 2
MODE=$1
shift
BASE=""
RAWS=()
while [ $# -gt 0 ]; do
  case "$1" in
    --base) BASE=${2:-}; [ -n "$BASE" ] || { echo "[pgo] --base needs a path" >&2; exit 2; }; shift 2 ;;
    --base=*) BASE=${1#--base=}; shift ;;
    -h|--help) usage 0 ;;
    -*) echo "[pgo] unknown option: $1" >&2; usage 2 ;;
    *) RAWS+=("$1"); shift ;;
  esac
done

if [ -z "${K618_CACHE:-}" ]; then
  for c in "$PWD/../k618-cache" \
           "$HOME/actions-runnerkernel/_work/op13_kernel_6.18/k618-cache" \
           "/home/tr1ckyv2/actions-runnerkernel/_work/op13_kernel_6.18/k618-cache"; do
    if [ -d "$c" ]; then
      K618_CACHE=$c
      break
    fi
  done
fi
if [ -z "${K618_CACHE:-}" ] || [ ! -d "$K618_CACHE" ]; then
  echo "[pgo] K618_CACHE not found; set K618_CACHE=/path/to/k618-cache" >&2
  exit 1
fi

PD=""
for c in "${LLVM_PROFDATA:-}" \
         "$K618_CACHE/host-tools/llvm22/usr/lib/llvm-22/bin/llvm-profdata" \
         "/usr/lib/llvm-22/bin/llvm-profdata" \
         "$(command -v llvm-profdata-22 2>/dev/null || true)" \
         "$(command -v llvm-profdata 2>/dev/null || true)"; do
  if [ -n "$c" ] && [ -x "$c" ]; then
    PD=$c
    break
  fi
done
if [ -z "$PD" ]; then
  echo "[pgo] llvm-profdata (LLVM 22) not found; set LLVM_PROFDATA=/path/to/llvm-profdata" >&2
  exit 1
fi

PGO_DIR=${OP13_PGO_DIR:-$K618_CACHE/pgo}
mkdir -p "$PGO_DIR"
PROFILE=$PGO_DIR/vmlinux.profdata
B1=$PGO_DIR/vmlinux-b1-only.profdata
PREV=$PGO_DIR/vmlinux-prev.profdata

total_functions() {
  "$PD" show "$1" 2>/dev/null | awk '/Total functions:/{print $3; exit}'
}

total_cs_functions() {
  "$PD" show --showcs "$1" 2>/dev/null | awk '/Total functions:/{print $3; exit}'
}

echo "[pgo] cache: $K618_CACHE"
echo "[pgo] llvm-profdata: $PD ($("$PD" --version 2>/dev/null | grep -m1 -i 'version' || echo '?'))"

if [ "$MODE" = show ]; then
  [ -s "$PROFILE" ] || { echo "[pgo] no profile at $PROFILE" >&2; exit 1; }
  echo "[pgo] profile: $PROFILE ($(stat -c %s "$PROFILE") bytes)"
  echo "[pgo] Total functions: $(total_functions "$PROFILE" || echo '?')"
  echo "[pgo] Total CS functions: $(total_cs_functions "$PROFILE" || echo '?')"
  sha256sum "$PROFILE"
  exit 0
fi

case "$MODE" in
  b1|cs) ;;
  *) echo "[pgo] unknown mode '$MODE' (use b1, cs or show)" >&2; usage 2 ;;
esac
[ ${#RAWS[@]} -ge 1 ] || { echo "[pgo] no raw profile given" >&2; usage 2; }
for f in "${RAWS[@]}"; do
  [ -s "$f" ] || { echo "[pgo] raw file missing or empty: $f" >&2; exit 1; }
done

TMP="$PGO_DIR/.vmlinux.$$.profdata"
cleanup() {
  rm -f "$TMP"
}
trap cleanup EXIT

if [ "$MODE" = b1 ]; then
  echo "[pgo] merging ${#RAWS[@]} raw file(s) -> B1 profile"
  "$PD" merge -o "$TMP" "${RAWS[@]}"
  N=$(total_functions "$TMP" || true)
  if [ "${N:-0}" -le 0 ]; then
    echo "[pgo] ERROR: merged profile has no functions (Total functions=${N:-?})" >&2
    exit 1
  fi
  if [ -s "$PROFILE" ]; then
    cp -f "$PROFILE" "$PREV"
    echo "[pgo] previous profile saved: $PREV"
  fi
  cp -f "$TMP" "$B1"
  mv -f "$TMP" "$PROFILE"
  chmod 0644 "$PROFILE" "$B1"
  echo "[pgo] B1 profile: $PROFILE ($(stat -c %s "$PROFILE") bytes, $N functions)"
  sha256sum "$PROFILE" "$B1"
  cat <<EOF
[pgo] next step: run the csgen build
  mode=full, lto=full, pgo=csgen, pgo_profile= (empty, uses $PROFILE)
  after booting it, collect again with: bash opt/pgo_collect.sh -k cs
EOF
  exit 0
fi

# cs mode: merge the base B1 profile with the CS raw profile.
if [ -z "$BASE" ]; then
  if [ -s "$B1" ]; then
    BASE=$B1
  elif [ -s "$PROFILE" ]; then
    BASE=$PROFILE
  else
    echo "[pgo] ERROR: base B1 profile not found ($B1); run 'b1' first or pass --base" >&2
    exit 1
  fi
fi
[ -s "$BASE" ] || { echo "[pgo] base profile missing or empty: $BASE" >&2; exit 1; }
echo "[pgo] merging base $BASE + ${#RAWS[@]} cs raw file(s)"
"$PD" merge "$BASE" "${RAWS[@]}" -o "$TMP"
N=$(total_functions "$TMP" || true)
CS=$(total_cs_functions "$TMP" || true)
echo "[pgo] Total functions: ${N:-?}; Total CS functions: ${CS:-?}"
if [ "${CS:-0}" -le 0 ]; then
  echo "[pgo] ERROR: merged profile has no CS-PGO data (Total CS functions=${CS:-?}); $PROFILE not changed" >&2
  exit 1
fi
if [ -s "$PROFILE" ] && [ "$PROFILE" != "$BASE" ]; then
  cp -f "$PROFILE" "$PREV"
  echo "[pgo] previous profile saved: $PREV"
fi
if [ ! -s "$B1" ]; then
  cp -f "$BASE" "$B1"
fi
mv -f "$TMP" "$PROFILE"
chmod 0644 "$PROFILE"
echo "[pgo] B1+CS profile: $PROFILE ($(stat -c %s "$PROFILE") bytes)"
sha256sum "$PROFILE"
cat <<EOF
[pgo] next step: run the use build
  mode=full, lto=full, pgo=use, pgo_profile= (empty, uses $PROFILE)
  expect the log to show: CS-PGO data detected ... and profile-use flags added
EOF
