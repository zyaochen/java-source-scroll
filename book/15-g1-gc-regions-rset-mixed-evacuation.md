# JVM-15｜内存布局、Safepoint 与垃圾回收｜G1 GC 内核：Region、RSet、并发标记、巨型对象与 Mixed GC 调优

> **一句话**：G1 GC 把 Java 堆切分为等大 `G1HeapRegion`，以「局部拷贝转移 + 五级 `G1CardSet` 记忆集 + SATB 并发标记 + 停顿预测」把大堆回收拆进可控 STW 窗口；OpenJDK 27（`jdk-27.0.1.1-ga`）经 JEP 423/475/522/523 与老年代分组记忆集重构后，已将 x64 写后屏障压至 12 条指令并在全环境取代 Serial GC 成为唯一默认收集器。
>
> 🎯 **这篇文档解决什么问题**：直读 OpenJDK 27（`jdk-27.0.1.1-ga`）`src/hotspot/share/gc/g1/` 源码与 x64 汇编，讲清六个核心问题：等大 Region（默认 1–32 MiB、手动最高 512 MiB）划分、`G1BlockOffsetTable` 与 Humongous 碎片；五级 `G1CardSet` 与五区分组共享如何削减 62.5% 原生内存；JEP 522 双卡表与 `Handshake` 切换怎样淘汰 DCQ 与 `StoreLoad`；并发标记七阶段、含引用巨型对象急回收与可中止 Mixed GC 时序；`G1IHOP` 自适应阈值与 Sigmoid 扩缩堆；以及 `Evacuation Failure`（`Allocation` / `Pinned`）到五阶段并行 Full GC 边界与 12 项生产 Runbook。
>
> 使用方式：全文沿结构、时序、成本、演进四维展开，字段、默认 Flag 与算例均核对 OpenJDK 27 源码并配复算脚本；公开资料核对于 2026 年 12 月。

## 导读 · 先给结论

- **结论 1（JEP 522 双卡表消灭 DCQ 与 `StoreLoad`，以 0.3906% 内存换 5–15% 吞吐）**：JEP 522 在 `G1BarrierSet` 内维护主卡表 `card_table` 与精炼表 `_refinement_table` 两张 512 B 卡表[[22]](https://openjdk.org/jeps/522)。x64 写后屏障从约 50 条指令压至 12 条（降幅 76.0%）且默认条件标脏；64 GiB 堆下双表固定占 256.0 MiB（0.3906%），为引用写密集应用带来 5–15% 吞吐收益（低写最高 5%）。
- **结论 2（五级 `G1CardSet` 加五区分组共享削减 62.5% RSet 原生内存）**：现代 G1 用无锁 `ConcurrentHashTable` 编码五级 `ContainerPtr`，32 MiB 区下 8 B 指针即可零分配内联 3 张脏卡；配合 JDK 25 的 `G1CSetCandidateGroup`（最多 5 个老年代候选区共享 1 份 `G1CardSet`），64 GiB 堆基准峰值 RSet 内存由约 2.0 GiB 降至约 0.75 GiB[[24]](https://github.com/openjdk/jdk/pull/22015)。
- **结论 3（Humongous 对象侵吞空闲区且尾部死区最高近 50%，是转移失败头号诱因）**：大小严格超 `Region / 2` 的对象持 `Heap_lock` 直接占用连续空闲区落入老年代。32 MiB 区下 18 MiB 平均大数组利用率仅 56.25%，在 80 GiB 堆 60 GiB 存活场景锁死 16.8 GiB[[29]](https://devblogs.microsoft.com/java/whats-the-deal-with-humongous-objects-in-java/)；高水位突发会瞬间打穿 `G1ReservePercent=10%` 引发 `Evacuation Failure: Allocation` 与 Full GC。
- **结论 4（OpenJDK 27 以 `G1IHOP` 替代旧参数，并借整周期采样根治自适应 IHOP 死循环）**：`InitiatingHeapOccupancyPercent` 已弃用并映射至 `G1IHOP`（默认 45）；`G1ConcurrentCycleTracker` 按整个并发周期统计算率并单独建模额外巨型峰值 `_peak_extra_humongous_occupancy_in_mark_cycle`，消除毛刺诱发的无限并发标记循环。
- **结论 5（JEP 523 实现全环境默认 G1，锁死年轻代是头号调优反模式）**：JDK 27 单核及小内存容器不再回退 Serial GC，默认将 `GCTimeRatio` 调至 24（4.0% GC CPU 目标）、`Min/MaxHeapFreeRatio` 放开至 0/100 交由 Sigmoid 扩缩堆[[23]](https://openjdk.org/jeps/523)[[30]](https://tschatzl.github.io/2026/08/10/jdk27-g1-serial-parallel-gc-changes.html)。生产只需设定堆界与 `MaxGCPauseMillis`（默认 200 ms），叠加 `-Xmn` 或 `-XX:NewRatio` 会关闭停顿预测。

全文沿结构、时序、成本、演进四维拆解 OpenJDK 27 G1 内核，随后附三起 2026 年公开事故、64 GiB 堆推演与 12 条生产 Runbook。

![G1内核演进：从单卡表DCQ到双卡表与全环境默认](assets/15-g1-gc-regions-rset-mixed-evacuation/fig-01.svg)

| 章节 | 回答的线上问题 | 核心机制 | 首选工具 |
|---|---|---|---|
| 第 1 章 | Region 大小怎么算，现代 RSet 为何不再是三阶表，双卡表如何编码状态 | `G1HeapRegion`、五级 `G1CardSet`、`G1CSetCandidateGroup`、`G1CardTable` | `-Xlog:gc+init,gc+remset=debug` |
| 第 2 章 | 双卡表怎么无锁切换，并发标记和 Mixed GC 的每一步停顿在做什么 | `G1ConcurrentRefineSweepState`、七阶段并发标记、含引用急回收、可中止 CSet | `-Xlog:gc+marking,gc+refine,gc+phases=debug` |
| 第 3 章 | 双卡表与 RSet 耗多少原生内存，巨型碎片和自适应 IHOP 如何量化，何时退化 Full GC | 双表 0.3906%、56.25% 巨型利用率、`G1IHOPControl` 公式、`Evacuation Failure` | `jcmd VM.native_memory` / `-Xlog:gc+ihop=debug` |
| 第 4 章 | JDK 9 到 27 G1 经历了哪些架构跃迁，线上参数到底该调哪些、禁调哪些 | JEP 248/307/344/346/423/475/522/523、`G1IHOP`、`GCTimeRatio=24` | `jcmd VM.flags` / `-Xlog:gc+ergo*=debug` |
| 第 5 章 | 熔断器触发转移失败、自适应 IHOP 死循环、弱引用锁死巨型对象如何定位与修复 | `G1OverLimitStrategy`、`G1ConcurrentCycleTracker`、`WeakProcessor` | `-Xlog:gc+humongous=debug` / JFR |
| 第 6 章 | 排查 G1 停顿毛刺、RSet 内存膨胀与 Full GC 退化时如何按指标逐项核查 | 12 项量化阈值、观测命令与止血处置 | `jcmd` / `-Xlog:gc*` / `async-profiler` |

---

## 第 1 章 · 结构：等大 Region、五级 G1CardSet 记忆集、分组共享与双卡表布局

传统分代收集器在虚拟地址空间上把年轻代与老年代划为固定连续区段，面对数十 GiB 堆时老年代整块滑动压缩动辄停顿数秒。G1 GC（Garbage-First）打破物理代界，把整块堆切分为数千个等大独立回收单元 `G1HeapRegion`，让年轻代与老年代退化为动态角色标签，再依托五级 `G1CardSet` 记忆集、块偏移表 `G1BlockOffsetTable` 与双卡表 `G1CardTable` 支撑任意子集的局部增量拷贝转移。

### 1.1 `G1HeapRegion` 规格边界、角色标签与块偏移表

OpenJDK 27 在 `G1HeapRegionBounds`（`src/hotspot/share/gc/g1/g1HeapRegionBounds.hpp`）中锁定了四项切分常量：`MIN_REGION_SIZE = 1 MiB`、`MAX_ERGONOMICS_SIZE = 32 MiB`、`MAX_REGION_SIZE = 512 MiB`（LP64 手动硬上限，32 位仍为 32 MiB）与 `TARGET_REGION_NUMBER = 2048`[[1]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/g1/g1HeapRegionBounds.hpp)[[12]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/g1/g1_globals.hpp)。启动时 `G1HeapRegion::setup_heap_region_size(MaxHeapSize)` 在未显式传入 `-XX:G1HeapRegionSize`（默认 0）的情况下，计算 `clamp(MaxHeapSize / 2048, 1 MiB, 32 MiB)` 并经 `round_up_power_of_2()` 向上圆整到 2 的幂次，随即确立全局 `GrainBytes`、`LogOfHRGrainBytes` 与 `CardsPerRegion`（由 `calc/15.py` 复算）：

| `-Xmx` 堆上限 | 默认 Region 尺寸 | Region 总数 | Humongous 阈值（严格大于） | 每 Region 卡数（512 B/卡） | `LogOfHRGrainBytes` |
|---|---|---|---|---|---|
| 1 GiB | 1 MiB | 1,024 | > 0.5 MiB | 2,048 | 20 |
| 4 GiB | 2 MiB | 2,048 | > 1.0 MiB | 4,096 | 21 |
| 16 GiB | 8 MiB | 2,048 | > 4.0 MiB | 16,384 | 23 |
| 32 GiB | 16 MiB | 2,048 | > 8.0 MiB | 32,768 | 24 |
| 64 GiB | 32 MiB | 2,048 | > 16.0 MiB | 65,536 | 25 |
| 128 GiB | 32 MiB | 4,096 | > 16.0 MiB | 65,536 | 25 |

在 `g1CollectedHeap.hpp` 中，`is_humongous(size_t word_size)` 采用严格大于比较 `word_size > _humongous_object_threshold_in_words`（阈值等于 `GrainWords / 2`）[[13]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/g1/g1CollectedHeap.cpp)。这是因为 TLAB 最大尺寸恰好封顶在 `GrainWords / 2`，严格大于保证 TLAB 自身绝不会被误判为巨型对象，巨型对象也不会混入 TLAB。但在 Java 代码侧，声明长度恰好为 `Region / 2` 的 `byte[]`（如 32 MiB 区下的 `new byte[16 * 1024 * 1024]`）即便在 JDK 27 默认紧凑对象头 `UseCompactObjectHeaders=true` 下（`byte[]` 数组头为 12 B、元素自偏移 12 起存储，无需先对齐至 16 B），总长 `12 B + 16 MiB` 经对象整体 8 B 尾部对齐后仍占 `16 MiB + 16 B`，依然越过红线落入 Humongous 通道。

每个物理区由 C-Heap 对象 `G1HeapRegion`（`src/hotspot/share/gc/g1/g1HeapRegion.hpp`）独立管理，核心元数据包括[[2]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/g1/g1HeapRegion.hpp)：

- **区间水位与可解析边界**：`_bottom`、`_end` 与 `Atomic<HeapWord*> _top` 界定已分配空间，多线程经 `par_allocate()` 执行无锁 CAS 指针碰撞；`Atomic<HeapWord*> _parsable_bottom` 在 Remark 卸载死亡类后到并发 Scrub 完成前临时抬升，其下方存在 `Klass*` 悬空的死对象残骸，只能借并发标记位图 `G1CMBitMap` 跳读活对象，待 Scrub 用 Filler 填平后才回落至 `_bottom`。
- **块偏移表 `G1BlockOffsetTable* _bot`**：年轻代整区搬移无需 BOT，老年代单独扫描某张 512 B 脏卡时，卡首地址常切在跨卡大对象中部。BOT 按每 512 B 卡 1 字节（占堆 0.1953%）记录字偏移或指数级回跳步长，使 GC 线程在数次访存内回溯定位覆盖卡首的对象头。
- **角色标签 `G1HeapRegionType _type`**：以位掩码编码 `FreeTag = 0`、`EdenTag = 2`、`SurvTag = 3`、`StartsHumongousTag = 4`、`ContinuesHumongousTag = 5`、`OldTag = 8`，单条位测试即可判别代际与巨型属性。
- **回收效率与区域钉住**：`Atomic<size_t> _garbage_bytes` 与 `size_t _incoming_refs` 喂给 Mixed GC 效率排序；`Atomic<size_t> _pinned_object_count` 聚合各线程 `G1RegionPinCache` 冲刷的 JNI Critical 计数，支撑 JEP 423 无锁区域钉住[[20]](https://openjdk.org/jeps/423)。

巨型对象独占从 `StartsHumongous` 起步的连续物理区，跨区部分标为 `ContinuesHumongous` 并回指首区；除末尾区外前序区 `_top` 顶死在 `_end`，末尾区对象尾到 `_end` 之间的空白地带既无法分配小对象，也不会在常规 Young/Mixed GC 中移动整理。

![G1等大分区内存剖面与巨型对象连续占用尾部浪费](assets/15-g1-gc-regions-rset-mixed-evacuation/fig-02.svg)

### 1.2 从旧三阶记忆集到五级 `G1CardSet` 与老年代分组共享

局部回收 Collection Set（CSet）时，收集器只需扫描「位于 CSet 外部却指向 CSet 内部」的老年代脏卡。早期教材常描述的 Sparse/Fine/Coarse 三阶 `OtherRegionsTable` 早已在 JDK 18 被淘汰；OpenJDK 27 采用五级无锁 `G1CardSet` 叠加五区候选组共享记忆集的双层结构[[3]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/g1/g1CardSet.hpp)[[14]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/g1/g1CollectionSetCandidates.hpp)。

`G1CardSet` 底层是无锁 `ConcurrentHashTable`（按源 Region 编号做键；当手动 Region 超过 32 MiB 致每区卡数越过 `uint16_t` 65,536 上限时，经堆区虚拟化 `log2_card_regions_per_heap_region` 拆为多个逻辑 `card_region` 键），单槽存储 64 位 `ContainerPtr`，借最低 2 位区分五种容器编码：

```text
ContainerPtr 64 位编码                 容器类型                  说明与升级路径
------------------------------------------------------------------------------------------
0x0000_0000_0000_0000 (nullptr)        FreeCardSet               Howl 桶初始空槽
XXXX_XXXX_XXXX_XXX00  (tag = 0x0)      ContainerInlinePtr        指针本体内联 3–5 张卡，零堆外分配
XXXX_XXXX_XXXX_XXX01  (tag = 0x1)      ContainerArrayOfCards     uint16_t 紧凑数组，10–256 卡
XXXX_XXXX_XXXX_XXX10  (tag = 0x2)      ContainerBitMap           仅驻留于 Howl 桶内的局部小位图
XXXX_XXXX_XXXX_XXX11  (tag = 0x3)      ContainerHowl             最多 8 桶分层容器数组
0xFFFF_FFFF_FFFF_FFFF (-1)             FullCardSet               整区或整桶全满哨兵，扫描全部卡
```

顶层粗化路径为 `InlinePtr` → `ArrayOfCards` → `Howl` → `Full`，Howl 桶内为 `Free` → `InlinePtr` → `ArrayOfCards` → `BitMap` → `Full`（顶层刻意省去整区位图，既避免局部热点写浪费大位图，又规避并发切换丢卡）。各容器核心细节见 `g1CardSetContainers.hpp`[[4]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/g1/g1CardSetContainers.hpp)：

1. **`G1CardSetInlinePtr` 64 位打包**：低 5 位为头部（2 位标签 `00` + 3 位计数 `SSS`），高 59 位按 `bits_per_card = log2(CardsPerRegion)` 塞入 `floor(59 / bits_per_card)` 张卡索引。8 MiB 区（14 bit/卡）内联 4 卡，32 MiB 区（16 bit/卡）内联 3 卡，绝大多数稀疏引用连一次 C-Heap 分配都不触发。
2. **`G1CardSetArray` 与位锁**：16 B 头部加 `uint16_t _data[N]`，借 `_num_entries` 最高位实现轻量自旋锁；上限 `G1RemSetArrayOfCardsEntries` 按 `max(2 * max_inline, 8 << log2(RegionMiB))` 自动设定（32 MiB 区为 256 卡、528 B）。
3. **`G1CardSetHowl` 与桶内 `G1CardSetBitMap`**：最多 `G1RemSetHowlMaxNumBuckets = 8` 桶，32 MiB 区单桶仅覆盖 8,192 卡（位图 1,040 B 而非整区 8,192 B）。单桶置位达 90%（7,372 卡）先升桶级 `Full`，整张 Howl 达 90%（58,982 卡）再升顶层 `Full`。
4. **奇数引用计数 `_ref_count` 无锁回收**：`G1CardSetContainer::_ref_count` 初值为 3（奇数），并发读线程借用前加 2、退出减 2；粗化替换摘除旧容器且计数减至 1（`Dead` 态）时，最后持有者清零最低位进入 `Reclaimed` 态归还 `G1MonotonicArena`，全程无锁免 ABA。

下表给出 LP64 下四种 Region 尺寸的 `G1CardSet` 精确规格（`calc/15.py` 复算）：

| Region 尺寸 | 每区卡数 / 位宽 | `InlinePtr` 上限（8 B） | `ArrayOfCards` 上限 / 体积 | `Howl` 桶数 / 结构体积 | 桶 `BitMap` 覆盖 / 体积 | 单桶 / 整区粗化 `Full`（90%） |
|---|---|---|---|---|---|---|
| 1 MiB | 2,048 / 11 bit | 5 卡 | 10 卡 / 36 B | 4 桶 / 48 B | 512 卡 / 80 B | 460 卡 / 1,843 卡 |
| 8 MiB | 16,384 / 14 bit | 4 卡 | 64 卡 / 144 B | 8 桶 / 80 B | 2,048 卡 / 272 B | 1,843 卡 / 14,745 卡 |
| 16 MiB | 32,768 / 15 bit | 3 卡 | 128 卡 / 272 B | 8 桶 / 80 B | 4,096 卡 / 528 B | 3,686 卡 / 29,491 卡 |
| 32 MiB | 65,536 / 16 bit | 3 卡 | 256 卡 / 528 B | 8 桶 / 80 B | 8,192 卡 / 1,040 B | 7,372 卡 / 58,982 卡 |

除单表压缩外，OpenJDK 24/25 完成了记忆集分组共享：所有年轻代区固定归属 `YoungRegionId = 1`，内部互指免记录；JDK 25 PR `#22015`（`JDK-8343782`）进一步在 Remark 阶段把将要同批 Mixed GC 转移的老年代候选区按最多 `G1OldCSetGroupSize = 5` 个打包为 `G1CSetCandidateGroup`，整组共用唯一一份 `G1CardSet` 并彻底省去同组老年代区之间的跨区条目。在 64 GiB 堆重度互联基准上，该改动将峰值 RSet 原生内存由约 2.0 GiB 降至约 0.75 GiB（降幅 62.5%）并压低 STW 合并耗时。

![G1CardSet五级记忆集粗化状态机取代旧三阶表](assets/15-g1-gc-regions-rset-mixed-evacuation/fig-03.svg)

### 1.3 `G1CardTable` 四态编码与 JEP 522 双卡表架构

业务线程无法在每次字段赋值时直接加锁修改 `G1CardSet`，需经 512 B `CardTable` 缓冲。JDK 26 之前 G1 仅有一张卡表，为防业务线程标脏与后台精炼线程清卡发生写缓冲重排丢卡，旧写后屏障不得不插入昂贵的 `StoreLoad` 栅栏、检查年轻代并将卡地址入队至线程局部脏卡队列（DCQ），整段 x86-64 屏障膨胀至约 50 条指令，成为 G1 吞吐落后 Parallel GC 的主因。

JDK 26 交付、OpenJDK 27 完整承载的 JEP 522 彻底删除了 DCQ 体系，改为在 `G1BarrierSet`（`g1BarrierSet.hpp`）内并行维护两张对称卡表[[6]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/g1/g1BarrierSet.hpp)：

- **`card_table()`（主卡表）**：当前专供业务线程经线程局部基址 `_card_table_base` 无锁标脏，零 `StoreLoad`、零入队、零年轻代判定。
- **`_refinement_table`（精炼表）**：当前专供后台精炼线程或 GC 停顿独立清扫；切表握手完成后无业务线程写入该表，精炼全程零细粒度同步。

配合双卡表，`G1CardTable::G1CardValues`（`g1CardTable.hpp`）用最低位（LSB）区分干净（1）与待扫（0）编码四类卡状态[[5]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/g1/g1CardTable.hpp)：

```text
卡字节二进制       枚举常量                      语义与生命周期
----------------------------------------------------------------------------------
0xFF (1111_1111)  clean_card                    干净卡（尚未被业务线程写入）
0x01 (0000_0001)  g1_card_already_scanned       STW 转移期已扫完毕，可选增量阶段免重扫
0x00 (0000_0000)  g1_dirty_card                 业务线程新标脏，待精炼或 GC 扫描
0x02 (0000_0010)  g1_to_cset_card               已知指向当前 CSet（粘性标签，免重复精炼）
0x04 (0000_0100)  g1_from_remset_card           STW 合并期从 RSet 写入（与业务脏卡率隔离）
```

精炼线程一旦在精炼表扫到某脏卡指向年轻代或当前 CSet，就在主卡表对应槽打上粘性 `0x02`；后续精炼再遇 `0x02` 直接原样转拷而不重扫卡内对象，留待下次 GC 统一处理。同时 `G1Arguments` 默认将 `UseCondCardMark` 设为 `true`，业务线程先 `cmpb` 判净再写入，既防止把粘性 `0x02` 冲回 `0x00`，又根除了 64 B 缓存行覆盖 32 KiB 堆扇区的伪共享写乒乓。

---

## 第 2 章 · 时序：JEP 522 双卡表握手切换、并发标记七步与可中止 Mixed GC 转移

静态结构就位后，接下来沿时间轴追踪四条并发与 STW 交织的主线：12 指令写后屏障与双卡表六步握手切换、并发标记七阶段、含引用巨型对象急回收守卫，以及可中止 Mixed GC 转移流水线。

### 2.1 12 指令写后屏障与 `G1ConcurrentRefineSweepState` 六步切换

经 JEP 475 延迟展开与 JEP 522 重构后，OpenJDK 27 x86-64 的 `generate_post_barrier()`（`src/hotspot/cpu/x86/gc/g1/g1BarrierSetAssembler_x86.cpp`）在默认 `UseCondCardMark = true` 下精确收敛为 12 条无锁指令（若编译期已知非空可省去第 5–6 条压至 10 条）[[7]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/cpu/x86/gc/g1/g1BarrierSetAssembler_x86.cpp)[[21]](https://openjdk.org/jeps/475)：

```text
; src/hotspot/cpu/x86/gc/g1/g1BarrierSetAssembler_x86.cpp::generate_post_barrier()
 1. movptr  tmp1, store_addr
 2. xorptr  tmp1, new_val                    ; 同 Region 过滤：高位地址异或
 3. shrptr  tmp1, LogOfHRGrainBytes          ; 右移 Region 对数位（32 MiB 为 25）
 4. jccb    equal, L_done                    ; 同 Region 内引用，直接返回
 5. testptr new_val, new_val                 ; 空值过滤
 6. jccb    equal, L_done                    ; 写入 null，直接返回
 7. movptr  tmp1, store_addr
 8. shrptr  tmp1, CardTable::card_shift()    ; 右移 9 位计算 512 B 卡索引
 9. addptr  tmp1, [r15_thread + card_table_base_offset] ; 加载线程局部主卡表偏置基址
10. cmpb    [tmp1], 0xFF (clean_card_val)    ; UseCondCardMark：仅在干净时写入
11. jccb    notEqual, L_done                 ; 已是 0x00 或粘性 0x02，跳过写事务
12. movb    [tmp1], 0x00 (dirty_card_val)    ; 标脏，零栅栏、零 DCQ、零 Runtime 调用
L_done:
```

后台精炼控制线程周期性按 `_pending_cards_from_gc + predict_dirtied_cards_rate_ms() * elapsed_ms` 估算主卡表待扫脏卡数[[11]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/g1/g1Policy.cpp)。一旦预测扫描耗时逼近 `G1RSetUpdatingPauseTimePercent`（默认 10%，即 200 ms 停顿目标下 20.0 ms 上限）且超每线程阈值 `G1PerThreadPendingCardThreshold`（默认 256 卡），控制线程即驱动 `G1ConcurrentRefineSweepState`（`g1ConcurrentRefine.hpp`）按严格单调的六步完成切换与清扫[[8]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/g1/g1ConcurrentRefine.hpp)：

1. **`SwapGlobalCT`**：暂离 `SuspendibleThreadSet`，持 `Threads_lock` 阻止并发新线程读旧指针，调用 `G1BarrierSet::swap_global_card_table()` 互换主卡表与精炼表指针。
2. **`SwapJavaThreadsCT`**：调用 `Handshake::execute(&G1SwapThreadCardTableClosure)`（JEP 312），让每条活跃 `JavaThread` 在各自轮询点微秒级刷新线程局部 `_card_table_base` 至新主卡表，无需全局 Safepoint；返回后不再有业务线程写旧表。
3. **`SynchronizeGCThreads`**：投递非安全点 VM 操作 `VMOp_G1RendezvousGCThreads`（`evaluate_at_safepoint() == false`），仅汇合并发 GC 线程以保证堆写入与切表视图内存可见，全程不暂停业务线程。
4. **`SnapshotHeap`（不可中断）**：记录所有非年轻代区当前 `top()` 到 `G1CardTableClaimTable`，锁死合法扫描边界。
5. **`SweepRT`**：按需唤醒精炼工作线程（上限 `G1ConcRefinementThreads`，默认等于 `ParallelGCThreads`）并行扫描精炼表：`0x02` 直接转拷到主卡表免解析，`0x00` 借 BOT 定位对象头并扫描引用，指向 CSet 在主卡表标 `0x02`，指向其他跟踪老年代组写入其 `G1CardSet`，随后把精炼表槽清回 `0xFF`。
6. **`CompleteRefineWork`（不可中断）**：汇总脏卡产出率与让步耗时反馈给 `G1Policy`，复位至 `Idle`。

步骤 1、2、3、5 均可被突发 GC 安全点中断；停顿期间 `handle_ongoing_refinement_at_safepoint()` 直接将精炼表残余脏卡与主卡表一并清扫并复位 `Idle`，确保零丢卡。

![JEP522双卡表无锁切换：线程局部握手取代脏卡队列](assets/15-g1-gc-regions-rset-mixed-evacuation/fig-04.svg)

### 2.2 并发标记循环七阶段与 SATB + TAMS 闭环

当老年代与巨型区占用越过 IHOP 阈值，G1 借道下一次常规 Young GC 触发 `Pause Young (Concurrent Start)`：在停顿末尾为各老年代与巨型区写入快照水位 `_top_at_mark_starts`（TAMS，其上新分配对象依 SATB 天然判活）、激活全局与线程 SATB 写前屏障队列、登记本轮新 Survivor 为 Root Regions，随后由 `G1MainMarker`（`g1ConcurrentMarkThread.cpp`）推进七个阶段[[9]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/g1/g1ConcurrentMarkThread.cpp)：

```cpp
// src/hotspot/share/gc/g1/g1ConcurrentMarkThread.cpp
void G1ConcurrentMarkThread::concurrent_mark_cycle_do() {
  if (phase_scan_root_regions()) return;                // Phase 1: 并发扫描 Survivor 根区
  if (phase_mark_loop()) return;                        // Phase 2: 并发标记 + Preclean + Remark STW
  if (phase_rebuild_and_scrub()) return;                // Phase 3: 并发重建候选组 RSet 与 Scrub
  if (phase_delay_to_keep_mmu_before_cleanup()) return; // Phase 4: MMU 平滑等待
  if (phase_cleanup()) return;                          // Phase 5: Cleanup STW 敲定 Mixed GC
  if (phase_clear_cld_claimed_marks()) return;          // Phase 6: 并发清理 CLD 认领标记
  phase_clear_bitmap_for_next_mark();                   // Phase 7: 并发清零标记位图
}
```

1. **阶段 1 · `Concurrent Scan Root Regions`**：`ConcGCThreads`（默认 `max((ParallelGCThreads + 2) / 4, 1)`）并发扫描 Survivor 根区指向老年代的目标并在 `G1CMBitMap` 置位。此步须在下一次 Young GC 覆写 Survivor 前完成，否则下轮 Young GC 会陷入 `Wait for Root Region Scan` 等待。
2. **阶段 2 · `Concurrent Mark Loop`**：包含并发根遍历 `Mark From Roots`（每 `G1ConcMarkStepDurationMillis = 10.0 ms` 让步配合安全点；SATB 线程缓冲 `G1SATBBufferSize = 1024` 经本地过滤后保留超 `60%` 才提交全局；若 `G1CMMarkStack` 溢出则在 Remark 触发重启直至收敛）、`Concurrent Preclean`（默认开启，并发预清理已发现弱引用减轻 Remark 停顿）、MMU 窗口平滑等待，以及关键的 STW `Pause Remark`——排空残余 SATB、关闭写前屏障、完成四类引用处理与类卸载、当场零拷贝释放全空老年代与巨型区，并筛选存活率低于 `G1MixedGCLiveThresholdPercent = 85%` 的老年代区打包为 5 区 `G1CSetCandidateGroup`。
3. **阶段 3 · `Concurrent Rebuild Remembered Sets and Scrub Regions`**：由于非候选老年代平时不跟踪 RSet，此阶段并发扫活对象仅为新候选组重建 `G1CardSet`，同时把 `_parsable_bottom` 下方的死亡空洞写为可解析 Filler 并复位 `_parsable_bottom`。
4. **阶段 4 与 阶段 5 · `Pause Cleanup`（STW，通常 1–3 ms）**：经 MMU 平滑后核对候选组总可回收字节是否超过 `G1HeapWastePercent`（默认 5% 堆容量）；不足则直接跳过 Mixed GC 保持 Young-only，超过则切换至空间回收期。
5. **阶段 6 与 阶段 7 · 并发收尾**：异步清理类加载器认领位与清零位图；若标记刚启动后内存压力回落，G1 亦可通过 `Concurrent Undo Cycle` 跳过阶段 1–5 直接收尾止损。

### 2.3 含引用巨型对象的急回收（Eager Reclaim）时序守卫

长期以来 G1 急回收仅敢在 Young GC 中回收不含引用的原始类型数组（`typeArray`）。OpenJDK 26 合入、OpenJDK 27 默认启用的 PR `#27525`（`JDK-8048180`）将其正式扩展至含对象引用的巨型数组与大对象（`Object[]`、`String[]` 等）[[25]](https://github.com/openjdk/jdk/pull/27525)。

在 `g1YoungCollector.cpp` 与 `g1YoungGCPostEvacuateTasks.cpp` 中，急回收经历三步守卫：
1. **候选提名**：未被并发标记位图标活、`pinned_count == 0`、入向 RSet 条目数 `rem_set->occupied() <= G1EagerReclaimRemSetThreshold`（默认对齐 `G1RemSetArrayOfCardsEntries`，如 32 MiB 区为 256 卡）。
2. **含引用对象的 SATB 守卫**：原始数组随时具备资格；非 `typeArray` 巨型对象仅在「当前不在并发标记期，或该对象分配于并发标记启动之后（`bottom == TAMS`）」时获准提名，杜绝抢先销毁标记前已存大数组而破坏 SATB 弱三色不变式的风险。
3. **转移验活与零拷贝归还**：若整场 Young GC 扫描全部强根、代码根、脏卡及自身稀疏 RSet 均无人触达，末尾 `EagerlyReclaimHumongousObjectsTask` 清空所跨全部 `StartsHumongous` + `ContinuesHumongous` 区的双卡表并直接归还空闲链表。

### 2.4 可中止 Mixed GC（JEP 344）与并行转移流水线

进入空间回收期后，G1 连续发动多轮 Mixed GC，每轮搬移的老年代区数由 `g1Policy.cpp` 上下夹逼：下界 `calc_min_old_cset_length() = ceil(num_initial_candidates / G1MixedGCCountTarget)`（默认 8 轮推进完），上界 `calc_max_old_cset_length() = ceil(committed_regions * G1OldCSetRegionThresholdPercent / 100)`（默认 10%）。在 32 GiB 堆（2,048 × 16 MiB 区）选出 400 个老年代候选区（80 个 5 区组）时，单轮老年代数严格落在 `[50, 205]`（`calc/15.py`）。

JEP 344 将单次 Mixed GC 拆为必选与可选两段[[18]](https://openjdk.org/jeps/344)：必选段包含全部年轻代与约 80% 预算老年代组，经 `merge_heap_roots(true)` 合并卡表（标 `0x04`）后由 `ParallelGCThreads` 并行扫根、借助每线程 PLAB 拷贝转发（并经 `G1ParScanThreadState` 双端队列工作窃取与 `PartialArraySplitter` 大数组切分防长尾），扫完的卡翻转为 `0x01`；必选段结束后，G1 实测剩余停顿预算，在可选段（剩余约 20% 候选组）逐批执行增量扫描与转移，遇到 `0x01` 卡直接跳过，一旦逼近 `MaxGCPauseMillis` 立即中止并将剩余候选组顺延下轮。

![并发标记与混合回收全时序：从初始标记到可中止转移](assets/15-g1-gc-regions-rset-mixed-evacuation/fig-05.svg)

---

## 第 3 章 · 成本：双卡表与记忆集内存、巨型对象内部碎片、自适应 IHOP 与 Full GC 退化边界

下面按 OpenJDK 27 源码公式与 `calc/15.py` 复算结果，逐一量化 G1 的原生内存、巨型碎片、自适应 IHOP / 扩缩堆与 Full GC 退化四类工程成本。

### 3.1 双卡表、位图、BOT 与 `G1CardSet` 的原生内存明细

容器部署规划 RSS 上限时，G1 除 Java 堆外还存在四项主要原生内存（NMT `GC` 与 `GCCardSet` 类别）：双卡表固定占堆 $`2/512 = 0.3906\%`$（4.0 MiB/GiB）、单张并发标记位图固定占堆 $`1/64 = 1.5625\%`$、块偏移表 BOT 固定占堆 $`1/512 = 0.1953\%`$，三项固定元数据合计严格为堆容量的 2.1484%（下表由 `calc/15.py` 复算）：

| Java 堆容量（`-Xmx`） | 旧单卡表（0.1953%） | JEP 522 双卡表（0.3906%） | 并发标记位图（1.5625%） | 块偏移表 BOT（0.1953%） | 三项固定元数据合计（2.1484%） |
|---|---|---|---|---|---|
| 16 GiB | 32.0 MiB | 64.0 MiB | 256.0 MiB | 32.0 MiB | 352.0 MiB |
| 32 GiB | 64.0 MiB | 128.0 MiB | 512.0 MiB | 64.0 MiB | 704.0 MiB |
| 64 GiB | 128.0 MiB | 256.0 MiB | 1,024.0 MiB | 128.0 MiB | 1,408.0 MiB |
| 120 GiB | 240.0 MiB | 480.0 MiB | 1,920.0 MiB | 240.0 MiB | 2,640.0 MiB |

动态部分为 `G1CardSet` 记忆集：借助五级容器与 JDK 25 五区共享（PR `#22015`），64 GiB 堆重度互联基准的峰值 RSet 内存由约 2.0 GiB 降至约 0.75 GiB（降幅 62.5%，仅占堆 1.17%），常规业务多处于堆容量的 1–3%，且后台按 1 ms 步长异步归还多余空闲段仅留 10% 缓冲。在吞吐侧，JEP 522 将 x64 写后屏障由约 50 条指令砍至 12 条（降幅 76.0%）且去除了 `StoreLoad` 与 DCQ，为引用写密集应用带来 5–15% 吞吐增益（低写应用最高 5%）。

![G1三大核心结构成本对照：内存占比、CPU与停顿边界](assets/15-g1-gc-regions-rset-mixed-evacuation/fig-06.svg)

### 3.2 Humongous 巨型对象的内部死区与外部碎片代价

大小为 $`S > R/2`$ 的对象向上取整占满 $`\lceil S / R \rceil \cdot R`$ 字节，每当 $`S`$ 刚越过 $`R/2`$ 或 $`R`$ 时利用率跌落至近 50%。Microsoft Java Engineering Group 2022 年在 80 GiB 堆、32 MiB Region（门槛 16 MiB）上的 HyperAlloc 实测给出了极具警示性的量化边界：

- **混合负载（60 GiB 存活，其中 36% 即 21.6 GiB 为均值 18 MiB 巨型对象）**：单区利用率仅 $`18 / 32 = 56.25\%`$（每区浪 14 MiB），21.6 GiB 有效数据实际占据 $`21.6 / 0.5625 = 38.4\text{ GiB}`$，硬生生锁死 16.8 GiB 不可用尾部死区，令全堆在 Full GC 后依然高达 76.8 GiB（约 77 GiB）。
- **极端临界负载（60 GiB 全为 16–18 MiB 均值 17 MiB vs 30–32 MiB 对象）**：前者利用率仅 53.125%，理论需堆 $`60 / 0.53125 = 112.94\text{ GiB}`$，在 80 GiB 堆上约 5 秒即抛 `OutOfMemoryError`；而尺寸更大的 30–32 MiB 对象利用率达 96.88%（仅需 61.9 GiB），反而稳定无恙。

此外，跨区巨型对象（$`S > R`$）还承受外部连续空闲碎片与 `Heap_lock` 全局串行搜表争用两重代价——哪怕全堆总空闲率仍有 30%，只要棋盘碎片割裂了连续空闲区，同样会立刻逼出扩堆乃至 Full GC。

### 3.3 自适应 IHOP（`G1IHOPControl`）、停顿预测与 Sigmoid 扩缩堆方程

OpenJDK 27 默认开启 `-XX:+G1UseAdaptiveIHOP`：在前 `G1AdaptiveIHOPNumInitialSamples = 3` 轮样本收齐前暂以静态 `G1IHOP = 45%` 启动，随后由 `G1IHOPControl::old_gen_threshold_for_conc_mark_start()`（`g1IHOPControl.cpp`）求解动态阈值[[10]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/g1/g1IHOPControl.cpp)：

$$
T_{\text{eff}} = \min\!\left(C_{\max} \cdot \frac{100 - R_{\text{res}} - W_{\text{heap}}}{100},\; T_{\text{target}} \cdot \frac{100 - W_{\text{heap}}}{100}\right)
$$

$$
T_{\text{IHOP}} = \max\!\left(0,\; T_{\text{eff}} - \left(Y_{\text{exp}} + \hat{t}_{\text{cycle}} \cdot \hat{r}_{\text{old}} + \hat{H}_{\text{peak}}\right)\right)
$$

其中 $`R_{\text{res}} = 10\%`$、`G1HeapWastePercent` $`W_{\text{heap}} = 5\%`$（满扩有效上限 $`T_{\text{eff}} = 85\%`$），$`Y_{\text{exp}}`$ 为首次 Mixed GC 年轻代预留，$`\hat{t}_{\text{cycle}}`$ 与 $`\hat{r}_{\text{old}}`$ 分别为预测并发周期壁钟时长与非巨型老年代晋升速率，$`\hat{H}_{\text{peak}}`$ 为 OpenJDK 27 新增的并发期额外巨型峰值预测。带帽预测值经 `G1Predictions` 按 `mean + ((100 - G1ConfidencePercent) / 100) * stddev`（默认系数 0.50）求解。32 GiB 堆（$`T_{\text{eff}} = 27.20\text{ GiB}`$）代入 `calc/15.py`：平稳负载（年轻代 6.40 GiB、周期 2.5 s、晋升 400 MiB/s、巨型峰值 512 MiB）将阈值抬升至 19.32 GiB（占堆 60.39%，高于静态 45% 的 14.40 GiB）；而旧版短间隔采样遇 8,000 MiB/s 毛刺会把阈值砸穿至 0.77 GiB（2.40%），诱发无限并发标记循环。

Mixed GC 选区排序同样依预测模型给出每毫秒回收字节效率：

$$
\text{Efficiency}(r) = \frac{\text{reclaimable\_bytes}(r)}{t_{\text{merge\_scan}}(\text{incoming\_refs}(r)) + t_{\text{other}}(1) + t_{\text{copy}}(\text{live\_bytes}(r))}
$$

而在堆自动扩缩侧，OpenJDK 27 将 G1 默认 `GCTimeRatio` 调至 24（目标 GC CPU 占比 $`1/(1+24) = 4.0\%`$，原 12 对应 7.69%）、`MinHeapFreeRatio`/`MaxHeapFreeRatio` 放宽至 0/100。`g1HeapSizingPolicy.cpp` 围绕 4.0% 设 `G1CPUUsageDeviationPercent = 25%` 容差带，短期超限累计过 `G1CPUUsageExpandThreshold = 4` 触发扩堆（基准取 `min(未提交空间 × G1ExpandByPercentOfAvailable(20%), 已提交空间)`，再乘 Sigmoid 缩放因子 `[0.2, 2.0]`，单次最高可达未提交空间的 40%），长期低谷破 `-G1CPUUsageShrinkThreshold = -8` 触发缩堆（单次上限为可回收空闲区的 `G1ShrinkByPercentOfAvailable = 50%`），并借拐点 1.0、陡度 6.0 的 Logistic Sigmoid 曲线 $`1 / (1 + e^{-6(\delta - 1)})`$ 平滑调制步长，消除锯齿扩缩。

### 3.4 `Evacuation Failure`（`Allocation` / `Pinned`）与五阶段并行 Full GC 退化链

OpenJDK 27 在 `g1YoungCollector.cpp` 日志中将昔日笼统的 `(To-space Exhausted)` 精确拆为两类转移失败：

- **`Evacuation Failure: Pinned`（区域钉住）**：JEP 423 淘汰了全局阻断 GC 的 `GCLocker`；遇 `_pinned_object_count > 0` 的区直接原地保留转 Old，若存活率低于 `G1RetainRegionLiveThresholdPercent = 85%` 则纳入 Retained 候选在后续最多 `G1NumCollectionsKeepPinned = 8` 轮 GC 中趁解钉回收，零全局卡顿。
- **`Evacuation Failure: Allocation`（目标空间耗尽）**：空闲区枯竭致存活对象原地自转发，停顿尾部追加昂贵的 `RestoreRetainedRegions` 任务（每工作线程按 16 块并行擦除自转发头、重建 BOT）并使年轻代原地转老。

若随后的分配请求依然无解，`G1CollectedHeap::satisfy_failed_allocation()`（`g1CollectedHeap.cpp`）按四级阶梯升级：（1）安全点内重试与 `expand_and_allocate()` 扩堆；（2）常规五阶段并行 Full GC（`G1FullCollector::collect()`，自 JEP 307 演进：Phase 1 Mark → Phase 2 Prepare 跳过极高活区 → Phase 3 Adjust 修正指针 → Phase 4 Compact 滑动压缩 → Phase 5 Reset 元数据）[[15]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/g1/g1FullCollector.cpp)[[17]](https://openjdk.org/jeps/307)；（3）常规压缩仍缺连续区时，在同一安全点追加最大压缩 Full GC（`maximal_compaction = true`，清空全部 `SoftReference` 并强压所有非钉住区含搬移巨型对象）；（4）仍失败或触及 `UseGCOverheadLimit`（JDK 26 起 G1 原生支持）即抛 `OutOfMemoryError`。

![转移失败到并行FullGC的退化链与区域钉住分流路径](assets/15-g1-gc-regions-rset-mixed-evacuation/fig-07.svg)

---

## 第 4 章 · 演进：从 JDK 9 默认化到 JDK 26/27 双卡表、区域钉住与全环境默认调优策略

纵览 JDK 9 至 JDK 27 的十余年迭代，HotSpot 团队把早期 G1 在最坏停顿、原生内存、JNI 临界区、JIT 编译、写屏障吞吐与小容器覆盖上的全部短板逐一重写。

### 4.1 从 JDK 9 到 JDK 27 的九座核心里程碑

| 版本 | JEP / 核心 PR | 解决的历史痛点 | 关键工程变化与量化结果 |
|---|---|---|---|
| JDK 9 | JEP 248[[16]](https://openjdk.org/jeps/248) | Parallel GC 大堆 Full GC 停顿数秒不可控 | G1 首次在 32/64 位 Server 环境取代 Parallel 成为默认 GC |
| JDK 10 | JEP 307 | G1 退化 Full GC 为单线程，大堆停顿数十秒 | Full GC 改为 `ParallelGCThreads` 四阶段并行滑动压缩 |
| JDK 12 | JEP 344 | Mixed GC 预测偏乐观时中途无法刹车 | CSet 拆为必选（约 80%）与可选（约 20%），超时可中止 |
| JDK 12 | JEP 346[[19]](https://openjdk.org/jeps/346) | 云原生容器低峰期长期霸占宿主机 RSS | `G1PeriodicGCInterval` 定期触发并发周期并 `uncommit` 空闲区 |
| JDK 22 | JEP 423 | JNI Critical 持 `GCLocker` 锁死全局 GC 致假 OOM | 引入每区 `_pinned_object_count` 区域钉住免全局阻塞 |
| JDK 24 | JEP 475 | C2 早期展开 G1 屏障增 10–20% 编译耗时 | 屏障展开后移至机器码发射期，简化 IR 并加速预热 |
| JDK 25 | PR `#22015` | 老年代每区独立 `G1CardSet` 内存与合并耗时高 | 最多 5 老年代区共用 1 份 `G1CardSet`，64 GiB 堆峰值 RSet 降 62.5% |
| JDK 26 | JEP 522 & PR `#27525` | 单卡表 DCQ + `StoreLoad` 吞吐代差；含引用大数组难急回收 | 双卡表握手将 x64 屏障压至 12 指令（吞吐 +5–15%）；含引用巨型对象支持急回收 |
| JDK 27 | JEP 523 & PR `#31189` | 小容器回退 Serial GC 致行为割裂；IHOP 毛刺失控 | 全环境唯一默认 G1；`G1IHOP` 取代旧参；`GCTimeRatio=24`；`CycleTracker` 稳态建模 |

### 4.2 迁移 OpenJDK 27 时需纠偏的四条过时调优惯性

1. **`-XX:InitiatingHeapOccupancyPercent` 已弃用，新脚本改写 `-XX:G1IHOP`**：OpenJDK 27 将旧参数标为 JDK 27 弃用、JDK 28 废止、JDK 29 移除，并在内部别名映射至 `G1IHOP`（默认 45）。
2. **旧版脏卡队列精炼参数已全部删除**：`G1ConcRefinementGreenZone`/`YellowZone`/`RedZone` 与 `G1UpdateBufferSize` 随 JEP 522 移除 DCQ 彻底消失，传入会直接启动失败；精炼节奏现由 `G1RSetUpdatingPauseTimePercent = 10%` 与 `G1PerThreadPendingCardThreshold = 256` 自动闭环。
3. **单核小容器告别 Serial GC，无需再配空闲率参数**：JEP 523 让 1 vCPU / <1,792 MiB 容器默认即用 G1，叠加 `UseCondCardMark=true`、`GCTimeRatio=24`、`MinHeapFreeRatio=0` 与 `MaxHeapFreeRatio=100`，直接交由 GC CPU 压力自适应扩缩堆。
4. **手动 Region 上限虽达 512 MiB，仍以 1,000–4,000 分区为佳**：自动启发式继续封顶 32 MiB 以保留 Cleanup 发现整空区的灵敏度，仅在百 GiB 以上超大堆或存在无法拆分的 17–30 MiB 刚性数组时才建议手动提档至 64 MiB。

### 4.3 生产调优四问与头号反模式

线上调优遵循自顶向下四步：先查 Humongous 分配（优先业务侧改分块缓冲，其次才上调 `G1HeapRegionSize`）；再治 `Evacuation Failure: Allocation` 或 Full GC（抬高 `G1ReservePercent` 至 15–20、适度压低 `G1IHOP` 或增配 `ConcGCThreads`）；再看 Mixed GC 停顿长尾（若在 50–200 ms 目标区反复超标，上调 `G1MixedGCCountTarget` 至 12–16 或放宽 `G1HeapWastePercent` 至 8–10）；最后辨清物理边界——若硬性要求 P999 停顿小于 10 ms，切勿把 `MaxGCPauseMillis` 硬压到 10 ms 挤死年轻代，而应切往分代 ZGC 或 Shenandoah。全流程中最具破坏力的反模式是同时设置 `-Xmn`、`-XX:NewSize`/`-XX:MaxNewSize` 或 `-XX:NewRatio`，此举会让 `use_adaptive_young_list_length()` 返回 `false`，直接瘫痪 G1 停顿预测模型。

![G1生产调优四问：先治巨型分配，再稳IHOP与停顿预算](assets/15-g1-gc-regions-rset-mixed-evacuation/fig-08.svg)

---

## 第 5 章 · 典型故障与公开事故：巨型数组打穿预留区、自适应 IHOP 死循环与弱引用阻断急回收

机制剖析是否站得住脚，最终要放到真实线上事故与 HotSpot 源码缺陷中检验。下面复盘三起 2026 年公开记录的真实故障与内核缺陷，并附一份 64 GiB 堆混合负载的量化推演算例。

### 5.1 【公开事故】Elasticsearch 真实内存熔断器连发 490–570 个巨型数组打穿预留区引发转移失败（2026）

2026 年 9 月，Elasticsearch 公开登记了核心熔断器事故 Issue `#160449`，并于 10 月由 PR `#160450` 修复[[26]](https://github.com/elastic/elasticsearch/issues/160449)。

- **现场配置与现象**：生产节点配 120 GiB 堆、32 MiB Region（共 3,840 区）、`G1ReservePercent = 10`（384 区即 12.0 GiB），熔断上限 `indices.breaker.total.limit: 85%`（仅余 576 空闲区即 18.0 GiB）。逼近红线时 `G1OverLimitStrategy` 试图温和诱导一次 Young GC，结果每次连配 490–570 个巨型区（15.31–17.81 GiB），诱导出的 Young GC 当场报 `To-space exhausted` 转移失败，随即坠入兜底 `Pause Full (System.gc())`。
- **源码级根因**：该策略循环分配半区巨型数组（上限为估算空闲区数加 1），但巨型分配直接从全局空闲表切走 Region。经 `calc/15.py` 复算，576 空闲区被吞掉 490–570 个后仅余 6–86 个，瞬间击穿 384 区预留防线（8 GiB 以上默认 `G1ReservePercent=25` 配 95% 熔断线时剩余空间更小），复现压测中约五分之一触发演变为转移失败。
- **修复与启示**：PR `#160450` 仅保留首轮 1 次巨型分配，后续改为 `region / 4 - 64` 字节普通数组走 Eden 通道——迅速触发安全 Young GC 且零拷贝死亡，不再侵占转移目标区。高水位 G1 堆上切忌用大数组探测或诱导 GC。

![熔断器巨型数组突发打穿预留区引发转移失败全过程](assets/15-g1-gc-regions-rset-mixed-evacuation/fig-09.svg)

### 5.2 【公开事故】OpenJDK G1 自适应 IHOP 短间隔离群毛刺拉爆预测速率诱发无限并发标记循环（2026）

2026 年 5 月，OpenJDK HotSpot 在 PR `#31189`（`JDK-8379846`）中修复了一起自适应 IHOP 死循环缺陷[[27]](https://github.com/openjdk/jdk/pull/31189)。

- **故障现象**：存在周期性流量脉冲或突发巨型分配的服务，即使老年代占用未吃紧且突发早已结束，G1 仍背靠背连续发起 `Concurrent Mark Cycle` 与无意义 Mixed GC，持续消耗 `ConcGCThreads` CPU。
- **源码级根因**：修复前 `G1IHOPControl` 按每次极短 Mutator 间隔算瞬时分配速率并喂入 `TruncatedSeq`。突发把两次 Young GC 间隔压至几十毫秒时，极小分母制造高出均值 10–20 倍的离群样本，同时抬高 `mean` 与 `stddev`，把 `mean + 0.5 * stddev` 预测增量推高并将老年代启动阈值砸至近 0%（32 GiB 堆算例从 60.39% 跌至 2.40%）；短命巨型对象亦被错算为常驻晋升速率。
- **修复落地（OpenJDK 27 基线）**：PR `#31189` 引入 `G1ConcurrentCycleTracker` 改按整个并发周期（扣除 STW）统计算率，并将压力拆解为非巨型晋升速率 `_old_non_humongous_alloc_rate` 与并发期额外巨型净峰值 `_peak_extra_humongous_occupancy_in_mark_cycle` 两项独立预测。

### 5.3 【公开事故】OpenJDK G1 WeakProcessor 误保活巨型候选区阻断急回收与 JFR 旧对象采样叠加泄漏（2026）

2026 年 3 月，OpenJDK HotSpot 在 PR `#30182`（`JDK-8378331`，联动 `JDK-8378336`）中修复了急回收阻断缺陷[[28]](https://github.com/openjdk/jdk/pull/30182)。

- **故障现象**：开启 JFR `OldObjectSample` 泄漏采样或存在弱引用指向巨型数组时，已失强引用、本应在 Young GC 经 Eager Reclaim 释放的巨型对象长期滞留老年代，持续抬高占用并诱发频繁并发标记。
- **源码级根因**：Young GC 扫描内部弱 `OopStorage`（含 `Weak JFR Old Object Samples`）与四类 `Reference` 时，旧版 `IsAlive` 闭包见巨型候选区位于 CSet 之外即直接返回 `true`，触发 `KeepAlive` 注销其急回收资格，令本为低开销观测而开的 JFR 弱采样反成锁死巨型对象的隐形强根。
- **修复与启示**：PR `#30182` 令闭包正确识别 `is_humongous_reclaim_candidate`，仅被弱根触达即判死并清空弱槽，放行 `EagerlyReclaimHumongousObjectsTask` 当场释放。线上见开 JFR 后巨型区释放停滞时，查 `-Xlog:gc+humongous=debug` 的候选与释放计数差即可定位。

### 5.4 【示意】64 GiB 堆混合 RPC 与 18 MiB 响应大数组叠加引发转移失败的量化推演

以下为按机制构造的示意场景，数字为算例，均由 `calc/15.py` 中的 `calc_synthetic_scenario()` 复算。设某检索聚合服务运行于 32 vCPU 容器，参数 `-Xms64g -Xmx64g -XX:+UseG1GC`（OpenJDK 27 默认配置）：

1. **稳态几何**：64 GiB 堆切为 2,048 个 32 MiB Region（巨型门槛 >16.0 MiB），`G1ReservePercent = 10` 对应 204 预留区（6.375 GiB）；稳态常驻老年代占 900 区（28.125 GiB），自适应年轻代占 480 区（15.00 GiB），空闲 668 区。
2. **大响应突发与死区**：高峰每秒拼装 120 个 18 MiB 连续 `byte[]` 直落 `StartsHumongous`，平均在途 4 s 致峰值驻留 480 个：有效载荷仅 $`480 \times 18\text{ MiB} = 8.44\text{ GiB}`$，却占 480 区即 15.00 GiB（尾部死区 6.56 GiB），总已用达 1,860 区，空闲区缩减至 188 个，跌破 204 预留红线。
3. **连锁转移失败**：Eden 满触发 Young GC（按 25% 存活率需 120 目标区），安全点前几十毫秒并发又抢走 80 区，仅余 108 < 120。日志报 `Evacuation Failure: Allocation` 并原地自转发转老；紧随其后的巨型分配失败坠入 `satisfy_failed_allocation()` 触发数秒并行 Full GC。
4. **治本与治标对比**：手动升 `G1HeapRegionSize` 至 64 MiB 会使分区数减半至 1,024 导致老年代粒度变粗；而应用侧改为 2 MiB 分块缓冲池后零巨型分配，同样 8.44 GiB 载荷仅占 270 普通区（省 210 区即 6.56 GiB 死区），空闲区回升至 398 个（近预留线两倍），免加内存消除转移失败。

---

## 第 6 章 · Runbook：G1 GC 生产观测、参数基线与故障止血 12 项核查清单

以下 12 项核查覆盖启动基线、巨型碎片、双卡表与 RSet、并发标记与 Mixed GC 及退场红线，均配 OpenJDK 27 实操命令与量化阈值。

- [ ] **1. 核验 OpenJDK 27 实际生效参数与反模式拦截**：执行 `jcmd <pid> VM.flags -all | grep -E 'UseG1GC|G1HeapRegionSize|G1IHOP|MaxGCPauseMillis|G1ReservePercent|UseCondCardMark|GCTimeRatio|NewSize|NewRatio'`；确认 `UseG1GC=true`、`UseCondCardMark=true`、`GCTimeRatio=24`，且不存在人工锁死的 `-Xmn`、`NewSize`/`MaxNewSize` 或 `NewRatio`（检出即移除以恢复停顿预测）。
- [ ] **2. 检查 Region 尺寸与分区总数是否健康**：通过 `-Xlog:gc+init` 核对 `Heap Region Size`；确认全堆分区数位于 1,024–4,096 区间。若 >128 GiB 超大堆导致 32 MiB 默认分区超 4,096 个，或存在无法拆分的 17–30 MiB 刚性数组，评估显式设为 `-XX:G1HeapRegionSize=64m` 并压测 P99 停顿。
- [ ] **3. 部署生产级分维度 G1 统一日志**：追加 `-Xlog:gc*,gc+ihop=debug,gc+humongous=info,gc+remset=info:file=/var/log/jvm/gc-%p.log:time,uptime,level,tags:filecount=10,filesize=100M`；避免生产常驻 `trace` 级别，日志落盘至独立高速盘防同步刷盘拉长 TTSP。
- [ ] **4. 监测 Humongous 触发占比与急回收命中率**：统计日志中 `G1 Humongous Allocation` 频次与 `Humongous regions: X->Y`；若巨型触发占总 Young GC 超 10% 或急回收释放率长期低于 30%，临时开 `-Xlog:gc+humongous=debug` 并用 JFR / `async-profiler -e alloc` 抓超 `Region/2` 分配栈，优先改为分块数组。
- [ ] **5. 区分 `Evacuation Failure: Allocation` 与 `Pinned` 精准止血**：检索日志 `Evacuation Failure` 尾缀；任何非零 `Allocation` 均为红灯，立即查空闲区水位与巨型突刺，调高 `-XX:G1ReservePercent=15`（或 20）并压低 `-XX:G1IHOP`；若高频 `Pinned` 致 Retained 区超 8 轮不释放，用 `jstack`/JFR 定位持 `GetPrimitiveArrayCritical` 的 JNI 库并迁至 FFM API。
- [ ] **6. 观测 JEP 522 双卡表精炼开销与 `Scan Heap Roots` 占比**：开 `-Xlog:gc+refine=info,gc+phases=debug` 核查 `Merge Heap Roots` 与 `Scan Heap Roots` 耗时；正常之和低于单次停顿 15%（默认待扫脏卡预算为 `G1RSetUpdatingPauseTimePercent=10%` 即 20.0 ms）。长期超 25% 时核查是否误关 `-XX:-G1UseConcRefinement` 或存在极端跨区热点写。
- [ ] **7. 巡检 `GCCardSet` 原生内存与 `Howl->Full` 粗化计数**：运行 `jcmd <pid> VM.native_memory summary` 观察 `GC`/`GCCardSet`，排查窗口叠加 `-XX:+UnlockDiagnosticVMOptions -XX:G1SummarizeRSetStatsPeriod=20 -Xlog:gc+remset=trace` 采样粗化统计；若 `GCCardSet` 超 Java 堆 5% 或 `Howl->Full` 陡增，拆散老年代高入度全局单例缓存扇入。
- [ ] **8. 验证自适应 IHOP 收敛稳态并防范无限并发标记**：查看 `-Xlog:gc+ihop=debug` 的 `old-gen threshold` 与 `predicted peak extra humongous occupancy`；若稳态启动阈值长期低于 15% 且背靠背触发并发标记（GC CPU 超 10%），确认是否升级至含 `JDK-8379846` 的 OpenJDK 27，临时可用 `-XX:-G1UseAdaptiveIHOP -XX:G1IHOP=35` 锁稳止血。
- [ ] **9. 拦截标记栈溢出重启与 Root Region Scan 等待长尾**：检索 `Concurrent Mark Restart for Mark Stack Overflow` 与 `Wait for Root Region Scan`；出现溢出立即调大 `-XX:MarkStackSize=16M -XX:MarkStackSizeMax=512M` 消除重标；频繁等待根区扫描时适度提高 `-XX:ConcGCThreads`（不超过物理核数一半）。
- [ ] **10. 校准 Mixed GC 停顿长尾与候选区推进速率**：解析 `Pause Young (Mixed)` P99 耗时与可选段中止率；若停顿反复超 `MaxGCPauseMillis` 的 1.5 倍且必选段已耗尽预算，将 `-XX:G1MixedGCCountTarget` 从 8 调至 12–16，或将 `-XX:G1HeapWastePercent` 从 5 放宽至 8–10 跳过尾部低垃圾率区。
- [ ] **11. 区分潮汐弹性服务与低延迟核心服务的归还策略**：波峰波谷落差大的云原生微服务在 `-Xms < -Xmx` 下设 `-XX:G1PeriodicGCInterval=300000`（5 分钟）并保持默认 `-XX:+G1PeriodicGCInvokesConcurrent` 与负载门槛自动 `uncommit` 归还 RSS；延迟极敏感核心在线服务保持 `-Xms == -Xmx` 且关闭周期 GC（默认 0）避免缺页抖动。
- [ ] **12. 划定 G1 退场与分代 ZGC 迁移量化红线**：完成巨型分配治理与参数校准后，若仍满足任一条件——（a）堆 > 64 GiB 且业务硬 SLA 要求 P999 停顿 < 15 ms；（b）老年代常驻活集 > 40 GiB 致单次 Mixed GC 物理拷贝稳态突破 150 ms——停止继续硬压 `MaxGCPauseMillis`，灰度切往 OpenJDK 27 全分代 `-XX:+UseZGC` 并预留 15–25% 额外 CPU 余量。

---

## 延伸阅读

- **本书前序**：[JVM-13｜内存布局、Safepoint 与垃圾回收｜TLAB 指针碰撞、TTSP 停顿根因与线程局部 Handshake](./13-tlab-allocation-safepoint-handshake.md)（JEP 312 Handshake 是 JEP 522 双卡表无锁切换的底层原语）与 [JVM-14｜内存布局、Safepoint 与垃圾回收｜GC 基础机制：三色标记、写屏障、卡表与引用类型（Reference）](./14-gc-fundamentals-cards-remembered-sets.md)（SATB 写前屏障、512 B 卡表伪共享与四类引用处理链路）。
- **本书后续**：[JVM-16｜内存布局、Safepoint 与垃圾回收｜分代 ZGC：染色指针、读/写屏障自愈与亚毫秒停顿边界](./16-generational-zgc-colored-pointers.md) 与 [JVM-17｜内存布局、Safepoint 与垃圾回收｜Shenandoah 并发整理、Parallel GC 吞吐极限与生产 GC 选型矩阵](./17-shenandoah-parallel-gc-selection.md)（当 G1 触及 STW 拷贝边界时的并发转移替代路线与全量选型矩阵）。
- **兄弟书对照**：[SRE-Runtime](https://zyaochen.github.io/sre-runtime/)（多语言运行时垃圾回收、容器水位与尾延迟治理）与 [Go 源码长卷](https://zyaochen.github.io/go-source-scroll/)（对照 Go 1.26.1 非搬移三色并发标记与 Green Tea GC 在碎片与停顿上的不同取舍）。

---

## 参考文献

[1] OpenJDK 27 (`jdk-27.0.1.1-ga`). `g1HeapRegionBounds.hpp` — G1 Heap Region Size Bounds and Target Count (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/g1/g1HeapRegionBounds.hpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/g1/g1HeapRegionBounds.hpp)

[2] OpenJDK 27 (`jdk-27.0.1.1-ga`). `g1HeapRegion.hpp` — G1HeapRegion Layout, Parsable Bottom and Pinned Count (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/g1/g1HeapRegion.hpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/g1/g1HeapRegion.hpp)

[3] OpenJDK 27 (`jdk-27.0.1.1-ga`). `g1CardSet.hpp` — Five-Tier G1CardSet Container Encodings and Coarsening Order (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/g1/g1CardSet.hpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/g1/g1CardSet.hpp)

[4] OpenJDK 27 (`jdk-27.0.1.1-ga`). `g1CardSetContainers.hpp` — G1CardSetInlinePtr, Array, BitMap and Howl Implementations (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/g1/g1CardSetContainers.hpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/g1/g1CardSetContainers.hpp)

[5] OpenJDK 27 (`jdk-27.0.1.1-ga`). `g1CardTable.hpp` — G1CardValues Four-State Encoding and Sticky To-CSet Optimization (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/g1/g1CardTable.hpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/g1/g1CardTable.hpp)

[6] OpenJDK 27 (`jdk-27.0.1.1-ga`). `g1BarrierSet.hpp` — Dual Card Tables (`card_table` and `_refinement_table`) Architecture (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/g1/g1BarrierSet.hpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/g1/g1BarrierSet.hpp)

[7] OpenJDK 27 (`jdk-27.0.1.1-ga`). `g1BarrierSetAssembler_x86.cpp` — 12-Instruction x86-64 Post-Write Barrier Assembly (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/cpu/x86/gc/g1/g1BarrierSetAssembler_x86.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/cpu/x86/gc/g1/g1BarrierSetAssembler_x86.cpp)

[8] OpenJDK 27 (`jdk-27.0.1.1-ga`). `g1ConcurrentRefine.hpp` — G1ConcurrentRefineSweepState Six-Step Handshake Protocol (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/g1/g1ConcurrentRefine.hpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/g1/g1ConcurrentRefine.hpp)

[9] OpenJDK 27 (`jdk-27.0.1.1-ga`). `g1ConcurrentMarkThread.cpp` — Seven-Phase Concurrent Mark Cycle and Undo Cycle (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/g1/g1ConcurrentMarkThread.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/g1/g1ConcurrentMarkThread.cpp)

[10] OpenJDK 27 (`jdk-27.0.1.1-ga`). `g1IHOPControl.cpp` — Adaptive IHOP Threshold Prediction with Peak Humongous Modeling (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/g1/g1IHOPControl.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/g1/g1IHOPControl.cpp)

[11] OpenJDK 27 (`jdk-27.0.1.1-ga`). `g1Policy.cpp` — G1 Pause Prediction, GC Efficiency and Mixed CSet Bounds (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/g1/g1Policy.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/g1/g1Policy.cpp)

[12] OpenJDK 27 (`jdk-27.0.1.1-ga`). `g1_globals.hpp` — OpenJDK 27 G1 Product, Diagnostic and Experimental Flags (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/g1/g1_globals.hpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/g1/g1_globals.hpp)

[13] OpenJDK 27 (`jdk-27.0.1.1-ga`). `g1CollectedHeap.cpp` — Humongous Allocation, Eager Reclaim Threshold and Full GC Escalation (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/g1/g1CollectedHeap.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/g1/g1CollectedHeap.cpp)

[14] OpenJDK 27 (`jdk-27.0.1.1-ga`). `g1CollectionSetCandidates.hpp` — G1CSetCandidateGroup Shared CardSet and Pinned Retention (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/g1/g1CollectionSetCandidates.hpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/g1/g1CollectionSetCandidates.hpp)

[15] OpenJDK 27 (`jdk-27.0.1.1-ga`). `g1FullCollector.cpp` — Parallel Mark-Prepare-Adjust-Compact Full GC Collector (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/g1/g1FullCollector.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/g1/g1FullCollector.cpp)

[16] Charlie Hunt, OpenJDK. JEP 248: Make G1 the Default Garbage Collector (2017) [https://openjdk.org/jeps/248](https://openjdk.org/jeps/248)

[17] Stefan Johansson, OpenJDK. JEP 307: Parallel Full GC for G1 (2018) [https://openjdk.org/jeps/307](https://openjdk.org/jeps/307)

[18] Erik Helin, OpenJDK. JEP 344: Abortable Mixed Collections for G1 (2019) [https://openjdk.org/jeps/344](https://openjdk.org/jeps/344)

[19] Rodrigo Bruno, Thomas Schatzl, Ruslan Synytsky, OpenJDK. JEP 346: Promptly Return Unused Committed Memory from G1 (2019) [https://openjdk.org/jeps/346](https://openjdk.org/jeps/346)

[20] Hamlin Li, Thomas Schatzl, OpenJDK. JEP 423: Region Pinning for G1 (2024) [https://openjdk.org/jeps/423](https://openjdk.org/jeps/423)

[21] Roberto Castañeda Lozano, Erik Österlund, OpenJDK. JEP 475: Late Barrier Expansion for G1 (2025) [https://openjdk.org/jeps/475](https://openjdk.org/jeps/475)

[22] Ivan Walulya, Thomas Schatzl, OpenJDK. JEP 522: G1 GC: Improve Throughput by Reducing Synchronization (2026) [https://openjdk.org/jeps/522](https://openjdk.org/jeps/522)

[23] Thomas Schatzl, OpenJDK. JEP 523: Make G1 the Default Garbage Collector in All Environments (2026) [https://openjdk.org/jeps/523](https://openjdk.org/jeps/523)

[24] Ivan Walulya, OpenJDK. JDK-8343782: G1: Use one G1CardSet instance for multiple old gen regions (PR #22015) (2025) [https://github.com/openjdk/jdk/pull/22015](https://github.com/openjdk/jdk/pull/22015)

[25] Thomas Schatzl, OpenJDK. JDK-8048180: G1: Eager reclaim of humongous objects with references (PR #27525) (2025) [https://github.com/openjdk/jdk/pull/27525](https://github.com/openjdk/jdk/pull/27525)

[26] Elastic / Elasticsearch. Issue #160449: Real memory breaker's G1 GC trigger fills free regions with humongous arrays, causing evacuation failures (2026) [https://github.com/elastic/elasticsearch/issues/160449](https://github.com/elastic/elasticsearch/issues/160449)

[27] OpenJDK HotSpot. JDK-8379846: G1: IHOP Allocation rate calculation too sensitive to outliers causing endless concurrent cycles (PR #31189) (2026) [https://github.com/openjdk/jdk/pull/31189](https://github.com/openjdk/jdk/pull/31189)

[28] OpenJDK HotSpot. JDK-8378331: G1: WeakProcessor IsAlive and KeepAlive closures not handling humongous candidates correctly (PR #30182) (2026) [https://github.com/openjdk/jdk/pull/30182](https://github.com/openjdk/jdk/pull/30182)

[29] Stephanie Crater, Microsoft Java Engineering Group. What's the deal with humongous objects in Java? (2022) [https://devblogs.microsoft.com/java/whats-the-deal-with-humongous-objects-in-java/](https://devblogs.microsoft.com/java/whats-the-deal-with-humongous-objects-in-java/)

[30] Thomas Schatzl. About JDK 27 G1/Parallel/Serial GC changes (2026) [https://tschatzl.github.io/2026/08/10/jdk27-g1-serial-parallel-gc-changes.html](https://tschatzl.github.io/2026/08/10/jdk27-g1-serial-parallel-gc-changes.html)

---

上一篇：[JVM-14｜内存布局、Safepoint 与垃圾回收｜GC 基础机制：三色标记、写屏障、卡表与引用类型（Reference）](./14-gc-fundamentals-cards-remembered-sets.md) · [目录](./README.md) · 下一篇：[JVM-16｜内存布局、Safepoint 与垃圾回收｜分代 ZGC：染色指针、读/写屏障自愈与亚毫秒停顿边界](./16-generational-zgc-colored-pointers.md)
