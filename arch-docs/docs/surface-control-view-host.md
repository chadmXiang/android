---
title: "SurfaceControlViewHost 实现原理与焦点 / BACK 问题"
version: v2.1
author: 我
date: 2026-11-27
status: 评审中        # 草稿 / 评审中 / 已定稿 / 已废弃
summary: 基于 AOSP Android 17 源码讲清 SurfaceControlViewHost：跨进程嵌入 View 的渲染、输入、焦点与 BACK 各自怎么走，并回答三个典型问题——首次进不去焦点 / 点一下就好 / 怎么响应 BACK。
---

**Transition 系列总入口**：[从应用启动到动画收尾的全链路导航](android-transition-end-to-end-guide.html)。
本篇为 Android 17 的 SCVH 嵌入延伸；总入口以 Android 16 普通 Transition 为主线，具体 API 与实现需区分版本。

# 背景与目标

::: {.callout .info}
**源码基线：** Android 17。
文中 `文件:行号` 基于该版本源码，行号会随版本漂移；文件路径缩写见下表。
:::

| 缩写 | 完整路径 |
|---|---|
| `SCVH.java` | `frameworks/base/core/java/android/view/SurfaceControlViewHost.java` |
| `WWM.java` | `frameworks/base/core/java/android/view/WindowlessWindowManager.java` |
| `SurfaceView.java` | `frameworks/base/core/java/android/view/SurfaceView.java` |
| `VRI.java` | `frameworks/base/core/java/android/view/ViewRootImpl.java` |
| `View.java` | `frameworks/base/core/java/android/view/View.java` |
| `WMS.java` | `frameworks/base/services/core/java/com/android/server/wm/WindowManagerService.java` |
| `EWC.java` | `frameworks/base/services/core/java/com/android/server/wm/EmbeddedWindowController.java` |
| `Session.java` | `frameworks/base/services/core/java/com/android/server/wm/Session.java` |
| `BNC.java` | `frameworks/base/services/core/java/com/android/server/wm/BackNavigationController.java` |
| `WOBID.java` | `frameworks/base/core/java/android/window/WindowOnBackInvokedDispatcher.java` |
| `FocusResolver.cpp` | `frameworks/native/services/inputflinger/dispatcher/FocusResolver.cpp` |

## 这个类的用途

`SurfaceControlViewHost`（下称 SCVH）让**进程 B 的一棵 View 树**显示在**进程 A 的窗口里**，并且能接收输入。B 不需要有自己的 WindowState，A 也不需要知道 B 里有什么 View。

| 典型场景 | 宿主（进程 A） | 内容（进程 B） |
|---|---|---|
| 远程 UI / 卡片 | Launcher、SystemUI 面板 | 提供内容的 App |
| SDK Runtime | 应用 Activity | 沙箱进程里的 SDK（`SandboxedSdk`） |
| 系统内部 | WM Shell | 同进程，但用独立的 windowless 窗口 |

和其它方案相比：

| 方案 | 跨进程 | 输入 | 无障碍 | 问题 |
|---|---|---|---|---|
| `RemoteViews` | 是 | 只有点击回调 | 有 | 控件白名单，不能写自定义 View |
| `VirtualDisplay` + Activity | 是 | 有 | 有 | 重，要一个完整的 Activity 与虚拟屏 |
| 独立浮窗 | 是 | 有 | 有 | 是独立窗口，无法跟随宿主滚动、裁剪 |
| **SCVH** | 是 | 有（独立 InputChannel） | 有（嵌入式 a11y 连接） | 按键焦点与 BACK 需要宿主配合，本文重点 |

- 非目标：不讨论 SurfaceView 的普通视频 / GL 用法；不讨论 SDK Runtime 的权限模型

# 系统上下文

::: {.diagram caption="SCVH 涉及的进程与模块"}
```mermaid
flowchart TB
  subgraph B["进程 B（内容）"]
    direction LR
    SCVH["SurfaceControlViewHost"] --> VRI["ViewRootImpl<br/>（windowless）"]
    VRI --> WWM["Windowless<br/>WindowManager"]
    VRI --> Tree["业务 View 树"]
  end
  subgraph A["进程 A（宿主）"]
    direction LR
    HW["宿主 ViewRootImpl"] --> SV["SurfaceView"]
  end
  subgraph SS["system_server"]
    direction LR
    WMS["WMS"] --> EWC["EmbeddedWindow<br/>Controller"]
    WMS --> BNC["BackNavigation<br/>Controller"]
  end
  subgraph N["native"]
    direction LR
    SF["SurfaceFlinger"]
    ID["InputDispatcher<br/>FocusResolver"]
  end
  SCVH -- "SurfacePackage" --> SV
  WWM -- "grantInputChannel" --> WMS
  SV -- "reparent 图层" --> SF
  VRI -- "BLAST 出帧" --> SF
  WMS -- "InputWindowHandle" --> ID
  ID -. "按键 / 触摸" .-> VRI
  ID -. "按键 / 触摸" .-> HW
```
:::

# 架构设计

## 核心组件

一句话：**SCVH = 一个"没有窗口"的 ViewRootImpl + 一个假的 WindowSession + 一个可以跨进程传递的图层把手。**

| 组件 | 所在进程 | 职责 | 源码 |
|---|---|---|---|
| `SurfaceControlViewHost` | B | 门面：创建根 container layer、`ViewRootImpl`、`WindowlessWindowManager`；产出 `SurfacePackage` | `SCVH.java:407-424` |
| `ViewRootImpl` | B | 与普通窗口相同的 measure / layout / draw / 输入分发，只是 `mWindowSession` 换成了 WWM | `SCVH.java:418` |
| `WindowlessWindowManager` | B | 实现 `IWindowSession`：`addToDisplay` 不去 WMS 建 WindowState，而是本地造 leash + BLAST layer，只向 WMS 申请 InputChannel | `WWM.java:206` |
| `SurfacePackage` | B → A | Parcelable，携带根 `SurfaceControl`、`IAccessibilityEmbeddedConnection`、`InputTransferToken`、`ISurfaceControlViewHost` | `SCVH.java:173`、`:292` |
| `SurfaceView` | A | 把 SurfacePackage 的根图层 reparent 到自己的 BLAST 图层下；把宿主焦点 / BACK / 生命周期桥接给 B | `SurfaceView.java:2455` |
| `EmbeddedWindowController.EmbeddedWindow` | system_server | 嵌入窗口在 WMS 侧的代表（**不是** WindowState），记录 host、是否可聚焦、BACK 回调，处理点击换焦 | `EWC.java:248` |
| `FocusResolver` | native | 沿 `focusTransferTarget` 链解析真正拿按键的窗口 | `FocusResolver.cpp:144` |

::: {.diagram caption="类关系"}
```mermaid
classDiagram
  class SurfaceControlViewHost {
    -SurfaceControl mSurfaceControl
    -ViewRootImpl mViewRoot
    -WindowlessWindowManager mWm
    -ISurfaceControlViewHost mRemoteInterface
    +setView(View, int, int)
    +relayout(int, int)
    +getSurfacePackage() SurfacePackage
    +transferTouchGestureToHost() boolean
    +release()
  }
  class SurfacePackage {
    -SurfaceControl mSurfaceControl
    -IAccessibilityEmbeddedConnection a11y
    -InputTransferToken mInputTransferToken
    -ISurfaceControlViewHost mRemoteInterface
    +notifyConfigurationChanged(Configuration)
    +notifyDetachedFromWindow()
  }
  class WindowlessWindowManager {
    -InputTransferToken mHostInputTransferToken
    -ISurfaceControlViewHostParent mParentInterface
    +addToDisplay() int
    +moveFocusToAdjacentWindow(IWindow, int) boolean
    +setOnBackInvokedCallbackInfo(IWindow, info)
    ~forwardBackKeyToParent(KeyEvent) boolean
  }
  class SurfaceView {
    -SurfacePackage mSurfacePackage
    -SurfaceControlViewHostParent parent
    +setChildSurfacePackage(SurfacePackage)
    +clearChildSurfacePackage()
    #onFocusChanged(boolean, int, Rect)
  }
  SurfaceControlViewHost *-- WindowlessWindowManager
  SurfaceControlViewHost ..> SurfacePackage : 产出
  WindowlessWindowManager ..|> IWindowSession
  SurfaceView o-- SurfacePackage
  SurfaceView ..> ISurfaceControlViewHost : A 调 B
  WindowlessWindowManager ..> ISurfaceControlViewHostParent : B 调 A
```
:::

## 渲染链路：图层树

B 的 ViewRootImpl 照常用 BLASTBufferQueue 出帧，只是挂的位置不同：它的 BLAST 图层挂在 SCVH 自建的 container layer 下面；A 拿到 SurfacePackage 后，再把这个 container 挂到 SurfaceView 下。合成全由 SurfaceFlinger 完成，**两个进程之间不传像素**。

::: {.diagram caption="最终的 SurfaceFlinger 图层树"}
```mermaid
flowchart TB
  HostWin["宿主 WindowState 图层（A）"] --> SVParent["SurfaceView 父图层"]
  SVParent --> Blast["SurfaceView mBlastSurfaceControl"]
  Blast --> Root["SurfaceControlViewHost（container layer，B 创建）"]
  Root --> Leash["窗口标题 + Leash（WWM.addToDisplay 创建）"]
  Leash --> BL["窗口标题（BLAST layer，B 出帧）"]
```
:::

- 根图层：`SCVH.java:409-413`，`setContainerLayer()`，名字固定为 `SurfaceControlViewHost`
- Leash 与 BLAST 图层：`WWM.java:209-222`
- 挂载：`SurfaceView.reparentSurfacePackage` → `t.reparent(sc, mBlastSurfaceControl).show(sc)`（`SurfaceView.java:2566`），合入宿主下一帧提交（`applyTransactionOnVriDraw`）
- 位置、裁剪、透明度、Z 序继承自 SurfaceView；B 的尺寸由 `scvh.relayout(w, h)` 决定，**SurfaceView 不会缩放内容**

## 建立连接的时序

::: {.diagram caption="从创建到可见、可输入"}
```mermaid
sequenceDiagram
  autonumber
  participant A as A：SurfaceView
  participant B as B：SCVH
  participant W as WMS
  participant I as InputDispatcher
  A->>B: 业务 AIDL<br/>displayId、hostToken、宽高
  B->>B: new SCVH<br/>(ctx, display, hostToken)
  B->>B: setView(view, w, h)
  B->>B: WWM.addToDisplay<br/>建 Leash + BLAST 图层
  B->>W: grantInputChannel(params)
  W->>W: new EmbeddedWindow<br/>(host, focusable)
  W->>I: 注册 InputWindowHandle
  W-->>B: InputChannel
  B-->>A: getSurfacePackage()
  A->>A: setChildSurfacePackage<br/>reparent 图层
  A->>B: onDispatchAttachedToWindow<br/>(宿主 token)
  B->>W: updateInputChannel<br/>→ EmbeddedWindow.updateHost
  A->>B: attachParentInterface(parent)
  Note over A,W: SurfaceView 若已 isFocused()，立即 requestEmbeddedFocus(true)
```
:::

要点：

- Android 17 把 `grantInputChannel` 的十几个参数收拢成 `WindowInputChannelParams`（`WWM.java:252-272`，`WMS.java:10114`）
- 构造时 `hostToken` 可以传 `null`。之后 `SurfaceView.dispatchScvhAttachedToHost`（`SurfaceView.java:550`）会补发宿主窗口的 InputTransferToken，B 拿到再 `updateInputChannel`，WMS 据此重新绑定 `EmbeddedWindow.mHostWindowState`（`WMS.java:10251-10253`）。**焦点转移依赖这个绑定**，绑不上会报 `Embedded window does not belong to the host`
- `grantInputChannel` **不创建 WindowState**，所以 B 不出现在 `dumpsys window windows`，只出现在 `dumpsys input`，名字形如 `Embedded{...}`

## 输入与焦点：focusTransferTarget

触摸和按键走两条完全不同的路：

| | 触摸 | 按键（DPAD / BACK） |
|---|---|---|
| 怎么找目标 | InputDispatcher 按图层几何命中，embedded 有自己的 InputWindowHandle，**天然能点到** | 只发给"焦点窗口"，而 WMS 的焦点请求永远是**宿主 WindowState** |
| 进 B 的条件 | 无 | 宿主 `InputWindowHandle.focusTransferTarget` 指向 embedded |

::: {.diagram caption="按键焦点的解析"}
```mermaid
flowchart TB
  Req["WMS 焦点请求：宿主窗口"] --> FR{"FocusResolver<br/>宿主.focusTransferTarget 有值？"}
  FR -- "否" --> H["按键进 A：宿主 ViewRootImpl"]
  FR -- "是，且 embedded 可聚焦可见" --> E["按键进 B：Embedded 窗口"]
  SetT["设置 focusTransferTarget 的唯一入口<br/>WMS.grantEmbeddedWindowFocus（宿主重载）"] -.-> FR
  P1["SurfaceView.onFocusChanged<br/>→ requestEmbeddedFocus"] --> SetT
  P2["点击 embedded<br/>→ EmbeddedWindow.handleTap"] --> SetT
```
:::

- 解析链：`FocusResolver::getResolvedFocusWindow` 从请求的 token 出发，只要当前窗口可聚焦，就跟随它的 `focusTransferTarget` 继续走（`FocusResolver.cpp:151-162`），链上有环检测；如果下一跳不可聚焦，就停在上一个可聚焦的窗口
- 设置点：设置 `focusTransferTarget` 的唯一入口是宿主重载 `WMS.grantEmbeddedWindowFocus(Session, IWindow, InputTransferToken, boolean)`（`WMS.java:10671`）。传 `true` 时执行 `hostWindow.mInputWindowHandle.setFocusTransferTarget(embedded)`，传 `false` 时置 `null`（`:10693-10704`）；随后走 `updateInputWindowsLw`，并记录 `updatePotentialHostWhileFocus`（`:10709`，BACK 手势会用到）
- 另一个重载 `grantEmbeddedWindowFocus(Session, InputTransferToken, boolean)`（`WMS.java:10621`）则直接 `setFocusedWindow(embedded)`，绕过宿主；调它需要 `INTERNAL_SYSTEM_WINDOW` 权限（`Session.java:964-975`）
- `focusTransferTarget` 本身只在 `WindowInfo` 的 parcel 读写里出现，`dumpsys input` 不打印这个字段，只能从 `FocusedWindows` 的结果反推

## 焦点回到宿主：transferFocusToParent

Android 17 新增了反方向的走焦：embedded 撞到边界时把焦点还给宿主。它受 flag `android.view.flags.enable_windowless_window_focus_navigation` 控制（`frameworks/base/core/java/android/view/flags/view_flags.aconfig:156`；`build/release/aconfig/cp2a` 中为 `ENABLED / READ_ONLY`）。

::: {.diagram caption="embedded 撞边界后把焦点还给宿主"}
```mermaid
sequenceDiagram
  autonumber
  participant E as B：ViewRootImpl
  participant W as B：WWM
  participant S as A：SurfaceView
  participant H as A：宿主 View 树
  E->>E: focusSearch 无结果<br/>或焦点循环
  E->>W: moveFocusToAdjacentWindow(dir)
  W->>S: transferFocusToParent(dir)
  S->>S: 检查 attached / isFocused
  S->>H: focusSearch(dir)<br/>.requestFocus(dir)
  H-->>S: SurfaceView 失焦
  S->>S: requestEmbeddedFocus(false)<br/>focusTransferTarget = null
```
:::

- B 侧：入口在 `VRI.java:8658-8673`，要求 `mWindowSession instanceof WindowlessWindowManager` 且 flag 打开；`WWM.java:737-749` 还要求已经拿到宿主 token 和 parent 接口
- A 侧：`SurfaceView.java:448-484`。**SurfaceView 必须自己 `isFocused()`**，否则 EventLog 会记 `transferFocusToParent failed ... reason=not_focused` 并直接返回

## 跨进程回调

| 接口 | 实现方 | 方法 | 用途 |
|---|---|---|---|
| `ISurfaceControlViewHost`（A 调 B） | `SCVH.java:72` | `onConfigurationChanged` | 宿主配置变化转给 B，B `forceWmRelayout` |
| | | `onDispatchAttachedToWindow(token)` | 补发宿主 InputTransferToken |
| | | `onDispatchDetachedFromWindow` | **B 直接 `release()`**（`SCVH.java:101-108`），由 `SurfacePackage.notifyDetachedFromWindow()` 触发 |
| | | `onInsetsChanged` | 宿主 insets 与 SurfaceView 在屏幕上的 frame |
| | | `getSurfaceSyncGroup` | 宿主 resize 时与 B 的下一帧同步 |
| `ISurfaceControlViewHostParent`（B 调 A） | `SurfaceView.java:348` | `updateParams(LayoutParams[])` | B 的窗口属性（如 keepScreenOn）回传宿主 |
| | | `forwardBackKeyToParent(KeyEvent)` | BACK 键转给宿主，见问题 3 |
| | | `transferFocusToParent(direction)` | Android 17 新增，焦点还给宿主 |

# 应用怎么使用

## 宿主端（进程 A）

```java
SurfaceView sv = findViewById(R.id.embedded_container);
// 关键：让 SurfaceView 能拿 View 焦点，否则按键进不了 B，焦点也回不来（见问题 1）
sv.setFocusable(true);
sv.setFocusableInTouchMode(true);
sv.setDefaultFocusHighlightEnabled(false);   // 焦点框交给 B 自己画

// 宿主窗口 attach 之后才拿得到 token
InputTransferToken hostToken = sv.getRootSurfaceControl().getInputTransferToken();

remote.createEmbedded(getDisplay().getDisplayId(), hostToken,
        sv.getWidth(), sv.getHeight(), new IEmbeddedCallback.Stub() {
    @Override public void onReady(SurfaceControlViewHost.SurfacePackage pkg) {
        sv.post(() -> {
            sv.setChildSurfacePackage(pkg);    // 若 sv 已获焦，内部立即转移焦点
            sv.requestFocus();                 // 否则这里触发 onFocusChanged → 转移焦点
        });
    }
});

// 拆除：解除挂载并通知 B 释放
SurfaceControlViewHost.SurfacePackage pkg = sv.getChildSurfacePackage();
sv.clearChildSurfacePackage();
if (pkg != null) pkg.notifyDetachedFromWindow();
```

`remote` / `IEmbeddedCallback` 是业务自定义的 AIDL，框架只负责 `SurfacePackage` 的传递与挂载。

## 内容端（进程 B）

```java
// 一般在 Service 里，必须在有 Looper 的线程（通常是主线程）创建
mainHandler.post(() -> {
    Display display = getSystemService(DisplayManager.class).getDisplay(displayId);
    Context ctx = createDisplayContext(display);
    SurfaceControlViewHost scvh = new SurfaceControlViewHost(ctx, display, hostToken);

    View content = LayoutInflater.from(ctx).inflate(R.layout.panel, null);
    scvh.setView(content, width, height);
    callback.onReady(scvh.getSurfacePackage());   // SurfacePackage 是 Parcelable
});

scvh.relayout(newWidth, newHeight);   // 尺寸变化
scvh.release();                       // 退出，宿主不会帮 B 回收资源
```

## 使用注意

| 事项 | 说明 |
|---|---|
| 线程 | SCVH 的调用要在创建它的 Looper 线程；`ISurfaceControlViewHostImpl` 的跨进程回调内部已 post 到 `mViewRoot.mHandler` |
| SurfacePackage 所有权 | 交给 `setChildSurfacePackage` 后由 SurfaceView 接管，换包时旧包被 `release()`（`SurfaceView.java:2460-2462`） |
| 触摸转交 | B 识别到手势应由宿主处理时调 `scvh.transferTouchGestureToHost()`（`SCVH.java:645`）；反向用 `WindowManager.transferTouchGesture` |
| 不可聚焦的内容 | B 的 `LayoutParams` 带 `FLAG_NOT_FOCUSABLE` 时 `EmbeddedWindow.mIsFocusable=false`，点击也不会换焦（`EWC.java:423`） |
| 触摸模式 | B 的 ViewRootImpl 继承显示屏当前的触摸模式（`ADD_FLAG_IN_TOUCH_MODE`，`WWM.java:284`），首个 DPAD 键先 `leaveTouchMode` → `restoreDefaultFocus`（`VRI.java:7852`） |

# 问题解答

## 首次进入找不到 focus 是什么原因

::: {.callout .danger}
**结论：** 按键只发给宿主窗口；而首次进入时**没有任何路径把宿主的 `focusTransferTarget` 指向 embedded**，按键根本到不了 B 进程。B 里有没有可聚焦 View 都没用。
:::

逐层看：

1. **WMS 层**：焦点请求永远是宿主 WindowState（embedded 不是 WindowState，不参与 `findFocusedWindow`）。所以按键想进 B，唯一的路是 `focusTransferTarget`
2. **两条设置路径都没走到**
   - 路径一 `SurfaceView.onFocusChanged → requestEmbeddedFocus`（`SurfaceView.java:2675-2696`）要求 SurfaceView **自己拿到 View 焦点**。但它拿不到：SurfaceView 构造时没有设置 focusable，`View` 默认是 `FOCUSABLE_AUTO`（`View.java:6019`），只有 `CLICKABLE` 时才解析成 `FOCUSABLE`（`View.java:18880` 起），而 `canTakeFocus()`（`View.java:18846`）要求 `FOCUSABLE` 位。SurfaceView 不可点击，所以永远拿不到焦点，这条路径不触发；`setChildSurfacePackage` 里的 `if (isFocused())` 补发（`SurfaceView.java:2471`）同样不成立
   - 路径二是点击（问题 2），纯按键进入时还没发生
3. **宿主侧**：DPAD 落在宿主 ViewRootImpl。`performFocusNavigation` 里 `findFocus()==null`，`restoreDefaultFocus()` 失败；接着的 `moveFocusToAdjacentWindow` 只对多窗口 / 自由窗口 / windowless 窗口生效，宿主是普通窗口，返回 false（`VRI.java:8647-8653`、`:8658-8666`）。结果是按键无人处理
4. **B 侧（次要）**：即使按键进了 B 也还有一层——B 是以触摸模式加入的，第一个 DPAD 键要先退出触摸模式再 `restoreDefaultFocus`，所以 B 里至少要有一个可聚焦 View

::: {.diagram caption="首次纯按键进入时的按键去向"}
```mermaid
sequenceDiagram
  autonumber
  participant ID as InputDispatcher
  participant H as 宿主 ViewRootImpl（A）
  participant E as Embedded（B）
  ID->>ID: FocusRequests=宿主，focusTransferTarget=null
  ID->>H: KEYCODE_DPAD_DOWN
  H->>H: findFocus()=null，restoreDefaultFocus()=false
  H->>H: moveFocusToAdjacentWindow()=false（非多窗口）
  H-->>ID: 未消费
  Note over E: 全程收不到任何按键
```
:::

修复方向：

| 方案 | 做法 | 依赖 | 评价 |
|---|---|---|---|
| A（推荐） | 宿主 `sv.setFocusable(true)` + `setFocusableInTouchMode(true)`，挂包后 `sv.requestFocus()` | 公开 API，只改宿主 | 走 AOSP 正规路径；Android 17 下焦点还能经 `transferFocusToParent` 自动回到宿主 |
| B | 内容端用 hidden API `IWindowSession.grantEmbeddedWindowFocus(null, token, true)` | `INTERNAL_SYSTEM_WINDOW`，系统应用 | 直接设 InputDispatcher 焦点，绕过宿主；宿主 SurfaceView 不持焦，回不去宿主，不推荐 |
| C | 打开时模拟一次点击 | 无 | 只是触发问题 2 的副作用，属于绕过 |

## 点击一下就能正常，又是什么原因

::: {.callout .ok}
**结论：** 点击 embedded 会让 WMS 走 `EmbeddedWindow.handleTap(true)`，**由 system_server 直接调用 `grantEmbeddedWindowFocus` 设置宿主的 `focusTransferTarget`**，不依赖 SurfaceView 的 View 焦点。之后这个值一直保留，所以"点一次一直好"。
:::

::: {.diagram caption="点击触发的焦点转移"}
```mermaid
sequenceDiagram
  autonumber
  participant U as 手指
  participant E as B
  participant ID as InputDispatcher
  participant W as WMS
  participant EW as EmbeddedWindow
  U->>ID: DOWN 落在 embedded
  ID->>W: onPointerDown<br/>OutsideFocus
  W->>EW: handleTap(true)
  EW->>W: grantEmbedded<br/>WindowFocus(true)
  W->>W: host.setFocus<br/>TransferTarget
  EW->>W: host.handleTap<br/>OutsideFocusInsideSelf
  W->>ID: 更新 InputWindowHandle
  ID->>E: FocusEvent(hasFocus=true)
  Note over E,W: 此后 DPAD 键经 宿主 → embedded 直达 B
```
:::

- 代码：`EWC.java:427-444`，注释原文："If granting focus to the embedded when tapped, we need to ensure the host gains focus as well or the transfer won't take effect"
- 前提：embedded 没有 `FLAG_NOT_FOCUSABLE`（`receiveFocusFromTapOutside()` 返回 `mIsFocusable`，`EWC.java:423`）
- **为什么能保持**：清掉 `focusTransferTarget` 只有三种情况
  1. SurfaceView 失去 View 焦点 → `requestEmbeddedFocus(false)`（它本来就没焦点，不会发生）
  2. embedded 是当前焦点时用户点了**别的窗口** → `mFocusedInputTarget.handleTapOutsideFocusOutsideSelf()`（`WMS.java:9891`）→ `handleTap(false)`
  3. 宿主 WindowState 被销毁重建
- **副作用**：靠点击进来的焦点**回不到宿主**。B 撞边界时，`transferFocusToParent` 会因为 SurfaceView `not_focused` 而失败（`SurfaceView.java:466-471`），所以方案 A 仍然需要
- 复现时要先清掉上一次点击留下的状态：让宿主窗口重建（例如重启宿主进程），再纯按键进入

## 如果想响应 back 键，怎么处理

Android 17 里 BACK 有两条入口，处理方式不同：

| 入口 | 来源 | 谁能收到 |
|---|---|---|
| **BACK 键**（遥控器、实体键、三键导航） | InputDispatcher 发给焦点窗口 | 宿主（B 收到后也会转给宿主） |
| **返回手势**（predictive back） | WM Shell → `BackNavigationController.startBackNavigation` | 可以直接是 B 的 `OnBackInvokedCallback` |

::: {.diagram caption="BACK 键在 embedded 中的流向"}
```mermaid
flowchart TB
  K["KEYCODE_BACK"] --> Q{"宿主 focusTransferTarget<br/>指向 embedded？"}
  Q -- "否" --> HV["宿主 ViewRootImpl"]
  Q -- "是" --> NP["B：NativePreImeInputStage<br/>mWindowlessBackKeyCallback"]
  NP --> FW["WWM.forwardBackKeyToParent"]
  FW --> PI{"mParentInterface 存在？<br/>（经 SurfaceView 挂载）"}
  PI -- "否" --> Tree["FORWARD：B 的 View 树处理"]
  PI -- "是" --> SVF["A：SurfaceView.forwardBackKeyToParent<br/>校验 100ms 时限 + verifyInputEvent"]
  SVF --> HV
  HV --> HD["宿主 OnBackInvokedCallback（doOnBackKeyEvent）<br/>或根 View.dispatchKeyEvent"]
```
:::

关键事实：

- `SCVH.setView` 无条件注册 `mWm::forwardBackKeyToParent`（`SCVH.java:515`）；B 的 `NativePreImeInputStage` 在 View 树和 IME 之前就把 BACK 拦下转走（`VRI.java:8234-8243`）。结论是：**只要经 SurfaceView 挂载，B 的 `onKeyDown` / `OnKeyListener` / `dispatchKeyEventPreIme` / `OnBackInvokedCallback` 都收不到 BACK 键**
- 转发到宿主的事件重新 `enqueueInputEvent` 进宿主 ViewRootImpl；超过 **100ms**（`FORWARD_BACK_KEY_TOLERANCE_MS`，`SurfaceView.java:178`）或签名校验失败会被丢弃（`:431-441`）
- windowless 窗口不注册 compat `OnBackInvokedCallback`（`VRI.java:4020-4031`）。但 B 自己注册的 `OnBackInvokedCallback` 会经 `WWM.setOnBackInvokedCallbackInfo` → `setOnBackInvokedCallbackInfoToEmbedded` 存进 WMS 的 `EmbeddedWindow`（`WWM.java:699-715`，`WMS.java:10715-10738`），返回手势会用到它

### 方案 A：宿主处理 BACK 键（推荐，覆盖所有 BACK 键）

宿主收 BACK，再决定自己关闭还是通过业务 AIDL 让 B 返回上一级：

```java
// 宿主是 Activity：注册 OnBackInvokedCallback / OnBackPressedCallback 即可，
// 转发进来的 BACK 会走宿主 ViewRootImpl.doOnBackKeyEvent → 顶层回调
getOnBackInvokedDispatcher().registerOnBackInvokedCallback(
        OnBackInvokedDispatcher.PRIORITY_DEFAULT, () -> {
            embeddedRemote.onBack(handled -> { if (!handled) closeEmbedded(); });
        });

// 宿主是非 Activity 窗口且未启用 OnBackInvokedCallback：在根 View 拦截
@Override
public boolean dispatchKeyEvent(KeyEvent event) {
    if (event.getKeyCode() == KeyEvent.KEYCODE_BACK) {
        if (event.getAction() == KeyEvent.ACTION_UP && !event.isCanceled()) {
            embeddedRemote.onBack(handled -> { if (!handled) closeEmbedded(); });
        }
        return true;
    }
    return super.dispatchKeyEvent(event);
}
```

::: {.callout .warn}
`embeddedRemote.onBack(...)` 要设计成 oneway + 回调，不要在宿主主线程同步等待 B 的返回。
:::

### 方案 B：内容端注册 OnBackInvokedCallback（Android 17，仅返回手势）

```java
// B 进程：拿嵌入 View 的 dispatcher（attach 到 windowless ViewRootImpl 之后）
content.findOnBackInvokedDispatcher().registerOnBackInvokedCallback(
        OnBackInvokedDispatcher.PRIORITY_DEFAULT, () -> navigator.goBack());
```

生效条件（`BNC.java:261-286`、`WOBID.java:758-781`）：

- B 应用已启用 predictive back（manifest `android:enableOnBackInvokedCallback="true"`），否则注册被 `Checker` 拒绝，日志 `OnBackInvokedCallback is not enabled for the application`
- 返回手势发生时，宿主窗口必须是焦点窗口，而且 B 要是它的 `mPotentialHostWhileFocused`（焦点经 `grantEmbeddedWindowFocus` 转进 B 时记录，`WMS.java:10709`）或 `mHostWindowState`
- B 的回调不能是 system callback，也不能设置 override behavior（`BNC.java:270-273`）
- 多个 embedded 都有回调时取 priority 最高的

::: {.callout .info}
BACK **键**不走 `BackNavigationController`，仍是方案 A 的转发路径。设备若主要靠遥控器 / 实体 BACK 键，方案 B 不够，必须做方案 A。
:::

# 排查命令

```bash
# 1. 按键实际落到哪个窗口（N 为 displayId）
adb shell dumpsys input | sed -n '/FocusedWindows:/,/Pointer Capture/p' | grep -E 'displayId=N|FocusedWindows|FocusRequests'
#   FocusRequests 与 FocusedWindows 都是宿主窗口       → 问题 1 的形态
#   FocusRequests=宿主，FocusedWindows=Embedded{...}  → 焦点已转进 B

# 2. 焦点转移事件：requestEmbeddedFocus / Transfer focus request / transferFocusToParent
adb logcat -b events | grep -E 'input_focus'

# 3. SCVH 图层是否挂上
adb shell dumpsys SurfaceFlinger --list | grep -n SurfaceControlViewHost

# 4. BACK 转发被丢弃
adb logcat | grep -E 'Ignore the input event that exceed the tolerance time|Received invalid input event'
```

# 关键设计决策

| 编号 | 决策 | 备选方案 | 理由 |
|---|---|---|---|
| D1 | 用 SurfaceView 获焦驱动 `focusTransferTarget`（问题 1 方案 A） | 内容端 hidden API 直接抢焦点 | 只用公开 API；Android 17 的 `transferFocusToParent` 也要求 SurfaceView 持焦，焦点进出对称 |
| D2 | BACK 键由宿主统一处理（问题 3 方案 A） | 只依赖 B 的 `OnBackInvokedCallback` | 框架对 BACK 键固定转发给宿主；B 卡死时宿主仍能关闭嵌入内容 |
| D3 | 返回手势额外在 B 注册 `OnBackInvokedCallback` | 手势也交给宿主转发 | B 有内部页面栈时，手势可直接由 B 处理并获得系统动画 |

# 风险与待办

::: {.callout .warn}
**焦点回不到宿主：** `transferFocusToParent` 依赖 flag `enable_windowless_window_focus_navigation`，且要求 SurfaceView 持焦。flag 关闭或焦点是靠点击转进来的，B 撞边界后焦点会卡在 B 里，需要业务 IPC 通知宿主 `sv.clearFocus()` 或把焦点移到别的 View。
:::

::: {.callout .danger}
**BACK 丢失：** 转发给宿主有 100ms 时限，B 主线程繁忙时 BACK 被宿主丢弃，日志 `Ignore the input event that exceed the tolerance time`。
:::

- [ ] 方案 A 落地后用纯按键序列回归（宿主窗口重建 → 打开 → DPAD → 撞边界回宿主 → BACK）
- [ ] 确认目标设备的 release config 中 `enable_windowless_window_focus_navigation` 的取值

# 变更记录

| 日期 | 版本 | 说明 |
|---|---|---|
| 2026-10-13 | v1.0 | 初稿 |
| 2026-10-13 | v2.0 | 改以 AOSP Android 17 源码为准，重核全部行号；删除非 AOSP 定制内容；补充 Android 17 新增的 `transferFocusToParent` 与 embedded `OnBackInvokedCallback` |
| 2026-11-27 | v2.1 | 叙述改写：长句拆短、补主语和动词；行号、代码、图表、表格与结论全部不变 |
