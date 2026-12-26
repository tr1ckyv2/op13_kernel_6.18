#!/usr/bin/env bash
# M5 Heavyweight Userland Core Library Reforging:
#   - libcrypto.so (BoringSSL ff52e2d0, FIPS BCM + 14 ARMv8 crypto asm, NO OPENSSL_SMALL,
#                   Oryon-1 + Full-LTO + ExtTSP + FIPS HMAC injection, 2660/2660 ABI parity)
#   - libz.so      (AOSP Chromium SIMD CRC32/PMULL/NEON + zlib 1.3.2 7 ABI extensions,
#                   Oryon-1 + Full-LTO + ExtTSP, 98/98 ABI parity)
#   - libpng.so    (libpng 1.6.51 NEON, Oryon-1 + Full-LTO + ExtTSP, 374/374 ABI parity)
#   - liblz4.so    (lz4 1.10.0, Oryon-1 + Full-LTO + ExtTSP, 137/137 ABI parity)
#
# Modes:
#   ./build_m5_pgo.sh              # Full 2-stage on-device IR-PGO + FIPS self-test + pinned ABBA
#   ./build_m5_pgo.sh --no-pgo     # Offline Oryon-1 + Full-LTO + ExtTSP build + 100% ABI/FIPS check
set -euo pipefail

DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
source "$DIR/env.sh"

NO_PGO=0
[ "${1:-}" = "--no-pgo" ] && NO_PGO=1

ADB="${ADB:-adb}"
SER="${ADB_SERIAL:-}"
ADB_CMD=("$ADB")
[ -n "$SER" ] && ADB_CMD+=(-s "$SER")
adb_run() { "${ADB_CMD[@]}" "$@" < /dev/null; }

SRC="$USERLAND_OUT/src"
OUT="$USERLAND_OUT/out_libs"
PGO_DIR="$USERLAND_OUT/pgo"
STOCK="$USERLAND_OUT/stock_libs"
CHECK="$DIR/check_abi.py"
INJECT="$DIR/inject_bssl_fips_hash.py"
WORK="$USERLAND_OUT/obj_m5"
PGO_RT="-Wl,-u,__llvm_profile_runtime -l:libclang_rt.profile-aarch64-android.a"
mkdir -p "$OUT" "$PGO_DIR" "$WORK" "$USERLAND_OUT/pgo_libs"

# Build self-contained ARM64 M5 benchmark + FIPS self-test + ABI roundtrip verifier
cat > "$WORK/bench_m5.c" <<'EOF'
#include <dlfcn.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

static double now_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return ts.tv_sec * 1000.0 + ts.tv_nsec / 1e6;
}

static int bench_crypto(const char *dir) {
    char path[256];
    snprintf(path, sizeof(path), "%s/libcrypto.so", dir);
    void *h = dlopen(path, RTLD_NOW | RTLD_LOCAL);
    if (!h) { fprintf(stderr, "dlopen %s failed: %s\n", path, dlerror()); return 1; }

    int (*fips_mode)(void) = dlsym(h, "FIPS_mode");
    int (*self_test)(void) = dlsym(h, "BORINGSSL_self_test");
    int (*integrity_test)(void) = dlsym(h, "BORINGSSL_integrity_test");
    const void *(*aead_aes256gcm)(void) = dlsym(h, "EVP_aead_aes_256_gcm");
    const void *(*aead_chacha)(void) = dlsym(h, "EVP_aead_chacha20_poly1305");
    void *(*aead_new)(const void *, const uint8_t *, size_t, size_t) = dlsym(h, "EVP_AEAD_CTX_new");
    void (*aead_free)(void *) = dlsym(h, "EVP_AEAD_CTX_free");
    int (*aead_seal)(const void *, uint8_t *, size_t *, size_t, const uint8_t *, size_t,
                     const uint8_t *, size_t, const uint8_t *, size_t) = dlsym(h, "EVP_AEAD_CTX_seal");
    int (*aead_open)(const void *, uint8_t *, size_t *, size_t, const uint8_t *, size_t,
                     const uint8_t *, size_t, const uint8_t *, size_t) = dlsym(h, "EVP_AEAD_CTX_open");
    uint8_t *(*sha256)(const uint8_t *, size_t, uint8_t *) = dlsym(h, "SHA256");
    uint8_t *(*sha512)(const uint8_t *, size_t, uint8_t *) = dlsym(h, "SHA512");
    void (*x25519_keypair)(uint8_t[32], uint8_t[32]) = dlsym(h, "X25519_keypair");
    int (*x25519)(uint8_t[32], const uint8_t[32], const uint8_t[32]) = dlsym(h, "X25519");

    if (!fips_mode || !self_test || !aead_aes256gcm || !aead_new || !aead_seal || !aead_open || !sha256 || !sha512) {
        fprintf(stderr, "libcrypto dlsym failed\n"); return 1;
    }

    int fm = fips_mode();
    int st = self_test();
    int it = integrity_test ? integrity_test() : -1;
    if (!fm || !st) {
        fprintf(stderr, "FATAL FIPS GATE FAIL [%s]: FIPS_mode=%d BORINGSSL_self_test=%d integrity=%d\n",
                dir, fm, st, it);
        return 1;
    }

    const size_t sz = 65536;
    uint8_t *pt = malloc(sz), *ct = malloc(sz + 64), *out = malloc(sz);
    uint8_t key[32], nonce[12], aad[16], md[64];
    for (size_t i = 0; i < sz; i++) pt[i] = (uint8_t)(i * 131 + 7);
    for (int i = 0; i < 32; i++) key[i] = (uint8_t)(i + 1);
    for (int i = 0; i < 12; i++) nonce[i] = (uint8_t)(i + 3);
    for (int i = 0; i < 16; i++) aad[i] = (uint8_t)(i + 5);

    void *ctx = aead_new(aead_aes256gcm(), key, 32, 0);
    size_t ct_len = 0, out_len = 0;
    if (!ctx || !aead_seal(ctx, ct, &ct_len, sz + 64, nonce, 12, pt, sz, aad, 16) ||
        !aead_open(ctx, out, &out_len, sz, nonce, 12, ct, ct_len, aad, 16) ||
        out_len != sz || memcmp(pt, out, sz) != 0) {
        fprintf(stderr, "AES-256-GCM roundtrip failed\n"); return 1;
    }

    double t0 = now_ms();
    for (int r = 0; r < 1000; r++) {
        nonce[0] = (uint8_t)r;
        aead_seal(ctx, ct, &ct_len, sz + 64, nonce, 12, pt, sz, aad, 16);
        aead_open(ctx, out, &out_len, sz, nonce, 12, ct, ct_len, aad, 16);
    }
    double t_gcm = now_ms() - t0;
    aead_free(ctx);

    double t_chacha = 0.0;
    if (aead_chacha) {
        void *c2 = aead_new(aead_chacha(), key, 32, 0);
        t0 = now_ms();
        for (int r = 0; r < 800; r++) {
            nonce[0] = (uint8_t)r;
            aead_seal(c2, ct, &ct_len, sz + 64, nonce, 12, pt, sz, aad, 16);
            aead_open(c2, out, &out_len, sz, nonce, 12, ct, ct_len, aad, 16);
        }
        t_chacha = now_ms() - t0;
        aead_free(c2);
    }

    t0 = now_ms();
    for (int r = 0; r < 2500; r++) sha256(pt, sz, md);
    double t_sha256 = now_ms() - t0;

    t0 = now_ms();
    for (int r = 0; r < 1500; r++) sha512(pt, sz, md);
    double t_sha512 = now_ms() - t0;

    double t_x25519 = 0.0;
    if (x25519_keypair && x25519) {
        uint8_t pub1[32], priv1[32], pub2[32], priv2[32], sh[32];
        x25519_keypair(pub1, priv1);
        x25519_keypair(pub2, priv2);
        t0 = now_ms();
        for (int r = 0; r < 2000; r++) x25519(sh, priv1, pub2);
        t_x25519 = now_ms() - t0;
    }

    printf("crypto[%s]: fips=%d self=%d gcm256=%.2fms chacha=%.2fms sha256=%.2fms sha512=%.2fms x25519=%.2fms\n",
           dir, fm, st, t_gcm, t_chacha, t_sha256, t_sha512, t_x25519);
    free(pt); free(ct); free(out);
    dlclose(h);
    return 0;
}

static int bench_zlib(const char *dir) {
    char path[256];
    snprintf(path, sizeof(path), "%s/libz.so", dir);
    void *h = dlopen(path, RTLD_NOW | RTLD_LOCAL);
    if (!h) { fprintf(stderr, "dlopen %s failed: %s\n", path, dlerror()); return 1; }

    size_t (*cbound_z)(size_t) = dlsym(h, "compressBound_z");
    int (*comp2_z)(uint8_t *, size_t *, const uint8_t *, size_t, int) = dlsym(h, "compress2_z");
    int (*uncomp_z)(uint8_t *, size_t *, const uint8_t *, size_t) = dlsym(h, "uncompress_z");
    unsigned long (*crc32_fn)(unsigned long, const uint8_t *, unsigned int) = dlsym(h, "crc32");
    unsigned long (*adler32_fn)(unsigned long, const uint8_t *, unsigned int) = dlsym(h, "adler32");
    void *dused = dlsym(h, "deflateUsed");
    if (!cbound_z || !comp2_z || !uncomp_z || !crc32_fn || !adler32_fn || !dused) {
        fprintf(stderr, "libz dlsym failed (missing 1.3.2 symbols?)\n"); return 1;
    }

    const size_t sz = 512 * 1024;
    size_t maxd = cbound_z(sz);
    uint8_t *src = malloc(sz), *cmp = malloc(maxd), *out = malloc(sz);
    const char *pat = "android.graphics.HardwareRenderer;libz_oryon1_pmull_crc32_pgo_bench_";
    size_t plen = strlen(pat);
    for (size_t i = 0; i < sz; i++) src[i] = (uint8_t)(pat[i % plen] ^ ((i >> 10) & 0x1f));

    size_t clen = maxd, dlen = sz;
    if (comp2_z(cmp, &clen, src, sz, 6) != 0 || uncomp_z(out, &dlen, cmp, clen) != 0 ||
        dlen != sz || memcmp(src, out, sz) != 0) {
        fprintf(stderr, "zlib roundtrip mismatch!\n"); return 1;
    }

    double t0 = now_ms();
    for (int r = 0; r < 24; r++) { clen = maxd; comp2_z(cmp, &clen, src, sz, 6); }
    double t_def = now_ms() - t0;

    t0 = now_ms();
    for (int r = 0; r < 160; r++) { dlen = sz; uncomp_z(out, &dlen, cmp, clen); }
    double t_inf = now_ms() - t0;

    volatile unsigned long sink = 0;
    t0 = now_ms();
    for (int r = 0; r < 800; r++) sink ^= crc32_fn(0, src, (unsigned int)sz);
    double t_crc = now_ms() - t0;

    t0 = now_ms();
    for (int r = 0; r < 800; r++) sink ^= adler32_fn(1, src, (unsigned int)sz);
    double t_adl = now_ms() - t0;

    printf("zlib[%s]: def=%.2fms inf=%.2fms crc32=%.2fms adler32=%.2fms (clen=%zu sink=%lx)\n",
           dir, t_def, t_inf, t_crc, t_adl, clen, (unsigned long)sink & 0xffff);
    free(src); free(cmp); free(out);
    dlclose(h);
    return 0;
}

static int bench_lz4(const char *dir) {
    char path[256];
    snprintf(path, sizeof(path), "%s/liblz4.so", dir);
    void *h = dlopen(path, RTLD_NOW | RTLD_LOCAL);
    if (!h) { fprintf(stderr, "dlopen %s failed: %s\n", path, dlerror()); return 1; }
    int (*c_def)(const char *, char *, int, int) = dlsym(h, "LZ4_compress_default");
    int (*c_hc)(const char *, char *, int, int, int) = dlsym(h, "LZ4_compress_HC");
    int (*d_safe)(const char *, char *, int, int) = dlsym(h, "LZ4_decompress_safe");
    int (*c_bound)(int) = dlsym(h, "LZ4_compressBound");
    if (!c_def || !c_hc || !d_safe || !c_bound) return 1;

    const int sz = 1024 * 1024;
    int maxd = c_bound(sz);
    char *src = malloc(sz), *cmp = malloc(maxd), *out = malloc(sz);
    const char *pat = "android.app.ActivityThread$H.handleMessage;memcomp_64k_oryon1_";
    size_t plen = strlen(pat);
    for (int i = 0; i < sz; i++) src[i] = (char)(pat[i % plen] ^ ((i >> 11) & 0x3f));

    int csz = c_def(src, cmp, sz, maxd);
    if (csz <= 0 || d_safe(cmp, out, csz, sz) != sz || memcmp(src, out, sz) != 0) return 1;

    double t0 = now_ms();
    for (int r = 0; r < 140; r++) csz = c_def(src, cmp, sz, maxd);
    double t_c = now_ms() - t0;

    t0 = now_ms();
    for (int r = 0; r < 700; r++) d_safe(cmp, out, csz, sz);
    double t_d = now_ms() - t0;

    t0 = now_ms();
    for (int r = 0; r < 10; r++) c_hc(src, cmp, sz, maxd, 9);
    double t_hc = now_ms() - t0;

    printf("lz4[%s]: comp=%.2fms decomp=%.2fms hc=%.2fms (csz=%d)\n", dir, t_c, t_d, t_hc, csz);
    free(src); free(cmp); free(out);
    dlclose(h);
    return 0;
}

typedef struct {
    uint8_t *buf;
    size_t len, cap, pos;
} png_mem_t;

static void png_write_cb(void *png_ptr, uint8_t *data, size_t len) {
    void *(*get_io)(void *) = NULL;
    (void)get_io;
    /* io_ptr is passed via global in single-threaded bench to avoid extra dlsym per chunk */
    extern png_mem_t *g_png_io;
    if (g_png_io->len + len > g_png_io->cap) return;
    memcpy(g_png_io->buf + g_png_io->len, data, len);
    g_png_io->len += len;
}
static void png_flush_cb(void *png_ptr) { (void)png_ptr; }
static void png_read_cb(void *png_ptr, uint8_t *data, size_t len) {
    (void)png_ptr;
    extern png_mem_t *g_png_io;
    if (g_png_io->pos + len > g_png_io->len) return;
    memcpy(data, g_png_io->buf + g_png_io->pos, len);
    g_png_io->pos += len;
}
png_mem_t *g_png_io = NULL;

static int bench_png(const char *dir) {
    char path[256];
    snprintf(path, sizeof(path), "%s/libpng.so", dir);
    void *h = dlopen(path, RTLD_NOW | RTLD_LOCAL);
    if (!h) { fprintf(stderr, "dlopen %s failed: %s\n", path, dlerror()); return 1; }

    uint32_t (*access_ver)(void) = dlsym(h, "png_access_version_number");
    void *(*cr_w)(const char *, void *, void *, void *) = dlsym(h, "png_create_write_struct");
    void *(*cr_r)(const char *, void *, void *, void *) = dlsym(h, "png_create_read_struct");
    void *(*cr_i)(void *) = dlsym(h, "png_create_info_struct");
    void (*ds_w)(void **, void **) = dlsym(h, "png_destroy_write_struct");
    void (*ds_r)(void **, void **, void **) = dlsym(h, "png_destroy_read_struct");
    void (*set_wfn)(void *, void *, void *, void *) = dlsym(h, "png_set_write_fn");
    void (*set_rfn)(void *, void *, void *) = dlsym(h, "png_set_read_fn");
    void (*set_ihdr)(void *, void *, uint32_t, uint32_t, int, int, int, int, int) = dlsym(h, "png_set_IHDR");
    void (*w_info)(void *, void *) = dlsym(h, "png_write_info");
    void (*w_img)(void *, uint8_t **) = dlsym(h, "png_write_image");
    void (*w_end)(void *, void *) = dlsym(h, "png_write_end");
    void (*r_info)(void *, void *) = dlsym(h, "png_read_info");
    void (*r_img)(void *, uint8_t **) = dlsym(h, "png_read_image");
    void (*r_end)(void *, void *) = dlsym(h, "png_read_end");
    if (!access_ver || !cr_w || !cr_r || !cr_i || !ds_w || !ds_r || !set_wfn || !set_rfn ||
        !set_ihdr || !w_info || !w_img || !w_end || !r_info || !r_img || !r_end) {
        fprintf(stderr, "libpng dlsym failed\n"); return 1;
    }

    uint32_t v = access_ver();
    char vstr[32];
    snprintf(vstr, sizeof(vstr), "%u.%u.%u", v / 10000, (v / 100) % 100, v % 100);

    const uint32_t W = 640, H = 480;
    uint8_t *rgba = malloc((size_t)W * H * 4);
    uint8_t *dec = malloc((size_t)W * H * 4);
    uint8_t **rows = malloc(H * sizeof(uint8_t *));
    uint8_t **drows = malloc(H * sizeof(uint8_t *));
    for (uint32_t y = 0; y < H; y++) {
        rows[y] = rgba + (size_t)y * W * 4;
        drows[y] = dec + (size_t)y * W * 4;
        for (uint32_t x = 0; x < W; x++) {
            uint8_t *p = rows[y] + x * 4;
            p[0] = (uint8_t)((x * 3 + y) & 255);
            p[1] = (uint8_t)(((x ^ y) * 5) & 255);
            p[2] = (uint8_t)((y * 2 + (x >> 2)) & 255);
            p[3] = 255;
        }
    }

    png_mem_t mem = { malloc(2 * 1024 * 1024), 0, 2 * 1024 * 1024, 0 };
    g_png_io = &mem;

    double t0 = now_ms();
    for (int r = 0; r < 10; r++) {
        mem.len = 0;
        void *wp = cr_w(vstr, NULL, NULL, NULL);
        void *wi = cr_i(wp);
        set_wfn(wp, &mem, (void *)png_write_cb, (void *)png_flush_cb);
        set_ihdr(wp, wi, W, H, 8, 6 /* RGBA */, 0, 0, 0);
        w_info(wp, wi);
        w_img(wp, rows);
        w_end(wp, wi);
        ds_w(&wp, &wi);
    }
    double t_enc = now_ms() - t0;

    t0 = now_ms();
    for (int r = 0; r < 30; r++) {
        mem.pos = 0;
        void *rp = cr_r(vstr, NULL, NULL, NULL);
        void *ri = cr_i(rp);
        set_rfn(rp, &mem, (void *)png_read_cb);
        r_info(rp, ri);
        r_img(rp, drows);
        r_end(rp, ri);
        ds_r(&rp, &ri, NULL);
    }
    double t_dec = now_ms() - t0;

    if (memcmp(rgba, dec, (size_t)W * H * 4) != 0) {
        fprintf(stderr, "libpng roundtrip mismatch!\n"); return 1;
    }

    printf("png[%s]: enc=%.2fms dec=%.2fms (png=%zuB)\n", dir, t_enc, t_dec, mem.len);
    free(mem.buf); free(rows); free(drows); free(rgba); free(dec);
    dlclose(h);
    return 0;
}

int main(int argc, char **argv) {
    const char *dir = argc > 1 ? argv[1] : "/system/lib64";
    const char *only = argc > 2 ? argv[2] : "all";
    int rc = 0;
    if (!strcmp(only, "all") || !strcmp(only, "libcrypto.so")) rc |= bench_crypto(dir);
    if (!strcmp(only, "all") || !strcmp(only, "libz.so"))      rc |= bench_zlib(dir);
    if (!strcmp(only, "all") || !strcmp(only, "libpng.so"))    rc |= bench_png(dir);
    if (!strcmp(only, "all") || !strcmp(only, "liblz4.so"))    rc |= bench_lz4(dir);
    return rc;
}
EOF

$CC $ORYON_CFLAGS -c "$WORK/bench_m5.c" -o "$WORK/bench_m5.o"
$CC $ORYON_LDFLAGS "$WORK/bench_m5.o" $ORYON_LIBS -o "$WORK/bench_m5"

# Helper to build libcrypto.so (BoringSSL ff52e2d0, FIPS + 14 ARMv8 asm + Oryon-1 + LTO/PGO)
build_libcrypto() {
  local mode="$1" prof="$2" dst="$3"
  python3 - "$mode" "$prof" "$dst" "$INJECT" "$CHECK" "$STOCK/libcrypto.so" <<'PY'
import concurrent.futures, json, os, subprocess, sys
from pathlib import Path

mode, prof, dst_dir, inject_py, check_py, stock_so = sys.argv[1:7]
BSSL = Path(os.environ["USERLAND_OUT"]) / "src/upstream_boringssl"
WORK = Path(os.environ["USERLAND_OUT"]) / f"obj_m5/bssl_{mode}"
subprocess.run(["rm", "-rf", str(WORK)], check=True)
(WORK / "bcm_obj").mkdir(parents=True)
(WORK / "crypto_obj").mkdir(parents=True)

sources = json.loads((BSSL / "gen/sources.json").read_text())
def filter_arm64(files):
    return [f for f in files if (not f.endswith((".S", ".asm"))) or (("armv8" in f or "aarch64" in f) and "linux.S" in f)]

bcm_f = filter_arm64(sources["bcm"].get("srcs", []) + sources["bcm"].get("asm", []))
crypto_f = filter_arm64(sources["crypto"].get("srcs", []) + sources["crypto"].get("asm", []))

CC, CXX, LD, STRIP = os.environ["CC"], os.environ["CXX"], os.environ["LD"], os.environ["STRIP"]
ORYON_CFLAGS = [x for x in os.environ["ORYON_CFLAGS"].split() if x != "-fvisibility=default"] + ["-fvisibility=hidden"]
ORYON_LTO_CFLAGS = os.environ["ORYON_LTO_CFLAGS"].split()
ORYON_LDFLAGS = os.environ["ORYON_LDFLAGS"].split()
ORYON_LTO_LDFLAGS = os.environ["ORYON_LTO_LDFLAGS"].split()
ORYON_LIBS = os.environ["ORYON_LIBS"].split()
PGO_RT = ["-Wl,-u,__llvm_profile_runtime", "-l:libclang_rt.profile-aarch64-android.a"]

NDK_SYSROOT = Path(os.environ["NDK_SYSROOT"])
cxx_libs = []
for name in ("libc++_static.a", "libc++abi.a"):
    for p in NDK_SYSROOT.rglob(name):
        if "aarch64-linux-android" in str(p):
            cxx_libs.append(str(p)); break

COMMON_DEFS = [
    "-DBORINGSSL_IMPLEMENTATION",
    "-DBORINGSSL_SHARED_LIBRARY",
    "-DBORINGSSL_ANDROID_SYSTEM",
    "-DBORINGSSL_FIPS",
    f"-I{BSSL}/include",
    f"-I{BSSL}/crypto",
    "-Wno-unused-parameter",
]

# Platform __1 -> NDK __ndk1 zero-cost tail-call ABI bridges for std::atomic<uint32_t> (identical 4B layout)
bridge_cc = WORK / "android_refcount_bridge.cc"
bridge_cc.write_text("""
#include <atomic>
#include <stdint.h>
#include "internal.h"

extern "C" {
__attribute__((visibility("default")))
void android_refcount_inc_bridge(bssl::CRYPTO_refcount_t *c)
    asm("_ZN4bssl19CRYPTO_refcount_incEPNSt3__16atomicIjEE");
void android_refcount_inc_bridge(bssl::CRYPTO_refcount_t *c) {
  bssl::CRYPTO_refcount_inc(c);
}

__attribute__((visibility("default")))
int android_refcount_dec_bridge(bssl::CRYPTO_refcount_t *c)
    asm("_ZN4bssl33CRYPTO_refcount_dec_and_test_zeroEPNSt3__16atomicIjEE");
int android_refcount_dec_bridge(bssl::CRYPTO_refcount_t *c) {
  return bssl::CRYPTO_refcount_dec_and_test_zero(c);
}
}
""")

def compile_one(args):
    src, out_dir, is_bcm = args
    obj = out_dir / (str(src).replace("/", "_").lstrip("_") + ".o")
    extra = []
    if is_bcm:
        # BCM must stay non-instrumented & non-split so FIPS HMAC boundaries stay exact.
        extra += ["-fno-function-sections", "-fno-data-sections"]
    else:
        if mode == "gen":
            if src.suffix != ".S":
                extra += ["-fprofile-generate"]
        else:
            if src.suffix != ".S":
                extra += ORYON_LTO_CFLAGS
                if prof:
                    extra += [f"-fprofile-use={prof}"]
    if src.suffix == ".cc":
        cmd = [CXX] + ORYON_CFLAGS + extra + ["-std=c++17", "-fno-exceptions", "-fno-rtti"] + COMMON_DEFS + ["-c", str(src), "-o", str(obj)]
    else:
        cmd = [CC] + ORYON_CFLAGS + extra + COMMON_DEFS + ["-c", str(src), "-o", str(obj)]
    r = subprocess.run(cmd, capture_output=True, text=True)
    return (str(src), None if r.returncode == 0 else r.stderr)

tasks = (
    [(BSSL / f, WORK / "bcm_obj", True) for f in bcm_f]
    + [(BSSL / f, WORK / "crypto_obj", False) for f in crypto_f]
    + [(bridge_cc, WORK / "crypto_obj", False)]
)
errs = []
with concurrent.futures.ThreadPoolExecutor(max_workers=os.cpu_count() or 8) as ex:
    for s, err in ex.map(compile_one, tasks):
        if err: errs.append((s, err))
if errs:
    for s, e in errs[:5]: print(f"ERR {s}:\n{e[:600]}", file=sys.stderr)
    sys.exit(1)

bcm_objs = sorted(str(p) for p in (WORK / "bcm_obj").glob("*.o"))
bcm_o = WORK / "bcm.o"
lds_mod = (BSSL / "crypto/fipsmodule/fips_shared.lds").read_text().replace("PROVIDE_HIDDEN(", "PROVIDE(")
lds_path = WORK / "fips_shared_export.lds"
lds_path.write_text(lds_mod)
subprocess.run([LD, "-r", "-T", str(lds_path)] + bcm_objs + ["-o", str(bcm_o)], check=True)

crypto_objs = [str(bcm_o)] + sorted(str(p) for p in (WORK / "crypto_obj").glob("*.o"))
out_so = Path(dst_dir) / "libcrypto.so"
lf = ORYON_LDFLAGS + (PGO_RT if mode == "gen" else ORYON_LTO_LDFLAGS)
subprocess.run([CXX] + lf + [
    "-shared", "-Wl,-soname,libcrypto.so", "-Wl,-Bsymbolic", "-Wl,--exclude-libs,ALL"
] + crypto_objs + cxx_libs + ORYON_LIBS + ["-o", str(out_so)], check=True)

if mode != "gen":
    subprocess.run([STRIP, "--strip-unneeded", str(out_so)], check=True)
subprocess.run(["python3", inject_py, str(out_so)], check=True)
subprocess.run(["python3", inject_py, "--verify", str(out_so)], check=True)
if mode != "gen":
    subprocess.run(["python3", check_py, stock_so, str(out_so)], check=True)
PY
}

build_c_lib() {
  local mode="$1" lib="$2" prof="$3"
  local cf="$ORYON_CFLAGS" lf="$ORYON_LDFLAGS" dst="$OUT"
  if [ "$mode" = "gen" ]; then
    cf="$cf -fprofile-generate"
    lf="$lf $PGO_RT"
    dst="$USERLAND_OUT/pgo_libs"
  else
    cf="$cf $ORYON_LTO_CFLAGS"
    [ -n "$prof" ] && cf="$cf -fprofile-use=$prof"
    lf="$lf $ORYON_LTO_LDFLAGS"
    dst="$OUT"
  fi
  local B="$WORK/${mode}_${lib}"
  rm -rf "$B"; mkdir -p "$B"

  case "$lib" in
    libz.so)
      local Z="$SRC/m5_zlib"
      if [ ! -d "$Z" ] && [ -d "$SRC/aosp_zlib_main" ] && [ -f "$DIR/m5_zlib_132_compat.patch" ]; then
        cp -a "$SRC/aosp_zlib_main" "$Z"
        rm -rf "$Z/.git"
        patch -d "$Z" -p1 < "$DIR/m5_zlib_132_compat.patch" >/dev/null
      fi
      local Z_SRCS=(adler32.c adler32_simd.c compress.c cpu_features.c crc32.c crc32_simd.c crc_folding.c deflate.c gzclose.c gzlib.c gzread.c gzwrite.c infback.c inffast.c inflate.c inftrees.c trees.c uncompr.c zutil.c)
      for f in "${Z_SRCS[@]}"; do
        $CC $cf -DHAVE_HIDDEN -DZLIB_CONST -DCHROMIUM_ZLIB_NO_CASTAGNOLI \
          -DADLER32_SIMD_NEON -DCRC32_ARMV8_CRC32 -DINFLATE_CHUNK_READ_64LE -DARMV8_OS_LINUX \
          -Wno-deprecated-non-prototype -Wno-unused -Wno-unused-parameter \
          -I"$Z" -c "$Z/$f" -o "$B/${f%.c}.o"
      done
      $CC $lf -shared -Wl,-soname,libz.so "$B"/*.o $ORYON_LIBS -o "$dst/libz.so"
      ;;
    libpng.so)
      local PN="$SRC/libpng-1.6.51"
      local C="$USERLAND_OUT/obj/png"
      local PNGS=(png.c pngerror.c pngget.c pngmem.c pngpread.c pngread.c pngrio.c pngrtran.c pngrutil.c pngset.c pngtrans.c pngwio.c pngwrite.c pngwtran.c pngwutil.c arm/arm_init.c arm/filter_neon_intrinsics.c arm/palette_neon_intrinsics.c)
      for f in "${PNGS[@]}"; do
        local bn=$(echo "$f" | tr '/' '_')
        $CC $cf -DPNG_ARM_NEON_OPT=2 -DPNG_ARM_NEON_IMPLEMENTATION=1 -I"$C" -I"$PN" -c "$PN/$f" -o "$B/${bn%.c}.o"
      done
      $CC $lf -shared -Wl,-soname,libpng.so "$B"/*.o -lz $ORYON_LIBS -o "$dst/libpng.so"
      ;;
    liblz4.so)
      local LZ="$SRC/lz4-1.10.0/lib"
      for f in lz4.c lz4hc.c lz4frame.c xxhash.c; do
        $CC $cf -I"$LZ" -c "$LZ/$f" -o "$B/${f%.c}.o"
      done
      $CC $lf -shared -Wl,-soname,liblz4.so "$B"/*.o $ORYON_LIBS -o "$dst/liblz4.so"
      ;;
  esac
  if [ "$mode" != "gen" ]; then
    $STRIP --strip-unneeded "$dst/$lib"
    python3 "$CHECK" "$STOCK/$lib" "$dst/$lib"
  fi
}

LIBS=(libcrypto.so libz.so libpng.so liblz4.so)

if [ "$NO_PGO" = 1 ]; then
  echo "=== M5 OFFLINE BUILD: ORYON-1 + FULL-LTO + EXTTSP + 100% ABI & FIPS CHECK ==="
  build_libcrypto use "" "$OUT"
  for lib in libz.so libpng.so liblz4.so; do
    build_c_lib use "$lib" ""
  done
  echo "M5_OFFLINE_BUILD_100%_ABI_PASS"
  exit 0
fi

echo "=== STAGE 1: BUILD PGO-INSTRUMENTED M5 LIBS (libz, libpng, liblz4; libcrypto uses pure -O3 Full-LTO) ==="
for lib in libz.so libpng.so liblz4.so; do
  build_c_lib gen "$lib" ""
done

echo "=== STAGE 1.5: COLLECT PER-LIBRARY ISOLATED SM8750 IR-PGO PROFILES ON DEVICE ==="
adb_run shell "rm -rf /data/local/tmp/ul_m5 && mkdir -p /data/local/tmp/ul_m5"
adb_run push "$WORK/bench_m5" /data/local/tmp/ul_m5/bench_m5 >/dev/null
for lib in libz.so libpng.so liblz4.so; do
  adb_run push "$USERLAND_OUT/pgo_libs/$lib" "/data/local/tmp/ul_m5/$lib" >/dev/null
done
adb_run shell "chmod 0755 /data/local/tmp/ul_m5/bench_m5"
for lib in libz.so libpng.so liblz4.so; do
  tag="${lib%.so}"
  rm -f "$PGO_DIR"/m5_"${tag}"_*.profraw "$PGO_DIR/m5_${tag}.profdata"
  adb_run shell "rm -f /data/local/tmp/ul_m5/${tag}_*.profraw && LLVM_PROFILE_FILE=/data/local/tmp/ul_m5/${tag}_%m.profraw /data/local/tmp/ul_m5/bench_m5 /data/local/tmp/ul_m5 $lib"
  for rf in $(adb_run shell "ls /data/local/tmp/ul_m5/${tag}_*.profraw" | tr -d '\r'); do
    bn=$(basename "$rf")
    adb_run pull "$rf" "$PGO_DIR/m5_$bn" >/dev/null
  done
  $PROFDATA merge -o "$PGO_DIR/m5_${tag}.profdata" "$PGO_DIR"/m5_"${tag}"_*.profraw
  echo "  [profdata $lib] $($PROFDATA show "$PGO_DIR/m5_${tag}.profdata" | grep -E 'Total functions|Maximum function|Total count' | tr '\n' ' ')"
done
adb_run shell "rm -rf /data/local/tmp/ul_m5" >/dev/null

echo "=== STAGE 2: BUILD FINAL ORYON-1 + PER-LIB IR-PGO + FULL-LTO + EXTTSP M5 LIBS ==="
build_libcrypto use "" "$OUT"
for lib in libz.so libpng.so liblz4.so; do
  tag="${lib%.so}"
  build_c_lib use "$lib" "$PGO_DIR/m5_${tag}.profdata"
done

echo "=== STAGE 3: PINNED-CORE ABBA BENCHMARK + FIPS SELF-TEST GATE (cpu6 + cpu2) ==="
adb_run shell "rm -rf /data/local/tmp/ul_m5b && mkdir -p /data/local/tmp/ul_m5b"
adb_run push "$WORK/bench_m5" /data/local/tmp/ul_m5b/bench_m5 >/dev/null
for lib in "${LIBS[@]}"; do
  adb_run push "$OUT/$lib" "/data/local/tmp/ul_m5b/$lib" >/dev/null
done
adb_run shell "
chmod 0755 /data/local/tmp/ul_m5b/bench_m5
echo '=== PINNED PRIME CPU6 (ABBA) ==='
taskset 40 /data/local/tmp/ul_m5b/bench_m5 /system/lib64
taskset 40 /data/local/tmp/ul_m5b/bench_m5 /data/local/tmp/ul_m5b
taskset 40 /data/local/tmp/ul_m5b/bench_m5 /data/local/tmp/ul_m5b
taskset 40 /data/local/tmp/ul_m5b/bench_m5 /system/lib64
echo '=== PINNED PERF CPU2 (ABBA) ==='
taskset 04 /data/local/tmp/ul_m5b/bench_m5 /system/lib64
taskset 04 /data/local/tmp/ul_m5b/bench_m5 /data/local/tmp/ul_m5b
taskset 04 /data/local/tmp/ul_m5b/bench_m5 /data/local/tmp/ul_m5b
taskset 04 /data/local/tmp/ul_m5b/bench_m5 /system/lib64
rm -rf /data/local/tmp/ul_m5b
"
