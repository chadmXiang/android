---
title: "04 - Android 应用启动全流程：从 startActivity 到首帧上屏"
date: 2026-11-27
summary: "以冷启动为主线，把进程创建、Activity 新建与复用分开讲清楚：system_server 负责裁决任务和进程，app 进程按 ClientTransaction 依次执行生命周期并注册窗口；首帧画完之后还要经过合成与呈现，才算真正上屏。"
status: 评审中
version: v1.4
author: 我
---

**Transition 系列总入口**：[从应用启动到动画收尾的全链路导航](../android-transition-end-to-end-guide.html)。
本篇负责应用启动阶段：从 startActivity、进程与 Activity 调度，到窗口建立和首帧提交。

::: {.callout .info}
**源码基线**：Android 16。下文文件路径省略 `frameworks/base/` 前缀，按 `类名.方法名` 定位。关键调用链对照 AOSP 源码；图示默认普通应用的新进程、新 Activity、可见启动路径，复用、特性开关和厂商边界在对应段落区分。
:::

# 🧱 第一性原理拆解：应用启动

## 一句话定义

> 「打开一个应用」= 调用方请求 system_server 裁决 Activity 与 Task 的新建/复用，再向可用的 app 进程派发启动、恢复或新 Intent。**只有目标进程尚不可用时才需要创建进程**；普通冷启动经 zygote 派生进程，app 建 Activity 与窗口、提交首帧，最终由合成系统呈现。

## 它解决什么问题？

没有这套体系时的替代做法和代价：

| 替代做法 | 代价 |
|---|---|
| 每个应用自己拉起自己 | 无法统一权限/沙箱/uid 分配，恶意应用可伪装任意组件；前后台调度、任务栈、返回键全都无人记账 |
| 每个新进程从零初始化运行时 | 失去 zygote 已初始化内容的 COW 复用，重复初始化与内存开销增加，实际幅度需测量 |
| 窗口由应用自管 | 任意应用可覆盖/窃取其它应用输入（按键、密码） |
| 生命周期由应用自查 | 进程被杀、配置变化、内存回收时无从通知 |

所以核心矛盾是：**应用在隔离沙箱里，而系统必须对全局有唯一可信的记账**。解法就是「双份世界」：服务端一份镜像（ActivityRecord/WindowState/ProcessRecord），客户端一份实体（Activity/ViewRootImpl/ActivityThread），两边用 Binder token 对上。

## 基本事实（First Principles）

1. **应用进程有独立地址空间和运行时**：同一应用的多个普通进程通常共享 uid；跨进程可以用 Binder、Socket、共享内存等，但不能直接共享一个 Java Activity/View 对象。
2. **system_server 统一裁决 Activity、任务与窗口**：ATMS、AMS、WMS 同住一个进程，它们的内部协作通常是本地接口调用而非跨进程 Binder；像素合成则不由它们独占管理。
3. **zygote 是进程模板机**：预载选定的类与资源，fork 后通过写时复制（COW）复用内存；仍有专门化、类加载与应用初始化成本，并非预载全部类或零成本启动。
4. **Binder token 可作跨进程身份**：两侧持有可对应的 Binder 引用，服务端再按 token、调用 uid 和窗口类型等规则验证；token 本身并非绕过权限的通行证。
5. **View 树与可呈现内容分离**：View 树在 app 地址空间，Surface 是生产绘制内容的接口，buffer 和 SurfaceControl 事务送往合成系统，输入则通过 InputChannel 等通道回到 app。

## 从零重建

如果你是设计者，从这 5 个事实倒推：

1. 应用在沙箱里 → 它**不能自己决定**「我要在前台吗」→ 前台/任务/窗口的裁决必须放系统进程 → 有了 system_server 的 ATMS/WMS。
2. 裁决需要账本 → 先有 Activity/Task 的服务端决策，再派活；进程不存在时建 ProcessRecord，app 后续登记窗口时才建 WindowState。**这三种记录不是同时创建**，复用路径也不一定创建新实体。
3. 派活给沙箱进程要走 Binder → 进程 attach 时交出 `IApplicationThread`（system_server→app 的传令通道）；只有 pid、还没有该端点时，进程仍不能接收普通生命周期事务。
4. 新进程从哪来？冷加载太贵 → 预热模板进程，fork 走 COW → 有了 zygote；启动协议采用 UNIX socket，避免在多线程 system_server 中做未经专门处理的 fork。
5. UI 在 app 进程、合成在 SurfaceFlinger → ViewRootImpl 组织绘制与 BLASTBufferQueue，WindowState/WindowStateAnimator 管理服务端窗口和 layer，两边用 `IWindowSession`/`IWindow` 对讲。

# 🎓 费曼讲解：应用启动

## 生活类比

> 把整台车机想成一栋**写字楼**：
> - **system_server 是物业总台**：你（Launcher）想见某家公司（目标应用），必须去总台登记。
> - **总台的两本账**：ATMS 记「哪家公司该在几楼哪个房间办公」（Task/ActivityRecord），AMS 记「这家公司员工办了工卡没有」（ProcessRecord）。
> - **zygote 是复印机**：总台不会从零招人，而是用一份**预先印好表格的模板**复印一个新员工——复印模板（fork + COW）省去部分重新排版（重复初始化），但新员工仍要完成自己的注册和业务准备。
> - **token 是工牌**：总台发一张工牌（`ActivityRecord.token`），新员工拿着工牌去前台登记窗口（`ViewRootImpl` 把 decor 交给 WMS），前台核对工牌真伪——**工牌本体在总台手里，员工只拿复印件（Binder 代理）**。
> - **装修队（RenderThread）**：员工在自己房间里装修，成品是一张张照片（buffer），塞进传菜口（BLASTBufferQueue）送到楼下的**展示厅（SurfaceFlinger）**统一贴上大屏。

::: {.callout .warn}
**类比局限**：写字楼里「装修完才展示」，但 Android 是**先挂空画框再往里填内容**（启动窗口/快照在前、首帧在后）；且总台账本（ActivityRecord）不只在启动时写，onPause、旋转、返回键全程都在改这本账。
:::

## 通俗解释

按时间顺序口语化走一遍：

1. **你点图标**。Launcher 调 `startActivity`，一个 Binder 包飞进 system_server。
2. **总台定归属**。ATMS 经 PackageManager 解析 Intent，在 `ActivityStarter.executeRequest` 构造本次启动请求的 ActivityRecord，再裁决复用已有 Activity/Task 还是把新记录挂入容器树。**这时目标进程可能已有，也可能尚未创建**；复用实例时不必新建客户端 Activity。
3. **查员工名册**。`startSpecificActivity` 发现这个包名下没有活进程——冷启动。ATMS 把「去 AMS 启动进程」这件事**发到另一个线程的 handler 上**（`startProcessAsync`），避免拿着 ATMS 的锁去等 AMS。
4. **复印新员工**。AMS 的 ProcessList 先 `new ProcessRecord`（进程的账，含 `WindowProcessController` 给 WMS 侧互查），再通过本地 socket 请求 zygote fork。zygote 回一个 pid，AMS 把 `mPidsSelfLocked` 记上，同时**挂一个 10 秒闹钟**（进程启动超时）。
5. **新员工报到**。fork 出来的进程入口是写死的 `android.app.ActivityThread`，`main()` 里 `Looper.prepareMainLooper()` 之后立刻 Binder 回 system_server：`attachApplication(mAppThread)`。总台对一下 pid 和 startSeq，撤掉启动闹钟，改挂 15 秒「bindApplication」闹钟，然后把 Application 的创建原料（apk 信息、providers 列表）发给它。
6. **派活**。默认等待 `finishAttachApplication` 的路径，经 `ActivityTaskManagerInternal.attachApplication`、`RootWindowContainer.attachApplication` 找出等待该进程的可启动记录，调用 `realStartActivityLocked`：把「新建 Activity + 目标生命周期」打包成 ClientTransaction。**新 Activity 的 launch 事务（包括暖启动）要求立即派发**，不是只有冷启动才立即发送；已有实例恢复则通常不带 LaunchActivityItem。
7. **新进程按剧本演戏**。事务进入主线程 Handler，`TransactionExecutor` 依 item 顺序执行，并按该 token 的当前状态补齐生命周期。新实例经 `Instrumentation.newActivity`/AppComponentFactory 创建，`attach` 建 PhoneWindow，随后通常 onCreate → onStart → onResume；恢复状态回调只在相应 saved state/事务标志存在时发生。
8. **登记普通 Activity 主窗口**。新实例可见且未 finish 等条件满足时，`handleResumeActivity` 在 onResume 后 `wm.addView(decor)`，ViewRootImpl 经 `IWindowSession.addToDisplayAsUser` 进入 WMS。传入的是 **ActivityRecord.token 这个 Binder**，WMS 用它找到 ActivityRecord（WindowToken 子类）并新建 WindowState；不是把 ActivityRecord 对象传给 app。PhoneWindow 已在 attach 时创建，复用/保留窗口不必再次 addView。
9. **画首帧并等待呈现**。traversal 经 relayout 取得 SurfaceControl 句柄，measure/layout/draw 后由 RenderThread 生产 buffer。同步绘制时 `reportDrawFinished` 把 post-draw transaction 随 `finishDrawing` 交给 WMS 合并；WMS 推进绘制/sync 状态和启动窗收尾，之后事务还要提交、buffer latch、合成和显示。**finishDrawing、allDrawn 和启动窗移除都不等于像素已上屏**，不能把它们硬排成相隔一次 vsync 的固定顺序。

## 🔴 难点标记

1. **「账本先行」有分阶段边界**：新进程的 ProcessRecord 在进程派生之前就已建立，新 Activity 的服务端记录（ActivityRecord）也先于客户端对象出现；但 WindowState 要等 app 跑完 onCreate/onResume 之类代码、登记了窗口之后才出现。所以不能把这三个对象概括成「全部先于应用代码」。
2. **token 双重身份**：同一个 token 既是 ATMS 账本里 Activity 的 key（`ActivityRecord.Token`），又是 WMS 侧窗口合法性的凭证（`WindowToken`）——因为 ActivityRecord **就是** WindowToken 的子类，两个体系用继承焊在了一起。
3. **异步汇合点**：冷启动是两条异步线（fork 线、ATMS 事务线）在 `attachApplicationLocked` 处汇合，理解 `startProcessAsync` 为什么要换线程/换锁是理解死锁预防的关键。

# 🏗️ 架构设计：应用启动

## 组成与职责

**system_server 侧（记账方）**：

| 组件 | 职责 | 关键字段/方法 |
|---|---|---|
| `ActivityTaskManagerService` | activity/task 总入口 | `startActivity`、`startProcessAsync`、`getLifecycleManager()` |
| `ActivityStarter` / `ActivityStartController` | 解析 intent、建 ActivityRecord、定 Task | `ActivityStartController.obtainStarter`、`ActivityStarter.execute`、`executeRequest`、`startActivityInner` |
| `ActivityTaskSupervisor` | 真正派活（activity 的 launch/resume 调度中枢） | `realStartActivityLocked`、`startSpecificActivity`、`resolveActivity` |
| `ActivityRecord` | 服务端 activity 账（**extends WindowToken**） | `token`、`intent`、`info`、`app`、`setProcess`、`completeResumeLocked` |
| `Task` / `TaskFragment` | 任务容器（WindowState 家族的兄弟节点） | `mTaskId`、`getResumedActivity`、`reuseOrCreateTask`、`addChild` |
| `RootWindowContainer` → `DisplayContent` → `TaskDisplayArea` | 窗口/任务的层级根 | `resumeFocusedTasksTopActivities` |
| `ActivityManagerService` | 进程/服务/广播总管 | `attachApplicationLocked`、`finishAttachApplicationInner`、`handleProcessStartOrKillTimeoutLocked`（进程创建本身在 ProcessList） |
| `ProcessList` / `ProcessRecord` | 进程创建与进程账 | `startProcessLocked`、`handleProcessStartedLocked`；`ProcessRecord.mPid`、`mThread`、`mStartSeq` |
| `WindowProcessController` | ATMS/WMS 侧的进程代理（ProcessRecord 的镜像） | `setThread`、`mWindowSession` |
| `ClientLifecycleManager` | 组装并派发 ClientTransaction | `scheduleTransactionItems` |
| `WindowManagerService` / `Session` | 窗口记账与会话 | `addWindow`、`openSession`、`relayoutWindow`、`createSurfaceControl` |
| `WindowState` / `WindowStateAnimator` | 服务端窗口账 + surface | `mClient`、`mToken`、`mActivityRecord`、`mSession`、`mWinAnimator` |

**zygote 侧**：

| 组件 | 职责 |
|---|---|
| `ZygoteServer.runSelectLoop` | 监听 socket，收 fork 请求 |
| `ZygoteConnection.processCommand` | 选择 fork 路径（native 快路径 `forkSimpleApps` / `forkAndSpecialize`） |
| `ZygoteInit.zygoteInit` | 子进程初始化：`commonInit` + `nativeZygoteInit`（起 binder 线程池）→ 跳 `ActivityThread.main` |

**app 进程侧（干活方）**：

| 组件 | 职责 |
|---|---|
| `ActivityThread` | 进程主入口、主线程 Handler `H`、 Binder 端点 `ApplicationThread` |
| `ApplicationThread`（`IApplicationThread.Stub`） | 收 system_server 派发的事务 |
| `TransactionExecutor` | 按生命周期状态机执行 ClientTransaction |
| `ActivityClientRecord` | app 侧 activity 镜像（token、state、activity） |
| `Instrumentation` | 创建 Activity 对象、包生命周期回调 |
| `Activity` / `PhoneWindow` | 业务实体 + 窗口容器（`mAppToken`） |
| `WindowManagerGlobal` / `WindowManagerImpl` | 每进程的 ViewRootImpl 注册表 |
| `ViewRootImpl` | 视图树管家：`W`（IWindow）、`mWindowSession`、`mChoreographer`、traversal |
| `ActivityClient` / `IActivityClientController` | app→server 的状态回告门面；`ActivityClientController` 是 ATMS 全局唯一实例（进程首次启动 activity 时随 `LaunchActivityItem` 下发缓存），每次调用以 token 定位 |

## 进程与对象的对应关系

::: {.diagram caption="三个进程各自的对象与 Binder 对讲通道"}
```mermaid
flowchart TB
    subgraph SS["system_server（记账方，唯一真相）"]
        ATMS["ActivityTaskManagerService"]
        AR["ActivityRecord<br/>= WindowToken"]
        TASK["Task → TaskDisplayArea<br/>→ DisplayContent"]
        PR["ProcessRecord"]
        WPC["WindowProcessController"]
        AMS["ActivityManagerService"]
        WMS["WindowManagerService"]
        WS["WindowState"]
        SESSION["Session"]
        AR --- TASK
        PR --- WPC
        WMS --- SESSION --- WS
        WS ---|"mToken"| AR
        WS ---|"mActivityRecord"| AR
        SESSION ---|"mProcess"| WPC
    end
    subgraph ZG["zygote（模板进程）"]
        ZS["ZygoteServer.runSelectLoop"]
    end
    subgraph APP["新 app 进程（干活方）"]
        AT["ActivityThread + H"]
        ATR["ActivityClientRecord"]
        ACT["Activity + PhoneWindow"]
        VRI["ViewRootImpl<br/>W + mWindowSession<br/>mChoreographer"]
        BBQ["BlastBufferQueue<br/>+ RenderThread"]
        AT --- ATR --- ACT --- VRI --- BBQ
    end
    SF["SurfaceFlinger"]
    CALLER["调用方（Launcher）"]
    CALLER -->|"IActivityTaskManager.startActivity"| ATMS
    AMS <-->|"LocalSocket fork（非 Binder）"| ZS
    ZG ==>|"fork + COW"| APP
    AMS -->|"IApplicationThread.bindApplication<br/>scheduleTransaction"| AT
    AT -->|"IActivityManager.attachApplication"| AMS
    VRI -->|"IWindowSession.addToDisplayAsUser<br/>relayout / finishDrawing"| WMS
    WMS -->|"IWindow: resized 等回调"| VRI
    BBQ -->|"buffer + transaction"| SF
```
:::

## 关键设计决策

| 决策 | 备选方案 | 为什么这样选 | 代价 |
|---|---|---|---|
| ATMS 与 AMS 同住 system_server 但用内部 handler 中转（`startProcessAsync`） | ATMS 直接同步调 AMS | 持 ATMS 锁走 Binder/等 fork 会长时间占全局锁，易死锁 | 启动变成异步两段式，需要 pending launch 名单汇合，链路更绕 |
| 进程由 zygote 派生 | system_server 自己 fork / exec | 复用选定预载内容与 COW；zygote 有专门的 fork 前后运行时处理，避免直接复制 system_server 多线程锁状态 | socket 协议与普通 fork/USAP 等分支增加排查成本 |
| `ActivityRecord extends WindowToken` | 各持 token 互相引用 | activity 与其窗口身份本就一一对应，继承后 WMS 查 token 零跳转 | WMS 家族和 ATM 家族类型耦合（车机 ROM 的厂商层级定制同样挂在这棵树上扩展） |
| 生命周期用 ClientTransaction item 列表与状态机（`cycleToPath`） | 每个回调一个 Binder 调用 | 按 item 顺序执行，为各 Activity token 补齐合法中间态；同进程多个 Activity 的 item 可合入一包 | 不是跨 Binder/跨进程的全局排序器，也不自动恢复丢失事务；须同时看列表顺序与各 token 当前状态 |
| 窗口注册双向各持一半（app 持 ViewRootImpl/W，server 持 WindowState） | 由一方全权管理 | UI 不可跨进程，只能各管一半、Binder 对讲 | 输入事件、尺寸变化都要跨进程往返 |

# ⚙️ 实现流程：应用启动

三条主流程覆盖「进程怎么来（写入）」「生命周期怎么走（生效）」「窗口怎么连（读取方向：输入/上屏）」。先看总时序：

## 流程总览：冷启动全时序

**先分清复用的层级**——冷启动/暖启动/热启动这些名称只是观测口径，代码里真正判断的是对象和线程端点是否可用：

| 场景 | 进程 / Activity 状态 | 实际分支 |
|---|---|---|
| 冷启动 | 目标进程不可用 | 创建/等待进程 → attach/bind → `LaunchActivityItem`；已保留的 ActivityRecord 也可用于重建 |
| 暖启动新实例 | 已绑定、完成应用初始化的活进程有 `IApplicationThread`，目标客户端实例不存在 | 不 fork、不再 bind Application；直接 `realStartActivityLocked` 发 Launch + 终态 item |
| 热恢复 | 客户端 Activity/窗口仍存在 | 走 restart/start/resume 等所需路径；不必 Launch、addView 或产生一份新窗口 |
| launchMode/flag 复用实例 | top / 已有实例满足复用条件 | `ActivityStarter.deliverToCurrentTopIfNeeded` / `complyActivityFlags` → `ActivityRecord.deliverNewIntentLocked` → `NewIntentItem` 或暂存 Intent；`CLEAR_TOP + standard` 可能结束旧实例再新建 |
| 有 pid 但未 attach | 进程正在启动、还没有可用线程端点 | `startProcessAsync`/AMS 检查已有 pending start，等待 attach，不等于重复 fork |

::: {.diagram caption="一次冷启动的跨进程时序（★类细节见后续三节）"}
```mermaid
sequenceDiagram
    participant LA as Launcher（调用方进程）
    participant SS as system_server（ATM+AM+WMS）
    participant ZG as zygote
    participant NP as 新 app 进程
    participant SF as SurfaceFlinger
    LA->>SS: IActivityTaskManager.startActivity
    SS->>SS: ActivityStarter.execute<br/>new ActivityRecord(token)<br/>Task.addChild
    SS->>SS: resumeFocusedTasksTopActivities<br/>startSpecificActivity：进程未活
    SS->>SS: startProcessAsync（post 到 android.display 线程 mH）<br/>new ProcessRecord（fork 前）
    SS->>ZG: LocalSocket fork 请求（非 Binder）
    ZG->>ZG: forkSimpleApps / forkAndSpecialize
    ZG->>NP: 子进程 ZygoteInit.zygoteInit<br/>RuntimeInit.findStaticMain<br/>→ ActivityThread.main
    NP->>SS: IActivityManager<br/>attachApplication(mAppThread)
    SS-->>NP: 校验 pid + startSeq<br/>挂 BIND_APPLICATION_TIMEOUT
    SS->>NP: IApplicationThread<br/>bindApplication（Application+providers）
    SS->>SS: finishAttachApplicationInner<br/>（app 回告后）接回 pending launch
    SS->>NP: IApplicationThread.scheduleTransaction<br/>LaunchActivityItem + ResumeActivityItem
    NP->>NP: 主线程 H → TransactionExecutor<br/>onCreate → onStart → onResume
    NP->>SS: IWindowSession<br/>addToDisplayAsUser(IWindow, attrs.token 等参数)
    SS->>SS: new WindowState<br/>mToken = ActivityRecord 本身
    NP->>SS: IWindowSession.relayout（首次 traversal）
    SS-->>NP: SurfaceControl handle 回传
    NP->>NP: measure / layout / draw<br/>RenderThread 渲染
    NP->>SS: 同步绘制：finishDrawing<br/>携 post-draw transaction + seqId
    SS->>SS: WindowState 推进 draw / sync 状态<br/>启动窗口收尾按相应条件处理
    SS->>SF: 合并后的 SurfaceControl transaction 提交
    SF->>SF: buffer latch / 合成 / 显示呈现
    Note over NP,SF: 普通非同步帧可由 app 直接提交<br/>finishDrawing 与呈现不是同一事件
```
:::

## 流程 1：新进程怎么来（ATMS → AMS → zygote → attach）

**system_server 侧（ATMS 发现进程未活，转交 AMS）**：

| 步骤 | 方法 / 调用点 | 做了什么、为什么 |
|---|---|---|
| 1 | `ActivityTaskSupervisor.startSpecificActivity` | 找到 `WindowProcessController` 且 `hasThread()` 才调用 `realStartActivityLocked`；不存在/无线程走 `startProcessAsync`，由 AMS 区分创建与等待已有启动；Binder 失败则按已知死亡处理 |
| 2 | `ActivityTaskManagerService.startProcessAsync` | 用 PooledLambda 把 `ActivityManagerInternal::startProcess` post 到 ATMS 的 `mH` 上执行（这个 `mH` 初始化时由 AMS 传入，用的是 DisplayThread「android.display」的 looper）。目的：**不持 ATMS 全局锁去调 AMS**，防死锁（源码注释原话「avoid possible deadlock of calling into AMS with the ATMS lock held」） |
| 3 | `ActivityManagerService$LocalService.startProcess` → `startProcessLocked` | 同进程内部调用（非 Binder） |
| 4 | `ProcessList.startProcessLocked(processName, info, …)` | **`new ProcessRecord`**（fork 之前！构造器里同时 `new WindowProcessController` 给 WMS 侧用）→ `addProcessNameLocked` 入名册 |
| 5 | `ProcessList.startProcessLocked(app, hostingRecord, …)` | 定 entryPoint = `"android.app.ActivityThread"`；`startSeq = ++mProcStartSeqCounter` 存入 `mPendingStarts`，这是后续防「陈旧启动」的号令 |
| 6 | `ProcessList.handleProcessStart` → `startProcess` → `Process.start` | 异步路径；WebView/应用 zygote 有专门分支 |
| 7 | `Process.start` → `ZygoteProcess.start` → `startViaZygote` | 组装 uid、niceName、entryPoint、startSeq 等参数，`zygoteSendArgsAndGetResult` 按条件发普通 zygote 或 USAP socket；`ZYGOTE_PROCESS` 是 Process 侧持有的实例 |

**zygote 侧（fork）**：

| 步骤 | 方法 / 调用点 | 做了什么、为什么 |
|---|---|---|
| 8 | `ZygoteServer.runSelectLoop` | poll zygote/session/USAP 三类 FD；收到命令 → `ZygoteConnection.processCommand` |
| 9 | `ZygoteConnection.processCommand` | 仅在 USAP 未启用、线程挂起安全、调用者 uid 为 SYSTEM、无 invokeWith 且非 child zygote 等条件满足时走 `forkSimpleApps`，否则走 `forkAndSpecialize`；USAP 则向预先 fork 的进程发专门化请求 |
| 10 | `ZygoteConnection.handleChildProc` → `ZygoteInit.zygoteInit` | `commonInit` + `nativeZygoteInit`（**native 层起 binder 线程池**——fork 出的进程从此具备 Binder 能力）→ `RuntimeInit.applicationInit` → `findStaticMain("android.app.ActivityThread")` |

**新进程回 Binder + system_server 收尾**：

| 步骤 | 方法 / 调用点 | 做了什么、为什么 |
|---|---|---|
| 11 | `ActivityThread.main` | `Looper.prepareMainLooper()`，从 argv 解析 `seq=NN`，`thread.attach(false, startSeq)` |
| 12 | `ActivityThread.attach` | 取 `ActivityManager.getService()`，**`mgr.attachApplication(mAppThread, startSeq)`** —— 把进程的传令 Binder 端点交给系统 |
| 13 | `ActivityManagerService.attachApplication` → `attachApplicationLocked` | 用 pid 查 `mPidsSelfLocked` 拿到 ProcessRecord，校验 startSeq；然后撤掉 `PROC_START_TIMEOUT`，改挂 `BIND_APPLICATION_TIMEOUT`（15s，soft/hard 两段）；接着 `thread.bindApplication(...)` 把 Application 的创建原料发过去，`app.makeActive(...)` 把 `IApplicationThread` 存进 `ProcessRecord.mThread`。pending 的服务/广播/本次 activity，最后都在 `finishAttachApplicationInner` 收口（见流程 4 步骤 9） |
| 14 | `ProcessList.handleProcessStartedLocked` | **时序注意**：`Process.start` 一拿到 pid 它就会被调（同步路径直接调；开了 `FLAG_PROCESS_START_ASYNC` 时，经 `mProcStartHandler`「ActivityManager:procStart」线程异步调），通常早于 app attach。它做的事依次是：撤 `mPendingStarts`、打 EventLog `AM_PROC_START`、`app.setPid(pid)`、把记录入 `mPidsSelfLocked`、挂 `PROC_START_TIMEOUT`（10s，wrapper 场景 1200s） |

`ActivityThread.main`（core/java/android/app/ActivityThread.java，删节示意；省略参数解析和入口初始化）：

```java
Looper.prepareMainLooper();
// ... 从参数解析 startSeq ...
ActivityThread thread = new ActivityThread();
thread.attach(false, startSeq);
// ...
Looper.loop();
```

`ActivityThread.attach`（同文件，节选）：

```java
RuntimeInit.setApplicationObject(mAppThread.asBinder());
final IActivityManager mgr = ActivityManager.getService();
try {
    mgr.attachApplication(mAppThread, startSeq);
} catch (RemoteException ex) {
    throw ex.rethrowFromSystemServer();
}
```

::: {.callout .ok}
关键结论：**新进程的 ProcessRecord 在请求派生进程之前就已建立**；`IApplicationThread` 要等进程 attach 之后才可用，而 Application 初始化完成又是更晚的一个事件。两个超时各管一段：`PROC_START_TIMEOUT` 通常 10s（wrapper 场景 1200s），管的是拿到 pid 后迟迟不 attach，超时按初始化失败杀进程；`BIND_APPLICATION_TIMEOUT` 通常 15s，管的是绑定/完成 attach，soft/hard 两条路径最终都可报 ANR。注意数值还受硬件超时倍率影响，而且这两个超时不能统称「超时即 ANR」。
:::

## 流程 2：Activity 调度与生命周期（ClientTransaction 状态机）

| 步骤 | 方法 / 调用点 | 做了什么、为什么 |
|---|---|---|
| 1 | `Instrumentation.execStartActivity` → `ActivityTaskManager.getService().startActivity(...)` | **第一处 Binder**：出 app 进程进 system_server |
| 2 | `ActivityTaskManagerService.startActivity` → `ActivityStartController.obtainStarter` | `ActivityStarter` 从工厂池里取（复用对象） |
| 3 | `ActivityStarter.execute` → `Request.resolveActivity` / `ActivityTaskSupervisor.resolveActivity` | **PackageManager 的角色**：`resolveIntent` 出 `ResolveInfo`，取 `activityInfo` 补 manifest 信息（主题、launchMode、process 名等） |
| 4 | `ActivityStarter.executeRequest` | `new ActivityRecord.Builder(mService)...build()`：私有构造里 `super(wm, new Token(), TYPE_APPLICATION, …)`，并把 `Token.mActivityRef = new WeakReference<>(this)` —— **token 与 ActivityRecord 双向绑定** |
| 5 | `ActivityStarter.startActivityUnchecked` → `startActivityInner` | 定位/新建目标 Task（`Task.reuseOrCreateTask` / `Task.Builder`），`newParent.addChild(mStartActivity, POSITION_TOP)`：**ActivityRecord 作为 TaskFragment 直接子节点挂进树** |
| 6 | `RootWindowContainer.resumeFocusedTasksTopActivities` → `Task.resumeTopActivityUncheckedLocked` → `TaskFragment.resumeTopActivity` → `ActivityTaskSupervisor.startSpecificActivity` | 普通前台启动链；客户端实例/线程已就绪时可直接恢复，无实例才 Launch；等待进程的记录随后由 `RootWindowContainer.attachApplication` 调度 |
| 7 | `ActivityTaskSupervisor.realStartActivityLocked` → `tryRealStartActivityInner` | `r.setProcess(proc)` 把账挂到 `WindowProcessController`；组装 `LaunchActivityItem` + 终态 item（Resume/Pause/Stop） |
| 8 | `ClientLifecycleManager.scheduleTransactionItems` → `ClientTransaction.schedule` → `IApplicationThread.scheduleTransaction` | **第二处 Binder**。pending 事务按 `client.asBinder()`（也就是按进程）合并，**不是按 display 或 Activity token 合并**。Launch item 固定请求立即派发；普通 item 遇到布局延迟/待 traversal/布局中可以先暂存，由 `RootWindowContainer.performSurfacePlacement` 等入口 flush，没有待布局时也可以立即发出 |
| 9 | `ApplicationThread.scheduleTransaction` → `ClientTransactionHandler.scheduleTransaction` → `sendMessage(H.EXECUTE_TRANSACTION)` | 进程内切到**主线程 Handler**，保证生命周期全部在主线程执行 |
| 10 | `TransactionExecutor.execute` → `executeTransactionItems` | 按 `getTransactionItems()` 的顺序，交错处理普通 item 和 lifecycle item；每个 item 取自己的 token，按该 token 的当前状态补齐前置/后置状态。lifecycle item 先用 `cycleToPath` 走到终态的前一跳，最后一跳由该 item 自己执行；一包事务里可以装多个 Activity 的 item |
| 11 | `LaunchActivityItem.execute` → `handleLaunchActivity` → `performLaunchActivity` | `mInstrumentation.newActivity`（反射建 Activity 对象）→ `activity.attach(...)`（绑 token、建 PhoneWindow）→ `callActivityOnCreate(activity, r.state)` → `r.setState(ON_CREATE)` |
| 12 | `TransactionExecutor.executeLifecycleItem`（`cycleToPath` ON_CREATE→ON_RESUME） | ON_START 分支 → `handleStartActivity`：`activity.performStart` + `onRestoreInstanceState` + `onPostCreate`（由 `PendingTransactionActions` 标志触发，不需要独立 item） |
| 13 | `ResumeActivityItem.execute` → `ActivityThread.handleResumeActivity` | `performResumeActivity`（onResume）后，按可见/未结束/未添加条件 `wm.addView(decor, l)`；已有窗口、preserveWindow 或不应显示时不会重复添加（见流程 3） |
| 14 | （回程，与 app 并发）`r.setState(RESUMED, "realStartActivityLocked")` + `r.completeResumeLocked()` | 服务端不等 app 回包就置位：`andResume && readyToResume()` 时在 launch 事务里内联 resume（源码注释明确说明：状态要与内联 resume 同步更新） |

`tryRealStartActivityInner`（services/core/java/com/android/server/wm/ActivityTaskSupervisor.java，节选）：

```java
// Create activity launch transaction.
final LaunchActivityItem launchActivityItem = new LaunchActivityItem(r.token,
        r.intent, System.identityHashCode(r), r.info,
        procConfig, overrideConfig, deviceId,
        r.getFilteredReferrer(r.launchedFromPackage), task.voiceInteractor,
        proc.getReportedProcState(), r.getSavedState(), r.getPersistentSavedState(),
        results, newIntents, r.takeSceneTransitionInfo(), isTransitionForward,
        proc.createProfilerInfoIfNeeded(), r.assistToken, activityClientController,
        r.shareableActivityToken, r.getLaunchedFromBubble(), fragmentToken,
        r.initialCallerInfoAccessToken, activityWindowInfo, r.getDisplayId());
```

终态 item 三选一（andResume→Resume、启动后仍可见→Pause、不可见→Stop）：

```java
// Set desired final state.
final ActivityLifecycleItem lifecycleItem;
if (andResume) {
    lifecycleItem = new ResumeActivityItem(r.token, isTransitionForward,
            r.shouldSendCompatFakeFocus());
} else if (r.isVisibleRequested()) {
    lifecycleItem = new PauseActivityItem(r.token);
} else {
    lifecycleItem = new StopActivityItem(r.token);
}
```

最后一步是立即派发。注意这只是 Binder 发送，并不等于同步等客户端把生命周期跑完；按兼容配置，这包事务可能与该进程先前 pending 的 item 合并，也可能先把旧包 flush 再发 Launch。源码注释写明了立即发送的理由——失败时服务端可以马上重启进程重试：

```java
final boolean isSuccessful = mService.getLifecycleManager().scheduleTransactionItems(
        proc.getThread(),
        // Immediately dispatch the transaction, so that if it fails, the server can
        // restart the process and retry now.
        true /* shouldDispatchImmediately */,
        launchActivityItem, lifecycleItem);
```

`ActivityThread.performLaunchActivity`（core/java/android/app/ActivityThread.java，原样摘录；创建后还会 attach 并调用 onCreate）：

```java
activity = mInstrumentation.newActivity(
        cl, component.getClassName(), r.intent);
```

`ActivityThread.handleResumeActivity`（同文件，原样摘录；外层还检查窗口不存在、未 finish、应可见，并处理 preserveWindow）：

```java
if (a.mVisibleFromClient) {
    if (!a.mWindowAdded) {
        a.mWindowAdded = true;
        wm.addView(decor, l);
    } else {
        // The activity will get a callback for this {@link LayoutParams} change
        // earlier. However, at that time the decor will not be set (this is set
        // in this method), so no action will be taken. This call ensures the
        // callback occurs with the decor set.
        a.onWindowAttributesChanged(l);
    }
}
```

### system_server 侧的对象树（Task 如何容纳 ActivityRecord）

::: {.diagram caption="窗口/任务层级树与 token 绑定"}
```mermaid
flowchart TD
    RWC["RootWindowContainer"] --> DC["DisplayContent<br/>(一块屏)"]
    DC --> TDA["TaskDisplayArea"]
    TDA --> TASK["root Task（可同时是 leaf Task）"]
    TASK -->|"可选：子 Task / 嵌入容器"| TF["Task / TaskFragment"]
    TASK -->|"可直接挂载"| AR["ActivityRecord<br/>extends WindowToken<br/>token = Token extends Binder"]
    TF --> AR
    AR --> WS1["WindowState<br/>(app 主窗口 / Activity Dialog)"]
    WS1 --> WS2["WindowState<br/>(子窗口)"]
    AR -->|"token 校验依据"| WMS["WindowManagerService.addWindow<br/>displayContent.getWindowToken(attrs.token)"]
    WMAP["mWindowMap<br/>key = mClient.asBinder()"] --- WS1
    TASKTAG["Task.mTaskId（int）<br/>TaskFragment.mFragmentToken（嵌入场景）"] -.-> TASK
    CLS["class 继承：Task extends TaskFragment<br/>TaskFragment extends WindowContainer"] -.-> TASK
```
:::

`ActivityRecord` / `Task` 的关键字段与身份关系：

| 类 | 字段/方法 | 说明 |
|---|---|---|
| `ActivityRecord` | `token`（继承自 WindowToken 侧） | `ActivityRecord.Token extends Binder`，`mActivityRef` 弱引用回指——**它就是跨进程身份证** |
| `ActivityRecord` | `mActivityComponent` | 别名（activity-alias）场景 = `new ComponentName(info.packageName, info.targetActivity)` |
| `ActivityRecord` | `intent` / `info` / `packageName` / `mUserId` | 构造时由 Builder 传入 |
| `ActivityRecord` | `app`（`WindowProcessController`）+ `setProcess` | 与宿主进程的关联 |
| `Task` | `mTaskId` | 任务唯一 id |
| `TaskFragment` | `mResumedActivity` / `getResumedActivity()` | 恢复态 activity 记在 TaskFragment 层 |
| `TaskFragment` | `mFragmentToken` | 嵌入（TaskFragmentOrganizer）场景的身份 token |
| `TaskFragment` | `getActivityType()` | STANDARD / HOME / RECENTS / ASSISTANT |
| 容器层级 / 类继承 | 容器：`RootWindowContainer` → `DisplayContent` → DisplayArea 层级 → `TaskDisplayArea` → root Task → 可选子 Task/嵌入 TaskFragment → ActivityRecord；继承：**`Task extends TaskFragment extends WindowContainer`** | 父子关系不是 Java 继承链；ActivityRecord 可直接挂 Task（也是 TaskFragment）或嵌入 TaskFragment，root Task 与 leaf Task 不一定是两层 |

## 流程 3：窗口建立与首帧（ViewRootImpl ↔ WindowState ↔ SurfaceFlinger）

| 步 | app 进程 | system_server 进程 |
|---|---|---|
| 1 | `handleResumeActivity` → `wm.addView(decor, l)`（type=TYPE_BASE_APPLICATION） | |
| 2 | `WindowManagerImpl.addView` → `WindowManagerGlobal.addView`：`new ViewRootImpl(ctx, display)` → `root.setView` | |
| 3 | `ViewRootImpl` 构造：`mWindowSession`（★`IWindowManager.openSession` Binder 取得）、`mWindow = new W(this)`、`mChoreographer` | `WindowManagerService.openSession` → `new Session(...)`，绑 `WindowProcessController`（`mProcessMap.getProcess(mPid)`） |
| 4 | `ViewRootImpl.setView` → ★`mWindowSession.addToDisplayAsUser(mWindow, …, inputChannel, addResult)` | `Session.addToDisplayAsUser` → **`WindowManagerService.addWindow`** |
| 5 | | `addWindow`：`displayContent.getWindowToken(attrs.token)`——app 窗口命中 **ActivityRecord（=WindowToken）**；→ `new WindowState(...)` → `win.openInputChannel`（**输入通道在此建立**）→ `win.mSession.onWindowAdded(win)` → `mWindowMap.put(client.asBinder(), win)` → `win.mToken.addWindow(win)`（→ `WindowToken.addChild`） |
| 6 | `performTraversals` → `relayoutWindow` → ★`mWindowSession.relayout(...)` | `Session.relayout` → `WindowManagerService.relayoutWindow` → `createSurfaceControl` → `WindowStateAnimator.createSurfaceLocked`（BLAST layer）→ surface handle 拷回 app |
| 7 | `updateBlastSurfaceIfNeeded()` → `mBlastBufferQueue`；`ThreadedRenderer.setSurfaceControl(...)` | |
| 8 | `ViewRootImpl.performTraversals` → `performMeasure` / `performLayout` / `performDraw` → `ThreadedRenderer.draw`；报告绘制时 `createSyncIfNeeded` → `reportDrawFinished` → ★`finishDrawing` | `WindowManagerService.finishDrawingWindow` → `WindowState.finishDrawing` 推进 sync/draw 状态并合并事务；placement 才继续更新 allDrawn/show。启动窗经 `ActivityRecord.onFirstWindowDrawn` 等条件收尾，Shell transition readiness 看 sync；这些都不是呈现回执 |

`ViewRootImpl.setView`（core/java/android/view/ViewRootImpl.java，节选）：

```java
res = mWindowSession.addToDisplayAsUser(mWindow, mWindowAttributes,
        getHostVisibility(), mDisplay.getDisplayId(), userId,
        mInsetsController.getRequestedVisibleTypes(), inputChannel, addResult);
```

（`requestLayout()` 在这段代码之前就已经调用——源码注释明说首个 layout 要**先于** addWindow 排上。addToDisplay 成功之后接着做几件事：`new WindowInputEventReceiver(inputChannel, …)`，从此键屏输入开始进 app；`view.assignParent(this)`，把整棵 View 树的 parent 顶点设为 ViewRootImpl；最后接上七级 InputStage 链、置 `mAdded = true`。详见流程 4。）

`WindowManagerService.addWindow`（services/core/java/com/android/server/wm/WindowManagerService.java，删节示意；省略校验和中间步骤，箭头注释为说明）：

```java
final WindowState win = new WindowState(this, session, client, token, parentWindow,
        appOp[0], attrs, viewVisibility, session.mUid, userId,
        session.mCanAddInternalSystemWindow);
final DisplayPolicy displayPolicy = displayContent.getDisplayPolicy();
...
win.openInputChannel(outInputChannel);
...
win.mSession.onWindowAdded(win);
mWindowMap.put(client.asBinder(), win);
...
win.mToken.addWindow(win);          // → WindowToken.addChild
```

### app ↔ system_server 的窗口对端表

| app 端（ViewRootImpl） | system_server 端 | Binder 通道 |
|---|---|---|
| `mWindow`（`W extends IWindow.Stub`） | `WindowState.mClient` + `mWindowMap`（key=`client.asBinder()`） | W★：resized / dispatchAppVisibility 等由 server 反向调进 app |
| `mWindowSession`（IWindowSession 代理） | `Session`（`WMS.openSession` 创建） | app★→server：addToDisplayAsUser / relayout / finishDrawing |
| `mSurfaceControl`（relayout 出参 `copyFrom` 拷来的句柄） | `WindowStateAnimator.mSurfaceControl`（layer 的创建/销毁与父子层级都在服务端） | SurfaceControl handle 跨进程拷贝 |
| `mBlastBufferQueue`（app 侧 buffer 生产者，内容归 app） | `WindowStateAnimator.createSurfaceLocked` 建的 layer（BLAST 模式下直接接收 app 提交的 buffer） | buffer + transaction → SurfaceFlinger |
| `mWindowAttributes.token`（PhoneWindow 的 `mAppToken` = ActivityRecord.token） | `WindowState.mToken` = **ActivityRecord 本身** | IBinder token（随 LaunchActivityItem 下发） |

:::: {.callout .warn}
**Surface 的「户口」与 buffer 的「内容」分属两侧**。layer 由 WMS 创建并持有（`WindowStateAnimator.createSurfaceLocked` → `WindowState.makeSurface`），relayout 只是把句柄 `copyFrom` 一份拷给 app；app 拿这份句柄组起 `BLASTBufferQueue`，以 buffer 生产者的身份往该 layer 提交内容。分工是：任务/窗口层级、排序、策略可见性归 WMS/ATMS 裁决；app 负责生产内容、管理自己的渲染表面，也可以发窗口参数请求。但要记住：持有句柄不等于拥有任意跨窗口排序或越权展示的资格，不能因为句柄在 app 手里，就把系统策略和应用内容管理混为一谈。
::::

### 首帧到上屏最小链路

1. `ViewRootImpl.setView` 里、`addToDisplayAsUser` **之前** `requestLayout()`（保证 relayout 先于任何系统事件）→ `scheduleTraversals` → `mChoreographer.postCallback(CALLBACK_TRAVERSAL)` 等下一个 vsync。
2. vsync 到 → `performTraversals`：★`mWindowSession.relayout` → WMS `createSurfaceControl` → `WindowStateAnimator.createSurfaceLocked`，surface handle 回传 app。
3. app `performMeasure` → `performLayout` → `performDraw` → `ThreadedRenderer.draw`（RenderThread 渲染进 `mBlastBufferQueue`，transaction 提交）。
4. 需要报告绘制的同步路径：`ViewRootImpl.createSyncIfNeeded` 先收集绘制事务，`reportDrawFinished` 调 ★`IWindowSession.finishDrawing(mWindow, postDrawTransaction, seqId)`；WMS 侧由 `WindowManagerService.finishDrawingWindow` / `WindowState.finishDrawing` 合并事务并推进 sync/draw 状态。普通非同步帧则可由 app 直接提交。
5. 合并的事务提交之后，SurfaceFlinger 还要 latch buffer、合成，并等显示呈现完成。所以 allDrawn 或启动窗移除都不能当呈现的证据，也不是固定「再等一个 vsync」就保证能看见。另外 `ActivityRecord.onFirstWindowDrawn` 还会检查共享启动窗等条件。

Android 16 在 `ViewRootImpl.createSyncIfNeeded` 中用 transaction completed listener 的 **present fence** 记录首次呈现时间（同文件，原样摘录）：

```java
SyncFence presentFence = transactionStats.getPresentFence();
if (presentFence.awaitForever()) {
    if (mFirstFramePresentedTimeNs == -1) {
        // Only trigger once per {@link ViewRootImpl} instance.
        mFirstFramePresentedTimeNs = presentFence.getSignalTime();
        maybeSendAppStartTimes();
    }
}
presentFence.close();
```

这才把「RenderThread 开始画」「WMS 收到画完」「显示呈现」分成三个可以独立观测的时间点；它不是一个让 app 主线程同步等待的启动 API。

## 流程 4：app 进程内部视角（ActivityThread 与 ViewRootImpl 的自传）

前三条流程以 system_server 为主角：建账、派发、对账。把镜头切进 app 进程内部，主角换成两个骨架对象——**ActivityThread（进程的心脏）** 和 **ViewRootImpl（每个窗口的心脏）**——用时间线看启动在进程内部长什么样。

::: {.diagram caption="app 进程内部线程时间线（冷启动到首帧）"}
```mermaid
sequenceDiagram
    participant BT as binder 线程池<br/>（zygoteInit 时 native 启动）
    participant MT as 主线程<br/>（ActivityThread + H）
    participant CH as Choreographer<br/>（主线程，吃 vsync）
    participant RT as RenderThread
    Note over BT,MT: fork 醒来<br/>RuntimeInit.findStaticMain<br/>→ ActivityThread.main
    MT->>MT: Looper.prepareMainLooper<br/>new ActivityThread（字段初始化）
    MT->>MT: attach(false, startSeq)<br/>★向 AMS 交出 mAppThread
    Note over MT: attach 返回后进入 Looper.loop<br/>后续 H 消息在该循环中执行
    BT->>MT: ★bindApplication(AppBindData)<br/>→ sendMessage(H.BIND_APPLICATION)
    MT->>MT: handleBindApplication<br/>LoadedApk → ContextImpl → Application<br/>→ providers → Application.onCreate
    BT->>MT: ★scheduleTransaction(ClientTransaction)<br/>→ sendMessage(H.EXECUTE_TRANSACTION)
    MT->>MT: handleLaunchActivity（onCreate）<br/>handleStartActivity（onStart）
    MT->>MT: handleResumeActivity（onResume）<br/>wm.addView → new ViewRootImpl
    MT->>MT: ViewRootImpl.setView<br/>requestLayout → postSyncBarrier
    MT->>CH: postCallback(CALLBACK_TRAVERSAL)
    CH->>MT: onVsync → doFrame → doTraversal<br/>performTraversals（★relayout）
    MT->>RT: ThreadedRenderer.draw
    RT->>RT: 渲染 buffer / BLASTBufferQueue
    Note over MT,RT: SurfaceSyncGroup 收集绘制结果<br/>完成回调经 reportDrawFinished 回告 WMS<br/>不保证回调固定在 RenderThread 或主线程
```
:::

### ActivityThread 的自传：从 fork 醒来到心跳循环

**出生**：普通 zygote 子进程经 `RuntimeInit.findStaticMain("android.app.ActivityThread")` 进入 `ActivityThread.main`。`Looper.prepareMainLooper()` 之后 `new ActivityThread()`；关键骨架在**字段初始化**时建立（core/java/android/app/ActivityThread.java）：

```java
final ApplicationThread mAppThread = new ApplicationThread();
final Looper mLooper = Looper.myLooper();
final H mH = new H();
final Executor mExecutor = new HandlerExecutor(mH);
```

`mAppThread`（`IApplicationThread.Stub`）是 system_server 之后向我派活的 Binder 端点。binder 线程池此刻已经在跑——它不是 Java 建的，而是 fork 初始化时 `AppRuntime.onZygoteInit`（cmds/app_process/app_main.cpp）里用 `sp<ProcessState>::self()->startThreadPool()` 起的 native 线程池。**我在 attach 之前就已具备接收 Binder 的能力**，`attachApplication` 和 `bindApplication` 能进得来，前提就在这里。

**报到**：`attach(false, startSeq)` 里 `mgr.attachApplication(mAppThread, startSeq)`（见流程 1 步骤 12）。

**第一单大活：BIND_APPLICATION**。system_server 发来的原料包 `AppBindData`（processName、appInfo、`providers`、instrumentationName、config、compatInfo、buildSerial…）先落在 binder 线程（`ApplicationThread.bindApplication`），立刻 `sendMessage(H.BIND_APPLICATION, data)` 切进主线程 `handleBindApplication`。这是一次**进程身份的换血**，顺序不能乱：

| # | 步骤（`ActivityThread.handleBindApplication`） | 为什么在这个位置 |
|---|---|---|
| 1 | `Process.setArgV0(processName)`、`VMRuntime.setProcessPackageName`、DdmHandleAppName、TimeZone/Locale/字体、`mResourcesManager.applyConfigurationToResources` | 先有进程身份与全局环境——后续任何代码都可能读它们 |
| 2 | **LoadedApk**：`data.info = getPackageInfo(data.appInfo, mCompatibilityInfo, …)` | 类加载器、资源、组件清单的载体；new 后入 `mPackages` 缓存 |
| 3 | `ContextImpl.createAppContext(this, data.info)`；`NetworkSecurityConfigProvider.install` | app context 与网络安全配置必须**先于任何 app 代码**加载 |
| 4 | Instrumentation 实例化（`initInstrumentation` 或默认 `new Instrumentation()` + `basicInit`） | 之后的 Application/Activity 创建都要经它 |
| 5 | `app = data.info.makeApplicationInner(...)`；`mInitialApplication = app` | 经 `AppComponentFactory.instantiateApplication` 创建 Application 并 attach |
| 6 | **`installContentProviders(app, data.providers)`** | 见下方 danger 提示框 |
| 7 | `mInstrumentation.onCreate`（源码注释明确 after providers） | |
| 8 | **`mInstrumentation.callApplicationOnCreate(app)`** | Application.onCreate 终于执行 |
| 9 | `ActivityThread.handleBindApplication` → `IActivityManager.finishAttachApplication(mStartSeq, timestampApplicationOnCreateNs)` | `finishAttachApplicationInner` 撤掉 bind 闹钟并处理待服务/广播；默认还会经 `RootWindowContainer.attachApplication` 找出待启动的 Activity、调 `realStartActivityLocked`。要不要等回告，由 `mEnableWaitForFinishAttachApplication` 控制（源码默认 true，关闭则在 attach 时直接收口）；`expediteActivityLaunchOnColdStart` 开启时，AMS 在**发完 bindApplication 并 makeActive 之后**就提前派发 Activity，不等 Application.onCreate 跑完。注意时间戳是在 callApplicationOnCreate 之前记录的，并非完成时间；运行时开关的实际值未据源码默认作断言 |

删节示意（core/java/android/app/ActivityThread.java；省略中间逻辑，展示通常的 providers / Application 顺序）：

```java
app = data.info.makeApplicationInner(data.restrictedBackupMode, null);
...
if (!data.restrictedBackupMode) {
    if (!ArrayUtils.isEmpty(data.providers)) {
        installContentProviders(app, data.providers);
    }
}
...
timestampApplicationOnCreateNs = SystemClock.uptimeNanos();
mInstrumentation.callApplicationOnCreate(app);
...
mgr.finishAttachApplication(mStartSeq, timestampApplicationOnCreateNs);
```

::: {.callout .danger}
**ContentProvider 先于 Application.onCreate**。`installContentProviders` 在 `callApplicationOnCreate` 之前——provider 的 onCreate 看到的是「Application 对象已建、但 Application.onCreate 还没跑」的状态；把依赖初始化放在 Application.onCreate 里的应用，provider 里拿不到。这是多进程框架（WorkManager 一类）反复踩的顺序坑。
:::

**之后的日子**：`Looper.loop()` 是心跳，bind/launch 这些 H 消息本来就在这个循环里执行。`H.handleMessage` 覆盖 BIND_APPLICATION、EXECUTE_TRANSACTION、RECEIVER、CREATE_SERVICE/BIND_SERVICE/SERVICE_ARGS、GC_WHEN_IDLE 等主要组件工作。要注意：**生命周期回调在主线程，不代表 IApplicationThread 的所有命令都必须转主线程**——事务的 `preExecute` 可以先在接收线程执行，调度组设置等命令还可以直接执行、不等主线程消息；ViewRootImpl 的 `W.resized` 等回调也会再派发给它所属的线程。

### ViewRootImpl 的自传：从被 new 到首帧与稳态

**出生**：`handleResumeActivity` 里 `wm.addView(decor, l)` → `WindowManagerGlobal.addView` → `new ViewRootImpl(ctx, display)`。构造器按序装好五脏（core/java/android/view/ViewRootImpl.java）：

| 构造步骤（`ViewRootImpl` 构造器） | 作用 |
|---|---|
| `mWindowSession`（外部传入，源自 `WindowManagerGlobal.getWindowSession` ★`IWindowManager.openSession`） | 唯一上行通道 |
| `mThread = Thread.currentThread()` | 主线程锚点，之后一切 UI 操作 `checkThread` |
| `mWindow = new W(this)` | 唯一下行回调端点（`IWindow.Stub`） |
| `mAttachInfo = new View.AttachInfo(mWindowSession, mWindow, ...)` | 整棵 View 树共享的会话信息 |
| `mChoreographer = Choreographer.getInstance()` | vsync 驱动器（Looper 绑定在此完成） |

**接线（setView）**：顺序有个反直觉点——`requestLayout()` 在 `addToDisplayAsUser` **之前**：

```java
// Schedule the first layout -before- adding to the window
// manager, to make sure we do the relayout before receiving
// any other events from the system.
requestLayout();
InputChannel inputChannel = null;
```

::: {.callout .warn}
为什么先 `requestLayout()` 再 addWindow：首个 traversal（含 relayout）要抢在窗口注册后可能涌来的任何系统事件（resize、输入、焦点）之前就位。addWindow 成功后才是 `new WindowInputEventReceiver(inputChannel, ...)`、`view.assignParent(this)`、七级 InputStage 链、`mAdded = true`。
:::

**首个 traversal**：`scheduleTraversals` 先 `postSyncBarrier`（挡住普通 message，让 traversal 优先），再 `mChoreographer.postCallback(CALLBACK_TRAVERSAL, mTraversalRunnable, null)`。vsync 一到，链条是：`Choreographer.FrameDisplayEventReceiver.onVsync` → `doFrame` → `doCallbacks(CALLBACK_TRAVERSAL)` → `doTraversal()`（撤掉 barrier）→ `performTraversals()` → `performMeasure` / `performLayout` / `performDraw`。relayout 的触发条件是：`mFirst || windowShouldResize || viewVisibilityChanged || params != null || mForceNextWindowRelayout`。

**首帧收尾**：`mReportNextDraw` 时 `createSyncIfNeeded` 建一个 `SurfaceSyncGroup("wmsSync-...")`，完成回调走 `reportDrawFinished(t, seqId)` → ★`IWindowSession.finishDrawing`。两个容易误读的点：`performTraversals` 看到 `RELAYOUT_RES_FIRST_TIME` 会触发 `reportNextDraw`，但 `handleResized` 并不直接宣告首帧完成；`dispatchDetachedFromWindow` 清理时还会发一次 `finishDrawing(null, Integer.MAX_VALUE)`，所以也不能把任意一次 finishDrawing 当成「这一帧已经呈现」。

**稳态**（启动完成后我每天的日常）：

| 线索 | 入口 | 去向 |
|---|---|---|
| 输入事件 | `WindowInputEventReceiver.onInputEvent` → `processRawInputEvent` → `enqueueInputEvent` → `deliverInputEvent` | 七级 InputStage 链（NativePreIme→ViewPreIme→Ime→EarlyPostIme→NativePostIme→ViewPostIme→Synthetic）→ View 树 |
| **窗口焦点** | `WindowInputEventReceiver.onFocusEvent`（**inputChannel 回调，不走 W**）→ `ViewRootImpl.windowFocusChanged` → `handleWindowFocusChanged` | 焦点变化派发给整棵树 |
| 尺寸/可见性/insets | `W.resized` / `W.dispatchAppVisibility` / `W.insetsControlChanged`（binder 回调） | 各自的 handler |
| 局部重绘 | `View.invalidate` → `invalidateRectOnScreen`（mDirty 并集）→ `scheduleTraversals()` | 下一个 vsync |
| 布局请求 | `requestLayout` = `checkThread` + `mLayoutRequested=true` + `scheduleTraversals()` | 下一个 vsync |

::: {.callout .ok}
两个心脏的关系一句话：**ActivityThread 管进程主线程的组件工作，ViewRootImpl 管一个根窗口的 UI 工作**。普通 Activity 窗口通常都挂在同一个主线程 Looper 上，但 ViewRootImpl 绑定的是创建它的那个线程——并不是进程内所有窗口都被强制绑到同一个 Looper。sync barrier 的作用是让普通同步消息等待异步 traversal 的调度；它不会抢占正在执行的耗时回调，也不是「永不掉帧/不饿死」的保证。
:::

## 生命周期、线程与性能

| 执行点 | 线程 | 说明 |
|---|---|---|
| `ActivityStarter.execute` 等 system_server 前半程 | 调用方 binder 线程 | `Binder.clearCallingIdentity` 后持 ATMS 全局锁 |
| `startProcessAsync` → AMS 转接 | `android.display` 线程（ATMS `mH`） | 故意避开 ATMS 全局锁；`FLAG_PROCESS_START_ASYNC` 时 `Process.start` 再转 `ActivityManager:procStart` 线程（`mProcStartHandler`） |
| zygote 派生进程 | 普通路径在 zygote 命令处理线程；USAP 另有专门化路径 | `ZygoteHooks.preFork/postForkCommon` 等处理 fork 前后运行时；不能把 zygote 概括为始终单线程，或断言任意多线程 fork 都绝对不可能 |
| `ActivityThread.main` → 生命周期全部 | app 主线程 | `EXECUTE_TRANSACTION` 消息保证 |
| measure/layout/draw 的 draw 部分 | RenderThread（硬件加速） | buffer 生产者 |
| 合成 | SurfaceFlinger 主线程 | vsync 驱动 |

做性能排查时，这几段要分别量：进程派生/attach、`handleBindApplication`（Application/Provider 初始化）、首帧 traversal、实际呈现——不能用服务端的 RESUMED/allDrawn 代替客户端的完成时刻。超时方面：`PROC_START_TIMEOUT` 通常 10s，走 `ActivityManagerService.handleProcessStartOrKillTimeoutLocked`，按初始化失败杀进程；bind 超时通常 15s，soft 段可考虑 CPU 调度延迟，hard 段走 ANR。具体耗时占比和设备超时倍率必须实测。

# 🛠️ 应用与适用场景：应用启动

## API 速查

| API | 作用 | 注意点 |
|---|---|---|
| `Context.startActivity(Intent)` | 启动 activity | 非 Activity 的 Context（Application/Service）必须加 `FLAG_ACTIVITY_NEW_TASK` |
| `Activity.startActivityForResult` / AndroidX `ActivityResultLauncher` | 带结果启动（前者为平台 API，后者为 AndroidX 封装） | 结果由服务端记账，经 `ActivityResultItem` / `ActivityThread.handleSendResult` 等下行到客户端；与是否 fork、launch 终态没有必然对应 |
| `PendingIntent.getActivity` | 把启动请求打包成可跨进程转交的凭据 | 通知/闹钟场景；授予的是「替你启动」的权限 |
| `ActivityOptions` | 动画/任务参数 | transition 在窗口建立后收尾时兑现 |
| `android:process`（manifest） | 给组件指定独立进程 | 该组件冷启动同样走流程 1，只是进程名不同 |

## 典型用法

```kotlin
// 用法 1：普通启动 —— 根据进程/实例是否已有，选择创建或复用路径
// 对应 Phase 3：Instrumentation.execStartActivity 出进程，
// 若目标进程未活，system_server 会先建 ProcessRecord 再 fork
val intent = Intent(this, DetailActivity::class.java).apply {
    putExtra("id", 42)
    // 若从非 Activity Context 启动，必须：
    // addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
}
startActivity(intent)
```

```kotlin
// 用法 2：带结果 —— 结果通道不决定启动是否新建，也不决定终态 item
val launcher = registerForActivityResult(
    ActivityResultContracts.StartActivityForResult()) { result ->
    // 平台结果经 ActivityResultItem 下行，AndroidX 再路由到该回调
}
launcher.launch(Intent(this, DetailActivity::class.java))
```

## 适用场景

| 场景 | 为什么适合 | 真实使用者 |
|---|---|---|
| Activity 中打开页面 / 桌面启动 | 解析、launchMode、任务复用交由 ActivityStarter；是否 fork 看目标进程 | 已核实框架调用方 `Activity.startActivityForResult` → `Instrumentation.execStartActivity`；具体 Launcher 图标处理不在本文展开 |
| 通知等 PendingIntent 启动 | 按创建者身份封装可转交请求，仍受后台启动权限/策略约束 | `PendingIntentRecord.sendInner` 的 activity 分支调用 `ActivityTaskManagerInternal.startActivityInPackage`，不是绕过 ActivityStarter |
| 指定 display | `ActivityOptions.setLaunchDisplayId` 指定偏好，最终还受 display 访问/启动策略和任务复用影响 | `ContextImpl` 的启动选项处理会补关联 display；具体车机 launcher 未对照厂商源码 |
| 标准语音/助手会话 | 入口经语音服务，再由 ATMS/ActivityStarter 调度 | `VoiceInteractionSession.startVoiceActivity/startAssistantActivity`；厂商语音 action 路由不是 AOSP 本文已证实链路 |

## 不适用场景与替代方案

| 场景 | 为什么不适合 | 改用什么 |
|---|---|---|
| 后台无用户交互时拉起 activity | `BackgroundActivityStartController` 等检查可能拒绝，PendingIntent 也不自动豁免 | 优先普通通知让用户进入；只有符合权限/使用场景/政策时才考虑 full-screen intent |
| 纯取数据不需要 UI | 启动任务/窗口不是合适的数据通道 | `bindService` / `ContentProvider`，同时遵守组件权限 |
| 频繁小交互跨进程 | Activity 启动仍需任务/权限裁决，缓存 PendingIntent 不会省掉该链路 | 使用适当的 Binder 服务接口；有用户导航需求时才启动 Activity |

## 常见坑与排查

| 现象 | 原因 | 解决 |
|---|---|---|
| `AndroidRuntimeException: Calling startActivity from outside of an Activity context requires FLAG_ACTIVITY_NEW_TASK` | 非 Activity Context 的 intent 没有 task 归属 | 加 flag 或换 Activity Context |
| `Window ... token android.os.BinderProxy@... is not valid; is your activity running?` | `WindowManagerService.addWindow` 校验 token/类型/Activity 状态失败；finish 移除记录、错误 Context/token 等可触发，**一次 onDestroy 不等于 token 必被移除** | 普通 Activity Dialog 用仍有效的 Activity Context；按生命周期安排显示，`isFinishing/isDestroyed` 可辅助过滤但不能当跨进程无竞态保证 |
| 冷启动 ANR（Application 无响应） | `bindApplication` 里重活超 15s（BIND_APPLICATION_TIMEOUT） | `Application.onCreate` 移除同步 IO / 多进程下用进程名判断跳过非主进程初始化 |
| 首启动画黑屏久 | 首帧 traversal 慢：measure/layout 过深、主题无窗口背景 | windowBackground 预设 + 简化首屏布局 |
| `android:process` 组件每进程一份 Application | fork 后 `bindApplication` 每个进程都执行一次 | `Application.onCreate` 里按进程名分支 |
| 「activity 已启动但界面没出来」 | 事务已派发（步骤 8）但 `realStartActivityLocked` 的 `r.setVisibility` / 窗口链（流程 3 步 4）未走完 | dumpsys window 查 WindowState 是否存在、是否 relayout 过 |

# 🤔 苏格拉底提问：应用启动

### 基础检验

**Q1 [概念澄清/L1]**：token 到底是什么对象？谁持有实体、谁持有代理？

<details>
<summary>💡 参考思路</summary>

`ActivityRecord.Token` 是 `extends Binder` 的服务端对象，创建于 `ActivityRecord` 的私有构造里（`super(wm, new Token(), TYPE_APPLICATION, …)` 之后 `((Token) token).mActivityRef = new WeakReference<>(this)`，由 `ActivityStarter.executeRequest` 的 `ActivityRecord.Builder.build()` 触发）。**system_server 持有 Binder 实体**，app 进程只持有 `BinderProxy` 代理。app 侧的回告通常走 `ActivityClient.getInstance()` 的方法：底层是与 activity 无关、ATMS 全局唯一的一个 `IActivityClientController`（`ActivityClientController`），进程首次启动 activity 时随 `LaunchActivityItem` 顺带下发缓存，之后每个调用都把这个 token 当参数传上去，服务端用 `ActivityRecord.forTokenLocked(token)` 反查账本。Token 对 ActivityRecord 只持**弱引用**——客户端若残留了 token 代理，不会把已销毁的 ActivityRecord 钉在 system_server 的内存里。

</details>

**Q2 [假设探查/L2]**：有人假设「system_server 和 app 共享同一个 Activity 对象」——这个前提成立吗？

<details>
<summary>💡 参考思路</summary>

不成立。app 侧是 `ActivityClientRecord` + `Activity` 实体（流程 2 步 11 反射创建），system_server 侧是 `ActivityRecord` 账本；两边唯一共享的是 token（IBinder）。生命周期同步靠 ClientTransaction 下行 + `ActivityClient` 上行回告，且服务端在 `andResume && readyToResume()` 时 `r.setState(RESUMED)` **不等 app 回包就置位**（launch 事务内联 resume，realStartActivityLocked 里紧接着 `completeResumeLocked`）——所以服务端状态可能短暂领先于 app 实际状态。

</details>

### 进阶追问

**Q3 [因果追问/L3]**：如果去掉 zygote（system_server 直接 exec 新进程），会发生什么？

<details>
<summary>💡 参考思路</summary>

去掉 zygote 的模板后，exec 不保留其已初始化的运行时与 COW 页，新进程要另行初始化环境；文件映射/boot image 仍可能共享，不能据此断言「所有类都每次重载」或给出固定毫秒/内存退化值。Phase 3 中 `ZygoteConnection.processCommand` 的 fork 路径调用专门的 `ZygoteHooks.preFork/postForkCommon`，子进程再经 `ZygoteInit.zygoteInit` / native 初始化 Binder；这与直接在充满线程、锁和已有 Binder 状态的 system_server 中裸 fork 不同。zygote 也不是始终没有其他线程，hook 内部运行时处理需继续看 libcore，本文未据 frameworks/base 推导其全部细节。

</details>

**Q4 [边界测试/L4]**：什么情况下 `wm.addView` 时窗口 token 会校验失败？

<details>
<summary>💡 参考思路</summary>

`WindowManagerService.addWindow` 按窗口类型查 token、ActivityRecord 与状态。普通 Activity Dialog 若使用 Application Context，缺少有效 app token 就可能 ADD_BAD_APP_TOKEN；Activity 已 finish/移除历史后才显示也可失败。**onDestroy 本身不能推出 ActivityRecord/token 已移除**（配置重建、非 finishing 销毁可保留服务端记录）。跨屏/多用户还涉及 display 访问、uid 与 token 归属检查，不能用一个错误串概括所有拒绝原因；获准的系统/overlay 窗口有各自 token 创建与权限规则，并非只有系统进程才能加非 app 窗口。

</details>

**Q5 [关联迁移/L5]**：Service 的启动链和 Activity 启动链在哪里分叉、哪里汇合？

<details>
<summary>💡 参考思路</summary>

共用的是 AMS/ProcessList 的进程创建与 attach/bind 原语，不是 ATMS 的 `startSpecificActivity/startProcessAsync` 入口。Activity 从流程 1 的 ATMS 路径转 AMS；Service 则由 `ActiveServices.bringUpServiceLocked` 调 `ActivityManagerService.startProcessLocked`，已有进程时也可直接启动服务。`finishAttachApplicationInner` 分别通知 ATMS 与 ActiveServices；Activity 走 `realStartActivityLocked` / ClientTransaction，Service 走 `realStartServiceLocked` / `IApplicationThread.scheduleCreateService` 等，没有 Activity 的任务和主窗口链。

</details>

### 思想实验 🧪

给某个 Activity 声明 `android:process=":remote"`，再点它：整条链哪里不一样？

<details>
<summary>💡 参考思路</summary>

宿主进程的选择变为 manifest 指定的 `包名:remote`：`startSpecificActivity` 按进程名/uid 查 WindowProcessController。**若该进程尚不存在**，才创建独立 ProcessRecord、派生进程并跑它自己的 bindApplication；若它已绑定且可用，就直接使用已有进程。是否发 Launch 还取决于客户端 Activity 是否需要新建/重建，不能因 `android:process` 就断言每次 fork。进程选择也不决定 Task 归属、display 或窗口焦点：主进程与 remote 进程的 Activity 可以按启动/任务策略共处一个任务，服务端统一维护这些关联。

</details>

### 终极问题 🏆

**Q6 [反向论证/L6]**：有人说「onCreate 里就能拿到窗口的真实尺寸，因为窗口已经建好了」——用流程 3 的实现细节反驳。

<details>
<summary>💡 参考思路</summary>

先澄清「窗口」：`Activity.attach` 已创建 PhoneWindow，所以 onCreate 能拿 getWindow，**不等于主窗口已登记/布局完成**。普通新实例路径的 DecorView 通常到 `handleResumeActivity` 才 addView，traversal 经 relayout/measure/layout 才得到那次布局的尺寸；preserveWindow、额外 Dialog/自定义窗口等不能套用「所有窗口此时不存在」。Display/WindowMetrics 也不是某个 View 已布局后的宽高。需要 View 布局结果用 `View.OnLayoutChangeListener` 或 `ViewTreeObserver.addOnGlobalLayoutListener`，若要绘制前读取再考虑 OnPreDrawListener；`onWindowFocusChanged` 是输入焦点回调，不是可靠的首次/每次布局完成通知。同理，布局完成/finishDrawing 也不是首帧呈现，需结合 Phase 3 的 present fence 证据。

</details>

# 🗺️ 知识地图

### 一句话总结

> 应用启动先裁决任务/实例/进程是否复用；新进程需要派生和绑定，新实例需要 Launch，窗口登记和绘制另有链路，画完之后还需合成与呈现。

### 核心要点（记住这 3 点就够了）

1. **分层复用、分阶段建账**：Task、ActivityRecord、客户端 Activity、进程/线程、窗口是不同的层，复用与否每层各自判断。建账也分先后：新 ProcessRecord 先于进程派生建立，WindowState 却要等 app 登记窗口时才出现。跨进程传来传去的是 Binder token（ActivityRecord 是 WindowToken 的子类），不是记录对象本身。
2. **Binder 派活、socket 派生进程**：派活给 app 走 Binder——下行 IApplicationThread、上行 IActivityManager/ActivityClientController；派生进程走 socket 请求 zygote。ClientTransaction 按进程 Binder 合并，逐 item/逐 token 执行生命周期，不是「同屏一个终态」。Launch 在暖启动也会发出，已有实例则可以只做恢复或收 onNewIntent。
3. **窗口对象、画完与呈现分开**：PhoneWindow 在 attach 时就已创建；普通可见新实例通常到 onResume 后才登记 DecorView。finishDrawing 只是推进 WMS 的 draw/sync 状态，allDrawn 和启动窗收尾都不等于呈现；真实的首帧呈现可以由 present fence 观测，但不能保证固定「再等一个 vsync」就看见。

### 延伸学习

- **深入方向**：`TransactionExecutor.cycleToPath` 的逐 token 状态路径与 ClientLifecycleManager 的进程级合批；结合 [07《WMS 的 Task 管理》](07_Android_WMS_Task_管理机制.html) 对照 multi-resume/top-resumed。
- **相关概念**：[08《RenderThread 一帧渲染》](08_RenderThread_一帧渲染.html) 区分录制、渲染与呈现，[10《窗口对象映射》](10_Android_窗口对象映射_ViewRootImpl_WindowState.html) 对照 ViewRootImpl/WindowState；SplashScreen 收尾不是呈现回执。
- **实践建议**：模拟器上 `adb shell am start -W <包/组件>` 实测 ThisTime/TotalTime，再 `dumpsys activity activities` 对着本文对象树找 ActivityRecord/Task/WindowState；加 `logcat -s ActivityTaskManager` 看真实派发序列。

# 源码路径参考

| 主题 | 文件（frameworks/base 下） |
|---|---|
| 启动入口/调度 | core/java/android/app/Activity.java、ContextImpl.java、Instrumentation.java、ActivityThread.java、ClientTransactionHandler.java；core/java/android/app/servertransaction/ClientTransaction.java、LaunchActivityItem.java、ResumeActivityItem.java、NewIntentItem.java、ActivityResultItem.java、TransactionExecutor.java |
| ATMS/ActivityRecord/Task | services/core/java/com/android/server/wm/ActivityTaskManagerService.java、ActivityStarter.java、ActivityStartController.java、ActivityTaskSupervisor.java、ActivityRecord.java、Task.java、TaskFragment.java、RootWindowContainer.java、ClientLifecycleManager.java |
| 进程创建 | services/core/java/com/android/server/am/ActivityManagerService.java、ProcessList.java、ProcessRecord.java；core/java/android/os/Process.java、core/java/android/os/ZygoteProcess.java |
| zygote | core/java/com/android/internal/os/ZygoteServer.java、ZygoteConnection.java、ZygoteInit.java、RuntimeInit.java |
| 窗口 | core/java/android/view/ViewRootImpl.java、WindowManagerGlobal.java、WindowManagerImpl.java；services/core/java/com/android/server/wm/WindowManagerService.java、Session.java、WindowState.java、WindowStateAnimator.java、WindowToken.java、WindowProcessController.java |
