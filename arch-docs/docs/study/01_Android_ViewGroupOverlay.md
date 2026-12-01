---
title: "01 - Android ViewGroupOverlay 实现原理"
date: 2026-11-27
summary: "ViewGroupOverlay：挂在 ViewGroup 上、在所有子 View 之后绘制的一层「只画不管」的临时图层，可以放 Drawable 和 View"
status: 评审中
version: v1.3
author: 我
---

::: {.callout .info}
**源码基线：** Android 16。`view/…`、`transition/…`、`widget/…`、`app/…` 指 `frameworks/base/core/java/android/` 下的文件；SystemUI 写项目名 + 包内路径。正文定位代码只用**类名 + 方法名**（必要时附文件路径），不写行号——代码一直在变，行号必然漂移；文件路径速查见文末「源码路径参考」。文中引用的框架与系统调用方均已逐个回到本基线源码核对存在且语义相符。
:::

# 🧱 第一性原理拆解：ViewGroupOverlay

## 一句话定义

> ViewGroupOverlay 是 ViewGroup 身上的一层「透明玻璃」：宿主画完自己和全部子 View 之后再画它，上面可以放 Drawable 和 View，但这些东西**只参与绘制**，不参与测量、布局、触摸、焦点和无障碍。

## 它解决什么问题？

做动画时经常需要「让一个东西在原地多活一会儿」或「临时画点东西」：

- 一个 View 要删除，但想先播完淡出——可删除后父容器就不再画它了
- 一个 View 要在两个容器之间移动，中途会被原容器的边界裁掉
- 想在控件上临时画一层高亮、快照或调试信息

不用 overlay 时的做法和代价：

| 替代做法 | 代价 |
|---|---|
| 动画结束后再 `removeView` | 动画期间它还占位，兄弟控件不会补位，布局"卡"一下才跳 |
| 在上层加一个真实的 `FrameLayout` 承载动画 | 加入/移除触发 `requestLayout`；参与触摸命中和焦点遍历，要额外屏蔽 |
| 自定义 View 重写 `onDraw` / `dispatchDraw` 自己画 | 侵入宿主类，通用控件（`ListView`、`LinearLayout`）改不了 |

## 基本事实（First Principles）

1. **绘制是父驱动的**：一个 View 能不能被画出来，取决于父亲在 `draw` / `dispatchDraw` 时有没有调用它
2. **布局、触摸、焦点、无障碍都沿着 `mChildren` 走**：ViewGroup 只遍历自己的子 View 数组
3. **重绘与重布局请求是子到父冒泡的**：`invalidate()`、`requestLayout()` 沿 `mParent` 链一直传到 `ViewRootImpl`，断了就没人知道
4. **一个 View 同一时刻只能有一个父亲**：要换地方，必须先从原父亲移除
5. **子内容画在父亲的 Canvas 上**：坐标已经平移过 `-scrollX/-scrollY`，裁剪区是父亲的边界

## 从零重建

1. **在哪画？** 由事实 1，只有宿主亲自调用才能画出来。所以在 `View.draw()` 的步骤里，画完子 View 之后、画前景之前插一步「画 overlay」——滚动条、焦点框仍盖在 overlay 上面
2. **东西放在哪？** 由事实 2，只要不在 `mChildren` 里，布局、触摸、焦点、无障碍就天然看不见它。于是造一个独立容器 `OverlayViewGroup`，宿主只持有引用，**不把它加为子 View**
3. **容器里的 View 怎么定位？** 容器本身不参与布局，就让 `onLayout` 为空：子 View 用现有的 `left/top/right/bottom` 绝对定位
4. **重绘怎么传上去？** 由事实 3，容器没有父亲，失效请求会断在这里。于是把容器的 invalidate 系列方法全部重写为「转给宿主」
5. **从别处搬来的 View？** 由事实 4，先从原父亲 `removeView`，再按「原父亲与宿主在屏幕上的位置差」平移，看起来还在原地
6. **大小？** 宿主尺寸变化时同步容器的 `right/bottom`，保证容器始终和宿主一样大

# 🎓 费曼讲解：ViewGroupOverlay

## 生活类比

> 想象一面挂满照片的展示墙（宿主 ViewGroup），每张照片钉在固定位置（子 View）。墙前面竖着一块**和墙一样大的透明亚克力板**（overlay）。你可以在板上贴便利贴（Drawable），也可以把墙上某张照片取下来，**按原位置**贴到板上（overlay 里的 View）。墙重新排版时板上的东西不动；参观者伸手只摸得到墙上的照片；板上的东西永远盖在照片上面。

::: {.callout .warn}
⚠️ 类比局限：这块板会跟着墙「滚动」——宿主有 `scrollX/scrollY` 时 overlay 内容随之平移，因为宿主在画内容前已经平移过 Canvas；板子也不会超出墙的边界，overlay 内容会被宿主裁剪。现实中的亚克力板做不到这两点。
:::

## 通俗解释

想让一个按钮被删掉时淡出：直接删它会瞬间消失；先播动画再删，动画期间它还占位。用 overlay：先 `overlay.add(button)`——框架会把它从原父亲删掉（兄弟控件立刻补位）、算好位置让它不跳、贴到透明板上；然后播淡出，播完 `overlay.remove(button)`。

为什么它不抢触摸？触摸是 ViewGroup 遍历自己的子 View 数组一层层发下去的，overlay 容器不在任何数组里，事件永远走不到它。

为什么它还能动起来？overlay 里的东西变了会喊「我脏了」。正常 View 喊给父亲，overlay 容器没有父亲，所以框架让它直接喊给宿主，宿主再按正常路线往上传。

## 🔴 难点标记

1. **「不参与布局」的另一面是「没人帮你布局」**：为什么难 → 本质上是因为 `requestLayout()` 也沿 `mParent` 冒泡，到 OverlayViewGroup 就停了，`ViewRootImpl` 不会安排测量。搬进来的 View 带着旧布局结果所以能画；新建的 View 必须自己 `measure` + `layout`
2. **重绘是怎么"绕"回宿主的**：为什么难 → 硬件加速下失效走的是 `onDescendantInvalidated` 而不是 `invalidate(Rect)`，overlay 要同时让宿主链和自己都变脏，下一帧才会刷新 overlay 子 View 的 DisplayList（见流程 4）

# 🏗️ 架构设计：ViewGroupOverlay

## 组成与职责

| 组件 | 职责 | 关键字段 / 方法 |
|---|---|---|
| `View.mOverlay`（`view/View.java`） | 宿主持有的 overlay，懒创建 | `View.getOverlay()` |
| `ViewGroup.getOverlay()`（`view/ViewGroup.java`） | 覆写返回类型为 `ViewGroupOverlay` | — |
| `ViewOverlay`（`view/ViewOverlay.java`） | 对外 API 门面：只能加 Drawable | `add/remove(Drawable)`、`clear()`、`isEmpty()` |
| `ViewGroupOverlay`（`view/ViewGroupOverlay.java`） | 在 `ViewOverlay` 上增加加 View 的能力 | `add/remove(View)` |
| `OverlayViewGroup`（`view/ViewOverlay.java` 内部类） | 真正的容器：存 Drawable 列表和子 View，负责绘制和失效转发 | `mHostView`、`mDrawables`、`dispatchDraw`、invalidate 系列 |
| 宿主 `View.draw()` 等绘制入口（`view/View.java`） | 在子 View 之后调用 overlay 绘制 | `mOverlay.getOverlayView().dispatchDraw/draw`，见流程 3 |

::: {.diagram caption="类关系与持有关系"}
```mermaid
classDiagram
  class View {
    ViewOverlay mOverlay
    +getOverlay() ViewOverlay
    +draw(Canvas)
  }
  class ViewGroup {
    +getOverlay() ViewGroupOverlay
  }
  class ViewOverlay {
    OverlayViewGroup mOverlayViewGroup
    +add(Drawable)
    +remove(Drawable)
    +clear()
  }
  class ViewGroupOverlay {
    +add(View)
    +remove(View)
  }
  class OverlayViewGroup {
    final View mHostView
    ArrayList~Drawable~ mDrawables
    #dispatchDraw(Canvas)
    #onLayout() 空实现
    +invalidate*() 转发给宿主
  }
  View <|-- ViewGroup
  ViewOverlay <|-- ViewGroupOverlay
  ViewGroup <|-- OverlayViewGroup
  View o-- ViewOverlay : mOverlay
  ViewOverlay *-- OverlayViewGroup
  OverlayViewGroup --> View : mHostView
```
:::

注意两条方向相反的引用：宿主 → `mOverlay` → 容器（为了画它），容器 → `mHostView`（为了把失效转回去）。容器的 `mParent` 始终是 `null`。

## 关键设计决策

| 决策 | 备选方案 | 为什么这样选 | 代价 |
|---|---|---|---|
| 容器不加入宿主的 `mChildren` | 作为宿主最后一个子 View | 布局、触摸、焦点、无障碍零侵入，也不受子 View 排序与 `elevation` 影响 | 没有 `mParent`，失效和布局请求都要特殊处理 |
| 容器继承 `ViewGroup` | 只维护一个 Drawable 列表 | 复用 `addView` 的 attach、动画、`drawChild` 逻辑，子 View 可以有自己的 RenderNode | 需要大量覆写屏蔽 ViewGroup 的默认行为 |
| 容器共享宿主的 `AttachInfo` | 独立 attach | 子 View 加入时立刻处于 attached 状态，能直接动画 | 生命周期必须由宿主手动转发 |
| 容器不录制自己的 DisplayList，直接画进宿主的 Canvas | 容器有独立 RenderNode | 少一层 RenderNode；不需要单独管理位置 | 要在 `dispatchDraw` 里手动打开 Z 序（`enableZ`）才能让子 View 投影 |
| `onLayout` 为空 | 按 LayoutParams 布局 | overlay 内容是"冻结"的临时快照，不该被重新排版 | 新建 View 需要调用方自己测量布局 |

# ⚙️ 实现流程：ViewGroupOverlay

## 流程 1：添加 View（`overlay.add(view)`）

::: {.diagram caption="add(View) 的调用链"}
```mermaid
sequenceDiagram
  autonumber
  participant C as 调用方
  participant O as OverlayViewGroup
  participant P as 原父亲
  participant VG as ViewGroup（父类实现）
  C->>O: add(child)
  O->>O: 原父亲不是宿主且已 attach？<br/>计算屏幕坐标差并 offset
  O->>P: removeView(child)
  O->>P: LayoutTransition.cancel(DISAPPEARING)
  O->>VG: super.addView(child)
  VG->>VG: requestLayout()<br/>mParent=null，到此为止
  VG->>VG: addViewInner：<br/>child.mParent = overlay
  VG->>C: child.dispatchAttachedToWindow<br/>（共享宿主 AttachInfo）
```
:::

| 步骤 | 方法 / 调用点 | 做了什么、为什么 |
|---|---|---|
| 1 | `ViewGroupOverlay.add(View)` | 直接委托给容器 `OverlayViewGroup.add(View)`（`view/ViewOverlay.java`） |
| 2 | `OverlayViewGroup.add(View)`：判空 | `null` 抛 `IllegalArgumentException` |
| 3 | `OverlayViewGroup.add(View)`：坐标补偿 | 仅当原父亲不是宿主、原父亲自己还有父亲（`parent.getParent() != null`）、且原父亲已 attach：用两者 `getLocationOnScreen` 的差值 `offsetLeftAndRight/TopAndBottom`，让 View 看起来不动；原父亲就是宿主时不平移，坐标系本来就相同 |
| 4 | `OverlayViewGroup.add(View)`：从原父亲移除 | 满足"一个 View 只有一个父亲"；兄弟控件此时会重新布局补位 |
| 5 | `OverlayViewGroup.add(View)`：取消延迟移除 | 原父亲若有 `LayoutTransition`，`removeView` 会把 View 留在"消失中"列表，这里取消，避免它被画两次 |
| 6 | `OverlayViewGroup.add(View)`：兜底断开父亲 | `getParent()` 仍不为空时强制置 `null`，否则 `addView` 会抛"already has a parent" |
| 7 | `ViewGroup.addView(child)`（`view/ViewGroup.java`） | 先 `requestLayout()`，由于容器无父亲，请求不会到达 `ViewRootImpl` |
| 8 | `ViewGroup.addViewInner` | 设置 `child.mParent = overlay`，并用宿主的 `AttachInfo` 分发 attach |

```java
// OverlayViewGroup.add（摘录；代码原样，注释为笔者标注，省略了原注释）
if (child.getParent() instanceof ViewGroup) {
    ViewGroup parent = (ViewGroup) child.getParent();
    if (parent != mHostView && parent.getParent() != null &&
            parent.mAttachInfo != null) {
        int[] parentLocation = new int[2];             // 步骤 3：坐标补偿
        int[] hostViewLocation = new int[2];
        parent.getLocationOnScreen(parentLocation);
        mHostView.getLocationOnScreen(hostViewLocation);
        child.offsetLeftAndRight(parentLocation[0] - hostViewLocation[0]);
        child.offsetTopAndBottom(parentLocation[1] - hostViewLocation[1]);
    }
    parent.removeView(child);                           // 步骤 4
    if (parent.getLayoutTransition() != null) {         // 步骤 5
        parent.getLayoutTransition().cancel(LayoutTransition.DISAPPEARING);
    }
    if (child.getParent() != null) {                    // 步骤 6
        child.mParent = null;
    }
}
super.addView(child);                                   // 步骤 7、8
```

::: {.callout .ok}
**结论：** 坐标补偿只按屏幕坐标平移，不处理原父亲的缩放、旋转等变换。补偿的触发条件是：原父亲不是宿主、已 attach、且自身仍挂在树上（`OverlayViewGroup.add` 中 `parent != mHostView && parent.getParent() != null && parent.mAttachInfo != null`）。View 原本不在任何父亲里时，它的 `left/top` 被直接当成宿主坐标。
:::

## 流程 2：添加 Drawable（`overlay.add(drawable)`）

| 步骤 | 方法（均在 `view/ViewOverlay.java` 的 `OverlayViewGroup`） | 做了什么 |
|---|---|---|
| 1 | `add(Drawable)`：判空、建列表 | `null` 抛 `IllegalArgumentException`；首次添加时才创建 `mDrawables` |
| 2 | `add(Drawable)`：查重 | 已存在则忽略：同一个 Drawable 只会画一次 |
| 3 | `add(Drawable)`：失效 | `invalidate(drawable.getBounds())`：按 bounds 局部失效；bounds 为空时 `View.invalidateInternal` 的 `l < r && t < b` 判断不成立，失效请求根本发不出去，什么都不会重画 |
| 4 | `add(Drawable)`：设回调 | `drawable.setCallback(this)`：Drawable 自己的 `invalidateSelf()`（如 `AnimationDrawable` 换帧、alpha 动画）会回到容器 |
| 5 | `verifyDrawable` / `invalidateDrawable` | 认可列表中的 Drawable；按 bounds 失效 |
| 移除 | `remove(Drawable)` | 从列表移除、局部失效、`setCallback(null)` |

## 流程 3：绘制

宿主在每条绘制路径里都会在子 View 之后画 overlay：

| 入口（均在 `view/View.java`） | 场景 |
|---|---|
| `View.draw(Canvas)` 无渐隐边 | 最常见路径 |
| `View.draw(Canvas)` 有渐隐边 | `fadingEdge` 开启时 |
| `View.updateDisplayListIfDirty` 的 `PFLAG_SKIP_DRAW` 快速路径 | 硬件加速、宿主没有背景（`willNotDraw`） |
| `View.buildDrawingCacheImpl` | 软件层 / 绘制缓存 |
| `View.createSnapshot` | 截图（`ViewDebug` 等） |

### 在哪个环节绘制：从 VSYNC 到落笔

上表回答的是「哪些入口会画 overlay」，这一节接着回答「发生在哪一帧的哪个环节」。先把结论钉死：**overlay 落笔只发生在 traversal 的 draw 阶段（`ViewRootImpl.performDraw`）**。measure 和 layout 两个阶段完全不感知 overlay——容器不在宿主的 `mChildren` 里，进不了 layout 递归；宿主尺寸变化时，靠 `View.sizeChange`（`onSizeChanged` 之后）用 `setRight` / `setBottom` 让容器跟着变大变小。draw 阶段随后分硬件、软件两条路：

| 渲染模式 | draw 阶段链路（UI 线程，`view/ViewRootImpl.java` / `view/ThreadedRenderer.java`） | overlay 何时变成像素 |
|---|---|---|
| 硬件加速（默认） | `performDraw` → `ThreadedRenderer.draw` → `updateViewTreeDisplayList` → 宿主 `updateDisplayListIfDirty`：宿主重录 DisplayList 时走 `View.draw`（命中 ①②）；`PFLAG_SKIP_DRAW` 快速路径（命中 ③） | UI 线程只完成「录制」：`syncAndDrawFrame` 把宿主 DisplayList 交给 **RenderThread** 回放、GPU 光栅化上屏。overlay 容器自己没有 RenderNode，内容直接画进宿主的 DisplayList，RenderThread 不知道 overlay 的存在 |
| 软件绘制 | `performDraw` → `drawSoftware` → `Surface.lockCanvas` 拿 Surface 的 Canvas → 宿主 `View.draw(canvas)`（命中 ①②） | UI 线程同步画完即已落笔，`unlockCanvasAndPost` 提交 |

:::: {.diagram caption="一帧里 overlay 的落笔环节（VSYNC → performDraw → overlay）"}
```mermaid
sequenceDiagram
  autonumber
  participant Ch as Choreographer（VSYNC）
  participant R as ViewRootImpl（UI线程）
  participant TR as ThreadedRenderer
  participant H as 宿主ViewGroup
  participant O as OverlayViewGroup
  participant RT as RenderThread
  Ch->>R: doFrame → performTraversals
  Note over R: performMeasure / performLayout：<br/>容器不在 mChildren，全程不参与
  R->>R: performDraw → draw()
  alt 硬件加速（默认）
    R->>TR: mThreadedRenderer.draw(mView, …)
    TR->>H: updateViewTreeDisplayList<br/>→ 宿主 updateDisplayListIfDirty（录制）
    alt 宿主重录 DisplayList（有背景 / 被标脏）
      H->>O: 宿主 View.draw 内：<br/>overlay.dispatchDraw(录制Canvas)
    else PFLAG_SKIP_DRAW（无背景快速路径）
      H->>O: dispatchDraw 之后：<br/>overlay容器.draw(录制Canvas)
    end
    TR->>RT: syncAndDrawFrame<br/>回放 DisplayList，GPU 光栅化
  else 软件绘制
    R->>R: drawSoftware<br/>Surface.lockCanvas
    R->>O: 宿主 View.draw(canvas) 内：<br/>overlay.dispatchDraw
    R->>R: unlockCanvasAndPost
  end
```
::::

调用点的真实代码（Android 16 基线，`view/View.java`）——五个调用点全部夹在「子 View 之后、前景之前」，写法只有两种：

```java
// 摘录一：View.draw(Canvas) 的 ①快速路径（无渐隐边）/ ②慢速路径（有渐隐边），两处写法相同
// Step 4, draw the children
dispatchDraw(canvas);
drawAutofilledHighlight(canvas);
// Overlay is part of the content and draws beneath Foreground   ← 源码原注释
if (mOverlay != null && !mOverlay.isEmpty()) {
    mOverlay.getOverlayView().dispatchDraw(canvas);
}
// Step 6, draw decorations (foreground, scrollbars)
onDrawForeground(canvas);
// Step 7, draw the default focus highlight
drawDefaultFocusHighlight(canvas);
```

```java
// 摘录二：③ View.updateDisplayListIfDirty() 的 PFLAG_SKIP_DRAW 分支；
// ④ View.buildDrawingCacheImpl()、⑤ View.createSnapshot() 内是同样的三行
if ((mPrivateFlags & PFLAG_SKIP_DRAW) == PFLAG_SKIP_DRAW) {
    // ……
    dispatchDraw(canvas);
    drawAutofilledHighlight(canvas);
    if (mOverlay != null && !mOverlay.isEmpty()) {
        mOverlay.getOverlayView().draw(canvas);      // 注意：这里调的是容器的 draw
    }
    // ……
}
```

三点推论：

- **快速路径调 `draw(canvas)` 殊途同归**：容器没有背景、没有前景（见「组成与职责」），`View.draw` 走到最后只剩 `dispatchDraw` 这一步，和 ①② 的效果一致。
- **RenderThread 看不见 overlay 这个容器**：硬件加速下，overlay 内容直接画进宿主的录制 Canvas（容器自己没有 RenderNode）。但 overlay 里的子 View 仍各有自己的 RenderNode，由流程 4 的链路单独重录。
- **「在哪一帧」由失效链决定**：本帧要不要重画 overlay，取决于流程 4 的 `invalidate` 是否把宿主标脏；宿主没脏，这一帧 overlay 一个像素都不会重画。

::: {.diagram caption="宿主 draw() 中 overlay 的位置"}
```mermaid
flowchart TB
  A["drawBackground"] --> B["onDraw<br/>宿主自身内容"]
  B --> C["dispatchDraw<br/>全部子 View"]
  C --> D["drawAutofilledHighlight"]
  D --> E["overlay.dispatchDraw"]
  E --> E1["enableZ → 子 View<br/>（各自的 RenderNode）"]
  E1 --> E2["disableZ → Drawable 列表<br/>按添加顺序"]
  E2 --> F["onDrawForeground<br/>前景、滚动条"]
  F --> G["drawDefaultFocusHighlight"]
```
:::

```java
// OverlayViewGroup.dispatchDraw（摘录；代码原样，原英文注释已译为中文要点）
protected void dispatchDraw(Canvas canvas) {
    // OverlayViewGroup 没有自己的 DisplayList，直接画进宿主的 Canvas，
    // 所以要手动插入重排序屏障，子 View 才能投影、按 Z 排序
    canvas.enableZ();
    super.dispatchDraw(canvas);          // 子 View：drawChild → child.draw(canvas, this, t)
    canvas.disableZ();
    final int numDrawables = (mDrawables == null) ? 0 : mDrawables.size();
    for (int i = 0; i < numDrawables; ++i) {
        mDrawables.get(i).draw(canvas);  // Drawable 总在 View 之上
    }
}
```

两个结论：第一，**overlay 里的 View 总是画在 Drawable 下面**，跟添加顺序无关（`ViewGroupOverlay`（`view/ViewGroupOverlay.java`）的类文档也这样写）。第二，宿主在调用前已经做过 `canvas.translate(-mScrollX, -mScrollY)`（`View.draw` / `View.updateDisplayListIfDirty`），所以 overlay 内容会跟着宿主滚动。另外注意入口差异：`View.draw` 的两条路径调的是容器的 `dispatchDraw`，三条 `PFLAG_SKIP_DRAW` 快速路径调的是容器的 `View.draw`——容器没有背景、前景，两种入口最终都会走到 `OverlayViewGroup.dispatchDraw`，效果一致。

## 流程 4：失效与重绘（硬件加速）

::: {.diagram caption="overlay 子 View 调用 invalidate() 之后"}
```mermaid
sequenceDiagram
  autonumber
  participant V as overlay 里的 View
  participant O as OverlayViewGroup
  participant H as 宿主 ViewGroup
  participant R as ViewRootImpl
  V->>O: invalidateInternal → mParent.invalidateChild
  O->>O: 硬件加速快速路径<br/>onDescendantInvalidated
  O->>H: host.onDescendantInvalidated(host, target)
  H->>R: 沿 mParent 继续上传
  O->>O: super.onDescendantInvalidated<br/>容器自身标脏
  R->>R: invalidate()，安排下一帧
  Note over R,H: 下一帧 updateDisplayListIfDirty
  H->>O: dispatchGetDisplayList<br/>→ recreateChildDisplayList(overlayView)
  O->>V: 子 View 重新录制 RenderNode
```
:::

| 步骤 | 方法 / 调用点 | 做了什么、为什么 |
|---|---|---|
| 1 | `View.invalidateInternal`（`view/View.java`） | 子 View 把失效交给 `mParent`，也就是 OverlayViewGroup |
| 2 | `ViewGroup.invalidateChild`（`view/ViewGroup.java`） | 硬件加速时直接走 `onDescendantInvalidated` 快速路径 |
| 3 | `OverlayViewGroup.onDescendantInvalidated`（`view/ViewOverlay.java`） | 先让宿主链变脏，再让自己变脏：两边都要标记，下一帧才会走到 overlay |
| 4 | `ViewGroup.onDescendantInvalidated` 上传 | 沿宿主的 `mParent` 一路传到 `ViewRootImpl` |
| 5 | `ViewRootImpl.onDescendantInvalidated`（`view/ViewRootImpl.java`） | `invalidate()`，安排下一次遍历 |
| 6 | 宿主 `View.updateDisplayListIfDirty` | 宿主自身没被 invalidate 时不重录，只 `dispatchGetDisplayList()` 让子节点刷新 |
| 7 | `ViewGroup.dispatchGetDisplayList` | 专门对 overlay 容器调 `recreateChildDisplayList`，容器再递归刷新它的子 View；注意这里**不做 VISIBLE 过滤**（普通子 View 会先检查可见性） |

```java
// OverlayViewGroup.onDescendantInvalidated（摘录；代码原样，原英文注释已译为中文要点）
public void onDescendantInvalidated(@NonNull View child, @NonNull View target) {
    if (mHostView != null) {
        if (mHostView instanceof ViewGroup) {
            // 步骤 3：沿宿主上传……
            ((ViewGroup) mHostView).onDescendantInvalidated(mHostView, target);
            // ……同时标记自己，之后才能把 DisplayList 更新传给子 View
            super.onDescendantInvalidated(child, target);
        } else {
            invalidate();   // 宿主不是 ViewGroup（只放 Drawable 的 ViewOverlay）
        }
    }
}
```

软件绘制下走的是另一套失效接口：`invalidate(Rect)` / `invalidateChildInParent`，它们同样被重写。`OverlayViewGroup.invalidateChildInParent`（`view/ViewOverlay.java`）把 dirty 区域按 location 偏移后，交给宿主的 `invalidateChildInParent`。overlay 被假定**正好覆盖宿主**，所以矩形不需要换算（`OverlayViewGroup` 失效转发一族重写上方的源码注释）。

## 生命周期、线程与性能

| 事件 | 处理（方法） |
|---|---|
| 创建 | 第一次 `getOverlay()` 时，尺寸取宿主当前宽高：`OverlayViewGroup` 构造（`view/ViewOverlay.java`） |
| 宿主 attach | 转发给容器 → 子 View：`View.dispatchAttachedToWindow`（`view/View.java`） |
| 宿主 detach | 转发给容器 → 子 View 一起 detach；**内容不会被清空**：`View.dispatchDetachedFromWindow` |
| 宿主尺寸变化 | 同步容器 `right/bottom`：`View.sizeChange` |
| 释放硬件资源 | 转发 `destroyHardwareResources`：`View.destroyHardwareResources` |
| 清空 | 只有调用方 `clear()` / `remove()`：`ViewOverlay.clear`（`view/ViewOverlay.java`） |

- **线程**：与普通 View 一样，只能在宿主所在的 UI 线程操作
- **开销**：overlay 为空时只多一次 `isEmpty()` 判断；有内容时每帧都会画，且局部失效会扩散为宿主重绘——用完不移除就是持续的绘制开销和 View 泄漏
- 宿主 `alpha`、变换、裁剪都作用于 overlay，因为两者共用宿主的 Canvas / RenderNode

# 🛠️ 应用与适用场景：ViewGroupOverlay

## API 速查

| API | 作用 | 注意点 |
|---|---|---|
| `View.getOverlay()` | 取得 `ViewOverlay`，只能放 Drawable | 懒创建，之后一直存在 |
| `ViewGroup.getOverlay()` | 取得 `ViewGroupOverlay`，可放 View | 同上 |
| `add(Drawable)` / `remove(Drawable)` | 添加 / 移除 Drawable | 必须先 `setBounds`；重复添加无效 |
| `add(View)` / `remove(View)` | 添加 / 移除 View | 会从原父亲摘下；移除后**不会自动放回**原父亲 |
| `clear()` | 清空 View 和 Drawable | 宿主 detach 时不会自动调用 |

## 典型用法

**用法一：删除时淡出，兄弟控件立即补位**（对应流程 1）

```kotlin
fun fadeOutAndRemove(container: ViewGroup, child: View) {
    val overlay = container.overlay
    overlay.add(child)                          // 从 container 摘下并留在原位
    child.animate().alpha(0f).setDuration(200).withEndAction {
        overlay.remove(child)                   // 动画结束必须移除
        child.alpha = 1f                        // 若之后要复用，恢复状态
    }
}
```

**用法二：临时画一层高亮 / 快照**（对应流程 2）

```kotlin
fun flashHighlight(target: View, color: Int) {
    val drawable = ColorDrawable(color).apply {
        setBounds(0, 0, target.width, target.height)   // 不设 bounds 就画不出来
    }
    target.overlay.add(drawable)
    ObjectAnimator.ofInt(drawable, "alpha", 160, 0).apply {
        duration = 300
        doOnEnd { target.overlay.remove(drawable) }
        start()
    }
}
```

## 适用场景

| 场景 | 为什么适合 | 真实使用者 |
|---|---|---|
| 被移除 View 的消失动画 | 兄弟立即补位，消失的 View 仍可动画 | `Visibility.onDisappear`（`transition/Visibility.java`，`Fade`/`Slide` 的基类）；`ActionMenuPresenter.runItemAnimations`（`widget/ActionMenuPresenter.java`，ActionBar 菜单项淡出） |
| 用位图快照做位移 / 交叉淡化 | 原 View 隐藏，快照 Drawable 画在上层自由移动 | `ChangeBounds.createAnimator`（`transition/ChangeBounds.java`）；`Crossfade.createAnimator`（`transition/Crossfade.java`） |
| 把临时 View 挂到窗口上截图 | 让未 attach 的 View 借用宿主的 `AttachInfo` 完成绘制 | `TransitionUtils.createViewBitmap`（`transition/TransitionUtils.java`） |
| 跨 Activity 共享元素 | 在 `decorView` 的 overlay 里画，不受原容器裁剪 | `GhostView.addGhost`（`view/GhostView.java`）；`EnterTransitionCoordinator.startRejectedAnimations`（`app/EnterTransitionCoordinator.java`，被拒绝的共享元素快照淡出） |
| 不想侵入宿主布局的附加图元 | 列表的快速滚动条、预览气泡只画不占位 | `FastScroller` 构造（`widget/FastScroller.java`，把滑块、轨道、预览文字都加进 `ListView` 的 overlay） |
| 悬停 / 按压高亮 | 一个 Drawable 即可，事件结束 `clear()` | SystemUI `statusbar/phone/StatusOverlayHoverListener.kt`（`v.overlay.add(drawable)`） |
| 调试绘制 | 不改宿主代码画辅助信息 | SystemUI `shade/NotificationPanelViewController.java`（`mView.getOverlay().add(new DebugDrawable(...))`） |

`GhostView` 是最复杂的用法：它不移动原 View，而是在 overlay 里放一个「影子」，这个影子只画原 View 的 RenderNode（`GhostView.onDraw`）；同时把原 View 设为 `INVISIBLE`（`GhostView` 构造函数，`view/GhostView.java`）。这样原 View 仍留在布局里占位，影子却能画在任何祖先之上。原 View 的失效请求也会被劫持——`View.invalidateInternal`（`view/View.java`）开头发现 `mGhostView != null`，就直接调 `mGhostView.invalidate(true)`，重绘完全经影子走 overlay 通道。

## 不适用场景与替代方案

| 场景 | 为什么不适合 | 改用什么 |
|---|---|---|
| 内容需要点击、拖拽等交互 | overlay 不在触摸分发链里 | 真实子 View，或独立窗口（`PopupWindow`） |
| 需要参与测量布局、随内容自适应 | `onLayout` 为空，`requestLayout` 到不了 `ViewRootImpl` | 普通子 View / `ViewStub` |
| 要画出宿主边界之外 | 与宿主共用裁剪区 | 挂到更大祖先（如 `decorView`）的 overlay；或宿主 `clipChildren=false` |
| 长期存在的装饰（角标、描边） | 每帧都画、需手动维护尺寸和生命周期 | `View.setForeground()`、自定义 Drawable 背景、`ItemDecoration` |
| 只是想让被删 View 延迟消失、但仍画在原父亲里 | overlay 会改变层级，总在所有兄弟之上 | `ViewGroup.startViewTransition` / `endViewTransition`，或 `LayoutTransition` |
| 跨进程内容 | overlay 只能放本进程的 View | `SurfaceView` + `SurfaceControlViewHost` |
| 宿主或叠加目标是 `SurfaceView` / `TextureView` | `View.getOverlay` / `ViewGroup.getOverlay` 的官方文档明确标注 overlay 与这两类 View「不能正确配合」，内容可能显示异常 | 装饰画在普通 View 上；独立内容用 `SurfaceControlViewHost`

## 常见坑与排查

| 现象 | 原因 | 解决 |
|---|---|---|
| 新建的 View 加进去看不见 | 宽高为 0，没人布局（流程 1 步骤 7） | 先 `measure` 再 `layout`，或手动 `setLeft/Top/Right/Bottom` |
| Drawable 不显示 | bounds 为空（流程 2 步骤 3） | `setBounds` 后再 `add` |
| 位置偏了 | 原父亲未 attach 或已不在树上时不做补偿；补偿不含缩放旋转（流程 1 结论） | 自己按 `getLocationOnScreen` 计算偏移，或改用 `GhostView` 式方案 |
| 内容被裁掉一半 | overlay 画在宿主 Canvas 上（流程 3） | 换更大的宿主 |
| 动画结束 View 还在，或 View 泄漏 | 忘记 `remove`；宿主 detach 不清空 | 在动画结束和取消回调里都 `remove` |
| View 移除后想放回原处却报错/丢失 | `remove` 只是从 overlay 摘下 | 自己记录原父亲和 index，`remove` 后 `addView` 回去（参考 `TransitionUtils.createViewBitmap` 的做法，`transition/TransitionUtils.java`） |
| overlay 里的 View 盖不住 Drawable | View 总在 Drawable 之下（流程 3） | 全部用 View 或全部用 Drawable |

# 🤔 苏格拉底提问：ViewGroupOverlay

## 基础检验

**Q1 [概念澄清/L1]**：`View.getOverlay()` 和 `ViewGroup.getOverlay()` 返回的东西有什么区别？

<details>
<summary>💡 参考思路</summary>

`View` 返回 `ViewOverlay`，只能放 Drawable；`ViewGroup` 返回 `ViewGroupOverlay`，额外能放 View（`ViewGroupOverlay.add/remove(View)`，`view/ViewGroupOverlay.java`）。两者底下都是同一个 `OverlayViewGroup` 容器。为什么只给 ViewGroup 开放放 View 的能力，源码没有直接回答，但有一个可观察的佐证 `[推断]`：宿主不是 ViewGroup 时，失效转发只能退化成整体 `invalidate()`（`OverlayViewGroup.onDescendantInvalidated` 的 else 分支，`view/ViewOverlay.java`），宿主也没有 `dispatchGetDisplayList` 去刷新 overlay 子 View 的 DisplayList——放 View 所需的重绘链路只有 ViewGroup 宿主才完整。

</details>

**Q2 [假设探查/L2]**：「overlay 里的 View 不接收触摸」这句话背后隐含了什么前提？

<details>
<summary>💡 参考思路</summary>

前提是**触摸分发只沿 `mChildren` 走**：`ViewGroup.dispatchTouchEvent`（`view/ViewGroup.java`）从 `mChildren` 倒序遍历找命中目标，OverlayViewGroup 不在任何人的 `mChildren` 里。推论：你自己手动调 overlay 里 View 的 `dispatchTouchEvent`，它当然能收到——「不收触摸」是结构决定的，不是被禁用的。

</details>

## 进阶追问

**Q3 [因果追问/L3]**：如果删掉 `OverlayViewGroup.onDescendantInvalidated` 里的 `super.onDescendantInvalidated(child, target)`，只保留转发给宿主那一行，会发生什么？

<details>
<summary>💡 参考思路</summary>

宿主链会变脏、下一帧也会遍历，但容器自身没被标记。宿主在 `dispatchGetDisplayList` 里对容器调 `recreateChildDisplayList`（`ViewGroup.dispatchGetDisplayList`，`view/ViewGroup.java`）时，容器认为自己无事可做，不会继续刷新子 View 的 RenderNode。表现是 overlay 子 View 的属性动画「卡住」，直到宿主因为别的原因整体重录。这正是源码里那行注释说的："…and also this view, since it will hold the descendant"。`[推断]` 具体卡住的程度取决于宿主是否同时在重录。

</details>

**Q4 [边界测试/L4]**：overlay 在哪些情况下会「看起来失效」？

<details>
<summary>💡 参考思路</summary>

新建 View 没布局；Drawable 没 bounds；超出宿主边界被裁；宿主 `GONE` 或 detach（宿主不画，overlay 也不画）；宿主 `alpha=0`；View 被 Drawable 盖住。每一条都能对应到流程 1-4 的某个实现细节。

</details>

**Q5 [关联迁移/L5]**：`GhostView` 和直接 `overlay.add(view)` 都能让一个 View「画在别处」，区别是什么？什么时候选哪个？

<details>
<summary>💡 参考思路</summary>

`overlay.add(view)` 把 View **真的搬走**：原父亲重新布局，兄弟补位；适合"要消失的 View"。`GhostView` 不搬原 View，只在 overlay 里画原 View 的 RenderNode，并把原 View 设为 `INVISIBLE`（`GhostView` 构造函数，`view/GhostView.java`）：原位置继续占位、布局不变；适合共享元素转场这种"View 还要回来"的场景。代价是 GhostView 依赖硬件加速（`RecordingCanvas`），软件绘制下什么都不画。

</details>

## 思想实验 🧪

> 一个 `RecyclerView` 的 item 被删除，你把 item 的 View 加进了 **RecyclerView 自己的** overlay 去播淡出。动画播到一半用户开始滚动。RecyclerView 滚动时是用 `offsetChildrenVertical` 移动子 View，而不是改自己的 `scrollY`——overlay 里的 View 会跟着内容走吗？如果改成挂在 `decorView` 的 overlay 上呢？

## 终极问题 🏆

**Q6 [反向论证/L6]**：有人说：「overlay 没必要，动画期间把 View 设为 `INVISIBLE` 占位，再在上层放一个 `FrameLayout` 播动画就行。」你怎么反驳？

<details>
<summary>💡 参考思路</summary>

1. **布局副作用**：额外的 `FrameLayout` 加入和移除都会 `requestLayout`；overlay 的布局请求停在容器里，不会让整棵树重新测量
2. **交互副作用**：`FrameLayout` 会参与触摸命中、焦点遍历、无障碍；overlay 从结构上就不在这些链路里
3. **坐标与过渡**：overlay 搬入 View 时自动按屏幕坐标补偿，还会取消原父亲 `LayoutTransition` 的延迟移除（`OverlayViewGroup.add(View)`，`view/ViewOverlay.java`）
4. **层级保证**：overlay 永远画在全部子 View 之后，不受 `elevation`、子 View 顺序影响
5. **框架共识**：`Visibility`、`ChangeBounds`、`FastScroller`、共享元素转场都选了 overlay（见「适用场景」表）

反过来，需要交互、需要参与布局、要画出窗口之外时，overlay 确实不合适，应改用真实 View 或独立窗口。

</details>

# 🗺️ 知识地图

## 一句话总结

> ViewGroupOverlay = 宿主手里一个**不在 View 树里**的 ViewGroup：宿主画完子 View 后顺手画它，它的失效请求绕回宿主；因为不在树里，所以天然不参与布局、触摸、焦点。

## 核心要点（记住这 3 点就够了）

1. **只画不管**：绘制在子 View 之后、前景之前；View 在 Drawable 之下；测量、布局、触摸、焦点全都没有
2. **自己负责几何与生命周期**：Drawable 要 `setBounds`，新建 View 要手动布局，用完要 `remove`，宿主 detach 不会清空
3. **挂在谁身上决定能画多远**：overlay 被宿主裁剪；要跨容器飞行就挂到更大的祖先（`sceneRoot`、`decorView`）

## 延伸学习

- **深入方向**：读 `GhostView`（共享元素的影子绘制）与 `Visibility.onDisappear` 的 overlay 处理，理解转场框架怎么组合 overlay 与快照
- **相关概念**：`startViewTransition`（延迟移除但仍在原父亲里画）、`LayoutTransition`（布局变化动画）、`View.setForeground`（长期装饰层）、`RenderNode`（硬件加速下的绘制单元）
- **实践建议**：分别把同一个"飞出"动画挂在父容器和 `decorView` 的 overlay 上，观察裁剪差异；再在 overlay 里放一个带 `elevation` 的 View，验证 `enableZ` 带来的阴影

# 源码路径参考

| 文件 | 路径 |
|---|---|
| ViewOverlay / OverlayViewGroup | `frameworks/base/core/java/android/view/ViewOverlay.java` |
| ViewGroupOverlay | `frameworks/base/core/java/android/view/ViewGroupOverlay.java` |
| View（绘制入口、尺寸、attach、失效） | `frameworks/base/core/java/android/view/View.java` |
| ViewGroup（getOverlay、addView、失效、DisplayList） | `frameworks/base/core/java/android/view/ViewGroup.java` |
| ViewRootImpl（失效终点） | `frameworks/base/core/java/android/view/ViewRootImpl.java` |
| GhostView | `frameworks/base/core/java/android/view/GhostView.java` |
| 转场 | `frameworks/base/core/java/android/transition/{Visibility,ChangeBounds,Crossfade,TransitionUtils}.java` |
| 控件 | `frameworks/base/core/java/android/widget/{FastScroller,ActionMenuPresenter}.java` |
| Activity 转场 | `frameworks/base/core/java/android/app/EnterTransitionCoordinator.java` |
| SystemUI | `frameworks/base/packages/SystemUI/src/com/android/systemui/statusbar/phone/StatusOverlayHoverListener.kt`；`frameworks/base/packages/SystemUI/src/com/android/systemui/shade/NotificationPanelViewController.java` |
