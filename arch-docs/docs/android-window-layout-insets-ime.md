---
title: "Android 窗口布局、Insets 与 IME：frame计算、控制权和输入连接"
date: "2026-11-27"
version: "v1.1"
status: "评审中"
author: "我"
summary: "以 Android 16 源码贯通窗口 frame 计算与布局收敛、Insets 状态和动画控制权、IME 会话建立与编辑协议，区分焦点、layering、control、input target 及多屏边界。"
---

::: {.callout .info}
**源码基线：Android 16。**定位用 `类名.方法名`，路径用 AOSP 相对路径。`view/` = `frameworks/base/core/java/android/view/`，`wm/` = `frameworks/base/services/core/java/com/android/server/wm/`，`imms/` = `frameworks/base/services/core/java/com/android/server/inputmethod/`。本文核对该版本内部修订的现代显隐链，保留条件分支；设备 flag 实际值未核。厂商车机扩展单列，不作为通用保证。

**填补的间隙**：[10 窗口对象映射](study/10_Android_窗口对象映射_ViewRootImpl_WindowState.html)之后，窗口矩形怎样收敛；[05 输入分发](study/05_Android_输入事件分发全链路.html)之外，IME 怎样编辑文本。不重写 addWindow、EventHub 或渲染全链。换父详见 [13 reparent](study/13_Android_窗口与图层_reparent_场景与原理.html)，多屏用户策略接 [Display/User/Occupant](android-display-user-occupant-architecture.html)。[SCVH 参考](surface-control-view-host.html)基于 **Android 17**，只延伸 windowless 边界，不把其接口拼入本文。
:::

# 第一性原理：三套协商，不是一条流水线

## 一句话定义

> **布局协议裁决窗口矩形，Insets 协议描述占用并分配显隐/动画控制权，输入法协议把编辑器连接到 IME**；键盘出现使三者交汇，但它们各有身份、生命周期和完成条件。

## 痛点与不用它的代价

应用只能量自己的 View，不知道系统栏、其他窗口与分屏的真实状态；系统知道全局边界，却不能跨进程替 app 排按钮。IME 还要读周边文本、改组合词和选区——键盘放对位置，并不证明编辑连接正确。

| 替代做法 | 代价 |
|---|---|
| app 猜键盘高度 | 导航模式、候选区、浮动键盘、多屏使固定高度失效 |
| WMS 直接布局 View | View 不跨进程，系统也不理解业务布局 |
| 只发「键盘出现」广播 | 没有来源几何、目标窗口过滤与控制权，无法协调动画 |
| 字符都模拟按键/触摸 | Unicode、组合文本、选区替换不是设备坐标或硬件键码 |
| IME 永远挂焦点 app 下 | 非全屏裁剪、放大、转场与 organizer 管理破坏假设 |

## 五个基本事实与重建

1. **外框与内容摆放不同**：窗口可整屏，文本框只占局部。
2. **占用取决于观察者**：同一底部区域与不同窗口相交程度不同。
3. **知道状态不等于有修改权**：观察键盘的窗口不一定能移动它。
4. **显示与编辑可分离**：硬件键盘输入可有连接而不显示软键盘。
5. **异步参与者不同时完成**：请求、绘制、动画结束、文本更新不是一刻。

从事实倒推设计。事实 1 导出两级布局：WM 算窗口 frame，ViewRoot 在 frame 之内布局内容。事实 2 导出带 ID/type/frame/visibility 的 InsetsSource：占用按接收窗口计算，每边合并取最大值，避免重叠来源被重复相加。事实 3 导出状态与能力分离：InsetsState 用来报告，InsetsSourceControl 才携带受控的 leash。事实 4 导出 EditorInfo + InputConnection + IME session 这套编辑协议，连接不绑死 show/hide。事实 5 则要求序号、停用校验和就绪门槛：先保留意图，等来源绘制与系统初始化事务，再交出动画钥匙。代价是状态机复杂，收益是隔离、策略仲裁与稳定交接。

# 费曼讲解：展位、占用清单与改稿专线

## 类比与通俗解释

物业按申请划展位，展商在展位内摆桌椅：这是 WM frame 与 View layout。讲台、通道占用会通知受影响展商：这是 InsetsState。移动讲台的钥匙只交给被授权者：这是 Control。速记员另经专线修改某家的文稿：这是 InputConnection，专线接通不表示讲台已推出。

「点文本框就会出现键盘？」——先满足 View/窗口焦点和编辑资格，取得连接，由 IMMS 选用户与显示器。「IME 进程起来就看得见？」——还要准备窗口、布局绘制、报告区域与交付 control。「键盘上升时窗口必逐帧变矮？」——也可以保持外框，由内容避让/位移。「按『你好』就是两次按键？」——通常是提交字符串；触摸先送到 IME 窗口，后面的改字走另一条协议。

::: {.callout .warn}
**类比局限**：Insets 常归纳为四边距离，不是任意障碍物的精确碰撞图；状态传播异步，动画控制侧与服务器可暂时不同。InputConnection 也非共享文本内存，而是命令/结果传输，由编辑器线程执行。
:::

## 难点标记

- **frame 同名不同量**：布局 displayFrame、显示边界、compatFrame、View bounds 不可直接互换。
- **target 不唯一**：焦点、input、layering、control 与父层回答不同问题。
- **show 是意图**：control 无 leash、session 未 ready 都可能是合法等待，不自动代表故障。

# 架构设计：数据与权力分离

## 职责结构

| 部件 | 职责 | 关键符号 |
|---|---|---|
| LayoutParams / WindowLayout | 请求属性；两侧复用 frame 算法，不遍历 View | `setFitInsetsTypes`、`computeFrames` |
| ViewRootImpl | 根遍历、relayout、客户端 Insets 派发 | `performTraversals`、`dispatchApplyInsets` |
| WindowState / DisplayPolicy | 窗口账与当前显示/旋转政策 | `setFrames`、`layoutWindowLw` |
| WindowSurfacePlacer / DisplayContent | 合并 traversal、布局和表面状态推进 | `requestTraversal`、`applySurfaceChangesTransaction` |
| InsetsState / InsetsSource | 来源与接收者视角的占用数据 | `calculateInsets` |
| InsetsStateController / InsetsSourceProvider | 来源管理、控制映射、leash 就绪/撤回 | `onPostLayout`、`updateControlForTarget` |
| InsetsPolicy / InsetsControlTarget | 来源过滤/系统栏政策；控制权接收者 | `enforceInsetsPolicyForTarget`、`notifyInsetsControlChanged` |
| InsetsController / InsetsSourceConsumer | 客户端状态、意图、controls 与动画 | `onStateChanged`、`onControlsChanged`、`show` |
| Shell DisplayImeController | remote target 分支的每屏 IME 动画 | `PerDisplay.startAnimation` |
| InputMethodManager（IMM）/ InputMethodManagerService（IMMS）/ InputMethodBindingController | served View、编辑连接、用户/display、绑定与 session | `startInputInner`、`attachNewInputLocked` |
| InputMethodService / RemoteInputConnection | IME UI、编辑上下文和远端改字 | `doStartInput`、`onComputeInsets`、`commitText` |
| RemoteInputConnectionImpl / EditableInputConnection | app 连接线程校验并执行文本命令 | `dispatchWithTracing`、`deactivate` |

::: {.diagram caption="矩形、控制能力与编辑连接分别跨界"}
```mermaid
flowchart TB
    subgraph A[应用进程]
        V["View 树<br/>内容与文本"] --> R["ViewRootImpl<br/>frames / 遍历"]
        R <--> C["InsetsController<br/>状态 / 动画"]
        V <--> M["IMM<br/>served View / 连接"]
    end
    subgraph S[system_server]
        W["WindowState / Policy<br/>窗口矩形裁决"] <--> P["Insets Controller / Provider<br/>来源与控制交接"]
        P -->|"异步显隐 listener"| I["IMMS<br/>用户 / 显示器 / 会话"]
    end
    R <-->|"relayout / frames / state"| W
    C <-->|"requested types / controls"| P
    P <-->|"remote control"| H["Shell<br/>表面动画"]
    M <-->|"startInput / session"| I
    I <-->|"绑定 / startInput / show-hide"| K["IME Service<br/>键盘 UI"]
    K -->|"InputConnection 编辑协议<br/>不是 touch 回放"| V
```
:::

## 设计取舍

| 决策 | 备选方案 | 收益 | 代价 |
|---|---|---|---|
| WM 管外框，app 管内容 | 服务端排全部 View | 全局边界与 UI 自治兼得 | 双份状态需回报收敛 |
| 共享 WindowLayout | 每次尺寸变更同步 Binder | 稳态本地计算，减少往返 | 配置/同步条件仍限制异步分支 |
| State 与 Control 分开 | 状态内含任意表面权限 | 观察者不同于控制者，可撤权 | control 不等于 ready leash |
| 来源按接收者过滤 | 全屏一个安全矩形 | 支持 Z 序、局部来源、浮动窗口 | 排查不能只看全局 state |
| app/Shell 分工动画 | WMS 固定跑全部动画 | app 同步内容，Shell 协调系统布局 | 交接可取消动画，不可同时写 leash |
| 编辑独立于设备通道 | 全部模拟 KeyEvent | 支持组合词、选区与批量编辑 | IPC、连接生命周期与编辑器成本 |

# 流程一：attrs → frames → placement → 客户端内容

## 矩形与内容的词典

| 量 | 真实含义 |
|---|---|
| attrs / requestedWidth-Height | 尺寸、x/y、gravity、flags 等申请；View 测量尺寸另传，不是最终 frame |
| windowBounds | 用于布局的容器/configuration bounds，可来自 Task/DisplayArea/兼容边界，不保证物理屏大小 |
| InsetsState.displayFrame | 来源状态的显示参照边界，不等于本窗口拟合后的 displayFrame |
| ClientWindowFrames.displayFrame | 从 windowBounds 按 fit Insets/cutout 等得到的布局与放置约束 |
| parentFrame / attachedFrame | gravity 使用的父边界；附着父窗口的实际 frame 输入。不是 SF 父 Layer |
| frame / compatFrame / relFrame | 窗口矩形；兼容缩放后的客户端矩形；相对 WM 父容器的矩形 |
| content / WindowInsets | 通常由 Decor/View 对相对本窗口的占用进行内容布局；不是所有 app 都直接照老式 contentFrame 画 |
| surface / buffer size | 由 `WindowLayout.computeSurfaceSize` 等计算，可能含 surfaceInsets，与 frame/内容尺寸不必相等 |

`mGivenContentInsets` 是**提供窗口自己报告的内容边缘**，比如 IME 的顶部空白；它不是普通 Activity 收到的 IME bottom Insets，也不是全部内容布局结果。

## 真实计算顺序

`DisplayPolicy.layoutWindowLw` 选当前旋转 attrs/DisplayFrames，设置附着父 frame；旋转专用 attrs 不同则不能信旧测量尺寸。`WindowLayout.computeFrames` 随后：

1. 以 windowBounds 计算 `fitInsetsTypes` 的占用，按 `fitInsetsSides` 选边、依 ignoringVisibility 决定是否忽略可见性，从 windowBounds 扣掉这些边，得到 displayFrame。
2. 非附着窗口的 parentFrame 从 displayFrame 出发；内部 `PRIVATE_FLAG_INSET_PARENT_FRAME_BY_IME` 可再扣 IME。附着窗口未设 LAYOUT_IN_SCREEN 时用 attachedFrame，否则用 displayFrame。
3. 依 cutout mode、显示方向、系统栏和窗口类型调整安全边界；附着/浮动/IME 有例外，不是统一减 top。
4. MATCH_PARENT 用父宽高；未测量时回退 attrs 或父尺寸。FLAG_SCALED、compatScale、x/y/margin 参与换算，多窗口通常限制不超父尺寸。
5. `Gravity.apply` 在 parentFrame 里定位，满足 fitToDisplay 时 `Gravity.applyDisplay` 再按 displayFrame 调整；NO_LIMITS、多窗口与窗口类型各有分支。
6. `WindowState.setFrames` 保存 frame/parent/display，算 compat/relative 坐标，标变化，更新自己提供的 source，并标记需要 surface placement。

用简化算例看：bounds `(0,0)-(1200,800)`，fit top 40 与 IME bottom 300，MATCH_PARENT 得 `(0,40)-(1200,500)`；若不 fit，外框可以保持全屏，由内容另避让。**这时不应无条件再减同一个 300。**实际结果还受模式、cutout、来源过滤与缩放约束影响。

原文摘录 `WindowLayout.computeFrames`，对应第 1 步：

```java
final Insets insets = state.calculateInsets(windowBounds, windowBounds,
        attrs.getFitInsetsTypes(), attrs.isFitInsetsIgnoringVisibility());
final @WindowInsets.Side.InsetsSide int sides = attrs.getFitInsetsSides();
final int left = (sides & WindowInsets.Side.LEFT) != 0 ? insets.left : 0;
final int top = (sides & WindowInsets.Side.TOP) != 0 ? insets.top : 0;
final int right = (sides & WindowInsets.Side.RIGHT) != 0 ? insets.right : 0;
final int bottom = (sides & WindowInsets.Side.BOTTOM) != 0 ? insets.bottom : 0;
outDisplayFrame.set(windowBounds.left + left, windowBounds.top + top,
        windowBounds.right - right, windowBounds.bottom - bottom);
```

## 系统 traversal 与应用 traversal 的闭环

::: {.diagram caption="同步 relayout 中推进 placement；其他变化另调度 traversal"}
```mermaid
sequenceDiagram
    participant A as app / ViewRootImpl
    participant W as Session / WMS
    participant P as WindowSurfacePlacer
    participant D as Root / DisplayContent
    participant L as DisplayPolicy / WindowLayout
    participant N as InsetsStateController / Provider
    A->>W: relayout：attrs / 测量尺寸 / 可见状态
    W->>P: performSurfacePlacement(force)
    Note over P: 其他变化 requestTraversal<br/>合并后投递 AnimationHandler
    P->>D: performSurfacePlacement
    D->>D: applySurfaceChangesTransaction<br/>需要时 performLayout
    D->>L: 根窗口先、附着窗口后<br/>layoutWindowLw → computeFrames
    L->>D: WindowState.setFrames / 更新来源
    D->>N: 后布局政策 / onPostLayout
    N-->>D: state-control 变化<br/>必要时再标 layoutNeeded
    D-->>P: 本轮推进完成 / 有界重复
    W-->>A: frames / 配置 / InsetsState / controls
    A->>A: 更新 frame / 先 state 后 controls<br/>Insets 派发 / measure-layout
    Note over W,A: 外部 resize/control 更新也可<br/>经窗口 ClientTransaction 到达
```
:::

| 步骤 | 方法定位 | 做什么 |
|---|---|---|
| 合并请求 | `WindowSurfacePlacer.requestTraversal` | scheduled 去重，defer 记请求，否则 post |
| placement | `WindowSurfacePlacer.performSurfacePlacement`、`RootWindowContainer.performSurfacePlacement` | 尊重 defer/force；推进各 display、resize 与窗口事务 |
| display layout | `DisplayContent.applySurfaceChangesTransaction`、`performLayoutNoTrace` | layoutNeeded 才算；根先于附着窗口，后布局政策/provider 随后 |
| 单窗计算 | `DisplayPolicy.layoutWindowLw`、`WindowLayout.computeFrames`、`WindowState.setFrames` | 政策输入→矩形→窗口账/source |
| 状态变更 | `InsetsStateController.onPostLayout`、`InsetsSourceProvider.onPostLayout` | source 可见性、control 位置/hint、state 比较与通知 |
| 同步返回 | `WindowManagerService.relayoutWindow`、`WindowState.fillClientWindowFramesAndConfiguration`、`fillInsetsState` | placement 后回 compat frame/display/attached/配置与按接收者处理的 Insets |
| 客户端生效 | `ViewRootImpl.relayoutWindow`、`handleInsetsControlChanged`、`notifyInsetsChanged`、`performTraversals` | 序号/兼容坐标，先 state 后 control，重新派 Insets与内容布局 |
| 主动更新 | `WindowState.reportResized`、`notifyInsetsControlChanged` | 普通窗口经进程 ClientTransaction 更新，不必等 app 主动问 |

有两处“有界重复”都涉及 6：一是单次 placement 的调度循环，二是持续 layoutNeeded 的保护计数。**这不代表六轮之内键盘必定显示，也不是 View 树深度限制。**placement 推进的是布局、表面与同步，不是 app buffer 已经上屏；更不能拿键盘动画启动来证明应用首帧完成。

`ViewRootImpl.relayoutWindow` 在配置一致、无待满足同步/序号、无可见变化、非 starting window 等条件下，可以本地调用 WindowLayout；位置与尺寸同时变化这类情况仍要同步结果，条件适合时才用 `relayoutAsync` 上传，它没有同步 out。注意本地计算不取消 WM 的权威，也不意味着每次 Insets 变化都必然同步 Binder。

`fillClientWindowFramesAndConfiguration` 回传 frame/displayFrame/必要的 attachedFrame 等；**ClientWindowFrames 虽有 parentFrame 字段，不等于该回报方法会逐项发送所有中间矩形**，客户端可以复用算法自己算。另外 frames、state、controls 各有自己的序号，迟到的结果不能随便覆盖新状态。

## 来源怎样变成每窗口的 WindowInsets？

- `InsetsStateController.updateAboveInsetsState` 按 Z 序更新 `mAboveInsetsState`，并合并父层局部来源；显式声明 ignoring Z-order 的窗口可以走全局 state。
- `WindowState.getInsetsState` 先处理固定旋转/冻结/局部来源，再经 `InsetsPolicy.enforceInsetsPolicyForTarget` / `adjustInsetsForWindow` 做过滤、自来源排除和可见性调整。IME 不接收自己提供的 IME source，避免自我避让。
- `InsetsSourceProvider.updateSourceFrame` 可用 frame provider 修改来源几何；IME 的 `DisplayPolicy.getImeSourceFrameProvider` 会扣 `mGivenContentInsets`，不能把整个键盘窗口的空白都让 app 避让。
- `InsetsState.calculateInsets` 针对接收 frame 算各来源的贡献，每边取最大值；`InsetsSource.calculateInsets` 有相交/附着与 visibility 的规则，当前非浮动 IME 的 arbitrary-frame 路径对 bottom 有特殊处理——它不是通用碰撞求解器。
- `InsetsController.calculateInsets` 构造公开的 WindowInsets，由 `ViewRootImpl.dispatchApplyInsets` 发给 View 树；旧的 content/visible 兼容字段还在，但不能倒推所有窗口都用旧 contentFrame 算法。

::: {.callout .ok}
排查单位是**目标窗口的 frame + 它收到的 state + 拟合/消费策略**。frame 已缩至来源之外时 Insets 可能为零；零不自动表示系统无键盘。
:::

**车机差异**：所核 `DisplayContent.setLayoutNeeded` 增加了同物理面板逻辑 display 的布局联动；这是系统调度，不是 app View 的跨屏合并。IME cross-DC bounds 另列下节。

# 流程二：IME 会话、显隐与编辑连接

## 不能合并的目标

| 名称 | 回答什么 | 选择/边界 |
|---|---|---|
| View focus / served View | app 内谁编辑？ | View 焦点经 ImeFocusController到 IMM；served 非任意最近点击 View |
| 当前焦点窗口 | display 的窗口焦点在哪？ | `DisplayContent.updateFocusedWindowLocked` 与输入焦点协作 |
| IME input target | IME 服务哪个窗口/嵌入目标？ | IMMS 报输入关系，`updateImeInputAndControlTarget` 更新 |
| IME layering target | IME 相对谁排序？ | `computeImeLayeringTarget` 按窗口层级，overlay/starting/转场可参与 |
| IME control target | 谁接 control、移动/显隐键盘？ | `computeImeControlTarget` 结合 input target、shouldControlIme与host；app/remote/null |
| IME surface parent | 显示子树挂哪里？ | `computeImeParent` 选 Activity或策略父，不是编辑对象 |

窗口焦点和 View 焦点是不同粒度；分屏里编辑的是 app，动画控制却可能在 Shell。`WindowState.getImeControlTarget` 会经 `DisplayContent.getImeHost` 找 host，不保证返回的就是调用它的那个窗口。

## 建立与显示的现代主链

::: {.diagram caption="会话建立与显隐请求在 IMMS 相遇，显隐先经 WM"}
```mermaid
sequenceDiagram
    participant E as app / 编辑器 + IMM
    participant C as app / InsetsController
    participant W as WM / Policy + IME Provider
    participant I as IMMS / BindingController
    participant K as IME / Wrapper + Service
    participant T as 控制者 app 或 Shell
    E->>E: View/窗口资格<br/>InputConnection + EditorInfo
    E->>I: startInputOrWindowGainedFocus<br/>连接 / 窗口 / 用户
    I->>I: 校验 / 选显示器 / 绑定
    I->>K: createSession / bindInput / startInput
    K-->>I: sessionCreated<br/>必要分支 reportStartInputAsync
    I-->>E: InputBindResult / onBindMethod
    I->>W: updateImeTargetWindow<br/>input/control 更新
    E->>C: IMM show 转 show(ime)<br/>公开 Insets API 可直接进入
    C->>W: requested types<br/>Session → Policy → Provider
    W->>T: 控制者不同时转交显隐意图
    T->>W: remote 分支回报 requested/animating
    W-->>I: 异步 onImeRequestedChanged<br/>不持 WM 锁进 IMMS
    I->>K: showSoftInput<br/>session 未 ready 则等待
    K->>K: showWindow / layout / draw<br/>content-visible-touchable 区域
    W-->>T: source/leash ready 后 controls
    T->>T: 启动或续接表面动画
    Note over E,K: 随后改字走 InputConnection<br/>不是 touch 转发给 app
```
:::

这张图画的是阶段依赖，不保证全部严格串行：show 可以早于 ready，session/control 可以复用；remote 回报只在 Shell 分支出现。

| 阶段 | 真方法定位 | 行为 |
|---|---|---|
| 焦点与编辑器 | `ImeFocusController.onPostWindowFocus`、`InputMethodManager.startInputInner`、`createInputConnection` | 检查资格，在 View 线程拿 EditorInfo/连接；非编辑 View可返回空 |
| 包装与系统入口 | `InputMethodManager.startInputInner`、`IInputMethodManagerGlobalInvoker.startInputOrWindowGainedFocus` | 停旧连接，用 IC handler或 View Looper包装 RemoteInputConnectionImpl，上传窗口/用户等 |
| 校验和绑定 | `InputMethodManagerService.startInputOrWindowGainedFocusWithResult`、`InputMethodBindingController.bindCurrentMethod`、`initializeImeLocked` | 校验关系，按用户/display绑定，建 TYPE_INPUT_METHOD token初始化，不借app activity token |
| session | `InputMethodManagerService.requestClientSessionLocked`、`IInputMethodWrapper.createSession`、`InputMethodManagerService.onSessionCreated` | 创建会话与通道；方法/用户已变则放弃迟到 session、dispose channel |
| 编辑上下文 | `InputMethodManagerService.attachNewInputLocked`、`IInputMethodWrapper.startInput`、`InputMethodService.doStartInput` | bindInput后交远端连接/EditorInfo，启 session；app收结果/绑定通知 |
| WM输入目标 | `InputMethodManagerService.attachNewInputLocked`、`reportStartInputLocked`、`WindowManagerService.LocalService.updateImeTargetWindow` | optimize分支 attach时更新；否则 IME回报 startInput token后映射窗口，更新 input/control |
| 显隐入口 | `InputMethodManager.showSoftInput`、`setImeVisibilityOnInsetsController`、`InsetsController.show` | IMM核served/动画状态，转窗口InsetsController；公开 show也进该控制侧 |
| WM意图 | `InsetsController.reportRequestedVisibleTypes`、`Session.updateRequestedVisibleTypes`、`InsetsPolicy.onRequestedVisibleTypesChanged` | 更新请求位，provider验证caller是否control/input target |
| remote交接 | `ImeInsetsSourceProvider.reportImeInputTargetStateToControlTarget`、`DisplayImeController.PerDisplay.setImeInputTargetRequestedVisibility` | 转给remote target，Shell回报WM并协调动画 |
| 服务显隐 | `ImeInsetsSourceProvider.invokeOnImeRequestedChangedListener`、`InputMethodManagerService.registerImeRequestedChangedListener`、`showCurrentInputLocked` | WM异步通知IMMS；检查策略/系统/session，未ready保留请求，hide另分支 |
| IME准备与下发 | `InputMethodManagerService.performShowIme`、`IInputMethodWrapper.showSoftInput`、`InputMethodService.showWindow`、`ImeInsetsSourceProvider.onPostLayout` | IME Looper准备UI，drawn/given Insets/初始化满足后交可用leash |

**所核 Android 16 内部修订后，已不是旧的固定链 `IMM → IInputMethodManager.showSoftInput → IMMS → IME`。**IMM 的显隐先转给 InsetsController，经 WM 的请求位/listener 进入 IMMS；而 startInput 的 IMM/IMMS Binder 仍独立存在。

会话通道的原文，`InputMethodManagerService.requestClientSessionLocked`：

```java
final InputChannel serverChannel;
final InputChannel clientChannel;
final InputChannel[] channels = InputChannel.openInputChannelPair(cs.toString());
serverChannel = channels[0];
clientChannel = channels[1];

cs.mSessionRequested = true;

final var bindingController = getInputMethodBindingController(userId);
final IInputMethodInvoker curMethod = bindingController.getCurMethod();
```

这段建的是 app/IME 之间 session 事件的协作通道，**不是普通窗口与 InputDispatcher 的通道，也不是 InputConnection 的文本命令 Binder**。三者的端点与协议都不同。

**IME 区域回报的闭环**是这样跑的：`InputMethodService` 的内部 Insets listener 调 `onComputeInsets`，分别填 content、visible 与 touchable 数据；IME 的 `ViewRootImpl.performTraversals` 经 `Session.setInsets` 上报 `WindowManagerService.setInsetsWindow`。服务端随后清 `mGivenInsetsPending`、保存/缩放区域、更新 source frame、推进 placement 和输入窗口信息。注意 content 影响来源占用，touchable 影响窗口命中，二者不是同一矩形；提取文本的全屏模式另有不影响背后内容的处理。所以只看到键盘窗口 frame，不能跳过这个回报环节。

## Source、Control、动画谁负责？

`DisplayContent.updateImeControlTarget` 算出目标，经 `InsetsStateController.onImeControlTargetChanged` 更新映射。`InsetsSourceProvider.updateControlForTarget` 为来源窗建立 `ANIMATION_TYPE_INSETS_CONTROL`，由 ControlAdapter 捕获 leash，生成含 ID/type、initiallyVisible、surfacePosition、insetsHint 等字段的 InsetsSourceControl。

必须分开三种状态：source 存在 ≠ 可见；目标拿到 control ≠ leash ready；ready 之后才可操纵。`getControl` 在未就绪时可以返回 null-leash 的 control；IME 的 readiness 额外要求 serverVisible、drawn、given Insets ready。基础的 source visibility 是 `mServerVisible && mClientVisible`，它也**不是 SF 逐帧像素已呈现的回执**。

换 target 或撤来源时，系统会撤回或取消旧动画；client 侧的 `InsetsController.onControlsChanged` 更新 consumer 和引用。ViewRoot 的派发顺序是先 state 后 controls，失权之后恢复服务器状态。系统栏 transient 的 fake target 可以报告意图，但并不拥有同等的真实 leash 能力。

| 执行者 | 工作与边界 |
|---|---|
| WM/provider | 选target、建/撤leash、来源几何/就绪；不必跑每帧位移动画 |
| app InsetsController | 获control后默认动画；公开controlWindowInsetsAnimation可申请自驱，需onReady/取消/finish |
| Shell DisplayImeController | remote分支做位置/alpha事务并协调系统布局；不编辑文本，不与app同时写同leash |
| IME Service | 建绘键盘内容、报区域、响应服务show/hide；键盘自身View动画不是WM Insets动画 |

默认的客户端动画可按条件用 Insets animation thread；自驱动画与 View 回调遵守 UI 线程，Shell 有自己的 executor。hide 只改意图，还可以继续保留退场 leash：`reportAnimatingInsetsTypes` 分支会回报 requested 或 requested+animating，provider listener 也会考虑正在进行的动画。所以 hide、动画结束、撤 control、结束连接不是同一件事。

## 编辑与光标不是 touch 管线

::: {.diagram caption="键盘 touch 由 IME 处理，文本和光标走独立协议"}
```mermaid
sequenceDiagram
    participant D as 窗口输入系统
    participant K as IME View / Service
    participant R as RemoteInputConnection
    participant B as app RemoteInputConnectionImpl
    participant E as 编辑器 InputConnection
    participant M as app IMM
    D->>K: touch 命中IME窗口
    K->>R: composing / commitText / action
    R->>B: IRemoteInputConnection<br/>连接session身份
    B->>B: 校验session/active<br/>投递连接Looper
    B->>E: 执行文本操作
    E->>E: 组合区/选区/光标变化
    E->>M: 按订阅更新selection/cursor geometry
    M-->>K: IInputMethodSession通知
    Note over R,E: 查询有结果/等待边界<br/>提交不等于文字已上屏
```
:::

| 方向 | 定位 | 协议 |
|---|---|---|
| IME→app | `RemoteInputConnection.commitText`、`setComposingText` | 命令不是MotionEvent；组合文本/完成文本有不同语义 |
| Binder→连接线程 | `RemoteInputConnectionImpl.commitText`、`dispatchWithTracing` | session/active校验，在选定Looper执行，不任意Binder线程改View |
| 实际编辑 | `EditableInputConnection.commitText`、`BaseInputConnection.commitText` | 改Editable/组合区/选区；自定义编辑器需正确实现 |
| app→IME | `InputMethodManager.updateSelection`、`updateCursorAnchorInfo` | 当前served/session，订阅/去重的选区和光标几何，不是touch坐标 |
| 查询/关闭 | `RemoteInputConnection.requestCursorUpdates`、`RemoteInputConnectionImpl.deactivate` | 结果/取消边界，停旧连接并关闭；不能缓存旧连接写新框 |

原文 `RemoteInputConnectionImpl.commitText`：

```java
public void commitText(InputConnectionCommandHeader header, CharSequence text,
        int newCursorPosition) {
    dispatchWithTracing("commitText", () -> {
        if (!checkSessionId(header)) {
            return;
        }
        InputConnection ic = getInputConnection();
        if (ic == null || mDeactivateRequested.get()) {
            Log.w(TAG, "commitText on inactive InputConnection");
            return;
        }
        ic.commitText(text, newCursorPosition);
    });
}
```

newCursorPosition 是协议里的相对位置，不是屏幕 x 坐标；发送成功不证明已执行或已显示。batch edit 要成对结束；周边文本查询不要在 UI 关键路径上无界等待。硬件按键、session 事件、sendKeyEvent 是相关旁路，但不覆盖所有文本。

**跨屏光标边界**：`RemoteInputConnectionImpl.requestCursorUpdatesInternal` 会比较 IMM 与 IME 的 displayId，不同就返回 false。所以跨屏能显示、commitText 能生效，也不自动保证 cursor updates 或候选定位成功；reparent 修不了这个协议校验。

## 跨屏、User与task-bound分别是什么？

`ImeVisibilityStateComputer.computeImeDisplayId` 经 IMMS 选 display：LOCAL 就在目标屏，FALLBACK 去 fallback 屏，HIDE 得到 INVALID_DISPLAY 并记录为策略禁止。`DisplayContent.getImePolicy` 对不可信 display 强制 fallback；`getImeHost` 只负责选择控制 host，**不等于覆盖 HIDE 许可**——IMMS 仍会查显示/辅助功能政策。

IMMS 按 UserData/binding 管理，用户 ≠ displayId。在 automotive、可见后台完整用户和相应 fallback flag 的条件下，`computeImeDisplayIdForVisibleBackgroundUserOnAutomotive` 用该用户分配的主屏，不一定是 DEFAULT_DISPLAY；设备并发多用户的取值未核。

通用的 `InsetsPolicy.enforceInsetsPolicyForTarget` 会对浮动/特定 always-on-top 窗口过滤来源：caption 保留；非 PiP、当前 input target 或同 Task 窗口且 target 请求 IME 时，可保留 IME。注意这是**按 Task 限制 Insets 接收**，不是一个 Task 永远对应一个 IME 进程。

`shouldImeAttachedToApp` 又有一串要求：未 organized、无 magnification、app 控制、layering target 属于 Activity、全屏且匹配 DisplayArea bounds。`computeImeParent` 不能安全计算时返回 null，这只是暂缓，不是 detach；可附到 app 时返回 ActivityRecord，否则返回 IME 容器的策略父。`updateImeParent` 再负责换父和 relative layer。换父不建编辑连接、不切用户、也不绕过 policy，详见 13 篇。

### 车机扩展：两个bounds与提交后leash

所核厂商 `DisplayContent.updateImeContainerBoundsForTarget` / `applyImeContainerCrossDcBounds` / `getImeCrossDcBounds` / `reportImeTargetWindowInfo` 支持panel-wide root：

- **layering target 的 root Task** 与当前 immersion owner 精确匹配，由它决定 cross-DC 容器的 override 范围；不去读任意叶 Task 来猜整面板。
- **input target 的 token bounds** 用于上报编辑目标，另外还报 IME 容器的 layout bounds；配置向子窗口传播时两者不能混用。
- 配置或 target 变化时重算，几何未变就不报，连续变更合并为最新值；organized 容器不覆盖 bounds。
- `InputMethodService.onImeTargetWindowBoundsChanged` 等是厂商内部接口；各 IME 怎样使用未核，不能当公开的跨屏定位 API。

所核 `InsetsSourceProvider.updateControlForTarget` 对 IME 追加了一个步骤：初始化 Transaction **committed 后**再核当前 control 并通知 ready，避免 Transition 持事务时 client 先写、随后被初始化覆盖。`InsetsController.show` 对 requested 已置但本屏 source 未可见的重复 show，可调厂商的 `InputMethodManager.restartInputForImeShow`；这不是 app 轮询搬键盘的方案。IME 可见或 input target 变化还会触发导航高亮权限更新，但它不是编辑/首帧完成条件。

# 生命周期、线程与性能

| 生命周期 | 准确边界 |
|---|---|
| frames/provider | 窗口布局更新；source可保留而无有效visible几何 |
| control/leash | 跟target/来源表面就绪，交接撤旧；Java对象非null不证明权限仍有效 |
| served连接 | 跟View焦点/restart/detach；hide可保留，旧连接deactivate后迟到命令不可写 |
| session/channel | 跟方法/客户端/用户；迟到session丢弃并dispose，与dispatcher通道不同 |
| IME service/token/window | 绑定、用户、display决定；show可复用，不是每次新建 |
| IME内容View | onCreateInputView与onStartInputView不同；onStartInput不必伴随show |

**线程/锁**：ViewRoot 与 Insets 派发跑在所属 Looper；IMM 的 `startInputInner` 不持锁任意调 View，必要时切到 View 的 handler；连接可以自供 handler。WM 状态受全局锁保护，traversal 可由 AnimationHandler 调度，同步 relayout 也能在 Binder 请求内 force placement——所以不能说 layout 只在单一 Handler 线程。IMMS 有自己的 ImfLock；WM 的显隐 listener 和 reportImeControl 用 post，避免持 WM 锁进入 IMMS。IME wrapper 切到 IME Looper，app 连接 wrapper 切到连接 Looper；SF 的提交/合成又是另一套节拍。

| 成本 | 合并/优化 | 排查 |
|---|---|---|
| 全局layout/同步relayout | traversal去重/defer、layoutNeeded、本地计算/async | trace中持续layoutNeeded与同步原因 |
| 内容重测量 | 当前遍历合并、动画可transform | 每progress改尺寸、重复避让 |
| controls派发 | state比较、pending target、序号 | null leash等待draw/given/commit还是撤权 |
| 编辑IPC | session校验、batch、cursor去重 | 大文本查询、TextWatcher、漏endBatchEdit |
| 车机bounds | 未变不报、合并最新 | root/leaf与target/layout bounds读错 |

测键盘耗时时，至少拆开这几段：请求、session ready、IME 绘制/given Insets、leash ready、动画开始/结束。ImeTracker 的阶段有助于把各段关联起来，但不是每帧上屏的证明；设备 flag 与实际 IME 性能未做审计。

# 应用与适用场景

## API与边界

| API | 用途与限制 |
|---|---|
| `Window.setDecorFitsSystemWindows(false)` | app显式内容避让；不改Task bounds、不禁IME动画 |
| Insets listener / `requestApplyInsets` | 重新派发/分配子树信息，不重建session |
| `WindowInsets.getInsets` / `isVisible` | 相对本窗口占用/可见分别问；组合types每边取max，不相加 |
| `getInsetsIgnoringVisibility` | mask含IME抛异常，没有固定公开最大键盘高度 |
| `WindowInsetsController.show/hide` | 显隐意图，可延迟或被政策约束 |
| Animation Callback / `controlWindowInsetsAnimation` | 观察≠控制；申请控制等onReady、处理cancel、finish |
| IMM show/hide | 所核修订转InsetsController；返回/ResultReceiver非上屏回执，Android16 target可影响hide返回值 |
| InputConnection / EditorInfo | 自定义编辑器需实现组合/选区/查询/关闭，不只commitText |
| WindowLayout / InsetsSourceControl / ControlTarget | **系统内部**，非普通SDK布局接口 |
| Session请求/WM target/厂商几何回调 | **系统或厂商内部**，不能绕WM/IMMS校验 |

`WindowInsets.CONSUMED` 会让子树失去这一次的 Insets 信息，ViewGroup 可以就此停止向子级分发；但它**不隐藏 IME、不停系统动画、也不恢复已 fit 缩小的 frame**。Animation Callback 的 DISPATCH_MODE_STOP 管的是另一件事——动画回调的传播。观察回调无需拿 leash；动画可以按 shown/hidden 端点布局后做 progress 变换，系统不承诺每个 progress 都同步改窗口尺寸。

传统的 RESIZE/PAN/NOTHING 仍有兼容分支：`ViewRootImpl.adjustLayoutParamsForCompatibility` 把它们映射到 fit types 或内部 IME parent 标记；显式 fit、edge-to-edge、fullscreen 与 target SDK 都影响适用条件。不能承诺 adjustResize 让所有窗口缩小，更别把 PAN、resize、每帧 padding 叠加着用。

## 示例一：公开API的Activity，根独占避让

Kotlin平台View，正常注册Activity即可；root负责所列types，子控件不重复避让。点击后已有窗口焦点才show，不在onCreate盲目请求；不接管系统键盘动画。

```kotlin
import android.app.Activity
import android.os.Bundle
import android.view.WindowInsets
import android.widget.*
class InsetsEditorActivity : Activity() {
    override fun onCreate(state: Bundle?) {
        super.onCreate(state)
        window.setDecorFitsSystemWindows(false)
        val root = LinearLayout(this).apply { orientation = 1 }
        val edit = EditText(this)
        val show = Button(this).apply { text = "编辑" }
        root.addView(edit); root.addView(show); setContentView(root)
        root.setOnApplyWindowInsetsListener { v, wi ->
            val i = wi.getInsets(WindowInsets.Type.systemBars() or WindowInsets.Type.ime())
            v.setPadding(16 + i.left, 16 + i.top, 16 + i.right, 16 + i.bottom)
            wi // 子控件不再处理同组类型，但保留其他信息
        }
        show.setOnClickListener {
            if (edit.requestFocus() && edit.hasWindowFocus())
                window.insetsController?.show(WindowInsets.Type.ime())
        }
    }
}
```

16 是示例的基准 px，产品请用资源/dp；每次都从基准计算，不要累计已加过 Insets 的 padding。把列表滚到光标还需独立的滚动策略，padding 解决不了全部软键盘问题。

## 示例二：公开IME服务类，组合与提交不是按键回放

需工程注册BIND_INPUT_METHOD保护的service及input-method元数据，由用户启用；这是完整服务类，不是量产键盘。每次取当前连接，batch成对结束。

```kotlin
import android.inputmethodservice.InputMethodService
import android.view.View
import android.widget.Button
class WordIme : InputMethodService() {
    private var composing = false
    override fun onStartInput(info: android.view.inputmethod.EditorInfo?, restarting: Boolean) {
        super.onStartInput(info, restarting)
        composing = false
    }
    override fun onCreateInputView(): View = Button(this).apply {
        text = "组合 / 提交「你好」"
        setOnClickListener {
            val ic = currentInputConnection ?: return@setOnClickListener
            ic.beginBatchEdit()
            try {
                if (composing) ic.commitText("你好", 1)
                else ic.setComposingText("你好", 1)
                composing = !composing
            } finally { ic.endBatchEdit() }
        }
    }
}
```

注意连接操作不选择 control target；batch 也不是数据库式的原子事务；hide 与完成组合词的 UX 要另行设计。

## 真实调用方、替代与坑

| 已核调用方 | 真实用途 |
|---|---|
| `TextView.onTouchEvent`、`onCreateInputConnection` | 可编辑触摸完成调IMM.show；输出EditorInfo/EditableInputConnection，触摸≠连接≠显示 |
| `InputMethodService.sendKeyChar`、`onComputeInsets` | 非特殊字符可commitText；独立计算content/visible/touchable区域 |
| `DisplayImeController.PerDisplay.startAnimation` | control leash位置/alpha事务与系统协调，不创建编辑连接 |

| 不适用场景 | 替代方案 |
|---|---|
| touch未到键盘/窗口 | 回05查输入命中与touchable region，不查commitText |
| 无焦点/空连接、自定义画布编辑 | 查served/EditorInfo，正确实现InputConnection，不靠padding造资格 |
| 后台强制键盘、任意障碍物避让 | 合法前台交互/显示政策；组件anchor/碰撞布局，不滥用show或四边Insets |
| SCVH/windowless、首帧检测 | 按对应版本核embedded关系；用绘制/同步/Transition信号，不借IME动画证明 |

| 现象 | 原因线索 | 按层处理 |
|---|---|---|
| 键盘上方空白 | frame已fit，内容又扣；IME内容区域错 | 比frame/source/Insets/padding，唯一避让拥有者 |
| show true没出现 | 意图已收，session/policy/leash未满足 | served→requested→display→session→draw/given→control |
| hide true仍有视觉 | target返回语义/退出动画 | 看实际Insets/适用回调，不看布尔完成 |
| control无leash/闪跳 | readiness或交接事务竞态 | target/序号/draw/given/commit，勿写null leash |
| 输入旧框/inactive | restart/deactivate/缓存连接 | 当前startInput取连接，非requestLayout问题 |
| 打字正常光标定位失败 | 未订阅/未实现/跨display | 查cursor请求结果、模式与坐标 |
| 副屏点框主屏键盘 | fallback/user策略 | 分别核app/IME display、user、host |
| panel-wide定位错 | layering root与input bounds混用 | root ownership、override、厂商几何接口 |
| consume后子布局错/动画卡 | 子信息丢失/每帧重测量 | 类型分工；布局端点+transform择优 |

# 苏格拉底提问

## Q1 · L1 概念澄清

全屏frame内避让300，与frame先缩小300是同一策略吗？Insets必相同吗？

<details>
<summary>参考思路</summary>

不是：前者内容避让，后者外框拟合。来源与观察frame相交不同，后者Insets可小或零。对照computeFrames、getInsetsState与实际客户端frame，重复叠加才可能出空白。

</details>

## Q2 · L2 假设探查

焦点窗口一定是IME control target吗？

<details>
<summary>参考思路</summary>

分屏/overlay/fallback都可否定。input来自编辑关系，layering来自层级，control经computeImeControlTarget/getImeHost，parent又是显示树选择。分别问谁编辑、相对谁、谁移动、挂哪里。

</details>

## Q3 · L3 因果追问

去掉leash初始化、draw/given Insets就绪门槛，会更快吗？

<details>
<summary>参考思路</summary>

getControl与ImeInsetsSourceProvider.isLeashReadyForDispatching有明确门槛。client可抢先写，随后系统初始化覆盖；或拿错误区域做动画，闪跳。车机committed后派发针对这种交错。少等待可能换来竞态，而非端到端更快。

</details>

## Q4 · L4 边界测试

跨屏commitText成功，能证明cursor updates与parent正确吗？

<details>
<summary>参考思路</summary>

不能。改字不依赖屏坐标；requestCursorUpdatesInternal跨display会拒绝，parent还受layering/control/容器条件。分别核显示政策、连接、光标请求和父层。

</details>

## Q5 · L5 关联迁移

requestLayout为什么修不好旧编辑器连接？

<details>
<summary>参考思路</summary>

它推进几何，不让旧session/active校验通过。应核startInput/restart/deactivate与IME缓存；只有具体焦点/几何变化间接影响关系时才有关，不能因都发生屏上就合并。

</details>

## 思想实验：切框、跨逻辑屏与hide交错

A正在编辑；用户点另一逻辑display的B，同时A hide、cross-DC root变bounds，Shell仍有control。怎样判当前有效状态？

<details>
<summary>参考推演</summary>

A请求位可清而退场animating尚在；B焦点/连接可先于WM input更新，layering可先变，parent可暂缓。Shell转收B意图，不应让旧A命令任意覆盖。frames/state/control各序号、连接session各校验，不是一个全局编号。layout范围读layering root，编辑bounds读input token，几何合并最新。最终按用户/policy/当前输入和控制关系收敛。[推断] 无实机时序/flag只能列合法交错，不断言本次竞态。

</details>

## Q6 · L6 反向论证

「IME只是窗口，修frame/layer/parent就完成全部架构」怎样反驳？

<details>
<summary>完整推理</summary>

硬件输入有连接无软键盘显示，证明连接≠show；布局正确但旧连接被拒，证明窗口≠编辑正确；跨屏可打字却cursor请求失败，证明编辑≠几何全部正确。反方向有效连接也不绕HIDE、不保证given Insets或leash ready。应承认IME包含窗口，否认窗口一维足够覆盖它的服务、权限与编辑协议。

</details>

# 知识地图

> 外框先裁决，占用按观察窗口计算，钥匙交app/Shell，改稿专线交当前IME：协作但不合并。

1. **几何分层**：attrs/bounds→frames→placement/回报→View内容；buffer另算。
2. **状态与权力分离**：State不是Control；input/layering/control/parent不等价。
3. **编辑非touch回放**：dispatcher通道、IME session通道、编辑Binder分开；hide非销毁连接。

延伸阅读：10 篇看窗口身份，05 篇看设备输入，13 篇看显示换父，Display/User 篇看跨屏用户；SCVH17 按版本独立。实践上：对比 frame 拟合与内容避让、记录一次连接 restart、分别记录 app/IME/user/targets 及两个 bounds，每次只改一个策略。

**未核边界**：未审全部IME应用、手写/语音/内联建议；设备flag、用户分配、显示配置与IME实际使用厂商几何回调未核。首帧、完整reparent与native渲染留给专题。

# 源码路径参考

| AOSP相对路径（目录内文件列名） | 重点 |
|---|---|
| `frameworks/base/core/java/android/view/`：`WindowLayout.java`、`WindowManager.java`、`ViewRootImpl.java` | frame/尺寸/拟合、relayout与遍历 |
| `frameworks/base/core/java/android/view/`：`InsetsState.java`、`InsetsSource.java`、`WindowInsets.java`、`WindowInsetsAnimation.java` | 数据、计算、公开查询/消费/回调 |
| `frameworks/base/core/java/android/view/`：`InsetsController.java`、`InsetsSourceConsumer.java`、`InsetsSourceControl.java`、`ImeFocusController.java`、`ViewGroup.java` | 控制、焦点与分发 |
| `frameworks/base/services/core/java/com/android/server/wm/`：`DisplayPolicy.java`、`DisplayContent.java`、`WindowState.java` | 布局、source、targets/parent、车机bounds |
| `frameworks/base/services/core/java/com/android/server/wm/`：`WindowSurfacePlacer.java`、`RootWindowContainer.java`、`WindowManagerService.java`、`Session.java` | traversal/placement、回报、请求位 |
| `frameworks/base/services/core/java/com/android/server/wm/`：`InsetsStateController.java`、`InsetsPolicy.java`、`InsetsSourceProvider.java`、`ImeInsetsSourceProvider.java`、`InsetsControlTarget.java` | 映射、过滤、就绪与listener |
| `frameworks/base/core/java/android/view/inputmethod/`：`InputMethodManager.java`、`IInputMethodManagerGlobalInvoker.java`、`RemoteInputConnectionImpl.java`、`BaseInputConnection.java` | 开始输入、现代显隐、连接与编辑 |
| `frameworks/base/services/core/java/com/android/server/inputmethod/`：`InputMethodManagerService.java`、`InputMethodBindingController.java`、`ImeVisibilityStateComputer.java` | 用户/display、绑定/session、显隐 |
| `frameworks/base/core/java/android/inputmethodservice/`：`InputMethodService.java`、`IInputMethodWrapper.java`、`RemoteInputConnection.java` | IME线程/UI区域与远端编辑 |
| `frameworks/base/core/java/com/android/internal/inputmethod/EditableInputConnection.java`、`frameworks/base/core/java/android/widget/TextView.java` | 普通编辑器与实际调用方 |
| `frameworks/base/libs/WindowManager/Shell/src/com/android/wm/shell/common/`：`DisplayInsetsController.java`、`DisplayImeController.java` | remote控制、回报与动画 |

# 变更记录

| 日期 | 版本 | 内容 |
|---|---|---|
| 2026-11-17 | v1.0 | 新增独立布局/Insets/IME架构文；核Android16现代显隐/连接/控制，单列车机cross-DC与提交后leash差异及未核范围 |
| 2026-11-27 | v1.1 | 通俗化改写流程叙述与结论段，事实、结构与源码引用不变。 |
