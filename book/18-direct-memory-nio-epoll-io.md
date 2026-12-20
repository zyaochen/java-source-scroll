# JVM-18｜堆外内存、I/O 与跨语言边界｜DirectByteBuffer、Cleaner 回收、NIO Selector/epoll 与堆外泄漏治理

> **一句话**：堆外内存把数据移出 Java 堆的移动复制循环，却把释放寿命绑定在 GC 引用处理与内核映射生命周期上——OpenJDK 27（`jdk-27.0.1.1-ga`）移除 `jdk.internal.ref.Cleaner`，将 `DirectByteBuffer` 迁至独立 `java.nio.BufferCleaner` 协作队列，把 Socket 流临时直接缓存封顶至 128 KiB，并以 JEP 454 `FileChannel.map(..., Arena)` 补齐确定性解除映射；看清 `Bits.reserveMemory`、`DisableExplicitGC`、Netty 池化与 Linux `epoll`/`sendfile` 的联动边界，决定了高吞吐服务能否避开堆外 OOM、容器 OOM Kill 与事件循环 100% CPU 空转。
>
> 🎯 **这篇文档解决什么问题**：基于 OpenJDK 27（`jdk-27.0.1.1-ga`）一手源码、Linux 系统调用语义与 `calc/18.py` 复算模型，拆解 `DirectByteBuffer` 堆壳与 `os::malloc(mtOther)` 双空间结构、`BufferCleaner` 与 `Bits.reserveMemory` 的 511 ms 慢路径协同、`MappedByteBuffer` 虚拟地址与 Page Cache 限制、Netty `PooledByteBufAllocator` 显式引用计数池化、NIO `Selector` 与 Linux `epoll` 空轮询演进、`FileChannel.transferTo`（`sendfile`）零拷贝成本，以及三起公开事故、一例 16 GiB 容器模型与 12 条 Runbook。
>
> 使用方式：全文沿结构、时序、成本、演进四维展开，所有常量、源码路径、默认 Flag 与算例均核对 OpenJDK 27 源码与 `calc/18.py`；文中公开资料核对于 2026 年 12 月。

## 导读 · 先给结论

- **结论 1（OpenJDK 27 移除 `jdk.internal.ref.Cleaner`，`DirectByteBuffer` 迁至 `BufferCleaner`）**：经 JDK-8344332[[18]](https://github.com/openjdk/jdk/pull/25289) 与 JDK-8361426[[19]](https://github.com/openjdk/jdk/pull/26141)，直接缓冲区改由 `java.nio.BufferCleaner`[[3]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/nio/BufferCleaner.java)（4,096 槽位 `CleanerList` + 专属 `ReferenceQueue` + `InnocuousThread`[[20]](https://github.com/openjdk/jdk/pull/26665)）清理，配额触顶时允许分配线程调 `tryCleaning()` 协作释放。
- **结论 2（`-XX:+DisableExplicitGC` 叠加高杠杆堆外分配会锁死配额）**：OpenJDK 27 紧凑头下，64 KiB `DirectByteBuffer` 仅占 128 B 堆壳（512 倍杠杆）。200 MiB/s 分配且 5% 晋升时，102.4 s 填满 1 GiB 限额，4 GiB 老年代仅占 2.0 MiB（0.0488%）；开启 `-XX:+DisableExplicitGC` 会使 `JVM_GC`[[15]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/prims/jvm.cpp) 跳过 `Bits.reserveMemory`[[2]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/nio/Bits.java) 的 `System.gc()`，511 ms 后抛 OOM。
- **结论 3（默认堆外限额等同 `-Xmx` 且按容量校验，容器与页对齐易越界）**：未显式传参时，`VM.saveProperties`[[12]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/jdk/internal/misc/VM.java) 令限额等于 `maxMemory()`。16 GiB 容器配 `-Xmx8g` 时限额比物理余量（6,592 MiB）多 1,600 MiB；叠加无上限 `Util$BufferCache`（2,048 MiB），RSS 达 16,632 MiB 遭 OOM Kill。`-XX:+PageAlignDirectMemory` 下 4 KiB 块原生占用达限额的 2.00 倍。
- **结论 4（`transferTo` 消除 CPU 拷贝，FFM `Arena` 补齐确定性 `munmap`）**：传输 1 GiB 文件时，传统 `read`/`write` 耗 32,768 次调用与 4.0 GiB 总线流量；Linux `sendfile(2)`[[30]](https://man7.org/linux/man-pages/man2/sendfile.2.html) 驱动的 `FileChannel.transferTo`[[7]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/nio/channels/FileChannel.java) 实现 0 CPU 拷贝（单次上限 2,147,479,552 B）；随机文件映射由 JEP 454[[17]](https://openjdk.org/jeps/454) `FileChannel.map(..., Arena)` 突破 2 GiB 墙并支持 `Arena.close()` 即刻卸载。
- **结论 5（Linux `epoll` 零掩码与 NIO 空轮询同源于 `EPOLLERR`/`EPOLLHUP` 唤醒）**：`epoll(7)`[[29]](https://man7.org/linux/man-pages/man7/epoll.7.html) 对掩码为 0 的 fd 仍上报错误与挂断。2026 年 Netty 4.2.x CVE-2026-42577[[26]](https://github.com/netty/netty/security/advisories/GHSA-rwm7-x88c-3g2p) 因半关闭接 `RST` 留存零掩码 fd 致 100% CPU 空转，PR `#16689`[[27]](https://github.com/netty/netty/pull/16689) 改调 `EPOLL_CTL_DEL`；历史 NIO 空轮询曾在 Netty `#11125`[[28]](https://github.com/netty/netty/issues/11125) 触发 512,000 次/秒空返。

下文按结构、时序、成本、演进四维展开：先解剖 `DirectByteBuffer`、`BufferCleaner`、`MappedByteBuffer` 与 `Selector` 的双空间结构；再追踪 `Bits.reserveMemory`、引用队列协作、Netty 池化与 `epoll` 事件流转；随后以 `calc/18.py` 量化拷贝总线、页对齐膨胀、VMA 上限与 16 GiB 容器边界；最后梳理 JDK 演进、三起公开事故与 12 条 Runbook。

![JVM 堆外与 I/O 演进：从 GC 托底走向确定性释放](assets/18-direct-memory-nio-epoll-io/fig-01.svg)

| 章节 | 回答的线上问题 | 核心机制 | 首选工具 |
|---|---|---|---|
| 第 1 章 | `DirectByteBuffer` 与 `MappedByteBuffer` 双空间如何排布，NMT 记在哪一类 | `Buffer.address`、`Deallocator` record、`CleanerList`、`os::malloc(mtOther)` | `jcmd VM.native_memory` / JMX `BufferPool` |
| 第 2 章 | 堆外触顶如何协作清理，禁用显式 GC 为何锁死，Netty 如何脱离 GC 周期 | `Bits.reserveMemory`、`RESERVE_GC_EPOCH`、`tryCleaning()`、`PoolArena` | `-Xlog:gc*` / JFR `SystemGC` / Netty 泄漏检测 |
| 第 3 章 | 四条 I/O 路径带宽差多大，页对齐与容器默认限额为何击穿 RSS | 总线流量、`PageAlignDirectMemory`、`vm.max_map_count`、16 GiB 容器切分 | `calc/18.py` / `pmap -x` / `smaps_rollup` |
| 第 4 章 | JDK 27 为何替换旧 `Cleaner` 并限幅 Socket 流，NIO 与原生 `epoll` 如何防空转 | JDK-8344332/8361426/8371718、JEP 454、`EPOLL_CTL_DEL` | `strace -e epoll_wait` / `jcmd Thread.print` |
| 第 5 章 | 禁用显式 GC、2 B `<clinit>` 瘫痪、半关闭 `FIN+RST` 空转与线程缓存泄漏如何止血 | `DisableExplicitGC`、`HttpObjectEncoder`、CVE-2026-42577、`BufferCache` | `jcmd` / `async-profiler` / Netty `PlatformDependent` |
| 第 6 章 | 上线前如何按 12 条量化指标核验堆外配额、容器安全垫与事件循环健康度 | 12 项配置、观测、压测与回滚检查点 | `jcmd` / `sysctl` / Prometheus / `strace` |

---

## 第 1 章 · 结构：DirectByteBuffer 双空间解剖、BufferCleaner 分段表与 MappedByteBuffer 边界

Java 堆内 `byte[]` 处于移动式 GC 管理之下，无法把裸虚拟地址长期交给内核 DMA 或阻塞系统调用。每当堆内 `ByteBuffer` 传入 `FileChannel` 或 `SocketChannel`，NIO 底层都要借一块临时 `DirectByteBuffer` 完成堆内外拷贝。堆外缓冲区的价值在于直接暴露地址恒定的原生内存，代价则是把对象拆成两部分：体积极小的 Java 对象壳体留在堆内受 GC 追踪，成百上千倍体积的原生字节块留在 C 堆或内核 VMA，游离于 `-Xmx` 之外。

### 1.1 `Buffer` 与 `DirectByteBuffer` 的类继承与字段排布

OpenJDK 源码树中 `DirectByteBuffer` 由模板 `java/nio/Direct-X-Buffer.java.template`[[1]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/nio/Direct-X-Buffer.java.template) 在构建期生成。其继承链刻意反向设计为 `Buffer` → `ByteBuffer` → `MappedByteBuffer` → `DirectByteBuffer`[[5]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/nio/MappedByteBuffer.java)：对外暴露 `public abstract sealed class MappedByteBuffer permits DirectByteBuffer`，将 `DirectByteBuffer` 保持包私有并省去额外类层级，普通直接缓冲区的 `fd` 字段置为 `null`。

顶层基类 `java.nio.Buffer`[[4]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/nio/Buffer.java) 维护 $`0 \le \text{mark} \le \text{position} \le \text{limit} \le \text{capacity}`$ 四项游标不变量，并将 64 位原生地址 `long address` 提升至基类以加速 JNI `GetDirectBufferAddress` 的固定偏移读取；同时持有 `final MemorySegment segment` 承接 FFM 会话边界校验。主构造器在分配时依次执行容量计算、配额预留、原生申请、分段清零与清理器注册：

```java
// src/java.base/share/classes/java/nio/Direct-X-Buffer.java.template (OpenJDK 27)
DirectByteBuffer(int cap) {                   // package-private
    super(-1, 0, cap, cap, null);
    boolean pa = VM.isDirectMemoryPageAligned();
    int ps = Bits.pageSize();
    long size = Math.max(1L, (long)cap + (pa ? ps : 0));
    Bits.reserveMemory(size, cap);

    long base = 0;
    try {
        base = UNSAFE.allocateMemory(size);
    } catch (OutOfMemoryError x) {
        Bits.unreserveMemory(size, cap);
        throw x;
    }
    Bits.setMemory(base, size, (byte) 0);
    address = (pa && (base % ps != 0)) ? (base + ps - (base & (ps - 1))) : base;
    try {
        cleaner = BufferCleaner.register(this, new Deallocator(base, size, cap));
    } catch (Throwable t) {
        UNSAFE.freeMemory(base);
        Bits.unreserveMemory(size, cap);
        throw t;
    }
    att = null;
}
```

四处实现细节直接影响线上行为：

- **页对齐垫片**：开启 `-XX:+PageAlignDirectMemory`（`sun.nio.PageAlignDirectMemory=true`[[12]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/jdk/internal/misc/VM.java)）时，底层多申请 1 个系统页（Linux x86-64 为 4 KiB），再把 `address` 向上对齐页边界，`Deallocator` 保存原始 `base` 供 `free` 归还。
- **1 MiB 分段清零与 Safepoint 轮询**：为防大块清零在原生叶函数里阻塞全局 Safepoint（见 JVM-13），`Bits.setMemory`[[2]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/nio/Bits.java) 以 `UNSAFE_SET_THRESHOLD = 1024 * 1024`（1 MiB）分片调用 `UNSAFE.setMemory`，片间回到 Java 循环回边响应轮询。
- **`Deallocator` record 无隐式外围引用**：OpenJDK 27 将清理任务写为 `private record Deallocator(long address, long size, int capacity) implements Runnable`[[1]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/nio/Direct-X-Buffer.java.template)，先 `UNSAFE.freeMemory(address)` 再 `Bits.unreserveMemory(size, capacity)`，静态嵌套不持有外部 `DirectByteBuffer` 的 `this`，杜绝引用环。
- **切片与副本的 `att` 保活链**：`slice()`、`duplicate()` 构造的子视图 `cleaner` 为 `null`，通过 `private final Object att` 直接锚住根母缓冲（避免多层套娃长链）。只要任意小切片仍被全局集合持有，整块母原生内存便无法释放。

![DirectByteBuffer 双空间布局：128 B 堆壳锚定原生内存](assets/18-direct-memory-nio-epoll-io/fig-02.svg)

### 1.2 从 `Unsafe.allocateMemory` 到 HotSpot `os::malloc(sz, mtOther)`

`UNSAFE.allocateMemory(size)`[[11]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/jdk/internal/misc/Unsafe.java) 按 `HeapWordSize`（8 B）对齐后进入 HotSpot `src/hotspot/share/prims/unsafe.cpp`[[14]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/prims/unsafe.cpp)：

```cpp
// src/hotspot/share/prims/unsafe.cpp (OpenJDK 27)
UNSAFE_LEAF(jlong, Unsafe_AllocateMemory0(JNIEnv *env, jobject unsafe, jlong size)) {
  size_t sz = (size_t)size;
  assert(is_aligned(sz, HeapWordSize), "sz not aligned");
  void* x = os::malloc(sz, mtOther);
  return addr_to_java(x);
} UNSAFE_END
```

排障时需厘清两条底层事实：

1. **NMT 归类至 `Other`（`mtOther`）而非 `Internal`**：JDK 8 时期此处标记为 `mtInternal`，OpenJDK 11 起已迁至 `mtOther`。在 `jcmd <pid> VM.native_memory summary` 里，`DirectByteBuffer` 与 `Unsafe.allocateMemory` 原生块均计入 `Other`；而 `MappedByteBuffer` 经由 `mmap(2)` 映射，不在 NMT `Other` 中体现，需查 `BufferPoolMXBean`（`mapped` 池）或 `/proc/<pid>/smaps`。
2. **受 glibc `ptmalloc2` arena 碎片影响**：`os::malloc` 落入宿主 C 库。Linux 默认 glibc 对小于动态 `M_MMAP_THRESHOLD`（初始 128 KiB，可上浮至 32 MiB）的块从多线程 arena 分配，释放后滞留在空闲链表中而非立刻归还内核。线上出现 `BufferPool(direct)` 已降、进程 RSS 却居高不下时，可通过 `jcmd <pid> System.trim_native_heap`（调 `malloc_trim(0)`）或切换 `jemalloc` 验证与释放。

### 1.3 OpenJDK 27 新架构：`java.nio.BufferCleaner` 与 `CleanerList`

JDK 1.4 至 JDK 24 期间，`DirectByteBuffer` 依赖 `jdk.internal.ref.Cleaner`，由全局 `ReferenceHandler` 线程特判就地执行清理。2025 年集成的 JDK-8344332[[18]](https://github.com/openjdk/jdk/pull/25289) 与 JDK-8361426[[19]](https://github.com/openjdk/jdk/pull/26141) 彻底删除了 `jdk.internal.ref.Cleaner`，在 `java.nio` 内新建 `BufferCleaner`[[3]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/nio/BufferCleaner.java)。未采用公开 `java.lang.ref.Cleaner`[[9]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/lang/ref/Cleaner.java) 的原因直截了当：`Bits.reserveMemory` 需要可轮询消费的 `tryCleaning()` 钩子确认失活缓冲已清理完毕，而公开 API 不宜暴露此类内部探针。

`BufferCleaner` 由三部分组成：

- **`PhantomCleaner`**：继承 `PhantomReference<Object>` 并实现 `sun.nio.Cleaner`，绑定专属 `ReferenceQueue`，记录 `action` 与在 `CleanerList` 中的 `node`/`index`。
- **`CleanerList` 分段数组链表**：每个节点为定长数组 `PhantomCleaner[4096]`（开启压缩指针时单节点占 16,400 B），取代老版全局双向链表以改善 GC 遍历缓存局部性。插入只写 `head`；删除时加锁把 `head` 尾元素换位填入空槽实现 $`O(1)`$ 移除，确保 `Deallocator.run()` 至多执行一次，并保留 1 个单节点 `cache` 吸收 4,096 边界抖动。
- **`InnocuousThread` 守护清理线程**：JDK-8364954[[20]](https://github.com/openjdk/jdk/pull/26665) 将 `CleaningRunnable` 线程改为 `InnocuousThread`，避免意外捕获应用上下文类加载器阻碍类卸载；清理动作若抛异常沿袭历史语义打印堆栈并 `System.exit(1)`（而公开 `java.lang.ref.Cleaner` 会吞掉异常）。

在 OpenJDK 27 默认 8 B 紧凑对象头与 4 B 压缩指针下，单个活跃 `DirectByteBuffer` 在 Java 堆占约 128 B（`DirectByteBuffer` 56 B + `PhantomCleaner` 40 B + `Deallocator` record 32 B）。当申请 64 KiB 直接内存时，堆外/堆内占用杠杆高达 512 倍（见 `calc/18.py`）。

### 1.4 `MappedByteBuffer` 与 `Selector`/`epoll` 的内核对象映射

`FileChannel.map(MapMode, long, long)`[[7]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/nio/channels/FileChannel.java) 通过 `mmap(2)` 建立文件区间到进程 VMA 的直接映射，返回 `MappedByteBuffer`[[5]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/nio/MappedByteBuffer.java)（附带 `FileDescriptor fd` 与非易失内存标记 `isSync`），经 `MappedMemoryUtils`[[6]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/nio/MappedMemoryUtils.java) 封装三项内核操作：`isLoaded()` 调 `mincore(2)` 探测 Page Cache 驻留；`load()` 调 `madvise(MADV_WILLNEED)` 后按 4 KiB 步长逐页读取一字节并做异或防死代码消除；`force(index, length)` 在持久内存模式下执行缓存行写回，普通文件则以 `Blocker.begin()/end()` 包裹 `msync(MS_SYNC)` 兼容虚拟线程载体补偿。其两大结构限制是 32 位 `int` 容量上限（2,147,483,647 B）与缺失公开 `unmap()`（JDK-4724038 长期 Won't Fix，只能等 GC 驱动 `BufferCleaner` 或借 `Unsafe.invokeCleaner`[[11]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/jdk/internal/misc/Unsafe.java) 强行触发）。

网络侧 `java.nio.channels.Selector`[[8]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/nio/channels/Selector.java) 维护 `keys()`（并发可读）、`selectedKeys()`（非线程安全，消费后需显式 `remove()`）与取消键集，通过 `OP_READ`/`OP_WRITE`/`OP_CONNECT`/`OP_ACCEPT` 四位掩码映射到 Linux `epoll_create1`/`epoll_ctl`/`epoll_wait`。Linux `epoll(7)`[[29]](https://man7.org/linux/man-pages/man7/epoll.7.html) 默认水平触发（LT），JDK NIO 仅暴露 LT 语义；Netty 原生 `epoll` 传输层绕开 JDK `Selector`，以 JNI 直调边缘触发（ET）与 `EPOLLRDHUP`，减少中间对象分配的同时也直接承担底层掩码维护责任。

---

## 第 2 章 · 时序：Bits.reserveMemory 慢路径、Cleaner 异步延迟与 Netty 显式池化

堆外 OOM 频发于「堆内明明很空」的时刻，根因藏在 `Bits.reserveMemory` 慢路径与 GC 引用处理队列之间的时序耦合里。

### 2.1 `Bits.reserveMemory` 慢路径与 `RESERVE_GC_EPOCH` 协作

每次创建 `DirectByteBuffer` 先经 `Bits.tryReserveMemory(size, cap)`[[2]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/nio/Bits.java) 执行无锁 CAS：

```java
// src/java.base/share/classes/java/nio/Bits.java (OpenJDK 27)
private static boolean tryReserveMemory(long size, long cap) {
    long totalCap;
    while (cap <= MAX_MEMORY - (totalCap = TOTAL_CAPACITY.get())) {
        if (TOTAL_CAPACITY.compareAndSet(totalCap, totalCap + cap)) {
            RESERVED_MEMORY.addAndGet(size);
            COUNT.incrementAndGet();
            return true;
        }
    }
    return false;
}
```

配额不足时进入两段式慢路径：

```java
// src/java.base/share/classes/java/nio/Bits.java (OpenJDK 27, 节选)
for (int cleanedEpoch = -1; true; ) {
    synchronized (RESERVE_SLOWPATH_LOCK) {
        if (RESERVE_GC_EPOCH == cleanedEpoch) {
            RESERVE_GC_EPOCH = Integer.max(0, RESERVE_GC_EPOCH + 1);
            System.gc();
            break;
        }
        cleanedEpoch = RESERVE_GC_EPOCH;
    }
    if (tryReserveOrClean(size, cap)) return;
}
for (int sleeps = 0; true; ) {
    if (tryReserveOrClean(size, cap)) return;
    if (sleeps < MAX_SLEEPS) { // MAX_SLEEPS = 9: 1,2,4,8,16,32,64,128,256 ms = 511 ms
        Thread.sleep(INITIAL_SLEEP << sleeps);
        ++sleeps;
    } else {
        throw new OutOfMemoryError("Cannot reserve " + size
            + " bytes of direct buffer memory (allocated: "
            + RESERVED_MEMORY.get() + ", limit: " + MAX_MEMORY + ")");
    }
}
```

第一段循环以 `RESERVE_SLOWPATH_LOCK` + `RESERVE_GC_EPOCH` 阻止多并发线程连续触发背靠背 `System.gc()`。线程退出锁后反复执行 `tryReserveOrClean(size, cap)`：先重试 CAS，失败则调 `BufferCleaner.tryCleaning()`[[3]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/nio/BufferCleaner.java) 亲自从队列弹出一个 `PhantomCleaner` 同步释放原生内存，将清理能力扩展至多核；队列为空时再调 `Reference.waitForReferenceProcessing()`[[10]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/lang/ref/Reference.java) 等待 `ReferenceHandler` 把 HotSpot 发现的待处理链搬运入队。仅当上一轮 GC 产生的所有可清理任务彻底耗尽且期间无人推进 `RESERVE_GC_EPOCH` 时，才推进纪元并触发单次 `System.gc()`，随后进入最多 9 轮、总计 511 ms（$`2^9 - 1`$）的指数退避休眠，仍无空余配额即抛出携带 `allocated` 与 `limit` 实数的 `OutOfMemoryError`。

![Bits.reserveMemory 慢路径：协作清理与 511 ms 退避](assets/18-direct-memory-nio-epoll-io/fig-03.svg)

### 2.2 老年代晋升延迟与 `-XX:+DisableExplicitGC` 的配额死锁

GC 仅感知 Java 堆水位，不感知堆外原生字节。按 `calc/18.py` 建模：某服务以 200 MiB/s 分配 64 KiB 短命 `DirectByteBuffer`（3,200 块/秒），5% 跨越 Minor GC 晋升至老年代（160 块/秒）。这批壳体每秒在堆外锁住 10.0 MiB，在 4,096 MiB 老年代里却仅增长 $`160 \times 128\text{ B} = 20.0\text{ KiB/s}`$。只需 102.4 s，老年代滞留壳体就会填满 1 GiB `MaxDirectMemorySize`，此时老年代仅用掉 2.0 MiB（占比 0.0488%），距 G1 默认 45% IHOP 并发标记线相去甚远。

正常情况下全靠 `Bits.reserveMemory` 的 `System.gc()` 破局。但查阅 `src/hotspot/share/prims/jvm.cpp`[[15]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/prims/jvm.cpp)：

```cpp
// src/hotspot/share/prims/jvm.cpp (OpenJDK 27)
JVM_ENTRY_NO_ENV(void, JVM_GC(void))
  if (!DisableExplicitGC) {
    EventSystemGC event;
    event.set_invokedConcurrent(ExplicitGCInvokesConcurrent);
    Universe::heap()->collect(GCCause::_java_lang_system_gc);
    event.commit();
  }
JVM_END
```

开启 `-XX:+DisableExplicitGC`[[16]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/shared/gc_globals.hpp) 后，`JVM_GC` 直接跳过回收。分配线程空等 511 ms 即抛出堆外 OOM，而老年代仍有 99.95% 空闲。生产正确做法是保留显式 GC 通路，在 G1 下配合 `-XX:+ExplicitGCInvokesConcurrent` 将 `System.gc()` 转为并发标记（Shenandoah 的 SATB/分代模式与分代 ZGC 已默认并发响应）。

![DirectByteBuffer 生命周期：从活跃态到原生释放五态流转](assets/18-direct-memory-nio-epoll-io/fig-04.svg)

### 2.3 Netty `PooledByteBufAllocator` 显式引用计数与双轨计数

高频网络框架无法承受每次请求都走 `malloc` + 1 MiB 分段清零 + GC 清理。Netty 用 `PooledByteBufAllocator` 与 `ReferenceCounted`（显式 `retain()` / `release()`）将直接内存生命周期彻底剥离 GC：

1. **分级池化（`PoolArena` → `PoolChunk` → `PoolSubpage`）**：默认按 `2 * CPU 核数` 创建 `DirectArena`，向底层批量申请 4 MiB 整块 `PoolChunk`（Netty 4.1.60 前为 16 MiB），内部按位图与尺寸类切分复用，省去系统调用与清零。
2. **线程局部无锁缓存（`PoolThreadCache`）**：EventLoop 线程常规收发在本线程环形缓存内无锁完成，降低多线程 CAS 争用。
3. **无 Cleaner 直配双轨（`allocateDirectNoCleaner`）**：当 JVM 开启 `--add-opens java.base/java.nio=ALL-UNNAMED --add-opens java.base/jdk.internal.misc=ALL-UNNAMED` 且启用 `-Dio.netty.tryReflectionSetAccessible=true` 时，Netty `PlatformDependent` 绕过 `BufferCleaner` 与 `Bits.reserveMemory`，直调 `Unsafe.allocateMemory` 申请 Chunk 并以自有原子变量 `DIRECT_MEMORY_COUNTER` 对照 `PlatformDependent.maxDirectMemory()` 管控上限，超限抛 `io.netty.util.internal.OutOfDirectMemoryError`[[25]](https://github.com/netty/netty/issues/18625)；未开放反射时退回标准 `ByteBuffer.allocateDirect` 走 `Bits` 限额。
4. **显式泄漏探测**：池化把 GC 滞后换成遗漏 `release()` 的泄漏风险，由 `ResourceLeakDetector`（默认 `SIMPLE` 1/128 采样，预发压测开 `PARANOID` 全量记栈）通过虚引用捕获未归还即被回收的 `ByteBuf` 壳体并报警。

### 2.4 隐形吞噬者：JDK NIO 线程局部 `Util$BufferCache`

即使应用代码从未显式调用 `allocateDirect`，只要工作线程把大块堆内 `ByteBuffer` 传给 `FileChannel` 或 `SocketChannel`，JDK NIO 内部 `sun.nio.ch.Util$BufferCache` 就会向当前线程的 `TerminatingThreadLocal` 借出并缓存同等大小的临时 `DirectByteBuffer`。在未设置 `-Djdk.nio.maxCachedBufferSize`（JDK-8147468 引入，默认 `Long.MAX_VALUE`）时，常驻线程池里的每个线程都会把历史出现过的最大临时直接缓冲区永久留在名下直至线程退出。

OpenJDK 27 在 2025 年 12 月合入 JDK-8371718（PR `#28705`[[21]](https://github.com/openjdk/jdk/pull/28705)），为 `Channels.newInputStream`/`newOutputStream` 与 `SocketChannelImpl` 阻塞读写引入硬封顶 `Streams.MAX_BUFFER_SIZE = 128 * 1024`（128 KiB），切断了 Socket 流传入巨型 `byte[]` 触发无界临时直接缓存的缺口；但针对直接操作 `FileChannel` 传入大堆缓冲区的路径，启动参数显式设定 `-Djdk.nio.maxCachedBufferSize=262144`（256 KiB）仍是底线防线。

---

## 第 3 章 · 成本：零拷贝总线成本、页对齐偏差、VMA 上限与 16 GiB 容器切分

本节基于 `calc/18.py` 复算输出，量化比较四条 I/O 路径、页对齐原生膨胀、`MappedByteBuffer` VMA 墙及 16 GiB 容器内存红线。

### 3.1 传输 1 GiB 文件的四条路径：拷贝与内存总线流量对照

按 64 KiB 分块（16,384 块）通过 10 Gbps 网卡（线速 1.1642 GiB/s）发送 1 GiB 文件，四条路径代价如下：

| 指标（传输 1 GiB，64 KiB 块） | 传统 Heap `read`+`write` | `MappedByteBuffer` + `write` | `FileChannel.transferTo` (`sendfile`) | FFM `FileChannel.map(..., Arena)` + `write` |
|---|---|---|---|---|
| DMA / CPU 拷贝次数 | 2 次 DMA + 2 次 CPU | 2 次 DMA + 1 次 CPU | 2 次 DMA（含 SG-DMA）+ 0 次 CPU | 2 次 DMA + 1 次 CPU |
| CPU 拷贝量 / 总线流量 | 2.0 GiB / 4.0 GiB | 1.0 GiB / 2.0 GiB | 0.0 GiB / 0.0 GiB | 1.0 GiB / 2.0 GiB |
| 10 Gbps 线速 CPU 总线占用 | 4.6566 GiB/s | 2.3283 GiB/s | 0.0000 GiB/s | 2.3283 GiB/s |
| 系统调用与内核态切换 | 32,768 次调用 / 65,536 次切换 | 16,384 次写 + 262,144 次缺页 | 单次上限 2,147,479,552 B，最少 1 次 | 16,384 次写 + 262,144 次缺页 |
| 单段映射容量与释放 | 无映射；受 `BufferCache` 影响 | 限 2,147,483,647 B；靠 GC 释放 | 无堆外驻留，全程留 Page Cache | 64 位长度；`Arena.close()` 同步 `munmap` |

传统 `read` + `write` 在 10 Gbps 线速下仅 CPU 搬运数据就耗掉 4.6566 GiB/s 内存总线带宽与 65,536 次态切换。Linux `sendfile(2)`[[30]](https://man7.org/linux/man-pages/man2/sendfile.2.html) 借助网卡 Scatter-Gather DMA 直接从 Page Cache 抓取载荷封包，CPU 拷贝量归零且单次最高传输 `0x7ffff000` = 2,147,479,552 B；输入侧 OpenJDK 21+（PR `#12965`[[22]](https://github.com/openjdk/jdk/pull/12965)）为 `FileChannel.transferFrom` 接入 Linux `splice(2)`，使管道到文件同样跳过用户态。唯一硬边界在于：只要链路开启用户态 TLS（如标准 `SSLEngine`）或需要压缩/改写载荷，字节就得回到用户态参与 CPU 运算，`transferTo` 无法直走零拷贝。

![传输 1 GiB 文件四条路径对照：拷贝、切换与释放成本](assets/18-direct-memory-nio-epoll-io/fig-05.svg)

### 3.2 `-XX:+PageAlignDirectMemory` 引发的双倍原生占用偏差

`Bits.tryReserveMemory`[[2]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/nio/Bits.java) 仅用逻辑容量 `TOTAL_CAPACITY` 对照 `MaxDirectMemorySize`，而 `DirectByteBuffer` 在开启 `-XX:+PageAlignDirectMemory` 时每块多向 `os::malloc` 申请 1 个 4 KiB 页。在 `-XX:MaxDirectMemorySize=1g`（1,024 MiB）限额下，不同块尺寸的真实原生占用见下表（来自 `calc/18.py`）：

| 单块请求容量 `cap` | 实际 `malloc` 大小 `size` | 膨胀倍率 | 1 GiB 限额满载块数 | `TOTAL_CAPACITY` | `RESERVED_MEMORY`（实占） |
|---|---|---|---|---|---|
| 4 KiB | 8 KiB | 2.0000× | 262,144 | 1,024.0 MiB | 2,048.0 MiB |
| 16 KiB | 20 KiB | 1.2500× | 65,536 | 1,024.0 MiB | 1,280.0 MiB |
| 64 KiB | 68 KiB | 1.0625× | 16,384 | 1,024.0 MiB | 1,088.0 MiB |
| 256 KiB | 260 KiB | 1.0156× | 4,096 | 1,024.0 MiB | 1,040.0 MiB |

小块页对齐场景下，监控只看 `TotalCapacity` 会产生高达 100% 的盲区，需同步观测 `BufferPoolMXBean.getMemoryUsed()` 与 NMT `Other`。

### 3.3 `MappedByteBuffer` VMA 墙、Netty Arena 基线与 16 GiB 容器默认红线

- **VMA 计数与 2 GiB 分段墙**：映射 1 TiB 大文件受 `int` 容量上限需拆为 $`\lceil 1024\text{ GiB} / (2^{31}-1)\text{ B} \rceil = 513`$ 个 `MappedByteBuffer`；若分片存储引擎同时映射 100,000 个 4 MiB 文件，所需内核 VMA 超出 Linux 默认 `vm.max_map_count = 65,530` 足足 34,470 个，即便物理内存充裕仍触发 `ENOMEM`（`Map failed`）。
- **Netty Arena 固定开销**：默认 `numDirectArenas = 2 * cores`。8 核容器（16 Arena）按每 Arena 1 块 Chunk 计，4 MiB Chunk 基线为 64 MiB，旧版 16 MiB Chunk 为 256 MiB；32 核宿主机（64 Arena）分别升至 256 MiB 与 1,024 MiB。
- **默认 `MaxDirectMemorySize` 击穿容器红线**：`jvm.cpp`[[15]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/prims/jvm.cpp) 会主动丢弃用户传入的 `-Dsun.nio.MaxDirectMemorySize`，仅采信 `-XX:MaxDirectMemorySize`；未配置时 `VM.saveProperties`[[12]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/jdk/internal/misc/VM.java) 默认取 `Runtime.getRuntime().maxMemory()`（约 `-Xmx`）。在 16 GiB（16,384 MiB）容器配 `-Xmx8g`（8,192 MiB）并扣去 1,600 MiB JVM 固定原生开销后，物理余量仅剩 6,592 MiB，而默认堆外限额 8,192 MiB 已超余量 1,600 MiB，一旦发生堆积即直接触发 cgroup OOM Kill。

![16 GiB 容器内存切分：默认堆外限额直接击穿 cgroup 红线](assets/18-direct-memory-nio-epoll-io/fig-06.svg)

---

## 第 4 章 · 演进：从 JDK 1.4 到 OpenJDK 27、FFM 映射与 Linux epoll 空轮询治理

二十余年 JDK 堆外与 NIO 演进围绕同一条主线推进：收回原生释放与内核事件循环的确定性控制权。

### 4.1 清理器三代更迭与 JEP 454 `FileChannel.map(..., Arena)`

直接内存清理历经三代演进：JDK 1.4–8 依赖 `sun.misc.Cleaner` 挂载在 `ReferenceHandler` 同步特判链；JDK 9–25 模块化移至 `jdk.internal.ref.Cleaner`，辅以 `Unsafe.invokeCleaner`[[11]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/jdk/internal/misc/Unsafe.java) 与公开 `java.lang.ref.Cleaner`[[9]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/lang/ref/Cleaner.java)，仍与通用引用链耦合；JDK 26/27 通过 JDK-8344332[[18]](https://github.com/openjdk/jdk/pull/25289)、JDK-8361426[[19]](https://github.com/openjdk/jdk/pull/26141) 与 JDK-8364954[[20]](https://github.com/openjdk/jdk/pull/26665) 彻底删除旧 `Cleaner`，建成独立 `BufferCleaner` 专队、4,096 槽位 `CleanerList` 与 `InnocuousThread` 守护线程，并允许分配线程协作消化队列。

文件映射侧，JDK 22 JEP 454[[17]](https://openjdk.org/jeps/454) 在 `FileChannel`[[7]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/nio/channels/FileChannel.java) 新增 `map(MapMode, long offset, long size, Arena arena)`，底层返回 `MappedMemorySegmentImpl`[[13]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/jdk/internal/foreign/MappedMemorySegmentImpl.java)：

```java
// OpenJDK 22–27: 突破 2 GiB 限制并在 Arena.close() 确定性执行 munmap(2)
try (FileChannel fc = FileChannel.open(indexPath, StandardOpenOption.READ);
     Arena arena = Arena.ofConfined()) {
    MemorySegment mapped = fc.map(FileChannel.MapMode.READ_ONLY, 0L, fc.size(), arena);
    long headerMagic = mapped.get(ValueLayout.JAVA_LONG_UNALIGNED, 0L);
}
```

该设计一次性解决 2 GiB 单段上限、确定性 `munmap` 与释放后悬空访问保护（`ScopedMemoryAccess` 抛 `IllegalStateException` 取代 `SIGSEGV`）。选型时只需区分两类作用域：单线程短周期映射用零 Handshake 开销的 `Arena.ofConfined()`；跨线程共享只读索引表用长生命周期、低频关闭的 `Arena.ofShared()`（规避高频关闭触发全局 Handshake 逆优化，见 JVM-08）。

### 4.2 Linux `epoll` 空轮询根源与零掩码回归

Linux `epoll(7)`[[29]](https://man7.org/linux/man-pages/man7/epoll.7.html) 规定：即便应用程序通过 `epoll_ctl(EPOLL_CTL_MOD)` 将某描述符的事件掩码改为 0，只要内核检测到连接错误（`EPOLLERR`）或对端挂断（`EPOLLHUP`），`epoll_wait` 仍会无条件立即返回该描述符。

历史上 JDK 6/7 的 Linux `EPollSelectorImpl` 在对端异常 `RST` 场景下，内核持续以错误事件唤醒 `epoll_wait`，Java 层却因无匹配订阅事件令 `Selector.select()` 瞬返 `0`，把事件循环拖入 100% CPU 空转。Netty 早在 2012 年便在 `NioEventLoop` 加入 `SELECTOR_AUTO_REBUILD_THRESHOLD = 512` 防线：连续 512 次无事件早返即新建 `Selector` 迁移注册键并销毁旧 epoll 实例。即便绕开 JDK `Selector` 使用原生 JNI `epoll`，只要漏掉零掩码摘除同样会踩坑——2026 年 CVE-2026-42577[[26]](https://github.com/netty/netty/security/advisories/GHSA-rwm7-x88c-3g2p) 中，Netty 4.2.12 的 `EpollIoHandler` 对半关闭后不再关注事件的 fd 提交了 `mask = 0` 而未执行 `EPOLL_CTL_DEL`，收到远端 `RST` 即陷入无限唤醒；PR `#16689`[[27]](https://github.com/netty/netty/pull/16689) 在 4.2.13.Final 对 `EpollIoOps.NONE (0)` 显式删掉 fd 后才彻底消除。

![epoll 零掩码陷阱：FIN 后接 RST 引发 EPOLLHUP 无限空转](assets/18-direct-memory-nio-epoll-io/fig-07.svg)

### 4.3 堆外缓冲区与 I/O 选型决策

生产架构按数据流向与回收频率分四层落位：纯文件到 Socket 明文传输首选 `FileChannel.transferTo`（`sendfile`）与管道入盘 `transferFrom`（`splice`）；随机读写大文件选 JDK 22+ `FileChannel.map(..., Arena)` 替代 `MappedByteBuffer`；万级以上 QPS 网络报文用 Netty `PooledByteBufAllocator`（4 MiB Chunk + 显式 `release()`）隔离 GC；低频标准库直接缓冲区显式配 `-XX:MaxDirectMemorySize`、移除 `-XX:+DisableExplicitGC`、G1 下加 `-XX:+ExplicitGCInvokesConcurrent`，并统一限幅 `-Djdk.nio.maxCachedBufferSize=262144`。

![堆外缓冲区与 I/O 选型四问：先避拷贝，再控释放](assets/18-direct-memory-nio-epoll-io/fig-08.svg)

---

## 第 5 章 · 典型故障与公开事故：配额死锁、2 B 静态块瘫痪与 epoll 零掩码空转

堆外与多路复用 I/O 故障常表现为静默蓄能后瞬间雪崩，常规堆 Dump 往往看不见根因。下文复盘三起一手公开事故与一例 16 GiB 容器算例。

![三起公开事故横评：触发路径、放大倍数与止血杠杆](assets/18-direct-memory-nio-epoll-io/fig-09.svg)

### 5.1 【公开事故】Elasticsearch 与 Netty（`elastic/elasticsearch#25759` / `netty/netty#6813`，2017）：`-XX:+DisableExplicitGC` 瘫痪 `Bits.reserveMemory` 致堆外 OOM

- **故障现象**：2017 年 6 月，运行在 Ubuntu 上的 Elasticsearch + SearchGuard HTTP 节点（JDK `1.8.0_131` + Netty `4.1.11.Final` + `tcnative 2.0.1.Final`）在高流量数据传输期间反复断开连接并抛出 `java.lang.OutOfMemoryError: Direct buffer memory`[[24]](https://github.com/netty/netty/issues/6813)，异常堆栈指向 `Bits.reserveMemory` ← `ByteBuffer.allocateDirect` ← `PoolArena$DirectArena.allocateDirect`。小数据集正常，大吞吐下稳定复现，而 Java 堆仍有大量剩余。
- **根因定位**：Elasticsearch 当时默认 JVM 参数包含 `-XX:+DisableExplicitGC`。当直接内存触及 `MaxDirectMemorySize`，`Bits.reserveMemory` 调用 `System.gc()` 试图清理晋升至老年代的不可达 `DirectByteBuffer` 壳体；但 `DisableExplicitGC` 使 `JVM_GC` 直接跳过本次回收，老年代因堆占比极低迟迟不触发 GC，分配线程退避结束后抛出 OOM。移除 `-XX:+DisableExplicitGC` 后异常即刻消失[[24]](https://github.com/netty/netty/issues/6813)。
- **修复与启示**：2017 年 7 月 Elasticsearch 合并 PR `#25759`（「Stop disabling explicit GC」[[23]](https://github.com/elastic/elasticsearch/pull/25759)），将 `-XX:+DisableExplicitGC` 从默认配置移除，并明示 `System.gc()` 仅作为堆外耗尽前的最后泄压阀；G1 环境应改用 `-XX:+ExplicitGCInvokesConcurrent` 替代禁用显式 GC。

### 5.2 【公开事故】Apache Pulsar Broker + Netty `HttpObjectEncoder`（`netty/netty#18625`，2026）：2.25 GiB 满载瞬间 `2 B` 分配失败击穿 `<clinit>` 瘫痪 22.5 小时

- **故障现象**：2026 年 11 月 24 日，一套运行在 Kubernetes/Linux、Java 21 与 Netty `4.1.138.Final` 上的 Apache Pulsar Broker 出现数分钟堆外内存满载（Netty 内部计数器达到上限 `used: 2415919104, max: 2415919104`，恰好 2,304 MiB = 2.25 GiB）[[25]](https://github.com/netty/netty/issues/18625)。几分钟后直接内存完全释放，但该 Broker 上通过 `AsyncHttpClient` 发起的所有 HTTP 连接在随后 22.5 小时内全部失败（`2026-11-24T14:55:48Z` 至 `2026-11-25T13:31:18Z`），日志累计 258 万条 `NoClassDefFoundError`（平均 31.85 次/秒），直至重启进程才恢复。
- **根因定位**：`HttpObjectEncoder` 在静态初始化块 `<clinit>` 中申请了两块不可释放的直接内存常量 `CRLF_BUF`（2 B）与 `ZERO_CRLF_CRLF_BUF`（5 B）。堆外 2.25 GiB 打满期间，Broker 恰好首次初始化 `HttpClientCodec`，触发 `HttpObjectEncoder.<clinit>` 申请 2 B 直接内存失败并抛出 `io.netty.util.internal.OutOfDirectMemoryError: failed to allocate 2 byte(s) of direct memory`。按 JVM 规范，类在 `<clinit>` 阶段抛异常会被永久标记为 `initialization_error`，同进程内永不重试。此后哪怕 2.25 GiB 堆外全部归零，每次 `new HttpClientCodec()` 仍持续抛出 `NoClassDefFoundError`。该问题在 Netty `4.1.136`–`4.1.141` 与 `4.2.21` 均可复现，且走 JDK `Bits.reserveMemory` 路径结果一致[[25]](https://github.com/netty/netty/issues/18625)。
- **工程启示**：堆外水位不能放任撞到 100%，需在 75%–80% 水位提前施加背压；同时关键协议编解码类应在进程启动预热阶段提前加载，库静态块应避免做不可回退的堆外分配。

### 5.3 【公开事故】Netty Native Epoll（CVE-2026-42577 / PR `#16689`，2026）与 JDK NIO 空轮询（`netty/netty#11125`，2021）

- **故障现象**：2026 年 4–5 月披露的 CVE-2026-42577（`GHSA-rwm7-x88c-3g2p`，CVSS 3.1 评分 7.5）[[26]](https://github.com/netty/netty/security/advisories/GHSA-rwm7-x88c-3g2p) 影响 Netty 4.2.x 至 `4.2.12.Final` 的 `netty-transport-native-epoll`。对开启 `ALLOW_HALF_CLOSURE`（或处于 HTTP 半关闭态）的 TCP 连接，远端先发 `FIN` 再发 `RST`（如 `SO_LINGER=0`），会导致服务端通道永不关闭并在部分路径触发事件循环 100% CPU 空转。对照历史 JDK NIO 案例 `netty/netty#11125`[[28]](https://github.com/netty/netty/issues/11125)（2021 年 3 月），4 台 Linux 机器在网络抖动后每分钟刷出约 60,000 次 `Selector.select() returned prematurely 512 times in a row; rebuilding Selector`（折合单机每秒 512,000 次空返），重启 EventLoop 方才缓解。
- **根因与修复**：两起故障同源于 `epoll(7)`[[29]](https://man7.org/linux/man-pages/man7/epoll.7.html) 无条件报告 `EPOLLERR`/`EPOLLHUP`。CVE-2026-42577 中，`EpollIoHandler` 在无关注事件时将 fd 以 `mask = 0` 滞留在 epoll 中，远端 `RST` 到达后内核反复唤醒，而 `epollInReady()` 短路跳过、`epollOutReady()` 无待写为空操作，形成死循环。Netty 4.2.13.Final 合入 PR `#16689`[[27]](https://github.com/netty/netty/pull/16689)，在 `EpollIoHandler.submit` 遇到 `EpollIoOps.NONE (0)` 时直接调用 `EPOLL_CTL_DEL` 移出描述符，彻底关闭空转窗口。

### 5.4 【示意】16 GiB 容器网关的隐形堆外失控与治理前后核算

以下为按机制构造的示意场景，数字为算例（完整计算见 `calc/18.py`）。

某 8 核容器网关配置 `memory.max = 16 GiB`（16,384 MiB），启动参数仅设 `-Xms8g -Xmx8g`，未配 `-XX:MaxDirectMemorySize` 与 `-Djdk.nio.maxCachedBufferSize`，内含 128 个 I/O 工作线程与 16 个 Netty `DirectArena`（每 Arena 峰值 3 块 4 MiB Chunk）。

- **未治理态（触发 OOM Kill）**：Java 堆 8,192 MiB 加固定原生开销 1,600 MiB，物理余量仅 6,592 MiB；默认 `MaxDirectMemorySize` 取 `-Xmx = 8,192 MiB`，超余量 1,600 MiB。业务偶发对 16 MiB 导出报文用堆 `ByteBuffer` 调 `FileChannel.read`，128 线程在 `Util$BufferCache` 各驻留 16 MiB 锁定 2,048 MiB；叠加 Netty 192 MiB 与活跃直接缓冲 4,600 MiB，堆外达 6,840 MiB（未触及 8,192 MiB 限额）。总 RSS 升至 $`8,192 + 1,600 + 6,840 = 16,632\text{ MiB}`$，超限 248 MiB，遭 cgroup OOM Killer 以 `SIGKILL` 终结。
- **治理态（守住 15.23% 安全垫）**：显式配置 `-XX:MaxDirectMemorySize=4g`（4,096 MiB）与 `-Djdk.nio.maxCachedBufferSize=262144`（256 KiB），并确认未开启 `DisableExplicitGC`。128 线程缓存峰值从 2,048 MiB 压降至 32.0 MiB（降幅 98.44%）；进程峰值 RSS 封顶在 13,888 MiB，留出 2,496 MiB（15.23%）物理安全垫应对 glibc 碎片与内核页缓存波动，触顶时亦可在 JVM 内干净抛错并留痕。

---

## 第 6 章 · Runbook：堆外内存、零拷贝与 epoll 生产治理 12 项检查清单

- [ ] **检查项 1（锁定 `MaxDirectMemorySize` 对齐容器红线）**：`jcmd <pid> VM.flags` 确认已显式配 `-XX:MaxDirectMemorySize`，满足 `Xmx + 固定原生开销 + MaxDirectMemorySize <= 0.85 * cgroup memory.max`（留 >=15% 安全垫）。
- [ ] **检查项 2（清查 `-XX:+DisableExplicitGC`）**：`jcmd <pid> VM.flags | grep -E "DisableExplicitGC|ExplicitGCInvokesConcurrent"`，NIO/Netty/gRPC/Kafka/Arrow 服务保持 `DisableExplicitGC=false`，G1 配 `ExplicitGCInvokesConcurrent=true`。
- [ ] **检查项 3（封顶 NIO 线程局部 `BufferCache`）**：`jcmd <pid> VM.system_properties | grep maxCachedBufferSize`，配 `-Djdk.nio.maxCachedBufferSize=262144`（256 KiB），使 `工作线程数 × 上限 <= 0.05 * MaxDirectMemorySize`。
- [ ] **检查项 4（对账 NMT `Other` 与 `BufferPoolMXBean`）**：`jcmd <pid> VM.native_memory summary.diff` 比对 `Other` 与 JMX `BufferPool(direct)`；`MemoryUsed / TotalCapacity > 1.15` 查 `PageAlignDirectMemory`；`Other - MemoryUsed > 256 MiB` 查 Netty 无 Cleaner 或 JNI `malloc`。
- [ ] **检查项 5（75%/85% 堆外告警与类预热）**：监控 JDK `BufferPool(direct)` 与 Netty `usedDirectMemory()`，75% 告警、80% 启 `WRITE_BUFFER_WATER_MARK` 背压；就绪探针前预热核心 HTTP/RPC 编解码类，防 `#18625` 式 `<clinit>` 永久置错。
- [ ] **检查项 6（审计 Netty Arena 与 `PARANOID` 泄漏门禁）**：核对 `PooledByteBufAllocator.DEFAULT.metric()` 的 `numDirectArenas <= 2 * 容器核数`、`chunkSize = 4 MiB`；预发/压测开 `-Dio.netty.leakDetection.level=PARANOID`，现 1 条 `LEAK` 即阻断发布。
- [ ] **检查项 7（治理 glibc arena 碎片）**：`VmRSS` 扣堆、NMT 与页缓存后缺口超容器限额 10% 时，低峰执行 `jcmd <pid> System.trim_native_heap`；单次回吐超 512 MiB 改配 `MALLOC_ARENA_MAX=2` 或切 `jemalloc`。
- [ ] **检查项 8（守住 `MappedByteBuffer` 与 `vm.max_map_count`）**：`wc -l /proc/<pid>/maps` 需低于 `0.60 * vm.max_map_count`（默认 65,530 下 <= 39,300）；JDK 22+ 新映射迁至 `FileChannel.map(..., Arena)` 并显式 `Arena.close()`。
- [ ] **检查项 9（核验 `transferTo` 零拷贝与循环短写）**：`strace -f -c -e trace=sendfile,read,write -p <pid>` 抽样 10 s 确认命中 `sendfile`；审查循环累加返回值推进 `position`，防非阻塞短写或 2,147,479,552 B 截断。
- [ ] **检查项 10（升级 Netty epoll 防 CVE-2026-42577）**：确认 `netty-transport-native-epoll` 4.2.x 已升至 4.2.13.Final+（PR `#16689`）；为 `returned prematurely` 与单 EventLoop CPU > 90% 持续 30 s 配告警，命中用 `strace -tt -e epoll_wait` 核验零掩码空返。
- [ ] **检查项 11（监测 `BufferCleaner` 与 `SystemGC` 频次）**：持续 JFR 观测 `jdk.SystemGC`，要求堆外触发的显式 GC < 1 次/10 分钟；若 `Thread.print` 现大量线程卡在 `Bits.reserveMemory`，改池化或扩堆外余量。
- [ ] **检查项 12（大报文稳定性与 `FIN+RST` 准入压测）**：升级 JDK/Netty 或调堆外参数前压测 30 分钟：15 分钟后 `BufferPool(direct)` 与 RSS 进平台期；注入 `FIN+RST` 半关闭断连，核验 EventLoop CPU 平稳且 `/proc/<pid>/fd` 完整回落。

---

## 延伸阅读

- [JVM-13｜内存布局、Safepoint 与垃圾回收｜TLAB 指针碰撞、TTSP 停顿根因与线程局部 Handshake](./13-tlab-allocation-safepoint-handshake.md)：理解 `Bits.setMemory` 1 MiB 分片轮询与共享 `Arena.close()` 背后的 Safepoint/Handshake 成本。
- [JVM-14｜内存布局、Safepoint 与垃圾回收｜GC 基础机制：三色标记、写屏障、卡表与引用类型（Reference）](./14-gc-fundamentals-cards-remembered-sets.md)：深入 `PhantomReference`、`ReferenceQueue` 与 `ReferenceHandler` 处理管线。
- [JVM-17｜内存布局、Safepoint 与垃圾回收｜Shenandoah 并发整理、Parallel GC 吞吐极限与生产 GC 选型矩阵](./17-shenandoah-parallel-gc-selection.md)：对照各大收集器对 `System.gc()` 与 `ExplicitGCInvokesConcurrent` 的响应差异。
- [JVM-19｜堆外内存、I/O 与跨语言边界｜JNI 临界区陷阱与 Foreign Function & Memory API（FFM）](./19-jni-ffm-memory-segment-linker.md)：深入 `Arena`、`MemorySegment`、`ScopedMemoryAccess` 与 `Linker` 原生直调。
- [JVM-21｜观测、剖析与生产排障｜NMT 原生内存追踪、容器 cgroup 适配、八类 OOM 与 hs_err 崩溃分析](./21-nmt-oom-hs-err-container-limits.md)：串联 NMT `mtOther`、cgroup v2 `memory.max` 与八类 OOM 全局诊断。
- [SRE-System 在线版](https://zyaochen.github.io/sre-system/)：深入 Linux 虚拟内存 VMA、Page Cache、glibc `ptmalloc2`/`jemalloc`、SG-DMA 与 `epoll` 内核实现。
- [SRE-Runtime 在线版](https://zyaochen.github.io/sre-runtime/)：多语言进程堆外内存治理与容器 OOM Killer 防线横向对照。

---

## 参考文献

[1] OpenJDK. `src/java.base/share/classes/java/nio/Direct-X-Buffer.java.template` (jdk-27.0.1.1-ga) (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/nio/Direct-X-Buffer.java.template](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/nio/Direct-X-Buffer.java.template)

[2] OpenJDK. `src/java.base/share/classes/java/nio/Bits.java` (jdk-27.0.1.1-ga) (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/nio/Bits.java](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/nio/Bits.java)

[3] OpenJDK. `src/java.base/share/classes/java/nio/BufferCleaner.java` (jdk-27.0.1.1-ga) (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/nio/BufferCleaner.java](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/nio/BufferCleaner.java)

[4] OpenJDK. `src/java.base/share/classes/java/nio/Buffer.java` (jdk-27.0.1.1-ga) (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/nio/Buffer.java](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/nio/Buffer.java)

[5] OpenJDK. `src/java.base/share/classes/java/nio/MappedByteBuffer.java` (jdk-27.0.1.1-ga) (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/nio/MappedByteBuffer.java](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/nio/MappedByteBuffer.java)

[6] OpenJDK. `src/java.base/share/classes/java/nio/MappedMemoryUtils.java` (jdk-27.0.1.1-ga) (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/nio/MappedMemoryUtils.java](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/nio/MappedMemoryUtils.java)

[7] OpenJDK. `src/java.base/share/classes/java/nio/channels/FileChannel.java` (jdk-27.0.1.1-ga) (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/nio/channels/FileChannel.java](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/nio/channels/FileChannel.java)

[8] OpenJDK. `src/java.base/share/classes/java/nio/channels/Selector.java` (jdk-27.0.1.1-ga) (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/nio/channels/Selector.java](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/nio/channels/Selector.java)

[9] OpenJDK. `src/java.base/share/classes/java/lang/ref/Cleaner.java` (jdk-27.0.1.1-ga) (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/lang/ref/Cleaner.java](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/lang/ref/Cleaner.java)

[10] OpenJDK. `src/java.base/share/classes/java/lang/ref/Reference.java` (jdk-27.0.1.1-ga) (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/lang/ref/Reference.java](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/lang/ref/Reference.java)

[11] OpenJDK. `src/java.base/share/classes/jdk/internal/misc/Unsafe.java` (jdk-27.0.1.1-ga) (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/jdk/internal/misc/Unsafe.java](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/jdk/internal/misc/Unsafe.java)

[12] OpenJDK. `src/java.base/share/classes/jdk/internal/misc/VM.java` (jdk-27.0.1.1-ga) (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/jdk/internal/misc/VM.java](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/jdk/internal/misc/VM.java)

[13] OpenJDK. `src/java.base/share/classes/jdk/internal/foreign/MappedMemorySegmentImpl.java` (jdk-27.0.1.1-ga) (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/jdk/internal/foreign/MappedMemorySegmentImpl.java](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/jdk/internal/foreign/MappedMemorySegmentImpl.java)

[14] OpenJDK HotSpot. `src/hotspot/share/prims/unsafe.cpp` (jdk-27.0.1.1-ga) (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/prims/unsafe.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/prims/unsafe.cpp)

[15] OpenJDK HotSpot. `src/hotspot/share/prims/jvm.cpp` (jdk-27.0.1.1-ga) (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/prims/jvm.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/prims/jvm.cpp)

[16] OpenJDK HotSpot. `src/hotspot/share/gc/shared/gc_globals.hpp` (jdk-27.0.1.1-ga) (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/shared/gc_globals.hpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/shared/gc_globals.hpp)

[17] Maurizio Cimadamore, Jorn Vernee, Per-Ake Minborg. JEP 454: Foreign Function & Memory API (2024) [https://openjdk.org/jeps/454](https://openjdk.org/jeps/454)

[18] Kim Barrett (OpenJDK). JDK-8344332: (bf) Migrate DirectByteBuffer away from jdk.internal.ref.Cleaner (PR #25289) (2025) [https://github.com/openjdk/jdk/pull/25289](https://github.com/openjdk/jdk/pull/25289)

[19] Kim Barrett (OpenJDK). JDK-8361426: (ref) Remove jdk.internal.ref.Cleaner (PR #26141) (2025) [https://github.com/openjdk/jdk/pull/26141](https://github.com/openjdk/jdk/pull/26141)

[20] Liam Miller-Cushon (OpenJDK). JDK-8364954: (bf) CleaningThread should be InnocuousThread (PR #26665) (2025) [https://github.com/openjdk/jdk/pull/26665](https://github.com/openjdk/jdk/pull/26665)

[21] Brian Burkhalter (OpenJDK). JDK-8371718: (sc) Channels.new{Input,Output}Stream can allocate unbounded memory for a socket channel (PR #28705) (2025) [https://github.com/openjdk/jdk/pull/28705](https://github.com/openjdk/jdk/pull/28705)

[22] Brian Burkhalter (OpenJDK). JDK-8303934: (fc) Use splice in FileChannel::transferFrom when the source is a pipe (PR #12965) (2023) [https://github.com/openjdk/jdk/pull/12965](https://github.com/openjdk/jdk/pull/12965)

[23] Jason Tedor (Elastic). Elasticsearch PR #25759: Stop disabling explicit GC (2017) [https://github.com/elastic/elasticsearch/pull/25759](https://github.com/elastic/elasticsearch/pull/25759)

[24] Netty Project. Issue #6813: java.lang.OutOfMemoryError: Direct buffer memory (with tcnative) (2017) [https://github.com/netty/netty/issues/6813](https://github.com/netty/netty/issues/6813)

[25] Netty Project. Issue #18625: One OutOfDirectMemoryError in the HttpObjectEncoder static initializer makes HttpClientCodec unusable until the JVM restarts (2026) [https://github.com/netty/netty/issues/18625](https://github.com/netty/netty/issues/18625)

[26] Netty Project. Security Advisory GHSA-rwm7-x88c-3g2p (CVE-2026-42577): Netty epoll transport denial of service via RST on half-closed TCP connection (2026) [https://github.com/netty/netty/security/advisories/GHSA-rwm7-x88c-3g2p](https://github.com/netty/netty/security/advisories/GHSA-rwm7-x88c-3g2p)

[27] Norman Maurer (Netty Project). PR #16689: Epoll: Correctly delete fd from epoll if there is nothing to handle anymore (2026) [https://github.com/netty/netty/pull/16689](https://github.com/netty/netty/pull/16689)

[28] Netty Project. Issue #11125: Selector.select() returned prematurely 512 times in a row; rebuilding Selector after network issue (2021) [https://github.com/netty/netty/issues/11125](https://github.com/netty/netty/issues/11125)

[29] Linux man-pages Project. epoll(7) — I/O event notification facility (2026) [https://man7.org/linux/man-pages/man7/epoll.7.html](https://man7.org/linux/man-pages/man7/epoll.7.html)

[30] Linux man-pages Project. sendfile(2) — transfer data between file descriptors (2026) [https://man7.org/linux/man-pages/man2/sendfile.2.html](https://man7.org/linux/man-pages/man2/sendfile.2.html)

---

上一篇：[JVM-17｜内存布局、Safepoint 与垃圾回收｜Shenandoah 并发整理、Parallel GC 吞吐极限与生产 GC 选型矩阵](./17-shenandoah-parallel-gc-selection.md) · [目录](./README.md) · 下一篇：[JVM-19｜堆外内存、I/O 与跨语言边界｜JNI 临界区陷阱与 Foreign Function & Memory API（FFM）](./19-jni-ffm-memory-segment-linker.md)
