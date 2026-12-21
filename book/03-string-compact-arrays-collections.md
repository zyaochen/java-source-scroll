# JVM-03｜对象、类与字节码容器｜String 压缩编码、StringTable 驻留与 HashMap/ConcurrentHashMap 内核

> **一句话**：Java 进程堆内占比最高的字符与键值容器，在 OpenJDK 27 中完成了从对象存储到并发控制的全栈重构：Compact Strings 叠加 8 B 紧凑对象头将短 ASCII 字符串与哈希节点压缩至对齐极限，并发 `StringTable` 将扩容与弱引用清理移出全局安全点，`HashMap` 与 `ConcurrentHashMap` 则靠泊松树化、桶头锁、协作迁移与 `@Contended` 分片计数将争用隔离在单个桶与单条缓存行之内。
>
> 🎯 **这篇文档解决什么问题**：线上服务频发三类隐蔽退化——纯英文字符串缓存因混入单个中文或表情符号导致堆占用翻倍、高基数业务键误调 `String.intern()` 拖慢解析吞吐并推高 GC 停顿与原生内存、`ConcurrentHashMap.computeIfAbsent` 嵌套回调在重启后随机抛出 `Recursive update` 或触发死锁。本文对齐 OpenJDK 27（`jdk-27.0.1.1-ga`）源码，从布局、时序、成本与事故给出可复算的量化边界与排障清单。
>
> 使用方式：按结构、时序、成本与演进四维阅读，所有字节数、概率与步长均由配套纯标准库复算脚本验证。文中公开资料核对于 2026 年 12 月。

## 导读 · 先给结论

- **结论 1（双层紧凑叠加压低字符与数组体积）**：JEP 254 Compact Strings 用 `byte[] value` 与 1 字节 `coder` 取代 `char[]`[[1]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/lang/String.java)[[12]](https://openjdk.org/jeps/254)，叠加 JDK 27 通过 JEP 534（延续 JDK 25 JEP 519）默认开启的 8 B 紧凑对象头（`UseCompactObjectHeaders = true`）[[8]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/globals.hpp)[[15]](https://openjdk.org/jeps/519)，`byte[]` 数组头由 16 B 缩至 12 B[[7]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/oops/arrayOop.hpp)，1000 万条 36 字符 UUID 的堆占用从 JDK 8 的 1068.1 MiB 降至 686.6 MiB（减少 35.7%）；但混入 1 个大于 `0xFF` 的字符即令 256 字符字符串从 296 B 跃升至 552 B（增加 86.5%）。
- **结论 2（`hashIsZero` 与 `@Stable` 消除零哈希重算并支持常量折叠）**：JDK 13 引入 `hashIsZero` 标志位终结了空串与 `f5a5a608`、`pollinating sandboxes` 等真零哈希字符串的每次线性重算[[19]](https://bugs.openjdk.org/browse/JDK-8221836)；JDK 25 为 `String.hash` 标注 `@Stable` 以供 JIT 常量折叠[[20]](https://bugs.openjdk.org/browse/JDK-8354300)，同时保留 `hashIsZero` 不加注解以维持无内存屏障下的良性数据竞争不变量。
- **结论 3（并发 `StringTable` 已移出安全点，但仍不宜作高基数去重池）**：JDK 11 起 HotSpot 将 `StringTable` 改为 `ConcurrentHashTable` 并由 `OopStorage` 托管弱根[[5]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/classfile/stringTable.cpp)[[21]](https://bugs.openjdk.org/browse/JDK-8195097)，默认起始 65536 桶、上限 $`2^{24}`$（16777216 桶），由 `ServiceThread` 按负载因子 2.0 扩容与 0.5 死条目水位异步清理。但跨 JNI 与原生内存成本仍在，5000 万条动态驻留字符串会触顶桶上限并消耗约 1272.4 MiB 原生内存。
- **结论 4（`HashMap` 用 8/6/64 三阈值与 24 B 节点平衡空间与最坏复杂度）**：随机哈希且负载因子 0.75 下，平均桶长遵循 $`\lambda = 0.5`$ 的泊松分布，单桶达到 8 个节点的概率仅为 $`5.92 \times 10^{-8}`$[[10]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/util/HashMap.java)。JEP 180 仅在桶长达到 8 且容量不低于 64 时才将 24 B 的普通 `Node`（JDK 27 较 JDK 24 的 32 B 减少 25.0%）转为 56 B 的 `TreeNode`，将 65536 条同哈希碰撞键的插入比较次数由 21.47 亿次压低 2048 倍至约 104.9 万次[[16]](https://openjdk.org/jeps/180)。
- **结论 5（`ConcurrentHashMap` 将争用压到桶头与 272 B 填充槽，唯独畏惧递归回写）**：JDK 8 重写废除 `Segment` 分段锁后[[17]](https://openjdk.org/jeps/155)，读路径全程无锁、空桶走 CAS、非空桶锁单个桶头节点、扩容靠 `ForwardingNode` 导流读请求并按步长 $`\max(\lfloor(n \gg 3) / N_{\text{CPU}}\rfloor, 16)`$ 多线程协助迁移、计数靠 `@Contended` `CounterCell`（272 B，含前后 128 B 填充）消除伪共享[[11]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/util/concurrent/ConcurrentHashMap.java)[[18]](https://openjdk.org/jeps/142)。但 `computeIfAbsent` 在空桶写入 `ReservationNode`（`RESERVED = -3`）占位，回调内再改同表并发生同桶碰撞时，JDK 8 陷入死循环[[24]](https://bugs.openjdk.org/browse/JDK-8062841)，JDK 9 及以上抛出 `IllegalStateException: Recursive update`[[30]](https://github.com/micronaut-projects/micronaut-core/issues/5469)。

全文沿结构、时序、成本、演进四条坐标轴推进：先拆解 `String` 双编码内存布局与无屏障哈希缓存状态机，再追踪 HotSpot `StringTable` 跨 JNI 查插、弱根回收与 `ServiceThread` 并发维护时序，随后深入 `HashMap` 与 `ConcurrentHashMap` 的位运算散列、红黑树升降级、协作扩容与分片计数，最后以三起公开事故与一套 400 万条缓存算例固化线上诊断清单。

![字符串与哈希表四代演进把内存与锁边界压到桶级](assets/03-string-compact-arrays-collections/fig-01.svg)

| 章节 | 回答的线上问题 | 核心机制 | 首选工具 |
|---|---|---|---|
| 第 1 章 | 为何纯 ASCII 缓存混入 1 个汉字后堆占用翻倍，零哈希串如何免去重复扫描 | JEP 254 `byte[] + coder`、JEP 519 12 B 数组头、`inflateToUTF16`、`hashIsZero`、`@Stable` | `jcmd GC.class_histogram`、JOL |
| 第 2 章 | `String.intern()` 为何拖慢解析与 GC，JDK 27 并发 `StringTable` 何时扩容与重哈希 | `ConcurrentHashTable`、`OopStorage` 弱根、`ServiceThread`、`HalfSipHash-32`、JEP 192 | `jcmd VM.stringtable`、`-Xlog:stringtable=debug` |
| 第 3 章 | `HashMap` 为何定 8/6/64 三阈值，如何无重算拆分桶，预估容量为何多扩一次 | 扰动哈希、泊松分布、`TreeNode`、`oldCap` 单比特拆分、`HashMap.newHashMap` | Eclipse MAT、JMH、`jmap -histo` |
| 第 4 章 | `ConcurrentHashMap` 如何无锁读与协助扩容，`computeIfAbsent` 为何引发递归异常 | `ForwardingNode`、`sizeCtl` 邮戳、`TreeBin` 寄生读写锁、`@Contended CounterCell`、`ReservationNode` | `jcmd Thread.print`、async-profiler |
| 第 5 章 | 真实事故如何击穿哈希容器与字符串池，单字符膨胀叠加滥用驻留消耗多少 RSS | CVE-2011-4858、Jackson `InternCache`、Micronaut `RequestCustomScope`、400 万路由算例 | `jcmd VM.native_memory`、堆转储分析 |
| 第 6 章 | 上线前与故障现场如何量化检查字符串膨胀、驻留水位、异常树化与桶锁争用 | 12 项量化阈值、诊断命令与代码重构方案 | `jcmd`、JFR、NMT |

---

## 第 1 章 · Compact Strings：从 `char[]` 到 `byte[] + coder` 与 `hashCode` 缓存演进

在典型服务端 Java 进程中，`String` 实例与底层字符数组常占存活堆内存的 20% 至 40%。JDK 9 之前，`String` 统一采用 UTF-16 `char[]`（每字符 2 B），而线上堆转储中 HTTP 头部、JSON 字段名、UUID、SQL 标识符与英文日志大多仅含 ISO-8859-1（Latin-1，`0x00` 至 `0xFF`）字符，导致一半数组空间长期填零并浪费缓存行带宽[[12]](https://openjdk.org/jeps/254)。JDK 9 通过 JEP 254 将底层切换为 `byte[] + coder`，到 JDK 27 通过 JEP 534（延续 JDK 25 JEP 519）默认开启 8 B 紧凑对象头，短字符串数组头再降 4 B，把字符存储密度推向 8 B 对齐边界[[7]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/oops/arrayOop.hpp)[[15]](https://openjdk.org/jeps/519)。

### 1.1 `String` 对象布局与双编码分派内核

OpenJDK 27 `src/java.base/share/classes/java/lang/String.java` 仅保留四个实例字段[[1]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/lang/String.java)：

```java
public final class String
    implements java.io.Serializable, Comparable<String>, CharSequence,
               Constable, ConstantDesc {
    @Stable private final byte[] value;
    private final byte coder;       // LATIN1 = 0, UTF16 = 1
    @Stable private int hash;       // Default to 0
    private boolean hashIsZero;     // Default to false

    static final boolean COMPACT_STRINGS;
    static {
        COMPACT_STRINGS = true;     // HotSpot 启动时按 -XX:[+-]CompactStrings 注入
    }
}
```

这套结构与 HotSpot JIT 之间有四处紧密配合：

1. **静态开关由 VM 注入并供 JIT 折叠**：`COMPACT_STRINGS` 放在 `static {}` 块而非声明处初始化，防止 `javac` 在编译期将其常量内联为 `true`，使 JVM 启动时可根据 `-XX:-CompactStrings` 覆写。运行期 C2 编译器视 `COMPACT_STRINGS` 为已知常量，关闭压缩时 `String.isLatin1()` 恒为 `false`，所有 `LATIN1` 分支被直接裁剪为死代码。
2. **无分支长度计算**：因 `LATIN1 = 0`、`UTF16 = 1`，`String.length()` 直接写为 `return value.length >> coder();`，单条位移指令取代条件分支。
3. **编码短路与统一字节比对**：`String.equals(Object anObject)` 先检查引用相等，再校验 `(!COMPACT_STRINGS || this.coder == aString.coder)`，最后直接调用 `StringLatin1.equals(value, aString.value)`。之所以 UTF-16 字符串也能直接走 `StringLatin1.equals`，源于 Compact Strings 维护的强不变量——所有纯 Latin-1 字符串一律以 `LATIN1` 存储，而只要含任意非 Latin-1 字符必为 `UTF16`。因此内容相等的两个字符串其 `coder` 必然一致，只需按原始字节序列走 SIMD 向量化比对即可[[2]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/lang/StringLatin1.java)。
4. **双辅助类与 Intrinsic 向量化**：`charAt`、`indexOf`、`compareTo`、`hashCode` 等字符语义操作由 `isLatin1()` 派发至包私有类 `StringLatin1` 与 `StringUTF16`[[2]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/lang/StringLatin1.java)[[3]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/lang/StringUTF16.java)。两者核心方法均标注 `@IntrinsicCandidate`，C2 在 x86-64 与 AArch64 上直接发射 AVX2 / NEON 向量指令，使 LATIN1 路径性能持平或优于旧版 `char[]`。

### 1.2 叠加 JEP 534 8 B 紧凑对象头的精确字节计算

在 64 位 HotSpot 开启压缩指针（堆不超过 32 GiB、`ObjectAlignmentInBytes = 8`）条件下，单条字符串的总堆占用由外壳对象与底层数组两部分相加[[8]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/globals.hpp)：

- **`String` 外壳对象**：4 B `value` + 4 B `hash` + 1 B `coder` + 1 B `hashIsZero` = 10 B 字段。传统 12 B 对象头下 $`12 + 10 = 22`$ B，对齐后占 24 B；JDK 27 默认 8 B 对象头下 $`8 + 10 = 18`$ B，对齐后仍占 24 B（内部余 6 B 填充）。
- **底层 `byte[]` 数组头**：在 `src/hotspot/share/oops/arrayOop.hpp` 中，`arrayOopDesc::length_offset_in_bytes()` 等于 `oopDesc::base_offset_in_bytes()`（开启 `+UseCompactObjectHeaders` 时为 8，关闭时为 12），而 `header_size_in_bytes()` 在其后紧接 4 B 数组长度字段；由于 `element_type_should_be_aligned(T_BYTE)` 为 `false`，`byte[]` 首元素偏移直接等于数组头大小——传统模式 16 B，JDK 27 默认模式降至 12 B[[7]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/oops/arrayOop.hpp)。

每当数组载荷落在 $`8k + 1`$ 至 $`8k + 4`$ 字节区间（如 4 字符状态码或 36 字符 UUID），减少的 4 B 数组头恰好省下一个完整的 8 B 对齐槽。下表由复算脚本计算不同长度字符串的跨代总占用（外壳 + 数组）：

| 字符串长度（字符） | JDK 8 `char[]`（12 B 头） | JDK 24 LATIN1（12 B 头） | JDK 27 LATIN1（8 B 头） | JDK 27 UTF16（8 B 头） | JDK 27 LATIN1 较 JDK 8 节省 |
|---:|---:|---:|---:|---:|---:|
| 4 | 48 B | 48 B | 40 B | 48 B | 16.7% |
| 16 | 72 B | 56 B | 56 B | 72 B | 22.2% |
| 32 | 104 B | 72 B | 72 B | 104 B | 30.8% |
| 36（UUID） | 112 B | 80 B | 72 B | 112 B | 35.7% |
| 64 | 168 B | 104 B | 104 B | 168 B | 38.1% |
| 256 | 552 B | 296 B | 296 B | 552 B | 46.4% |

以 1000 万条 36 字符 UUID 字符串为例：JDK 8 占 1068.1 MiB，JDK 24（Compact Strings + 12 B 头）占 762.9 MiB，JDK 27 默认配置进一步降至 686.6 MiB——4 B 数组头压缩消除了 `byte[36]` 末尾的 4 B 对齐空洞，较 JDK 24 再省 76.3 MiB（-10.0%），较 JDK 8 累计减少 381.5 MiB（-35.7%）。

![紧凑字符串叠加紧凑对象头让短串数组头缩至12B](assets/03-string-compact-arrays-collections/fig-02.svg)

### 1.3 单字符越界膨胀与 `AbstractStringBuilder` 回缩机制

Compact Strings 不存在混合编码中间态。一条 256 字符纯 ASCII 字符串在 JDK 27 中占 296 B（24 B 外壳 + 272 B 数组）；只要末尾追加 1 个汉字、全角符号或 Emoji（码位大于 `0xFF`，长度 257 字符），底层数组立刻升级为 514 B 载荷加 12 B 头再对齐至 528 B，总占用跳升至 552 B，净增 256 B（增幅 86.5%）。

拼接链路中这一膨胀由 `AbstractStringBuilder` 驱动[[4]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/lang/AbstractStringBuilder.java)：

- **延迟膨胀（`inflateToUTF16`）**：新建 `StringBuilder` 默认以 `LATIN1` 启动；首次写入 UTF-16 字符或字符串时，调用 `inflateToUTF16()` 分配双倍容量的新 `byte[]`，通过 `StringLatin1.inflate()` 将已有单字节高位补零展开为双字节并切换 `coder = UTF16`。
- **删除后的尝试回缩（`maybeLatin1`）**：仅当 `delete`、`setCharAt` 或 `replace` 删除过字符时，才将 `boolean maybeLatin1` 置为 `true`[[4]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/lang/AbstractStringBuilder.java)。调用 `toString()` 构造 `String` 时，只有在 `COMPACT_STRINGS && asb.maybeLatin1` 成立才触发 `StringUTF16.compress()` 扫描回缩，常规仅追加场景直接拷贝 UTF-16 数组，避免无用扫描。
- **并发篡改二次校验**：从外部 `char[]` 构造 `String` 时，`StringUTF16.compress(char[], int, int)` 先乐观分配 `byte[count]` 扫描压缩，遇非 Latin-1 字符（下标 `ndx`）后分配 UTF-16 缓冲拷贝；为防并发线程恰在拷贝期间把 `val[ndx]` 改回 Latin-1 字符，源码专门复查 `getChar(utf16, ndx) <= 0xff`，若被改写则从内部快照重压一次，维护「`coder == UTF16` 必含至少一个非 Latin-1 字符」的不变量[[3]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/lang/StringUTF16.java)。

同步引入的 JEP 280（Indify String Concatenation）将 `+` 拼接由 `javac` 展开 `StringBuilder` 改为发射 `invokedynamic` 调用 `StringConcatFactory`[[13]](https://openjdk.org/jeps/280)。运行期引导方法在分配前即可聚合所有片段的 `coder`（按位或）与精确总长，一步分配目标 `byte[]` 并原地填充，免去 `StringBuilder` 外壳与中途 `inflateToUTF16` 双重拷贝。

### 1.4 `String.hashCode()` 缓存、`hashIsZero` 与 `@Stable` 折叠

Java 规范锁定 `String.hashCode()` 采用 31 倍多项式累加（32 位有符号整数回绕）：

$$
h(s) = \sum_{i=0}^{n-1} s[i] \cdot 31^{n-1-i} \pmod{2^{32}}
$$

OpenJDK 27 的实现集合了 JDK 13 与 JDK 25 两项关键改进[[1]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/lang/String.java)：

```java
public int hashCode() {
    int h = hash;
    if (h == 0 && !hashIsZero) {
        h = isLatin1() ? StringLatin1.hashCode(value)
                       : StringUTF16.hashCode(value);
        if (h == 0) {
            hashIsZero = true;
        } else {
            hash = h;
        }
    }
    return h;
}
```

- **零哈希免重算（JDK-8221836）**：JDK 12 及以前仅凭 `hash == 0` 判定未计算，导致空串及哈希值恰好溢出为 0 的字符串（复算脚本已验证 `f5a5a608` 与 `pollinating sandboxes` 的 32 位哈希均为 0）每次调用都线性扫描数组[[19]](https://bugs.openjdk.org/browse/JDK-8221836)。JDK 13 新增的 `boolean hashIsZero` 恰好填入对象对齐空隙，不增加任何实例字节。
- **无屏障良性数据竞争**：`hash` 与 `hashIsZero` 均非 `volatile`。因每个实例最多只写两者之一，且计算结果由不可变 `value[]` 幂等决定，即使并发读错过另一线程的写入，最坏后果也只是重算一次得到相同结果，不会读到脏值。
- **`@Stable` 常量折叠（JDK-8354300）与向量化**：JDK 25 为 `hash` 添加 `@Stable` 注解，使常量字符串的非零哈希可被 C2 折叠为立即数；源码故意不标注 `hashIsZero`，因为读取路径永远先查 `hash`，`hash == 0` 时本就不触发稳定值折叠[[20]](https://bugs.openjdk.org/browse/JDK-8354300)。首次计算则分别委托 `ArraysSupport.hashCodeOfUnsigned` 与 `ArraysSupport.hashCodeOfUTF16` 执行 SIMD 向量化加速[[2]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/lang/StringLatin1.java)[[3]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/lang/StringUTF16.java)。

![单字符越界触发UTF16膨胀且零哈希靠独立标志免重算](assets/03-string-compact-arrays-collections/fig-03.svg)

---

## 第 2 章 · `StringTable` 内核：并发哈希表、弱引用回收与 `intern()` 边界

字符串字面量与显式 `String.intern()` 调用最终都会落到 HotSpot C++ 层的全局 `StringTable`。理解它的演进边界，才能避免「把驻留表当业务缓存」引发的解析退化与原生内存膨胀。

### 2.1 从固定大小拉链到 `ConcurrentHashTable` + `OopStorage` 弱根

JDK 10 及更早版本的 `StringTable` 是容量固定、无法动态扩容的 C++ 哈希表（JDK 8 默认 60013 桶），驻留数突破数十万后桶链线性拉长；且旧表直接保存原始 `oop`，GC 需在 STW 阶段扫描摘链，JDK 9 还曾出现 G1 并行摘链遗漏释放原生条目的缺陷（JDK-8180048）[[22]](https://bugs.openjdk.org/browse/JDK-8180048)。

JDK 11 通过 JDK-8195097 将 `StringTable` 替换为锁自由读取、安全点外并发扩容的 `ConcurrentHashTable`，并将全部驻留弱引用交给独立 `OopStorage` 托管[[5]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/classfile/stringTable.cpp)[[21]](https://bugs.openjdk.org/browse/JDK-8195097)。OpenJDK 27 的五项核心阈值直接定义在 `stringTable.cpp` 与 `globals.hpp`[[8]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/globals.hpp)：

| 常量 / 参数 | OpenJDK 27 默认值 | 源码位置 | 工程含义 |
|---|---|---|---|
| `defaultStringTableSize`（`-XX:StringTableSize`） | 65536（64 位，$`2^{16}`$），范围 128 至 16777216 | `globals.hpp` | 初始桶数，向上取整至 2 的幂（`log2i_ceil`） |
| `PREF_AVG_LIST_LEN` | 2.0 | `stringTable.cpp` | 目标平均链长，负载因子超过 2.0 触发并发翻倍 |
| `END_SIZE` | 24（$`2^{24} = 16777216`$ 桶） | `stringTable.cpp` | 最大桶数硬上限，触顶后停止扩容 |
| `REHASH_LEN` | 100 | `stringTable.cpp` | 单链达到 100 触发重哈希告警，必要时切安全哈希 |
| `CLEAN_DEAD_HIGH_WATER_MARK` | 0.5 | `stringTable.cpp` | 死弱引用数超过桶数 50% 唤醒后台清理 |

需要区分两块内存归属：驻留的 `String` 对象及其 `byte[]` 位于 Java 堆内，但 `ConcurrentHashTable` 桶数组、链表节点（`AllocateHeap(..., mtSymbol)`）及 `OopStorage` 弱槽位全部分配在 C 堆原生内存（NMT 归入 `Symbol` 类别）[[5]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/classfile/stringTable.cpp)。

### 2.2 `String.intern()` 查插时序与三层协作

Java 层的 `native String intern()` 每次调用都要跨越 JNI 边界进入 `StringTable::intern`[[6]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/classfile/stringTable.hpp)，依次走过三层路径[[5]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/classfile/stringTable.cpp)：

```text
Java 调用 s.intern()
  ▼ 1. 先查只读 CDS / AOT 共享表：lookup_shared(name, hash)
       ├─ 命中 ──► 直接返回归档区只读 String oop（零分配、零同步）
       └─ 未命中
            ▼ 2. 若已切备用哈希(_alt_hash)，转 Unicode 计算 HalfSipHash-32
                 调用 do_lookup() ──► _local_table->get(...)
            ├─ 命中 ──► peek() 比对后 resolve() 提升弱引用为强 Handle 返回
            └─ 未命中 ──► 进入 do_intern()
                 ├─ StringDedup::notify_intern(string_h()) 禁止事后 GC 去重
                 └─ 循环：_local_table->insert(WeakHandle) 或并发失败后 get() 回读
```

路径中包含两个易被忽视的细节：
1. **`peek()` 与 `resolve()` 分离**：比对字符内容时仅调用 `value->peek()` 窥探弱指针，避免触发并发 GC 保活屏障而误救死字符串；确认内容匹配后再调用 `value->resolve()` 经 GC 读屏障安全提升为当前线程的强 `Handle`[[5]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/classfile/stringTable.cpp)。
2. **与 GC 字符串去重的互斥**：`do_intern()` 在插入前专门通知 `StringDedup::notify_intern()`[[9]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/shared/stringdedup/stringDedup.cpp)，防止已驻留字符串的底层 `byte[]` 事后被去重线程改写而破坏 JIT 对常量字符串的 `@Stable` 数组优化。

### 2.3 安全点外异步维护与 `HalfSipHash-32` 重哈希

GC 并发清理 `OopStorage` 弱根后统计死槽位数并回调 `StringTable::gc_notification(num_dead)`。只要满足 `dead_factor > load_factor`、`load_factor > 2.0` 或 `dead_factor > 0.5` 三者之一，即唤醒 `ServiceThread` 执行 `do_concurrent_work()`[[5]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/classfile/stringTable.cpp)：

- **扩容优先于清理**：若满足 `should_grow()`（负载超 2.0 且未达 $`2^{24}`$ 桶上限），优先执行 `GrowTask` 翻倍扩容，在迁移期间顺手丢弃所有死亡弱条目；否则执行 `BulkDeleteTask` 批量摘链。
- **分批让出安全点与锁序防护**：两类任务每次仅处理一小批桶，批间暂停并进入 `ThreadBlockInVM`，使全局 Safepoint 可随时切入而不拖慢 TTSP。`clean_dead_entries` 开头还显式持有 `NativeHeapTrimmer::SuspendMark`，固定先拿原生堆修剪器锁再拿哈希表扩容锁，杜绝死锁[[5]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/classfile/stringTable.cpp)。
- **长链退化重哈希**：一旦查插探测到单桶链长达到 `REHASH_LEN`（100）且无法继续扩容，`ServiceThread` 触发一次全局 STW 安全点操作 `VM_RehashStringTable`，以随机种子切换至 `AltHashing::halfsiphash_32` 重建全表（全生命周期最多执行一次）[[5]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/classfile/stringTable.cpp)。

![ServiceThread在安全点外并发扩容并回收死弱引用](assets/03-string-compact-arrays-collections/fig-04.svg)

### 2.4 百万级驻留成本与去重路线决策

按每桶 8 B 指针、每活条目 24 B（并发链表节点 + `OopStorage` 弱槽位）估算，复算脚本给出不同活跃驻留规模下的桶数、翻倍次数、平均链长与原生内存开销，并与 JDK 8 固定 60013 桶对比：

| 活跃驻留字符串数 | JDK 27 桶数（起始 65536） | 翻倍次数 | JDK 27 平均链长 | JDK 8 固定 60013 链长 | JDK 27 估算原生内存 |
|---:|---:|---:|---:|---:|---:|
| 100,000 | 65,536 | 0 | 1.53 | 1.67 | 2.8 MiB |
| 1,000,000 | 524,288 | 3 | 1.91 | 16.66 | 26.9 MiB |
| 10,000,000 | 8,388,608 | 7 | 1.19 | 166.63 | 292.9 MiB |
| 50,000,000 | 16,777,216（触顶 $`2^{24}`$） | 8 | 2.98 | 833.15 | 1272.4 MiB |

动态扩容化解了 JDK 8 时代的查表长链退化，却并未消除高基数驻留的 JNI 开销与吉字节级原生内存压力（尤其在仅发生 Young GC 而未触发并发弱根清理周期时）。去重选型可按四条路径分流：
1. **确需 `==` 身份等价且基数有界（数千级常量）**：有界调用 `String.intern()`，必要时用 `-XX:StringTableSize` 预置初始桶数。
2. **仅需降堆且重复串长期驻留老年代**：启用 `-XX:+UseStringDeduplication`（JEP 192 起步于 G1，OpenJDK 27 共享去重框架已支持 G1、ZGC、Shenandoah 等收集器）[[9]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/shared/stringdedup/stringDedup.cpp)[[14]](https://openjdk.org/jeps/192)，由 GC 后台共享 `byte[]`，零 JNI 开销、不污染 `StringTable`。
3. **短生命周期或需按业务域预算驱逐**：在应用层维护有界 LRU 或定容 `ConcurrentHashMap`，内存完全受堆内上限管控。
4. **高基数动态键（UUID、动态 JSON 属性名、自由文本）**：放弃 `intern()`，防止击穿 `StringTable`。

![字符串去重须按生命周期与基数在四条路径间分流](assets/03-string-compact-arrays-collections/fig-05.svg)

---

## 第 3 章 · `HashMap` 内核：扰动哈希、泊松树化阈值与无重算拆分

`HashMap` 的每一条核心规则——2 的幂容量、单次高位异或、8/6/64 树化三角与 `oldCap` 单比特拆分——均可在 OpenJDK 27 `src/java.base/share/classes/java/util/HashMap.java` 中找到精确推导[[10]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/util/HashMap.java)。

### 3.1 扰动函数、`tableSizeFor` 与 2 的幂掩码

`HashMap` 将容量 $`n`$ 锁定为 2 的幂（默认 `DEFAULT_INITIAL_CAPACITY = 16`，最大 `MAXIMUM_CAPACITY = 1 << 30`），以单周期位与 `(n - 1) & hash` 替代取模运算。由于小容量掩码仅取最低若干位（如 $`n = 16`$ 仅看低 4 位），高位差异被完全丢弃，`HashMap.hash()` 用最廉价的两次位运算将高 16 位熵混入低 16 位[[10]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/util/HashMap.java)：

```java
static final int hash(Object key) {
    int h;
    return (key == null) ? 0 : (h = key.hashCode()) ^ (h >>> 16);
}

static final int tableSizeFor(int cap) {
    int n = -1 >>> Integer.numberOfLeadingZeros(cap - 1);
    return (n < 0) ? 1 : (n >= MAXIMUM_CAPACITY) ? MAXIMUM_CAPACITY : n + 1;
}
```

相比 JDK 7 的四次位移加四次异或，JDK 8 起配合红黑树兜底后仅做一次高 16 位异或即可取得时间与散列质量的平衡；`tableSizeFor` 则借硬件 `LZCNT` / `CLZ` 指令无分支向上规整至 2 的幂。

### 3.2 泊松分布与 8 / 6 / 64 阈值三角的数学由来

在随机哈希且默认负载因子 0.75 下，表的填充率在刚扩容后的 0.375 与扩容前的 0.75 间波动，均值约 $`\lambda = 0.5`$。忽略扩容粒度方差，单桶落入 $`k`$ 个节点的概率近似服从泊松分布：

$$
P(X = k) = \frac{e^{-\lambda} \lambda^k}{k!}
$$

复算脚本给出平均态（$`\lambda = 0.5`$）与临近扩容满态（$`\lambda = 0.75`$）的概率对照（与 `HashMap.java` 头部注释一致[[10]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/util/HashMap.java)）：

| 单桶节点数 $`k`$ | $`P(X = k \mid \lambda = 0.5)`$ | $`P(X = k \mid \lambda = 0.75)`$ | 工程含义 |
|---:|---:|---:|---|
| 0 | 0.60653066 | 0.47236655 | 约半数至六成桶为空 |
| 1 | 0.30326533 | 0.35427491 | 单节点直达 |
| 2 | 0.07581633 | 0.13285309 | 短链 2 次内命中 |
| 4 | 0.00157951 | 0.00622749 | 极少数桶达 4 节点 |
| 6 | 0.00001316 | 0.00011677 | `UNTREEIFY_THRESHOLD = 6` 退化边界 |
| 7 | 0.00000094 | 0.00001251 | 百万分之一量级 |
| 8 | 0.00000006 | 0.00000117 | `TREEIFY_THRESHOLD = 8` 触发点（$`\lambda=0.5`$ 不足千万分之一） |

三个常量的协同设计由此水落石出：
- **`TREEIFY_THRESHOLD = 8`**：`HashMap.TreeNode` 体积高达 56 B，是普通 24 B `Node` 的 2.33 倍。在正常哈希下，撞上 8 节点的概率不足千万分之一（$`5.92 \times 10^{-8}`$），绝大多数正常容器永不触发树化；只有遭遇糟糕 `hashCode()` 或哈希碰撞攻击时，红黑树才介入把操作从 $`O(n)`$ 压回 $`O(\log n)`$[[16]](https://openjdk.org/jeps/180)。注意 `putVal` 中 `for (int binCount = 0;; ++binCount)` 在原有 8 节点链尾挂上第 9 个节点时满足 `binCount >= 7` 并调用 `treeifyBin()`[[10]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/util/HashMap.java)。
- **`MIN_TREEIFY_CAPACITY = 64`**：`treeifyBin()` 首行判定 `tab.length < 64` 时优先 `resize()` 翻倍打散而非建树，避免表容量过小把普通聚集误判为哈希退化。
- **`UNTREEIFY_THRESHOLD = 6`**：在 8 与 6 之间保留 2 节点的迟滞带，防止在阈值边界反复删插引发树链震荡。拆分扩容时按 `lc <= 6` / `hc <= 6` 触发 `untreeify()`；直接删除时 `removeTreeNode()` 则按树根及左右子树判空结构决定退化[[10]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/util/HashMap.java)。

面对同哈希碰撞键，红黑树先经 `comparableClassFor(k)` 检查泛型 `Comparable<C>`（对 `String.class` 特判免反射），用 `compareTo` 定序；不可比较或比较为 0 时再由 `tieBreakOrder` 按类名与 `System.identityHashCode()` 强行破平。

### 3.3 扩容 `resize()` 的单比特高低位保序拆分

翻倍扩容（`newCap = oldCap << 1`）使掩码仅在左侧新增对应整数 `oldCap` 的单个有效比特位。因此旧桶 `j` 中每个节点无需重算 `hashCode()`，仅测试 `(e.hash & oldCap)` 即可二分为两条链[[10]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/util/HashMap.java)：
- `(e.hash & oldCap) == 0`：留在原索引 `j`（`loHead` / `loTail` 尾插）；
- `(e.hash & oldCap) != 0`：平移至 `j + oldCap`（`hiHead` / `hiTail` 尾插）。

双指针尾插保留了节点原有顺序，消除了 JDK 7 头插法在并发扩容下构造链表死循环的经典缺陷；但 `HashMap` 依然非线程安全，多线程并发写仍会造成空桶覆写丢数据、`size` 计数失真与树指针断裂。

![高位异或低位再按旧容量单比特实现无重算拆分](assets/03-string-compact-arrays-collections/fig-06.svg)

### 3.4 节点体积演进与预分配容量陷阱

结合 JDK 27 默认 8 B 对象头（CompressedOops + 8 B 对齐）计算节点占用：
- **`HashMap.Node`**：4 B `hash` + 4 B `key` + 4 B `value` + 4 B `next` = 16 B 字段。传统 12 B 头占 28 B 对齐至 32 B；JDK 27 8 B 头占 $`8 + 16 = 24`$ B 零填充，单节点直接缩水 25.0%（1000 万节点由 305.2 MiB 降至 228.9 MiB，节省 76.3 MiB）。
- **`HashMap.TreeNode`**：因继承 `LinkedHashMap.Entry` 携带 `before`/`after` 及树四指针与 `red`，字段净占 41 B，无论 12 B 头还是 8 B 头对齐后均为 56 B。

线上常见误区是将预期条目数直接传给 `new HashMap<>(1000)`：构造器规整出 1024 桶，按 0.75 计算阈值仅 768，第 769 次写入立即触发翻倍拷贝至 2048 桶。JDK 19 通过 JDK-8186958 引入 `HashMap.newHashMap(int numMappings)`[[10]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/util/HashMap.java)[[23]](https://bugs.openjdk.org/browse/JDK-8186958)，先按 `Math.ceil(1000 / 0.75) = 1334` 算出目标容量再规整到 2048 桶（阈值 1536），写入 1000 条全程零扩容。

---

## 第 4 章 · `ConcurrentHashMap` 内核：桶头锁、协作扩容与分片计数

JDK 7 的 `ConcurrentHashMap` 依赖数量固定的 `Segment[]` 分段锁（默认 16 段），在多核机器上并发度很快见顶。JDK 8 通过 JEP 155 由 Doug Lea 重写，废除分段锁，改用扁平 `Node[]` 数组叠加 CAS、桶头 `synchronized`、`ForwardingNode` 协作迁移与 `@Contended` 分片计数[[11]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/util/concurrent/ConcurrentHashMap.java)[[17]](https://openjdk.org/jeps/155)。

### 4.1 负哈希状态编码、无锁读与桶头 `synchronized`

`ConcurrentHashMap.spread(int h)` 定义为 `(h ^ (h >>> 16)) & 0x7fffffff`，强清最高符号位，使全部普通节点哈希非负，并把负数保留给三类控制节点[[11]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/util/concurrent/ConcurrentHashMap.java)：
- `MOVED = -1`：`ForwardingNode`，标记旧桶已迁移完毕，携带 `nextTable` 引用为读写指路；
- `TREEBIN = -2`：`TreeBin`，红黑树桶代理头，承载寄生读写锁；
- `RESERVED = -3`：`ReservationNode`，`computeIfAbsent` / `compute` 在空桶上放置的占位锁节点。

桶数组槽位统一通过 `tabAt`（`getReferenceAcquire`）、`casTabAt`（`compareAndSetReference`）与 `setTabAt`（`putReferenceRelease`）访问，配合 `Node` 的 `final hash`/`final key`/`volatile val`/`volatile next`，使 `get(key)` 全程零加锁：读到负哈希时多态派发给 `e.find(h, key)`（`ForwardingNode` 循环跳查 `nextTable` 防深递归、`TreeBin` 无锁回退、`ReservationNode` 返回 `null`）。

写路径 `putVal(key, value, onlyIfAbsent)` 将互斥范围压到极限：空表靠 CAS `sizeCtl = -1` 走 `initTable()` 懒初始化；空桶直接 `casTabAt` 无锁写入；遇 `MOVED` 调用 `helpTransfer` 加入协作扩容；`onlyIfAbsent` 命中桶首直接无锁返回；仅在非空桶冲突或更新时执行 `synchronized (f)` 锁定单个桶头节点（配合 JDK 27 轻量 `LockStack` 与虚拟线程无 Pinning 同步器），并在锁内复核 `tabAt(tab, i) == f`[[11]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/util/concurrent/ConcurrentHashMap.java)。

### 4.2 多线程协作扩容、`sizeCtl` 邮戳与 `ForwardingNode` 导流

当计数超过 `sizeCtl`（初始化后设为 `n - (n >>> 2)`）时，`transfer(tab, nextTab)` 启动多线程自高向低分块接力迁移[[11]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/util/concurrent/ConcurrentHashMap.java)：

1. **`sizeCtl` 高低位复用**：`resizeStamp(n) = Integer.numberOfLeadingZeros(n) | (1 << 15)` 生成最高位为 1 的 16 位容量邮戳；左移 16 位后必为负数。发起线程 CAS 将 `sizeCtl` 置为 `(rs << 16) + 2`（低 16 位记录「1 + 活跃迁移线程数」），分配 `nextTab[2n]` 并置 `transferIndex = n`。其他写线程撞见 `MOVED` 或负 `sizeCtl` 时，核对邮戳后 CAS 将 `sizeCtl` 加 1，领走一段桶位协同搬运。
2. **动态步长控制争用**：线程每次原子扣减 `transferIndex` 认领 `[nextBound, nextIndex - 1]` 连续桶块，步长满足：

$$
\text{stride} = \max\left(\left\lfloor \frac{n \gg 3}{N_{\text{CPU}}} \right\rfloor,\; 16\right)
$$

OpenJDK 27 通过 `@AOTRuntimeSetup` 的 `runtimeSetup()` 在启动时为 `@Stable static int NCPU` 注入当前容器可用核数[[11]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/util/concurrent/ConcurrentHashMap.java)。复算脚本给出不同容量与核数下的步长及最大协助线程数：

| 旧表容量 $`n`$ | 1 核（stride / 协助上限） | 8 核（stride / 协助上限） | 32 核（stride / 协助上限） | 64 核（stride / 协助上限） |
|---:|---:|---:|---:|---:|
| 1,024 | 1,024 / 1 | 16 / 64 | 16 / 64 | 16 / 64 |
| 65,536 | 65,536 / 1 | 1,024 / 64 | 256 / 256 | 128 / 512 |
| 1,048,576 | 1,048,576 / 1 | 16,384 / 64 | 4,096 / 256 | 2,048 / 512 |

3. **`lastRun` 尾链复用与无阻塞读穿透**：锁住旧桶 `f` 后，先扫描定位最后一段 `(p.hash & n)` 比特值相同的后缀起点 `lastRun` 直接整段复用，仅为前缀新建节点快照——避免原地修改旧链 `next` 指针破坏正在遍历的并发无锁 `get()`。新表 `i` 与 `i + n` 发布后，旧槽位覆写为 `ForwardingNode(nextTab)`，后续读线程命中即无锁穿透至新表。
4. **收尾复检提交**：无区可领的线程将 `sizeCtl` 减 1；只有当 `(sc - 2) == (resizeStamp(n) << 16)` 成立（最后一名撤离线程）时，置 `finishing = true` 并设 `i = n` 从头复扫一遍确保无遗漏，最后原子切换 `table = nextTab` 并更新新阈值。

![多线程领步长迁移并借ForwardingNode导流读请求](assets/03-string-compact-arrays-collections/fig-07.svg)

### 4.3 `TreeBin` 寄生读写锁与 `@Contended` 分片计数

`ConcurrentHashMap.TreeNode` 直接继承 `ConcurrentHashMap.Node`（不含 `before`/`after`，占 48 B），由桶头的 `TreeBin` 统一托管树根 `root` 与串联全节点的链表头 `volatile first`[[11]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/util/concurrent/ConcurrentHashMap.java)。`TreeBin` 利用 `volatile int lockState` 的三个状态位实现寄生读写锁：`WRITER = 1`（写者正在旋转改树）、`WAITER = 2`（写者等待在途读者）、`READER = 4`（每进入一读者加 4）。读线程进入 `TreeBin.find()` 时，若无写者则 CAS 加 `READER` 走红黑树，退出减 4 时若自身为最后读者且有等待写者则 `LockSupport.unpark(waiter)`；若此时已有写者持锁或排队，读线程不阻塞挂起，而是直接顺着不受旋转影响的 `first` 链表完成无锁遍历。

为消除全表元素计数对单一 `baseCount` 缓存行的多核写风暴，`addCount()` 借鉴 `LongAdder` 分片机制：首次 CAS `baseCount` 失败后，按 `ThreadLocalRandom.getProbe()` 将累加分散至 `CounterCell[]`（槽数上限受 `NCPU` 限制），`sumCount()` 遍历汇总[[11]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/util/concurrent/ConcurrentHashMap.java)。`CounterCell` 标注 JEP 142 `@Contended`[[18]](https://openjdk.org/jeps/142)，HotSpot 按 `ContendedPaddingWidth = 128`[[8]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/globals.hpp) 在 `volatile long value` 前后各填充 128 B，使单个 `CounterCell` 在 JDK 27 8 B 头下占 272 B（12 B 头下占 280 B），消除缓存行伪共享的同时也提醒工程侧避免为短期小对象泛滥创建大量高并发 `ConcurrentHashMap`。

### 4.4 `computeIfAbsent` 的锁优化与递归重入陷阱

- **JDK 9 消除已命中键加锁（JDK-8161372）**：JDK 8 中 `computeIfAbsent` 即使键已在桶首仍会先抢 `synchronized (f)` 引发大量 `BLOCKED` 线程；JDK 9 在加锁前补上无锁首节点匹配快路径，读多写少场景吞吐恢复至与 `get()` 同量级[[11]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/util/concurrent/ConcurrentHashMap.java)[[25]](https://bugs.openjdk.org/browse/JDK-8161372)。
- **`ReservationNode` 递归重入陷阱（JDK-8062841）**：当目标桶为空时，`computeIfAbsent` 创建 `ReservationNode`（`RESERVED = -3`）并在 `synchronized (r)` 内部经 `casTabAt` 放入 `tab[i]`，随后持锁执行 `mappingFunction.apply(key)`[[11]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/util/concurrent/ConcurrentHashMap.java)。若回调内再往同一张 Map 写入另一个键 `key2`，且 `key2` 散列撞进同一个桶 `i`，可重入锁放行内层线程并命中 `f instanceof ReservationNode`：JDK 8 早期因未处理该分支导致 `binCount == 0` 陷入 100% CPU 无限循环[[24]](https://bugs.openjdk.org/browse/JDK-8062841)，JDK 9 及以上直接抛出 `IllegalStateException("Recursive update")`（非空桶链尾递归修改同样触发 `pred.next != null` 抛异常）。更隐蔽的是多线程跨桶嵌套：线程 1 持桶 A 锁在回调里请求桶 B、线程 2 持桶 B 锁在回调里请求桶 A，即刻构成跨桶 AB-BA 死锁。

![读写分离叠加桶头锁与128B填充槽消除多核争用](assets/03-string-compact-arrays-collections/fig-08.svg)

---

## 第 5 章 · 典型故障与公开事故：哈希碰撞洪泛、`intern()` 退化与递归更新死锁

底层容器的每一条边界约束，都在真实线上事故中留下过清晰指纹。下面对照三起一手公开事故与一组综合机制算例，把源码行为映射回可观测指标。

![四类容器节点体积与三起公开事故根因边界对照](assets/03-string-compact-arrays-collections/fig-09.svg)

### 5.1 【公开事故】Apache Tomcat 表单参数哈希碰撞 DoS（CVE-2011-4858 / oCERT-2011-003，2011）

- **披露与影响范围**：2011 年 12 月 28 日，Alexander Klink 与 Julian Wälde 通过 oCERT-2011-003 披露多语言运行时哈希碰撞拒绝服务漏洞（HashDoS）[[26]](https://www.ocert.org/advisories/ocert-2011-003.html)，Java 生态代表组件 Apache Tomcat（5.5.34 及以前、6.0.34 及以前、7.0.22 及以前）获编 CVE-2011-4858[[27]](https://nvd.nist.gov/vuln/detail/CVE-2011-4858)。
- **根因与复算**：Tomcat 解析 HTTP POST 表单参数时未限制参数个数并直接写入哈希表。因 Java `String.hashCode()` 采用无随机种子的 31 倍多项式，等价双字符基元 `Aa` 与 `BB` 均哈希至 2112（$`65 \times 31 + 97 = 66 \times 31 + 66 = 2112`$），任意拼接 $`k`$ 块即可构造 $`2^k`$ 个同哈希不同字符串。复算脚本验证：取 $`k = 16`$ 生成 65536 个 32 字符碰撞键（全部精确哈希至 `2067858432`），组成 `key=0&` 请求体仅占 2.19 MiB；在 JDK 7 纯链表 `HashMap` 中插入这批键需执行 $`65536 \times 65535 / 2 = 2{,}147{,}450{,}880`$ 次比对，极低带宽即可打满全部 CPU 核心。
- **处置与演进**：Tomcat 在 5.5.35、6.0.35 与 7.0.23 引入 `maxParameterCount`（默认 10000）限流；OpenJDK 则在 JDK 8 通过 JEP 180 为 `HashMap` / `LinkedHashMap` 引入红黑树桶[[16]](https://openjdk.org/jeps/180)，将同批 65536 键的比较次数压低 2048 倍至约 104.9 万次。因历史 `Hashtable` 未树化且非 `Comparable` 键仍退化，Web 入口限参仍是不可或缺的第一道防线。

### 5.2 【公开事故】FasterXML Jackson `InternCache` 默认驻留引发解析退化与 GC 停顿放大（jackson-core #332/#378，2016–2017）

- **复盘证据**：FasterXML Jackson 2.x 长期默认开启 `JsonFactory.Feature.INTERN_FIELD_NAMES`，将全部 JSON 属性名经 `InternCache` 调用 `String.intern()` 写入 JVM 全局 `StringTable`[[28]](https://github.com/FasterXML/jackson-core/issues/332)[[29]](https://github.com/FasterXML/jackson-core/issues/378)。2016 年 11 月 `jackson-core#332` 提交的基准复盘显示：面对 10000 个不同属性名的扁平 JSON，调用 `String.intern()` 的单次解析耗时为 4098.696 ± 164.484 us/op，移除后降至 2320.159 ± 204.301 us/op（快 1.77 倍）；连续解析 10000 次样本的总 GC 停顿从 0.1907 ± 0.0047 s 降至 0.07665 ± 0.00498 s（缩短 2.49 倍）[[28]](https://github.com/FasterXML/jackson-core/issues/332)。
- **根因与转向**：在固定字段 POJO 绑定场景，驻留后用 `==` 匹配可换来约 10% 提速；但真实业务大量把实体 ID、标签名直接作为动态 JSON 键，引发高频跨 JNI 查插、`StringTable` 碰撞与 GC 扫根负担。维护者于 2017 年 5 月在 `jackson-core#378` 拍板，将 Jackson 3.0.0 中 `TokenStreamFactory.Feature.INTERN_FIELD_NAMES` 默认值改为 `false`[[29]](https://github.com/FasterXML/jackson-core/issues/378)。仍在 2.x 处理动态键的服务应显式关闭该特性。

### 5.3 【公开事故】Micronaut `RequestCustomScope` 嵌套 `ConcurrentHashMap.computeIfAbsent` 引发生产 `Recursive update` 故障（micronaut-core #5469，2021）

- **复盘证据**：2021 年 5 月 20 日，运行于 Amazon ECS（`amazoncorretto:16`、Micronaut 2.5.3）的生产用户在 `micronaut-core#5469` 报告：当一个 `@RequestScope` Bean 依赖另一个 `@RequestScope` Bean 时，服务在部分容器实例上持续抛出 `BeanInstantiationException` 包装的 `IllegalStateException: Recursive update`，栈顶落于 `ConcurrentHashMap.computeIfAbsent` 与 `RequestCustomScope.get`，重启容器后可能消失也可能再次复现[[30]](https://github.com/micronaut-projects/micronaut-core/issues/5469)。
- **根因与概率复算**：Micronaut 在 PR `#5384` 中用 `ConcurrentHashMap.computeIfAbsent` 缓存请求作用域 Bean，依赖解析时触发了对同一张 `SCOPED_BEANS` Map 的嵌套调用。`BeanKey` 哈希依赖 `Class.hashCode()`（继承 `Object.hashCode()`，每次 JVM 启动重算并在进程期内固定）。初始表长 $`n = 16`$（或 8）时，两个不同键撞入同一桶的概率达 6.25%（8 桶时达 12.50%）；正如该 Issue 给出的复现器所示，字符 `「@」`（64）与 `「P」`（80）经 `spread()` 后对 16 取掩码均为 0。一旦两个 Bean 在某次容器启动后不幸落入同桶，内层即刻撞上外层 `ReservationNode` 并对每个请求持续抛异常（在 JDK 8 上则会恶化为死循环）[[24]](https://bugs.openjdk.org/browse/JDK-8062841)[[30]](https://github.com/micronaut-projects/micronaut-core/issues/5469)。Micronaut 最初在 PR `#5810` 中仅对 `computeIfAbsent` 外层包裹 `synchronized (httpRequest)`，但因同线程嵌套可重入未能消除碰撞异常，直到后续版本重构 `RequestCustomScope` 改由按 Bean 锁协调创建的作用域实现才彻底移除嵌套 `computeIfAbsent`。工程防御准则是：凡回调内可能触发 DI、插件或二次查表，一律改用「无锁 `get` → 锁外计算 → `putIfAbsent`」。

### 5.4 【示意】400 万条网关路由缓存：单字符膨胀、滥用 `intern()` 与碰撞树化的联合算例

以下为按机制构造的示意场景，数字为算例。假设某 API 网关在堆内维护一张 400 万条活跃路由的 `ConcurrentHashMap<String, RouteEntry>`（表容量 $`2^{23} = 8{,}388{,}608`$），每条路由键为 40 字符纯 ASCII 服务路径。

- **基线缺陷状态（JDK 17/21 传统 12 B 头）**：拼装逻辑在末尾附加 1 个中文分隔符（41 字符），整条键膨胀为 `UTF16`，单 `String` 占 24 B + 104 B = 128 B；同时对全部 400 万条动态键误调 `String.intern()`，驱动 `StringTable` 扩至 $`2^{21} = 2{,}097{,}152`$ 桶并消耗 107.6 MiB 原生内存；外加包装键哈希聚集令 20% 条目滞留 48 B `TreeNode`（80% 为 32 B `Node`），平均节点占 35.2 B。堆内总计 654.6 MiB（含 32 MiB 桶数组），叠加原生表后总 RSS 达 762.1 MiB。
- **按机制治理（JDK 27 `+UseCompactObjectHeaders`）**：分隔符改为 ASCII 冒号，40 字符键回归 `LATIN1` 且受益于 12 B `byte[]` 头，单 `String` 降至 24 B + 56 B = 80 B（-37.5%）；移除全部 `String.intern()` 使原生增量归零（省 107.6 MiB）；直接用 `String` 作键消除树化，全部 400 万个 `ConcurrentHashMap.Node` 在 8 B 头下由 32 B 压至 24 B（-31.8%）。治理后堆内降至 428.7 MiB（较基线减 225.8 MiB，-34.5%），含原生内存总 RSS 由 762.1 MiB 降至 428.7 MiB，累计节省 333.4 MiB（-43.7%）。

---

## 第 6 章 · Runbook：字符串、驻留表与并发哈希表线上诊断与调优清单

- [ ] **核对紧凑编码与紧凑对象头运行态**：执行 `jcmd <pid> VM.flags` 核验 `CompactStrings = true`、`UseCompactObjectHeaders = true` 且 32 GiB 以下堆开启 `UseCompressedOops = true`；发现遗留 `-XX:-CompactStrings` 或 `-XX:-UseCompactObjectHeaders` 时，经 UTF-16 压测验证无退化后移除。
- [ ] **排查堆内 `byte[]` 占比与 UTF-16 异常膨胀**：执行 `jcmd <pid> GC.class_histogram | head -n 20`，若 `[B` 与 `java.lang.String` 合计占存活堆超 40%，导出堆转储在 MAT 按 `coder == 1` 分组；若纯英文键因混入全角标点、零宽字符或中文前缀被拖成 UTF-16，立即在入口层规范化字符集。
- [ ] **监控 `StringTable` 桶数、负载与最大链长**：执行 `jcmd <pid> VM.stringtable -verbose` 或灰度打开 `-Xlog:stringtable=debug`；若平均链长持续大于 2.0 且桶数逼近 16777216（$`2^{24}`$），或最大链长接近 100（将触发 STW `VM_RehashStringTable`），立即定位高基数 `intern()` 调用点。
- [ ] **审计 NMT 原生内存 `Symbol` 区域增长**：启动配置 `-XX:NativeMemoryTracking=summary`，定期比对 `jcmd <pid> VM.native_memory summary.diff`；若 `Symbol` 类别持续单调上升并超过 100 MiB 且容器 RSS 逼近限额，优先核查动态 `String.intern()` 与弱根清理周期。
- [ ] **关闭动态键 JSON 场景的默认 `intern()`**：检索全仓 Jackson `ObjectMapper` / `JsonFactory` 初始化代码，Jackson 2.x 处理动态键 JSON 时显式关闭 `JsonFactory.Feature.INTERN_FIELD_NAMES`（Jackson 3.x 默认已为 `false`），压测验证解析延迟与 Young GC 停顿收益。
- [ ] **评估长命重复串的 GC 自动去重**：若堆转储中老年代重复 `String` 占比超 15% 且无需 `==` 等价，灰度启用 `-XX:+UseStringDeduplication` 并配 `-Xlog:stringdedup=info` 观测收益；去重省堆低于 5% 或对象朝生暮死时保持关闭。
- [ ] **替换 `HashMap` 预分配容量误用**：扫描 `new HashMap<>(expectedSize)` 与 `new HashSet<>(expectedSize)`，凡直接传预期条目数的调用统一改为 JDK 19+ `HashMap.newHashMap(expectedSize)`、`LinkedHashMap.newLinkedHashMap(expectedSize)` 与 `HashSet.newHashSet(expectedSize)`，消除 75% 阈值多余扩容。
- [ ] **检测 `HashMap` / `ConcurrentHashMap` 异常树化比例**：统计堆转储中 `TreeNode` 与普通 `Node` 实例数之比；正常散列下应接近 0%，超过 1% 即表明键的 `hashCode()` 严重偏斜或遭受碰撞输入，立即重写键哈希并核查外部输入上限。
- [ ] **审计 `ConcurrentHashMap.computeIfAbsent` 重入与阻塞**：静态检索全仓 `.computeIfAbsent(` 调用点，凡回调体可能间接回写同一张 Map（含 DI、反射、插件回调）或包含网络/磁盘 I/O 的路径，统一改为「无锁 `get` → 锁外计算 → `putIfAbsent`」或按 Key 异步 `CompletableFuture` 占位。
- [ ] **定位并发桶锁争用与线程卡死**：出现吞吐停滞时连采三次 `jcmd <pid> Thread.print` 或 async-profiler `lock` 火焰图；若大量线程 `BLOCKED` 在 `ConcurrentHashMap$Node` 或 `ReservationNode` 上，核查是否含慢回调、跨桶 AB-BA 嵌套加锁或未升级前遗留的 JDK 8 `JDK-8161372` 争用。
- [ ] **管控微小 `ConcurrentHashMap` 的 `@Contended` 填充膨胀**：若堆转储中 `ConcurrentHashMap$CounterCell` 实例数超过 100 万（按 272 B 计约 260 MiB 填充内存），排查每请求或每细粒度实体新建并发 Map 的模式；初始化后只读的小表改用 `Map.of` / `Map.copyOf` 或不可变发布。
- [ ] **守住 Web 入口层防 HashDoS 限流护栏**：核验 Tomcat `maxParameterCount`、Jetty `maxFormKeys`、Netty HTTP 解码器最大头数量与请求体上限均设定合理硬阈值（一般 1000–10000 键以内），避免不可信外部键落入未树化的 `Hashtable` 或 `WeakHashMap`。

---

## 延伸阅读

- **本书相邻篇**：
  - [JVM-01｜对象、类与字节码容器｜oop-klass 二分模型、64 位对象头与 Compact Object Headers（Lilliput）](./01-oop-klass-compact-headers.md)
  - [JVM-02｜对象、类与字节码容器｜Class 文件格式、双亲委派类加载、Metaspace 与类卸载](./02-classfile-classloader-metaspace.md)
  - [JVM-04｜对象、类与字节码容器｜CDS 归档、AOT Cache 与 Project Leyden 启动预热加速](./04-aot-cache-cds-leyden.md)
  - [JVM-09｜内存模型、锁与虚拟线程｜Java 内存模型 JMM、volatile 屏障、VarHandle 与伪共享](./09-jmm-happens-before-volatile-varhandle.md)
  - [JVM-10｜内存模型、锁与虚拟线程｜synchronized 演进：从偏向锁退役到 LockStack 轻量锁与 ObjectMonitor](./10-synchronized-lockstack-objectmonitor.md)
- **兄弟书跨语言对照**：
  - [Go 源码长卷](https://zyaochen.github.io/go-source-scroll/)（对照 Go UTF-8 `string` 切片头与 SwissTable / `sync.Map`）
  - [Python 源码长卷](https://zyaochen.github.io/python-source-scroll/)（对照 CPython PEP 393 三档紧凑 Unicode 与紧凑有序 `dict`）
  - [Rust 源码长卷](https://zyaochen.github.io/rust-source-scroll/)（对照 Rust UTF-8 `String` 与 `HashBrown` SIMD 开放寻址表）
  - [SRE-Runtime](https://zyaochen.github.io/sre-runtime/)（多语言进程原生内存 RSS 与容器 OOM 治理）

---

## 参考文献

[1] OpenJDK. jdk27u: `src/java.base/share/classes/java/lang/String.java` (jdk-27.0.1.1-ga, 2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/lang/String.java](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/lang/String.java)

[2] OpenJDK. jdk27u: `src/java.base/share/classes/java/lang/StringLatin1.java` (jdk-27.0.1.1-ga, 2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/lang/StringLatin1.java](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/lang/StringLatin1.java)

[3] OpenJDK. jdk27u: `src/java.base/share/classes/java/lang/StringUTF16.java` (jdk-27.0.1.1-ga, 2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/lang/StringUTF16.java](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/lang/StringUTF16.java)

[4] OpenJDK. jdk27u: `src/java.base/share/classes/java/lang/AbstractStringBuilder.java` (jdk-27.0.1.1-ga, 2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/lang/AbstractStringBuilder.java](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/lang/AbstractStringBuilder.java)

[5] OpenJDK. jdk27u: `src/hotspot/share/classfile/stringTable.cpp` (jdk-27.0.1.1-ga, 2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/classfile/stringTable.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/classfile/stringTable.cpp)

[6] OpenJDK. jdk27u: `src/hotspot/share/classfile/stringTable.hpp` (jdk-27.0.1.1-ga, 2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/classfile/stringTable.hpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/classfile/stringTable.hpp)

[7] OpenJDK. jdk27u: `src/hotspot/share/oops/arrayOop.hpp` (jdk-27.0.1.1-ga, 2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/oops/arrayOop.hpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/oops/arrayOop.hpp)

[8] OpenJDK. jdk27u: `src/hotspot/share/runtime/globals.hpp` (jdk-27.0.1.1-ga, 2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/globals.hpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/globals.hpp)

[9] OpenJDK. jdk27u: `src/hotspot/share/gc/shared/stringdedup/stringDedup.cpp` (jdk-27.0.1.1-ga, 2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/shared/stringdedup/stringDedup.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/shared/stringdedup/stringDedup.cpp)

[10] OpenJDK. jdk27u: `src/java.base/share/classes/java/util/HashMap.java` (jdk-27.0.1.1-ga, 2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/util/HashMap.java](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/util/HashMap.java)

[11] OpenJDK. jdk27u: `src/java.base/share/classes/java/util/concurrent/ConcurrentHashMap.java` (jdk-27.0.1.1-ga, 2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/util/concurrent/ConcurrentHashMap.java](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/util/concurrent/ConcurrentHashMap.java)

[12] Aleksey Shipilëv, Sherman Shen, Tobias Hartmann. JEP 254: Compact Strings (2017) [https://openjdk.org/jeps/254](https://openjdk.org/jeps/254)

[13] Aleksey Shipilëv. JEP 280: Indify String Concatenation (2017) [https://openjdk.org/jeps/280](https://openjdk.org/jeps/280)

[14] Per Lidén. JEP 192: String Deduplication in G1 (2014) [https://openjdk.org/jeps/192](https://openjdk.org/jeps/192)

[15] Roman Kennke. JEP 519: Compact Object Headers (2025) [https://openjdk.org/jeps/519](https://openjdk.org/jeps/519)

[16] Mike Duigou, Doug Lea. JEP 180: Handle Frequent HashMap Collisions with Balanced Trees (2014) [https://openjdk.org/jeps/180](https://openjdk.org/jeps/180)

[17] Doug Lea. JEP 155: Concurrency Updates (2014) [https://openjdk.org/jeps/155](https://openjdk.org/jeps/155)

[18] Aleksey Shipilëv. JEP 142: Reduce Cache Contention on Specified Fields (2014) [https://openjdk.org/jeps/142](https://openjdk.org/jeps/142)

[19] OpenJDK Bug System. JDK-8221836: Avoid recalculating String.hash when zero (2019) [https://bugs.openjdk.org/browse/JDK-8221836](https://bugs.openjdk.org/browse/JDK-8221836)

[20] OpenJDK Bug System. JDK-8354300: Mark String.hash field @Stable (2025) [https://bugs.openjdk.org/browse/JDK-8354300](https://bugs.openjdk.org/browse/JDK-8354300)

[21] OpenJDK Bug System. JDK-8195097: Make it possible to process StringTable outside safepoint (2018) [https://bugs.openjdk.org/browse/JDK-8195097](https://bugs.openjdk.org/browse/JDK-8195097)

[22] OpenJDK Bug System. JDK-8180048: Interned string and symbol table leak memory during parallel unlinking (2017) [https://bugs.openjdk.org/browse/JDK-8180048](https://bugs.openjdk.org/browse/JDK-8180048)

[23] OpenJDK Bug System. JDK-8186958: Need method to create pre-sized HashMap (2022) [https://bugs.openjdk.org/browse/JDK-8186958](https://bugs.openjdk.org/browse/JDK-8186958)

[24] OpenJDK Bug System. JDK-8062841: ConcurrentHashMap.computeIfAbsent stuck in an endless loop (2015) [https://bugs.openjdk.org/browse/JDK-8062841](https://bugs.openjdk.org/browse/JDK-8062841)

[25] OpenJDK Bug System. JDK-8161372: ConcurrentHashMap.computeIfAbsent(k,f) locks bin when k present (2016) [https://bugs.openjdk.org/browse/JDK-8161372](https://bugs.openjdk.org/browse/JDK-8161372)

[26] oCERT (Alexander Klink, Julian Wälde). oCERT-2011-003: Multiple implementations denial-of-service via hash algorithm collision (2011) [https://www.ocert.org/advisories/ocert-2011-003.html](https://www.ocert.org/advisories/ocert-2011-003.html)

[27] NIST NVD. CVE-2011-4858: Apache Tomcat Hash Collision Denial of Service (2012) [https://nvd.nist.gov/vuln/detail/CVE-2011-4858](https://nvd.nist.gov/vuln/detail/CVE-2011-4858)

[28] FasterXML / jackson-core. Issue #332: get rid of String.intern (2016) [https://github.com/FasterXML/jackson-core/issues/332](https://github.com/FasterXML/jackson-core/issues/332)

[29] FasterXML / jackson-core. Issue #378: Change default for TokenStreamFactory.Feature.INTERN_FIELD_NAMES to false (2017) [https://github.com/FasterXML/jackson-core/issues/378](https://github.com/FasterXML/jackson-core/issues/378)

[30] Micronaut / micronaut-core. Issue #5469: Rare occurrence of Recursive update (2021) [https://github.com/micronaut-projects/micronaut-core/issues/5469](https://github.com/micronaut-projects/micronaut-core/issues/5469)

---

上一篇：[JVM-02｜对象、类与字节码容器｜Class 文件格式、双亲委派类加载、Metaspace 与类卸载](./02-classfile-classloader-metaspace.md) · [目录](./README.md) · 下一篇：[JVM-04｜对象、类与字节码容器｜CDS 归档、AOT Cache 与 Project Leyden 启动预热加速](./04-aot-cache-cds-leyden.md)
