# JVM-19｜堆外内存、I/O 与跨语言边界｜JNI 临界区陷阱与 Foreign Function & Memory API（FFM）

> **一句话**：跨语言边界的真实代价不在目标 C 函数本身，而在每次跨越伴随的线程状态切换、内存屏障、句柄表膨胀、GC 钉住与堆外生命周期失控；OpenJDK 27 以 JEP 454（FFM）、JEP 423（G1 单区钉住）、Dekker 版 `GCLocker` 与 JEP 472 原生访问门禁，把跨语言工程从隐性风险变为可复算的确定性选型。
>
> 🎯 **这篇文档解决什么问题**：基于 OpenJDK 27（`jdk-27.0.1.1-ga`）一手源码，拆解 JNI 状态机与 `JNIHandleBlock` 泄漏、`GetPrimitiveArrayCritical` 在五大收集器中的分化、FFM `Arena` 与 `SharedSession` 的 Handshake 关闭协议、`DowncallLinker` 与 `Linker.Option.critical(true)` 汇编路径及 `--enable-native-access` 收敛边界，并附复算模型与 12 条线上排障清单。
>
> 使用方式：源码锚点与默认值均核对于 OpenJDK 27（`jdk-27.0.1.1-ga`），算例由纯标准库脚本复算；文中公开资料核对于 2026 年 12 月。

## 导读 · 先给结论

- **结论 1（`GetByteArrayElements` 永远拷贝，`GetPrimitiveArrayCritical` 按收集器分化）**：`jni.cpp` 中 `DEFINE_GETSCALARARRAYELEMENTS` 无条件分配 C 堆并双向拷贝（16 MiB @ 1,000 次/秒耗 31.25 GiB/s 带宽）；`GetPrimitiveArrayCritical` 在 Serial/Parallel 走 Dekker 版 `GCLocker` 全局阻断 GC，在分代 ZGC 经 `ZJNICritical` 拦住转折停顿，仅 G1（JEP 423）与 Shenandoah 收窄至单区（32 GiB G1 堆单区占 0.049%）[[18]](https://openjdk.org/jeps/423)。
- **结论 2（JNI 局部与全局句柄分属两套原生存储，漏删同时威胁堆、C 堆与 Metaspace）**：`jobject` 低 2 位编码三类句柄；每块 `JNIHandleBlock` 存 32 槽占 296 B（glibc 对齐 304 B，合 9.50 B/槽），触及默认 `MaxJNILocalCapacity = 65536` 需 2,048 块（608 KiB）；`NewGlobalRef` 写入 `OopStorage` 成为强根，锚定业务 `ClassLoader` 时锁死 `JNI_OnUnLoad` 致 Metaspace 永久泄漏[[22]](https://github.com/netty/netty/issues/13480)。
- **结论 3（四类 `Arena` 仅 `ofAuto` 计入 `MaxDirectMemorySize`，`ofShared` 关闭随线程数线性放大）**：`ArenaImpl` 仅对 `ImplicitSession` 预留直接内存配额；`ofConfined` 关闭约 0.05 μs 零握手，而 `ofShared` 经 `ScopedMemoryAccess_closeScope` 发起全局 Handshake 防释放后用，128 线程下每次关闭约 161.6 μs[[17]](https://openjdk.org/jeps/454)。
- **结论 4（`DowncallLinker` 以 `nep_invoker_blob` 消除 JNI 包装，`critical(true)` 单指令直传堆数组）**：`DowncallLinker` 动态生成 `256 + 16 * num_args` 字节原生桩直排 C ABI 寄存器；开启 `Linker.Option.critical(true)` 后跳过切态、全屏障与安全点轮询，以 1 条 `addptr` 直传堆指针（3.0 GHz 约 13 周期 / 4.33 ns，较标准 JNI 快 4.62 倍）[[9]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/cpu/x86/downcallLinker_x86_64.cpp)。
- **结论 5（JEP 472 统一 JNI 与 FFM 权限门禁，缺 `--enable-native-access` 诱发容器延迟释放 OOM）**：`Module::ensureNativeAccess` 统一管控 JNI 绑定与 FFM `@Restricted` 方法，OpenJDK 27 默认 `warn`；Netty 4.2.11 在未授权限容器内退回 Cleaner 延迟清理，致 Pod 重启 30 分钟内 RSS 即超旧版稳态并持续攀升直至触发 `exit code 137` OOMKilled[[19]](https://openjdk.org/jeps/472)[[28]](https://github.com/netty/netty/issues/16606)。

本文沿「结构、时序、成本、演进」四维拆解跨语言边界：先剖开 JNI 状态机与句柄表布局，再追踪临界区在五大收集器中的分化与 `SharedSession` 握手释放时序，随后分析 FFM `Arena`/`DowncallLinker`/`UpcallLinker` 成本与 JEP 472 选型，最后复盘三起公开事故、一组容器算例与 12 条 Runbook 检查项。

![Java 跨语言边界演进：从 JNI 到 FFM 与权限收敛](assets/19-jni-ffm-memory-segment-linker/fig-01.svg)

| 章节 | 回答的线上问题 | 核心机制 | 首选工具 |
|---|---|---|---|
| 第 1 章 | JNI 慢在哪、句柄为何泄漏并锁死 Metaspace？ | 线程三态切换、`JNIHandleBlock`、`OopStorage` | `-Xcheck:jni`、`jcmd VM.native_memory` |
| 第 2 章 | 数组拷贝、临界区与 `SharedSession` 关闭的隐性停顿从何而来？ | `GCLocker`、G1 `G1RegionPinCache`、`ZJNICritical`、`ScopedMemoryAccess` | `-Xlog:gc+jni=debug`、`-Xlog:handshake=info` |
| 第 3 章 | FFM 如何实现确定性释放、直调 Stub 与零拷贝堆直传？ | 四类 `Arena`、`nep_invoker_blob`、`UpcallLinker` | `jcmd Compiler.CodeHeap_Analytics`、JMH |
| 第 4 章 | JEP 472 权限门禁如何落地、跨语言方案如何选型？ | `--enable-native-access`、`--illegal-native-access`、选型决策树 | `java --illegal-native-access=deny` |
| 第 5 章 | 真实线上如何因死环、临界区与权限退化触发 OOM 或踢节点？ | Netty `#13480`、OpenSearch k-NN `#74` / `JDK-8352116`、Netty `#16606` | `jcmd GC.heap_dump`、async-profiler |
| 第 6 章 | 上线前与故障时怎样按量化阈值逐项排查？ | 12 条含命令、阈值与处置的排障清单 | `jcmd`、`-Xcheck:jni`、JFR |

---

## 第 1 章 · 结构：JNI 线程状态机、句柄表布局与原生越界

Java 代码运行在托管堆与精确 GC 护栏内，对象随时可被搬移；C/C++ 库只认原始虚拟地址与原生 ABI。JNI 作为两者的胶水层，在每次跨越边界时都写入两类结构性开销：线程状态机同步与间接句柄封装。

### 1.1 `_thread_in_Java` ↔ `_thread_in_native` ↔ `_thread_in_vm` 状态机

原生代码可能长时间阻塞在 `read()`、`epoll_wait()` 或密集密码学运算中，无法定期轮询 JVM 安全点。HotSpot 将「处于 `_thread_in_native` 且已锚定 `last_Java_frame` 的线程」视为安全点安全态（safepoint-safe）：只要该线程在返回 Java 前不直接解引用裸 `oop`，GC 即可扫描其已锚定的 Java 栈帧并自由搬移堆对象。

`src/hotspot/share/runtime/interfaceSupport.inline.hpp` 的 `ThreadStateTransition` 定义了三条迁移路径[[2]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/interfaceSupport.inline.hpp)：

1. **Java 进 Native**：包装桩先将栈指针、帧指针和返回 PC 写入 `JavaThread::_anchor` 并登记 `OopMapSet`，再置 `_thread_in_native`，去程无需 `StoreLoad` 屏障。
2. **Native 回调 VM**：经 `JNIEnv*` 调用非叶子 JNI 函数命中 `JNI_ENTRY`，`ThreadInVMfromNative` 构造时切 `_thread_in_vm`，析构时先 `make_walkable()` + `storestore()` 再回 `_thread_in_native`。
3. **Native 回 Java/VM**：全链路最昂贵的同步点（`interfaceSupport.inline.hpp:96-108`）：

```cpp
// src/hotspot/share/runtime/interfaceSupport.inline.hpp (OpenJDK 27)
static inline void transition_from_native(JavaThread *thread, JavaThreadState to, bool check_asyncs = true) {
  if (!UseSystemMemoryBarrier) thread->set_thread_state_fence(_thread_in_vm);
  else                         thread->set_thread_state(_thread_in_vm);
  SafepointMechanism::process_if_requested_with_exit_check(thread, to != _thread_in_Java ? false : check_asyncs);
  thread->set_thread_state(to);
}
```

这里存在 Dekker 内存排序约束：VM 发起安全点先写轮询位再读线程状态，原生返回先写状态再读轮询位。x86-64 TSO 下 Store Buffer 允许 store-load 重排，OpenJDK 27 默认 `UseSystemMemoryBarrier = false`，每次 Native 返回均发射全屏障（约 20–25 周期）再查安全点；设 `UseSystemMemoryBarrier = true` 可在 Linux 上借 `membarrier(2)` IPI 降级热路径，但会提高安全点发起端内核开销。另外，虚拟线程（JVM-12）在 `continuationFreezeThaw.cpp` 遍历遇到 JNI 或 FFM Upcall 帧时仍返回 `freeze_pinned_native`，阻塞型原生调用会持续占死载体 OS 线程。

![JNI 调用线程状态机与双态安全点检查路径](assets/19-jni-ffm-memory-segment-linker/fig-02.svg)

### 1.2 `JNIHandleBlock` 与 `OopStorage`：三类引用的二进制布局与泄漏开销

原生代码持有的是指向句柄槽的间接指针 `jobject`（`oop*`），GC 搬移对象时原地更新槽内 `oop`，保持外部 `jobject` 稳定。OpenJDK 27 在 `src/hotspot/share/runtime/jniHandles.hpp:67-82` 利用对齐指针最低 2 位 `TypeTag` 零查表区分三类句柄[[3]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/jniHandles.hpp)：

- **局部引用（`local = 0b00`）**：指向线程私有 `JNIHandleBlock` 数组槽，绑定当前原生帧或 `PushLocalFrame`/`PopLocalFrame`，返回 Java 时批量置 `_top = 0` 回收。
- **弱全局引用（`weak_global = 0b01`）**：指向全局 `OopStorage`（`JNI Weak`，计入 NMT `mtInternal`），走 `NativeAccess<ON_PHANTOM_OOP_REF>::oop_store`[[4]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/jniHandles.cpp)。不阻止对象回收，但槽位本身仍需 `DeleteWeakGlobalRef` 归还。
- **强全局引用（`global = 0b10`）**：指向全局 `OopStorage`（`JNI Global`，计入 `mtInternal`），作为强 GC Root 被 `JNIHandles::oops_do` 遍历，直至显式 `DeleteGlobalRef`[[4]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/jniHandles.cpp)。

查看 `jniHandles.hpp:137-156` 在 64 位 LP64 下的精确结构[[3]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/jniHandles.hpp)：

```cpp
// src/hotspot/share/runtime/jniHandles.hpp (OpenJDK 27)
class JNIHandleBlock : public CHeapObj<mtInternal> {
 private:
  enum SomeConstants { block_size_in_oops = 32 }; // 每块 32 槽
  uintptr_t       _handles[block_size_in_oops];   // 256 B
  int             _top;                           // 4 B
  int             _allocate_before_rebuild;       // 4 B
  JNIHandleBlock* _next;                          // 8 B
  JNIHandleBlock* _last;                          // 8 B
  JNIHandleBlock* _pop_frame_link;                // 8 B
  uintptr_t*      _free_list;                     // 8 B
};
```

单块 `JNIHandleBlock` 净占 296 B（`256 + 40`），glibc `ptmalloc` 补齐 8 B 块头并 16 B 对齐后占 304 B，折合 9.50 B/槽；全局引用 `OopStorage::Block` 每块 64 槽（`BitsPerWord`），载荷 512 B 加 64 B 元数据共 576 B，折合 9.00 B/槽。

![JNIHandleBlock 与低两位标签的内存剖面](assets/19-jni-ffm-memory-segment-linker/fig-03.svg)

与 Android ART 硬限局部表不同，HotSpot 的 `JNIHandleBlock::allocate_handle`（`jniHandles.cpp:419-511`）在写满 32 槽且 `_free_list` 为空时调用 `rebuild_free_list()`：若空闲槽低于总容量一半，按公式

$$
\text{blocks\_to\_append} = \left\lceil \frac{32 B - 2 F}{32} \right\rceil
$$

追加新块并挂接 `_next` 链表（$`B`$ 为当前块数、$`F`$ 为已删除槽数）[[4]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/jniHandles.cpp)。`jni_EnsureLocalCapacity` 与 `jni_PushLocalFrame` 仅校对入参不超 `MaxJNILocalCapacity`（`globals.hpp` 默认 65,536），对原生循环中漏调 `DeleteLocalRef` 或 `AttachCurrentThread` 常驻线程的静默扩张毫无阻拦[[1]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/prims/jni.cpp)。复算脚本（`calc/19.py`）给出单线程不同泄漏规模的综合代价：

| 泄漏局部引用数 | `JNIHandleBlock` 块数 | C 堆净结构 | glibc 分配（9.50 B/槽） | 滞留堆对象（按 1 KiB/对象） | 根扫描增量（按 8 ns/槽） |
|---:|---:|---:|---:|---:|---:|
| 32 | 1 | 0.3 KiB | 0.3 KiB | 0.03 MiB | <0.001 ms |
| 1,024 | 32 | 9.2 KiB | 9.5 KiB | 1.00 MiB | 0.008 ms |
| 65,536（默认上限） | 2,048 | 592.0 KiB | 608.0 KiB | 64.00 MiB | 0.524 ms |
| 1,000,000 | 31,250 | 9,033.2 KiB | 9,277.3 KiB | 976.56 MiB | 8.000 ms |

可见 100 万条局部句柄仅占 9.06 MiB C 堆，却可钉死近 1 GiB Java 堆对象并让每次根扫描多出 8.000 ms 停顿。强全局引用泄漏更具破坏力：若原生库以 `NewGlobalRef` 缓存动态 `ClassLoader` 加载的 `jclass`，按每次插件重载 12 MiB 元空间计，100 次重载即永久锁死 1.17 GiB Metaspace[[22]](https://github.com/netty/netty/issues/13480)。

### 1.3 原生越界、`SIGSEGV` 与 `-Xcheck:jni` 的防护边界

C 代码对 `GetPrimitiveArrayCritical` 或 `GetDirectBufferAddress` 裸指针越界写入时，若踩坏相邻对象的 `markWord` 或 `narrowKlass`，往往延迟到后续 GC 或锁膨胀时才在无关线程爆出 `SIGSEGV`。另一高发缺陷是在异常未决时跳过 `ExceptionCheck()` 继续调用 JNI。HotSpot 在 `jniCheck.cpp` 中提供 `-Xcheck:jni`（`CheckJNICalls = true`），替换虚表拦截未决异常、跨线程误用 `JNIEnv*`、临界区内嵌套调用其他 JNI 函数及拷贝缓冲区首尾哨兵覆写；但其额外校验开销通常仅适合测试或灰度节点，且无法拦住原生侧拿到裸指针后的任意指针算术越界。

---

## 第 2 章 · 时序：临界区在五大收集器的分化与 Handshake 释放协议

把大块 Java 数组交给原生库时，JNI 开发者长期面对两难：用 `GetByteArrayElements` 被拷贝拖垮内存带宽，用 `GetPrimitiveArrayCritical` 又可能阻塞垃圾回收。看懂 OpenJDK 27 中各收集器对 `pin_object` 的实现分化，以及 FFM `SharedSession` 如何以 Handshake 替代锁保护并发堆外读取，是掌控跨语言尾延迟的核心。

### 2.1 `GetByteArrayElements` 强制拷贝 vs `GetByteArrayRegion` vs 临界访问

OpenJDK 27 `src/hotspot/share/prims/jni.cpp:2440-2472` 中，`DEFINE_GETSCALARARRAYELEMENTS` 对所有非空基本类型数组无条件分配 C 堆副本并调用 `arraycopy_to_native`（`*isCopy` 恒为 `JNI_TRUE`）[[1]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/prims/jni.cpp)：

```cpp
// src/hotspot/share/prims/jni.cpp (OpenJDK 27, 节选)
result = NEW_C_HEAP_ARRAY_RETURN_NULL(ElementType, len, mtInternal);
if (result != nullptr) {
  ArrayAccess<>::arraycopy_to_native(a, typeArrayOopDesc::element_offset<ElementType>(0), result, len);
  if (isCopy) *isCopy = JNI_TRUE;
}
```

默认 `ReleaseByteArrayElements(..., 0)` 还会全量拷回 Java 堆并 `free`，构成「1 次 `malloc` + 2 次全量 `memcpy` + 1 次 `free`」（仅 `JNI_ABORT` 可省回拷）。若只需小块读写，`GetByteArrayRegion` 拷入 C 栈定长缓冲可省掉堆分配并减半拷贝。另需留意 `jni_GetStringCritical`（`jni.cpp:2861-2900`）：受 Compact Strings（JVM-03）影响，仅 UTF-16 字符串走零拷贝钉住；常见 Latin1 字符串仍会分配 C 堆 `jchar[s_len + 1]` 逐字节膨胀拷贝并返回 `*isCopy = JNI_TRUE`[[1]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/prims/jni.cpp)。

按单路 32.0 GiB/s 有效 `memcpy` 带宽与 45.0 ns `malloc`+`free` 基线复算（`calc/19.py`）：

| 数组载荷 | 调用频次 | `GetByteArrayElements`（2×拷贝+分配） | `Elements` 带宽 | `GetByteArrayRegion`（1×拷贝） | `Region` 带宽 | `Critical` / FFM `critical(true)` |
|---:|---:|---:|---:|---:|---:|---:|
| 64 B | 100,000 次/秒 | 48.7 ns | 0.01 GiB/s | 1.9 ns | 0.01 GiB/s | 0 ns |
| 4 KiB | 100,000 次/秒 | 283.4 ns | 0.76 GiB/s | 119.2 ns | 0.38 GiB/s | 0 ns |
| 64 KiB | 50,000 次/秒 | 3,859.7 ns | 6.10 GiB/s | 1,907.3 ns | 3.05 GiB/s | 0 ns |
| 1 MiB | 10,000 次/秒 | 61,080.2 ns | 19.53 GiB/s | 30,517.6 ns | 9.77 GiB/s | 0 ns |
| 16 MiB | 1,000 次/秒 | 976,607.5 ns | 31.25 GiB/s | 488,281.2 ns | 15.62 GiB/s | 0 ns |

64 B 小包下 `GetByteArrayElements` 92% 耗时浪费在 `malloc`/`free`，改用 `GetByteArrayRegion` 即可降至 1.9 ns；而 1–16 MiB 大载荷下双向拷贝会吃掉 19.53–31.25 GiB/s 内存带宽，迫使压缩与向量库转向 `GetPrimitiveArrayCritical`。

### 2.2 五大收集器对 `CollectedHeap::pin_object` 的三路分化

`jni_GetPrimitiveArrayCritical`（`jni.cpp:2830-2849`）先推迟 JVMTI 挂起（`enter_jni_deferred_suspension`），再调用多态接口 `Universe::heap()->pin_object(thread, a())`，直接返回 `arrayOop(a())->base(type)` 并置 `*isCopy = JNI_FALSE`[[1]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/prims/jni.cpp)。OpenJDK 27 五大收集器对 `pin_object` 分化为三类机制：

1. **全局阻断型（Serial / Parallel，Dekker 版 `GCLocker`）**：`SerialHeap` 与 `ParallelScavengeHeap` 均调 `GCLocker::enter(thread)`[[5]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/shared/gcLocker.cpp)。JVM-13 已述旧版 G1 `GCLocker` 假 OOM（CleverTap 181 GB 堆），Shipilëv 在《JVM Anatomy Quark #9》亦剖析其停顿机理[[21]](https://shipilev.net/jvm/anatomy-quarks/9-jni-critical-gclocker/)。JDK 25 借 `JDK-8192647`（PR `#23367`）将 `GCLocker` 重写为 Dekker 二元屏障协议，又在 `JDK-8352116`（PR `#24407`）引入专用 `JNICritical_lock` 解开 `Heap_lock`/JVMTI 死锁[[26]](https://github.com/openjdk/jdk/pull/23367)[[27]](https://github.com/openjdk/jdk/pull/24407)。进临界区先递增 `_jni_active_critical` + `fence()` 再查 `_is_gc_request_pending`；发起 GC 时 `block()` 持 `JNICritical_lock` 置位并自旋等全部临界线程退出。饥饿 OOM 已消，但任意 $`t_c`$ 毫秒临界区仍推迟全局 GC $`t_c`$ 毫秒：按 2.0 GiB/s 分配、余 128 MiB Eden（62.5 ms 耗尽）复算，临界区占 150.0 ms / 500.0 ms 时其他分配线程停顿 87.5 ms / 437.5 ms。
2. **单区钉住型（G1 / Shenandoah）**：JDK 22 JEP 423 移除 G1 上的 `GCLocker`[[18]](https://openjdk.org/jeps/423)。`g1CollectedHeap.inline.hpp:245-260` 直接在每线程 `G1RegionPinCache` 增减目标 Region 计数（同区配对纯碰 L1，零原子指令），仅换区或 GC 预疏散 `flush()` 汇总；GC 照常疏散其余区[[6]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/g1/g1CollectedHeap.inline.hpp)。Shenandoah 同理调 `record_pin()`。32 GiB G1 堆（2,048 个 16 MiB Region）中单区仅占 0.049%（99.951% 照常回收，全局阻塞 0.0 ms）；但 256 个不同区被长钉仍占 4,096 MiB（12.500%），漏调 `Release` 则永久锁死该区。
3. **转折停顿阻断型（分代 ZGC，`ZJNICritical`）**：ZGC 在 `MarkStart` / `RelocateStart` 停顿需翻转全局染色 `bad_mask`（JVM-16），等价于全堆移动。`zJNICritical.cpp` 以有符号原子 `_count` 协调：`>= 0` 为临界线程数，`block()` CAS 翻为 `-(count + 1)` 排空并拦新进线程记入 `JNI Critical Stall`，归 `-1` 后执行转折停顿，结束后 `unblock()` 归 `0`[[7]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/z/zJNICritical.cpp)。

![五大收集器对 JNI 临界区的钉住与阻塞机制对照](assets/19-jni-ffm-memory-segment-linker/fig-04.svg)

### 2.3 FFM `SharedSession` 关闭协议：`ScopedMemoryAccess` 与 Thread-Local Handshake

FFM 允许多个线程在热路径仅靠普通非易失读（`checkValidStateRaw()` 检查 `state < OPEN`）零锁并发读取同一堆外 `MemorySegment`，同时允许任意线程调用 `Arena.close()` 即刻 `free`/`munmap` 而绝不发生释放后用崩溃。核心在于把同步成本全部转移至低频的 `SharedSession::justClose()`（`SharedSession.java:83-93`）[[14]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/jdk/internal/foreign/SharedSession.java)：

```java
// src/java.base/share/classes/jdk/internal/foreign/SharedSession.java (OpenJDK 27)
void justClose() {
    int acquireCount = (int) ACQUIRE_COUNT.compareAndExchange(this, 0, CLOSED_ACQUIRE_COUNT);
    if (acquireCount < 0) throw sharedSessionAlreadyClosed();
    else if (acquireCount > 0) throw alreadyAcquired(acquireCount);
    STATE.setVolatile(this, CLOSED);
    SCOPED_MEMORY_ACCESS.closeScope(this, ALREADY_CLOSED);
}
```

配合 `src/hotspot/share/prims/scopedMemoryAccess.cpp`，关闭按四步推进[[12]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/prims/scopedMemoryAccess.cpp)：

1. **排他 CAS 与发布关闭态**：将 `ACQUIRE_COUNT` 由 `0` 原子换为 `-1`（若被 Downcall 借用则抛 `IllegalStateException`），再 `setVolatile` 置 `STATE = CLOSED`。
2. **全线程局部握手（`Handshake::execute`）**：向全部活跃 Java 线程发起 `CloseScopedMemoryHandshakeClosure`，借握手内存栅栏保证全局可见 `STATE == CLOSED`。
3. **三路分类处置（含 `JDK-8335480` 窄化）**：目标线程停在轮询点后，若正处 `java.base` 内 `@Scoped` 访问帧且局部变量匹配目标 `session`，挂接 `ScopedAsyncExceptionHandshakeClosure` 并递增 `_async_exceptions`，强制其恢复前抛异常退栈；若不在 `@Scoped` 内但栈顶编译帧 `nmethod->has_scoped_access()` 为真（防 C2 循环外提检查后停在 Strip-Mining 安全点），仅逆优化该帧；对普通无关业务帧一离 `java.base` 即止遍历、零逆优化放行——这正是 JVM-08 复盘的 Apache Lucene / `lusearch` 退化（JDK 21 慢 54.42%、Solr 慢 3 倍）的根治机制。
4. **排空异步异常后再 `free`**：关闭线程在 `ThreadBlockInVM` 态以 `SpinYield` 等到 `async_exceptions.load_acquire() == 0`，再执行底层 `Unsafe.freeMemory` 或 `munmap`。

![SharedSession 关闭靠 Handshake 防释放后用](assets/19-jni-ffm-memory-segment-linker/fig-05.svg)

即便省去无关线程逆优化，全局 Handshake 成本仍随活跃线程数 $`T`$ 线性增长。按基础协调 8.0 μs、OpenJDK 27 每线程握手 1.2 μs（JDK 21 无窄化 4.5 μs）对照 `Arena.ofConfined().close()`（0.05 μs）复算（`calc/19.py`）：

| 活跃 Java 线程数 $`T`$ | JDK 27 `SharedSession.close()` | 相对 `Confined` 倍数 | JDK 21 关闭（无 `JDK-8335480`） | 1,000 次关闭/秒握手 CPU（JDK 27） |
|---:|---:|---:|---:|---:|
| 16 | 27.2 μs | 544× | 80.0 μs | 19.2 ms/s |
| 64 | 84.8 μs | 1,696× | 296.0 μs | 76.8 ms/s |
| 128 | 161.6 μs | 3,232× | 584.0 μs | 153.6 ms/s |
| 256 | 315.2 μs | 6,304× | 1,160.0 μs | 307.2 ms/s |
| 1,024 | 1,236.8 μs | 24,736× | 4,616.0 μs | 1,228.8 ms/s（1.23 核） |

结果指向一条清晰边界：`Arena.ofShared()` 适合长生命周期、高频读、低频关的共享段（如 mmap 索引与大块池），绝不适合充当高 QPS 请求级一次性缓冲区。

---

## 第 3 章 · 成本：FFM 四类 Arena、`DowncallLinker` 与 `UpcallLinker` 汇编剖析

JDK 22 转正的 JEP 454（Foreign Function & Memory API）从内存模型与调用链接两层重写了原生互操作：内存侧以 64 位寻址的 `MemorySegment` + `Arena` 替代上限 2 GiB 的 `ByteBuffer` 与无护栏的 `Unsafe`；调用侧以动态生成的原生 Stub 取代手写 C 胶水[[17]](https://openjdk.org/jeps/454)。

### 3.1 四类 `Arena` 的生命周期与 `-XX:MaxDirectMemorySize` 配额分化

`java.lang.foreign.Arena` 提供四种内建实现，分别绑定四类 `MemorySessionImpl`[[13]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/lang/foreign/Arena.java)：

- **`Arena.ofConfined()`（`ConfinedSession`）**：仅限创建线程读写与关闭，跨线程即抛 `WrongThreadException`。关闭仅平写 `state = CLOSED` 与 `free`（~0.05 μs，零握手）；其 `ConfinedResourceList` 将首项单独置于 `cache` 字段以辅助 C2 逃逸分析标量替换。
- **`Arena.ofShared()`（`SharedSession`）**：任意线程无锁并发读，单线程胜出关闭并走 `ScopedMemoryAccess` Handshake 后确定性释放[[14]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/jdk/internal/foreign/SharedSession.java)。
- **`Arena.ofAuto()`（`ImplicitSession`）**：`state` 锁定 `NONCLOSEABLE` 并注册 `CleanerFactory.cleaner()`，不可显式关闭，回收语义与 `DirectByteBuffer` 一致（JVM-18）。
- **`Arena.global()`（`GlobalSession`）**：进程级永生单例，`@Stable` 状态经 C2 折叠可完全消除存活检查，用于常驻符号表与单例 `UpcallStub`。

运维排查极易遗漏 `ArenaImpl.java:35-38` 的配额差异[[15]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/jdk/internal/foreign/ArenaImpl.java)：`shouldReserveMemory = session instanceof ImplicitSession`。结合 `SegmentFactories.java` 可确认，仅有 `Arena.ofAuto()` 会调用 `NIO_ACCESS.reserveMemory` 计入 `-XX:MaxDirectMemorySize` 并触发 `System.gc()` 兜底；`ofConfined`、`ofShared` 与 `global` 均绕过直接内存配额直调 `Unsafe.allocateMemory`（`os::malloc`）。若业务漏关显式 `Arena`，JVM 不会抛 `OutOfMemoryError: Direct buffer memory`，而是直接推高进程 RSS 直至撞穿容器 cgroup 限额。此外，当请求对齐大于 64 位 `MAX_MALLOC_ALIGN`（16 B）时，分配器会多申请 `byteAlignment - 16` 字节做向上对齐。

![FFM 四类 Arena 生命周期与原生内存释放边界](assets/19-jni-ffm-memory-segment-linker/fig-06.svg)

### 3.2 `DowncallLinker` 与 `Linker.Option.critical(true)`：汇编路径与周期成本

调用 `Linker.nativeLinker().downcallHandle(...)` 时，Java 侧 `DowncallLinker` 经 `BindingSpecializer` 特化字节码适配 `MethodHandle`，并调用 `NativeEntryPoint.makeDowncallStub` 进入 HotSpot `downcallLinker_x86_64.cpp:36-84`，在 CodeCache 中生成 `nep_invoker_blob` 原生桩[[9]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/cpu/x86/downcallLinker_x86_64.cpp)[[11]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/prims/foreignGlobals.cpp)。每桩代码区按 `256 + 16 * num_args` 字节预算（4 参数桩代码 320 B，加约 192 B 头并 64 B 对齐后占 512 B；1,000 条不同签名桩总占 500.0 KiB `non-nmethods` CodeCache，且同构 ABI 签名共享缓存）。

`_needs_transition` 将汇编生成切为两条路径（`downcallLinker_x86_64.cpp:230-338`）[[9]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/cpu/x86/downcallLinker_x86_64.cpp)：

- **标准 `downcallHandle`（`_needs_transition = true`）**：锚定 `last_Java_frame` 与 `OopMap` → 写 `_thread_in_native` → `ArgumentShuffle` 直接把 Java 寄存器洗牌为 C ABI 寄存器（无 `JNIEnv*`/`jobject` 包装）→ 可选 `capture_state_pre/post` 保存 `errno`/`GetLastError`[[8]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/prims/downcallLinker.cpp) → `call target_address` → 写 `_thread_in_native_trans` + 全内存屏障 + `safepoint_poll` + 回 `_thread_in_Java`。
- **`Linker.Option.critical(false/true)`（`_needs_transition = false`）**：跳过全部切态、`OopMap`、全屏障与轮询，全程留在 `_thread_in_Java`。`critical(true)` 将堆 `MemorySegment` 拆作 `(oop, offset)`，`add_offsets_to_oops` 仅发射 1 条 `addptr(reg_oop, reg_offset)` 直交 C 函数[[9]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/cpu/x86/downcallLinker_x86_64.cpp)。因入参已过读屏障（ZGC 下已去色）且线程无安全点轮询，GC 无法在窗口内搬移对象，兼得零拷贝、零 `GCLocker` 与零全屏障。

![DowncallLinker 标准与 critical 汇编路径对比](assets/19-jni-ffm-memory-segment-linker/fig-07.svg)

按 3.0 GHz x86-64 周期模型复算空叶 C 调用的跨界开销（`calc/19.py`）：

| 调用路径 | 估算周期（3.0 GHz） | 单次跨界延迟 | 单核理论吞吐 | 相对 JNI 加速比 | 允许阻塞 / Upcall | 直传 Java 堆数组 |
|---|---:|---:|---:|---:|---|---|
| JNI 标准调用（含 `JNIEnv*`/局部帧/屏障） | 60 cyc | 20.00 ns | 50.0 M 次/秒 | 1.00× | 是 | 需拷贝或临界钉住 |
| FFM 标准 `downcallHandle` | 42 cyc | 14.00 ns | 71.4 M 次/秒 | 1.43× | 是 | 否 |
| FFM `Linker.Option.critical(false)` | 12 cyc | 4.00 ns | 250.0 M 次/秒 | 5.00× | 否 | 否 |
| FFM `Linker.Option.critical(true)`（1 堆段） | 13 cyc | 4.33 ns | 230.8 M 次/秒 | 4.62× | 否 | 是（单条 `addptr`） |

代价边界同样刚性：若将耗时数毫秒或阻塞型 C 函数标成 `critical`，线程停在 `_thread_in_Java` 不响应安全点，会直接拖死全进程 TTSP；若在 `critical` 中反向触发 `UpcallStub`，`UpcallLinker::on_entry` 的 `guarantee(thread->thread_state() == _thread_in_native)` 会直接令进程致命退出[[10]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/prims/upcallLinker.cpp)。以下示范可直接在 OpenJDK 27 运行：

```java
import java.lang.foreign.*;
import java.lang.invoke.MethodHandle;

public final class FfmBoundaryDemo {
    private static final Linker LINKER = Linker.nativeLinker();
    private static final SymbolLookup STDLIB = LINKER.defaultLookup();
    private static final MethodHandle MEMCMP = LINKER.downcallHandle(
            STDLIB.findOrThrow("memcmp"),
            FunctionDescriptor.of(ValueLayout.JAVA_INT,
                    ValueLayout.ADDRESS, ValueLayout.ADDRESS, ValueLayout.JAVA_LONG),
            Linker.Option.critical(true));

    public static int compareHeapBytes(byte[] a, byte[] b) throws Throwable {
        return (int) MEMCMP.invokeExact(
                MemorySegment.ofArray(a), MemorySegment.ofArray(b), (long) Math.min(a.length, b.length));
    }

    public static void confinedOffHeapExample(int bytes) {
        try (Arena arena = Arena.ofConfined()) {
            MemorySegment buf = arena.allocate(bytes, 64);
            buf.set(ValueLayout.JAVA_LONG, 0, 0xCAFE_BABE_1234_5678L);
        }
    }
}
```

### 3.3 `UpcallLinker`：原生回调自动挂载与虚拟线程冻结防线

`Linker.upcallStub(MethodHandle target, FunctionDescriptor desc, Arena arena)` 生成可传入 C 的回调指针，并将 `CodeBlob` 与全局引用生命周期绑定到 `arena`。`src/hotspot/share/prims/upcallLinker.cpp:47-138` 处理了三道关键边界[[10]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/prims/upcallLinker.cpp)：其一，非 JVM 创建的原生 pthread 回调进入时，`maybe_attach_and_get_thread()` 自动执行 `AttachCurrentThreadAsDaemon` 并存入 `thread_local UpcallContext`，在 pthread 退出销毁 TLS 时自动 `DetachCurrentThread` 防线程泄漏；其二，`on_entry` 预先分配临时 `JNIHandleBlock`、在 macOS AArch64 切 `WXWrite` 后切回 `_thread_in_Java`，若 Java 目标抛未捕获异常则经 `handle_uncaught_exception` 调用 `fatal()` 终止进程，因此回调边界内需自行捕获异常；其三，`upcallLinker_x86_64.cpp:297-301` 以 `push_cont_fastpath()`/`pop_cont_fastpath()` 包裹 Java 调用，修复了 `JDK-8322962`（PR `#17964`）中虚拟线程在全编译 Upcall 栈帧 `yield` 时误走冻结快路径将原生帧拷入堆上的缺陷[[30]](https://github.com/openjdk/jdk/pull/17964)。

---

## 第 4 章 · 演进与选型：JEP 472 原生权限收敛与工程决策矩阵

从 JDK 22 到 JDK 27，平台围绕「默认完整性」连续落地三项 JEP，将长期绕过模块护栏的堆外内存与原生代码入口统一收口：

- **JEP 454（JDK 22，2024）**：转正 FFM 并为 `Linker.downcallHandle`、`Linker.upcallStub`、`AddressLayout.withTargetLayout`、`MemorySegment.reinterpret` 与 `SymbolLookup.libraryLookup` 全部标注 `@Restricted`[[17]](https://openjdk.org/jeps/454)。
- **JEP 471（JDK 23，2024）**：弃用 `sun.misc.Unsafe` 全部 79 个内存访问方法，推动 Netty、Lucene 等框架迁向 `VarHandle` 与 `MemorySegment`[[20]](https://openjdk.org/jeps/471)。
- **JEP 472（JDK 24，2025）**：将 `System.load`/`loadLibrary` 与所有 JNI `native` 方法首次绑定纳入与 FFM 同一套受限门禁[[19]](https://openjdk.org/jeps/472)。

查看 OpenJDK 27 `src/java.base/share/classes/java/lang/Module.java:294-336` 与 `arguments.cpp:1971-1978`[[16]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/lang/Module.java)：`--enable-native-access=M1,M2`（支持 `ALL-UNNAMED` 及可执行 JAR 清单 `Enable-Native-Access`）按模块点亮 `enableNativeAccess` 标志位；未授权模块受 `--illegal-native-access=allow|warn|deny` 管控，OpenJDK 27 默认 `warn`（每模块首次调用打印 4 行来源告警后 CAS 置位止刷），设 `deny` 则立刻抛 `IllegalCallerException`。由于普通 `Arena` 分配不受限，而经 FFM 直调 libc `malloc`/`free` 或 `reinterpret` 属 `@Restricted`，框架在未获授权时被迫退回次优堆外释放引擎——安全策略与内存确定性由此直接耦合。

![跨语言调用与堆外释放选型决策树](assets/19-jni-ffm-memory-segment-linker/fig-08.svg)

| 场景维度 | 推荐方案 | 量化依据与护栏 | 高危反模式 |
|---|---|---|---|
| 存量 JDK 17 或重 C++ 封装 | 保留 JNI + ≤64 KiB 用 `GetByteArrayRegion`，或升 JDK 22+ 配 G1 JEP 423 | 4 KiB 拷贝 119.2 ns；G1 单区钉住占 32 GiB 堆 0.049% | Serial/Parallel 或 JDK 17 G1 下长临界区持 `GetPrimitiveArrayCritical` |
| JDK 22+ 极短叶函数（<10 μs） | FFM `Linker.Option.critical(true/false)` | 12–13 周期（~4 ns），快 JNI 4.62–5.00×，零拷贝传堆数组 | 对阻塞 I/O、持锁或触发 Upcall 的函数启用 `critical` |
| JDK 22+ 常规/阻塞 C 库 | FFM 标准 `downcallHandle` + `captureCallState("errno")` | 42 周期（~14 ns），支持安全点与 Upcall | 虚拟线程内高频直调阻塞 C 函数致载体钉住 |
| 请求级单线程临时堆外缓冲 | `try (Arena a = Arena.ofConfined())` / `SlicingAllocator` | 关闭 ~0.05 μs、零 Handshake、退出即 `free` | 漏关显式 `Arena`（绕过 `MaxDirectMemorySize` 直撞容器 OOM） |
| 跨线程共享长生命周期缓冲 | 大段低频复用 `Arena.ofShared()` 或持权限池化 `malloc`/`free` | 关闭压至 <10 次/秒，单次 128 线程握手 161.6 μs | 每请求建拆 `Arena.ofShared()` 引发全局 Handshake 风暴 |
| JDK 25+ 容器微服务部署 | 显式授予模块级 `--enable-native-access` | 允许 Netty 等框架走确定性释放，避开 Cleaner 积压 | 缺权限退回延迟清理配低 `MaxRAMPercentage` 致 `exit 137` |

---

## 第 5 章 · 典型故障与公开事故：句柄死环、临界停顿与权限退化

跨语言边界的线上故障鲜少抛出直观堆栈，更多表现为 Metaspace 单调爬升、集群心跳超时踢节点，或容器在无 `OutOfMemoryError` 记录下被内核 `exit code 137` 直接终止。

![JNI 全局引用死环与未授原生权限退化故障域](assets/19-jni-ffm-memory-segment-linker/fig-09.svg)

### 5.1 【公开事故】Netty（`netty-resolver-dns-native-macos`）：`NewGlobalRef` 强锚定 `ClassLoader` 致 Metaspace 永久泄漏（2023）

2023 年 7 月，用户在 Netty `#13480`（Netty 4.1.94.Final / `reactor-netty:1.1.8`）报告：在 Gradle 插件等反复建拆动态 `ClassLoader` 的 JVM 中，加载 `netty-resolver-dns-native-macos` 后，业务放手引用仍无法卸载 `ClassLoader`，Metaspace 单调膨胀[[22]](https://github.com/netty/netty/issues/13480)。

根因是一条封闭的 JNI 强引用死环：动态 `ClassLoader` 加载原生库后，只有当该 `ClassLoader` 被 GC 回收才会卸载原生库并触发 `JNI_OnUnLoad`；但原生库在初始化时经 `NETTY_JNI_UTIL_LOAD_CLASS` 对 `io.netty.resolver.dns.macos.DnsResolver` 调用 `NewGlobalRef`，将其写入 `JNIHandles::_global_handles`（`OopStorage` 强 GC Root），而 `DnsResolver.class` 又强引用其定义 `ClassLoader`。由此结成「`ClassLoader` → 原生库 → `NewGlobalRef(DnsResolver.class)` → `ClassLoader`」死环。维护者初版 PR `#13481` 仅在 `JNI_OnUnLoad` 补写 `DeleteGlobalRef`，经实测完全无效——因 `ClassLoader` 永不卸载，`JNI_OnUnLoad` 永不触发。按每动态类加载器 12 MiB 元数据测算，100 次插件重载即锁死 1.17 GiB Metaspace。最终 Netty PR `#13584`（Netty 4.1.98）将非 JDK 引导类的缓存改为 `NewWeakGlobalRef` 并在 `JNI_OnUnLoad` 配对调用 `DeleteWeakGlobalRef` 破除死环[[23]](https://github.com/netty/netty/pull/13584)。

### 5.2 【公开事故】OpenSearch k-NN、`zstd-jni` 与 HotSpot：`GetPrimitiveArrayCritical` 持 `GCLocker` 引发停顿、集群驱逐与 `Heap_lock` 死锁（2021–2026）

三份一手记录串联起 `GetPrimitiveArrayCritical` 跨代踩坑与 HotSpot 底层演进：

- **OpenSearch k-NN `#74`（2021）**：社区尝试把向量索引 JNI 中的 `Get<Primitive>ArrayElements` 换成 `GetPrimitiveArrayCritical` 省去拷贝，批量灌入向量时频繁触发 `GCLocker`，致 Netty 分配内存长时间停顿、主从健康检查超时，节点被踢出集群[[24]](https://github.com/opensearch-project/k-NN/issues/74)。
- **`zstd-jni` `#346`（2025）**：`luben/zstd-jni` 的 `byte[]` 压缩接口将整段压缩计算包裹在 `GetPrimitiveArrayCritical` 内，在 JDK 22（JEP 423）前的 G1 运行时高并发下易触发 `GCLocker` 阻塞与提前 OOM；维护者在 2026 年 8 月关闭议题时拒绝增设 C 层 `memcpy` 开销，建议追求最佳性能的用户升级至新版 JDK 以受益于 G1 单区钉住[[25]](https://github.com/luben/zstd-jni/issues/346)。
- **OpenJDK `JDK-8192647`（PR `#23367`）与 `JDK-8352116`（PR `#24407`，2025）**：针对 Serial/Parallel 长期存在的 `Retried waiting for GCLocker too often` 饥饿 OOME，JDK 25 借 PR `#23367` 改写为 Dekker 协议[[26]](https://github.com/openjdk/jdk/pull/23367)；两个月后压测以 2/2,000 复现率暴露 P2 死锁——`GCLocker::block()` 持 `Heap_lock` 等待临界区退出时与 JVMTI 锁序冲突。PR `#24407` 引入独立 `JNICritical_lock` 调整锁序，经 8,000 次迭代验证全绿收口[[5]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/shared/gcLocker.cpp)[[27]](https://github.com/openjdk/jdk/pull/24407)。

### 5.3 【公开事故】Netty 4.2.11 与 Spring Boot 4：未授原生访问权限退回延迟清理致 Kubernetes OOMKilled（2026）

2026 年 4 月，用户在 Netty `#16606` 报告：将 Spring Boot 4.0.4 升至 4.0.5（Netty 4.2.10 → 4.2.11）后，配 `-XX:InitialRAMPercentage=35 -XX:MaxRAMPercentage=35` 的 HTTP 轮询微服务（每 500 ms 拉取大 JSON）在 Kubernetes Pod 重启仅 30 分钟内 RSS 即超旧版稳态，最终无 Java `OutOfMemoryError` 直接触发 `exit code 137`（OOMKilled）；多家升级团队在低核容器（旧版本默认 Serial GC）同步复现[[28]](https://github.com/netty/netty/issues/16606)。

根因串起三条 JDK 24–27 演进线：JEP 471 弃用 `Unsafe` 后，Netty 4.2 首选 FFM 直调系统 `malloc`/`free`（需 `--enable-native-access`）；未授权时退回 FFM `Arena.ofShared()`；而 2026 年 3 月合入的 PR `#16443` 为规避 `UnpooledByteBufAllocator` 高频关闭 `SharedSession` 引发的全局 Handshake 开销，将非池化直接缓冲区改回依赖 GC/Cleaner 延迟释放[[29]](https://github.com/netty/netty/pull/16443)。在堆占比仅 35%、低核容器 GC 回收滞后的条件下，堆外缓冲区迅速堆积撞穿容器限额。官方最终处置：在 JDK 25+ 显式授予 `--enable-native-access=ALL-UNNAMED`（或 `io.netty.common`）走 FFM `malloc`/`free` 确定性释放；无法授权时配 `-Dio.netty.ignoreExpensiveClean=true` 并确保使用 G1（JDK 27 JEP 523 已全环境默认 G1）[[28]](https://github.com/netty/netty/issues/16606)。

### 5.4 【示意】4 GiB 容器在高并发堆外分配下三种 Arena 释放策略的定量对照

以下为按机制构造的示意场景，数字为算例。

设某 OpenJDK 27 容器微服务配额 4 vCPU / 4,096 MiB，设 `-XX:MaxRAMPercentage=35`（堆上限 1,433.6 MiB），JVM 元数据与 OS 占 862.4 MiB，堆外净余量 1,800.0 MiB。服务有 128 条工作线程、稳态并发 64，以 2,000 req/s 分配每请求 64 KiB 堆外缓冲（速率 $`2000 \times 64\text{ KiB/s} = 125.0\text{ MiB/s}`$）。由 `calc/19.py` 对照三种策略：

| 策略方案 | 释放触发机制 | 堆外峰值/稳态 | Handshake 频次与 CPU | 最终结果 |
|---|---|---:|---:|---|
| 方案 A（退回 Cleaner / `Arena.ofAuto()`） | Major GC + Cleaner 异步回收（设间隔 25 s） | 积压 3,125.0 MiB（>1,800.0 MiB） | 0 次/秒（0.00 ms/s） | $`t = 14.4\text{ s}`$ 撞穿 4 GiB 限额，内核 `exit code 137` |
| 方案 B（每请求建拆 `Arena.ofShared()`） | 请求结束调 `SharedSession.close()` | 4.0 MiB（$`64 \times 64\text{ KiB}`$） | 256,000 次/秒；耗 307.2 ms/s（占 4 vCPU 7.68%） | 不泄漏，但高频握手持续制造 P99 尾延迟毛刺 |
| 方案 C（请求级 `ofConfined` / 持权限 `malloc`+`free`） | 单线程 `try-with-resources` 或确定性 `free` | 4.0 MiB | 0 次/秒；关闭耗 0.10 ms/s | 堆外仅为方案 A 积压量 0.13%，零握手零 OOM |

---

## 第 6 章 · Runbook：跨语言边界排障与 FFM 迁移自检清单

- [ ] **检查项 1（排查 JNI 临界区 GC 阻塞）**：开 `-Xlog:gc+jni=debug,gc+alloc=warning` 查 `Thread blocked to start GC` 或旧版 `Retried waiting for GCLocker too often`；阈值：单次 >20 ms 或每分钟 >5 次；处置：升 JDK 22–27 启用 G1 JEP 423 单区钉住，或将长耗时计算迁至堆外 `MemorySegment`。
- [ ] **检查项 2（监测分代 ZGC `JNI Critical Stall`）**：开 `-Xlog:gc+phases=info` 跟踪 `JNI Critical Stall` 与 `Pause Mark/Relocate Start`；阈值：转折停顿 >2 ms 或出现停滞记录；处置：用 async-profiler 定位持临界区原生库，升级至 FFM 或改为短临界区分片。
- [ ] **检查项 3（审计 JNI 局部与全局引用泄漏）**：开 `-XX:NativeMemoryTracking=detail` 跑 `jcmd <pid> VM.native_memory detail` 追 `Internal` 并查 `JNI global refs`；阈值：全局引用单调超 50,000 或单线程 `JNIHandleBlock` 超 2,048 块（>608 KiB）；处置：循环内配对 `PushLocalFrame`/`PopLocalFrame` 或 `DeleteLocalRef`，非引导类改用 `NewWeakGlobalRef` 并于 `JNI_OnUnLoad` 释放。
- [ ] **检查项 4（测试与灰度开启 `-Xcheck:jni` 拦截违规）**：CI 与预发布追加 `-Xcheck:jni`；阈值：出现任一 `WARNING in native method`、临界区嵌套 JNI 调用或未决异常即拦截；处置：补齐 `ExceptionCheck()` 与配对释放修复，防线上随机 `SIGSEGV` 或 GC 死锁。
- [ ] **检查项 5（提前演练 JEP 472 原生权限门禁）**：CI 以 `--illegal-native-access=deny` 启动或汇总 `warn` 告警；阈值：未显式授权原生模块数为 0；处置：按最小权限配 `--enable-native-access=<module>`（非模块化过渡用 `ALL-UNNAMED`），裁剪多余原生依赖。
- [ ] **检查项 6（核查 Netty 4.2+ 在 JDK 25+ 容器的释放引擎）**：检查启动日志受限告警并对比 `jcmd <pid> VM.native_memory summary` 与 cgroup `memory.current`；阈值：堆稳态但 RSS 30 分钟内涨超堆外余量 50%；处置：授予 `--enable-native-access=ALL-UNNAMED`（或 `io.netty.common`）走 FFM `malloc`/`free`，无法授权时临时开 `-Dio.netty.ignoreExpensiveClean=true` 并用 G1。
- [ ] **检查项 7（识别 `Arena.ofShared()` 高频关闭握手风暴）**：开 `-Xlog:handshake=info` 配 async-profiler 查 `ScopedMemoryAccess_closeScope`；阈值：128 线程下关闭握手 >50 次/秒或单次均值 >500 μs；处置：单线程一次性读写改用 `Arena.ofConfined()`，共享段按大块复用低频关闭。
- [ ] **检查项 8（监控绕过 `MaxDirectMemorySize` 的显式 `Arena` 泄漏）**：周期对比 `jcmd <pid> VM.native_memory summary.diff` 与 `BufferPoolMXBean(direct)`；阈值：连续 3 周期原生涨 >10 MiB/分钟而 `direct` 池不变；处置：核查非 `try-with-resources` 包裹的 `Arena` 句柄，增加未关闭追踪与异常分支回收。
- [ ] **检查项 9（校验 `Linker.Option.critical` 时延与回调边界）**：审查全部 `critical(...)` 链接点并开 `-Xlog:safepoint=info` 盯防 TTSP；阈值：目标函数 P99 >10 μs、含阻塞/锁操作或 TTSP >5 ms；处置：立即移除 `critical` 回退标准 `downcallHandle`，避免在 `critical` 内触发 `UpcallStub`。
- [ ] **检查项 10（防范 FFM Stub 撑满 `non-nmethods` CodeCache）**：执行 `jcmd <pid> Compiler.CodeHeap_Analytics` 核对 `nep_invoker_blob` 与 `UpcallStub`；阈值：`non-nmethods` 占用 >75% 或 `UpcallStub` 单调上升；处置：将 `downcallHandle` 缓存为 `static final MethodHandle`，短命 `UpcallStub` 绑定请求级 `Arena`。
- [ ] **检查项 11（核验虚拟线程原生调用载体钉住）**：采集 JFR `jdk.VirtualThreadPinned` 检查 `freeze_pinned_native` 栈；阈值：单次钉住 >20 ms 且并发占比超载体池 25%；处置：将阻塞型 JNI/FFM 调用及带阻塞回调的 Upcall 隔离至独立平台线程池。
- [ ] **检查项 12（验证跨平台 `MemoryLayout` 与 `errno` 捕获）**：在 x86-64/AArch64 CI 核对结构体 `byteSize()` 与 C 侧 `sizeof`，检查 `errno` 调用是否启用 `captureCallState("errno")`；阈值：偏移不一致或直调 `__errno_location` 误读错误码即阻断；处置：用 `jextract` 生成布局并通过 `captureCallState` 捕获原生错误状态。

---

## 延伸阅读

- **本书相邻篇目**：
  - 上一篇：[JVM-18｜堆外内存、I/O 与跨语言边界｜DirectByteBuffer、Cleaner 回收、NIO Selector/epoll 与堆外泄漏治理](./18-direct-memory-nio-epoll-io.md)
  - 关联前篇：[JVM-08｜解释执行与分层 JIT｜逆优化（Uncommon Trap）、栈上替换 OSR 与 Intrinsic 向量化](./08-deoptimization-osr-intrinsics.md)（Lucene `lusearch` 与 `JDK-8335480` 详解）
  - 关联前篇：[JVM-12｜内存模型、锁与虚拟线程｜Virtual Threads、Continuation 冻结/解冻与 synchronized 无 Pinning 演进](./12-virtual-threads-continuations-pinning.md)
  - 关联前篇：[JVM-13｜内存布局、Safepoint 与垃圾回收｜TLAB 指针碰撞、TTSP 停顿根因与线程局部 Handshake](./13-tlab-allocation-safepoint-handshake.md)
  - 下一篇：[JVM-20｜观测、剖析与生产排障｜JFR 零开销事件引擎、协作式采样与 CPU-Time Profiling](./20-jfr-cooperative-cpu-sampling.md)
- **兄弟书在线对照**：
  - [Go 源码长卷](https://zyaochen.github.io/go-source-scroll/)（Go `cgo` 切栈与 `runtime.Pinner` 对照）
  - [Rust 源码长卷](https://zyaochen.github.io/rust-source-scroll/)（编译期所有权 FFI 对照 FFM 运行期 `Arena`）
  - [Python 源码长卷](https://zyaochen.github.io/python-source-scroll/)（CPython C API 引用计数与 PEP 703 并发约束）
  - [Erlang 源码长卷](https://zyaochen.github.io/erlang-source-scroll/)（BEAM Port / NIF / Dirty NIF 调度隔离）
  - [SRE-Runtime](https://zyaochen.github.io/sre-runtime/) 与 [SRE-System](https://zyaochen.github.io/sre-system/)（容器 cgroup OOMKilled 与 `membarrier` 排障）

---

## 参考文献

[1] OpenJDK 27 (`jdk-27.0.1.1-ga`). HotSpot JNI Entry Points, Array Elements & Critical Regions (`src/hotspot/share/prims/jni.cpp`) (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/prims/jni.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/prims/jni.cpp)

[2] OpenJDK 27 (`jdk-27.0.1.1-ga`). HotSpot Thread State Transitions & JNI Entry Macros (`src/hotspot/share/runtime/interfaceSupport.inline.hpp`) (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/interfaceSupport.inline.hpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/interfaceSupport.inline.hpp)

[3] OpenJDK 27 (`jdk-27.0.1.1-ga`). JNIHandles TypeTag & JNIHandleBlock Layout (`src/hotspot/share/runtime/jniHandles.hpp`) (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/jniHandles.hpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/jniHandles.hpp)

[4] OpenJDK 27 (`jdk-27.0.1.1-ga`). JNIHandles OopStorage & JNIHandleBlock Allocation (`src/hotspot/share/runtime/jniHandles.cpp`) (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/jniHandles.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/jniHandles.cpp)

[5] OpenJDK 27 (`jdk-27.0.1.1-ga`). Dekker-Duality GCLocker Implementation (`src/hotspot/share/gc/shared/gcLocker.cpp`) (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/shared/gcLocker.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/shared/gcLocker.cpp)

[6] OpenJDK 27 (`jdk-27.0.1.1-ga`). G1 Region Pinning via Per-Thread Pin Cache (`src/hotspot/share/gc/g1/g1CollectedHeap.inline.hpp`) (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/g1/g1CollectedHeap.inline.hpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/g1/g1CollectedHeap.inline.hpp)

[7] OpenJDK 27 (`jdk-27.0.1.1-ga`). Generational ZGC JNI Critical Blocking (`src/hotspot/share/gc/z/zJNICritical.cpp`) (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/z/zJNICritical.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/gc/z/zJNICritical.cpp)

[8] OpenJDK 27 (`jdk-27.0.1.1-ga`). FFM DowncallLinker State Capture & Heap Offset Addition (`src/hotspot/share/prims/downcallLinker.cpp`) (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/prims/downcallLinker.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/prims/downcallLinker.cpp)

[9] OpenJDK 27 (`jdk-27.0.1.1-ga`). x86-64 FFM Downcall Stub Generator (`src/hotspot/cpu/x86/downcallLinker_x86_64.cpp`) (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/cpu/x86/downcallLinker_x86_64.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/cpu/x86/downcallLinker_x86_64.cpp)

[10] OpenJDK 27 (`jdk-27.0.1.1-ga`). FFM UpcallLinker Thread Attachment & Entry/Exit (`src/hotspot/share/prims/upcallLinker.cpp`) (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/prims/upcallLinker.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/prims/upcallLinker.cpp)

[11] OpenJDK 27 (`jdk-27.0.1.1-ga`). ForeignGlobals ABI Argument Shuffling & Register Spilling (`src/hotspot/share/prims/foreignGlobals.cpp`) (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/prims/foreignGlobals.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/prims/foreignGlobals.cpp)

[12] OpenJDK 27 (`jdk-27.0.1.1-ga`). ScopedMemoryAccess Thread-Local Handshake Scope Closing (`src/hotspot/share/prims/scopedMemoryAccess.cpp`) (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/prims/scopedMemoryAccess.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/prims/scopedMemoryAccess.cpp)

[13] OpenJDK 27 (`jdk-27.0.1.1-ga`). FFM Arena Public API (`src/java.base/share/classes/java/lang/foreign/Arena.java`) (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/lang/foreign/Arena.java](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/lang/foreign/Arena.java)

[14] OpenJDK 27 (`jdk-27.0.1.1-ga`). SharedSession Concurrent Close & ResourceList (`src/java.base/share/classes/jdk/internal/foreign/SharedSession.java`) (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/jdk/internal/foreign/SharedSession.java](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/jdk/internal/foreign/SharedSession.java)

[15] OpenJDK 27 (`jdk-27.0.1.1-ga`). ArenaImpl Direct Memory Reservation Policy (`src/java.base/share/classes/jdk/internal/foreign/ArenaImpl.java`) (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/jdk/internal/foreign/ArenaImpl.java](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/jdk/internal/foreign/ArenaImpl.java)

[16] OpenJDK 27 (`jdk-27.0.1.1-ga`). Module Native Access Enforcement Gate (`src/java.base/share/classes/java/lang/Module.java`) (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/lang/Module.java](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/lang/Module.java)

[17] Maurizio Cimadamore, Jorn Vernee, OpenJDK. JEP 454: Foreign Function & Memory API (2024) [https://openjdk.org/jeps/454](https://openjdk.org/jeps/454)

[18] Thomas Schatzl, OpenJDK. JEP 423: Region Pinning for G1 (2024) [https://openjdk.org/jeps/423](https://openjdk.org/jeps/423)

[19] Ron Pressler, Alex Buckley, OpenJDK. JEP 472: Prepare to Restrict the Use of JNI (2025) [https://openjdk.org/jeps/472](https://openjdk.org/jeps/472)

[20] Ron Pressler, OpenJDK. JEP 471: Deprecate the Memory-Access Methods in sun.misc.Unsafe for Removal (2024) [https://openjdk.org/jeps/471](https://openjdk.org/jeps/471)

[21] Aleksey Shipilëv. JVM Anatomy Quark #9: JNI Critical and GC Locker (2018) [https://shipilev.net/jvm/anatomy-quarks/9-jni-critical-gclocker/](https://shipilev.net/jvm/anatomy-quarks/9-jni-critical-gclocker/)

[22] Silvio Giebl, Norman Maurer, Netty Project. Issue #13480: Classloader memory leak via JNI global references (2023) [https://github.com/netty/netty/issues/13480](https://github.com/netty/netty/issues/13480)

[23] Norman Maurer, Netty Project. PR #13584: Prevent classloader leak via JNI (2023) [https://github.com/netty/netty/pull/13584](https://github.com/netty/netty/pull/13584)

[24] OpenSearch Project (`opensearch-project/k-NN`). Issue #74: Investigate using GetPrimitiveArrayCritical in JNI (2021) [https://github.com/opensearch-project/k-NN/issues/74](https://github.com/opensearch-project/k-NN/issues/74)

[25] Luben Karavelov, `luben/zstd-jni`. Issue #346: Consider warning about longish JNI critical section for the byte[]-based API (2025) [https://github.com/luben/zstd-jni/issues/346](https://github.com/luben/zstd-jni/issues/346)

[26] Albert Mingkun Yang, OpenJDK. PR #23367 (JDK-8192647): GClocker induced GCs can starve threads requiring memory leading to OOME (2025) [https://github.com/openjdk/jdk/pull/23367](https://github.com/openjdk/jdk/pull/23367)

[27] Albert Mingkun Yang, OpenJDK. PR #24407 (JDK-8352116): Deadlock with GCLocker and JVMTI after JDK-8192647 (2025) [https://github.com/openjdk/jdk/pull/24407](https://github.com/openjdk/jdk/pull/24407)

[28] Netty Project. Issue #16606: Potential memory leak after upgrading from 4.2.10 to 4.2.11 (2026) [https://github.com/netty/netty/issues/16606](https://github.com/netty/netty/issues/16606)

[29] Chris Vest, Netty Project. PR #16443: Make unpooled buffers avoid shared arenas (2026) [https://github.com/netty/netty/pull/16443](https://github.com/netty/netty/pull/16443)

[30] Patricio Chilano Mateo, OpenJDK. PR #17964 (JDK-8322962): Upcall stub might go undetected when freezing frames (2024) [https://github.com/openjdk/jdk/pull/17964](https://github.com/openjdk/jdk/pull/17964)

---

上一篇：[JVM-18｜堆外内存、I/O 与跨语言边界｜DirectByteBuffer、Cleaner 回收、NIO Selector/epoll 与堆外泄漏治理](./18-direct-memory-nio-epoll-io.md) · [目录](./README.md) · 下一篇：[JVM-20｜观测、剖析与生产排障｜JFR 零开销事件引擎、协作式采样与 CPU-Time Profiling](./20-jfr-cooperative-cpu-sampling.md)
