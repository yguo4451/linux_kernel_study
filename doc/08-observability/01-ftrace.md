# 45. ftrace 内核观测：function_graph 与 irqsoff

> 阶段七第一课。给内核开 ftrace，从 0 到跑通 `function_graph`（函数调用树）和 `irqsoff`（中断关闭延迟），并实测 `open` 系统调用的完整调用链。全程在 QEMU arm64 + PREEMPT_RT 内核（6.12.112）上完成。

## 一、ftrace 是什么

ftrace 是内核**自带**的跟踪框架，**不需要任何用户态工具**，全靠 `echo`/`cat` 操作 debugfs 就能用，BusyBox 环境即可：

```
                ┌─────────────────────────────────────┐
                │        内核事件源（tracepoint / 函数）│
                └──────────┬──────────────────────────┘
                           │
        ┌──────────────────┴──────────────────┐
        │ ftrace（时间线）                     │ perf（采样计数）
        │ 记录「谁在什么时刻做了什么」          │ 统计「某事件发生了几次/多久」
        │ 接口：/sys/kernel/debug/tracing       │ 接口：perf 工具 + perf_event_open()
        │ 无需用户态工具，echo/cat 即可         │ 需要交叉编译 perf 工具
        └─────────────────────────────────────┘
```

一句话区分：**ftrace 是"逐事件时间线"（查一次延迟/一条调用链），perf 是"统计采样"（查热点）。** 两者共享同一批 tracepoint，只是消费方式不同。

## 二、环境准备：开 ftrace 的构建坑

### 2.1 配置项

`FTRACE` 是 `kernel/trace/Kconfig:182` 的 `menuconfig` 总开关，arm64 defconfig 默认**不开**。在 `build_in_container.sh` 里加：

```bash
"$KERNEL_DIR/scripts/config" --file "$KBUILD_DIR/.config" \
  -e FTRACE -e FUNCTION_TRACER -e FUNCTION_GRAPH_TRACER -e DYNAMIC_FTRACE \
  -e FTRACE_SYSCALLS -e SCHED_TRACER -e IRQSOFF_TRACER -e PREEMPT_TRACER \
  -e PREEMPTIRQ_TRACEPOINTS \
  -d UPROBE_EVENTS -d KPROBE_EVENTS -d FPROBE_EVENTS
```

注意 `make Image`（全量重编，function tracer 要给所有函数入口插桩），不是 `make modules`。

### 2.2 坑 1：UPROBE_EVENTS 会 select UPROBES（6.12 arm64 类型冲突）

只 `-e FTRACE` 会编译失败，报：

```
arch/arm64/kernel/probes/decode-insn.h:31: error: unknown type name 'probe_opcode_t'
arch/arm64/kernel/probes/kprobes.c:61: error: 'struct arch_specific_insn' has no member named 'api'
```

根因：`kernel/trace/Kconfig:736` 的 `UPROBE_EVENTS` 是 `default y`，且 `select UPROBES`。arm64 的 `decode-insn.h` 用了 `probe_opcode_t`，但 `asm/kprobes.h` 只在 `CONFIG_KPROBES` 下才 include `asm/probes.h`（该头定义此类型），于是**单独开 UPROBES（KPROBES 未开）**就崩。

修法：显式 `-d UPROBE_EVENTS -d KPROBE_EVENTS -d FPROBE_EVENTS`（ftrace 核心不依赖 probe-events，只有 `perf probe`/动态插桩才需要）。

### 2.3 坑 2：in-tree 构建残留 `include/generated/` 遮蔽新配置

开了 ftrace 后编译又报：

```
drivers/usb/mtu3/mtu3_trace.c:14: error: redefinition of 'mtu3_dbg_trace'
fs/tracefs/event_inode.c:110: error: invalid use of undefined type 'struct eventfs_entry'
```

根因：源码树残留的 `third_party/linux-*/include/generated/autoconf.h`（旧 in-tree 构建产物）通过 include 路径**遮蔽**了 `O=` 构建树里的新 `autoconf.h`，导致编译器读到旧 config（缺 `CONFIG_TRACING`）——"Makefile 按新 .config 编文件，但编译器读到旧 autoconf.h"。

修法（已写进 `build_in_container.sh` 第 3 节开头）：

```bash
rm -rf "$KERNEL_DIR/include/generated"
```

> 这两个坑都记在仓库记忆 `linux-build-env.md` 第 23、24 条。

## 三、接口速览：`/sys/kernel/debug/tracing`

init 脚本已挂 debugfs（`mount -t debugfs debugfs /sys/kernel/debug`），内核带 ftrace 后目录自动出现：

| 文件 | 作用 |
|------|------|
| `available_tracers` | 列出可用 tracer |
| `current_tracer` | 写入即切换 tracer（`nop` = 关闭） |
| `available_filter_functions` | 可追踪的函数列表（查函数是否可追踪/是否被改名） |
| `set_ftrace_filter` | 函数过滤（leaf 视图） |
| `set_graph_function` | 函数图**根节点**（展开完整子调用树） |
| `set_ftrace_pid` | 只追踪指定 PID |
| `trace` | ASCII 结果（一次性读取） |
| `trace_pipe` | 流式输出（阻塞，配 `head -n`） |
| `tracing_on` | 1/0 开关 |
| `tracing_max_latency` | 延迟类 tracer 记录的最大值 |

源码对应：`kernel/trace/trace.c`（主框架）、`trace_functions_graph.c`（函数图）、`trace_irqsoff.c`（中断延迟）等。

## 四、9 个 tracer 分类

```
function_graph wakeup_dl wakeup_rt wakeup preemptirqsoff preemptoff irqsoff function nop
```

**① 函数追踪类（看"谁调用了谁"）**

| tracer | 作用 |
|--------|------|
| `function` | 只记录函数进入 |
| `function_graph` | 记录进入+退出+耗时，缩进图，最常用 |

**② 延迟追踪类（实时核心，看"最坏情况延迟"）**

| tracer | 测什么 |
|--------|--------|
| `irqsoff` | 最长**关中断**时间 |
| `preemptoff` | 最长**关抢占**时间 |
| `preemptirqsoff` | 两者之和 |
| `wakeup` / `wakeup_rt` / `wakeup_dl` | 任务从被唤醒到上 CPU 的调度延迟 |

> `sched_switch` 不是 tracer，是**事件**（tracepoint `sched:sched_switch`），在 `available_events` 里。

## 五、实战一：function_graph 叶子视图（`set_ftrace_filter`）

```sh
cd /sys/kernel/debug/tracing
echo 0 > tracing_on
echo > trace
echo function_graph > current_tracer
echo do_sys_openat2 > set_ftrace_filter
cat set_ftrace_filter        # 确认 filter 生效（必须看到函数名）
echo 1 > tracing_on
cat /etc/passwd
echo 0 > tracing_on
head -60 trace
```

输出：

```
# tracer: function_graph
# CPU  DURATION                  FUNCTION CALLS
 1) + 10.709 us   |  do_sys_openat2();
 2)   0.958 us    |  do_sys_openat2();
```

- `set_ftrace_filter` 只把目标函数当**叶子**显示（`;` 结尾，不展开子函数）
- 一次 `cat /etc/passwd` 触发一串 open：BusyBox 动态链接，`exec` 时 ld-linux 先打开一堆共享库，最后才打开 `/etc/passwd` 本体

## 六、实战二：function_graph 嵌套树（`set_graph_function`）

想看到完整子调用树，用 `set_graph_function`（以该函数为**根**展开）：

```sh
echo 0 > tracing_on
echo > trace
echo function_graph > current_tracer
echo > set_ftrace_filter              # 清空旧的 filter
echo do_sys_openat2 > set_graph_function
echo 1 > tracing_on
cat /etc/passwd
echo 0 > tracing_on
head -80 trace
```

输出变成带 `{` `}` 的嵌套结构（见第九节完整解读）。

## 七、输出格式解读（`+` 标记的真正含义）

标记**不是**"被中断/被抢占"，而是纯粹的**耗时分级**（`kernel/trace/trace_output.c:529`）：

```c
} mark[] = {
	MARK(1000000000ULL, '$'), /* 1 sec    */
	MARK(100000000ULL , '@'), /* 100 msec */
	MARK(10000000ULL  , '*'), /* 10 msec  */
	MARK(1000000ULL   , '#'), /* 1000 usecs */
	MARK(100000ULL    , '!'), /* 100 usecs */
	MARK(10000ULL     , '+'), /* 10 usecs  */
};
```

所以 `+ 10.709 us` = 该函数耗时超过了 10μs 的 `+` 阈值；无标记 = <10μs。`trace_find_mark()`（`trace_output.c:539`）负责选字符。

## 八、实战三：irqsoff（实时延迟 + QEMU 污染）

```sh
echo irqsoff > current_tracer
echo 0 > tracing_max_latency
echo 1 > tracing_on          # ★ latency tracer 必须开 tracing_on，否则测不到
ping -c 5 10.0.2.2
cat tracing_max_latency
```

实测得到 `7903`（微秒 = 7.9ms）。**这个值别当真**：

- PREEMPT_RT 下"硬关中断"正常是亚微秒~几微秒，7.9ms 大了上千倍；
- 原因是 QEMU/宿主污染：irqsoff 用 guest 时钟打时间戳，宿主 macOS 调度 QEMU vCPU 时 guest 时钟跳变，把宿主暂停也算进去了——和 `05-memory/09 cyclictest` 的 "Max 被宿主调度污染" 同一个坑；
- **绝对值不可信，但 `cat trace` 里的调用栈是真的**——它精确记录了"关中断期间 CPU 停在哪个函数"，这才是 irqsoff 的价值。

> 注意：第一次测得到 `0` 是因为 `tracing_on` 没开（latency tracer 在 `tracing_on=0` 时不记录）。

## 九、open 调用链实测（对上 03-filesystem）

用 `set_graph_function` 抓到的 `do_sys_openat2` 完整嵌套树，就是 `03-filesystem/05 pathwalk` + `06 open 调用链` 的动态版：

```
do_sys_openat2()  {                           总耗时 46.8μs
  getname()                ── ① 拷贝文件名（kmem_cache_alloc_noprof 分配 struct filename）
  get_unused_fd_flags()    ── ② 分配空闲 fd
  do_filp_open() {         ── ③ 打开文件（占 31μs）
    path_openat() {
      alloc_empty_file()      分配 struct file
      init_file()             security_file_alloc（LSM）+ rt_mutex_base_init（RT 锁）
      path_init()             从根目录开始（nd_jump_root → set_root）
      link_path_walk()        逐分量遍历 + inode_permission 权限检查
      lookup_fast()            __d_lookup_rcu：dcache 命中（fast path，无磁盘 IO）
      complete_walk()          try_to_unlazy：RCU 懒路径 → 持引用路径
      may_open()              打开前权限检查
      vfs_open() → do_dentry_open()
        shmem_file_open()     ★ /etc/passwd 在 initramfs(tmpfs) 上，不是 ext4
        file_ra_state_init()  初始化预读状态（03-filesystem/07）
      terminate_walk()        dput + mntput 清理引用
    }
  }
  fd_install()             ── ④ 绑定 fd ↔ struct file
  putname()                ── ⑤ 释放文件名（kmem_cache_free）
}
```

三个 PREEMPT_RT 铁证（trace 里到处都是）：

| 函数 | 含义 |
|------|------|
| `mutex_unlock() → rt_mutex_unlock()` | RT 下 mutex 实际是 rt_mutex |
| `rt_spin_lock()` / `rt_spin_unlock()` | RT 下 spinlock 实际是 rt_spinlock（可睡眠） |
| `migrate_disable()` / `migrate_enable()` | RT 下 spinlock 用禁迁移替代禁抢占 |

这正是 `04-scheduling/11` 和 `06-module/18~19` 读的源码，现在用 tracer 动态观测到了运行时行为。

## 十、练习与下一课

**练习**

1. 用 `available_filter_functions` 查一个函数是否可追踪（观察 `.isra.0`/`.constprop.0` 后缀）。
2. 用 `set_ftrace_pid` 追踪自己的进程，对比和 `set_graph_function` 的区别。
3. 抓 `do_filp_open` 的调用树，在 `03-filesystem/05` 里找到 `lookup_fast` 和 `link_path_walk` 的源码对照。
4. 跑 `wakeup_rt` tracer，观察 RT 任务的调度延迟。

**下一课**：`wakeup_rt`（实时调度延迟）与 tracepoint 事件追踪（`sched:sched_switch`），之后交叉编译 perf 工具对比 ftrace。
