# JVM-02｜对象、类与字节码容器｜Class 文件格式、双亲委派类加载、Metaspace 与类卸载

> **一句话**：Class 字节流经由固定段序解码与线性栈图验证进入 HotSpot，借双亲委派与按类名分片锁确立唯一类型身份，随后落入以 15 级伙伴树和 64 KiB 懒提交粒度驱动的 Elastic Metaspace，并只在所属 ClassLoaderData 整体失活或非强引用 Hidden Class 不可达时才被完整回收。
>
> 🎯 **这篇文档解决什么问题**：线上服务遇到类加载启动死锁、容器抛出 LinkageError、空载 Full GC 后原生内存 RSS 不降，或动态代理与脚本引擎在数小时内触发 OutOfMemoryError: Metaspace 与 Compressed class space 时，借助 OpenJDK 27 源码打通从 `.class` 字节流到 Metaspace 物理页归还操作系统的完整因果链。
>
> 使用方式：全篇以 OpenJDK 27（`jdk-27.0.1.1-ga`，commit `03d8fb0da1`）源码与 Java SE 27 虚拟机规范为基线，全部容量、碎片与耗尽时长均可由配套纯标准库脚本复算。文中公开资料核对于 2026 年 12 月。

## 导读 · 先给结论

- **结论 1（Class 验证已收敛为单趟线性扫描）**：HotSpot 对主版本大于等于 50 的类走 Split Verification，借 `StackMapTable` 线性校核栈帧；主版本大于等于 51（JDK 27 为 71）按 `NOFAILOVER_MAJOR_VERSION` 禁回退旧推断验证器 [[1]](https://docs.oracle.com/javase/specs/jvms/se27/html/jvms-4.html) [[4]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/classfile/verifier.cpp)。
- **结论 2（并行类加载依赖整条继承链注册）**：`ClassLoader.loadClass` 靠 `parallelLockMap` 按类名分片加锁；但 `ParallelLoaders.register` 要求直接父类已注册，中间父类漏调 `registerAsParallelCapable()` 会令子类退化为锁 `this` 引发死锁 [[5]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/lang/ClassLoader.java) [[23]](https://github.com/spring-projects/spring-boot/issues/41665)。
- **结论 3（Elastic Metaspace 将微加载器碎片从 95.00% 压至 40.04%）**：JEP 387 以 15 级伙伴树管理 16 MiB 至 1 KiB 块，按 64 KiB 颗粒懒提交与 `uncommit` 归还 OS；10,000 个单小类微加载器总占用由经典 351.56 MiB 降至 58.59 MiB，改用 Hidden Class 压至 29.30 MiB [[11]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/memory/metaspace/chunklevel.hpp) [[19]](https://openjdk.org/jeps/387)。
- **结论 4（JDK 27 紧凑对象头重塑 4 GiB 压缩类空间对齐边界）**：JDK 27 通过 JEP 534（延续 JDK 25 JEP 519）将 `UseCompactObjectHeaders` 默认设为 `true`，把 `narrowKlass` 缩至 22 位并动态选移位 6–10；默认 1 GiB 选 `shift=9`（512 B 对齐，600 B 类占 1024 B 槽，上限 1,048,575 类），4 GiB 硬帽下 `shift=10` 恰好容 4,194,303 类（$`2^{22} - 1`$） [[14]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/oops/compressedKlass.cpp) [[22]](https://openjdk.org/jeps/519)。
- **结论 5（常规类按 CLD 整体卸载，仅非强引用 Hidden Class 可独立离场）**：任何残留 `ThreadLocal` 或静态缓存都会钉死整棵 `ClassLoaderData`。JDK 24–27 已用标准 `java.lang.classfile`（JEP 484）、`Lookup.defineHiddenClass`（JEP 371）与 MethodHandle 反射（JEP 416）替换第三方 ASM 与旧动态类膨胀路径 [[18]](https://openjdk.org/jeps/371) [[20]](https://openjdk.org/jeps/416) [[21]](https://openjdk.org/jeps/484)。

从四维视角看，本篇在结构维拆解 `.class` 布局、常量池、`InstanceKlass` 与 `ClassLoaderData`；在时序维追踪双亲委派、`parallelLockMap`、`PlaceholderTable` 与 `<clinit>` 监视器并发交互；在成本维量化伙伴块碎片、64 KiB 懒提交、类空间 80% 裁剪与动态类泄漏耗尽曲线；在演进维贯通 JDK 7 PermGen 至 JDK 27 现代字节码容器的完整路径。

![从 PermGen 到 Elastic Metaspace 的四次架构解耦](assets/02-classfile-classloader-metaspace/fig-01.svg)

| 章节 | 回答的线上问题 | 核心机制 | 首选工具 |
|---|---|---|---|
| 第 1 章 | 格式异常、`VerifyError` 与 `<clinit>` 失败为何卡住服务 | `ClassFileParser`、常量池、Split Verification 与生命周期 | `javap -v`、`-Xlog:class+init` |
| 第 2 章 | 自定义加载器为何引发死锁、类冲突或 `LinkageError` | 双亲委派、`parallelLockMap`、`PlaceholderTable` 与加载约束表 | `jcmd VM.classloaders`、`jstack` |
| 第 3 章 | Metaspace 与 Compressed Class Space 各自耗尽的原因与上限 | Elastic Metaspace 15 级伙伴树、64 KiB 懒提交与 22 位窄类指针 | `jcmd VM.metaspace`、`jstat -gc` |
| 第 4 章 | Full GC 后类数不降的根因与动态字节码安全卸载方案 | `ClassLoaderData` 存活判定、Hidden Class、MethodHandle 与 Class-File API | `-Xlog:class+unload`、Eclipse MAT |
| 第 5 章 | 加载锁死锁、`<clinit>` 挂死与 Groovy Metaspace OOM 如何定位 | 3 起公开事故根因拆解 + 规则引擎动态编译泄漏算例 | `jcmd VM.native_memory`、线程转储 |
| 第 6 章 | 线上 Metaspace 膨胀、类加载阻塞与容器 OOM 处置清单 | 12 项量化基线、参数防坑阈值与应急回滚动作 | `jcmd`、`-Xlog:metaspace*`、JFR |

---

## 第 1 章 · Class 文件解码、常量池与 Split Verification 机制

Java 平台无关性的契约载体是 `.class` 二进制容器 [[1]](https://docs.oracle.com/javase/specs/jvms/se27/html/jvms-4.html)。字节流在变成内存中可执行的 `InstanceKlass` 之前，依次穿过 `ClassFileParser` 结构解码与 `Verifier` 字节码校验两道关口。

### 1.1 ClassFile 二进制布局与 `ClassFileParser` 顺序解码

依据《Java 虚拟机规范（Java SE 27 版）》第 4 章，`.class` 文件是按大端序排列的无分隔符紧凑流，仅由无符号整数 `u1`、`u2`、`u4` 及长度前置表构成。OpenJDK 27 的 `classFileParser.cpp` 在 `ClassFileParser::parse_stream` 中严格按段序消费字节流 [[3]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/classfile/classFileParser.cpp)：

```text
ClassFile {
    u4 magic;                // 0xCAFEBABE (JAVA_CLASSFILE_MAGIC)
    u2 minor_version;        // 预览特性 65535，正式版 0
    u2 major_version;        // JDK 8=52, 17=61, 21=65, 25=69, 27=71
    u2 constant_pool_count;  // 槽位数 + 1（有效索引 1 .. count-1）
    cp_info constant_pool[constant_pool_count - 1];
    u2 access_flags;         // ACC_PUBLIC / FINAL / INTERFACE / MODULE
    u2 this_class;           // CONSTANT_Class_info
    u2 super_class;          // 除 Object 外非 0
    u2 interfaces_count;     // interfaces[interfaces_count]
    u2 fields_count;         // field_info[fields_count]
    u2 methods_count;        // method_info[methods_count]
    u2 attributes_count;     // attribute_info[attributes_count]
}
```

进入 `parse_stream` 后，HotSpot 在分配 `InstanceKlass` 前执行四项前置硬校验：

1. **魔数校验**：核对前 4 字节为 `0xCAFEBABE`，不符立即抛 `ClassFormatError`（常见于截断文件或损坏 JAR 条目）。
2. **版本号校验**：支持 `JAVA_MIN_SUPPORTED_VERSION = 45` 至 `JAVA_27_VERSION = 71`。主版本大于 71 抛 `UnsupportedClassVersionError`；`minor_version == 65535` 仅在 `major_version == 71` 且开启 `--enable-preview` 时放行。
3. **类名一致性校验**：对非隐藏类，请求名 `_class_name` 与常量池 `this_class` 内部名不符时抛 `NoClassDefFoundError: <expected> (wrong name: <actual>)`，文件存在但内部名错配。
4. **标志合法性**：接口不可兼带 `ACC_FINAL` 或 `ACC_ENUM`；`ACC_MODULE` 类不可含父类、接口、字段或方法。

解码完毕后，`ClassFileParser::create_instance_klass` 在目标 `ClassLoaderData` 压缩类空间分配 `InstanceKlass`，填充字段布局、`vtable`/`itable` 与 `Method`/`ConstMethod`，并在堆内分配 `java.lang.Class` 镜像建立双向指针。

![Class 文件流按固定段序进入常量池与验证器](assets/02-classfile-classloader-metaspace/fig-02.svg)

### 1.2 常量池的静态符号表与运行时动态链接

`constant_pool` 承载字面量与符号引用两类条目。HotSpot 在 `parse_constant_pool` 中分两趟解析，四处边界值得关注：

- **索引从 1 计数与双槽规则**：索引 0 留空表示无引用；`JVM_CONSTANT_Long` 与 `JVM_CONSTANT_Double` 各占两个连续槽位，字节码生成器漏算幽灵槽即触发 `ClassFormatError`。
- **65,535 硬上限**：受 `u2` 宽度约束，单类常量池最多 65,534 项，单方法 `Code` 字节码最大 65,535 字节；巨型代码生成器越界会在编译或加载期报 `too many constants` 或 `code too large`。
- **UTF-8 符号进 `SymbolTable` 去重**：`JVM_CONSTANT_Utf8` 不在各 Metaspace 重复拷贝，而是存入 C++ 堆全局 `SymbolTable` 做引用计数去重，卸载时递减计数。
- **延迟解析与 `ConstantPoolCache`**：跨类引用初始为未解析符号，待字节码首次执行 `getfield`/`invokevirtual`/`invokedynamic` 时才解析并将直接偏移、`Method*` 或 `CallSite` 缓存至 `ConstantPoolCache`（及 JDK 22+ 拆分出的 `ResolvedFieldEntry`/`ResolvedMethodEntry`）。

| 常量池标签组 | 代表常量类型（`JVM_CONSTANT_*`） | 载荷特征 | 运行时承载与行为 |
|---|---|---|---|
| 标量字面量 | `Integer` / `Float` / `Long` / `Double` | 4 B 或 8 B（后者占 2 槽） | `ConstantPool` 槽位，`ldc`/`ldc2_w` 直读 |
| 符号与字符串 | `Utf8` / `String` / `NameAndType` | 改良 UTF-8 或双 u2 索引 | `SymbolTable`（C 堆去重）+ `StringTable` 按需驻留 |
| 类型与成员引用 | `Class` / `Fieldref` / `Methodref` / `InterfaceMethodref` | 单或双 u2 索引 | 解析后落入 `ConstantPoolCache` 偏移或指针 |
| 动态调用与常量 | `MethodHandle` / `MethodType` / `Dynamic` / `InvokeDynamic` | 引导方法索引 + 签名 | 绑定 `BootstrapMethods` 属性与 `CallSite` |
| 模块描述符（JDK 9+） | `Module` / `Package` | 单 u2 指向 `Utf8` | 仅合法出现在 `module-info.class` |

### 1.3 Split Verification、`StackMapTable` 帧压缩与验证开关

早期 JVM（JDK 1.0–1.5）采用数据流类型推断验证器，在控制流图上迭代求解各基本块类型集合直至不动点，CPU 开销高昂。自 JDK 6（主版本 50）起，规范引入「拆分验证（Split Verification）」：`javac` 编译期为每个跳转目标与异常处理器入口预先算好精确栈帧快照，以压缩差分格式写入 `StackMapTable`；加载期 HotSpot 的 `ClassVerifier` 单趟线性扫描字节码并在汇合点比对预期栈帧即可。

`stackMapTableFormat.hpp` 定义了 7 种按 tag 字节区分的差分帧格式：

- **`same_frame`（0–63）**：局部变量不变且栈空，偏移增量嵌于 tag 内，总长仅 1 字节；
- **`same_locals_1_stack_item_frame`（64–127）**：局部变量不变且栈顶恰有 1 项（如 `catch` 压入异常对象）；
- **扩展帧（`same_locals_1_stack_item_extended` 247 / `same_frame_extended` 251）**：用 `u2 offset_delta` 跨越大于 63 字节跳转；
- **增减帧（`chop_frame` 248–250 / `append_frame` 252–254）**：从局部变量表尾部裁剪或追加 1 至 3 个变量；
- **`full_frame`（255）**：兜底完整编码全部局部变量与操作数栈类型。

OpenJDK 27 `verifier.cpp` 的双轨分流划定了明确的版本红线 [[4]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/classfile/verifier.cpp)：

```cpp
// src/hotspot/share/classfile/verifier.hpp & verifier.cpp (OpenJDK 27)
// STACKMAP_ATTRIBUTE_MAJOR_VERSION = 50, NOFAILOVER_MAJOR_VERSION = 51
if (klass->major_version() >= STACKMAP_ATTRIBUTE_MAJOR_VERSION) {
  ClassVerifier split_verifier(jt, klass);
  split_verifier.verify_class(THREAD);
  exception_name = split_verifier.result();

  bool can_failover = !(CDSConfig::is_dumping_classic_static_archive() ||
                        CDSConfig::is_dumping_final_static_archive()) &&
                      klass->major_version() < NOFAILOVER_MAJOR_VERSION;
  if (can_failover && !HAS_PENDING_EXCEPTION &&
      (exception_name == vmSymbols::java_lang_VerifyError() ||
       exception_name == vmSymbols::java_lang_ClassFormatError())) {
    exception_name = inference_verify(klass, message_buffer, message_buffer_len, THREAD);
  }
} else {
  exception_name = inference_verify(klass, message_buffer, message_buffer_len, THREAD);
}
```

这段逻辑带来三项直接后果：第一，主版本大于等于 51（JDK 7–27）禁止回退旧验证器，旧字节码插桩工具修改分支后若漏算 `StackMapTable` 即直接抛 `VerifyError`；第二，`BytecodeVerificationRemote` 默认 `true`、`BytecodeVerificationLocal` 默认 `false`，生产环境不应关闭远程验证，否则畸形字节码在 JIT 编译后可引发原生 SIGSEGV；第三，验证期做子类型检查会按需加载父类或参数类型（不触发初始化），且 `Verifier::verify` 入口会主动调用 `klass->java_mirror()->identity_hash()` 预写镜像哈希以防 Safepoint 上下文冲突。

### 1.4 类生命周期五阶段与 `<clinit>` 初始化监视器

类的加载与激活遵循《Java 虚拟机规范》第 5 章的五阶段模型：加载、验证、准备、解析与初始化（中间三步合称链接） [[2]](https://docs.oracle.com/javase/specs/jvms/se27/html/jvms-5.html)。

![加载验证准备解析初始化五步严格守序推进](assets/02-classfile-classloader-metaspace/fig-03.svg)

四条并发与语义不变量贯穿其中：

- **准备阶段仅写零值**：静态变量自 JDK 8 起随 `java.lang.Class` 镜像存于 Java 堆，准备阶段写入零值（0/`false`/`null`），仅带编译期 `ConstantValue` 的 `static final` 常量在此直接赋值。
- **解析阶段惰性推迟**：HotSpot 默认把符号解析推迟至指令首次执行，避免为冷分支提前加载缺失依赖。
- **初始化监视器串行化 `<clinit>`**：仅在六类主动引用触发时执行 `<clinit>()`，`InstanceKlass::initialize_impl` 对该类初始化监视器加锁并置 `_init_state = being_initialized`，并发到达的其他线程阻塞等待直至 `fully_initialized`。
- **初始化失败不可逆**：`<clinit>()` 抛出未捕获异常会将 `_init_state` 永久标记为 `initialization_error`，首发线程收 `ExceptionInInitializerError`，此后任何线程触碰该类均直接收 `NoClassDefFoundError: Could not initialize class ...`。

---

## 第 2 章 · 双亲委派、模块路由、并行类加载锁与防死锁体系

在 JVM 中，类型的运行时唯一身份由二元组 `(Defining ClassLoader, 全限定类名)` 确定 [[2]](https://docs.oracle.com/javase/specs/jvms/se27/html/jvms-5.html)。不同加载器载入相同字节流会产出两份互不兼容的 `InstanceKlass`。

### 2.1 JDK 9–27 三层内置加载器与模块化直派

自 JDK 9 引入模块系统（JEP 261）至 OpenJDK 27，内置加载器演进为两项核心变化 [[17]](https://openjdk.org/jeps/261)：

1. **三层职责重划**：Bootstrap ClassLoader（C++ 实现，Java 侧 `null`）承载 `java.base` 等核心模块；`PlatformClassLoader` 取代 `ExtClassLoader`（不再继承 `URLClassLoader`），承载 `java.sql`、`java.xml` 等平台模块；`AppClassLoader` 承载 `-cp` 与 `--module-path` 业务类。
2. **模块包映射直派**：内置加载器继承 `BuiltinClassLoader`，维护包名到模块定义加载器的映射表。加载命名模块类时直派目标加载器，省去逐级试探与 `ClassNotFoundException` 构造开销，仅未命名模块回退经典双亲委派。

### 2.2 `ClassLoader.loadClass` 源码与 `parallelLockMap` 并发分片锁

OpenJDK 27 `ClassLoader.java` 的双亲委派与按类名分片锁实现如下 [[5]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/lang/ClassLoader.java)：

```java
// src/java.base/share/classes/java/lang/ClassLoader.java (OpenJDK 27)
protected Class<?> loadClass(String name, boolean resolve) throws ClassNotFoundException {
    synchronized (getClassLoadingLock(name)) {
        Class<?> c = findLoadedClass(name);
        if (c == null) {
            try {
                c = (parent != null) ? parent.loadClass(name, false) : findBootstrapClassOrNull(name);
            } catch (ClassNotFoundException e) { /* 父加载器未命中 */ }
            if (c == null) c = findClass(name);
        }
        if (resolve) resolveClass(c);
        return c;
    }
}

protected Object getClassLoadingLock(String className) {
    Object lock = this;
    if (parallelLockMap != null) {
        Object newLock = new Object();
        lock = parallelLockMap.putIfAbsent(className, newLock);
        if (lock == null) lock = newLock;
    }
    return lock;
}
```

Java 7 借 `parallelLockMap`（`ConcurrentHashMap<String, Object>`）取代旧版整实例锁 `this`，既提升多核启动并发又规避交叉委派 AB-BA 死锁，但有两处暗礁：

1. **继承链全员注册约束**：`ParallelLoaders.register(c)` 仅在 `loaderTypes.contains(c.getSuperclass())` 成立时返回 `true`；中间任意父类漏调 `registerAsParallelCapable()` 会使子类注册静默返回 `false`、`parallelLockMap` 退化为 `null`（锁回 `this`），Spring Boot 3.2/3.3 死锁回归即源于此 [[23]](https://github.com/spring-projects/spring-boot/issues/41665)。
2. **`parallelLockMap` 只增不减**：写入的 `(className, lockObject)` 永不回收，向常驻加载器请求数百万个动态唯一类名会在堆内持续堆积。

![双亲委派自底向上查缓存并按类名分片加锁](assets/02-classfile-classloader-metaspace/fig-04.svg)

常见类加载入口的行为差异对照如下：

| 对比维度 | `Class.forName(name)` | `Class.forName(name, false, loader)` | `ClassLoader.loadClass(name)` |
|---|---|---|---|
| 默认执行阶段 | 加载 + 链接 + 初始化（执行 `<clinit>`） | 仅加载（不初始化） | 仅加载（`resolve=false`，不初始化） |
| 支持数组描述符 | 支持（如 `[Ljava.lang.String;`） | 支持 | 不支持（抛 `ClassNotFoundException`） |
| `<clinit>` 死锁风险 | 高（并发竞争初始化锁） | 低 | 低（延后至首次主动引用） |
| 典型场景 | JDBC 驱动注册、主动触发静态块 | 注解扫描、元数据探测 | 容器延迟装配与按需加载 |

### 2.3 HotSpot `SystemDictionary`、`PlaceholderTable` 与加载约束表

HotSpot C++ 层用三张表捍卫类型系统不变量：每 `ClassLoaderData` 独立的 `Dictionary`、全局 `PlaceholderTable` 与 `LoaderConstraintTable` [[6]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/classfile/systemDictionary.cpp) [[7]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/classfile/loaderConstraints.cpp)。主入口 `SystemDictionary::resolve_instance_class_or_null` 按如下时序协调并发：

```text
resolve_instance_class_or_null(name, class_loader):
  1. 查 loader_data->dictionary()->find(name)：命中直返 InstanceKlass*（无锁快路径）
  2. 持 SystemDictionary_lock 检查 PlaceholderTable：
     - 同线程已登记 LOAD_INSTANCE 或 DETECT_CIRCULARITY -> 抛 ClassCircularityError
     - 非并行加载器且他线程已登记 LOAD_INSTANCE -> 等待其完成
     - 插入本线程 LOAD_INSTANCE 占位符
  3. 释放锁并回调 Java 层 class_loader.loadClass(name)：
     - 解析超类/接口前插 DETECT_CIRCULARITY 占位；defineClass 提交时插 DEFINE_CLASS 占位
  4. 重获锁：移除占位符，写入 loader_data->_dictionary，校验 LoaderConstraintTable，唤醒等待者
```

每 CLD 独立 `Dictionary` 让类卸载可直接整表释放且无全局写锁竞争；`PlaceholderTable` 的三态枚举（`LOAD_INSTANCE = 1`、`DETECT_CIRCULARITY = 2`、`DEFINE_CLASS = 3`）分别防循环继承与并发重复定义；`LoaderConstraintTable` 则在 `check_signature_loaders` 中校验跨加载器方法签名类型一致性，若两加载器对同一约束名解析出不同 `Klass*` 立即抛 `LinkageError: loader constraint violation` [[7]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/classfile/loaderConstraints.cpp)。

### 2.4 打破双亲委派的四种工程模式对照

![四类类加载机制在委派方向与并发锁上各异](assets/02-classfile-classloader-metaspace/fig-05.svg)

工程实践中针对隔离与回调需求形成了四类模式：Tomcat `ParallelWebappClassLoader` 与 Kafka Connect `PluginClassLoader` 采用子优先反转加载隔离依赖版本（跨界共享接口与 DTO 需保留在父加载器白名单）；JDBC 与 SPI 经线程上下文类加载器（TCCL）逆向回调子加载器（切换后未还原会钉死加载器）；CGLIB 与旧代理直接向常规加载器 `defineClass` 易致元空间膨胀；JDK 15+ Hidden Classes（JEP 371）不入 `Dictionary` 且支持独立非强引用卸载 [[18]](https://openjdk.org/jeps/371)。

---

## 第 3 章 · Elastic Metaspace 内核与 Compressed Class Space 容量边界

JDK 8 经 JEP 122 移除堆内 PermGen、将类元数据迁至原生内存 Metaspace [[16]](https://openjdk.org/jeps/122)。JDK 16 的 JEP 387（Elastic Metaspace）重写了分配器以根治微加载器高碎片与退页滞后 [[19]](https://openjdk.org/jeps/387)；JDK 27 默认开启 Compact Object Headers（JEP 534，延续 JDK 25 JEP 519）后，压缩类空间的寻址与容量上限进一步重塑 [[22]](https://openjdk.org/jeps/519)。

### 3.1 `ClassLoaderData`、双 Arena 隔离与 `FreeBlocks` 二级复用

每个存活 `ClassLoader`（及每个非强引用 Hidden Class）绑定一个 C++ `ClassLoaderData`（CLD），其 `ClassLoaderMetaspace` 划分两座独立 `MetaspaceArena` [[8]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/classfile/classLoaderData.cpp)：

- **非类空间 Arena（`non_class_space_arena`）**：存 `Method`、`ConstMethod`、`ConstantPool`、字节码与注解（占总 Metaspace 约 80%–85%），由 64 位默认 64 MiB 的 `VirtualSpaceNode` 链表动态扩展，受 `-XX:MaxMetaspaceSize`（默认 `max_uintx`）限制提交总量 [[10]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/memory/metaspace.cpp)。
- **压缩类空间 Arena（`class_space_arena`）**：专存需被 `narrowKlass` 编码寻址的 `Klass` 本体，由启动期一次性 `mmap` 保留的单一连续虚拟区间构成，默认 `-XX:CompressedClassSpaceSize=1g`，运行期无法追加第二节点。

Arena 常态走 `current_chunk()` 指针碰撞；针对 `RedefineClasses` 替换旧方法或切块残余的提前释放块，挂载 `FreeBlocks` 二级复用池：1–32 字（8 B–256 B）进 `BinList32` 实现 $`O(1)`$ 精确复用，大于 32 字进二叉搜索树 `BlockTree` 最优适配；切块前优先尝试原地吞并空闲后继伙伴翻倍（`_enlarge_chunks_in_place = true`）。

### 3.2 15 级伙伴树、`ArenaGrowthPolicy` 与 64 KiB 懒提交退还

Elastic Metaspace 依托三组源码常量实现低碎片与快退页 [[11]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/memory/metaspace/chunklevel.hpp) [[12]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/memory/metaspace/metaspaceArenaGrowthPolicy.cpp) [[13]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/memory/metaspace/chunkManager.cpp)：

1. **15 级伙伴树（`chunklevel.hpp`）**：根块（level 0）为 16 MiB（`MAX_CHUNK_BYTE_SIZE`），逐级对半分裂共 15 级至 level 14 的 1 KiB（`MIN_CHUNK_BYTE_SIZE`）。申请小块自动分裂大块，归还时由 `VirtualSpaceNode::merge` 自动合并相邻空闲伙伴。
2. **三类渐进增长策略（`metaspaceArenaGrowthPolicy.cpp`）**：JDK 27 移除 `ReflectionMetaspaceType` 后仅剩三类：`BootMetaspaceType`（non-class `4 MiB, 1 MiB...`；class `256 KiB...`）、`StandardMetaspaceType`（non-class `4K, 4K, 4K, 8K, 16K...`；class `2K, 2K, 4K, 8K, 16K...`）与 `ClassMirrorHolderMetaspaceType`（Hidden Class，两区均 `1K...`）。
3. **64 KiB 懒提交与 `ChunkManager::purge()`**：提交颗粒 `_commit_granule_bytes = 64 KiB`。虚拟区间默认零 RSS，触及新颗粒才 `commit`；类卸载触发 `purge()` 时，所有合并后大于等于 64 KiB 的空闲块立即 `uncommit_locked()` 归还物理页给 OS。

![伙伴树按 16 MiB 至 1 KiB 拆分并按 64 KiB 懒提交](assets/02-classfile-classloader-metaspace/fig-06.svg)

以 10,000 个隔离微加载器各载 1 个小类（净 1.2 KiB 非类 + 0.6 KiB `InstanceKlass` = 1.8 KiB，总净需 17.57 MiB）为例复算四代策略：

| 分配方案（10,000 个单小类加载器） | 非类首块 | 类空间首块 | 每加载器容量 | 总分配容量 | 有效元数据 | 内部碎片率 |
|---|---|---|---|---|---|---|
| JDK 8–15 经典常规 SmallChunk | 32 KiB | 4 KiB | 36 KiB | 351.56 MiB | 17.57 MiB | 95.00% |
| JDK 8–15 经典匿名 SpecializedChunk | 8 KiB | 2 KiB | 10 KiB | 97.66 MiB | 17.57 MiB | 82.01% |
| JDK 27 Elastic `StandardMetaspaceType` | 4 KiB | 2 KiB | 6 KiB | 58.59 MiB | 17.57 MiB | 70.02% |
| JDK 27 Elastic `ClassMirrorHolder`（Hidden） | 2 KiB（按需升 lv13） | 1 KiB | 3 KiB | 29.30 MiB | 17.57 MiB | 40.04% |

### 3.3 JDK 27 紧凑对象头（22 位 `narrowKlass`）与 4 GiB 类空间上限

JDK 27 默认启用 8 B 紧凑对象头（`UseCompactObjectHeaders=true`），将 `narrowKlass` 收窄至 22 位塞入 `markWord` 高位，由 `CompressedKlassPointers::initialize` 按类空间长度动态选 `shift`（6 至 10，对齐 64 B 至 1024 B） [[14]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/oops/compressedKlass.cpp) [[22]](https://openjdk.org/jeps/519)：

```cpp
// src/hotspot/share/oops/compressedKlass.cpp (OpenJDK 27)
size_t CompressedKlassPointers::max_klass_range_size() {
  const size_t encoding_allows = nth_bit(narrow_klass_pointer_bits() + max_shift());
  constexpr size_t cap = 4 * G;
  return MIN2(encoding_allows, cap);
}
// COH 模式动态选择最小移位（DEFAULT_CACHE_LINE_SIZE = 64 -> log2 = 6）：
int s = max_shift(); // 10
while (s > log_cacheline && ((size_t)nth_bit(narrow_klass_pointer_bits() + s - 1) > len)) {
  s--;
}
_shift = s;
```

由此可得编码空间与最大类数公式（扣减 `narrowKlass = 0` 空指针槽）：

$$
\text{EncodingRange} = 2^{\text{bits} + \text{shift}}, \qquad \text{KlassAlignment} = 2^{\text{shift}}, \qquad N_{\max} = \left\lfloor \frac{\text{CCS}}{\lceil \text{sizeof}(\text{InstanceKlass}) / 2^{\text{shift}} \rceil \cdot 2^{\text{shift}}} \right\rfloor - 1
$$

以典型 600 B `InstanceKlass` 代入复算：

| 编码模式 | `CompressedClassSpaceSize` | 选定 `shift` | 对齐步长 | 600 B 类实占槽位 | 理论最大类数 |
|---|---|---|---|---|---|
| JDK 27 默认 COH（22 位） | 128 MiB | 6 | 64 B | 640 B | 209,714 |
| JDK 27 默认 COH（22 位） | 256 MiB | 7 | 128 B | 640 B | 419,429 |
| JDK 27 默认 COH（22 位） | 512 MiB | 8 | 256 B | 768 B | 699,049 |
| JDK 27 默认 COH（22 位） | 1024 MiB（默认） | 9 | 512 B | 1024 B | 1,048,575 |
| JDK 27 默认 COH（22 位） | 2048 MiB | 10 | 1024 B | 1024 B | 2,097,151 |
| JDK 27 默认 COH（22 位） | 4096 MiB（上限） | 10 | 1024 B | 1024 B | 4,194,303 |
| 关闭 COH（`-XX:-UseCompactObjectHeaders`） | 1024 MiB | 0 | 8 B | 600 B | 1,789,568 |
| 关闭 COH（`-XX:-UseCompactObjectHeaders`） | 4096 MiB（上限） | 0 | 8 B | 600 B | 7,158,277 |

![紧凑对象头用 22 位窄指针与移位守住 4 GiB 类空间](assets/02-classfile-classloader-metaspace/fig-07.svg)

COH 下 `shift=10` 时 $`2^{22+10} = 4\text{ GiB}`$，最大恰好容 $`2^{22} - 1 = 4,194,303`$ 类；默认 1 GiB 下因严格大于判定落定 `shift=9`（512 B 对齐），实装上限 1,048,575 类。同时，`Metaspace::ergo_initialize` 强制将类空间压至不超过 `MaxMetaspaceSize` 的 80% 并向上对齐 16 MiB 根块 [[10]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/memory/metaspace.cpp)：

| 配置 `-XX:MaxMetaspaceSize` | 请求 `-XX:CompressedClassSpaceSize` | 80% 限值 | 对齐 16 MiB 后实际保留 CCS |
|---|---|---|---|
| 256 MiB | 1024 MiB（默认） | 204.8 MiB | 208 MiB |
| 512 MiB | 1024 MiB（默认） | 409.6 MiB | 416 MiB |
| 1024 MiB | 1024 MiB（默认） | 819.2 MiB | 832 MiB |
| 2048 MiB | 1024 MiB（默认） | 1638.4 MiB | 1024 MiB |
| 4096 MiB | 4096 MiB | 3276.8 MiB | 3280 MiB |

### 3.4 高水位阻尼、`MetaspaceSize` 误区与两类 OOM 辨析

`-XX:MetaspaceSize`（64 位默认 21 MiB）代表首次触发 Metaspace 驱动 GC 的高水位线 `capacity_until_GC`，不表示初始预分配。微服务冷启动常耗 100–160 MiB，保持默认 21 MiB 会引发多次启动期 `Metadata GC Threshold` 停顿，生产常将其设至稳态上方（如 `256m`）。类卸载后空闲率高于 `MaxMetaspaceFreeRatio`（70%）时，`MetaspaceGC::compute_new_size` 施加四步缩容阻尼（连续 4 次回调分别缩 0%、10%、40%、100%），防止水位抖动。

分配失败时，`Metaspace::report_metadata_oome` 区分两类异常文案 [[10]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/memory/metaspace.cpp)：申请 `Klass` 超出类空间报 `java.lang.OutOfMemoryError: Compressed class space`（如 2025 年公开的 Eclipse BIRT 讨论 `#2170`，生产 Tomcat 在配置 `-XX:CompressedClassSpaceSize=2g` 下仍抛出此异常，社区排查指向疑似与 Mozilla Rhino 动态类生成相关的已知问题 [[26]](https://github.com/eclipse-birt/birt/discussions/2170)）；非类区或整体触顶 `MaxMetaspaceSize` 则报 `java.lang.OutOfMemoryError: Metaspace`。

---

## 第 4 章 · 类卸载充要条件、动态类泄漏治理与 JDK 24–27 字节码 API 演进

### 4.1 HotSpot 类卸载三大充要条件与 `ClassLoaderDataGraph` 清理流水线

依据《Java 虚拟机规范》第 5.7 节，常规命名类卸载需要同时满足三条充要条件 [[2]](https://docs.oracle.com/javase/specs/jvms/se27/html/jvms-5.html)：（1）该类及所有子类在 Java 堆内零存活实例；（2）无任何可达 `java.lang.Class` 镜像引用；（3）定义该类的 `ClassLoader` 实例整体不可达。因为 `Class<?>` 与 `ClassLoader` 互持强引用，同一加载器名下 3,000 个类里哪怕只有 1 个被外部 `ThreadLocal` 或静态缓存握住，其余 2,999 个类便全部陪绑。

OpenJDK 27 在 `ClassLoaderData::is_alive()` 中浓缩了生死判据 [[8]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/classfile/classLoaderData.cpp)：

```cpp
// src/hotspot/share/classfile/classLoaderData.cpp (OpenJDK 27)
bool ClassLoaderData::is_alive() const {
  bool alive = (_keep_alive_ref_count > 0) // null class loader and incomplete non-strong hidden class.
      || (_holder.peek() != nullptr);      // and not cleaned by the GC weak handle processing.
  return alive;
}
```

弱句柄 `_holder` 对常规 CLD 指向 `ClassLoader`，对非强引用 Hidden Class 直接指向其 `Class<?>` 镜像（CLD 同时以 `_modified_oops` 替代堆卡表追踪跨代引用）。GC 标记清零不可达 `_holder` 后，`ClassLoaderDataGraph` 分三步安全卸载 [[9]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/classfile/classLoaderDataGraph.cpp)：（1）`do_unloading()` 摘链入 `ClassUnloadingContext` 并由 `clean_module_and_package_info()` 清理存活模块的悬空边；（2）经 Handshake/Safepoint 确保所有并发迭代线程退出临界区；（3）`purge()` 触发 `~ClassLoaderData()` 释放 `_dictionary`、`_deallocate_list`（承接 `RedefineClasses` 替换出的旧 `Method*`）并递减 `Symbol` 计数，随后销毁 `_metaspace` 将全部 `Metachunk` 归还 `ChunkManager` 合并并 `uncommit` 退页给操作系统 [[13]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/memory/metaspace/chunkManager.cpp)。

### 4.2 动态类生成泄漏的量化耗尽模型

假设微服务基线 Metaspace 为 112 MiB（96 MiB 非类 + 16 MiB 类空间），每个泄漏动态类占 14 KiB 非类 + 1 KiB 类空间（合计 15 KiB），不同速率下的耗尽时长如下：

| 动态类泄漏速率 | 每小时 Metaspace 净增量 | 512 MiB `MaxMetaspaceSize` 耗尽时长 | 1 GiB `MaxMetaspaceSize` 耗尽时长 | 1 GiB `CompressedClassSpace` 耗尽时长 |
|---|---|---|---|---|
| 0.5 类/秒（1,800 类/时） | 26.37 MiB/时 | 15.17 小时 | 34.59 小时 | 573.44 小时（23.9 天） |
| 2.0 类/秒（7,200 类/时） | 105.47 MiB/时 | 3.79 小时 | 8.65 小时 | 143.36 小时（6.0 天） |
| 10.0 类/秒（36,000 类/时） | 527.34 MiB/时 | 0.76 小时（45.6 分钟） | 1.73 小时 | 28.67 小时 |

哪怕速率低至 0.5 类/秒（1 小时压测仅增 26.37 MiB），1 GiB 上限也会在 34.59 小时后崩溃；调大 `MaxMetaspaceSize` 只是线性推迟故障。

![动态生成类需按复用频度与隔离要求选加载路径](assets/02-classfile-classloader-metaspace/fig-08.svg)

### 4.3 三大现代 JEP 重塑字节码容器：JEP 371、JEP 416 与 JEP 484

1. **JEP 371：Hidden Classes（JDK 15）**：`Lookup.defineHiddenClass` 取代非标准 `Unsafe.defineAnonymousClass` [[18]](https://openjdk.org/jeps/371)。默认非强引用模式分配 1 KiB 起步的独立 CLD，类失活即单独卸载而不牵连 `AppClassLoader`；传入 `ClassOption.NESTMATE` 可合法访问宿主类私有成员。
2. **JEP 416：MethodHandle 重写核心反射（JDK 18）**：彻底淘汰旧版反射调用超过 15 次就生成 `GeneratedMethodAccessorN` + `DelegatingClassLoader` 的动态类膨胀路径，JDK 27 源码随之删除 `ReflectionMetaspaceType` [[12]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/memory/metaspace/metaspaceArenaGrowthPolicy.cpp) [[20]](https://openjdk.org/jeps/416)。
3. **JEP 484：标准 Class-File API（JDK 24 转正）**：将解析、生成与变换 `.class` 纳入标准库 `java.lang.classfile`，始终与当前 JDK 主版本号（JDK 27 为 71）同步，彻底摆脱第三方 ASM 版本滞后；JDK 27 自身的 `ProxyGenerator` 已全面迁移至此 [[15]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/lang/classfile/ClassFile.java) [[21]](https://openjdk.org/jeps/484)：

```java
// 使用 JDK 24+ 标准 Class-File API (JEP 484) 生成并转换可独立卸载的 Hidden Class
import java.lang.classfile.*;
import java.lang.constant.*;
import java.lang.invoke.MethodHandles;

ClassFile cf = ClassFile.of();
byte[] bytes = cf.build(ClassDesc.of("demo.GeneratedRule"), cb -> {
    cb.withVersion(ClassFile.latestMajorVersion(), 0);
    cb.withMethodBody("eval", MethodTypeDesc.of(ConstantDescs.CD_int),
            ClassFile.ACC_PUBLIC | ClassFile.ACC_STATIC, code -> {
        code.bipush(42);
        code.ireturn();
    });
});
byte[] stripped = cf.transformClass(cf.parse(bytes), ClassTransform.dropping(
        e -> e instanceof MethodModel m && m.methodName().equalsString("debugDump")));
// 默认非强引用定义：eval 类失活后可脱离 AppClassLoader 独立卸载
MethodHandles.Lookup hiddenLookup = MethodHandles.lookup().defineHiddenClass(stripped, true);
```

---

## 第 5 章 · 典型故障与公开事故：并发加载死锁、`<clinit>` 挂死与 Metaspace 泄漏

以下拆解 3 起具备完整一手 Issue 与现场证据链的公开事故，并附 1 起按机制构造的量化示意算例。

### 5.1 【公开事故】Spring Boot 3.2/3.3 `JarUrlClassLoader` 遗漏并行注册引发生产类加载死锁（2024）

- **事故背景与现象**：2024 年 8 月，采用 Spring Boot 3.2 及 3.3.0–3.3.2 可执行 Fat JAR 的生产服务在多线程并发加载期间发生死锁 [[23]](https://github.com/spring-projects/spring-boot/issues/41665)。线程转储显示启动器核心 `LaunchedClassLoader` 竟然未启用并行类加载，多条并发加载不同类的线程全堵在同一把加载器实例锁上。
- **根因定位（`ParallelLoaders.register` 静默拒绝）**：Spring Boot 3.1 与 3.2 classic 模式下 `LaunchedURLClassLoader` 直接继承自已注册并行的 `URLClassLoader`。3.2 重构嵌套 JAR 加载实现时，在两者间新插了父类 `JarUrlClassLoader`，却遗漏在 `JarUrlClassLoader` 静态块里调用 `ClassLoader.registerAsParallelCapable()`。按 `ClassLoader.java` 第 274–288 行逻辑，直接父类未登记导致子类注册静默返回 `false`、`parallelLockMap` 保持 `null`，锁粒度退化回加载器 `this`，遇交叉委派立即死锁。
- **修复与启示**：Spring Boot 于 2024 年 8 月合入修复（Issue #41665 及 3.3.x 移植 #41873）并随 3.2.x / 3.3.3 发布。编写自定义加载器时需显式校验 `registerAsParallelCapable()` 返回值，并在单测中断言 `isRegisteredAsParallelCapable()` 为 `true`。

### 5.2 【公开事故】Apache Sedona / Spark 集群并发 `<clinit>` 类初始化死锁致 Executor 永久挂死（2025）

- **事故背景与现象**：2025 年 10 月，AWS EMR 7.8.0 上的 Spark 集群（Spark 3.5.4、Sedona 1.7.0、捆绑 `log4j-1.2-api-2.20.0`、Amazon Corretto 17 on ARM64/Graviton，500 个 4 核 Executor）在启动阶段偶发 Executor 永久挂死，无报错、零 CPU 占用 [[24]](https://github.com/apache/sedona/issues/2465)。
- **根因定位（`RUNNABLE` 下的类初始化监视器互锁）**：线程转储暴露两条标注为 `RUNNABLE` 的线程在 `<clinit>` 监视器上死环互锁：Thread #59（`Executor task launch worker`）在 `SedonaKryoRegistrator` 静态 Logger 唤起 `LogManager.<clinit>` 启动子类 `Level` 初始化后，卡在 `- waiting on the Class initialization monitor for org.apache.log4j.Priority`；Thread #51（`pool-10-thread-4`）同期经 `Class.forName` 占住父类 `Priority.<clinit>` 监视器，又因静态块反向引用子类 `Level` 而死等 `- waiting on the Class initialization monitor for org.apache.log4j.Level`。

```text
Thread #59: java.lang.Thread.State: RUNNABLE
  at org.apache.log4j.LogManager.<clinit>(LogManager.java:72)
  - waiting on the Class initialization monitor for org.apache.log4j.Priority
  at org.apache.sedona.core.serde.SedonaKryoRegistrator.<clinit>(SedonaKryoRegistrator.java:40)

Thread #51: java.lang.Thread.State: RUNNABLE
  at org.apache.log4j.Priority.<clinit>(Priority.java:67)
  - waiting on the Class initialization monitor for org.apache.log4j.Level
  at java.lang.Class.forName0(Native Method)
```

![缺失并行锁与循环静态初始化均可锁死启动线程](assets/02-classfile-classloader-metaspace/fig-09.svg)

- **修复与启示**：Sedona 于 2025 年 11 月通过 PR #2467 移除静态 Logger 触发点（上游 Log4j 在 `2.24.2+` 修复循环依赖）。哪怕加载器支持 `parallelLockMap`，父类静态块反向引用子类仍会在 `<clinit>` 监视器层死锁；排查启动挂死须重点检索 `Class initialization monitor`。

### 5.3 【公开事故】Jenkins Pipeline Master 移除 `groovy.use.classvalue` 后动态类无法卸载引发 Metaspace OOM（2018）

- **事故背景与现象**：2018 年 3 月，重度运行 Pipeline 的 Jenkins Master 从 2.60.3 升级至 2.89.3/2.89.4 LTS 并移除 `-Dgroovy.use.classvalue=true` [[25]](https://issues.jenkins.io/browse/JENKINS-50223)。升级前在 `-XX:MaxMetaspaceSize=1g -XX:MetaspaceSize=256M -Xms4g -Xmx8g` 下 Metaspace 长期稳定在 350–550 MiB；移除后非堆区在 250–750 MiB 区间震荡爬升，数周后撞顶 1 GiB 报 `java.lang.OutOfMemoryError: Metaspace`，主节点无响应而堆内存仍正常。
- **根因定位（NMT 快照与 `ClassLoaderData` 钉死）**：空载 Master 执行 `System.gc()` 后 Metaspace 仍滞留 700 MiB 以上，`jcmd <pid> VM.native_memory summary` 抓得铁证：

```text
Class (reserved=1686933KB, committed=707989KB)
 (classes #48326)
 (malloc=13717KB #208203)
 (mmap: reserved=1673216KB, committed=694272KB)
```

48,326 个类、707,989 KiB 提交原生内存纹丝不动，根因在于 Pipeline 经 `CpsGroovyShell$CleanGroovyClassLoader` 动态编译 Groovy 类，关闭 `groovy.use.classvalue` 后 Groovy 全局 `ClassInfo` 缓存拉住强引用链（叠加上失败构建跳过清理），令整批 CLD 的 `is_alive()` 恒为 `true` 而无法卸载。

- **修复与启示**：除回溯 `-Dgroovy.use.classvalue=true` 与失败构建清理路径外，Jenkins 维护者后续进一步在 `JENKINS-50223` 中定位到 `ClassHelperCache` 滞留共享库类引用，并于 2019 年 5 月随 Pipeline Groovy Plugin（`workflow-cps`）2.69 发布清理修复，使动态类在构建结束后得以释放。任何面向动态类的全局元数据缓存均应采用 `ClassValue<T>` 取代 `ConcurrentHashMap<Class<?>, ...>`。

### 5.4 【示意】规则引擎动态编译表达式类导致 Metaspace 8.50 小时耗尽算例

以下为按机制构造的示意场景，数字为算例。

假设一套在线风控规则引擎运行在 OpenJDK 27（`-Xms4g -Xmx4g -XX:MetaspaceSize=256m -XX:MaxMetaspaceSize=1024m`），稳态基线 Metaspace 为 128.00 MiB（112 MiB 非类 + 16 MiB 类空间）。服务将每条动态规则编译成字节码并由新建 `RuleClassLoader` 加载，但日志拦截器把规则 `Class<?>` 存入了工作线程池 `ThreadLocal` 且遗漏在 `finally` 中调用 `remove()`。

系统每分钟编译 120 条表达式（2.0 类/秒、7,200 类/时），每类消耗 14 KiB 非类 + 1 KiB 类空间（15 KiB）。按复算脚本推演：

1. **泄漏斜率**：$`7200 \times 15\text{ KiB} / 1024 = 105.47\text{ MiB/时}`$。常驻线程池 `ThreadLocalMap` 强引用旧规则 `Class<?>`，反向钉死全部 `RuleClassLoader` 与 CLD。
2. **6 小时预警与 8.50 小时触顶**：运行 6 小时 Metaspace 达 $`128.00 + 6 \times 105.47 = 760.81\text{ MiB}`$，频繁触发无效 Full GC；运行至 8.50 小时（累计滞留 61,166 类）撞顶 1024.00 MiB，抛出 `OutOfMemoryError: Metaspace`。
3. **治本改造**：增加按 AST 指纹索引的 2,000 条有界 LRU 缓存（稳态占 29.30 MiB），长尾一次性表达式改用 `ClassFile.of()` + `Lookup.defineHiddenClass`（单 GC 周期内 120 个瞬态隐藏类仅占 1.76 MiB），并清空 `ThreadLocal` 驻留。改造后全天稳态 Metaspace 锁定在 159.05 MiB，消除线性增长。

---

## 第 6 章 · Runbook：ClassLoader 死锁与 Metaspace 异常生产排障清单

以下 12 项检查覆盖线上类加载死锁、链接冲突、Metaspace 泄漏与 Compressed Class Space 耗尽的标准观测命令、量化阈值与处置动作。

- [ ] **检查项 1（观测 Metaspace 与压缩类空间水位）**：运行 `jstat -gcutil <pid> 2000 10` 或 `jcmd <pid> VM.metaspace basic`；`M` 超 85% 或 `CCS` 超 80% 且连跑 3 次 Full GC 回落不足 5%，即判定存在加载器泄漏。
- [ ] **检查项 2（按加载器拆分占用明细）**：运行 `jcmd <pid> VM.metaspace show-loaders scale=MB` 与 `VM.classloader_stats`；排查上百个同名动态 `ClassLoader` 各载 1–10 类且累计超 200 MiB 的异常栈。
- [ ] **检查项 3（审计加载器拓扑与类冲突）**：遇同名类 `ClassCastException` 或 `LinkageError: loader constraint violation` 时，运行 `jcmd <pid> VM.classloaders show-classes fold=false`，将共享接口与 DTO 上提父加载器白名单。
- [ ] **检查项 4（核查原生内存与 RSS 退还）**：启用 `-XX:NativeMemoryTracking=summary` 时运行 `jcmd <pid> VM.native_memory summary scale=MB` 对照 `VM.metaspace` 的 `Free chunks`；卸载后 RSS 不降时排查零散常驻类钉住 64 KiB 颗粒。
- [ ] **检查项 5（监控类加载与卸载净增速）**：灰度开启 `-Xlog:class+load=info,class+unload=info:file=/var/log/jvm-class.log:time,uptime,level,tags:filecount=5,filesize=50M`，稳态 10 分钟净增速持续高于 30 类/分钟（0.5 类/秒）即阻断放量。
- [ ] **检查项 6（排查启动期加载锁与 `<clinit>` 死锁）**：启动挂死且 CPU 近 0% 时，每 10 秒抓 3 份 `jcmd <pid> Thread.print`，重点检索 `waiting on the Class initialization monitor` 与 `getClassLoadingLock`。
- [ ] **检查项 7（校验继承链并行注册生效）**：在自定义 `ClassLoader` 单测与启动自检断言 `loader.isRegisteredAsParallelCapable()` 为 `true`，失败时沿 `getSuperclass()` 排查漏调 `registerAsParallelCapable()` 的父类。
- [ ] **检查项 8（校准 `MetaspaceSize` 与 `MaxMetaspaceSize`）**：容器环境显式配 `-XX:MaxMetaspaceSize` 防 cgroup OOMKill，`-XX:MetaspaceSize` 设为稳态 1.2–1.5 倍（常规微服务 `256m`），消除默认 21 MiB 启动期 `Metadata GC Threshold` 抖动。
- [ ] **检查项 9（核对 80% 规则静默裁剪类空间）**：通过 `-Xlog:metaspace=info` 查实际 `Compressed class space` 保留值；JDK 27 按 `MaxMetaspaceSize` 80% 向上对齐 16 MiB 裁剪，超 40 万类需同步抬高两参数（上限 4 GiB）。
- [ ] **检查项 10（区分两类 OOM 并追踪 GC Roots）**：配 `-XX:+HeapDumpOnOutOfMemoryError -XX:HeapDumpPath=/data/dumps/`；用 Eclipse MAT 查「Duplicate Classes」与「Class Loader Explorer」，经「Path to GC Roots（排除弱/软引用）」定位钉死链路。
- [ ] **检查项 11（清理全局类缓存与 TCCL 泄漏）**：将静态 `Map<Class<?>, ...>` 替换为 `java.lang.ClassValue<T>`；在线程池包装器 `try-finally` 中强制清理 `ThreadLocal` 并还原上下文加载器。
- [ ] **检查项 12（升级 JDK 24–27 字节码工具链）**：老框架因主版本 71 或旧 ASM 漏 `StackMapTable` 报错时升级依赖；自研代理与脚本编译器迁至 `java.lang.classfile.ClassFile` API 并用 `Lookup.defineHiddenClass` 定义一次性类。

---

## 延伸阅读

- **本书相邻篇目**：
  - [JVM-01｜对象、类与字节码容器｜oop-klass 二分模型、64 位对象头与 Compact Object Headers（Lilliput）](./01-oop-klass-compact-headers.md)（承接 `InstanceKlass` 与 8 B 紧凑对象头 22 位 `narrowKlass` 位域排布）
  - [JVM-03｜对象、类与字节码容器｜String 压缩编码、StringTable 驻留与 HashMap/ConcurrentHashMap 内核](./03-string-compact-arrays-collections.md)（展开 `SymbolTable`/`StringTable` 驻留与 `parallelLockMap` 底层 `ConcurrentHashMap`）
  - [JVM-04｜对象、类与字节码容器｜CDS 归档、AOT Cache 与 Project Leyden 启动预热加速](./04-aot-cache-cds-leyden.md)（剖析如何将类加载与链接前移至 AOT 归档跳过冷启动解析验证）
  - [JVM-21｜观测、剖析与生产排障｜NMT 原生内存追踪、容器 cgroup 适配、八类 OOM 与 hs_err 崩溃分析](./21-nmt-oom-hs-err-container-limits.md)（展开 Metaspace 在 NMT 原生内存分布与容器 cgroup 限额中的边界）
- **兄弟书横向对照**：
  - [SRE-Runtime](https://zyaochen.github.io/sre-runtime/)：多语言运行时原生内存膨胀与容器 OOMKill 治理框架
  - [Python 源码长卷](https://zyaochen.github.io/python-source-scroll/)：对比 CPython `.pyc`、`importlib` 加载器与堆内类型对象回收
  - [Go 源码长卷](https://zyaochen.github.io/go-source-scroll/)：对比 Go 静态链接二进制（无动态类加载与 Metaspace）的冷启动与扩展权衡

---

## 参考文献

[1] Oracle. The Java Virtual Machine Specification, Java SE 27 Edition — Chapter 4: The class File Format (2026) [https://docs.oracle.com/javase/specs/jvms/se27/html/jvms-4.html](https://docs.oracle.com/javase/specs/jvms/se27/html/jvms-4.html)

[2] Oracle. The Java Virtual Machine Specification, Java SE 27 Edition — Chapter 5: Loading, Linking, and Initializing (2026) [https://docs.oracle.com/javase/specs/jvms/se27/html/jvms-5.html](https://docs.oracle.com/javase/specs/jvms/se27/html/jvms-5.html)

[3] OpenJDK 27. HotSpot Source: src/hotspot/share/classfile/classFileParser.cpp (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/classfile/classFileParser.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/classfile/classFileParser.cpp)

[4] OpenJDK 27. HotSpot Source: src/hotspot/share/classfile/verifier.cpp (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/classfile/verifier.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/classfile/verifier.cpp)

[5] OpenJDK 27. Core Libs Source: src/java.base/share/classes/java/lang/ClassLoader.java (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/lang/ClassLoader.java](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/lang/ClassLoader.java)

[6] OpenJDK 27. HotSpot Source: src/hotspot/share/classfile/systemDictionary.cpp (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/classfile/systemDictionary.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/classfile/systemDictionary.cpp)

[7] OpenJDK 27. HotSpot Source: src/hotspot/share/classfile/loaderConstraints.cpp (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/classfile/loaderConstraints.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/classfile/loaderConstraints.cpp)

[8] OpenJDK 27. HotSpot Source: src/hotspot/share/classfile/classLoaderData.cpp (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/classfile/classLoaderData.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/classfile/classLoaderData.cpp)

[9] OpenJDK 27. HotSpot Source: src/hotspot/share/classfile/classLoaderDataGraph.cpp (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/classfile/classLoaderDataGraph.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/classfile/classLoaderDataGraph.cpp)

[10] OpenJDK 27. HotSpot Source: src/hotspot/share/memory/metaspace.cpp (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/memory/metaspace.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/memory/metaspace.cpp)

[11] OpenJDK 27. HotSpot Source: src/hotspot/share/memory/metaspace/chunklevel.hpp (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/memory/metaspace/chunklevel.hpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/memory/metaspace/chunklevel.hpp)

[12] OpenJDK 27. HotSpot Source: src/hotspot/share/memory/metaspace/metaspaceArenaGrowthPolicy.cpp (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/memory/metaspace/metaspaceArenaGrowthPolicy.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/memory/metaspace/metaspaceArenaGrowthPolicy.cpp)

[13] OpenJDK 27. HotSpot Source: src/hotspot/share/memory/metaspace/chunkManager.cpp (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/memory/metaspace/chunkManager.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/memory/metaspace/chunkManager.cpp)

[14] OpenJDK 27. HotSpot Source: src/hotspot/share/oops/compressedKlass.cpp (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/oops/compressedKlass.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/oops/compressedKlass.cpp)

[15] OpenJDK 27. Core Libs Source: src/java.base/share/classes/java/lang/classfile/ClassFile.java (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/lang/classfile/ClassFile.java](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/lang/classfile/ClassFile.java)

[16] OpenJDK. JEP 122: Remove the Permanent Generation (2014) [https://openjdk.org/jeps/122](https://openjdk.org/jeps/122)

[17] OpenJDK. JEP 261: Module System (2017) [https://openjdk.org/jeps/261](https://openjdk.org/jeps/261)

[18] OpenJDK. JEP 371: Hidden Classes (2020) [https://openjdk.org/jeps/371](https://openjdk.org/jeps/371)

[19] OpenJDK. JEP 387: Elastic Metaspace (2021) [https://openjdk.org/jeps/387](https://openjdk.org/jeps/387)

[20] OpenJDK. JEP 416: Reimplement Core Reflection with Method Handles (2022) [https://openjdk.org/jeps/416](https://openjdk.org/jeps/416)

[21] OpenJDK. JEP 484: Class-File API (2025) [https://openjdk.org/jeps/484](https://openjdk.org/jeps/484)

[22] OpenJDK. JEP 519: Compact Object Headers (2025) [https://openjdk.org/jeps/519](https://openjdk.org/jeps/519)

[23] Spring Boot. Issue #41665: Launcher's ClassLoader is no longer parallel capable (2024) [https://github.com/spring-projects/spring-boot/issues/41665](https://github.com/spring-projects/spring-boot/issues/41665)

[24] Apache Sedona. Issue #2465: Log4j Class Initialization Deadlock in SedonaKryoRegistrator Class (2025) [https://github.com/apache/sedona/issues/2465](https://github.com/apache/sedona/issues/2465)

[25] Jenkins Project. JENKINS-50223: Pipeline Jenkins master ran out of Java Metaspace (2018) [https://issues.jenkins.io/browse/JENKINS-50223](https://issues.jenkins.io/browse/JENKINS-50223)

[26] Eclipse BIRT. Discussion #2170: OutOfMemoryError: Compressed class space in Mozilla Rhino Codegen (2025) [https://github.com/eclipse-birt/birt/discussions/2170](https://github.com/eclipse-birt/birt/discussions/2170)

---

上一篇：[JVM-01｜对象、类与字节码容器｜oop-klass 二分模型、64 位对象头与 Compact Object Headers（Lilliput）](./01-oop-klass-compact-headers.md) · [目录](./README.md) · 下一篇：[JVM-03｜对象、类与字节码容器｜String 压缩编码、StringTable 驻留与 HashMap/ConcurrentHashMap 内核](./03-string-compact-arrays-collections.md)
