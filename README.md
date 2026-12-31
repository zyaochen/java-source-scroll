# Java 源码长卷

一本按「机制 → 源码 → 演进」三步讲清 HotSpot JVM 与 OpenJDK 27（`jdk-27.0.1.1-ga`）的手绘读本。

正文在 [`book/`](book/README.md)，从总览 JVM-00 读起。在线阅读：<https://zyaochen.github.io/java-source-scroll/>；本地预览：`pip install -r docs-site/requirements.txt && mkdocs serve`。

所属系列：[语言源码长卷与 nginx](https://zyaochen.github.io/lang.html)（跨书检索与运行时对比实验台）。

## 这本书在做什么

HotSpot JVM 走过近三十年，真正在持续进化的不是语法糖，而是它如何在兼容海量字节码生态的前提下，把 8 字节紧凑对象头（Lilliput）、Elastic Metaspace、AOT Cache（Leyden）、C1/C2 分层编译、LockStack 与 ObjectMonitorTable、无 Pinning 虚拟线程、Thread-Local Handshakes、G1 双卡表、分代 ZGC/Shenandoah、FFM API 与 JFR 协作式 CPU 采样一层层落地到 C++ 与核心类库源码里。

这本书的目标很朴素：让你写下一行 `new`、`synchronized`、`volatile`、`Thread.startVirtualThread`、`ByteBuffer.allocateDirect` 或调整一个 `-XX:` 参数时，知道它在 `src/hotspot/share/` 与 `src/java.base/` 里对应哪段源码、是哪个 JEP 改的、为什么改、线上踩过哪些真实生产坑。

- **22 篇正文 + 1 篇总览**，六阶段：对象、类与字节码容器 → 解释执行与分层 JIT → 内存模型、锁与虚拟线程 → 内存布局、Safepoint 与垃圾回收 → 堆外内存、I/O 与跨语言边界 → 观测、剖析与生产排障
- **199 张手绘 SVG**（每篇 9 张 + 总览 1 张，统一由 [sketch-figure](https://github.com/zyaochen/skills) 引擎在 spec 上确定性生成，禁止 `<foreignObject>` 与外链字体）
- **66 起公开事故**（全部来自 OpenJDK PR/Issue、CVE/GHSA 与 Netty、Elastic、Trino、Apache Lucene、Quarkus、Spring Boot、Caffeine、Datadog 等团队公开复盘）与 **6 条单命令探针**（[`probes/`](probes/README.md)：用本机 `java`/`javap`/`jcmd` 直接观察对象头参数、字节码、分层编译、GC 日志、虚拟线程与 NMT）
- **651 条一手引用**，全部来自 openjdk.org/jeps、openjdk/jdk27u 源码、docs.oracle.com 与公开工程复盘

它不教「Java 语法入门」。它聚焦在：HotSpot 怎么排对象内存、怎么分层编译与逆优化、怎么同步与回收、为什么在特定边界下会 OOM 或长尾停顿、以及跨版本 JEP 演进替换了什么。

## 它建立在三份公开资料之上

- 周志明《深入理解 Java 虚拟机》
- Aleksey Shipilëv《JVM Anatomy Quarks》
- [OpenJDK JEP Index](https://openjdk.org/jeps/0) 与 `openjdk/jdk27u` 源码注释

本书重写了其中机制主线，逐条对齐到 **OpenJDK 27**（tag `jdk-27.0.1.1-ga`，commit `03d8fb0da1`，2026-10-27 发布）源码；传统读本未覆盖的现代演进（JEP 534 默认开启 8 字节 Compact Object Headers、JEP 483/514/515/516 Project Leyden AOT Cache、偏向锁彻底移除与 LockStack/ObjectMonitorTable、JEP 491 解除虚拟线程 `synchronized` Pinning、JEP 522 G1 双卡表写屏障、分代 ZGC 低 16 位染色指针与 JEP 521 分代 Shenandoah、JEP 454/472 FFM API 与受限 JNI、JEP 518/509/520 JFR 协作式与 CPU-Time 采样、cgroup v2 与 NMT 红黑树等）均按一手源码续写。

## 目录结构

| 路径 | 内容 |
|---|---|
| `book/README.md` | JVM-00 总览、阅读路线与问题速查 |
| `book/NN-slug.md` | 第 NN 篇正文，文件名编号与标题里的 `JVM-NN` 一致 |
| `book/assets/NN-slug/fig-KK.svg` | 配图 SVG（已生成可直接浏览） |
| `figures/NN-slug/KK.json` | 配图 spec：判断句标题、结构要素、数字与来源 |
| `probes/` | 单命令编译器/运行时探针，说明见 [`probes/README.md`](probes/README.md) |
| `book.json` | 篇号前缀、阶段名与门禁阈值 |
| `tools/check_book.py` | 全书门禁：标题格式、引用一一对应、配图标题对账、Runbook 清单、篇幅与禁用词 |
| `tools/build_figures.py` | 从 spec 生成 SVG；`--check` 校验已提交的 SVG 是否与 spec 一致 |
| `mkdocs.yml`、`docs-site/` | 在线阅读站配置、构建钩子与锁定依赖 |

## 本地校验

```bash
python3 -m unittest discover -s tools     # check_book 单测
python3 -m unittest discover -s docs-site # MkDocs 构建钩子单测
python3 tools/check_book.py --all         # 全部 Markdown 门禁检查
python3 tools/build_figures.py --check    # 配图 spec ↔ SVG 一致性
```

## 限制

- 所有事实只用公开来源。「公开事故」标【公开事故】并附复盘或通告链接；按机制构造的算例标【示意】，参数与算式在正文给出；`probes/` 仅作机制层面的可复现观察，不替代真实线上负载压测。
- 算例与布局模型锚定 64 位 LP64 与 OpenJDK 27（`jdk-27.0.1.1-ga`）源码，不替代真实线上负载的基准压测。
- 内部结构体字段、实验参数与前沿特性随 JDK 迭代会持续变化。如发现过期或疏漏，欢迎提 Issue。

## 许可

[MIT](LICENSE)。文中引用的官方文档、JEP、论文与公开技术复盘，版权归原作者所有。
