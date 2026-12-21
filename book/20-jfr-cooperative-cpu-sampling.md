# JVM-20｜观测、剖析与生产排障｜JFR 零开销事件引擎、协作式采样与 CPU-Time Profiling

> **一句话**：线上剖析的根本矛盾在于「可安全读取的栈帧未必真实，真实时刻的栈帧未必可安全读取」——OpenJDK 27（`jdk-27.0.1.1-ga`）中，JFR 以 8 KiB 线程局部缓冲、20 块 512 KiB 全局池、LEB128 编码与双 Epoch 常量池将常驻开销压至 1% 以内；JEP 518 协作式采样废除高危异步栈遍历，先外抓顶帧再借线程局部 Safepoint Poll 安全自走并凭 `PcDesc` 与合成编译帧去偏；JEP 509 用 Linux POSIX 线程 CPU 定时器与 `SIGPROF` 计量含 Native 的真实 CPU 耗时（在 JDK 27 仍处实验态）；JEP 520 借 `java.lang.classfile` 插桩提供精确方法计时与追踪，JEP 536 补齐进程内脱敏。
>
> 🎯 **这篇文档解决什么问题**：基于 OpenJDK 27（`jdk-27.0.1.1-ga`）一手源码与可复算模型，拆解 JFR 三级无锁缓冲、68 B Chunk 协议、LEB128 编码、双 Epoch 常量池与 2,053 桶栈表；追踪 JEP 518 协作式采样、JEP 509 CPU-Time 双路清空、JEP 520 字节码插桩与 `RecordingStream` 时序；量化四套机制的内存/带宽/CPU 成本，复盘三起公开事故并给出 12 条生产 Runbook 核验清单。
>
> 使用方式：全文沿结构、时序、成本、演进四维展开，所有常量、默认参数与算例均核对 OpenJDK 27 源码与复算脚本；文中公开资料核对于 2026 年 12 月。

## 导读 · 先给结论

- **结论 1（三级无锁缓冲 + LEB128 + 双 Epoch 常量池将 10 万条采样压缩 102.6 倍）**：OpenJDK 27 默认为每线程懒分配 8 KiB `JfrBuffer`（48 B 头 + 8,144 B 载荷），汇入 20 块 512 KiB 全局池（10.0 MiB）与 12 MiB 磁盘分片[[1]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/jfr/recorder/storage/jfrStorage.cpp)[[3]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/jfr/recorder/service/jfrOptionSet.cpp)。单条 `ExecutionSample` 经 LEB128 编码仅 14 B（较 40 B 定长省 65.0%），配 2,053 桶栈表去重，10 万条 32 帧样本（500 条唯一栈）由 150.30 MiB 压至 1.46 MiB。
- **结论 2（JEP 518 协作式采样兼顾安全与去偏，并暴露单线程 TTSP）**：JDK 25 落地的 JEP 518 废除暂停态启发式栈遍历[[20]](https://openjdk.org/jeps/518)。`JfrSamplerThread` 仅在微秒级暂停窗口抓 `pc`/`sp`/`bcp` 写 `JfrSampleRequest` 并武装局部轮询页，随即放行；目标线程到下一轮询点安全自走，在 `SafepointBlob` 返回点叠加合成编译帧并借 `PcDesc` 回拨 PC 去偏，同时发 `jdk.SafepointLatency`。
- **结论 3（JEP 509 在 OpenJDK 27 仍为 Linux 实验态，速率模式与固定周期信号量差 51 倍）**：`jfrCPUTimeThreadSampler.cpp` 经 `pthread_getcpuclockid` 与 `timer_create(SIGEV_THREAD_ID, SIGPROF)` 按真 CPU 核时发信号，覆盖 Java 与 Native 热点，但在 `metadata.xml` 中仍标 `experimental="true"`[[13]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/jfr/metadata/metadata.xml)。256 核满载时，速率模式（500/s）全进程恒定 500 信号/s（每核周期 512.0 ms），固定 10 ms 周期会冲出 25,600 信号/s（放大 51.2 倍），且热改周期在未合入 PR `#33651` 版本上存在竞态崩溃与定时器泄漏[[29]](https://github.com/openjdk/jdk/pull/33651)。
- **结论 4（JEP 520 借 Class-File API 插桩，热方法聚合计时与零阈值追踪带宽差 2 万倍）**：`Transform` 用 `java.lang.classfile` 织入时间戳与 `try/catch-all` 钩子[[22]](https://openjdk.org/jeps/520)。50 万 QPS 下，`jdk.MethodTiming` 借 `TimedMethod` 原子聚合，每分钟仅写 1 条 48 B 汇总事件（占单核 1.75% CPU）；零阈值 `jdk.MethodTrace` 每分钟写出 915.53 MiB，配 0.5% 尾部阈值降至 4.58 MiB/min。
- **结论 5（生产落地需避开三大实证坑：超默认 `stackdepth` 原生泄漏、旧版动态启动清码与 `SIGPROF` 冲突）**：旧版 `stackdepth=256` 曾致 `mtTracing` 10 天涨至 130 MB 触发容器 OOM[[26]](https://github.com/DataDog/dd-trace-java/issues/3778)；JDK 23 前首次动态 `jcmd JFR.start` 会因 `can_retransform_classes` 清空全量 JIT `nmethod`[[28]](https://github.com/openjdk/jdk/pull/17509)；JDK 27 同进程混开 `jdk.CPUTimeSample` 与外部 `itimer` 剖析器会因 `SIGPROF` 冲突直接拒启。

全文按四维展开：先剖析三级缓冲、68 B Chunk 头、LEB128 与双 Epoch 常量池结构；再推演无锁写入、三段轮转、JEP 518/509/520 与 `RecordingStream` 并发时序；随后量化内存、带宽与信号成本；接着梳理演进链与剖析器选型；最后拆解三起公开事故与丢数推演，收尾于 12 条 Runbook。

![JFR 四代演进：协作采样补安全，CPU计时补精度](assets/20-jfr-cooperative-cpu-sampling/fig-01.svg)

| 章节 | 回答的线上问题 | 核心机制 | 首选工具 |
|---|---|---|---|
| 第 1 章 | JFR 如何低开销吞吐事件并压缩百倍体积 | `JfrBuffer` 双指针、三级存储、68 B Chunk、LEB128、双 Epoch 常量池与 2,053 桶栈表 | `jcmd JFR.configure` |
| 第 2 章 | 协作采样、CPU 计时与方法插桩如何兼顾安全与精度 | JEP 518 合成帧去偏、JEP 509 `SIGPROF` 双路清空、JEP 520 `Transform`、`RecordingStream` | `jcmd JFR.start` |
| 第 3 章 | 线程数、核数、采样率与方法 QPS 放大后的成本红线 | `calc/20.py` 七套模型、丢弃阈值、`JfrCPUSamplerThrottle` | `jcmd VM.native_memory` |
| 第 4 章 | JDK 11→27 演进路线与内置 JFR / `async-profiler` 边界 | JEP 328/349/518/509/520/536 与选型决策树 | `jfr view` |
| 第 5 章 | 原生泄漏、动态清码、定时器竞态与 `DataLoss` 复盘 | Datadog `#3778`、PR `#17509`、PR `#33651` 与丢数推演 | `jfr print` |
| 第 6 章 | 上线常驻 JFR 或开启剖析前 12 条量化验收清单 | 缓冲、脱敏、信号冲突与阈值护栏 | `jcmd` / `jfr` |

---

## 第 1 章 · 结构：三级无锁缓冲、LEB128 编码、68 B 分片与双 Epoch 常量池

常规日志、AOP 埋点与周期性 `jstack` 难以在低延迟 Java 服务全天候常驻，根源在于三条隐性成本：堆上分配临时对象诱发 Young GC、跨线程争抢全局锁拖慢业务路径，以及文本化重复符号撑爆磁盘 I/O。JDK Flight Recorder（JFR）自 JDK 11 经 JEP 328 开源以来[[18]](https://openjdk.org/jeps/328)，在 HotSpot 底层把事件流从堆与锁中剥离：事件直写线程私有原生内存，重复符号延后至分片尾部的常量池，整数字段按变长位流即时编码。

### 1.1 三级缓冲拓扑：`JfrBuffer` 双指针、全局晋升池与磁盘仓库

OpenJDK 27 中，`JfrStorage`（`jfrStorage.cpp`）与 `JfrMemorySizer` 管辖「线程局部缓冲（TLB） → 全局缓冲池（Global Buffer） → 磁盘仓库（Disk Repository）」三级漏斗。默认选项定义在 `jfrOptionSet.cpp`，可经 `-XX:FlightRecorderOptions=...` 或 `jcmd <pid> JFR.configure` 查看与覆盖：

| 配置项（`-XX:FlightRecorderOptions`） | OpenJDK 27 默认值 | 源码约束边界 | 工程角色 |
|---|---|---|---|
| `threadbuffersize` | 8 KiB（8k） | 最小 4 KiB，上限 2 GiB，默认 $`2 \times \text{os::vm\_page\_size()}`$ | 每线程私有原生内存缓冲，热写无锁追加 |
| `globalbuffersize` | 512 KiB（512k） | 最小 64 KiB，自动调整上限 1 MiB，硬上限 2 GiB | 承接 TLB 溢流晋升与后台落盘批量聚合 |
| `numglobalbuffers` | 20 | 最小 2 块，默认 `DEFAULT_BUFFER_COUNT = 20` | 控制内存池深度与背压水位 |
| `memorysize` | 10 MiB（10m） | 最小 1 MiB，等于全局块大小乘以块数 | 全局池总预算，驱动页面对齐折算 |
| `maxchunksize` | 12 MiB（12m） | 单磁盘分片 `.jfr` 体积上限 | 控制分片轮转粒度与流式回收周期 |
| `stackdepth` | 64 | 范围 1..2048（`MIN_STACK_DEPTH..MAX_STACK_DEPTH`） | 栈轨迹最大截断深度，决定栈表内存 |
| `old-object-queue-size` | 256 | LeakProfiler 老对象采样队列容量上限 | 控制堆泄漏追踪保留引用上限 |
| `preserve-repository` | `false` | JVM 退出后是否保留磁盘仓库目录 | 事后取证或容器排障可设为 `true` |

零锁热写的物理基石是 `JfrBuffer`（`jfrBuffer.hpp`[[2]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/jfr/recorder/storage/jfrBuffer.hpp)）。64 位 LP64 下，其头部包含 5 个 8 B 字段（`_next` 链表指针、`_identity` 持有者标识、`_pos` 已提交尾指针、`_top` 待刷盘头指针、`_size` 载荷容量）及 2 B `_header_size`、1 B `_flags`、1 B `_context`、4 B `_pad`，精确占 48 B。单块 8,192 B（8 KiB）线程局部缓冲可供写入的净载荷为 $`8,192 - 48 = 8,144`$ B。

```cpp
// src/hotspot/share/jfr/recorder/storage/jfrBuffer.hpp (OpenJDK 27)
class JfrBuffer {
 public:
  JfrBuffer* _next;         // 8 B: 挂入 live_list 或 free_list
 private:
  const void* _identity;    // 8 B: CAS 所有权标识
  u1* _pos;                 // 8 B: 最后一条已提交事件末尾（release_store 更新）
  mutable const u1* _top;   // 8 B: 后台尚未刷出的起始偏移（恒有 _top <= _pos）
  size_t _size;             // 8 B: 载荷容量（不含 48 B 头）
  u2 _header_size;          // 2 B: 头部字节偏移（48 B）
  u1 _flags;                // 1 B: transient / lease / retired 状态位
  u1 _context;              // 1 B: 子系统标签
  LP64_ONLY(const u4 _pad;) // 4 B: 8 B 对齐填充
};
```

`JfrBuffer` 依赖一条简洁的事务不变式隔离读写并发：写入线程在 `_pos` 之后逐字段拼接事件期间不移动 `_pos`，仅当整条事件及首部长度全部落位，才以 `AtomicAccess::release_store(&_pos, new_pos)` 一次性发布；后台线程以 `load_acquire` 读 `_pos`，只冲刷已提交区间 `[_top, _pos)` 并经 CAS 临界区推进 `_top`。未填满 8,144 B 前业务线程全程无锁，后台也永不读到半截残缺事件。

在每线程维度，`JfrThreadLocal` 懒分配两块独立 TLB：`_native_buffer` 承接 HotSpot C++ 事件（GC、Safepoint、采样），`_java_buffer` 承接 Java 层事件，避免两套写入器互相踩踏。`JfrStorage::initialize()` 预分配 8 块 TLB（`thread_local_cache_count = 8`）与 20 块 512 KiB 全局缓冲，并通过 `JfrStorageControl` 设立三道背压机制：

- **仅内存模式环形覆盖红线**：`in_memory_discard_threshold_delta = 2`，当 `disk=false` 且已满全局块达到 $`20 - 2 = 18`$ 块（9.0 MiB）时，调用 `discard_oldest()` 覆盖最旧缓冲，避免写死业务线程。
- **大事件外借封顶**：`max_lease_factor = 2`，单条超长事件走 `acquire_large()` 时最多仅借出半数全局块（10 块）；超限或超过 512 KiB 时转申请用完即毁的 `transient` 临时块。
- **晋升退化与显式丢数**：TLB 满后经 `flush_regular_buffer()` 最多重试 `promotion_retry = 100` 次抢全局块；写盘模式下全局池全满则退化申请 `transient` 块排队落盘；若仍无法获取空间则触发 `write_data_loss()` 清空本线程缓冲并发出 `jdk.DataLoss` 事件，显式记下丢失字节数而不阻塞业务线程。

![三级无锁缓冲与 68 B 分片头隔离热写与流式读取](assets/20-jfr-cooperative-cpu-sampling/fig-02.svg)

### 1.2 68 B Chunk 协议与无锁流式代次哨兵

全局缓冲落盘后按 12 MiB 上限切分为自包含的 `.jfr` 分片（Chunk），依次排布 68 B 大端头部、事件流、Checkpoint 常量池反向链表与末尾 Metadata Schema[[4]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/jfr/recorder/repository/jfrChunkWriter.cpp)。`jfrChunkWriter.cpp` 定义的 68 B 头布局如下：

| 偏移区间 | 字节数 | 字段名 | 含义（OpenJDK 27 `jfrChunkWriter.cpp` / `jfrChunk.cpp`） |
|---|---|---|---|
| 0..3 | 4 B | `magic` | ASCII 魔数 `"FLR\0"` |
| 4..7 | 4 B | `major` / `minor` | 两个 16 位大端整数，当前版本固定为 2.1 |
| 8..15 | 8 B | `chunk_size` | 当前有效分片总字节数，随每次 flushpoint 推进 |
| 16..23 | 8 B | `last_checkpoint_offset` | 末个 Checkpoint 事件绝对偏移，用于反向遍历常量池 |
| 24..31 | 8 B | `last_metadata_offset` | Metadata Schema 事件绝对偏移 |
| 32..39 | 8 B | `start_nanos` | 分片起始 UTC 纳秒时间戳（`os::javaTimeSystemUTC`） |
| 40..47 | 8 B | `duration_nanos` | 分片持续纳秒时长 |
| 48..55 | 8 B | `start_ticks` | 分片起始硬件单调计数器滴答（如 x86 TSC） |
| 56..63 | 8 B | `cpu_frequency` | 计数器每秒滴答频率，供解析端换算纳秒 |
| 64..65 | 2 B | `generation` + `pad` | 代次号（1..254 循环）；`0xff` (`GUARD`) 写中，0 (`COMPLETE`) 已封口 |
| 66..67 | 2 B | `flags` | bit 0 表示启用压缩整数（默认开启），bit 1 表示最终分片 |

偏移 64 的 `generation` 字节支撑了 JEP 349 的无文件锁实时消费[[19]](https://openjdk.org/jeps/349)。每次更新分片头前，`JfrChunkHeadWriter` 先把 `generation` 置为 `GUARD = 0xff` 并落盘，覆写 `chunk_size` 与偏移后，再写入新代次号（封口写 `COMPLETE = 0`）。读端 `RecordingStream`（`EventDirectoryStream`[[17]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/jdk.jfr/share/classes/jdk/jfr/consumer/RecordingStream.java)）采用类似顺序锁协议：前后各读一次代次，避开 `0xff` 且校验两次代次相等后，才按新 `chunk_size` 追尾消费，兼顾零锁低延迟与一致性。

### 1.3 LEB128 编码、双 Epoch 常量池与 2,053 桶栈表

JFR 体积远小于文本日志，靠的是字段级 LEB128 压缩与分片级常量池去重两层叠加。

在 `jfrEncoders.hpp`[[5]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/jfr/writers/jfrEncoders.hpp) 中，`Varint128EncoderImpl` 实现小端无符号 LEB128：每字节低 7 位存数值，最高位 `0x80` 标示延续。类型 ID、线程 ID、栈 ID 与常见短耗时多在 1–2 B 内编码完毕，仅 42–48 位硬件滴答占 6–7 B。Java 侧 `EventWriter.java`[[14]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/jdk.jfr/share/classes/jdk/jfr/internal/event/EventWriter.java) 还对事件首部长度做了快慢分流：默认仅预留 1 B，若 `eventSize < 128` 直接回填单字节提交；首次超出 127 B 时才将该 `PlatformEventType` 永久切为 4 B 填充整型（上限 `MAX_EVENT_SIZE = (1 << 28) - 1`，即 256 MiB - 1）并重试本次写入。

常量池去重把类名、方法名、线程名、字符串与调用栈从事件正文剥离，正文只留整数 ID。为在不加全局锁、不长时间 STW 的前提下回收每个分片引用的元数据，HotSpot 在 `JfrTraceIdEpoch` 与 `JfrCheckpointManager`（`jfrCheckpointManager.cpp`[[6]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/jfr/recorder/checkpoint/jfrCheckpointManager.cpp)）实现了 1-bit 双 Epoch 乒乓架构：

- **元数据原位双位标记**：每个 `Klass`、`Method`、`ClassLoaderData` 的 `traceid` 低位划出 Epoch 0 位（bit 0/2）与 Epoch 1 位（bit 1/3）。热路径引用某类或方法时，经 `JfrTraceIdLoadBarrier` 检测当前 Epoch 位——已置位即零开销返回，未置位则原子置位并压入当前 Epoch 队列。
- **极短 STW 翻代，并发异步写池**：`JfrCheckpointManager` 预先为两个 Epoch 各配 2 块 512 KiB 全局检查点缓冲（共 2.0 MiB），外加 16 块 256 B 常规线程缓冲与按需 4 KiB 虚拟线程缓冲。轮转时仅在微秒级 Safepoint 翻转 `_epoch_state`；恢复后业务线程在新 Epoch 并发标色，后台记录线程异步遍历旧 Epoch 标记集落盘，互不阻塞。

![双 Epoch 常量池与 2,053 桶栈表把体积压低 102.6 倍](assets/20-jfr-cooperative-cpu-sampling/fig-03.svg)

调用栈去重由 `JfrStackTraceRepository`（`jfrStackTraceRepository.cpp`[[7]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/jfr/recorder/stacktrace/jfrStackTraceRepository.cpp)）维护两张独立的 2,053 桶拉链哈希表（主事件表与 LeakProfiler 专用表），受 `JfrStacktrace_lock` 保护。其核心提速在于懒解析行号：新采到的栈首次查表 `add_trace()` 时尚未解码压缩行号表；若命中已有条目直接返回 `traceid`，省去绝大部分行号解码成本；仅当确属本分片新栈返回 0 时，才在锁外调用 `resolve_linenos()` 再二次入表。

字符串去重由 `StringPool.java` 实现，采用 48 位外部 ID + 16 位代次号复合键，仅池化长度在 16..131,072 字符之间的字符串，经 4 槽 `preCache` 过滤短命单次串，字典上限 32,768 条或 16 MiB 字符。虚拟线程写入时存在一处关键守卫：`StringPool.storeString()` 在 `synchronized (StringPool.class)` 写原生缓冲前对虚拟线程显式调用 `Continuation.pin()`，防止持有载体线程 `EventWriter` 期间发生跨载体迁移导致原生内存写穿。

---

## 第 2 章 · 时序：无锁写入、三段式轮转、JEP 518 协作采样、JEP 509 CPU-Time 与 JEP 520 插桩

决定 JFR 线上稳定性与剖析保真度的，是写入、轮转、采样、信号投递与方法插桩五条并发时序如何在 Safepoint 边界安全协同。

### 2.1 Java 事件事务写入与三段式 Chunk 轮转

继承 `jdk.jfr.Event` 的事件在加载期被织入 `EventWriter` 直写逻辑：`beginEvent()` 校验 `excluded` 并预留 1 B/4 B 长度头，随后各 `put*()` 方法通过 `Unsafe` 直接写入原生地址，仅越过 8,144 B 边界时才调 `JVM.flush()` 晋升全局池；`endEvent()` 回填长度后经 `JVM.commit(currentPosition)` 检查轮转通知标志 `tl->is_notified()`（若遇切分片则丢弃重试，防跨分片脏引用），无通知时执行 `current->set_pos(next)` 原子发布。

分片达 12 MiB 或触发轮转时，`JfrRecorderService::write()`（`jfrRecorderService.cpp`[[8]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/jfr/recorder/service/jfrRecorderService.cpp)）严格拆成三段，把 STW 缩至最窄：

```cpp
// src/hotspot/share/jfr/recorder/service/jfrRecorderService.cpp (OpenJDK 27)
void JfrRecorderService::write() {
  pre_safepoint_write();    // 并发: 刷全局缓冲、写栈表、分配下代符号表
  invoke_safepoint_write(); // 极短 STW: 刷残余 TLB、记时间戳、shift_epoch() 翻代
  post_safepoint_write();   // 并发: 写旧代 StringPool 与 TypeSet 常量池、写 Metadata、封口
}
```

最耗时的常量池与 Metadata 序列化完全落在第三阶段安全点外异步完成，STW 内仅执行轻量级残余冲刷与 1-bit 翻代。

### 2.2 JEP 518 协作式采样：外抓顶帧、局部轮询自走与合成编译帧去偏

JDK 25 之前，Java 采样器长期困在 Safepoint Bias（安全点偏置）与异步崩溃的两难中[[25]](https://psy-lob-saw.blogspot.com/2016/02/why-most-sampling-java-profilers-are.html)：纯安全点采样（如 `jstack` / JVMTI `GetAllStackTraces`）因 C2 消除计数循环与内联小方法内的轮询点，使样本严重堆积在循环出口；而异步强行遍历暂停线程调用栈（旧版 `JfrThreadSampler` 与 `AsyncGetCallTrace`）在栈帧建拆中间态、并发类卸载或目标线程持 `malloc` 锁时存在难以根除的数据撕裂与 JVM 崩溃风险[[20]](https://openjdk.org/jeps/518)。

JEP 518（JDK 25 转正，OpenJDK 27 默认机制）把「何时抓现场」与「何时展开栈」彻底拆开，源码分布在 `jfrThreadSampler.cpp`[[9]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/jfr/periodic/sampling/jfrThreadSampler.cpp)、`jfrSampleRequest.cpp`[[10]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/jfr/periodic/sampling/jfrSampleRequest.cpp) 与 `jfrThreadSampling.cpp`[[11]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/jfr/periodic/sampling/jfrThreadSampling.cpp)：

1. **周期限额轮询**：`JfrSamplerThread` 按 `java_period_millis`（`default.jfc` 20 ms，`profile.jfc` 10 ms）与 `native_period_millis`（20 ms）唤醒，持 `Threads_lock` 沿 `ThreadsList` 轮转，每轮最多采 `MAX_NR_OF_JAVA_SAMPLES = 5` 条 Java 线程与 `MAX_NR_OF_NATIVE_SAMPLES = 1` 条 Native 线程。
2. **微秒级暂停仅抓顶帧并武装局部轮询页**：`OSThreadSampler`（继承 `SuspendedThreadTask`）短暂挂起目标 `_thread_in_Java` 线程，在 `JfrSampleRequestBuilder::build_java_sample_request()` 中绝不遍历完整调用栈、也绝不解引用解释器 `Method*`，只从 `last_Java_sp()` 或 `ucontext` 取出 `pc`/`sp`/`fp`（解释器再取 `bcp`），校验 `CodeCache::find_blob(pc)` 是否为 `nmethod`（落入未标准化 Stub 则清空 `pc`/`bcp` 退化为偏置样本）。随即写入 4 字段 `JfrSampleRequest`，置状态 `JAVA_SAMPLE`，调用 `SafepointMechanism::arm_local_poll_release(jt)` 仅武装该线程自己的局部轮询页（不引发全局 STW），立刻放行目标线程。
3. **目标线程到达下一轮询点安全自走**：目标线程命中下一条 Safepoint Poll 后进入 `JfrThreadSampling::process_sample_request(jt)`，在完全安全状态下用 `StackFrameStream` 自行展开整条调用栈（原生兼容虚拟线程 Continuation 栈块）。
4. **双路径去偏（`compute_top_frame`）**：为消除从采样瞬间到命中轮询点之间的偏移，`jfrThreadSampling.cpp` 实现两层精准修正：

```cpp
// src/hotspot/share/jfr/periodic/sampling/jfrThreadSampling.cpp (OpenJDK 27, 精简)
if (stream.current()->is_safepoint_blob_frame()) {
  if (sampled_nm != nullptr) {
    intptr_t* const sender_sp = stream.current()->unextended_sp() + stream.current()->cb()->frame_size();
    if (sender_sp > sampled_sp) {
      const address saved_exception_pc = jt->saved_exception_pc();
      const nmethod* const exception_nm = CodeCache::find_blob(saved_exception_pc)->as_nmethod();
      // 场景 A: 已弹出被采编译帧并停在方法返回轮询点 (poll_return)
      if (exception_nm == sampled_nm && sampled_nm->is_at_poll_return(saved_exception_pc)) {
        const PcDesc* const pc_desc = get_pc_desc(sampled_nm, sampled_pc);
        if (is_valid(pc_desc)) {
          // 在 SafepointBlob 大桩帧上叠加构造一枚合成编译帧，还原采样时刻 PC
          intptr_t* const synthetic_sp = sender_sp - sampled_nm->frame_size();
          intptr_t* const synthetic_fp = sender_sp AARCH64_ONLY( - frame::sender_sp_offset);
          top_frame = frame(synthetic_sp, synthetic_sp, synthetic_fp, pc_desc->real_pc(sampled_nm), sampled_nm);
          return true;
        }
      }
    }
  }
  stream.next();
}
// 场景 B: 仍在同一编译帧内，直接按采样时刻 PcDesc 回拨当前 PC
if (current->cb()->as_nmethod_or_null() == sampled_nm && current->pc() != sampled_pc) {
  const PcDesc* const pc_desc = get_pc_desc(sampled_nm, sampled_pc);
  if (is_valid(pc_desc)) {
    current->adjust_pc(pc_desc->real_pc(sampled_nm));
    biased = false;
  }
}
```

哪怕被采样的热方法已弹出并停在返回轮询点，HotSpot 仍能借 `SafepointBlob` 庞大的桩帧空间叠加重建合成编译帧，再通过 `nm->pc_desc_near(sampled_pc)` 还原当时精确的字节码索引与内联链（开启 `-XX:+UnlockDiagnosticVMOptions -XX:+DebugNonSafepoints` 时非安全点 `PcDesc` 覆盖最细）。解释器帧则由 `compute_sender_frame()` 在安全点核验 `real_fp == sampled_fp` 后才读取 `Method*` 与校验 `bcp`，彻底杜绝悬空指针崩溃。同时目标线程用 `now - request._sample_ticks` 顺带发出 `jdk.SafepointLatency`，直接量化单线程到达安全点的 TTSP 延迟。

![JEP 518 协作式采样：外抓顶帧、局部武装与安全点自走栈](assets/20-jfr-cooperative-cpu-sampling/fig-04.svg)

### 2.3 Native 线程无暂停采栈与四态协调机

处于 `_thread_in_native` 的线程离开 JVM 时已冻结可遍历的 `last_Java_frame`，`JfrSamplerThread::sample_native_thread()` 无需 OS 挂起线程。为防止采栈瞬间目标线程返回 VM 改写栈帧，源码用 `JfrSampleRequestType` 四态（`NO_SAMPLE`、`JAVA_SAMPLE`、`NATIVE_SAMPLE`、`WAITING_FOR_NATIVE_SAMPLE`）与内存屏障同步：先置 `NATIVE_SAMPLE` 并调用 `arm_local_poll_release(jt)`，再发射 `SystemMemoryBarrier::emit()`（或 `OrderAccess::fence()`）与后续状态检查定序。二次复核仍在 `_thread_in_native` 且具 `last_Java_frame` 时，即使线程立刻返回也会撞上轮询页，在 `sample_monitor()` 置 `WAITING_FOR_NATIVE_SAMPLE` 等待采样器安全读完唤醒；若复核发现线程已先返回并在等待，则经 `install_java_sample_request()` 转为 `JAVA_SAMPLE` 并唤醒线程自走。

![采样状态机四态协同：Native 无暂停采栈与返回竞态转交](assets/20-jfr-cooperative-cpu-sampling/fig-06.svg)

### 2.4 JEP 509 CPU-Time Profiling：POSIX 线程定时器与 `SIGPROF` 双路清空

常规 `ExecutionSample` 每轮最多抽 5 条 Java 线程且按墙钟间隔驱动，既难按真实核时比例归因，又无法把重度 JNI/原生库 CPU 消耗折入同一时间尺。JEP 509（JDK 25 引入，在 OpenJDK 27 `metadata.xml` 中仍保留 `experimental="true"`[[21]](https://openjdk.org/jeps/509)）在 Linux 上构建了真 CPU-Time 采样器（`jfrCPUTimeThreadSampler.cpp`[[12]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/jfr/periodic/sampling/jfrCPUTimeThreadSampler.cpp)），并与 JEP 518 共用 `compute_top_frame()` 去偏引擎：

1. **前置 `SIGPROF` 冲突校验**：`init_timers()` 启动前检查 `PosixSignals::get_signal_handler_for_signal(SIGPROF)`；若已被第三方剖析器占用，则打印 `Conflicting SIGPROF handler found` 并拒绝启用，避免覆盖外部信号链。
2. **每线程独立 POSIX CPU 时钟**：经 `VM_JFRInitializeCPUTimeSampler` 与线程创建钩子 `on_javathread_create`，对每条非排除 Java 线程调用 `pthread_getcpuclockid()` 取专属 CPU 时钟，再以 `SIGEV_THREAD_ID` 绑定内核 TID 执行 `timer_create(clock, &sev, &timerid)` 投递 `SIGPROF`。阻塞在锁或 `epoll_wait` 的线程不耗 CPU，零干扰信号。
3. **动态速率换算与 `si_overrun` 补偿**：`JfrCPUSamplerThrottle` 支持速率模式（默认 500/s）与固定周期模式（如 `profile.jfc` 设 10 ms）。速率模式下：

$$
T_{\text{period, ns}} = \frac{N_{\text{active\_cpus}} \times 10^9}{R_{\text{target}}}
$$

后台 `JfrCPUSamplerThread` 每 100 ms（`RECOMPUTE_INTERVAL_MS = 100`）重算一次以适配容器 CPU 配额变化；信号回调中按 POSIX `info->si_overrun` 折算真实周期 $`\text{period} \times (\text{si\_overrun} + 1)`$ 写入事件，保证总 CPU 计时守恒。
4. **信号安全 SPSC 队列与双路清空**：每线程内嵌三态非阻塞锁保护的 `JfrCPUTimeTraceQueue`（初始 20 槽、每槽 40 B；满队丢样后在清空时按丢样比 `ratio > 0.01 / 0.5 / 2 / 8` 乘以 2 / 4 / 8 / `ratio` 扩容，上限 2,000 槽）。信号回调仅抓取顶帧入队并武装局部轮询页：处于 Java 态的线程到达安全点自行清空并发出 `jdk.CPUTimeSample`（带 `biased` / `failed` 标记）及 `jdk.CPUTimeSamplesLost`；长驻 Native 计算的线程则置标志唤醒后台 `JfrCPUSamplerThread`（每 100 ms 轮询）持 `Threads_lock` 与出队锁代为遍历冻结的 `last_Java_frame`，防止队列积压溢出。

![JEP 509 CPU计时采样：内核定时投递与双路协同清空](assets/20-jfr-cooperative-cpu-sampling/fig-05.svg)

### 2.5 JEP 520 Method Timing & Tracing 与 `RecordingStream` 实时消费

统计采样面向全局热点，而精确定量某方法的调用次数、最小/均值/最大墙钟耗时及慢调用上下文，则由 JDK 25 转正的 JEP 520（`jdk.MethodTiming` 与 `jdk.MethodTrace`）[[22]](https://openjdk.org/jeps/520)承担。`PlatformTracer.java`[[15]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/jdk.jfr/share/classes/jdk/jfr/internal/tracing/PlatformTracer.java) 与 `Transform.java`[[16]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/jdk.jfr/share/classes/jdk/jfr/internal/tracing/Transform.java) 直接基于 JDK 内置 `java.lang.classfile` API 实现零外部依赖字节码改写：

- **过滤语法与安全护栏**：支持按 `Class::method`、`Class`、`@Annotation` 过滤，下发至 `JVM.setMethodTraceFilters()` 对已加载类热重转换、对新加载类加载期织入，并借 `ExcludeList` 屏蔽 JFR 自身核心类防递归。
- **字节码织入形态**：常规方法入口记录 `MethodTracer.timestamp()`（`JVM.counterTime()`）存入局部变量槽 `timestampSlot`，用 `try / catch-all` 包裹方法体，在每条 `ReturnInstruction` 与异常重抛前回调 `MethodTracer.timing` / `trace` / `traceTiming`；遇到多互斥 `super()`/`this()` 分支的特殊构造器（含 `java.lang.Object::<init>`）自动退化为 `simplifiedInstrumentation`（仅插桩返回与显式抛出指令，避开未初始化 `this` 违反字节码校验）。
- **无锁极值聚合**：`TimedMethod` 以 `AtomicLong` 存调用次数、总耗时、最小值与最大值；更新极值前先做无屏障 `getPlain()` 比较，常规调用跳过 CAS，破极值才用 `weakCompareAndSetVolatile` 自旋，并在分片轮转时由 `PlatformTracer.emitTiming()` 汇总发出单条事件，顺带清理卸载类过期 ID。

在消费侧，`RecordingStream`（JEP 349，`RecordingStream.java`）把上述事件直接变为进程内异步流，消费线程启动即自动 `JVM.exclude()` 防回调产生递归事件，并通过 `ChunkConsumer` 随进度回收旧分片：

```java
// OpenJDK 27: 进程内实时订阅协作采样 TTSP 延迟与慢方法调用栈
try (var rs = new jdk.jfr.consumer.RecordingStream()) {
    rs.enable("jdk.SafepointLatency").with("throttle", "50/s");
    rs.enable("jdk.MethodTrace")
      .with("filter", "com.example.order.OrderService::checkout")
      .withThreshold(java.time.Duration.ofMillis(20));
    rs.onEvent("jdk.SafepointLatency", ev ->
        System.out.printf("TTSP=%d us thread=%s%n",
            ev.getDuration().toNanos() / 1_000, ev.getThread().getJavaName()));
    rs.onEvent("jdk.MethodTrace", ev ->
        System.out.printf("Slow checkout=%d ms top=%s%n",
            ev.getDuration().toMillis(),
            ev.getStackTrace().getFrames().getFirst().getMethod().getName()));
    rs.setMaxAge(java.time.Duration.ofMinutes(10));
    rs.startAsync();
    rs.awaitTermination();
}
```

---

## 第 3 章 · 成本：内存预算、压缩率、吞吐丢数、覆盖率与信号开销复算

以下全部数值均由标准库脚本 `calc/20.py` 依据 OpenJDK 27 源码真实常量直接复算，用于为生产容量评估与参数调优划出硬边界。

### 3.1 `mtTracing` 原生内存预算

默认配置下（20 × 512 KiB 全局事件池 + 4 × 512 KiB 双 Epoch 检查点全局池 + 双 2,053 桶栈表指针数组），基础固定堆外内存为：

$$
M_{\text{base}} = 20 \times 512\ \text{KiB} + 4 \times 512\ \text{KiB} + 2 \times 2,053 \times 8\ \text{B} \approx 12.03\ \text{MiB}
$$

每条同时发射 Java 与 Native 事件的平台线程懒分配 2 × 8 KiB TLB 加 256 B 检查点 TLB（16.25 KiB/线程；仅 Native 事件则 8.25 KiB/线程）：

| 活跃平台线程数 | 全双 TLB + CP 合计 | 仅 Native 触发总 `mtTracing` | Java + Native 双触发总 `mtTracing` | 容量含义 |
|---|---|---|---|---|
| 50 | 0.79 MiB | 12.43 MiB | 12.82 MiB | 常规微服务线程池，总计约 13 MiB |
| 200 | 3.17 MiB | 13.64 MiB | 15.21 MiB | 标准 Web/RPC 节点，占容器 RSS 极低 |
| 1,000 | 15.87 MiB | 20.09 MiB | 27.90 MiB | 高线程服务，TLB 体积超过全局池 |
| 4,000 | 63.48 MiB | 44.26 MiB | 75.51 MiB | 巨量平台线程节点，需纳入堆外余量 |

虚拟线程复用载体 OS 线程的 `JfrBuffer`，不按虚拟线程总数线性放大 TLB，仅按需复用 4 KiB 虚拟线程检查点缓存池。

### 3.2 LEB128 与常量池的百倍压缩

按 `Varint128EncoderImpl` 逐字段测算典型采样事件字节数：

- `jdk.ExecutionSample`：长度 1 B + 事件 ID 1 B + 42 位滴答 7 B + 线程 ID 2 B + 栈 ID 2 B + 线程状态 1 B = 14 B，较 40 B 固定宽度节省 65.0%。
- `jdk.CPUTimeSample`：长度 1 B + ID 1 B + 滴答 7 B + 栈 ID 2 B + 线程 ID 2 B + `failed` 1 B + 10 ms 周期滴答 4 B + `biased` 1 B = 19 B，较 46 B 固定宽度节省 58.7%。

当 100,000 条 32 帧采样命中 500 条唯一调用栈（每帧未去重内联按 48 B 计）：
- 原始内联总体积：$`100,000 \times (40 + 32 \times 48)\ \text{B} = 150.30\ \text{MiB}`$；
- JFR 去重后体积：$`100,000 \times 14\ \text{B} + 500 \times (16 + 32 \times 8)\ \text{B} = 1.46\ \text{MiB}`$。

综合压缩比达 102.6 倍，使单个 12 MiB 分片足以容纳数十万条全栈剖析及运行时事件。

### 3.3 全局缓冲饱和与 `jdk.DataLoss` 击穿时间

以 64 B/条自定义高频事件按 4 个档位复算 10.0 MiB 全局池（内存模式丢弃红线 9.0 MiB）承压能力：

| 负载场景 | 事件速率 | 写入带宽 | 落盘带宽 | 内存模式触丢弃红线（9.0 MiB） | 写满 10.0 MiB 耗时 | 12 MiB 分片轮转周期 |
|---|---|---|---|---|---|---|
| 稳态观测 | 10,000 ev/s | 0.61 MiB/s | 100.0 MiB/s | 永不触发 | 永不写满 | 19.66 s |
| 重度剖析 | 100,000 ev/s | 6.10 MiB/s | 100.0 MiB/s | 永不触发 | 永不写满 | 1.97 s |
| 内存模式突发 | 500,000 ev/s | 30.52 MiB/s | 0.0 MiB/s | 0.295 s | 0.328 s | 0.39 s |
| 风暴遇慢盘 | 2,000,000 ev/s | 122.07 MiB/s | 40.0 MiB/s | 0.110 s | 0.122 s | 0.10 s |

当写入持续高于磁盘刷盘速度时，10.0 MiB 全局池在百毫秒级就会被击穿，进而推高 `transient` 堆外临时内存或连续触发 `jdk.DataLoss`。

### 3.4 采样稀释、多核 `SIGPROF` 放大与 JEP 520 带宽差

横向对比四类内置剖析手段在并发放大下的成本曲线：

1. **`ExecutionSample` 线程稀释**：每轮最多采 5 条 Java 线程。20 ms 周期（封顶 250/s）遇 5 / 20 / 100 / 500 条活跃 Java 线程时，单线程有效间隔拉长至 20.0 / 80.0 / 400.0 / 2,000.0 ms（10 ms 周期下为 10.0 / 40.0 / 200.0 / 1,000.0 ms）。
2. **`CPUTimeSample` 速率模式 vs 固定周期**：4 / 16 / 64 / 256 核满载下，速率模式（500/s）全进程恒定 500 信号/s（每核周期自动放宽为 8.0 / 32.0 / 128.0 / 512.0 ms），按单次信号加安全点自走约 8 μs 估算，整机 CPU 仅占 0.100% → 0.002%；若直接套用固定 10 ms 周期，256 核每秒触发 25,600 次 `SIGPROF`（放大 51.2 倍，整机占比 0.080% 起步并加剧锁争用）。1,000 条线程的 `JfrCPUTimeTraceQueue` 初始仅 781.2 KiB（每线程 800 B），但全员满队扩容至 2,000 槽（80,000 B/线程）时会涨至 76.29 MiB。
3. **`MethodTiming` vs `MethodTrace` 带宽悬殊**：单次 `MethodTiming` 按 35 ns 计，500,000 QPS 热方法仅耗 1.75% 单核 CPU 且每分钟恒定输出 48 B 汇总事件；同速率下零阈值 `MethodTrace`（32 B/条）每分钟会倾泻 915.53 MiB，设置 `threshold` 仅捕获 0.5% 尾部慢调用才回落至 4.58 MiB/min。

![四种 JFR 采样与方法追踪机制五维成本对照](assets/20-jfr-cooperative-cpu-sampling/fig-07.svg)

---

## 第 4 章 · 演进：JDK 11→27 JFR 路线图与生产剖析器选型矩阵

从 JDK 11 到 OpenJDK 27，JFR 每一次重大 JEP 演进都在精准拆除前一代的架构短板：

| JDK 版本 | 里程碑 JEP / 修复 | 核心突破 | OpenJDK 27 现状与边界 |
|---|---|---|---|
| JDK 11（2018） | JEP 328 | 开源低开销事件引擎与 `.jfr` 二进制格式 | 离线 dump 消费，异步栈遍历仍有安全隐患 |
| JDK 14（2020） | JEP 349 | `RecordingStream` / `EventStream` 实现实时无锁消费 | 缺乏真 CPU 采样与方法级零改造计时 |
| JDK 23（2024） | JDK-8324241 | 默认始终记录 `evol_method` 依赖，消除首次动态开 JFR 全量清码 | 仅增约 1% `nmethod` 体积，扫清热开启障碍 |
| JDK 25（2025） | JEP 518 | JFR Cooperative Sampling：外抓顶帧 + 局部轮询自走 + 合成帧去偏 | 正式默认启用；未标准化 Stub 帧仍可能退化为少量偏置 |
| JDK 25（2025） | JEP 509 | JFR CPU-Time Profiling：Linux POSIX 线程 CPU 定时器 + `SIGPROF` | OpenJDK 27 仍为 `experimental="true"`，仅限 Linux，社区持续修竞态 |
| JDK 25（2025） | JEP 520 | JFR Method Timing & Tracing：Class-File API 插桩统计次数/极值/慢栈 | 正式启用；高频方法开 `MethodTrace` 需严格配 `threshold` |
| JDK 27（2026） | JEP 536[[23]](https://openjdk.org/jeps/536) | JFR In-Process Data Redaction：默认原地脱敏 `*password*`/`*secret*`/`*token*` | 支持 `redact-key` 与 `redact-argument` 自定义脱敏清单 |

在 JDK 27 生产选型中，内置 JFR 与外部 `async-profiler` 各自边界清晰，按三个判断逐层路由即可落地：

1. **方法级精确统计或慢请求上下文**：首选 JEP 520 `jdk.MethodTiming`（零事件风暴摸底调用量与极值）及带 `threshold` 的 `jdk.MethodTrace`，免改代码免挂 Agent。
2. **全平台 7×24 常驻黑匣子（覆盖 GC、锁、虚拟线程 Pinning、I/O 与 Java 热点）**：常驻 JEP 518 协作式 `ExecutionSample` + `default.jfc`（叠 JDK 27 默认 JEP 536 自动脱敏），稳守 1% 以内开销。
3. **真实 CPU 核时归因（含 JNI/C++ 原生热点与高线程竞争）**：
   - 在 Linux 且只需零外部依赖定位 Java + Native 入口热点时，可直接用 `jcmd <pid> JFR.start jdk.CPUTimeSample#enabled=true jdk.CPUTimeSample#throttle=500/s` 并以 `jfr view cpu-time-hot-methods` 查看[[24]](https://docs.oracle.com/en/java/javase/25/jfapi/)，注意锁定单一速率并留意上游 PR `#33651` 补丁进度。
   - 若需穿透 JNI 查看完整 C/C++ 原生栈、Linux 内核栈、硬件 PMU 事件（`cache-misses` 等）或避开实验态 `SIGPROF` 竞态，则选用 `async-profiler`（`perf_events` 模式输出 `.jfr`，详析见 `JVM-22`），并在同进程保持 `jdk.CPUTimeSample` 关闭，防止信号处理器冲突。

![生产剖析路线选型三问：先定平台与开销，再选采样器](assets/20-jfr-cooperative-cpu-sampling/fig-08.svg)

---

## 第 5 章 · 典型故障与公开事故：原生泄漏、动态清码、定时器竞态与事件风暴

即便是主打低开销的内置观测引擎，一旦跨越缓冲深度、动态重转换或实验态信号并发边界，同样会把业务进程拖入 OOM、吞吐断崖或崩溃。以下拆解三起具名一手公开事故及一套可复算推演。

### 5.1 【公开事故】Datadog Continuous Profiler（`dd-trace-java#3778`）与 OpenJDK `JDK-8293167`：`stackdepth=256` 引发 `mtTracing` 泄漏与容器 OOM Kill（2022）

- **现场与一手数字**：2022 年 8 月，部署于 AWS Elastic Beanstalk Docker 容器的 Spring Boot 服务（OpenJDK `18.0.2+9-61`）挂载 Datadog Java Agent 开启持续剖析（`-Ddd.profiling.enabled=true`），为减少框架深栈截断而显式设置 `-XX:FlightRecorderOptions=stackdepth=256`（默认 64 的 4 倍）[[26]](https://github.com/DataDog/dd-trace-java/issues/3778)。服务预热 1 天后 `jvm.heap_memory` 与 `jvm.non_heap_memory` 完全走平，但 `docker.mem.rss` 持续线性攀升，每 10–15 天撞穿容器内存限额被 OOM Kill。通过 NMT 排查确认，`Tracing`（`mtTracing`）堆外区在约 10 天内涨至约 130 MB，而关闭剖析时恒定 32 KB——放大 4,160 倍，折合持续泄漏约 9.24 KiB/min（157.8 B/s）。
- **源码根因**：OpenJDK 立案 `JDK-8293167` 并由 Markus Grönlund 提交 PR `#10129` 修复[[27]](https://github.com/openjdk/jdk/pull/10129)。旧版异步 `JfrThreadSampler` 为避免在挂起目标线程期间调用 `malloc` 与目标线程持有的 `malloc` 锁形成死锁，在挂起前按 `_min_size = stackdepth * sizeof(intptr_t)` 预先调用 `JfrTraceIdLoadBarrier::renew_enqueue_buffer(_min_size * 2)` 续配 `Klass*` 标记入队缓冲。当 `stackdepth > 64` 时，请求尺寸超出通用 `JfrTraceIdKlassQueue` 缓存槽规格，触发反复分配无法回收进自由链表的超大块，导致 `mtTracing` 持续净泄漏。
- **修复与演进**：PR `#10129` 在 OpenJDK 20 拆出独立的采样器大缓冲队列 `_sampler_klass_queue` 并按每帧 2 字准确核算；JDK 25（JEP 518）起废除异步栈遍历，彻底消除该路径。老版本无法升级时，即时止血是恢复默认 `stackdepth=64` 或切至非 JFR 剖析后端。

### 5.2 【公开事故】OpenJDK HotSpot（`JDK-8324241` / PR `#17509`）：预热服务首次动态开启 JFR 引发全量 JIT 逆优化与代码缓存清空（2024）

- **现场与机制根因**：在 JDK 17/21 生产集群中，对充分预热的服务在高峰期首次通过 `jcmd JFR.start` 或 JMX 动态开启 JFR 时，频繁出现长达数分钟的延迟跳变与编译线程满载 CPU。Volker Simonis 在 OpenJDK PR `#17509`（`JDK-8324241`）中指出根因[[28]](https://github.com/openjdk/jdk/pull/17509)：此前 C1/C2 仅在启动期激活 `can_redefine_classes`、`can_retransform_classes` 或 `can_generate_breakpoint_events` 能力时才为 `nmethod` 记录 `evol_method` 演化依赖。当 JFR 运行期首次动态启动且默认 `retransform=true` 时，内部 JVMTI 通道静默请求 `can_retransform_classes` 重转换事件类；JVM 见此前编译的数千至数万个 `nmethod` 全部缺少 `evol_method` 依赖，无法判定内联有效性，只能一次性将 CodeCache 内全部已编译方法标记逆优化并清空，迫使全量热代码退回解释执行并引发重编译风暴。
- **量化权衡与修复**：PR `#17509` 以 Spring Petclinic 实测启动即无条件记录 `evol_method` 依赖的开销——约 11,500 个已编译方法（9,000 C1 + 2,500 C2）、合计约 40 MB `nmethod`，全程记录依赖仅增约 400 KB（精确占比 0.98%，约 1%）。JDK 23 起默认合入该修复，OpenJDK 27 完整保留；存量 JDK 17/21 服务需在启动参数常驻轻量 JFR（或低峰期提前初始化），避免高峰首次动态挂载。

### 5.3 【公开事故】OpenJDK HotSpot（`JDK-8396013` / PR `#33651` 与 `JDK-8373106` / PR `#29178`）：JFR CPU-Time 周期热改崩溃、POSIX 核定时器泄漏与 macOS 采样器死锁（2026）

- **现场与本书基线源码互证**：2026 年 10 月（`jdk-27.0.1.1-ga` 发布后数日），Andrei Pangin 提交 PR `#33651`（`JDK-8396013` 与 `JDK-8396148`），直指本篇所读 `jfrCPUTimeThreadSampler.cpp` 中的三处真实缺陷[[29]](https://github.com/openjdk/jdk/pull/33651)：
  1. **动态改采样周期数据竞态崩溃（`JDK-8396013`）**：`jdk-27.0.1.1` 第 806–818 行 `update_all_thread_timers()` 在不持线程队列锁的情况下读取 `tl->cpu_timer()` 并调 `set_timer_time()`，与线程退出 `on_javathread_terminate()` 销毁定时器发生竞态，热改周期可致 JVM 崩溃。
  2. **停录后持续泄漏 POSIX 核定时器（`JDK-8396148`）**：第 304–321 行 `on_javathread_create()` 仅校验 `_signal_handler_installed` 而漏判采样器活跃状态。信号处理器一经安装永不卸载，导致进程只要开过一次 `jdk.CPUTimeSample`、即使停录，此后每条新建 Java 线程仍持续调用 `timer_create()` 泄漏内核定时器；且启动钩子与 `VM_JFRInitializeCPUTimeSampler` 非幂等竞态还可为同线程建出双定时器。
  3. **建定时器失败告警永静默**：第 316 行误写 `if (!AtomicAccess::or_then_fetch(&_warned_about_timer_creation_failure, true))`，返回值恒为 `true`，取反恒为 `false`，致使内核报 `EAGAIN` 时告警日志永不输出。
- **协作采样 macOS 死锁互证（`JDK-8373106` / PR `#29178`）**：2026 年初 JEP 518 曾缩小 `JfrSamplerThread` 持 `Threads_lock` 窗口，在 macOS 触发偶发死锁——被暂停线程持内部进程锁执行 `os::create_thread()`，采样器发 `pthread_kill` 恢复信号又需同一锁。Markus Grönlund 借 PR `#29178` 回退为全程持 `Threads_lock` 隔离线程创建（见 `jfrThreadSampler.cpp` 第 246–248 行）[[30]](https://github.com/openjdk/jdk/pull/29178)。
- **修复与生产护栏**：PR `#33651` 已在上游将 `timer_t` 收归 `JfrCPUSamplerState` 与队列共锁同生命周期、使创建/销毁钩子幂等且校验 `is_enrolled()`、并将 `or_then_fetch` 改为 `fetch_then_or`。在含该补丁的更新版上线前，OpenJDK 27 试用 `jdk.CPUTimeSample` 需锁定单一速率、避免高频热切启停，且避开短命非池化线程场景。

![三起真实 JFR 公开故障根因与止血路径对照](assets/20-jfr-cooperative-cpu-sampling/fig-09.svg)

### 5.4 【示意】200 万 ev/s 零阈值方法追踪叠慢盘触发 `jdk.DataLoss` 与 256 核固定周期信号风暴

以下为按机制构造的示意场景，数字为算例（全部来自 `calc/20.py`）。

假设一套 256 核 Linux 宿主机上的订单风控服务（1,000 条活跃平台线程，JDK 27，JFR 磁盘仓库位于共享卷、持续写带宽 40.0 MiB/s），排障期间同时下发两项配置：对 500,000 QPS 核心方法开零阈值 `jdk.MethodTrace`（32 B/条）叠加高频自定义事件使总速率达 2,000,000 ev/s（平均 64 B/条）；同时套用固定周期 `jdk.CPUTimeSample#throttle=10ms`。

1. **缓冲击穿**：2,000,000 ev/s × 64 B = 122.07 MiB/s 写入减去 40.0 MiB/s 落盘，产生 82.07 MiB/s 净赤字。默认 10.0 MiB 全局池仅 0.122 s 即告写满（内存模式 0.110 s 触达 9.0 MiB 丢弃红线），被迫持续申请 `transient` 堆外临时块推高 RSS 直至大面积触发 `jdk.DataLoss`；即便磁盘够快，12 MiB 分片每 0.10 s 轮转一次也会拉长 TTSP。
2. **信号与队列放大**：256 核满载下固定 10 ms 周期每秒投递 25,600 次 `SIGPROF`（较速率模式 500/s 放大 51.2 倍），叠加高频轮转延迟把 1,000 条线程的 `JfrCPUTimeTraceQueue` 从 800 B 撑至上限 80,000 B（2,000 槽），仅采样队列便额外占用 76.29 MiB 原生内存并产生大量 `jdk.CPUTimeSamplesLost`。
3. **量化止血**：将高频方法追踪换为 `jdk.MethodTiming`（500,000 QPS 带宽从 915.53 MiB/min 降至 48 B/min；若需慢栈则给 `MethodTrace` 设 `threshold=1ms` 压至 4.58 MiB/min）；把 `CPUTimeSample` 切回速率模式 `500/s`（256 核每核周期放宽至 512.0 ms）；确需高事件速率时将 `memorysize` 调至 `64m`、`maxchunksize` 调至 `32m` 并指向本地 NVMe 卷。

---

## 第 6 章 · Runbook：生产 JFR 与现代剖析 12 条核验清单

上线常驻 JFR、调整剖析参数或开展生产排障前，逐项核验以下 12 条量化检查点。

- [ ] **核验缓冲与分片基线参数**：执行 `jcmd <pid> JFR.configure`，确认常驻服务满足 `memorysize >= 10m`、`globalbuffersize = 512k`、`threadbuffersize = 8k`、`maxchunksize = 12m`；平台线程超过 1,000 时按 `calc/20.py` 为容器预留 ≥30–80 MiB 堆外 `mtTracing` 余量；突发超过 400,000 ev/s 场景将 `memorysize` 扩至 `64m`、`maxchunksize` 扩至 `32m`。
- [ ] **核验磁盘仓库路径与保留上限**：执行 `jcmd <pid> JFR.check`，确认常驻录制显式设置 `maxsize`（256 MiB–1 GiB）与 `maxage`（1–6 小时），且 `repository` 指向独立高速本地卷而非易被系统定时清理脚本误删分片的 `/tmp`；发现位于 `/tmp` 时迁移至 `/var/lib/app/jfr`。
- [ ] **核验 `jdk.DataLoss` 零容忍基线**：对导出分片执行 `jfr print --events jdk.DataLoss recording.jfr`，健康阈值为 0 条；一旦出现 `DataLoss`，执行 `jfr summary recording.jfr` 按事件数与字节数倒排定位事件源，给高频事件加 `threshold` 或关闭高噪点事件。
- [ ] **核验 `stackdepth` 与堆外 `Tracing` 增长趋势**：在 JDK 18/19 节点保持默认 `stackdepth=64`（避开 `JDK-8293167` 泄漏）；在 JDK 21/25/27 控制在 64–128，定期执行 `jcmd <pid> VM.native_memory summary.diff` 观测 `Tracing` 分区，24 小时净涨超 32 MiB 且不随轮转回落时立即止血排查。
- [ ] **核验 JDK 17/21 首次动态启动清码风险**：低于 JDK 23 的集群避免在高峰期对未初始化 JFR 的热进程首次执行 `jcmd JFR.start`（规避 `JDK-8324241` 全量逆优化）；通过启动参数常驻 `-XX:StartFlightRecording=name=baseline,settings=default,maxsize=256m,maxage=1h` 预初始化，或升级至 JDK 25/27。
- [ ] **核验非安全点调试符号覆盖**：做精细热点剖析时通过 `jcmd <pid> VM.flags` 核对 `-XX:+UnlockDiagnosticVMOptions -XX:+DebugNonSafepoints` 是否启用；未启用时内联小方法热点易向相邻 `PcDesc` 聚集，剖析节点统一开启（CodeCache 元数据增幅约 1–2%）。
- [ ] **监控 `jdk.SafepointLatency` 捕捉隐性 TTSP 长尾**：在 JDK 25/27 上经 `jfr view safepoint-latency recording.jfr` 或 `RecordingStream` 订阅 `jdk.SafepointLatency`（`throttle=50/s`）；P99 超过 2 ms 或单次尖刺超过 10 ms 时，直接沿事件栈定位长计数循环、JNI 临界区或页面缺页阻塞。
- [ ] **核验 `jdk.CPUTimeSample` 速率模式与丢样率**：Linux 开启实验态 CPU-Time Profiling 时统一用速率限流（如 `jdk.CPUTimeSample#throttle=500/s`），避免在 ≥64 核主机用固定短周期（10 ms 在 256 核产生 25,600 信号/s）；执行 `jfr print --events jdk.CPUTimeSamplesLost recording.jfr`，丢样占比超 2% 时调低采样速率。
- [ ] **核验 `SIGPROF` 冲突与实验态热切护栏**：开启 `jdk.CPUTimeSample` 前检查 `-Xlog:jfr=warning` 是否存在 `Conflicting SIGPROF handler found`；同进程不混开 `jdk.CPUTimeSample` 与 `async-profiler` `itimer` 模式；未合入 PR `#33651` 的 JDK 25/27 节点锁定单一速率，不在线上反复热启停或改周期。
- [ ] **核验 JEP 520 方法插桩过滤器与 `threshold` 护栏**：先用 `jdk.MethodTiming` 摸清目标方法 QPS 与极值；对 >1,000 QPS 方法启用 `jdk.MethodTrace` 时强制配置 `threshold`（如 5 ms 或 20 ms），保证尾部写入低于 5 MiB/min；不对 `java.lang.Object::<init>` 等高频基础构造器开无阈值追踪。
- [ ] **核验 JDK 27 JEP 536 进程内敏感数据脱敏**：执行 `jfr print --events jdk.InitialEnvironmentVariable,jdk.InitialSystemProperty,jdk.JVMInformation recording.jfr`，确认默认 `*password*`/`*secret*`/`*token*` 脱敏生效；对自定义密钥前缀（如 `*apikey*`、`*dsn*`）需以 `+` 前缀追加而非覆盖默认规则：`-XX:FlightRecorderOptions=redact-key=+*apikey*;*dsn*,redact-argument=+-Ddb.pass=*`（不加 `+` 会整表替换掉默认 `*password*`/`*secret*`/`*token*` 脱敏清单）。
- [ ] **核验崩溃应急转储与流式消费者隔离**：关键服务配齐 `dumponexit=true` 与 `dumppath=/var/log/app/jfr-crash` 保留崩溃前最后 10 MiB 飞行记录；使用 `RecordingStream` 做进程内实时订阅时保证 `onEvent` 回调耗时 <1 ms 且无阻塞网络 I/O，并显式设置 `setMaxAge` 与 `setMaxSize` 守住磁盘配额。

---

## 延伸阅读

- **本书相邻篇章**：
  - [JVM-13｜内存布局、Safepoint 与垃圾回收｜TLAB 指针碰撞、TTSP 停顿根因与线程局部 Handshake](./13-tlab-allocation-safepoint-handshake.md)：深入 `SafepointMechanism` 局部轮询页硬件实现与 TTSP 长尾根因，是理解 JEP 518 `arm_local_poll_release` 与 `jdk.SafepointLatency` 的前置基础。
  - [JVM-19｜堆外内存、I/O 与跨语言边界｜JNI 临界区陷阱与 Foreign Function & Memory API（FFM）](./19-jni-ffm-memory-segment-linker.md)：剖析 `_thread_in_native` 状态切换、JNI 临界区阻塞安全点及 FFM 原生调用热点。
  - [JVM-21｜观测、剖析与生产排障｜NMT 原生内存追踪、容器 cgroup 适配、八类 OOM 与 hs_err 崩溃分析](./21-nmt-oom-hs-err-container-limits.md)：系统展开 NMT 排查 `mtTracing` 堆外泄漏、`os::active_processor_count()` 的容器 cgroup 感知与崩溃日志解读。
  - [JVM-22｜观测、剖析与生产排障｜Serviceability、jcmd 诊断矩阵、JVMTI 与 async-profiler 火焰图实战](./22-async-profiler-jcmd-serviceability.md)：深入 `jcmd` Attach 协议、JVMTI 能力开销与 `async-profiler` `perf_events` 硬件/内核火焰图实战。
- **兄弟书在线延伸**：
  - [SRE-Observability](https://zyaochen.github.io/sre-observability/)：从分布式 Trace、Metrics 与 Continuous Profiling 融合视角探讨线上尾延迟归因。
  - [SRE-Runtime](https://zyaochen.github.io/sre-runtime/)：多语言运行时（JVM / Go / Rust / Python）线上观测与资源边界对比。
  - [SRE-System](https://zyaochen.github.io/sre-system/)：Linux 信号投递、`timer_create`、POSIX 时钟源与硬件 PMU 底层原理。
  - [Go 源码长卷](https://zyaochen.github.io/go-source-scroll/)：对照 Go 运行时 `SIGPROF` 驱动的 `runtime/pprof` 与 `runtime/trace` 设计取舍。

---

## 参考文献

[1] OpenJDK 27. jfrStorage.cpp (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/jfr/recorder/storage/jfrStorage.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/jfr/recorder/storage/jfrStorage.cpp)

[2] OpenJDK 27. jfrBuffer.hpp (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/jfr/recorder/storage/jfrBuffer.hpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/jfr/recorder/storage/jfrBuffer.hpp)

[3] OpenJDK 27. jfrOptionSet.cpp (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/jfr/recorder/service/jfrOptionSet.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/jfr/recorder/service/jfrOptionSet.cpp)

[4] OpenJDK 27. jfrChunkWriter.cpp (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/jfr/recorder/repository/jfrChunkWriter.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/jfr/recorder/repository/jfrChunkWriter.cpp)

[5] OpenJDK 27. jfrEncoders.hpp (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/jfr/writers/jfrEncoders.hpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/jfr/writers/jfrEncoders.hpp)

[6] OpenJDK 27. jfrCheckpointManager.cpp (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/jfr/recorder/checkpoint/jfrCheckpointManager.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/jfr/recorder/checkpoint/jfrCheckpointManager.cpp)

[7] OpenJDK 27. jfrStackTraceRepository.cpp (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/jfr/recorder/stacktrace/jfrStackTraceRepository.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/jfr/recorder/stacktrace/jfrStackTraceRepository.cpp)

[8] OpenJDK 27. jfrRecorderService.cpp (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/jfr/recorder/service/jfrRecorderService.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/jfr/recorder/service/jfrRecorderService.cpp)

[9] OpenJDK 27. jfrThreadSampler.cpp (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/jfr/periodic/sampling/jfrThreadSampler.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/jfr/periodic/sampling/jfrThreadSampler.cpp)

[10] OpenJDK 27. jfrSampleRequest.cpp (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/jfr/periodic/sampling/jfrSampleRequest.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/jfr/periodic/sampling/jfrSampleRequest.cpp)

[11] OpenJDK 27. jfrThreadSampling.cpp (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/jfr/periodic/sampling/jfrThreadSampling.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/jfr/periodic/sampling/jfrThreadSampling.cpp)

[12] OpenJDK 27. jfrCPUTimeThreadSampler.cpp (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/jfr/periodic/sampling/jfrCPUTimeThreadSampler.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/jfr/periodic/sampling/jfrCPUTimeThreadSampler.cpp)

[13] OpenJDK 27. JFR metadata.xml (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/jfr/metadata/metadata.xml](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/jfr/metadata/metadata.xml)

[14] OpenJDK 27. EventWriter.java (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/jdk.jfr/share/classes/jdk/jfr/internal/event/EventWriter.java](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/jdk.jfr/share/classes/jdk/jfr/internal/event/EventWriter.java)

[15] OpenJDK 27. PlatformTracer.java (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/jdk.jfr/share/classes/jdk/jfr/internal/tracing/PlatformTracer.java](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/jdk.jfr/share/classes/jdk/jfr/internal/tracing/PlatformTracer.java)

[16] OpenJDK 27. Transform.java (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/jdk.jfr/share/classes/jdk/jfr/internal/tracing/Transform.java](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/jdk.jfr/share/classes/jdk/jfr/internal/tracing/Transform.java)

[17] OpenJDK 27. RecordingStream.java (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/jdk.jfr/share/classes/jdk/jfr/consumer/RecordingStream.java](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/jdk.jfr/share/classes/jdk/jfr/consumer/RecordingStream.java)

[18] Markus Grönlund, Erik Gahlin. JEP 328: Flight Recorder (2018) [https://openjdk.org/jeps/328](https://openjdk.org/jeps/328)

[19] Erik Gahlin, Markus Grönlund. JEP 349: JFR Event Streaming (2020) [https://openjdk.org/jeps/349](https://openjdk.org/jeps/349)

[20] Markus Grönlund. JEP 518: JFR Cooperative Sampling (2025) [https://openjdk.org/jeps/518](https://openjdk.org/jeps/518)

[21] Jaroslav Bachorík, Johannes Bechberger, Ron Pressler. JEP 509: JFR CPU-Time Profiling (Experimental) (2025) [https://openjdk.org/jeps/509](https://openjdk.org/jeps/509)

[22] Erik Gahlin. JEP 520: JFR Method Timing & Tracing (2025) [https://openjdk.org/jeps/520](https://openjdk.org/jeps/520)

[23] OpenJDK. JEP 536: JFR In-Process Data Redaction (2026) [https://openjdk.org/jeps/536](https://openjdk.org/jeps/536)

[24] Oracle. Java Platform, Standard Edition Flight Recorder API Programmer's Guide, Release 25 (2025) [https://docs.oracle.com/en/java/javase/25/jfapi/](https://docs.oracle.com/en/java/javase/25/jfapi/)

[25] Nitsan Wakart. Why (Most) Sampling Java Profilers Are Fucking Terrible (2016) [https://psy-lob-saw.blogspot.com/2016/02/why-most-sampling-java-profilers-are.html](https://psy-lob-saw.blogspot.com/2016/02/why-most-sampling-java-profilers-are.html)

[26] Datadog (`dd-trace-java`). Issue #3778: Continuously increasing off-heap 'Tracing' memory (2022) [https://github.com/DataDog/dd-trace-java/issues/3778](https://github.com/DataDog/dd-trace-java/issues/3778)

[27] Markus Grönlund. OpenJDK PR #10129 (JDK-8293167): Memory leak in JfrThreadSampler if stackdepth is larger than default (64) (2022) [https://github.com/openjdk/jdk/pull/10129](https://github.com/openjdk/jdk/pull/10129)

[28] Volker Simonis. OpenJDK PR #17509 (JDK-8324241): Always record evol_method deps to avoid excessive method flushing (2024) [https://github.com/openjdk/jdk/pull/17509](https://github.com/openjdk/jdk/pull/17509)

[29] Andrei Pangin. OpenJDK PR #33651 (JDK-8396013 / JDK-8396148): JFR: Changing CPU-time sampling period can crash JVM (2026) [https://github.com/openjdk/jdk/pull/33651](https://github.com/openjdk/jdk/pull/33651)

[30] Markus Grönlund. OpenJDK PR #29178 (JDK-8373106): JFR suspend/resume deadlock on macOS in pthreads library (2026) [https://github.com/openjdk/jdk/pull/29178](https://github.com/openjdk/jdk/pull/29178)

---

上一篇：[JVM-19｜堆外内存、I/O 与跨语言边界｜JNI 临界区陷阱与 Foreign Function & Memory API（FFM）](./19-jni-ffm-memory-segment-linker.md) · [目录](./README.md) · 下一篇：[JVM-21｜观测、剖析与生产排障｜NMT 原生内存追踪、容器 cgroup 适配、八类 OOM 与 hs_err 崩溃分析](./21-nmt-oom-hs-err-container-limits.md)
