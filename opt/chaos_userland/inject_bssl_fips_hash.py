#!/usr/bin/env python3
"""Inject BoringSSL FIPS BCM HMAC-SHA256 integrity hash into Android arm64 libcrypto.so.

Matches BoringSSL util/fipstools/inject_hash/inject_hash.go byte-for-byte
(verified bit-exact against Android 17 stock /system/lib64/libcrypto.so).
"""
import hashlib
import hmac
import struct
import subprocess
import sys
from pathlib import Path

LLVM_BIN = Path("/usr/lib/llvm-22/bin")
READELF = str(LLVM_BIN / "llvm-readelf")
NM = str(LLVM_BIN / "llvm-nm")

UNINIT_HASH = bytes([
    0xae, 0x2c, 0xea, 0x2a, 0xbd, 0xa6, 0xf3, 0xec,
    0x97, 0x7f, 0x9b, 0xf6, 0x94, 0x9a, 0xfc, 0x83,
    0x68, 0x27, 0xcb, 0xa0, 0xa0, 0x9f, 0x6b, 0x6f,
    0xde, 0x52, 0xcd, 0xe2, 0xcd, 0xff, 0x31, 0x80,
])


def get_sections(path: Path) -> dict[str, tuple[int, int, int]]:
    out = subprocess.check_output([READELF, "-S", "-W", str(path)], text=True)
    secs = {}
    for line in out.splitlines():
        if "]" not in line:
            continue
        rest = line.split("]", 1)[1].split()
        if len(rest) >= 6 and rest[0].startswith("."):
            secs[rest[0]] = (int(rest[2], 16), int(rest[3], 16), int(rest[4], 16))
    return secs


def get_symbols(path: Path) -> dict[str, int]:
    syms = {}
    for flag in (["-D"], []):
        try:
            out = subprocess.check_output(
                [NM] + flag + [str(path)], text=True, stderr=subprocess.DEVNULL
            )
        except subprocess.CalledProcessError:
            continue
        for line in out.splitlines():
            parts = line.split()
            if len(parts) >= 3 and parts[0] != "U":
                try:
                    syms[parts[2].split("@")[0]] = int(parts[0], 16)
                except ValueError:
                    pass
    return syms


def compute_hmac(so_path: Path) -> tuple[bytes, int, int]:
    secs = get_sections(so_path)
    syms = get_symbols(so_path)
    for k in (
        "BORINGSSL_bcm_text_start",
        "BORINGSSL_bcm_text_end",
        "BORINGSSL_bcm_rodata_start",
        "BORINGSSL_bcm_rodata_end",
    ):
        if k not in syms:
            raise RuntimeError(f"missing FIPS boundary symbol {k} in {so_path}")

    t_addr, t_off, t_sz = secs[".text"]
    r_addr, r_off, r_sz = secs[".rodata"]
    ts = syms["BORINGSSL_bcm_text_start"] - t_addr
    te = syms["BORINGSSL_bcm_text_end"] - t_addr
    rs = syms["BORINGSSL_bcm_rodata_start"] - r_addr
    re_ = syms["BORINGSSL_bcm_rodata_end"] - r_addr
    if not (0 <= ts < te <= t_sz and 0 <= rs < re_ <= r_sz):
        raise RuntimeError(
            f"invalid BCM bounds: text={ts:#x}..{te:#x} (max {t_sz:#x}), "
            f"rodata={rs:#x}..{re_:#x} (max {r_sz:#x})"
        )

    raw = so_path.read_bytes()
    m_text = raw[t_off + ts : t_off + te]
    m_ro = raw[r_off + rs : r_off + re_]
    mac = hmac.new(b"\x00" * 64, digestmod=hashlib.sha256)
    mac.update(struct.pack("<Q", len(m_text)))
    mac.update(m_text)
    mac.update(struct.pack("<Q", len(m_ro)))
    mac.update(m_ro)
    return mac.digest(), len(m_text), len(m_ro)


def main() -> int:
    if len(sys.argv) < 2 or len(sys.argv) > 3:
        print(f"usage: {sys.argv[0]} [--verify] <libcrypto.so>", file=sys.stderr)
        return 2
    verify_only = sys.argv[1] == "--verify"
    so_path = Path(sys.argv[2] if verify_only else sys.argv[1])
    digest, text_len, ro_len = compute_hmac(so_path)
    data = bytearray(so_path.read_bytes())

    if verify_only:
        pos = data.find(digest)
        if pos < 0:
            print(f"FIPS_VERIFY FAIL: {digest.hex()} not found in {so_path}", file=sys.stderr)
            return 1
        print(f"FIPS_VERIFY PASS: {so_path.name} text={text_len}B rodata={ro_len}B off={pos:#x} hmac={digest.hex()}")
        return 0

    pos = data.find(UNINIT_HASH)
    if pos < 0:
        raise RuntimeError(f"UninitHashValue sentinel not found in {so_path}")
    if data.find(UNINIT_HASH, pos + 1) >= 0:
        raise RuntimeError(f"duplicate UninitHashValue sentinel in {so_path}")
    data[pos : pos + 32] = digest
    so_path.write_bytes(data)
    print(f"FIPS_INJECT PASS: {so_path.name} text={text_len}B rodata={ro_len}B off={pos:#x} hmac={digest.hex()}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
