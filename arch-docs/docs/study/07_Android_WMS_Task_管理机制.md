---
title: "07 - WMS 的 Task 管理：容器层级、创建、前后台、焦点与 Resume"
date: "2026-11-27"
summary: "Task 是窗口树上的任务容器。这篇按阶段把它的机制讲清楚：Task 的创建与复用、pause/resume 和 top-resumed 的握手、三条焦点链、可见性事务、进程调度，以及 Home/Recents/销毁和 Organizer 的清理边界。"
status: "评审中"
version: "v1.4"
author: "我"
---

**Transition 系列总入口**：[从应用启动到动画收尾的全链路导航](../android-transition-end-to-end-guide.html)。
本篇负责系统状态裁决阶段：Task 创建与复用、resume/pause 交接，以及前后台可见性与 Transition 的衔接。

:::: {.callout .info}
**源码基线**：Android 16。下文文件路径省略 `frameworks/base/` 前缀，按 `类名.方法名` 定位。**普通机制**指基础任务/窗口协议；**项目扩展**指当前车机厂商补丁，例如 presentation 遮挡等；**运行时待验证**指feature flags、Organizer策略、产品配置与具体客户端是否响应。旧名称只与本文基线的实际路径比较，不据此断言所有版本或厂商树都不存在。
::::

# 先回答四个核心问题

Task 到底是什么？一句话：**Task 是 WindowContainer 树上的一组容器节点，把一组 Activity 作为一个整体来进出场、切前后台。** 围绕这棵树，系统要裁决四件事：

1. **归属**：这个 Activity 挂到哪个 Task？复用现有的还是新建一个？
2. **可见**：谁在前、谁在后、谁被挡？
3. **活跃**：resume/pause 怎么交接？
4. **输入与调度**：按键发给谁？哪个进程享受 top 优先级？

这四件事各有各的状态变量，互相之间会驱动，但谁也不是谁的别名。下面先讲为什么非得分这么细，再逐条展开。

## 为什么不能把 Task 简化成"一个应用一个栈"

不用 Task 这层抽象的话，有三个问题没法解决：

- **返回键回到上一个应用**、**最近任务卡片切换**、**分屏并排两个应用**——这三个操作的粒度都是"一组 Activity"，不是单个 Activity。
- 如果让应用自己申报"我是前台"，恶意应用可以常驻前台，焦点、输入、OOM 全部失控。前后台必须是系统裁决的全局事实。
- 如果把"窗口排序"和"任务栈"分成两套账本，动画、遮挡、输入裁剪都得在两套账之间对齐。Android 16 的解法是把它们**焊成同一棵树**——Task 本身就是 WindowContainer。

还有一个更深层的矛盾：Activity 的生命周期是异步跨进程的（Binder 往返 + 应用主线程排队），但前台切换是一次全局同步裁决。Task 管理这整套状态机，本质上就是在给这对矛盾做"握手 + 超时兜底 + 幂等短路"。

## 五个基本事实

记住这五条，后面的所有流程都能自己推出来：

1. **Task 是树节点，不是列表项。** `Task extends TaskFragment extends WindowContainer`。它的孩子可以是 ActivityRecord、嵌入的 TaskFragment 或子 Task。Z 序就是孩子在 `mChildren` 里的索引顺序。前后台切换就是把这个节点挪到顶或挪到底。
2. **"前台"不是一个 flag。** `ActivityRecord.mState` 管生命周期，"可见"另有 requested/committed/client-visible 三层，`DisplayContent.mFocusedApp` 管焦点锚点，`mTopResumedActivity` 是全局 top-resumed 选择，`ATMS.mTopApp` 是进程级调度对象。它们有关联，但谁也不是谁的别名。
3. **通过门禁后，服务端先记账，再派活。** `TaskFragment.resumeTopActivity` 在安排 `ResumeActivityItem` **之前**将状态改成RESUMED。服务端状态可暂时领先客户端；activityResumed与activityIdle等回报继续确认和收尾，安排失败、进程死亡与配置重启还需修正/恢复。不能把“先记账”扩大成无条件一致或客户端已执行保证。
4. **交接有闸门、有超时、有例外。** 普通切换等旧 Activity 的 pause 回执（500ms 兜底），但立即 pause、auto-PiP 等有不阻塞分支。top-resumed 的 gained 通常等旧的 lost 回执，也可以超时推进。这些不是强制资源锁，更不禁止多窗口同时 RESUMED。
5. **可见性变化是"事务"，不是"开关"。** `mVisibleRequested` 是期望态，`mVisible` 是服务端提交态。参与 Transition 的显示/隐藏可以延迟提交，BLASTSyncEngine 等待相关窗口绘制或超时。服务端提交、事务提交、像素上屏，是三个不同的事件。

## 从这些事实倒推设计

如果你是设计者，一步步推下去：

1. 要整组进出 → 必须有个容器。这个容器要能被"窗口世界"（排序、遮挡、动画）和"任务世界"（Recents、返回栈）同时操作 → 让 Task 直接继承 WindowContainer，一棵树两用。
2. 一棵树上混装多种容器 → 需要一个"什么都能装"的基类 → `TaskFragment extends WindowContainer<WindowContainer>`。Task 只是"有 taskId、可被 Organizer 接管"的特化。分屏、嵌入、子任务全部复用这一层。
3. 容器内要管 resumed，但世界允许多窗口同时活跃 → `mResumedActivity` 下放到 TaskFragment。多个可恢复的 leaf TaskFragment 可以同时有 RESUMED Activity，同一 display 也不例外。`mTopResumedActivity` 单独维护全局 top-resumed 选择。
4. 交接是异步的 → 用"先记账后派活 + 回执驱动下一步"。resume 被旧 Activity 的 pause 回执重新驱动（`completePause` 回头再调 `resumeFocusedTasksTopActivities`），配超时闹钟防应用卡死。
5. 切前后台同时牵动画面和生命周期 → 由 Transition 协调。它收集参与者，按实际同步模式与成员条件汇集需要的状态/绘制结果；满足 ready、依赖和同步条件，或由超时兜底交付。并非每次都等待每个窗口的新 buffer，交付也不是像素已呈现。

# 一个类比：剧场舞台

把每块屏幕想成一座剧场舞台：

- **Task = 一个剧组**。带着整套布景整组上下台。"最近任务"就是侧台的候场名单（RecentTasks），喊到就整组推上台。
- **ActivityRecord = 剧组里的一幕戏**。同一剧组里多幕按出场顺序排；`TaskFragment` 是舞台上的一个表演区（分屏半边、嵌入窗口的格子）。
- **resume = 正在上演**。每个表演区同一时刻只能有一幕在演（`mResumedActivity`）。换幕必须先谢幕（pause 回执）再开演。
- **追光灯 = focused window**。观众（输入事件）只看灯照的地方，灯只有一个。
- **导演手里标红的剧组 = focused app**。即使布景还没搭好，导演已经把下一场记在单子上了。
- **换场幕布 = Transition**。新布景没画好之前，旧布景不许撤。撤早了观众看见空台。

::: {.callout .warn}
**类比局限**：同屏分屏/嵌入的多个表演区可以同时"上演"（multi-resume），但窗口输入焦点不会复制。top-resumed 又是另一种全局选择。通知栏等系统窗口可以改变窗口焦点或 top 调度待遇，不能看到"可见但没获焦"就断言 Activity 一定是 STARTED。
:::

## 四个"前台"不是一回事

追问"谁在前台"，必须先问清楚问的是哪一个：

| 你问的是 | 查这个 | 注意 |
|---|---|---|
| 生命周期（谁 RESUMED） | `ActivityRecord.mState`、`TaskFragment.mResumedActivity` | 同屏可有多个合格恢复区域，不等于所有可见对象均恢复 |
| 输入（谁吃按键） | `DisplayContent.mCurrentFocus`、focused window、focused display | 逐屏/独立焦点及device/display路由有条件；普通key不向所有RESUMED广播 |
| 显示（谁被请求/提交显示） | `mVisibleRequested` / `mVisible` / `mClientVisible` | 三层状态，像素上屏还另算 |
| 调度（谁享受 top 待遇） | `ATMS.mTopApp`、进程/UID状态、sched group | 通知栏可demote调度而不改生命周期；高调度组不只由一个Activity决定 |
| 另列：全局 top-resumed 选择提示 | `ActivityTaskSupervisor.mTopResumedActivity`与last-reported/waiting字段 | 候选单独选择，gained受lost回执/timeout、ready和feature flags约束；不是window focus别名 |

它们在通知栏、分屏、PiP、多屏下会分离。排查时要逐个确认，不能拿一个当另一个。

# 按时间顺序走一遍：点图标 → 前台 → Home → Recents

## 1. 点图标

`ActivityStarter` 先问"要不要复用旧剧组"。`resolveReusableTask` 按 affinity / singleTask 找旧 task；没有就新建。

关键设计：**新建的常常是"root task 自己当 leaf 用"。** 标准全屏应用的 `alwaysCreateRootTask` 为 true，`TaskDisplayArea` 直接 `new Task.Builder` 造一个 root task，然后 `reuseOrCreateTask` 发现这个 root task 可以直接当叶子用，就不再套娃建子 Task。

## 2. 建账

`new ActivityRecord` 建好 Activity 的账本。当前基线的挂载路径用 `TaskFragment.addChild(r, POSITION_TOP)`，落到 `WindowContainer.addChild`。直接挂 Task 时，`Task.addChild` 还会经 `getAdjustedChildPosition` 按当前用户/always-on-top 等规则修正位置。

## 3. 拉进程

`startSpecificActivity` 查进程是否活着：活着就直接 `realStartActivityLocked`；没活着转 AMS fork。`ActivityRecord.setProcess(proc)` 把账挂到进程名下。

## 4. resume 交接

普通路径先检查 `allPausedActivitiesComplete`，再 `pauseBackTasks` 暂停不该继续 RESUMED 的旧 Activity，然后 `startPausing` 处理本容器旧的 resumed。

**如果需要等 pause，本次 resume 就提前返回了**，新 Activity 还没被设为 RESUMED。等 pause 回执（或 500ms 超时）经 `completePause` 重驱动后，才先记新 RESUMED、发事务、挂 idle 闹钟。其他可恢复表演区可以继续 RESUMED，不是全部谢幕。

## 5. 应用收到剧本

需要新建/重建客户端 Activity 时，LaunchActivityItem 和目标生命周期 item 打包派发；已有实例则按所需状态恢复。`handleResumeActivity` 跑 onResume 后，只有窗口尚未添加且应可见等条件满足时才 addView。不是每次 resume 都新建窗口。服务端状态可以先于应用实际状态，这就是异步调度的设计。

## 6. Home 键

普通 Home 路径把 home root task 提到前面。旧 Task 被 Home 遮挡，不是强制挪到绝对底部或删除。可见性重算和 Transition 协调旧 Activity 的 pause/stop。

## 7. Recents

符合策略的任务由 `RecentTasks.add` 进候场名单。点卡片回来走 `startActivityFromRecents`，必要时恢复已死的进程/Activity。候场卡片不等于活进程。

## 8. 销毁

finish 走 `finishIfPossible → completeFinishing → destroyIfPossible/destroyImmediately`，等销毁回执/超时后清理历史和进程关联。非 finish 的 onDestroy、进程死亡时，可以保留恢复记录。最后 Activity 移除后，普通空 Task 可以离开窗口树，但 Recents 是否删除另按策略决定，进程也不必随之退出。

## 两个容易绕的点

**"root task 当 leaf 用"**：root task 和普通 task 是**同一个类**。`TaskDisplayArea.getOrCreateRootTask` 对全屏标准应用直接新建 root task；`reuseOrCreateTask` 再决定"就复用它"还是"在它下面再建子 task"。旧记忆里的"TaskStack→Task"两层结构已经没了。

**onStop 可能被转场延迟**：`processStoppingAndFinishingActivities` 在 Activity 仍属于 Transition 且满足阻挡条件时，暂留 stopping 记录。force-hidden、关机、pinned 等分支及超时/故障收尾会影响是否继续处理。应用没有交出首帧，不等于 onStop 永久不来；应检查同步是否仍在等、动画责任是否完成以及最终清理路径。

# 容器层级与分层状态

::: {.diagram caption="WindowContainer 树上的 Task 家族与分层状态"}
```mermaid
flowchart TB
    RWC["RootWindowContainer"]
    DC["DisplayContent（一块屏）<br/>mCurrentFocus 焦点窗口<br/>mFocusedApp 焦点应用"]
    TDA["TaskDisplayArea（任务区）<br/>mRootHomeTask / getFocusedRootTask"]
    RT["root Task<br/>mTaskId · activityType · windowingMode"]
    TF["子 Task / 嵌入 TaskFragment<br/>（分屏半边、嵌入格子）"]
    AR["ActivityRecord（extends WindowToken）<br/>mState · mVisible · app"]
    WS["WindowState"]
    RWC --> DC
    DC --> TDA
    TDA --> RT
    RT -->|可选子容器| TF
    RT -->|也可直接挂载| AR
    TF --> AR
    AR --> WS
    ATS["ActivityTaskSupervisor<br/>mTopResumedActivity（全局唯一）"]
    ATMS["ActivityTaskManagerService<br/>mTopApp（进程级）"]
    RWC -.维护.-> ATS
    ATS -.updateTopApp.-> ATMS
    ATS -.->|"协调恢复；各 leaf TaskFragment 维护 mResumedActivity"| TF
```
:::

**分层状态对照表**（全文最重要的一张表）：

| 状态 | 挂在哪 | 回答的问题 | 谁消费 |
|---|---|---|---|
| `ActivityRecord.mState` | activity | 这一步生命周期走到哪 | 服务端状态机、dump |
| `TaskFragment.mResumedActivity` | TaskFragment | 本容器谁被记为 resumed；同屏其他容器可另有 resumed | resume/pause 交接 |
| `ActivityRecord.mVisibleRequested/mVisible/mClientVisible` | activity / WindowToken | 请求显示、服务端提交、通知客户端分别到哪一步 | 可见性重算、Transition、应用绘制 |
| `DisplayContent.mFocusedApp` / `mCurrentFocus` | display | 本屏的输入焦点锚 / 实际吃键的窗口 | findFocusedWindow 剪枝、InputMonitor |
| `ActivityTaskSupervisor.mTopResumedActivity` | 全系统 | 谁是"最前面的 activity" | topResumed 回调、updateTopApp |
| `ActivityTaskManagerService.mTopApp` | 全系统 | 哪个**进程**享受 top 调度 | AMS/OomAdjuster |

## 完整对象图：Activity窗口和系统窗口不都挂Task

上图聚焦的是 Task 家族，完整理解还要看旁路。DisplayContent 下的 DisplayArea 策略树既包含任务区，也包含放非应用窗口的区域；ActivityRecord 作为 WindowToken，承载这个 Activity 的 WindowState；系统栏/IME 这类窗口可以属于独立的 WindowToken。应用的子窗口又可以挂在父 WindowState 上——并不是每个 WindowState 都直接挂在 ActivityRecord 下面。

客户端的 Activity、PhoneWindow、DecorView、ViewRootImpl 和 IWindow 都不是服务端 WindowContainer 树的节点。WindowProcessController 把一个进程内的 ActivityRecord 集合关联到客户端线程；surface/leash 是显示控制对象，不是 Activity Java 实例的镜像。把这些对象关系分开之后，才能明白：系统窗拿焦点，为什么不必在应用 Task 里新加一个 Activity。

::: {.diagram caption="窗口树、客户端对象与进程关联：Task只是其中一条子树"}
```mermaid
flowchart TB
  R["RootWindowContainer"] --> D["DisplayContent<br/>mFocusedApp / mCurrentFocus"]
  D --> A["DisplayArea策略节点<br/>具体层数依显示策略"]
  A --> T["TaskDisplayArea"]
  T --> RT["root Task：可直接为leaf"]
  RT --> CT["可选子Task / embedded TaskFragment"]
  RT --> AR["ActivityRecord extends WindowToken"]
  CT --> AR
  AR --> W["Activity主WindowState"]
  W --> SW["应用子WindowState"]
  A --> WT["非Activity WindowToken<br/>系统栏/IME等"]
  WT --> SYS["系统WindowState<br/>可独立影响输入焦点"]
  AR -.关联.-> P["WindowProcessController<br/>进程内Activity集合"]
  P -.客户端线程.-> C["Activity / PhoneWindow / DecorView"]
  C --> V["ViewRootImpl / IWindow / InputReceiver"]
  V -.IWindow身份.-> W
  W -.表面对象.-> SF["SurfaceControl / leash / buffer"]
```
:::

# 关键设计取舍

| 决策 | 备选方案 | 为什么这样选 | 代价 |
|---|---|---|---|
| Task 直接继承 WindowContainer（一棵树） | 任务栈与窗口树两套账 | 前后切换/动画/遮挡/输入裁剪只需一处排序；Transition 可同时收集两边 | WM 类型耦合进 ATM 家族；排查时必须同时懂两边 |
| `TaskFragment extends WindowContainer<WindowContainer>` | 每种容器一个强类型类 | 分屏、嵌入、子 task 全部复用同一套孩子管理 | 泛型宽度最松，编译期约束弱，靠 `asTaskFragment`/`asActivityRecord` 判别 |
| resumed 记录在 TaskFragment，top-resumed 单独选择 | 全局/每屏唯一 resumed | 同屏多个可恢复 leaf 可同时 RESUMED；top-resumed 只选其中一个 | 可见性、focusability、旧应用兼容限制仍须检查 |
| 服务端先 setState 再派活 | 等应用回执再记账 | 应用可能卡死/丢回执，账本必须自洽；回执只做收尾 | 状态短暂领先应用，排查时序时要接受 |
| pause 回执驱动下一步 resume | 定时轮询 | Binder 回执最准，超时兜底即可 | 链路绕一跳：resume 发起→放弃→回执→再发起 |
| 可见性分"期望态/提交态"两级，由 Transition 提交 | 直接翻转 | 动画需要旧画面存在、新画面有首帧 | `mVisibleRequested`/`mVisible`/`mClientVisible` 三个标志要分清 |

<span id="流程-1task-的创建复用-vs-新建"></span>

# 流程 1：Task 的创建——复用还是新建？

::: {.diagram caption="一次需要新任务的 startActivity：从决策到落位"}
```mermaid
sequenceDiagram
    participant LA as 调用方进程
    participant ST as ActivityStarter
    participant TDA as TaskDisplayArea
    participant TK as Task（新建 root task）
    participant PC as WindowProcessController

    LA->>ST: startActivity（Binder 入 ATMS）
    ST->>ST: new ActivityRecord.Builder(...).build()
    ST->>ST: resolveReusableTask / computeTargetTask<br/>singleTask·NEW_TASK → 复用或 null
    alt targetTask == null（newTask）
        ST->>TDA: getOrCreateRootTask(windowingMode, activityType)
        TDA->>TK: new Task.Builder(...).build()<br/>taskId = getNextRootTaskId（按 user 号段）
        TDA->>TK: addChild(task, POSITION_TOP)
        ST->>TK: setNewTask → reuseOrCreateTask<br/>canReuseAsLeafTask() 为真 → 本 root task 直接当 leaf
    else 复用已有 task
        ST->>ST: recycleTask / deliverToCurrentTopIfNeeded<br/>继续区分任务复用与 Activity 实例复用
    end
    alt 需要新建或重建客户端 Activity
        ST->>TK: 需要挂新记录时 addOrReparentStartingActivity<br/>TaskFragment.addChild(r, POSITION_TOP)
        Note over TK: 直接挂 Task 时经 getAdjustedChildPosition 修正<br/>嵌入场景的父容器可为 TaskFragment
        ST->>PC: startSpecificActivity → getProcessController / hasThread
        alt 目标线程不可用
            ST->>PC: AMS 创建或等待已有进程（04 篇流程 1）<br/>新 ProcessRecord 构造时创建 WindowProcessController
        end
        ST->>PC: 线程就绪后 realStartActivityLocked<br/>r.setProcess(proc) / proc.addActivityIfNeeded(r)
    else 已有客户端 Activity 实例复用
        ST->>TK: deliverNewIntentLocked / 恢复已有实例<br/>不必再次 Launch 或挂一份新 ActivityRecord
    end
```
:::

## 创建与复用的十个连续阶段

**第 1 阶段：先把本次启动记到账上，不等进程。** 流程进入 `ActivityStarter.executeRequest` 时，手里已经有调用者、Intent、resolved 出来的 ActivityInfo 和 options 这些上下文，但目标应用的进程这时可能还不存在。ActivityRecord 就是服务端为这次启动建的账本，记着目标组件、调用身份、窗口和生命周期归属。要注意：创建 record 不等于客户端跑了 onCreate。接下来由任务规则决定这条记录挂在哪，不能一上来就 fork 进程、默认新建一个业务栈。

**第 2 阶段：把 launch flags 和来源约束理顺。** `computeLaunchingTaskFlags` 根据 source record、inTask、launchMode 和 flags 校正启动语义。从非 Activity 的调用方发起启动，适用的任务规则和已有 Activity 内启动不一样；NEW_TASK 也不是「强制创建新进程」。这一步做完，只是定下了候选任务的选择规则，还不能证明要新增一个 Activity 实例。

**第 3 阶段：找有没有旧 Task 可以复用。** `resolveReusableTask` 先用 launchMode、NEW_TASK/MULTIPLE_TASK 等条件判断允不允许搜索已有任务；真正去匹配靠 findTask/findActivity，还要核对用户、组件/affinity 这些语义。就算找到了可复用的任务，也只是找到了服务端容器——不等于这个 Task 顶部的客户端实例还活着，更不等于可以给任意同 affinity 的任务直接发 newIntent。

**第 4 阶段：算出最终的 targetTask，处理现有实例。** `computeTargetTask` 给出已有的 task，或者 null；newTask 的结论据此形成。接下来 recycleTask、deliverToCurrentTopIfNeeded 这些路径继续判断：要不要清栈、要不要重排、是让顶部的旧实例接收 intent，还是新建一条 record。如果能复用已有的客户端 Activity，后面可能只走 deliverNewIntent 或恢复，不再重复 Launch，也不另挂一份 record。把所有启动都画成 new Activity，会误读 singleTop/singleTask。

**第 5 阶段：决定新 Task 放在哪块屏、以什么形态放。** 如果前面没找到能复用的 Task，就要新建一个。ActivityStarter 先经 RootWindowContainer 找到目标屏上的 TaskDisplayArea（一块屏上放 Task 的区域），调 getOrCreateRootTask()。到这一步，放哪块屏（display）、放进哪个区域、activityType 与 windowingMode 都定下来了；display/task area 与 options 都参与了这些选择。至于要不要真的新造一个 root Task，由 alwaysCreateRootTask 的条件决定——标准全屏、freeform、pinned、multi-window 各组合的答案不一样。Home 和 Recents 类型也在同一套容器系统里，但 standard 的规则不能直接套给它们。

**第 6 阶段：用 Builder 创建并挂载 root Task。** `Task.Builder` 分配 taskId 和各项属性，把任务加进 parent 的 mChildren；挂的位置受 onTop 等条件控制。root Task 本身就是 WindowContainer 子树上的一个节点，后面的 Z 序、配置、surface 和输入都顺着这棵树生效。但要注意：Task 对象建出来了，不代表 surface 已经可供 Organizer 使用，也不代表首帧已经出现。

**第 7 阶段：reuseOrCreateTask 决定 root 能不能直接当 leaf 用。** `canReuseAsLeafTask` 先排除由 Organizer 创建（mCreatedByOrganizer）和已有直接子 Task 的对象，再检查 mode/type 是否满足 alwaysCreateRootTask。检查通过，就复用当前这个 root 来承载 Activity；不通过，才在选定的 root 下面创建子 Task。root/leaf 在这里说的是位置和内容角色：同一个 Task 可以既是 root 又是 leaf；里面嵌了 TaskFragment，也不会让它自动变成「非 leaf Task」。

**第 8 阶段：把新 record 挂上去（或换个父容器重挂）。** `addOrReparentStartingActivity` 选出真实的父容器，调 TaskFragment.addChild 或相应的 reparent。嵌入场景里，父对象可以是 TaskFragment，不必是 Task；直接挂 Task 时，addChild 还会经 getAdjustedChildPosition 修正索引。这一步确立的是 WindowContainer 和 Activity 的归属关系，还不代表客户端已经创建了窗口。

**第 9 阶段：容器排序和前台意图，带动其它裁决。** 位置调整、Task 移到前面、focused-app 更新，会进一步触发可见性、resume、focus 的计算。但这三件事不是 addChild 顺带同步做完的一个操作，各有各的计算。最终位置还受用户/always-on-top、Organizer 和 display 策略的限制；别看到请求的是 POSITION_TOP，就忽略后面的规则修正。如果此时还有 pause 挂着（pause pending），新记录虽然已经在任务里，新客户端仍可能暂时不能 resume。

**第 10 阶段：找可用进程，派客户端事务。** `startSpecificActivity` 查 WindowProcessController 和线程是否可用：可用就直接 realStartActivityLocked，不可用就经进程启动链去等。`ActivityRecord.setProcess` 建立 record 和 proc 的关联；root activity 还可以把进程记成 Task 的 root process。LaunchActivityItem 和目标生命周期状态，只会在合适的路径上安排给客户端。schedule 成功不代表 onCreate/onResume 已经跑完——应用还要在自己的主线程处理、加窗口、绘制并回执。

这十个阶段把“任务复用”“Activity实例复用”“进程复用”“窗口复用”拆开了。它们经常一起发生，也可以分别发生。例如 Recents 保留了任务但进程已死，就要沿原容器恢复客户端实例。下面的表是符号索引，不替代上面的过程。

| 步骤 | 方法 / 调用点 | 做了什么、为什么 |
|---|---|---|
| 1 | `ActivityStarter.executeRequest` | `new ActivityRecord`：**账本先行**，进程可以还不存在 |
| 2 | `ActivityStarter.computeLaunchingTaskFlags` | 无 source record（非 Activity context）强制 `FLAG_ACTIVITY_NEW_TASK`；singleInstance / singleTask 各自强制新任务或复用 |
| 3 | `ActivityStarter.resolveReusableTask` | `putIntoExistingTask = (NEW_TASK && !MULTIPLE_TASK) \|\| singleInstance \|\| singleTask`；singleInstance 用 `findActivity` 全局唯一，其余按 affinity 找 `findTask` |
| 4 | `ActivityStarter.computeTargetTask` | NEW_TASK 且无 inTask/resultTo 且不往现有 task 加 → 返回 null → `newTask=true` |
| 5 | `ActivityStarter.getOrCreateRootTask` → `RootWindowContainer.getOrCreateRootTask` → `TaskDisplayArea.getOrCreateRootTask` | `resolveActivityType`（activity 自身类型 > 目标 task 类型 > `ActivityOptions.getLaunchActivityType` > STANDARD）；全屏标准/自由窗/PiP/多窗一律 `alwaysCreateRootTask == true` |
| 6 | `Task.Builder.build` | taskId 来自 `TaskDisplayArea.getNextRootTaskId` → `ActivityTaskSupervisor.getNextTaskIdForUser`（按 user 切号段）；末尾由父容器 `addChild(task, POSITION_TOP/BOTTOM)` 挂载 |
| 7 | `ActivityStarter.setNewTask` → `Task.reuseOrCreateTask` | `canReuseAsLeafTask()` 要求 **非 mCreatedByOrganizer、isLeafTask()、alwaysCreateRootTask(mode,type)**；为真复用 root Task 当 leaf，否则新建子 Task |
| 8 | `ActivityStarter.addOrReparentStartingActivity` → `TaskFragment.addChild` | 当前基线通过容器 addChild 挂载；嵌入场景挂到 embedded TaskFragment |
| 9 | `Task.getAdjustedChildPosition` | 修正 index：不能放到 always-on-top 之上、限制在当前 user 可见范围内 |
| 10 | `ActivityTaskSupervisor.startSpecificActivity` → `ActivityRecord.setProcess` | `proc.addActivityIfNeeded(r)` 入进程的 `mActivities`；root activity 还会 `task.setRootProcess(proc)` |

`Task.canReuseAsLeafTask`（`services/core/java/com/android/server/wm/Task.java`，原样摘录；前置排除条件）：

```java
if (mCreatedByOrganizer || !isLeafTask()) {
    return false;
}
```

随后读取容器的 windowingMode、activityType，并调用 `DisplayContent.alwaysCreateRootTask`；后者的核心条件（同目录 `DisplayContent.java`，原样摘录）：

```java
return (activityType == ACTIVITY_TYPE_STANDARD || activityType == ACTIVITY_TYPE_RECENTS)
        && (windowingMode == WINDOWING_MODE_FULLSCREEN
        || windowingMode == WINDOWING_MODE_FREEFORM
        || windowingMode == WINDOWING_MODE_PINNED
        || windowingMode == WINDOWING_MODE_MULTI_WINDOW);
```

`isLeafTask()` 指没有直接子 Task，不是"不能有嵌入 TaskFragment"。root、leaf 是容器所处位置/内容的角色，不是两个不同类。

**home / recents 不是独立分区**，是同一 `TaskDisplayArea` 下不同 `activityType` 的 root task。分区树由 `DisplayAreaPolicy.DefaultProvider` 搭建（默认一个 `"DefaultTaskDisplayArea"`）；home root task 有唯一性校验（`TaskDisplayArea.addRootTaskReferenceIfNeeded`，重复 add 抛异常），Z 序规则 `Dream > PiP > always-on-top > 普通`（`findPositionForRootTask` 注释）。

:::: {.callout .ok}
**结论**：普通全屏新任务在 TaskDisplayArea 下创建 root Task，直接当 leaf 用。嵌入或 Organizer 场景还可以有子 Task/TaskFragment。是否套娃取决于真实父容器和 `canReuseAsLeafTask` 条件。
::::

<span id="流程-2resume-pause-交接前台切换的核心协议"></span>

# 流程 2：resume / pause 交接

当前基线的普通恢复链：

```
RootWindowContainer.resumeFocusedTasksTopActivities
  → Task.resumeTopActivityUncheckedLocked（mInResumeTopActivity 重入保护）
    → Task.resumeTopActivityInnerLocked（forAllLeafTaskFragments：先其它可恢复区，最后 top 区）
      → TaskFragment.resumeTopActivity（容器恢复决策）
```

::: {.diagram caption="换幕协议：新 Activity 的 resume 必须等旧 Activity 的 pause 回执"}
```mermaid
sequenceDiagram
    participant SRV as system_server（TaskFragment）
    participant OLD as 旧 activity 进程
    participant NEW as 新 activity 进程

    SRV->>SRV: resumeTopActivity(next)
    SRV->>SRV: allPausedActivitiesComplete()？<br/>有正在谢幕的 → 放弃本次
    SRV->>SRV: pauseBackTasks(next)<br/>暂停不再满足恢复条件的旧 Activity
    SRV->>OLD: startPausing → setState(PAUSING)<br/>schedulePauseTimeout(500ms)
    SRV->>OLD: PauseActivityItem（ClientTransaction）
    Note over SRV: 发起了 pause → 本次 resume 立刻放弃<br/>顺手提升 NEW 进程优先级
    OLD->>OLD: onPause
    OLD->>SRV: ActivityClient.activityPaused（回执）
    alt 500ms 超时未回执
        SRV->>SRV: activityPaused(true) 走同一条完成路径
    end
    SRV->>SRV: completePause(true) → 重新 resumeFocusedTasksTopActivities
    SRV->>SRV: setState(RESUMED)（先记账！）
    SRV->>NEW: ResumeActivityItem（需要新建/重建实例时<br/>LaunchActivityItem + 同事务）
    SRV->>SRV: completeResumeLocked<br/>scheduleIdleTimeout(10s)
    NEW->>NEW: onResume<br/>新实例应可见且未添加窗口时 wm.addView
    NEW->>SRV: 主线程空闲 Idler → activityIdle
    SRV->>SRV: activityIdleInternal：idle=true<br/>处理待 stop/finish 名单
```
:::

| 步骤 | 方法 / 调用点 | 做了什么、为什么 |
|---|---|---|
| 1 | `RootWindowContainer.resumeFocusedTasksTopActivities` | 逐 display 逆序处理；每个 display 兜底"至少一个 home/resumed"；target root task 先单独 resume 一次避免二次启动失败 |
| 2 | `Task.resumeTopActivityUncheckedLocked` | `mInResumeTopActivity` 重入保护——同一时刻只允许一条 resume 递归链 |
| 3 | `Task.resumeTopActivityInnerLocked` | `forAllLeafTaskFragments`：**先**恢复其它可恢复 leaf，**最后**恢复 top 所在的——保证焦点区最后定 |
| 4 | `TaskFragment.resumeTopActivity` | 三道闸：`allPausedActivitiesComplete` 前置检查 → `pauseBackTasks` + `startPausing` → `pausing==true` 就提前返回 |
| 5 | `TaskFragment.startPausing` | `setState(PAUSING)` + `schedulePauseTimeout`（`PAUSE_TIMEOUT = 500ms`）；同时 `mTransitionController.setReady(this, false)`——pause 期间 transition 视为未就绪 |
| 6 | `TaskFragment.completePause(true)` | 回执驱动：清 pausing 状态、恢复 transition ready、**回头重新调 `resumeFocusedTasksTopActivities`** |
| 7 | `TaskFragment.resumeTopActivity`（继续） | `setState(RESUMED)` **在** `ClientLifecycleManager.scheduleTransactionItem(ResumeActivityItem)` 之前；pending 按应用线程 Binder 合并，布局期间可由 `RootWindowContainer.performSurfacePlacement` flush |
| 8 | `ActivityRecord.completeResumeLocked` | 挂 `IDLE_TIMEOUT = 10s` 闹钟；正常路径由应用主线程空闲时的 `ActivityThread.Idler.queueIdle` 主动上报 `activityIdle` |
| 9 | `ActivityTaskSupervisor.activityIdleInternal` | `idle=true`；全部 resumed 都 idle 时释放 launch wakelock、触发 GC 与 Recents 空闲回调；**借这个窗口把 `mStoppingActivities` 真正 stop、`mFinishingActivities` 真正 finish** |

`TaskFragment.resumeTopActivity`（`services/core/java/com/android/server/wm/TaskFragment.java`，原样摘录；前置闸门）：

```java
        if (!skipPause && !mRootWindowContainer.allPausedActivitiesComplete()) {
            // If we aren't skipping pause, then we have to wait for currently pausing activities.
            ProtoLog.v(WM_DEBUG_STATES, "resumeTopActivity: Skip resume: some activity pausing.");
            return false;
        }
```

后续 `pauseBackTasks(next)` / `startPausing(...)` 若返回需要等待，函数提前返回；`completePause` 才重驱动普通恢复链。流程图画的是这一默认等待路径，不覆盖全部快通道。

**快通道例外**：新 Activity 的 `ActivityInfo.flags` 带 `FLAG_RESUME_WHILE_PAUSING` 且旧 Activity 不能进入 PiP 等条件满足时，设置 pauseImmediately/dontReport，服务端 `completePause(false, resuming)` 不等回执，但仍派发旧 Activity 的 pause。auto-PiP 还要求 task-switch PiP、userLeaving、遮挡与 auto-enter 等条件。Recents 的真实恢复调用可传 `skipPause=true`，它绕过前置等待和 pauseBackTasks，**不绕过本 TaskFragment 的 startPausing**。

**状态机**：`ActivityRecord.State` 枚举（`INITIALIZING/STARTED/RESUMED/PAUSING/PAUSED/STOPPING/STOPPED/FINISHING/DESTROYING/DESTROYED/RESTARTING_PROCESS`），唯一写入口 `setState(State, reason)`；写入后回调 `TaskFragment.onActivityStateChanged`，由它维护 `mResumedActivity/mPausingActivity`、把 task 加入 RecentTasks、触发 topResumed 更新与 OOM 更新。主要迁移：

| 迁移 | 调用点 |
|---|---|
| → RESUMED | `TaskFragment.resumeTopActivity`；`ActivityTaskSupervisor.realStartActivityLocked`（冷启动，服务端补记账） |
| → PAUSING | `TaskFragment.startPausing` |
| → PAUSED | `TaskFragment.completePause`；失败兜底 `ActivityRecord.activityPaused` |
| → STOPPING/STOPPED | `ActivityRecord.addToStopping` 后在 idle 窗口下发（受 Transition 扣住，见流程 4） |
| → FINISHING/DESTROYING | `ActivityRecord.completeFinishing` / `destroyIfPossible` / `destroyImmediately`；finishing 的 `destroyed` 回执另做最终历史清理 |

**多窗口/多屏**：Android 16 支持同一 display 的多个可恢复 Activity 同时 RESUMED，包括分屏和可恢复的嵌入 TaskFragment。每个 leaf TaskFragment 的顶部还需满足可见、可聚焦、`ActivityRecord.shouldBeResumed` 等条件。`TaskFragment.canBeResumed` 要求 `VISIBLE`，不是所有可见状态；targetSdk < Q 的同进程多 resumed 还有兼容限制。`makeActiveIfNeeded` 分别选择 resume/pause/start，不能把非焦点可见 Activity 一概写成 STARTED。**top-resumed 的全局单一选择与窗口焦点另行维护**。

## 交接九阶段：服务端先记账，但不是无条件越过pause

**第 1 阶段：选定这次要恢复的范围。** 流程走到 `RootWindowContainer.resumeFocusedTasksTopActivities` 时，display、Task 树和 ActivityRecord 都已在手，但不要求每条 record 都有活进程。它先处理合格的 target，再遍历 display 上可聚焦、可见的 root。`Task.resumeTopActivityUncheckedLocked` 用 mInResumeTopActivity 防止递归重复进入。注意这不是“全系统只调用一个顶层Activity”：是 leaf 的 Task 走 inner 逻辑，不是 leaf 的就遍历合格的子 Task。

**第 2 阶段：leaf Task 挑选 TaskFragments。** `resumeTopActivityInnerLocked` 先检查系统 boot、readyToResume、mRemoving，再找可聚焦的 topRunningActivity；空 task 则找其它可恢复的位置。已有 topActivity 的那个 TaskFragment 留到最后处理，先遍历其它 canBeResumed 的 leaf TaskFragments。多个区域可以各自 RESUMED，但兼容/visibility 这些资格条件一个都不能删——“可见就恢复所有Activity”这个说法仍然是错的。

**第 3 阶段：过 pending pause 的门禁。** `TaskFragment.resumeTopActivity` 找到 next，检查 canResumeByCompat；如果 !skipPause 且 allPausedActivitiesComplete 不成立，就提前返回。Root 会扫描 top 的 pausing record——只要它还没到 PAUSED/STOPPED/STOPPING/FINISHING 这些可完成状态，就算“未完成”。这时 next 还没被设成 RESUMED。所谓“服务端先记账”，不是越过这道门禁的授权。

**第 4 阶段：暂停这次不该继续活跃的旧对象。** `pauseBackTasks` 处理其它不该保留的区域；当前 TaskFragment 若 mResumedActivity 非空，就调 startPausing。startPausing 记下 mPausingActivity 和 mLastPausedActivity，把旧 record 置为 PAUSING，安排 PauseActivityItem。如果还需要等，就暂停 key dispatch、schedulePauseTimeout，并在非睡眠的等待路径上把 Transition 标成 not ready。随后本次恢复直接返回，后面靠回执或超时重进——而不是让 system_server 阻塞着一直等 Binder。

**第 5 阶段：客户端处理 pause 并回报。** 应用主线程执行 PauseActivityItem，跑 onPause，并在正常需要报告的路径上回 activityPaused。服务端 `ActivityRecord.activityPaused` 先确认真实的 TaskFragment 和 pausing record，撤掉 timeout；确认匹配，才走 completePause(true, ...)。迟到或不匹配的回执走失败/状态修正路径——不能拿旧回执直接去暂停一个新的 next。

**第 6 阶段：500ms 看门狗和受控的快通道。** PAUSE_TIMEOUT 是 Handler postDelayed，不是硬实时的资源锁。超时触发的 runnable 还会检查 hasProcess，再调 activityPaused(true)，匹配后走完成路径。这条路不证明客户端的 onPause 真的结束了、独占资源真的释放了。skipPause 只绕过前置检查和 pauseBackTasks；本 TaskFragment 里的旧 resumed 仍可能走 startPausing。FLAG_RESUME_WHILE_PAUSING 要求旧对象不能进 PiP 等判断成立；设置了 pauseImmediately 之后，服务端 completePause(false, resuming) 不再等普通回执。进程不在/安排失败、已进 PiP、transient launch 的跳过，也都各有各的分支。

**第 7 阶段：completePause 清状态，重新驱动恢复。** completePause 清掉 mPausingActivity、把状态置为 PAUSED，再处理 finishing、可见性、stopping/key dispatch 和 Transition 相关的后续；resumeNext 为 true 时，回到 resumeFocusedTasksTopActivities。注意这不是在原来那个函数栈里继续执行到下一行，而是把当前树上的选择重新跑一遍。这期间 next、窗口可见性或焦点都可能变了，所以恢复逻辑要重新核验，不能拿最初那个可能过时的结论直接发 Resume。

**第 8 阶段：资格通过后，把 next 记成 RESUMED，再安排客户端。** 回到恢复分支、做完必要的配置/可见性处理之后，服务端先调 next.setState(RESUMED)；状态通知随之更新 TaskFragment.mResumedActivity 和相关进程/top-resumed 记录，然后才安排 ResumeActivityItem。新建/重建实例的场合另有 Launch 的组合；已有实例不用重新造 window。如果 schedule 失败，由后续的重启/状态修正路径接管。dump 里看到 RESUMED，可能暂时领先实际的 onResume。

**第 9 阶段：恢复回执和 idle 是两件后续的收尾事。** 客户端处理 resume，ActivityResumed 相关的回报确认恢复，主线程的 Idler 再上报 activityIdle；completeResumeLocked 负责安排 idle watchdog。idle 用来收尾 stopping/finishing、释放 launch wakelock 和做空闲工作，但它不等于窗口 first draw，更不等于 Shell 动画结束。就算新 Activity 已经 idle，还要看旧 Activity 是不是仍被 Transition 的等待条件扣着。

::: {.diagram caption="完整生命周期主要迁移：等待、恢复、停止与销毁不是同一个后台状态"}
```mermaid
stateDiagram-v2
  [*] --> INITIALIZING: 建ActivityRecord
  INITIALIZING --> STARTED: 客户端/服务端启动推进
  STARTED --> RESUMED: 资格通过，设置服务端账本/安排resume
  RESUMED --> PAUSING: startPausing，发pause item
  PAUSING --> PAUSED: 匹配回执/timeout/立即完成
  PAUSED --> RESUMED: 再次合格恢复
  PAUSED --> STOPPING: 不可见并进入待stop处理
  STOPPING --> STOPPED: stop回执/相应完成路径
  STOPPED --> STARTED: 重新可见/启动推进
  PAUSED --> FINISHING: finish且清理条件满足
  STOPPED --> FINISHING: finish
  FINISHING --> DESTROYING: 安排finishing destroy
  DESTROYING --> DESTROYED: destroyed回执/timeout清历史
  STOPPED --> DESTROYED: 非finishing客户端销毁，可保留record
  DESTROYED --> INITIALIZING: 保留记录后重建客户端实例
```
:::

该图展示主要迁移，不代替RESTARTING_PROCESS、异常回滚、PiP与配置relaunch全部路径。关键是**服务端record状态、客户端实例状态、窗口状态、Recents成员资格彼此独立**；DESTROYED不总意味着整个Task删除。

## top-resumed是另一份握手，不与pause共用回执

TaskFragment.setResumedActivity 更新完容器的 mResumedActivity 后，会调 ActivityTaskSupervisor.updateTopResumedActivityIfNeeded。Supervisor 取 getTopDisplayFocusedRootTask 及其 getTopResumedActivity：候选没变就直接短路；变了，就先给旧的 last-reported top 发 lost，再更新 mTopResumedActivity 候选。注意“**选中的候选**”和“**已经通知gained的对象**”之间，可以有一段等待期。

当前源码还有一个 fixRapidTopResumedSwitch 分支：它用 mWaitingTopResumedLostActivity 追踪真正等待 lost 的对象；基础分支用的则是 mTopResumedActivityWaitingForPrev。mLastReportedTopResumedActivity 用来避免对从未收到 gained 的中间候选乱发 lost。这个 feature flag 是否启用，属于运行时待验证。不能在文档里删掉这些状态之后，就宣称“候选一变就立即回调true”。

旧的 lost 安排成功后，就等回执，或者等约 500ms 超时；之后在 readyToResume 且没有旧对象还在等待时，才对当前候选调 scheduleTopResumedActivityChanged(true)。快速 A→B→C 切换时，B 可能只是个中间候选，实际并没收到 true；下一次允许 gained 的对象按当前候选 C 来。超时推进不保证 A 的资源已释放——应用的独占资源仍要靠实际的资源仲裁和错误处理。

::: {.diagram caption="top-resumed候选更新与客户端gained分开：快速切换不重放过时候选"}
```mermaid
sequenceDiagram
  participant S as ActivityTaskSupervisor
  participant A as 旧已报告top A
  participant B as 中间候选B
  participant C as 当前候选C
  S->>A: TopResumedActivityChangeItem(false)
  S->>S: 候选=B，等待旧lost回执/timeout
  S->>S: 快速切换候选=C<br/>B未必曾收到gained
  A-->>S: top状态释放回报
  Note over S: 或timeout推进；不证明A物理资源已释放
  S->>S: readyToResume且无旧等待？
  S->>C: TopResumedActivityChangeItem(true)
  Note over B: 不因“当过候选”就补发过时true
```
:::

# 流程 3：三层焦点链路

::: {.diagram caption="三条焦点链：窗口裁决 / 应用锚点 / 回传到 app"}
```mermaid
flowchart TB
    subgraph W["① 窗口焦点裁决（谁吃按键）"]
        WMSU["WMS.updateFocusedWindowLocked"]
        RWC["RootWindowContainer.updateFocusedWindowLocked<br/>逆 Z 序选 top focused display"]
        DCU["DisplayContent.updateFocusedWindowLocked<br/>findFocusedWindow 自顶向下"]
        IM["InputMonitor.requestFocus<br/>SurfaceControl.Transaction.setFocusedWindow"]
        WMSU --> RWC --> DCU --> IM
    end
    subgraph A["② 焦点应用（display 的锚点）"]
        RES["resume 路径 / setFocusedTask"]
        SFA["DisplayContent.setFocusedApp<br/>mFocusedApp = ActivityRecord"]
        IMS["InputMonitor.setFocusedAppLw<br/>IMS.setFocusedApplication"]
        TNC["Task.onAppFocusChanged<br/>→ TaskChangeNotificationController<br/>→ ITaskStackListener.onTaskFocusChanged"]
        RES --> SFA --> IMS
        SFA --> TNC
    end
    subgraph F["③ 焦点回传（到 app 进程）"]
        DISP["InputDispatcher 焦点变化"]
        CALL["InputManagerCallback.notifyFocusChanged<br/>→ WMS.reportFocusChanged"]
        EVT["app：InputChannel FocusEvent<br/>→ WindowInputEventReceiver.onFocusEvent"]
        ACT["ViewRootImpl.windowFocusChanged<br/>→ Activity.onWindowFocusChanged"]
        DISP --> CALL
        DISP --> EVT --> ACT
    end
    DCU -. mFocusedApp 参与剪枝：其下的窗口抢不到焦点 .-> SFA
```
:::

| 层 | 关键方法 | 规则 |
|---|---|---|
| ① 裁决 | `RootWindowContainer.updateFocusedWindowLocked` → `DisplayContent.updateFocusedWindowLocked` → `findFocusedWindow` | 自顶向下先检查 `canReceiveKeys()`，排除不满足条件的 IME 窗口。focusedApp 可聚焦、候选为非 starting 的 app 窗口时，`focusedApp.compareTo(activity) > 0` 可终止扫描 |
| ① display 级 | `topFocusedDisplayId` 推导 + `InputManagerService.setFocusedDisplay` | 窗口还没建好（app 未 addWindow）时，**靠 `mFocusedApp` 保住 display 焦点** |
| ② 锚点 | `DisplayContent.setFocusedApp`（唯一写入口） | resume 路径经 `setLastResumedActivityUncheckLocked`（transient 收集中跳过）；显式 API `setFocusedTask` 走 `moveFocusableActivityToTop` → `moveToFront` |
| ② 输入下发 | `InputMonitor.setFocusedAppLw` → `InputManagerService.setFocusedApplication` | app token 级：让 InputDispatcher 知道"该 display 的前台 app"；窗口级走 `SurfaceControl.Transaction.setFocusedWindow` |
| ③ 回传 | `WindowManagerService.reportFocusChanged` / `WindowState.reportFocusChangedSerialized` | 普通 Activity 的 onWindowFocusChanged 走 InputChannel FocusEvent：`WindowInputEventReceiver.onFocusEvent` → `windowFocusChanged` → `handleWindowFocusChanged` → `dispatchFocusEvent` → `DecorView.onWindowFocusChanged` → Activity 回调 |

**典型重算入口**：`addWindow` / `relayout`（首次）/ 窗口移除 / show-hide / 布局周期（`performSurfacePlacement` 两处延迟重算）/ **容器顺序变化**（`WindowContainer.positionChildAt` → `RootWindowContainer.onChildPositionChanged`——task 前后台切换就是从这里重算焦点）/ display 移除。

**焦点丢失场景**：`Task.moveToBack → positionChildAt(POSITION_BOTTOM)`（触发重算 + `updateTopResumedActivityIfNeeded`）；崩溃/finish 后 `Task.adjustFocusToNextFocusableTask`（无候选时 `clearPreferredTopFocusableRootTask`）；`ActivityRecord.onRemovedFromDisplay`（曾是 focused app 就清空）。

**兼容 fake focus 边界**：`ActivityThread.handleResumeActivity` 在相应兼容条件下可调用 `ViewRootImpl.dispatchCompatFakeFocus`，为未获焦分屏应用派发一对 fake true/false 来触发绘制。单看 onWindowFocusChanged 日志还不能证明 InputDispatcher 的真实焦点转移，需要对照 mCurrentFocus / 输入焦点事件。

## 焦点三链按对象和回调展开

**第一条链裁决实际的窗口。** 流程开始时，WMS 手里有 WindowState 树和容器 Z 序；mFocusedApp 可能已经指向新 Activity，但它的主窗口还没加进来。updateFocusedWindowLocked 从 Root 扫到 DisplayContent，找能收键的窗口；canReceiveKeys、可聚焦性、和 focused-app 的相对位置这些限制都参与裁决。选中 mCurrentFocus 之后，InputMonitor 去请求 focused window，事务交给输入系统。这时应用 View 内部的 focus 并不在 WMS 的镜像里——WindowState 不会记录某个 Button 的 Java 引用。

**第二条链下发应用锚点。** 恢复、或 moveToFront/setFocusedTask 的路径会更新 DisplayContent.mFocusedApp，并经 InputMonitor/IMS 设置 focused application。它只是让输入系统知道“该等哪个应用的窗口”，并不会凭空造出一个不存在的 focus window。候选还没有窗口时，这个锚点能避免按键按旧窗口错误派发，但输入侧可能进入 no-focused-window 等待；锚点不是“窗口已经ready”的证明。

**第三条链把最终的输入焦点回传到应用。** InputDispatcher 的焦点变化会向系统回 notifyFocusChanged/reportFocusChanged；普通客户端经 InputChannel 的 FocusEvent 收到，进 WindowInputEventReceiver.onFocusEvent，再经 windowFocusChanged、Handler、dispatchFocusEvent 传到 DecorView 和 Activity。这些回调不是 WMS 改树字段的同一时刻同步执行的，应用主线程上可能有延迟。ViewRoot 还可能先处理 pending focus 再派 key；当前车机的获焦 TouchMode 对账又发生在基础 focus 回调之后，详见02。

三条链的等待点不同：新应用被选为mFocusedApp不等于窗口加入快照；窗口被选中不等于应用callback已执行；callback为true也要防兼容fake focus与后续更快的焦点变化。排查至少记录display、focused app、实际window token、InputDispatcher焦点事件与客户端执行时间。

<span id="流程-4前后台可见性与-transition换场幕布"></span>

# 流程 4：可见性与 Transition

## 可见性三个账本怎样推进，而非一个boolean开关

流程开始时，ActivityRecord 已经在 Task 里，容器的遮挡计算能算出期望可见性，但它的客户端可能还没有新的 buffer。ensureActivitiesVisible 逐层遍历，结合容器 visibility、activity occlusion、用户/keyguard 等条件判断 shouldBeVisible。当前车机还在 ActivityRecord.shouldBeVisibleUnchecked 里加入了 presentation 遮挡：这属于项目扩展，不是所有 Android 都有的通用生命周期前提。

**requested 先变。** setVisibility/setVisibleRequested 表达的是服务端现在希望显示还是隐藏，Transition 可以收集这个变化。requested=false 不意味着 mVisible、client-visible 和显示像素已经同时变 false；requested=true 也不保证窗口已经 drawn。

**client-visible 是为了让绘制能发生。** 显示路径会及时 setClientVisible(true)，经 WindowToken/WindowState 通知应用，让它准备可见窗口并开始绘制。如果反过来先等首帧再通知 client visible，客户端不知道该绘制，就会形成等待循环。隐藏通知在 Transition/PiP 等路径上可以延迟，具体要看当前请求、后续 transition 和 defer-client-hide 条件。

**committed 在合适的事务阶段推进。** commitVisibility 更新服务端的 mVisible 和对应 surface 的可见性。在参与 Transition 的路径上，收集/BLAST sync 先处理窗口绘制和 post-draw transaction，再向 Shell 交 ready/finish 事务；可见的提交和隐藏的提交并不总在同一个函数、同一个时点发生。超时也能推动 ready，这不证明新像素已经 present。

**stop 又是后续的生命周期工作。** makeInvisible 通常先 setVisibility(false)，再按当前状态 addToStopping；processStoppingAndFinishingActivities 挑出可以下发 stop 的对象。还在 inTransition 且 Task 未 force-hidden 时，普通对象要等待；关机、pinned force-hidden 等分支则可以继续。把“requested=false”“client收到隐藏”“onStop已完成”合并成一句“进后台”，会丢掉最重要的异步状态信息。

### force-hidden、截图freezer、进程freezer分别改变谁

force-hidden 改的是容器的可见性裁决：组织者 WCT 的 hidden 请求可以通过对应 flag 让 getVisibility 返回 INVISIBLE，随后触发生命周期重算。它没有直接冻住应用线程，也不等于把 Task 从 mChildren 里删掉。解除 hidden 时还要重新判断遮挡、焦点资格和显示请求，不是恢复所有旧状态的快照。

截图 freezer 是 Transition 为了维持某个画面/动画几何而创建的 snapshot 层和 leash，动画操作的是表面；应用本身可能还在继续执行和绘制。快照撤掉要靠 Transition 收尾/清理，这不证明任务的 onStop 已执行，也不证明进程被调度冻结。

进程 freezer 是 AMS/CachedAppOptimizer 对符合 cached 条件的进程实施的 binder/cgroup 冻结，作用对象是进程。前台/可见活动通常会让进程不满足 cached 冻结资格，但资格更新和解冻之间有异步边界。不能把“画面还显示快照”当成活进程可见，更不能把“可见像素意味着永远不可能见到冻结过渡”当成绝对断言。Task snapshot、force-hidden 和 process freeze 的日志要各查各的。


**可见性裁决**（自上而下逐层下推）：

```
RootWindowContainer.ensureActivitiesVisible
  → DisplayContent.ensureActivitiesVisible（逐 root task）
    → Task.ensureActivitiesVisible（forAllLeafTasks）
      → TaskFragment.updateActivityVisibilities
        → EnsureActivitiesVisibleHelper.process（逐 activity 判决）
```

容器可见性三态（`TaskFragment.getVisibility`）：

| 态 | 含义 | 后果 |
|---|---|---|
| `VISIBLE` | 没被挡/被半透明挡 | `canBeResumed` 为真（可以 resume） |
| `VISIBLE_BEHIND_TRANSLUCENT` | 被半透明全屏容器挡住 | **可见但不允许 resume**；Transition 结束时会补 `startPausing` |
| `INVISIBLE` | 被不透明全屏容器挡住 / force-hidden / LockTask 不许可 | `makeInvisible`；任务**仍留在栈里**（位置不变），只是 `mVisibleRequested=false` |

三个"可见"标志要分清：`mVisibleRequested`（期望态，Transition 一开始就变，`ActivityRecord.setVisibleRequested` 是唯一写点）、`mVisible`（提交态，几乎只由 `commitVisibility` 翻转）、`mClientVisible`（是否已通知 app 端，`WindowToken.setClientVisible` → `WindowState.sendAppVisibilityToClients`）。

::: {.diagram caption="可见性变化的提交协议：新画面先有内容，旧画面后撤"}
```mermaid
sequenceDiagram
    participant WM as wm（ensureActivitiesVisible）
    participant TR as Transition
    participant SE as Shell（SystemUI 播动画）
    participant APP as app 进程

    TR->>TR: startCollecting（开始同步组，普通收集超时 5000ms）
    WM->>TR: collect 参与者 → BLASTSyncEngine.addToSyncSet<br/>setVisibleRequested(true/false)（期望态）
    WM->>APP: 显示请求及时 setClientVisible(true)<br/>允许 app 准备绘制
    TR->>SE: requestStartTransition（ITransitionPlayer）
    APP->>WM: 绘制同步结果：IWindowSession.finishDrawing<br/>携 post-draw transaction / seqId
    WM->>TR: WindowState.finishDrawing 推进 sync 状态<br/>符合条件时 onSyncFinishedDrawing
    TR->>TR: allReady → onTransactionReady
    TR->>TR: commitVisibleActivities<br/>可见者：commitVisibility(true)（mVisible 翻转，随首帧同事务）
    TR->>SE: onTransitionReady(token, info, transaction, finishTransaction)
    SE->>SE: 播动画（提交 SF）
    SE->>TR: WindowOrganizerController.finishTransition
    TR->>TR: finishTransition → 满足条件的不可见者提交隐藏<br/>重检部分延迟 pause / stop
    Note over WM,TR: 普通切换的 pause 可早于动画结束<br/>同步完成不等于首帧已呈现；超时也可推进
```
:::

| 步骤 | 方法 / 调用点 | 做了什么、为什么 |
|---|---|---|
| 1 | `EnsureActivitiesVisibleHelper.process` | 用累积器 `mBehindFullyOccludedContainer` 传播"其后全被挡"；逐 activity 判决 |
| 2 | `ActivityRecord.setVisibilityInner` | visible=true **立刻** `setClientVisible(true)`（不告诉应用就永远等不到首帧）；visible=false 延迟提交 |
| 3 | `Transition.startCollecting` | `mSyncId = mSyncEngine.startSyncSet(...)`——从这一刻起参与者子树的表面操作全走 sync transaction |
| 4 | `BLASTSyncEngine` / `WindowContainer.prepareSync` / `WindowState.prepareSync` | 通用容器本身可 READY，待子节点；需绘制的 WindowState 进入 WAITING_FOR_DRAW，经 seqId / finishDrawing 推进。壁纸、非生命周期管理的不可见窗口等有例外，超时也可继续 |
| 5 | `Transition.onTransactionReady` | 可见者 `commitVisibility(true)` 与首帧同一事务提交；`mFinishTransaction` 留给 shell 播完再执行 |
| 6 | `Transition.finishTransition` | 按结束时预期/当前请求可见性、后续 transition 和 PiP 等条件提交隐藏；可补处理部分 pause/stop |

**stop 等待的关键判断**：`ActivityTaskSupervisor.processStoppingAndFinishingActivities`（`services/core/java/com/android/server/wm/ActivityTaskSupervisor.java`，原样摘录）：

```java
final boolean animating = s.inTransition()
        && s.getTask() != null && !s.getTask().isForceHidden();
```

仍在 transition 的普通任务会暂留 stopping 名单；force-hidden、关机、pinned-task 隐藏等分支可继续处理。所以"onStop 等动画"是受条件约束的规则，不是无例外保证；同步/动画超时也不能保证像素已经呈现。

**top app 与进程前后台联动**：

```
TaskFragment.setResumedActivity
  → ActivityTaskSupervisor.updateTopResumedActivityIfNeeded（幂等短路 + 四重门槛）
    → ActivityTaskManagerService.updateTopApp（mTopApp = top.app，进程级）
      → ProcessStateController.setTopProcessAsync → setTopProcess
      → OomAdjuster.applyOomAdjLSP → THREAD_GROUP_TOP_APP + THREAD_PRIORITY_TOP_APP_BOOST
```

| 环节 | 要点 |
|---|---|
| topResumed 派发 | `ActivityRecord.scheduleTopResumedActivityChanged` → `TopResumedActivityChangeItem` → `Activity.onTopResumedActivityChanged`；通常等待旧 top 的 lost 回执，**500ms 超时也可推进** |
| wm→AMS 桥 | `ActivityRecord.setState` → `app.updateProcessInfo` → `WindowProcessListener`（实现者是 AMS 的 `ProcessRecord`）→ `updateLruProcessLocked` + `updateOomAdjLocked` |
| 进程状态归并 | `WindowProcessController.computeProcessActivityState` 把进程内所有 activity 归并成 flag（`HAS_RESUMED/IS_VISIBLE/IS_STOPPING/PERCEPTIBLE_FREEFORM`，低 16 位存 `minTaskLayer`）→ `setActivityStateAsync` |
| 降级 | WMS 更新 `ActivityTaskManagerService.mDemoteTopAppReasons`（如通知栏展开），`useTopSchedGroupForTopProcess()` 按原因决定 top 调度待遇；这本身不等于发一次 onPause 或 top-resumed=false |
| 状态归并不是一对一 | `OomAdjuster` 的 pause / **stopping** 分支可提升到 PERCEPTIBLE；可恢复的非 top 分屏可获 TOP_APP 调度，近期使用的可见 freeform 也可获此组。`mTopApp` 全局单一，不代表只有一个进程能获较高调度组；还会合并服务/绑定等状态 |

## 进程top、UID与调度组是生命周期的消费者，不是镜像

ActivityRecord 关联上 WindowProcessController 之后，状态变化可以更新进程的 activity flags 和 LRU/OOM 信息；Supervisor 更新 top-resumed 候选，又经 ATMS.updateTopApp 选出进程级的 mTopApp。当前实现把相关进程状态操作交给 ProcessStateController 的异步接口，最终在 AMS 侧更新 top process 并做 OomAdjuster 决策。也就是说：WMS 全局树锁下的状态选择，和 AMS 里实际的线程调度更新，并不是一次跨子系统的原子提交。

一个进程可以承载多个 Task 里的 Activity，一个 UID 又可以包含多个进程。进程内的 activity 状态会被归并，UID 的重要性/可见性等也按相关进程汇总。所以不能拿某个 Activity 的 onPause 推导整个 UID“退后台”，也不能因为一个 UID 里有 top 进程，就说它所有进程都拿到了相同的 sched group。服务/绑定、可感知状态和 freeform 等还会影响优先级。

mDemoteTopAppReasons 控制 top 进程的调度待遇，比如通知栏展开就是一类原因；它可以不派 onPause，也不要求 mTopResumedActivity 立刻变化。反过来，多个合格的 multi-resume/可见进程都可能拿到较高的调度组——即使全局 mTopApp 只有一个。排查时要把 mTopApp、process state/adj、UID 归并和实际的线程/cgroup 分开看，不要把“一个前台应用”当成完整的性能解释。

# 流程 5：Home / Recents / 销毁

## 七种场景分别走哪些清理门

**场景 1：Home 盖住旧 Task。** Home 的启动或移前改变容器 Z 序，新的 Home 和旧 Task 一起参加可见性/Transition 裁决。旧 Task 可能还在原来的容器里，只是被遮挡并进入 pause/stopping；Home 键不会自动把它从 RecentTasks、Activity 历史或进程列表里删掉。下次返回时仍然可以复用它。

**场景 2：moveTaskToBack。** 这个 API 要求把整个 task 移后：Task.moveToBack 执行 positionChildAt，并调整 focused root、top-resumed 等。Organizer 创建的 task 有特殊的排序路径，不能承诺所有调用都落到同一个绝对底部。移动完成也不等于 finish——客户端的 onStop 还是要看遮挡、状态和 Transition 的等待条件。

**场景 3：加入 Recents。** RecentTasks.add 按任务策略维护名单，inRecents 是成员资格。active time/任务回顶、启动和焦点变化都可能驱动名单更新；但这份名单不是“当前活进程集合”，snapshot 也不是实时的客户端窗口。不能因为 Recents 卡片还看得见，就推导 Activity 仍 RESUMED 或进程未死。

**场景 4：从 Recents 唤起。** startActivityFromRecents 定位 Task、移动/恢复，并重新走必要的进程/Activity 启动路径。活着的客户端可以继续用，已死的客户端可以重建，taskId 和历史归属都可以保留。普通恢复走默认门禁，skipPause 这类特殊调用要看参数——不能机械地重播最初冷启动时的那一整套 new 对象。

**场景 5：finishing 的销毁。** finishIfPossible/completeFinishing 先处理结果、可见性和下一个对象，再走 destroyIfPossible。如果最后一个 Activity 盖在空的 Home 上，可以 addToFinishingAndWaitForIdle 等一等，避免黑屏。destroyImmediately 也不是同步的 onDestroy：有进程时安排 DestroyActivityItem，finishing 的对象进入 DESTROYING，等 destroyed 回执或超时再 removeFromHistory，清掉 token、结果和进程关联。

**场景 6：非 finishing 的销毁或进程死亡。** 非 finishing 的 destroy 可以把状态置成 DESTROYED，同时保留 record/Task 供重建；handleAppDied 还会按 saved-state、finishing 和重复失败等策略决定记录去留。进程退出不等于删除 Recents；record 保留也不等于旧的 Java Activity 对象还活着。恢复靠的是服务端记录和保存的状态，不靠旧的 View 引用。

**场景 7：显式移除任务/Recents 成员。** removeTask 区分 removeFromRecents 与 killProcess 等选项；Task.removedFromRecents 清掉成员资格、持久化、affiliate 链/快照等，但这个方法本身不会无条件销毁所有 Activity。上层的移除可以组合窗口树删除、Activity 清理和符合条件的进程杀除，执行范围受共享进程、其它活动和策略约束。不能说“卡片移除就保证整个应用所有进程立即死”。

下面的表格用来查调用入口；要判断一次操作到底做到了哪一步，得分开查五份状态：WM 容器、ActivityRecord、客户端实例、进程和 Recents。


| 场景 | 链路 |
|---|---|
| Home 键 | `PhoneWindowManager.startDockOrHome` → `ActivityTaskManagerInternal.startHomeOnDisplay` → `RootWindowContainer.startHomeOnTaskDisplayArea` → `ActivityStartController.startHomeActivity`；普通路径把 Home 放前，**旧任务被遮挡不等于被移到绝对底部，更不等于被删除** |
| moveTaskToBack | `Activity.moveTaskToBack` → `Task.moveTaskToBack → moveToBack`：`positionChildAt(POSITION_BOTTOM)` + `updateLastFocusedRootTask`；随后把新 top 设为 focused app 或重新 resume |
| 进 Recents | 三个时机：启动时立即（`ActivityStarter.startActivityInner` 里 `mRecentTasks.add(startedTask)`）、焦点切换时（`setLastResumedActivityUncheckLocked`）、task 回顶时（`Task.updateTaskMovement`） |
| Recents 唤起 | 系统侧 `ActivityTaskManagerService.startActivityFromRecents` / `ActivityStartController.startActivityFromRecents` 恢复目标 Task；进程或客户端实例已死时仍可重新启动 |
| finish 清理 | `ActivityRecord.finishIfPossible` → `completeFinishing` → `destroyIfPossible/destroyImmediately`；finishing 的 `destroyed` 回执/超时再清历史与进程关联 |
| 非 finish 销毁 / 进程死亡 | `ActivityRecord.destroyImmediately` 可置 DESTROYED 而保留历史；`handleAppDied` 按 saved state、finishing、反复失败等决定保留或移除 |
| 移除最近任务 | `ActivityTaskSupervisor.removeTask` 区分 `killProcess` 与 `removeFromRecents`；RecentTasks trim 的 `wasTrimmed=true` 回调又可移除活动 Task |

**TaskOrganizer 的介入时机**：`TaskOrganizer.registerOrganizer` 经 `TaskOrganizerController.registerTaskOrganizer` 同步返回存量的 `TaskAppearedInfo`。新任务要有 organizer、未被 defer，且属于 mCreatedByOrganizer 或（已有 surface 且 hasBeenVisible），才满足 `taskAppearedReady`。后续事件在 placement 之后批量派发。

**三类"冻结"不要混为一谈**：

| 机制 | 是什么 | 触发者 |
|---|---|---|
| force-hidden | `TaskFragment.setForceHidden(FLAG_FORCE_HIDDEN_FOR_TASK_ORG, …)`：立即可见性 INVISIBLE、触发生命周期重算 | shell 的 `WindowContainerTransaction` `CHANGE_HIDDEN`；PiP 退出的 workaround |
| 截图 leash | `Transition` 的 `IContainerFreezer`/`ScreenshotFreezer`：换场用的快照层，不是 task freeze | Transition 内部 |
| 进程冻结 | cgroup v2 freezer + binder 冻结（`CachedAppOptimizer.freezeAppAsyncLSP`），作用对象是**进程**不是 task | AMS/OomAdjuster：按cached及其它资格判断；活跃/可见活动通常阻止cached冻结，资格更新/解冻仍有异步边界，截图可见不证明活客户端可见 |

## 生命周期、线程与性能

- **线程**：容器树与生命周期状态的关键写入受 system_server 的 `mGlobalLock` 保护。Binder 调用方、Handler/布局入口都可能进入临界区。`ClientLifecycleManager` 按应用线程 Binder 合并 pending item，布局/遍历期间可 flush。
- **超时清单**（全是兜底，正常路径靠回执）：pause 500ms、topResumed lost 500ms、idle 10s、transition 收集 5000ms/CHANGE 2000ms、BLAST sync commit 超时（打 "Application ANR likely to follow" 后继续）。
- **重入保护**：`Task.mInResumeTopActivity`（resume 递归）、`mTaskSupervisor.inActivityVisibilityUpdate()`（可见性重算）、`allPausedActivitiesComplete`（交接闸门）。
- **开销热点**：`ensureActivitiesVisible` 沿相关任务/Activity 容器遍历，成本随参与的子树和可见性变化增长；`beginActivityVisibilityUpdate` 这类批会话可以合并进程状态更新，但不能据此宣称所有调用严格只算一次，或统一是 O(task × activity)。`findFocusedWindow` 沿 Z 序自顶向下扫描，早停和策略条件会影响实际工作量。
- **快照**：task 转不可见时 `TaskSnapshotController.recordSnapshot`（transition 开始前抓，bounds 变了的跳过）；睡眠前 `snapshotForSleeping`；可见时反向删除旧快照。

# 应用与适用场景

## API 速查

| API | 作用 | 注意点 |
|---|---|---|
| `ActivityTaskManagerService.setFocusedTask(taskId)` | 系统侧把某个 task 拉焦点（记录 `TRANSIT_TO_FRONT`） | 系统权限；内部最终 `resumeFocusedTasksTopActivities` |
| `Activity.moveTaskToBack` / `Task.moveToBack` | 把整个 task 压到 Z 序底（不是 finish） | 组织者创建的 task 走 `positionTaskBehindHome` |
| `Activity.onTopResumedActivityChanged(boolean)` | 收到/失去"最前"生命周期态 | 有幂等短路与 lost 回执握手，不会重复回调 |
| `Activity.onWindowFocusChanged(boolean)` | 窗口焦点变化 | 走 InputChannel FocusEvent，**与 topResumed 不是一回事** |
| `ITaskOrganizer.onTaskAppeared/onTaskInfoChanged/onTaskVanished` | shell 接管 task | 普通任务要等首次可见才 appear；`mTaskAppearedSent` 为 false 时 info 变更也被跳过 |
| `WindowContainerTransaction`（`setHidden`/`setBounds`/`setWindowingMode`） | shell 操控 task 几何与可见性 | `CHANGE_HIDDEN` → `setForceHidden`，会触发生命周期重算 |
| `ActivityManager.getRecentTasks` / `ActivityTaskManagerService.startActivityFromRecents` | 候场名单查询/唤起 | 权限收紧：应用只能看到自己的 |
| `dumpsys activity activities` / `dumpsys window` | 观测分层状态 | resumed/top-resumed、requested/committed 可见性、`mCurrentFocus`、`mFocusedApp`、`mTopApp` 各查各的 |

## 典型用法

系统侧（shell/特权 app，需 MANAGE_ACTIVITY_TASKS 和平台 API）监听任务进出：

```java
private final TaskOrganizer mTaskOrganizer = new TaskOrganizer() {
    @Override
    public void onTaskAppeared(ActivityManager.RunningTaskInfo ti, SurfaceControl leash) {
        // ti 是任务信息镜像；leash 用于该任务的表面操作。
    }
    @Override
    public void onTaskInfoChanged(ActivityManager.RunningTaskInfo ti) { }
    @Override
    public void onTaskVanished(ActivityManager.RunningTaskInfo ti) { }
};

private void registerTaskOrganizer() {
    for (TaskAppearedInfo info : mTaskOrganizer.registerOrganizer()) {
        mTaskOrganizer.onTaskAppeared(info.getTaskInfo(), info.getLeash());
    }
}
// 对应解绑：mTaskOrganizer.unregisterOrganizer();
```

返回的存量任务要主动处理，不能等系统再次回调；新任务按 ready 条件回调。

应用侧感知前后台：

```java
// 全局 top-resumed 提示；不是"每次 onResume 必然 true"。
@Override
public void onTopResumedActivityChanged(boolean isTopResumed) {
    // 可尝试获得/释放独占资源；须处理资源忙、异常和超时交接。
}

@Override
public void onWindowFocusChanged(boolean hasFocus) {
    // 窗口输入焦点语义；分屏另一边获焦时可为 false，
    // 本 Activity 仍可能 RESUMED，不应在这里伪造 onPause。
}
```

## 适用场景

| 场景 | 为什么适合 | 真实使用者 |
|---|---|---|
| 系统级多任务 / 分屏 | Task 是整组操作单位，TaskOrganizer 和 WindowContainerTransaction 提供任务管理接口 | `ShellTaskOrganizer.registerOrganizer`、`StageCoordinator` 分屏焦点路径 |
| 前台切换的性能联动 | top app 判定直连 OOM adj 与 cgroup | `OomAdjuster.applyOomAdjLSP`、`CachedAppOptimizer` |
| 多屏 / 分屏交互 | 可按 display 遍历恢复，同屏也允许 multi-resume | `RootWindowContainer.resumeFocusedTasksTopActivities`、`DisplayContent.hasOwnFocus` |
| 输入安全 | focusedApp 剪枝保证"窗口之下的 app 抢不到焦点" | `DisplayContent.findFocusedWindow` 的 `focusedApp.compareTo` 分支 |
| 嵌入式跨应用窗口 | TaskFragment 就是嵌入容器，焦点/生命周期/transition 全套继承 | `TaskFragmentOrganizerController`、`TaskFragment.isEmbedded` |

## 不适用场景与替代方案

| 场景 | 为什么不适合 | 改用什么 |
|---|---|---|
| 应用想"抢焦点" | A16 没有应用可用的 `setFocusedWindow`；焦点是系统裁决 | 让用户交互触发；嵌入窗口场景用 `grantEmbeddedWindowFocus` |
| 应用想知道"别的应用在前台吗" | `getRecentTasks`/task 信息受权限收紧 | 自己的 `onTopResumedActivityChanged` + `ProcessLifecycleOwner` |
| 拿 task 当"数据容器"存业务状态 | Task 是容器账本，重建后内容不保证 | `SavedStateHandle`/`onSaveInstanceState` |
| 想冻住自己的界面省电 | 进程冻结只对 CACHED 进程，前台 app 冻不了 | 正常走 onStop + 缓存优化 |

## 常见坑与排查

| 现象 | 原因 | 解决 |
|---|---|---|
| "onStop 迟迟不来" | 该 activity 参与了还没播完的 Transition（`inTransition()` 为真，`processStoppingAndFinishingActivities` 跳过它） | `dumpsys window` 查 transition 状态；通常是新 app 首帧没出 |
| "服务端显示 RESUMED 但 app 还没跑 onResume" | 设计如此：`setState(RESUMED)` 先于 `scheduleTransactionItem`，回执只做收尾 | 按 `ResumeActivityItem.postExecute` 的 `activityResumed` 对时间轴 |
| "分屏另一边可见却不响应按键" | 窗口焦点与生命周期不同；那边可仍是 RESUMED，但不是 focused window | 先查 mCurrentFocus / 窗口输入策略 |
| "被半透明界面盖住后不 resume 了" | `VISIBLE_BEHIND_TRANSLUCENT` 态 `canBeResumed == false`（可见 ≠ 可 resume） | 正常；等遮挡物消失后重算 |
| "按旧记忆找 addActivity / setTaskFrozen / ActivityRecord.reportFocusChanged" | 当前基线对应调用路径已变 | 按表中真实符号检索 |

# 🤔 苏格拉底提问

### 基础检验

**Q1 [概念澄清/L1]**："Task 在前台"到底是什么意思？请说出至少三个不同层面。

<details>
<summary>💡 参考思路</summary>

至少分生命周期（ActivityRecord.mState 与 TaskFragment.mResumedActivity）、可见性（requested/committed/client-visible）、焦点（DisplayContent.mFocusedApp/mCurrentFocus）、调度（ATMS.mTopApp）。还须单独看全局 `ActivityTaskSupervisor.mTopResumedActivity`：分屏两个 Activity 可同时 RESUMED，但只有一个获全局 top-resumed 提示，输入焦点另选。通知栏调度 demote 又不等于生命周期切换。它们有相互驱动的调用链，却不是彼此的别名。

</details>

**Q2 [假设探查/L2]**："一个应用对应一个 task"这个假设成立吗？

<details>
<summary>💡 参考思路</summary>

不成立。一个应用可因 NEW_TASK/MULTIPLE_TASK、文档任务等拥有多个任务，一个普通任务也可包含来自不同应用的 Activity；embedding 又允许同 task 下多 TaskFragment。root Task 与 leaf Task 是同类角色，root 可以本身就是 leaf。也不要补上"一任务一活进程"假设：进程死亡可保留恢复记录/Recents，非 finish 的客户端销毁可留历史；最后 finish 后 WM 容器与 Recents 是否都删除仍取决于复用、Organizer、auto-remove 等策略。

</details>

### 进阶追问

**Q3 [因果追问/L3]**：如果去掉 `allPausedActivitiesComplete` 这道闸门，会发生什么？

<details>
<summary>💡 参考思路</summary>

不能用"两个 Activity 同时 RESUMED"证明错误——multi-resume 本来允许。这道闸门解决的是**需要暂停的旧 Activity 尚未完成 pause 时，默认不要继续普通恢复交接**。绕过它会减少旧客户端清理工作完成后再启动新生命周期的顺序约束，资源/应用侧假设更难成立；却不会自动撤销已经发送的 PauseActivityItem，也不能据此推导焦点 token 永久失配。源码已提供 `skipPause`、立即 pause/auto-PiP 等受控例外。

</details>

**Q4 [边界测试/L4]**：什么情况下 `onWindowFocusChanged` 与 `onTopResumedActivityChanged` 会不一致？

<details>
<summary>💡 参考思路</summary>

例如可聚焦的系统对话框拿走窗口焦点而不改变全局 top-resumed 选择；或服务端已选新 top-resumed，客户端窗口还未登记/接到 FocusEvent。分屏点击另一边可能同时更新两者，却没有跨两条异步通道的原子回调保证。top-resumed lost 在 500ms 超时后也可交接，不证明旧 app 已释放资源。

</details>

**Q5 [关联迁移/L5]**：`View.requestFocus`（View 级焦点）和本文的窗口/task 焦点是什么关系？

<details>
<summary>💡 参考思路</summary>

View 焦点是 app View 树内部状态（`View.findFocus`/ViewGroup 的 focused child），**WindowState 不保存某个 Java View 的镜像**。窗口失焦后，View 仍可保留内部 focus，requestFocus 也不保证本窗口获全局输入焦点；系统按窗口/焦点应用与策略裁决实际输入去向。`ViewRootImpl.dispatchFocusEvent` 通知树窗口焦点变化，`DisplayContent.findFocusedWindow` 在相应分支做 focusedApp 剪枝。

</details>

### 思想实验 🧪

分屏下两个应用的 task 都可见，各自的 top activity 分别处于什么状态？谁收到按键？

<details>
<summary>💡 参考思路</summary>

普通支持 multi-resume 的分屏中，两个可见、可聚焦、满足恢复条件的顶部 Activity **都可以 RESUMED**，分别记在各自 TaskFragment；全局 top-resumed 仍只选一个。按键按 focused window/输入策略去向，不会因为两个 resumed 就广播给两边。用户点击另一半可经 `InputManagerCallback.onPointerDownOutsideFocus` 驱动 task 焦点切换，不必让原侧 onPause。半透明遮挡、非 focusable、targetSdk < Q 同进程兼容限制等可使某侧不能 resume。

</details>

### 终极问题 🏆

**Q6 [反向论证/L6]**：有人说"resume、焦点、top app 本来就是一件事，合成一个状态、一次派发不是更简单吗？"——用本文的源码事实反驳。

<details>
<summary>💡 参考思路</summary>

三者的**单位、消费者与完成事件**不同。`TaskFragment.resumeTopActivity` / ActivityRecord.mState 管客户端生命周期，可同屏 multi-resume；`updateTopResumedActivityIfNeeded` 选择一个全局 top-resumed 并做 lost 回执/超时握手；`findFocusedWindow` 与 InputMonitor 管实际窗口输入；`updateTopApp` / OomAdjuster 管进程调度，还合并非 Activity 因素。

若合成一个状态，就无法表达"两个分屏 Activity 都 RESUMED、只一个 top-resumed、系统对话框吃键"或"通知栏只 demote 调度策略"。服务端记账、客户端回调、输入焦点事务及画面呈现又没有同一个原子完成点；分开才可描述这些合法边界。更进一步，finish/onDestroy、进程退出、WM Task 移除和 Recents 删除也都是不同单位，不能由一个"退后台"状态顺带全部删除。

</details>

# 🗺️ 知识地图

### 一句话总结

> Task 管理就是在一棵 WindowContainer 树上做四个裁决（归属/可见/活跃/输入调度），每个裁决都遵循"服务端先记账、回执驱动下一步、超时兜底、事务同步画面与生命周期"。

### 三个核心要点

1. **一棵树 + 分层状态**：root/leaf Task 不一定两层，ActivityRecord 可直接挂 Task 或嵌入 TaskFragment；生命周期、可见性、top-resumed、窗口焦点、进程调度各自记账，不能互作别名。
2. **多恢复 + 分层交接**：同屏多个可恢复 TaskFragment 可同时 RESUMED；默认切换等待需要 pause 的旧 Activity，受控快通道可跳过等待。top-resumed 单独做 lost 回执/500ms 超时握手，窗口焦点另选。
3. **可见与存活都分层**：requested、committed、client-visible 和实际上屏不是一回事；Transition/BLAST sync 协调画面也有超时/例外。Activity 销毁、进程退出、WM Task 移除、Recents 删除是不同清理决策，不能互相推导。

### 延伸学习

- **深入方向**：`Transition`/`ITransitionPlayer` 的 shell 侧实现（WMShell 如何用 leash 播任务动画）；`TaskFragmentOrganizer` 与 ActivityEmbedding
- **相关概念**：[04《应用启动全流程》](04_Android_应用启动全流程.html) 展开进程/事务侧，[10《窗口对象映射》](10_Android_窗口对象映射_ViewRootImpl_WindowState.html) 对照窗口身份与显示状态，[05《输入事件分发全链路》](05_Android_输入事件分发全链路.html) 理解窗口焦点下游
- **实践建议**：模拟器分屏 + `adb shell dumpsys activity activities`（看 `mResumedActivity`/topResumed）对照 `dumpsys window`（看 `mCurrentFocus`/`mFocusedApp`），观察一次 Home 键切换的 pause→resume→stop 时序

# 源码路径参考

| 主题 | 文件（frameworks/base 下） |
|---|---|
| 容器层级 | services/core/java/com/android/server/wm/WindowContainer.java、WindowToken.java、DisplayArea.java、RootDisplayArea.java、DisplayContent.java、TaskDisplayArea.java、TaskFragment.java、Task.java、RootWindowContainer.java |
| 启动与 Task 创建 | services/core/java/com/android/server/wm/ActivityStarter.java、ActivityStartController.java、ActivityRecord.java、TaskOrganizerController.java、WindowOrganizerController.java、DisplayAreaPolicy.java、DisplayAreaPolicyBuilder.java、DisplayAreaOrganizerController.java |
| 状态机与交接 | services/core/java/com/android/server/wm/ActivityTaskSupervisor.java、ActivityTaskManagerService.java、ActivityClientController.java、ClientLifecycleManager.java；core/java/android/app/servertransaction/ResumeActivityItem.java、PauseActivityItem.java、TopResumedActivityChangeItem.java |
| 焦点 | services/core/java/com/android/server/wm/InputMonitor.java、InputManagerCallback.java、WindowManagerService.java、WindowState.java；services/core/java/com/android/server/input/InputManagerService.java；core/java/android/view/ViewRootImpl.java、core/java/com/android/internal/policy/DecorView.java、core/java/android/app/Activity.java |
| 可见性与 Transition | services/core/java/com/android/server/wm/TransitionController.java、Transition.java、BLASTSyncEngine.java、EnsureActivitiesVisibleHelper.java、TaskSnapshotController.java、SnapshotController.java |
| 进程联动 | services/core/java/com/android/server/wm/WindowProcessController.java、WindowProcessListener.java；services/core/java/com/android/server/am/ProcessRecord.java、ProcessList.java、ProcessStateController.java、OomAdjuster.java、CachedAppOptimizer.java |
| Recents/移除 | services/core/java/com/android/server/wm/RecentTasks.java、RecentsAnimation.java、TaskChangeNotificationController.java；core/java/android/app/ActivityManager.java（RunningTaskInfo）、ActivityThread.java |
| Organizer API / 真实调用方 | core/java/android/window/TaskOrganizer.java、TaskAppearedInfo.java、WindowContainerTransaction.java；libs/WindowManager/Shell/src/com/android/wm/shell/ShellTaskOrganizer.java、splitscreen/StageCoordinator.java |

## 变更记录

| 日期 | 版本 | 说明 |
|---|---|---|
| 2026-11-09 | v1.0 | 初稿 |
| 2026-11-13 | v1.1 | 对照 Android 16 修正 root/leaf 与复用条件、同屏 multi-resume、top-resumed/输入焦点、事务派发与 Transition 例外、Recents/Activity/进程清理边界 |
| 2026-11-23 | v1.2 | 历史精简改写版本；本轮保留已有条件、表格、问答和示例并扩展机制正文 |
| 2026-11-24 | v1.3 | 补完整窗口/进程对象图、创建十阶段和交接九阶段正文、快速top-resumed握手、三焦点链、可见性三账本、进程/UID与七清理场景；修正RESUME_WHILE_PAUSING归属及冻结绝对说法，重建详细版而非逐字还原 |