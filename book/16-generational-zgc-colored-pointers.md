# JVM-16｜内存布局、Safepoint 与垃圾回收｜分代 ZGC：染色指针、读/写屏障自愈与亚毫秒停顿边界

> **一句话**：OpenJDK 27（`jdk-27.0.1.1-ga`）经 JEP 439、JEP 474 与 JEP 490 已移除非分代模式，使分代 ZGC 成为唯一 ZGC 实现；它将 12 位活跃颜色与 4 位保留位置于 64 位 `zpointer` 低 16 位，凭单视图 `mmap` 告别 Linux 三倍 RSS 虚报，并用 x86-64 两指令读屏障（`shrq` + `ja`）与 32 槽写屏障缓冲将 STW 停顿维持在亚毫秒，同时以禁用压缩指针、3.125% 老年代双位图记忆集、仅 Major 处理非强引用与 Allocation Stall 分配停顿划定工程边界。
>
> 🎯 **这篇文档解决什么问题**：精读 OpenJDK 27（`jdk-27.0.1.1-ga`）`src/hotspot/share/gc/z/` 与平台汇编源码，拆解五个线上核心问题：低 16 位染色指针如何借 x86-64 重叠对齐零位在单条右移指令内完成好坏校验与解包；读屏障单调 CAS 自愈、双重重映射坏指针判代与 32 槽 `ZStoreBarrierBuffer` 怎样驱动无卡表双位图 `ZRememberedSet`；Small（2 MiB）、多档 Medium（4–32 MiB）与 Large ZPage 在 `ZMappedCache` 和 NUMA 分区下的映射与原地转移回退；禁用 `UseCompressedOops`、3.125% 双位图与 `vm.max_map_count` 阈值对容器内存的真实开销；以及 `ZDirector` 启发式规则在突发分配下为何仍触发 Allocation Stall，非强引用仅在老年代清理为何会引爆堆外 RSS。
>
> 使用方式：全文按结构、时序、成本、演进四维展开，所有结构体字段、汇编序列、默认 JVM Flag 与算例均核对 OpenJDK 27（`jdk-27.0.1.1-ga`）源码并配纯标准库复算脚本；文中公开资料核对于 2026 年 12 月。

## 导读 · 先给结论

- **结论 1（OpenJDK 27 仅保留分代 ZGC，低 16 位着色与单视图映射消除三倍 RSS 虚报）**：JEP 439（JDK 21）引入分代 ZGC[[23]](https://openjdk.org/jeps/439)，JEP 474（JDK 23）设为默认[[24]](https://openjdk.org/jeps/474)，JEP 490（JDK 24）删除非分代模式与 `-XX:ZGenerational` 选项[[25]](https://openjdk.org/jeps/490)。`zAddress.hpp` 将 `RRRRMMmmFFrr0000` 置于 64 位 `zpointer` 最低 16 位，x86-64 支持 42–44 位偏移（4–16 TiB）；Linux 物理后备文件在 `zPhysicalMemoryBacking_linux.cpp` 中仅执行单视图 `mmap`，彻底消除单代 ZGC 三视图映射导致的 Linux `top`/`ps` RSS 三倍虚报。
- **结论 2（x86-64 强读屏障压至 2 条指令，32 槽写屏障缓冲驱动无卡表双位图记忆集）**：借对象 8 B 对齐的低 3 位零，x86-64 C1/C2 强读屏障仅发射代码补丁右移 `shrq reg, imm8`（移位量 13/14/15/16）加 `ja slow_stub`，一步完成 `LoadGood` 判别、隐式 `null` 放行与地址解包。跨代追踪摒弃 512 B 卡表，改为每线程 32 槽 512 B `ZStoreBarrierBuffer` 批量刷入老年代 `ZPage` 双位图 `ZRememberedSet::_bitmap[2]`，以每 8 B 引用 1 bit 精度消除卡表伪共享。
- **结论 3（亚毫秒 STW 停顿以三项显性资源成本为代价）**：`ZArguments::initialize()` 强制 `UseCompressedOops=false`，在 OpenJDK 27 默认 8 B 紧凑对象头下，`HashMap$Node` 由 G1 的 24 B 膨至 40 B（+66.67%），`Object[1000]` 由 4,016 B 膨至 8,016 B（+99.60%），典型混合活集上升 9.57%（超 32 GiB 后与 G1 拉平）；老年代 `ZRememberedSet` 双位图占老年代 3.125% 原生内存（64 GiB 全老年代 2,048 MiB，为 G1 双卡表的 8 倍）；Linux `warn_max_map_count` 在 36 GiB 堆即超默认 65,530 上限（64 GiB 需 117,964、128 GiB 需 235,929）。
- **结论 4（Allocation Stall 决定生产尾延迟，非强引用仅在 Major 清理易致堆外积压）**：ZGC 将 GC 停顿与分配停顿分开统计——三次 STW 均在亚毫秒内，但当突发分配超过 `ZDirector` 预测上限（默认 `ZAllocationSpikeTolerance=2.0` 加 `3.290527` 倍标准差），业务线程即在 `ZPageAllocator::alloc_page_stall()` 阻塞（Trino 479 生产集群录得 11.699 s Major Allocation Stall）。同时 `ZGenerationOld` 阶段 4 独占非强引用处理，Minor GC 跳过 `PhantomReference`，在 Valkey GLIDE `#7891` 中导致 4 GB 堆 20 s 积压约 798k 缓冲、RSS 达 37 GB。
- **结论 5（JDK 25–27 页分配重构缓解虚拟碎片与跨 NUMA 访存）**：JDK-8350441 以侵入式红黑树 `ZMappedCache` 取代旧 `ZPageCache` 并按 NUMA 分区[[26]](https://github.com/openjdk/jdk/pull/24547)，JDK-8357449 开启 `ZUseMediumPageSizeRange=true` 让 ≥1 GiB 堆的中页在 `[4 MiB, 32 MiB]` 间弹性匹配[[27]](https://github.com/openjdk/jdk/pull/25381)，配合默认 `UseNUMA=true` 显著降低虚拟地址碎片与映射次数。

全文沿结构、时序、成本、演进四维拆解 OpenJDK 27 分代 ZGC 的全部核心路径，并以三起近期真实公开事故、一套 64 GiB 突发分配示意算例与 12 条生产验收清单收尾。

![分代ZGC演进：从单代多视图到低十六位唯一模式](assets/16-generational-zgc-colored-pointers/fig-01.svg)

| 章节 | 回答的线上问题 | 核心机制 | 首选工具 |
|---|---|---|---|
| 第 1 章 | 染色指针 64 位怎样切分，三档 ZPage、双位图记忆集与单视图映射如何组织 | `zpointer` 低 16 位、`ZPage` 16 龄、`ZRememberedSet`、`ZMappedCache` | `-Xlog:gc+init` / `jcmd VM.flags` |
| 第 2 章 | 读/写屏障在 x86-64 执行哪些指令，单调自愈与双代并发周期怎样衔接 | `shrq+ja` 补丁、CAS 单调升级、`ZStoreBarrierBuffer`、Minor/Major 阶段 | `-Xlog:gc+phases=debug` / `PrintAssembly` |
| 第 3 章 | 禁用压缩指针与双位图多花多少内存，ZDirector 如何在堆余量与停顿间博弈 | 对象膨胀核算、3.125% 位图、`warn_max_map_count`、`ZDirector` 规则 | `jcmd VM.native_memory` / JFR |
| 第 4 章 | 单代 ZGC 为何被彻底移除，JDK 21 至 JDK 27 发生了哪些底层跃迁 | JEP 333/376/439/474/490、无多视图映射、多档 Medium 页 | `-Xlog:gc+heap=info` / `smaps` |
| 第 5 章 | Trino 分配停顿、Valkey GLIDE 堆外积压与 C2 晋升竞态如何触发与定界 | Allocation Stall、`PhantomReference` 延迟、转移晋升逆优化竞态 | `jdk.ZAllocationStall` / `jcmd GC.run` |
| 第 6 章 | 上线分代 ZGC 前后需核验哪些内核参数、堆余量、JFR 事件与回退指标 | 12 项可观测检查项、量化阈值与分级处置动作 | `-Xlog:gc*` / `jcmd` / `/proc/sys/vm` |

---

## 第 1 章 · 结构：低十六位染色指针、三档 ZPage、双位图记忆集与单视图映射

传统分代整理收集器将存活标记、转发指针与跨代记录分散在堆外位图、对象头与 512 B 卡表中，搬迁对象期间只得暂停应用线程以避免读写错位。分代 ZGC 将垃圾回收状态机直接编码进 64 位引用本身，再辅以 2 MiB Granule 组织的页表、转移表与双位图记忆集，使指针合法性校验与并发搬迁得以无全局停顿协作。

### 1.1 64 位 `zpointer` 低 16 位布局、重叠对齐零位与地址空间上限

早期单代 ZGC（JDK 11–20）把 4 位颜色放在高位第 42–45 位，依赖 Linux 三视图多重 `mmap` 省去解引用掩码指令。分代 ZGC 需同时表达年轻代标记、老年代标记、终结标记、跨代记忆集与双代重映射五维状态，4 位高位已无法承载。OpenJDK 27 在 `src/hotspot/share/gc/z/zAddress.hpp` 中用三种 C++ 强类型枚举隔离引用语义：`zpointer`（带色堆引用）、`zaddress`（去色后可安全解引用的裸地址）与 `zaddress_unsafe`（去色后可能指向已解提交页的非安全地址）[[1]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/z/zAddress.hpp)。

堆内每个 64 位 `zpointer` 将最低 16 位划为元数据区，排布为 `RRRRMMmmFFrr0000`（12 位活跃颜色加 4 位保留零）：

| 位区间 | 符号 | 位宽 | 常量定义（`zAddress.hpp`） | 归属屏障与语义 |
|---|---|---|---|---|
| bits 0..3 | `0000` | 4 bit | `ZPointerReserved0..3` | 保留位，常规运行恒为 0 |
| bits 4..5 | `rr` | 2 bit | `ZPointerRemembered0 / 1` | 写屏障使用；单 `r` 表示已记入记忆集，双 `r=11` 故意诱发慢路径 |
| bits 6..7 | `FF` | 2 bit | `ZPointerFinalizable0 / 1` | 标记屏障使用；区分终结可达与强可达老年代对象 |
| bits 8..9 | `mm` | 2 bit | `ZPointerMarkedYoung0 / 1` | 标记屏障使用；年轻代双周期交替置位 |
| bits 10..11 | `MM` | 2 bit | `ZPointerMarkedOld0 / 1` | 标记屏障使用；老年代双周期交替置位 |
| bits 12..15 | `RRRR` | 4 bit | `ZPointerRemapped00 / 01 / 10 / 11` | 读屏障使用；独热编码联合表达年轻代与老年代重映射交集 |

三级元数据掩码逐层包含：`ZPointerLoadMetadataMask` 覆盖 `RRRR`（bits 12..15）；`ZPointerMarkMetadataMask` 覆盖 `RRRRMMmmFF`（bits 6..15）；`ZPointerStoreMetadataMask` 覆盖全部 12 位活跃色 `RRRRMMmmFFrr`（bits 4..15）。重映射位采用 4 选 1 独热编码而非独立两对 2 bit，原因在于读屏障快速路径要求合法状态仅有一个位为 1。`zAddress.cpp` 用交集法则选定当前位：`ZPointerRemappedOldMask` 在 `0011` 与 `1100` 间交替，`ZPointerRemappedYoungMask` 在 `0101` 与 `1010` 间交替，按位与 `ZPointerRemappedOldMask & ZPointerRemappedYoungMask` 唯一落入 `0001`（`Remapped00`）、`0010`（`Remapped01`）、`0100`（`Remapped10`）或 `1000`（`Remapped11`）[[2]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/z/zAddress.cpp)。

x86-64 在此之上施加了重叠对齐零位优化。HotSpot 对象按 8 B 对齐，任意有效裸地址 `zaddress` 最低 3 位恒为 `000`。`ZAddress::color(addr, color)` 执行 `(untype(addr) << shift) | color` 时，`ZPointerLoadShiftTable` 依当前 `RRRR` 槽位选取移位量：`Remapped00` 左移 13 位、`Remapped01` 左移 14 位、`Remapped10` 左移 15 位、`Remapped11` 左移 16 位[[3]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/z/zAddress.inline.hpp)。以 `Remapped00`（shift = 13）为例，`zaddress` 低 3 个零位移至 bits 13..15，与 `RRRR` 高端 3 零重合，地址高位紧接在 bit 16，bit 12 恰是 `LoadGood` 标志；`Remapped11`（shift = 16）下 bit 15 为 1，低 3 零落在 bits 16..18 无重叠，地址高位从 bit 19 起排布。

地址空间上限依架构确定：x86-64 的 `ZPlatformAddressOffsetBits()` 将堆偏移钳制在 42–44 位（4 TiB 至 16 TiB）[[4]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/cpu/x86/gc/z/zAddress_x86.cpp)，加第 44 位 `ZAddressHeapBase` 构成 45 位裸地址，即便左移最大 16 位也仅占 bits 0..60（共 61 位，顶部 3 位仍为 0）。AArch64 在 `zAddress_aarch64.cpp` 中通过 `msync` 与 `mmap(PROT_NONE)` 探测 Linux 最高有效虚拟位（上限 46 位、下限 36 位），并以补码形式存 `RRRR`（3 好 1 坏）且不做零位重叠，以匹配 ARM64 位测试指令[[5]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/cpu/aarch64/gc/z/zAddress_aarch64.cpp)。

```text
64 位 zpointer 布局（OpenJDK 27 x86-64，16 TiB 最大偏移 = 44 bit + 1 bit HeapBase）：

  裸地址 zaddress（45 bit，8 B 对齐故低 3 位恒 000）：
  [ b44: HeapBase=1 | b43..b3: 对象偏移高位 (41 bit) | b2..b0: 000 ]

  着色后 zpointer（Remapped00，shift=13，低 3 位对齐零与 RRRR 高 3 零重叠）：
  63..58  57..16               15..13      12    11..10  9..8   7..6   5..4   3..0
  [000000|B+a43..a3 (42 bit)  |000(重叠零)| 1  |  MM   |  mm  |  FF  |  rr  | 0000]
                                           ^
                                    shrq reg, 13 后移入 CF=1，高位移回原裸地址

  着色后 zpointer（Remapped11，shift=16，无重叠，最高占用 bit 60）：
  63..61  60..19               18..16      15    14..12  11..4        3..0
  [000   |B+a43..a3 (42 bit)  |000(对齐零)| 1  |  000  | MMmmFFrr   | 0000]
                                           ^
                                    shrq reg, 16 后移入 CF=1，高位移回原裸地址
```

![六十四位染色指针低十六位元数据与x86重叠零位](assets/16-generational-zgc-colored-pointers/fig-02.svg)

### 1.2 全局掩码翻转与 `ZBarrierSetNMethod` 代码补丁

GC 阶段切换时，分代 ZGC 不遍历全堆改写指针，而是翻转全局好/坏掩码让旧色指针瞬间失效。`ZGlobalsPointers` 提供四个翻转入口：`flip_young_mark_start()` 异或翻转 `ZPointerMarkedYoung` 与 `ZPointerRemembered`；`flip_young_relocate_start()` 翻转 `ZPointerRemappedYoungMask`；`flip_old_mark_start()` 翻转 `ZPointerMarkedOld` 与 `ZPointerFinalizable`；`flip_old_relocate_start()` 翻转 `ZPointerRemappedOldMask`。每次翻转重算 `LoadGood`/`MarkGood`/`StoreGood` 及其按位异或坏掩码。

为避免编译代码在快速路径反复读线程局部内存，x86-64 C1/C2 将移位量与掩码立即数直接编入机器码；颜色翻转后，`ZBarrierSetNMethod` 借助 `ZPointerStoreGoodMaskLowOrderBitsAddr` 低 32 位充当 GC 纪元号，由 nmethod 入口屏障拦截首次进入该方法的线程，加每 nmethod 细粒度锁调用 `ZNMethod::nmethod_patch_barriers()` 原地修补移位立即数与掩码并刷新指令缓存，稳态下仅需一次 32 位整型比较即可放行。

### 1.3 三档 `ZPage`、16 龄分代与 `ZMappedCache` 单视图映射

分代 ZGC 以 2 MiB 的 `ZGranuleSize`（`ZGranuleSizeShift = 21`）为基本地址颗粒，组装出 Small、Medium、Large 三档 `ZPage`（`src/hotspot/share/gc/z/zPage.hpp`）[[11]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/z/zPage.hpp)，并在 `ZHeuristics::set_medium_page_size()` 中按 `-Xmx` 定标[[13]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/z/zHeuristics.cpp)：

- **Small Page**：固定 2 MiB，容纳不大于 256 KiB（`ZPageSizeSmall / 8`，页尾最大浪费 12.5%）的对象，按 8 B 对齐；单页最多容纳 $`2\text{ MiB} / 8\text{ B} = 262,144 = 2^{18}`$ 个对象，恰与 64 位 `ZForwardingEntry` 的 18 位 `from_index`（另配 45 位 `to_offset` 与 1 位 `populated`）一一对应。
- **Medium Page**：按 `round_down_power_of_2(clamp(MaxHeapSize * 0.03125, 2 MiB, 32 MiB))` 算得上限 `ZPageSizeMediumMax`；`-Xmx < 128 MiB` 时停用，128/256/512 MiB 时上限为 4/8/16 MiB，≥1 GiB 时封顶 32 MiB，容纳对象上限 `ZObjectSizeLimitMedium = ZPageSizeMediumMax / 8`（最高 4 MiB），对象对齐步长 `1 << (log2(ZPageSizeMediumMax) - 13)`（32 MiB 页下为 4,096 B 以压低 `ZLiveMap` 体积）。OpenJDK 27 默认开启 `ZUseMediumPageSizeRange=true`（JDK-8357449），允许 ≥1 GiB 堆的中页在 `[4 MiB, 32 MiB]` 间按缓存连续块弹性分配，减少切碎虚拟地址与额外 `mmap` 调用。
- **Large Page**：专供超过 `ZObjectSizeLimitMedium` 的单个大对象，尺寸向上对齐至 2 MiB 整数倍；一页仅放一对象，且被 `ZRelocationSetSelectorGroup::is_selectable()` 硬性排除在转移集外，不参与搬迁压缩，仅不可达时整页回收。

分代属性记在每个 `ZPage` 的 `_generation_id` 与 `_age` 字段，不划死地址区间。`ZPageAge` 定义 16 档离散年龄（`eden`、`survivor1`..`survivor14`、`old`），对象可通过并发拷贝进入更老目标页（转移晋升），也可在整页存活率高时直接原地翻转页标签为 `old`（翻转晋升）实现零拷贝晋升。

在虚拟地址与物理后备层，JDK-8350441 引入按 NUMA 节点独立分区的侵入式红黑树 `ZMappedCache` 取代旧 `ZPageCache`：相邻释放区间自动合并，分配优先命中本地 NUMA 缓存树，失败时轮询跨分区或启多分区拼装[[12]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/z/zPageAllocator.cpp)。Linux 底层 `ZPhysicalMemoryBacking` 以 `memfd_create`（或 `tmpfs`/`hugetlbfs`）建匿名后备文件，每个页面仅执行一次单视图 `mmap(MAP_FIXED|MAP_SHARED)`；虚拟地址保留按 `ZVirtualToPhysicalRatio = 16` 预留（多 NUMA 再乘 2），解提交（`ZUncommit=true`，默认 `ZUncommitDelay = 300 s`）通过 `fallocate(FALLOC_FL_PUNCH_HOLE | FALLOC_FL_KEEP_SIZE)` 打洞还给操作系统，并以 `PROT_NONE | MAP_NORESERVE` 守住虚拟地址保留区[[18]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/z/z_globals.hpp)[[20]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/os/linux/gc/z/zPhysicalMemoryBacking_linux.cpp)。

![分代ZGC三档ZPage与NUMA单分区内存映射拓扑](assets/16-generational-zgc-colored-pointers/fig-03.svg)

### 1.4 无卡表全并发记忆集 `ZRememberedSet` 与双位图翻转

传统分代收集器用 512 B 卡表追踪跨代引用，既迫使年轻代回收扫描整卡无用对象，又因 64 张卡挤在一条 64 B 缓存行引发高并发伪共享。分代 ZGC 取消卡表，在每个老年代 `ZPage` 内嵌双位图 `ZRememberedSet`（`src/hotspot/share/gc/z/zRememberedSet.hpp`）[[9]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/z/zRememberedSet.hpp)：

```cpp
// src/hotspot/share/gc/z/zRememberedSet.hpp:89-96 (OpenJDK 27)
class ZRememberedSet {
public:
  static int _current;        // 全局翻转索引：0 或 1
  ZMovableBitMap _bitmap[2];  // current 供写屏障并发置位，previous 供年轻代 GC 并发扫描
};
```

每 8 B 引用槽位对应 1 bit（`offset / oopSize`）。在年轻代 `Pause Mark Start` 停顿内，GC 仅翻转静态索引 `_current ^= 1`，立即把上轮积累的跨代位图切为只读 `previous` 供年轻代并发扫描，业务线程新写入无缝落入空白 `current`，读写两面全程无锁隔离[[10]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/z/zRemembered.cpp)。更重要的是，指针自身的 `rr` 颜色位充当硬件级写去重过滤器：只要老年代字段已染成当前代单 `r`（`StoreGood`），后续反复覆写该字段全部走快速路径跳过位图置位，消解热点字段的缓存行争抢。

---

## 第 2 章 · 时序：两指令读屏障自愈、双缓冲写屏障与双代并发周期

明确静态结构后，沿执行时间轴跟踪三条运行时序：业务线程加载堆引用时的两指令校验与 CAS 自愈、写入堆引用时的三级写屏障与 32 槽批刷，以及 `ZDriverMinor` 与 `ZDriverMajor` 交织推进的双代并发周期。

### 2.1 x86-64 两指令读屏障、CAS 单调自愈与双重坏指针判代

JIT 编译代码执行 `Object x = obj.field` 加载堆强引用时，C1/C2 在 x86-64 上发射的内联强读屏障仅两条指令[[6]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/cpu/x86/gc/z/zBarrierSetAssembler_x86.cpp)：

```text
// OpenJDK 27 x86-64 C1/C2 强引用读屏障快速路径（zBarrierSetAssembler_x86.cpp / z_x86_64.ad）
movq  rax, [rsi + offset]        ; 从堆字段加载 64 位带色 zpointer
shrq  rax, <patched_shift>       ; 立即数 13/14/15/16（经 nmethod 入口屏障补丁写入）
                                 ;   -> 期望 LoadGood 位移入 CF；高位移回 8 B 对齐裸地址
ja    slow_path_stub             ; Jump if Above (CF == 0 && ZF == 0)
                                 ;   好指针：CF=1 -> 不跳转，rax 已去色可用
                                 ;   空指针（raw 0 或带色 null）：ZF=1 -> 不跳转，rax=0
                                 ;   非空坏指针：CF=0 且 ZF=0 -> 跳慢路径重读并自愈
```

`shrq` 加 `ja` 将「读掩码、位测试、判空、去色」四步合为两条单周期指令。仅当命中非空坏指针进入慢路径桩时，桩代码才从 `ref_addr` 重新加载原 `zpointer`（因 `shrq` 已丢弃低位颜色）并进入 C++ `ZBarrier::barrier()`（`src/hotspot/share/gc/z/zBarrier.inline.hpp`）[[7]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/z/zBarrier.inline.hpp)：

1. **判定目标所属转移代（`remap_generation()`）**：若 `is_old_load_good` 为真（仅年轻代重映射位失效）直接查年轻代转发表；若 `is_young_load_good` 为真查老年代转发表。若指针跨过两代转移均未访问而沦为「双重重映射坏指针」，源码凭 `rr` 位精准断代：双 `r=11` 由不变量反推必属老年代指向老年代（仅非写屏障自愈或老年代记忆集遗忘才会置 `11`），直查老年代转发表；单 `r` 必源自年轻代，而同一虚拟页在快照期内至多落入一个转移集，查 `ZGeneration::young()->forwarding(addr)` 非空即属年轻代，否则属老年代。
2. **查转发表并协助搬迁（`relocate_or_remap_object()`）**：目标对象若不在转移集则原址有效；若已在 `ZForwarding` 开放定址哈希表中登记则直接取新址；若尚未搬迁，当前业务线程就地分配目标页空间、拷贝对象并以 CAS 抢写 `ZForwardingEntry`，CAS 失败则撤销本地临时分配并采纳胜出者新址[[14]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/z/zRelocate.cpp)。
3. **CAS 单调自愈（`self_heal()`）**：读屏障把新址染为 `LoadGood` 并故意置双 `r=11`（保证后续写该字段必触写屏障），以 `AtomicAccess::cmpxchg` 原地写回堆字段。若并发 CAS 失败且新读回的 `prev_ptr` 仍未达标则循环重试，`assert_transition_monotonicity()` 强制颜色仅能沿 `LoadGood -> MarkGood -> StoreGood` 单调升级，绝不把更强颜色倒退覆盖。自愈一次后，之后所有线程再读该字段均直通 2 指令快速路径。

![读屏障自愈与写屏障双缓冲的单调颜色升级状态机](assets/16-generational-zgc-colored-pointers/fig-04.svg)

### 2.2 三级写屏障、`ZStoreBarrierBuffer` 批刷与新值着色

分代 ZGC 写屏障兼顾两项任务：将老年代字段写入登记进 `ZRememberedSet`，以及在并发标记期间保护被覆写旧值不漏标（SATB）。`ZBarrierSetAssembler::store_barrier_fast()` 与 `store_barrier_medium()` 将引用写拆成三级：

- **Fast Path**：对目标字段旧值执行经补丁的 `testl [ref_addr], <StoreBadMask>`（原子 CAS 路径用 `cmpw` 严格判 `StoreGood` 拦截年轻代原始零值）。旧值已为 `StoreGood` 时直接跳过中/慢路径，仅将新裸地址左移 `<LoadShift>` 并按位或 `<StoreGoodMask>` 写入内存。
- **Medium Path**：旧值非 `StoreGood` 时留在汇编内，检查每线程 `ZStoreBarrierBuffer`（`ZBufferStoreBarriers=true`，默认开启）的 `_current` 偏移是否非零[[8]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/z/zStoreBarrierBuffer.hpp)。该缓冲含 32 个 16 B 槽位（每槽存 `_p` 与 `_prev`，共 512 B），向下递减指针以 6 条指令记入 `(_p, _prev)` 即立刻返回继续着色写入，无锁且不保存调用栈。
- **Slow Path**：仅当 32 槽缓冲写满、发生原生根写或 GC 阶段切换触发栈水印冲刷时，才调用 C++ `ZStoreBarrierBuffer::flush()` 批量消费 32 条记录：对落在老年代的 `_p` 原子置位 `ZRememberedSet::current()`，并对并发标记期未标旧值 `_prev` 执行 SATB 标活。此外，C2 可对刚分配的年轻代对象省略初始化写屏障以提吞吐，但当新对象并发提前晋升时须严格同步逆优化。

### 2.3 双驱动线程与并发周期：3 次亚毫秒 STW 的精确边界

OpenJDK 27 用常驻线程 `ZDriverMinor` 与 `ZDriverMajor`（`src/hotspot/share/gc/z/zDriver.cpp`）分别驱动年轻代与老年代收集，借全局锁 `ZDriverLocker` 串行化安全点状态切换，却允许年轻代 Minor GC 穿插在漫长的老年代并发标记与转移期间运行，不因等老年代而拖慢年轻代回收[[15]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/z/zDriver.cpp)。

一次 Minor GC（`ZGenerationYoung::collect()`，`zGeneration.cpp`）共 8 个阶段，其中仅 3 次极短 STW[[16]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/z/zGeneration.cpp)：

1. **Phase 1: Pause Mark Start（STW 1）**：翻转年轻代标记与记忆集颜色、退休活跃 TLAB 与正在分配中的年轻代页、翻转 `ZRememberedSet::_current` 并武装栈水印。自 JEP 376（JDK 16）将线程栈扫描移出安全点后，该停顿与线程数及栈深解耦[[22]](https://openjdk.org/jeps/376)。
2. **Phase 2: Concurrent Mark（并发）**：借助栈水印逐帧并发扫描线程根，同时调用 `ZRemembered::scan_and_follow()` 并发遍历老年代 `previous` 记忆集位图，顺着对象图标记全部年轻代活对象。
3. **Phase 3: Pause Mark End（STW 2）**：短停顿同步核查全部线程标记栈与写缓冲是否排空；超时 `ZMarkCompleteTimeout = 200 us` 仍有残余则立刻退出 STW 切回 `Phase 3.5: Concurrent Mark Continue` 继续并发标记。
4. **Phase 4–6: Concurrent Mark Free / Reset / Select Relocation Set（并发）**：即时回收空年轻代页；经半桶排序按存活字节升序选出转移集，并运行动态晋升阈值算法（结合年龄存活衰减比 `young_life_decay_factor`、年轻代驻留对数因子 `young_log_residency` 与新分配/垃圾比）决定晋升年龄。
5. **Phase 7: Pause Relocate Start（STW 3）**：翻转年轻代重映射位与 nmethod 入口纪元，启用新转移集。
6. **Phase 8: Concurrent Relocate（并发）**：GC 线程与业务线程读屏障协作搬空转移集并回收旧页至 `ZMappedCache`。若剩余堆不足导致目标页分配失败，`ZRelocateSmallAllocator` 自动回退至原地转移（in-place relocation），在原页向低地址紧凑压缩并同步清理记忆集，以并发度折损换取不抛 OOM。

老年代 Major GC（`ZDriverMajor::gc()`）先驱动一次年轻代收集（`major_partial_roots`，若因 Allocation Stall 或 `System.gc()` 触发则先 `major_full_preclean` 再 `major_full_roots`），在同一次 `VM_ZMarkStartYoungAndOld` 停顿内同时启动双代标记并顺带收集年轻代指向老年代的根集。随后 `ZGenerationOld::collect()` 走完 10 阶段（含 2 次 STW：`Pause Mark End` 与 `Pause Relocate Start`），其中 Phase 4（`Concurrent Process Non-Strong References`）独占全堆 Soft/Weak/Final/Phantom 引用处理与并发类卸载。Minor GC 不处理任何非强引用，且 `ZDriverMajor` 仅在 `_z_allocation_stall`、`_wb_full_gc` 或 `_metadata_GC_clear_soft_refs` 等紧迫原因下才强制清空全部软引用。

![分代ZGC并发周期时序：三次极短停顿与双代协作](assets/16-generational-zgc-colored-pointers/fig-05.svg)

---

## 第 3 章 · 成本：无压缩指针膨胀、双位图开销与 ZDirector 停顿边界

亚毫秒 STW 停顿由四项量化资源成本兑换而来：禁用 32 位压缩指针带来的对象膨胀、双位图记忆集的原生内存占用、页对齐浪费与 `vm.max_map_count` 阈值，以及防范 Allocation Stall 所需的堆余量与并发 GC CPU 预算。下文全部数字均由 `calc/16.py` 依 OpenJDK 27 源码公式复算。

### 3.1 禁用 `UseCompressedOops` 对堆活集的膨胀核算

因每个 64 位引用需承载 16 位低端元数据，`ZArguments::initialize()` 强制设 `UseCompressedOops=false`，即便小堆也无法启用 4 B 压缩指针[[19]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/z/zArguments.cpp)。虽然 OpenJDK 27 默认开启 8 B Compact Object Headers（`UseCompactObjectHeaders=true`）且分代 ZGC 完全兼容，但全部引用字段固定占 8 B 并受 8 B 对齐约束：

| 对象类型（OpenJDK 27 8 B 紧凑头） | G1（`UseCompressedOops=true`） | 分代 ZGC（`UseCompressedOops=false`） | 单对象增量 | 增幅 |
|---|---|---|---|---|
| `HashMap$Node`（8 B 头 + `int` + 3 ref） | 24 B（8 + 4 + 3×4） | 40 B（8 + 4 + 4 填充 + 3×8） | +16 B | +66.67% |
| 4 引用业务 DTO（8 B 头 + 4 ref） | 24 B（8 + 4×4） | 40 B（8 + 4×8） | +16 B | +66.67% |
| `Object[1000]` 引用数组（12 B 数组头起） | 4,016 B（12 + 4,000 + 4 填充） | 8,016 B（12 + 4 填充 + 8,000） | +4,000 B | +99.60% |
| 综合业务活集（50M Node + 40M DTO + 12 GiB 负载） | 14.01 GiB | 15.35 GiB | +1.34 GiB | +9.57% |

32 GiB 是一道清晰分水岭：32 GiB 以下且指针密集的服务迁往分代 ZGC 后，活集膨胀 10% 至 66.67%，若不同步调大 `-Xmx` 会直接压缩并发回收余量；而超过 32 GiB 后 G1 同样失去压缩指针退回 8 B 裸引用，二者在对象尺寸上的差距随之归零。

### 3.2 3.125% 双位图记忆集、大/中页对齐浪费与 `vm.max_map_count`

在堆外原生内存（NMT `mtGC`）维度，分代 ZGC 最大的固定占比来自老年代 `ZRememberedSet` 双位图。按每 8 B 引用槽 1 bit 计算，单张位图占老年代 1.5625%，双位图合计占 3.125%（1/32）：

$$
\text{RemSet}_{\text{dual}} = 2 \times \frac{S_{\text{old}}}{8\text{ B} \times 8\text{ bit/B}} = \frac{S_{\text{old}}}{32} = 3.125\% \cdot S_{\text{old}}
$$

单个 2 MiB Small Page 的双位图占 64 KiB（单面 32 KiB）。对照 JEP 522 后 G1 双 512 B 卡表（占整堆 0.3906%），分代 ZGC 单位老年代字节的记忆集密度为 G1 的 8.0 倍：16 GiB 堆在老年代半满/全满时双位图耗费 256.0 / 512.0 MiB；64 GiB 堆耗费 1,024.0 / 2,048.0 MiB；128 GiB 堆耗费 2,048.0 / 4,096.0 MiB。反观每线程 `ZStoreBarrierBuffer` 核心数组仅占 768 B（512 B 槽位 + 256 B 基址），1,000 线程合计仅 750.0 KiB，在总开销中微不足道。

页面对齐与跨档溢出亦存在隐性浪费：32 MiB Medium Page 内按 4,096 B 对齐，512 KiB + 16 B 对象会圆整至 528,384 B（损失 4,080 B）；一个 4 MiB + 16 B（4,194,320 B）数组刚跨过 `ZObjectSizeLimitMedium = 4 MiB` 跌入 6 MiB Large Page，页尾凭空浪费 2,097,136 B（内部浪费率 33.33%），且不可压缩整理。

系统层面，`ZPhysicalMemoryBacking::warn_max_map_count()` 在启动期按保守公式检查 Linux `/proc/sys/vm/max_map_count`：

$$
\text{required\_max\_map\_count} = \left\lfloor \frac{\text{MaxHeapSize}}{2\text{ MiB}} \times 3 \times 1.2 \right\rfloor = \lfloor 1.8 \times \text{MaxHeapSize}_{\text{MiB}} \rfloor
$$

即便单视图映射减少了常驻 VMA 数，OpenJDK 27 仍保留该预警线以防切分、解提交与多分区映射触碰内核上限：16 GiB 需 29,491、32 GiB 需 58,982，36 GiB 即达 66,355 越过 Linux 默认 65,530；64 GiB 需 117,964、128 GiB 需 235,929、256 GiB 需 471,859。宿主机漏配此参数将导致运行期 `mmap` 返回 `ENOMEM` 提前抛出 `OutOfMemoryError`。

![无压缩指针、双位图记忆集与单视图映射的成本权衡](assets/16-generational-zgc-colored-pointers/fig-06.svg)

### 3.3 `ZHeuristics` 线程上限、`ZDirector` 启发式公式与 Allocation Stall 边界

ZGC 能否守住亚毫秒承诺，取决于并发回收速度是否跑赢业务分配速度。默认线程数在 `ZHeuristics` 中按 CPU 比例与「2% 堆容积上限（`MaxHeapSize * 0.02 / 2 MiB`）」取较小值：并行线程 `ParallelGCThreads` 取 CPU 60% 向上取整，并发线程 `ConcGCThreads` 取 CPU 25% 向上取整：

| 容器 / 宿主机规格 | 2% 堆封顶页数 | 默认 `ParallelGCThreads` | 默认 `ConcGCThreads` | `ZYoungGCThreads` / `ZOldGCThreads`（动态开启） |
|---|---|---|---|---|
| 4 vCPU / 2 GiB | 20 | 3 | 1 | 1 / 1 |
| 8 vCPU / 8 GiB | 81 | 5 | 2 | 2 / 2 |
| 16 vCPU / 16 GiB | 163 | 10 | 4 | 4 / 4 |
| 32 vCPU / 64 GiB | 655 | 20 | 8 | 8 / 8 |
| 64 vCPU / 128 GiB | 1,310 | 39 | 16 | 16 / 16 |
| 64 vCPU / 2 GiB（触发 2% 封顶） | 20 | 20 | 16 | 16 / 16 |

后台调度线程 `ZDirector`（`src/hotspot/share/gc/z/zDirector.cpp`）循环评估五套启发式规则决定何时触发收集与分配多少并发线程[[17]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/z/zDirector.cpp)：

1. **预热规则（`rule_major_warmup`）**：启动期尚无耗时样本，堆占用依次跨过 `SoftMaxHeapSize` 的 10%、20%、30% 时全开线程跑三次 Warmup Major 采样。未显式设堆上限参数时，`ZArguments` 自动把 `SoftMaxHeapSize` 设为 `MaxHeapSize * 90%`。
2. **动态分配率规则（`rule_minor_allocation_rate_dynamic`）**：扣除转移预留头寸 $`H_{\text{reloc}} = (\text{ConcGCThreads} \times 2\text{ MiB} + Z_{\text{med\_max}}) \times N_{\text{NUMA}}`$ 后，按分配速率均值 $`\bar{r}`$、预测值 $`\hat{r}`$、标准差 $`\sigma_r`$ 与 `ZAllocationSpikeTolerance`（默认 2.0）构造千分之一置信区间的保守分配率（`one_in_1000 = 3.290527`）：

$$
R_{\text{cons}} = \max(\hat{r}, \bar{r}) \cdot \text{ZAllocationSpikeTolerance} + 3.290527\,\sigma_r + 1.0
$$

$$
T_{\text{OOM}} = \frac{F_{\text{usable}} / R_{\text{cons}}}{1 + \sigma_r / (\bar{r} + 1.0)}, \qquad T_{\text{GC}}(w) = T_{\text{serial}} + \frac{T_{\text{parallel}}}{w}
$$

其中 $`T_{\text{serial}}`$ 与 $`T_{\text{parallel}}`$ 同样叠加上 $`3.290527\sigma`$ 安全边际。`ZDirector` 反算避免 OOM 所需最少线程数 $`w \in [1, \text{ZYoungGCThreads}]`$，当 $`T_{\text{OOM}} - T_{\text{GC}}(w) \le 0.05\,T_{\text{OOM}}`$ 且年轻代占比大于 5% 时触发异步 Minor GC。

3. **高水位规则（`rule_minor_high_usage`）**：扣除转移头寸后空闲堆占比降至 5% 及以下时无条件触发回收，防止慢泄漏撞墙。
4. **老年代摊销规则（`rule_major_allocation_rate`）**：若不收老年代导致未来 `lookahead` 次 Minor GC 多付出的额外 GC CPU 时间超过一次 Major GC 耗时（`extra_young_gc_time * lookahead > old_gc_time`），或老年代单字节回收更划算，或年轻代 ≤5% 且已高水位，则升级 Major GC。
5. **主动回收规则（`rule_major_proactive`）**：默认 `ZProactive=true`，当堆较上次 Major 结束增长 ≥10% 或间隔超 300 s 且摊销吞吐折损不超 1%（间隔 ≥ `gc_duration * 49`）时主动触发 Major GC，保障低负载下及时清理非强引用并释放闲置内存。

一旦业务突发分配倍数突破 `ZAllocationSpikeTolerance` 或 CPU 争抢拉长了 $`T_{\text{GC}}`$，申请新页的业务线程会在 `ZPageAllocator::claim_capacity_or_stall()` 中失败，挂入 `_stalled` 队列阻塞在 `alloc_page_stall()` 信号量上并上报 JFR `jdk.ZAllocationStall` 事件。此时 GC 停顿指标仍显示不足 0.2 ms，但业务请求已被真实卡住数十毫秒乃至数秒。

![ZDirector启发式触发与Allocation Stall防线决策树](assets/16-generational-zgc-colored-pointers/fig-07.svg)

---

## 第 4 章 · 演进：从单代三视图到 JDK 27 唯一分代模式与 ZMappedCache

从 JDK 11 实验版走至 OpenJDK 27，ZGC 几乎每次底层重写都在偿还前代在生产大规模部署中暴露出的结构债。

### 4.1 关键 JEP 与核心 PR 演进脉络（JDK 11 → JDK 27）

- **JDK 11 JEP 333 & JDK 15 JEP 377（单代实验至转正）**：JEP 333 引入高位 4 位染色指针、三视图多重映射与读屏障自愈，首次令整理式 GC 停顿与堆大小解耦（<10 ms）[[21]](https://openjdk.org/jeps/333)；JDK 13 JEP 351 补齐空闲解提交，JDK 15 JEP 377 转正。
- **JDK 16 JEP 376（并发线程栈处理）**：引入 Stack Watermark 屏障把线程栈根扫描移出 STW 安全点，将常规停顿从数毫秒压入 0.05–0.3 ms 亚毫秒区间。
- **JDK 21 JEP 439（分代 ZGC 落地）**：单代 ZGC 每次回收都被迫全堆扫描长寿对象，CPU 开销与 Allocation Stall 风险居高不下。JEP 439 引入双代隔离、低 16 位着色、写屏障与双位图记忆集并移除三视图多重映射；官方 Apache Cassandra 实证表明，分代 ZGC 仅用单代 ZGC 1/4 堆容量便跑出 4 倍吞吐且停顿保持亚毫秒。
- **JDK 23 JEP 474 & JDK 24 JEP 490（唯一模式收口）**：JEP 474 将 `-XX:+UseZGC` 默认切为分代模式；JEP 490 彻底删除非分代代码与 `-XX:ZGenerational`，结束双实现维护成本。
- **JDK 25–27 页分配器与 NUMA 重构（PR `#24547` / `#25381` / `#26898`）**：JDK 25 的 JDK-8350441 以红黑树 `ZMappedCache` 和每 NUMA 独立分区取代旧 `ZPageCache`，自动合并虚拟区间并清除异步解映射遗留；JDK-8357449 开启 `ZUseMediumPageSizeRange=true` 打破 32 MiB 固定中页限制；JDK 26 的 JDK-8359683 让并发转移具备 NUMA 感知（GC 线程保原节点、业务线程迁本地节点）。

### 4.2 单代 ZGC 与 OpenJDK 27 分代 ZGC 六维代际对照

对照两代差异可快速甄别过时的调优经验（如「ZGC 无写屏障」「ZGC 会让 Linux RSS 翻三倍」「需配 `-XX:+ZGenerational`」）：

| 维度 | 单代 ZGC（JDK 11–20，已移除） | OpenJDK 27 分代 ZGC（唯一模式） | 运维与排查含义 |
|---|---|---|---|
| 启用参数 | `-XX:+UseZGC`（JDK 21–23 另加 `-XX:+ZGenerational`） | `-XX:+UseZGC`（`-XX:ZGenerational` 已废弃） | 升级 JDK 24+ 需删除旧脚本中的 `-XX:-ZGenerational` |
| 指针布局 | 高位 bits 42–45 存 4 位颜色（无移位解包） | 低 16 位存 12 位活跃色 + 4 位保留，x86 移位解包 | 强制 64 位引用；x86 强读屏障为 `shrq+ja` |
| 虚拟映射与 RSS | 3 个虚拟视图多重 `mmap`，Linux RSS 虚报 3 倍 | 单视图 `mmap`，无多重映射 | `VmRSS` 恢复真实物理口径，消除三倍虚报误杀 |
| 屏障与记忆集 | 仅读屏障，无写屏障与记忆集 | 读屏障 + 三级写屏障 + 3.125% 双位图 `ZRememberedSet` | 老年代越满 `mtGC` 越大，容器需预留 3.5% 以上原生余量 |
| Medium 页与 NUMA | 固定 32 MiB 中页，`ZPageCache` 易碎片化 | 4–32 MiB 多档中页，`ZMappedCache` 按 NUMA 分区 | 中等对象虚拟地址碎片与 `mmap` 频次下降 |
| 非强引用清理 | 每轮全堆 GC 均处理 Soft/Weak/Phantom | 仅 Major GC 老年代阶段 4 处理，Minor 跳过 | 依赖 `PhantomReference` 释堆外的框架需监控 Major 频次 |

![单代ZGC与JDK27分代ZGC六维机制代际对照](assets/16-generational-zgc-colored-pointers/fig-08.svg)

单代三视图映射曾在生产引发典型误杀：在 JavaCPP 托管 TensorFlow 推理的场景中，Linux 把 `Marked0`/`Marked1`/`Remapped` 三个虚拟视图重复计入进程 `VmRSS`，使物理内存检查把 4 GB 堆误判为 12 GB 而提前抛出 `OutOfMemoryError`。分代 ZGC 改用低 16 位着色与单视图 `mmap` 后，这一虚报问题已从根源消除。

---

## 第 5 章 · 典型故障与公开事故：Allocation Stall、堆外积压与 C2 屏障竞态

将染色指针、并发屏障与启发式调度落回真实生产，最常击穿预期的是三类问题：突发分配速率越过回收上限引发 Allocation Stall、非强引用仅在 Major 清理引发堆外积压，以及 JIT 写屏障省略与并发晋升的竞态。

### 5.1 【公开事故】Trino 479（Java 25 分代 ZGC）：基准测试停顿缩减千倍后，生产突发分配触发 11.7 秒 Allocation Stall

2026 年 9 月，Trino 社区披露了在 150 节点 Trino 479 生产集群评估 Java 25（Red Hat OpenJDK `25.0.2+10-LTS`）分代 ZGC 的实战报告（`trinodb/trino` Discussion `#31166`）[[29]](https://github.com/trinodb/trino/discussions/31166)。

- **基准压测结果**：团队从生产抽取 119 类查询各跑 10 次（1,190 次执行）并叠加 3 类重查询（并发 1–5）。重查询压测下，分代 ZGC 将 10 个采样 Worker 的平均累计 GC 停顿由 G1 的 259,015 ms 压至 214 ms（缩减逾 1,200 倍），1,190 次查询平均墙钟耗时由 32,019 ms 降至 25,909 ms（约 19%），但单查询 CPU 耗时上升 10–22%（含一类异常查询时达 81%）。
- **生产失控现象**：以 `-XX:+UseZGC -XX:-ZUncommit -XX:+AlwaysPreTouch` 与 `vm.max_map_count = 1048576` 切入真实生产后，集群迅速爆发 Allocation Stall 与 `PAGE_TRANSPORT_ERROR`。GC 日志捕获到一次典型剖面：某 Worker 在堆占用约 74% 启动 Minor GC，随后 4.366 s 内业务线程突发分配约 80 GB（瞬时速率 18.32 GB/s），将堆推至 99–100%，动态并发线程在一个 Worker 由 2 升至 25、另一 Worker 由 1 升至 30 仍无力消化。
- **二次调优仍撞硬墙**：追加 `-XX:ZAllocationSpikeTolerance=5.0` 与透明大页（`shmem_enabled = advise`）再次上线，启动不久依然爆发停顿并录得 11.7 秒分配阻塞：

```text
Major Collection (Allocation Stall) 116108M(100%)->115148M(99%) 11.699s
```

- **根因定界**：分布式分析引擎在真实并发算子下不仅瞬时分配率达 18 GB/s 级，且真实活集回收后仍占 115,148 MiB（99%）。当可用周转空间已逼近 1% 时，调高 `ZAllocationSpikeTolerance` 无法凭空创造并发转移头寸，团队最终回退 G1GC。该案例划清一条硬边界：分代 ZGC 适合有余量可周转的低延迟大堆服务，难以适配活集贴近 100% 且伴随超高突发分配率的内存受限分析集群。

### 5.2 【公开事故】Valkey GLIDE Java 客户端（`#7891`）：仅 Major 处理非强引用致 4 GB 堆外 RSS 涨至 37 GB

2026 年 11 月，Valkey 官方 Java 客户端 `valkey-glide 2.6.0` 在生产 AWS ElastiCache（Ubuntu 容器，Java 25 Amazon Corretto）与本地复现中曝出堆外 RSS 无界增长问题（`valkey-io/valkey-glide#7891`）[[30]](https://github.com/valkey-io/valkey-glide/issues/7891)。

- **触发链路**：响应超过 16 KiB 时，Rust JNI 核心把字节存入全局 `NATIVE_BUFFER_REGISTRY`（`DashMap<u64, Vec<u8>>`），经 JNI `NewDirectByteBuffer` 返回 Java 并注册 `PhantomReference` 待 GC 入队后由清理线程调用 `freeNativeBuffer(id)`；Java 侧立即解码为堆上 `String` 后即丢弃该缓冲。
- **多收集器实测对照**：在 4 GB 堆、500 并发持续 `GET` 运行 20 s 的复现中，不同收集器差距悬殊：

| 收集器 | 响应值大小 | 20 s 待回收缓冲峰值 | 进程 RSS 峰值 | 行为定性 |
|---|---|---|---|---|
| 分代 ZGC | 40 KB | 约 798,000 | 37 GB | Minor GC 释放 0 个，无界增长至 OOM |
| 分代 ZGC | 12 KB（≤16 KiB） | 1 | 4.1 GB | 不走 JNI 缓冲，RSS 平稳 |
| G1GC | 40 KB | 约 28,000 | 4.0 GB | 年轻代 GC 同步清 `PhantomReference`，有界 |
| 分代 Shenandoah | 40 KB | 约 44,000 | 5.9 GB | 年轻代 GC 清理引用，有界 |

- **根因与量化拆解**：三层机制叠加形成失控。第一，JNI `NewDirectByteBuffer` 既不计入 `-XX:MaxDirectMemorySize`，也对 NMT 与 `BufferPoolMXBean` 不可见，无法触碰水位触发 `System.gc()`。第二，798,000 个约 100 B 的 Java 包装对象合计仅占 76.10 MiB（4 GiB 堆的 1.86%），却在堆外挂住 31.92 GB（29.73 GiB，放大 400 倍）的 Rust `Vec<u8>` 与 glibc 开销。第三，分代 ZGC 仅在老年代 `ZGenerationOld::collect()` 阶段 4 处理非强引用，Minor GC 一律跳过。在 1.86% 的微弱堆压下，Minor GC 反复清空年轻代却迟迟不触 Major GC，导致堆外 20 s 涨至 37 GB 触发容器 OOMKill。官方随后在 PR `#7901` 中将超 16 KiB 响应改由 `create_heap_byte_buffer` 拷贝为堆上 `ByteBuffer.wrap(byte[])` 返回，使 Rust 原生缓冲在 JNI 返回前即刻释放，不再依赖 `DirectByteBuffer` 与 `PhantomReference` 异步清理。

![无Major触发下的PhantomReference堆外积压链路](assets/16-generational-zgc-colored-pointers/fig-09.svg)

### 5.3 【公开事故】OpenJDK HotSpot（`JDK-8372738`）：C2 写屏障省略遇转移晋升次序反转引发记忆集竞态

2025 年 12 月，OpenJDK 合入 `JDK-8372738: ZGC: C2 allocation reloc promotion deopt race`（PR `#28558`），修复了一例隐蔽的 JIT 与分代写屏障竞态[[28]](https://github.com/openjdk/jdk/pull/28558)。

- **机制前提**：C2 对新分配的年轻代对象默认省略初始化写屏障以保吞吐，允许字段短暂含原始 `0`（raw null）。但一旦动态晋升阈值下调、对象提前晋升至老年代，老年代不变量要求全部引用字段均已染成 `StoreGood` 且后续写入均经过写屏障记入记忆集。
- **故障机理**：此前 `JDK-8371200` 确立了翻转晋升（flip promotion）的严格次序：先将页置为老年代 → 执行全线程 Handshake 令 C2 慢路径分配代码逆优化 → 最后运行晋升屏障清除原始零值。而转移晋升（relocate promotion）路径恰把顺序写反——在页变成老年代并发出逆优化信号前便先跑了晋升屏障，致使正在执行省略屏障机器码的业务线程与晋升屏障并发竞态，可能向晋升对象写回未着色或漏记记忆集的字段，触发断言崩溃或跨代漏标。
- **修复落点**：PR `#28558` 在 `ZPage` 新增 `volatile bool _relocate_promoted`（`zPage.hpp:55`），早在 Handshake 之前的转移集选择阶段即给转移晋升页打标，并将该标志并入 C2 分配慢路径退出逆优化判据，保证所有省略写屏障的 JIT 代码在晋升屏障介入前已安全退回解释器。

### 5.4 【示意】64 GiB 堆 3.5 倍突发分配的 Allocation Stall 边界与余量反推算例

以下为按机制构造的示意场景，数字为算例。设某在线网关运行于 32 vCPU、2 NUMA 节点、64 GiB 堆（`-Xms64g -Xmx64g -XX:+UseZGC`）：

- **基线参数（`calc/16.py` 复算）**：按 `ZHeuristics` 公式，`ConcGCThreads = 8`，`ZPageSizeMediumMax = 32 MiB`，双 NUMA 转移头寸 $`H_{\text{reloc}} = (8 \times 2 + 32) \times 2 = 96\text{ MiB}`$。稳态活集 38 GiB，平均分配率 $`\bar{r} = 3.0\text{ GiB/s}`$、标准差 $`\sigma_r = 0.30\text{ GiB/s}`$（波动 10%），Minor GC 串行段 0.02 s、可并行段 2.40 s（8 线程耗时 0.32 s）。
- **默认参数触线推演**：默认 `ZAllocationSpikeTolerance = 2.0` 下，保守预测率 $`R_{\text{cons}} = 3.0 \times 2.0 + 0.30 \times 3.290527 = 6.987\text{ GiB/s}`$，`ZDirector` 在空闲跌破 2.59 GiB 时才触发 Minor GC。若上游重试引发 3.5 倍突发分配（10.5 GiB/s）时堆恰处 58.0 GiB 占用（扣 96 MiB 头寸后仅剩 5.906 GiB），同时 32 vCPU 争抢将 Minor GC 拉长至 0.70 s：期间需分配 $`10.5 \times 0.70 = 7.35\text{ GiB}`$，缺口 1.444 GiB，迫使业务线程陷入约 137.5 ms 的 Allocation Stall，而 GC 停顿统计仍不足 0.2 ms。
- **两套可复算止血方案**：
  - **方案 A（堆扩至 80 GiB）**：同 58.0 GiB 起点下扣头寸后余量升至 21.906 GiB，远大于 7.35 GiB 突发需求，Allocation Stall 归零且不增 GC CPU。
  - **方案 B（保留 64 GiB，设 `-XX:ZAllocationSpikeTolerance=4.0 -XX:ConcGCThreads=12`）**：保守率提至 12.987 GiB/s、12 线程基准 GC 耗时压至 0.22 s（触发线提前至 3.31 GiB），即便受 2 倍 CPU 争抢拉长至 0.44 s，期间突发分配仅 4.62 GiB，在 5.906 GiB 起点下 Allocation Stall 同样归零，代价是高峰 GC CPU 上限由 25% 升至 37.5%。

---

## 第 6 章 · Runbook：分代 ZGC 生产基线、分配停顿定位与容量验收清单

面向生产环境由 G1 迁移至 OpenJDK 27 分代 ZGC，或排查分代 ZGC 尾延迟毛刺与堆外 RSS 上涨，逐项核验以下 12 条量化检查项。

- [ ] **核验启动参数并确认唯一分代模式生效**：执行 `jcmd <pid> VM.flags` 与 `-Xlog:gc+init`；确认 `-XX:+UseZGC`、`UseCompressedOops=false`、`UseCompactObjectHeaders=true`、`UseNUMA=true` 生效且无 `ZGenerational` 废弃告警。若旧脚本残留 `-XX:-ZGenerational`，上线前移除以免 JDK 24+ 启动报错退出。
- [ ] **核验宿主机 `vm.max_map_count` 高于 1.8 倍 `-Xmx(MiB)` 预警线**：执行 `sysctl vm.max_map_count` 对照 `ceil(1.8 * Xmx_MiB)`（36 GiB 即超默认 65,530；64 GiB ≥ 120,000；128 GiB ≥ 256,000；256 GiB ≥ 524,288）。低于阈值时经 `/etc/sysctl.d/99-zgc.conf` 预先调大，防运行期 `mmap` 返回 `ENOMEM` 抛假 OOM。
- [ ] **核算禁用压缩指针与 3.125% 双位图记忆集后的容器内存余量**：用 `jcmd <pid> VM.native_memory summary` 检查 `GC` 项提交值，按 `容器限额 >= Xmx + 0.035 * Xmx + Metaspace + CodeCache + DirectMemory + 线程栈` 留足原生余量；32 GiB 以下指针密集服务从 G1 迁入时，先将 `-Xmx` 预留上浮 15–25% 再压测定标。
- [ ] **监控 `Allocation Stall` 次数与最长阻塞时长**：在 `-Xlog:gc*=info` 检索 `Allocation Stall` 或在 JFR 聚合 `jdk.ZAllocationStall`（含调用栈）。健康阈值为 `0 次/小时`；一旦单小时 ≥1 次或单次 >10 ms，切勿仅看 `Pause` 停顿误判正常，优先扩 `-Xmx` 20–30%，次选将 `-XX:ZAllocationSpikeTolerance` 调至 3.0–5.0 并适度增配 `-XX:ConcGCThreads`。
- [ ] **检查 `Relocation Stall` 与原地转移（In-place Relocation）频次**：在 `-Xlog:gc+reloc=debug` 检索 `Relocation Stall` 与 `In-Place`。持续出现原地转移表明剩余堆低于 `relocation_headroom`；可调大 `-Xmx` 或设置略低于硬上限的 `-XX:SoftMaxHeapSize`（如 `-Xmx64g -XX:SoftMaxHeapSize=56g`），强制 `ZDirector` 提前留出 8 GiB 尖峰缓冲带。
- [ ] **按业务波峰形态选定 `ZUncommit` 与预触碰策略**：OpenJDK 27 默认 `ZUncommit=true`、`ZUncommitDelay=300`；独占容器且对波峰首请求缺页敏感的延迟核心服务可配 `-Xms == -Xmx -XX:-ZUncommit -XX:+AlwaysPreTouch` 消除运行期提交与缺页抖动；多租户混部服务保留默认解提交以释放闲置 RSS。
- [ ] **核验 Linux 透明大页与 `shmem_enabled` 联动配置**：开启 `-XX:+UseTransparentHugePages` 时，检查 `/sys/kernel/mm/transparent_hugepage/enabled` 与 `shmem_enabled`。因 ZGC 堆经共享内存后备文件映射，`shmem_enabled=never` 会致 THP 静默失效；需配为 `advise` 并在 `-Xlog:gc+init` 确认 `Large Page Support: Enabled (Transparent)`。
- [ ] **排查 Major 间隔过长导致的非强引用与 JNI 堆外积压**：用 `/proc/<pid>/status` 中 `VmRSS` 减去 `Xmx` 与 NMT 总提交值，若存在持续扩大的「不可见原生差值」且 `-Xlog:gc=info` 显示数分钟无 `Major Collection`，优先排查依赖 `PhantomReference`/`Cleaner` 回收的 JNI `DirectByteBuffer` 并改为显式释放；应急期可设 `-XX:ZCollectionIntervalMajor=60` 保底触发 Major GC 并配合 `-XX:TrimNativeHeapInterval` 促使 glibc 归还空 arena。
- [ ] **排查 4 MiB 临界大对象引发的 Large Page 碎片浪费**：在 `-Xlog:gc+heap=debug` 检查 `Large` 页数量与 `Used / Capacity` 差值。若大量 4–5 MiB 数组跨过 `ZObjectSizeLimitMedium = 4 MiB` 落入 6 MiB Large Page 造成 33% 内部浪费，在业务侧把单块缓冲拆分为 ≤2 MiB 切块以回到可并发压缩的 Medium Page。
- [ ] **核对容器 CPU Quota 与并发 GC 线程匹配度**：查看 `-Xlog:gc+init` 中的 `Workers: Parallel / Concurrent`。避免在低 CPU Quota 容器内将 `ConcGCThreads` 手调至超过有效核数 50%，防止 GC 周期触发 CFS 限流反向拉长 $`T_{\text{GC}}`$ 诱发 Allocation Stall；稳妥区间为有效 vCPU 的 25–37.5%。
- [ ] **隔离观测 Safepoint TTSP 与 ZGC 安全点内耗时**：以 `-Xlog:safepoint=info,gc+phases=info` 分离 TTSP 与 ZGC 自身停顿。OpenJDK 27 默认开启 `-XX:+UseCountedLoopSafepoints -XX:LoopStripMiningIter=1000`；若观察到 ZGC `Pause` 总耗时 >2 ms，优先排查 JNI Critical 临界区、`/tmp/hsperfdata` 脏页刷盘阻塞或宿主机 Swap，而非盲调 GC 参数。
- [ ] **设定压测回退红线与收集器复核门槛**：上线前以真实流量跑满 2 倍峰值分配率并稳态观察 30 分钟；若扩容 25% 堆后仍出现单查询 CPU 增幅 >20% 触发算力告警、稳态活集 >80% `-Xmx` 致反复 Allocation Stall，或属吞吐优先的离线批处理任务，按 GC 选型矩阵回退 G1GC 或 Parallel GC。

---

## 延伸阅读

- [JVM-13｜内存布局、Safepoint 与垃圾回收｜TLAB 指针碰撞、TTSP 停顿根因与线程局部 Handshake](./13-tlab-allocation-safepoint-handshake.md)：拆解 ZGC 亚毫秒停顿的底层前提——TTSP、`LoopStripMiningIter` 与 JNI Critical 阻塞。
- [JVM-14｜内存布局、Safepoint 与垃圾回收｜GC 基础机制：三色标记、写屏障、卡表与引用类型（Reference）](./14-gc-fundamentals-cards-remembered-sets.md)：对照传统 512 B 卡表与 SATB 写前屏障，理解分代 ZGC 的 3.125% 双位图与 `PhantomReference` 链路。
- [JVM-15｜内存布局、Safepoint 与垃圾回收｜G1 GC 内核：Region、RSet、并发标记、巨型对象与 Mixed GC 调优](./15-g1-gc-regions-rset-mixed-evacuation.md)：对比 G1 在 JEP 522 双卡表下的吞吐优势与 32 GiB 以下压缩指针红利。
- [JVM-17｜内存布局、Safepoint 与垃圾回收｜Shenandoah 并发整理、Parallel GC 吞吐极限与生产 GC 选型矩阵](./17-shenandoah-parallel-gc-selection.md)：对照保留压缩指针的 Shenandoah LRB 路线，给出全场景 GC 量化选型矩阵。
- [JVM-18｜堆外内存、I/O 与跨语言边界｜DirectByteBuffer、Cleaner 回收、NIO Selector/epoll 与堆外泄漏治理](./18-direct-memory-nio-epoll-io.md)：深挖 `DirectByteBuffer`、`MaxDirectMemorySize` 与 JNI 堆外缓冲治理方法。
- [JVM-21｜观测、剖析与生产排障｜NMT 原生内存追踪、容器 cgroup 适配、八类 OOM 与 hs_err 崩溃分析](./21-nmt-oom-hs-err-container-limits.md)：补充 NMT `mtGC` 内存明细分析、glibc arena 与容器 OOMKill 排障框架。
- [SRE-Runtime](https://zyaochen.github.io/sre-runtime/)：多语言线上进程运行时治理与内存水位防线。
- [SRE-System](https://zyaochen.github.io/sre-system/)：Linux VMA、`vm.max_map_count`、透明大页与 NUMA 访存分析。
- [Go 源码长卷](https://zyaochen.github.io/go-source-scroll/)：对照 Go 1.26.1 非移动式三色混合写屏障与 Green Tea GC，比较并发整理与非移动分配取舍。
- [Erlang 源码长卷](https://zyaochen.github.io/erlang-source-scroll/)：对照 BEAM 每进程独立小堆与无全局 STW 的软实时回收哲学。

---

## 参考文献

[1] OpenJDK 27 (`jdk-27.0.1.1-ga`). `zAddress.hpp` (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/z/zAddress.hpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/z/zAddress.hpp)

[2] OpenJDK 27 (`jdk-27.0.1.1-ga`). `zAddress.cpp` (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/z/zAddress.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/z/zAddress.cpp)

[3] OpenJDK 27 (`jdk-27.0.1.1-ga`). `zAddress.inline.hpp` (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/z/zAddress.inline.hpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/z/zAddress.inline.hpp)

[4] OpenJDK 27 (`jdk-27.0.1.1-ga`). `zAddress_x86.cpp` (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/cpu/x86/gc/z/zAddress_x86.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/cpu/x86/gc/z/zAddress_x86.cpp)

[5] OpenJDK 27 (`jdk-27.0.1.1-ga`). `zAddress_aarch64.cpp` (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/cpu/aarch64/gc/z/zAddress_aarch64.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/cpu/aarch64/gc/z/zAddress_aarch64.cpp)

[6] OpenJDK 27 (`jdk-27.0.1.1-ga`). `zBarrierSetAssembler_x86.cpp` (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/cpu/x86/gc/z/zBarrierSetAssembler_x86.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/cpu/x86/gc/z/zBarrierSetAssembler_x86.cpp)

[7] OpenJDK 27 (`jdk-27.0.1.1-ga`). `zBarrier.inline.hpp` (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/z/zBarrier.inline.hpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/z/zBarrier.inline.hpp)

[8] OpenJDK 27 (`jdk-27.0.1.1-ga`). `zStoreBarrierBuffer.hpp` (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/z/zStoreBarrierBuffer.hpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/z/zStoreBarrierBuffer.hpp)

[9] OpenJDK 27 (`jdk-27.0.1.1-ga`). `zRememberedSet.hpp` (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/z/zRememberedSet.hpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/z/zRememberedSet.hpp)

[10] OpenJDK 27 (`jdk-27.0.1.1-ga`). `zRemembered.cpp` (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/z/zRemembered.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/z/zRemembered.cpp)

[11] OpenJDK 27 (`jdk-27.0.1.1-ga`). `zPage.hpp` (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/z/zPage.hpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/z/zPage.hpp)

[12] OpenJDK 27 (`jdk-27.0.1.1-ga`). `zPageAllocator.cpp` (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/z/zPageAllocator.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/z/zPageAllocator.cpp)

[13] OpenJDK 27 (`jdk-27.0.1.1-ga`). `zHeuristics.cpp` (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/z/zHeuristics.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/z/zHeuristics.cpp)

[14] OpenJDK 27 (`jdk-27.0.1.1-ga`). `zRelocate.cpp` (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/z/zRelocate.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/z/zRelocate.cpp)

[15] OpenJDK 27 (`jdk-27.0.1.1-ga`). `zDriver.cpp` (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/z/zDriver.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/z/zDriver.cpp)

[16] OpenJDK 27 (`jdk-27.0.1.1-ga`). `zGeneration.cpp` (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/z/zGeneration.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/z/zGeneration.cpp)

[17] OpenJDK 27 (`jdk-27.0.1.1-ga`). `zDirector.cpp` (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/z/zDirector.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/z/zDirector.cpp)

[18] OpenJDK 27 (`jdk-27.0.1.1-ga`). `z_globals.hpp` (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/z/z_globals.hpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/z/z_globals.hpp)

[19] OpenJDK 27 (`jdk-27.0.1.1-ga`). `zArguments.cpp` (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/z/zArguments.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/z/zArguments.cpp)

[20] OpenJDK 27 (`jdk-27.0.1.1-ga`). `zPhysicalMemoryBacking_linux.cpp` (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/os/linux/gc/z/zPhysicalMemoryBacking_linux.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/os/linux/gc/z/zPhysicalMemoryBacking_linux.cpp)

[21] Per Liden, Stefan Karlsson. JEP 333: ZGC: A Scalable Low-Latency Garbage Collector (Experimental) (2018) [https://openjdk.org/jeps/333](https://openjdk.org/jeps/333)

[22] Erik Österlund. JEP 376: ZGC: Concurrent Thread-Stack Processing (2021) [https://openjdk.org/jeps/376](https://openjdk.org/jeps/376)

[23] Stefan Karlsson, Erik Österlund, Per Liden. JEP 439: Generational ZGC (2023) [https://openjdk.org/jeps/439](https://openjdk.org/jeps/439)

[24] Axel Boldt-Christmas. JEP 474: ZGC: Generational Mode by Default (2024) [https://openjdk.org/jeps/474](https://openjdk.org/jeps/474)

[25] Axel Boldt-Christmas. JEP 490: ZGC: Remove the Non-Generational Mode (2025) [https://openjdk.org/jeps/490](https://openjdk.org/jeps/490)

[26] Joel Sikström. OpenJDK PR #24547 (JDK-8350441): ZGC: Overhaul Page Allocation (2025) [https://github.com/openjdk/jdk/pull/24547](https://github.com/openjdk/jdk/pull/24547)

[27] Axel Boldt-Christmas. OpenJDK PR #25381 (JDK-8357449): ZGC: Multiple medium page sizes (2025) [https://github.com/openjdk/jdk/pull/25381](https://github.com/openjdk/jdk/pull/25381)

[28] Erik Österlund. OpenJDK PR #28558 (JDK-8372738): ZGC: C2 allocation reloc promotion deopt race (2025) [https://github.com/openjdk/jdk/pull/28558](https://github.com/openjdk/jdk/pull/28558)

[29] Trino Community. Discussion #31166: Experience report: Generational ZGC on Java 25 with Trino 479 under a production workload (2026) [https://github.com/trinodb/trino/discussions/31166](https://github.com/trinodb/trino/discussions/31166)

[30] Valkey GLIDE. Issue #7891: (java): native memory for responses over 16 KB grows unbounded under ZGC (2026) [https://github.com/valkey-io/valkey-glide/issues/7891](https://github.com/valkey-io/valkey-glide/issues/7891)

---

上一篇：[JVM-15｜内存布局、Safepoint 与垃圾回收｜G1 GC 内核：Region、RSet、并发标记、巨型对象与 Mixed GC 调优](./15-g1-gc-regions-rset-mixed-evacuation.md) · [目录](./README.md) · 下一篇：[JVM-17｜内存布局、Safepoint 与垃圾回收｜Shenandoah 并发整理、Parallel GC 吞吐极限与生产 GC 选型矩阵](./17-shenandoah-parallel-gc-selection.md)
