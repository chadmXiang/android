---
title: "02 - Touch Mode 实现原理与切换机制（触摸、按键与焦点）"
date: "2026-11-27"
summary: "Touch Mode 是系统按显示屏维护、每个窗口自己缓存一份的焦点策略开关：现在是触摸态还是导航态。本文把请求、广播、初始化与后台对账四条链路逐阶段讲清楚，并区分开几件容易混为一谈的事：焦点资格、按键消费、默认高亮，以及车机上的历史焦点和 idle-wake 扩展。"
status: "评审中"
version: "v1.6"
author: "我"
---

**Transition 系列总入口**：[从应用启动到动画收尾的全链路导航](../android-transition-end-to-end-guide.html)。本篇解释输入抵达客户端之后，模式和 View 焦点如何参与窗口切换。输入完成、窗口获焦、画面上屏是三个不同时刻的事，本文不把它们当成同一事件。

::: {.callout .info}
**源码基线**：Android 16。正文按**类名 + 方法名**定位。**普通机制**指 Android View/WMS/InputDispatcher 的基础协议；**项目扩展**指当前车机源码中的厂商补丁；**运行时待验证**指必须由具体设备、资源覆盖、flags 或窗口配置确认的行为。

**路径缩写**：`view/` = `frameworks/base/core/java/android/view/`，`widget/` = `frameworks/base/core/java/android/widget/`，`wm/` = `frameworks/base/services/core/java/com/android/server/wm/`，`dispatcher/` = `frameworks/native/services/inputflinger/dispatcher/`，`libinput/` = `frameworks/native/libs/input/`。路径均为源码相对位置，不是运行环境说明。
:::

# Touch Mode 到底是什么

先看一个具体场景：车机上，用户先用手指在地图上点了几下——界面上没有任何焦点框，点哪个控件哪个直接响应。接着他拿起遥控器按了一下方向键。这一瞬间至少有三个问题要有人回答：

1. 屏幕上的控件还能不能拿焦点？按键导航的前提是「焦点当前在某个 View 上」，否则收到 RIGHT 不知道从哪往右找；
2. 刚按下的这第一个方向键，是先把焦点框找回来，还是直接当普通移动键用；
3. 同屏的对话框、背后的 Activity，要不要知道「操作方式变了」。

回答这三个问题的，就是 Touch Mode：系统**按显示屏**维护的一个布尔值。

## 它是什么：一个焦点策略开关

| 值 | 名称 | 普通按钮/列表项的焦点 | 怎么进入 |
|---|---|---|---|
| `true` | 触摸态 | 不持有焦点、不画焦点框——点按直接命中，不需要「先选中再确认」 | 手指按下、鼠标按下，或代码请求 |
| `false` | 导航态 | 允许持有焦点，方向键靠当前焦点定位「下一个」 | 按下按键（导航键/字符键），或无障碍、代码请求 |

它描述的是「这一轮交互按哪种焦点规则走」，**不是**「这块屏有没有贴触摸膜」，也**不只是**「最近一次输入是什么」。三个高频误解：

- **`true` ≠ 刚摸过屏幕**：鼠标 pointer DOWN 同样进入触摸态；带特殊 flags（如 `FLAG_KEEP_TOUCH_MODE`）的软件按键可能保留当前模式；
- **`false` ≠ 检测到了遥控器**：无障碍服务或应用代码可以在没有任何物理按键时请求退出；
- **模式只是五件事之一**：模式、输入设备种类、窗口输入焦点、View 焦点、焦点框是否可见，互相独立，排查时分开核对，后文逐一展开。

## 为什么需要这个开关

一句话：**触摸自带坐标，按键没有。**

手指点第十五个按钮，事件里带着 x/y，直接命中第十五个，焦点框纯属多余。方向键只有一个「RIGHT」，必须先知道焦点在哪个 View，才能往右找下一个。两套操作方式对焦点的需求天然不同。

麻烦在于两种输入会交替：用户用遥控器把列表选到第三项 → 伸手点了另一块区域 → 又拿起遥控器。此刻「全保留」和「全清掉」都不对：

- 全保留焦点：触摸期间界面上挂着不合语义的焦点框，列表还停在导航选中态；
- 全清掉焦点：正在打字的输入框丢光标、列表丢恢复位置，键盘操作被破坏。

Touch Mode 的解法是**按资格清焦点**：进入触摸态时，「触摸态也允许持有焦点」的 View（如 `EditText`，光标必须连续）保留，普通导航型 View 的焦点被移走或清除；退出时再恢复。资格由 `View.isFocusableInTouchMode()` 等接口控制，详见后文「View 焦点资格」。

应用当然可以自己管这套逻辑，但同屏多个窗口（对话框 + 背后页面 + 输入法 + 系统弹窗）各管各的，就会对「现在是哪种规则」各执一词。所以系统提供逐屏统一状态 + 每窗口缓存；代价是要处理同步请求、异步广播和缓存过时——这正是本文主体。

## 六个基本事实

后面所有流程都建立在这六条上：

1. **状态存了三份**：WMS 的 `DisplayContent` 存一份（按屏区分，Java 层）；InputDispatcher 的 `mTouchModePerDisplay` 存一份（按屏区分，native 层）；每个窗口的 `View.AttachInfo.mInTouchMode` 再缓存一份（本地）。切换的瞬间，这三份会短暂对不上。
2. **切换由客户端判定**：常见的输入事件，是在 `ViewRootImpl.EarlyPostImeInputStage` 里判断要不要进/出模式；不是 InputReader 一看到事件就全局翻开关。
3. **请求走同步 Binder**：`ensureTouchMode` 同步调用 WMS。但 WMS 那边的方法是 void，正常返回只说明「调用结束了」，不说明 native 已经接受。
4. **逐屏处理**：WMS 先选出目标屏集合，再一块屏一块屏地调 native。两块屏可能一块成功、一块被拒绝，没有跨屏的原子提交。
5. **通知走异步广播**：native 接受后生成 `TouchModeEntry` 放进队列，经现有的 InputChannel 发到各有效输入窗口；客户端收到后再 post 给 Handler 消化。传输有序，不等于所有 View 同时换值。
6. **缓存会过时**：窗口退出输入窗口集合、通知还没执行、初始化竞争、native 正常拒绝，都会让某个窗口的本地值和系统值分叉。当前项目在窗口重新获焦时查系统对账，但也不保证一定对得上。

## 这六条如何拼出整个设计

- **为什么逐屏一个值，而不是全局一个？** 车机多屏：主驾在用按键，副驾屏正在被摸，各屏规则必须独立。
- **为什么每个窗口还缓存一份？** `isInTouchMode()` 在焦点搜索、selector 刷新、绘制准备中被高频调用，每次都跨进程查 WMS 不可接受。缓存救了热路径，也带来「如何纠偏」的问题（事实 6）。
- **为什么由客户端判定切换？** 退出触摸态后，当前这个方向键要不要被消费，取决于应用能否把 View 焦点放好。InputDispatcher 只知道窗口，看不到应用 View 树，所以判定和焦点整理留在 ViewRoot。
- **为什么先请求系统、再改本地？** 让发起窗口别抢在系统前面换规则，缩小「窗口已用新策略、系统还没记录」的窗口期。但 void 返回意味着这只是意图传递、不是提交证明——后续流程会反复用到这个缺口，不能把设计意图写成更强的协议。
- **为什么广播复用 InputChannel？** 不为模式单独建一套跨进程推送。代价是通知只覆盖有效输入窗口集合，且消息要过各窗口 Handler，生效有先后。

# 一个类比：会议室的两种操作规则

会议室里有一块触摸大屏，还有一支只能发「上、下、确认」的遥控器。触摸相当于直接「点那个人」；遥控器相当于「把点名移到下一位」。**Touch Mode 是会议室当前的点名规则，View 焦点是当前被点名的人**——规则和被点名者是两回事。

WMS 像登记册（每间会议室一条规则），InputDispatcher 像把通知送到各桌的协调员，各窗口的 `AttachInfo` 像桌上的本地规则卡。某桌想改规则：先打电话给登记处（同步 Binder），电话挂断后先换自己桌上的卡（本地应用）；协调员稍后再把消息送到其他桌（异步广播）。暂时离开会议室的桌可能漏听，回来时重新核对（获焦对账）。

::: {.callout .warn}
**类比局限**：电话挂断 ≠ 每桌都换好了卡（void 返回没有接受清单）；其他桌也不是听到消息立刻换卡，要等本桌任务队列执行到那条消息（Handler）。另外，「被点名的人」（View 焦点）、「谁拿着麦克风」（窗口输入焦点）、「投影上画不画框」（高亮绘制）是三件独立的事。
:::

排查时最该问的不是「true 还是 false」，而是**谁已经拿到新值**：日志说「进入模式」时，要分清是 WMS 字段已变、native 已入队、还是某个窗口的 Handler 已改完 AttachInfo。另一个高频误读：`ensureTouchMode()` 的返回值是本地焦点整理的结果，不是「服务端切换成功」。

# 三层状态，两条通路

一次切换走两条路，**完成时刻不同**——后面所有时序问题都源于此：

- **同步路（发起窗口走）**：UI 线程同步调 WMS → WMS 转调 native → native 校验所有权、写状态、入队通知 → 一路带结果返回；
- **异步路（其他窗口走）**：native 接受后把 `TouchModeEntry` 入队，经 InputChannel 发到同屏所有有效输入窗口，各窗口收到后 post Handler 自己消化。

下图实线是同步路，虚线是异步路：

::: {.diagram caption="三层状态：同步发起与异步广播有不同完成点"}
```mermaid
flowchart TB
  subgraph A["窗口 A：UI 线程"]
    E["EarlyPostImeInputStage<br/>判定本次事件"]
    L["AttachInfo.mInTouchMode<br/>本地策略缓存"]
    F["enterTouchMode / leaveTouchMode<br/>整理 View 焦点"]
  end
  subgraph S["系统侧"]
    W["WMS.setInTouchMode<br/>选择屏幕、保存原调用身份"]
    J["DisplayContent<br/>逐屏 Java 状态"]
    D["InputDispatcher.setInTouchMode<br/>检查状态与所有权"]
    N["mTouchModePerDisplay<br/>逐屏 native 状态"]
    Q["TouchModeEntry<br/>进入 inbound 队列"]
  end
  E -->|同步 Binder| W
  W --> D
  D -->|接受才写| N
  D -->|接受才入队| Q
  D -->|bool：本屏接受结果| W
  W -->|true 才更新本屏| J
  W -->|void 正常返回，无接受清单| E
  E -->|返回后本地处理| L --> F
  Q -.-> R["各有效窗口 InputEventReceiver<br/>收到 TOUCH_MODE 消息"]
  R -.-> H["touchModeChanged<br/>保存 upcoming 值、post Handler"]
  H -.-> B["ensureTouchModeLocally<br/>修改各自缓存与焦点"]
```
:::

## 参与方

| 组件 | 此阶段已经存在的对象 | 职责和关键字段 | 不负责什么 |
|---|---|---|---|
| `View.AttachInfo` | 窗口 View 树共享的附着信息 | `mInTouchMode`，供 `View.isInTouchMode()` 本地读取 | 不自行查询屏幕，不证明 native 已接受 |
| `ViewRootImpl` | 根 View、Handler、输入 Stage | 请求系统、本地应用、广播接收与获焦对账 | 不决定整个系统的焦点窗口 |
| `EarlyPostImeInputStage` | 当前 `QueuedInputEvent` | 按 source/action/flags 判定切换；消费结果由焦点整理决定 | 不负责读取硬件节点 |
| `DisplayContent` | WMS 中目标 display | `isInTouchMode/setInTouchMode`，逐屏 Java 状态 | 不拥有应用 View 的焦点节点 |
| `InputDispatcher` | 逐屏窗口快照、connection、最近交互集合 | 校验所有权、写 map、生成 `TouchModeEntry` | 不执行应用的 `requestFocus()` |
| `WindowInputEventReceiver` | client InputChannel 与所属 Looper | 把 TOUCH_MODE 消息交给 ViewRoot | 收到通知不等于 Handler 已应用 |
| `ViewTreeObserver` | 窗口树的监听器集合 | `dispatchOnTouchModeChanged`，通知列表/应用等观察者 | 不是服务端提交回执 |

## 三层值各管各的读者

三份值各有自己的读者，谁也不能替代谁：

- `View.isInTouchMode()`：读本窗口 `AttachInfo` 缓存，纯本地内存读取，不走跨进程；
- `WMS.isInTouchMode(displayId)`：读 `DisplayContent`，系统侧 Java 的「真相」；display 已移除时返回资源默认值；
- InputDispatcher 的 `mTouchModePerDisplay`：native 分发协议自己用的那份。

所以分析日志时必须先标明「看到的是哪一份」：某个 View 读到 `true`，不能证明整屏系统值是 `true`。

写入有先后：native 校验通过才写 map、把通知入队；返回 true 之后，WMS 才更新 `DisplayContent`；发起窗口要等 WMS void 正常返回之后，才改自己的 `AttachInfo`。这个顺序是故意的——系统先行、客户端随后，避免发起方抢跑。但 native 正常返回却拒绝时，WMS 不更新该屏，客户端却照常做了本地应用，客户端与系统就此分叉。其他窗口更晚，要经通道和 Handler 才生效。

# 流程 1：按方向键，离开触摸模式

下面先走**需要恢复 View 焦点、系统接受请求**的正常路径。开始时窗口已添加、InputChannel 已建立，根 View 和各 Stage 已创建，`mAttachInfo.mInTouchMode=true`。硬件如何到达此处见 [05 输入事件分发](05_Android_输入事件分发全链路.html)。

## 阶段 1：当前 KeyEvent 抵达 EarlyPostIme

`EarlyPostImeInputStage.processKeyEvent()` 拿到的是同一个 `QueuedInputEvent` 里的 KeyEvent。pre-IME 和 IME 已经有机会处理它；事件能走到这里，说明前面没有把它结束掉。这一阶段调用 `checkForLeavingTouchModeAndConsume(event)`，先检查本地是否仍处于 touch mode；不是 touch mode，就不发起退出。

接着检查 action：只考虑 DOWN 或 MULTIPLE，不因为 UP 改模式。再检查 `FLAG_KEEP_TOUCH_MODE`，命中就保持现状。普通的无修饰导航键走导航分支；打字键走字符分支。顺序是有讲究的：如果先按「它是方向键」退出了模式，再读 KEEP 标志，就已经破坏了 IME 明确要求保留的策略。

到这一步，事件还没有分派给 View 树，本键是否 handled 也还没定。下面焦点整理的结果，才决定它是不是只用来建立焦点。

## 阶段 2：ensureTouchMode 发起同步请求

`ensureTouchMode(false)` 先拿目标值和 AttachInfo 里的当前值比，相同就直接返回 false。不同，才从 `WindowManagerGlobal` 取得 IWindowManager，调用 `setInTouchMode(false, getDisplayId())`。UI 线程在这段同步 Binder 调用期间一直在等；它不是先改缓存再等广播。

以下是原样源码节选，**没有服务端成功返回值可判断**：

```java
        // tell the window manager
        try {
            IWindowManager windowManager = WindowManagerGlobal.getWindowManagerService();
            windowManager.setInTouchMode(inTouchMode, getDisplayId());
        } catch (RemoteException e) {
            throw new RuntimeException(e);
        }

        // handle the change
        return ensureTouchModeLocally(inTouchMode);
```

正常返回和 RemoteException 必须分开对待。正常返回可能是接受了，也可能是状态本来就相同、目标不存在而提前返回、或 native 所有权校验拒绝——从返回值上分不出来。RemoteException 则被包装抛出，后面的本地处理不会执行。这不是「异常时本地照改」的容错策略。

## 阶段 3：WMS 选目标屏并保留请求身份

`WindowManagerService.setInTouchMode()` 在 `mGlobalLock` 下找到目标 DisplayContent。开启了 `mPerDisplayFocusEnabled` 时，目标不存在、或 Java 状态已经相同，就可以提前返回；目标屏 `hasOwnFocus()` 时，它也维护自己的模式。

WMS 会在清掉 Binder 身份之前保存调用方的 pid/uid，并通过 `hasTouchModePermission(pid)` 检查 `MODIFY_TOUCH_MODE_STATE`（含 instrumentation 来源权限）。后面调 native 时传的就是这组原始身份和权限结果，而不是错误地拿清身份后的 system_server uid 充当调用者。

目标集合按两个分支确定：逐屏焦点模式、或目标屏有独立焦点时，只处理目标屏；共享模式时遍历各个 display，跳过已是目标值、或有独立焦点的屏。注意**选择多个目标后，不是向 native 发一次跨屏事务，而是循环着一块屏一块屏分别请求**。

## 阶段 4：native 对每个目标作接受判断

`InputDispatcher::setInTouchMode()` 加锁查 `mTouchModePerDisplay`。值已经相同就返回 false，表示这次不需要写状态。调用方没有修改权限时，接受条件是：当前顶层焦点窗口归它所有，或目标屏的最近交互窗口归它所有，二者取 OR。

准确的符号是 `focusedWindowIsOwnedByLocked(pid,uid)` 和 `recentWindowsAreOwnedByLocked(displayId,pid,uid)`。前者通过 `mFocusResolver.getFocusedWindowToken(mFocusedDisplayId)` 查的是**当前 focused display**；后者按目标 display 的 `mInteractionConnectionTokensByDisplay` 查最近交互的 connections，再反查窗口所有者。注意不要把前者改写成「请求目标屏的当前焦点」，也不要把 OR 写成 AND。

接受之后，native 写入 map，创建一个含 displayId、目标模式的 `TouchModeEntry`，调用 `enqueueInboundEventLocked()`；需要时唤醒 dispatcher Looper。此刻只完成了系统接受和通知排队，各窗口的 Handler 还没运行。返回 true 之后，WMS 才更新该屏的 DisplayContent。

## 阶段 5：void 正常返回以后发起方本地应用

WMS 返回、UI 线程继续往下走，`ensureTouchModeLocally(false)` 再比较一次本地值。不同才写 `mAttachInfo.mInTouchMode=false`，调用 `mTreeObserver.dispatchOnTouchModeChanged(false)` 通知监听器，随后才由 `leaveTouchMode()` 整理焦点。

注意：通知监听器发生在 enter/leave 的焦点整理**之前**。所以监听器不应假定「模式回调到达时，默认焦点已经放好」；需要读最终焦点的观察者，可以 post 到之后再执行，并在执行时重新检查：窗口是否还附着、是否获焦、当前模式是否又变了。

## 阶段 6：焦点整理决定是否消费导航键

`leaveTouchMode()` 发现已经有叶子 View 焦点，或已有不偏好后代的 ViewGroup 焦点时，就保留它并返回 false。需要重新放焦点时，当前项目先按资格尝试历史对象，再尝试默认焦点；应用窗口在后台时，恢复可以延迟到窗口获焦再做。

无修饰导航键把 `ensureTouchMode(false)` 的返回值交回 EarlyPostIme：返回 true 就 `FINISH_HANDLED`，本键只用来建立/恢复焦点；返回 false 就继续送到 View 树，可能在既有目标上导航。打字键虽然也请求退出，但仍然返回 false，让字符继续往下走。一句话：**退出模式不必然消费这颗键，恢复模式也不必然成功恢复焦点**。

::: {.diagram caption="一次导航退出：服务端接受、客户端恢复与输入消费分阶段完成"}
```mermaid
sequenceDiagram
  participant A as A窗口 EarlyPostIme/UI
  participant W as WMS
  participant D as InputDispatcher
  participant T as View树与监听器
  A->>A: 本地为true，DOWN/MULTIPLE，无KEEP<br/>无修饰导航键
  A->>W: setInTouchMode(false, displayId)：同步
  W->>W: 选目标屏、保存pid/uid、检查权限
  loop 每个符合共享/独立规则的目标屏
    W->>D: setInTouchMode(false,pid,uid,permission,display)
    D->>D: 状态不同且权限或所有权满足？
    D->>D: 接受：写map、创建TouchModeEntry入队
    D-->>W: 本屏bool
    W->>W: true才更新本屏DisplayContent
  end
  W-->>A: void正常返回，不附接受清单
  A->>T: 写AttachInfo=false，通知模式监听器
  A->>T: leaveTouchMode：保留/历史/默认/延迟
  T-->>A: 本地焦点是否因此变化
  alt 导航且变化为true
    A->>A: FINISH_HANDLED，后段不再处理本键
  else 没变化或打字键
    A->>T: 继续当前KeyEvent
  end
```
:::

## 请求结果对照

| 情况 | WMS 调用表现 | 发起窗口是否继续本地 | 能否推导系统切换成功 |
|---|---|---|---|
| 本地已经等于目标值 | 不调用 WMS | 不再改变，返回 false | 不能；本地可能本来就过时 |
| native 接受 | WMS 正常返回 | 调用本地应用 | 只能对实际接受的目标屏成立 |
| native 状态相同 | bool false；void 仍正常返回 | 调用本地应用 | 不能按“请求写入成功”记账，系统可能早已相同 |
| 所有权拒绝 | bool false；void 仍正常返回 | 仍调用本地应用 | 不能；可能产生分叉 |
| WMS 提前返回 | 正常返回 | 仍调用本地应用 | 要看目标不存在/Java值相同等具体分支 |
| Binder RemoteException | 抛 RuntimeException | 不执行后面的本地更新 | 不能；异常前系统做到哪一步需另查 |

# 流程 2：广播到同屏其他窗口

这条链与请求链共享 TouchModeEntry，但不是“WMS 返回前把所有窗口都改好”。开始时 native 已接受并把 entry 放入 inbound 队列；窗口 B 必须已有可用于输入的 token 和有效 Connection。

## 阶段 1：dispatcher 消费模式通知

dispatcher 后续从队列里取出 entry。`dispatchTouchModeChangeLocked()` 按 entry.displayId 取得该屏的 input window handles，再调用 `getInputTargetsFromWindowHandlesLocked()` 建目标集合。它遍历窗口 handle：token 为空的跳过，找不到 connection 的也跳过。窗口集合为空或目标集合为空，就直接结束这次分发。

所以这条广播既不是「只发当前焦点窗口」，也不是「所有后台进程全部通知」。一个窗口进没进当前的 input-window 快照、还有没有有效连接，才是关键。不可见/停止的窗口可能不在集合里，但不能简单写成「不可见所以 token 必为 null」——窗口身份 token、input channel token 和可见性本来就不是同一个字段。

## 阶段 2：经现有 InputChannel 发布

目标确定后，entry 进入各连接的 dispatch 流程，由 `InputPublisher::publishTouchModeEvent()` 编码成 TOUCH_MODE 消息。它复用每个窗口已有的 socket：不通过重新 addWindow，也不为每次切换新建 channel。发送和后续读取仍要服从连接状态、缓冲和 Looper 调度。

发起窗口 A 也可能在集合里，收到同样的广播。A 已经先做过同步本地应用，再收到相同值时，本地比较会直接返回 false，通常不会重复通知监听器、重复整理焦点。这是幂等在起作用，不是「排除发起者」的特殊广播协议。

## 阶段 3：receiver 先接收，ViewRoot 再 post

`WindowInputEventReceiver.onTouchModeChanged(inTouchMode)` 调 `touchModeChanged()`。后者在同步块里写 `mUpcomingInTouchMode`，然后发一条 `MSG_WINDOW_TOUCH_MODE_CHANGED` 到 `mHandler`。注意这里**没有直接调用 `ensureTouchModeLocally`**。

Handler 后续执行 `handleWindowTouchModeChanged()`，读出 upcoming 字段，才调用本地应用。连续多个通知到达、而消息还没执行时，可能先后更新同一个 upcoming 字段——不能把每条 handler message 理解成保存了一份不可变的模式历史。应用需要的是当前缓存趋向最新状态，不是逐个重放设备切换的录像。

## 阶段 4：本地应用，不回写系统

接收方写 AttachInfo、通知 ViewTreeObserver、做进入/退出焦点整理。这条路径不会回调 WMS.setInTouchMode，避免「广播接收 → 再次请求 → 再次广播」的循环。监听器执行、焦点变化、布局和高亮 invalidation 都还是后续动作——收到 TOUCH_MODE 消息本身，不代表画面已经更新。

::: {.diagram caption="广播链：socket已接收与Handler已应用是两个时间点"}
```mermaid
sequenceDiagram
  participant D as InputDispatcher
  participant C as B窗口InputChannel/Receiver
  participant H as B窗口Handler
  participant V as B窗口View树
  D->>D: 取TouchModeEntry(displayId,value)
  D->>D: 只选该屏快照中的有效token/connection
  D->>C: publishTouchModeEvent
  C->>C: onTouchModeChanged → touchModeChanged
  C->>H: mUpcomingInTouchMode=value<br/>send MSG_WINDOW_TOUCH_MODE_CHANGED
  Note over C,H: 传输结束，但AttachInfo可能仍是旧值
  H->>H: handleWindowTouchModeChanged读upcoming
  H->>V: ensureTouchModeLocally：比较/写缓存/通知/整理
  Note over H,V: 不回写WMS；绘制仍需后续遍历
```
:::

::: {.callout .warn}
**传输有序不等于策略已应用。** 输入 fd 的消息有序，与 UI Handler 中消息何时执行，是两种顺序。不要仅凭“先收到模式通知，再收到按键”证明按键处理时 AttachInfo 已更新；应记录 receiver、Handler 和 Stage 实际时间点。
:::

# 流程 3：触摸进入触摸模式

开始时窗口通常已有普通导航焦点，当前 pointer MotionEvent 因 `QueuedInputEvent.shouldSkipIme()` 从 EarlyPostIme 开始。普通 pointer touch 不先经过 IME Stage，但后面的 handwriting 仍可能介入，见 05。

## 阶段 1：source 分类先于设备称呼

`processMotionEvent()` 先判断 `SOURCE_CLASS_POINTER`，命中就进入 `processPointerEvent()`。这个分支的 DOWN 或 SCROLL 会调 `ensureTouchMode(true)`。判断的依据是事件的 source/action，不是「Bluetooth 还是 USB」，也不是设备商品名称。所以触摸屏、鼠标、笔，只要作为 pointer 发送相应 action，都可能走这条路径进入。

非 pointer 的绝对位置类 `SOURCE_CLASS_POSITION`，在 DOWN/SCROLL 时反而请求 `ensureTouchMode(false)`。把「有绝对坐标」一概解释成触摸模式，会误判触摸板类来源。鼠标通常仍是 pointer；具体某个触摸板或旋钮怎么映射，要看实际 source，不能按硬件名称猜。

## 阶段 2：请求与本地应用沿用上一条协议

进入触摸模式同样先同步请求 WMS、等正常返回，再 `ensureTouchModeLocally(true)`。权限/焦点/最近交互这些条件和逐屏选择，没有因为事件带坐标就消失。即使一条触摸已经命中本窗口，也应该对照 native 更新最近交互集合的时序看一眼；不能把普通触摸的常见成功，解释成无条件的权限豁免。

本地应用先写 true、通知模式监听器，再执行 `enterTouchMode()`。这里发生的第一项变化是焦点资格政策，不是「关闭所有焦点框」。

## 阶段 3：enterTouchMode 保留合格焦点或寻找祖先

若根 View 没有焦点，函数无需清理；有焦点，就用 `findFocus()` 找到当前对象。对象的 `isFocusableInTouchMode()` 为 true 时保留它，函数返回 false。编辑框、允许触摸焦点的列表，因此不一定失去 View 焦点。

若对象不允许触摸焦点，当前项目先把它记入 `mLastFocusedBeforeTouchMode`。基础路径再从该对象的 parent 向上找：祖先是 ViewGroup、声明 `FOCUS_AFTER_DESCENDANTS`、且自己 `isFocusableInTouchMode()`，才允许接管；遇到 root namespace 就停止向外找。找到这样的祖先就 `requestFocus()`；找不到，则 `clearFocusInternal(null,true,false)`，不会尝试再给另一个普通按钮放焦点。

这个顺序是有意义的：记忆必须在原对象被清掉/转移之前完成；祖先的资格必须满足 touch mode，否则转移会立即被焦点资格检查拒绝。记忆只是候选，不是「将来一定恢复」的承诺。

::: {.diagram caption="进入Touch Mode后的View焦点整理：不是无条件清空"}
```mermaid
flowchart TB
  S["ensureTouchModeLocally(true)<br/>先写缓存、通知观察者"] --> R{"根树已有View焦点？"}
  R -->|否| END["无需焦点变化，返回false"]
  R -->|是| Q{"当前对象允许touch焦点？"}
  Q -->|是| END
  Q -->|否| M["项目：记忆mLastFocusedBeforeTouchMode"]
  M --> P["向父ViewGroup查找<br/>AFTER_DESCENDANTS且允许touch焦点"]
  P --> A{"找到且未跨root namespace？"}
  A -->|是| RF["祖先requestFocus<br/>以实际结果返回"]
  A -->|否| CF["clearFocusInternal<br/>清除但不重放普通焦点"]
```
:::

## 阶段 4：后续 UP 可能取焦点，但不必然 click

Touch Mode 已经进入，DOWN 继续走 View 树，clickable View 建立 pressed/PREPRESSED 状态和长按检查。UP 若仍然合格，`View.onTouchEvent()` 在 PRESSED 或 PREPRESSED 分支检查当前对象：是否 focusable、是否 focusableInTouchMode、是否尚未 focused。`requestFocus()` 成功，才把 `focusTaken=true`。

当 `focusTaken=true`，默认的 UP 不再 post PerformClick。这就解释了「可触摸聚焦的按钮，第一下只拿焦点、第二下才点击」的一种具体路径。它不是所有按钮的默认行为，也不是 DOWN 被 TouchMode 协议消费了——真正的决定发生在 UP 的 View 默认状态机里。

长按最终被处理、ignore-UP、MOVE 越界、CANCEL、OnTouchListener 消费 UP，这些情况都可能让 click 不成立。不要把「UP 到达」当成 onClick 的保证，更不能靠切换 focusableInTouchMode 直接修所有触摸问题。

# 流程 4：新窗口取初值 + 前台变化对账

这一节包含两条不同来源的恢复链。新窗口还没本地状态时取初值；旧窗口回来则已有缓存，需要与系统现值比较。它们不能互相替代。

## 新窗口：addWindow 返回标志，首次遍历本地应用

第一阶段：`ViewRootImpl.setView()` 开始时，ViewRoot、AttachInfo、根 View 都已创建，但窗口还没真正加到系统。它经 `mWindowSession.addToDisplayAsUser()` 调到 WMS 添加窗口。WMS 按目标 display 当前的 TouchMode，在返回标志里设置 `ADD_FLAG_IN_TOUCH_MODE`。

第二阶段：setView 读取返回结果，记到 `mAddedTouchMode`。这只是「添加那一刻观察到的屏幕值」，不是承诺首次绘制时屏幕仍保持该值。setView 同期还安排输入 receiver、把根树连接到 ViewRoot、创建 Stage——窗口渐渐具备接收通知的条件。

第三阶段：首次 performTraversals 拿这个初值执行 `ensureTouchModeLocally(mAddedTouchMode)`。即使 AttachInfo 的默认布尔值碰巧等于目标值，也要靠初始流程来触发正确的本地整理；不能把「给 `mAddedTouchMode` 赋了值」理解成已经执行了所有监听器和焦点策略。

第四阶段：添加之后发生的模式变化，仍由 TouchModeEntry 广播处理。add 返回初值和广播异步应用之间存在竞争窗口，所以「刚添加的窗口绝不可能过时」不成立。获焦对账是当前项目另加的恢复手段，不是 addWindow 原子快照的加强版。

::: {.diagram caption="新窗口初始化：系统标志先返回，首次遍历再处理本地策略"}
```mermaid
sequenceDiagram
  participant A as ViewRootImpl.setView
  participant W as WMS.addWindow
  participant P as 首次performTraversals
  participant V as AttachInfo/View树
  A->>W: addToDisplayAsUser：目标display、IWindow
  W->>W: 读取DisplayContent touch mode
  W-->>A: ADD_FLAG_IN_TOUCH_MODE + 窗口添加结果
  A->>A: mAddedTouchMode=返回标志<br/>建立Receiver、Stage、树父关系
  A->>P: scheduleTraversals
  P->>V: ensureTouchModeLocally(mAddedTouchMode)
  Note over W,V: 添加以后仍可能再切换；广播是后续独立链
```
:::

## 后台窗口：重新获焦时查系统，但回调先后必须保留

第一阶段：窗口先前退出了有效输入集合，可能漏掉一些 TouchModeEntry。本地的 `mAttachInfo.mInTouchMode` 还留着旧值；View 内部焦点也可能被保留或记忆着。此时进程还活着、channel 还在，不代表缓存是最新的。

第二阶段：native 焦点事件经 InputChannel 到 `WindowInputEventReceiver.onFocusEvent()`，ViewRoot 更新 upcoming focus 并安排焦点消息。`handleWindowFocusChanged()` 确认需要变化后，执行 `dispatchFocusEvent()`、IME focus 后处理，以及 `mFirstInputStage.onWindowFocusChanged()` 等基础通知。

第三阶段：**之后**才进入当前车机的获焦对账块，同步查询 `WMS.isInTouchMode(getDisplayId())`。查回来的值和本地不同，才调 `ensureTouchModeLocally(currentTouchMode)`。这里不调用 ensureTouchMode、也不回写 WMS，避免后台的旧缓存反过来覆盖系统现值。查询遇到 RemoteException 会被吞掉、保留之前的缓存——这是这条查询路径的降级策略，不要和请求路径抛 RuntimeException 混淆。

第四阶段：对账以后，项目尝试 `restoreDefaultFocusAfterBarNavForceExit()`，非 touch mode 时刷新 idle clock；窗口失焦则取消 idle timeout。历史恢复也可能在 Stage 的 window-focus 通知里执行，所以不能简单说「所有焦点恢复都只在查询以后」。应记录真实顺序，并在应用的 post 回调里读最终状态。

::: {.diagram caption="旧窗口获焦：基础焦点回调先执行，项目对账随后执行"}
```mermaid
sequenceDiagram
  participant R as Receiver/ViewRoot
  participant V as DecorView/View树/AbsListView
  participant S as InputStage
  participant W as WMS
  R->>R: handleWindowFocusChanged(true)
  R->>V: dispatchFocusEvent(true)<br/>此处仍可能读旧AttachInfo
  R->>S: onWindowFocusChanged(true)<br/>可触发延迟焦点恢复
  R->>W: 项目：isInTouchMode(displayId)
  alt 查询成功且不同
    W-->>R: 系统当前值
    R->>V: ensureTouchModeLocally：通知模式变化、整理
  else 相同或RemoteException
    R->>R: 不改或保留缓存
  end
  R->>R: 项目：bar强制退出恢复、idle时钟维护
```
:::

### AbsListView 的重要边界

`AbsListView.onWindowFocusChanged()` 一进来就读 `isInTouchMode()`。失焦时停止 fling、隐藏过滤 popup，并在非 touch mode 时记住 `mResurrectToPosition`；获焦时比较读到的 touchMode 和 `mLastTouchMode`，必要时做 `resurrectSelection()` 或 `hideSelector()`、layoutChildren。

由于上面这些基础焦点回调**早于**项目对账，ListView 这次焦点回调做选择恢复时，用的可能还是旧 AttachInfo。后续本地纠正又会触发 `onTouchModeChanged()`：进入 true 时隐藏 selector、按条件布局、更新 selector state。所以分析列表「先出现选中再隐藏」或「回来选择不对」时，要把这两次回调分开看，不要声称对账已经先于列表回调完成。

`AbsListView` 的 selection 是列表自己维护的选中位置/selector，未必等于某个 child View 持有输入焦点。恢复列表 selection 和恢复 `mLastFocusedBeforeTouchMode` 也不是同一个算法。如果 adapter 数据已经变化，还要核对 selection 位置、稳定 ID 和当前可见 child，不能靠保存 Java View 引用来解决列表重建。

# 什么输入会改变 Touch Mode

下面列的是**事件实际进入相应客户端阶段时**的行为。设备类型、source、action、flags、IME 是否消费及注入路径都需要确认。表用于查阅，不能替代前面的请求和广播正文。

| 输入/来源 | 进入什么判定 | 模式请求 | 本事件是否因模式而消费 | 边界与运行时核验 |
|---|---|---|---|---|
| 触摸屏 pointer DOWN | `processPointerEvent` | true | 模式进入本身不消费该触摸 | 必须真的抵达 EarlyPostIme；之后可能被 handwriting/View 截断 |
| 手写笔 pointer DOWN/SCROLL | 同上 | true | 同上 | 笔工具类型不等于 source；手写接管是另一机制 |
| 鼠标 pointer DOWN/SCROLL | 同上 | true | 同上 | 鼠标不是“有键所以一定非touch”；HOVER/MOVE 不按这两 action 切换 |
| pointer MOVE/UP/HOVER | 同上但不命中切换 action | 无此请求 | 按后续 View 状态机 | 模式可能仍由先前 DOWN 保留 |
| 非pointer、POSITION类 DOWN/SCROLL | `processMotionEvent` POSITION 分支 | false | 此分支不以恢复结果消费motion | “绝对位置”不等于一概进入；要核对实际 source |
| 无修饰导航键 DOWN/MULTIPLE | `checkForLeavingTouchModeAndConsume` | false | 本地恢复/改变焦点为true才消费 | 本地原本为false则不请求；导航集合不等于所有系统键 |
| 导航键 UP | action 前置检查 | 不因此切换 | 依后续key处理 | 不靠UP首次退出 |
| 有修饰导航键 | 无修饰导航分支不成立 | 看是否又满足typing分支 | 不保证消费 | 不把方向键名称脱离modifiers分析 |
| typing key DOWN/MULTIPLE | `isTypingKey` | false | 该分支明确继续字符键 | 可能由IME先处理；KEY不是所有字符输入的唯一载体 |
| `FLAG_KEEP_TOUCH_MODE` key | KEEP前置检查 | 不请求 | 仍看后续分派 | flags而非“软键盘身份”决定；不能说所有IME键都带KEEP |
| IME通过InputConnection直接提交文本 | 不一定产生KeyEvent | 不可从“提交文本”推断切换 | 不适用key消费 | 与IME合成/发送KeyEvent分开 |
| trackball/joystick等客户端合成导航键 | Synthetic产生新key后再走key链 | 符合key条件可false | 按新key的恢复结果 | 原motion与新key是不同事件；避免把原source当最终key flags |
| 无障碍`ACTION_FOCUS`/`requestFocusFromTouch` | View相关非物理输入请求 | 可请求false | 没有原物理导航键可消费 | accessibility focus与View input focus仍是不同对象 |
| 旋钮`SOURCE_ROTARY_ENCODER` SCROLL | 非pointer且不必是POSITION | 通常不命中上述分支 | 看generic motion/业务处理 | 若映射为DPAD键则按key行；设备映射运行时待验证 |
| 项目菜单/栏导航策略 | 例如`DisplayPolicy.onAllAppsKey`相关链 | 项目可主动退出 | 由项目策略决定 | 不把策略扩展当所有AOSP系统键的通用规则 |

「合成」有两个层面：一是输入法或注入方创建 KeyEvent，二是客户端 Synthetic 把未处理的 motion 转成 fallback key。两者都不能只凭「不是硬件」就跳过模式判定；事件如果实际再次进入 Stage，会按自己的 action/source/flags 处理。与之相对，经 InputConnection 提交文本不必走 KeyEvent pipeline。

# View 焦点资格：模式不是唯一一道门

## requestFocus 的基础资格

`View.requestFocusNoSearch()` 先过 `canTakeFocus()`；touch mode 下还要求 `FOCUSABLE_IN_TOUCH_MODE`；接着排除祖先阻止 descendant focus 的情况。布局还没生效时会记 `PFLAG_WANTS_FOCUS`；全部通过后才 `handleFocusGainInternal()`。所以 focusable=true 只是基础资格之一，不能证明 attached/shown、祖先策略和窗口恢复时机都合格。

`setFocusableInTouchMode(true)` 不是高亮样式设置。它改变的是焦点资格：既可能影响触摸 UP 是否先拿焦点，也可能让这个对象在进入 TouchMode 时保留焦点。如果只是想隐藏边框，改这个 flag 会顺带改变交互语义，通常不是正确的修改层次。

`requestFocusFromTouch()` 是「先退出 touch mode、再尝试 focus」的代码路径，不能拿它当「保证本窗口成为系统焦点窗」的 API。ViewRoot 决定不了 WMS 的 mCurrentFocus；后台树里某个 View 有焦点，也不意味着系统会把按键发给它。

## 祖先策略与默认焦点

`FOCUS_BEFORE_DESCENDANTS`、`FOCUS_AFTER_DESCENDANTS`、`FOCUS_BLOCK_DESCENDANTS` 决定父容器和孩子的焦点搜索关系。进入模式时的祖先接管，要求 AFTER 且允许 touch focus；退出时如果焦点已经在某个 AFTER 容器上，会继续尝试它的后代/默认焦点。这就是为什么同样「有焦点」，叶子对象和偏好后代的容器可能走不同的退出分支。

默认焦点恢复依赖根 View 的 `restoreDefaultFocus()` 和 ViewGroup 的 default-focus/focused-child 逻辑，不是 `findFocus()` 随便找第一项。没有可用目标、布局尚未准备、祖先阻止、目标被隐藏，都可能恢复失败。所以「首方向键被消费」为 true 是实际恢复的结果，不是框架人为固定吞掉一颗键。

# 历史焦点、延迟恢复与 idle-wake

## 项目历史焦点只保存候选

当前项目在退出普通焦点以前保存 `mLastFocusedBeforeTouchMode`。`restoreLastFocusedBeforeTouchMode()` 先取这个候选：为空就失败；非空则先把记忆清掉，再要求候选 attached、shown、focusable，最后 `requestFocus()`。先清记忆，是为了避免长期持有 detached View，也避免坏候选在每次恢复时反复重试。

```java
    private boolean restoreLastFocusedBeforeTouchMode() {
        final View last = mLastFocusedBeforeTouchMode;
        if (last == null) {
            return false;
        }
        mLastFocusedBeforeTouchMode = null;
        return last.isAttachedToWindow() && last.isShown() && last.isFocusable()
                && last.requestFocus();
    }
```

这套检查不是按逻辑业务 ID 做的恢复协议。导航组件重建、列表 child 被复用、页面替换，都可能让原 View 不再有效。这时应该正常回退默认焦点，而不是让项目记忆强制把不可见对象选回来。

## 延迟恢复防止后台应用抢内部焦点

项目的 `shouldDeferFocusRestoration()` 包含相关 feature flag，并把应用窗口及应用子窗口纳入限制。`leaveTouchMode()` 在窗口还没拿到 window focus 时，不贸然恢复历史/默认焦点，而是保留记忆，等 window-focus 通知到了再试。系统/IME 的非可聚焦窗口可以按自己的基础策略走，不宜一概套用应用窗口的限制。

Stage 的 `onWindowFocusChanged()` 向下传播时，满足「已获焦、非 touch mode、根存在、且没有 View 焦点」就恢复历史焦点，失败再恢复默认。这里看的依旧是本地模式；后续项目对账可能修正这个值，所以应用观察者最好 post 之后重读一遍，不要假定某个回调已经代表最终状态。

## idle 超时只让框不可见，不修改焦点资格

`mDpadFocusHighlightTimeoutMs` 从 `config_dpadFocusHighlightTimeoutMs` 读取，产品可以用 RRO 覆盖。到点后，timeout Runnable 设置 `mHighlightSuppressedByIdle=true` 并调 `applyHighlightSuppression()`。它不调用 ensureTouchMode(true)，不清原 View 的焦点，也不把窗口焦点让给别人。

如果当时 `mHighlightSuppressedByWm=true`，说明另一个表面正拥有高亮，timeout 会重新武装自己，而不是锁死 idle suppression。否则栏导航结束后，应用可能仍因为一个被错误锁住的 idle 标志保持黑框。`mHighlightSuppressedByWm || mHighlightSuppressedByIdle` 合并的只是「绘制抑制的来源」，不是两种生命周期状态。

## 唤醒按键必须成对消费

`handleDpadFocusHighlightActivity()` 在 DOWN 时先读「此前是否被 idle 抑制」，再刷新活动/亮框。方向键和 CENTER 是 wake key；命中 wake-only 就记入 `mDpadFocusHighlightWakeKeys`。之后同键的 repeats 和匹配的 UP 都会被消费，UP 时删除追踪项，避免应用收到半段键序列。

BACK 是 activity key，会亮框、刷新时钟，但不是 wake key——因为返回语义不依赖「哪个 View 被框住」。所以闲置后按 BACK，不应按「只亮框」吞掉。菜单键、字母键等是否刷新/消费，不能从「遥控器上任意按钮」推断，要看活动键集合与项目策略。

这条消费和退出 TouchMode 的首键消费是两回事。前者可能发生在模式已是 false、View 焦点本来就完整的时候；后者是在 touch mode 下确实建立了焦点才消费。两者可能在 EarlyPostIme 与 ViewPostIme 的配合中重叠；查日志时应分别找 `checkForLeavingTouchMode` 和 `wake highlight only`，不要用一个「第一键没反应」的标签掩盖来源。

::: {.diagram caption="两种首键消费：焦点建立与绘制唤醒不互作替代"}
```mermaid
flowchart TB
  K["当前KeyEvent"] --> T{"本地touch mode且满足导航退出条件？"}
  T -->|是| E["ensureTouchMode(false)<br/>系统请求后本地整理"]
  E --> F{"实际改变/恢复View焦点？"}
  F -->|是| C["EarlyPostIme结束本键<br/>项目同时维护idle-wake追踪"]
  F -->|否| V["继续ViewPostIme"]
  T -->|否| V
  V --> I{"此前idle抑制且方向/CENTER DOWN？"}
  I -->|是| W["亮框、记wake key<br/>消费DOWN/repeat/匹配UP"]
  I -->|否| N["普通View/业务key分派<br/>BACK刷新时钟但继续返回语义"]
```
:::

# 高亮呈现：默认 drawable、selector 与自绘要分开

## 系统默认焦点高亮

`View.isDefaultFocusHighlightNeeded()` 的条件是：非 touch mode、defaultFocusHighlight enabled、background/foreground 都缺少显式 focus state、已附着、且有相应的默认高亮支持。不是「只要 focused 就画默认白框」。背景或前景本身已经能表达 focused state 时，框架通常就不再叠默认 drawable。

`switchDefaultFocusHighlight()` 在适合的时候安装/卸载默认 highlight；`drawDefaultFocusHighlight()` 绘制时又要求默认对象存在、当前 focused，当前项目还会再检查 `!isFocusHighlightSuppressed()`。「需要 drawable」和「有 drawable 时能否绘制」是两个不同的判断阶段。

## selector 和业务绘制

ListView 的 selector 由列表的 selection/pressed 等内部状态驱动。当前 `AbsListView.shouldShowSelector()` 的条件包含非 touch mode、focused 和 suppression；但 selector 状态机并不等于默认的 View 焦点 drawable。RecyclerView、Compose、自定义 Canvas 环境可能没有直接使用这个 selector。

业务的背景 selector 可以响应 `state_focused`，自绘可以直接读 `isFocused()`。如果这些绘制不消费项目的 suppression，就会出现「系统默认框隐藏了，应用自己的框还亮着」。正确的做法是在组件层显式处理绘制权限，而不是把 actual focus 清掉、或伪造 window-focus=false。

::: {.diagram caption="同一焦点状态可驱动不同绘制实现；抑制必须接到对应绘制层"}
```mermaid
flowchart LR
  F["View input focus"] --> D["默认highlight drawable<br/>needed + focused + 未suppressed"]
  F --> B["background/foreground selector<br/>state_focused与自身drawable逻辑"]
  L["AbsListView selection/pressed"] --> S["List selector<br/>列表独立显示条件"]
  F --> C["自绘/Compose ring<br/>组件自有状态"]
  M["WM与idle绘制抑制"] --> D
  M --> S
  M -.->|组件需显式桥接| C
  M -.->|不可假定自动覆盖所有实现| B
  T["Touch Mode"] -->|资格与部分默认呈现| F
  T -->|非touch等条件| D
```
:::

::: {.callout .danger}
**隐藏框不是清焦点。** `setDefaultFocusHighlightEnabled(false)` 只影响默认高亮，不禁止 focus；`setFocusableInTouchMode` 改焦点资格，不是样式；window focus 丢失也不必清掉内部 focused child。修复应该落在出错的状态层，不要通过另一个层的副作用遮盖现象。
:::

# 线程、时序、多屏与性能

## UI同步请求与异步通知的交错

发起 `ensureTouchMode()` 的 UI 线程会一直等 WMS；WMS 锁住全局状态，native 锁住输入状态、完成更新/入队后再释放、返回。不要在应用的 OnTouchModeChangeListener 里无限递归地请求相反模式：监听器运行在本地应用过程中，再发请求会形成重复往返和反复焦点整理。

广播走 receiver 所属的 Looper，Handler 另行安排本地变化。`handleWindowFocusChanged()` 也由消息或输入前的处理触发，它的查询和 pending 的 touch-mode 消息可能交错。一个新获焦的窗口刚查询纠正完，随后又处理到较早的 upcoming 值——这种情形仍要按实际消息顺序分析，不能凭「补了对账」就宣布所有时序问题消失。

## 多屏部分成功不是跨屏事务失败回滚

共享策略下可能同时请求 A、B 两块屏。A 通过了原调用方的所有权检查，B 被拒绝，WMS 就只更新 A；native 不会把 A 回滚。发起窗口随后照样做本地修改，其他屏则各自广播或没广播。分析「一块屏变了、另一块没变」时，应列出目标集合、每屏旧值、native 的 bool 结果和权限/所有权情况，而不是默认认定是广播漏发了。

`mPerDisplayFocusEnabled` 和 `DisplayContent.hasOwnFocus()` 是系统策略/配置，不是应用可以随意声明的「自己的触摸模式」。`setInTouchModeOnAllDisplays()` 虽然忽略目标集合里的独立模式选择，但仍然逐屏调 native、逐屏做接受判断，不等于绕过了所有权限、所有权，也不等于原子成功。

## 性能的真实热点

热路径上查 `View.isInTouchMode()` 只是本地读取，避免了每个 View 一次 IPC。真正变化时，可能触发 listeners、clear/requestFocus、selector 的 layout/invalidate，代价取决于 View 树和监听器。没有变化的路径很快；但重复做系统查询，仍可能付出 Binder/锁等待的成本。

当前项目只在窗口获焦时做对账，而不是每个 MOVE 都查一遍 WMS，这是正确的开销边界。应用自绘的 FocusRing 也应该基于事件变化来刷新：不在 draw() 里做 Binder 查询、不为了「更准」每帧遍历全树。post 应该用来等同轮状态变化结束，而不是用无限重试去掩盖对象未附着的问题。

# API 与示例：观察最终状态，不篡改别层焦点

## API 速查

| API/回调 | 用途 | 不承诺 |
|---|---|---|
| `View.isInTouchMode()` | 读取所属窗口本地缓存 | 不是系统每屏实时查询 |
| `View.setFocusableInTouchMode()` | 设置模式下焦点资格 | 不控制窗口焦点、不单独控制框样式 |
| `View.requestFocus()` | 在树内尝试获得输入焦点 | 不保证WMS授予窗口输入焦点 |
| `View.requestFocusFromTouch()` | 通过ViewRoot退出模式再请求focus | 不保证系统接受或目标可用 |
| `ViewTreeObserver.addOnTouchModeChangeListener()` | 观察窗口模式变化 | 回调时焦点整理可能尚未结束 |
| `ViewTreeObserver.addOnGlobalFocusChangeListener()` | 观察View树内部focus变化 | 不是window focus/top-resumed回调 |
| `View.onWindowFocusChanged()` | 收到窗口焦点变化 | 项目模式对账尚可能在其后执行 |
| `View.setDefaultFocusHighlightEnabled()` | 开关框架默认drawable | 不覆盖业务自绘/所有selector |

## 示例 1：FocusRing 注册、post 更新与解绑

下面是应用观察器的核心示例，不是新增系统 API。它只管理业务 ring；省略 imports、绘制实现和所属 Activity 的生命周期包装。代码每段不超过25行。`refreshRing()` 应读取附着、window focus、模式、实际 focused target，并消费项目提供的绘制抑制桥接；没有桥接时不能假称已支持 suppression。

```java
final class RingObservers {
    private final View root; private final Runnable refresh;
    private ViewTreeObserver registered;
    private final ViewTreeObserver.OnTouchModeChangeListener mode;
    private final ViewTreeObserver.OnGlobalFocusChangeListener focus;
    RingObservers(View root, Runnable refresh) { this.root = root; this.refresh = refresh;
        mode = value -> root.post(refresh);
        focus = (oldView, newView) -> root.post(refresh);
    }
    void bind() {
        if (!root.isAttachedToWindow()) { unbind(); return; }
        ViewTreeObserver current = root.getViewTreeObserver();
        if (registered == current && current.isAlive()) return;
        unbind();
        if (!current.isAlive()) return;
        registered = current; current.addOnTouchModeChangeListener(mode);
        current.addOnGlobalFocusChangeListener(focus); root.post(refresh);
    }
    void unbind() {
        root.removeCallbacks(refresh);
        ViewTreeObserver saved = registered; registered = null;
        if (saved == null || !saved.isAlive()) saved = root.getViewTreeObserver();
        if (saved.isAlive()) { saved.removeOnTouchModeChangeListener(mode); saved.removeOnGlobalFocusChangeListener(focus); }
    }
}
```

**生命周期前提**：构造 helper 时不注册；只在 root 已经 attached 之后调 bind，detach 前或页面销毁时调 unbind，重新 attached 之后再 bind。这些操作和回调都发生在 root 所属的 UI 线程。bind 自身会拒绝未 attached 的 root 并清理旧注册，不在 floating observer 上提前挂监听器。

为什么要保存注册时的 observer，又不能只判断它非 null？因为 floating observer 的 listeners 可能在 attach 时合并进窗口 observer，旧对象随之 dead。示例比较 registered 和当前 live observer；旧对象 dead 或归属已变时，先 unbind 再注册，不会因为 registered 非 null 就永久跳过恢复。unbind 先移除 pending 的 refresh，再从保存的 live observer 移除**同一两个 listener 实例**；保存的对象为空或 dead 时，回退到 root 当前 live observer 去移除迁移后的 listeners，最后清空 registered。只检查 saved.isAlive 就跳过清理，会留下迁移后的回调——这段实际清理不能靠风险说明代替。也不能反复在 onResume 注册却从不解绑，否则仍会持有旧 View 或重复 post。

为什么 mode listener 不直接拿 `root.findFocus()` 下结论？因为本地应用先 dispatch mode listener、后做 enter/leave，直接读到的可能还是原焦点。post 让同轮处理有机会完成；不过执行时仍要重新检查附着状态和当前模式，不能捕获一个旧布尔值就一直画下去。

## 示例 2：窗口获焦以后 post 重读，而不是回调里假定已对账

```java
@Override
public void onWindowFocusChanged(boolean hasFocus) {
    super.onWindowFocusChanged(hasFocus);
    root.removeCallbacks(refresh);
    if (!hasFocus) {
        hideBusinessRing();
        return;
    }
    root.post(refresh);
}

private void refreshRing() {
    if (!root.isAttachedToWindow() || !root.hasWindowFocus()) {
        hideBusinessRing();
        return;
    }
    View target = root.findFocus();
    if (root.isInTouchMode() || target == null || !target.isShown()) {
        hideBusinessRing();
        return;
    }
    updateBusinessRing(target);
}
```

这是「touch mode 下不展示业务导航环」的业务选择示例，不是所有组件都应采用的强制规则。实际项目还要把绘制 suppression 合进 refreshRing，API 可见性/组件桥接也要按接入层确认。不要调 clearFocus() 假装 ring 隐藏，也不要从这里请求系统窗口去抢焦点。

## 适用与不适用

| 场景 | 合适机制与真实框架使用者 | 不适合的替代做法 |
|---|---|---|
| 触摸/遥控混用 | EarlyPostIme模式判定、ViewRoot焦点整理 | 按最后一次设备连接状态强行判模式 |
| 列表selector恢复 | `AbsListView.onWindowFocusChanged/onTouchModeChanged` | 将selection等同child输入focus |
| 默认高亮 | `View.isDefaultFocusHighlightNeeded/drawDefaultFocusHighlight` | 以focusableInTouchMode当样式开关 |
| 应用ring适配 | 监听模式+树focus+window focus，消费suppression桥接 | 在Canvas.draw中查询WMS或每帧抢focus |
| 后台恢复 | 项目ViewRoot获焦对账、延迟历史/默认恢复 | 使用旧缓存回写整屏系统模式 |
| 纯触摸按钮click异常 | 检查listener、pressed、focusTaken与CANCEL | 仅靠切模式解释所有onClick不来 |

<span id="常见坑"></span>

# 常见坑与完整排障

## 先分七个观测层

第一层是**设备进入系统**。没有 InputReader 的设备/事件记录，就还没到 TouchMode 的问题；「遥控器已连接」的业务图标可能是缓存，不能证明该屏有 HID 输入。第二层是 **dispatcher 目标**：确认 displayId、focused window 或触摸命中——发到错屏的键，靠应用环修不回来。

第三层是**前置消费**：系统 policy、pre-IME、IME、BACK 都可能在 EarlyPostIme 之前把事件结束。第四层是**模式请求**：列出本地旧值、请求目标、WMS 目标集合、每屏 native 接受/拒绝。第五层是**广播/对账应用**：看 receiver 到 Handler 是否真的执行了、窗口是否在有效集合里。

第六层是**View 焦点与消费**：记录 findFocus、requestFocus 返回值、历史对象资格、是否后台延迟、key 是否被两个首键机制消费。第七层是**呈现**：确认框属于默认 drawable、列表 selector 还是自绘，suppression 是谁设置的、组件有没有消费它。

## 典型症状的检查顺序

| 症状 | 先验证 | 下一步，而不是直接下结论 |
|---|---|---|
| 摸过后首方向键看似无动作 | 键到EarlyPostIme？本地true？恢复返回true？ | 若是恢复消费，再看焦点位置；若否，查其它消费层 |
| idle后首键只亮框 | idle flag与wake key追踪 | 确认DOWN/repeats/UP成对消费；BACK不按wake规则吞 |
| 框亮但按键无响应 | 真实window focus、input目标 | 内部focus/ring存在不证明窗口吃键 |
| 切回列表先闪selector | AbsListView焦点回调读值、后续模式对账 | 分别分析selection恢复与touchMode回调 |
| 一屏变化另一屏没变 | WMS目标集合及每屏native bool | 区分独立屏被跳过、正常拒绝、未收到/未应用广播 |
| 系统默认框灭了业务框仍亮 | 绘制归属、suppression桥接 | 组件改绘制条件，不清实际focus |
| 第一次触摸只取焦点 | UP的focusTaken是否true | 确认可触摸聚焦属性，不归咎DOWN被模式消费 |
| 对账日志出现但稍后又旧 | pending upcoming消息和Handler顺序 | 日志对齐receiver/query/apply三点，避免把一次纠正当永久保证 |

## 状态异常与清理

窗口失焦时应取消 idle timeout，清理未完成的 wake-key 追踪等项目状态；root detach 或销毁时，应用监听器解绑、移除 pending 的 ring Runnable。不要把失焦当成退出模式——整屏策略还在服务其它窗口。

历史对象尝试恢复时要清掉记忆；页面重建后不能无限持有旧 child。没有合格目标，就默认恢复或保持无 focus，不强行让不可见 View 接收。模式通知相同值时应幂等，本地不重复整树处理；要检查应用 listener 没有在回调内主动翻相反状态。

native 正常返回却拒绝造成的分叉，应靠查询对账和后续合法请求来纠正，不要假装已有自动回滚。查询路径的 RemoteException 保留旧值；请求路径的 RemoteException 抛异常。运行时异常调查要同时问「这条链用的是哪种异常策略」，否则容易把两条 try/catch 互相替换。

## 七问检查单

1. **事件存在吗？** 什么device/source/action/flags，实际displayId是什么？
2. **到哪个阶段？** policy、IME或BACK是否先消费，是否到EarlyPostIme？
3. **读的是什么值？** AttachInfo、DisplayContent、native map分别是什么？
4. **系统处理了哪些屏？** perDisplay/ownFocus分支，逐屏是否接受，原pid/uid是否匹配？
5. **通知何时应用？** 有效input集合、receiver、post Handler、获焦对账时序分别到哪？
6. **消费与焦点谁决定？** ensure返回、历史资格、default恢复、focusTaken、idle-wake哪条成立？
7. **画的究竟是谁的框？** 默认drawable、selector、自绘和suppression是否真的接通？

# 苏格拉底提问

**Q1 [概念澄清/L1]**：touch mode 是屏幕的还是窗口的？如果两个窗口读值不同，哪一个一定错？

<details>
<summary>参考思路</summary>

屏幕有 Java/native 两份系统状态，窗口另有一份本地缓存。两个窗口读到不同值，说明同步可能还没完成、或有拒绝/漏通知——不应只按其中一个 View 的值判断系统。先记录系统状态和每个客户端的 apply 时间。另外模式本身不是窗口焦点：系统可以把键发给一个窗口，而这个窗口的内部焦点还在等待建立。

</details>

**Q2 [假设探查/L2]**：“一摸屏幕就进入触摸模式并隐藏所有框”包含哪些不成立的假设？

<details>
<summary>参考思路</summary>

至少包含这些不成立的假设：事件抵达了 EarlyPostIme、source/action 命中 pointer 分支、系统接受、接收窗口已 apply、所有框都采用默认呈现。鼠标也会命中 pointer 分支；进入模式会保留合格的 View focus；自绘框不必遵守默认 drawable 条件。应沿请求链和具体绘制实现逐一验证，不能从物理动作直接推导全部状态。

</details>

**Q3 [因果追问/L3]**：去掉“恢复焦点时消费导航首键”会怎样？去掉idle-wake的UP消费又会怎样？

<details>
<summary>参考思路</summary>

去掉前者：同一颗导航键会先建立/恢复焦点目标，再继续移动，用户可能因此跳过恢复位置。但已有合适 focus、不需要恢复时，本来就允许继续——不能因此吞掉所有首键。去掉后者：应用会收到缺少 DOWN 的 UP，某些业务键处理可能激活/结束并不完整的序列；所以项目要追踪 wake key，把 repeats 和 UP 成对消费。两个消费的原因分别是焦点建立和绘制唤醒。

</details>

**Q4 [边界测试/L4]**：哪些情况本地值不等于屏幕值？获焦查询能消除所有情况吗？

<details>
<summary>参考思路</summary>

本地和屏幕值可能分叉的情况包括：正常拒绝后本地照做、后台窗口不在窗口集合、收到通知但未 apply、初始化和广播竞争、多屏部分成功。项目的获焦查询能减少后台恢复的偏差，但可能遇 RemoteException，而且发生在基础焦点回调之后，还可能与 pending 消息交错。它不是横跨所有窗口的屏障，也不保证列表的焦点回调已经用上新值。

</details>

**Q5 [关联迁移/L5]**：TouchMode、View focus、window focus、top-resumed、focus ring怎样配合？

<details>
<summary>参考思路</summary>

TouchMode 管 View 焦点资格和部分默认呈现；View focus 管树内按键目标；window focus 管系统输入目标；top-resumed 是 Activity 层的全局选择提示；ring 只是绘制。它们之间有调用链，但完成点各不相同。分屏另一侧仍 RESUMED 时，可以失去 window focus 却保留内部 View focus；系统对话框取走输入，也不要求应用清内部焦点。参见 07 分层状态。

</details>

## 思想实验：两屏共享模式，只有一屏接受

A屏应用用方向键退出模式，WMS共享策略同时请求A与B。A接受，B没有相应权限/所有权而拒绝；A的后台列表窗口刚获焦，其mode通知还在Handler队列。请分别预测系统状态、窗口缓存、列表selector与本键消费，不能只答“模式已退出”。

<details>
<summary>参考思路</summary>

系统状态：A 的 native 和 DisplayContent 可变 false，B 保持原值，没有跨屏回滚。窗口缓存：发起的 A 窗口在 void 正常返回后本地变 false；A 的其它窗口要等广播或对账；B 不会因为 A 成功就自动改。列表 selector：基础 window-focus 回调可能先读到旧值，随后的 touchMode 回调再隐藏/恢复 selector。本键是否消费：仍取决于发起窗口的本地焦点整理，而不是 A/B 的总成功数。若当时 idle 隐藏生效，还要叠加 wake-key 的序列规则。每一个结论都有自己的对象和时间点。

</details>

**Q6 [反向论证/L6]**：“完全交给InputDispatcher按source翻模式，客户端只画框即可”，如何用实现事实反驳？

<details>
<summary>参考思路</summary>

系统不拥有 View 资格、祖先策略和恢复成功与否的结果，无法正确决定导航首键是否消费；IME 的 KEEP、InputConnection 文本、客户端 fallback 新键、无障碍/代码请求，也不等于同一个硬件 source。客户端不只是画框，还要整理内部 focus。更强的系统权威协议确实可以研究，但必须设计好返回接受结果、广播应用屏障、非物理请求与焦点消费的交接；不能删掉这些问题之后声称「统一就好了」。

</details>

**Q7 [综合排障]**：只看到“focus=true、touchMode=false”，为什么仍不能证明按钮可响应方向/确认？

<details>
<summary>参考思路</summary>

先问 focus 是 View 的还是 window 的；本地的 false 是否与系统一致；事件是否真的到达该窗口；policy/IME/业务 listener 是否吞了；idle-wake 是否正在消费整段键序列。按钮 click 还有按键 dispatch tracking 或 touch pressed 条件。ring 可能是自绘的且没接 suppression。日志必须指明对象、状态层和处理阶段，不能拿两个布尔值替代整条链。

</details>

# 知识地图

> Touch Mode 是逐屏状态、窗口缓存、客户端参与判定的焦点策略协议。同步void请求后本地应用，异步通道广播和获焦对账补齐缓存；焦点资格、首键消费与高亮绘制各有独立条件。

**三个核心要点**：第一，读值时标记三层来源，不把正常Binder返回等同逐屏接受。第二，用请求、广播、初始化、后台对账四条连续流程重建时间轴，不把接收等同应用。第三，恢复focus与隐藏ring是不同操作，导航首键、UP focusTaken与idle-wake是不同消费原因。

**延伸学习**：[05 输入事件分发](05_Android_输入事件分发全链路.html)解释Stage与FINISHED，[07 Task管理](07_Android_WMS_Task_管理机制.html)解释window focus/top-resumed/可见性，[10 窗口对象映射](10_Android_窗口对象映射_ViewRootImpl_WindowState.html)解释窗口身份和输入connection。实践可连续记录触摸→方向→idle→BACK→弹窗返回，并给每条记录标注display、window、本地模式、实际focused View与绘制来源。

# 源码路径参考

| 主题 | 文件与真实符号 | 核对/使用边界 |
|---|---|---|
| 输入判定与请求 | `view/ViewRootImpl.java`：`EarlyPostImeInputStage`、`ensureTouchMode`、`checkForLeavingTouchModeAndConsume` | source/action/flags与本地值前置条件 |
| 本地整理 | 同文件：`ensureTouchModeLocally`、`enterTouchMode`、`leaveTouchMode` | 监听器先于整理；返回focus结果 |
| 初始化/广播/对账 | 同文件：`setView`、`touchModeChanged`、`handleWindowTouchModeChanged`、`handleWindowFocusChanged` | 对账是项目扩展；基础focus回调先执行 |
| 焦点资格与UP | `view/View.java`：`requestFocusNoSearch`、`requestFocusFromTouch`、`onTouchEvent` | 祖先、触摸资格、pressed、focusTaken |
| 默认高亮 | `view/View.java`：`isDefaultFocusHighlightNeeded`、`switchDefaultFocusHighlight`、`drawDefaultFocusHighlight` | 当前suppression绘制检查为项目扩展 |
| 列表selection/selector | `widget/AbsListView.java`：`onWindowFocusChanged`、`onTouchModeChanged`、`shouldShowSelector` | selection不等于child input focus |
| 系统选屏/查询 | `wm/WindowManagerService.java`：`setInTouchMode`、`setInTouchModeOnAllDisplays`、`hasTouchModePermission`、`isInTouchMode` | void不报告逐屏结果；display移除默认值 |
| 逐屏Java状态 | `wm/DisplayContent.java`：`isInTouchMode`、`setInTouchMode`、`hasOwnFocus` | 逐屏/共享策略与运行时配置 |
| native接受/广播 | `dispatcher/InputDispatcher.cpp`：`setInTouchMode`、`focusedWindowIsOwnedByLocked`、`recentWindowsAreOwnedByLocked`、`dispatchTouchModeChangeLocked` | 顶层focused display OR目标屏最近交互 |
| 消息与接收 | `libinput/InputTransport.cpp`：`publishTouchModeEvent`；`view/InputEventReceiver.java`；ViewRoot的`WindowInputEventReceiver` | 通道接收、Handler应用、绘制分别完成 |
| 项目焦点记忆与idle | `view/ViewRootImpl.java`：`restoreLastFocusedBeforeTouchMode`、`shouldDeferFocusRestoration`、`handleDpadFocusHighlightActivity`、`applyHighlightSuppression` | 历史对象是候选；方向/CENTER与BACK区别 |
| 项目栏导航 | `wm/DisplayPolicy.java`及ViewRoot相关bar回调 | 具体策略入口、RRO、组件桥接运行时待验证 |

## 变更记录

| 日期 | 版本 | 说明 |
|---|---|---|
| 2026-11-16 | v1.2 | 修正同步WMS后本地、逐屏接受、广播时序与项目对账边界 |
| 2026-11-23 | v1.3 | 历史精简改写版本；详细机制正文在本轮重新扩展 |
| 2026-11-24 | v1.4 | 据当前源码重建请求/广播/初始化/后台对账四链，补焦点资格、AbsListView顺序、历史与idle-wake、绘制分层、多屏时序、示例和七问；是机制详细版重建，不宣称逐字还原历史原文 |
