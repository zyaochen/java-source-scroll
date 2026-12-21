# JVM-21｜观测、剖析与生产排障｜NMT 原生内存追踪、容器 cgroup 适配、八类 OOM 与 hs_err 崩溃分析

> **一句话**：容器化生产环境的 Java 内存与崩溃排障，本质在于厘清「HotSpot 进程内统计」「libc 原生分配器」「Linux 内核 cgroup 裁决」三套不重叠的视图——OpenJDK 27（`jdk-27.0.1.1-ga`）以 18 B 块头与红黑树 `VMATree` 将虚存追踪由 O(N) 链表升级为 O(log M) 树结构并配备 `MallocLimit` 熔断与 `TrimNativeHeapInterval` 修剪，以解耦 `/proc/cgroups` 的 cgroup v2 探测与父限额上溯收紧容器配额，以 G1 接入 `UseGCOverheadLimit` 补齐八类 OOM 防线，并以步进式 `hs_err_pid.log` 将 `SIGSEGV`/`SIGBUS`/`SIGILL` 精准归因。
>
> 🎯 **这篇文档解决什么问题**：基于 OpenJDK 27（`jdk-27.0.1.1-ga`）源码与 `calc/21.py` 复算模型，拆解 NMT 18 B 块头、`NMTPreInit`、红黑树 `VMATree` 与 glibc 64 MiB Arena 盲区；追踪 cgroup v1/v2 探测、`cpu.max`/`MaxRAMPercentage` 收敛、`MallocLimit` 与 `malloc_trim` 时序；量化 NMT 开销与 2–16 GiB Pod 安全配额；构建八类 OOM 分诊树与 `hs_err` 五步归因法；复盘三起公开事故与一起 4 GiB 容器推演，收尾于 12 条 Runbook 清单。
>
> 使用方式：全文沿结构、时序、成本、演进与诊断四维展开，源码路径、默认值与算例均核对 OpenJDK 27；文中公开资料核对于 2026 年 12 月。

## 导读 · 先给结论

- **结论 1（NMT 用 18 B 块头与红黑树 `VMATree` 覆盖 28 类子系统，但存在三大盲区）**：开启 `-XX:NativeMemoryTracking=summary|detail` 后，每次 `os::malloc` 附加 16 B `MallocHeader` 与 2 B 尾金丝雀（合计 18 B），经 glibc 16 B 对齐后小块净增 16 B 或 32 B；虚存由红黑树 `VMATree` 维护，大幅消除旧有序链表的 O(N) 瓶颈（万级区间微基准提速 70 倍以上）。NMT 对 glibc 64 MiB Arena 碎片、JNI/FFM 直调 `malloc` 与 cgroup 计入的 Linux Page Cache 均不可见，对账需配合 `jcmd System.map` 与 `System.native_heap_info`。
- **结论 2（宿主机核数驱动的 glibc Arena 上限是「堆平稳却 Exit 137」的高频隐因）**：64 位 Linux 下 glibc 默认按宿主机核数的 8 倍设 Arena 上限（64 核达 512 个 64 MiB 区），忽略容器 CPU quota。48 个活跃 Arena 各滞留 24 MiB 即隐藏 1,152 MiB RSS；设置 `MALLOC_ARENA_MAX=2` 或 `4` 可压至 48/96 MiB，叠加 `-XX:TrimNativeHeapInterval` 定时 `malloc_trim(0)` 归还内核[[20]](https://github.com/openjdk/jdk/pull/14781)。
- **结论 3（OpenJDK 27 容器探测已解耦 `/proc/cgroups` 并停用 `cpu.shares`，安全堆占比随规格递升）**：`OSContainer::init()` 经 `cgroup.controllers` 识别 cgroup v2 并用 `CgroupUtil::adjust_controller()` 上溯父级最小限额，绕开 Linux 6.12 失灵；核数仅取 $`\lceil \text{quota}/\text{period} \rceil`$。因非堆基底固定，2/4/8/16 GiB Pod 的安全 `MaxRAMPercentage` 依次约为 50.0%、62.5%、68.8% 与 71.9%。
- **结论 4（八类 OOM 贯穿堆内至内核强杀，JDK 27 G1 已补齐 GC 过载熔断）**：`Java heap space`、`GC overhead limit exceeded`（98% 耗时 / 2% 空闲 / 连续 5 次，G1 经 PR `#27950` 接入[[26]](https://github.com/openjdk/jdk/pull/27950)）、`Metaspace`（默认无上限）、`Compressed class space`（默认 1 GiB）、`Direct buffer memory`（退避 511 ms）、`unable to create native thread`（4 次 `EAGAIN` 共 7 ms）、`Requested array size exceeds VM limit`（2,147,483,645）与容器 `OOMKilled`（Exit 137）各有唯一指纹。
- **结论 5（`hs_err_pid.log` 解读遵循「信号 + `si_addr` + 帧前缀 + 寄存器映射 + 编译任务」五步法）**：`frame::print_on_error()` 将顶帧标为 `C`/`V`/`J`/`j`/`v` 五类。`C` 指向 JNI/libc，`V` 叠 `Current CompileTask` 多为 C2 缺陷（可用 `CompileCommand=exclude` 应急止血），`SIGBUS` 指向截断 `mmap` 或 `/tmp` 写满，而 `Register to memory mapping` 回调 NMT 向前扫描 4 KiB 识别悬空 C 堆块。

全文沿结构、时序、成本、演进与诊断四维推进：先拆解 NMT 双轨结构与进程 RSS 五层边界；再追踪 cgroup v1/v2 探测、`MallocLimit` 与后台修剪时序；随后量化 NMT 开销、glibc 盲区与 2–16 GiB 容器预算；接着构建八类 OOM 与 `hs_err` 诊断体系；最后复盘三起公开事故与 4 GiB 容器推演，收尾于 12 条 Runbook。

![JVM 原生内存与容器治理的四代演进路线](assets/21-nmt-oom-hs-err-container-limits/fig-01.svg)

| 章节 | 回答的线上问题 | 核心机制 | 首选工具 |
|---|---|---|---|
| 第 1 章 | NMT 如何追踪原生内存，为何 RSS 总是高于堆加 NMT | 18 B `MallocHeader`、`NMTPreInit`、红黑树 `VMATree`、glibc Arena | `jcmd VM.native_memory` / `System.map` |
| 第 2 章 | JVM 在容器内如何读取 cgroup v1/v2 限额并防原生失控 | `OSContainer`、父路径上溯、`cpu.max`/`memory.max`、`MallocLimit`、`malloc_trim` | `java -XshowSettings:system` |
| 第 3 章 | NMT 开销、glibc 碎片与不同规格 Pod 安全堆占比如何测算 | 16 B 对齐阶梯、`8 × 核数` Arena 模型、2–16 GiB 全量预算表 | `jcmd System.native_heap_info` |
| 第 4 章 | 遇到八类 OOM 与 `hs_err_pid.log` 崩溃如何快速分诊定责 | 八类 OOM 触发链、`VMError::report` 步进日志、五类帧前缀与 `si_addr` | `jcmd` / `dmesg` / `hs_err_pid.log` |
| 第 5 章 | 真实生产中 Arena 碎片、Kernel 6.12 失灵与 C2 崩溃如何演进 | Presto `#8993`、Bottlerocket `#4549`、Adoptium `#1191`、4 GiB 推演 | `pmap -x` / `fastdebug` |
| 第 6 章 | 容器化 JDK 27 上线前需要核验哪 12 条内存与崩溃防线 | 配额、NMT、Arena、`Trim`、OOM 转储与 `ErrorFile` 留痕清单 | `jcmd` / K8s manifest |

---

## 第 1 章 · 结构：NMT 双轨追踪机制、glibc Arena 碎片与进程 RSS 边界

当线上 Java 堆稳定在 60% 以下而容器监控 RSS 持续攀升时，根因即落入原生内存域。Native Memory Tracking（NMT）是 HotSpot 内建的进程内观测引擎，用好它的前提是看清它究竟包装了哪两条分配轨道，又放过了哪些内核可见的物理内存。

### 1.1 `MemTracker` 三态、28 类 `MemTag` 与 18 B `MallocHeader` 剖面

OpenJDK 27 在 `memTracker.cpp` 中将追踪级别定义为单调枚举 `NMT_unknown < NMT_off < NMT_summary < NMT_detail`[[1]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/nmt/memTracker.cpp)。Product 构建默认 `-XX:NativeMemoryTracking=off`（Debug 默认 `summary`）。由于开启追踪会改写每次 `os::malloc` 的块内存布局，级别在 `MemTracker::initialize()` 解析参数后永久锁定，运行期无法用 `jcmd` 从 `off` 热开启。

OpenJDK 27 在 `memTag.hpp` 通过 `MEMORY_TAG_DO` 定义了 28 个 `MemTag`（JDK 24 起由 `MEMFLAGS` 更名，底层 `uint8_t` 以塞入块头单字节）。线上占比最高的核心分类如下：

| `MemTag` 枚举 | NMT 展示名 | 主要来源 | 典型异常信号 |
|---|---|---|---|
| `mtJavaHeap` | `Java Heap` | Java 堆 `mmap` 保留与提交区间 | 正常应贴近 `-Xms`..`-Xmx` |
| `mtClass` / `mtMetaspace` | `Class` / `Metaspace` | 压缩类空间与非类元数据块 | 动态代理/脚本导致类加载器泄漏 |
| `mtThread` / `mtThreadStack` | `Thread` / `Thread Stack` | `JavaThread` 对象与 OS 线程栈 | 平台线程池失控或未及时销毁 |
| `mtCode` | `Code` | 分段 `CodeCache` 与汇编桩 | 动态字节码热点或编译器异常膨胀 |
| `mtGC` / `mtGCCardSet` | `GC` / `GCCardSet` | G1 卡表、RSet、标记位图、ZPage 元数据 | 大堆跨区引用密集致 RSet 超堆 10% |
| `mtCompiler` / `mtChunk` | `Compiler` / `Arena Chunk` | C2 理想图编译 Arena 暂存块 | 超大方法单次编译耗数百 MiB |
| `mtInternal` / `mtOther` | `Internal` / `Other` | VM 内部缓冲与部分 JDK 库原生分配 | `Unsafe` 分配或内部缓冲滞留 |
| `mtSymbol` / `mtTracing` | `Symbol` / `Tracing` | `SymbolTable`/`StringTable` 与 JFR 缓冲 | 字符串驻留暴涨或 JFR 采样栈泄漏 |
| `mtNMT` | `Native Memory Tracking` | NMT 自身哈希表、块头与 `VMATree` 节点 | `detail` 模式调用点极多时升至数十 MiB |

NMT 对 C-Heap（`os::malloc` / `os::realloc` / `os::free`）采用「带内块头 + 尾部金丝雀」设计。`mallocHeader.hpp` 以 `STATIC_ASSERT(sizeof(MallocHeader) == (sizeof(uint64_t) * 2))` 将头部锁死为 16 B，保证用户载荷起始地址在 64 位平台满足 16 B 自然对齐[[2]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/nmt/mallocHeader.hpp)：

```text
64 位 LP64 下单次 os::malloc 物理布局（总附加 = 16 B 头 + 2 B 尾 = 18 B）

偏移(B)  0..7 (8 B)     8..11 (4 B)     12 (1 B)  13 (1 B)  14..15 (2 B)  16 .. 16+size-1     16+size .. +1
        +--------------+---------------+---------+---------+-------------+-------------------+---------------+
        | size_t _size | _mst_marker   | _mem_tag| _unused | _canary     |   User Payload    | footer canary |
        | 用户请求字节 | (bucket<<16)  | 28类枚举| 保留填充| 活: 0xE99E  |  (16 B 对齐返回)  | 活: 0xE88E    |
        |              |   | pos_idx   |         |         | 死: 0xD99D  |                   | 死: 0xD88D    |
        +--------------+---------------+---------+---------+-------------+-------------------+---------------+
```

该布局在释放与排障路径上提供了三项关键能力：

- **零查表 O(1) 扣减**：`os::free(p)` 只需将指针回退 16 B 即可读出 `_size`、`_mem_tag` 与 `_mst_marker`，直接扣减 `MallocMemorySummary` 原子计数器，免去维护外部全局指针表[[3]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/nmt/mallocTracker.cpp)。
- **双端金丝雀越界自检**：载荷前的 2 B `_canary`（活 `0xE99E`、死 `0xD99D`）捕捉负偏移踩踏与双重释放；紧贴载荷末尾的 2 B 尾部金丝雀（活 `0xE88E`、死 `0xD88D`，按字节拆分兼容非对齐尾址）捕捉正向溢出。`record_free_block()` 每次经 `kill_block()` 校验，发现损坏立即打印十六进制转储并致命退出。
- **4,099 桶调用点表**：仅在 `detail` 模式下初始化 `MallocSiteTable`（`mallocSiteTable.hpp`），采用固定 `table_size = 4099` 素数桶的开放链式哈希表，保存 `NMT_TrackingStackDepth = 4` 帧原生调用栈，将 `(bucket_idx << 16) | pos_idx` 压入 `_mst_marker` 供 `jcmd VM.native_memory detail` 聚合输出[[4]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/nmt/mallocSiteTable.hpp)。

针对「参数解析前已触发数千次早期 `os::malloc`（约 300–500 块继续存活）、尚无 16 B 块头」的冷启动悖论，HotSpot 在 `nmtPreInit.hpp` 中实现了 `NMTPreInit`：预初始化阶段将 24 B 链表节点直接附在原生 `malloc(3)` 块前构成开放哈希表；`MemTracker::initialize()` 调用 `NMTPreInit::pre_to_post()` 将其冻结为只读查找表[[5]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/nmt/nmtPreInit.hpp)。后续每次 `os::free(p)` 先做一次 O(1) 只读探查，命中即按无块头早分配释放，未命中才回退 16 B 读取 `MallocHeader`。

![NMT 双轨追踪结构：18字节块头与红黑树映射](assets/21-nmt-oom-hs-err-container-limits/fig-02.svg)

### 1.2 `VirtualMemoryTracker` 与红黑树 `VMATree`：从 O(N) 链表到边界点树

Java 堆、Metaspace、CodeCache、CDS 与线程栈均经 `os::reserve_memory`（`mmap(..., PROT_NONE)`）与 `os::commit_memory`（赋读写权限）向内核申领虚存，走 NMT 第二轨道 `VirtualMemoryTracker`[[6]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/nmt/virtualMemoryTracker.cpp)。

JDK 26 以前，虚存区间存放在单向链表里，高并发提交或数千条线程栈切分时操作退化为 O(N) 并放大 `NmtVirtualMemory_lock` 争用。JDK 26 的 PR `#20425`（JDK-8337217）将底层重写为 `VMATree`，OpenJDK 27 中进一步以平衡红黑树（`RBTree`，`vmatree.hpp`）维护数轴边界点结构[[7]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/nmt/vmatree.hpp)[[23]](https://github.com/openjdk/jdk/pull/20425)：

- **边界点编码与 40 倍提速**：`VMATree` 仅在地址状态跳变处插入节点，记录右侧区间 `StateType`（`Released = 0`、`Reserved = 1`、`Committed = 3`）、`MemTag` 与 `StackIndex`；每次区间变更在 O(log M) 内合并相邻同态段并产出 `VMATree::SummaryDiff`，经 `apply_summary_diff()` 直接原子更新 `VirtualMemorySummary` 的 `reserved`/`committed` 与峰值，PR `#20425` 微基准在 10,000 区间插入删除场景下测得较旧链表提速 70 倍以上。
- **线程栈惰性驻留探测**：线程栈创建时按 `-Xss`（默认 1 MiB）保留虚址，物理页由缺页中断懒提交。为消除实时追踪开销，`VirtualMemoryTracker` 仅在执行 `jcmd VM.native_memory` 快照瞬间，由 `SnapshotThreadStackWalker` 遍历 `mtThreadStack` 并调用 `os::first_resident_in_range()`（Linux 下依托 `mincore(2)`）补计真实驻留页。因此 250 条默认 `-Xss1m` 线程在 NMT 中常显示 `reserved=250 MiB`、`committed≈62.5 MiB`（每线程约 256 KiB）。

### 1.3 为何进程 RSS 总是高于「Heap + NMT」：五层归属与 glibc 64 MiB Arena 盲区

容器内进程向内核索取的内存共分五层，而 NMT 仅覆及最内两层：

- **Java Heap 与 HotSpot 原生子系统（NMT 可见）**：覆盖经 `os::malloc` 与 `os::reserve_memory`/`commit_memory` 包装的 28 类 `MemTag`。刚提交未写触页时 `committed` 可略高于物理 RSS，但稳态服务中 RSS 显著反超 NMT 的主因全部在下方三层。
- **glibc `ptmalloc2` 64 MiB Arena 碎片滞留（头号盲区）**：`os::malloc` 底层仍走 glibc `malloc(3)`。64 位 Linux 默认按宿主机逻辑核数的 8 倍设 Arena 上限（$`8 \times N_{\text{host\_cpu}}`$），不看容器 CPU quota；每个非主 Arena 经 `mmap` 申请 64 MiB 对齐区。当突发分配被 `os::free()` 释放后 NMT 立即清零，但只要该 64 MiB 区尾部钉着一个长存活小对象，glibc 便无法收缩归还中间大片空闲页，令匿名 RSS 居高不下。
- **第三方 JNI、FFM 与底层原生库直调 libc（第二盲区）**：`java.util.zip.Inflater`/`Deflater`（`libz`）、Netty OpenSSL（`netty-tcnative`）、RocksDB JNI、Snappy/Zstd 及 `FileChannel.map()` 的 `MappedByteBuffer` 均绕过 `os::malloc`，在 NMT 中完全隐身。
- **Linux Page Cache 与内核 Slab（容器裁决层）**：cgroup v2 的 `memory.current` 统计的是匿名 RSS（`memory.stat` 的 `anon`）+ 文件页缓存（`file`）+ 内核 Slab 之和[[11]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/os/linux/cgroupV2Subsystem_linux.cpp)。脏页写回滞后或大流量顺序读写叠加 `anon` 突刺时，会直接推撞 `memory.max`。

![RSS为何高于堆加NMT：五层边界与glibc盲区](assets/21-nmt-oom-hs-err-container-limits/fig-03.svg)

OpenJDK 22（PR `#16301`）引入的 `jcmd <pid> System.map`（`memMapPrinter.cpp`）打通了这两套视图：它读取 `/proc/<pid>/smaps`，将每段 VMA 的真实 `rss`、`swap` 与 `VMATree` 交叉标注为 `JAVAHEAP`/`CLASS`/`CODE`/`META`/`STACK`/`POLL`/`GC`，未命中标签的 64 MiB 匿名块瞬间原形毕露[[8]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/nmt/memMapPrinter.cpp)[[21]](https://github.com/openjdk/jdk/pull/16301)。配合 `jcmd <pid> System.native_heap_info`（调 glibc `malloc_info(3)` 输出各 Arena 空闲块 XML），可迅速区分 HotSpot 泄漏、glibc 碎片与 JNI 泄漏。针对 glibc 碎片，生产上按需叠加三项措施：设 OS 环境变量 `MALLOC_ARENA_MAX=2`（或 `4`，非 `-D` 属性）、启用 `-XX:TrimNativeHeapInterval` 定时修剪、或在重度 JNI/压缩引擎上用 `LD_PRELOAD` 切换 `jemalloc`。

---

## 第 2 章 · 时序：容器 cgroup v1/v2 探测、嵌套限额上溯、MallocLimit 熔断与原生堆修剪

从静态结构转向运行期控制流。容器化 JVM 的稳定性取决于两段关键时序：启动期能否读准 cgroup v1/v2 限额并合理收敛并发度与堆上限；运行期能否用 `MallocLimit` 抢在静默强杀前留证，并用后台修剪线程安全归还空闲页。

### 2.1 `OSContainer::init()` 与 cgroup v1/v2 统一探测及嵌套限额上溯

OpenJDK 27 在 Linux 默认开启 `-XX:+UseContainerSupport`。启动早期 `OSContainer::init()`（`osContainer_linux.cpp`）按三步完成容器探测[[10]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/os/linux/osContainer_linux.cpp)：

- **解耦 `/proc/cgroups` 的统一层级识别**：`CgroupSubsystemFactory::create()` 解析 `/proc/self/mountinfo` 与 `/proc/self/cgroup`。旧版 JDK 依赖 `/proc/cgroups` 校验控制器，在 Linux 6.12 关闭旧 v1 配置后集体失效[[27]](https://docs.kernel.org/admin-guide/cgroup-v2.html)；PR `#23811`（JDK-8347811 / JDK-8349988）起改凭挂载类型 `cgroup2` 与 `cgroup.controllers` 验证可用性，彻底脱离 `/proc/cgroups`。
- **嵌套父目录限额上溯**：在 Kubernetes Pod/Slice 嵌套层级中，叶子容器自身的 `memory.max` 或 `cpu.max` 可能为 `max`，约束实际设在父节点。PR `#17198`（JDK-8322420）引入 `CgroupUtil::adjust_controller()`（`cgroupUtil_linux.cpp`），从当前路径逐级截短上溯至 `/`，取沿途最小有效限额并将控制器锚定至该祖先目录[[12]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/os/linux/cgroupUtil_linux.cpp)[[22]](https://github.com/openjdk/jdk/pull/17198)。
- **二步容器判定与 20 ms 缓存**：先查必需控制器是否全为只读（`ro`）挂载；否则再查是否存在任何有限 `memory.max`/`memory.high`/`memory.low` 或小于宿主机核数的 CPU 配额（兼顾 systemd slice）。运行期 `CachingCgroupController` 按 `OSCONTAINER_CACHE_TIMEOUT = NANOSECS_PER_SEC / 50`（20 ms）缓存读数，既避免高频打开伪文件，又能及时响应 K8s 原地垂直扩缩容。

| 指标维度 | cgroup v1 文件 | cgroup v2 文件（`cgroupV2Subsystem_linux.cpp`） | OpenJDK 27 解析要点 |
|---|---|---|---|
| 内存硬限 | `memory.limit_in_bytes` / `hierarchical_memory_limit` | `memory.max` | `max` 映为无上限；大于等于宿主机物理内存则回退宿主机 |
| 节流/软限 | `memory.soft_limit_in_bytes` | `memory.high` / `memory.low` | `memory.high` 触发内核直接回收与分配节流，先于 OOM 现毛刺 |
| 当前用量 | `memory.usage_in_bytes` | `memory.current`（峰值 `memory.peak`） | 含 `anon` + `file` + Slab，是 OOMKilled 直接判据 |
| 匿名/缓存拆分 | `memory.stat` (`rss` / `cache`) | `memory.stat` (`anon` / `file`) | 对比 `anon` 与 `file` 剥离可回收页缓存干扰 |
| Swap 合计量 | `memory.memsw.limit_in_bytes` | `memory.swap.max` + `memory.max` | v2 分文件存放，HotSpot 自动求和统一上报 |
| CPU 绝对配额 | `cpu.cfs_quota_us` / `cpu.cfs_period_us` | `cpu.max`（`<quota> <period>`） | 决定 `active_processor_count` 的唯一容器输入 |
| CPU 相对权重 | `cpu.shares`（基准 1024） | `cpu.weight`（1..10000，默认 100） | 不再算核数；仅经 crun 1.24 二次逆公式折算 OCI shares 供展示 |
| 最大任务数 | `pids.max` / `pids.current` | `pids.max` / `pids.current` | 触顶致 `pthread_create` 报 `EAGAIN` 并抛线程 OOM |

![容器启动期cgroup v2探测与堆上限收敛时序](assets/21-nmt-oom-hs-err-container-limits/fig-04.svg)

### 2.2 CPU 配额解析与 `MaxRAMPercentage` 堆大小启发式收敛

在 CPU 维度，Kubernetes `requests.cpu` 映射为 `cpu.shares`/`cpu.weight`，`limits.cpu` 映射为 `cpu.cfs_quota_us`/`cpu.max`。自 JDK 19（PR `#7666` / JDK-8281181）起，OpenJDK 停止使用 `cpu.shares` 计算核数，避免未设 `limits` 的 Pod 被 `requests: 500m` 锁死在单核[[19]](https://github.com/openjdk/jdk/pull/7666)。OpenJDK 27 严格按三级优先级收敛有效核数：

$$N_{\text{active}} = \begin{cases} \text{ActiveProcessorCount}, & \text{显式设置 } \texttt{-XX:ActiveProcessorCount} > 0 \\ \min\!\left(N_{\text{affinity}},\; \left\lceil \dfrac{\text{quota}}{\text{period}} \right\rceil\right), & \text{容器内且 } \text{quota} > 0,\; \text{period} > 0 \\ N_{\text{affinity}}, & \text{无 CPU 配额限流} \end{cases}$$

其中 $`N_{\text{affinity}}`$ 来自 `sched_getaffinity(2)`。`os_linux.cpp` 对配额比做 `ceilf` 向上取整：配 `1500m`（`150000/100000`）时 JVM 看到 2 核而非 1 核。而在指标接口 `CgroupV2CpuController::cpu_shares()` 中，OpenJDK 27 用 crun 1.24 二次对数逆公式将 `cpu.weight`（$`y \in [1, 10000]`$，默认 100 映射 `-1`）还原为 OCI `cpu.shares`（$`x \in [2, 262144]`$），当 $`x > 1024`$ 时对齐至最近的 1024 倍数（如 `weight=200` 还原为 2048、`weight=1000` 还原为 17408）[[11]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/os/linux/cgroupV2Subsystem_linux.cpp)：

$$x = \left\lfloor 2^{\,\frac{-125 + \sqrt{16129 + 2448 \log_{10}(y)}}{2}} \right\rfloor$$

在内存维度，未显式传入 `-Xmx` 时，`GCArguments::set_heap_size()`（`gcArguments.cpp`）以 `os::physical_memory()` 读得的容器有效上限 $`M_{\text{avail}}`$ 为基准收敛默认堆[[13]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/shared/gcArguments.cpp)：

- `MaxRAMPercentage` 默认 25.0、`MinRAMPercentage` 默认 50.0、`InitialRAMPercentage` 默认 0.0（未设 `-Xms` 时 `InitialHeapSize` 回落至 `MAX3(0, OldSize + NewSize, MinHeapSize)`，避免冷启动过度预留）。
- 64 位 `MaxHeapSize` 编译期默认基线为 `ScaleForWordSize(96 * MiB)`，即 $`\text{align\_down}(96\text{ MiB} \times 13 / 10, 8) \approx 124.80\text{ MiB}`$。仅当 $`M_{\text{avail}} \times 50\% < 124.80\text{ MiB}`$（容器小于 249.60 MiB）时走小内存分支取 50%；达到或超过 256 MiB 一律走常规分支取 $`\max(M_{\text{avail}} \times \text{MaxRAMPercentage}/100,\; 124.80\text{ MiB})`$。
- 若大容器用户显式设 `MaxRAMPercentage` 令推算堆跨过约 32 GiB，OpenJDK 27 自动关闭 `UseCompressedOops` 允许突破压缩指针上限；而全默认参数则将其钳位在压缩指针边界内以保住 4 B 指针红利。

### 2.3 `MallocLimit` 分类熔断与 `NativeHeapTrimmerThread` 周期修剪时序

被动追踪之外，OpenJDK 27 在原生内存治理链路提供了两道主动护栏：

- **`-XX:MallocLimit` 原生分配熔断**：诊断参数（需 `-XX:+UnlockDiagnosticVMOptions` 与 `NativeMemoryTracking=summary|detail`），支持全局 `-XX:MallocLimit=<size>[:oom|fatal]` 与分类 `-XX:MallocLimit=compiler:200m:oom,code:100m`（默认动作 `fatal`）[[3]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/nmt/mallocTracker.cpp)。`fatal` 模式在累计值越界瞬间触发 `fatal(...)` 写出携带精确 C++ 栈与 NMT 摘要的 `hs_err_pid.log`，把静默 Exit 137 变成带第一现场的受控退出；`oom` 模式返回 `nullptr` 令 C2 等子系统优雅放弃单次编译退回解释执行。若阈值恰在 `VMError::is_error_reported()` 期间触发，`mallocTracker.cpp` 禁止再次调用 `fatal()`（最多记 10 次告警），防止递归撕裂崩溃日志。
- **`-XX:TrimNativeHeapInterval` 后台周期修剪**：产品参数（默认 0 关闭，单位 ms，如 `60000`）在 Linux glibc 上启动 `"Native Heap Trimmer"` 后台线程，定期调用 `::malloc_trim(0)` 归还各 Arena 空闲页[[9]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/trimNativeHeap.cpp)。为防止修剪持锁撞上安全点放大 STW 尾延迟，`NativeHeapTrimmerThread::run()` 唤醒后先检查 `SafepointSynchronize::is_at_safepoint() || is_synchronizing()` 与 `_suspend_count > 0`，命中即按 $`\min(\text{TrimNativeHeapInterval}, 250\text{ ms})`$ 退避重探，且仅在 `-Xlog:trimnative=info` 时读取 `/proc/self/status` 统计前后 `VmRSS + VmSwap` 差值。运维亦可随时执行 `jcmd <pid> System.trim_native_heap` 手动验证可回收规模。

![NMT预初始化与MallocLimit和周期修剪状态流转](assets/21-nmt-oom-hs-err-container-limits/fig-05.svg)

---

## 第 3 章 · 成本与预算：NMT 追踪开销、glibc 盲区膨胀与容器内存全量预算公式

线上开启 NMT、限制 Arena 或划定容器堆比例均可在部署前精确量化。本节全部数据由纯标准库脚本 `calc/21.py` 逐项复算。

### 3.1 NMT 元数据开销定量模型：18 B 块头的 16 B 对齐阶梯效应

开启 NMT 后每次 `os::malloc(payload)` 实际向 glibc 请求 $`\text{payload} + 18`$ B。64 位 Linux glibc `ptmalloc2` 自带 8 B chunk 头并向上 16 B 对齐（最小 32 B），实际块大小 $`S_{\text{glibc}}(r) = \max(32,\; \text{align\_up}_{16}(r + 8))`$，令 18 B 呈现出「+16 B / +32 B 阶梯效应」：

| 用户载荷 `payload` | 原始增幅（+18 B） | 未开 NMT glibc 块 | 开启 NMT glibc 块 | 实际净增 | 实际净增比 |
|---|---|---|---|---|---|
| 16 B | +112.5% | 32 B | 48 B | +16 B | +50.0% |
| 24 B | +75.0% | 32 B | 64 B | +32 B | +100.0% |
| 32 B | +56.2% | 48 B | 64 B | +16 B | +33.3% |
| 64 B | +28.1% | 80 B | 96 B | +16 B | +20.0% |
| 128 B | +14.1% | 144 B | 160 B | +16 B | +11.1% |
| 256 B | +7.0% | 272 B | 288 B | +16 B | +5.9% |
| 1,024 B | +1.8% | 1,040 B | 1,056 B | +16 B | +1.5% |
| 4,096 B | +0.4% | 4,112 B | 4,128 B | +16 B | +0.4% |

24 B 这类 `payload ≡ 8 (mod 16)` 对象恰好跨过两道 16 B 线而净增 32 B；均匀分布下每块均值约 +24 B。中型服务同时存活 500,000 个原生对象时，NMT 块头原始占 8.58 MiB，经 glibc 对齐后真实物理增量为 11.44 MiB。`detail` 模式额外增加 `MallocSiteTable`：4,099 桶数组仅 32.02 KiB，累积 4,000 条 4 帧唯一调用点也仅 532.02 KiB（0.52 MiB）。`summary` 与 `detail` 的真正分水岭在 CPU：`summary` 仅做一次原子加法（吞吐损耗约 1%–2%，适合全量常驻），`detail` 每次 `os::malloc` 需采 4 帧原生栈（原生分配密集期耗 5%–10% CPU，适合灰度或复现节点按需开启）。

### 3.2 宿主机核数驱动的 glibc Arena 盲区膨胀测算

高配物理宿主机混部小规格 Java Pod 时，glibc 依宿主机逻辑核数放宽 Arena 上限会放大盲区：

| 宿主机逻辑核数 | 默认 Arena 上限（`8 × 核数`） | 理论 VSZ 天花板（64 MiB/区） | 48 活跃区均留 16 MiB RSS | 48 活跃区均留 24 MiB RSS |
|---|---|---|---|---|
| 8 核 | 64 | 4.0 GiB | 768 MiB | 1,152 MiB |
| 16 核 | 128 | 8.0 GiB | 768 MiB | 1,152 MiB |
| 32 核 | 256 | 16.0 GiB | 768 MiB | 1,152 MiB |
| 48 核 | 384 | 24.0 GiB | 768 MiB | 1,152 MiB |
| 64 核 | 512 | 32.0 GiB | 768 MiB | 1,152 MiB |

48 条并发线程在压缩、TLS 或编译突发后各滞留 24 MiB 碎片即可隐藏 1,152 MiB RSS；设置 `MALLOC_ARENA_MAX=2` 或 `4` 可将同等最坏滞留压至 48 MiB 或 96 MiB，降幅超 91.7%。

### 3.3 容器内存全量预算公式与 2–16 GiB Pod 配额矩阵

容器内存硬约束遵循全量恒等式：

$$M_{\text{limit}} \ge M_{\text{heap}} + M_{\text{meta}} + M_{\text{code}} + M_{\text{direct}} + N_{\text{thread}} \cdot S_{\text{stack,rss}} + M_{\text{gc\_native}} + M_{\text{glibc}} + M_{\text{os\_margin}}$$

因为 Metaspace、CodeCache（64 位分层编译默认 240 MiB）、线程栈 RSS（约 256 KiB/条）与 glibc 上限存在固定基底，所有规格套用固定 `MaxRAMPercentage=75.0` 会在小容器中必然超限。对比 JDK 27 默认启发式与推荐 G1 配额：

| 容器限额 `memory.max` | JDK 27 默认堆上限（分支） | 65% 堆估算 | 75% 堆估算 | 推荐 G1 堆上限（安全占比） | 推荐全量估算 / 预留余量 |
|---|---|---|---|---|---|
| 128 MiB | 64.00 MiB（`MinRAMPercentage` 50%） | 83.2 MiB | 96.0 MiB | 仅极简 CLI | 低于 249.60 MiB 阈值 |
| 256 MiB | 124.80 MiB（下限钳位 `ScaleForWordSize(96M)`） | 166.4 MiB | 192.0 MiB | 仅轻量工具 | 非堆基底占比过高 |
| 2,048 MiB（2 GiB） | 512.00 MiB（`MaxRAMPercentage` 25%） | 1,331.2 MiB | 1,536.0 MiB | 1,024 MiB（50.0%） | 1,693.5 MiB / 余 354.5 MiB（17.3%） |
| 4,096 MiB（4 GiB） | 1,024.00 MiB（`MaxRAMPercentage` 25%） | 2,662.4 MiB | 3,072.0 MiB | 2,560 MiB（62.5%） | 3,694.5 MiB / 余 401.5 MiB（9.8%） |
| 8,192 MiB（8 GiB） | 2,048.00 MiB（`MaxRAMPercentage` 25%） | 5,324.8 MiB | 6,144.0 MiB | 5,632 MiB（68.8%） | 7,524.0 MiB / 余 668.0 MiB（8.2%） |
| 16,384 MiB（16 GiB） | 4,096.00 MiB（`MaxRAMPercentage` 25%） | 10,649.6 MiB | 12,288.0 MiB | 11,776 MiB（71.9%） | 15,010.0 MiB / 余 1,374.0 MiB（8.4%） |

![容器规格与非堆开销决定MaxRAMPercentage安全上限](assets/21-nmt-oom-hs-err-container-limits/fig-06.svg)

同步核对 `cpu.max`（默认周期 100,000 μs）对并发度的联动影响：

| K8s `limits.cpu` | `cpu.max`（μs） | 精确比值 | `active_processor_count` | `ParallelGCThreads` | `ForkJoinPool.commonPool` |
|---|---|---|---|---|---|
| 500m | `50000 100000` | 0.50 | 1 | 1 | 1 |
| 1000m | `100000 100000` | 1.00 | 1 | 1 | 1 |
| 1500m | `150000 100000` | 1.50 | 2 | 2 | 1 |
| 2000m | `200000 100000` | 2.00 | 2 | 2 | 1 |
| 2500m | `250000 100000` | 2.50 | 3 | 3 | 2 |
| 4000m | `400000 100000` | 4.00 | 4 | 4 | 3 |
| 8000m | `800000 100000` | 8.00 | 8 | 8 | 7 |
| 16000m | `1600000 100000` | 16.00 | 16 | 13 | 15 |

`1500m` 因向上取整为 2 核易在 CFS 周期内提前用尽配额触发 CPU Throttling，而 `2000m` 下 `commonPool` 默认并行度仍为 1，均需按业务特性评估调整。

---

## 第 4 章 · 演进与诊断体系：八类 OOM 完整分诊树与 `hs_err_pid.log` 逐段解读

线上异常退出主要落入内存耗尽与致命信号崩溃两域。本节按 OpenJDK 27 源码建立八类 OOM 完整分诊矩阵与 `hs_err_pid.log` 五步归因漏斗。

### 4.1 八类 JVM OOM 完整诊断树与源码触发边界

HotSpot 在 `Universe::genesis()`（`universe.cpp`）预分配多类 `OutOfMemoryError` 实例，保证堆枯竭时仍可抛错；但默认仅预留 `PreallocatedOutOfMemoryErrorCount = 4` 个带栈槽位，第 5 次及以上连续堆 OOM 会复用无栈单例，因此第一时间抓获首条堆栈或开启 `-XX:+HeapDumpOnOutOfMemoryError` 极为关键[[14]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/memory/universe.cpp)。

![八类JVM内存溢出快速分诊树：从报错串定位根因](assets/21-nmt-oom-hs-err-container-limits/fig-07.svg)

按报错指纹与源码边界，八类 OOM 分诊如下：

- **1. `Java heap space`（含标量替换退化 `failed reallocation of scalar replaced objects`）**：`universe.cpp` 预置 `_oom_java_heap` 与 `_oom_realloc_objects`。Full GC 后仍无法满足对象（或 G1 巨型对象连续 Region）分配、或 C2 逆优化重建标量替换对象失败时抛出。开 `-XX:+HeapDumpOnOutOfMemoryError -XX:HeapDumpGzipLevel=1`，用 Eclipse MAT 查 Dominator Tree 与 GC Roots。
- **2. `GC overhead limit exceeded`**：由 `UseGCOverheadLimit`（默认开）、`GCTimeLimit = 98%`、`GCHeapFreeLimit = 2%`、`GCOverheadLimitThreshold = 5` 控制。连续 5 次 GC 耗时达 98% 且可用堆低于 2% 即抛错打破假死。OpenJDK 26/27 通过 PR `#27950`（JDK-8212084）在 `G1CollectedHeap::update_gc_overhead_counter()` 为 G1 补齐该熔断（ZGC 不适用），不再出现堆逼近 100% 时背靠背 Full GC 卡死数小时的现象[[15]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/g1/g1CollectedHeap.cpp)。关闭该开关只会掩盖症状，应按堆泄漏定位。
- **3. `Metaspace`**：`metaspace.cpp` 中类元数据分配撞上 `MaxMetaspaceSize` 且 Full GC 类卸载无效时抛出。`MaxMetaspaceSize` 默认 `max_uintx`（无上限），容器内不显式设限会直接吃穿 `memory.max` 触发 Exit 137。常见根因是动态字节码/脚本引擎创建匿名类而 `ClassLoader` 被静态引用或 `ThreadLocal` 钉住，用 `jcmd VM.metaspace show-loaders` 定位。
- **4. `Compressed class space`**：64 位压缩类指针的 `Klass` 独立存放在 `CompressedClassSpaceSize`（默认 1 GiB，范围 1 MiB–4 GiB）连续段，一旦已提交量加 4 MiB 对齐请求超限即抛此错，哪怕 `MaxMetaspaceSize` 仍有余量。排查同上，确认无类卸载泄漏后再评估扩容。
- **5. `Direct buffer memory`**：`java.nio.Bits.reserveMemory()` 受 `-XX:MaxDirectMemorySize`（默认约等于 `-Xmx`）约束；额度不足时触发 `System.gc()` 推动 `Cleaner` 回收，并按 $`1, 2, 4, \dots, 256\text{ ms}`$ 退避重试 9 次（总计 511 ms），仍失败则抛错。典型坑是配了 `-XX:+DisableExplicitGC` 屏蔽兜底回收，或 Netty `ByteBuf` 漏调 `release()`；应改用 `-XX:+ExplicitGCInvokesConcurrent` 并查 `BufferPoolMXBean` 与 Netty 泄漏检测。
- **6. `unable to create native thread`**：`os_linux.cpp` 在 `pthread_create(3)` 返回 `EAGAIN` 时执行 4 次尝试（间隔 `1/2/4 ms` 共退避 7 ms）失败后抛错。常撞穿五道 OS 红线：`ulimit -u`（`RLIMIT_NPROC`）、容器 `pids.max`、`kernel.pid_max`、`vm.max_map_count`（Linux 默认 65,530，每线程 2 VMA 理论顶仅 32,765 条）或原生内存枯竭。查 `jcmd Thread.print`、`pids.current/pids.max` 与 `/proc/<pid>/maps | wc -l`。
- **7. `Requested array size exceeds VM limit`**：`arrayOop.hpp` 将数组最大元素数限为 $`\text{align\_down}(\text{max\_jint} - \text{hdr\_words},\; \text{MinObjAlignment})`$。64 位 8 B 对齐下 `byte[]` 最大长度为 2,147,483,645（16 B 对齐为 2,147,483,644）。多因业务把不可信长度传入数组构造或缓冲区翻倍扩容，需改为流式分块。
- **8. 容器 `OOMKilled`（Exit 137）与 HotSpot 原生 `malloc`/`mmap` 致命退出**：容器 `memory.current` 撞穿 `memory.max` 时内核发出不可捕获的 `SIGKILL`（`128 + 9 = 137`，cgroup v2 默认 `memory.oom.group=1`），零 Java 日志与 `hs_err`，取证依赖 `kubectl describe pod`、`dmesg`、`memory.events`（`oom_kill`）与事发前 `memory.stat`[[27]](https://docs.kernel.org/admin-guide/cgroup-v2.html)。与之相对，若系统 overcommit 严格或 VMA 耗尽致 HotSpot 自身 `os::malloc`/`mmap` 返回失败，`VMError::report` 会按 `OOM_MALLOC_ERROR`/`OOM_MMAP_ERROR` 写出含 `Native memory allocation failed` 的 `hs_err_pid.log`，本质同样属原生或 VMA 配额耗尽[[16]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/utilities/vmError.cpp)。

### 4.2 `hs_err_pid.log` 崩溃日志逐段拆解与归因实战

致命信号或断言失败触发 `VMError::report()`（`vmError.cpp`）[[16]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/utilities/vmError.cpp)。该引擎以容错 `STEP(...)` 状态机分步落盘：全局 `ErrorLogTimeout` 默认 120 s，单步按 4:1 设 30 s 超时，且支持二次崩溃捕获与降级重跑（`REATTEMPT_STEP_IF`）。一线排障遵循五步漏斗即可在 15 分钟内完成「应用/JNI」「JVM/C2」「OS/硬件」三域切分：

- **第一步：读首部信号与 `siginfo`（`signals_posix.cpp`）**[[18]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/os/posix/signals_posix.cpp)。`SIGSEGV (0xb)` 配 `SEGV_MAPERR` 且 `si_addr` 为 `0x0` 或极小偏移（如 `0x18`）指向空指针解引用；落在野指针或魔数（`0xbaadbabe`/`0xdeadbeef`）指向内存踩踏或释放后使用；仅单比特偏离合法对象址且单机多点随机崩毁则高度怀疑 DRAM 位翻转。`SEGV_ACCERR` 指向只读页或保护页。`SIGBUS (0x7)` 配 `BUS_ADRERR` 经典对应运行中被原地覆写截断的 JAR/ZIP `mmap` 文件或 `/tmp` 写满致 `hsperfdata` 映射越界。`SIGILL (0x4)` 配 `ILL_ILLOPC` 常见于低代 CPU 运行高指令集（如 AVX-512）AOT 缓存或函数指针踩坏。若打印 `si_pid` 而非 `si_addr`，则说明信号来自外部进程 `kill` 或安全点看门狗。
- **第二步：辨识 `Problematic frame` 五类前缀（`frame.cpp`）**[[17]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/frame.cpp)：

```text
# Problematic frame 前缀编码（src/hotspot/share/runtime/frame.cpp）
C  [libfoo.so+0x2a154]  func+0x9c      -> 第三方 JNI / 系统 C 库 / libc（优先排查原生库与 ABI）
V  [libjvm.so+0xf0dbd9] BoolNode::Ideal -> HotSpot VM C++ 代码（C2/GC/Runtime 缺陷或内存踩踏）
J  26432 c2 pkg.Cls::mtd (161 bytes)   -> JIT 编译后 Java 方法（% 标 OSR；查 C2 误编或 Unsafe/FFM）
j  pkg.Cls.mtd()V+19                   -> 模板解释器帧（少见；若崩溃多源于外部内存/硬件破坏）
v  ~StubRoutines::arraycopy / ~Blob    -> VM 动态生成桩（Intrinsic 向量化边界、UpcallStub、SafepointBlob）
```

- **第三步：核对 `Current thread`、`Current CompileTask` 与混合栈**。若当前线程为 `C2 CompilerThread` 且紧随 `Current CompileTask: C2:... pkg.Cls::mtd`，可当场锁定 C2 编译器缺陷，立刻以 `-XX:CompileCommand=exclude,pkg/Cls::mtd` 绕过热点方法止血并保留 `replay_pid.log`。若线程处 `_thread_in_native` 且顶帧在非 `libjvm.so` 库，沿 Java 栈即可定位故障 JNI/FFM 调用点；若属 GC 并发工作线程，多指向前序越界踩坏对象头或写屏障缺陷。
- **第四步：读 `Register to memory mapping` 与 `MachCode`**。开启 NMT 后，`os::print_register_info()` 回调 `MemTracker::print_containing_region()`，经 `os::is_readable_range()` 安全向前扫描最多 4 KiB 寻找 `MallocHeader` 魔数，直接标明某寄存器落于「已释放死块」还是「活块末尾 8 B 外」，`detail` 模式甚至附带原分配栈。随后的 `MachCode` 段（最多输出 `ErrorLogPrintCodeLimit = 3` 个编译单元）可交 `hsdis`/`objdump` 反汇编核对 `pc` 处出错指令。
- **第五步：核验尾部环境与风险记录**。扫读 `VM state`（是否 `at safepoint`）、`OutOfMemory and StackOverflow Exception counts`、`Dynamic libraries`（查 `musl`/`gcompat` 混装或未知 Agent）、`Native Memory Tracking` 摘要与 `Memory` 容器限额，形成完整证据链。

![hs_err崩溃日志五类栈帧与三类信号归因矩阵](assets/21-nmt-oom-hs-err-container-limits/fig-08.svg)

---

## 第 5 章 · 典型故障与公开事故：glibc 碎片、cgroup 误判与 C2 崩溃复盘

以下三起公开事故分别对应 glibc Arena 盲区、Linux 6.12 cgroup v2 探测退回宿主机以及 C2 编译器 `hs_err` 溯源；5.4 节用 `calc/21.py` 推演 4 GiB 容器多因素叠加致 Exit 137 及止血对账。

### 5.1 【公开事故】Presto 集群 `zlib` 触发 glibc Arena 碎片致反复 OOM，`jemalloc` 零泄漏验证与 `MALLOC_ARENA_MAX=2` 止血

- **来源与时间**：Presto 开源社区（`prestodb/presto#8993`，2017 年 9 月）[[28]](https://github.com/prestodb/presto/issues/8993)。
- **现象与排查**：4 并发 `insert into A select * from B` 读写 gzip 压缩 RCFile 表时，节点因 JDK `zlib` 原生内存暴涨反复 OOM。团队先修完多处 gzip 流未关闭缺陷（`#8455`/`#8529`/`#8531`/`#8879`）后 OOM 仍未消失。将同集群部分节点切换至 `jemalloc` 并开剖析后，测得活体对象泄漏为 0 且内存平稳无爬升，唯有默认 glibc 节点持续膨胀直至 OOM。
- **根因与处置**：多线程并发申请释放 `zlib` 原生缓冲直接冲击 glibc `ptmalloc2`，按 `8 × 核数` 创建大量 64 MiB Arena，空闲碎片页无法及时归还 OS。压测对比不同 `MALLOC_ARENA_MAX` 与 `jemalloc` 后，设 `MALLOC_ARENA_MAX=2`（或 `4`）彻底根除 OOM，内存节省甚至优于 `jemalloc`（需权衡极高并发原生分配锁争用）。

### 5.2 【公开事故】Bottlerocket 1.39.1 内核 6.12 停用 `CONFIG_CPUSETS_V1` 致 OpenJDK 21 忽略 2 GiB 限额估出 15.47 GiB 堆引发 OOMKilled

- **来源与时间**：AWS Bottlerocket（`bottlerocket-os/bottlerocket#4549`，2025 年 6 月）与 OpenJDK PR `#23811`（JDK-8347811 / JDK-8349988，2025 年 4 月）[[24]](https://github.com/openjdk/jdk/pull/23811)[[29]](https://github.com/bottlerocket-os/bottlerocket/issues/4549)。
- **现象与排查**：EKS 升至 1.33 并将节点从 Bottlerocket 1.35.0 升至 Linux 6.12 内核的 1.39.1 后，配置了 `limits.memory: 2Gi` 的 `amazoncorretto:21.0.6` Pod 在 16 GiB 节点上运行 `java -XshowSettings:vm -version` 竟估出 `Max. Heap Size (Estimated): 15.47G`（正常应为 494.94 MiB），生产负载下反复触发 Exit 137 `OOMKilled`；同镜像在 Amazon Linux 2023 节点完全正常。
- **根因与处置**：Bottlerocket 1.39.x 在 Kernel 6.12 中停用 `CONFIG_CPUSETS_V1` 使 `/proc/cgroups` 不再列出 `cpuset`。未含 PR `#23811` 的 OpenJDK 17/21.0.6 校验失败后静默回退至宿主机物理内存。升级 JDK 至 `21.0.7`（实测立即恢复 494.94 MiB）或升 Bottlerocket 1.40.0 恢复兼容，而 JDK 25–27 已永久迁离 `/proc/cgroups`。

### 5.3 【公开事故】Eclipse Temurin 21.0.5/21.0.6 在 JaCoCo 插桩下触发 C2 `BoolNode::Ideal` 段错误，经 `fastdebug` 断言锁定 `Conv2B` 空指针

- **来源与时间**：Eclipse Adoptium（`adoptium/adoptium-support#1191`，2024 年 11 月–2025 年 11 月）与 OpenJDK PR `#25627`（JDK-8358534 / JDK-8357885）[[25]](https://github.com/openjdk/jdk/pull/25627)[[30]](https://github.com/adoptium/adoptium-support/issues/1191)。
- **现象与排查**：镜像升至 Temurin `21.0.5+11`/`21.0.6+7` 并启用 JaCoCo 插桩后频繁触发 JVM 致命崩溃（Gradle 退出码 134）。`hs_err` 稳定呈现 `SIGSEGV (0xb)`、`Problematic frame: V [libjvm.so+0xf0dbd9] BoolNode::Ideal(PhaseGVN*, bool)+0x19`、`C2 CompilerThread0` 与 `Current CompileTask`（含 Jackson `POJOPropertiesCollector::_addFields`），原生栈为 `BoolNode::Ideal` ← `PhaseIterGVN::transform_old` ← `Conv2BNode::Ideal`。
- **根因与处置**：因另一无 Jackson 的项目（Detekt）在 macOS/Linux 复现出完全一致顶帧，排除应用库嫌疑；换用 `fastdebug` 构建复现后将 `SIGSEGV` 转化为精准断言 `convertnode.cpp:77: Unrecognized comparison for Conv2B: Con`——`Conv2BNode::Ideal` 遇已死常量节点 `Con #top` 时 `cmp` 保持 `nullptr`，Release 版关断言后送入 `BoolNode::Ideal` 崩毁。PR `#25627` 加非 `INT`/`PTR` 提前返回根治，线上可用 `CompileCommand=exclude` 先行止血。

### 5.4 【示意】4 GiB 容器运行在 64 核宿主机上因堆占比与 glibc Arena 叠加触发 Exit 137 的量化推演

> 以下为按机制构造的示意场景，数字为算例，用于演示多因素内存叠加与 `calc/21.py` 精确对账，不对应任何真实公司或线上服务。

设想一个运行 OpenJDK 27（G1 GC）的订单网关微服务，部署在 64 核宿主机 K8s 节点上，Pod 限额 `4Gi`（4,096 MiB）与 `2000m`（`active_processor_count = 2`），承载 `GZIPOutputStream`（`libz`）与 Netty I/O，活跃平台线程 200 条。上线沿用 `-XX:MaxRAMPercentage=70.0 -XX:NativeMemoryTracking=summary`，未限 Metaspace/DirectMemory 与 `MALLOC_ARENA_MAX`。36 小时后 Pod 周期性无日志 `OOMKilled (Exit 137)`，而崩溃前 NMT 总提交量仅 3,717 MiB：

| 内存组成项 | 治理前（MiB） | NMT 可见 | 治理后（MiB） | 差额（MiB） |
|---|---|---|---|---|
| Java Heap（`-Xmx`） | 2,867（70.0%） | 是 | 2,560（62.5%） | -307 |
| Metaspace | 180（无上限） | 是 | 180（`MaxMetaspaceSize=256m`） | 0 |
| CodeCache | 140 | 是 | 140 | 0 |
| DirectByteBuffer | 220（无上限） | 部分 | 220（`MaxDirectMemorySize=256m`） | 0 |
| 线程栈 RSS（200 × 256 KiB） | 50 | 是（懒扫描） | 50 | 0 |
| G1 GC 原生结构 | 260 | 是 | 230 | -30 |
| NMT 可见小计 | 3,717 | 可见 | 3,380 | -337 |
| glibc Arena 碎片盲区 | 768（32 区 × 24 MiB） | 否 | 48（`MALLOC_ARENA_MAX=2`） | -720 |
| Linux Page Cache + Slab | 128 | 否 | 128 | 0 |
| cgroup `memory.current` 总计 | 4,613（超 +517） | — | 3,556（留余 +540） | -1,057 |

经 `jcmd System.map` 与 `System.native_heap_info` 锁定 32 块未标注 64 MiB glibc 映射滞留 768 MiB。实施四步止血：（1）注入环境变量 `MALLOC_ARENA_MAX=2` 净省 720 MiB；（2）开 `-XX:TrimNativeHeapInterval=60000` 定时归还空闲页；（3）将 `MaxRAMPercentage` 调至 62.5 并补齐 `-XX:MaxMetaspaceSize=256m -XX:MaxDirectMemorySize=256m`；（4）加 `-XX:+ExitOnOutOfMemoryError` 与压缩堆转储。治理后 `memory.current` 稳于 3,556 MiB（86.8%），净降 1,057 MiB，留出 540 MiB 余量。

![4GiB容器在64核宿主机触发OOMKilled推演与止血对比](assets/21-nmt-oom-hs-err-container-limits/fig-09.svg)

---

## 第 6 章 · Runbook：NMT、容器配额、OOM 护栏与崩溃留痕 12 项核验清单

- [ ] **核验容器 cgroup 视角与宿主机隔离**：在目标 Pod 执行 `java -XshowSettings:system -Xlog:os+container=info -version`，确认 `Provider: cgroupv2`（或目标 v1）、`Memory Limit` 匹配 `limits.memory`、`Effective CPU Count` 等于 $`\lceil \text{limits.cpu} \rceil`$；若回退宿主机内存，立查 Linux 6.12 补丁（PR `#23811`）或 SELinux 拦截。
- [ ] **按规格分级设 `MaxRAMPercentage` 与非堆硬顶**：2/4/8/16 GiB Pod 依次建议 50.0% / 62.5% / 68.8% / 71.9%，同步显式设置 `-XX:MaxMetaspaceSize`（256m–512m）与 `-XX:MaxDirectMemorySize`（256m–1024m），封堵默认 `MaxMetaspaceSize=max_uintx` 风险。
- [ ] **收敛多核宿主机 glibc Arena 盲区**：注入 OS 环境变量 `MALLOC_ARENA_MAX=2`（常规服务）或 `4`（高并发 JNI/压缩），上线后以 `jcmd <pid> System.native_heap_info` 验证活跃 Arena 数未超限，切勿误配为 `-D` 属性。
- [ ] **评估开启周期性原生堆修剪**：对存在 C2 编译或 `libz` 突发分配的 glibc 服务配置 `-XX:TrimNativeHeapInterval=60000 -Xlog:trimnative=info`，观察 24 小时确认单次修剪低于 5 ms 且无尾延迟抬升；应急可用 `jcmd <pid> System.trim_native_heap` 实测回收量。
- [ ] **常驻 `NMT=summary` 并建增量巡检**：默认启用 `-XX:NativeMemoryTracking=summary`（50 万活块物理增量 11.44 MiB、CPU 损耗 1%–2%）；预热 30 分钟后设 `jcmd VM.native_memory baseline`，每 6–24 小时跑 `summary.diff scale=MB`，单分类连涨 3 周期且超 50 MiB 即切单实例 `detail`。
- [ ] **用 `System.map` 与 `memory.stat` 拆解 RSS 差额**：当 `memory.current` 高于 NMT 总 `committed` 超 20% 或 300 MiB 时，先后读 `/sys/fs/cgroup/memory.stat`（`anon` vs `file`）与 `jcmd <pid> System.map`，汇总无标签 64 MiB 匿名段区分碎片、JNI 与页缓存。
- [ ] **灰度环境配 `MallocLimit` 抢先留证**：追查难复现的 HotSpot 原生泄漏时，单实例加 `-XX:+UnlockDiagnosticVMOptions -XX:NativeMemoryTracking=detail -XX:MallocLimit=<tag>:<size>:fatal`，在撞穿 `memory.max` 遭遇无日志 Exit 137 前打出带原生栈的 `hs_err`。
- [ ] **守住 `GC overhead limit` 与压缩堆转储**：禁止关闭 `-XX:+UseGCOverheadLimit`（JDK 27 下 G1 与 Parallel 均赖以防假死）；统一配 `-XX:+HeapDumpOnOutOfMemoryError -XX:HeapDumpGzipLevel=1 -XX:HeapDumpPath=/var/log/jvm/heap_%p.hprof` 与 `-XX:+ExitOnOutOfMemoryError`，且挂载卷容量至少为 `-Xmx` 的 50%。
- [ ] **消除 `-XX:+DisableExplicitGC` 与直接内存冲突**：全局检索启动参数，将 `-XX:+DisableExplicitGC` 替换为 `-XX:+ExplicitGCInvokesConcurrent`，确保 `Bits.reserveMemory()` 在 511 ms 重试窗内可推动并发回收 `DirectByteBuffer`。
- [ ] **巡检 `pids.max` 与 `vm.max_map_count` 护栏**：告警红线设为 `/sys/fs/cgroup/pids.current / pids.max > 70%` 及 `/proc/<pid>/maps` 行数占比 `vm.max_map_count`（默认 65,530）超过 60%；高并发 I/O 任务优先迁至虚拟线程以压低平台线程栈 RSS 与 VMA。
- [ ] **锁定 `hs_err` 持久路径与 core 策略**：配置 `-XX:ErrorFile=/var/log/jvm/hs_err_pid%p.log`（无持久卷加 `-XX:+ErrorFileToStderr`）；若不收集大体积 core dump，显式加 `-XX:-CreateCoredumpOnCrash` 防止写盘拖慢容器重启。
- [ ] **固化 `hs_err` 五步应急止血 SOP**：依序查 `siginfo`、`Problematic frame`（`C`/`V`/`J`/`j`/`v`）、`Current thread` + `Current CompileTask`、`Register to memory mapping`（NMT 4 KiB 反向块头）与 `Dynamic libraries`；命中 C2 固定方法立加 `-XX:CompileCommand=exclude,<cls>::<mtd>` 止血并留 `replay_pid.log` 排期升级 JDK。

---

## 延伸阅读

- [JVM-18｜堆外内存、I/O 与跨语言边界｜DirectByteBuffer、Cleaner 回收、NIO Selector/epoll 与堆外泄漏治理](./18-direct-memory-nio-epoll-io.md)：展开 `Bits.reserveMemory`、`Cleaner` 与 Netty 堆外内存回收。
- [JVM-19｜堆外内存、I/O 与跨语言边界｜JNI 临界区陷阱与 Foreign Function & Memory API（FFM）](./19-jni-ffm-memory-segment-linker.md)：剖析 JNI 与 FFM 如何绕过 NMT 及引发 `C`/`v` 帧崩溃。
- [JVM-20｜观测、剖析与生产排障｜JFR 零开销事件引擎、协作式采样与 CPU-Time Profiling](./20-jfr-cooperative-cpu-sampling.md)：结合 JFR 常驻事件与 `mtTracing` 原生内存预算。
- [JVM-22｜观测、剖析与生产排障｜Serviceability、jcmd 诊断矩阵、JVMTI 与 async-profiler 火焰图实战](./22-async-profiler-jcmd-serviceability.md)：系统展开 Attach API、`jcmd` 全量诊断矩阵与 `async-profiler` 火焰图。
- [SRE-Runtime](https://zyaochen.github.io/sre-runtime/) 与 [SRE-System](https://zyaochen.github.io/sre-system/)：从多语言运行时治理与 Linux 虚存/cgroup 内核视角补充跨语言排障体系。
- [Go 源码长卷](https://zyaochen.github.io/go-source-scroll/) 与 [Python 源码长卷](https://zyaochen.github.io/python-source-scroll/)：对照 Go `GOMEMLIMIT` 与 CPython `mimalloc` 的容器内存治理路线。

---

## 参考文献

[1] OpenJDK 27. memTracker.cpp (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/nmt/memTracker.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/nmt/memTracker.cpp)

[2] OpenJDK 27. mallocHeader.hpp (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/nmt/mallocHeader.hpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/nmt/mallocHeader.hpp)

[3] OpenJDK 27. mallocTracker.cpp (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/nmt/mallocTracker.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/nmt/mallocTracker.cpp)

[4] OpenJDK 27. mallocSiteTable.hpp (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/nmt/mallocSiteTable.hpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/nmt/mallocSiteTable.hpp)

[5] OpenJDK 27. nmtPreInit.hpp (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/nmt/nmtPreInit.hpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/nmt/nmtPreInit.hpp)

[6] OpenJDK 27. virtualMemoryTracker.cpp (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/nmt/virtualMemoryTracker.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/nmt/virtualMemoryTracker.cpp)

[7] OpenJDK 27. vmatree.hpp (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/nmt/vmatree.hpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/nmt/vmatree.hpp)

[8] OpenJDK 27. memMapPrinter.cpp (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/nmt/memMapPrinter.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/nmt/memMapPrinter.cpp)

[9] OpenJDK 27. trimNativeHeap.cpp (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/trimNativeHeap.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/trimNativeHeap.cpp)

[10] OpenJDK 27. osContainer_linux.cpp (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/os/linux/osContainer_linux.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/os/linux/osContainer_linux.cpp)

[11] OpenJDK 27. cgroupV2Subsystem_linux.cpp (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/os/linux/cgroupV2Subsystem_linux.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/os/linux/cgroupV2Subsystem_linux.cpp)

[12] OpenJDK 27. cgroupUtil_linux.cpp (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/os/linux/cgroupUtil_linux.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/os/linux/cgroupUtil_linux.cpp)

[13] OpenJDK 27. gcArguments.cpp (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/shared/gcArguments.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/shared/gcArguments.cpp)

[14] OpenJDK 27. universe.cpp (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/memory/universe.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/memory/universe.cpp)

[15] OpenJDK 27. g1CollectedHeap.cpp (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/g1/g1CollectedHeap.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/g1/g1CollectedHeap.cpp)

[16] OpenJDK 27. vmError.cpp (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/utilities/vmError.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/utilities/vmError.cpp)

[17] OpenJDK 27. frame.cpp (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/frame.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/frame.cpp)

[18] OpenJDK 27. signals_posix.cpp (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/os/posix/signals_posix.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/os/posix/signals_posix.cpp)

[19] OpenJDK. PR #7666 (JDK-8281181): Do not use CPU Shares to compute active processor count (2022) [https://github.com/openjdk/jdk/pull/7666](https://github.com/openjdk/jdk/pull/7666)

[20] Thomas Stuefe. OpenJDK PR #14781 (JDK-8293114): JVM should trim the native heap (2023) [https://github.com/openjdk/jdk/pull/14781](https://github.com/openjdk/jdk/pull/14781)

[21] Thomas Stuefe. OpenJDK PR #16301 (JDK-8318636): Add jcmd to print annotated process memory map (2023) [https://github.com/openjdk/jdk/pull/16301](https://github.com/openjdk/jdk/pull/16301)

[22] Severin Gehwolf. OpenJDK PR #17198 (JDK-8322420): cgroup v2 limits in parent nested control groups are not detected (2024) [https://github.com/openjdk/jdk/pull/17198](https://github.com/openjdk/jdk/pull/17198)

[23] Afshin Zafari. OpenJDK PR #20425 (JDK-8337217): Port VirtualMemoryTracker to use VMATree (2025) [https://github.com/openjdk/jdk/pull/20425](https://github.com/openjdk/jdk/pull/20425)

[24] Thomas Fitzsimmons, Severin Gehwolf. OpenJDK PR #23811 (JDK-8347811 / JDK-8349988): Container detection for cgroups v2 without /proc/cgroups (2025) [https://github.com/openjdk/jdk/pull/23811](https://github.com/openjdk/jdk/pull/23811)

[25] Cesar Soares Lucas. OpenJDK PR #25627 (JDK-8358534 / JDK-8357885): Bailout in Conv2B::Ideal when type of cmp input is not supported (2025) [https://github.com/openjdk/jdk/pull/25627](https://github.com/openjdk/jdk/pull/25627)

[26] Thomas Schatzl. OpenJDK PR #27950 (JDK-8212084): G1: Implement UseGCOverheadLimit (2025) [https://github.com/openjdk/jdk/pull/27950](https://github.com/openjdk/jdk/pull/27950)

[27] The Linux Kernel Documentation. Control Group v2 Administration Guide (2026) [https://docs.kernel.org/admin-guide/cgroup-v2.html](https://docs.kernel.org/admin-guide/cgroup-v2.html)

[28] Presto (`prestodb/presto`). Issue #8993: Consider lowering MALLOC_ARENA_MAX to prevent native memory OOM (2017) [https://github.com/prestodb/presto/issues/8993](https://github.com/prestodb/presto/issues/8993)

[29] AWS Bottlerocket (`bottlerocket-os/bottlerocket`). Issue #4549: Java JVM does not respect Kubernetes pod memory limits on Bottlerocket 1.39.x (2025) [https://github.com/bottlerocket-os/bottlerocket/issues/4549](https://github.com/bottlerocket-os/bottlerocket/issues/4549)

[30] Eclipse Adoptium (`adoptium/adoptium-support`). Issue #1191: SIGSEGV during C2 CompileTask in BoolNode::Ideal (2024) [https://github.com/adoptium/adoptium-support/issues/1191](https://github.com/adoptium/adoptium-support/issues/1191)

---

上一篇：[JVM-20｜观测、剖析与生产排障｜JFR 零开销事件引擎、协作式采样与 CPU-Time Profiling](./20-jfr-cooperative-cpu-sampling.md) · [目录](./README.md) · 下一篇：[JVM-22｜观测、剖析与生产排障｜Serviceability、jcmd 诊断矩阵、JVMTI 与 async-profiler 火焰图实战](./22-async-profiler-jcmd-serviceability.md)
