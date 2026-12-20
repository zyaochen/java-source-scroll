# JVM-05｜解释执行与分层 JIT｜模板解释器、栈帧布局、方法调用分派与 invokedynamic

> **一句话**：HotSpot 在启动期经 `TemplateInterpreterGenerator` 直接向 CodeCache 写入 239 组手写汇编模板与三张 20 KiB 跳转分派表，借 `TosState` 寄存器缓存削减 66.7% 栈访存、以 88 B 相对偏移固定帧头复用原生调用栈，并在 JDK 23–27 中以 `ResolvedMethodEntry`/`ResolvedIndyEntry`、`CompiledICData` 与基于 Class-File API（JEP 484）的隐藏类工厂收口虚调用与 `invokedynamic` 链路。
>
> 🎯 **这篇文档解决什么问题**：基于 OpenJDK 27（`jdk-27.0.1.1-ga`）一手源码回答五个生产问题：为何放弃 C `switch` 解释器；x86-64 11 字固定帧头如何与调用者参数重叠、令冷递归深度缩至 C2 的 30.0%；`CompiledIC` 三态与 C2 双态去虚如何分工及 JDK 23 `CompiledICData` 如何消除 `ICBufferFull` 停顿；`invokedynamic` 经 16 B `ResolvedIndyEntry`、BSM 与 `CallSite` 链接和逆优化的路径；以及 `LambdaMetafactory` 强锚定隐藏类与 `StringConcatFactory` 边界。
>
> 使用方式：全文核对 OpenJDK 27 源码并配纯标准库复算脚本；公开资料核对于 2026 年 12 月。

## 导读 · 先给结论

- **结论 1（启动期机器码模板 + TOS 滑槽削减 66.7% 栈访存）**：HotSpot 启动期向 `StubQueue` 申请 256 KiB（x86-64）或 200 KiB（aarch64）代码区加 280 个对齐代码片段预留（x86-64 合计 273,344 B，建完归还尾区）[[4]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/interpreter/templateInterpreter.cpp)。三张 `DispatchTable`（各 20 KiB）加 `_wentry_point`（2 KiB）合计 62 KiB[[3]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/interpreter/templateInterpreter.hpp)；借 `rax`/`xmm0` 缓存 `TosState` 与多入口滑槽，`iload_1; iload_2; iadd; istore_3` 操作数栈访存由 6 次压至 2 次（降 66.7%）。
- **结论 2（解释栈帧 88 B 固定头与相对偏移，冷递归深度仅为 C2 的 30.0%）**：x86-64 解释栈帧复用 OS 原生栈、零拷贝重叠调用者参数区，其下压入 11 字（88 B）帧头，且 `locals`（`fp-7`）与 `monitor_block_top`（`fp-9`）存相对 `rbp` 字偏移以支持虚拟线程直接 `memcpy` 冻结[[8]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/cpu/x86/frame_x86.hpp)。典型方法单解释帧占 160 B（C2 32–48 B 的 3.33×–5.00×），`-Xss1m`（有效栈 984 KiB）下纯解释递归上限约 6,297 层，仅 C2（20,992 层）的 30.0%。
- **结论 3（JDK 27 拆分常量池缓存，JDK 23 `CompiledICData` 消除 `ICBufferFull` 停顿）**：OpenJDK 27 将历史 32 B 表项拆分为 24 B `ResolvedMethodEntry`（降 25.0%）与 16 B 零填充 `ResolvedIndyEntry`（降 50.0%）[[9]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/oops/cpCache.hpp)。JDK 23（PR #17495）引入不可变 `CompiledICData`，状态切换仅原子改写 `NativeCall` 目标，移除 `ICStub`/`ICBufferFull` Safepoint 与周期 Cleanup 停顿[[25]](https://github.com/openjdk/jdk/pull/17495)。
- **结论 4（超多态不退回解释器，但击穿 `TypeProfileWidth=2` 失去内联并放大至 22.8×）**：JMH 300 元素实测证实，C2 超多态虚调用经 4 指令 `VtableStub` 在机器码间直跳，单次约 3.57 ns（单态 1.08 ns 的 3.29×），仍比解释执行（约 39.29 ns）快 11.0×[[24]](https://shipilev.net/jvm/anatomy-quarks/16-megamorphic-virtual-calls/)。但 3 类以上混入热点调用点后失去内联并叠加 16 B `itableOffsetEntry` 线性扫描，在 Guava `ImmutableList` 基准中将 `List[]` 耗时推高至 2,061.3 ns（相对 `ArrayList` 放大 22.8×）[[27]](https://github.com/google/guava/issues/1268)。
- **结论 5（双 `invokedynamic` 工厂统一至 Class-File API 隐藏类，强锚定与可变目标各有硬边界）**：OpenJDK 27 的 `InnerClassLambdaMetafactory` 与 `StringConcatFactory` 均切换至 JEP 484 Class-File API 生成 JEP 371 隐藏类[[21]](https://openjdk.org/jeps/484)。`StringConcatFactory` 经 `InlineHiddenClassStrategy` 零拷贝直写 `byte[]`（上限 200 槽、内联阈值 16、缓存阈值 256）[[26]](https://github.com/openjdk/jdk/pull/20273)；`LambdaMetafactory` 因默认携带 `STRONG_LOADER_LINK` 强锚定宿主 `ClassLoader`，在 Jackson Blackbird 场景中曾致加载类数逼近 200 万并触发压缩类空间 OOM[[28]](https://github.com/FasterXML/jackson-modules-base/issues/147)。

全文按模板解释器与栈帧、常量池缓存与内联缓存、`invokedynamic` 链接与 `CallSite` 逆优化、双工厂演进、三起公开事故与算例及 12 条排查清单六章收口。

![模板解释器与方法分派的演进：从表驱汇编到内联缓存](assets/05-template-interpreter-bytecode-dispatch/fig-01.svg)

| 章节 | 回答的线上问题 | 核心机制 | 首选工具 |
|---|---|---|---|
| 第 1 章 | 模板解释器为何比 C 循环快，冷递归为何更早 `StackOverflowError` | 启动期汇编模板、`DispatchTable`、`TosState` 滑槽、88 B 相对偏移栈帧 | `-XX:+PrintInterpreter` / `jcmd` |
| 第 2 章 | `invokeinterface` 为何慢于 `invokevirtual`，超多态会不会退回解释器 | `ResolvedMethodEntry`、vtable/itable 寻址、`CompiledICData`、`TypeProfileWidth=2` | `-XX:+PrintInlining` / `async-profiler` |
| 第 3 章 | `invokedynamic` 首次链接如何并发收敛，改写 `MutableCallSite` 代价多大 | `ResolvedIndyEntry`、`BootstrapInfo`、`CallSite` 三子类、`mark_dependent_nmethods` | `-Xlog:methodhandles=debug` / JFR |
| 第 4 章 | JDK 27 的 Lambda 与字符串拼接底层如何运行，隐藏类与参数边界在哪 | JEP 371/484、`InnerClassLambdaMetafactory`、`InlineHiddenClassStrategy` | `dumpProxyClassFiles` / `VM.class_hierarchy` |
| 第 5 章 | 超多态退化、强锚定隐藏类泄漏与 Lambda `<clinit>` 死锁如何酿成故障 | Guava 三态悬崖、Blackbird 200 万类 OOM、Scala Lambda 提升互锁 | `jstack` / `GC.class_histogram` / `perfasm` |
| 第 6 章 | 面对解释滞留、虚调用热点与压缩类空间上涨如何执行 12 项量化核验 | 编译队列、vtable stub 占比、隐藏类增速、`CallSite` 依赖失效审计 | `jcmd` / `async-profiler` / `javap` |

---

## 第 1 章 · 结构与时序：模板解释器启动期代码生成、TOS 栈顶缓存与栈帧物理布局

### 1.1 为什么 HotSpot 放弃 C++ `switch` 循环而采用模板解释器

HotSpot 虽为移植平台保留了 Zero C++ 解释器，但在 x86-64、AArch64 等所有主流架构上均默认采用「模板解释器（Template Interpreter）」[[1]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/interpreter/templateTable.hpp)[[5]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/interpreter/templateInterpreterGenerator.cpp)，根源落在三条微架构约束：

1. **单一间接分支点的 BTB 灾难**：C 语言 `switch` 仅编出唯一跳转点 `jmp *jump_table(,%rax,8)`，分支目标缓冲区无法按前驱指令局部历史预测下一条字节码。模板解释器将取指与跳转内联在每条模板尾部，239 组模板拥有各自独立的跳转 PC，有效提升 BTB 局部命中率。
2. **专用寄存器钉死与原生栈共享**：借 `InterpreterMacroAssembler` 在启动期直接发射汇编，x86-64 将 `r13`（`rbcp`）、`r14`（`rlocals`）、`r15`（`r15_thread`）、`r12`（压缩指针堆基址）永久钉死，且直接运行在 OS 原生 `rsp`/`rbp` 栈上。
3. **启动期按 GC 屏障与对象头零分支特化**：生成模板时直接把选定 GC 写屏障与紧凑对象头偏移硬编码进 `putfield`/`aastore` 机器码，运行期零条件判断[[2]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/interpreter/templateTable.cpp)。

OpenJDK 27 在 `TemplateInterpreter::initialize_stub()` 与 `initialize_code()` 两步完成启动期代码生成：

```cpp
// src/hotspot/share/interpreter/templateInterpreter.cpp:41-78 (OpenJDK 27)
void TemplateInterpreter::initialize_stub() {
  int code_size = InterpreterCodeSize; // x86-64: 256*1024 B; aarch64: 200*1024 B
  NOT_PRODUCT(code_size *= 4;)
  int max_aligned_bytes = checked_cast<int>(280 * (HeapWordSize + CodeEntryAlignment));
  _code = new StubQueue(new InterpreterCodeletInterface, code_size + max_aligned_bytes, nullptr, "Interpreter");
}
void TemplateInterpreter::initialize_code() {
  AbstractInterpreter::initialize();
  TemplateTable::initialize();
  { ResourceMark rm; TemplateInterpreterGenerator g; _code->deallocate_unused_tail(); }
  _active_table = _normal_table;
}
```

x86-64 产品构建中 `InterpreterCodeSize` 为 256 KiB（262,144 B），加 280 个对齐代码片段预留 `280 × (8 + 32) = 11,200 B`，初始向 `CodeHeap 'non-nmethods'` 申请 273,344 B（约 266.94 KiB）；在 `generate_all()` 顺序生成异常出口、返回入口、原生结果转换器、Safepoint 入口、各类方法入口（含 `Math`/`CRC32` 内联入口）、全部字节码模板与逆优化重入入口后，`_code->deallocate_unused_tail()` 即刻归还尾部未用空间。AArch64 上 `InterpreterCodeSize` 为 200 KiB（204,800 B）。

### 1.2 `DispatchTable`、`TosState` 栈顶缓存与多入口滑槽

`TemplateTable` 为每条字节码注册 `Template` 描述符（含 `uses_bcp`/`does_dispatch`/`calls_vm`/`wide` 标志、`_tos_in`/`_tos_out` 及汇编生成回调 `_gen`）。为消除纯栈机每条指令反复读写内存栈，HotSpot 定义 10 种栈顶缓存状态 `TosState`：`btos`/`ztos`/`ctos`/`stos`/`itos`（缓存在 `eax`）、`ltos`/`atos`（64 位 `rax`）、`ftos`/`dtos`（`xmm0`）以及空缓存态 `vtos`（操作数全在 `rsp` 栈中）。二维分派表 `DispatchTable` 存 `address _table[10][256]`，单表 20.0 KiB（20,480 B）；`_active_table`、`_normal_table`、`_safept_table` 三表加 `_wentry_point[256]`（2.0 KiB）合计 62.0 KiB（63,488 B），常驻 L1/L2 缓存。256 个槽位含 203 条标准 Java 字节码（`0x00..0xca`）、36 条 HotSpot 内部改写字节码（合计 239 条）及 17 条未定义槽位。

相邻字节码的 `TosState` 零分支衔接依靠 `set_vtos_entry_points()` 生成的「多入口滑槽」[[7]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/cpu/x86/templateInterpreterGenerator_x86.cpp)：

```cpp
// src/hotspot/cpu/x86/templateInterpreterGenerator_x86.cpp:1602-1628 (OpenJDK 27)
void TemplateInterpreterGenerator::set_vtos_entry_points(Template* t, ...) {
  Label L;
  fep = __ pc(); __ push_f(xmm0); __ jmpb(L);  // 前指令留 ftos，先落盘 xmm0
  dep = __ pc(); __ push_d(xmm0); __ jmpb(L);  // 前指令留 dtos，先落盘 xmm0
  lep = __ pc(); __ push_l();     __ jmpb(L);  // 前指令留 ltos，先落盘 2 槽
  aep = bep = cep = sep = iep = __ pc(); __ push_i_or_ptr(); // 落盘 rax 并直落 vep
  vep = __ pc(); __ bind(L); generate_and_dispatch(t);
}
```

反之，对 `tos_in == itos` 的指令（如 `templateTable_x86.cpp` 中 `transition(itos, itos)` 的 `iadd`），`vep` 前置 `pop_i(rax)`，而 `iep` 跳过弹栈直入 `__ pop_i(rdx); __ addl(rax, rdx);`，结果留于 `rax` 并按 `_active_table[itos][next_bc]` 跳向下一指令 `iep`[[6]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/cpu/x86/templateTable_x86.cpp)。对比 `iload_1; iload_2; iadd; istore_3`：无 TOS 纯栈机需 6 次操作数栈访存（3 写 3 读），HotSpot TOS 机仅需 2 次（`iload_2` 经 `iep` 1 写、`iadd` 1 读），削减 66.7%；四元连加 `a + b + c + d -> e` 亦从 14 次降至 6 次（削减 57.1%）。

![栈顶缓存借多入口滑槽把四条指令访存压至两次](assets/05-template-interpreter-bytecode-dispatch/fig-02.svg)

模板尾部经 `InterpreterMacroAssembler::dispatch_base()` 完成下一跳分派并内嵌线程局部 Safepoint 轮询：

```text
x86-64 分派尾部与线程局部 Safepoint 轮询（interp_masm_x86.cpp:740-775）：
  testb [r15_thread + polling_word_offset], poll_bit   # 仅 generate_poll 时发射
  jz    no_safepoint
  lea   rscratch1, [_safept_table[state]]              # 命中轮询切安全点表
  jmp   dispatch
no_safepoint:
  lea   rscratch1, [_active_table[state]]
dispatch:
  jmp   [rscratch1 + rbx * 8]                          # rbx 为下一条 opcode
```

常态执行仅做一次线程本地缓存命中测试即跳过；需进入全局 Safepoint 或单线程 Handshake（详见 JVM-13）时，无须改动 `_normal_table`，下一跳直接由 `_safept_table[state]` 拐入 `InterpreterRuntime::at_safepoint`。

### 1.3 字节码改写（Rewriter）与 36 条私有快速字节码

x86-64 默认开启 `RewriteBytecodes=true` 与 `RewriteFrequentPairs=true`（`globals_x86.hpp`）。类链接与首次运行期，HotSpot 原地改写 36 条内部指令：其一，`Rewriter` 将 `getfield`/`putfield`、`invoke*` 与 `invokedynamic` 常量池索引重映射为 `ConstantPoolCache` 紧凑下标[[9]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/oops/cpCache.hpp)；其二，首次解析字段后按类型特化为 17 条 `_fast_*getfield`/`_fast_*putfield`，消除字段宽度与屏障分支；其三，高频对融合将 `aload_0 + getfield`、`iload + iload`、`iload + caload` 合并为 `_fast_*access_0`/`_fast_iload2`/`_fast_icaload`，省去一次间接跳转；其四，归档进 CDS/AOT 只读段的字节码（详见 JVM-04）在转储期改写为 4 条 `_nofast_*` 指令，防运行期写只读页。

### 1.4 x86-64 解释栈帧物理布局、相对指针与 `-Xss1m` 深度悬殊

由 `frame_x86.hpp` 与 `generate_normal_entry()`/`generate_fixed_frame()` 可见[[7]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/cpu/x86/templateInterpreterGenerator_x86.cpp)[[8]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/cpu/x86/frame_x86.hpp)，被调方法进入 `zerolocals` 时不拷贝实参，而是将 `rlocals` 0 号槽直接锚定在调用者表达式栈首参数处（零拷贝重叠），清零剩余局部槽后压入 11 字（88 B）固定帧头：

```text
x86-64 解释栈帧物理布局（高地址 -> 低地址生长，OpenJDK 27 frame_x86.hpp）：
  [ 高地址 ]  caller 表达式栈尾部 == callee 参数区 (size_of_parameters * 8 B，重叠零拷贝)
              callee 额外局部变量槽 ((size_of_locals - size_of_parameters) * 8 B，清零)
  fp + 1  :   return_pc                (返回地址)
  fp + 0  :   old rbp (link)           <- 当前帧指针 rbp (fp)
  fp - 1  :   sender_sp                (调用者未扩展栈顶)
  fp - 2  :   last_sp                  (嵌套调用前表达式栈顶)
  fp - 3  :   Method*                  (当前激活方法元数据)
  fp - 4  :   java.lang.Class mirror   (宿主类镜像 oop，栈 GC Root 保活类防卸载)
  fp - 5  :   mdp (MethodData*)        (ProfileInterpreter=true 时剖析数据槽)
  fp - 6  :   ConstantPoolCache*       (当前类运行时解析表)
  fp - 7  :   relativized locals       ((rlocals - rbp) >> 3，相对 fp 字偏移)
  fp - 8  :   bcp                      (当前字节码指针 r13 快照)
  fp - 9  :   relativized monitor_top  (初始 -9，相对 fp 字偏移)
              [ monitors 区 ]          (每层 synchronized 占 BasicObjectLock = 16 B)
              [ expression stack ]     <- 当前栈顶 rsp（每槽 8 B）
```

该布局含两处 JDK 21–27 关键设计：`fp-7` 与 `fp-9` 存相对 `rbp` 字偏移，使虚拟线程挂起可直接将解释帧 `memcpy` 至堆上 `stackChunkOop` 而免指针重定位（详见 JVM-12）；`fp-4` 压入宿主 `Class` 镜像，确保活跃栈上类不被并发 GC 卸载。

![解释栈帧共享调用者参数区并以相对偏移固定十一字头部](assets/05-template-interpreter-bytecode-dispatch/fig-03.svg)

按 `frame_alignment = 16` 对齐，单层解释帧净增栈消耗为（$`L`$ 局部槽、$`P`$ 参数槽、$`M`$ 监视器、$`D`$ 栈深）：

$$
S_{\text{interp}} = \mathrm{align}_{16}\Big(88 + 8 \cdot \max(0, L - P) + 16 \cdot M + 8 \cdot D\Big)
$$

默认 `-Xss1m`（扣约 40 KiB 保护页后有效栈 984 KiB = 1,007,616 B）下各形态对照（`calc/05.py` 复算）：

| 方法形态 | 原始净增 | 16 B 对齐净增 | 含参物理跨度 | `-Xss1m` 递归上限 |
|---|---|---|---|---|
| 极简空方法（0 参、0 局部、0 栈、0 锁） | 88 B | 96 B | 88 B | 10,496 层 |
| 典型业务方法（4 参、8 局部、4 栈、0 锁） | 152 B | 160 B | 184 B | 6,297 层 |
| 同步业务方法（4 参、8 局部、4 栈、1 锁） | 168 B | 176 B | 200 B | 5,725 层 |
| 复杂解析方法（6 参、20 局部、12 栈、2 锁） | 328 B | 336 B | 376 B | 2,998 层 |
| C2 编译态典型方法（寄存器传参） | 32–48 B | 48 B | 48 B | 20,992 层 |

典型解释帧达 C2 的 3.33×–5.00×，冷路径递归上限仅编译态的 30.0%，因此重启预热前深层递归更易触发 `StackOverflowError`。

### 1.5 `Method` 四入口指针与 `i2c` / `c2i` 适配器

解释器全栈传参而 JIT 寄存器传参，HotSpot 在 `Method`（`method.hpp:92-102`）用四指针零分支衔接[[12]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/oops/method.hpp)：`_i2i_entry` 恒指解释入口；`_code` 指生效 `nmethod*`；`_from_interpreted_entry` 未编译时指向 `_i2i_entry`，编译后切至 `_adapter->i2c_entry()`（栈参装寄存器后入 `verified_entry_point`）；`_from_compiled_entry` 已编译时直指 `_code->entry_point()`，卸除后切回 `_adapter->c2i_entry()`（寄存器参压栈后入 `_i2i_entry`）。

---

## 第 2 章 · 分派机制与成本：常量池缓存拆分、vtable/itable 查找与内联缓存状态机

### 2.1 OpenJDK 27 常量池缓存拆分：告别 32 B 万能表项

JDK 17 及更早版本的 `ConstantPoolCacheEntry` 用 4 个机器字（32 B）混装字段、普通方法与 `invokedynamic` 解析态。OpenJDK 21–27（JDK-8301993/8301995 系列重构）在 `src/hotspot/share/oops/cpCache.hpp:74-76` 中将其拆分为三个独立强类型数组[[9]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/oops/cpCache.hpp)：

```cpp
// src/hotspot/share/oops/cpCache.hpp:74-76 (OpenJDK 27)
Array<ResolvedIndyEntry>*   _resolved_indy_entries;    // 16 B（零填充，省 50.0%）
Array<ResolvedFieldEntry>*  _resolved_field_entries;   // 字段读写解析项
Array<ResolvedMethodEntry>* _resolved_method_entries;  // 24 B（LP64 产品版，省 25.0%）
```

在 LP64 产品构建中，`ResolvedMethodEntry`（`resolvedMethodEntry.hpp:68-83`）紧凑占 24 B[[10]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/oops/resolvedMethodEntry.hpp)：前 8 B 存 `Method* _method`；中间 8 B 联合体 `_entry_specific` 互斥存放 `InstanceKlass* _interface_klass`、`u2 _resolved_references_index` 或 `u2 _table_index`；尾部 8 B 打包 `_cpool_index`（2 B）、`_number_of_parameters`（2 B）、`_tos_state`（1 B）、`_flags`（1 B，含 `is_vfinal`、`is_final`、`is_forced_virtual`、`has_appendix`）及 `_bytecode1`/`_bytecode2`（各 1 B，以 `release_store`/`load_acquire` 无锁判重）。拆设双字节码槽位的原因在于同一常量池项可能同时被 `invokespecial`（检 `_bytecode1`）与 `invokevirtual`（检 `_bytecode2`）共享。

### 2.2 五类调用字节码的硬件分派路径对照

JVMS 第 6 章规范了五条调用字节码[[22]](https://docs.oracle.com/javase/specs/jvms/se25/html/jvms-6.html)。在 x86-64 模板解释器（`templateTable_x86.cpp:3234-3526`）中，五条路径的硬件指令成本阶梯分明[[6]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/cpu/x86/templateTable_x86.cpp)：

![五类方法调用字节码在分派表与开销上的硬核对照](assets/05-template-interpreter-bytecode-dispatch/fig-04.svg)

1. **`invokestatic`**：静态绑定 `Method*`，无判空直跳 `jump_from_interpreted`。
2. **`invokespecial`**：构造器、`private` 与 `super` 调用，静态绑定且入口先 `null_check`。
3. **`invokevirtual`（O(1) vtable + `is_vfinal` 快路径）**：先测 `is_vfinal_shift`，`final` 方法判空直跳；否则从对象头解出 `Klass*`（JDK 27 紧凑头从 `markWord` 高 22 位解 `narrowKlass`，详见 JVM-01），经 `lookup_virtual_method()` 单条 `movptr(method_result, Address(recv_klass, vtable_index, times_ptr, vtable_start))` 在 $`O(1)`$ 内取目标 `Method*`。单继承保证子类延续父类槽位下标，任意继承深度均仅一次内存读。
4. **`invokeinterface`（O(K) itable 线性扫描与双重校验）**：`InstanceKlass` 在 vtable 后排可变长 itable：前段 16 B 一条 `itableOffsetEntry`（8 B `InstanceKlass*` + 4 B `_offset` + 4 B 填充，以 `nullptr` 结尾），后段 8 B 一条 `itableMethodEntry`。`templateTable_x86.cpp:3338-3442` 对常规接口调用依次处理：`Object` 虚方法（`is_forced_virtual`）走 vtable；接口私有方法（`is_vfinal`）校验子类型直跳；其余先扫 `itableOffsetEntry` 验引用接口 `REFC`（防 `IncompatibleClassChangeError`），再按声明接口 `DEFC` 二次扫描取 `_offset`，加 `itable_index * 8` 得 `Method*`（为空抛 `AbstractMethodError`）。

单条 64 B 缓存行仅容 4 个 16 B `itableOffsetEntry`；实现 $`K`$ 个接口时线性扫描平均探测 $`(K + 1) / 2`$ 次：

| 实现接口数 $`K`$ | 平均比对次数 | 最坏跨 64 B 缓存行数 | 典型形态 |
|---|---|---|---|
| 1 | 1.0 次 | 1 行 | 单接口函数对象 |
| 4 | 2.5 次 | 1 行 | 常规业务服务实现 |
| 8 | 4.5 次 | 2 行 | 常用集合类视图 |
| 16 | 8.5 次 | 4 行 | 框架多能力代理 |
| 24 | 12.5 次 | 6 行 | 重型动态代理组件 |

5. **`invokehandle` 与 `invokedynamic`**：前者由 HotSpot 内部改写支撑 `MethodHandle.invokeExact`/`invoke`；后者面向动态引导链接。

### 2.3 厘清两层机制：`CompiledIC` 三态状态机 vs C2 双态去虚化

HotSpot 虚调用优化分为编译期与运行期两道防线[[13]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/code/compiledIC.cpp)[[23]](https://shipilev.net/blog/2015/black-magic-method-dispatch/)：

- **第一道防线（C2 编译期去虚化，支持 Monomorphic 与 Bimorphic）**：解释器与 C1 Tier 3 在 `MethodData`（详见 JVM-06）按 `TypeProfileWidth = 2` 采集接收者类型，`UseBimorphicInlining = true`。C2 编译时依次尝试：CHA 证明全局唯一子类时零守卫直联；观测到 1 类（Monomorphic）或 2 类（Bimorphic）实现时展开 `if/else` 类型守卫并内联目标方法；观测到 3 类以上（Megamorphic）则放弃内联，发射真实编译态 `callq` 交由运行时 `CompiledIC`。
- **第二道防线（运行时 `CompiledIC`，仅 Clean / Monomorphic / Megamorphic 三态）**：`CompiledIC` 无双态，按 `compiledIC.cpp:190-255` 流转：

![编译内联缓存三态流转仅改跳转目标并彻底消除停顿桩](assets/05-template-interpreter-bytecode-dispatch/fig-05.svg)

1. **`Clean`**：`NativeCall` 指向 `resolve_virtual_call_stub`，首次执行初始化堆外 `CompiledICData`（写入 `_speculated_method`、压缩 `_speculated_klass` 及接口 `DEFC`/`REFC`）；
2. **`Monomorphic`**：跳转目标切至推测方法的未校验入口（`code->entry_point()` 或 `c2i_unverified_entry`），比对接收者 `narrowKlass` 命中即直入；
3. **`Megamorphic`**：首次未命中（或 GC 类卸载清零 `_speculated_klass`）触发 `ic_miss`，`set_to_megamorphic()` 从 `VtableStubs` 取得共享 `VtableStub` 或 `itable stub` 永久接管。

### 2.4 JDK 23 `CompiledICData` 革命：彻底消除 `ICStub` 与 `ICBufferFull` 全局 Safepoint

JDK 22 及更早版本中，编译态调用点由装填数据的 `mov` 与跳转 `call` 两条指令组成，无法单指令原子更新，只能靠临时中转桩 `ICStub` 与定长 `ICBuffer` 过渡；多线程密集更新或并发类卸载时极易打满 `ICBuffer`，触发 `ICBufferFull` / `ICRefill` 同步全局 Safepoint 及每秒一次的周期性 Cleanup 停顿。

JDK 23 合入 PR #17495（JDK-8322630）后，首次解析即把全部元数据冻结进 `CompiledICData`（`CHeapObj<mtCode>`），此后 `nmethod` 生命周期内永不修改调用点 `mov` 数据指针，状态迁移简化为单条 `set_destination_mt_safe(entry)` 原子改写跳转目标[[25]](https://github.com/openjdk/jdk/pull/17495)，`ICStub` 与相关 Safepoint 在 OpenJDK 23–27 中全部归零。

### 2.5 证伪「超多态退回解释器」：4 条指令的 `VtableStub` 与真实代价边界

查看 `vtableStubs_x86_64.cpp:47-137` 与 Shipilëv《JVM Anatomy Quark #16》实测，可直接证伪「Megamorphic 退回解释器」的误传[[14]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/cpu/x86/vtableStubs_x86_64.cpp)[[24]](https://shipilev.net/jvm/anatomy-quarks/16-megamorphic-virtual-calls/)：

```text
VtableStub::create_vtable_stub(vtable_index) x86-64 核心指令（全程不离机器码）：
  load_klass(rax, j_rarg0, rscratch1)            # 解码 receiver Klass*（兼隐式 NPE 检查）
  mov [rax + vtable_base + vtable_index*8], rbx  # O(1) 读 vtable 得 Method*
  jmp [rbx + Method::from_compiled_offset]       # 直跳目标已编译机器码入口
```

在 Quark #16 对 300 元素数组循环调用 `a.m()`（`C1`/`C2`/`C3` 三子类轮转）的 JMH 基准中：

| 执行模式 | 300 次调用耗时（JMH 实测） | 折合单次耗时 | 相对 C2 单态倍数 |
|---|---|---|---|
| C2 优化 + Monomorphic（内联） | 325.478 ± 18.156 ns/op | 1.085 ns | 1.00× |
| C2 优化 + Megamorphic（`VtableStub`） | 1,070.304 ± 53.910 ns/op | 3.568 ns | 3.29× |
| 排除编译（解释执行）Monomorphic | 11,598.390 ± 535.593 ns/op | 38.661 ns | 35.64× |
| 排除编译（解释执行）Megamorphic | 11,787.686 ± 884.384 ns/op | 39.292 ns | 36.22× |

纯分派本身仅多出约 2.48 ns，仍比解释执行快 11.0×。真正造成数量级性能退化的，是超多态阻断了 C2 内联并连带失去逃逸分析标量替换与循环展开；若同时落在 `invokeinterface` 上，走入估计体积达 136 B 的 `create_itable_stub()` 线性扫描叠加随机接收者分支误预测，延迟才会放大至十余倍乃至二十余倍。

---

## 第 3 章 · 动态调用内核：`invokedynamic`、Bootstrap Method、`CallSite` 依赖与逆优化

### 3.1 `invokedynamic` 解耦与 16 B 零填充 `ResolvedIndyEntry`

前四条调用字节码的符号解析规则由 JVM 写死；Java 7 引入的 `invokedynamic`（操作码 `0xba`，总长 5 B）把首次链接目标方法的控制权交还给用户级 Java 引导方法（Bootstrap Method，简称 BSM）[[22]](https://docs.oracle.com/javase/specs/jvms/se25/html/jvms-6.html)。

OpenJDK 27 中，`Rewriter` 把 `invokedynamic` 操作数改写为 `_resolved_indy_entries` 数组下标。每个 `ResolvedIndyEntry`（`resolvedIndyEntry.hpp:44-52`）仅占 16 B 且零填充，比历史 32 B 统一表项省去 50.0% 空间[[11]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/oops/resolvedIndyEntry.hpp)：

```cpp
// src/hotspot/share/oops/resolvedIndyEntry.hpp:44-52 (OpenJDK 27)
class ResolvedIndyEntry {
  Method* _method;               // 8 B: 适配器方法 (如 linkToCallSite)
  u2 _resolved_references_index; // 2 B: resolved_references[] 中 appendix (CallSite) 下标
  u2 _cpool_index;               // 2 B: 原始常量池下标
  u2 _number_of_parameters;      // 2 B: 适配器参数槽数
  u1 _return_type;               // 1 B: 返回值 TosState
  u1 _flags;                     // 1 B: bit0=resolution_failed, bit1=has_appendix
};
```

`fill_in()` 先写齐参数数、返回态与标志位，最后调用 `AtomicAccess::release_store(&_method, m)` 发布；读取端调用 `AtomicAccess::load_acquire(&_method)`，全路径无锁即可保证内存可见性。

### 3.2 首次链接全时序：`BootstrapInfo`、BSM 上调与并发胜出

首次执行 `invokedynamic` 时，解释器见 `_method == nullptr`，经 `InterpreterRuntime::resolve_invokedynamic` 进入 `BootstrapInfo`（`bootstrapInfo.cpp`）四步链接：

![动态调用首次链接经引导方法与调用点锁定目标句柄](assets/05-template-interpreter-bytecode-dispatch/fig-06.svg)

1. **查已链接或历史错误**：检查是否已被抢先填满，或置 `resolution_failed`（重抛 `ResolutionErrorTable` 缓存异常）。
2. **解包引导描述符（`resolve_bsm`）**：解析 `BootstrapMethods` 中的 BSM 句柄、名称、`MethodType` 与静态参数。
3. **上调 `MethodHandleNatives.linkCallSite`**：切回 Java 层执行 BSM，取得 `CallSite` 与编译好的 `LambdaForm` 适配方法。
4. **原子发布与并发裁决**：将 `CallSite` 作为 `appendix` 写入 `_resolved_references` 并原子发布 `_method`。并发首次触发允许 BSM 多次执行，但仅首份写入胜出，其余丢弃。

链接落定后，后续千万次调用再不触碰 BSM：模板解释器取 `ResolvedIndyEntry::_method`，将 `appendix` 压在参数尾部直跳目标。

### 3.3 `CallSite` 三子类与 `Compile_lock` 逆优化传导链

`java.lang.invoke.CallSite`（`CallSite.java:89`）在现代 JDK 中声明为 `abstract sealed class CallSite permits ConstantCallSite, MutableCallSite, VolatileCallSite`[[17]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/lang/invoke/CallSite.java)：

- **`ConstantCallSite`**：构造期经 `UNSAFE.storeStoreFence()` 永久冻结 `target`，C2 将其视作编译期常量，全链路内联折叠至目标方法体，零依赖记录、性能持平 `invokestatic`。Lambda 与字符串拼接全部使用该类。
- **`MutableCallSite` / `VolatileCallSite`**：允许运行期调用 `setTarget()` 更换同签名目标（前者普通语义需 `syncAll()` 跨线程同步，后者带 volatile 语义）。C2 仍会乐观内联当前目标并在 `CallSiteContext` 中登记 `nmethod` 依赖。

一旦运行期改写可变调用点目标，调用链直坠 `src/hotspot/share/prims/methodHandles.cpp:1215-1240`[[18]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/prims/methodHandles.cpp)：

```cpp
// src/hotspot/share/prims/methodHandles.cpp:1215-1228 (OpenJDK 27)
JVM_ENTRY(void, MHN_setCallSiteTargetNormal(JNIEnv* env, jobject igcls,
                                            jobject call_site_jh, jobject target_jh)) {
  Handle call_site(THREAD, JNIHandles::resolve_non_null(call_site_jh));
  Handle target   (THREAD, JNIHandles::resolve_non_null(target_jh));
  DeoptimizationScope deopt_scope;
  {
    MutexLocker mu(thread, Compile_lock);
    MethodHandles::mark_dependent_nmethods(&deopt_scope, call_site, target);
    java_lang_invoke_CallSite::set_target(call_site(), target());
    deopt_scope.deoptimize_marked();
  }
}
```

![可变调用点改写目标即经编译锁触发依赖方法批量逆优化](assets/05-template-interpreter-bytecode-dispatch/fig-07.svg)

每次 `setTarget()` 都需争抢全局 `Compile_lock`（阻塞并发 JIT 编译）、遍历标记全部依赖该调用点的 `nmethod` 并批量逆优化回解释器。若脚本引擎在热路径反复改写可变调用点，锁争用与逆优化风暴会把吞吐直接压回解释级（逆优化帧重建与风暴治理见 JVM-08）。

---

## 第 4 章 · 演进与实践：`LambdaMetafactory` 与 `StringConcatFactory` 的三代架构跃迁

JDK 8 Lambda 与 JDK 9 字符串拼接（JEP 280）[[19]](https://openjdk.org/jeps/280)在 JDK 8 → JDK 15 → JDK 24–27 走完了同一条收敛路线：淘汰 `Unsafe.defineAnonymousClass` 与内置 ASM，全面统一至 JEP 371 Hidden Classes 与 JEP 484 Class-File API[[20]](https://openjdk.org/jeps/371)。

![字符串拼接与拉姆达工厂演进至标准类文件接口隐藏类](assets/05-template-interpreter-bytecode-dispatch/fig-08.svg)

### 4.1 `InnerClassLambdaMetafactory`：无捕获单例、CDS 复用与 `STRONG_LOADER_LINK`

`javac` 将 Lambda 函数体编为宿主类私有合成方法（如 `lambda$process$0`），在创建点发射 `invokedynamic` 调 `LambdaMetafactory`。OpenJDK 27 的 `InnerClassLambdaMetafactory` 按四步收口[[15]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/lang/invoke/InnerClassLambdaMetafactory.java)：

1. **优先命中 CDS / AOT 归档（`spinInnerClass`）**：查 `LambdaProxyClassArchive.find(...)`，命中即零字节码生成直载代理类（详见 JVM-04）。
2. **Class-File API 生成字节码**：未命中时调 `java.lang.classfile.ClassFile.of().build(...)` 生成实现类；排障可加 `-Djdk.invoke.LambdaMetafactory.dumpProxyClassFiles=true` 落盘。
3. **以 `NESTMATE_CLASS | STRONG_LOADER_LINK` 定义隐藏类**：前者令代理类加入宿主访问控制巢直调私有方法，后者将隐藏类强锚定在宿主 `ClassLoader` 上——只要 `AppClassLoader` 存活便永不卸载，在动态循环构造 `CallSite` 的框架中易引发压缩类空间泄漏。
4. **无捕获单例与捕获态构造器分流**：无捕获（`parameterCount() == 0`）预建单例（或 `LAMBDA_INSTANCE$`）并返回 `ConstantCallSite(MethodHandles.constant(...))`，零堆分配；捕获态返回构造器句柄，分配短命代理对象（可由 C2 逃逸分析标量替换消除，详见 JVM-07）。

### 4.2 `StringConcatFactory`：从句柄组合树到 JDK 24–27 `InlineHiddenClassStrategy`

JDK 8 `javac` 静态写死 `StringBuilder` 链，老 `.class` 文件无法享受 JDK 9 Compact Strings（详见 JVM-03）的预估长度单次分配红利。JEP 280 将 `+` 改写为 `invokedynamic` 调用 `StringConcatFactory.makeConcatWithConstants`，以 `\u0001`（`TAG_ARG`）与 `\u0002`（`TAG_CONST`）编排拼接配方 `recipe`[[16]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/lang/invoke/StringConcatFactory.java)[[19]](https://openjdk.org/jeps/280)。

JDK 9–23 并存高冷启动开销的 `MethodHandle` 组合器树与退化 `StringBuilder` 双轨策略；JDK 24 合入 PR #20273（JDK-8336856）后，OpenJDK 27 全面收敛至基于 Class-File API 的 `InlineHiddenClassStrategy`[[16]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/lang/invoke/StringConcatFactory.java)[[26]](https://github.com/openjdk/jdk/pull/20273)：按参数形态经 `SoftReference` 缓存复用 `java.lang.String$$StringConcat` 隐藏类，安装在 `java.lang` 内直调 `StringConcatHelper` 与无拷贝内部构造器，一次算清最终 `coder` 与精确总长并直写单一 `byte[]`。源码固定三道行为边界（`StringConcatFactory.java:121-149, 818-819`）：`MAX_INDY_CONCAT_ARG_SLOTS = 200`（超限由 `javac` 拆段）、`FORCE_INLINE_THRESHOLD = 16`（`< 16` 参标注 `@ForceInline`，达 16 参降级防撑爆调用方编译预算）、`CACHE_THRESHOLD = 256`（超限改静态无缓存拼接）；`java.base` 内部为防循环初始化仍沿用 `StringBuilder`。

---

## 第 5 章 · 典型故障与公开事故：超多态悬崖、强锚定隐藏类泄漏与动态链接死锁

### 5.1 【公开事故】Google Guava `ImmutableList` 三态子类击穿双态内联上限：从 90.7 ns 到 2,061.3 ns 的超多态分派悬崖

- **事件与出处**：Google Guava 公开缺陷 `google/guava#1268`（2013 年 1 月 Travis Downs 报告，Guava 团队确认并调整子类体系）[[27]](https://github.com/google/guava/issues/1268)。
- **现象**：早期 Guava 将 `ImmutableList` 拆分为 `EmptyImmutableList`（0 元素）、`SingletonImmutableList`（1 元素）与 `RegularImmutableList`（2 元素及以上）。对 100 个长度分布于 `[minSize, 4]` 的列表循环调用 `size()` 时，混入 0 元素列表即现断崖：

| 数组声明与字节码 | 列表类型 | `minSize=3`（单态） | `minSize=2`（单态） | `minSize=1`（双态） | `minSize=0`（3 类超多态） | 相对 `ArrayList` 倍数 |
|---|---|---|---|---|---|---|
| `ArrayList[]`（`invokevirtual`） | `ArrayList` | 60.7 ns | 60.6 ns | 60.6 ns | 60.9 ns | 1.00× |
| `ImmutableList[]`（`invokevirtual`） | `ImmutableList` | 90.7 ns | 90.7 ns | 107.4 ns | 1,169.0 ns | 19.20× |
| `List[]`（`invokeinterface`） | `ArrayList` | 90.8 ns | 90.7 ns | 90.8 ns | 90.6 ns | 1.00× |
| `List[]`（`invokeinterface`） | `ImmutableList` | 90.7 ns | 90.6 ns | 115.2 ns | 2,061.3 ns | 22.75× |

- **根因与处置**：`minSize=1` 仍落于 `TypeProfileWidth = 2` 双态内联内；`minSize=0` 混入第三种子类永久击穿双态上限，C2 退入 Megamorphic：`ImmutableList[]` 经 `VtableStub` 跃升至 1,169.0 ns（单态 12.89×、`ArrayList` 19.20×），`List[]` 经 `itable stub` 线性扫描跃升至 2,061.3 ns（超多态 `invokevirtual` 的 1.76×、`ArrayList` 的 22.75×）。类型剖析污染具有粘滞性，一旦触发便持续至重编或重启。Guava 随后移除 `EmptyImmutableList`、复用 `RegularImmutableList.EMPTY`，把混合调用压回双态。

### 5.2 【公开事故】FasterXML Jackson Blackbird 与 JDK 15+ `LambdaMetafactory` 强锚定隐藏类：200 万类泄漏与 Compressed Class Space OOM

- **事件与出处**：FasterXML `jackson-modules-base#147`（2021–2023，Carter Kozak 报告）及关联 OpenJDK PR #12493（JDK-8302154，2023）[[28]](https://github.com/FasterXML/jackson-modules-base/issues/147)[[29]](https://github.com/openjdk/jdk/pull/12493)。
- **现象**：常驻 10,000–20,000 类的服务升级 Java 15 并启用 Blackbird 后，加载类数单调攀升至逼近 2,000,000 个并抛出 `java.lang.OutOfMemoryError: Compressed class space` 崩溃；多位 JDK 17.0.3 + Kotlin 1.6.21 生产团队亦复现同类 OOM。
- **根因与演进**：Blackbird 一代为每个 Bean 属性调 `LambdaMetafactory.metafactory()` 生成访问器。JDK 11 下 `Unsafe.defineAnonymousClass` 匿名类可随临时 `ObjectMapper` 卸载；JDK 15 起 `InnerClassLambdaMetafactory` 改以 `STRONG_LOADER_LINK` 定义隐藏类，使所有动态 `$$Lambda` 类永久强锚定在宿主 `AppClassLoader` 上。按请求新建 `ObjectMapper` 时 200 万隐藏类永不卸载，直接击穿默认 1 GiB `CompressedClassSpaceSize`（JDK 27 紧凑头亦逼近 419 万 `narrowKlass` 上限，详见 JVM-01）。OpenJDK 维持强链接语义；Jackson 2.x 警示复用 `ObjectMapper` 单例，面向 Java 25+ 的 Jackson 3.3 则改用 JEP 484 Class-File API 生成弱关联隐藏类随 mapper 自由卸载。

### 5.3 【公开事故】Scala `invokedynamic` Lambda 提升与宿主类 `<clinit>` 初始化锁互锁死锁

- **事件与出处**：Scala 编译器公开缺陷 `scala/bug#9076`（2015–2020，Scala 2.12 切换 JVM `invokedynamic` Lambda 编码后暴露）[[30]](https://github.com/scala/bug/issues/9076)。
- **现象与根因**：在 `object` 单例初始化块内借助自定义 `Spliterator` 发起并行 `Stream` 或 `Future` 并传入 Lambda，单线程正常，开启并发后永久挂死。旧匿名内部类将 Lambda 放入独立 `Outer$1.class` 无需等宿主类初始化；切换 `invokedynamic` 后 Lambda 体被提升为宿主类 `Outer` 的 `private static` 合成方法。主线程 T1 持 `Outer` 的 `<clinit>` 锁等待工作线程 T2，而 T2 经代理类回调宿主合成方法被 JVM 阻塞在 `Outer` 的 `<clinit>` 锁上，形成互锁死锁。任何 Java 代码在 `static { ... }` 内用 `parallelStream()` 同步等待本类 Lambda 均会复现。

### 5.4 【示意】订单风控引擎三层分派退化与强锚定隐藏类泄漏算例

> 以下为按机制构造的示意场景，数字为算例（全部计算由 `calc/05.py` 确定性复算）。

设某支付前置订单风控引擎定义统一接口 `interface RiskRule { boolean evaluate(OrderCtx ctx); }`，单实例峰值 50,000 笔/秒、每笔执行 120 条规则，即该 `invokeinterface` 调用点承受 $`50,000 \times 120 = 6,000,000`$ 次/秒（6.0 M calls/s）分派。同时每分钟因规则热发布触发 20 次临时序列化器重建，每次新建内部调用 `LambdaMetafactory` 的 `ObjectMapper` 产生 60 个强锚定隐藏类（净增 1,200 类/分）。

![线上分派退化与隐藏类泄漏的四步定位决策树](assets/05-template-interpreter-bytecode-dispatch/fig-09.svg)

对照三组状态演变：

1. **基线态（双态内联）**：仅 2 类规则实现，落在 `TypeProfileWidth = 2` 内联窗口内，单次调用按 1.1 ns 估算，6.0 M calls/s 消耗 $`6.0 \times 10^6 \times 1.1\text{ ns} = 6.60\text{ ms/s}`$（占单核 0.66%）。
2. **超多态退化态（8 类实现 + 16 接口）**：8 类规则混入同一循环，且基类叠加框架标记接口后展平实现 16 个接口（`itable` 线性扫描平均探测 8.5 项、最坏跨 4 条 64 B 缓存行）。调用点失去内联与标量替换，单次调用升至 18.0 ns，仅分派本身即耗 $`108.00\text{ ms/s}`$（占单核 10.80%，相对基线放大 16.36×）。
3. **压缩类空间耗尽倒计时**：默认 `CompressedClassSpaceSize = 1 GiB`（1,073,741,824 B），按每隐藏类占 1,024 B、有效利用率 80%（扣 Metachunk 碎片）并减基线 20,000 业务类，剩余可用槽位为：

$$
N_{\text{avail}} = \left\lfloor \frac{1,073,741,824 \times 0.80}{1,024} \right\rfloor - 20,000 = 818,860\text{ 个}
$$

以 1,200 类/分速率增长，触发 `OutOfMemoryError: Compressed class space` 的倒计时为：

$$
T_{\text{OOM}} = \frac{818,860}{1,200 \times 60} \approx 11.37\text{ 小时}
$$

将 8 类微规则按类型分桶收敛至 ≤ 2 类接收者，并将 `ObjectMapper` 提升为全局单例，即可同步化解 CPU 退化与压缩类空间泄漏。

---

## 第 6 章 · Runbook：模板解释、虚分派与 `invokedynamic` 生产排查清单

- [ ] **核查解释滞留与 CodeCache 停编**：运行 `jcmd <pid> Compiler.codecache` 与 `Compiler.queue`；预热 5 分钟后剩余低于 10% 或火焰图 `Interpreter` 帧超 5%，排查误配 `-Xint`/`-XX:-TieredCompilation` 或停编，按需调大 `-XX:ReservedCodeCacheSize`。
- [ ] **审计解释器代码区与启动耗时**：开启 `-Xlog:startuptime=info` 观察 `Interpreter generation`（常态 < 5 ms），经 `jcmd <pid> Compiler.codelist` 核对 `Interpreter` StubQueue（x86-64 256 KiB + 对齐预留、aarch64 200 KiB），排除非 product 构建 4× 膨胀。
- [ ] **诊断冷路径 `StackOverflowError`**：统计异常栈同名帧数；冷态 3,000–6,500 层即溢出（解释帧 160–336 B，`-Xss1m` 有效栈 984 KiB）时改写为显式栈迭代，避免盲目调大 `-Xss`。
- [ ] **定位 `VtableStub` / `itable stub` 热点**：用 `asprof -d 30 -e cpu -f flame.html <pid>` 采混合火焰图；`vtable chunks`、`itable stub` 与 `handle_ic_miss` 合计超 CPU 3% 即转入内联审计。
- [ ] **核验调用点是否击穿 `TypeProfileWidth=2`**：灰度开 `-XX:+UnlockDiagnosticVMOptions -XX:+PrintInlining`（或 JFR `jdk.CompilerInlining`），查高频循环 `virtual call` 未内联项；接收者 ≥ 3 且超百万次/秒时合并子类或分桶压回双态。
- [ ] **审查超多态目标类展平接口数 $`K`$**：对不可消超多态 `invokeinterface` 接收者跑 `jcmd <pid> VM.class_hierarchy -i <ClassName>`；$`K > 8`$（跨 ≥ 2 缓存行）时评估改抽象基类走 O(1) vtable。
- [ ] **排查旧版 JDK `ICBufferFull` 停顿**：开 `-Xlog:safepoint=info` 统计 10 分钟内 `ICBufferFull` / `Cleanup` 次数；JDK 17/21 每分钟超 10 次即规划升级 JDK 23–27 启用 `CompiledICData` 归零停顿。
- [ ] **观测 `$$Lambda` 与 `$$StringConcat` 隐藏类增速**：间隔 5 分钟两次跑 `jcmd <pid> VM.class_hierarchy | grep -E '\$\$Lambda|\$\$StringConcat' | wc -l` 与 `VM.metaspace summary`；稳态持续 > 100 个/分或压缩类空间 > 75% 即告警，排查循环内新建 `ObjectMapper` 或动态 `CallSite`。
- [ ] **核对 `LambdaMetafactory` CDS 命中**：冷启动敏感服务开 `-Xlog:cds+lambda=info`，确认命中 `LambdaProxyClassArchive`；未命中时查是否启用了 `disableEagerInitialization=true` 或非标准句柄。
- [ ] **审计大字符串拼接阈值**：用 `javap -v -p <Class>` 核对热路径 `makeConcatWithConstants` 参数数；达 ≥ 16 参（失 `@ForceInline`）或逼近 200 槽上限时改写为预估容量 `StringBuilder`。
- [ ] **监控 `MutableCallSite` / `VolatileCallSite` 逆优化风暴**：采 JFR `jdk.Deoptimization`（或 `-Xlog:deoptimization=info`）；`call_site_target_value` 逆优化超 5 次/分或伴 `Compile_lock` 争用时，排查热路径 `setTarget()` 并改用 `ConstantCallSite` 或两级缓存。
- [ ] **定位 `<clinit>` 与 `invokedynamic` 死锁**：挂死时跑 `jcmd <pid> Thread.print -l`，核查「线程停 `<clinit>` 等并发流，工作线程停 `$$Lambda` 回调宿主合成方法」互锁对，将并发任务移出静态块。

---

## 延伸阅读

- **本书相邻章节**：
  - [JVM-01｜对象、类与字节码容器｜oop-klass 二分模型、64 位对象头与 Compact Object Headers（Lilliput）](./01-oop-klass-compact-headers.md)（解释器 `load_klass` 解码 22 位 `narrowKlass` 与 419 万类上限的对象头基础）
  - [JVM-04｜对象、类与字节码容器｜CDS 归档、AOT Cache 与 Project Leyden 启动预热加速](./04-aot-cache-cds-leyden.md)（`_nofast_*` 只读字节码与 `LambdaProxyClassArchive` 归档加速冷启动）
  - [JVM-06｜解释执行与分层 JIT｜分层编译五级状态机、MethodData 剖析与 CodeCache 治理](./06-tiered-compilation-c1-profiling.md)（接续解释帧 `mdp` 与调用计数器溢出，拆解 Tier 0→3→4 编译升级与 CodeCache 分段治理）
  - [JVM-08｜解释执行与分层 JIT｜逆优化（Uncommon Trap）、栈上替换 OSR 与 Intrinsic 向量化](./08-deoptimization-osr-intrinsics.md)（拆解 `MutableCallSite` 目标变更与 CHA 失效后如何从编译帧展开回多个解释栈帧）
  - [JVM-12｜内存模型、锁与虚拟线程｜Virtual Threads、Continuation 冻结/解冻与 synchronized 无 Pinning 演进](./12-virtual-threads-continuations-pinning.md)（解释帧相对偏移 `locals`/`monitor_block_top` 支撑 `stackChunkOop` 零重定位冻结与解冻）
- **兄弟书横向对照**：
  - [Python 源码长卷](https://zyaochen.github.io/python-source-scroll/)（对照 CPython 3.15.3 字节码分派循环与 PEP 659 自适应特化内联缓存）
  - [Go 源码长卷](https://zyaochen.github.io/go-source-scroll/)（对照 Go 编译期生成 `itab` 接口表与 AOT 静态编译模型下的虚分派权衡）
  - [Rust 源码长卷](https://zyaochen.github.io/rust-source-scroll/)（对照 Rust 静态单态化泛型 vs `dyn Trait` 胖指针虚表分派）
  - [SRE-Runtime](https://zyaochen.github.io/sre-runtime/) 与 [SRE-System](https://zyaochen.github.io/sre-system/)（多语言运行时 BTB 分支预测、L1d 缓存行对齐与原生栈保护页排障手册）

---

## 参考文献

[1] OpenJDK 27 (`jdk-27.0.1.1-ga`). HotSpot `src/hotspot/share/interpreter/templateTable.hpp` (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/interpreter/templateTable.hpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/interpreter/templateTable.hpp)

[2] OpenJDK 27 (`jdk-27.0.1.1-ga`). HotSpot `src/hotspot/share/interpreter/templateTable.cpp` (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/interpreter/templateTable.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/interpreter/templateTable.cpp)

[3] OpenJDK 27 (`jdk-27.0.1.1-ga`). HotSpot `src/hotspot/share/interpreter/templateInterpreter.hpp` (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/interpreter/templateInterpreter.hpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/interpreter/templateInterpreter.hpp)

[4] OpenJDK 27 (`jdk-27.0.1.1-ga`). HotSpot `src/hotspot/share/interpreter/templateInterpreter.cpp` (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/interpreter/templateInterpreter.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/interpreter/templateInterpreter.cpp)

[5] OpenJDK 27 (`jdk-27.0.1.1-ga`). HotSpot `src/hotspot/share/interpreter/templateInterpreterGenerator.cpp` (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/interpreter/templateInterpreterGenerator.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/interpreter/templateInterpreterGenerator.cpp)

[6] OpenJDK 27 (`jdk-27.0.1.1-ga`). HotSpot `src/hotspot/cpu/x86/templateTable_x86.cpp` (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/cpu/x86/templateTable_x86.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/cpu/x86/templateTable_x86.cpp)

[7] OpenJDK 27 (`jdk-27.0.1.1-ga`). HotSpot `src/hotspot/cpu/x86/templateInterpreterGenerator_x86.cpp` (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/cpu/x86/templateInterpreterGenerator_x86.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/cpu/x86/templateInterpreterGenerator_x86.cpp)

[8] OpenJDK 27 (`jdk-27.0.1.1-ga`). HotSpot `src/hotspot/cpu/x86/frame_x86.hpp` (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/cpu/x86/frame_x86.hpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/cpu/x86/frame_x86.hpp)

[9] OpenJDK 27 (`jdk-27.0.1.1-ga`). HotSpot `src/hotspot/share/oops/cpCache.hpp` (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/oops/cpCache.hpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/oops/cpCache.hpp)

[10] OpenJDK 27 (`jdk-27.0.1.1-ga`). HotSpot `src/hotspot/share/oops/resolvedMethodEntry.hpp` (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/oops/resolvedMethodEntry.hpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/oops/resolvedMethodEntry.hpp)

[11] OpenJDK 27 (`jdk-27.0.1.1-ga`). HotSpot `src/hotspot/share/oops/resolvedIndyEntry.hpp` (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/oops/resolvedIndyEntry.hpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/oops/resolvedIndyEntry.hpp)

[12] OpenJDK 27 (`jdk-27.0.1.1-ga`). HotSpot `src/hotspot/share/oops/method.hpp` (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/oops/method.hpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/oops/method.hpp)

[13] OpenJDK 27 (`jdk-27.0.1.1-ga`). HotSpot `src/hotspot/share/code/compiledIC.cpp` (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/code/compiledIC.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/code/compiledIC.cpp)

[14] OpenJDK 27 (`jdk-27.0.1.1-ga`). HotSpot `src/hotspot/cpu/x86/vtableStubs_x86_64.cpp` (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/cpu/x86/vtableStubs_x86_64.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/cpu/x86/vtableStubs_x86_64.cpp)

[15] OpenJDK 27 (`jdk-27.0.1.1-ga`). `src/java.base/share/classes/java/lang/invoke/InnerClassLambdaMetafactory.java` (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/lang/invoke/InnerClassLambdaMetafactory.java](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/lang/invoke/InnerClassLambdaMetafactory.java)

[16] OpenJDK 27 (`jdk-27.0.1.1-ga`). `src/java.base/share/classes/java/lang/invoke/StringConcatFactory.java` (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/lang/invoke/StringConcatFactory.java](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/lang/invoke/StringConcatFactory.java)

[17] OpenJDK 27 (`jdk-27.0.1.1-ga`). `src/java.base/share/classes/java/lang/invoke/CallSite.java` (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/lang/invoke/CallSite.java](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/lang/invoke/CallSite.java)

[18] OpenJDK 27 (`jdk-27.0.1.1-ga`). HotSpot `src/hotspot/share/prims/methodHandles.cpp` (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/prims/methodHandles.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/prims/methodHandles.cpp)

[19] Aleksey Shipilëv / OpenJDK. JEP 280: Indify String Concatenation (2017) [https://openjdk.org/jeps/280](https://openjdk.org/jeps/280)

[20] Mandy Chung / OpenJDK. JEP 371: Hidden Classes (2020) [https://openjdk.org/jeps/371](https://openjdk.org/jeps/371)

[21] Brian Goetz, Adam Sotona / OpenJDK. JEP 484: Class-File API (2025) [https://openjdk.org/jeps/484](https://openjdk.org/jeps/484)

[22] Tim Lindholm, Frank Yellin, Gilad Bracha, Alex Buckley, Daniel Smith / Oracle. The Java Virtual Machine Specification, Java SE 25 Edition — Chapter 6: The Java Virtual Machine Instruction Set (2025) [https://docs.oracle.com/javase/specs/jvms/se25/html/jvms-6.html](https://docs.oracle.com/javase/specs/jvms/se25/html/jvms-6.html)

[23] Aleksey Shipilëv. The Black Magic of (Java) Method Dispatch (2015) [https://shipilev.net/blog/2015/black-magic-method-dispatch/](https://shipilev.net/blog/2015/black-magic-method-dispatch/)

[24] Aleksey Shipilëv. JVM Anatomy Quark #16: Megamorphic Virtual Calls (2019) [https://shipilev.net/jvm/anatomy-quarks/16-megamorphic-virtual-calls/](https://shipilev.net/jvm/anatomy-quarks/16-megamorphic-virtual-calls/)

[25] Erik Österlund / OpenJDK. JDK-8322630: Remove ICStubs and related safepoints (PR #17495) (2024) [https://github.com/openjdk/jdk/pull/17495](https://github.com/openjdk/jdk/pull/17495)

[26] Shaojin Wen, Claes Redestad / OpenJDK. JDK-8336856: Efficient hidden class-based string concatenation strategy (PR #20273) (2024) [https://github.com/openjdk/jdk/pull/20273](https://github.com/openjdk/jdk/pull/20273)

[27] Travis Downs / Google Guava. Issue #1268: Guava ImmutableList (and others) offer awful performance in some cases due to size-optimized specializations (2013) [https://github.com/google/guava/issues/1268](https://github.com/google/guava/issues/1268)

[28] Carter Kozak / FasterXML Jackson (`jackson-modules-base`). Issue #147: Metaspace/class leak using blackbird (2021–2023) [https://github.com/FasterXML/jackson-modules-base/issues/147](https://github.com/FasterXML/jackson-modules-base/issues/147)

[29] Volker Simonis / OpenJDK. JDK-8302154: Hidden classes created by LambdaMetaFactory can't be unloaded (PR #12493) (2023) [https://github.com/openjdk/jdk/pull/12493](https://github.com/openjdk/jdk/pull/12493)

[30] Scala Compiler (`scala/bug`). Issue #9076: Lambda in REPL (using object-wrappers) + concurrency = deadlock (2015–2020) [https://github.com/scala/bug/issues/9076](https://github.com/scala/bug/issues/9076)

---

上一篇：[JVM-04｜对象、类与字节码容器｜CDS 归档、AOT Cache 与 Project Leyden 启动预热加速](./04-aot-cache-cds-leyden.md) · [目录](./README.md) · 下一篇：[JVM-06｜解释执行与分层 JIT｜分层编译五级状态机、MethodData 剖析与 CodeCache 治理](./06-tiered-compilation-c1-profiling.md)
