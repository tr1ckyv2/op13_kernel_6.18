#!/usr/bin/env python3
"""Fork 专属 vendor 驱动源码修复（Rust ashmem 兼容、chaos 原生所有权门控与传感器桥接；幂等）。"""
import os
import pathlib
import sys

args = sys.argv[1:]
IF_PRESENT = False
ONLY = None	# --only <text>: just the fixes whose file pattern contains it (the op15 tree: its Wi-Fi only)
while args and args[0].startswith("--"):
    if args[0] == "--if-present":
        IF_PRESENT = True
        args = args[1:]
    elif args[0] == "--only":
        ONLY = args[1]
        args = args[2:]
    else:
        sys.exit(f"vendor_fix: unknown option {args[0]}")
T = os.path.abspath(args[0])

# (文件 glob, 旧文本, 新文本, 已修标记)
FIXES = [
    # 6.18 Rust ashmem 不再是 C struct ashmem_area，跳过两处裸解引用防 Panic
    ("**/mm_osvelte/lowmem-dbg.c",
     "static int iter_ashmem(const void *p, struct file *file, unsigned fd)\n"
     "{\n"
     "\tstruct files_acct *acct = (struct files_acct*)p;\n"
     "\tstruct ashmem_area *asma;\n"
     "\n"
     "\tif (!file || !file->private_data || !is_ashmem_file(file))\n"
     "\t\treturn 0;\n"
     "\n"
     "\tasma = file->private_data;\n"
     "\tif (!asma->size || !asma->file)\n"
     "\t\treturn 0;\n"
     "\n"
     "\tif (acct->show) {\n"
     "\t\tosvelte_info(\"inode: %8ld sz: %8zu name: %s\",\n"
     "\t\t\t     file_inode(asma->file)->i_ino, asma->size / SZ_1K,\n"
     "\t\t\t     asma->name[ASHMEM_NAME_PREFIX_LEN] != '\\0' ?\n"
     "\t\t\t     asma->name + ASHMEM_NAME_PREFIX_LEN : ASHMEM_NAME_DEF);\n"
     "\t\treturn 0;\n"
     "\t}\n"
     "\n"
     "\tacct->sz += asma->size;\n"
     "\treturn 0;\n"
     "}\n",
     "static int iter_ashmem(const void *p, struct file *file, unsigned fd)\n"
     "{\n"
     "\t/* op13 fork: 6.18 Rust ashmem private_data is not C struct ashmem_area (opt/vendor_fix.py) */\n"
     "\treturn 0;\n"
     "}\n",
     "op13 fork: 6.18 Rust ashmem private_data"),
    ("**/mm_osvelte/proc-memstat.c",
     "#ifdef CONFIG_ASHMEM\n"
     "\tif (is_ashmem_file(file)) {\n"
     "\t\tstruct ashmem_area *ashmem_data = file->private_data;\n"
     "\n"
     "\t\tif (ashmem_data->file && ashmem_data->size)\n"
     "\t\t\tms->ashmem += SIZE_TO_PAGES(ashmem_data->size);\n"
     "\t\treturn 0;\n"
     "\t}\n"
     "#endif /* CONFIG_ASHMEM */\n",
     "#ifdef CONFIG_ASHMEM\n"
     "\tif (is_ashmem_file(file)) {\n"
     "\t\t/* op13 fork: 6.18 Rust ashmem private_data is not C struct ashmem_area (opt/vendor_fix.py) */\n"
     "\t\treturn 0;\n"
     "\t}\n"
     "#endif /* CONFIG_ASHMEM */\n",
     "op13 fork: 6.18 Rust ashmem private_data"),
    # chaos 原生所有权门控（WALT 下为单条 NOP）
    ("**/cpufreq_bouncing/cpufreq_bouncing.c",
     "#include <linux/cpufreq_bouncing.h>\n",
     "#include <linux/cpufreq_bouncing.h>\n"
     "#include <linux/static_key.h>\n"
     "#include <trace/hooks/sched.h>\n"
     "\n"
     "/* op13 fork: chaos-gate: cpufreq_bouncing header (opt/vendor_fix.py) */\n"
     "extern struct static_key_false __scx_enabled;\n"
     "static __always_inline bool chaos_scx_owns_all(void)\n"
     "{\n"
     "\treturn static_branch_unlikely(&__scx_enabled);\n"
     "}\n",
     "chaos-gate: cpufreq_bouncing header"),
    ("**/cpufreq_bouncing/cpufreq_bouncing.c",
     "\tif (unlikely(!cb))\n"
     "\t\treturn;\n"
     "\n"
     "\t/* check isolated status */\n",
     "\tif (unlikely(!cb))\n"
     "\t\treturn;\n"
     "\n"
     "\t/* op13 fork: chaos-gate: cpufreq_bouncing cb_update (opt/vendor_fix.py) */\n"
     "\tif (chaos_scx_owns_all()) {\n"
     "\t\tcb->acc = 0;\n"
     "\t\tcb->cur_level = cb->max_level;\n"
     "\t\tcb->last_ts = time;\n"
     "#if LINUX_VERSION_CODE >= KERNEL_VERSION(5, 4, 0)\n"
     "\t\tif (freq_qos_check &&\n"
     "\t\t    cb->qos_req.pnode.prio != FREQ_QOS_MAX_DEFAULT_VALUE &&\n"
     "\t\t    likely(cb_qos_wq))\n"
     "\t\t\tqueue_work(cb_qos_wq, &cb->qos_work);\n"
     "#endif\n"
     "\t\treturn;\n"
     "\t}\n"
     "\n"
     "\t/* check isolated status */\n",
     "chaos-gate: cpufreq_bouncing cb_update"),
    ("**/cpufreq_bouncing/cpufreq_bouncing.c",
     "#if IS_ENABLED(CONFIG_OPLUS_FEATURE_CEILING_FREE)\n"
     "\tif (atomic_read(&is_cb_ceiling_free))\n"
     "\t\ttarget = FREQ_QOS_MAX_DEFAULT_VALUE;\n"
     "#endif\n"
     "\n"
     "\tif (freq_qos_update_request(&cb->qos_req, target) < 0)\n",
     "#if IS_ENABLED(CONFIG_OPLUS_FEATURE_CEILING_FREE)\n"
     "\tif (atomic_read(&is_cb_ceiling_free))\n"
     "\t\ttarget = FREQ_QOS_MAX_DEFAULT_VALUE;\n"
     "#endif\n"
     "\t/* op13 fork: chaos-gate: cpufreq_bouncing qos_work (opt/vendor_fix.py) */\n"
     "\tif (chaos_scx_owns_all())\n"
     "\t\ttarget = FREQ_QOS_MAX_DEFAULT_VALUE;\n"
     "\n"
     "\tif (freq_qos_update_request(&cb->qos_req, target) < 0)\n",
     "chaos-gate: cpufreq_bouncing qos_work"),
    ("**/cpufreq_bouncing/cpufreq_bouncing.c",
     "static int __init cb_init(void)\n"
     "{\n"
     "\tint ret = 0;\n"
     "\n"
     "\tinit_complete = false;\n"
     "\tret = cpufreq_register_notifier(&cpufreq_bouncing_register_notifier,\n"
     "\t\t\t\t\tCPUFREQ_POLICY_NOTIFIER);\n"
     "\tif (ret) {\n"
     "\t\tpr_info(\"cpufreq_bouncing register failed!\\n\");\n"
     "\t\treturn -EINVAL;\n"
     "\t}\n"
     "\tpr_info(\"cpufreq bouncing init\\n\");\n"
     "\n"
     "\treturn 0;\n"
     "}\n"
     "\n"
     "static void __exit cb_exit(void)\n"
     "{\n"
     "\tinit_complete = false;\n"
     "\tcpufreq_unregister_notifier(&cpufreq_bouncing_register_notifier,\n"
     "\t\t\t\t\tCPUFREQ_POLICY_NOTIFIER);\n"
     "\tpr_info(\"cpufreq bouncing exit\\n\");\n"
     "}\n",
     "/* op13 fork: chaos-gate: cpufreq_bouncing scx hook (opt/vendor_fix.py) */\n"
     "static void cb_scx_enabled_cb(void *unused, int enabled)\n"
     "{\n"
     "\tint i;\n"
     "\n"
     "\tif (!enabled || !init_complete)\n"
     "\t\treturn;\n"
     "\n"
     "\tfor (i = 0; i < min(NR_CLUS_MAX, cb_pol_idx); ++i) {\n"
     "\t\tstruct cpufreq_bouncing *cb = &cb_stuff[i];\n"
     "\n"
     "\t\tif (!cb->ctl_inited)\n"
     "\t\t\tcontinue;\n"
     "\t\tcb->acc = 0;\n"
     "\t\tcb->cur_level = cb->max_level;\n"
     "#if LINUX_VERSION_CODE >= KERNEL_VERSION(5, 4, 0)\n"
     "\t\tif (cb->qos_req.pnode.prio != FREQ_QOS_MAX_DEFAULT_VALUE &&\n"
     "\t\t    likely(cb_qos_wq))\n"
     "\t\t\tqueue_work(cb_qos_wq, &cb->qos_work);\n"
     "#endif\n"
     "\t}\n"
     "}\n"
     "\n"
     "static int __init cb_init(void)\n"
     "{\n"
     "\tint ret = 0;\n"
     "\n"
     "\tinit_complete = false;\n"
     "\tret = cpufreq_register_notifier(&cpufreq_bouncing_register_notifier,\n"
     "\t\t\t\t\tCPUFREQ_POLICY_NOTIFIER);\n"
     "\tif (ret) {\n"
     "\t\tpr_info(\"cpufreq_bouncing register failed!\\n\");\n"
     "\t\treturn -EINVAL;\n"
     "\t}\n"
     "\tregister_trace_android_vh_scx_enabled(cb_scx_enabled_cb, NULL);\n"
     "\tpr_info(\"cpufreq bouncing init\\n\");\n"
     "\n"
     "\treturn 0;\n"
     "}\n"
     "\n"
     "static void __exit cb_exit(void)\n"
     "{\n"
     "\tinit_complete = false;\n"
     "\tunregister_trace_android_vh_scx_enabled(cb_scx_enabled_cb, NULL);\n"
     "\tcpufreq_unregister_notifier(&cpufreq_bouncing_register_notifier,\n"
     "\t\t\t\t\tCPUFREQ_POLICY_NOTIFIER);\n"
     "\tpr_info(\"cpufreq bouncing exit\\n\");\n"
     "}\n",
     "chaos-gate: cpufreq_bouncing scx hook"),
    # 2) frame_boost/frame_group.c: 保留 policy_util / preferred_cluster 语义更新，跳过所有调频执行器
    ("**/frame_boost/frame_group.c",
     "\tint sf_freq_gpu = 0, sf_freq_nongpu = 0, sf_migr_gpu = 0, sf_migr_nongpu = 0;\n"
     "\n"
     "\tif (!__frame_boost_enabled())\n"
     "\t\treturn false;\n"
     "\n"
     "#if IS_ENABLED(CONFIG_OPLUS_FEATURE_SCHED_CFBT)\n",
     "\tint sf_freq_gpu = 0, sf_freq_nongpu = 0, sf_migr_gpu = 0, sf_migr_nongpu = 0;\n"
     "\n"
     "\tif (!__frame_boost_enabled())\n"
     "\t\treturn false;\n"
     "\t/* op13 fork: chaos-gate: frame_group policy_util (opt/vendor_fix.py) */\n"
     "\tif (scx_enabled())\n"
     "\t\treturn false;\n"
     "\n"
     "#if IS_ENABLED(CONFIG_OPLUS_FEATURE_SCHED_CFBT)\n",
     "chaos-gate: frame_group policy_util"),
    ("**/frame_boost/frame_group.c",
     "\trcu_read_lock();\n"
     "\tif (need_update_prev_freq) {\n"
     "\t\trq = cpu_rq(prev_cpu);\n"
     "\t\tif (fbg_hook.update_freq)\n"
     "\t\t\tfbg_hook.update_freq(rq, SCHED_CPUFREQ_DEF_FRAMEBOOST);\n"
     "\t\telse\n"
     "\t\t\tcpufreq_update_util_wrap(rq, SCHED_CPUFREQ_DEF_FRAMEBOOST);\n"
     "\t}\n"
     "\n"
     "\tif (need_update_next_freq) {\n"
     "\t\trq = cpu_rq(next_cpu);\n"
     "\t\tif (fbg_hook.update_freq)\n"
     "\t\t\tfbg_hook.update_freq(rq, SCHED_CPUFREQ_DEF_FRAMEBOOST);\n"
     "\t\telse\n"
     "\t\t\tcpufreq_update_util_wrap(rq, SCHED_CPUFREQ_DEF_FRAMEBOOST);\n"
     "\t}\n"
     "\trcu_read_unlock();\n",
     "\t/* op13 fork: chaos-gate: frame_group def_update (opt/vendor_fix.py) */\n"
     "\tif (!scx_enabled()) {\n"
     "\t\trcu_read_lock();\n"
     "\t\tif (need_update_prev_freq) {\n"
     "\t\t\trq = cpu_rq(prev_cpu);\n"
     "\t\t\tif (fbg_hook.update_freq)\n"
     "\t\t\t\tfbg_hook.update_freq(rq, SCHED_CPUFREQ_DEF_FRAMEBOOST);\n"
     "\t\t\telse\n"
     "\t\t\t\tcpufreq_update_util_wrap(rq, SCHED_CPUFREQ_DEF_FRAMEBOOST);\n"
     "\t\t}\n"
     "\n"
     "\t\tif (need_update_next_freq) {\n"
     "\t\t\trq = cpu_rq(next_cpu);\n"
     "\t\t\tif (fbg_hook.update_freq)\n"
     "\t\t\t\tfbg_hook.update_freq(rq, SCHED_CPUFREQ_DEF_FRAMEBOOST);\n"
     "\t\t\telse\n"
     "\t\t\t\tcpufreq_update_util_wrap(rq, SCHED_CPUFREQ_DEF_FRAMEBOOST);\n"
     "\t\t}\n"
     "\t\trcu_read_unlock();\n"
     "\t}\n",
     "chaos-gate: frame_group def_update"),
    ("**/frame_boost/frame_group.c",
     "\tif (need_update) {\n"
     "\t\trq = task_rq(tsk);\n"
     "\t\tif (fbg_hook.update_freq)\n"
     "\t\t\tfbg_hook.update_freq(rq, SCHED_CPUFREQ_SF_FRAMEBOOST);\n"
     "\t\telse\n"
     "\t\t\tcpufreq_update_util_wrap(rq, SCHED_CPUFREQ_SF_FRAMEBOOST);\n"
     "\t}\n",
     "\t/* op13 fork: chaos-gate: frame_group sf_update (opt/vendor_fix.py) */\n"
     "\tif (need_update && !scx_enabled()) {\n"
     "\t\trq = task_rq(tsk);\n"
     "\t\tif (fbg_hook.update_freq)\n"
     "\t\t\tfbg_hook.update_freq(rq, SCHED_CPUFREQ_SF_FRAMEBOOST);\n"
     "\t\telse\n"
     "\t\t\tcpufreq_update_util_wrap(rq, SCHED_CPUFREQ_SF_FRAMEBOOST);\n"
     "\t}\n",
     "chaos-gate: frame_group sf_update"),
    ("**/frame_boost/frame_group.c",
     "\traw_spin_unlock_irqrestore(&grp->lock, flags);\n"
     "\n"
     "\trq = task_rq(tsk);\n"
     "\tif (fbg_hook.update_freq)\n"
     "\t\tfbg_hook.update_freq(rq, SCHED_CPUFREQ_IMS_FRAMEBOOST);\n"
     "\telse\n"
     "\t\tcpufreq_update_util_wrap(rq, SCHED_CPUFREQ_IMS_FRAMEBOOST);\n",
     "\traw_spin_unlock_irqrestore(&grp->lock, flags);\n"
     "\n"
     "\t/* op13 fork: chaos-gate: frame_group input_update (opt/vendor_fix.py) */\n"
     "\tif (scx_enabled())\n"
     "\t\treturn;\n"
     "\n"
     "\trq = task_rq(tsk);\n"
     "\tif (fbg_hook.update_freq)\n"
     "\t\tfbg_hook.update_freq(rq, SCHED_CPUFREQ_IMS_FRAMEBOOST);\n"
     "\telse\n"
     "\t\tcpufreq_update_util_wrap(rq, SCHED_CPUFREQ_IMS_FRAMEBOOST);\n",
     "chaos-gate: frame_group input_update"),
    ("**/frame_boost/frame_group.c",
     "\tif (unlikely(fbg_hook.update_freq == NULL))\n"
     "\t\treturn;\n"
     "\n"
     "\tif (fbg_is_ed_task(next, fbg_wall_clock)) {\n",
     "\tif (unlikely(fbg_hook.update_freq == NULL))\n"
     "\t\treturn;\n"
     "\t/* op13 fork: chaos-gate: frame_group ed_hook (opt/vendor_fix.py) */\n"
     "\tif (scx_enabled())\n"
     "\t\treturn;\n"
     "\n"
     "\tif (fbg_is_ed_task(next, fbg_wall_clock)) {\n",
     "chaos-gate: frame_group ed_hook"),
    # 3) frame_boost/cfbt_boost.c: 静默 CFBT 调频通知与选核
    ("**/frame_boost/cfbt_boost.c",
     "inline void notify_update_freq(void)\n"
     "{\n"
     "\tstruct oplus_sched_cluster *cluster;\n"
     "\tint cpu;\n"
     "\tstruct rq *rq = NULL;\n"
     "\n"
     "\trcu_read_lock();\n",
     "inline void notify_update_freq(void)\n"
     "{\n"
     "\tstruct oplus_sched_cluster *cluster;\n"
     "\tint cpu;\n"
     "\tstruct rq *rq = NULL;\n"
     "\n"
     "\t/* op13 fork: chaos-gate: cfbt notify_update_freq (opt/vendor_fix.py) */\n"
     "\tif (scx_enabled())\n"
     "\t\treturn;\n"
     "\n"
     "\trcu_read_lock();\n",
     "chaos-gate: cfbt notify_update_freq"),
    ("**/frame_boost/cfbt_boost.c",
     "bool cfbt_select_task_rq(struct task_struct *p, int *target_cpu)\n"
     "{\n"
     "\tstruct oplus_task_struct *ots;\n"
     "\tint orig_cls_id = -1;\n"
     "\tint cpu;\n"
     "\tstruct oplus_sched_cluster *cluster;\n"
     "\tstruct rq *rq;\n"
     "\n"
     "\tif (!is_cfbt_enabled())\n",
     "bool cfbt_select_task_rq(struct task_struct *p, int *target_cpu)\n"
     "{\n"
     "\tstruct oplus_task_struct *ots;\n"
     "\tint orig_cls_id = -1;\n"
     "\tint cpu;\n"
     "\tstruct oplus_sched_cluster *cluster;\n"
     "\tstruct rq *rq;\n"
     "\n"
     "\t/* op13 fork: chaos-gate: cfbt select_task_rq (opt/vendor_fix.py) */\n"
     "\tif (scx_enabled())\n"
     "\t\treturn false;\n"
     "\n"
     "\tif (!is_cfbt_enabled())\n",
     "chaos-gate: cfbt select_task_rq"),
    # 4) sched_assist/sa_balance.c: chaos 全权接管时跳过 Oplus tick/newidle 均衡
    ("**/sched_assist/sa_balance.c",
     "bool __oplus_tick_balance(void *data, struct rq *rq)\n"
     "{\n"
     "\tif (unlikely(!lb_enable))\n"
     "\t\treturn false;\n",
     "bool __oplus_tick_balance(void *data, struct rq *rq)\n"
     "{\n"
     "\tif (unlikely(!lb_enable))\n"
     "\t\treturn false;\n"
     "\t/* op13 fork: chaos-gate: sa_balance tick (opt/vendor_fix.py) */\n"
     "\tif (scx_enabled())\n"
     "\t\treturn true;\n",
     "chaos-gate: sa_balance tick"),
    ("**/sched_assist/sa_balance.c",
     "\tif (unlikely(!lb_enable))\n"
     "\t\treturn false;\n"
     "\t/*\n"
     "\t * Do not pull tasks towards unavailable cpus.\n",
     "\tif (unlikely(!lb_enable))\n"
     "\t\treturn false;\n"
     "\t/* op13 fork: chaos-gate: sa_balance newidle (opt/vendor_fix.py) */\n"
     "\tif (scx_enabled())\n"
     "\t\treturn true;\n"
     "\t/*\n"
     "\t * Do not pull tasks towards unavailable cpus.\n",
     "chaos-gate: sa_balance newidle"),
    # 5) sched_assist/sa_fair.c: chaos 全权接管时跳过 UX 选核插队 / 抢占干预 / 迁移否决
    ("**/sched_assist/sa_fair.c",
     "\tif (unlikely(!global_sched_assist_enabled))\n"
     "\t\treturn;\n"
     "\n"
     "\tspin_lock_irqsave(orq->ux_list_lock, irqflag);\n",
     "\tif (unlikely(!global_sched_assist_enabled))\n"
     "\t\treturn;\n"
     "\t/* op13 fork: chaos-gate: sa_fair replace_next (opt/vendor_fix.py) */\n"
     "\tif (scx_enabled())\n"
     "\t\treturn;\n"
     "\n"
     "\tspin_lock_irqsave(orq->ux_list_lock, irqflag);\n",
     "chaos-gate: sa_fair replace_next"),
    ("**/sched_assist/sa_fair.c",
     "\t/* this cpu is running in this function, no rcu primitives needed*/\n"
     "\tcurr = rq->curr;\n",
     "\t/* op13 fork: chaos-gate: sa_fair check_preempt (opt/vendor_fix.py) */\n"
     "\tif (scx_enabled())\n"
     "\t\treturn;\n"
     "\n"
     "\t/* this cpu is running in this function, no rcu primitives needed*/\n"
     "\tcurr = rq->curr;\n",
     "chaos-gate: sa_fair check_preempt"),
    ("**/sched_assist/sa_fair.c",
     "void android_rvh_can_migrate_task_handler(void *unused, struct task_struct *p, int dst_cpu, int *can_migrate)\n"
     "{\n"
     "\tif (should_ux_task_skip_cpu(p, dst_cpu))\n",
     "void android_rvh_can_migrate_task_handler(void *unused, struct task_struct *p, int dst_cpu, int *can_migrate)\n"
     "{\n"
     "\t/* op13 fork: chaos-gate: sa_fair can_migrate (opt/vendor_fix.py) */\n"
     "\tif (scx_enabled())\n"
     "\t\treturn;\n"
     "\n"
     "\tif (should_ux_task_skip_cpu(p, dst_cpu))\n",
     "chaos-gate: sa_fair can_migrate"),
    # chaos 语义传感器桥接（配合 0026-sched-ext-chaos-sensor-bridge.patch）
    ("**/sched_assist/sched_assist.c",
     "#include \"sa_common.h\"\n",
     "#include \"sa_common.h\"\n"
     "\n"
     "/* op13 fork: chaos-sensor: sched_assist task hint (opt/vendor_fix.py) */\n"
     "extern u64 (*chaos_vendor_task_hint_fn)(const struct task_struct *p);\n"
     "static u64 chaos_sa_task_hint(const struct task_struct *p)\n"
     "{\n"
     "\tstruct oplus_task_struct *ots;\n"
     "\tu32 ux, im;\n"
     "\tu8 fbg_st, fbg_dp;\n"
     "\n"
     "\tif (unlikely(!p))\n"
     "\t\treturn 0;\n"
     "\tots = get_oplus_task_struct((struct task_struct *)p);\n"
     "\tif (IS_ERR_OR_NULL(ots))\n"
     "\t\treturn 0;\n"
     "\tux = (u32)get_ots_ux_state(ots);\n"
     "\tim = (u32)(READ_ONCE(ots->im_flag) & 0xffffUL);\n"
     "\tfbg_st = (u8)(READ_ONCE(ots->fbg_state) & 0xff);\n"
     "\tfbg_dp = (u8)(READ_ONCE(ots->fbg_depth) & 0xff);\n"
     "\treturn (u64)ux | ((u64)im << 32) | ((u64)fbg_st << 48) | ((u64)fbg_dp << 56);\n"
     "}\n",
     "chaos-sensor: sched_assist task hint"),
    ("**/sched_assist/sched_assist.c",
     "\tux_debug(\"sched assist init succeed!\\n\");\n"
     "\treturn 0;\n",
     "\t/* op13 fork: chaos-sensor: sched_assist register (opt/vendor_fix.py) */\n"
     "\tWRITE_ONCE(chaos_vendor_task_hint_fn, chaos_sa_task_hint);\n"
     "\tux_debug(\"sched assist init succeed!\\n\");\n"
     "\treturn 0;\n",
     "chaos-sensor: sched_assist register"),
    # 7) frame_group.c: 注册无锁 frame/cluster 语义只读回调（policy_util / active / preferred / zone）
    ("**/frame_boost/frame_group.c",
     "int frame_group_init(void)\n",
     "/* op13 fork: chaos-sensor: frame_group hint (opt/vendor_fix.py) */\n"
     "extern u64 (*chaos_vendor_frame_hint_fn)(u32 cluster_id);\n"
     "static u64 chaos_fbg_frame_hint(u32 cluster_id)\n"
     "{\n"
     "\tu64 max_putil = 0;\n"
     "\tu32 active_mask = 0, pref_mask = 0, zone = 0;\n"
     "\tint i;\n"
     "\n"
     "\tfor (i = DEFAULT_FRAME_GROUP_ID; i < MAX_NUM_FBG_ID; i++) {\n"
     "\t\tstruct frame_group *grp = READ_ONCE(frame_boost_groups[i]);\n"
     "\t\tstruct oplus_sched_cluster *pc;\n"
     "\t\tu64 putil;\n"
     "\n"
     "\t\tif (!grp || list_empty_careful(&grp->tasks))\n"
     "\t\t\tcontinue;\n"
     "\t\tactive_mask |= (1U << i);\n"
     "\t\tzone |= (READ_ONCE(grp->frame_zone) & 0xffU);\n"
     "\t\tpc = READ_ONCE(grp->preferred_cluster);\n"
     "\t\tif (cluster_id == U32_MAX || (pc && (u32)READ_ONCE(pc->id) == cluster_id)) {\n"
     "\t\t\tpref_mask |= (1U << i);\n"
     "\t\t\tputil = (u64)atomic64_read(&grp->policy_util);\n"
     "\t\t\tif (putil > max_putil)\n"
     "\t\t\t\tmax_putil = putil;\n"
     "\t\t}\n"
     "\t}\n"
     "\tif (max_putil > 0xffffULL)\n"
     "\t\tmax_putil = 0xffffULL;\n"
     "\treturn max_putil | ((u64)(active_mask & 0xffffU) << 16) |\n"
     "\t       ((u64)(pref_mask & 0xffffU) << 32) | ((u64)(zone & 0xffffU) << 48);\n"
     "}\n"
     "\n"
     "int frame_group_init(void)\n",
     "chaos-sensor: frame_group hint"),
    ("**/frame_boost/frame_group.c",
     "\tif (!build_clusters()) {\n"
     "\t\tret = -1;\n"
     "\t\tofb_err(\"failed to build sched cluster\\n\");\n"
     "\t\tgoto out;\n"
     "\t}\n",
     "\tif (!build_clusters()) {\n"
     "\t\tret = -1;\n"
     "\t\tofb_err(\"failed to build sched cluster\\n\");\n"
     "\t\tgoto out;\n"
     "\t}\n"
     "\t/* op13 fork: chaos-sensor: frame_group register (opt/vendor_fix.py) */\n"
     "\tWRITE_ONCE(chaos_vendor_frame_hint_fn, chaos_fbg_frame_hint);\n",
     "chaos-sensor: frame_group register"),
    # ---- op13 fork: LTPO min fps'i SA/SM modlarında 1 Hz'e sabitle ----
    # ColorOS HWC her karede CONNECTOR_PROP_ADFR_MIN_FPS ile 30/120 yazıp ADFR'yi 90/30'a geri
    # çekiyor; mod geçişlerinde status_reset de sa_min_fps'i refresh_rate'e sıfırlıyor. SA/SM
    # modlarının min-fps tablosunda 1 Hz var (120 SA, 90 SA, 60 SM); OA modunda yok, o yüzden
    # yalnızca son tablo girişi <= 1 olan SA/SM modlarında 1'e sabitleniyor.
    # 1) HWC'nin min_fps değerini prop_val içinde 1'e çevir (tablo 1 Hz destekliyorsa)
    ("**/display-drivers/oplus/SM8750/oplus_adfr.c",
     "\t\t\tif (prop_val & OPLUS_ADFR_SA_MIN_FPS_MAGIC) {\n"
     "\t\t\t\tif (display->panel->cur_mode->timing.refresh_rate == 144) {\n",
     "\t\t\t/* op13 fork: pin ADFR min fps to 1 Hz in SA/SM modes (opt/vendor_fix.py) */\n"
     "\t\t\tif ((display->panel->cur_mode->timing.h_skew == STANDARD_ADFR ||\n"
     "\t\t\t     display->panel->cur_mode->timing.h_skew == STANDARD_MFR) &&\n"
     "\t\t\t    display->panel->cur_mode->priv_info &&\n"
     "\t\t\t    display->panel->cur_mode->priv_info->oplus_adfr_min_fps_mapping_table_count &&\n"
     "\t\t\t    display->panel->cur_mode->priv_info->oplus_adfr_min_fps_mapping_table[\n"
     "\t\t\t\tdisplay->panel->cur_mode->priv_info->oplus_adfr_min_fps_mapping_table_count - 1] <= 1)\n"
     "\t\t\t\tprop_val = (prop_val & ~0x7FULL) | 1;\n"
     "\t\t\tif (prop_val & OPLUS_ADFR_SA_MIN_FPS_MAGIC) {\n"
     "\t\t\t\tif (display->panel->cur_mode->timing.refresh_rate == 144) {\n",
     "op13 fork: pin ADFR min fps to 1 Hz in SA/SM modes"),
    # 2) status_reset (panel power on / timing switch) sonrasında 1 yaz ve gönderilmek üzere işaretle
    ("**/display-drivers/oplus/SM8750/oplus_adfr.c",
     "\t\tp_oplus_adfr_params->sa_min_fps = refresh_rate;\n"
     "\t\tp_oplus_adfr_params->sa_min_fps_updated = false;\n",
     "\t\t/* op13 fork: keep ADFR min fps at 1 Hz after status reset in SA/SM modes (opt/vendor_fix.py) */\n"
     "\t\tif (panel->cur_mode->priv_info &&\n"
     "\t\t    panel->cur_mode->priv_info->oplus_adfr_min_fps_mapping_table_count &&\n"
     "\t\t    panel->cur_mode->priv_info->oplus_adfr_min_fps_mapping_table[\n"
     "\t\t\tpanel->cur_mode->priv_info->oplus_adfr_min_fps_mapping_table_count - 1] <= 1) {\n"
     "\t\t\tp_oplus_adfr_params->sa_min_fps = 1;\n"
     "\t\t\tp_oplus_adfr_params->sa_min_fps_updated = true;\n"
     "\t\t} else {\n"
     "\t\t\tp_oplus_adfr_params->sa_min_fps = refresh_rate;\n"
     "\t\t\tp_oplus_adfr_params->sa_min_fps_updated = false;\n"
     "\t\t}\n",
     "op13 fork: keep ADFR min fps at 1 Hz after status reset in SA/SM modes"),
    # ---- 1Hz pin, part 3: HWC property value is forced before the AUTO_IDLE branch too, so its
    # sw_fps follows 1 instead of its 30/120 request (that branch goto end before the part-1 edit).
    ("**/display-drivers/oplus/SM8750/oplus_adfr.c",
     "\tcase CONNECTOR_PROP_ADFR_MIN_FPS:\n"
     "\t\t/* minfps maybe disappear after state change, so handle it early */\n"
     "\t\tADFR_DEBUG(\"CONNECTOR_PROP_ADFR_MIN_FPS:0x%08llx\\n\", prop_val);\n\n"
     "\t\tif (prop_val & OPLUS_ADFR_SA_MAGIC) {\n",
     "\tcase CONNECTOR_PROP_ADFR_MIN_FPS:\n"
     "\t\t/* minfps maybe disappear after state change, so handle it early */\n"
     "\t\tADFR_DEBUG(\"CONNECTOR_PROP_ADFR_MIN_FPS:0x%08llx\\n\", prop_val);\n\n"
     "\t\t/* op13 fork: force HWC min fps to 1 in SA/SM modes (opt/vendor_fix.py) */\n"
     "\t\tif ((prop_val & OPLUS_ADFR_SA_MAGIC) &&\n"
     "\t\t    (prop_val & OPLUS_ADFR_SA_MIN_FPS_MAGIC) &&\n"
     "\t\t    (display->panel->cur_mode->timing.h_skew == STANDARD_ADFR ||\n"
     "\t\t     display->panel->cur_mode->timing.h_skew == STANDARD_MFR) &&\n"
     "\t\t    display->panel->cur_mode->priv_info &&\n"
     "\t\t    display->panel->cur_mode->priv_info->oplus_adfr_min_fps_mapping_table_count &&\n"
     "\t\t    display->panel->cur_mode->priv_info->oplus_adfr_min_fps_mapping_table[\n"
     "\t\t\tdisplay->panel->cur_mode->priv_info->oplus_adfr_min_fps_mapping_table_count - 1] <= 1)\n"
     "\t\t\tprop_val = (prop_val & ~0x7FULL) | 1;\n\n"
     "\t\tif (prop_val & OPLUS_ADFR_SA_MAGIC) {\n",
     "op13 fork: force HWC min fps to 1 in SA/SM modes"),
    # ---- 1Hz pin, part 4: every min_fps_update() passes min_fps_check(), including idle-mode exit
    # (idle_off_min_fps = 20), sa_mode_restore (refresh_rate) and temperature recovery. Refuse any
    # value above 1 when the mode's mapping table has 1 Hz, so no path can command 30/60/90/120.
    ("**/display-drivers/oplus/SM8750/oplus_adfr.c",
     "\tADFR_DEBUG(\"min fps is %u after check\\n\", min_fps);\n",
     "\t/* op13 fork: never raise the panel min fps above 1 when the mode has 1 Hz (opt/vendor_fix.py) */\n"
     "\tif (((h_skew == STANDARD_ADFR) || (h_skew == STANDARD_MFR)) &&\n"
     "\t    min_fps_mapping_table_count &&\n"
     "\t    panel->cur_mode->priv_info->oplus_adfr_min_fps_mapping_table[\n"
     "\t\tmin_fps_mapping_table_count - 1] <= 1)\n"
     "\t\tmin_fps = 1;\n\n"
     "\tADFR_DEBUG(\"min fps is %u after check\\n\", min_fps);\n",
     "op13 fork: never raise the panel min fps above 1"),
    # ---- palazik be02c18 (JlANBA 6d4a847): IPA GSI start timeout GSI_ASSERT() (= BUG()) -> error ----
    # gsi_start_channel() holds gsi_ctx->mlock when the channel does not start in time; its callers
    # handle an error, so unlock and return the error instead of panicking.
    ("**/dataipa/drivers/platform/msm/gsi/gsi.c",
     "\t\tgsi_dump_ch_info(chan_hdl);\n\t\tGSI_ASSERT();\n\t}\n\n\tGSIDBG(\"GSI Channel=%lu Start success\\n\", chan_hdl);\n",
     "\t\tgsi_dump_ch_info(chan_hdl);\n"
     "\t\tmutex_unlock(&gsi_ctx->mlock);\t/* op13 fork: an error, not BUG() (opt/vendor_fix.py) */\n"
     "\t\treturn -GSI_STATUS_ERROR;\n\t}\n\n\tGSIDBG(\"GSI Channel=%lu Start success\\n\", chan_hdl);\n",
     "op13 fork: an error, not BUG()"),
    # ---- palazik a8859c8: ADSP charger type uses 6.6's enum numbering (9 = APPLE_BRICK_ID); 6.18
    # put PD_SPR_AVS (9) and PD_PPS_SPR_AVS (10) before APPLE_BRICK_ID (now 11). A 100 W SUPERVOOC
    # brick on a non-OnePlus cable arrives as 9 and was read as PD_SPR_AVS, so it stayed a 500 mA
    # SDP and SUPERVOOC never started. Renumber where the reply arrives, for every later reader.
    ("**/charger_ic/oplus_hal_adsp.c",
     "#define MODEL_DEBUG_BOARD\t\"Debug_Board\"\nstatic void handle_message(struct battery_chg_dev *bcdev, void *data,\n",
     "#define MODEL_DEBUG_BOARD\t\"Debug_Board\"\n"
     "/* op13 fork: fw usb type number (opt/vendor_fix.py) */\n"
     "#define OP13_FW_USB_TYPE_APPLE_BRICK_ID\t9\n"
     "static inline u32 op13_fw_usb_type(u32 v)\n"
     "{\n"
     "\treturn v == OP13_FW_USB_TYPE_APPLE_BRICK_ID ? POWER_SUPPLY_USB_TYPE_APPLE_BRICK_ID : v;\n"
     "}\n\n"
     "static void handle_message(struct battery_chg_dev *bcdev, void *data,\n",
     "op13 fork: fw usb type number"),
    ("**/charger_ic/oplus_hal_adsp.c",
     "\tcase BC_USB_STATUS_GET:\n\t\tpst = &bcdev->psy_list[PSY_TYPE_USB];\n"
     "\t\tif (validate_message(bcdev, resp_msg, len) &&\n\t\t    resp_msg->property_id < pst->prop_count) {\n"
     "\t\t\tpst->prop[resp_msg->property_id] = resp_msg->value;\n",
     "\tcase BC_USB_STATUS_GET:\n\t\tpst = &bcdev->psy_list[PSY_TYPE_USB];\n"
     "\t\tif (validate_message(bcdev, resp_msg, len) &&\n\t\t    resp_msg->property_id < pst->prop_count) {\n"
     "\t\t\tpst->prop[resp_msg->property_id] = resp_msg->property_id == USB_ADAP_TYPE ?\n"
     "\t\t\t\top13_fw_usb_type(resp_msg->value) : resp_msg->value;\t/* op13 fork: USB_ADAP_TYPE renumber */\n",
     "op13 fork: USB_ADAP_TYPE renumber"),
    ("**/charger_ic/oplus_hal_adsp.c",
     "\tcase OPLUS_OPCODE_GET_REQ:\n\t\tpst = &bcdev->oplus_psy;\n"
     "\t\tif (validate_message(bcdev, resp_msg, len) &&\n\t\t    resp_msg->property_id < pst->prop_count) {\n"
     "\t\t\tpst->prop[resp_msg->property_id] = resp_msg->value;\n",
     "\tcase OPLUS_OPCODE_GET_REQ:\n\t\tpst = &bcdev->oplus_psy;\n"
     "\t\tif (validate_message(bcdev, resp_msg, len) &&\n\t\t    resp_msg->property_id < pst->prop_count) {\n"
     "\t\t\tpst->prop[resp_msg->property_id] = resp_msg->property_id == OPLUS_USB_TYPE ?\n"
     "\t\t\t\top13_fw_usb_type(resp_msg->value) : resp_msg->value;\t/* op13 fork: OPLUS_USB_TYPE renumber */\n",
     "op13 fork: OPLUS_USB_TYPE renumber"),
    # ---- palazik 61ba875 (JlANBA dee6b61): qcacld 6.7+ hdd_wiphy_lock(NULL, wdev) called
    # wiphy_lock(NULL) (NULL mutex) in the SoftAP channel-switch/CSA paths -> panic. Lock the wdev's
    # wiphy instead. Our qcacld comes from the OnePlus 15 tree (pass 2, P2): run with --only qcacld
    # there, and verify in build_vendor.
    ("**/qcacld-3.0/core/hdd/inc/wlan_hdd_main.h",
     "#else\nstatic inline void hdd_wiphy_lock(struct wiphy *wiphy, struct wireless_dev *dev_ptr)\n"
     "{\n\twiphy_lock(wiphy);\n}\n\n"
     "static inline void hdd_wiphy_unlock(struct wiphy *wiphy, struct wireless_dev *dev_ptr)\n"
     "{\n\twiphy_unlock(wiphy);\n}\n#endif",
     "#else\nstatic inline void hdd_wiphy_lock(struct wiphy *wiphy, struct wireless_dev *dev_ptr)\n"
     "{\n\tif (!wiphy && dev_ptr)\t/* op13 fork: the wdev's wiphy (opt/vendor_fix.py) */\n"
     "\t\twiphy = dev_ptr->wiphy;\n\tif (wiphy)\n\t\twiphy_lock(wiphy);\n}\n\n"
     "static inline void hdd_wiphy_unlock(struct wiphy *wiphy, struct wireless_dev *dev_ptr)\n"
     "{\n\tif (!wiphy && dev_ptr)\n\t\twiphy = dev_ptr->wiphy;\n\tif (wiphy)\n\t\twiphy_unlock(wiphy);\n}\n#endif",
     "op13 fork: the wdev's wiphy"),
    # ---- JlANBA 9dcbdbb: qcom-hv-haptics promoted every dev_dbg() to dev_err() under
    # OPLUS_FEATURE_CHG_BASIC (thousands of vibration log lines); keep dev_dbg as debug and make the
    # aac fill time line dev_dbg too. Runs on the SoC tree (build_soc, --only qcom-hv-haptics).
    ("**/drivers/input/misc/qcom-hv-haptics.c",
     "#ifdef OPLUS_FEATURE_CHG_BASIC\n"
     "#undef dev_dbg\n"
     "#define dev_dbg dev_err\n"
     "#endif",
     "#if 0 /* op13 fork: haptics dev_dbg stays debug, no tap spam (opt/vendor_fix.py) */\n"
     "#undef dev_dbg\n"
     "#define dev_dbg dev_err\n"
     "#endif",
     "op13 fork: haptics dev_dbg"),
    ("**/drivers/input/misc/qcom-hv-haptics.c",
     "\t\tdev_err(chip->dev, \"aac fill time %d\\n\", fill);",
     "\t\tdev_dbg(chip->dev, \"aac fill time %d\\n\", fill);\t/* op13 fork: haptics aac fill */",
     "op13 fork: haptics aac fill"),
]

# (pattern, old, new, done): old is replaced at its first occurrence only (Jlanba/palazik used
# replace(old, new, 1)); the old text must be present, otherwise the build stops.
LOOSE_FIXES = [
    # ---- JlANBA 9dcbdbb: smcinvoke piggyback "invalid scenario" pr_err() is harmless and floods
    # dmesg (hundreds of lines per boot); make it pr_debug. Runs on the techpack tree (build_tp).
    ("**/securemsm-kernel/smcinvoke/compat/smcinvoke.c",
     "\tpr_err(\"%s: invalid scenario\\n\", __func__);",
     "\tpr_debug(\"%s: invalid scenario\\n\", __func__);\t/* op13 fork: smcinvoke log spam (opt/vendor_fix.py) */",
     "op13 fork: smcinvoke log spam"),
]

RL_MARK = "/* op13 fork: rate-limited (opt/vendor_fix.py) */"
RL_COND = ("({ static struct ratelimit_state op13_rs = RATELIMIT_STATE_INIT_FLAGS(op13_rs, 60 * HZ, 3, "
           "RATELIMIT_MSG_ON_RELEASE); __ratelimit(&op13_rs); })")
RL_WRAP = []


def stmt_end(t, i):
    """index just past the ';' that ends the call statement starting at t[i] (parentheses and literals aware)"""
    j = t.index("(", i)
    depth, k = 0, j
    while k < len(t):
        c = t[k]
        if c in "\"'":
            q, k = c, k + 1
            while t[k] != q:
                k += 2 if t[k] == "\\" else 1
        elif c == "(":
            depth += 1
        elif c == ")":
            depth -= 1
            if depth == 0:
                break
        k += 1
    k += 1
    while t[k] in " \t":
        k += 1
    if t[k] != ";":
        sys.exit(f"vendor_fix: call at offset {i} is not a statement")
    return k + 1


def files(pattern):
    if pattern.startswith("**/"):
        # by the end of the full path, the tree's own directory included: build_extra's copy of
        # touchpanel/synaptics_hbp is <W>/synaptics_hbp, whose files sit right in the tree passed
        tail = "/" + pattern[3:]
        paths = sorted(pathlib.Path(dp, fn) for dp, _dn, fns in os.walk(T) for fn in fns
                       if os.path.join(dp, fn).endswith(tail))
        paths = [p for p in paths if p.is_file() and not p.is_symlink()]
    else:
        paths = sorted(p for p in pathlib.Path(T).glob(pattern) if p.is_file() and not p.is_symlink())
    if not paths and not IF_PRESENT:
        sys.exit(f"vendor_fix: no {pattern} in {T}")
    return paths


n = 0
for pattern, call in RL_WRAP:
    if ONLY and ONLY not in pattern:
        continue
    for p in files(pattern):
        rel = p.relative_to(T)
        t = p.read_text(encoding="utf-8", errors="surrogateescape")
        if f"{RL_MARK} {call}" in t:
            continue
        if t.count(call) != 1:
            sys.exit(f"vendor_fix: {rel}: call found {t.count(call)} times: {call[:70]!r}")
        i = t.index(call)
        e = stmt_end(t, i)
        # the marker sits right before the call: "<RL_MARK> <call>" is how a patched file is recognised
        t = t[:i] + f"{{ if ({RL_COND}) {RL_MARK} " + t[i:e] + " }" + t[e:]
        with open(p, "w", encoding="utf-8", errors="surrogateescape", newline="") as f:
            f.write(t)
        print(f"vendor_fix: {rel}: rate-limited {call[:40]}")
        n += 1

for pattern, old, new, done in FIXES:
    if ONLY and ONLY not in pattern:
        continue
    paths = files(pattern)
    if not paths:
        continue
    for p in paths:
        rel = p.relative_to(T)
        t = p.read_text(encoding="utf-8", errors="surrogateescape")
        if done in t:
            continue
        if t.count(old) != 1:
            sys.exit(f"vendor_fix: {rel}: anchor found {t.count(old)} times: {old.strip()[:70]!r}")
        with open(p, "w", encoding="utf-8", errors="surrogateescape", newline="") as f:
            f.write(t.replace(old, new, 1))
        print(f"vendor_fix: {rel}")
        n += 1

for pattern, old, new, done in LOOSE_FIXES:
    if ONLY and ONLY not in pattern:
        continue
    paths = files(pattern)
    if not paths:
        continue
    for p in paths:
        rel = p.relative_to(T)
        t = p.read_text(encoding="utf-8", errors="surrogateescape")
        if done in t:
            continue
        if old not in t:
            sys.exit(f"vendor_fix: {rel}: anchor not found: {old.strip()[:70]!r}")
        with open(p, "w", encoding="utf-8", errors="surrogateescape", newline="") as f:
            f.write(t.replace(old, new, 1))
        print(f"vendor_fix: {rel}")
        n += 1
print(f"vendor_fix: {n} fixes applied to {T}")
