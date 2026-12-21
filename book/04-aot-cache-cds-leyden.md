# JVM-04｜对象、类与字节码容器｜CDS 归档、AOT Cache 与 Project Leyden 启动预热加速

> **一句话**：OpenJDK 27 将 Class-Data Sharing（CDS）重构为五区段二进制容器 `AOTCache`，串联 JEP 483 预加载预链接、JEP 514 单命令训练、JEP 515 方法剖析回放与 JEP 516 跨 GC 流式堆归档，在保持标准 JVM 动态语义零妥协的前提下，将 21,000 类企业应用的冷启动压缩约 42%、热点预热缩短近 19%，同时把六重环境一致性门禁推上容器发布流水线。
>
> 🎯 **这篇文档解决什么问题**：直读 OpenJDK 27（`jdk-27.0.1.1-ga`）`src/hotspot/share/cds/`、`oops/trainingData.hpp`、`compiler/compilationPolicy.cpp`、`code/aotCodeCache.cpp` 与 `classfile/modules.cpp` 一手源码，讲清五个生产问题：`AOTCache` 五区段（`rw`/`ro`/`bm`/`hp`/`ac`）的映射、并发重定位与多进程 RSS 共享；`-XX:AOTCacheOutput` 单命令两阶段组装时序；`MethodTrainingData` 如何让热点方法跳过 Tier 3 直抵 C2；流式堆对象如何打通分代 ZGC 与大堆；以及异构 CPU、隐式 `jdk.jfr` 模块注入与打包时间戳如何酿成线上崩溃或启动倒退。
>
> 使用方式：全文按结构、时序、成本、演进四维展开，所有字段、默认参数与算例均核对 OpenJDK 27（`jdk-27.0.1.1-ga`）源码并配纯标准库复算脚本；公开资料核对于 2026 年 12 月。

## 导读 · 先给结论

- **结论 1（`AOTCache` 升级为五区段运行时快照）**：OpenJDK 27 将原 `metaspaceShared` 重构为 `AOTMetaspace`，磁盘划分为 `rw`/`ro`/`bm`/`hp`/`ac` 五区段[[3]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/cds/aotMetaspace.cpp)，启用新 AOT 标志时默认联动 `AOTClassLinking`、`AOTInvokeDynamicLinking`、`AOTRecordTraining`/`AOTReplayTraining` 与 `AOTAdapterCaching`/`AOTStubCaching`[[2]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/cds/cdsConfig.cpp)。JEP 483 实测中，21,000 类的 Spring PetClinic 3.2.0 冷启动由 4.486 s 降至 2.604 s（-41.95%，归档 130 MB），`HelloStream` 由 0.031 s 降至 0.018 s（-41.94%，归档 11.4 MB）[[19]](https://openjdk.org/jeps/483)。
- **结论 2（单命令组装与方法剖析把加速半径延展至预热期）**：JEP 514 的 `-XX:AOTCacheOutput=app.aot` 由父进程落盘 `preimage`（魔数 `0xcafea07c`）后借 `CDS$ProcessLauncher` 拉起组装子进程生成最终缓存并自动清理临时文件[[20]](https://openjdk.org/jeps/514)。JEP 515 将 `MethodData` 与类初始化依赖图归档，在 `trained_transition_from_none()` 满足条件时跨级提交 Tier 4 C2 编译，令 `HelloStreamWarmup` 从 90 ms 缩至 73 ms（-18.89%），体积仅增 250 KB（+2.5%）[[21]](https://openjdk.org/jeps/515)。
- **结论 3（JEP 516 打通 ZGC 与大堆，且 JDK 27 暂不含业务 `nmethod` 缓存）**：JEP 516 以 DFS 逻辑编号替代 GC 专属指针，由原生后台线程 `AOTThread` 并发物化对象，使分代 ZGC 在 PetClinic 上同样获得 41% 冷启动提速[[22]](https://openjdk.org/jeps/516)。JDK 27 的 `ac` 区仅缓存 `i2c2i` 适配器与运行时/编译器存根，业务方法 `nmethod` 本地码属于面向 JDK 28 的 JEP 544 路线[[23]](https://openjdk.org/jeps/544)。
- **结论 4（ASLR 默认重定位带来同机多进程 CoW 成本，容器扩容一轮回本）**：默认 `-XX:ArchiveRelocationMode=1` 会迫使 `filemap.cpp` 以可写私有映射载入 `ro` 区，8 个同宿主机 JVM 实例比固定基址多耗 241.24 MiB 物理 RSS[[1]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/cds/cds_globals.hpp)。在 20,000 类微服务 40 Pod 突发扩容算例中，115.0 MiB 镜像增量在 50 MiB/s 带宽下仅多拉 2.30 s，单节点启动 0.94 次即回本，整波扩容省下 56.0% 预热 CPU。
- **结论 5（六重一致性门禁容错极低，隐式模块与异构 CPU 是线上主雷区）**：生产启动逐项校验 JVM 指纹、对象头与压缩指针、JAR 大小与 `mtime`、模块图属性、8 项 MDO 布局与 CPU 特征。挂 `-XX:StartFlightRecording` 隐式注入 `jdk.jfr` 曾使 Quarkus 启动从 0.552 s 退化至 2.457 s（4.45×）[[28]](https://github.com/quarkusio/quarkus/issues/54876)，AVX-512 节点训练的 JDK 25.0.3 缓存在 Zen 2 上更直接触发 `~AdapterBlob` `SIGILL` 崩溃[[26]](https://github.com/adoptium/adoptium-support/issues/1507)。

![从经典 CDS 到 Leyden 预编译缓存的五代启动演进](assets/04-aot-cache-cds-leyden/fig-01.svg)

| 章节 | 回答的线上问题 | 核心机制 | 首选工具 |
|---|---|---|---|
| 第 1 章 | `.aot` 五区段存什么，ZGC 为何到 JDK 26/27 才兼容堆归档 | `AOTMetaspace`、`SourceObjList` 位图、Mapped vs Streamed 堆 | `-Xlog:aot+map=info:file=aot.map` |
| 第 2 章 | `-XX:AOTCacheOutput` 如何单命令成型，热点方法为何跳过 Tier 3 | `fork_and_dump_final_static_archive`、`AOTLinkedClassBulkLoader`、`TrainingData` | `-Xlog:aot,aot+load,aot+link` |
| 第 3 章 | 镜像增肥是否划算，同机多容器为何仍产生私有脏页 | 64 KiB 对齐、ASLR CoW 损耗、六重门禁与 LCP 路径替换 | `pmap -x` / `-Xlog:class+path=info` |
| 第 4 章 | 胖包、ZGC、JFR 与异构机群如何选型与组织训练流水线 | Spring `extract` / Quarkus `aot-jar`、Netflix 金丝雀训练、JEP 544 | `-XX:AOTMode=required` / Buildpacks |
| 第 5 章 | 跨 CPU 崩溃、挂 JFR 变慢、构建连库失败如何定位与止血 | `verify_cpu_features`、`jdk.module.addmods`、`AOTClassLocation::check` | `hs_err` / `-Xlog:aot+codecache+init` |
| 第 6 章 | 上线 JDK 27 AOT Cache 前如何执行 12 项量化核验 | 布局校验、模块对齐、时间戳冻结、异构基线与灰度监控 | `java -Xlog:aot*` / `jcmd` / `stat` |

---

## 第 1 章 · 结构：五区段归档文件、指针位图与双模式堆归档

### 1.1 `AOTMetaspace` 五区段物理布局与 64 KiB 对齐模型

无缓存冷启动一个 21,000 类的微服务时，HotSpot 在每个 Pod 启动路径上都要重复四类确定性计算：打开数十上百个 JAR 扫描 ZIP 目录并解压 `.class` 字节流；在 `ClassFileParser` 中逐字节解析常量池与属性表并零散分配 Metaspace 对象；通过 `SystemDictionary` 按双亲委派解析继承链、构建 `vtable`/`itable` 并执行字节码栈图验证；在 Tier 0 解释器与 Tier 3 插桩 C1 中执行数千次采样以填充 `MethodData`。早期 CDS 经由 JDK 10 AppCDS（JEP 310）与 JDK 13 动态归档（JEP 350）仅覆盖了前两步[[17]](https://openjdk.org/jeps/310)[[18]](https://openjdk.org/jeps/350)；OpenJDK 27 则把原 `metaspaceShared` 全面重构为 `AOTMetaspace`（`src/hotspot/share/cds/aotMetaspace.cpp`），将磁盘归档扩展为头部加五区段（`n_regions = 5`）的统一运行时容器[[3]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/cds/aotMetaspace.cpp)。

`FileMapHeader` 首部的 `_magic` 区分三类归档：静态归档与最终 `AOTCache` 为 `0xf00baba2`（`CDS_ARCHIVE_MAGIC`），训练期中间预镜像配置为 `0xcafea07c`（`CDS_PREIMAGE_ARCHIVE_MAGIC`），传统动态归档为 `0xf00baba8`（`CDS_DYNAMIC_ARCHIVE_MAGIC`）。头部之后紧邻 5 个按 `os::cds_core_region_alignment()`（Linux 64 KiB 大页内核及 AArch64 上为 64 KiB）对齐的连续区段：

```text
AOTCache 五区段磁盘布局（OpenJDK 27 aotMetaspace.hpp & filemap.cpp）：
+-----------------------------------------------------------------------------+
| FileMapHeader（对齐至 64 KiB）：_magic / _version / _jvm_ident[256]          |
|   5 个 FileMapRegion 描述符、压缩指针与 COH 标志、8 项 MethodData 剖析参数   |
+-----------------------------------------------------------------------------+
| [0] rw（Read-Write Core）   ：InstanceKlass、Method、ConstantPoolCache、     |
|                               _cloned_vtables 虚表、TrainingData 可变状态    |
| [1] ro（Read-Only Core）    ：ConstMethod、字节码、SymbolTable、MDO 快照、   |
|                               AOTClassLocationConfig 路径元数据              |
| [2] bm（Relocation BitMap） ：rw/ro 指针位图（1 bit/8 B）与 hp 引用位图，    |
|                               启动重定位结束后立即 unmap 释放                |
| [3] hp（Java Heap）         ：完整模块图（FMG）、Class 镜像、String、CallSite |
|                               按 AOTStreamableObjects 选 Mapped 或 Streamed  |
| [4] ac（AOT Code）          ：AOTCodeCache::Header（CPU 特征位图）+          |
|                               i2c2i AdapterBlob 与 Shared/C1/C2/StubGen 存根 |
+-----------------------------------------------------------------------------+
```

按 `calc/04.py` 对标 JEP 483 Spring PetClinic（约 21,000 类、130 MB 归档）建立的 64 KiB 对齐模型，五区段占比如下：

| 区段 | 对齐后体积（MiB） | 占总文件比例 | 运行期内存属性 | 主要内容 |
|---|---|---|---|---|
| `Header` | 0.06 | 0.05% | 启动期读入校验 | 魔数、JVM 指纹、五区段描述符、布局与 MDO 参数 |
| `[0] rw` | 44.13 | 34.73% | `MAP_PRIVATE` 读写 | `InstanceKlass`、`Method`、克隆虚表、训练可变状态 |
| `[1] ro` | 68.75 | 54.11% | `PROT_READ` 或重定位后 CoW | `ConstMethod`、字节码、符号表、MDO 快照、路径配置 |
| `[2] bm` | 2.06 | 1.62% | 临时映射，修补后即 `unmap` | `rw`/`ro` 指针位图（理论上限 1.5625%）与 `hp` 位图 |
| `[3] hp` | 9.25 | 7.28% | G1 `mmap` 或流式只读缓冲 | 完整模块图（FMG）、`Class` 镜像、驻留 `String`、`CallSite` |
| `[4] ac` | 2.81 | 2.21% | 拷贝入 `CodeCache` 后释放 | `i2c2i` 适配器与运行时存根（上限 `AOTCodeMaxSize=10M`） |
| 合计 | 127.06 | 100.00% | 核心区 `rw+ro` = 112.88 MiB | 约 6.20 KiB/类（十进制约 133.2 MB / 6.34 KB/类） |

![五区段归档文件布局将读写元数据与只读区物理隔离](assets/04-aot-cache-cds-leyden/fig-02.svg)

### 1.2 `ArchiveBuilder` 指针收拢、位图编码与多线程重定位

把活态 HotSpot Metaspace 落盘并映入另一个开启 ASLR 的生产进程，需要解决 64 位原生 C++ 指针和 `Metadata` 对象首部指向 `libjvm.so` 的 C++ 虚表指针（`vptr`）失效问题。`src/hotspot/share/cds/archiveBuilder.cpp` 通过三步完成地址解耦[[5]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/cds/archiveBuilder.cpp)：

1. **读写分流与 1 bit/word 位图打点**：在 `VM_PopulateDumpSharedSpace` 安全点中，`ArchiveBuilder` 经 `MetaspaceClosure` 遍历可达元数据并分别追加到 `rw`/`ro` 的 `SourceObjList`。`SourceObjList::append()` 按 8 B 字长对齐对象并预留位图槽位，每遇到非空指针字段 `field_addr` 即由 `remember_embedded_pointer()` 置位：

$$
\text{bit\_idx} = \text{ptrmap\_start} + \frac{\text{field\_addr} - \text{src\_obj}}{\text{sizeof}(\text{address})}
$$

64 位平台 `sizeof(address) = 8` 字节，每 64 bit 核心数据至多耗用 1 bit 位图，因此 `rw`/`ro` 重定位位图理论上限恒为 $`1 / 64 = 1.5625\%`$；落盘前 `FileMapInfo::remove_bitmap_zeros()` 还会裁掉前导全零比特并记录偏移 `_rw_ptrmap_start_pos` / `_ro_ptrmap_start_pos`。

2. **克隆虚表并统一折算至 `SharedBaseAddress`**：`CppVtables` 在 `rw` 区首部克隆全部可归档元数据类的 C++ 虚表（偏移记入 `_cloned_vtables`），把所有归档对象的 `vptr` 改指内部虚表，切断对 `libjvm.so` 绝对基址的依赖。写出前，`ArchiveBuilder::relocate_to_requested()` 按位图将全部指针统一折算到 `-XX:SharedBaseAddress`（64 位默认 `32 * G`，即 `0x800000000`）。

3. **生产期 `ArchiveWorkers` 并发指针修补**：OpenJDK 27 默认将 `-XX:ArchiveRelocationMode` 设为 `1`（总是请求操作系统随机分配地址以配合 ASLR），使 `addr_delta != 0` 成为常态。为避免单线程扫描上百兆核心区拖慢冷启动，默认开启 `-XX:+AOTCacheParallelRelocation`，由 `FileMapInfo::relocate_pointers_in_core_regions()` 临时映射 `bm` 区并将位图切片派发给 `ArchiveWorkers` 多线程并发加上 `addr_delta`[[4]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/cds/filemap.cpp)：

```cpp
// src/hotspot/share/cds/filemap.cpp:1397-1458 (OpenJDK 27)
void SharedDataRelocationTask::work(int chunk, int max_chunks) {
  work_on(chunk, max_chunks, _rw_bm, _rw_reloc);
  work_on(chunk, max_chunks, _ro_bm, _ro_reloc);
}

if (AOTCacheParallelRelocation) {
  ArchiveWorkers workers;
  SharedDataRelocationTask task(&rw_ptrmap, &ro_ptrmap, &rw_patcher, &ro_patcher);
  workers.run_task(&task);
} else {
  rw_ptrmap.iterate(&rw_patcher);
  ro_ptrmap.iterate(&ro_patcher);
}
```

修补完成并刷新 `_cloned_vtables` 指向当前 `libjvm.so` 后，JVM 立即调用 `unmap_region(AOTMetaspace::bm)` 回收整个 `bm` 区，运行期零常驻内存占用。

### 1.3 双模式堆对象归档：Mapped Heap 与 JEP 516 Streamed Heap

JDK 完整模块图（FMG）、数万个预链接类的 `java.lang.Class` 镜像、驻留字符串以及 `invokedynamic` 生成的 `MethodHandle`/`MethodType`/`CallSite` 对象全部驻留在 Java 堆内；若无法归档 `hp` 区，JVM 只能关闭 FMG 与 `AOTClassLinking`。

JDK 24/25 的 `hp` 区仅支持「映射式堆（Mapped Heap）」（`aotMappedHeapLoader.cpp`）：对象直接按 32 位 `narrowOop` 与预设 `narrowKlass` 编码落盘。生产期 G1 可直接将 `hp` 区 `mmap` 进老年代尾部连续 Region（若压缩指针移位不同则按 `hp_oopmap` 运行 `PatchCompressedEmbeddedPointers` 修补），Serial/Parallel 则整块拷贝进老年代。但该格式强绑定 `UseCompressedOops = true` 与无屏障指针，对不使用压缩指针且带高位染色指针的分代 ZGC 以及 `> 32 GiB` 大堆完全不可用。

JDK 26 引入并在 OpenJDK 27 成熟的 JEP 516 在 `src/hotspot/share/cds/heapShared.cpp` 中增加了由 `-XX:[+-]AOTStreamableObjects` 控制的「流式堆（Streamed Heap）」[[12]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/cds/heapShared.cpp)：

```cpp
// src/hotspot/share/cds/heapShared.cpp:373-387 (OpenJDK 27)
if (FLAG_IS_DEFAULT(AOTStreamableObjects)) {
  FLAG_SET_DEFAULT(AOTStreamableObjects, !UseCompressedOops);
} else if (!AOTStreamableObjects && UseZGC) {
  FLAG_SET_ERGO(AOTStreamableObjects, true);
}
_heap_write_mode = AOTStreamableObjects ? HeapArchiveMode::_streaming
                                        : HeapArchiveMode::_mapping;
```

流式堆把对象引用拓扑与具体 GC 内存编码彻底剥离：组装期 `aotStreamedHeapWriter.cpp` 从全部堆根按深度优先搜索（DFS）为每个可达对象分配 `1..N` 逻辑编号，将所有引用字段改写为目标整数 `dfs_index`，并附带 `_object_index_to_buffer_offset_table`（编号到缓冲区偏移）、`_roots_archive`/`_root_highest_object_index_table`（各根子树最大编号上界）与 `_oopmap` 写入 `hp` 区。

生产启动时，`FileMapInfo::stream_heap_region()` 将 `hp` 区作为只读辅助缓冲映射到堆外，随即调用 `AOTThread::initialize()` 在 `java.lang.Thread` 尚未初始化前拉起原生后台线程 `AOTThread`（向 JVMTI 隐藏自身事件）[[11]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/cds/aotStreamedHeapLoader.cpp)。`AOTThread` 经由当前活动 GC 的标准分配器与写屏障逐批物化真实堆对象，并利用 `_object_index_to_heap_object_table` 回填引用（并发移动 GC 下自动包装为受 `Universe::vm_global()` 管理的 `OopHandle`）。主线程与后台物化并发推进，提前触达未物化根对象时按需同步物化该子树，也可通过 `-XX:+AOTEagerlyLoadObjects` 切为同步装载。配合 JDK 27 默认开启紧凑对象头，`CDSConfig::default_archive_path()` 自动匹配 `$JAVA_HOME/lib/server/classes[_nocoops][_nocoh].jsa`，分代 ZGC 在 Spring PetClinic 上由此获得 41% 冷启动提速[[22]](https://openjdk.org/jeps/516)。

![映射式堆与流式堆两套对象归档机制的 GC 兼容对照](assets/04-aot-cache-cds-leyden/fig-03.svg)

### 1.4 `AOTCodeCache`（`ac` 区）在 JDK 27 的真实能力边界

核对 OpenJDK 27（`jdk-27.0.1.1-ga`）`src/hotspot/share/code/aotCodeCache.cpp` 可清晰划定机器码缓存边界[[15]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/code/aotCodeCache.cpp)：
- **已合入 JDK 27**：`DO_AOTCODEENTRY_KIND` 包含 `Adapter`（`i2c2i` 转换适配器）、`SharedBlob`、`C1Blob`、`C2Blob` 与 `StubGenBlob`（数组拷贝、AES/SHA/CRC32 向量化内在函数与 GC 屏障存根）。启用新 AOT 参数且开启 `AOTClassLinking` 时，`AOTCodeCache::enable_caching()` 在 `AMD64`/`AARCH64` 自动打开 `AOTStubCaching` 与 `AOTAdapterCaching`，容量受默认 `-XX:AOTCodeMaxSize=10M` 限制。
- **尚未合入 JDK 27**：应用 Java 方法的 C1/C2 编译产物 `nmethod` 缓存属于面向 JDK 28 的 JEP 544 路线[[23]](https://openjdk.org/jeps/544)。

即便如此，JDK 27 已建成完整的可重定位代码框架：用质数容量 36,137 的 `AOTCodeAddressTable` 把外部 C++ 辅助函数地址编码为稳定 ID、启动时由 `AOTCodeReader` 回填 `relocInfo`；把卡表基址与 G1 `cset_base` 抽离进只读 `AOTRuntimeConstants`；并在 `ac` 头部保存 CPU 特性位图与三十余项代码生成标志，供 `AOTCodeCache::Config::verify()` 逐位核验。

---

## 第 2 章 · 时序：两阶段训练组装、四表批量预链接与方法剖析回放

### 2.1 JEP 514 单命令 `-XX:AOTCacheOutput` 的父子进程组装时序

传统 AppCDS 的文本类清单丢弃了常量池解析槽位、Lambda 形态与方法剖析数据，而 JEP 350 动态归档又因 `CDSConfig::prepare_for_dumping()` 禁止堆归档与 `AOTClassLinking` 而无法进入预链接时代。JEP 483 引入二进制 `preimage → final` 两阶段工作流，JEP 514 进一步提供单命令封装 `-XX:AOTCacheOutput`。OpenJDK 27 中 `-XX:AOTMode` 支持 6 种取值（`required` 为 JDK 27 新增的清晰语义别名）：

| `-XX:AOTMode` | 核心行为 | 失配反应 | 典型场景 |
|---|---|---|---|
| `off` | 禁用所有 AOT Cache 与默认 CDS | 无 | 基准对照、排障降级 |
| `record` | 训练运行，退出时写出 `preimage`（`0xcafea07c`） | 不可写即报错 | 两阶段分离构建、金丝雀采集 |
| `create` | 读 `preimage` 单线程组装 `final` 后退出 | 校验失败非零退出 | 离线组装机、失败复现调试 |
| `auto`（默认） | 有效即载入，失配回退常规冷启动 | 仅打警告静默降级 | 常规生产（配合监控告警） |
| `on` | 置 `RequireSharedSpaces = true` | 立即终止返回非零 | 严格 SLA 生产门禁 |
| `required`（JDK 27） | 与 `on` 完全等价 | 立即终止返回非零 | CI 冒烟与预发强门禁 |

`CDSConfig::check_aot_flags()` 禁止混用旧 CDS 参数（`-Xshare:*`、`DumpLoadedClassList`、`SharedClassListFile`、`SharedArchiveFile`、`ArchiveClassesAtExit`）与新 AOT 参数（`AOTMode`、`AOTConfiguration`、`AOTCache`、`AOTCacheOutput`），亦不允许同时指定 `AOTCache` 与 `AOTCacheOutput`[[2]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/cds/cdsConfig.cpp)。

```bash
# 方式 A：显式两阶段（采集与组装解耦，保留 .aotconf 便于审计）
java -XX:AOTMode=record -XX:AOTConfiguration=app.aotconf -cp app.jar com.example.App
java -XX:AOTMode=create -XX:AOTConfiguration=app.aotconf -XX:AOTCache=app.aot -cp app.jar

# 方式 B：JEP 514 单命令训练与组装（JDK_AOT_VM_OPTIONS 仅作用于组装子进程）
JDK_AOT_VM_OPTIONS="-Xmx2g -Xlog:aot=info" \
  java -XX:AOTCacheOutput=app.aot -cp app.jar com.example.App

# 生产验收：预发/CI 用 required 防静默降级
java -XX:AOTCache=app.aot -XX:AOTMode=required -cp app.jar com.example.App
```

执行单命令 `-XX:AOTCacheOutput=app.aot` 时，`cdsConfig.cpp` 与 `aotMetaspace.cpp` 按六步完成组装[[3]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/cds/aotMetaspace.cpp)：
1. **自动推导训练态与临时文件**：未显式指定 `AOTMode` 时自动置为 `record`，派生临时配置 `<AOTCacheOutput>.config`（支持至多一次 `%p`/`%t` 展开，且 `%p` 锁定为训练父进程 PID）。
2. **纯净训练采样**：置 `UseSharedSpaces = false`、`AOTRecordTraining = true` 记录类加载、常量池解析与方法剖析，关闭 `AOTCodeCache` 写开销。
3. **退出前写盘 `preimage`**：应用正常退出时写出魔数 `0xcafea07c` 的预镜像，刻意剔除堆对象与 AOT 链接表，杜绝训练期业务脏状态混入最终镜像。
4. **借 `JAVA_TOOL_OPTIONS` 派生组装子进程**：`fork_and_dump_final_static_archive()` 调用 `jdk.internal.misc.CDS$ProcessLauncher.execWithJavaToolOptions()`，把父进程参数（剔除旧 `AOT*`）、`-Djava.class.path=...` 与 `-XX:AOTMode=create` 写入 `JAVA_TOOL_OPTIONS` 拉起同路径 `java` 子进程，并清空子进程的 `_JAVA_OPTIONS` 与 `CLASSPATH`。`JDK_AOT_VM_OPTIONS` 在训练父进程被忽略，仅在子进程解析以单独调节组装堆大小或日志。
5. **单线程纯净组装 `final`**：子进程以 `allow_only_single_java_thread() == true` 运行，调用 `JvmtiAgentList::disable_agent_list()` 禁用全部 JVMTI Agent，不执行业务 `main()`，在洁净堆上重建 FMG、预链接四表、写出五区段后 `vm_direct_exit(0)`。
6. **按状态码清理临时配置**：子进程返回 0 则自动删除 `<AOTCacheOutput>.config`；若失败则保留临时文件供运维重跑 `AOTMode=create` 排障。

![单命令训练借子进程与环境变量完成两阶段归档组装](assets/04-aot-cache-cds-leyden/fig-04.svg)

### 2.2 四表批量预链接、确定性常量池解析与 `<clinit>` 安全边界

组装阶段，`AOTClassLinker::try_add_candidate()` 对每个 `InstanceKlass` 执行四条递归准入检查[[6]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/cds/aotClassLinker.cpp)：仅接受 Bootstrap/Platform/App 三大内置加载器定义的类（自定义加载器类归为 `unreg` 被排除）；隐藏类的 `nest_host` 同样通过校验；直接父类与全部实现接口递归满足候选条件形成封闭继承闭包；由 `is_preserving_verification_constraints()` 保存字节码验证依赖的所有赋值兼容性类型。合格类切入 `AOTLinkedClassTable` 四张顺序表：`boot1`（`java.base`）、`boot2`（非 `java.base` 引导类）、`platform` 与 `app`。随后 `AOTConstantPoolResolver::is_resolution_deterministic()` 证明常量池中的类、字段、方法与 `JVM_CONSTANT_InvokeDynamic` 在构建期与生产期解析目标唯一一致后，提前写入已解析条目与 `MethodHandle`/`CallSite` 堆引用[[9]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/cds/aotConstantPoolResolver.cpp)。

生产启动进入用户字节码前，`AOTLinkedClassBulkLoader` 一次性将四表通电[[7]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/cds/aotLinkedClassBulkLoader.cpp)：

```cpp
// src/hotspot/share/cds/aotLinkedClassBulkLoader.cpp:67-87 (OpenJDK 27)
void AOTLinkedClassBulkLoader::preload_classes_impl(TRAPS) {
  ClassLoaderDataShared::restore_archived_modules_for_preloading_classes(THREAD);
  AOTLinkedClassTable* table = AOTLinkedClassTable::get();
  preload_classes_in_table(table->boot1(), "boot1", Handle(), CHECK);
  preload_classes_in_table(table->boot2(), "boot2", Handle(), CHECK);

  initiate_loading(THREAD, "plat", h_platform_loader, table->boot1());
  initiate_loading(THREAD, "plat", h_platform_loader, table->boot2());
  preload_classes_in_table(table->platform(), "plat", h_platform_loader, CHECK);

  initiate_loading(THREAD, "app", h_system_loader, table->boot1());
  initiate_loading(THREAD, "app", h_system_loader, table->boot2());
  initiate_loading(THREAD, "app", h_system_loader, table->platform());
  preload_classes_in_table(table->app(), "app", h_system_loader, CHECK);
}
```

这里有三道关键不变量：
- **双亲发起登记（`initiate_loading`）**：提前把父表公开类登记到子加载器 `SystemDictionary` 发起缓存，使应用类已解析常量池直接满足类加载器约束，免二次查表。
- **免重复字节码验证**：全部验证约束类型均已无条件预载，`link_classes_in_table()` 跳过栈图类型推导验证，也不会在早期窗口误触 `ClassLoader.loadClass()`。
- **AOT 类初始化（`<clinit>`）红线**：`AOTClassInitializer::can_archive_initialized_mirror()` 严格规定，任何第三方业务与框架类的 `<clinit>` 均不会在组装期归档为已初始化态[[8]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/cds/aotClassInitializer.cpp)。只有 JDK 自身带 `@AOTSafeClassInitializer` 注解的模块镜像内类、`HeapShared::_run_time_special_subgraph` 直达的基础类及 VM 生成的无业务代码 Lambda 隐藏类才会保存已初始化 `Class` 镜像；含运行环境依赖的 JDK 类则标记 `is_runtime_setup_required()` 延后至字节码可执行后运行轻量补丁方法。标准 Java「类静态块在生产首次主动使用时执行」的语义由此零破坏。

### 2.3 JEP 515 `TrainingData` 对象图与分层编译跃迁状态机

冷启动提速后，弹性扩容的下一瓶颈转向 TTFP（达到稳态 P99 延迟的时间）。JEP 515 在 `src/hotspot/share/oops/trainingData.hpp` 中定义了三元训练模型，并经 `OffsetCompactHashtable` 紧凑序列化进 `AOTCache`[[13]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/oops/trainingData.hpp)：
- **`KlassTrainingData`**：绑定 `InstanceKlass`，通过 `_comp_deps` 反向追踪等待本类完成 `<clinit>` 的编译任务。
- **`MethodTrainingData`**：绑定 `Method*`，保存最高编译等级 `_highest_top_level`、调用与回边计数（`_invocation_count`/`_backedge_count`），以及核心快照 `_final_counters`（`MethodCounters*`）与 `_final_profile`（完整 `MethodData*` 分支与接收者类型槽）。
- **`CompileTrainingData`**：绑定顶层编译事件，保存依赖类表 `_init_deps`、原子计数器 `_init_deps_left` 以及 `ciRecords` 记忆化查询表（消除 `InlineSmallCode` 等非交换启发式因编译顺序变动导致的内联漂移）。

生产期默认开启 `AOTReplayTraining = true`，`src/hotspot/share/compiler/compilationPolicy.cpp` 的 `trained_transition()` 将有记录的方法导入四路调度[[14]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/compiler/compilationPolicy.cpp)：

```cpp
// src/hotspot/share/compiler/compilationPolicy.cpp:1092-1117 (OpenJDK 27)
CompileTrainingData* ctd = mtd->last_toplevel_compile(CompLevel_full_optimization);
if (SkipTier2IfPossible && ctd->init_deps_left_acquire() == 0) {
  if (method->method_data() == nullptr) {
    create_mdo(method, THREAD);
  }
  return CompLevel_full_optimization;
}
return CompLevel_limited_profile;
```

1. **热点跨级冲刺（`0 → 4` 或 `0 → 2 → 4`）**：训练期达 Tier 4 且具 `_final_profile` 的热点方法，在所有依赖类已初始化（`_init_deps_left == 0`）且启用 `-XX:+SkipTier2IfPossible` 时直接挂载归档 `MethodData` 跃入 C2，绕过 Tier 3 重型插桩；否则暂留轻量的 Tier 2，待依赖类初始化后经 `TrainingReplayQueue` 异步将 `_init_deps_left` 归零立即晋升。开启实验参数 `-XX:+AOTCompileEagerly` 更可在类初始化瞬间预提交 C2 队列。
2. **温方法防过编译**：仅进过 Tier 2/3 的启动期方法由 `should_delay_standard_transition()` 在运行时计数超过训练历史值前压在 Tier 2，避免挤占 C2 队列。
3. **纯内联方法免顶层编译**：`mtd->only_inlined()` 为真时停留在 `CompLevel_none`，节省 CodeCache。
4. **生产分布漂移自愈**：若线上新多态类型触发逆优化回退 Tier 0，`deopt && !is_method_profiled(method)` 自动将其送入 Tier 3 重采生产真实分布再编 C2，守住 HotSpot 投机优化的自适应能力。

![方法剖析回放使热点方法跳过采样直达四级编译](assets/04-aot-cache-cds-leyden/fig-05.svg)

---

## 第 3 章 · 成本：归档体积、ASLR 写时复制损耗与六重一致性门禁

### 3.1 启动收益、预热降幅与容器镜像增量的量化核算

汇总官方 JEP 实测与 Spring 官方数据，可将体积密度与加速回报对齐至同一标尺：

| 评测对象与来源 | 无缓存基线 | 启用缓存后 | 降幅 / 倍率 | 缓存体积与密度 |
|---|---|---|---|---|
| JEP 483 `HelloStream`（JDK 23 vs JDK 24） | 0.031 s | 0.018 s | -41.94%（1.72×） | 11.4 MB |
| JEP 483 Spring PetClinic 3.2.0（约 21,000 类） | 4.486 s | 2.604 s | -41.95%（1.72×） | 130 MB（约 6.34 KB/类） |
| JEP 515 `HelloStreamWarmup`（无剖析 vs 含剖析） | 90 ms | 73 ms | -18.89%（1.23×） | 剖析仅增 +250 KB（+2.5%） |
| JEP 516 Spring PetClinic（分代 ZGC 流式堆） | ZGC 无缓存 | ZGC 流式 AOT | 约 -41% | 含 DFS 索引表，全 GC 通用 |
| Spring Boot 3.3 MVC + Tomcat（解压 CDS / +AOT） | 1.00× | 约 1.5× / 2.0× | 内存降 16% / 27% | 约 80–100 MB；Leyden 3×–4× |
| JEP 544（JDK 28 路线，2 核容器与 `javac`） | 无缓存 | 无码 / 含 AOT 码 | -50%–70% / -65%–80% | `javac` 首轮 -30% 扩至 -75% |

全量类加载链接归档与类数线性正比（约 6.34 KB/类），而叠加方法剖析仅增加 2.5% 边际体积。对 Kubernetes 宿主机而言，OCI 镜像层按节点一次拉取、多 Pod 与多轮重启复用；设镜像层新增体积 $`\Delta S`$、节点拉取带宽 $`B`$、单次冷启动节省 $`\Delta T_{\text{start}}`$，单节点时间盈亏平衡次数为：

$$
N_{\text{breakeven}} = \frac{\Delta S / B}{\Delta T_{\text{start}}}
$$

按常规参数 $`\Delta S = 115.0`$ MiB、$`B = 50.0`$ MiB/s、$`\Delta T_{\text{start}} = 2.45`$ s 计算，单节点额外拉取耗时 2.30 s，仅需启动 0.939 次即刻回本；按每节点每周 50 轮扩缩容摊薄，单次额外拉取成本仅 0.046 s。

![四类加载与缓存路线在启动预热与镜像成本上的量化对比](assets/04-aot-cache-cds-leyden/fig-06.svg)

### 3.2 ASLR 默认重定位对同机多进程 RSS 共享的隐蔽惩罚

同宿主机多个 Java 容器共享 `ro` 区物理内存存在两道前提：一是文件系统层映射同一只读 inode（共享底层 OCI 只读层，而非 `entrypoint` 拷贝至各自 `/tmp`）；二是映射后未触发写时复制。OpenJDK 27 默认 `-XX:ArchiveRelocationMode=1` 强制随机基址，使 `addr_delta != 0` 成立，而 `FileMapInfo::map_region()` 会据此关闭 `ro` 只读保护[[4]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/cds/filemap.cpp)：

```cpp
// src/hotspot/share/cds/filemap.cpp:1251-1257 (OpenJDK 27)
} else if (JvmtiExport::can_modify_any_class() || JvmtiExport::can_walk_any_space() ||
           Arguments::has_jfr_option()) {
  r->set_read_only(false);
} else if (addr_delta != 0) {
  r->set_read_only(false); // Need to patch the pointers
}
```

一旦 `ro` 以可写 `MAP_PRIVATE` 载入，`SharedDataRelocationTask` 修补内嵌指针时，所有含重定位指针的 4 KiB 页面都会因内核写时复制分裂为进程私有脏页，仅纯字节码与符号表片段保留共享；开启可改类 JVMTI Agent 或命令行 JFR 亦会产生同样效应。按 `calc/04.py` 测算同宿主机 8 个 21,000 类同镜像 JVM 实例（`rw` = 44.13 MiB、`ro` = 68.75 MiB，按 `ro` 35% 页面触脏、`rw` 90% 或固定基址 65% 触脏估算）的元数据总物理 RSS：

| 同宿主机 8 实例映射模式 | 跨进程共享页（MiB） | 单进程私有脏页（MiB） | 8 进程总 RSS（MiB） | 相对无共享节省 |
|---|---|---|---|---|
| 无共享（`-Xshare:off`） | 0.00 | 112.88 | 903.00 | 0.00%（基线） |
| 默认 ASLR（`ArchiveRelocationMode=1`） | 44.69 | 63.78 | 554.89 | -38.55%（省 348.11 MiB） |
| 固定基址（`ArchiveRelocationMode=0`，`delta==0`） | 84.19 | 28.68 | 313.64 | -65.27%（省 589.36 MiB） |

可见默认 ASLR 仍可省去 38.55% 元数据 RSS，但写时复制在 8 实例密度下多耗 241.24 MiB 物理内存。边缘节点或单机高密度微服务池在合规隔离前提下可灰度评估 `-XX:+UnlockDiagnosticVMOptions -XX:ArchiveRelocationMode=0`，单机低密度大容器场景保持默认 ASLR 更稳妥。

### 3.3 六重一致性校验门禁与静默降级陷阱

为防止环境漂移破坏类型不变量或踩踏内存，OpenJDK 27 在启动链路布设六道硬门禁：

1. **JVM 构建指纹**：`FileMapInfo::init_from_file()` 逐字节比对 `_jvm_ident[256]`、魔数与版本号；跨小补丁或换发行商即刻拒载[[4]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/cds/filemap.cpp)。
2. **对象头与压缩指针布局**：`FileMapHeader::validate()` 强校验 `ObjectAlignmentInBytes`、`CompactStrings`、`UseCompressedOops`、`UseCompactObjectHeaders`（JDK 27 默认 `true`）及字节码验证级别。若训练与生产堆跨 4 GiB（Unscaled vs ZeroBased）导致 `AOTCodeCache` 报 `incompatible CompressedOops::base()`，可在组装期加 `-XX:+AOTCompatibleOopCompression` 锁定兼容编码[[3]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/cds/aotMetaspace.cpp)。
3. **类路径与文件元数据**：`AOTClassLocation::check()` 逐项核对每个 JAR 的存在性、`st_size` 与 `st_mtime`；类路径上含 `.class` 的非空目录直接拒载；容忍生产 `-classpath` 末尾追加 JAR 或 `--module-path` 超集；并经 `find_lcp()` 自动执行「最长公共前缀替换」，允许整棵应用目录从构建路径 `/build/app/` 搬迁至生产路径 `/opt/app/`[[10]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/cds/aotClassLocation.cpp)。
4. **完整模块图等价性与隐式模块注入**：`Modules::ArchivedProperty::runtime_check()` 比对 `jdk.module.main`、`addexports`、`addmods`、`enable.native.access`、`addopens`、`addreads` 六项属性；`--limit-modules`、`--patch-module` 或自定义 `java.system.class.loader` 会直接禁用 FMG 与 `AOTClassLinking`[[16]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/classfile/modules.cpp)。更隐蔽的是 `arguments.cpp` 会自动往 `jdk.module.addmods` 追加三项隐式模块：`-XX:StartFlightRecording`/`FlightRecorderOptions` 注入 `jdk.jfr`，`-javaagent` 注入 `java.instrument`，远程 JMX 注入 `jdk.management.agent`。
5. **8 项 `MethodData` 布局参数**：开启 `AOTReplayTraining` 时强制核对 `TypeProfileLevel`、`TypeProfileArgsLimit`、`TypeProfileParmsLimit`、`TypeProfileWidth`、`BciProfileWidth`、`TypeProfileCasts`、`ProfileTraps` 与 `SpecTrapLimitExtraEntries`。
6. **CPU 特征细粒度隔离**：`AOTCodeCache::Config::verify_cpu_features()` 核对组装机与运行机 CPU 指令集特征；不兼容时仅安全禁用 `ac` 区代码缓存并打印缺失特征，完好保留 `rw`/`ro`/`hp` 四表预链接与方法剖析，彻底避免 `SIGILL`[[15]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/code/aotCodeCache.cpp)。

在默认 `-XX:AOTMode=auto` 下，前五道门禁失配只会打印一行日志并静默退回无缓存启动，极易长期潜伏；JDK 27 新增的 `-XX:AOTMode=required` 应作为 CI 冒烟与预发环境的标配门禁，将静默性能退化转化为发布期硬失败。

![六重一致性门禁锁定构建期与生产期的运行环境等价](assets/04-aot-cache-cds-leyden/fig-07.svg)

---

## 第 4 章 · 演进：从 AppCDS 到 JDK 28 JEP 544，以及生产架构选型

### 4.1 开放世界渐进前移与封闭世界静态编译的取舍

Java 启动优化沿两条路线演进：GraalVM Native Image 走「封闭世界静态编译」，在构建期裁减动态能力换取几十毫秒冷启动；OpenJDK 则沿 CDS → AppCDS（JEP 310）→ 动态 CDS（JEP 350）→ 预加载预链接（JEP 483）→ 单命令与剖析（JEP 514/515）→ 跨 GC 流式堆（JEP 516）→ AOT 机器码（JEP 544）走「开放世界渐进式计算前移」。

| 对比维度 | GraalVM Native Image（封闭世界） | JDK 27 AOT Cache + Leyden（开放世界） |
|---|---|---|
| 动态语义与生态 | 反射、代理与资源需声明配置；动态库改造成本高 | 100% 兼容标准 JVM；业务 `<clinit>` 延至生产触发 |
| 冷启动耗时 | 几十毫秒（契合零缩容 FaaS 与短命 CLI） | 秒级以内至 2–3 s（较基线降 42%–70%；JEP 544 达 65%–80%） |
| 峰值吞吐与 GC | 缺运行期投机优化；GC 能力弱于分代 ZGC/G1 | 完整保留 C2 自适应优化与分代 ZGC（JEP 516） |
| 构建与产物成本 | 编译数分钟、峰值内存数 GiB 至十几 GiB | 单命令秒级成型；镜像层新增约 80–150 MB |

面向 JDK 28 的 JEP 544 将把业务热点方法 `nmethod` 本地码连同逆优化点一并存入 `ac` 区：官方 2 核容器基准显示，无应用代码缓存已将启动降 50%–70%，叠加应用 AOT 码后降幅扩至 65%–80%，`javac` 首轮 50 文件编译耗时降幅由 -30% 跃升至 -75%[[23]](https://openjdk.org/jeps/544)。

### 4.2 容器打包规范与两大训练流派选型

落地 JDK 27 AOT Cache 的第一项前置条件是告别嵌套 Fat JAR，改用扁平固定顺序类路径：Spring Boot 3.3+ 通过 `java -Djarmode=tools -jar app.jar extract` 解包并配合 `-Dspring.context.exit=onRefresh` 早退，官方在 Spring MVC + Tomcat 上测得解包加 CDS 提速约 1.5×、内存降 16%，叠加 Spring AOT 达约 2.0×、内存降 27%，进入 Project Leyden 可达 3×–4×[[25]](https://spring.io/blog/2024/08/29/spring-boot-cds-support-and-project-leyden-anticipation/)；Quarkus 则推出 `-Dquarkus.package.jar.type=aot-jar` 交还类加载权给内置加载器，消除 `unreg` 类拦截。

第二项架构决策是根据业务多态复杂度选择训练流派：
- **CI 构建期单命令训练（覆盖多数常规微服务）**：在锁定同 Digest JDK 27 基础镜像的多阶段 Dockerfile 中，完成 JAR 解包后执行 `-XX:AOTCacheOutput=app.aot`（配 `onRefresh` 或 30 s 合成探活），产物与镜像原子绑定、审计与回滚零额外依赖。
- **金丝雀真实流量长时训练（Netflix 生产实践）**：2026 年 9 月 Inside Java Podcast #70 中，Netflix 团队与 John Rose 披露了超大规模集群的实战方案——对承载全球流量与跨 AWS 区域容灾切流的大型服务，先在金丝雀实例承接真实线上流量训练 10 小时以上至 C2 稳态收敛，再导出缓存经 S3 分发给同版本扩容节点[[24]](https://inside.java/2026/09/17/podcast-070/)。该模式将 JEP 515/544 剖析命中率拉满，同时要求配套最低公分母 CPU 基线管控与 S3 缓存版本校验机制。

![生产服务按容器形态与观测栈选择预热归档的决策树](assets/04-aot-cache-cds-leyden/fig-08.svg)

---

## 第 5 章 · 典型故障与公开事故：异构指令集崩溃、模块图漂移与构建期训练陷阱

### 5.1 【公开事故】Adoptium / XDEV Software（JDK-8388703）：AVX-512 节点训练 AOT Cache 致异构 CPU 在 `~AdapterBlob` 触发 `SIGILL`

- **事故现象**：2026 年 7 月，XDEV Software 在 Eclipse Temurin `25.0.3+9-LTS`（Linux x64 / Alpine）Spring Boot CI 流水线启用 AOT Cache 后提交了 `adoptium/adoptium-support#1507`（上游 `JDK-8388703`）[[26]](https://github.com/adoptium/adoptium-support/issues/1507)[[27]](https://github.com/openjdk/jdk25u-dev/pull/677)。即便生产启动使用容错模式 `-XX:AOTMode=auto`，镜像调度到部分 Runner 或物理节点后仍未降级，而是在启动 0.125 s 时直接抛出 `SIGILL (0x4)` 非法指令信号终止，崩溃帧稳定指向 `v ~AdapterBlob`。
- **源码根因**：JDK 25.0.3 在开启 AOT Cache 时默认打开 `AOTAdapterCaching`，把 `i2c2i` 适配器汇编写入 `ac` 区。当构建节点落在支持 AVX-512 的 AMD Zen 4/Zen 5（报告人实测构建机为 Ryzen 9700X / Zen 5，复现步骤标注 Zen 4+，以及开启 QEMU SVE 的 ARM64 构建机）时，适配器内嵌了扩展向量指令；而 JDK 25 仅比对基础 CPU 架构，缺失细粒度 CPU 特征校验。镜像调度至仅支持 AVX2 的 Zen 2（Ryzen 3700X）宿主机后，JVM 直接跳转执行含 AVX-512 指令的 `AdapterBlob` 触发硬件 `SIGILL`。
- **止血与 JDK 27 根治**：OpenJDK 在 `openjdk/jdk25u-dev#677`（JDK 25.0.5）中将 JDK 25 的 `AOTAdapterCaching` 默认置 `false` 止血；而 OpenJDK 27 经 `JDK-8377507` 在 `aotCodeCache.cpp:481-519` 落地完整的 `AOTCodeCache::Config::verify_cpu_features()`，逐位比对 CPU 特性位图，不兼容时安全关闭 `ac` 区并打印缺失指令集名，保住其余四区加速且杜绝 `SIGILL`。跨代混部机群宜在最低公分母 CPU 上构建或于 x64 训练期显式约束 `-XX:UseAVX=2`。

### 5.2 【公开事故】Quarkus（#54876）：运行时挂载 `StartFlightRecording` 隐式注入 `jdk.jfr` 击穿模块图致启动退化 4.45 倍

- **事故现象**：2026 年 6 月，Quarkus 3.35.4 + Temurin JDK 25.0.2 基准测试曝出 `quarkusio/quarkus#54876`[[28]](https://github.com/quarkusio/quarkus/issues/54876)：挂好 `app.aot` 的服务正常仅需 0.552 s 启动就绪；但向命令行追加标准剖析标志 `-XX:StartFlightRecording=filename=recording.jfr,dumponexit=true` 后，进程无报错启动，耗时却暴退至 2.457 s（净增 1.905 s，+345.11%，慢 4.45×）。
- **源码根因**：`arguments.cpp:1583-1587` 遇到 `StartFlightRecording` 时在后台把 `jdk.jfr` 隐式写入 `jdk.module.addmods`。启动校验阶段，`Modules::ArchivedProperty::runtime_check()` 检出 `jdk.jfr` 在运行期存在而构建期为空，随即调用 `stop_using_optimized_module_handling()` 关闭 FMG，连带导致依赖 FMG 的整份 `app.aot`（乃至兜底的默认 `classes.jsa`）全量拒载。此外，即便在 Quarkus 插件中加入 `additional-recording-args=--add-modules=jdk.jfr`，因仅传给 `record` 而漏传 `create` 组装进程，失配仍会复现。
- **工程防线**：常驻开启 JFR、`-javaagent`（`java.instrument`）或远程 JMX（`jdk.management.agent`）的服务，需在单命令 `-XX:AOTCacheOutput`（或两阶段 `record` + `create`）中对称声明 `--add-modules=...`；临时排障不在启动参数加 `StartFlightRecording`，改由就绪后执行 `jcmd <pid> JFR.start` 动态启动。

### 5.3 【公开事故】Spring Boot / Buildpacks（#41348）与 Quarkus Jib（#38057）：构建期训练副作用直连数据库与镜像时间戳失配

- **训练期连库失败（`spring-projects/spring-boot#41348`，2024）**：Spring Boot 3.3.1 + Paketo Buildpacks 同时开启 `BP_SPRING_AOT_ENABLED=true` 与 `BP_JVM_CDS_ENABLED=true` 构建含 Flyway 依赖的镜像时，在 CDS 训练期报错 `BeanCreationException: flywayInitializer: Connection to localhost:5432 refused (SQL State: 08001)`[[29]](https://github.com/spring-projects/spring-boot/issues/41348)。由于 Spring AOT 已在编译期把 Flyway Bean 条件逻辑固化进生成的 AOT 引导类，训练期传 `-Dspring.flyway.enabled=false` 仍被绕过。
- **Jib 改写时间戳拒载（`quarkusio/quarkus#38057`，2024）**：使用 `quarkus-container-image-jib` 在构建中先生成 `app-cds.jsa`，再由 `JibProcessor` 把 JAR 打入 OCI 镜像层；Jib 归一化文件 `mtime` 后，运行期 `AOTClassLocation::check()` 核验 `st.st_mtime` 不匹配，打印 `timestamp has changed` 拒载整份归档[[30]](https://github.com/quarkusio/quarkus/issues/38057)。
- **工程防线**：构建期训练对 DB 迁移、MQ 消费与定时任务保留运行期可控旁路（如自定义 `FlywayMigrationStrategy` 检查训练属性，或在 Testcontainers 受控环境中训练）；且 `app.aot` 生成置于全部 JAR 落地锁定 `mtime`/`size` 之后，跨阶段复制统一用 `COPY --from=builder` 原样保留元数据。

![三起公开事故的失效触发链与生产止血边界对照](assets/04-aot-cache-cds-leyden/fig-09.svg)

### 5.4 【示意】20,000 类微服务 40 Pod 突发扩容的镜像体积、冷启动与预热算例

以下为按机制构造的示意场景，数字为算例（全部计算由 `calc/04.py` 复算核验，不对应特定公司线上数据）。

设某 20,000 类核心交易微服务运行在 2 vCPU Pod 中，基础 OCI 镜像 280.0 MiB；晚高峰在 10 台宿主机上同步扩容 40 个 Pod（4 Pod/节点），节点拉取带宽 50.0 MiB/s，每节点每周经历 50 轮扩缩容或发布冷启动：

| 方案 | 镜像总体积（增量） | 单节点额外拉取（50 轮摊薄） | 单 Pod 冷启动（降幅） | 单 Pod 达峰 TTFP（降幅） | 40 Pod 扩容总 CPU（降幅） |
|---|---|---|---|---|---|
| `-Xshare:off`（基线） | 280.0 MiB（+0.0%） | +0.00 s（0.000 s） | 4.80 s（0.0%） | 42.80 s（0.0%） | 2,008.0 核·秒（0.0%） |
| 默认 JDK CDS | 280.0 MiB（+0.0%） | +0.00 s（0.000 s） | 4.10 s（-14.6%） | 40.10 s（-6.3%） | 1,884.0 核·秒（-6.2%） |
| 动态 AppCDS | 362.0 MiB（+29.3%） | +1.64 s（0.033 s） | 3.15 s（-34.4%） | 36.15 s（-15.5%） | 1,696.0 核·秒（-15.5%） |
| JDK 27 AOT Cache | 395.0 MiB（+41.1%） | +2.30 s（0.046 s） | 2.35 s（-51.0%） | 18.35 s（-57.1%） | 884.0 核·秒（-56.0%） |

1. **默认 CDS 只切及标准库**：冷启动仅省 0.70 s（-14.6%），TTFP 几乎原地踏步（-6.3%）。
2. **动态 AppCDS 缓解冷启却治不了预热**：冷启动压至 3.15 s（-34.4%），但首波请求仍在 Tier 3 采样与 C2 排队中消耗 33.0 s，40 Pod 仍耗 1,696.0 核·秒 CPU。
3. **JDK 27 AOT Cache 拉开预热与 CPU 代差**：冷启动降至 2.35 s（-51.0%），预热由 38.0 s 缩至 16.0 s，TTFP 压至 18.35 s（-57.1%），40 Pod 扩容直接少烧 1,124.0 核·秒 CPU（-56.0%）；即便在 10 台零缓存冷节点首次拉取 115.0 MiB 增量层（2.30 s），也在每节点首个 Pod 冷启动省下 2.45 s 时即刻净赚回本（0.939 次启动/节点）。

---

## 第 6 章 · Runbook：生产落地 AOT Cache 与 CDS 归档的 12 项量化检查清单

- [ ] **禁止混用新旧 CDS/AOT 标志**：审计启动脚本与 `jcmd <pid> VM.flags`，仅保留 `-XX:AOTCache`/`AOTCacheOutput`/`AOTMode`，清除 `-Xshare:*`、`SharedArchiveFile`、`ArchiveClassesAtExit`，避免 `CDSConfig::check_aot_flags()` 报错中断。
- [ ] **CI 冒烟与预发强制 `-XX:AOTMode=required`**：容器验收时附加 `-XX:AOTMode=required -Xlog:aot=info`，核验退出码为 0 且无 `AOT cache is disabled`，把静默降级拦在上线前。
- [ ] **验证扁平解包布局与零非空目录**：确认采用 Spring `extract` 或 Quarkus `aot-jar` 而非 Fat JAR；`-Xlog:class+path=info` 核验各项 `ok` 且 `unreg` 类占比低于应用总类数 10%。
- [ ] **锁定基础镜像 Digest 与 JAR `mtime`/`size`**：训练与生产镜像锁定同 SHA256 Digest JDK 27，在 JAR 落盘后最后生成 `app.aot`，用 `stat -c '%Y %s %n'` 核对一致，杜绝 `timestamp has changed`。
- [ ] **对齐对象头、压缩指针与 GC 归档模式**：核对训练与生产的 `-Xmx`、`ObjectAlignmentInBytes`、`UseCompactObjectHeaders`、`UseCompressedOops` 与 GC；ZGC 或 `> 31 GiB` 堆确认流式堆模式；跨 4 GiB 压缩指针编码模式时组装期加 `-XX:+UnlockDiagnosticVMOptions -XX:+AOTCompatibleOopCompression`。
- [ ] **审计显式与隐式模块属性**：检查 `--add-modules`/`--add-opens`/`-XX:StartFlightRecording`/`-javaagent`/JMX；常驻模块在训练与组装期对称显式传入（如 `--add-modules=jdk.jfr`），临时采样统一走 `jcmd <pid> JFR.start`，且无 `--patch-module` 或自定义 `java.system.class.loader`。
- [ ] **核查异构 CPU 指令集与 `ac` 区命中状态**：在最低配机型跑 `-Xlog:aot+codecache+init=info` 确认无 `cpu features are incompatible`；AVX-512/AVX2 混部机群于最低公分母 CPU 构建或训练期加 `-XX:UseAVX=2`；遗留 JDK 25 `< 25.0.5` 节点加 `-XX:+UnlockDiagnosticVMOptions -XX:-AOTAdapterCaching`。
- [ ] **隔离训练期外部副作用与组装内存配额**：确认训练 Profile 旁路 DB 迁移、MQ 消费与定时任务防 SQL State `08001`；组装子进程内存调优统一通过 `JDK_AOT_VM_OPTIONS` 注入。
- [ ] **量化检查类覆盖率与剖析覆盖度**：用 `-Xlog:aot+map=info:file=aot.map` 与 `-Xlog:aot+training+data=info` 确认核心业务包进入 `app` 表且主入口具备 `MethodTrainingData`；仅 `onRefresh` 缺热点剖析时补充 30–60 s 合成请求再优雅退出。
- [ ] **验证最小规格 Pod 的 `hp` 堆装载裕量**：含 `AOTClassLinking` 时堆过小会经 `on_heap_region_loading_error()` 直接退出 JVM，确认最小 Pod `-Xmx` 至少达到 `hp` 体积 8 倍并完成实测。
- [ ] **评估同机高密度部署下的 ASLR 脏页占比**：单机 ≥ 6 个同镜像容器执行 `pmap -x <pid> | grep '\.aot'` 确认共享同一只读镜像 inode；内存吃紧且安全隔离可控时，A/B 评估 `-XX:+UnlockDiagnosticVMOptions -XX:ArchiveRelocationMode=0` 的 RSS 回收效果（8 实例可再省约 241 MiB）。
- [ ] **建立灰度冷启动、TTFP 与逆优化率监控**：同步跟踪就绪耗时（目标 -35%–55%）、前 1,000 请求 P99 达峰时间（目标 -40%–60%）及 JFR `Deoptimization` 速率；逆优化偏高时升级为真实流量回放或金丝雀定时训练。

---

## 延伸阅读

- **本书相邻篇**：
  - [JVM-01｜对象、类与字节码容器｜oop-klass 二分模型、64 位对象头与 Compact Object Headers（Lilliput）](./01-oop-klass-compact-headers.md)：详解 JDK 27 默认 8 B 紧凑头与 CompressedOops 32 GiB 边界。
  - [JVM-02｜对象、类与字节码容器｜Class 文件格式、双亲委派类加载、Metaspace 与类卸载](./02-classfile-classloader-metaspace.md)：剖析 `ClassFileParser` 与 `SystemDictionary` 加载细节。
  - [JVM-06｜解释执行与分层 JIT｜分层编译五级状态机、MethodData 剖析与 CodeCache 治理](./06-tiered-compilation-c1-profiling.md)：衔接 `MethodData` 剖析槽位布局与分层状态机。
  - [JVM-16｜内存布局、Safepoint 与垃圾回收｜分代 ZGC：染色指针、读/写屏障自愈与亚毫秒停顿边界](./16-generational-zgc-colored-pointers.md)：解释 ZGC 染色指针驱动 JEP 516 流式堆的底层原因。
- **兄弟书跨语言对照**：[Go 源码长卷](https://zyaochen.github.io/go-source-scroll/)（静态单一二进制冷启动）、[Python 源码长卷](https://zyaochen.github.io/python-source-scroll/)（`.pyc` 与 PEP 659 特化预热）、[SRE-Runtime](https://zyaochen.github.io/sre-runtime/) 与 [SRE-System](https://zyaochen.github.io/sre-system/)。

---

## 参考文献

[1] OpenJDK. `src/hotspot/share/cds/cds_globals.hpp` (OpenJDK 27 `jdk-27.0.1.1-ga`, 2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/cds/cds_globals.hpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/cds/cds_globals.hpp)

[2] OpenJDK. `src/hotspot/share/cds/cdsConfig.cpp` (OpenJDK 27 `jdk-27.0.1.1-ga`, 2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/cds/cdsConfig.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/cds/cdsConfig.cpp)

[3] OpenJDK. `src/hotspot/share/cds/aotMetaspace.cpp` (OpenJDK 27 `jdk-27.0.1.1-ga`, 2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/cds/aotMetaspace.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/cds/aotMetaspace.cpp)

[4] OpenJDK. `src/hotspot/share/cds/filemap.cpp` (OpenJDK 27 `jdk-27.0.1.1-ga`, 2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/cds/filemap.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/cds/filemap.cpp)

[5] OpenJDK. `src/hotspot/share/cds/archiveBuilder.cpp` (OpenJDK 27 `jdk-27.0.1.1-ga`, 2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/cds/archiveBuilder.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/cds/archiveBuilder.cpp)

[6] OpenJDK. `src/hotspot/share/cds/aotClassLinker.cpp` (OpenJDK 27 `jdk-27.0.1.1-ga`, 2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/cds/aotClassLinker.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/cds/aotClassLinker.cpp)

[7] OpenJDK. `src/hotspot/share/cds/aotLinkedClassBulkLoader.cpp` (OpenJDK 27 `jdk-27.0.1.1-ga`, 2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/cds/aotLinkedClassBulkLoader.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/cds/aotLinkedClassBulkLoader.cpp)

[8] OpenJDK. `src/hotspot/share/cds/aotClassInitializer.cpp` (OpenJDK 27 `jdk-27.0.1.1-ga`, 2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/cds/aotClassInitializer.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/cds/aotClassInitializer.cpp)

[9] OpenJDK. `src/hotspot/share/cds/aotConstantPoolResolver.cpp` (OpenJDK 27 `jdk-27.0.1.1-ga`, 2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/cds/aotConstantPoolResolver.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/cds/aotConstantPoolResolver.cpp)

[10] OpenJDK. `src/hotspot/share/cds/aotClassLocation.cpp` (OpenJDK 27 `jdk-27.0.1.1-ga`, 2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/cds/aotClassLocation.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/cds/aotClassLocation.cpp)

[11] OpenJDK. `src/hotspot/share/cds/aotStreamedHeapLoader.cpp` (OpenJDK 27 `jdk-27.0.1.1-ga`, 2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/cds/aotStreamedHeapLoader.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/cds/aotStreamedHeapLoader.cpp)

[12] OpenJDK. `src/hotspot/share/cds/heapShared.cpp` (OpenJDK 27 `jdk-27.0.1.1-ga`, 2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/cds/heapShared.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/cds/heapShared.cpp)

[13] OpenJDK. `src/hotspot/share/oops/trainingData.hpp` (OpenJDK 27 `jdk-27.0.1.1-ga`, 2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/oops/trainingData.hpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/oops/trainingData.hpp)

[14] OpenJDK. `src/hotspot/share/compiler/compilationPolicy.cpp` (OpenJDK 27 `jdk-27.0.1.1-ga`, 2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/compiler/compilationPolicy.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/compiler/compilationPolicy.cpp)

[15] OpenJDK. `src/hotspot/share/code/aotCodeCache.cpp` (OpenJDK 27 `jdk-27.0.1.1-ga`, 2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/code/aotCodeCache.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/code/aotCodeCache.cpp)

[16] OpenJDK. `src/hotspot/share/classfile/modules.cpp` (OpenJDK 27 `jdk-27.0.1.1-ga`, 2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/classfile/modules.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/classfile/modules.cpp)

[17] Ioi Lam / OpenJDK. JEP 310: Application Class-Data Sharing (2018) [https://openjdk.org/jeps/310](https://openjdk.org/jeps/310)

[18] Calvin Cheung, Jiangli Zhou, Ioi Lam / OpenJDK. JEP 350: Dynamic CDS Archives (2019) [https://openjdk.org/jeps/350](https://openjdk.org/jeps/350)

[19] Ioi Lam, Dan Heidinga, John Rose / OpenJDK. JEP 483: Ahead-of-Time Class Loading & Linking (2025) [https://openjdk.org/jeps/483](https://openjdk.org/jeps/483)

[20] John Rose / OpenJDK. JEP 514: Ahead-of-Time Command-Line Ergonomics (2025) [https://openjdk.org/jeps/514](https://openjdk.org/jeps/514)

[21] Igor Veresov, John Rose / OpenJDK. JEP 515: Ahead-of-Time Method Profiling (2025) [https://openjdk.org/jeps/515](https://openjdk.org/jeps/515)

[22] Erik Österlund / OpenJDK. JEP 516: Ahead-of-Time Object Caching with Any GC (2026) [https://openjdk.org/jeps/516](https://openjdk.org/jeps/516)

[23] John Rose / OpenJDK. JEP 544: Ahead-of-Time Code Compilation (2026) [https://openjdk.org/jeps/544](https://openjdk.org/jeps/544)

[24] Nicolai Parlog, Martin Chalupa, John Rose / Inside Java. Episode 70: AOT Caching - Netflix' Practice vs OpenJDK's Theory (2026) [https://inside.java/2026/09/17/podcast-070/](https://inside.java/2026/09/17/podcast-070/)

[25] Sébastien Deleuze / Spring. Spring Boot CDS support and Project Leyden anticipation (2024) [https://spring.io/blog/2024/08/29/spring-boot-cds-support-and-project-leyden-anticipation/](https://spring.io/blog/2024/08/29/spring-boot-cds-support-and-project-leyden-anticipation/)

[26] Eclipse Adoptium / XDEV Software. Issue #1507: Launching with AOT cache fatally crashes with SIGILL (0x4) depending on available CPU instructions (2026) [https://github.com/adoptium/adoptium-support/issues/1507](https://github.com/adoptium/adoptium-support/issues/1507)

[27] OpenJDK (`jdk25u-dev`). PR #677 (JDK-8388703): Launching with AOT cache fatally crashes with SIGILL (0x4) depending on available CPU instructions (2026) [https://github.com/openjdk/jdk25u-dev/pull/677](https://github.com/openjdk/jdk25u-dev/pull/677)

[28] Quarkus. Issue #54876: Flight Recording invalidates Leyden AOT cache at runtime (2026) [https://github.com/quarkusio/quarkus/issues/54876](https://github.com/quarkusio/quarkus/issues/54876)

[29] Spring Boot. Issue #41348: Build of OCI image fails with both AOT and CDS when Flyway used (2024) [https://github.com/spring-projects/spring-boot/issues/41348](https://github.com/spring-projects/spring-boot/issues/41348)

[30] Quarkus. Issue #38057: AppCDS Archive Generation with quarkus-container-image-jib causes a timestamp mismatch (2024) [https://github.com/quarkusio/quarkus/issues/38057](https://github.com/quarkusio/quarkus/issues/38057)

---

上一篇：[JVM-03｜对象、类与字节码容器｜String 压缩编码、StringTable 驻留与 HashMap/ConcurrentHashMap 内核](./03-string-compact-arrays-collections.md) · [目录](./README.md) · 下一篇：[JVM-05｜解释执行与分层 JIT｜模板解释器、栈帧布局、方法调用分派与 invokedynamic](./05-template-interpreter-bytecode-dispatch.md)
