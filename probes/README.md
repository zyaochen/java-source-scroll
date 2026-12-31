# Java 源码长卷 · 单命令探针集（`probes/`）

本目录提供 6 条单命令探针，使用本机 `java` / `javap` / `jcmd` 直接观察《Java 源码长卷》中的紧凑对象头与压缩指针参数、字节码反汇编、分层 JIT 编译、GC 日志（G1 vs ZGC）、虚拟线程与 Native Memory Tracking（NMT）。

> 说明：`probes/` 用于机制层面的可复现观察，不是正文示意算例的基准复算脚本；不同 OpenJDK 版本标志默认值略有差异（书中基线为 OpenJDK 27）。

## 探针清单

| 脚本 | 观察机制 | 所需工具链 | 对应篇目 |
|---|---|---|---|
| `bash probes/01-header-flags.sh` | 查看 `UseCompactObjectHeaders` / `UseCompressedOops` / `ObjectAlignmentInBytes` | `java` | JVM-01 |
| `bash probes/02-javap-bytecode.sh` | `javac` + `javap -c -p` 观察字符串拼接 `invokedynamic` 字节码 | `javac`, `javap` | JVM-02, JVM-05 |
| `bash probes/03-tiered-compilation.sh` | `-XX:+PrintCompilation` 观察热方法从解释器升至 C1（3 级）与 C2（4 级） | `java` | JVM-06, JVM-07 |
| `bash probes/04-gc-log-zgc-g1.sh` | `-Xlog:gc*` 对比默认 G1 与 `-XX:+UseZGC` 垃圾回收日志 | `java` | JVM-15, JVM-16 |
| `bash probes/05-virtual-threads.sh` | 观测虚拟线程调度与 `synchronized` 块执行（JDK 24+ JEP 491 无 Pinning） | `java` (≥21) | JVM-12 |
| `bash probes/06-nmt-summary.sh` | `-XX:NativeMemoryTracking=summary` + `-XX:+UnlockDiagnosticVMOptions -XX:+PrintNMTStatistics` | `java` | JVM-21 |
