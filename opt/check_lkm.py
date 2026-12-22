#!/usr/bin/env python3
"""opt/check_lkm.py <module.ko> <vmlinux> — KazeSU LKM 的符号/版本段检查。

等价于 KazeSU 的 kernel/tools/check_symbol.c，但允许 __versions 段不存在（本 fork 的
CONFIG_MODVERSIONS=n，modpost 不生成该段）；若存在则必须为 0 字节，因为 ksuinit / ksud insmod
靠 /proc/kallsyms 在加载前自行重定位未定义符号，不带 CRC。每个未定义符号必须在本内核 vmlinux
里有定义（全局或弱符号）；找不到就失败。
"""
import struct
import sys


def read_elf(path):
    with open(path, "rb") as f:
        data = f.read()
    if len(data) < 64 or data[:4] != b"\x7fELF" or data[4] != 2 or data[5] != 1:
        raise SystemExit(f"check_lkm: {path}: not a little-endian ELF64 file")
    shoff = struct.unpack_from("<Q", data, 40)[0]
    shentsize, shnum, shstrndx = struct.unpack_from("<HHH", data, 58)
    if shoff == 0 or shentsize < 64 or shnum == 0:
        raise SystemExit(f"check_lkm: {path}: no section headers")
    raw = []
    for i in range(shnum):
        off = shoff + i * shentsize
        vals = struct.unpack_from("<IIQQQQIIQQ", data, off)
        raw.append({"name_off": vals[0], "type": vals[1], "flags": vals[2], "offset": vals[4],
                    "size": vals[5], "link": vals[6], "entsize": vals[9]})
    shstr = raw[shstrndx]
    shstr_data = data[shstr["offset"]:shstr["offset"] + shstr["size"]]

    def sname(table, o):
        end = table.find(b"\0", o)
        return table[o:end if end >= 0 else len(table)].decode("utf-8", "replace")

    names = {}
    for s in raw:
        s["name"] = sname(shstr_data, s["name_off"])
        names.setdefault(s["name"], s)

    symtab = next((s for s in raw if s["type"] == 2), None)  # SHT_SYMTAB
    undef, defined = set(), {}
    if symtab:
        strtab = raw[symtab["link"]]
        strdata = data[strtab["offset"]:strtab["offset"] + strtab["size"]]
        entsize = symtab["entsize"] or 24
        for i in range(symtab["size"] // entsize):
            name_off, info, _other, shndx, _value, _size = struct.unpack_from(
                "<IBBHQQ", data, symtab["offset"] + i * entsize)
            if not name_off:
                continue
            nm = sname(strdata, name_off)
            if shndx == 0:
                undef.add(nm)
            else:
                defined.setdefault(nm, set()).add(info & 0xF)  # ELF64_ST_BIND
    return names, undef, defined


def main():
    if len(sys.argv) != 3:
        raise SystemExit("usage: check_lkm.py <module.ko> <vmlinux>")
    ko_path, vmlinux_path = sys.argv[1], sys.argv[2]
    ko_secs, ko_undef, _ = read_elf(ko_path)
    _vm_secs, _vm_undef, vm_defined = read_elf(vmlinux_path)
    ver = ko_secs.get("__versions")
    if ver is not None and ver["size"] != 0:
        raise SystemExit(f"check_lkm: {ko_path}: __versions must be empty (size={ver['size']})")
    missing = []
    local_only = []
    for sym in sorted(ko_undef):
        binds = vm_defined.get(sym)
        if not binds:
            missing.append(sym)
        elif not any(b in (1, 2) for b in binds):  # STB_GLOBAL / STB_WEAK
            local_only.append(sym)
    for sym in local_only:
        print(f"check_lkm: warning: {sym} is defined in vmlinux but not global")
    if missing:
        for sym in missing[:40]:
            print(f"check_lkm: undefined symbol not in vmlinux: {sym}", file=sys.stderr)
        if len(missing) > 40:
            print(f"check_lkm: ... and {len(missing) - 40} more", file=sys.stderr)
        raise SystemExit(f"check_lkm: {ko_path}: {len(missing)} undefined symbol(s) missing from {vmlinux_path}")
    ver_txt = "absent (CONFIG_MODVERSIONS=n)" if ver is None else "empty (0 bytes)"
    print(f"check_lkm: {ko_path}: {len(ko_undef)} undefined symbol(s) resolved in vmlinux; __versions {ver_txt}")


if __name__ == "__main__":
    main()
