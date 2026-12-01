---
title: "05 - Android 输入事件分发全链路：从 /dev/input 到 onClick"
date: "2026-11-27"
summary: "一条输入事件从内核 /dev/input 走到 View.onClick 的完整链路：设备怎么读、事件怎么翻译成标准通知，应用怎么和系统建立 socketpair 通道，系统怎么选目标窗口、排队派发，应用侧七级 Stage 责任链和 IME 异步续派怎么接力，ViewGroup 多指 target 怎么分，pressed/click 状态机怎么算，以及 FINISHED 回执和 ANR 的记账清理协议。"
status: "评审中"
version: "v1.6"
author: "我"
---

**Transition 系列总入口**：[从应用启动到动画收尾的全链路导航](../android-transition-end-to-end-guide.html)。本篇区分输入发布、应用FINISHED和一帧呈现，窗口focus与Task前台状态见07。

::: {.callout .info}
**源码基线**：Android 16。定位用**类名 + 方法名**。普通 View 窗口为主体，NativeActivity、windowless、输入监视/多目标分发另列边界。

**路径缩写**：`view/` = `frameworks/base/core/java/android/view/`，`wm/` = `frameworks/base/services/core/java/com/android/server/wm/`，`ims/` = `frameworks/base/services/core/java/com/android/server/input/`，`flinger/` = `frameworks/native/services/inputflinger/`，`libinput/` = `frameworks/native/libs/input/`。
:::

# 一句话定义

Android 输入系统是一条**两级流水线**：系统侧 `InputReader` 从内核读原始事件、`InputDispatcher` 决定发给哪个窗口，通过每窗口一对 socket 推给应用主线程，应用在 `ViewRootImpl` 的责任链上把事件一路分派到具体 View，处理完**回执**告诉系统"我搞定了"。

# 先回答五个最常问的问题

1. **事件从设备到应用怎么走？** → 见「流程 2」「流程 3/4」
2. **应用怎么和 InputDispatcher 建链接？** → 见「流程 1」
3. **ViewRootImpl 责任链上 key 和 touch 有什么不同？** → 见「流程 3」「流程 4」
4. **各层有哪些拦截点？** → 见「拦截层级总表」
5. **短按/长按/onClick 回调谁先谁后？** → 见「流程 4」手势时序

# 这套机制解决了什么问题

内核只给了 `/dev/input/eventN` 这样的字节流。但要达成的是：

- 一块屏上有多个窗口，系统要仲裁**主要接收目标**
- 应用进程随时可能卡死，**系统不能被应用拖死**，还要能检测"应用没响应"
- 事件流必须**有序完整**（DOWN 一定在 UP 前面）
- 派发延迟影响手感，不能为每条事件新起线程，也不能忙轮询

没有这套机制的话：多应用抢读设备节点、无法仲裁、卡死无法检测、任何应用都能当键盘记录器。代价是链路较长——但换来的是**仲裁集中在系统、传输零轮询、卡死可观测**。

# 五个基本事实

1. **物理事件诞生在内核驱动。** EventHub 用 epoll 等 fd 就绪再 read，是阻塞等待，不是忙轮询。
2. **按键没有坐标，触摸有坐标。** 按键只能给"焦点窗口"；触摸必须做命中测试。这决定了 dispatcher 里两条完全不同的目标查找路径。
3. **应用可能卡死，系统不能。** 派发不能同步等应用处理完，但 ANR 检测又必须知道应用"处理没处理"。解法是**应用主动回执**。
4. **同一次交互的状态必须一致。** 普通触摸后续使用已保存目标；目标失效才取消重建，不是每次 MOVE 重新找窗口。
5. **应用主线程已经有 Looper。** 事件到了应用最自然的归宿是挂进主线程消息队列，而不是另起一套线程模型。

# 倒推设计

按这五条倒推，系统的骨架就出来了：

1. 事实 1 ⇒ 要一个**读线程** + epoll：`EventHub`
2. 原始字节没语义 ⇒ 翻译层：`InputReader` + `KeyboardInputMapper` / `TouchInputMapper`
3. 事实 2 ⇒ 仲裁者维护焦点/命中信息：`InputDispatcher`
4. 事实 3、4 ⇒ 应用和应用之间不能走同步 Binder。用 Unix 域 `socketpair`：每连接 FIFO 保序、`send` 非阻塞、对端 fd 可以塞进应用主线程的 `ALooper`。这就是 `InputChannel`
5. 事实 5 ⇒ client fd 注册进 ViewRoot 所属 Looper
6. 应用内部有多个横切关注点（pre-IME、IME、触摸模式、View 树、兜底）⇒ 用**责任链**（`InputStage`）而不是一个大 if-else
7. 事实 3 的 ANR 侧 ⇒ 已发布事件进入 waitQueue 并登记超时，FINISHED 按序号结账

完整骨架：**EventHub → InputReader(→Mapper) → InputDispatcher → 每窗口 socketpair → 应用主线程 Looper → InputStage 责任链 → View 树 → 回执**。

# 一个类比：大楼传达系统

- **收发室大爷（EventHub）**：盯着所有信箱口（`/dev/input`），有信就取。
- **分拣员（InputReader）**：把原始信件按类型翻译成标准格式。
- **总调度（InputDispatcher）**：根据焦点或命中裁定收件人。
- **每个房间一部专线对讲机（InputChannel，socketpair）**：调度按下按钮，房间铃就响。话按顺序到，不会被别的房间插队。
- **房间前台（ViewRootImpl）**：先进待办队列，再经责任链逐站派发。
- **部门逐级分派（Activity → ViewGroup → View）**：每一级都有权说"这封信我来处理"——这就是拦截。
- **处理完要回话（FINISHED 回执）**：房间回一句"办好了"；总调度掐秒表，超时不上报。

::: {.callout .warn}
**类比局限**：socket 缓冲有上限，不是无限暂存；dispatcher 不会"等回话再派下一封"——事件连续喷过去，回执只是记账；触摸事件的"给哪个房间"由**点在哪**决定。
:::

# 架构：参与方与关键取舍

## 谁在干什么

| 组件 | 进程/线程 | 职责 | 关键符号 |
|---|---|---|---|
| `EventHub` | system_server（reader 线程） | epoll `/dev/input`，读原始字节 | `EventHub.getEvents` |
| `InputReader` | reader 线程 | 翻译 RawEvent → 标准通知 | `InputReader.loopOnce`、`KeyboardInputMapper`、`TouchInputMapper` |
| `InputDispatcher` | dispatcher 线程 | 目标查找、排队、派发、ANR 记账 | `findFocusedWindowTargetLocked`、`dispatchOnce`、`AnrTracker` |
| `InputManagerService`（IMS） | system_server | 输入通道 Java 入口、JNI 桥 | `createInputChannel`、`removeInputChannel` |
| `PhoneWindowManager` | system_server | 系统按键策略（进队前/派发前） | `interceptKeyBeforeQueueing`、`interceptKeyBeforeDispatching` |
| `InputChannel` | 两侧进程 | 每窗口一对 socketpair | `openInputChannelPair`、`sendMessage`、`receiveMessage` |
| `InputEventReceiver` | 应用进程 | client fd 挂主线程 Looper | `nativeInit`、`consumeEvents`、`finishInputEvent` |
| `ViewRootImpl` | 应用主线程 | 队列 + InputStage 责任链 | `WindowInputEventReceiver`、`enqueueInputEvent`、各 `InputStage` |
| Activity/DecorView/ViewGroup/View | 应用主线程 | View 树内分派与拦截 | `dispatchTouchEvent`、`onInterceptTouchEvent`、`onTouchEvent` |

:::{.diagram caption="输入事件总链路"}
```mermaid
flowchart TB
  DEV["内核: /dev/input/eventN"] --> EH["EventHub (epoll_wait + read)"]
  EH --> RD["InputReader + InputMapper<br/>RawEvent → NotifyKeyArgs / NotifyMotionArgs"]
  RD --> CH["监听器链<br/>UnwantedInteractionBlocker… InputFilter"]
  CH --> DP["InputDispatcher<br/>mInboundQueue → dispatchOnce"]
  PWM["PhoneWindowManager<br/>进队前/派发前拦截"] -.->|"policy 回调"| DP
  WMS["WMS InputMonitor<br/>输入属性 + 焦点事务"] --> SF["SurfaceFlinger<br/>图层快照 → WindowInfosListener"]
  SF -.->|"onWindowInfosChanged / 焦点请求"| DP
  DP -->|"InputPublisher.publish*<br/>InputChannel.sendMessage (socket)"| APP
  subgraph APP["应用进程 (主线程)"]
    RCV["InputEventReceiver<br/>主线程 Looper 挂 client fd"] --> VRI["ViewRootImpl<br/>InputStage 责任链"]
    VRI --> TREE["DecorView → Activity<br/>→ ViewGroup → View"]
  end
  APP -.->|"FINISHED 回执<br/>(AnrTracker 摘除)"| DP
```
:::

## 关键取舍

| 决策 | 为什么这样选 | 代价 |
|---|---|---|
| socketpair 做事件通道 | fd 接入 Looper、保消息边界、非阻塞避免卡 dispatcher | 缓冲有限 |
| 每窗口一对 channel | 单连接 FIFO 保证手势有序；窗口移除即拆链 | fd 数量多 |
| 目标查找集中 dispatcher | 全局仲裁、遮挡与安全检查不能交给应用 | SF 汇总后通知，快照更新非即时同步 |
| ANR 用派发记账 | 心跳测不出"主线程卡在处理输入"；记账精确对应"哪个事件没人回" | 应用必须老实回执 |
| 应用侧 InputStage 责任链 | IME、触摸模式等横切点可插拔、可开关 | 调试时栈深 |

# 读懂链路之前：对象、身份与三个完成点

这里先把三种内容分开。**普通机制**是设备读取、窗口输入通道、Stage 与 View 默认分发；**项目扩展**是当前车机加的 DpadFocus、touch 诊断等厂商补丁；**运行时待验证**包括监听器开关、输入过滤策略、IME 实现、默认资源覆盖与应用自绘。所以表里出现一个类，不等于它在所有设备上无条件启用。

一条事件至少有三个完成点。第一个：系统把它成功 publish 到 socket，随后记入 waitQueue。第二个：应用责任链走完，回了 FINISHED。第三个：业务 click 执行、画面显示。PerformClick 可能排在 UI 队列后面，画面还要经过遍历、RenderThread 与合成，所以第二个完成点不能证明第三个也完成了。反过来也不成立：即使窗口已有一帧静态画面，新的 key 仍可能卡在 IME 异步 Stage。

还有三组对象容易混。设备层的 RawEvent 不是应用的 KeyEvent；dispatcher 的 EventEntry/DispatchEntry 不是 Java 的 QueuedInputEvent；ViewGroup 的 TouchTarget 不是系统按窗口维护的 TouchState。它们分别解决三件事：设备语义、跨连接派发、树内手势归属。某一层有 target，不能直接推导另一层也必有 target。

## Reader与监听器链：先构造下游，再交给上游

当前 InputManager 的构造顺序是从 dispatcher 往 reader 方向逐层包起来：每个组件在构造时拿到一个下游 InputListener 引用。而**事件的实际流动方向**是反过来的：Reader → UnwantedInteractionBlocker → PointerChoreographer → InputProcessor → 可选的 InputDeviceMetricsCollector → InputFilter → InputDispatcher；中间还可以再包 TracedInputListener。写这条链要按实际构造关系来，不能照抄相邻源码的注释——注释描述的 Filter 位置与这个构造顺序并不一致。

Reader 启动之前，这些下游对象就已经构造好了。InputReader 收到 event 后向 mNextListener 通知；Blocker（UnwantedInteractionBlocker）可以处理不希望的交互；PointerChoreographer 负责协调指针；Processor 处理输入语义；Collector 收集指标；Filter 按自己的过滤能力处理；最后 dispatcher 接收标准的 Notify 参数。各层的细部行为和开关不是本篇对所有设备的统一承诺；要确认某层是否启用，得看实际构造和 flags。

这条监听器链和应用里的 InputStage 链不是同一个责任链。前者在系统侧，传递的是标准化通知；后者在应用里，处理的是同一个 QueuedInputEvent，而且可以异步 DEFER 之后再续派。两套在图上名字相似，但不要拿「七级 Stage」去描述 Reader 到 Dispatcher 这一段。

::: {.diagram caption="系统监听器链由构造关系连接；事件方向与对象构造方向相反"}
```mermaid
flowchart LR
  R["InputReader<br/>已有下游listener"] --> U["UnwantedInteractionBlocker"]
  U --> P["PointerChoreographer"]
  P --> X["InputProcessor"]
  X --> M{"metrics编译开关？"}
  M -->|启用| C["InputDeviceMetricsCollector"]
  M -->|未启用| F["InputFilter"]
  C --> F
  F --> D["InputDispatcher<br/>notifyKey / notifyMotion"]
  T["TracedInputListener包装<br/>可在相邻阶段间记录"] -.-> X
```
:::

# 流程 1：应用与 dispatcher 建链接

**前提**：这里讨论的是需要普通输入通道的 View 窗口。开始时，ViewRootImpl、根 View、IWindow 客户端和窗口属性都已创建，但 WMS 还没有这个窗口的完整 WindowState 和输入 Connection。带 FLAG_INPUT_FEATURE_NO_INPUT_CHANNEL 的窗口、windowless、monitor、NativeActivity 或其它特殊路径，不能机械套进这八步。

## 建链八步：创建对象与传递FD并非同一件事

**第1步，客户端声明需要接收端。** `ViewRootImpl.setView()` 在需要通道时创建一个 Java InputChannel 占位对象，把它作为 addToDisplayAsUser 的 out 参数传下去。注意：这个 Java 对象不是「客户端先造了 socketpair」——底层 FD 还要等服务端填回来。此时 ViewRoot 也已有自己的 W 对象，作为 IWindow 传给系统。

**第2步，Session进入WMS窗口添加。** WMS 校验 display、窗口 token、权限和重复添加，然后创建并挂载 WindowState。到这一步，WindowState 已持有 IWindow 客户端和布局属性，后面才能给连接起名字、把 input token 映射回窗口。如果这次添加失败了，就不能假定后面的 receiver 一定存在。

**第3步，WindowState向IMS请求通道。** `WindowState.openInputChannel(outInputChannel)` 调 `mInputManager.createInputChannel(name)`，经过 Java/JNI 一路到 InputDispatcher。别把 WindowState 当成 socket 读写循环：它管的是窗口身份和生命周期，真正持有输入 Connection 的是 native dispatcher。

**第4步，native造一对Unix域socket。** `InputChannel::openInputChannelPair()` 调 socketpair，类型是 AF_UNIX/SOCK_SEQPACKET，这种类型会保留消息边界。两个 InputChannel 使用同一个连接 token，各自持有一端 FD。`InputChannel::create()` 把 FD 设成 O_NONBLOCK。注意：FD 是内核端点的句柄，不是 input token 本身；两个进程里 FD 的整数值也不需要相同。

**第5步，server端注册进dispatcher。** `createInputChannel()` 在锁内取 server token，用 serverChannel 和 handleReceiveCallback 建立 Connection。ConnectionManager 负责让 server fd 进入 dispatcher 的 Looper——既用来识别对端的回执，也用来管理连接故障。server 端由系统持有；函数返回的是 clientChannel，不会把两端都交给应用。

**第6步，WMS保存身份映射并回填客户端端点。** WindowState 记录 mInputChannelToken、写入 InputWindowHandle，并用 mInputToWindowMap 建立 input token 反查 WindowState 的映射。随后 channel.copyTo(outInputChannel) 把端点填给调用方，再释放本地的临时持有。copy、parcel 传递和 dispose 都只是所有权操作，不代表连接已经拆掉。

**第7步，Binder reply跨进程传FD和token。** addToDisplayAsUser 正常返回后，客户端的 outInputChannel 就拥有了接收端 FD。Binder 在这一步扮演的角色是**控制平面/句柄交接**，不是以后每条 MotionEvent 的运输通道。FD 传过去之后指向同一个 socket 端点，不是靠整数值在另一个进程里猜一个 FD。

**第8步，receiver接入ViewRoot所属Looper。** `new WindowInputEventReceiver(channel, Looper.myLooper(), renderer)` 创建接收器；nativeInit 建立 NativeInputEventReceiver/InputConsumer，并把 client fd 交给 MessageQueue 对应的 Looper 监听。只有到了这里，fd 就绪才能驱动 consumeEvents 和 Java 回调。通道建好了，仍不代表窗口已被 SF 输入快照选中，更不代表窗口已获焦。

### 四种token究竟在哪一层消费

| 身份 | 典型对象/字段 | 谁拿它查什么 | 不应当怎样混用 |
|---|---|---|---|
| input channel token | `mInputChannelToken`、InputChannel.getToken | dispatcher找Connection；WMS的mInputToWindowMap找WindowState | 不是Activity身份token |
| IWindow Binder | `ViewRootImpl.W`、`mClient.asBinder()` | WMS的mWindowMap与客户端窗口控制 | 不是应用View节点token，也不等于input token |
| Activity/WindowToken身份 | 顶级Activity窗口attrs.token、ActivityRecord的token | 窗口归属校验、Activity/WindowToken容器定位 | 不能拿来直接找socket Connection |
| 子窗口parent身份 | 应用子窗口attrs.token指父IWindow | 父子WindowState挂载和约束 | 属性名同叫token，语义不等于顶级Activity attrs.token |

这四种身份是链路上各自独立的「合同」，不是同一个 IBinder 换了四种叫法。一个 Activity 可以有多个窗口，每个普通窗口又可以有自己的输入 Connection。所以「Activity token 一致」不能证明焦点事件或触摸发给了同一个窗口。

::: {.diagram caption="建链后的身份和所有权：窗口映射、连接token和FD端点分开"}
```mermaid
flowchart TB
  A["Activity token / attrs.token"] --> AR["ActivityRecord / WindowToken"]
  I["客户端IWindow Binder"] --> WM["mWindowMap"] --> WS["WindowState"]
  AR --> WS
  WS --> IT["mInputChannelToken"]
  IT --> MP["mInputToWindowMap反查WindowState"]
  IT --> CN["ConnectionManager<br/>Connection"]
  CN --> SF["server fd：dispatcher Looper"]
  SF <-->|socketpair，同一连接| CF["client fd：应用Looper"]
  CF --> R["NativeInputEventReceiver / InputConsumer"]
  B["Binder reply传client FD及token"] --> CF
```
:::

### 为什么焦点切换不重建channel

Connection 跟着普通窗口的生命周期走。窗口在前台后台、focused 状态之间切换时，通常只是更新输入窗口信息和焦点请求。如果每次焦点变化都重建 socket，就得迁移未完成的 seq、旧手势目标和 waitQueue，还会增加 FD 和状态竞争。当前机制的做法是：连接身份靠 input token 保持不变，是否成为目标靠输入快照/focus resolver 更新；只有窗口真正移除，才安排 dispose/remove 通道。

上面的八步是对象建立链，下面的时序图用于快速查阅同一过程。

:::{.diagram caption="输入通道建立时序"}
```mermaid
sequenceDiagram
  autonumber
  participant App as ViewRootImpl(应用进程)
  participant WMS as WindowManagerService
  participant IMS as InputManagerService/JNI
  participant Dsp as InputDispatcher
  App->>WMS: setView → mWindowSession.addToDisplayAsUser<br/>(outInputChannel)
  WMS->>IMS: WindowState.openInputChannel<br/>→ createInputChannel(name)
  IMS->>Dsp: NativeInputManager::createInputChannel
  Dsp->>Dsp: InputChannel::openInputChannelPair<br/>(socketpair AF_UNIX SOCK_SEQPACKET)
  Dsp->>Dsp: ConnectionManager::createConnection<br/>server fd 加入 dispatcher looper
  Dsp-->>IMS: 返回 clientChannel
  IMS-->>WMS: clientChannel（同进程 Java/JNI 返回）
  WMS-->>App: channel.copyTo(outInputChannel)<br/>(Binder reply 回填)
  App->>App: new WindowInputEventReceiver(channel, 主Looper)
  App->>App: nativeInit → Looper.addFd(client fd)
```
:::

| 步骤 | 方法 | 做了什么 |
|---|---|---|
| 1 | `ViewRootImpl.setView` → `mWindowSession.addToDisplayAsUser` | 挂窗口，同时声明需要输入通道（out 参数） |
| 2 | `WindowState.openInputChannel` → `createInputChannel` | WMS 发起建链 |
| 3 | `NativeInputManager::createInputChannel` → `InputChannel.openInputChannelPair` | `socketpair(AF_UNIX, SOCK_SEQPACKET)`：server fd 留 dispatcher |
| 4 | `ConnectionManager.createConnection` | server fd 注册进 dispatcher Looper |
| 5 | `channel.copyTo(outInputChannel)` | client fd + token 经 Binder 交给应用 |
| 6 | `new WindowInputEventReceiver(channel, Looper)` → `nativeInit` | client fd 接入主线程 Looper |

**源码摘录**（`WindowState.openInputChannel`，原文节选）：

```java
String name = getName();
InputChannel channel = mWmService.mInputManager.createInputChannel(name);
mInputChannelToken = channel.getToken();
mInputWindowHandle.setToken(mInputChannelToken);
mWmService.mInputToWindowMap.put(mInputChannelToken, this);
channel.copyTo(outInputChannel);
channel.dispose();
```

**四种身份不要串线**：输入 token（标识连接）、`mClient.asBinder()` / `ViewRootImpl.W`（标识窗口）、`attrs.token`（标识 Activity）、子窗口 `attrs.token`（指父 IWindow）。InputDispatcher 用输入 token 找 Connection，WMS `mInputToWindowMap` 反查 WindowState，`mWindowMap` 却用 IWindow。它们不是同一个 token 的别名。

::: {.callout .ok}
**关键结论**：普通窗口添加时 WMS 让 dispatcher 造 socketpair，client fd 经 Binder 交给应用。事件正向、FINISHED 反向。焦点切换不重建通道。显式移除或断开都可结束连接。
:::

# 流程 2：事件从内核到系统派发

## 阶段1：EventHub等设备FD，Reader消费RawEvent

开始时，InputManager 已创建 reader/dispatcher 和监听器链并启动线程，EventHub 也已发现设备并维护其 FD。`InputReader.loopOnce()` 向 EventHub 要事件；EventHub 在就绪等待中阻塞着，等设备 FD 就绪后 read 原始 input_event，形成 RawEvent。epoll 等待不是不停的忙循环，也不是应用主动去读设备。

一个 RawEvent 通常还不足以构成应用侧完整的 MotionEvent。设备协议里包含键位、轴值、接触点槽位以及 SYN 同步边界。InputDevice 把事件交给对应的 Mapper；Mapper 维护设备状态，生成 NotifyKeyArgs/NotifyMotionArgs。KeyboardInputMapper 把扫描码、布局等翻译成键语义；TouchInputMapper 维护触点、动作、坐标变换和设备上下文。所谓「内核一条事件直达 onClick」的说法，跳过了这最重要的语义重建。

Reader 通过 mNextListener 把标准通知交给已经构造好的系统监听器链。此阶段还没选定哪个应用窗口，还没建立应用的 Java KeyEvent，也没有 FINISHED 回执对象。下一阶段，dispatcher 收到 notify 参数后再创建系统的 EventEntry。

## 阶段2：策略与inbound，不把通知函数当作完整派发

`InputDispatcher.notifyKey/notifyMotion` 负责必要的校验、策略处理和入队。注意：常见的 notify 路径并不会在 Reader 的调用栈里直接执行应用回调。对 key 来说，interceptKeyBeforeQueueing 会给出 policyFlags，例如是否 PASS_TO_USER。事件入 mInboundQueue，需要时 wake dispatcher，让调度线程继续干活。

dispatchOnce 取出当前 pending 事件，处理命令和超时；dispatchOnceInnerLocked 选择 key/motion 等分支。没有 PASS_TO_USER、或命中其它丢弃原因时，用户派发可能到这里就停了。进队前 policy 和派发前 policy 是两回事：前者决定唤醒、放行这类早期语义；后者执行时已经知道目标窗口，可以决定消费或延迟。不要把二者合并说成「Activity 前的一次拦截」。

系统 policy 回调还有释放/重取 dispatcher 锁、post command 等安排，所以不能把源码图里的一个箭头理解成整条链都在同一把锁里同步跑完。耗时的 policy 或延迟策略可以让事件停在「尚未发布」；这和「应用已收到但未 FINISHED」的 waitQueue 超时，是两个不同阶段的卡点。

## 阶段3：窗口输入快照与焦点请求来自不同信息

WMS 维护 WindowState；InputMonitor 把输入 token、区域、flags、变换等写进 SurfaceControl.Transaction。SF 汇总最终图层 Z 序、裁剪、可见性和输入属性，再通过 WindowInfosListener 等路径通知 dispatcher。`onWindowInfosChanged/setInputWindowsLocked` 就在这时更新 dispatcher 持有的窗口信息。输入命中用的是这份已经到达的快照，不是每次 DOWN 都同步跨进程去问 WMS。

焦点窗口的请求走另一条路：经 InputMonitor 的 focused-window 事务进入输入系统；focused application 也单独下发。两个概念要分开：应用锚点表示「预期哪个应用该拥有可聚焦窗口」；实际 focused window 表示当前能投递 key 的窗口。新 Activity 已经成为 focused app、但窗口尚未注册，正是「无焦点窗口等待」的重要状态——不能看到「应用已前台」就说按键能立即送达。

快照更新有时序边界：WMS 树变化、SF 接收事务、listener 通知、dispatcher 应用窗口集合，这是四个不同的完成点。刚显示一个浮层，不代表同一时刻的 DOWN 已经按最新几何去命中。排查穿透问题时，应同时看窗口输入 flags、touchable region 和快照时序，不能只看截图。

## 阶段4：key查焦点，pointer查命中并保存手势状态

key 通过 findFocusedWindowTargetLocked 定位目标 display 的焦点窗口，然后执行派发前 policy。系统按键并不是无条件只属于应用：HOME/POWER 等可能被 policy 消费，BACK 也可能被客户端的预测返回链处理。这一步的选择不用任何 View 的坐标；View 内的焦点要到应用侧才决定。

pointer DOWN 走命中路径：按窗口快照选目标，检查可触摸性、遮挡安全等条件，建立 TouchState 和目标窗口的指针归属。之后普通的 MOVE/UP 都用保存的手势目标，不是手指每次移到另一个窗口就自动改投。窗口消失、转移手势、pilfer、显式取消、拆分多目标等情形另有规则，所以不能把「保存目标」说成永不改变。

非 pointer 的 motion 还有其它分支，比如导航设备的 motion、鼠标相关动作和 display 路由。本文主图里「motion 走命中」专指普通 pointer 手势，不是所有 MotionEvent 都按手指坐标找窗口。

## 阶段5：每Connection创建DispatchEntry并非阻塞publish

一个系统 EventEntry 可以派给一个或多个 InputTarget。dispatcher 为每个目标连接准备一个 DispatchEntry，编码时把目标变换、flags、指针拆分等信息写进去，然后排入 Connection.outboundQueue。系统的全局 inbound 和每连接的 outbound 是两个层次：前者还在等全局处理；后者已经分配了目标，但尚未成功发送。

`startDispatchCycleLocked()` 调 InputPublisher.publishKeyEvent/publishMotionEvent 等，通过 InputChannel.sendMessage 非阻塞地写 socket。写成功后，事件从 outbound 移到 waitQueue，并记录 deliveryTime、timeout/AnrTracker。如果碰到 WOULD_BLOCK，不能把它登记成「应用已经处理一半」——事件还没完成 publish，要保留待发送状态，按连接/恢复机制继续推进。连接损坏则另走 abort/remove 清理。

waitQueue 不是「等一个结束才允许下一个」的单事件锁。多个事件可以都已发布、都在等回执；socket 缓冲有限，应用慢时还会形成 backpressure。ANR 记账按连接和 seq 关联未完成事件，不要用一个笼统的「触摸卡了」时间戳去替代。

::: {.diagram caption="三类队列的移动：未选目标、未成功发送、已发送未回执"}
```mermaid
flowchart LR
  N["notifyKey / notifyMotion"] --> I["mInboundQueue<br/>系统事件待处理"]
  I --> P["mPendingEvent<br/>策略/焦点/命中裁决"]
  P --> T["InputTarget集合<br/>每目标创建DispatchEntry"]
  T --> O["Connection.outboundQueue<br/>待publish"]
  O --> S{"非阻塞send结果"}
  S -->|成功| W["Connection.waitQueue<br/>登记seq与ANR超时"]
  S -->|WOULD_BLOCK| O
  S -->|断链/错误| A["abortBrokenDispatchCycle<br/>取消、清连接状态"]
  W --> F["FINISHED(seq,handled)<br/>消费回执命令"]
  F --> C["摘waitQueue/AnrTracker<br/>未消费key可进入fallback处理"]
```
:::


:::{.diagram caption="系统侧输入管线时序"}
```mermaid
sequenceDiagram
  autonumber
  participant H as EventHub
  participant R as InputReader
  participant D as InputDispatcher
  participant P as PhoneWindowManager
  participant W as 目标窗口(应用)
  H->>R: loopOnce → getEvents<br/>(epoll_wait + read /dev/input)
  R->>R: InputDevice.process → InputMapper<br/>产出 NotifyKeyArgs / NotifyMotionArgs
  R->>D: 监听器链 → notifyKey / notifyMotion
  D->>P: interceptKeyBeforeQueueing (按键进队前)
  P-->>D: policyFlags（标记是否放行用户）
  D->>D: enqueueInboundEventLocked (mInboundQueue)
  D->>D: dispatchOnce → dispatchOnceInnerLocked<br/>无 PASS_TO_USER 时 POLICY 丢弃
  alt KEY
    D->>D: dispatchKeyLocked → findFocusedWindowTargetLocked
    D->>P: interceptKeyBeforeDispatching (派发前)
  else MOTION
    D->>D: dispatchMotionLocked → 命中测试选 touch target
  end
  D->>W: startDispatchCycleLocked → InputPublisher.publish*<br/>→ InputChannel::sendMessage (socket)
  W-->>D: FINISHED (回执, handleReceiveCallback)
```
:::

| 步骤 | 方法 | 做了什么 |
|---|---|---|
| 1 | `EventHub.getEvents` → `epoll_wait` → `read` | 从 `/dev/input` 读原始事件 |
| 2 | `InputReader.loopOnce` → `InputDevice.process` → Mapper | 翻译：键盘出 `NotifyKeyArgs`，触摸出 `NotifyMotionArgs` |
| 3 | 监听器链 → `notifyKey` / `notifyMotion` | 通知 dispatcher |
| 4（key） | `interceptKeyBeforeQueueing` | **第一次安检**：标记是否放行用户 |
| 5 | `enqueueInboundEventLocked` + `mLooper->wake()` | 入 `mInboundQueue`，唤醒 dispatcher 线程 |
| 6 | `dispatchOnce` | 出队、dispatch、processAnrsLocked |
| 7（key） | `dispatchKeyLocked` → `findFocusedWindowTargetLocked` | key 走**焦点** |
| 7（motion） | `dispatchMotionLocked` → `findTouchedWindowTargets` | 新 DOWN 等按快照命中，后续用保存的 TouchState |
| 8 | `startDispatchCycleLocked` | 非阻塞 publish → waitQueue + ANR 记账 |

**输入窗口命中从哪来？**

1. `InputMonitor.setInputWindowInfoIfNeeded` 把 token、区域、flags 写入 `SurfaceControl.Transaction`
2. SF 结合最终图层层级、变换、可见性生成快照，通知 dispatcher
3. `InputDispatcher.onWindowInfosChanged` → `setInputWindowsLocked` 更新每 display 的 `mWindowInfos`

**key 和 pointer touch 在系统侧的三点差异**

| 维度 | KEY | pointer touch |
|---|---|---|
| 目标查找 | 焦点窗口 | 命中 + 保存指针目标 |
| 策略 | 进队前标记 + 派发前消费/fallback | 非交互态有唤醒/放行策略 |
| ANR | waitQueue 超时 + 无焦点窗口等待 | 同样按连接记账 |

# 流程 3：应用侧 key 责任链

事件正向通过 socket 到达应用后，下面按一条**最终要进 View 树、前面都没被消费的普通 key** 连续展开。开始时，WindowInputEventReceiver、NativeInputEventReceiver/InputConsumer、ViewRoot Handler 和七级 Stage 都已建立；责任链不是每次 key 抵达时才 new 一遍。

## Key的十二步：同一个事件如何推进

**第1步，fd就绪触发native消费。** 应用 Looper 发现 client fd 可读，进入 NativeInputEventReceiver.consumeEvents；InputConsumer.consume 读取 InputMessage、生成对应的 native 事件，再经 JNI 创建并传递 Java InputEvent。设备原始 RawEvent 已在系统侧翻译完，这里消费的是标准化消息，不会重新解析 /dev/input。

**第2步，receiver登记序号并交给ViewRoot。** Java InputEventReceiver 把 InputEvent 的应用 sequence number 关联到 native 传输 seq；WindowInputEventReceiver.onInputEvent 把事件交给 enqueueInputEvent。这两套序号的映射稍后 ACK 要用。不能拿 Java 对象 hash 或 device scanCode 当 Connection 的回执 seq。

**第3步，创建QueuedInputEvent并进入待处理链。** ViewRoot 为该事件持有 event、receiver、flags，加入 mPendingInputEventHead/tail 链表。需要时安排处理，也可能在就绪路径上立即处理。`doProcessInputEvents()` 取出队列项，再交给 deliverInputEvent。进了应用的 pending 队列不等于 View 收到了事件——这里仍可能在等主线程已有的任务。

**第4步，选择Stage入口并处理待更新window focus。** `deliverInputEvent()` 依据 FLAG_UNHANDLED 选 Synthetic，依据 shouldSkipIme 选 EarlyPostIme，否则选 mFirstInputStage。它在 stage.deliver 之前，先处理 pending window focus。普通 key 从 NativePreIme 开始；带 FLAG_DELIVER_POST_IME 的新 key 不会重跑原来的 IME 分支。这是入口选择，不是「七级无条件全跑」。

**第5步，NativePreIme处理native输入队列与BACK条件。** 有 NativeActivity/InputQueue 相关回调时，事件可以异步交给原生逻辑；没有就很快 forward。BACK 还可能在当前的预测返回/兼容 flags 条件下被 OnBackInvokedDispatcher 处理或截断。所以不要把任何 KEYCODE_BACK 都写成必经 Activity.onKeyDown——开关和 callback 状态会影响路径。

**第6步，ViewPreIme给View树前置机会。** 它调用 dispatchKeyEventPreIme，比如编辑控件在 IME 之前先感知相关键。这一级返回 handled 就结束默认的后续处理；不是说之后 Activity 还能无条件再收到一次。pre-IME 只针对 key，普通 pointer 不从这一级开始。

**第7步，ImeInputStage决定同步还是DEFER。** mImeFocusController.onProcessImeInputStage 把事件交给 IME 相关逻辑。三种结果：DISPATCH_HANDLED 直接 FINISH_HANDLED；DISPATCH_NOT_HANDLED 直接 FORWARD；DISPATCH_IN_PROGRESS 返回 DEFER，AsyncInputStage 把这个 QueuedInputEvent 记为 FLAG_DEFERRED、保留在队列里。此刻应用还没向系统回原事件的 FINISHED。

**第8步，异步回调续原事件。** InputMethodManager.FinishedInputEventCallback.onFinishedInputEvent(token,handled) 里的 token 就是原来的那个 QueuedInputEvent。handled 为 true 时调 finish(q,true)，为 false 则 forward(q)，从当前 Stage 的后段继续；不是重新 enqueue 一份原 KeyEvent、再穿一次 IME。AsyncInputStage 清掉 DEFERRED，同时避免同 device 的后续事件越过前面还 pending 的事件；不同 device 有各自的顺序边界，不能凭异步回调的先后猜成全局绝对 FIFO 处理。

**第9步，EarlyPostIme处理TouchMode及fallback前置。** checkForLeavingTouchModeAndConsume 先按模式、action、KEEP、导航/typing 判定。系统同步请求后本地恢复 focus 为 true 时，导航 key 在这里结束；typing 的请求退出但继续往下走。当前车机还配合了 idle-wake 追踪，所以首键在这里结束，不一定代表 View 拒收。未结束时执行 fallback preDispatch 等，然后继续到 NativePostIme。

**第10步，NativePostIme后进入ViewPostIme。** NativePostIme 可以交给 native queue 并 DEFER；普通 View 路径直接 forward。ViewPostIme 先处理未消费 key 追踪；当前项目在树分发之前还执行 DpadFocus idle 活动/唤醒消费、确认键反馈等扩展。之后 mView.dispatchKeyEvent 把事件送进 DecorView、Window.Callback、Activity、子 View 树。树里 OnKeyListener 先于 KeyEvent.dispatch；focused child 链决定谁先处理——Activity.onKeyDown 并不是每个 key 必达的统一终点。

**第11步，未消费才尝试树外兜底与Synthetic。** View 树没处理时，还可以尝试 unhandled-key、快捷键、fallback event handler 和方向/组 focus navigation；具体走哪个分支由 key/action/modifier 决定。最后 Synthetic 能把某些未处理的 motion 生成 fallback key。普通已处理的 key 不会继续这些 onProcess 逻辑，也不会为了凑「七级流程」再执行一次 Synthetic 的转换。

**第12步，到链尾才finishInputEvent。** 任意一个 Stage 的 finish 只是给 q 标上 FLAG_FINISHED 和 handled，然后向下游传。下游的 deliver 看到 FINISHED 就直接 forward、不再 onProcess；直到 mNext 为空，才调用 ViewRoot.finishInputEvent，交给 receiver 回 native。到这里，原输入协议就算结束了；某个 View 刚 post 的 PerformClick 可能还没执行。最后 native 的发送还可能因非阻塞 socket 暂存，不能把 Java 调 nativeFinish 等同于系统已经收到 ACK。

## Ime同步结果、原事件续派和IME新键必须分三列

| 情形 | 原QueuedInputEvent怎么办 | 接下来的入口/完成点 | 不应推导 |
|---|---|---|---|
| 同步HANDLED | 标finished handled并向链尾传 | receiver回原seq | 不再让原key进View树 |
| 同步NOT_HANDLED | 原q继续forward | EarlyPostIme以后 | 不创建一个“IME转发新键” |
| IN_PROGRESS后handled=true | 原q解除等待后finish | 同一原seq的FINISHED | callback返回不表示新文字帧已显示 |
| IN_PROGRESS后handled=false | 原q从IME后继续 | 原event对象语义继续派发 | 不从NativePreIme重跑原q |
| IME经InputConnection发送KeyEvent | 创建另一条软件key路径 | 可能通过dispatchKeyFromIme、POST_IME入口 | 新key与原硬件key不是同一q/seq |
| IME直接commitText | 文本编辑协议 | 不必有KeyEvent或七级key链 | 不把所有文字输入理解成KEYCODE字符 |

IME 新键可能带 KEEP_TOUCH_MODE 等 flags，但不是「来自软键盘就一定有某个 flag」。排查时应记录实际 flags。原硬件 key 已被 IME 消费，IME 随后发送新 key 或提交文本；这并不会把原输入的 FINISHED 拖到文字显示之后，它们不是同一个协议。

::: {.diagram caption="IME异步分叉：原事件回调续后段，新键另选post-IME入口"}
```mermaid
sequenceDiagram
  participant S as ImeInputStage
  participant I as IME/IMM
  participant A as AsyncInputStage队列
  participant P as EarlyPostIme及后段
  participant V as ViewRoot接收新IME键
  S->>I: dispatch原event，token=原q
  alt 同步HANDLED
    I-->>S: HANDLED
    S->>P: finished标志向链尾传
  else 同步NOT_HANDLED
    I-->>S: NOT_HANDLED
    S->>P: forward原q
  else IN_PROGRESS
    I-->>S: IN_PROGRESS
    S->>A: DEFER原q，保留receiver/seq
    I-->>S: onFinishedInputEvent(原q,handled)
    S->>A: 清DEFERRED，按device顺序解阻塞
    S->>P: handled则finished，否则继续原q
  end
  I->>V: 另行sendKeyEvent/dispatchKeyFromIme
  V->>P: 新q，POST_IME入口；不是原q重新穿IME
```
:::

## FINISHED怎样穿过责任链

下面原样节选自 InputStage.finish。关键在最后的 forward：finish 结束的是「处理资格」，不是立刻从任意 Stage 直接把 seq 发给 dispatcher。

```java
        protected void finish(QueuedInputEvent q, boolean handled) {
            q.mFlags |= QueuedInputEvent.FLAG_FINISHED;
            if (handled) {
                q.mFlags |= QueuedInputEvent.FLAG_FINISHED_HANDLED;
            }
            forward(q);
        }
```

InputStage.deliver 先检查 FLAG_FINISHED：命中就 forward，跳过 shouldDrop/onProcess；到了链尾 onDeliverToNext 才真正 finishInputEvent。AsyncInputStage.forward 还有同 device 的排队规则，不能用「finish 立刻越过全部等待」抹掉异步队列。没有 receiver 的内部/合成事件不回某个硬件 seq，由各自的回收逻辑处理。

::: {.diagram caption="Stage处理结束与连接ACK分离：标记仍沿链到尾部"}
```mermaid
flowchart LR
  X["任意Stage onProcess<br/>决定handled"] --> F["finish(q,true)<br/>置FINISHED/HANDLED"]
  F --> N["下游deliver看到FINISHED<br/>只forward，不再onProcess"]
  N --> T["链尾onDeliverToNext<br/>finishInputEvent(q)"]
  T --> R{"q有receiver？"}
  R -->|是| J["receiver.finishInputEvent<br/>Java seq映射native seq"]
  R -->|否| C["内部事件回收<br/>不回不存在的传输seq"]
  J --> A["native待发送Finish<br/>socket反向ACK"]
```
:::

上面的十二步解释推进、状态和回调，下图用于定位每一级的分叉。

:::{.diagram caption="应用侧按键责任链"}
```mermaid
flowchart TB
  RCV["WindowInputEventReceiver.onInputEvent"] --> EQ["enqueueInputEvent<br/>(mPendingInputEventHead 链表)"]
  EQ --> DEL["doProcessInputEvents → deliverInputEvent"]
  DEL --> NP["NativePreImeInputStage<br/>native queue / BACK 预拦截"]
  NP --> BK{"BACK callback/兼容条件<br/>是否在此结束?"}
  BK -->|是| OBD["finish handled<br/>后段不再 onProcess"]
  BK -->|否| S1["ViewPreImeInputStage<br/>dispatchKeyEventPreIme"]
  S1 --> S2["ImeInputStage<br/>dispatchInputEvent 可 defer"]
  S2 --> S3["EarlyPostImeInputStage<br/>触摸模式/预派发"]
  S3 --> NPI["NativePostImeInputStage"]
  NPI --> S4["ViewPostImeInputStage.processKeyEvent<br/>mUnhandledKeyManager.preViewDispatch"]
  S4 --> DK["mView.dispatchKeyEvent"]
  DK --> DEC["DecorView.dispatchKeyEvent<br/>(panel shortcut 优先)"]
  DEC --> ACT["Activity.dispatchKeyEvent<br/>(onUserInteraction)"]
  ACT --> SD["PhoneWindow.superDispatchKeyEvent<br/>→ super.dispatchKeyEvent"]
  SD --> VK["View.dispatchKeyEvent"]
  VK --> KL{"onKeyListener.onKey<br/>返回 true?"}
  KL -->|是| OK1["消费, 链路终止"]
  KL -->|否| KD["KeyEvent.dispatch<br/>(DispatcherState)"]
  KD --> OKD["onKeyDown / onKeyUp<br/>长按依 DispatcherState tracking"]
  OKD -->|true| OK1
  OKD -->|false| UK["unhandled-key → shortcut → fallback<br/>→ 焦点/组导航 → Synthetic"]
```
:::

责任链的完整顺序：**NativePreIme → ViewPreIme → Ime → EarlyPostIme → NativePostIme → ViewPostIme → Synthetic**。最后一段的具体类名是 `SyntheticInputStage`，负责对符合条件的未消费输入做合成/兜底，不是每个事件都会重做的一段。三个 Native/IME 等待段用 AsyncInputStage 实现，异步完成后靠回调继续。

**FINISHED 表示输入协议处理结束**，不等待 PerformClick Runnable、后台工作或 SF 上屏。

# 流程 4：应用侧 touch 责任链 + 短按/长按/onClick

普通 pointer touch 从 EarlyPostIme 开始，跳过 pre-IME/IME：

1. `ViewPostImeInputStage`：手写预启动先行（可截断），否则进 `dispatchPointerEvent`
2. `DecorView.dispatchTouchEvent`：预测返回进行中可能改 CANCEL 以结束旧手势
3. `Activity.dispatchTouchEvent`：`onUserInteraction()` → `superDispatchTouchEvent`
4. `ViewGroup.dispatchTouchEvent`：DOWN 或已有 target 时问 `onInterceptTouchEvent`；拦截则给旧 target 发 CANCEL 并接管
5. 未拦截 → 按绘制/Z 序命中子 View，`dispatchTransformedTouchEvent`
6. `View.dispatchTouchEvent`：安全过滤 → `onTouchListener` → `onTouchEvent`
7. `onTouchEvent` DOWN：建 pressed/长按计时状态
8. 长按超时：`CheckForLongPress.run` → `performLongClick`；listener/context menu/tooltip 最终 handled=true 才设 `mHasPerformedLongPress`
9. `onTouchEvent` UP：合格才 `post(PerformClick)` → `performClick` → `onClick`

:::{.diagram caption="应用侧触摸责任链"}
```mermaid
flowchart TB
  P["ViewPostImeInputStage.processPointerEvent"] --> DP["mView.dispatchPointerEvent"]
  DP --> DEC["DecorView.dispatchTouchEvent"]
  DEC --> ACT["Activity.dispatchTouchEvent<br/>(onUserInteraction)"]
  ACT --> VG["ViewGroup.dispatchTouchEvent"]
  VG --> Q{"DOWN 或<br/>mFirstTouchTarget != null?"}
  Q -->|是| IC["onInterceptTouchEvent"]
  Q -->|否| SELF["intercepted = true<br/>自己当 View 消化"]
  IC -->|true| CAP["给旧 target 发 ACTION_CANCEL<br/>(dispatchTransformedTouchEvent)"]
  IC -->|false| HIT["DOWN 等新目标查找；后续用保存 target<br/>dispatchTransformedTouchEvent"]
  HIT --> CV["child.dispatchTouchEvent"]
  CV --> VT["View.dispatchTouchEvent"]
  VT --> TL{"onTouchListener.onTouch<br/>返回 true?"}
  TL -->|是| C1["消费"]
  TL -->|否| OTE["View.onTouchEvent"]
  OTE -->|true| C2["若整体 DOWN dispatch 为 true<br/>父容器建立 child target"]
  OTE -->|false| UPT["上抛父级<br/>→ Activity.onTouchEvent 兜底"]
```
:::

**监听器回调顺序**（enabled、clickable、已命中消费 DOWN、无取消、listener 每次返回 false）：

```text
onTouch(DOWN) → onTouchEvent(DOWN) → 建 pressed/计时状态
若有长按且有效：performLongClick
onTouch(UP) → onTouchEvent(UP) → 合格 post(PerformClick)
PerformClick 执行 → performClick → onClick
```

**onTouch 与 onClick 的互动**

| 组合 | 结果 |
|---|---|
| `onTouch` 每个事件返回 true | 每次都绕过默认 onTouchEvent；不会自动获得 click/长按 |
| `onTouch` DOWN true、UP false | UP 可进默认，但 DOWN 未初始化 pressed/长按状态，通常不会 click |
| `onTouch` DOWN false、UP true | UP **不进 onTouchEvent**，不会排 click；遗留长按检查 |
| 长按处理 `performLongClick` 返回 true | 抑制随后的 click |
| `onLongClick` 返回 false | 还会试 context menu/tooltip；全不处理时 UP 仍可能 click |
| MOVE 滑出边界 | 撤长按、清 pressed，UP 不 click |
| 父接管 / CANCEL | 清手势状态；CANCEL 不是 UP，不手工触发 click |

时间参数：

| 参数 | AOSP 常量 | 作用 |
|---|---|---|
| `TapTimeout` | 100ms | 滚动容器内 PREPRESSED→PRESSED 缓冲 |
| `LongPressTimeout` | 400ms（core setting 可覆盖） | 长按检测超时 |
| `PressedStateDuration` | 64ms | UP 后按压态消退延迟 |

:::{.diagram caption="短按与长按时序"}
```mermaid
sequenceDiagram
  autonumber
  participant U as 用户手指
  participant V as View.onTouchEvent
  participant H as 主线程 Handler 队列
  U->>V: ACTION_DOWN
  V->>H: postDelayed(CheckForLongPress, ~400ms)
  alt 合格 UP 在长按消费前到达
    U->>V: ACTION_UP（listener 未消费）
    V->>H: 撤长按检查 + post(PerformClick)
    H->>V: PerformClick → performClick → onClick
  else 长按检查有效且超时
    H->>V: CheckForLongPress.run
    V->>V: performLongClick（listener/context menu/tooltip）
    U->>V: ACTION_UP
    Note over V: 最终 handled=true 才抑制默认 click；false 仍可能 click
  end
```
:::

**源码摘录**（`View.onTouchEvent` 的 click 排程，原文节选）：

```java
                                if (mPerformClick == null) {
                                    mPerformClick = new PerformClick();
                                }
                                if (!post(mPerformClick)) {
                                    performClickInternal();
                                }
```

**`performOnTouchCallback` 的逻辑**：enabled 时先处理 scrollbar dragging；有 listener 则 `handled = listener.onTouch(event)`；handled 为 false 才调 `onTouchEvent(event)`。公开 `performClick()` 还可被键盘、无障碍或代码调用，**onClick 不只来自触摸 UP**。

## Pointer连续流程：预处理、窗口回调与树内接管

pointer 的入口由 shouldSkipIme 决定，选的是 EarlyPostIme——因为触摸通常是坐标命中，不是键盘文本。EarlyPostIme 对 DOWN/SCROLL 进入 TouchMode 并做兼容坐标处理，然后 NativePostIme，最后 ViewPostIme。**跳过 ImeInputStage 不等于触摸绝不参与输入法相关行为**：ViewPostIme 的 HandwritingInitiator 仍能在事件分发到树之前观察/接管笔事件。

当前的 processPointerEvent 先在 UP/CANCEL 时清 mIsPressedGesture，再按 flag 与窗口类型调用 mHandwritingInitiator.onTouchEvent。若返回 handled 为 true，后面 `handled || mView.dispatchPointerEvent(event)` 这一句就短路，树不再收到该事件；源码注释明确提到，手写启动时 toolkit 可能拿不到 ACTION_UP。所以不能凭「缺 UP」直接指控系统 socket 丢包。排查时先看 handwriting 有没有消费，再看控件的清理协议；不要虚构「每次都自动补一个 UP」。

没被手写完全处理时，mView.dispatchPointerEvent 按 touch/generic 属性进入 DecorView。若 DecorView 上预测返回正在进行，会先让 OnBackInvokedDispatcher 观察 motion：第一次介入把当前 action 改成 ACTION_CANCEL 并继续下发，让树里的旧手势结束；后续被拦截的 motion 就不再送树。这个 CANCEL 和 ViewGroup 中途拦截发出的 CANCEL 来源不同，但都说明一件事：CANCEL 不是点击完成。

DecorView 把事件交给 Window.Callback。普通 Activity 先走 onUserInteraction，再走 PhoneWindow.superDispatchTouchEvent，最后由根 ViewGroup 递归分发；树不处理时才由 Activity.onTouchEvent 兜底。窗口/Activity 回调覆写后 return true 能结束整次树派发，排查时不能只盯着最末端的 View listener。

### ViewGroup建立target的五个阶段

**建立前先清旧状态。** 初始 DOWN 先 cancelAndClearTouchTargets，再 resetTouchState，把上一轮可能因切应用/ANR 丢失的 UP/CANCEL 清掉。这个「新 DOWN 恢复边界」很重要：框架并不假设上一轮永远完整，所以自定义容器不能只靠 UP 来清标志。

**决定是否允许询问拦截。** 初始 DOWN 或已有 mFirstTouchTarget 时，先检查 FLAG_DISALLOW_INTERCEPT，允许才调用 onInterceptTouchEvent。没有 target 且不是 DOWN 时，直接认为由容器自身接管，不再给每个子 View 无条件找 MOVE 目标。disallow 只影响这个容器/祖先的拦截询问，不保证 Activity 或系统层不会消费。

**新目标命中与首次实际dispatch。** 未取消、未拦截时，DOWN 或 split 后的 POINTER_DOWN 等可以查找新 child：先按绘制/Z 序和命中条件找候选，再 dispatchTransformedTouchEvent 变换坐标、筛选指针。只有 child 整体 dispatch 返回 true 才 addTouchTarget(child,idBits)；不是存在一个 OnTouchListener 就自动建 target。候选返回 false 时，还可以尝试其它合格 child 或容器自身。

**已有target处理后续。** MOVE 主要沿 mFirstTouchTarget 链分给已建立的 child。此时父容器 return true 拦截，会给旧 child 传 cancelChild=true（事件变成 CANCEL），并移除/recycle 相应 target。注意：这条触发接管的 MOVE 可能只用于取消 child，父自己的 onTouchEvent 从后续事件才开始；不能承诺同一条 MOVE 一定先 CANCEL child、再立即由父 onTouchEvent 处理一次。

**结束与移除指针。** 最后的 UP/CANCEL 重置 touch state；split 场景的 POINTER_UP 只从 targets 移除对应的 pointerIdBits，不会无条件结束其它指针的手势。中途 child 被移除、detach 等也必须清理引用；业务容器不要持有旧 TouchTarget，也不要把 pointerIndex 当稳定 ID。

### 多指与split不是“一手势一个child”的硬规则

系统先在窗口级用 TouchState 决定哪些 pointer 归哪些窗口；进了某个窗口之后，ViewGroup 再根据 FLAG_SPLIT_MOTION_EVENTS 给 child 分配 pointerIdBits。第二根手指可以落到不同的 child；每个 child 看到的是筛选/变换后的 MotionEvent 子集。原来的 POINTER_DOWN 经过 split，对只含新指针的 child 可以呈现为 DOWN。还要分清两个概念：actionIndex 是本事件数组的索引，pointerId 是跟踪标识，跨事件追踪要用后者。

若新指针没命中新 child，框架还可以按已有 target 的规则分配；鼠标有不按普通多触点 split 处理的条件。所以「第二根指头一定开新 target」和「多指必全部给第一 child」都不可靠，要看 split 开关、命中情况、已有 target 和 source。

::: {.diagram caption="ViewGroup多指归属与中途接管：target按指针位集保存"}
```mermaid
sequenceDiagram
  participant P as 父ViewGroup
  participant A as child A
  participant B as child B
  P->>P: DOWN：清旧targets/reset<br/>允许则询问intercept
  P->>A: 命中、变换、dispatch DOWN(id0)
  A-->>P: true
  P->>P: addTouchTarget(A,bit0)
  P->>B: split POINTER_DOWN(id1)命中B<br/>筛选后可变为B的DOWN
  B-->>P: true
  P->>P: addTouchTarget(B,bit1)
  P->>A: MOVE：只含A负责的id
  P->>B: MOVE：只含B负责的id
  alt 允许拦截且父决定接管
    P->>A: CANCEL，移除target
    P->>B: CANCEL，移除target
    Note over P: 当前事件可能主要用于取消child<br/>后续事件由父自身处理
  else 未拦截
    P->>P: POINTER_UP仅去掉该id<br/>最终UP/CANCEL清整轮
  end
```
:::

### requestDisallowInterceptTouchEvent的传播与寿命

child 向 parent 调 requestDisallowInterceptTouchEvent(true) 之后，每个 ViewGroup 比较本地 flag：值不同才置 FLAG_DISALLOW_INTERCEPT，并递归 mParent 往上传播；值相同就提前返回，当作祖先已处于同样状态。下一轮 DOWN/resetTouchState 会清掉这项，所以它不是永久抢占父容器的权利。

它不撤回已经发给 child 的 CANCEL，也不会把上一轮 target 重新造回来；不禁止父容器在其它分发覆写里消费，更阻止不了 dispatcher/system 的手势接管。它和 nested scrolling 是两回事：disallow 控制**事件拦截权**，nested scrolling 协商**滚动距离/速度的消费**；两者可以配合，但不能互相当别名。

## View默认状态机：DOWN、MOVE、UP、CANCEL分别在改什么

开始时 View 已成为父容器的 target，但它自己仍可能被 OnTouchListener 逐事件短路。`View.dispatchTouchEvent` 先做安全过滤和相关前置；performOnTouchCallback 在 enabled 等条件下优先调 listener，返回 false 才走 onTouchEvent。listener return true 只表示当前这个事件 handled，不会自动把以后所有事件都绕过默认处理。

**DOWN**：默认 onTouchEvent 先判断 clickable/long-clickable/context-clickable 等属性。普通可点击对象清 mHasPerformedLongPress；在滚动容器内先置 PFLAG_PREPRESSED 并 post CheckForTap，非滚动容器直接 setPressed(true)，再按长按资格 post 检查。部分 button-action 可以提前处理。还有一点：disabled 且未设 ALLOW_CLICK_WHEN_DISABLED 时，也可能因为 clickable 而返回 true，却没有普通响应——所以「消费了 DOWN」不等于按钮启用。

**MOVE**：更新 hotspot 并检查越界/触摸 slop。离开边界可以撤掉 tap/long-press、清 pressed；动作分类（如 ambiguous/deep press）还会影响长按的安排。不是每次 MOVE 都新建一个 click，也不是「最后回到按钮上」就能无条件恢复最初的 pressed 序列。

**长按检查**：checkForLongClick 只在 LONG_CLICKABLE 或 TOOLTIP 条件下 post。CheckForTap 运行后把状态转成 PRESSED，并用 longPressTimeout 减去 tapTimeout 安排剩余等待。CheckForLongPress.run 会先比较当前 pressed 与记忆的 pressed 是否相同、parent 是否存在、windowAttachCount 有没有变，然后才 performLongClick。所以它不是只检查 `pressed == true`，也不是定时器一到就一定消费。

**UP**：要有 PRESSED 或 PREPRESSED 才进入默认 click 安排。允许 touch focus 且尚未 focused 时，requestFocus 成功会把 focusTaken 置为 true。未完成长按且不 ignore-UP 时，先撤长按，再仅在 !focusTaken 时 post PerformClick；post 失败就 fallback 调 performClickInternal。PREPRESSED 的短 tap 此时会先显示 pressed、结束后延迟消退，让用户看到反馈；不是所有 UP 都额外等 64ms 才 click。

**CANCEL**：清掉 pressed、tap/long-press callbacks、context button、ignore-UP、finger-down 等状态，不 performClick。父接管、预测返回、窗口取消都能产生这条链；业务 listener 即使自己消费了，也必须清掉自己的状态。不能把 CANCEL 当 UP 补点一下，否则滚动、返回和手写会误触。

### 长按最终handled与click声音

performLongClick 先尝试 OnLongClickListener，返回 false 还可能走 context menu/tooltip；最终 handled=true 才置 mHasPerformedLongPress=true。因此 OnLongClickListener 返 false 不等于「保证还会 click」——要看后续菜单等有没有处理；反过来，长按检查跑过也不等于「click 一定被抑制」。

PerformClick 执行时先进入 performClickInternal，再到公开的 performClick；这条 click 路径包含 listener、辅助功能/autofill 等通知以及相应的 click sound 请求。没有 listener、或特定 flags/启用状态，都会影响实际反馈；声音还依赖系统音效与设备路由。**排了 PerformClick、调用了 onClick、扬声器发声，是三种不同的证据**。方向导航音属于其它路径，不要用触摸 click 音去解释所有遥控按键音。

100/400/64ms 是 ViewConfiguration 相关的默认值/范围，不是硬实时保证。TapTimeout 常见 100ms，用于滚动容器抑制过早的 pressed；DEFAULT_LONG_PRESS_TIMEOUT 常见 400ms，可被 core setting 等覆盖；PressedStateDuration 常见 64ms，用于相关 pressed 的消退。主线程排队、控件覆写、资源/设置都会改变实际回调时点，不能拿精确的墙钟差，把一次迟到的定时器判成「未安排」。

### 逐事件return true的状态债务

如果 listener 只在 DOWN 返 true、UP 返 false，target 可能已经建了，但默认的 DOWN 没建 pressed，所以默认的 UP 通常不会 click。如果 DOWN 返 false、UP 返 true，UP 会短路默认清理，可能遗留此前 post 的长按检查或 pressed 状态。框架在某些后续边界会清理，但应用不能拿它兜底当正确设计：要么全程交给默认处理，要么完整接管 DOWN/MOVE/UP/CANCEL，维护自己的状态机。

# 流程 5：回执与 ANR

## 回执五阶段：Java结束、native排队、socket发送、系统接收、账本结算

**第一阶段**，ViewRoot 链尾的 finishInputEvent 取出 FLAG_FINISHED_HANDLED；若有 receiver，就调用 receiver.finishInputEvent。Java 接收器从 mSeqMap 取出 native seq、移除映射，再调 nativeFinishInputEvent。重复回执或已 disposed 会记录警告；不是随便拿一个 KeyEvent 都能合法回执某条 seq。

**第二阶段**，NativeInputEventReceiver.finishInputEvent 形成待发送的 Finish。当前实现维护一个反向的 outbound 事件队列；processOutboundEvents 经 InputConsumer.sendFinishedSignal 发消息。client socket 也可能 WOULD_BLOCK，所以可以保留待发并监听可写。注意：「Java 已 finish」和「系统已收到 FINISHED」之间仍有传输间隔。

**第三阶段**，dispatcher 的 server fd 可读，handleReceiveCallback 循环执行 receiveConsumerResponse。响应可能是 Finished 或 Timeline；后者是图形时间信息，不等于输入 ACK。Finished 带 seq、handled、consumeTime，随后进入 finishDispatchCycleLocked。

**第四阶段**，finishDispatchCycleLocked 按正常的 Connection 状态 post 完成命令；后续 doDispatchCycleFinishedCommand 结算 waitQueue/AnrTracker，并处理 unhandled-key。收到 handled=false 也必须结账，不能把「业务没消费」当「应用没响应」。fallback 可能引发后续事件，但不是把原 seq 永久留在未完成状态。

**第五阶段**，连接队列与超时状态推进。有效回执不等待 PerformClick、后台请求或 SF present。真正的耗时如果发生在 finish 之前——比如 Activity dispatch 里阻塞、IME/native Stage DEFER 后不回来——未完成记账就会一直存在。若 finish 之后 click Runnable 卡住，下一条输入仍可能因主线程阻塞形成新的未完成事件。

## 两种输入ANR，不要混为“5秒没click”

连接级 ANR 针对「已发布但未完成」的 waitQueue 事件，用连接/窗口的 dispatching timeout 等来算。常见默认约 5000ms，但可能被应用/窗口参数和策略调整；超时后的处理也有策略选择、队列清理和恢复分支，不是精确到 5 秒就无条件杀进程。

无焦点窗口 ANR 针对另一条状态：有 focused application，但暂时找不到可投递 key 的 focused window，系统在等窗口就绪。这种情况下事件可能还没发到应用，所以不能用「应用忘记 finishInputEvent」来解释。排查时应查 Activity/窗口添加、focus request、窗口可聚焦 flags、display 与 InputMonitor 快照，和 waitQueue 分别观测。

::: {.diagram caption="两种ANR：尚无窗口可投递，与已经投递没完成，起点不同"}
```mermaid
flowchart TB
  K["待派发事件"] --> F{"有可投递窗口？"}
  F -->|没有但有focused app| NF["无焦点窗口等待<br/>等窗口建立/焦点更新"]
  NF --> NT["超时：no-focused-window ANR<br/>未必已有应用seq"]
  F -->|有| P["publish成功"]
  P --> W["waitQueue + AnrTracker<br/>等FINISHED"]
  W -->|回执| C["按seq消账"]
  W -->|超时| AT["连接不响应ANR<br/>策略决定后续处理"]
  U["PerformClick / 帧呈现"] -.->|不是ACK完成定义| C
```
:::

## 拆链与异常清理

正常移除窗口时：WindowState.disposeInputChannel 撤掉输入 token 映射，并要求 IMS.removeInputChannel；native 的 ConnectionManager 移除 connection，dispatcher 清掉对应目标与待处理状态；客户端 ViewRoot 销毁 receiver/InputChannel，native 撤 fd 监听并释放持有。无论哪一端先断，另一端都可能从 hangup/error 感知到。移除不能只理解成「关一个 FD」——手势目标和未完成账本也要一并结束。

输入目标窗口消失时，进行中的手势可以被取消；本地 ViewGroup 下一轮 DOWN 也会清残留 targets。拆链之后不要继续用旧 receiver 回执，也不要拿旧 input token 去识别新窗口。焦点恢复后的新窗口往往有自己的 Connection；窗口身份与 Activity 复用，不能证明旧 seq 仍可用。


| 步骤 | 方法 | 做了什么 |
|---|---|---|
| 1 | `ViewRootImpl.finishInputEvent` → native `sendFinishedSignal` | 处理结束后回 FINISHED；handled 与否都要回 |
| 2 | `handleReceiveCallback` → `finishDispatchCycleLocked` | 按 seq 从 waitQueue 摘除，AnrTracker 消账 |
| 3 | `startDispatchCycleLocked` | publish 成功后进 waitQueue + 登记 AnrTracker。默认超时 5000ms |
| 4 | `processAnrsLocked` | 连接超时触发不响应处理；另有无焦点窗口等待分支 |

排查先分 inbound（待处理）、outbound（待发布）、waitQueue（已发布待回执）。连接超时可包含主线程等待、socket 消费、异步 IME/native stage 时间。render 掉帧、PerformClick 后台任务不自动等于输入未 FINISHED。

# 拦截层级总表

一张表看全从内核到 View 每一层谁有权扣下事件。

**系统侧（应用代码不可达）**

| 层 | 钩子 | 典型吞掉的东西 |
|---|---|---|
| 进队前策略（key） | `interceptKeyBeforeQueueing` | POWER/SLEEP、唤醒键 |
| 非交互态 motion | `interceptMotionBeforeQueueingNonInteractive` | 熄屏触摸 |
| 派发前策略（key） | `doInterceptKeyBeforeDispatchingCommand` → IMS/PWM | HOME、快捷键/组合键 |

**应用侧**

| 层 | 钩子 | 拦截方式 |
|---|---|---|
| ViewRootImpl（BACK） | `NativePreImeInputStage` / `OnBackInvokedCallback` | callback enabled 等条件下预拦截 |
| ViewRootImpl（pre-IME） | `dispatchKeyEventPreIme` | 覆写返回 true |
| ViewRootImpl（IME） | `ImeInputStage` → `InputMethodManager` | 输入法先行 |
| Activity | `dispatchKeyEvent` / `dispatchTouchEvent` | 覆写返回 true 整窗拦截 |
| ViewGroup | `onInterceptTouchEvent` | 返回 true = 容器接管手势，子收 CANCEL |
| View | `onTouchListener` / `onTouchEvent` | DOWN 整体消费才成 target |

::: {.callout .danger}
**最容易误判**：DOWN 会进拦截判定。子 View 未消费 DOWN 时，后续 MOVE/UP 直接走容器自身处理。父中途接管先给子发 CANCEL，不一定会立即收到自己的 onTouchEvent。
:::

# 应用示例与逐层排障

## API速查与真实使用者

| API/入口 | 能解决什么 | 不能保证什么 | 对应框架调用方 |
|---|---|---|---|
| `View.OnTouchListener` | 逐事件观察/接管当前View输入 | 不自动补默认pressed/click清理 | `View.performOnTouchCallback` |
| `ViewGroup.onInterceptTouchEvent` | 容器中途接管子手势 | 不能拿到从未建立的child target；不保证接管MOVE立刻给父默认onTouch | `ViewGroup.dispatchTouchEvent` |
| `requestDisallowInterceptTouchEvent` | 沿parent约束本轮拦截询问 | 不是系统手势独占，也不等于nested scrolling | `ViewGroup.requestDisallowInterceptTouchEvent` |
| `View.performClick` | 显式沿click语义激活 | 不是“重放一条触摸”，不验证系统命中 | `View.PerformClick`、键盘/无障碍路径 |
| `dispatchKeyEventPreIme` | IME之前处理key | pointer不从此开始；BACK还有预测返回条件 | `ViewPreImeInputStage` |
| `Activity.dispatchKeyEvent` | 当前Window.Callback收到后的整窗key逻辑 | 系统policy/IME早消费时无法捕捉 | `DecorView.dispatchKeyEvent` |
| `InputEventReceiver.finishInputEvent` | 自定义receiver结束合法输入seq | 普通View不能自己替ViewRoot重复ACK | `ViewRootImpl.finishInputEvent` |

## 示例1：专用键成对接管，不吞掉其它导航

这是 Activity 层的示例，不是系统按键策略的替代品。把专用 F1 当业务键：DOWN、repeat、UP 都由同一段逻辑接管；动作只在首次 DOWN 执行，UP 清掉追踪。真实车机键码需要平台约定，不能拿本例强行捕获 HOME/POWER 等已被系统消费的键。每段不超过 25 行。

```java
private boolean f1Down;
@Override
public boolean dispatchKeyEvent(KeyEvent event) {
    if (event.getKeyCode() != KeyEvent.KEYCODE_F1) {
        return super.dispatchKeyEvent(event);
    }
    if (event.getAction() == KeyEvent.ACTION_DOWN) {
        if (!f1Down && event.getRepeatCount() == 0) {
            f1Down = true;
            openBusinessPanel();
        }
        return true;
    }
    if (event.getAction() == KeyEvent.ACTION_UP) {
        f1Down = false;
        return true;
    }
    return super.dispatchKeyEvent(event);
}
```

窗口失焦/销毁时还应清 f1Down，避免丢了 UP 留下业务锁定。当前项目的 idle-wake 运行在 ViewPostIme 树分发之前，方向/CENTER 的唤醒序列可能根本不进 Activity；专用键示例不应假装有权覆盖这些前置消费。业务动作开启窗口时，也不能在返回前就假定新窗口已被输入快照选中。

## 示例2：可滚动child请求避免父拦截，结束归还

下面只展示拦截权协作的核心。`trackDrag` 和 `canScrollForGesture` 是组件自己维护的手势/滚动条件，不是框架 API。完整的多指实现要用 pointerId、处理 POINTER_UP 和活动指针切换，不能把单指示例照抄到所有场景。

```java
@Override
public boolean onTouchEvent(MotionEvent event) {
    switch (event.getActionMasked()) {
        case MotionEvent.ACTION_DOWN:
            beginDragTracking(event);
            getParent().requestDisallowInterceptTouchEvent(true);
            break;
        case MotionEvent.ACTION_MOVE:
            trackDrag(event);
            getParent().requestDisallowInterceptTouchEvent(
                    canScrollForGesture(event));
            break;
        case MotionEvent.ACTION_UP:
        case MotionEvent.ACTION_CANCEL:
            endDragTracking();
            getParent().requestDisallowInterceptTouchEvent(false);
            break;
    }
    return super.onTouchEvent(event);
}
```

这个示例只有在 child 的 DOWN 整体被消费、成为 target 之后才有连续意义。若 super.onTouchEvent 对该 child 返回 false，就必须按组件设计返回自己的 handled，并完整维护 click/滚动语义——不是加了 disallow 就算 target 建立了。parent 不存在的生命周期边界也要防御。若父已经取消 child，child 仅靠 request false/true 夺不回原 target。

## 典型嵌套滑动：横向列表放在纵向容器中

DOWN 时父先看 intercept：还没决定纵滑，就把 DOWN 给横向 child。child 消费 DOWN 建立 target，可以先请求 disallow，避免父过早接管。MOVE 积累到方向判断阈值以后，横向可以继续留在 child；出现纵向、或横向已达边界时，child 释放 disallow，后续 MOVE 父就可以 intercept。父给旧 child 发 CANCEL 清 pressed/长按，这一轮不应再 click。

nested scrolling 协议可以让 child 继续持有原来的触摸 target，同时把部分滚动 delta 分给 parent，不必每逢边界都粗暴 CANCEL 接管。**事件归属和滚动消费是两回事**：child 收到 MOVE 不代表滚动距离全由 child 消耗；parent 参与滚动也不必先拿到 ViewGroup touch target。

如果 child 只在 MOVE 里消耗、DOWN 返回 false，父没有建立 child target，后续 MOVE 就不会按上面这个正常故事发展。如果 OnTouchListener 吞了 UP 却不清业务/默认长按，就可能在滚动结束后出现长按回调。排查必须记录 DOWN dispatch 结果、intercept flag、target 建立、disallow 传播、CANCEL 和 pointer ID，而不是只画坐标轨迹。

## 从最后一个看到事件的层反推断点

第一问，EventHub是否发现设备，Mapper是否产出正确source/display/keycode？第二问，notify后是否入inbound，policyFlags是否允许PASS_TO_USER？第三问，窗口快照/焦点是否有目标，还是在无焦点窗口等待？第四问，outbound是否publish成功，是WOULD_BLOCK还是已有waitQueue？

第五问，receiver是否consume，是主线程没跑还是输入已到Stage？第六问，哪个Stage处理/DEFER，IME callback回来的是原q还是另一个新key？第七问，Decor/Activity/ViewGroup在哪一层消费，child是否有TouchTarget、是否CANCEL？第八问，View pressed/PREPRESSED/longPress/focusTaken哪个条件不成立？第九问，FINISHED是否真的送到系统，而click/声音/上屏的完成点是否被混淆？

这些问题串起来是一条连续时间轴，不是背一张「常见吞键名单」。尤其默认 ANR 时间不能替代队列观测：inbound 堆积、outbound 未发送、waitQueue 未 ACK、PerformClick 尚未执行，是四类不同的堵点。

# 常见坑

| 现象 | 原因 | 解决 |
|---|---|---|
| 设 onTouchListener 后 click 不触发 | DOWN 初始化或 UP 默认分支被短路，或不满足 pressed/焦点条件 | 想保留默认行为通常全程返 false |
| 长按后松手也 click | 长按最终未消费（listener false 且 menu/tooltip 未处理） | 明确抑制 click 时返回 true |
| 子 View 收不到后续 MOVE/UP | DOWN 未消费（无 target）或容器拦截收到 CANCEL | 检查 DOWN 返回值、容器 `onInterceptTouchEvent` |
| 主线程卡顿后触摸"爆发" | socket 缓冲堆积 | 治主线程卡顿 |
| 按 HOME 无反应 | HOME 在派发前被系统吞 | 应用层无解，系统侧排查 |
| 键盘输入进了 IME 而不是 Activity | `ImeInputStage` 优先 | 输入框失焦或用 `dispatchKeyEventPreIme` |

# 🤔 苏格拉底提问

**Q1 [L1]**：`onTouch` 和 `onTouchEvent` 什么关系？

<details>
<summary>💡 参考思路</summary>

listener 先于 onTouchEvent；返回 false 才继续默认状态机，true 只短路当前事件。onClick 还可由键盘、无障碍或显式 performClick 触发，listener=true 不保证永远不 click。

</details>

**Q2 [L2]**：事件是 Binder 推给应用的吗？

<details>
<summary>💡 参考思路</summary>

事件主通道不是 Binder。socketpair 保消息边界，dispatcher 非阻塞写，receiver 的 Looper 就绪回调读取。Binder 用于传 client fd 和控制接口。

</details>

**Q3 [L3]**：去掉 FINISHED 回执会怎样？

<details>
<summary>💡 参考思路</summary>

已发布事件留在waitQueue，连接超时可触发不响应处理，未完成账本与连接状态需按策略清理；不能说全系统所有队列都停止。回执还带handled，影响未消费key的fallback。另一路“无焦点窗口”ANR的事件可能尚未发布，不靠该seq回执起算。

</details>

**Q4 [L4]**：哪些按键永远到不了 `Activity.onKeyDown`？

<details>
<summary>💡 参考思路</summary>

POWER/SLEEP 常被系统策略拦截；HOME 在派发前消费。即使系统放行，pre-IME、IME 或 BACK callback 也可能在 Activity 前消费。排查应从最后一个看见事件的层找起，不是背黑名单。

</details>

**Q5 [L5]**：这套机制和 Touch Mode、焦点怎么咬合？

<details>
<summary>💡 参考思路</summary>

咬合在 EarlyPostIme 的 `checkForLeavingTouchModeAndConsume`。"第一下没反应"可能因退出 touch mode/建立焦点，但不是所有按键无响应的答案。先确认事件到 InputReader、目标窗口有效、policy 未吞。

</details>

**Q6 [L6]**："Android 输入是拉模式"对吗？

<details>
<summary>💡 参考思路</summary>

派发协议是推送：系统主动 publish，应用不先请求。应用收到 fd 就绪后主动 consume/recv。更准确的描述是"系统推入 socket、应用 Looper 就绪后读取、责任链分派、结束回 FINISHED"。

</details>

## 思想实验：两根手指、两个child、一次父接管

第一根手指id0 DOWN在child A并被消费；第二根id1按在child B，父开启split。随后父在允许拦截的MOVE决定接管。A的listener只在UP返回true，B默认支持长按。请按窗口TouchState、父TouchTarget、两个child pressed/长按和FINISHED四层预测，不要只答“父消费了”。

<details>
<summary>参考思路</summary>

窗口级目标可以一直是同一个应用窗口；父树内却有A(bit0)、B(bit1)两项target。B可能看到筛后的DOWN，而非原数组完全相同的POINTER_DOWN。允许拦截并接管时父给两个旧target发CANCEL，移除各自target；CANCEL而非UP要求两child撤pressed/长按和业务追踪，不能点click。父接管MOVE可能主要用于取消，后续才给父默认处理。

若child此前requestDisallowInterceptTouchEvent(true)，这次询问父intercept可能被禁止，场景前提就变了；若A/B整体DOWN返回false，对应target也不成立。listener只吞UP并不会自动吞CANCEL，default或业务清理是否执行要逐事件看。整次窗口输入责任链最后仍回每个实际传输seq的FINISHED，两个child target并不制造两个窗口Connection；图形上是否滚动/显示与ACK不是一个完成点。

</details>

# 🗺️ 知识地图

> 输入分发 = 系统侧读线程翻译 + 调度线程仲裁，推过 socketpair，应用主线程责任链分派到 View，处理完回执记账。key 走焦点、touch 走命中，拦截散布在系统策略到 View 共六层。

**三个要点：**

1. **通道**：每窗口一对 socketpair（`addWindow` 时建立），事件正向 socket、回执反向同一对。焦点切换不重建。
2. **key 与 touch 分叉**：key 按焦点、touch 按 SF 快照命中并保存目标。listener true 逐事件短路默认，click/长按有 pressed、消费、取消等前提。
3. **ANR 是已发布待完成记账**：publish 后 waitQueue，FINISHED 按 seq 消账。输入 finish、click 执行、一帧上屏不是一个完成点。

**延伸学习**：[Touch Mode](02_Android_TouchMode_触摸模式.html)（EarlyPostIme 咬合）、[窗口对象映射](10_Android_窗口对象映射_ViewRootImpl_WindowState.html)（IWindow 与 input token）、[一帧渲染](08_RenderThread_一帧渲染.html)（finish 与 present 区别）。车机栏导航需对照厂商基线。

# 源码路径参考

| 符号 | 文件 |
|---|---|
| `EventHub.getEvents` | `flinger/reader/EventHub.cpp` |
| `InputReader.loopOnce`、`KeyboardInputMapper`、`TouchInputMapper` | `flinger/reader/` |
| `notifyKey/notifyMotion`、`findFocusedWindowTargetLocked`、`findTouchedWindowTargets`、`createInputChannel`、`onWindowInfosChanged` | `flinger/dispatcher/InputDispatcher.cpp` |
| `AnrTracker` | `flinger/dispatcher/AnrTracker.cpp` |
| `InputChannel.openInputChannelPair/sendMessage/receiveMessage` | `libinput/InputTransport.cpp`：建链、非阻塞消息传输 |
| `InputConsumer.consume/sendFinishedSignal`、`NativeInputEventReceiver.consumeEvents/processOutboundEvents` | `libinput/InputConsumer.cpp`；`frameworks/base/core/jni/android_view_InputEventReceiver.cpp`：Java结束、native排队/发送和系统接收分阶段 |
| `InputManager`监听器构造、`mNextListener`通知 | `flinger/InputManager.cpp`、`flinger/reader/InputReader.cpp`：按实际构造关系确认Filter位置与可选metrics |
| `ViewRootImpl.setView`、`WindowInputEventReceiver`、各 `InputStage` | `view/ViewRootImpl.java` |
| `View.dispatchTouchEvent/performOnTouchCallback/onTouchEvent` | `view/View.java` |
| `ViewGroup.dispatchTouchEvent/onInterceptTouchEvent/requestDisallowInterceptTouchEvent` | `view/ViewGroup.java` |
| `Activity.dispatchTouchEvent/onKeyDown` | `app/Activity.java` |
| `WindowState.openInputChannel/disposeInputChannel` | `wm/WindowState.java` |
| `InputManagerService.createInputChannel/removeInputChannel` | `ims/InputManagerService.java` |
| `InputEventReceiver.nativeInit/dispatchInputEvent/finishInputEvent` | `view/InputEventReceiver.java` |

## 变更记录

| 日期 | 版本 | 说明 |
|---|---|---|
| 2026-11-13 | v1.3 | 对照 Android 16 修订 |
| 2026-11-23 | v1.4 | 历史精简改写版本；详细实现正文在本轮重新扩展 |
| 2026-11-24 | v1.5 | 据当前源码补监听器构造链、八步FD建链与身份图、系统三队列、十二步key与IME续原事件/新key、pointer接管、多指target、pressed与回执清理、示例和思想实验；重建机制详细版，不宣称逐字还原历史原文 |