# OnePlus 13 (SM8750 / Linux 6.18) 重型质变工程总路线图

本文件持久化记录五大底层质变级重型工程（Heavyweight Moonshot Projects）的架构目标、硬件前提、体量与推进状态，面向 OnePlus 13（`SM8750` Oryon 2×Prime 4.32GHz + 6×Perf 3.53GHz / 12MiB×2 共享 L2 / UFS 4.0 MCQ / 2S 双电芯 6000mAh / Android 17 / Linux 6.18.70）。

---

## 执行总览

| 序号 | 工程代号 | 所属层 | 颠覆目标 | 需要重编内核？ | 当前状态 |
| :--- | :--- | :--- | :--- | :---: | :--- |
| **M1** | **`chaos v9.0`** | eBPF `sched_ext` + Rust 控制面 | 闭环在线物理能耗建模 + 约束模型预测控制（MPC）微架构调度器 | **否**（纯热部署） | **已完成并实机 ABBA 验收** |
| **M2** | **`rust_memcomp`** | 内核 Rust (`mm/rust_memcomp/`) | 纯 Rust 语义分层并行压缩内存引擎（Tier-0 扫描/熵预筛 + Tier-1 安全 LZ4 + 64 分片零分配去重 + Tier-2 ZSTD 自适应回缺页节流 + TDMA 帧窗避让） | 是 | **已完成编码与 6.18 Kbuild 双配置编译校验，待上机** |
| **M3** | **Markov 预页表引擎** | 内核 `mm/` + eBPF/Rust | 实时页面访问马尔可夫转移图 + 内核异步 64KB `CONTPTE` 推测预填充 | 是 | 已立项，待排期 |
| **M4** | **`ufs_bbr`** | 内核块层 (`block/`) | UFS 4.0 MCQ 物理感知块调度器（读写车道分离 + SLC 令牌桶 + BBR 队列拥塞控制） | 是 | 已立项，待排期 |
| **M5** | **用户态重型核心重铸** | Android 原生库 (`lib64/`) | `BoringSSL (libcrypto+libssl)` + 完整 `zlib-ng`（含 7 个 AOSP 私有符号）+ `libdav1d/libwebp` `-mcpu=oryon-1`（ARMv8.6-A + crypto/dotprod/i8mm/bf16 + v8.7 `afp/rpres`）+ IR-PGO | **否**（KSU 模块） | 已立项，待排期 |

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

## M3：实时马尔可夫页面转移图 + 内核异步 64KB `CONTPTE` 推测预填充

- 运行期捕获缺页虚拟地址簇与文件偏移序列，维护有界（`<4MB`）一阶/二阶马尔可夫转移概率图；命中高概率转移时在非关键核异步预读并直接预建 64KB `CONTPTE` 连续页表项，同时受 `0039` 帧窗 TDMA 门控保护。

---

## M4：`ufs_bbr` — UFS 4.0 MCQ 物理感知块层调度器

- 全新原生内核块调度器 `block/ufs_bbr.c`（替代 `ADIOS`），实现 UFS 4.0 MCQ 读写硬件车道隔离（联动 `0040` T0 混合 `iopoll`）、SLC 写缓存令牌桶防抖动整形，以及 BBR 风格 BDP 队列深度拥塞控制。

---

## M5：重型用户态核心库重铸（`-mcpu=oryon-1` / ARMv8.6-A + IR-PGO）

- 面向 `BoringSSL (libcrypto.so + libssl.so)`、完整 `zlib-ng`（补齐含 `deflateUsed` 在内的 7 个 AOSP 私有符号）及 `libdav1d` / `libwebp`，启用 `-mcpu=oryon-1`（ARMv8.6-A 全集：`aes/pmull/sha2/sha3/sha512/sm3/sm4/crc32/lse/dotprod/i8mm/bf16/frint/bti/pauth`，外加实机 v8.7 `afp/rpres`，避免盲开缺失的 `wfxt` 触发 `SIGILL`）+ Full-LTO + 实机 IR-PGO，强制 100% `check_abi.py` 符号校验与固定核 ABBA 验收。
