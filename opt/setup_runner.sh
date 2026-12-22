#!/usr/bin/env bash
# opt/setup_runner.sh —— self-hosted Linux runner 依赖自检与首次安装（build-local.yml 调用）。
# 已有工具就跳过；缺的 apt 包用 root 或免密 sudo 安装。没有 sudo 时，LLVM 22 用 apt.llvm.org 的
# .deb 解包到 $K618_CACHE/host-tools/llvm22（不需要 root），并设好 LLVM_BIN/LIBCLANG_PATH/LD_LIBRARY_PATH。
# pahole 1.30、bindgen 0.72.1 是 6.18 GKI 构建所需版本（上游 build.yml 同款）；Rust 用 1.95.0
# （内置 LLVM 22.1.2，与 clang-22 对齐，内核 Rust 代码生成需要；含 arm64 gnu/musl 目标），
# 装在 $K618_CACHE/host-tools 里跨 run 保留。
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
K618_CACHE=${K618_CACHE:-$ROOT/../k618-cache}
CCACHE_DIR=${CCACHE_DIR:-$K618_CACHE/ccache}
JOBS=${JOBS:-6}
T=$K618_CACHE/host-tools
LLVM_ROOT=$T/llvm22
LLVM_PREFIX=$LLVM_ROOT/usr/lib/llvm-22

mkdir -p "$T/bin" "$K618_CACHE/tmp" "$CCACHE_DIR"

APT_PKGS="build-essential pkg-config bc bison flex libssl-dev libelf-dev libdw-dev zlib1g-dev cmake cpio lz4 zstd zip unzip openssl ccache kmod python3 clang-22 lld-22 llvm-22"
BASE_PKGS="build-essential pkg-config bc bison flex libssl-dev libelf-dev libdw-dev zlib1g-dev cmake cpio lz4 zstd zip unzip openssl ccache kmod python3"

MISSING=()
add_missing() { MISSING+=("$1"); }
for t in ccache bc bison flex cpio lz4 zstd zip unzip openssl cmake make gcc cc pkg-config python3 dpkg-deb; do
    command -v "$t" >/dev/null 2>&1 || add_missing "cmd:$t"
done
for h in /usr/include/openssl/ssl.h /usr/include/libelf.h /usr/include/elfutils/libdw.h /usr/include/zlib.h; do
    [ -f "$h" ] || add_missing "header:$h"
done
need_apt=0
[ "${#MISSING[@]}" -gt 0 ] && need_apt=1

if [ "$(id -u)" = 0 ]; then
    SUDO=""
    CAN_SUDO=1
elif sudo -n true 2>/dev/null; then
    SUDO="sudo -n"
    CAN_SUDO=1
else
    SUDO=""
    CAN_SUDO=0
fi

if [ "$need_apt" = 1 ]; then
    echo "setup_runner: host=$(uname -a)"
    echo "setup_runner: user=$(id -un) uid=$(id -u) can-sudo=$CAN_SUDO"
    echo "setup_runner: missing base deps (${#MISSING[@]}): ${MISSING[*]}"
    if [ "$CAN_SUDO" != 1 ]; then
        echo "::error::runner 缺少基础编译依赖且无法免密 sudo；eksik: ${MISSING[*]}；请手动安装：$BASE_PKGS（LLVM 22 源见 https://apt.llvm.org）"
        exit 1
    fi
    if ! grep -rqs 'llvm-toolchain-.*-22' /etc/apt/sources.list /etc/apt/sources.list.d 2>/dev/null; then
        curl -fsSL https://apt.llvm.org/llvm-snapshot.gpg.key | $SUDO tee /etc/apt/trusted.gpg.d/apt.llvm.org.asc >/dev/null
        # shellcheck disable=SC1091
        . /etc/os-release
        codename=${VERSION_CODENAME:-noble}
        echo "deb http://apt.llvm.org/${codename}/ llvm-toolchain-${codename}-22 main" | $SUDO tee /etc/apt/sources.list.d/llvm-22.list >/dev/null
    fi
    $SUDO apt-get update -qq
    # shellcheck disable=SC2086
    $SUDO apt-get install -y -qq $APT_PKGS
fi

install_llvm_userland() {
    local dl=$K618_CACHE/tmp/llvm22-debs
    echo "setup_runner: /usr/lib/llvm-22 yok ve sudo yok; LLVM 22 apt paketleri $LLVM_ROOT altına açılıyor (root gerekmez)..."
    rm -rf "$LLVM_ROOT" "$dl"
    mkdir -p "$LLVM_ROOT" "$dl"
    python3 -I - "$dl" "$LLVM_ROOT" <<'PY'
import gzip
import os
import subprocess
import sys
import urllib.request

dl, dest = sys.argv[1], sys.argv[2]
base = "https://apt.llvm.org/noble/"
url = base + "dists/llvm-toolchain-noble-22/main/binary-amd64/Packages.gz"
data = None
for attempt in range(3):
    try:
        data = gzip.decompress(urllib.request.urlopen(url, timeout=60).read()).decode("utf-8", "replace")
        break
    except Exception as exc:
        if attempt == 2:
            raise SystemExit(f"llvm22: Packages.gz indirilemedi: {exc}")
pkgs = {}
for block in data.split("\n\n"):
    d = {}
    for line in block.splitlines():
        if ": " in line:
            k, v = line.split(": ", 1)
            d[k] = v
    if "Package" in d:
        pkgs[d["Package"]] = d

want = ["clang-22", "lld-22", "llvm-22", "libclang1-22", "libclang-common-22-dev", "libclang-rt-22-dev"]
queue = list(want)
seen = set()
while queue:
    name = queue.pop(0)
    if name in seen:
        continue
    seen.add(name)
    d = pkgs.get(name)
    if not d:
        if name in want:
            raise SystemExit(f"llvm22: paket bulunamadi: {name}")
        continue
    fn = d["Filename"]
    out = os.path.join(dl, os.path.basename(fn))
    size = int(d.get("Size", "0"))
    if not os.path.exists(out) or os.path.getsize(out) != size:
        print(f"llvm22: indiriliyor {name} ({size / 1e6:.1f} MB)", flush=True)
        last = None
        for attempt in range(3):
            try:
                urllib.request.urlretrieve(base + fn, out + ".tmp")
                os.replace(out + ".tmp", out)
                last = None
                break
            except Exception as exc:
                last = exc
                if attempt == 2:
                    raise SystemExit(f"llvm22: {name} indirilemedi: {exc}")
    subprocess.run(["dpkg-deb", "-x", out, dest], check=True)
    for dep in d.get("Depends", "").split(","):
        dep = dep.strip()
        if not dep:
            continue
        n = dep.split()[0].split("(")[0].strip().split(":")[0]
        if n in pkgs and n not in seen:
            queue.append(n)
print(f"llvm22: {len(seen)} paket acildi", flush=True)
PY
}

if [ -x /usr/lib/llvm-22/bin/clang ]; then
    LLVM_DIR=/usr/lib/llvm-22
elif [ -x "$LLVM_PREFIX/bin/clang" ]; then
    LLVM_DIR=$LLVM_PREFIX
elif [ "$CAN_SUDO" = 1 ]; then
    if ! grep -rqs 'llvm-toolchain-.*-22' /etc/apt/sources.list /etc/apt/sources.list.d 2>/dev/null; then
        curl -fsSL https://apt.llvm.org/llvm-snapshot.gpg.key | $SUDO tee /etc/apt/trusted.gpg.d/apt.llvm.org.asc >/dev/null
        # shellcheck disable=SC1091
        . /etc/os-release
        codename=${VERSION_CODENAME:-noble}
        echo "deb http://apt.llvm.org/${codename}/ llvm-toolchain-${codename}-22 main" | $SUDO tee /etc/apt/sources.list.d/llvm-22.list >/dev/null
    fi
    $SUDO apt-get update -qq
    $SUDO apt-get install -y -qq clang-22 lld-22 llvm-22
    LLVM_DIR=/usr/lib/llvm-22
else
    install_llvm_userland
    LLVM_DIR=$LLVM_PREFIX
fi

LLVM_BIN=$LLVM_DIR/bin
LLVM_LIB=$LLVM_DIR/lib
if [ "$LLVM_DIR" = "$LLVM_PREFIX" ]; then
    SYSLIB=$LLVM_ROOT/usr/lib/x86_64-linux-gnu
    if ! (ldconfig -p 2>/dev/null | grep -q 'libpfm\.so\.4'); then
        mkdir -p "$K618_CACHE/tmp/extra-debs"
        if (cd "$K618_CACHE/tmp/extra-debs" && apt-get download libpfm4 >/dev/null 2>&1); then
            for d in "$K618_CACHE"/tmp/extra-debs/libpfm4_*.deb; do
                [ -f "$d" ] && dpkg-deb -x "$d" "$LLVM_ROOT"
            done
        else
            echo "::warning::libpfm4 indirilemedi (llvm araclari icin gerekebilir)"
        fi
    fi
    export LD_LIBRARY_PATH="$LLVM_LIB:$SYSLIB:$LLVM_ROOT/usr/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
    if [ ! -e "$LLVM_LIB/libclang.so" ] && [ -e "$LLVM_LIB/libclang-22.so.1" ]; then
        ln -sfn libclang-22.so.1 "$LLVM_LIB/libclang.so"
    fi
fi
LIBCLANG_PATH=$LLVM_LIB
export PATH="$LLVM_BIN:$T/bin:$HOME/.cargo/bin:$PATH"
export LIBCLANG_PATH

if [ -n "${GITHUB_PATH:-}" ]; then
    echo "$LLVM_BIN" >> "$GITHUB_PATH"
    echo "$T/bin" >> "$GITHUB_PATH"
    if [ -d "$HOME/.cargo/bin" ]; then echo "$HOME/.cargo/bin" >> "$GITHUB_PATH"; fi
fi
if [ -n "${GITHUB_ENV:-}" ]; then
    echo "LLVM_BIN=$LLVM_BIN" >> "$GITHUB_ENV"
    echo "LLVM_LIB=$LLVM_LIB" >> "$GITHUB_ENV"
    echo "LIBCLANG_PATH=$LIBCLANG_PATH" >> "$GITHUB_ENV"
    if [ -n "${LD_LIBRARY_PATH:-}" ]; then echo "LD_LIBRARY_PATH=$LD_LIBRARY_PATH" >> "$GITHUB_ENV"; fi
fi

for x in clang ld.lld llvm-nm llvm-strip llvm-ar llvm-objcopy llvm-profdata; do
    [ -x "$LLVM_BIN/$x" ] || { echo "::error::LLVM 22 eksik: $LLVM_BIN/$x"; exit 1; }
done
"$LLVM_BIN/clang" --version | head -n 2
"$LLVM_BIN/ld.lld" --version | head -n 1
if ldd "$LLVM_BIN/clang" "$LLVM_BIN/ld.lld" "$LLVM_BIN/llvm-nm" 2>/dev/null | grep -q 'not found'; then
    ldd "$LLVM_BIN/clang" "$LLVM_BIN/ld.lld" "$LLVM_BIN/llvm-nm" 2>&1 | grep 'not found' || true
    echo "::error::LLVM 22 için sistem kütüphanesi eksik (yukarıda)"
    exit 1
fi

if [ ! -x "$T/bin/pahole" ]; then
    echo "构建 pahole 1.30（BTF 需要；仅首次）..."
    rm -rf "$K618_CACHE/tmp/dwarves"
    git clone -q --depth 1 --branch v1.30 --recurse-submodules --shallow-submodules \
        https://github.com/acmel/dwarves "$K618_CACHE/tmp/dwarves"
    cmake -S "$K618_CACHE/tmp/dwarves" -B "$K618_CACHE/tmp/dwarves/build" -DCMAKE_BUILD_TYPE=Release -D__LIB=lib \
        -DBUILD_SHARED_LIBS=OFF -DCMAKE_INSTALL_PREFIX="$T" >/dev/null
    make -C "$K618_CACHE/tmp/dwarves/build" -j"$JOBS" >/dev/null
    make -C "$K618_CACHE/tmp/dwarves/build" install >/dev/null
    rm -rf "$K618_CACHE/tmp/dwarves"
fi

RUST_VERSION=1.95.0
RUST_TARGETS="aarch64-unknown-linux-gnu aarch64-unknown-linux-musl"
if ! command -v rustc >/dev/null 2>&1 || ! rustc --version | grep -q ' 1\.95\.0 '; then
    if command -v rustup >/dev/null 2>&1; then
        rustup toolchain install "$RUST_VERSION" --profile minimal --component rust-src --component rustfmt >/dev/null
        rustup default "$RUST_VERSION" >/dev/null
    else
        curl -fsSL https://sh.rustup.rs | sh -s -- -y --profile minimal --default-toolchain "$RUST_VERSION" --component rust-src --component rustfmt >/dev/null
        if [ -n "${GITHUB_PATH:-}" ]; then echo "$HOME/.cargo/bin" >> "$GITHUB_PATH"; fi
    fi
    export PATH="$HOME/.cargo/bin:$PATH"
fi
if command -v rustup >/dev/null 2>&1; then
    rustup target add --toolchain "$RUST_VERSION" $RUST_TARGETS >/dev/null
fi

if [ ! -x "$T/bin/bindgen" ]; then
    echo "构建 bindgen 0.72.1（仅首次）..."
    cargo install -q bindgen-cli --version 0.72.1 --locked --root "$T"
fi

pahole --version
rustc --version
bindgen --version
