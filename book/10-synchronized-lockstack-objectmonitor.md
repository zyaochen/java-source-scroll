# JVM-10｜内存模型、锁与虚拟线程｜synchronized 演进：从偏向锁退役到 LockStack 轻量锁与 ObjectMonitor

> **一句话**：OpenJDK 27 已彻底移除偏向锁与旧式栈锁，将 `synchronized` 收口为「每线程 8 槽 `LockStack` 轻量锁 + `ObjectMonitorTable` 外置无锁哈希表 + 单链表 `ObjectMonitor` + `MonitorDeflationThread` 异步通缩」四件套，全生命周期仅改写 `markWord` 最低两位，在兼容 JEP 534 8 B 紧凑对象头与 JEP 491 虚拟线程无 Pinning 卸载的同时，把重量级锁查找拉进了 C2 单桶汇编快路径。
>
> 🎯 **这篇文档解决什么问题**：把 HotSpot `synchronized` 内置监视器拆回 OpenJDK 27（`jdk-27.0.1.1-ga`）一手源码与汇编指令流，回答五个高频线上与架构问题：传统教材的「无锁 → 偏向锁 → 栈锁 → 重量锁」四态升级链为何在 JDK 27 作废；`LockStack`、`OMCache` 与 `BasicLock` 如何免除对象头向线程栈拷贝并支撑 8 B 紧凑对象头；`ObjectMonitorTable` 如何以 12.5% 扩容阈值让 C2 汇编在零线性探测下直查外置监视器；合并 `_cxq` 与 `_EntryList` 后的单链表 `ObjectMonitor` 如何执行竞争式交接与自适应自旋；以及偏向锁 `RevokeBias` STW、异步通缩天花板失灵与默认外置表自旋退化如何排查治理。
>
> 使用方式：全文按结构、时序、成本、演进四维展开，所有结构体布局、默认 JVM Flag 与算例均核对 OpenJDK 27（`jdk-27.0.1.1-ga`）源码并配纯标准库复算脚本；文中公开资料核对于 2026 年 12 月。

## 导读 · 先给结论

- **结论 1（偏向锁与旧栈锁在 JDK 27 已成历史）**：JEP 374 在 JDK 15 默认禁用偏向锁[[15]](https://openjdk.org/jeps/374)，JDK 18（PR #4522）删除偏向锁路径[[19]](https://github.com/openjdk/jdk/pull/4522)；JDK 21（PR #10907）引入每线程 `LockStack` 轻量锁[[20]](https://github.com/openjdk/jdk/pull/10907)，JDK 26（PR #27041）删除 `LockingMode` 与 `LM_LEGACY`[[24]](https://github.com/openjdk/jdk/pull/27041)。OpenJDK 27 仅保留无锁 `0b01`、轻量锁 `0b00` 与监视器 `0b10` 三态。
- **结论 2（`LockStack` + `ObjectMonitorTable` 解开 8 B 紧凑头死结）**：JEP 534 默认开启 `UseCompactObjectHeaders=true`（22 位 `narrowKlass` 占 `markWord` 第 42–63 位）[[18]](https://openjdk.org/jeps/534)，配合默认开启的 `UseObjectMonitorTable=true`，同步全程仅改写最低两位；每线程内嵌 80 B 的 8 槽 `LockStack` 与 32 B 的 2 槽 `OMCache`（共 112 B）。
- **结论 3（开放寻址外置表支撑 C2 单桶无分支直查）**：JDK 27（PR #29383）将 `ObjectMonitorTable` 重写为开放寻址无锁表，初始 128 桶（1,024 B），扩容负载阈值固定为 12.5%[[25]](https://github.com/openjdk/jdk/pull/29383)。该阈值下 C2 `fast_lock` 单桶直中率达 88.25% 以上（慢路径期望探测 1.0714 步）；100 万活跃监视器共占 269.99 MiB 原生内存（205.99 MiB 本体 + 64.00 MiB 哈希桶）。
- **结论 4（单链表 `ObjectMonitor` 与 `FastLockingSpins=8` 重塑竞争成本）**：JDK 25（PR #23421）合并 `_cxq` 与 `_EntryList` 为单链表 `_entry_list`[[23]](https://github.com/openjdk/jdk/pull/23421)，216 B 结构体按 64 B 缓存行隔离 `_metadata`、`_owner` 与队尾；PR #30988 将 `FastLockingSpins` 由 13（8,174 次 `SpinPause`）调至 8（247 次，降幅 33.09 倍），消除 Renaissance `philosophers` 30% 退化[[26]](https://github.com/openjdk/jdk/pull/30988)。
- **结论 5（异步通缩依靠 60 秒保底防原生内存滞留）**：`MonitorDeflationThread` 在 `AsyncDeflationInterval=250` ms 与 `GuaranteedAsyncDeflationInterval=60000` ms 间取小值唤醒，单轮上限 100 万。13,000 线程下仅靠 `> 90%` 阈值需囤积 12,113,920 个监视器（本体 2.44 GiB，叠表 3.44 GiB）才触发；保底间隔置 0 曾触发 JDK-8306825 令通缩无限休眠[[21]](https://github.com/openjdk/jdk/pull/13474)[[22]](https://github.com/openjdk/jdk/pull/13635)。

全文按结构、时序、成本、演进四维收口 HotSpot 同步子系统，拆解 8 B 紧凑 `markWord`、`LockStack`/`OMCache`/`BasicLock`、216 B `ObjectMonitor` 与 `ObjectMonitorTable`，追踪 C2 汇编快路径、匿名膨胀、单链表唤醒与五阶段异步通缩，并以三起公开事故、订单网关算例与 12 条排查清单收尾。

![synchronized 四代演进收口至轻量锁与外置表](assets/10-synchronized-lockstack-objectmonitor/fig-01.svg)

| 章节 | 回答的线上问题 | 核心机制 | 首选工具 |
|---|---|---|---|
| 第 1 章 | 8 B 紧凑头下锁位如何不挤占类标识，每线程锁栈与 216 B 监视器长什么样 | `markWord` 低 2 bit、`LockStack`、`OMCache`、`BasicLock`、三行 `ObjectMonitor` | `jcmd VM.info` / JOL `internals` |
| 第 2 章 | 无竞争加锁、重入、匿名膨胀、入队唤醒与异步通缩各走哪条路径 | C2 `fast_lock`/`fast_unlock`、`ANONYMOUS_OWNER`、单链表 `_entry_list`、`Handshake` | `-Xlog:monitorinflation=info` / `PrintAssembly` |
| 第 3 章 | 轻量自旋、外置表扩容、自适应自旋与 C2 锁消除耗费多少 CPU 与原生内存 | `FastLockingSpins=8`、`GROW_LOAD_FACTOR=0.125`、`Knob_SpinLimit=5000`、`EliminateLocks` | `jcmd VM.native_memory` / `async-profiler` |
| 第 4 章 | 偏向锁与旧栈锁为何退场，JDK 27 如何支撑 JEP 491 虚拟线程无 Pinning 同步 | JEP 374/450/491/534、`owner_id_from(vthread)`、`DiagnoseSyncOnValueBasedClasses` | JFR `VirtualThreadPinned` / `JavaMonitorInflate` |
| 第 5 章 | `RevokeBias` 停顿、通缩上限锁定漏内存、默认外置表自旋退化如何复现 | Safepoint STW、`ceiling` 棘轮、`wait(0)` 休眠、`philosophers` 30% 退化 | `-Xlog:safepoint` / JFR `JavaMonitorEnter` |
| 第 6 章 | 升级 JDK 27 或排查锁竞争与 RSS 增长时如何做 12 项可量化核验 | NMT `mtObjectMonitor`、JFR 锁事件、通缩间隔校验、火焰图 `SpinPause` 定位 | `jcmd` / `java -Xlog` / `async-profiler` |

---

## 第 1 章 · 结构：8 字节紧凑头、LockStack、OMCache 与三缓存行 ObjectMonitor

### 1.1 `markWord` 最低两位：锁态与类标识彻底解耦

在 JDK 8 至 JDK 14 的经典 HotSpot 设计中，`markWord` 是高度复用的 64 位字段：无锁时存 31 位 `hashCode` 与 4 位分代年龄；偏向锁将高 54 位覆写为 `JavaThread*` 与 `epoch`（令对象一旦计算 `identityHashCode` 即无法偏向）；旧式栈锁 `LM_LEGACY` 把整个 64 位替换为指向线程栈 `BasicLock::_displaced_header` 的指针；重量级锁膨胀后又覆写为带 `0b10` 标记的 `ObjectMonitor*`。

这种「整字覆写」模型与 Project Lilliput 的 8 B 紧凑对象头正面冲突。OpenJDK 27 默认开启 `UseCompactObjectHeaders=true`（JEP 534）[[14]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/globals.hpp)，对象不再拥有独立 4 B `_compressed_klass`，而是将 22 位 `narrowKlass` 嵌入 `markWord` 第 42–63 位[[1]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/oops/markWord.hpp)。并发 GC、JIT 虚分派与反射随时要从偏移 0 B 读出类标识；若加锁或膨胀覆写了整个 `markWord`，读取 `klass` 就不得不解引用线程栈或监视器中的位移头，引发复杂的并发生命周期竞态。

OpenJDK 27 在 `src/hotspot/share/oops/markWord.hpp` 中完成了对象头锁态收口：

```text
OpenJDK 27 默认 64 位紧凑对象头（UseCompactObjectHeaders=true, UseObjectMonitorTable=true）：
+--------------+------------------------+------------+-------+------------+--------+
|   klass: 22  |        hash: 31        | valhalla:4 | age:4 | self-fwd:1 | lock:2 |
| bits 63..42  |      bits 41..11       | bits 10..7 | 6..3  |   bit 2    |  1..0  |
+--------------+------------------------+------------+-------+------------+--------+

最低 2 位 lock_bits（lock_shift = 0）状态编码：
  [header | 00]  locked_value   = 0 ：轻量级快锁（oop 位于持锁线程 LockStack 中）
  [header | 01]  unlocked_value = 1 ：无锁中性态（初始原型头）
  [header | 10]  monitor_value  = 2 ：已膨胀重量级锁（UseObjectMonitorTable=true 时高 62 位原地保留）
  [ptr    | 11]  marked_value   = 3 ：GC 标记 / 转发指针态
```

无论对象处于无锁 `0b01`、轻量锁 `0b00` 还是外置表重量锁 `0b10`，高 62 位（22 位 `klass`、31 位 `hash`、4 位 `valhalla` 预留、4 位 `age`、1 位 `self-fwd`）全程保持原地可读。`Arguments::set_compact_headers_flags()` 在启动期强制绑定两者关系：只要 `UseCompactObjectHeaders` 为 `true`，命令行传入 `-XX:-UseObjectMonitorTable` 会输出告警并强制复位为 `true`；仅在显式关闭紧凑头的诊断模式下，`0b10` 才回退为将 `ObjectMonitor* | 0b10` 写入对象头、中性头存入 `ObjectMonitor::_metadata` 的旧位移模式。

连带收益体现在 `ObjectSynchronizer::FastHashCode()` 上：旧栈锁时代对已加锁对象求 `identityHashCode` 因对象头已被覆写而不得不触发膨胀；在 JDK 27 默认开启 `UseObjectMonitorTable=true` 后，`FastHashCode()` 直接执行 `if (UseObjectMonitorTable || !mark.has_monitor())`，以 CAS 把 31 位 Marsaglia XorShift 哈希原地写入对象头第 11–41 位，既不依赖是否处于轻量锁态，也不会因计算哈希引发锁膨胀[[6]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/synchronizer.cpp)。

### 1.2 每线程 `LockStack`、两槽 `OMCache` 与栈帧 `BasicLock`

轻量锁不再把线程标识或栈指针写进对象头，HotSpot 转而把线程当前持有的轻量锁对象收拢进每个 `JavaThread` 内嵌的定长数组 `LockStack`（`src/hotspot/share/runtime/lockStack.hpp`）[[2]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/lockStack.hpp)：

```cpp
// src/hotspot/share/runtime/lockStack.hpp:42-64, 131-141 (OpenJDK 27)
class LockStack {
 public:
  static const int CAPACITY = 8;
 private:
  uint32_t _top;                             // 相对 JavaThread 基址的字节偏移（4 B + 4 B 填充）
  const uintptr_t _bad_oop_sentinel = badOopVal; // 哨兵值，消除空栈下溢检查（8 B）
  oop _base[CAPACITY];                       // 最多存放 8 个裸 oop 槽位（64 B）
};

class OMCache {
 public:
  static constexpr int CAPACITY = 2;
 private:
  struct OMCacheEntry {
    oop _oop = nullptr;
    ObjectMonitor* _monitor = nullptr;
  } _entries[CAPACITY];                      // 2 槽 MRU 缓存（32 B）
};
```

这段布局包含四处针对 JIT 汇编优化的细节[[3]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/lockStack.inline.hpp)：

- **`_top` 存储相对 `JavaThread*` 的字节偏移**：x86-64 上 `r15_thread` 常驻当前 `JavaThread`。`_top` 初始为 `JavaThread::lock_stack_base_offset()`，C2 汇编只需一次变址寻址 `Address(thread, top, Address::times_1, -oopSize)` 即取栈顶，免去下标乘法与基址加法。
- **`_bad_oop_sentinel` 紧贴 `_base[0]` 前消除空栈分支**：构造函数用 `STATIC_ASSERT` 锁死该哨兵位于 `_base` 前 8 B。空栈时读 `top - oopSize` 命中 `badOopVal`，永不等于任何合法 `oop`，一条比较指令同时完成空栈与非重入判定。
- **同对象重入连续压栈**：再次锁定栈顶同一对象 `o` 时，`LockStack::try_recursive_enter()` 或 C2 汇编无需 CAS 直接再压一个 `o`；退出时若栈顶连续两槽均为 `o`，仅 `_top -= 8` 即完结。单对象在锁栈中最多出现一段连续区（非连续如 `[A, B, A]` 触发膨胀），GC 经 `LockStack::oops_do()` 线性修正移动后的 `oop`。
- **两级监视器缓存接力**：升级为 `ObjectMonitor` 后，线程优先查 2 槽 MRU `OMCache`（32 B），命中时按 `is_being_async_deflated()` 剔除通缩项（PR #29383 在支持 C2 直查外置表后将其由 8 槽缩至 2 槽）；再把 `ObjectMonitor*` 写入栈帧 `BasicLock::_monitor`（`basicLock.hpp` 已移除 `_displaced_header`，仅余此 8 B 缓存指针[[4]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/basicLock.hpp)），使同作用域解锁免查表。

按 64 位对齐核算（见 `calc/10.py`）：`LockStack` 占 80 B，`OMCache` 占 32 B，每条线程的快速锁元数据共 112 B，10,000 条线程总占用不足 1.07 MiB。

![紧凑对象头每线程 LockStack 与两槽 OMCache 布局](assets/10-synchronized-lockstack-objectmonitor/fig-02.svg)

### 1.3 `ObjectMonitor` 216 B 三缓存行布局与统一单链表 `_entry_list`

当竞争超出轻量锁自旋上限，或调用 `Object.wait()` / `notify()` / JNI `MonitorEnter` 时，对象关联一个 C 堆 `ObjectMonitor`（NMT 记入 `mtObjectMonitor`）[[7]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/objectMonitor.hpp)。OpenJDK 27 已完成移除 `_Responsible` 与合并 `_cxq`/`_EntryList` 两轮重构；为隔绝多核 CAS 抢写 `_owner` 引发的缓存行乒乓，结构体禁止虚函数并按 `OM_CACHE_LINE_SIZE = 64` B 插入两段填充：

```text
OpenJDK 27 ObjectMonitor 物理布局（64 位 x86_64 / aarch64，总计 216 B，跨 4 个 64 B 缓存行）：

[Cache Line 0: Offset 0..63 B — 膨胀初始化写入，运行期只读]
  0..7   (8 B) : volatile uintptr_t _metadata     // OMT 模式存 hashCode；非 OMT 存 displaced markWord
  8..15  (8 B) : WeakHandle _object               // 锁对象弱句柄（不阻碍 GC 回收对象）
  16..63 (48 B): DEFINE_PAD_MINUS_SIZE(0, 64, 16)

[Cache Line 1: Offset 64..127 B — 高频原子 CAS 竞争区]
  64..71 (8 B) : int64_t volatile _owner          // 0=NO_OWNER, 1=ANONYMOUS_OWNER, 2=DEFLATER_MARKER, 或 tid
  72..79 (8 B) : volatile uint64_t _previous_owner_tid // JFR JavaMonitorEnter 前任持锁者 ID
  80..127(48 B): DEFINE_PAD_MINUS_SIZE(1, 64, 16)

[Cache Line 2..3: Offset 128..215 B — 队列、重入、自旋与等待集合]
  128..135 (8 B) : ObjectMonitor* _next_om        // 全局 _in_use_list 单链指针
  136..143 (8 B) : volatile intx _recursions      // 重入计数（首次进入为 0）
  144..151 (8 B) : ObjectWaiter* volatile _entry_list      // 统一竞争链头（CAS 压入）
  152..159 (8 B) : ObjectWaiter* volatile _entry_list_tail // 懒构建双向链尾（FIFO 唤醒点）
  160..167 (8 B) : int64_t volatile _succ         // 推定继承人（Heir Presumptive）
  168..171 (4 B) : volatile int _SpinDuration     // 自适应自旋时长，初始 Knob_SpinLimit = 5000
  172..175 (4 B) : int _contentions               // 活跃竞争计数；通缩时置 INT_MIN (< 0)
  176..183 (8 B) : int64_t _unmounted_vthreads    // 队列中已卸载虚拟线程数
  184..191 (8 B) : OopHandle _object_strong       // 类初始化抢占期临时强引用保护
  192..199 (8 B) : ObjectWaiter* volatile _wait_set        // Object.wait() 循环双向等待链
  200..203 (4 B) : volatile int _waiters          // wait_set 等待线程数
  204..207 (4 B) : volatile int _wait_set_lock    // 保护 _wait_set 的轻量自旋锁
  208..211 (4 B) : volatile int _object_strong_lock
  212..215 (4 B) : 尾部 8 B 对齐填充              // sizeof(ObjectMonitor) = 64 + 64 + 88 = 216 B
```

三处现代变更直接决定了线上特征：第一，`_owner` 与 `_succ` 从 `JavaThread*` 改为 64 位整型 `thread_id`，经 `owner_id_from()` 统一承载平台线程与 JEP 491 虚拟线程标识，并保留 `0 / 1 / 2` 三个状态哨兵[[9]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/objectMonitor.inline.hpp)；第二，新竞争者无锁 CAS 压入 `_entry_list` 头部构成单向链，仅持锁者释放或摘链需要尾节点时才跑 `entry_list_build_dll()` 补齐 `_prev` 并缓存 `_entry_list_tail`，免去双队列搬运且令 C2 `fast_unlock` 只需判空一条链表[[8]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/objectMonitor.cpp)；第三，`_object` 为 `WeakHandle`，业务释放对象后 GC 置空弱句柄，通缩线程见 `object_peek() == nullptr` 即可零竞争回收监视器。

![ObjectMonitor 三缓存行隔离与单链表队列结构](assets/10-synchronized-lockstack-objectmonitor/fig-03.svg)

### 1.4 `ObjectMonitorTable`：专为 C2 汇编设计的开放寻址无锁表

早期 JDK 24 采用拉链并发哈希表，导致开启紧凑头运行 Spring PetClinic 时未命中 `OMCache` 就落回 C++ 慢路径。JDK 27（PR #29383）在 `objectMonitorTable.hpp/cpp` 中将其重写为开放寻址无锁表[[10]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/objectMonitorTable.hpp)[[11]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/objectMonitorTable.cpp)：

- **2 的幂次桶数组与 `_prev` 多代链**：每个 `Table` 以缓存行填充隔离 `_capacity_mask`、`Atomic<Table*> _prev`、`_buckets` 与 `_items_count`，启动初始 128 桶（1,024 B）。
- **低 3 个哨兵值编码**：合法 `ObjectMonitor*` 按 8 B 对齐，表项借用 `0 = empty`、`1 = tombstone`（扩容冻结空槽，拦截并发新插落入旧表）、`2 = removed`（已通缩删除，探测越过），并导出 `below_is_special = 3`。C2 汇编一条 `cmpptr(monitor, 3); jb slow_path` 即可剔除全部特殊槽位[[13]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/cpu/x86/c2_MacroAssembler_x86.cpp)。
- **12.5% 低负载扩容阈值**：`_items_count / capacity > 0.125` 时分配双倍新表、CAS 切换全局 `_curr` 并唤醒 `MonitorDeflationThread` 后台迁表，以空间换取 C2 单桶直查高命中率。

---

## 第 2 章 · 时序：从 C2 汇编快路径到匿名膨胀、竞争唤醒与异步通缩

### 2.1 三态流转与 C2 `fast_lock` / `fast_unlock` 汇编快路径

OpenJDK 27 中 `monitorenter` / `monitorexit` 在 C2 编译方法内收口为无锁 `0b01` ↔ 轻量锁 `0b00` → 重量锁 `0b10` → 通缩回 `0b01` 的三态机（仅经验证平衡加解锁的方法生成 `fast_lock`/`fast_unlock`，非平衡代码与 JNI 锁统一走解释器或重量级路径）。

![JDK 27 锁状态机收口为无锁轻量锁与外置监视器三态](assets/10-synchronized-lockstack-objectmonitor/fig-04.svg)

`c2_MacroAssembler_x86.cpp:226-396` 为 x86-64 `monitorenter` 生成的快路径分「轻量快锁」与「外置表内联快锁」两段：

```text
C2_MacroAssembler::fast_lock(obj, box, rax, t, thread) 汇编主干（x86-64, UseObjectMonitorTable=true）：
  1. 清空栈帧缓存：movptr [box + BasicLock::_monitor], 0
  2. 预取对象头与锁栈顶：mark = [obj + 0]; top = [thread + lock_stack_top_offset]
  3. 判膨胀位：testptr mark, 0b10 -> 非零跳 inflated
  4. 判锁栈满：cmpl top, LockStack::end_offset() - 1 -> 大于跳 slow_path
  5. 两指令判重入：cmpptr obj, [thread + top - 8]; je push （空栈命中 _bad_oop_sentinel 恒不等）
  6. 轻量抢锁 CAS（0b01 -> 0b00，高 62 位原地保留）：
       rax = mark | 0b01; mark = mark & ~0b01; lock cmpxchgptr [obj + 0], mark; jne slow_path
  7. 压入 LockStack 并置 ZF=1 返回：[thread + top] = obj; _top += 8

inflated 分支（对象头已带 0b10，零 C++ 切换）：
  8. 展开扫描 2 槽 OMCache：比对 _entries[0..1]._oop == obj，命中跳 monitor_found
  9. 未命中则单桶直查 ObjectMonitorTable：
       hash = ([obj + 0] >> 11) & 0x7FFFFFFF
       monitor = (*_curr)->_buckets[hash & _capacity_mask]
       if (monitor < 3) goto slow_path                  // empty / tombstone / removed
       if (peek_weak(monitor->_object) != obj) goto slow_path // 哈希碰撞，交慢路径线性探测
 10. monitor_found：
       [box + BasicLock::_monitor] = monitor            // 写入栈帧缓存供 fast_unlock 直读
       lock cmpxchg [monitor->_owner], 0 -> thread->_monitor_owner_id
       成功完结；若旧值 == owner_id 则 increment _recursions；否则跳 slow_path
```

对称的 `fast_unlock()`（`c2_MacroAssembler_x86.cpp:430-590`）在轻量路径比对 `obj == LockStack[top-1]` 后弹栈，若新栈顶 `[top-2]` 仍为 `obj` 则零 CAS 完成重入退出；否则省去判膨胀分支直接 CAS `0b00 -> 0b01`，期间被他线程膨胀致失败时跳 `C2FastUnlockStub::push_and_slow_path` 压回 `obj` 再进运行时。膨胀路径从栈帧 `box` 直读 `BasicLock::_monitor`，重入归零后以 Release 写 `_owner = 0`、插 `membar(StoreLoad)` 防线程搁浅，只要 `_entry_list == nullptr || _succ != 0` 即在汇编态直接完结。

### 2.2 匿名膨胀、8 槽溢满与竞争入队唤醒时序

快路径失手后落入 `ObjectSynchronizer::enter()`（`synchronizer.cpp:1789-1847`）。轻量锁的关键并发突破是「无停顿他线程膨胀」：T1 正持对象 O 的轻量锁（`mark = 0b00`，O 在 T1 私有 `LockStack`），竞争者 T2 无需挂起 T1，按四步完成升级与交接：

1. 短临界区指数自旋（`fast_lock_spin_enter`）：T2 执行最多 `FastLockingSpins = 8` 轮指数退避（累计 247 次 `SpinPause()`，每 1,024 步轮询安全点），每轮尝试 CAS `0b01 -> 0b00`；若 T1 数微秒内放锁，T2 直接接手轻量锁免除膨胀。
2. 先装哈希再匿名插表（`inflate_and_enter`）：自旋耗尽后，T2 调用 `FastHashCode()` 确保对象头含非零 31 位哈希，分配 `ObjectMonitor` 并将 `_owner` 置为 `ANONYMOUS_OWNER`（1，使 `is_busy()` 为真、免疫通缩），原子插入 `ObjectMonitorTable` 并挂入 `_in_use_list`，再以 CAS 将对象头低两位由 `0b00` 翻为 `0b10`（若窗口期内 T1 已解锁回 `0b01`，T2 直接翻为 `0b10` 并将 `_owner` 改为自己获锁）。
3. T2 阻塞入队与 T1 退出认领：T2 置 `0b10` 后先短自旋并将自己锁栈中已被标为 `0b10` 的嵌套锁自膨胀，再在 `ObjectMonitor::try_enter_fast()` → `enter_internal()` 自适应自旋失败后，CAS 把 `ObjectWaiter` 压入 `_entry_list` 头部并 `ParkEvent::park()` 阻塞。T1 退出时 `fast_unlock` 失败转入 `ObjectSynchronizer::exit()`，见 `has_anonymous_owner()` 且 `LockStack` 含 O，便 `set_owner_from_anonymous(T1)` 认领所有权，移除连续 `k` 个 O、置 `_recursions = k - 1` 再调用 `monitor->exit(T1)`。
4. 竞争式交接与无效唤醒节流：T1 的 `_recursions` 归零、`_entry_list` 非空且无 `_succ` 时，在持锁下调 `entry_list_tail(T1)`（未缓存尾指针则跑 `entry_list_build_dll()` 补齐 `_prev`），取最老尾节点 `Wakee` 传入 `exit_epilog()`。`exit_epilog()` 不直接过户 `_owner` 也不摘链，而是设 `_succ = Wakee`、Release 置 `_owner = NO_OWNER`、插 `OrderAccess::fence()` 后 `unpark(Wakee)`。T2 苏醒后与闯入线程公平竞争 CAS `_owner`，此即 Dave Dice（USENIX JVM '01）提出的竞争式交接与 `_succ` 无效唤醒节流，用于抑制串行切换引发的护航效应[[27]](https://www.usenix.org/legacy/events/jvm01/full_papers/dice/dice.pdf)。

![线程从 LockStack 匿名膨胀到竞争入队与唤醒的时序](assets/10-synchronized-lockstack-objectmonitor/fig-05.svg)

无竞争下还有两类确定性膨胀：其一是 8 槽锁栈溢满，嵌套获取第 9 层轻量锁时，`ensure_lock_stack_space()` 先膨胀栈中已竞争项，仍满则将最老栈底对象 `lock_stack.bottom()` 自膨胀（记为 `inflate_cause_vm_internal`）腾出槽位[[5]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/synchronizer.hpp)；其二是 `Object.wait()` / `notify()` / `notifyAll()`，`inflate_locked_or_imse()` 先核对 `LockStack`（不持锁直接抛 `IllegalMonitorStateException` 不膨胀），确认后自膨胀并操作 `_wait_set` 循环双向链。`notify()` / `notifyAll()` 仅将节点移至 `_entry_list` 头部，留待通知者 `exit()` 时统一唤醒。

### 2.3 `MonitorDeflationThread` 异步通缩与安全回收协议

JDK 15–16 将空闲 `ObjectMonitor` 通缩移出全局 STW，OpenJDK 27 由单一守护线程 `MonitorDeflationThread`（`NearMaxPriority`）独占执行[[12]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/monitorDeflationThread.cpp)。唤醒遵循三重条件：外置表扩容或诊断显式请求；距上次通缩超 `AsyncDeflationInterval`（250 ms）且活跃占比严格高于 `MonitorUsedDeflationThreshold`（90%）；或距上次通缩超 `GuaranteedAsyncDeflationInterval`（60,000 ms）执行时间保底清理（本轮无进展不递增 `_no_progress_cnt`）。

无 STW 保护下为杜绝 Use-After-Free 与 ABA 覆写，`deflate_idle_monitors()` 按五阶段推进：

```text
ObjectSynchronizer::deflate_idle_monitors() 五阶段安全回收协议（OpenJDK 27）：
  阶段 1（双哨兵竞态标记，单轮上限 MonitorDeflationMax = 1,000,000）：
    遍历 _in_use_list -> 若 is_busy() 为假：
      a) CAS _owner : NO_OWNER(0) -> DEFLATER_MARKER(2)  // 迫使并发竞争者走慢路径
      b) 复检 contentions() == 0 && _waiters == 0
      c) CAS _contentions : 0 -> INT_MIN                 // 通缩不可逆线性化点（失败则还原 _owner）
  阶段 2（先复原对象头，再删外置表项）：
    a) deflate_mark_word(obj)：CAS 将 markWord 低两位由 0b10 复原为 0b01
    b) remove_monitor_entry(monitor)：外置表槽位置 Entry::removed (2)
       // 顺序不可颠倒：先复原 0b01 放行新轻量锁，杜绝删表后 mark=0b10 找不到项或 ABA 误删
  阶段 3（批量摘链与外置表重建）：
    unlink_deflated() 每批最多 MonitorUnlinkBatch = 500 个摘入 delete_list；
    ObjectMonitorTable::rebuild() 分配新 _curr 并迁移活项，旧代数组入 table_delete_list；
    全过程周期轮询安全点，不拖长 TTSP。
  阶段 4（线程局部握手 + GC 线程会合）：
    a) Handshake::execute(&DeflationHandshakeClosure) 逐线程清空所有 JavaThread 的 OMCache；
    b) VM_RendezvousGCThreads 与并发 GC 线程会合一次，确保无 GC 线程仍持有旧监视器引用。
  阶段 5（物理释放）：
    挂 NativeHeapTrimmer::SuspendMark 防 malloc_trim 抖动，delete_monitors + destroy 旧表。
```

阶段 1 与竞争线程的 `ObjectMonitorContentionMark`（RAII 守卫，构造时 `_contentions += 1`、析构时 `- 1`）构成严密互锁：竞争者先加 1 则通缩线程 `cmpxchg(&_contentions, 0, INT_MIN)` 失败回退；通缩线程先写 `INT_MIN` 则竞争者加 1 后结果仍小于 0，`is_being_async_deflated()` 恒为真，引导竞争者清空 `BasicLock` 缓存并退回 `enter()` 重试轻量锁。

![异步通缩经双标记握手与多代建表安全回收监视器](assets/10-synchronized-lockstack-objectmonitor/fig-06.svg)

---

## 第 3 章 · 成本：自旋预算、外置表负载证明、通缩天花板与 C2 锁优化

### 3.1 四代实现对照与 `FastLockingSpins` 自旋预算

将 JDK 6 至今的四代实现并排对照，可见 HotSpot 放弃仅惠及单线程遗留集合（`Vector`/`Hashtable`）的偏向锁，换取消除全局 `RevokeBias` STW、解放 8 B 紧凑头高位、支持虚拟线程卸载以及收口为单一可维护内核。

![四代 synchronized 在头部开销与竞争代价的对照](assets/10-synchronized-lockstack-objectmonitor/fig-07.svg)

在 JDK 27 唯一默认路径下，无竞争轻量加锁退化为一次 L1 命中 CAS（x86-64 约 5–10 ns）加本地压栈，连续重入更是零 CAS。性能敏感带集中在「轻量膨胀前指数自旋」与「监视器自适应自旋」两处。

第一段位于 `fast_lock_spin_enter()`（`synchronizer.cpp:1714-1754`）。参数 `FastLockingSpins` 设为 $`k`$ 时，外层跑 $`i = 0 \dots k-1`$ 共 $`k`$ 轮，第 $`i`$ 轮退避单位 $`2^i`$，按 `log_min_safepoint_check_interval = 10`（1,024 步）切片轮询安全点，内层从 1 到 `min(1024, 2^i) - 1` 执行 `SpinPause()`。精确累计 `SpinPause()` 次数为：

$$
P(k) = \sum_{i=0}^{k-1} \frac{2^i}{\min(1024,\, 2^i)} \cdot \bigl(\min(1024,\, 2^i) - 1\bigr)
$$

由 `calc/10.py` 算得两档对比（按 Skylake+ 微架构单条 `PAUSE` 约 140 周期、3 GHz 下约 40 ns 估算）：

| 配置版本 | `FastLockingSpins` | CAS 次数 | 累计退避单位 | 精确 `SpinPause()` 次数 | 安全点轮询 | 40 ns 估算空转耗时 |
|---|---:|---:|---:|---:|---:|---:|
| 旧版外置表默认（PR #20067） | 13 | 13 | 8,191 | 8,174 | 17 | 326.96 µs |
| JDK 27 校准默认（PR #30988） | 8 | 8 | 255 | 247 | 8 | 9.88 µs |
| 降幅比值（13 vs 8） | 差 5 档 | 1.63× | 32.12× | 33.09× | 2.13× | 33.09× |

13 档空转约 327 µs，远超新外置表插表本身的微秒级成本；下调至 8 档后单次空转压缩至约 9.88 µs（降幅 33.09 倍），既能吸收短临界区瞬时交错，又避免持续争抢下白烧算力。

第二段位于 `ObjectMonitor::try_spin()`（`objectMonitor.cpp:2317-2507`）。每个监视器独立维护 `_SpinDuration`（初始 `Knob_SpinLimit = 5000`）：先跑 `Knob_PreSpin = 10` 次短预自旋（防止 0 成为吸收态），再执行 TATAS 探测，每 256 次检查一次安全点并 `SpinPause()`，遇 `_owner` 易主即停。成功加 `Knob_Bonus = 100`（低于 `Knob_Poverty = 1000` 时先抬至 1,000 再加 100，即直跳 1,100），耗尽失败扣 `Knob_Penalty = 200`。平衡成功概率为：

$$
p^* \cdot 100 - (1 - p^*) \cdot 200 = 0 \implies p^* = \frac{2}{3} \approx 66.67\%
$$

仅当自旋成功率超过 66.67% 时时长才趋向 5,000；长临界区下连续 25 次失败即归零，仅留 10 次预自旋试探，一旦预自旋命中便跃升至 1,100，再经 39 次成功回到上限。

### 3.2 `ObjectMonitorTable` 12.5% 负载阈值、单桶命中率与内存成本

`objectMonitorTable.cpp:598-623` 给出了 `GROW_LOAD_FACTOR = 0.125` 的完整边界证明，选择八分之一阈值由两条硬约束共同决定：

1. C2 汇编单桶直查命中率：`C2_MacroAssembler::fast_lock()` 只读 `hash & _capacity_mask` 对应的唯一主桶，不生成线性探测循环。31 位均匀哈希下，负载因子 $`\alpha = N / C`$ 时主桶无碰撞概率约 $`e^{-\alpha}`$，慢路径成功探测期望步数 $`E[S] = \frac{1}{2}\bigl(1 + \frac{1}{1-\alpha}\bigr)`$。在 $`\alpha = 0.125`$ 处，主桶直中率达 88.25%（期望探测 1.0714 步）；若放宽至 75%，直中率将跌至 47.24%。
2. 多代链式重建永不满表：并发扩容形成容量 $`C_0, 2C_0, \dots, 2^n C_0`$ 的 `_prev` 链，每代至多装入 12.5% 表项；`rebuild()` 迁入新表（容量 $`2^{n+1} C_0`$）时，几何级数总负载严格满足：

$$
\frac{\sum_{j=0}^{n} 0.125 \cdot 2^j C_0}{2^{n+1} C_0} = 0.125 \cdot \frac{2^{n+1} - 1}{2^{n+1}} < 0.25 \quad (25\%)
$$

即便极端并发在同容量重建窗口内再写满一轮，最坏负载也严格低于 50% 并在下轮翻倍回落，从数学上保证始终留有 `empty` 桶终止探测循环。

![外置监视器表以八分之一负载阈值维系单桶直查](assets/10-synchronized-lockstack-objectmonitor/fig-08.svg)

按单表项 8 B 与单 `ObjectMonitor` 216 B，由 `calc/10.py` 算得各规模原生内存与直中率：

| 活跃膨胀监视器 $`N`$ | OMT 容量 $`C`$ | 实际负载率 | OMT 数组 | `ObjectMonitor` 本体 | 合计原生占用 | C2 主桶直中率 | 期望探测步 |
|---:|---:|---:|---:|---:|---:|---:|---:|
| 1,000 | 8,192 | 12.21% | 0.06 MiB | 0.21 MiB | 0.27 MiB | 88.52% | 1.0695 |
| 10,000 | 131,072 | 7.63% | 1.00 MiB | 2.06 MiB | 3.06 MiB | 92.66% | 1.0413 |
| 100,000 | 1,048,576 | 9.54% | 8.00 MiB | 20.60 MiB | 28.60 MiB | 90.90% | 1.0527 |
| 400,000 | 4,194,304 | 9.54% | 32.00 MiB | 82.40 MiB | 114.40 MiB | 90.90% | 1.0527 |
| 1,000,000 | 8,388,608 | 11.92% | 64.00 MiB | 205.99 MiB | 269.99 MiB | 88.76% | 1.0677 |
| 1,600,000 | 16,777,216 | 9.54% | 128.00 MiB | 329.59 MiB | 457.59 MiB | 90.90% | 1.0527 |

常规服务同时活跃膨胀锁仅数千至数万，OMT 仅占 1–3 MiB；一旦出现百万级滞留，OMT 会在本体之上再叠加约 24%–31% 原生占用。

### 3.3 异步通缩天花板与无进展棘轮效应

`monitors_used_above_threshold()`（`synchronizer.cpp:852-902`）用动态天花板衡量阈值通缩：每新增一条线程给 `_in_use_list_ceiling` 加 `AvgMonitorsPerThreadEstimate = 1024`，检查时取 `max(old_ceiling, list_max, monitors_used)`，再用整数除法 `(monitors_used * 100LL) / ceiling` 严格大于 `MonitorUsedDeflationThreshold = 90`（即 91%）才放行通缩。若连续 `NoAsyncDeflationProgressMax = 3` 轮阈值通缩回收 0 个监视器，天花板将永久上调 10%（`int(ceiling * 0.10) + 1`），且高峰过后不会自动回降。

| 平台线程数 $`T`$ | 初始 `ceiling` ($`T \times 1024`$) | 严格 `> 90%` 触发数 | 本体占用 | 叠外置表合计 |
|---:|---:|---:|---:|---:|
| 200 | 204,800 | 186,368 | 0.04 GiB | 0.05 GiB |
| 1,000 | 1,024,000 | 931,840 | 0.19 GiB | 0.25 GiB |
| 2,000 | 2,048,000 | 1,863,680 | 0.37 GiB | 0.50 GiB |
| 5,000 | 5,120,000 | 4,659,200 | 0.94 GiB | 1.44 GiB |
| 13,000 | 13,312,000 | 12,113,920 | 2.44 GiB | 3.44 GiB |

以 2,000 线程为例，初始天花板 2,048,000 经 5 次棘轮升至 3,298,330，10 次达 5,311,998（2.59 倍）。这正是引入 `GuaranteedAsyncDeflationInterval = 60000` ms 的算术根源。

### 3.4 C2 编译期锁消除、嵌套锁消除与锁粗化边界

OpenJDK 27 默认开启三项 C2 编译期锁优化，在进入运行时前便消除大量同步指令：

- **逃逸分析锁消除（`DoEscapeAnalysis` + `EliminateLocks`）**：`ConnectionGraph` 证实锁对象为 `NoEscape`（如局部 `StringBuffer`）时直接删除成对 `LockNode`/`UnlockNode`；逆优化时由 `Deoptimization::relock_objects()` 经 `enter_for()` 补锁。
- **嵌套锁消除（`EliminateNestedLocks`）**：外层已持锁且内联子方法再次锁定同一对象时，静态消除内层全部加解锁。
- **循环展开驱动的锁粗化**：合并相邻同对象加解锁。Aleksey Shipilëv 在 *JVM Anatomy Quark #1* 中通过反汇编证实，C2 不会把锁直接外提到整个循环外（以免大循环独占锁并延迟安全点），而是先循环展开再对展开后的相邻迭代做标准锁粗化，在分摊 CAS 与控制最大持锁时长之间取平衡[[28]](https://shipilev.net/jvm/anatomy-quarks/1-lock-coarsening-for-loops/)。

---

## 第 4 章 · 演进：从 JDK 15 退役偏向锁到 JDK 27 统一内核与虚拟线程协同

### 4.1 十年大扫除：JDK 15 到 JDK 27 的六次收口

2020 至 2026 年间 HotSpot 同步子系统依次完成六次收口：

1. JDK 15（2020）：JEP 374 默认禁用并废弃偏向锁，同期异步通缩移出 STW 安全点。
2. JDK 18（2022）：PR #4522 将 `UseBiasedLocking` 标记为废弃过期前态（obsolete，参数暂留告警）并删除 5,262 行偏向锁实现代码，释放 `markWord` 第 2 位（该参数本身于 JDK 19 彻底过期移除）。
3. JDK 21–23（2023–2024）：PR #10907 在 JDK 21 引入 `LockStack` 轻量锁，JDK 23 补齐栈顶重入（PR #16606）并将 `LM_LIGHTWEIGHT` 正式切换为默认锁模式（PR #17932）；同期 PR #13474 / #13635 落地 60 秒保底通缩与零间隔防护。
4. JDK 24（2025）：JEP 450 实验引入紧凑对象头[[16]](https://openjdk.org/jeps/450)；JEP 491 将 `ObjectMonitor::_owner` 改为 64 位线程 ID，彻底解除 `synchronized` 引起的虚拟线程载体 Pinning[[17]](https://openjdk.org/jeps/491)。
5. JDK 25–26（2025–2026）：PR #23421 将 `_cxq` 与 `_EntryList` 合并为单链表 `_entry_list`；PR #27041 删除 `LockingMode`、`LM_LEGACY` 与 `BasicLock::_displaced_header`。
6. JDK 27（2026）：PR #29383 重写 C2 可直查的开放寻址 `ObjectMonitorTable`，随后默认开启外置表与 JEP 534 8 B 紧凑头，PR #30988 将 `FastLockingSpins` 校准至 8。

### 4.2 与 JEP 491 虚拟线程及 Project Valhalla 的协同边界

OpenJDK 27 已把 JEP 491 编入默认同步器（`Continuation` 栈块复制机制另篇展开，此处看监视器侧协作）：

- **持锁卸载与挂载恢复**：轻量锁集中存放在 `LockStack::_base[0..7]`，虚拟线程在 `synchronized` 块内遇 I/O 卸载载体时，经 `LockStack::move_to_address()` 将最多 8 个 `oop` 存入堆上 `stackChunk`，切至其他载体恢复时由 `move_from_address()` 还原。
- **竞争冻结与防载体饥饿**：虚拟线程竞争 `ObjectMonitor` 时调 `Continuation::try_preempt()` 冻结栈帧，将带 `OopHandle _vthread` 的 `ObjectWaiter` 压入 `_entry_list`、递增 `_unmounted_vthreads` 并归还载体；`exit_epilog()` 选到虚拟线程作 `_succ` 时将其挂入 `_vthread_list_head` 并唤醒 `vthread_unparker` 重新投递调度器。平台线程见到 `has_unmounted_vthreads()` 为真时改用指数递增限时 `park`（上限 1,000 ms），防止载体耗尽导致活锁。
- **值类前置防线**：`markWord` 第 7–10 位为 Project Valhalla 预留 4 bit。JDK 27 提供 `-XX:DiagnoseSyncOnValueBasedClasses=0|1|2`（默认 0 关闭；1 致命退出；2 记录告警并触发 JFR `SyncOnValueBasedClass`），C2 `fast_lock` 检测到对 `Integer`/`Long`/`Optional` 等 `@ValueBased` 包装类加锁即落回慢路径上报。

### 4.3 线上排障决策路径

生产环境中与 `synchronized` 相关的异常主要分为「容器原生 RSS 缓涨（堆内平稳但 `mtObjectMonitor` 爬升）」与「CPU 空烧或尾延迟尖刺」两类。按四层决策树，可借助 NMT、通缩日志、火焰图与 JFR 事件快速分流定位：

![线上锁竞争停顿与监视器原生内存增长的排查树](assets/10-synchronized-lockstack-objectmonitor/fig-09.svg)

---

## 第 5 章 · 典型故障与公开事故：偏向锁 STW、通缩滞留与外置表自旋退化

### 5.1 【公开事故】生产 JDK 8 偏向锁撤销与 Apache Cassandra 禁用实践：单次 RevokeBias 引发 9,456 ms 停顿

- **涉及对象与时间**：Christopher Berner 生产 Java 服务停顿复盘（2015 年 5 月）[[29]](https://cberner.com/2015/05/24/debugging-jvm-safepoint-pauses/) 与 Apache Cassandra 官方配置（`conf/jvm11-server.options`）[[30]](https://github.com/apache/cassandra/blob/trunk/conf/jvm11-server.options)。
- **故障现象**：一项线上 Java 应用出现多秒级全局冻结，而 GC 单次回收仅约 200 ms。开启 `-XX:+PrintGCApplicationStoppedTime -XX:+PrintSafepointStatistics` 后捕获到非 GC 安全点停顿：

```text
vmop                    [threads: total initially_running wait_to_block]
10.526: RevokeBias      [           154                 0             3]

[time: spin block sync cleanup vmop] page_trap_count
[         0  3471 3583     531 5342] 0
```

- **根因拆解**：154 条线程中仅 3 条阻塞进安全点即把 `block` 拖长至 3,471 ms（`sync` 3,583 ms），`RevokeBias` 本身再耗 5,342 ms 叠 531 ms `cleanup`，单次撤销冻结全局达 9.46 秒（`sync + cleanup + vmop = 9,456 ms`，其中 `sync + vmop = 8,925 ms`）。多线程服务端几乎吃不到偏向红利，却反复触发 STW 安全点放大长 TTSP。
- **行业处置**：Apache Cassandra 在官方 `conf/jvm11-server.options` 硬编码 `-XX:-UseBiasedLocking`；OpenJDK 于 JDK 15 默认禁用并在 JDK 18 删除偏向锁。存量 JDK 8/11 高并发节点禁用偏向锁仍是最低成本的止血动作。

### 5.2 【公开事故】OpenJDK 异步通缩上限单调锁定与零间隔陷阱（JDK-8305994 / JDK-8306825）

- **涉及对象与时间**：OpenJDK HotSpot（JDK 11→17 生产迁移，2023 年 4 月，Aleksey Shipilëv 经 PR #13474 与 PR #13635 修复并反移至 JDK 17u / 20u）。
- **故障现象**：多套生产系统升级 JDK 17 后，Java 堆平稳但原生 RSS 单调上涨，NMT 显示增长集中在 `Object Monitors` 且长期不回落。
- **根因拆解**：两重缺陷叠加。其一，JDK 15–16 取消安全点通缩后，回收全靠 `MonitorUsedDeflationThreshold = 90` 相对天花板 `max(T * 1024, list_max, monitors_used)` 的比例；13,000 线程的严格 `> 90%` 触发线高达 12,113,920 个监视器（本体 2.44 GiB），叠加上无进展棘轮只升不降，空闲监视器长期滞留。其二，反移期间暴露 JDK-8306825：将 `GuaranteedAsyncDeflationInterval=0`（或历史遗留的 `GuaranteedSafepointInterval=0`）均会令 `MonitorDeflationThread` 调用 `ml.wait(0)` 无限期休眠，连带瘫痪全部阈值通缩。
- **修复与启示**：PR #13474 引入 `GuaranteedAsyncDeflationInterval = 60000` ms 保底阀；PR #13635 改为在全部大于 0 的间隔中取 `MIN2`，仅全部置 0 时才告警退出通缩线程。

### 5.3 【公开事故】OpenJDK 27 默认开启 ObjectMonitorTable 引发 Philosophers 基准 30% 吞吐退化（JDK-8382311）

- **涉及对象与时间**：OpenJDK 27 开发周期（2026 年 3–4 月，Fredrik Bredberg 经 PR #29383、PR #30331 与 PR #30988 修复）。
- **故障现象**：PR #29383 重写开放寻址 `ObjectMonitorTable` 消除 Spring PetClinic 紧凑头回归，PR #30331 将其设为默认后，Renaissance `philosophers`（高频短临界区竞争）吞吐下跌 30%。
- **根因拆解**：CPU 采样显示大量时间耗在 `fast_lock_spin_enter()` 的 `SpinPause()` 空转。旧拉链并发哈希表膨胀昂贵，经验默认将 `FastLockingSpins` 设为 13（8,174 次 `SpinPause()`，约 327 µs）；开放寻址表压低膨胀与查找代价后，13 档自旋反成纯算力浪费。
- **修复与启示**：PR #30988 将 `FastLockingSpins` 降至 8（247 次 `SpinPause()`，降幅 33.09 倍），30% 退化完全消除。升级 JDK 27 时若从旧环境沿用 `-XX:FastLockingSpins=13`，应一并移除。

### 5.4 【示意】订单网关突发锁膨胀：通缩失灵下的 457.59 MiB 滞留与自旋核耗对比

以下为按机制构造的示意场景，数字为算例（全部由 `calc/10.py` 确定性复算）。

假设某订单库存网关运行在 32 核容器内，配置 2,000 条平台工作线程，业务层按 `orderId` 在本地弱引用缓存里取锁对象执行 `synchronized (orderLock)`。平稳期活跃膨胀锁约 2,000 个；大促流量脉冲期间连续出现 4 轮波峰，每轮有 400,000 个不重复新订单键因并发重试发生锁膨胀（累计 1,600,000 个监视器挂入 `_in_use_list`），波峰结束后对象即变为空闲或被 GC 回收。

- **通缩失灵对照（误将保底间隔置 0 或停留在未修旧版）**：2,000 线程的初始天花板为 $`2000 \times 1024 = 2,048,000`$，严格 `> 90%` 触发线为 1,863,680。第 1 轮波峰产生 400,000 个监视器，原生占用 114.40 MiB（82.40 MiB 本体 + 32.00 MiB 4M 桶 OMT）；4 轮累积至 1,600,000 个（占天花板 78.1%，仍低于 91% 红线），结果 457.59 MiB 原生内存（329.59 MiB 本体 + 128.00 MiB 16M 桶 OMT）在波峰过后长期滞留容器 RSS。
- **OpenJDK 27 默认对照（`GuaranteedAsyncDeflationInterval = 60000` ms）**：波峰结束后 60 秒内保底通缩唤醒，首轮按单轮上限 `MonitorDeflationMax = 1,000,000` 清理前 100 万空闲项并重建外置表，下一周期清净余下 59.8 万项，稳态回落至 2,000 个监视器，原生总占用从 457.59 MiB 降至 0.54 MiB（0.41 MiB 本体 + 0.12 MiB 16K 桶 OMT）。
- **短临界区自旋核耗对比**：若热点商品锁每秒产生 100,000 次 `fast_lock_spin_enter` 自旋失败（按单条 `PAUSE` 40 ns 估算），沿用旧值 `FastLockingSpins = 13`（8,174 次 `SpinPause`）将消耗 $`100,000 \times 8,174 \times 40\text{ ns} = 32.70`$ 个逻辑核，直接打满 32 核容器；而 JDK 27 默认 `FastLockingSpins = 8`（247 次 `SpinPause`）仅耗 0.99 核，释放 31.71 核业务算力。

---

## 第 6 章 · Runbook：synchronized 锁竞争与 ObjectMonitor 治理清单

- [ ] **检查项 1（核对 JDK 27 紧凑头、外置表与自旋默认态）**：执行 `jcmd <pid> VM.flags -all | grep -E 'UseCompactObjectHeaders|UseObjectMonitorTable|FastLockingSpins'`；基线目标为 `UseCompactObjectHeaders=true`、`UseObjectMonitorTable=true`、`FastLockingSpins=8`；若启动脚本残留 `-XX:FastLockingSpins=13` 或已退役的 `-XX:-UseBiasedLocking` / `-XX:LockingMode=*`，清理后回归压测。
- [ ] **检查项 2（审计异步通缩保底间隔防 RSS 滞留）**：执行 `jcmd <pid> VM.flags -all | grep -E 'AsyncDeflationInterval|MonitorUsedDeflationThreshold|AvgMonitorsPerThreadEstimate|MonitorDeflationMax'`；量化阈值：`GuaranteedAsyncDeflationInterval > 0`（默认 60000 ms）且 `AsyncDeflationInterval = 250` ms；发现被误置为 0 时立即恢复默认，杜绝通缩休眠。
- [ ] **检查项 3（追踪 NMT `Object Monitors` 原生内存水位）**：开启 `-XX:NativeMemoryTracking=summary` 并周期执行 `jcmd <pid> VM.native_memory summary.diff | grep -A2 'Object Monitors'`；量化阈值：稳态提交量持续超过 64 MiB 或波峰结束 2 分钟内无下降即属异常，核查是否对海量短命业务键直接做 `synchronized` 膨胀。
- [ ] **检查项 4（动态开启通缩日志核对天花板与建表耗时）**：执行 `jcmd <pid> VM.log output=stdout what=monitorinflation=info`（排查后切回 `off`）；观察 `monitors_used`、`ceiling`、`deflated_count` 与 `Growing/Rebuilding object monitor table`；单轮通缩超 50 ms 或 `ceiling` 因无进展超过 `线程数 × 2048` 时，收窄锁对象基数或调低 `AvgMonitorsPerThreadEstimate`。
- [ ] **检查项 5（JFR 采样锁膨胀与竞争长尾事件）**：执行 `jcmd <pid> JFR.start name=lockcheck settings=profile duration=120s filename=/tmp/lock.jfr`，用 `jfr print --events jdk.JavaMonitorEnter,jdk.JavaMonitorInflate /tmp/lock.jfr` 聚合；量化阈值：单类对象 `JavaMonitorEnter` 总阻塞占采样窗超 5% 或 P99 单次超 20 ms 时，按 `previousOwner` 剔除临界区内 RPC/磁盘 I/O。
- [ ] **检查项 6（`async-profiler` 区分自旋空烧与内核阻塞）**：采集 `asprof -d 60 -e cpu -f /tmp/cpu.html <pid>` 与 `asprof -d 60 -e lock -f /tmp/lock.html <pid>`；量化阈值：CPU 火焰图 `fast_lock_spin_enter` / `SpinPause` 占比超 5% 指向短临界区高频跨核争抢，宜分片锁对象或换无锁原子类；热点在 `ParkEvent::park` 则缩短持锁路径或改 `StampedLock`。
- [ ] **检查项 7（核查高频锁膨胀 `cause` 来源）**：按 `cause` 聚合 JFR `jdk.JavaMonitorInflate`；量化阈值：持续超 1,000 次/秒即属高频；`VM Internal` 占比高说明嵌套同步超 8 层击穿 `LockStack::CAPACITY`，需扁平化锁嵌套；`Monitor Wait`/`Notify` 占比高则评估换用显式 `Condition` 精准唤醒。
- [ ] **检查项 8（预发扫描对值基类与驻留字符串的危险加锁）**：压测环境加 `-XX:+UnlockDiagnosticVMOptions -XX:DiagnoseSyncOnValueBasedClasses=2`，检查日志与 JFR `jdk.SyncOnValueBasedClass` 事件；量化阈值：生产允许 0 条；对 `Integer`/`Long`/`Optional` 或 `String.intern()` 加锁的代码统一改为独立私有 `final Object` 锁字段。
- [ ] **检查项 9（验证 JDK 24–27 虚拟线程下无残余监视器 Pinning）**：过滤 JFR `jdk.VirtualThreadPinned` 事件；JDK 27 中普通 `synchronized` 已不触发 Pinning，事件数大于 0 时核查是否残留 JNI 本地帧、`ObjectLocker` `<clinit>` 类初始化竞争或外部代理拦截，并将阻塞移出本地帧。
- [ ] **检查项 10（存量 JDK 8/11 节点排查偏向锁 `RevokeBias` STW）**：开启 `-Xlog:safepoint=info`（JDK 8 用 `-XX:+PrintSafepointStatistics`）；量化阈值：`RevokeBias`/`BulkRevokeBias` 占安全点总次数超 20% 或单次 `sync + vmop` 超 50 ms 时，立即加 `-XX:-UseBiasedLocking` 并推进升级至 JDK 21/27。
- [ ] **检查项 11（核验热点同步方法是否命中 C2 锁消除）**：预发隔离节点对热点方法运行 `-XX:+UnlockDiagnosticVMOptions -XX:+PrintAssembly`（或 JMH `-prof perfasm`），检查局部锁是否仍生成 `lock cmpxchg`；若因方法体超 `FreqInlineSize=325` 导致局部锁对象逃逸使 `EliminateLocks` 失效，拆分热点方法恢复内联。
- [ ] **检查项 12（建立 `ObjectMonitor` 死锁与阻塞线程池巡检）**：吞吐跌落时执行 `jcmd <pid> Thread.print -l`（虚拟线程用 `jcmd <pid> Thread.dump_to_file -format=json /tmp/threads.json`）；量化阈值：同一监视器地址下 `BLOCKED (on object monitor)` 线程超工作线程池 30% 即触发一级告警，比对持锁者栈顶定位死锁、慢 I/O 或类加载器互锁。

---

## 延伸阅读

- **本书相邻篇目**：
  - [JVM-01｜oop-klass 二分模型与 Compact Object Headers](./01-oop-klass-compact-headers.md)：8 B 紧凑对象头位图与 `narrowKlass` 编码。
  - [JVM-07｜C2 Sea-of-Nodes 与逃逸分析](./07-c2-sea-of-nodes-escape-analysis.md)：`ConnectionGraph` 与 `EliminateLocks` 生效边界。
  - [JVM-09｜JMM、volatile 屏障与伪共享](./09-jmm-happens-before-volatile-varhandle.md)：Acquire/Release 与 `StoreLoad` 硬件屏障语义。
  - [JVM-11｜AQS、Condition 与 StampedLock](./11-aqs-reentrantlock-forkjoinpool.md)：纯 Java 层并发锁与内置监视器选型对照。
  - [JVM-12｜Virtual Threads 与 Continuation](./12-virtual-threads-continuations-pinning.md)：JEP 491 栈块冻结与恢复全流程。
  - [JVM-13｜Safepoint、TTSP 与 Handshake](./13-tlab-allocation-safepoint-handshake.md)：线程局部握手与 TTSP 放大机理。
  - [JVM-20｜JFR 事件引擎](./20-jfr-cooperative-cpu-sampling.md) 与 [JVM-21｜NMT 与八类 OOM](./21-nmt-oom-hs-err-container-limits.md)：`JavaMonitorEnter` 与 `mtObjectMonitor` 观测内核。
- **兄弟书在线对照**：
  - [Go 源码长卷](https://zyaochen.github.io/go-source-scroll/)（Go `sync.Mutex` 正常/饥饿双模式）、[Rust 源码长卷](https://zyaochen.github.io/rust-source-scroll/)（`futex` 零堆分配互斥锁）、[Python 源码长卷](https://zyaochen.github.io/python-source-scroll/)（CPython 3.15 无 GIL `PyMutex` 1 字节锁）、[SRE-Runtime](https://zyaochen.github.io/sre-runtime/) 与 [SRE-System](https://zyaochen.github.io/sre-system/)（OS `futex` 队列与容器 RSS 治理）。

## 参考文献

[1] OpenJDK Project. `src/hotspot/share/oops/markWord.hpp` (OpenJDK 27 `jdk-27.0.1.1-ga`) (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/oops/markWord.hpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/oops/markWord.hpp)

[2] OpenJDK Project. `src/hotspot/share/runtime/lockStack.hpp` (OpenJDK 27 `jdk-27.0.1.1-ga`) (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/lockStack.hpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/lockStack.hpp)

[3] OpenJDK Project. `src/hotspot/share/runtime/lockStack.inline.hpp` (OpenJDK 27 `jdk-27.0.1.1-ga`) (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/lockStack.inline.hpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/lockStack.inline.hpp)

[4] OpenJDK Project. `src/hotspot/share/runtime/basicLock.hpp` (OpenJDK 27 `jdk-27.0.1.1-ga`) (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/basicLock.hpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/basicLock.hpp)

[5] OpenJDK Project. `src/hotspot/share/runtime/synchronizer.hpp` (OpenJDK 27 `jdk-27.0.1.1-ga`) (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/synchronizer.hpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/synchronizer.hpp)

[6] OpenJDK Project. `src/hotspot/share/runtime/synchronizer.cpp` (OpenJDK 27 `jdk-27.0.1.1-ga`) (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/synchronizer.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/synchronizer.cpp)

[7] OpenJDK Project. `src/hotspot/share/runtime/objectMonitor.hpp` (OpenJDK 27 `jdk-27.0.1.1-ga`) (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/objectMonitor.hpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/objectMonitor.hpp)

[8] OpenJDK Project. `src/hotspot/share/runtime/objectMonitor.cpp` (OpenJDK 27 `jdk-27.0.1.1-ga`) (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/objectMonitor.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/objectMonitor.cpp)

[9] OpenJDK Project. `src/hotspot/share/runtime/objectMonitor.inline.hpp` (OpenJDK 27 `jdk-27.0.1.1-ga`) (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/objectMonitor.inline.hpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/objectMonitor.inline.hpp)

[10] OpenJDK Project. `src/hotspot/share/runtime/objectMonitorTable.hpp` (OpenJDK 27 `jdk-27.0.1.1-ga`) (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/objectMonitorTable.hpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/objectMonitorTable.hpp)

[11] OpenJDK Project. `src/hotspot/share/runtime/objectMonitorTable.cpp` (OpenJDK 27 `jdk-27.0.1.1-ga`) (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/objectMonitorTable.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/objectMonitorTable.cpp)

[12] OpenJDK Project. `src/hotspot/share/runtime/monitorDeflationThread.cpp` (OpenJDK 27 `jdk-27.0.1.1-ga`) (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/monitorDeflationThread.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/monitorDeflationThread.cpp)

[13] OpenJDK Project. `src/hotspot/cpu/x86/c2_MacroAssembler_x86.cpp` (OpenJDK 27 `jdk-27.0.1.1-ga`) (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/cpu/x86/c2_MacroAssembler_x86.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/cpu/x86/c2_MacroAssembler_x86.cpp)

[14] OpenJDK Project. `src/hotspot/share/runtime/globals.hpp` (OpenJDK 27 `jdk-27.0.1.1-ga`) (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/globals.hpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/globals.hpp)

[15] Patricio Chilano Mateo, Kenneth Russell. JEP 374: Deprecate and Disable Biased Locking (2020) [https://openjdk.org/jeps/374](https://openjdk.org/jeps/374)

[16] Roman Kennke. JEP 450: Compact Object Headers (Experimental) (2024) [https://openjdk.org/jeps/450](https://openjdk.org/jeps/450)

[17] Patricio Chilano Mateo, Alan Bateman, Ron Pressler. JEP 491: Synchronize Virtual Threads without Pinning (2024) [https://openjdk.org/jeps/491](https://openjdk.org/jeps/491)

[18] Roman Kennke, Stefan Karlsson, Erik Österlund. JEP 534: Compact Object Headers by Default (2026) [https://openjdk.org/jeps/534](https://openjdk.org/jeps/534)

[19] Patricio Chilano Mateo. JDK-8256425: Obsolete Biased Locking in JDK 18 (openjdk/jdk PR #4522) (2021) [https://github.com/openjdk/jdk/pull/4522](https://github.com/openjdk/jdk/pull/4522)

[20] Roman Kennke. JDK-8291555: Implement alternative fast-locking scheme (openjdk/jdk PR #10907) (2023) [https://github.com/openjdk/jdk/pull/10907](https://github.com/openjdk/jdk/pull/10907)

[21] Aleksey Shipilëv. JDK-8305994: Guarantee eventual async monitor deflation (openjdk/jdk PR #13474) (2023) [https://github.com/openjdk/jdk/pull/13474](https://github.com/openjdk/jdk/pull/13474)

[22] Aleksey Shipilëv. JDK-8306825: Monitor deflation might be accidentally disabled by zero intervals (openjdk/jdk PR #13635) (2023) [https://github.com/openjdk/jdk/pull/13635](https://github.com/openjdk/jdk/pull/13635)

[23] Fredrik Bredberg. JDK-8343840: Rewrite the ObjectMonitor lists (openjdk/jdk PR #23421) (2025) [https://github.com/openjdk/jdk/pull/23421](https://github.com/openjdk/jdk/pull/23421)

[24] Fredrik Bredberg. JDK-8365190: Remove LockingMode related code from share (openjdk/jdk PR #27041) (2025) [https://github.com/openjdk/jdk/pull/27041](https://github.com/openjdk/jdk/pull/27041)

[25] Fredrik Bredberg, Anton Artemov, Erik Österlund, Roman Kennke. JDK-8373595: A new ObjectMonitorTable implementation (openjdk/jdk PR #29383) (2026) [https://github.com/openjdk/jdk/pull/29383](https://github.com/openjdk/jdk/pull/29383)

[26] Fredrik Bredberg. JDK-8382311: 30% Performance regression in Philosophers benchmark (openjdk/jdk PR #30988) (2026) [https://github.com/openjdk/jdk/pull/30988](https://github.com/openjdk/jdk/pull/30988)

[27] Dave Dice. Implementing Fast Java Monitors with Relaxed-Locks (USENIX JVM '01) (2001) [https://www.usenix.org/legacy/events/jvm01/full_papers/dice/dice.pdf](https://www.usenix.org/legacy/events/jvm01/full_papers/dice/dice.pdf)

[28] Aleksey Shipilëv. JVM Anatomy Quark #1: Lock Coarsening and Loops (2019) [https://shipilev.net/jvm/anatomy-quarks/1-lock-coarsening-for-loops/](https://shipilev.net/jvm/anatomy-quarks/1-lock-coarsening-for-loops/)

[29] Christopher Berner. Debugging JVM Safepoint Pauses (2015) [https://cberner.com/2015/05/24/debugging-jvm-safepoint-pauses/](https://cberner.com/2015/05/24/debugging-jvm-safepoint-pauses/)

[30] Apache Cassandra. `conf/jvm11-server.options` (`-XX:-UseBiasedLocking`) (2026) [https://github.com/apache/cassandra/blob/trunk/conf/jvm11-server.options](https://github.com/apache/cassandra/blob/trunk/conf/jvm11-server.options)

---

上一篇：[JVM-09｜内存模型、锁与虚拟线程｜Java 内存模型 JMM、volatile 屏障、VarHandle 与伪共享](./09-jmm-happens-before-volatile-varhandle.md) · [目录](./README.md) · 下一篇：[JVM-11｜内存模型、锁与虚拟线程｜AQS 队列同步器、Condition、StampedLock 与 ForkJoinPool 工作窃取](./11-aqs-reentrantlock-forkjoinpool.md)
