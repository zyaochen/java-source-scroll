# JVM-17｜内存布局、Safepoint 与垃圾回收｜Shenandoah 并发整理、Parallel GC 吞吐极限与生产 GC 选型矩阵

> **一句话**：并发低延迟收集器并不局限于染色指针路线——OpenJDK 27（`jdk-27.0.1.1-ga`）中，Shenandoah 2.0 借 Load Reference Barrier（LRB）强不变式与复用对象头 `markWord` 转发指针，兼容 32 位压缩指针与 8 B 紧凑对象头并以 JEP 521 转正分代模式；Parallel GC 凭单卡表与 512 KiB 并行压缩守住 99% 吞吐上限；Serial GC 以 0.33% 元数据守住小堆底线；JEP 523 全环境默认 G1 落地后，生产选型需在五大收集器间显式量化裁决。
>
> 🎯 **这篇文档解决什么问题**：基于 OpenJDK 27（`jdk-27.0.1.1-ga`）一手源码、x86-64 汇编与复算模型，拆解 Shenandoah 对象头转发与无锁自转发、分代 Shenandoah（`-XX:ShenandoahGCMode=generational`）双卡表与退化 Duff 设备、Parallel GC 高吞吐机制与缩容 Full GC 陷阱、Serial/Epsilon 在 JEP 523 后的定位，以及五大收集器量化选型矩阵与 12 条 Runbook 清单。
>
> 使用方式：全文沿结构、时序、成本、演进四维展开，所有常量、默认 Flag 与算例均核对 OpenJDK 27 源码；公开资料核对于 2026 年 12 月。

## 导读 · 先给结论

- **结论 1（Shenandoah 2.0 借 2 指令快路径 LRB 加复用 `markWord` 兼容压缩指针与 8 B 紧凑头）**：OpenJDK 27 摒弃每对象 8 B Brooks 字，直接用 CAS 将 64 位转发指针写入 `from-space` 对象头 `markWord`（低 2 位置 marked=11），在默认 `UseCompactObjectHeaders=true` 下追踪 `fwd->mark().klass()` 还原 22 位 `narrowKlass`，并强制 `UseObjectMonitorTable=true` 守护 bit 2 自转发位 `self_fwd`。稳态堆下 x86-64 LRB 快路径仅执行 `testb` 与 `jz` 两条指令。
- **结论 2（JEP 521 正式转正分代 Shenandoah，但默认模式仍是单代 `satb`）**：经 JEP 404 与 JEP 521，OpenJDK 27 无实验开关即可启用 `-XX:ShenandoahGCMode=generational`。分代模式以双卡表切换、年龄普查与原地晋升（使用率 >30% 且垃圾率 <25%）吸收突发分配，将 32 GiB 堆 4.0 GiB/s 突发的峰值需求从单代 33.20 GiB（缺口 1.20 GiB 退化）压至 17.80 GiB（余量 14.20 GiB）；但默认值仍为 `"satb"`，生产需显式配置。
- **结论 3（<=32 GiB 低延迟容器里，压缩指针让 Shenandoah 比 ZGC 少占 25–40% 活集）**：OpenJDK 27 分代 ZGC 强制关闭 `UseCompressedOops`（引用 8 B），Shenandoah 保留 4 B 压缩指针。5,000 万个 4 引用 DTO 在 Shenandoah（40 B）占 1,907.3 MiB，在 ZGC（56 B）膨胀至 2,670.3 MiB（ZGC 相对膨胀 +40.0%，Shenandoah 相对节省 28.6%）；5,000 万个 `HashMap$Node`（24 B 对比 40 B）ZGC 相对膨胀 66.7%，Shenandoah 相对节省 40.0%。
- **结论 4（Parallel GC 守住 99% 吞吐上限，但紧缩自适应策略易引爆 Full GC）**：Parallel GC 默认 `GCTimeRatio=99`（GC 占比上限 1.00%，对照 JDK 27 G1 默认 `GCTimeRatio=24` 即 4.00%），仅留单卡表写后屏障与 512 KiB 影子块并行压缩，在批算与编译中快于 G1 10–30%；但 Eden 缩容误判（JDK-8377561）或紧缩堆遇大块分配（Keycloak `#29033`）会触发连续 Full GC 风暴。
- **结论 5（JEP 523 终结容器静默回退 Serial GC，紧凑小堆需显式锁定）**：OpenJDK 27 落实 JEP 523，取消 2 CPU / 1,792 MiB 判定并全环境默认选 G1。Serial GC 原生 `mtGC` 仅占堆 0.33%（512 MiB 堆仅 1.67 MiB），<=2 GiB 紧凑容器需显式 `-XX:+UseSerialGC` 守住 RSS；Epsilon GC（JEP 318）以零屏障充当压测标尺。

![HotSpot 收集器演进：并发分代与全环境默认 G1](assets/17-shenandoah-parallel-gc-selection/fig-01.svg)

| 章节 | 回答的线上问题 | 核心机制 | 首选工具 |
|---|---|---|---|
| 第 1 章 | Shenandoah 如何零额外对象头字并发转移，Parallel/Serial/Epsilon 如何布局 | `markWord` 转发与 `self_fwd`、十态堆区、双卡表、`PSOldGen`/`PSYoungGen` | `jcmd VM.flags` / `-Xlog:gc+init` |
| 第 2 章 | LRB 汇编快路径、并发周期、退化 Duff 设备与 512 KiB 平行压缩如何推进 | x86-64 LRB、`ShenandoahConcurrentGC`、`ShenandoahDegenGC`、`PSParallelCompact` | `-Xlog:gc+phases*=info` / `PrintAssembly` |
| 第 3 章 | 五大收集器原生 `mtGC`、压缩指针与 `GCTimeRatio` 成本差距多大 | 1/32 位图、双卡表 2/512、40 B vs 56 B 活集、8 TiB `FullGCForwarding` | `jcmd VM.native_memory` / `calc/17.py` |
| 第 4 章 | JEP 521 与 JEP 523 如何改写五大收集器生产选型矩阵 | JEP 189/318/379/404/521/523、<=32 GiB 分代 Shenandoah vs ZGC 决策树 | `jcmd GC.heap_info` / JFR |
| 第 5 章 | 退化死循环、浮动垃圾误升 Full GC、Eden 缩容误判与 Argon2 风暴如何止血 | `full_gc_count()`、`CONSECUTIVE_BAD_DEGEN_PROGRESS_THRESHOLD`、`should_alloc_in_eden` | `-Xlog:gc*` / `jstat -gcutil` |
| 第 6 章 | 上线或切换 GC 前如何按 12 条量化指标核验配置、退化率与内存安全垫 | 12 项可观测检查点、JVM Flag 基线与 24 小时灰度回滚门禁 | `jcmd` / `async-profiler` / Prometheus |

---

## 第 1 章 · 结构：Shenandoah 对象头转发、十态堆区与 Parallel/Serial/Epsilon 极简布局

并发整理的核心矛盾在于：GC 将活对象从 `from-space` 拷到 `to-space` 期间，业务线程仍在读写，写入旧副本便会丢数据。分代 ZGC 在 64 位指针低 16 位染色并把转发表移出对象；Shenandoah 保持普通指针以兼容 32 位压缩指针，把转发地址编码在对象头 `markWord`，并通过 Load Reference Barrier（LRB）保证所有加载到栈帧与寄存器的引用指向权威 `to-space` 副本。Parallel、Serial 与 Epsilon 则放弃并发移动，把全部空间与指令预算留给极简分代与零读屏障。

### 1.1 复用对象头 `markWord` 存转发指针：兼顾 CompressedOops 与 8 B 紧凑对象头

早期 Shenandoah 1.0（JDK 12 JEP 189[[20]](https://openjdk.org/jeps/189)）为每个对象前置 8 B Brooks 指针字，使小对象密集堆膨胀 16–25%，且需在 `if_acmpeq`/`if_acmpne` 引用比较处插入解引用屏障。Shenandoah 2.0（JEP 379[[21]](https://openjdk.org/jeps/379)）移除 Brooks 字，直接复用对象头首字 `markWord` 存转发指针[[3]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/shenandoah/shenandoahForwarding.inline.hpp)。OpenJDK 27 进一步将其适配至默认开启的 8 B 紧凑对象头（`UseCompactObjectHeaders=true`）与无锁自转发协议，`oops/markWord.hpp`（LP64）按位排布如下：

| 位区间 | 位宽 | 源码常量 | 常态对象（COH 开启） | 并发转发态（marked=11） | 转移 OOM 自转发态 |
|---|---|---|---|---|---|
| bit 0..1 | 2 bit | `lock_bits` / `lock_shift=0` | 00 轻量锁 / 01 无锁 / 10 监视器 | 置为 11（`marked_value=3`） | 保留原锁位 |
| bit 2 | 1 bit | `self_fwd_bits` / `self_fwd_shift=2` | 0（未自转发） | 目标地址低位（8 B 对齐为 0） | 置为 1（`self_fwd_bit_in_place`） |
| bit 3..6 | 4 bit | `age_bits` / `age_shift=3` | 分代年龄（0..15） | 目标地址位 | 保留原年龄 |
| bit 7..10 | 4 bit | `valhalla_reserved_bits` | Valhalla 保留位 | 目标地址位 | 保留 |
| bit 11..41 | 31 bit | `hash_bits` / `hash_shift=11` | 惰性 `identityHashCode` | 目标地址位 | 保留原哈希 |
| bit 42..63 | 22 bit | `klass_bits` / `klass_shift=42` | 22 位 `narrowKlass` | 目标地址高位 | 保留原 `narrowKlass` |

在 `ShenandoahForwarding::try_update_forwardee(oop obj, oop update)` 中，线程先将 `obj` 拷贝至 `to-space` 副本 `update`，再执行保守内存序 CAS 把 `markWord::encode_pointer_as_mark(update)` 写入旧对象头：

```cpp
// src/hotspot/share/gc/shenandoah/shenandoahForwarding.inline.hpp (OpenJDK 27)
inline oop ShenandoahForwarding::try_update_forwardee(oop obj, oop update) {
  markWord old_mark = obj->mark();
  if (old_mark.is_marked()) {
    return cast_to_oop(old_mark.clear_lock_bits().to_pointer());
  }
  if (old_mark.is_self_forwarded()) {
    return obj;
  }
  markWord new_mark = markWord::encode_pointer_as_mark(update);
  markWord prev_mark = obj->cas_set_mark(new_mark, old_mark, memory_order_conservative);
  if (prev_mark == old_mark) {
    return update;
  }
  if (prev_mark.is_marked()) {
    return cast_to_oop(prev_mark.clear_lock_bits().to_pointer());
  }
  return obj; // prev_mark.is_self_forwarded()
}
```

竞速拷贝仅胜者发布副本，败者读取 `prev_mark` 拿到权威地址并回滚本地 GCLAB。OpenJDK 27 同步打通三处协同边界：

1. **紧凑头找回 `narrowKlass`**：全字写入转发指针会临时覆写旧对象高 22 位 `narrowKlass`，但 `to-space` 副本在 CAS 前已保留完整 `markWord`，`ShenandoahForwarding::klass()` 在紧凑头开启且 `is_marked()` 时追踪 `fwd->mark().klass()` 还原类型与尺寸。
2. **STW Full GC 40 位相对编码**：`FullGCForwarding`[[19]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/shared/fullGCForwarding.hpp) 为 Serial、Parallel、G1 与 Shenandoah 的 Full GC 保留高 22 位 `narrowKlass`，用低 40 位字偏移 `(fwd - _heap_base) >> 3` 存压缩新址，8 B 对齐下支持 $`2^{40} \times 8\text{ B} = 8\text{ TiB}`$ 堆上限；超过 8 TiB 自动关闭紧凑对象头。
3. **强制 `UseObjectMonitorTable=true` 守护 `self_fwd`**：`ShenandoahArguments::initialize()`[[6]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/shenandoah/shenandoahArguments.cpp) 强制将膨胀监视器外置哈希表（手动关闭则拒绝启动），避免锁指针覆写 `age` 与 bit 2 `self_fwd`。由此 `ShenandoahHeap::try_evacuate_object()`[[1]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/shenandoah/shenandoahHeap.cpp) 在转移 OOM 时无需旧阻塞式 `EvacOOM` 协议，直接 `try_forward_to_self()` 置 `self_fwd=1` 并标 `_has_self_forwards`，直到退化或 Full GC 入口由 `un_self_forward_cset_regions()` 统一清零。

![Shenandoah 复用对象头存转发指针与自转发位](assets/17-shenandoah-parallel-gc-selection/fig-02.svg)

### 1.2 Shenandoah 堆区划分、十态状态机与分代双卡表架构

Shenandoah 将整堆切为等大 `ShenandoahHeapRegion`。OpenJDK 27 按 `ShenandoahTargetNumRegions=2048`[[5]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/shenandoah/shenandoah_globals.hpp) 计算 `max_heap_size / 2048`，夹紧在 `[256 KiB, 32 MiB]` 并向下取 2 的幂次。与 G1 超过 50% Region 即判巨型不同，Shenandoah 仅在对象严格大于 100% 单区时才分配连续 Humongous；最大 TLAB 封顶于 `min(RegionSize, max(RegionSize / 32, 256 KiB))`，初始 `TLABSize` 默认 `max(RegionSize / 256, 32 KiB)`。

每个堆区受十态机 `RegionState` 与 `ShenandoahHeapLock` 约束：空闲态分 `_empty_uncommitted` 与 `_empty_committed`，当 `ShenandoahUncommit=true`（`-Xms < -Xmx`）且空闲超 `ShenandoahUncommitDelay=300,000 ms`（5 分钟），`ShenandoahUncommitThread` 将堆区与对应位图切片归还 OS；活跃态含 `_regular`、`_cset`、`_pinned`（JNI 临界区）、`_pinned_cset`（转移失败后遇 Pin，退化见之直升 Full GC）及巨型三态 `_humongous_start`/`_humongous_cont`/`_pinned_humongous_start`；纯垃圾或转移完成后的 CSet 进入 `_trash` 异步回收。仅常规未 Pin 堆区可进 CSet，且 `ShenandoahCollectionSet` 用 1 字节/区的偏置表 `_biased_cset_map = _cset_map - (heap_base >> region_shift)` 加速 LRB 判定并天然过滤 `null`。

![Shenandoah 堆区状态与退化升级 Full GC 路径](assets/17-shenandoah-parallel-gc-selection/fig-03.svg)

在分代模式（`-XX:ShenandoahGCMode=generational`）下，`ShenandoahGenerationalHeap`[[4]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/shenandoah/shenandoahGenerationalHeap.cpp) 以每区 1 B `_affiliations`（`FREE`/`YOUNG`/`OLD`）逻辑划代，并叠加四项核心机制：

1. **双卡表记忆集（`ShenandoahCardTable`）**：自动开启 `ShenandoahCardBarrier=true`、`UseCondCardMark=true`、`ExplicitGCInvokesConcurrent=true` 与 `GCTimeRatio=70`。`ShenandoahCardTable`[[9]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/shenandoah/shenandoahCardTable.hpp) 维护两份 512 B 映射 `_read_byte_map` 与 `_write_byte_map`，在年轻代 Init Mark 安全点调用 `swap_read_and_write_tables()` 交换基址：并发扫描只读 `_read_byte_map` 提取跨代根，业务线程无锁标脏 `_write_byte_map`，仍有活跨代引用的卡由扫描器顺手回写 `_write_byte_map`。
2. **动态年龄普查（`ShenandoahAgeCensus`）**：不设固定 Survivor 区，按 4 位 `age` 统计各代存活率；群组 >=4 KiB 且死亡率低于 `ShenandoahGenerationalTenuringMortalityRateThreshold=0.1` 时动态确定晋升阈值（1..15）。
3. **原地晋升（`ShenandoahInPlacePromotionPlanner`）**：达龄年轻常规区若 `tams == top`、使用率 >30%（`ShenandoahGenerationalMinPIPUsage`）且垃圾率 <25%（`ShenandoahOldGarbageThreshold`），直接修改 `_affiliations` 整区原地晋升老年代，免去拷贝带宽。
4. **双控制线程抢占**：`ShenandoahGenerationalControlThread` 与 `ShenandoahRegulatorThread` 协作；老年代标记运行满 `ShenandoahMinimumOldTimeMs=100 ms` 且年轻代逼近触发线时，借 `ShenandoahAllowOldMarkingPreemption=true` 挂起老年代标记，插队跑完年轻代回收再续跑。

### 1.3 Parallel GC、Serial GC 与 Epsilon GC 的极简堆与屏障布局

- **Parallel GC（`ParallelScavengeHeap`）**[[12]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/parallel/parallelScavengeHeap.cpp)：连续地址低址为 `PSOldGen`、高址为 `PSYoungGen`（开 `-XX:+UseNUMA` 时 Eden 自动分片为 `MutableNUMASpace`），`is_in_young(p)` 退化为单条比较 `p >= young_gen()->reserved().start()`[[13]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/parallel/parallelScavengeHeap.inline.hpp)。运行期仅留 2–3 条指令的单表 `CardTableBarrierSet` 写后标脏，零读屏障、无并发线程。辅助结构仅含 `ObjectStartArray`（老年代 512 B 卡 1 B 偏移）、单比特 `ParMarkBitMap::_beg_bits`（占堆 1.5625%）与 512 KiB 固定压缩块 `RegionData`，原生元数据合计 1.90%。
- **Serial GC（`SerialHeap`）**[[16]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/serial/serialHeap.cpp)：连续两代（`DefNewGeneration` 复制 + `TenuredGeneration` 滑动压缩），全程单 VMThread 执行 STW，无多线程位图与窃取队列，原生 `mtGC` 仅剩单卡表（1/512）与老年代块偏移表，合计仅占堆 0.3255%。
- **Epsilon GC（`EpsilonHeap`）**[[17]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/epsilon/epsilonHeap.cpp)：单一连续 `ContiguousSpace` 指针碰撞分配，满堆直接退出；`EpsilonBarrierSet` 全为空操作，为压测各收集器屏障 CPU 税率提供零点基准[[24]](https://openjdk.org/jeps/318)。

---

## 第 2 章 · 时序：LRB 汇编快路径、退化 Duff 设备与 Parallel 平行压缩

真正决定线上停顿与吞吐差距的，是单次引用读写的指令密度，以及并发回收、退化接管与并行滑动压缩的推进时序。

### 2.1 Shenandoah 2.0 LRB 强不变式与 x86-64 汇编级剖析

LRB 强不变式保证：只要 `EVACUATION` 或 `UPDATE_REFS` 处于活跃态，从堆加载到寄存器或 Java 栈帧的任何引用必定已解析为权威 `to-space` 地址（转移 OOM 自转发除外）。借此，普通字段访问、加锁与 `==` 比较皆无需额外转移屏障。

`ShenandoahHeap::GCState` 用 1 字节位掩码镜像至线程局部 `_gc_state`：`STABLE=0x00`、`HAS_FORWARDED=0x01`、`MARKING=0x02`、`EVACUATION=0x04`、`UPDATE_REFS=0x08`、`WEAK_ROOTS=0x10`、`YOUNG_MARKING=0x20`、`OLD_MARKING=0x40`。OpenJDK 27 x86-64 后端 `ShenandoahBarrierSetAssembler::load_reference_barrier()`[[11]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/cpu/x86/gc/shenandoah/shenandoahBarrierSetAssembler_x86.cpp) 生成的三级路径如下：

```text
# OpenJDK 27 x86-64 强引用 LRB 三级路径（shenandoahBarrierSetAssembler_x86.cpp:221-344）
# 前置：dst 已从 [src] 加载并解码为 64 位 oop，r15 指向当前 JavaThread

  # 第 1 级快路径（稳态堆命中 >90%，仅 2 条指令，读 L1 线程局部字节）
  testb  $0x01, [r15 + gc_state_offset]      # 测 HAS_FORWARDED（弱/虚引用测 0x11）
  jz     heap_stable                         # 稳态直接跳过，零堆访问

  # 第 2 级中路径（转移/更新期非 CSet 对象，无须碰触对象头，顺带过滤 null）
  movq   tmp1, dst
  shrq   $RegionSizeBytesShift, tmp1         # 地址右移即得堆区索引
  movq   tmp2, in_cset_fast_test_addr        # 预偏置 _biased_cset_map 基址
  movzbl [tmp1 + tmp2], tmp1                 # 1 字节查表：0=安全区，1=在 CSet 内
  testl  tmp1, tmp1
  jz     not_cset

  # 第 3 级慢路径（仅撞入 CSet 触发，协助转移并自愈源字段）
  # super_call_VM_leaf -> load_reference_barrier_mutator():
  #   1. 查 markWord 转发指针；未转发且 EVACUATION 活跃则经 GCLAB 拷贝并 CAS 发布
  #   2. load_addr != nullptr 且 fwd != obj 时，atomic_update_oop(fwd, load_addr, obj)
  #      以 memory_order_release CAS 自愈原堆槽，后续读取走第 2 级中路径直接返回
  #   3. 返回权威 fwd 覆写寄存器 dst
not_cset:
heap_stable:
```

围绕常规读之外的并发边角，`shenandoahBarrierSet.inline.hpp`[[2]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/shenandoah/shenandoahBarrierSet.inline.hpp) 补齐四道防线：弱/虚引用在 `WEAK_ROOTS` 期未强标则 LRB 返回 `nullptr` 防复活；`oop_cmpxchg`/`oop_xchg` 在硬件 CAS 前先记 SATB 并跑 LRB 自愈旧槽，避免 `to-space` 期望值比对旧槽假失败；`arraycopy_barrier` 批量入队 SATB 并只解析低于 `_update_watermark` 的源数组 CSet 元素；C2 借 `ShenandoahElideIdealBarriers` 与 `ShenandoahElideMachBarriers` 消除新对象、`null` 与循环不变引用的冗余 LRB。

### 2.2 Shenandoah 并发周期全时序与退化 GC 的 Duff 设备降级

标准并发周期由 `ShenandoahConcurrentGC::collect()`[[7]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/shenandoah/shenandoahConcurrentGC.cpp) 驱动，与堆规模成正比的工作全在安全点外并发完成：

1. **Reset & Init Mark（短 STW）**：重置当前分代标记位图；安全点内退休 TLAB、记各区 TAMS、置 `MARKING` 并原子交换双卡表（线程栈扫描经 Stack Watermark 移至并发期）。
2. **Concurrent RSet Scan & Concurrent Mark（并发）**：`ConcGCThreads`（默认 `MAX2(1, cpus / 4)`）并发扫老年代读卡表与线程栈根并填 2-bit 位图，业务线程经 SATB 写前屏障（每线程 1,024 槽）防漏标。
3. **Final Mark（短 STW）**：最多 5 轮排空残余 SATB 缓冲，按垃圾率筛 CSet 并标纯垃圾「立即垃圾」区。若立即垃圾占比达 `ShenandoahImmediateThreshold=70%`，直接走缩写周期跳过转移与更新；否则置 `HAS_FORWARDED | EVACUATION | WEAK_ROOTS` 恢复业务。
4. **Concurrent Roots / Weak Refs / Class Unloading / Evacuation（并发）**：并发清根、弱引用与卸载类，`entry_cleanup_early()` 率先回收纯垃圾区缓解分配压力，再并发将 CSet 活对象拷入 GCLAB（分代模式同步原地晋升）。
5. **Concurrent Update Refs & Final Update Refs（短 STW）**：关 `EVACUATION`、置 `UPDATE_REFS`，并发遍历低于 `_update_watermark` 的旧引用与栈根改写为 `to-space` 地址；最后经 `Final Update Refs` 短安全点归零 `gc_state` 回 `STABLE` 并回收 CSet。

![Shenandoah 并发周期与 LRB 自愈读屏障时序](assets/17-shenandoah-parallel-gc-selection/fig-04.svg)

若突发分配速率压垮并发回收导致堆耗尽，分配失败线程取消当前周期并切入 `ShenandoahDegenGC::op_degenerated()`[[8]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/shenandoah/shenandoahDegeneratedGC.cpp)，唤醒全部 `ParallelGCThreads`（默认 `cpus / 2`，为并发线程 2 倍），借 C++ `switch` 穿透（Duff's device）从中断点续跑，复用已完成工作：

```text
# ShenandoahDegenGC::op_degenerated() 穿透降级时序（shenandoahDegeneratedGC.cpp:139-316）
  进入 STW，若中断于 evac/update_refs 先调用 un_self_forward_cset_regions() 清 self_fwd 位
  switch (_degen_point):
    case _degenerated_outside_cycle:  # 周期外耗尽：开启类卸载与弱引用清理，交换双卡表
    case _degenerated_roots:          # 根扫描中断：合并写卡表 -> op_reset() -> STW op_mark()
    case _degenerated_mark:           # 并发标记中断：续跑 op_finish_mark() -> 选 CSet -> 提前清垃圾
    case _degenerated_evac:           # 并发转移中断：遇 CSetPinned 直升 Full GC；否则 STW op_evacuate()
    case _degenerated_update_refs:    # 更新引用中断：STW op_update_refs() + op_update_roots() -> 清 CSet
```

退化收尾后检验释放空间是否达 `ShenandoahCriticalFreeThreshold=1%`。OpenJDK 27 仅在连续无进展退化达 `CONSECUTIVE_BAD_DEGEN_PROGRESS_THRESHOLD = 2`、连续退化达 `ShenandoahFullGCThreshold=3`、或遇 `CSetPinned` / 二次转移 OOM 时升级并行压缩 Full GC；连续 `ShenandoahNoProgressThreshold=5` 次 Full GC 无进展则抛 OOME。退化后自适应启发式[[10]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/shenandoah/heuristics/shenandoahAdaptiveHeuristics.cpp) 自动抬高置信标准差（上限 3.291 即 99.9% 置信区间）与提前触发余量。OpenJDK 27 已移除早期 Pacing 节流器，改靠分代与三级滑动窗口分配率（6 / 20 / 100 样本）提早触发。

### 2.3 Parallel GC 年轻代拷贝、`PSParallelCompact` 512 KiB 平行压缩与 Serial 四趟滑移

Parallel GC 年轻代回收（`PSScavenge::invoke`）[[14]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/parallel/psScavenge.cpp) 在安全点内并行执行四步：按条带快扫 `PSCardTable` 并借 `ObjectStartArray` 查脏卡老对象；多线程原子领根并经私有 PLAB 将活年轻对象拷入 To Survivor 或老年代，配合 `PSPromotionManager` 双端队列窃取均衡负载；并行处理弱根（`Promotion failed` 则转 Full GC）；互换 Survivor 后由 `PSAdaptiveSizePolicy` 依次按 `MaxGCPauseMillis`（默认无限）→ `GCTimeRatio=99`（GC <=1.00%）→ 最小内存收缩调整各代尺寸。

老年代压缩（`PSParallelCompact`）[[15]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/parallel/psParallelCompact.cpp) 将整堆按 `Log2RegionSize = 16` 切为 512 KiB 逻辑块三阶段并行滑移：
- **Marking Phase**：多线程填单比特 `ParMarkBitMap::_beg_bits`，同步原子累加各块活字数至 `RegionData::_dc_and_los`。
- **Summary Phase**：单线程扫块元数据，识别堆底高密度 Dense Prefix 原地免移，推算各源块目标址 `_destination`、目标块待清空依赖数 `dc` 与跨代分裂点 `SplitInfo`。
- **Compaction Phase**：全部 `dc == 0` 目标块并行填充并修正指针，源块搬空递减下游 `dc`。尾部遇链式依赖导致线程闲置时，空闲线程将阻塞块从 `UnusedRegion` 切至 `ShadowRegion` 借空块提前完成压缩与改址（`FilledShadow`），待原块腾空后一次性块拷贝回写（`CopiedShadow`），抹平串行长尾。

![Parallel GC 分代布局与 512 KiB 平行压缩块](assets/17-shenandoah-parallel-gc-selection/fig-05.svg)

对照之下，Serial GC 在单核小堆上执行四趟单线程 LISP2 滑动压缩（标记 → 算新址写头 → 改引用 → 低址滑动），零线程唤醒与同步开销，在 1 vCPU、512 MiB 容器中守住最优缓存局部性与最低 RSS。

---

## 第 3 章 · 成本：原生元数据、压缩指针差距与吞吐/停顿量化复算

把 OpenJDK 27 源码常量代入 `calc/17.py` 复算，原生 `mtGC` 内存、压缩指针活集差、默认吞吐目标与 STW 停顿曲线四组数字直接划定了五大收集器的生产边界。

### 3.1 Shenandoah 堆区粒度、原生元数据占比与 CSet 转移预算

按目标 2,048 区、单份 2-bit 标记位图（`mark_distance=32`，占堆 3.125%）与分代双卡表（2 / 512 = 0.3906%）复算七档配置：

| 堆上限 `-Xmx` | 自动堆区尺寸 | 堆区总数 | `MaxTLABSize` | 标记位图（1/32） | 双卡表（2/512） | `mtGC` 静态元数据合计 | 占堆比例 |
|---|---|---|---|---|---|---|---|
| 512 MiB | 256 KiB | 2,048 | 256 KiB | 16.00 MiB | 2.00 MiB | 18.00 MiB | 3.52% |
| 2 GiB | 1 MiB | 2,048 | 256 KiB | 64.00 MiB | 8.00 MiB | 72.00 MiB | 3.52% |
| 8 GiB | 4 MiB | 2,048 | 256 KiB | 256.00 MiB | 32.00 MiB | 288.00 MiB | 3.52% |
| 16 GiB | 8 MiB | 2,048 | 256 KiB | 512.00 MiB | 64.00 MiB | 576.00 MiB | 3.52% |
| 32 GiB | 16 MiB | 2,048 | 512 KiB | 1,024.00 MiB | 128.00 MiB | 1,152.00 MiB | 3.52% |
| 64 GiB | 32 MiB | 2,048 | 1,024 KiB | 2,048.00 MiB | 256.00 MiB | 2,304.00 MiB | 3.52% |
| 128 GiB | 32 MiB | 4,096 | 1,024 KiB | 4,096.00 MiB | 512.00 MiB | 4,608.01 MiB | 3.52% |

分代 Shenandoah 原生 `mtGC` 恒占堆 3.52%（单代 `satb` 占 3.125%）：32 GiB 堆占 1,152 MiB，128 GiB 堆达 4.50 GiB，容器需计入 `limits.memory` 与 `-Xmx` 差额；堆超 64 GiB 后单区触顶 32 MiB，堆区数随堆线性扩张。

单轮并发转移的回收集上限为：

$$
\text{max\_cset} = \frac{\text{capacity} \times \text{ShenandoahEvacReserve}}{100 \times \text{ShenandoahEvacWaste}}
$$

代入默认 `ShenandoahEvacReserve=5`、年轻代 `ShenandoahEvacWaste=1.2`、老年代 `ShenandoahOldEvacWaste=1.4`、`ShenandoahMinFreeThreshold=10`、`ShenandoahAllocSpikeFactor=5` 与 `ShenandoahOldEvacPercent=75`：16 GiB 堆年轻代 `max_cset = 682.7 MiB`（4.17%），老年代转移上限 585.1 MiB，混合回收老年代封顶 512.0 MiB，目标空闲水位 `free_target = 2,321.1 MiB`（14.17%），突发缓冲 819.2 MiB；32 GiB 堆对应 `max_cset = 1,365.3 MiB`，目标空闲 4,642.1 MiB，突发缓冲 1,638.4 MiB。单轮搬移严格封顶 4.17%，保障并发转移在百毫秒级收口。

### 3.2 压缩指针加 8 B 紧凑对象头：<=32 GiB 堆里 Shenandoah 对 ZGC 的内存护城河

OpenJDK 27 五大收集器全支持 8 B 紧凑对象头，但 32 位压缩指针将收集器一分为二：Serial、Parallel、G1 与 Shenandoah 在 <=32 GiB 堆下默认启用 4 B 压缩引用；分代 ZGC 因 64 位指针低 16 位承载染色元数据而在 `zArguments.cpp` 强制设 `UseCompressedOops=false`，每条引用固定占 8 B。对两类各 5,000 万实例的对象图（8 B 对齐）复算：

| 对象模型（5,000 万实例） | 旧版 12 B 头 + 压缩指针 | OpenJDK 27 Shenandoah（8 B COH + 4 B 引用） | OpenJDK 27 分代 ZGC（8 B COH + 8 B 引用） | ZGC 相对 Shenandoah 膨胀率 |
|---|---|---|---|---|
| 典型 DTO（4 引用 + 16 B 标量） | 48 B / 实例（2,288.8 MiB） | 40 B / 实例（1,907.3 MiB） | 56 B / 实例（2,670.3 MiB） | +40.0%（+762.9 MiB） |
| `HashMap$Node`（1 `int` + 3 引用） | 32 B / 实例（1,525.9 MiB） | 24 B / 实例（1,144.4 MiB） | 40 B / 实例（1,907.3 MiB） | +66.7%（+762.9 MiB） |

紧凑头先令前四者较旧版 12 B 头省 16.7–25.0%；压缩指针进一步在 <=32 GiB 容器筑起 33–67% 的活集护城河。若 16 GiB 容器原 G1 活集 10 GiB，迁至分代 Shenandoah 仍留 6 GiB 并发余量；直迁分代 ZGC 则引用密集活集膨胀至 13.3–16.7 GiB，往往被迫扩容 Pod。一旦堆跨过 32 GiB 压缩指针失效线，双方同为 64 位引用，分代 ZGC 的超大堆亚毫秒优势便全面占优。

### 3.3 五大收集器原生 `mtGC` 成本、吞吐目标与 STW 停顿量化对照

横向展开 512 MiB 至 64 GiB 四档堆的原生 `mtGC` 内存占用（复算自 `calc/17.py`）：

| 堆规模 | Serial（0.33%） | Parallel（1.90%） | G1 静态底（2.15%）/ 含 RSet 典型（4.15–7.15%） | 分代 Shenandoah（3.52%） |
|---|---|---|---|---|
| 512 MiB | 1.67 MiB | 9.71 MiB | 11.0 MiB / 21.2–36.6 MiB | 18.00 MiB |
| 4 GiB | 13.33 MiB | 77.65 MiB | 88.0 MiB / 169.9–292.8 MiB | 144.00 MiB |
| 16 GiB | 53.33 MiB | 310.58 MiB | 352.0 MiB / 679.7–1,171.2 MiB | 576.00 MiB |
| 64 GiB | 213.33 MiB | 1,242.33 MiB | 1,408.0 MiB / 2,718.7–4,684.8 MiB | 2,304.00 MiB |

默认 `GCTimeRatio`（GC 占比上限 $`1 / (1 + \text{GCTimeRatio})`$）同样拉开清晰梯度：Parallel GC 默认 99（<=1.00%，吞吐 99.00%），零读屏障使其在编译与批算中领跑——`sbt#3559`[[30]](https://github.com/sbt/sbt/issues/3559) 记录 JDK 9 默认切 G1 后 Scala 2.11.8 编译慢 30%、Scala 2.12.3 慢 10%、Dotty 慢 20%，切回 Parallel GC 即复原；分代 Shenandoah 默认 70（1.41%）；OpenJDK 27 G1 从旧版 12（7.69%）收紧至 24（4.00%）；反观 Keycloak 早期 Parallel 参数配 `GCTimeRatio=4`（允许 20.00% GC 时间），紧缩堆下极易失控。

但纯 STW Full GC 停顿随活集线性放大。按 50% 活集、单线程 Serial 1.5 GiB/s 与 16 线程 Parallel 12.0 GiB/s 有效压缩带宽估算：512 MiB 堆 Serial 约 167 ms、Parallel 约 21 ms；4 GiB 堆 Serial 1,333 ms、Parallel 167 ms；16 GiB 堆 Serial 5,333 ms、Parallel 667 ms；64 GiB 堆 Serial 21,333 ms、Parallel 达 2,667 ms。

![五大收集器原生成本、对象头压缩与停顿边界横向对照](assets/17-shenandoah-parallel-gc-selection/fig-06.svg)

---

## 第 4 章 · 演进与选型：从 Brooks 到 JEP 521/523 与生产 GC 决策矩阵

从 JDK 8 到 OpenJDK 27，HotSpot 围绕三条主线收敛：强不变式消除额外对象头、分代假说全面覆盖并发收集器，以及消除容器隐式默认漂移。

### 4.1 Shenandoah 演进史、四种启发式与单代默认值提醒

1. **JDK 12（JEP 189，2019）**：Red Hat 引入实验版 Shenandoah 1.0，借 8 B Brooks 字与读写/`acmp` 屏障并发转移，内存与屏障税率高。
2. **JDK 13–15（JEP 379，2020）**：Shenandoah 2.0 落地 LRB 强不变式并复用 `markWord`，去掉 Brooks 字与 `acmp` 屏障，正式转正。
3. **JDK 24（JEP 404[[22]](https://openjdk.org/jeps/404)）→ JDK 25（JEP 521[[23]](https://openjdk.org/jeps/521)）**：Amazon Corretto 与 Red Hat 交付分代 Shenandoah 并摘除实验开关，支持直接启用 `-XX:ShenandoahGCMode=generational`。
4. **JDK 27（2026）**：适配默认 8 B 紧凑对象头，强制 `UseObjectMonitorTable=true` 并以 `markWord` bit 2 `self_fwd` 取代旧阻塞式 `EvacOOM`，移除 Pacing 节流器。

落地需留意两项源码默认行为：其一，JEP 521 未改默认模式，OpenJDK 27 仅传 `-XX:+UseShenandoahGC` 仍跑单代 `"satb"`，生产需显式配 `-XX:ShenandoahGCMode=generational`；其二，单代模式支持 `adaptive`/`static`/`compact`/`aggressive` 四种启发式（及纯 STW 剖析 `passive`），分代模式仅支持 `adaptive`，传入其他值会被自动覆盖并告警。

![从 Brooks 指针到分代 Shenandoah 演进链](assets/17-shenandoah-parallel-gc-selection/fig-07.svg)

### 4.2 JEP 523（JDK 27）终结容器隐式 Serial 降级与 Epsilon 的基准角色

JDK 9 至 JDK 26 期间，`GCConfig::select_gc_ergonomically()` 沿用 `os::is_server_class_machine()`（>=2 CPU 且 >=1,792 MiB）选 G1，不满足则静默回退 Serial GC。Kubernetes 中微调限额至 `1000m` 或 `1.5Gi`（或误填十进制 `1792M`）便会在无告警下触发单线程秒级停顿。

OpenJDK 27 通过 JEP 523[[25]](https://openjdk.org/jeps/523) 移除该暗门：`gcConfig.cpp`[[18]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/shared/gcConfig.cpp) 只要编译含 G1 即全环境默认选 `UseG1GC`：

```cpp
// src/hotspot/share/gc/shared/gcConfig.cpp (OpenJDK 27)
void GCConfig::select_gc_ergonomically() {
#if INCLUDE_G1GC
  FLAG_SET_ERGO_IF_DEFAULT(UseG1GC, true);
#else
  if (os::is_server_class_machine()) {
#if INCLUDE_PARALLELGC
    FLAG_SET_ERGO_IF_DEFAULT(UseParallelGC, true);
#elif INCLUDE_SERIALGC
    FLAG_SET_ERGO_IF_DEFAULT(UseSerialGC, true);
#endif
  } else {
#if INCLUDE_SERIALGC
    FLAG_SET_ERGO_IF_DEFAULT(UseSerialGC, true);
#endif
  }
#endif
}
```

升级 JDK 27 后，512 MiB–1.5 GiB、1 vCPU 的高密度紧凑容器若不显式指定 `-XX:+UseSerialGC`，默认 G1 会比旧隐式 Serial 多占 10–30 MiB RSet 与线程栈 RSS；极致紧凑节点需主动锁定 Serial。Epsilon GC 则以零屏障提供压测吞吐与纯分配率的精确零点标尺。

### 4.3 五大收集器生产量化选型决策矩阵

| 业务画像 | 堆规模 `-Xmx` | 可用 vCPU | P99 停顿 SLO | 推荐收集器与标准参数 | 量化依据与退出边界 |
|---|---|---|---|---|---|
| 离线批处理、Spark/Flink 批算、编译器、ETL | 2–128 GiB | >=4 | 容忍 0.2–3 s | Parallel GC：`-XX:+UseParallelGC` | `GCTimeRatio=99`、零读屏障，吞吐领先 G1 10–30%；紧缩堆防 Full GC |
| 极致紧凑容器、Sidecar、CLI、Serverless | <=2 GiB | 1–2 | 容忍 50–300 ms | Serial GC：`-XX:+UseSerialGC` | 元数据仅 0.33%（512 MiB 仅 1.67 MiB）；JDK 27 显式覆盖 JEP 523 |
| 通用 Web API、中台微服务、常规业务节点 | 4–64 GiB | >=2 | 20–200 ms | G1 GC（默认）：`-XX:+UseG1GC -XX:MaxGCPauseMillis=100` | JEP 522 双卡表加 `GCTimeRatio=24` 均衡最优；盯 Humongous 与 RSet |
| 延迟敏感网关、交易撮合、内存紧张容器 | 4–32 GiB | >=4 | <5–10 ms | 分代 Shenandoah：`-XX:+UseShenandoahGC -XX:ShenandoahGCMode=generational` | 保留 32 位压缩指针，比 ZGC 省 25–40% 活集（避免 ZGC 33–67% 膨胀）；留 >=25–30% 空闲防退化 |
| 超大堆低延迟缓存、实时检索、内存充裕核心 | 16 GiB–数 TiB | >=8 | <1–2 ms | 分代 ZGC：`-XX:+UseZGC` | 亚毫秒停顿且无退化悬崖；禁用压缩指针，<=32 GiB 堆核算活集膨胀 |
| 屏障开销基准压测、极短命一次性计算 | 有界固定 | 任意 | 0 ms | Epsilon GC：`-XX:+UnlockExperimentalVMOptions -XX:+UseEpsilonGC` | 空屏障零停顿，总分配量严格小于 `-Xmx`，触顶即退出 |

在 4–32 GiB 低延迟交叉区，可用两条硬指标拍板：单 Pod 内存锁定 <=32 GiB 且对象图引用密集（迁移 ZGC 会膨胀 33–67% 活集迫使扩容）选分代 Shenandoah；P99.99 严控 1 ms 内、内存宽裕或堆跨过 32 GiB 选分代 ZGC。

![生产 GC 量化选型树：堆规模、P99 与 CPU 预算](assets/17-shenandoah-parallel-gc-selection/fig-08.svg)

---

## 第 5 章 · 典型故障与公开事故：退化风暴、缩容误判与突发流量选型

以下三起具名公开事故分别映射 Shenandoah 退化升级链、Parallel 缩容误判与容器紧缩配置遇大块分配的共振，末节以 32 GiB / 16 vCPU 突发算例并置四路收集器的定量边界。

### 5.1 【公开事故】OpenJDK Shenandoah：背靠背 Full GC 无法抛 OOME（JDK-8314935）与分代浮动垃圾误升 Full GC（JDK-8349766）

- **来源与时间**：OpenJDK PR `#15500`（`JDK-8314935`，2023 年 9 月）[[26]](https://github.com/openjdk/jdk/pull/15500)与 PR `#23552`（`JDK-8349766`，2025 年 2 月）[[27]](https://github.com/openjdk/jdk/pull/23552)。
- **故障现象**：`JDK-8314935` 中 Shenandoah 堆耗尽触发 `Allocation Failure During Evacuation` 升级 Full GC 后，未抛 `OutOfMemoryError` 让探针摘流重启，反而陷入连续 `Pause Degenerated GC (Outside of Cycle)` 与 `Pause Full` 死循环导致进程假死。`JDK-8349766` 中分代 Shenandoah 年轻代并发周期遇突发退化后，因残留浮动垃圾令当次年轻代退化（仅数百毫秒）被判「bad progress」，立刻升级整堆 Full GC，将停顿放大至 2 秒以上（基准五连跑平均每次 15 次 Full GC、最高 55 次）。
- **根因与 OpenJDK 27 修复**：PR `#15500` 前，`allocate_memory()` 在 `_progress_last_gc` 清零后仍按 `tries <= ShenandoahFullGCThreshold` 重试唤醒，多线程互相刷新状态而不抛 OOME；修复在 `ShenandoahCollectorPolicy` 引入 `full_gc_count()`，完成一次无进展 Full GC 即退出抛 OOME。PR `#23552` 前，分代模式沿用单代「单次无进展退化即升 Full」策略，忽视了再跑一轮年轻代退化（数百毫秒）即可清掉浮动垃圾；OpenJDK 27 固化为 `CONSECUTIVE_BAD_DEGEN_PROGRESS_THRESHOLD = 2`，连续两次无进展退化才升级 Full GC，同基准 Full GC 降至平均 0.4 次、最多 1 次。

### 5.2 【公开事故】OpenJDK Parallel GC：大对象分配锚定收缩后 Eden 致数千次连续 Full GC 不扩容（JDK-8377561）

- **来源与时间**：OpenJDK PR `#29673`（`JDK-8377561`，2026 年 2 月合入 JDK 27）[[28]](https://github.com/openjdk/jdk/pull/29673)。
- **故障现象**：`-XX:+UseParallelGC`（如 `-Xmx4g` 初始堆小或自适应缩容后）循环分配较大对象时，JVM 既不扩容年轻代也不跑 Young GC，反而将提交堆卡死在低水位，连续触发数千次 `Full GC (Allocation Failure)`。
- **根因与修复**：修复前 `should_alloc_in_eden(size)` 直接取当前已提交 Eden 容量除以 2：

```cpp
// 修复前（JDK 26 回归逻辑）
inline bool ParallelScavengeHeap::should_alloc_in_eden(const size_t size) const {
  const size_t eden_size = young_gen()->eden_space()->capacity_in_words();
  return size < eden_size / 2;
}
```

按 `calc/17.py` 复算：`-Xmx4g`、`NewRatio=2` 下年轻代上限 1,365.3 MiB（最大 Eden 1,333.3 MiB，半区上限 666.7 MiB）；若当前 Eden 缩至 16.0 MiB，阈值骤降至 8.0 MiB，任意 9 MiB 对象都会跳过 Young GC 直奔老年代并反复诱发 Full GC 且永不触发年轻代扩容。PR `#29673` 改用 `max_eden_size_bytes = young_gen()->max_gen_size() - survivor_size_bytes * 2` 计算阈值（666.7 MiB），合入 JDK 27 后 Full GC 归零；旧版 JDK 可对齐 `-Xms`/`-Xmx` 或锁定 `-XX:NewSize` 规避。

### 5.3 【公开事故】Keycloak（Quarkus）：Argon2 大内存哈希遇默认 Parallel GC 触发持续 Major GC 风暴（`keycloak#29033`）

- **来源与时间**：Keycloak Issue `#29033`（2024 年 4 月报告，2024 年 5 月关闭，落地于 Keycloak 25.0.0）[[29]](https://github.com/keycloak/keycloak/issues/29033)。
- **故障现象**：Keycloak（Quarkus）早期默认 `-XX:+UseParallelGC` 叠加激进缩容参数（`MinHeapFreeRatio=10`、`MaxHeapFreeRatio=20`、`GCTimeRatio=4`、`AdaptiveSizePolicyWeight=90`）。引入 Argon2 密码哈希（每次申请约 7 MiB 临时块）后，在 150 users/s（20,000 用户，900 秒窗）授权码压测中爆发持续 Major/Full GC 风暴与吞吐下滑。
- **根因与处置**：高并发 Argon2 每秒制造逾 1 GiB 的 7 MiB 短命大对象，撞上 `UseAdaptiveSizePolicy` 紧缩堆与 `GCTimeRatio=4`（允许 20.0% GC 时间），诱发高频堆重整与过早晋升。团队验证关 `-XX:-UseAdaptiveSizePolicy` 可立即稳住，进一步实测默认参数 G1 GC 在 Argon2 下全面领先 Parallel，遂在 Keycloak 25.0.0 将默认收集器迁至 G1。

### 5.4 【示意】32 GiB / 16 vCPU 支付网关突发流量下的四路收集器定量对比

以下为按机制构造的示意场景，数字为算例（由 `calc/17.py` 复算）：在线支付网关部署于 16 vCPU、32 GiB 固定堆（`-Xms32g -Xmx32g`），压缩指针下活集 12.00 GiB，常态分配 1.6 GiB/s，秒杀突发 2.5 倍至 4.0 GiB/s 持续 3 秒，P99 红线 < 10 ms：

1. **分代 Shenandoah（`-XX:ShenandoahGCMode=generational`）**：`ConcGCThreads=4`，单区 16 MiB，`mtGC` 1,152 MiB（3.52%）。保留压缩指针，活集稳在 12.00 GiB；年轻代周期 0.65 s 突发分配 2.60 GiB，叠加 5% 转移保留（1.60 GiB）与 5% 突发缓冲（1.60 GiB），峰值需求为：
$$
12.00 + 2.60 + 1.60 + 1.60 = 17.80\text{ GiB} < 32.00\text{ GiB}
$$
余量 14.20 GiB，零退化 GC，停顿稳控 1–3 ms。
2. **单代 Shenandoah（漏配 `generational`，默认 `satb`）**：全堆并发周期扫 12.00 GiB 约需 4.5 s；4.0 GiB/s 突发单周期分配 18.00 GiB，叠加上限保留 3.20 GiB 后峰值 33.20 GiB，超堆 1.20 GiB 触发 STW 退化 GC，P99 破数百毫秒。
3. **分代 ZGC（`-XX:+UseZGC`）**：禁用压缩指针使活集按 +33.3% 膨至 16.00 GiB；年轻代周期 0.50 s 突发分配 2.00 GiB，加 2.00 GiB 重定位保留后峰值 20.00 GiB（余量 12.00 GiB），停顿 < 0.5 ms 达标，但比 Shenandoah 多占 4.00 GiB 活集。
4. **Parallel GC（`-XX:+UseParallelGC`）**：Eden 约 8.67 GiB，Young GC 50–80 ms，12.00 GiB 活集 16 线程 Full GC 停顿约 1,000 ms，超出 10 ms 红线两数量级。

![退化风暴与 Parallel 缩容误判 Full GC 时序](assets/17-shenandoah-parallel-gc-selection/fig-09.svg)

---

## 第 6 章 · Runbook：Shenandoah、Parallel 与生产 GC 选型核验清单

上线新服务、升级 OpenJDK 27 或切换收集器前，按以下 12 项可观测检查点逐条核验：

- [ ] **核验真实生效收集器与分代模式**：跑 `jcmd <pid> VM.flags` 或 `-Xlog:gc+init`，确认线上已显式锁定收集器；Shenandoah 核对 `ShenandoahGCMode=generational` 与 `ShenandoahCardBarrier=true` 防静默跑 `satb`；<=2 GiB、1–2 vCPU 紧凑容器升级 JDK 27 核验是否显式加 `-XX:+UseSerialGC` 覆盖 JEP 523。
- [ ] **核验紧凑对象头、压缩指针与监视器表**：查 `jcmd <pid> VM.flags | grep -E "UseCompactObjectHeaders|UseCompressedOops|UseObjectMonitorTable"`，确认 <=32 GiB 的 Shenandoah/G1/Parallel/Serial 节点三项均为 `true`；评估迁往分代 ZGC 时按压缩活集乘 1.35–1.50 预留内存。
- [ ] **监控 Shenandoah 退化与 Full GC 计数（零容忍）**：开 `-Xlog:gc,gc+stats` 区分 `Shenandoah Pauses`（STW）与 `Shenandoah Cycles`（并发）；稳态 Degenerated 与 Full GC 应为 0，1 小时出现 >=1 次即按序查空闲堆余量（是否 <25%）、是否误跑单代及 CPU 限流。
- [ ] **校准 Shenandoah `Adaptive CSet Selection` 突发裕度**：开 `-Xlog:gc+ergo` 盯 `Target Free`、`Actual Free` 与 `Max Evacuation`；高峰期末尾 `Actual Free` 跌破总堆 10% 时，逐步调高 `-XX:ShenandoahMinFreeThreshold` 至 15 或 `-XX:ShenandoahAllocSpikeFactor` 至 10 提早触发。
- [ ] **排查 Shenandoah JNI Pinning 与巨型碎片**：用 `jcmd <pid> GC.heap_info` 与 `-Xlog:gc+heap=info` 查 `Pinned` 及 `Humongous` 区；`CSetPinned` 诱发升级 Full GC 时排查 `GetPrimitiveArrayCritical` 改堆外/FFM 拷贝；>1 Region 巨型数组高频分配时调大 `-XX:ShenandoahRegionSize`（上限 32 MiB）。
- [ ] **核验容器 `ConcGCThreads`/`ParallelGCThreads` 与 CFS 限流**：经 `jcmd <pid> VM.info` 对照默认线程配额（`N/4` 与 `N/2`）；盯 `container_cpu_cfs_throttled_periods_total`，限流占比 >5% 时优先放宽 CPU limit，避免并发回收挨饿退化或 STW 停顿放大 5–10 倍。
- [ ] **核对 NMT 原生 `mtGC` 内存与容器安全垫**：跑 `jcmd <pid> VM.native_memory summary` 对照基线（Serial ~0.33%、Parallel ~1.90%、分代 Shenandoah ~3.52%、G1 含 RSet ~4.15–7.15%），确保 Pod `limits.memory >= Xmx + Metaspace + CodeCache + DirectMemory + mtGC + 线程栈 + 15% OS 缓冲`。
- [ ] **排查 Parallel GC `Ergonomics` 与 Full GC 风暴**：统计 `-Xlog:gc,gc+ergo` 中 5 分钟 Full GC 频次；遇 `UseAdaptiveSizePolicy` 紧缩诱发风暴（Keycloak `#29033` 或 JDK-8377561）时，立即对齐 `-Xms`/`-Xmx`、移除激进 `MinHeapFreeRatio`/`MaxHeapFreeRatio` 或加 `-XX:-UseAdaptiveSizePolicy` 止血并评估迁往 G1。
- [ ] **核验 Parallel GC 晋升失败与 Survivor 溢出**：查 `-Xlog:gc+promotion` 与 `jstat -gcutil <pid> 5000`，老年代陡升且现 `Promotion failed` 时排查大块短命对象，调低 `-XX:NewRatio` 或切分区/并发收集器。
- [ ] **核查 >32 GiB 大堆与 8 TiB `FullGCForwarding` 边界**：`-Xmx` 跨过 32 GiB 压缩指针线后，用回放流量实测对比分代 ZGC 与分代 Shenandoah 的 P99.9 与 CPU；确认超大堆未触及 8 TiB 自动关闭紧凑头边界。
- [ ] **用 Epsilon GC 建立零屏障基准**：离线大堆跑 `-XX:+UnlockExperimentalVMOptions -XX:+UseEpsilonGC` 60 秒测出无屏障吞吐与精确 `GiB/s` 分配率，与四大实用收集器求比值量化真实屏障税率。
- [ ] **执行 24 小时灰度与四项回滚门禁**：线上 GC 切换先放 1–5% 灰度覆盖完整晚高峰 24 小时，四项全绿方可放量：P99/P99.9 达标、RSS 距 `limits.memory` 余量 >=15%、CPU 增幅在预算内、退化 GC / Allocation Stall / 异常 Full GC 全周期归零。

---

## 延伸阅读

- [JVM-14｜内存布局、Safepoint 与垃圾回收｜GC 基础机制：三色标记、写屏障、卡表与引用类型（Reference）](./14-gc-fundamentals-cards-remembered-sets.md)：理解 SATB 写前屏障、512 B 卡表零值标脏与 `UseCondCardMark` 的共享底层。
- [JVM-15｜内存布局、Safepoint 与垃圾回收｜G1 GC 内核：Region、RSet、并发标记、巨型对象与 Mixed GC 调优](./15-g1-gc-regions-rset-mixed-evacuation.md)：对照 OpenJDK 27 全环境默认收集器 G1 的双卡表简化（JEP 522）与停顿预测模型。
- [JVM-16｜内存布局、Safepoint 与垃圾回收｜分代 ZGC：染色指针、读/写屏障自愈与亚毫秒停顿边界](./16-generational-zgc-colored-pointers.md)：深入比较染色指针与 Shenandoah LRB 两条并发整理路线。
- [JVM-18｜堆外内存、I/O 与跨语言边界｜DirectByteBuffer、Cleaner 回收、NIO Selector/epoll 与堆外泄漏治理](./18-direct-memory-nio-epoll-io.md)：从堆内 GC 走向堆外直接内存，剖析 `Bits.reserveMemory` 与 `System.gc()` 联动边界。
- [JVM-21｜观测、剖析与生产排障｜NMT 原生内存追踪、容器 cgroup 适配、八类 OOM 与 hs_err 崩溃分析](./21-nmt-oom-hs-err-container-limits.md)：结合 NMT 与 cgroup v2 核对五大收集器在容器内的真实 RSS 与 OOMKilled 边界。
- [SRE-Runtime 在线版](https://zyaochen.github.io/sre-runtime/)：多语言运行时（JVM / Go / Python / BEAM）内存与停顿统一治理视角。
- [Go 源码长卷](https://zyaochen.github.io/go-source-scroll/)：横向对照 Go 非移动并发清扫与 HotSpot 并发整理收集器的设计权衡。

---

## 参考文献

[1] OpenJDK. `src/hotspot/share/gc/shenandoah/shenandoahHeap.cpp` (jdk-27.0.1.1-ga) (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/shenandoah/shenandoahHeap.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/shenandoah/shenandoahHeap.cpp)

[2] OpenJDK. `src/hotspot/share/gc/shenandoah/shenandoahBarrierSet.inline.hpp` (jdk-27.0.1.1-ga) (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/shenandoah/shenandoahBarrierSet.inline.hpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/shenandoah/shenandoahBarrierSet.inline.hpp)

[3] OpenJDK. `src/hotspot/share/gc/shenandoah/shenandoahForwarding.inline.hpp` (jdk-27.0.1.1-ga) (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/shenandoah/shenandoahForwarding.inline.hpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/shenandoah/shenandoahForwarding.inline.hpp)

[4] OpenJDK. `src/hotspot/share/gc/shenandoah/shenandoahGenerationalHeap.cpp` (jdk-27.0.1.1-ga) (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/shenandoah/shenandoahGenerationalHeap.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/shenandoah/shenandoahGenerationalHeap.cpp)

[5] OpenJDK. `src/hotspot/share/gc/shenandoah/shenandoah_globals.hpp` (jdk-27.0.1.1-ga) (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/shenandoah/shenandoah_globals.hpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/shenandoah/shenandoah_globals.hpp)

[6] OpenJDK. `src/hotspot/share/gc/shenandoah/shenandoahArguments.cpp` (jdk-27.0.1.1-ga) (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/shenandoah/shenandoahArguments.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/shenandoah/shenandoahArguments.cpp)

[7] OpenJDK. `src/hotspot/share/gc/shenandoah/shenandoahConcurrentGC.cpp` (jdk-27.0.1.1-ga) (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/shenandoah/shenandoahConcurrentGC.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/shenandoah/shenandoahConcurrentGC.cpp)

[8] OpenJDK. `src/hotspot/share/gc/shenandoah/shenandoahDegeneratedGC.cpp` (jdk-27.0.1.1-ga) (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/shenandoah/shenandoahDegeneratedGC.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/shenandoah/shenandoahDegeneratedGC.cpp)

[9] OpenJDK. `src/hotspot/share/gc/shenandoah/shenandoahCardTable.hpp` (jdk-27.0.1.1-ga) (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/shenandoah/shenandoahCardTable.hpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/shenandoah/shenandoahCardTable.hpp)

[10] OpenJDK. `src/hotspot/share/gc/shenandoah/heuristics/shenandoahAdaptiveHeuristics.cpp` (jdk-27.0.1.1-ga) (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/shenandoah/heuristics/shenandoahAdaptiveHeuristics.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/shenandoah/heuristics/shenandoahAdaptiveHeuristics.cpp)

[11] OpenJDK. `src/hotspot/cpu/x86/gc/shenandoah/shenandoahBarrierSetAssembler_x86.cpp` (jdk-27.0.1.1-ga) (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/cpu/x86/gc/shenandoah/shenandoahBarrierSetAssembler_x86.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/cpu/x86/gc/shenandoah/shenandoahBarrierSetAssembler_x86.cpp)

[12] OpenJDK. `src/hotspot/share/gc/parallel/parallelScavengeHeap.cpp` (jdk-27.0.1.1-ga) (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/parallel/parallelScavengeHeap.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/parallel/parallelScavengeHeap.cpp)

[13] OpenJDK. `src/hotspot/share/gc/parallel/parallelScavengeHeap.inline.hpp` (jdk-27.0.1.1-ga) (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/parallel/parallelScavengeHeap.inline.hpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/parallel/parallelScavengeHeap.inline.hpp)

[14] OpenJDK. `src/hotspot/share/gc/parallel/psScavenge.cpp` (jdk-27.0.1.1-ga) (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/parallel/psScavenge.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/parallel/psScavenge.cpp)

[15] OpenJDK. `src/hotspot/share/gc/parallel/psParallelCompact.cpp` (jdk-27.0.1.1-ga) (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/parallel/psParallelCompact.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/parallel/psParallelCompact.cpp)

[16] OpenJDK. `src/hotspot/share/gc/serial/serialHeap.cpp` (jdk-27.0.1.1-ga) (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/serial/serialHeap.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/serial/serialHeap.cpp)

[17] OpenJDK. `src/hotspot/share/gc/epsilon/epsilonHeap.cpp` (jdk-27.0.1.1-ga) (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/epsilon/epsilonHeap.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/epsilon/epsilonHeap.cpp)

[18] OpenJDK. `src/hotspot/share/gc/shared/gcConfig.cpp` (jdk-27.0.1.1-ga) (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/shared/gcConfig.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/shared/gcConfig.cpp)

[19] OpenJDK. `src/hotspot/share/gc/shared/fullGCForwarding.hpp` (jdk-27.0.1.1-ga) (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/shared/fullGCForwarding.hpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/shared/fullGCForwarding.hpp)

[20] OpenJDK. JEP 189: Shenandoah: A Low-Pause-Time Garbage Collector (Experimental) (2019) [https://openjdk.org/jeps/189](https://openjdk.org/jeps/189)

[21] OpenJDK. JEP 379: Shenandoah: A Low-Pause-Time Garbage Collector (Production) (2020) [https://openjdk.org/jeps/379](https://openjdk.org/jeps/379)

[22] OpenJDK. JEP 404: Generational Shenandoah (Experimental) (2025) [https://openjdk.org/jeps/404](https://openjdk.org/jeps/404)

[23] OpenJDK. JEP 521: Generational Shenandoah (2025) [https://openjdk.org/jeps/521](https://openjdk.org/jeps/521)

[24] OpenJDK. JEP 318: Epsilon: A No-Op Garbage Collector (Experimental) (2018) [https://openjdk.org/jeps/318](https://openjdk.org/jeps/318)

[25] OpenJDK. JEP 523: Make G1 the Default Garbage Collector in All Environments (2026) [https://openjdk.org/jeps/523](https://openjdk.org/jeps/523)

[26] OpenJDK (`openjdk/jdk`). PR #15500 — JDK-8314935: Shenandoah: Unable to throw OOME on back-to-back Full GCs (2023) [https://github.com/openjdk/jdk/pull/15500](https://github.com/openjdk/jdk/pull/15500)

[27] OpenJDK (`openjdk/jdk`). PR #23552 — JDK-8349766: GenShen: Bad progress after degen does not always need full gc (2025) [https://github.com/openjdk/jdk/pull/23552](https://github.com/openjdk/jdk/pull/23552)

[28] OpenJDK (`openjdk/jdk`). PR #29673 — JDK-8377561: Parallel: Large allocations cause Full GC storm without heap expansion (2026) [https://github.com/openjdk/jdk/pull/29673](https://github.com/openjdk/jdk/pull/29673)

[29] Keycloak Project (`keycloak/keycloak`). Issue #29033: Argon2 password hashing leads to increased Major GC's in Keycloak's JVM during load tests (2024) [https://github.com/keycloak/keycloak/issues/29033](https://github.com/keycloak/keycloak/issues/29033)

[30] sbt Project (`sbt/sbt`). Issue #3559: Consider using ParallelGC on Java 9 to avoid severe performance regression (2017) [https://github.com/sbt/sbt/issues/3559](https://github.com/sbt/sbt/issues/3559)

---

上一篇：[JVM-16｜内存布局、Safepoint 与垃圾回收｜分代 ZGC：染色指针、读/写屏障自愈与亚毫秒停顿边界](./16-generational-zgc-colored-pointers.md) · [目录](./README.md) · 下一篇：[JVM-18｜堆外内存、I/O 与跨语言边界｜DirectByteBuffer、Cleaner 回收、NIO Selector/epoll 与堆外泄漏治理](./18-direct-memory-nio-epoll-io.md)
