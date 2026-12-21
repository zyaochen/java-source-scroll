# JVM-09｜内存模型、锁与虚拟线程｜Java 内存模型 JMM、volatile 屏障、VarHandle 与伪共享

> **一句话**：Java 内存模型（JMM）用「同步顺序全序 + happens-before 偏序 + `final` 冻结屏障」在编译器重排、CPU Store Buffer 与多核缓存一致性之间划出可验证的并发边界；在 OpenJDK 27（`jdk-27.0.1.1-ga`）基线下，HotSpot C2 将 `VarHandle` 四级访问模式映射为 x86-64 TSO 的空编码或 `lock addl -64(%rsp), $0` 与 AArch64 的 `ldar`/`stlr`/`dmb ish`，而 8 B 紧凑对象头与 128 B `@Contended` 填充则把高并发热写的瓶颈收口到 64 B 缓存行物理隔离之上。
>
> 🎯 **这篇文档解决什么问题**：基于 OpenJDK 27（`jdk-27.0.1.1-ga`）源码拆解 JMM 从语言规范到汇编指令与缓存行布局的完整链路，回答五个工程问题：happens-before 偏序、`final` 冻结与 `VarHandle` 四级访问模式在 C2 IR 中如何编码；同一段并发代码为何在 x86-64 长期无症状、迁到 AArch64 却暴露乱序，以及 `lock addl -64(%rsp), $0` 为何比 `mfence` 快 2.86 倍并省 3 B；MESI 伪共享如何在 16 核上把聚合吞吐压低两个数量级，以及 8 B 紧凑头下 `@Contended` 与 Disruptor 56 B 填充的精确字节分布；JEP 471/498 推进 `sun.misc.Unsafe` 退场后如何按四问树选型；以及三起公开事故与 12 条 Runbook 给出的线上治理底线。
>
> 使用方式：全文按结构、时序、成本、演进四维展开，所有源码路径、默认 JVM 参数与算例均核对 OpenJDK 27（`jdk-27.0.1.1-ga`）源码并配纯标准库复算脚本；文中公开资料核对于 2026 年 12 月。

## 导读 · 先给结论

- **结论 1（JMM 基于偏序契约，同步全序可无观测建边）**：JLS SE 25 §17 以「同步顺序全序 → synchronizes-with 边 → happens-before 偏序」定义并发合法性[[17]](https://docs.oracle.com/javase/specs/jls/se25/html/jls-17.html)。OpenJDK 27 将 `VarHandle` 四种模式依次映射为 `MO_UNORDERED`、`MO_RELAXED`（前后包 `MemBarCPUOrder`）、`MO_ACQUIRE`/`MO_RELEASE` 与 `MO_SEQ_CST`。即便一次 `volatile` 读结果未使用，只要其在同步全序上晚于另一线程的 `volatile` 写，仍会建立 `SW` 边——OpenJDK `JDK-8394913` 在 AArch64 上正是因死读或常量折叠误删 `MemBarAcquire` 而打破该契约。
- **结论 2（x86 TSO 免费兜底三类屏障，迁 ARM64 立即显影）**：x86-64 硬件保 LoadLoad、StoreStore 与 LoadStore 顺序，因此 `x86.ad` 将 `MemBarAcquire`、`MemBarRelease` 与 `MemBarStoreStore` 降为 0 字节空编码（`ins_cost 0`），仅 `StoreLoad` 发射 6 B 的 `lock addl -64(%rsp), $0`（约 7.0 ns，比 `mfence` 的 20.0 ns 快 2.86 倍，较 `disp32` 省 3 B）。AArch64 为弱序，配对访问发射 `ldar`/`stlr`（约 2.5 ns），独立全屏障发射 `dmb ish`（约 11.5 ns）。
- **结论 3（伪共享同伤热写与只读 `final` 字段，16 核可拉出 164.56 倍剪刀差）**：MESI 模型下，本核局部原子增约 7.0 ns，同 Socket RFO 跳至 45.0 ns，跨 Socket NUMA 达 110.0 ns；16 核争抢同一 64 B 行时，聚合吞吐由隔离态 2,285.71 M ops/s 跌至 13.89 M ops/s（差 164.56 倍）。实证同样如此：Shenandoah 分配路径补齐填充后，DaCapo `h2`（31 GiB）吞吐由 2,051 升至 3,950 req/s（+92.59%），P99 降 47.79%；Netty 只读 `final` 引用因与热写同行在 `perfasm` 中占 35.75% 采样。
- **结论 4（COH 8 B 头改写填充偏移，业务类 `@Contended` 默认静默失效）**：OpenJDK 27 默认开启 `UseCompactObjectHeaders=true`（8 B 头）与 `ContendedPaddingWidth=128`，使 `Striped64$Cell` 精确占 272 B（`value` 偏移 136 B，无对齐缝隙），64 核满编 `LongAdder` 占 17,704 B（17.29 KiB）。因 `RestrictContended=true`，业务类漏配 `-XX:-RestrictContended` 会被 `ClassFileParser` 静默忽略，工程库多采用 Disruptor 4.x 式 56 B + 56 B 继承链填充（COH 下总计 128 B）。
- **结论 5（`sun.misc.Unsafe` 内存方法进入移除倒计时，按域与因果序收敛）**：JEP 471（JDK 23）终结废弃 `sun.misc.Unsafe` 87 个方法中的 79 个内存访问方法，JEP 498（JDK 24）将 `--sun-misc-unsafe-memory-access` 默认值切为 `warn`。堆内并发转向 `VarHandle` 四模式，堆外零拷贝转向 FFM `MemorySegment` + `VarHandle` 视图。

全文沿结构、时序、成本与演进四维展开，覆盖 JMM 偏序与 C2 IR、x86/ARM64 屏障映射、MESI 伪共享与 COH 布局、`Unsafe` 退场选型、三起公开事故与 12 条 Runbook。

![Java 内存模型四代演进：从粗放锁到精细访问模式](assets/09-jmm-happens-before-volatile-varhandle/fig-01.svg)

| 章节 | 回答的线上问题 | 核心机制 | 首选工具 |
|---|---|---|---|
| 第 1 章 | 为何双线程无锁读出 `(0,0)`，`final` 与 `VarHandle` 四模式如何在 C2 落地 | 同步全序、`happens-before`、`MemBarStoreStore`、`C2AccessFence`、`MemBarCPUOrder` | `jcstress` / `-XX:+PrintOptoAssembly` |
| 第 2 章 | 同一并发库为何 x86 正常而 ARM64 报错，`lock addl -64(%rsp)` 为何胜过 `mfence` | `OrderAccess`、`Assembler::membar`、`x86.ad` 空编码、`aarch64.ad` `ldar`/`stlr`/`dmb` | `-XX:+PrintAssembly` / `hsdis` |
| 第 3 章 | 多核加核反降速的 MESI 根因是什么，COH 8 B 头下如何精确隔离缓存行 | RFO 乒乓、`FieldLayoutBuilder`、128 B `@Contended`、`Striped64$Cell`、56 B 继承填充 | JOL / `perf c2c` / JMH `-prof perfasm` |
| 第 4 章 | JEP 471/498 告警出现后，堆内与堆外并发代码如何分层迁移 | `VarHandle` 四模式、FFM `MemorySegment`、`--sun-misc-unsafe-memory-access` | `jdeprscan` / `--sun-misc-unsafe-memory-access=deny` |
| 第 5 章 | 死读删屏障、同缓存行热写与良性数据竞态如何在主流项目爆发并收口 | `JDK-8394913`、Shenandoah `JDK-8386992`、Netty `#14757`、Caffeine `#2020` | `perfasm` / DaCapo / TSAN |
| 第 6 章 | 线上如何对 JMM 违约、跨架构屏障、Unsafe 告警与伪共享实施 12 项验收 | 偏移核验、ARM64 `jcstress`、L1/L3 失效率基线、灰度编译指令巡检 | `jcmd` / `perf stat` / `perf c2c` |

---

## 第 1 章 · 结构：JMM 偏序契约、`final` 冻结与 `VarHandle` 四层访问模式

并发反直觉结果源自三层优化叠加：JIT 编译器为寄存器分配和循环优化重排读写、CPU Store Buffer 延迟写回缓存、多核一致性协议允许失效抵达前命中旧副本。Java 内存模型（JMM）在保留单线程优化的前提下，用严格偏序向开发者与 HotSpot 声明跨线程可见边界。

### 1.1 同步顺序全序、`synchronizes-with` 与 `happens-before`

JDK 1.0–1.4 内存模型未规定 `final` 安全初始化，致双重检查锁定（DCL）暴露半初始化对象。JDK 5 JSR-133 及 JLS SE 25 §17 确立了三层结构[[17]](https://docs.oracle.com/javase/specs/jls/se25/html/jls-17.html)：

1. **同步顺序（SO）**：JLS §17.4.4 将 `volatile` 读写、监视器加解锁、线程启停与默认初始化定为「同步动作」。全部同步动作在合法执行中构成全局全序，并与线程内程序顺序（PO）一致。
2. **同步边（SW）**：`volatile` 写与同步顺序上所有后续同变量读建立 `SW` 边；同一监视器解锁与后续加锁、`<clinit>` 完成与首次使用、`start()`/`join()` 边界同样建立 `SW` 边。
3. **先行发生（HB）**：`happens-before` 是 `PO` 与 `SW` 并集的传递闭包。若 $`W \xrightarrow{hb} R`$ 且不存在中间覆写 $`W'`$（$`W \xrightarrow{hb} W' \xrightarrow{hb} R`$），则 $`R`$ 保证读到 $`W`$ 写入值。

以 Dekker 双变量交互检验（初始 `x = 0, y = 0`，Thread 1 执行 `x = 1; r1 = y;`，Thread 2 执行 `y = 1; r2 = x;`）：

```text
// 场景 A：普通字段（无同步动作）
// Core 0: x = 1 暂存 Store Buffer 0 -> 绕过本核缓冲直接从 L3/Main Mem 读 y -> r1 = 0
// Core 1: y = 1 暂存 Store Buffer 1 -> 绕过本核缓冲直接从 L3/Main Mem 读 x -> r2 = 0
// 结果 (r1 == 0 && r2 == 0) 在 x86 TSO 与 ARM64 弱序上均合法

// 场景 B：x 与 y 均为 volatile
// 若 r1 == 0 -> (r1 = y) <_SO (y = 1)
// 联立程序顺序 -> (x = 1) <_PO (r1 = y) <_SO (y = 1) <_PO (r2 = x)
// 由 SO 全局全序 -> (x = 1) <_SO (r2 = x) -> (x = 1) SW (r2 = x) -> r2 必为 1
```

Aleksey Shipilëv 借 `jcstress` 多次纠正了一个常见误区：把历史 JSR-133 Cookbook（按组合插屏障的速查表）等同于 JMM 规范[[25]](https://shipilev.net/blog/2016/close-encounters-of-jmm-kind/)。全局全序推导出一条反直觉性质：在场景 B 中，即便 Thread 2 根本不使用 `r2`（例如只写了 `int unused = x;`，随后去读普通字段 `data`），只要 Thread 1 观测到 `r1 == 0`，`(x = 1) <_SO (int unused = x)` 依然成立，`x = 1` 仍与那次死读建立 `SW` 边，Thread 2 在 `int unused = x;` 之后的普通读也保证看到 Thread 1 在 `x = 1` 之前的普通写。正是这条无观测建边性质，在 AArch64 C2 中暴露出 `JDK-8394913` 失栅缺陷。

![无同步顺序边时双线程可同时读出零值而发生重排](assets/09-jmm-happens-before-volatile-varhandle/fig-02.svg)

### 1.2 安全发布、安全初始化与 `final` 字段冻结屏障

线上偶发 `NullPointerException` 或字段读出零值，多源自把「引用非空」当成「对象内部状态可见」。若生产者构造 `Config c = new Config(8080, true)` 后写入普通字段 `shared = c`，消费者无锁连续两次读取 `if (shared != null) return shared.port;`，在缺少 `hb` 边时既可能解引用出默认零值 `port == 0`，甚至因 C2 不合并两次无同步读而在第二次重读旧 `null` 抛 NPE[[24]](https://shipilev.net/blog/2014/safe-public-construction/)。

Shipilëv 将跨线程交接新对象的保障拆为两条独立路径[[24]](https://shipilev.net/blog/2014/safe-public-construction/)：

- **安全发布（Safe Publication）**：借助同步边保证对象构造体的全部写入先行发生于消费端读取引用，包括类静态初始化器 `<clinit>`、经 `volatile` 或 `VarHandle` Release/Acquire 发布、经监视器或显式锁发布，以及放入线程安全容器。
- **安全初始化（Safe Initialization）**：即便通过普通字段数据竞态发布引用，只要字段声明为 `final` 且 `this` 未在构造器返回前逃逸，JLS §17.5 保证所有读到该引用的线程均看到 `final` 字段（及从其可达的不可变子图）在构造器末尾冻结（Freeze）时的完整值[[17]](https://docs.oracle.com/javase/specs/jls/se25/html/jls-17.html)。两条易错边界是：非 `final` 字段不享受冻结屏障；声明 `volatile Config[] arr` 仅给数组引用本身加 `volatile` 语义，通过 `arr[i]` 访问数组元素仍是普通读写[[25]](https://shipilev.net/blog/2016/close-encounters-of-jmm-kind/)。

在 OpenJDK 27 HotSpot C2 中，冻结语义由 `parse3.cpp` 与 `parse1.cpp` 协同落地[[7]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/opto/parse1.cpp)[[8]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/opto/parse3.cpp)。`Parse::do_put_xxx()` 遇到写 `final` 或 `@Stable` 字段时置位标志并登记分配节点：

```cpp
// src/hotspot/share/opto/parse3.cpp:248-261 (OpenJDK 27)
if (field->is_final() || field->is_stable()) {
  if (field->is_final())  set_wrote_final(true);
  if (field->is_stable()) set_wrote_stable(true);
  if (AllocateNode::Ideal_allocation(obj) != nullptr) {
    set_alloc_with_final_or_stable(obj); // 供逃逸分析判断退出屏障能否消除
  }
}
```

构造器正常退出（`Parse::do_exits()`）时，若写过 `final`/`@Stable`，或开启实验开关 `-XX:+AlwaysSafeConstructors`（OpenJDK 27 默认 `false`[[13]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/globals.hpp)）且写过实例字段，C2 插入 `Op_MemBarStoreStore`（`UseStoreStoreForCtor=true` 默认启用，关闭则插 `Op_MemBarRelease`）：

```cpp
// src/hotspot/share/opto/parse1.cpp:1038-1052 (OpenJDK 27)
if (method()->is_object_initializer() &&
    (wrote_final() || wrote_stable() ||
     (AlwaysSafeConstructors && wrote_fields()) ||
     (support_IRIW_for_not_multiple_copy_atomic_cpu && wrote_volatile()))) {
  Node* recorded_alloc = alloc_with_final_or_stable();
  _exits.insert_mem_bar(UseStoreStoreForCtor ? Op_MemBarStoreStore : Op_MemBarRelease,
                        recorded_alloc);
  if (DoEscapeAnalysis && (recorded_alloc != nullptr)) {
    AllocateNode::Ideal_allocation(recorded_alloc)->compute_MemBar_redundancy(method());
  }
}
```

若新建对象经逃逸分析确认未离开当前线程，`compute_MemBar_redundancy()` 会将这条冻结屏障消除，免去局部临时对象在 AArch64 上发射 `dmb ishst` 的开销；反之，非 `final` 字段在默认参数下没有任何构造器出口屏障，经普通引用逃逸到 ARM64 其他核心便可能读出未初始化零值。

### 1.3 `VarHandle` 四层访问模式与 C2 `C2AccessFence` IR 管线

JSR-133 仅在字段声明处提供 `volatile` 一档强顺序一致性旋钮，迫使底层库长期绕道 `sun.misc.Unsafe`。JDK 9 JEP 193 引入 `java.lang.invoke.VarHandle`[[14]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/lang/invoke/VarHandle.java)[[20]](https://openjdk.org/jeps/193)，按 Doug Lea 规范将保证强度解耦为访问点上的四级阶梯[[18]](https://gee.cs.oswego.edu/dl/html/j9mm.html)：

- **Plain（`get` / `set`）**：等同普通字段访问，允许合并、重排与循环外提，仅用于线程封闭或外部锁保护字段。
- **Opaque（`getOpaque` / `setOpaque`）**：增加按位原子性、同变量一致性（Coherence，全序不回滚）与进度保证（防循环外提死等），无跨变量顺序约束，零硬件屏障。
- **Release / Acquire（`setRelease` / `getAcquire`）**：建立跨变量单向因果序，`setRelease` 挡先前读写下沉，`getAcquire` 挡后续读写上浮；不阻止 Store→Load 重排，适合单向快照发布与游标推进。
- **Volatile（`getVolatile` / `setVolatile`）**：补齐全局同步全序，禁止 `StoreLoad` 乱序；另含五组静态独立栅栏（`fullFence`/`acquireFence`/`releaseFence`/`loadLoadFence`/`storeStoreFence`）。

在 OpenJDK 27 C2 中，常规 `getfield`/`putfield` 于 `parse3.cpp` 挂 `MO_SEQ_CST` 或 `MO_UNORDERED`，而 `VarHandle` 经 `library_call.cpp` 的 `mo_decorator_for_access_kind()` 完成访问模式到 `DecoratorSet` 的映射[[9]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/opto/library_call.cpp)：

```cpp
// src/hotspot/share/opto/library_call.cpp:2322-2338 (OpenJDK 27)
DecoratorSet LibraryCallKit::mo_decorator_for_access_kind(AccessKind kind) {
  switch (kind) {
      case Relaxed:   return MO_UNORDERED;  // Plain
      case Opaque:    return MO_RELAXED;    // Opaque
      case Acquire:   return MO_ACQUIRE;    // Acquire
      case Release:   return MO_RELEASE;    // Release
      case Volatile:  return MO_SEQ_CST;    // Volatile
      default:        ShouldNotReachHere(); return 0;
  }
}
```

随后 `src/hotspot/share/gc/shared/c2/barrierSetC2.cpp` 用 RAII 护栏 `C2AccessFence` 包裹每次堆/原生读写与原子 RMW[[10]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/shared/c2/barrierSetC2.cpp)：

```cpp
// src/hotspot/share/gc/shared/c2/barrierSetC2.cpp:51-77, 261-357 (OpenJDK 27 核心路径)
bool C2Access::needs_cpu_membar() const {
  bool is_unordered = (_decorators & MO_UNORDERED) != 0;
  bool anonymous    = (_decorators & C2_UNSAFE_ACCESS) != 0;
  if (is_atomic) return true;
  if (anonymous && (is_mixed || !is_unordered || (mismatched && !_addr.type()->isa_aryptr()))) {
    return true;  // Opaque (MO_RELAXED) 满足 !is_unordered -> 前后插 MemBarCPUOrder
  }
  return false;
}
// 构造前导：MO_SEQ_CST / MO_RELEASE 写 -> insert_mem_bar(Op_MemBarRelease)
//           needs_cpu_membar()       -> insert_mem_bar(Op_MemBarCPUOrder)
// 析构尾随：needs_cpu_membar()       -> insert_mem_bar(Op_MemBarCPUOrder)
//           MO_SEQ_CST 写（多副本原子）-> insert_mem_bar(Op_MemBarVolatile, n) + set_store_pair()
//           MO_SEQ_CST / MO_ACQUIRE 读 -> insert_mem_bar(Op_MemBarAcquire, n) + set_trailing_load()
```

这段逻辑解释了 C2 中端三处关键机制：第一，`Opaque`（`MO_RELAXED`）不发任何硬件屏障，但凭借前后两条 0 字节的 `Op_MemBarCPUOrder` 切断 Sea-of-Nodes 内存边，迫使循环每轮真实读内存以消除死等；第二，`MO_SEQ_CST` 写将前导 `MemBarRelease` 与尾随 `MemBarVolatile` 通过 `set_store_pair()` 互链，为 AArch64 后端整体融合成单条 `stlr` 提供依据；第三，`inline_unsafe_fence()`（`library_call.cpp` 第 2791–2812 行）对五组独立栅栏先插 `Op_MemBarCPUOrder` 锁定编译器顺序，再发 `Op_LoadFence`、`Op_StoreFence`、`Op_StoreStoreFence` 或 `Op_MemBarFull`。

![JMM 四层访问模式按可见性与重排边界逐级递增](assets/09-jmm-happens-before-volatile-varhandle/fig-03.svg)

JDK 内部已经普及了按点降级实践：`java.util.concurrent.atomic.Striped64$Cell` 虽将 `value` 声明为 `volatile long`，但其热路径累加 `cas(long cmp, long val)` 直接经 `VarHandle` 调用 `VALUE.weakCompareAndSetRelease(this, cmp, val)`[[16]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/util/concurrent/atomic/Striped64.java)。`LongAdder.sum()` 仅承诺弱一致快照，累加点无须充当全局全序屏障，降为 Release 弱 CAS 后在 ARM64 上可省略读侧 Acquire 约束并由外层重试循环吸收 LL/SC 伪失败。

---

## 第 2 章 · 时序与架构：HotSpot 屏障编译管线、x86 TSO 与 AArch64 弱序映射

中端理想图吐出的 `MemBar*` 节点仍是平台无关抽象。它们最终落地为几条汇编、耗费几纳秒、在什么条件下被后端消除，完全由目标 CPU 的硬件内存模型与 HotSpot `.ad` 匹配文件决定。存量 Java 服务从 x86-64 迁往 ARM64 时，潜伏多年的漏栅缺陷往往在换芯第一周就浮出水面。

### 2.1 `OrderAccess` 与多副本原子性分水岭

HotSpot C++ 运行时（锁、GC 卡表、类加载器）通过 `src/hotspot/share/runtime/orderAccess.hpp` 的 `OrderAccess` 统一调用底层屏障[[1]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/orderAccess.hpp)：

```cpp
// src/hotspot/share/runtime/orderAccess.hpp:238-264 (OpenJDK 27)
class OrderAccess : public AllStatic {
 public:
  static void loadload();  static void storestore();
  static void loadstore(); static void storeload();
  static void acquire();   static void release();   static void fence();
  static void loadload_for_IRIW() {
#ifndef CPU_MULTI_COPY_ATOMIC
    fence();      // 非多副本原子平台（如 POWER）防 IRIW 分裂
#else
    loadload();   // x86-64 / ARMv8-A 仅需 LoadLoad
#endif
  }
};
```

`CPU_MULTI_COPY_ATOMIC` 标定多副本原子性：一核写入对任一他核可见时同时对所有核心可见，不出现 IRIW 分裂。x86-64 与 ARMv8-A（Other-Multi-Copy Atomic）均满足该性质，故 HotSpot 在双平台上均关闭 `support_IRIW_for_not_multiple_copy_atomic_cpu`，免除每次 `volatile` 读前插入全屏障。

### 2.2 x86-64 TSO：三类 0 字节空编码与 `lock addl -64(%rsp), $0`

x86-64 采用完全存储定序（TSO）：Store Buffer 严格 FIFO 提交至 L1，硬件天生保 LoadLoad、StoreStore 与 LoadStore，仅允许 Store→Load 重排。

`src/hotspot/cpu/x86/x86.ad` 第 8793–8905 行将 `membar_acquire`、`membar_release` 与 `membar_storestore` 定义为 `ins_cost(0)`、`size(0)` 空编码；唯有 `membar_volatile`（及 `MemBarStoreLoad`、`MemBarFull`）以 `ins_cost(400)` 破坏标志寄存器并调用 `__ membar(Assembler::StoreLoad)`[[3]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/cpu/x86/x86.ad)。因此 x86 上 `volatile` 读、`getAcquire`、`setRelease` 与 `final` 冻结屏障的机器码均为 0 字节，仅在编译期约束 C2 调度。

真正落到硬件的 `StoreLoad` 位于 `src/hotspot/cpu/x86/assembler_x86.cpp` 第 208–242 行，HotSpot 放弃 3 B `mfence`，改发加锁栈操作[[2]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/cpu/x86/assembler_x86.cpp)：

```cpp
// src/hotspot/cpu/x86/assembler_x86.cpp:208-242 (OpenJDK 27)
void Assembler::membar(Membar_mask_bits order_constraint) {
  if (order_constraint & StoreLoad) {
    int offset = -VM_Version::L1_line_size();
    if (offset < -128) {
      offset = -128;
    }
    lock();
    addl(Address(rsp, offset), 0);
  }
}
```

`lock addl $0x0, -0x40(%rsp)` 背后是 `JDK-8050147` 总结的三重微架构权衡[[23]](https://shipilev.net/blog/2014/on-the-fence-with-dependencies/)：

1. **绕开 `mfence` 过度串行化**：`mfence` 除排空写回（WB）内存 Store Buffer 外，还串行化写合并（WC）内存与非临时写，单次延迟约 18–25 ns（模型取 20.0 ns）。带 `lock` 前缀的算术指令在 L1d 私有行内就地串行化普通内存域，延迟仅约 6–8 ns（模型取 7.0 ns）。单线程 5M ops/s 发布下，`lock addl` 占 3.50% CPU，`mfence` 占 10.00% CPU，速度快 2.86 倍。
2. **偏移 `-64(%rsp)` 解耦栈顶伪依赖**：旧版 `lock addl $0x0, 0(%rsp)` 直接撞击当前帧栈顶热槽位，诱发 STLF 阻塞。退回 `-VM_Version::L1_line_size()`（64 B 缓存行 CPU 上为 `-64(%rsp)`），既稳落在本线程私有且预热的 L1d 栈页内，又跨过当前栈顶所在缓存行，消除伪数据依赖。
3. **`max(-L1_line_size, -128)` 锁住 6 B `disp8` 编码**：x86-64 的 8 位有符号位移区间为 `[-128, +127]`。偏移 `-64` 编码为 `F0 83 44 24 C0 00` 共 6 B；小于 `-128` 则退化为 9 B `disp32`。截断至 `-128` 使每个 `StoreLoad` 位点稳定省 3 B I-Cache。

![栈顶减六十四字节锁加零指令如何解耦伪依赖并省三字节](assets/09-jmm-happens-before-volatile-varhandle/fig-05.svg)

### 2.3 AArch64 弱内存序：`ldar`/`stlr` 配对消除、`dmb` 合并与 LSE 原子指令

在 AArch64（ARMv8/v9）弱内存序下，普通 `ldr`/`str` 四种读写组合均可乱序。`src/hotspot/cpu/aarch64/assembler_aarch64.hpp` 第 1150–1160 行将逻辑屏障映射到内共享域（Inner Shareable）三档 `dmb` 指令[[5]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/cpu/aarch64/assembler_aarch64.hpp)：`StoreStore` 映射 `ISHST`（`dmb ishst`），`LoadLoad` 与 `LoadStore` 映射 `ISHLD`（`dmb ishld`），`StoreLoad` 与 `AnyAny` 映射全屏障 `ISH`（`dmb ish`）。

为避免每次 `volatile` 读写都付出独立 `dmb` 代价，ARMv8 提供了单向获取加载 `ldar` 与释放存储 `stlr`，硬件保证任意 `stlr` 不与后续 `ldar` 乱序（RCsc）。OpenJDK 27 `src/hotspot/cpu/aarch64/aarch64.ad` 第 1548–1629 行与第 7947–8095 行通过谓词完成「指令融合 + 屏障消除」[[4]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/cpu/aarch64/aarch64.ad)：

```cpp
// src/hotspot/cpu/aarch64/aarch64.ad:1548-1629 (OpenJDK 27)
bool unnecessary_acquire(const Node *barrier) {
  MemBarNode* mb = barrier->as_MemBar();
  if (mb->trailing_load()) return true;       // 挂靠在 Load 后 -> 由 ldar 承接，消去 dmb ishld
  if (mb->trailing_load_store()) {
    return is_CAS(mb->in(MemBarNode::Precedent)->Opcode(), true);
  }
  return false;
}
bool unnecessary_volatile(const Node *n) {
  return n->as_MemBar()->trailing_store();    // 挂靠在 Release Store 后 -> 由 stlr 承接，消去 dmb ish
}
```

运行机制分为四条路径：

- **配对读消除**：`MO_SEQ_CST`/`MO_ACQUIRE` 加载选中 `ldar`（约 2.5 ns），尾随带 `trailing_load` 标记的 `MemBarAcquire` 命中 `unnecessary_acquire` 降为 0 字节。
- **配对写消除**：`MO_SEQ_CST` 写选中 `stlr`（约 2.5 ns），前后配对的 `MemBarRelease` 与 `MemBarVolatile` 分别命中 `unnecessary_release` 与 `unnecessary_volatile` 双双消去。
- **独立 `dmb` 与 `AlwaysMergeDMB`**：独立 `membar_release` 连续发射 `StoreStore` 与 `LoadStore`。`src/hotspot/cpu/aarch64/macroAssembler_aarch64.cpp` 第 2651–2677 行检查前一条指令：诊断开关 `AlwaysMergeDMB` 在 `globals_aarch64.hpp` 初始值为 `true`（按位或合并为单条 `dmb ish`），但在 `vm_version_aarch64.cpp` 中针对 Ampere-1/1A/1B 与 ARM Neoverse N1/V1/N2/V2/N3/V3/V3AE 等主流服务器芯片默认覆盖为 `false`，以避免把 `DMB ST + DMB LD` 意外升级为含 `StoreLoad` 语义的全屏障[[6]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/cpu/aarch64/macroAssembler_aarch64.cpp)。
- **LSE 原子演进**：ARMv8.0 走 `ldaxr` + `stlxr` 独占循环；ARMv8.1+ 经运行时探测激活 `UseLSE=true` 后发射单条 `casal` / `ldaddal`。当无返回值原子加把结果丢向零寄存器 `wzr`/`xzr` 时，ARM 架构允许弱化 Acquire 序——OpenJDK 正在通过 `JDK-8398834`（PR `#34182`，截至 2026 年 12 月仍在评审中、尚未合入）补齐这一无返回值退化缺口。

![x86 强存储序与 ARM64 弱序的屏障映射差异](assets/09-jmm-happens-before-volatile-varhandle/fig-04.svg)

### 2.4 双架构指令延迟与单核 CPU 预算量化对照

依据 `calc/09.py` 的单核无争用 L1 命中模型，下表列出单线程每秒 5,000,000 次（5M ops/s）状态发布在双架构上的 CPU 占比：

| 架构与访问模式 | 机器码落点 | 单次延迟 (ns) | 5M ops/s 单核 CPU 占比 | 相对说明 |
|---|---|---|---|---|
| x86-64 Plain / Opaque | 普通 `mov`（0 硬件屏障） | 0.4 | 0.20% | Opaque 仅在 C2 插 `MemBarCPUOrder` |
| x86-64 Release / Acquire | 普通 `mov`（`x86.ad` 空编码） | 0.4 | 0.20% | TSO 硬件免费保 LoadLoad/StoreStore/LoadStore |
| x86-64 Volatile 写（OpenJDK 27） | `lock addl -64(%rsp), $0`（6 B） | 7.0 | 3.50% | 比 `mfence` 快 2.86 倍，较 `disp32` 省 3 B |
| x86-64 Volatile 写（历史 `mfence`） | `mfence`（3 B） | 20.0 | 10.00% | 串行化 WC/IO 等非普通内存 |
| AArch64 Plain / Opaque | 普通 `ldr` / `str` | 0.4 | 0.20% | 无硬件屏障 |
| AArch64 Acquire / Release / 配对 Volatile | `ldar` / `stlr` 单指令 | 2.5 | 1.25% | 融合消除配套 `dmb`，但不再免费 |
| AArch64 独立 `fullFence` / 退化 `StoreLoad` | `dmb ish` | 11.5 | 5.75% | 开销为 `ldar` 的 4.60 倍 |

由此可解释两类迁移特征：在 x86-64 上把单写多读发布由 `setVolatile` 降为 `setRelease`，5M ops/s 路径立省 3.30 个百分点 CPU；而服务迁往 ARM64 后，过去 x86 上免费的 `volatile` 读变为 2.5 ns `ldar`，若代码里夹杂高频无意义 `volatile` 重读或冗余 `fullFence()`（11.5 ns），单核 CPU 占用会立刻抬升。

---

## 第 3 章 · 成本：MESI 缓存行乒乓、伪共享缩放模型与 `@Contended` 内存布局

单条内存屏障仅耗 0.4–11.5 ns，而硬件一致性协议下的「伪共享」可将多核吞吐拉低两个数量级。两个逻辑独立字段只要落入同一 64 B 缓存行（或 128 B 相邻预取对）且任一方热写，所有访问核便陷入所有权争夺。

### 3.1 MESI 协议、RFO 所有权抢占与相邻缓存行预取对

主流服务器以 64 B 缓存行为一致性颗粒（Apple Silicon 为 128 B；Intel Xeon L2 空间预取器常成对拉取 128 B）。MESI 下缓存行在各核 L1d 中处于四态：

- **Modified（M，独占且脏）**：本核独占且已修改，无跨核争用时本地 `lock` 原子增就地完成，约 7.0 ns。
- **Exclusive（E，独占干净）**：本核独占与主存一致，首次写零广播转 M。
- **Shared（S，多核只读）**：纯读并发零冲突（0.4 ns）；任一核写前须广播 Invalidate 驱逐他核副本。
- **Invalid（I，已失效）**：副本作废，再读写须发 Read-For-Ownership（RFO）跨核拉脏行——单 Socket 约 45.0 ns，跨 Socket NUMA 约 110.0 ns。

因一致性按整行管理，对象内 `counterA`（偏移 8 B）、`counterB`（偏移 16 B）与只读 `final Config ref`（偏移 32 B）同栖首条 64 B 行时，任一计数器热写都会把其余核心（含只读核）的缓存行反复打入 I 态。

![多核伪共享触发 MESI 缓存行失效风暴的状态循环](assets/09-jmm-happens-before-volatile-varhandle/fig-07.svg)

### 3.2 多核伪共享吞吐缩放模型与负扩展曲线

按 `calc/09.py` 的 `false_sharing_mesi_model()` 解析模型，设本核本地原子增 $`t_{\text{local}} = 7.0\text{ ns}`$（单核 142.86 M ops/s），单 Socket RFO $`t_{\text{rfo,1s}} = 45.0\text{ ns}`$，跨 Socket NUMA RFO $`t_{\text{rfo,2s}} = 110.0\text{ ns}`$；$`N \ge 2`$ 核争抢同一缓存行时叠加互连排队系数 $`\alpha = 0.04 \times (N - 1)`$：

$$
t_{\text{eff}}(N) = t_{\text{rfo}} \cdot \bigl(1 + 0.04 \cdot (N - 1)\bigr), \qquad \text{Throughput}_{\text{shared}}(N) = \frac{1000}{t_{\text{eff}}(N)}\;\text{M ops/s}
$$

而隔离布局下各核常驻本地 M 态，聚合吞吐随核心数线性扩展为 $`N \times 142.86\text{ M ops/s}`$：

| 并发核心数 | 缓存行隔离吞吐 (M ops/s) | 单 Socket 伪共享吞吐 (M ops/s) | 跨 Socket NUMA 伪共享吞吐 (M ops/s) | 单 Socket 隔离加速比 | 跨 Socket 隔离加速比 |
|---|---|---|---|---|---|
| 1 | 142.86 | 142.86 | 142.86 | 1.00 倍 | 1.00 倍 |
| 2 | 285.71 | 21.37 | 8.74 | 13.37 倍 | 32.69 倍 |
| 4 | 571.43 | 19.84 | 8.12 | 28.80 倍 | 70.37 倍 |
| 8 | 1,142.86 | 17.36 | 7.10 | 65.83 倍 | 160.97 倍 |
| 16 | 2,285.71 | 13.89 | 5.68 | 164.56 倍 | 402.41 倍 |
| 32 | 4,571.43 | 9.92 | 4.06 | 460.83 倍 | 1,125.97 倍 |

曲线呈现典型的「负扩展」：核心数从 1 扩到 2，伪共享吞吐即从 142.86 M ops/s 跌至 21.37 M ops/s（单 Socket）或 8.74 M ops/s（跨 Socket）；继续加核至 16 与 32 核，排队反令吞吐倒退至 13.89 与 9.92 M ops/s，与隔离态拉开 164.56 至 1,125.97 倍差距。

### 3.3 `@Contended` 源码布局机制、`RestrictContended` 陷阱与 COH 8 B 头字节表

JDK 8 JEP 142 引入 `@Contended`（现位于 `jdk.internal.vm.annotation.Contended`[[15]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/jdk/internal/vm/annotation/Contended.java)[[19]](https://openjdk.org/jeps/142)），在类加载布局阶段自动插入空白隔离。OpenJDK 27 `globals.hpp` 中三项产品默认值为：`ContendedPaddingWidth=128`（范围 0..8192，8 的倍数，同时隔开 64 B 行与 128 B 硬件相邻预取对）、`EnableContended=true`、`RestrictContended=true`[[13]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/globals.hpp)。

查阅 `src/hotspot/share/classfile/classFileParser.cpp` 第 1894–1900 行可见，非特权业务类在默认 `RestrictContended=true` 下使用 `@Contended` 会被静默忽略，既不抛异常也不打日志[[12]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/classfile/classFileParser.cpp)：

```cpp
// src/hotspot/share/classfile/classFileParser.cpp:1894-1900 (OpenJDK 27)
case VM_SYMBOL_ENUM_NAME(jdk_internal_vm_annotation_Contended_signature): {
  if (_location != _in_field && _location != _in_class) break;
  if (!EnableContended || (RestrictContended && !privileged)) break; // 静默丢弃
  return _jdk_internal_vm_annotation_Contended;
}
```

注解获准生效后，`src/hotspot/share/classfile/fieldLayoutBuilder.cpp` 按三条规则计算偏移[[11]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/classfile/fieldLayoutBuilder.cpp)：

1. **静态字段忽略**：`regular_field_sorting()` 将静态字段直接放入 `_static_fields`，无视 `@Contended`。
2. **类级与分组前导填充**：类级 `@Contended` 在头（或父类）之后插 128 B `PADDING`；字段级匿名 `@Contended` 为每字段独建 `FieldGroup` 各插 128 B；同名标签 `@Contended("rw")` 归入同一 `FieldGroup` 紧邻存放，仅对组外隔离 128 B。
3. **尾部与继承防护**：凡触发过填充均在对象末尾追加 128 B 尾部 `PADDING`；父类含 `@Contended` 时，子类布局初始化（第 370–376 行）强行在父类尾部补 128 B `PADDING` 并堵死空洞，防止子类字段回填进父类热行（类级注解本身不被子类继承）。

OpenJDK 27 默认启用 Compact Object Headers（`UseCompactObjectHeaders=true`，对象头从 12 B 缩至 8 B），直接改写了并发对象精确尺寸。下表核对自 `calc/09.py` 的 `contended_layout_calculator()`：

| 对象 / 布局方案 | OpenJDK 27 COH（8 B 头）剖面 | COH 8 B 总字节 | 旧 12 B 头总字节 | 布局特征 |
|---|---|---|---|---|
| `AtomicLong`（无填充） | 8 B 头 + 8 B `value` | 16 B | 24 B（含 4 B 缝隙） | 4 实例即可同挤 1 条 64 B 行 |
| `Striped64$Cell`（类级 `@Contended`） | 8 B 头 + 128 B 前 + 8 B `value`（偏移 136） + 128 B 后 | 272 B | 280 B（偏移 144） | COH 消去 4 B 缝隙，每槽省 8 B |
| Disruptor 4.x `Sequence`（56 B 继承链） | 8 B 头 + 56 B `LhsPadding` + 8 B `value`（偏移 64） + 56 B `RhsPadding` | 128 B | 136 B（偏移 72） | 免特权参数；COH 下 `value` 恰对齐 64 B 边界 |
| 64 核满编 `LongAdder`（`NCPU=64`） | 自对象 24 B + `Cell[64]` 数组 272 B + 64 × 272 B | 17,704 B（17.29 KiB） | 18,224 B（17.80 KiB） | 17.29 KiB 换 64 核线性累加 |
| 2 个匿名 `@Contended long` vs 未填充 | 8 + 128 + 8 + 128 + 8 + 128 = 408 B vs 24 B | 408 B | 416 B | 膨胀 17.00 倍 |
| 8 个匿名 `@Contended long` vs 未填充 | 8 + 8×(128 + 8) + 128 = 1,224 B vs 72 B | 1,224 B | 1,232 B | 膨胀 17.00 倍 |

![紧凑头下热计数器与填充对象的缓存行对齐剖面](assets/09-jmm-happens-before-volatile-varhandle/fig-06.svg)

LMAX Disruptor 4.x `Sequence.java` 采用三层继承链实现了不依赖 `-XX:-RestrictContended` 的工业级填充[[26]](https://github.com/LMAX-Exchange/disruptor/blob/master/src/main/java/com/lmax/disruptor/Sequence.java)：

```java
// com/lmax/disruptor/Sequence.java (Disruptor 4.x)
class LhsPadding { protected byte p10, p11, /* ...共 56 个 byte 字段 = 56 B... */ p77; }
class Value extends LhsPadding { protected long value; }       // COH 8 B + 56 B = 偏移 64 B
class RhsPadding extends Value { protected byte p90, /* ...共 56 个 byte = 56 B... */ p157; }
public class Sequence extends RhsPadding { /* VarHandle 读写 value */ }
```

拆成三层继承是因为 `FieldLayoutBuilder` 会在单一声明类内部按字段大小重排（把 8 B `long` 提到 1 B `byte` 之前破坏隔离），但不会把子类字段插到父类之前；COH 8 B 头叠加 56 B 左填充恰好将 `value` 顶至偏移 64 B（第二条 64 B 缓存行起点），再垫 56 B 右填充收口在 128 B，体积不到 `@Contended`（272 B）的一半。

---

## 第 4 章 · 演进：从 `sun.misc.Unsafe` 退场到 `VarHandle` 与 FFM 现代并发选型

### 4.1 JEP 471 与 JEP 498：`sun.misc.Unsafe` 退场时间表

历史中间件普遍借 `sun.misc.Unsafe` 做字段偏移算术、`putOrderedLong` 与堆外裸指针读写，但无校验访问既易触发 `SIGSEGV`，也与 Compact Object Headers 及值类型布局演进冲突。OpenJDK 分三步清退：

1. **标准替代就位（JDK 9–22）**：JEP 193（`VarHandle`）接管堆内字段与数组原子/内存序操作[[20]](https://openjdk.org/jeps/193)；JEP 454（FFM `MemorySegment`）接管堆外零拷贝读写。
2. **JEP 471（JDK 23）终结废弃**：将 `sun.misc.Unsafe` 87 个方法中的 79 个内存访问方法标记为 `@Deprecated(since="23", forRemoval=true)`[[21]](https://openjdk.org/jeps/471)。
3. **JEP 498（JDK 24 及 OpenJDK 27）默认告警**：`--sun-misc-unsafe-memory-access` 默认值切为 `warn`，首次调用即告警；另有 `debug`（打全栈）与 `deny`（抛异常，用于 CI 门禁）模式[[22]](https://openjdk.org/jeps/498)。

Disruptor 4.x `Sequence` 已移除 `Unsafe`，改为静态初始化 `private static final VarHandle VALUE_FIELD`[[26]](https://github.com/LMAX-Exchange/disruptor/blob/master/src/main/java/com/lmax/disruptor/Sequence.java)。C2 对 `static final` `VarHandle` 常量执行完全折叠，机器码与 `Unsafe` 等价；若存为非 `final` 实例字段则会打断内联链。

### 4.2 四问选型决策树与两类高频反模式

![从 Unsafe 迁往标准内存访问与防伪共享选型四问](assets/09-jmm-happens-before-volatile-varhandle/fig-08.svg)

- **第一问（访问域）**：堆外原生内存统一迁至 FFM `Arena` + `MemorySegment` + `VarHandle` 视图，兼得零拷贝与越界校验。
- **第二问（单变量进度 vs 跨字段因果）**：仅防死循环（取消标志）或近似采样选 Opaque（双架构 0 硬件屏障，0.4 ns）。
- **第三问（单向发布 vs 双向全序）**：单写多读快照或游标推进选 Release/Acquire（x86 0 屏障，ARM64 单条 `stlr`/`ldar` 2.5 ns）。
- **第四问（全局全序与写争用密度）**：双向互斥选 Volatile 或强 CAS；多核高频计数优先 `LongAdder`（`Striped64` 按 `NCPU` 封顶分片），单例热游标用 56 B + 56 B 继承链填充。

两类高频反模式：一是误用 `lazySet`/`setRelease` 做双向互斥，因允许 Store→Load 乱序引发唤醒丢失；二是业务类贴 `@Contended` 漏配 `-XX:-RestrictContended`（静默失效），或将其滥用于百万级短命缓存条目导致 17.00 倍内存膨胀反伤 L3 与 GC。

---

## 第 5 章 · 典型故障与公开事故：弱序失栅、伪共享放大与发布竞态取舍

JMM 违约与伪共享在强序 x86 上常年静默，换往 ARM64 或加核即刻爆发。以下三起公开案例取自 OpenJDK、Netty 与 Caffeine 一手记录，文末附 16 核网关算例。

![ARM64 缺屏障与伪共享两类事故的多核传播拓扑](assets/09-jmm-happens-before-volatile-varhandle/fig-09.svg)

### 5.1 【公开事故】OpenJDK HotSpot C2（JDK-8394913）：AArch64 死读与常量折叠抹除 `volatile` / Acquire 屏障

2026 年 11 月的 OpenJDK PR `#33845`（`JDK-8394913`）披露了 C2 在 AArch64 上破坏 JMM 同步全序的缺陷[[27]](https://github.com/openjdk/jdk/pull/33845)。

最小复现为 Dekker 变体：`volatile int x = 0, y = 0`，Thread 1 执行 `x = 1; int r1 = y;`，Thread 2 执行 `y = 1; int t = x;`（`t` 未被使用，或前序紧邻常量写使该读可折叠）。按 JLS §17.4.4，若 `r1 == 0`，同步全序为 `(x = 1) <_SO (r1 = y) <_SO (y = 1) <_SO (int t = x)`，故 `x = 1` 与 `int t = x` 间存在 `SW` 边，后续读写不得上浮越过该读点（对 `VarHandle.getAcquire` 同理）。

C2 在两处意外移除了 Acquire 屏障：

1. **解析期折叠误丢屏障**：`GraphKit::access_load_at` 将折叠成常量的加载连同屏障一起丢弃，未区分真常量与「前序刚写常量的有序内存读」。
2. **IGVN 消读后 `trailing_load` 悬空**：IGVN 删掉死读或可折叠 Acquire 加载时，尾随 `MemBarAcquire` 仍保留 `trailing_load` 标记。AArch64 `unnecessary_acquire()` 见标志为真误判前方有 `ldar` 兜底，将其消为空编码——`ldar` 与 `dmb ishld` 双双归零；若折叠指向非逃逸加载，逃逸分析还可能误删原屏障。

因 x86 TSO 硬件天然保读序，该缺陷在 x86 潜伏而在 ARM64 爆发。PR `#33845`（截至 2026 年 12 月仍在评审中、尚未合入主线）提出通过收紧有序加载折叠、在移除或折叠加载时将尾随屏障转为独立屏障并剥离 `trailing_load` 以保留 `dmb ishld` 来填补该缝隙。

### 5.2 【公开事故】OpenJDK Shenandoah（JDK-8386992）与 Netty（#14757）：热原子写与只读 `final` 同行引发伪共享翻倍延迟

2026 年 6 月合入的 OpenJDK PR `#31600`（`JDK-8386992`）定位到 Shenandoah 多线程分配路径上两个热原子计数器与邻近字段共享缓存行[[28]](https://github.com/openjdk/jdk/pull/31600)。接入无锁 CAS 分配器（`JDK-8361099`）并关 TLAB（`-XX:-UseTLAB`）在 31 GiB 堆运行 DaCapo `23.11-MR2-chopin` `h2`（100,000 请求），补齐两处填充后各项指标近乎翻倍（核对自 PR 原文与 `calc/09.py`）：

| DaCapo `h2` 31 GiB（100,000 请求）指标 | 未填充（W/o paddings） | 加填充后（With paddings） | 相对变化 |
|---|---|---|---|
| 基准总耗时 | 48,742 ms | 25,312 ms | 缩短 48.07% |
| 请求吞吐 | 2,051 req/s | 3,950 req/s | 提升 +92.59%（1.93 倍） |
| 简单尾延迟 P50 | 10,286 μs（10.29 ms） | 5,384 μs（5.38 ms） | 降低 47.66% |
| 简单尾延迟 P99 | 397,584 μs（397.58 ms） | 207,569 μs（207.57 ms） | 降低 47.79% |
| 最大延迟 Max | 1,549,832 μs（1,549.83 ms） | 622,639 μs（622.64 ms） | 降低 59.83% |

2025 年 1 月公开的 Netty Issue `#14757` 则展示了伪共享对只读字段的杀伤[[29]](https://github.com/netty/netty/issues/14757)：AMD Ryzen 上运行 `AdaptiveByteBufAllocatorConcurrentNoCacheBenchmark` 出现剧烈波动，JMH `-prof perfasm` 显示单条普通读指令独吞 35.75% 采样：

```text
  0.16%   mov 0x14(%r11), %r11d         ;*getfield direct
 35.75%   mov 0x20(%r12,%r11,8), %ebp   ;*getfield threadLocalMagazine (offset 0x20 = 32 B)
```

只读 `final` 字段 `threadLocalMagazine` 位于偏移 `0x20`（32 B），紧邻热写 `Magazine[]` 落入同一 64 B 行，被他核反复打入 I 态；另一轮复现中循环读 `mags` 数组同样背上 28.30% 采样。`perfasm` 中普通读 `mov` 占 20%–40% 采样即强伪共享指纹。

### 5.3 【公开事故】Caffeine（#2020）：`FrequencySketch` 伪共享与 `readBuffer` 延迟发布在 TSAN 与实测间的取舍

2026 年 10 月 Google 提报 Caffeine `#2020`：TSAN 在延迟初始化的普通字段 `BoundedLocalCache.readBuffer` 上报出数据竞态[[30]](https://github.com/ben-manes/caffeine/issues/2020)。作者 Ben Manes 给出了两层实测：

1. **剥离伪共享收益**：旧版读取与高频写 `FrequencySketch.size` 同行的 `FrequencySketch.table[]` 探测初始化；剥离后 M3 Max（8 并发读）吞吐由 400M 升至 550M reads/s（+37.50%）。
2. **`plain` 与 `volatile` 读对拍**：虽 `BoundedBuffer` 仅含默认零值字段属规范良性竞态，但 M3 Max（ARM64 弱序，8 读线程）对拍显示差距落入噪声带：

| M3 Max 8 读线程微基准 | `plain` 吞吐（延迟） | `volatile` 吞吐（延迟） | 相对差异（`calc/09.py` 复算） |
|---|---|---|---|
| JDK 11 `GetPutBenchmark.read_only` | 376M ops/s（21.3 ns） | 387M ops/s（20.7 ns） | +2.7%（基准报告值） |
| JDK 27 `GetPutBenchmark.read_only` | 600M ops/s（13.3 ns） | 588M ops/s（13.6 ns） | -2.00% |
| JDK 11 `harness` | 403M ops/s（19.8 ns） | 400M ops/s（20.0 ns） | -0.8% |
| JDK 27 `harness` | 455M ops/s（17.6 ns） | 464M ops/s（17.3 ns） | +1.98%（基准标注 +2.1%） |

在需发射 `ldar` 的 ARM64 上，`plain` 与 `volatile` 在 JDK 27 完整读路径仅差 -2.00% 至 +1.98%，Caffeine 3.3.1 因此恢复 `volatile` 以消除 TSAN 告警与未来新增非默认构造字段的风险——先靠隔离缓存行拿 +37.50% 大头收益，不为噪声里的 2% 留脆弱竞态。

### 5.4 【示意】16 核高并发网关的 8 路热计数器与双缓冲路由快照改造算例

以下为按机制构造的示意场景，数字为算例（全部由 `calc/09.py` 的 `scenario_gateway_metrics_simulation()` 复算）。

设一台 16 核网关运行 OpenJDK 27（8 B 紧凑头），16 条工作线程需以 80M 次/秒目标速率更新 8 路滑动窗口计数器，同时每核以 10M 次/秒（全机 160M 次/秒）读取秒级刷新的双缓冲不可变路由快照，并计划由 x86-64 迁往 ARM64。

**改造前（方案 A：8 路紧排 `volatile long` + `fullFence` 读快照）**

- 8 个 `volatile long` 挤在同一个 72 B 对象内（8 B 头 + 64 B）：`c0..c6`（56 B）与头挤在首条 64 B 缓存行，`c7`（8 B）落相邻 64 B 行，同处一对 128 B 硬件预取区。16 核同时更新时，单 Socket RFO 排队单次达 $`45.0 \times (1 + 0.04 \times 15) = 72.0\text{ ns}`$，全机聚合上限仅 13.89 M ops/s，远低于 80M 次/秒目标。
- 路由快照读路径混用了 `VarHandle.fullFence()`，迁至 ARM64 后每次发射 `dmb ish`（11.5 ns），每核 10M 次/秒读单屏障即消耗 11.50% 单核 CPU。

**改造后（方案 B：8 个 `LongAdder` 分片隔离 + `setRelease` / `getAcquire` 快照）**

- 8 路计数器改为 8 个 `LongAdder`：16 核 8 B 头下每实例自对象 24 B + `Cell[16]` 80 B + 16 × 272 B = 4,456 B，8 实例总占 35,648 B（34.81 KiB，虽比 72 B 放大 495.11 倍，但在 GiB 级堆里几乎为零）；各核在本地 M 态槽位执行 `weakCompareAndSetRelease`（7.0 ns），16 核聚合上限升至 2,285.71 M ops/s（提升 164.56 倍），留出 28 倍余量。
- 路由快照改为单写者构造不可变 `RouteTable` 后 `setRelease`，读线程改 `getAcquire`。x86 保持 0 硬件屏障（0.4 ns）；ARM64 由 `dmb ish`（11.5 ns）降为 `ldar`（2.5 ns），每核 10M 次/秒读路径 CPU 占比由 11.50% 降至 2.50%，单核净省 9.00 个百分点 CPU。

---

## 第 6 章 · Runbook：JMM 契约、跨架构屏障与伪共享生产治理 12 项清单

- [ ] **清查 `sun.misc.Unsafe` 内存访问告警（JEP 471/498）**：预发加 `--sun-misc-unsafe-memory-access=debug`（CI 门禁加 `deny`）并跑 `jdeprscan --release 27 --for-removal app.jar`；自有代码告警门槛为 0，三方依赖建单升级至 `VarHandle` / FFM 版本。
- [ ] **核验 `@Contended` 生效状态与 COH 8 B 偏移**：用 `java -jar jol-cli.jar internals -XX:+UseCompactObjectHeaders -XX:-RestrictContended <ClassName>` 打印热点类布局，确认热写字段前后留有 128 B 空白；若无空白则排查是否漏配 `-XX:-RestrictContended` 或误标在 `static` 字段，必要时改用 Disruptor 56 B 继承链填充。
- [ ] **审计 `VarHandle` 常量折叠前提**：静态扫描全部 `VarHandle` 字段，要求均为 `private static final` 且调用点入参类型精确匹配无隐式装箱；热路径非 `static final` 句柄门槛为 0。
- [ ] **排查只读 `final` 字段伪共享污染**：采集 `perf c2c record -F 60000 -a -- sleep 30 && perf c2c report --stdio` 或 JMH `-prof perfasm`；当 `HITM` 远端命中超 5% 或单条普通 `mov` 读指令占采样超 15%（参考 Netty `#14757` 35.75%）时，将只读引用与热写字段拆离或隔开 128 B。
- [ ] **监控阶梯加压 IPC 与跨核 LLC 失效率**：4→8→16 核加压执行 `perf stat -e cycles,instructions,L1-dcache-load-misses,LLC-load-misses -p <pid> -- sleep 15`；若核数翻倍吞吐增幅低于 20% 且 IPC 低于 0.5、`LLC-load-misses` 翻倍，优先将共享 `AtomicLong` 切换为 `LongAdder` 复测。
- [ ] **建立 ARM64 `jcstress` 并发门禁**：自研无锁队列、双缓冲发布器与状态机迁往 ARM64 前在目标宿主机跑 `java -jar jcstress-tests.jar -v`；门槛为 `FORBIDDEN` 等于 0，所有 `ACCEPTABLE_INTERESTING` 须对照 JLS §17 复核业务不变式。
- [ ] **巡检 ARM64 汇编 `ldar`/`stlr` 融合与 LSE 开关**：执行 `jcmd <pid> VM.flags` 核实 `UseLSE=true`（ARMv8.1+）并确认 `AlwaysMergeDMB` 符合宿主机芯片默认策略（ARM Neoverse N1–V3 与 Ampere-1 机型默认 `false`），并用 `-XX:CompileCommand=print,*HotClass::hotMethod` 抽查；若热路径出现多余 `dmb ish` 或退化回 `ldaxr`/`stlxr`，排查冗余 `fullFence()` 与容器 CPU 特性掩码。
- [ ] **核查 AArch64 死读与无结果原子指令补丁基线**：升级 OpenJDK 27/28 前确认构建含 `JDK-8394913` 与 `JDK-8398834` 修复；在未含补丁的 ARM64 构建上，停用「丢弃返回值的 `volatile` 读或无返回值原子加」充当 Acquire 屏障，改用显式 `VarHandle.acquireFence()`。
- [ ] **扫描对象安全发布与构造器 `this` 逃逸**：静态审计构造器内 `this` 是否传入线程池、注册监听器或发布至共享容器，核查非 `final` 字段是否经同步边发布；非安全发布告警门槛为 0，不依赖实验开关 `-XX:+AlwaysSafeConstructors`。
- [ ] **排查 `volatile` 数组引用的元素语义误区**：评审检索 `volatile .*\[` 声明；多线程修改数组元素统一改用 `MethodHandles.arrayElementVarHandle(T[].class)` 或 `AtomicReferenceArray`，不把外层引用修饰符误当成元素内存屏障。
- [ ] **控制填充类堆占比与 `ContendedPaddingWidth` 校准**：用 `jcmd <pid> GC.class_histogram | grep -E "Cell|Sequence"` 核对填充类占比；超过老年代 5% 时，合并同写周期字段至命名组 `@Contended("group")` 避免 17.00 倍膨胀，或在验证未触发相邻行预取抖动后评估将 `ContendedPaddingWidth` 调为 64。
- [ ] **以实测替代「良性竞态」并接入 TSAN 门禁**：对延迟初始化缓存与视图字段，在目标 JDK 27 + ARM64 上跑 JMH 对比 `plain` 与 `volatile`；差距在 3% 以内（参考 Caffeine `#2020` 仅 -2.00%）一律采用 `volatile` 或 `getAcquire`/`setRelease` 并保持 TSAN 零告警。

---

## 延伸阅读

- **本书相邻章节**：
  - [JVM-01｜对象、类与字节码容器｜oop-klass 二分模型、64 位对象头与 Compact Object Headers（Lilliput）](./01-oop-klass-compact-headers.md)：详述 8 B 紧凑对象头与字段对齐基础。
  - [JVM-07｜解释执行与分层 JIT｜C2 Sea-of-Nodes IR、内联决策、逃逸分析与标量替换](./07-c2-sea-of-nodes-escape-analysis.md)：展开 C2 逃逸分析如何消除非逃逸对象的 `MemBarStoreStore`。
  - [JVM-10｜内存模型、锁与虚拟线程｜synchronized 演进：从偏向锁退役到 LockStack 轻量锁与 ObjectMonitor](./10-synchronized-lockstack-objectmonitor.md)：承接同步边与 CAS 原语，拆解 `LockStack` 与 `ObjectMonitor`。
  - [JVM-19｜堆外内存、I/O 与跨语言边界｜JNI 临界区陷阱与 Foreign Function & Memory API（FFM）](./19-jni-ffm-memory-segment-linker.md)：详述 `MemorySegment` 与 `VarHandle` 堆外访问。
- **兄弟书在线阅读**：
  - [Go 源码长卷](https://zyaochen.github.io/go-source-scroll/)：对照 Go 1.19+ 内存模型与无锁调度。
  - [Rust 源码长卷](https://zyaochen.github.io/rust-source-scroll/)：对照 Rust `Ordering` 与所有权编译期数据竞态拦截。
  - [SRE-System](https://zyaochen.github.io/sre-system/)：深挖 MESI、Store Buffer、NUMA 与 `perf c2c` 排障。
  - [SRE-Runtime](https://zyaochen.github.io/sre-runtime/)：多语言运行时迁移 ARM64 与扩展性治理。

---

## 参考文献

[1] OpenJDK. HotSpot `orderAccess.hpp` (OpenJDK 27 `jdk-27.0.1.1-ga`) (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/orderAccess.hpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/orderAccess.hpp)

[2] OpenJDK. HotSpot `assembler_x86.cpp` (OpenJDK 27 `jdk-27.0.1.1-ga`) (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/cpu/x86/assembler_x86.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/cpu/x86/assembler_x86.cpp)

[3] OpenJDK. HotSpot `x86.ad` (OpenJDK 27 `jdk-27.0.1.1-ga`) (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/cpu/x86/x86.ad](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/cpu/x86/x86.ad)

[4] OpenJDK. HotSpot `aarch64.ad` (OpenJDK 27 `jdk-27.0.1.1-ga`) (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/cpu/aarch64/aarch64.ad](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/cpu/aarch64/aarch64.ad)

[5] OpenJDK. HotSpot `assembler_aarch64.hpp` (OpenJDK 27 `jdk-27.0.1.1-ga`) (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/cpu/aarch64/assembler_aarch64.hpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/cpu/aarch64/assembler_aarch64.hpp)

[6] OpenJDK. HotSpot `macroAssembler_aarch64.cpp` (OpenJDK 27 `jdk-27.0.1.1-ga`) (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/cpu/aarch64/macroAssembler_aarch64.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/cpu/aarch64/macroAssembler_aarch64.cpp)

[7] OpenJDK. HotSpot `parse1.cpp` (OpenJDK 27 `jdk-27.0.1.1-ga`) (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/opto/parse1.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/opto/parse1.cpp)

[8] OpenJDK. HotSpot `parse3.cpp` (OpenJDK 27 `jdk-27.0.1.1-ga`) (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/opto/parse3.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/opto/parse3.cpp)

[9] OpenJDK. HotSpot `library_call.cpp` (OpenJDK 27 `jdk-27.0.1.1-ga`) (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/opto/library_call.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/opto/library_call.cpp)

[10] OpenJDK. HotSpot `barrierSetC2.cpp` (OpenJDK 27 `jdk-27.0.1.1-ga`) (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/shared/c2/barrierSetC2.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/shared/c2/barrierSetC2.cpp)

[11] OpenJDK. HotSpot `fieldLayoutBuilder.cpp` (OpenJDK 27 `jdk-27.0.1.1-ga`) (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/classfile/fieldLayoutBuilder.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/classfile/fieldLayoutBuilder.cpp)

[12] OpenJDK. HotSpot `classFileParser.cpp` (OpenJDK 27 `jdk-27.0.1.1-ga`) (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/classfile/classFileParser.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/classfile/classFileParser.cpp)

[13] OpenJDK. HotSpot `globals.hpp` (OpenJDK 27 `jdk-27.0.1.1-ga`) (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/globals.hpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/globals.hpp)

[14] OpenJDK. `java.lang.invoke.VarHandle` (OpenJDK 27 `jdk-27.0.1.1-ga`) (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/lang/invoke/VarHandle.java](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/lang/invoke/VarHandle.java)

[15] OpenJDK. `jdk.internal.vm.annotation.Contended` (OpenJDK 27 `jdk-27.0.1.1-ga`) (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/jdk/internal/vm/annotation/Contended.java](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/jdk/internal/vm/annotation/Contended.java)

[16] OpenJDK. `java.util.concurrent.atomic.Striped64` (OpenJDK 27 `jdk-27.0.1.1-ga`) (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/util/concurrent/atomic/Striped64.java](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/util/concurrent/atomic/Striped64.java)

[17] Oracle. The Java Language Specification, Java SE 25 Edition, Chapter 17: Threads and Locks (2025) [https://docs.oracle.com/javase/specs/jls/se25/html/jls-17.html](https://docs.oracle.com/javase/specs/jls/se25/html/jls-17.html)

[18] Doug Lea. Using JDK 9 Memory Order Modes (2018) [https://gee.cs.oswego.edu/dl/html/j9mm.html](https://gee.cs.oswego.edu/dl/html/j9mm.html)

[19] Aleksey Shipilëv, OpenJDK. JEP 142: Reduce Cache Contention on Specified Fields (2014) [https://openjdk.org/jeps/142](https://openjdk.org/jeps/142)

[20] Doug Lea & Paul Sandoz, OpenJDK. JEP 193: Variable Handles (2017) [https://openjdk.org/jeps/193](https://openjdk.org/jeps/193)

[21] Ron Pressler, OpenJDK. JEP 471: Deprecate the Memory-Access Methods in sun.misc.Unsafe for Removal (2024) [https://openjdk.org/jeps/471](https://openjdk.org/jeps/471)

[22] Ron Pressler, OpenJDK. JEP 498: Warn upon Use of Memory-Access Methods in sun.misc.Unsafe (2025) [https://openjdk.org/jeps/498](https://openjdk.org/jeps/498)

[23] Aleksey Shipilëv. On The Fence With Dependencies (2014) [https://shipilev.net/blog/2014/on-the-fence-with-dependencies/](https://shipilev.net/blog/2014/on-the-fence-with-dependencies/)

[24] Aleksey Shipilëv. Safe Publication and Safe Initialization in Java (2014) [https://shipilev.net/blog/2014/safe-public-construction/](https://shipilev.net/blog/2014/safe-public-construction/)

[25] Aleksey Shipilëv. Close Encounters of The Java Memory Model Kind (2016) [https://shipilev.net/blog/2016/close-encounters-of-jmm-kind/](https://shipilev.net/blog/2016/close-encounters-of-jmm-kind/)

[26] LMAX Exchange. Disruptor 4.x `Sequence.java` (2025) [https://github.com/LMAX-Exchange/disruptor/blob/master/src/main/java/com/lmax/disruptor/Sequence.java](https://github.com/LMAX-Exchange/disruptor/blob/master/src/main/java/com/lmax/disruptor/Sequence.java)

[27] Quan Anh Mai, OpenJDK. PR #33845 (JDK-8394913): C2 loses required memory ordering for unused volatile and acquire reads on AArch64 (2026) [https://github.com/openjdk/jdk/pull/33845](https://github.com/openjdk/jdk/pull/33845)

[28] Xiaolong Peng, OpenJDK. PR #31600 (JDK-8386992): Shenandoah: Pad hot atomic counters to avoid false sharing on the allocation path (2026) [https://github.com/openjdk/jdk/pull/31600](https://github.com/openjdk/jdk/pull/31600)

[29] Francesco Nigro, Netty. Issue #14757: Adaptive pool false-sharing (2025) [https://github.com/netty/netty/issues/14757](https://github.com/netty/netty/issues/14757)

[30] Kurt Alfred Kluever & Ben Manes, Caffeine. Issue #2020: TSAN is flagging lazy-initialized fields in BoundedLocalCache.readBuffer (2026) [https://github.com/ben-manes/caffeine/issues/2020](https://github.com/ben-manes/caffeine/issues/2020)

---

上一篇：[JVM-08｜解释执行与分层 JIT｜逆优化（Uncommon Trap）、栈上替换 OSR 与 Intrinsic 向量化](./08-deoptimization-osr-intrinsics.md) · [目录](./README.md) · 下一篇：[JVM-10｜内存模型、锁与虚拟线程｜synchronized 演进：从偏向锁退役到 LockStack 轻量锁与 ObjectMonitor](./10-synchronized-lockstack-objectmonitor.md)
