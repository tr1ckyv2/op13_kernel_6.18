# walunt236/op13_kernel_6.18：本 fork 的说明

本仓库是 [palazik/op13_kernel_6.18](https://github.com/palazik/op13_kernel_6.18) 的 fork。[README](README.md) 是上游的项目说明；这里只写 fork 自己加的东西。交接时的状态和没做完的事见 [HANDOFF.md](HANDOFF.md)。

## 规则

- 上游的 `scripts/`、`tools/` 不改：fork 的改动都在 `opt/` 里，由 `opt/apply.sh` 在构建时注入，构建结束后还原。
- 只在自托管编译机上构建（`.github/workflows/build-local.yml`，runner 标签 `[self-hosted, Linux, X64]`，所有构建固定 `-j6`）。
- 上游的 `README.md`、`.github/workflows/build.yml` 也保留上游原样（上游自带的官方 KernelSU LKM 流程）；fork 根方案与实际构建只看 `opt/` 和 `build-local.yml`。

## 和上游的区别

| 项目 | 内容 | 位置 |
|:--|:--|:--|
| KazeSU（LKM） | [KazeSU/KazeSU](https://github.com/KazeSU/KazeSU) 作为可加载模块：`out/kazesu-lkm/android17-6.18_kernelsu.ko`（KPM + stealth + KPROBES_HIDE + tracepoint hook，无 SUSFS），由 `opt/build_kazesu_lkm.sh` 在 GKI 编译后对着本内核构建；KernelSU 不再编进内核（`CONFIG_KSU` 不打开）。HMBird 管理器在 KazeSU 的 init.rc 片段里永久关闭（编译前用 `opt/ksu_rc.py` 打到 `src/KazeSU`） | `opt/build_kazesu_lkm.sh`、`opt/check_lkm.py`、`opt/ksu_rc.py`、`opt/kazesu_nosusfs.py`、`opt/kazesu_vfsns.py`、`opt/gki.conf` |
| NoMount / SUSFS | 内核不内置 NoMount（构建期由 `opt/apply_inject.py` 去掉上游 fetch 的 `src/nomount`、prep 的 `fs/nomount` 接入和 config 的 `CONFIG_NOMOUNT`），也不构建/加载 SUSFS guard LKM；KazeSU 的 SUSFS extension 注册与 `susfs_extension.o` 由 `opt/kazesu_nosusfs.py` 在编译 kernelsu.ko 前删除，模块里没有 SUSFS 扩展/符号/字符串 | `opt/apply_inject.py`、`opt/kazesu_nosusfs.py`、`opt/gki.conf` |
| ThinLTO | 保留（上游已去掉）；`MODVERSIONS` 随之关闭，gki_only 由 ABI 指纹护栏把关 | `opt/thinlto.py`、`opt/gki.conf` |
| GKI 小改动 | Oryon 按 BBML2 no-abort 处理（实验）。page fault 等 I/O 后仍在 per-VMA 锁下重试（Barry Song v2 的 1、2、4、5）已合入上游，由上游 `tools/perf_tune.py` 施加（`OP13_PERF=1`） | `opt/common_fix.py` |
| 热路径 `-O3` | 上游 `tools/perf_tune.py` 的 `-O3` 名单之外的补充：`mm/{vma,mmap,huge_memory,madvise}.o`、`arch/arm64/mm/contpte.o`，以及打开 memcomp 时的 `zsmalloc.o`、`memcomp.o`。同样只在 `OP13_PERF=1`（名单标记存在）时追加 | `opt/common_fix.py` |
| SLUB sheaves | 6.18 只给 vma、maple_node 开了每 CPU sheaf（容量 32）；这里给 `dentry`、`filp`、`skbuff_head_cache` 也开容量 32，减少热 cache 的 slab freelist 争用。`bfilp` 保持默认；`slub_debug` 打开时内核忽略该参数 | `opt/common_fix.py` |
| 待机唤醒（opt/patches/0029、0030） | 来自 WildKernels/kernel_patches 的两个待机补丁，已对照 ACK 6.18.67（android17-6.18-lts，3a182c76）改动锚点。**0029**：`alarmtimer_suspend()` 在最近 alarm 不足 2 s 时把唤醒事件从固定 2 s 改成 `min + 1 ms`，让系统更早进入睡眠。**0030**：freezer 超时 20 s → 1 s（`pm_freeze_timeout` 的 sysfs 写入不再生效）。来源：xNombre、Sultan Alsawaf；由 `opt/patches/` 按序打上 | `opt/patches/` |
| `opt/patches/`（性能反移植） | 两个反移植到 6.18.67 的上游系列，`OP13_PERF=1` 时由 `tools/prep_common.sh` 按 `0001` → `0002` 顺序 `git apply`。**0001**：Linux 7.0 的 `folio_zero_user` 连续页清零（Ankur Arora v11，6 个上游提交），清零按连续区段下发，arm64 另加 `clear_pages()`，使 `PROCESS_PAGES_NON_PREEMPT_BATCH` 取批量值（32 MiB）而非回退的 1。**0002**：vmalloc/vmap v12（Barry Song / Wen Jiang，取 01、03、05-10 共 8 个上游补丁）解锁 Android GKI `CONFIG_HUGETLB_PAGE=n` 下被 `#ifdef` 关掉的 arm64 CONT_PTE 块映射——把 HugeTLB 内部的 `set_huge_pte_at()`/`huge_ptep_get_and_clear()` 换成不依赖 HugeTLB 的 `vmap_pte_set_huge()`/`vmap_pte_clear_huge()`；顺带让 vmap 按物理连续段批量建表、vm_area 按 PMD/CONT_PTE 对齐，减少逐页建表与 page table rewalk | `opt/patches/`、`opt/apply_inject.py` |
| 驱动修复 | 日志限频（含面板命令跟踪的日志）都已合入上游 `scripts/vendor_fix.py`。`opt/vendor_fix.py` 目前没有条目，框架留给本 fork 以后独有的驱动修复 | `opt/vendor_fix.py` |
| 网络 | TTL/HL 改写、IPv6 NAT、ipset 等 netfilter 开关已进上游 `tools/config_gki.sh`，由上游打开并核对 | 无（上游 `tools/config_gki.sh`） |
| 模块裁剪 | 用不到的模块不编、不进镜像 | `opt/mods-drop.txt` |
| AVB | 96 MiB 直刷镜像，AVB 属性取自原厂 vbmeta | `opt/pack_avb.sh`、`opt/avb-props.conf` |
| memcomp（实验，默认关） | 匿名页和 shmem 压缩后存内存、不经过 swap，代替 zram | `opt/memcomp/` |

### KazeSU 模块（LKM）

- `mode=full` / `gki_only` 在 Boot image 之后编出 `kernelsu.ko` 一个模块，放在 `out/kazesu-lkm/`，同时进 artifact（`dist/android17-6.18_*.ko`）和 runner 缓存目录 `k618-cache/out-latest/`、`k618-cache/out-runs/<run>-<sha>/`（`out-runs` 里另附 `kazesu-lkm.sha256`）。
- 不构建 SUSFS guard LKM；`opt/kazesu_nosusfs.py` 在编译前删掉 `extension.c` 的 SUSFS 名称/handler/注册和 Kbuild 的 `susfs_extension.o`（先 `git checkout` 还原两个文件，编译后 workflow 再还原）。`kernelsu.ko` 里没有 SUSFS 符号或字符串，构建脚本会断言检查。`opt/kazesu_vfsns.py` 另在构建前给 `kernel/core/init.c` 补上 6.18 GKI 的 `ANDROID_GKI_VFS_...` 命名空间导入（6.18 modpost 要求），编译后同样还原。
- 内核侧只保留 KazeSU 需要的开关：`CONFIG_KPROBES=y`、`CONFIG_KALLSYMS=y`、`CONFIG_KALLSYMS_ALL=y`、`CONFIG_EXT4_FS=y`；`CONFIG_KSU` 不设，KernelSU 不编进内核。
- `kernelsu.ko` 用 `CONFIG_KPM=y`、`CONFIG_KSU_STEALTH=y`（并通过 `KCFLAGS` 传 `-DCONFIG_KSU_STEALTH=1`）、`CONFIG_KSU_KPROBES_HIDE=y`、`CONFIG_KSU_TRACEPOINT_HOOK=y` 编译；KPM / stealth / KPROBES_HIDE 都在模块里。
- 模块清空 `Module.symvers` 重跑 modpost（`__versions` 为空/不存在），由 ksuinit / `ksud insmod` 在加载时从 `/proc/kallsyms` 重定位符号；`opt/check_lkm.py` 会逐符号对照本次 `vmlinux` 核对。
- 源码 `src/KazeSU` 由 `scripts/fetch.sh`（opt 构建期把上游 KernelSU 块替换成 KazeSU）拉取，`opt/pins.conf` 跟 `main`（当前锁定 v1.0.2；仓库里混有 v4.x 等旧 tag，不按 tag 选；`pins=upstream` 用 `fetch.sh` 里的锁定提交）。

安装用法：

1. 装 [KazeSU Releases](https://github.com/KazeSU/KazeSU/releases) 的管理器 APK。
2. 管理器安装时选 **Use local LKM file**，指定 `android17-6.18_kernelsu.ko`（写 `init_boot`），重启。
3. 管理器里打开 KPM / Kernel Extension（CPU、版本、AVC、mount 等隐藏）和 stealth；或 `ksud stealth enable`。
4. 不要加载 SUSFS guard LKM，也不要用管理器的 SUSFS 功能（本 fork 不构建、不带 SUSFS）。

## 构建（workflow 输入）

| 输入 | 说明 |
|:--|:--|
| `mode` | 默认 `auto`：首次（无 full 缓存）跑 `full` 把一切缓存下来，之后自动走 `gki_only`（约 3 分钟，模块复用上一次 full）；也可手选 `full`（更新全部源码/模块）、`gki_only`、`repack_only`（约 1 分钟） |
| `pins` | `follow`（默认）：按 `opt/pins.conf` 跟随各外部仓库的最新提交；`upstream`：用上游 `scripts/fetch.sh` 的锁定值，新版本编不过时用它退回 |
| `memcomp` | 打开 memcomp（见下文）；切换后必须跑 `full` |
| `upload_image` | 把 96 MiB 镜像也传进 GitHub artifact；不勾时只留在 runner 的 `k618-cache/out-runs/` |
| `daily_mode`、`clean_build`、`kernel_suffix` | 同上游；`clean_build` 还会清 `vendor-prep-cache`，但保留 ccache |

### Runner 与缓存

- runner 标签 `[self-hosted, Linux, X64]`。所有编译固定 `-j6`（`JOBS=6`、`OP13_LTO_JOBS=6`），不能从 workflow 输入改。
- 持久缓存都在仓库旁的 `k618-cache/`（`${{ github.workspace }}/../k618-cache`）：`ccache/`、`vendor-prep-cache/`、`ak3_cache/`、`avb_pack/`、`host-tools/`、`out-latest/`、`out-runs/`；`src/`、`ref_8550/`、`out/` 也跨 run 留在工作区里。
- 新 runner 第一次（`mode=auto` 自动选 `full`）：`opt/setup_runner.sh` 会自动安装缺失依赖（LLVM 22、pahole 1.30、bindgen 0.72.1、Rust 1.95.0、build-essential 等 apt 包；需要 root 或免密 sudo），并把全部源码、模块、ccache 缓存好。之后 `auto` 自动走 `gki_only`（约 3 分钟）；要更新全部源码/模块时手选 `full`。

### 取镜像

每次全绿的 run，镜像存在 runner 的 `k618-cache/out-runs/<run 号>-<提交>/`，同目录里有 SHA256、`gki.config` 和 `pins.lock`（这次实际用到的外部源码提交），保留最近 10 个；`k618-cache/out-latest/` 是最近一次全绿产物。run 摘要里也会给出完整路径。

### PGO 采集自动化（`opt/pgo_collect.sh`、`opt/pgo_merge.sh`）

插桩 PGO 的采集/合并不用手敲 adb 与 llvm-profdata 命令：

1. 手动触发 `mode=full`、`lto=full`、`pgo=gen`、`pgo_profile` 留空；日志确认 `PGO (gen)`、`CONFIG_PGO_CLANG=y`。
2. 把该 run 的插桩内核装到手机（超过 96 MiB 时用 runner 的 `out/boot/boot-full.img` 做 `fastboot boot`）。
3. 电脑上运行 `bash opt/pgo_collect.sh -m 15`：等设备、`pgo_reset`、计时、导出 `~/pgo-b1-*.raw` 并校验大小和 magic。设置 `PGO_RUNNER=<ssh目标>` 时会顺带 scp 到 runner 并执行合并。
4. runner 上合并：`bash opt/pgo_merge.sh b1 <raw>`，生成 `$K618_CACHE/pgo/vmlinux.profdata`（备份 `vmlinux-b1-only.profdata`、`vmlinux-prev.profdata`）。
5. 触发 `pgo=csgen`（`lto=full`）构建，装入后运行 `bash opt/pgo_collect.sh -k cs -m 15`；runner 上 `bash opt/pgo_merge.sh cs <raw>`，脚本会检查 `Total CS functions > 0`。
6. 触发 `pgo=use`（`lto=full`）构建，日志确认 `CS-PGO data detected` 与 `profile-use flags added`。

### 外部源码跟随（`opt/pins.conf`）

上游把每个外部仓库锁在固定提交上，只有上游改锁定值才会更新。`opt/pins.py` 在 full 构建拉源码之前解析各仓库的最新提交，并在构建期改写 `scripts/fetch.sh` 的锁定值：

- 跟最新：KazeSU（main）、ACK（android17-6.18-lts）、一加 13 的源码（sm8750 分支）、参考移植 ref_8550（main）、touch-drivers（最新的 SM8750 发布 tag）、mkbootimg。
- 跟参考移植：一加 15 的 SoC 和模块源码取 ref_8550 provenance 里记录的提交，因为参考移植的 6.18 修复是对着这两棵树写的。
- 不跟：clang 工具链（换编译器会改变代码生成，AutoFDO 采样也是对着它做的）、avbtool（按提交 + SHA256 锁定，属于供应链保护）。
- 只报告：打成补丁移植进来的 memcomp，以及上游 fork 本身。它们有新提交时，run 摘要里会标出来，需要手工合并或重新移植。

解析失败（网络不通）时沿用上游锁定值并给出警告，不会让构建失败。

### memcomp（`opt/memcomp/`）

[memcomp](https://github.com/nakixii/linux/tree/memcomp/series-v1) 把回收的匿名页和 shmem 页压缩进 zsmalloc，通过一个专用的 swap entry 类型映射回去，中间没有块设备。移植到 6.18 后，不含写回 swap 的部分。

- 14 个补丁：series 的 10 个提交、6.18 API 适配、Android 的 vendor hook、代替一加 zram_opt 的回收策略、把 PMD 大页拆成 64K 再交给 memcomp。
- 第 15 个补丁（本 fork）：压缩算法是 lz4 时直接调用内核内置的 `LZ4_compress_default` / `LZ4_decompress_safe`，不再经过 crypto 的 acomp、scomp 两层封装，解压也不再等每 CPU 的解压锁；其他压缩算法仍走原来的路径。内核日志里出现 `using lz4 (direct)` 表示快速路径已生效。异步压缩的那一批前台页仍经 crypto 压缩，不走这条路径。
- `zsmalloc.o` 和 `memcomp.o` 用 `-O3` 编译（`opt/common_fix.py`，只在性能调整打开时追加）。
- 开关打开时的配置：`CONFIG_MEMCOMP=y`、`ZRAM=n`、`ZSWAP=n`，压缩算法 lz4（`opt/memcomp/gki.conf`）。同时去掉一加的 hybridswap_zram 和依赖它的 3 个模块（`opt/memcomp/mods-drop.txt`）。没有 zram0 时，ColorOS 不会 swapon。
- 回收策略的参数在 `/sys/module/memcomp/parameters/`：`kswapd_swappiness`（默认 160）、`direct_swappiness`（默认 60）、`max_stored_pct`（默认 75，压缩池里的数据按压缩前大小计，超过内存的这个比例就停止回收匿名页）。压缩池状态看 `/sys/kernel/mm/memcomp/stat`，三个数分别是压缩前字节、压缩后字节、池占用字节。
- 测试（`opt/memcomp/test/`，构建和运行方法写在各文件开头）：`mctest.c` 在 QEMU 里作为 init 运行；`mc64k.c` 在真机上检查 64K 大页能否整块压缩、整块读回；`uffd64k.c` 复现 6.6 记录的 64K UFFDIO_MOVE 边界现象；`uffddbg.c` 查看 UFFDIO_MOVE 停在哪里。

## 真机检查

刷机或 `fastboot boot` 之后，在手机上以 root 跑 `opt/device_check.sh`。它的输出可以和 `device/op13/checks/` 里的基线（当前是 run #60，memcomp 打开）直接 diff。
