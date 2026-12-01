---
title: "11 - Android Transition 三视角：应用启动、退出与动画收尾"
date: 2026-11-27
summary: "把应用、WMS/ATMS 和 WM Shell 看成三条泳道，走通一次启动进入和一次 finish 退出：应用推进生命周期和内容，Core 收集并同步窗口变化，Shell 播放动画，最后三方分别完成归位、清理和生命周期处理。"
status: "评审中"
version: "v1.1"
author: "我"
---

**Transition 系列总入口**：[从应用启动到动画收尾的全链路导航](../android-transition-end-to-end-guide.html)。
本篇负责转场协作主线：应用请求变化，WMS 收集与同步，Shell 播放入场、退出动画并完成收尾。

::: {.callout .info}
**源码基线**：Android 16。正文按 `类名.方法名` 定位，不使用源码行号；关键调用链和摘录对照实际源码，设备运行时开关与厂商定制策略未实测。

**路径缩写**：`app/` = `frameworks/base/core/java/android/app/`，`view/` = `frameworks/base/core/java/android/view/`，`window/` = `frameworks/base/core/java/android/window/`，`wm/` = `frameworks/base/services/core/java/com/android/server/wm/`，`shell/` = `frameworks/base/libs/WindowManager/Shell/src/com/android/wm/shell/transition/`。

**阅读范围**：常规 Shell Transition 下，启动目标 Activity，以及可见、RESUMED Activity 正常 `finish()` 返回下层页面。另列任务后台化、进程死亡、启动窗口与合并边界；不展开预测返回、PiP、旋转、Keyguard 和 Recents 手势的完整专用协议。

**前置阅读**：[04 应用启动](04_Android_应用启动全流程.html)、[07 Task 管理](07_Android_WMS_Task_管理机制.html)、[08 RenderThread](08_RenderThread_一帧渲染.html)、[09 Layer](09_Android_Layer_概念.html)、[10 窗口对象映射](10_Android_窗口对象映射_ViewRootImpl_WindowState.html)。本篇不重复进程 fork 或窗口注册全参数，而补上「变化怎样变成一场动画」的协作协议。
:::

# 🧱 第一性原理拆解：Transition

## 一句话定义

> Shell Transition 是一次窗口场景切换的协作协议：**应用请求变化并提供内容，WMS/ATMS 收集变化、协调就绪并描述动画目标，WM Shell 播放过渡，最后双方把窗口层级和资源收回稳定状态。**

这里的 Transition 不是单个 View 的动画，也不是「Activity 生命周期中的状态迁移」的别名。它组织的是一组窗口容器变化及其视觉过渡。

## 它解决什么问题？

「打开 B」不是只让 B 从透明变不透明：旧页面可能退后，新 Task 可能前移，壁纸和启动窗口可能参与，应用内容又在另一个线程、另一个进程里异步生成。

| 没有统一协调时 | 代价或风险 | 为什么单个应用解决不了 |
|---|---|---|
| 先改窗口几何，再等内容 | 新尺寸配旧内容，或露出过渡中间状态 | 应用不知道其他窗口何时改变 |
| 每个窗口自己决定动画时机 | 旧窗口退场与新窗口入场不同步 | 不同进程没有统一的变化集合 |
| 修改后再猜「发生了什么」 | 难以分辨新建、前移、后移、移除 | 需要变化前后的系统窗口账本 |
| 动画永久改写父层、透明度 | 动画完了窗口仍留在临时层级 | 临时视觉状态必须回到稳定管理状态 |
| 用 onResume/onDestroy 判断动画完成 | 生命周期与屏幕观测对不上 | 这些回调回答的是应用状态，不是合成状态 |

不使用整场协作，可以逐个窗口安排动画和同步，但那相当于把「收集、排序、同步、恢复」的协议分散重做。Shell Transition 把这些职责明确拆开。

## 基本事实（First Principles）

1. **应用状态和画面状态不是同一件事**：一个 Activity 可以已经进入 resumed 状态，而窗口尚未画出主内容；画面也可能继续使用之前的 buffer。
2. **一次切换涉及一组变化**：打开新页面时，旧页面也可能后退。整体场景与单个窗口的进入、退出必须分别表达。
3. **内容生成是异步的**：应用 UI、RenderThread、WMS 和合成器不共用一个同步调用栈，需要明确交汇点。
4. **内容和摆放方式可以分开改变**：应用产生像素，系统可以独立修改窗口表面的矩阵、位置、透明度和层级。
5. **过渡结束必须交还控制权**：把画面移到正确位置只是视觉责任结束，之后还有窗口账本、临时资源和应用生命周期的各自收尾。

## 从零重建

从这些事实推导出协议，而不是先背类名：

1. **先记变化前的状态**：否则修改完看见 B，无法知道 B 是新建还是从后台前移。于是有收集参与者及其初态的阶段。
2. **由拥有窗口账本的一方执行变化**：Task 归属、可见性和生命周期不是动画执行器的权限。于是 WMS/ATMS 继续拥有这些裁决。
3. **把必要条件汇合起来**：生命周期安排、后继页面确认、必要的绘制结果分别推进。于是有业务 readiness 与绘制同步，而不是只等一个 onResume。
4. **把初末差异翻译成动画目标**：动画执行方不需要整套 ActivityRecord，而需要目标、模式、边界、层级和 SurfaceControl。于是有 TransitionInfo。
5. **在显示层执行过渡**：Shell 根据目标选择默认或专用 handler，逐帧改变视觉属性；应用仍可独立更新内容。
6. **先归位，再确认收尾**：Shell 结束视觉责任、应用 finish 事务；Core 再执行自身 cleanup 与后续生命周期处理。否则临时动画层级会污染稳定窗口管理。

::: {.callout .ok}
**最重要的分工**：应用推进内容与生命周期，WMS/ATMS 描述并同步场景变化，Shell 执行视觉过渡。三者是协作关系，不是同一个「动画函数」的三个别名。
:::

# 🎓 费曼讲解：像剧场换场

## 生活类比

把一次从 A 切到 B 想成剧场换场：

> - **应用**是演员和布景制作方：准备新场景的内容。
> - **WMS/ATMS**是舞台调度：登记谁退出、谁进入、舞台最终怎样组织，以及必要的上台条件有没有满足。
> - **Shell**是舞台执行：移动幕布、淡入新场景、淡出旧场景，最后把临时道具收回。
> - **SurfaceFlinger**是最终把舞台状态显示给观众的一侧：它消费提交的表面状态和内容，不是 Activity 生命周期裁判。

::: {.callout .warn}
**类比局限**：真实系统不一定整场串行等待。不同轨道可并行，同轨道可排队或协商合并；「布景就绪」也不等于 GPU 已完成、屏幕已经呈现。启动窗口可以先撑住场面，不要求业务主内容已经全部完成。
:::

## 通俗解释

### 启动时，三方怎么对话？

1. 应用说：「打开 B。」公开的 startActivity 返回 void；正常返回或异常反映请求阶段的处理，不是动画播放完成证书。
2. WMS 说：「我先记住变化前的样子，再把 B 安排进 Task、调整窗口和生命周期。」
3. 应用侧收到系统安排，执行 onCreate/onResume 等适用的路径，建立窗口，按需绘制与报告。
4. WMS 说：「需要的操作、同步和依赖已经能交汇；这些目标进入，那些目标退出。」把 info 和事务交给 Shell。
5. Shell 说：「我选一个能处理这场景的 handler，先摆好初态，再播放。」
6. Shell 说：「视觉工作做完了，归位事务已应用。」Core 再继续清理。

### 退出为什么不是启动的倒放？

关闭方通常已经有可显示的旧内容，并不需要再画一张「退出帧」。真正可能需要等待的是：pause 的交接，以及被揭露的下层 Activity/Home 是否满足自己的同步条件。

点 `finish()` 也不意味着把整个进程搬走：当前 Activity 可以关闭，同进程的其他 Activity、服务或其他组件仍然存在。

## 🔴 难点标记

1. **“ready”不是一个万能完成信号**：WM 操作 readiness、绘制同步完成、Core PLAYING、Shell active/finish 和屏幕 present 回答不同问题。
2. **“退出”不是一种操作**：关闭 Activity、后台化 Task、删除任务与进程死亡必须分别分析。
3. **“leash”不等于“新建 Layer”**：它首先是动画控制用途；目标可使用既有容器 Surface，另外才有转场 root、固定旋转包装或 snapshot 等辅助对象。
4. **收集合入与动画 merge 是不同层**：前者发生在 Core 还收集变化时，后者发生在 Shell 已有动画正在播放时。

# 🏗️ 架构设计：三方的输入、状态与输出

## 先把三个观察边界钉住

| 视角 | 输入 | 自己维护什么 | 输出 | 不能拿什么冒充自己的完成 |
|---|---|---|---|---|
| **应用** | 启动/关闭操作、系统生命周期与窗口回调 | Activity/View 状态、应用内容、绘制同步事务 | 启动/finish 请求、生命周期回执、按需绘制报告 | onResume 不是主窗口 first draw，更不是整场 Shell finish |
| **WMS/ATMS（Core）** | 应用请求、Shell WCT、生命周期与绘制回执 | WindowContainer 初末状态、参与者、ready 条件、同步依赖、targets | TransitionInfo、start/finish 事务及后续清理 | Core PLAYING 不是屏幕已开始动画 |
| **WM Shell** | start request、ready 的 info/事务 | pending/ready/active、track、handler、Animator 与 merged 关系 | 视觉变换、finish 事务应用、通知 Core finish | finish callback 不是应用进程退出或 present fence |

**三个视角不保证是三个独立进程。** WM Shell 是组件/逻辑侧，SystemUI 集成可从 `WMShell.start` 找到调用点；进程与 executor 配置不能从名称直接推断。

## 组成与职责

| 侧 | 组件 | 职责与已核实定位 |
|---|---|---|
| 应用 | Activity / ActivityOptions | `Activity.startActivity`、`finish`、`moveTaskToBack` 提出请求；ActivityOptions 编码启动/动画参数 |
| 应用 | Instrumentation / ActivityClient | `Instrumentation.execStartActivity` 转发启动；`ActivityClient.finishActivity`、`moveActivityTaskToBack` 转发关闭/后台化 |
| 应用 | ActivityThread / TransactionExecutor | `executeTransactionItems`、`executeLifecycleItem` 与各 handle 方法执行系统安排的客户端状态路径 |
| 应用 | ViewRootImpl | `createSyncIfNeeded`、`registerCallbacksForSync`、`reportDrawFinished` 协调按需绘制报告 |
| 应用 | SurfaceSyncGroup | `addTransaction`、`markSyncReady`、`checkIfSyncIsComplete` 汇合事务与成员 |
| Core | ActivityStarter / ActivityRecord | `executeRequest`、`handleStartResult`、`finishIfPossible`、`completeResumeLocked` 安排 Activity/Task 变化 |
| Core | TransitionController | `createAndStartCollecting`、`requestStartTransition`、`requestCloseTransitionIfNeeded`、`setReady`、`finishTransition` 管理转场记录 |
| Core | Transition | `collect`、`start`、`onTransactionReady`、`calculateTargets`、`calculateTransitionInfo`、`finishTransition` 保存变化并交付 |
| Core | BLASTSyncEngine / SyncGroup | `onSurfacePlacement`、`tryFinish`、`finishNow` 汇合 readiness、依赖与子树同步事务 |
| Core | WindowOrganizerController | `startTransition` 接回 Shell start；`finishTransition` 接回完成与可选 WCT |
| Shell | Transitions | `requestStartTransition`、`onTransitionReady`、`processReadyQueue`、`playTransition`、`onFinish` 组织调度闭环 |
| Shell | DefaultTransitionHandler | `startAnimation` 选择默认窗口动画；`mergeAnimation` 在当前实现中加速结束既有动画，而非直接消费 incoming |
| Shell | DefaultSurfaceAnimator | `buildSurfaceAnimation` 构造逐帧 Animator 与事务执行 |
| Shell | RemoteTransitionHandler | `startAnimation` 将视觉责任交给远端实现，并接回结果 |

::: {.diagram caption="应用、Core 与 WM Shell 的组件和协议关系"}
```mermaid
flowchart LR
    subgraph APP
        ActivityThread --> Activity
        ActivityThread --> ViewRootImpl
    end
    subgraph WMS_ATMS
        TransitionController --> Transition
        Transition --> BLASTSyncEngine
        BLASTSyncEngine --> Transition
    end
    subgraph WM_SHELL
        Transitions --> DefaultTransitionHandler
        Transitions --> RemoteTransitionHandler
    end
    Activity --> TransitionController
    ViewRootImpl --> BLASTSyncEngine
    Transition --> Transitions
    Transitions --> TransitionController
```
:::

图中的跨侧箭头表示**协议关系**，实际经过 Binder、窗口会话、容器成员或线程投递，不表示 `ViewRootImpl` 直接调用服务端 `BLASTSyncEngine`。

## 四种身份，不要用错 token

| 身份 | 代表什么 | 用来对齐什么 |
|---|---|---|
| Activity token | 服务端 ActivityRecord 的身份 | Activity 生命周期及相关窗口归属 |
| IWindow / 窗口客户端 Binder | 一个窗口的反向回调和窗口请求身份 | add/relayout、resize、finishDrawing 等窗口协议 |
| transition token | 一场 Core/Shell 转场的身份 | request、ready、handler/track、merge、finish |
| SurfaceControl 句柄 | SF 表面身份/控制引用 | 动画目标、父层关系、矩阵/alpha 与资源引用 |

Activity token、IWindow、transition token 都可能是 Binder 对象，但**不是同一个编号体系，也不能互换**。一个转场可有多个 Activity/Task targets；一个 Activity 又可以在不同转场中反复参与。

`TransitionInfo.Change` 是传给 Shell 的变化描述，不是把完整 ActivityRecord 对象交给 Shell。它的 parent 描述参与者报告层级，不保证就是实际 Surface 父层。

## 两类发起入口

| 发起方向 | 真实入口 | 关键区别 |
|---|---|---|
| Core 发现应用/窗口变化 | `TransitionController.requestStartTransition` → `Transitions.requestStartTransition` → `WindowOrganizer.startTransition` | Shell 接回已有 token，询问 handler 是否补 WCT，再请求 Core start |
| Shell 主动操作 | `Transitions.startTransition` → `WindowOrganizer.startNewTransition` | 不必先收到 Core 的 requestStartTransition；可指定 handler |

初始化也分两条路：非统一 Shell Binder 的配置下，`Transitions.onInit` 自己注册一个独立的 `ITransitionPlayer`；统一配置则改由 `ShellTaskOrganizer.initializeDependencies/registerOrganizer` 接入，回调再转给 Transitions。**不能把「独立 player 注册」写成所有设备唯一的必经路径。**

## leash、转场 root 与组织层

| 对象/用途 | 来源与责任 | 容易误解的地方 |
|---|---|---|
| 稳定组织层 | WindowContainer 管理的 SurfaceControl | 不是只有带 buffer 的层才能参与动画 |
| Change 的目标 leash | `Transition.getLeashSurface` 通常返回已有容器 Surface；Display/固定旋转有特例 | 每个 target 不必新建一个动画 Layer |
| Transition root | `calculateTransitionRoots` 为转场组织动画层级 | 不等于 Task 本身，也不等于应用 ViewRootImpl |
| snapshot/特殊包装 | 按场景创建或持有 | 需各自清理，不能与目标稳定组织层一起笼统说成「全删」 |

归位父层由 `Transition.getOrigParentSurface` 读取**当前 WM 层级**。若转场期间发生 reparent，最终 parent 不必等于收集时的 parent。

## 五份事务不要混：四类 Surface 事务与 WCT

| 名称 | 产生/修改方 | 正常路径由谁应用 | 用途 |
|---|---|---|---|
| **startT** | BLASTSyncEngine 汇合同步事务，Transition 补充，Shell 可加初态/层级 | 接受播放的 handler；默认 handler 先 apply 再启动 Animator | 把交付状态与动画初态投入表面系统 |
| **animT** | DefaultSurfaceAnimator 从池取得并逐帧写入 | 动画 executor | 矩阵、alpha、必要 crop/圆角与帧时间线 |
| **finishT** | Core 构造归位操作，Shell/handler 可追加收尾 | `Transitions.onFinish` 统一应用 | 归位、最终 show/hide 与 Shell 侧收尾 |
| **cleanupT** | Core 构造 | `Transition.finishTransition` 的 Core 清理路径 | 临时 root/snapshot 等对象与引用的兜底清理 |
| **WCT** | Shell/organizer/handler 等提出容器操作 | WMS/ATMS 执行 | Task/窗口容器及配置操作，不是 SurfaceControl.Transaction |

这是常规成功路径的责任表。Core 保留 start/finish 的副本作失败恢复，`cleanUpOnFailure` 可兜底应用它们；**正常 finish 不是 Core 再把 Shell 已应用的 startT/finishT 重播一遍**。

远端的正常 finish 还可以返回 Surface 事务，由 RemoteTransitionHandler 合入 finishT。但普通 remote finish 的这套双事务语义，不能照搬到 remote merge 回调上：当前 merge 路径处理返回内容的方式不一样。

## 状态没有一条万能时间轴

| 观察点 | 回答什么 | 不能推导什么 |
|---|---|---|
| Core PENDING/COLLECTING | 记录已创建或正在收集初态和变化 | 新应用主窗口已创建/已画完 |
| Core STARTED | 已接到 start，应进入条件汇合 | 收集完全不能再增加；屏幕已播放 |
| WM readiness | 操作/生命周期条件满足，或相关 ready 条件汇合 | 所有窗口产生了新 buffer |
| 绘制同步完成 | 所需同步成员/依赖达到本轮完成条件 | 所有应用主窗口首帧都完成 |
| Core PLAYING | Core 停止本轮收集并移交动画控制 | Shell 已激活该 track 或已经呈现第一帧 |
| Shell ready/active/finish | 排队、播放、视觉责任结束 | 客户端 onDestroy 已执行或进程已退出 |
| Core FINISHED | 收到 finish 并执行 Core 收尾 | 后续生命周期、buffer release 全部瞬间结束 |
| present fence | 下游呈现同步 | 应用业务数据加载完成或所有资源已 release |

Ready 还可能被重新置回未就绪，具体怎么跟踪由配置分支决定；SE 超时也可以强制结束同步组。所以不能从「收到了 ready 交付」反推出「所有正常等待条件一定逐项满足」。

## 关键设计决策

| 决策 | 替代方案 | 为什么这样选 | 代价/边界 |
|---|---|---|---|
| Core 收集，Shell 播放 | 每窗口自行播放 | Core 有窗口账本，Shell 适合执行视觉策略 | 多层异步协议，日志要跨侧对齐 |
| 修改前保存初态 | 修改后猜变化 | 能区分进入、退出和前后移 | 必须正确收集参与者及祖先 |
| readiness 与同步分别汇合 | 只等 onResume | 生命周期安排不能证明内容可用 | 要处理绘制序号、依赖和超时 |
| target 可提升到父容器 | 每个 Activity 都单独动画 | 可整组移动、避免对子层重复播放 | 提升要满足父/兄弟变化及方向等限制 |
| 初态、逐帧、归位、cleanup 分离 | 一份事务管全部 | 明确各阶段控制权与失败恢复 | 同名变量不能当成同一份协议对象 |
| Shell handler 可拒绝/合并 | 固定一种全局动画 | 兼容默认、远端及专用场景 | merge 请求不代表已接受；默认实现有特殊行为 |

# ⚙️ 实现流程：从启动进入到退出收尾

## 主例与图例

主例一：Launcher/应用 A 请求启动 B 的新任务或新实例。B 可是新进程，也可是已有进程，进程创建细节见 04。

主例二：可见、RESUMED 的 B 正常 `finish()`，恢复下面的 Activity 或 Home。关闭最后一个 Activity 可让 Task 成为 CLOSE trigger，**最终动画 target 是否提升到 Task 仍要看条件**。

时序图为了保留三条视角泳道，把调用方、目标应用与后继页面合并在「应用侧」。它们实际可在不同进程；图是异步因果依赖，不是一个固定串行调用栈。

## 流程 1：应用启动——请求、收集、同步与入场

::: {.diagram caption="应用启动的三视角时序：start 应答与客户端准备异步交汇"}
```mermaid
sequenceDiagram
    participant A as 应用侧
    participant W as WMS / ATMS
    participant S as WM Shell
    A->>W: Activity.startActivity(B)<br/>Instrumentation 发起 Binder 请求
    W->>W: 创建或加入收集<br/>保存初态、修改 Task / Activity
    W->>S: requestStartTransition(token, request)
    par Shell start 应答
        S->>W: WindowOrganizer.startTransition<br/>已有 token + 可选 WCT
        W->>W: Transition.start → STARTED
    and 客户端与 WM readiness 各自推进
        W-->>A: 调度 Launch / Resume 等适用路径
        W->>W: completeResumeLocked / setReady<br/>不等于客户端 onResume 已返回
        A->>A: 生命周期、建立窗口、按需绘制
        A-->>W: finishDrawing(postDrawT, seqId)<br/>需要报告时才发生
    end
    W->>W: 汇合 readiness、依赖与子树同步<br/>正常满足或进入超时兜底
    W->>W: 计算 targets / TransitionInfo<br/>Core 进入 PLAYING
    W->>S: onTransitionReady<br/>info + startT + finishT
    S->>S: ready 队列 / track / handler<br/>摆初态、apply startT、播放
    S->>S: 动画结束、apply finishT
    S->>W: finishTransition(token, WCT)
    W->>W: Core cleanup 与后续处理
```
:::

| 步骤 | 方法 / 调用点 | 做了什么、为什么 |
|---|---|---|
| L1 应用请求 | `Activity.startActivity` → `startActivityForResult` → `Instrumentation.execStartActivity` → `ActivityTaskManager.getService` | 编码目标和 options，向 ATMS 请求启动；调用返回不是动画完成 |
| L2 建立收集 | `ActivityStarter.executeRequest` → `TransitionController.createAndStartCollecting` → `moveToCollecting` → `Transition.startCollecting` | 条件成立时尝试创建 OPEN 并建立同步组；已有收集、队列/同步冲突会改变路径 |
| L3 保存初态 | `ActivityStarter.startActivityUnchecked` → `TransitionController.collect` → `Transition.collect` | 在修改前保存 AR 与祖先状态，将参与者加入同步；祖先状态用于后续 target 提升 |
| L4 修改账本 | `ActivityStarter.startActivityInner` → `Task.startActivityLocked` → `RootWindowContainer.resumeFocusedTasksTopActivities` | 选择/复用 Task、加入与排序；后台启动、不可聚焦等条件不保证走前台 resume |
| L5 请求 start | `ActivityStarter.handleStartResult` → `TransitionController.collectExistenceChange/requestStartTransition` | 成功结果或 task-to-front 等按实际变化处理；纯 delivered-to-top 且无状态/顺序变化可 abort |
| L6 Shell 接回 | `Transitions.requestStartTransition` → `WindowOrganizer.startTransition` → `WindowOrganizerController.startTransition` → `Transition.start` | 询问 handler、接回已有 token；STARTED 不等于画完，Core 仍能继续收集 |
| L7 WM readiness | `ActivityRecord.completeResumeLocked` → `RootWindowContainer.executeAppTransitionForAllDisplay` → `DisplayContent.executeAppTransition` → `TransitionController.setReady` | 常规 resume 路径推进业务就绪。此步可先于 start 应答，真正同步放行还须等 start |
| L8 客户端内容 | `TransactionExecutor.executeTransactionItems/executeLifecycleItem` → `ActivityThread.handleLaunchActivity/handleResumeActivity` → `ViewRootImpl.createSyncIfNeeded/registerCallbacksForSync/reportDrawFinished` | 按当前客户端状态执行适用路径，按需汇合绘制事务；不是每次都重新建 Activity 或报告每一帧 |
| L9 同步完成 | `BLASTSyncEngine.onSurfacePlacement` → `SyncGroup.tryFinish/finishNow` | 正常须 ready、无未完成依赖且根子树 isSyncFinished；合并容器同步事务，超时有兜底 |
| L10 交付 | `Transition.onTransactionReady` → `calculateTargets/calculateTransitionInfo` → `TransitionController.moveToPlaying` | 生成 targets 和 info，退出本轮收集并进入 Core PLAYING，交给 Shell |
| L11 动画 | `Transitions.onTransitionReady/dispatchReady/processReadyQueue/playTransition` → `DefaultTransitionHandler.startAnimation` | Shell 排队选 handler；默认分支先 apply startT，再启动 Animator |
| L12 收尾 | `Transitions.onFinish` → `WindowOrganizer.finishTransition` → `WindowOrganizerController.finishTransition` → `TransitionController.finishTransition/Transition.finishTransition` | Shell 先应用 finishT，Core 再处理自己的 cleanup、引用与后续状态 |

### 应用视角：「我提交请求，但没有整场动画的完成票」

启动请求使用 `Activity.startActivity(Intent, Bundle)`；实际客户端执行由系统派发的 ClientTransaction 推进。`TransactionExecutor.executeLifecycleItem` 会先补到目标状态前，再执行具体生命周期 item：

<!-- source: frameworks/base/core/java/android/app/servertransaction/TransactionExecutor.java | TransactionExecutor.executeLifecycleItem -->
```java
        // Cycle to the state right before the final requested state.
        cycleToPath(r, lifecycleItem.getTargetState(), true /* excludeLastState */, transaction);

        // Execute the final transition with proper parameters.
        lifecycleItem.execute(mTransactionHandler, mPendingActions);
        lifecycleItem.postExecute(mTransactionHandler, mPendingActions);
```

这里注释中的「final transition」是**客户端生命周期状态迁移**，不是 Shell Transition 开始动画。

`ActivityThread.handleResumeActivity` 先执行 resume，再按可见性、finishing、已有窗口及 preserveWindow 等条件添加 DecorView。复用可能走 `handleNewIntent`；不是每次启动都 onCreate、建窗口或 fork 进程。

普通 Activity 公共 API 不交付整场 `TransitionInfo`、目标 leash 与统一 Shell 完成 token。但是不能扩大成「app 进程永远拿不到任何 leash」：Splash 迁移中，框架可经 `TransferSplashScreenViewStateItem` → `ActivityThread.handleAttachSplashScreenView` 收到 startingWindowLeash，这是另一条子协议。

### 应用绘制怎样接入同步？

| 步骤 | 定位 | 关键条件 |
|---|---|---|
| 按报告请求创建同步组 | `ViewRootImpl.createSyncIfNeeded` | 消费已有绘制报告请求并按条件建组；首次 relayout、resize/redraw 等可触发报告标志。已有对应 WMS sync 或不需报告时不新建 |
| 捕获同步事务 | `ViewRootImpl.registerCallbacksForSync` | 硬件绘制按是否需要 buffer 调用 BLAST 的 syncNextTransaction，捕获事务后加入组；无 buffer/软件绘制有其他收尾分支 |
| 汇合 | `SurfaceSyncGroup.addTransaction/markSyncReady/checkIfSyncIsComplete` | 组内事务与成员完成条件汇合，不等于 GPU 已呈现 |
| 回报 | `ViewRootImpl.reportDrawFinished` → `IWindowSession.finishDrawing` | 按需 oneway 回报；稳态 invalidate 不必每帧调用 |
| 服务端接入 | `WindowManagerService.finishDrawingWindow` → `WindowState.finishDrawing` → `WindowContainer.onSyncFinishedDrawing` | 根据有效绘制序号更新本轮同步状态，不把旧回执当成新完成 |

原样的绘制报告方法（15 行）：

<!-- source: frameworks/base/core/java/android/view/ViewRootImpl.java | ViewRootImpl.reportDrawFinished -->
```java
    private void reportDrawFinished(@Nullable Transaction t, int seqId) {
        logAndTrace("reportDrawFinished seqId=" + seqId);
        try {
            mWindowSession.finishDrawing(mWindow, t, seqId);
        } catch (RemoteException e) {
            Log.e(mTag, "Unable to report draw finished", e);
            if (t != null) {
                t.apply();
            }
        } finally {
            if (t != null) {
                t.clear();
            }
        }
    }
```

这里的 `t` 是该报告携带的绘制事务，**不是 Shell 的整场 startT/finishT**。异常分支的本地 apply 不能解读成应用接管 Shell 动画。

`mRelayoutSeq` 与绘制/同步报告序号也不是同一个字段。报告使用的 seqId 在配置分支中可取 mSeqId 或 mSyncSeqId；不要统一写成「等于 relayout 编号」或「就是 buffer frameNumber」。

### WMS 视角：「我要知道谁真的变了，不能只看启动 Intent」

整体 `TransitionInfo.type` 描述请求场景；每个 Change.mode 来自参与者初末状态和 existence 标记。`Transition.ChangeInfo.getTransitMode` 的可见性分支如下（方法还有其他特殊判定）：

<!-- source: frameworks/base/services/core/java/com/android/server/wm/Transition.java | Transition.ChangeInfo.getTransitMode -->
```java
            final boolean nowVisible = wc.isVisibleRequested();
            if (nowVisible == mVisible) {
                return TRANSIT_CHANGE;
            }
            if (mExistenceChanged) {
                return nowVisible ? TRANSIT_OPEN : TRANSIT_CLOSE;
            } else {
                return nowVisible ? TRANSIT_TO_FRONT : TRANSIT_TO_BACK;
            }
```

因此：

- 整体 OPEN 可以有旧页面 TO_BACK、新页面 OPEN。
- 恢复已有任务可能有 TO_FRONT，而应用进程完全不用新建。
- 纯顺序、reparent 或其他变化可以报告 CHANGE；不能只看可见性片段概括完整方法。
- `convertToTranslucent/convertFromTranslucent` 在条件成立时也可请求 TO_FRONT/TO_BACK，所以类型本身不能唯一证明「启动/退出」。

### target 为什么可能是 Task，而不是每个 Activity？

`Transition.calculateTargets` 通过 `tryPromote/canPromote` 尝试把目标提升到父容器。提升不是无条件的：父级必须可动画且有变化，可见的兄弟不能漏掉，参与的兄弟经 reduceMode 归并后方向要一致，还要满足 reparent、wallpaper 等限制。

OPEN/TO_FRONT 可以归并成进入方向，CLOSE/TO_BACK 可以归并成退出方向；不要求原始 mode 字面完全相同。`populateParentChanges` 再建立报告用的参与者层级。

**Shell 不在默认动画 helper 中执行这次 Core promotion。** 它消费 Core 给出的 targets，并通过 `TransitionInfo.isIndependent` 避免给已由父目标整体带动的子 Activity 再播重复动画。

### Ready 不是「B 主窗口 first draw」

| 可提前完成同步的场景 | 已核实条件 | 不能扩大成 |
|---|---|---|
| Shared starting window | `ActivityRecord.isSyncFinished` 在 Task 有 shared starting data、顶部启动窗口同步已 ready、unknown-app visibility 已解析时可完成 | 任何 Splash 显示都代表业务主窗口已画完 |
| 已有绘制状态 | `WindowState.isSyncFinished` 对最新配置已报告、窗口已 drawn 且相关绘制/同步序号满足时可完成 | 任意旧 buffer 都可以复用 |
| 不可见/透明窗口 | WindowState/WindowContainer 的同步判定可跳过不可见或完全透明路径 | 关闭窗口无条件立即完成；pausing 的 AR 仍可能要等待 pause |
| 覆盖父级的已完成子节点 | WindowContainer 子树同步可由已完成的覆盖节点挡住下层等待 | 所有子窗口都必须再画一帧 |
| 超时兜底 | BLASTSyncEngine 可强制 finishNow | 收到 ready 证明所有正常条件都满足 |

使用 BLASTSyncEngine 这个类，也不等于始终同步所有应用 buffer：同步方式和 ready 跟踪存在配置分支。本篇没有检查设备运行时属性值。

### Shell 视角：「请求到了不等于目标已经 ready，ready 到了也可能排队」

1. `Transitions.requestStartTransition` 按逆序询问各 handler 的 handleRequest；只要拿到非 null 的 WCT（空 WCT 也算），就能确定优先 handler，然后接回已有的 token。
2. `onTransitionReady` 收到 info、startT、finishT 后，按 track 排入 ready 队列；它不等于马上在屏幕上播放。
3. `processReadyQueue/playTransition` 激活队首，布置动画层级；先试预选的 handler，被拒绝再按顺序尝试其他 handler。Default 是兜底，不是所有转场都固定走它。
4. `DefaultTransitionHandler.startAnimation` 选择动画，`DefaultSurfaceAnimator.buildSurfaceAnimation` 建 Animator；**先 apply startT，再投递 Animator.start**。
5. `DefaultAnimationAdapter.applyTransformation` 将矩阵、alpha 与必要的 crop/圆角写入目标 leash。应用可以同时继续出内容，不必每帧重新绘制整场窗口过渡。

## 流程 2：应用退出——finish、pause 交接与关闭动画

::: {.diagram caption="普通 finish 退出的三视角时序：关闭方与被揭露页面分别推进"}
```mermaid
sequenceDiagram
    participant A as 应用侧
    participant W as WMS / ATMS
    participant S as WM Shell
    A->>W: ActivityClient.finishActivity(token)
    W->>W: 校验、标 finishing、选择 trigger
    alt 本次需要新建 CLOSE
        W->>W: 创建 CLOSE、建立收集与同步组
        W->>S: requestStartTransition（新 token）
    else 加入已有正在收集的转场
        W->>W: 复用当前收集<br/>本次 finish 不补发 start request
    end
    W->>W: collectClose 保存 trigger 初态<br/>再修改 visibleRequested、按条件延迟 commitVisibility
    par 本场的 start 握手
        opt 本场尚待 Shell start 应答
            S->>W: startTransition(token, WCT)
            W->>W: Transition.start
        end
    and pause 与后继页面
        W-->>A: 调度关闭方 pause（适用时）
        A-->>W: activityPaused
        W->>W: completePause / completeFinishing<br/>可能继续等待而非立即 destroy
        W-->>A: 恢复下层 Activity / Home
        A-->>W: 下层页面按需绘制报告
        W->>W: readiness 与同步条件汇合
    end
    W->>S: onTransitionReady<br/>关闭与被揭露目标的 info / 事务
    S->>S: 退出 / 进入动画<br/>整体 type 和单个 mode 分别选策略
    S->>S: 动画责任结束、apply finishT
    S->>W: finishTransition(token, WCT)
    W->>W: Core cleanup / 条件式停止与销毁安排
    W-->>A: 后续 stop / destroy（适用时）
    A-->>W: 生命周期回执（进程死亡时可能没有）
```
:::

| 步骤 | 方法 / 调用点 | 做了什么、为什么 |
|---|---|---|
| F1 请求关闭 | `Activity.finish` → `ActivityClient.finishActivity` → `ActivityClientController.finishActivity` | 校验 token/history、lock-task 与 controller；特殊 finishTask 值另有任务移除分支 |
| F2 标 finishing | `ActivityRecord.finishIfPossible/makeFinishingLocked` | 重复 finish、不在 root task 等可取消；计算 endTask：没有非 finishing Activity 且不是 clearing-to-reuse 时，trigger 可是 Task |
| F3 建立/加入关闭收集 | `TransitionController.requestCloseTransitionIfNeeded` → `Transition.collectClose/collectExistenceChange` | 没有全局收集且 trigger visibleRequested 才新建 CLOSE；已有收集则加入，不保证独立 CLOSE |
| F4 改可见请求 | `ActivityRecord.setVisibility/setVisibilityInner` | 先 collect 再改 visibleRequested；collecting 时可延迟 commitVisibility，使退出画面仍可被组织 |
| F5 pause 交接 | `TaskFragment.startPausing` → `TransitionController.setReady(false)` | 主例为 RESUMED 且尚无 pausing Activity；等待交接以避免漏收后继页面 |
| F6 接回 pause | `ActivityClientController.activityPaused` → `ActivityRecord.activityPaused` → `TaskFragment.completePause` → `ActivityRecord.completeFinishing` | 确认 PAUSED；替代页面未可见或仍 inTransition 时可进入 STOPPING/等待列表，不立即销毁 |
| F7 恢复下层 | `RootWindowContainer.resumeFocusedTasksTopActivities` → 后继 `ActivityRecord.completeResumeLocked` → `DisplayContent.executeAppTransition` | 恢复下层 Activity/Home，沿常规 readiness 路径推进 |
| F8 start/同步交汇 | `WindowOrganizerController.startTransition` → `Transition.start`；`BLASTSyncEngine.onSurfacePlacement` → `SyncGroup.tryFinish/finishNow` | start 应答、pause 与下层同步不是一条串行调用栈；关闭方不必再产一帧退出内容 |
| F9 交付和播放 | `Transition.onTransactionReady` → `Transitions.onTransitionReady/playTransition` → `DefaultTransitionHandler.startAnimation` | 计算关闭/揭露变化；targets 可以是 Task 或 Activity，取决于提升和独立性 |
| F10 Shell 收尾 | `Transitions.onFinish` → `WindowOrganizer.finishTransition` | 汇总、应用 finishT，再回 Core；若已合并其他转场，随后逐 token 通知 finish |
| F11 Core 收尾 | `WindowOrganizerController.finishTransition` → `TransitionController.finishTransition` → `Transition.finishTransition` | 可选 WCT 先应用，再清理自身事务/引用、提交符合条件的不可见状态、安排后续处理并标 FINISHED |
| F12 生命周期清理 | `ActivityTaskSupervisor.scheduleProcessStoppingAndFinishingActivitiesIfNeeded/processStoppingAndFinishingActivities` → `ActivityRecord.destroyIfPossible/destroyImmediately` → `ActivityClientController.activityDestroyed` → `ActivityRecord.destroyed/removeFromHistory` | 正常客户端回报后移除记录；Task.removeChild/removeIfPossible 再按保留与延迟规则处理空 Task |

### 应用视角：「finish 调用返回，不等于整场退出完成」

请求被接受后，客户端可标记 mFinished，但清理由系统安排。不要把 onPause、onStop、onDestroy 强行写成每条退出路径都依次发生：

- 已停止或非前台的 Activity 可以省去重复阶段。
- destroy 路径可以补必要的 pause/stop，配置重建又不等于关闭服务端 ActivityRecord。
- 进程死亡可能根本没有后续 Java 生命周期回调。
- 正常主例中，stop/destroy 处理可以晚于动画；不能把这个典型顺序推广到所有退出/失败路径。

`finishAfterTransition()` 指 Activity Scene transition 的退出协调，不是普通应用用来「等整场 Shell Transition finish」的 API。

### WMS 视角：「关闭 trigger，不等于已经删除整个 Task」

1. 先记录初态，后改 visibleRequested，才能计算正确的 CLOSE/TO_BACK 等模式。
2. 最后一个 Activity 可提前让 Task 成为 CLOSE trigger，但 Task 实际移除还受 reuse、organizer、延迟移除等规则控制。
3. pause 还在交接时，关闭方 AR 的同步完成可能继续等待；不可见窗口免重画，并不免除所有业务等待。
4. 后继页面若已有满足条件的绘制状态，不必每次重画一帧；若需新内容则应等它自己的同步路径。
5. finish 转场、移除 WindowState/ActivityRecord、移除 Task、删除 Recents、杀进程是不同操作。

退出过程中，Core 构造归位事务交给 Shell；`Transition.buildFinishTransaction` 的原样片段如下。它准备的操作要由后续 Shell finish 路径按契约应用，而不是在这里宣告 Activity 已销毁：

<!-- source: frameworks/base/services/core/java/com/android/server/wm/Transition.java | Transition.buildFinishTransaction -->
```java
            final WindowContainer<?> target = mTargets.get(i).mContainer;
            if (target.getParent() == null) continue;
            final SurfaceControl targetLeash = getLeashSurface(target, null /* t */);
            final SurfaceControl origParent = getOrigParentSurface(target);
            // Ensure surfaceControls are re-parented back into the hierarchy.
            t.reparent(targetLeash, origParent);
            t.setLayer(targetLeash, target.getLastLayer());
            t.setCornerRadius(targetLeash, 0);
            t.setShadowRadius(targetLeash, 0);
            t.setAlpha(targetLeash, 1);
```

### Shell 视角：「我播的是目标变化，不是播放 onDestroy」

默认动画策略同时看整体 type、单个 Change.mode 和 target 类型。`enter` 通常由 mode 是否 OPEN/TO_FRONT 决定：

| 整体 type | 常规 Task 目标 | 常规 Activity/non-task 目标 |
|---|---|---|
| OPEN | taskOpenEnter/ExitAnimation | activityOpenEnter/ExitAnimation |
| CLOSE | taskCloseEnter/ExitAnimation | activityCloseEnter/ExitAnimation |
| TO_FRONT | taskToFrontEnter/ExitAnimation | 常规分支同左 |
| TO_BACK | taskToBackEnter/ExitAnimation | 常规分支同左 |

定位：`DefaultTransitionHandler.loadAnimation` → `TransitionAnimationHelper.loadAttributeAnimation`；后者根据整体 type、Change.mode 与 task/non-task 等条件选择表中的 WindowAnimation 属性。`loadCustomActivityTransition` 则消费已选择的 custom Activity enter/exit 资源，不是此表常规属性选择的入口。

表格排除 remote、专用 handler、freeform、壁纸/梦境及 translucent 等特例。不能据此断言动画有统一的滑动方向或固定时长；本篇没有读动画 XML，也没有测设备动画配置。

父 Task 本身若是可见性 change，子 Activity 通常就不 independent，不会再重复播放；Activity 也可以独立动画。Shell 并不是「无论什么退出都只播 Task」。

## 流程 3：视觉结束怎样回到稳定状态？

::: {.diagram caption="视觉完成闭环：Shell finishT、Core cleanup 与应用生命周期分别收尾"}
```mermaid
sequenceDiagram
    participant A as 应用侧
    participant W as WMS / ATMS
    participant S as WM Shell
    S->>S: Animator end / cancel 去重<br/>默认分支结束前补到终态
    S->>S: 全部 Animator 完成<br/>TransitionFinishCallback
    S->>S: Transitions.onFinish<br/>合并收尾、apply finishT
    S->>W: WindowOrganizer.finishTransition<br/>token + 可选 WCT
    W->>W: 应用 WCT（若有）<br/>TransitionController.finishTransition
    W->>W: Transition.finishTransition<br/>Core cleanup / 引用释放 / 不可见提交
    W-->>A: 后续生命周期安排（需要时）
    A-->>W: stop / destroy 等回执
    Note over A,S: 三方事件都不能替代 SurfaceFlinger present fence<br/>也不能替代 buffer release 完成
```
:::

### Shell 整体完成回调是什么？

本基线的 `Transitions.TransitionFinishCallback` 只有一个 WCT 参数：

<!-- source: frameworks/base/libs/WindowManager/Shell/src/com/android/wm/shell/transition/Transitions.java | Transitions.TransitionFinishCallback.onTransitionFinished -->
```java
        void onTransitionFinished(@Nullable WindowContainerTransaction wct);
```

这是可选的**容器操作事务**。不要把它叫作 start/finish Surface 事务。

默认实现里，`onAnimationEnd` 和 `onAnimationCancel` 都进入同一个去重的 finisher；动画从列表里移除之后，要等整个列表空了才调用 finish callback。回调之后不能再继续操纵这些动画 surfaces，否则可能污染后继转场，或污染已归还的控制状态。

### finishT 怎么归位？

退出流程中给出的 `Transition.buildFinishTransaction` 摘录展示 parent、layer、圆角、阴影和 alpha 的恢复。还有最终 show/hide、transform 恢复等操作；config-at-end 有延后恢复的例外。要点不是「所有属性硬重置就行」，而是遵守 Core 提供的最终组织状态和本场契约。

Core 发出 info 之后会释放自己那部分动画表面引用，这不等于销毁 Shell 手里的副本。release、清理临时 root、关闭 Activity、旧 buffer 被消费者释放——这是几件不同的事，不是同一个事件。

## 并发补充：启动中又退出——先分清 Core 合入与 Shell merge

| 第二次变化发生时 | 所在层 | 需要检查什么 |
|---|---|---|
| Core 仍在 collecting/started 收集 | WMS/ATMS | 新变化是否加入已有 Transition，初态和 existence 是否正确记录 |
| 第一场已交付，Shell 同 track 正在播放 | Shell | incoming ready 是否向 active handler 请求 merge、handler 是否真的接回 callback |
| handler 接受 merge | Shell | incoming 进入 active 的 merged 列表，不另调用 incoming.startAnimation；最终一起汇总收尾并逐 token 通知 Core |
| handler 没有回 merge callback | Shell | 未接受；incoming 保留 ready，等前一场结束再独立播放 |
| 不同 track | Shell | 可并行，但 onMerged 不允许跨 track；强同步/SLEEP 等还有汇合与强制收尾策略 |

特别注意默认实现。`DefaultTransitionHandler.mergeAnimation` 并未应用 incoming 事务或调用 incoming 的 finish callback，它只加速结束 mergeTarget 的 Animator：

<!-- source: frameworks/base/libs/WindowManager/Shell/src/com/android/wm/shell/transition/DefaultTransitionHandler.java | DefaultTransitionHandler.mergeAnimation -->
```java
    public void mergeAnimation(@NonNull IBinder transition, @NonNull TransitionInfo info,
            @NonNull SurfaceControl.Transaction startT,
            @NonNull SurfaceControl.Transaction finishT,
            @NonNull IBinder mergeTarget,
            @NonNull Transitions.TransitionFinishCallback finishCallback) {
        ArrayList<Animator> anims = mAnimations.get(mergeTarget);
        if (anims == null) return;
        for (int i = anims.size() - 1; i >= 0; --i) {
            final Animator anim = anims.get(i);
            mAnimExecutor.execute(anim::end);
        }
    }
```

所以「看到 merge 请求」不能作为「第二场已融合成第一场」的证据。默认实现通常促使旧场结束，incoming 随后独立播放。

无可见动画、空 root、完全 occluded 这类情况，可以走 abort/no-op 或即时 finish；这些路径同样要遵守收尾顺序。Default 会因禁动画等条件立即回调，但这不一定等于 Core/Shell 所有层都标了 aborted。

深入细节见 [Shell Transition 请求组合与动画合并](../android-shell-transition-merge.html)。

## 生命周期、线程与性能

- **应用侧**：Activity/View 生命周期和录制主要在主线程；内容绘制还涉及 RenderThread。绘制报告只在需要时发生，不能把每帧 invalidate 当作转场同步请求。
- **Core**：Binder 请求进入服务端后，窗口账本在自身同步/锁约束下推进；surface placement 汇合本轮同步结果。start 应答、业务 ready、pause 回执和绘制回执可能异步交汇。
- **Shell**：player/organizer 回调投递 main executor，ready/track/handler 在这侧调度；默认 Animator 的启动与逐帧 Surface 事务在动画 executor 推进，结束再回 main executor。
- **等待成本**：pause、后继页面、配置与绘制序号、同步依赖都可能延长收集；但可见动画时长和 ready 超时不是同一个计时器。
- **默认动画时长**：加载的 Animation 可被限制 duration 后再乘 animation scale，不能把某次观测时长当作固定协议常量。
- **版本/配置**：统一 Shell Binder、ready 跟踪、同步方式、preserveWindow、软件/硬件绘制和 starting window 分支会改变具体路径；文中没有声称这些设备开关已实测。
- **故障兜底**：同步超时、远端异常或 player 失败可以走恢复/收尾路径。看到 finish 不证明所有正常动画帧都播放了。

::: {.callout .ok}
**四类“完成”分别查**：应用生命周期回执、WMS 同步交付、Shell 视觉 finish、SF present/release。任何一个都不能冒充另外三个。
:::

# 🛠️ 应用与适用场景：怎么请求、怎么观察、怎么排查

## API 速查

| 层 | API / 定位 | 作用 | 注意点 |
|---|---|---|---|
| 普通应用 | `Activity.startActivity`、`ActivityOptions.makeScaleUpAnimation/toBundle` | 请求启动并提供动画参数 | 参数不代表拿到整场 TransitionInfo/leash，也不保证所有 handler 按该效果播放 |
| 普通应用 | `Activity.finish` | 请求关闭当前 Activity | 不等于杀进程、清空 Task 或删除 Recents |
| 普通应用 | `Activity.moveTaskToBack` | 请求后台化所在 Task | false 参数限根 Activity；true 允许非根 Activity 发起。返回 true 不是动画/present 完成 |
| 普通应用 | `Activity.finishAfterTransition` | Activity Scene transition 退出协调 | 不是等待整场 Shell Transition finish 的公共 API |
| 平台 Core | `TransitionController.requestStartTransition/requestCloseTransitionIfNeeded` | 创建/接续转场协作 | 不是普通应用可直接调用的 SDK API |
| 平台 Shell | `Transitions.startTransition`、`WindowOrganizer.startNewTransition/startTransition` | Shell 主动发起或接回 Core 的 start | 平台组件接口；已有 token 与新建 token 入口不同 |
| 动画 handler | `DefaultTransitionHandler.startAnimation/mergeAnimation` | 接受播放或响应 merge | 接受后要遵守事务与 finish 契约；merge 请求不等于接受 |
| 描述对象 | `TransitionInfo.Change.getMode/getLeash`、`TransitionInfo.isIndependent` | 读取变化模式、目标表面和动画独立性 | 整体 type、mode、报告 parent、实际 Surface parent 分别判断 |
| 完成协议 | `Transitions.TransitionFinishCallback.onTransitionFinished` | 交还视觉责任，携带可选 WCT | 正常 handler 不自行 apply finishT；callback 不是 Activity 销毁回执 |

## 典型用法一：普通应用请求启动

下面两类放同一包并在 manifest 注册；LauncherActivity 配置启动入口。普通 Kotlin Android 项目，相关 ActivityOptions API 需 API 16+。

示例只演示请求接入，不强行模拟冷启动、新 Task 或整套预测返回；点击时源 View 已布局，系统仍可因场景/handler 决策改变实际效果。

```kotlin
import android.app.Activity
import android.app.ActivityOptions
import android.content.Intent
import android.os.Bundle
import android.widget.Button

class LauncherActivity : Activity() {
    override fun onCreate(state: Bundle?) {
        super.onCreate(state)
        val open = Button(this).apply { text = "打开详情" }
        open.setOnClickListener {
            val options = ActivityOptions.makeScaleUpAnimation(
                open, 0, 0, open.width, open.height)
            startActivity(Intent(this, DetailActivity::class.java), options.toBundle())
        }
        setContentView(open)
    }
}
```

对应 L1：应用提供 intent/options。后续转场类型、target 和 handler 不由这几行代码直接指定。

## 典型用法二：明确关闭当前 Activity

```kotlin
import android.app.Activity
import android.os.Bundle
import android.widget.Button

class DetailActivity : Activity() {
    override fun onCreate(state: Bundle?) {
        super.onCreate(state)
        val close = Button(this).apply { text = "关闭详情" }
        close.setOnClickListener { finish() }
        setContentView(close)
    }
}
```

对应 F1：明确关闭按钮请求 finish，不是模拟系统 Back。

若业务要把**整个所在 Task 后台化而保留 Activity**，可在 Activity 中按需调用 `moveTaskToBack(true)`；它允许非根 Activity 发起，仍受系统策略约束，不能说等价于 Home 键的完整策略入口。

示例已核对对应公开 API 签名，未运行 Android 编译或设备测试。

## 退出方式对照：不能都写成 CLOSE

| 操作 | 应用/账本语义 | 转场观察 | 清理边界 |
|---|---|---|---|
| finish 单个 Activity | 标当前 AR finishing | 可新建 CLOSE，也可加入已有收集 | Task 还有 Activity 时不等于关闭 Task |
| finish 最后 Activity | endTask 可选择 Task trigger | target 可提升到 Task，仍有条件 | Task 移除、Recents 保留/删除与进程存活另判 |
| moveTaskToBack / 返回 Home | 主要改变排序、可见性，不等于标 finishing | Task.moveTaskToBack 路径可请求 TO_BACK，已有 OPEN 时可合入 | Activity/Task/进程不因此必然删除；Home 策略入口未在此展开 |
| 系统 Back | 受返回策略、根 Launcher Activity 与预测返回影响 | 不保证等于明确 finish 按钮的协议 | 根 Launcher Activity 默认 Back 可后台化；预测返回另有准备/提交协议 |
| 进程死亡 | 客户端对象消失，AR.handleAppDied 可保留记录供重启或移除 | 可能产生窗口变化，但不是正常 finish 证明 | onDestroy 可不调用；不保证整个 Task 关闭 |
| 复用/配置变化 | 可能 onNewIntent、relaunch 或 preserveWindow | 是否有可见 targets 取决于实际状态变化 | 客户端实例销毁不等于服务端 AR 删除 |

## 适用场景：真实框架调用方

| 场景 | 为什么适合这套模型 | 真实使用者（类名.方法名） |
|---|---|---|
| 应用启动进入 | 汇合目标 Activity、旧页面和必要内容 | `ActivityStarter.executeRequest/handleStartResult` |
| 当前页面关闭返回 | 组织关闭方、pause 交接与被揭露页面 | `ActivityRecord.finishIfPossible`、`TaskFragment.completePause` |
| 任务前后移 | 排序/可见性变化不需要新建进程 | `Task.moveTaskToBack/moveTaskToBackInner`、`ActivityTaskSupervisor.findTaskToMoveToFront` |
| 常规窗口入场/退场动画 | 消费 Core targets 并按独立性播放 | `DefaultTransitionHandler.startAnimation/loadAnimation` |
| 自定义 Activity 动画资源消费 | 对符合条件的 Activity 变化加载 app 动画 | `TransitionAnimationHelper.loadCustomActivityTransition` |
| 远端/专门视觉实现 | 视觉责任可交给专门实现，Core 账本仍留服务端 | `RemoteTransitionHandler.startAnimation` |
| 快速启动后退出 | 必须区分 Core 合入、Shell 排队与 merge 接受 | `Transitions.processReadyQueue/onMerged/onFinish` |

## 不适用场景与替代方案

| 场景 | 为什么不适合 | 替代方案 |
|---|---|---|
| 单个 View 的点击/展开动画 | 没有整场 WindowContainer 变化，不需要 Core/Shell token | View 属性动画、View 内 transition 或 Compose 动画 |
| 等业务数据完整加载 | starting window/已有绘制可使同步早于业务内容完成 | 应用自己的加载状态与首屏完成定义 |
| 保证退出前保存成功 | 进程死亡可能不调用 onDestroy，finish 也不是持久化事务 | 独立持久化协议，在合适业务时机提交 |
| 判断像素已上屏 | Shell finish 与事务 apply 不等于 present fence signal | 图形帧时间线、present fence/合成侧证据，参见 08 |
| 普通 app 直接操作所有窗口 leash | 公共 API 不交付整场控制权，平台接口有权限/集成边界 | 使用公开 Activity/窗口 API；系统组件按平台契约接入 |

## 常见坑与排查

| 现象 | 可能的误读或原因 | 排查方向 |
|---|---|---|
| onResume 之后仍显示启动画面 | 生命周期、starting window 与主内容混为一谈 | 分查客户端窗口/绘制、StartingWindow 同步、业务加载，不用 onResume 代替 first draw |
| Core 已 PLAYING，Shell 没有明显动画 | Core 交付不等于 Shell active；可能排队、专用 handler 或 no-op | 对齐 transition token，看 ready/track/handler 与 executor |
| 收到 ready，但主窗口还没画完 | starting window、已有状态、覆盖子树或超时放行 | 看同步成员、绘制序号和放行原因，不反推所有应用都已重画 |
| app 只报了一次 finishDrawing | 它不是每帧 ACK | 先看是否需要本轮 report/sync，稳态出帧走 buffer 管线 |
| 发出 merge 请求，后来又播了一场 | merge 未被接受；Default 只加速结束旧动画 | 必须看到 incoming merge callback/onMerged，不能只看 request |
| 动画结束后位置、alpha 或 parent 异常 | finishT 未按契约应用，或回调后继续修改 leash | 看 Transitions.onFinish、Core 当前父层及目标归位，别重复应用旧 startT |
| finish 后进程仍在 | 把 Activity、Task 和进程当同一生命周期 | 看剩余组件与任务策略，正常 finish 不要求杀进程 |
| onDestroy 日志缺失 | 进程可直接死亡或走不同客户端路径 | 对照进程/AR 清理证据，不把持久化仅放 onDestroy |
| 把 Splash exit listener 当整场 finish | 它是启动窗迁移/退出子协议 | 分开 Splash、副本 pre-draw、主内容绘制和 Shell 完成 |
| 一个 Activity 一定对应一个动画 target | 忽略父级 promotion 和 independent 判定 | 查看实际 TransitionInfo changes、parent 与 TaskInfo |

## 三侧日志怎样对齐？

不要先按 onResume 时间戳猜「动画开始」。先找同一个 **transition token**，再补 type、参与者、同步身份和窗口身份。

| 侧 | 先回答的问题 | 对齐材料 |
|---|---|---|
| 应用 | 请求了什么？执行了哪些生命周期？是否需要绘制报告？ | Activity/窗口 token、客户端状态、reportDrawFinished 的序号、内容绘制证据 |
| Core | 谁被收集？初末状态是什么？ready/同步为何完成？ | transition token、type、参与者与 targets、同步组/依赖、可见请求与 finish 状态 |
| Shell | 收到 request/ready 后排在哪？谁接受播放或 merge？ | 同 token、track、pending/ready/active、handler、merge callback、onFinish |
| 合成侧 | 事务/内容什么时候实际呈现和释放？ | 对应 Layer/buffer/帧时间线、present/release fence，而非生命周期推测 |

可从设备支持的 `dumpsys activity activities`、`dumpsys window`、Shell/WM 日志和 Winscope 记录入手；日志开关、字段与输出内容依版本配置而异，不保证默认 dump 一定打印表中全部材料。

::: {.callout .danger}
**不要只凭单侧日志下结论**：onResume 不证明 ready，Core PLAYING 不证明 Shell 首帧，Shell finish 不证明 app 销毁，更不证明进程死亡或当前 buffer 已 release。
:::

# 🤔 苏格拉底提问：三侧时钟与控制权

## 基础检验

**Q1 [概念澄清/L1]**：`onResume`、WM readiness、绘制同步完成、Shell finish 分别回答什么问题？

<details>
<summary>💡 参考思路</summary>

onResume 回答客户端生命周期；WM readiness 回答操作/生命周期安排是否满足交付条件；绘制同步回答本轮需要等待的成员/依赖能否完成；Shell finish 回答视觉责任是否结束。它们都不能单独替代 present fence。参照 `ActivityThread.handleResumeActivity`、`Transition.setReady`、`BLASTSyncEngine.onSurfacePlacement` 和 `Transitions.onFinish`。

</details>

**Q2 [假设探查/L2]**：整体 type 是 OPEN，为什么里面可以有 TO_BACK？为什么不能凭 CLOSE 就证明应用进程退出？

<details>
<summary>💡 参考思路</summary>

整体 type 描述请求场景；Change.mode 描述某个参与者初末状态。新页进入时旧页可能后移；`Transition.ChangeInfo.getTransitMode` 看 visibleRequested 和 existence 等状态，不看 fork 或进程是否存活。CLOSE 是窗口变化/动画组织语义，Activity/Task/进程生命周期分别判断。

</details>

## 进阶追问

**Q3 [因果追问/L3]**：如果去掉同步，WM 修改几何后直接播放，会怎样？如果仍有启动窗口，结论是否相同？

<details>
<summary>💡 参考思路</summary>

[推断] 可能让新几何与旧内容组合，或暴露没有准备好的中间状态。源码用 `Transition.collect`、`BLASTSyncEngine` 与 `ViewRootImpl.reportDrawFinished` 等节点汇合必要结果。但真实等待有条件：shared starting window、已有绘制状态、不可见/覆盖子树都可能改变等待；有启动窗口时观众可能先看见它而非业务主窗口。因此不能推导「没有新主帧一定白屏」或「正确同步一定等业务 UI 完整」。

</details>

**Q4 [边界测试/L4]**：按 Home、点 finish 按钮、根 Launcher Activity 返回和进程崩溃，是否都必须新建一个独立 CLOSE？

<details>
<summary>💡 参考思路</summary>

不是。任务后台化主要改变排序与可见性，不标 finishing；明确 finish 请求关闭当前 AR；根 Launcher 默认返回可后台化，预测返回有专用协议；进程死亡还可保留 AR 供重启。已有收集、不可见变化或无可见 targets 又会改变独立转场是否存在。`Task.moveTaskToBack`、`ActivityRecord.finishIfPossible/handleAppDied` 与 Shell no-op 收尾不能混同。

</details>

**Q5 [关联迁移/L5]**：为什么一个已经存在的 WindowContainer Surface 也能叫 leash？转场 root 和最终 parent 又是什么？

<details>
<summary>💡 参考思路</summary>

leash 先描述动画控制用途，不承诺新建 Layer。`Transition.getLeashSurface` 通常返回已有容器表面，特殊场景可返回包装层；转场 root 用来组织动画层级。finish 时 `getOrigParentSurface` 读取当前 WM 应有的父关系，不一定是收集时 parent。对应 09 的「身份、层级、句柄与用途分离」，而不是把所有 leash 都当临时像素层删除。

</details>

## 思想实验 🧪：B 正在进入时立刻 finish

先不要回答「两个动画同时播放」或「退出一定合并进入」。依次问：

1. 第二次请求时，Core 还在 collecting/started 收集吗？若是，可能加入同一变化集合。
2. 若已经交付，第二场是否进入同一 Shell track 的 ready 队列？
3. 当前 handler 是否真正回了 incoming merge callback？
4. 如果是 Default，只结束旧动画而未消费 incoming，第二场何时独立播放？
5. 最终每个 token 是否被 Core finish，finish/cleanup 是否按各自责任完成？

<details>
<summary>💡 参考思路</summary>

把 Core 合入、Shell 排队、merge 请求、merge 接受和最终 finish 逐一对齐。已接受的 incoming 不另调 startAnimation，而随 active 汇总收尾；未接受的 incoming 留 ready。`DefaultTransitionHandler.mergeAnimation` 原样代码没有调用 incoming finish callback，因此不能把请求日志当成功合并。最终要看 `Transitions.onMerged/onFinish` 与 Core 各 token 的完成记录。

</details>

## 终极问题 🏆

**Q6 [反向论证/L6]**：有人说「Shell finish 就说明应用已经彻底退出，onDestroy 必定完成，最后一帧也已上屏」，如何反驳？

<details>
<summary>💡 参考思路</summary>

先拆“退出”的对象。Shell callback 只交还一场视觉责任；`Transitions.onFinish` 应用归位后才通知 Core。`Transition.finishTransition` 继续做 cleanup、状态提交与停止/销毁安排；`ActivityRecord.destroyed` 属于客户端生命周期回报及记录移除，不是同一个方法。Task 移除与 Recents 策略又独立，同进程其他组件仍可存活，直接进程死亡甚至不保证 onDestroy。最后，事务 apply 和动画 end 都不等于 present fence signal，更不等于 buffer release。只有把这些节点分别拿出证据，才能回答各自的问题。

</details>

# 🗺️ 知识地图

## 一句话总结

> **应用推进内容与生命周期，WMS 描述并同步场景变化，Shell 执行视觉过渡，最后通过独立的归位和清理协议收尾。**

## 核心要点（记住这 3 点就够了）

1. **对象和模式分开**：整体 type、Change.mode、动画 target、Activity token、transition token 与进程状态不是同一套含义。
2. **完成各有时钟**：WM readiness、条件式绘制同步、Core PLAYING、Shell finish、SF present/release 不能互相替代。
3. **控制权成对交接**：收集/修改、交付/播放、归位/cleanup 逐阶段负责；startT、animT、finishT、cleanupT 与 WCT 不混用。

## 延伸学习

- **进程和 Activity 如何启动**：[04 应用启动全流程](04_Android_应用启动全流程.html)。本篇只从启动变化接入转场开始，不重复 fork/attach。
- **Task、resume、焦点与可见性**：[07 WMS Task 管理](07_Android_WMS_Task_管理机制.html)。这些账本状态是转场输入，不等于视觉 finish。
- **内容如何出帧、何时呈现**：[08 RenderThread 一帧](08_RenderThread_一帧渲染.html)。区分 buffer 生产、提交、present 和 release。
- **动画操纵的 Layer 与句柄**：[09 Layer 概念](09_Android_Layer_概念.html)。leash 用途不能代替前端存活/可见性/资源生命周期判断。
- **应用窗口与服务端记录如何对上**：[10 窗口对象映射](10_Android_窗口对象映射_ViewRootImpl_WindowState.html)。用于串起 relayout、finishDrawing 和销毁暂态。
- **并发及合并深入**：[Shell Transition 请求组合与动画合并](../android-shell-transition-merge.html)。本篇仅解释主闭环与 merge 不能冒充完成的边界。
- **实践建议**：抓“启动 B → 等稳定 → finish”和“启动中立即 finish”两组记录，按 transition token 分开 Core 收集/ready、Shell track/handler、应用生命周期与绘制，再观察最终归位和清理；不只截取一条 onResume/onDestroy 日志。

# 源码路径参考

| 主题 | AOSP 相对路径 | 主要定位 |
|---|---|---|
| 应用请求 | `frameworks/base/core/java/android/app/Activity.java`、`frameworks/base/core/java/android/app/ActivityOptions.java`、`frameworks/base/core/java/android/app/ActivityClient.java`、`frameworks/base/core/java/android/app/Instrumentation.java` | startActivity、finish、moveTaskToBack、options 与客户端转发 |
| 客户端状态机 | `frameworks/base/core/java/android/app/ActivityThread.java`、`frameworks/base/core/java/android/app/servertransaction/TransactionExecutor.java` | lifecycle handlers、executeTransactionItems/executeLifecycleItem、Splash 迁移 |
| 应用绘制同步 | `frameworks/base/core/java/android/view/ViewRootImpl.java`、`frameworks/base/core/java/android/view/IWindowSession.aidl`、`frameworks/base/core/java/android/window/SurfaceSyncGroup.java` | createSyncIfNeeded、registerCallbacksForSync、reportDrawFinished、finishDrawing、组汇合 |
| 启动/关闭/后台化 | `frameworks/base/services/core/java/com/android/server/wm/ActivityStarter.java`、`frameworks/base/services/core/java/com/android/server/wm/ActivityClientController.java`、`frameworks/base/services/core/java/com/android/server/wm/ActivityRecord.java`、`frameworks/base/services/core/java/com/android/server/wm/Task.java` | executeRequest、handleStartResult、finishActivity、finishIfPossible、moveTaskToBack |
| 生命周期交接 | `frameworks/base/services/core/java/com/android/server/wm/TaskFragment.java`、`frameworks/base/services/core/java/com/android/server/wm/ActivityTaskSupervisor.java`、`frameworks/base/services/core/java/com/android/server/wm/RootWindowContainer.java`、`frameworks/base/services/core/java/com/android/server/wm/DisplayContent.java` | pause/resume、后继页面、ready 推进、停止/销毁安排 |
| 转场 Core | `frameworks/base/services/core/java/com/android/server/wm/TransitionController.java`、`frameworks/base/services/core/java/com/android/server/wm/Transition.java`、`frameworks/base/services/core/java/com/android/server/wm/WindowOrganizerController.java` | collect/start/ready/targets/info、事务构建与 finish |
| Core 同步成员 | `frameworks/base/services/core/java/com/android/server/wm/BLASTSyncEngine.java`、`frameworks/base/services/core/java/com/android/server/wm/WindowContainer.java`、`frameworks/base/services/core/java/com/android/server/wm/WindowState.java`、`frameworks/base/services/core/java/com/android/server/wm/WindowManagerService.java` | SyncGroup、isSyncFinished、绘制回执接入 |
| 转场 IPC/描述 | `frameworks/base/core/java/android/window/ITransitionPlayer.aidl`、`frameworks/base/core/java/android/window/TransitionInfo.java`、`frameworks/base/core/java/android/window/WindowOrganizer.java` | request/ready、Change、independent、startNewTransition/startTransition/finishTransition |
| Shell 调度与默认动画 | `frameworks/base/libs/WindowManager/Shell/src/com/android/wm/shell/transition/Transitions.java`、`frameworks/base/libs/WindowManager/Shell/src/com/android/wm/shell/transition/DefaultTransitionHandler.java`、`frameworks/base/libs/WindowManager/Shell/src/com/android/wm/shell/transition/DefaultSurfaceAnimator.java`、`frameworks/base/libs/WindowManager/Shell/src/com/android/wm/shell/transition/TransitionAnimationHelper.java` | ready/track/handler、start/end/merge、逐帧变换与动画选择 |
| 远端与统一接入 | `frameworks/base/libs/WindowManager/Shell/src/com/android/wm/shell/transition/RemoteTransitionHandler.java`、`frameworks/base/libs/WindowManager/Shell/src/com/android/wm/shell/ShellTaskOrganizer.java` | remote 播放/回执、统一 Shell Binder 分支 |
| SystemUI 集成 | `frameworks/base/packages/SystemUI/src/com/android/systemui/wmshell/WMShell.java` | WMShell.start 与 Shell 组件交互；不据此推断所有设备固定进程布局 |

## 变更记录

| 日期 | 版本 | 说明 |
|---|---|---|
| 2026-11-13 | v1.0 | 初稿：应用/Core/Shell 三视角启动与 finish 退出，同步与 starting window 边界，type/mode/target、五份事务、视觉完成闭环及 merge 区分 |
