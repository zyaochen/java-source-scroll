# JVM-11｜内存模型、锁与虚拟线程｜AQS 队列同步器、Condition、StampedLock 与 ForkJoinPool 工作窃取

> **一句话**：Java 并发库把同步与调度拆为两条咬合的主线——`AbstractQueuedSynchronizer`（AQS）在 JDK 14 重写后以三类节点、3 位 `status` 状态域与 `byte postSpins` 指数退避支撑 `ReentrantLock`、`ConditionObject` 与 JDK 25+ 64 位 `ReentrantReadWriteLock`，`StampedLock` 以 64 位版本戳与 `loadFence()` 实现读侧零写乐观读，而 `ForkJoinPool` 借 `@Contended` 双向窃取队列、64 位 `ctl` 与 `ManagedBlocker` 补偿释放多核吞吐。
>
> 🎯 **这篇文档解决什么问题**：基于 OpenJDK 27（`jdk-27.0.1.1-ga`）源码回答五个问题：现代 AQS 节点模型、`cleanQueue()` 与 `LockSupport`/`Parker` 如何替代旧 `waitStatus`；公平/非公平抢锁吞吐差、`ConditionObject` 双队列与 64 位读写锁机制；`StampedLock` 版本戳乐观读、内存屏障与 JDK 8 中断 100% CPU 根因；`ForkJoinPool` 奇偶队列、LIFO/FIFO 窃取、`ctl` 位域与补偿上限；以及三起公开事故与四锁算例的治理防线。
>
> 使用方式：按结构、时序、成本、演进四维展开，源码与算例核对 OpenJDK 27（`jdk-27.0.1.1-ga`）并配复算脚本；公开资料核对于 2026 年 12 月。

## 导读 · 先给结论

- **结论 1（现代 AQS 淘汰旧 `waitStatus`，节点缩至 24 B 并内置 255 次自旋退避）**：OpenJDK 27 的 `AbstractQueuedSynchronizer` 经 `JDK-8229442` 重写，拆分 `ExclusiveNode`、`SharedNode` 与实现 `ManagedBlocker` 的 `ConditionNode`，以 `WAITING=1`、`COND=2`、`CANCELLED=0x80000000` 替代早年 5 态 `waitStatus`[[1]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/util/concurrent/locks/AbstractQueuedSynchronizer.java)[[12]](https://github.com/openjdk/jdk/commit/80fe274875)。8 B 紧凑头下节点占 24 B（旧头 32 B）；队首被截胡时，有符号 `byte postSpins` 按 1、3、7、15、31、63、127、255 封顶自旋（前 8 轮共 502 次）。
- **结论 2（公平与非公平吞吐差数倍至十余倍；JDK 25+ 读写锁升至 64 位 AQLS）**：按唤醒切换 8,000 ns、临界区 200 ns 建模，公平锁约 121,951 ops/s，非公平锁每轮闯入 8 次达 823,045 ops/s（6.75 倍）、16 次达 1,398,601 ops/s（11.47 倍），队首等待由 8.20 μs 升至 11.44 μs。JDK 25（`JDK-8352971`）将 `ReentrantReadWriteLock.Sync` 迁至 64 位 `AbstractQueuedLongSynchronizer`，读写上限由 65,535 扩至 2,147,483,647（32,768.50 倍）[[15]](https://github.com/openjdk/jdk/pull/24261)。
- **结论 3（`StampedLock` 靠 56 位版本戳与 `loadFence()` 零写乐观读，JDK 14+ 根除中断空转）**：低 7 位存读数（上限 126，127 作 `readerOverflow` 自旋锁）、第 7 位为 `WBIT=128`、高 56 位为版本号（初值 `ORIGIN=256`，1 亿写/秒需 22.83 年回绕）。8 核 99:1 算例下乐观读把 10 万请求的读 CAS 从 198,000 次压至 3,960 次，吞吐为 `ReentrantReadWriteLock` 的 12.77 倍。JDK 8u 短路漏清中断位导致每秒空转约 833 万次吃满单核，OpenJDK 27 已先清中断位后补回。
- **结论 4（`ForkJoinPool` 靠奇偶双端队列与 64 位 `ctl` 维持并行度，阻塞 I/O 与位域借位均可令池停摆）**：偶数槽 512 容量外部队列与奇数槽 64 容量内部队列分离提交与窃取，`@Contended("w")` 128 B 填充消伪共享。16 核 `commonPool` 默认并行度 15、补偿上限 271 线程；在 `parallelStream()` 跑阻塞 I/O 不触发补偿，会拖垮共享池。
- **结论 5（三起公开事故覆盖队列活锁、公共池饿死与控制字借位）**：`JDK-8386085` 暴露 AQS/AQLS/`StampedLock` `cleanQueue()` 队尾抹空 `next` 致多核短超时活锁；Jenkins `#939` 因 `parallel()` 混跑阻塞 JGit 与限流休眠致 14/14 线程挂死而健康探针 < 10 ms；`JDK-8351933` 修复潜伏十年的 `ctl` 递减 `TC` 借位踩坏 `RC` 缺陷。

全文按结构、时序、成本、演进四维展开，覆盖现代 AQS、`ReentrantLock`/`Condition`/64 位读写锁、`StampedLock`、`ForkJoinPool`、三起公开事故加示意算例及 12 条 Runbook。

![同步原语从单一队列演进为版本戳乐观读与工作窃取](assets/11-aqs-reentrantlock-forkjoinpool/fig-01.svg)

| 章节 | 回答的线上问题 | 核心机制 | 首选工具 |
|---|---|---|---|
| 第 1 章 | 现代 AQS 队列有何演进，阻塞如何落到 OS | `Node` 三子类、`status`、`acquire()`、`cleanQueue()`、`Parker` | `jcmd Thread.print` / JFR |
| 第 2 章 | 公平/非公平吞吐为何差十倍，`Condition` 与读写锁如何协同 | `initialTryLock`、公平前驱、`ConditionObject`、64 位 AQLS | JMH / `async-profiler -e lock` |
| 第 3 章 | `StampedLock` 如何免写缓存行，早期中断 100% CPU 根因 | 64 位版本戳、`loadFence()`/`storeStoreFence()`、中断清零 | `async-profiler -e cpu` / `perf` |
| 第 4 章 | `ForkJoinPool` 如何兼顾局部性与均衡，`ctl` 与补偿如何防饿死 | `WorkQueue` LIFO/FIFO、xorshift、`@Contended`、`ctl`、`ManagedBlocker` | `jcmd Thread.dump_to_file` |
| 第 5 章 | 队列活锁、`commonPool` 阻塞与 `ctl` 借位怎样酿成事故 | `JDK-8386085`、Jenkins `#939`、`JDK-8351933`、99:1 算例 | `jstack` / JFR / `calc/11.py` |
| 第 6 章 | 线上如何对显式锁争用与 `ForkJoinPool` 停滞做 12 项治理 | 阻塞聚合、池隔离、补偿水位、锁升级与虚拟线程压测 | `jcmd` / JFR / JMX |

---

## 第 1 章 · 结构与底座：现代 AQS 节点模型、`acquire()` 闭环与 `LockSupport` / `Parker`

JVM 内建的 `synchronized` 将对象监视器嵌入 HotSpot C++ 运行时，只提供单一阻塞入口与单一 `_WaitSet`，不支持可中断等待、超时获取、读写分离或信号量计数。JDK 5 通过 JSR-166 引入 `AbstractQueuedSynchronizer`（AQS）[[23]](https://gee.cs.oswego.edu/dl/papers/aqs.pdf)，拆出「子类原子 `state`」与「父类 CLH 等待队列」两层。多数资料仍停留在 JDK 8 的 `waitStatus` 模型，而 JDK 14 在 `JDK-8229442`（commit `80fe274875`，+1,842/-2,769 行）彻底重写了 AQS 与 `StampedLock`，延续至今。

### 1.1 现代 `Node` 三子类与三位 `status` 状态域

在 OpenJDK 27 `src/java.base/share/classes/java/util/concurrent/locks/AbstractQueuedSynchronizer.java` 中，节点类型与状态位清晰解耦：

```java
// AbstractQueuedSynchronizer.java:462-523 (OpenJDK 27)
static final int WAITING = 1, CANCELLED = 0x80000000, COND = 2;
abstract static class Node {
    volatile Node prev, next;  // prev 经 casTail 链接，出队先置 null
    Thread waiter;             // 入队普通写，夹在原子操作间可见
    volatile int status;       // 拥有者写，他线程 getAndBitwiseAndInt 清位
}
static final class ExclusiveNode extends Node { }
static final class SharedNode extends Node { }
static final class ConditionNode extends Node implements ForkJoinPool.ManagedBlocker {
    ConditionNode nextWaiter;
    public final boolean isReleasable() { return status <= 1 || Thread.currentThread().isInterrupted(); }
    public final boolean block() { while (!isReleasable()) LockSupport.park(); return true; }
}
```

这次重构带来四项内存与并发收益：

- **模式判定转为类型检查，单节点省 8 B**：旧版每个 `Node` 均携带 `nextWaiter` 字段以区分 `Node.SHARED` 与 `Node.EXCLUSIVE`；新版把 `nextWaiter` 下沉到 `ConditionNode`，共享判断改为 `s instanceof SharedNode`。在 OpenJDK 27 默认 8 B 紧凑对象头与 4 B 压缩引用下，`ExclusiveNode`/`SharedNode` 仅占 8 + 16 = 24 B（旧 12 B 对象头对齐后 32 B，节省 25%）；`ConditionNode` 加 4 B `nextWaiter` 对齐后为 32 B（复算见 `calc/11.py`）。
- **状态归属反转，减少跨节点写争用**：旧版挂起前需 CAS 改写前驱节点的 `waitStatus` 为 `SIGNAL`，令入队与释锁争抢同一前驱缓存行。新版让线程只在自身节点写 `node.status = WAITING`，释锁侧 `signalNext(head)` 调用 `s.getAndUnsetStatus(WAITING)`（底层 `Unsafe.getAndBitwiseAndInt`）原子清除后继 `WAITING` 位再执行 `unpark`。
- **沿用 `Unsafe` 避开引导期死锁**：源码第 427–429 行注明，AQS 坚持使用 `jdk.internal.misc.Unsafe` 而非 `VarHandle`，以防 VM 启动期 `VarHandle` 初始化反向依赖并发锁引发循环初始化。
- **出队即清空指针便于 GC**：未入队节点字段保持 `null`；出队立刻按 `node.prev = null; head = node; pred.next = null; node.waiter = null;` 断开引用链，避免晋升老年代的旧头节点拖拽年轻代等待链。

### 1.2 `acquire()` 主循环：单方法合流、`postSpins` 指数退避与 OOME 兜底

OpenJDK 27 将独占/共享、可中断/不可中断、定时/非定时全部阻塞路径合并进单一内部方法 `acquire(Node node, int arg, boolean shared, boolean interruptible, boolean timed, long time)`（第 705–805 行），依赖 C2 调用点特化消除布尔参数分支。

![现代 AQS 以三位状态域与指数退避协调入队与唤醒](assets/11-aqs-reentrantlock-forkjoinpool/fig-02.svg)

每次迭代只推进一步状态维护或抢锁尝试，将竞态窗口压至最小：

1. **队首判定与出队串行化（第 728–737 行）**：若 `pred = node.prev != null` 且尚未确认 `first = (head == pred)`，则遇 `pred.status < 0`（前驱已取消）时调用 `cleanQueue()`；遇 `pred.prev == null`（前驱刚断 `prev` 尚未更新 `head`）时调用 `Thread.onSpinWait()`（JEP 285，x86 发射 `PAUSE`、ARM64 发射 `ISB`/`YIELD`）等待 `head` 稳定[[26]](https://openjdk.org/jeps/285)。
2. **入队前交错重试与共享连锁唤醒（第 738–761 行）**：`first || pred == null` 时允许尝试 `tryAcquire`/`tryAcquireShared`，使短争用线程常在节点真正 `casTail` 挂入前就获锁离开；若共享模式队首获锁，随即调用 `signalNextIfShared(node)` 触发连续读线程依次唤醒。
3. **懒初始化哨兵头与 OOME 指数退避（第 764–772、810–818 行）**：首次争用时由 `tryInitializeHead()` CAS 安装空 `ExclusiveNode` 作为虚拟 `head`。若在分配节点时触发 `OutOfMemoryError`，`acquireOnOOME()` 放弃堆分配，以 `U.park(false, nanos)` 从 1 ns 起连续翻倍休眠 30 轮，封顶于 $`2^{30}`$ ns（1,073,741,824 ns，约 1.0737 秒），静待 GC 回收并持续重试（复算见 `calc/11.py`）。
4. **先置 `WAITING` 再重检杜绝丢失唤醒（第 783–799 行）**：挂起前先执行 volatile 写 `node.status = WAITING`，回到循环顶部重跑一次 `tryAcquire`。若释锁恰好同时发生，双方至少有一方可见对方写入，构成 Dekker 式防线，消除 lost-wakeup。
5. **有符号 `byte postSpins` 天然封顶 255 次自旋（第 780–786 行）**：队首醒来若被闯入线程截胡，每次出 `park` 都更新 `spins = postSpins = (byte)((postSpins << 1) | 1)`。按 Java 8 位补码算术，前 7 次被截胡依次取 1、3、7、15、31、63、127；第 8 次左移或 1 得 `0xff` 强转为有符号 `-1`；进入 `--spins` 直至 `spins == 0` 恰好执行 255 次 `Thread.onSpinWait()`，此后 `(((-1) << 1) | 1)` 恒为 `-1`，免去额外边界分支即封顶 255 次（前 8 轮累计 502 次自旋，见 `calc/11.py`）。

### 1.3 `cleanQueue()` 从队尾反向清扫与无锁摘除

线程因中断、超时或 `tryAcquire` 抛异常退出时，`cancelAcquire()` 置 `node.waiter = null` 与 `node.status = CANCELLED`，并在 `node.prev != null` 时调用 `cleanQueue()`（第 825–854 行）。由于入队顺序是先 `casTail` 再补写 `t.next = node`，`prev` 链强一致而 `next` 链可短暂滞后，故 `cleanQueue()` 始终从 `tail` 逆向扫描三元组 `(p, q, s)`：

- 若 `q.status < 0`，对队尾（`s == null`）执行 `casTail(q, p)`，对中段节点执行 `s.casPrev(q, p)`；确认 `q.prev == p` 后，在 `s != null` 时协助执行 `p.casNext(q, s)`；若 `p.prev == null`（`p` 为虚拟头），立刻补发 `signalNext(p)` 唤醒新晋队首。
- 若 `p.next != q` 且 `n != null && q.prev == p`，则协助执行 `p.casNext(n, q)` 补齐正向链路。这一 `if (s != null)` 守卫正是在 2026 年 `JDK-8386085` 中补齐的关键活锁修复。

### 1.4 阻塞底座：`LockSupport`、`Unsafe_Park` 与 `Parker`（含虚拟线程分流）

AQS、`StampedLock` 与 `ForkJoinPool` 均通过 `java.util.concurrent.locks.LockSupport` 挂起与唤醒线程[[6]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/util/concurrent/locks/LockSupport.java)。其「单许可（binary permit）」模型允许 `unpark(t)` 先于 `park()` 发生并预存上限为 1 的许可，避免先唤醒后休眠的死锁。OpenJDK 27 中 `LockSupport` 直接在 Java 层按线程类型分流：

```java
// LockSupport.java:178-228 (OpenJDK 27)
public static void unpark(Thread thread) {
    if (thread != null) {
        if (thread.isVirtual()) JLA.unparkVirtualThread(thread);
        else U.unpark(thread);
    }
}
public static void park(Object blocker) {
    Thread t = Thread.currentThread();
    setBlocker(t, blocker);
    try {
        if (t.isVirtual()) JLA.parkVirtualThread();
        else U.park(false, 0L);
    } finally { setBlocker(t, null); }
}
```

平台线程落入 `src/hotspot/share/prims/unsafe.cpp` 的 `Unsafe_Park`（第 775–794 行）与 `Unsafe_Unpark`（第 796–814 行）[[9]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/prims/unsafe.cpp)：

- **`Unsafe_Park` 与 JFR 观测**：用 `JavaThreadParkedState` 将线程切换为 `WAITING`/`TIMED_WAITING`（确保 Safepoint 不被阻塞线程拖住），随即调用 `thread->parker()->park(isAbsolute != 0, time)`；醒来后若命中 JFR 阈值，附带 `thread->current_park_blocker()` 地址提交 `jdk.ThreadPark` 事件。
- **`Unsafe_Unpark` 生命周期护栏**：构造 `FastThreadsListHandle` 锁定目标 `JavaThread*` 存活，避免线程退出并发回收造成悬空访问，再调用 `thr->parker()->unpark()`。
- **`Parker` 与 `ParkEvent` 分离**：`src/hotspot/share/runtime/park.hpp` 声明了两套等待原语——256 B 对齐的永生 `ParkEvent` 服务 `ObjectMonitor`（`synchronized`），而每线程内嵌的 `Parker`（Linux/POSIX 上由 `pthread_mutex_t`、`pthread_cond_t` 与许可计数器 `_counter` 构成）专供 JSR-166 `LockSupport`[[10]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/park.hpp)。当 `_counter > 0` 或线程已设中断标志时，`Parker::park` 直接在用户态返回而不陷入 `pthread_cond_wait`——这是后文早期 `StampedLock` 中断空转的底层诱因。
- **虚拟线程无 Pinning**：因为 `LockSupport` 拦截了 `isVirtual()`，所有 AQS 锁与 `StampedLock` 在虚拟线程挂起时自动卸载载体 OS 线程（JEP 444）[[27]](https://openjdk.org/jeps/444)。

---

## 第 2 章 · 时序与策略：`ReentrantLock` 公平/非公平、`ConditionObject` 与 64 位读写锁

建立在现代 AQS 之上的三大显式锁——`ReentrantLock`、`ConditionObject` 与 `ReentrantReadWriteLock`——各自用精简策略层控制抢锁顺序、条件唤醒与共享计数，微小的策略差异在多核争用下会把吞吐与尾延迟拉开一个数量级。

### 2.1 `ReentrantLock`：`@ReservedStackAccess`、`initialTryLock()` 与公平/非公平吞吐差

OpenJDK 27 `src/java.base/share/classes/java/util/concurrent/locks/ReentrantLock.java` 在加锁与解锁入口标注 `@ReservedStackAccess`（JEP 270）[[3]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/util/concurrent/locks/ReentrantLock.java)[[25]](https://openjdk.org/jeps/270)：当调用栈逼近 `-Xss` 底部发生 `StackOverflowError` 时，HotSpot 临时开放栈尾预留保护页，确保 `setExclusiveOwnerThread` 与 `setState` 完整收尾，防止锁腐化为「无人持有却 `state != 0`」的永久死锁态。

JDK 14 重构后，`ReentrantLock` 新增 `initialTryLock()` 在进入 AQS `acquire()` 之前先完成重入检查与首次快路径尝试：

```java
// ReentrantLock.java:221-288 (OpenJDK 27)
static final class NonfairSync extends Sync {
    final boolean initialTryLock() {
        Thread current = Thread.currentThread();
        if (compareAndSetState(0, 1)) { setExclusiveOwnerThread(current); return true; }
        if (getExclusiveOwnerThread() == current) {
            int c = getState() + 1;
            if (c < 0) throw new Error("Maximum lock count exceeded");
            setState(c); return true;
        }
        return false;
    }
    protected final boolean tryAcquire(int acquires) {
        if (getState() == 0 && compareAndSetState(0, acquires)) {
            setExclusiveOwnerThread(Thread.currentThread()); return true;
        }
        return false;
    }
}
static final class FairSync extends Sync {
    final boolean initialTryLock() {
        Thread current = Thread.currentThread();
        int c = getState();
        if (c == 0) {
            if (!hasQueuedThreads() && compareAndSetState(0, 1)) {
                setExclusiveOwnerThread(current); return true;
            }
        } else if (getExclusiveOwnerThread() == current) {
            if (++c < 0) throw new Error("Maximum lock count exceeded");
            setState(c); return true;
        }
        return false;
    }
    protected final boolean tryAcquire(int acquires) {
        if (getState() == 0 && !hasQueuedPredecessors() && compareAndSetState(0, acquires)) {
            setExclusiveOwnerThread(Thread.currentThread()); return true;
        }
        return false;
    }
}
```

有一项易踩的语义边界值得留意：即便是 `new ReentrantLock(true)` 公平锁，无参 `tryLock()` 调用的仍是 `Sync.tryLock()`（允许闯入，见源码第 126–141、382–389 行）。若需在非阻塞尝试中严守公平顺序，可调用 `tryLock(0, TimeUnit.SECONDS)`（走 `FairSync.initialTryLock()` 并响应中断）。

公平锁与非公平锁的吞吐差距源于「核上热线程继续执行」与「唤醒冷线程切换上下文」之间的成本错配。设短临界区耗时 200 ns，未竞争 CAS 耗时 15 ns，一次队列交接（`unpark` + 内核 `futex` 唤醒 + 线程调度 + L1/L2 缓存冷启动）耗时 8,000 ns。由 `calc/11.py` 算得两种模式的吞吐—延迟对照如下：

| 策略与连续闯入次数 $`k`$ | 单轮总耗时（ns） | 均摊每次耗时（ns） | 吞吐（ops/s） | 相对公平锁吞吐倍率 | 队首观测等待（μs） |
|---|---:|---:|---:|---:|---:|
| `FairSync`（禁止闯入，每轮 1 次交接） | 8,200 | 8,200.0 | 121,951 | 1.00x | 8.20 |
| `NonfairSync`（窗口内闯入 $`k=4`$ 次） | 8,860 | 2,215.0 | 451,467 | 3.70x | 8.86 |
| `NonfairSync`（窗口内闯入 $`k=8`$ 次） | 9,720 | 1,215.0 | 823,045 | 6.75x | 9.72 |
| `NonfairSync`（窗口内闯入 $`k=16`$ 次） | 11,440 | 715.0 | 1,398,601 | 11.47x | 11.44 |
| `NonfairSync`（窗口内闯入 $`k=32`$ 次） | 14,880 | 465.0 | 2,150,538 | 17.63x | 14.88 |

在 8 μs 唤醒窗口期内，允许核上缓存温热的线程顺手完成 8–16 次短临界区，仅让队首多等 1.52–3.24 μs，却把系统吞吐提升至公平锁的 6.75–11.47 倍。只有在临界区长达毫秒级（交接占比可忽略）或业务 SLA 严格要求消除个体饥饿时，才需切换至公平锁。

### 2.2 `ConditionObject`：双队列转移、`JDK-8325754` 跨代断链与 `ManagedBlocker` 协同

一把 `ReentrantLock` 可创建多个独立 `ConditionObject`（如 `ArrayBlockingQueue` 的 `notEmpty` 与 `notFull`），避免 `synchronized` 单 `_WaitSet` 引发的惊群唤醒。OpenJDK 27 `AbstractQueuedSynchronizer.ConditionObject`（第 1524–1899 行）在持独占锁保护下维护单向条件链 `firstWaiter`/`lastWaiter`，唤醒时将节点整体迁入 AQS 主同步队列。

![条件等待先释锁入条件链再由唤醒迁回主同步队列](assets/11-aqs-reentrantlock-forkjoinpool/fig-03.svg)

整条 `await()` → `signal()` → `reacquire()` 时序包含五处关键设计：

1. **先入条件链、再全量释锁（`enableWait`，第 1605–1621 行）**：调用者持有独占锁，可直接将 `ConditionNode` 追加至 `lastWaiter` 并写 `COND | WAITING`（值 3），保存重入计数 `savedState = getState()`，随后 `release(savedState)` 全量释锁并唤醒主同步队列后继。
2. **无超时等待直通 `ForkJoinPool.managedBlock`（第 1701–1711、1748–1758 行）**：因为 `ConditionNode` 实现了 `ForkJoinPool.ManagedBlocker`，无超时 `await()` 与 `awaitUninterruptibly()` 直接经 `ForkJoinPool.managedBlock(node)` 挂起。若调用线程属于 `ForkJoinPool`，池会先经 `tryCompensate()` 补位再休眠；若触发补偿上限 `RejectedExecutionException`，则设 `rejected = true` 降级为直接 `LockSupport.park()`。源码第 511–513 行注明，定时版本 `awaitNanos`/`awaitUntil`/`await(time, unit)` 仍只走 `LockSupport.parkNanos`/`parkUntil`，不触发补偿。
3. **`doSignal()` 清空 `nextWaiter` 消除跨代滞留（`JDK-8325754`，第 1547–1564 行）**：`signal()` 摘下 `firstWaiter`，原子清 `COND` 后调 `enqueue(first)` 追加至主同步队列尾部，此时暂不立刻 `unpark`（等生产者退出临界区 `unlock()` 再唤醒，避免无谓抢锁）。2024 年 2 月 `JDK-8325754`（PR `#17950`）修复了 `doSignal()` 未清空 `first.nextWaiter` 的隐患——旧版会导致已晋升老年代的死亡 `ConditionNode` 通过卡表跨代引用牵住整条年轻代死亡节点链，令 G1 Minor GC 无法回收、Survivor 与堆持续膨胀；补上 `first.nextWaiter = null; // GC assistance` 后解决[[13]](https://github.com/openjdk/jdk/pull/17950)。
4. **`canReacquire()` 查双向指针避开迁移窗口（第 1629–1634 行）**：通过 `node.prev != null && (p.next == node || isEnqueued(node))` 确认节点确实已挂入主同步队列；若在清 `COND` 与 `enqueue()` 间隙被提前唤醒，则先 `Thread.onSpinWait()` 等待挂链完成。
5. **`reacquire()` 异常退避守住锁契约（第 666–692 行）**：离开等待后无论是否遭遇 OOME 或运行时异常，都以 `U.park(false, nanos)` 退避循环拿回 `savedState` 层锁后再重抛原始异常，保证调用方 `finally { lock.unlock(); }` 不触发 `IllegalMonitorStateException`。

### 2.3 `ReentrantReadWriteLock`：JDK 25 迁至 64 位 AQLS 与读持锁追踪缓存

`ReentrantReadWriteLock` 允许多个读线程并发持有、仅与写线程互斥，支持读写重入与「写锁降级为读锁」（反之读升级写将永久自锁）[[4]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/util/concurrent/locks/ReentrantReadWriteLock.java)。

JDK 8–24 中，`ReentrantReadWriteLock.Sync` 继承 32 位 AQS，把 `int state` 拆为高 16 位读数与低 16 位写数，上限均为 65,535。随着虚拟线程普及，十万级并发读线程很快撞穿 65,535 抛出 `Error("Maximum lock count exceeded")`。OpenJDK 25 在 `JDK-8352971`（PR `#24261`）中将 `Sync` 迁至 64 位 `AbstractQueuedLongSynchronizer`[[2]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/util/concurrent/locks/AbstractQueuedLongSynchronizer.java)：

```java
// ReentrantReadWriteLock.java:258-277 (OpenJDK 27)
abstract static class Sync extends AbstractQueuedLongSynchronizer {
    static final int  SHARED_SHIFT   = 32;
    static final long SHARED_UNIT    = (1L << SHARED_SHIFT);     // 0x100000000L
    static final long MAX_COUNT      = Integer.MAX_VALUE;        // 2,147,483,647
    static final long EXCLUSIVE_MASK = (1L << SHARED_SHIFT) - 1; // 0xffffffffL
    static int sharedCount(long c)    { return (int)(c >>> SHARED_SHIFT); }
    static int exclusiveCount(long c) { return (int)(c & EXCLUSIVE_MASK); }
}
```

读写上限同步扩增 32,768.50 倍至 2,147,483,647（100,000 虚拟线程并发读仅占 0.00466%，复算见 `calc/11.py`）。为低成本追踪每线程读重入次数，`Sync` 采用三级快路径：首个读线程用 `firstReader`/`firstReaderHoldCount` 直记；最近获取线程缓存于 `cachedHoldCounter`（只保存 `long tid` 不持 `Thread` 引用防泄漏）；多线程并发时回落至 `ThreadLocalHoldCounter` 并在计数归零时 `remove()`。为缓解写饥饿，`NonfairSync.readerShouldBlock()` 返回 `apparentlyFirstQueuedIsExclusive()`，只要主队列队首看起来是等待中的独占写者，新来的非重入读者便主动排队让路（第 689–704 行）。

![公平锁以吞吐折损换取有序而乐观读以零写突破读瓶颈](assets/11-aqs-reentrantlock-forkjoinpool/fig-04.svg)

但 `ReentrantReadWriteLock` 有一道跨核物理天花板：每次 `readLock().lock()` 与 `unlock()` 都要对同一个 `volatile long state` 执行 CAS 写操作。8 核乃至 64 核并发执行 40 ns 极短内存读时，`state` 所在 64 B 缓存行在各核 L1 间经历剧烈 MESI Read-For-Ownership（RFO）乒乓失效，读线程互相拖慢。这正是 `StampedLock` 乐观读着力解决的瓶颈。

---

## 第 3 章 · 零写乐观读与中断演进：`StampedLock` 版本戳、屏障与 100% CPU 历史根因

JDK 8 引入的 `java.util.concurrent.locks.StampedLock` 吸收了 Linux 内核 seqlock 与 Phase-Fair 读写锁设计[[5]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/util/concurrent/locks/StampedLock.java)[[28]](https://docs.oracle.com/en/java/javase/25/docs/api/java.base/java/util/concurrent/locks/StampedLock.html)。它舍弃可重入与 `Condition` 支持，换取读侧零写乐观读以及基于 64 位 `long stamp` 的三态原子转换（`tryConvertToWriteLock` / `tryConvertToReadLock` / `tryConvertToOptimisticRead`）。

### 3.1 64 位 `state` 位域布局、`readerOverflow` 溢出自旋与 22.83 年回绕周期

OpenJDK 27 `src/java.base/share/classes/java/util/concurrent/locks/StampedLock.java`（第 314–340 行）把读计数、写标志与 56 位版本号压入单个 `volatile long state`：

```java
// StampedLock.java:314-340 (OpenJDK 27)
private static final int  LG_READERS = 7;
private static final long RUNIT = 1L, WBIT = 1L << LG_READERS; // WBIT = 128 (0x80)
private static final long RBITS = WBIT - 1L, RFULL = RBITS - 1L; // 127 / 126
private static final long ABITS = RBITS | WBIT, SBITS = ~RBITS;  // 255 / -128
private static final long RSAFE = ~(3L << (LG_READERS - 1)), ORIGIN = WBIT << 1; // -193 / 256
```

结合 `calc/11.py` 逐比特核对四项机制：

- **版本戳步进与回绕**：初始化 `state = ORIGIN = 0x100`（保留 `0L` 专作失败哨兵）。首次写锁置位 `WBIT` 得 `0x180`；释放写锁时 `unlockWriteState(s)` 计算 `((s += WBIT) == 0L) ? ORIGIN : s` 得 `0x200`，一次加解锁自然将第 7 位进位至第 8 位，使高 56 位版本号加 1 并清零 `WBIT`。即便每秒发生 1 亿次写锁，$`2^{56} = 72,057,594,037,927,936`$ 个版本也需 22.83 年才回绕一次且自动跳过 `0L`。
- **悲观读快路径与 `readerOverflow`**：`readLock()` 先用 `U.getLongOpaque(this, STATE) & RSAFE`（无写且读者 ≤ 63）乐观一次 CAS；达 64..125 走 `tryAcquireRead()` 继续累加；满 `RFULL = 126` 后由 `tryIncReaderOverflow(s)` CAS 置位 `RBITS = 127` 作为短自旋锁保护 `int readerOverflow` 递增，再恢复 `RFULL`（第 1118–1150 行），使读者总数不受 7 位宽度限制。
- **三态编码自解释**：检查 `m = stamp & ABITS`，`m == 128` 为写锁、`1 <= m <= 126` 为悲观读锁、`m == 0 && stamp != 0` 为乐观读戳（`tryOptimisticRead()` 通过 `s & SBITS` 屏蔽低 7 位读数，例如 `0x201` 产出乐观戳 `0x200`）。

![版本戳以低七位计数加高五十六位序列支撑无写乐观读](assets/11-aqs-reentrantlock-forkjoinpool/fig-05.svg)

### 3.2 乐观读的内存序密码：`tryOptimisticRead()`、`validate()` 与两道显式屏障

乐观读完全不对 `state` 发起写或 CAS，各核以共享态命中本地 L1 缓存，零 MESI RFO 争用。防撕裂读与重排依赖 `StampedLock.java` 中的两道屏障（第 431、622–642 行）：

```java
// StampedLock.java:622-642 (OpenJDK 27)
public long tryOptimisticRead() {
    long s;
    return (((s = state) & WBIT) == 0L) ? (s & SBITS) : 0L; // volatile 读阻止后续普通读上移
}
public boolean validate(long stamp) {
    U.loadFence();                                           // LoadLoad + LoadStore 屏障
    return (stamp & SBITS) == (state & SBITS);
}
```

- **`validate()` 前置 `U.loadFence()`**：读者先 volatile 读 `state`，再普通读共享字段（如 `x`、`y`）至局部变量，最后读 `state` 校验。JMM 允许「普通读 + 后续 volatile 读」重排——ARM64 等弱序处理器或 C2 均可能把 `validate()` 的读 `state` 提前到读 `x`/`y` 之前，令读者通过校验却拿到写到一半的撕裂值。`U.loadFence()`（ARM64 发射 `dmb ishld`、x86 为编译器屏障）强约束所有共享字段读取完成后再检验 `state`。
- **写锁获取后置 `U.storeStoreFence()`（第 431、478、721、1220 行）**：保证置位 `WBIT` 的写操作先于临界区内对共享字段的修改对其他核可见，使任意看到新数据的乐观读者在 `validate()` 时必然观测到版本变化。
- **校验前只读局部拷贝**：在 `validate(stamp)` 返回 `true` 之前读到的快照可能处于中途不一致状态，临界区内仅适合复制基本类型或不可变引用至栈变量，不执行外部副作用、可变指针解引用或未保护除零；校验失败时降级为 `readLock()` 重读。

### 3.3 现代 `WriterNode`/`ReaderNode` 队列与 JDK 8 不可中断读锁 CPU 100% 经典坑

与 AQS 一致，OpenJDK 14（`JDK-8229442`）将 `StampedLock` 早期 `WNode` 重写为 `Node` / `WriterNode` / `ReaderNode` 队列：队尾为 `ReaderNode` 时，后续等待读者经 `leader.casCowaiters(c, node)` 挂入队长的单向共等链（第 1329–1366 行），队长获锁后调用 `signalCowaiters(node)` 整批唤醒。2024 年 11 月 `JDK-8345052`（PR `#22396`）进一步补齐 `spinLockOnOOME()` 与异常取消清理，使 `StampedLock` 在 OOME 下与 AQS 同等稳健[[14]](https://github.com/openjdk/jdk/pull/22396)。

对比 OpenJDK 8u 与 OpenJDK 27 的 `StampedLock.java` 源码，即可看清 JDK 8 时代著名的「`StampedLock` 中断触发 100% CPU」坑的精确根因[[11]](https://github.com/openjdk/jdk8u/blob/master/jdk/src/share/classes/java/util/concurrent/locks/StampedLock.java)：

```java
// OpenJDK 8u StampedLock.java:1119-1123, 1286-1290
U.park(false, time);                       // 中断位为 true 时 Parker::park 立刻返回
if (interruptible && Thread.interrupted()) // 不可中断 readLock/writeLock 下 && 短路跳过清中断位
    return cancelWaiter(node, node, true);

// OpenJDK 27 StampedLock.java:1260-1272, 1416-1428
LockSupport.park(this);
node.clearStatus();
if ((interrupted |= Thread.interrupted()) && interruptible) // 无条件先清中断位，获锁后再补回
    break;
```

核查 `openjdk/jdk8u` 历史可见，自 2013 年 `JDK-8023234` 之后该文件从未回溯中断修复。JDK 8 上只要对阻塞在 `readLock()`/`writeLock()` 的线程调用 `interrupt()`（如线程池 `shutdownNow()`），由于短路求值未清中断位，`U.park` 每轮见到中断标志立即返回用户态。按单次返回 120 ns 复算（见 `calc/11.py`），单线程每秒空转 8,333,333 次吃满 1 核；若写锁持有 6 秒且 4 线程被中断，累计空转 199,999,992 次占满 4 核。存量 JDK 8 系统需统一使用 `readLockInterruptibly()`/`writeLockInterruptibly()`，或升级至 JDK 14+/27 消除该缺陷。

---

## 第 4 章 · 工作窃取内核：`ForkJoinPool` 双向 `WorkQueue`、64 位 `ctl` 与 `ManagedBlocker` 补偿

AQS 与 `StampedLock` 解决共享状态的争用协调，而 `ForkJoinPool` 解决海量细粒度分治任务的多核负载均衡——让空闲核主动偷任务，避免全局单队列锁瓶颈[[24]](https://gee.cs.oswego.edu/dl/papers/fj.pdf)。在 OpenJDK 27 中，`ForkJoinPool` 既是 `parallelStream()` 与无参 `CompletableFuture` 的 `commonPool`，也是虚拟线程默认 FIFO 载体调度器。

### 4.1 `WorkQueue` 奇偶槽位分工、LIFO/FIFO 双端操作与 `@Contended("w")` 隔离

OpenJDK 27 `src/java.base/share/classes/java/util/concurrent/ForkJoinPool.java` 将全部队列散列进 2 的幂次数组 `WorkQueue[] queues`（第 1067–1073、1199–1441、2569–2627 行）[[7]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/util/concurrent/ForkJoinPool.java)：

- **奇数槽位（1, 3, 5, …）归内部工作线程独享**：初始容量 `INITIAL_QUEUE_CAPACITY = 1 << 6 = 64`（紧凑头下数组占 272 B，满槽 `growArray()` 翻倍扩容）。默认模式下工作线程在本地 `top` 端执行 LIFO 压栈/弹栈（`push`/`nextLocalTask(0)`）——最新 `fork()` 的子任务最热、数据仍在当前核 L1/L2 缓存，优先自消费保局部性并压缩递归栈深；当 `asyncMode = true`（`FIFO = 1`，如虚拟线程调度池）时本地改为 `base` 端 FIFO 出队以控制尾延迟。
- **偶数槽位（0, 2, 4, …）为外部提交队列（`owner == null`）**：池外线程提交任务时按 `ThreadLocalRandom.getProbe()` 散列至偶数槽，初始容量 `INITIAL_EXTERNAL_QUEUE_CAPACITY = 1 << 9 = 512`（数组占 2,064 B），用 `phase` 的 `IDLE` 位实现轻量级顺序锁（`tryLockPhase`/`unlockPhase`）避免全局提交锁。
- **窃取端统一走 `base` 端 FIFO**：空闲线程在 `runWorker()`（第 1975–2033 行）以 Marsaglia xorshift 随机数计算起始下标与奇数步长 `step = (r >>> 16) | 1`（与 2 的幂长度互质，保证单轮扫遍全表），经 `CAS(a[base], t, null)` 窃取 `base` 端最早拆出、粒度最大的子树，减少后续窃取频次。

![工作窃取以本地后进先出与远端先进先出兼顾局部与均衡](assets/11-aqs-reentrantlock-forkjoinpool/fig-06.svg)

`WorkQueue`（第 1199–1219 行）将窃取侧访问的 `owner`、`array`、`base`、`config` 置于前半区，将拥有者高频修改的 `top`、`phase`、`stackPred`、`source`、`nsteals`、`parking` 统一标注 `@Contended("w")` 插入 128 B 填充区，隔绝 `base` 与 `top` 跨核伪共享。2024 年 10 月 Doug Lea 经 `JDK-8336707`（PR `#21507`）削减了窃取成功时的冗余全屏障与盲目 `signalWork()`（仅在切换源队列或任务带 `NO_USER_HELP` 且下槽非空时传播唤醒），有效压低 ARM64 多核平台上的窃取争用[[18]](https://github.com/openjdk/jdk/pull/21507)。

### 4.2 `ForkJoinTask.join()` 与协作式 `helpJoin()`

`ForkJoinTask`（`src/java.base/share/classes/java/util/concurrent/ForkJoinTask.java`）以 32 位 `volatile int status`（符号位 `DONE = 1 << 31`、`ABNORMAL = 1 << 16`、`THROWN = 1 << 17`、`NO_USER_HELP = 1 << 24`）和无锁辅助链 `volatile Aux aux` 承载等待者与异常[[8]](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/util/concurrent/ForkJoinTask.java)。当 `ForkJoinWorkerThread` 调用 `join()` 而子任务未完时，不直接挂起，而是执行 `ForkJoinPool.helpJoin()`（`ForkJoinPool.java:2246-2316`）：先尝试 `w.tryRemoveAndExec(task, true)` 就地消化自己队列里的目标任务；若已被偷走，则沿其他队列的 `source` 窃取溯源链反向协助消化关联子任务；只有本地与窃取链均无可帮任务且 `ctl` 稳定时，才进入 `tryCompensate()` 申请补偿并调用 `awaitDone()` 挂起。

### 4.3 64 位压缩控制字 `ctl`、空闲 Treiber 栈与 `tryCompensate()` 补偿上限

为无锁同步活跃数、总线程数与休眠栈，`ForkJoinPool` 将四段 16 位字段压入单个 `volatile long ctl`（`ForkJoinPool.java:1109-1133`）：

```text
ForkJoinPool 64 位 volatile long ctl 位域（OpenJDK 27 ForkJoinPool.java:1109-1133）：
 63            48 47            32 31            16 15             0
+----------------+----------------+----------------+----------------+
|   RC (16 bit)  |   TC (16 bit)  |   SS (16 bit)  |   ID (16 bit)  |
+----------------+----------------+----------------+----------------+
  活跃未排队线程数    池内总工作线程数    栈顶版本号+状态    空闲栈顶队列下标
```

`RC` 居高 16 位使 `uncompensate()` 可用单条无循环 `getAndAddCtl(RC_UNIT)` 归还活跃度而无高位溢出风险。低 32 位 `sp = (int)ctl` 构成无锁 Treiber 栈串联休眠 `WorkQueue`（`w.stackPred`），`SS` 每次休眠加 `IDLE`（`1 << 16`）防 ABA。休眠线程默认按 `DEFAULT_KEEPALIVE = 60_000 ms`（容差 `TIMEOUT_SLOP = 20 ms`）等待并由 `tryTrim()` 裁剪，且 `commonPool` 的 `InnocuousForkJoinWorkerThread` 在挂起前调用 `resetThreadLocals()` 清理遗留 `ThreadLocal`。

![六十四位控制字借位缺陷与补偿上限决定调度生死](assets/11-aqs-reentrantlock-forkjoinpool/fig-07.svg)

当工作线程经 `helpJoin()`、显式 `ForkJoinPool.managedBlock()` 或 `ConditionObject.await()`/`CompletableFuture.get()` 进入受控阻塞时，`tryCompensate(long c)`（第 2186–2226 行）按四级阶梯维持并行度 $`p`$：

1. **唤醒空闲栈顶（`sp != 0 && active <= pc`）**：弹出 `ctl` 低 32 位休眠线程 `unpark`，零新建成本。
2. **削减活跃计数（`active > minActive && total >= pc`）**：CAS 扣减 `RC_UNIT` 后允许阻塞。
3. **派生替补线程（`total < maxTotal && total < MAX_CAP`）**：CAS 递增 `TC_UNIT` 并 `createWorker()`。`commonPool` 默认 `maxTotal = p + DEFAULT_COMMON_MAX_SPARES`（`DEFAULT_COMMON_MAX_SPARES = 256`，第 1061 行），自定义池封顶 `MAX_CAP = 32,767`。
4. **触顶拒绝**：若无 `saturate` 谓词放行，直接抛出 `RejectedExecutionException("Thread limit exceeded replacing blocked worker")`。

按 OpenJDK 27 公式（`pc = Math.max(1, availableProcessors() - 1)`，`queues.length = Math.max(16, 1 << (33 - numberOfLeadingZeros(p - 1)))`，第 3080–3086 行）在 `calc/11.py` 中算出常见规格机器的 `commonPool` 参数：

| 容器/宿主机核数 | 默认并行度 $`p`$ | `WorkQueue[] queues` 长度 | 最大线程上限（$`p + 256`$） | 满补偿原生栈峰值（`-Xss1m`） |
|---:|---:|---:|---:|---:|
| 1 核 | 1 | 16 | 257 | 257 MiB |
| 2 核 | 1 | 16 | 257 | 257 MiB |
| 4 核 | 3 | 16 | 259 | 259 MiB |
| 8 核 | 7 | 16 | 263 | 263 MiB |
| 16 核 | 15 | 32 | 271 | 271 MiB |
| 32 核 | 31 | 64 | 287 | 287 MiB |
| 64 核 | 63 | 128 | 319 | 319 MiB |

上表直指两类高频事故源：其一，1–2 核容器上 `commonPool` 仅有 1 个工作线程，Apache Iceberg `#10987` 在 1-CPU Spark Kubernetes Executor 上就因 Caffeine 默认异步清理占据唯一的 `commonPool-worker-0` 等待 `ConcurrentHashMap` 锁、而持锁线程正等待 Hadoop `parallelStream()` 返回形成永久死锁[[21]](https://github.com/apache/iceberg/issues/10987)；其二，高并发缓存刷新在 `commonPool` 内调 `CompletableFuture.join()` 会持续触发 `tryCompensate()`（见 Caffeine `#323`），直至击穿 256 替补上限抛出 `RejectedExecutionException` 并推高数百 MiB 原生线程栈[[22]](https://github.com/ben-manes/caffeine/issues/323)。

---

## 第 5 章 · 典型故障与公开事故：队列活锁、公共池饿死、`ctl` 位域损坏与四锁选型算例

以下复盘三起具名公开事故——分别击中 AQS/`StampedLock` 队列清理内核、业务误用 `ForkJoinPool.commonPool` 与 `ctl` 控制字位域算术——随后给出一组可复算的四锁选型算例。

![队尾取消空指针竞态与公共池阻塞耗尽分别锁死内核与业务](assets/11-aqs-reentrantlock-forkjoinpool/fig-08.svg)

### 5.1 【公开事故】OpenJDK（JDK-8386085，2026）：AQS、`AbstractQueuedLongSynchronizer` 与 `StampedLock` 的 `cleanQueue()` 高并发取消活锁

- **组织与一手出处**：OpenJDK Core Libraries（Viktor Klang 修复、Doug Lea 与 Alan Bateman 评审、Kirill Shirokov 跨类识别与回溯），主线 PR `#31436`（2026 年 6 月 9 日，提交 `7644d4afd4`）与 OpenJDK 27 回溯 PR `#31595`（2026 年 6 月 19 日）[[16]](https://github.com/openjdk/jdk/pull/31436)[[17]](https://github.com/openjdk/jdk/pull/31595)。
- **故障现象**：在多核 x86/x64 机器的 JIT 编译运行环境下，当多线程向无可用许可的 `Semaphore`（及同源 AQS / AQLS / `StampedLock`）高频发起微秒级（< 1 ms）短超时 `tryAcquire()` 时，大量节点密集入队后立刻超时取消，调用 `cleanQueue()` 的线程陷入永不退出的 CPU 100% 活锁。
- **源码级根因**：三类同步器共享同一段 `cleanQueue()` 逻辑。修复前，当已取消节点 `q` 位于队尾（`s == null`）且 `casTail(q, p)` 成功后，代码无条件执行 `p.casNext(q, s)`（即把 `p.next` 抹为 `null`）：
  ```java
  // 修复前（AQS / AQLS / StampedLock 三处同源缺陷）：
  if ((s == null ? casTail(q, p) : s.casPrev(q, p)) && q.prev == p) {
      p.casNext(q, s);               // s == null 时把 p.next 写空
      if (p.prev == null) signalNext(p);
  }
  ```
  当并发竞态使活跃链路出现 `p.next == null` 后，其他线程执行到补链分支 `if ((n = p.next) != q)` 时，因内层守卫要求 `if (n != null && q.prev == p)`，见到 `n == null` 既无法修复正向指针，又执行 `break` 重启外层 `for (;;)` 循环，形成无限重扫活锁。
- **修复与启示**：PR `#31436`/`#31595` 在三个文件的对应行同步加上 `if (s != null)` 守卫（已落入 OpenJDK 27.0.1.1），并新增微秒级超时并发测试。线上应避免用微秒超时 `tryAcquire` 做忙轮询，同时尽快升级至包含 `JDK-8386085` 补丁的 LTS/27 版本。

### 5.2 【公开事故】Jenkins Plugin Health Scoring（`#939`，2026）：`ProbeEngine` 在 `parallel()` 流混跑阻塞 JGit 与限流休眠致 `commonPool` 全员挂死

- **组织与一手出处**：Jenkins Infrastructure（`jenkins-infra/plugin-health-scoring` Issue `#939`，2026 年 9 月 9 日）[[20]](https://github.com/jenkins-infra/plugin-health-scoring/issues/939)。
- **故障现象**：针对全量 Update Center（2,103 个插件）运行探测时，服务持续 12 分钟零日志、产出 0 条评分，而 Spring Boot Web 健康接口 `/actuator/health` 仍在 10 ms 内返回正常，令存活探针完全失灵。
- **源码级根因**：`ProbeEngine.run()` 在默认 `commonPool` 上运行 `pluginService.streamAll().parallel().forEach(...)`，回调内叠加两类阻塞：
  1. **JGit 克隆内嵌同步等待**：线程转储显示全部 14/14 个 `ForkJoinPool.commonPool-worker-*` 线程停在 `WAITING (parking)`，栈顶均为 `CompletableFuture.get()` ← `FS$FileStoreAttributes.getFileStoreAttributes(FS.java:450)` ← `CloneCommand.call(CloneCommand.java:191)`，底层 `JGit-WorkQueue` 却处于空闲，工作槽全满无法推进。
  2. **限流休眠叠加静默匿名降级**：另有 5 个线程停在 `TIMED_WAITING (sleeping)` 的 `GitHubRateLimitHandler$2.onError`，持槽 `Thread.sleep()` 等待配额重置（最长达 1 小时）；同时因私钥缺失静默降级为匿名客户端（仅 60 次/小时配额且无日志），探测瞬间打穿限流。
- **修复与启示**：阻塞 I/O 与 `Thread.sleep()` 不接入 `ManagedBlocker`，不会触发 `commonPool` 补偿。将 `ProbeEngine`/`ScoreEngine` 迁至独立有界 `ThreadPoolTaskExecutor`、把限流休眠改为快速失败并增设任务进度心跳指标，是此类共享池饿死的标准解。

### 5.3 【公开事故】OpenJDK（JDK-8351933，2025）：`ForkJoinPool` 64 位 `ctl` 递减 `TC` 误用 `UMASK` 发生借位踩坏 `RC` 致长运行服务池永久停摆

- **组织与一手出处**：OpenJDK Core Libraries（Dmitry Chuyko 提交、Doug Lea / Alan Bateman / Chen Liang 评审），主线 PR `#24034`（2025 年 3 月 13 日，提交 `fed34e46b8`，回溯至 JDK 21u/17u/11u）[[19]](https://github.com/openjdk/jdk/pull/24034)。
- **故障现象**：在 JDK 11/17 长期运行的生产应用中，`ForkJoinPool` 在偶发线程注销/收缩交错后永久停止调度任何新任务，唯重启进程可恢复。该缺陷自 JDK 9（`JDK-8134852`）引入，潜伏近十年才被定位。
- **源码级根因**：`ctl` 高 32 位紧邻存放 16 位有符号 `RC`（bit 48–63）与 `TC`（bit 32–47）。递减 `TC` 时旧代码误用覆盖整个高 32 位的 `UMASK`（`0xffffffff_00000000L`），当 `TC` 为 0 出现瞬态负值借位时，借位穿透第 48 位直接扣减 `RC`（`calc/11.py` 复算）：
  ```text
  初始 ctl (RC = 4, TC = 0, sp = 0x0001_0003):  0x0004_0000_0001_0003
  旧掩码 UMASK & (c - TC_UNIT):                 0x0003_ffff_0000_0000  -> TC=-1，借位把 RC 从 4 踩坏为 3
  新掩码 (c & RC_MASK) | ((c - TC_UNIT) & TC_MASK):
                                                0x0004_ffff_0000_0000  -> TC=-1，RC 保持 4 不变
  ```
  在 JDK 19 前并行度与 `RC` 强耦合，`RC` 偏移后 `signalWork()` 与 `tryCompensate()` 误判活跃度，池彻底停摆。
- **修复与启示**：PR `#24034` 将掩码拆为 `RC_MASK` 与 `TC_MASK` 隔离借位传播（见 OpenJDK 27 `ForkJoinPool.java:1842-1843, 2130-2131`）。存量 JDK 11/17 集群需确认包含 `JDK-8351933` 修复，并对「队列有任务但活跃线程为 0」配置停滞告警。

### 5.4 【示意】8 核 99:1 读多写少内存缓存网关：四类锁吞吐与缓存行争用量化算例

以下为按机制构造的示意场景，数字为算例（全部由 `calc/11.py` `cache_gateway_illustrative_model()` 复算）。设 8 核网关节点维护热点路由快照，每批处理 100,000 次请求，其中 99,000 次读（99%，读临界区 40 ns）、1,000 次写（1%，写临界区 200 ns）。设定公平锁排队交接率 25%、非公平锁闯入后交接率 2%、`ReentrantReadWriteLock` 计入 8 核共享 `state` 行每次 CAS 55 ns 及 90 ns RFO 串行瓶颈、`StampedLock` 乐观读开销 6 ns 且写冲突回退率 2%：

| 锁方案 | 10 万请求批耗时（ms） | 吞吐（Mops/s） | 读侧 CAS 次数 | 相对 `FairSync` 加速比 | 相对 `RRWL` 加速比 | 核心瓶颈 |
|---|---:|---:|---:|---:|---:|---|
| `ReentrantLock(true)` | 206.41 | 0.484 | 198,000 | 1.00x | 0.06x | 严格 FIFO 唤醒切换（8 μs/次） |
| `ReentrantLock(false)` | 23.10 | 4.329 | 198,000 | 8.94x | 0.49x | 读写串行 + 写缓存行争用 |
| `ReentrantReadWriteLock` | 11.37 | 8.798 | 198,000 | 18.18x | 1.00x | 8 核共享 `state` 行 MESI RFO 风暴 |
| `StampedLock` 乐观读 | 0.89 | 112.317 | 3,960 | 231.83x | 12.77x | 2% 写冲突回退；不可重入、无 `Condition` |

算例说明选锁的关键取决于读临界区长度与共享计数器写争用的比值：当读临界区仅几十纳秒时，`ReentrantReadWriteLock` 的双 CAS RFO 开销吃掉大部分读并行红利，仅比非公平互斥锁快 2.03 倍；改用 `StampedLock` 乐观读将读侧 CAS 从 198,000 次压至 3,960 次后，吞吐升至 112.317 Mops/s，达到 `ReentrantReadWriteLock` 的 12.77 倍、非公平互斥锁的 25.95 倍。若读临界区达数微秒以上且需要重入或 `Condition`，则 64 位 `ReentrantReadWriteLock` 更稳妥。

![按读写比、重入需求与阻塞属性选择并发锁与执行池](assets/11-aqs-reentrantlock-forkjoinpool/fig-09.svg)

---

## 第 6 章 · Runbook：显式锁争用、中断空转与 `ForkJoinPool` 停滞 12 项治理清单

- [ ] **检查项 1（定位 AQS 锁热点与队列堆积）**：执行 `jcmd <pid> Thread.print | grep "parking to wait for" | sort | uniq -c | sort -nr | head -n 20`；单锁持续排队 > 16 线程且超过 10 s 时，用 `async-profiler -e lock -d 30 -f lock.html <pid>` 定位持锁栈，拆小锁粒度或移出 I/O。
- [ ] **检查项 2（审计公平锁误用）**：扫描 `new ReentrantLock(true)` 与 `new ReentrantReadWriteLock(true)` 并查 JFR `jdk.ThreadPark`；若临界区 P50 < 10 μs、单锁每秒 `park` > 20,000 次且 `futex_wake` 占比 > 15%，无强 FIFO 需求时切回默认非公平模式。
- [ ] **检查项 3（拦截公平锁无参 `tryLock()` 闯入）**：审计公平锁上无参 `tryLock()` 调用点，顺序敏感业务改用 `tryLock(0, TimeUnit.NANOSECONDS)` 以遵守队列前驱检查。
- [ ] **检查项 4（核查 `ConditionNode` 跨代滞留）**：执行 `jcmd <pid> GC.class_histogram | grep ConditionNode`；若活实例超活跃等待线程数 10 倍或突破 50,000 且老年代上涨，升级至含 `JDK-8325754` 补丁的 JDK 23+/21u/17u。
- [ ] **检查项 5（消除 `JDK-8386085` 短超时活锁）**：排查对 `Semaphore`/`ReentrantLock`/`StampedLock` 做 < 1 ms 超时 `tryAcquire` 轮询；若 `jstack` 见多条 `RUNNABLE` 线程卡在 `cleanQueue` 且 CPU 达 100%，改为非阻塞探测加退避并升级含 `JDK-8386085` 补丁的 JDK 27.0.1.1+。
- [ ] **检查项 6（压测虚拟线程 65,535 读锁上限）**：在 JDK 21–24 虚拟线程服务中监控 `getReadLockCount()`；并发读峰值 > 30,000 时，升级 JDK 25+/27（64 位 AQLS）或改用 `StampedLock` 乐观读/分片读锁。
- [ ] **检查项 7（排查 JDK 8 `StampedLock` 中断空转）**：在 JDK 8 跑 `async-profiler -e cpu -d 30 -f cpu.html <pid>`；若 `acquireRead`/`acquireWrite` 占单核 > 80%，核查外部 `interrupt()`，短期换 `readLockInterruptibly()`/`writeLockInterruptibly()`，中期升级 JDK 17/21/27。
- [ ] **检查项 8（审查乐观读副作用与非重入死锁）**：静态检查 `tryOptimisticRead()` 与 `validate()` 间仅做局部变量拷贝、无副作用与未保护除零，且同调用链无嵌套 `readLock()`/`writeLock()` 自锁。
- [ ] **检查项 9（巡检 `commonPool` 阻塞 I/O）**：执行 `jcmd <pid> Thread.dump_to_file -format=plain /tmp/threads.txt` 过滤 `commonPool-worker`；> 70% 线程停在 `socketRead0`、`Thread.sleep`、JDBC 或 `CompletableFuture.get()` 时，将任务迁出 `parallelStream()` 至独立有界池或虚拟线程。
- [ ] **检查项 10（监控补偿线程膨胀）**：采集 `getPoolSize()`、`getActiveThreadCount()` 与 `getQueuedSubmissionCount()`；`getPoolSize()` 持续高于 `parallelism + 64` 或见 `Thread limit exceeded replacing blocked worker` 时，隔离 `ManagedBlocker` 阻塞源。
- [ ] **检查项 11（防御 1–2 vCPU 容器单线程死锁）**：在 CPU limit ≤ 2 的 Pod 中执行 `jcmd <pid> VM.system_properties | grep ForkJoinPool`，为 Caffeine、`HttpClient` 显式注入独立 `Executor`，避免单 worker 循环等待。
- [ ] **检查项 12（监控池静默停滞与 `JDK-8351933`）**：配置告警：任意核心池 `getQueuedSubmissionCount() > 0` 且 `getActiveThreadCount() == 0` 持续 > 30 s 立即告警并抓线程转储；存量 JDK 11/17 集群核查已合入 `JDK-8351933` 掩码修复。

---

## 延伸阅读

- **本书相邻篇目**：
  - [JVM-09｜内存模型、锁与虚拟线程｜Java 内存模型 JMM、volatile 屏障、VarHandle 与伪共享](./09-jmm-happens-before-volatile-varhandle.md)：`loadFence()`、`storeStoreFence()` 与 `@Contended` 硬件语义。
  - [JVM-10｜内存模型、锁与虚拟线程｜synchronized 演进：从偏向锁退役到 LockStack 轻量锁与 ObjectMonitor](./10-synchronized-lockstack-objectmonitor.md)：对照 `ParkEvent`/`LockStack` 与 AQS `Parker`/CLH 边界。
  - [JVM-12｜内存模型、锁与虚拟线程｜Virtual Threads、Continuation 冻结/解冻与 synchronized 无 Pinning 演进](./12-virtual-threads-continuations-pinning.md)：承接 `LockSupport` 虚拟线程路由与 FIFO `ForkJoinPool` 载体调度。
- **兄弟书专题**：
  - [Go 源码长卷](https://zyaochen.github.io/go-source-scroll/)（GMP 工作窃取）、[Rust 源码长卷](https://zyaochen.github.io/rust-source-scroll/)（`parking_lot` 与 Tokio 窃取）、[SRE-Runtime](https://zyaochen.github.io/sre-runtime/) 与 [SRE-System](https://zyaochen.github.io/sre-system/)（Linux `futex` 与 MESI 排障）。

## 参考文献

[1] OpenJDK 27 (`jdk-27.0.1.1-ga`). AbstractQueuedSynchronizer.java (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/util/concurrent/locks/AbstractQueuedSynchronizer.java](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/util/concurrent/locks/AbstractQueuedSynchronizer.java)

[2] OpenJDK 27 (`jdk-27.0.1.1-ga`). AbstractQueuedLongSynchronizer.java (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/util/concurrent/locks/AbstractQueuedLongSynchronizer.java](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/util/concurrent/locks/AbstractQueuedLongSynchronizer.java)

[3] OpenJDK 27 (`jdk-27.0.1.1-ga`). ReentrantLock.java (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/util/concurrent/locks/ReentrantLock.java](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/util/concurrent/locks/ReentrantLock.java)

[4] OpenJDK 27 (`jdk-27.0.1.1-ga`). ReentrantReadWriteLock.java (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/util/concurrent/locks/ReentrantReadWriteLock.java](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/util/concurrent/locks/ReentrantReadWriteLock.java)

[5] OpenJDK 27 (`jdk-27.0.1.1-ga`). StampedLock.java (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/util/concurrent/locks/StampedLock.java](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/util/concurrent/locks/StampedLock.java)

[6] OpenJDK 27 (`jdk-27.0.1.1-ga`). LockSupport.java (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/util/concurrent/locks/LockSupport.java](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/util/concurrent/locks/LockSupport.java)

[7] OpenJDK 27 (`jdk-27.0.1.1-ga`). ForkJoinPool.java (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/util/concurrent/ForkJoinPool.java](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/util/concurrent/ForkJoinPool.java)

[8] OpenJDK 27 (`jdk-27.0.1.1-ga`). ForkJoinTask.java (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/util/concurrent/ForkJoinTask.java](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/java.base/share/classes/java/util/concurrent/ForkJoinTask.java)

[9] OpenJDK 27 (`jdk-27.0.1.1-ga`). HotSpot unsafe.cpp (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/prims/unsafe.cpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/prims/unsafe.cpp)

[10] OpenJDK 27 (`jdk-27.0.1.1-ga`). HotSpot park.hpp (2026) [https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/park.hpp](https://github.com/openjdk/jdk27u/blob/jdk-27.0.1.1-ga/src/hotspot/share/runtime/park.hpp)

[11] OpenJDK 8u. StampedLock.java (2013) [https://github.com/openjdk/jdk8u/blob/master/jdk/src/share/classes/java/util/concurrent/locks/StampedLock.java](https://github.com/openjdk/jdk8u/blob/master/jdk/src/share/classes/java/util/concurrent/locks/StampedLock.java)

[12] Doug Lea / OpenJDK. JDK-8229442: AQS and lock classes refresh (2019) [https://github.com/openjdk/jdk/commit/80fe274875](https://github.com/openjdk/jdk/commit/80fe274875)

[13] Viktor Klang / OpenJDK. PR #17950 (JDK-8325754): Dead AbstractQueuedSynchronizer$ConditionNodes survive minor garbage collections (2024) [https://github.com/openjdk/jdk/pull/17950](https://github.com/openjdk/jdk/pull/17950)

[14] Doug Lea / OpenJDK. PR #22396 (JDK-8345052): Harden StampedLock (2024) [https://github.com/openjdk/jdk/pull/22396](https://github.com/openjdk/jdk/pull/22396)

[15] Viktor Klang / OpenJDK. PR #24261 (JDK-8352971): Increase maximum number of hold counts for ReentrantReadWriteLock (2025) [https://github.com/openjdk/jdk/pull/24261](https://github.com/openjdk/jdk/pull/24261)

[16] Viktor Klang / OpenJDK. PR #31436 (JDK-8386085): Livelock in AbstractQueuedSynchronizer.cleanQueue() when multiple threads do tryAcquire() with a short timeout and no permits available (2026) [https://github.com/openjdk/jdk/pull/31436](https://github.com/openjdk/jdk/pull/31436)

[17] Kirill Shirokov / OpenJDK. PR #31595 (JDK-8386085 jdk27 backport): Livelock in AbstractQueuedSynchronizer.cleanQueue() (2026) [https://github.com/openjdk/jdk/pull/31595](https://github.com/openjdk/jdk/pull/31595)

[18] Doug Lea / OpenJDK. PR #21507 (JDK-8336707): Contention of ForkJoinPool grows when stealing works (2024) [https://github.com/openjdk/jdk/pull/21507](https://github.com/openjdk/jdk/pull/21507)

[19] Dmitry Chuyko / OpenJDK. PR #24034 (JDK-8351933): Inaccurate masking of TC subfield decrement in ForkJoinPool (2025) [https://github.com/openjdk/jdk/pull/24034](https://github.com/openjdk/jdk/pull/24034)

[20] Jenkins Infrastructure (`plugin-health-scoring`). Issue #939: ProbeEngine can deadlock: parallel() on the common ForkJoinPool with blocking JGit/GitHub calls (2026) [https://github.com/jenkins-infra/plugin-health-scoring/issues/939](https://github.com/jenkins-infra/plugin-health-scoring/issues/939)

[21] Apache Iceberg. Issue #10987: Deadlock when Spark calls delete row position on 1-CPU executor (2024) [https://github.com/apache/iceberg/issues/10987](https://github.com/apache/iceberg/issues/10987)

[22] Caffeine (`ben-manes/caffeine`). Issue #323: About ForkJoinPool.commonPool (2019) [https://github.com/ben-manes/caffeine/issues/323](https://github.com/ben-manes/caffeine/issues/323)

[23] Doug Lea. The java.util.concurrent Synchronizer Framework, Science of Computer Programming (2005) [https://gee.cs.oswego.edu/dl/papers/aqs.pdf](https://gee.cs.oswego.edu/dl/papers/aqs.pdf)

[24] Doug Lea. A Java Fork/Join Framework, ACM Java Grande Conference (2000) [https://gee.cs.oswego.edu/dl/papers/fj.pdf](https://gee.cs.oswego.edu/dl/papers/fj.pdf)

[25] OpenJDK. JEP 270: Reserved Stack Areas for Critical Sections (2017) [https://openjdk.org/jeps/270](https://openjdk.org/jeps/270)

[26] OpenJDK. JEP 285: Spin-Wait Hints (2017) [https://openjdk.org/jeps/285](https://openjdk.org/jeps/285)

[27] OpenJDK. JEP 444: Virtual Threads (2023) [https://openjdk.org/jeps/444](https://openjdk.org/jeps/444)

[28] Oracle. JDK 25 API Specification: java.util.concurrent.locks.StampedLock (2025) [https://docs.oracle.com/en/java/javase/25/docs/api/java.base/java/util/concurrent/locks/StampedLock.html](https://docs.oracle.com/en/java/javase/25/docs/api/java.base/java/util/concurrent/locks/StampedLock.html)

---

上一篇：[JVM-10｜内存模型、锁与虚拟线程｜synchronized 演进：从偏向锁退役到 LockStack 轻量锁与 ObjectMonitor](./10-synchronized-lockstack-objectmonitor.md) · [目录](./README.md) · 下一篇：[JVM-12｜内存模型、锁与虚拟线程｜Virtual Threads、Continuation 冻结/解冻与 synchronized 无 Pinning 演进](./12-virtual-threads-continuations-pinning.md)
