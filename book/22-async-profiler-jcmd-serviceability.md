# JVM-22｜观测、剖析与生产排障｜Serviceability、jcmd 诊断矩阵、JVMTI 与 async-profiler 火焰图实战

> **一句话**：线上排障的第一约束是「观测动作本身不制造次生故障」——OpenJDK 27（`jdk-27.0.1.1-ga`）以 Dynamic Attach v2（256 KiB 请求帧）与默认流式响应（`attachStream`）承载 `jcmd` 全套诊断命令，靠两阶段分段堆转储把 64 GiB 堆停顿压低 79.2%，以逐线程 Handshake 快照取代全局 STW 抓取虚拟线程树，并借 JEP 451 告警与 `AlwaysRecordEvolDependencies=true` 收敛动态代理与重定义代价；面向含内核与 Native 帧的无偏多维剖析，`async-profiler` v4 以 `perf_events`/`ctimer` 与 VMStructs 栈遍历绕开 `AsyncGetCallTrace` 失败码，与原生 JFR（JEP 518/509）共同构成低扰动生产排障体系。
>
> 🎯 **这篇文档解决什么问题**：基于 OpenJDK 27（`jdk-27.0.1.1-ga`）一手源码与复算模型，拆解 Dynamic Attach 握手、容器命名空间穿越、`DCmdFactory` 与 45 项 JVMTI 能力矩阵；推演分段并行堆转储、`Thread.dump_to_file` 虚拟线程树、`interp_only_mode` 优化退化与 `async-profiler` 采样拼接；量化停顿、磁盘双倍峰值、百万虚拟线程耗时与采样成本，复盘三起公开事故与大堆排障算例，收束于 12 条 Runbook 核验清单。
>
> 使用方式：全文沿结构、时序、成本、演进四维展开，所有源码路径、默认 Flag 与算例均核对 OpenJDK 27 源码与复算脚本；作为全书收官篇，文末附全书相邻篇与兄弟书阅读路径；文中公开资料核对于 2026 年 12 月。

## 导读 · 先给结论

- **结论 1（Attach v2 扩容 84.78 倍且默认流式回传，跨容器受 PID/Mount/UID 三重边界制约）**：OpenJDK 27 将 Attach 请求上限由 v1 的 3,092 B（最多 3 参数 × 1,024 B）扩至 v2 的 256 KiB（262,144 B），并默认启用 `streaming=1` 流式回写，避免大输出撑爆 `attachStream` 原生缓冲。客户端先读 `/proc/<pid>/status` 核验 `NSpid` 与 `SIGQUIT` 掩码，再按 100 ms 步长线性退避 14 轮（总计 10,500 ms，第 10 轮 5,500 ms 重发第二次 `SIGQUIT`）。
- **结论 2（`jcmd` 命令按同步代价分四级，默认 `GC.heap_dump` 触发 Full GC 与 2 倍磁盘峰值）**：OpenJDK 27 注册的诊断命令可按锁与安全点分为 L0 零停顿轻读（`VM.native_memory`）、L1 局部锁/单线程握手（`Thread.dump_to_file`、`Compiler.CodeHeap_Analytics`）、L2 短全局安全点（`Thread.print`、`GC.class_histogram -all`）与 L3 Full GC 加长 STW（`GC.heap_dump`）。JDK 22 两阶段分段转储将 64 GiB 堆 32 线程停顿由 100.583 s 压至 20.923 s（降 79.2%），但非压缩模式 Phase 2 合并期仍占 128 GiB 磁盘峰值。
- **结论 3（`Thread.dump_to_file -format=json` 以逐线程 Handshake 零 STW 抓全量虚拟线程树，stdout 模式截断于 16,000 B）**：传统 `Thread.print` 触发两次全局 STW 且遗漏未挂载虚拟线程；`Thread.dump_to_file` 遍历 `ThreadContainers.root()` 并经 `GetThreadSnapshotHandshakeClosure` 逐线程局部握手，输出 `formatVersion=2` JSON 与锁归属，Linux 下 20 万虚拟线程耗时 4.5 s（22.5 us/线程）。
- **结论 4（JVMTI 45 项能力代价悬殊：`MethodEntry` 强切解释器降速 9.4 倍，动态热改类已由默认依赖记录止血）**：`jvmtiManageCapabilities.cpp` 划分 25 项 `always`、15 项 `onload`、2 项 `always_solo`（含独占的 `SampledObjectAlloc`）与 3 项 `onload_solo`。开启 `MethodEntry`/`SingleStep` 会经 Handshake 逆优化目标线程全部编译帧，使 60% Java 占比服务延迟放大 9.40 倍；OpenJDK 27 默认 `AlwaysRecordEvolDependencies=true`，动态 `RetransformClasses` 仅淘汰依赖方法而非清空全量 `nmethod`，动态挂载代理则受 JEP 451 警告与 `-XX:+EnableDynamicAgentLoading` 管控。
- **结论 5（`async-profiler` v4 以 VMStructs 绕开 `AsyncGetCallTrace` 失败码，与 JFR JEP 518/509 分层互补）**：`forte.cpp` 存在 11 类退化码且跳过未挂载虚拟线程。`async-profiler` v4 默认用 VMStructs 外部栈遍历衔接 `perf_events`（受限容器自动回退 `ctimer`），64 核满载同录 `cpu`/`wall`/`alloc` 合计 20,496 样本/s、5 分钟 JFR 约 140.73 MiB。日常 7×24 常驻用内置 JFR（JEP 518/509），跨内核与 Native 深潜及火焰图首选 `async-profiler` v4。

全文按四维展开：先拆解 Dynamic Attach 协议、容器路径、`DCmdFactory` 与 JVMTI 能力矩阵；再追踪分段堆转储、虚拟线程握手快照、JVMTI 编译退化与 `async-profiler` 四维采样时序；随后量化协议、停顿、磁盘双倍峰值与采样成本；接着梳理 JDK 6→27 演进链与最小停顿路由树；最后复盘三起公开事故与大堆排障算例，收束于 12 条 Runbook。

![Serviceability四代演进：从STW取证到无偏流式观测](assets/22-async-profiler-jcmd-serviceability/fig-01.svg)

| 章节 | 回答的线上问题 | 核心机制 | 首选工具 |
|---|---|---|---|
| 第 1 章 | `jcmd` 如何穿过容器连入 JVM，哪些命令安全、哪些触发 JEP 451 | Attach v2/流式、`SO_PEERCRED`、`DCmdFactory`、45 项 JVMTI 能力 | `jcmd <pid> help` |
| 第 2 章 | 分段堆转储、虚拟线程树、JVMTI 退化与火焰图底层如何协作 | `VM_HeapDumper`/`DumpMerger`、`ThreadSnapshot`、`interp_only_mode`、VMStructs | `jcmd` / `asprof` |
| 第 3 章 | 停顿秒数、磁盘峰值、百万虚拟线程耗时与采样率如何预估 | `calc/22.py` 六套模型与 PR `#13667`/`#15581` 实测对照 | `jcmd VM.native_memory` |
| 第 4 章 | JDK 6→27 观测体系如何演进，线上排障第一步路由到什么工具 | JEP 331/451/509/518/528 与最小停顿路由决策树 | `jfr` / `asprof` |
| 第 5 章 | `/tmp` 套接字误删、K8s Debug 失联与 Linux 6.17 锁死如何发生 | `systemd#20635`、PR `#19055`、`async-profiler#1578` 与 64 GiB 推演 | `tmpfiles.d` / `-e ctimer` |
| 第 6 章 | 生产发布与应急排障前 12 条可量化验收项 | 套接字保护、代理门禁、2.2 倍磁盘红线与采样预算 | `jcmd` / `asprof` |

---

## 第 1 章 · 结构：Dynamic Attach 通道、DCmd 框架与 JVMTI 能力矩阵

在线诊断面向正在承载实时流量的进程，任何无界缓冲、全局锁或字节码侵入都会把排查演变成次生事故。HotSpot Serviceability 体系由三层拼装而成：外层是本地套接字与鉴权构成的 Dynamic Attach 通道，中层是统一分派并按同步代价分级的 `DCmdFactory` 命令框架，内层则是约束外部代理权限与优化代价的 JVMTI 能力矩阵。

### 1.1 Dynamic Attach 双版本帧与默认流式回传

HotSpot 默认懒启动监听线程以节省常驻资源：仅当传入 `-XX:+StartAttachListener` 或 `-XX:+ReduceSignalUsage`（`-Xrs`）时才在启动期创建 `AttachListener`；若配置 `-XX:+DisableAttachMechanism`，动态连接入口彻底关闭[[15]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/globals.hpp)。

`AttachListenerThread` 继承自 `JavaThread`，入口 `thread_entry()` 首先将 OS 优先级设为 `NearMaxPriority`（确保高负载下仍可抢占时间片），随后以原子三态 `AttachListenerState`（`AL_NOT_INITIALIZED` → `AL_INITIALIZING` → `AL_INITIALIZED`）守护初始化[[1]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/services/attachListener.hpp)。就绪后线程进入单线程串行 `for (;;)` 循环，经 `AttachListener::dequeue()` 取出 `AttachOperation`，按静态分派表 `funcs[]` 路由 11 条内建操作：`jcmd`、`threaddump`、`dumpheap`、`inspectheap`、`load`、`properties`、`agentProperties`、`datadump`、`setflag`、`printflag` 与 `getversion`[[2]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/services/attachListener.cpp)。因消费队列单线程串行，一旦长耗时操作（如同步写堆转储或阻塞的 `Agent_OnAttach`）占住线程，后续 `jcmd` 只能在 `listen(listener, 5)` 队列里排队等待超时。

JDK 6 沿用的 Attach API v1 设有硬长度天花板：`name_length_max = 16`、`arg_count_max = 3`、`arg_length_max = 1024`，单帧缓冲固定 3,092 B，超长参数直接报错或截断。JDK 24 引入 Attach API v2：客户端先发 `getversion` 探测版本（旧 VM 报不识别则退回 v1，或用 `-Djdk.attach.compat=true` 强退），协商成功后按 `<ver>\0<size>\0<cmd> [opt]\0(<arg>\0)*` 变长帧发送，单次请求上限扩至 256 KiB（262,144 B，较 v1 扩容 84.78 倍）。

```cpp
// src/hotspot/share/services/attachListener.cpp (OpenJDK 27)
class attachStream : public bufferedStream {
  enum : size_t {
    INITIAL_BUFFER_SIZE = 1 * M,   // 初始 1 MiB 原生缓冲
    MAXIMUM_BUFFER_SIZE = 3 * G,   // 非流式模式上限 3 GiB
  };
  void set_result(jint result) {
    if (_result_state == ResultState::Unset) {
      _result = result;
      _result_state = ResultState::Set;
      if (_allow_streaming) flush_reply(); // 立即切入流式直写 ReplyWriter
    }
  }
};
```

JDK 25 落地流式输出（PR `#23405`，JDK-8319055）解决了此前大输出在 JVM 原生内存整包囤积（最高涨至 3 GiB 诱发 C-Heap OOM）的隐患[[23]](https://github.com/openjdk/jdk/pull/23405)。OpenJDK 27 默认将 `_default_streaming_output` 设为 `true`（可由 `-Djdk.attach.vm.streaming=false` 或 v2 命令选项 `streaming=0` 覆盖）；`jcmd()` 在执行命令前即调用 `set_result(JNI_OK)` 切入流式直写，唯独对 `ManagementAgent.*` 保留缓冲模式，以免 JMX 代理启动失败时无法向客户端回传非零错误码。

### 1.2 POSIX 套接字握手、信号安全与容器命名空间穿越

Linux/BSD 下的 Dynamic Attach 基于本地 Unix Domain Socket `/tmp/.java_pid<pid>`，通过「触发文件 + `SIGQUIT` 信号」按需唤醒。当目标套接字尚不存在时，客户端 `sun.tools.attach.VirtualMachineImpl` 依次执行四步：

1. **提取内层命名空间 PID（`NSpid`）**：读取 `/proc/<pid>/status` 的 `NSpid:` 末列，将宿主机 PID（如 17734）映射为容器内 JVM 自身看到的 `ns_pid`（如 1），防止触发文件名不匹配[[28]](https://github.com/openjdk/jdk/pull/19055)。
2. **定位目标 `/tmp` 路径**：检测 `/proc/<pid>/root/tmp` 是否可写或与本机 `/tmp` 指向同一挂载点，在目标工作目录或目标 `/tmp` 下创建空文件 `.attach_pid<ns_pid>`。
3. **信号掩码预检与发送 `SIGQUIT`**：解析 `/proc/<pid>/status` 的 `SigIgn` 与 `SigCgt` 位图，确认 `SIGQUIT` 位（`0b100`）满足「未忽略且已捕获（`!quitIgn && quitCgt`）」才发送 `SIGQUIT`，避免误杀非 JVM 进程或尚未安装信号处理器的进程。
4. **等差退避轮询与过半重试唤醒**：以 100 ms 步长递增休眠（100、200、……、1,400 ms），默认超时 10,000 ms；从第 10 轮累计 5,500 ms 越过超时中点起，若套接字仍未出现则每轮重试发送 `SIGQUIT`（同时核验进程信号态），至第 14 轮累计 10,500 ms 仍未见套接字则抛出 `AttachNotSupportedException`。

目标 JVM 收到 `SIGQUIT`（内部映射为 `SIGBREAK`）后，`os.cpp` 中的 `Signal Dispatcher` 用 CAS 将状态由 `AL_NOT_INITIALIZED` 切至 `AL_INITIALIZING` 并调用 `AttachListener::is_init_trigger()`[[3]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/os.cpp)。该函数依次 `stat` 当前工作目录与 `/tmp` 下的 `.attach_pid<pid>`，校验属主 `st_uid` 匹配当前 `geteuid()` 或为 `root`。通过后，`PosixAttachListener::init()` 先 `bind("/tmp/.java_pid<pid>.tmp")`，依次完成 `listen(listener, 5)`、`chmod(0600)` 与 `chown(geteuid(), getegid())`，最后 `rename()` 为 `/tmp/.java_pid<pid>` 原子发布。客户端 `connect()` 时，Linux 服务端调用 `getsockopt(s, SOL_SOCKET, SO_PEERCRED, ...)` 直接由内核验明对端 `uid`/`gid` 匹配或为 `root` 才受理请求。若运行期间 `/tmp/.java_pid<pid>` 被意外删除，下一次 `SIGQUIT` 会触发 `os.cpp` 的 `check_socket_file()` 分支，关闭旧监听描述符并重建套接字自愈。

![Dynamic Attach跨容器握手与v2流式响应全链路](assets/22-async-profiler-jcmd-serviceability/fig-02.svg)

容器生产环境 Attach 失败集中于四类边界：一是 `readOnlyRootFilesystem: true` 未挂载可写 `/tmp` `emptyDir`（`-Djava.io.tmpdir` 不改变 HotSpot 硬编码的 `/tmp` 套接字路径）；二是临时调试容器 UID 不匹配且无 `SYS_PTRACE`，导致无法访问 `/proc/<pid>/root/tmp` 或被 `SO_PEERCRED` 拦截；三是 PID 1 `java` 进程被外层入口脚本屏蔽 `SIGQUIT`（启动加 `-XX:+StartAttachListener` 可绕过信号唤醒）；四是 Distroless 镜像缺少 `jdk.jcmd` 模块，可用极简原生工具 `jattach` 直接按相同 Unix Domain Socket 协议发帧。

### 1.3 `DCmdFactory` 注册框架与 `jcmd` 四级停顿成本矩阵

`jcmd` 命令行进入 `diagnosticFramework.cpp` 后，经全局工厂链表 `_DCmdFactoryList` 查找注册对象[[4]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/services/diagnosticFramework.cpp)。每条命令持有导出掩码 `DCmd_Source_Internal` / `DCmd_Source_AttachAPI` / `DCmd_Source_MBean`：`GC.heap_dump` 与 `ManagementAgent.*` 刻意剔除 `MBean` 导出，阻断远端 JMX 任意写盘或改口。经本地 Attach API 支持 `jcmd <pid> -f script.txt` 换行批处理，而经 JMX MBean 限定单次仅执行一条命令[[21]](https://docs.oracle.com/en/java/javase/25/docs/specs/man/jcmd.html)。按 OpenJDK 27 底层同步原语，可将高频 `jcmd` 命令划为四级停顿成本：

| 停顿等级 | 代表 `jcmd` 命令（OpenJDK 27 源码实核） | 底层同步原语 | 生产耗时与主要副作用 |
|---|---|---|---|
| L0 零停顿轻读 | `VM.flags`、`VM.uptime`、`VM.info`、`VM.native_memory`、`System.map`、`System.trim_native_heap`、`JFR.check`、`Compiler.perfmap` | 无全局 STW；读原子快照、`/proc/self/maps` 或轻量局部锁 | 微秒至数毫秒；允许自动化巡检与秒级 NMT 基线 diff[[5]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/services/diagnosticCommand.cpp) |
| L1 局部锁或单线程握手 | `Thread.dump_to_file -format=json <file>`、`Compiler.CodeHeap_Analytics`、`Thread.vthread_scheduler`、`Thread.vthread_pollers` | 逐线程 `Handshake::execute`，或聚合期持 `CodeCache_lock` + `Compile_lock` | 毫秒至数秒；`CodeHeap_Analytics` 持锁暂阻新 JIT 安装[[9]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/code/codeHeapState.cpp)，`Thread.dump_to_file -` 截断于 16,000 B[[8]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/jdk/internal/vm/ThreadDumper.java) |
| L2 短全局安全点 | `Thread.print`、`VM.classes`、`VM.class_hierarchy`、`GC.class_histogram -all`、`Compiler.queue` | `VMThread::execute` 全局 Safepoint（`VM_PrintThreads` / `VM_GC_HeapInspection`） | 数十毫秒至数秒；`Thread.print` 漏未挂载虚拟线程；`GC.class_histogram` 省略 `-all` 升级至 L3 Full GC |
| L3 Full GC 与长 STW | `GC.heap_dump <file>`（默认）、`GC.class_histogram`（默认）、`GC.run` | 先同步 Full GC，再进 `VM_HeapDumper` 安全点分段写盘 | 数秒至数十秒（64 GiB 堆 32T 约 20.923 s STW），非压缩占 2 倍磁盘峰值，需摘流配 `-gz=1`[[6]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/services/heapDumper.cpp) |

![高频jcmd命令按停顿与锁域分四级管控](assets/22-async-profiler-jcmd-serviceability/fig-03.svg)

两个线上高发误区需重点提防：第一，`GC.class_histogram` 与 `GC.heap_dump` 默认 `_all = false`（仅存活对象），省略 `-all` 会强制发起 Full GC，哪怕运行分代 ZGC/Shenandoah 也会在 `doit_prologue()` 同步触发整轮 GC；第二，`Compiler.CodeHeap_Analytics` 的 `aggregate` 阶段全程持 `CodeCache_lock` 与 `Compile_lock`，在刚扩容冷启动的密集编译期调用会堵住编译器线程。相对地，`System.map`（支持 Linux/Windows/macOS，Linux 下将 `/proc/self/maps` 与 NMT 标签对齐）以及 Linux 专属的 `System.trim_native_heap`（调 `malloc_trim(0)` 归还空闲 glibc 页）与 `Compiler.perfmap`（写 `/tmp/perf-<pid>.map`）均属 L0 轻读，配合 JVM-21 排查堆外 RSS 膨胀尤为高效。

### 1.4 JVMTI 45 项能力分组与 JEP 451 动态代理门禁

JVMTI 是原生代理（`-agentpath:`）与 Java 代理（`-javaagent:` 经 `libinstrument`）的底层能力规范[[22]](https://docs.oracle.com/en/java/javase/25/docs/specs/jvmti.html)。`jvmtiManageCapabilities.cpp` 将 OpenJDK 27 全部 45 项能力按「申请阶段（随时 vs 仅 OnLoad）」与「并发归属（共享 vs 独占 Solo）」划分为四组位图[[11]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/prims/jvmtiManageCapabilities.cpp)：

| 能力分组（`jvmtiManageCapabilities.cpp`） | 项数 | 允许阶段 | 代表能力与工程约束 |
|---|---|---|---|
| `always_capabilities` | 25 | OnLoad / Live（共享） | `can_redefine_classes`、`can_retransform_classes`、`can_generate_compiled_method_load_events`、`can_tag_objects`、`can_support_virtual_threads` |
| `onload_capabilities` | 15 | 仅 OnLoad（获批后常驻） | `can_generate_method_entry_events`、`can_generate_method_exit_events`、`can_generate_single_step_events`、`can_access_local_variables`、`can_pop_frame` |
| `always_solo_capabilities` | 2 | OnLoad / Live（全进程独占） | `can_suspend`、`can_generate_sampled_object_alloc_events`（JEP 331 TLAB 分配采样[[17]](https://openjdk.org/jeps/331)） |
| `onload_solo_capabilities` | 3 | 仅 OnLoad（全进程独占） | `can_generate_field_access_events`、`can_generate_field_modification_events`、`can_generate_breakpoint_events` |

这一分组决定两条硬边界：第一，Live 阶段动态挂载的代理无法申请 15 项 `onload` 调试能力（需在启动期提前告知 JIT 保留调试元数据）；第二，`can_generate_sampled_object_alloc_events` 全进程仅允许单个代理独占，若业务镜像已有 APM 长期霸占该能力，动态挂载 `async-profiler --alloc` 会触发 `JVMTI_ERROR_NOT_AVAILABLE`（`async-profiler` v4 已改为仅在开启分配采样期间按需申领并在停采后归还）。

为防止三方依赖悄悄自我挂载篡改字节码，JDK 21 落地 JEP 451 启动动态代理收紧路线[[16]](https://openjdk.org/jeps/451)。在 OpenJDK 27 中，`EnableDynamicAgentLoading` 仍默认 `true`，但 `jvmtiAgent.cpp` 的 `invoke_Agent_OnAttach()` 会强制校验命令行标记：

```cpp
// src/hotspot/share/prims/jvmtiAgent.cpp (OpenJDK 27)
if (!EnableDynamicAgentLoading) {
  st->print_cr("Dynamic agent loading is not enabled. "
               "Use -XX:+EnableDynamicAgentLoading to launch target VM.");
  return false;
}
if (!previously_loaded && !FLAG_IS_CMDLINE(EnableDynamicAgentLoading)
    && !agent->is_instrument_lib()) {
  jio_fprintf(defaultStream::error_stream(),
    "WARNING: A JVM TI agent has been loaded dynamically (%s)\n"
    "WARNING: If a serviceability tool is in use, please run with "
    "-XX:+EnableDynamicAgentLoading to hide this warning\n"
    "WARNING: Dynamic loading of agents will be disallowed by default in a future release\n",
    agent->name());
}
```

只要启动参数未显式声明 `-XX:+EnableDynamicAgentLoading`，无论是 Attach `load` 还是 `jcmd JVMTI.agent_load` 首次动态加载代理都会向 `stderr` 输出三行告警；一旦配置 `-XX:-EnableDynamicAgentLoading`，两条入口均直接拒绝加载[[10]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/prims/jvmtiAgent.cpp)。建议核心高敏服务启用 `-XX:-EnableDynamicAgentLoading` 并将合法代理收敛至启动期 `-agentpath:`，常规服务若保留应急剖析入口则显式声明 `-XX:+EnableDynamicAgentLoading`。

---

## 第 2 章 · 时序：分段并行堆转储、虚拟线程无停顿快照、JVMTI 降级与 async-profiler 采样链路

静态结构划定边界，并发时序决定线上停顿长短与剖析真伪。本节还原四条高频诊断链路在 OpenJDK 27 中的执行步骤。

### 2.1 `GC.heap_dump` 两阶段分段并行转储时序

JDK 22 落地的两阶段分段堆转储（PR `#13667`，JDK-8306441）把「安全点内冻结堆拓扑遍历」与「安全点外合并文件」解耦，解决了旧版多线程争抢单一输出文件锁的瓶颈[[24]](https://github.com/openjdk/jdk/pull/13667)。执行 `jcmd <pid> GC.heap_dump -gz=1 /data/heap.hprof.gz` 依次走过四步：

1. **并行度计算与 OOME 内存限流**：`HeapDumper::default_num_of_dump_threads()` 按 $`\max(1, \lfloor \text{cpus} \times 3 / 8 \rfloor)`$ 决定默认线程数（`-parallel=0` 退回单线程串行）。若是 `-XX:+HeapDumpOnOutOfMemoryError` 触发的转储，因每个并行写入器需 1 MiB `io_buffer_max_size`、类缓存表与压缩缓冲，`HeapDumper::dump()` 会查 `os::free_memory()` 并按每线程至少预留 20 MiB 截断并行度，防止转储二次触发 OOM Killer。
2. **预 GC 分支**：未传 `-all` 时，G1/Parallel 在安全点内调用 `collect_as_vm_thread(GCCause::_heap_dump)` 触发 Full GC（若 `GCLocker` 活跃则打印告警跳过）；分代 ZGC 与 Shenandoah 无法在 `VMThread` 同步回收，改为在 `doit_prologue()` 中由调用线程同步跑完一轮 GC 周期。
3. **Phase 1（STW 并行无锁直写分段）**：进入全局安全点后，0 号线程独占主写入器输出 `JAVA PROFILE 1.0.2` 头、符号表、类加载表与线程栈帧；其余 worker 通过 `ParallelObjectIterator` 无锁分片遍历对象，各自经 1 MiB 缓冲直写临时分段文件 `<path>.p<id>`。全部写完立刻退出安全点，业务线程恢复服务。
4. **Phase 2（安全点外业务并发合并）**：退出 `VMThread::execute(&dumper)` 后，调用线程（`Attach Listener`）在安全点外运行 `DumpMerger::do_merge()`，顺序拼接分段并逐个删除临时文件，最后发送 `jdk.HeapDump` JFR 事件。将合并留在调用线程而非 `VMThread`，避免磁盘 I/O 霸占 `VMThread` 阻断后续正常 GC。

![两阶段分段堆转储把合并移出安全点降七成停顿](assets/22-async-profiler-jcmd-serviceability/fig-04.svg)

需纳入预案的两项副效应是：Phase 2 合并完成前，临时分段与目标文件并存，非压缩模式瞬时磁盘占用峰值高达存活堆的 2 倍；同时 `Attach Listener` 在整个合并期处于阻塞态，期间新发 `jcmd` 会排队等待。

### 2.2 `Thread.dump_to_file` 虚拟线程结构化树 vs `Thread.print`

虚拟线程大规模应用后，数十万未挂载 `VirtualThread` 的栈帧冻结在堆上 `stackChunkOop` 中。传统 `jstack` / `Thread.print` 连续提交 `VM_PrintThreads` 与 `VM_FindDeadlocks` 两个全局 STW 操作，且只扫描 OS 平台线程与已挂载虚拟线程，对海量阻塞虚拟线程视而不见。

OpenJDK 27 的 `jcmd <pid> Thread.dump_to_file -format=json <filepath>`（经 JDK 25 PR `#25429` 重构）彻底移除全局安全点[[26]](https://github.com/openjdk/jdk/pull/25429)：

```cpp
// src/hotspot/share/services/threadService.cpp (OpenJDK 27)
oop ThreadSnapshotFactory::get_thread_snapshot(jobject jthread, TRAPS) {
  GetThreadSnapshotHandshakeClosure cl(thread_h);
  if (java_lang_VirtualThread::is_instance(thread_oop)) {
    Handshake::execute(&cl, thread_oop);        // 虚拟线程：单线程握手或直读冻结栈块
  } else {
    Handshake::execute(&cl, &tlh, java_thread); // 平台线程：微秒级局部 Handshake
  }
  ... // 打包 StackTraceElement[]、ownedMonitors、blockedOn、parkBlockerOwner
}
```

Java 侧 `ThreadDumper` 从 `ThreadContainers.root()` 深度遍历所有线程池与 `StructuredTaskScope` 容器节点，对每条线程调用 `ThreadSnapshot.of(thread)`，底层借 `GetThreadSnapshotHandshakeClosure` 零全局 STW 取回一致快照，完整包含状态、载体线程、每帧持有监视器（区分已消除锁）、监视器阻塞对象及 `LockSupport.park` 阻塞器与独占持有者[[7]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/services/threadService.cpp)。默认输出 `formatVersion = 2` JSON 树（可用 `-Dcom.sun.management.HotSpotDiagnosticMXBean.dumpThreads.format=1` 兼容旧工具）。若误传 `-` 直接输出到 stdout，会被 `MAX_BYTE_ARRAY_SIZE = 16_000` 截断在 16,000 B（约 13 条线程），生产环境一律指定落盘文件路径。

### 2.3 JVMTI 禁用优化的精确触发路径：`interp_only_mode` 与 `evol_method`

挂接监控或热改代理后吞吐无故滑坡，常见根因在于 JVMTI 触发了两类 JIT 退化路径：

- **强制解释器模式（`interp_only_mode`）**：`jvmtiEventController.cpp` 将 `SINGLE_STEP`、`METHOD_ENTRY`、`METHOD_EXIT`、`FIELD_ACCESS`、`FIELD_MODIFICATION` 与 `FRAME_POP` 划入 `INTERP_EVENT_BITS`[[12]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/prims/jvmtiEventController.cpp)。一旦对某线程或全局激活其中任一事件，`enter_interp_only_mode()` 置位 `pending_interp_only_mode` 并投递 `EnterInterpOnlyModeClosure` 局部握手（未挂载虚拟线程与承载中的载体线程延至 mount/unmount 瞬间执行）。握手回调关闭 Continuation 快路径并遍历栈上每个可逆优化编译帧调用 `Deoptimization::deoptimize()`，把该线程彻底打回模板解释器，直至关闭全部 `INTERP_EVENT_BITS` 事件才恢复分派至机器码。
- **动态重定义依赖失效（`evol_method`）**：调用 `RedefineClasses` / `RetransformClasses` 改写字节码时，`VM_RedefineClasses::flush_dependent_code()` 在安全点内清理受影响的编译码[[13]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/prims/jvmtiRedefineClasses.cpp)。JDK 8–22 在启动期无重定义代理时不记录 `evol_method` 依赖，首次动态热改任意类会因 `!all_dependencies_are_recorded()` 触发 `mark_all_nmethods_for_evol_deoptimization()` 清空全进程代码缓存（JVM-20 已复盘该现象）。OpenJDK 27 默认开启 `AlwaysRecordEvolDependencies = true`，从进程启动起即记录依赖，动态热改仅精确淘汰关联 `nmethod`。

![JVMTI能力与事件激活触发三档JIT退化路径](assets/22-async-profiler-jcmd-serviceability/fig-05.svg)

### 2.4 `forte.cpp` 局限与 `async-profiler` v4 四维无偏采样链路

传统安全点采样器受 Safepoint Bias 困扰，常将无安全点的计数循环或长 Intrinsic 耗时错归给循环后的无辜方法（详见 JVM-13 与 JVM-20）。HotSpot 在 `prims/forte.cpp` 提供的非标准异步入口 `AsyncGetCallTrace`（AGCT）虽可在信号处理器内借助 `ucontext_t` 采样，但精读 OpenJDK 27 源码可见四项局限[[14]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/prims/forte.cpp)：其一，硬性要求提前开启 `CLASS_LOAD` 事件预分配 `jmethodID`，否则直接返回 `ticks_no_class_load (-1)`；其二，定义 `0` 至 `-10` 共 11 类退化码，落在 STW GC（`-2`）、逆优化（`-9`）或缺失 `PcDesc` 覆盖的方法序言/尾声区间（`nm->pc_desc_near(fr->pc() + 1)` 为空）即整栈丢弃返回 `ticks_not_walkable_Java (-6)`；其三，构造 `vframeStreamForte` 时传入 `RegisterMap::WalkContinuation::skip`，跳过未挂载虚拟线程续体；其四，信号上下文并发读帧历史上曾与 GC/CodeCache 回收竞态。

`async-profiler`（截至 2026 年 12 月最新稳定版 v4.6）通过解耦「事件源」与「外部栈遍历器」系统性补齐了这些短板[[30]](https://github.com/async-profiler/async-profiler/blob/master/docs/ProfilingModes.md)：

- **CPU 采样（`perf_events` + 自动回退 `ctimer`）**：具备 `perf_event_paranoid <= 1` 或 `CAP_PERFMON` 权限时，经 `perf_event_open` 按默认 10 ms（100 Hz/活跃核）采集内核态 + Native 栈并触发溢出信号；受限容器无权限时，v4.0+ 自动回退至 Linux POSIX 线程 CPU 定时器 `-e ctimer`，无需内核权限且补偿漏采样本（仅不含内核帧）。
- **VMStructs 外部栈遍历（v4.2+ 默认 `--cstack vm`）**：直接读取 `libjvm.so` 导出的 `gHotSpotVMStructs` 偏移表，配合 `SafeAccess::load` 崩溃保护钩子拼接 Java + JVM C++ + Native + 内核四层栈帧，无需付出最高约 10% 损耗的 `-XX:+PreserveFramePointer`，同时挽回 AGCT 丢弃的 `-6` 帧。
- **四维正交事件融合**：`wall` 等概率采样全态线程（`RUNNABLE`/`WAITING`/`BLOCKED`），配合 `--wall 200ms` 写入独立 `WallClockSample` 定位 I/O 与锁阻塞；`alloc` 借 TLAB 与堆外大对象回调按默认 512 KiB（524,287 B）采样，不干扰逃逸分析，配合 `--live` 直指堆泄漏源头；`lock` 按默认 10 us 溢出桶采样 `synchronized` 与 AQS 锁竞争，v4.3 新增 `--nativelock` 拦截 `pthread` 互斥锁/读写锁；`nativemem` 拦截 `malloc`/`free` 并借 `jfrconv --leak` 剔除末尾 10% 短命分配照出堆外泄漏。

![async-profiler四维无偏采样信号与栈帧拼接剖面](assets/22-async-profiler-jcmd-serviceability/fig-06.svg)

生产推荐单次多事件落盘 JFR、离线用 `jfrconv` 切分火焰图的工作流：

```bash
# 1. 生产 60 秒四维联合采集（CPU + Wall + Alloc + Lock），单文件落盘 JFR
asprof -e cpu -i 10ms --wall 200ms --alloc 512k --lock 10us -d 60 -f /data/prof-%t.jfr <pid>

# 2. 受限容器无 perf_events 权限或验证新内核时，显式切 ctimer
asprof -e ctimer -i 10ms --alloc 512k -d 60 -f /data/prof-ctimer.jfr <pid>

# 3. 离线生成四张交互式 HTML 火焰图（零扰动目标 JVM）
jfrconv --cpu /data/prof.jfr /data/flame-cpu.html
jfrconv --wall /data/prof.jfr /data/flame-wall.html
jfrconv --alloc --total /data/prof.jfr /data/flame-alloc.html
jfrconv --lock --total /data/prof.jfr /data/flame-lock.html
```

读图时核对三条规则：横轴宽度表占比或累计值（按字母排序，非时间轴），纵轴自底向上是调用深度；宽平顶（平顶山）指向直接消耗资源的热点函数；分析 `alloc` 与 `lock` 时加 `--total` 按总字节或总等待纳秒聚合，防止海量微小分配遮盖真正制造 GC 压力的大对象路径。

---

## 第 3 章 · 成本：诊断与剖析开销的量化模型与工程边界

所有诊断工具的线上准入线均需落到可复算的数字。以下六组模型全部与复算脚本逐项对齐。

### 3.1 Attach 协议容量与退避等待预算

按 `attachListener.hpp` 常量计算，v1 帧上限为 $`(16 + 1) + 3 \times (1024 + 1) = 3,092`$ B，v2 上限 262,144 B（256 KiB）将单请求容量扩大 84.78 倍；`attachStream` 初始缓冲 1 MiB、非流式上限 3 GiB，默认开启流式输出后长文本随产随写不再积压原生内存。

首次唤醒目标 JVM 时，客户端按等差数列 $`T(k) = 100 \times \frac{k(k+1)}{2}`$ ms 轮询：第 10 轮累计 5,500 ms 越过 5,000 ms 半程阈值重发第二次 `SIGQUIT`，第 14 轮单步休眠 1,400 ms、累计 10,500 ms 超过 10,000 ms 默认超时门限即报失败。目标进程若恰处 12 秒长停顿，可用 `-J-Dsun.tools.attach.attachTimeout=30000` 放宽握手超时。

### 3.2 `GC.heap_dump` 并行度、STW 缩减与磁盘 2 倍峰值模型

按 `HeapDumper::default_num_of_dump_threads()`（$`\max(1, \lfloor \text{cpus} \times 3 / 8 \rfloor)`$）与每写入器 1 MiB 缓冲计算：4 / 8 / 16 / 32 / 64 / 96 vCPU 容器默认分别启用 1 / 3 / 6 / 12 / 24 / 36 条写入线程（对应 1–36 MiB 写入缓冲）；OOME 自动转储若宿主机仅余 128 / 256 / 512 MiB 空闲物理内存，则按 20 MiB/线程红线限流至 6 / 12 / 25 线程。

对照 OpenJDK PR `#13667`（JDK-8306441）无压缩实测基准，两阶段分段并行在 8–128 GiB 堆上的 STW 收益与磁盘峰值如下：

| 堆规模 | 传统 1 线程 STW | 32 线程 Phase 1 STW | STW 缩减（加速比） | Phase 2 非 STW 合并 | 32 线程总耗时 | 非压缩磁盘峰值 |
|---|---|---|---|---|---|---|
| 8 GiB | 15.612 s | 2.562 s | -83.6%（6.09 倍） | 11.936 s | 14.498 s | 16 GiB |
| 16 GiB | 26.278 s | 5.231 s | -80.1%（5.02 倍） | 21.186 s | 26.417 s | 32 GiB |
| 32 GiB | 48.149 s | 10.773 s | -77.6%（4.47 倍） | 50.870 s | 61.643 s | 64 GiB |
| 64 GiB | 100.583 s | 20.923 s | -79.2%（4.81 倍） | 113.778 s | 134.701 s | 128 GiB |
| 128 GiB | 233.843 s | 72.995 s | -68.8%（3.20 倍） | 134.065 s | 207.060 s | 256 GiB |

数据划出三条硬红线：其一，64 GiB 堆 32 线程停顿虽缩至 20.923 s，仍远超微服务 3–10 s 探针与 RPC 超时，大堆转储须先摘流再执行；其二，非压缩模式 Phase 2 合并期间分段与目标文件并存，需预留存活堆 2.2 倍以上空闲磁盘；其三，启用 `-gz=1`（最快 1 级 gzip，避免 `-gz=9` 拖高 CPU 与停顿）典型可将文件压至 1/3.5，同步压低 Phase 2 合并 I/O 与磁盘峰值。

### 3.3 `Thread.dump_to_file` 百万级虚拟线程开销预算

OpenJDK PR `#15581`（JDK-8315702）以直接 `println` 与缓冲流替换旧版 `Formatter.format()`，在 20 万虚拟线程基准下实测提速明显[[25]](https://github.com/openjdk/jdk/pull/15581)：macOS 纯文本 22.0 s → 1.8 s（12.22 倍）、JSON 31.0 s → 2.8 s（11.07 倍）；Linux 纯文本 8.7 s → 2.9 s（3.00 倍）、JSON 12.4 s → 4.5 s（2.76 倍，合 22.5 us/线程）。按此斜率推演至 100 万虚拟线程，Linux JSON 抓取总耗时约 22.5 s（全程零全局 STW），按每线程 1,200 B JSON 估算落盘体积约 1.12 GiB；若误用 stdout 模式（上限 16,000 B），仅输出约 13 条线程便被截断。

### 3.4 JVMTI 退化与 `async-profiler` / 原生 JFR 采样开销对照

设某常态 100,000 QPS、单请求 2.0 ms 的服务中，60%（1.2 ms）为 C2 编译 Java 代码、40%（0.8 ms）为 I/O 等待。一旦 `MethodEntry` 将热路径线程打入 `interp_only_mode`（按 15 倍解释减速计）：

$$
L_{\text{degraded}} = 2.0 \times (0.40 + 0.60 \times 15) = 18.8\text{ ms}\quad (9.40\times)
$$

延迟由 2.0 ms 恶化至 18.8 ms，同并发极限吞吐跌至 10,638 QPS。反观动态 `RetransformClasses`：在含 20,000 个 `nmethod`、4 条 C2 线程（1.5 ms/方法）的节点上，JDK 8–22 首次全量清空需 7.50 s 重编窗口，而 OpenJDK 27 凭 `AlwaysRecordEvolDependencies=true` 仅重编 12 个关联方法，耗时 4.50 ms，淘汰方法减少 99.94%。

同在 64 核满载、2,000 线程、2 GiB/s 分配率基准下对照剖析器开销：

- **`async-profiler` v4**：`cpu`（10 ms）产 6,400 样本/s（单样本 1.5 us 纯信号处理占 0.015% CPU，计入缓存与刷盘端到端约 0.5%–1.5%）；`wall`（200 ms × 2,000 线程）产 10,000 样本/s（纯信号处理 0.023% CPU）；`alloc`（512 KiB）产 4,096 样本/s（0.013% CPU）。三路合并 20,496 样本/s，按栈去重后 24 B/事件估，5 分钟 JFR 约 140.73 MiB。
- **原生 JFR JEP 509（Linux 实验态）**：速率模式（`throttle=500/s`）全进程恒定 500 信号/s（每核 128.0 ms），开销不随核数膨胀；固定 10 ms 周期同样产 6,400 样本/s，且与外部 `itimer` 互斥争抢 `SIGPROF`[[19]](https://openjdk.org/jeps/509)。

![原生JFR协作采样与async-profiler四维能力对比](assets/22-async-profiler-jcmd-serviceability/fig-07.svg)

---

## 第 4 章 · 演进：Serviceability 十年路线与生产排障决策树

OpenJDK 可观测性的演进主线围绕三次减负展开：用 Handshake 与分段并行剥离全局 Safepoint，用 VMStructs 与协作采样剥离安全点偏差，用 JEP 451 与默认依赖记录收口动态侵入风险。

### 4.1 从 JDK 6 到 JDK 27（及 JEP 528）的演进脉络

| 阶段与版本 | 里程碑 JEP / PR | 解决的工程痛点 | 遗留边界 |
|---|---|---|---|
| JDK 6–8 | Attach v1（3,092 B）、`jcmd` DCmd、`forte.cpp` AGCT | 统一本地诊断通道，按需唤醒 `AttachListener` | 全量缓冲易 OOM；大堆长 STW；安全点偏差突出 |
| JDK 10–14 | `NSpid` 解析、JEP 328 JFR、JEP 331 `SampledObjectAlloc`、`JDK-8225690` 自愈 | 宿主机跨容器可连、常驻低开销事件、被删套接字自动重绑 | K8s 共享 PID 隔离 `/tmp` 仍失联；动态代理无审计 |
| JDK 21–22 | JEP 451 动态代理警告、PR `#15581` 虚拟线程提速、PR `#13667` 分段堆转储 | 收紧动态代理；20 万虚拟线程提速 3–12 倍；堆转储 STW 降 71–83% | 非压缩转储占 2 倍磁盘峰值；大输出仍整包缓冲 |
| JDK 23–25 | `AlwaysRecordEvolDependencies=true`、Attach v2 与流式响应（PR `#23405`）、Handshake 线程快照（PR `#25429`）、JEP 518/509[[18]](https://openjdk.org/jeps/518) | 消除首次热改清码；虚拟线程快照零 STW 含锁；原生 JFR 具备协作去偏与 CPU 计时 | JEP 509 仍为 Linux 实验态且无内核帧 |
| JDK 27 & 展望 | 全面收敛至 OpenJDK 27；JEP 528（Candidate）推进死后 `core` 的 `jcmd` 分析[[20]](https://openjdk.org/jeps/528)；`async-profiler` v4.6 普及 VMStructs 与 `--nativelock` | 活体观测与死后取证向单一 `jcmd` 体验收敛；外部剖析摆脱 AGCT 崩溃面 | JEP 451 后续版本将默认禁止未授权动态代理 |

现代生产形成清晰的分层协同：内置 JFR 承担 7×24 零外部依赖黑匣子常驻环录，突发复杂 CPU、尾延迟、分配热点或 Native/内核疑难再以 `async-profiler` v4 做 60 秒多维火焰图深潜。

### 4.2 生产排障最小停顿路由决策树

按停顿代价由低到高，线上异常收敛为四条路由：

1. **CPU 冲高或 P99 毛刺**：先跑 60 秒 `asprof -e cpu -i 10ms --wall 200ms --lock 10us -f prof.jfr <pid>`（无权自动退 `ctimer`）或读常驻 JFR，区分真 CPU 忙与锁/I/O 等待；若热点落在编译线程或解释帧，再补 L1 级 `Compiler.CodeHeap_Analytics`。
2. **Java 堆水位持续爬升**：首选零 STW 的 `asprof --alloc 512k --live -d 60 -f alloc.jfr <pid>` 锁定分配与存活热点；确需精确引用链时，先摘流并确认磁盘余量 ≥ 2.2 倍压缩预估值，再执行 `jcmd <pid> GC.heap_dump -gz=1`。
3. **堆稳但 RSS 持续攀升**：先跑 L0 级 `VM.native_memory baseline/diff` 与 `System.map` 对照匿名页归属；glibc 碎片试 `System.trim_native_heap`，Native/JNI 泄漏挂 `asprof -e nativemem --leak`。
4. **吞吐归零或虚拟线程卡死**：弃用仅印平台线程的 `Thread.print`，直接落盘执行 `jcmd <pid> Thread.dump_to_file -format=json /data/td.json`，聚合 `parkBlockerOwner` 与 `blockedOn`，必要时补查 `Thread.vthread_pollers` 与 `Thread.vthread_scheduler`。

![线上异常症状到最小停顿诊断工具路由决策树](assets/22-async-profiler-jcmd-serviceability/fig-08.svg)

---

## 第 5 章 · 典型故障与公开事故：套接字误删、跨命名空间失联与采样崩溃

Serviceability 链路平时静默，一旦存在缺陷就会在应急取证瞬间失灵甚至把节点拖垮。以下三起公开事故均取自上游真实仓库，另附一套 64 GiB 大堆转储机制算例。

### 5.1 【公开事故】systemd-tmpfiles 误删重命名套接字致长运行 JVM 10 天后永久失联（systemd #20635）

- **时间与出处**：2021 年 9 月至 2023 年 1 月，systemd GitHub Issue `#20635`[[27]](https://github.com/systemd/systemd/issues/20635)。
- **故障现象**：启用 `systemd-tmpfiles-clean.timer` 的 Linux 物理机与虚拟机上，连续运行超过 10 天的 JVM 在应急排查时 `jcmd`/`jstack`/`jmap` 全部报错，`/tmp/.java_pid<pid>` 套接字凭空消失，直至重启进程才恢复。
- **源码级根因**：Linux 默认清理 `/tmp` 下超过 10 天未访问文件，`systemd-tmpfiles` 的 `load_unix_sockets()` 通过扫描 `/proc/net/unix` 豁免活跃 Unix Domain Socket。但内核在 `/proc/net/unix` 中仅登记 `bind()` 时的原始路径；HotSpot `PosixAttachListener::init()` 为防未设权被抢连，先 `bind("/tmp/.java_pid<pid>.tmp")`，设完 `0600` 与属主后再 `rename()` 为 `/tmp/.java_pid<pid>`。结果 `/proc/net/unix` 里只留 `.tmp` 旧路径，磁盘文件却已改名，10 天到期后 `systemd-tmpfiles` 误判其非活跃直接删除，致监听旧描述符的 `AttachListener` 永久失联。
- **修复路径**：systemd 维护者 Lennart Poettering 认定内核无法追踪改名套接字并关单；OpenJDK 经 `JDK-8225690`（JDK 14 引入并回移至 11.0.13/8u332，保留在 OpenJDK 27 `os.cpp` 第 408 行）在再次收到 `SIGQUIT` 时借 `check_socket_file()` 检测文件缺失并重建套接字自愈。长期运行的宿主机仍需在 `/etc/tmpfiles.d/jvm.conf` 排除 `/tmp/.java_pid*` 与 `/tmp/hsperfdata_*`。

### 5.2 【公开事故】Kubernetes 临时调试容器共享 PID 命名空间引发 jcmd 失联（OpenJDK PR #19055 / JDK-8327114）

- **时间与出处**：2024 年 5 月，Sebastian Lövdahl 提交 OpenJDK PR `#19055`（JDK-8327114）[[28]](https://github.com/openjdk/jdk/pull/19055)。
- **故障现象**：对精简/Distroless 业务容器执行 `kubectl debug -it <pod> --target=<app> --image=<jdk-debug>` 共享 PID 命名空间后，运行 `jcmd 1 ...` 无法找到 `/tmp/.java_pid1` 也无法写入触发文件，应急取证全面失联。
- **源码级根因**：Linux 容器存在四象限命名空间组合，其中 `kubectl debug --target` 属于「同 PID 命名空间（`pid == ns_pid == 1`）但独立 Mount 命名空间」。旧版 `VirtualMachineImpl` 误将 `pid == ns_pid` 等同于共享根文件系统，直接跳过 `/proc/<pid>/root/tmp` 改去读写调试容器自己的 `/tmp`，目标 JVM 永远看不到触发文件与套接字。
- **修复与启示**：PR `#19055` 及后续重构（合入 JDK 24 并回移 21u/17u）取消 `pid == ns_pid` 猜测，改为优先校验 `/proc/<pid>/root/tmp` 可写性及 `Files.isSameFile` 一致性。运维侧需同时保证调试容器匹配目标 UID 或经审批授予 `SYS_PTRACE`。

![容器命名空间与宿主机Attach权限故障域隔离](assets/22-async-profiler-jcmd-serviceability/fig-09.svg)

### 5.3 【公开事故】Linux 6.17 内核 `perf_events` 遇 `async-profiler` 引发整机硬锁死（async-profiler #1578）

- **时间与出处**：2025 年 11 月，`async-profiler` GitHub Issue `#1578`[[29]](https://github.com/async-profiler/async-profiler/issues/1578)。
- **故障现象**：宿主机升级至 Linux 6.17（如 `6.17.1` / `6.17.6`，此前 `6.15.3`/`6.15.4` 正常）并放开 `perf_event_paranoid` 后，用 `async-profiler` v4.0–v4.2 默认 `-e cpu` 附加任意 HotSpot 进程立刻引发整机硬锁死，连 `dmesg` 与 `journal` 均无输出，只能冷重启。
- **源码级根因**：`async-profiler` 软件时钟模式订阅 `PERF_TYPE_SOFTWARE`（`cpu-clock`）并在信号处理器尾部调 `ioctl(fd, PERF_EVENT_IOC_REFRESH, 1)` 逐次重武装防重入；Linux 6.17 在内核 `perf_events` `hrtimer` 路径引入了与 `IOC_REFRESH` 冲突的回归缺陷，直接锁死中断上下文。受限容器因无 `perf_events` 权限自动回退至 `-e ctimer`，反而天然免疫该故障。
- **修复与纪律**：Andrei Pangin 于 2025 年 11 月发布 v4.2.1 移除 `PERF_EVENT_IOC_REFRESH` 依赖绕开该内核回归。生产升级主线 Linux 内核前，需在金丝雀节点实跑 5 分钟默认 `-e cpu` 压测；未验证内核应急采样优先指定 `-e ctimer`。

### 5.4 【示意】64 GiB 堆节点误跑非压缩 `GC.heap_dump` 触发 ENOSPC 与零 STW 替代推演

以下为按机制构造的示意场景，数字为算例。设某 OpenJDK 27 节点配 64 vCPU、`-Xms64g -Xmx64g`（G1 GC），数据卷 `/data` 总容 90 GiB、已用 15 GiB（余 75 GiB），当前存活对象 48 GiB。

- **反模式路径（在线盲跑 `jcmd <pid> GC.heap_dump /data/heap.hprof`）**：因省略 `-all`，HotSpot 先执行约 6.5 s 同步 Full GC；随后 64 vCPU 默认启用 24 条并行写入线程（24 MiB 缓冲），按 PR `#13667` 64 GiB 堆 20.923 s 基准折算 48/64 存活比，Phase 1 STW 约 15.69 s，总停顿 22.19 s 直接击穿上游 5 s RPC 超时与探针摘流；紧接着 Phase 2 `DumpMerger` 在 24 个分段已占 48 GiB 的情况下继续合并出 48 GiB 目标文件，瞬时磁盘峰值 96.0 GiB 较 75 GiB 余量缺口 21.0 GiB，最终因 `ENOSPC` 半途失败并写满日志卷。
- **合规路径（先零 STW 剖析，必要时摘流压缩转储）**：带流量下先跑 60 秒 `asprof -e alloc --alloc 512k --live -d 60 -f /data/alloc.jfr <pid>`，按 1.5 GiB/s 分配率采集 184,320 条样本，JFR 仅占 4.22 MiB、全局 STW 为 0 ms 即可定位热点；若需完整引用链，先摘流再跑 `jcmd <pid> GC.heap_dump -gz=1 /data/heap.hprof.gz`，按 3.5 倍压缩比计目标文件降至 13.71 GiB，双倍合并峰值仅 27.43 GiB，距 75 GiB 余量保留 47.57 GiB 安全空间。

---

## 第 6 章 · Runbook：Serviceability 与火焰图生产 12 项核验清单

- [ ] **检查项 1（`/tmp` 套接字防误删保护）**：在运行超 10 天的 Linux 宿主机执行 `grep -R "java_pid" /etc/tmpfiles.d/ /usr/lib/tmpfiles.d/`，确认存在 `x /tmp/.java_pid*` 与 `x /tmp/hsperfdata_*`；缺失则新建 `/etc/tmpfiles.d/jvm.conf` 并执行 `systemd-tmpfiles --create`。
- [ ] **检查项 2（容器 Attach 预启动与只读根兼容）**：对 `readOnlyRootFilesystem: true` 或 PID 1 直跑 `java` 的容器，挂载可写 `/tmp` `emptyDir`（≥ 256 MiB）并加 `-XX:+StartAttachListener`；验证 `ls -la /tmp/.java_pid*` 权限为 `0600` 且属主匹配 JVM UID。
- [ ] **检查项 3（K8s 调试容器跨命名空间预演）**：在精简镜像 Pod 执行 `kubectl debug -it <pod> --target=<app> --image=<debug-img>` 并跑 `jcmd 1 VM.uptime`，确认调试镜像含 JDK-8327114 修复且 UID 匹配（或经审批授 `SYS_PTRACE`），响应耗时 < 2 s。
- [ ] **检查项 4（JEP 451 动态代理策略收口）**：跑 `jcmd <pid> VM.flags` 查 `EnableDynamicAgentLoading` 并检索 `stderr` 动态加载警告；高敏服务设 `-XX:-EnableDynamicAgentLoading` 将代理迁至启动期 `-agentpath:`，保留动态排障通道的服务显式声明 `-XX:+EnableDynamicAgentLoading`。
- [ ] **检查项 5（`GC.heap_dump` 摘流与磁盘 2.2 倍红线校验）**：转储前先跑 `df -BG <dir>` 与 `jcmd <pid> GC.heap_info`；堆 > 8 GiB 先摘流并强制带 `-gz=1`（不用 `-gz=9`），确保可用空间 ≥ `LiveSet / 3.5 × 2.2`（不压缩 ≥ `HeapMax × 2.2`），不达标即改用 `asprof --alloc --live`。
- [ ] **检查项 6（`GC.class_histogram` 显式带 `-all` 防意外 Full GC）**：在线巡检与人工查类分布统一用 `jcmd <pid> GC.class_histogram -all`，仅已摘流节点核对存活对象占比时允许省略 `-all`。
- [ ] **检查项 7（虚拟线程服务用 `Thread.dump_to_file -format=json` 落盘）**：执行 `jcmd <pid> Thread.dump_to_file -format=json /data/td-%p.json`（不传 `-` 免触发 16,000 B 截断），校验含 `"formatVersion": 2` 与 `threadContainers`，按每万条虚拟线程预留 ≥ 15 MiB 磁盘。
- [ ] **检查项 8（`Compiler.CodeHeap_Analytics` 避开冷启动巡检）**：仅在服务预热 > 10 分钟后执行 `jcmd <pid> Compiler.CodeHeap_Analytics aggregate` 与 `FreeSpace`，核查各段空闲率 > 15% 且持锁耗时 < 500 ms；低于 10% 按 JVM-06 扩容 CodeCache。
- [ ] **检查项 9（JVMTI 优化退化与独占能力冲突审计）**：用 `jcmd <pid> VM.command_line` 与 `VM.flags` 确认无残留 `-agentlib:jdwp` 或 `MethodEntry`/`SingleStep` 能力（防触发 `interp_only_mode` 9 倍延迟恶化），保持 `AlwaysRecordEvolDependencies=true`，多代理共存时仅单一代理占用 `can_generate_sampled_object_alloc_events`。
- [ ] **检查项 10（`async-profiler` 版本与 Linux 内核 `perf_events` 兼容验证）**：生产统一部署 `async-profiler` ≥ v4.2.1（推荐 v4.6），核查 `asprof --version` 与 `/proc/sys/kernel/perf_event_paranoid`；升级 Linux 6.17+ 前在金丝雀实跑 5 分钟 `-e cpu` 压测，受限或未验内核显式指定 `-e ctimer`。
- [ ] **检查项 11（`SIGPROF` 与 JFR CPU-Time 互斥检查）**：启 `asprof -e itimer` 或 JFR `jdk.CPUTimeSample`（JEP 509）前先执行 `jcmd <pid> JFR.check`，杜绝同进程双路抢占 `SIGPROF`，统一采用「常驻 JFR 协作采样 + 按需 `asprof -e cpu/ctimer`」分层策略。
- [ ] **检查项 12（连续多事件采样速率与 JFR 落盘配额）**：64 核节点 `cpu` 保持 `-i 10ms`（6,400/s），`alloc` ≥ `512k`，超 2,000 线程时 `wall` ≥ `200ms`，控总速率 ≤ 25,000 样本/s、5 分钟 JFR ≤ 180 MiB，并配 `loop` 轮转与磁盘上限防写满容器卷。

---

## 延伸阅读

本文为《Java 源码长卷》全书收官篇。全书从 8 字节紧凑对象头与类加载出发，贯通模板解释器、分层 JIT、JMM、无 Pinning 虚拟线程、Safepoint/Handshake、G1/分代 ZGC/Shenandoah、堆外 I/O 与 FFM，最终落脚于低扰动观测与线上排障。建议对照阅读以下篇章与兄弟书：

- **本书相邻篇**：
  - [JVM-20｜观测、剖析与生产排障｜JFR 零开销事件引擎、协作式采样与 CPU-Time Profiling](./20-jfr-cooperative-cpu-sampling.md)：深入 JEP 518 协作采样与 JEP 509 Linux CPU 定时器的 HotSpot 实现。
  - [JVM-21｜观测、剖析与生产排障｜NMT 原生内存追踪、容器 cgroup 适配、八类 OOM 与 hs_err 崩溃分析](./21-nmt-oom-hs-err-container-limits.md)：结合 `VM.native_memory`、`System.map` 与 `nativemem` 火焰图排查堆外与容器 OOM。
  - [JVM-13｜内存布局、Safepoint 与垃圾回收｜TLAB 指针碰撞、TTSP 停顿根因与线程局部 Handshake](./13-tlab-allocation-safepoint-handshake.md)：理解安全点偏差与局部握手的底层原语。
  - [JVM-12｜内存模型、锁与虚拟线程｜Virtual Threads、Continuation 冻结/解冻与 synchronized 无 Pinning 演进](./12-virtual-threads-continuations-pinning.md)：理解未挂载虚拟线程 `stackChunkOop` 与 `ThreadContainers` 树。
  - [JVM-06｜解释执行与分层 JIT｜分层编译五级状态机、MethodData 剖析与 CodeCache 治理](./06-tiered-compilation-c1-profiling.md)：对应 `Compiler.CodeHeap_Analytics` 与 `evol_method` 依赖机制。
- **跨语言兄弟书与 SRE 专著**：
  - [Go 源码长卷](https://zyaochen.github.io/go-source-scroll/)：对照 Go 运行时 `pprof`、Execution Tracer 与栈采样设计。
  - [Rust 源码长卷](https://zyaochen.github.io/rust-source-scroll/)：对照原生编译语言在 DWARF 栈展开与 `perf_events` 剖析上的边界。
  - [Python 源码长卷](https://zyaochen.github.io/python-source-scroll/)：对照 CPython 3.15 解释器帧观测与原生扩展剖析架构。
  - [Erlang 源码长卷](https://zyaochen.github.io/erlang-source-scroll/)：对照 BEAM 软实时虚拟机轻量进程追踪与热观测体系。
  - [SRE-Runtime](https://zyaochen.github.io/sre-runtime/) 与 [SRE-System](https://zyaochen.github.io/sre-system/)：从跨语言进程治理与 Linux 内核 `perf_events`/命名空间视角统合生产排障方法论。

---

## 参考文献

[1] OpenJDK 27. attachListener.hpp (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/services/attachListener.hpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/services/attachListener.hpp)

[2] OpenJDK 27. attachListener.cpp (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/services/attachListener.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/services/attachListener.cpp)

[3] OpenJDK 27. os.cpp (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/os.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/os.cpp)

[4] OpenJDK 27. diagnosticFramework.cpp (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/services/diagnosticFramework.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/services/diagnosticFramework.cpp)

[5] OpenJDK 27. diagnosticCommand.cpp (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/services/diagnosticCommand.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/services/diagnosticCommand.cpp)

[6] OpenJDK 27. heapDumper.cpp (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/services/heapDumper.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/services/heapDumper.cpp)

[7] OpenJDK 27. threadService.cpp (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/services/threadService.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/services/threadService.cpp)

[8] OpenJDK 27. ThreadDumper.java (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/jdk/internal/vm/ThreadDumper.java](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/jdk/internal/vm/ThreadDumper.java)

[9] OpenJDK 27. codeHeapState.cpp (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/code/codeHeapState.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/code/codeHeapState.cpp)

[10] OpenJDK 27. jvmtiAgent.cpp (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/prims/jvmtiAgent.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/prims/jvmtiAgent.cpp)

[11] OpenJDK 27. jvmtiManageCapabilities.cpp (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/prims/jvmtiManageCapabilities.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/prims/jvmtiManageCapabilities.cpp)

[12] OpenJDK 27. jvmtiEventController.cpp (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/prims/jvmtiEventController.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/prims/jvmtiEventController.cpp)

[13] OpenJDK 27. jvmtiRedefineClasses.cpp (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/prims/jvmtiRedefineClasses.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/prims/jvmtiRedefineClasses.cpp)

[14] OpenJDK 27. forte.cpp (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/prims/forte.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/prims/forte.cpp)

[15] OpenJDK 27. globals.hpp (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/globals.hpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/globals.hpp)

[16] Ron Pressler, Alex Buckley. JEP 451: Prepare to Disallow the Dynamic Loading of Agents (2023) [https://openjdk.org/jeps/451](https://openjdk.org/jeps/451)

[17] Jean Christophe Beyler. JEP 331: Low-Overhead Heap Profiling (2018) [https://openjdk.org/jeps/331](https://openjdk.org/jeps/331)

[18] Markus Grönlund. JEP 518: JFR Cooperative Sampling (2025) [https://openjdk.org/jeps/518](https://openjdk.org/jeps/518)

[19] Jaroslav Bachorík, Johannes Bechberger, Ron Pressler. JEP 509: JFR CPU-Time Profiling (Experimental) (2025) [https://openjdk.org/jeps/509](https://openjdk.org/jeps/509)

[20] Kevin Walls. JEP 528: Post-Mortem Crash Analysis with jcmd (Candidate) (2026) [https://openjdk.org/jeps/528](https://openjdk.org/jeps/528)

[21] Oracle. Java Platform, Standard Edition Tools Reference — jcmd, Release 25 (2025) [https://docs.oracle.com/en/java/javase/25/docs/specs/man/jcmd.html](https://docs.oracle.com/en/java/javase/25/docs/specs/man/jcmd.html)

[22] Oracle. JVM Tool Interface (JVM TI) Specification, Release 25 (2025) [https://docs.oracle.com/en/java/javase/25/docs/specs/jvmti.html](https://docs.oracle.com/en/java/javase/25/docs/specs/jvmti.html)

[23] Alex Menkov. OpenJDK PR #23405 (JDK-8319055): JCMD should not buffer the whole output of commands (2025) [https://github.com/openjdk/jdk/pull/23405](https://github.com/openjdk/jdk/pull/23405)

[24] Yi Yang. OpenJDK PR #13667 (JDK-8306441): Two phase segmented heap dump (2023) [https://github.com/openjdk/jdk/pull/13667](https://github.com/openjdk/jdk/pull/13667)

[25] Alan Bateman. OpenJDK PR #15581 (JDK-8315702): jcmd Thread.dump_to_file slow with millions of virtual threads (2023) [https://github.com/openjdk/jdk/pull/15581](https://github.com/openjdk/jdk/pull/15581)

[26] Alan Bateman. OpenJDK PR #25429 (JDK-8356870): HotSpotDiagnosticMXBean.dumpThreads and jcmd Thread.dump_to_file updates (2025) [https://github.com/openjdk/jdk/pull/25429](https://github.com/openjdk/jdk/pull/25429)

[27] systemd. Issue #20635: systemd-tmpfiles removes active socket files that have been renamed since bind() (2021–2023) [https://github.com/systemd/systemd/issues/20635](https://github.com/systemd/systemd/issues/20635)

[28] Sebastian Lövdahl. OpenJDK PR #19055 (JDK-8327114): Attach in Linux may have wrong behaviour when pid == ns_pid (Kubernetes debug container) (2024) [https://github.com/openjdk/jdk/pull/19055](https://github.com/openjdk/jdk/pull/19055)

[29] async-profiler. Issue #1578: PERF_TYPE_SOFTWARE events hang the whole machine on Linux 6.17 (2025) [https://github.com/async-profiler/async-profiler/issues/1578](https://github.com/async-profiler/async-profiler/issues/1578)

[30] async-profiler. Profiling Modes Documentation (v4.6) (2026) [https://github.com/async-profiler/async-profiler/blob/master/docs/ProfilingModes.md](https://github.com/async-profiler/async-profiler/blob/master/docs/ProfilingModes.md)

---

上一篇：[JVM-21｜观测、剖析与生产排障｜NMT 原生内存追踪、容器 cgroup 适配、八类 OOM 与 hs_err 崩溃分析](./21-nmt-oom-hs-err-container-limits.md) · [目录](./README.md)
