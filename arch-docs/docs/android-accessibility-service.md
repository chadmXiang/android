---
title: "Android 无障碍服务实现原理与 UI 扫描实践"
date: 2026-11-27
status: 评审中
version: v1.4
author: 我
summary: "无障碍（Accessibility）服务是怎么工作的：事件推送、节点拉取、输入注入三条主链，加上一层层的能力授权模型；在此之上讲怎么基于 AccessibilityService / UiAutomation 实现一个扫描任意应用 UI 结构的工具（含 Compose 虚拟树与车机多屏要点）"
---

# 背景与目标

:::: {.callout .info}
**核心问题：** 无障碍服务为什么能读到别的进程的界面、代替用户操作 UI；以及想做一个「扫描任意应用 UI 结构」的工具，应该怎么接这条链路。
::::

- 源码基准：Android 16（AOSP 上游、无厂商定制）。
- 素材来源：三篇调研文档（整体架构 / View 侧 / Compose 侧）+ 对 AOSP `frameworks/base` 的逐符号复核。
- 非目标：不讲触摸探索（TalkBack 双击激活）与放大镜的手势细节，只讲扫描用到的链路；不讲各 OEM 服务的业务实现。

# 一句话模型

无障碍服务 = **一个被系统逐条授权的第三方进程**，通过三条主链与外界交互：

| 链 | 方向 | 一句话 |
|---|---|---|
| 事件推送 | App → system_server → 服务 | 「UI 有变化」的异步通知总线，三道闸门 + 按 eventType 去抖 |
| 节点拉取 | 服务 → system_server → App 主线程 | 按需（可预取）拉取 UI 语义树快照，同步等待，上限 5s |
| 输入注入 | 服务 → 输入管线 | 代替用户执行 `performAction`（语义动作）或 `dispatchGesture`（伪造触摸） |

无服务时零成本：App 进程内用 `mRelevantEventTypes` 直接丢弃无人关心的事件。

# 整体架构

:::: {.diagram caption="无障碍三进程架构鸟瞰"}
```mermaid
graph LR
  subgraph AppProcess["App 进程（被扫描方）"]
    V["View.sendAccessibilityEvent"]
    VR["ViewRootImpl<br/>AccessibilityInteractionConnection"]
    AIC["AccessibilityInteractionController<br/>（App 主线程）"]
    V --> VR
    VR --> AIC
  end
  subgraph SystemServer["system_server"]
    AMS["AccessibilityManagerService"]
    AWM["AccessibilityWindowManager<br/>per-display DisplayWindowsObserver"]
    CONN["AccessibilityServiceConnection"]
    FILTER["AccessibilityInputFilter<br/>EventStreamTransformation 责任链"]
    AMS --> AWM
    AMS --> CONN
    AMS --> FILTER
  end
  subgraph ServiceProcess["无障碍服务进程（扫描方）"]
    SVC["AccessibilityService"]
    CLI["AccessibilityInteractionClient<br/>+ AccessibilityCache"]
  end
  V -->|"事件 Binder"| AMS
  AMS -->|"notifyAccessibilityEvent"| SVC
  CLI -->|"findNode / performAction"| CONN
  CONN --> AWM --> VR
  SVC -->|"dispatchGesture"| FILTER
```
::::

| 组件 | 职责 |
|---|---|
| `AccessibilityManagerService`（AMS） | 中枢：服务发现/绑定/拆除、事件派发、查询转发、能力闸门 |
| `AccessibilityWindowManager`（AWM） | 窗口列表与 windowId 分配、三条窗口 id 线（输入焦点/活动窗口/无障碍焦点） |
| `AbstractAccessibilityServiceConnection` | 每个 bound 服务一个连接：事件过滤去抖、节点查询的安全检查与转发 |
| `AccessibilityInteractionClient` | 服务进程侧的查询客户端：缓存、预取 flag、同步等待 |
| `AccessibilityInteractionController` | App 进程侧应答器：把查询 post 到主线程，读 View 或虚拟节点树 |
| `AccessibilityInputFilter` | 挂在 WMS 输入分发之前的重写链（触摸探索/手势注入/按键过滤） |

# 实现原理

## 服务生命周期：从声明到绑定

1. **声明**：服务在自己的 manifest 里声明 `<service android:permission="android.permission.BIND_ACCESSIBILITY_SERVICE">`，再加一条 meta-data `android.accessibilityservice` 指向配置 XML。这个 XML 由 `AccessibilityServiceInfo` 构造函数解析（入口是 `serviceInfo.loadXmlMetaData`），把 `canRetrieveWindowContent` 这类开关翻成 `CAPABILITY_CAN_*` 能力位。
2. **发现**：AMS 用 `mPackageManager.queryIntentServicesAsUser(new Intent(AccessibilityService.SERVICE_INTERFACE), ...)` 枚举出全部候选服务。注册前有一道权限门 `AccessibilitySecurityPolicy.canRegisterService`：校验 `BIND_ACCESSIBILITY_SERVICE`，并记一笔 AppOps。
3. **启用**：用户在设置里勾选 → 写入 `Settings.Secure.ENABLED_ACCESSIBILITY_SERVICES` → AMS 读到后走 `readEnabledAccessibilityServicesLocked` → `updateServicesLocked` → 最后 `AccessibilityServiceConnection.bindLocked`（内部是 `bindServiceAsUser`）把服务 bind 起来。
4. **握手**：bind 之后服务 `onBind` 返回 `IAccessibilityServiceClientWrapper` → 连接回调 `onServiceConnected` → AMS 反向调 `client.init(connection, connectionId, windowToken)` → wrapper 里 `AccessibilityInteractionClient.addConnection` 登记这条连接 → 最后 `onServiceConnected()` 回调到业务代码。
5. **三个集合别混**：`mInstalledServices` 是装了的，`mEnabledServices` 是勾了的，`mBoundServices` 是 bind 上的——事件只发给 `mBoundServices` 里的服务。

**UiAutomation 旁路（自动化测试的通道）**：这条路不走 bindService。`UiAutomationConnection.connect` 直接调 AMS 的 `registerUiTestAutomationService`（带 `@EnforcePermission(RETRIEVE_WINDOW_CONTENT)` 检查）→ 落到 `UiAutomationManager` 的内部类 `UiAutomationService`（继承 `AbstractAccessibilityServiceConnection`），直接 `client.init` 完成注册。注册时 `UiAutomationConnection.registerUiTestAutomationServiceLocked` 把 eventTypes 设为 `TYPES_ALL_MASK`、feedback 设为 `FEEDBACK_GENERIC`，还自动叠上 `FLAG_INCLUDE_NOT_IMPORTANT_VIEWS`|`FLAG_REPORT_VIEW_IDS`——所以 UiAutomator 天然能拿资源 id、能看见纯容器。它在系统里挂的伪组件名是 `"com.android.server.accessibility/UiAutomation"`。**它与真 AccessibilityService 共用同一条 AMS 管道**——这正是 UIAutomator/CTS 能扫 UI 的原因。

## 能力授权模型：四层递进

| 层 | 机制 | 例子 |
|---|---|---|
| 声明层 | 服务 XML → `AccessibilityServiceInfo.mCapabilities` | `CAPABILITY_CAN_RETRIEVE_WINDOW_CONTENT` / `CAN_PERFORM_GESTURES` / `CAN_TAKE_SCREENSHOT` / `CAN_REQUEST_FILTER_KEY_EVENTS` / `CAN_CONTROL_MAGNIFICATION` |
| 运行层 | `AccessibilityServiceInfo` flags（可 `setServiceInfo` 动态改） | 见下表 |
| 开关层 | 用户显式勾选 + 快捷方式弹框 + `AccessibilityServiceWarning` | 触摸探索首次开启单独确认 |
| 检查层 | 运行期 `AccessibilitySecurityPolicy`（每次查询都过） | `canGetAccessibilityNodeInfoLocked`、`checkAccessibilityAccess`、`canRetrieveWindowsLocked` |

扫描器最相关的 flags（`AccessibilityServiceInfo`）：

| flag | 作用 | 不开的后果 |
|---|---|---|
| `FLAG_RETRIEVE_INTERACTIVE_WINDOWS` | `getWindows()` 全量窗口列表的前提 | 只能看到活动窗口 |
| `FLAG_REPORT_VIEW_IDS` | `viewIdResourceName` 才会被填充 | 拿不到资源 id（如 `pkg:id/btn_ok`） |
| `FLAG_INCLUDE_NOT_IMPORTANT_VIEWS` | 放行「不重要」节点 | 语义树被剪枝（纯容器/纯文本不可点） |
| `android:isAccessibilityTool`（XML 属性 → `AccessibilityServiceInfo.mIsAccessibilityTool`；**没有对应的 flag 常量**） | 读屏级信任：可见 `accessibilityDataSensitive` 敏感节点 | 敏感 View（如含 `filterTouchesWhenObscured` 的）整块不可见 |
| `FLAG_REQUEST_TOUCH_EXPLORATION_MODE` | 触摸探索（扫描器不需要） | —— |

## 事件推送链（App → AMS → 服务）

:::: {.diagram caption="事件推送链时序"}
```mermaid
sequenceDiagram
  autonumber
  participant V as View（App 进程）
  participant VR as ViewRootImpl
  participant AM as AccessibilityManager（App 进程）
  participant AMS as AMS（system_server）
  participant CONN as AccessibilityServiceConnection
  participant SVC as 无障碍服务进程
  V->>VR: requestSendAccessibilityEvent
  VR->>AM: sendAccessibilityEvent
  Note over AM: 闸门1 isEnabled()<br/>闸门2 (eventType & mRelevantEventTypes)==0 则丢
  AM->>AMS: Binder sendAccessibilityEvent
  Note over AMS: 包名防伪校验 / PIP 窗口 id 重映射<br/>更新活动窗口与无障碍焦点
  AMS->>CONN: notifyAccessibilityServicesDelayedLocked
  Note over CONN: 闸门3 mPendingEvents<br/>每个 eventType 只留一条去抖<br/>TYPE_WINDOW_CONTENT_CHANGED 例外全发
  CONN->>SVC: client.onAccessibilityEvent(event, wantsEvent)
  Note over SVC: 先喂 AccessibilityCache（缓存失效）<br/>再回调业务 onAccessibilityEvent
```
::::

要点：

- **过滤下沉到产生方进程**：AMS 把所有 bound 服务的 `getRelevantEventTypes()` 求一个或集，推给 App（`IAccessibilityManagerClient.setRelevantEventTypes`），App 存成自己的 `mRelevantEventTypes`。之后 App 进程内就能直接丢掉没人关心的事件——省掉每帧级事件的 IPC。
- **强制事件**：`AbstractAccessibilityServiceConnection.getRelevantEventTypes()` 会无条件叠一项强制事件：服务启用缓存（`mUsesAccessibilityCache`）时叠 `AccessibilityCache.CACHE_CRITICAL_EVENTS_MASK`（窗口/焦点/滚动这一类，用来作废缓存），否则叠 `TYPE_WINDOW_STATE_CHANGED`。
- **去抖**：`mPendingEvents` 对每个 eventType 只保留一条，攒着等 `mNotificationTimeout` 到期再投递。唯一的例外是 `TYPE_WINDOW_CONTENT_CHANGED`，它不去抖。
- **缓存即失效信号**：服务进程收事件的地方在 `IAccessibilityServiceClientWrapper.onAccessibilityEvent`，它**先**调 `AccessibilityInteractionClient.onAccessibilityEvent` 作废缓存，**再**回调业务代码——一个事件同时承担「通知」和「让快照过期」两个职责。
- 版本口径：AOSP 上游没有 `core/java/android/view/voice/` 目录，`ViewRootImpl` 里也没有任何 `VoiceManager` 调用；厂商树可能对 content-changed 事件做扩展（在 `ViewRootImpl` 中触发 `VoiceManager` 标脏），所以这条事件链在厂商树和纯 AOSP 上语义有差异。

## 节点拉取链（服务 → App 主线程）

:::: {.diagram caption="节点拉取链时序（含预取与缓存）"}
```mermaid
sequenceDiagram
  autonumber
  participant SVC as 服务进程
  participant CLI as AccessibilityInteractionClient
  participant CONN as AbstractAccessibilityServiceConnection
  participant AIC as AccessibilityInteractionController（App 主线程）
  SVC->>CLI: getRootInActiveWindow / findNode / performAction
  CLI->>CLI: 先查 AccessibilityCache<br/>滚动中的窗口清掉预取 flag
  CLI->>CONN: findAccessibilityNodeInfoByAccessibilityId(id, prefetchFlags)
  CONN->>CONN: canGetAccessibilityNodeInfoLocked<br/>checkAccessibilityAccess
  CONN->>AIC: IAccessibilityInteractionConnection（Binder）
  Note over AIC: post 到 App 主线程<br/>解析 viewId / virtualDescendantId
  AIC->>AIC: View.createAccessibilityNodeInfo<br/>或 AccessibilityNodeProvider.createAccessibilityNodeInfo
  Note over AIC: AccessibilityNodePrefetcher 按策略预取<br/>用户交互消息优先则中断
  AIC-->>CONN: 回调 setFindAccessibilityNodeInfoResult
  CONN-->>CLI: setFindAccessibilityNodeInfoResult（+预取结果）
  CLI->>CLI: waitForResultTimedLocked 上限 5s
  CLI-->>SVC: AccessibilityNodeInfo（sealed 只读）
```
::::

要点：

- **客户端**：`AccessibilityInteractionClient` 是 `IAccessibilityInteractionConnectionCallback.Stub` 的 **per-thread 单例**（用 `getInstanceForThread` 获取），它按 `connectionId` 维护一张连接表，每个连接各配一个 `AccessibilityCache`。
- **同步等待**：每次查询由 `mInteractionIdCounter` 自增出一个 interactionId，然后 `waitForResultTimedLocked` 同步等结果，上限 `TIMEOUT_INTERACTION_MILLIS = 5000`。超时返回 null，**不抛异常**——扫描器必须自己处理 null。
- **预取策略**（prefetchFlags，定义在 `AccessibilityNodeInfo`）：`FLAG_PREFETCH_ANCESTORS` / `FLAG_PREFETCH_SIBLINGS` / `FLAG_PREFETCH_DESCENDANTS_HYBRID`（`getRootInActiveWindow` 的默认值）/ `FLAG_PREFETCH_DESCENDANTS_DEPTH_FIRST` / `FLAG_PREFETCH_DESCENDANTS_BREADTH_FIRST`。预取有硬上限 `MAX_NUMBER_OF_PREFETCHED_NODES = 50`。App 侧 `shouldStopPrefetching` 只要发现还有用户交互消息没处理完，就立即中断预取——手指优先于扫描。
- **快照语义**：`AccessibilityNodeInfo` 是「某一瞬间的语义快照 + 一个远程句柄」，身份由三元组 `mConnectionId` / `mWindowId` / `mSourceNodeId` 决定。View 已经销毁而快照还留在手上是常态，这时调 `refresh()`（= `refresh(null, bypassCache=true)`）会返回 false。对象跨进程之后就 sealed，只读。

## 节点身份与语义树：View 与 Compose 同构

**64 位节点 id**：`AccessibilityNodeInfo.makeNodeId(accessibilityViewId, virtualDescendantId)` 拼出 64 位 id——低 32 位是进程内自增的 `View.mAccessibilityViewId`（与资源 id 无关，可用 `AccessibilityNodeIdManager` 注册表反查），高 32 位是虚拟节点 id。**WebView / Compose 的整棵语义树共用宿主 View 的同一个 viewId，节点之间靠 virtualId 区分**，所以服务侧对两者的遍历方式完全一致。

**语义树 ≠ 布局树**（View 体系）：

- `isImportantForAccessibility()` 负责剪枝：设成 `NO` 的节点被剪掉，`NO_HIDE_DESCENDANTS` 连整棵子树一起隐藏；`AUTO` 模式下，可点、有监听器、有 delegate/nodeProvider、有描述、是 heading/pane 的节点会自动判为重要。
- `getParentForAccessibility()` 负责跳级：不重要的容器整层消失，父链直接连到最近的重要祖先。
- `FLAG_INCLUDE_NOT_IMPORTANT_VIEWS` 可以把剪枝关掉（自动化测试常用）。

**Compose 侧**（接入点：`AndroidComposeView` 挂 `AndroidComposeViewAccessibilityDelegateCompat`，出口 `ComposeAccessibilityNodeProvider : AccessibilityNodeProviderCompat`）：

- `virtualViewId == SemanticsNode.id`；根节点映射为 `AccessibilityNodeProvider.HOST_VIEW_ID`。
- 语义树一次做完全量剪枝，之后懒失效（链路是 `getAllUncoveredSemanticsNodesToIntObjectMap` → `AdjustedSemanticsNode.adjustedBounds`，包含 Region 遮挡剪枝，alpha=0 也判为隐藏）。
- 合并（`mergeDescendants`）会把子树文本拼到合并节点上——扫描 Compose 列表时文字在「合并后的父节点」上，不在叶子。
- 滚动容器的 className 会伪装成 `android.widget.ScrollView` / `HorizontalScrollView`，为的是迎合 TalkBack 的方向导航；dump 里 virtualViewId 出现 ≥10 亿的「假节点」（由 role/contentDescription 偏移产生）不是 bug。
- a11y 启用时，内嵌 `AndroidView` 的 holder 会被标 `isVisibleToUser=false`（UIAutomator 来问时反而不标）——这是「TalkBack 能读到 / UIAutomator 抓不到」这类互操作现象的根因。
- `testTag` 只有在 `SemanticsPropertiesAndroid.testTagsAsResourceId=true` 时才进 `viewIdResourceName`——想用 resource id 定位 Compose 控件必须先开这个。

## 动作执行与输入注入

- **`performAction`（语义动作）**：调用链是 `AccessibilityNodeInfo.performAction` → `AccessibilityInteractionClient` → `AbstractAccessibilityServiceConnection.performAccessibilityAction` → App 端 `AccessibilityInteractionController`（从 Binder 线程转回主线程）→ 真实 View 走 `performAccessibilityAction`（如 `ACTION_CLICK` 落到 `performClick`），虚拟节点走 `AccessibilityNodeProvider.performAction`（再落到 Compose semantics action）。**它不伪造输入事件，而是直接调语义回调**——比坐标点击更稳。
- **`dispatchGesture`（伪造触摸）**：`AccessibilityService.dispatchGesture`（需要 `canPerformGestures`）→ `MotionEventInjector.injectEvents` → 沿 EventStreamTransformation 责任链往下传 → 链尾 `AccessibilityInputFilter.sendInputEvent` → `IInputFilterHost`（进 InputManagerService 的原生管线）。真实手指一旦到来，未完成的注入会被 cancel（手指优先）。
- **`takeScreenshot`**：先过 `canTakeScreenshot` 这道门，再加限流，然后 AMS `performScreenCapture` → `ScreenCaptureInternal.captureLayers`；`takeScreenshotOfWindow` 走同一通道。截图给的只是像素，**没有语义**，扫描器一般只在需要视觉佐证时才用。
- **`performGlobalAction`**：`SystemActionPerformer.performSystemAction`——HOME/BACK 直接注键，RECENTS/NOTIFICATIONS/QUICK_SETTINGS 调相应系统接口。
- **按键过滤**：`FLAG_REQUEST_FILTER_KEY_EVENTS` + `onKeyEvent`，500ms 回执超时。

## 窗口跟踪与多屏（车机要点）

- **窗口列表来源**：WMS 侧的 `AccessibilityController.WindowsForAccessibilityObserver` 通知 `AccessibilityWindowManager.onWindowsForAccessibilityChanged`；**每个 display 配一个 `DisplayWindowsObserver`**，对窗口做 diff，diff 出 `TYPE_WINDOWS_CHANGED` 事件。
- **三条 window id 线**：`mTopFocusedWindowId` 是系统输入焦点所在的窗口，`mActiveWindowId` 是活动窗口（`getRootInActiveWindow` 取的就是它），`mAccessibilityFocusedWindowId` 是无障碍焦点（绿框）所在的窗口。三者可以各不相同。
- **服务侧多屏 API**：`getWindows()`（当前 display）/ `getWindowsOnAllDisplays()`（全屏表）。
- **按屏代理**：`ProxyManager` 可把某 display 的无障碍整链交给独立代理进程（被代理屏的 `AccessibilityInputFilter` 整链跳过）——车机多屏最相关的原生机制。
- 本基准树 automotive overlay 无任何 a11y 专属配置（`config_defaultAccessibilityService` 为空）；车机差异主要体现在多 display 机制本身。

# 借助无障碍能力扫描应用 UI

## 三种接入方式

| 方式 | 通道 | 前提 | 适合 |
|---|---|---|---|
| **真 AccessibilityService**（推荐） | AMS bind，常驻服务 | 用户勾选（或 `adb shell settings put secure enabled_accessibility_services ...`）；XML 声明能力 | 车机常驻扫描器、自动化巡检、语义采集 |
| **UiAutomation（instrumentation）** | `Instrumentation.getUiAutomation` → `UiAutomationConnection` 特权注册 | 被 `am instrument` 拉起；持 `RETRIEVE_WINDOW_CONTENT` | 测试工具（UIAutomator 的底座）；进程必须由 instrumentation 框架启动 |
| **adb 侧工具（uiautomator dump 等）** | shell uid 的 UiAutomation | 仅 adb/eng 场景 | 现场排障、一次性 dump |

:::: {.callout .info}
**选型结论：** 常驻扫描器走真 AccessibilityService（能收事件、能常驻、免 instrumentation）；测试期工具走 UiAutomation（免用户勾选、`TYPES_ALL_MASK` 全量事件）；两者底层共用同一 AMS 管道，代码形态几乎一致。
::::

## 实现一个扫描服务：五步

### 第一步：声明

```xml
<!-- AndroidManifest.xml -->
<service
    android:name=".UiScanService"
    android:label="UI Scanner"
    android:permission="android.permission.BIND_ACCESSIBILITY_SERVICE"
    android:exported="true">
    <intent-filter>
        <action android:name="android.accessibilityservice.AccessibilityService"/>
    </intent-filter>
    <meta-data android:name="android.accessibilityservice"
        android:resource="@xml/ui_scan_config"/>
</service>

<!-- res/xml/ui_scan_config.xml -->
<accessibility-service
    android:accessibilityEventTypes="typeWindowStateChanged|typeWindowContentChanged|typeWindowsChanged"
    android:packageNames=""                       <!-- 空 = 全部包；扫描器要的就是全量 -->
    android:accessibilityFeedbackType="feedbackGeneric"
    android:canRetrieveWindowContent="true"
    android:isAccessibilityTool="true"
    android:accessibilityFlags="flagDefault|flagRetrieveInteractiveWindows|flagReportViewIds|flagIncludeNotImportantViews"
    android:notificationTimeout="100"/>
```

flags 依据：`flagRetrieveInteractiveWindows`（拿全窗口列表）、`flagReportViewIds`（拿资源 id）、`flagIncludeNotImportantViews`（关剪枝，语义树≈布局树）、`isAccessibilityTool`（可见敏感节点；正式产品要过商店审核再权衡）。

### 第二步：连接后配置

```kotlin
class UiScanService : AccessibilityService() {
    override fun onServiceConnected() {
        super.onServiceConnected()
        // 必要时动态收紧/放宽过滤（重建 serviceInfo 会清缓存）
        serviceInfo = serviceInfo.apply {
            eventTypes = AccessibilityEvent.TYPES_ALL_MASK
        }
    }
}
```

### 第三步：事件驱动（不要轮询）

```kotlin
override fun onAccessibilityEvent(event: AccessibilityEvent) {
    when (event.eventType) {
        // 页面切换：全量扫描一次，建立基线
        AccessibilityEvent.TYPE_WINDOW_STATE_CHANGED -> scanAllDisplays()
        // 内容变化：拿 event.source 做局部 refresh/diff，别重扫整树
        AccessibilityEvent.TYPE_WINDOW_CONTENT_CHANGED ->
            event.source?.let { diffSubtree(it) }
        AccessibilityEvent.TYPE_WINDOWS_CHANGED -> scanAllDisplays()
    }
}

private fun scanAllDisplays() {
    // 车机多屏：getWindowsOnAllDisplays() 每屏一份窗口表
    for (list in windowsOnAllDisplays.values) {
        list.filter { it.isActive || it.isFocused }   // 或按需全收
            .forEach { scanWindow(it) }
    }
    // 单屏场景直接 getRootInActiveWindow()
}

private fun scanWindow(window: AccessibilityWindowInfo) {
    val root = window.root ?: return   // 窗口已死/查询超时都会给 null
    dumpNode(root, depth = 0)
}
```

::: {.callout .warn}
`event.source` 与一切缓存的 `AccessibilityNodeInfo` 都是**历史快照**：UI 已变它不知道。用前 `node.refresh()`（bypassCache），返回 false 表示节点已死。
:::

### 第四步：遍历与采集

```kotlin
private fun dumpNode(node: AccessibilityNodeInfo, depth: Int) {
    record(NodeRow(
        windowId   = node.windowId,
        nodeId     = node.sourceNodeId,          // makeNodeId(viewId, virtualId)
        depth      = depth,
        className  = node.className?.toString(), // 控件类型判定主要靠它
        text       = node.text?.toString(),      // 注意 null：Compose 合并节点上才有
        desc       = node.contentDescription?.toString(),
        viewId     = node.viewIdResourceName,    // 需要 flagReportViewIds / testTagsAsResourceId
        bounds     = node.boundsInScreen,        // 屏幕坐标，点击/截图可直接用
        clickable  = node.isClickable,
        scrollable = node.isScrollable,
        visible    = node.isVisibleToUser,
        enabled    = node.isEnabled,
    ))
    // 文本搜索兜底：node.findAccessibilityNodeInfosByText("xx")
    // id 搜索（View 体系）：root.findAccessibilityNodeInfosByViewId("pkg:id/btn_ok")
    (0 until node.childCount).forEach { i ->
        node.getChild(i)?.let { dumpNode(it, depth + 1) }  // null = 子已死
    }
}
```

可采集字段全集见 `AccessibilityNodeInfo`：文本族（`text` / `contentDescription` / `hintText` / `tooltipText` / `textSelectionStart/End`）、身份族（`className` / `viewIdResourceName` / `uniqueId` / `packageName`）、几何族（`boundsInScreen` / `boundsInWindow` / `boundsInParent`）、状态族（`visibleToUser` / `importantForAccessibility` / `focused` / `accessibilityFocused` / `selected` / `checked` / `clickable` / `longClickable` / `scrollable` / `editable` / `password` / `heading` / `canOpenPopup`）。

### 第五步：滚动到扫描完

列表类界面一屏装不下，必须配合滚动动作：

```kotlin
fun exhaustList(root: AccessibilityNodeInfo) {
    var anchor: String? = null
    do {
        dumpNode(root, 0)
        val sig = root.textSignature()           // 自己定义：首末可见节点指纹
        val stable = (sig == anchor)
        anchor = sig
        // 新式方向动作（API 34+），旧机用 ACTION_SCROLL_FORWARD
        val scrolled = root.performAction(
            AccessibilityNodeInfo.ACTION_SCROLL_IN_DIRECTION, bundleOf(
                ACTION_ARGUMENT_DIRECTION_INT to AccessibilityService.SCROLL_AXIS_DOWN))
    } while (scrolled && !stable)
}
```

- `isScrollable` 只是「声明可滚」；滚不滚得动以 `performAction` 返回值为准（false = 到底）。
- 滚动后**先等下一条 `TYPE_VIEW_SCROLLED` / `TYPE_WINDOW_CONTENT_CHANGED`**（它会作废缓存）再拉节点，否则拉到旧缓存。滚动期间框架会主动停预取（`isWindowScrolling`），扫描器同样别在滚动中拉树。

## Compose 应用的扫描要点

| 现象/需求 | 机理 | 扫描器对策 |
|---|---|---|
| 整个页面只有少数节点 | `mergeDescendants` 合并 | 以合并后节点为准；文本在合并节点上，不在叶子 |
| 节点 id 巨大（≥10 亿） | role/contentDescription 假节点偏移 | 当普通节点处理 |
| 看不见明显控件但有遮挡关系 | Region 遮挡剪枝（`adjustedBounds`） | `boundsInScreen` 已是「可见未遮挡区域」，直接用 |
| `viewIdResourceName` 全 null | testTag 默认不导出 | 应用侧开 `SemanticsPropertiesAndroid.testTagsAsResourceId`；否则退回 text/className 定位 |
| className 是 `android.view.View` 大杂烩 | Compose 默认类名推导（Text/TextField/Role 映射） | 用 `text`+`clickable`+`scrollable` 组合判定，别迷信 className |
| 滚动容器显示为 ScrollView | 迎合 TalkBack 的伪装 | 对扫描无害，反而好用（isScrollable + 方向动作可用） |
| 内嵌 AndroidView「看不见」 | a11y 开启时 holder `isVisibleToUser=false` | 换 `FLAG_INCLUDE_NOT_IMPORTANT_VIEWS`/UIAutomator 通道交叉验证 |
| 页面动画中节点抖动 | 语义 diff 合成事件、100ms 批处理节流 | 扫描节奏 ≥ 节流间隔，或以 `TYPE_WINDOW_STATE_CHANGED` 为准 |

## 场景变化的监听速查（纯服务、不改 framework）

需求形态：view/compose 的 visible/enabled/contentDescription/clickable 变化、activity resume/pause、addView/overlay、multiwindow/SCVH。以下事件面全部在 main 分支逐符号核验。

::::: {.callout .info}
**总纲：** 纯 AccessibilityService 能覆盖大部分场景，但有三个**硬盲区**——`removeAllViews`/`removeViews` 完全静默、窗口失焦与 activity pause 无 app 侧事件、`FLAG_NOT_TOUCHABLE` 的 overlay 不进窗口表。公式 = **事件触发 + 窗口表 diff + 心跳兜底重扫**，细粒度判定一律以 `refresh()` 后的节点字段为准。
:::::

### View 属性与结构变化（下表 WCC = `TYPE_WINDOW_CONTENT_CHANGED`）

| 变化 | 事件信号 | 出处 |
|---|---|---|
| `setVisibility` | WCC（`SUBTREE` 或 `UNDEFINED`）；pane 视图转 `TYPE_WINDOW_STATE_CHANGED` + `PANE_APPEARED`/`PANE_DISAPPEARED` | `View.setFlags` 的 VISIBILITY_MASK 分支 |
| `setEnabled` | WCC，`contentChangeTypes` 同时含 `ENABLED(1<<12)` 与 `UNDEFINED`（节流后 OR 在一起） | `View.setEnabled` |
| `setClickable`/`setLongClickable` | WCC（`UNDEFINED`；includeForAccessibility 语义翻转时 `SUBTREE`） | `View.setFlags` 的 CLICKABLE 分支 |
| `setContentDescription` | WCC + `CONTENT_CHANGE_TYPE_CONTENT_DESCRIPTION`；AUTO 模式首次设非空会先升 important 再发 `SUBTREE` | `View.setContentDescription` |
| `ViewGroup.addView` / `removeView` | WCC + `SUBTREE`（child 为 GONE 时不发） | `ViewGroup.addViewInner` / `removeViewInternal` |
| `removeAllViews` / `removeViews` | **无任何事件（盲区 1）** | `ViewGroup.removeViewsInternal`（grep 零通知） |
| 窗口获得焦点 | `TYPE_WINDOW_STATE_CHANGED`（toast 除外）+ 焦点节点 `TYPE_VIEW_FOCUSED` | `ViewRootImpl.handleWindowFocusChanged` → `maybeFireAccessibilityWindowStateChangedEvent` |
| 窗口失去焦点 | **无事件** | 同方法 else 分支（源码注释明示） |
| activity resume/pause | **无生命周期事件**；resume 拿焦点的派生信号见上两行；pause 但仍可见只丢窗口 active/focused 位 | `Activity.java` 全文无发送点 |

事件**不可当细粒度事实源**：`ViewRootImpl.SendWindowContentChangedAccessibilityEvent` 会把变化按公共祖先换源归并，`mChangeTypes` 的各位还会 OR 到一起——所以一条 WCC 可能代表一批混合变化。

### Compose 属性事件映射（`AndroidComposeViewAccessibilityDelegateCompat` 逐 key diff）

| SemanticsProperties key | 事件 + changeTypes |
|---|---|
| `ContentDescription` | WCC + `CONTENT_CHANGE_TYPE_CONTENT_DESCRIPTION` |
| `StateDescription` / `ToggleableState` / `Error` / `ProgressBarRangeInfo` | WCC + 各自专属 type，**并追加一条 `UNDEFINED`**（b/192295060 workaround） |
| `EditableText` | `TYPE_VIEW_TEXT_CHANGED`（差分 fromIndex/removedCount/addedCount） |
| **非编辑态 `Text` 及未列属性** | WCC + `UNDEFINED` 兜底——**无法从事件区分**是 text 还是其它 |
| `Focused` | `TYPE_VIEW_FOCUSED` + WCC |
| `PaneTitle` | `TYPE_WINDOW_STATE_CHANGED` + `PANE_TITLE`/`PANE_APPEARED`/`PANE_DISAPPEARED` |
| 结构（子增删） | WCC + `SUBTREE`（**100ms 批合并**，事件发在最近 merging 祖先 id 上） |

Compose 侧三条关键纪律：一，属性事件**没有节流**（源码留有 TODO b/176105563）；二，`lazy` 列表回收复用时会**重新生成 `SemanticsNode.id`**（发生在 `LayoutNode.onReuse`）——跨滚动别拿 nodeId 当稳定 key，改用 text+bounds+className 做指纹；三，被遮挡/未 placed 的节点根本不进 diff 集（`getAllUncoveredSemanticsNodesToIntObjectMap`），它们的变化没有事件。

### 窗口级、多屏与 SCVH

- `getWindows()` 的数据源是 **SF 的输入窗口信息**（`AccessibilityWindowsPopulator`，继承 `WindowInfosListener`），过一道滤：要可见、非 CLONE、**touchableRegion 非空**、frame 非空；完全被遮挡的窗口也剔掉（判据在 `windowMattersToAccessibilityLocked`）。`TYPE_APPLICATION_OVERLAY` 只要可见可触摸就会进表（映射成 `TYPE_SYSTEM`）；但**加了 `FLAG_NOT_TOUCHABLE` 的 overlay 进不来（盲区 2）**。
- 窗口集的变化 diff 出来就是 `TYPE_WINDOWS_CHANGED`（`sendEventsForChangedWindowsLocked` + `AccessibilityWindowInfo.differenceFrom`，能报 ADDED/REMOVED/BOUNDS/FOCUSED/ACTIVE/PARENT/CHILDREN 等）。**可见不等于焦点**：分屏两侧都在表里，差别只在 focused/active 位；焦点翻转必然伴随一条 `TYPE_WINDOWS_CHANGED`，而不是静默改 `getRootInActiveWindow` 的指向——所以「当前屏可扫全集」直接定义为 `getWindows()` / `getWindowsOnAllDisplays()` 的结果，focus 事件只用来更新前台元数据。
- **SCVH 嵌入窗口被刻意从 `getWindows()` 里剔掉**（`windowMattersToAccessibilityLocked` → `isEmbeddedHierarchyWindowsLocked` 查 `mHostEmbeddedMap`）；但它的事件照常出进程（`AccessibilityManager.sendAccessibilityEvent` 直连 AMS 的 binder，不经 WMS）。**扫描入口是 host 窗口树**：`SurfaceView.onInitializeAccessibilityNodeInfoInternal` 会把 leash child 挂进节点树（`info.addChild(leashToken)`），顺着这个 child 继续遍历，就是嵌入侧的树。
- 语音可访问扩展踩过的三个坑，在纯服务侧各有一条等价对策：①「注册跟窗口可见、投递跟窗口焦点」的错位（同屏浮窗 miss）——对策是可扫集合用 `getWindows()` 全集；②「页面切走热词仍在册」——机理是 GONE/被遮挡但仍 attached 时 Compose 照发 WCC，对策是 diff 前先判 `node.isVisibleToUser`；③ 派发拒 `!isShown`——对策是动作前一律 `refresh()`，返回 false 就放弃该节点。

### 三个总闸门（所有事件的前提）

1. 进程内 `AccessibilityManager.isEnabled()`（有启用的服务）——服务上线前后 app 事件行为会变。
2. View attached（`mAttachInfo != null`）——树首次 attach 不补发历史事件，服务侧必须主动拉一次全量建基线。
3. 节点级：Compose 被遮挡/未 placed 的节点不进 diff 集。

### 推荐事件面与处理骨架

```kotlin
// serviceInfo 收敛（比 TYPES_ALL_MASK 省流量，够场景监听用）
eventTypes = TYPE_WINDOW_STATE_CHANGED or TYPE_WINDOW_CONTENT_CHANGED
    or TYPE_WINDOWS_CHANGED or TYPE_VIEW_FOCUSED or TYPE_VIEW_SCROLLED
notificationTimeout = 100        // 对齐 Compose 100ms 批
flags = FLAG_RETRIEVE_INTERACTIVE_WINDOWS or FLAG_REPORT_VIEW_IDS
    or FLAG_INCLUDE_NOT_IMPORTANT_VIEWS

// 骨架：事件 = 触发器，事实 = refresh 后的节点/窗口字段
when (event.eventType) {
    TYPE_WINDOW_STATE_CHANGED, TYPE_WINDOWS_CHANGED -> rebuildBaseline()
    TYPE_WINDOW_CONTENT_CHANGED ->
        event.source?.takeIf { it.isVisibleToUser }?.let { diffSubtree(it) }
    TYPE_VIEW_SCROLLED -> /* 等缓存作废后再拉树，见 5.2 第三步 */
}
```

外加 1~2s 心跳兜底重扫，覆盖盲区 1（`removeAllViews` 静默）与盲区 2（NOT_TOUCHABLE overlay 抓不到、只能发现「结果不对」）。事件合并/去抖/节流意味着**单条事件的 changeTypes 不可靠**：拿到触发就 diff，别解析事件还原发生了什么。

### 动画场景：中间帧零事件，靠静默判定（quiescence）

| 动画类型 | 事件面（main 实测） | 处理 |
|---|---|---|
| **View 属性动画**（ViewPropertyAnimator/ObjectAnimator 打 translation/alpha/scale/rotation） | **中间帧一条事件都没有**：`setAlpha`/`setTranslationX` 走 `invalidateViewProperty` 只触发 invalidate/render，无任何 a11y 调用；`android/animation/` 整包 grep 零 AccessibilityEvent 引用 | 属性动画进行中的界面本就不该扫。等终态锚点（布局稳定的 WCC 或页面切换的 `TYPE_WINDOW_STATE_CHANGED`）再 diff |
| **布局动画**（LayoutTransition、Compose `animateContentSize`、共享元素） | View 侧子 add/remove → WCC+`SUBTREE`；Compose bounds 变化进 **100ms 批**，合并成最近公共祖先上一条 SUBTREE——View 侧节流常量同值（`ViewConfiguration.SEND_RECURRING_ACCESSIBILITY_EVENTS_INTERVAL_MILLIS = 100`） | ≤10Hz SUBTREE 风暴 + `scrollDelta` 归零 → **静默判定**：WCC 后 300~500ms 无新事件才做 diff；diff 出的 bounds 是中间值，终态判定要再 `refresh()` |
| **页面切换动画** | 动画结束新页面拿焦点 → 一条 `TYPE_WINDOW_STATE_CHANGED` | 以 STATE 事件为准扫全量，忽略动画期间的 WCC |

Compose 侧 `alpha=0` 在语义判定里即隐藏（不进可见集）：淡出动画不需要区分「动画中」与「已消失」。

### 列表滚动：SCROLLED 是「作废缓存」，不是「去扫描」

事件面两层，`View.onScrollChanged` / Compose scroller 自动发、无需 app 配合：

- **`TYPE_VIEW_SCROLLED`**（带 `scrollDeltaX/Y`）：`View.onScrollChanged` → `postSendViewScrolledAccessibilityEventCallback` 每次滚动都发（fling 一帧一条，高频）。
- **WCC+`SUBTREE`**：Compose 只发 scroller 单条并**刻意抑制每个子项的 bounds 事件**；View 侧走 `notifySubtreeAccessibilityStateChangedIfNeeded` 归并到祖先。

纪律：

1. **滚动中绝不拉树**——框架自己都在滚动中停预取（`isWindowScrolling` 门，`AccessibilityInteractionClient` 会作废滚动中窗口的预取结果），拉了也是脏的。
2. SCROLLED 只置该窗口 dirty 位，不触发任何 IPC。
3. 等滚动静默（连续 SCROLLED 停止 + quiescence 超时）后做一次全量快照 diff。
4. 主动翻页用**主动驱动**（5.2 第五步 exhaustList 模式）：`performAction(ACTION_SCROLL_FORWARD)` → 等 SCROLLED 静默 → dump → 指纹比对，服务自控节奏、零轮询。
5. lazy 复用换 `SemanticsNode.id`：滚动前后按 text+bounds+className 做行指纹，id 变化 ≠ 内容变化，否则每次滚动都误报「全表更新」。

### 必须手动/周期触发的场景（无事件，清单收口）

| 场景 | 为什么没事件 | 触发方式 |
|---|---|---|
| **基线建立**：服务连上 / 新窗口首见 attach | attach 不补发历史事件 | `TYPE_WINDOW_STATE_CHANGED`/`TYPE_WINDOWS_CHANGED` 首见该窗口时主动拉一次全量 |
| `removeAllViews`/`removeViews` | framework 静默（盲区 1） | 心跳兜底 |
| `FLAG_NOT_TOUCHABLE` overlay | 不进 `getWindows()`（盲区 2） | 心跳 + 结果对不上时的排查项 |
| **纯自绘内容**（Canvas 每帧重绘、不动属性不改语义：时钟、自绘进度条） | a11y 事件 =「app 尽力通知」，绘制层变化零通知 | **唯一真正解不了的**：只能周期重扫，或 app 侧补 `sendAccessibilityEvent` |
| View 属性动画进行中 | setter 无 a11y 副作用 | 等终态锚点，无需轮询 |
| Compose 被遮挡/未 placed 节点 | 不进 diff 集（总闸门 3） | 心跳兜底 |
| 失焦 / pause | app 侧零事件（盲区 3） | 系统侧窗口表 focused/active diff 有信号，够用 |

### 事件差分分层（性能口径）

| 输入 | 动作 | 稳态频率 |
|---|---|---|
| `TYPE_WINDOW_STATE_CHANGED` / `TYPE_WINDOWS_CHANGED` | 全量基线重建 | 低频（页面/窗口切换） |
| `TYPE_WINDOW_CONTENT_CHANGED` | 只 `refresh()` + diff `event.source` 子树（框架已归并到 ≤10Hz/条；服务侧对同一 source 再 debounce 200ms） | 中频 |
| `TYPE_VIEW_SCROLLED` | 只置窗口 dirty 位，不 IPC | 高频、纯标记 |
| 心跳 1~2s | 只做结构指纹（树深/子数/text 哈希），指纹变了才细扫 | 恒定低频 |

成本边界：一次 `refresh()` = 一条 binder + 对端主线程一次 preflight，而且事件差分的范围天然锁在「事件源子树」里。只要不做全树 `findAccessibilityNodeInfosByViewId`、不在 SCROLLED 上拉树，稳态开销就是每秒个位数的子树 diff；`notificationTimeout = 100` 与框架的两个 100ms 节流对齐即可。

## 陷阱清单

| 陷阱 | 机理 | 对策 |
|---|---|---|
| 拉到陈旧数据 | `AccessibilityCache` 命中就不发 IPC | 事件到达后先让缓存自然失效；关键节点 `refresh()` |
| 整树拉取超时 | 单点查询 5s 上限、预取仅 50 节点 | 分窗口/分屏拉；别指望一次 `DESCENDANTS_BREADTH_FIRST` 全量 |
| 主线程忙时扫描卡 | 节点快照在 App 主线程生成 | 接受异步性；扫描线程独立，null 重试 |
| 服务收不到事件 | `packageNames` 限定/闸门过滤 | 留空 = 全包；`dumpsys accessibility` 看 `mEventTypes` |
| `getRootInActiveWindow` 为 null | 活动窗口未就绪/无窗口 | 用 `getWindows` + `window.root` 兜底 |
| 开服务拖慢全局 UI | 事件全量下发（`TYPES_ALL_MASK`） | 事件面收敛到 STATE/CONTENT_CHANGED；`notificationTimeout` 调大 |
| 权限被拒 | capability/flag 未声明或用户未勾 | `serviceInfo` 回读自检，缺项引导用户开启 |
| 用户隐私红线 | 能读全系统 UI 内容 | 采集最小化、明示用途；Play 商店对 a11y API 滥用审核严格 |

## 验证手段

- 开服务：`adb shell settings put secure enabled_accessibility_services com.pkg/.UiScanService && adb shell settings put secure accessibility_enabled 1`
- 看状态：`adb shell dumpsys accessibility`（bound 服务、eventTypes、三条 window id、窗口表全在里面）
- 单测通道：`am instrument` + UiAutomation（免勾选，`getRootInActiveWindow` 同款 API）
- 现成参考：厂商实现里的 Compose 虚拟树扫描器（监听 `TYPE_WINDOW_CONTENT_CHANGED` 驱动重扫）与 `ViewRootImpl` 的事件扩展，就是「事件驱动 + 虚拟树遍历」的工程化样例。

# 风险与边界

:::: {.callout .danger}
无障碍服务是**全系统 UI 内容的读取能力**，仅次于屏幕共享的最强隐私面之一。扫描器产品化必须：能力最小化（不开的 capability/flag 不声明）、采集数据最小化、用户显式知情；滥用会被 Play 商店下架、企业策略（`PolicyWarningUIController`）拦截。
::::

:::: {.callout .warn}
本源码基准为纯 AOSP；厂商树对 `ViewRootImpl` 事件链有语音可访问扩展（content-changed 触发 `VoiceManager`），与纯 AOSP 在 content-changed 事件语义上有差异——跨树移植扫描器时先用 `git diff` 摸清这些点。
::::

- 性能边界：无服务时零成本；有服务时 App 每窗口一个 `AccessibilityInteractionConnection` + 事件按 relevance 过滤。扫描器自身要控制扫描频率（对齐 100ms 级节流）。
- 正确性边界：快照协议决定了「读到的永远是过去」；要强一致只能 `refresh()` + 重试。
- 多屏边界：被 `ProxyManager` 代理的 display 走代理进程，扫描器在该屏拿到的窗口集可能不完整。

# 源码路径参考

基准：Android 16（AOSP）；路径前缀均相对 `frameworks/base/`。

| 主题 | 路径与符号 |
|---|---|
| AMS 中枢 | `services/accessibility/java/com/android/server/accessibility/AccessibilityManagerService.java`（`sendAccessibilityEvent`、`updateServicesLocked`、`registerUiTestAutomationService`） |
| 服务连接 | 同目录 `AbstractAccessibilityServiceConnection.java`（`notifyAccessibilityEvent`、`getRelevantEventTypes`）、`AccessibilityServiceConnection.java`（`bindLocked`） |
| 安全策略 | `AccessibilitySecurityPolicy.java`（`canRegisterService`、`canGetAccessibilityNodeInfoLocked`、`canRetrieveWindowsLocked`） |
| 窗口跟踪 | `AccessibilityWindowManager.java`（`DisplayWindowsObserver`、`startTrackingWindows`） |
| 输入注入 | `AccessibilityInputFilter.java`、`MotionEventInjector.java`、`SystemActionPerformer.java`、`gestures/` |
| UiAutomation | `core/java/android/app/UiAutomation.java`、`UiAutomationConnection.java`、services 侧 `UiAutomationManager.java` |
| 服务侧 API | `core/java/android/accessibilityservice/`（`AccessibilityService.java`、`AccessibilityServiceInfo.java`、`GestureDescription.java`） |
| 客户端 API | `core/java/android/view/accessibility/`（`AccessibilityInteractionClient.java`、`AccessibilityCache.java`、`AccessibilityNodeInfo.java`、`AccessibilityNodeProvider.java`、`AccessibilityWindowInfo.java`） |
| App 侧实现 | `core/java/android/view/`（`ViewRootImpl.java`、`AccessibilityInteractionController.java`、`View.java`） |
| Compose 侧 | `androidx` 仓库 `compose/ui/ui/src/androidMain/kotlin/androidx/compose/ui/platform/AndroidComposeViewAccessibilityDelegateCompat.android.kt` 等 |
| 场景监听触发面 | `core/java/android/view/View.java`（`setFlags` a11y 块、`notifyViewAccessibilityStateChangedIfNeeded`）、`ViewGroup.java`（`addViewInner`）、`ViewRootImpl.java`（`handleWindowFocusChanged`、`SendWindowContentChangedAccessibilityEvent`）；system_server 侧 `services/core/java/com/android/server/wm/AccessibilityWindowsPopulator.java`、`services/accessibility/.../AccessibilityWindowManager.java`（`sendEventsForChangedWindowsLocked`、`windowMattersToAccessibilityLocked`）；SCVH 入口 `core/java/android/view/SurfaceView.java`（`onInitializeAccessibilityNodeInfoInternal`） |
| 滚动/动画触发面 | `core/java/android/view/View.java`（`onScrollChanged` → `postSendViewScrolledAccessibilityEventCallback`；`setAlpha`/`setTranslationX` 走 `invalidateViewProperty`，无 a11y 副作用）、`ViewConfiguration.java`（`SEND_RECURRING_ACCESSIBILITY_EVENTS_INTERVAL_MILLIS = 100`）；Compose 侧滚动事件 100ms 批与子项抑制（`SemanticsOwner`） |

# 变更记录

| 日期 | 版本 | 说明 |
|---|---|---|
| 2026-10-30 | v1.0 | 初稿：合并三篇调研 + AOSP 源码核验，新增「UI 扫描器实现」整章 |
| 2026-10-30 | v1.1 | 按 AOSP `frameworks/base` 逐符号复核修订：`getRelevantEventTypes` 改为条件叠加口径；`isAccessibilityTool` 修正为 XML 属性（无 flag 常量）；UiAutomation 注册落点与自动 flags 补全；厂商语音扩展的归属改为「厂商树/WIP 分支，AOSP 为纯上游」 |
| 2026-10-30 | v1.2 | 新增「场景变化监听速查」整节：View/Compose 属性变化事件面、activity resume/pause、addView/overlay、multiwindow/SCVH 的信号与三大硬盲区（removeAllViews 静默、失焦/pause 无事件、NOT_TOUCHABLE overlay 不进窗口表）+ 心跳兜底与处理骨架；main 分支三路并行逐符号核验 |
| 2026-10-30 | v1.3 | 5.4 追加动画/滚动/手动触发三小节：View 属性动画中间帧零事件（`invalidateViewProperty` 无 a11y 路径）、quiescence 静默判定、SCROLLED 作废缓存语义与滚动纪律、无事件场景收口清单（含纯自绘内容唯一无解项）、事件差分分层性能口径 |
| 2026-11-27 | v1.4 | 叙述可读性改写：流程/要点段拆短句、补主语，术语首次出现处顺带点明含义；全部事实、类名/方法名、表格、图与代码不变 |
