---
title: "Android DMS 多屏与用户/乘员映射：显示生命周期、输入归属与 AAOS"
date: "2026-11-27"
version: "v1.1"
status: "评审中"
author: "我"
summary: "从输出设备到逻辑显示、窗口与输入，再到用户可见性和 AAOS 乘员分配，建立分层的多屏归属模型。"
---

::: {.callout .info}
源码基线：**Android 16**。路径采用 AOSP 标准相对路径，定位使用真实的 `类名.方法名`，不依赖行号。已核显示生命周期、用户/乘员分配释放两条主链，以及两项 AAOS 基础资源配置。

**边界**：未读取目标车辆的运行属性、有效资源覆盖、输入设备拓扑和功能开关，不宣称车型已开启多用户多屏。车机 ROM 扩展单独说明。跨显示 IME 仅标架构归属；完整 CarAudio/VHAL 另文讨论。
:::

# 第一性原理拆解：为什么不能只增加一个屏号

## 一句话定义

> DMS 建立输出设备到逻辑显示的关系，WMS/ATMS 在显示上组织窗口与任务，输入系统选择操作目标，用户与 AAOS 乘员服务决定谁能使用、显示代表哪个车内位置。

**有输出、有窗口、有输入、有用户授权，是分别需要成立的条件**，不是同一张表的四个字段。

## 痛点与不用它的代价

| 痛点 | 单屏直觉的错误 | 必须补上的关系 |
|---|---|---|
| 显示热插拔或禁用 | 保存编号就认为屏一直可用 | 设备存在性、逻辑显示有效性/可用性 |
| 后排有画面，遥控器操作前排 | 输出在哪里，输入就自动去哪里 | 设备关联、事件显示、窗口/焦点 |
| 驾驶员和乘客同时使用 | current user 代表全部屏 | 用户运行、可见性与显示分配 |
| 同进程界面跨屏 | application Context 代表每个窗口 | 显示资源、任务边界和 Insets |
| 虚拟显示或任务搬屏 | 创建/reparent 成功就有授权 | 查询权、启动权、跨用户权限 |

替代方案是业务自建“屏—用户—设备”表、搬 Surface、转发按键并手动刷新资源。代价是重复系统状态机，还容易绕过任务层级、输入坐标和 UID 隔离；自建表不能替代这些约束。

## 五个基本事实

1. **输出不天然代表一个人。** 一个人可以看多个显示，一个面板也可能有多个逻辑输出。
2. **画面到达不等于操作到达。** 面板与触摸、键盘、遥控器的连接可以不同。
3. **数字相同不构成关联。** 端口、显示、用户、乘员区域、座位各有命名空间。
4. **界面环境随位置变化。** 密度、旋转、任务边界和系统栏影响布局。
5. **共享机器仍需隔离。** 用户数据不能因同机共享；应用的可读输出不能任意容纳第三方界面。

## 从零重建

第一步先管理实际输出。adapter 报告设备能力和变化，由此形成 `DisplayDevice`。为什么要单独一层？如果让每个上层都直接去问硬件，各自拿到的状态就会不一致。

第二步建立上层的显示空间。设备模式不等于应用可用的布局空间：旋转、镜像、设备状态布局都可能改变这层关系。所以中间放 `LogicalDisplay` 和 mapper，由它们向客户端提供 `DisplayInfo`。

第三步组织界面。WMS 在逻辑显示之上建立 `DisplayContent`，它下面的 `TaskDisplayArea` 承载任务。这样分工之后，显示管理不必理解所有 Activity，窗口管理也不必直连硬件。

第四步独立计算输入。DMS 提供 viewport，设备关联和事件选屏决定操作目标，WMS 提供窗口与焦点。这三环少掉任何一环，画面正确也可能操作出错。

最后绑定使用者和位置。Android 负责用户的启动、解锁、可见性，AAOS 的 occupant zone 表达车内区域。用户停止时可以释放显示关系而不必拔掉面板；反过来，屏幕移除也不等于删除用户。

::: {.callout .ok}
多屏排查先问哪条关系出错：设备→显示、显示→窗口、输入→显示，还是用户/乘员→显示。不要先把几个编号写成等号。
:::

# 费曼讲解：把车内多屏想成多人影院

## 生活类比及局限

投影机像输出设备，放映厅像逻辑显示，影片安排像窗口/任务，遥控器像输入设备，观众账号像 user，影院按用途划分的区域像 occupant zone。管理员分别确认投影机工作、影片在正确厅、遥控器控制正确厅、账号允许进入。搬影片只完成其中一部分。

::: {.callout .warn}
类比局限：逻辑显示不是固定房间，镜像可能复用内容，虚拟显示可能没有观众；一个进程可同时服务多屏，用户还可以有 profile。影院不能解释 Surface 合成、输入坐标和 UID 权限，不能用类比替代源码。
:::

## 通俗对话

“屏亮了为什么按键没反应？”——先确认设备被识别、关联对屏，再看事件与焦点；灯亮只证明输出。

“建了乘客账号为什么没有界面？”——账号存在、运行、解锁、在指定屏可见是不同状态。

“任务移过去就属于乘客吗？”——移动位置不改变 user/UID，资源与窗口配置还要更新。

“虚拟显示能当后排屏吗？”——可以提供输出，但私有/非可信、目标 Activity 和车辆配置分别有边界。

## 难点标记

- **移除有多种含义**：应用可见显示 removed 不总等于物理设备 disconnected。
- **一个 current user 不等于只有一个 visible user**：能力允许时后台 full user 可在分配屏上可见。
- **异步回调不是全局事务**：显示、viewport、STARTING、VISIBLE 各走自己的路径，接收方要查询与协调状态。

# 架构设计：对象、编号与职责

## 显示对象角色

| 对象 | 职责与关键符号 | 不能混成什么 |
|---|---|---|
| `DisplayDevice` / `DisplayDeviceInfo` | adapter 的服务端输出设备及设备能力；`getDisplayDeviceInfoLocked`、`populateViewportLocked` | 不是客户端 Context 或用户 |
| `DisplayDeviceRepository` | 收集设备新增/更新/删除；`handleDisplayDeviceAdded`、`handleDisplayDeviceChanged`、`handleDisplayDeviceRemoved` | 不管理 Activity |
| `LogicalDisplay` | 上层显示空间、主要设备与显示信息；`updateLocked`、`configureDisplayLocked` | 不天然绑定 user |
| `LogicalDisplayMapper` | 设备状态布局、逻辑显示和有效性事件；`createNewLogicalDisplayLocked`、`updateLogicalDisplaysLocked` | 不是输入配置表 |
| `DisplayInfo` | DMS 信息快照，逻辑尺寸/density/flags/owner/modes；`hasAccess` | 不是窗口 Insets 或 occupant zone |
| `Display` | 客户端显示句柄；`getDisplayId`、`hasAccess` | 不是永久有效硬件句柄 |
| `Display.Mode` | 输出像素与时序模式；`getModeId`、`getPhysicalWidth`、`getPhysicalHeight` | modeId 非全车通用，模式尺寸非窗口尺寸 |
| `VirtualDisplay` | 客户端虚拟输出控制句柄；`resize`、`setSurface`、`release` | 非 DisplayDevice 的客户端继承类，不自动拥有触摸输入 |

注意服务端才有的“真身”：虚拟输出设备是 `VirtualDisplayAdapter.VirtualDisplayDevice`，本地输出由 `LocalDisplayAdapter.LocalDisplayDevice` 表示。两者进入同一套设备/逻辑显示体系，但创建、权限和持有期各不相同。同样，设备模式、逻辑显示尺寸、Activity 窗口边界三者也不能互换。

## 编号边界

| 编号/身份 | 所属体系与用途 | 必须避免的等式 |
|---|---|---|
| physical display ID | 底层物理输出，adapter 热插拔使用 | physical ID = displayId |
| physical port | 物理显示地址端口，配置/输入关联匹配 | port = displayId |
| display unique ID | 设备/显示身份字符串，稳定性依来源 | unique ID 永久不变 |
| logical displayId | DMS 上层显示整数标识，启动/事件目标 | displayId = userId |
| userId / UID | 用户范围 / 进程安全身份 | 搬屏 = 换 UID |
| occupant zoneId | AAOS 区域配置编号 | zoneId = displayId |
| seat area ID | `VehicleAreaSeat` 座位区域值 | seat = zoneId |
| audio zoneId | 独立音频区域，显式关联 occupant | audio zone = occupant zone |

`DISPLAY_TYPE_MAIN` 是区域内显示用途，不是 displayId；多个 zone 可以各有 MAIN。

::: {.diagram caption="显示、窗口、输入和用户形成不同关系"}
```mermaid
flowchart TD
    A[Local / Virtual DisplayAdapter] --> R[DisplayDeviceRepository]
    R --> M[LogicalDisplayMapper]
    M --> D[DMS：LogicalDisplay / DisplayInfo]
    D -->|显示事件| W[RootWindowContainer / DisplayContent]
    W --> T[TaskDisplayArea / Task / Activity]
    D -->|DisplayViewport| I[InputManagerService / InputReader]
    W -->|输入窗口信息| X[InputDispatcher]
    I -->|目标与坐标| X
    U[UserController / UserManagerService<br/>UserVisibilityMediator] -->|显示可见性检查| W
    C[CarOccupantZoneService<br/>zone-display-user] --> H[Car helper / Launch modifier]
    H -->|启动选屏| W
    CU[CarUserService] -->|启动 / 停止| U
    U -->|经 helper 通知| CU
    CU -->|分配 / 释放| C
    CI[CarInputService] -->|seat + type 查询| C
    CI -->|设定事件显示后注入| I
```
:::

DMS 不直接创建 DisplayContent；UserManager 不创建窗口；也不是所有 Linux 输入都先经过 CarInputService。

## 职责与取舍

| 组件 | 主责任与真实入口 |
|---|---|
| DMS | 显示访问/事件、虚拟输出和 viewport；`createVirtualDisplayInternal`、`configureDisplayLocked` |
| WMS/ATMS | 显示容器、任务/窗口配置与拆除；`RootWindowContainer.onDisplayAdded`、`DisplayContent.remove` |
| InputReader/Dispatcher | 设备/坐标选择与窗口投递；`InputDevice.configureInternal`、`TouchInputMapper.findViewport` |
| UserController | 用户启动、停止、切换、解锁；`startUserVisibleOnDisplay`、`startUserNoChecks` |
| UMS/mediator | 用户信息与显示可见性；`assignUserToDisplayOnStart`、`isUserVisible` |
| CarOccupantZoneService | 区域、活动显示与用户关系；`init`、`handleActiveDisplaysLocked`、`assignVisibleUserToOccupantZone` |
| CarUserService | AAOS 用户请求与回调协调；`startUser`、`onUserLifecycleEvent`、`assignVisibleUserToZone` |
| CarInputService | 带 seat/type 的汽车事件选屏；`onKeyEvent`、`onMotionEvent`、`getDisplayIdForSeat` |
| CarServiceHelperService | system_server 与 CarService 的用户事件/启动策略桥接 |

| 决策 | 备选 | 价值 | 代价 |
|---|---|---|---|
| 设备/逻辑显示分离 | 硬件与上层永远一对一 | 容纳布局、镜像、启用状态 | 数量和编号不能直接推导 |
| DMS/WMS 分工 | 显示服务包办任务 | 分离输出和界面复杂度 | 通知/traversal 异步 |
| 运行/可见性分离 | 启动用户都可见 | 后台服务与指定屏可见用户并存 | 回调先后需协调 |
| 配置使用 port/unique ID | 硬编码逻辑 ID | 接近设备身份 | 仍需核有效配置 |
| 输入关联独立 | inputTypes 自动绑定设备 | 区分能力、硬件关联、事件选屏 | 两条输入路径分别取证 |
| 访问/启动/镜像分别检查 | 创建成功就任意使用 | 防内容泄露和越权 | 必须沿真实权限链判断 |

# 实现流程一：显示生命周期贯穿窗口与输入

## 建立与更新

::: {.diagram caption="显示通知和输入 viewport 通过不同路径生效"}
```mermaid
sequenceDiagram
    participant A as LocalDisplayAdapter
    participant R as Repository / Mapper
    participant D as DMS
    participant W as RootWindowContainer / WMS
    participant I as InputManagerService
    A->>A: onHotplug → tryConnectDisplayLocked
    A->>R: DISPLAY_DEVICE_EVENT_ADDED
    R->>R: 创建逻辑显示、布局与信息更新
    R->>D: onLogicalDisplayEventLocked<br/>CONNECTED / ADDED 等
    D->>D: sendDisplayEventLocked<br/>Handler 排队并安排 traversal
    D-->>W: DisplayListener.onDisplayAdded
    W->>W: getDisplayContentOrCreate<br/>DisplayContent / TDA 层级
    W->>D: traversal 应用显示事务
    D->>D: configureDisplayLocked<br/>populateViewportLocked
    D-->>I: MSG_UPDATE_VIEWPORT<br/>setDisplayViewports
    I->>I: native InputReader 更新关联与坐标
```
:::

| 步骤 | 真符号 | 作用与边界 |
|---|---|---|
| 热插拔 | `LocalDisplayAdapter.LocalDisplayEventListener.onHotplug` | 显示锁下区分连接/断开 |
| 设备收集 | `DisplayDeviceRepository.handleDisplayDeviceAdded` | 去重并向 repository listeners 发事件 |
| 建立逻辑显示 | `LogicalDisplayMapper.handleDisplayDeviceAddedLocked`、`createNewLogicalDisplayLocked` | 不是直接使用物理 port 整数 |
| 信息/有效性 | `LogicalDisplayMapper.updateLogicalDisplaysLocked`、`LogicalDisplay.updateLocked` | 计算状态、信息变化与逻辑事件 |
| DMS 分发 | `DisplayManagerService.LogicalDisplayListener.onLogicalDisplayEventLocked`、`sendDisplayEventLocked` | 分类处理并排队客户端事件 |
| WMS 创建 | `RootWindowContainer.onDisplayAdded`、`getDisplayContentOrCreate` | 全局锁下取得/创建 DisplayContent；建立 display-area/TDA 层级 |
| 配置输出 | `DisplayManagerService.performTraversalLocked`、`configureDisplayLocked` | 应用投影事务；支持输入匹配的设备才生成 viewport |
| 输入更新 | `DisplayManagerService.populateViewportLocked`、`InputManagerService.setDisplayViewportsInternal` | viewport 带 displayId、frame、旋转/身份，送 native |

原样摘录，对应第一步：事件进入设备路径，不是直接创建 Activity。

```java
        public void onHotplug(long timestampNanos, long physicalDisplayId, boolean connected) {
            synchronized (getSyncRoot()) {
                if (connected) {
                    tryConnectDisplayLocked(physicalDisplayId);
                } else {
                    tryDisconnectDisplayLocked(physicalDisplayId);
                }
            }
        }
```

虚拟显示的创建链是 `DisplayManager.createVirtualDisplay` → `DisplayManagerService.createVirtualDisplayInternal` → `VirtualDisplayAdapter`，之后同样进入设备/逻辑显示体系。它的 Surface、尺寸和密度由调用方提供，不伪装成物理热插拔。

显示更新走另一组方法：`DisplayDeviceRepository.handleDisplayDeviceChanged` 应用 pending info；mapper 的 `onDisplayDeviceChangedLocked` 重算逻辑显示；WMS 的 `RootWindowContainer.onDisplayChanged` 调 `DisplayContent.requestDisplayUpdate` 应用变化，还可以经 `setDisplayInfoOverrideFromWindowManagerInternal` 把覆盖信息反馈给 DMS。

事件粒度也要注意。Android 16 把变化细分成状态、刷新率等事件；普通的 onDisplayChanged 不是每次都表示尺寸改变，订阅它也不等于订阅了所有高频变化。收到 onDisplayAdded 更不能证明输入关联、窗口焦点和用户分配已经就绪。

## 移除、任务处理与资源清理

::: {.diagram caption="显示移除分别收束任务、输入和客户端资源"}
```mermaid
flowchart TD
    A[物理断开 / VirtualDisplay.release<br/>或逻辑显示不再可用] --> B[Repository / Mapper 重算]
    B --> C[DMS REMOVED 通知<br/>与 DISCONNECTED 区分]
    C --> D[RootWindowContainer.onDisplayRemoved]
    D --> E[DisplayContent.remove<br/>窗口 Context 移除通知]
    E --> F[TDA.prepareForRemoval / removeAllTasks]
    F --> G{销毁策略 / Task 不可重挂?}
    G -->|是| H[Task.remove]
    G -->|否| J[选择目标 TDA<br/>考虑可见后台用户主显示]
    J --> K[Task.reparent<br/>模式与 Activity 配置更新]
    H --> L[DisplayContent 延迟拆除]
    K --> L
    L --> M[InputMonitor.onDisplayRemoved<br/>事务报告后清理输入]
    C --> N[客户端停用旧显示对象/UI]
```
:::

| 阶段 | 真符号 | 关键行为 |
|---|---|---|
| 设备断连 | `LocalDisplayAdapter.tryDisconnectDisplayLocked`、`DisplayDeviceRepository.handleDisplayDeviceRemoved` | 删除设备，mapper 重算 |
| 虚拟输出正常释放 | `VirtualDisplay.release`、`DisplayManagerService.releaseVirtualDisplayInternal`、`VirtualDisplayAdapter.releaseVirtualDisplayLocked` | 销毁设备、解除 death 关联，触发移除 |
| 异常兜底 | `VirtualDisplayAdapter.VirtualDisplayDevice.binderDied` | token 死亡时销毁并发设备移除事件 |
| 逻辑移除 | `DisplayManagerService.handleLogicalDisplayRemovedLocked` | 仍有效设备可保留；disconnected 才释放对应设备资源 |
| WMS 拆除 | `RootWindowContainer.onDisplayRemoved`、`DisplayContent.remove` | 拒绝移除 primary；可按开关走断开 transition |
| 任务处理 | `DisplayContent.clearAllTasksOnDisplay`、`TaskDisplayArea.prepareForRemoval`、`removeAllTasks` | 由销毁策略与 `Task.shouldReparentOnDisplayRemoval` 决定销毁/重挂 |
| 目标选择 | `TaskDisplayArea.getReparentToTaskDisplayArea` | 可见后台 full user 尝试用户主显示 TDA，否则回退默认 |
| 输入清理 | `DisplayContent.removeImmediately`、`InputMonitor.onDisplayRemoved` | 取消 pending 更新，等待输入窗口事务报告后清理 |

这里有三个边界。第一，removed 不必是拔线。第二，不是所有任务都回默认屏。第三，显示删除不等于用户停止。如果用户的主显示也失效了，fallback 不构成“乘客 UI 无损或仍隔离”的产品保证。产品上要求“拔屏就停止乘客”的，必须另查真实调用策略。

::: {.callout .danger}
reparent 只改层级和位置，不改 user/UID；它不包办目标显示的权限、资源配置和输入关联。内部的删除重挂也不能被应用拿来当越权启动的替代路径。
:::

# 实现流程二：用户与 AAOS 乘员分配、生效和释放

## 用户状态不是一个 current user

| 概念 | 含义与边界 |
|---|---|
| system user | 用户 0，承担系统职责，不总是驾驶员 |
| headless system user mode | 系统用户无交互 UI，交互 full user 与它分离；不自动允许多乘客 |
| foreground/current user | 全局前台切换语义，不代表所有显示的使用者 |
| visible background full user | 能力允许时在分配屏上可见的后台 full user；非所有后台用户 |
| profile/特殊可见用户 | 有用户组和特殊规则，不应直接等同乘客 full user |

两件事分开管：`UserController` 管 BOOTING、RUNNING_LOCKED、RUNNING_UNLOCKING、RUNNING_UNLOCKED、STOPPING、SHUTDOWN 这些状态；`UserVisibilityMediator` 管谁在哪块屏可见。VISIBLE 事件可以与 STARTING/UNLOCKED 不同顺序出现，也可能只是已运行的后台用户获得显示后的变化。

能力开关的读取链是：`UserManager.isVisibleBackgroundUsersEnabled` 读取 `fw.visible_bg_users`，默认值取 `config_multiuserVisibleBackgroundUsers`；默认屏的能力另看 `fw.visible_bg_users_on_default_display` 与 `config_multiuserVisibleBackgroundUsersOnDefaultDisplay`。已核的基础资源里这两项都是 false，但**未核有效覆盖/设备属性**，不能据此肯定或否定车型支持。

还要看清 DMS 的边界：DMS 管显示存在性和访问，不是 full-user 分配的主状态库。`DisplayInfo.ownerUid` 表达的是显示所有者语义，不能替代 mediator 的映射，也不能拿来当乘客的 userId。

## 两项真实配置，不当作车型运行配置

来源：`packages/services/Car/service/res/values/config.xml`，以下均为基础原文。

```xml
    <string-array translatable="false" name="config_occupant_zones">
        <item>occupantZoneId=0,occupantType=DRIVER,seatRow=1,seatSide=driver</item>
    </string-array>
```

```xml
    <string-array translatable="false" name="config_occupant_display_mapping">
        <item>displayPort=0,displayType=MAIN,occupantZoneId=0,inputTypes=TOUCH_SCREEN|DPAD_KEYS|NAVIGATE_KEYS|ROTARY_NAVIGATION</item>
    </string-array>
```

解析链是 `CarOccupantZoneService.init` → `parseOccupantZoneConfigsLocked` / `parseDisplayConfigsLocked` → `handleActiveDisplaysLocked`。两个解析各建一套：前者建区域/座位，后者建显示身份、用途、区域与声明的输入能力；然后 `handleActiveDisplaysLocked` 枚举真实显示做匹配。

匹配的优先级：标准先按 physical port，其次 unique ID；已核车机 ROM 的 `findDisplayConfigForDisplayLocked` 在此之上**增加 displayName 优先匹配**——这是厂商行为，不把它当所有 Android 16 的契约。配置里的 inputTypes 只是能力声明，系统不会因此调用 addPortAssociation，它也不证明触摸/遥控器已经关联。

## 启动到可见，再分配区域

::: {.diagram caption="用户状态机、可见性和 AAOS 区域分配协同但非原子事务"}
```mermaid
sequenceDiagram
    participant C as CarUserService
    participant A as AMS / UserController
    participant U as UMS / UserVisibilityMediator
    participant H as CarServiceHelper
    participant Z as CarOccupantZoneService
    C->>C: startUser → startUserInternal<br/>检查用户、显示和占用
    C->>A: ActivityManagerHelper<br/>startUserInBackgroundVisibleOnDisplay
    A->>U: assignUserToDisplayOnStart<br/>校验能力并更新映射
    U-->>H: onUserVisibilityChanged → VISIBLE
    A-->>H: onUserStarting / onUserUnlocked<br/>不要求与 VISIBLE 固定先后
    H-->>C: helper / proxy → onUserLifecycleEvent
    C->>C: onUserStarting / onUserVisible<br/>协调运行和可见状态
    C->>Z: assignVisibleUserToOccupantZone<br/>用户主显示 → zone
    Z->>Z: 更新 userId、同步 helper、广播
    C->>A: 停止用户请求
    A->>U: unassignUserFromDisplayOnStop<br/>主显示 / 额外显示清理
    U-->>H: 可见性变化 → INVISIBLE
    H-->>C: onUserInvisible
    C->>Z: unassignInvisibleUserFromZone<br/>unassignOccupantZone
    Z->>Z: 清除乘客 userId、同步与广播
```
:::

| 步骤 | 真符号 | 已核语义 |
|---|---|---|
| 请求/检查 | `CarUserService.startUser`、`handleStartUser`、`startUserInternal` | 权限后 Handler 执行，查用户、显示、已有主显示及安全用户条件 |
| Android 调用 | `ActivityManagerHelper.startUserInBackgroundVisibleOnDisplay`、`ActivityManagerService.startUserInBackgroundVisibleOnDisplay` | built-in helper 经 Binder；AMS 校验可用显示 |
| 状态机入口 | `UserController.startUserVisibleOnDisplay`、`startUserNoChecks` | BACKGROUND_VISIBLE，先分配显示，失败则拒绝 |
| 分配核心 | `UserManagerService.LocalService.assignUserToDisplayOnStart`、`UserVisibilityMediator.assignUserToDisplayOnStart` | 锁下校验并更新可见 profile group、主显示映射 |
| 可见性通知 | `UserVisibilityMediator.dispatchVisibilityChanged` | 比较前后集合，Handler 通知，不在映射锁内广播 |
| system_server 桥 | `CarServiceHelperService` 注册的 `UserVisibilityListener.onUserVisibilityChanged` | 转成 Car VISIBLE/INVISIBLE，并通知 launch modifier |
| 跨进程事件 | `CarServiceHelperServiceUpdatableImpl.sendUserLifecycleEvent`、`CarServiceProxy.sendUserLifecycleEventInternal`、`ICarImpl.ICarSystemServerClientImpl.onUserLifecycleEvent` | helper/proxy → CarService → CarUserService |
| 协调顺序 | `CarUserService.onUserStarting`、`onUserVisible` | 用实际可见状态和待可见集合协调两种先后 |
| 找区域/分配 | `CarUserService.assignVisibleUserToZone`、`CarOccupantZoneService.assignVisibleUserToOccupantZoneUnchecked` | 主显示找 zone；要求可见且不能同时属另一 zone；失败有停止补偿 |
| Android 释放 | `UserController.stopSingleUserLU`、`UserVisibilityMediator.unassignUserFromDisplayOnStop` | STOPPING 时清理主/额外显示与可见组，再异步停止 |
| AAOS 释放 | `CarUserService.onUserInvisible`、`unassignInvisibleUserFromZone`、`CarOccupantZoneService.unassignOccupantZoneUnchecked` | 收束适用用户 UI/区域；driver zone 不能随意解除 |

原样摘录 `UserController.startUserNoChecks`，对应“显示分配是启动关口”。

```java
            t.traceBegin("assignUserToDisplayOnStart");
            int result = mInjector.getUserManagerInternal().assignUserToDisplayOnStart(userId,
                    userInfo.profileGroupId, userStartMode, displayId);
            t.traceEnd();

            if (result == USER_ASSIGNMENT_RESULT_FAILURE) {
                Slogf.e(TAG, "%s user(%d) / display (%d) assignment failed: %s",
                        userStartModeToString(userStartMode), userId, displayId,
                        userAssignmentResultToString(result));
                return false;
            }
```

方向要分清：不是 Car 先把 userId 写给 DMS。Android 先建立可见性/显示状态，Car 再根据用户主显示去关联区域；这中间存在异步与补偿。

## 切换、解锁与 helper 选屏边界

切换的链路：`UserController.dispatchUserSwitch` / `dispatchUserSwitchComplete` 调用 observer 的 switching/complete；系统服务经 `SystemServiceManager` 收到用户回调，Car helper 的 `onUserSwitching` 负责转发。`CarOccupantZoneService.handleUserChangesLocked` 则把 current user 关联到已有的 driver zone，并清掉不再可见的乘客。

解锁由 `UserController.finishUserUnlocking`、`finishUserUnlocked` 推进，Car helper 的 `onUserUnlocked` 再发 UNLOCKED。这里记住一件事：**启动响应、VISIBLE、UNLOCKED、切换完成不是同一回事；乘客可见也不要求全局切换。**

查证时留意：`UserVisibilityMediator.getUserAssignedToDisplay` 带 current-user fallback，查到的结果未必是显式分配的证据；要下结论，需结合主显示、`isUserVisible(userId, displayId)` 和 zone 状态一起看。

已核同步链：`CarOccupantZoneService.syncStateAndSendConfigChangeEvent` → `doSyncWithCarServiceHelper` → `updatePassengerDisplays` / `updateUserAssignmentForDisplays` → `CarServiceHelperWrapper.setPassengerDisplays` / `setDisplayAllowlistForUser` → `CarServiceHelperServiceUpdatableImpl.ICarServiceHelperImpl` → `CarLaunchParamsModifierUpdatableImpl.setPassengerDisplays` / `setDisplayAllowListForUser`。

两个细节。一是注意链尾方法名中 `AllowList` 的大小写不同。二是这条链只影响启动选屏：它不替代 WMS 权限，也不修改 DMS 的 ownerUid。源码里空 allowlist 会跳过同步，所以不能说一次 unassign 必然清空 helper 的全部旧状态；用户不可见或停止还有其他清理路径，车型最终状态待核。

# 输入归属：汽车 seat 事件与物理设备关联分开

::: {.diagram caption="seat 选屏与 Linux 输入设备关联是两条入口"}
```mermaid
flowchart TD
    A[汽车事件：seat + displayType] --> B[CarInputService]
    B --> C[getOccupantZoneIdForSeat<br/>seat → zone]
    C --> D[getDisplayForOccupant<br/>zone + type → displayId]
    D --> E[assignDisplayIdForSeat<br/>默认处理器注入]
    F[Linux 设备：location / descriptor / idc] --> G[InputManagerService associations]
    G --> H[InputDevice.configureInternal<br/>port / unique ID 查 viewport]
    V[DMS DisplayViewport<br/>身份、displayId、坐标、旋转] --> H
    H --> K[TouchInputMapper.findViewport]
    E --> X[InputDispatcher：窗口/焦点投递]
    K --> X
    W[WMS InputMonitor 输入窗口信息] --> X
```
:::

## 已核两条路径

**汽车事件**这条路：`CarInputService.onMotionEvent` → `assignDisplayIdForSeat` → `getDisplayIdForSeat` → `CarOccupantZoneService.getOccupantZoneIdForSeat` / `getDisplayForOccupant`，把事件的 displayId 写好，再交给默认 motion handler。按键经 `notifyKeyEventListener` 选屏后，交给注册的 listener 或默认 key handler；构造默认处理器用的是 `InputManagerHelper.injectInputEvent`，走核心输入的异步注入。

另外两点边界：车机 ROM 对驾驶位的 onKeyEvent 有专用业务通道修改，不能承诺所有方向盘按键都走默认注入；也不能假定所有物理输入都经过 CarInputService。

**物理关联**是另一条路。静态部分：`InputManagerService.loadStaticInputPortAssociations` 优先读 ODM 的 `etc/input-port-associations.xml`，没有这个文件再读 vendor 的，由 `ConfigurationProcessor.processInputPortAssociations` 解析。运行期部分：`addPortAssociation` 更新运行期的 inputPort→displayPort 映射；`getInputPortAssociations` 把两套合并并以运行期值覆盖静态值；移除运行期关联后可以恢复静态值。

另有 `addUniqueIdAssociationByPort` / `addUniqueIdAssociationByDescriptor`，它们指向的是 display unique ID。这些接口都需要 `ASSOCIATE_INPUT_DEVICE_TO_DISPLAY` 权限，不是普通应用能任意重布线的能力。

到了 native 层，`InputDevice.configureInternal` 根据设备的 location/descriptor 和配置，去找 port 或 unique ID 对应的 viewport；`TouchInputMapper.findViewport` 优先用设备关联，此外还有 pointer 指定显示、idc 的 uniqueDisplayId、touch-navigation、内部/外部 fallback 等来源。不要假定所有设备默认落屏 0。

已核车机 ROM 增加了 **VID:PID→port fallback**，但实际遥控器、关联文件和有效条目都未核。代码里有这条路，不证明设备真走这条路。共享同一物理 port 的拆分显示也必须核实际 viewport，不能猜出完整的车辆映射。

## 最终投递与其他体系

到最终投递这一环，各类输入要的东西不同：触摸要坐标和 hit-test，键盘方向键要目标显示上的窗口/焦点，pointer 又有自己的选择逻辑。DMS 的 viewport 不是 WMS 的输入窗口信息，事件里的 displayId 也不单独保证事件命中。

用户授权解决的是“合适的 user 能建立界面”；已核 seat 输入主要先选显示，不是每个事件都直接去查 zone 的 userId。TouchMode/焦点见 [TouchMode](study/02_Android_TouchMode_触摸模式.html)，输入设备没进入系统时不要先查焦点框。

IME 归窗口焦点与显示策略这一层管，由 WMS 和输入法服务协作决定，不是 ownerUid/zone 单个字段能定的，见 [窗口布局、Insets 与 IME](android-window-layout-insets-ime.html)。Audio zone 则通过显式映射关联 occupant zone，`handleAudioZoneChangesLocked` 消费这份关联；注意两种 ID 不同，不能据显示归属就断言耳机路由正确。

# 生命周期、线程、配置与性能

## 同一进程不等于同一显示配置

| 需要什么 | 来源 | 错用结果 |
|---|---|---|
| 显示存在性 | DisplayManager 查询/监听 | 缓存旧 ID，移除后继续操作 |
| 指定显示资源度量 | `ContextImpl.createDisplayContext` | 主屏 density 用到后排 |
| 动态 UI 配置 | Activity 或适用的 WindowContext | application Context 不能代表每个窗口 |
| 可用边界/Insets | 该窗口的 WindowMetrics/View Insets | physical mode 大小不能代表任务区域 |

DisplayContext 会创建指定显示的 Resources 并强制 display override，但它**不搬窗口、不切用户**；源码也明确，它的配置覆盖不等于完整窗口配置上下文的动态更新。所以别长期缓存它来替代 Activity/WindowContext。

`ContextImpl.createWindowContextInternal` 的做法是：建 WindowTokenClient、关联 Resources、把 Context attach 到 DisplayArea，然后接收服务端配置。注意创建 Context 本身不授予窗口类型或 overlay 权限。

`ActivityRecord.ensureActivityConfiguration` 按差异和处理能力，选择发通知还是走 `relaunchActivityLocked`；客户端的 `ActivityThread.performActivityConfigurationChanged` 先更新 Activity 的 Resources，再分派 moved/configuration callback。所以跨屏之后可能只是收到通知，也可能被重建——不是一定 onCreate，也不是绝不重建。见 [reparent](study/13_Android_窗口与图层_reparent_场景与原理.html)；另外迁移不换 UID，业务状态需可恢复。

## 线程与所有权

| 工作 | 同步/执行边界 | 纪律 |
|---|---|---|
| repository/mapper | DMS `mSyncRoot` | 锁内一致，不跑应用业务 |
| DMS listener | Handler 排队、`deliverDisplayEvent` | 客户端按 Handler/Executor；不是输入就绪屏障 |
| DisplayContent | WMS `mGlobalLock`，可能延迟/transition 拆除 | removed 不等于全部事务完成 |
| viewport | DMS Handler 比较/拷贝，锁外交 InputManagerInternal | 状态快照与输入更新分离 |
| 输入清理 | InputMonitor animation Handler + 事务报告 | 防旧输入窗口更新晚到 |
| 用户可见性 | mediator `mLock`，之后 Handler 通知 | 与 STARTING/UNLOCKED 无固定先后 |
| Car 请求/区域 | CarUserService Handler、zone 锁与串行广播 | listener 快返回，查询最终状态 |
| 监听/虚拟输出 | zone `init` 注册、`release` 注销；VirtualDisplay token death | 正常解注册/release，异常 death 仅兜底 |

## 性能要点

每加一块新显示，系统就多一份容器、窗口、系统装饰、合成输出和 viewport；虚拟输出另有 buffer 内存和生产/消费成本。尺寸、density、mode 的变化可能引发布局、资源更新甚至 Activity 重建，所以不要用每帧 resize 做动画。

回调要按需过滤 Android 16 的显示事件，回调里别同步做网络请求或全量扫描。多用户意味着更多常驻服务和 UI；代码里存在某个分支，不表示内存规格允许任意并发。缓存要以显示/窗口变化作为失效条件；具体帧率、内存和回调延迟需实测，本文不填未经测量的数字。

# 应用与适用场景

## API 与三道权限边界

| API | 层级/用途 | 边界 |
|---|---|---|
| `DisplayManager.getDisplays/getDisplay` | 普通 SDK 查询 | 可见性/访问限制，getDisplay 可 null |
| `registerDisplayListener/unregisterDisplayListener` | 普通 SDK 监听 | 成对管理、指定执行线程、重新查询 |
| `Context.createDisplayContext/createWindowContext` | SDK 资源/UI 环境 | 非任务迁移、非用户授权 |
| `DisplayManager.createVirtualDisplay` | SDK 自有输出 | own-content 不等于镜像/secure/trusted |
| `VirtualDisplay.resize/setSurface/release` | SDK 控制 | detach 非 release，Surface consumer 另管理 |
| `ActivityOptions.setLaunchDisplayId`、`ActivityManager.isActivityStartAllowedOnDisplay` | SDK 请求/预检 | 非授权保留，真正启动再查 |
| Car user 请求、`CarOccupantZoneManager.assignVisibleUserToOccupantZone/unassignOccupantZone` | 系统/受限 Car API | 不是普通 SDK；需用户/区域管理权限 |
| InputManager association 接口 | 隐藏/系统能力 | 需 ASSOCIATE_INPUT_DEVICE_TO_DISPLAY |

**访问显示**的判断链是 `DisplayInfo.hasAccess` → `Display.hasAccess`：公共显示、private owner、system/root、UID-present 这些情形按实际代码判断。DMS 的 `getDisplayInfoInternal` 也会检查访问。

**创建虚拟输出**时，`DisplayManagerService.createVirtualDisplayInternal` 分别校验 AUTO_MIRROR、SECURE、TRUSTED 对应的 projection/虚拟设备能力或权限；拿到普通 Surface 不等于拿到录屏授权。

**启动 Activity** 由 `ActivityTaskSupervisor.isCallerAllowedToLaunchOnDisplay` 把关：它检查显示有效性和特殊标志、适用的任务承载策略、特权路径、非可信显示上的 allow-embedded/embedding，再区分公共显示的用户可见性与 private owner/UID-present。此外还要符合组件和跨用户权限。基础见 [权限架构](android-permission-security-architecture.html)、[PMS 与数据](android-pms-install-ota-app-data.html)。

## 示例一：普通 SDK 监听并注销

省略 imports；Activity 在 onStart/onStop 成对注册，不做用户分配。显示专属 UI 应在 removed 时实际停用，这里仅展示观察。

```java
public final class ScreenActivity extends Activity
        implements DisplayManager.DisplayListener {
    private DisplayManager dm;
    @Override protected void onStart() {
        super.onStart();
        dm = getSystemService(DisplayManager.class);
        dm.registerDisplayListener(this, new Handler(Looper.getMainLooper()));
        for (Display d : dm.getDisplays()) onDisplayChanged(d.getDisplayId());
    }
    @Override public void onDisplayAdded(int id) { onDisplayChanged(id); }
    @Override public void onDisplayChanged(int id) {
        Display d = dm.getDisplay(id);
        if (d == null) return;
        Context dc = createDisplayContext(d);
        Log.d("Screens", id + ": density="
                + dc.getResources().getDisplayMetrics().densityDpi);
    }
    @Override public void onDisplayRemoved(int id) { Log.d("Screens", "removed=" + id); }
    @Override protected void onStop() {
        dm.unregisterDisplayListener(this);
        super.onStop();
    }
}
```

## 示例二：own-content 虚拟输出显式释放

省略 imports；helper 用 ImageReader 持有消费端，不是录屏、也不自动启动 Activity。

```java
final class OwnOutput implements AutoCloseable {
    private final ImageReader reader;
    private final VirtualDisplay vd;
    OwnOutput(Context context) {
        reader = ImageReader.newInstance(800, 480, PixelFormat.RGBA_8888, 2);
        DisplayManager dm = context.getSystemService(DisplayManager.class);
        VirtualDisplay out;
        try {
            out = dm.createVirtualDisplay("own-output", 800, 480, 160,
                    reader.getSurface(), DisplayManager.VIRTUAL_DISPLAY_FLAG_OWN_CONTENT_ONLY);
            if (out == null) throw new IllegalStateException("No virtual display");
        } catch (RuntimeException e) {
            reader.close();
            throw e;
        }
        vd = out;
    }
    @Override public void close() {
        vd.release();
        reader.close();
    }
}
```

业务用完就调用 close。持续读取时要及时 acquire/close Image 防背压；没有内容生产方就没有画面。两个收尾各管一端：release 收束服务端，reader.close 收束调用方消费端。注意 setSurface(null) 只是 detach，Binder death 也不是正常释放的替代。

## 真实使用方与替代

| 场景 | 已核使用方 | 原因 |
|---|---|---|
| 新显示窗口容器 | `RootWindowContainer.setWindowManager/onDisplayAdded` | listener 消费真实生命周期 |
| 活动乘员屏 | `CarOccupantZoneService.init/handleDisplayChange/release` | 配置候选必须匹配实际显示 |
| 指定屏乘客启动 | `CarUserService.startUserInternal` → ActivityManagerHelper | 走用户状态机，不模拟 UI |
| seat 输入 | `CarInputService.getDisplayIdForSeat/assignDisplayIdForSeat` | 车内座位翻译为显示 |
| 虚拟输入关联 | `VirtualInputDeviceController` 创建时调用 `addUniqueIdAssociationByPort` | 指定显示身份，非 inputTypes 自动绑定 |
| Activity 资源更新 | `ActivityThread.performActivityConfigurationChanged` | 不改全进程所有 Context |

| 不适用目的 | 为什么不够 | 替代 |
|---|---|---|
| 应用内多面板 | 不需要多个逻辑输出/user | View/Compose 布局 |
| 本应用外屏内容 | 不必操作乘员/用户系统 | 合规 Presentation/目标屏 Activity |
| 录制已有屏 | own-content 无抓取授权 | 用户授权 MediaProjection |
| 隔离乘客数据 | VirtualDisplay/reparent 不改 UID | 系统用户范围内启动组件 |
| 改耳机/IME | zone/display 单字段不决定完整策略 | CarAudio / WMS-IME 专篇 |

## 常见坑

| 现象 | 源码细节与排查 |
|---|---|
| 配置有屏但枚举不到 | 查设备、mapper 可用性、DMS caller 访问；配置不是存在证明 |
| 枚举到仍启动失败 | 查 `isCallerAllowedToLaunchOnDisplay`：UID、组件、可见性、非可信限制 |
| 后排 dp/Insets 错 | 检查实际 UI Context/窗口边界，不用 physical mode 代替 |
| 触摸偏移/遥控器前排 | 分查 viewport、关联、事件显示和焦点；先确认 InputReader 识别 |
| STARTING/VISIBLE 先后不同 | Car 两路协调，不以顺序本身判 bug |
| zone 无屏但 user 运行 | 活动区域和用户停止独立，查产品策略 |
| unassign 后旧选屏 | 空 allowlist 跳过及其他清理路径，查最终 helper 状态 |
| 断屏任务回默认 | TDA 销毁/重挂与用户主屏 fallback，非无损承诺 |
| 虚拟输出/监听泄漏 | 解注册、release，关闭 consumer/Surface 及专属 UI |

# 苏格拉底提问

**Q1 [概念澄清/L1]：四种显示对象为什么不能互代？**

<details>
<summary>参考思路</summary>

DisplayDevice 是服务端输出抽象，LogicalDisplay 是上层显示空间，VirtualDisplay 是客户端控制句柄，DisplayInfo 是快照。虚拟输出对应的服务端设备是 VirtualDisplayDevice。快照不持有任务，也不决定 user 可见性。

</details>

**Q2 [假设探查/L2]：有 Car 类和后排配置就证明支持多用户吗？**

<details>
<summary>参考思路</summary>

不证明。需要有效属性/RRO、headless、visible-bg 能力、并发限制、安全乘客条件和真实屏身份。基础默认 false 也不能替所有产品下结论；最终看设备有效值和请求结果。

</details>

**Q3 [因果追问/L3]：去掉停止用户时显示释放，只杀进程会怎样？**

<details>
<summary>参考思路</summary>

UserController 的 STOPPING 调用 mediator unassign，清可见组、主/额外显示并派发不可见变化。缺此步骤可能留下占用/可见性与实际运行脱节，影响后续分配和 Car zone 释放；杀一个 app 更不等于停止 user。具体表现还取决后续校验/修复。

</details>

**Q4 [边界测试/L4]：private VirtualDisplay owner 能启动任意第三方 Activity 吗？**

<details>
<summary>参考思路</summary>

不能。owner 是后续 private 检查一部分；前面仍有显示有效性和非可信 allow-embedded/embedding 等限制，组件与跨用户权限也存在。创建权不等于目标 Activity 启动权。

</details>

**Q5 [关联迁移/L5]：reparent、DisplayContext 与 zone 分配能拼成迁用户接口吗？**

<details>
<summary>参考思路</summary>

三者分别改层级、资源环境、已可见用户的区域关系，都不改原 UID/数据范围。切用户身份需要系统用户范围内启动组件，不能拼几个局部动作伪造安全身份迁移。

</details>

## 思想实验

一块面板拆成两个逻辑显示，共用 physical port；遥控器 location 不稳定，有 VID:PID fallback。数字相同能证明 zone 和输入都对屏吗？一逻辑显示失效应同时杀用户/设备吗？

<details>
<summary>推演路径</summary>

先分物理设备与逻辑 frame，再核实际 viewport 和关联；一个 port 值不能推导拆分后显示。本文有厂商实现证据但无有效车辆配置，不猜最终选屏。再分别推演 REMOVED/DISCONNECTED、TDA 任务策略、输入清理、zone 重算和独立 user 停止：它们不是一个开关。

</details>

**Q6 [反向论证/L6]：如何反驳“只有一个 current user，所以多用户多屏只是应用模拟，DMS 一张表就够”？**

<details>
<summary>参考思路</summary>

承认全局 foreground 仍唯一，但不排除后台 full user 在分配屏可见。UserController 的 BACKGROUND_VISIBLE 启动、UMS/mediator 映射及 WMS `isUserVisible(userId, displayId)` 检查是 Android 机制。Car 再按用户主屏分 zone，输入另有 seat/物理关联，DMS 表无法替代解锁、profile、窗口配置和坐标。最后保留产品边界：机制存在不代表车型启用。

</details>

# 知识地图

## 一句话与三个要点

> 输出空间、界面空间、操作路径、使用者/位置关系分层建立，变化时分别释放，才构成可靠多屏。

1. 不混编号：数字相同不是证据，配置和调用才是。
2. 不混生命周期：added/removed、connected/disconnected、starting/visible/unlocked 不同义。
3. 不混权限：访问、输出创建、Activity 启动、跨用户和输入分别验证，reparent 不改身份。

## 延伸与实践

互补阅读：[reparent](study/13_Android_窗口与图层_reparent_场景与原理.html)、[TouchMode](study/02_Android_TouchMode_触摸模式.html)、[权限安全](android-permission-security-architecture.html)、[PMS 数据](android-pms-install-ota-app-data.html)、[Binder 并发](android-binder-ipc-concurrency.html)、[启动/系统服务](android-boot-system-service-lifecycle.html)、[AMS 恢复](android-ams-components-recovery.html)、[布局/Insets/IME](android-window-layout-insets-ime.html)。完整 CarAudio/VHAL 是独立深入方向，不共享 ID 体系。

做只读实践时先收五组证据：设备身份和逻辑有效性；DisplayContent/TDA/任务的 user 与 UI Context；current、运行、解锁、主显示、可见性各是什么状态；有效的 occupant 配置及 active user/helper；输入的 location/descriptor/关联/viewport/事件焦点。然后拿服务 dump 和日志交叉确认，不要主动改属性、用户或输入关联来做试验。

# 源码路径参考

全部为标准相对路径；符号定位不使用行号。每组只列核心入口。

| 相对路径 | 核心符号 |
|---|---|
| `frameworks/base/services/core/java/com/android/server/display/DisplayManagerService.java` | `LogicalDisplayListener.onLogicalDisplayEventLocked`、`sendDisplayEventLocked`、`configureDisplayLocked`、`populateViewportLocked`、虚拟输出创建/释放 |
| `frameworks/base/services/core/java/com/android/server/display/DisplayDeviceRepository.java` | `handleDisplayDeviceAdded`、`handleDisplayDeviceChanged`、`handleDisplayDeviceRemoved` |
| `frameworks/base/services/core/java/com/android/server/display/LogicalDisplayMapper.java` | `createNewLogicalDisplayLocked`、`updateLogicalDisplaysLocked` |
| `frameworks/base/services/core/java/com/android/server/display/LogicalDisplay.java` | `updateLocked`、`configureDisplayLocked` |
| `frameworks/base/services/core/java/com/android/server/display/LocalDisplayAdapter.java` | `LocalDisplayEventListener.onHotplug`、连接/断开 |
| `frameworks/base/services/core/java/com/android/server/display/VirtualDisplayAdapter.java` | `releaseVirtualDisplayLocked`、`VirtualDisplayDevice.binderDied` |
| `frameworks/base/core/java/android/hardware/display/DisplayManager.java` | SDK listener、createVirtualDisplay |
| `frameworks/base/core/java/android/hardware/display/VirtualDisplay.java` | `release`、`setSurface`、`resize` |
| `frameworks/base/core/java/android/view/Display.java` | `Mode`、`hasAccess` |
| `frameworks/base/core/java/android/view/DisplayInfo.java` | `hasAccess` |
| `frameworks/base/services/core/java/com/android/server/wm/RootWindowContainer.java` | `onDisplayAdded`、`onDisplayChanged`、`onDisplayRemoved` |
| `frameworks/base/services/core/java/com/android/server/wm/DisplayContent.java` | `remove`、`clearAllTasksOnDisplay`、`removeImmediately` |
| `frameworks/base/services/core/java/com/android/server/wm/TaskDisplayArea.java` | `prepareForRemoval`、`removeAllTasks`、`getReparentToTaskDisplayArea` |
| `frameworks/base/services/core/java/com/android/server/wm/ActivityTaskSupervisor.java` | `isCallerAllowedToLaunchOnDisplay` |
| `frameworks/base/services/core/java/com/android/server/wm/ActivityRecord.java` | `ensureActivityConfiguration`、`relaunchActivityLocked` |
| `frameworks/base/services/core/java/com/android/server/wm/InputMonitor.java` | `onDisplayRemoved` |
| `frameworks/base/services/core/java/com/android/server/input/InputManagerService.java` | viewport、静态/运行期关联与权限 |
| `frameworks/base/services/core/java/com/android/server/input/ConfigurationProcessor.java` | `processInputPortAssociations` |
| `frameworks/base/services/core/java/com/android/server/input/VirtualInputDeviceController.java` | unique-ID association 调用方 |
| `frameworks/native/services/inputflinger/reader/InputDevice.cpp` | `InputDevice::configureInternal` |
| `frameworks/native/services/inputflinger/reader/mapper/TouchInputMapper.cpp` | `TouchInputMapper::findViewport` |
| `frameworks/base/services/core/java/com/android/server/am/UserController.java` | 可见后台启动、停止、切换、解锁 |
| `frameworks/base/services/core/java/com/android/server/am/ActivityManagerService.java` | `startUserInBackgroundVisibleOnDisplay` |
| `frameworks/base/services/core/java/com/android/server/pm/UserManagerService.java` | LocalService 委托 |
| `frameworks/base/services/core/java/com/android/server/pm/UserVisibilityMediator.java` | 分配、可见性、停止释放 |
| `frameworks/base/core/java/android/os/UserManager.java` | visible-bg 属性/资源能力 |
| `frameworks/base/core/res/res/values/config.xml` | 两项 visible-bg 基础默认值 |
| `frameworks/base/core/java/android/app/ContextImpl.java` | `createDisplayContext`、`createWindowContextInternal` |
| `frameworks/base/core/java/android/app/ActivityThread.java` | `performActivityConfigurationChanged` |
| `packages/services/Car/service/res/values/config.xml` | 两项 occupant 基础配置 |
| `packages/services/Car/service/src/com/android/car/CarOccupantZoneService.java` | 配置解析、显示匹配、分配/释放与 helper 同步 |
| `packages/services/Car/service/src/com/android/car/user/CarUserService.java` | 用户请求、starting/visible/invisible 协调 |
| `packages/services/Car/service/src/com/android/car/CarInputService.java` | seat 选屏与默认注入 |
| `packages/services/Car/service/src/com/android/car/ICarImpl.java` | system_server 生命周期入口 |
| `packages/services/Car/car-lib/src/android/car/CarOccupantZoneManager.java` | 受限乘员 API |
| `packages/services/Car/car-builtin-lib/src/android/car/builtin/app/ActivityManagerHelper.java` | 可见后台用户启动 Binder 调用 |
| `packages/services/Car/car-builtin-lib/src/android/car/builtin/input/InputManagerHelper.java` | 异步注入 |
| `frameworks/opt/car/services/builtInServices/src/com/android/internal/car/CarServiceHelperService.java` | 用户可见性/SystemService 回调桥 |
| `frameworks/opt/car/services/updatableServices/src/com/android/internal/car/updatable/CarServiceHelperServiceUpdatableImpl.java` | lifecycle/allowlist 接口 |
| `frameworks/opt/car/services/updatableServices/src/com/android/internal/car/updatable/CarServiceProxy.java` | 生命周期跨进程投递 |
| `frameworks/opt/car/services/updatableServices/src/com/android/server/wm/CarLaunchParamsModifierUpdatableImpl.java` | `setPassengerDisplays`、`setDisplayAllowListForUser` |

## 待核设备事实

- visible-bg/默认屏能力的有效属性和覆盖、headless、并发限制、安全乘客相关 flag。
- 车型 occupant/display 有效配置，名称匹配/拆分显示是否采用，实际 port/unique ID/逻辑显示关系。
- 输入设备、关联 XML/运行期表、VID:PID fallback 条目与最终 viewport。
- 拔屏停止乘客策略、helper 最终清理和任务默认回退是否满足产品隔离要求。

# 变更记录

| 日期 | 版本 | 内容 |
|---|---|---|
| 2026-11-17 | v1.0 | 建立 Android 16 多屏与用户/乘员模型；核实两条主链、两项 AAOS 配置和输入关联；明确权限、配置、厂商扩展与待核设备能力。 |
| 2026-11-27 | v1.1 | 通俗化改写叙述与结论段落，事实、结构与源码引用不变。 |
