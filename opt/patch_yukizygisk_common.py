#!/usr/bin/env python3
"""YukiZygisk KMI detection: accept custom aospNN / pornoNN release tags.

The OnePlus 13 kernel reports 6.18.68-oneplus13-4k-porno17 (or the older
-aosp17 suffix). Upstream's yz_detect_kmi only looks for "androidNN". Map
"aospNN" / "pornoNN" to "androidNN"; the existing 6.18 generation rule then
selects android17-6.18-kg6 for this release (no generation field, i.e.
unknown generation).
"""
import sys
from pathlib import Path

path = Path(sys.argv[1])
text = path.read_text(encoding="utf-8")
marker = '\tyz_kernel="$(printf'
if "aosp[0-9]" not in text:
    inject = (
        '\tif [ -z "$yz_android" ]; then\n'
        '\t\tyz_android="$(printf \'%s\\n\' "$yz_release" |\n'
        '\t\t\tsed -n -e \'s/.*aosp\\([0-9][0-9]*\\).*/android\\1/p\' -e \'s/.*porno\\([0-9][0-9]*\\).*/android\\1/p\')"\n'
        '\tfi\n'
    )
    if text.count(marker) != 1:
        raise SystemExit("patch_yukizygisk_common: unexpected common.sh layout")
    path.write_text(text.replace(marker, inject + marker), encoding="utf-8")
print(f"patched {path}: aospNN/pornoNN -> androidNN KMI detection")
