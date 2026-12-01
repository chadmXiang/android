---
title: "Handler 消息机制、AIDL 与 Messenger：实现原理与使用场景"
date: 2026-11-27
version: v1.3
author: 我
status: 评审中
summary: "讲三条通信链的源码级原理与选型：同进程消息投递看 Handler + MessageQueue（四个实现与 DeliQueue 修改前后对比）；跨进程强类型接口调用看 AIDL（Stub/Proxy 生成模板与 Binder 线程模型）；只想跨进程发消息、不想定义接口时看 Messenger / AsyncChannel"
---

# 背景与目标

::::: {.callout .info}
**核心问题：** Android 通信三件套到底各管哪段——Handler 管**同进程**线程间投递，AIDL 管**跨进程**强类型接口调用，Messenger 管**跨进程**但只想发消息不想定义接口。外加一问：MessageQueue 的 DeliQueue 重构改了什么。
:::::

- 源码基准：Android 16（AOSP）。
- DeliQueue 为 qpr2 线独有（security/qpr1 线未合入）；「修改前后」以 `LegacyMessageQueue`（修改前，也是普通 app 的现状）对 `DeliQueue`（修改后，核心进程的新路径）为准。
- 非目标：Binder 驱动内核侧（`binder_ioctl` 以下）、Rust/NDK 后端细节只带过。

# 一句话模型与选型总表

| 维度 | Handler | AIDL | Messenger |
|---|---|---|---|
| 跨进程 | ✗（同进程线程间） | ✓ | ✓（单向，`replyTo` 可回信） |
| 类型约束 | `Message`（what/arg/obj/data） | 任意方法签名 + Parcelable | 同 Handler（Message） |
| 接口成本 | 零 | 定义 .aidl、版本化、权限校验全套 | 零（IMessenger 单方法已备好） |
| 调用语义 | 异步入队 | 同步 or oneway 可选 | 恒 oneway（fire-and-forget） |
| 接收线程 | Looper 线程（通常主线程） | binder 池线程（要自己转线程） | 目标 Handler 的 Looper 线程 |
| 典型场景 | UI 线程切换、定时、批处理 | 系统服务 API、回调注册 | 双向握手、`TakeScreenshotService` 式一问一答 |

# Handler 消息机制（同进程）

## 投递与派发链路

::::: {.diagram caption="Handler 同进程消息链路"}
```mermaid
sequenceDiagram
  autonumber
  participant P as 生产者线程
  participant H as Handler
  participant Q as MessageQueue
  participant L as Looper 线程
  P->>H: sendMessageAtTime / post(Runnable)
  H->>Q: enqueueMessage(msg, when)
  Note over Q: 按插队规则入队（见下节）
  Q-->>L: 需要时 wake（epoll eventfd）
  L->>Q: next() 阻塞取队头
  Q-->>L: Message
  L->>H: msg.target.dispatchMessage(msg)
  Note over H: callback → mCallback → handleMessage
  H->>Q: recycleUnchecked() 回池
```
:::::

- 入队路径：`Handler.sendMessageAtTime` 先调 `enqueueMessage`——把 `msg.target` 盖写成自己并做 `markInUse` 标记——再交给 `MessageQueue.enqueueMessage`。`post*` 一族没有独立通道：它们全部先经 `getPostMessage` 把 Runnable 塞进 `Message.callback`，然后复用同一条入队路径。
- 派发优先级（`Handler.dispatchMessage`）分三层：`msg.callback != null` 就直接 `handleCallback`（post 的 Runnable 在这里跑）；否则问构造时传入的 `mCallback.handleMessage`，它返回 true 即拦截；两层都没接住，才落到子类重写的 `handleMessage()`。
- Looper 侧的循环：`Looper.loop` 反复调 `loopOnce` → `MessageQueue.next`（没消息就阻塞）→ `dispatchMessage` → `recycleUnchecked` 回池。

## 阻塞与唤醒（native 层：epoll 细节）

`MessageQueue.next` 没有消息可取时，一路沉到 native 层的 `nativePollOnce`（`core/jni/android_os_MessageQueue.cpp` 的 `NativeMessageQueue` → `Looper::pollOnce` → `pollInner`）睡过去；要叫醒它就调 `nativeWake`，往 eventfd 里写一下。**四个 MessageQueue 实现共用这一套 native 阻塞层**，彼此的差异全在 Java 侧——怎么排队、怎么做并发控制、什么时候决定唤醒。

::::: {.diagram caption="next() 的睡眠/唤醒决策（epoll 视角）"}
```mermaid
flowchart TB
  loop["Looper.loop()"] --> next["next() 重扫队头"]
  next --> ready{"有队头消息<br/>且 now >= when？"}
  ready -- "是" --> ret["返回 msg → dispatchMessage → 回池"]
  ready -- "否" --> calc["nextPollTimeoutMillis<br/>= when - now（到期差）<br/>= -1（队列空）"]
  calc --> flush["Binder.flushPendingCommands()"]
  flush --> poll["nativePollOnce → epoll_wait(timeout)"]
  poll -- "wake eventfd 可读" --> wake["awoken(): 读 8 字节清计数"]
  poll -- "注册的业务 fd 就绪" --> cb["锁外回调 request.callback<br/>（输入 / vsync / OnFileDescriptorEventListener）"]
  poll -- "超时到期" --> timeout["epoll_wait 返回 0"]
  wake --> next
  cb --> next
  timeout --> next
  ret --> loop
```
:::::

**epoll 实例的构成**（`Looper::Looper` 构造，`system/core/libutils/Looper.cpp`）：

- 唤醒通道：构造时建 `mWakeEventFd = eventfd(0, EFD_NONBLOCK | EFD_CLOEXEC)`——一个「8 字节计数器」语义的 fd，用 `epoll_ctl(EPOLL_CTL_ADD)` 挂上 epoll 实例，`data.u64 = WAKE_EVENT_FD_SEQ` 这个标记用于事后归因「是唤醒事件到了」。
- 业务 fd 通道：经 `Looper::addFd()` 注册进来的其他 fd（`InputEventReceiver` 的输入事件、`DisplayEventReceiver` 的 vsync、`MessageQueue.setOnFileDescriptorEventListener`）。这些 fd 上发生了事件，会被翻译成 `mResponses`，回调（`request.callback`）在 **looper 线程、锁外** 执行——主线程能同时跑「消息 + 输入 + vsync」三件事，原因就在这里。

**超时语义**（`nextPollTimeoutMillis` 即 `epoll_wait` 第四参）：

| 值 | 含义 | 触发场景 |
|---|---|---|
| 0 | 不睡，立即再查一遍 | 首轮、idle handler 跑完、刚被事件唤醒 |
| -1 | 无限期 | 队列空且无 idle handler |
| 正数 | 睡到队头消息到期 | `min(msg.when - now, Integer.MAX_VALUE)`——「定时器」本体 |

`pollInner` 里还有几条细节：超时为 0 且没有注册 fd 时，直接跳过 `epoll_wait` 不进内核（开关 `sSkipEpollWaitIfPossible`，Java 侧有对应的 `nativeSetSkipEpollWaitForZeroTimeout`）；被信号打断（`EINTR`）就重来一次；返回 0 记作 `POLL_TIMEOUT`；发现 epoll 集损坏就置 `mEpollRebuildRequired`，走 `rebuildEpollLocked()` 重建。另外，native Looper 自己还带了一套消息机制（下次消息时间记在 `mNextMessageUptime`），会跟传入超时取更小者——不过纯 Java 路径用不到这套东西。

**wake 路径**：Java 调 `nativeWake`，落到 `Looper::wake()`——就是 `write(mWakeEventFd, &inc=1, 8)`，一次非阻塞写。计数器只累加、不会丢（写满饱和时的 `EAGAIN` 被容忍）；睡在 `epoll_wait` 里的线程随后看到该 fd 的 `EPOLLIN`，`awoken()` 把 8 字节 `read` 掉清零，然后回到 Java 循环重新扫队头。

**睡前清账**：`next()` 里只要 `nextPollTimeoutMillis != 0`（真的要睡了），就先调 `Binder.flushPendingCommands()`——把本线程在 binder 驱动里还 pending 的写命令刷出去。不做这一步，就可能出现「回复写了一半人去睡觉了，对端却在等这份回执」的跨进程死锁。

## 延时消息：postDelayed / sendMessageDelayed 的实现

**没有定时器线程、没有 timerfd、没有 timer wheel——延迟只是消息的一个排序键。**

```java
// Handler.java：全部 delay API 收敛到这一处
public final boolean sendMessageDelayed(@NonNull Message msg, long delayMillis) {
    if (delayMillis < 0) {
        delayMillis = 0;
    }
    return sendMessageAtTime(msg, SystemClock.uptimeMillis() + delayMillis);
}
```

链路拆开：

1. **相对 → 绝对**：delay 在发送瞬间就被折算成绝对到期时刻 `msg.when = uptimeMillis() + delay`（负数钳成 0），之后跟普通消息走同一条 `enqueueMessage` 排队路径。`postDelayed(Runnable, …)` 没有特殊逻辑，只是先 `getPostMessage(r)` 把 Runnable 塞进 `msg.callback`，再调同一个函数。
2. **排序即调度**：入队时按 `when` 找插入点——legacy 链表从头扫，`mLast` 尾指针加速尾部 append；DeliQueue 换成堆的 sift。「这条消息还有多久执行」完全由它排在队列哪个位置来表达，没有别的调度器。
3. **睡眠即定时**：`next()` 发现 `now < msg.when`，就把 `when - now` 当作 `epoll_wait` 的超时（见上节超时表；DeliQueue 同样算 `mNextPollTimeoutMillis`）。到点 `epoll_wait` 返回 0，循环重扫一遍、`now >= when`，派发。**定时器就是这次带着超时的 epoll 睡眠本身**，别处没有了。
4. **提前到期靠插队唤醒**：睡眠期间来了条新消息、插到了队头（legacy 的判定式：`needWake = mBlocked && (插到链头 || 队头是 barrier 且 msg 是最早 async)`），就 `nativeWake` 提前叫醒 looper、重算超时；排在 barrier 后面的同步消息则刻意不唤醒。

不会提前：派发前永远检查 `now < msg.when`，没到点就不发。就算被无关事件（输入、vsync）提前唤醒，也会重新睡回剩余时长。

可能晚（软实时，Handler.java 原话："Time spent in deep sleep will add an additional delay"）：

- **时间基准是 `SystemClock.uptimeMillis`（CLOCK_MONOTONIC，不含深睡时长）**——机器休眠 10 分钟，一条 1 秒延迟的消息可能实际 10 分钟后才触发；要跨睡眠对齐时间，得用 `elapsedRealtime` 基准或改用 `AlarmManager`。
- 队头前面排着更早的消息或长任务：`dispatchMessage` 在 looper 线程上是串行执行的，前面没办完后面就得等。
- 精度本身只有毫秒粒度，再加上 `epoll_wait` 超时的精度限制。

取消延迟任务也没有「撤掉某个 timer」这回事：legacy 的 `removeCallbacks` / `removeMessages` 按链表线性摘除（本来就没有独立的 timer 结构可撤）；DeliQueue 则走 `MessageStack.moveMatchingToFreelist`，由 looper 线程延迟统一回收。

## 多视角理解（第一性原理 / 费曼 / 苏格拉底）

架构与实现视角就是本章前几节（3.1–3.3）与下章 DeliQueue 对比，这里补 deep-study 学习闭环的另外三个视角：**第一性原理**（为什么存在）、**费曼讲解**（直觉）、**苏格拉底提问**（检验盲区）。

### 🧱 第一性原理拆解：Handler 为什么存在

**一句话定义**

> Handler 是「把任务投递到指定线程、指定时刻执行」的机制：一个线程一条按时间排序的待办队列 + 一个阻塞在该队列上的事件循环。

**它解决什么问题**：两个绕不开的需求——① 线程 A 想让线程 B（通常是持有 UI 状态的主线程）执行一段代码，但共享内存下不能随意跨线程调函数；② 「延迟 N 毫秒后执行」需要定时能力。不用它的替代做法及代价：裸共享变量 + 轮询（烧 CPU、延迟抖动）、每个用途自建线程 + `sleep`（线程爆炸、彼此无执行顺序保证）、逐个向内核登记定时器（无法与该线程的其他等待复用同一个等待点）。

**基本事实**

1. 一个线程同一时刻只能执行一段代码；要让别处的代码在这里跑，只能由这个线程自己到某个「交接点」取。
2. 跨线程交接共享数据必须经过互斥通道（队列 + 锁/CAS）。
3. 「某时刻执行」可以折算成「距现在还有多久」，也就是一个等待超时。
4. 线程还要响应队列之外的事件（输入、vsync、其他 fd）；多个等待点不能并存，只能合并成一个同时等「超时 + 多 fd」的系统调用。

**从零重建**：事实 1 → 每个线程配一条队列和一个「取-执行」循环（这就是 Looper）；事实 3 → 队列按 `when` 排序，循环把队头剩余时间当睡眠超时；事实 4 → 循环空闲时睡在 `epoll_wait(timeout)` 上，唤醒通道用 eventfd；事实 2 → 入队路径加锁/CAS，且唤醒决策（要不要写 eventfd）在同一临界区里做完。每一步都是四个事实的直接推论，没有自由发挥的空间——这也是各语言 event loop（libuv、CoreFoundation RunLoop）长得几乎一样的原因。

### 🎓 费曼讲解：值班员和他的待办单

**生活类比**

> 把每个 Looper 线程想成一名**值班员**，桌上贴一张按执行时间排好的待办单（MessageQueue）。值班员办完手头一条，扫一眼单子最上面那条：到点了就拿去办；没到点就把「还差多久」设成闹钟，趴桌睡（epoll 带超时睡眠）。任何人想托他办事，就把便签按时间插进单子——只有插到最顶上（比当前闹钟还早）才敲响桌上的铃（eventfd）叫醒他重设闹钟；插在后面就悄悄贴上，反正闹钟到点自然看得到。别人的信件、快递也可以直接放他桌上（`addFd` 注册的输入/vsync fd），一样能把他敲醒。

::::: {.callout .warn}
**⚠️ 类比局限：** 待办单是「一名值班员一张」，没有线程池；「插到顶上才敲铃」隐含两个特例——队首挂着 barrier 时最早的 async 消息也会敲铃，而 barrier 后的同步消息插到哪都不敲；闹钟走的是「开机以来、不含深睡」的表，机器睡着时闹钟也停。
:::::

**通俗解释**：说白了，整个机制只回答一个问题——一个线程怎么「同时」等很多事？答案是不等：把所有要等的事变成一条按时间排序的队列，线程只在唯一一个等待点上睡，睡眠时长 = 队头消息的剩余延时；来了更急的事就插到正确的位置，够急才叫醒。`sendMessage` 只是插便签，执行永远发生在值班员自己的线程里——所以「切线程」的本质是「往别人的单子上插便签」，`postDelayed` 的本质是「便签上写了执行时间」。

**🔴 难点标记**

1. **定时器藏在哪**：没有独立定时器——带超时的那次 `epoll_wait` 睡眠就是定时器（见 3.2/3.3）。
2. **为什么不是每条消息都唤醒**：只有改变「闹钟」的插队才值得敲铃，其余全是无效唤醒（判定规则见 DeliQueue 对比表「唤醒决策」行）。

### 🤔 苏格拉底提问

#### 基础检验

**Q1 [概念澄清/L1]**：MessageQueue 到底是「一个线程私有的待办清单」还是「全局共享队列」？

<details>
<summary>💡 参考思路</summary>

队列与 Looper 一一对应、消费者唯一：`Looper.prepare()` 在 ThreadLocal 里建 Looper 并持有自己的 `MessageQueue`，**只有该 looper 线程能从 `next()` 取消息**。生产者可以任意多——任何线程拿同一个 Handler 都能 `enqueueMessage`。所以它是「多生产者写入、单消费者读出」的线程专属队列；`Message` 对象全局流转（池化复用），队列本身归属线程。

</details>

**Q2 [假设探查/L2]**：隐含假设「一个线程阻塞时只需要等一类事件」成立吗？为什么不用 `pthread_cond_wait`？

<details>
<summary>💡 参考思路</summary>

不成立：looper 要同时等三类事——队头消息**到期**（定时）、wake **唤醒**（同步）、输入/vsync 等 fd **就绪**（I/O）。条件变量一次只能等一个谓词，三合一只能拆成多个等待点互相打断；`epoll_wait(timeout)` 一个系统调用全覆盖：超时返回 0、wake fd 可读返回事件、注册 fd 可读也返回事件。唤醒通道选 eventfd 而非 pipe：单 fd、8 字节计数器、无缓冲区管理、写端不阻塞。

</details>

#### 进阶追问

**Q3 [因果追问/L3]**：把 `nativeWake` 改成空操作（去掉 eventfd 写入），会发生什么？

<details>
<summary>💡 参考思路</summary>

looper 一旦睡进 `epoll_wait` 就只能靠**超时**醒：睡眠时长是队头消息的剩余延时，于是「插队的即时消息」要等旧队头到点才被处理——`post` 立即执行退化为「post 到队头剩余延时之后」执行；队列空时更糟（超时 = -1，无限期），主线程永久沉睡，只剩输入/vsync 的 fd 事件还能救活它。对照实现：唤醒链 = `enqueueMessage` 锁内 `needWake` 判定 → `nativeWake` → `Looper.wake()` 写 8 字节计数 → `awoken()` 读清——这条链存在的意义就是「新消息早于当前闹钟」的场景。

</details>

**Q4 [边界测试/L4]**：`postDelayed(r, 1000)` 在什么情况下会严重不准？

<details>
<summary>💡 参考思路</summary>

① 深睡：时间基准 `SystemClock.uptimeMillis`（CLOCK_MONOTONIC，不含深睡时长），休眠期间延迟被冻结（Handler.java 原话 "Time spent in deep sleep will add an additional delay"）；② 队头前有更早的消息或长任务：`dispatchMessage` 在 looper 线程串行；③ 毫秒粒度。但它**不会提前**：派发前必查 `now < msg.when`，无关唤醒会睡回剩余时长。硬对齐挂钟时间用 `AlarmManager`，跨睡眠精确计时用 `elapsedRealtime` 自建基准。

</details>

**Q5 [关联迁移/L5]**：为什么 Choreographer 的 vsync、InputChannel 的输入「恰好」都在主线程执行？这和本文 Messenger 章是什么关系？

<details>
<summary>💡 参考思路</summary>

`DisplayEventReceiver`（vsync）与 `InputEventReceiver`（输入）经 `Looper::addFd` 注册进主线程 Looper 的**同一个 epoll 实例**，`next()` 睡眠时一并监听，事件到达时回调在 looper 线程、锁外执行——主线程的「消息循环」实际是「消息 + 输入 + 渲染时钟」的复合事件循环，主线程卡顿因此会同时冻住三者。Messenger 则是这条链的跨进程延长线：Binder 投递到 `MessengerImpl.send` 后仍然 `Handler.sendMessage` 入同一条队列——无论同进程还是跨进程，执行终点都是同一个 looper。

</details>

#### 思想实验 🧪

主线程队头是一条 10 秒后才到期的消息，looper 已睡（`epoll_wait` 超时 = 10s）。此刻三个线程分别 post：A——一条 5 秒后到期的消息；B——一条 15 秒后到期的消息；C——队首已有 barrier 时 post 一条同步消息。looper 分别会被唤醒吗？醒来后超时变成多少？

<details>
<summary>💡 参考思路</summary>

用 `enqueueMessage` 的判定式 `needWake = mBlocked && (插到链头 || 队头是 barrier 且 msg 是最早 async)`：A 唤醒，醒后重扫队头、超时重算为 5s；B 不唤醒——插在队中不改变闹钟，looper 继续睡原 10s 超时，B 到期前会被队头消息的派发顺带看到；C 不唤醒——barrier 后的同步消息连队头都露不出来，`next()` 遇 barrier 只放行 async，C 要等 `removeSyncBarrier` 撤掉 barrier（若撤后 C 成为新队头才会唤醒）。

</details>

#### 终极问题 🏆

**Q6 [反向论证/L6]**：有人说「Kotlin 协程已经取代 Handler，新代码不该再碰它」，你怎么反驳？

<details>
<summary>💡 参考思路</summary>

先承认对的部分：业务层确实该优先协程（结构化并发、取消传播、避免回调嵌套）。但「取代」不成立：① `Dispatchers.Main` 的调度终点就是主线程 Looper 的 Handler（kotlinx-coroutines-android 的 `Handler.asCoroutineDispatcher`），`delay` 后的恢复点照样入这条队列——协程没有自己的等待原语，挂起恢复靠的正是消息循环；② 协程覆盖不了 `addFd` 那半边：输入与 vsync 复用的 epoll 由 Looper 持有，任何替代方案要么复用这个 epoll，要么制造第二个等待点互相打断；③ 延时精度、`uptimeMillis` 基准、barrier 语义这些坑在协程层一模一样地存在。协程是 Handler **之上**的组织方式，不是替换——地基仍在本章。

</details>



## 消息回收

`Message.recycleUnchecked` 把字段清零，再挂回 `sPool` 这条全局单链表（用 `sPoolSync` 锁保护，上限 50 条）——**这个池只在 legacy 模式下生效**：`Message.obtain()` 里要 `!MessageQueue.getUseConcurrent()` 才走池；concurrent/Deli 模式干脆直接 `new Message()`，对象复用改由 `MessageStack` 的 freelist 承担（见下节）。

# DeliQueue 修改前后的对比（核心实现差异）

## 先看全貌：MessageQueue 已经不是一个类，是四个

`core/java/android/os/` 下并放四套同包名实现（每套都是完整的 `android.os.MessageQueue`）：

| 目录 | 内容 | 何时被编进 framework |
|---|---|---|
| `LegacyMessageQueue/` | 经典实现：`mMessages` 单链表 + `mLast` 尾指针 + `synchronized(this)` | 永远（Combined 的 fallback 半边） |
| `DeliQueue/` | 新数据结构：`MessageHeap` + `MessageStack` + `WaitState` | 经 `CombinedDeliMessageQueue` |
| `CombinedMessageQueue/` | legacy + ConcurrentSkipListSet 实现的运行时分流 | **② 编译默认**（`conditions_default`） |
| `CombinedDeliMessageQueue/` | legacy + DeliQueue 的运行时分流 | soong 变量显式选择 |

**选择机制两层**：

- 编译期（`core/java/Android.bp`）：soong 里定义了 `soong_config_module_type` `release_package_messagequeue_implementation_srcs`，按变量 `release_package_messagequeue_implementation` 的取值，由 genrule `messagequeue-gen` 把 `android/os/<目录>/*.java` 的内容拷成顶层 `android/os/MessageQueue.java`；变量缺省时（`conditions_default`）选 `CombinedMessageQueue`。主 srcs 同时 exclude 掉 `android/os/*MessageQueue/**/*.java` 和 `android/os/DeliQueue/**/*.java`——**保证编出来的 framework 里只有一个 MessageQueue 落地**。
- 运行时（`CombinedDeliMessageQueue.MessageQueue.getUseConcurrent`）：看 `computeUseDeliQueue()` 的裁决——flag `Flags.useConcurrentMessageQueueInApps()` 打开（且不在 Robolectric 下）就走 Deli；否则按 `UserHandle.isCore(Process.myUid())` 分流：核心进程（system_server 这类）→ Deli（进程名含 test 的除外），普通 app → legacy。**换句话说：修改后的新路径当前只服务核心进程，app 侧仍然是 legacy。**

## 核心实现差异对比表

| 维度 | 修改前：`LegacyMessageQueue` | 修改后：`DeliQueue` |
|---|---|---|
| 排队数据结构 | `mMessages` **按 when 有序的单链表**，插入从头线性扫描找位（`prev.next` 接线，尾部 `mLast` 加速 append） | `MessageHeap` **数组二叉堆**（初始 16，`siftUp/siftDown` 维持堆序），插入/取头 **O(log n)** |
| 排序键 | 链表物理序即执行序（when 相同按到达先后） | 显式比较键：`Message.compareMessages` 先比 `when` 再比 `insertSeq`（`msg.insertSeq` 为 CAS 自增的稳定序号；`heapIndex` 反向指针支持堆内随机删除） |
| 并发控制 | `synchronized(this)` **一把全局锁**罩住 enqueue/next/remove/quit 全部操作 | **零全局锁**，靠「多生产者 + 单消费者」分工：生产者用 `MessageStack.pushMessage` CAS 入栈，唤醒决策也在 `mWaitState` 上 CAS 完成；**只有 looper 线程能 pop、取堆、清 freelist**；空闲回调和 fd 记录各自拆成独立小锁（`mIdleHandlersLock`/`mFileDescriptorRecordsLock`） |
| 唤醒决策 | 锁内看链头：新消息插到队头（或 barrier 撤掉后露出普通消息）才 `nativeWake` | `mWaitState` **用一个 volatile long 打包全部等待态**：bit63 是 `IS_COUNTER`（looper 已醒的计数）、bit62 是 `HAS_SYNC_BARRIER`、低 61 位是 deadline（`composeDeadline` 左移 20 位得到）。生产者 CAS 改写这个 long、自己算 `needWake`——**消息排在 barrier 后且非 async 时直接不唤醒 looper**（commit `d1d0550` 的原话：`nextMessage` 记下 barrier 位，`enqueueMessageUnchecked` 见到该位就跳过 wake） |
| sync barrier 表示 | 一条 `target == null` 的 Message 混在链表里（token 放 `arg1`）；`next()` 遇到它只放行 async，撤销时还得遍历链表找 token | barrier 仍是特殊 Message 进堆，但**等待态浓缩进 `WaitState` 的 HAS_SYNC_BARRIER 位**，另有 `sSyncBarrier`（VarHandle volatile 读）；CAS 后发现 barrier 变了就 `continue` 重算一遍（recheck 逻辑） |
| 取消息 | `next()` 持锁扫描链表头，结合 `mNextPollTimeoutMillis` 算下次睡眠 | `nextMessage(peek, returnEarliest)` 的顺序：先把 `mWaitState` CAS 成 counter 态（等于声明「looper 已醒」）；然后 `mStack.heapSweep` 把 stack 里的新消息搬进堆、`drainFreelist` 收割已删消息；最后同时 peek 同步和 async 两个候选做比较 |
| 删除消息 | 链表遍历摘链，`removeSyncBarrier` 同样线性找 token | `MessageStack.moveMatchingToFreelist` 把命中消息 CAS 头插进 **freelist**，再由 looper 线程统一 `drainFreelist` 回收——所以删除本身无锁，回收延后集中做 |
| Message 分配 | `sPool` 全局单链表池（`sPoolSync` synchronized） | `!getUseConcurrent()` 才池化 ⇒ Deli 模式 `new Message()`，复用靠 Message freelist |
| 立即可发消息 | 无特化（一律按 when 扫描） | `when == 0` 走 `sNextFrontInsertSeq` **反向递减**序号（保证插到堆顶同 when 消息之前），普通消息走正向自增 |
| 热路径字节码 | synchronized 块 + 链表指针追逐 | `VarHandle` CAS 循环 + 数组随机访问（`compareMessagesByIdx` 曾专门做 branchless 化，commit `1732379`/`1f38004`） |

::::: {.callout .info}
**一句话总结差异：** 修改前是「一把锁 + 一条有序链表，谁入队谁唤醒」；修改后是「生产者无锁 CAS 入栈/入堆、单一消费者独占堆，唤醒与否由一个原子 long（deadline+barrier+counter）现场裁决」。代价是结构复杂度（堆/栈/freelist 三件套），收益是 system_server 这类**多生产者打同一个 looper** 的进程去掉全局锁竞争与无效唤醒。
:::::

## 演进时间线（gitiles 公开仓考古）

| 时点 | 事件 |
|---|---|
| 2025-06（`android-16.0.0_r1`） | 只有 Legacy + Concurrent（ConcurrentSkipListSet 实现）+ Combined 三实现，无 DeliQueue |
| 2025-07-15 ~ 2025-08-12 | DeliQueue 引入（作者 Mark Fasheh；早期提交全部标注 `Flag: EXEMPT new data structure isn't used yet`——**纯旁路落地，靠 soong 变量才切**）；`9564d9c` "Deduplicate MessageCompare classes" 时已在 main |
| 2025 下半年 | `d1d0550`（barrier 态进 `mWaitState`）、`c44cc05`、boot image profile（`ceba9d1`/`ea4085a`）等持续打磨；`bf4b36c`/`0e5ffcd`/`dd091bb` 修堆一致性 |
| 之后 | `bb5150e`（Kevin Jeon）"Merge DeliQueue and LegacyMessageQueue" 产出 `CombinedDeliMessageQueue` |
| 2025-12-02（r4） | 定格四目录 + `MessageQueue_ravenwood.java`；qpr2 线独占 |

# AIDL 实现原理

## .aidl → 代码：Soong 两条生成路径

- **framework 内部接口**（本文主对象）：`core/java/Android.bp` 里 filegroup 收集 `**/*.aidl`，交给 `build/soong/java/gen.go` 的 `genAidl()`——它按 50 个一组分片，调 host 工具 `aidl` 生成代码，产出 `aidl0..aidl46.srcjar`（位于 `out/soong/.intermediates/frameworks/base/framework-minus-apex/…/gen/aidl/`），最后随 `framework-minus-apex` 一起编译。
- **`aidl_interface` 模块**：另一条生成路径。支持多后端（`--lang=java/cpp/ndk/rust`，见 `system/tools/aidl/options.cpp`）、可版本化，`Stability` 仅支持 `vintf`；树内实例是 `activitymanager_structured_aidl`（java backend 显式 disabled，注释写着 "java code is generated through framework-core-sources"）。

## 生成出来的固定模板（以 `IIntentSender.aidl` 为例）

- 接口常量 `DESCRIPTOR = "android.content.IIntentSender"`。
- **`asInterface(IBinder)`**：先拿 DESCRIPTOR 问 `queryLocalInterface(DESCRIPTOR)`，命中且类型匹配就返回本地实现（**同进程调用因此退化为普通方法调用，零序列化**）；问不到就 `new Proxy(remote)` 走远端。
- **Stub**（服务端基类）：构造时就 `attachInterface(this, DESCRIPTOR)` 把自己挂上。入口是 `onTransact(code, data, reply, flags)`：先 `data.enforceInterface(DESCRIPTOR)` 校验，再按 `TRANSACTION_xxx = IBinder.FIRST_CALL_TRANSACTION + index` 的编号分发到对应方法，default 落回 `super.onTransact`。写业务时继承它填方法即可（例：`PendingIntentRecord extends IIntentSender.Stub`）。
- **Proxy**（客户端）：每个方法体都是同一套固定序列——`Parcel.obtain()` → `writeInterfaceToken(DESCRIPTOR)` → 逐个参数 marshal → `mRemote.transact(code, _data, oneway ? null : _reply, flags)` 发起事务 → 非 oneway 时 `readException()` 再读返回值 → finally 里把 `_data`/`_reply` 两个 Parcel 都 `recycle()`。
- **参数 marshalling**（`aidl_to_java.cpp` 生成的规则）：Parcelable 参数走 `writeTypedObject/readTypedObject(X.CREATOR)`；List 走 `writeTypedList/createTypedArrayList`；**接口参数（如 `IIntentReceiver`）走 `readStrongBinder()` + `asInterface`，Binder 引用随事务一起传递**——回调注册之所以能成立，靠的就是这一条。

## 线程模型（谁在哪个线程跑、谁挂起）

::::: {.diagram caption="AIDL 同步调用与 oneway 调用的线程路径"}
```mermaid
sequenceDiagram
  autonumber
  participant C as 客户端调用线程
  participant D as Binder 驱动
  participant S as 服务端 binder 池线程
  Note over C: Proxy.transact()
  C->>D: BC_TRANSACTION（writeTransactionData）
  alt 非 oneway
    C->>C: waitForResponse 挂起<br/>（talkWithDriver 循环）
    D->>S: BR_TRANSACTION
    S->>S: executeCommand → BBinder.transact<br/>→ onTransact（你的业务代码）
    S->>D: sendReply（BC_REPLY）
    D->>C: BR_REPLY → 唤醒，读返回值
  else oneway
    D-->>C: BR_TRANSACTION_COMPLETE 即返回
    D->>S: BR_TRANSACTION（异步送达）
    S->>S: 同样在池线程执行，无回执
  end
```
:::::

- **池的建立**：每个进程在 `app_main.cpp` 的 `AppRuntime::onZygoteInit` 里调 `ProcessState::startThreadPool()` 把池子起起来。池子上限来自 `ProcessState.cpp` 里的 `DEFAULT_MAX_BINDER_THREADS = 15`，经 `ioctl(BINDER_SET_MAX_THREADS)` 告诉驱动；驱动按负载发 `BR_SPAWN_LOOPER` 让进程再增派线程，线程进 `joinThreadPool` 循环收包。
- **业务代码跑在 binder 池线程，不在主线程**：native 侧 `onTransact` 经 `android_util_Binder.cpp` 的 `env->CallBooleanMethod(...mExecTransact...)` 回调进 Java 的 `Binder.execTransact` → `execTransactInternal` → 最后才到你的 `onTransact`。
- **oneway vs 同步**：oneway 调用拿到 `BR_TRANSACTION_COMPLETE` 就立刻返回（fire-and-forget）；同步调用要一直挂到 `BR_REPLY` 才算完。还要记住一条：**服务端方法抛的异常默认不跨进程**（`binder_report_exception` 只在服务端打日志），客户端只会拿到默认返回值——所以跨进程的错误必须显式走返回值或 `readException` 协议。
- 服务端要切线程 → 见下节惯用法。

## 使用场景与惯用法

| 场景 | 做法 | 真实符号 |
|---|---|---|
| 系统服务 API | `ServiceManager.getService` + `asInterface`，方法签名强约束 | `ClipboardManager` → `IClipboard` |
| 回调注册 | 接口参随事务传 Binder 引用；`RemoteCallbackList.register` 里 `linkToDeath` 自清理 | `RemoteCallbackList.java`（`unregister/kill` → `unlinkToDeath`） |
| 身份/权限 | 服务端 `Binder.getCallingUid/Pid`（@CriticalNative 直取 `IPCThreadState`）；改写用 `clearCallingIdentity/withCallingIdentity` | `Binder.java` |
| **binder 线程 → 主线程**（与 Handler 组合） | 池线程收到调用后 `handler.post` 转投 | `ActivityThread`（`ApplicationThread.scheduleTransaction` → `sendMessage(H.EXECUTE_TRANSACTION, …)` → 主线程 `mH`）；`ClipboardManager.mPrimaryClipChangedServiceListener` 回调里 `mHandler.post`；AMS 侧 `mHandler.post`/`mUiHandler.post` |
| Shell 命令 | `Binder.onShellCommand` 强校验 `ROOT_UID/SHELL_UID`，实现用 `android.os.ShellCommand` | `Binder.java` |

# Messenger：跨进程的"MessageSender"

## 先澄清命名

::::: {.callout .warn}
**frameworks/base 里不存在叫 `MessageSender` 的类型。** 全树命中只有三类无关语义：DND「优先消息发送者」（`NotificationManager.Policy.priorityMessageSenders` / `ZenModeConfig` / `ZenPolicy.getPriorityMessageSenders`）、preloaded-classes 里的陈旧 telephony 引用、SystemUI 测试参数 `hasMessageSenderIcon`。**本文按"跨进程发 Message 的实体"处理，即 `android.os.Messenger`**（`IMessenger.aidl` + `Handler.MessengerImpl`）。
:::::

## 完整链路

::::: {.diagram caption="Messenger 跨进程投递时序"}
```mermaid
sequenceDiagram
  autonumber
  participant A as 进程 A（发送方）
  participant B as Binder 驱动
  participant C as 进程 B（接收方 Handler）
  Note over A: Messenger.send(msg)
  A->>B: IMessenger.Proxy.send → transact（oneway）
  Note over B: Message 经 Parcel marshal<br/>what/arg/obj/data/replyTo/sendingUid
  B->>C: IMessenger.Stub.onTransact
  C->>C: Handler.MessengerImpl.send<br/>msg.sendingUid = Binder.getCallingUid()
  C->>C: Handler.sendMessage → 入 MessageQueue
  Note over C: Looper 线程 dispatchMessage<br/>（链路与同进程完全一致）
  opt 需要回信
    C->>A: msg.replyTo.send(...)（反方向同链路）
  end
```
:::::

```java
// core/java/android/os/IMessenger.aidl —— 整个"协议"只有这一个方法
oneway interface IMessenger { void send(in Message msg); }

// core/java/android/os/Handler.java —— 接收端点
private final class MessengerImpl extends IMessenger.Stub {
    public void send(Message msg) {
        msg.sendingUid = Binder.getCallingUid();
        Handler.this.sendMessage(msg);
    }
}
```

## Message 跨进程语义（能传什么、不能传什么）

| 传输 | 不传输 / 禁止 |
|---|---|
| `what/arg1/arg2`、`obj`（**仅 Parcelable**，Parcel 写 0/1 标志）、`data`（Bundle）、`replyTo`（Messenger 经 `writeStrongBinder`）、`sendingUid`、`workSourceUid` | `when`（到达后按目标队列**重新排序**）、`target`（服务端 `MessengerImpl` 重建绑到本地 Handler）、`callback`——**callback != null 直接抛 `RuntimeException("Can't marshal callbacks across processes.")`** |

接收端派发回到标准 `Handler.dispatchMessage`（callback → mCallback → handleMessage），所以**跨进程后 Runnable 语义丢失，只能走 what 分支**。

## 使用场景（框架级真实用法）

- **`AsyncChannel`**（`core/java/com/android/internal/util/AsyncChannel.java`）——官方对 Handler + Messenger 的双向封装，内部持有 `mSrcMessenger`/`mDstMessenger` 两个 Messenger，用协议字管理连接：`CMD_CHANNEL_HALF_CONNECTED`/`FULL_CONNECTION`/`FULLY_CONNECTED`/`DISCONNECT`/`DISCONNECTED`。它的 `sendMessage` 自动带上 `replyTo`，回信就调 `srcMsg.replyTo.send(...)`；要同步收发则走 `sendMessageSynchronously`，内部用 `SyncMessenger`（临时 HandlerThread + `SyncHandler.mLockObject` 的 wait/notify，栈化复用）。适合「不想定义 AIDL、只要请求/回执」的松耦合双向通信。
- **Service 的 Messenger 接口模式**：`TakeScreenshotService`（SystemUI）`onBind` 返回 `new Messenger(mHandler).getBinder()`，处理方从 `msg.replyTo` 回 `sendComplete`/`reportUri`。
- **作为 AIDL 参数**：`TelephonyScanManager` 把 `new Messenger(mHandler)` 塞进 `ITelephony.requestNetworkScan(..., in Messenger messenger, ...)`——「AIDL 定义接口、Messenger 搭回调」的混搭形态（`Messenger.aidl`/`Message.aidl` 的 parcelable 声明即为此服务）。

# 三者选型决策

| 问自己 | 答案 → 选择 |
|---|---|
| 同进程、切到别的线程？ | Handler（`post`/`sendMessage`） |
| 跨进程、要方法级契约/返回值/权限？ | AIDL（同步要回执用普通事务，通知用 oneway） |
| 跨进程、只想要消息、双向握手嫌 AIDL 重？ | Messenger（或直接 `AsyncChannel`） |
| 跨进程、回调很多路？ | AIDL 接口参 + `RemoteCallbackList`（linkToDeath 自清理） |
| binder 线程收到调用要动 UI？ | AIDL/Messenger 接收端 + `handler.post` 转主线程 |

# 源码路径参考

| 主题 | 路径与符号 |
|---|---|
| Handler 链路 | `core/java/android/os/Handler.java`（`sendMessageAtTime`、`sendMessageDelayed`、`enqueueMessage`、`dispatchMessage`、`getPostMessage`、`MessengerImpl`）、`Looper.java`（`loop/loopOnce`）、`Message.java`（`obtain`、`recycleUnchecked`、`compareMessages`、`insertSeq`、`heapIndex`、`nextFree`、`sPool`） |
| legacy MessageQueue（修改前） | `core/java/android/os/LegacyMessageQueue/MessageQueue.java`（`mMessages`/`mLast`、`synchronized(this)`、`removeSyncBarrier` 的 token 线性查找） |
| DeliQueue（修改后） | `core/java/android/os/DeliQueue/MessageQueue.java`（`enqueueMessageUnchecked`、`nextMessage`、`concurrentWake`）、`MessageHeap.java`（`siftUp/siftDown`、`heapIndex`）、`MessageStack.java`（`pushMessage` CAS、`heapSweep`、`drainFreelist`、`moveMatchingToFreelist`）、`WaitState.java`（`IS_COUNTER`/`HAS_SYNC_BARRIER`/`composeDeadline`） |
| 实现选择器 | `core/java/Android.bp`（`release_package_messagequeue_implementation_srcs`、`messagequeue-gen`、`conditions_default`）、`core/java/android/os/CombinedDeliMessageQueue/MessageQueue.java`（`computeUseDeliQueue`）、`CombinedMessageQueue/MessageQueue.java`（`computeUseConcurrent`、`ConcurrentSkipListSet mPriorityQueue`） |
| native 阻塞层 | `core/jni/android_os_MessageQueue.cpp`（`NativeMessageQueue`、`nativeSetSkipEpollWaitForZeroTimeout`）、`system/core/libutils/Looper.cpp`（构造 `eventfd`/`epoll_ctl`、`pollInner`、`wake`/`awoken`、`addFd`、`mNextMessageUptime`） |
| AIDL 生成 | `build/soong/java/gen.go`（`genAidl`）、`system/tools/aidl/generate_java_binder.cpp`、`aidl_to_java.cpp`；样例 `core/java/android/content/IIntentSender.aidl`、服务端 `services/core/java/com/android/server/am/PendingIntentRecord.java` |
| Binder 线程模型 | `frameworks/native/libs/binder/ProcessState.cpp`（`DEFAULT_MAX_BINDER_THREADS`、`spawnPooledThread`）、`IPCThreadState.cpp`（`transact`、`waitForResponse`、`executeCommand`、`BR_SPAWN_LOOPER`）、`core/jni/android_util_Binder.cpp`（`mExecTransact`）→ `core/java/android/os/Binder.java`（`execTransact`） |
| AIDL×Handler 惯用法 | `core/java/android/app/ActivityThread.java`（`mH`、`H.EXECUTE_TRANSACTION`）、`core/java/android/content/ClipboardManager.java`、`services/core/.../ActivityManagerService.java`（`mHandler`/`mUiHandler`）、`core/java/android/os/RemoteCallbackList.java` |
| Messenger / AsyncChannel | `core/java/android/os/IMessenger.aidl`、`Messenger.java`（`writeMessengerOrNullToParcel`）、`Handler.java`（`MessengerImpl`）、`core/java/com/android/internal/util/AsyncChannel.java`（`SyncMessenger`） |

# 变更记录

| 日期 | 版本 | 说明 |
|---|---|---|
| 2026-10-30 | v1.0 | 初稿：Handler 链路、DeliQueue 修改前后核心实现差异（锁模型/数据结构/唤醒决策/池化四维对比 + 四实现编译运行时选择 + gitiles 演进时间线）、AIDL 生成链与 Binder 线程模型、Messenger 全链路与 AsyncChannel 场景、三者选型；三路并行源码核验 + 主线亲核 WaitState/enqueue/Android.bp/obtain |
| 2026-11-05 | v1.1 | Handler 章节扩充：epoll 细节（实例构成/超时语义/wake 路径/flushPendingCommands + 决策流程图）、postDelayed 实现拆解（when 排序键 + epoll 超时即定时器、软实时边界）、五个视角自测折叠问答；新增细节均经 AOSP `system/core` 与 `frameworks/base` 源码亲核 |
| 2026-11-05 | v1.2 | 重写「多视角理解」为 deep-study 规范结构：第一性原理拆解（一句话定义/解决什么问题/基本事实/从零重建）+ 费曼讲解（值班员类比 + 局限 + 难点标记）+ 苏格拉底提问（L1–L6 六层次标签 + 思想实验 + 终极问题），替换上一版自造的「内核/数据结构/并发」视角与错挂的 L 标签 |
| 2026-11-27 | v1.3 | 可读性改写：正文叙述段、结论段与对比表最密的单元格拆成短句、补主语（投递派发、epoll 唤醒、延时消息、消息回收、DeliQueue 选择机制与差异表、AIDL 生成模板、Binder 线程模型、AsyncChannel 等）；所有类名/方法名/数字/commit 号/结论与限定保持原样 |
