---
title: "03 - Android onHoverEvent 悬停事件链路"
date: 2026-11-27
summary: "onHoverEvent 是「指针悬停」输入相位落在 View 树上的回调入口；硬件只报位置流，ENTER/EXIT 是系统在窗口级和 View 级各合成一层得出的边沿"
status: 已定稿
version: v1.8
author: 我
---

::: {.callout .info}
**源码基线**：Android 16。Compose 部分已对照 androidx 源码逐文件核对（`AndroidComposeView`、`PointerInputEventProcessor`、`HitPathTracker`、`Hoverable`、`PointerIcon`，路径见文末）。仅应用侧消费者（车机 `VolumeOsdHost`）为厂商树特有。正文定位代码只用**类名 + 方法名**（必要时附文件路径），不写行号——代码一直在变，行号必然漂移。文件路径速查见文末「源码路径参考」。
:::

# 🧱 第一性原理拆解：onHoverEvent

## 一句话定义
> `onHoverEvent` 是 View 树收到「指针悬停」类 `MotionEvent`（`ACTION_HOVER_ENTER/MOVE/EXIT`）时回调的入口——处理**指针在界面上游走但没按下**这个交互维度。

## 它解决什么问题？
没有它时，UI 只知道两态：「按下/没按下」。而指针设备天然存在第三态：**悬停在控件上方**。没有 hover 通道的代价：网页式悬停高亮、tooltip、音量 OSD「指针停上面就别消失」这类交互全都做不了；要么靠 MOVE 猜、要么自己监听鼠标位置，每个 app 重复造轮子且无法区分触摸流和悬停流。

## 基本事实（First Principles）
1. **hover 不是独立硬件事件，是状态推导**：输入设备的物理量只有「位置、压力、按钮、在不在 range」。悬停 = 在 range 但无按压/压力为 0——由 InputReader 从原始数据流里算出来。
2. **AOSP 用 4 个 action 值表示它**：`HOVER_MOVE=7`、`SCROLL=8`（悬停滚轮）、`HOVER_ENTER=9`、`HOVER_EXIT=10`（见 `MotionEvent` 常量表），全部属于 `SOURCE_CLASS_POINTER` 类来源。
3. **ENTER/EXIT 是纯合成事件**：硬件永远只报"位置流"。边沿由系统在**两层**各自合成——inputflinger 的 `InputDispatcher`（窗口级）和 View 层的 `ViewGroup.dispatchHoverEvent`（子 View 级）。这是全链路最重要的事实。
4. **hover 和 touch 是同一条坐标流的互斥相位**：`ACTION_DOWN` 会让 InputDispatcher 在找目标时调用 `TouchState.clearHoveringPointers`，对仍在悬停的窗口强制补发 HOVER_EXIT；鼠标抬起后 reader 补一条 HOVER_MOVE 恢复悬停（`CursorInputMapper.sync`）。
5. **返回值 = 消费声明**：`onHoverEvent` 返回 true 则整条 `dispatchGenericMotionEvent` 短路，事件不再走 `onGenericMotionEvent`。

## 从零重建
如果你是发明者：设备先报出「位置流 + 是否按压」→ 系统先把**相对位移**积分成绝对坐标（否则鼠标没有"悬停在哪"的概念，`PointerChoreographer.processPointerDeviceMotionEventLocked`）→ 分发器维护"哪个窗口此刻被悬停"，指针跨窗时合成 EXIT/ENTER（`InputDispatcher.getHoveringWindowsLocked`）→ 进程内 View 树同理再合成一层子 View 级边沿 → 最后把三态回调给业务。每一步都是「谁拥有坐标与状态，谁负责合成边沿」的落地。

# 🎓 费曼讲解：onHoverEvent

## 生活类比
> 想象手指悬在一排按钮上方 1 厘米处移动：掠过哪个按钮哪个亮起（HOVER_ENTER/MOVE）；移开就熄灭（HOVER_EXIT）；戳下去（DOWN）才是"点击"，同时悬停立即终止。onHoverEvent 就是那盏"亮起/熄灭"灯的回调。

::: {.callout .warn}
⚠️ 类比局限：真实系统里"手指"不一定是手——车机上多半是触控板的鼠标指针、触控笔悬空、或 TalkBack 的"触摸探索"；且 ENTER/EXIT 不是硬件发的，是系统替你数出来的边沿。
:::

## 通俗解释
鼠标滑动时驱动只报"移动了多少、按没按键"。framework 先翻译成"指针此刻在屏幕坐标 (x,y)"；InputDispatcher 记住"指针悬在哪个窗口"，指针从窗口 A 滑到 B 时给 A 发 EXIT、给 B 发 ENTER，之后都是 MOVE。事件经 socket 进 app 进程，`ViewRootImpl` 分给 View 树；`ViewGroup` 又在树内做同样的事——指针从子 View 甲移到乙，甲收 EXIT、乙收 ENTER。最终落到某个 View 的 `onHoverEvent`，默认做三件事：发无障碍事件、鼠标悬在滚动条上时唤醒滚动条、若是可点击控件就切换 hovered 状态。

## 🔴 难点标记
1. **两层边沿合成容易误以为是硬件直发**：native 合成了 ENTER，View 层为何再合成一次？——native 只知道"哪个窗口"，不知道"窗口里哪个子 View"，且 View 树动态变化（detach/拦截/加 view）。理解「状态属主负责合成边沿」，链路就不神秘了。

# 🏗️ 架构设计：onHoverEvent

## 组成与职责

| 组件 | 职责 | 关键符号 |
|---|---|---|
| EventHub/InputReader | 读 evdev 原始流 | `EventHub::getEvents` / `InputReader::loopOnce` |
| CursorInputMapper | 鼠标→HOVER_MOVE/SCROLL | `sync`（经 `accumulator/CursorScrollAccumulator` 与 pointer velocity control 派生 hover 与滚轮事件） |
| TouchInputMapper | 触屏/触控笔 hover | `dispatchHoverEnterAndMove` / `dispatchHoverExit` |
| TouchpadInputMapper | 触控板手势→hover | `processGestures` + `gestures/UncapturedGestureConverter` |
| PointerChoreographer | 相对位移积分→绝对坐标、光标 sprite | `processPointerDeviceMotionEventLocked` |
| InputDispatcher | **窗口级边沿合成**+发布 | `getHoveringWindowsLocked`、`publishMotionEvent` |
| InputConsumer | app 侧 batching（不 resample） | `consume` / `consumeBatch` |
| ViewRootImpl | stage 管线、分岔、PointerIcon/tooltip | `ViewPostImeInputStage.onProcess` |
| View/ViewGroup | **子 View 级边沿合成**、默认 hover 行为 | `dispatchHoverEvent`、`onHoverEvent`、`onInterceptHoverEvent` |
| TouchExplorer | 无障碍：手指→合成 hover | `sendMotionEvent` |
| Compose | 第二套 hit-test 边沿合成 | `PointerInputEventProcessor`、`HitPathTracker.dispatchChanges` |

::: {.diagram caption="onHoverEvent 全链路结构"}
```mermaid
flowchart LR
    subgraph inputflinger[frameworks/native inputflinger]
        EV[EventHub evdev] --> IR[InputReader loopOnce]
        IR --> M[CursorInputMapper 鼠标<br/>TouchInputMapper 触屏笔<br/>TouchpadInputMapper 触控板]
        M -->|HOVER_MOVE 位置 INVALID| PC[PointerChoreographer<br/>积分重写绝对坐标]
        PC --> D[InputDispatcher<br/>getHoveringWindowsLocked<br/>合成窗口级 ENTER/EXIT]
    end
    D -->|socket InputChannel| C[InputConsumer<br/>batch 不 resample]
    C -->|JNI InputEventReceiver| VR[ViewRootImpl<br/>ViewPostImeInputStage]
    VR --> V[View.dispatchGenericMotionEvent<br/>→ dispatchHoverEvent]
    V --> VG[ViewGroup 合成子 View<br/>ENTER/EXIT + onInterceptHoverEvent]
    VG --> OH[View.onHoverEvent<br/>a11y/滚动条/setHovered]
    OH -->|Compose| AC[AndroidComposeView<br/>→ HitPathTracker 二次合成]
    AC --> H[Modifier.hoverable<br/>HoverInteraction]
```
:::

## 关键设计决策

| 决策 | 备选方案 | 为什么这样选 | 代价 |
|---|---|---|---|
| ENTER/EXIT 双层合成（dispatcher 窗口级 + ViewGroup 子 View 级） | 一层合成到底 | 窗口归属和 View 命中是两个不同属主的状态；View 树动态变化 native 不感知 | 同一物理事件可能被 `setAction` 改写多次，读日志要有预期 |
| 鼠标 hover 只带 `AXIS_RELATIVE_X/Y`，绝对坐标在 PointerChoreographer 统一积分 | reader 直接算绝对坐标 | 光标位置是全系统单一状态（跨窗口跨设备），必须收口在 dispatcher 进程 | Android 16 架构从 reader 搬到 `PointerChoreographer`，读旧文档会踩坑 |
| HOVER_MOVE 参与 batching 但不参与 resample | 一并插值 | 悬停轨迹不影响内容渲染正确性，插值浪费 CPU | 高频 hover 移动积批，vsync 驱动吐出（`InputConsumer.consumeBatch`；`resampleTouchState` 非 MOVE 直接 return） |
| `onHoverEvent` 默认实现（`isHoverable` 命中）返回 true 前仍调 `dispatchGenericMotionEventInternal` | 严格短路 | 兼容历史上在 `onGenericMotionEvent` 里处理 HOVER_MOVE 的 app | 返回值语义比直觉宽松 |
| hoverable 才默认 `setHovered` | 所有 View 都置 hovered | 防止无意义的状态刷新风暴 | 非 clickable 的 View 必须自己覆写才有 hover 状态 |

# ⚙️ 实现流程：onHoverEvent

## 流程 1：从硬件到 View.onHoverEvent（鼠标移动 + 滚轮）

::: {.diagram caption="hover 事件全链时序（鼠标）"}
```mermaid
sequenceDiagram
    participant Drv as evdev 驱动
    participant EH as EventHub/InputReader
    participant CM as CursorInputMapper
    participant PC as PointerChoreographer
    participant DP as InputDispatcher
    participant IC as InputConsumer(app进程)
    participant VR as ViewRootImpl
    participant V as View.onHoverEvent
    Drv->>EH: REL_X/REL_Y + REL_WHEEL
    EH->>CM: RawEvent
    CM->>PC: NotifyMotionArgs HOVER_MOVE<br/>（仅 RELATIVE_X/Y，位置 INVALID）
    PC->>PC: PointerController.move 积分
    PC->>DP: 重写 AXIS_X/Y + xCursorPosition 为绝对坐标
    DP->>DP: getHoveringWindowsLocked<br/>旧窗口→EXIT 新窗口→ENTER 已拥有→MOVE
    DP->>IC: publishMotionEvent 写 socket
    IC->>IC: HOVER_MOVE 进 batch（不 resample）<br/>vsync 帧驱动 consumeBatch
    IC->>VR: JNI 回调 dispatchInputEvent
    VR->>V: stage 链→mView.dispatchPointerEvent<br/>→dispatchGenericMotionEvent→dispatchHoverEvent→onHoverEvent
```
:::

| 步骤 | 方法 / 调用点 | 做了什么、为什么 |
|---|---|---|
| 1 | `CursorInputMapper::sync` | `moved\|\|scrolled` 且未按下且 source=MOUSE → 发 `HOVER_MOVE`，只带相对轴（PRESSURE 置 0） |
| 2 | `CursorInputMapper::sync`（滚轮分支） | `scrolled` 时发 `AXIS_V/HSCROLL`+`ACTION_SCROLL`；滚轮事件前会强制补一条零位移的 HOVER_MOVE，好让 dispatcher 有机会生成 ENTER（TODO b/407018146） |
| 3 | `PointerChoreographer.processPointerDeviceMotionEventLocked` | 相对位移经 PointerController 积分成绝对坐标并**重写事件** |
| 4 | `InputDispatcher.getHoveringWindowsLocked` | 比对新旧 TouchState 的悬停指针归属：旧窗口失指针→`HOVER_EXIT`、新→`HOVER_ENTER`、已拥有→MOVE |
| 5 | `InputDispatcher` resolvedAction 兜底 | 事件是 HOVER_MOVE 但该 connection 尚未 hover 时，改发 HOVER_ENTER；合成 EXIT 时的坐标沿用上一条事件的坐标 |
| 6 | `InputDispatcher.publishMotionEvent` | 经 `InputPublisher` 写 socket（`InputTransport`），发布时按窗口 Transform 把坐标换算到窗口空间 |
| 7 | `InputConsumer::consume` | HOVER_MOVE 开 batch；`resampleTouchState` 非 MOVE 直接 return——**hover 不插值** |
| 8 | `android_view_InputEventReceiver`（JNI） | fd 挂 Looper → `consumeEvents` → Java `MotionEvent` → `dispatchInputEvent` |
| 9 | `ViewRootImpl.WindowInputEventReceiver.onInputEvent` | UI 线程 `enqueueInputEvent` 入队 → stage 链 |
| 10 | `ViewPostImeInputStage.onProcess` | **关键分岔**：source 属于 `SOURCE_CLASS_POINTER` 的事件走 `processPointerEvent`。坐标方面，常规屏幕场景下屏幕→窗口坐标变换在 `InputPublisher` 发布时已经完成，`EarlyPostImeInputStage` 只在兼容缩放（`mTranslator`）场景下再换算一次 |
| 11 | `ViewRootImpl.processPointerEvent` → `mView.dispatchPointerEvent` | 非 touch → `View.dispatchGenericMotionEvent` |
| 12 | `View.dispatchGenericMotionEvent` | HOVER_* → `dispatchHoverEvent`；ViewRootImpl 在派发返回后跑 `maybeUpdatePointerIcon` + `maybeUpdateTooltip` |

```java
// View.dispatchGenericMotionEvent —— hover 事件的路由分岔
public boolean dispatchGenericMotionEvent(MotionEvent event) {
    final int source = event.getSource();
    if ((source & InputDevice.SOURCE_CLASS_POINTER) != 0) {
        final int action = event.getAction();
        if (action == MotionEvent.ACTION_HOVER_ENTER
                || action == MotionEvent.ACTION_HOVER_MOVE
                || action == MotionEvent.ACTION_HOVER_EXIT) {
            if (dispatchHoverEvent(event)) {   // ← hover 专用通道
                return true;
            }
        } else if (dispatchGenericPointerEvent(event)) {
```

## 分岔辨析：ACTION_SCROLL 不是 hover 事件，OnHoverListener 收不到它

**一句话**：`OnHoverListener` 是**接收者接口**——订阅"指针悬停"这一相位的状态流；`ACTION_SCROLL` 是**事件类型**——悬停相位下的滚轮增量流。两者共享同一相位、同一投递目标，但在 `View.dispatchGenericMotionEvent` 的分岔处就此别过，互不见面。

| 维度 | hover 事件族（OnHoverListener） | ACTION_SCROLL |
|---|---|---|
| 本质 | View 级**回调接口**（`View.setOnHoverListener`） | `MotionEvent` 的一个 **action 值**（`ACTION_SCROLL`） |
| 事件 | `ACTION_HOVER_ENTER / MOVE / EXIT` | `ACTION_SCROLL` |
| View 层路由 | `View.dispatchGenericMotionEvent` → `dispatchHoverEvent` → `OnHoverListener.onHover` / `onHoverEvent` | 同一入口 → `dispatchGenericPointerEvent` → `onGenericMotionEvent` / `OnGenericMotionListener` |
| 载荷 | 坐标流（x, y）——"指针在哪" | `AXIS_HSCROLL / AXIS_VSCROLL` 增量——"内容滚多少"；坐标仅附带指明指针位置 |
| 边沿 | ENTER/EXIT 由 dispatcher 与 `ViewGroup.dispatchHoverEvent` 两层合成 | **零边沿**：滚轮不动指针、不进 hover 状态机，不产生任何 ENTER/EXIT |
| 默认消费者 | 悬停高亮、tooltip、PointerIcon、无障碍 | `ScrollView` / 列表容器把它转成 `scrollBy` |
| Compose 对照 | `PointerEventType.Enter / Move / Exit` | `PointerEventType.Scroll` + `scrollDelta` |

两者的**交集**只有前提条件：都要求指针处于无按压的悬停相位、同属 `SOURCE_CLASS_POINTER`、都按"指针此刻压着谁"投递（不做焦点路由）。生成侧也同源：`CursorInputMapper.sync` 把 `REL_WHEEL` 翻成 `ACTION_SCROLL + AXIS_*SCROLL`，把 `REL_X/Y` 翻成 `HOVER_MOVE`——同一台设备、两个 action 值而已。

:::: {.callout .warn}
**最常见的坑**：在 `OnHoverListener` 里等滚轮事件，永远等不到。处理滚轮要用 `setOnGenericMotionListener`，在回调里判 `event.getAction() == MotionEvent.ACTION_SCROLL` 再取 `event.getAxisValue(MotionEvent.AXIS_VSCROLL)`。两条通道要分别注册。
::::

## 流程 2：ViewGroup 的 ENTER/EXIT 边沿合成与拦截

| 步骤 | 方法 / 调用点 | 做了什么 |
|---|---|---|
| 1 | `ViewGroup.onInterceptHoverEvent`（由 `dispatchHoverEvent` 先问） | 默认只在「SOURCE_MOUSE + action 为 HOVER_MOVE/ENTER + 点在自身滚动条上」时返回 true；返回 true 后子收 EXIT、父收 ENTER |
| 2 | `ViewGroup.dispatchHoverEvent`（倒序子命中） | 顶到底找 `isTransformedTouchPointInView` 命中的 child，建新 `HoverTarget` 链表并从旧链表摘除 |
| 3 | MOVE→ENTER 合成 | child 未 hover 过 → `eventNoHistory.setAction(HOVER_ENTER)` 先发 enter 再发 move（复用同一事件对象） |
| 4 | MOVE→EXIT 合成 | 旧 hover child 不再命中 → 先发一条 `setHoverExitPending(true)` 标记的 MOVE（告知这是退场前最后一条），再发合成 EXIT（返回值被忽略） |
| 5 | `mHoveredSelf` 翻转 | 同样合成 ENTER/EXIT，最后落 `super.dispatchHoverEvent`（= View：listener→onHoverEvent） |
| 6 | `ViewGroup.exitHoverTargets`（detach 兜底） | View 移除时合成 (0,0) 的 HOVER_EXIT，保证状态不粘死 |
| 7 | `View.onHoverEvent`（默认实现） | 见下摘录 |

```java
// View.onHoverEvent（节选）—— 默认实现做四件事
public boolean onHoverEvent(MotionEvent event) {
    if (mTouchDelegate != null && dispatchTouchExplorationHoverEvent(event)) return true; // ① a11y 委托
    ... // ② 无 hovered 子 view 且点在界内 → sendAccessibilityHoverEvent(TYPE_VIEW_HOVER_ENTER/EXIT)
    if ((action == ACTION_HOVER_ENTER || action == ACTION_HOVER_MOVE)
            && event.isFromSource(InputDevice.SOURCE_MOUSE)
            && isOnScrollbar(event.getX(), event.getY())) {
        awakenScrollBars();                                             // ③ 唤醒滚动条
    }
    if (isHoverable() || isHovered()) {  // ④ clickable/long/contextClickable 且 enabled
        switch (action) {
            case ACTION_HOVER_ENTER: setHovered(true); break;           // → ripple/drawable state
            case ACTION_HOVER_EXIT:  setHovered(false); break;
        }
        dispatchGenericMotionEventInternal(event);                      // 兼容旧 app
        return true;                                                    // 已 setHovered 即视为消费
    }
    return false;
}
```

## 流程 3：hover 的视觉反馈——光标 sprite 与控件状态机

hover 交互的三个视觉反馈落在三个不同机制里：「光标」是 **system_server 画的独立合成层**（应用只能选样式），「悬停高亮」「点击涟漪」是 **应用进程内 drawable 状态机**。

### 光标（PointerIcon sprite）

| 环节 | 符号 | 做什么 |
|---|---|---|
| 选样式 | `View.onResolvePointerIcon` | View/ViewGroup 逐层命中，返回 `mMousePointerIcon`（app 用 `setPointerIcon` / Compose `pointerHoverIcon` 设的）或 null |
| 触发时机 | `ViewRootImpl.maybeUpdatePointerIcon` → `updatePointerIcon` | 每次 `processPointerEvent` 返回后跑；HOVER_ENTER/EXIT 先把 `mResolvedPointerIcon` 置 null 强制重解析 |
| 跨进程 | `InputManagerGlobal.setPointerIcon` | binder 进 IMS（system_server） |
| 路由 | `PointerChoreographer::setPointerIcon` | 按设备 source 路由到 drawing-tablet/stylus/mouse 三类 controller；当 stylus 处于悬停、「显示点按位置」开启、且 app 未 override（TYPE_NOT_SPECIFIED）时，把图标替换为 `TYPE_SPOT_HOVER` |
| 位置与显隐 | `PointerController`（`setPosition`/`fade`/`setCustomPointerIcon`） | 持有光标坐标；超时不动调 `fade` 渐隐 |
| 真正画出来 | `SpriteController`（surface 由 `SpriteController::obtainSurface` 建） | 用 `SurfaceComposerClient::createSurface("Sprite", …eHidden…)` 建 surface，用 `Transaction` 的 `setPosition/setLayer/setMatrix/setAlpha` 更新它；layer 取 IMS 的 `getPointerLayer`，父 surface 按屏选——整条链不经任何 app |

「滑动跟手」就是这条链：每条 HOVER_MOVE 先由 PointerChoreographer 积分并重写成绝对坐标，接着 `pc.move` 更新光标位置，SpriteController 发 `setPosition` 事务，SurfaceFlinger 下一帧合成。所以光标的跟手性只取决于 inputflinger 到 SurfaceFlinger 这一段，app 想拖慢或拖快都做不到。另外，stylus ENTER 时鼠标光标会渐隐——这是 `PointerChoreographer` 里两套 pointer controller 抢同一块屏时的「让位」逻辑。

### 控件反馈（悬停高亮 / 点击涟漪）

`View.setHovered` 先置 `PFLAG_HOVERED`，再 `refreshDrawableState`，drawable 于是收到一个含 `R.attr.state_hovered` 的新 state。这个 state 有两条消费路径：selector 里声明 `<item state_hovered>` 的条目会换图；`RippleDrawable` 走 `onStateChange` 的 hovered 分支。点击那条链是另一回事：`View.onTouchEvent` 的 DOWN 分支调 `setPressed(true, x, y)`，置 `PFLAG_PRESSED` 并 `drawableHotspotChanged` 把 (x,y) 灌给 background/foreground drawable。

::: {.diagram caption="hover/click 视觉反馈的两条链"}
```mermaid
flowchart LR
    subgraph system_server
        PI[InputManagerService] --> PC[PointerChoreographer<br/>setPointerIcon]
        PC --> PCL[PointerController<br/>frameworks/base/libs/input]
        PCL --> SC[SpriteController<br/>SurfaceFlinger 独立合成层]
        SC --> SCREEN[屏幕上的光标]
    end
    subgraph app进程
        OE[onHoverEvent ENTER/EXIT] --> SH[setHovered<br/>state_hovered]
        OT[onTouchEvent DOWN/UP] --> SP[setPressed+setHotspot<br/>state_pressed]
        SH & SP --> RD[RippleDrawable.onStateChange]
        RD --> BG[RippleBackground<br/>悬停淡入]
        RD --> FG[RippleForeground<br/>点击涟漪]
    end
    VRP[ViewRootImpl.updatePointerIcon] -->|binder setPointerIcon| PI
```
:::

```java
// RippleDrawable.onStateChange —— hover 与 click 在同一个状态机里分家
protected boolean onStateChange(int[] stateSet) {
    ...
    for (int state : stateSet) {
        if (state == R.attr.state_enabled) { enabled = true; }
        ...
        else if (state == R.attr.state_pressed)  { pressed = true; }
        else if (state == R.attr.state_hovered)  { hovered = true; }
    }
    setRippleActive(enabled && pressed);              // 前景涟漪：只认 pressed
    setBackgroundActive(hovered, focused, pressed, windowFocused);  // 背景淡入：hover 也点
}
```

::: {.callout .warn}
⚠️ A16 结构坑：`PointerController`/`SpriteController` **已从 frameworks/native 搬进 `frameworks/base/libs/input/`**。创建入口也换到了 IMS 的 JNI 层——`com_android_server_input_InputManagerService.cpp` 里，`NativeInputManager::createPointerController` 建 controller，`NativeInputManager::ensureSpriteControllerLocked` 建 sprite。所以在 native 仓里 grep 是找不到的。
:::

## 流程 4：把系统光标真的驱动起来——两条注入路径的本质区别

想在设备上「看见」hover 全链路（含光标 sprite、PointerIcon 解析、两层边沿合成），注入手段的选取是决定性的：

| 路径 | 入口 | 经 PointerChoreographer | 系统光标 | app 侧 hover |
|---|---|---|---|---|
| `IMS.injectInputEvent`（`input tap` / `input motionevent` / uiautomator / instrumentation） | dispatcher 直插 | **否** | **无光标** | 事件可带 hover action，但光标/PointerIcon 链路全部旁路 |
| `/dev/uhid` 建真鼠标（root） | kernel → EventHub → InputReader → PointerChoreographer → dispatcher | **是** | 有 | 完整 ENTER/MOVE/EXIT + PointerIcon 解析 |

产品化的免 root 路径是 `VirtualDeviceManager.createVirtualMouse`（companion virtual device 框架，`frameworks/base/core/java/android/companion/virtual/VirtualDeviceManager.java`）；IMS 内部另有 `VirtualInputDeviceController.createMouse` → `openUinputMouse` 一条路。演示/验证场景用 `/dev/uhid` 最省事：纯 Java `FileOutputStream("/dev/uhid")` 写 `UHID_CREATE2`+`UHID_INPUT2`（packed LE，HID 描述符 = 3 键 + REL_X/Y + wheel），零编译依赖。

实测结论（qemu 模拟器，root，`CursorInputMapper` Mode=POINTER）：

1. **系统光标 sprite 能被截屏/录屏采到**：有无光标两帧 `screencap` diff 在光标位置精确出 16×19px 箭头；`screenrecord` 帧里同样可见。Sprite surface 与普通 layer 一样进 SurfaceFlinger 合成，不存在「截图采不到光标」的豁免。
2. **全链贯通可回放**：发一条 uhid CLICK（`BTN_MOUSE` 按 80ms），内核先出 `EV_MSC MSC_SCAN`+`EV_KEY`，dispatcher 送出 DOWN（`TouchedWindows` 里可见），最后 Compose Button 的 `onClick` 触发导航；wheel `SCROLL` 则走 `ACTION_SCROLL`。演示视频把光标 sprite、app 级 hover 光晕、点击导航和滚轮同录一屏。
3. **光标位置语义**：每个新开的 uhid 会话，光标都会重置到**屏中心**。光标移动存在指针加速曲线，到屏幕边缘还有钳位，所以要做精确操作，用 ±50 的小步移动（这一段接近线性）。
4. **坑**：`getevent` 经 adb 跑在非 tty 环境下，输出缓冲会被 SIGTERM 丢掉，必须用 `-c N` 计数模式让它数够事件后自然退出。另外每次 `app_process` 运行都会新建设备（event 号递增），进程退出时设备随即移除。

## 生命周期、线程与性能
- **线程**：View 侧全在 UI 线程（ViewRootImpl handler 线程）；native 侧在 inputflinger 专属 `InputThread`。
- **性能**：HOVER_MOVE 会积批，攒到 vsync 到点再整批吐出（`InputConsumer.consumeBatch`），并且**永不重采样**（`resampleTouchState` 对非 MOVE 直接 return）；`dispatchHoverEvent` 全程只复用一个 MotionEvent 加一个 no-history 副本，避免逐事件分配。
- **互斥相位**：`ACTION_DOWN` 会让 InputDispatcher 在 `findTouchedWindowTargets` 里调 `TouchState.clearHoveringPointers`，对窗口补发窗口级 HOVER_EXIT；鼠标抬起后由 `CursorInputMapper.sync` 补一条 HOVER_MOVE 恢复悬停。另外，事件滞留超过 `STALE_EVENT_TIMEOUT`（10s）、且该 display/device 上已无 touching/hovering 指针时，派发循环会按 DropReason::STALE 把它丢弃。
- **基线核验**：AOSP 与车机厂商树的 hover 全链路是同构的——PointerChoreographer 架构、两级边沿合成、`InputDispatcher` 符号逐一一致；在 AOSP 输入层 grep 厂商标记是**零命中**。也就是说 hover 链路是纯上游形态，定制都做在上层（`ViewRootImpl` 的 TOUCH_DEBUG patch 为厂商同步补丁，上游 AOSP 无）。

# 🛠️ 应用与场景

## API 速查

| API | 作用 | 注意点 |
|---|---|---|
| `View.setOnHoverListener` | 纯监听（车机唯一在用形态） | 只在 view **ENABLED** 时被调；return true 会截断 `onHoverEvent` 默认行为 |
| 覆写 `onHoverEvent` | 完全接管 | 不调 super 又 return true → `setHovered` 不翻转、ripple 不亮 |
| `onInterceptHoverEvent` | 容器改路（父夺子 hover） | 拦截/恢复各补发一轮 EXIT+ENTER，状态机要吃双跳变 |
| `android:tooltipText` | 白得悬停 tooltip | 走 ViewRootImpl `maybeUpdateTooltip`→`View.dispatchTooltipHoverEvent`，无需自写；触摸探索开启时不派发 |
| `View.setPointerIcon` / Compose `Modifier.pointerHoverIcon` | 悬停换光标 | `ViewRootImpl.refreshPointerIcon`（用缓存的 `mPointerIconEvent` 重走 `updatePointerIcon`）→ `InputManagerGlobal.setPointerIcon` |
| Compose `Modifier.hoverable` + `collectIsHoveredAsState()` | 声明式 hover | Enter/Exit 在 Compose hit-test 层再合成一次（`PointerInputEventProcessor.process` 对无按压事件逐指针 hit-test 后由 `HitPathTracker.dispatchChanges` 把 Move 改写为 Enter/Exit）；`HoverableNode` 只在 `PointerEventPass.Main` 消费，detach/取消会补发 `HoverInteraction.Exit` |

## 典型用法（真实代码，`VolumeOsdHost`——出自车机应用树；AOSP 无应用侧 hover 消费者）

```java
mOsdView.setOnHoverListener((v, event) -> {
    int action = event.getActionMasked();
    mHovering = (action == MotionEvent.ACTION_HOVER_ENTER)
            || (action == MotionEvent.ACTION_HOVER_MOVE);
    rescheduleTimeoutH();
    return true;
});
// VolumeOsdHost.computeTimeoutH —— 悬停期间换更长的消失超时
private int computeTimeoutH() {
    return (mHovering || mIsDragging) ? mHoveringTimeout : mNormalTimeout;
}
```

## 适用场景

| 场景 | 为什么适合 | 真实使用者 |
|---|---|---|
| 指针停留→延长 OSD/浮层存活 | 恰好需要"在不在上面"的边沿+持续状态 | `VolumeOsdHost`（车机厂商应用树**唯一**消费者，AOSP 无） |
| 悬停高亮选中项 | 三态天然映射选中态 | `DropDownListView`、`MenuPopupWindow`（HOVER_MOVE 更新高亮，EXIT→TOUCH_DOWN 推迟 state 切换） |
| 无障碍触摸探索 | TalkBack 用户手指即"hover" | `TouchExplorer.sendMotionEvent`（单指 MOVE→注入 HOVER_MOVE）、`KeyboardView`、`LockPatternView`、`TouchDelegate` |
| 悬停吞掉不透传 | 防误触 | 旧 ActionBar 菜单 `ActionMenuItemView` 等（覆写 `dispatchHoverEvent` 直落 `onHoverEvent`，"treated as a single component"——子 view 抢不到 hover） |

## 不适用场景与替代方案

| 场景 | 为什么不适合 | 改用什么 |
|---|---|---|
| 手指悬空在电容屏上方 | 电容屏不报 range 内零压力触点（`MultiTouchInputMapper` 判定 `pressure<=0` 需设备报压力轴） | 无——触控笔悬空可以（stylus 在 range 压力 0） |
| 车机旋编旋钮旋转 | `SOURCE_ROTARY_ENCODER` 走 generic motion + `AXIS_SCROLL`（`AbsListView`/`ScrollView` 的 `onGenericMotionEvent`），**不产生 hover** | `onGenericMotionEvent` 处理 AXIS_SCROLL |
| DPAD 走焦高亮 | 键盘焦点是另一套通道 | `View.onFocusChanged` / 焦点框机制 |
| Compose 里手写 ENTER/EXIT 判定 | Compose 自己合成，手判会与 `HitPathTracker` 打架 | `Modifier.hoverable` / `collectIsHoveredAsState()` |

## 常见坑与排查

| 现象 | 原因 | 解决 |
|---|---|---|
| `onHoverEvent` 收到但没有 ENTER | reader 发的就是 MOVE，ENTER 靠 dispatcher/ViewGroup 合成；跨进程链断了就只剩 MOVE | 查 `getHoveringWindowsLocked` 是否把窗口算进 hovering 集合 |
| EXIT 没来、状态粘死 | windowless 窗口/detach 时 native 不补 EXIT | View 层有 `ViewGroup.exitHoverTargets` 兜底但依赖 detach；自定义 View 在 `onDetachedFromWindow` 手动复位 |
| 触摸和悬停串扰 | DOWN 清 hover、UP 补 hover 是设计行为 | 状态机里把"按下期间忽略 HOVER_*"写显式 |
| `setOnHoverListener` 不回调 | view DISABLED（`View.dispatchHoverEvent` 的 listener 门） | 先 enable |
| hover 移动日志高频刷屏 | HOVER_MOVE 积批，vsync 到点整批吐出（一次可能多条） | 过滤时只留 ENTER/EXIT |
| 想在 `onGenericMotionEvent` 里收 hover 收不到 | hover 被 `onHoverEvent` 默认 `return true` 短路（isHoverable 时） | 覆写 `onHoverEvent` return false，或用 listener |
| native 仓里 grep 不到 `PointerController`/`SpriteController` | A16 已搬进 `frameworks/base/libs/input/`，由 IMS JNI 创建 | 直接去 base 的 `libs/input/` 找 |
| Compose 里 HOVER_EXIT 时机「漂」了一帧 | `AndroidComposeView.dispatchHoverEvent` 收到指针仍在界内的 HOVER_EXIT 时，会 `postDelayed` 延后一帧再发，用这一帧等 ACTION_DOWN 到没到（区分 stylus 按下）；紧跟在 ACTION_SCROLL 后面的 HOVER_EXIT 则直接被忽略 | 属 Compose 的刻意消歧，不是 bug；对时序敏感的逻辑别假设 EXIT 即时 |

# 🤔 苏格拉底提问

## 基础检验

**Q1 [概念澄清/L1]**：`ACTION_SCROLL` 是 hover 事件吗？

<details>
<summary>💡 参考思路</summary>

不是 hover 三态之一，但同属"悬停相位"的事件：滚轮滚动时指针必然处于 hover 状态，source 也是 `SOURCE_CLASS_POINTER`，但 action=8 走 `View.dispatchGenericMotionEvent` 的 `dispatchGenericPointerEvent` 分支而非 `dispatchHoverEvent`。

</details>

**Q2 [假设探查/L2]**：「ENTER/EXIT 是驱动直接上报的」这个假设成立吗？

<details>
<summary>💡 参考思路</summary>

不成立。evdev 只有位置/压力/按钮流；ENTER/EXIT 在 `InputDispatcher`（窗口级，`getHoveringWindowsLocked`）和 `ViewGroup.dispatchHoverEvent`（子 View 级）各合成一次，Compose 还有第三次（`HitPathTracker.dispatchChanges`）。证据：`CursorInputMapper.sync` 的 TODO 明说"发零位移 HOVER_MOVE 好让 InputDispatcher 生成 HOVER_ENTER"。

</details>

## 进阶追问

**Q3 [因果追问/L3]**：如果去掉 PointerChoreographer 的坐标重写会怎样？

<details>
<summary>💡 参考思路</summary>

鼠标 HOVER_MOVE 只有 `AXIS_RELATIVE_X/Y`、X/Y 是 INVALID——`ViewGroup` 的命中测试 `isTransformedTouchPointInView` 全部失败，hover 永远落在窗口 root 自己；跨窗口 EXIT/ENTER 也无从判定。它的意义就是把"系统级光标位置"这一唯一状态积分并写回事件。

</details>

**Q4 [边界测试/L4]**：什么情况下 hover 到了窗口却进不了某个子 View？

<details>
<summary>💡 参考思路</summary>

① view 不可见/`canReceivePointerEvents()` false（`ViewGroup.dispatchHoverEvent` 命中判断）；② 父容器 `onInterceptHoverEvent` 返回 true；③ 被更上层 drawing order 的子 view 抢先（`dispatchHoverEvent` 倒序遍历）；④ Compose 层 hit-test 不含该 Modifier 节点。

</details>

**Q5 [关联迁移/L5]**：TalkBack 的"触摸探索"和鼠标 hover 是同一条链吗？

<details>
<summary>💡 参考思路</summary>

是。`TouchExplorer.sendMotionEvent` 把探索中的单指 MOVE 改写成 `ACTION_HOVER_MOVE` 注回输入系统，之后走完全相同的 dispatcher→ViewRootImpl→`dispatchHoverEvent` 链；所以 `View.dispatchTouchExplorationHoverEvent`（TouchDelegate）和 KeyboardView/LockPatternView 的探索悬停逻辑都是给这条合流准备的。

</details>

## 思想实验 🧪

车机后排屏的 SCVH 浮窗（windowless）里放一个需要 hover 的控件，链路能通吗？——能：`WindowlessWindowManager.grantInputChannel` 给 embedded 窗口建了完整输入通道，它有自己的 ViewRootImpl 和全套 stage/hover 分发；hover 边沿合成照常发生。风险不在 hover 而在指针归属：哪个窗口的 `requestInputFocus` 被授予决定指针流给谁。

## 终极问题 🏆

**Q6 [反向论证/L6]**：有人说"onHoverEvent 只是 onTouchEvent 的子集，等 DOWN 来了处理就行"。怎么反驳？

<details>
<summary>💡 参考思路</summary>

三层反驳：① 状态机不同——hover 与 touch 是互斥相位（DOWN 即清 hover，`TouchState.clearHoveringPointers`），onclick 只有按下才知道意图，hover 支持**按下前的预反馈**（高亮/tooltip/OSD 续命）；② 受益人不同——无障碍触摸探索的"悬停=朗读浏览"完全没有 touch 对应物（`TouchExplorer`）；③ 系统行为不同——PointerIcon 解析、滚动条唤醒、a11y 事件都是 hover 相位专属副作用（`ViewRootImpl.maybeUpdatePointerIcon` / `maybeUpdateTooltip`）。等 DOWN 才处理，等于砍掉整个"预交互"维度。

</details>

# 🗺️ 知识地图

## 一句话总结
> onHoverEvent 是"指针悬停"这个输入相位在 View 树上的落点；硬件只报位置流，ENTER/EXIT 是系统在窗口级和 View 级两层替你合成的边沿，你要做的只是把三态当状态机消费掉。

## 核心要点（记住这 3 点就够了）
1. **边沿是合成的**：dispatcher 管"哪个窗口"，ViewGroup 管"哪个子 View"，Compose 还有第三层；排查 hover 问题先问"边沿在哪一层断的"。
2. **hover ≠ touch 子集**：互斥相位、不 resample 只 batching、按下即清空。
3. **车机现实**：屏上 hover 来自鼠标类指针（触控板 mouse 模式/触控笔/注入/触摸探索），车机厂商应用树唯一消费者是 `VolumeOsdHost`；旋编走 generic motion 与 hover 无关。

## 延伸学习
- **深入方向**：`PointerChoreographer`（Android 16 新架构，光标状态收口）、`TouchExplorer` 手势状态机。
- **相关概念**：`onGenericMotionEvent`（hover 的兜底通道）、`PointerIcon`（悬停副作用链）、`onTouchEvent`（互斥相位的另一边）。
- **实践建议**：想看含光标 sprite 的完整链路，用 `/dev/uhid` 建真鼠标（见「流程 4」）；`input` 命令注入只能验证 app 侧事件处理，推不动系统光标。

# 源码路径参考

| 路径 | 内容 |
|---|---|
| `frameworks/native/services/inputflinger/reader/mapper/CursorInputMapper.cpp` | 鼠标 hover/scroll 生成 |
| `frameworks/native/services/inputflinger/reader/mapper/TouchInputMapper.cpp` | 触屏/触控笔 hover |
| `frameworks/native/services/inputflinger/reader/mapper/TouchpadInputMapper.cpp` + `mapper/gestures/UncapturedGestureConverter.cpp` | 触控板 hover |
| `frameworks/native/services/inputflinger/PointerChoreographer.cpp` | 坐标积分/光标 sprite |
| `frameworks/native/services/inputflinger/dispatcher/InputDispatcher.cpp` | 窗口级 hover 合成 |
| `frameworks/native/libs/input/InputConsumer.cpp` | app 侧 batching |
| `frameworks/base/core/jni/android_view_InputEventReceiver.cpp` | JNI 进程边界 |
| `frameworks/base/core/java/android/view/ViewRootImpl.java` | stage 管线 |
| `frameworks/base/core/java/android/view/View.java` / `ViewGroup.java` | 子 View 级合成 + 默认行为 |
| `frameworks/base/libs/input/PointerController.cpp` / `SpriteController.cpp` | 光标位置/渐隐与 sprite 合成层（A16 从 frameworks/native 搬入） |
| `frameworks/base/services/core/jni/com_android_server_input_InputManagerService.cpp` | `NativeInputManager::createPointerController`、`ensureSpriteControllerLocked` |
| `frameworks/base/graphics/java/android/graphics/drawable/RippleDrawable.java` | hover 淡入（background）/点击涟漪（foreground）状态机 |
| `frameworks/base/services/accessibility/java/com/android/server/accessibility/gestures/TouchExplorer.java` | 触摸探索→hover |
| 厂商车机 ROM SystemUI 音量 OSD（类 `VolumeOsdHost`；厂商应用树特有，AOSP 无此调用方） | 车机厂商应用树唯一应用侧消费者 |
| `compose/ui/ui/src/androidMain/kotlin/androidx/compose/ui/platform/AndroidComposeView.android.kt` | Compose 的 hover 事件入口（`dispatchHoverEvent`/`dispatchGenericMotionEvent`，含 EXIT 延迟消歧）——androidx 仓库 |
| `compose/ui/ui/src/commonMain/kotlin/androidx/compose/ui/input/pointer/PointerInputEventProcessor.kt` + `HitPathTracker.kt` | Compose hit-test 与 Enter/Exit 合成（androidx 仓库） |
| `compose/foundation/foundation/src/commonMain/kotlin/androidx/compose/foundation/Hoverable.kt` + `interaction/HoverInteraction.kt`、`compose/ui/ui/src/commonMain/kotlin/androidx/compose/ui/input/pointer/PointerIcon.kt` | `Modifier.hoverable`/`collectIsHoveredAsState`/`pointerHoverIcon`（androidx 仓库） |
