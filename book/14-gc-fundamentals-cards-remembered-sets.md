# JVM-14｜内存布局、Safepoint 与垃圾回收｜GC 基础机制：三色标记、写屏障、卡表与引用类型（Reference）

> **一句话**：无论收集器是 Parallel、G1、分代 ZGC 还是 Shenandoah，其并发正确性、跨代扫描边界与弱语义资源释放均立于三色并发标记不变式、`BarrierSet` 拦截层、512 B `CardTable` 与四类 `Reference` 流水线之上；OpenJDK 27（`jdk-27.0.1.1-ga`）经 JEP 363/421/475/522 重构后，已将 G1 x64 写后屏障压至 12 条指令并默认启用条件卡标记。
>
> 🎯 **这篇文档解决什么问题**：拆解 OpenJDK 27（`jdk-27.0.1.1-ga`）一手源码与 x86-64 汇编，回答五个核心问题：并发标记漏标的两条充要条件及 SATB 加 TAMS 取代 CMS 增量更新的原因；512 B 卡表零值标脏与 32 KiB 缓存行伪共享机理及 `-XX:+UseCondCardMark` 收益；四类 `Reference` 经 `InstanceRefKlass`、`DiscoveredList`、`ReferenceProcessor`、`PendingList` 到 `ReferenceHandler` 的完整链路；`SoftRefLRUPolicyMSPerMB=1000` 在小堆与大堆间拉出 16 秒到 13.65 小时的反差；以及 JEP 421 退役 `Finalizer` 后 `Cleaner` 与 `reachabilityFence` 的安全落地。
>
> 使用方式：全文按结构、时序、成本、演进四维展开，所有字段、默认 Flag 与算例均核对 OpenJDK 27（`jdk-27.0.1.1-ga`）源码并配复算脚本；公开资料核对于 2026 年 12 月。

## 导读 · 先给结论

- **结论 1（并发漏标仅两条充要条件，OpenJDK 27 收敛至 SATB 与读屏障）**：仅当「黑指白新增」与「灰到白路径全断」同时成立才会漏标。CMS 写后增量更新因 Remark 重扫脏卡停顿失控，已由 JEP 363 于 JDK 14 移除[[18]](https://openjdk.org/jeps/363)；OpenJDK 27 中 G1 与 Shenandoah 统一采用 SATB 写前屏障加 `G1ConcurrentMark::_top_at_mark_starts`（TAMS）隐式标活新对象，将 Remark 收口为排空残余缓冲。
- **结论 2（512 B 卡表占堆 0.1953%，但单缓存行覆盖 32 KiB 堆极易伪共享）**：`CardTable` 默认 `GCCardSizeInBytes=512`（`card_shift=9`，LP64 可调 128–1024 B），以 `0x00` 标脏复用零寄存器省指令。64 B 缓存行容纳 64 个卡槽（32 KiB 堆）；无条件 `movb $0` 在 64 核热点场景产生 2.86 GiB/s 一致性流量，`-XX:+UseCondCardMark` 先判脏再写可压至 14.65 MiB/s（降幅 200 倍）。OpenJDK 27 全局默认 `UseCondCardMark=false`，但 G1 自动置 `true`[[10]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/g1/g1Arguments.cpp)。
- **结论 3（JEP 522 双卡表将 G1 x64 写后屏障从约 50 条指令压至 12 条）**：JEP 475（JDK 24）将 C2 屏障展开后移至代码发射期[[20]](https://openjdk.org/jeps/475)；JEP 522（JDK 26，PR #23739）以双卡表 Handshake 切换淘汰脏卡队列（DCQ）与 `StoreLoad`，以双表 0.3906% 内存（16 GiB 堆 64.0 MiB）换取引用写密集应用 5–15% 吞吐增益（低写应用最高 5%）[[21]](https://openjdk.org/jeps/522)。
- **结论 4（`SoftReference` 窗口随空闲堆漂移，小堆 16 秒驱逐而大堆滞留 13.65 小时）**：Server VM 默认 `LRUMaxHeapPolicy` 按 `(MaxHeapSize - used_at_last_gc) / 1 MiB * SoftRefLRUPolicyMSPerMB`（默认 1000 ms/MiB）算保留窗口。256 MiB 容器余 16 MiB 时仅留 16.0 s 致反复重建（Quarkus `#38860`）；64 GiB 堆余 48 GiB 时僵尸软引用滞留 49,152 s（13.65 h）。
- **结论 5（`Finalizer` 令对象多活两轮 GC 且共享全局单线程，JEP 421 已终结弃用）**：`ReferenceProcessor` 在 `KeepAliveFinalRefsPhase` 递归标活待终结子树并置 `next = this`，随后由全进程唯一的 `FinalizerThread`（优先级 `MAX_PRIORITY - 2` = 8，低于 `ReferenceHandler` 的 10）串行消费。单次同步 I/O 阻塞（pgjdbc `#1360`）即可在 60 s 堆积 2.93 GiB 引发 OOM。JEP 421 提供 `--finalization=disabled` 并引导迁至 `AutoCloseable` 与 `Cleaner`[[19]](https://openjdk.org/jeps/421)。

全文沿结构、时序、成本、演进四维拆解 HotSpot GC 共享机制，并以三起公开事故、64 核示意算例与 12 条 Runbook 清单收尾。

![GC基础机制演进：从单卡表到双卡表与无终结器](assets/14-gc-fundamentals-cards-remembered-sets/fig-01.svg)

| 章节 | 回答的线上问题 | 核心机制 | 首选工具 |
|---|---|---|---|
| 第 1 章 | 并发标记为何会漏标，卡表与四类引用在内存里如何编码 | 三色抽象、`BarrierSet`、`CardTable`、`Reference` 状态机 | `jcmd VM.flags` / `-Xlog:gc+init` |
| 第 2 章 | 引用赋值前后 CPU 执行哪些汇编，弱引用怎样走完入队全链路 | SATB 写前屏障、TAMS 过滤、`UseCondCardMark`、`ReferenceProcessor` | `-Xlog:gc+ref*=debug` / `PrintAssembly` |
| 第 3 章 | 卡表与 SATB 消耗多少内存与带宽，软引用为何大堆滞留小堆抖动 | 1/512 与 2/512 占比、32 KiB 伪共享、`LRUMaxHeapPolicy`、`ReferencesPerThread` | `jcmd VM.native_memory` / `perf c2c` |
| 第 4 章 | 为何 CMS 与 `Finalizer` 退场，JDK 26/27 G1 写屏障发生了什么剧变 | JEP 363/421/475/522、`--finalization=disabled`、`Cleaner`、`refersTo()` | `jcmd GC.finalizer_info` / JFR |
| 第 5 章 | SATB 安全点漏标、容器软引用抖动、终结器阻塞 OOM 如何发生与定界 | `LoadNode::Pinned`、`BufferRecycler`、`GCLocker`、`socketWrite0` | `jstack` / `jcmd GC.heap_dump` |
| 第 6 章 | 排查写屏障退化、伪共享与引用处理长停顿时如何逐项量化核验 | 12 项可观测指标、JVM Flag 基线与止血阈值 | `jcmd` / `-Xlog:gc*` / `async-profiler` |

---

## 第 1 章 · 结构：三色抽象、BarrierSet、512 B 卡表与 Reference 状态机

HotSpot 全部现代收集器共用两道前提：并发标记期间对象图持续变化，以及分代/分区局部回收需要廉价感知跨区引用。三色抽象、`BarrierSet`、`CardTable` 与 `Reference` 四字段状态机分别对应这四块共享数据结构。

### 1.1 三色标记抽象与并发漏标的两条充要条件

追踪式 GC 从 GC Roots（线程栈帧、JNI 句柄、活跃类加载器、静态字段）出发遍历引用图。Dijkstra 等人在 1978 年提出的三色抽象将对象按遍历进度分为三类：

- **白色（White）**：尚未访问；标记闭合时仍为白即判定不可达并回收。
- **灰色（Grey）**：自身已标活，但子引用字段尚未扫描完毕，驻留在标记栈或位图待扫区。
- **黑色（Black）**：自身与全部直接子引用均已扫描完毕，闭合后不再重扫。

业务线程与标记线程并发修改引用图时，只会出现两类偏差：多标（浮动垃圾，已标黑的对象随后断链，推迟到下轮回收，不损正确性）与漏标（活对象误判为白被回收，导致数据静默损坏或崩溃）。并发标记发生漏标，当且仅当以下两条充要条件同时成立：

- **条件 A（新增黑到白引用）**：业务线程把白色对象 $`W`$ 写入已闭合的黑色对象 $`B`$ 的字段（`B.f = W`）。
- **条件 B（切断灰到白路径）**：业务线程删除了从任意灰色对象 $`G`$ 出发、经零或多个白色对象抵达 $`W`$ 的全部路径（如 `G.g = null`）。

破坏任一条件即可在数学上消除漏标，从而衍生出两条经典写屏障路线：

- **增量更新（Incremental Update）—— 破坏条件 A，维护强三色不变式**：写后屏障拦截 `B.f = W` 新建边，将 `B` 重新染灰（CMS 通过把 `B` 所在老年代卡标脏实现），迫使 Final Remark 重扫脏卡。
- **原始快照（SATB）—— 破坏条件 B，维护弱三色不变式**：Yuasa（1990）提出在标记开始瞬间冻结逻辑快照。每当覆写字段 `G.g = newVal` 时，写前屏障先读出旧值 `pre_val = G.g`（非空）并压入 SATB 队列，确保即便旧路径断开，旧值仍受灰色队列保护；标记开始后新分配的对象由 TAMS 水位界定为天然黑色。

![三色并发标记漏标两条件与两种破坏写屏障](assets/14-gc-fundamentals-cards-remembered-sets/fig-02.svg)

### 1.2 HotSpot `BarrierSet` 与 Access API 分层架构

HotSpot 通过 `BarrierSet`（`src/hotspot/share/gc/shared/barrierSet.hpp`）与模板化 Access API（`oops/access.hpp`）解耦六种收集器的屏障差异[[7]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/shared/barrierSet.hpp)。`BarrierSet` 单例聚合五个后端钩子：`BarrierSetAssembler`（解释器与 Stub）、`BarrierSetC1`、`BarrierSetC2`、`BarrierSetNMethod`（并发代码根扫描）与 `BarrierSetStackChunk`（虚拟线程 Continuation 栈块扫描）。

C++ Runtime 通过带装饰器（`DecoratorSet`）的 `HeapAccess<...>` 表达访问语义：`IN_HEAP` 路由到堆内屏障；`ON_WEAK_OOP_REF` / `ON_PHANTOM_OOP_REF` 指示正在读取弱/虚 `referent` 字段以触发保活读屏障；`AS_NO_KEEPALIVE` 允许 `Reference.refersTo()` 与 `ReferenceProcessor` 零副作用窥视 `referent`；`IS_DEST_UNINITIALIZED` 与 `C2_TIGHTLY_COUPLED_ALLOC` 允许跳过无旧值的新对象写前与初始写后屏障。

在 `CardTableBarrierSet::AccessBarrier`（`cardTableBarrierSet.inline.hpp`）中，堆内引用赋值严格执行 `write_ref_field_pre` → `Raw::oop_store` → `write_ref_field_post` 三步；`oop_atomic_cmpxchg_in_heap` 仅在 CAS 成功（`result == compare_value`）时触发写后屏障；非 `checkcast` 的 `oop_arraycopy_in_heap` 以区间 `write_ref_array` 批量标脏，避免逐元素重复发屏障。

### 1.3 `CardTable` 字节映射、零值标脏与 32 KiB 缓存行扇区

分代与分区收集器执行局部回收时，依靠记忆集定位「老年代指向年轻代」的跨代引用。`CardTable`（`src/hotspot/share/gc/shared/cardTable.hpp` / `cardTable.cpp`）把堆按固定卡页切分，并在 `mtGC` 原生内存中为每张卡分配严格 1 字节（`typedef uint8_t CardValue; STATIC_ASSERT(sizeof(CardValue) == 1);`）[[1]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/shared/cardTable.hpp)[[2]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/shared/cardTable.cpp)。OpenJDK 27 通过 `GCCardSizeInBytes` 动态初始化卡粒度（默认 512 B，`card_shift = 9`，LP64 可调范围 128–1024 B）[[13]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/shared/gc_globals.hpp)，且页对齐约束 `ct_max_alignment_constraint()` 返回 `GCCardSizeInBytes * os::vm_page_size()`（4 KiB 页下为 2 MiB），支持按代边界 `commit`/`uncommit` 虚拟页。

卡表布局内嵌三处微架构优化[[22]](https://shipilev.net/jvm/anatomy-quarks/13-intergenerational-barriers/)：

1. **偏置基址 `_byte_map_base` 省减法**：初始化时预计算 `_byte_map_base = _byte_map - (uintptr_t(low_bound) >> _card_shift)`，运行期任意堆地址 `p` 经一步移位加基址即得卡槽地址 `&_byte_map_base[uintptr_t(p) >> _card_shift]`。
2. **零值标脏（`dirty_card = 0`, `clean_card = 0xFF`）**：源码注释引述 Urs Hölzle（OOPSLA/ECOOP '93）设计——在配备零寄存器的架构（AArch64 `wzr`、RISC-V `x0`）上写入 `0` 直接复用零寄存器省去加载立即数指令；扫描期可用 64 位 `clean_card_row = -1` 一次跳过 8 张干净卡（4 KiB 堆）。
3. **整字节免原子 CAS 但引入 32 KiB 伪共享扇区**：相比 1 bit 位图省去了昂贵的 `lock` 原子置位，但现代 CPU 的 MESI 协议以 64 B 缓存行为最小独占粒度。卡表中 64 个相邻字节共处同一缓存行，对应连续堆空间：

$$
64 \times 512\text{ B} = 32,768\text{ B} = 32\text{ KiB}
$$

两线程修改毫无关联的对象（甚至相距 20 KiB、各自做好了 `@Contended` 填充），只要经过 Full GC 压缩后落进同一 32 KiB 堆扇区，其无条件写后屏障就会反复写入同一条 64 B 卡表缓存行，触发跨核 RFO 缓存行乒乓。在 `CardTableBarrierSetC2::post_barrier()` 中，普通实例采用粗略卡标记（`use_precise = false`，统一标脏对象首地址 `obj` 便于 C2 合并同对象多次写），引用数组与未知偏移则采用精确卡标记（`use_precise = true`，精确标脏被写元素卡）[[4]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/shared/c2/cardTableBarrierSetC2.cpp)。

```text
Java 堆连续 32 KiB 扇区（64 张 512 B 卡） -> 卡表单条 64 B 缓存行：
  Heap:      [ Card 0 | Card 1 (T1写) | Card 2 | Card 3 (T2写) | ... | Card 63 ]
                           |                        |
                           v (addr >> 9)            v (addr >> 9)
  CardTable: [  0xFF  |     0x00      |  0xFF  |     0x00      | ... |  0xFF   ]
             |<------------------ 单条 64 B CPU Cache Line ------------------->|
```

![五一二字节卡表与三十二KiB伪共享缓存行布局](assets/14-gc-fundamentals-cards-remembered-sets/fig-03.svg)

### 1.4 `java.lang.ref.Reference` 四字段与双维度状态机

OpenJDK 27 将 `Reference<T>` 声明为 `sealed class`，仅许可 `SoftReference`、`WeakReference`、`FinalReference`（子类为包私有 `Finalizer`）与 `PhantomReference` 四个子类[[14]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/lang/ref/Reference.java)：

| 引用类型 | 回收时机 | `get()` 行为 | 入队时机 | OpenJDK 27 定位 |
|---|---|---|---|---|
| SoftReference | 仅软可达且超时，或 OOM 前强制清空 | 返回目标并刷新 `timestamp` | `referent` 清零后 | 仅作可容忍抖动的次级缓存；主力用有界缓存 |
| WeakReference | 仅弱可达时下一轮相关 GC 立即清空 | 返回目标（并发标记期触发保活） | `referent` 清零后 | 对象元数据映射（`WeakHashMap` 等） |
| FinalReference | 仅终结可达时先保留子树不清空 | 仅非活跃态包内可取 | 先入 `Finalizer.queue`，跑完下轮再收 | JEP 421 终结弃用，可用 `--finalization=disabled` |
| PhantomReference | 无强/软/弱/终结路径时清零并入队 | 恒返回 `null`（不可复活） | `referent` 清零后 | `java.lang.ref.Cleaner` 与堆外清理底座 |

每个 `Reference` 实例仅凭 `referent`、`volatile queue`、`volatile next` 与 `transient discovered` 四个字段，在零额外包装节点下编码出「GC 生命周期（Active / Pending / Inactive）× 队列状态（Registered / Enqueued / Dequeued / Unregistered）」双维度状态机：

```java
// src/java.base/share/classes/java/lang/ref/Reference.java:156-190 (OpenJDK 27)
private T referent;                        // GC 特殊追踪目标
volatile ReferenceQueue<? super T> queue;  // 注册队列 / ReferenceQueue.ENQUEUED / NULL_QUEUE
volatile Reference next;                   // ReferenceQueue 链表指针（队尾自环 this）
private transient Reference<?> discovered; // GC DiscoveredList 与 VM PendingList 复用链表指针
```

将 `discovered` 与 `next` 拆成两条独立链，使业务线程调用 `ref.enqueue()`（改 `next`）与 GC 维护 `DiscoveredList`/`PendingList`（改 `discovered`）互不踩踏。`FinalReference` 通知期间不能清零 `referent`（`finalize()` 仍需 `this`），故 HotSpot 在 `process_final_keep_alive_work()` 中将其 `next` 设为自环 `this` 标为非活跃，保证 `discover_reference()` 下一轮见 `next != nullptr` 即跳过，从而使每个对象的 `finalize()` 最多由 JVM 触发一次[[11]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/shared/referenceProcessor.cpp)。

---

## 第 2 章 · 时序：SATB 写前屏障、条件卡标记与 ReferenceProcessor 全链路

明确静态布局后，沿执行时间轴拆解引用赋值在 x86-64 汇编层走过的每条指令，以及弱/软/终结/虚引用跨越 C++ 虚拟机与 Java 守护线程的完整流转链路。

### 2.1 SATB 写前屏障、TAMS 水位与双指针过滤时序

G1 进入并发标记周期的 STW 初始标记停顿（Concurrent Start）同步完成两步：一是更新集中存放在 `G1ConcurrentMark` 中的单套数组 `Atomic<HeapWord*>* _top_at_mark_starts`（OpenJDK 27 已淘汰旧书所述的 `prevTAMS`/`nextTAMS` 双套指针与双位图，收敛为单张 `G1CMBitMap` 与单 TAMS 数组），将已有 Region 的 TAMS 设为当前 `r->top()`，新分配 Region 的 TAMS 保持 `r->bottom()`；二是调用 `SATBMarkQueueSet::set_active_all_threads(true, false)` 在安全点内将全局 `_all_active` 与每线程 `SATBMarkQueue::_active` 置为 `true`[[8]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/shared/satbMarkQueue.cpp)[[9]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/g1/g1SATBMarkQueueSet.cpp)。

业务线程恢复后，每次非初始化引用赋值前均先经过 `G1BarrierSetAssembler`（`src/hotspot/cpu/x86/gc/g1/g1BarrierSetAssembler_x86.cpp`）生成的写前屏障[[6]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/cpu/x86/gc/g1/g1BarrierSetAssembler_x86.cpp)：

```text
OpenJDK 27 x86-64 G1 SATB 写前屏障（g1BarrierSetAssembler_x86.cpp:161-212）：
  cmpb  [r15 + satb_mark_queue_active_offset], 0  // 非标记期 1 次比较直接跳走
  je    L_done
  mov   pre_val, [obj]                            // 读出即将被覆写的旧引用
  test  pre_val, pre_val
  je    L_done                                    // 旧值为 null 跳过
  mov   tmp, [r15 + satb_mark_queue_index_offset] // _index 为字节偏移，从 capacity*8 倒序减向 0
  test  tmp, tmp
  jz    L_runtime                                 // index == 0（满缓冲或未分配）入 C++ 慢路径
  sub   tmp, 8
  mov   [r15 + satb_mark_queue_index_offset], tmp
  add   tmp, [r15 + satb_mark_queue_buffer_offset]
  mov   [tmp], pre_val
  jmp   L_done
```

`_index` 从尾部向 0 倒序递减，让满槽检测收敛为单条 `test tmp, tmp; jz`。当 1024 槽（8 KiB，默认 `G1SATBBufferSize = 1*K`）写满触发 `SATBMarkQueueSet::handle_zero_index()` 时，业务线程先原地调用 `filter(queue)` 过滤再决定去留：

1. **TAMS 与位图剪枝（`discard_entry`）**：凡满足 `obj >= top_at_mark_start(region)`（标记后新分配的隐式存活对象、年轻代对象、或急切回收的巨型对象陈旧指针）或 `g1h->is_marked(obj)`（已标活）一律丢弃。
2. **双指针原地压缩（`apply_filter`）**：`src` 由低向高找保留项、`dst` 由高向低找丢弃项原地覆写，结束后 `queue.set_index(dst - buf)`。
3. **60% 阈值决断（`should_enqueue_buffer`）**：按 `G1SATBBufferEnqueueingThresholdPercent = 60`，`enqueue_qty = (1024 * 60) / 100 = 614`，`_buffer_enqueue_threshold = max(1024 - 614, 1) = 410`。仅当 `queue.index() < 410`（过滤后仍剩至少 615 条有效旧值）时，才交换新缓冲并将旧缓冲压入全局无锁栈 `_list`（以 `GlobalCounter::CriticalSection` 防弹出 ABA）；否则原地复用当前缓冲，避免无谓的全局竞争。并发标记线程持续弹出缓冲标活 `< TAMS` 的白对象，直至 STW Remark 排空残余线程缓冲并复位 `_active = false`。

![SATB写前屏障记录旧值并靠TAMS标活新对象](assets/14-gc-fundamentals-cards-remembered-sets/fig-04.svg)

### 2.2 写后卡标记快路径、C2 初始省略与 `UseCondCardMark` 分支

基础 `CardTableBarrierSetAssembler::store_check()`（`cardTableBarrierSetAssembler_x86.cpp:133-179`）将对象地址右移 `card_shift`（9 位）加上 `_byte_map_base`，再根据 `UseCondCardMark` 发射两种形态的写后屏障[[5]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/cpu/x86/gc/shared/cardTableBarrierSetAssembler_x86.cpp)：

```text
OpenJDK 27 x86-64 卡表写后屏障（cardTableBarrierSetAssembler_x86.cpp:133-179）：
  shr    obj, 9                       // 除以 512 B
  mov    rscratch, _byte_map_base

  // UseCondCardMark = false（Serial / Parallel 默认）：无分支 1 条写指令
  movb   [rscratch + obj], 0

  // UseCondCardMark = true（OpenJDK 27 G1 默认）：先以 Shared 态读探查，已脏即跳过写
  cmpb   [rscratch + obj], 0
  je     L_already_dirty
  movb   [rscratch + obj], 0
L_already_dirty:
```

C2 在 `CardTableBarrierSetC2::post_barrier()` 中再做两层裁剪：其一，写入 `null` 常量（`TypePtr::NULL_PTR`）直接省略屏障；其二，开启默认 `ReduceInitialCardMarks` 时，若目标对象是刚在 Eden 分配的新对象（`obj == kit->just_allocated_object(kit->control())`），彻底省略构造函数全部初始化写后屏障。万一大对象走慢路径直接落入老年代，`CardTableBarrierSet::on_slowpath_allocation_exit()` 检测到 `!new_obj->is_typeArray() && !card_table()->is_in_young(new_obj)` 时会立刻调用 `write_region(mr)` 整段补脏，兜底快路径省略的安全性[[3]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/shared/cardTableBarrierSet.cpp)。引用数组 `arraycopy` 则按首尾卡下标做一次紧凑区间标脏，在压缩指针下每 128 个元素才跨一张 512 B 卡。

### 2.3 四类引用全链路：发现、`ReferenceProcessor` 三阶段裁剪到 `ReferenceHandler` 入队

四类非强引用按 Soft → Weak → Final → Phantom 优先级流经四段流水线：

1. **标记期发现（`InstanceRefKlass` → `ReferenceProcessor::discover_reference`）**：扫描 `Reference` 实例时，`InstanceRefKlass::oop_oop_iterate_discovery()` 以 `AS_NO_KEEPALIVE` 读 `referent`。若非空且尚未标活，交由 `discover_reference(obj, rt)` 判定：过滤非活跃 `FinalReference`（`next != nullptr`）与非本轮回收代内的引用（`ReferenceBasedDiscovery`）；若是 `REF_SOFT` 且当前策略返回「未过期」，直接放弃发现并让外层立刻按强引用标活；其余经 CAS 头插进当前工作线程对应的 `DiscoveredList`（主数组共 `4 * _max_num_queues` 条队列）。
2. **并发预清理（`preclean_discovered_references`）**：G1 在进入 STW Remark 前并发剔除已被 `clear()` 或变强可达的节点，压缩 STW 停顿。
3. **STW 三阶段处理与 `PendingList` 交换（`process_discovered_references`）**：先关闭发现并用单调时钟 `os::javaTimeNanos() / NANOSECS_PER_MILLISEC` 推进 `SoftReference.clock`，随后依次执行三大阶段（每阶段前由 `RefProcMTDegreeAdjuster` 调并发度并执行 `balance_queues()` 按 `total_refs / _num_queues + 1` 均衡队列）：
   - **`SoftWeakFinalRefsPhase`（Phase 1）**：移出已活或已清节点；对死掉的 `Soft` 与 `Weak` 立即清零 `referent = null`，末尾通过 `Universe::swap_reference_pending_list()` 原子拼入全局 `PendingList`；对死掉的 `FinalReference` 暂留链表不清空 `referent`。
   - **`KeepAliveFinalRefsPhase`（Phase 2）**：强制启用全部活跃 GC 线程，对残留 `FinalReference` 调用 `make_referent_alive()` 递归标活目标对象及其整棵引用子树，将 `next` 设为自环 `this` 标记非活跃，再 `swap` 进全局 `PendingList`。
   - **`PhantomRefsPhase`（Phase 3）**：在 Phase 2 复活全部终结子树之后裁决虚引用；若目标恰好被某终结器保活则移出链表，仅彻底不可达者清零 `referent` 并交换入 `PendingList`。
4. **守护线程分发（`ReferenceHandler` → `ReferenceQueue`）**：STW 结束后 VM 唤醒等待在 `Heap_lock` 上的高优先级守护线程 `Reference Handler`（`Thread.MAX_PRIORITY`），它通过 native `getAndClearReferencePendingList()` 一次性摘走整条 `PendingList`，逐个清零 `ref.discovered = null` 并调用 `q.enqueue(this)` 通知各队列等待者。若归属 `Finalizer.queue`，再由全局唯一的 `FinalizerThread`（优先级 `MAX_PRIORITY - 2` = 8，低于 `ReferenceHandler` 的 10）串行出队、从全局 `Finalizer.unfinalized` 双向链摘除、执行 `finalize()` 并 `super.clear()`，对象本体与子树直到再下一轮 GC 才真正释出[[16]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/lang/ref/Finalizer.java)。

![四类引用从发现队列经待处理表到入队全链路](assets/14-gc-fundamentals-cards-remembered-sets/fig-05.svg)

### 2.4 `Reference.get()`、`refersTo()` 与 `reachabilityFence()` 的并发标记语义

在 SATB 并发标记期间，调用 `WeakReference.get()` 可能把一个仅剩弱路径的白色对象重新交给黑色对象或线程栈，构成漏标风险。为此 `G1BarrierSetAssembler::load_at()` 对所有带 `ON_WEAK_OOP_REF` / `ON_PHANTOM_OOP_REF` 的加载都在读出后自动追加一次 SATB 写前屏障强行保活。这意味着仅仅为了判断 `ref.get() == target` 调用 `get()` 就会意外延长濒死对象一整轮 GC 的寿命。JDK 16（PR #498）新增 `Reference.refersTo(T obj)`，底层以 `AS_NO_KEEPALIVE` 直接比较指针，既免除 SATB 保活副作用，也支持对 `PhantomReference` 判断 `refersTo(null)`[[23]](https://github.com/openjdk/jdk/pull/498)。

反之，C2 存活分析允许在方法提前读出对象里的原生句柄 `long fd = this.fd` 后不再于安全点保留 `this`，令 `Cleaner` 抢在原生调用完成前释放底层内存造成 UAF。在临界访问末尾以 `try { ... } finally { Reference.reachabilityFence(this); }` 锚定强可达边界，是所有 `Cleaner` 封装类的刚性护栏。

---

## 第 3 章 · 成本：写屏障开销、卡表伪共享、SATB 缓冲与软引用 LRU 模型

GC 底座直接塑造服务的吞吐天花板与尾延迟曲线。以下全部数据由纯标准库脚本 `calc/14.py` 确定性复算。

### 3.1 SATB、Incremental Update 与读屏障的三路权衡

三条并发标记路线在「业务线程访存税」「Remark 停顿」与「浮动垃圾」之间各做取舍：

- **SATB 写前屏障（G1 / Shenandoah）**：非标记期仅 1 次字节比较与预测分支；Remark 仅排空每线程 8 KiB 残余缓冲，停顿与老年代堆规模解耦。代价是标记期断链旧对象与 `>= TAMS` 新分配死亡对象均成为浮动垃圾，需要更充裕的堆余量（如 OpenJDK 27 中 G1 默认 `G1IHOP=45`，旧名 `InitiatingHeapOccupancyPercent` 已在 JDK 27 弃用并作为其别名保留）。
- **Incremental Update 写后屏障（历史 CMS）**：浮动垃圾少于 SATB，但并发写持续弄脏老年代卡表，导致 Remark 重扫脏卡停顿随堆放大至数百毫秒，已随 JEP 363 退场[[18]](https://openjdk.org/jeps/363)。
- **读屏障 / 染色指针（分代 ZGC）**：在读引用快慢路径完成标记与转址自愈，把 STW 压至亚毫秒；代价是 Java 引用读频次远高于写频次（通常 5:1 至 10:1），密集指针追逐场景下读屏障指令密度更高。

![SATB增量更新与读屏障三种并发标记路线对照](assets/14-gc-fundamentals-cards-remembered-sets/fig-06.svg)

### 3.2 卡表原生内存占比、页对齐约束与 JEP 522 双卡表代价

单卡表收集器（Serial / Parallel）元数据占堆 $`1 / \text{GCCardSizeInBytes}`$；OpenJDK 27 中引入 JEP 522 双卡表的 G1 翻倍为 $`2 / \text{GCCardSizeInBytes}`$。按 `calc/14.py` 核算四档卡粒度成本：

| `GCCardSizeInBytes` | `card_shift` | 64 B 缓存行覆盖扇区 | 4 KiB 页对齐粒度 | 单卡表占比 | G1 双卡表占比 | 16 GiB 堆（单/双） | 32 GiB 堆（单/双） | 64 GiB 堆（单/双） |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| 128 B | 7 | 8 KiB | 0.50 MiB | 0.7812% | 1.5625% | 128.0 / 256.0 MiB | 256.0 / 512.0 MiB | 512.0 / 1,024.0 MiB |
| 256 B | 8 | 16 KiB | 1.00 MiB | 0.3906% | 0.7812% | 64.0 / 128.0 MiB | 128.0 / 256.0 MiB | 256.0 / 512.0 MiB |
| 512 B（默认） | 9 | 32 KiB | 2.00 MiB | 0.1953% | 0.3906% | 32.0 / 64.0 MiB | 64.0 / 128.0 MiB | 128.0 / 256.0 MiB |
| 1024 B | 10 | 64 KiB | 4.00 MiB | 0.0977% | 0.1953% | 16.0 / 32.0 MiB | 32.0 / 64.0 MiB | 64.0 / 128.0 MiB |

512 B 恰好落在内存、缓存足迹与扫卡粒度的甜点区：缩至 128 B 虽把伪共享扇区缩到 8 KiB，却令 64 GiB 堆的 G1 双卡表膨胀到 1,024.0 MiB；扩至 1024 B 虽省一半内存，却把伪共享扇区扩至 64 KiB 并令单张脏卡扫描量翻倍。

SATB 缓冲区原生内存同样按线程线性增长（`G1SATBBufferSize = 1024` 槽 × 8 B = 8 KiB/缓冲）：256、500、2,000、10,000 条活跃平台线程的每线程单缓冲峰值依次为 2.00 MiB、3.91 MiB、15.62 MiB、78.12 MiB（`calc/14.py`）。迁移至虚拟线程后，SATB 队列绑定在少量载体 OS 线程上，反而消除了万级线程带来的缓冲区膨胀。

### 3.3 `SoftReference` 的 `LRUMaxHeapPolicy` 公式与两极分化陷阱

查阅 `src/hotspot/share/gc/shared/referencePolicy.cpp` 可见，启用 C2 的 Server VM 在 `ReferenceProcessor::init_statics()` 中默认绑定 `LRUMaxHeapPolicy`[[12]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/shared/referencePolicy.cpp)：

```cpp
// src/hotspot/share/gc/shared/referencePolicy.cpp:41-67 (OpenJDK 27)
bool AbstractLRUReferencePolicy::should_clear_reference(oop p, jlong timestamp_clock) {
  const uint64_t interval = integer_cast<uint64_t>(
      java_subtract(timestamp_clock, java_lang_ref_SoftReference::timestamp(p)));
  return interval > _max_interval;
}
void LRUMaxHeapPolicy::setup() {
  const uint64_t max_heap = (MaxHeapSize - Universe::heap()->used_at_last_gc()) / M;
  set_max_interval(max_heap * integer_cast<uint64_t>(SoftRefLRUPolicyMSPerMB));
}
```

每轮 GC 的软引用保留上限 $`\Delta T_{\max}`$ 严格按上一次 GC 后的剩余最大堆空间乘以 `SoftRefLRUPolicyMSPerMB`（默认 1000 ms/MiB）计算：

$$
\Delta T_{\max}\ (\text{ms}) = \left\lfloor \frac{\text{MaxHeapSize} - \text{used\_at\_last\_gc}}{1,048,576} \right\rfloor \times \text{SoftRefLRUPolicyMSPerMB}
$$

`SoftReference.get()` 仅在命中时用全局 `clock` 刷新实例 `timestamp`[[15]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/lang/ref/SoftReference.java)。同一份默认 1000 ms/MiB 参数在不同堆规模下呈现极端两极分化（`calc/14.py`）：

| 堆与空闲场景 | 空闲空间 | 默认 1000 ms/MiB | 调优 50 ms/MiB | 调优 1 ms/MiB | 0 ms/MiB |
|---|---:|---:|---:|---:|---:|
| 256 MiB 容器小堆（已用 240 MiB） | 16 MiB | 16.0 s | 0.8 s | 0.016 s | 立即清 |
| 2 GiB 堆（已用 1 GiB） | 1,024 MiB | 17.1 min（1,024 s） | 51.2 s | 1.024 s | 立即清 |
| 8 GiB 堆（已用 4 GiB） | 4,096 MiB | 1.14 h（4,096 s） | 3.41 min | 4.096 s | 立即清 |
| 16 GiB 堆（已用 4 GiB） | 12,288 MiB | 3.41 h（12,288 s） | 10.24 min | 12.288 s | 立即清 |
| 64 GiB 堆（已用 16 GiB） | 49,152 MiB | 13.65 h（49,152 s） | 40.96 min | 49.152 s | 立即清 |

大堆下（16–64 GiB）冷数据滞留 3.41 至 13.65 小时并晋升老年代，直到堆近满载时成片清空触发雪崩重建；小堆容器（256 MiB 余 16 MiB）保留窗口缩至 16.0 s，线程稍空闲即清掉复用缓冲池并反复重分配。盲目设为 0 则令任何跨 GC 未命中的软引用立即清空，易引发第三方缓存抖动。

![软引用LRU窗口随空闲堆从十六秒延至十三小时](assets/14-gc-fundamentals-cards-remembered-sets/fig-07.svg)

### 3.4 `ReferenceProcessor` 自适应并发度与 `Finalizer` 滞留放大

OpenJDK 27 已在 `arguments.cpp:548` 中将旧参数 `ParallelRefProcEnabled` 正式淘汰（JDK 26 deprecated、JDK 27 obsolete），多线程引用处理默认启用并由 `RefProcMTDegreeAdjuster::ergo_proc_thread_count()` 按 `ReferencesPerThread = 1000` 自动调度线程数：

$$
W_{\text{ergo}} = \min\!\left(1 + \left\lfloor \frac{N_{\text{refs}}}{\text{ReferencesPerThread}} \right\rfloor,\ W_{\max},\ N_{\text{CPU}}\right)
$$

在 16 核 / 8 GC 线程节点上（`calc/14.py`）：发现 500 条引用仅启 1 线程避免同步空转，1,000 条启 2 线程（均衡每队 501 条），3,500 条启 4 线程（每队 876 条），10,000 与 100,000 条拉满 8 线程（每队 1,251 与 12,501 条）；而 `KeepAliveFinalRefsPhase` 因单个待终结对象可能牵连整棵大子树，`use_max_threads()` 无论数量多少一律拉满全部活跃 GC 线程。

`Finalizer` 的综合成本呈三阶放大：构造期慢路径分配 `Finalizer` 节点并争抢全局锁 `Finalizer.lock` 插入 `unfinalized` 双向强链（破坏标量替换）；回收期至少跨两轮 GC（首轮 Phase 2 保活极易晋升老年代）；阻塞期一旦 `FinalizerThread` 卡死，按每秒泄漏 200 个各留 256 KiB 的连接对象算（`calc/14.py`），10 s 积压 500.0 MiB（2,000 个），30 s 达 1.46 GiB，60 s 达 2.93 GiB（12,000 个），120 s 达 5.86 GiB（24,000 个），直接打穿堆上限。

---

## 第 4 章 · 演进：从 CMS 退场、Finalizer 退役到 JEP 475 / JEP 522 重构

从 JDK 8 到 JDK 27，HotSpot 围绕「降写屏障开销、消单点串行停顿、清历史包袱」完成了三次底座换代。

### 4.1 增量更新随 CMS 退场，并发标记收敛为两翼

CMS 依靠写后增量更新与老年代空闲链表原地清除，面临三道难以调和的结构瓶颈：老年代并发脏卡导致 Remark 停顿失控；老年代碎片与浮动垃圾触发 Concurrent Mode Failure 退化为长达数十秒的单线程 Serial Old Full GC；代码与现代 `BarrierSet` 高度割裂。JEP 291（JDK 9）弃用后，JEP 363（JDK 14）正式删除 `gc/cms` 目录并淘汰 `-XX:+UseConcMarkSweepGC`[[18]](https://openjdk.org/jeps/363)。HotSpot 并发标记由此收敛为 SATB（G1 / Shenandoah）与染色指针读屏障（分代 ZGC）两翼。

### 4.2 JEP 475 延迟展开与 JEP 522 双卡表：把 G1 写后屏障压至 12 条指令

JDK 25 之前，G1 相比 Parallel 存在 10–15% 吞吐缺口，根源在于单卡表架构下业务线程与后台并发精炼线程存在逐条写竞争。每次跨 Region 赋值都需要执行约 50 条 x86-64 指令的写后屏障（PR #23739 原始伪码）[[25]](https://github.com/openjdk/jdk/pull/23739)：

```text
JDK 25 之前 G1 单卡表写后屏障（约 50 条 x86-64 指令）：
  if ((@x.a ^ y) >> RegionShift == 0) goto done;  // 1. 同 Region 过滤
  if (y == null) goto done;                        // 2. null 过滤
  if (card(@x.a) == young_card) goto done;         // 3. 年轻代过滤
  StoreLoad;                                       // 4. 刷 Store Buffer 硬件同步（最昂贵）
  if (card(@x.a) == dirty_card) goto done;         // 5. 重复脏卡过滤
  *card(@x.a) = dirty_card;                        // 6. 标脏
  enqueue(card(@x.a)) into thread_local_dcq;       // 7. 入每线程脏卡队列 DCQ
  if (dcq full) call runtime slow path;            // 8. 满队交全局 DCQS
```

OpenJDK 以两步连续重构拆除了这道吞吐墙：

1. **JEP 475（JDK 24）延迟屏障展开**[[20]](https://openjdk.org/jeps/475)：C2 优化前期只保留轻量屏障标记节点，直到机器码发射前夕再展开具体指令，消除了早期展开带来的 10–20% C2 编译开销。
2. **JEP 522（JDK 26，PR #23739）双卡表消同步**[[21]](https://openjdk.org/jeps/522)[[25]](https://github.com/openjdk/jdk/pull/23739)：引入第二张卡表实现读写物理隔离——业务线程无同步写「活跃卡表」，精炼线程只读「精炼卡表」，切换时机由轻量 Thread-Local Handshake 原子更新 `G1ThreadLocalData::card_table_base_offset()`。此举直接删除每线程 DCQ、全局 DCQS 与昂贵的 `StoreLoad`，将 G1 x86-64 写后屏障由约 50 条指令压减至 12 条，为引用写密集应用带来 5–15% 吞吐增益（低写应用最高 5%），同时 `g1Arguments.cpp:75-77` 默认对 G1 启用 `UseCondCardMark=true` 抑制伪共享与重复精炼。

可调卡尺寸与大 Region 组合也暴露过微妙边界。2026 年 9 月的 **JDK-8392820（PR #32998）** 发现：`g1RemSet.cpp` 的 `G1ClearCardTableTask::do_work()` 计算每线程认领步长 `num_cards_per_worker / (uint)G1HeapRegion::CardsPerRegion` 时，在 `-XX:G1HeapRegionSize=256m/512m` 叠加 `-XX:GCCardSizeInBytes=128` 组合下整数截断为 0，导致 STW 清理卡表进入死循环永久挂死并打满 CPU；该缺陷在 `jdk-27.0.1.1-ga` 源码（`g1RemSet.cpp:216`）中仍未合入补丁，已在 JDK 28 主线以 `MAX2(..., 1)` 修复[[26]](https://github.com/openjdk/jdk/pull/32998)。

### 4.3 JEP 421 终结器退役、`Cleaner` 安全范式与虚拟线程适配

JEP 421（JDK 18）将 `Object.finalize()` 与标准库终结器全部标为 `forRemoval=true` 并新增 `--finalization=disabled`。核对 OpenJDK 27 源码，传入该参数后 `InstanceKlass::_finalization_enabled` 置为 `false`，类加载不打 `has_finalizer` 标志且 `FinalizerThread` 根本不启动。

外部原生资源的标准替代路线是确定性作用域走 `try-with-resources`（`AutoCloseable`），防漏关兜底走 `java.lang.ref.Cleaner`[[17]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/lang/ref/Cleaner.java)。`Cleaner` 基于 `PhantomReference`（`CleanerImpl.PhantomCleanableRef`），彻底杜绝对象复活、支持 `close()` 时调用 `cleanable.clean()` 幂等注销且可按子系统隔离清理线程。编码守则有二：清理 `Runnable` 封装为独立 `static class` 绝不隐式捕获外层 `this`（避免自保环泄漏），并在原生句柄访问末尾配 `Reference.reachabilityFence(this)`：

```java
public final class NativeBufferHandle implements AutoCloseable {
    private static final Cleaner CLEANER = Cleaner.create();

    private static final class State implements Runnable { // static 内部类，绝不捕获外层 this
        private long address;
        State(long address) { this.address = address; }
        @Override
        public void run() {
            long addr = this.address;
            if (addr != 0L) { this.address = 0L; freeNativeMemory(addr); }
        }
    }

    private final State state;
    private final Cleaner.Cleanable cleanable;

    public NativeBufferHandle(long size) {
        this.state = new State(allocateNativeMemory(size));
        this.cleanable = CLEANER.register(this, this.state);
    }

    public byte readByte(long offset) {
        try {
            return readNativeByte(state.address + offset);
        } finally {
            Reference.reachabilityFence(this); // 防止 C2 提前释放 this 触发 Cleaner
        }
    }

    @Override
    public void close() { cleanable.clean(); } // 确定性释放并立即注销 PhantomReference
}
```

此外，OpenJDK 27 在 `ReferenceQueue.java:155-169` 的 `poll()` 同步块外专门包了一层 `ContinuationSupport.pinIfSupported()` / `unpinIfSupported()`，避免 JEP 491 放开虚拟线程 `synchronized` 卸载后，虚拟线程与正在轮询同一队列的载体线程发生死锁。

![释放外部资源与缓存时引用类型选型决策树](assets/14-gc-fundamentals-cards-remembered-sets/fig-08.svg)

---

## 第 5 章 · 典型故障与公开事故：SATB 安全点漏标、软引用抖动与终结器阻塞 OOM

以下三起公开事故均取自一手开源 Issue / PR，分别击中 SATB 写前屏障、软引用策略与终结器线程三条主轴；末尾附一例按机制构造的 64 核定量推演。

### 5.1 【公开事故】OpenJDK HotSpot（JDK-8242115）：C2 未锚定 SATB 旧值加载致安全点割裂写前屏障

- **项目与一手证据**：OpenJDK HotSpot（JDK-8242115，PR `#10517`，2022 年 9 月）[[24]](https://github.com/openjdk/jdk/pull/10517)。
- **故障现象**：在 G1 并发标记高压运行下，C2 编译代码出现对象图损坏或存活对象误回收崩溃，根因位于 C2 SATB 写前屏障缺乏安全点隔离保证。
- **源码级根因**：SATB 正确性要求「检测 `satb_mark_queue.is_active()`」「加载字段旧值 `pre_val`（或 `Reference.referent`）」与「入队旧值并完成赋值」之间不可插入安全点或触发逆优化的 Java 调用。查阅 PR `#10517` 补丁可见，`G1BarrierSetC2::pre_barrier()` 加载旧值与 `G1BarrierSetC2::load_at_resolved()` 读取弱/虚引用 `referent` 时均未给加载节点打上 `LoadNode::Pinned`。C2 在 Sea-of-Nodes 调度与全局代码移动中可将旧值加载漂移到安全点之前；若恰好在该安全点开启并发标记或触发栈遍历/逆优化，被提前读进寄存器的白色旧值将绕过 SATB 队列记录，打破弱三色不变式引发漏标。
- **修复与启示**：PR `#10517` 实现并应用了 `LoadNode::Pinned`，将 G1 SATB 旧值加载与弱/虚引用 `referent` 加载全部钉死在当前控制依赖上，并在后端加入校验器断言两者间无安全点（CAS intrinsic 例外）。这说明并发 GC 正确性高度依赖 JIT 维护屏障控制流，线上遭遇罕见并发 GC 崩溃时应优先对齐 OpenJDK 27 维护补丁。

### 5.2 【公开事故】Quarkus / FasterXML Jackson（`quarkus#38860` / `adoptium-support#1096`）：容器小堆下 `SoftReference<BufferRecycler>` 反复淘汰与 `GCLocker` 违约 OOM

- **项目与一手证据**：Quarkus（`quarkusio/quarkus#38860`，2024 年 2 月）[[27]](https://github.com/quarkusio/quarkus/issues/38860) 与 Eclipse Adoptium（`adoptium/adoptium-support#1096`，2024 年 5 月）[[28]](https://github.com/adoptium/adoptium-support/issues/1096)。
- **故障现象**：一方面，Quarkus 在 TechEmpower JSON 基准与容器部署火焰图中捕捉到 Jackson 默认 `ThreadLocal<SoftReference<BufferRecycler>>` 池被意外频繁清空并重分配大数组，拖慢运行时吞吐与内存带宽。另一方面，Adoptium `#1096` 跨 OpenJDK 8、11、17、21 复现出：当线程并发进入 JNI 临界区撞破 `-XX:GCLockerRetryAllocationCount`（日志报 `Retried waiting for GCLocker too often allocating 524290 words`）时，除 ZGC 与 Shenandoah 外的分代收集器会在**未清空可回收 `SoftReference` 之前直接抛出 `OutOfMemoryError: Java heap space`**，打破了 `SoftReference` Javadoc 关于 OOM 前必先全清的经典契约。
- **根因与启示**：容器环境下剩余可用堆仅数十 MiB，套用 `LRUMaxHeapPolicy` 公式后，即便默认 `SoftRefLRUPolicyMSPerMB=1000`，保留窗口也会缩到数十秒，导致本意省分配的 `BufferRecycler` 反复被清并重建；而在大堆与热部署应用（如 WebSphere 场景）中，同一套软引用池又因余堆充裕长时间不释放而滞留类加载器与数百 MiB `char[][]`。工程上应优先选用显式有界池（如 Jackson 2.16+ 可插拔 `RecyclerPool` 或 Caffeine）替代 `SoftReference` 主力缓存，并在存在 JNI 临界区的服务中警惕 `GCLocker` 跳过软引用清理直接 OOM 的边界。

### 5.3 【公开事故】PostgreSQL JDBC（`pgjdbc#1360` / PR `#2847`）：`PgConnection.finalize()` 同步网络写阻塞单线程 `Finalizer` 致生产 Tomcat 堆 OOM

- **项目与一手证据**：PostgreSQL JDBC（`pgjdbc/pgjdbc#1360`，2018–2023；修复 PR `#2817` 与 `#2847`）[[29]](https://github.com/pgjdbc/pgjdbc/issues/1360)[[30]](https://github.com/pgjdbc/pgjdbc/pull/2847)。
- **故障现象**：运行于 Tomcat 8.5 / 9.0（pgjdbc 42.2.2，JDK 9.0.4）的生产服务偶发堆内存耗尽触发 OOM。线程转储定位到全 JVM 唯一的 `Finalizer` 守护线程死卡在同步网络写帧中：

```text
// pgjdbc/pgjdbc#1360 真实生产线程转储节选（JDK 9.0.4, pgjdbc 42.2.2）：
Finalizer - priority:8 - state:RUNNABLE
  at java.net.SocketOutputStream.socketWrite0(Native Method)
  at java.net.BufferedOutputStream.flush(BufferedOutputStream.java:142)
  at org.postgresql.core.PGStream.flush(PGStream.java:514)
  at org.postgresql.core.QueryExecutorBase.close(QueryExecutorBase.java:136)
  at org.postgresql.jdbc.PgConnection.close(PgConnection.java:659)
  at org.postgresql.jdbc.PgConnection.finalize(PgConnection.java:881)
  at java.lang.ref.Finalizer.runFinalizer(Finalizer.java:102)
  at java.lang.ref.Finalizer$FinalizerThread.run(Finalizer.java:217)
```

- **根因与修复**：废弃未关闭的 `PgConnection` 经 `ReferenceProcessor` Phase 2 保活后进入全局唯一 `Finalizer.queue`。恰逢数据库网络短暂失联或防火墙静默断链，`PgConnection.finalize()` 调用 `close()` 试图刷写终止报文，导致全进程唯一的 `FinalizerThread`（`priority:8`）无限阻塞在 `socketWrite0`。此后进程中全部可终结对象被强锚定在 `Finalizer.unfinalized` 与 `Finalizer.queue` 上持续晋升老年代直至堆 OOM。pgjdbc 在 2023 年先以 PR `#2817` 剥离保留对象图，再于 PR `#2847`（42.6.0）彻底移除 `Object.finalize()`，全面迁移至基于 `PhantomReference` 的 `LazyCleaner` 独立清理线程。

![单线程终结器阻塞引发未决队列连锁内存滞留](assets/14-gc-fundamentals-cards-remembered-sets/fig-09.svg)

### 5.4 【示意】64 核高并发引用写与 16 GiB 堆软引用滞留推演

以下为按机制构造的示意场景，数字为算例（复算自 `calc/14.py`）。设某 64 核节点运行 16 GiB 堆的订单撮合中间件（默认 512 B 卡表与 C2 Server VM）：

1. **卡表伪共享与条件标脏对比**：64 线程每秒各执行 5,000,000 次堆内引用写（合计 320,000,000 writes/s）。老年代压缩后多个分片状态落入同一 32 KiB 堆扇区，15% 写入（48,000,000 writes/s）击中同一条 64 B 卡表缓存行，且 99.5% 写入面对的是已脏卡。默认无条件标脏（`-XX:-UseCondCardMark`）下，每秒 48,000,000 次 RFO 写失效制造 2.86 GiB/s 一致性流量；开启 `-XX:+UseCondCardMark`（OpenJDK 27 中 G1 默认开启）后，99.5% 在 `cmpb` 阶段以 `Shared` 状态本地命中跳过，写分支仅剩 240,000 次/秒，一致性流量降至 14.65 MiB/s（降幅 200.0 倍）。
2. **大堆软引用滞留叠加**：该节点 16 GiB 堆常驻 4 GiB、空闲 12 GiB（12,288 MiB），旧代码用 `SoftReference` 缓存在途路由快照。默认 `SoftRefLRUPolicyMSPerMB=1000` 算出过期窗口为 12,288,000 ms（3.41 小时），过期快照不断晋升老年代使单轮发现软引用突破 100,000 条（拉满 8 线程、每队列均衡 12,501 条），拖长 STW Remark 的引用处理子阶段。下调至 50 ms/MiB（窗口缩至 10.24 分钟）或 1 ms/MiB（12.29 秒）并逐步替换为有界缓存后，老年代滞留与 Remark 毛刺同步收敛。

---

## 第 6 章 · Runbook：GC 写屏障、卡表与引用类型 12 项生产核验清单

排查线上 GC 引用停顿、多核写吞吐停滞、老年代异常滞留或原生资源泄漏时，逐项执行以下 12 条量化检查：

- [ ] **核验收集器、卡大小与 `UseCondCardMark` 生效态**：执行 `jcmd <pid> VM.flags`，确认 `GCCardSizeInBytes=512` 与 `UseCondCardMark`（OpenJDK 27 G1 默认 `true`，Parallel/Serial 默认 `false`）；32 核以上 Parallel 写密集服务遇跨核争抢时对 `-XX:+UseCondCardMark` 做 A/B 压测，改卡粒度前核查与 `G1HeapRegionSize` 的步长兼容性（规避 JDK-8392820 挂死风险）。
- [ ] **采集 `gc+ref*=debug` 拆解 STW 引用处理子阶段**：配置 `-Xlog:gc+ref*=debug:file=gc-ref.log:time,uptime,level,tags` 或运行时执行 `jcmd <pid> VM.log`；单次 GC 的 `Reference Processing` 超过 15 ms 或占当次停顿 20% 以上时，定位 `Soft`/`Weak`/`Final`/`Phantom` 与 `Balance queues` 哪个子阶段占主导。
- [ ] **监控单轮发现的四类引用数量级**：读取 `gc+ref=debug` 中的发现计数；单轮 `SoftRef + WeakRef` 持续高于 50,000 条伴随停顿上升，或 `FinalRef` 长期高于 1,000 条时，用 `jcmd <pid> GC.heap_dump` 按引用子类聚合定位上游泄漏源。
- [ ] **核查 `Finalizer` 队列直方图与线程堆栈**：执行 `jcmd <pid> GC.finalizer_info` 与 `jcmd <pid> Thread.print`；任一类待终结实例超过 5,000 个，或连续 3 次间隔 5 秒采样显示 `Finalizer` 线程卡在同一 I/O 或锁帧上，立即排查未关闭资源并升级无 `finalize()` 版本驱动。
- [ ] **在预发与 CI 启用 `--finalization=disabled` 体检**：按 JEP 421 在测试环境追加 `--finalization=disabled` 并采集 JFR `jdk.FinalizerStatistics` 事件；凡有活跃终结注册的自研类改写为 `AutoCloseable` + `Cleaner`（静态 `State`），第三方库排期升级。
- [ ] **按堆规模校准 `SoftRefLRUPolicyMSPerMB` 与缓存选型**：计算 `free_at_last_gc (MiB) * SoftRefLRUPolicyMSPerMB`；`>= 8 GiB` 大堆窗口超过 30 分钟且老年代软引用占比超 15% 时下调至 10–50（避免置 0 引发瞬清抖动）；`<= 1 GiB` 容器小堆火焰图见软引用池反复重建时，改用显式有界池（如 Jackson `RecyclerPool` / Caffeine）。
- [ ] **清理已淘汰的 `ParallelRefProcEnabled` 并校验 `ReferencesPerThread`**：升级 OpenJDK 27 前从启动脚本移除已 obsolete 的 `-XX:+ParallelRefProcEnabled`，确认 `-XX:ReferencesPerThread` 保持默认 1000（若需微调至 500 提早拉满并行度，因该参数在 OpenJDK 27 中属实验选项，必须配合 `-XX:+UnlockExperimentalVMOptions` 生效）。
- [ ] **检查 `Reference Handler` 线程阻塞态**：在 `jcmd <pid> Thread.print` 中核实 `Reference Handler` 未长期处于 `BLOCKED` 等待某个业务 `ReferenceQueue.lock`；若命中，立即将业务 `poll()` 与耗时回调解耦，防连带卡死全进程 `Cleaner` 通知。
- [ ] **用 `perf c2c` 定位卡表 32 KiB 扇区伪共享**：在 Linux 灰度节点运行 `perf c2c record -F 60000 -p <pid> -- sleep 30` 与 `perf c2c report`；若 `HITM` 热点落入 `jcmd <pid> VM.native_memory detail` 列出的 `Card Table` 区间或字段写后的 `movb $0x0`，确认 `+UseCondCardMark` 开启并拆分高频共享写容器。
- [ ] **对标 NMT `mtGC` 核算卡表与 SATB 缓冲基线**：运行 `jcmd <pid> VM.native_memory summary` 核对 `GC` 分类；G1 双卡表应接近堆的 0.3906%、每千条活跃平台线程 SATB 缓冲约 7.81 MiB，长期超出预期 200 MiB 以上时排查标记栈溢出或线程数失控。
- [ ] **代码审查 `refersTo()` 替换与 `Cleaner` 防自保环**：将 `WeakReference.get() ==` / `!= null` 的纯判定替换为 `ref.refersTo(...)` 以免并发标记期误触 SATB 保活；核查全部 `Cleaner.register` 回调为独立 `static class` 且临界读取方法末尾配有 `Reference.reachabilityFence(this)`。
- [ ] **告警监控 SATB 溢出与 `GCLocker` 重试超限**：采集 `-Xlog:gc+marking=info,gc+alloc=warning`；遇 `Mark Stack Overflow` / `Concurrent Mark Abort` 调大 `-XX:MarkStackSize`（默认 4 MiB）；遇 `Retried waiting for GCLocker too often` 立即排查 JNI 临界区（大数组压缩等），防范未清 `SoftReference` 即抛 OOM 的边界故障。

---

## 延伸阅读

- **本书相邻篇目**：
  - [JVM-13｜内存布局、Safepoint 与垃圾回收｜TLAB 指针碰撞、TTSP 停顿根因与线程局部 Handshake](./13-tlab-allocation-safepoint-handshake.md)：衔接分配快路径、安全点轮询页与 JEP 522 双卡表切换所依赖的 Thread-Local Handshake。
  - [JVM-15｜内存布局、Safepoint 与垃圾回收｜G1 GC 内核：Region、RSet、并发标记、巨型对象与 Mixed GC 调优](./15-g1-gc-regions-rset-mixed-evacuation.md)：承接本篇卡表与 SATB 底座，拆解 G1 三阶记忆集、双卡表精炼与巨型对象急切回收。
  - [JVM-16｜内存布局、Safepoint 与垃圾回收｜分代 ZGC：染色指针、读/写屏障自愈与亚毫秒停顿边界](./16-generational-zgc-colored-pointers.md) 与 [JVM-17｜内存布局、Safepoint 与垃圾回收｜Shenandoah 并发整理、Parallel GC 吞吐极限与生产 GC 选型矩阵](./17-shenandoah-parallel-gc-selection.md)：对照染色指针读屏障与 Load Reference Barrier 路线。
  - [JVM-18｜堆外内存、I/O 与跨语言边界｜DirectByteBuffer、Cleaner 回收、NIO Selector/epoll 与堆外泄漏治理](./18-direct-memory-nio-epoll-io.md)：沿着本篇 `PhantomReference` 与 `Cleaner` 链路展开堆外内存回收实战。
- **兄弟书在线阅读**：
  - [Go 源码长卷](https://zyaochen.github.io/go-source-scroll/)：对照 Go 1.26.1 混合写屏障消除栈重扫的并行演进。
  - [Python 源码长卷](https://zyaochen.github.io/python-source-scroll/)：对照 CPython 引用计数加分代循环回收器与 HotSpot 追踪式 GC 的分叉。
  - [SRE-Runtime](https://zyaochen.github.io/sre-runtime/) 与 [SRE-System](https://zyaochen.github.io/sre-system/)：深入 MESI 缓存一致性、`perf c2c` 伪共享诊断与运行时尾延迟治理。

---

## 参考文献

[1] OpenJDK 27 (`jdk-27.0.1.1-ga`). `cardTable.hpp` (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/shared/cardTable.hpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/shared/cardTable.hpp)

[2] OpenJDK 27 (`jdk-27.0.1.1-ga`). `cardTable.cpp` (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/shared/cardTable.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/shared/cardTable.cpp)

[3] OpenJDK 27 (`jdk-27.0.1.1-ga`). `cardTableBarrierSet.cpp` (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/shared/cardTableBarrierSet.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/shared/cardTableBarrierSet.cpp)

[4] OpenJDK 27 (`jdk-27.0.1.1-ga`). `cardTableBarrierSetC2.cpp` (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/shared/c2/cardTableBarrierSetC2.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/shared/c2/cardTableBarrierSetC2.cpp)

[5] OpenJDK 27 (`jdk-27.0.1.1-ga`). `cardTableBarrierSetAssembler_x86.cpp` (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/cpu/x86/gc/shared/cardTableBarrierSetAssembler_x86.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/cpu/x86/gc/shared/cardTableBarrierSetAssembler_x86.cpp)

[6] OpenJDK 27 (`jdk-27.0.1.1-ga`). `g1BarrierSetAssembler_x86.cpp` (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/cpu/x86/gc/g1/g1BarrierSetAssembler_x86.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/cpu/x86/gc/g1/g1BarrierSetAssembler_x86.cpp)

[7] OpenJDK 27 (`jdk-27.0.1.1-ga`). `barrierSet.hpp` (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/shared/barrierSet.hpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/shared/barrierSet.hpp)

[8] OpenJDK 27 (`jdk-27.0.1.1-ga`). `satbMarkQueue.cpp` (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/shared/satbMarkQueue.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/shared/satbMarkQueue.cpp)

[9] OpenJDK 27 (`jdk-27.0.1.1-ga`). `g1SATBMarkQueueSet.cpp` (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/g1/g1SATBMarkQueueSet.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/g1/g1SATBMarkQueueSet.cpp)

[10] OpenJDK 27 (`jdk-27.0.1.1-ga`). `g1Arguments.cpp` (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/g1/g1Arguments.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/g1/g1Arguments.cpp)

[11] OpenJDK 27 (`jdk-27.0.1.1-ga`). `referenceProcessor.cpp` (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/shared/referenceProcessor.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/shared/referenceProcessor.cpp)

[12] OpenJDK 27 (`jdk-27.0.1.1-ga`). `referencePolicy.cpp` (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/shared/referencePolicy.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/shared/referencePolicy.cpp)

[13] OpenJDK 27 (`jdk-27.0.1.1-ga`). `gc_globals.hpp` (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/shared/gc_globals.hpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/shared/gc_globals.hpp)

[14] OpenJDK 27 (`jdk-27.0.1.1-ga`). `Reference.java` (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/lang/ref/Reference.java](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/lang/ref/Reference.java)

[15] OpenJDK 27 (`jdk-27.0.1.1-ga`). `SoftReference.java` (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/lang/ref/SoftReference.java](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/lang/ref/SoftReference.java)

[16] OpenJDK 27 (`jdk-27.0.1.1-ga`). `Finalizer.java` (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/lang/ref/Finalizer.java](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/lang/ref/Finalizer.java)

[17] OpenJDK 27 (`jdk-27.0.1.1-ga`). `Cleaner.java` (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/lang/ref/Cleaner.java](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/lang/ref/Cleaner.java)

[18] OpenJDK. JEP 363: Remove CMS GC (2020) [https://openjdk.org/jeps/363](https://openjdk.org/jeps/363)

[19] OpenJDK. JEP 421: Deprecate Finalization for Removal (2022) [https://openjdk.org/jeps/421](https://openjdk.org/jeps/421)

[20] Roberto Castañeda Lozano & Erik Österlund. JEP 475: Late Barrier Expansion for G1 (2025) [https://openjdk.org/jeps/475](https://openjdk.org/jeps/475)

[21] Ivan Walulya & Thomas Schatzl. JEP 522: G1 GC: Improve Throughput by Reducing Synchronization (2026) [https://openjdk.org/jeps/522](https://openjdk.org/jeps/522)

[22] Aleksey Shipilëv. JVM Anatomy Quark #13: Intergenerational Barriers (2017) [https://shipilev.net/jvm/anatomy-quarks/13-intergenerational-barriers/](https://shipilev.net/jvm/anatomy-quarks/13-intergenerational-barriers/)

[23] Kim Barrett / OpenJDK. PR #498: Add Reference::refersTo predicate (2020) [https://github.com/openjdk/jdk/pull/498](https://github.com/openjdk/jdk/pull/498)

[24] Igor Veresov / OpenJDK. PR #10517: C2 SATB barriers are not safepoint-safe (2022) [https://github.com/openjdk/jdk/pull/10517](https://github.com/openjdk/jdk/pull/10517)

[25] Thomas Schatzl / OpenJDK. PR #23739: Implement JEP 522 G1 dual card table (2025) [https://github.com/openjdk/jdk/pull/23739](https://github.com/openjdk/jdk/pull/23739)

[26] Thomas Schatzl / OpenJDK. PR #32998: G1 card table clearing hangs in STW pause (2026) [https://github.com/openjdk/jdk/pull/32998](https://github.com/openjdk/jdk/pull/32998)

[27] Francesco Nigro / Quarkus. Issue #38860: Jackson thread local pool Soft references (2024) [https://github.com/quarkusio/quarkus/issues/38860](https://github.com/quarkusio/quarkus/issues/38860)

[28] Devin Smith / Eclipse Adoptium. Issue #1096: SoftReferences not cleared before OOME (2024) [https://github.com/adoptium/adoptium-support/issues/1096](https://github.com/adoptium/adoptium-support/issues/1096)

[29] PostgreSQL JDBC. Issue #1360: Finalizer thread causes application run out of heap (2018) [https://github.com/pgjdbc/pgjdbc/issues/1360](https://github.com/pgjdbc/pgjdbc/issues/1360)

[30] Vladimir Sitnikov / PostgreSQL JDBC. PR #2847: use PhantomReferences instead of finalize (2023) [https://github.com/pgjdbc/pgjdbc/pull/2847](https://github.com/pgjdbc/pgjdbc/pull/2847)

---

上一篇：[JVM-13｜内存布局、Safepoint 与垃圾回收｜TLAB 指针碰撞、TTSP 停顿根因与线程局部 Handshake](./13-tlab-allocation-safepoint-handshake.md) · [目录](./README.md) · 下一篇：[JVM-15｜内存布局、Safepoint 与垃圾回收｜G1 GC 内核：Region、RSet、并发标记、巨型对象与 Mixed GC 调优](./15-g1-gc-regions-rset-mixed-evacuation.md)
