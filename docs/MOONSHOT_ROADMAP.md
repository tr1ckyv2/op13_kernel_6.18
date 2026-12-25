# OnePlus 13 (SM8750 / Linux 6.18) 重型质变工程总路线图

本文件持久化记录五大底层质变级重型工程（Heavyweight Moonshot Projects）的架构目标、硬件前提、体量与推进状态，面向 OnePlus 13（`SM8750` Oryon 2×Prime 4.32GHz + 6×Perf 3.53GHz / 12MiB×2 共享 L2 / UFS 4.0 MCQ / 2S 双电芯 6000mAh / Android 17 / Linux 6.18.70）。

---

## 执行总览

| 序号 | 工程代号 | 所属层 | 颠覆目标 | 需要重编内核？ | 当前状态 |
| :--- | :--- | :--- | :--- | :---: | :--- |
| **M1** | **`chaos v9.0`** | eBPF `sched_ext` + Rust 控制面 | 闭环在线物理能耗建模 + 约束模型预测控制（MPC）微架构调度器 | **否**（纯热部署） | **已完成并实机 ABBA 验收** |
| **M2** | **`rust_memcomp`** | 内核 Rust (`mm/rust_memcomp/`) | 纯 Rust 语义分层并行压缩内存引擎（Tier-0 扫描/熵预筛 + Tier-1 安全 LZ4 + 64 分片零分配去重 + Tier-2 ZSTD 自适应回缺页节流 + TDMA 帧窗避让） | 是 | **已完成编码与 6.18 Kbuild 双配置编译校验，待上机** |
| **M3** | **Markov 预页表引擎** | 内核 `mm/` | 实时一阶/二阶页面转移马尔可夫图 + 异步 64KB `CONTPTE` 推测预读（TDMA 门控 + 命中率自阻尼） | 是 | **已完成补丁 `0041` 与 6.18 Kbuild 编译/洁净树校验，待上机** |
| **M4** | **`ufs_bbr`** | 内核块层 (`block/`) | UFS 4.0 MCQ 物理感知块调度器（4 车道隔离 + T0 抢占 + SLC 令牌桶 + BBR 读 RTT 拥塞窗口 + TDMA 避让） | 是 | **已完成补丁 `0042` 与 6.18 Kbuild 编译/洁净树校验，待上机** |
| **M5** | **用户态重型核心重铸** | Android 原生库 (`lib64/`) | `BoringSSL (libcrypto.so)` FIPS 完整版 + `libz.so`（Chromium SIMD + zlib 1.3.2 7 扩展符号）+ `libpng.so` + `liblz4.so`（`-mcpu=oryon-1` + Full-LTO + ExtTSP + 自动 FIPS HMAC 注入 + 实机 IR-PGO/ABBA 套件） | **否**（KSU 模块） | **已完成全部 4 库 Oryon-1+LTO 构建与 100% ABI/FIPS 校验，待连机跑 IR-PGO + ABBA 后热部署** |

---

## M1：`chaos v9.0` — 闭环在线物理能耗模型 + 约束 MPC 微架构调度器（✅ 已落地）

- **内核快路径（`opt/chaos/chaos.bpf.c`）**：零 `.text` BPF 子程序，通过 128B 缓存行对齐的 `chaos_mpc_lut`（600ms 租约自动兜底回退至静态 `cfg`）执行无分支 O(1) 策略查表（`c1_promo_util[sib][mclass]`、`headroom_pct[mclass]`、`c0_perf_cap[mclass]`、`c1_perf_cap`、`c0_t0_floor`、`dvfs_deadband`、`pack_util_thresh`、`soc_ddr_floor_pct`），并以 4ms 节流导出 `cpu_snap[8]`。
- **用户态控制面（`opt/chaos/src/{sensors,energy,mpc,bench}.rs`）**：
  - 接入真实 SM8750 Kernel Energy Model（32 档 C0/C1 OPP）、300ms 降采样逐核温区、2S 双电芯电池功率传感（USB/充电态自动冻结 RLS 增益辨识防污染，放电态在线辨识并持久化至 `/data/adb/chaos/energy_model.state`）。
  - 100ms 闭环运行耦合轨 C0↔C1 边际能耗最优分界求解 + 3 步预测时域约束 MPC + 拉格朗日对偶截止期/软温墙控制器（守护进程实测 `0.2%` CPU、`4.4 MB` RSS）。
  - 内置 `chaos bench abba` 零卸载 ABBA 自动化实测套件（100% 规避 `walt.c:2968` 热卸载风险）。

---

## M2：`rust_memcomp` — 纯 Rust 语义分层并行压缩内存引擎（✅ 已落地补丁 `0022`，待内核编译上机）

- **架构落点**：`opt/memcomp/0022-mm-memcomp-rust-tiered-engine.patch` 新增内建内核 Rust crate `mm/rust_memcomp/{codec,dedup,policy,rust_memcomp}.rs`（`CONFIG_MEMCOMP_RUST=y`，`-Copt-level=3`，经 `CONFIG_RUST_INLINE_HELPERS=y` + ThinLTO 与 `mm/memcomp.o` 跨语言内联），保留 C 侧 Linux 6.18 MM/PTE/folio/rmap/memcg 胶水层，全面接管重计算与并发数据结构核心：
  - **Tier-0**：64B 展开整型 `samefill` 扫描 + 65ns 64-cacheline 字节熵快速拒压（跳过加密/媒体不可压缩页的无效 LZ4 消耗）。
  - **Tier-1**：零 `unsafe` 纯 Rust 4KB LZ4-fast 编码与严格边界校验解码器（与标准 LZ4 块格式 100% 互通，支持 `rust_lz4_enable` 实机 ABBA 切换）。
  - **64 分片零分配内容去重**：以 2 级严格无环锁序（`HandleShard -> ContentShard`）+ 预分配平铺开放寻址表替代 C 侧单全局 `mc16_dedup_lock` 与逐页 `kzalloc/kfree`，消除锁争用且 100% PTL/原子上下文安全。
  - **Tier-2 冷页 ZSTD 升阶 + 自适应回缺页反馈**：启用 `MC16_F_ZSTD = BIT(14)`，每核 `ZSTD_DCtx` 复用已有 `local_lock(&memcomp_read_bufs.lock)`（零嵌套锁），要求至少省 `>=12.5%` 且 `>=128B` 才提交；若 ZSTD 回缺页占比 EWMA `>=15%` 自动节流保护交互延迟，并与 `0039` `chaos_soc_tdma_yield` 联动避让 120Hz 渲染帧窗。

---

## M3：实时马尔可夫页面转移图 + 内核异步 64KB `CONTPTE` 推测预填充（✅ 已落地补丁 `0041`，待内核编译上机）

- **架构落点**：`opt/patches/0041-mm-markov-contpte-prefault.patch`（`CONFIG_MARKOV_PREFAULT=y`，`mm/markov_prefault.c` + `include/linux/markov_prefault.h` + `mm/filemap.c` 钩子）：
  - 32 分片 × 64 节点静态预分配一阶/二阶（`prev2 -> prev1 -> cur`）64KB `CONTPTE`（`order-4`）簇转移图，总内存固定有界（约 256 KiB），热路径零动态分配、每分片独立自旋锁。
  - 仅在非顺序跳转命中高置信转移且通过 `0039` `chaos_soc_tdma_yield` 帧窗门控时，经 `WQ_UNBOUND` 异步在非关键核下发 `page_cache_ra_order(&ractl, &ra, 4)`；自带命中率滑动窗口自阻尼（防抖动）与 `/proc/markov_prefault` 实时观测及开关。

---

## M4：`ufs_bbr` — UFS 4.0 MCQ 物理感知块层调度器（✅ 已落地补丁 `0042`，待内核编译上机）

- **架构落点**：`opt/patches/0042-block-ufs-bbr-mcq-scheduler.patch`（`CONFIG_MQ_IOSCHED_UFS_BBR=y`，`block/ufs_bbr.c`），已接入 `opt/chaos_runtime/service.sh`（检测到 `ufs_bbr` 自动切换 `/sys/block/sd[a-f]/queue/scheduler`，否则回退 `adios`）与 `opt/device_check.sh`：
  - 4 车道硬件优先级隔离（`T0_READ > SYNC_READ > SYNC_WRITE > BG_WRITE`），联动 `chaos_soc_task_is_t0()` 抢占并为读请求保留 50% 异步 tag 深度。
  - SLC 写缓存令牌桶（`slc_rate_mb` / `slc_burst_mb`）+ BBR 风格窗口最小读 RTT 拥塞窗口（`write_cwnd`），写突发导致读 RTT 膨胀时自动压低并发写深度；叠加 `chaos_soc_tdma_yield` 帧窗避让与每车道硬老化截止期（零饥饿），元数据打包在 `rq->elv.priv[0..1]`（零请求级堆分配）。

---

## M5：重型用户态核心库重铸（✅ 4 库 Oryon-1 + Full-LTO + 100% ABI/FIPS 构建完成，待连机跑 IR-PGO + ABBA 热部署）

- **构建与校验套件**：`opt/chaos_userland/build_m5_pgo.sh` + `opt/chaos_userland/inject_bssl_fips_hash.py` + `opt/chaos_userland/m5_zlib_132_compat.patch`：
  - **`libcrypto.so`**（上游 BoringSSL `ff52e2d0`，`-DBORINGSSL_FIPS` + 14 份 ARMv8 加密汇编 + 去除原厂 `-DOPENSSL_SMALL` 缩表 + `-mcpu=oryon-1` + Full-LTO + ExtTSP + 自动 FIPS BCM HMAC-SHA256 注入与校验）：**2660/2660 符号 100% PASS**，LSE 原子指令 `4 -> 135`（33.8×），ARMv8 加密指令 `851 -> 1271`（+49.4%）。
  - **`libz.so`**（AOSP Chromium SIMD CRC32/PMULL/NEON + zlib 1.3.2 的 `deflateUsed` 与 6 个 `*_z` 扩展接口）：**98/98 符号 100% PASS（0 缺失 / 0 多余）**，PMULL/crypto 指令 `23 -> 63`（2.74×），体积 `134KB -> 108KB`（-19.1%）。
  - **`libpng.so`**（1.6.51 NEON，**374/374 PASS**）与 **`liblz4.so`**（1.10.0，**137/137 精确 0 缺失 / 0 多余 PASS**）。
  - **实机安全红线**：`bench_m5` 内置与 Android 开机 `/system/bin/boringssl_self_test64` 完全一致的 `FIPS_mode() && BORINGSSL_self_test()` 门禁，连机后运行 `./opt/chaos_userland/build_m5_pgo.sh` 即可完成 2-stage 实机 IR-PGO、FIPS 自检与 `cpu6`/`cpu2` 固定核 ABBA 验收后再推入 KSU 模块。
