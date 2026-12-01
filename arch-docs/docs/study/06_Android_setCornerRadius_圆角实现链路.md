---
title: "06 - Android setCornerRadius 圆角实现全链路"
date: "2026-11-27"
summary: "Android 16 圆角全链路：SurfaceView 的独立图层和宿主挖洞是两条路；事务要绑到帧上；SF 里父子半径怎么继承、三份半径各管什么；客户端自画怎么和 SF 协商；opaque 有两个通道。"
version: "v1.5"
author: "我"
---

**Transition 系列总入口**：[从应用启动到动画收尾的全链路导航](../android-transition-end-to-end-guide.html)。本篇负责圆角这一几何属性如何跨生产者、事务和合成阶段生效；帧生产见 [08 RenderThread](08_RenderThread_一帧渲染.html)，身份和父子关系见 [09 Layer](09_Android_Layer_概念.html)。

::: {.callout .info}
**源码基线：Android 16。** 正文源码用标准相对路径和符号定位。已对照的车机 ROM 私有逻辑标为「当前厂商实现」；厂商扩展与 AOSP 上游分别陈述，不把厂商实现当作 AOSP 基线。
:::

# 先搞清楚圆角到底改了什么

`SurfaceControl.Transaction.setCornerRadius` 修改的是 **Layer 的几何请求**，不是把一张 `GraphicBuffer` 的四角像素立即擦掉。已有 Layer 保持身份，客户端把半径和脏位写入事务，SF 在接受事务、更新快照和合成时解释这个请求。同一个 buffer 可以在不同几何关系下被显示，生产者不必因为每次半径变化重做内容。

`SurfaceView.setCornerRadius` 是这个能力的 View 层包装，但它不是「调用后立刻向 SF 提交一个 radius transaction」。调用后 View 先把数值缓存下来、请求重绘；独立 Surface 的半径要等到后续真正需要更新 Surface 状态时，才写进事务。与此同时，如果 SurfaceView 显示在宿主窗口下面，它还要在宿主 buffer 上挖一个对应的透明洞。这两件事相关，却不是同一次像素操作。

## 为什么需要这个 API

假设一个普通页面里有视频。文字、背景和按钮由 HWUI 画进宿主窗口的 buffer；视频由独立生产者输出进 SurfaceView 自己的 buffer。让父 View 使用 `clipToOutline` 可以裁前一张画布，但它拿不到后一张视频 buffer，也不会替播放器擦掉视频四角。因此「父 View 圆了」不自动推出「视频 Surface 圆了」。

| 方案 | 已有对象与操作 | 能影响谁 | 代价与未保证事项 |
|---|---|---|---|
| 普通 View 自画透明角 | 对 RecordingCanvas/RenderNode 设 outline，HWUI 绘制时裁剪 | 当前窗口画布内的内容 | 独立 Surface 不在这张画布中；还需透明格式和正确 opaque hint |
| 独立生产者自画 | 视频/地图生产者输出带 alpha 的 buffer | 该生产者的像素 | 改生产链路，未必支持透明格式；系统仍须提供期望几何 |
| SF Layer 圆角 | 把半径和 crop 随事务写入场景节点 | 该 Layer 及按规则继承的子层 | 可能请求 CLIENT 合成；继承有选择规则而非任意裁剪栈 |
| 宿主挖洞 | `SurfaceView.clearSurfaceViewPort` 调用 `Canvas.punchHole` | 宿主 buffer 的遮挡/透出区域 | 只对 z-below 的透出有意义，不能裁 z-above 的独立 buffer |
| 客户端自画协商 | SF 回报角，客户端自画并声明 | 本窗口内容和 SF 的重复裁剪决策 | 回调、重绘、声明和新 buffer 必须对齐，不能只收到回调就宣告成交 |

根本矛盾是：**内容在不同生产通道里异步生成，但圆角的最终视觉必须在同一个合成场景里保持一致。** Layer 几何把系统决定和像素生产解耦；客户端协商再把几何反馈给能正确自画的生产者。

## 六个基本事实

1. **半径是状态，不是像素。** 事务 setter 改 `layer_state_t`；buffer 内容不因 setter 调用直接变化。SurfaceView 的宿主挖洞则确实是另一张 buffer 上的绘制操作。
2. **生效有阶段。** 缓存、事务写入、apply、SF commit、snapshot、GPU 完成、display present 都有先后，不能把 API 返回当上屏保证。
3. **圆角使用本地像素坐标。** dp 要先转 px，父半径要映射到子层本地坐标，屏幕视觉半径还受 transform 影响。
4. **继承是有条件的。** 父子 crop、各自半径和角区域覆盖共同决定结果；子有自己的半径时不一定再叠一层父半径。
5. **三份半径不能互换。** `requestedRadii` 保留请求依据，`radii` 是合成当前使用的半径，`croppedRequestedRadii` 是客户端能安全自画的反馈。
6. **免重复裁剪不等于 DEVICE。** 非空自画声明、半径匹配、bounds 匹配才能清零 `radii`；当前 `hasRoundedCorners()` 还可能根据自画声明保持真，输出层仍可请求 CLIENT。

## 从这些事实倒推设计

如果从零设计，第一步是给稳定的场景身份放几何状态：buffer 每帧都在变，而窗口身份不变，几何挂在后者才稳定。第二步要把几何和其他变化放进同一份事务，避免屏幕上看到「新位置配旧半径」。第三步要让独立子 Surface 继承父的圆角，否则子画面会填满父窗口原本透明的角。第四步要保留「请求值」和「实际合成值」的区别，否则父在自画成功后把合成半径置零，子层下一次继承就会误以为父从未请求过圆角。

第五步是降低重复开销：SF 告诉客户端哪些角在当前 buffer/crop 内是完整可画的，客户端据此更新 root outline，并随帧声明自己画了什么。第六步是给声明设置可核验的条件，不能只凭一个「已画」布尔值就跳过裁剪。SF 核的是半径和 bounds，不是像素；因此透明像素、清屏和 opaque hint 仍然是客户端要守的契约。

# 一个类比：给玻璃配相框

Layer 像固定在墙上的透明画框，buffer 像每帧换进去的照片。SF 圆角是给画框装圆角遮罩，不是重新冲印照片。SurfaceControl 是改变画框的遥控器。SurfaceView 则像从别的印制口来的照片：父 View 的画笔只管自己的照片，不能凭父子 View 关系修改它。

宿主挖洞更像在上面的遮挡纸上剪一个口，让下面的照片透出来。照片在纸上方时，剪口没有裁照片的能力。这就是为什么同一段 `punchHole` 不能被描述成所有 Z 序下的 SurfaceView 圆角实现。

::: {.callout .warn}
**类比局限**：真实 SF 根据变换、crop 和自画声明派生快照，不是给所有子层永久套相同物理相框。反馈值还要检查当前 buffer 是否完整包含角区域；反馈为零不等于请求或合成半径为零。多个父子形状同时存在时，当前实现的择一近似也不是完美几何求交。
:::

## 三个渲染引擎的分工

| 维度 | HWUI / RenderThread | RenderEngine | HWC / Composer HAL |
|---|---|---|---|
| 所在位置 | 内容生产者进程，通常是 app | SurfaceFlinger 进程 | 厂商显示 HAL 与显示硬件 |
| 输入 | RenderNode 正式 display list、属性和纹理 | 多个 Layer 的 buffer、变换、裁剪、颜色/效果 | 逐层 buffer、frame、crop、blend、dataspace、composition type |
| 输出 | 窗口/离屏 HardwareBuffer | 合成用 client target 或截图等目标 | 最终显示提交与 present/release 同步信息 |
| 典型执行资源 | Skia + GL/Vulkan GPU | Skia GPU 合成 | overlay/显示处理硬件；某些实现也有厂商内部策略 |
| 本文圆角路径 | root RenderNode outline、`clipToOutline`、透明清屏 | `LayerSettings.geometry` → `SkRRect` → `clipRRect`/`drawRRect` | 标准逐层接口没有通用任意四角半径 setter |
| buffer 是否被重生产 | app 自画时产生新内容 | SF 裁剪时不改输入 buffer，而画进合成目标 | DEVICE 读取生产者 buffer，CLIENT 读取 client target |
| 主要成本 | 录制、纹理、渲染、透明区域处理 | 额外读取多层和写 client target、带宽/功耗 | plane 数量、格式和混合能力限制 |
| 不能推导的结论 | root 圆了不表示独立子 Surface 圆了 | CLIENT 不等于软件 Canvas 或 CPU 像素合成 | HWC 参与 present 不表示本层走 DEVICE |

**CLIENT 和 DEVICE 是合成分工，不是「有无 GPU」的粗略开关。** CLIENT 层由 RenderEngine 先画入 client target；HWC 仍负责这个目标的最终呈现，还可以同时处理其他 DEVICE 层。圆角自画成功后省掉一次 SF 圆角裁剪，只能说明绘制工作变少了，不能保证本层最终分配到 overlay。

当前 `OutputLayer.isClientCompositionForced` 的边界如下（原样摘录）：

```cpp
bool OutputLayer::isClientCompositionForced(bool isPeekingThrough) const {
    return getState().forceClientComposition ||
            (!isPeekingThrough && getLayerFE().hasRoundedCorners());
}
```

`RoundedCornerState.hasRoundedCorners()` 不只检查 `radii` 一个字段：它还检查非空的 `clientDrawnRadii` 是否等于 `requestedRadii`。所以一个常见的情形是——层已经自画成功、合成半径已清零，但仍满足这个条件。`isPeekingThrough` 是特定输出优化的例外；其他强制 CLIENT 的条件也各自独立存在。

# 组成与职责

| 组件 | 已有对象/字段 | 调用后改变什么 | 为什么需要独立存在 |
|---|---|---|---|
| `SurfaceView` | `mCornerRadius`、`mSurfaceControl`、`mBlastSurfaceControl` | 缓存半径、宿主挖洞、独立图层状态 | 连接 View 生命周期与独立内容生产 |
| SurfaceView container | `mSurfaceControl` | radius、crop、位置、相对 Z/alpha 等 | 给内容和背景子层共同挂几何 |
| SurfaceView BLAST 内容层 | `mBlastSurfaceControl` | buffer、destination frame、内容安全属性 | buffer 生产独立于宿主窗口 |
| SurfaceView 背景层 | `mBackgroundControl` | 背景颜色、可见性 | 覆盖 Surface 尚未就绪等状态；不是视频 buffer 本身 |
| `SurfaceControl.Transaction` | `what` 与 Layer 属性集合 | 写请求，merge/apply 后提交 | 原子携带几何与内容，不要求立即上屏 |
| `ViewRootImpl` | pending transaction、BBQ、cached radii | 把事务绑帧；处理反馈并触发遍历 | 宿主窗口帧是自画内容和声明一致的会合点 |
| `ThreadedRenderer` | root RenderNode、outline、opaque 基线 | root clip 和 Canvas opaque 设置 | 决定客户端像素是否真正透明 |
| `RequestedLayerState` | `cornerRadii`、`clientDrawnCornerRadii`、声明 crop | `merge` 合并客户端请求 | 请求值要与派生/输出状态分开 |
| `LayerHierarchyBuilder` | parent/relative/mirror 图 | 确定遍历路径与父快照 | 继承来自实际 Layer 关系，不来自任意 View 树 |
| `LayerSnapshotBuilder` | parent snapshot、几何、三份半径 | 重新选择/变换/计算反馈/去重 | 圆角条件决策核心 |
| `Layer`、回调统计 | `mCornerRadii`、callback handles | 给 buffer 事务统计挂反馈 | 让反馈与帧身份对应 |
| `LayerFE` / `OutputLayer` | snapshot / 每输出状态 | LayerSettings、CLIENT/DEVICE 决策 | 几何快照和输出能力不是同一层状态 |
| `SkiaRenderEngine` | 合成 canvas 和 LayerSettings | 构造 SkRRect 并绘制 | 完成 SF 仍承担的圆角像素工作 |

## SurfaceView 的三层与宿主窗口不是一张画布

`SurfaceView.createBlastSurfaceControls` 先创建 container，把它挂到 VRI bounds layer；再创建 BLAST 内容层，作为 container 的子层；背景 color layer 也挂到 container。BBQ 绑定的是 BLAST 内容层，而 `setCornerRadius` 事务写的是 container。这个设计让 radius/crop 可以传递给独立内容和背景，而不必修改视频像素。

::: {.diagram caption="SurfaceView：宿主挖洞与独立子图层是两条路径"}
```mermaid
flowchart TB
  W[宿主窗口内容 Layer<br/>HWUI 生产窗口 buffer] --> B[VRI bounds layer<br/>子 Surface 边界组织]
  B --> C[SurfaceView container<br/>mSurfaceControl<br/>radius / crop / relative Z]
  C --> V[BLAST 内容子层<br/>mBlastSurfaceControl]
  C --> BG[背景 color 子层<br/>mBackgroundControl]
  P[视频或地图生产者] --> Q[SurfaceView BBQ] --> V
  VIEW[SurfaceView draw / dispatchDraw] --> H[clearSurfaceViewPort<br/>Canvas.punchHole]
  H -->|只在 below 且 drawFinished 时| W
  C -->|父圆角按几何条件继承| V
  C -->|相同继承规则| BG
```
:::

`draw` 和 `dispatchDraw` 根据 `PFLAG_SKIP_DRAW` 分工：SurfaceView 跳过自身 draw 时，由 dispatchDraw 挖洞；有自身 draw 时，在 draw 中挖洞。两者共同的前提是 `mDrawFinished && !isAboveParent()`。这个门控有两个作用：避免内容尚未就绪时就先挖出空洞，也避免把 z-above 的显示错误地解释成 below 透出。

## Outline、矩形 crop 与圆角必须分开

| 操作 | 坐标与对象 | 真正保证什么 | 没有保证什么 |
|---|---|---|---|
| `View.setClipToOutline(true)` | View/RenderNode 本地画布 | HWUI 消费该 RenderNode 时裁剪 | 不会自动给独立 SC 写任意 Outline |
| `View.setClipBounds(Rect)` | View 本地矩形 | 当前 View 画布矩形裁剪 | 不等于 SF rounded crop |
| SurfaceView `setClipBounds` + clipping 配置 | 独立 SC 的 crop 路径 | 把矩形约束带到独立 Surface | 圆角数值仍需单独请求 |
| `clip_surfaceviews` / RT-driven clipping | RT 更新独立 Surface 的矩形可见边界 | 尽量跟随 RenderNode 的位置/裁剪变化 | 不把任意 Path outline 翻译成 SF 圆角 |
| `Transaction.setCrop` / `setWindowCrop` | Layer 本地矩形 | 限定图层绘制几何范围 | 单靠 crop 不产生曲线角 |
| `Transaction.setCornerRadius` | Layer 本地半径，结合有效 crop | 请求合成圆角 | 不能单独代表 buffer 内透明像素 |

例如视频 View 外面有一个圆角父布局。这时父布局 outline 控制的是宿主那张画布；RT 位置监听可能更新视频的矩形 crop；而视频本身的圆角，还要由 SurfaceView 半径事务或系统祖先的半径继承来完成。排障时要分别找这三条证据，不能把其中一条当成另外两条的成功证明。

# 流程 1：写入——从 SurfaceView.setCornerRadius 到 SF

## 七步连续叙事：缓存之后为什么还要等

初始时，SurfaceView 已有（或将创建）独立的 SC/BBQ，宿主 VRI 持有自己的绘制通道。应用调用 setter，只是把新的期望值放进 `mCornerRadius`。View 失效会安排 traversal；preDraw 时 SurfaceView 检查独立 Surface 的状态。如果除半径外没有任何被比较的字段变化，这次检查可能不进入事务分支——宿主仍会重新录制挖洞，而独立 SC 保持旧半径。这不是 SF 丢了半径，而是事务根本还没被写出来。

一旦创建、尺寸、位置等变化把门控打开，`performSurfaceTransaction` 就组装整份更新，并且始终带上缓存半径。这份事务交给 VRI 的绘制同步机制，不是立刻无条件 apply。VRI 再把它与具体的窗口帧/BBQ 事务关联，防止新半径和旧宿主内容错配。SF 接受事务时才合并请求；GPU 和最终 present 还在后面。

| 步骤 | 精确入口 | 已有对象 → 改字段/创建物 | 排序理由与尚未保证 |
|---|---|---|---|
| 1 | `SurfaceView.setCornerRadius` | 写 `mCornerRadius`，必要时初始化 CLEAR Paint，`invalidate` | 先保留期望；不保证事务已生成 |
| 2 | VRI traversal / SurfaceView preDraw listener | 失效安排绘制，调用 `updateSurface` | 独立 Surface 状态检查和宿主录制会合；不保证门控通过 |
| 3 | `SurfaceView.updateSurface` | 比较 creating/format/size/visible/alpha/position 等 | 避免每次 preDraw 全量发事务；**没有 radius 脏位** |
| 4 | `SurfaceView.performSurfaceTransaction` | radius 写入 container，另带 crop/destination/relative Z 等 | 各属性组成同一更新；尚未 apply/present |
| 5 | `SurfaceView.applyTransactionOnVriDraw` | 转交宿主 `ViewRootImpl.applyTransactionOnDraw` | 绑到实际宿主绘制，减少 hole/独立内容错帧 |
| 6 | VRI draw callback / BBQ 合并路径 | 把状态随本帧 buffer 提交，异常/未产 buffer 路径兜底 | 回调和队列完成工作要在提交前会合；没有保证 buffer 一定被显示 |
| 7 | native Transaction / SF 前端 | `what` 标记、corner radii 经 binder，`RequestedLayerState.merge` | SF 在 commit 中派生快照；提交返回不是圆角上屏 |

::: {.diagram caption="写入链路：缓存、变更门控、VRI绑帧与SF请求"}
```mermaid
sequenceDiagram
  participant U as App UI
  participant S as SurfaceView
  participant V as ViewRootImpl
  participant R as RT / frame work
  participant B as BLASTBufferQueue
  participant F as SurfaceFlinger
  U->>S: setCornerRadius(r)
  S->>S: mCornerRadius=r + invalidate
  V->>S: preDraw → updateSurface
  alt 其他比较状态变化或创建
    S->>S: performSurfaceTransaction
    S->>S: setCornerRadius(container,r)
    S->>V: applyTransactionOnVriDraw(tx)
    V->>R: draw callback / pending transaction
    R->>B: 状态与对应帧合并
    B->>F: setBuffer + geometry + apply
    F->>F: RequestedLayerState.merge
  else 仅半径变化而门控未过
    Note over S,F: 独立SC没有新半径事务
  end
  S->>V: below路径录制punchHole
  Note over V,F: 宿主挖洞更新不等于独立SC半径已更新
```
:::

## 三段关键原文：不能从 setter 的名字反推即时效果

`SurfaceView.setCornerRadius` 原文：

```java
public void setCornerRadius(float cornerRadius) {
    mCornerRadius = cornerRadius;
    if (mCornerRadius > 0f && mRoundedViewportPaint == null) {
        mRoundedViewportPaint = new Paint(Paint.ANTI_ALIAS_FLAG);
        mRoundedViewportPaint.setBlendMode(BlendMode.CLEAR);
        mRoundedViewportPaint.setColor(0);
    }
    invalidate();
}
```

`SurfaceView.performSurfaceTransaction` 的真正半径写入点，原文单行：

```java
surfaceUpdateTransaction.setCornerRadius(mSurfaceControl, mCornerRadius);
```

`SurfaceView.clearSurfaceViewPort` 的圆角 punchHole 参数，原文节选：

```java
canvas.punchHole(
        mTmpRect.left,
        mTmpRect.top,
        mTmpRect.right,
        mTmpRect.bottom,
        mCornerRadius,
        mCornerRadius,
        alpha
);
```

调用这段代码前，会先取 canvas 的 clip bounds；如果开启了 surface clipping 且 `mClipBounds` 非空，再做一次交集。半径为零时走矩形 punchHole。`mRoundedViewportPaint` 的历史初始化仍在 setter 中，但当前的挖洞执行点是 `Canvas.punchHole`，不能写成 Paint 本身直接裁了视频。

## 半径脏位缺失：什么办法可靠，什么办法只是碰巧

| 操作 | 是否直接写SF半径 | 为什么 |
|---|---|---|
| 只调用 `SurfaceView.setCornerRadius` | 不保证 | 缓存+invalidate，独立 Surface 变更门控无半径比较 |
| 紧接着 `requestLayout` | 不保证 | 布局完成后的比较值若仍相同，门控依然关闭 |
| 布局前/创建前设半径 | 创建事务会携带 | 创建打开门控，`performSurfaceTransaction` 重发缓存半径 |
| 半径伴随真实尺寸/位置/格式/可见状态变化 | 门控通过时携带 | 有比较字段真实变化；还要满足VRI/Surface有效等前提 |
| 持有合法SC后明确提交 `Transaction.setCornerRadius` | 直接写请求 | 不经过 SurfaceView radius 脏位；要自己协调crop和宿主hole |
| 平台为SurfaceView补半径脏位 | 设计上可靠的修正方向 | 需要把期望/已提交半径分别记录，并绑帧更新；本篇不把建议假称现有实现 |

::: {.callout .danger}
**最重要的排障分岔**：先检查「半径事务是否生成」，再检查 SF 如何解释它。只看到 setter、invalidate 或一次新的窗口 buffer，不能证明独立 Surface 收到了新半径。人为改变一像素尺寸虽然可能打开门控，却会引入 buffer 重配和视觉抖动，不是正确 API 契约。
:::

# 流程 2：生效——SF 合成时把圆角画出来

## 八步连续叙事：请求、继承、反馈、绘制各做一次决定

SF 这边已有 RequestedLayerState 和层级图。半径事务到达后，前端 `merge` 合并客户端字段并记录变化；快照更新不会把请求原封不动当成最终屏幕几何，而是结合父路径、变换、crop 和保护内容重新推导。`updateRoundedCorner` 一开始就清空本次状态，所以半径撤销后不会靠残留快照自动继续存在。

接着处理父设置：父 crop 映射到子本地坐标；父自画消除了合成半径时，从保留的请求半径继承。然后处理本层设置，按有效性和几何在父、子之间选择；最后计算客户端反馈和自画去重。只有剩下的合成工作才进 LayerFE/RenderEngine。输出合成类型另有自己的判断，不能从某个字段被置零就直接越过它。

| 步骤 | 方法 / 数据 | 具体状态变化 | 尚未保证 |
|---|---|---|---|
| 1 | `RequestedLayerState.merge` | `layer_state_t::merge` 合并 `cornerRadii` 和 `what`；自画声明另有变化位 | 只是请求，未决定继承和屏幕形状 |
| 2 | `LayerSnapshotBuilder` 的快照更新 | 半径/声明、Geometry、BufferUsageFlags等相关变化触发圆角重算 | 不是每个普通buffer更新都完整重算层级 |
| 3 | `updateRoundedCorner` 开始 | 清旧rounded state；保护内容策略可直接返回 | 清空不代表客户端旧outline已退休 |
| 4 | 生成 `parentSettings` | inverse localTransform变换父crop和半径；必要时用父requested值 | 不等于所有子层无条件继承 |
| 5 | 生成 `layerSettings` 并选择 | 本层请求半径 + croppedBufferSize；按有效性/strict inside/overlap选最终设置 | 父子两个圆角不是任意clip stack求交 |
| 6 | `getClippedClientRadii` / 自画判断 | 计算croppedRequestedRadii；三条件匹配时清radii并保留必要依据 | 反馈零不清SF请求；声明匹配不验像素 |
| 7 | `LayerFE.prepareClientComposition` / `OutputLayer` | 设置rounded geometry；按输出请求CLIENT等合成类型 | radii零不保证DEVICE，HWC还有能力/validate规则 |
| 8 | `SkiaRenderEngine` | bounds+crop+radii构造SkRRect，clip/draw圆角并抗锯齿 | GPU提交后还要等完成和显示present |

::: {.diagram caption="SF圆角完整决策：保护、父子选择、自画与输出"}
```mermaid
flowchart TB
  A[请求/几何/声明变化] --> B[清本次rounded state]
  B --> C{保护内容且策略跳过?}
  C -->|是| Z[保持空状态返回]
  C -->|否| D[父crop/radii逆变换<br/>父自画时继承requestedRadii]
  D --> E[本层设置<br/>request非空且crop非空才有效]
  E --> F{父子都有效?}
  F -->|是| G{父crop四边严格在子crop内?}
  G -->|是| P[选父设置]
  G -->|否| L[选本层设置]
  F -->|否| H{只有本层有效?}
  H -->|是| L
  H -->|否| I{父有效且覆盖父角区域?}
  I -->|是或子crop为空的保守判断| P
  I -->|否| Z2[无有效圆角]
  P --> K[计算croppedRequestedRadii]
  L --> K
  Z2 --> K
  K --> M{非空声明 + 半径相等<br/>+ bounds与声明crop相等?}
  M -->|是| N[保留请求依据<br/>radii清零免重复裁剪]
  M -->|否| O[保留SF合成radii]
  N --> T[OutputLayer独立决定CLIENT/DEVICE]
  O --> T
  T -->|需要客户端合成| R[LayerSettings → SkRRect → RenderEngine]
```
:::

## 三份半径加声明：同名近似最容易造成误读

| 字段 | 意义 | 常见来源 | 不能拿它证明什么 |
|---|---|---|---|
| requested `cornerRadii` | 客户端写到该Layer的原始半径请求 | 单值/四角事务 | 未包含最终父继承和crop选择 |
| snapshot `requestedRadii` | 本次保留的请求依据 | 本层请求，或当前厂商实现补存的继承值 | 不一定是SF仍要画的半径 |
| snapshot `radii` | 合成当前采用的半径 | 选本层/父后，可能被自画匹配置零 | 零不代表没有视觉圆角，也不保证DEVICE |
| snapshot `croppedRequestedRadii` | 给客户端的有效角反馈 | 所选radii、cropRect、sourceBounds计算 | 某角零不意味着SF对那个角不裁剪 |
| requested `clientDrawnCornerRadii` | 客户端声明自己输出的角 | VRI的随帧Transaction | 不是SF检查到像素后自动生成 |
| `clientDrawnCornerRadiusCrop` | 声明对应的本地几何边界 | `ThreadedRenderer.getRoundedClipBounds` | 不是随便一个View的rect，也不是屏幕frame |

四角顺序要分清两套。Java 四参 API 的顺序是 **topLeft、topRight、bottomLeft、bottomRight**；构造 Path 的顺时针八元素数组则是 **TL(x,y)、TR(x,y)、BR(x,y)、BL(x,y)**。两种顺序在下游会做转换；不能直接把四参顺序当成 Path 数组顺序。

## 父子选择完整决策表

| 条件组合 | 采用设置 | 关键细节 |
|---|---|---|
| `skipRoundCornersWhenProtected && requested.isProtected()` | 空rounded state | 与RenderEngine保护内容支持有关，不能泛称所有安全窗口都无圆角 |
| 本层请求半径非空，crop非空，父无有效半径 | 本层 | 「本层有效」同时要求非空半径和非空crop |
| 父子都有效，父crop四条边都严格位于子crop内 | 父 | 使用`>`和`<`，边界相等并不算strict inside |
| 父子都有效但strict inside任一项不成立 | 本层 | 这是择一近似；源码承认可能产生artifact |
| 本层无效，父有效，子crop覆盖父某个角区域 | 父 | 只在角区域可能受影响时继承，避免无谓裁剪 |
| 本层crop为空，父有效 | 角覆盖判断保守返回true，因此可继承 | 空crop不一律等于无圆角；后续几何/可见性仍可使自身无像素 |
| 本层/父都无有效设置 | 空 | 不恢复前一帧旧rounded state |
| 父已经由客户端自画，父radii为空而保留请求值 | 用父requested半径作继承输入 | 免重复裁剪是对父自身，不应切断独立子Surface所需规则 |
| sourceBounds不能完整包含某角区域 | 该角反馈为零 | 客户端无法安全自画完整角；SF仍可承担原裁剪 |
| 非空自画声明、反馈匹配、bounds匹配 | 本层radii清零 | 非空条件防止「全零碰巧等于全零」被当自画成交 |

「完整角回读零」要从客户端可画的范围来理解。假设圆角裁剪在父层外边缘，而子 buffer 只覆盖中间一块：它可能需要受父约束，却不拥有完整角区域的像素。这时让它在自己的四角擅自画一个圆角，反而会切掉中间内容，所以反馈应退化为零。反馈是自画建议，不是把请求取消。

## 自画三条件源码

以下为当前已对照源码的原文节选：

```cpp
if (!requested.clientDrawnCornerRadii.isEmpty() &&
    requested.clientDrawnCornerRadii == snapshot.roundedCorner.croppedRequestedRadii &&
    snapshot.geomLayerBounds == requested.clientDrawnCornerRadiusCrop) {
    // If the client drawn radius matches the inherited/requested radius
    // and the geometric layer bounds match the client crop then surfaceflinger
    // does not need to draw rounded corners for this layer
    snapshot.roundedCorner.radii = gui::CornerRadii(0.f);
}
```

这三个条件分别要求：存在非空的自画声明、声明与 SF 裁剪后的请求半径一致、几何 bounds 与声明 crop 一致。三者同时成立时，本层合成半径清零，SF 不再重复裁剪。

## 从 LayerSettings 到 SkRRect：最终哪一张图被裁

LayerFE 从快照取 `radii` 和 `cropRect`，写入 RenderEngine geometry。RenderEngine 把 layer boundaries、rounded crop 和每角半径组合成一个圆角矩形。实际绘制可以走圆角裁剪，也可以走适合的圆角绘制路径，并使用抗锯齿；如果该层被自画豁免，合成半径为空，本层就不会重复执行这次 rounded clip。

这一步改变的是 client target 里的合成结果，不是把输入 `GraphicBuffer` 原地修改。后续另一个镜像路径/输出如果几何不同，仍可以基于同一份输入 buffer 得到不同的派生状态。阴影、背景模糊和圆角可能组合出现，但它们走的是不同字段与绘制分支；不能把「阴影有圆角」当成「所有独立子 Layer 都自动做了相同 clip」的证据。

# 流程 3：回读协商——SF 把有效半径报回应用

## 八步连续叙事：反馈不等于立即成交

初始时，SF 已经算出本帧所用的快照，而窗口 BBQ 正在向同一个内容 SC 提交 buffer。处理 `eBufferChanged` 时，SF 把本次反馈半径挂到仍负责 latch/统计的 Layer 上，事务完成统计会带着它回到客户端。反馈到达时，GPU/显示链路可能正在处理别的帧，UI 也还不一定已经跑过一次 relayout；因此必须保留帧号、SC 身份和 BBQ 来源。

当前厂商 VRI 为每个 BBQ 创建自己的回调。native 回调先检查 flag 和合法性、丢掉完全相同的报告，然后把更新投到 UI 线程。UI 这边再次确认窗口还存在、来源队列仍是当前队列，才更新缓存、失效并强制 WMS relayout。随后遍历内的 renderer 分支把四角和 rounded bounds 随 draw 声明给 SF，并更新 root outline。SF 下一次重算时做三条件判断。整个闭环可能跨多帧，不能把回调数量或一次 invalidate 当成功指标。

| 步骤 | 方法/对象 | 输出或依赖 |
|---|---|---|
| 1 | SF buffer状态处理 | `Layer.setCornerRadii(snapshot.roundedCorner.croppedRequestedRadii)`，反馈与内容事务关联 |
| 2 | `Layer.releasePendingBuffer`等统计收尾 | callback handle携带corner radii及frame信息；不是重新决定系统期望 |
| 3 | `TransactionCallbackInvoker` | 汇总SurfaceControlStats，送到客户端事务完成监听 |
| 4 | `BLASTBufferQueue.transactionCallback` | 按匹配SC取统计；有cornerRadii且注册回调时分发 |
| 5 | VRI `createCornerRadiiCallback(originBbq)` | flag/数组/相同报告过滤；投UI，检查`mAdded`与originBbq |
| 6 | VRI UI处理与`performTraversals` | 更新缓存，invalidate+forceWmRelayout；在renderer/有效SC条件下随draw声明 |
| 7 | `ThreadedRenderer.setCornerRadius` | 缓存半径，更新RootRenderNode outline/clip和Canvas opacity；零值也退休旧clip |
| 8 | `LayerSnapshotBuilder.updateRoundedCorner` | 新buffer对应声明满足三条件才免重复SF裁剪；仍独立决定输出类型 |

::: {.diagram caption="当前回读闭环：按BBQ过滤、UI更新、声明与新buffer会合"}
```mermaid
sequenceDiagram
  participant S as SF / Layer
  participant T as TransactionCallbackInvoker
  participant B as 当前BBQ
  participant C as 队列专用radii callback
  participant U as VRI UI线程
  participant H as ThreadedRenderer
  S->>T: frame stats + croppedRequestedRadii
  T->>B: transaction completed stats
  B->>C: onCornerRadiiChanged(float[4])
  C->>C: flag / 四值合法 / 报告去重
  C->>U: mHandler.post
  U->>U: mAdded && currentBBQ==originBBQ
  U->>U: 更新cached radii<br/>invalidate + forceWmRelayout
  U->>H: setCornerRadius（包括零值）
  H->>H: outline / clip / Canvas opaque
  U->>B: applyTransactionOnDraw<br/>clientDrawn四角 + rounded bounds
  B->>S: 新buffer与声明合并提交
  S->>S: 三条件判定 + 保留继承依据
```
:::

## 当前与旧未验证方案必须分开

| 环节 | 旧记录中的缺口/方案 | 当前已核车机实现 |
|---|---|---|
| 回调线程 | 直接在native回调侧更新VRI状态的风险 | 用`mHandler.post`在UI更新VRI |
| 报告去重 | 重复报告可能造成重复遍历 | callback先比较最近四角数组，UI再比较cached CornerRadii |
| BBQ替换 | 旧队列迟到反馈污染新窗口 | 每BBQ的`originBbq`，UI执行时检查是否仍为当前队列 |
| 遍历门控 | 只invalidate但声明在relayout内 | 半径真实变化后`forceWmRelayout()` |
| 半径归零 | 只在半径非空时声明，旧claim持续有效 | flag开且SC有效时也声明零值，退休旧claim |
| renderer缓存 | 空半径提前return前未更新缓存可复活旧clip | 当前先缓存半径，再在空分支关clip并更新opacity |
| Canvas opaque | 有圆角仍按不透明画布处理 | 保存请求基线，effective opaque与半径联动 |

当前VRI声明块原文节选（并不再要求半径非空）：

```java
if (setClientDrawnCornerRadii() && mSurfaceControl.isValid()) {
    applyTransactionOnDraw(mTransaction
            .setClientDrawnCornerRadius(mSurfaceControl, mCornerRadii.topLeft,
            mCornerRadii.topRight, mCornerRadii.bottomLeft,
            mCornerRadii.bottomRight,
            threadedRenderer.getRoundedClipBounds()));
    threadedRenderer.setCornerRadius(mCornerRadii);
}
```

零值声明不会因为 SF 自画判断要求「非空」而无效。它的目的不是用零半径去取得自画豁免，而是**覆盖请求状态里旧的非零 clientDrawn 声明**。覆盖之后，SF 不会再把过时的四角 claim 当成现状；renderer 也关闭旧 outline。只取消 UI clip 但不退休 SF 声明，或者只退休声明却不更新 renderer 缓存，都不算完整撤销。

## 两个 opaque 通道：一个决定生产，一个影响消费

| 通道 | 谁使用 | 对像素生产/合成的作用 | 常见误区 |
|---|---|---|---|
| Canvas opaque | HardwareRenderer/CanvasContext/SkiaPipeline | `renderFrameImpl`是否先清透明；根clip外是否遗留旧buffer像素 | 以为关outline自然会清掉旧角，或SC opaque=false就能触发生产清屏 |
| SurfaceControl opaque | VRI/SC事务 → SF快照 | 影响内容不透明判断、遮挡和混合 | 以为透明格式就不必更正opaque hint，或把它当HWUI清屏开关 |

当前 `ThreadedRenderer` 保留的是**调用方请求的不透明基线**，再按圆角派生 effective Canvas opaque。不能永久用 false 覆盖基线：否则圆角退回零后，原窗口的优化也恢复不回来，还更容易和后续 setup/insets 变化互相覆盖。

原文节选：

```java
@Override
public void setOpaque(boolean opaque) {
    mRequestedCanvasOpaque = opaque;
    updateCanvasOpacity();
}

private void updateCanvasOpacity() {
    // A rounded root clip leaves transparent pixels even in an otherwise opaque window.
    super.setOpaque(mRequestedCanvasOpaque
            && (mCornerRadii == null || mCornerRadii.isEmpty()));
}
```

HWUI的相应生产分支原文：

```cpp
if (!opaque) {
    canvas->clear(SK_ColorTRANSPARENT);
}
```

root clip 只能约束随后画进去的内容，不会自动把复用 buffer 里本次没覆盖的角外像素变成透明。圆角期间让画布非 opaque，再配合正确的 damage/重绘，才能建立起稳定的透明角。SF 的 opaque 通道还必须符合实际输出契约；两个通道一前一后，不可互相替代。

# 更新时机汇总

## SurfaceView、WMS与Shell分别从哪里启动

| 触发者 | 真实入口/路径 | 改动内容与时机 | 要另查的依赖 |
|---|---|---|---|
| 应用设置SV半径 | `SurfaceView.setCornerRadius` | 期望缓存+invalidate | Surface更新门控是否打开 |
| SV首次创建/重新附着 | `updateSurface`、`createBlastSurfaceControls` | 创建container/BLAST/background，携带缓存radius | Surface有效、drawFinished、BBQ和同步组 |
| SV大小变化 | holder setFixedSize、layout size变化 | buffer/destination/crop更新并携带radius | 新大小buffer是否已生产 |
| SV格式/可见性变化 | holder setFormat、setVisibility、window visibility | 可能重建/隐藏/显示Surface | 旧队列/旧buffer的释放与首帧 |
| SV位置/变换hint/relative Z变化 | setFrame、preDraw、位置监听等 | 更新位置/尺寸/相对排序；相关事务携带radius | RT-driven位置工作与宿主swap前会合 |
| SV clipBounds变化 | `setClipBounds` | 矩形crop，below圆角viewport可能需invalidate | 不会把任意outline变圆角事务 |
| 任意合法SC显式设置 | `Transaction.setCornerRadius` + apply | 不依赖SV门控 | 动画/内容几何应在同一事务中 |
| WMS letterbox | `AppCompatRoundedCorners.updateRoundedCornersIfNeeded` | 给windowSurface写crop和系统要求半径 | 窗口条件、insets、可见性与兼容模式 |
| Shell PiP | `PipSurfaceTransactionHelper.round` | 入PiP/resize时按当前或缩放补偿半径更新leash | source/destination bounds、matrix、动画交接 |
| 系统insets/显示圆角 | `InsetsState` / `RoundedCorners`进入WMS计算 | 设备几何作为系统半径/crop依据 | Insets对象不是自动对每个View/SC执行clip |
| 回读半径变化 | VRI队列专用callback | 当前厂商代码触发invalidate+forceWmRelayout | 旧队列过滤、renderer有效、随draw声明 |

## SF什么时候重算，而不是什么时候有buffer

普通只换像素的 buffer 更新可以走内容快路径。会触发圆角重算的，是那些能改变结果的状态：请求半径/自画声明、Geometry、保护 buffer usage 等。父几何变化还可能要求向子路径传播。快照重用能节省遍历，代价是必须正确维护 Changes；因此不能拿「已经 queue 了一帧新 buffer」去替代「触发了半径/几何更新」的证据。

### PiP缩放为什么会调半径

Layer 本地半径会跟着 matrix 缩放一起变。如果只是把原窗口缩小，原本 20px 的角在视觉上也会缩小。`PipSurfaceTransactionHelper.round` 的 bounds 版本根据 source/destination 尺寸计算补偿，给 leash 写调整后的半径，避免视觉角随动画变化失控。这里的 radius、crop、matrix 都属于动画几何，要统一检查，不能只看一个常量值。

### surface insets为什么影响声明crop

ThreadedRenderer 的 rounded bounds 考虑了 surface insets，所以 root 的绘制范围和内容 View 矩形未必相同。声明 crop 必须对应 renderer 真正用于 outline 的范围，而不是拿 `getWidth/getHeight` 随手构造一个 rect。SF 比较的是 `geomLayerBounds` 和声明 crop；即使四角数值完全相同，坐标范围只差几个像素也无法去重。

# 生命周期、线程与性能

| 阶段 | 线程/进程 | 主要成本 | 排序和资源约束 |
|---|---|---|---|
| setter/View失效 | app UI | 轻量字段和遍历安排 | 不调用显示HAL，不等GPU |
| 宿主录制hole/outline更新 | UI，录制到staging | display list重录、Path/outline更新 | RT同步前不能消费未交接staging |
| RenderNode消费/清透明 | RenderThread | GPU绘制、damage和buffer复用 | nonopaque清屏要与实际clip及damage一致 |
| SV位置事务frame work | 工作池/RT协调 | 几何计算和事务生成 | CanvasContext在swap前等frame-work futures，不是等displaypresent |
| SF请求/快照 | SF主线程 | 事务merge、变换/继承、Changes传播 | 不每帧重建所有未变层级 |
| SF client composition | RenderEngine | 读layer buffer+写client target、抗锯齿 | protected内容能力限制可能跳过 |
| 反馈native回调 | 事务监听/BBQ回调线程 | 四角报告、统计匹配 | 不直接改VRI UI状态 |
| VRI反馈处理 | UI | 去重、relayout、renderer状态、随帧声明 | 旧BBQ迟到回调必须丢弃 |
| display与buffer收尾 | HWC/SF/客户端 | present和release fence | 接收统计、画出内容、上屏和可复用不同 |

<span id="关键取舍"></span>

## 性能不能只问「画圆角贵不贵」

圆角自身的曲线运算通常不是唯一瓶颈。更大的代价可能来自 CLIENT 策略引入的全窗口读写、多个透明层混合、全屏 damage、频繁 relayout 或 buffer 重建。反过来，只改 Layer 半径且已有合适 buffer 时，可以省去 UI 内容重生产，但 SF 状态更新和可能的 client composition 仍然需要。

| 设计决策 | 备选 | 为什么这样选 | 代价/测量点 |
|---|---|---|---|
| SV更新门控 | 每次preDraw全发 | 避免无变化事务与尺寸同步干扰 | 缺radius dirty时纯半径变更漏发 |
| 绑宿主draw | 任意时刻apply | 几何/hole/内容尽量原子 | 没产buffer路径需兜底，回调链更复杂 |
| 父子半径择一 | 完整多圆角clip stack | 当前实现较轻量 | strict-inside近似有artifact |
| 回报可完整自画的角 | 回报原始请求一律让app画 | 避免客户端切错局部buffer角 | 反馈零和SF半径不同，理解成本高 |
| 缓存并去重反馈 | 每报告都relayout | 降低重复遍历 | 要正确处理BBQ替换和零值退休 |
| 维护opaque请求基线 | 永久setOpaque(false) | 圆角归零可恢复非圆角优化 | 需要在setup/半径变更处持续派生 |

## 动画和持续更新的两个预算

动画每帧改半径时，既有提交预算，也有重绘预算。如果 SF 独自裁剪，主要增加的是合成几何更新；如果客户端也跟随半径重画，则可能增加 UI relayout、root outline 和透明清屏。看起来只是变一个数字，却能同时走两条链。应该按帧号观察「系统新请求」「反馈」「客户端新声明」「实际新 buffer」是否收敛，不要用持续 forceWmRelayout 掩盖重复的不匹配。

# API、用法与适用场景

## API和开关速查

| API/开关 | 作用 | 可用范围与条件 | 注意点 |
|---|---|---|---|
| `SurfaceView.setCornerRadius(float)` | 统一半径期望与below宿主洞 | 平台隐藏API | 无独立radius脏位，不保证即时SF更新 |
| `SurfaceView.setEnableSurfaceClipping` | 控制Surface是否随View clipBounds裁矩形 | 平台路径 | 和RT-driven clipping共同检查，不等于outline半径 |
| `SurfaceView.setClipBounds` | View与独立Surface矩形裁剪协调 | 按配置/硬件加速路径 | below圆角viewport变化需重录洞 |
| `Transaction.setCornerRadius(sc,r)` | 四角统一SF几何请求 | 合法SC；平台隐藏API | px，本地坐标；显式apply或绑帧 |
| `Transaction.setCornerRadius(sc,tl,tr,bl,br)` | 四角全量请求 | `setClientDrawnCornerRadii()`相关flag开启 | 当前关闭时警告并return；0是直角 |
| `Transaction.setClientDrawnCornerRadius` | 声明客户端已画的四角和crop | 协商开关/平台权限路径 | 非空/相等/bounds三条件；不是任意app声称后SF验像素 |
| `ThreadedRenderer.setCornerRadius` | 更新rootoutline和Canvas opaque | VRI内部协商 | 不供业务绕过生命周期随意调用 |
| `View.setOutlineProvider` + `setClipToOutline` | 普通View自画clip | 公共View API | 只裁当前HWUI内容，不裁独立视频buffer |
| `Transaction.setCrop` / `setWindowCrop` | Layer矩形几何范围 | 平台SC事务 | crop+radius共同决定形状 |
| `set_client_drawn_corner_radii` | 四角请求与客户端协商关键flag | aconfig版本/设备配置 | flag开不等于claim已匹配或已上屏 |
| `clip_surfaceviews` | 独立Surface随RT裁剪的功能路径 | 版本/flag/硬件加速 | 主要是矩形裁剪传播，不能替代圆角请求 |

## 用法一：普通View的圆角内容

这是公共API示例，不涉及独立Surface：

```java
float radiusPx = 24f * view.getResources().getDisplayMetrics().density;
view.setOutlineProvider(new ViewOutlineProvider() {
    @Override
    public void getOutline(View v, Outline out) {
        out.setRoundRect(0, 0, v.getWidth(), v.getHeight(), radiusPx);
    }
});
view.setClipToOutline(true);
view.invalidateOutline();
```

前提是 View 尺寸有效、背景/内容能在 outline 范围内正确绘制。这个示例不会给 SurfaceView 的独立内容 SC 发半径事务。如果示例 View 内部包含视频独立 Surface，必须回到本文的两条路径，而不是继续增加更多父 View outline。

## 用法二：平台侧SC显式设置单侧角并绑定几何

以下为**平台/系统代码示例**，不是普通SDK app可直接使用的API：

```java
void updateDriverPanel(SurfaceControl panel, Rect crop, float radiusPx) {
    if (panel == null || !panel.isValid()) return;
    try (SurfaceControl.Transaction tx = new SurfaceControl.Transaction()) {
        tx.setWindowCrop(panel, crop);
        tx.setCornerRadius(panel, radiusPx, 0f, radiusPx, 0f);
        tx.apply();
    }
}
```

显式 apply 只示范请求的提交。真实的动画/窗口生产代码应把 crop、matrix、半径和对应内容放进已有的同步事务或 draw/BBQ 路径，避免旁路 apply 和新 buffer 错配。四参调用须核对 flag。撤销可以显式四角全零；如果客户端协商已有旧 claim，还需要 VRI 的零值声明和 renderer 更新，不能拿系统请求归零代替整个闭环的退休。

## 真实使用者与替代方案

| 场景 | 为什么适合Layer圆角 | 已对照调用方或来源 |
|---|---|---|
| 独立视频/地图Surface | 宿主画布无法改其像素 | `SurfaceView.performSurfaceTransaction` |
| 兼容模式letterbox窗口 | 系统统一决定边界和半径 | `AppCompatRoundedCorners.updateRoundedCornersIfNeeded` |
| PiP进入/resize动画 | 半径跟几何随事务更新 | `PipSurfaceTransactionHelper.round` |
| 车机单侧面板 | driver/passenger角配置不同 | 系统侧按侧别下发四角配置 |
| 窗口客户端自画 | 知道系统反馈后输出透明角，免重复裁剪 | VRI反馈→ThreadedRenderer路径 |

| 不适用目标 | 为什么不合适 | 替代 |
|---|---|---|
| 一个普通小View的局部任意Path | 没必要创建跨进程Layer，SF圆角也不是任意Path | View outline/Canvas裁剪 |
| 导出真正已裁好的图片/视频 | Layer裁剪不修改输入buffer | 离屏渲染/编码生产链中处理alpha |
| 改点击/触摸区域 | 几何圆角不自动定义输入region | View hit-test/WindowInfo touchableRegion |
| 保证获得硬件overlay | 圆角字段和CLIENT策略不提供这个保证 | 测量OutputLayer/HWC validate与硬件限制 |
| 用请求半径作为屏幕固定px | transform会改变视觉尺寸 | 计算本地补偿，统一核matrix和crop |

<span id="最常见的坑"></span>

# 常见坑与排查

| 现象 | 先查哪一阶段 | 可能原因 | 下一步 |
|---|---|---|---|
| setter调用但独立内容直角 | 事务生成 | SV无radius脏位、门控未过 | 查creating/size/position等与实际下发 |
| 洞是圆的，视频还是直角 | 两生产通道 | 宿主hole更新，独立SC旧radius或z-above | 查container radius/继承/relative Z |
| root圆角但SurfaceView越出角 | SF继承 | 父自画后请求依据丢失、crop/变换错误 | 查父requestedRadii、子localTransform和overlap |
| 一直四角，系统已经改单侧 | 回读与声明 | frame不变、旧relayout门未打开或旧BBQ污染 | 查originBBQ/UI处理/forceWmRelayout/claim |
| 半径变大后角外仍有旧像素 | 像素生产 | opaque不clear或damage遗漏 | 查effective Canvas opaque、bufferAge回填 |
| 清零后又突然恢复旧角 | renderer缓存/声明退休 | 空分支未缓存、旧claim或迟到callback | 查cached radii、零声明、队列来源 |
| 四参数值没下到native | API开关 | feature flag关闭 | 查当前flag和warning，不只看上游值 |
| 反馈某角为0 | 几何反馈 | sourceBounds不完整包含该角 | 别当请求取消，查SFradii和sourcebounds |
| 半径相同却SF继续裁 | 自画匹配 | crop/bounds不等，或声明非空条件未满足 | 对齐本地坐标、insets和声明crop |
| radii=0但仍CLIENT | 输出决策 | hasRoundedCorners仍真/其他强制条件 | 查自画与requested相等、forceClientComposition、输出能力 |
| protected内容圆角缺失 | 保护内容策略 | RenderEngine保护支持限制导致跳过 | 核skipRoundCornersWhenProtected和bufferusage |
| requestLayout没帮助 | SV门控 | 实际几何比较未改变 | 不人为抖尺寸，考虑明确radius更新路径 |
| 持续掉帧或功耗增大 | 性能 | client target带宽、全屏clear、重复relayout | 用FrameTimeline/RT/SF和输出类型联合定位 |

## 按帧取证：一套比打印radius更有用的检查顺序

1. **身份**：确认目标是宿主窗口、SV container、BLAST子层还是转场leash；不能拿同名不同SC拼日志。
2. **请求**：记录统一四角和crop的写入时刻，确认开关、门控和提交路径。
3. **快照**：核父路径、requested/radii/cropped反馈、几何bounds和自画声明。
4. **反馈**：关联frameNumber、SC/BBQ身份和UI执行时刻；迟到旧队列数据应被丢弃。
5. **生产**：核rootoutline、Canvas opacity、buffer格式、damage/clear，确认角外真的透明。
6. **声明**：核四角和rounded crop何时随哪个draw/BBQ事务提交，包括归零。
7. **输出**：核CLIENT/DEVICE、RenderEngineclip、显示present；不要从提交回调跳到屏幕结论。

# 苏格拉底提问

## 基础检验

**Q1 [L1 概念澄清]：setCornerRadius改的是像素吗？SurfaceView的洞又改了谁？**

<details>
<summary>参考思路</summary>

SC setter改Layer几何请求，输入buffer没有被原地擦角。SF剩余裁剪在合成目标上发生。SurfaceView的punchHole是在宿主画布上生产透明洞，只对below透出有意义，独立视频buffer仍要由SF几何或其生产者处理。二者可以暂时不同步，这正是要绑帧和检查门控的原因。

</details>

**Q2 [L2 假设探查]：设置20px、看到radii=0，是否说明屏幕已经直角而且一定走DEVICE？**

<details>
<summary>参考思路</summary>

两部分都不成立。20是Layer本地px，transform会改变屏幕尺寸；radii零可能是自画去重而非请求撤销。当前hasRoundedCorners还会根据clientDrawn和requested相等保持真，输出仍可请求CLIENT。必须结合请求依据、appoutline、像素、输出策略判断。

</details>

## 进阶追问

**Q3 [L3 因果追问]：删掉SurfaceView.updateSurface门控、每次preDraw都发全量事务能修一切吗？**

<details>
<summary>参考思路</summary>

它能让缓存半径更常下发，但代价是每次绘制都做状态/事务工作，并扩大和尺寸/父Surface切换的协调负担。更重要的是它不修opaque旧像素、回读relayout、bounds匹配或独立子继承。更合理的设计是让真正的半径变化有明确脏位，并保持已有绑帧语义；该建议不是本次源码已有保证。

</details>

**Q4 [L4 边界测试]：什么情况下反馈零但SF仍裁圆角，什么情况下空crop还能继承？**

<details>
<summary>参考思路</summary>

sourceBounds无法完整包含某角时，给客户端的那个角反馈零，防止它在自己局部buffer四角乱裁；合成半径可继续存在。本层crop为空时本层设置无效，但childOverlapsParentCornerRegion保守返回true，父有效时可继承。是否最终有自身像素还要看bounds和可见性，不能把这两条当无条件显示保证。

</details>

**Q5 [L5 关联迁移]：圆角、阴影、模糊、输入region能共用一个「形状」状态吗？**

<details>
<summary>参考思路</summary>

它们都可随SC事务提交，但职责不同：圆角约束合成几何，阴影是外扩效果，blur采样其他内容，输入region决定事件命中。相同边界可以作为共同设计依据，却不是同一个字段或同步链。用圆角裁图不能自动改变触摸区域，用blur效果也不证明独立Surface按父outline裁了。

</details>

## 思想实验：如果HWC真的支持任意四角半径

假设新硬件支持逐层四角、抗锯齿和父子裁剪。能否删掉 SF/客户端圆角协商？先把问题拆成三部分：硬件执行曲线、全局决定形状、客户端像素生产。新增的硬件能力可以减少 RenderEngine 的裁剪工作，但系统仍需传递请求、映射 crop/变换、处理父子/镜像路径。客户端自画可能仍用于截图、软件目标或降低某些输出成本；透明清屏和声明退休也不会凭硬件能力自动变正确。

<details>
<summary>参考推演</summary>

要支持DEVICE圆角，标准或厂商接口必须表达四角和crop，OutputLayer/HWC能力决策必须改动，validate也要支持相同语义。只有硬件厂商私有支持却没有上层通道，当前CLIENT条件不会神奇消失。即使所有显示可DEVICE，SurfaceView宿主below洞、客户端outline和输入仍是独立职责。优化的是执行位置，不是取消状态/同步契约。

</details>

**Q6 [L6 反向论证]：有人说「圆角由app自己画就够了，SF这层多余」。如何反证？**

<details>
<summary>完整推理</summary>

先取独立SurfaceView反例：父app画布没有视频buffer，无法通过父outline裁它。再取系统letterbox/PiP反例：系统掌握期望形状和动画几何，不能让每个应用各猜一套。第三取不重生产buffer的动画反例：稳定内容可以随Layer几何显示为不同半径，没必要每帧重新生成像素。最后，自画协商本身说明两层可以分工：SF提供形状与匹配，能正确生产透明角的客户端减少重复绘制。删除SF不是优化，而是丢掉跨生产者和全局策略能力。

</details>

# 知识地图

> 圆角是Layer本地几何请求；SurfaceView的宿主挖洞和独立Surface更新分属两条链，SF派生父子圆角与反馈，客户端内容和声明匹配后才能免重复裁剪。

1. **请求、绘制、显示分阶段**：setter、事务、outline、buffer、present分别取证。
2. **三份半径和两种opaque分清**：合成radii零不等于请求零；消费提示不代替生产清屏。
3. **协商要能更新也能退休**：perBBQ来源、UI去重、relayout、零claim、renderer缓存都是闭环的一部分。

延伸阅读：[08 RenderThread](08_RenderThread_一帧渲染.html)看内容生产与回程；[09 Layer](09_Android_Layer_概念.html)看父子和镜像路径；[窗口对象映射](10_Android_窗口对象映射_ViewRootImpl_WindowState.html)看VRI/WindowState；[Transition总链路](../android-transition-end-to-end-guide.html)看动画、绑帧和收尾。实践时选择frame不变的四角→单侧→零→四角切换，联合抓取请求、反馈、声明、输出，而不是只测首次创建。

# 源码路径参考

| 标准相对路径 | 精确符号/职责 |
|---|---|
| `frameworks/base/core/java/android/view/SurfaceView.java` | setCornerRadius、draw/dispatchDraw、clearSurfaceViewPort、updateSurface、performSurfaceTransaction、createBlastSurfaceControls |
| `frameworks/base/core/java/android/view/SurfaceControl.java` | Transaction单值/四角setCornerRadius、setClientDrawnCornerRadius、crop |
| `frameworks/base/core/java/android/view/ViewRootImpl.java` | createCornerRadiiCallback、updateBlastSurfaceIfNeeded、applyTransactionOnDraw、performTraversals、forceWmRelayout、updateOpacity |
| `frameworks/base/core/java/android/view/ThreadedRenderer.java` | setOpaque、updateCanvasOpacity、setCornerRadius、getRoundedClipBounds、setup |
| `frameworks/base/graphics/java/android/graphics/HardwareRenderer.java` | native renderer opaque及绘制请求 |
| `frameworks/base/libs/hwui/pipeline/skia/SkiaPipeline.cpp` | renderFrameImpl非opaque透明clear |
| `frameworks/base/libs/hwui/renderthread/CanvasContext.cpp` | frame work会合、draw、stats |
| `frameworks/base/services/core/java/com/android/server/wm/AppCompatRoundedCorners.java` | updateRoundedCornersIfNeeded、系统crop/radius与insets依据 |
| `frameworks/base/libs/WindowManager/Shell/src/com/android/wm/shell/pip/PipSurfaceTransactionHelper.java` | round及bounds缩放补偿 |
| `frameworks/native/libs/gui/SurfaceComposerClient.cpp` | Transaction半径/自画声明字段与apply |
| `frameworks/native/libs/gui/LayerState.cpp` | layer_state_t::merge、what和请求覆盖 |
| `frameworks/native/libs/gui/BLASTBufferQueue.cpp` | acquireNextBufferLocked、transactionCallback、corner radii反馈 |
| `frameworks/native/services/surfaceflinger/SurfaceFlinger.cpp` | updateLayerSnapshots、buffer分支给Layer写反馈 |
| `frameworks/native/services/surfaceflinger/Layer.cpp` | setCornerRadii、buffer/完成回调统计 |
| `frameworks/native/services/surfaceflinger/TransactionCallbackInvoker.cpp` | SurfaceControlStats组装分发 |
| `frameworks/native/services/surfaceflinger/FrontEnd/RequestedLayerState.cpp` | merge客户端请求/自画声明 |
| `frameworks/native/services/surfaceflinger/FrontEnd/LayerSnapshot.h` | RoundedCornerState三份半径与hasRoundedCorners |
| `frameworks/native/services/surfaceflinger/FrontEnd/LayerSnapshotBuilder.cpp` | updateRoundedCorner、childOverlapsParentCornerRegion、getClippedClientRadii |
| `frameworks/native/services/surfaceflinger/LayerFE.cpp` | rounded geometry写LayerSettings |
| `frameworks/native/services/surfaceflinger/CompositionEngine/src/OutputLayer.cpp` | isClientCompositionForced与HWC请求 |
| `frameworks/native/libs/renderengine/skia/SkiaRenderEngine.cpp` | getBoundsAndClip、SkRRect与clip/draw |

## 变更记录

| 日期 | 版本 | 说明 |
|---|---|---|
| 2026-11-13 | v1.2 | 对照Android 16，隔离厂商历史方案 |
| 2026-11-23 | v1.3 | 文字整理版 |
| 2026-11-24 | v1.4 | 恢复完整三流程、决策表、回读/opaque；补当前车机已核逻辑、API/线程/性能/思想实验，纠正radii清零与DEVICE的关系 |
| 2026-11-27 | v1.5 | 文字可读性整理：长句拆短、电报体补主语；事实、结构与源码摘录不变 |

