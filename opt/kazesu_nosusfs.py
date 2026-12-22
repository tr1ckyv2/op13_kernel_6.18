#!/usr/bin/env python3
"""opt/kazesu_nosusfs.py <src/KazeSU> —— kernelsu.ko 构建前移除 KazeSU 的 SUSFS extension（幂等）。

本 fork 内核不带 NoMount 与 SUSFS。KazeSU 上游把 SUSFS 当成 extension 注册进 kernelsu.ko
（kernel/extension/susfs_extension.c，extension.c 的名称表 + handler + 注册调用，Kbuild 一行）。
这里在构造 kernelsu.ko 前删掉注册与对象文件，使模块里没有 SUSFS 扩展、符号或字符串；
其他 extension（KPM / cpu_spoof / umount_paths / dynamic_manager / version_spoof）原样保留。
`opt/build_kazesu_lkm.sh` 先用 git checkout 还原这两个文件再调用本脚本；仓库里的上游文件不改。
"""
import os
import sys


def fail(msg):
    sys.exit(f"kazesu_nosusfs: {msg}")


def read(p):
    with open(p, encoding="utf-8", newline="") as f:
        return f.read()


def write(p, text, crlf):
    if crlf:
        text = text.replace("\n", "\r\n")
    with open(p, "w", encoding="utf-8", newline="") as f:
        f.write(text)


if len(sys.argv) != 2:
    fail("usage: kazesu_nosusfs.py <src/KazeSU>")
repo = sys.argv[1]
kbuild_path = os.path.join(repo, "kernel", "Kbuild")
ext_path = os.path.join(repo, "kernel", "extension", "extension.c")
for p in (kbuild_path, ext_path):
    if not os.path.isfile(p):
        fail(f"missing {p}")

kraw = read(kbuild_path)
kcrlf = "\r\n" in kraw
kbuild = kraw.replace("\r\n", "\n")
kb_changed = False
kline = "kernelsu-objs += extension/susfs_extension.o\n"
if kline in kbuild:
    if kbuild.count(kline) != 1:
        fail(f"Kbuild: susfs_extension.o line count != 1")
    kbuild = kbuild.replace(kline, "", 1)
    kb_changed = True
if "susfs" in kbuild.lower():
    fail("Kbuild still mentions susfs after removal")

eraw = read(ext_path)
ecrlf = "\r\n" in eraw
ext = eraw.replace("\r\n", "\n")
ext_changed = False
if "susfs" in ext.lower():
    inc = '#include "susfs_extension.h"\n'
    if inc in ext:
        if ext.count(inc) != 1:
            fail("extension.c: susfs include count != 1")
        ext = ext.replace(inc, "", 1)
    name_line = '    [KSU_EXTENSION_SUSFS] = "susfs",\n'
    if name_line in ext:
        if ext.count(name_line) != 1:
            fail("extension.c: susfs name entry count != 1")
        ext = ext.replace(name_line, "", 1)
    start = "    static const struct ksu_extension_handler susfs_handler = {\n"
    if start in ext:
        if ext.count(start) != 1:
            fail("extension.c: susfs_handler count != 1")
        i = ext.index(start)
        j = ext.find("    };\n", i)
        if j < 0:
            fail("extension.c: susfs_handler end not found")
        ext = ext[:i] + ext[j + len("    };\n"):]
    reg = ('    if (ksu_register_extension_handler(&susfs_handler))\n'
           '        pr_err("extension: failed to register susfs\\n");\n')
    if reg in ext:
        if ext.count(reg) != 1:
            fail("extension.c: susfs registration block count != 1")
        ext = ext.replace(reg, "", 1)
    if "susfs" in ext.lower():
        fail("extension.c still mentions susfs after removal")
    ext_changed = True
for h in ("kpm_handler", "cpu_spoof_handler", "umount_paths_handler",
          "dynamic_manager_handler", "version_spoof_handler"):
    if f"ksu_register_extension_handler(&{h})" not in ext:
        fail(f"extension.c: {h} registration missing")
if "ksu_extension_susfs" in ext:
    fail("extension.c still references ksu_extension_susfs")

if kb_changed:
    write(kbuild_path, kbuild, kcrlf)
if ext_changed:
    write(ext_path, ext, ecrlf)
if kb_changed or ext_changed:
    print("kazesu_nosusfs: removed SUSFS extension registration and susfs_extension.o from kernelsu.ko build")
else:
    print("kazesu_nosusfs: SUSFS extension already absent")
