# JVM-06｜解释执行与分层 JIT｜分层编译五级状态机、MethodData 剖析与 CodeCache 治理

> **一句话**：HotSpot 以五级分层编译状态机把快速预热（C1）与峰值吞吐（C2）编排为受队列反馈和代码缓存水位调控的自适应流水线，用 Metaspace 中的 `MethodData`（MDO）承载无锁近似剖析，并以三段式 Segmented CodeCache 隔离短命剖析码与长命优化码；在 OpenJDK 27 中，独立 NMethod Sweeper 已由并发 GC 纪元卸载全面取代，但分段耗尽、连续空闲碎片不足与双宽类型剖析污染仍是线上触发停编断崖与热点退化的三大根因。
>
> 🎯 **这篇文档解决什么问题**：基于 OpenJDK 27（`jdk-27.0.1.1-ga`）源码拆解 HotSpot 分层 JIT 与代码缓存治理，回答五个问题：五级分层及 C2 拥塞绕行 Tier 2 的动机；`MethodData` 48 B `ReceiverTypeData` 为何超过 `TypeProfileWidth=2` 即全进程退化；`threshold_scale()` 如何耦合队列与 CodeCache 指数背压；240 MiB 三段切分与尚余空闲却停编的根因；以及 JDK 20 移除 Sweeper 后并发 GC 纪元卸载与自动重启机制。
>
> 使用方式：全文按结构、时序、成本、演进四维展开，所有结构体字段、默认 JVM 参数与算例均核对 OpenJDK 27（`jdk-27.0.1.1-ga`）源码并配纯标准库复算脚本；文中公开资料核对于 2026 年 12 月。

## 导读 · 先给结论

- **结论 1（五级状态机借 C2 队列迟滞回环平衡启动与峰值）**：HotSpot 划分 Tier 0（模板解释器）、Tier 1（C1 无剖析终态）、Tier 2（C1 轻量计数）、Tier 3（C1 全剖析）与 Tier 4（C2 全优化）。因 Tier 3 全剖析代码比 Tier 2 慢约 30%，一旦 C2 队列超过 `Tier3DelayOn * c2_count`（默认 5 倍，16 vCPU 下为 40），策略层切入 `0 -> 2 -> 3 -> 4` 避险路径，待队列回落至 `Tier3DelayOff * c2_count`（默认 2 倍，16 vCPU 下为 16）后再恢复全剖析。
- **结论 2（`MethodData` 容忍无锁写竞争，`TypeProfileWidth=2` 划定多态红线）**：`MethodData` 驻留 Metaspace，由 8 B `DataLayout` 槽头与若干 8 B `cell` 构成。默认 `TypeProfileWidth=2` 使每个虚调用槽位占 48 B（1 个溢出计数 + 2 组接收者与计数）；共享方法在全进程观测到 3 种以上类型即退化为 Megamorphic，Apache Log4j 2 绕开多态 `HashMap.<init>(Map)` 后单次复制耗时从 271.915 ns 降至 129.784 ns（降幅 52.27%）。
- **结论 3（CodeCache 过半触发 C1 指数背压，默认 240 MiB 三段以非方法段居中）**：分层模式下 48 MiB 平台基线乘以 5 扩至 240 MiB 并自动启用 JEP 197 三段隔离。16 vCPU 下默认切分为 `profiled` 116.38 MiB、`non-nmethods` 7.25 MiB 与 `non-profiled` 116.38 MiB，物理排布将 `non-nmethods` 居中以缩短近跳转距离，硬上限 `CODE_CACHE_SIZE_LIMIT` 为 2 GiB。空闲率跌破 50% 后 C1 阈值叠加指数项 $`e^{1/\text{free\_ratio} - 2}`$，80% 占用时单缓存背压项就放大 20.09 倍。
- **结论 4（分段耗尽或连续碎片不足会停编，已退化与新热方法跌回纯解释执行）**：`CodeCache::allocate()` 按 `NonNMethod -> MethodNonProfiled <-> MethodProfiled` 跨段借用，全失败后调用 `CompileBroker::handle_full_code_cache()` 置 `stop_compilation` 并输出 `... is full. Compiler has been disabled.`。x86_64 段宽 128 B 且要求连续块，Trino 线上 Worker 曾出现 `non-profiled` 尚余 7,104 KiB 碎片仍停编且 `restarted_count=0` 的故障。
- **结论 5（JDK 20 移除独立 Sweeper 转由并发 GC 纪元卸载，JDK 25–27 补齐 AOT 剖析与热段重排）**：为消除 Sweeper/GC 竞态并兼容 Project Loom 堆上虚拟线程栈块，JDK 20 彻底移除独立 NMethod Sweeper（JDK-8290025），改由并发 GC 借奇偶 `_gc_epoch`、入口屏障 `nmethod_entry_barrier` 与 `is_cold()` 统一卸载并在回收后重启编译。JDK 25 JEP 515 引入 AOT Method Profiling 复用训练期 MDO，JDK 26/27 则交付无逆优化 `NMethodRelocation` 与实验性 `HotCodeHeap` 缓解大缓存 iCache/BTB 抖动。

全文按结构、时序、成本、演进四维展开：第 1 章拆解五级 `CompLevel`、`InvocationCounter`、C1 与 `MethodData`；第 2 章推导双谓词、队列缩放与迟滞调度；第 3 章精算三段 CodeCache 切分、碎片与停编断崖；第 4 章复盘 Sweeper 退役、并发 GC 纪元卸载及 JEP 515/`HotCodeHeap` 演进；第 5–6 章以三起公开事故、16 vCPU 算例与 12 条 Runbook 收口。

![分层编译与代码缓存从单堆清扫演进至并发卸载与热段重排](assets/06-tiered-compilation-c1-profiling/fig-01.svg)

| 章节 | 回答的线上问题 | 核心机制 | 首选工具 |
|---|---|---|---|
| 第 1 章 | 五级分层如何分工，MDO 如何在 48 B 里存下类型剖析 | `CompLevel`、`InvocationCounter`、C1 流水线、`DataLayout`/`ReceiverTypeData` | `-XX:+PrintCompilation` / `-XX:+PrintMethodData` |
| 第 2 章 | 热点方法何时升层，C1/C2 拥塞时为何不雪崩 | `CallPredicate`/`LoopPredicate`、`threshold_scale`、`Tier3DelayOn`/`Off`、`select_task` | `-XX:+PrintTieredEvents` / `jcmd Compiler.queue` |
| 第 3 章 | 240 MiB 三段如何切分，为何尚余空闲仍停编 | `CodeCache::initialize_heaps`、128 B 段碎片、跨段借用、`handle_full_code_cache` | `jcmd Compiler.codecache` / `Compiler.CodeHeap_Analytics` |
| 第 4 章 | Sweeper 退役后冷代码如何卸载，JDK 27 有何演进 | `_gc_epoch`、入口屏障、`is_cold()`、`UnloadingRequestState`、JEP 515、`HotCodeHeap` | `-Xlog:codecache=info` / JFR `CodeCacheFull`/`JITRestart` |
| 第 5 章 | 动态生成类、GC 回调丢失、多态污染如何酿成事故 | Trino 分段碎片停编、JDK-8350621 调度卡死、Log4j 2 多态构造热点 | `jcmd` / `async-profiler` / `-XX:+PrintInlining` |
| 第 6 章 | 线上如何对分层队列、MDO 与 CodeCache 做 12 项治理 | 水位红线、碎片检测、线程配额、卸载校验与热点去多态化 | `jcmd` / `-Xlog` / JFR / JMX |

---

## 第 1 章 · 结构：五级执行分层、C1 流水线与 `MethodData` 剖析槽布局

### 1.1 五级执行层与 `InvocationCounter` 位图

单编译器模式长期受困于启动与峰值的两难：纯 C2 需在解释器里耗时收集剖析样本，预热偏慢；纯 C1 编译快但缺乏基于运行期类型分布的激进内联与逃逸分析。HotSpot 在 `compilerDefinitions.hpp` 中定义了五个连续编译层级（`enum CompLevel`）[[5]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/compiler/compilerDefinitions.hpp)，把解释器、C1 与 C2 串联为带反馈的多级管道：

```cpp
// src/hotspot/share/compiler/compilerDefinitions.hpp:54-63 (OpenJDK 27)
enum CompLevel : s1 {
  CompLevel_none              = 0, // Interpreter
  CompLevel_simple            = 1, // C1 (no profiling)
  CompLevel_limited_profile   = 2, // C1, invocation & backedge counters
  CompLevel_full_profile      = 3, // C1, invocation & backedge counters + mdo
  CompLevel_full_optimization = 4  // C2 (full PGO)
};
```

64 位平台（x86_64/AArch64）默认编入 C1 与 C2，`TieredCompilation` 平台默认为 `true`，`CompilationMode` 默认为 `default`（另有纯 Tier 1 的 `quick-only` 与跳中间层的 `high-only`）。驱动状态机运转的传感器是调用与回边两类计数器，均由 `invocationCounter.hpp` 中的 32 位 `InvocationCounter` 封装，分别存放在 `MethodCounters`（Tier 0/2 累计）与 `MethodData`（Tier 3 增量）中[[9]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/interpreter/invocationCounter.hpp)：

```text
InvocationCounter 32 位词布局（OpenJDK 27 invocationCounter.hpp:39-57）：
 bit:   31 ............................................. 1 |   0   |
 field: [                   count (31 bits)                | carry ]
 - count_increment = 2（每次自增加 2，跳过 bit 0）
 - count() = _counter >> 1；carry() = (_counter & 1) != 0（溢出粘滞位，防 31 位翻转误判）
```

为避免每次调用都陷入 C++ 运行时，解释器与 C1 机器码采用掩码采样通知：仅当计数器低 `freq_log` 位全零时才跳转进 `CompilationPolicy::event()`。`compiler_globals.hpp` 默认频率参数如下[[4]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/compiler/compiler_globals.hpp)：

| 执行层 | 调用通知间隔（默认值） | 回边通知间隔（默认值） | 工程意图 |
|---|---|---|---|
| Tier 0（解释器） | `Tier0InvokeNotifyFreqLog = 7`（每 128 次） | `Tier0BackedgeNotifyFreqLog = 10`（每 1,024 次） | 解释器慢，密采样尽早触发 C1 |
| Tier 2（C1 轻量） | `Tier2InvokeNotifyFreqLog = 11`（每 2,048 次） | `Tier2BackedgeNotifyFreqLog = 14`（每 16,384 次） | C2 拥塞暂驻，减少回调贴近原生 |
| Tier 3（C1 全剖析） | `Tier3InvokeNotifyFreqLog = 10`（每 1,024 次） | `Tier3BackedgeNotifyFreqLog = 13`（每 8,192 次） | 平衡执行速度与及时感知 MDO 满额 |
| Tier 2/3 内联体 | `Tier23InlineeNotifyFreqLog = 20`（每 1,048,576 次） | 复用宿主回边 | 防止内联热方法频繁打断外层 |

靠这条位掩码快路径，99.2%（Tier 0）至 99.95%（Tier 2）的方法调用无需离开机器码即可完成计数。

![五级执行层在编译延迟剖析开销与代码落盘段上分工互补](assets/06-tiered-compilation-c1-profiling/fig-03.svg)

### 1.2 C1 四阶段流水线与 Tier 1/2/3 代码差异

C1（Client Compiler）在分层体系中兼顾快速产出机器码与高速采集剖析数据。精读 `c1_Compiler.cpp` 与 `c1_Compilation.cpp` 可见其以编译延迟优先的设计取舍[[10]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/c1/c1_Compiler.cpp)[[11]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/c1/c1_Compilation.cpp)：
1. **启动期预留每线程临时缓冲**：每个 C1 线程在 `Compiler::initialize()` 中一次性向 CodeCache 申请 `"C1 temporary CodeBuffer"`。LP64 下 `Compiler::code_buffer_size()` 等于 `desired_max_code_buffer_size`（`64 * K * 8 = 524,288 B`）加 `desired_max_constant_size`（`52,428 B`），精确为 576,716 B（563.20 KiB）。
2. **四阶段线性管线**：`Compilation::compile_java_method()` 依次执行：MDO 就绪检查（Tier 3 先调 `ensure_method_data()`）；`build_hir()` 单遍构建 SSA 形式 HIR 并做有限全局值编号（`ValueMapMaxLoopSize=8`）、空检查消除与保守内联（`C1MaxInlineSize=35`、`C1MaxInlineLevel=9`，分层模式下 `compilerDefinitions.cpp` 还将 `C1InlineStackLimit` 从 10 压低至 5，把深度内联留给 C2）；`emit_lir()` 降级为 LIR 并用 $`O(n)`$ 线性扫描（Linear Scan）寄存器分配器压低编译耗时；`emit_code_body()` 与 `install_code()` 发射机器码、异常表与 OopMap 并经 `ciEnv::register_method()` 发布 `nmethod`。

同属 C1 产物，三档层级分工清晰：
- **Tier 1**：无任何计数或剖析桩，落盘 `non-profiled nmethods`，用于 `is_trivial()` 命中的 getter/常量方法及 C2 bailout 后的保底终态。
- **Tier 2**：仅在入口与回边递增 `MethodCounters`，不写 MDO，落盘 `profiled nmethods`。
- **Tier 3**：除入口与回边更新 MDO 专属计数器外，在每个分支、虚调用与类型检查处插入 MDO 写桩，落盘 `profiled nmethods`。`compilationPolicy.hpp` 源码注释明文指出：Tier 3 代码运行速度比 Tier 2 慢约 30%[[1]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/compiler/compilationPolicy.hpp)。这 30% 源于高频 MDO 写内存与多核缓存行乒乓，也直接催生了 C2 拥塞时的 Tier 2 绕行机制。

### 1.3 `MethodData`（MDO）逐字节结构与 `TypeProfileWidth=2` 剖析槽

C2 实施去虚化内联、热冷分支重排与隐式空检查所依赖的动态概率事实，全部存储在 `MethodData`（MDO）中。`MethodData` 继承 `Metadata`，分配在宿主 `ClassLoaderData` 所属的 Metaspace 中，不增加 Java 堆 GC 扫描负担[[7]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/oops/methodData.hpp)。从 `methodData.hpp` 与 `methodData.cpp` 可还原其四段布局[[8]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/oops/methodData.cpp)：
1. **固定头与编译器计数区**：含 `_method`、`_size`、`_hint_di`、`CompilerCounters`（记录 `_nof_decompiles` 与每类 Uncommon Trap 的 8 位饱和直方图 `_trap_hist`）、跨方法逃逸估计标志、MDO 独立计数器及起点快照 `_start`，以及 C1 填回的 `_num_loops`/`_num_blocks`/`_would_profile`。
2. **字节码剖析主区 `_data[]`**：`MethodData::initialize()` 按 `bytecode_cell_count()` 为每条需剖析字节码依次排布变长 `DataLayout` 槽位。
3. **额外陷阱扩容区（Extra Data）**：由 `compute_extra_data_count()` 预留空 `DataLayout` 与 `SpeculativeTrapData` 槽，承接无主槽位字节码触发的杂散陷阱。
4. **参数与异常处理区**：依次排布 `ArgInfoData`、按需启用的 `ParametersTypeData`（受 `TypeProfileLevel=111` 与 `TypeProfileParmsLimit=2` 控制）和异常处理器 `BitData`。

主区每条记录封装在 `DataLayout` 内，LP64 平台上每个 `cell` 为 8 B，头部占 1 个 cell（8 B）[[7]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/oops/methodData.hpp)：

```cpp
// src/hotspot/share/oops/methodData.hpp:79-155 (OpenJDK 27, LP64)
class DataLayout {
  union {
    u8 _bits;
    struct { u1 _tag; u1 _flags; u2 _bci; u4 _traps; } _struct;
  } _header;
  intptr_t _cells[1]; // 变长数据槽，每个 cell = 8 B
};
```

各类 `ProfileData` 子类的精确宽度由 `methodData.hpp` 与 `calc/06.py` 核对如下：

| `ProfileData` 子类 | 对应典型字节码 | `cell` 布局（每 cell = 8 B） | 含 8 B 头部总宽（LP64） |
|---|---|---|---|
| `BitData` | 异常处理器、`TypeProfileCasts=false` 类型转换 | 0 cells（仅用 `_flags`） | 8 B |
| `CounterData` | `invokestatic`、`invokespecial`、`invokedynamic` | 1 cell：`count` | 16 B |
| `JumpData` | `goto`、`goto_w`、`jsr` | 2 cells：`taken`、`displacement` | 24 B |
| `BranchData` | `ifeq`..`if_acmpne`、`ifnull`/`ifnonnull` | 3 cells：`taken`、`displacement`、`not_taken` | 32 B |
| `ReceiverTypeData` / `VirtualCallData` | `invokevirtual`、`invokeinterface`、`checkcast`、`instanceof`、`aastore` | $`1 + 2W`$ cells：`count` + $`W`$ 组 `(Klass*, count)` | 默认 $`W=2`$ 为 48 B（$`W=4`$ 为 80 B，$`W=8`$ 为 144 B） |

在默认 `TypeProfileWidth = 2` 下[[17]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/globals.hpp)，每个虚调用槽位可记录 2 个具体 `Klass*` 及命中数，外加 `cell[0]` 溢出计数：观测 1–2 种类型且 `cell[0] == 0` 时为单态/双态，C2 可生成类型守卫并内联；一旦第 3 种及以上接收者抵达，剖析桩只能递增 `cell[0]` 溢出计数，C2 见到非零溢出后放弃内联而退回 `vtable`/`itable` 分派。由于全 JVM 中每个 `Method` 只有一份 `MethodData`，任意共享工具方法一旦在全局接收 3 种以上实现，其 MDO 就会被污染并拖慢只传单一类型的热路径。在并发模型上，`methodData.hpp` 明确容忍无锁写竞争：分支与类型计数均用普通非原子读写，少量样本误差只微调启发式，任何偏离剖析假设的执行均由守卫与 Uncommon Trap 兜底保证语义正确。

![MethodData用八字节头与双宽接收者表承载剖析](assets/06-tiered-compilation-c1-profiling/fig-02.svg)

---

## 第 2 章 · 时序：分层状态机、动态队列缩放与 C2 拥塞迟滞回环

### 2.1 五条典型迁移路径与双谓词门控

所有层级跃迁汇聚于 `compilationPolicy.cpp` 的 `CompilationPolicy::common<Predicate>()`[[2]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/compiler/compilationPolicy.cpp)。入口调用走 `CallPredicate`，循环回边（OSR）走 `LoopPredicate`，均受动态系数 $`s`$ 与方法级 `CompileThresholdScaling` 调控：

$$
\text{CallPredicate}(X):\quad i \ge \text{Tier}X\text{InvocationThreshold}\cdot s \;\;\lor\;\; \Bigl(i \ge \text{Tier}X\text{MinInvocationThreshold}\cdot s \;\land\; i + b \ge \text{Tier}X\text{CompileThreshold}\cdot s\Bigr)
$$

$$
\text{LoopPredicate}(X):\quad b \ge \text{Tier}X\text{BackEdgeThreshold}\cdot s
$$

核对 `compiler_globals.hpp` 中 OpenJDK 27 默认阈值如下：

| 升层方向 | 计数来源 | `InvocationThreshold` | `MinInvocationThreshold` | `CompileThreshold`（$`i+b`$） | `BackEdgeThreshold`（OSR） |
|---|---|---|---|---|---|
| Tier 0 / 2 → Tier 3 | `MethodCounters`（累计） | 200 | 100 | 2,000 | 60,000 |
| Tier 3 → Tier 4 | `MethodData`（`delta` 增量） | 5,000 | 600 | 15,000 | 40,000 |

双谓词背后有三条核心设计：无循环短方法靠 `InvocationThreshold` 过门，含循环方法在满足最低调用数后按总工作量 $`i+b`$ 提前升层；Tier 3 → Tier 4 刻意读取 `mdo->invocation_count_delta()` 与 `backedge_count_delta()`，确保剖析窗口攒足真实样本，若 `!mdo->would_profile()` 则免阈值直升 Tier 4，而判断 MDO 成熟供 C2 内联看 `ProfileMaturityPercentage = 20`（20% 的 Tier 4 门槛）。`compilationPolicy.cpp:1194-1230` 总结了五条标准迁移路径：
- **路径 a（`0 -> 3 -> 4`，常规主路径）**：达标后编入 Tier 3 采满 MDO 再升入 Tier 4。
- **路径 b（`0 -> 2 -> 3 -> 4`，C2 拥塞避险）**：C2 队列超 `Tier3DelayOn * c2_count` 时先编为较快的 Tier 2 规避 30% 剖析减速，待队列回落至 `Tier3DelayOff * c2_count` 以下再升 Tier 3 补采 MDO（OSR 禁用此路径）。
- **路径 c（`0 -> (3 -> 2) -> 4`，队内降级）**：C1 队列长、解释器计数超过 `Tier0ProfilingStartPercentage`（默认 200%，即 400 次调用）且 C2 队列未超 `Tier0Delay = 20` 倍线程数时，`should_create_mdo()` 让 Tier 0 先建 MDO；若 C1 出队时 Tier 0 已剖满（`is_method_profiled()` 为真），`select_task()` 当场把队内 Tier 3 改为 Tier 2。
- **路径 d（`0 -> 3/2 -> 1` 或 `0 -> 1`，平凡与保底终态）**：`is_trivial()` 命中的 getter/常量方法与 native 方法直入 Tier 1；C2 bailout 后 `compile()` 回退请求 Tier 1。
- **路径 e（`0 -> 4`，直达与逆优化重返）**：C1 失败但在解释器剖满，或 Tier 4 逆优化回 Tier 0 后无需重剖析时直奔 Tier 4；任何高层级触发 Uncommon Trap 均折返 Tier 0，重剖析时由 `reprofile()` 重置 MDO 起始计数快照。

![五级状态机以C2队列迟滞回环避免方法长留高开销三层](assets/06-tiered-compilation-c1-profiling/fig-04.svg)

### 2.2 动态队列缩放 `threshold_scale` 与 CodeCache 指数背压

为防止冷启动瞬间上万个初始化方法淹没编译队列，`CompilationPolicy::threshold_scale()`（`compilationPolicy.cpp:341-360`）实现了线性队列反馈与 CodeCache 指数背压的双层控制[[2]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/compiler/compilationPolicy.cpp)：

```cpp
// src/hotspot/share/compiler/compilationPolicy.cpp:341-360 (OpenJDK 27)
double CompilationPolicy::threshold_scale(CompLevel level, int feedback_k) {
  int comp_count = compiler_count(level);
  if (comp_count > 0 && feedback_k > 0) {
    double queue_size = CompileBroker::queue_size(level);
    double k = (double)queue_size / ((double)feedback_k * (double)comp_count) + 1;
    if (CompilerConfig::is_tiered() && !CompilationModeFlag::disable_intermediate() && is_c1_compile(level)) {
      double current_reverse_free_ratio = CodeCache::reverse_free_ratio();
      if (current_reverse_free_ratio > _increase_threshold_at_ratio) {
        k *= exp(current_reverse_free_ratio - _increase_threshold_at_ratio);
      }
    }
    return k;
  }
  return 1;
}
```

- **线性队列缩放**：$`k_{\text{base}} = \frac{\text{queue\_size}}{\text{feedback\_k} \times \text{comp\_count}} + 1`$，C1 取 `Tier3LoadFeedback = 5`，C2 取 `Tier4LoadFeedback = 3`。16 vCPU（4 C1、8 C2）下，C2 队列为 0、12、24、48、72 时，$`k`$ 依次为 1.00、1.50、2.00、3.00、4.00，有效 `Tier4InvocationThreshold` 升至 5,000、7,500、10,000、15,000、20,000。
- **CodeCache 指数背压（仅作用于 C1）**：`_increase_threshold_at_ratio = 100 / (100 - IncreaseFirstTierCompileThresholdAt)`，默认 50% 对应 2.0。空闲率 `free_ratio < 50%` 时，C1 门槛额外乘以 $`e^{1/\text{free\_ratio} - 2}`$，故意将新方法挡在解释器里以把紧张空间留给 C2。

由 `calc/06.py` 复算 16 vCPU（C1=4 线程、C1 队列 20 即 $`k_{\text{base}} = 2.00`$）下各占用率的有效 C1 门槛：

| CodeCache 占用率 | 空闲率 `free_ratio` | `reverse_free_ratio` | 指数因子 $`e^{1/f - 2}`$ | 总系数 `total_k` | 有效 `Tier3InvocationThreshold` |
|---|---|---|---|---|---|
| 50% | 50% | 2.00 | 1.00 | 2.00 | 400 |
| 60% | 40% | 2.50 | 1.65 | 3.30 | 659 |
| 70% | 30% | 3.33 | 3.79 | 7.59 | 1,517 |
| 75% | 25% | 4.00 | 7.39 | 14.78 | 2,956 |
| 80% | 20% | 5.00 | 20.09 | 40.17 | 8,034 |
| 85% | 15% | 6.67 | 106.34 | 212.69 | 42,537 |
| 90% | 10% | 10.00 | 2,980.96 | 5,961.92 | 1,192,383 |

因此 CodeCache 长期处于 85%–90% 即使尚未报满，新接口预热耗时也会被指数级背压拉长十倍以上。

### 2.3 C2 迟滞开关、`select_task` 速率调度与编译器线程配比

策略层另设三道队列阀门：
1. **迟滞带防抖动**：C2 队列超 `Tier3DelayOn = 5` 倍线程数切走 `0 -> 2`，降至 `Tier3DelayOff = 2` 倍线程数以下才放行 `2 -> 3`，3 倍滞回窗避免在临界点往复重编译。
2. **速率加权出队与冷任务淘汰**：`CompilationPolicy::select_task()` 出队时全量扫描队列——超过 `TieredCompileTaskTimeout`（50 ms）无新事件且未跨 Safepoint 的冷任务被 `is_stale()` 淘汰；计数达 `TieredOldPercentage`（1,000%）的老方法由 `is_old()` 豁免淘汰并关闭拥塞降级；`compare_methods()` 优先调度 `highest_comp_level()` 更高（逆优化重编）的方法，同级按 `weight(m) = (rate + 1) * (i + 1) * (b + 1)` 择优（`rate` 采样下限 1 ms、归零窗口 25 ms）。
3. **核数自适应 `CICompilerCount`**：LP64 下默认开启 `CICompilerCountPerCPU = true`，按 $`\max\bigl(\lfloor \frac{3}{2}\lfloor\log_2 N\rfloor \cdot \lfloor\log_2(\max(\lfloor\log_2 N\rfloor, 1))\rfloor \rfloor,\; 2\bigr)`$ 计算总数并以约 1:2 分给 C1 与 C2，且校验全部临时缓冲不超过 `NonNMethodCodeHeapSize`。由 `calc/06.py` 算得各核数配比：

| 活跃 CPU 核数 `N` | `CICompilerCount` | C1 线程 | C2 线程 | 临时缓冲总占用 | `Tier3DelayOn`（5×C2） | `Tier3DelayOff`（2×C2） |
|---|---|---|---|---|---|---|
| 2 | 2 | 1 | 1 | 569.6 KiB | 5 | 2 |
| 4 | 3 | 1 | 2 | 576.1 KiB | 10 | 4 |
| 8 | 4 | 1 | 3 | 582.5 KiB | 15 | 6 |
| 16 | 12 | 4 | 8 | 2,304.3 KiB | 40 | 16 |
| 32 | 15 | 5 | 10 | 2,880.4 KiB | 50 | 20 |
| 64 | 18 | 6 | 12 | 3,456.4 KiB | 60 | 24 |
| 128 | 21 | 7 | 14 | 4,032.5 KiB | 70 | 28 |

8 核到 16 核存在阶跃（4 条跳至 12 条，缓冲由 582.5 KiB 增至 2,304.3 KiB）。若低配容器未正确透传 cgroup CPU 限额而误读 64 核宿主机拓扑，冷启动期 18 条编译线程会直接抢占业务 CPU。

![热点方法经零层建表三层剖析升至四层拥塞时绕行二层](assets/06-tiered-compilation-c1-profiling/fig-05.svg)

---

## 第 3 章 · 成本：三段式 Segmented CodeCache、`MethodData` 内存明细与停编断崖

### 3.1 JEP 197 三段式 Segmented CodeCache 切分与物理排布

全部机器码、解释器模板、编译器缓冲与运行时桩均存放在独立于 `-Xmx` 的原生可执行内存 CodeCache 中[[12]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/code/codeCache.hpp)。分层编译使代码量增至 2–4 倍，单堆模式下短命 Tier 3 代码在长命 Tier 4 代码间留下碎片并稀释 iCache/iTLB 局部性。JDK 9 JEP 197 将其拆分为三个 `CodeHeap`[[19]](https://openjdk.org/jeps/197)：
- **`CodeHeap 'non-nmethods'`**：存放解释器、编译器临时 `BufferBlob`、运行时桩与 `i2c`/`c2i` 适配器。
- **`CodeHeap 'profiled nmethods'`**：存放 Tier 2 与 Tier 3 短命剖析/计数代码。
- **`CodeHeap 'non-profiled nmethods'`**：存放 Tier 1、Tier 4 长命优化代码与 native 包装器。

核对 `compilerDefinitions.cpp:249-260` 与 `codeCache.cpp:202-430`，OpenJDK 27（x86_64）切分公式如下[[6]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/compiler/compilerDefinitions.cpp)[[13]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/code/codeCache.cpp)：平台默认 48 MiB 在分层编译开启时乘以 5 扩至 240 MiB（硬上限 `CODE_CACHE_SIZE_LIMIT = 2 GiB`，受 x86_64 32 位 PC 相对偏移约束），达到 240 MiB 且满 8 页即自动开启 `SegmentedCodeCache = true`；`non-nmethods` 取 5 MiB 基座加全部编译线程缓冲（`c1_count * 576,716 B + c2_count * 6,592 B`），剩余空间由 `profiled` 与 `non-profiled` 对半平分并向上页对齐；物理虚拟地址按 `profiled` → `non-nmethods` → `[hot]` → `non-profiled` 排布，把高频被调的 `non-nmethods` 居中以将单向最大跳转距离减半。

由 `calc/06.py` 复算不同规格下的分段尺寸（x86_64，4 KiB 页）：

| `ReservedCodeCacheSize` | 核数（C1/C2） | `HotCodeHeap` | `non-nmethods` | `profiled nmethods` | `non-profiled nmethods` | `hot nmethods` |
|---|---|---|---|---|---|---|
| 240 MiB（默认） | 8 核（1/3） | 关 | 5.57 MiB（5,704 KiB） | 117.22 MiB | 117.22 MiB | 0 |
| 240 MiB（默认） | 16 核（4/8） | 关 | 7.25 MiB（7,428 KiB） | 116.38 MiB | 116.38 MiB | 0 |
| 240 MiB（默认） | 64 核（6/12） | 关 | 8.38 MiB（8,580 KiB） | 115.81 MiB | 115.81 MiB | 0 |
| 512 MiB | 16 核（4/8） | 关 | 7.25 MiB（7,428 KiB） | 252.38 MiB | 252.38 MiB | 0 |
| 512 MiB | 16 核（4/8） | 开（实验） | 7.25 MiB（7,428 KiB） | 252.38 MiB | 201.90 MiB | 50.48 MiB |
| 1,024 MiB | 32 核（5/10） | 关 | 7.82 MiB（8,004 KiB） | 508.09 MiB | 508.09 MiB | 0 |
| 2,048 MiB（上限） | 64 核（6/12） | 关 | 8.38 MiB（8,580 KiB） | 1,019.81 MiB | 1,019.81 MiB | 0 |

64 核下算出的 `non-nmethods` 精确为 8,580 KiB，与 Trino 线上日志 `size=8580Kb` 一字节不差[[26]](https://github.com/trinodb/trino/issues/10763)。另外，显式指定 `ReservedCodeCacheSize` 与分段参数时，`codeCache.cpp:368-384` 校验各段对齐和与之严格相等，否则启动即报 `"Invalid code heap sizes"` 退出；超 2 GiB 也会在启动阶段被拒。

### 3.2 `CodeCacheSegmentSize` 对齐、外部碎片与跨段借用停编断崖

每个 `CodeHeap` 按固定段宽 `CodeCacheSegmentSize` 分配（x86_64 分层默认 128 B，AArch64 默认 64 B）[[15]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/code/codeHeapState.cpp)。内部碎片来自 `HeapBlock` 头与 128 B 向上对齐（小方法平均每项浪费约 64 B）；更危险的是**外部碎片**：CodeHeap 按 `CodeCacheExpansionSize`（64 KiB）提交物理页，释放的 `nmethod` 仅挂入空闲链表合并相邻块而不做全堆滑动压缩。动态类交错释放后，链表中可能散落数千个 1 KiB–4 KiB 碎洞，总空闲看似仍有 7 MiB–15 MiB，却拼不出 32 KiB–64 KiB 连续块给大型 C2 方法。

当目标段分配与扩容均失败时，`CodeCache::allocate()`（`codeCache.cpp:624-658`）按确定链条跨段借用：

```text
分段 CodeCache 溢出跨段借用链（OpenJDK 27 codeCache.cpp:624-653）：
1. NonNMethod 满     -> 借用 MethodNonProfiled -> 若再满借用 MethodProfiled
2. MethodNonProfiled -> 借用 MethodProfiled
3. MethodProfiled    -> 借用 MethodNonProfiled（仅当原始类型为 MethodProfiled，防环路）
4. MethodHot（实验）  -> 借用 MethodNonProfiled
```

借用链全失败后进入 `CompileBroker::handle_full_code_cache()`（`compileBroker.cpp:2153-2188`）[[3]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/compiler/compileBroker.cpp)：置 `UseInterpreter = true`；若 `UseCodeCacheFlushing=true`（默认）则 CAS 置 `_should_compile_new_jobs = stop_compilation`（等待后续 GC 释放后由 `maybe_restart_compiler()` 自动恢复），若误设 `-XX:-UseCodeCacheFlushing` 则调用 `disable_compilation_forever()` 永久停编；最后调用 `CodeCache::report_codemem_full()` 打印 `... is full. Compiler has been disabled.` 及 `stopped_count`/`restarted_count` 并写入 JFR `EventCodeCacheFull`。停编后进程不崩溃，但新热点与任何遭遇逆优化的方法都将永久留在 Tier 0 解释执行，单方法 CPU 开销升至 10–30 倍，引发单节点延迟断崖。

![默认240MiB分段缓存将非方法段居中并设溢出借用链](assets/06-tiered-compilation-c1-profiling/fig-06.svg)

### 3.3 `MethodData` 的 Metaspace 开销与 `TypeProfileWidth` 权衡

以一个含 4 个虚调用、6 个条件分支、3 个静态调用和 2 个跳转的典型方法为例，由 `calc/06.py` 算得 `_data[]` 主剖析区在不同 `TypeProfileWidth` 下的精确占用：

| `TypeProfileWidth` | 单 `ReceiverTypeData` 宽度 | 示例方法 `_data[]` | 10,000 个热点方法主区总计 | 相对默认 `W=2` 增量 |
|---|---|---|---|---|
| 2（默认） | 48 B | 480 B | 4.58 MiB | 基线 |
| 4 | 80 B | 608 B | 5.80 MiB | +26.67%（+1.22 MiB） |
| 8（范围上限） | 144 B | 864 B | 8.24 MiB | +80.00%（+3.66 MiB） |

1 万个热点方法将 `W` 从 2 扩至 4 仅增占 1.22 MiB Metaspace。OpenJDK 维持默认 `W=2` 的主要考量在于运行时代价：C1 Tier 3 每次虚调用需线性比对 `receiver[0..W-1]`，且 C2 在单一调用点展开 4–8 路类型守卫及内联体会膨胀 `nmethod` 体积并挤占 CodeCache 与 CPU iCache。治理多态热点优先在调用侧拆出单态路径。

![按分段水位碎片度与队列积压定位代码缓存耗尽与停编](assets/06-tiered-compilation-c1-profiling/fig-07.svg)

---

## 第 4 章 · 演进：从独立 NMethod Sweeper 退役到并发 Epoch 卸载、AOT 剖析与 `HotCodeHeap`

### 4.1 为什么 JDK 20 彻底移除独立 NMethod Sweeper

JDK 8 至 JDK 19 期间，HotSpot 并存着两套 `nmethod` 卸载系统：负责类卸载清理的 GC，以及在 Safepoint 扫 OS 线程栈并后台推进 `in_use -> not_entrant -> zombie -> unloaded` 状态机的独立 NMethod Sweeper 线程。2022 年 8 月，Erik Österlund 通过 **JDK-8290025（Remove the Sweeper，`openjdk/jdk#9741`）** 在 JDK 20 将其彻底删除（OpenJDK 27 已无 `sweeper.cpp`）[[21]](https://github.com/openjdk/jdk/pull/9741)：
1. **Project Loom 虚拟线程栈入堆**：挂起的虚拟线程 `StackChunk` 驻留 Java 堆中，只扫 OS 原生栈的 Sweeper 无法在不做完整堆 GC 存活分析的前提下确认 `nmethod` 已脱离所有栈帧。
2. **双卸载者竞态与双重死态**：并发 GC 卸载与并发 Sweeper 同时遍历 CodeCache 产生复杂竞态，GC 无法直接删除 `nmethod`，而 `zombie` 与 `unloaded` 双重已死语义拉高了全部遍历路径复杂度。
3. **入口屏障令 GC 统一接管更简洁**：G1、分代 ZGC 与 Shenandoah 均已具备基于 `nmethod` 入口屏障的并发栈扫描能力，将冷代码淘汰统一归口 GC 一举消除了 `zombie` 态与独立清扫线程。

![JDK20移除独立清扫线程后由并发GC按纪元统一卸载](assets/06-tiered-compilation-c1-profiling/fig-08.svg)

### 4.2 OpenJDK 27 并发 GC 纪元卸载、入口屏障与主动触发公式

OpenJDK 27 中 `codeCache.cpp:801-1056`、`nmethod.cpp:2534-2660` 与 `barrierSetNMethod.cpp:85-172` 构成了现代并发卸载闭环[[13]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/code/codeCache.cpp)[[14]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/code/nmethod.cpp)[[16]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/shared/barrierSetNMethod.cpp)：
1. **奇偶 `_gc_epoch` 与全量武装**：`_gc_epoch` 初值为 2，奇数代表标记进行中、偶数代表非标记期。GC 标记启动时 `on_gc_marking_cycle_start()` 递增 `_gc_epoch`，并由 `BarrierSetNMethod::arm_all_nmethods()` 递增全局相位 `_current_phase` 与各线程局部守卫值，无需修改代码内存页即让全量 `nmethod` 进入武装态。
2. **入口屏障保活与纪元刷新**：标记期间线程首次进入已武装 `nmethod` 命中序言守卫，进入 `nmethod_entry_barrier(nm)`，对内嵌 `oop` 执行 `keep_alive`、调 `mark_as_maybe_on_stack()` 刷新 `nm->_gc_epoch` 并 `disarm(nm)`，此后本轮周期内调用零慢路径开销。
3. **标记收尾与 `is_cold()` 卸载**：堆标记（含虚拟线程 `StackChunk`）结束后，`on_gc_marking_cycle_finish()` 再次递增 `_gc_epoch`（完整一轮 GC 前进 2 个纪元），`update_cold_gc_count()` 按近 10 次采样的平均分配速率与 GC 间隔算出淘汰宽限期 `_cold_gc_count`（默认 `StartAggressiveSweepingAt = 10`%、`NmethodSweepActivity = 4`）：

$$
\text{time\_to\_aggressive} = \frac{\text{free} - 10\% \times \text{max}}{\overline{\text{allocation\_rate}}}, \quad \text{cold\_gc\_count} = \max\Bigl(\min\bigl(\lfloor \frac{\text{time\_to\_aggressive} / 4}{\overline{\text{gc\_interval}}} \rfloor,\; \text{INT\_MAX}\bigr),\; 2\Bigr)
$$

空闲率低于 10% 红线时 `_cold_gc_count` 直接压至下限 2。随后 `nmethod::do_unloading()` 对含死 `oop` 或满足 `nmethod::is_cold()`——即脱离所有栈的 `not_entrant` 方法，或满足 `previous_completed_gc_marking_cycle() > _gc_epoch + 2 * cold_gc_count()` 的冷方法——经 2-bit `IsUnloadingState` 原子 CAS 共识后 `unlink()` 释放；释放非零字节且编译器暂停时，`CodeCache::maybe_restart_compiler()` 自动恢复 `run_compilation` 并提交 JFR `EventJITRestart`。
4. **低频堆 GC 兜底 `gc_on_allocation()`**：编译线程分配时检查两道水位：空闲率 `<= 10%` 触发 `GCCause::_codecache_GC_aggressive`；否则取 `threshold = SweeperThreshold / 100.0`（15%），当 `used_ratio > 15%` 时额外乘以 `free_ratio` 缩窄，新增占比越线即触发 `GCCause::_codecache_GC_threshold`。

由 `calc/06.py` 复算 240 MiB CodeCache 在稳态（32 KiB/s、15 s/轮）与突发态（512 KiB/s、30 s/轮）下的指标梯度：

| CodeCache 占用率 | 空闲容量 | 稳态 `cold_timeout` | 稳态 `cold_gc_count` | 突发 `cold_gc_count` | 有效 GC 触发增量阈值 |
|---|---|---|---|---|---|
| 25.0% | 180.0 MiB（75%） | 1,248.0 s | 83 轮 | 2 轮 | 11.25%（27.00 MiB） |
| 50.0% | 120.0 MiB（50%） | 768.0 s | 51 轮 | 2 轮 | 7.50%（18.00 MiB） |
| 70.0% | 72.0 MiB（30%） | 384.0 s | 25 轮 | 2 轮 | 4.50%（10.80 MiB） |
| 80.0% | 48.0 MiB（20%） | 192.0 s | 12 轮 | 2 轮 | 3.00%（7.20 MiB） |
| 85.0% | 36.0 MiB（15%） | 96.0 s | 6 轮 | 2 轮 | 2.25%（5.40 MiB） |
| 90.0% | 24.0 MiB（10%） | 0.0 s | 2 轮 | 2 轮 | 1.50%（3.60 MiB，转 aggressive） |
| 91.7% | 20.0 MiB（8.3%） | 0.0 s | 2 轮 | 2 轮 | 1.25%（3.00 MiB，转 aggressive） |

当占用率逼近 85%–90% 且常驻方法多为活代码无法卸载时，`threshold *= free_ratio` 使每新编 3 MiB–5.4 MiB 代码便触发一次 `CodeCache GC Threshold`，这正是 OpenJDK `JDK-8340434`（PR `#21084`）报告高水位下触发过量 Young GC 的直接根源[[23]](https://github.com/openjdk/jdk/pull/21084)。

![并发GC借入口屏障刷新纪元并按冷态阈值自动重启编译](assets/06-tiered-compilation-c1-profiling/fig-09.svg)

### 4.3 JDK 25–27 前沿演进：JEP 515 AOT 剖析与实验性 `HotCodeHeap`

- **JEP 515（AOT Method Profiling，JDK 25）**：将训练运行采集的成熟 `MethodData` 归档进 AOT Cache[[20]](https://openjdk.org/jeps/515)。OpenJDK 27 `compilationPolicy.cpp:1066-1280` 的 `trained_transition()` 对命中 `MethodTrainingData` 且初始化依赖归零的热点方法跳过 Tier 3 漫长剖析，先走 Tier 2 或在 `-XX:+SkipTier2IfPossible` 下直接升 Tier 4；配合 `AOTCompileEagerly` 还可在类初始化后由 `TrainingReplayQueue` 提前编译，同时保留标准迁移与逆优化应对流量偏移。
- **`NMethodRelocation`（JDK 26，PR `#23573`）与实验性 `HotCodeHeap`（JDK 27，PR `#27858`）**：大缓存（512 MiB–1 GiB）下热 C2 方法稀疏散落会拉高 BTB 与 iTLB 失靶率[[24]](https://github.com/openjdk/jdk/pull/23573)[[25]](https://github.com/openjdk/jdk/pull/27858)。JDK 26 合入无逆优化 `nmethod` 原地复制重定位，JDK 27 据此在 `hotCodeCollector.cpp` 新增第四段实验性热代码堆 `CodeHeap 'hot nmethods'`（`-XX:+UnlockExperimentalVMOptions -XX:+HotCodeHeap`，默认划走 `non-profiled` 的 20%）[[18]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/hotCodeCollector.cpp)。启动延迟 120 s 后，后台线程每 300 s 采样 120 s，只把最高频 C2 `nmethod` 并发迁入热段直至覆盖 `HotCodeSamplePercent=80%` 样本；当前仍为实验特性，上线前需灰度验证。

---

## 第 5 章 · 典型故障与公开事故：CodeCache 耗尽、卸载卡死与多态剖析污染

### 5.1 【公开事故】Trino Worker 动态查询类撑爆分段 CodeCache 致聚合算子非确定性退化（2022–2024）

- **组织与项目**：Trino 分布式 SQL 引擎（`trinodb/trino`）
- **一手出处**：GitHub Issue `trinodb/trino#10763`（*Aggregation performance can significantly slow down non-deterministically*，2022-01 开启，2024-01-20 生产节点日志复现）[[26]](https://github.com/trinodb/trino/issues/10763)
- **现象与一手日志**：Trino 集群执行复杂聚合查询（`HashAggregationOperator`）时，单台 Worker 出现非确定性的成倍变慢。2024 年 1 月 20 日，运行约 6.67 小时（24,029 s）的故障 Worker 捕获到完整告警：

```text
OpenJDK 64-Bit Server VM warning: CodeHeap 'non-profiled nmethods' is full. Compiler has been disabled.
OpenJDK 64-Bit Server VM warning: Try increasing the code heap size using -XX:NonProfiledCodeHeapSize=
CodeHeap 'non-profiled nmethods': size=257856Kb used=250751Kb max_used=257856Kb free=7104Kb
CodeHeap 'profiled nmethods':     size=257852Kb used=242379Kb max_used=253621Kb free=15472Kb
CodeHeap 'non-nmethods':          size=8580Kb   used=1704Kb   max_used=4530Kb   free=6875Kb
 total_blobs=53423 nmethods=52344 adapters=988
 compilation: disabled (not enough contiguous free space left)
              stopped_count=1, restarted_count=0
```

- **源码级根因拆解**：`calc/06.py` 验算揭示三层事实。第一，三段合计 512 MiB（524,288 KiB），`non-nmethods` 占 8,580 KiB 与 64 vCPU 下 `initialize_heaps()` 算式精确吻合；`non-profiled` 与 `profiled` 占用率分别达 97.24%（峰值 100%）与 94.00%，驻留 52,344 个 `nmethod`，单方法均值 9.42 KiB（源于并发 SQL 动态生成的字节码算子类）。第二，两段表面分别余 7,104 KiB 与 15,472 KiB 空闲，但短命查询类反复卸载切碎空闲链表，大型 C2 算子沿跨段借用链依然找不到连续区块，日志明确给出 `not enough contiguous free space left`。第三，`stopped_count=1, restarted_count=0` 显示停编后未重启，后续动态算子全部跌入 Tier 0 解释执行。
- **工程启示**：SQL/规则引擎等动态字节码密集型服务需按并发度规划 `ReservedCodeCacheSize`（上限 2 GiB），并借助 `Compiler.CodeHeap_Analytics` 监控最大连续空闲块而非仅看总 `free`。

### 5.2 【公开事故】OpenJDK HotSpot 移除 Sweeper 后 G1 并发周期竞态致 CodeCache 停止调度 GC（JDK-8350621，2025）

- **组织与项目**：OpenJDK HotSpot（影响 JDK 20–25；修复合入 JDK 26 并回迁 LTS）
- **一手出处**：OpenJDK Pull Request `openjdk/jdk#26189`（*8350621: Code cache stops scheduling GC*，Thomas Schatzl，2025-07，P2 Bug）[[22]](https://github.com/openjdk/jdk/pull/26189) 与关联议题 `openjdk/jdk#21084`（JDK-8340434，2024-09）[[23]](https://github.com/openjdk/jdk/pull/21084)
- **故障机理与竞态过程**：JDK 20 移除独立 Sweeper 后，低频堆 GC 下的代码回收依赖编译器线程在 `CodeCache::gc_on_allocation()` 置位防重入标志并调 `Universe::heap()->collect(...)`。PR `#26189` 指出：若调用时 G1 正处于一轮常规并发周期，旧版 G1 并未保证该请求之后必然发生执行代码卸载与回调复位的 `Remark` 停顿。请求被静默吞掉后，防重入标志永久卡在已请求态，此后所有编译线程的 CAS 全部失败，再也不会调度任何代码缓存 GC，直至 CodeCache 耗尽停编。
- **OpenJDK 26/27 修复与对称风险**：PR `#26189` 让并发冲突窗口内的编译线程等待重试确保卸载回调必达；OpenJDK 27（`codeCache.hpp:110-115`、`codeCache.cpp:817,893,919,974-989`）进一步以三态枚举 `UnloadingRequestState::{Idle, Active, Deferred}` 硬化状态机。对称地，`JDK-8340434`（PR `#21084`）说明高水位下 `threshold *= free_ratio` 会引发频繁 `CodeCache GC Threshold` Young GC。升级 JDK 21/25/27 时既需确认含 `JDK-8350621` 修复，也需为活代码保留至少 30% CodeCache 余量。

### 5.3 【公开事故】Apache Log4j 2 `DefaultThreadContextMap.getCopy()` 命中 `HashMap.<init>(Map)` 全局多态剖析污染（2025）

- **组织与项目**：Apache Software Foundation / Apache Log4j 2（`apache/logging-log4j2`）
- **一手出处**：GitHub Issue `apache/logging-log4j2#3935`（2025-09-19）[[27]](https://github.com/apache/logging-log4j2/issues/3935) 与 PR `apache/logging-log4j2#3939`（2025-10-10 合入，关联 `JDK-8368292`）[[28]](https://github.com/apache/logging-log4j2/pull/3939)
- **线上热点与污染链路**：多个大型生产 Java 服务剖析显示，`CloseableThreadContext$Instance.putAll() -> ThreadContext.getContext() -> DefaultThreadContextMap.getCopy()` 普遍成为热点，其核心仅一行 `return new HashMap<>(getMap(state));`。尽管 `DefaultThreadContextMap` 自身只传单一 `Map` 类型，但全进程共享的 `HashMap.<init>(Map)` 会接收十余种 `Map` 实现，使其内部 `entrySet()`、`iterator()`、`hasNext()`、`next()` 的 48 B `VirtualCallData`（`TypeProfileWidth=2`）迅速溢出为 Megamorphic，每个含 $`n`$ 条记录的非空 `Map` 产生 $`3 + 4n`$ 次无法内联的虚调用（`mapSize = 5` 即 23 次）。
- **修复与实测数字**：在调用方展开为显式单态循环后，热路径获得了独立纯净的 `MethodData` 槽位。Issue `#3935` 实测 JMH（`mapSize = 5`）从 `271.915 ± 3.054 ns/op` 降至 `129.784 ± 3.412 ns/op`（耗时降 52.27%，吞吐升 2.10×；PR `#3939` 在各类非空 Map 下普遍录得 30%–50% 改善）。这印证了 MDO 挂在被调方法 BCI 而非调用上下文上的架构边界。

### 5.4 【示意】16 vCPU 微服务迁至 JDK 27 时的分层背压、分段切分与卸载水位量化算例

以下为按机制构造的示意场景，数字为算例（全部数值由 `calc/06.py` 复算验证，不对应任何真实公司或线上服务）。

某订单定价微服务跑在 16 vCPU 容器，默认 `TieredCompilation=true` 与 `ReservedCodeCacheSize=240 MiB`，含 10,000 个热点方法（均值 4 虚调、6 分支、3 静态调用、2 跳转），促销脚本高峰期代码分配速率 512 KiB/s、GC 并发标记间隔 30 s：
1. **线程与分段基线**：16 vCPU 启 12 条编译线程（4 C1 + 8 C2），缓冲 2,304.3 KiB。240 MiB 切分为 `non-nmethods` 7.25 MiB（7,428 KiB）、`profiled` 116.38 MiB、`non-profiled` 116.38 MiB；10,000 个热点方法 MDO 主区在默认 `W=2` 下占 4.58 MiB（`W=8` 升至 8.24 MiB）。
2. **冷启动拥塞与 Tier 2 绕行**：切流瞬间 C2 队列冲至 48，越过 `Tier3DelayOn = 40`，新热点切入 `0 -> 2` 规避 Tier 3 约 30% 剖析减速；C2 缩放因子升至 3.00，有效 `Tier4InvocationThreshold` 抬高至 15,000，直至队列回落到 `Tier3DelayOff = 16` 以下再恢复 `2 -> 3`。
3. **高水位指数背压与频繁 GC**：2 小时后水位推至 80%（`free_ratio = 20%`），C1 队列 20 时指数因子 $`e^{1/0.20 - 2} \approx 20.09`$ 把总系数拉至 40.17，Tier 3 门槛升至 8,034 次；85%（余 36 MiB）时指数项 106.34、总系数 212.69，C1 门槛达 42,537 次。同期 `gc_on_allocation()` 有效触发阈值缩至 2.25%（5.40 MiB），512 KiB/s 分配率下每 10.8 秒触发一次 `CodeCache GC Threshold`，`_cold_gc_count` 压在底线 2 轮。
4. **治理收益**：扩容至 `-XX:ReservedCodeCacheSize=512m`（两方法段各 252.38 MiB）并缓存复用促销规则字节码后，稳态水位回落至 42%（低于 50% 起跳线），C1 指数因子归回 1.00，`CodeCache GC Threshold` 触发归零。

---

## 第 6 章 · Runbook：分层编译、MethodData 与 CodeCache 线上治理 12 项核验清单

- [ ] **检查项 1（核对 CodeCache 三段水位与编译器状态）**：运行 `jcmd <pid> Compiler.codecache`，确认 `compilation: enabled`、`stopped_count=0`，且 `profiled` 与 `non-profiled` 单段占用率低于 75%；任一段超过 80%（C1 指数背压已放大 20.09 倍）或 `stopped_count > 0` 即启动扩容与动态类排查。
- [ ] **检查项 2（审计外部碎片与最大连续空闲块）**：运行 `jcmd <pid> Compiler.CodeHeap_Analytics all 4096`，检查 `freeSpace` 分布与最大连续块；总空闲大于 5 MiB 而最大连续块小于 128 KiB 即存在外部碎片风险，需扩缓存或抑制动态大方法生成。
- [ ] **检查项 3（配置 CodeCache 日志与 JFR 停编告警）**：加 `-Xlog:codecache=info:file=codecache.log:time,level,tags` 并订阅 JFR `jdk.CodeCacheFull` 与 `jdk.JITRestart`；任一次 `CodeCacheFull` 设 P1 告警，`CodeCache GC Threshold`/`Aggressive` 高于每小时 6 次即判定容量偏紧。
- [ ] **检查项 4（核验容器 CPU 配额与 `CICompilerCount` 一致性）**：用 `jcmd <pid> VM.flags` 与 `VM.info` 核对活跃核数与编译线程数是否符合 `log2(N)*log2(log2(N))*3/2`；2–4 vCPU 容器误启 12–18 条编译线程时优先修复 cgroup CPU 限额，临时用 `-XX:CICompilerCount` 约束。
- [ ] **检查项 5（监控 C1/C2 队列深度与 Tier 2 迟滞绕行）**：冷启动与压测期采集 `jcmd <pid> Compiler.queue` 或灰阶开启 `-XX:+PrintTieredEvents`；稳态 C2 队列持续高于 `5 * c2_count` 时优先排查逆优化重编译风暴而非盲目改阈值。
- [ ] **检查项 6（规范分段扩容并守住 2 GiB 硬上限）**：扩容优先仅设 `-XX:ReservedCodeCacheSize=<size>`（如 `512m`/`1g`）由 HotSpot 自动平分方法段，不超过 `2048m` 硬上限，不压低到 `240m` 以下免关 `SegmentedCodeCache`。
- [ ] **检查项 7（避免误关代码缓存与类卸载开关）**：用 `jcmd <pid> VM.flags` 确认 `UseCodeCacheFlushing=true`、`MethodFlushing=true` 且未误加 `-XX:-ClassUnloading` / `-XX:-ClassUnloadingWithConcurrentMark`，防止满载停编变为不可逆的 `disable_compilation_forever()`。
- [ ] **检查项 8（核验 JDK 20–25 + G1 集群含 `JDK-8350621` 修复）**：核查 JDK 21/25 LTS + G1 节点小版本补丁，规避并发周期竞态令 CodeCache 停止调度 GC，或升级 OpenJDK 26/27 获得三态 `UnloadingRequestState` 保护。
- [ ] **检查项 9（定位持续增长的动态类与类加载器泄漏）**：稳态期 `nmethods` 每小时净增超 500 个且 GC 后不降时，用 `jcmd <pid> Compiler.codelist` 与 `Compiler.CodeHeap_Analytics MethodNames` 汇总前 20 类名，排查 Groovy/Janino/Painless/SQL 动态类缓存失控或类加载器强引用。
- [ ] **检查项 10（排查热点路径 `MethodData` 多态污染）**：对火焰图高频集合拷贝或回调热点，在灰阶节点用 `-XX:CompileCommand=printinlining,pkg/Class::method` 检索 `virtual call` 与 `megamorphic`；确认命中共享方法污染后在调用方展开单态快路径，不建议盲目全局增大 `TypeProfileWidth`。
- [ ] **检查项 11（冷启动敏感型服务预热方案选型）**：需要缩短冷启动 P99 的微服务优先启用 JDK 25+ JEP 515 AOT Cache（`-XX:AOTCacheOutput=...` 复用训练期 MDO）跳过 Tier 3 等待；仅对不追求稳态峰值的秒级 CLI 任务评估 `-XX:TieredStopAtLevel=1`。
- [ ] **检查项 12（大缓存场景灰度验证 `HotCodeHeap`）**：对 `ReservedCodeCacheSize >= 512m` 且 `perf stat` 显示 `iTLB-load-misses`/`L1-icache-load-misses` 偏高的低延迟服务，在 OpenJDK 27 压测环境对照验证 `-XX:+UnlockExperimentalVMOptions -XX:+HotCodeHeap`，量化对比 P99 延迟与 24 小时稳定性后再决策。

---

## 延伸阅读

- **本书相邻篇目**：
  - [JVM-04｜对象、类与字节码容器｜CDS 归档、AOT Cache 与 Project Leyden 启动预热加速](./04-aot-cache-cds-leyden.md)：拆解 JEP 483/514/515 的 AOT Cache 归档与 `MethodTrainingData` 装载流程。
  - [JVM-05｜解释执行与分层 JIT｜模板解释器、栈帧布局、方法调用分派与 invokedynamic](./05-template-interpreter-bytecode-dispatch.md)：说明 Tier 0 解释器如何维护计数器与 `mdp` 指针写入 `MethodData`。
  - [JVM-07｜解释执行与分层 JIT｜C2 Sea-of-Nodes IR、内联决策、逃逸分析与标量替换](./07-c2-sea-of-nodes-escape-analysis.md)：展开 Tier 4 C2 如何消费 `MethodData` 档案执行内联与标量替换。
  - [JVM-08｜解释执行与分层 JIT｜逆优化（Uncommon Trap）、栈上替换 OSR 与 Intrinsic 向量化](./08-deoptimization-osr-intrinsics.md)：深入剖析 Tier 4 逆优化回退 Tier 0 的帧重建与 OSR 切换。
- **兄弟书在线阅读**：
  - [Go 源码长卷](https://zyaochen.github.io/go-source-scroll/)：对照纯 AOT 静态编译运行时（Go 1.26.1）无 CodeCache 与无冷启动剖析的工程权衡。
  - [Python 源码长卷](https://zyaochen.github.io/python-source-scroll/)：对照 CPython 3.15.3 PEP 659 自适应特化解释器与微型 JIT 的类型内联缓存演进。
  - [SRE-Runtime](https://zyaochen.github.io/sre-runtime/)：多语言运行时预热治理、非堆内存监控与生产容量红线。

---

## 参考文献

[1] OpenJDK. HotSpot `compilationPolicy.hpp` (OpenJDK 27 `jdk-27.0.1.1-ga`) (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/compiler/compilationPolicy.hpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/compiler/compilationPolicy.hpp)

[2] OpenJDK. HotSpot `compilationPolicy.cpp` (OpenJDK 27 `jdk-27.0.1.1-ga`) (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/compiler/compilationPolicy.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/compiler/compilationPolicy.cpp)

[3] OpenJDK. HotSpot `compileBroker.cpp` (OpenJDK 27 `jdk-27.0.1.1-ga`) (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/compiler/compileBroker.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/compiler/compileBroker.cpp)

[4] OpenJDK. HotSpot `compiler_globals.hpp` (OpenJDK 27 `jdk-27.0.1.1-ga`) (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/compiler/compiler_globals.hpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/compiler/compiler_globals.hpp)

[5] OpenJDK. HotSpot `compilerDefinitions.hpp` (OpenJDK 27 `jdk-27.0.1.1-ga`) (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/compiler/compilerDefinitions.hpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/compiler/compilerDefinitions.hpp)

[6] OpenJDK. HotSpot `compilerDefinitions.cpp` (OpenJDK 27 `jdk-27.0.1.1-ga`) (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/compiler/compilerDefinitions.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/compiler/compilerDefinitions.cpp)

[7] OpenJDK. HotSpot `methodData.hpp` (OpenJDK 27 `jdk-27.0.1.1-ga`) (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/oops/methodData.hpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/oops/methodData.hpp)

[8] OpenJDK. HotSpot `methodData.cpp` (OpenJDK 27 `jdk-27.0.1.1-ga`) (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/oops/methodData.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/oops/methodData.cpp)

[9] OpenJDK. HotSpot `invocationCounter.hpp` (OpenJDK 27 `jdk-27.0.1.1-ga`) (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/interpreter/invocationCounter.hpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/interpreter/invocationCounter.hpp)

[10] OpenJDK. HotSpot `c1_Compiler.cpp` (OpenJDK 27 `jdk-27.0.1.1-ga`) (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/c1/c1_Compiler.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/c1/c1_Compiler.cpp)

[11] OpenJDK. HotSpot `c1_Compilation.cpp` (OpenJDK 27 `jdk-27.0.1.1-ga`) (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/c1/c1_Compilation.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/c1/c1_Compilation.cpp)

[12] OpenJDK. HotSpot `codeCache.hpp` (OpenJDK 27 `jdk-27.0.1.1-ga`) (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/code/codeCache.hpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/code/codeCache.hpp)

[13] OpenJDK. HotSpot `codeCache.cpp` (OpenJDK 27 `jdk-27.0.1.1-ga`) (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/code/codeCache.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/code/codeCache.cpp)

[14] OpenJDK. HotSpot `nmethod.cpp` (OpenJDK 27 `jdk-27.0.1.1-ga`) (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/code/nmethod.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/code/nmethod.cpp)

[15] OpenJDK. HotSpot `codeHeapState.cpp` (OpenJDK 27 `jdk-27.0.1.1-ga`) (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/code/codeHeapState.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/code/codeHeapState.cpp)

[16] OpenJDK. HotSpot `barrierSetNMethod.cpp` (OpenJDK 27 `jdk-27.0.1.1-ga`) (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/shared/barrierSetNMethod.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/shared/barrierSetNMethod.cpp)

[17] OpenJDK. HotSpot `globals.hpp` (OpenJDK 27 `jdk-27.0.1.1-ga`) (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/globals.hpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/globals.hpp)

[18] OpenJDK. HotSpot `hotCodeCollector.cpp` (OpenJDK 27 `jdk-27.0.1.1-ga`) (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/hotCodeCollector.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/hotCodeCollector.cpp)

[19] Tobias Hartmann, Albert Noll. JEP 197: Segmented Code Cache (2017) [https://openjdk.org/jeps/197](https://openjdk.org/jeps/197)

[20] John Rose, Igor Veresov, Ioi Lam. JEP 515: Ahead-of-Time Method Profiling (2025) [https://openjdk.org/jeps/515](https://openjdk.org/jeps/515)

[21] Erik Österlund. OpenJDK PR #9741 (JDK-8290025): Remove the Sweeper (2022) [https://github.com/openjdk/jdk/pull/9741](https://github.com/openjdk/jdk/pull/9741)

[22] Thomas Schatzl. OpenJDK PR #26189 (JDK-8350621): Code cache stops scheduling GC (2025) [https://github.com/openjdk/jdk/pull/26189](https://github.com/openjdk/jdk/pull/26189)

[23] OpenJDK Contributors. OpenJDK PR #21084 (JDK-8340434): Excessive Young GCs Triggered by CodeCache GC Threshold (2024) [https://github.com/openjdk/jdk/pull/21084](https://github.com/openjdk/jdk/pull/21084)

[24] Chad Rakoczy. OpenJDK PR #23573 (JDK-8316694): Implement relocation of nmethod within CodeCache (2025) [https://github.com/openjdk/jdk/pull/23573](https://github.com/openjdk/jdk/pull/23573)

[25] Chad Rakoczy. OpenJDK PR #27858 (JDK-8326205): Grouping frequently called C2 nmethods in CodeCache (2026) [https://github.com/openjdk/jdk/pull/27858](https://github.com/openjdk/jdk/pull/27858)

[26] Trino Community. Issue #10763: Aggregation performance can significantly slow down non-deterministically (2022–2024) [https://github.com/trinodb/trino/issues/10763](https://github.com/trinodb/trino/issues/10763)

[27] John Engebretson. Apache Log4j 2 Issue #3935: Performance improvement to DefaultThreadContextMap (2025) [https://github.com/apache/logging-log4j2/issues/3935](https://github.com/apache/logging-log4j2/issues/3935)

[28] Anurag Dubey. Apache Log4j 2 PR #3939: Optimize DefaultThreadContextMap.getCopy() performance (2025) [https://github.com/apache/logging-log4j2/pull/3939](https://github.com/apache/logging-log4j2/pull/3939)

---

上一篇：[JVM-05｜解释执行与分层 JIT｜模板解释器、栈帧布局、方法调用分派与 invokedynamic](./05-template-interpreter-bytecode-dispatch.md) · [目录](./README.md) · 下一篇：[JVM-07｜解释执行与分层 JIT｜C2 Sea-of-Nodes IR、内联决策、逃逸分析与标量替换](./07-c2-sea-of-nodes-escape-analysis.md)
