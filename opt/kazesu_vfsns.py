#!/usr/bin/env python3
"""opt/kazesu_vfsns.py <src/KazeSU> —— kernelsu.ko 构建前补上 Android GKI VFS namespace 导入（幂等）。

6.18 GKI 内核把 filp_open / path_get / dentry_open / ihold 等 VFS 符号导出在
ANDROID_GKI_VFS_internal_I_am_really_a_filesystem_and_am_NOT_a_driver 命名空间下；
KazeSU v1.0.2 的 core/init.c 只导入了 VFS_internal_...，modpost 会因 "uses symbol ...
from namespace ANDROID_GKI_VFS_..., but does not import it" 失败。这里在 >= 6.13 的导入旁
补上 ANDROID_GKI_VFS 的导入（SUSFS 源码 susfs_main.c 也是同时导入两个）。只改构建期的
src/KazeSU；build_kazesu_lkm.sh 每次编译前先 git checkout 还原 init.c，workflow 结束后再还原。
"""
import os
import sys


def fail(msg):
    sys.exit(f"kazesu_vfsns: {msg}")


if len(sys.argv) != 2:
    fail("usage: kazesu_vfsns.py <src/KazeSU>")
path = os.path.join(sys.argv[1], "kernel", "core", "init.c")
if not os.path.isfile(path):
    fail(f"missing {path}")
with open(path, encoding="utf-8", newline="") as f:
    raw = f.read()
crlf = "\r\n" in raw
text = raw.replace("\r\n", "\n")

ns = "ANDROID_GKI_VFS_internal_I_am_really_a_filesystem_and_am_NOT_a_driver"
want = f'MODULE_IMPORT_NS("{ns}");\n'
if want in text:
    print("kazesu_vfsns: ANDROID_GKI_VFS namespace import already present")
    sys.exit(0)
anchor = 'MODULE_IMPORT_NS("VFS_internal_I_am_really_a_filesystem_and_am_NOT_a_driver");\n'
if text.count(anchor) != 1:
    fail(f"init.c: VFS_internal import anchor found {text.count(anchor)} times")
if "#if LINUX_VERSION_CODE >= KERNEL_VERSION(6, 13, 0)\n" not in text:
    fail("init.c: 6.13+ version guard not found")
text = text.replace(anchor, anchor + want, 1)
if crlf:
    text = text.replace("\n", "\r\n")
with open(path, "w", encoding="utf-8", newline="") as f:
    f.write(text)
print("kazesu_vfsns: added ANDROID_GKI_VFS namespace import to kernel/core/init.c")
