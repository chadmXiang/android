---
title: "Android Transition 全链路：串起应用启动、窗口、首帧、动画、merge 与 reparent"
date: "2026-11-27"
summary: "拿一次应用启动（以及启动到一半就退出）当例子，把整条链走完：Core 怎么收集与同步、窗口和内容首帧怎么建立、Shell 怎么调度和播动画、第二场请求怎么 merge、图层怎么重挂、最后怎么收尾；每个阶段都给出专题入口。"
status: "评审中"
version: "v1.3"
author: "我"
---

::: {.callout .info}
**源码基线：Android 16。**

本文讲普通 Activity 启动、切换和退出时的 Shell Transition。源码路径使用标准相对路径。不同车机 ROM 的动画、遮罩和调度策略可能有自己的实现，本文结论不能直接当成所有设备的保证。

建议读法：先跟着一次启动走完整条链，再回到各阶段对应的专题看细节。预测返回、Recents、Keyguard、旋转、PiP、分屏和远程动画会用到专用 handler 或额外协议，普通启动示例覆盖不了它们的全部行为。
:::

# 从一个具体场景开始

假设当前前台是应用 A，用户点了图标要打开应用 B。B 可能已经有进程，也可能需要新建。本文先走最完整的一条路：B 创建真实窗口，入场动画正常播放。

为了方便叙述，先定义两个名字：

- **T1**：协调这次可见性变化的 Transition，可能同时包含多个容器和窗口。
- **B1**：B 的主窗口提交的第一份内容 buffer。

T1 和 B1 是两回事。后文不会因为“首帧出来了”就说 T1 完成，也不会因为 T1 结束就说 B1 一定已经显示。

这次启动，系统要同时回答六个问题：

1. 打开谁，放在哪个 Task？Activity 的生命周期和可见性怎么变？
2. 画到哪里？PhoneWindow、ViewRootImpl、WindowState、Surface 和输入连接什么时候建立？
3. 现在能换场吗？布局变化准备好没有？参与窗口的 draw/sync 完成没有？
4. 怎么演？Shell 选哪些动画目标，用哪个 handler，T1 什么时候轮到？
5. 演到一半又来一个请求怎么办？Core 合入、排队、Shell merge 分别指什么？
6. 演完怎么收？谁提交结束事务，谁恢复图层父关系，谁结束 Core 协议，谁释放临时资源？

B1 什么时候真正出现在屏幕上，是另一个问题。它和控制流程有交叉，但不是“Shell finish 之后的第七步”。应用内容可能在动画播放期间就已经显示；也可能控制链已经推进，而新内容还卡在 fence、合成或显示输出上。

## 三遍读法（可点击总图）

下图每个节点都能打开对应专题。正文里也有普通链接，不依赖图也能读。

::: {.diagram caption="沿一次启动进入已有专题"}
```mermaid
flowchart TB
    S[启动请求与 Activity 调度<br/>04 应用启动] --> W[窗口对象建立<br/>10 窗口映射]
    S --- T[放在哪个 Task<br/>07 Task 管理]
    W --> C[收集与同步协议<br/>11 Transition 三视角]
    W --- SW[过渡内容怎样补位<br/>12 StartingWindow]
    C --> A[Shell 动画播放<br/>动画机制全景]
    C --- M[后续请求怎样处理<br/>Core 合入与 Shell merge]
    A --> R[临时层级与归稳<br/>13 reparent]
    W --> D[应用内容生产<br/>08 RenderThread]
    D --> L[buffer 进入图层<br/>09 Layer]
    L --> P[首帧证据与揭幕<br/>首帧信号专题]
    click S "study/04_Android_应用启动全流程.html#流程总览冷启动全时序" "应用启动"
    click T "study/07_Android_WMS_Task_管理机制.html#流程-1task-的创建复用-vs-新建" "Task 创建与复用"
    click W "study/10_Android_窗口对象映射_ViewRootImpl_WindowState.html#参数进服务器w找单窗a找归属" "窗口身份与注册"
    click C "study/11_Android_Transition_应用_Shell_WMS_三视角.html#流程-1应用启动请求收集同步与入场" "Transition 协议"
    click SW "study/12_Android_起始窗_StartingWindow_机制.html#显示链路从-startactivity-到上屏" "StartingWindow"
    click A "android-animation-mechanisms.html#应用启动动画" "动画实现"
    click M "android-shell-transition-merge.html#shell-动画-merge两个对象仍有各自身份" "merge"
    click R "study/13_Android_窗口与图层_reparent_场景与原理.html#shell-transition-临时-root" "临时 root 与归稳"
    click D "study/08_RenderThread_一帧渲染.html#流程-4回程与回收" "buffer 提交与回程"
    click L "study/09_Android_Layer_概念.html#流程-3buffer-进入-layer内容槽的双落点" "Layer 内容槽"
    click P "mask-transition-first-frame-signals.html#先定义首帧到哪一层才算就绪" "首帧信号边界"
```
:::

第一遍读控制主干：启动 → 窗口 → 同步 → Shell → reparent → 收尾。
第二遍单独追 B1：录制 → 绘制 → 提交 → latch/合成 → present → release。
第三遍加入第二个事件 T2，看哪些边界会变、哪些身份不能合并。

# Transition 为什么必须跨这些层

## 一句话定义

> Transition 把一组窗口容器的可见性、位置和层级变化收集成一次换场，协调它们的同步准备、跨进程动画和最终归稳。它不负责产生应用内容。

先记住五个基本事实，后面所有流程都是它们的推论。

1. **改状态和画像素是两件事。** 决定打开 B，不会当场产生 B 的第一张图。
2. **一次换场涉及多个对象。** A 的隐藏、B 的显示、Task 层级、背景和起始窗可能都在场，但它们不会同时完成。
3. **画面可以在应用不重绘的情况下被移动。** 合成器能改图层属性，动画不需要应用每一帧重新布局。
4. **跨进程通知不等于屏幕回执。** Binder 返回、窗口报告 draw、事务提交、屏幕 present，是四个不同层次的边界。
5. **动画用的临时布局必须有人收回。** 否则动画结束后，图层可能还挂在临时父节点上，或者停在错误的坐标系里。

## 为什么不能各改各的

如果每个模块各改各的，会出现三类问题：

- A 先消失，B 还没产出内容，屏幕上露出底色。
- B 按最终位置显示了，动画下一拍才建立临时层级，画面闪一下。
- 旧动画的尾部把图层拉回旧位置，覆盖掉刚发生的新变化。

StartingWindow 能填补“内容还没准备好”的空档，但解决不了多目标同步、并发调度和结束归稳的问题。

## 由此推出的四个角色

第一步，需要一个掌握 Task/Activity 真实状态的服务，在改动发生前记下“原来是什么”。否则事后只剩最终状态，分不清谁在 opening、谁在 closing、谁只是 changing。

第二步，需要一组准备条件：逻辑动作完成没有、该等的窗口画完没有、同步事务能不能交付。这里需要屏障，但屏障不能无条件等“目标完全可见”。目标可能正被这场换场隐藏，或者被遮罩盖住；等它可见再揭幕，就死锁了。

第三步，需要一个独立的表现层。它拿到变化信息后选动画目标、安排播放，并临时用合成图层承载运动。应用内容可以继续独立生产，不同显示或不同场景也可以换用不同的 handler。

第四步，需要提前准备好结束状态。这样表现层无论正常完成、接受合并还是走回退，都有可执行的归稳路线。**结束状态来自最终逻辑结构，不是把属性机械恢复到变化前。**

这四步对应的就是 Core、Shell、应用绘制和 SurfaceFlinger 四个参与方。它们没法被一个 `animateEverything()` 取代。

## 一个类比：换舞台不等于拍电影

把 A 和 B 想成两组舞台演员：

- 场务决定换谁上场、站在哪里，这对应 Core 的逻辑决定。
- 幕布可以先挡住还没布置好的区域，这对应 StartingWindow。
- 另一组人负责搬布景、打灯光，这对应 Shell 的动画。
- 演员真正表演的画面，是应用自己画出来的内容。

演员排好队，不代表观众已经看见；灯光动画结束，也不代表临时支架已经撤走。

::: {.callout .warn}
**类比局限：** Android 不是一次只演一场的舞台。不同 track 可以并行，同一场也可能用缓存图像。应用内容在持续提交，Core 和 Shell 又各有自己的状态机。所以“大家 ready → 拉幕 → 动画结束 → 才显示首帧”不是源码保证的时间轴。
:::

全程最容易混的是三件事：**状态属于谁，事务里装的是什么，回调证明到了哪一层。** 后面每个阶段都在回答这三个问题。

# 先对齐身份与事务

## 四个参与方，两棵树，一条内容支线

::: {.diagram caption="控制协议、图层树和内容生产的交汇"}
```mermaid
flowchart TB
    APP[应用进程<br/>Activity 与 ViewRootImpl]
    CORE[system_server / WM Core<br/>Task、ActivityRecord、WindowState<br/>Transition 与 BLASTSyncEngine]
    SH[Shell 所在进程<br/>Transitions 与 handler]
    SF[SurfaceFlinger<br/>图层状态、buffer 与显示输出]
    DRAW[UI / RenderThread<br/>Surface 与 BLASTBufferQueue]
    APP -->|启动、窗口注册与 draw 报告| CORE
    CORE -->|TransitionInfo<br/>startT / finishT| SH
    SH -->|finish 回调与可选 WCT| CORE
    SH -->|动画属性事务| SF
    CORE -->|容器图层与同步事务| SF
    APP --> DRAW
    DRAW -->|内容 buffer 与 fence| SF
    CORE -.->|逻辑树与最终状态| SF
```
:::

系统里有三套层级，很容易混：

- **Core 的逻辑树**：DisplayArea、Task、TaskFragment、ActivityRecord、WindowState 这些容器的关系。
- **SurfaceFlinger 的图层树**：SurfaceControl 对应的合成节点和父子关系。
- **应用的 View 树**：DecorView、ViewGroup 这些 Java 对象。

两棵树互相关联，但不是每次 `reparent` 都同时改两边。View 树又是第三种层级，图层换父时它不会自动重新挂载。

Shell 通常运行在承载 WM Shell 的那个系统进程里，不要把它写死成一个叫 `shell` 的独立进程。Core 持有系统状态。Shell handler 拿到的是变化描述和图层操作入口，它不接管应用进程，也不替应用生成 View 内容。

| 部件 | 本文追踪的职责 | 符号入口 |
|---|---|---|
| Activity 启动与容器管理 | 决定启动对象、Task 和可见性，触发变化收集 | `ActivityStarter`、`ActivityRecord`、`Task` |
| WM Core Transition | 收集前后状态、协调同步、生成目标和事务、结束归稳 | `TransitionController`、`Transition` |
| 同步引擎 | 汇聚本次参与者需要一起交付的状态 | `BLASTSyncEngine`、`WindowState.finishDrawing` |
| 应用窗口端 | 注册一个真实窗口、获取绘制目标、报告 draw | `ViewRootImpl`、`IWindowSession` |
| Shell 协调器 | 请求/ready 入队、track 调度、handler 选择、merge、finish | `Transitions` |
| Shell 表现层 | 实现对应场景的视觉动画 | `TransitionHandler`、`DefaultTransitionHandler` |
| 过渡内容 | 提供并移除 splash/snapshot 等起始内容 | `StartingSurfaceController`、`StartingWindowController` |
| 内容与合成 | 生产 buffer；维护图层状态，消费 buffer 并输出 | `BLASTBufferQueue`、`SurfaceFlinger` |

## T1、A、W、图层句柄分别是什么

T1 是这场换场的协议身份。它可以包含多个容器和窗口，甚至在参与者还没有真实应用窗口时就已经存在。T1 不是 Activity 的 token，也不是 SurfaceControl。

| 身份 | 用来指向什么 | 不能从它推出什么 |
|---|---|---|
| Transition token T1 | Core/Shell 之间的一场协议对象 | 不等于单个 Activity、Window 或一份 buffer |
| Activity token A | 客户端 Activity 对应的服务端 ActivityRecord 归属 | 不保证 WindowState 已注册或主窗口已出图 |
| 客户端 `IWindow` Binder W | 一扇客户端窗口及服务端 `mWindowMap` 定位 | 不是输入连接 token，也不是 T1 |
| WindowToken | 窗口容器/类型归属 | 不与所有客户端参数 token 一一等价 |
| InputChannel 连接 token | 输入通道和输入命中/分发关联 | 不代替 Window、Activity 的身份 |
| SurfaceControl / transition leash | 合成图层的操作句柄 | 不等于内容 buffer，也不保证有像素 |
| buffer B1、帧号与 fence | 一次内容提交及其同步证据 | 不自动标识整场 Transition 已完成 |

同一个 Activity 的典型顺序是：先有 A，再建立 W，再拿到内容层 SurfaceControl，最后提交 B1。T1 可以横跨整个过程。反过来，热启动或已存在窗口的切换可能复用原来的 W 和内容，不会重新走一遍完整创建链。

→ 身份在每个方法中怎样传递，读 [10：W 找单窗、A 找归属](study/10_Android_窗口对象映射_ViewRootImpl_WindowState.html#参数进服务器w找单窗a找归属)。

## 六种事务分别在改什么

只说“用了 Transaction”解释不了任何行为。至少要同时说清三件事：它改哪棵树、当前谁持有、什么时候应用。

| 名称 | 处理哪类状态 | 在全链路的位置 |
|---|---|---|
| `WindowContainerTransaction`，WCT | Task/容器的逻辑结构、配置或相关操作 | Shell 发起变化、请求响应或结束时回传逻辑操作；不是 SF 图层事务 |
| sync transaction | 收集同步参与者的 Surface 状态 | Core 同步屏障交付的结果；可被整理、合入后成为播放用 startT 的一部分 |
| start transaction，startT | 本次动画起始时要建立的图层状态 | 建立可见性、位置、临时父关系等；由实际接管路径应用 |
| animation transaction | 当前动画帧的矩阵、alpha、crop 等属性 | handler 播放期间反复提交；不必要求应用重画内容 |
| finish transaction，finishT | 离开临时动画状态时的结束图层状态 | 由 Shell 正常结束或相应旁路归并、应用，不是再播放一次动画 |
| 应用 buffer transaction / B1 | 应用内容 buffer、fence 及关联状态 | 由绘制与 BLAST 支线产生；可能参与本次同步，但不是所有动画帧事务的同义词 |

**这是一份职责分类，不保证正好对应六个 Java 对象。** 同一份 native 事务可以通过 merge 合并多种修改，有些路径也会直接应用或走无动画旁路。WCT 和这些 Surface 事务在对象类型、作用的树上都不同。

→ 精确区分见 [11：五份事务不要混](study/11_Android_Transition_应用_Shell_WMS_三视角.html#五份事务不要混四类-surface-事务与-wct)。

# T1 的对象账本：同一身份，分段归账

下面不再把“启动”看成一串函数名，而是跟着 T1 检查对象怎样长出来。`S1` 表示本场分配的 syncId，`R1` 表示某个 transition root；它们只是本文记号，不是约定的日志数字。每一步都承接上一步，未列出的对象不能凭空认为已经存在。

## 账页 0：请求已经发生，真实窗口未必存在

Core 已经知道要启动的组件、ActivityRecord 和目标 Task，应用进程可能尚未创建。Activity token A 是客户端 Activity 的归属入口；T1 是系统协调这次变化的身份，两者从起点就不同。已有 collector 可以吸收请求，因此先判断是否真的创建了新 T1，不能看到第二次 `startActivity` 就先写一个 T2。

当 T1 尚处 PENDING 时，它还没有进入自己的 SyncGroup。`startCollecting` 才建立 S1，后续用 S1 找到同步组、添加成员、设置 ready、交付同步结果。T1 的 Binder token 和 S1 不可互换：一个用来跨 Core/Shell 关联协议对象，一个用来操作 Core 同步引擎。

这时真实应用 WindowState、内容 Surface、B1 都可能没有。StartingWindow 若被选择，是另一份过渡内容，不能在账本里代替这些尚未建立的应用对象。

## 账页 1：先记旧状态，再记录变化

`Transition.collect(wc)` 先捕获可动画父链的起始信息，再处理参与者去重与同步成员。之所以 `mChanges` 里连父链也记了 `ChangeInfo`，是因为父容器将来可能参与提升、比较或 ready 分组；但这不表示每个条目都已进入 `mParticipants`，更不表示每个条目最终都会出现在 `TransitionInfo.Change` 中。

账本此时应分别记：**T1 的状态、S1 的成员、participants、ChangeInfo 起始快照、尚未满足的 ready 条件**。它们不是一个列表的五个别名。先捕获再修改的顺序，是为了后面还能比较“原来在哪里、原来是否可见”和“现在要变成什么”。反过来，如果先把 Task 改掉、再只凭改完后的当前状态去补 collect，本场所需的「变化前事实」可能已经丢了。

## 账页 2：应用对象、窗口对象和输入对象陆续登记

应用端 Activity/PhoneWindow/DecorView 建立后，`addView → ViewRootImpl.setView` 才进入真实窗口注册。服务端这边借 W 定位到单个窗口，再借 A 这类归属参数找到它所属的容器；WindowState、窗口映射和符合条件的输入通道，从这时起才一一对应上。后续 relayout 再按实际 Surface 条件建立客户端绘制目标。热启动则可能复用这些对象，账本不能每次都清零再新建。

**输入通道建立不等于窗口已获得焦点，窗口获得焦点也不等于目标 View 已获得键盘焦点。** T1 负责协调变化，不能替 InputDispatcher、ViewRootImpl 和 View 树作出所有输入判断。若视觉已经换到 B 而按键仍落在 A，要沿 [05：输入事件分发全链路](study/05_Android_输入事件分发全链路.html) 核对命中/焦点和连接，再沿 [02：TouchMode](study/02_Android_TouchMode_触摸模式.html) 判断触摸模式如何约束 View 焦点；不要先把所有问题归为动画未 finish。

## 账页 3：Core 与 Shell 共用协议身份，不共享 Java 对象

request 发出后，Shell 为同一个 T1 token 建立自己的 `ActiveTransition`，记入 `mKnownTransitions` 和 pending 管理；Core 手里仍拿着原来的 `Transition`、S1、participants 和 readiness。跨进程两端关联的只是同一个 Binder 协议身份，不是同一个 Java 实例；两边日志里打印的对象地址或 `identityHashCode` 也不是跨进程 ID。

T1 可以已经 STARTED，而 Shell 仍只有 request 阶段的记录。此时 Shell 尚未拿到最终 targets/root 和 startT，不应把 pending 记录当成“一个 Animator 已经创建但暂停着”。

## 账页 4：交付才形成视觉账页

同步结果到达 `onTransactionReady` 后，Core 才从 participants 和 ChangeInfo 计算 targets，再形成 Change、root、track，以及交付的 startT/finishT。一个 Activity 可以被提升到 Task 目标；多个 Change 可以共用 R1；普通目标 leash 也可能就是已有容器 Surface。**不能用“收集了几个 Activity”推算“创建了几个 root 或 Animator”。**

Shell 保存交付的 info/startT/finishT 后，又会经历 ready 队列、active、handler 接管。Core 已 PLAYING 和 Shell 已 active 是账本中两个独立字段。若 T2 接受了 Shell merge，也只是 Shell 将其挂入 T1 的 merged 账页；Core 仍保留 T2 自己的对象，最终要逐 token 归账。

这份账本还必须有一条不属于 Transition 的记录：**B1 的生产/提交轮次和业务 generation**。T1 不产生 B1；T1 可以容纳不同窗口的绘制，而业务 generation 也不会因为 Binder token 相同就自动相同。后文每次说 ready、commit、present 或 finish，都要回到相应账页，而不是把一个完成字段涂满整页。

# 主线一：打开 B 的全过程

## 阶段 1：先改逻辑状态

A 发出启动请求后，系统先判断目标 Activity、权限、启动模式和 Task 放置。它可能复用已有 Task，也可能新建。“打开 B”不等于“一定新建 Task、进程和窗口”。这些判断会影响后面谁参与、谁是 opening/closing、动画目标是谁。

假设当前没有正在收集的 collector 需要合入，那么 `ActivityStarter.executeRequest` 会通过 `TransitionController.createAndStartCollecting` 建立 T1。`moveToCollecting` 和 `Transition.startCollecting` 建立 SyncGroup，T1 进入 collecting。

`startActivityUnchecked` 会在 `startActivityInner` 修改任务和可见性之前，先把目标 Activity 收集进来；`Transition.collect` 负责保存容器及相关祖先的起始 ChangeInfo，并把参与者加入同步组。

`handleStartResult` 按实际结果记录 existence change。确认这次操作不需要中止后，经 `TransitionController.requestStartTransition` 向 Shell 发请求。**普通 Activity 启动是先 collect 再 request，request 之后还可以继续 collect。** 不是 Shell 同意之后 Core 才开始收集。

Shell 侧，`Transitions.requestStartTransition` 建立本地 bookkeeping，然后 `dispatchRequest` 从 handler 列表末尾往前逐个询问 `handleRequest`。第一个返回非 null WCT 的 handler 认领这个 request，返回空 WCT 也算认领。

之后 organizer 调用 `WindowOrganizerController.startTransition`：对已有的 T1 执行 `Transition.start`，进入 STARTED，并应用对应的 start WCT。

这里有两点要注意：已有 token 走这条路线，不代表会自动 setAllReady，更不代表立刻启动 Animator；认领 request 的那个 handler，也未必是最后接管动画的那个。

Activity 调度则按自己的协议继续：需要进程就启动进程，应用端执行创建和生命周期调度。**Transition 不会把 Activity 生命周期改成由动画逐帧驱动。**

下面标出的“阶段”只是为了阅读方便，不代表所有跨线程工作严格串行。逻辑变化、窗口建立、继续收集和 readiness 是交错推进的。Shell 刚收到 request 时，通常还没有最终目标，也没有可播放的 startT。

→ 从组件调度进入 [04：冷启动全时序](study/04_Android_应用启动全流程.html#流程总览冷启动全时序)；Task 为什么复用、新建、切换，进入 [07：Task 创建](study/07_Android_WMS_Task_管理机制.html#流程-1task-的创建复用还是新建)。

## 阶段 2：创建窗口，但还没有内容

应用端执行 Activity 创建和 `attach`，建立 PhoneWindow；`setContentView` 建立 DecorView 和内容树。到这一步只说明客户端 UI 结构有了。此时还没有 B 的 WindowState、InputChannel 或可绘制的内容 Surface。

窗口真正加入 WindowManager 时，`WindowManagerGlobal.addView` 建立 ViewRootImpl。`ViewRootImpl.setView` 通过 Session 注册窗口；服务端 `WindowManagerService.addWindow` 用 W 定位单窗，用参数里的 token 判断归属，创建或加入 WindowState 和对应的输入关系。Activity 的 A 和 ViewRootImpl 的 W，从这时起就是两个身份。

之后 relayout 在服务端找到已注册的 WindowState，按当前条件建立或更新内容层，并把结果（包括 SurfaceControl）交给客户端。客户端再围绕它建立 BLAST/Surface 绘制目标。**注册成功不代表内容画出来了；容器 Layer 存在，也不代表内容槽里已经有 B1。**

这些对象让本场收集的 Activity/Task 终于有了可观察的真实窗口。但 TransitionInfo 最终可能把它提升成 Task 等更高层的动画目标，所以不能假定每个 WindowState 都对应一条独立动画。

→ 对象生长细节见 [10：relayout 与内容层](study/10_Android_窗口对象映射_ViewRootImpl_WindowState.html#relayout找到原ws交的是内容层不是整个窗口对象)、[10：BLAST 与 Surface](study/10_Android_窗口对象映射_ViewRootImpl_WindowState.html#blast与surface在客户端建立绘制目标)；层级映射见 [09：窗口 Layer 栈](study/09_Android_Layer_概念.html#流程-2一个窗口的-layer-栈)。

## 阶段 3：StartingWindow 可能补位

如果 B 的真实内容还没准备好，系统会根据启动情形、主题、快照、进程和窗口状态，选择 splash、snapshot 或其他起始窗路线，也可能选择不加任何起始窗。它不是普通 Activity 启动必经的一扇固定白窗。

StartingWindow 提供过渡内容和独立生命周期。某些路径下，起始窗画完就能满足本场特定的提前放行条件。这样系统不必总等真实应用的第一份内容才开始换场。

这也说明：**Transition 的 ready 不能当作“B 主窗口首个 buffer 已 present”的统一证明。**

移除同样不是一条直线，不是简单的“应用 first draw → 等动画结束 → remove”。真实主窗口首次 draw、同步状态、Transition 的 start transaction 提交、应用 splash 副本接管，都会影响走哪条路线。

原系统起始窗和应用 DecorView 里的 splash 副本是两个对象。应用收到副本并 attached，不等于退出动画已经结束。

→ 类型与创建见 [12：显示链路](study/12_Android_起始窗_StartingWindow_机制.html#显示链路从-startactivity-到上屏)；提前放行见 [12：起始窗画完](study/12_Android_起始窗_StartingWindow_机制.html#起始窗画完可以提前放行转场)；移除和应用副本见 [12：移除链路](study/12_Android_起始窗_StartingWindow_机制.html#移除链路谁在什么条件下删)。

## 阶段 4：draw、ready、同步组是三件事

到这时 B 已经有绘制目标。ViewRootImpl 的 traversal 推进测量、布局和绘制；硬件渲染路径把 UI 录制的工作交给 RenderThread。BLASTBufferQueue 承接内容提交，并在需要绘制报告/同步时捕获对应事务。它解决的是“这一轮窗口变化和绘制结果怎么对应”，不是把每一帧都变成一次完整 Transition。

在需要绘制同步的路径上，`ViewRootImpl.createSyncIfNeeded` 和 `registerCallbacksForSync` 配合 `BLASTBufferQueue.syncNextTransaction`，把结果放进 SurfaceSyncGroup。组就绪后，经 `reportDrawFinished`、`Session.finishDrawing`、`WindowManagerService.finishDrawingWindow`，把 postDrawTransaction 和序号交到 `WindowState.finishDrawing`。

序号在这里很关键：迟到的旧绘制结果不能无条件满足当前轮次。WindowState 按本轮序号和同步状态处理，合格的事务进入 `mSyncTransaction`，旧 buffer 可能被剔除。**收到 finishDrawing 只说明某轮绘制协议推进了一步，不是显示器给 B1 的回执。** 无 buffer、renderer 停止、失去 Surface 等路径也有各自的收尾方式，不能只看回调名字就断定一定产生新像素。

接下来是 WM 的同步组。`WindowContainer.finishSync` 汇集成员事务，`BLASTSyncEngine.SyncGroup.finishNow` 交出结果。正常的 `tryFinish` 要同时满足三件事：ready 为真、没有未完成的依赖、根成员的同步已完成。逻辑 ready 由变化请求的准备情况推进，不是 UI 线程画完就自动满足。

本基线里同时存在两条 ready 跟踪路线：`ReadyTracker` 的 `ReadyCondition`，以及 `ReadyTrackerOld` 的逐 display ready-group/defer。具体用哪条由 `useFullReadyTracking` flag 决定。排查时要先确认实际配置和当前等待项，不要把某一次 `setReady` 当成所有场景统一的总开关。

::: {.diagram caption="逻辑准备与窗口同步汇合，但不等于屏幕呈现"}
```mermaid
flowchart TB
    LOG[逻辑请求推进<br/>容器与布局准备] --> READY[本场 ready 条件]
    DRAW[需要等待的窗口绘制<br/>finishDrawing 与轮次校验] --> WIN[同步成员达到要求]
    DEP[同步组之间的依赖] --> GATE{正常 tryFinish<br/>条件是否全部满足}
    READY --> GATE
    WIN --> GATE
    GATE -->|满足| TX[交付汇集事务<br/>onTransactionReady]
    GATE -->|尚未满足| WAIT[等待后续遍历或依赖解除]
    WAIT -.-> GATE
    TIME[收集或同步超时兜底] -.-> TX
    TX --> SHELL[Core 整理目标和事务<br/>交给 Shell 调度]
    TX -.-> LIMIT[不证明主窗新 buffer<br/>不证明 present 或业务完整]
```
:::

三个都叫“屏障”的东西要分开看：

- ViewRootImpl 在 MessageQueue 上设置的同步屏障，只控制本地消息调度；`doTraversal` 在 `performTraversals` 之前就把它移除了。
- WM SyncGroup 汇集窗口、容器和依赖。
- SF 下游还会检查 buffer barrier、acquire fence 和背压。

解除前两个，不会自动消除第三个。

### 为什么不能说 BLASTSyncEngine 一定会等主窗口 buffer

当前 `TransitionController.SYNC_METHOD` 由 `persist.wm.debug.shell_transit_blast` 决定。源码默认是 false，对应 `METHOD_NONE`；设为 true 才是 `METHOD_BLAST`。这只是静态默认值，本文没有读取实际设备属性。

所以，**类名里带 BLAST，不代表运行设备一定开启了 buffer 同步，也不代表每个参与者都需要新 buffer。**

在 buffer-sync 分支里，应用 buffer 操作可以和窗口、转场 Surface 操作一起进入交付的 startT。其他路径下，可能直接使用已绘制内容、跳过不需要等待的窗口，或者靠起始窗/覆盖条件、no-buffer 分支、超时兜底来推进。不能把普通启动画成“所有主窗各交一个新 B1，Core 才 ready”这样的无例外流程。

→ 正常 ready 与同步组还有哪些门，读 [merge 专题：从 ready 到事务交付](android-shell-transition-merge.html#从-ready-到同步事务交付还有哪些门)、[ready group 的重新判断](android-shell-transition-merge.html#ready-group谁写入在哪里重新判断)。应用绘制则沿 [08：UI 与 RT 交接](study/08_RenderThread_一帧渲染.html#流程-2录制与握手) 继续读。

### 把 collect 到 ready 展开成四次交接

仍沿 T1/S1 追踪，每次交接都要看“是谁写入什么”，而不是只记一个 ready 时间。

**第一次：调用方 → Core collect → 起始 ChangeInfo 与同步成员。** `WindowOrganizerController.applyTransaction` 对容器 changes 的处理，会先加入 sync set、调用 `chain.collect(wc)`，再真正应用相应容器操作。`Transition.collect` 又先保存父链起始信息。这么做是为了避免同一个变化的 Surface 效果一半落在普通 pending transaction、一半落在 S1，也避免改完之后再去猜改之前的状态。此时只建立了「收集」这一份责任，还没保证客户端收到新配置，更没保证产生新 buffer。

**第二次：WCT 操作 → 生命周期/配置与 ready 条件。** 这一步里，changes、hierarchy ops、可见性重评、resume/配置调度推进的都是逻辑树和客户端请求。在需要这么做的路径上，Core 会 defer transition ready，等 apply 路线完成后再继续；`start WCT applied` 的 ReadyCondition 也有明确的 meet 位置。新建 T1 的直接 Shell 请求，只在相应条件满足时才进一步 setAllReady；已有的 T1 则沿原来的 readiness 协议推进。另外，Activity launch 的暂停交接、或新建空 TaskFragment，都可能让自动放行暂缓。

这一步解释了为什么 **WCT 的逻辑状态和 startT 不会同时生效**：Task 已经换父、Activity 已经 visible-requested，不代表承载动画的 Surface 已经用上新的父关系。WCT 可以触发后续的布局和绘制；但 Surface 效果仍可能先汇集在 S1，等 Core 交付、Shell 接管者 apply startT 之后才进入下游。当然，也不是全部逻辑操作都必须延迟到 startT 才执行。

**第三次：客户端绘制 → SSG/finishDrawing → S1 的成员结果。** ViewRootImpl 的同步结果交到 WindowState 后，还要先由当前 draw sequence 和同步状态判定它是不是属于本轮。客户端 SurfaceSyncGroup 的“ready 且 pending 回调清空”只是本组的汇集条件；它把事务交给 consumer，加入父组时还会交给父 callback——不能一律理解成客户端在本地直接提交了完整的 S1。

父子组转换时，旧 consumer 会收到 null，事务沿父 callback 一路上送。SSG 超时可以先清掉 pending 再 mark ready；而组结束之后才到来的事务，就失去了与原组一起交付的保证。下面是 `SurfaceSyncGroup.addTransaction` 的**原样局部源码**，没有改成业务伪代码：

```java
    public void addTransaction(@NonNull Transaction transaction) {
        synchronized (mLock) {
            // If the caller tries to add a transaction to a completed SSG, just apply the
            // transaction immediately since there's nothing to wait on.
            if (mFinished) {
                Log.w(TAG, "Adding transaction to a completed SurfaceSyncGroup(" + mName + "). "
                        + " Applying immediately");
                transaction.apply();
            } else {
                mTransaction.merge(transaction);
            }
        }
    }
```

因此，即使 T2 已经取消了某个业务 generation，迟到的绘制回调仍可能带着真实的 Surface 操作过来；“旧 SSG 已完成”并不会替业务消掉这些操作。协议轮次、业务 generation 和事务应用责任，要分别核对。

**第四次：SyncGroup → Core → Shell 的交付事务。** 正常 `tryFinish` 先检查 ready、dependencies、root members，再由 `finishNow` 合并 orphan/member transactions。成员 `finishSync` 汇集的是本场所需的同步状态；`waitForSyncTransactionCommit` 则另行登记一份提交等待。引擎给合并事务装上 committed listener 和 watchdog，再调 `onTransactionReady` 把它交出去，同时移除 active sync 和收集超时。到这里，正常的收集屏障已经结束，但**「等待提交」的责任还在**。

commit watchdog 不是把同一个“等绘制”计时器延长了再等：它等的是交出去的事务被采用。超时后，可以拿仍有效的合并事务或新事务补一次 apply/清理；`ran` 保护具体成员的提交收尾，但不能据此把超时触发的通知升级为真实的 SF commit。当前车机代码在这里还有重新评估焦点/输入窗口的补充处理，属于该实现的兜底，不作为所有 Android 设备的承诺。

到这里得到的只是 **S1 的交付资格或兜底结果**。B1 的 GPU acquire fence、目标是否被祖先隐藏、哪块显示真正输出，仍要在内容支线上核实。若不确定卡在这四次交接的哪一步，先查 [11：Transition 三视角](study/11_Android_Transition_应用_Shell_WMS_三视角.html)，再按 [08：RenderThread 一帧](study/08_RenderThread_一帧渲染.html) 和 [09：Layer](study/09_Android_Layer_概念.html) 向下追，不要用一次 `setReady` 覆盖全程。

## 阶段 5：Core 交付的是变化结果

同步结束后，`Transition.onTransactionReady` 把汇集结果保存为 startT，并建立 finishT。Core 在这个方法里进入 PLAYING，然后计算 targets、TransitionInfo 和 roots，把 T1 移入 playing 集合，最后交给 player。

**PLAYING 的含义是“Core 已经离开收集阶段，进入交付/播放阶段”，不保证 Shell 的 Animator 已经开始运行。**

`calculateTargets` 会从参与者中排除不合适的对象，按条件向父容器提升，整理父子变化关系和 Z 顺序。收集到 Activity 和相关容器，不代表给每个容器各做一个动画；动画目标也不等于所有 WindowState。`calculateTransitionInfo` 和 `calculateTransitionRoots` 把目标转成 Change，并按参与显示、共同祖先和参考位置组织 root。

分三层理解：**participants 是收集范围，targets 是有效的视觉变化，roots 是承载动画的临时空间。** 一场 T1 可以有多个 Change，多个 Change 也可以共用一个 root。Root 不是 SF 的全局显示根，也不是每个 Activity 都要新建一个包装 leash。

交付前，`buildFinishTransaction` 已经把结束层级和相关属性写进 finishT；另有 Core cleanup transaction 负责清理兜底。Root 的 Core 本地引用在交付后可以释放。Shell 拿到的是独立引用，不会因为 Core 释放了自己那份就立刻失效。

**原样源码摘录**：`Transition.onTransactionReady` 中目标、track 与 playing 集合的顺序；省略方法其余部分，不是独立可调用代码。

```java
        mTargets = calculateTargets(mParticipants, mChanges);

        // Check whether the participants were animated from back navigation.
        mController.mAtm.mBackNavigationController.onTransactionReady(this, mTargets,
                transaction, mFinishTransaction);
        final TransitionInfo info = calculateTransitionInfo(mType, mFlags, mTargets, transaction);
        info.setDebugId(mSyncId);
        mController.assignTrack(this, info);

        mController.moveToPlaying(this);
```

## 阶段 6：Shell 还要过 track 和 handler 两道关

Shell 的 Binder 入口把工作投递到主执行器。`Transitions.onTransitionReady` 找到 request 阶段登记的 T1，把它移出 pending，保存 info/startT/finishT。`dispatchReady` 把它放进对应 track 的 ready 队列、通知观察者，并处理空 root、不可见动画等旁路。正常路径下，`setupStartState` 补上起止可见性、alpha 等 Surface 操作。

如果这个 track 已经有 active transition，T1 不会因为 Core 已经 PLAYING 就抢着播放。它要由 `processReadyQueue` 按调度协议处理，可能等着，也可能尝试和当前 active 合并。不同 track 能不能并行，取决于 Core 的冲突和独立性判断；“不在同一个 display”也不能当成并行的充分条件。

轮到 T1 后，Shell 设为 active，`playTransition` 先组织动画层级，再优先调用 request 时认领的 handler 的 `startAnimation`；没人接管，就由 `dispatchTransition` 按优先顺序继续问其他 handler。**request 阶段的非 null WCT 和 startAnimation 返回 true，是两个不同阶段的认领。** 默认 handler 只是兜底，不代表“所有 handler 拒绝就自动静默 finish”；如果协议最终没人接管，仍然属于错误。

`DefaultTransitionHandler.startAnimation` 的普通路径是：构建动画、补 startT/finishT，先 `startTransaction.apply()`，再向 animation executor 投递 Animator 启动。之后动画通过 `DefaultSurfaceAnimator.AnimationAdapter.onAnimationUpdate` 持续提交矩阵、alpha 等属性。没有实际动画的分支，也可能先应用 startT，然后立刻回调完成。

**startT 必须由接管者负责应用，finishT 则由 Shell 协调器统一归并应用。** 不要为了“保险”让每个回调都重复提交全部事务，更不能让 handler 提前单独应用 finishT，把临时动画层级拆掉。

::: {.diagram caption="一次独立启动的控制协议与真正播放位置"}
```mermaid
sequenceDiagram
    participant App as 应用端
    participant Core as WM Core
    participant Sync as SyncGroup
    participant Sh as Shell 协调器
    participant H as 当前 handler
    participant SF as SurfaceFlinger
    Core->>Core: 创建 T1、collect 起始状态
    Core->>Sh: requestStartTransition(T1)
    Sh->>Core: startTransition(T1, start WCT)
    Core->>Core: STARTED，继续逻辑变化与收集
    App->>Core: 窗口注册、所需 draw 报告
    Core->>Sync: ready 与同步成员、依赖推进
    Sync->>Core: onTransactionReady(汇集事务)
    Core->>Core: PLAYING、计算 targets/root<br/>准备 startT / finishT
    Core->>Sh: onTransitionReady(T1, info, startT, finishT)
    Sh->>Sh: pending → track ready<br/>等待调度到 active
    Sh->>H: startAnimation(T1)
    H->>SF: apply startT
    H->>H: 启动 Animator<br/>持续提交图层属性事务
    H->>Sh: 主 finish callback
    Sh->>SF: 合成并 apply finishT
    Sh->>Core: finishTransition(T1, 可选 finish WCT)
    Core->>Core: 可见性、延迟移除与资源收尾
    Note over App,SF: 内容生产与 present 持续并行<br/>不是主 finish callback 之后才开始
```
:::

| 检查位置 | 真实方法 | 要回答的因果问题 |
|---|---|---|
| 建立收集范围 | `ActivityStarter.executeRequest`、`Transition.startCollecting`、`Transition.collect` | 变化前状态是否保存？本次是否新建 T1？ |
| request 与 start | `TransitionController.requestStartTransition`、`Transitions.requestStartTransition`、`WindowOrganizerController.startTransition` | Shell 是否登记 token？start WCT 是什么？ |
| 逻辑和绘制准备 | `Transition.applyReady`、`BLASTSyncEngine.SyncGroup.tryFinish` | 卡的是 ready、依赖还是成员同步？ |
| Core 交付 | `Transition.onTransactionReady` | targets/root 和 startT 是否形成？是否走了 timeout？ |
| Shell 调度 | `Transitions.dispatchReady`、`processReadyQueue` | 在哪个 track？前面有没有 active？ |
| 真正接管和播放 | `Transitions.playTransition`、`DefaultTransitionHandler.startAnimation` | 谁接管？谁应用 startT？有没有 Animator？ |
| 协议归稳 | `Transitions.onFinish`、`WindowOrganizerController.finishTransition` | finishT、finish WCT 和 Core cleanup 是否各自执行？ |

→ 一般协议细节沿 [11：启动与入场](study/11_Android_Transition_应用_Shell_WMS_三视角.html#流程-1应用启动请求收集同步与入场) 读；动画“值、载体、节拍”及为何无需应用每帧重画，读 [动画机制全景](android-animation-mechanisms.html#统一心智模型值载体节拍)。

### Shell 的四个位置与两次认领，要按责任读

继续看 T1。request 阶段 Shell 在本地建账，把它放进 `mPendingTransitions`——这只表示在等 Core 交付，不表示在等 Animator 首帧。`onTransitionReady` 的正常路径会把它移出 pending，保存 `mInfo/mStartT/mFinishT`；但如果它正被跨 track 的 sync/sleep 协调挡住，记录会先进入 `mReadyDuringSync`，所以“pending 已移出”也不等于立刻排进普通 track 队首。

`dispatchReady` 取得或创建对应的 track，把 T1 放进 `track.mReadyTransitions` 并通知 observers；随后判断空 root/无可见动画这类旁路，或者补 start state。普通队列里还有前序项时，这里直接返回；`processReadyQueue` 只有在没有 active 的情况下，才会取队首、设置 `mActiveTransition`。有 active 时，它问的是那个 active 的 handler 能不能消费下一场。**track 是调度账本，root 是图层载体——两者既不是同一个对象，数量也不一一相等。**

轮到 T1 时，`playTransition` 先通知 starting observers，再 `setupAnimHierarchy`，然后优先询问 request 时记录的 handler。request 认领只是接受逻辑请求并提供 WCT；真正视觉责任由 `startAnimation` 返回 true 接管。不接管则继续分发其他 handler，不能因为它处理过 request 就认为它必须创建 Animator。

对接管者来说，合约是三项连续责任：先采用交付 startT 所需的初态，再执行实际表现，最后在主线程调用 finish callback。finishT 是 Core 预建、并允许表现层继续补充的归稳事务，最后由协调器归并应用；它不是 handler 手里第二份“可以随时 apply 的 startT”。merge 的合约又不一样：只有接受了合并，才消费入场 startT 并确认 callback；没被确认的下一场，将来仍有独立播放的责任。

还要把 observer 通知和事务回执分开：**`Transitions.onFinish` 先清掉 active 并通知 `onTransitionFinished`，之后才合并并执行 `fullFinish.apply()`。** observer 可以更新自己的跟踪、或触发起始窗兜底；但它收到 finish 的那一刻，连合成 finishT 的提交都未必已经执行，更谈不上 SF 已经 commit/present。所以日志里“observer finished → 另一模块继续”不能用来证明“所有归稳图层已显示”。

最小状态实例是：T1 已 Core PLAYING，Shell 在 track ready；T0 仍 active。T0 的 handler 不确认 merge 时，T1 留在 ready。T0 主 finish 先通知 observer，随后 apply T0 的结束事务并向 Core finish；队列推进后 T1 才 active、组织层级、由接管者 apply 自己的 startT。这条实例无需应用重启，也能解释“Core 已 playing 但新页面暂时未动”。

## Core 与 Shell 的状态要一起看

Core 用的是整型状态常量加 `@IntDef`，不是跨进程共享的 enum。Shell 用的是自己的集合、队列和标记。

| Core 状态 | 它保证的阶段 | Shell 可能处于什么位置 |
|---|---|---|
| PENDING | 对象已创建，尚未进入 collecting/sync set | 还没有对应的最终 ready 数据 |
| COLLECTING | 收集阶段已建立，尚未正式 start | request 可能尚未发送或正在处理 |
| STARTED | 正式 start，但**仍可 collect** | pending，等待 ready 交付 |
| PLAYING | Core 正常交付/播放责任区 | pending、track ready、active，或随后绕过动画 |
| ABORT | Core 收集侧中止 | 不等同于 Shell ready 的 aborted 标记 |
| FINISHED | Core 收尾完成 | 不证明正常 Animator 播放过，也不证明 present |

`Transition.isCollecting` 包含 COLLECTING 和 STARTED。所以看到 STARTED 之后还在 collect，不一定说明状态机错了；看到 PLAYING 而屏幕没动，也不一定说明 SF 卡住了。接着查 Shell 的 track、active、handler 和 startT 应用位置。

# 首帧支线：单独追 B1

## B1 从应用到屏幕

应用 UI 线程更新 View 并录制绘制工作，RenderThread 消费绘制状态，通过 Surface/BLAST 生产和提交 buffer。事务进入 SF 之后，还要满足下游事务条件、buffer acquire fence、图层条件和输出条件。采用事务、latch buffer、参与合成、显示输出、旧 buffer 可复用，这五件事不是同一个动作。

下游的路径是：`SurfaceFlinger.updateLayerSnapshots` → 事务处理与图层状态更新 → `Layer.latchBufferImpl`；CompositionEngine 的输出经 `Output.presentFrameAndReleaseLayers`、`Display.presentFrame`、`HWComposer.presentAndGetReleaseFences` 完成显示提交和 fence 分配。`SurfaceFlinger.onCompositionPresented`、`Layer.onCompositionPresented` 负责相关的呈现统计和回程。这套管线一直在跑，不属于某一个 T1 独占的函数调用。

::: {.diagram caption="内容帧与动画控制相交，但没有 finish 后才 present 的顺序"}
```mermaid
sequenceDiagram
    participant UI as UI / RenderThread
    participant WM as WM 同步
    participant Sh as Shell 动画
    participant SF as SurfaceFlinger
    participant Out as 显示输出
    UI->>UI: 录制、绘制并产生 B1
    UI->>WM: 所需 draw 报告<br/>相应 buffer 操作可进入同步事务
    WM->>Sh: ready 数据与 startT
    Sh->>SF: 应用 startT<br/>建立动画初态
    UI->>SF: 持续提交内容与 fence
    Sh->>SF: 持续提交矩阵 / alpha 等属性
    SF->>SF: 事务条件、acquire fence<br/>latch 与合成
    SF->>Out: present 对应输出
    Out-->>SF: present / release fences
    SF-->>UI: 内容回程与释放通知<br/>仍需按 fence 判断可复用
    Note over Sh,Out: 动画期间就可能发生多次 present<br/>目标可能被 alpha、crop 或遮挡隐藏
    Sh->>SF: 后续提交 finishT
    Sh->>WM: 通知 Core finish
    Note over WM,Out: finish 调用返回不等于<br/>finishT 已 present
```
:::

B1 可以在 T1 动画期间就已经 present，之后被 B2 替换；被丢弃的 buffer 也可能拿到 release，而它从未显示过。所以不要建立“第 N 次 Animator 更新对应应用第 N 个 buffer”这种映射。

→ 完整绘制交接见 [08：一帧全景](study/08_RenderThread_一帧渲染.html#一帧全景)、[提交与回程](study/08_RenderThread_一帧渲染.html#流程-4回程与回收)；图层内容状态见 [09：五个化身](study/09_Android_Layer_概念.html#五个化身的流水线)。进一步读 buffer 数量、VSYNC 与完整 SF 分工，可看 [渲染实现全景](android-rendering-pipeline.html)；该篇源码基线为 **Android 17**，是延伸参考，不将其特定实现拼入本文 Android 16 的调用链。

## 六种“完成”各能证明什么

| 信号或检查点 | 可以证明 | 不应升级成什么 |
|---|---|---|
| add 成功 / 本轮 relayout 返回有效 Surface | add 确认窗口登记；relayout 在实际获得有效 Surface 时确认相应绘制目标 | 仅调用正常返回不保证有内容 Surface，更不证明已经生产 B1 |
| finishDrawing、READY_TO_SHOW、`onFirstWindowDrawn` | 窗口绘制/同步状态推进 | 不证明后续 show 检查全部通过，更不证明 present |
| Core `onTransactionReady` | 同步结果可交付，或已由兜底放行 | 不证明所有目标有新帧、业务内容完整 |
| startT committed | SF 已采用该事务更新，可推进相应提交跟踪门 | 不证明目标像素暴露、动画结束或 buffer 已释放 |
| 对应 completed/present fence | 按具体 API 契约提供呈现统计；有效 fence 已 signal 可提供更强输出证据 | 不自动证明目标层贡献了可见像素、所有显示都完成 |
| Shell finish / finishT apply | 动画控制责任收尾、归稳操作已提交 | 不证明 finishT 已 present、所有 buffer 可复用 |

`WindowState.performShowLocked` 可能先调用 `ActivityRecord.onFirstWindowDrawn`，之后才做其他显示条件检查。把这个回调当成“用户已经看到 B”的起点，就会过早移除遮罩，或者把首帧时间算早。

另一个常见错误，是给事务加一个完成回调，然后把它命名为 `targetVisible`。事务即使已经呈现，目标仍可能因为祖先 alpha=0、crop、遮挡或输出映射而没有可见像素。普通 startT 恰好可能把 opening target 的 alpha 设成 0。多显示场景还要确认统计和 fence 属于哪个输出，不能把 pacesetter display 的 fence 当成所有目标都显示完成的证据。

### 给 B1 关联信号，而不是给 T1 贴一个“首帧完成”

拿一次揭幕实例把信号串起来：业务 generation G1 请求显示 B，ViewRootImpl 产出当前轮的绘制结果；接下来的 GPU 提交与执行、buffer acquire fence、SF 采用事务、completed 统计和 present fence，是一层层逐级增强的证据。注意各层边界：draw 报告不代表 GPU 已执行完；GPU 内容可被消费不代表已经输出；commit 也不表示 opening target 已经从 startT 设置的隐藏初态里露出来。

Core 的 presented helper 同样不能只看名字。`addTransactionPresentedCallback` 用的是 completed listener；要不要继续等 fence，受 `waitForPresentFenceOnDisplaySwitch` 控制；completed API 本身也有 flag 边界——本文未读取设备运行配置。`TRANSACTION_PRESENTED_TIMEOUT` 为 1 秒；下面是 `Transition.waitForPresentFence` 的**原样局部源码**：

```java
            fence.await(TRANSACTION_PRESENTED_TIMEOUT);
        } finally {
            if (Trace.isTagEnabled(TRACE_TAG_WINDOW_MANAGER)) {
                Trace.endSection();
            }

            onPresented.run();

            final long signalTime = fence.getSignalTime();
            if (signalTime == SIGNAL_TIME_PENDING) {
                Slog.e(TAG, "Timeout occurred when waiting for the transaction "
                        + "to be presented");
            }
            fence.close();
        }
```

关键不在于有一个 await，而在于 **finally 会无条件先执行 onPresented，之后才检查 pending 并记录超时**。所以调用方收到通知时，必须分清这是“fence 正常满足”还是“超时后继续”。另外，该路径是在回调内使用并关闭 fence 的；不能由此推出自定义封装可以随意跨回调持有或关闭 `TransactionStats` 的原始对象——所有权与复制方式，要按具体 API 契约另行核对。

若揭幕前发生 T2，业务转入 G2，迟到的 G1 通知仍可能到达。T1/T2 身份只能关联系统协议，不能替代业务 generation 校验；SSG 的迟到 apply 又说明仅忽略一个业务 callback 未必撤销了旧图层事务。应分别判断当前 generation 的内容资格和揭幕后目标输出，再结合 [遮罩与首帧信号](mask-transition-first-frame-signals.html) 的一次性门。成功 fence 也只提供对应呈现证据，不能证明 mask 后面的 target 已贡献可见像素。

## 起始窗的移除门不是呈现门

`StartingWindowController.RemoveStartingObserver` 跟踪的是关联的 **start transaction committed**，再结合 removalInfo、uncertain tracker 等条件，决定什么时候进入 creator 的移除。它既不是统一等 Transition finish，也不是直接等目标 B1 present。至于没有关联 transition、靠 timeout 这类路线，各有各的放行方式。

还有一条明确的 finish 兜底：`RemoveStartingObserver.onTransitionFinished`（包括 aborted）会把关联记录视为已应用，重新尝试移除；没有关联记录时，结束对应的 uncertain tracker。这条分支不要求 committed listener 已经跑过。所以**看到起始窗开始移除，不能反推 committed 回调已到达**，更不能反推目标内容已经显示。

常规移除动画里，`applyStartingWindowAnimation(mainWindow)` 操作的是真实主窗的 leash；copy-to-client 路线里，同一个 helper 的参数是 `mStartingWindow`，操作的是原起始窗。只看 helper 名字不看参数，很容易把两种层级变化画反。

应用 splash 副本 attached 的报告，发生在应用退出 listener 之前。原窗的隐藏/移除，和副本自己的退出动画，是两个生命周期。副本上报的帧提交/attached，也不能升级成 SF present。

→ 详细证据边界见 [12：draw、ready、commit、present](study/12_Android_起始窗_StartingWindow_机制.html#状态观察点drawreadycommitpresent)。

## 揭幕分两步验证

第一步判断“能不能揭幕”：目标 generation 对不对、需要的绘制/事务门是否满足，同时要有取消和超时兜底。第二步验证“揭幕后内容确实出现在目标输出上”。这样就不必先等“被遮住的目标已经可见”再决定揭幕，避免循环等待。

本基线中，ViewRootImpl 的启动跟踪会等待 completed/fence，并记录 `mFirstFramePresentedTimeNs`。但这是这个 Root 的启动跟踪，不是所有 Transition targets 的通用首帧 ACK；相关 API 和行为还受 flag、停止/重启跟踪影响。Core 某些 presented helper 在超时后的 finally 里仍会调用回调。**凡是带 finally、watchdog 或 no-buffer 路线的“完成通知”，都要分清“真满足显示条件”和“为了不卡住而继续”。**

如果用车机遮罩封装或自定义事务封装，至少要明确：generation、目标 layer/buffer、目标 display、信号层级、一次性门、取消路径，以及迟到回调怎么处理。封装内部叫 prime/complete/finally，不代表它就是平台认可的呈现证明。

→ 设计一次性揭幕门读 [首帧专题：四时机信号选择](mask-transition-first-frame-signals.html#四时机信号选择)、[一次性门与迟到事务](mask-transition-first-frame-signals.html#一次性门与迟到事务)。

# 主线二：启动中退出，T2 怎么处理

## 先判断第二次变化落在哪里

用户快速返回、回 Home，或者又打开别的 Activity，首先改变的是逻辑需求：B 可能要 finishing，前一个 Activity 或 Home 要恢复可见。正常退出还涉及 finish/pause/resume 交接。`Activity.finish()` 返回，不代表 B 的窗口已经从所有树里消失。

→ 正常退出的组件协议先读 [11：finish 与 pause 交接](study/11_Android_Transition_应用_Shell_WMS_三视角.html#流程-2应用退出finishpause-交接与关闭动画)、[07：前台交接](study/07_Android_WMS_Task_管理机制.html#流程-2resume-pause-交接)。

接下来看这次变化是归到已有 collector，还是形成了一个独立的 T2。这一步决定了后面有没有第二份 token/info/startT/finishT。

### 路线 A：仍在 Core collecting

T1 即使已经 STARTED，仍然可以继续 collect。新操作如果归属当前 ActionChain/collector，就会继续加入 T1。`requestTransitionIfNeeded` 的 collecting 路线还可以把对应的 ready group 重置为未准备好，防止上一轮的 ready 提前放行新的变化。

这时 T1 的最终结果可能和最初请求不同。比如 B 本来要打开，最后又要关闭。但不会有一个独立 T2 等 Shell 消费，也没有 `mergeAnimation`、`onMerged` 或 T2 finish 回调。**这是 Core 的请求组合/收集合入，不是两个动画合成一个。**

Core 也可能给独立请求排队，或者把已 populated 的 collector 移到 waiting，再开始另一个 collector。这属于收集调度。只凭“同时出现两个 Transition”，判断不了已经发生 Shell merge。

→ 具体分支见 [merge 专题：复用仍在收集的 Transition](android-shell-transition-merge.html#wm-请求组合复用一场仍在收集的-transition)。

### 路线 B：形成独立 T2

T2 有自己的 token 和 Core 对象，也要走完自己的收集和 ready。`assignTrack` 会对照仍在 playing 的 transitions 判断冲突：能独立的变化可以另用 track；和一个 track 冲突的，通常沿用那个 track；涉及多个 track 的冲突，可能带上 FLAG_SYNC，由 Shell 协调清空各 track 后继续。

“有多个 track”不等于任意两场都能并行。是否独立要看实际类型和目标关系。同一个图层的父关系或可见性冲突，换个队列名字也消除不了。

### 路线 C：同 track 请求 merge

T2 到达同 track 的 ready 队首，而 T1 还 active 时，`processReadyQueue` 会调用 **T1 当前 handler** 的 `mergeAnimation`，传入 T2 的 info/startT/finishT 和 T1 的 token。注意，它不会去问 T2 在 request 阶段认领的 handler。

接受与否，看 **merge callback 有没有被调用**，不是看 `return true/false`。真正接管的 handler 要负责消费/应用 T2 的 startT，并确认 merge。之后 Shell 的 `onMerged` 才把 T2 从 ready 队列移出，挂到 T1 的 merged 记录。没确认的话，T2 留在队列里，等 T1 结束后独立播放。

当前 `DefaultTransitionHandler.mergeAnimation` 只结束 T1 现有的 Animator，**不会调用确认 merge 的 callback**。效果是 T1 快进结束、T2 接着独立 dispatch/play。不要把它写成“默认 handler 总能把第二场并进第一场”。

::: {.diagram caption="第二次变化先区分收集合入、独立调度与动画 merge"}
```mermaid
flowchart TB
    REQ[第二次逻辑变化] --> C{是否归属现有<br/>Core collector}
    C -->|是| ONE[仍是 T1<br/>继续 collect、重评 ready]
    C -->|否| TWO[独立 T2<br/>收集、同步、交付]
    TWO --> TRACK{track 是否有 active T1}
    TRACK -->|无| PLAY[独立进入 active 与播放]
    TRACK -->|有| MERGE[T1 当前 handler<br/>收到 mergeAnimation 请求]
    MERGE --> ACK{是否确认 merge callback}
    ACK -->|确认| JOIN[onMerged<br/>T2 挂入 T1 的 merged 记录]
    ACK -->|未确认| QUEUE[T2 留在 ready<br/>等 T1 结束后独立播放]
    DEF[默认 handler<br/>结束 T1 Animator、无确认] -.-> QUEUE
    JOIN --> END[T1 收尾时合成剩余事务<br/>分别通知 Core finish T1、T2]
    ONE -.-> NO[没有第二份 token<br/>没有 Shell onMerged]
```
:::

| 路线检查点 | 真实方法 | 不可跳过的判断 |
|---|---|---|
| Core 同场合入 | `TransitionController.requestTransitionIfNeeded` | 第二次变化是否真的新建独立 token？ready 是否重评？ |
| Core 收集排队 | `TransitionController.startCollectOrQueue` | 是 waiting collector，还是已交付的动画队列？ |
| track 选择 | `TransitionController.assignTrack` | 与几个 playing track 冲突？有没有 FLAG_SYNC？ |
| merge 请求 | `Transitions.processReadyQueue`、`TransitionHandler.mergeAnimation` | 接收者是哪个 active handler？ |
| 接受与 consumed | `Transitions.onMerged`、`TransitionHandler.onTransitionConsumed` | callback 是否确认？原 handler 是否放弃将来播放？ |
| 默认快进 | `DefaultTransitionHandler.mergeAnimation` | 是否只结束 T1，而未确认接受 T2？ |
| 最终收尾 | `Transitions.onFinish` | merged 的剩余 startT/finishT 和各 token 是否保留？ |

## 被消费不等于 Core 已结束 T2

接受 merge 后，如果 T2 原来有 request handler 且没 aborted，Shell 会通知它 `onTransitionConsumed(T2, false, finishT)`。含义是：这场不会再单独交给你播放，请清掉对应的等待和资源责任。它不表示所有窗口已经退出，也不表示 Core token 已经结束。

T2 仍然保留自己的 Core Transition 和 token。T1 finish 时，Shell 合成主 finishT、各 merged 的剩余 startT 和 finishT，再分别通知 Core finish。已经应用并清空的 startT，到这时应该是空操作；把没应用的剩余部分留下来，是为了避免走旁路时丢掉真实的图层变化。

不要把 merge callback 的 WCT 当成 T2 的 Core finish WCT：当前 `processReadyQueue` 的 merge lambda 并不使用这个 WCT。主 finish callback 的 WCT 交给 T1，merged T2 调 Core finish 时传 null。远端 handler 的 start 完成和 merge 完成，也不保证以同样方式合入返回的 Surface 事务，不能凭一个回调类名推广整套语义。

→ 逐分支深入 [merge 专题：两个对象仍有各自身份](android-shell-transition-merge.html#shell-动画-merge两个对象仍有各自身份)。

# reparent 支线：改的是哪棵树

## 动画为什么要临时父节点

B 最终属于某个 Task 或容器。但入场时可能需要让一组目标一起运动、调整 Z 或共享坐标空间。如果直接反复改业务容器的逻辑位置，布局、焦点、窗口配置和内容生产都会被牵连。

Surface 图层树允许把动画目标临时挂到 root/leash 下，用这个空间的属性完成视觉运动。原窗口可以继续提交内容，View 树和 Activity 的逻辑归属不必跟着每帧换父。

Shell 的 `setupAnimHierarchy` 会显示相应的 root，把需要独立组织、且没有 Change parent 的目标 reparent 到对应 root，再用 startAbsBounds 和 root offset 调整局部位置。**不是所有 Change 都直接挂 root，也不是每个 leash 都在这里新建。** 有些 target 由变化父层承载运动；DisplayContent、fixed rotation 等还有特殊图层入口。

**原样源码摘录**：`Transitions.setupAnimHierarchy` 的一段。条件变量在方法前文计算，片段不是应用 SDK 示例。

```java
            if (!hasParent) {
                t.reparent(leash, root.getLeash());
                t.setPosition(leash,
                        change.getStartAbsBounds().left - root.getOffset().x,
                        change.getStartAbsBounds().top - root.getOffset().y);
            }
```

## finishT 回到的是逻辑结束父，不是旧父

Core 在交付阶段的 `buildFinishTransaction` 用 `getOrigParentSurface(target)` 取得**当时逻辑结束层级里的父 Surface**，写进 finishT，同时恢复 layer/几何/alpha，并安排 root 脱离图层树。它不是「把 collect 之前的旧父缓存下来、再机械恢复」，也不是正常 finish 时无条件重新读取最新的父。

**原样源码摘录**：`Transition.buildFinishTransaction`。

```java
            final SurfaceControl targetLeash = getLeashSurface(target, null /* t */);
            final SurfaceControl origParent = getOrigParentSurface(target);
            // Ensure surfaceControls are re-parented back into the hierarchy.
            t.reparent(targetLeash, origParent);
            t.setLayer(targetLeash, target.getLastLayer());
```

这个区别在 T2 或 Task 迁移时很重要。正常结束用的是提前构建、之后可被 Shell/handler 补充或覆盖的 finishT，不能让一份旧动画的尾部把新逻辑状态拉回去。Core 收尾时还会根据当前 visible-requested 等状态，避免提前隐藏后续转场还要用的窗口。失败清理里的 `cleanUpOnFailure` 会另外补父关系修正，那是故障兜底，不能套成正常 finish 每次都要重建全部事务。

::: {.diagram caption="动画父与逻辑结束父是不同的关系"}
```mermaid
flowchart TB
    subgraph LOG[WM 逻辑层级]
        LP[逻辑容器父] --> LT[目标容器]
        LT --> LW[窗口及内容关联]
    end
    subgraph ANIM[动画期间的 SF 组织]
        AP[共同祖先图层] --> AR[临时 transition root]
        AR --> AL[独立目标 leash]
        AL --> AC[持续提交的内容]
    end
    subgraph END[结束图层层级]
        EP[交付构建时逻辑结束父<br/>finishT 可继续补充] --> EL[目标 leash]
        EL --> EC[窗口内容]
        ER[临时 root<br/>脱离 hierarchy 并释放引用]
    end
    LT -.->|映射而非迁移 View / Activity| AL
    AL -.->|finishT reparent 与归位| EL
    AR -.->|结束清理| ER
```
:::

### 同一 target：初态、动画父与结束父怎样衔接

设 B 最后以 Task K 为有效 target，K 当前逻辑结束父的 Surface 为 P1，Core 为此次换场组织的 root 为 R1。这是用于读源码的状态实例，不意味着每次启动都以 Task 为 target，也不意味着每个 target 都新建包装 leash。

**Core 先确定可操作对象。** `getLeashSurface(K, startT)` 普通情况下使用容器已有 Surface；DisplayContent 和 fixed rotation 有特殊入口。`calculateTransitionRoots` 创建 R1、写入 root layer，并把 root/offset 交进 TransitionInfo。Shell 收到的不是“需要自己发明父关系的一堆窗口”，而是 Core 已解析的 targets、Change parent 和 root 坐标信息。

**Shell 再建立动画空间。** `setupAnimHierarchy` 先 show roots；对 independent 且没有 Change parent 的 K，把 K 的 leash reparent 到 R1，并写入相对 root offset 的起始位置。若 Change 已声明变化父，K 可由父变化承载运动，不再统一强挂 R1。handler 后续补充并 apply 的仍是这份 startT，因此父关系、局部坐标、layer 与动画初态可以随一次采用一起进入下游，不必先直接改父、下一拍才修坐标。

**结束关系在播放前就写好。** `buildFinishTransaction` 调用 `getOrigParentSurface(K)`，普通容器取得的是其当时逻辑父的 Surface P1，写进 finishT，配合 layer/几何等归稳值。播放时 K 可临时挂 R1，结束时则按已构建的 finishT 回 P1。这里的“orig”不是随意缓存任意旧物理父；也不是 handler finish 时重新查询所有父关系。父关系后来再变，要通过相应事务与协议接续。

这也是预建父级的含义：承载最终稳定层级的父 Surface 必须在这段协议需要它时有有效身份和生命周期。业务临时加一个与 WindowContainer 逻辑父无关的 wrapper，并不会自动改变 `getOrigParentSurface` 的结果。若 wrapper 只存在于动画期间，结束事务、merge 接续和清理必须能解释它何时脱离、谁仍持有子层；本文不把厂商封装的“预建 parent”接口推定成通用平台保证。圆角与 crop 又是这个目标及祖先上的视觉约束，可沿 [06：圆角实现链路](study/06_Android_setCornerRadius_圆角实现链路.html) 核对；不能从 reparent 成功推定所有裁剪效果已经正确。

再加入 T2：它把 K 的逻辑结束关系推进到 P2，并形成自己的 startT2/finishT2。若 T1 的 active handler 确认 merge，Shell 不会就地删除 T2 的事务和 token；T1 主 finish 以主 finishT 为基础，依序合入 merged 的剩余 startT2 和 finishT2，再 apply。已被接管者应用而清空的 startT2 应是空操作；未被消费的剩余状态则仍不能丢。不同事务对同一目标同一属性的写入顺序因此是归稳协议的一部分，不能把整个 T2 清掉只保留 T1 的旧结束父。

Surface 归并之后，Shell 仍分别通知 Core finish T1 和 T2；视觉共同收尾不等于两个 Core 对象融合成一个。若没有确认 merge，则这个实例不成立：T2 继续排队、随后独立接管和归稳。默认 handler 结束旧 Animator 但不确认 merge 的路线，应按后一条读，不能画成 T1 已替 T2 应用了全部状态。

## 与 SCVH、TaskView、WCT 的区别

这几个场景都用到 SF 换父这个原语，但协议不同。

- **Shell Transition**：为本次视觉组织临时层级，结束时按 finishT 归稳。通常不靠每帧改 Task 逻辑树。
- **SCVH 嵌入**：SurfacePackage 根挂到接收端 SurfaceView 的内容父层。远端 View 树和输入协作另有协议，不是调一次 reparent 就完了。
- **TaskView**：task leash 可以挂到 SurfaceView 外层的 SurfaceControl。Task 的组织、可见性、输入，由 TaskView 自己协调，和 SCVH 不是同一条父边。
- **WCT 逻辑 reparent**：改的是 WindowContainer 的逻辑关系。显示层级还要处理 active leash、organizer 和其他时序例外，和 `SurfaceControl.Transaction.reparent` 不能互换。

临时 root 的 `reparent(null)`、客户端 `release()`、服务端图层最终销毁，是三个边界。显式无父，不代表它会自动变成 SF 显示根；换父也不会复制图层和内容。释放一份控制引用，不会终止其他持有者的有效引用。

→ 原语与典型场景读 [13：Transaction 改图层树](study/13_Android_窗口与图层_reparent_场景与原理.html#流程-1transaction-怎样改变-sf-图层树)、[临时 root](study/13_Android_窗口与图层_reparent_场景与原理.html#shell-transition-临时-root)、[WCT 逻辑 reparent](study/13_Android_窗口与图层_reparent_场景与原理.html#流程-5wct-的逻辑-reparent-怎样关联显示层级)。SCVH 的远端 View、焦点与 BACK 可继续读 [SCVH 实现原理](surface-control-view-host.html)；该专篇基线为 **Android 17**，接口与输入协议需按版本对照，不能把宿主换父等同于本文普通 Transition。

# 收尾：动画结束后怎样回到稳定状态

## 正常结束的六步

handler 的主 finish callback 表示它负责的动画工作结束。之后 Shell 的 `Transitions.onFinish` 做协调收尾：

1. 校验当前 active，清掉 track 的 active 引用，通知观察者。
2. 合成主 finishT 和 merged 的剩余 startT/finishT。
3. **先 apply 合成的 Surface finish 事务。**
4. 释放主 TransitionInfo 的 Surface 引用，再通知 organizer/Core finish 主 T1，并把主 finish WCT 传过去。
5. 对每个 merged T2，分别通知 Core finish（WCT 传 null），再释放这个 T2 的 Surface 引用、清 bookkeeping。
6. 继续处理 ready 队列。

主场顺序是“apply → release 主引用 → 通知 Core”；merged 顺序是“通知 Core → release 这个 merged 的引用”。不要压成“全部 Surface 释放完才通知 Core”。也不要把 `apply()` 理解成等 SF commit/present 返回后才继续。

**原样源码摘录**：`Transitions.onFinish` 的主场顺序。

```java
        if (fullFinish != null) {
            fullFinish.apply();
        }
        // Now perform all the finish callbacks (starting with the playing one and then all the
        // transitions merged into it).
        releaseSurfaces(active.mInfo);
        mOrganizer.finishTransition(active.mToken, wct);
```

Core 的 `WindowOrganizerController.finishTransition` 先在 finishing ActionChain 里应用需要的 finish WCT，再调用 `TransitionController.finishTransition` 移出 playing 集合，进入 `Transition.finishTransition`。后者关闭 Core 保留的事务副本、应用 cleanup，结合结束预期和当前 visible-requested 处理可见性、延迟移除、截图/IME 等，最终进入 FINISHED。

::: {.diagram caption="主场与 merged 场分别归账，显示回执在另一条支线"}
```mermaid
sequenceDiagram
    participant H as T1 handler
    participant Sh as Shell 协调器
    participant SF as SurfaceFlinger
    participant Org as WindowOrganizerController
    participant Core as Transition / Controller
    H->>Sh: finish callback(T1, 可选 WCT)
    Sh->>Sh: 合成主 finishT<br/>与 merged 剩余 startT / finishT
    Sh->>SF: fullFinish.apply()
    Sh->>Sh: release T1 的 Surface 引用
    Sh->>Org: finishTransition(T1, WCT)
    Org->>Org: 先应用有需要的 finish WCT
    Org->>Core: finish T1、可见性与 cleanup
    loop 每个已接受的 merged T2
        Sh->>Org: finishTransition(T2, null)
        Org->>Core: 独立 finish T2
        Sh->>Sh: release T2 引用、清 bookkeeping
    end
    Sh->>Sh: 推进 ready 队列
    Note over SF,Core: apply 与 Core finish 不等待<br/>目标输出的 commit / present / release 全部完成
```
:::

→ 与真实窗口退出对应的三个边界，读 [10：remove、本地 detach、最终撤账](study/10_Android_窗口对象映射_ViewRootImpl_WindowState.html#remove请求本地detach服务端最终撤账是三个边界)；完整视觉归稳见 [11：动画收尾](study/11_Android_Transition_应用_Shell_WMS_三视角.html#流程-3视觉结束怎样回到稳定状态)。

## 失败、超时、死亡各走各的路

| 发生在哪一层 | 当前源码路线 | 诊断边界 |
|---|---|---|
| Core 尚未收集或仍 COLLECTING/STARTED 时 abort | `Transition.abort`：PENDING 直接进入 ABORT，此时尚无 SyncGroup；COLLECTING/STARTED 则经同步侧 finishNow，进入 `onTransactionReady` 的 ABORT 分支恢复/整理参与者状态并清理，不向 Shell 交付动画 ready | 不等同于 Shell consumed；PLAYING 后调用这条 abort 并不合法 |
| Shell ready 时空 root 等旁路 | `Transitions.onAbort` 标记 aborted、通知原 handler consumed(true)，保留队列顺序；无 active 时应用 startT 并 onFinish，有 active 时可挂入其 merged 收尾 | 不是 Core 状态被改成 ABORT，也不是丢弃真实状态事务 |
| 收集/绘制 sync 超时 | `BLASTSyncEngine.SyncGroup.onTimeout` 强制 finishNow，仍可能 PLAYING、交付并播放 | 超时放行不证明窗口正常同步完成；不是必定 abort |
| sync transaction commit 超时 | 独立的 commit watchdog 释放相应提交等待/清理责任 | 不直接意味着动画 finish，也不等于显示 present |
| request IPC 失败 | Core request 路线捕获异常后可直接 `transition.start` | 不应描述为立即 abort 或 finish |
| ready 交付失败、player 无效/禁用 | `postCleanupOnFailure`、`cleanUpOnFailure` 应用保留事务并通过 Core finish 清理 | 不能等一个永远到不了的 Shell callback |
| Shell player 死亡 | player death/unregister、`flushRunningTransitions` 对 playing、waiting、collecting、queued 分别清理 | 各阶段处理不同，不是一个统一 finish token 循环 |
| Remote 动画失败或死亡 | `RemoteTransitionHandler` 按 start/merge 位置处理；start 失败可 apply startT 并 finish，merge 失败不确认接受 | merge IPC 发出不等于 merged，更不等于 consumed |

本基线中，普通启动收集 sync 的超时是 5000ms，CHANGE 是 2000ms。这是对应同步组的静态配置，不是“每次应用启动的总时长上限”。Shell `finishForSync` 的 SLEEP/sync 强制快进和 120ms allowance，也是专门协议，不是所有普通动画共享的超时。运行设备的 flag、handler 和厂商策略仍需实机确认。

### 七条归稳路线：把事务和引用责任走到出口

**1．正常退出不是跳过动画清账。** B 的 finish/pause 与前台恢复先改变逻辑需求，关闭转场再协调视觉退出。Shell 主 finish 先通知 observers，合成并 apply fullFinish，释放主 info 的 Surface 引用、finish Core T1；merged 项再各自 finish Core 并释放各自引用。Core `finishTransition` 明确 close 本地保留的 start/finish transaction 副本，并应用 cleanup，再按当前可见性需求处理延迟移除。这里的 close、Surface release 和客户端窗口 detach 不是同一个动作。

**2．Core abort 走收集侧出口。** PENDING 尚无 S1，可直接标 ABORT；COLLECTING/STARTED 则 abort 同步组，通过汇集结果进入 `onTransactionReady` 的 ABORT 分支。Core 恢复参与者 Surface 可见性，把结果合入 display pending transaction、安排遍历，并执行内部清理；不会把它当正常动画 ready 交给 Shell。不能把 PLAYING 的故障也塞回这条 abort 路径。

**3．Shell 空 root/无可见动画仍保留事务。** 空 root 判断含 Keyguard 等特例，不是每次 root 数为零都可无条件忽略协议。普通旁路标记 Shell aborted 并通知原 handler consumed；无 active 时应用 startT，再进入 onFinish，有 active 时可挂入 merged 随主场归稳。普通 handler 的“没有 Animator、直接 finish”是另一条路线：先执行必要 startT 再回调，不等于所有窗口没有变化。

**4．sync timeout 的出口还是交付。** ready、成员或 dependencies 未满足时，SyncGroup 超时强制 finishNow、解除相应依赖并交出汇集事务。T1 仍可能正常进入 PLAYING，再在 Shell 调度/播放/结束；它没有因此得到一份“B1 已正常同步”的证书，也不必自动 Core abort。

**5．commit watchdog 解开提交等待，不替动画 finish。** 它是在汇集事务交出后等待 committed 的另一项责任。超时通知相关处理、补 apply/成员清理，真实 committed 回调随后也可能到达。StartingWindow 自己的 committed tracker、uncertain timeout 和 finish(aborted) 兜底又在别的账页；`executeRemovalIfPossible` 仍要求已收到 removalInfo，并满足关联事务/uncertain 条件。看到起始窗移除或成员等待解除，都不能倒推正常 commit/present 已发生。

**6．ready 交付失败由 Core 保留副本收尾。** `postCleanupOnFailure` 在服务端 handler/锁协议中调用 `cleanUpOnFailure`，只处理已进入播放责任区的对象。它应用仍保留的 startT、修正并应用 finishT，再通过 Core finish 关闭副本和执行 cleanup。故障期间 organizer 可能迁移父 Surface，因而此故障路线会重新取得父面补 reparent；这不是正常 finish 每次重查父面的规则。当前实现还跳过无效目标/父 Surface，属于具体故障防护。

**7．active player 死亡按集合分流。** death recipient 进入 `unregisterTransitionPlayer`；非 active player 被移除不必 flush。active player 移除时，`flushRunningTransitions` 临时清掉 player 集合防止新的开始/入队，playing 逐个 `cleanUpOnFailure`，waiting 和 collecting 走 abort，queued 的 Transition 与 legacy sync 也分别 abort，然后恢复剩余 player 栈。若 T1/T2 已在 Core playing，即使 Shell 曾把 T2 记为 merged，Core 仍逐对象清理，而不是等已死亡进程再发一遍主/merge callback。

所有路线共用的检查原则是：**事务 apply 不等于 close，引用 release 不等于图层已物理销毁，root 脱离不等于 buffer 已可复用。** Core 交付后释放自己创建的动画 Surface 引用；Shell 正常收尾释放收到的主/merged info 引用；故障时则依靠仍保留的事务和 Core cleanup 把临时层级拆回稳定结构。不能用“释放了 root”抹掉其他仍有效引用、窗口输入连接和下游 fence 的责任。

若卡住的其实是应用进程死亡、后台冻结或 ANR，而非某个 transition callback，先沿 [Process / ANR / Watchdog](android-process-memory-anr-watchdog.html) 和 [应用组件恢复](android-ams-components-recovery.html) 区分处理源，再回到这里检查 T1 的残留对象；不要靠扩大动画 timeout 替代进程、输入或内容生产诊断。以上仅扩展已核对的归稳分支，远端专用 handler、运行时 flags 与厂商封装的细节仍需按各自协议核实。

## 生命周期、线程与性能

Core 对象从收集、同步、交付一直活到 finish/abort，核心容器状态在 WM 的锁和遍历协议下修改。跨进程依赖不能理解成一条同步持锁的调用栈，尤其在等绘制或等远端回调时。Shell 的 Binder 回调投递到主执行器，request/ready/队列/merge/finish 的 bookkeeping 在协调线程推进；普通 Animator 跑在 animation executor。应用 UI/RT 和 SF 合成输出又各有线程和节拍。

性能上要分清“等待”和“执行”。收集慢、同步慢、Shell 排队慢、handler 动画本身长、应用绘制慢、SF fence/合成慢，是不同的瓶颈。统一调大一个 timeout，既不会减少 RT 绘制，也解决不了错误父层或迟到事务覆盖新状态的问题。

清理时要跟踪：Core token、Shell bookkeeping、临时 root/leash 引用、提前构建的事务、应用窗口与输入连接，以及业务侧的揭幕门。它们不在同一时刻销毁。对 buffer 更不能从“动画对象已释放”推出“GPU/HWC 已经不再读，可以立刻复用”。

# 这套知识怎么用

## 设计取舍与 API 边界

| 设计选择 | 可以不用它时的替代 | 为什么这里采用它，代价是什么 |
|---|---|---|
| Core 与 Shell 分工 | WMS 内部独占全部动画实现 | 逻辑真相与表现策略分开，更便于不同场景；代价是跨进程身份、事务和故障协议 |
| 先收集起始态，再形成变化结果 | 只检查变化后当前状态 | 可推导 opening/closing/changing；代价是必须正确收集、维护 readiness |
| 临时合成层级动画 | 应用每帧布局或直接移动 Task 逻辑父 | 内容与视觉运动解耦；代价是结束归位、输入/坐标及并发冲突需要协调 |
| 分 track 串行/并行与可选 merge | 全局只允许一场，或任意并行 | 避免不必要串行又限制冲突；代价是多个阶段与事务归属更复杂 |
| 超时/死亡回退 | 永久等待所有正常回调 | 避免系统卡住；代价是“回调执行”不再足以证明正常画完或显示成功 |

| API 或协议 | 谁可以正常使用 | 应怎样理解 |
|---|---|---|
| `Activity.startActivity`、`Activity.finish` | 普通应用 | 发起逻辑操作，系统决定是否、如何产生全局转场 |
| View 属性动画、应用内内容 transition | 普通应用 | 改自己的 UI，不能替代 Task/窗口换场协议 |
| Shell `startAnimation`、`mergeAnimation`、finish callback | Shell handler 实现者 | 内部接管与责任转移协议，不是普通应用任意注册的全局动画钩子 |
| WCT / WindowOrganizer 协议 | 对应的系统/受授权组织者 | 改逻辑容器并参与转场，不等于提交 SF 属性事务 |
| SurfaceControl 属性事务 | 有相应访问权和正确句柄的使用者 | 操作图层，不自动迁移 Activity、输入或 View 逻辑树 |
| SplashScreen 退出 listener | 普通应用的对应启动路线 | 管应用接管的 splash 副本；不直接结束整个系统 Transition |

### 最小示例：打开 B 再关闭

下面只是**普通应用教学示例**，用来触发可观察的打开/退出操作。它没有直接调用 Shell 内部 API，也不保证一定冷启动、一定创建 StartingWindow 或一定用某个 handler。两个类放在各自的同名 Java 文件里，并在 Manifest 中声明。示例没有在设备上编译运行。

`EntryActivity.java`：

```java
import android.app.Activity;
import android.content.Intent;
import android.os.Bundle;
import android.widget.Button;

public final class EntryActivity extends Activity {
    @Override public void onCreate(Bundle state) {
        super.onCreate(state);
        Button open = new Button(this);
        open.setText("打开 B");
        open.setOnClickListener(v ->
                startActivity(new Intent(this, TargetActivity.class)));
        setContentView(open);
    }
}
```

`TargetActivity.java`：

```java
import android.app.Activity;
import android.os.Bundle;
import android.widget.Button;

public final class TargetActivity extends Activity {
    @Override public void onCreate(Bundle state) {
        super.onCreate(state);
        Button close = new Button(this);
        close.setText("结束 B");
        close.setOnClickListener(v -> finish());
        setContentView(close);
    }
}
```

同一个应用里的两个 Activity 足以展示协议边界，但它不是前文两个应用进程的完整冷启动实例。不要用闪退、杀进程或清数据来制造 T2，那样测到的是另一套恢复/死亡路径。

## 适用场景与真实入口

| 问题 | 真实入口/使用者 | 本文能够帮助定位什么 |
|---|---|---|
| 普通 Activity 打开、前移、切换 | `ActivityStarter.executeRequest`、`startActivityUnchecked` | collect/request/start 先后，Task 与动画目标的区别 |
| 普通默认入场/退场动画 | `DefaultTransitionHandler.startAnimation` | startT 应用与 Animator 启动、无动画完成 |
| 播放中第二次变化 | `Transitions.processReadyQueue`、`DefaultTransitionHandler.mergeAnimation` | merge 请求、确认接受与默认快进的区别 |
| 临时层级或结束后错位 | `Transitions.setupAnimHierarchy`、`Transition.buildFinishTransaction` | 当前动画父、逻辑结束父与事务覆盖 |
| 起始窗提前移除或残留 | `StartingWindowController.RemoveStartingObserver`、`ActivityRecord.onFirstWindowDrawn` | draw 与 commit 门、原始窗与副本生命周期 |
| 遮罩揭幕后空白或显示旧内容 | `ViewRootImpl` 绘制/同步及 SF buffer 路线 | 信号层级、generation、fence、遮挡和超时兜底 |

换个场景就要换机制：

- 按钮淡入，用 View 属性动画，不要引入全局 Task Transition。
- 应用内共享元素，先查应用内/Activity 相关 API 的具体支持范围，不要直接等同于 Shell target 的细节。
- SCVH/TaskView 嵌入，先解决宿主、图层和输入协议。
- 业务加载完整性，用业务 generation/data-ready 信号，再和绘制呈现门组合。不要把 WM ready 改名成 data-ready。

# 排查：先找身份，再找边界

## 先对齐 T1、窗口和内容帧

先确认这场是 Core 发起还是 Shell 发起、当前是否启用这条 Transition 路线。然后把 request token、Core sync/debug id、Shell track 和 active handler 对齐。sync/debug id 只是辅助关联信息，不能替代所有 Binder token。接着映射到 Task/Activity、W、target leash/root，最后在需要首帧结论时，关联 B1/帧号、业务 generation 和目标输出。

只按时间戳附近的一行 `ready` 或 `finish` 找原因，很容易把 T1 的结束和 T2 的开始拼在一起。也不要因为日志里出现了某个类名，就推断运行时的 flag、handler 和 buffer sync 模式与静态默认一致。

## 现象与检查点

| 现象 | 先检查哪里 | 不要先得出什么结论 |
|---|---|---|
| 启动请求后没有动画 | 是否产生有效变化、Core 是否 abort、targets/root 是否为空、handler 是否选择无动画 | 不先判定应用首帧失败 |
| Core PLAYING 但画面没动 | Shell token 是否 ready、track 前面有无 active、handler 是否接管、startT 是否应用 | 不先判定状态机“已经播放却卡住” |
| 长时间等待 ready | ReadyCondition/display group、defer、同步依赖、成员窗口和 draw seq | 不把 ready 当一次全局布尔赋值 |
| StartingWindow 已删但内容空白 | 哪条移除门、startT commit 与目标 present 是否区分、目标是否 alpha/crop/遮挡 | 不认为原窗移除就是业务首帧成功 |
| 快速退出后下一场不动 | 第二个 token 是否存在、merge 是否真正确认、默认快进是否完成、队列和 finish callback 是否推进 | 不认为发出 merge 请求就可删除 T2 |
| 动画后错位/消失 | finishT 中父关系、矩阵、crop、layer、alpha，后续变化是否被旧事务覆盖 | 不先把 reparent 解释为 buffer 丢失 |
| 动画正常结束但窗口仍登记 | 客户端 detach、服务端延迟移除、后续可见性需求、Core cleanup | 不把 Shell finish 当 WMS 立即 remove |
| 回调说首帧到了但看到旧页面 | 回调层级、generation/帧号、finally/timeout 分支、目标输出、祖先遮挡 | 不把函数名当显示证明 |

推荐的排查顺序：**逻辑需求 → Core 身份与收集 → ready/sync → targets/root → Shell 调度/接管 → startT/帧事务 → 目标内容与输出 → finish/归位/释放。** 某一阶段的证据够了就往下走，不必反复在整套源码里搜“Transition”。

# 自测：六个问题

## Q1 · L1：B 已经 onResume，说明 T1 正在播放吗？

<details>
<summary>参考思路</summary>

不说明。Activity 生命周期、主窗口注册、draw、Core 状态、Shell track/handler、SF present 是不同协议。要分别查：B 有没有 W 和绘制目标，T1 是否已交付，Shell 是否 active，谁应用了 startT。即使 Core 已经 PLAYING，Shell 仍可能排队，也可能随后绕过动画。

</details>

## Q2 · L2：看到 BLASTSyncEngine，就一定在等 B 的新 buffer 吗？

<details>
<summary>参考思路</summary>

不一定。先确认 SYNC_METHOD 的运行配置，再看当前成员要求、绘制轮次、可见/覆盖条件，以及 no-buffer/超时路线。静态默认 false 对应 METHOD_NONE；类名不能替代模式证据。StartingWindow 提前 ready 或已有绘制内容，也说明“每场必等主窗新 B1”不成立。

</details>

## Q3 · L3：如果去掉 finishT 的 reparent，动画结束还算完成吗？

<details>
<summary>参考思路</summary>

Animator 停止只是数值更新结束。`Transitions.setupAnimHierarchy` 建立的临时父关系，必须由 `Transition.buildFinishTransaction` 这类结束操作恢复到逻辑结束层级，再由 `Transitions.onFinish` 提交。去掉恢复，可能留下错误的坐标、Z 或父关系；root 随后脱离时，内容还可能一起离开有效图层树。Core cleanup/故障兜底不能替代正常结束协议。

</details>

## Q4 · L4：T2 的 merge 请求发出后，能马上删掉它的 token 吗？

<details>
<summary>参考思路</summary>

不能。没确认 callback 时，T2 还在 ready 队列，默认 handler 可能只快进 T1。确认之后，它也只是加入 T1 的 merged bookkeeping，保留独立的 Core token 和剩余事务，直到 T1 收尾才分别 finish。consumed 通知只是取消原 handler 的播放期待，不等于 Core finish，更不等于图层已经 present。

</details>

## Q5 · L5：SCVH、TaskView 和 Transition 都用 reparent，能共用一套结束逻辑吗？

<details>
<summary>参考思路</summary>

只能共用对原语的理解，协议不能无条件共用。SCVH 接收的是 SurfacePackage 根，还要配宿主输入协作；TaskView 有 task organizer、可见性和外层 SurfaceView 父边；Transition 是临时动画组织加逻辑结束层级归稳。共同的 SF 换父，不会自动迁移 View、Activity 或输入焦点，父句柄和生命周期也不保证一致。

</details>

## Q6 · L6：有人说“finish 回调到了，首帧一定已经显示”，怎么反驳？

<details>
<summary>参考思路</summary>

先问是哪个 finish：应用 draw finish、sync finishNow、handler finish、Core FINISHED，还是 buffer release？正常 Shell `onFinish` 是 apply finishT 后通知 Core，不等输出 present。无动画、空 root、超时和死亡回退也能推进收尾。即使有对应的 present fence，还要关联目标 layer/buffer、generation、输出显示和可见性；目标 alpha=0 或被遮挡时，证明不了用户看见。反过来，应用内容可能在动画期间就 present 过多次，根本不用等控制链 finish。

</details>

## 思想实验：慢 B 与快速返回

假设 B 的内容生产很慢（不要真的阻塞主线程去制造 ANR），考虑三个时刻用户返回：

1. T1 还在 collecting。
2. T1 已交付，但 Shell 在排队。
3. T1 已经 active。

分别推演：会不会形成 T2？哪个 ready 条件要重评？起始窗参不参与放行？默认 handler 会不会确认 merge？迟到的 B1 还符不符合当前 draw seq 和业务 generation？最后是谁提交结束父关系，谁分别 finish 各个 token？

答不上来就回到对应阶段，不要用“反正会 merge”盖过三个完全不同的时序。

# 知识地图

> **一句话：Core 决定并同步换场的事实，Shell 编排图层运动和收尾，应用持续生产内容，SF 负责采用、合成和呈现。T1 控制完成，不代表 B1 已经显示。**

三个要点：

1. **两套状态、两棵相关树、一条内容支线。** Core 和 Shell 状态不同，逻辑 reparent 和图层 reparent 不同，内容帧不由动画 finish 产生。
2. **每次说“完成”，都带上身份和证据层。** token、窗口/目标、buffer/generation、输出显示，一个都不能省。
3. **并发和收尾是协议主体。** collect 合入、track 排队、merge 接受、finishT、finish WCT、引用释放，各有各的责任。

| 想继续回答的问题 | 去哪个既有专题 |
|---|---|
| 应用与进程究竟怎样启动、Activity 怎样调度？ | [04：应用启动全流程](study/04_Android_应用启动全流程.html) |
| Activity 为什么落在这个 Task、前台怎样交接？ | [07：WMS Task 管理](study/07_Android_WMS_Task_管理机制.html) |
| 客户端与服务端窗口对象、token、Surface 怎样对应？ | [10：窗口对象映射](study/10_Android_窗口对象映射_ViewRootImpl_WindowState.html) |
| 普通启动/退出协议和事务怎样逐段执行？ | [11：Transition 三视角](study/11_Android_Transition_应用_Shell_WMS_三视角.html) |
| Splash/snapshot 怎样创建、提前放行、移除和接管？ | [12：StartingWindow](study/12_Android_起始窗_StartingWindow_机制.html) |
| 一份内容 buffer 怎样由 UI/RT 进入 SF，再回程？ | [08：RenderThread 一帧](study/08_RenderThread_一帧渲染.html) |
| SurfaceControl、Layer、快照和内容槽是什么关系？ | [09：Layer 概念](study/09_Android_Layer_概念.html) |
| 动画数值、节拍与载体有哪些体系？ | [Android 动画机制全景](android-animation-mechanisms.html) |
| Core 合入、ready 门和 Shell merge 有哪些分支？ | [Shell Transition merge](android-shell-transition-merge.html) |
| 临时 root、SCVH、TaskView、WCT 换父各做什么？ | [13：窗口与图层 reparent](study/13_Android_窗口与图层_reparent_场景与原理.html) |
| 揭幕门应该用什么信号，怎样处理取消和迟到？ | [遮罩与首帧信号](mask-transition-first-frame-signals.html) |
| 想继续看 buffer 数量、VSYNC 与 SF 全景？ | [渲染实现全景](android-rendering-pipeline.html)，Android 17 延伸参考 |
| 想继续看跨进程嵌入 View、焦点和 BACK？ | [SCVH 实现原理](surface-control-view-host.html)，Android 17 延伸参考 |

实践建议：先挑一次普通启动，画出 T1 和 B1 两条独立时间线；再加入一次正常 finish，形成第二次变化。预测返回、Recents、PiP、旋转、Keyguard 和车机定制动画，都在这个模型上继续研究各自的 handler/协议。本文不宣称覆盖它们的全部实现。

# 源码路径参考

以下为核对时使用的标准相对路径；通过**类名与方法名**定位，不依赖固定行号。

| 路径 | 本文使用的符号与职责 |
|---|---|
| `frameworks/base/services/core/java/com/android/server/wm/ActivityStarter.java` | `executeRequest`、`startActivityUnchecked`、`handleStartResult`：启动收集与 request |
| `frameworks/base/services/core/java/com/android/server/wm/TransitionController.java` | `createAndStartCollecting`、`requestStartTransition`、`requestTransitionIfNeeded`、`assignTrack`、`finishTransition` |
| `frameworks/base/services/core/java/com/android/server/wm/Transition.java` | `collect`、`applyReady`、`onTransactionReady`、`calculateTargets`、`calculateTransitionInfo`、`buildFinishTransaction`、`abort`、`finishTransition` |
| `frameworks/base/services/core/java/com/android/server/wm/BLASTSyncEngine.java` | `SyncGroup.tryFinish`、`finishNow`、`onTimeout`：汇集事务与依赖 |
| `frameworks/base/services/core/java/com/android/server/wm/WindowOrganizerController.java` | `startTransition`、`finishTransition`：逻辑 WCT 与 Core 协议 |
| `frameworks/base/services/core/java/com/android/server/wm/WindowState.java` | `finishDrawing`、`performShowLocked`：绘制轮次和窗口状态 |
| `frameworks/base/services/core/java/com/android/server/wm/ActivityRecord.java` | `showStartingWindow`、`onFirstWindowDrawn`、`onCopySplashScreenFinish`：起始窗与接管 |
| `frameworks/base/core/java/android/view/ViewRootImpl.java` | `setView`、`createSyncIfNeeded`、`registerCallbacksForSync`、`reportDrawFinished`：窗口与应用绘制同步 |
| `frameworks/base/core/java/android/window/SurfaceSyncGroup.java` | `setTransactionCallbackFromParent`、`checkIfSyncIsComplete`、`addTransaction`：父组交接、完成条件与迟到事务 |
| `frameworks/base/libs/WindowManager/Shell/src/com/android/wm/shell/transition/Transitions.java` | `requestStartTransition`、`dispatchReady`、`processReadyQueue`、`setupAnimHierarchy`、`onMerged`、`onFinish` |
| `frameworks/base/libs/WindowManager/Shell/src/com/android/wm/shell/transition/DefaultTransitionHandler.java` | `startAnimation`、`mergeAnimation`：普通播放与快进 |
| `frameworks/base/libs/WindowManager/Shell/src/com/android/wm/shell/transition/RemoteTransitionHandler.java` | `startAnimation`、`mergeAnimation`：远端接管及失败处理 |
| `frameworks/base/libs/WindowManager/Shell/src/com/android/wm/shell/startingsurface/StartingWindowController.java` | `RemoveStartingObserver`：起始窗移除跟踪 |
| `frameworks/native/services/surfaceflinger/` | `SurfaceFlinger`、`Layer`、事务处理及 CompositionEngine 输出：内容采用、呈现和回程 |

# 变更记录

| 版本 | 日期 | 内容 |
|---|---|---|
| v1.3 | 2026-11-27 | 行文改写：把电报式叙述段拆成完整短句、补主语和动词；全部事实、限定表述、链接与结构保持不变。 |
| v1.2 | 2026-11-24 | 保留既有正文、8 图、4 段源码、SDK 示例、自测及专题链接；补 T1 对象账本、collect 到 ready 的四次交接、Shell 队列与两阶段认领、同目标初态/结束父及 merged 归账、逐层首帧证据与七条归稳路线；新增 SSG 迟到事务、Core present-fence 超时继续的原样局部源码及输入/圆角/Process 就地导航。 |
| v1.1 | 2026-11-19 | 重写全文表述：拆分长句，减少连续否定和抽象堆叠，改为结论先行再补边界；技术结论、图示、源码摘录和专题链接保持不变。 |
| v1.0 | 2026-11-18 | 新增独立全链路总入口，以普通启动和第二次变化串起窗口、同步、Shell 动画、merge、reparent、首帧证据与结束清理；串联 11 篇主线专题及 2 篇 Android 17 延伸文，明确版本边界。 |