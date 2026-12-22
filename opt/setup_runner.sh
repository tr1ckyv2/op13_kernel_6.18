#!/usr/bin/env bash
# opt/setup_runner.sh —— self-hosted Linux runner 依赖自检与首次安装（build-local.yml 调用）。
# 已有工具就跳过；缺的 apt 包用 root 或免密 sudo 安装。pahole 1.30、bindgen 0.72.1 与 Rust 1.91.1
# 是 6.18 GKI 构建所需版本（上游 build.yml 同款），装在 $K618_CACHE/host-tools 里跨 run 保留。
set -euo pipefail

K618_CACHE=${K618_CACHE:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/../k618-cache}
CCACHE_DIR=${CCACHE_DIR:-$K618_CACHE/ccache}
JOBS=${JOBS:-6}
T=$K618_CACHE/host-tools

mkdir -p "$T/bin" "$K618_CACHE/tmp" "$CCACHE_DIR"
export PATH="$T/bin:$HOME/.cargo/bin:$PATH"
if [ -n "${GITHUB_PATH:-}" ]; then
    echo "$T/bin" >> "$GITHUB_PATH"
    if [ -d "$HOME/.cargo/bin" ]; then echo "$HOME/.cargo/bin" >> "$GITHUB_PATH"; fi
fi

APT_PKGS="build-essential pkg-config bc bison flex libssl-dev libelf-dev libdw-dev zlib1g-dev cmake cpio lz4 zstd zip unzip openssl ccache kmod python3 clang-22 lld-22 llvm-22"

MISSING=()
add_missing() { MISSING+=("$1"); }
[ -x /usr/lib/llvm-22/bin/clang ] || add_missing "/usr/lib/llvm-22/bin/clang"
for t in ccache bc bison flex cpio lz4 zstd zip unzip openssl cmake make gcc cc pkg-config python3; do
    command -v "$t" >/dev/null 2>&1 || add_missing "cmd:$t"
done
for h in /usr/include/openssl/ssl.h /usr/include/libelf.h /usr/include/elfutils/libdw.h /usr/include/zlib.h; do
    [ -f "$h" ] || add_missing "header:$h"
done
need_apt=0
[ "${#MISSING[@]}" -gt 0 ] && need_apt=1

if [ "$need_apt" = 1 ]; then
    echo "setup_runner: host=$(uname -a)"
    echo "setup_runner: user=$(id -un) uid=$(id -u) sudo-n=$(sudo -n true 2>&1 && echo yes || echo no)"
    echo "setup_runner: missing (${#MISSING[@]}): ${MISSING[*]}"
    if command -v clang >/dev/null 2>&1; then clang --version | head -n 1; fi
    if command -v gcc >/dev/null 2>&1; then gcc --version | head -n 1; fi
    if [ "$(id -u)" = 0 ]; then
        SUDO=""
    elif sudo -n true 2>/dev/null; then
        SUDO="sudo -n"
    else
        echo "::error::runner 缺少编译依赖且无法免密 sudo；eksik: ${MISSING[*]}；请手动安装：$APT_PKGS（LLVM 22 源见 https://apt.llvm.org）"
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

if ! command -v rustc >/dev/null 2>&1 || ! rustc --version | grep -q '1\.91\.1'; then
    if command -v rustup >/dev/null 2>&1; then
        rustup toolchain install 1.91.1 --profile minimal --component rust-src --component rustfmt >/dev/null
        rustup default 1.91.1 >/dev/null
    else
        curl -fsSL https://sh.rustup.rs | sh -s -- -y --profile minimal --default-toolchain 1.91.1 --component rust-src --component rustfmt >/dev/null
        if [ -n "${GITHUB_PATH:-}" ]; then echo "$HOME/.cargo/bin" >> "$GITHUB_PATH"; fi
    fi
    export PATH="$HOME/.cargo/bin:$PATH"
fi

if [ ! -x "$T/bin/bindgen" ]; then
    echo "构建 bindgen 0.72.1（仅首次）..."
    cargo install -q bindgen-cli --version 0.72.1 --locked --root "$T"
fi

/usr/lib/llvm-22/bin/clang --version | head -n 1
pahole --version
rustc --version
bindgen --version
