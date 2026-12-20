# JVM-07｜解释执行与分层 JIT｜C2 Sea-of-Nodes IR、内联决策、逃逸分析与标量替换

> **一句话**：HotSpot C2 弃用传统基本块控制流图，改以 Sea-of-Nodes 统一理想图融合控制边、数据边与内存切片，使内联、迭代值编号、逃逸分析、标量替换与循环优化得以在单一 SSA 图上连续收敛；在 OpenJDK 27 中，迭代逃逸与 `ReduceAllocationMerges` 拓宽了对象拆散范围，但 325 B 热内联线、2,500 B 分层代码线、64 元素数组与 512 字段上限、合并后写入及 27 轮图着色熔断，仍划定着零分配直通寄存器与静默退回堆分配的分界。
>
> 🎯 **这篇文档解决什么问题**：基于 OpenJDK 27（`jdk-27.0.1.1-ga`）源码拆解 C2 核心管线，回答五个问题：56 B `Node` 与四道节点门禁如何工作；`InlineTree` 如何在 35 B/325 B 与 625 B/2,500 B 间裁决；`ConnectionGraph`、标量替换与七类静默失效边界；双层 RCE、16 倍展开、1,000 迭代条带挖掘与 `PhaseChaitin` 图着色；以及 JDK 22 合并重建清零、JDK 26 `String` 852 B 拒内联与 Apache Lucene 向量溢出栈帧算错三起公开事故和 12 条治理动作。
>
> 使用方式：全文按结构、决策、逃逸边界与循环后端展开，所有字段、参数与算例均核对 OpenJDK 27（`jdk-27.0.1.1-ga`）源码并配复算脚本；公开资料核对于 2026 年 12 月。

## 导读 · 先给结论

- **结论 1（56 B `Node` 与四道节点门禁构成 Sea-of-Nodes 骨架）**：C2 把控制边（`_in[0]`）、数据边与别名内存边统一入单一 SSA 图。OpenJDK 27 LP64 下 `Node` 固定头 56 B，叠加典型 3 输入（24 B）与 4 槽起步的输出数组（32 B），单节点占 112 B；全流程受 18,000（解析内联）、40,000（增量活节点）、76,000（寄存器切分）与 80,000（硬上限，本体 8.54 MiB）四道门禁约束。
- **结论 2（内联决定下游优化，35/325 B 与 625/2,500 B 划定双层截断）**：`InlineTree` 按 `InlineFrequencyRatio=0.25` 划分冷点 35 B 与热点/EA 特权 325 B，并对已编译码施加 `InlineSmallCode` 截断（分层模式自动由 1,000 B 提至 2,500 B，冷点取 625 B）。OpenJDK 2025 年拆小 852 B `String` 构造器后，7 字节 UTF-8 切片解码耗时由 10.869 ns/op 降至 5.579 ns/op（吞吐增 94.82%，耗时降 48.67%）并触发标量替换。
- **结论 3（HotSpot 实施标量替换而非真栈分配，七类边界静默回退堆分配）**：`ConnectionGraph` 沿 `NoEscape` → `ArgEscape` → `GlobalEscape` 单调传播逃逸态，经独占切片拆散字段入寄存器，仅在存活 Safepoint 写 `SafePointScalarObjectNode` 供逆优化重建。OpenJDK 27 默认启用 `ReduceAllocationMerges=true` 可归约只读分支 `Phi`，但数组合并、合并后写字段、超 64 元素数组、超 512 字段、变下标、BCEA 越 150 B/5 层及构图超 20 轮/20.0 s 仍退回堆分配。
- **结论 4（双层 RCE 与 1,000 迭代条带挖掘兼顾零检查与有界停顿）**：`PhaseIdealLoop`（预算 43 轮）先外提 `UseLoopPredicate` 守卫，再经 Pre-Main-Post 消除主循环边界检查并按 `LoopMaxUnroll=16` 展开。10,000 迭代循环算例中边界检查由 10,000 降至 17 次（降 99.83%），回边由 10,000 降至 640 次（降 93.60%）；G1/ZGC/Shenandoah 设 `LoopStripMiningIter=1000`，仅 10 次外层轮询即稳住 TTSP。
- **结论 5（GCM 锚块与 Chaitin 图着色落盘，27 轮溢出切分即熔断）**：`Matcher` 用 BURS 选指，GCM 按早/晚调度锚入低频基本块，`PhaseChaitin` 构平方级冲突位图（1,000 活跃区间 61.10 KiB，20,000 膨至 23.84 MiB）并交替合并、着色与切分；切分超 27 轮或节点超 76,000 即 bailout。

全文围绕结构、内联与化简、逃逸边界与循环后端展开：先拆解 Sea-of-Nodes、`Node` 布局与 `Compile::Optimize()`；再析 `InlineTree` 与 `GVN`/`IGVN`/`CCP`；随后深挖 `ConnectionGraph`、标量替换与 `ReduceAllocationMerges` 边界；再还原 RCE、条带挖掘与 `PhaseChaitin` 图着色；最后以三起公开事故、撮合算例与 12 条 Runbook 收口。

![C2从统一理想图演进到迭代逃逸与合并标量替换](assets/07-c2-sea-of-nodes-escape-analysis/fig-01.svg)

| 章节 | 回答的线上问题 | 核心机制 | 首选工具 |
|---|---|---|---|
| 第 1 章 | C2 为何弃用传统 CFG，单次编译节点与内存上限在哪 | Sea-of-Nodes、56 B `Node`、四道节点门禁、`Compile::Optimize()` | `-XX:+PrintCompilation` / IGV |
| 第 2 章 | 热方法为何多十几字节就拒内联，IGVN 与 CCP 如何协同 | `InlineTree`、35/325 B、625/2,500 B、`PhaseIterGVN`/`PhaseCCP` | `-XX:+PrintInlining` / JFR `CompilerInlining` |
| 第 3 章 | 标量替换为何非栈分配，哪些代码会让它静默失效 | `ConnectionGraph`、BCEA、`scalar_replacement`、`ReduceAllocationMerges` | `async-profiler -e alloc` / JFR TLAB 事件 |
| 第 4 章 | C2 如何消越界检查、控长循环停顿并做物理寄存器着色 | `UseLoopPredicate`、Pre-Main-Post、`LoopStripMiningIter`、GCM、`PhaseChaitin` | `-XX:+PrintAssembly` / JFR `CompilationFailure` |
| 第 5 章 | 合并重建清零、构造器越线与向量溢出算错如何酿祸 | JDK-8322854/8324688、JDK-8357289、LUCENE-5212/JDK-8024830、撮合算例 | `-XX:+LogCompilation` / JITWatch / `hs_err` |
| 第 6 章 | 线上如何对内联、逃逸失效、超时与 bailout 做 12 项治理 | 量化红线、分配火焰图反查与 `CompileCommand` 精准隔离 | `jcmd` / JFR / `-XX:CompileCommand` |

---

## 第 1 章 · 结构：Sea-of-Nodes 统一理想图、`Node` 布局与 C2 编译管线

### 1.1 Sea-of-Nodes 理想图：控制边、数据边与内存切片合一

经典静态编译器（如 GCC GIMPLE、LLVM IR）把中间表示组织为「外层 CFG 基本块 + 内层线性指令列」的双层容器。跨块优化（LICM 循环外提、GVN 跨块去重、死代码消除）每次挪动指令都要同步维护基本块归属与支配树，在运行期争抢业务 CPU 的 JIT 场景里摩擦偏大。

Cliff Click 提出并在 HotSpot C2 中落地的 Sea-of-Nodes 理想图彻底取消了优化期的基本块容器，把控制流、数据流、内存状态与 I/O 副作用统一编码进同一张 SSA 有向图[[30]](https://github.com/SeaOfNodes/Simple)：

1. **控制流退化为普通节点与 0 号输入边**：`Start`、`Region`、`If`、`IfTrue`/`IfFalse`、`Loop`、`CountedLoop` 与 `Return` 皆为 `Node` 子类。仅具副作用或依赖前置守卫的节点（除法、数组加载、内存写、调用、安全点）在 `_in[0]` 挂接 Control 边；绝大多数纯算术节点（`AddI`、`MulL`、`LShiftI` 等）的 `_in[0]` 为 `nullptr`，在全图自由浮动，仅受数据依赖偏序约束。
2. **自然统一 GVN、CSE 与 LICM**：`PhiNode` 的 `_in[0]` 锚定至 `RegionNode`，`_in[1..k]` 接各前驱值。因纯数据节点不绑定基本块，两个不同分支中操作数相同的 `AddI(x, y)` 在值编号哈希表里直接合为同一节点；循环体内仅依赖外部不变量的纯计算因输入边不指向循环 `Phi`，天生浮在循环之外，无需专门外提。
3. **内存按别名索引切分为并行 SSA 链**：C2 将堆内存按类型与偏移拆分为细粒度别名切片（Alias Index），经 `MergeMemNode` 在汇聚点分流，避免无关字段写入彼此阻断重排。后续逃逸分析的 `split_unique_types()` 正是靠为单个未逃逸分配开辟独占 `iid` 切片，让常规 IGVN 自动完成字段值转发与死写删除。
4. **I/O 与屏障显式建边**：外部调用、异常抛出及 `MemBarAcquire`/`MemBarRelease`/`MemBarStoreStore` 通过显式 `I_O` 与内存屏障边钉住 JMM 顺序与精确异常锚点。

```text
传统双层 CFG + 指令列表：                    HotSpot C2 Sea-of-Nodes 理想图：
┌──────────────┐                            Root ◀─── Return
│ BB1:         │                                        ▲  ▲
│   t1 = a + b │  ← 指令强绑定基本块          Ctrl ─────┘  │ Data
│   if (c) ... │                            IfTrue         │
└──────┬───────┘                               ▲           │
       ▼                                      If ── CmpI  AddI(a, b) ← 浮动节点，_in[0]=null
┌──────────────┐                               ▲           ▲    ▲
│ BB2:         │                            Start ─────────┴────┘
│   t2 = a + b │  ← 跨块去重需遍历支配树       （控制、数据、内存切片全部为 Node 与边；
└──────────────┘                               直到 GCM 阶段才按循环深度锚入基本块）
```

自由浮动换来了局部窥孔与全局优化的统一工作队列驱动，避免了传统多遍编译器的阶段排序死结；对应的工程代价则是全图双向边数组维护开销，以及离开中端时的一次全局代码移动（GCM）重锚成本。

### 1.2 `Node` 逐字节布局与四道节点规模红线

在 OpenJDK 27 中，`src/hotspot/share/opto/node.hpp` 定义了全图基类 `class Node`[[3]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/opto/node.hpp)，`opto/compile.hpp:118` 将 `node_idx_t` 定为 32 位 `unsigned int`[[2]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/opto/compile.hpp)。LP64 产品版 `Node` 固定头逐字节布局如下：

```cpp
// src/hotspot/share/opto/node.hpp:318-356, 865-866 (OpenJDK 27, LP64 product)
class Node {
  // [offset 0..7]   vptr (Opcode(), size_of(), Ideal(), Value(), Identity())
protected:
  Node**     _in;      // [offset  8..15] use-def 输入边数组（0.._cnt-1 必需，_cnt.._max-1 序边）
  Node**     _out;     // [offset 16..23] def-use 输出边数组（初始 NO_OUT_ARRAY）
  node_idx_t _cnt;     // [offset 24..27] 必需输入边个数 req()
  node_idx_t _max;     // [offset 28..31] _in 容量 len()
  node_idx_t _outcnt;  // [offset 32..35] 当前用户个数 outcnt()
  node_idx_t _outmax;  // [offset 36..39] _out 容量
public:
  node_idx_t _idx;     // [offset 40..43] 稠密唯一编号（索引类型/支配/位图侧表）
private:
  juint      _class_id;// [offset 44..47] 子类位掩码（O(1) 判定 is_Phi/is_Allocate 等）
  juint      _flags;   // [offset 48..51] 节点属性位（Flag_is_scheduled 等 19 位）
  // [offset 52..55]   4 B 尾部对齐填充 -> sizeof(Node) = 56 B
};
```

HotSpot 避开 C++ RTTI，将高频判型编码进 32 位 `_class_id` 位掩码（`node.hpp:902-920`），使 `is_Phi()`、`is_Allocate()` 等数百万次判断退化为单条位与指令。`_in` 与 `_out` 均从编译线程私有 `node_arena` 线性分配并随编译结束整块释放[[4]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/opto/node.cpp)；`_out` 首次添加用户时经 `Node::resize_array()`（`node.cpp:695-719`）分配 4 槽（32 B），随后按 `next_power_of_2(len)` 倍增。

按 `calc/07.py` 复算，典型 3 输入 2 输出节点由 56 B 头 + 24 B `_in` + 32 B `_out` 构成，不含子类字段即占 112 B。为防止复杂方法冲垮原生内存与编译耗时，OpenJDK 27 在 `c2_globals.hpp`、`compile.hpp` 与 `chaitin.cpp` 布设了四道节点门禁[[16]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/opto/c2_globals.hpp)[[15]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/opto/chaitin.cpp)：

| 门禁阶段 | 控制参数（OpenJDK 27 默认值） | 触发语义与处置 | 112 B 节点本体估算 |
|---|---|---|---|
| 解析期内联截断 | `NodeCountInliningCutoff = 18,000`（develop） | `over_inlining_cutoff()` 为真时将内联延后至增量阶段 | 1.92 MiB |
| 增量内联截断 | `LiveNodeCountInliningCutoff = 40,000` | `inline_incrementally()` 活节点超限即停内联 | 4.27 MiB |
| 寄存器切分红线 | `MaxNodeLimit - 2 * NodeLimitFudgeFactor = 76,000` | 每轮 `Split()` 后校验，越线报 `out of nodes after split` | 8.12 MiB |
| 全图硬上限 | `MaxNodeLimit = 80,000`（`NodeLimitFudgeFactor = 2,000`） | 优化/宏展开/选指期兜底，越线触发 bailout | 8.54 MiB |

上述估算未计 `PhaseValues::_types`、支配数组与冲突位图等侧表。当死节点累积导致 `live_nodes() + NodeLimitFudgeFactor < unique()` 时，`Compile::Optimize()` 调用 `PhaseRenumberLive` 压实 `_idx` 编号（`compile.cpp:2402-2412`），避免死编号撑大后续侧表。

![理想图节点用56字节头与双向边承载控制数据](assets/07-c2-sea-of-nodes-escape-analysis/fig-02.svg)

### 1.3 `Compile::Optimize()` 与 `Compile::Code_Gen()` 完整流水线

翻开 `src/hotspot/share/opto/compile.cpp:2317-3165`，OpenJDK 27 中 C2 处理单个编译任务依次流经建图、中端理想图优化与后端落盘三大阶段[[1]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/opto/compile.cpp)：

```cpp
// src/hotspot/share/opto/compile.cpp:2340-2575 (OpenJDK 27 核心阶段节选)
PhaseIterGVN igvn; igvn.optimize(true);   // 1. IGVN1 消死与常量折叠
process_for_unstable_if_traps(igvn);      // 2. 清理不稳定分支陷阱
inline_incrementally(igvn);               // 3. 增量内联 (40,000 活节点门禁)
if (eliminate_boxing()) inline_boxing_calls(igvn); // 4. 装箱补内联
remove_speculative_types(igvn);           // 5. 清理投机 CastPP + 按需 RenumberLive
if (do_escape_analysis() && ConnectionGraph::has_candidates(this)) {
  do {                                    // 6. 迭代 EA -> IGVN 折读 -> 宏消除循环
    ConnectionGraph::do_analysis(this, &igvn);
    igvn.optimize(true);
    PhaseMacroExpand mexp(igvn); mexp.eliminate_macro_nodes();
    igvn.optimize();
    progress = do_iterative_escape_analysis() && (macro_count() < mcount)
               && ConnectionGraph::has_candidates(this);
  } while (progress);
}
PhaseIdealLoop::optimize(igvn, ...);      // 7. 前导循环优化 -> PhaseCCP -> IGVN2
optimize_loops(igvn, LoopOptsDefault);    // 8. 主循环优化 (RCE/展开/条带/SuperWord)
process_for_merge_stores_igvn(igvn);      // 9. MergeStores -> 宏展开终点 (TLAB/锁/屏障)
```

这条管线把三个关键依赖钉死在执行顺序上：
1. **先内联与消死，再迭代剥壳**：`Parse` 消费 MDO 剪枝冷分支并完成初态内联，`IGVN1` 清除死节点后，`inline_incrementally()` 与 `inline_boxing_calls()` 在 40,000 活节点红线内补齐延迟内联；随后的 `do ... while (progress)` 迭代逃逸循环每轮以 `IGVN` 折叠独占切片读取并用 `PhaseMacroExpand` 删分配与锁，只要 `macro_count()` 下降便继续下一轮，使嵌套包装对象（如 `Optional` 包临时 DTO）逐层剥壳消除。
2. **先 CCP 乐观收窄，再做主循环变换与宏展开锁门**：前导 `PhaseIdealLoop` 后接 `PhaseCCP` 与 `IGVN2`，把收窄后的整型范围送入 `optimize_loops()`（预算 `LoopOptsCount=43`）；循环收官后执行 `OptimizeReachabilityFences` 与 `MergeStores`，最终 `reset_allow_macro_nodes()` 禁止新建宏节点，将残余 `Allocate`/`Lock`/`ArrayCopy` 展开为 TLAB 分配、慢路径桩与 GC 屏障[[8]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/opto/macro.cpp)。
3. **后端六步落盘（`Compile::Code_Gen()`）**：依次经 `Matcher` 指令选择、`PhaseCFG` 全局代码移动、`PhaseChaitin` 图着色、`PhaseBlockLayout` 热路径直落排布、`PhasePeephole` 窥孔优化与 `PhaseOutput` 安装进 `non-profiled nmethods`。

![C2从解析内联到图着色历经四道节点规模门禁](assets/07-c2-sea-of-nodes-escape-analysis/fig-03.svg)

管线顺序本身就决定了故障传导方向：内联失效会让逃逸分析失明，逃逸失效会让宏展开保留 TLAB 与写屏障并拖累循环节点数，而循环过度展开又会把 Chaitin 图着色推向 27 轮熔断。

---

## 第 2 章 · 决策与协同：C2 内联预算、逃逸特权与 `GVN`/`IGVN`/`CCP` 化简

### 2.1 `InlineTree` 双过滤器模型与 OpenJDK 27 全套预算阈值

方法内联在面向对象运行时具备最高优化杠杆：既消除栈帧与参数传递开销，又把调用双方融进同一张理想图，打开跨方法常量折叠、去虚化与逃逸分析的入口。C2 将全部内联裁决集中在 `src/hotspot/share/opto/bytecodeInfo.cpp` 的 `InlineTree` 中[[5]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/opto/bytecodeInfo.cpp)：经 `pass_initial_checks()` 与 `check_can_parse()` 后进入 `try_to_inline()`，依次通过正向放行 `should_inline()` 与反向否决 `should_not_inline()`。OpenJDK 27 x86_64/AArch64 分层模式默认参数汇总如下[[17]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/compiler/compilerDefinitions.cpp)[[18]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/compiler/compiler_globals.hpp)[[19]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/cpu/x86/c2_globals_x86.hpp)：

| 维度 | JVM 参数名 | OpenJDK 27 默认值 | `-XX:+PrintInlining` 典型日志 | 源码出处 |
|---|---|---|---|---|
| 极简豁免 | `MaxTrivialSize` | 6 B（字节码） | 跳过频率与 `never executed` 否决 | `c2_globals.hpp:787` |
| 存取器豁免 | `InlineAccessors` | `true` | `accessor`（豁免深度与节点门禁） | `bytecodeInfo.cpp:386` |
| 冷点字节码上限 | `MaxInlineSize` | 35 B | `too big` | `c2_globals.hpp:778` |
| 热点字节码上限 | `FreqInlineSize` | 325 B | `hot method too big` | `c2_globals_x86.hpp:45` |
| 热调用判定比 | `InlineFrequencyRatio` | 0.25（调用点/宿主调用数） | 达标即由 35 B 升至 325 B | `bytecodeInfo.cpp:167` |
| 极冷截断比 | `MinInlineFrequencyRatio` | 0.0085 | `low call site frequency` | `bytecodeInfo.cpp:318` |
| 已编译码上限（热） | `InlineSmallCode` | 平台 1,000 B，分层提至 2,500 B | `already compiled into a big method` | `compilerDefinitions.cpp:382` |
| 已编译码上限（冷） | `InlineSmallCode / 4` | 分层 625 B（非分层 250 B） | `already compiled into a medium method` | `bytecodeInfo.cpp:157` |
| 最大嵌套深度 | `MaxInlineLevel` | 15 层（强制上限 `MaxForceInlineLevel=100`） | `inlining too deep` | `c2_globals.hpp:763` |
| 最大递归深度 | `MaxRecursiveInlineLevel` | 1 层 | `recursive inlining is too deep` | `c2_globals.hpp:768` |
| 累积字节码总量 | `DesiredMethodLimit` | 8,000 B（受 `ClipInlining` 控制） | `size > DesiredMethodLimit` | `compiler_globals.hpp:372` |
| 巨型方法拒编线 | `HugeMethodLimit` | 8,000 B（`DontCompileHugeMethods=true`） | 单方法超 8,000 B 不编 C2 | `compiler_globals.hpp:378` |

`bytecodeInfo.cpp` 中暗藏四类线上高频踩坑点：
1. **`InlineSmallCode` 后台编译竞态**：`should_not_inline()` 第 274–278 行检查被调方法「当前是否已编译且机器码超 2,500 B」。若宿主先编译而内层尚未独立编译为大体积 nmethod，内联成功；若内层先被独立编成 2,600 B 机器码，宿主编译时便报 `already compiled into a big method` 拒内联，造成同版本实例或 JMH 不同 Fork 间出现 10%–30% 的随机性能漂移。
2. **`InlineSmallCode / 4 = 625 B` 冷点双杀**：频率低于 0.25 时，即便字节码 ≤ 35 B，只要已有编译机器码超 625 B，即报 `already compiled into a medium method` 拒绝。
3. **`Throwable` 子类禁内联**：顶层方法非 `Throwable` 子类时，调用任何异常子类方法一律报 `exception method` 拒绝（`bytecodeInfo.cpp:282-291`），防止异常路径污染热代码缓存。
4. **虚拟线程与未加载签名硬拒**：OpenJDK 27 禁止将 `@ChangesCurrentThread` 方法内联进普通方法（`method changes current thread`），也拒绝签名含未加载类的候选，连 `CompileCommand` 亦无法覆盖。

```cpp
// src/hotspot/share/opto/bytecodeInfo.cpp:156-192 (OpenJDK 27 精简摘录)
double freq = (double)caller_method->scale_count(profile.count())
            / (double)caller_method->interpreter_invocation_count();
int max_inline_size = C->max_inline_size(); // 35 B
if (freq >= InlineFrequencyRatio || is_unboxing_method(callee_method, C)
    || is_init_with_ea(callee_method, caller_method, C)) {
  max_inline_size = C->freq_inline_size();  // 晋升至 325 B
} else if (callee_method->has_compiled_code() &&
           callee_method->inline_instructions_size() > InlineSmallCode / 4) { // 625 B
  set_msg("already compiled into a medium method"); return false;
}
if (size > max_inline_size) {
  set_msg(max_inline_size > C->max_inline_size() ? "hot method too big" : "too big");
  return false;
}
```

![内联决策受35字节冷阈与325字节热阈分层约束](assets/07-c2-sea-of-nodes-escape-analysis/fig-04.svg)

### 2.2 逃逸特权 `is_init_with_ea`、Lambda 深度折扣与增量内联

为避免常规预算误伤逃逸分析与现代抽象，`bytecodeInfo.cpp` 内置三项特权机制：

- **逃逸分析特权（`is_init_with_ea()`，`bytecodeInfo.cpp:84-106`）**：当 `DoEscapeAnalysis` 与 `EliminateAllocations` 同时开启时，对象构造器 `<init>`、已内联构造器内的超类构造器、装箱方法及返回 `java.util.Iterator` 子类的方法直接晋升 325 B 额度，并在 `should_not_inline()` 豁免 `MinInlineFrequencyRatio` 检查。若排障时误加 `-XX:-DoEscapeAnalysis`，这批方法的额度会同步跌回 35 B，引发连锁退化。
- **LambdaForm 深度折扣（`bytecodeInfo.cpp:624-640`）**：`build_inline_tree_for_callee()` 见到 `is_compiled_lambda_form()` 或 `is_method_handle_intrinsic()` 时，自动将子树 `_max_inline_level` 加 1，不让 `invokedynamic` 适配帧侵占 15 层业务深度，仅由 `MaxForceInlineLevel=100` 兜底；递归判定亦按 `receiver_info()` 区分不同 Lambda 实例，避免误触发 `MaxRecursiveInlineLevel=1`。
- **增量内联（`IncrementalInline=true`）**：解析期触及 18,000 阈值或特定 MethodHandle 候选时暂存为 `LateInlineCallGenerator`，待 `IGVN1` 消死后再按 40,000 活节点门禁展开，避免死节点提前耗尽内联预算。

字节码一旦越过 325 B 哪怕十几字节即遭遇断崖。Spring Framework PR `#1076`（2016）记录了典型一例[[26]](https://github.com/spring-projects/spring-framework/pull/1076)：`ObjectUtils.nullSafeEquals()` 字节码恰为 337 B，超出 `FreqInlineSize=325` 仅 12 B 即持续报 `hot method too big`；将低频数组分支抽离后主方法缩至 55 B 恢复 `inline (hot)`，JMH 实测 `testStringCollection` 由 61,584,045.911 升至 70,381,357.642 ops/s（+14.29%），`testStringArray` 由 127,900,470.357 升至 149,902,422.075 ops/s（+17.20%，`calc/07.py` 复算一致）。

### 2.3 `PhaseGVN`、`PhaseIterGVN` 与 `PhaseCCP` 协同化简

内联摊平后的理想图由 `src/hotspot/share/opto/phaseX.cpp` 的三套化简引擎逐级收拢[[12]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/opto/phaseX.cpp)：

1. **解析期单遍 `PhaseGVN`**：新建节点即调用 `Value()`（推导类型/常量区间）、`Ideal()`（代数与图等价重写，如 `x * 8 -> x << 3`）与 `Identity()`（恒等消元，如 `x + 0 -> x`），并查哈希表去重。
2. **中端迭代 `PhaseIterGVN`**：维护去重工作队列 `_worklist`，任一节点变形或类型收窄时沿 `_out` 边重压下游用户直至队列清空；OpenJDK 27 在 `PhaseIterGVN::optimize(true)`（`phaseX.cpp:1189`）配 `UseDeepIGVNRevisit` 二次巡检多跳模式。
3. **悲观与乐观分界 `PhaseCCP`**：IGVN 属悲观分析，遇循环 `Phi` 须放宽类型；`PhaseCCP::analyze()`（`phaseX.cpp:2898`）改用乐观格点不动点——初态置全图 `Type::TOP`，沿可达控制边单调 `meet` 扩张至收敛，能证伪仅靠循环自持的死分支并收窄整型闭区间，供 `IGVN2` 剪除整片死代码。

```text
悲观分析 (IGVN) vs 乐观分析 (CCP)：
  int x = 1; while (cond) { if (x == 1) x = 1; else x = 2; }
- IGVN：未证伪 else 前将 Phi(1, x_back) 放宽为 int[1..2] -> 无法折叠 if (x == 1)
- CCP ：初态全图 TOP -> meet(TOP, 1)=1 -> 判 x==1 恒真 -> else 永保持 TOP -> 收敛为常量 1
```

---

## 第 3 章 · 机制与边界：`ConnectionGraph` 逃逸分析、标量替换与 `ReduceAllocationMerges`

### 3.1 `ConnectionGraph`：流不敏感连接图、三态逃逸与 `BCEscapeAnalyzer`

HotSpot C2 在 `src/hotspot/share/opto/escape.hpp` 与 `escape.cpp` 中实现了 Choi 等人（OOPSLA 1999）的流不敏感连接图逃逸分析[[6]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/opto/escape.hpp)[[7]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/opto/escape.cpp)。流不敏感指不区分赋值发生在哪条控制分支，把所有可能的指向关系统一求并集，以低次多项式构图代价换取覆盖率，也埋下分支合并保守降级的伏笔。

连接图包含四类节点（`JavaObject`、`LocalVar`、`Field`、`Arraycopy`）与三类边（`PointsTo`、`Deferred` 延迟边在构图期展平、`Field`），每个 `PointsToNode` 沿三级逃逸态单调升级：

```cpp
// src/hotspot/share/opto/escape.hpp:155-163 (OpenJDK 27)
typedef enum {
  UnknownEscape = 0,
  NoEscape      = 1, // 不逃出当前方法/线程且未传未内联调用 -> 可标量替换 + 可消锁
  ArgEscape     = 2, // 传给未内联调用但经分析确认不外泄 -> 不可标量替换，可消锁
  GlobalEscape  = 3  // 存入静态/逃逸字段、作为返回值或传未知调用 -> 留堆且不可消锁
} EscapeState;
```

遇未内联调用时（`escape.cpp:2108-2186`），动态虚调用（`CallDynamicJavaNode`）一律保守映射全局哨兵 `phantom_obj`（`GlobalEscape`）；静态可解析调用（`CallStaticJavaNode`）交由字节码估算器 `BCEscapeAnalyzer`（受 `compiler_globals.hpp:356-360` 中 `MaxBCEAEstimateSize=150` B 与 `MaxBCEAEstimateLevel=5` 层限制）扫描字节码，未越界且未外泄参数可保在 `ArgEscape`，越界则升至 `GlobalEscape`。对于装箱方法，`Double`/`Float` 无缓存可标 `NoEscape`，而带缓存数组的 `Integer.valueOf` 等则因可能返回全局缓存实例而标 `GlobalEscape`（`escape.cpp:2137-2151`）。

### 3.2 标量替换实现路径：`split_unique_types()` 与 `SafePointScalarObjectNode`

正如 Aleksey Shipilëv 在《JVM Anatomy Quark #18》中指出的，HotSpot C2 不在线程栈上布置带对象头的完整实例（真栈分配），而是实施标量替换（`EliminateAllocations=true`）[[28]](https://shipilev.net/jvm/anatomy-quarks/18-scalar-replacement/)：直接消灭对象，把每个字段拆散为独立 SSA 值交由图着色器放进物理寄存器（仅溢出时零散落栈），既省对象头又免除 GC 扫描栈上复合对象的复杂度。

其落地在 `escape.cpp` 与 `src/hotspot/share/opto/macro.cpp` 中分四步完成：
1. **独占内存切片（`split_unique_types()`）**：为每个 `NoEscape` 且 `ScalarReplaceable` 的 `AllocateNode` 分配唯一 `iid`，把该对象的所有 `AddP`/`Load`/`Store`/`MergeMem` 迁入独立切片。
2. **IGVN 折叠字段读取**：随即运行 `igvn.optimize(true)`，所有字段 `Load` 沿独占切片直接命中前置 `Store` 或构造零值而消失；`can_eliminate_allocation()`（`macro.cpp:615-760`）复检若仍见残留 `Field load` 或未知偏移即放弃消除。
3. **存活 Safepoint 埋入重建蓝图（`scalar_replacement()`，`macro.cpp:981-1017`）**：对分配生命周期内经过的每个 `SafePointNode`，调用 `create_scalarized_object_description()` 经 `value_from_mem()` 提取各字段当前 SSA 值，封装为 `SafePointScalarObjectNode` 写入 Debug Info（任一失败则 `undo_previous_scalarizations()` 回滚）。热路径零机器指令；唯有触发逆优化时运行时才按蓝图在堆上重建对象（若此时堆满则抛 `OutOfMemoryError: Java heap space: failed reallocation of scalar replaced objects`）。
4. **删除分配与屏障（`process_users_of_allocation()`，`macro.cpp:1031-1090`）**：短路字段 `Store`、经 `eliminate_gc_barrier()` 删写屏障、摘除 `Allocate`/`Initialize`/`MemBarStoreStore`。同时，对 `NoEscape` 与 `ArgEscape` 对象开启锁消除（`EliminateLocks=true`）与嵌套锁粗化（`EliminateNestedLocks=true`），按 JMM 删去其他线程不可观测的 `synchronized` 同步开销[[29]](https://shipilev.net/jvm/anatomy-quarks/19-lock-elision/)。

![对象逃逸态决定锁消除与标量替换能否最终落地](assets/07-c2-sea-of-nodes-escape-analysis/fig-05.svg)

### 3.3 七类标量替换静默失效边界与 OpenJDK 27 `ReduceAllocationMerges` 演进

标量替换失效不打印任何默认日志，方法仍编译为 Tier 4 机器码，仅悄然推高分配率与 Young GC 频次。核对 OpenJDK 27 `opto/escape.cpp` 与 `opto/macro.cpp`，全部失效边界可归纳为七类：

```cpp
// src/hotspot/share/opto/escape.cpp:2067-2100 (OpenJDK 27 尺寸与基类硬门槛节选)
if (call->is_AllocateArray()) {
  int length = call->in(AllocateNode::ALength)->find_int_con(-1);
  if (length < 0 || length > EliminateAllocationArraySizeLimit) { // 默认 64
    scalar_replaceable = false;
  }
} else {
  if (ik->is_subclass_of(_compile->env()->Thread_klass()) ||
      ik->is_subclass_of(_compile->env()->Reference_klass()) ||
      !ik->can_be_instantiated() || ik->has_finalizer()) {
    es = PointsToNode::GlobalEscape;
  } else if (ik->as_instance_klass()->nof_nonstatic_fields()
             > EliminateAllocationFieldsLimit) { // 默认 512
    scalar_replaceable = false;
  }
}
```

1. **内联断裂与 BCEA 越界**：对象传入未内联方法且越过 150 B/5 层 BCEA 阈值或遇多态虚调，直接升为 `GlobalEscape`。
2. **数组长度非常量或超 64 元素（`escape.cpp:2071-2080`）**：`AllocateArray` 长度非常量或超过 `EliminateAllocationArraySizeLimit=64` 即标 NSR（仍可消锁但必留堆）。
3. **实例非静态字段超 512 个（`escape.cpp:2094-2099`）**：宽表 DTO 超 `EliminateAllocationFieldsLimit=512` 直接标 NSR，防 Safepoint 槽与寄存器失控。
4. **非常量下标访问数组（`escape.cpp:3007, 3071`）**：未完全展开循环以 `arr[i]` 读写产生 `Type::OffsetBot` 未知偏移，立刻标 NSR（`Objects.hash` 变参 `Object[]` 常见踩坑点）。
5. **特殊基类与 Unsafe 混合访问（`escape.cpp:2088-2092, 3083-3096`）**：`Thread`/`Reference` 子类及含 `finalize()` 直接 `GlobalEscape`；Unsafe 原始指针、`LoadStore` 原子操作与宽窄不匹配访问一律 NSR。
6. **构图超 20 轮或超 20.0 秒（`escape.cpp:2442-2545`）**：`complete_connection_graph()` 设 `GRAPH_BUILD_ITER_LIMIT=20` 与 `EscapeAnalysisTimeout=20.0` s（每 `SAMPLE_SIZE=4` 个对象线性外推时间），超限即记 `connectionGraph_bailout` 并原样放弃全方法 EA。
7. **控制流合并 `Phi` 与 `ReduceAllocationMerges` 四条剩余禁区（`escape.cpp:478-665`）**：JDK 21 及以前分支合并（`cond ? new A() : new B()`）即全局判 NSR；JDK 23–27 默认开启的 `ReduceAllocationMerges=true`（JDK-8287061[[20]](https://github.com/openjdk/jdk/pull/12897)、JDK-8316991[[21]](https://github.com/openjdk/jdk/pull/15825)）借助 `SafePointScalarMergeNode` 与 `split_through_phi` 攻克了五种只读/安全用户模式（`Phi -> SafePoint` 调试用、`Phi -> CmpP/N` 常量比较、`Phi -> AddP -> Load` 非类型头读取，及经 `CastPP` 后的 `SafePoint`/`AddP -> Load`）。但源码明示四条禁区依然回退堆分配：（a）`AllocateArray` 数组合并直接跳过；（b）合并后写任意字段（`AddP -> Store`）立刻失败；（c）合并后触发 `LoadKlass`/`LoadNKlass` 拒归约；（d）合并引用作未内联调用实参即退出。

![七类标量替换失效边界在JDK27下的收敛对照](assets/07-c2-sea-of-nodes-escape-analysis/fig-06.svg)

---

## 第 4 章 · 循环与后端收尾：边界检查消除、展开、条带挖掘与 Chaitin-Briggs 图着色

### 4.1 `PhaseIdealLoop`：双层边界检查消除（RCE）与 16 倍循环展开

紧凑计数循环（`CountedLoopNode`，`int` 归纳变量 + 常量步长）中每次 `a[i]` 的数组越界检查会阻断展开与向量化。OpenJDK 27 的 `PhaseIdealLoop`（预算 `LoopOptsCount=43`）通过两层机制清除主循环越界检查[[10]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/opto/loopTransform.cpp)[[11]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/opto/loopPredicate.cpp)：

1. **循环谓词外提（`UseLoopPredicate=true`，`opto/loopPredicate.cpp:1162`）**：不复制循环体，直接将依赖循环不变量的边界检查（首末迭代合法性）与空检查外提至循环入口前并挂 Uncommon Trap；零代码膨胀，但一旦曾越界致陷阱失活即退回第二层。
2. **Pre-Main-Post 迭代切分与区间裁剪（`insert_pre_post_loops()` + `do_range_check()`，`loopTransform.cpp:1452, 2921`）**：以 `Opaque1Node` 保护边界防止过早折叠，把循环拆为三段——Pre-Loop 处理低端边界与对齐（至少 1 轮，保留检查）；Main-Loop 上下界收紧至 `[0, a.length)` 安全区间并彻底删除内部边界检查；Post-Loop 承接末尾余数迭代以维系精确异常语义。

随后 `IdealLoopTree::policy_unroll()`（`loopTransform.cpp:1019`）按倍增策略展开主循环，受三道参数节制：`LoopUnrollLimit=60` 控制循环体节点上限；`LoopMaxUnroll=16` 限定常规主循环最大展开倍数（向量化循环可按 `slp_max_unroll()` 放宽）；`LoopUnrollMin=4` 之后若余数迭代超 10% 且单轮节点膨胀超 20%（`1.2 * node_count_before_unroll < _body.size()`）立即停止展开。

### 4.2 循环条带挖掘（Loop Strip Mining）：消除长计数循环的 TTSP 长尾

早期 C2 直接去掉 `int` 计数循环内部 Safepoint 轮询，导致长数组遍历拖慢全局 STW 达数百毫秒。OpenJDK 27 沿用的循环条带挖掘（`opto/loopnode.cpp:4501-4627`）将计数循环包成双层结构：内层 `CountedLoop` 保持零轮询且单次最多跑 `LoopStripMiningIter` 迭代；外层 `OuterStripMinedLoop` 每完成一个条带执行一次轻量级 Thread-Local Safepoint 轮询[[9]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/opto/loopnode.cpp)。G1、ZGC、Shenandoah 与 Epsilon 启动期均自动将 `LoopStripMiningIter` 设为 1,000，并由 `compilerDefinitions.cpp:501` 计算短循环剥除阈值 `LoopStripMiningIterShortLoop=100`（不足 100 迭代直接去掉外层循环）。

按 `calc/07.py` 复算 10,000 次 `int[]` 循环改造前后差异：

| 指标（`N = 10,000` 迭代） | 朴素单循环 | C2 RCE + 16x 展开 + Strip Mining（1,000） | 变化幅度 |
|---|---|---|---|
| 迭代分布 | 单层 10,000 轮 | Pre 1 + Main 624（×16 = 9,984）+ Post 15 | 主循环占 99.84% |
| 数组边界检查次数 | 10,000 次 | 17 次（1 守卫 + Pre 1 + Post 15） | 减少 99.83% |
| 回边跳转次数 | 10,000 次 | 640 次（1 + 624 + 15） | 减少 93.60% |
| Safepoint 轮询次数 | 10,000 次或 0 次 | 10 次（每 1,000 迭代 1 次） | 吞吐趋零损耗且有界 TTSP |

![循环前后切分与条带挖掘兼顾零检查与低停顿](assets/07-c2-sea-of-nodes-escape-analysis/fig-07.svg)

### 4.3 离开 Sea-of-Nodes：`Matcher`、GCM 与 `PhaseChaitin` 图着色寄存器分配

离开理想图进入物理指令发射由 `Compile::Code_Gen()` 串联三台后端引擎完成：

1. **指令选择 `Matcher`（`opto/matcher.cpp:171, 1400`）**：基于 `.ad` 架构规则用 BURS 自底向上树覆盖把 Ideal 子树折叠为最少代价的 `MachNode`（如将基址+变址移位+加载合为单条 x86 缩放寻址 `mov`），结束后校验 80,000 节点上限[[14]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/opto/matcher.cpp)。
2. **全局代码移动 `PhaseCFG::do_global_code_motion()`（`opto/gcm.cpp:308, 1550, 1919`）**：这是告别 Sea-of-Nodes、重建 CFG 基本块的分水岭[[13]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/opto/gcm.cpp)。GCM 对每个浮动 `MachNode` 先跑 `schedule_early()` 找到支配树最早合法块，再跑 `schedule_late()` 找到所有用户的 LCA 最晚合法块，在两块路径间择取循环嵌套最浅、频率最低的块落脚（自然统一 LICM 与冷路径下沉），再由 LCM 在块内按延迟与反依赖排序。
3. **Chaitin-Briggs 图着色 `PhaseChaitin::Register_Allocate()`（`opto/chaitin.cpp:356-689`）**：不同于 C1 的 $`O(n)`$ 线性扫描，C2 采用乐观图着色追求峰值代码质量：
   - **退 SSA 与活跃分析**：`de_ssa()` 将 `Phi` 转为活跃区间（LRG）及虚拟拷贝；`PhaseLive` 计算跨块活跃集，并由 `stretch_base_pointer_live_ranges()` 把派生指针的基址拉长至跨越 GC 安全点，保障 OopMap 正确。
   - **平方级冲突图 `PhaseIFG` 与保守合并**：对 $`N`$ 个活跃区间，下三角冲突位图需 $`N(N+1)/2`$ 比特——按 `calc/07.py` 计算，$`N=1,000`$ 仅 61.10 KiB，$`N=4,000`$ 达 976.81 KiB，$`N=10,000`$ 为 5.96 MiB，$`N=20,000`$ 膨至 23.84 MiB（全对称达 47.68 MiB），构成巨型方法 C2 原生内存突增的主因。`PhaseConservativeCoalesce` 在不增加溢出风险的前提下合并拷贝两端消去冗余 `mov`。
   - **`Simplify()` → `Select()` → `Split()` 与双熔断**：低度节点压栈，无低度时按 Briggs 启发式挑低溢出代价节点乐观压栈；出栈着色若有溢出，则 `Split()` 在循环边界或低频块切分活跃区间并重算 IFG。`_trip_cnt > 27` 即报 `failed spill-split-recycle sanity check`，`Split()` 后节点超 `MaxNodeLimit - 2*NodeLimitFudgeFactor = 76,000` 即报 `out of nodes after split` 放弃编译。最终计算对齐 `_framesize`，经 `PhaseBlockLayout` 热路径直落排布、窥孔优化与 `PhaseOutput` 落盘 `nmethod`。

```cpp
// src/hotspot/share/opto/chaitin.cpp:570-591 (OpenJDK 27 溢出切分双熔断摘录)
while (spills) {
  if (_trip_cnt++ > 24 && _trip_cnt > 27) {
    C->record_method_not_compilable("failed spill-split-recycle sanity check");
    return;
  }
  uint new_max_lrg_id = Split(_lrg_map.max_lrg_id(), &split_arena);
  if (C->failing()) return;
  _lrg_map.set_max_lrg_id(new_max_lrg_id);
  C->check_node_count(2 * NodeLimitFudgeFactor, "out of nodes after split"); // 76,000 止损
  if (C->failing()) return;
  // compact() -> PhaseLive -> build_ifg_physical() -> Coalesce -> Simplify() -> Select()
}
```

![Chaitin图着色用冲突图合并与切分化解寄存器溢出](assets/07-c2-sea-of-nodes-escape-analysis/fig-08.svg)

---

## 第 5 章 · 典型故障与公开事故：合并重建清零、构造器越线与向量溢出栈帧越界

### 5.1 【公开事故】OpenJDK JDK 22 `ReduceAllocationMerges` 标量替换重建缺陷致发布前紧急关闭（JDK-8322854 / JDK-8324688）

- **背景与时间线**：2023 年 OpenJDK 借 JDK-8287061（PR `#12897`）合入 `ReduceAllocationMerges`（RAM），并在 JDK 22 开发期默认开启。2024 年 1 月临近 GA，连续暴露多起 P2 回归，导火索即 JDK-8322854（PR `#17562`）：参与分配合并的标量替换对象在逆优化重建时出现静默数据错误[[22]](https://github.com/openjdk/jdk/pull/17562)。1 月 25 日 Christian Hagedorn 提交 JDK-8324688（`openjdk/jdk22` PR `#97`），在 JDK 22 发布前紧急将默认值改回 `false`[[23]](https://github.com/openjdk/jdk22/pull/97)；直到修复该缺陷并合入 JDK-8316991（PR `#15825`）可空合并后，JDK 23–27 才重新默认开启。
- **根因源码拆解**：标量替换在存活 Safepoint 经 `PhaseMacroExpand::value_from_mem()` 回溯独占内存切片查找字段最新写入，撞到「初始零态哨兵边」时直接返回 `_igvn.zerocon(ft)`。旧代码以 `AllocateNode` 的输入内存边为哨兵；开启 RAM 后，`Phi` 合并引入包含 `Memory Phi` 的内存图环路，使 `sfpt_mem` 恰好重合于该输入内存边，`value_from_mem()` 提前误判撞哨兵并把 `zerocon(ft)` 写入 `SafePointScalarMergeNode` 调试槽。稳态热路径毫无异常，一旦该 Safepoint 触发逆优化，堆上重建出的对象字段就被静默清零。
- **修复与启示**：PR `#17562` 将回溯哨兵改为 `Allocate` 输出内存投影边，切断内存环误判。升级 JDK 22/23+ 遇疑似合并分配异常时，`-XX:+UnlockDiagnosticVMOptions -XX:-ReduceAllocationMerges` 是最小影响半径的隔离开关。

![合并对象在内存Phi环中误触哨兵致逆优化字段清零](assets/07-c2-sea-of-nodes-escape-analysis/fig-09.svg)

### 5.2 【公开事故】OpenJDK `String(Charset, byte[], int, int)` 852 B 构造器撞穿 `FreqInlineSize=325` 致高频解码拒内联与逃逸（JDK-8357289）

- **现象与日志**：2025 年 5 月，开发者在 OpenJDK 主线以 `-XX:+PrintInlining` 排查 `byte[] -> String` 高频解码时发现，核心构造器 `java.lang.String::<init>(Charset, byte[], int, int)` 字节码高达 852 B——达到 `FreqInlineSize=325` 的 2.62 倍，稳定触发内联拒绝（PR `#25290` / JDK-8357289）[[24]](https://github.com/openjdk/jdk/pull/25290)：

```text
                @ 9   java.lang.String::<init> (12 bytes)   inline (hot)
!m                 @ 1   java.nio.charset.Charset::defaultCharset (52 bytes)   inline (hot)
!                  @ 8   java.lang.String::<init> (852 bytes)   failed to inline: hot method too big
```

- **连锁机制**：852 B 拒内联一方面阻断了调用点已知常量字符集（如 `UTF_8`）的跨方法分支剪枝；另一方面因 852 B 远超 `MaxBCEAEstimateSize=150` B，外层临时 `String` 在 `ConnectionGraph` 中直接丧失标量替换资格，被迫完整走堆分配。
- **拆分修复与 JMH 实证**：按编码快路径拆分为多个小于 325 B 的静态辅助方法合入 JDK 26 后，MacBook M1 Max JMH（`avgt`，15 轮）实测与 `calc/07.py` 复算结果如下：

| JMH 基准方法 | 字节长度 | 拆分前（ns/op） | 拆分后（ns/op） | 吞吐提升（`calc/07.py`） |
|---|---|---|---|---|
| `StringConstructor.newStringFromBytes` | 7 | 6.628 ± 0.048 | 4.715 ± 0.029 | +40.57%（延迟降 28.86%） |
| `StringConstructor.newStringFromBytes` | 64 | 10.182 ± 0.079 | 8.019 ± 0.152 | +26.97% |
| `StringConstructor.newStringFromBytesRanged` | 7 | 10.187 ± 0.871 | 5.563 ± 0.059 | +83.12% |
| `StringConstructor.newStringFromBytesRangedWithCharsetUTF8` | 7 | 10.869 ± 0.753 | 5.579 ± 0.076 | +94.82%（延迟降 48.67%） |
| `StringConstructor.newStringFromBytesRangedWithCharsetUTF8` | 64 | 11.348 ± 0.134 | 9.407 ± 0.047 | +20.63% |

调试版 `-XX:+PrintEliminateAllocations` 同步验证出现 `Scalar 293 CheckCastPP #java/lang/String ... ++++ Eliminated: 276 Allocate`，证实把热方法压回 325 B 以内可直接打通「内联 → 常量传播 → 标量替换」整条链路。

### 5.3 【公开事故】Apache Lucene `CompressingTermVectorsReader` 命中 C2 寄存器分配向量溢出栈帧越界致 `SIGSEGV` 与索引损坏（LUCENE-5212 / JDK-8024830）

- **现象与静默破坏**：2013 年 9 月，Apache Lucene CI 升至 JDK 7u40（`hs24`）后，核心测试套件在 C2 编译帧 `CompressingTermVectorsReader.get(I)` 频繁爆发约 50% 复现率的 `SIGSEGV`，并在未崩溃的 macOS/Linux 运行中静默写出损坏的 Term Vectors 倒排索引（`LUCENE-5212` / `apache/lucene#6276`）[[27]](https://github.com/apache/lucene/issues/6276)。维护者 Michael McCandless 指出，静默破坏落盘索引的误编译危害远高于直接崩溃。
- **根因链**：初测 `-XX:-UseLoopPredicate` 可连续 10 次通过，但 Vladimir Kozlov（JDK-8024830 修复者）与 Dawid Weiss 最终定位到深层交互：该巨型复杂循环开启谓词与 SuperWord 向量化后产生 16 B SSE/AVX 向量节点，高寄存器压力迫使 `PhaseChaitin` 将 16 B 向量溢出至栈槽；因 16 B 宽于当时 8 B 栈帧对齐粒度，`_framesize` 计算越界覆写相邻栈槽——覆盖指针或返回地址即 `SIGSEGV`，覆盖普通变量即静默写坏词向量索引。
- **绕过与同类警示**：补丁落地前用户经 `-XX:-UseSuperWord`、`-XX:-UseLoopPredicate` 或拆分该巨型方法绕过。中端循环变换与后端调度的契约至今仍属高危区：2025 年 Roland Westrelin 修复的 JDK-8356708（PR `#25717`）中，`OuterStripMinedLoop` 展开遗漏下沉 `Store` 对应的 `Memory Phi`，造成 GCM/LCM 反依赖缺失、把循环前 `Load` 错迁进外层循环，波及 JDK 11–25[[25]](https://github.com/openjdk/jdk/pull/25717)。生产保留 `-XX:CompileCommand=exclude,...` 定向屏蔽单方法的逃生阀尤为关键。

### 5.4 【示意】高频订单撮合热点链路标量替换静默失效与分配率算例

以下为按机制构造的示意场景，数字为算例。假设单节点低延迟撮合引擎在 OpenJDK 27（LP64，`UseCompactObjectHeaders=true`，对象头 8 B、数组头 12 B，8 B 对齐）与 4 GiB Eden 上以 QPS = 500,000 运行热路径，单次调用在局部作用域创建三个对象：
- `PricePoint`（8 B 头 + 3 个 8 B 字段 = 32 B），传入辅助校验方法 `validateQuote()`；
- `OrderPair`（8 B 头 + 2 个 8 B 字段 = 24 B），按方向分支构造 `OrderPair p = isBuy ? new OrderPair(a, b) : new OrderPair(b, a);`；
- 局部滑点采样数组：基线为定长 `double[6]`（12 B + 48 B = 60 B，对齐至 64 B，≤ 64 元素）；迭代扩展后改为 `int[80]`（12 B + 320 B = 332 B，对齐至 336 B，越 64 上限）。

由 `calc/07.py` 精确复算四种形态的堆分配率与 Young GC 周期：

| 形态 | 触发机制差异 | 单次堆分配 | 每秒分配速率 | 4 GiB Eden Young GC 间隔 |
|---|---|---|---|---|
| 形态 A（全标量基线） | `validateQuote` ≤ 325 B、`OrderPair` 只读（RAM 归约）、`double[6]` ≤ 64 | 0 B | 0.00 MiB/s | 无此链路触发的 Young GC |
| 形态 B（仅 Phi 后补写） | 三目后加一行 `p.fee = calcFee()`，`AddP -> Store` 阻断 RAM | 24 B | 11.44 MiB/s | 357.91 秒 |
| 形态 D（关闭标量替换） | 排障加 `-XX:-EliminateAllocations`（仍用 `double[6]`） | 120 B | 57.22 MiB/s | 71.58 秒 |
| 形态 C（三重边界击穿） | `validateQuote` 膨至 337 B 拒内联致逃逸 + Phi 后写 + `int[80]` 越 64 线 | 392 B | 186.92 MiB/s | 21.91 秒（164.29 次/小时） |

三处改动在代码评审里都不产生任何编译告警，合在一起却把零分配路径推至 186.92 MiB/s 与每小时 164.29 次 Young GC；拆出 `validateQuote` 冷日志分支、将 `fee` 赋值前移进两个构造分支、复用线程局部滑点缓冲，即可把分配速率完整打回 0.00 MiB/s。

---

## 第 6 章 · Runbook：C2 内联、逃逸分析与后端编译质量 12 项治理清单

- [ ] **热点内联决策全量审计**：预发压测挂载 `-XX:+UnlockDiagnosticVMOptions -XX:+PrintInlining`（生产改采 JFR `jdk.CompilerInlining`），排查 CPU 前 20 热点中的 `hot method too big`、`already compiled into a big method` 与 `inlining too deep`；优先抽离冷日志/异常分支将热方法压至 325 B 以下，避免盲目拉高全局 `-XX:FreqInlineSize`。
- [ ] **分层模式 `InlineSmallCode` 竞态排查**：同版本节点吞吐漂移 10%–30% 时采 `-XX:+LogCompilation` 配合 JITWatch 查 `already compiled into a big/medium method`；被调机器码徘徊 2,500 B（热）或 625 B（冷）附近时优先瘦身被调方法，必要时压测评估 `-XX:InlineSmallCode=3000` 并控制 `non-profiled` 增幅 ≤ 10%。
- [ ] **调用深度与巨型方法体积守卫**：结合 `jcmd <pid> Compiler.codelist` 与字节码扫描定位超 15 层（`MaxInlineLevel=15`）的代理套壳及超 8,000 B（`HugeMethodLimit`）的生成类；拆小代码生成粒度至单方法 < 4,000 B，防止被 `DontCompileHugeMethods=true` 永久拦在解释器/C1。
- [ ] **节点截断门禁与图着色 bailout 监控**：通过 JFR `jdk.CompilationFailure` 告警 `live nodes > LiveNodeCountInliningCutoff`（40,000）、`out of nodes`（76,000/80,000）及 `failed spill-split-recycle sanity check`（>27 轮）；核心方法单日出现 ≥ 1 次即介入拆分循环或内联链。
- [ ] **生产零侵入反查标量替换失效**：生产以 `asprof -d 60 -e alloc -f alloc.html <pid>` 或 JFR `ObjectAllocationInNewTLAB`/`OutsideTLAB` 抓分配火焰图；局部短命对象占比 > 5% 或总分配率 > 100 MiB/s 时，按七类失效边界逐项排查。
- [ ] **64 元素数组与 512 字段上限巡检**：审查热路径临时数组与宽表 DTO，确认标量候选为常量长度 ≤ 64 元素（避免变参 `Object[]` 变下标 `OffsetBot`）且非静态字段 ≤ 512；超限时改线程局部缓冲或扁平基本类型传参。
- [ ] **`ReduceAllocationMerges` 写阻断排查**：在 OpenJDK 23–27 审查热路径分支对象构造，避免合并后出现字段写入（`AddP -> Store`）、数组合并（`AllocateArray`）或未内联调用实参；将字段写入前移至分支内部以恢复归约。
- [ ] **逃逸分析超时静默回退检测**：压测开启 `-XX:+LogCompilation` 并跑 `grep -c "connectionGraph_bailout"`，确保因超 20 轮或 20.0 秒 `EscapeAnalysisTimeout` 静默放弃 EA 的次数为 0；命中时拆小编译单元而非单纯拉长超时阻塞编译线程。
- [ ] **长计数循环 TTSP 与条带挖掘核验**：执行 `jcmd <pid> VM.flags -all | grep LoopStripMiningIter` 确认 G1/ZGC/Shenandoah 下维持 1,000，配 `-Xlog:safepoint=info` 监控 P99 TTSP ≤ 5 ms；超阈且指向循环帧时排查 `long` 索引循环或历史误配 `LoopStripMiningIter=0`。
- [ ] **拦截生产误关核心 C2 开关**：定期巡检容器启动参数，清理遗留 `-XX:-DoEscapeAnalysis`、`-XX:-EliminateAllocations`、`-XX:-UseLoopPredicate`、`-XX:-RangeCheckElimination` 与 `-XX:-IncrementalInline`，防止连带剥夺 `is_init_with_ea()` 的 325 B 内联特权。
- [ ] **C2 原生内存 Arena 与编译线程控制**：经 `jcmd <pid> VM.native_memory summary` 监控 `Compiler (arena)`；若多核容器叠加巨型方法 IFG 膨胀致 Compiler Arena 峰值超 512 MiB 逼近 cgroup 限额，按核数约束 `-XX:CICompilerCount`（4–8 核控 3–4 线程）并拆分高 LRG 方法。
- [ ] **疑似 C2 误编译或崩溃的精准隔离逃生阀**：升级 JDK 后遇 `Problematic frame: J ... C2` 崩溃或静默算错，避免全局 `-Xint` 或 `-XX:TieredStopAtLevel=1`；优先用 `-XX:CompileCommand=exclude,com/pkg/Cls::badMethod` 或定向 `option,...,ReduceAllocationMerges,false` 隔离单方法，同时留存 coredump 与最小复现。

---

## 延伸阅读

- **本书相邻篇**：
  - [JVM-06｜解释执行与分层 JIT｜分层编译五级状态机、MethodData 剖析与 CodeCache 治理](./06-tiered-compilation-c1-profiling.md)（C2 消费的 MDO 类型/分支剖析来源与 `non-profiled` 落盘治理）
  - [JVM-08｜解释执行与分层 JIT｜逆优化（Uncommon Trap）、栈上替换 OSR 与 Intrinsic 向量化](./08-deoptimization-osr-intrinsics.md)（`SafePointScalarObjectNode` 逆优化重建、`UseLoopPredicate` 失败退化与 SuperWord 向量化深挖）
  - [JVM-13｜内存布局、Safepoint 与垃圾回收｜TLAB 指针碰撞、TTSP 停顿根因与线程局部 Handshake](./13-tlab-allocation-safepoint-handshake.md)（TLAB 快路径与 Loop Strip Mining 治理 TTSP）
- **兄弟书在线对照**：
  - [Go 源码长卷](https://zyaochen.github.io/go-source-scroll/)（对比 Go AOT 逃逸分析与真栈分配同 HotSpot JIT 标量替换的分野）
  - [Rust 源码长卷](https://zyaochen.github.io/rust-source-scroll/)（对比 Rust 所有权零开销值语义与 LLVM CFG/SSA 优化）
  - [Python 源码长卷](https://zyaochen.github.io/python-source-scroll/)（对比 CPython 3.15 字节码特化/微型追踪 JIT 与 HotSpot C2 全图优化）
  - [SRE-Runtime](https://zyaochen.github.io/sre-runtime/)（多语言进程运行时 JIT 预热与分配率生产治理）
  - [SRE-System](https://zyaochen.github.io/sre-system/)（x86_64/ARM64 分支预测、iCache 局部性与寄存器压力底层机制）

---

## 参考文献

[1] OpenJDK. `opto/compile.cpp` (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/opto/compile.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/opto/compile.cpp)

[2] OpenJDK. `opto/compile.hpp` (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/opto/compile.hpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/opto/compile.hpp)

[3] OpenJDK. `opto/node.hpp` (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/opto/node.hpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/opto/node.hpp)

[4] OpenJDK. `opto/node.cpp` (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/opto/node.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/opto/node.cpp)

[5] OpenJDK. `opto/bytecodeInfo.cpp` (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/opto/bytecodeInfo.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/opto/bytecodeInfo.cpp)

[6] OpenJDK. `opto/escape.hpp` (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/opto/escape.hpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/opto/escape.hpp)

[7] OpenJDK. `opto/escape.cpp` (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/opto/escape.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/opto/escape.cpp)

[8] OpenJDK. `opto/macro.cpp` (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/opto/macro.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/opto/macro.cpp)

[9] OpenJDK. `opto/loopnode.cpp` (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/opto/loopnode.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/opto/loopnode.cpp)

[10] OpenJDK. `opto/loopTransform.cpp` (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/opto/loopTransform.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/opto/loopTransform.cpp)

[11] OpenJDK. `opto/loopPredicate.cpp` (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/opto/loopPredicate.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/opto/loopPredicate.cpp)

[12] OpenJDK. `opto/phaseX.cpp` (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/opto/phaseX.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/opto/phaseX.cpp)

[13] OpenJDK. `opto/gcm.cpp` (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/opto/gcm.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/opto/gcm.cpp)

[14] OpenJDK. `opto/matcher.cpp` (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/opto/matcher.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/opto/matcher.cpp)

[15] OpenJDK. `opto/chaitin.cpp` (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/opto/chaitin.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/opto/chaitin.cpp)

[16] OpenJDK. `opto/c2_globals.hpp` (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/opto/c2_globals.hpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/opto/c2_globals.hpp)

[17] OpenJDK. `compiler/compilerDefinitions.cpp` (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/compiler/compilerDefinitions.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/compiler/compilerDefinitions.cpp)

[18] OpenJDK. `compiler/compiler_globals.hpp` (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/compiler/compiler_globals.hpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/compiler/compiler_globals.hpp)

[19] OpenJDK. `cpu/x86/c2_globals_x86.hpp` (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/cpu/x86/c2_globals_x86.hpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/cpu/x86/c2_globals_x86.hpp)

[20] Cesar Soares Lucas. JDK-8287061: ReduceAllocationMerges — PR #12897 (2023) [https://github.com/openjdk/jdk/pull/12897](https://github.com/openjdk/jdk/pull/12897)

[21] Cesar Soares Lucas. JDK-8316991: Reduce nullable allocation merges — PR #15825 (2023) [https://github.com/openjdk/jdk/pull/15825](https://github.com/openjdk/jdk/pull/15825)

[22] Cesar Soares Lucas. JDK-8322854: Incorrect rematerialization of scalar replaced objects — PR #17562 (2024) [https://github.com/openjdk/jdk/pull/17562](https://github.com/openjdk/jdk/pull/17562)

[23] Christian Hagedorn. JDK-8324688: Disable ReduceAllocationMerges by default in JDK 22 — PR #97 (2024) [https://github.com/openjdk/jdk22/pull/97](https://github.com/openjdk/jdk22/pull/97)

[24] Shaojin Wen. JDK-8357289: Break down String constructor into smaller methods — PR #25290 (2025) [https://github.com/openjdk/jdk/pull/25290](https://github.com/openjdk/jdk/pull/25290)

[25] Roland Westrelin. JDK-8356708: Loop strip mining expansion & sunk stores — PR #25717 (2025) [https://github.com/openjdk/jdk/pull/25717](https://github.com/openjdk/jdk/pull/25717)

[26] Christoph Dreis. Spring Framework ObjectUtils.nullSafeEquals inlining — PR #1076 (2016) [https://github.com/spring-projects/spring-framework/pull/1076](https://github.com/spring-projects/spring-framework/pull/1076)

[27] Apache Lucene. LUCENE-5212 / JDK-8024830: CompressingTermVectorsReader SIGSEGV — Issue #6276 (2013) [https://github.com/apache/lucene/issues/6276](https://github.com/apache/lucene/issues/6276)

[28] Aleksey Shipilëv. JVM Anatomy Quark #18: Scalar Replacement (2018) [https://shipilev.net/jvm/anatomy-quarks/18-scalar-replacement/](https://shipilev.net/jvm/anatomy-quarks/18-scalar-replacement/)

[29] Aleksey Shipilëv. JVM Anatomy Quark #19: Lock Elision (2018) [https://shipilev.net/jvm/anatomy-quarks/19-lock-elision/](https://shipilev.net/jvm/anatomy-quarks/19-lock-elision/)

[30] Cliff Click et al. Simple: A Sea-of-Nodes Compiler IR Tutorial (2024) [https://github.com/SeaOfNodes/Simple](https://github.com/SeaOfNodes/Simple)

---

上一篇：[JVM-06｜解释执行与分层 JIT｜分层编译五级状态机、MethodData 剖析与 CodeCache 治理](./06-tiered-compilation-c1-profiling.md) · [目录](./README.md) · 下一篇：[JVM-08｜解释执行与分层 JIT｜逆优化（Uncommon Trap）、栈上替换 OSR 与 Intrinsic 向量化](./08-deoptimization-osr-intrinsics.md)
