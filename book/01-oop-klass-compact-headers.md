# JVM-01｜对象、类与字节码容器｜oop-klass 二分模型、64 位对象头与 Compact Object Headers（Lilliput）

> **一句话**：OpenJDK 27 默认开启 Compact Object Headers（JEP 534）并将 64 位对象头从 12 B 压至 8 B，通过将 22 位压缩类标识嵌入 `markWord` 高位并由 `ObjectMonitorTable` 接管重量级锁映射，在 32 GiB CompressedOops 甜区内回收 15%–25% 的小对象堆占用，同时也把非 8 B 对齐的 12 B 数组首元素偏移与 419 万类上限推到了生产排障前台。
>
> 🎯 **这篇文档解决什么问题**：把 HotSpot 运行时对象模型拆回 OpenJDK 27（`jdk-27.0.1.1-ga`）一手源码与逐字节布局，回答五个生产问题：Java 堆实例为何不带 C++ 虚表；JDK 27 默认 8 B 对象头如何在 64 位里同时容纳类标识、31 位哈希、分代年龄、Valhalla 预留位与锁标志；为何 `-Xmx32G` 即刻失去 CompressedOops 并导致 32–47 GiB 有效容量倒退；字段重排与 8 B 对齐为何使部分对象省 8 B 而另一些省 0 B；以及 `identityHashCode` 懒计算、`ObjectMonitorTable` 迁移与 12 B 数组基址如何引发线上 OOM 或静默数据损坏。
>
> 使用方式：全文按结构、成本、时序、演进四维展开，所有结构体字段、默认 JVM 参数与算例均核对 OpenJDK 27（`jdk-27.0.1.1-ga`）源码并配纯标准库复算脚本；文中公开资料核对于 2026 年 12 月。

## 导读 · 先给结论

- **结论 1（8 B 紧凑头成为 JDK 27 默认基线）**：JDK 27 通过 JEP 534 将 `UseCompactObjectHeaders` 默认改为 `true`[[13]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/globals.hpp)[[19]](https://openjdk.org/jeps/534)，并移除非压缩 64 位类指针代码路径（JDK-8363996）[[30]](https://github.com/openjdk/jdk/pull/28366)。对象头由 12 B 缩至 8 B，把 22 位 `narrowKlass` 写入 `markWord` 第 42–63 位[[3]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/oops/markWord.hpp)。SPECjbb2015 基准显示该布局减少 22% 堆占用、8% CPU 时间与 15% G1/Parallel GC 次数，并行 JSON 解析耗时降 10%[[18]](https://openjdk.org/jeps/519)[[19]](https://openjdk.org/jeps/534)。
- **结论 2（单对象缩减呈 0 B / 8 B 阶跃）**：HotSpot 默认按 `ObjectAlignmentInBytes=8` 向上对齐实例总大小[[13]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/globals.hpp)[[12]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/classfile/fieldLayoutBuilder.cpp)。紧凑头将 `java.lang.Object` 从 16 B 压至 8 B（-50.0%）、`Long` 从 24 B 压至 16 B（-33.3%）、`HashMap$Node` 从 32 B 压至 24 B（-25.0%）、`byte[12]` 从 32 B 压至 24 B（-25.0%），而 `Integer`（16 B）与 `String` 实例本体（24 B）保持不变；1,000 万条 `HashMap<Long, String(12B)>` 合计由 1,068.1 MiB 缩至 839.2 MiB（-21.43%，省 228.9 MiB）。
- **结论 3（`-Xmx32G` 即刻丢失 CompressedOops，32–47 GiB 属于倒退区）**：`Arguments::max_heap_for_compressed_oops()` 从 32 GiB（$`2^{32} \times 8`$）中扣除按最大堆对齐步长向上取整的隐式空指针保护页[[14]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/arguments.cpp)（32 MiB 对齐下精确上限为 32,736 MiB，即 31.96875 GiB）。跨线后引用由 4 B 翻倍至 8 B，含 1 个 `int` 与 4 个引用的缓存节点从 32 B 膨胀至 48 B（+50.0%），33 GiB 堆在 75% 活水位下比 31 GiB 少装 226,492,416 个对象（-29.03%），需扩至 46.50 GiB 以上才追平 31 GiB 容量[[26]](https://www.elastic.co/blog/a-heap-of-trouble)[[27]](https://support.atlassian.com/jira/kb/do-not-use-heap-sizes-between-32-gb-and-47-gb-in-jira-compressed-oops/)。
- **结论 4（`ObjectMonitorTable` 解除锁膨胀与类标识互斥）**：JDK 27 默认开启 `UseObjectMonitorTable=true` 并在紧凑头模式下强制锁定[[13]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/globals.hpp)[[14]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/arguments.cpp)。重量级锁膨胀在并发哈希表中维护对象到 `ObjectMonitor*` 的映射，仅以 CAS 把 `markWord` 最低两位改为 `0b10`[[3]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/oops/markWord.hpp)[[15]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/synchronizer.cpp)，高 22 位 `narrowKlass` 与 31 位哈希全程原地不动。
- **结论 5（紧凑头带来两条前置边界）**：22 位 `narrowKlass` 将单 JVM 可编码类总数封顶在 $`2^{22} - 1 = 4,194,303`$ 个[[10]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/oops/compressedKlass.hpp)[[11]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/oops/compressedKlass.cpp)；同时 `byte[]`/`int[]` 及压缩引用下 `Object[]` 首元素偏移由 16 B 挪至非 8 B 对齐的 12 B[[6]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/oops/arrayOop.hpp)，既曾诱发 C2 `generate_block_arraycopy` 前四字节清零缺陷（JDK-8380060）[[29]](https://github.com/openjdk/jdk/pull/30775)，也会击穿在 `Unsafe` 中硬编码 16 B 偏移的第三方库。

全文按四维脉络收口 HotSpot 对象容器底层机制：结构维度拆解 `oopDesc`、`Klass`、`java.lang.Class` 三域分工与 64 位 `markWord` 位图；成本维度定量推导 CompressedOops 四模式、32 GiB 拐点、`FieldLayoutBuilder` 重排与数组偏移；时序维度追踪原型头发布、Marsaglia XorShift 哈希懒写与 `ObjectMonitorTable` 膨胀状态机；演进维度复盘偏向锁退场、Lilliput 1 收益边界与 Lilliput 2 路线图，并以三起公开事故、订单索引算例与 12 条线上排查清单收口。

![六十四位对象头从十六字节压缩至八字节的四步演进](assets/01-oop-klass-compact-headers/fig-01.svg)

| 章节 | 回答的线上问题 | 核心机制 | 首选工具 |
|---|---|---|---|
| 第 1 章 | 实例为何没有 C++ 虚表，8 B 紧凑头如何安放类标识与哈希 | oop-klass 二分、`markWord` 位图、22 位 `narrowKlass` 编码域 | `jcmd VM.info` / JOL `internals` |
| 第 2 章 | 为何 `-Xmx32G` 更易 OOM，紧凑头究竟省多少内存 | CompressedOops 四模式、保护页扣减、`FieldLayoutBuilder` 对齐 | `-Xlog:gc+heap+coops=debug` / JOL `footprint` |
| 第 3 章 | `hashCode` 为何不取地址，锁膨胀如何保住高位类标识 | `_prototype_header`、Marsaglia XorShift、`ObjectMonitorTable` | `-XX:+PrintFlagsFinal` / `jcmd VM.metaspace` |
| 第 4 章 | 升级 JDK 27 何时收益高，何时回退 `-UseCompactObjectHeaders` | 偏向锁退役、Lilliput 1 实测收益、419 万类上限与对齐权衡 | JOL `heapdump-estimates` / JFR |
| 第 5 章 | 指针越界、31 位碰撞、12 B 数组基址如何酿成线上事故 | 32–47 GiB 断崖、生日悖论碰撞、C2 `generate_block_arraycopy` | `jcmd GC.class_histogram` / `hs_err` |
| 第 6 章 | 升级 JDK 27 或调整堆上限前如何做 12 项可量化核验 | 压缩指针校验、小对象密度、类空间水位与 `Unsafe` 偏移审计 | `jcmd` / `java -Xlog` / `jol-cli` |

---

## 第 1 章 · 结构：oop-klass 二分模型与 8 字节紧凑对象头

### 1.1 为什么 HotSpot 将对象拆成 oop 与 Klass

在 C++ 对象模型里，类只要声明 `virtual` 函数，编译器就会在每个实例首部插入 8 B 虚表指针 `vptr`。若 JVM 照搬该设计，堆里数以亿计的 `String`、`Long`、`HashMap$Node` 都将平白多背 8 B 冗余指针。HotSpot 采用「oop-klass 二分模型」分离实例状态与类型行为[[4]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/oops/klass.hpp)：

- **oop（Ordinary Object Pointer）仅存实例状态**：堆中每个对象与数组对应 C++ 的 `oopDesc`（及 `instanceOopDesc`、`arrayOopDesc`）。`src/hotspot/share/oops/oop.hpp` 明确标注「no virtual functions allowed」，并用 `static_assert(std::is_trivially_default_constructible<oopDesc>::value)` 在编译期锁死平凡布局[[1]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/oops/oop.hpp)。对象通过分配器划出原始 `HeapWord*` 后直接写头清零，绝不生成 C++ `vptr`。
- **Klass 承载类元数据与 VM 多态分派**：`Klass` 继承 `Metadata`，分配在原生内存 Metaspace 的 Class Space 区域，拥有 C++ 虚表[[4]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/oops/klass.hpp)。所有依赖运行时类型的 VM 操作（计算尺寸、GC 引用遍历、子类判定）都由 `oopDesc` 解出 `Klass*` 并转发到以 `oop_` 为前缀的方法执行，千万同类型对象共享一份描述符。
- **`java.lang.Class` 镜像连接反射层并托管静态字段**：Java 代码无法直接持有 Metaspace 中的裸 C++ 指针，每个 `Klass` 通过 `OopHandle _java_mirror` 指向堆上的 `java.lang.Class` 实例，镜像内部再注入隐藏字段反向指向 `Klass*`[[4]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/oops/klass.hpp)。类的全部 `static` 字段存放在 `Class` 镜像对象末尾（`InstanceMirrorKlass::offset_of_static_fields()`）[[12]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/classfile/fieldLayoutBuilder.cpp)，令 GC 按普通堆对象即可扫描静态引用。

为了让 GC 标记-压缩阶段免去虚调用即可算出任意对象尺寸，`Klass` 将 32 位有符号整数 `_layout_helper` 紧排在 C++ `vtable` 之后的第一个数据槽位，随后是 7 类有效运行态枚举 `KlassKind _kind` 与快速子类型判定字段组[[4]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/oops/klass.hpp)：

```text
Klass 核心热字段布局（OpenJDK 27 klass.hpp:67-164）：
1. _layout_helper (jint)：
   - > 0 ：普通实例类，高位为对齐后的实例总字节数；bit 0 置 1 表示需走分配慢路径
   - < 0 ：数组类，按 4 字节打包 MSB [ tag(8b) | hsz(8b) | ebt(8b) | log2(esz)(8b) ] LSB
           tag: 0x80=引用数组, 0xC0=基本类型数组; hsz=首元素偏移(12 B 或 16 B);
           log2(esz)=元素宽度对数，可直接作为左移指令操作数（免掩码）
   - == 0：退回虚函数 klass->oop_size(this)
2. 快速子类型判定（instanceof / checkcast）：
   - _primary_supers[8]       ：深度 <= 8 主继承链 O(1) 下标比较
   - _secondary_super_cache   ：最近命中接口单槽缓存
   - _secondary_supers_bitmap ：JDK 27 哈希二级超类位图 + _hash_slot，缓解接口缓存抖动
```

在 `oopDesc::size_given_klass(Klass* klass)`（`oop.inline.hpp:161-208`）中[[2]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/oops/oop.inline.hpp)，普通实例仅一次符号判断加一次右移 `lh >> LogHeapWordSize` 即得对象字长；数组仅取 `length()` 左移 `log2(esz)` 加 `hsz` 再一次性按 `MinObjAlignmentInBytes` 对齐，全程零虚调用。此外，`Klass` 刻意将高频读取的 `_vtable_len` 推离结构体开头，避免大量 Lambda/Stream 做 `itable` 分派时遭遇邻近元数据修改带来的伪共享[[4]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/oops/klass.hpp)。

![实例元数据与类镜像分居三域以零虚表支撑多态](assets/01-oop-klass-compact-headers/fig-03.svg)

### 1.2 64 位对象头三代变迁与 JDK 27 默认 8 B 紧凑头

对比旧版教材里「12 B 压缩头或 16 B 宽头」的双分支，OpenJDK 27 的 `oop.hpp` 与 `objLayout.cpp` 已完成结构收口[[1]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/oops/oop.hpp)[[7]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/oops/objLayout.cpp)：

```cpp
// src/hotspot/share/oops/oop.hpp:47-106 & objLayout.cpp:34-46 (OpenJDK 27)
class oopDesc {
 private:
  volatile markWord _mark;
  narrowKlass _compressed_klass;
 public:
  static int header_size() {
    return UseCompactObjectHeaders ? (sizeof(markWord) / HeapWordSize)
                                   : (sizeof(oopDesc)  / HeapWordSize);
  }
};

void ObjLayout::initialize() {
  if (UseCompactObjectHeaders) {
    _klass_mode = Compact;
    _oop_base_offset_in_bytes = sizeof(markWord);                       // 8 B
    _oop_has_klass_gap = false;
  } else {
    _klass_mode = Compressed;
    _oop_base_offset_in_bytes = sizeof(markWord) + sizeof(narrowKlass); // 12 B
    _oop_has_klass_gap = true;
  }
}
```

这段源码体现出 JDK 27 的两项硬变化：第一，通过 JDK-8363996（PR #28366）废弃 `UseCompressedClassPointers` 并删除非压缩 64 位 `Klass*` 代码路径，即便堆超过 32 GiB 关闭了 CompressedOops，类指针仍恒定压缩（命令行传 `-XX:-UseCompressedClassPointers` 会告警并忽略）[[30]](https://github.com/openjdk/jdk/pull/28366)；第二，`globals.hpp:131` 将 `UseCompactObjectHeaders` 的产品默认值改为 `true`（JEP 534）[[13]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/globals.hpp)[[19]](https://openjdk.org/jeps/534)，对象实例首个字段（或数组长度）直接从偏移 8 B 起排，`_oop_has_klass_gap` 为 `false`。

8 B 对象头装下全部运行时元数据的秘密位于 `src/hotspot/share/oops/markWord.hpp`[[3]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/oops/markWord.hpp)：

```text
OpenJDK 27 64 位 markWord 逐位布局（MSB bit 63 -> LSB bit 0）：

非紧凑头（-XX:-UseCompactObjectHeaders，总头长 12 B = markWord 8 B + _compressed_klass 4 B）：
+--------------+------------------------+------------+-------+------------+--------+
|  unused: 22  |        hash: 31        | valhalla:4 | age:4 | self-fwd:1 | lock:2 |
| bits 63..42  |      bits 41..11       | bits 10..7 | 6..3  |   bit 2    |  1..0  |
+--------------+------------------------+------------+-------+------------+--------+

紧凑头默认（+XX:+UseCompactObjectHeaders，总头长 8 B = 仅 markWord 8 B）：
+--------------+------------------------+------------+-------+------------+--------+
|   klass: 22  |        hash: 31        | valhalla:4 | age:4 | self-fwd:1 | lock:2 |
| bits 63..42  |      bits 41..11       | bits 10..7 | 6..3  |   bit 2    |  1..0  |
+--------------+------------------------+------------+-------+------------+--------+
位宽验算：22 + 31 + 4 + 4 + 1 + 2 = 64 bits
```

六个位域分工清晰[[3]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/oops/markWord.hpp)：

- **`lock: 2`（bits 1..0，`lock_shift = 0`）**：`0b00` 轻量快锁、`0b01` 无锁、`0b10` 监视器重量锁、`0b11` GC 标记/转发。
- **`self-fwd: 1`（bit 2，`self_fwd_shift = 2`）**：处理疏散型 GC 疏散失败（Evacuation Failure）时的原地自转发。正常转发目标指针按至少 8 B 对齐，低 3 位恒为 `0b000`，写入 `0b11` 后 bit 2 仍为 0；自转发则置 bit 2 为 1 并保留高位 `klass:22` 与 `hash:31`，`is_forwarded()` 以 `(value & 0b111) >= 3` 一条指令同时判定普通转发（`0b011`）与自转发（`0b1xx`）。
- **`age: 4`（bits 6..3，`age_shift = 3`）**：分代晋升年龄计数器，最大值 `max_age = 15`，构成 `-XX:MaxTenuringThreshold` 的位宽上限。
- **`valhalla: 4`（bits 10..7，`valhalla_reserved_shift = 7`）**：为 Project Valhalla 值对象预留的 4 位元数据槽[[18]](https://openjdk.org/jeps/519)[[19]](https://openjdk.org/jeps/534)。
- **`hash: 31`（bits 41..11，`hash_shift = 11`）**：缓存 31 位身份哈希，全零（`no_hash = 0`）表示未计算。JDK 27 落地版本完整保留了 31 位宽度，没有像早期原型那样缩减至 25/26 位。
- **`klass: 22`（bits 63..42，`klass_shift = 42`）**：紧凑头模式下取代原 `unused:22`。`oopDesc::narrow_klass()` 直接执行 `value() >> 42`[[2]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/oops/oop.inline.hpp)；C2 机器码则可按 `klass_offset_in_bytes = 4` 从对象偏移 4 B 加载高 32 位再右移 `klass_shift_at_offset = 10` 位[[1]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/oops/oop.hpp)[[3]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/oops/markWord.hpp)。

![紧凑头将二十二位类标识嵌进标记字消除类指针缝隙](assets/01-oop-klass-compact-headers/fig-02.svg)

### 1.3 22 位 `narrowKlass` 编码域与 419 万类上限

22 位 `narrowKlass` 排除保留零值后最多编码 $`2^{22} - 1 = 4,194,303`$ 个有效类标识[[11]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/oops/compressedKlass.cpp)。为了覆盖默认 1 GiB（`-XX:CompressedClassSpaceSize=1g`）、上限 4 GiB 的类空间，`CompressedKlassPointers` 将紧凑头下的最大移位从 3（8 B 对齐）扩大至 10（1,024 B 对齐）[[10]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/oops/compressedKlass.hpp)：

| 几何参数 | 非紧凑头（`-XX:-UseCompactObjectHeaders`） | JDK 27 紧凑头（`+XX:+UseCompactObjectHeaders`） | 源码出处 |
|---|---|---|---|
| `narrow_klass_pointer_bits` | 32 bits | 22 bits | `compressedKlass.hpp:109-110` |
| `max_shift` | 3（8 B 对齐） | 10（1 KiB 对齐） | `compressedKlass.hpp:116-117` |
| 有效类 ID 上限 | $`2^{32} - 1`$（受 4 GiB 空间制约） | $`2^{22} - 1 = 4,194,303`$ | `compressedKlass.cpp:155-168` |
| `_base` 与 `_shift` 策略 | 优先 Zero-Based（x64 选 0/3，AArch64 恒 0） | 固定 `_base = addr`，`_shift` 收缩至 `>= 6`（64 B） | `compressedKlass.cpp:239-289` |

在 `CompressedKlassPointers::initialize()` 中[[11]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/oops/compressedKlass.cpp)，紧凑头不强求 Zero-Based，直接固定 `_base = addr`（Klass Range 起点），再从 `max_shift = 10` 向下递减，循环条件为 `nth_bit(22 + s - 1) > len` 且 `s > log2(64)`（严格大于 `len` 而非大于等于）：因此类空间 + CDS < 256 MiB 时取 `shift = 6`（64 B 对齐），恰好 256 MiB 时取 `shift = 7`（128 B 对齐），默认 1 GiB 类空间时取 `shift = 9`（512 B 对齐），2 GiB 至 4 GiB 上限时取 `shift = 10`（1 KiB 对齐）。同时通过 `establish_protection_zone()` 在起点映射 `MEM_PROT_NONE` 保护页，杜绝偏移 0 处编出非法的 `narrowKlass == 0`[[11]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/oops/compressedKlass.cpp)。开启 CDS / AOT Cache 时，运行时改调 `initialize_for_given_encoding()` 精确复现归档期的 `base` 与 `shift`。常规微服务加载类数多在数千至数万，距离 419 万尚有两个数量级裕度；仅对动态生成数百万未卸载类的特殊平台，才需显式回退 `-XX:-UseCompactObjectHeaders`[[19]](https://openjdk.org/jeps/534)。

---

## 第 2 章 · 成本：CompressedOops 四模式、32 GiB 拐点与字段重排补齐

### 2.1 `CompressedOops` 四种模式与隐式空指针检查

在 64 位进程中，CompressedOops 利用堆对象地址按 `ObjectAlignmentInBytes`（默认 8 B）对齐、低 3 位恒为零的不变式，用 32 位无符号 `narrowOop` 寻址 $`2^{32} \times 8 = 2^{35} = 32\text{ GiB}`$ 堆空间[[8]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/oops/compressedOops.hpp)[[23]](https://shipilev.net/jvm/anatomy-quarks/23-compressed-references/)：

$$
\text{decode}(v) = \text{base} + (v \ll \text{shift}), \qquad \text{encode}(p) = (p - \text{base}) \gg \text{shift}
$$

其中 `v == 0` 表示 `null`。`CompressedOops::initialize()`（`compressedOops.cpp:49-87`）依堆映射终址自动选择四种模式[[8]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/oops/compressedOops.hpp)[[9]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/oops/compressedOops.cpp)：

1. **Mode 0 · `UnscaledNarrowOop`（`base = 0, shift = 0`，日志 `32-bit`）**：堆终址 ≤ 4 GiB。32 位窄指针即虚拟地址本身，零移位零加法。
2. **Mode 1 · `ZeroBasedNarrowOop`（`base = 0, shift = 3`，日志 `Zero based`）**：堆终址落于 4–32 GiB。解码仅需 `v << 3`，x86-64 SIB 变址（`[reg*8 + disp]`）与 AArch64 移位访存可将左移直接吞并进访存指令，是生产中大堆的首选甜区[[23]](https://shipilev.net/jvm/anatomy-quarks/23-compressed-references/)。
3. **Mode 2 · `DisjointBaseNarrowOop`（`base > 0` 且 32 GiB 对齐，`shift = 3`）**：高位堆基址与低 35 位互不重叠（`is_disjoint_heap_base_address()` 为真），解码可用按位或 `base | (v << 3)`，但固定占用一个基址寄存器（如 x64 的 `r12`）。
4. **Mode 3 · `HeapBasedNarrowOop`（任意 `base`，`shift = 3`）**：通用加减法兜底；在 JDK 27 中显式开启 `-XX:+AOTCompatibleOopCompression` 也会强制走此模式，使 AOT Cache 预编译机器码不绑定启动时碰巧落入的低地址区间[[9]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/oops/compressedOops.cpp)[[13]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/globals.hpp)。

为了让 JIT 省掉显式空指针分支判断、改靠硬件缺页信号（`SIGSEGV`）转译 `NullPointerException`（隐式空指针检查），在非零基址模式下 HotSpot 将 `_base` 设在堆真实起点前至少一页的受保护页面（`base() <= heap_start - os::vm_page_size()`）[[9]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/oops/compressedOops.cpp)。正是这页前置保护页，直接决定了 `-Xmx32G` 整点必然越界。

![四种压缩指针模式与宽指针在寻址与带宽上的权衡](assets/01-oop-klass-compact-headers/fig-04.svg)

### 2.2 为什么 `-Xmx32G` 即刻关闭 CompressedOops：32–47 GiB 容量倒退区

查看 `src/hotspot/share/runtime/arguments.cpp:1436-1469` 的精确阈值公式[[14]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/arguments.cpp)：

```cpp
// src/hotspot/share/runtime/arguments.cpp:1436-1469
OopEncodingHeapMax = (uint64_t(max_juint) + 1) << LogMinObjAlignmentInBytes;

size_t Arguments::max_heap_for_compressed_oops() {
  size_t displacement_due_to_null_page = align_up(os::vm_page_size(),
                                                  _conservative_max_heap_alignment);
  LP64_ONLY(return OopEncodingHeapMax - displacement_due_to_null_page);
}

void Arguments::set_use_compressed_oops() {
  size_t max_heap_size = MAX3(MaxHeapSize, InitialHeapSize, MinHeapSize);
  if (max_heap_size <= max_heap_for_compressed_oops()) {
    if (FLAG_IS_DEFAULT(UseCompressedOops)) FLAG_SET_ERGO(UseCompressedOops, true);
  } else if (UseCompressedOops && !FLAG_IS_DEFAULT(UseCompressedOops)) {
    warning("Max heap size too large for Compressed Oops");
    FLAG_SET_DEFAULT(UseCompressedOops, false);
  }
}
```

前置 null 保护页按 GC 的 `_conservative_max_heap_alignment`（32 GiB G1 堆通常为 32 MiB）向上取整后，真实上限为：

$$
H_{\max} = 32,768\text{ MiB} - 32\text{ MiB} = 32,736\text{ MiB} = 31.96875\text{ GiB}
$$

因此把堆设为 `-Xmx32G`（32,768 MiB）时 `UseCompressedOops` 会静默关闭（强传 `+UseCompressedOops` 亦会被告警覆盖）[[14]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/arguments.cpp)。若还要确保拿到 Zero-Based 模式，工程上通常将安全线压在 `-Xmx31G` 或约 30.5 GiB[[26]](https://www.elastic.co/blog/a-heap-of-trouble)。

以引用密集型节点 `CacheNode`（1 个 `int` + 4 个对象引用）为例，经 `calc/01.py` 精确复算：
- **31 GiB 堆（+COH 8 B 头 + 4 B 引用）**：8 + 4 + 16 = 28 B，对齐后占 32 B；按 75% 活水位计算可装 780,140,544 个节点。
- **33 GiB 堆（-COOP，8 B 头 + 8 B 宽引用）**：8 + 4 + 32 = 44 B，对齐后跳至 48 B（单对象膨胀 +50.0%）；75% 活水位下仅能装 553,648,128 个节点——多花 2 GiB 内存反少装 226,492,416 个对象（容量下降 -29.03%），需把堆拉到 $`31 \times (48/32) = 46.50\text{ GiB}`$ 才追平 31 GiB 的有效容量[[27]](https://support.atlassian.com/jira/kb/do-not-use-heap-sizes-between-32-gb-and-47-gb-in-jira-compressed-oops/)。

至于通过 `-XX:ObjectAlignmentInBytes=16` 将移位扩至 4 位以换取 64 GiB 压缩指针上限的做法[[24]](https://shipilev.net/jvm/anatomy-quarks/24-object-alignment/)，代价是小对象填充税剧增：`Object` 由 8 B 涨回 16 B（+100%）、`HashMap$Node` 由 24 B 涨回 32 B（+33.3%）、`String` 由 24 B 涨至 32 B（+33.3%），千万条 `HashMap<Long, String(12B)>` 单条由 88 B 反弹回 112 B（+27.27%），完全抵消了 8 B 紧凑头省出的 228.9 MiB。仅当平均对象尺寸远大于 128 B 且单机堆刚好处在 36–56 GiB 时才值得评估 16 B 对齐。

### 2.3 `FieldLayoutBuilder` 字段重排与数组偏移变迁

`src/hotspot/share/classfile/fieldLayoutBuilder.cpp` 在类加载期按五条规则重排字段，以最小化空洞并压缩 GC 扫描用的 `OopMapBlock` 数量[[12]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/classfile/fieldLayoutBuilder.cpp)：

1. **重建父类并回收空洞**：`initialize_instance_layout()` 先放入 `base_offset_in_bytes()`（8 B 或 12 B）对象头块；存在父类时经 `reconstruct_layout()` 与 `fill_holes()` 标记父类内部缝隙，只要父类无 `@Contended` 注解，子类短字段可回填父类尾空洞。
2. **基本类型按宽度降序**：`FieldGroup::sort_by_size()` 按 8 B → 4 B → 2 B → 1 B 排序。
3. **引用块随父类尾字段协同**：父类以引用结尾（`_super_ends_with_oop`）则子类先排引用再排基本类型，以便 `nonstatic_oop_maps->compact()` 合并父子 `OopMapBlock`；否则先排基本类型将引用留到末尾。
4. **Best-Fit 空洞填充**：`FieldLayout::add()` 反向扫描现有 `EMPTY` 块寻找满足尺寸与对齐的最小缝隙（例如 12 B 头下首字段为 `long` 留出的 12..15 B `klass_gap` 会被后续 `int`/`byte` 回填）。
5. **`@Contended` 隔离与 8 B 尾部对齐**：对 `@Contended` 组前后插 `ContendedPaddingWidth`（默认 128 B）填充块；末尾经 `align_object_size()` 向上对齐至 `ObjectAlignmentInBytes`（8 B）倍数。

正因最后一步按 8 B 取整，在无额外内部对齐空洞时，去掉对象头后净载荷长 $`L`$ 满足 $`L \bmod 8 \in \{0, 5, 6, 7\}`$ 的类在 COH 下直接跨阶梯省 8 B，而 $`L \bmod 8 \in \{1, 2, 3, 4\}`$ 的类省 0 B。下表由 `calc/01.py` 逐字节复算：

| 典型类 / 结构 | 前 JDK 27 宽头宽引用（16 B+8 B） | JDK 27 大堆（12 B+8 B） | JDK 27 传统头（-COH, 12 B+4 B） | JDK 27 默认（+COH, 8 B+4 B） | COH vs 12 B+4 B |
|---|---|---|---|---|---|
| `java.lang.Object` | 16 B | 16 B | 16 B | 8 B | -8 B（-50.0%） |
| `java.lang.Integer` | 24 B | 16 B | 16 B | 16 B | 0 B（0.0%） |
| `java.lang.Long` | 24 B | 24 B | 24 B | 16 B | -8 B（-33.3%） |
| `java.lang.String`（JDK 9+） | 32 B | 32 B | 24 B | 24 B | 0 B（0.0%） |
| `HashMap$Node` | 48 B | 40 B | 32 B | 24 B | -8 B（-25.0%） |
| `ConcurrentHashMap$Node` | 48 B | 40 B | 32 B | 24 B | -8 B（-25.0%） |
| `TwoInts`（2 个 `int`） | 24 B | 24 B | 24 B | 16 B | -8 B（-33.3%） |
| `MixedSample`（`byte,long,int,ref`） | 40 B | 40 B | 32 B | 32 B | 0 B（0.0%） |

以 `MixedSample`（净载荷 17 B）为例：12 B 头下 `int c` 回填 12..15 B `klass_gap`，`long b` 在 16..23 B，`byte a` 在 24 B，`ref d` 在 28..31 B，总计 32 B（填充 3 B）；8 B 头下 `long b` 落于 8..15 B，`int c` 在 16..19 B，`byte a` 在 20 B，`ref d` 在 24..27 B，28 B 对齐后仍是 32 B（填充 7 B）。

数组布局由 `src/hotspot/share/oops/arrayOop.hpp:57-92` 决定[[6]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/oops/arrayOop.hpp)：`length` 位于 `oopDesc::base_offset_in_bytes()`（COH 下 8 B，非 COH 下 12 B），`header_size_in_bytes()` 为 `length_offset + 4`（COH 下 12 B，非 COH 下 16 B）。`base_offset_in_bytes(type)` 仅对 `long[]`、`double[]` 及非压缩 `Object[]` 向上对齐至 16 B；对 `byte[]`/`boolean[]`/`short[]`/`char[]`/`int[]`/`float[]` 与压缩 `Object[]`，首元素基址从 16 B 前移至非 8 B 对齐的 12 B。于是短 ASCII 字符串底层 `byte[12]` 从 32 B 压至 24 B、`byte[4]` 从 24 B 压至 16 B；同时 `max_array_length()` 为避免内部 `int` 字长计数溢出而扣除 `hdr_size_in_words`，令数组长度上限低于 `Integer.MAX_VALUE`[[6]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/oops/arrayOop.hpp)。

汇总到 1,000 万条 `HashMap<Long, String(12B LATIN1)>`（4,000 万个对象），`calc/01.py` 给出完整内存对比：

| 运行模式（1,000 万条记录） | `Node` | `Long` | `String` | `byte[12]` | 单条合计 | 1,000 万条总计 | 相对 12 B+4 B |
|---|---|---|---|---|---|---|---|
| 前 JDK 27 宽头宽引用（16 B+8 B） | 48 B | 24 B | 32 B | 32 B | 136 B | 1,297.0 MiB（1.267 GiB） | +21.43% |
| JDK 27 大堆（12 B+8 B） | 40 B | 24 B | 32 B | 32 B | 128 B | 1,220.7 MiB（1.192 GiB） | +14.29% |
| JDK 27 传统头（-COH, 12 B+4 B） | 32 B | 24 B | 24 B | 32 B | 112 B | 1,068.1 MiB（1.043 GiB） | 基准（0.0%） |
| JDK 27 默认紧凑头（+COH, 8 B+4 B） | 24 B | 16 B | 24 B | 24 B | 88 B | 839.2 MiB（0.820 GiB） | -21.43%（省 228.9 MiB） |
| JDK 27 16 B 对齐（+COH, Align=16） | 32 B | 16 B | 32 B | 32 B | 112 B | 1,068.1 MiB（1.043 GiB） | 0.0%（填充抵消） |

![字段降序重排与八字节对齐决定紧凑头的真实省幅](assets/01-oop-klass-compact-headers/fig-05.svg)

---

## 第 3 章 · 时序：原型头发布、hashCode 懒写与 ObjectMonitorTable 迁移

### 3.1 对象头一次性发布：`_prototype_header` 与 `MemAllocator::finish`

对象在 TLAB 完成指针碰撞与清零后，通过 `klass.cpp:273-285` 与 `memAllocator.cpp:369-387` 完成对象头初始化发布[[5]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/oops/klass.cpp)[[16]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/shared/memAllocator.cpp)：

```cpp
// src/hotspot/share/oops/klass.cpp:273-285 & gc/shared/memAllocator.cpp:375-387
static markWord make_prototype(const Klass* kls) {
  markWord prototype = markWord::prototype(); // 0b01 unlocked
  if (UseCompactObjectHeaders) {
    prototype = prototype.set_narrow_klass(CompressedKlassPointers::encode(const_cast<Klass*>(kls)));
  }
  return prototype;
}

oop MemAllocator::finish(HeapWord* mem) const {
  if (UseCompactObjectHeaders) {
    oopDesc::release_set_mark(mem, _klass->prototype_header());
  } else {
    oopDesc::set_mark(mem, markWord::prototype());
    oopDesc::release_set_klass(mem, _klass);
  }
  return cast_to_oop(mem);
}
```

新类构造 `Klass` 时即把 22 位 `narrowKlass` 与无锁位 `0b01` 预先编码进 `_prototype_header`[[4]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/oops/klass.hpp)。紧凑头下分配新对象省去 `klass_gap` 归零与独立写类指针，仅一条 64 位 `release_set_mark` 原子发布整个头，并发收集器绝不会观测到头字段撕裂态。

### 3.2 `FastHashCode` 懒计算与 31 位碰撞边界

对象初建时 `hash:31` 全为零。因为移动式 GC 会反复搬迁对象物理地址，身份哈希无法直接取内存地址，只能延迟到首次调用未覆写 `Object.hashCode()` 或 `System.identityHashCode()` 时由 PRNG 生成并写回对象头持久化保存[[25]](https://shipilev.net/jvm/anatomy-quarks/26-identity-hash-code/)。`src/hotspot/share/runtime/synchronizer.cpp:602-664` 的默认路径如下[[15]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/synchronizer.cpp)：

```cpp
// src/hotspot/share/runtime/synchronizer.cpp:621-664（默认 -XX:hashCode=5 路径）
unsigned t = current->_hashStateX;
t ^= (t << 11);
current->_hashStateX = current->_hashStateY;
current->_hashStateY = current->_hashStateZ;
current->_hashStateZ = current->_hashStateW;
unsigned v = current->_hashStateW;
v = (v ^ (v >> 19)) ^ (t ^ (t >> 8));
current->_hashStateW = v;
intptr_t value = v & markWord::hash_mask; // 31 位 0x7fffffff
if (value == 0) value = 0xBAD;            // 0 保留表示未计算

// FastHashCode 安装路径（UseObjectMonitorTable=true 时三锁态统一短路）
if (UseObjectMonitorTable || !mark.has_monitor()) {
  if ((hash = mark.hash()) != 0) return hash;
  hash = get_next_hash(current, obj);
  if (obj->cas_set_mark(mark.copy_set_hash(hash), mark) == mark) return hash;
}
```

三条源码事实需牢记：
- **默认 `-XX:hashCode=5` 消除全局争用**：`globals.hpp:764` 默认采用线程局部 Marsaglia XorShift（4 个私有 32 位状态字），彻底规避了 `hashCode=0`（全局 `os::random()`）的缓存行乒乓，也应清理遗留脚本中会令哈希表退化为单链的 `hashCode=2`（恒返回 1）[[13]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/globals.hpp)[[15]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/synchronizer.cpp)。
- **31 位值域碰撞概率远高于直觉**：有效空间 $`N = 2^{31} - 1 = 2,147,483,647`$。经 `calc/01.py` 按生日悖论复算：1,000 个对象碰撞率 0.0233%；10,000 个对象达 2.3012%；仅 **54,562** 个对象即触达 50% 碰撞阈值；100,000 个对象碰撞率高达 90.2537%。单个固定消息类对 40 或 100 个排除类型比对的单次启动碰撞概率分别为 $`1.863 \times 10^{-8}`$ 与 $`4.657 \times 10^{-8}`$，在高频 CI 或大规模集群中必然兑现[[28]](https://github.com/apache/incubator-seata/issues/8331)。
- **`UseObjectMonitorTable=true` 令哈希写入永不触发锁膨胀**：无论对象无锁（`0b01`）、轻量锁（`0b00`）还是重量锁（`0b10`），`FastHashCode()` 都走 10 行 CAS 短路原地写入，彻底告别旧版顺着 `ObjectMonitor*` 读写 displaced header 并防范异步通缩的复杂竞态[[15]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/synchronizer.cpp)。

### 3.3 `ObjectMonitorTable` 迁移：如何彻底保护 `klass:22` 不被锁膨胀覆写

旧版 HotSpot 在重量级锁膨胀时会把 64 位 `ObjectMonitor*` 指针直接覆写进 `markWord`，把原对象头备份到 `ObjectMonitor::_header`（displaced mark word）。在 8 B 紧凑头下，`klass:22` 位于 `markWord` 高位，若允许锁膨胀覆写 `markWord`，所有线程与并发 GC 在每次读取 `oop->klass()` 时都得先分支判 `0b10` 再解引用 `ObjectMonitor*`，并与异步监视器通缩产生高危生命周期竞态。

OpenJDK 27 用全局并发开地址表 `ObjectMonitorTable`（`objectMonitorTable.hpp`）根除了这一耦合：`globals.hpp:1947` 默认开启 `UseObjectMonitorTable=true`，`arguments.cpp:3462` 在开启紧凑头时强制拒绝 `-XX:-UseObjectMonitorTable`[[13]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/globals.hpp)[[14]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/arguments.cpp)。

- **轻量锁（Fast-Lock）**：将对象压入当前线程私有 `LockStack` 数组，仅以 CAS 把 `markWord` 低两位从 `0b01` 翻为 `0b00`，高 62 位（`klass:22`、`hash:31`、`age:4`）原封不动[[3]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/oops/markWord.hpp)。
- **重量锁膨胀（`inflate_fast_locked_object()`，`synchronizer.cpp:2066-2120`）**[[15]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/synchronizer.cpp)：先调 `FastHashCode()` 确保对象拥有非零 31 位身份哈希作为表键（防 GC 移动地址导致哈希键失效）；再通过 `get_or_insert_monitor()` 在负载因子低至 `GROW_LOAD_FACTOR = 0.125` 的并发开地址表（哨兵 `empty=0, tombstone=1, removed=2`）中插入 `ObjectMonitor*`；随后用 CAS 循环仅把 `markWord` 最低两位由 `0b00` 置为 `0b10`；最后把 `ObjectMonitor*` 存入持锁线程局部缓存 `om_set_monitor_cache()` 以抵消后续重入的查表开销。

由此建立起 JDK 27 紧凑头最关键的安全不变量：只要对象不在 GC 疏散转发的瞬间（`lock != 0b11`），其 `markWord` 高 22 位在全生命周期内恒为不可变 `narrowKlass`，所有类型读取保持无分支单次位移。

![标记字五态流转在监视器表加持下全程保住类标识](assets/01-oop-klass-compact-headers/fig-06.svg)

![原型头发布与哈希懒写同监视器膨胀的三阶段时序](assets/01-oop-klass-compact-headers/fig-07.svg)

---

## 第 4 章 · 演进：偏向锁退役、Lilliput 1 落地与 Lilliput 2 边界

### 4.1 从偏向锁退役到 JDK 27 三路收口

JDK 6–14 的偏向锁占据了 `markWord` 高 54 位以存放 `JavaThread*`，但在现代多核与并发集合主导的负载下，跨线程竞争或调用 `identityHashCode()` 触发的偏向撤销成本远超一条无竞争 CAS 指令。JDK 15 通过 JEP 374 默认禁用并废弃偏向锁，JDK 18 彻底移除相关代码[[20]](https://openjdk.org/jeps/374)。随后 JDK 21–23 用线程私有 `LockStack` 取代旧栈锁（退出栈指针覆写），JDK 24 引入 `ObjectMonitorTable` 取代监视器指针覆写——当偏向锁指针、栈锁指针与监视器指针三者全部退出 `markWord` 后，Project Lilliput 第一阶段（64 位紧凑头）迎来了四个版本的平滑收口[[21]](https://openjdk.org/projects/lilliput/)：

- **JDK 24（JEP 450，2025）**：实验特性落地，真实应用实测活数据缩减 10%–20%[[17]](https://openjdk.org/jeps/450)。
- **JDK 25（JEP 519，2025）**：经 Oracle 全量套件与 Amazon 数百生产服务（含向 JDK 17/21 移植验证）检验后转正为产品特性[[18]](https://openjdk.org/jeps/519)。
- **JDK 27（JEP 534 + JDK-8363996 + JDK-8379782，2026）**：`UseCompactObjectHeaders=true`、`UseObjectMonitorTable=true` 同步成为默认基线，非压缩类指针模式正式移除，SAP SapMachine 同步默认启用[[13]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/globals.hpp)[[19]](https://openjdk.org/jeps/534)[[30]](https://github.com/openjdk/jdk/pull/28366)。

### 4.2 实测收益与业务画像敏感度

JEP 519/534 公布的官方基准显示：SPECjbb2015 减少 22% 堆空间占用、8% CPU 时间与 15% G1/Parallel GC 次数，高并行 JSON 解析器提速 10%[[18]](https://openjdk.org/jeps/519)[[19]](https://openjdk.org/jeps/534)。4 B 头部缩减之所以能连带降低 8%–10% CPU 耗时，源于内存层级带宽杠杆：在 64 B CPU 缓存行里，`HashMap$Node` 从 32 B 压至 24 B 使单位缓存行承载的节点数提高 33%，L2/L3 缓存未命中率回落；同等 QPS 下 TLAB 分配字节速率下降 10%–22%，拉长 Eden 填满间隔并按比例减少 GC 疏散拷贝字节数。收益大小直接取决于平均对象尺寸——JEP 450 指出常规 Java 服务平均对象尺寸为 32–64 B，头占比高达 18.75%–37.5%，压成 8 B 收益直观[[17]](https://openjdk.org/jeps/450)；而若进程 90% 堆内存被 64 KiB 大 `byte[]` 缓冲池占据，则紧凑头带来的堆缩减趋近 0%。

### 4.3 协同边界、选型规则与 Lilliput 2 前景

线上落地需盯紧四条边界：第一，非 ZGC 收集器（G1/Parallel/Shenandoah）的紧凑头转发编码支持堆上限至 8 TiB（超限自动退回 12 B 头），分代 ZGC 采用 64 位染色指针不启用 CompressedOops 但兼容紧凑头[[17]](https://openjdk.org/jeps/450)；第二，CDS / AOT Cache 归档堆中已按导出期布局预写 8 B 原型头，训练与生产需保持 `UseCompactObjectHeaders` 一致[[11]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/oops/compressedKlass.cpp)；第三，常规服务保持 JDK 27 默认 `+UseCompactObjectHeaders` + `ObjectAlignmentInBytes=8` + `-Xmx31G`，活跃类数可能破 400 万时回退 `-XX:-UseCompactObjectHeaders`，单机确需跨 32 GiB 时跳过 32–47 GiB 倒退区直跳 `-Xmx48G+`；第四，Project Lilliput 2 已规划 32 位（4 B）对象头蓝图（19 位 `narrowKlass` 约 52 万类、按需尾部追加的紧凑身份哈希与 4 KiB 块 Sliding-Forwarding）[[21]](https://openjdk.org/projects/lilliput/)，但 OpenJDK 27（`jdk-27.0.1.1-ga`）中尚未合入，线上容量仍以 8 B 默认头为准。

![按堆规模与类总数选定对象头与对齐参数的决策树](assets/01-oop-klass-compact-headers/fig-08.svg)

---

## 第 5 章 · 典型故障与公开事故：指针越界、哈希碰撞与数组基址偏移

### 5.1 【公开事故】Elastic 与 Atlassian Jira Data Center：`-Xmx32G` 跨过 CompressedOops 边界引发有效堆容量倒退与 OOM（2016–2025）

- **一手出处**：Elastic 工程博客 *A Heap of Trouble: Managing Elasticsearch's Managed Heap*（Jason Tedor, 2016，2020 更新）[[26]](https://www.elastic.co/blog/a-heap-of-trouble) 与 Atlassian 官方支持文档 *Do not use heap sizes between 32 GB and 47 GB in Jira - Compressed OOPS*（持续维护至 2025）[[27]](https://support.atlassian.com/jira/kb/do-not-use-heap-sizes-between-32-gb-and-47-gb-in-jira-compressed-oops/)。
- **现象与根因**：在 Elasticsearch 节点与 Atlassian Jira/Confluence/Bamboo Data Center 生产环境中，运维遇到 30–31 GiB 堆水位告警时小步扩至 32–47 GiB，上线后反而更快触发 `java.lang.OutOfMemoryError: Java heap space` 与 `GC overhead limit exceeded`。根因正是 `Arguments::max_heap_for_compressed_oops()` 扣除对齐后的 null 保护页使精确上限落在 31.97 GiB[[14]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/arguments.cpp)：跨入 32 GiB 即静默关闭 CompressedOops，堆内全部对象引用从 4 B 翻倍为 8 B，引用密集结构膨胀 20%–50%，不仅吞光新增堆空间还压低了 CPU 缓存行密度[[26]](https://www.elastic.co/blog/a-heap-of-trouble)[[27]](https://support.atlassian.com/jira/kb/do-not-use-heap-sizes-between-32-gb-and-47-gb-in-jira-compressed-oops/)。
- **官方处置**：Elasticsearch 自 2.2.0 起在启动日志和 Nodes Info API 强制打印压缩指针状态，建议单节点堆压在 ~30.5–31 GiB 以内并将余量留给 OS 页缓存；Atlassian 将 32–47 GB 列为明确禁区，要求越过 31 GiB 时直接设置 `-Xms` = `-Xmx` ≥ 48 GB[[26]](https://www.elastic.co/blog/a-heap-of-trouble)[[27]](https://support.atlassian.com/jira/kb/do-not-use-heap-sizes-between-32-gb-and-47-gb-in-jira-compressed-oops/)。

### 5.2 【公开事故】Apache Seata 与 Fastjson2：`System.identityHashCode(Class)` 31 位碰撞破坏 JSONB 引用路径（2026）

- **一手出处**：Apache Seata GitHub Issue `#8331` — *[Bug] FASTJSON2 class identity hash collision can corrupt JSONB reference paths*（2026-11-17）[[28]](https://github.com/apache/incubator-seata/issues/8331)。
- **现象与根因**：在 Apache Seata 2.x（集成 `fastjson2 2.0.52`，并在 2.0.65 / 2.0.66 复现）的 JDK 17 CI 中，`Fastjson2ConcurrentRefDeserializationTest` 突发 200/200 并发反序列化全败，单线程顺序解码同样报出 40 个无效字段；序列化生成的 JSONB 共享引用路径丢失列表下标，原本的 `$.msgs[0].msgIds` 退化为无效路径 `$.msgs.msgIds`[[28]](https://github.com/apache/incubator-seata/issues/8331)。排查发现该故障源于单线程哈希碰撞：Fastjson2 的 `ObjectWriterProvider.isNotReferenceDetect(Class)` 仅用 `System.identityHashCode(Class)` 在排序整型数组 `NOT_REFERENCES_TYPE_HASH_CODES` 中二分查找来判断跳过引用追踪，而 HotSpot 存于 `markWord` 的身份哈希只有 31 位、不保证唯一[[3]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/oops/markWord.hpp)[[15]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/synchronizer.cpp)。该次进程中 `BatchResultMessage.class` 的 31 位哈希恰好与排除类型碰撞，导致误跳引用索引维护[[28]](https://github.com/apache/incubator-seata/issues/8331)。
- **复现与修复**：隔离探针将该类哈希注入排除数组后完整复现 40 个无效顺序字段与 200/200 并发失败；试验补丁在哈希数组预筛命中后补充按真实 `Class` 对象身份（引用相等）二次确认，立刻恢复 `$.msgs[0].msgIds` 路径并通过全部测试[[28]](https://github.com/apache/incubator-seata/issues/8331)。

### 5.3 【公开事故】OpenJDK HotSpot JDK-8380060：Compact Object Headers 将 `byte[]` 基址移至 12 B 引发 C2 `arraycopy` 前导四字节清零（2026）

- **一手出处**：OpenJDK 官方 PR `#30775`（及合入 PR `#30873`）— *8380060: C2: Wrong execution with COH and arraycopy*（2026-04，影响 JDK 25，修复于 JDK 27 b20）[[29]](https://github.com/openjdk/jdk/pull/30775)。
- **现象与根因**：开启 `-XX:+UseCompactObjectHeaders` 运行数小时后，一个返回 URL 安全编码字符串的函数在方法晋升至 Tier-4 C2 编译后突然输出前 4 个字节全为零（`0x00`）的损坏 `byte[]`；关闭紧凑头或 `-XX:DisableIntrinsic=_arraycopy` 后恢复正常，循环复现脚本 20 次迭代内即稳定触发[[29]](https://github.com/openjdk/jdk/pull/30775)。根因穿透对象头直达 C2 内存图：紧凑头使 `arrayOopDesc::base_offset_in_bytes(T_BYTE)` 从 16 B 变为非 8 B 对齐的 12 B[[6]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/oops/arrayOop.hpp)，C2 的 `generate_block_arraycopy` 为了对齐后续 8 B `long` 批量拷贝，进入传统 16 B 偏移下从未走过的冷门路径——先以 typed memory slice 发射一对 32 位 `LoadI`/`StoreI` 拷贝偏移 12..15 B。但源数组此前由 clone 优化的 `Arrays.copyOfRange` 通过 raw memory slice 写入初始化，typed memory slice 未记录该写入，导致 IGVN 误把 `LoadI` 常量折叠为零，静默清零目标数组前 4 字节[[29]](https://github.com/openjdk/jdk/pull/30775)。
- **修复与警示**：OpenJDK 放弃了 PR `#30775` 修改 clone `ArrayCopyNode` 更新全切片的初版方案，改为在 PR `#30873` 中移除了逃逸分析 `ConnectionGraph::split_unique_types` 里包裹 `get_alias_index()` 的 `DEBUG_ONLY` 宏，确保产品构建中为新增 `NarrowMemProjNode` 分配独立别名索引（早于 `jdk-27.0.1.1-ga` 合入）[[29]](https://github.com/openjdk/jdk/pull/30775)。同时提醒所有迁移团队：JDK 25 开 COH 需核对回移补丁，并全量审计第三方库中用 `Unsafe` 硬编码 16 B 数组偏移的代码。

![三起公开事故的底层机制根因与源码级修复对照](assets/01-oop-klass-compact-headers/fig-09.svg)

### 5.4 【示意】订单聚合服务升级 JDK 27 与堆限额调整的千万对象容量复算

以下为按机制构造的示意场景，数字为算例（全部由 `calc/01.py` 精确复算）。

设想某内存态订单聚合服务单实例维护 1.2 亿条活跃订单索引（共 7.2 亿个堆对象），每条订单包含 6 个对象：`OrderEntry`（`long orderId`、`int amountCents`、`byte status`、4 个对象引用）、`HashMap$Node`（`int hash` + 3 引用）、装箱键 `Long`、`String`（12 B LATIN1，含本体与 `byte[12]`）及扩展载荷 `byte[20]`。原 JDK 21/25 `-Xmx31G` 基线（12 B 头 + 4 B 引用）活数据达 22.35 GiB（72.1%，逼近 75% 红线）。四套演进方案复算对比如下：

| 方案（1.2 亿活跃订单 / 7.2 亿对象） | `Order` | `Node` | `Long` | `String` | `byte[12]` | `byte[20]` | 单单合计（缓存行） | 活数据总计 | 剩余余量 | 75% 水位单量上限 |
|---|---|---|---|---|---|---|---|---|---|---|
| 基线：JDK 21/25 `-Xmx31G`（12 B+4 B） | 48 B | 32 B | 24 B | 24 B | 32 B | 40 B | 200 B（3.12 行） | 22.35 GiB（72.1%） | +8.65 GiB | 124,822,487 单 |
| 误操作：扩 `-Xmx34G`（丢 COOP, 12 B+8 B） | 64 B | 40 B | 24 B | 32 B | 32 B | 40 B | 232 B（3.62 行） | 25.93 GiB（76.3%） | +8.07 GiB | 118,019,036 单（-5.5%） |
| 推荐：升 JDK 27 保 `-Xmx31G`（8 B+4 B） | 40 B | 24 B | 16 B | 24 B | 24 B | 32 B | 160 B（2.50 行） | 17.88 GiB（57.7%） | +13.12 GiB | 156,028,108 单（+25.0%） |
| 对照：JDK 27 `-Xmx34G` + `Align=16` | 48 B | 32 B | 16 B | 32 B | 32 B | 32 B | 192 B（3.00 行） | 21.46 GiB（63.1%） | +12.54 GiB | — |

数据直接给出决策依据：盲目扩至 `-Xmx34G` 后 8 个引用全部翻倍，每单增 32 B（+16.0%），多烧 3.58 GiB 活对象，加 3 GiB 堆反倒亏掉 0.58 GiB 余量、75% 水位承载单量倒退 5.5%；原地升至 JDK 27 并守住 `-Xmx31G`，6 个对象中有 5 个各省 8 B，单单降至 160 B（-20.0%，仅 2.50 条缓存行），零新增硬件成本直接释放 4.47 GiB 堆余量、承载上限提升 25.0%；即便在 34 GiB 下强开 `ObjectAlignmentInBytes=16`，对齐反弹也使剩余余量（12.54 GiB）低于 JDK 27 31 GiB 默认 8 B 对齐（13.12 GiB）。

---

## 第 6 章 · Runbook：对象布局、压缩指针与 Compact Object Headers 线上排查清单

- [ ] **核验 Compact Object Headers 与 `ObjectMonitorTable` 生效状态**：执行 `java -XX:+PrintFlagsFinal -version 2>&1 | grep -E "UseCompactObjectHeaders|UseObjectMonitorTable|UseCompressedOops|ObjectAlignmentInBytes"`；JDK 27 下确认 `UseCompactObjectHeaders = true`、`UseObjectMonitorTable = true`、`ObjectAlignmentInBytes = 8` 且堆 ≤ 31 GiB 时 `UseCompressedOops = true`，清理残留的 `-XX:-UseCompactObjectHeaders` 与已废弃的 `-XX:+UseCompressedClassPointers`[[13]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/globals.hpp)[[30]](https://github.com/openjdk/jdk/pull/28366)。
- [ ] **核实 CompressedOops 精确编码模式**：启动加 `-Xlog:gc+heap+coops=debug` 或执行 `jcmd <pid> VM.info | grep -i -E "compressed|heap address"`；确认 4–31 GiB 输出 `Zero based`、≤ 4 GiB 输出 `32-bit`。若 30–32 GiB 附近缺失压缩指针或出现 `Max heap size too large for Compressed Oops`，立刻下调 `-Xmx` 至 `31g` 或 30,500m 以下[[9]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/oops/compressedOops.cpp)[[26]](https://www.elastic.co/blog/a-heap-of-trouble)。
- [ ] **在发布门禁拦截 32–47 GiB 堆配置**：在部署模板静态扫描 `-Xmx`，凡落入 `[32 GiB, 47 GiB]` 的变更直接拦截；压回 `<= 31 GiB`（叠加 JDK 27 COH）或水平拆实例，确需单机大堆则直跳 `>= 48 GiB`[[27]](https://support.atlassian.com/jira/kb/do-not-use-heap-sizes-between-32-gb-and-47-gb-in-jira-compressed-oops/)。
- [ ] **监控 22 位 `narrowKlass` 与 Class Space 水位**：执行 `jcmd <pid> VM.metaspace` 与 `jcmd <pid> VM.classes | wc -l`；若 Class Space 使用率超 75% 或活跃类总数超 100 万（上限 4,194,303），用 `jcmd <pid> GC.class_stats` 排查类加载器泄漏；确属超 400 万常驻类的特例再回退 `-XX:-UseCompactObjectHeaders`[[10]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/oops/compressedKlass.hpp)[[11]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/oops/compressedKlass.cpp)。
- [ ] **用 OpenJDK JOL 拆解热点业务类填充损耗**：执行 `java -jar jol-cli-full.jar internals com.example.OrderEntry` 并对照 `-XX:-UseCompactObjectHeaders` 输出[[22]](https://openjdk.org/projects/code-tools/jol/)；排查末尾 `object alignment gap > 4 B` 的高频对象，按需消除装箱或合并薄包装类。
- [ ] **基于 `.hprof` 离线预演 JDK 27 COH 收益**：抓取生产堆快照执行 `java -jar jol-cli-full.jar heapdump-estimates heap.hprof`[[22]](https://openjdk.org/projects/code-tools/jol/)；对比 12 B+4 B、8 B COH+4 B、12 B+8 B 与 `Align=16` 四套模型下的总字节数，用实测数据决策容量压降。
- [ ] **按平均对象大小评估升级收益优先级**：执行 `jcmd <pid> GC.class_histogram | head -n 25` 计算 `Total bytes / Total instances`；均值 ≤ 64 B 的服务升级 JDK 27 默认 COH 通常直接回收 12%–22% 活堆，若 `Long`/`Integer`/`HashMap$Node` 排名前列则同步去装箱。
- [ ] **全仓审计 `Unsafe` 偏移硬编码**：升级 JDK 27 前扫描 `sun.misc.Unsafe`、`ARRAY_BYTE_BASE_OFFSET`、`objectFieldOffset` 与魔数 `12`/`16`；确认全部通过 `Unsafe.arrayBaseOffset(Class)`、`VarHandle` 或 FFM 动态取值，防止 12 B 数组基址引发越界写坏堆内存[[6]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/oops/arrayOop.hpp)[[29]](https://github.com/openjdk/jdk/pull/30775)。
- [ ] **审计 `System.identityHashCode()` 唯一性误用**：检索业务与序列化依赖中的 `System.identityHashCode` 调用；确认仅用于快速初筛，命中后以引用判等 `==` 或 `IdentityHashMap` 精确复核（54,562 对象即达 50% 碰撞阈值）[[15]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/synchronizer.cpp)[[28]](https://github.com/apache/incubator-seata/issues/8331)。
- [ ] **清理遗留 `-XX:hashCode` 调优选项**：执行 `jcmd <pid> VM.flags` 确认无 `-XX:hashCode=0`（全局 RNG 争用）或 `-XX:hashCode=2`（恒返回 1 导致监视器表退化），保持默认 `-XX:hashCode=5`[[13]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/globals.hpp)[[15]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/synchronizer.cpp)。
- [ ] **核验 JDK 小版本与 C2 `arraycopy` 补丁基线**：执行 `java -version` 确认 JDK 27 运行在 b20 及以上（如 `27.0.1.1-ga`），或在 JDK 25 开 COH 时已合入 `JDK-8380060` 补丁；灰度期对高频 `Arrays.copyOfRange` 与编解码链路做摘要校验[[29]](https://github.com/openjdk/jdk/pull/30775)。
- [ ] **灰度对比升级后的 GC 频次、活集与 CPU 热点**：用 `jcmd <pid> JFR.start settings=profile duration=300s filename=coh.jfr` 对照升级前后 Young GC 频次（预期降 10%–20%）、老年代活集（预期降 10%–22%）与 `JavaMonitorInflate` 速率；若字节数组密集算子因 12 B 非对齐出现 >5% CPU 回退，用 `-XX:-UseCompactObjectHeaders` 做 A/B 对照定位。

---

## 延伸阅读

- **本书相邻篇**：
  - [JVM-02｜对象、类与字节码容器｜Class 文件格式、双亲委派类加载、Metaspace 与类卸载](./02-classfile-classloader-metaspace.md)：深入 Class Space 与 `Metachunk` 伙伴分配及 `InstanceKlass` 卸载条件。
  - [JVM-03｜对象、类与字节码容器｜String 压缩编码、StringTable 驻留与 HashMap/ConcurrentHashMap 内核](./03-string-compact-arrays-collections.md)：展开 `String` 紧凑编码与 `HashMap$Node` 在 8 B 紧凑头下的集合内存明细。
  - [JVM-10｜内存模型、锁与虚拟线程｜synchronized 演进：从偏向锁退役到 LockStack 轻量锁与 ObjectMonitor](./10-synchronized-lockstack-objectmonitor.md)：完整拆解 `LockStack`、异步通缩与 `ObjectMonitorTable` 实现。
  - [JVM-13｜内存布局、Safepoint 与垃圾回收｜TLAB 指针碰撞、TTSP 停顿根因与线程局部 Handshake](./13-tlab-allocation-safepoint-handshake.md)：接续对象分配路径，剖析 TLAB 慢路径与 Safepoint 停顿。
- **兄弟书跨语言对照**：
  - [Python 源码长卷](https://zyaochen.github.io/python-source-scroll/)：对照 CPython 3.15.3 的 16 B `PyObject` 固定头与无 GIL 下的对象头取舍。
  - [Go 源码长卷](https://zyaochen.github.io/go-source-scroll/)：对照 Go 1.26.1 无内联对象头、靠 `mspan` 尺寸分级外置元数据的内存路线。
  - [Rust 源码长卷](https://zyaochen.github.io/rust-source-scroll/)：对照 Rust 1.91.1 编译期单态化、零对象头与胖指针动态分派。
  - [SRE-Runtime](https://zyaochen.github.io/sre-runtime/) 与 [SRE-System](https://zyaochen.github.io/sre-system/)：从多语言运行时治理与 CPU 缓存行/虚拟内存层深化对照。

---

## 参考文献

[1] OpenJDK. `src/hotspot/share/oops/oop.hpp` (OpenJDK 27 `jdk-27.0.1.1-ga`, 2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/oops/oop.hpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/oops/oop.hpp)

[2] OpenJDK. `src/hotspot/share/oops/oop.inline.hpp` (OpenJDK 27 `jdk-27.0.1.1-ga`, 2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/oops/oop.inline.hpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/oops/oop.inline.hpp)

[3] OpenJDK. `src/hotspot/share/oops/markWord.hpp` (OpenJDK 27 `jdk-27.0.1.1-ga`, 2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/oops/markWord.hpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/oops/markWord.hpp)

[4] OpenJDK. `src/hotspot/share/oops/klass.hpp` (OpenJDK 27 `jdk-27.0.1.1-ga`, 2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/oops/klass.hpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/oops/klass.hpp)

[5] OpenJDK. `src/hotspot/share/oops/klass.cpp` (OpenJDK 27 `jdk-27.0.1.1-ga`, 2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/oops/klass.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/oops/klass.cpp)

[6] OpenJDK. `src/hotspot/share/oops/arrayOop.hpp` (OpenJDK 27 `jdk-27.0.1.1-ga`, 2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/oops/arrayOop.hpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/oops/arrayOop.hpp)

[7] OpenJDK. `src/hotspot/share/oops/objLayout.cpp` (OpenJDK 27 `jdk-27.0.1.1-ga`, 2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/oops/objLayout.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/oops/objLayout.cpp)

[8] OpenJDK. `src/hotspot/share/oops/compressedOops.hpp` (OpenJDK 27 `jdk-27.0.1.1-ga`, 2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/oops/compressedOops.hpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/oops/compressedOops.hpp)

[9] OpenJDK. `src/hotspot/share/oops/compressedOops.cpp` (OpenJDK 27 `jdk-27.0.1.1-ga`, 2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/oops/compressedOops.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/oops/compressedOops.cpp)

[10] OpenJDK. `src/hotspot/share/oops/compressedKlass.hpp` (OpenJDK 27 `jdk-27.0.1.1-ga`, 2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/oops/compressedKlass.hpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/oops/compressedKlass.hpp)

[11] OpenJDK. `src/hotspot/share/oops/compressedKlass.cpp` (OpenJDK 27 `jdk-27.0.1.1-ga`, 2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/oops/compressedKlass.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/oops/compressedKlass.cpp)

[12] OpenJDK. `src/hotspot/share/classfile/fieldLayoutBuilder.cpp` (OpenJDK 27 `jdk-27.0.1.1-ga`, 2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/classfile/fieldLayoutBuilder.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/classfile/fieldLayoutBuilder.cpp)

[13] OpenJDK. `src/hotspot/share/runtime/globals.hpp` (OpenJDK 27 `jdk-27.0.1.1-ga`, 2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/globals.hpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/globals.hpp)

[14] OpenJDK. `src/hotspot/share/runtime/arguments.cpp` (OpenJDK 27 `jdk-27.0.1.1-ga`, 2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/arguments.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/arguments.cpp)

[15] OpenJDK. `src/hotspot/share/runtime/synchronizer.cpp` (OpenJDK 27 `jdk-27.0.1.1-ga`, 2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/synchronizer.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/synchronizer.cpp)

[16] OpenJDK. `src/hotspot/share/gc/shared/memAllocator.cpp` (OpenJDK 27 `jdk-27.0.1.1-ga`, 2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/shared/memAllocator.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/shared/memAllocator.cpp)

[17] Roman Kennke / OpenJDK. JEP 450: Compact Object Headers (Experimental) (2025) [https://openjdk.org/jeps/450](https://openjdk.org/jeps/450)

[18] Roman Kennke / OpenJDK. JEP 519: Compact Object Headers (2025) [https://openjdk.org/jeps/519](https://openjdk.org/jeps/519)

[19] Roman Kennke / OpenJDK. JEP 534: Compact Object Headers by Default (2026) [https://openjdk.org/jeps/534](https://openjdk.org/jeps/534)

[20] Patricio Chilano Mateo / OpenJDK. JEP 374: Deprecate and Disable Biased Locking (2020) [https://openjdk.org/jeps/374](https://openjdk.org/jeps/374)

[21] OpenJDK. Project Lilliput (2026) [https://openjdk.org/projects/lilliput/](https://openjdk.org/projects/lilliput/)

[22] OpenJDK. Code Tools: JOL (Java Object Layout) (2026) [https://openjdk.org/projects/code-tools/jol/](https://openjdk.org/projects/code-tools/jol/)

[23] Aleksey Shipilëv. JVM Anatomy Quark #23: Compressed References (2018) [https://shipilev.net/jvm/anatomy-quarks/23-compressed-references/](https://shipilev.net/jvm/anatomy-quarks/23-compressed-references/)

[24] Aleksey Shipilëv. JVM Anatomy Quark #24: Object Alignment (2018) [https://shipilev.net/jvm/anatomy-quarks/24-object-alignment/](https://shipilev.net/jvm/anatomy-quarks/24-object-alignment/)

[25] Aleksey Shipilëv. JVM Anatomy Quark #26: Identity Hash Code (2018) [https://shipilev.net/jvm/anatomy-quarks/26-identity-hash-code/](https://shipilev.net/jvm/anatomy-quarks/26-identity-hash-code/)

[26] Jason Tedor / Elastic. A Heap of Trouble: Managing Elasticsearch's Managed Heap (2020) [https://www.elastic.co/blog/a-heap-of-trouble](https://www.elastic.co/blog/a-heap-of-trouble)

[27] Atlassian Support. Do not use heap sizes between 32 GB and 47 GB in Jira - Compressed OOPS (2025) [https://support.atlassian.com/jira/kb/do-not-use-heap-sizes-between-32-gb-and-47-gb-in-jira-compressed-oops/](https://support.atlassian.com/jira/kb/do-not-use-heap-sizes-between-32-gb-and-47-gb-in-jira-compressed-oops/)

[28] Apache Seata. Issue #8331: FASTJSON2 class identity hash collision can corrupt JSONB reference paths (2026) [https://github.com/apache/incubator-seata/issues/8331](https://github.com/apache/incubator-seata/issues/8331)

[29] OpenJDK. PR #30775 (JDK-8380060): C2: Wrong execution with COH and arraycopy (2026) [https://github.com/openjdk/jdk/pull/30775](https://github.com/openjdk/jdk/pull/30775)

[30] OpenJDK. PR #28366 (JDK-8363996): Obsolete UseCompressedClassPointers (2026) [https://github.com/openjdk/jdk/pull/28366](https://github.com/openjdk/jdk/pull/28366)

---

上一篇：[JVM-00｜索引｜Java 源码长卷：地图、篇目与阅读路径](./README.md) · [目录](./README.md) · 下一篇：[JVM-02｜对象、类与字节码容器｜Class 文件格式、双亲委派类加载、Metaspace 与类卸载](./02-classfile-classloader-metaspace.md)
