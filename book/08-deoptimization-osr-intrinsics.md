# JVM-08｜解释执行与分层 JIT｜逆优化（Uncommon Trap）、栈上替换 OSR 与 Intrinsic 向量化

> **一句话**：HotSpot C2 敢于对动态加载的 Java 字节码实施去虚化、分支剪枝、标量替换与 SIMD 自动向量化，靠的是运行时以 `Dependencies`、`Uncommon Trap` 与 `vframeArray` 组成的逆优化安全网把单个优化帧无损退回多条解释帧；与此同时，栈上替换（OSR）打通了长循环中途切入编译码的通道，而 438 项 `@IntrinsicCandidate` 与 OpenJDK 27 两阶段动态别名 `SuperWord` / `VTransform` 流水线把单核吞吐推向 AVX2、AVX-512 与 ARM NEON/SVE 硬件极限。
>
> 🎯 **这篇文档解决什么问题**：基于 OpenJDK 27（`jdk-27.0.1.1-ga`）源码拆解推测优化的安全底盘与向量化峰值路径，回答五个问题：CHA 七类依赖与 `Uncommon Trap` 如何支撑乐观优化并经 `ScopeDesc` / `vframeArray` 重建解释帧与堆对象；四道陷阱与重编门槛怎样在提前退让与永久停编之间划界；OSR 中转缓冲如何接管长循环及为何受限于非空栈与非平衡锁；438 项 Intrinsic、`SuperWord` 十步打包与 JDK 26/27 动态别名多版本检查怎样协同释放 SIMD 算力；以及三起公开事故暴露的治理盲区。
>
> 使用方式：全文按结构、时序、成本、演进四维展开，所有源码路径、默认 JVM 参数与算例均核对 OpenJDK 27（`jdk-27.0.1.1-ga`）源码并配纯标准库复算脚本；文中公开资料核对于 2026 年 12 月。

## 导读 · 先给结论

- **结论 1（推测优化靠逆优化托底，单帧展开可放大 9 倍栈空间）**：HotSpot 用 `Dependencies` 记录 7 类类层次假设，用 `Uncommon Trap` 剪除零频冷分支。假设违背时，`fetch_unroll_info_helper()` 沿 `ScopeDesc` 链把 1 个优化帧拆回多条解释帧，并经 `realloc_objects()` 在堆上重物质化标量替换对象（含 Vector API 拆箱向量）。4 层内联、3 个标量对象的算例中，1 个 64 B C2 帧展开为 576 B 解释栈（9.0 倍），JDK 27 紧凑对象头下重分配 96 B 堆内存（比 12 B 旧头省 8 B）。
- **结论 2（四道门槛拦截无限重编，撞破 200/400 上限即永久停编）**：OpenJDK 27 默认 `PerBytecodeTrapLimit=4`、`PerMethodTrapLimit=100`、`PerBytecodeRecompilationCutoff=200` 与 `PerMethodRecompilationCutoff=400`。C2 在 25 次单字节码重编或 201 次方法重编处提前降格为 `Action_none`；若计数突破 200/400，方法永久失去 C2 编译资格。Comcast Trino 集群曾因此出现同查询 CPU 从 2.39 h 增至 3.73 d（89.52 h，37.46 倍），双阈值调至 10,000 后回落至 4m 51s 与 3.22 h CPU（降 96.40%）。
- **结论 3（CHA 失效与共享段关闭已走 Handshake，过度逆优化仍拖垮全进程）**：OpenJDK 27 的 `DeoptimizationScope` 借代际号与 `DeoptimizeMarkedHandshakeClosure` 异步补丁活栈返回地址，取代全局 STW。但高频操作若无差别逆优化无关线程，代价依然高昂：Apache Lucene 在 JDK 21 下频繁关闭共享 `Arena` 时，DaCapo `lusearch` 从 1,584 ms 升至 2,446 ms（慢 54.42%），单 JVM 承载约 1,000 个 Solr Core（索引）的 NRT 集群查询慢约 3 倍，最终需结合 `JDK-8335480` 收窄逆优化范围与 Lucene 侧改用 `Arena.ofConfined()` 及共享段复用协同缓解。
- **结论 4（OSR 靠回边阈值与 C-heap 缓冲接管长循环，受限边界明确）**：分层模式下 `LoopPredicate` 以 `Tier3BackEdgeThreshold=60,000` 与 `Tier4BackEdgeThreshold=40,000` 触发 OSR。`OSR_migration_begin()` 按 `(max_locals + active_monitors * 2) * 8` 字节分配中转缓冲（16 局部槽加 2 活锁需 160 B）。因入口要求操作数栈为空、迁入锁被标为非平衡锁，且栈底 OSR 帧曾与虚拟线程 `freeze`/`thaw` 冲突崩溃（`JDK-8325469`），核心热循环仍优先触发常规入口编译。
- **结论 5（438 项 Intrinsic 与动态别名 SuperWord 构成现代 SIMD 引擎）**：OpenJDK 27 在 `vmIntrinsics.hpp` 注册 438 项内建原语，由 `LibraryCallKit::try_to_inline()` 替换为定制 IR 或汇编桩。计数循环经 `SuperWord::SLP_extract()` 与 `VTransform` 打包为 16/32/64 B 向量指令，将 100 万 `float` 主循环压至 250,000 / 125,000 / 62,500 次迭代。JDK 26/27 引入两阶段动态别名检查并演进 JEP 537，但 `JDK-8369902` 提醒团队向量化正确性需经灰度对拍验证。

全文按结构、时序、成本、演进四维展开，覆盖逆优化帧重建、陷阱门槛与 Handshake、OSR 边界、Intrinsic/SuperWord 向量化、三起公开事故与 12 条 Runbook。

![推测优化用逆优化托底并演进至动态别名向量化](assets/08-deoptimization-osr-intrinsics/fig-01.svg)

| 章节 | 回答的线上问题 | 核心机制 | 首选工具 |
|---|---|---|---|
| 第 1 章 | C2 乐观假设怎样登记，单优化帧如何展开回多条解释帧 | `Dependencies::DepType`、`Uncommon Trap`、`ScopeDesc`、`realloc_objects`、`vframeArray` | `-XX:+TraceDeoptimization` / `-XX:+LogCompilation` |
| 第 2 章 | 逆优化风暴怎样击穿门槛致永久停编，CHA 失效如何波及活帧 | 四道陷阱/重编阈值、`too_many_recompiles`、`DeoptimizationScope`、Handshake | `-XX:+PrintCompilation` / JFR `jdk.Deoptimization` |
| 第 3 章 | 长循环未退出如何中途提速，为何 OSR 代码常弱于常规编译 | `LoopPredicate`、`OSR_migration_begin`/`end`、`load_interpreter_state`、非平衡锁 | `-XX:+PrintCompilation`（`%` 标记）/ `-XX:+TraceOnStackReplacement` |
| 第 4 章 | 438 项内建、自动 SIMD 与 Vector API 如何分工及跨架构对齐 | `vmIntrinsics.hpp`、`SuperWord::SLP_extract`、`VTransform` 动态别名检查、JEP 537 | `-XX:+PrintIntrinsics` / `CompileCommand=TraceAutoVectorization` |
| 第 5 章 | 停编断崖、跨线程逆优化与别名缺陷怎样酿成线上事故 | Comcast 37.46 倍 CPU、Lucene/Solr 跨线程退化、`JDK-8369902` 误滤 `NaN` | `jcmd` / `async-profiler` / JMH + `-prof perfasm` |
| 第 6 章 | 线上如何对逆优化、OSR 与 SIMD 宽度做 12 项闭环治理 | 停编巡检、阈值调优、共享段隔离、AVX-512 核查与单方法向量化止血 | `jcmd Compiler.*` / `-Xlog` / JFR |

---

## 第 1 章 · 结构：CHA 推测依赖、Uncommon Trap 编码与 `vframeArray` 帧重建

静态编译器面对封闭世界：虚函数表布局固定、冷分支无法随意剪除、栈帧也不用在运行中途交还解释器。Java 处于开放世界——运行期任意时刻 `ClassLoader.defineClass()` 都可能加载重写父类方法的新子类，接口在启动前半小时或许仅有唯一实现类，午夜任务却可能载入第二个实现类。HotSpot C2 既要跨虚调用做内联与逃逸分析，又要确保字节码语义丝毫不差，靠的是「乐观假设、预留退路、违背瞬间精确回退」的逆优化（Deoptimization）体系，由 `Dependencies`、`Uncommon Trap` 与 `ScopeDesc`/`vframeArray` 三件构件组成。

### 1.1 `Dependencies`：七类全局推测假设与类层次分析（CHA）

C2 在内联虚方法或省略终结器注册前，借类层次分析（Class Hierarchy Analysis，CHA）遍历当前已加载继承树。只要假设在当前类视图下成立，C2 就将其写入 `nmethod` 尾部的依赖区，省去热路径上的虚表分派与类型守卫。OpenJDK 27 在 `src/hotspot/share/code/dependencies.hpp` 中定义了 7 类依赖（`enum DepType`）[[5]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/code/dependencies.hpp)：

```cpp
// src/hotspot/share/code/dependencies.hpp:107-152 (OpenJDK 27)
enum DepType {
  undefined_dependency = -1,
  end_marker = 0,
  evol_method,                           // 1. 方法字节码未被 JVMTI redefine 演化替换
  leaf_type,                             // 2. 上下文类 CX 当前没有任何真子类
  abstract_with_unique_concrete_subtype, // 3. 抽象类 CX 仅有唯一具体子类 CC
  unique_concrete_method,                // 4. 在 CX 子树内方法 M1 是唯一具体实现
  unique_implementor,                    // 5. 接口 CX 当前仅有唯一具体实现类
  no_finalizable_subclasses,             // 6. 类 CX 及全部子类均无非空 finalize()
  call_site_target_value,                // 7. invokedynamic 的 CallSite.target 未变更
  TYPE_LIMIT
};
```

这 7 类依赖覆盖三类动态性：
- **继承树单态性（第 2–5 类）**：`leaf_type`、`abstract_with_unique_concrete_subtype`、`unique_concrete_method` 与 `unique_implementor` 允许 C2 将 `invokevirtual` / `invokeinterface` 去虚化为直接调用甚至内联。即便类与方法未加 `final` 或 `sealed`，只要进程内尚未加载第二实现，热路径就能享受静态绑定速度。
- **对象生命周期简化（第 6 类）**：`no_finalizable_subclasses` 确认构造返回路径无须向 `Finalizer` 队列注册对象，保持快速分配路径纯净。
- **动态改写与链接（第 1、7 类）**：`evol_method` 应对 JVMTI `RedefineClasses` 热替换；`call_site_target_value` 允许将 `MutableCallSite` / `VolatileCallSite` 当前目标方法句柄常量折叠进机器码，直到 `setTarget()` 改写时才失效对应 `nmethod`。

为堵住后台编译与业务线程并发加载新类的竞态窗口，HotSpot 在 `ciEnv::register_method()` 持 `Compile_lock` 安装 `nmethod` 前，会执行 `Dependencies::validate_dependencies()` 终审。只要任意一条依赖在编译期间已被打破，新生成的 `nmethod` 当场废弃而不对外发布。

### 1.2 `Uncommon Trap`：`DeoptReason`、`DeoptAction` 与补码打包

CHA 守住全局继承树边界，方法内部的数据分布假设（例如指针从未为 `null`、某条 `if` 分支从未命中、数组下标始终合法）则由 `Uncommon Trap`（罕见陷阱）托底[[20]](https://shipilev.net/jvm/anatomy-quarks/29-uncommon-traps/)。C2 读取 `MethodData`（MDO）剖析记录后，对零频冷分支干脆不生成机器码，只发射一条跳转至运行期桩 `Deoptimization::uncommon_trap` 的指令，并传入打包原因与动作的 32 位整数 `trap_request`。剪除冷分支既缩小热代码 iCache 占用、缩短编译耗时，又让异常构造路径上的引用逃逸不再阻断热路径的标量替换。

OpenJDK 27 在 `src/hotspot/share/runtime/deoptimization.hpp` 中定义了 28 个有效 `DeoptReason`（另含 `Reason_many = -1`）与 5 级 `DeoptAction`[[1]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/deoptimization.hpp)：

```cpp
// src/hotspot/share/runtime/deoptimization.hpp:72-128 (OpenJDK 27)
enum DeoptReason {
  Reason_many = -1,
  Reason_none = 0,
  // 前 7 类核心数据陷阱按字节码（per-BCI）记入 DataLayout::trap_bits
  Reason_null_check,               // 意外遇到 null 或除数为零
  Reason_null_assert,              // 意外遇到非 null
  Reason_range_check,              // 数组下标越界
  Reason_class_check,              // 实际对象类型违背单态内联假设
  Reason_array_check,              // aastore 协变数组存储类型失败
  Reason_intrinsic,                // Intrinsic 遇到非预期操作数
  Reason_bimorphic,                // 双态内联遇到第三种接收者类型
  // 谓词、自动向量化与控制流推测陷阱
  Reason_profile_predicate,        // 循环外提的剖析谓词失效
  Reason_auto_vectorization_check, // JDK 26/27 自动向量化运行时别名/对齐推测失败
  Reason_unloaded,                 // 常量池项指向未加载类
  Reason_uninitialized,            // 目标类尚未完成 <clinit>
  // 其余含 Reason_predicate、Reason_loop_limit_check、Reason_speculate_class_check、
  // Reason_unstable_if、Reason_unstable_fused_if、Reason_short_running_long_loop 等
  Reason_tenured = Reason_TRAP_HISTORY_LENGTH,
  Reason_LIMIT
};

enum DeoptAction {
  Action_none,                // 0: 仅退回解释执行当前调用，不失效 nmethod
  Action_maybe_recompile,     // 1: 保留旧码，择机重编
  Action_reinterpret,         // 2: 立即置 not_entrant，重置计数，退回解释器重剖析
  Action_make_not_entrant,    // 3: 立即置 not_entrant，无需重剖析直接触发重编
  Action_make_not_compilable, // 4: 立即失效且永久放弃 C2 编译该方法
  Action_LIMIT
};
```

`make_trap_request()`（`deoptimization.hpp:333-347`）用低 3 位存 `action`（`_action_bits = 3`）、高 5 位存 `reason`（`_reason_bits = 5`），在非常量池索引场景下通过按位取反 `~(((reason) << 3) + action)` 编成负数以区分正数常量池下标。例如 `Reason_null_check`（1）配 `Action_reinterpret`（2），无符号组合为 10，按位取反得 `-11`（复算见 `calc/08.py`）。

隐式空检查（Implicit Null Check）把 `Uncommon Trap` 与虚拟内存保护结合：C2 不在热循环插显式判空分支，直接解引用字段偏移；偶发 `null` 访问零页触发硬件 `SIGSEGV`，JVM 信号处理器核实触发 PC 命中 `implicit_exception_table` 后，将执行流重定向至 `Uncommon Trap` 桩交解释器抛出 `NullPointerException`，实现正常路径零分支开销[[21]](https://shipilev.net/jvm/anatomy-quarks/25-implicit-null-checks/)。

![七类 CHA 依赖与五级陷阱动作决定失效半径](assets/08-deoptimization-osr-intrinsics/fig-02.svg)

### 1.3 `ScopeDesc` 与 `vframeArray`：从单个优化帧展开多条解释帧与堆对象

模板解释器里每次方法调用占据独立物理栈帧；而在 C2 编译码中，4 层甚至 10 层热调用常被内联压入单个 64 B 物理栈帧，未逃逸对象连堆内存都未分配，字段被标量替换拆散驻留寄存器。当最内层方法踩中 `Uncommon Trap` 时，JVM 靠编译期附着在 `nmethod` 中的 `PcDesc` 与 `ScopeDesc` 字节流还原出完整的解释器现场（`src/hotspot/share/code/scopeDesc.hpp`）[[4]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/code/scopeDesc.hpp)。

每个可逆优化 PC 对应一条 `PcDesc`，指向按 `_sender_decode_offset` 从内向外串起的 `ScopeDesc` 链表，逐层记载字节码位点（`_method`、`_bci`、`_reexecute`、`_rethrow_exception`）、帧槽映射（`locals()`、`expressions()`、`monitors()` 精确标注各槽位于哪个寄存器、栈偏移或常量），以及虚拟对象池 `objects()`（记录所有被标量替换或向量拆箱的 `ObjectValue` 及其 `Klass*` 与字段来源）。

运行期帧重建分两段接力完成，位于 `src/hotspot/share/runtime/deoptimization.cpp` 与 `src/hotspot/share/runtime/vframeArray.cpp`[[2]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/deoptimization.cpp)[[3]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/vframeArray.cpp)：

```text
两段式逆优化栈帧重建（OpenJDK 27 deoptimization.cpp + vframeArray.cpp）：

[1 个 C2 物理帧 (64 B)] --(Uncommon Trap / 补丁返回 PC)--> deopt_blob
   v 阶段 1：fetch_unroll_info_helper() [允许 Safepoint 与堆分配]
     1. StackWatermarkSet::before_unwind() 配合并发 GC 栈水印屏障
     2. 沿 ScopeDesc 链构建 GrowableArray<compiledVFrame*>
     3. rematerialize_objects()：realloc_objects() 堆分配（含 VectorSupport）+ reassign_fields() 回填
     4. 进入 NoSafepointVerifier，restore_eliminated_locks() 恢复消除锁
     5. create_vframeArray() 抄录所有解释帧槽位并生成 UnrollBlock
   v [deopt_blob 汇编] 弹出旧 64 B 帧，按 UnrollBlock->_frame_sizes[] 开辟空解释帧
   v 阶段 2：unpack_frames() [JRT_LEAF，无 Safepoint]
     1. Continuation::notify_deopt() 更新虚拟线程栈块，临时清零 last_Java_sp 防 JFR 误扫
     2. vframeArray::unpack_to_stack() 逐层 unpack_on_stack() 写满解释帧并释放数组
   v
[4 个解释器栈帧 (576 B)] -> 从最内层 bci 恢复解释执行
```

两项运行期成本常在故障现场出人意料：
1. **重物质化可能引发 `OutOfMemoryError`**：若触发逆优化时 Java 堆已逼近耗尽，`realloc_objects()` 调用 `ik->allocate_instance()` 或 `VectorSupport::allocate_vector()` 失败会置 `realloc_failures = true`，抛出预分配的 `Universe::out_of_memory_error_realloc_objects()`，随后 `pop_frames_failed_reallocs()` 弹出无法重建的栈帧并清理 `ScopedValue` 绑定。高并发集体逆优化会把本不存在于堆上的临时标量对象瞬间实体化，带来突发分配脉冲。
2. **紧凑对象头压缩了堆重分配，但物理栈膨胀仍达数倍**：按 `calc/08.py` 中 `deopt_frame_unroll_and_remat_cost()` 复算，1 个 64 B C2 物理帧内联 4 层方法并标量替换 3 个对象（`Point2D` 含 2 个 `double` 共 16 B、`SliceView` 含 1 引用加 2 个 `int` 共 12 B、`int[8]` 含 4 B 长度加 32 B 数据），展开后每个模板解释器帧占 144 B（64 B 固定元数据 + 6 局部槽 48 B + 4 操作数栈槽 32 B），4 帧合计 576 B 线程栈（膨胀 9.0 倍）；3 个重物质化对象在 OpenJDK 27 默认 8 B 紧凑对象头（8 B 对齐）下分占 24 B、24 B、48 B 共 96 B，相比传统 12 B 对象头（32 + 24 + 48 = 104 B）单次展开省 8 B。深递归热点栈若同时展开上百内联帧，甚至可能击穿剩余线程栈抛 `StackOverflowError`。

![单优化帧经 ScopeDesc 展开为多解释帧与堆对象](assets/08-deoptimization-osr-intrinsics/fig-03.svg)

---

## 第 2 章 · 时序：四道陷阱门槛、永久停编风暴与 Handshake 批量失效

偶发一两次逆优化属于常态：方法退回解释器重新采样，C2 吸收新类型或新分支后重编即可稳定驻留。真正造成生产事故的是反复踩坑、失效、重编演变为永久停编，以及外部线程高频触发的跨线程批量栈帧退化。

### 2.1 `uncommon_trap_inner()` 与四道阈值：从提前退让到永久停编

线程踩中陷阱进入 `Deoptimization::uncommon_trap_inner()`（`deoptimization.cpp:1713-2145`）后，运行时持 `trap_mdo->extra_data_lock()` 更新 `MethodData` 陷阱历史，并按四道默认阈值裁决后续命运[[17]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/globals.hpp)：

| JVM 参数（OpenJDK 27 `globals.hpp`） | 默认值 | 生效位置 | 触发后的状态转移 |
|---|---:|---|---|
| `PerBytecodeTrapLimit` | 4 | `deoptimization.cpp:2035` | 同 BCI 复发且方法级同原因计数达 4，强制置 `make_not_entrant = true` |
| `PerMethodTrapLimit` | 100 | `deoptimization.cpp:2068` | 全方法同原因陷阱总计达 100，兜底强制 `make_not_entrant = true` |
| `PerBytecodeRecompilationCutoff` | 200 | `deoptimization.cpp:2110` | 单 BCI 重编溢出计数超 200，对其所属方法调用 `set_not_compilable()` |
| `PerMethodRecompilationCutoff` | 400 | `methodData.hpp:2396` | 方法总逆优化计数 `decompile_count` 超 400，永久取消 C2 编译资格 |

源码中藏有两处决定线上行为的隐蔽细节：

**细节一：per-BCI 槽仅用 1 bit 记录是否踩坑，多陷阱点会互相归咎。**
`query_update_method_data()`（`deoptimization.cpp:2149-2220`）为控制 MDO 体积，不在每个字节码槽位保存独立整数计数器，只在 `DataLayout::trap_state` 用位标记记录该 BCI 是否见过该 `DeoptReason` 及是否触发过重编，具体次数统一累加在方法级 `trap_mdo->trap_count(reason)` 中。正如源码注释所言，单 BCI 实际只有 `{0, 1, 方法总计数}` 三态。若一个复杂求值方法包含 10 个独立分支各自仅踩坑 2 次，方法总计数即达 20（远超 `PerBytecodeTrapLimit=4`），随后这 10 个点里任意一个再踩坑都会被算上全部 20 次历史，直接触发 `make_not_entrant` 并推高 `overflow_recompile_count()`。

**细节二：C2 在 `bc_cutoff=25` 与 `m_cutoff=201` 设有提前保守退让。**
为尽量阻止热点撞墙，C2 在生成陷阱前调用 `Compile::too_many_recompiles()`（`src/hotspot/share/opto/compile.cpp:4196-4230`）[[7]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/opto/compile.cpp)：

```cpp
// src/hotspot/share/opto/compile.cpp:4206-4215 (OpenJDK 27)
uint bc_cutoff = (uint) PerBytecodeRecompilationCutoff / 8;     // 默认 200 / 8 = 25
uint m_cutoff  = (uint) PerMethodRecompilationCutoff / 2 + 1;   // 默认 400 / 2 + 1 = 201
if ((per_bc_reason == Deoptimization::Reason_none
     || md->has_trap_at(bci, m, reason) != 0)
    && md->trap_recompiled_at(bci, m)
    && md->overflow_recompile_count() >= bc_cutoff) {
  return true; // 促使 C2 将该陷阱动作降格为 Action_none，避免无休止重编
}
```

单字节码溢出重编达 25 次或方法总逆优化达 201 次时，C2 尝试将该点陷阱降为 `Action_none`，保留现有 `nmethod` 仅让偶发调用退回解释器。但如果失效源来自 CHA 类加载反复破坏、多个新字节码点在数日内轮流踩坑，宿主方法的 `decompile_count` 仍会跨过 400 门槛，在 `MethodData::inc_decompile_count()`（`methodData.hpp:2394-2399`）中被永久标记不可 C2 编译[[6]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/oops/methodData.hpp)。当陷阱落在内联子方法内（`trap_method() != nm->method()`）突破 200 次时，`uncommon_trap_inner()` 会先拉黑该子方法并放过外层宿主；但宿主自身一过 400 便彻底跌回解释执行，吞吐下降 28–37 倍，直至进程重启才能恢复。

![陷阱计数跨越四道门槛触发降格或永久停编](assets/08-deoptimization-osr-intrinsics/fig-04.svg)

### 2.2 `DeoptimizationScope` 与 Handshake：类加载破坏 CHA 的无 STW 批量退化

动态类加载破坏 CHA 依赖、JVMTI 下断点或 `CallSite.setTarget()` 改写目标，则由外部线程发起批量被动逆优化。早期 HotSpot 依赖全局 Safepoint 冻结全部线程扫描栈帧，在百核服务里一次动态代理生成即可引发毫秒级 STW。OpenJDK 27 通过 `DeoptimizationScope` 与 Thread-Local Handshake 消除全局停顿（`deoptimization.cpp:122-223, 1020-1042`）[[2]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/deoptimization.cpp)：

```cpp
// src/hotspot/share/runtime/deoptimization.cpp:1020-1042 (OpenJDK 27)
class DeoptimizeMarkedHandshakeClosure : public HandshakeClosure {
 public:
  DeoptimizeMarkedHandshakeClosure() : HandshakeClosure("Deoptimize") {}
  void do_thread(Thread* thread) {
    JavaThread* jt = JavaThread::cast(thread);
    jt->deoptimize_marked_methods();
  }
};

void Deoptimization::deoptimize_all_marked() {
  ResourceMark rm;
  CodeCache::make_marked_nmethods_deoptimized(); // 先置 not_entrant 截断新调用

  DeoptimizeMarkedHandshakeClosure deopt;
  if (SafepointSynchronize::is_at_safepoint()) {
    Threads::java_threads_do(&deopt);
  } else {
    Handshake::execute(&deopt);                  // 逐线程异步补丁活栈返回 PC
  }
}
```

整条链路依靠三步配合兼顾并发安全与低延迟：
1. **代际合并（`_active_deopt_gen` / `_committed_deopt_gen`）**：多条类加载线程并发破坏不同依赖时，`DeoptimizationScope::mark()` 把受影响 `nmethod` 绑定到当前 `_active_deopt_gen`。若已有线程正在执行 Handshake，其余线程等待 `_committed_deopt_gen >= _required_gen` 即可合并提交，避免重复全线程扫描。
2. **先封入口再扫活栈**：`CodeCache::make_marked_nmethods_deoptimized()` 先把目标 `nmethod` 入口打补丁设为 `not_entrant`，立即阻断后续新调用进入旧码。
3. **懒逆优化（Lazy Deoptimization）**：`DeoptimizeMarkedHandshakeClosure` 不在回调里展开别线程栈帧，只扫描活栈并将命中失效 `nmethod` 的帧返回地址改指向 `deopt_blob`。业务线程跑完当前子调用执行 `ret` 返回旧帧那一刻，才自动落入 `deopt_blob` 由自己安全完成 `fetch_unroll_info_helper()` 与 `unpack_frames()`。

![类加载破坏 CHA 经 Handshake 批量逆优化活帧](assets/08-deoptimization-osr-intrinsics/fig-05.svg)

---

## 第 3 章 · 成本与边界：OSR 栈上替换如何接管长循环，又为何受限

常规 JIT 编译只能在方法下次被调用时从入口生效。如果一个批处理主循环或初始化方法只被调用一次、内部却迭代 1,000 万次，没有栈上替换（On-Stack Replacement，OSR）就会一直困在模板解释器里。OSR 在方法尚未退出、循环处于第 $`N`$ 次回边（backedge）的瞬间，摘下解释器栈帧并原位换成从循环头 `osr_bci` 切入的编译栈帧，让剩余迭代立即享受机器码。

### 3.1 `LoopPredicate` 触发阈值与 `OSR_migration_begin` 缓冲搬运

OpenJDK 27 分层编译下，OSR 触发判据位于 `CompilationPolicy` 的 `LoopPredicate`（`src/hotspot/share/compiler/compilationPolicy.cpp:264-302`）[[10]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/compiler/compilationPolicy.cpp)：
- **Tier 0 / Tier 2 → Tier 3 OSR**：回边计数 $`b \ge \text{Tier3BackEdgeThreshold} \times \text{scale}`$，默认 `Tier3BackEdgeThreshold=60,000`。
- **Tier 3 → Tier 4（C2）OSR**：回边计数 $`b \ge \text{Tier4BackEdgeThreshold} \times \text{scale}`$，默认 `Tier4BackEdgeThreshold=40,000`。
- **非分层对照**：关闭分层（`-XX:-TieredCompilation`）时，x86_64 定义 `OnStackReplacePercentage=140`，配合 `CompileThreshold=10,000` 与 `InterpreterProfilePercentage=33`，传统回边阈值为 $`10{,}000 \times (140 - 33) / 100 = 10{,}700`$（复算见 `calc/08.py`）。

在 `-XX:+PrintCompilation` 日志中，OSR 编译带 `%` 标识与目标回边偏移（如 `412   % 4  com.example.Scorer::scan @ 18`）。当 OSR `nmethod` 安装就绪，解释器在回边命中 `lookup_osr_nmethod_for()` 后即调用 `SharedRuntime::OSR_migration_begin()`（`src/hotspot/share/runtime/sharedRuntime.cpp:3249-3305`）搬运状态[[9]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/sharedRuntime.cpp)：

```cpp
// src/hotspot/share/runtime/sharedRuntime.cpp:3267-3293 (OpenJDK 27)
frame fr = current->last_frame();
assert(fr.is_interpreted_frame(), "");
assert(fr.interpreter_frame_expression_stack_size() == 0, "only handle empty stacks");

int active_monitor_count = 0;
for (BasicObjectLock *kptr = fr.interpreter_frame_monitor_end();
     kptr < fr.interpreter_frame_monitor_begin();
     kptr = fr.next_monitor_in_interpreter_frame(kptr)) {
  if (kptr->obj() != nullptr) active_monitor_count++;
}

Method* moop = fr.interpreter_frame_method();
int max_locals = moop->max_locals();
int buf_size_words = max_locals + active_monitor_count * BasicObjectLock::size();
intptr_t *buf = NEW_C_HEAP_ARRAY(intptr_t, buf_size_words, mtCode);

Copy::disjoint_words((HeapWord*)fr.interpreter_frame_local_at(max_locals - 1),
                     (HeapWord*)&buf[0],
                     max_locals);
```

搬运分四步：先在无 Safepoint 的 `JRT_LEAF` 窗口按 `(max_locals + active_monitor_count * 2) * 8` 字节分配 C-heap 缓冲 `osr_buf`（16 个局部槽加 2 把活跃锁需 20 字即 160 B，复算见 `calc/08.py`），将局部槽与活跃 `BasicObjectLock` 完整拷出；接着汇编桩弹出旧解释器栈帧，仅把 `osr_buf` 传给 OSR `nmethod`；随后 C2 在 `Parse::load_interpreter_state(Node* osr_buf)`（`src/hotspot/share/opto/parse1.cpp:183-345`）按活性位图只装入 `osr_bci` 存活局部槽与监视器（过滤死变量和 `Type::BOTTOM` 混态槽），并调 `SharedRuntime::OSR_migration_end(osr_buf)` 释放缓冲[[8]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/opto/parse1.cpp)；最后直接进入优化循环体。

![OSR 拷贝解释器局部槽位并在回边处切入编译码](assets/08-deoptimization-osr-intrinsics/fig-06.svg)

### 3.2 OSR 的四大硬性边界：为何生产热循环优先方法入口编译

OSR 能拯救冷启动长循环，却常在峰值吞吐上弱于常规入口编译。源码与上游修复划出四条硬边界：

1. **操作数栈非空或 `finally` 入口直接拒编**：`parse1.cpp:208-216` 检查到 `osr_bci` 处 `sp() != 0`（异常 `catch` 块、部分字节码增强探针留有栈上中间值）或 `osr_block->has_trap_at(osr_block->start())`（处于 `finally` 块）时，直接调用 `record_method_not_compilable("OSR starts with non-empty stack")` 放弃 OSR。
2. **迁入监视器被标记为非平衡锁**：`parse1.cpp:225-238` 对所有从 `osr_buf` 迁入的活跃锁因缺少同编译单元内的 `monitorenter`，只能对 `BoxLockNode` 调用 `set_coarsened()` 与 `set_unbalanced()`，使循环内锁消除、跨入口常量传播与循环外数组边界外提均受限。
3. **C1 拒绝内联已发生 C2 OSR 的被调方法**：`CompilationPolicy::should_not_inline()`（`compilationPolicy.cpp:1033-1041`）规定，C1（Tier 2/3）编译外层方法时若发现被调方法已有 C2 级 OSR 版本，主动跳过内联，避免把已在 C2 高速运转的循环拉回 C1 慢路径。
4. **栈底 OSR 帧与虚拟线程 `freeze`/`thaw` 的布局暗坑（`JDK-8325469`）**：常规编译帧在栈底元数据上方为栈传参预留 `num_stack_arg_slots` 槽位，而 OSR 帧直接从 `osr_buf` 读入参数并弹出解释帧，并未留出该空间。在 JDK 21–22 中，一旦虚拟线程最底帧触发 OSR 编译并在后续挂起执行 `Continuation` 冻结/解冻，`freeze_fast` / `thaw_slow` 误按常规帧假设读取栈参数槽便会越过 `stackChunk` 底部边界崩溃。OpenJDK 在 `JDK-8325469`（PR `#18637`，2024）于 `nmethod` 新增 `_num_stack_arg_slots` 按是否 OSR 区分初始化，方才修复该缺陷[[30]](https://github.com/openjdk/jdk/pull/18637)。

工程实践上，将超长循环拆成固定批次的子方法调用，既便于预热与 JMH 快速触发常规 Tier 4 入口编译，也能避开非平衡锁与 OSR 帧布局边界。

---

## 第 4 章 · 演进：438 项 Intrinsic、`SuperWord` 十步打包与动态别名 SIMD

当热路径稳定驻留 Tier 4 C2 且远离逆优化风暴后，释放单核极限吞吐的钥匙在于指令级数据并行（SIMD）与底层原语替换（Intrinsic）。OpenJDK 27 提供三条递进通路：`@IntrinsicCandidate` 内建、`SuperWord` 自动向量化与 JEP 537 Vector API。

### 4.1 438 项 `@IntrinsicCandidate` 与 `LibraryCallKit` 分发

高频原语（`System.arraycopy`、`Arrays.mismatch`、`StringUTF16.compress`、`CRC32`、`AES`/`SHA`/`ChaCha20`、`Math.fma`/`Math.sqrt`、`Unsafe.compareAndSet*`）涉及平台专用硬件指令（如 x86 `AES-NI`、`PCLMULQDQ`、`VPCOMPRESSB` 或 ARM `PMULL`/`AESD`），通用字节码优化难以比肩手写汇编。HotSpot 在 Java 侧以 `@IntrinsicCandidate` 标注候选方法，并在 `src/hotspot/share/classfile/vmIntrinsics.hpp` 的 `VM_INTRINSICS_DO` 宏表集中注册——经核对 OpenJDK 27（`jdk-27.0.1.1-ga`）源码，共有 438 项 `do_intrinsic(...)` 条目，分为两类[[11]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/classfile/vmIntrinsics.hpp)：
- **库内建（Library Intrinsics）**：C2 编译期由 `LibraryCallKit::try_to_inline()`（`src/hotspot/share/opto/library_call.cpp:223`）拦截字节码解析，直接替换为定制 Sea-of-Nodes IR 或调用 `StubGenerator` 启动期针对当前 CPU 动态生成的汇编桩[[12]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/opto/library_call.cpp)。
- **字节码内建（Bytecode Intrinsics）**：保留字节码语义但不替换汇编桩，由编译器施加特殊内联或延迟展开策略。

注解本身仅作契约校验（`-XX:+CheckIntrinsics`），实际替换取决于 `InlineNatives=true`、CPU 特性标志及是否被 `-XX:DisableIntrinsic=_<id>` 屏蔽。线上怀疑某平台汇编 Stub 异常时，通过 `DisableIntrinsic` 可精准退回纯 Java 实现止血。

### 4.2 `SuperWord::SLP_extract()` 十步打包与 JDK 26/27 动态别名检查

业务侧编写的数组运算、特征点积、列式过滤循环靠 C2 的 `SuperWord` 自动向量化引擎加速。其源自 2000 年 Larsen 与 Amarasinghe 的超字级并行（SLP）算法，在 JDK 21–27 经彻底重构演进为 `VLoop` → `VLoopAnalyzer` → `SuperWord` → `VTransform` 流水线（`src/hotspot/share/opto/superword.cpp:399-504`）[[13]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/opto/superword.cpp)。

C2 先将计数循环拆成 Pre-loop（对齐前缀）→ Main-loop（展开主循环）→ Post-loop（尾数标量）三段，再在展开后的 Main-loop 执行十步打包：

```cpp
// src/hotspot/share/opto/superword.cpp:469-504 (OpenJDK 27 主干)
bool SuperWord::SLP_extract() {
  assert(cl()->is_main_loop(), "SLP should only work on main loops");
  // 1-5. VLoopAnalyzer 前置：RPO、内存依赖图、深度、反向位宽传播与对齐基准
  create_adjacent_memop_pairs();                      // 6. 相邻访存配对建种
  if (_pairset.is_empty()) return false;
  extend_pairset_with_more_pairs_by_following_use_and_def(); // 7. 沿 use/def 扩展
  combine_pairs_to_longer_packs();                    // 8. 合并为 PackSet
  // 9. 拆分与过滤（边界、互依赖、2 的幂、对齐、后端实现与收益判定）
  split_packs_at_use_def_boundaries();
  split_packs_only_implemented_with_smaller_size();
  split_packs_to_break_mutual_dependence();
  filter_packs_for_power_of_2_size();
  filter_packs_for_mutual_independence();
  filter_packs_for_alignment();
  filter_packs_for_implemented();
  filter_packs_for_profitable();
  return do_vtransform();                             // 10. VTransform 调度与推测检查
}
```

其中两项机制直接决定现代 Java 循环能否成功向量化：
1. **反向位宽传播**：`javac` 将 `byte`/`short`/`char` 算术统一提升为 32 位 `int` 再截断回存。`VLoopAnalyzer` 从最终的 `StoreB`/`StoreS` 反向传播有效位宽，确认高位截断无害后压缩回 8/16 位通道，让单条 AVX2 寄存器可装 32 个 `byte` 或 16 个 `short` 而非 8 个 `int`。
2. **JDK 26/27 两阶段动态别名检查（`UseAutoVectorizationSpeculativeAliasingChecks`）**：JDK 25 及之前，只要方法接收两个同类型数组或 `MemorySegment`，C2 无法静态证明内存区间不重叠（Aliasing），而向量化需把多轮 Load 重排至 Store 之前，只能保守放弃向量化[[22]](https://eme64.github.io/blog/2026/01/14/Aliasing.html)[[28]](https://github.com/openjdk/jdk/pull/24278)。OpenJDK 26 经 `JDK-8324751`（PR `#24278`）引入并在 OpenJDK 27 默认开启 `UseAutoVectorizationPredicate=true` 与 `UseAutoVectorizationSpeculativeAliasingChecks=true`（`c2_globals.hpp:385-391`），于 `VTransform::add_speculative_check()`（`src/hotspot/share/opto/vtransform.cpp:602-640`）实现两阶段策略[[14]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/opto/vtransform.cpp)：首阶段插入运行时无重叠谓词，仅编译一条向量主循环以节省编译时间与 CodeCache，偶遇重叠则触发 `Reason_auto_vectorization_check` 逆优化；重编进入第二阶段后自动切为 `LoopMultiversioning`，同时生成向量 `fast_loop` 与标量 `slow_loop`，此后无论是否重叠都零逆优化运行。

微架构侧的存储到加载转发（Store-to-Load Forwarding，STLF）同样纳入代价模型：正如 Emanuel Peter 对 `JDK-8334431` 的剖析，循环携带非 2 的幂次写读偏移时，宽向量写与部分重叠读会触发 CPU STLF 停顿反令向量码慢于标量[[23]](https://eme64.github.io/blog/2024/06/24/Auto-Vectorization-and-Store-to-Load-Forwarding.html)。OpenJDK 27 在 `vtransform.cpp:645` 内置 `VTransformGraph::has_store_to_load_forwarding_failure()` 主动拦下危险偏移。

![SuperWord 十步打包借动态别名检查解锁向量化](assets/08-deoptimization-osr-intrinsics/fig-07.svg)

### 4.3 跨架构向量宽度、对齐覆写与 JEP 537 Vector API

同一份字节码在不同芯片上的 SIMD 宽度由启动期 `VM_Version` 探测决定（`vm_version_x86.cpp` 与 `vm_version_aarch64.cpp`）[[15]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/cpu/x86/vm_version_x86.cpp)[[16]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/cpu/aarch64/vm_version_aarch64.cpp)。下表结合 `calc/08.py` 对 100 万元素 `float[]` 主循环的复算，列出主流服务端 ISA 参数：

| 平台与指令集 | 关键参数（OpenJDK 27） | `MaxVectorSize` | `byte`/`short`/`int,float`/`long,double` 通道数 | 100 万 `float` 主循环迭代 | `AlignVector` 默认行为 |
|---|---|---:|---|---:|---|
| x86_64 SSE2 | `UseAVX=0` | 16 B（XMM） | 16 / 8 / 4 / 2 | 250,000（4 倍压缩） | `!UseUnalignedLoadStores`（现代核 `false`） |
| x86_64 AVX2 | `UseAVX=2` | 32 B（YMM） | 32 / 16 / 8 / 4 | 125,000（8 倍压缩） | `!UseUnalignedLoadStores`（现代核 `false`） |
| x86_64 AVX-512 | `UseAVX=3`（默认上限） | 64 B（ZMM） | 64 / 32 / 16 / 8 | 62,500（16 倍压缩） | `!UseUnalignedLoadStores`（现代核 `false`） |
| AArch64 NEON | `UseSVE=0` | 16 B（V 寄存器） | 16 / 8 / 4 / 2 | 250,000（4 倍压缩） | `AvoidUnalignedAccesses`（视微架构） |
| AArch64 SVE/SVE2 | `UseSVE=1` 或 `2` | 按硬件 VL（如 32 B） | 32 / 16 / 8 / 4（256-bit） | 125,000（256-bit） | `AvoidUnalignedAccesses`（视微架构） |

两处平台覆写常被误读：
- **AVX-512 的 `AVX3Threshold=4096` 与 `CopyAVX3Threshold`**：早期 Intel Skylake-X / Cascade Lake 执行 64 B ZMM 指令易触发降频，因此 `globals_x86.hpp` 将 `AVX3Threshold` 设为 4,096 B（1,024 个 `float`），短拷贝退回 32 B YMM；而在支持 `serialize` 指令的新一代 Intel 服务器核（Ice Lake / Sapphire Rapids 及之后）与原生 512 位通路的 AMD Zen 4/5 服务器核上，`vm_version_x86.cpp:1879-1886` 自动将 `CopyAVX3Threshold` 设为 0，全面放开 64 B 拷贝。
- **`AlignVector` 启动覆写**：虽然 `c2_globals.hpp:120` 声明 `AlignVector=true`，但在现代 x86_64（`vm_version_x86.cpp:1737`）与多数支持非对齐访存的 AArch64 核心（`vm_version_aarch64.cpp:653`）上均会覆写为 `false`，仅老核或显式开启 `-XX:+AlignVector` 时才按严格对齐过滤 Pack。

对于含掩码分支、水平归约、`VectorShuffle` 或超越函数的复杂算子（如向量检索 HNSW 距离计算、列式解码），OpenJDK 持续迭代 Vector API：JDK 25 的 JEP 508（第十轮孵化）改由 FFM API 链接原生向量数学库、打通 `VectorShuffle` 与 `MemorySegment` 并支持 x64 `Float16` 自动向量化[[19]](https://openjdk.org/jeps/508)；OpenJDK 27 的 JEP 537（第十二轮孵化）进一步将 ARM 与 RISC-V 向量数学库 SLEEF 从 3.6.1 升至 3.9.0，静待 Project Valhalla 值类型就绪后转正[[18]](https://openjdk.org/jeps/537)。在值类型落地前，`FloatVector`/`IntVector` 在语义上仍属引用对象，依赖 C2 拆箱驻留向量寄存器；一旦对象逃逸或循环踩中 `Uncommon Trap`，便会触发 `VectorSupport::allocate_vector()` 重装箱回堆，抵消向量化收益。

![按算法形态在自动向量化内建与向量 API 间选型](assets/08-deoptimization-osr-intrinsics/fig-08.svg)

---

## 第 5 章 · 典型故障与公开事故：停编风暴、跨线程逆优化与向量化误编

逆优化门槛、Handshake 批量退化与 SuperWord 动态别名检查三项机制，均在真实生产集群或上游 OpenJDK 演进中暴露过典型故障。以下三起公开事故核对自一手工程复盘、Issue 与 OpenJDK PR，末节再以一组 64 核示意算例量化容量冲击。

![三起公开事故暴露停编风暴与别名向量化误编边界](assets/08-deoptimization-osr-intrinsics/fig-09.svg)

### 5.1 【公开事故】Comcast Trino 集群：`PerMethodRecompilationCutoff=400` 触发永久停编与 37.46 倍 CPU 断崖（2021）

2021 年 10 月，Comcast 与 Starburst 公开了 Comcast 大规模 Trino 集群的线上慢查询复盘[[24]](https://trino.io/blog/2021/10/06/jvm-issues-at-comcast.html)。原本数分钟跑完的夜间报表查询，仅多加一条过滤条件 `a.c2 = '4 (Success)'` 后即在长达 6 小时内几无进展。团队先用多轮裸表扫描排除 HDFS 瓶颈，再借 `EXPLAIN ANALYZE` 锁定故障集中在 `Scan/Filter/Project` 算子：
- **正常基线查询**：扫描 17,434,967,615 行（357.47 GB），消耗 2.39 小时 CPU、4.47 小时调度时间，等效 CPU 扫描吞吐 149.57 GB/CPU·h（`calc/08.py` 复算）。
- **加谓词故障查询**：扫描 17,052,985,227 行（413.98 GB），CPU 消耗增至 3.73 天（89.52 小时）、调度时间达 48.01 天，等效吞吐降至 4.62 GB/CPU·h——总 CPU 放大 37.46 倍，单位数据吞吐下降 32.34 倍。

单机 `jstack` 与 JFR 剖析最初未显异常，直到对比 Web UI 中所有 Worker 任务耗时才露出端倪：同一阶段完全相同的算子任务，部分 Worker 只用几分钟 CPU，另一些 Worker 却消耗高达 2 小时，差距约 30 倍，且重跑时慢节点随机漂移——这正是部分节点热点退回解释执行的典型指纹。

经与 Starburst 工程师 Piotr Findeisen 会诊定位根因：Trino 算子在多态谓词与数据分布切换下反复触发逆优化与重编，击穿了 HotSpot 默认的 `PerMethodRecompilationCutoff=400` 与 `PerBytecodeRecompilationCutoff=200` 门槛，被 `inc_decompile_count()` 永久标为不可编译。在 `jvm.config` 中追加 `-XX:PerMethodRecompilationCutoff=10000 -XX:PerBytecodeRecompilationCutoff=10000`（该配置自 Trino 348 起成为默认值，同时将 C2 提前退让线推高至 1,250 / 5,001）后，同一条 176 亿行查询墙钟耗时降至 4 分 51 秒（291 秒），CPU 回落至 3.22 小时，较 89.52 小时减少 96.40%。

### 5.2 【公开事故】Apache Lucene / Solr 与 DaCapo `lusearch`：共享 `Arena.close()` 引发跨线程逆优化风暴（2024）

2024 年 3–7 月，Aleksey Shipilëv 在 DaCapo 23.11 基准 `lusearch`（基于 Apache Lucene）上报告了一起跨 JDK 版本退化（`dacapobench#264`）：在 AWS Graviton 3 节点上，JDK 17 耗时 1,584 ms，升级 JDK 21 后增至 2,446 ms（增耗 +862 ms、慢 54.42%），JDK 22+0 仍达 2,455 ms；JDK 22+1 虽回落至 1,527 ms（较 JDK 21 快 37.57%），但这并非 JVM 修复，而是因 JDK 22+1 变更版本号使 DaCapo 23.11 内置的 Lucene 9.7.0 回退到旧版 `ByteBufferIndexInput`，换用启用 JDK 22 `MemorySegment` 支持的 Lucene 9.10 后该退化在 JDK 22 上照常复现[[26]](https://github.com/dacapobench/dacapobench/issues/264)。

Apache Lucene 维护者 Chris Hegarty 与 Uwe Schindler 在 `apache/lucene#13325` 中跟进调查，并在 Apache Solr 真实集群复现了同类影响：单 JVM 承载约 1,000 个近实时（NRT）Solr Core、每秒持续软提交重开 `IndexReader` 时，线上查询速度慢至约 3 倍[[25]](https://github.com/apache/lucene/issues/13325)。

根因源于 FFM 共享内存段（`Arena.ofShared()`）关闭协议与逆优化的耦合：为保证多线程无锁读取 mmap 索引时遇到另一线程调用 `Arena.close()` 不致 `SIGSEGV`，HotSpot 在关闭共享 `Arena` 时向全进程所有 Java 线程发起 Thread-Local Handshake；早期实现受 `JDK-8290892` 限制，Handshake 回调无法在不拆开优化帧的前提下判定线程是否正在访问目标段，于是对所有并发线程的栈顶帧执行一次逆优化展开——即便这些线程读取的是完全无关的索引文件。每秒数百次关闭校验和 `IndexInput` 或 NRT 段时，查询线程刚回到编译态便被频繁弹出解释帧。

最终上下游协同化解：OpenJDK 在 `JDK-8335480`（PR `#20158`，Jorn Vernee，2024）中将逆优化收窄到「未位于 `@Scoped` 方法内但处于含作用域访问的编译帧内部」的线程，消除无关线程的冗余逆优化展开（但关闭共享 `Arena` 本身的全线程 Handshake 同步开销仍在，作者实测即便完全关闭逆优化仍无法单独化解高并发关闭瓶颈）[[27]](https://github.com/openjdk/jdk/pull/20158)；Lucene 侧则对单线程一次性读取（如校验和 `READ_ONCE`）改用零 Handshake 成本的 `Arena.ofConfined()`，并按段文件分组复用共享 `Arena` 以降低 `close()` 频次。

### 5.3 【公开事故】OpenJDK HotSpot C2 SuperWord（`JDK-8369902`）：动态别名指针化简误滤 `NaN` 致静默错算（2025）

自动向量化若出现别名证明缺陷，不会抛出异常，而会在生产计算中静默输出错误结果。2025 年 10 月，OpenJDK 合入 JDK 26 动态别名运行时检查（`JDK-8324751`，PR `#24278`）后，JavaFuzzer 与 ARM32 回归测试（含 `BigInteger::implMultiplyToLen`）捕获到隐蔽缺陷 `JDK-8369902`（PR `#27848`，Emanuel Peter，2025）[[29]](https://github.com/openjdk/jdk/pull/27848)。

动态别名分析要求 `MemPointerParser::parse()` 将访存地址分解为线性多项式 `base + con + sum(scale_i * var_i)`，据此在循环前构造区间无重叠检查。因 64 位整数运算可能溢出，解析器用哨兵 `NaN` 表示无法安全建模，后续 `MemPointer::make` 见到 `NaN` 便退化为平凡指针放弃向量化。然而在 `MemPointerParser::canonicalize_raw_summands()` 过滤零系数项时，代码注释写明滤除零值，实现却误将 `is_zero()` 写成了 `is_NaN()`：
- 当真实系数为零的抵消项未被滤除，ARM32 下游 `MemPointerSummand` 构造函数触发 `assert(!_scale.is_zero())` 崩溃。
- 当 IGVN 常量优化（如取模 `%` 化简生成的长整型魔数）或大偏移 `MemorySegment` 访问使某偏移项 `scaleL` 溢出为 `NaN` 时，错误过滤器静悄悄删掉了该项。C2 拿着缺失关键偏移项的残缺地址构造出错误的运行时别名检查，放行了本存在重叠的访存重排，使向量化循环在零报错下算出错误结果。

PR `#27848` 将该条件修正为过滤零缩放项并补充了 `TestDoNotFilterNaNSummands` 与 `MemorySegment` 回归测试。生产环境升级大版本 JDK 启用新向量化特性时，配合流量灰度校验和对拍，并在怀疑单方法误编时以 `-XX:CompileCommand=option,<cls>::<m>,bool,UseSuperWord,false` 精准关闭单方法自动向量化，可在不伤及全局吞吐的前提下快速隔离止血。

### 5.4 【示意】64 核高频风控评分服务：从 AVX2 满速向量化跌落至永久停编解释态的容量断崖

以下为按机制构造的示意场景，数字为算例（复算见 `calc/08.py` 的 `incident_recalculations()`），用于量化展示向量化回退与永久停编叠加时的容量断崖。

假设某 64 vCPU 实时风控节点承载 80,000 QPS，按 70% CPU 预算分配给核心特征点积循环（每请求扫描 16,384 个 `float`，64 KiB 驻留 L1/L2 缓存）。同一段循环在三种 JIT 状态下的算力对照如下：

| 运行状态 | 单请求核心循环耗时 | 64 vCPU 节点上限（70% 预算） | 支撑 80,000 QPS 所需核数 | 相对 AVX2 耗时倍数 |
|---|---:|---:|---:|---:|
| Tier 4 C2 + AVX2（8 通道，实效 5.6 倍） | 7.5 μs | 5,973,333 QPS | 0.86 核 | 1.0x |
| Tier 4 C2 标量（别名障碍或关 SuperWord） | 42.0 μs | 1,066,667 QPS | 4.80 核 | 5.6x |
| 逆优化破 400 次 → 永久停编退回 Tier 0 解释 | 1,176.0 μs | 38,095 QPS | 134.40 核 | 156.8x |

算例暴露两级断崖：若代码改动令两个独立 `float[]` 变成同一缓冲区的重叠切片且在旧版 JDK 下退回标量，核数需求从 0.86 核涨至 4.80 核（5.6 倍），容易在 64 核均值监控里被掩盖；若热更新规则类同时引发 `Reason_class_check` 与 `Reason_unstable_if` 逆优化风暴并在凌晨撞破 400 次停编上限，单请求耗时跃升至 1,176.0 μs（较标量慢 28 倍，较 AVX2 慢 156.8 倍），80,000 QPS 需 134.40 核，64 核节点极限跌至 38,095 QPS，请求队列在数秒内打满，而 GC、堆水位与磁盘指标仍显示正常。

---

## 第 6 章 · Runbook：逆优化、OSR 与向量化生产治理清单

以下 12 条检查项基于 OpenJDK 27 标配诊断命令，覆盖停编巡检、陷阱监控、OSR 验证与 SIMD 治理。

- [ ] **检查项 1（巡检永久停编 `made not compilable`）**：开启 `-Xlog:jit+compilation=debug` 或比对 `jcmd <pid> Compiler.codelist` 与 `-XX:+PrintCompilation`；量化阈值：热路径 `made not compilable` 为 0；处置：录 JFR `jdk.Deoptimization` 定位高频 `DeoptReason` 与 BCI，治理多态或分支抖动。
- [ ] **检查项 2（监控稳态逆优化速率与分布）**：执行 `jcmd <pid> JFR.start name=deopt settings=profile duration=60s filename=/tmp/deopt.jfr` 并用 `jfr print --events jdk.Deoptimization /tmp/deopt.jfr` 按 `reason`/`action`/`method` 聚合；量化阈值：稳态单节点持续超 10 次/秒或单方法 1 分钟超 20 次；处置：按 `unstable_if`（补预热）、`class_check`/`bimorphic`（去多态）或 `auto_vectorization_check`（隔重叠切片）分治。
- [ ] **检查项 3（评估动态代码负载停编上限）**：用 `jcmd <pid> VM.flags` 核查 `PerMethodRecompilationCutoff`（默认 400）与 `PerBytecodeRecompilationCutoff`（默认 200）；量化阈值：SQL/脚本引擎热点 `decompile_count` 逼近 200；处置：调至 10000，并同步核查 `ReservedCodeCacheSize` 余量防碎片耗尽。
- [ ] **检查项 4（治理空指针与越界隐式陷阱）**：在 JFR `jdk.Deoptimization` 过滤 `reason=null_check` 与 `range_check`；量化阈值：单热方法每分钟超 5 次；处置：移除用 `try-catch(NullPointerException)` 或 `IndexOutOfBoundsException` 充当正常分支的写法，改为显式判空校验。
- [ ] **检查项 5（排查共享 `Arena` 关闭引发 Handshake 抖动）**：高并发 mmap/FFM 服务开 `-Xlog:handshake=info` 并结合 `async-profiler` 检查 `Deoptimization::deoptimize` 占比；量化阈值：共享 `Arena.close()` 超 50 次/秒且无关读线程现延迟毛刺；处置：升级含 `JDK-8335480` 修复的 JDK 24–27，短期读改用 `Arena.ofConfined()`，长文件按段复用共享 `Arena`。
- [ ] **检查项 6（审计稳态动态类加载引发 CHA 失效）**：对齐采集 `-Xlog:class+load=info` 与 `-Xlog:jit+compilation=info`；量化阈值：稳态每分钟新定义类超 10 个并伴 `made not entrant` 尖峰；处置：缓存动态代理类与 `MethodHandle`/`CallSite`，对稳定叶子实现类加 `final` 或 `sealed`。
- [ ] **检查项 7（识别滞留 OSR 态的慢热循环）**：检索 `-XX:+PrintCompilation` 中 `%` 标记热点并配 `async-profiler` 核对；量化阈值：上线 10 分钟后仍无常规 Tier 4 入口编译或吞吐低于短批压测 15% 以上；处置：将超长循环拆成每批 4,096–16,384 元素的子方法调用，解除非平衡锁限制。
- [ ] **检查项 8（防范 OSR 拒编与虚拟线程栈底冲突）**：检索 `-XX:+LogCompilation` 中的 `OSR starts with non-empty stack` 并核对已含 `JDK-8325469` 修复；量化阈值：核心计算类 OSR 拒编为 0；处置：将受 APM 探针插桩破坏栈深的计算类加入排除清单，避免虚拟线程最底帧运行无限循环。
- [ ] **检查项 9（核对关键平台 Intrinsic 命中率）**：预发环境对加解密、压缩、数组/字符串热点开 `-XX:+UnlockDiagnosticVMOptions -XX:+PrintIntrinsics`；量化阈值：`arraycopy`/`Arrays.mismatch`/`AES`/`SHA`/`CRC32` 命中率 100%；处置：排查是否误配 `-XX:-InlineNatives`、`-XX:DisableIntrinsic` 或容器屏蔽了 AVX2/AES-NI。
- [ ] **检查项 10（验证 C2 SuperWord 生成 SIMD 指令）**：测试环境启用 `-XX:+UnlockDiagnosticVMOptions -XX:CompileCommand=TraceAutoVectorization,*MyKernel::dot,ALL` 或 `-XX:+PrintAssembly`；量化阈值：计数循环生成 `vaddps`/`vpaddd`（x86）或 `fadd.4s`/`add.4s`（AArch64）且无 `failed: aliasing`；处置：保持 `int` 步长 1 计数、拆分依赖环并在 JDK 26/27 验证动态别名检查。
- [ ] **检查项 11（核查混布集群 `MaxVectorSize` 与 AVX-512 降频）**：各机型执行 `java -XX:+PrintFlagsFinal -version | grep -E "MaxVectorSize|UseAVX|AVX3Threshold|CopyAVX3Threshold|UseSVE|AlignVector"`；量化阈值：同池机型 `MaxVectorSize` 差超 2 倍或 Skylake-X 老核 P99 抬升超 15%；处置：在老代 Intel 池对比 `-XX:UseAVX=2` P99，分发 AOT Cache 按共同指令集基线分组。
- [ ] **检查项 12（建立向量化误编灰度对拍与单方法止血预案）**：升级大版本 JDK 或切架构时在流量回放灰度比对输出校验和；量化阈值：不一致率为 0（浮点结合律误差除外）；处置：怀疑单方法误编即下发 `-XX:CompileCommand=option,<cls>::<m>,bool,UseSuperWord,false` 或 `-XX:DisableIntrinsic=_<id>` 隔离止血，保留 JFR 与 `LogCompilation` 报上游。

---

## 延伸阅读

- **本书相邻篇**：
  - [JVM-06｜解释执行与分层 JIT｜分层编译五级状态机、MethodData 剖析与 CodeCache 治理](./06-tiered-compilation-c1-profiling.md)：衔接 MDO 槽布局、`LoopPredicate` 背压与 `not_entrant` 回收。
  - [JVM-07｜解释执行与分层 JIT｜C2 Sea-of-Nodes IR、内联决策、逃逸分析与标量替换](./07-c2-sea-of-nodes-escape-analysis.md)：前序拆解内联预算、逃逸分析与标量替换。
  - [JVM-12｜内存模型、锁与虚拟线程｜Virtual Threads、Continuation 冻结/解冻与 synchronized 无 Pinning 演进](./12-virtual-threads-continuations-pinning.md)：延伸阅读 `stackChunkOop` 与 OSR 帧布局交互（`JDK-8325469`）。
  - [JVM-13｜内存布局、Safepoint 与垃圾回收｜TLAB 指针碰撞、TTSP 停顿根因与线程局部 Handshake](./13-tlab-allocation-safepoint-handshake.md)：拆解 `DeoptimizeMarkedHandshakeClosure` 依赖的 Handshake 轮询页机制。
- **兄弟书在线阅读**：
  - [Python 源码长卷](https://zyaochen.github.io/python-source-scroll/)：对照 CPython 3.15.3 PEP 659 特化解释器与微操作去优化。
  - [SRE-Runtime](https://zyaochen.github.io/sre-runtime/)：多语言进程编译退化与运行时治理。
  - [SRE-System](https://zyaochen.github.io/sre-system/)：从 CPU 微架构深入理解 iCache、STLF 与 AVX-512 降频。

---

## 参考文献

[1] OpenJDK. HotSpot `deoptimization.hpp` (OpenJDK 27 `jdk-27.0.1.1-ga`) (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/deoptimization.hpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/deoptimization.hpp)

[2] OpenJDK. HotSpot `deoptimization.cpp` (OpenJDK 27 `jdk-27.0.1.1-ga`) (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/deoptimization.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/deoptimization.cpp)

[3] OpenJDK. HotSpot `vframeArray.cpp` (OpenJDK 27 `jdk-27.0.1.1-ga`) (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/vframeArray.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/vframeArray.cpp)

[4] OpenJDK. HotSpot `scopeDesc.hpp` (OpenJDK 27 `jdk-27.0.1.1-ga`) (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/code/scopeDesc.hpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/code/scopeDesc.hpp)

[5] OpenJDK. HotSpot `dependencies.hpp` (OpenJDK 27 `jdk-27.0.1.1-ga`) (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/code/dependencies.hpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/code/dependencies.hpp)

[6] OpenJDK. HotSpot `methodData.hpp` (OpenJDK 27 `jdk-27.0.1.1-ga`) (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/oops/methodData.hpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/oops/methodData.hpp)

[7] OpenJDK. HotSpot `compile.cpp` (OpenJDK 27 `jdk-27.0.1.1-ga`) (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/opto/compile.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/opto/compile.cpp)

[8] OpenJDK. HotSpot `parse1.cpp` (OpenJDK 27 `jdk-27.0.1.1-ga`) (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/opto/parse1.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/opto/parse1.cpp)

[9] OpenJDK. HotSpot `sharedRuntime.cpp` (OpenJDK 27 `jdk-27.0.1.1-ga`) (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/sharedRuntime.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/sharedRuntime.cpp)

[10] OpenJDK. HotSpot `compilationPolicy.cpp` (OpenJDK 27 `jdk-27.0.1.1-ga`) (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/compiler/compilationPolicy.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/compiler/compilationPolicy.cpp)

[11] OpenJDK. HotSpot `vmIntrinsics.hpp` (OpenJDK 27 `jdk-27.0.1.1-ga`) (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/classfile/vmIntrinsics.hpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/classfile/vmIntrinsics.hpp)

[12] OpenJDK. HotSpot `library_call.cpp` (OpenJDK 27 `jdk-27.0.1.1-ga`) (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/opto/library_call.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/opto/library_call.cpp)

[13] OpenJDK. HotSpot `superword.cpp` (OpenJDK 27 `jdk-27.0.1.1-ga`) (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/opto/superword.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/opto/superword.cpp)

[14] OpenJDK. HotSpot `vtransform.cpp` (OpenJDK 27 `jdk-27.0.1.1-ga`) (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/opto/vtransform.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/opto/vtransform.cpp)

[15] OpenJDK. HotSpot `vm_version_x86.cpp` (OpenJDK 27 `jdk-27.0.1.1-ga`) (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/cpu/x86/vm_version_x86.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/cpu/x86/vm_version_x86.cpp)

[16] OpenJDK. HotSpot `vm_version_aarch64.cpp` (OpenJDK 27 `jdk-27.0.1.1-ga`) (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/cpu/aarch64/vm_version_aarch64.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/cpu/aarch64/vm_version_aarch64.cpp)

[17] OpenJDK. HotSpot `globals.hpp` (OpenJDK 27 `jdk-27.0.1.1-ga`) (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/globals.hpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/globals.hpp)

[18] Xueming Shen, OpenJDK. JEP 537: Vector API (Twelfth Incubator, JDK 27) (2026) [https://openjdk.org/jeps/537](https://openjdk.org/jeps/537)

[19] Ian Graves, OpenJDK. JEP 508: Vector API (Tenth Incubator, JDK 25) (2025) [https://openjdk.org/jeps/508](https://openjdk.org/jeps/508)

[20] Aleksey Shipilëv. JVM Anatomy Quark #29: Uncommon Traps (2021) [https://shipilev.net/jvm/anatomy-quarks/29-uncommon-traps/](https://shipilev.net/jvm/anatomy-quarks/29-uncommon-traps/)

[21] Aleksey Shipilëv. JVM Anatomy Quark #25: Implicit Null Checks (2020) [https://shipilev.net/jvm/anatomy-quarks/25-implicit-null-checks/](https://shipilev.net/jvm/anatomy-quarks/25-implicit-null-checks/)

[22] Emanuel Peter. JDK26: Auto Vectorization and Aliasing (2026) [https://eme64.github.io/blog/2026/01/14/Aliasing.html](https://eme64.github.io/blog/2026/01/14/Aliasing.html)

[23] Emanuel Peter. Auto-Vectorization and Store-to-Load-Forwarding (2024) [https://eme64.github.io/blog/2024/06/24/Auto-Vectorization-and-Store-to-Load-Forwarding.html](https://eme64.github.io/blog/2024/06/24/Auto-Vectorization-and-Store-to-Load-Forwarding.html)

[24] Sajumon Joseph et al., Comcast & Starburst. JVM challenges in production (2021) [https://trino.io/blog/2021/10/06/jvm-issues-at-comcast.html](https://trino.io/blog/2021/10/06/jvm-issues-at-comcast.html)

[25] Chris Hegarty & Uwe Schindler, Apache Lucene. Issue #13325: MemorySegmentIndexInput deoptimizations on concurrent close (2024) [https://github.com/apache/lucene/issues/13325](https://github.com/apache/lucene/issues/13325)

[26] Aleksey Shipilëv, DaCapo Benchmark. Issue #264: JDK 21, lusearch, and Lucene regression (2024) [https://github.com/dacapobench/dacapobench/issues/264](https://github.com/dacapobench/dacapobench/issues/264)

[27] Jorn Vernee, OpenJDK. PR #20158 (JDK-8335480): Only deoptimize threads if needed when closing shared arena (2024) [https://github.com/openjdk/jdk/pull/20158](https://github.com/openjdk/jdk/pull/20158)

[28] Emanuel Peter, OpenJDK. PR #24278 (JDK-8324751): C2 SuperWord: Aliasing Analysis runtime check (2025) [https://github.com/openjdk/jdk/pull/24278](https://github.com/openjdk/jdk/pull/24278)

[29] Emanuel Peter, OpenJDK. PR #27848 (JDK-8369902): C2 SuperWord: wrong result filtering NaN instead of zero (2025) [https://github.com/openjdk/jdk/pull/27848](https://github.com/openjdk/jdk/pull/27848)

[30] Patricio Chilano Mateo, OpenJDK. PR #18637 (JDK-8325469): Freeze/Thaw code can crash in the presence of OSR frames (2024) [https://github.com/openjdk/jdk/pull/18637](https://github.com/openjdk/jdk/pull/18637)

---

上一篇：[JVM-07｜解释执行与分层 JIT｜C2 Sea-of-Nodes IR、内联决策、逃逸分析与标量替换](./07-c2-sea-of-nodes-escape-analysis.md) · [目录](./README.md) · 下一篇：[JVM-09｜内存模型、锁与虚拟线程｜Java 内存模型 JMM、volatile 屏障、VarHandle 与伪共享](./09-jmm-happens-before-volatile-varhandle.md)
