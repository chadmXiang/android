---
title: "10 - Android 窗口对象如何串联：Window、ViewRootImpl、Session 与 WindowState"
date: "2026-11-27"
summary: "跟着同一个 Activity 窗口走全程：客户端 PhoneWindow/DecorView/ViewRootImpl 怎么长出来，W 和 Session 怎么跨界，服务端 WindowState 怎么落账，之后 Surface、输入和反向窗口事务怎么更新，退出时又按什么顺序撤账；本地数组与 WMS 的几份索引怎么对上、各种 token 各管什么，再对照 Dialog/Popup/overlay/嵌入的区别，提醒别把对象数量当成全局 1:1。"
status: "评审中"
version: "v1.3"
author: 我
---

**Transition 系列总入口**：[从应用启动到动画收尾的全链路导航](../android-transition-end-to-end-guide.html)。
本篇负责窗口建立与退出阶段：串联客户端 ViewRootImpl、Session 和服务端 WindowState，区分注册、绘制与撤账。

::: {.callout .info}
**源码基线**：Android 16。下文的文件路径都省掉 `frameworks/base/` 前缀（native 侧例外），用 `类名.方法名` 定位。实际字段、索引和回调一律按当前核对过的实现解释，不把历史版本里的类/方法直接拼进来；厂商差异单独列出。本文未做实机窗口/渲染/死亡实验。**范围**：主体讲通过 WMS `Session.addToDisplayAsUser` 添加的普通 View 窗口；windowless 嵌入、纯 native 图层和销毁过程中的暂存窗口只作为边界另列，不把这套局部映射当成全系统 1:1 定律。前置阅读：[04 应用启动](04_Android_应用启动全流程.html)、[07 Task 管理](07_Android_WMS_Task_管理机制.html)、[08 一帧渲染](08_RenderThread_一帧渲染.html)、[09 Layer](09_Android_Layer_概念.html)。
:::

# 主线一：沿一个 Activity 窗口看对象怎样长出来

这篇用同一个窗口从头贯穿到尾，不把“Window”“token”混成一个对象。先约定记号：A 是服务端 ActivityRecord 的 activity token，D 是客户端 DecorView，R 是 ViewRootImpl，W 是 R 持有的 IWindow Stub，WS 是服务端 WindowState。A 和 W 都是 Binder 身份，但用途不同；D、R、WS 则各自住在自己进程的 Java 世界里，跨进程没法直接比较“是不是同一个对象”。

## Activity已存在，不代表客户端窗口已注册

system_server 这边先有 ActivityRecord 和它的 Token。之后 LaunchActivityItem 把 A 传给 app 进程；app 侧的 ActivityClientRecord 保存这个 token，performLaunchActivity 再通过 activity.attach 把它继续传进 Activity。注意客户端拿到的是 Binder 身份 A 的代理，不是 ActivityRecord 那个 Java 对象本身。

Activity.attach 会创建 PhoneWindow 并调用 Window.setWindowManager，把 A 存成 mAppToken。PhoneWindow 管的是主题、Decor、布局容器和窗口回调。但要注意时序：此刻并不会因为 new 了一个 PhoneWindow，就顺手创建这个主窗口的 ViewRootImpl 或服务端 WS。服务端这时可能已经挂着 starting window，但那也不是这个客户端 Decor 的主窗口账。

setContentView 通常走 installDecor，创建/安装 DecorView 和 content parent，把应用内容装进本地的 View 树；getDecorView 也能按需触发安装。**有内容树 D，和 D 已经向 WMS 注册，是两个不同的时点。**所以不能从“Activity.onCreate/setContentView 已执行”就推断 mWindowMap 里已经有这个主窗口。

## WindowManagerImpl是带上下文的入口，不是窗口实体

从 Context 拿到的 WindowManager 入口，是 SystemServiceRegistry 创建的 WindowManagerImpl。PhoneWindow 还可以通过 createLocalWindowManager 另建一个，并带上 mParentWindow；Activity 的这个管理器因此能携带本 Activity 的窗口上下文和 app token。

不同的 Context、display 和 PhoneWindow 可以各有自己的 WindowManagerImpl，但它们最终都委托给同一个进程里的 WindowManagerGlobal。**拿一次 WindowManager，不等于建了一份 ViewRootImpl，也不等于打开了一份 Session。**这几样东西各管一层：WindowManagerImpl 是 API 入口，WindowManagerGlobal 是进程级窗口列表，ViewRootImpl 是单个窗口的根控制器，Session 是跨界请求接口。

WindowManagerImpl.addView 先跑 applyTokens，再把 View、LayoutParams、display/user 和 parentWindow 一起交给 Global。applyTokens 的默认 token 规则和 Window 的 adjustLayoutParamsForSubWindow 是两道各有条件的规则，不是“一律填 activity token”；后面会按窗口 type 逐项拆开。

## 首次显示的resume分支，才把Decor交给addView

ActivityThread.handleResumeActivity 先把生命周期相关的事做完，然后在满足“首次建窗口、未结束、预计可见”等条件时，取出 PhoneWindow/Decor 和参数，把主窗 type 设成 TYPE_BASE_APPLICATION，调用 wm.addView。已经 mWindowAdded 的窗口再次 resume，不会重复新建根。

所以“onResume 回调”和“窗口 add”是两回事，不能合并；onResume 也不是所有窗口的唯一创建点。Dialog、Popup、overlay 各有自己的添加时机，已有窗口被复用时又会跳过新建。窗口对象生灭多少次，没法从 Activity Java 对象的数量机械推出来。

## Global先建R并记本地账，服务器还可能没有WS

普通 add 分支会创建 R。Global 把账记在三个平行的本地数组里：mViews[i]=D、mRoots[i]=R、mParams[i]=窗口参数。查重先看是不是同一个 View 对象，不是拿 activity token 做单窗查重。如果这个 View 正在 mDyingViews 里，可以先让旧 root 走完 doDie；正常的重复添加则直接拒绝。

原样摘录，来自WindowManagerGlobal.addView：

```java
            if (windowlessSession == null) {
                root = new ViewRootImpl(view.getContext(), display);
            } else {
                root = new ViewRootImpl(view.getContext(), display,
                        windowlessSession, new WindowlessWindowLayout());
            }

            view.setLayoutParams(wparams);

            mViews.add(view);
            mRoots.add(root);
            mParams.add(wparams);
```

Global 最后调用 root.setView。**本地数组加进去了，并不证明服务器那边已经 addWindow 成功**；setView 注册失败抛异常时，还会回头清掉这次本地添加。数组只是客户端自己的管理索引，不是把服务端 mWindowMap 复制到 app 一份。

## R生成自己的W；默认Session则按进程复用

R 构造时会生成 mWindow=new W(this)。W 继承 IWindow.Stub 并弱引用 R；它跨界之后代表这个窗口的身份，也是服务端回调落回来的落点。View.AttachInfo 构造时就把 mWindowToken 设成了 window.asBinder()——也就是 W，而不是服务器以后返给它的 activity token A。

普通 R 用 WindowManagerGlobal.getWindowSession 拿会话；静态缓存是空的，才通过 IWindowManager.openSession 新开一个默认会话。创建时传入的是 IWindowSessionCallback，不是 A、W，也不是 app 的 View。服务端 Session 的身份信息从 Binder 调用方取：UID/PID、关联窗口进程控制器，以及从包名到 onWindowAdded 等步骤的初始化；不是客户端报什么名字就当什么安全身份。

多个 Activity/Dialog/Popup 的 R 可以共用这条默认 Session。显式另开会话、或 windowless 注入本地受理接口，是例外情况，所以不能把“默认缓存”说成“一个 PID 只有一个 Session”的硬定律。**三者粒度不同：Session 识别请求通道/所属会话，W 识别单个窗口，A 识别这个窗口挂在哪个 Activity 名下。**

AttachInfo 里的 W 早就存在了，但这不等于 View 已经 attach。setView 成功后先 assignParent；要到首次遍历时，AttachInfo 才会分发到整棵 View 树。在那之前，View.getWindowToken 仍可能返回 null。

## 参数进服务器：W找单窗，A找归属

主应用窗口的空 attrs.token 通常由 parent PhoneWindow 的 adjustLayoutParamsForSubWindow 补成 mAppToken=A。R.setView 复制参数，先把 requestLayout 排上队，然后带着同一个 W 和 attrs 调用 Session.addToDisplayAsUser。

服务器 addWindow 会逐项校验：会话、UID/用户、display、type、是否重复窗口、token。主应用窗口拿 attrs.token 去查 DisplayContent.mTokenMap，必须命中一个有效的 ActivityRecord/WindowToken；系统不会为陌生 token 自动创建 ActivityRecord。

创建 WS 之后，几个字段各记各的账：mClient 存 IWindow 身份，mSession 存服务端会话，mToken 存归属 Token，mActivityRecord 是这个 Token 的 ActivityRecord 视角。WMS 手里没有 D/R/PhoneWindow 的共享 Java 对象，更没有整棵 View 树。

注册关键原文：

```java
            // From now on, no exceptions or errors allowed!
            if (displayContent.mCurrentFocus == null) {
                displayContent.mWinAddedSinceNullFocus.add(win);
            }

            win.mSession.onWindowAdded(win);
            mWindowMap.put(client.asBinder(), win);
            win.initAppOpsState();
```

随后 addWindowInner 经 win.mToken.addWindow 把普通顶层 WS 放进归属 token 的窗口集合。子窗口不一样：它在 WindowState 构造期间就已经挂到 parentWindow，WindowToken.addWindow 对它会跳过、不重复加入。**所以服务端这边，单窗索引和容器父边不是同一件事：登记不同步做，用的 key 也不是同一个。**

## add成功是窗口登记检查点，不是最终绘制检查点

拿到 ADD_OKAY 之后，app 就持有了 InputChannel 客户端端点、初始 frame/insets 等信息，并建立起 receiver。根 View 也成功关联到了 R。但后面还有一串事没做完：首次遍历、同步 relayout、内容 Surface、renderer 连接、buffer 提交和 present，每一步都还有各自的条件。

add 的返回值里，没有同步 relayout 才有的那个独立内容 SurfaceControl 出参。服务端容器这时可能已经有图层，所以不能说“add 时毫无 Layer”；但也不能反过来断言这个普通窗口的内容层/producer 已经可以绘制。

::: {.diagram caption="同一Activity主窗口的生长：本地Root、服务端登记、内容目标是不同检查点"}
```mermaid
sequenceDiagram
    participant A as ActivityThread / Activity / PhoneWindow
    participant G as WindowManagerImpl / Global
    participant R as ViewRootImpl / W
    participant S as Session / WMS
    participant W as WindowState / Token
    A->>A: 接收activity token A<br/>attach/PhoneWindow/Decor内容树
    A->>G: 首次可显示分支addView(D, attrs)
    G->>G: 按type补归属token / 查重
    G->>R: 建R和W、AttachInfo<br/>登记mViews/mRoots/mParams
    R->>S: setView / addToDisplayAsUser(W, attrs)
    S->>W: 验证归属A、创建WS<br/>单窗map与容器边分别登记
    S-->>R: add结果 / 初始信息 / 可选InputChannel
    R->>R: receiver与assignParent<br/>首次遍历才分发View attach
    R->>S: 可见遍历同步relayout
    S-->>R: 原WS的内容SurfaceControl<br/>frames/config/insets
    R->>R: 绑定BLAST/Surface和renderer
    Note over A,W: 有Activity/Decor、Root、WS、内容Surface<br/>不是一个同时完成的事件
```
:::

# 主线二：怎样把“同一窗口”在不同账本里对上

## 客户端数组、窗口map、token map与input map

要找“同一个窗口”，得按各自的账本查。客户端从 D 找 R，查 Global 的本地 View 索引；服务器从请求携带的 W 找 WS，查 mWindowMap；从 attrs.token 找所属锚，查 DisplayContent.mTokenMap；从输入连接 token 找 WS，查 mInputToWindowMap。Layer/SurfaceControl 则是 SF 对象的控制引用，不能拿它代替上面任何一种 Binder 键。

同一个 Session 可以复用多个 W；同一个 ActivityRecord 可以聚合多个 WS；一个 WS 的内容下面又可以有多个图层。所以这里是一组关联，不是一个万能 windowId，也没有全局 1:1 的对象数量公式。

WMS 当前的 windowForClient(session, client) 不只查 W 对应哪个 WS，还会验证这个 WS 是否属于发起请求的 Session。查得到 Binder 身份，不等于会话/权限上可以随意操作。ActivityRecord.forToken 是服务器内部把代理转回本地弱 Token 的尝试，不是让 app 跨界拿到 ActivityRecord 实体的 API；addWindow 主线也不必经过这个辅助方法。

::: {.diagram caption="普通窗口身份分工：Session通道、W单窗key、所属token和输入连接不能互换"}
```mermaid
flowchart TB
    subgraph APP["客户端进程"]
        A["Activity / PhoneWindow<br/>mAppToken = A"] --> P["attrs.token<br/>按type补值"]
        V["根View D"] --> G["Global数组索引<br/>D / R / params"]
        G --> R["ViewRootImpl R"]
        R --> C["W / IWindow Stub<br/>AttachInfo.windowToken"]
        R --> Q["默认IWindowSession代理<br/>进程可复用"]
        R --> I["InputChannel客户端<br/>WindowInputEventReceiver"]
        R --> S["内容SurfaceControl引用<br/>BLAST / Surface"]
    end
    subgraph SERVER["system_server"]
        SES["Session<br/>UID/PID和添加窗口集合"] --> WS["WindowState WS<br/>mClient / mSession / mToken"]
        MAP["mWindowMap[W]"] --> WS
        TMAP["DisplayContent.mTokenMap[A]"] --> AR["ActivityRecord / WindowToken<br/>所属窗口集合"]
        AR --> WS
        IMAP["mInputToWindowMap[input token]"] --> WS
        WS --> AN["WindowStateAnimator<br/>内容层控制句柄"]
    end
    Q -.->|"会话Binder"| SES
    C -.->|"单窗Binder身份"| MAP
    P -.->|"主窗示例A"| TMAP
    I -.->|"连接token"| IMAP
    AN -.-> L["SF内容Layer<br/>不是ViewRoot/WS Java对象"]
    S -.->|"同一内容层的引用"| L
```
:::

图以主应用窗口为例。Popup 的 attrs.token 先拿父 W 去查 mWindowMap；匿名 overlay 的所属 token 又可能恰好就是它自己的 W。所以概念用途不同，不代表 Binder 值永远不同。

## Activity token与View.getWindowToken为何不是同一个

A来自服务端ActivityRecord.Token，经LaunchActivityItem到Activity/PhoneWindow。W来自R构造，是这个客户端窗口的IWindow Binder，分发到View.AttachInfo后被View.getWindowToken返回。

View.getApplicationWindowToken 名字里虽有 Application，但 panel 场景返回的是 mPanelParentWindowToken，其他情况返回的也是自己的 W；**都不是 ActivityRecord.Token**。只有结合 WindowManager 参数 type 和补 token 的规则，才能知道这次 add 需要的是 A、父 W，还是非 Activity 所属的 token。

shareableActivityToken、window-context token 等还各有各的角色。名字长得像 token，不等于能替主窗当授权锚。所谓“把 token 传过去”，必须附上三件事：它从哪来、做什么用、接收方会去查哪张 map。

## Dialog：自己的PhoneWindow app token为空为何仍能添加

Dialog(context=Activity) 从这个 Context 拿到的是 Activity 的 WindowManagerImpl，client-side parentWindow 是 Activity 的 PhoneWindow。Dialog.show 添加自己的 Decor 时，普通 TYPE_APPLICATION 的空 token 可以由这个 parent 的 mAppToken=A 补齐。

所以 Dialog 自己 PhoneWindow.mAppToken 为空，和它能添加成功并不矛盾：关键是实际用的 WindowManager 入口上下文。Dialog 新建自己的 D/R/W/WS，通常共用默认 Session 和同一个 ActivityRecord。**注意 client-side parentWindow 不等于服务端 parentWindow**；只有 sub-window type 才会在服务器成为父 WS 下的子窗口。

## Popup：子窗口归属先找父W，再找父的Token

默认PopupWindow是TYPE_APPLICATION_PANEL。showAtLocation(View)取parent的getWindowToken；showAsDropDown取anchor的getApplicationWindowToken，得到父窗口W而不是A。

服务器在 mWindowMap 里用它找到 parent WS，再用 parent.mToken 给新 child 定归属。child 在构造期间就加入了 parentWindow；token.addWindow 对 child 直接返回，不再把它重复当作 token 的顶层 child。所以 Popup 有自己的 W/WS 和根，但父容器关系和普通 Dialog 不一样。

## Overlay：不同用途可恰好使用同一个W

当权限/type 校验允许新建 Token、而且没有已有归属或 window-context listener 时，服务器可以用 `attrs.token != null ? attrs.token : client.asBinder()` 构造 WindowToken。匿名 overlay 的 Token 值可以就是它自己的 W，同时被 mTokenMap 和 mWindowMap 用着——但两边对应的是不同对象、不同的索引用途。

这并不意味着 IPC 会自动回写客户端那个原本为空的 attrs.token，也不意味着 W 可以在任意窗口 type 下冒充 ActivityRecord。WindowManagerImpl.applyTokens 和 Window.adjustLayoutParamsForSubWindow 给空参数补值时，还有 parent/default/context 等条件；服务器最终仍然要校验。

# 主线三：注册以后，Surface、输入与反向更新怎么串

## relayout找到原WS，交的是内容层，不是整个窗口对象

可见窗口的首次遍历通常会同步 relayout：带上原来的 W 和 Session，找到原来那个 WS；不是每次请求都 new 一个 WindowState。服务器按需要经 createSurfaceControl/createSurfaceLocked 建立内容 BLAST layer，再把控制引用写进 outSurfaceControl。

这里要分三层：WindowState 继承的 mSurfaceControl 是窗口 container；WindowStateAnimator.mSurfaceControl 是内容 BLAST layer，它的 parent 是 window container；动画 leash 又可以插在其他控制节点之间。客户端 VRI.mSurfaceControl 接的是**内容层引用**，不是服务端 container 的 Java 对象。

当前的 WindowStateAnimator 直接持有内容句柄；仓库里不存在独立的 WindowSurfaceController 承载类。历史 callsite 字符串不能证明这个类现在还存在。

WMS输出内容控制引用的原文：

```java
        if (surfaceControl != null) {
            winAnimator.getSurfaceControl(outSurfaceControl);
            ProtoLog.i(WM_SHOW_TRANSACTIONS, "OUT SURFACE %s: copied", outSurfaceControl);

        } else {
            // For some reason there isn't a surface.  Clear the
            // caller's object so they see the same state.
            ProtoLog.w(WM_ERROR, "Failed to create surface control for %s", win);
            outSurfaceControl.release();
        }
```

getSurfaceControl 内部 copyFrom 的是同一个控制身份：不复制出新 Layer，也不会把句柄降级成“只能写 buffer 的只读钥匙”。客户端可以在允许的范围内做控制；真正的隔离靠窗口权限、受控结构和事务校验来约束。

## BLAST与Surface在客户端建立绘制目标

updateBlastSurfaceIfNeeded 面对同一个内容控制时，只更新队列的目标/尺寸/格式；内容控制换了，就销毁旧 BLAST、建立新队列。createSurfaceWithHandle 返回 Surface，mSurface.transferFrom 把 native producer 绑定到 VRI 长期持有的那个 Java 包装上；硬件 renderer 随后 initialize/updateSurface，并关联内容控制和队列。

这里的 Java/native BLAST 都在 app（或内容拥有者）进程里，没有搬进 SF 内部。三个名字也不能混用：SurfaceControl 是图层的控制引用，Surface 是 producer 的绘制目标，buffer 是一次产生的内容。

buffer 生产、BLAST 事务提交、SurfaceSyncGroup 就绪、finishDrawing 报告和 SF present，又是几个不同的里程碑。报告仍以原 W 找原 WS；seq 有请求/状态/输入/buffer 等好几套语义，不是所有数字都是同一帧的 ACK。

## 输入：客户端fd与服务器token map各自有用途

WindowState.openInputChannel 从 native 的 createInputChannel 拿到 client 端，copy 给 Binder 出参之后就把临时引用 dispose 掉；server 端由 InputDispatcher 的 Connection 保存。WindowState 长期保留的是 mInputChannelToken：用它登记 mInputToWindowMap 并写入 InputWindowHandle，而不是保留完整的 Java mInputChannel。

客户端 receiver 持有返回的 client channel，并挂到 Root 的 Looper 上。InputMonitor 填输入窗口信息时，也是分别用两个值：token=mInputChannelToken 和 windowToken=mClient.asBinder()；两者不是同一个连接 token 换了个名字。

dispose 掉服务器的临时 client 引用，不会撤销 server 端的 Connection。反过来，正常退出时必须先让 server 注销，再关 app 的 receiver 端，避免被当成 broken channel。

普通的 focus 通知走 FocusResolver/InputDispatcher 的 focus event，经 InputChannel 到 WindowInputEventReceiver.onFocusEvent，再经 VRI.windowFocusChanged/Handler/handleWindowFocusChanged 处理。**当前 IWindow 接口里没有 windowFocusChanged，不能套用旧的 W Binder 焦点回调**；WindowFocus 和 View 树内部 focused 的 View 也不是一一对应。

## resize/insets：运输按进程，最后定位按W

WindowState.reportResized 把 layout/config/insets 和同步要求汇总打包，通过 getProcess().scheduleClientTransactionItem 创建 WindowStateResizeItem(mClient,...)；控制权变化则对应 WindowStateInsetsControlChangeItem。并不存在“每种状态都独立一个 InsetsChangedItem”的通用结构，insets state 也是随 resize/relayout 一起交付的。

WindowProcessController.mThread 是进程级的 IApplicationThread，经 ClientLifecycleManager/ClientTransaction 运到 ActivityThread 的 EXECUTE_TRANSACTION。外层的运输按进程走，item 里的 IWindow 才负责选到单个窗口；一个进程开三扇窗，也不会因此有三个 ActivityThread。

item 把 WMS 持有的 mClient Binder 写回 owner 进程，再用 IWindow.Stub.asInterface 转回来；通常恢复出的就是原来那个本地 W。所以 WindowStateResizeItem.execute 里调用 window.resized，应该是**进程内调用**，不必再走一次“WMS 直接 Binder 到 W”。

原文：

```java
    @Override
    public void execute(@NonNull ClientTransactionHandler client, @NonNull IWindow window,
            @NonNull PendingTransactionActions pendingActions) {
        Trace.traceBegin(Trace.TRACE_TAG_WINDOW_MANAGER, "windowResized");
        try {
            window.resized(mLayout, mReportDraw, mForceLayout, mDisplayId, mSyncWithBuffers,
                    mDragResizing);
        } catch (RemoteException e) {
            // Should be a local call.
            // An exception could happen if the process is restarted. It is safe to ignore since
            // the window should no longer exist.
            Log.w(TAG, "The original window no longer exists in the new process", e);
        }
        Trace.traceEnd(Trace.TRACE_TAG_WINDOW_MANAGER);
    }
```

W 弱引用 R，并用 TransactionListener 标记 item 的来源；只有来源与 Root Looper 两个条件都符合，才直接 handleResized/handleInsetsControlChanged，否则发消息到 R 自己的 Handler。不能把“窗口事务已经在 ActivityThread 执行”推成“所有 ViewRoot 都在这个 Looper 上”。

showInsets/hideInsets 等仍然有 mClient 直接调用；**这里只讲现代 resize/control 主链，不能推广成所有回调都走 ClientTransaction**。frame/insets 的源裁决、客户端状态更新、View 布局和实际呈现，也不是同时完成的。

::: {.diagram caption="反向更新按IApplicationThread运输、W本地定位；输入焦点是独立通道"}
```mermaid
sequenceDiagram
    participant W as WindowState / WMS
    participant P as WindowProcessController / ClientLifecycleManager
    participant A as app ActivityThread
    participant R as app W / ViewRootImpl
    participant I as InputDispatcher / InputChannel
    W->>P: reportResized / 控制变化<br/>item携单窗mClient身份
    P->>A: 按进程调度ClientTransaction
    A->>R: item恢复owner本地W<br/>execute调用resized等
    R->>R: 按来源/Looper直接处理<br/>或转Root Handler
    R->>R: 更新frames/insets/config<br/>按需layout/draw
    opt 普通窗口焦点变化
        I->>R: focus event经InputChannel<br/>onFocusEvent → windowFocusChanged
        R->>R: Handler分发窗口焦点
    end
    Note over W,R: 不是服务端直接修改Java View<br/>也不是所有回调统一走W Binder
```
:::

# 退出与复用：哪些对象先消失，哪些可以暂存

## remove请求、本地detach、服务端最终撤账是三个边界

Global.removeView 按 D 找到 R 并让它 die。非 immediate、或正处于 traversal 时，会发 MSG_DIE 延后处理；本地数组和 mDyingViews 里因此可能暂存到 doRemoveView 才清。View 的 parent 已清、或已进入 dying，既不等价于它还活跃，也不自动等价于泄漏。

doDie/detach 清掉 View、renderer、Surface/BLAST 和队列，再调用 Session.remove(W binder)，**之后才 dispose 输入 receiver**。服务端的顺序是：removeClientToken 先经 windowForClient 验证 W 和 Session，removeIfPossible 先注销输入连接；退出动画允许时设置 removeOnExit，把 WS 和 surface 先保下来。

最终要等 removeImmediately 和 postWindowRemoveCleanupLocked，才撤掉 mWindowMap 里的 W key，清容器/内容等。Session.remove 返回了，也不保证退出动画和 SF 状态同步消失；删掉单个 WS，更不等同于 ActivityRecord/Task/进程同时销毁。

当前版本的进程失联清理，由 Session.binderDied 遍历 mAddedWindows 等推进；不能照旧源码硬加一条“每个 W 都持独立 DeathRecipient”的实现链。异常死亡和正常 remove 分支，走的也不是同一套时序。

## 配置重建不必新建所有窗口对象

ActivityThread 的 preserve-window 路径可以暂存旧 Window，新 PhoneWindow 复用 Decor 和属性 token；resume 时设置 windowAdded 并 notifyChildRebuilt，跳过新的 addView。所以新的 Activity/PhoneWindow 不一定产生新的 R、W 或 WS。反过来，退出/starting/replacement 的暂存也可能让服务端某一时刻的窗口数比活跃 Activity 多。

是否复用必须看实际relaunch条件，不能从生命周期回调次数推算WindowState数量。本文只解释对象关联边界，完整恢复策略见启动和AMS组件专篇。

## 把数量问题放回正确粒度

同一个 Activity 的主窗口、普通 Dialog 和默认 Popup，在正常普通 add 路径下可以各有自己的根和 WS，但不会因此创建三个 ActivityRecord；Popup 和 Dialog 的父容器关系还不一样。多个普通 View 不会各有 WindowState；SurfaceView 倒是可以在同一个 Root 下面增加多层/队列。

SCVH 有自己的 windowless Root 和本地 State，还可以有 embedded 输入记录，不走普通 addWindow 新建 WS；TaskView 重挂已有 Task 图层，不会改目标应用窗口的对象 owner——目标应用启动时才按自己的正常生命周期建窗口；native 图层可以没有 Java Root。**所以数量要分别统计，不要建立全局的 ViewRoot:WindowState:Layer 比例。**

上面是执行主线。下方原理、对象表、首帧/销毁步骤与问答作为查阅补充；读代码时始终先确定“这个身份属于哪一粒度、在哪个进程、查哪份索引”。

# 🧱 第一性原理拆解：窗口的双份世界

## 一句话定义

> 一个普通 WMS 管理的 View 窗口有**两份账**：客户端 **ViewRootImpl** 管 View 树与遍历，服务端 **WindowState** 管窗口容器、frame、可见性和图层状态。**IWindow**（`ViewRootImpl.W`）标识这个客户端窗口，**Session** 是通常按进程复用的请求接口；**attrs.token** 则按窗口 type 表示所属 Activity/WindowToken 或父窗口，不能统称 activity 身份。两侧靠 Binder 身份关联，而不是持有对方的 Java 对象。

## 它解决什么问题？

延续 04 篇的核心矛盾（沙箱 vs 全局记账），窗口层的特有矛盾是：**画图的人在 app 进程，裁决画面的人在 system_server，双方必须对「同一个窗口」各持一份随时同步的账**。没有这套对应关系时的替代做法和代价：

| 替代做法 | 代价 |
|---|---|
| app 自管窗口层级/焦点 | 任意 app 盖一层「假银行界面」窃取输入；Z 序、遮挡、分屏全部失控 |
| 服务端直接操作 View 树 | 不可能：View 对象无法跨进程，UI 体系只能住在 app 进程 |
| 每次交互全量传窗口状态 | Binder 流量爆炸；服务端也没有渠道主动通知 app（resize、焦点变化） |
| 允许 app 无边界地控制全局图层 | 若没有权限与受控父子结构，app 就能任意遮盖别的窗口；实际允许创建自己的子图层不等于允许控制全局 |

所以系统给出的解是「**双份世界 + Binder 身份 + 管理权分离**」：app 持 View 树和绘制资源，WMS 裁决受它管理的窗口层级、尺寸与焦点，SurfaceFlinger 合成图层。**SF 不只接受 WMS 创建的 Layer**：SurfaceView、windowless 内容和 native 客户端也能创建图层；受控的父子关系与权限边界才是隔离机制，不能把 SurfaceControl 副本理解成“只能写 buffer 的只读钥匙”。

## 基本事实（First Principles）

1. **View 对象不跨进程**：View 树、Canvas 和遍历在拥有它们的进程内；跨界传的是 Binder、属性/配置、SurfaceControl 句柄、buffer、InputChannel 等，而不是 Java View 引用。
2. **system_server 内部可直接协作**：AMS、ATMS、WMS、IMS 的内部链路常用直接函数或 LocalService 调用；对 app 与 SurfaceFlinger 的边界才需要 IPC，不能把它们画成四个互相跨进程的服务。
3. **Binder 是可跨界保持的身份，不是跨进程 Java 引用相等**：WMS 在本进程以收到的 `client.asBinder()` 索引 `mWindowMap`（→ `WindowState`），以 token 索引 `DisplayContent.mTokenMap`（→ `WindowToken`）。内核保持同一 Binder 实体的身份，各进程持有的代理/实体对象并非同一个 Java 对象。
4. **会话、activity、窗口是不同粒度**：`Session` 复用请求与调用方身份，但不等于 `WindowProcessController`；`ActivityRecord extends WindowToken`；普通 View 窗口以 `ViewRootImpl.W` 关联 `WindowState`（不是 `ViewState`）。一个 activity 可挂多个窗口，子窗口另有父 `WindowState`。
5. **frame 与绘制目标需要收敛**：WMS 把 frames/配置通过注册结果、同步 relayout 或 resize 事务传给客户端；客户端也可用 `WindowLayout.computeFrames` 做已知状态下的本地计算。普通窗口的内容 SurfaceControl 由 `createSurfaceLocked` 创建并传句柄，app 绑定 BLASTBufferQueue；这不代表整个窗口只能有一个 Layer。

## 从零重建

如果你是设计者，从这 5 条事实倒推：

1. **跨进程要「身份证」→ 用 Binder 关联对象**。身份不等于权限：仍须校验 UID/PID、窗口 type、display 访问权与 token 是否有效。
2. **三层粒度缺一不可**：默认进程级复用 `Session`；按 activity 管窗口的锚是 `ActivityRecord`（也是 `WindowToken`）；普通单窗口的账是 `WindowState`。会话复用不能省掉每次请求的权限与归属校验。
3. **服务端要能主动通知** → `WindowState.mClient` 保存客户端 `W` 的身份。Android 16 普通窗口的 resize/insets 主链通过 `WindowState*TransactionItem` 经进程事务送达，app 再本地调用 `W`；窗口焦点则走 InputChannel 的 focus event，不能都画成 WMS 直接 Binder 调 `W`。
4. **WMS 要管理自己的窗口图层** → 普通窗口 relayout 通过 `WindowStateAnimator.createSurfaceLocked` 建内容图层，传 SurfaceControl 句柄；子内容也可由 app 建，再受控地挂到窗口下。
5. **需要时报告绘制与同步批次** → 首次绘制、系统请求重绘或同步条件下调用 `finishDrawing`。`seqId` 用来判定报告/缓冲是否满足当前请求，不是每帧 ACK，也不是通用幂等键；过期 buffer 可能被丢弃。
6. **交付输入通道客户端端点** → dispatcher 保留 server 端，WMS 把 client 端复制到 Binder 出参后 dispose 自己的临时引用；app receiver 持客户端 fd，服务端连接仍在。

# 🎓 费曼讲解：窗口的双份世界

## 生活类比

> 把 system_server 想成一家**连锁品牌的总部**，每个 app 进程是一家**驻外办事处**：
> - **WindowState 是总部的档案卡**：这个窗口在几楼（Z 序）、工位多大（frame）、有没有射灯（焦点）、展位押金（SurfaceControl）——法律事实全在总部。
> - **ViewRootImpl 是办事处里真正干活的经理**：他手下管着整个装修队（View 树），量尺寸、摆家具、画效果图，全部在本地完成，总部看不见也看不懂。
> - **Session 是办事处与总部的专线电话**：普通窗口复用默认专线；windowless 还有自己的本地受理员，不能说全公司永远只有一条线。
> - **`W`（IWindow）是档案卡上的回信地址**：现代 resize/insets 先由进程事务送到办事处，再按 W 地址本地处理；焦点通知另走输入专线。
> - **token 是工牌或父房间号**：主应用窗口使用 ActivityRecord 工牌，子窗口拿父 IWindow 的房间号；非应用窗口按 type 和许可用 WindowToken，不能把几种号码混用。
> - **SurfaceControl 是总部分配的展位**：展位编号（图层 handle）在总部名下，总部把展位**钥匙的复印件**（SurfaceControl 副本）给你，你往展位里铺内容（buffer），商场物业（SurfaceFlinger）每帧统一巡场合成。

:::: {.callout .warn}
**类比局限**：现实里「干活的」和「档案」会自然同步，Android 里**不会**——服务端先改账（07 篇：`setState(RESUMED)` 先于 app 收到 ResumeActivityItem），客户端先画完再回执；两边短暂不一致是常态，靠 seqId、frame hint、Transition 收敛。另外商场巡场（SF 合成）有自己的节拍（vsync），你铺完内容不会立刻被看见，要等下一次巡场。
::::

## 通俗解释

按时间顺序口语化过一遍「activity 已建好账、进程已 fork 出来（04 篇）之后，窗口怎么长出来、怎么画第一帧」：

1. **拿到剧本**。app 主线程收到 `ClientTransaction`，里面有个 `LaunchActivityItem`，它的字段 `mActivityToken` 就是从 system_server 带回来的工牌（Binder 代理）。`LaunchActivityItem.execute` 以mActivityToken构造ActivityClientRecord，再调用handleLaunchActivity；后续ActivityThread.performLaunchActivity使用已有r.token，通过activity.attach(..., r.token, ...)传给Activity。
2. **造房本**。`Activity.attach` 建 `PhoneWindow` 并 `setWindowManager(..., mToken, ...)`，先把 activity token 保存为 `Window.mAppToken`；addView 时 `adjustLayoutParamsForSubWindow` 按 type 补到 `LayoutParams.token`。此刻通常还没有这个 Activity 的客户端主窗口；服务端 ActivityRecord 和可能的 starting window 是另一回事。
3. **resume 后按条件挂主窗口**。首次显示时 `handleResumeActivity` 拿 `DecorView` 调 `wm.addView(decor, l)`，创建 `ViewRootImpl`。已添加的窗口再次 resume 不会再建一份；“onResume 是任何窗口的唯一创建点”也不成立。
4. **登记注册**。`setView` 先 `requestLayout()`，再携 W 和 attrs 调 `addToDisplayAsUser`。主应用窗口的 token 解析到 ActivityRecord，新 WindowState 登记进 `mWindowMap`；需要输入通道时返回 client 端。子窗口和非应用窗口用不同 token 规则。
5. **等节拍、要绘制目标**。首次可见遍历通常同步 relayout，WMS 创建内容 SurfaceControl 并回 frames、配置、insets；客户端把句柄接入 BLASTBufferQueue。稳态满足本地计算/同步序号等条件时可改走 `relayoutAsync`，不是每帧往返要画布。
6. **铺第一块内容**。app measure/layout，主线程 `ThreadedRenderer.draw` 录制 DisplayList，RenderThread 渲染 buffer，由 BLASTBufferQueue 提交到 SF。
7. **按同步要求交报告**。`reportDrawFinished` → `finishDrawing(W, transaction, seqId)` 是 oneway 绘制报告；若处于 Transition/BLASTSync，服务端还要等待组内条件、合并事务。它不等于“此刻已经显示”，也不独自保证旧画面马上撤。
8. **此后进入稳态**。invalidate 通常只重复「vsync → 画 → 送 buffer」，不必 relayout 或 finishDrawing；resize/insets 通过窗口事务更新客户端，focus event 通过输入通道到 `WindowInputEventReceiver.onFocusEvent`。

## 🔴 难点标记

1. **「窗口」这个词在两边指的不是同一类东西**：app 说窗口常指 PhoneWindow/DecorView（一个 View 树），WMS 说窗口指 WindowState（一个记账节点）。**PhoneWindow 在服务端没有任何镜像**——服务端只知道 `LayoutParams`（一份可序列化的属性表）和 frame/surface，对 View 树一无所知。难点本质：**两份账的信息集合刻意不同**，重叠部分只有 frame、可见性、insets 这些「裁决所需的最小集」。
2. **Binder 身份必须带上语义，极易混淆**：Session（请求接口）、IWindow（客户端窗口）、attrs.token（按 type 指所属 token 或父 IWindow）、InputChannel token（输入连接）。同一个“token”单词不代表同一对象。
3. **relayout 有同步与异步分支**：同步路径申请并收回 frames/SurfaceControl；`relayoutAsync` 是 oneway、无 out 结果，利用客户端已知状态减少往返。`finishDrawing` 又是独立的绘制/同步状态报告（oneway），不是 relayout 的同步返回，也不是上屏确认。

# 🏗️ 架构设计：窗口双份世界的对象对照

## 组成与职责

### app 进程侧（画图的人）

| 组件 | 职责 | 关键字段/方法 |
|---|---|---|
| `ActivityThread` | 进程入口；按 ClientTransaction 执行生命周期 | `performLaunchActivity`（`activity.attach`）、`handleResumeActivity` |
| `ActivityClientRecord` | 一个 activity 在 app 侧的账 | `token`（工牌的代理） |
| `Activity` / `PhoneWindow` / `DecorView` | 窗口的「内容」资格与 View 树 | `attach`、`mWindow = new PhoneWindow`、`Window.setWindowManager` |
| `WindowManagerGlobal` | 进程级窗口管理入口（单例） | `getWindowSession`（开专线）、`addView`、`removeView` |
| `ViewRootImpl` | **窗口在 app 侧的根**：traversals 总指挥 + Binder 客户端 | `mWindow`（W）、`mWindowSession`、`mChoreographer`、`mWinFrame`、`mSurfaceControl`、`mBlastBufferQueue`、`setView`、`scheduleTraversals`、`performTraversals`、`relayoutWindow`、`reportDrawFinished`、`die` |
| `ViewRootImpl.W` | IWindow 的 Stub：服务端反向回调的落点 | `static class W extends IWindow.Stub` |
| `BLASTBufferQueue` | buffer 队列 + 提交事务（native，住 app 进程） | `update`、`createSurfaceWithHandle` |
| `ThreadedRenderer` / RenderThread | 硬件渲染：DisplayList 录制与 GPU 绘制 | `draw`、`syncAndDrawFrame` |
| `Choreographer` | 帧节拍器（vsync 驱动） | `FrameDisplayEventReceiver`、`postCallback` |
| `WindowInputEventReceiver` | 从 InputChannel 读输入事件 | 构造于 `setView` 成功后 |

### system_server 侧（记账的人）

| 组件 | 归属 | 职责 | 关键字段/方法 |
|---|---|---|---|
| `ProcessRecord` | AMS | 进程的账：uid/pid/组件列表 | 构造时 `new WindowProcessController` |
| `WindowProcessController` | ATMS/WMS 视角 | 进程在窗口世界的**镜像**：调度优先级、进程死了要撤哪些窗口 | `setPid`、被 `ActivityRecord.setProcess` 引用 |
| `ActivityRecord` | ATMS | activity 的账，**本身 extends WindowToken** | 构造 `super(..., new Token(), TYPE_APPLICATION, ...)`、`setProcess`、`forToken` |
| `Task` / `TaskFragment` | ATMS | 容器树（07 篇） | — |
| `Session` | WMS | 进程级会话实体：权限、mUid/mPid/mPackageName | `addToDisplayAsUser`、`relayout`、`finishDrawing`、`remove` |
| `WindowState` | WMS | **窗口的服务端账**：Z 序、frame、可见性、焦点 | `mClient`（IWindow 代理）、`openInputChannel`、`finishDrawing` |
| `WindowStateAnimator` | WMS | 持内容 SurfaceControl、绘制状态与窗口动画；此基线不再以独立 WindowSurfaceController 类承载 | `createSurfaceLocked`、`mSurfaceControl` |
| `WindowToken` | WMS | token → 窗口集合的锚；`DisplayContent.mTokenMap` 索引 | `WindowToken.Builder` |
| `WindowManagerService` | WMS | 总账本与裁决 | `openSession`、`addWindow`、`relayoutWindow`、`finishDrawingWindow`、`mWindowMap` |
| native `InputManager` / InputDispatcher | WMS 进程内 | 输入事件的分发 | `createInputChannel` |

### SurfaceFlinger 进程（合成的人）

| 组件 | 职责 |
|---|---|
| `Layer` / 图层快照 | SF 合成侧的图层状态与前端快照；窗口可以对应多个图层，细节见 [09 Layer](09_Android_Layer_概念.html) |
| buffer 事务与 Layer 状态 | 接收 app 侧 BLASTBufferQueue 送来的事务；BLASTBufferQueue 不因列在此表就变成 SF 内部窗口对象 |
| EventThread | vsync 事件广播源，Choreographer 直接向它订阅 |

## 对象关联表（普通窗口的局部对应，本篇核心）

| 粒度 | app 进程 | system_server | 跨界关联身份（不表示 Java 引用相等） | SF 进程 |
|---|---|---|---|---|
| **进程** | ActivityThread及其ApplicationThread（IApplicationThread.Stub），不是ActivityThread本体继承Stub | ProcessRecord及WindowProcessController，持应用线程接口 | IApplicationThread Binder：按进程运输生命周期/窗口事务 | — |
| **会话** | WindowManagerGlobal.sWindowSession默认缓存代理，多Root可复用 | 每次openSession可有独立Session，持UID/PID等会话信息 | IWindowSession Binder；不等单窗W或WPC | — |
| **activity** | `Activity` + `ActivityClientRecord.token`（代理） | `ActivityRecord`（extends WindowToken；Token 持弱引用） | activity token；`forToken` 仅在服务端尝试转为本地 Token，无效类型/已回收返回 null | — |
| **窗口** | 普通窗口的 `ViewRootImpl` + `W`；根 View 不一定是 DecorView，也不一定有 PhoneWindow | `WindowState`（+ WindowStateAnimator 持内容 surface） | `W` 的 binder：`mWindowMap` 的 key、`WindowState.mClient` 的身份 | — |
| **绘制目标** | SurfaceControl 句柄 + BLASTBufferQueue + Surface；硬件路径有 ThreadedRenderer | 服务端创建普通窗口内容 surface，并管理容器/leash 等其他图层 | 句柄引用同一 SF 对象，handle 与数值 layer ID 不应混为一个概念 | 内容 Layer 及可能的容器/子 Layer |
| **输入** | `InputChannel` 副本 + `WindowInputEventReceiver` | `WindowState.mInputChannelToken` → native InputDispatcher（`WMS.mInputToWindowMap`） | InputChannel 的 token | — |
| **节拍** | `Choreographer`（`FrameDisplayEventReceiver`） | —（WMS 不经手） | DisplayEventReceiver 直连 SF EventThread | EventThread（vsync 源） |

::: {.callout .ok}
**记忆锚点**：普通窗口以 **IWindow** 对 `mWindowMap`，以所属 **WindowToken** 对容器集合，以 **InputChannel token** 对输入连接，通常共用默认 Session。窗口 IPC 同时有 app↔system_server 与客户端↔SF 两个边界。**反例**：`SurfaceControlViewHost` 使用 `WindowlessWindowManager` 创建 ViewRootImpl，其窗口在本地 `mStateForWindow` 记账，输入可由 WMS 的 embedded-window 机制授予，未走普通 `addWindow` 新建 WindowState；SurfaceView 在同一 ViewRootImpl 下另建内容/背景等图层，不新增普通 WindowState。故 ViewRootImpl、WindowState、Layer 数量不能全局按 1:1:1 数。
:::

## 结构图

::: {.diagram caption="普通 WMS View 窗口：对象关联与进程边界"}
```mermaid
flowchart LR
  subgraph APP["app 进程（画图的人）"]
    AT["ActivityThread<br/>持ApplicationThread Stub"]
    ACT["Activity + PhoneWindow + DecorView"]
    WMG["WindowManagerGlobal（sWindowSession）"]
    VRP["ViewRootImpl"]
    W["W（IWindow.Stub）"]
    BBQ["BLASTBufferQueue + Surface + ThreadedRenderer"]
    CH["Choreographer（FrameDisplayEventReceiver）"]
  end
  subgraph SS["system_server（记账的人）"]
    PR["ProcessRecord（AMS）"]
    WPC["WindowProcessController"]
    AR["ActivityRecord（extends WindowToken）"]
    TK["Task（容器树，07 篇）"]
    SES["Session（WMS）"]
    WS["WindowState + WindowStateAnimator"]
    ID["native InputDispatcher"]
  end
  subgraph SF["surfaceflinger（合成的人）"]
    LY["Layer"]
    ET["EventThread（vsync）"]
  end
  AT -- "IApplicationThread binder" --- PR
  PR -- "构造时创建" --> WPC
  AR -- "setProcess" --> WPC
  ACT -- "token 代理（ActivityRecord.Token）" --- AR
  TK --> AR
  WMG -- "IWindowSession binder（默认复用）" --- SES
  VRP -- "IWindow binder（W，mWindowMap 的 key）" --- WS
  W -- "服务端持代理 mClient" --> WS
  AR -- "窗口记账挂到 token 名下" --> WS
  SES -- "addWindow / relayout" --> WS
  BBQ -- "SurfaceControl 副本 + buffer 事务" --- LY
  WS -- "createSurfaceLocked 建图层" --> LY
  CH -- "vsync 订阅（不经 WMS）" --- ET
  ID -- "InputChannel 副本发还 app" --> VRP
```
:::

## 关键设计决策

| 决策 | 备选方案 | 为什么这样选 | 代价 |
|---|---|---|---|
| 默认 Session 进程级共享（`sWindowSession`） | 每窗口开一条会话 | 复用请求接口及会话身份；仍逐请求校验 | windowless 可注入自己的 IWindowSession，不保证进程仅有这一份 |
| `W` 是客户端窗口身份 | WMS 轮询 | resize/insets 可按窗口事务主动推送；返回客户端再本地调用 W | 需区分进程事务投递、窗口本地执行和 InputChannel 焦点事件 |
| WMS 创建普通窗口内容 surface | 完全由 app 决定受控窗口结构 | WMS 可管理容器、动画、位置与可见性；客户端负责内容 | SurfaceControl 句柄不是只读权限标记，实际边界靠结构与校验 |
| 会话、所属 token、IWindow、input token 分开 | 单一全局 ID | 粒度与用途不同，尤其子窗口 token 指父 IWindow | BadToken、找错输入连接等层级错配 |
| `openInputChannel` 复制后 dispose 临时引用 | WMS 永久持 client fd | 减少临时客户端引用，dispatcher 仍持 server fd | 必须分清 fd 端点与 Binder connection token |
| add 与 relayout 共用 `WindowRelayoutResult` 返回结构 | 独立的 add 返回类型 | 两者都要回 frames/配置/insets 控制器，复用一套打包结构（A16 形态） | 读代码时容易误以为 setView 触发了 relayout |

# ⚙️ 实现流程：从 handleResumeActivity 到首帧

## 流程 0（前置概览）：AMS/ATMS 先建好账

窗口出现之前，04/07 篇的链路已经完成（此处只列与「对象对应」直接相关的步骤）：

1. `ActivityStarter` 解析 Intent，`new ActivityRecord(...)`——构造函数里 `super(_service.mWindowManager, new Token(), TYPE_APPLICATION, ...)`，然后 `((Token) token).mActivityRef = new WeakReference<>(this)`：**Token 实体从此指向 ActivityRecord**，挂进容器树（Task）。
2. 进程不存在 → AMS `ProcessList` 走 zygote fork；`ProcessRecord` 构造时 `new WindowProcessController(...)`，进程起来后 `mWindowProcessController.setPid(pid)`。**WindowProcessController 是同一个进程在 ATMS/WMS 世界的镜像**，后续 `ActivityRecord.setProcess(proc)` 把 activity 的账挂到它名下。
3. `realStartActivityLocked` 把剧本发给 app：`ClientTransaction` 携带 `LaunchActivityItem`，其字段 `mActivityToken`（另有 `mAssistToken`、`mShareableActivityToken`、`mTaskFragmentToken`、`mInitialCallerInfoAccessToken`）就是 ActivityRecord.Token 的**代理**——工牌过桥。
4. app 侧 performLaunchActivity 通过 attach 建 PhoneWindow、保存 mAppToken，addView 时再按 type 填 LayoutParams.token。首次冷启动此刻通常还没有该客户端主窗口/ViewRootImpl；服务端已建 ActivityRecord，starting window 或保留窗口是另一层生命周期。

## 流程 1：窗口注册（建立方向）

`handleResumeActivity` → `addView` → `setView` → `Session.addToDisplayAsUser` → `WMS.addWindow` → `WindowState` 落账。

::: {.diagram caption="窗口注册：ViewRootImpl.setView 到 WindowState 落账"}
```mermaid
sequenceDiagram
  participant ATH as ActivityThread（app 主线程）
  participant WMG as WindowManagerGlobal
  participant VRP as ViewRootImpl
  participant SES as Session（system_server）
  participant WMS as WindowManagerService
  ATH->>WMG: handleResumeActivity → wm.addView(decor, attrs)
  WMG->>VRP: new ViewRootImpl(ctx, display) → root.setView(view, wparams)
  VRP->>VRP: mWindow = new W(this)；requestLayout()（先排上首帧 traversals）
  VRP->>SES: addToDisplayAsUser(W, attrs, visibility, displayId, userId,<br/>requestedVisibleTypes, inputChannel, addResult)
  SES->>WMS: addWindow(this, W, attrs, viewVisibility, ...)
  WMS->>WMS: token = displayContent.getWindowToken(attrs.token) → 命中 ActivityRecord
  WMS->>WMS: new WindowState(this, session, client, token, parentWindow, ...)
  WMS->>WMS: win.openInputChannel(outInputChannel)（建输入通道并拷给 app）
  WMS->>WMS: mWindowMap.put(client.asBinder(), win)
  WMS-->>VRP: ADD_OKAY + InputChannel 副本 + frame hint + insets 控制器
  VRP->>VRP: new WindowInputEventReceiver(inputChannel, Looper)
  VRP->>VRP: view.assignParent(this)（尚非 attach 回调）
  Note over VRP: 首次 performTraversals → dispatchAttachedToWindow
```
:::

| 步骤 | 方法/调用点 | 做了什么、为什么 |
|---|---|---|
| 1 | `ActivityThread.handleResumeActivity` | 首次显示、未添加等条件成立时 `wm.addView(decor, l)`；已有主窗口再次 resume 不新建 |
| 2 | `WindowManagerGlobal.addView` | `new ViewRootImpl(view.getContext(), display)`，然后 `root.setView(view, wparams, panelParentView, userId)`；已有同 View 的 addView 抛 `IllegalStateException`（防重复） |
| 3 | `ViewRootImpl` 构造 | `mWindowSession = WindowManagerGlobal.getWindowSession()`（进程级专线，首次调用 `IWindowManager.openSession` 打开）；`mWindow = new W(this)`（对讲机）；`mChoreographer = Choreographer.getInstance()`；`mWinFrame = new Rect()`（空的，等 WMS 回填） |
| 4 | `ViewRootImpl.setView` | 先 `requestLayout()` 把第一次 traversals 排上队（实际执行要等 addToDisplay 返回后）；`collectViewAttributes` / `adjustLayoutParamsForCompatibility` 整理窗口属性 |
| 5 | `ViewRootImpl.setView` | `inputChannel = new InputChannel()`（占位空壳，等服务端填），打包 `WindowRelayoutResult`（含 `ClientWindowFrames`、`MergedConfiguration`、insets 控制器数组）作为返回容器 |
| 6 | `Session.addToDisplayAsUser` | Binder 跨界后委托 `mService.addWindow(this, …)`；WMS 仍检查调用身份、type、display、重复注册和 policy |
| 7 | `WMS.addWindow` | 子窗口用 `attrs.token` 找父 IWindow，再使用父的 WindowToken；应用主窗口要求有效 ActivityRecord token；非应用窗口仅在允许创建 token、权限/type 校验通过时现建 WindowToken，亦可使用 window-context token，不是陌生 token 都获准 |
| 8 | `WMS.addWindow` | 构造WindowState并检查policy；子窗口在构造中加入父WS，普通顶层的Token.addWindow则在后续addWindowInner中，不是所有节点立刻直接挂token |
| 9 | `WMS.addWindow` → `WindowState.openInputChannel` | `mWmService.mInputManager.createInputChannel(name)` 建通道，`mInputChannelToken` 登记进 `mInputToWindowMap`，`mInputWindowHandle.setToken` 绑定输入窗口句柄，然后 `channel.copyTo(outInputChannel)` **拷给 app 并 `channel.dispose()` 原件** |
| 10 | `WMS.addWindow` → `addWindowInner` | onWindowAdded后以W登记mWindowMap，再经addWindowInner把普通顶层WS加入所属Token；子窗口跳过重复Token直接加入，最后返回结果 |
| 11 | `ViewRootImpl.setView` | 成功后创建 receiver（若有 channel）、`view.assignParent(this)`；真正 `dispatchAttachedToWindow` 在首次 `performTraversals`，不能把 assignParent 等同 attach 回调 |

**源码摘录：`WindowState.openInputChannel`（连续节选）**

```java
String name = getName();
InputChannel channel = mWmService.mInputManager.createInputChannel(name);
mInputChannelToken = channel.getToken();
mInputWindowHandle.setToken(mInputChannelToken);
mWmService.mInputToWindowMap.put(mInputChannelToken, this);
channel.copyTo(outInputChannel);
channel.dispose();
```

这里 `channel` 是返回的 client 端点，server 端在 dispatcher 的 Connection 中；`mInputChannelToken` 不是 `mClient.asBinder()`，更不是 activity token。

**身份边界速查**

| 名称 | 指向/用途 | 不应替代什么 |
|---|---|---|
| activity token | ActivityRecord.Token；生命周期、应用主窗口归属 | 子窗口父 IWindow、输入连接 |
| `LayoutParams.token` | 主应用窗口：activity token；子窗口：父 IWindow；其他 type：匹配的 WindowToken/允许现建的 token | 不能不看 type 就强转 ActivityRecord |
| `View.getWindowToken()` | attach 后本窗口 W binder；`getApplicationWindowToken()` 在 panel 中返回宿主 W，否则也是本窗口 W | 两个 API 都不等于 ActivityRecord.Token |
| `attrs.mWindowContextToken` | window context 的配置与归属关联，特定分支可用于建 WindowToken | ActivityRecord.Token |
| InputChannel token | dispatcher Connection；WMS `mInputToWindowMap` 的 key | WMS `mWindowMap` 的 IWindow key |
| shareable activity token | ActivityRecord 单独创建的 Binder，供允许共享的 activity 识别 API 使用 | 不是 WindowToken 的注册键，也不是添加应用窗口的授权工牌 |

## 流程 2：首帧（生效方向）

首次可见窗口的典型路径：`scheduleTraversals` → vsync → `performTraversals` → 同步 `relayoutWindow`（拿 frames 与绘制目标）→ measure/layout/draw → buffer 提交；有绘制/同步请求时 `finishDrawing` 报告。后续稳态可只绘制或走异步 relayout。

::: {.diagram caption="首帧链路：relayout 拿画布、画完交回执"}
```mermaid
sequenceDiagram
  participant VRP as ViewRootImpl（app 主线程）
  participant CH as Choreographer
  participant SF as SurfaceFlinger
  participant SES as Session（system_server）
  participant WMS as WindowManagerService
  participant RT as RenderThread
  VRP->>CH: scheduleTraversals → postCallback(CALLBACK_TRAVERSAL)
  CH->>SF: FrameDisplayEventReceiver 请求 vsync
  SF-->>CH: onVsync
  CH->>VRP: doFrame → doTraversal → performTraversals
  VRP->>SES: relayout(attrs, viewVisibility, ...)（首次：还没有画布）
  SES->>WMS: relayoutWindow(session, client, attrs, ...)
  WMS->>WMS: winAnimator.createSurfaceLocked()（建图层，WMS 持所有权）
  WMS-->>VRP: outSurfaceControl 副本 + mWinFrame 回填
  VRP->>VRP: updateBlastSurfaceIfNeeded → new BLASTBufferQueue → mSurface
  VRP->>VRP: performMeasure / performLayout / draw<br/>ThreadedRenderer.updateRootDisplayList（UI 线程录制）
  VRP->>RT: syncAndDrawFrame（同步场景状态并请求渲染）
  RT->>RT: RenderThread / HWUI 渲染到 buffer
  RT->>SF: buffer + transaction 经 BLASTBufferQueue 提交到 Layer
  opt 首次/被请求绘制或同步需要报告
    VRP->>SES: oneway finishDrawing(W, transaction, seqId)
    SES->>WMS: finishDrawingWindow → win.finishDrawing（同步条件记账）
  end
  Note over WMS,SF: 同步组就绪后提交；SF latch/合成/present 不等于报告返回
```
:::

| 步骤 | 方法/调用点 | 做了什么、为什么 |
|---|---|---|
| 1 | `ViewRootImpl.scheduleTraversals` | 加同步屏障，使屏障后的同步消息等待；异步消息/fd 回调不是全部被停掉。向 Choreographer 排 CALLBACK_TRAVERSAL，合并重复遍历请求并对齐帧调度 |
| 2 | `Choreographer.FrameDisplayEventReceiver` | 请求 vsync，收到后 `doFrame` 驱动已排好的回调；节拍和实际 present 的边界见 08/09 篇 |
| 3 | `ViewRootImpl.doTraversal` → `performTraversals` | 撤屏障；首次、属性/可见性变化、尺寸要求或强制 relayout/同步等条件可能发起 relayout。不是每帧调用，也不是只有尺寸改变才调用 |
| 4 | `ViewRootImpl.relayoutWindow` | 需要返回状态时同步 `relayout`；条件允许时先 `WindowLayout.computeFrames`，再 oneway `relayoutAsync`。可见性、配置、同步/报告序号、starting type 以及位置/尺寸联动变化等会限制异步路径 |
| 5 | `WMS.relayoutWindow` | 可见窗口需要绘制目标时调用 createSurfaceControl → winAnimator.createSurfaceLocked；已有内容 surface 可复用，首次才创建。WMS 保留管理句柄，而非每次 relayout 都新建图层 |
| 6 | `WMS.createSurfaceControl` | `winAnimator.getSurfaceControl(outSurfaceControl)` 把句柄**副本**写进出参——app 拿到的是钥匙复印件 |
| 7 | `ViewRootImpl.updateBlastSurfaceIfNeeded` | 无有效 SurfaceControl 时返回；同 surface 则更新队列尺寸/格式，不同则销毁旧队列、建 BLASTBufferQueue 并设置 apply token，再 createSurfaceWithHandle → `mSurface.transferFrom(blastSurface)`；relayout 相关路径将句柄/队列交给 renderer |
| 8 | `performMeasure` / `performLayout` / `draw` | frame、LayoutParams 与配置/insets 共同决定根布局；硬件加速条件满足走 ThreadedRenderer，否则有软件 Canvas 路径 |
| 9 | `ThreadedRenderer.draw` | `updateRootDisplayList`（DisplayList 录制）→ `syncAndDrawFrame(frameInfo)`——渲染请求转交 RenderThread（08 篇） |
| 10 | RenderThread / BLASTBufferQueue | GPU 渲染进 buffer，transaction（buffer + damage + crop）提交到 SF 的 Layer；**注意提交不等于上屏**，SF 要等自己的 vsync 合成 |
| 11 | `ViewRootImpl.createSyncIfNeeded` / `reportDrawFinished` | 首次或被请求的绘制/同步中，SurfaceSyncGroup 等路径汇合后 oneway `finishDrawing(mWindow, t, seqId)`；并非每次 invalidate 都上报。`mRelayoutSeq` 是请求顺序，绘制报告的 seqId 则关联 redraw/sync，不能混成一个批次号 |
| 12 | `Session.finishDrawing` → `WMS.finishDrawingWindow` → `WindowState.finishDrawing` | WMS 对非空事务做 `sanitize`，按当前请求序号处理过期 buffer、draw handlers 和同步事务，再推进 animator 绘制状态。Transition 仍需组内准备、事务提交与 SF present；此调用本身不是上屏 ACK |

**源码摘录：`IWindowSession` 的异步接口（两处删节拼接）**

```java
oneway void relayoutAsync(IWindow window, in WindowManager.LayoutParams attrs,
        int requestedWidth, int requestedHeight, int viewVisibility, int flags, int seq,
        int lastSyncSeqId);
// ……省略其他接口……
oneway void finishDrawing(IWindow window, in SurfaceControl.Transaction postDrawTransaction,
        int seqId);
```

**源码摘录：`ViewRootImpl.relayoutWindow`（连续节选）**

```java
// If the position and the size of the frame are both changed, it will trigger a BLAST
// sync, and we still need to call relayout to obtain the syncSeqId. Otherwise, we just
// need to send attributes via relayoutAsync.
final Rect oldFrame = mLastLayoutFrame;
final Rect newFrame = mTmpFrames.frame;
final boolean positionChanged =
        newFrame.top != oldFrame.top || newFrame.left != oldFrame.left;
final boolean sizeChanged =
        newFrame.width() != oldFrame.width() || newFrame.height() != oldFrame.height();
relayoutAsync = !positionChanged || !sizeChanged;
```

上述局部判断**还包在外层条件里**：可见性未变、非 starting window、配置一致、当前 sync/报告序号已满足等。`NoPreloadHolder.sAlwaysSeqId` 对报告序号的使用还有新旧分支。所以要先看条件，不能把“只要位置不变就走异步”当成公开 API 保证。

**图层属性的兼容/flag 边界**：`setScPropertiesInClient()` 开启时，客户端 ViewRootImpl 可以设置例如 color-space-agnostic 这类属性；关闭时，WindowStateAnimator 在服务端有对应处理。传了句柄不代表 app 只能填 buffer，更不能把一条属性设置路径，套成“所有属性都在同一侧处理”。

**反向更新的现代路径**：`WindowState.reportResized` → `WindowProcessController.scheduleClientTransactionItem` → `WindowStateResizeItem.execute` → 本地 `W.resized`；insets 控制更新有对应的 transaction item。`W` 的 `TransactionListener` 标记用来判别“正在执行窗口事务项”，不是 post-draw transaction 的完成回环。如果调用来自 windowless 本地调用，或 ViewRoot 不在 ActivityThread 的 Looper 上，W 仍会按条件复制参数/发 Handler 消息；历史那种直接 IWindow IPC，不能套用到这条普通窗口主链。窗口焦点单独经 InputChannel 到 `onFocusEvent`。

## 流程 3：窗口移除（清理方向）

| 步骤 | 方法/调用点 | 做了什么 |
|---|---|---|
| 1 | `WindowManagerGlobal.removeView` → `ViewRootImpl.die` | `immediate && !mIsInTraversal` 才直接 `doDie()`，否则发 `MSG_DIE`；`removeViewImmediate` 也不能在遍历中强拆 View 树 |
| 2 | `ViewRootImpl.doDie` → `dispatchDetachedFromWindow` | 防重复、检查所属线程；detach View 树，销毁 renderer/surface（含 BLASTBufferQueue）、清输入队列，再 `mWindowSession.remove(W binder)`，最后 dispose receiver。**先让服务端注销输入，再关客户端 fd**，避免 broken-channel 误报 |
| 3 | `Session.remove` → `WMS.removeClientToken` | 普通窗口查到 WindowState 后 `removeIfPossible()`：先 disposeInputChannel，再视退出动画/过渡条件设置 `mRemoveOnExit` 延迟移除；最终 `removeImmediately` 与 `postWindowRemoveCleanupLocked` 才撤容器/`mWindowMap`。embedded token 则另走 EmbeddedWindowController 清理 |
| 4 | activity 层清理 | 窗口移除不是 ActivityRecord/Task/进程销毁的同义词；上层链见 04/07 篇。退出动画中客户端已 detach 而服务端仍保留 surface/WindowState 是正常暂态 |

## 生命周期、线程与性能

- **创建时机**：普通 `WindowManager.addView` 创建 ViewRootImpl，根可为 DecorView 或任意 View；Dialog/PopupWindow 独立建根，不必有独立 PhoneWindow。默认入口复用进程 `sWindowSession`，windowless 可注入其他会话；不能泛化为“一个 PhoneWindow 一个根、每进程只有一个 Session”。
- **线程模型**：ViewRootImpl 绑定创建它的线程/Looper，普通 Activity 窗口在主线程；硬件 GPU 段交 RenderThread，软件绘制是另一分支。跨进程的 WMS 请求经 Binder 进入并在锁内更新账本，内部/同进程调用不必经 Binder 线程池；SurfaceSyncGroup 的绘制报告也未必从 app 主线程发起。
- **首帧成本账**：普通首次可见窗口通常需一次 add 往返、一次同步 relayout、帧调度与绘制/同步/合成。60Hz 一帧约 16.7ms，但不构成首帧最长等待保证；`finishDrawing`、`reportFullyDrawn`、SF 首次 present 是不同观测点。
- **所有权边界**：WMS 裁决窗口结构、可见性与 frame/insets；客户端也缓存配置、按已知状态算 frame、持绘制资源。两边靠同步结果、异步请求、窗口事务和输入事件保持收敛，销毁期间还可能刻意保留服务端图层。

# 🛠️ 应用与适用场景

## API 速查

| API | 作用 | 注意点 |
|---|---|---|
| `WindowManager.addView(view, params)` | 创建一个 ViewRootImpl 并注册窗口 | params 的 `token`/`type` 决定它挂到哪个 WindowToken；token 不合法直接 `BadTokenException` |
| `WindowManager.removeView(view)` | 通常排 `MSG_DIE` 后移除 | `removeViewImmediate` 在非 traversal 时立即 detach；不保证服务端图层/退出动画已同步消失 |
| `WindowManager.updateViewLayout` | 改 LayoutParams（不重建 ViewRootImpl） | 触发服务端 `relayoutWindow` 的属性分支 |
| `View.getViewRootImpl()` | 从任意 View 拿到所属 ViewRootImpl | attach 前为 null；非公开 API，反射慎用 |
| `View.onAttachedToWindow()` | ViewRootImpl 建立后的回调 | 此时 View 有了 parent 链和窗口参数（`getWindowToken` 可用） |
| `View.postInvalidateOnAnimation()` | 按帧调度安排重绘 | 与动画帧调度协调，不保证每次一定少跳帧或满足帧时限 |

## 典型用法

利用 attach/detach 时机感知窗口世界（对应流程 1 的第 11 步与流程 3 的第 2 步）：

```kotlin
class FrameMetricsView(context: Context) : View(context) {
    private val choreographer = Choreographer.getInstance() // 在 UI Looper 上构造此 View
    private var frameCallback: Choreographer.FrameCallback? = null

    override fun onAttachedToWindow() {
        super.onAttachedToWindow()
        // 将回调生命周期绑定到 attach；Choreographer 本身不要求已有窗口
        frameCallback = object : Choreographer.FrameCallback {
            override fun doFrame(frameTimeNanos: Long) {
                // 每帧节拍点：对应流程 2 的 onVsync → doFrame
                choreographer.postFrameCallback(this)
            }
        }
        choreographer.postFrameCallback(frameCallback!!)
    }

    override fun onDetachedFromWindow() {
        // 对应流程 3：ViewRootImpl 销毁前必须停掉节拍订阅，否则泄漏
        frameCallback?.let { choreographer.removeFrameCallback(it) }
        frameCallback = null
        super.onDetachedFromWindow()
    }
}
```

应用悬浮窗口（overlay）的注册——没有 activity 工牌时的简化写法（对应流程 1 的允许现建 WindowToken 分支；调用前确认 `Settings.canDrawOverlays(context)`，用户已授予权限）：

```kotlin
// 需要 SYSTEM_ALERT_WINDOW 权限；type 用 TYPE_APPLICATION_OVERLAY
val wm = context.getSystemService(WindowManager::class.java)
val params = WindowManager.LayoutParams(
    WRAP_CONTENT, WRAP_CONTENT,
    WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY,  // 应用悬浮 type；与特权系统窗口区分
    WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE,        // 不抢键盘焦点；仍可有输入通道并接收触摸
    PixelFormat.TRANSLUCENT
)
wm.addView(overlayView, params)   // 服务端 new WindowToken.Builder 现建账
// 用完必须移除：否则 ViewRootImpl → Context → Activity 整条链泄漏（见常见坑 3）
wm.removeView(overlayView)
```

## 适用场景

| 场景 | 为什么适合 | 真实使用者（框架/系统中的调用方） |
|---|---|---|
| activity 主窗口 | 生命周期与 ActivityRecord 同步，token 自动携带 | `ActivityThread.handleResumeActivity`（本篇流程 1） |
| Dialog / PopupWindow | 复用宿主的窗口上下文，独立 ViewRootImpl 但同 Session | `Dialog.show`、`PopupWindow.showAtLocation`（各自 WindowManager.addView） |
| 非 Activity 窗口 | 按 type/token/权限注册，不要求 Activity 生命周期 | `ToastPresenter`、SystemUI 窗口管理；特权系统 type 不应一律写成 TYPE_APPLICATION_OVERLAY |
| 启动/首帧性能排查 | 区分注册、relayout、绘制报告与真正 present | Activity 启动监控（`reportFullyDrawn` 是应用内容准备度，不代替 SF 首帧） |

## 不适用场景与替代方案

| 场景 | 为什么不适合 | 改用什么 |
|---|---|---|
| 跨进程把View内容显示到别人窗口 | 不把ViewRootImpl/Java View树直接跨进程搬走 | SCVH在内容提供进程渲染并导出SurfacePackage，接收宿主挂接显示；详见13号reparent文和版本对应的SCVH分析 |
| 视频帧/相机预览 | UI 线程的 measure/draw 管道对逐帧 buffer 是浪费 | `SurfaceView`：单独图层直接喂 buffer，绕开 ViewRootImpl 的 draw 路径 |
| 纯 native 自绘 | 不需要 View 树 | 直接 `SurfaceControl` + native BLASTBufferQueue（SurfaceFlinger 客户端） |

## 常见坑与排查

| 现象 | 原因 | 解决 |
|---|---|---|
| `android.view.WindowManager$BadTokenException: Unable to add window -- token null is not valid` | 拿非窗口 Context（如 Application）建 Dialog，token 不是任何 WindowToken | 用 activity 的 context；或改 TYPE_APPLICATION_OVERLAY（需权限） |
| CalledFromWrongThreadException | ViewRootImpl.checkThread核原创建线程，普通Activity根通常是主线程 | 把此View树的操作投递到所属Root创建线程；不要靠新建Root绕过同一View的线程所有权，内部独立Root方案不是普通SDK修复手段 |
| Activity 泄漏且 LeakCanary 指向 ViewRootImpl | overlay/Dialog 没移除，ViewRootImpl → mView → Context 整条链存活 | 成对调用 removeView；退出页面时清 overlay |
| 首帧前 `getWidth()` 为 0 | 尚未 measure/layout，或实际布局就是 0 | 用 layout listener / `doOnLayout` / `onPreDraw` 观察布局完成；焦点变化不保证尺寸已就绪 |
| 改了 `WindowManager.LayoutParams` 不生效 | 只改了本地对象 | 调 `updateViewLayout` 让服务端 `relayoutWindow` 感知 |
| 窗口frame和View测量尺寸不同 | 窗口frame、insets、分屏/letterbox约束和本地布局不是同一矩形 | 分开查window frame/insets与View布局；getWindowVisibleDisplayFrame是可见区域，不直接代替完整frame，不能套物理屏全尺寸 |

# 🤔 苏格拉底提问：窗口双份世界

## 基础检验

**Q1 [概念澄清/L1]**：`ViewRootImpl` 和 `WindowState` 到底谁持有谁？

<details>
<summary>💡 参考思路</summary>

跨进程普通窗口谁也不直接持有对方的 Java 对象。ViewRootImpl 持 W 和会话接口，WindowState 持 `mClient`，`mWindowMap` 用 W binder 索引；共享的是 Binder 身份和状态数据，不是 View 树。注册/relayout/绘制报告由客户端发起，resize/insets 经窗口事务回到 W，focus 由 InputChannel 到 receiver。windowless 则用本地会话记账，不能强行套同一跨进程映射。

</details>

**Q2 [假设探查/L2]**：「app 的每个 View / 每个 Canvas 在 WMS 都有对应记账」——这个隐藏假设成立吗？

<details>
<summary>💡 参考思路</summary>

不成立。普通 addWindow 路径的对应到窗口 W/WindowState 为止，View、Canvas、DisplayList 没有逐个 WMS 镜像。普通 View 多一百个不会多一百个 WindowState，但会增加客户端布局/渲染成本；SurfaceView 等特殊节点还可能增加图层。一个窗口自身也有容器、内容、动画 leash 等，windowless ViewRoot 又没有普通 WindowState，故不能接着推出 ViewRootImpl:WindowState:Layer 全局 1:1:1。

</details>

## 进阶追问

**Q3 [因果追问/L3]**：如果去掉 `W`（IWindow 回调通道），系统还能工作吗？会发生什么？

<details>
<summary>💡 参考思路</summary>

现有普通注册协议离不开 W：`mWindowMap` 要客户端窗口的 Binder 身份，窗口事务也需要明确投递给哪个窗口。若改成数值 ID，必须重建身份校验和路由机制。注意 Android 16 的 `WindowStateTransactionItem.TransactionListener` 只是标记窗口事务项正在执行，W 由此选择直接执行或 Handler 派发；不是 post-draw transaction 的完成确认。删除 W 会破坏窗口状态路由，但不能据此把 focus event 也说成 W 回调——它有独立 InputChannel 路径。

</details>

**Q4 [边界测试/L4]**：什么样的 `addView` 一定失败？`BadTokenException` 的判定边界在哪？

<details>
<summary>💡 参考思路</summary>

先区分客户端重复 add、无效 display、权限与 token 错误，它们不都是同一种异常。WMS 要求子窗口 token 找到合法父 IWindow，应用主窗口 token 对应仍在容器中的 ActivityRecord；特定系统 type 要匹配相应 WindowToken，overlay 还受权限/创建 token 条件控制。典型 BadToken 是 Application Context 建无有效 activity token 的 Dialog、持已失效 activity token 或子窗口父已撤账；**不能把 Activity.attach 未结束直接等同服务端 token 尚未注册**，两侧创建时序不同。实查 ADD_* 返回码，再解释异常。

</details>

**Q5 [关联迁移/L5]**：SurfaceView、SurfaceControlViewHost、Compose 和 ViewRootImpl 是什么关系？能互相替代吗？

<details>
<summary>💡 参考思路</summary>

它们不是同一层替代品：① SurfaceView 在既有 ViewRoot 下创建额外 SurfaceControl/BLASTBufferQueue，并把图层挂到 ViewRoot 的 bounds 层，视频 buffer 不必随普通 View draw 重画；不新增对应普通 WindowState。② SurfaceControlViewHost 在**内容提供进程**使用 windowless ViewRoot/会话，传 SurfacePackage 供接收窗口挂载；跨界的是图层句柄/嵌入接口，不是 View 树。③ Android 上通过 View 承载的 Compose 内容仍依托 ViewRoot；组合/布局系统不同不意味着脱离窗口与输入框架，具体桥接类需另对照 AndroidX 版本，不由本篇 AOSP 笔记断言其全部实现。

</details>

### 思想实验 🧪

`LaunchActivityItem` 里为什么同时有 `mActivityToken` 和 `mShareableActivityToken`？如果两个不同的进程各自 addView、且都声称自己的 token 指向同一个 ActivityRecord，窗口世界会发生什么？

<details>
<summary>💡 参考思路</summary>

先拆掉隐藏前提：`ActivityRecord.token` 是持弱引用的 Token；`shareableActivityToken` 是**另外 new Binder() 的对象**，两者不同。后者随 LaunchActivityItem 进入 Activity，并用于 ContentCapture 等允许共享的 activity 识别场景，不注册成 DisplayContent 的应用 WindowToken，也不能直接拿来 add 应用窗口。两个进程能持同一 Binder 的代理，不等于通过了 WMS 的窗口 type、归属、权限和 display 校验。若将 shareable token 填到应用窗口 attrs.token，不能把它当作有效 ActivityRecord 工牌；若讨论跨进程展示内容，先看 SurfaceControlViewHost 的 windowless 图层嵌入，而不要凭字段名推导多进程共同拥有 Activity 生命周期。

</details>

### 终极问题 🏆

**Q6 [反向论证/L6]**：有人说「窗口本质上属于 app，WMS 只是个协调服务，把所有权收归服务端是过度设计」。用本篇的实现细节反驳或支持这个说法。

<details>
<summary>💡 参考思路</summary>

应把“内容所有权”和“全局管理权”分开。WMS 裁决受它管理的窗口层级、权限、焦点、frame 与可见性，并可用容器/leash 管动画；app 拥有 View 树、绘制资源，也可创建自己的子图层。SurfaceControl 副本只是同一底层对象的句柄，不自动限制为只能写 buffer；隔离还靠受控父子结构与事务/请求校验。IWindow 的 W binder 由客户端创建，activity token 通常由服务端创建，也不能说所有索引键都由服务端发放。双账本不是过度设计，但代价确实是状态收敛与同步复杂度；现代异步 relayout/事务投递正是在保留管理边界下减少无必要往返。

</details>

# 🗺️ 知识地图

## 一句话总结

> 普通 View 窗口的两份账以 IWindow 对应，Session 通常按进程复用，所属 token 必须按窗口 type 解释；通过注册、同步/异步 relayout、窗口事务、输入 focus event 与按需绘制报告收敛。windowless 与多 Layer 说明这种映射不是全系统 1:1。

## 核心要点（记住这 3 点就够了）

1. **先辨身份再找账本**：IWindow→mWindowMap，所属 token→mTokenMap，input token→输入 Connection；activity、父窗口、window-context、shareable token 不可互换。Session 是复用请求接口，不是窗口身份。
2. **管理权与绘制资源分开**：WMS 管普通窗口结构与裁决，app 管 View 树/绘制并可建子图层；PhoneWindow 无服务端镜像，ViewRootImpl/WindowState/Layer 也无全局 1:1:1 保证。
3. **首帧报告不等于 present**：注册与首次同步 relayout 提供绘制目标；draw/buffer 提交、按需 finishDrawing、同步组就绪和 SF present 是不同阶段。稳态可异步 relayout，销毁也可先 detach 后延迟撤服务端图层。

## 延伸学习

- **深入方向**：`WMS.addWindow` 的完整权限/Policy 链（`DisplayPolicy.adjustWindowParamsLw`/`validateAddingWindowLw`）；`WindowState.finishDrawing` 之后 Transition 如何用首帧闸门收尾（07 篇）；BLASTBufferQueue 的 applyToken 与事务回环（08/09 篇）。
- **相关概念**：[Task 容器树](07_Android_WMS_Task_管理机制.html)（WindowState 的父辈世界）；[RenderThread 一帧](08_RenderThread_一帧渲染.html)；[Layer](09_Android_Layer_概念.html)；[输入分发](05_Android_输入事件分发全链路.html)（input token 与 focus event）；[应用启动](04_Android_应用启动全流程.html)（ActivityRecord 与客户端账）。SurfaceControlViewHost 是跨进程内容嵌入的另一条窗口边界。
- **实践建议**：用 `dumpsys window windows` 对上 IWindow、Session、所属 token，再结合 `dumpsys input` 的连接与窗口信息、SF 图层 dump 看 SurfaceView/容器/leash。比较普通 Activity、PopupWindow 和 windowless 嵌入，验证的是身份与生命周期边界，而不是期待三个对象数恒为 1:1:1。

# 源码路径参考

| 侧 | 路径 | 关键内容 |
|---|---|---|
| app | `core/java/android/view/ViewRootImpl.java` | setView / W / relayoutWindow / updateBlastSurfaceIfNeeded / reportDrawFinished / dispatchDetachedFromWindow |
| app | `core/java/android/view/WindowManagerGlobal.java` / `WindowlessWindowManager.java` / `SurfaceControlViewHost.java` | 默认 Session、windowless 注入、addView / removeView / 本地窗口账 |
| app | `core/java/android/view/Window.java` / `WindowManagerImpl.java` | setWindowManager / mAppToken / applyTokens / parentWindow / adjustLayoutParamsForSubWindow |
| app | `core/java/com/android/internal/policy/PhoneWindow.java` / `core/java/android/app/Dialog.java` / `core/java/android/widget/PopupWindow.java` | Decor安装、Dialog实际Context管理器、Popup父W token |
| app | `core/java/android/app/Activity.java` / `ActivityThread.java` | attach / handleResumeActivity / performLaunchActivity |
| app | `core/java/android/view/Choreographer.java` / `ThreadedRenderer.java` | FrameDisplayEventReceiver / draw / syncAndDrawFrame |
| app | `core/java/android/app/servertransaction/LaunchActivityItem.java` | mActivityToken / mShareableActivityToken 等 token 族 |
| app/system_server | `core/java/android/app/servertransaction/WindowStateTransactionItem.java` / `WindowStateResizeItem.java` / `WindowStateInsetsControlChangeItem.java` | 窗口状态事务投递，客户端本地调用 W |
| app | `core/java/android/view/IWindowSession.aidl` / `InputEventReceiver.java` | relayoutAsync / oneway finishDrawing / onFocusEvent |
| system_server | `services/core/java/com/android/server/wm/WindowManagerService.java` | openSession / addWindow / relayoutWindow / createSurfaceControl / finishDrawingWindow / mWindowMap |
| system_server | `services/core/java/com/android/server/wm/Session.java` | addToDisplayAsUser / relayout / finishDrawing / remove |
| system_server | `services/core/java/com/android/server/wm/WindowState.java` / `WindowStateAnimator.java` | mClient / openInputChannel / createSurfaceLocked |
| system_server | `services/core/java/com/android/server/wm/ActivityRecord.java` / `WindowToken.java` / `DisplayContent.java` | Token（WeakReference）/ forToken / mTokenMap |
| system_server | `services/core/java/com/android/server/am/ProcessRecord.java` | WindowProcessController 的创建 |
| native（客户端/SF） | `frameworks/native/libs/gui/include/gui/BLASTBufferQueue.h`、`frameworks/native/services/surfaceflinger/Layer.h` | 客户端 BLASTBufferQueue 与 SF Layer，分别处于两侧 |
| app/system_server | `services/core/java/com/android/server/wm/WindowProcessController.java` / `ClientLifecycleManager.java` / `core/java/android/app/servertransaction/WindowStateResizeItem.java` | 进程运输与owner本地W调用分开 |
| app/native | `core/jni/android_graphics_BLASTBufferQueue.cpp` / `frameworks/native/libs/gui/BLASTBufferQueue.cpp` | 客户端native队列与producer Surface |
| system_server | `services/core/java/com/android/server/wm/InputMonitor.java` / `Session.java` | 输入窗口身份、Session级死亡和添加窗口集合 |

## 变更记录

| 日期 | 版本 | 说明 |
|---|---|---|
| 2026-11-13 | v1.1 | 普通窗口双账、注册/relayout/首帧与输入、销毁边界和对象表 |
| 2026-11-18 | v1.2 | 增加一个Activity窗口生长/更新/退出的连续叙事、3幅身份和反向路线图；细化WMImpl/Global数组/Session/W与Token，Dialog/Popup/匿名overlay同值不同义，内容container/BLAST及进程事务回owner W，现代Session级死亡与复用；保留原章节作对照，更新不精确API/计数表述 |
