---
title: "12 - 起始窗（APPLICATION_STARTING）机制：显示、移除与启动调度"
date: 2026-11-27
summary: "应用还没画好时，屏幕上先显示什么？答案是起始窗：WM core 决定要不要建、建成什么类型，WM Shell 负责真正创建，再和应用首帧绘制、转场同步协作。本文分清普通 splash、snapshot、windowless 三种创建方式，分清 draw/ready/commit/present 四个观察点的边界，分清系统原窗和应用手里的 SplashScreenView 副本两套资源，最后梳理常规、同步和转交三条移除路径。"
status: 评审中
version: v1.2
author: 我
---

**Transition 系列总入口**：[从应用启动到动画收尾的全链路导航](../android-transition-end-to-end-guide.html)。
本篇负责启动占位与交接阶段：起始窗的创建、绘制就绪、移除，以及与应用首帧和转场同步的衔接。

::: {.callout .info}
**源码基线**：Android 16，含厂商扩展的车机源码，不是纯 AOSP release tag。具体机器路径、提交哈希与 manifest revision 从略；正文按类名 + 方法名定位，不按固定行号。

**路径缩写**：`wm/` = `frameworks/base/services/core/java/com/android/server/wm/`；`shell/` = `frameworks/base/libs/WindowManager/Shell/src/com/android/wm/shell/startingsurface/`；`app/` = `frameworks/base/core/java/android/app/`；`window/` = `frameworks/base/core/java/android/window/`。

本文以普通 `APPLICATION_STARTING` 窗口为主，另列 windowless 起始面。时序与分支都以本基线源码为依据；具体设备的资源 overlay、windowless 的全部上游使用场景、AndroidX keep condition 的实现、以及实机视觉/残留现象，本轮都没有验证，不作为已确认结论。
:::

# 起始窗是什么

起始窗（starting window）是应用内容还没准备好的这段时间里，用来给出启动反馈的**临时窗口或起始面**。普通 splash 和 snapshot 窗口用 `WindowManager.LayoutParams.TYPE_APPLICATION_STARTING` 这个类型，挂在目标 Activity 的窗口层级里；它覆盖的范围要结合 task、窗口 bounds 和显示配置来看，**不保证永远占满整块屏**。windowless 路径不一样：它承载在传入的 `rootSurface` 上，不注册同一种全局起始窗。

它主要解决两个问题：

- 在应用内容尚未可见时提供 splash 或 snapshot，减少视觉空窗。但它是否真正显示出来，还受窗口、转场和合成状态影响，并非每次启动都会创建。
- 为启动同步提供可用的绘制状态：特定条件下，起始窗绘制完成可以推进转场 readiness，减少等待应用进程的时间；但**不等于直接播放动画，也不证明首帧已经 present**。

普通系统起始窗由 WM core 和 WM Shell 协作创建，不是应用自己通过 Activity `addView` 挂上去的；应用也不能任意删除这个系统原窗。应用注册退出动画 listener 之后，系统可以把一份 **SplashScreenView 副本**交给应用；副本加入应用的 DecorView，由应用在退出动画结束或取消时清理。它和系统原窗是两回事，不能混为一谈。

普通 splash、snapshot 都被强制加上 `NOT_FOCUSABLE | NOT_TOUCHABLE`：不抢输入焦点、不当触摸目标。但**不能保证底下的真实应用窗口一定收到触摸**——真实窗口是否存在、输入是否就绪、遮挡与透传的规则，都要另行检查。另外 splash 还设置 `ALT_FOCUSABLE_IM`，snapshot 设置 trusted-overlay 私有标志；不能只凭两个共同的 flags，就推出完整的输入行为。

`StartingWindowInfo` 的四种普通窗口类型，以及两个另外的结果：

| 类型 | 内容／含义 | 选择边界 |
|---|---|---|
| `STARTING_WINDOW_TYPE_SNAPSHOT` | TaskSnapshot 中的任务内容 buffer | 需允许 snapshot、存在可用快照并满足相关判定；不是“进程在、Activity 已销毁”的同义词 |
| `STARTING_WINDOW_TYPE_SPLASH_SCREEN` | 主题背景、图标，可能带 branding | phone 算法在非 home 的进程未运行、新 task、或 taskSwitch 且 Activity 未创建等条件下优先走 splash 系 |
| `STARTING_WINDOW_TYPE_SOLID_COLOR_SPLASH_SCREEN` | 不带图标的纯色背景 | 可来自 solid-color 参数、缺 snapshot 的回退或内容构建时的图标策略，不等于“主题没配 splash” |
| `STARTING_WINDOW_TYPE_LEGACY_SPLASH_SCREEN` | legacy 风格窗口背景预览 | 本基线要求 core 为 splash、targetSdk ≤ 35、命中 DeviceConfig exception list 且未 opt-out；Shell 消费 legacy 位，低 targetSdk 本身不充分 |
| `STARTING_WINDOW_TYPE_NONE` | 不创建起始窗 | 条件不满足时可返回；当前 TV 算法直接返回 NONE |
| `STARTING_WINDOW_TYPE_WINDOWLESS` | 在指定 rootSurface 下创建起始面 | windowless 参数优先，随后依 taskSnapshot 是否存在选择 snapshot／splash creator |

# 关键对象

| 对象 | 位置 | 职责 |
|---|---|---|
| `ActivityRecord` | `wm/ActivityRecord.java` | 维护起始窗计划、普通 WindowState 与移除句柄，执行 WM core 侧调度和状态清理；不是 Shell 资源或应用副本的唯一生命周期管理者 |
| `StartingData` 及子类 | `wm/StartingData.java`、`SnapshotStartingData.java`、`SplashScreenStartingData.java` | 起始窗构造计划与类型参数；`createStartingSurface()` 建立创建／移除句柄 |
| `StartingSurfaceController` | `wm/StartingSurfaceController.java` | 常规创建入口、defer 队列与 `StartingSurface.remove()` |
| `TaskOrganizerController` | `wm/TaskOrganizerController.java` | 组装普通 add/remove 信息，回调 TaskOrganizer；特定同步移除另可经 transition player |
| `StartingWindowController` / `StartingSurfaceDrawer` | `shell/` | Shell 类型分流、移除跟踪和各类窗口／surface 的创建清理 |
| `StartingWindowTypeAlgorithm` | `shell/phone/`、`shell/tv/` | 依据 StartingWindowInfo 做 Shell 侧类型选择；平台实现并非全部相同 |
| `WindowState(type=APPLICATION_STARTING)` | `wm/WindowState.java` | 普通起始窗的窗口态；`performShowLocked` 区分起始窗与真实窗口绘制回调 |
| `Transition` / `RemoveStartingObserver` | `wm/Transition.java`；`shell/StartingWindowController.java` | 前者处理转场同步与特定直接移除，后者跟踪 Shell 移除请求与启动事务提交 |
| 应用 `SplashScreenView` 副本 | `app/ActivityThread.java`、`window/SplashScreenView.java` | 应用 DecorView 中的接管视图，有独立的退出动画和资源清理 |

三件套的语义：

- `mStartingData`：**计划及状态**。可在普通 WindowState 尚未 attach 时存在；它不是所有移除入口的统一前置门。
- `mStartingWindow`：**已 attach 的普通 WindowState**。普通窗口经 WindowSession 加入 WMS 后由 `attachStartingWindow` 回填，不能把 windowless 起始面一律理解为这份 WindowState。
- `mStartingSurface`：**创建／移除句柄**。常规 StartingSurface 缓存创建时的 TaskOrganizer 引用；移除请求发送后，Shell 仍可能等待事务或完成退出动画。

::: {.callout .warn}
**字段清空不等于没发过移除请求，也不等于图层已经消失。**正常清理的顺序可以是：先保存 surface 句柄、清掉三件套，再用保存下来的句柄去请求移除。`postWindowRemoveStartingWindowCleanup()` 还有一条不以 StartingData 非空为前置条件的路径。所以看到 `mStartingData == null`，不能直接判定是孤儿窗。
:::

# 显示链路：从 startActivity 到上屏

本节先追到创建与 attach；最终可见还需要绘制、转场事务和 SurfaceFlinger 后续处理，不能把 binder 正常返回或 attach 当作 present。

## 触发时机（WM core 侧）

本基线有以下常见触发点，收敛到 `ActivityRecord#showStartingWindow`：

| 触发点 | 代码位置 | 场景 |
|---|---|---|
| `Task#startActivityLocked`（`doShow` 分支） | `Task.java` 调 `StartingSurfaceController#showStartingWindow` | 常规启动中目标 Activity 将要可见的分支 |
| `ActivityStarter`（task 复用带回前台） | `ActivityStarter.java` 的 `targetTaskTop.showStartingWindow(true)` | 复用 task 并 moved to front，还需满足禁用起始窗等选项条件 |
| `ActivityTaskSupervisor`（task 复显） | `ActivityTaskSupervisor.java` | 为已有 task 的 reshow 降低转场等待 |
| `TaskFragment#resumeRootTask` 的重启分支 | `TaskFragment.java` | 进程死亡后重启 Activity，在 `startSpecificActivity` 前安排 |
| `RootWindowContainer#addStartingWindowsForVisibleActivities` | `RootWindowContainer.java` | 给满足 visibleRequested 且没有 StartingData 的 Activity 补安排；具体系统调用场景另看调用方 |

`ActivityStartController#startActivities` 对一次多 Intent 启动做了**延迟合并**：`beginDeferAddStartingWindow()` 先把中间的请求记录下来，`endDeferAddStartingWindow()` 再从候选末端向前逐个尝试。注意两点：不是所有单次 `startActivity` 都必经这个 defer 队列；也不能把任意的异步 trampoline 链等同于一次 `startActivities(Intent[])`。

## 类型判定

`ActivityRecord#addStartingWindow` 先做 WM core 侧选择，并生成类型参数：

```java
// 摘录：参数随基线变化，定位以类名和方法名为准。
final int type = getStartingWindowType(newTask, taskSwitch, processRunning,
        allowTaskSnapshot, activityCreated, activityAllDrawn, snapshot);
final int typeParameter = StartingSurfaceController.makeStartingWindowTypeParameter(
        newTask, taskSwitch, processRunning, allowTaskSnapshot, activityCreated,
        isSimple, useLegacy, activityAllDrawn, type, appPrefersIcon, packageName, mUserId);
```

`typeParameter` 是一组 `TYPE_PARAMETER_*` 位集，装着 newTask、taskSwitch、processRunning、allowTaskSnapshot、activityCreated、solid-color、legacy、activityDrawn、appPrefersIcon 等上下文。到了 Shell 侧，`getSuggestedWindowType(windowInfo)` 再结合这些参数和实际 snapshot 选 creator。**WM core 和 Shell 是两份算法，不保证无条件给出相同结果**。

phone 算法要记住优先级：windowless 参数最优先；非 home 场景下，`!processRunning || newTask || (taskSwitch && !activityCreated)` 任一成立，就优先走 splash 系。能走到相应的 taskSwitch/snapshot 分支、且允许用、也存在 snapshot，才会选 snapshot；缺快照可以回退到 solid-color。splash 子类型的选择里，solid-color 优先于 legacy；内容构建时还可能因 `canUseIcon` 不满足而降成纯色。

没有显式配置 splash icon 时，也可能回退到应用图标，所以不能凭「没配置图标」就推出是纯色。TV 算法在本基线直接返回 NONE。

**legacy 的项目基线门限**：`SplashScreenExceptionList.isException()` 排除 `targetSdk > UPSIDE_DOWN_CAKE + 1`（34 + 1）的候选，也就是要求 targetSdk ≤ 35；此外包名要位于 DeviceConfig 的 `window_manager / splash_screen_exception_list` 里，而且没设置 `android.splashscreen.exception_opt_out=true`。ActivityRecord 只在 core 类型为 splash 时才计算 useLegacy。两点提醒：不能套用其他版本的「targetSdk < 33」；也不能据这个厂商分支，推定所有纯 AOSP tag 的门限。

## WM core 侧决策门（`ActivityRecord#addStartingWindow`）

下面列的是重要的门和分支，不是「命中任何一条就放弃所有起始窗」的同一种结果：

1. `!okToDisplay()`、已有 starting window、或真实主窗口已 `isDrawn()` 时，可以跳过新建；但 `isDrawn()` 仍不等于 present。
2. WM core 结合启动上下文、可用 snapshot 和兼容条件决定候选类型；snapshot 分支会检查组件、旋转、任务宽高比等，不是缓存里存在就一定用。
3. home task 的 snapshot 使用有额外限制；相关解锁场景允许使用之后会处理缓存。这不能当作普通 task 的通用复用规则。
4. 原主题非零、但没通过 `validateStartingWindowTheme()`、导致 resolvedTheme 为 0 时，后续非 snapshot 路径可以放弃起始窗。校验涉及 WindowStyle、translucent/floating、wallpaper target、disablePreview 及其例外等；`resolvedTheme == 0 && theme != 0` **不等于「应用没配 splash 资源」**。未指定替代 splash 主题，或替代主题不可用而原主题有效时，`evaluateStartingWindowTheme()` 还可以继续用原主题。
5. `from != null && transferStartingWindow(from)` 成功时是**复用/转交已有的安排**，不是「完全不显示起始窗」；复用条件也不能只概括成「同图标连跳」。
6. snapshot 分支或转交没有结束处理、且剩余类型符合 splash 时，才创建 `SplashScreenStartingData` 并调度创建；类型不符合就不会走这条新建分支。

常规新建分别经：

- `SplashScreenStartingData` → `StartingSurfaceController#createSplashScreenStartingSurface`
- `SnapshotStartingData` → `StartingSurfaceController#createTaskSnapshotSurface`

然后再由 `TaskOrganizerController` 发出创建请求。到这里只是 WM core 已建立安排，不保证 Shell 已经成功创建、attach 或绘制。

## 跨 binder：TaskOrganizerController → Shell

`TaskOrganizerController#addStartingWindow(task, activity, theme, snapshot)`：

- 常规路由取 `getTaskOrganizer()`，即 **`mTaskOrganizers.peekLast()`（最后注册的 organizer）**，不是直接按该 task 的 organizer 路由。
- 组装 StartingWindowInfo：taskInfo、taskSnapshot、appToken、splash theme 等。
- 有 collecting transition 时带 `transitionToken`；没有时可打 `The starting window is created without transition.` 警告后继续，不是“必须有 collecting transition 才能创建”。
- 前置条件可阻止发送；binder 正常返回只说明请求发送链路未抛异常，不证明 Shell 资源已经建立。

常规 `StartingSurface.remove()` 用的是创建时缓存的 organizer 引用，仍受其注册状态等条件限制；**特定同步移除另有 transition player 路由**，见移除章节。

## Shell 侧创建

`StartingWindowController` 的创建和实际资源移除跑在 splash executor 上；移除跟踪跑在 Shell main executor 上。SplashScreen 的内容准备还可以走 `wmshell.splashworker`。所以不能把所有工作都压成一条 `SplashscreenThread`。

| 路径 | 主要 creator | 创建／承载 | 清理 |
|---|---|---|---|
| 普通 splash 系 | `SplashscreenWindowCreator`、`SplashscreenContentDrawer` | 构建 SplashScreenView，`WindowManagerGlobal.addView`，普通 `APPLICATION_STARTING` | `WindowManagerGlobal.removeView` 等对应窗口清理 |
| 普通 snapshot | `TaskSnapshotWindow` | `IWindowSession.addToDisplay/relayout`，直接绘制 snapshot surface；**不是 addView** | `Session.remove` 等对应窗口清理 |
| windowless snapshot | `WindowlessSnapshotWindowCreator` | SCVH `setView` 挂到传入 rootSurface；本路径使用 `TYPE_APPLICATION_OVERLAY` 参数，不注册同一种全局起始窗 | windowless 记录、SCVH 和 surface 的对应清理 |
| windowless splash | `WindowlessSplashWindowCreator` | 同属传入 rootSurface 的 windowless 分支 | 对应 windowless 资源清理 |

windowless 的分流条件是 `TYPE_PARAMETER_WINDOWLESS`，再按 taskSnapshot 是否存在选择 creator。它的**承载机制**已核实；但上游在哪些场景用它，未经调用核对前不能统一说成「PIP/嵌入场景」。

Shell 还会记录 task 背景色。类型为 NONE、或没有创建出相应记录时，移除 observer 的 `forceRemoveWindow()` 用来清理**Shell 自己的跟踪状态**，不是反向通知 WMS 强删窗口。普通窗口添加到 WMS 之后，`ActivityRecord#attachStartingWindow` 回填 mStartingWindow。

::: {.diagram caption="普通起始窗创建：单次启动与多 Intent defer 分开；创建不等于 present"}
```mermaid
sequenceDiagram
    participant Caller as 启动调用方
    participant AC as ActivityStartController
    participant T as Task
    participant SSC as StartingSurfaceController
    participant AR as ActivityRecord
    participant TOC as TaskOrganizerController
    participant Shell as WM Shell
    Caller->>AC: startActivity / startActivities
    alt 一次 startActivities 多 Intent
        AC->>SSC: beginDeferAddStartingWindow
        loop 逐个执行 ActivityStarter
            AC->>T: 启动目标 Activity
            T->>SSC: doShow 分支请求起始窗
            SSC->>SSC: 记录 defer 候选
        end
        AC->>SSC: endDeferAddStartingWindow
        SSC->>AR: 从候选末端向前尝试<br/>有 StartingData 安排后停止
    else 单次启动的普通分支
        AC->>T: 执行 ActivityStarter
        T->>SSC: doShow 分支请求起始窗
        SSC->>AR: showStartingWindow
    end
    AR->>AR: 前置门、主题与类型判定
    alt 可以转交已有安排
        AR->>AR: transferStartingWindow 复用
    else 常规新建 splash / snapshot
        AR->>SSC: StartingData.createStartingSurface
        SSC->>TOC: addStartingWindow
        TOC->>TOC: 最后注册的 organizer<br/>有 collecting 时带 token
        TOC->>Shell: ITaskOrganizer.addStartingWindow
        Shell->>Shell: 类型分流与资源创建<br/>splash addView / snapshot Session
        Shell-->>AR: 普通 WindowSession 加窗后<br/>WMS 回填 mStartingWindow
    end
    Note over AR,Shell: 后续还需绘制与转场同步<br/>attach 或 binder 返回不是上屏回执
```
:::

# 移除链路：谁、在什么条件下删

## 主路径：真实窗口绘制状态回调

常见主动路径是 `WindowState#performShowLocked → ActivityRecord#onFirstWindowDrawn → removeStartingWindow`，但它**不是唯一移除入口，也不是首帧 present 证明**。

```java
// WindowState.performShowLocked 摘录；回调在后续 isReadyForDisplay 检查之前。
final int drawState = mWinAnimator.mDrawState;
if ((drawState == HAS_DRAWN || drawState == READY_TO_SHOW) && mActivityRecord != null) {
    if (mAttrs.type != TYPE_APPLICATION_STARTING) {
        mActivityRecord.onFirstWindowDrawn(this);
    } else {
        mActivityRecord.onStartingWindowDrawn();
    }
}
```

回调在 READY_TO_SHOW **或** HAS_DRAWN 时都可以进入；不能把这个方法的调用本身说成「真实窗口已经成功显示」。`WindowStateAnimator#commitFinishDrawingLocked` 仍会调用 performShow，ShellTransition 下也有对应的绘制同步门，所以不存在「不走 legacy app transition 就必然跳过首窗回调」的通用结论。

共享起始窗看的是 `getSharedStartingWindowOwnerIfTaskDrawn()`：任务中不再有 `visibleRequested && !firstWindowDrawn` 的 Activity，共享清理条件才满足。注意这里判断的是 **Activity 的 firstWindowDrawn 状态**，不是全任务每个窗口 allDrawn，更不是各窗口都已 present。`setVisibleRequested(false)` 也可能让共享起始窗满足移除条件。

`removeStartingWindow` 会结合 keyguard 延迟、SplashScreen 接管、绘制同步等情况，决定下一步怎么走。接管路径上，若 StartingData 存在且 `getSyncTransactionCommitCallbackDepth() > 0`，会先标记 `AFTER_TRANSACTION_COPY_TO_CLIENT`；等 commit 回调再调用 removeStartingWindow，重新评估复制。这个门和 `removeStartingWindowAnimation` 里由 mSyncState 决定的 `AFTER_TRANSACTION_REMOVE_DIRECTLY` 不是同一个。

`removeStartingWindowAnimation(prepareAnimation)` 要按字段组合读：

| 状态／分支 | 意义 |
|---|---|
| mStartingWindow 尚未 attach | 可取消计划并清理相应 StartingData；不应假定已存在可 removeView 的窗口 |
| data/window 均存在且同步仍活跃 | 可设置 `AFTER_TRANSACTION_REMOVE_DIRECTLY`，交由后续同步／转场路径兑现 |
| data/window 存在且可走正常清理 | 保存 surface 句柄、清起始窗状态，再发送常规移除请求 |
| data 为空但其他字段／窗口仍存在 | 需要继续看层级清理、surface 句柄与在途请求；**不能断言所有移除都 no-op 或必然泄漏** |
| 普通 WindowState 被移除后的清理 | `postWindowRemoveStartingWindowCleanup()` 可直接使用 mStartingSurface，不要求 StartingData 非空 |

常规路由是 `StartingSurface#remove → TaskOrganizerController#removeStartingWindow → ITaskOrganizer#removeStartingWindow`，removalInfo 交给 Shell 做清理。条件允许 reveal/shift-up 时，`applyStartingWindowAnimation(mainWindow)` 给**真实应用主窗口**创建动画 leash，交给 Shell 协调退出——不是给起始窗套 leash，也不是每次 remove 都有动画。动画还要满足这些条件：已准备动画、起始窗 policy 可见、display ON、主窗口存在；multi-window 会影响相应的动画路径。

另有一条要单列的同步路由：`Transition#onTransactionReady → removeStartingWindowIfAny`。它在 player 启用、参与者为 Activity、data/surface 存在且状态为 `AFTER_TRANSACTION_REMOVE_DIRECTLY` 等条件下，经 **`ITransitionPlayer.removeStartingWindow()`** 下发，然后清起始窗状态。这条路由不经过常规的 StartingSurface → TaskOrganizer 回调链。

## Shell 侧：等转场事务应用后再删

实际跟踪类是 `StartingWindowController.RemoveStartingObserver`，不是 `RemoveStartingWindowObserver`。收到移除请求后关联 WindowRecord 与 transition；满足以下条件才进入实际资源移除：

```java
// executeRemovalIfPossible 的关键条件。
record.mTransition == null
        || (record.mTransactionApplied && mUncertainTrackers.isEmpty())
```

`onTransitionReady()` 监听的是 **start transaction committed**：回调里置 mTransactionApplied 后再试一次；这不要求动画已经 finish。uncertain tracker 可能带来额外延迟，并有约 **2000ms 的超时**机制；超时消息本身也受 executor 调度，所以不保证任意卡死场景都能在两秒内移除。`onTransitionFinished()` 是另一种解除等待/兜底的时机。

要分清三个步骤：**收到 removalInfo → 跟踪门放行 → 对应 creator 清理窗口/surface 和退出动画**。没有 transition 的请求不必等它的事务；即使跟踪门放行了，动画或资源清理也不一定当场完成。

## 其他移除 / 转交路径

| 路径 | 触发／前提 | 行为 |
|---|---|---|
| `activityStopped` | Activity stop，满足相应 surface 保留条件 | 生命周期侧尝试移除仍在的起始窗 |
| `removeAppToken` | Activity 移出窗口层级 | 清理其起始窗安排／窗口；具体动作要结合字段状态 |
| `cancelInitializing` | INITIALIZING Activity 被覆盖等条件 | 取消失去用途的安排，尝试无动画移除 |
| `setVisibleRequested(false)` | 共享起始窗不再有可见但未 firstWindowDrawn 的 Activity | 也可主动触发共享起始窗移除，不仅 stop／token 兜底 |
| `postWindowRemoveStartingWindowCleanup` | 普通起始 WindowState 被移除 | 有 surface 句柄时可继续清理，不以 data 非空为统一门 |
| `transferStartingWindowToNextRunningIfNeeded` | trampoline Activity finish 等满足转交条件 | 转给下一个符合条件的 Activity，不直接当作删除 |
| `transferStartingWindowFromHiddenAboveTokenIfNeeded` | 从上方隐藏 Activity 复用安排 | 依复用与 bounds 等条件转交或清理 |
| `transferSplashScreenIfNeeded` / `onCopySplashScreenFinish` | 注册 listener 且 SplashScreenView 可以复制 | 准备应用副本；不是复制 TaskSnapshot，原窗和副本分别清理 |
| `onSyncTransactionCommitted` | `AFTER_TRANSACTION_REMOVE_DIRECTLY / AFTER_TRANSACTION_COPY_TO_CLIENT` 等待兑现 | 前者继续 removeStartingWindowAnimation，后者重新调用 removeStartingWindow 评估接管；不是唯一补刀 |
| `Transition.removeStartingWindowIfAny` | 相应 transition-ready 和 deferred-remove 条件 | 可经 ITransitionPlayer 直接下发移除 |
| `deferStartingWindowRemovalForKeyguardUnoccluding` | 满足 keyguard／转场／可见性条件 | 标记 `AFTER_TRANSITION_FINISH`，特定分支确实等待收尾；不能推广到所有起始窗 |

::: {.diagram caption="移除与接管：常规路由、同步路由、应用副本分别清理"}
```mermaid
flowchart TB
    T["首窗状态 / 可见性变化 / 生命周期清理"] --> R["removeStartingWindow<br/>按状态与前置条件分支"]
    R --> K["keyguard 特定延迟<br/>AFTER_TRANSITION_FINISH"]
    R --> P["未 attach 的安排<br/>取消计划、清理状态"]
    R --> C["允许 SplashScreen 接管<br/>复制视图给应用"]
    C --> A["副本加入应用 DecorView<br/>绘制时同步隐藏原窗"]
    A --> O["帧提交后先报告 attached<br/>推动原窗清理"]
    O -->|"报告后，不等待 Shell 清理完成"| V["调用应用退出 listener<br/>动画结束/取消后 remove 副本"]
    R --> S["需要同步后继续<br/>延迟移除或 COPY_TO_CLIENT"]
    S -->|"REMOVE_DIRECTLY 条件成立"| TR["Transition.onTransactionReady<br/>直接移除分支"]
    S --> SC["onSyncTransactionCommitted<br/>继续兑现延迟操作"]
    TR --> TP["ITransitionPlayer.removeStartingWindow"]
    R --> N["正常路径：保存 surface<br/>清状态后发送请求"]
    K -->|"延迟解除后继续清理"| N
    N --> TOC["StartingSurface.remove<br/>TaskOrganizerController / ITaskOrganizer"]
    SC -->|"REMOVE_DIRECTLY"| N
    SC -->|"COPY_TO_CLIENT 重新评估"| R
    O --> TOC
    TOC --> SH["Shell RemoveStartingObserver<br/>接收/跟踪 removalInfo"]
    TP --> SH
    SH --> G{"跟踪门是否放行？"}
    G -->|"无 transition，或 committed<br/>且无 uncertain tracker"| D["对应 creator 清理窗口/surface<br/>可能还有退出动画"]
    G -->|"尚未满足"| W["等 committed / finish 回调<br/>或 uncertain 超时后重试"]
    W --> G
    CL["WindowState 移除后独立清理<br/>不以 data 非空为统一门"] --> TOC
```
:::

图中的同步继续路径和副本报告均需各自条件成立；它们不是每次启动都会执行的固定流水线。**原窗移除和应用副本退出并行协调，不应画成“应用动画结束才删系统原窗”。**

# 与应用启动 / WMS 调度的耦合

## 多 Intent 启动：延迟合并并逆序选择候选

`ActivityStartController#startActivities` 对一次 `startActivities(Intent[])`：

```java
mStartingSurfaceController.beginDeferAddStartingWindow();
try {
    // 逐个执行 starter
} finally {
    mStartingSurfaceController.endDeferAddStartingWindow(topOptions);
}
```

defer 期间只记录候选；flush 时 `showStartingWindowFromDeferringActivities` 从记录末端向前，逐个尝试仍在 task 中的 Activity，**到某个候选已有非空 mStartingData 安排才停止**。最高候选不满足创建条件时，会继续尝试下面的候选，所以不是「找到第一个还在的 Activity 就无条件停」。另外，这也只证明建立了安排，不证明实际窗口已创建/显示。

newTask、taskSwitch、processRunning 保存的是首次请求时的上下文，避免后续启动改变了过程状态后判断出错。不要把所有跨调用、异步的 trampoline 都纳入这一次 defer 的生命周期。

## 起始窗画完可以提前放行转场

`ActivityRecord#onStartingWindowDrawn` 更新 StartingData 的 displayed 和 task 的 hasBeenVisible 等状态。相应的提前 ready 分支还有一串条件：data 未重复标记 displayed、`app == null`、未 finishing、非 bubble、visibleRequested，以及 collecting 转场是向前的 OPEN/TO_FRONT。

本基线的 `DisplayContent#executeAppTransition()` 方法名保留了历史术语，实际只调用 **`TransitionController.setReady(this)`**；没有 collecting 时直接返回。后面还要其它 readiness tracker 和 sync 条件都满足，转场才可能 dispatch/播放。

所以正确表述是：**起始窗绘制状态可以在特定条件下推进转场 ready，降低等待应用进程的延迟；不是无条件立即执行 legacy app transition。**

## snapshot 型的数据来源

`TaskSnapshotController` 在任务可见性变化等相应路径里生成/缓存 TaskSnapshot；`addStartingWindow` 取到候选快照后，还要检查是否允许、组件与显示/尺寸是否兼容等条件，所以不保证每次后台切回都用 snapshot。home task 的缓存使用另有额外限制。

部分多 Activity、task fragment 共享的场景，会通过 `associateStartingDataWithTask()` 让 task 持有 mSharedStartingData；清理依据是相关 visibleRequested Activity 的 firstWindowDrawn 条件，不是「所有 task 窗口均已 present」。

## 移除动画与转场的同步

这里有两种容易混的 leash：

- 常规 reveal/shift-up 条件下，`TaskOrganizerController#applyStartingWindowAnimation(mainWindow)` 操作的是**真实主窗口**的动画 leash，用来配合起始窗退出；并非每次移除都会创建。
- SplashScreen 副本接管时，`ActivityRecord#onCopySplashScreenFinish` 调的是同一个 helper 的 `applyStartingWindowAnimation(mStartingWindow)`，创建**原起始窗**的 leash 交给客户端；客户端在副本绘制时同步隐藏它。这一条操作的对象和上一条真实主窗口的 leash 不同，不能只凭 helper 方法名判断操作的是谁。

Shell 移除跟踪主要在等关联的 start transaction committed，而实际动画结束是另一个时刻。legacy、立即移除、snapshot、windowless、副本接管，不应统一描述成相同的 reveal 动画。

## 应用端接口：样式、接管与副本退出

样式的来源包括 manifest/theme 配置，以及相应的 SplashScreen 主题、ActivityOptions 的 splash-style 接口；不是只能靠退出 listener 定制。主题值和车机资源 overlay 要在实际设备上核对。

平台 `android.window.SplashScreen#setOnExitAnimationListener` 接管过程可按下面读：

1. Shell 复制可复制的 SplashScreenView，WM core 把它安排交给客户端；这条链有失败/超时的清理边界，不保证所有类型都可复制。
2. `ActivityThread#createSplashScreen()` 重建副本并加入应用 DecorView。
3. `syncTransferSplashscreenViewTransaction()` 在副本绘制时同步隐藏原窗 leash，相关帧提交后继续报告。
4. `reportSplashscreenViewShown()` **先报告 `reportSplashScreenAttached`，再调用应用的退出 listener**；报告附着会推进原窗的后续清理，但不代表跨进程的 Shell 资源已经同步销毁完毕。
5. 应用在自定义动画结束/取消或相关清理路径，调用副本的 `SplashScreenView.remove()`，把 DecorView 子视图移掉并释放资源。原窗隐藏不等待这个自定义动画结束。

AndroidX `core-splashscreen` 是另一套兼容 API。`setKeepOnScreenCondition` 不属于这里的平台 SplashScreen API；它的兼容实现本轮未核对，不能混写成 WM core 的某个固定移除门。

## 状态观察点：draw、ready、commit、present

这些是不同层的观察点，不是一份单一全局状态机：

| 观察点 | 能说明什么 | 不能据此证明什么 |
|---|---|---|
| 客户端绘制／finishDrawing、READY_TO_SHOW | 绘制报告与窗口／sync 状态推进 | 用户已经看见内容 |
| WMS `onFirstWindowDrawn` | 对应真实窗口进入所述绘制状态回调，可触发起始窗处理 | performShow 后续可显示检查已通过、全 task 所有窗口已 present |
| Transition `setReady` | 某个容器／ready 门推进 | 所有 ready/sync 都满足、动画已经开始 |
| start transaction committed | 关联启动事务提交回调达到 | 动画已 finish、该显示帧已实际 present |
| Shell 跟踪门放行／收到 remove 请求 | 可以继续 creator 或动画清理 | 起始 surface 当场消失、应用副本也已删除 |
| SurfaceFlinger／显示 present 证据 | 相应显示帧的实际呈现情况 | 不能用 layer 创建或窗口名出现代替，需要关联具体帧与显示 |

相关链路可对照：[应用启动全流程](04_Android_应用启动全流程.html)的首帧章节、[Transition 三视角](11_Android_Transition_应用_Shell_WMS_三视角.html)的 ready／sync／播放章节。

# 排障入口

| 目的 | 命令／位置 | 边界 |
|---|---|---|
| 查普通起始窗 | `adb shell dumpsys window windows`，搜索 Splash Screen、Snapshot、APPLICATION_STARTING，并关联 Activity/task/displayId | 只搜 Splash Screen 会漏 snapshot；windowless 不保证存在同类 WindowState |
| 查状态与所属窗口 | ActivityRecord 的 startingData/window/surface，WindowState 的 drawState、mHasSurface、可见性和 bounds | 字段清空可能是请求已发送；isVisible 不等于 present |
| WM core add/remove 日志 | `WM_DEBUG_STARTING_WINDOW`，定位 add、remove、transfer、取消／延迟状态 | ProtoLog 查询／启用方式以该设备 `dumpsys protolog` 帮助及配置为准 |
| Shell 移除跟踪 | `WM_SHELL_REMOVE_STARTING_TRACKER`、`RSO:`，查看 WindowRecord、transition、mTransactionApplied、uncertain tracker | 区分已收到请求、门未放行、门已放行但动画尚未完成 |
| 无 collecting 的创建 | `The starting window is created without transition.`（TaskOrganizerController） | warning 不等于创建失败；可能仍通过普通 organizer 请求 |
| 图层与实际呈现 | SurfaceFlinger／Winscope 等跟踪中关联原窗、副本、主窗、leash、task 与 display | layer 存在或 createOutputLayer 记录不证明用户已经看到那一帧 |
| 应用副本残留 | ActivityThread 接管报告、退出 listener 与 SplashScreenView.remove 调用 | 系统原窗已隐藏／删除，不代表应用副本也已清理 |

建议按六步缩小范围：

1. 先确认类型与创建方式：NONE、普通 splash、snapshot，还是 windowless。
2. 分开查 WM core 是否建立安排、Shell 是否创建资源、普通 WindowState 是否 attach；不要用单个成功日志代替整条链。
3. 若主内容未出现，核对客户端 draw／sync、窗口可见性、转场 ready／启动事务提交，再检查实际呈现。
4. 若起始画面残留，先判断残留的是系统原窗还是应用副本，再追对应 remove、transfer、listener 与清理路径。
5. 收到 removalInfo 后，检查 Shell 的 committed 与 uncertain 跟踪门、超时消息和 executor 是否能执行；transition 未 finish 本身不是残留的充分证据。
6. 核对 data/window/surface 组合、独立 WindowState 清理及在途请求，不能仅据 data 为 null 判定永久孤儿。

::: {.callout .info}
**记忆锚点**：常规 add 取最后注册的 TaskOrganizer，常规 StartingSurface remove 使用缓存引用；同步移除可能走 ITransitionPlayer。draw／ready／committed／present／动画结束是不同观察点，原系统起始窗与应用 SplashScreenView 副本是两个资源生命周期。
:::

::: {.callout .warn}
**排查纪律**：看到「首窗回调没出现」「data 为 null」「转场未 finish」，这些都只是定位线索，不能直接升级成「只有生命周期兜底」「所有移除无效」或「必然永久在屏」。要同时核对普通/windowless、共享安排、同步分支、转交、副本和 Shell 清理条件。本轮结论来自代码核对，未冒充已复现实机故障。
:::

# 源码路径参考

| 主题 | 文件／关键符号 |
|---|---|
| 计划、类型与移除 | `wm/ActivityRecord.java`：`showStartingWindow`、`addStartingWindow`、`getStartingWindowType`、`evaluateStartingWindowTheme`、`validateStartingWindowTheme`、`getSharedStartingWindowOwnerIfTaskDrawn`、`removeStartingWindowAnimation`、`postWindowRemoveStartingWindowCleanup` |
| legacy 例外门限 | `wm/SplashScreenExceptionList.java`：`isException`、DeviceConfig list 与 opt-out metadata；`StartingSurfaceController.makeStartingWindowTypeParameter` 设置 legacy 位 |
| 创建与 defer | `wm/StartingSurfaceController.java`、`StartingData.java`、`SplashScreenStartingData.java`、`SnapshotStartingData.java` |
| binder 路由与主窗动画 leash | `wm/TaskOrganizerController.java`：`getTaskOrganizer`、`addStartingWindow`、`getStartingWindowRemovalInfo`、`applyStartingWindowAnimation` |
| 首窗绘制状态 | `wm/WindowState.java`：`performShowLocked`；`WindowStateAnimator.java`：`commitFinishDrawingLocked` |
| ready 与直接移除 | `wm/DisplayContent.java`：`executeAppTransition`；`TransitionController.java`：`setReady`；`Transition.java`：`onTransactionReady`、`removeStartingWindowIfAny` |
| Shell 跟踪 | `shell/StartingWindowController.java`：`RemoveStartingObserver`、`executeRemovalIfPossible` |
| 普通创建 | `shell/SplashscreenWindowCreator.java`、`SplashscreenContentDrawer.java`、`TaskSnapshotWindow.java`；`window/SnapshotDrawerUtils.java` |
| windowless | `shell/WindowlessSnapshotWindowCreator.java`、`WindowlessSplashWindowCreator.java` |
| Shell 类型 | `window/StartingWindowInfo.java`；`shell/phone/PhoneStartingWindowTypeAlgorithm.java`、`shell/tv/TvStartingWindowTypeAlgorithm.java` |
| 应用副本接管 | `app/ActivityThread.java`：`createSplashScreen`、`syncTransferSplashscreenViewTransaction`、`reportSplashscreenViewShown`；`window/SplashScreen.java`、`SplashScreenView.java` |

## 变更记录

| 日期 | 版本 | 说明 |
|---|---|---|
| 2026-11-17 | v1.0 | 初稿：普通起始窗 add/remove、启动调度、转交与排障入口 |
| 2026-11-17 | v1.1 | 记录实际源码 HEAD；区分三类创建方式及类型选择；修正 draw/ready/present、共享绘制条件和移除状态推论；补 ITransitionPlayer 同步路由；纠正真实主窗口动画 leash；拆分原窗与应用副本生命周期；修正 Shell committed/finish/超时边界，更新两张图并增加观察点、排障顺序与源码路径 |
