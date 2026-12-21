# JVM-00｜索引｜Java 源码长卷：地图、篇目与阅读路径

> **一句话**：从 `oop-klass` 与 8 字节紧凑对象头、Metaspace、AOT Cache 一路讲到模板解释器、C1/C2 分层编译与逆优化、JMM、`LockStack`/ObjectMonitor、AQS/ForkJoinPool、无 Pinning 虚拟线程、Safepoint/Handshake、G1/分代 ZGC/Shenandoah、DirectByteBuffer/FFM 与 JFR/NMT/async-profiler，把 HotSpot JVM 的 22 个核心机制域对齐到 OpenJDK 27 一手源码与真实公开事故。
>
> 🎯 **这本书解决什么问题**：写过 Java 或维护过 JVM 生产服务、在线上踩过 `-Xmx32G` 压缩指针失效 / Metaspace 泄漏 / CodeCache 打满停编 / 逆优化风暴 / 伪共享 / 锁膨胀 / 虚拟线程 Pinning 死锁 / TTSP 长尾停顿 / G1 巨型对象 Full GC / ZGC Allocation Stall / 堆外 OOM 或容器 Exit 137 的工程师；想知道一行 Java 代码背后在 `src/hotspot/share/` 与 `src/java.base/` 里对应哪段 C++ 或 Java 代码、是哪个 JEP 改的、为什么改。
>
> 使用方式：先看本篇主旨与三种阅读路线，按需直达 6 大阶段 22 篇目，或从文末「按具体问题速查表」定位正在排查的线上问题。文中公开资料核对于 2026 年 12 月。

## 主旨与边界

HotSpot JVM 走过近三十年，之所以仍能在云原生微服务、大数据引擎与低延迟交易系统里扛住主力负载，靠的不是一成不变的老架构，而是它每隔几个 LTS/Feature 版本就把底层基建彻底换血一次：用 Elastic Metaspace 替换 PermGen、用 LockStack 与 ObjectMonitorTable 淘汰偏向锁、用 Continuation 与 JEP 491 让虚拟线程脱离载体钉死、用 JEP 534 将对象头压到 8 字节、用 Project Leyden AOT Cache 削平冷启动、用 JEP 522 双卡表提速 G1 并让分代 ZGC 与分代 Shenandoah 全面成熟。全书按「机制 → 源码 → 演进」三步串起一条完整源码长卷：

- **机制**：每个抽象在 JVM 规范、HotSpot 运行时与核心类库的精确语义、不变量和失效边界，配最小反例与可复算的字节/时延/吞吐算例。
- **源码**：直接锚定 **OpenJDK 27** 一手源码（仓库 `openjdk/jdk27u`，tag `jdk-27.0.1.1-ga`，commit `03d8fb0da1`，2026-10-27 发布）的 `src/hotspot/share/{oops,classfile,cds,interpreter,compiler,c1,opto,code,runtime,gc,memory,nmt,jfr,prims,services}/`、`src/hotspot/{os/linux,cpu/x86,cpu/aarch64}/` 与 `src/java.base/share/classes/` 真实文件路径、结构体字段和默认 Flag。
- **演进**：从 JDK 8 → 11 → 17 → 21 → 25 → 27 的 JEP 替换史，结合 66 起公开工程事故与 OpenJDK PR/Issue/CVE 复盘标出真实边界。

全书建立在三份公开 JVM 源码导读的主线之上，重写并补齐 JDK 17–27 的一手演进：

- 周志明《深入理解 Java 虚拟机》（经典内存模型、类加载、编译与 GC 教学脉络）
- Aleksey Shipilëv《JVM Anatomy Quarks》（一线 HotSpot 工程师的对象头、屏障、安全点与锁微基准实证）
- OpenJDK JEP 索引与 HotSpot 源码注释（<https://openjdk.org/jeps/0>）

全书规模：22 篇正文 + 1 篇总览索引、199 张手绘 SVG（每篇 9 张 + 本篇总览 1 张）、66 起公开事故、22 份纯标准库可复算 Python 算例脚本、651 条一手引用。全书已按篇完成独立事实核查与 75 项源码回填。

与兄弟书的分工（按需跳转，不重复展开）：

- [Go 源码长卷](https://zyaochen.github.io/go-source-scroll/)：Go 1.26.1 GMP 调度器、Green Tea GC 与运行时源码长卷。
- [Rust 源码长卷](https://zyaochen.github.io/rust-source-scroll/)：Rust 1.91.1 所有权、借用检查、async/Pin 与并发内存序源码长卷。
- [Python 源码长卷](https://zyaochen.github.io/python-source-scroll/)：CPython 3.15.3 对象模型、PEP 659/703 无 GIL 与 mimalloc 源码长卷。
- [Erlang 源码长卷](https://zyaochen.github.io/erlang-source-scroll/)：BEAM/ERTS 与 OTP 29.2 软实时 Actor 虚拟机源码长卷。
- [SRE-Runtime](https://zyaochen.github.io/sre-runtime/)：多语言线上进程运行时治理。
- [SRE-System](https://zyaochen.github.io/sre-system/)：OS 内核、CPU 缓存、虚拟内存与网络层性能排障。

## 阅读路线（三种入口）

1. **想搞清对象占多大、代码怎么从字节码跑到 C2 原生汇编、为什么会预热慢或停编**：按顺序读 [JVM-01](./01-oop-klass-compact-headers.md) → [JVM-02](./02-classfile-classloader-metaspace.md) → [JVM-04](./04-aot-cache-cds-leyden.md) → [JVM-05](./05-template-interpreter-bytecode-dispatch.md) → [JVM-06](./06-tiered-compilation-c1-profiling.md) → [JVM-07](./07-c2-sea-of-nodes-escape-analysis.md) → [JVM-08](./08-deoptimization-osr-intrinsics.md)。
2. **排查并发竞争、ARM64 弱内存序踩坑、锁膨胀与虚拟线程迁移**：读 [JVM-03](./03-string-compact-arrays-collections.md) → [JVM-09](./09-jmm-happens-before-volatile-varhandle.md) → [JVM-10](./10-synchronized-lockstack-objectmonitor.md) → [JVM-11](./11-aqs-reentrantlock-forkjoinpool.md) → [JVM-12](./12-virtual-threads-continuations-pinning.md)。
3. **治理 GC 停顿、选型 G1/ZGC/Shenandoah、排堆外 OOM 与线上火焰图诊断**：读 [JVM-13](./13-tlab-allocation-safepoint-handshake.md) → [JVM-14](./14-gc-fundamentals-cards-remembered-sets.md) → [JVM-15](./15-g1-gc-regions-rset-mixed-evacuation.md) → [JVM-16](./16-generational-zgc-colored-pointers.md) → [JVM-17](./17-shenandoah-parallel-gc-selection.md) → [JVM-18](./18-direct-memory-nio-epoll-io.md) → [JVM-19](./19-jni-ffm-memory-segment-linker.md) → [JVM-20](./20-jfr-cooperative-cpu-sampling.md) → [JVM-21](./21-nmt-oom-hs-err-container-limits.md) → [JVM-22](./22-async-profiler-jcmd-serviceability.md)。

## 6 大阶段 22 篇目

| 阶段 | 篇目 |
|---|---|
| 对象、类与字节码容器 | [JVM-01 oop-klass 二分模型、64 位对象头与 Compact Object Headers（Lilliput）](./01-oop-klass-compact-headers.md)；[JVM-02 Class 文件格式、双亲委派类加载、Metaspace 与类卸载](./02-classfile-classloader-metaspace.md)；[JVM-03 String 压缩编码、StringTable 驻留与 HashMap/ConcurrentHashMap 内核](./03-string-compact-arrays-collections.md)；[JVM-04 CDS 归档、AOT Cache 与 Project Leyden 启动预热加速](./04-aot-cache-cds-leyden.md) |
| 解释执行与分层 JIT | [JVM-05 模板解释器、栈帧布局、方法调用分派与 invokedynamic](./05-template-interpreter-bytecode-dispatch.md)；[JVM-06 分层编译五级状态机、MethodData 剖析与 CodeCache 治理](./06-tiered-compilation-c1-profiling.md)；[JVM-07 C2 Sea-of-Nodes IR、内联决策、逃逸分析与标量替换](./07-c2-sea-of-nodes-escape-analysis.md)；[JVM-08 逆优化（Uncommon Trap）、栈上替换 OSR 与 Intrinsic 向量化](./08-deoptimization-osr-intrinsics.md) |
| 内存模型、锁与虚拟线程 | [JVM-09 Java 内存模型 JMM、volatile 屏障、VarHandle 与伪共享](./09-jmm-happens-before-volatile-varhandle.md)；[JVM-10 synchronized 演进：从偏向锁退役到 LockStack 轻量锁与 ObjectMonitor](./10-synchronized-lockstack-objectmonitor.md)；[JVM-11 AQS 队列同步器、Condition、StampedLock 与 ForkJoinPool 工作窃取](./11-aqs-reentrantlock-forkjoinpool.md)；[JVM-12 Virtual Threads、Continuation 冻结/解冻与 synchronized 无 Pinning 演进](./12-virtual-threads-continuations-pinning.md) |
| 内存布局、Safepoint 与垃圾回收 | [JVM-13 TLAB 指针碰撞、TTSP 停顿根因与线程局部 Handshake](./13-tlab-allocation-safepoint-handshake.md)；[JVM-14 GC 基础机制：三色标记、写屏障、卡表与引用类型（Reference）](./14-gc-fundamentals-cards-remembered-sets.md)；[JVM-15 G1 GC 内核：Region、RSet、并发标记、巨型对象与 Mixed GC 调优](./15-g1-gc-regions-rset-mixed-evacuation.md)；[JVM-16 分代 ZGC：染色指针、读/写屏障自愈与亚毫秒停顿边界](./16-generational-zgc-colored-pointers.md)；[JVM-17 Shenandoah 并发整理、Parallel GC 吞吐极限与生产 GC 选型矩阵](./17-shenandoah-parallel-gc-selection.md) |
| 堆外内存、I/O 与跨语言边界 | [JVM-18 DirectByteBuffer、Cleaner 回收、NIO Selector/epoll 与堆外泄漏治理](./18-direct-memory-nio-epoll-io.md)；[JVM-19 JNI 临界区陷阱与 Foreign Function & Memory API（FFM）](./19-jni-ffm-memory-segment-linker.md) |
| 观测、剖析与生产排障 | [JVM-20 JFR 零开销事件引擎、协作式采样与 CPU-Time Profiling](./20-jfr-cooperative-cpu-sampling.md)；[JVM-21 NMT 原生内存追踪、容器 cgroup 适配、八类 OOM 与 hs_err 崩溃分析](./21-nmt-oom-hs-err-container-limits.md)；[JVM-22 Serviceability、jcmd 诊断矩阵、JVMTI 与 async-profiler 火焰图实战](./22-async-profiler-jcmd-serviceability.md) |

## 4 个核心维度（全书统一用词）

- **结构**：对象、元数据与运行时在 C++ 层怎么排布——8 字节紧凑对象头与 `markWord` 位域、Metachunk 伙伴块、`MethodData` 槽、`LockStack` 与 `ObjectMonitorTable`、`StackChunk`、G1 Region/RSet、ZGC 低 16 位染色指针与 NMT 红黑树。
- **时序**：一次类初始化、一次 C1→C2 升级与逆优化、一次锁膨胀与异步通缩、一次虚拟线程 `freeze`/`thaw`、一次 Handshake 或并发 GC 周期的状态迁移。
- **成本**：开销从哪儿来——CompressedOops 32 GiB 拐点、内联/标量替换失效、缓存行伪共享、写/读屏障吞吐代价、跨 JNI/FFM 边界损耗，全部配可复算算例。
- **演进**：哪个 JDK 版本与 JEP 改的、为什么改、新方案引入了什么新边界，配演进图与公开事故复盘。

![HotSpot JVM 六代跃迁：从 PermGen 与偏向锁走到 Lilliput 与 Leyden](assets/00-index/fig-01.svg)

## 按具体问题速查（线上踩坑时该翻哪一篇）

| 你遇到的问题 | 直达篇目 |
|---|---|
| `-Xmx32G` 反而比 `31G` 更早 OOM、JDK 27 紧凑对象头省多少内存、Metaspace 泄漏或 `ConcurrentHashMap.computeIfAbsent` 报错？ | [JVM-01](./01-oop-klass-compact-headers.md)、[JVM-02](./02-classfile-classloader-metaspace.md)、[JVM-03](./03-string-compact-arrays-collections.md) |
| 微服务冷启动慢想上 AOT Cache、CodeCache 打满导致 JIT 停编、大方法不内联/标量替换失效或频繁逆优化？ | [JVM-04](./04-aot-cache-cds-leyden.md)、[JVM-05](./05-template-interpreter-bytecode-dispatch.md)、[JVM-06](./06-tiered-compilation-c1-profiling.md)、[JVM-07](./07-c2-sea-of-nodes-escape-analysis.md)、[JVM-08](./08-deoptimization-osr-intrinsics.md) |
| 从 x86 迁 ARM64 冒出并发乱序、热写字段伪共享、JDK 27 `synchronized` 锁膨胀与通缩、`commonPool` 卡死或虚拟线程 Pinning 死锁？ | [JVM-09](./09-jmm-happens-before-volatile-varhandle.md)、[JVM-10](./10-synchronized-lockstack-objectmonitor.md)、[JVM-11](./11-aqs-reentrantlock-forkjoinpool.md)、[JVM-12](./12-virtual-threads-continuations-pinning.md) |
| TTSP 长尾停顿、`/tmp/hsperfdata` mmap 卡顿、`SoftReference`/`Finalizer` 堆积、G1 巨型对象 Full GC、ZGC Allocation Stall 或五大 GC 怎么选？ | [JVM-13](./13-tlab-allocation-safepoint-handshake.md)、[JVM-14](./14-gc-fundamentals-cards-remembered-sets.md)、[JVM-15](./15-g1-gc-regions-rset-mixed-evacuation.md)、[JVM-16](./16-generational-zgc-colored-pointers.md)、[JVM-17](./17-shenandoah-parallel-gc-selection.md) |
| `-XX:+DisableExplicitGC` 触发堆外 OOM、`epoll` 100% CPU、JNI `GCLocker` 假 OOM 或迁移 FFM API 与 `--enable-native-access`？ | [JVM-18](./18-direct-memory-nio-epoll-io.md)、[JVM-19](./19-jni-ffm-memory-segment-linker.md) |
| 生产开启 JFR CPU-Time 采样、RSS 远超 `Heap + NMT`（glibc Arena 碎片）、容器 cgroup 误判 Exit 137、读懂 `hs_err` 或用 `jcmd`/async-profiler 抓火焰图？ | [JVM-20](./20-jfr-cooperative-cpu-sampling.md)、[JVM-21](./21-nmt-oom-hs-err-container-limits.md)、[JVM-22](./22-async-profiler-jcmd-serviceability.md) |

## 单位与口径

- 时间：`ns` / `µs` / `ms` / `s`，单表与算例口径统一。
- 容量：`B` / `KiB` / `MiB` / `GiB`，二进制单位用大写 `i`（默认 64 位 LP64 与 OpenJDK 27 默认开启 `UseCompactObjectHeaders=true` 口径；对比传统 12/16 B 对象头或外部复盘原单位如 GB/MB 时显式注明）。
- 默认源码基线为 OpenJDK 27（`jdk-27.0.1.1-ga`，commit `03d8fb0da1`，2026-10-27 发布）；讨论历史版本（如 JDK 8/11/17/21/25）与尚未合入或实验性特性时均标注精确版本号与 JEP / PR 编号。

## 致谢与延伸阅读

- 周志明《深入理解 Java 虚拟机》、Aleksey Shipilëv《JVM Anatomy Quarks》以及 OpenJDK 官方 JEP 与 HotSpot 源码注释构成了本书的架构地图；
- OpenJDK HotSpot 核心团队、Netty、Elastic、Trino、Apache Lucene、Kafka、Spring Boot、Quarkus、Caffeine、Datadog 与 async-profiler 社区的公开源码、JEP 与事故复盘提供了大量一手工程证据。

相关兄弟书：

- [Go 源码长卷](https://zyaochen.github.io/go-source-scroll/)：Go 1.26.1 运行时、GMP 调度器、Green Tea GC 与工具链源码长卷。
- [Rust 源码长卷](https://zyaochen.github.io/rust-source-scroll/)：Rust 1.91.1 所有权、借用检查、async/Pin 与编译器源码长卷。
- [Python 源码长卷](https://zyaochen.github.io/python-source-scroll/)：CPython 3.15.3 对象模型、PEP 659/703 无 GIL 与 mimalloc 源码长卷。
- [Erlang 源码长卷](https://zyaochen.github.io/erlang-source-scroll/)：BEAM/ERTS 与 OTP 29.2 软实时 Actor 虚拟机源码长卷。
- [SRE-Runtime](https://zyaochen.github.io/sre-runtime/)：多语言线上运行时治理与排障清单。
- [SRE-System](https://zyaochen.github.io/sre-system/)：操作系统、CPU 缓存、虚拟内存与网络层性能排障。

---

上一篇：无（本篇为总览） · [目录](./README.md) · 下一篇：[JVM-01｜对象、类与字节码容器｜oop-klass 二分模型、64 位对象头与 Compact Object Headers（Lilliput）](./01-oop-klass-compact-headers.md)
