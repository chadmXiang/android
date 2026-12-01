---
title: "Android AMS 组件管理与恢复：Service、Broadcast、Provider 与后台约束"
date: "2026-11-27"
summary: "对照 Android 16 源码讲 Service、Broadcast、Provider 三类组件：AMS 在 system_server 里用需求、连接、交付与引用几本账本管理它们。两条核心边界：回调结束不等于业务完成；宿主死亡后能不能恢复、怎么恢复，取决于组件语义、剩余需求与系统策略。"
version: "v1.1"
status: "评审中"
author: "我"
---

::: {.callout .info}
**源码基线：Android 16。** 按 `类名.方法名` 定位，文件使用 AOSP 标准相对路径。本文核对框架及三个真实调用方，不把源码默认配置当设备实际运行值。广播实际类名为 **`BroadcastQueueImpl`**，实现的是按进程调度的 Modern 设计。
:::

# 阅读边界

[应用启动全流程](study/04_Android_应用启动全流程.html)解释进程创建、attach、Application 与 Activity 启动；[WMS 的 Task 管理](study/07_Android_WMS_Task_管理机制.html)解释任务、可见性与 Activity 恢复。本篇补的是另外三类不以 Task 和普通主窗口为中心的组件：Service 的「继续运行」需求、Broadcast 的一次交付、Provider 的接口依赖。

`exported`、组件访问、URI 授权与资源侧权限，本文只标出「在哪里检查」，细则见[权限与安全架构](android-permission-security-architecture.html)。OOM/ANR 的算法与取证详见[进程、内存、ANR 与 Watchdog](android-process-memory-anr-watchdog.html)，定时器和阈值不在本文重复。Binder 并发可续读[Binder IPC 与并发](android-binder-ipc-concurrency.html)。

全文固定问三件事：**账本里还有需求吗？目标进程能接活吗？回告证明的是哪一种完成？** 至于「最近任务里还有它」「通知还在」「缓存 Binder 还活着」——这些现象都不能拿来统一回答这三个问题，看到了仍要分别核对。

# Phase 1：第一性原理拆解

## 一句话定义

> AMS 在 system_server 里记四本账：持续工作需求、连接、一次事件交付、数据接口引用，然后把活派给可用进程。恢复不是把整个应用重放一遍，而是按各组件自己的账本，决定要不要恢复、何时恢复、用什么输入恢复。

## 它解决什么问题？

页面退出后，工作可能还需要继续；其他进程也可能只想读数据，并不想打开页面。所以光「能运行代码」不够，还要回答：谁可以发请求、谁来结束需求、宿主进程没启动怎么办、失败之后哪些工作可以重做。

| 不用组件机制的替代做法 | 代价 |
|---|---|
| Activity 开永久线程 | 系统不认可它的持续需求；页面与业务纠缠在一起；进程一死，内存里的进度就丢 |
| 客户端各自拉进程、重连 | 没有统一的解析、权限与进程裁决；多个客户端容易重复拉起、重复执行 |
| 普通 IPC 发给所有已知进程 | 找不到还没运行的 manifest 接收者；顺序、完成与失败的通知全得自己搭 |
| 所有数据交 system_server 转发 | 中心节点变成业务瓶颈；Provider 的数据实现与接口能力失去边界 |
| 所有失败无限重试 | 分不清「没执行」和「执行了但回告丢了」；副作用会重复，还会制造失败风暴 |

## 五个基本事实

1. **对象可以消失，需求仍可能存在**：进程退出会丢对象、线程与普通内存，业务状态须另行保存。
2. **请求、接收、完成是不同事件**：消息发出不保证对方线程已执行，更不保证外部副作用已提交。
3. **需求可以来自多人**：一个调用者退出，不等于所有持续请求和连接都结束。
4. **重复执行不总安全**：读更容易重做，写可能成功却丢回复；系统不能替业务判断是否重试。
5. **资源需要统一裁决**：没有页面的工作也耗 CPU、电量或敏感资源，继续运行须符合整机政策。

## 从零重建

从事实 1、3 推导：要把「宿主里的对象」和「系统里的需求」分开记——显式启动记成 started 状态加待交付参数，绑定记成一张连接图，两边各自独立结束。直接推论：`stopService` 撤的是 started 需求，代替不了撤连接的 `unbindService`。

从事实 2 推导：广播的账本要记下每个接收者的等待、已调度、完成、跳过和失败；ordered 在此之上表达「先前接收者终结后把结果向后传」，unordered 则不必全局串行。Provider 侧同理：「已发布」只证明接口拿得到，不证明某次查询已完成。

从事实 4 推导：Provider 的依赖分两档——stable 持续依赖原宿主，unstable 接受接口失效；注意这两个词描述的是依赖关系，不是数据库一致性级别。Service 可以保留输入用于恢复，但保留输入不等于能推断「副作用还没发生」。

最后按事实 5 加闸门：解析/访问、普通后台启动、FGS 前台化，三道检查各查各的、互不替代；要不要重启，还要看用户、剩余需求和失败边界。一句话：恢复是受约束的能力，不是永久存活的保证。

# Phase 2：费曼讲解

## 生活类比：物业的几本登记簿

把设备想成写字楼。Activity/Task 是访客行程；started Service 是持续维修工单；bound Service 是多个部门的维修热线连接；Broadcast 是物业通知；Provider 是资料窗口接口。

一个部门挂断电话只撤自己的连接；撤销工单也不等于其他部门都不用热线。ordered 通知像带结果逐站流转，unordered 像部门独立收件。stable 资料接口像仍依赖这一个窗口的契约，unstable 则接受窗口停业后重新找接口。

::: {.callout .warn}
**类比局限**：Service 不自动获得独立工作线程，stable 不保证窗口永不停业。系统记「投递完成」甚至可能早于接收回调；它不能证明部门随后采购、同步或写库都结束。生活里的签收不是 Android 所有交付终态的同义词。
:::

## 通俗解释

「页面关了，服务也关吗？」——先看需求。页面释放唯一绑定、又无 started 需求时可销毁；started 服务不是页面子对象，但仍受后台政策。

「startForegroundService 成功就是前台？」——只是带前台化要求的启动；服务还要及时、合规地 `startForeground`，不能把请求成功当状态转换完成。

「onReceive 返回，下载也完成？」——另开的异步任务不是自动托管。goAsync 延后有限接收处理的 finish；有些注册型 unordered 投递，系统根本不等回调返回。

「Provider 死了，缓存接口还能用吗？」——旧 Binder 不会复活。要清失效引用并重新获取；stable 依赖还可能带来客户端被结束的后果。

## 难点标记

- **存在理由与前台状态叠加**：started、绑定与 FGS 不是互斥类型。
- **完成有层次**：生命周期收尾、交付终态、接口发布与业务异步完成分开。
- **恢复单位不同**：Activity 有历史/saved state，Service 有输入/连接，Provider 有重获/发布，runtime Receiver 通常重新注册。

# Phase 3：架构设计与实现流程

## 组成与职责

| 部件 | 职责 | 关键字段/方法 |
|---|---|---|
| `ActivityManagerService` | 组件入口、进程就绪与死亡协调 | `finishAttachApplicationInner`；委派下列子系统 |
| `ActiveServices` / `ServiceRecord` | 服务请求、需求、绑定、宿主与重启 | `startServiceLocked`、`bindServiceLocked`、`killServicesLocked`；`pendingStarts`、`deliveredStarts`、`stopIfKilled` |
| `IntentBindRecord` / `AppBindRecord` / `ConnectionRecord` | 按 Intent 发布接口，按客户端归集连接与 flags | `IntentBindRecord.binder`、`hasBound`；`ConnectionRecord.binding`、`conn`、`serviceDead` |
| `BroadcastController` | 注册/注销、接收者解析与入队 | `registerReceiverWithFeature`、`broadcastIntentLocked` |
| `BroadcastQueueImpl` / `BroadcastProcessQueue` | Modern 进程队列、可运行选择、冷启动与交付 | `updateRunningList`、`scheduleReceiverColdLocked`、`finishReceiverLocked` |
| `BroadcastRecord` / `BroadcastFilter` | 一次广播及各接收者状态；注册筛选 | `ordered`、`blockedUntilBeyondCount`、`isAssumedDelivered`；`receiverList` |
| `ContentProviderHelper` / `ContentProviderRecord` | authority 映射、获取/发布与宿主死亡 | `getContentProviderImpl`、`publishContentProviders`、`removeDyingProviderLocked`；`provider`、`launchingApp` |
| `ContentProviderConnection` / `ProcessProviderRecord` | 引用契约及客户端/宿主双向清理 | `stableCount`、`unstableCount`、`dead`；`onCleanupApplicationRecordLocked` |
| `ActivityThread` / `ApplicationThread` / `H` | 接组件命令、主线程建对象/执行回调 | `scheduleCreateService`、`handleCreateService`、`handleReceiver`、`installProvider` |
| `LoadedApk` dispatcher | 连接与注册型广播回调路由、Binder 死亡 | `ServiceDispatcher.doConnected`、`doDeath`；`ReceiverDispatcher.Args.getRunnable` |
| `ContentResolver` / `ContentProviderClient` | 数据调用门面、显式引用 owner | `query`、`acquireUnstableContentProviderClient`、`close` |

**`ServiceRecord` 的 token、`IServiceConnection`、`onBind` 返回的业务 Binder，是三种不同的身份，不要混用。** Provider 侧同理：IContentProvider 业务接口和 ContentProviderConnection 这个依赖 token 也不是一回事；业务数据通常不经过 AMS 代转。

::: {.diagram caption="系统管理需求与依赖；宿主执行组件，业务 IPC 直接到接口"}
```mermaid
flowchart TB
    subgraph SS["system_server：账本"]
        AMS["AMS<br/>进程就绪/死亡协调"]
        AS["ActiveServices → ServiceRecord<br/>started + StartItem"]
        CN["IntentBindRecord → AppBindRecord<br/>→ ConnectionRecord"]
        BQ["BroadcastController → BroadcastQueueImpl<br/>→ 每进程 BroadcastProcessQueue"]
        BR["BroadcastRecord<br/>接收者交付状态"]
        CP["ContentProviderHelper<br/>Record + Connection"]
        AMS --> AS --> CN
        AMS --> BQ --> BR
        AMS --> CP
    end
    CL["客户端<br/>Context / LoadedApk / ContentResolver"]
    AT["宿主 ApplicationThread → H<br/>Service / Receiver / Provider"]
    CL -->|"start / bind / getProvider"| AMS
    AMS -->|"IApplicationThread 组件命令"| AT
    AT -->|"发布接口 / 执行收尾"| AMS
    CN -->|"IServiceConnection.connected"| CL
    CL <-->|"onBind 业务 Binder / IContentProvider<br/>不经 AMS 转发业务"| AT
```
:::

## 设计取舍

| 决策 | 备选方案 | 收益 | 代价 |
|---|---|---|---|
| started 与绑定分别记账 | 统一引用数 | 显式工作不跟某一客户端同生共死，连接独立退出 | stop 与 unbind 必须配对各自需求 |
| 系统账本、宿主对象分离 | 宿主自管全部 | 统一解析、多客户端和死亡裁决 | 派发异步，系统记录可领先客户端执行 |
| 广播按进程调度、ordered 另加等待 | 旧式全局双队列 | 可独立延迟和控制并发/冷启动 | unordered 不保证同时执行，仍有兼容依赖 |
| 部分 runtime 交付 assume delivered | 全等待回告 | 避免普通无结果通知持续占 active | delivered 早于回调，goAsync 不新增服务端等待 |
| stable / unstable 两种依赖 | 全强依赖或无依赖 | 表达能否面对原接口失效 | 强依赖可传播死亡，弱依赖要处理重获 |
| 有条件恢复、限制重复尝试 | 永不恢复或无限重启 | 短故障后满足剩余需求，控制失败风暴 | 不保证准时/必达，业务要持久化与幂等 |

## 流程一：Service 建立、交付与退出

### 三维语义

| 维度 | 建立 | 结束/回调 | 不是 |
|---|---|---|---|
| started | `startService` / `startForegroundService` | 新实例 onCreate，参数 onStartCommand；stopService/stopSelf 撤显式需求 | start 次数引用计数、永久后台运行 |
| bound | `bindService`；AUTO_CREATE 表达建立/保持需求 | onBind 发布接口、连接回调；unbind 撤本方连接 | 自动 onStartCommand、bind true 即接口可用 |
| foreground | `Service.startForeground`，通常叠加 started | 通知/类型/资格合规；stopForeground 撤前台状态 | 独立线程、Activity 前台、敏感资源自动授权 |

started、bound、foreground 三种状态可以叠加共存。stop 只清 started；清完之后只要还有 auto-create 连接，服务仍可保持。反过来，最后一条绑定解绑之后，就算 started 还在也不必销毁——两个方向都成立。`ActiveServices.isServiceNeededLocked` 判断「普通存在理由」时看的是 started 需求或 auto-create 连接，不只看 FGS 标志。另外，基线保留「纯 bound 服务前台化」的历史兼容，但拒绝未 started 的 shortService 前台化——这只是兼容，不作为推荐模型。

::: {.diagram caption="Service 请求汇合到宿主就绪；接口发布、启动参数与释放分别收尾"}
```mermaid
sequenceDiagram
    participant C as 客户端
    participant A as AMS / ActiveServices
    participant P as 宿主 ApplicationThread
    participant H as 主线程 H / Service
    alt 显式启动
        C->>A: startService / startForegroundService<br/>解析、检查、started + StartItem
    else 自动创建绑定
        C->>A: bindService(AUTO_CREATE)<br/>ConnectionRecord 入各连接表
    end
    A->>A: bringUpServiceLocked
    opt 宿主线程不可用
        A->>P: startProcessLocked 或等待已有启动<br/>服务进入 pending
        P->>A: attach / 完成应用绑定
        A->>A: finishAttachApplicationInner<br/>ActiveServices.attachApplicationLocked
    end
    A->>P: realStartServiceLocked<br/>scheduleCreateService
    P->>H: CREATE_SERVICE → 实例化 / attach / onCreate
    H->>A: serviceDoneExecuting（创建收尾）
    opt 绑定需求
        A->>P: scheduleBindService
        P->>H: onBind → IBinder
        H->>A: publishService
        A->>C: connected → onServiceConnected
    end
    opt 待启动参数
        A->>P: scheduleServiceArgs
        P->>H: onStartCommand(intent, flags, startId)
        H->>A: serviceDoneExecuting(startId, 返回值)
    end
    C->>A: unbind 撤连接 / stop 清 started
    A->>A: 剩余需求检查<br/>无需求才 bringDown
    A->>P: 按状态 scheduleUnbindService / scheduleStopService
    P->>H: onUnbind / onDestroy（宿主仍可用时）
    H->>A: 执行收尾回告
```
:::

对已存在的 Service 再 start，通常只是追加一份待交付参数；接口已发布时，新连接可以直接拿到，不必每次都重新 onBind。还有一点图中体现不出先后：绑定回调与启动参数没有全局排序保证——客户端的 onServiceConnected 和宿主的 onStartCommand 是跨进程各自执行的，不能假设谁一定先到。

| 步骤 | 符号定位 | 行为/边界 |
|---|---|---|
| S1 | `ContextImpl.startServiceCommon` / `bindServiceCommon` | 启动发请求；绑定先取得 LoadedApk 的 IServiceConnection dispatcher，回调由 Handler/executor 路由 |
| S2 | `ActiveServices.startServiceLocked` / `retrieveServiceLocked` | 解析/访问与后台检查，记录 started 和 StartItem；不把返回组件名当创建回调已执行 |
| S3 | `ActiveServices.bindServiceLocked` | 建 ConnectionRecord，加入 service、app binding、客户端与全局连接表；AUTO_CREATE 才表达自动保持需求 |
| S4 | `ActiveServices.bringUpServiceInnerLocked` | 活服务发参数；无可用宿主则创建/等待进程、进入 pending，用户停止/坏进程等可失败 |
| S5 | `ActivityManagerService.finishAttachApplicationInner` / `ActiveServices.attachApplicationLocked` | 应用绑定就绪后按进程匹配 pending，真正启动并重查等待期间需求是否消失 |
| S6 | `ActiveServices.realStartServiceLocked` / `ActivityThread.handleCreateService` | 系统关联宿主、派 scheduleCreateService；主线程工厂实例化、attach、onCreate、存入 mServices 并回告 |
| S7 | `ActiveServices.requestServiceBindingLocked` / `ActivityThread.handleBindService` | 按绑定状态派 bind/rebind；onBind 发布接口，onRebind 不重建服务 |
| S8 | `ActiveServices.publishServiceLocked` / `LoadedApk.ServiceDispatcher.doConnected` | 仅给匹配 Intent 的连接发布；dispatcher 装死亡观察、派连接回调，随后直接业务 IPC |
| S9 | `ActiveServices.sendServiceArgsLocked` / `ActivityThread.handleServiceArgs` / `ActiveServices.serviceDoneExecutingLocked` | 交 startId/参数，回告 onStartCommand 返回值，维护 delivered/pending 与死亡判断 |
| S10 | `ContextImpl.unbindService` / `ActiveServices.removeConnectionLocked` | 忘记 dispatcher、撤连接索引；某绑定 Intent 无客户端时派 onUnbind，检查最后 auto-create 需求 |
| S11 | `ActiveServices.stopServiceLocked` / `bringDownServiceIfNeededLocked` / `ActivityThread.handleStopService` | 清 started、查剩余需求；真正下线才发 stop，活宿主 onDestroy/清 Context/回告，死宿主不保证回调 |

原文：`ActivityThread.handleServiceArgs`，对应 S9。返回值来自这一次回调，不代表应用所有异步任务结束。

```java
int res;
if (!data.taskRemoved) {
    res = s.onStartCommand(data.args, data.flags, data.startId);
} else {
    s.onTaskRemoved(data.args);
    res = Service.START_TASK_REMOVED_COMPLETE;
}
```

### stop、unbind、销毁与宿主死亡

`Service.stopSelfResult(startId)` 走 stopServiceToken，靠比较 startId 编号，避免「旧工作的 stop 误停更新的显式请求」。但它不是并发工作计数器：编号只交代这一份请求，应用仍要自己确保更早的工作都已结束，不能因为最新任务先完成就把全部工作停掉。

正常 unbind 不会收到 onServiceDisconnected——后者是「意外失去接口」的通知。收到它时，`ServiceDispatcher.doDeath` 已把旧 Binder 撤掉；如果原来的连接需求还在，就可能等到服务重新发布接口。onBindingDied 则要求释放原绑定、按需求决定是否重绑；onNullBinding 表示 onBind 返回了 null，同样要释放。最后，onUnbind 返回 true 只影响「适用的后续 onRebind」会不会触发，保不住旧实例本身。

### START 返回值：条件恢复，不是复活咒语

宿主死亡时，`ActiveServices.killServicesLocked` 负责清掉宿主关联和绑定发布状态，并顺带检查哪些服务是恢复候选；`scheduleServiceRestartLocked` 把合格的 delivered StartItem 放回 pending、安排退避；真正 bring-up 的那一刻还会重新查一遍需求是否仍在。

| 返回值 | 执行回告后的账本 | 死亡后代表边界 |
|---|---|---|
| START_STICKY | 移除这份 delivered 参数、stopIfKilled=false | 显式需求仍在且允许恢复时可重建；无 pending 参数可生成 null Intent 回调，不保证原 Intent 重放 |
| START_NOT_STICKY | 移除参数；最后 startId 时 stopIfKilled=true | 无剩余 pending 时可撤显式需求；还有待交付参数、auto-create 绑定或新请求时，不能说永不重启 |
| START_REDELIVER_INTENT | 保留 delivered StartItem，更新执行计数 | 合格输入可回 pending 重交；stop(startId)、失败上限与绑定改变结果，不是 exactly-once |

原文：`ServiceRecord.canStopIfKilled`；这个条件不计算绑定，后续还要合并连接理由。

```java
boolean canStopIfKilled(boolean isStartCanceled) {
    if (isShortFgs()) { // Short-FGS should always stop if killed.
        return true;
    }
    return isStartRequested() && (stopIfKilled || isStartCanceled) && pendingStarts.isEmpty();
}
```

恢复候选也不是只由返回值决定：不允许 restart、用户主动停止、系统关闭、记录已失效、反复崩溃或参数交付到上限、显式 stop、需求消失——任何一条都会改变候选结果。shortService 另有专门的停止语义。还要分清死亡原因：普通回收、force-stop、用户停止与移除 Recents，是四种不同的「被杀」；挂在 Task 上的服务还额外受 stop-with-task/onTaskRemoved 路径约束。系统不会因为一种死亡就统一重建所有组件。

::: {.callout .danger}
恢复建立的是**新 Service 对象和合格需求/输入**，不恢复旧线程或业务进度。尤其 REDELIVER 可能重做「外部副作用已成功但回告未到」的输入，必须靠操作 ID、持久进度或幂等协议。
:::

### 后台与 FGS：多次检查，而非一个通行证

- 普通启动：`ActiveServices.startServiceLocked` 综合 app-start mode、后台限制、用户及临时允许名单做判断；被拒绝或被延迟，不总是同一种异常。
- 请求 FGS：`setFgsRestrictionLocked` 和 `isBgFgsRestrictionEnabled` 先区分兼容状态与实际配置，再判断这次能否后台启动；注意不能把源码里的默认配置当成设备实测值。
- 真正前台化：`setServiceForegroundInnerLocked`、`validateForegroundServiceType` 检查通知、类型与资格——startForegroundService 返回成功，不保证这一阶段也能过。
- 时间边界：`scheduleServiceForegroundTransitionTimeoutLocked` 给前台化限时；有时限的类型在 onTimeout 之后还有结束要求，具体数值与 ANR/crash 细节见进程专文。

**后台 FGS 启动资格、前台化资格、while-in-use 敏感资源能力，是三件分开的事。** BOOT_COMPLETED 也要过兼容/允许类型检查，不是任意 FGS 或后台 Activity 启动的通行豁免；资源权限详见权限文。本节只挑了代表性检查，不穷尽所有 FGS 类型预算与政策。

## 流程二：Provider 获取、发布、使用与释放

客户端经 ContentResolver 找 AMS：解析 authority、检查访问、建立依赖账目、确保宿主把接口发布出来。拿到 IContentProvider 之后，查询通常直接 client→provider，不再绕 AMS；同进程拿到本地实例时，连跨进程都不用。

::: {.diagram caption="Provider 获取可等待发布；查询直达接口，释放引用不等于销毁宿主"}
```mermaid
sequenceDiagram
    participant C as Resolver / ActivityThread
    participant A as AMS / ProviderHelper
    participant P as 宿主主线程
    participant T as IContentProvider / Transport
    C->>C: acquireExistingProvider<br/>authority + user / Binder 存活
    opt 无有效缓存
        C->>A: getContentProvider(stable / unstable)
        A->>A: 解析/访问检查<br/>Record + Connection
        A->>P: 无宿主：启动/绑定应用<br/>活宿主需安装：scheduleInstallProvider
        A-->>C: holder 可暂未有 provider<br/>客户端等待发布
        P->>P: installProvider<br/>实例化 → attachInfo → onCreate
        P->>A: publishContentProviders
        A->>A: authority 映射 / 关联宿主
        A-->>C: notifyContentProviderPublishStatus<br/>唤醒等待、安装接口缓存
    end
    C->>T: query / call 数据 IPC<br/>不是 AMS 代转
    T-->>C: 数据 / Cursor
    C->>C: Cursor.close / Client.close<br/>releaseProvider
    C->>A: refContentProvider / removeContentProvider
    Note over A,P: 普通引用可延迟撤连接<br/>不是 Provider 立即 onDestroy
```
:::

| 步骤 | 符号定位 | 行为/边界 |
|---|---|---|
| P1 | `ContentResolver.query` / `ContextImpl.ApplicationContentResolver.acquireUnstableProvider` | 代表 query 先取 unstable， acquisition 委派 ActivityThread |
| P2 | `ActivityThread.acquireExistingProvider` / `acquireProvider` | 查 authority/user 缓存和 Binder；失效才找 AMS。获取可等待，不一直持整个 map 锁跨调用 |
| P3 | `ContentProviderHelper.getContentProviderImpl` / `incProviderCountLocked` | 复用已发布记录或解析、建立 Record/Connection；记录 stable/unstable 依赖，进入访问检查 |
| P4 | `ContentProviderHelper.getContentProviderImpl` / `ActivityThread.handleInstallProvider` | 无宿主启动进程；活宿主需安装则 scheduleInstallProvider；launchingApp 表示发布等待 |
| P5 | `ActivityThread.installContentProviders` / `installProvider` / `ContentProvider.attachInfo` | 建本地对象、attachInfo 调 onCreate；普通 bindApplication 中先于 Application.onCreate |
| P6 | `ContentProviderHelper.publishContentProviders` / `ContentProviderRecord.onProviderPublishStatusLocked` | 核对发布者、保存 IContentProvider/authority、撤 launching，通知等待客户端 |
| P7 | `ActivityThread.acquireProvider` / `installProvider` | 等待通知或失败/超时，安装远程 holder、归并引用；不会无限等待成功 |
| P8 | `ContentResolver.query` / `ContentProviderClient.close` | 直接数据 IPC；query 的 Cursor wrapper 持 stable，Client 按获取类型释放 |
| P9 | `ActivityThread.releaseProvider` / `completeRemoveProvider` | 普通最后引用延迟清缓存/请求移除，再 acquisition 可取消尚未完成的移除 |
| P10 | `ContentProviderHelper.decProviderCountLocked` / `handleProviderRemoval` | 服务端普通撤连接也可延迟以减少 churn；归零撤连接/association，不销毁数据库对象 |

原文：`ContentProviderHelper.publishContentProviders`，对应 P6；发布只证明接口可获取。

```java
synchronized (dst) {
    dst.provider = src.provider;
    dst.setProcess(r);
    dst.notifyAll();
    dst.onProviderPublishStatusLocked(true);
}
```

### stable/unstable 与死亡传播

stable 表达「客户端依赖原 Provider 活着」；unstable 表达「能接受接口失效」——**这两个词都不表达数据一致性**。死亡传播的规则是：`removeDyingProviderLocked` 看到某客户端的连接带 stableCount、对方是非 persistent 进程、线程/pid 仍有效且不是 system_server，就可以让这个客户端随依赖一起死亡；纯 unstable 的客户端通常只是被通知失效、撤掉连接，不会被杀。处于等待发布、恢复中或特殊身份的客户端，另有各自的分支条件。

依赖是按连接聚合的：同一个客户端完全可能同时持有 stable 和 unstable 两种引用，不能因为某次调用用了 unstable，就断言它没有 stable 依赖。普通 `acquireContentProviderClient` 拿到的是 stable 引用；持 unstable client 的一方遇到死亡，要自己关闭旧 client、重新获取——旧对象不会被自动换成新的。

`ContentResolver.query` 里有一条代表性的「有限死亡重试」：先取 unstable，遇到 DeadObjectException 就通知死亡，再取 stable 重试查询；拿到返回的 Cursor 后一直持有 stable，直到 close。但这条分支只是 query 的行为，不能套到所有 Provider API，更不能拿来无条件重放写操作。

### 缓存、宿主死与客户端失联

客户端缓存侧：`ActivityThread.acquireExistingProvider` 先查 isBinderAlive；发现死了，`handleUnstableProviderDiedLocked` 清掉旧 Binder 的映射与引用，客户端再通知 AMS。但「存活检查通过」也不保证下一次 IPC 成功——进程完全可以在两次调用之间死掉。

`ProcessProviderRecord.onCleanupApplicationRecordLocked` 管的是两个方向的清理：宿主死亡时清掉它已发布的接口，再经 removeDyingProviderLocked 决定各个依赖者的命运；客户端死亡时则遍历它连过的 Provider，撤掉 provider 侧的连接与 association。分析时不能只讲宿主死、不讲 caller 失联——两个方向都有。

仍处 launching、有连接/handle 且允许恢复的路径，可以保留发布候选，但重试次数有限。普通「已发布后死亡」的 Provider 不按 START_STICKY 复活；之后的合法 acquisition 可以把它重新拉起、重新发布，但旧的 proxy、Cursor、Client 都不会原地恢复。关于引用：延迟释放只是减少反复获取的抖动，既不保存业务数据，也不能证明某次写入失败与否。

## 流程三：Android 16 广播投递与完成

### 实际默认与分类

先给结论：`ActivityManagerService.Injector.getBroadcastQueue` 直接建的就是 **BroadcastQueueImpl**；它的注释和代码都以 BroadcastProcessQueue、runnable/running 为中心。所以 Android 16 的默认实现是 Modern 的「按进程调度」设计——既不要套旧的全局 parallel/ordered 双队列模型，也不要把本版本的类名误写成 BroadcastQueueModernImpl。

| 分类轴 | 含义 | 边界 |
|---|---|---|
| 注册型/runtime | registerReceiver 建对象/filter/dispatcher 的进程关联 | 旧进程死后不能凭 manifest 冷建原注册对象，需重新注册 |
| manifest | 解析声明的接收组件，投递时建 Receiver | 筛选/政策允许才冷启动，不是全部隐式广播唤醒全部安装应用 |
| ordered | 等此前 receiver 进入终态、传结果/abort | 失败/跳过也可推进，等的不是所有业务异步任务 |
| unordered/parallel | 没有 ordered 逐站结果链 | 不代表全部并发；manifest 仍可等 finish，无结果 runtime 常提前完成 |

就算同进程内，投递也要受进程队列、active delivery、Handler/主线程的影响。`BroadcastRecord.calculateBlockedUntilBeyondCount` 计算 unordered 优先级时还带 LIMIT_PRIORITY_SCOPE 兼容检查；所以不要把 receiver priority 当成可靠的应用间业务排序协议。

::: {.diagram caption="Modern 按进程推进；注册型提前完成与实际等待 finish 分开"}
```mermaid
flowchart TB
    S["Context 发送广播"] --> B["BroadcastController.broadcastIntentLocked<br/>解析/筛选/政策"]
    B --> E["BroadcastQueueImpl.enqueueBroadcastLocked<br/>每进程 queue"]
    E --> R["updateRunnableList → updateRunningList"]
    R --> C{"目标进程可接活？"}
    C -->|"否：manifest"| L["scheduleReceiverColdLocked<br/>启动 → 应用绑定就绪"]
    C -->|"否：旧 runtime"| K["跳过旧注册交付"]
    C -->|"是"| W["scheduleReceiverWarmLocked<br/>dispatchReceivers"]
    L --> W
    W --> A{"isAssumedDelivered？"}
    A -->|"是"| D["调度成功即 delivered<br/>不等待回调/业务"]
    A -->|"否"| H["handleReceiver / ReceiverDispatcher<br/>onReceive 或 goAsync"]
    D -.->|"仍执行回调，但不阻塞调度"| H
    H --> F["PendingResult.finish<br/>非 assume 才 finishReceiver 回告"]
    F --> T["终态 / ordered 结果推进"]
    K --> T
```
:::

| 步骤 | 符号定位 | 行为/边界 |
|---|---|---|
| B1 | `BroadcastController.registerReceiverWithFeature` / `unregisterReceiver` | 建/撤 runtime 关联，不保证撤回已执行业务 |
| B2 | `BroadcastController.broadcastIntentLocked` / `BroadcastQueueImpl.enqueueBroadcastLocked` | 构造接收者/选项/结果与 BroadcastRecord，分配进程队列 |
| B3 | `BroadcastQueueImpl.updateRunnableList` / `updateRunningList` | 看可运行时间、状态和 running 名额，不是立即回调 |
| B4 | `BroadcastQueueImpl.scheduleReceiverColdLocked` / `onApplicationAttachedLocked` | 旧 runtime 跳过；合格 manifest 可冷启，应用就绪再接回 |
| B5 | `BroadcastQueueImpl.dispatchReceivers` / `BroadcastRecord.isAssumedDelivered` | 发 scheduleReceiver/RegisteredReceiver；assume 成功即 delivered，其余等 finish |
| B6 | `ActivityThread.handleReceiver` / `LoadedApk.ReceiverDispatcher.Args.getRunnable` | manifest 建实例，runtime 走已注册对象与 Handler；默认 pending 仍在就收尾 |
| B7 | `BroadcastReceiver.goAsync` / `PendingResult.sendFinished` | goAsync 取走 pending 并转移 finish 责任；非 assume 才回告系统 |
| B8 | `BroadcastQueueImpl.finishReceiverLocked` | 保存 ordered 结果，先终结当前 delivery，再处理 abort 并推进后续 |

原文：`BroadcastRecord.isAssumedDelivered`。条件不是所有 unordered，而是 runtime + 非 ordered + 无 resultTo。

```java
boolean isAssumedDelivered(int index) {
    return (receivers.get(index) instanceof BroadcastFilter) && !ordered
            && (resultTo == null);
}
```

### goAsync、业务异步与进程死

goAsync 做的事是：取出 mPendingResult 并把它置空，此后回调返回时框架不再替它调 finish——收尾责任转移到应用，且必须恰好收尾一次。非 assume 的交付，系统会等 finish；但 `deliveryTimeoutLocked` 也可以把交付标为 DELIVERY_TIMEOUT、让它退出 running 并释放服务端调度位置，不会无限占位。要注意：系统超时不会替应用设置 PendingResult 的本地 mFinished；只要进程还活着、异步处理结束了，应用就仍要收尾一次，而且不能靠 goAsync 延长广播期限。反过来，finish 两次也是状态错误。manifest 的 PendingResult.finish 对 QueuedWork 有协调，但不追踪所有 Executor/协程/网络任务。ordered 结果须在 finish 前准备。

assume 路径连这层等待都没有：sendFinished 不回告 AMS；在这条路径上 goAsync 不能新建服务端等待，更不能无限延长执行。而即便走非 assume，finish 收尾的也只是「这份有限的接收处理」，不证明后续业务任务已经完成。

| 故障点 | 真实处理 | 不是 |
|---|---|---|
| 宿主清理时有 active 交付 | `onApplicationCleanupLocked` 标失败、退出 running | 自动恢复执行中业务 |
| 死进程的 pending runtime | 清理跳过旧 BroadcastFilter | 重新构造旧 callback |
| 队列还有 pending manifest | 按 pending/skip policy 继续候选调度 | 持久消息队列、必达 |
| 下行 manifest Binder 发送失败 | `dispatchReceivers` 可抛 BroadcastRetryException，`finishOrReEnqueueActiveBroadcast` 有限重入队 | 所有 process death 都 retry，或证明对方未执行 |
| 冷启动等待失效/再次失败 | `clearInvalidPendingColdStart` 等检查已重入队；再次失败终结 | 无限重投、exactly-once |

发送失败的处理是 `finishOrReEnqueueActiveBroadcast`：它检查 wasActiveBroadcastReEnqueued，避免对同一份广播重复重试；注意「一般 active death」与「发送失败 retry」是两个不同的边界。最后还是那句结论：业务副作用仍要靠操作 ID、幂等或持久调度来保护，delivered 状态不能充当数据库提交的证据。

## 与 Activity 配置/保存恢复的桥接

配置变化时，`ActivityThread.handleRelaunchActivityInner` 重建的只是 Activity 本身。`collectComponentCallbacks` 会汇集现存的 Application、Service 与本地 Provider 等对象，由 `ConfigurationController.performConfigurationChanged` 给它们派 onConfigurationChanged——这是通知还活着的对象，不是给全部组件重新走一遍 onCreate。

Activity 的 saved state 只是一份「适量的 UI 恢复输入」，它既不是 Service 队列，也不是 Provider 数据快照。进程死后，Task/Activity 历史可按条件保留、需要时再重建；但其中的各组件分别执行上文各自的恢复规则，不会一起重建。用户回到 Recents 这件事，也不证明某个 Service 已恢复或某条广播已完成。

还有个易踩的点：如果绑定由 Activity 的 onStart/onStop 持有，配置 relaunch 会引起解绑/重绑；这段间隙里纯 bound 服务要不要销毁，取决于其他需求与时序。可以给绑定挑一个更稳定的 owner，但任何 owner 都必须有真正的结束点——拿 Application Context 或静态字段持有，只是把泄漏包装成「恢复」，ViewModel 也保不住进程死亡后的服务对象。

## 生命周期、线程与性能

| 工作 | 线程/周期 | 排查原则 |
|---|---|---|
| Service 创建/启动/绑定/销毁 | ApplicationThread 接收后转 H，普通生命周期在主线程 | Service 不自动是工作线程，慢回调会串 UI/组件 |
| Service 业务 IPC | 远程进 Binder 线程，同进程可直调 | 不自动串到生命周期线程；共享状态同步，避免持锁跨 IPC |
| manifest/runtime Receiver | 前者主线程；后者注册 Handler，默认通常主线程 | 注册所在线程不等于回调线程，goAsync 不托管长任务 |
| Provider | 安装/onCreate 主线程；远程数据调用经 Transport/Binder，本地另论 | 初始化拖冷启动，查询并发安全由具体实现负责 |
| 系统账本/清理 | Binder、Handler 等入口及对应锁 | 不是单线程全包；连接、引用、注册各有 owner |

排查耗时请按段拆开看：解析/政策、宿主启动、初始化/发布、回调排队、业务本身、收尾。数据 IPC 不经 AMS 代转，慢查询不能笼统归因到 AMS。普通 Provider 在客户端和服务端都有延迟释放优化，close 之后短时间内还看到连接，不能直接定性为泄漏；no-release/persistent/flags 又各有例外。OOM 数值与 ANR 定时器不在此展开。

# Phase 4：应用与适用场景

## API 速查

| API | 用途 | 配对/边界 |
|---|---|---|
| startService / startForegroundService | 建 started 需求 | FGS 请求后仍要合规 startForeground |
| stopService / stopSelf / stopSelfResult | 撤 started | 不代替 unbind，也不计算所有并发工作 |
| bindService / unbindService | 建/撤连接 | true 不等于接口就绪；false 后也清 dispatcher |
| startForeground / stopForeground | 建/撤前台状态 | stopForeground 不自动 stopSelf |
| registerReceiver / unregisterReceiver | 动态监听 | owner 配对，exported/权限见权限文 |
| sendBroadcast / sendOrderedBroadcast | 事件与结果链 | 不作为可靠长任务队列 |
| goAsync / PendingResult.finish | 转移有限处理收尾 | finally/拒绝/取消均收尾一次 |
| ContentResolver.query / Cursor.close | 查询与结果退出 | Cursor 可持 stable，及时 close |
| acquireContentProviderClient / acquireUnstableContentProviderClient / close | 显式接口 owner | 依赖类型不同，旧 Client 不原地恢复 |

## 示例一：连接 owner 与释放

Kotlin，省略 import；传明确组件 Intent，主线程 open/close，可在 Activity onStart/onStop 配对。对应 S1/S8/S10。binding died 不无条件循环重绑，由需求方另行决定。

```kotlin
class BoundSession(private val context: Context, private val intent: Intent) {
    private var registered = false
    var remote: IBinder? = null
        private set
    private val connection = object : ServiceConnection {
        override fun onServiceConnected(n: ComponentName, b: IBinder) { remote = b }
        override fun onServiceDisconnected(n: ComponentName) { remote = null }
        override fun onBindingDied(n: ComponentName) { close() }
        override fun onNullBinding(n: ComponentName) { close() }
    }
    fun open(): Boolean {
        check(!registered)
        val ok = context.bindService(intent, connection, Context.BIND_AUTO_CREATE)
        registered = true // 返回 false 也释放本次 dispatcher。
        if (!ok) close()
        return ok
    }
    fun close() {
        remote = null
        if (registered) {
            registered = false
            context.unbindService(connection)
        }
    }
}
```

bindService 抛出的异常由调用方自己处理，不能当成「已成功注册」。业务接口要等连接回调之后才能用，而且用着用着接口仍可能死亡；正常 close 之后不必再等一次额外的 disconnected。

## 示例二：goAsync 的拒绝与 finally

短工作示例，省略 import；有界 executor，复制所需值，不持 Activity。对应 B6/B7；正确 finish 不把 assume 交付变成等待业务契约。

```kotlin
class EventReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        val pending = goAsync() ?: return
        val action = intent.action
        try {
            executor.execute {
                try {
                    Log.i("EventReceiver", "short event: $action")
                } finally {
                    pending.finish()
                }
            }
        } catch (rejected: RejectedExecutionException) {
            pending.finish()
            Log.w("EventReceiver", "event queue full", rejected)
        }
    }
    companion object {
        private val executor = ThreadPoolExecutor(1, 1, 0L, TimeUnit.MILLISECONDS,
            ArrayBlockingQueue<Runnable>(8))
    }
}
```

真正的长工作要把输入保存下来、交给合适的调度器——把线程池换成「无限大的」不等于安全。另外进程直接退出时 finally 不保证执行，所以业务恢复不能依赖回调里的收尾代码。

## 三个已核实的真实使用者

| 调用方 | 实际流程 | 说明与边界 |
|---|---|---|
| `JobServiceContext.executeRunnableJob` | 按作业组件 bindServiceAsUser；onServiceConnected 转 IJobService 并推进 bound；closeAndCleanupJobLocked 释放 wakelock/unbind/清状态 | 真实 bound Service 执行端；作业 reschedule 在 JobScheduler 自己的账本，不靠 START_STICKY |
| `SettingsProvider.onCreate` / `registerBroadcastReceivers` | 初始化 HandlerThread/Registry，post 注册 USER_ADDED/REMOVED runtime receiver；onReceive 锁内建/撤设置状态 | 真实 Provider 内动态监听，不造 manifest 冷启链；发布与 post 注册不原子，注册线程不决定默认回调线程 |
| `Settings.NameValueCache.getStringForUser` / 内部 `ContentProviderHolder.getProvider` | 值缓存未命中获取 Provider，优先 IContentProvider.call，再 query fallback；实现到 SettingsProvider.call/query | 高频数据不每次找 AMS、不每次走 Resolver.query；generation 值缓存、接口缓存、引用缓存不同，不能套 query 的重试到所有读取 |

对应文件见文末知识地图。三个例子里第三条是框架自己的门面用法，不推荐普通应用照抄「永久手动持有 stable client」；JobScheduler 的配额与调度算法也不在本篇范围。

## 不适用与替代

| 需求 | 不合适的硬做方式 | 替代 |
|---|---|---|
| 可延迟、跨死亡批量工作 | sticky/goAsync 当持久队列 | JobScheduler 或适当 WorkManager，输入/进度另持久化；库实现未核 |
| 用户可感知持续即时任务 | 随页面绑定/广播托管长任务 | 满足资格/类型的 FGS；可调度同步先评估作业 |
| 页面期的小交互 | 反复 start/stop 混入持续需求 | 生命周期明确的 bind；无跨进程需要用本地仓库 |
| 可靠事务命令 | 广播 delivered 当提交确认 | 受控 IPC + 操作 ID/幂等/持久确认，Binder 也可能丢回复 |
| 保存 UI 状态 | Service/Provider 替代 saved state | UI 小状态保存恢复，业务事实放持久仓库 |

## 常见坑与只读排障

| 现象 | 对应边界 | 应对 |
|---|---|---|
| start 成功无 onCreate | S4/S5 pending/绑定等待，或已有实例只交参数 | 分请求、宿主就绪、创建回调，不以 ComponentName 为执行证据 |
| stop 后服务还活 | auto-create 需求或延迟停止 | 分查 startRequested 与连接，不重复 stop 代替 unbind |
| bind true 接口为空 | 尚未发布、null binding 或死亡 | 等回调、处理失效，每条路径有释放 owner |
| NOT_STICKY 又启动 | pending、绑定或新请求 | 分显式理由消失与所有需求消失 |
| FGS 拒绝/未前台化 | 启动、类型、通知、资源资格不同检查 | 按拒绝位置找闸门，权限转权限文 |
| delivered 早于业务日志 | assume 或额外业务异步 | 另设业务完成 ID，不用调度统计宣告完成 |
| 后续广播暂时卡住 | 非 assume 在超时前等待 finish／回调排队 | 查 active、delivery timeout 与客户端收尾；系统超时不代替 finally/拒绝/取消时完成一次 finish |
| 重启监听消失 | runtime 注册属于旧进程 | 新进程按 owner 重新注册 |
| Provider null/发布等待失败 | 解析、访问、用户/宿主或安装发布失败 | 区分接口未得与业务数据为空 |
| Provider 死带走 caller | 聚合 stable 依赖 | 查连接与客户端类型，恢复场景评估 unstable |
| close 后短暂还有连接 | 延迟移除/新 acquisition 或真泄漏 | 对 owner、引用与时间线，别凭一帧 dump 定性 |

只读排查用 `dumpsys activity services`、`dumpsys activity broadcasts`、`dumpsys activity providers`，按组件/authority、user、宿主 pid、startId、连接与终态，把现象对成时间线。本篇不执行 kill、force-stop 或压力实验；做验证时，也记得先区分各类死亡原因再下结论。

# Phase 5：苏格拉底检验

**Q1 [概念澄清/L1]：started、bound、foreground 互斥吗？started + bound 的服务 stop 后怎样？**

<details>
<summary>参考思路</summary>

不互斥。stopServiceLocked 只清 started；isServiceNeededLocked 接着还查 auto-create 连接，只要尚有需求就不销毁。stopForeground 又只撤前台状态，既不代替 stop、也不代替 unbind。

</details>

**Q2 [假设探查/L2]：所有 delivered 都证明 onReceive 已结束吗？**

<details>
<summary>参考思路</summary>

不成立。走 isAssumedDelivered 的路径（runtime 接收者、非 ordered、无 resultTo）在调度成功那一刻就终结了；其它路径虽然等 finish，但等到了 finish 也同样不证明额外的业务异步任务已结束。

</details>

**Q3 [因果追问/L3]：去掉 ConnectionRecord，只记是否 started，会怎样？**

<details>
<summary>参考思路</summary>

账本先塌：S3 存不了客户端与 flags；S8 的 publishServiceLocked 没法按连接匹配发布；S10 的 removeConnectionLocked 没法独立撤某一条需求。isServiceNeededLocked 也表达不出「纯 bound 的 auto-create 理由」，结果要么过早销毁、要么该结束时结束不了。就算把所有 bind 都改成 start，连接回调与 owner 这两样也补不回来。

</details>

**Q4 [边界测试/L4]：unstable 能保证自己不死、数据操作总成功吗？**

<details>
<summary>参考思路</summary>

不能。同一进程可能还挂着别的 stable 依赖，自身也受进程管理约束。旧接口失效必须重新获取；解析、访问、发布每一步都可能失败。query 的有限重试不是对所有 API 的保证，写操作更要自己判断副作用是否已经完成。

</details>

**Q5 [关联迁移/L5]：Activity relaunch 与 Service 恢复都有 onCreate，为什么不统一「应用重建」？**

<details>
<summary>参考思路</summary>

Activity 可以在活进程里按历史/token/saved state 重建；而此时普通 Service 通常只是收到「现存对象」的配置通知，或者因 owner 解绑而需求变化。宿主死后的恢复又是另一套：Service 按 StartItem/连接恢复，Provider 重新发布，runtime receiver 重新注册。也就是说：它们共用进程原语，但不共用恢复账本。

</details>

## 思想实验：副作用完成，回告未到

服务处理操作 X，外部变更已提交但执行回告未到，宿主死亡；返回策略为 REDELIVER，同宿主 manifest receiver 也在执行中。两份业务都必须重做吗？

<details>
<summary>参考推演</summary>

分两份看。Service 侧：合格的 delivered 输入可能重交，但系统不知道外部提交结果，操作 X 要靠业务去重或查询持久确认；恢复本身也可能被限制。广播侧：active death 在 onApplicationCleanupLocked 被标失败，不能套用 Service 的重交；manifest 下行发送失败的「有限重入队」又是另一个边界。结论：系统「允许再次交付输入」和业务「允许再次施加副作用」必须分开判断。

</details>

**Q6 [反向论证/L6]：所有服务 sticky、广播 ordered + goAsync、Provider stable 就可靠了吗？**

<details>
<summary>综合思路</summary>

不能。sticky 只改变一部分账本，恢复仍要看需求、用户与失败情况，内存本身不持久。ordered 等的是交付终态，不提供必达；goAsync 漏收尾只会在超时前占位，而系统超时不等于客户端已 finish，更不会托管所有异步业务。stable 表达的是依赖关系，可能传播死亡，而不是保护数据。可靠性需要三层同时成立：系统允许建立/恢复、应用正确拥有/释放、业务持久化/幂等——组件选项替代不了后两层。

</details>

# Phase 6：知识地图

## 一句话总结

> 三类组件共享进程启动原语，但继续运行需求、事件交付、接口依赖各有契约，不存在万能恢复算法。

## 三个核心要点

1. **对象/需求/前台分开**：stop、unbind、stopForeground 各撤一类关系。
2. **交付/回调/业务分开**：Modern runtime 可提前完成，发布与执行回告也不是业务全部完成。
3. **恢复/重做副作用分开**：剩余需求与政策决定候选，持久化和幂等由业务负责。

## 延伸与实践

- [应用启动](study/04_Android_应用启动全流程.html)与[Task 管理](study/07_Android_WMS_Task_管理机制.html)：进程 attach、Provider 初始化顺序、Activity/历史/Task 的重建单位。
- [权限架构](android-permission-security-architecture.html)与[Binder 并发](android-binder-ipc-concurrency.html)：接口资格、URI、身份、生命周期命令与业务线程。
- [进程/OOM/ANR](android-process-memory-anr-watchdog.html)：组件依赖撤销后的调度与超时细节；[系统启动与服务生命周期](android-boot-system-service-lifecycle.html)区分系统服务与应用 Service。
- 动手顺序：先只读记录 start/bind/stop/unbind、广播 finish、Provider acquire/close，按符号把账本标注出来；拿到授权测试环境后，再分别验证 relaunch、回收、force-stop、用户停止——不要把它们统称「杀应用」。

# 源码路径参考

路径为 AOSP 标准相对路径；同目录文件用完整前缀所在行确定。

| 主题 | 文件 | 入口 |
|---|---|---|
| 协调/队列选择 | `frameworks/base/services/core/java/com/android/server/am/ActivityManagerService.java` | finishAttachApplicationInner、Injector.getBroadcastQueue |
| Service 主链 | `frameworks/base/services/core/java/com/android/server/am/ActiveServices.java` | startServiceLocked、bindServiceLocked、removeConnectionLocked、scheduleServiceRestartLocked、killServicesLocked |
| 需求/连接 | `frameworks/base/services/core/java/com/android/server/am/ServiceRecord.java`；同目录 `ConnectionRecord.java`、`IntentBindRecord.java`、`AppBindRecord.java` | canStopIfKilled、hasAutoCreateConnections、绑定图 |
| 广播入口/策略 | `frameworks/base/services/core/java/com/android/server/am/BroadcastController.java`；同目录 `BroadcastSkipPolicy.java` | registerReceiverWithFeature、broadcastIntentLocked、shouldSkipMessage |
| Modern 调度/状态 | `frameworks/base/services/core/java/com/android/server/am/BroadcastQueueImpl.java`；同目录 `BroadcastProcessQueue.java`、`BroadcastRecord.java`、`BroadcastFilter.java` | dispatchReceivers、finishReceiverLocked、onApplicationCleanupLocked、isAssumedDelivered |
| Provider 主链 | `frameworks/base/services/core/java/com/android/server/am/ContentProviderHelper.java`；同目录 `ContentProviderRecord.java`、`ContentProviderConnection.java`、`ProcessProviderRecord.java` | getContentProviderImpl、publishContentProviders、removeDyingProviderLocked、双向清理 |
| 客户端对象/路由 | `frameworks/base/core/java/android/app/ActivityThread.java`；同目录 `ContextImpl.java`、`LoadedApk.java`、`ConfigurationController.java` | handleCreateService、handleReceiver、acquireProvider、completeRemoveProvider、配置通知 |
| API 契约 | `frameworks/base/core/java/android/app/Service.java`；`frameworks/base/core/java/android/content/BroadcastReceiver.java`、`ContentResolver.java`、`ContentProviderClient.java`、`ContentProvider.java` | stopSelfResult、goAsync、sendFinished、query、close、attachInfo |
| 真实作业使用者 | `frameworks/base/apex/jobscheduler/service/java/com/android/server/job/JobServiceContext.java` | executeRunnableJob、onServiceConnected、closeAndCleanupJobLocked |
| 真实设置调用/监听 | `frameworks/base/core/java/android/provider/Settings.java`；`frameworks/base/packages/SettingsProvider/src/com/android/providers/settings/SettingsProvider.java` | NameValueCache.getStringForUser、内部 holder.getProvider；onCreate/registerBroadcastReceivers/call/query |

## 核验范围与未核项

已核：Android 16 的 Service 建立/退出/恢复候选、BroadcastQueueImpl 默认及交付/死亡/有限 retry、Provider 获取/发布/引用/双向死亡清理，表中三个真实调用者。

未核：设备 flags/DeviceConfig 与厂商后台策略、全部 FGS 类型预算/豁免、实机死亡原因与时序、完整 OOM/ANR 算法、所有 mutation 重试、WorkManager 库实现。源码存在分支不代表本次设备必走；未核项不补成确定结论。

## 变更记录

| 日期 | 版本 | 说明 |
|---|---|---|
| 2026-11-17 | v1.0 | 初稿：三类组件建立/退出/条件恢复，Modern 广播完成边界，配置/Activity 桥接、三个真实使用者与 Phase 1—6 闭环。 |
| 2026-11-27 | v1.1 | 可读性改写：阅读边界、从零重建、Service 退出/恢复、Provider 死亡传播、广播完成边界、Activity 桥接、示例说明与苏格拉底参考思路等叙述段拆短句、补主语；所有类名/方法名/条件/结论与「未核」限定保持原样 |
