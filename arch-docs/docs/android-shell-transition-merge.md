---
title: "Shell Transition 多进程请求组合、动画合并与 ready group"
version: "v1.2"
author: "我"
date: 2026-11-27
status: "评审中"
summary: "用应用 A 点返回、后排按键把 display 3 置顶这两件事同时发生的例子，把四件容易混的事拆开讲：WM 怎么把多个请求合并进同一场 transition、ready 为什么能被撤销、同步完成到底在等什么、Shell 又怎么合并动画；并解释这轮页面切换为什么等了约 5 秒。"
---

**Transition 系列总入口**：[从应用启动到动画收尾的全链路导航](android-transition-end-to-end-guide.html)。
本篇负责并发请求与等待阶段：区分 WM 收集期组合、ready group、同步交付和 Shell 动画 merge。

<!-- keywords: Shell Transition, ActionChain, ReadyTrackerOld, BLASTSyncEngine, mergeAnimation -->
> 最后更新: 2026-11-27 · 无对应代码提交（纯流程/测试/对比类文档）

# 速查：先分清三个边界

::: {.callout .info}
**源码基线：Android 16。** 本文讨论厂商树中的具体实现，不把其中的策略当作所有 Android 版本的保证。应用名统一使用 A/B。

多进程提供了并发请求来源，但 **transition 不按应用进程隔离**。真正影响合并行为的是请求路径、目标 display、WM 是否仍在收集，以及 Shell 的播放 track。
:::

| 容易混淆的概念 | 正确边界 |
|---|---|
| WM 请求合并与 Shell 动画合并 | 前者可能共用一个 transition 和 SyncGroup；后者面对已经分别送到 Shell 的 transition |
| `STARTED` 与开始播放 | `STARTED` 仍允许收集；WM 到 `PLAYING` 后不再向这场 transition 收集新参与者 |
| `ready=true` 与画面已更新 | ready 是可撤销条件；还需完成同步、发送事务、由 Shell 应用事务，最终才能呈现在屏幕上 |

# 问题场景与可确认的证据

多屏车机，本文只讨论两块参与交互的屏：前排 display 0 的应用 A 正在播放视频，后排 display 3 的应用 B 显示控制页面。前排用户点击应用 A 的返回按钮时，后排遥控器按键触发系统把 display 3 移到 display 树顶端。

两件事不能混为一谈：应用 B 是按键交互所在的页面；`dispToTop` 是 **system_server 发起的 display 排序操作**，不是应用 B 启动了一个新的前台 Activity。

记录中的关键时间线如下。时间只用于定位这轮操作，源码定位一律使用符号与路径。

| 时间 | 已观察到的事件 |
|---|---|
| 13:20:13.633 | 应用 A 播放页的返回控件消费触摸 |
| 13:20:13.727 | 应用 A 的 finish 对应 `#393 CLOSE` 请求 |
| 13:20:13.735 | 应用 A 首页已收到 `Resumed` 生命周期 |
| 13:20:13.756 | `dispToTop` 被组合进同一场 `#393` |
| 13:20:18.727 | SyncGroup 393 因 not-ready 超时；display 0 为 true，display 3 为 false |
| 13:20:18.745 | WM 记录该 transition 完成；`sent` 延迟约 5002ms |

以下为这轮系统日志的原文判据行，按时间顺序排列；未改包名、未截断消息体。筛选标签为 `TransitionChain`、`BLASTSyncEngine`、`Transition`、`WindowManager`。

```log
11-04 13:20:13.756469  3148  3269 W TransitionChain: Combining dispToTop into #393(CLOSE|R|0x0) from AR.finish-app-request
11-04 13:20:18.727930  3148  3180 W BLASTSyncEngine: Sync group 393 timed-out because not ready. If you see this, please file a bug.
11-04 13:20:18.727940  3148  3180 E Transition: #393 readiness timeout. state=1
11-04 13:20:18.727975  3148  3180 E Transition:    met conditions: [{Legacy: used=true deferDepth=0 group={Display{#10 state=ON size=800x480 ROTATION_0}=true, Display{#11 state=ON size=1920x532 ROTATION_0}=true, Display{#0 state=ON size=2560x1600 ROTATION_0}=true, Display{#3 state=ON size=3840x2160 ROTATION_0}=false, Display{#1 state=ON size=2560x1600 ROTATION_0}=true, Display{#2 state=ON size=5120x1600 ROTATION_0}=true}}]
11-04 13:20:18.727978  3148  3180 E Transition:    unmet conditions: []
11-04 13:20:18.745109  3148  3177 V WindowManager: Finish Transition (#393): created at 11-04 13:20:13.727 collect-started=0.046ms request-sent=0.106ms started=11.66ms ready=11.651ms sent=5002.331ms commit=6.025ms finished=5017.612ms
```

这能确认一件事：**ready 之后又被重新置为 not-ready，最终超时发送**。但不能据此断言应用 A 的所有绘制都在 11.65ms 内完成，也不能还原哪条线程曾先拿到锁。超时时没有 `Unfinished container`，说明同步成员在那个检查时刻已完成——这并不等于它们在最初 ready 时就已完成。

# 生命周期：状态、ready 与发送不是同一件事

先分清三条轴：**状态**表示 WM 正在处理哪一阶段；**ready**表示相关 WM 操作是否已齐备；**同步完成**表示参与容器的最终状态是否已满足同步要求。它们不能互相替代。

| WM 状态 | 含义 | 能否继续收集 |
|---|---|---|
| `STATE_PENDING = -1` | 对象已创建，尚未开始收集；可能等待排队 | 否 |
| `STATE_COLLECTING = 0` | `startCollecting()` 创建 SyncGroup，记录参与者的起始状态 | 是 |
| `STATE_STARTED = 1` | `start()` 已执行，开始把 readiness 判定应用到 SyncGroup | **是** |
| `STATE_PLAYING = 2` | `onTransactionReady()` 已取走同步事务，WM 不再向此 transition 收集 | 否 |
| `STATE_FINISHED = 4` | 完成 WM 侧收尾 | 否 |

`ready`、`sent` 是条件或统计时间点，**不是两个额外的状态**。日志中的 `state=1` 是 `STARTED`，不能说成状态值为 `COLLECTING`；但 `STARTED` 仍属于 `isCollecting()` 接受的范围。对象创建也不等于开始收集：排队时两者可以分开。

## 正式 start 与 ready 的区别

在 WM 发起、由 Shell 响应的常见路径中，WM 先发 `requestStartTransition`；Shell 处理请求后，通过 WindowOrganizer 回到 WM 调用 `Transition.start()`。这表示正式启动 WM 侧 transition，**不表示 Shell 已开始播放动画**。

`applyReady()` 在 `STATE_STARTED` 之前直接返回；start 之后，它把当前 readiness 的计算结果传给 `BLASTSyncEngine.setReady()`。legacy 路径允许在继续收集的同时再次修改这个结果，因此 `true` 并不是锁死的最终裁决。

统计中的 `ready` 记录**最后一次** ready 从 false 变成 true 的时间；撤回成 false 并不会清空这项历史记录。`start()` 内先调 `applyReady()`，再记录 `started` 时间，所以两项统计出现微小的 `ready < started` 不代表时序倒置，也不是一次独立的 app 绘制事件。

## 从 ready 到同步事务交付还有哪些门

常规结算由 `RootWindowContainer` 的 surface placement 调用 `BLASTSyncEngine.onSurfacePlacement()`，后者调用各 SyncGroup 的 `tryFinish()`。主要检查顺序为：

| 门 | 检查 | 未通过的影响 |
|---|---|---|
| readiness | `SyncGroup.mReady` | 直接返回，本轮不再检查成员同步 |
| 依赖 | `mDependencies` 是否为空 | 等其它 SyncGroup 完成 |
| 同步成员 | 各 root member 的 `isSyncFinished(group)` | 等仍未完成的容器子树 |

成员同步不是“每个容器都强制重画一帧”。`WindowContainer` 聚合子树状态，`WindowState` 根据可见性、同步方式及 draw 状态参与判定；不可见或不需等待的成员可直接满足条件。因而 **WM ready、窗口绘制完成、SurfaceFlinger 已呈现**是三个不同结论。

`TransitionController.SYNC_METHOD` 还受 `persist.wm.debug.shell_transit_blast` 控制，可选择 BLAST 或 NONE；仅凭这段超时日志无法确认设备取值。因此本文保留“成员同步完成”的表述，不把“正在等应用下一帧”当作已证明的现场事实。

这些检查不是一个严格串行的“先 ready，再开始画帧”过程：应用绘制可以与 WM 操作并行，任何一边先完成，最终都要等所需条件同时满足。

## 同步回调、发送、播放与结束

检查通过后，`SyncGroup.finishNow()` 汇集成员的同步事务，回调 `Transition.onTransactionReady()`。WM 在此提交可见性状态、解析动画目标、准备 start/finish 事务，并将状态推进到 `PLAYING`，随后把 `TransitionInfo` 和事务交给 Shell。

这个阶段关闭的是 **WM 对这场 transition 的收集边界**。`Sent Transition` 只表示发送流程，不是物理屏幕的呈现回执。Shell 收到后还可能等待正在播放的 track、尝试 merge，或选择动画 handler；应用事务和实际显示也有各自的提交时机。

Shell 完成或合并相关动画后通知 WM 收尾。finish 事务恢复最终层级、可见性及其它终态；不是每个 transition 都要销毁 Activity 或 Surface，`TO_FRONT` 等切换通常保留对象。

同步期间，部分相关 surface 操作或可见性提交会被协调到同步事务中，这能解释页面切换迟迟不生效；**不应泛化为“整个视频和所有窗口内容必然从 created 起冻结”**。视频子 Surface 的 buffer 更新、View 绘制与窗口同步要分别分析。

# ready group：谁写入，在哪里重新判断

本例使用 legacy ready group 判定。`Transition.ReadyTrackerOld.mReadyGroups` 按 DisplayContent 保存状态；`setReadyFrom(wc, ready)` 从容器向上寻找所属 display，再更新该 entry。**它不是按 PID 分配的完成票，也不是逐请求的引用计数。**

| 写入或控制方式 | 语义 |
|---|---|
| `requestTransitionIfNeeded()` 的 collecting 分支 | 对 `readyGroupRef` 所属 display 调 `setReady(..., false)` |
| `snapshotStartState()` → `addGroup()` | 新组使用当前 `mReadyOverride` 作初值；通常是 false，但不是永远 false |
| `DisplayContent.executeAppTransition()` / 显式 `setReady(..., true)` | 标记相应 display 就绪；Activity 生命周期只是常见来源，并非唯一来源 |
| `setAllReady()` | 对当前组和后续新组启用 ready override；仍受 defer 等整体限制 |
| `deferTransitionReady()` / `continueTransitionReady()` | 通过 defer depth 暂缓 readiness 及恢复检查 |

## 判断链与两个容易误读的结果

group 更新触发 `checkReady()`，进而调 `Transition.applyReady()`。在本文的 legacy 路径中，它通过 `allReady()` 同时检查 ReadyCondition 与 ReadyTrackerOld，再把结果写到 `SyncGroup.mReady`；正常 surface placement 的 `tryFinish()` 随后使用这个结果。

`ReadyTrackerOld.allReady()` 检查已使用标记和 defer depth，再检查仍 attached 且 visible 的 ready group；override 起作用的方式是修改已有 group 和后续 group 的初值。注意不能把它简化成“所有曾见过的 display 无条件 AND”；full ready tracking 的配置也会改变 legacy group 是否参与最终门控。

两个直接影响日志解释的性质：

- **已 meet 仍可重新变为 not-ready。** Legacy condition 可以留在 `mMet` 里，但 `checkReady()` 会反复调用 `applyReady()`，每次都重新检查当前 group 值。
- 因此 **`unmet conditions: []` 不保证 `SyncGroup.mReady=true`**。本例 Legacy 已列在 met 中，而 display 3 的当前值是 false；再次计算仍不允许交付同步事务。

新请求只是修改 readiness，它不必已经建好新的 SyncGroup，甚至不必已把同一个容器加进同步成员列表——`setReadyFrom()` 自己就能通过 map 的 `put()` 插入 display entry。**ready group 与同步参与者集合是两套数据结构**。

# 正常单应用切换：没有外来请求干扰

这里的“单进程”指只有应用 A 发起业务切换，不是整条流水线只经过一个进程：Activity 请求仍要经过 system_server 与 Shell。

应用 A 从播放页返回首页时，WM 根据 finish 路径及现有 ActionChain 创建或复用 transition，记录播放页关闭、首页返回前台等变化。待 WM 操作就绪及所需同步都满足后，再交给 Shell 播放。

以下是**正常流程示意**，不把另一种 transition 的耗时冒充本次 CLOSE 的实测结果；WM 操作与绘制可并行，图中只强调它们都必须在正常同步交付前满足。

::: {.diagram caption="单应用返回：WM readiness 与同步完成共同控制交付"}
```mermaid
sequenceDiagram
    participant A as 应用 A
    participant W as WM 与 Transition
    participant S as SyncGroup
    participant H as Shell
    A->>W: finish 播放页<br/>首页回到前台
    W->>S: startCollecting<br/>加入同步成员
    W->>H: requestStartTransition
    H-->>W: WindowOrganizer 回调<br/>Transition.start
    W->>W: WM 操作完成<br/>更新 ready group
    W->>S: applyReady 得到 true
    Note over A,S: 所需绘制和窗口同步<br/>可与 WM 操作并行
    A-->>S: 所需同步满足
    W->>S: onSurfacePlacement
    S->>S: tryFinish<br/>ready、依赖、成员全部通过
    S-->>W: finishNow<br/>onTransactionReady
    W->>H: TransitionInfo<br/>start 与 finish 事务
    H->>H: 应用事务并播放
    H-->>W: finishTransition<br/>完成终态清理
```
:::

只要所需 display 的 readiness、同步成员和依赖均完成，正常路径就能继续；**“只有应用 A”不保证固定毫秒级耗时**，应用绘制慢、依赖未解除或 handler 延迟都可能增加等待。

# 多来源请求：先区分两层合并

## WM 请求组合：复用一场仍在收集的 transition

Activity 启动、finish、task 调整、display 排序并不全部走同一个函数。这里专门分析 `dispToTop` 所用的 `requestTransitionIfNeeded()` 路径。

`ActionChain.startTransit()` 将操作关联到适用的 transition。若此时关联的是仍在收集的 transition，`requestTransitionIfNeeded()` 不必创建新的对象，而会执行：

```java
chain.getTransition().setReady(readyGroupRef, false);
```

因此，日志里的 `Combining dispToTop into #393` 是 **新操作组合进既有 #393**，不是已经创建了另一个 `TO_FRONT` 对象、再将两个对象合为一个。display 置顶请求使用 `TO_FRONT` 类型，也不代表应用 B 的 Activity 一定发生了前台切换。

这类修改通过共同的 transition 与 SyncGroup 影响应用 A：

- **不同 display：** 对 display 3 的 readiness 写入，会影响同场 transition 的整体 ready；display 0 为 true 不足以让整场放行。
- **相同 display：** 同一 ready group 也可能被后来的请求改回 false；是否跨进程不是必要条件。
- **相同进程：** 同一应用的并发操作也可能组合；process ID 不是合并或隔离边界。

## 请求到达不同阶段时，会影响什么

| 原 transition 所处阶段 | 后来的操作可能走的路径 | 对原 transition 的影响 |
|---|---|---|
| 对象 pending、尚未收集 | 等待排队，或关联其它正在收集的 transition | 不能仅因对象已创建就判断能合并进它 |
| `COLLECTING`、尚未正式 start | 组合进当前收集，写入相应 ready group | 增加 readiness 等待；若没有相应恢复，**这时也可能超时** |
| `STARTED`、尚未 ready | 同场组合，继续等待相关操作 | 正常操作若有完整恢复链能继续；有 Activity 事件也不保证无延迟 |
| `STARTED`、曾 ready 但未交付同步事务 | 再写 group，重新计算整体 readiness | 可以把 `SyncGroup.mReady` 从 true 撤回 false；这是本例命中的窗口 |
| WM 已进入 `PLAYING` | 另建、排队，或组合进其它仍在收集的 transition | 不再向旧场收集；但后续播放仍可能受 track、同步依赖或 Shell merge 影响 |
| 旧场已结束 | 后续请求按当时的 WM/Shell 状态处理 | 不再修改旧场 readiness，不代表后续没有新的等待 |

**危险条件不是“刚好在 ready 后插入”这件事本身，而是三步连起来：收集仍开放 → 新请求撤回或增加 readiness → 该操作缺少匹配的恢复。** 这个组合既可以发生在首次 ready 之前，也可以发生在 ready 之后。

## 本例为何撤销了应用 A 已达到的 ready

finish 先建立 #393；随后按键调用 `WindowManagerService.moveDisplayToTopInternal()`。在被分析的实现中，`dispToTop` 组合到 #393，并通过上述分支把 display 3 标成 false。

纯 display 排序在当前调用中同步完成；该合并分支却没有在这条路径的收尾处恢复相应 ready。**并非 Android 只有 Activity 事件能恢复 ready，而是这个操作没有履行自己增加的 readiness 等待。**

同时还要保留另一条独立链：`recordTaskOrder()` 记录初始 task/display 顺序，源码明确说明它 **不收集参与者**；`onTransactionReady()` 里的 `collectOrderChanges()` 再根据起始、ready 及当前顺序补充变化。所以修复后依然可以记录并报告 display 排序，同时不撤回旧场 ready——这就是“排序变化保留、readiness 故障消失”并不矛盾的原因。

::: {.diagram caption="本例的共享状态：display 0 已就绪，display 3 使整体 readiness 撤回"}
```mermaid
flowchart TB
    A["#393 仍在 STARTED<br/>已达到一次 ready"]
    B["dispToTop 请求关联到 #393<br/>没有新建另一场 TO_FRONT"]
    C["setReadyFrom(display 3, false)<br/>display 0 保持 true"]
    D["checkReady → applyReady → allReady<br/>SyncGroup.mReady 变为 false"]
    E["常规 tryFinish 在 readiness 门返回<br/>不会交付同步事务"]
    F["这条路径未恢复 ready<br/>超时回调强制 finishNow"]
    A --> B --> C --> D --> E --> F
```
:::

记录中的 `ready` 比组合日志更早，而 `sent` 在超时之后。这证明组合发生时旧场尚能收集；**无需补造“输入线程抢在遍历线程前面拿锁”来解释**。当时可能仍在等待同步、surface placement 或其它处理，已有日志不能继续分辨。

## Shell 动画 merge：两个对象仍有各自身份

WM 进入 `PLAYING` 后，新的一场 transition 可继续到 Shell，但不保证立即播放：它可能进入 ready-during-sync 队列，或等待所属 track 的活跃动画。`processReadyQueue()` 在旧场仍 animating 时向旧 handler 调 `mergeAnimation()`。

merge 接不接受，由 handler 的执行和回调决定，而不是这个方法返回一个统一的 true/false。如果传入的 merge finish callback 被调用了，Shell 会进入 `onMerged()`，把两场的后续处理关联起来；否则新场仍可能留在队列里。

**默认 handler 的具体例子：** 当前 `DefaultTransitionHandler.mergeAnimation()` 找到旧场 animator 后，向动画 executor 提交 `anim.end()`。这个方法没有应用新场的 `startT/finishT`，也没有调用传入的 merge finish callback。其效果是促使旧动画提前结束，再让排队的新场继续处理；不能说成“两场已被真正合成”。其它 handler 需分别看源码契约。

由此可见，新场不仅可能等待旧场，也可能改变旧场的动画结束时机。它不等价于 WM 的 group 写入，不能概括成“发送后完全互不阻塞”。不同 track 在满足条件时可以并行，存在冲突时仍可能等待。

辨别方法：**WM 组合看的是同一个 #N 的 collecting/request 日志；Shell merge 看的是两个 #N、track 与 handler 回调。** 不要用“旧场还没 finished”代替“旧场仍在 collecting”——旧动画还在播放时，WM 的收集边界早已关闭。

# 诊断与修复：保留对象 ID，定位缺失的恢复

## 从日志区分三类等待

| 观测 | 可以确认什么 | 不能直接推出什么 |
|---|---|---|
| `Combining dispToTop into #N` | 操作组合到既有 transition | 不保证出现超时，也不能单凭此行判定有没有修复 |
| `timed-out because not ready` | `onTimeout()` 检查时，成员及依赖已完成而 `mReady` 为 false | 不能证明此前全过程从未等待 app 绘制 |
| `Unfinished container` / `Unfinished dependency` | 超时检查中还有同步成员或依赖未完成 | 不能一律归为 ready group 记账错误 |
| `met` 中的 Legacy 含 false group，`unmet: []` | legacy 当前 group 状态仍可阻止整体 ready | `unmet` 为空不等于同步完成或已经发送 |
| `ready` 早、`sent` 晚 | 两个记录点之间存在等待或撤销 readiness | 不是一次不可撤销 ready 到发送的连续计时，也不是 app 绘制耗时 |
| Shell 提示另一场 ready 时旧场仍在 animating | 进入 Shell 的 track/merge 决策 | 不代表两个对象已经成功合并，也不代表立即播放 |

以下命令用于初步定位。保留整行及 transition ID，后续按时间窗、相关标签一次性抽取；不要只抽 `sent` 数值，否则失去同场关联。

```bash
grep -nE 'TransitionChain: Combining|readiness timeout|timed-out because not ready|Unfinished container|Unfinished dependency' merged_logcat.txt
grep -n 'Finish Transition (#393)' merged_logcat.txt
grep -nE '#393|Sync group 393|met conditions|unmet conditions' merged_logcat.txt
```

若使用最初的统计日志作为比较对象，必须先核对 transition 类型、请求来源、display、track 和 handler。**本例的另一场 #392 是 display 置顶 TO_FRONT，不能作为应用 A 返回 CLOSE 的同路径正常耗时基准。**

## 已有修复针对哪一条路径

厂商树中的修复在 `moveDisplayToTopInternal()` 检测到 chain 已关联 collecting transition 时，跳过 `requestTransitionIfNeeded()`，保留同步 display 排序及所需 order 记录。这避免纯排序操作再把旧场的 group 置 false；没有必要取消正常的按键焦点跟随机制。

修复分支会打印 `moveDisplayToTop: combined into #N keep ready`，看到这行就能证明该分支执行过。反过来，**没搜到这行，只有在已确认触发过相同分支且日志完整时才有判别意义**，不能用空搜索直接认定整个版本没有修复。

若仍出现 readiness timeout，应围绕同一个 #N 重新定位：哪次 group 写入或 defer 撤回了 readiness、谁负责恢复、是否执行、是否又被其它请求覆盖。`addGroup()` 只是可能的写入点，**不能仅凭超时就认定是它导致第二次缺陷**。

::: {.callout .warn}
不要用 blanket `setAllReady()` 作为消除超时的补丁。它会覆盖其它组尚未完成的 WM 操作，可能把本该等待的启动、可见性或配置变化提前放行。应修复具体操作的请求/恢复契约，而不是把整个 transition 的等待条件清空。
:::

## 如何验证改后的行为

保持前排应用 A 进出播放页、后排按键并发的场景；分别观察同场 WM 组合和后续 Shell merge。改后应看到修复分支执行，同时该次 display 排序不再留下未恢复的 ready group。若没有实际命中组合窗口，仅有“没超时”不足以证明这个路径已修好。

`DEFAULT_TIMEOUT_MS` 在本实现中为 5000ms，`CHANGE_TIMEOUT_MS` 为 2000ms；超时从 `startCollecting()` 建立 SyncGroup 后计时，不能推广为“所有 transition 都从对象创建起等 5 秒”。另外，阶段统计和部分 Shell 日志受 ProtoLog 配置控制，采集缺失也应与实际执行缺失区分。

# 源码入口索引

以下路径均为 AOSP 标准相对路径。符号比行号稳定，查阅时需以对应 Android 16 实现及厂商修改为准。

| 符号 | 源码路径 | 查什么 |
|---|---|---|
| `PhoneWindowManager.interceptKeyBeforeQueueing` | `frameworks/base/services/core/java/com/android/server/policy/PhoneWindowManager.java` | 按键目标 display 与 top-focused display 的判断 |
| `WindowManagerService.moveDisplayToTopInternal` | `frameworks/base/services/core/java/com/android/server/wm/WindowManagerService.java` | `dispToTop` 的请求、同步排序与修复分支 |
| `ActionChain.Tracker.startTransit` | `frameworks/base/services/core/java/com/android/server/wm/ActionChain.java` | 操作与 collecting transition 的关联 |
| `TransitionController.requestTransitionIfNeeded` | `frameworks/base/services/core/java/com/android/server/wm/TransitionController.java` | 组合分支如何写 ready group |
| `Transition.start / isCollecting / applyReady / onTransactionReady` | `frameworks/base/services/core/java/com/android/server/wm/Transition.java` | 状态边界、可撤销 ready、同步事务交付 |
| `Transition.ReadyTrackerOld` | `frameworks/base/services/core/java/com/android/server/wm/Transition.java` | group map、override、defer 与重新检查 |
| `DisplayContent.executeAppTransition` | `frameworks/base/services/core/java/com/android/server/wm/DisplayContent.java` | 显式恢复相应 group |
| `BLASTSyncEngine.SyncGroup.tryFinish / onTimeout` | `frameworks/base/services/core/java/com/android/server/wm/BLASTSyncEngine.java` | 正常检查和超时强制完成的差异 |
| `WindowContainer.isSyncFinished / WindowState.prepareSync` | `frameworks/base/services/core/java/com/android/server/wm/WindowContainer.java`、`frameworks/base/services/core/java/com/android/server/wm/WindowState.java` | 容器同步不等于无条件重画 |
| `Transitions` 与 `TransitionHandler.mergeAnimation` | `frameworks/base/libs/WindowManager/Shell/src/com/android/wm/shell/transition/Transitions.java` | Shell track、merge 请求及接受/拒绝处理 |
| `DefaultTransitionHandler.mergeAnimation` | `frameworks/base/libs/WindowManager/Shell/src/com/android/wm/shell/transition/DefaultTransitionHandler.java` | 默认 handler 提前结束旧动画但未接受 merge 的具体路径 |

