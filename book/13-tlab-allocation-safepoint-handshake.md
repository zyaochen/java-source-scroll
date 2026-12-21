# JVM-13｜内存布局、Safepoint 与垃圾回收｜TLAB 指针碰撞、TTSP 停顿根因与线程局部 Handshake

> **一句话**：OpenJDK 27 将高并发对象分配与运行时协调收口为「TLAB 五指针无锁碰撞 + 16× 弹性补货 + 每线程双字段轮询（安全点与栈水印单指令合一） + 四类线程局部 Handshake」，在 64 核负载下把共享 Eden 全局 CAS 频次压缩 20,971.5 倍，并将单线程诊断操作的总停顿线程时较全局 Safepoint 削减 736 倍。
>
> 🎯 **这篇文档解决什么问题**：将 HotSpot 的对象分配快慢路径与安全点协同拆回 OpenJDK 27（`jdk-27.0.1.1-ga`）一手源码与汇编指令流，回答五个线上与架构核心问题：TLAB 五指针布局如何同时承担 5 指令无锁碰撞、JEP 331 低开销采样与可解析堆填充，且在默认 8 B 紧凑对象头下将尾留空间降至 0 B；`TLABRefillWasteFraction=64` 慢路径棘轮与 PR #30622 的 16× 补货助推如何平衡碎片与竞争；每线程 `_polling_page` 与 `_polling_word` 如何消除运行期 `mprotect` 与跨核 TLB Shootdown，并以单条无符号比较合一 JEP 312 安全点与 JEP 376 栈水印；TTSP（Time-To-Safepoint）四大长尾真凶（`int` 计数循环、`hsperfdata`/`mmap` 脏页写回、JNI Critical `GCLocker` 与 OS 抢占/离场延迟）如何形成与定位；以及四类 `Handshake::execute` 如何用单点局部回调替代全员 STW。
>
> 使用方式：全文按结构、时序、成本、演进四维展开，所有结构体字段、默认 JVM Flag 与算例均核对 OpenJDK 27（`jdk-27.0.1.1-ga`）源码并配纯标准库复算脚本 `calc/13.py`；文中公开资料核对于 2026 年 12 月。

## 导读 · 先给结论

- **结论 1（TLAB 5 指令碰撞把全局堆锁频次压缩逾两万倍）**：x86-64 上 `BarrierSetAssembler::tlab_allocate()` 仅需 5 条指令完成指针碰撞分配，零锁零原子操作[[14]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/cpu/x86/gc/shared/barrierSetAssembler_x86.cpp)。64 核 128 线程、2.4 GiB/s（4,027 万次/秒）负载下，TLAB 将共享 Eden 的全局 CAS 压低至 1,920 次/秒（降幅 20,971.5 倍），而关闭 TLAB 后跨核争用仅能满足 16.56%–31.04% 需求；OpenJDK 27 默认 8 B 紧凑对象头更令 `CollectedHeap::_lab_alignment_reserve` 缩至 0 B[[20]](https://shipilev.net/jvm/anatomy-quarks/4-tlab-allocation/)。
- **结论 2（1/64 浪费棘轮叠加 PR #30622 的 16× 助推兼顾短命与突发线程）**：`TLABWasteTargetPercent=1` 锚定每轮 GC 目标补货 50 次，`TLABRefillWasteFraction=64` 将初始废弃阈值定为 1.5625%，每次慢路径绕行按 `TLABWasteIncrement=4` 字（32 B）上调上限防卡死[[4]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/shared/tlab_globals.hpp)。JDK 27 合入的 PR #30622（JDK-8381834）引入全局占比估计与最高 16× 补货助推，在 `MTLinkedListGC` 中使 Parallel GC 次数由 636 次降至 22 次、G1 堆由 7,960 MiB 缩至 180 MiB[[27]](https://github.com/openjdk/jdk/pull/30622)。
- **结论 3（8 KiB 双静态页与单条无符号比较合一安全点与栈水印）**：`SafepointMechanism` 启动期一次性映射 4 KiB `bad_page`（`PROT_NONE`）与 4 KiB `good_page`（`PROT_READ`），运行期零 `mprotect` 调用[[9]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/safepointMechanism.cpp)。方法返回处以 `cmpptr rsp, [r15+offset]; ja slow_path` 一条比较覆盖 Disarmed（`~1`）、Stack Watermark（偶数栈址）与 Armed（`1`）三态，合一 JEP 312 与 JEP 376[[15]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/cpu/x86/macroAssembler_x86.cpp)[[18]](https://openjdk.org/jeps/376)。
- **结论 4（TTSP 长尾由四大拖尾真凶决定，离场耗时可占近半停顿）**：G1、分代 ZGC 与 Shenandoah 默认启用 `LoopStripMiningIter=1000`，可将 1 亿次 `int` 循环的最坏 TTSP 由 150.0 ms 压至 1.5 μs（降幅 100,000 倍）且仅增 0.0333% 吞吐开销，而 Parallel/Serial 仍默认关闭该项并保留 `GCLocker`[[11]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/opto/loopnode.cpp)。`/tmp/hsperfdata` 脏页写回曾引发 765 ms 停顿（`real=0.77s` 为 `user+sys` 的 2.08 倍）[[24]](https://www.evanjones.ca/jvm-mmap-pause.html)；PR #23756 新增的 `Leaving safepoint` 字段揭示 `VMThread` 离场抢占可占总停顿 44.79%[[28]](https://github.com/openjdk/jdk/pull/23756)。
- **结论 5（线程局部 Handshake 用单点协作替代全员冻结）**：OpenJDK 27 提供全员、直连、虚拟线程与异步四类 `Handshake::execute` 入口，发起方可绕开 `VMThread` 直接向目标 `FilterQueue` 入队并在目标处于安全态时持锁代跑[[10]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/handshake.cpp)。128 线程服务执行单线程栈遍历时，Direct Handshake 将总停顿线程时由 147.2 thread-ms 缩至 0.20 thread-ms（降幅 736 倍），其余 126 条线程零停顿。

全文沿结构、时序、成本与演进四维展开：拆解 TLAB/PLAB 与每线程 16 B 轮询结构，追踪分配快慢路径、四阶段 Safepoint 屏障与线程状态机，量化四大收集器上限与同步开销，复盘三起公开事故、网关算例与 12 项排查清单。

![分配与停顿主线从全局锁走向线程局部协作](assets/13-tlab-allocation-safepoint-handshake/fig-01.svg)

| 章节 | 回答的线上问题 | 核心机制 | 首选工具 |
|---|---|---|---|
| 第 1 章 | TLAB/PLAB 与每线程轮询元数据如何排布，紧凑头为何消除 16 B 尾留 | `ThreadLocalAllocBuffer` 五指针、`PLAB` 填充、`ThreadData`、8 KiB 双静态页 | `-Xlog:gc+tlab=trace` / `jcmd VM.flags` |
| 第 2 章 | 对象分配何时补货或走慢路径，安全点四阶段与线程四态如何配合代执行 | `MemAllocator`、`SafepointSynchronize`、`LinuxWaitBarrier`、`HandshakeState` | `-Xlog:safepoint=info` / `-Xlog:handshake=info` |
| 第 3 章 | TLAB 吞吐边界是多少，四大收集器上限、循环剥离与临界区策略有何差异 | 5 指令碰撞、`LoopStripMiningIter=1000`、`HandshakeSpinYield`、`UseSystemMemoryBarrier` | `async-profiler` / `perf stat` |
| 第 4 章 | JVM 如何演进至四类 Handshake，还剩哪些无法退场的全局停顿边界 | JEP 312/331/376/423、`MountUnmountDisabler`、`GuaranteedSafepointInterval=0` | JFR `SafepointBegin` / `ObjectAllocationInNewTLAB` |
| 第 5 章 | `hsperfdata` I/O 停顿、`GCLocker` 假 OOM、短命线程 TLAB 膨胀如何复现 | `PerfDisableSharedMem`、Region Pinning、PR #30622 16× Boost、四凶木桶效应 | `-Xlog:safepoint+stats` / `async-profiler --ttsp` |
| 第 6 章 | 排查 TTSP 尖刺、TLAB 浪费过高或升级 JDK 27 时如何完成 12 项核验 | 离场耗时拆分、`/tmp` 挂载检查、`SafepointTimeout`、CFS `nr_throttled` | `jcmd` / `java -Xlog` / `async-profiler` |

---

## 第 1 章 · 结构：TLAB/PLAB 内存剖面与每线程双轮询元数据

高并发 Java 服务最底层的两项运行时动作分别是「向堆划拨对象内存」与「让业务线程在一致点暂停配合虚拟机」。前者若每次争抢共享堆顶，多核吞吐会被缓存行乒乓锁死；后者若每次修改全局页表权限，跨核 TLB 刷新与全员空等会推高 P99 延迟。OpenJDK 27 对两者给出了同构解法：将热路径元数据全部下沉为 `JavaThread` 私有字段。

### 1.1 `ThreadLocalAllocBuffer` 五指针布局与紧凑头零尾留

每条 64 位 `JavaThread` 内嵌一个 `ThreadLocalAllocBuffer`（`src/hotspot/share/gc/shared/threadLocalAllocBuffer.hpp`）[[1]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/shared/threadLocalAllocBuffer.hpp)，代表从 Eden（或 ZGC Small ZPage、Shenandoah Active Region）批购给单条线程的连续独占块：

```cpp
// src/hotspot/share/gc/shared/threadLocalAllocBuffer.hpp:45-84 (OpenJDK 27)
class ThreadLocalAllocBuffer: public CHeapObj<mtThread> {
private:
  HeapWord* _start;                    // TLAB 起始地址
  HeapWord* _top;                      // 下一次指针碰撞分配位
  HeapWord* _pf_top;                   // 硬件预取（Prefetch）水位前沿
  HeapWord* _end;                      // 快路径上限（可被 JEP 331 压低为采样点）
  HeapWord* _allocation_end;           // 真实可分配上限（扣除 alignment_reserve）

  size_t    _desired_size;             // 期望容量（HeapWords，含尾留）
  size_t    _refill_waste_limit;       // 废弃门槛：free() > 该值时保留 TLAB 走慢路径
  uint64_t  _allocated_before_last_gc; // 上次 GC 前累计分配字节数

  static size_t   _max_size;           // 收集器决定的单 TLAB 物理上限
  static unsigned _target_num_refills; // 两次 GC 间的目标补货次数（默认 50）

  unsigned  _num_refills;              // 本轮 GC 周期内已发生的补货次数
  unsigned  _refill_waste;             // 提前补货废弃产生的内部碎片（HeapWords）
  unsigned  _gc_waste;                 // GC 强制退役产生的剩余空间（HeapWords）
  unsigned  _num_slow_allocations;     // 绕开当前 TLAB 的慢路径次数
  size_t    _allocated_size;           // 本周期申请到的 TLAB 总字数
  AdaptiveWeightedAverage _allocation_fraction; // 本线程占 Eden 分配比例均值
};
```

五指针设计把三项职责彼此隔离，避免污染热路径汇编：

- **`_top` 与 `_end` 构成快路径唯二热点**：JIT 生成的分配快路径仅读 `JavaThread` 偏移处的 `_top` 与 `_end`，满足 `_top + size <= _end` 即写回 `_top`。独立设置 `_pf_top` 供预取指令推进，不破坏 `_top <= _end` 不变量。
- **`_end` 与 `_allocation_end` 分离承载 JEP 331 零侵入采样**：开启 JVMTI `SampledObjectAlloc`（JEP 331，默认 512 KiB 采样间隔）时[[17]](https://openjdk.org/jeps/331)，HotSpot 无需在快路径插入采样计数器，直接调用 `set_sampling_point()` 将 `_end` 压低至 `_top + words_until_sample`[[3]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/shared/threadLocalAllocBuffer.cpp)。越过 `_end` 后自动转入慢路径，由 `MemAllocator` 复位 `_end = _allocation_end`、采样调用栈并重设下一水位[[6]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/shared/memAllocator.cpp)。关闭采样时 `_end == _allocation_end`，热路径零额外分支。
- **`hard_end()` 与紧凑头零尾留**：GC 或堆转储线性扫描堆空间时，退役 TLAB 的剩余尾部需调用 `insert_filler()` 填入合法伪造对象（小块用 `java.lang.Object`，大块用 `int[]`）以维持堆可解析性[[21]](https://shipilev.net/jvm/anatomy-quarks/5-tlabs-and-heap-parsability/)。传统 64 位 12/16 B 对象头下，最小对象占 16 B（2 个 `HeapWord`），大于 `ObjectAlignmentInBytes=8`（1 字）；为防止尾部剩出 8 B 无法安放最小对象，`CollectedHeap` 需在尾部预留 16 B 的 `_lab_alignment_reserve`（`MinTLABSize=2048` B 时最小 TLAB 实占 2,064 B）。而在 OpenJDK 27 默认开启 8 B Compact Object Headers 后，`CollectedHeap::min_dummy_object_size()` 返回 `oopDesc::header_size() = 1` 字，与 `MinObjAlignment`（1 字）相等，`collectedHeap.cpp` 直接将 `_lab_alignment_reserve` 置为 0 B，最小 TLAB 精准回到 2,048 B，任意 8 B 尾残片均可原地写入一个 8 B 占位对象。

![TLAB 五指针把采样陷阱与可解析尾留彻底解耦](assets/13-tlab-allocation-safepoint-handshake/fig-02.svg)

### 1.2 `PLAB` 晋升缓冲区与 GC 竞态回滚

业务线程借 TLAB 无锁分配，GC 工作线程在并行疏散或晋升对象至 Survivor/Old 区时面临同源竞争，HotSpot 为其提供对偶结构 `PLAB`（Promotion Local Allocation Buffer，`src/hotspot/share/gc/shared/plab.hpp` / `plab.cpp`）[[5]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/shared/plab.cpp)：

```cpp
// src/hotspot/share/gc/shared/plab.hpp:37-50 (OpenJDK 27)
class PLAB: public CHeapObj<mtGC> {
protected:
  char      head[32];          // 前置 32 B 防伪共享填充
  size_t    _word_sz;          // 容量（HeapWords）
  HeapWord* _bottom;           // 起址
  HeapWord* _top;              // 当前碰撞分配指针
  HeapWord* _end;              // 可分配上限（扣除 lab_alignment_reserve）
  HeapWord* _hard_end;         // 物理尾址（_bottom + _word_sz）
  size_t    _allocated;        // 累计申请字数
  size_t    _wasted;           // 退役内部碎片字数
  size_t    _undo_wasted;      // 转发 CAS 败北且无法回退产生的撤销浪费
  char      tail[32];          // 后置 32 B 防伪共享填充
};
```

按 64 位对齐核算，`PLAB` 结构体占 `32 + 8 × 8 + 32 = 128` B，正好占据两个 64 B 缓存行，隔离并行 GC 工作线程间的伪共享。`tlab_globals.hpp` 默认将 `YoungPLABSize` 设为 4,096 字（32 KiB）、`OldPLABSize` 设为 1,024 字（8 KiB），运行期由 `PLABStats` 动态调整。并行疏散阶段若两条 GC 线程同时复制同一存活对象，对象头转发指针 CAS 败北的一方调用 `PLAB::undo_allocation()`：对象仍处当前 PLAB 顶部时直接执行 `_top = obj` 零开销回退；若期间已切换 PLAB，则原地填 Dummy 对象并记入 `_undo_wasted`（不计入放大依据，避免高并发复制竞争误触发 PLAB 膨胀）。

### 1.3 每线程双字段轮询与 8 KiB 双静态页

JDK 8 时代全进程共享一张 4 KiB 全局轮询页，每次进入与离开安全点均调用 `mprotect()` 切换 `PROT_NONE`/`PROT_READ`，在多路服务器上触发跨核 IPI 与 TLB Shootdown，且无法单点拦停个别线程。JEP 312（JDK 10）将其改造为每线程局部轮询[[16]](https://openjdk.org/jeps/312)，JEP 376（JDK 16）再把并发栈水印合入同一轮询字[[18]](https://openjdk.org/jeps/376)。

OpenJDK 27 在 `SafepointMechanism::default_initialize()`（`src/hotspot/share/runtime/safepointMechanism.cpp`）启动期一次性提交两张连续 4 KiB 页（共 8 KiB，NMT 记入 `mtSafepoint`）：
- **`bad_page`（0..4095 B）**：永久设为 `os::MEM_PROT_NONE`，读取即发 `SIGSEGV`，由信号处理器识别 `is_poll_address()` 并转交 `SafepointSynchronize::handle_polling_page_exception()`。
- **`good_page`（4096..8191 B）**：永久设为 `os::MEM_PROT_READ`，热驻 L1 缓存单周期通过，运行期永不调用 `mprotect`。

每条 `JavaThread` 仅内嵌 16 B 的 `SafepointMechanism::ThreadData`（`_polling_word` 与 `_polling_page`），对应两套汇编轮询路径：

1. **循环回边轮询（`_polling_page`）**：C2 在外层循环回边发射 `safePoint_poll_tls`（`src/hotspot/cpu/x86/x86.ad`）——读 `_polling_page` 到 `$poll` 后执行 `testl rax, [$poll]`。未武装时无条件跳转分支、零分支预测器污染；武装某条线程仅将其 `_polling_page` 改为 `bad_page`，其余线程零干扰[[23]](https://shipilev.net/jvm/anatomy-quarks/22-safepoint-polls/)。
2. **方法返回轮询（`_polling_word`）**：x86-64 的 `MacroAssembler::safepoint_poll()`（`src/hotspot/cpu/x86/macroAssembler_x86.cpp`）与 AArch64 仅发射一条无符号比较与条件跳转：

```text
# x86-64 方法返回点安全点与栈水印合一轮询（macroAssembler_x86.cpp:2500-2510）
cmpptr  rsp, [r15_thread + JavaThread::polling_word_offset()]
ja      slow_path          ; 无符号大于（Above）则跳入慢路径

# AArch64 等价序列（macroAssembler_aarch64.cpp:508-518）
ldr     rscratch1, [rthread, #polling_word_offset]
cmp     sp, rscratch1
b.hi    slow_path          ; 无符号高于（HI）则跳入慢路径
```

`_polling_word` 利用用户态栈指针 `rsp`（高向低增长、偶数对齐）的值域，将三态编码进同一 64 位整数：
- **Disarmed（常态）**：`_poll_word_disarmed_value = ~1`（`0xFFFFFFFFFFFFFFFE`），任何合法 `rsp` 均小于该值，`rsp > ~1` 恒为假。
- **Stack Watermark（并发 GC 栈水印）**：偶地址 `watermark_sp`（bit 0 为 0）。函数返回退栈越过未扫描调用者帧时 `rsp > watermark_sp` 成立，自动触发 `StackWatermarkSet::after_unwind()` 惰性扫描该帧。
- **Armed（安全点或握手）**：`_poll_word_armed_value = 1`（`poll_bit = 1`）。任何非零 `rsp` 均大于 1，`rsp > 1` 恒为真，随即跳入慢路径由 `local_poll_armed()`（`get_polling_word() & 1`）确认武装。

![每线程双轮询字段把安全点与栈水印并入单条比较](assets/13-tlab-allocation-safepoint-handshake/fig-03.svg)

---

## 第 2 章 · 时序：分配快慢路径、四阶段全局 Safepoint 与线程状态机

沿时间轴追踪控制流，可以看到三条紧密咬合的协议链：对象分配的快慢路径分流、全局 Safepoint 的四阶段同步屏障，以及线程四态下的握手互斥代执行。

### 2.1 `MemAllocator` 分配快慢路径、1/64 浪费棘轮与 16× 弹性助推

x86-64 上 `BarrierSetAssembler::tlab_allocate()`（`src/hotspot/cpu/x86/gc/shared/barrierSetAssembler_x86.cpp`）仅发射 5 条无锁指令，读写热驻当前核 L1 缓存，耗时约 2.5 ns：

```text
# x86-64 TLAB 内联指针碰撞快路径（r15_thread 指向当前 JavaThread）
movptr  obj, [r15_thread + tlab_top_offset]       ; 1. 读当前 _top 作为对象首址
lea     end, [obj + size_in_bytes]                ; 2. 计算碰撞后的新顶址
cmpptr  end, [r15_thread + tlab_end_offset]       ; 3. 与 _end（含采样水位）比较
ja      slow_case                                 ; 4. 越界则转入运行时慢路径
movptr  [r15_thread + tlab_top_offset], end       ; 5. 写回新 _top，分配完毕
```

对象清零后，`MemAllocator::finish()` 通过 `release_set_mark`（紧凑头）或 `release_set_klass`（非紧凑头）发布对象头，保证并发 GC 见到非空 `klass` 前，字段清零与数组长度已全局可见。

越过 `_end` 进入 `MemAllocator::mem_allocate_inside_tlab_slow()` 后，运行时按四步分流：

1. **识别 JEP 331 采样「假满」**：若开启 JVMTI 采样，先调用 `tlab.set_back_allocation_end()` 复位 `_end = _allocation_end` 并重试 `tlab.allocate()`；命中则免补货，析构期上报样本并重设下一水位。
2. **比对 `refill_waste_limit` 决定保留或废弃**：初始阈值为 `desired_size() / TLABRefillWasteFraction`（默认 1/64 = 1.5625%）。
   - **当 `free() > refill_waste_limit()`**：残余空间偏大，丢弃会放大内部碎片。HotSpot 保留当前 TLAB，调用 `record_slow_allocation()` 后走 `mem_allocate_outside_tlab()` 去共享堆直接分配。同时为防线程重复申请同尺寸对象长期滞留慢路径，每次慢路径将 `_refill_waste_limit` 上调 `TLABWasteIncrement`（默认 4 字 = 32 B）[[2]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/shared/threadLocalAllocBuffer.inline.hpp)，构成「慢路径棘轮」直至追平 `free()` 促成换新。
   - **当 `free() <= refill_waste_limit()`**：记入 `_refill_waste`，调用 `_thread->retire_tlab()` 写入 Filler 占位对象，随后调用 `tlab.compute_size()` 计算新 TLAB 容量。
3. **计算新容量与 PR #30622 的 16× 弹性助推**：OpenJDK 27 合入 PR #30622（JDK-8381834）后，`compute_size()` 不再静态沿用上一周期的 `_desired_size`。若单线程本周期补货数超过 `_target_num_refills`（默认 50），每超额 8 次即左移翻倍，至多左移 4 次（16×）并受 `max_size()` 封顶：

$$
\text{scaled\_desired} = \min\Bigl(\text{desired\_size} \ll \min\bigl(\lfloor\frac{\text{num\_refills} - 50}{8}\rfloor,\, 4\bigr),\; \text{max\_size}\Bigr)
$$

4. **批购新块与兜底分配**：调用 `Universe::heap()->allocate_new_tlab()`（全流程唯一涉及共享 Eden CAS 或 Region 锁的动作）；成功后复位 `_refill_waste_limit` 为 1/64，失败则回退 `mem_allocate_outside_tlab()` 触发 Young GC 乃至抛出 `OutOfMemoryError`。

![对象分配按残余空间与浪费阈值分流快慢路径](assets/13-tlab-allocation-safepoint-handshake/fig-04.svg)

每次 GC 退役全部活跃 TLAB 后，`ThreadLocalAllocBuffer::resize()` 按 $`\text{new\_size} = \lfloor (\text{alloc\_fraction} \times \text{tlab\_capacity}) / \text{target\_num\_refills} \rfloor`$ 校准下一周期尺寸[[3]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/shared/threadLocalAllocBuffer.cpp)。因为默认假设 GC 瞬间每条线程的活跃 TLAB 平均用掉一半，`_target_num_refills = 100 / (2 * TLABWasteTargetPercent) = 50`，恰好将稳态 GC 尾部浪费锚定在 Eden 的 1%。

### 2.2 全局 Safepoint 四阶段时序与 `LinuxWaitBarrier` 单 futex 唤醒

需要全局一致性停顿（如 STW GC、堆转储、`RedefineClasses`）时，`VMThread` 通过 `SafepointSynchronize::begin()` 至 `end()`（`src/hotspot/share/runtime/safepoint.cpp`）驱动四阶段屏障[[8]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/safepoint.cpp)：

1. **武装与锁拓扑（`arm_safepoint`）**：暂停并发 GC 线程并获取 `Threads_lock` 阻止线程增删；以奇数 `_safepoint_counter + 1` 武装 `_wait_barrier`，将 `_state` 置为 `_synchronizing`，遍历全部活跃 `JavaThread` 调用 `arm_local_poll(cur)`，最后发射全局屏障（`SystemMemoryBarrier::emit()` 或 `OrderAccess::fence()`）。
2. **追赶收敛（`Reaching safepoint` / TTSP）**：`synchronize_threads()` 构建仍在运行的 `tss_head` 侵入式链表，首轮即剔除已处 `_thread_blocked` 或合法 `_thread_in_native` 的线程（顺手清理每线程 `OMCache`）；对剩余拖尾线程进入 `back_off()` 循环——前 1 ms 内以 10 μs `naked_short_nanosleep` 细粒度探查，超 1 ms 后退为 1 ms `naked_short_sleep`。命中轮询的业务线程在 `SafepointSynchronize::block()` 中固定 `frame_anchor()->make_walkable()`、写入 `safepoint_id`、切状态为 `_thread_blocked` 并阻塞于 `_wait_barrier->wait()`。
3. **独占执行（`At safepoint` / `VMOp`）**：待 `_waiting_to_block` 归零，`_state` 升为 `_synchronized`，`VMThread` 执行目标 `VM_Operation::doit()`。
4. **离场唤醒（`Leaving safepoint`）**：`VMOp` 结束后记录 `SafepointTracing::leave()`，`disarm_safepoint()` 复位 `_state = _not_synchronized`、将 `_safepoint_counter` 推至下一个偶数、重置线程状态、释放 `Threads_lock`，最终调用 `_wait_barrier->disarm()`。Linux 上 `LinuxWaitBarrier`（`src/hotspot/os/linux/waitBarrier_linux.cpp`）以单一整型 `_futex_barrier` 配合 `FUTEX_WAIT_PRIVATE` 与 `FUTEX_WAKE_PRIVATE(INT_MAX)` 一次性广播唤醒全员，免去逐线程锁唤醒风暴[[12]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/os/linux/waitBarrier_linux.cpp)。

OpenJDK 25/27 合入的 PR #23756（JDK-8350313）将 `-Xlog:safepoint=info` 升级为对称三段输出，直接暴露离场阶段的调度器抢占盲区[[8]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/safepoint.cpp)[[28]](https://github.com/openjdk/jdk/pull/23756)：

```text
# OpenJDK 27 -Xlog:safepoint=info 三段输出（safepoint.cpp:1001-1017，PR #23756 实测样例）
[17.764s][info][safepoint] Safepoint "ShenandoahFinalMarkStartEvac",
  Time since last: 3340792 ns,
  Reaching safepoint: 31250 ns,     <-- 7.87%：TTSP（arm 到全员安全）
  At safepoint: 187958 ns,          <-- 47.34%：纯 VMOp 执行耗时
  Leaving safepoint: 177833 ns,     <-- 44.79%：disarm、释放 Threads_lock 与 futex 唤醒
  Total: 397041 ns,
  Threads: 4 runnable, 42 total
```

宿主机 CPU 过载或容器 CFS 限流导致 `VMThread` 在 `disarm_safepoint()` 中被 OS 抢占时，旧版日志将该耗时混进 `At safepoint` 误导排查 GC 算法；新版日志将其单列为 `Leaving safepoint`，与 `Reaching safepoint` 形成首尾对称观测。

![全局安全点经四阶段屏障同步并记录离场耗时](assets/13-tlab-allocation-safepoint-handshake/fig-05.svg)

### 2.3 `JavaThreadState` 四态流转与握手代执行协议

安全点与握手的核心正确性命题在于：在不锁死业务线程热路径的前提下，如何精确判定一条线程处于安全态还是不安全态。HotSpot 将 `JavaThread` 状态收拢为四态，并由 `SafepointSynchronize::handshake_safe()` 与 `HandshakeState::try_process()` 执行双阶段验证[[8]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/safepoint.cpp)[[10]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/handshake.cpp)：

- **`_thread_in_Java`（不安全）**：正在解释器或 JIT 代码中读写堆与裸 `oop`，外部线程只能武装其轮询字段并等待其自检。
- **`_thread_in_vm`（不安全）**：位于 HotSpot C++ 运行时内，可能正在修改 VM 内部结构，需等待其到达状态转换边界自检。
- **`_thread_in_native`（安全）**：正在执行外部 JNI 代码且已保存 `JavaFrameAnchor`（`walkable() == true`），禁止直接触碰裸 `oop`，返回 Java 时必撞上 `local_poll_armed()` 停步，允许外部线程在其运行 Native 期间代为遍历 Java 栈。
- **`_thread_blocked`（安全）**：阻塞于 `WaitBarrier`、锁或 `park`，栈帧静止。

为杜绝目标线程刚从 `_thread_blocked` 醒来逃回 `_thread_in_Java` 的竞态，HotSpot 设立两道守卫：第一，`try_stable_load_state()` 在读取 `thread_state()`、执行 `OrderAccess::loadload()` 与校验 `safepoint_id` 后再次重读状态，两次一致才认定稳定；第二，每条线程拥有独立 `HandshakeState::_lock` 与无锁 `FilterQueue`，发起方在 `try_process()` 中通过 `claim_handshake()` 持锁复核安全态后直接代执行 `op->do_handshake()`，目标线程若中途醒来申请同一把 `_lock` 将被串行挡在门外，保证单次精确执行。目标线程恢复前经由 `SafepointMechanism::update_poll_values()` 自行解除轮询（其他线程仅可武装、不可代解除），并在 `prev_poll_word` 变更时发射 `OrderAccess::cross_modify_fence()`，确保指令流水线看到安全点期间修补的新 nmethod 代码。

![线程安全状态决定可否由发起方代为执行握手](assets/13-tlab-allocation-safepoint-handshake/fig-06.svg)

---

## 第 3 章 · 成本：TLAB 吞吐边界、四大收集器对照与同步开销量化

架构决策与线上调优需落回可复算的物理数字。本节全部算例基于 OpenJDK 27 源码默认值与 `calc/13.py` 确定性复算。

### 3.1 TLAB 指针碰撞 vs 共享 Eden CAS 与浪费棘轮核算

以 64 核主机运行 32 GiB G1 堆（16 MiB Region、8 GiB Eden）、128 条活跃线程、总分配速率 2.4 GiB/s、平均对象 64 B（每秒 4,027 万次分配，单线程 31.457 万次/秒）为基准模型：

- **稳态 TLAB 尺寸与 1% 尾浪费**：128 条线程均分 8 GiB Eden（每线程 64 MiB），除以 `_target_num_refills=50` 得到期望容量 167,772 字 = 1,342,176 B（1,310.72 KiB）。GC 瞬间按平均半满估算，128 条线程合计 GC 尾浪费为 81.92 MiB，精准等于 8 GiB Eden 的 1.0%。
- **1/64 浪费棘轮步数**：初始 `refill_waste_limit = 167,772 / 64 = 2,621` 字 = 20,968 B（20.48 KiB，占比 1.5625%）。若当前 TLAB 剩余 24 KiB（3,072 字）而业务连续请求 32 KiB 数组，前 113 次均保留旧 TLAB 走慢路径并每次抬高上限 4 字（32 B），经过 `ceil((3072 - 2621) / 4) = 113` 次后追平 24 KiB，第 114 次方退役换新。
- **PR #30622 16× 补货助推曲线**：单线程本周期补货超 50 次时即时翻倍扩容（受 G1 16 MiB Region 的 `max_tlab_size = 8 MiB` 封顶）：

| 本周期补货次数 `_num_refills` | 超额次数 `excess` | 左移步数 `steps` | 扩容倍率 | 助推后容量（KiB，G1 8 MiB 封顶） |
|---|---|---|---|---|
| 50 | 0 | 0 | 1× | 1,310.72 |
| 58 | 8 | 1 | 2× | 2,621.44 |
| 66 | 16 | 2 | 4× | 5,242.88 |
| 74 | 24 | 3 | 8× | 8,192.00（触顶 8 MiB） |
| 82 | 32 | 4 | 16× | 8,192.00（触顶 8 MiB） |

- **TLAB 5 指令 vs 关闭 TLAB 的物理天花板**：开启 TLAB 时，单线程 31.457 万次 2.5 ns 碰撞仅耗单核 0.079% CPU，128 线程合计每秒仅发起 1,920 次 TLAB 补货（每线程 15.0 次/秒），将全局堆顶 CAS 频次压缩 20,971.5 倍。一旦传入 `-XX:-UseTLAB`，每秒 4,027 万次分配撞向同一根 Eden `_top` 缓存行；64 核跨 NUMA 串行 CAS 延迟落在 80–150 ns 时，整机物理上限仅余每秒 667 万–1,250 万次，只能满足原始需求的 16.56%–31.04%。

### 3.2 四大收集器的 TLAB 上限、循环剥离与临界区策略对照

OpenJDK 27 源码中，不同 GC 对 `max_tlab_size()`、`UseCountedLoopSafepoints` 与 `pin_object()` 的默认策略存在硬差异，直接决定迁移 GC 后的隐蔽性能边界：

| 维度 | G1 GC（默认） | Generational ZGC | Shenandoah | Parallel / Serial GC |
|---|---|---|---|---|
| `max_tlab_size()` 规则 | `RegionSize / 2`（防含 Humongous） | 固定 `ZObjectSizeLimitSmall` = `2 MiB / 8` | `min(Region, max(Region / 32, 256 KiB))` | `int[MAX_VALUE]` 填充上限 |
| 典型上限 | 1M→512K；4M→2M；16M→8M；32M→16M | 固定 256 KiB | 2–8M→256K；16M→512K；32M→1M | 约 8.00 GiB（1,073,741,822 字） |
| `UseCountedLoopSafepoints` | `true`（`g1Arguments.cpp`） | `true`（`zArguments.cpp`） | `true`（`shenandoahArguments.cpp`） | `false`（`c2_globals.hpp`） |
| `LoopStripMiningIter` 默认 | 1000（短循环门槛 100） | 1000（短循环门槛 100） | 1000（短循环门槛 100） | 0（不剥离计数循环） |
| JNI Critical 策略 | JEP 423 `pin_count_cache` 区域钉住[[19]](https://openjdk.org/jeps/423) | `ZJNICritical`（仅阻局部转移） | Region Pinning 区域钉住 | `GCLocker` Dekker 锁阻塞全部 GC[[7]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/shared/gcLocker.cpp) |
| 典型隐患 | >50% Region 走 Humongous 绕开 TLAB | >256 KiB 数组频繁走 Medium ZPage 慢路径 | RegionSampling 时 PerfData 扩至 2 MiB | 长 `int` 循环百毫秒 TTSP + JNI 锁死 GC |

这份源码对照直接解释两类迁移反常：从 G1（16 MiB Region，TLAB 上限 8 MiB）切到分代 ZGC（TLAB 固定 256 KiB）后，300–512 KiB 临时字节数组会全部跌出 TLAB；从 G1 切到 Parallel GC 后，原本受 `LoopStripMiningIter=1000` 保护的 `int` 循环失去回边轮询且 `GCLocker` 回归，反而冒出百毫秒 TTSP 尖刺。

![四大收集器 TLAB 上限、循环剥离与临界区策略对照](assets/13-tlab-allocation-safepoint-handshake/fig-07.svg)

### 3.3 Loop Strip Mining、`HandshakeSpinYield` 与 `UseSystemMemoryBarrier`

- **C2 Loop Strip Mining 成本与收益**：对 32 位定步长 `int` 计数循环，C2 为保持向量化与范围检查消除，默认剥离内层循环体轮询。关闭 Strip Mining（Parallel GC 默认）时，1 亿次 1.5 ns 迭代会连续 150.0 ms 不经过安全点。开启 `LoopStripMiningIter=1000` 后，`OuterStripMinedLoopNode`（`src/hotspot/share/opto/loopnode.cpp`）拆出 1,000 次无轮询内层与 1 次外层 `_polling_page` 测试（若静态迭代估测不大于 `LoopStripMiningIterShortLoop = 100` 则移除外层实现零开销）。上述 1 亿次迭代的最坏 TTSP 由 150.0 ms 降至 1.5 μs（降幅 100,000 倍），而 10 万次外层 L1 轮询（约 0.5 ns/次）总计仅增 50.0 μs（+0.0333%）。
- **`HandshakeSpinYield` 跨核自旋预算**：`handshake.cpp` 按空闲核数计算自旋上限 `min(5 μs × (active_cpus - 1), 100 μs)`：单核 0 μs、4 核 15 μs、8 核 35 μs、16 核 75 μs、21 核及以上（含 64 核）封顶 100 μs。每轮扫描状态有进展即重置计时；无进展超限后先走 10 μs 细粒度 `nanosleep`（1 ms 内），再退化为 1 ms `naked_short_sleep`。
- **`UseSystemMemoryBarrier` 去栅栏权衡**：传统 JNI/VM 状态切换需发射 `StoreLoad` 栅栏（x86 上 `lock addl`）与轮询武装构成 Dekker 互见。JDK 20（`JDK-8292591` / PR #10123）实验引入、JDK 21（PR #12753）转为正式产品的 `-XX:+UseSystemMemoryBarrier` 调用 Linux 4.14+ 的 `SYS_membarrier(MEMBARRIER_CMD_PRIVATE_EXPEDITED)`（`src/hotspot/os/linux/systemMemoryBarrier_linux.cpp`），将栅栏成本从高频业务转换单边转嫁到低频安全点/握手侧[[13]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/os/linux/systemMemoryBarrier_linux.cpp)[[29]](https://github.com/openjdk/jdk/pull/12753)；其在 PR #10123 原作者微基准中测得高频 JNI `clock_gettime` 延迟由 35 ns 降至 28 ns（-20%）。因进程启动注册及极高频 JFR 采样存在额外开销，OpenJDK 27 仍默认 `false`，适合极密集短 JNI/FFM 场景灰度开启。

---

## 第 4 章 · 演进：从全局 Safepoint 到四类 Thread-Local Handshake

从 JDK 8 到 OpenJDK 27，HotSpot 运行时协调演进的核心方向是「能不全局停，就不全局停」。在 64–128 核容器承载上千平台线程乃至百万虚拟线程的现代部署下，全局同步屏障的木桶效应会把任意单点运维动作放大为全服尾延迟毛刺。

### 4.1 历代 JEP 与 PR 收口脉络

1. **JDK 10 · JEP 312 与 Loop Strip Mining**：废除全局 `mprotect` 轮询页，落地每线程局部轮询与 `VM_HandshakeAllThreads`，G1 默认启用 `LoopStripMiningIter=1000`。
2. **JDK 11 · JEP 331**：复用 TLAB `_end` 指针承载 JVMTI 低开销堆分配采样，免去字节码插桩与额外安全点。
3. **JDK 14–16 · Direct/Async Handshake 与 JEP 376**：单线程握手绕开 `VMThread` 直连目标队列；新增异步握手承载挂起与异步异常；JEP 376 将 ZGC 栈扫描移出 STW 并与返回轮询合一。
4. **JDK 21–24 · 虚拟线程握手、JEP 423 与默认零保底安全点**：新增 `Handshake::execute(cl, oop vthread)` 配合 `MountUnmountDisabler` 固定载体；JEP 423（JDK 22）以 G1 Region Pinning 取代 `GCLocker`；JDK 23（`JDK-8325872` / PR #18820）将 `GuaranteedSafepointInterval` 默认值由 1,000 ms 改为 0，`VMThread` 空闲时无限等待，消除每秒一次的空转幽灵停顿。
5. **JDK 25–27 · 离场观测与弹性 TLAB**：PR #23756 拆出 `Leaving safepoint` 计时暴露 `VMThread` 抢占；PR #30622 以全局占比加 16× 助推收口短命与突发线程两极失衡。

### 4.2 OpenJDK 27 四类 `Handshake::execute` 入口与量化收益

`src/hotspot/share/runtime/handshake.hpp` 与 `handshake.cpp` 在 OpenJDK 27 中提供四个正交入口，接管了绝大多数非 STW GC 回调：

| 入口签名 | 路由机制 | 阻塞范围 | OpenJDK 27 真实调用方 |
|---|---|---|---|
| `Handshake::execute(HandshakeClosure*)` | `VM_HandshakeAllThreads`（`evaluate_at_safepoint()==false`） | 各线程异步到达即放行，无全局同步屏障 | `ObjectSynchronizer` 异步通缩、G1 并发精炼、ZGC/Shenandoah 阶段同步、`ScopedMemoryAccess` Arena 关闭、全员 `Deoptimization` |
| `Handshake::execute(HandshakeClosure*, ThreadsListHandle*, JavaThread*)` | Direct Handshake：发起方直入目标 `_queue` 并 `try_process` | 零 `VMThread`；仅发起方与目标短暂停留 | `Thread.getStackTrace()`、单线程 `EscapeBarrier` 标量重建、JVMTI 单线程帧检查 |
| `Handshake::execute(HandshakeClosure*, oop vthread)` | `MountUnmountDisabler` 固定挂载映射 | 已挂载则直连载体；未挂载则当前线程直跑 `stackChunk` | 虚拟线程栈遍历、JVMTI 虚拟线程调试 |
| `Handshake::execute(AsyncHandshakeClosure*, JavaThread*)` | 堆分配 `AsyncHandshakeOperation` 压入目标队列 | 发起方即刻返回，仅由目标 `process_by_self` 执行 | `SuspendResumeManager` 挂起、异步异常投递、`UnsafeAccessErrorHandshakeClosure` |

按量化口径核算 128 线程网关每秒 50 次单线程栈遍历的开销：
- **全局 Safepoint**：每次全员停顿 1.15 ms（`Reaching 0.80 + At 0.20 + Leaving 0.15`），单次消耗 `128 × 1.15 = 147.2` thread-ms，每秒吞噬 7,360.0 thread-ms（折合 7.36 核 CPU 空等），且无关请求的 P99 叠加 1.15 ms 抖动。
- **Direct Handshake**：目标线程停顿 0.10 ms、发起方等待 0.10 ms（合计 0.20 thread-ms），其余 126 条线程全程 0 ms 零停顿；每秒仅耗 10.0 thread-ms（0.01 核），总停顿线程时缩减 736 倍。

![线程局部握手把全员停顿缩减为目标线程单点回调](assets/13-tlab-allocation-safepoint-handshake/fig-08.svg)

### 4.3 仍保留在全局 Safepoint 内的三类操作

即便偏向锁撤销已随 JEP 374 移除、监控通缩与栈遍历已迁至 Handshake，OpenJDK 27 仍有三类需全堆对象图或全局类表瞬间静止的操作停留在全局 Safepoint：STW GC 疏散及并发 GC 百微秒级标记锚点；全进程一致性快照（`GC.heap_dump`、`VM_FindDeadlocks`、全量 `jstack`）；以及 JVMTI `RedefineClasses`/`RetransformClasses` 与进程退出。只要服务仍触发上述全局安全点，任意单条拖尾线程就足以引爆全局 TTSP 尖刺。

---

## 第 5 章 · 典型故障与公开事故：TTSP 四大真凶与 TLAB 失衡复盘

生产环境的 TTSP 长尾遵循木桶效应：安全点同步耗时由最慢的拖尾 `JavaThread` 决定。高频诱因收拢为四类真凶——未剥离的 `int` 计数循环、`hsperfdata`/`mmap` 脏页写回阻塞内核 I/O、JNI Critical 持 `GCLocker` 阻断 GC，以及 OS 调度抢占与容器 CFS 限流。

![TTSP 长尾停顿由四大拖尾真凶的木桶效应决定](assets/13-tlab-allocation-safepoint-handshake/fig-09.svg)

### 5.1 【公开事故】Twitter（Evan Jones）与 Apache Pulsar：`/tmp/hsperfdata` `mmap` 脏页写回阻塞内核 I/O 致 765 ms 停顿

2015 年，时任 Twitter 工程师 Evan Jones 历时四个月定位了一类偶发 200–770 ms 的 JVM 停顿事故（*The Four Month Bug*）[[24]](https://www.evanjones.ca/jvm-mmap-pause.html)。生产 GC 日志呈现出反常的挂钟时间与 CPU 时间倒挂：

```text
# Twitter 生产 GC 日志（引自 Evan Jones, 2015）
2014-12-10T12:38:44.419+0000: 58758.830: [GC (Allocation Failure)
  [ParNew: 11868438K->103534K(13212096K), 0.7651580 secs]
  12506389K->741669K(17406400K), 0.7652510 secs]
  [Times: user=0.36 sys=0.01, real=0.77 secs]
```

并行 GC 正常情况下 `user + sys` 远超 `real`；此条日志中 `real = 0.77 s` 反而是 `user + sys = 0.37 s` 的 2.08 倍，说明线程在内核态遭遇了不可中断阻塞。根因直指 HotSpot 默认映射的 `/tmp/hsperfdata_<user>/<pid>`（OpenJDK 27 仍默认 `UsePerfData=true`、`PerfDisableSharedMem=false`、`PerfDataMemorySize=32 KiB`）。每次 Safepoint 与 GC 都会更新其中的 `PerfVariable`（如 `ThreadLocalAllocStats::publish()` 的 10 个 TLAB 指标与安全点计时器）[[3]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/shared/threadLocalAllocBuffer.cpp)；在 Linux 的 `ext2`/`ext3`/`ext4`/`btrfs`/`xfs` 文件系统上，后台脏页写回可令普通 `mmap` 内存写指令陷入 `D` 状态等待磁盘刷盘（即便调用 `mlock` 或写负载在独立磁盘仍可复现），直接将安全点与 GC 冻结数百毫秒。

2024 年 Apache Pulsar 社区在 Issue `#22097` 中复议默认参数 `-XX:+PerfDisableSharedMem` 导致 `jps`/`jstat` 不可用的问题，维护者援引 `simonis/mmap-pause` 确认只要 `/tmp` 未挂载于 `tmpfs`，该盘写阻塞在 JDK 17+ 仍会复发，因此坚持保留 `-XX:+PerfDisableSharedMem` 并建议改用 `pgrep -fa java` 与 `jcmd`/JFR[[25]](https://github.com/apache/pulsar/issues/22097)。同理，业务层 `MappedByteBuffer` 在 `_thread_in_Java` 触发 Major Page Fault 时，同样会因线程卡在内核读盘而拉长全员 TTSP。

### 5.2 【公开事故】CleverTap（TesseractDB）：181 GB G1 堆、1.6 GB/s 分配速率下 JNI Critical 持 `GCLocker` 引发假 OOM

2022 年，CleverTap 团队在 181 GB G1 堆（JDK 17，配置 `-XX:+ExitOnOutOfMemoryError`）上以 1.6 GB/s 速率流式分配 `byte[]` 压测 TesseractDB 时，进程在运行 78,541 s 后突然因 OOM 崩溃退出[[26]](https://tech.clevertap.com/demystifying-g1-gc-gclocker-jni-critical-and-fake-oom-exceptions/)：

```text
# CleverTap TesseractDB 压测崩溃日志（JDK 17 + G1 GC，2022）
[78541.871s][warning][gc,alloc] Thread-231880: Retried waiting for GCLocker too often allocating 65538 words
Terminating due to java.lang.OutOfMemoryError: Java heap space
```

Eclipse MAT 堆转储核验显示：181 GB 总堆中存活对象仅 112 GB，尚有 69 GB（占总堆 38.12%）可回收空间；失败的请求也仅为 65,538 字 = 524,304 B（512.02 KiB）。根因落在本地库调用 `GetPrimitiveArrayCritical` 持住 `GCLocker` 阻塞 G1 回收[[22]](https://shipilev.net/jvm/anatomy-quarks/9-jni-critical-gclocker/)：临界区退出触发 `GCLocker Initiated GC` 后，新释放的 Region 按非 FIFO 方式被其他高并发线程瞬间抢空，而 JDK 17 的 `GCLockerRetryAllocationCount` 默认仅为 2，导致饥饿线程两次重试落空即抛出假 OOM。CleverTap 短期上调 `-XX:GCLockerRetryAllocationCount=100` 止血，长期解法落地在 JDK 22–27 的 JEP 423 Region Pinning for G1（仅钉住目标 Region，不再全局冻结 GC）。但需注意 OpenJDK 27 的 Parallel/Serial GC 仍走 `GCLocker::enter()`，在密集 JNI Critical 负载下依旧存在全局阻塞风险。

### 5.3 【公开事故】OpenJDK HotSpot（JDK-8381834 / PR #30622）：短命线程高估初始 TLAB 尺寸引发堆膨胀与高频 Young GC

在 OpenJDK 26 及更早版本中，新线程初始化 `_desired_size` 缺少全局真实请求占比平滑约束。当服务高频创建仅分配少量对象便退出的短命线程时，旧算法会发放过大的初始 TLAB；线程退出后大片剩余空间被写入 Filler 占位对象，虚增表观分配速率并迫使 GC 持续扩张堆容量、频繁触发 Young GC。

2026 年 5 月合入 OpenJDK 27 的 PR #30622（JDK-8381834）在 `ThreadLocalAllocStats` 中引入全局 `_total_requested_size_fraction`（初始 10%）收紧起步尺寸，并在 `compute_size()` 中加入超额补货最高 16× 助推护航热线程[[27]](https://github.com/openjdk/jdk/pull/30622)。官方在多线程基准 `MTLinkedListGC.java`（`linux-x64-debug`）上录得如下对比：

| 收集器 | 指标 | 修复前（Baseline） | 修复后（PR #30622 / JDK 27） | 改善倍率 |
|---|---|---|---|---|
| Parallel GC | Young GC 次数 | 636 次（168.731 s） | 22 次（3.917 s） | 降 28.91 倍 |
| Parallel GC | 堆扩容容量 | 880 MiB（`877M->150M`） | 27 MiB（`23M->9M`） | 缩 32.59 倍 |
| Parallel GC | 单次停顿 | 86.101 ms | 3.579 ms | 降 24.06 倍 |
| G1 GC | Young GC 次数 | 80 次（40.078 s） | 10 次（3.298 s） | 降 8.00 倍 |
| G1 GC | 堆扩容容量 | 7,960 MiB（`1471M->9M`） | 180 MiB（`126M->23M`） | 缩 44.22 倍 |
| G1 GC | 单次停顿 | 199.514 ms | 16.209 ms | 降 12.31 倍 |

同期 DaCapo、SPECjbb2015 与 SPECjvm2008 吞吐保持持平，印证「保守起步 + 16× 弹性冲刺」对两类极端线程模型实现了兼顾。

### 5.4 【示意】高并发风控网关：误关 TLAB、Parallel 循环拖尾与探针 STW 叠加算例

以下为按机制构造的示意场景，数字为算例（由 `calc/13.py` 复算）。某 64 核风控网关配置 32 GiB 堆（8 GiB Eden）、128 条业务线程、分配速率 2.4 GiB/s（均长 64 B，4,027 万次/秒），叠加每秒 50 次单线程栈采样与每分钟一次的 1 亿次 `int` 特征聚合循环（1.5 ns/次）：

1. **误关 TLAB 导致吞吐断崖**：若因在堆转储中看到 `int[]` Filler 而误加 `-XX:-UseTLAB`，64 核争抢共享 Eden `_top` 缓存行（80–150 ns 串行 CAS）将把整机分配上限压至每秒 667 万–1,250 万次，仅能承载 16.56%–31.04% 需求；恢复默认 `-XX:+UseTLAB` 后，单线程分配仅耗 0.079% 单核 CPU，全局补货仅 1,920 次/秒。
2. **切 Parallel GC 暴露 150.0 ms TTSP 尖刺**：若为吞吐切到 Parallel GC 且未显式开启 `-XX:+UseCountedLoopSafepoints -XX:LoopStripMiningIter=1000`，1 亿次 `int` 循环撞上 Young GC 将令其余 127 条线程最坏空等 150.0 ms；打开 `LoopStripMiningIter=1000` 后最坏响应降至 1.5 μs（降幅 100,000 倍），循环自身仅多出 50.0 μs（+0.0333%）。
3. **探针由全量栈转储改走 Direct Handshake**：若旧探针每秒触发 50 次 1.15 ms 全局 Safepoint，合计吞噬 7,360.0 thread-ms/s（7.36 核空转）；改为 Direct Handshake 单线程栈遍历后降至 10.0 thread-ms/s（0.01 核），126 条无关线程零停顿。

---

## 第 6 章 · Runbook：TLAB 分配与 TTSP 停顿 12 项生产排查清单

以下 12 项核验给出直接可执行的命令、量化阈值与处置动作。

- [ ] **1. 核验安全点三段日志基线（Reaching / At / Leaving）**：启动加 `-Xlog:safepoint=info,safepoint+stats=info:file=safepoint.log:time,uptime,level,tags:filecount=5,filesize=20M`；稳态 `Reaching safepoint` P99 超过 5 ms 或 `Leaving safepoint` 占比超过总停顿 20% 即排查，前者查拖尾线程，后者查宿主机 CPU 过载与容器 CFS 抢占 `VMThread`。
- [ ] **2. 对比 `Real` 与 `User + Sys` 识别 `hsperfdata`/I/O 阻塞**：查 `grep "Times:" gc.log` 或 `-Xlog:gc+cpu=info`；并行 GC 若出现 `Real > (User + Sys)`，用 `df -T /tmp` 检查是否落在磁盘文件系统；低延迟服务将 `/tmp` 挂载为 `tmpfs` 或加 `-XX:+PerfDisableSharedMem` 并以 `jcmd`/JFR 替代 `jstat`。
- [ ] **3. 开启 `SafepointTimeout` 输出拖尾线程清单**：在带病节点或压测环境加 `-XX:+SafepointTimeout -XX:SafepointTimeoutDelay=500`（按服务 SLA 设 200–1,000 ms，默认 10,000 ms）；命中 `Threads which did not reach the safepoint` 后配合 `jcmd <pid> Thread.print` 定位卡点，`-XX:+AbortVMOnSafepointTimeout` 仅限隔离灰度节点抓 `hs_err` 现场。
- [ ] **4. 用 `async-profiler --ttsp` 抓出精确拖尾栈帧**：执行 `asprof -d 60 --ttsp -e wall -f ttsp.jfr <pid>` 仅在同步窗口采样[[30]](https://github.com/async-profiler/async-profiler/issues/74)；火焰图集中于单条 Java 循环查计数循环与大数组 Intrinsic，若全员同时出现样本断层则指向 OS 级冻结（Swap、`vm.zone_reclaim_mode=1` 或 CFS 限流）。
- [ ] **5. 核查容器 CFS 限流与宿主机内存回收**：执行 `cat /sys/fs/cgroup/cpu.stat` 与 `sysctl vm.zone_reclaim_mode && vmstat 1`；每分钟 `nr_throttled` 增超 10 次、`throttled_usec` 占比超 5% 或 `si`/`so` 非零时，先调大 CPU limit、将 `vm.zone_reclaim_mode` 置 0 并关闭 Swap。
- [ ] **6. 审计 Parallel/Serial GC 的循环剥离开关**：执行 `jcmd <pid> VM.flags -all | grep -E "UseCountedLoopSafepoints|LoopStripMiningIter|UseParallelGC|UseSerialGC"`；使用 Parallel/Serial 且存在百万级以上 `int` 循环时，显式追加 `-XX:+UseCountedLoopSafepoints -XX:LoopStripMiningIter=1000`。
- [ ] **7. 审计 TLAB 浪费率与堆外慢路径占比**：动态执行 `jcmd <pid> VM.log output=stdout what=gc+tlab=debug` 观察 5–10 轮 Young GC；稳态 `waste` 超 5% 或 `slow allocs` 超补货数 10% 时，用 JFR `jdk.ObjectAllocationOutsideTLAB` 定位大数组分配点（尤须留意 ZGC 256 KiB 上限）并改为缓冲区复用。
- [ ] **8. 核验 TLAB 自适应开关未被历史参数锁死**：执行 `jcmd <pid> VM.flags -all | grep -E "UseTLAB|ResizeTLAB|TLABSize|TLABRefillWasteFraction|TLABWasteTargetPercent"`，确认 `UseTLAB=true`、`ResizeTLAB=true`、`TLABSize=0` 以启用 PR #30622 自适应与 16× 助推，下线遗留的 `-XX:-UseTLAB` 或硬编码 `TLABSize`。
- [ ] **9. 排查 JNI Critical `GCLocker` 阻塞与假 OOM**：执行 `grep -E "GCLocker|Retried waiting" gc.log`；G1 确认运行于 JDK 22+（JEP 423 区域钉住免 `GCLocker`）；若在旧版 G1 或 Parallel GC 上出现 `GCLocker Initiated GC` 占比超 5% 或重试告警，将本地压缩/校验切至堆外 `MemorySegment` 或分片处理。
- [ ] **10. 监控 Handshake 耗时与死锁超时诊断**：动态执行 `jcmd <pid> VM.log what=handshake=info`，排查单次 `Total completion time` 超 50 ms 的热点（如高频关闭共享 `Arena`）；诊断环境可加 `-XX:+UnlockDiagnosticVMOptions -XX:HandshakeTimeout=10000` 让阻塞目标触发 `SIGILL` 落盘堆栈。
- [ ] **11. 清理 `GuaranteedSafepointInterval` 与外部探针隐性 STW**：执行 `jcmd <pid> VM.flags -all | grep GuaranteedSafepointInterval` 确认保持默认 0；检查 `safepoint.log` 若 `ThreadDump`/`HeapInspection` 频次超 1 次/分钟，将监控探针替换为 JFR 协作式采样或 `async-profiler`。
- [ ] **12. 灰度评估密集 JNI/FFM 服务的 `UseSystemMemoryBarrier`**：单核每秒短 JNI/FFM 调用超 100 万次且安全点低于 1 次/秒的 Linux 4.14+ 服务，灰度测试 `-XX:+UseSystemMemoryBarrier -Xlog:os=info` 确认输出 `Using MEMBARRIER PRIVATE_EXPEDITED`，仅在端到端净收益超 3% 且 P99 无回退时固化。

---

## 延伸阅读

- [JVM-12｜内存模型、锁与虚拟线程｜Virtual Threads、Continuation 冻结/解冻与 synchronized 无 Pinning 演进](./12-virtual-threads-continuations-pinning.md)：承接虚拟线程 `Handshake::execute(cl, oop vthread)` 中的 `MountUnmountDisabler` 与 `stackChunk` 机制。
- [JVM-14｜内存布局、Safepoint 与垃圾回收｜GC 基础机制：三色标记、写屏障、卡表与引用类型（Reference）](./14-gc-fundamentals-cards-remembered-sets.md)：承接 TLAB/PLAB 之后的并发标记、写屏障与引用队列。
- [JVM-19｜堆外内存、I/O 与跨语言边界｜JNI 临界区陷阱与 Foreign Function & Memory API（FFM）](./19-jni-ffm-memory-segment-linker.md)：深挖 `GetPrimitiveArrayCritical`、`ScopedMemoryAccess` 握手与 FFM 跨界优化。
- [JVM-20｜观测、剖析与生产排障｜JFR 零开销事件引擎、协作式采样与 CPU-Time Profiling](./20-jfr-cooperative-cpu-sampling.md)：承接 `SafepointMechanism` 中的 JFR 协作式采样与无 Safepoint Bias 剖析。
- [Go 源码长卷](https://zyaochen.github.io/go-source-scroll/)：横向对照 Go `mcache` 线程本地分配与基于 `SIGURG` 的异步抢占安全点。
- [SRE-Runtime](https://zyaochen.github.io/sre-runtime/) 与 [SRE-System](https://zyaochen.github.io/sre-system/)：跨语言运行时停顿治理，以及 Linux 页缓存写回、CFS 限流与 `futex` 调度原理。

---

## 参考文献

[1] OpenJDK 27 (`jdk-27.0.1.1-ga`). `src/hotspot/share/gc/shared/threadLocalAllocBuffer.hpp` (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/shared/threadLocalAllocBuffer.hpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/shared/threadLocalAllocBuffer.hpp)

[2] OpenJDK 27 (`jdk-27.0.1.1-ga`). `src/hotspot/share/gc/shared/threadLocalAllocBuffer.inline.hpp` (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/shared/threadLocalAllocBuffer.inline.hpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/shared/threadLocalAllocBuffer.inline.hpp)

[3] OpenJDK 27 (`jdk-27.0.1.1-ga`). `src/hotspot/share/gc/shared/threadLocalAllocBuffer.cpp` (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/shared/threadLocalAllocBuffer.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/shared/threadLocalAllocBuffer.cpp)

[4] OpenJDK 27 (`jdk-27.0.1.1-ga`). `src/hotspot/share/gc/shared/tlab_globals.hpp` (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/shared/tlab_globals.hpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/shared/tlab_globals.hpp)

[5] OpenJDK 27 (`jdk-27.0.1.1-ga`). `src/hotspot/share/gc/shared/plab.cpp` (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/shared/plab.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/shared/plab.cpp)

[6] OpenJDK 27 (`jdk-27.0.1.1-ga`). `src/hotspot/share/gc/shared/memAllocator.cpp` (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/shared/memAllocator.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/shared/memAllocator.cpp)

[7] OpenJDK 27 (`jdk-27.0.1.1-ga`). `src/hotspot/share/gc/shared/gcLocker.cpp` (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/shared/gcLocker.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/shared/gcLocker.cpp)

[8] OpenJDK 27 (`jdk-27.0.1.1-ga`). `src/hotspot/share/runtime/safepoint.cpp` (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/safepoint.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/safepoint.cpp)

[9] OpenJDK 27 (`jdk-27.0.1.1-ga`). `src/hotspot/share/runtime/safepointMechanism.cpp` (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/safepointMechanism.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/safepointMechanism.cpp)

[10] OpenJDK 27 (`jdk-27.0.1.1-ga`). `src/hotspot/share/runtime/handshake.cpp` (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/handshake.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/handshake.cpp)

[11] OpenJDK 27 (`jdk-27.0.1.1-ga`). `src/hotspot/share/opto/loopnode.cpp` (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/opto/loopnode.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/opto/loopnode.cpp)

[12] OpenJDK 27 (`jdk-27.0.1.1-ga`). `src/hotspot/os/linux/waitBarrier_linux.cpp` (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/os/linux/waitBarrier_linux.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/os/linux/waitBarrier_linux.cpp)

[13] OpenJDK 27 (`jdk-27.0.1.1-ga`). `src/hotspot/os/linux/systemMemoryBarrier_linux.cpp` (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/os/linux/systemMemoryBarrier_linux.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/os/linux/systemMemoryBarrier_linux.cpp)

[14] OpenJDK 27 (`jdk-27.0.1.1-ga`). `src/hotspot/cpu/x86/gc/shared/barrierSetAssembler_x86.cpp` (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/cpu/x86/gc/shared/barrierSetAssembler_x86.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/cpu/x86/gc/shared/barrierSetAssembler_x86.cpp)

[15] OpenJDK 27 (`jdk-27.0.1.1-ga`). `src/hotspot/cpu/x86/macroAssembler_x86.cpp` (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/cpu/x86/macroAssembler_x86.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/cpu/x86/macroAssembler_x86.cpp)

[16] OpenJDK. JEP 312: Thread-Local Handshakes (2018) [https://openjdk.org/jeps/312](https://openjdk.org/jeps/312)

[17] OpenJDK. JEP 331: Low-Overhead Heap Profiling (2018) [https://openjdk.org/jeps/331](https://openjdk.org/jeps/331)

[18] OpenJDK. JEP 376: ZGC: Concurrent Thread-Stack Processing (2021) [https://openjdk.org/jeps/376](https://openjdk.org/jeps/376)

[19] OpenJDK. JEP 423: Region Pinning for G1 (2024) [https://openjdk.org/jeps/423](https://openjdk.org/jeps/423)

[20] Aleksey Shipilëv. JVM Anatomy Quark #4: TLAB allocation (2017) [https://shipilev.net/jvm/anatomy-quarks/4-tlab-allocation/](https://shipilev.net/jvm/anatomy-quarks/4-tlab-allocation/)

[21] Aleksey Shipilëv. JVM Anatomy Quark #5: TLABs and Heap Parsability (2017) [https://shipilev.net/jvm/anatomy-quarks/5-tlabs-and-heap-parsability/](https://shipilev.net/jvm/anatomy-quarks/5-tlabs-and-heap-parsability/)

[22] Aleksey Shipilëv. JVM Anatomy Quark #9: JNI Critical and GC Locker (2017) [https://shipilev.net/jvm/anatomy-quarks/9-jni-critical-gclocker/](https://shipilev.net/jvm/anatomy-quarks/9-jni-critical-gclocker/)

[23] Aleksey Shipilëv. JVM Anatomy Quark #22: Safepoint Polls (2018) [https://shipilev.net/jvm/anatomy-quarks/22-safepoint-polls/](https://shipilev.net/jvm/anatomy-quarks/22-safepoint-polls/)

[24] Evan Jones. The Four Month Bug: JVM statistics cause garbage collection pauses (2015) [https://www.evanjones.ca/jvm-mmap-pause.html](https://www.evanjones.ca/jvm-mmap-pause.html)

[25] Apache Pulsar. Issue #22097: jvm parameter PerfDisableSharedMem causes jstat to be unavailable (2024) [https://github.com/apache/pulsar/issues/22097](https://github.com/apache/pulsar/issues/22097)

[26] Jude Pereira, Hardik Shah, Avneesh Sharma (CleverTap). Demystifying G1 GC, GCLocker, JNI Critical, and Fake OOM Exceptions (2022) [https://tech.clevertap.com/demystifying-g1-gc-gclocker-jni-critical-and-fake-oom-exceptions/](https://tech.clevertap.com/demystifying-g1-gc-gclocker-jni-critical-and-fake-oom-exceptions/)

[27] OpenJDK (`openjdk/jdk`). PR #30622 / JDK-8381834: Improve TLAB sizing heuristics (2026) [https://github.com/openjdk/jdk/pull/30622](https://github.com/openjdk/jdk/pull/30622)

[28] OpenJDK (`openjdk/jdk`). PR #23756 / JDK-8350313: Include timings for leaving safepoint in safepoint logging (2025) [https://github.com/openjdk/jdk/pull/23756](https://github.com/openjdk/jdk/pull/23756)

[29] OpenJDK (`openjdk/jdk`). PR #12753 / JDK-8303210: Make UseSystemMemoryBarrier available as product flag (2023) [https://github.com/openjdk/jdk/pull/12753](https://github.com/openjdk/jdk/pull/12753)

[30] async-profiler. Issue #74: (time to) safepoint profiler (2020) [https://github.com/async-profiler/async-profiler/issues/74](https://github.com/async-profiler/async-profiler/issues/74)

---

上一篇：[JVM-12｜内存模型、锁与虚拟线程｜Virtual Threads、Continuation 冻结/解冻与 synchronized 无 Pinning 演进](./12-virtual-threads-continuations-pinning.md) · [目录](./README.md) · 下一篇：[JVM-14｜内存布局、Safepoint 与垃圾回收｜GC 基础机制：三色标记、写屏障、卡表与引用类型（Reference）](./14-gc-fundamentals-cards-remembered-sets.md)
