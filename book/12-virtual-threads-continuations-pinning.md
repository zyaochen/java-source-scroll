# JVM-12｜内存模型、锁与虚拟线程｜Virtual Threads、Continuation 冻结/解冻与 synchronized 无 Pinning 演进

> **一句话**：OpenJDK 27 把并发规模瓶颈从内核线程表移回 Java 堆——`VirtualThread` 以二十态状态机与 FIFO `ForkJoinPool` 载体完成 M:N 调度，`Continuation` 在 100–150 ns 摊销预算内把栈帧与 8 槽 `LockStack` 冻结至堆上 `StackChunk` 并借返回屏障懒解冻，JEP 491 改以 64 位虚拟线程编号 `tid` 持有 `ObjectMonitor` 解除 `synchronized` Pinning，JDK 26/27 再放行常见字节码类初始化等待抢占并以 JEP 506 `ScopedValue` 收口 `ThreadLocal` 膨胀。
>
> 🎯 **这篇文档解决什么问题**：基于 OpenJDK 27（`jdk-27.0.1.1-ga`）源码回答五个线上问题：二十态 `VirtualThread` 与 `StackChunk` 如何将单线程压至 1,344 B；`continuationFreezeThaw.cpp` 如何借快慢路径与 `cont_returnBarrier` 实现百纳秒冻结与懒解冻；JEP 491 如何重写 `ObjectMonitor` 消除 `synchronized` Pinning 及 JDK 27 残留 `<clinit>` / JNI 红线；`ThreadLocal` 与 `ScopedValue` 的成本差；以及三起公开事故、网关算例与 12 条 Runbook。
>
> 使用方式：按结构、时序、成本、演进四维展开，核对 OpenJDK 27（`jdk-27.0.1.1-ga`）并配 `calc/12.py`；公开资料核对于 2026 年 12 月。

## 导读 · 先给结论

- **结论 1（M:N 调度与 8 B 紧凑头将百万并发压进 1.25 GiB 堆）**：默认载体池为 FIFO `ForkJoinPool`（`parallelism = availableProcessors()`、`maxPoolSize = max(p, 256)`、`minRunnable = max(p / 2, 1)`）[[17]](https://openjdk.org/jeps/444)。8 B 紧凑头下，裸控制图 240 B（较 12 B 旧头省 32 B）叠 128 字 `StackChunk`（1,104 B）共 1,344 B；100 万挂起并发仅占 1.25 GiB 堆，较平台线程 72 KiB RSS 压缩 54.86 倍（复算见 `calc/12.py`）。
- **结论 2（冻结/解冻快路径摊销 100–150 ns，借返回屏障懒恢复）**：`continuationFreezeThaw.cpp` 为编译帧热路径设定 100–150 ns 预算；单核 10 万次/秒往返（240 ns）仅占 2.40% CPU，较 OS `futex`（4,500 ns，45.00% CPU）省 18.75 倍。`thaw_fast()` 仅恢复顶层 1–2 帧，底帧返回地址改为 `cont_returnBarrier` 按需接力。
- **结论 3（JEP 491 终结 `synchronized` Pinning，执行 `<clinit>` 与 JNI/FFM 仍为红线）**：JDK 24（JEP 491 / `JDK-8338383`）将 `ObjectMonitor::_owner` 改为 64 位 `tid`、把 8 槽 `LockStack` 冻入 `StackChunk`、在争锁与 `Object.wait()` 时卸载并由 `VirtualThread-unblocker` 唤醒[[18]](https://openjdk.org/jeps/491)[[21]](https://github.com/openjdk/jdk/pull/21565)。JDK 26（`JDK-8369238`）放行解释器四类字节码等类初始化时卸载[[22]](https://github.com/openjdk/jdk/pull/27802)；但执行 `<clinit>` 持 `NoPreemptMark`、JNI/FFM 缺 `OopMap`，阻塞仍钉死载体并报 JFR `jdk.VirtualThreadPinned`。
- **结论 4（`ThreadLocal` 随百万并发膨胀，`ScopedValue` 压缩 131 倍）**：4 个典型局部槽（18,920 B）在 100 万并发下耗 17.62 GiB 堆；JDK 25 `ScopedValue`（JEP 506）以不可变 `Snapshot`/`Carrier` 链与默认 16 槽（144 B）缓存压至 137.33 MiB（压缩 131.39 倍）[[19]](https://openjdk.org/jeps/506)，配 `-Djdk.preserveScopedValueCache=false` 挂起缓存归零。
- **结论 5（三起公开事故覆盖载体死锁、定时 `wait` 卡死与 `ThreadLocal` 池化失灵）**：HikariCP `#2293` 暴露 JDK 21 下同步块叠非公平锁耗尽 10/10 载体死锁；`JDK-8373120` 修复 JEP 491 连续定时 `wait` 跨载体踩态致永久 `BLOCKED`；Jackson `#919`/`#1266` 揭示短命虚拟线程下 `ThreadLocal` 零复用并迁至 `newConcurrentDequePool()`。

全文按结构、时序、成本、演进四维拆解二十态 `VirtualThread`、`StackChunk`、快慢冻结与懒解冻、JEP 491 与 `<clinit>` 抢占、`ScopedValue` 成本模型，以及三起公开事故、网关算例与 12 条 Runbook。

![虚拟线程自 JDK 19 至 JDK 27 逐项卸除载体绑定](assets/12-virtual-threads-continuations-pinning/fig-01.svg)

| 章节 | 回答的线上问题 | 核心机制 | 首选工具 |
|---|---|---|---|
| 第 1 章 | 百万虚拟线程为何不撑爆内存，状态与载体如何解耦 | 20 态状态机、FIFO `ForkJoinPool`、`ContinuationEntry`、`StackChunk` | `jcmd Thread.dump_to_file -format=json` |
| 第 2 章 | 挂起与恢复栈帧如何跑进百纳秒，GC 如何扫堆上栈 | `freeze_fast`/`freeze_slow`、`thaw_fast`、`cont_returnBarrier`、G1 半区上限 | `-Xlog:continuations=debug` / JFR |
| 第 3 章 | JEP 491 如何去 `synchronized` Pinning，JDK 27 残留哪些红线 | `owner_id_from(vthread)`、`LockStack` 冻结、`unblocker`、`at_klass_init` | `jcmd JFR.view VirtualThreadPinned` |
| 第 4 章 | `ThreadLocal` 如何诱发 OOM，`ScopedValue` 与载体池如何治 | `ThreadLocalMap`、`ScopedValue.Cache`、`preserveScopedValueCache`、`Semaphore` | JFR / `jcmd GC.class_histogram` |
| 第 5 章 | 载体死锁、定时 `wait` 卡死与 `BufferRecycler` 风暴怎样触发 | HikariCP `#2293`、`JDK-8373120`、Jackson `#919`/`#1266`、20 万网关算例 | `jcmd` / `async-profiler` / `calc/12.py` |
| 第 6 章 | 生产上线虚拟线程与升级 JDK 27 如何做 12 项量化核验 | Pinning 告警、补偿水位、帧指针禁开、依赖升级、舱壁与 Region 校核 | `jcmd` / JFR / JVM 参数 |

---

## 第 1 章 · 结构与底座：M:N 调度、二十态状态机与堆上 `StackChunk`

传统平台线程与 OS 内核线程 1:1 绑定。Linux x86-64 每条线程默认预留 1 MiB 虚拟栈（`-Xss1m`），活跃 RSS 常占 64–80 KiB；10 万并发阻塞 RPC 虚拟栈达 97.66 GiB、物理内存 6.87 GiB，极易撞穿 `vm.max_map_count` 或 `pthread_create` 限额。Project Loom（JDK 19 JEP 425 预览、JDK 21 JEP 444 转正至 JDK 27）[[16]](https://openjdk.org/jeps/425) 在 JVM 内核引入一次性受限续体，让 `VirtualThread` 以 M:N 复用载体，阻塞时冻栈进堆，唤醒后跨载体恢复。

### 1.1 默认 FIFO 载体调度器、`CarrierThread` 与 `Blocker` 补偿

OpenJDK 27 `VirtualThread.java:1330–1356` 构造的 `DEFAULT_SCHEDULER` 是显式启用 `asyncMode = true`（FIFO 队列）的专用 `ForkJoinPool`[[1]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/lang/VirtualThread.java)：

```java
// VirtualThread.java:1330-1356 (OpenJDK 27)
private static ForkJoinPool createDefaultScheduler() {
    ForkJoinWorkerThreadFactory factory = pool -> new CarrierThread(pool);
    String pVal = System.getProperty("jdk.virtualThreadScheduler.parallelism");
    String maxVal = System.getProperty("jdk.virtualThreadScheduler.maxPoolSize");
    String minVal = System.getProperty("jdk.virtualThreadScheduler.minRunnable");
    int parallelism = (pVal != null) ? Integer.parseInt(pVal) : Runtime.getRuntime().availableProcessors();
    int maxPoolSize = (maxVal != null) ? Integer.parseInt(maxVal) : Integer.max(parallelism, 256);
    if (maxVal != null) parallelism = Integer.min(parallelism, maxPoolSize);
    int minRunnable = (minVal != null) ? Integer.parseInt(minVal) : Integer.max(parallelism / 2, 1);
    return new ForkJoinPool(parallelism, factory, (t, e) -> { }, true /* FIFO */,
                 0, maxPoolSize, minRunnable, pool -> true, 30, SECONDS);
}
```

这套调度器锁定四项行为特征：

- **FIFO 抑制请求长尾**：不同于 LIFO 分治的 `commonPool()`，FIFO 防止新请求插队饿死旧请求；16 vCPU 默认 `parallelism = 16`、`maxPoolSize = 256`、`minRunnable = 8`、`corePoolSize = 0`、空闲 30 s 回收。
- **`CarrierThread` 与 `Blocker` 补偿**：载体为 `jdk.internal.misc.CarrierThread`（继承 `ForkJoinWorkerThread`）[[6]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/jdk/internal/misc/CarrierThread.java)，构造期锁定系统 `ClassLoader` 并置空 `inheritableThreadLocals`。遇文件 I/O 或 DNS 等同步 JDK 路径时，`Blocker.begin()` 调 `beginBlocking()`——先 `Continuation.pin()` 再经 `beginCompensatedBlock()` 临时扩容备用载体（封顶 256）；卸载后 `afterYield()` 即调 `endBlocking()` 撤销补偿。
- **单实例复用与双路投递**：`runContinuation` 构造期缓存免分配；`lazySubmitRunContinuation()` 在当前载体本地队列空时走 `lazySubmit()` 省跨核唤醒，`start()`/`yield()` 走外部队列利窃取，遇 OOME 休眠 100 ms 重试。
- **定时器直挂与分片**：默认池复用 `pool.schedule()`；自定义 `Executor` 落入 `DelayedTaskSchedulers` 分片（`VirtualThread-unparker`，默认 `max(highestOneBit(ncpus / 4), 1)`，可配 `-Djdk.virtualThreadScheduler.timerQueues`）。

### 1.2 二十态状态机与 `mount()` / `unmount()` 身份切换

`VirtualThread.java:125–153` 以 `volatile int state` 维护 20 个状态（`NEW = 0` .. `TIMED_WAIT = 18` 共 19 个加 `TERMINATED = 99`），精确隔离执行态、卸载过渡态、卸载稳态、钉死态与就绪态。

![虚拟线程以二十态流转解耦挂载执行与卸载等待](assets/12-virtual-threads-continuations-pinning/fig-02.svg)

| 状态分组 | 精确常量与枚举值 | 是否挂载载体 | 映射 `Thread.State` | 触发转换动作 |
|---|---|---|---|---|
| 生命周期边界 | `NEW(0)`、`STARTED(1)`、`TERMINATED(99)` | 未挂载 | `NEW` / `RUNNABLE` / `TERMINATED` | `start()` 入队；`afterDone()` 唤醒 `join` 并清局部引用 |
| 挂载执行 | `RUNNING(2)` | 已挂载 | 载体态或 `RUNNABLE` | `runContinuation()` CAS 抢占并调 `mount()` |
| 挂起过渡与稳态 | `PARKING(3)`、`PARKED(4)`、`TIMED_PARKING(6)`、`TIMED_PARKED(7)` | 过渡挂载 / 稳态卸载 | `RUNNABLE` / `WAITING` / `TIMED_WAITING` | `park()`/`parkNanos()` 冻结后由 `afterYield()` 落盘 |
| 载体钉死回退 | `PINNED(5)`、`TIMED_PINNED(8)` | 已挂载占 OS 线程 | `WAITING` / `TIMED_WAITING` | `yield` 失败退回 `parkOnCarrierThread()` 并报 JFR |
| 主动让出 | `YIELDING(10)`、`YIELDED(11)` | 过渡挂载 / 稳态卸载 | `RUNNABLE` | `Thread.yield()` 卸载并重提交外部队列 |
| 监视器争锁 | `BLOCKING(12)`、`BLOCKED(13)`、`UNBLOCKED(14)` | 过渡挂载 / 稳态卸载 | `BLOCKED` / `RUNNABLE` | `vthread_monitor_enter()` 置 `BLOCKING`；`unblocker` 置 `UNBLOCKED` |
| 条件等待 | `WAITING(15)`、`WAIT(16)`、`TIMED_WAITING(17)`、`TIMED_WAIT(18)` | 过渡挂载 / 稳态卸载 | `RUNNABLE` / `WAITING` / `TIMED_WAITING` | `Object.wait()` 抢占卸载；通知转 `BLOCKED`，超时转 `UNBLOCKED` |
| 就绪待挂 | `UNPARKED(9)`（及 `UNBLOCKED(14)`、`YIELDED(11)`） | 未挂载 | `RUNNABLE` | 已入 `ForkJoinPool` 队列等待任意载体窃取 |

四处并发护栏保证跨载体零竞态：

1. **挂载身份交换（第 265–304、490–539 行）**：`runContinuation()` CAS 抢到 `RUNNING(2)` 后消费许可并调 `mount()`，写 `carrierThread`、同步中断位，再经 `JVM_SetCurrentThread`（`jvm.cpp:2876–2885`）一次刷新 `JavaThread::_vthread`、`_monitor_owner_id = thread_id(threadObj)` 与 JFR 标识；退出时 `unmount()` 恢复载体并在 `synchronized (interruptLock)` 内清零 `carrierThread`。
2. **过渡态防双载体并发**：冻结前先置 `PARKING`/`BLOCKING`/`WAITING`/`YIELDING`；此间并发 `unpark()`/`unblock()`/`notify()` 只写许可或 `notified` 标志，绝不二次入队。
3. **`afterYield()` 卸载后 Dekker 复检（第 559–659 行）**：载体释放虚拟线程后推进稳态（`PARKED`/`BLOCKED`/`WAIT`），随即复检许可或通知标志；若唤醒落在冻结窗口内，即 CAS 抢回 `UNPARKED`/`UNBLOCKED` 并调 `lazySubmitRunContinuation()`，杜绝丢唤醒。
4. **钉死回退与载体直醒（第 833–902 行）**：冻结失败时退入 `parkOnCarrierThread()` 置 `PINNED`/`TIMED_PINNED` 直接调 `U.park()`，醒后上报 JFR；`unpark()` 识别 `PINNED` 态时在锁内取 `carrierThread` 并直接 `U.unpark(carrier)`。

### 1.3 `VirtualThread` 对象图、48 B `ContinuationEntry` 与堆上 `StackChunk`

核对 OpenJDK 27 源码先纠正一处过时认知：`Thread.java:2593–2600` 的三个 `threadLocalRandom*` 字段已移除 `@Contended("tlr")`，免去了每线程 256 B 填充。在默认 8 B 紧凑头（`UseCompactObjectHeaders=true`）与 4 B 压缩引用下（复算见 `calc/12.py`）：

- **裸控制对象图仅 240 B**：`VirtualThread`（含 `Thread` 100 B 实例/注入字段与自身 51 B 字段，不建 `FieldHolder`）占 160 B、`interruptLock` 8 B、`VThreadContinuation` 40 B、包装 `Runnable` 16 B、`this::runContinuation` Lambda 16 B，合计 240 B；较 12 B 旧头（272 B）省 32 B，100 万并发省 30.52 MiB。
- **载体栈上的 48 B `ContinuationEntry` 锚点**：`enterSpecial()` 在载体栈压入 16 B 对齐的 48 B `ContinuationEntry`（`continuationEntry.hpp:74–97`）[[9]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/continuationEntry.hpp)，存 `_parent`、`_cont`、`_chunk`、`_flags`、`_argsize`、`_parent_cont_fastpath` 与 `uint32_t _pin_count`；`Continuation.pin()` 仅递增 `_pin_count`，非零即拒绝冻结返回 `freeze_pinned_cs(2)`。
- **堆上变长 `StackChunk` 对象**：挂起帧存于 `jdk.internal.vm.StackChunk`（`InstanceStackChunkKlass`）[[3]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/jdk/internal/vm/StackChunk.java)[[10]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/oops/stackChunkOop.hpp)。

![堆上栈块以头部锁栈与位图承载任意深度调用帧](assets/12-virtual-threads-continuations-pinning/fig-03.svg)

`StackChunk` 堆字节数由 `InstanceStackChunkKlass::instance_size(W)`（`instanceStackChunkKlass.inline.hpp:40–58`）确定：

$$
\text{Size}_{\text{StackChunk}}(W) = \text{align}_8\Big(\underbrace{48\text{ B}}_{\text{头部 + 注入元数据}} + \underbrace{8W}_{\text{栈体负载}} + \underbrace{\lceil 2W / 64 \rceil \times 8\text{ B}}_{\text{GC Oop 位图}}\Big)
$$

Java 字段（16 B）叠加 7 个 VM 注入字段（`cont`/`pc`/`maxThawingSize`/`flags`/`lockStackSize`/`atKlassInit`/`hasArgsAtTop`，20 B）加 8 B 头对齐后固定 48 B；尾部 GC 位图按 4 B 压缩引用每字 2 bit 对齐至 64 位字。

| 栈帧深度（64 位字数 $`W`$） | 栈体（B） | 头部 + 元数据（B） | GC 位图（B） | `StackChunk` 总计（B） | 含 240 B 控制图总计（B） |
|---:|---:|---:|---:|---:|---:|
| 32 words（浅调用） | 256 | 48 | 8 | 312 | 552 |
| 64 words（轻 RPC） | 512 | 48 | 16 | 576 | 816 |
| 128 words（典型微服务） | 1,024 | 48 | 32 | 1,104 | 1,344 |
| 256 words（中等业务栈） | 2,048 | 48 | 64 | 2,160 | 2,400 |
| 512 words（深拦截链） | 4,096 | 48 | 128 | 4,272 | 4,512 |
| 1,024 words（深递归） | 8,192 | 48 | 256 | 8,496 | 8,736 |

以 128 字典型栈（1,344 B）对照 Linux 平台线程（1 MiB `-Xss` 虚拟栈，64 KiB 提交栈 + 8 KiB 内核结构 = 72 KiB RSS）：

| 并发阻塞数 | 平台线程虚拟栈（GiB） | 平台线程典型 RSS（GiB） | 虚拟线程堆占用（MiB / GiB） | RSS 压缩倍数 |
|---:|---:|---:|---:|---:|
| 10,000 | 9.77 | 0.69 | 12.82 MiB（0.01 GiB） | 54.86 倍 |
| 100,000 | 97.66 | 6.87 | 128.17 MiB（0.13 GiB） | 54.86 倍 |
| 1,000,000 | 976.56 | 68.66 | 1,281.74 MiB（1.25 GiB） | 54.86 倍 |

`StackChunk` 的 7 位 `flags`（`stackChunkOop.hpp:58–65`）跟踪块状态：`FLAG_HAS_INTERPRETED_FRAMES (1<<0)`、`FLAG_CLAIM_RELATIVIZE`/`FLAG_NOTIFY_RELATIVIZE (1<<1, 1<<2)`、`FLAG_GC_MODE`/`FLAG_HAS_BITMAP (1<<3, 1<<4)`（固化老块禁快写）、`FLAG_HAS_LOCKSTACK (1<<5)`（含冻结轻量锁）与 `FLAG_PREEMPTED (1<<6)`（VM 抢占卸载）。

---

## 第 2 章 · 时序与引擎：`Continuation` 冻结、返回屏障懒解冻与 GC 协作

虚拟线程切换性能落脚在 `continuationFreezeThaw.cpp`[[7]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/continuationFreezeThaw.cpp)——第 101 行明文定下 100–150 ns 单次 `freeze`/`thaw` 摊销预算，依靠内建汇编桩、无 VM 过渡快路径、栈参重叠复用与返回屏障懒解冻四套机制兑现。

### 2.1 `enterSpecial`、`doYield` 与无 VM 过渡冻结快路径

`Continuation.run()`（`Continuation.java:229–285`）CAS 置 `mounted = true`、装入 `scopedValueCache` 后，调 `@IntrinsicCandidate` 的 `enterSpecial()`[[2]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/jdk/internal/vm/Continuation.java)。挂起时 `doYield()` 直入 `freeze_internal<ConfigT, preempt>()`（`continuationFreezeThaw.cpp:1884–1934`）：

```cpp
// continuationFreezeThaw.cpp:1884-1934 (OpenJDK 27, 精简主干)
if (entry->is_pinned()) {
  if (!preempt) { JFR_ONLY(current->set_last_freeze_fail_result(freeze_pinned_cs);) }
  return freeze_pinned_cs;
}
Freeze<ConfigT> freeze(current, cont, sp, preempt);
bool fast = UseContinuationFastPath && current->cont_fastpath();
if (fast && freeze.size_if_fast_freeze_available() > 0) {
  freeze.freeze_fast_existing_chunk(); // 留驻 Java 态，零 VM 过渡复用旧块
  return !preempt ? freeze_epilog(cont) : preempt_epilog(cont, freeze_ok, freeze.last_frame());
}
JRT_BLOCK
  freeze_result res = fast ? freeze.try_freeze_fast() : freeze.freeze_slow();
  freeze_epilog(current, cont, res);
  cont.done();
  return res;
JRT_BLOCK_END
```

冻结按开销逐级退化为三条路径：

1. **极速块复用（零 Java-to-VM 过渡）**：当 `UseContinuationFastPath` 与载体 `cont_fastpath()` 为真（纯编译帧）、尾块未置 `FLAG_GC_MODE` / 无需写屏障、且空闲字数覆盖 `cont_size() - overlap + _monitors_in_lockstack` 时，留在 Java 态执行 `freeze_fast_existing_chunk()`。`freeze_fast_copy()`（第 737–854 行）冲刷栈水印并整段 `memcpy` 拷贝帧体；若尾块留有未解冻父帧，原地重叠栈参区并将返回地址从 `cont_returnBarrier` 还原为父帧 `chunk->pc()`；若有轻量锁则调 `freeze_lockstack()` 搬至块首。
2. **新块 TLAB 快路径**：尾块满载或已固化时进 `JRT_BLOCK` 调 `try_freeze_fast()`，在年轻代 TLAB 分配无屏障新块后仍整块拷贝。
3. **逐帧相对化慢路径（第 856–1130 行）**：遇解释帧、老年代写屏障或 VM 抢占入口时落入 `freeze_slow()`，递归检查各帧——无 `OopMap` 帧或 `call_stub`/`upcall_stub` 立即返回 `freeze_pinned_native(3)`；解释帧则将内部绝对指针转为相对 `fp` 偏移（`relativize_interpreted_frame_metadata`）确保跨载体安全；遇栈溢出或 OOME 返回 `freeze_exception(4)` 平滑退回载体阻塞。

![冻结沿快慢路径复制栈帧并在解冻时借返回屏障懒恢复](assets/12-virtual-threads-continuations-pinning/fig-04.svg)

### 2.2 `thaw_fast`、`cont_returnBarrier` 懒解冻与 `PreserveFramePointer` 代价

重挂时 `prepare_thaw_internal()`（第 2002–2039 行）先摘除空尾块，再按 `thaw_size(chunk) * 8 + 300` B 校验载体 `shadow_zone_safe_limit()`，随后 `Thaw::thaw()` 按需恢复顶层帧：

```cpp
// continuationFreezeThaw.cpp:2132-2137, 2270-2277 (OpenJDK 27)
inline bool can_thaw_fast(stackChunkOop chunk) {
  return !_barriers && _thread->cont_fastpath_thread_state()
         && !chunk->has_thaw_slowpath_condition() && !PreserveFramePointer;
}
void ThawBase::patch_return(intptr_t* sp, bool is_last) {
  address pc = !is_last ? StubRoutines::cont_returnBarrier() : _cont.entryPC();
  ContinuationHelper::patch_return_address_at(sp - frame::sender_sp_ret_address_offset(), pc);
}
```

- **每次仅解冻顶层 1 帧（抢占 stub 时 2 帧）**：`remove_top_compiled_frame_from_chunk()` 只弹顶层 1 个编译帧（顶帧为抢占 runtime stub 时连同紧邻调用帧一起弹出，已标逆优化则当场 `deoptimize`）。
- **返回屏障按需接力**：块内尚有父帧时，`patch_return()` 把底帧返回地址改为 `StubRoutines::cont_returnBarrier()`；直到方法 `ret` 越界才触发屏障再解冻下 1–2 帧，深框架栈在微阻塞循环中全程静卧堆内零搬运。
- **`-XX:+PreserveFramePointer` 扼杀快路径**：`can_thaw_fast()` 显式要求 `!PreserveFramePointer`；为 `perf` 误开该项会迫使每次解冻走 `thaw_slow()` 重建帧链，耗时放大约 5 倍。

| 切换路径 | 典型往返耗时（ns） | 单核 10 万次/秒 CPU 占比 | 相对 OS 加速倍数 | 触发条件 |
|---|---:|---:|---:|---|
| `freeze_fast` + `thaw_fast` | 240 | 2.40% | 18.75 倍 | 纯编译帧、年轻代复用块、未开 `PreserveFramePointer` |
| `freeze_slow` + `thaw_slow` | 1,200 | 12.00% | 3.75 倍 | 解释帧、老年代屏障、`LockStack` 搬运、抢占或开 `PreserveFramePointer` |
| OS 平台线程 `futex` 切换 | 4,500 | 45.00% | 1.00 倍 | 内核调度器上下文切换与 TLB/缓存失效 |

### 2.3 GC 堆上栈扫描、并发相对化与 G1 半 Region 天花板

未挂载虚拟线程的 `StackChunk` 是普通堆对象而非 GC Root，无强引用可达的「遗忘」虚拟线程可直接被 GC 静默回收。并发 GC 与大栈深度下需注意两项硬边界：

1. **老年代位图固化与并发相对化**：`StackChunk` 经 GC 扫描或晋升老年代后，`transform()` 置 `FLAG_GC_MODE | FLAG_HAS_BITMAP` 把引用位固化进尾部 Oop 位图，避免重复解析编译元数据；ZGC/Shenandoah 解冻前还调 `relativize_chunk_concurrently()`（第 2370–2376 行）相对化派生指针。固化块不再覆写，下次冻结新建年轻代块并以 `parent` 链起。
2. **G1 禁止巨型 `StackChunk`**：`g1CollectedHeap.cpp:1362–1363` 将 `_stack_chunk_max_size` 覆写为 `_humongous_object_threshold_in_words`（半个 G1 Region）[[15]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/g1/g1CollectedHeap.cpp)。单次冻结越界时 `allocate_chunk()` 直接抛 `StackOverflowError("Humongous stack chunk")`（抢占路径退回 Pinning）。按 `calc/12.py` 求解上限如下：

| G1 Region（MiB） | Humongous 阈值（KiB） | 单块最大可冻结字数 | 最大可冻结栈字节（KiB） |
|---:|---:|---:|---:|
| 1 | 512 | 63,543 | 496.43 |
| 2 | 1,024 | 127,093 | 992.91 |
| 4 | 2,048 | 254,193 | 1,985.88 |
| 8 | 4,096 | 508,393 | 3,971.82 |
| 16 | 8,192 | 1,016,794 | 7,943.70 |
| 32 | 16,384 | 2,033,595 | 15,887.46 |

小堆（1 MiB Region）单次可冻结栈仅 496.43 KiB（不足 `-Xss1m` 一半）；深递归框架在阻塞点若撞穿该阈值会突然抛 `StackOverflowError`，显式调大 `-XX:G1HeapRegionSize=4m` 可提至 1,985.88 KiB。

---

## 第 3 章 · 核心破局：JEP 491 解除 `synchronized` Pinning 与 JDK 27 残留边界

JDK 21–23 时期，推广虚拟线程最大的现实阻力是存量生态中无处不在的 `synchronized`。旧监视器把所有权绑在载体平台线程：`ObjectMonitor::_owner` 存 `JavaThread*`，轻量锁停在载体锁栈。若持锁卸载并换载体恢复，`monitorexit` 会因指针不匹配破坏所有权；在 `monitorenter` 争用或 `Object.wait()` 中又身处 HotSpot C++ 栈帧，只能把整条 OS 载体钉死在 `ParkEvent`。

### 3.1 JEP 491 三支柱：`tid` 持锁、`LockStack` 冻结与抢占卸载

JDK 24 交付的 JEP 491（PR `#21565` / `JDK-8338383`，覆盖 x64/aarch64/riscv/ppc）从三根支柱重写了同步与续体交界面，延续为 OpenJDK 27 默认行为。

#### 支柱一：重量级监视器改按 64 位虚拟线程编号 `tid` 认主

在 `objectMonitor.hpp:172–191` 与 `objectMonitor.inline.hpp:43–51` 中，`_owner` 与 `_succ` 从 `JavaThread*` 改为 `int64_t` 线程编号（`NO_OWNER = 0`、`ANONYMOUS_OWNER = 1`、`DEFLATER_MARKER = 2`，常规线程 ID 自 3 起）[[11]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/objectMonitor.cpp)：

```cpp
// objectMonitor.inline.hpp:43-51 & jvm.cpp:2876-2885 (OpenJDK 27)
inline int64_t ObjectMonitor::owner_id_from(JavaThread* thread) { return thread->monitor_owner_id(); }
inline int64_t ObjectMonitor::owner_id_from(oop vthread) { return java_lang_Thread::thread_id(vthread); }
// 每次 mount() / unmount() 调 JVM_SetCurrentThread 同步刷新载体 _monitor_owner_id：
thread->set_vthread(threadObj);
thread->set_monitor_owner_id(java_lang_Thread::thread_id(threadObj));
```

虚拟线程 A 在载体 C1 上持锁时 `_owner = tid(A)`；遇 I/O 卸载后 `_owner` 维持不变，C1 立刻服务他人；稍后 A 挂回 C2，C2 刷新 `_monitor_owner_id = tid(A)`，执行 `monitorexit` 精准解锁。

#### 支柱二：无竞争轻量锁免膨胀，8 槽 `LockStack` 直接随栈冻结

无竞争 `synchronized` 仅占载体 8 槽 `LockStack`（上限 64 B）。冻结时 `freeze_lockstack()`（`continuationFreezeThaw.cpp:553–559`）把锁 `oop` 挪至 `chunk->start_address()` 并置 `FLAG_HAS_LOCKSTACK`；GC 经 `oop_oop_iterate_lockstack` 修正锁地址，中途遇争抢则走 `ANONYMOUS_OWNER` 透明膨胀；恢复顶帧时 `thaw_lockstack()` 搬回新载体锁栈，清标后可重返 `thaw_fast()`。

#### 支柱三：争用 `monitorenter` / `Object.wait()` 抢占卸载与 `VirtualThread-unblocker` 派发

虚拟线程 B 在 `ObjectMonitor::enter_with_contention_mark()`（`objectMonitor.cpp:560–583`）或 `wait()`（第 1732–1785 行）遇阻时，触发抢占卸载：

![监视器改按虚拟线程编号持锁并由专用唤醒线程派发](assets/12-virtual-threads-continuations-pinning/fig-05.svg)

```cpp
// objectMonitor.cpp:560-583 (OpenJDK 27)
ContinuationEntry* ce = current->last_continuation();
if (ce != nullptr && ce->is_virtual_thread()) {
  notify_contended_enter(current, post_jvmti_events);
  result = Continuation::try_preempt(current, ce->cont_oop(current));
  if (result == freeze_ok) {
    if (vthread_monitor_enter(current)) {
      current->set_preemption_cancelled(true); // 冻结瞬间恰好抢到锁，取消卸载
    }
    current->set_current_pending_monitor(nullptr);
    return;
  }
}
```

整套抢占链路含四处关键设计：

1. **前置门禁（`continuation.cpp:60–154`）**：`Continuation::try_preempt()` 借 `UnmountBeginMark` 核验处于 `RUNNING` 且无挂起 JVMTI `popframe`/`earlyret` 或异步异常；冻结若抛 OOME 则清异常并退回载体阻塞，守住 `monitorenter` 无异常契约[[8]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/continuation.cpp)。
2. **先冻后入队与 C 堆 64 B `ObjectWaiter`（`objectMonitor.cpp:1132–1182`）**：冻结后载体栈即将释放，故 `vthread_monitor_enter()` 在 C++ 堆分配 64 B `ObjectWaiter(vthread, this)` 挂入 `_entry_list`（`_thread == nullptr` 标示虚拟线程），递增 `_unmounted_vthreads` 与 `_contentions`，指针记入注入字段 `objectWaiter` 并置态 `BLOCKING(12)`；10,000 条并发争锁仅增 625.00 KiB 原生内存。
3. **守护线程 `VirtualThread-unblocker` 隔离 `monitorexit`**：原锁主 `exit()`（第 1610–1637 行）不在 C++ 释锁路径回调 Java，而是清 `_owner` 加全屏障后，以无锁 CAS 将继任者压入全局链表 `ObjectMonitor::_vthread_list_head` 并唤醒 `VirtualThread-unblocker`（`VirtualThread.java:1415–1444`），由后者经 `JVM_TakeVirtualThreadListToUnblock` 批量摘链提交载体池。
4. **解冻重抢与非公平再卸载**：B 重挂后在 `thaw_slow()`（第 2384–2400 行）调 `mon->resume_operation()` 抢锁；成功则由 `vthread_epilog()` 清理等待节点，若被非公平截胡则置回 `BLOCKING(12)` 并经 `push_cleanup_continuation()` 立即再次卸载。

### 3.2 JDK 26/27 新突破：类初始化等待抢占与残留 Pinning 红线

OpenJDK 27 中 `instanceKlass.cpp:1275–1352` 将类初始化（`<clinit>`）拆成两条分支[[12]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/oops/instanceKlass.cpp)：

```cpp
// instanceKlass.cpp:1275-1352 (OpenJDK 27)
{
  Handle h_init_lock(THREAD, init_lock());
  ObjectLocker ol(h_init_lock, CHECK_PREEMPTABLE);
  while (is_being_initialized() && !is_reentrant_initialization(jt)) {
    ThreadWaitingForClassInit twcl(THREAD, this);
    ol.wait_uninterruptibly(CHECK_PREEMPTABLE); // 路径 A：等待他线程完成 <clinit>
  }
  set_init_state(being_initialized);
  set_init_thread(jt);
}
NoPreemptMark npm(THREAD); // 路径 B：执行 <clinit> 本体期间禁止抢占卸载
```

JDK 26（`JDK-8369238` / PR `#27802`）复用监视器抢占，放行解释器沿 `new`/`invokestatic`/`getstatic`/`putstatic` 等待他线程 `<clinit>` 时卸载：`finalize_freeze()` 置 `chunk->set_at_klass_init(true)`（含参 `invokestatic` 置 `has_args_at_top`），`ObjectMonitor::_object_strong` 保活锁对象，恢复时在 `thaw_slow()` 清标重放字节码，化解了「初始化线程等子虚拟线程、子虚拟线程等载体、载体等类初始化」死锁。

即便如此，OpenJDK 27 仍保留三类明确的残留 Pinning 红线：

1. **正在执行 `<clinit>` 本体**：初始化线程压入 `NoPreemptMark` 且跨 `JavaCalls::call` 原生帧，静态块内的任何 I/O 或锁阻塞均钉死载体。
2. **非常规类初始化等待**：反射（`Class.forName`）、`MethodHandle`、隐藏类或已编译路径等他线程 `<clinit>` 未设 `at_preemptable_init()`，依然钉死载体。
3. **JNI、FFM 本地帧与 `Continuation.pin()` 临界区**：含 JNI/FFM 原生帧、`call_stub`/`upcall_stub`（`freeze_pinned_native`）或显式临界区（`freeze_pinned_cs`）时无法搬迁 C 栈，强制钉死载体。

![JDK 27 中四类同步与本地边界的卸载能力对照](assets/12-virtual-threads-continuations-pinning/fig-06.svg)

### 3.3 JFR `jdk.VirtualThreadPinned` 监控与 `-Djdk.tracePinnedThreads` 退役

JDK 21–23 的 `-Djdk.tracePinnedThreads=full` 打印栈迹时会触发类加载与 `System.out` 锁，曾诱发死锁与崩溃。JEP 491 在 JDK 24 已彻底删除该属性（OpenJDK 27 配之无输出），观测统一收口至 JFR `jdk.VirtualThreadPinned`（`metadata.xml:197–201`，含 `blockingOperation`、`pinnedReason`、`carrierThread` 与完整调用栈）[[14]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/jfr/metadata/metadata.xml)。`JavaThread::post_vthread_pinned_event()`（`javaThread.cpp:2123–2147`）精确分类原因[[13]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/javaThread.cpp)：

```cpp
// javaThread.cpp:2127-2145 (OpenJDK 27)
if (class_to_be_initialized() != nullptr)
  jio_snprintf(reason, sizeof reason, "Waited for initialization of %s by another thread", ...);
else if (class_being_initialized() != nullptr)
  jio_snprintf(reason, sizeof reason, "VM call to %s.<clinit> on stack", ...);
else if (result == freeze_pinned_native)
  event->set_pinnedReason("Native or VM frame on stack");
else
  jio_snprintf(reason, sizeof reason, "Freeze or preempt failed (%d)", result);
```

线上直接执行 `jcmd <pid> JFR.view VirtualThreadPinned`（按栈聚合 `MAX(duration)` 与 `SUM(duration)`）或 `jfr print --events jdk.VirtualThreadPinned` 即可秒级定位残余原生帧或 `<clinit>` 热点。

---

## 第 4 章 · 成本与治理：利特尔法则、内存膨胀与 `ScopedValue`（JEP 506）

虚拟线程不增加单核 CPU 算力，而是重塑高并发在途容量天花板与内存斜率。生产治理需守住三条定量边界：载体饥饿断崖、`ThreadLocal` 与 `ScopedValue` 内存分叉，以及绝不池化虚拟线程的舱壁纪律。

### 4.1 利特尔法则与载体饥饿的百倍断崖

由利特尔法则 $`L = \lambda \times (W_{\text{cpu}} + W_{\text{io}})`$，取 16 vCPU（`parallelism = 16`、`maxPoolSize = 256`、`minRunnable = 8`）、单请求 0.2 ms CPU 加 20.0 ms I/O（总 $`W = 20.2`$ ms），按 `calc/12.py` 核算四态吞吐上限：

| 运行态（16 vCPU，$`W_{\text{cpu}} = 0.2`$ ms，$`W_{\text{io}} = 20.0`$ ms） | 活跃载体上限 | 吞吐上限（req/s） | 相对基准 | 额外 OS 线程与表象 |
|---|---:|---:|---:|---|
| 无 Pinning 理想卸载（纯 Java NIO + JDK 27 同步） | 16 | 80,000.00 | 100.00% | 0 条；稳态 $`L = 1,616`$ 仅占 2.07 MiB 堆 |
| 触发 `Blocker` 补偿（本地文件/DNS 阻塞） | 256 | 12,673.27 | 15.84% | +240 条备用 OS 载体线程 |
| 遭遇未补偿 Pinning（JNI/FFM 或 JDK 21 同步块） | 16 | 792.08 | 0.99% | 退化 101.00 倍；CPU < 2%、P99 陡升 |
| 载体全部钉死且环状互等（$`N_{\text{pinned}} \ge 16`$） | 0 可用 | 0.00 | 0.00% | 进程存活但彻底停摆 |

16 核服务在 20 ms 阻塞路径一旦触发未补偿 Pinning，吞吐由 80,000 req/s 坍缩至 792.08 req/s（退化 101.00 倍），呈现「CPU 极闲、请求大片超时」的假死表象。

### 4.2 `ThreadLocal` 百万并发膨胀 vs `ScopedValue`（JEP 506）

200 条平台线程时代用 `ThreadLocal` 缓存大缓冲总占不过几 MiB；换到每请求虚拟线程后，在长连接与短请求两端同时反噬：

1. **长连接静态堆膨胀**：`ThreadLocalMap`（`ThreadLocal.java:358–404`，`INITIAL_CAPACITY = 16`、负载因子 $`2/3`$）在 8 B 紧凑头下表结构加 4 个 `Entry` 占 232 B[[5]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/lang/ThreadLocal.java)。若每虚拟线程挂 4 个常见载荷（16 KiB 缓冲、1,536 B 日期格式化器、512 B MDC、256 B 鉴权上下文，共 18,688 B），单线程达 18,920 B（线程与栈块总和 1,344 B 的 14.08 倍）；10 万并发耗 1.76 GiB，100 万并发耗 17.62 GiB，直接击穿 16 GiB 堆（复算见 `calc/12.py`）。
2. **短命请求零复用分配风暴**：20,000 req/s 短命虚拟线程每条写 18,920 B 随即销毁，复用率 0%，制造 360.87 MiB/s 无效 Young GC 垃圾。
3. **`InheritableThreadLocal` 深拷贝**：派生子虚拟线程时 `createInheritedMap()` 全表复制，扇出呈 $`O(N \times M)`$ 放大。

JDK 25 正式转正的 `ScopedValue`（JEP 506，协同 JEP 525 `StructuredTaskScope`[[20]](https://openjdk.org/jeps/525)）在 `ScopedValue.java:258–295, 720–888` 根除三项短板[[4]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/lang/ScopedValue.java)：

```java
// ScopedValue.java:258-295, 720-728 (OpenJDK 27 核心剪枝与两路缓存)
static final class Snapshot {
    final Snapshot prev; final Carrier bindings; final int bitmask;
    Object find(ScopedValue<?> key) {
        int bits = key.bitmask();
        for (Snapshot s = this; containsAll(s.bitmask, bits); s = s.prev)
            for (Carrier c = s.bindings; c != null && containsAll(c.bitmask, bits); c = c.prev)
                if (c.getKey() == key) return c.get();
        return NIL;
    }
}
// 默认 CACHE_TABLE_SIZE = 16 -> Object[32] (144 B); -Djava.lang.ScopedValue.cacheSize=2|4|8|16
// -Djdk.preserveScopedValueCache=true|false (Continuation.java:53-54)
```

- **词法作用域自动解绑**：`ScopedValue.where(K, V).call(...)` 结束自动回退快照并清受影响缓存槽，无 `remove()` 泄漏且禁下游篡改。
- **32 位双槽位掩码剪枝**：每键分配互异主备槽位拼 32 位 `bitmask`，未绑定键单条位与即剪枝返回。
- **O(1) 零拷贝子线程继承**：`StructuredTaskScope.fork()` 仅传 4 B 不可变 `Snapshot` 引用，单次绑定 48 B（`Carrier` 24 B + `Snapshot` 24 B），任意子线程零拷贝共享。
- **挂起可卸载缓存**：默认保留 144 B 缓存数组，100 万并发仅占 137.33 MiB（比 `ThreadLocal` 压缩 131.39 倍；`cacheSize=4` 缩至 45.78 MiB）。百万闲置长连接设 `-Djdk.preserveScopedValueCache=false` 在每次卸载时置空 `scopedValueCache`，挂起缓存驻留归零。

![线程局部变量随百万并发膨胀而作用域值零拷贝共享](assets/12-virtual-threads-continuations-pinning/fig-07.svg)

### 4.3 反模式边界：绝不池化虚拟线程、`Semaphore` 舱壁与本地阻塞隔离

JEP 444 与 Oracle JDK 25 指南明确禁止池化虚拟线程[[29]](https://docs.oracle.com/en/java/javase/25/core/virtual-threads.html)：创建仅 240 B，池化反致脏上下文与排队死锁。应每请求用 `Executors.newVirtualThreadPerTaskExecutor()`（或 `StructuredTaskScope`）新建虚拟线程，下游 DB/RPC 并发限流改用有界 `Semaphore`（等待许可时自动卸载）；纯 CPU 计算留给平台线程池或 `ForkJoinPool`，同步阻塞 JNI/FFM 卸载到独立有界平台池。

```java
// 推荐模式：每请求虚拟线程 + Semaphore 舱壁 + ScopedValue 只读上下文
private static final ScopedValue<RequestContext> CTX = ScopedValue.newInstance();
private final Semaphore dbBulkhead = new Semaphore(64);

Response serve(Request req, RequestContext ctx) throws Exception {
    return ScopedValue.where(CTX, ctx).call(() -> {
        dbBulkhead.acquire(); // 等待许可期间自动 unmount，零载体占用
        try { return queryDatabase(req, CTX.get()); }
        finally { dbBulkhead.release(); }
    });
}
```

![高并发服务在虚拟线程池隔离与上下文间的治理决策树](assets/12-virtual-threads-continuations-pinning/fig-08.svg)

---

## 第 5 章 · 典型故障与公开事故：载体死锁、定时等待挂死与缓冲分配风暴

虚拟线程把高并发故障表象从「线程池打满、CPU 飙高」转为「CPU 空闲却全盘卡死」「单线程永久 `BLOCKED`」与「Young GC 分配陡增」。以下三起公开事故与一套网关算例给出完整诊断链。

### 5.1 【公开事故】HikariCP + Logback（JDK 21，2025）：`synchronized` 叠加非公平 `ReentrantLock` 耗尽 10/10 载体线程死锁

- **背景与现象**：2025 年 2 月，社区在 `brettwooldridge/HikariCP` 提交 Issue `#2293`（*Prevent virtual Threads deadlock on HikariPool initialisation*）[[24]](https://github.com/brettwooldridge/HikariCP/issues/2293)，报告一台运行 Java 21 虚拟线程、配 10 条载体的服务在连接池初始化阶段彻底冻结：进程存活、零报错，全部请求无响应。
- **源码级根因链**：线程转储复原了「内置同步块 + 非公平显式锁 + 有界载体池」环状死锁：
  1. 载体 C10 上的 VT-10 进入 `HikariDataSource.getConnection()`（第 111 行 `synchronized (this)`），在 `checkFailFast()` 中调 Logback `Logger.info()` 争抢非公平 `ReentrantLock`。
  2. 原日志锁主释锁时唤醒了已卸载的 VT-X；VT-10 抢锁失败 `park()`，但因 JDK 21 外层 `synchronized` 禁冻结，退入 `parkOnCarrierThread()` 钉死载体 C10。
  3. 其余 9 个并发请求涌入 `getConnection()` 的 `synchronized (this)`，全部钉死在 C1–C9 上，可用载体归零。
  4. 已获许可、只需挂载数微秒即可释放日志锁的 VT-X 躺在 `ForkJoinPool` 队列中永远等不到载体，全盘死锁。同期 MySQL Connector/J 因 `synchronized(connectionMutex)` 包裹网络 I/O 也广泛钉死载体，由 PR `#91` 改为 `ReentrantLock`[[25]](https://github.com/mysql/mysql-connector-j/pull/91)。

![十条载体全部被同步块钉死触发环状调度死锁](assets/12-virtual-threads-continuations-pinning/fig-09.svg)

- **处置与启示**：Issue `#2293` 于 2025 年 5 月随 JDK 24 关闭。根本解法是升级至含 JEP 491 的 JDK 24+/25 LTS/27，使 C1–C9 争锁与 C10 等待全自动卸载；暂留 JDK 21 需在主线程预热连接池并审计 `synchronized` 嵌套锁/I/O 依赖。

### 5.2 【公开事故】OpenJDK HotSpot（JDK-8373120，2026）：JEP 491 后连续定时 `Object.wait` 跨载体竞态致虚拟线程永久卡死 `BLOCKED`

- **背景与现象**：2026 年 1 月，OpenJDK 在 JDK 24/25/26 的 HTTP/3 `httpclient` 压测（`H3MultipleConnectionsToSameHost`）中捕获间歇挂死：虚拟线程永久停在 `BLOCKED`。缺陷登记为 JDK-8373120（*Virtual thread stuck in BLOCKED state*），由 Patricio Chilano Mateo 经 PR `#29255` 修复合入 JDK 27 并回移至 JDK 25u/26u[[23]](https://github.com/openjdk/jdk/pull/29255)。
- **源码级根因链**：修复前，`VirtualThread.afterYield()` 处理定时 `Object.wait(timeout)` 时，在 `synchronized (timedWaitLock())` 内递增 `timedWaitSeqNo`、注册超时并置 `state = TIMED_WAIT(18)` 后即出锁，锁外才判 `if (notified && compareAndSetState(newState, BLOCKED))`。虚拟线程连续调两次定时 `wait`（首次靠 `notify()`、二次靠超时）时，两条载体交错踩态：

```text
跨载体踩态时序（JDK 24–26 修复前）：
  t1 [carrier1]: VT-1 第 1 次 timed wait(t1) 进 afterYield()，锁内置 TIMED_WAIT 后出锁被抢占
  t2 [notifier]: notify() 写 notified = true，推进 VT-1 至 BLOCKED -> UNBLOCKED
  t3 [carrier2]: VT-1 挂 carrier2 返回后立刻发起第 2 次 timed wait(t2)，抢先置新 TIMED_WAIT
  t4 [carrier1]: 滞后的 carrier1 恢复执行第 1 次锁外分支，读到残留 notified == true，
                 CAS(TIMED_WAIT, BLOCKED) 把第 2 次的新 TIMED_WAIT 误踩成 BLOCKED
  t5 [timer   ]: 第 2 次超时回调 waitTimeoutExpired() CAS(TIMED_WAIT, UNBLOCKED) 失败 -> 永久 BLOCKED
```

- **源码修复与验证**：PR `#29255`（核对本地 OpenJDK 27 `VirtualThread.java:634–645`）将 `blocked = notified && compareAndSetState(TIMED_WAIT, BLOCKED);` 移入 `synchronized (timedWaitLock())` 内，并新增 `NotifiedThenTimedOutWait.java` 压测稳定复现。升级 JDK 24–26 生产节点需核验含该补丁或直上 OpenJDK 27。

### 5.3 【公开事故】FasterXML Jackson（`jackson-core` `#919` / `#1266`，2023–2024）：`ThreadLocal<SoftReference<BufferRecycler>>` 在短命虚拟线程下引发分配风暴与默认池三轮回摆

- **背景与现象**：`jackson-core` 长期以 `ThreadLocal<SoftReference<BufferRecycler>>` 私有复用编解码缓冲。2023 年 2 月，Quarkus 团队提交 `jackson-core#919`[[26]](https://github.com/FasterXML/jackson-core/issues/919)，火焰图揭示大量 CPU 消耗在短命虚拟线程反复初始化 `ThreadLocalMap` 与分配缓冲数组上。
- **源码级根因链与三轮回摆**：短命虚拟线程用完即毁，私有池复用率恒为 0；长连接则转为堆膨胀。Netty 亦因虚拟线程无法继承 `FastThreadLocalThread` 回退标准表，经 PR `#14332` 与 PR `#15222`（`FastThreadLocalThread.runWithFastThreadLocal()`）解耦[[28]](https://github.com/netty/netty/pull/15222)。Jackson 默认池历经三轮演进：2.16（`#1089`）开放可插拔 `RecyclerPool`；2.17.0（`#1117`）切默认至 `newLockFreePool()`；2.17.1（`#1256`）因无锁池退化回滚至 `threadLocalPool()`；2.18.0（`#1266`）最终定型为 `JsonRecyclerPools.newConcurrentDequePool()`[[27]](https://github.com/FasterXML/jackson-core/issues/1266)。启用虚拟线程时，升 Jackson >= 2.18 与审计三方 `ThreadLocal` 缓存与升级 JDK 同等重要。

### 5.4 【示意】20 万并发 SSE/RPC 网关的载体饥饿、内存膨胀与治理演练

以下为按机制构造的示意场景，数字为算例（全部由 `calc/12.py` `synthetic_gateway_scenario()` 复算）。设 16 vCPU、32 GiB 堆网关维持 200,000 条 SSE 长连接虚拟线程并承接 20,000 req/s 短命 RPC：

- **治理前三重病灶**：
  1. `ThreadLocal` 膨胀与垃圾风暴：每线程 4 槽 `ThreadLocal`（18,920 B）叠控制图与 128 字栈块（1,344 B）共 20,264 B；200,000 空闲连接占 3.77 GiB 老年代，20,000 req/s 短任务另产 360.87 MiB/s 无效分配。
  2. 15 ms 同步 JNI 加密致载体塌陷：原生帧触 `freeze_pinned_native`，16 载体全钉死，吞吐锁死在 $`16 / 0.015 = 1,066.67`$ req/s（降 94.67%），JFR 密集报 `Native or VM frame on stack`。
  3. 撤掉原 200 线程上限后，流量尖峰直穿下游 DB 连接池。
- **OpenJDK 27 治理收益**：
  1. 升 Jackson >= 2.18、只读上下文改 `ScopedValue` 并配 `-Djdk.preserveScopedValueCache=false`：200,000 空闲连接堆驻留从 3.77 GiB 降至 256.35 MiB（0.25 GiB，降 93.37%），消除 360.87 MiB/s 分配风暴。
  2. 15 ms JNI 改纯 Java Intrinsic 或卸载至独立 64 线程平台池，DB 入口加 `Semaphore(64)`：JFR `VirtualThreadPinned` 归零，16 载体理论吞吐恢复至 80,000.00 req/s（目标 4 倍余量）。

---

## 第 6 章 · Runbook：OpenJDK 27 虚拟线程上线与生产排障 12 项核验清单

上线或排障虚拟线程服务时，按以下 12 条量化检查项建立观测与防线：

- [ ] **1. 核验 JDK 版本与 JEP 491 / `JDK-8373120` 补丁**：`java -version` 确认 OpenJDK 27（`jdk-27.0.1.1-ga`）或含 JEP 491 与 `JDK-8373120` 的 JDK 25u/26u；仍留 JDK 21–23 须排查 `synchronized` 内 I/O 与嵌套锁。
- [ ] **2. 开启 JFR `VirtualThreadPinned` 持续告警**：启动加 `-XX:StartFlightRecording=settings=default,dumponexit=true` 或执行 `jcmd <pid> JFR.view VirtualThreadPinned`；单次 > 20 ms 或每分钟 > 10 次即告警，依 `pinnedReason` 定位原生帧或 `<clinit>`。
- [ ] **3. 删除失效的 `-Djdk.tracePinnedThreads`**：清理部署模板中已被 JDK 24 移除的 `-Djdk.tracePinnedThreads=full|short`（无输出易致零 Pinning 假象），统一改走 JFR。
- [ ] **4. 用结构化 JSON 转储排查挂死**：执行 `jcmd <pid> Thread.dump_to_file -format=json /tmp/vt-dump.json`（`Thread.print` 不含未挂载虚拟线程），核对滞留 `BLOCKED`/`WAITING` 数量与锁主 `tid`。
- [ ] **5. 核查载体池并行度与 `Blocker` 补偿水位**：核对容器 cgroup CPU 配额与 `availableProcessors()` 及 `jdk.virtualThreadScheduler.*` 参数；`ForkJoinPool-1-worker-*` 持续 > `2 * parallelism` 时排查文件 I/O 或 DNS 阻塞。
- [ ] **6. 禁开 `-XX:+PreserveFramePointer`**：执行 `jcmd <pid> VM.flags | grep PreserveFramePointer` 确认 `false`；开启会令 `can_thaw_fast()` 恒假、解冻慢约 5 倍，火焰图改用 `async-profiler` 或 JFR。
- [ ] **7. 巡检 `ThreadLocal` 驻留并升级依赖**：执行 `jcmd <pid> GC.class_histogram | grep -E "ThreadLocal|StackChunk|VirtualThread"`；若 `ThreadLocalMap$Entry` 超 `StackChunk` 2 倍，核查 Jackson（>= 2.18）、Netty（PR `#15222`）及业务池化缓存。
- [ ] **8. 百万长连接迁 `ScopedValue` 并调优缓存**：只读上下文迁至 JEP 506 `ScopedValue`；单机挂起 > 20 万且多闲置时压测 `-Djdk.preserveScopedValueCache=false`（缓存 137.33 MiB → 0 MiB）或 `-Djava.lang.ScopedValue.cacheSize=4`（45.78 MiB）。
- [ ] **9. 审计 `<clinit>` 静态块隐藏阻塞**：排查含网络、DB、文件或 `Future.get()` 的 `static { ... }`；因 `<clinit>` 本体持 `NoPreemptMark` 必钉载体，改为启动期主线程预热或显式懒加载。
- [ ] **10. 剥离阻塞 JNI / FFM 至有界平台池**：凡耗时 > 1 ms 的同步 JNI/FFM 调用路由至独立有界平台线程池，防止 16 核服务因 15–20 ms 本地阻塞出现百倍吞吐断崖。
- [ ] **11. 禁池化虚拟线程并配 `Semaphore` 舱壁**：禁止向 `ThreadPoolExecutor` 传入虚拟线程工厂；统一用 `newVirtualThreadPerTaskExecutor()`（或 `StructuredTaskScope`），DB/RPC 入口加有界 `Semaphore`。
- [ ] **12. 校核 G1 Region 防范 `Humongous stack chunk`**：执行 `jcmd <pid> VM.info | grep "Heap Region Size"`；1 MiB Region 单块上限仅 496.43 KiB，深递归报 `StackOverflowError` 时调至 `-XX:G1HeapRegionSize=4m`（1,985.88 KiB）。

---

## 延伸阅读

- **本书相邻篇**：
  - [JVM-10｜内存模型、锁与虚拟线程｜synchronized 演进：从偏向锁退役到 LockStack 轻量锁与 ObjectMonitor](./10-synchronized-lockstack-objectmonitor.md)（8 槽 `LockStack`、`ObjectMonitorTable` 外置表与三缓存行 `ObjectMonitor` 布局）
  - [JVM-11｜内存模型、锁与虚拟线程｜AQS 队列同步器、Condition、StampedLock 与 ForkJoinPool 工作窃取](./11-aqs-reentrantlock-forkjoinpool.md)（载体池 `ForkJoinPool` 奇偶队列、64 位 `ctl` 与 `ManagedBlocker` 补偿底座）
  - [JVM-13｜内存布局、Safepoint 与垃圾回收｜TLAB 指针碰撞、TTSP 停顿根因与线程局部 Handshake](./13-tlab-allocation-safepoint-handshake.md)（年轻代 `StackChunk` TLAB 分配与线程局部 Handshake）
- **兄弟书跨运行时对照**：
  - [Go 源码长卷](https://zyaochen.github.io/go-source-scroll/)（Go 1.26.1 GMP 调度器、连续可增长 Goroutine 栈与信号异步抢占）
  - [Rust 源码长卷](https://zyaochen.github.io/rust-source-scroll/)（Rust 1.91.1 无栈状态机 `async`/`Future`/`Pin` 与 Java 有栈 `Continuation` 架构对照）
  - [Erlang 源码长卷](https://zyaochen.github.io/erlang-source-scroll/)（BEAM 4,000 归约强抢占轻量进程与每进程独立堆隔离）
  - [SRE-Runtime](https://zyaochen.github.io/sre-runtime/)（多语言用户态协程容量规划与尾延迟排障手册）

---

## 参考文献

[1] OpenJDK. VirtualThread.java — jdk-27.0.1.1-ga (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/lang/VirtualThread.java](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/lang/VirtualThread.java)

[2] OpenJDK. Continuation.java — jdk-27.0.1.1-ga (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/jdk/internal/vm/Continuation.java](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/jdk/internal/vm/Continuation.java)

[3] OpenJDK. StackChunk.java — jdk-27.0.1.1-ga (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/jdk/internal/vm/StackChunk.java](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/jdk/internal/vm/StackChunk.java)

[4] OpenJDK. ScopedValue.java — jdk-27.0.1.1-ga (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/lang/ScopedValue.java](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/lang/ScopedValue.java)

[5] OpenJDK. ThreadLocal.java — jdk-27.0.1.1-ga (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/lang/ThreadLocal.java](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/lang/ThreadLocal.java)

[6] OpenJDK. CarrierThread.java — jdk-27.0.1.1-ga (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/jdk/internal/misc/CarrierThread.java](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/jdk/internal/misc/CarrierThread.java)

[7] OpenJDK. continuationFreezeThaw.cpp — jdk-27.0.1.1-ga (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/continuationFreezeThaw.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/continuationFreezeThaw.cpp)

[8] OpenJDK. continuation.cpp — jdk-27.0.1.1-ga (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/continuation.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/continuation.cpp)

[9] OpenJDK. continuationEntry.hpp — jdk-27.0.1.1-ga (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/continuationEntry.hpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/continuationEntry.hpp)

[10] OpenJDK. stackChunkOop.hpp — jdk-27.0.1.1-ga (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/oops/stackChunkOop.hpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/oops/stackChunkOop.hpp)

[11] OpenJDK. objectMonitor.cpp — jdk-27.0.1.1-ga (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/objectMonitor.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/objectMonitor.cpp)

[12] OpenJDK. instanceKlass.cpp — jdk-27.0.1.1-ga (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/oops/instanceKlass.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/oops/instanceKlass.cpp)

[13] OpenJDK. javaThread.cpp — jdk-27.0.1.1-ga (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/javaThread.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/javaThread.cpp)

[14] OpenJDK. metadata.xml (JFR VirtualThreadPinned) — jdk-27.0.1.1-ga (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/jfr/metadata/metadata.xml](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/jfr/metadata/metadata.xml)

[15] OpenJDK. g1CollectedHeap.cpp — jdk-27.0.1.1-ga (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/g1/g1CollectedHeap.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/g1/g1CollectedHeap.cpp)

[16] Ron Pressler, Alan Bateman. JEP 425: Virtual Threads (Preview) (2022) [https://openjdk.org/jeps/425](https://openjdk.org/jeps/425)

[17] Ron Pressler, Alan Bateman. JEP 444: Virtual Threads (2023) [https://openjdk.org/jeps/444](https://openjdk.org/jeps/444)

[18] Ron Pressler, Alan Bateman. JEP 491: Synchronize Virtual Threads without Pinning (2025) [https://openjdk.org/jeps/491](https://openjdk.org/jeps/491)

[19] Andrew Haley. JEP 506: Scoped Values (2025) [https://openjdk.org/jeps/506](https://openjdk.org/jeps/506)

[20] Alan Bateman. JEP 525: Structured Concurrency (Sixth Preview) (2026) [https://openjdk.org/jeps/525](https://openjdk.org/jeps/525)

[21] Patricio Chilano Mateo. OpenJDK PR #21565 — 8338383: Implement JEP 491: Synchronize Virtual Threads without Pinning (2024) [https://github.com/openjdk/jdk/pull/21565](https://github.com/openjdk/jdk/pull/21565)

[22] Patricio Chilano Mateo. OpenJDK PR #27802 — 8369238: Allow virtual thread preemption on some common class initialization paths (2025) [https://github.com/openjdk/jdk/pull/27802](https://github.com/openjdk/jdk/pull/27802)

[23] Patricio Chilano Mateo, Alan Bateman. OpenJDK PR #29255 — 8373120: Virtual thread stuck in BLOCKED state (2026) [https://github.com/openjdk/jdk/pull/29255](https://github.com/openjdk/jdk/pull/29255)

[24] HikariCP Contributors. GitHub Issue #2293: Prevent virtual Threads deadlock on HikariPool initialisation (2025) [https://github.com/brettwooldridge/HikariCP/issues/2293](https://github.com/brettwooldridge/HikariCP/issues/2293)

[25] MySQL Connector/J Contributors. GitHub PR #91: Replace connectionMutex and synchronized blocks with a ReentrantLock (2022–2024) [https://github.com/mysql/mysql-connector-j/pull/91](https://github.com/mysql/mysql-connector-j/pull/91)

[26] Francesco Nigro, FasterXML. jackson-core Issue #919: Be ready for Virtual Thread: avoid ThreadLocal pooling (2023) [https://github.com/FasterXML/jackson-core/issues/919](https://github.com/FasterXML/jackson-core/issues/919)

[27] Tatu Saloranta, FasterXML. jackson-core Issue #1266: Change default recycler pool to newConcurrentDequePool() in 2.18 (2024) [https://github.com/FasterXML/jackson-core/issues/1266](https://github.com/FasterXML/jackson-core/issues/1266)

[28] Jonas Konrad, Netty. GitHub PR #15222: Add API to wrap virtual thread task for FastThreadLocal support (2025) [https://github.com/netty/netty/pull/15222](https://github.com/netty/netty/pull/15222)

[29] Oracle. Java Platform, Standard Edition Core Libraries Developer's Guide (JDK 25): Virtual Threads (2025) [https://docs.oracle.com/en/java/javase/25/core/virtual-threads.html](https://docs.oracle.com/en/java/javase/25/core/virtual-threads.html)

---

上一篇：[JVM-11｜内存模型、锁与虚拟线程｜AQS 队列同步器、Condition、StampedLock 与 ForkJoinPool 工作窃取](./11-aqs-reentrantlock-forkjoinpool.md) · [目录](./README.md) · 下一篇：[JVM-13｜内存布局、Safepoint 与垃圾回收｜TLAB 指针碰撞、TTSP 停顿根因与线程局部 Handshake](./13-tlab-allocation-safepoint-handshake.md)
