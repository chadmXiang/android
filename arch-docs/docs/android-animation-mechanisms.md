---
title: "Android 动画机制全景：时钟基座、应用内动画、启动与转场、前后台混合场景"
date: 2026-11-27
status: 评审中
version: v0.3
author: 我
summary: "用「动画值谁产生、作用在什么载体、按谁的节拍生效」三个维度，串起 Android 四类动画：应用内动画（View / 属性 / Compose / 过渡框架）、WMS 窗口动画、A12+ Transitions 转场，以及前后台混合场景（冷启动 splash、recents 手势、PIP、分屏、旋转折叠、预测返回、输入法 inset）；附场景→机制速查表、同步机制专题与排查决策树；文末以第一性原理 / 费曼 / 苏格拉底三个学习视角复盘"
---

**Transition 系列总入口**：[从应用启动到动画收尾的全链路导航](android-transition-end-to-end-guide.html)。
本篇负责机制选型与节拍总览：区分应用内动画、WMS 窗口动画和 Shell Transition，并定位转场的同步环节。

::::: {.callout .info}
**源码基线与可信度**：本文按 Android 12（Transitions 引入）之后的形态整理，行文以 15/17 语义为准；未经源码逐符号核对，锚点只到**「目录 / 类 / 方法」级别**，不给行号；少数把握不足的具体类名统一列在文末「未验证项」。

**路径缩写**

| 缩写 | 实际路径 |
|---|---|
| `view/` | `frameworks/base/core/java/android/view/` |
| `window/` | `frameworks/base/core/java/android/window/` |
| `anim/` | `frameworks/base/core/java/android/animation/` 与 `android/view/animation/` |
| `app/` | `frameworks/base/core/java/android/app/` |
| `wm/` | `frameworks/base/services/core/java/com/android/server/wm/` |
| `shell/` | `frameworks/base/libs/WindowManager/Shell/src/com/android/wm/shell/` |
| `hwui/` | `frameworks/base/libs/hwui/` |

渲染链路细节（buffer 流转、VSYNC 两条流水线、SF 内部阶段）另见《Android 渲染实现》一文，本文只在交界处引用。
:::::

# 背景与目标

一个「动画卡 / 跳 / 不跟手」的问题，和「界面卡了」一样会分层误判：可能是值产生得晚（UI 线程每帧回调超时）、值应用得贵（每帧 relayout）、载体不对（该动 surface 却在重画内容）、跨进程转场没同步（窗口动完了内容才出现）、或者合成节拍没对齐（refresh rate 切换丢帧）。想把病位说准，得先知道每类动画里**谁在数数、谁在搬运、谁在打拍子**。

本文回答五个问题：

1. 所有动画共享的**时钟和帧节拍**是什么，一个 vsync 周期里动画值怎么变成像素；
2. **应用内动画**的层次：View 动画、属性动画、Compose、Transition 框架各自动什么；
3. **应用启动**时从点击图标到内容出现，屏幕上的像素由谁负责、交接点在哪；
4. **转场**（Activity / Task 级）新旧两套体系：WMS 老链路还在哪里用、A12+ Transitions 怎么把动画从 system_server 挪到 Shell / Launcher；
5. **前后台混合场景**——上滑手势、最近任务、PIP、分屏、旋转折叠、预测返回、输入法——各自落在哪套机制上，以及为什么转场中间不闪一帧（BLASTSyncEngine / SurfaceSyncGroup）。

非目标：HWUI/Skia 绘制细节、Compose 内部实现、SurfaceFlinger 合成内部（均见渲染文档）、OEM 特有的动画实现。

# 统一心智模型：值、载体、节拍

任何一段动画都能拆成三件事：

| 维度 | 问的问题 | 参与者 |
|---|---|---|
| ① 值的产生 | 第 N 帧时这个属性应该是多少 | `ValueAnimator`、物理动画、手指位置、shell 自己的 animator |
| ② 值的载体 | 改的是像素、还是 surface 几何、还是布局 | `RenderNode` 属性、`SurfaceControl.Transaction`、relayout/redraw |
| ③ 节拍 | 这个值在哪一帧生效 | Choreographer（应用侧）、SF 的 latch/present（合成侧） |

载体决定成本：同一个「平移」效果，动 `RenderNode.translationX` 不触发 layout、甚至不重画（只改 draw 时的变换矩阵）；动 `left/margin` 触发 measure/layout 全家桶；动 window surface 的 transform 则应用进程完全无感（system_server / Shell 在改）。**四类动画的本质区别只是「② 的载体」和「① 的所在地」不同。**

:::: {.diagram caption="三层模型：一个动画里谁产生值、值作用在哪、按什么节拍生效"}
```mermaid
flowchart TB
  subgraph VAL["① 值的产生"]
    VA["ValueAnimator / ObjectAnimator<br/>AnimationHandler"]
    PH["物理动画<br/>SpringAnimation / FlingAnimation"]
    GE["手势位置<br/>recents 拖拽 / PIP 缩放"]
    TR["Shell 侧 animator<br/>（SysUI / Launcher 自己的动画线程）"]
  end
  subgraph TGT["② 值的载体"]
    RN["View 属性 → RenderNode<br/>translation / alpha / scale"]
    SC["Surface 几何 → SurfaceControl.Transaction<br/>position / alpha / bounds / cornerRadius"]
    LAY["内容 / 布局<br/>relayout + redraw"]
  end
  subgraph BEAT["③ 节拍"]
    CH["Choreographer.doFrame<br/>（vsync-app）"]
    SF["SurfaceFlinger<br/>（vsync-sf latch + present）"]
  end
  VA --> RN
  PH --> RN
  VA --> LAY
  GE --> SC
  TR --> SC
  CH -->|"ANIMATION 回调出值"| VA
  CH -->|"同帧 TRAVERSAL 应用"| RN
  RN --> RT["RenderThread 出帧"] --> SF
  SC -->|"跨进程事务直发"| SF
  CH --> RT
```
::::

两个推论：

- **应用内动画**：①②③ 全在应用进程，走 Choreographer → invalidate → RenderThread；
- **窗口动画 / 转场**：① 在 system_server 或 Shell / Launcher，② 是 SurfaceControl 事务，③ 直接落 SF——**被动画的窗口所属应用进程完全不知情**，它只管继续出帧，几何由别人搬。这是两类动画所有行为差异的根源。

# 时钟与帧节拍：所有动画的公共底座

## UI 线程的 Choreographer

`ValueAnimator` 不自己拿时间，它通过 `anim/ValueAnimator` 内部的 `AnimationHandler` 挂到 Choreographer 的 **ANIMATION 回调**上；每个 vsync 周期 `Choreographer.doFrame` 按固定顺序执行：

```
INPUT → ANIMATION → INSETS_ANIMATION → TRAVERSAL → COMMIT
```

这意味着同帧内动画值先更新、随后 TRAVERSAL 阶段把新值应用并重画，**值和像素可以落在同一帧**，不会晚一拍。`Choreographer` 本身由 vsync-app 驱动（与 SF 的 vsync-sf 相位错开，细节见渲染文档）。`AnimationUtils.currentAnimationTimeMillis()` 是这套时钟的公共取时点，窗口动画也用它。

要点：

- 回调在 **UI 线程**执行。`onAnimationUpdate` 里做重活（大量对象创建、layout 复杂层级的属性）直接吃掉帧预算——应用内动画掉帧第一嫌疑。
- 动画**不随生命周期自动暂停**：`Activity` 进入后台后 animator 仍每帧回调，只是 ViewRootImpl stopped 时不再走 TRAVERSAL，`onAnimationUpdate` 照跑（CPU 空转 + 潜在泄漏）。规范做法在 `onPause`/`onStop` 手动 cancel 或 pause。
- 一个进程一个 Choreographer（per-thread），多个窗口（多窗口/PIP 场景）共享同一条 UI 线程的回调队列，动画多了会互相排队。

## Shell / Launcher 侧的时钟

Shell（跑在 SystemUI 进程）和 Launcher 的动画值产生**不经过被动画应用的进程**：

- Shell 各动画线程（如 PIP、转场 handler）持有**自己的 Choreographer 实例**，同样吃 vsync-app；
- 每帧算完 transform 直接以 `SurfaceControl.Transaction` 提交 SF，**不走任何应用的 UI 线程**；
- Launcher 驱动的 RemoteTransition / recents 手势同样如此：Launcher 自己的 Choreographer 数数，动的是 WMS 移交给它的 leash（见下文）。

所以「窗口动画掉帧」的值产生侧在 SystemUI / Launcher 进程，与应用进程的 UI 线程负载无关——这是和「应用内动画掉帧」的分水岭，排查时先分清。

## 帧率投票与刷新率切换

动画期间帧率是协商出来的，不是声明出来的：

| 参与者 | 手段 | 场景 |
|---|---|---|
| 应用 | `Surface.setFrameRate()` / `Transaction.setFrameRate()` | 滚动、动画期间投高帧率票 |
| Shell | 转场期间对 leash 投票 | 打开/关闭转场想跑满刷新率 |
| SF | `LayerHistory` + `Scheduler` 汇总各 layer 的历史需求，决定当前刷新率 | 有投票冲突时选最大公约 |
| 系统 | 动画/转场期间的 power boost（A15+ 有动画相关 boost 通道，未验证具体接口） | 抬频防掉帧 |

推论：**转场期间恰逢刷新率切换（例如 60↔120），切换生效前的 1–2 帧时长异常**，表现为动画「顿一下」——不是丢帧，是节拍变了。Perfetto 的 frame timeline 能直接看到这种帧长突变。

# 应用内动画

## 属性动画体系（现代主力）

`anim/` 包：`ValueAnimator` 产生数值（可配 `TypeEvaluator`），`ObjectAnimator` 反射/直接 setter 到目标，`AnimatorSet` 编排。`TimeInterpolator` 决定「进度→分数」的映射。全链路：

```
vsync → Choreographer ANIMATION 回调 → AnimationHandler 遍历活跃 animator
      → getAnimatedFraction()（插值后）→ onAnimationUpdate(target)
      → 应用改 View 属性 → invalidate → TRAVERSAL → RenderThread
```

哪些 View 属性便宜（改完只影响 draw 时的变换，不动 layout）：`translationX/Y/Z`、`alpha`、`scaleX/Y`、`rotation`。这些在硬件加速下映射为 **RenderNode 属性**，由 RenderThread 在 draw 阶段合并进变换矩阵，**属性动画期间不重绘内容**。哪些贵：`left/top/margin/width`——每改一次都走一遍 requestLayout 全链。经验法则：**能平移就永远平移，别改布局参数**。

`ViewPropertyAnimator.withLayer()` 动画期间把目标 View 提为硬件层（`RenderNode` 独立纹理），复杂自绘内容 + 简单几何动画的组合用它，代价是显存与一次离屏合成。

## 物理动画

`androidx.dynamicanimation` 的 `SpringAnimation` / `FlingAnimation`：值不再来自时长 + 插值器，而是逐帧积分（质量/刚度/阻尼、摩擦），时间源仍是 Choreographer。用途：手势随动（手指松开后按惯性收敛）、避免「补间动画时长与手指速度不匹配」的违和感。Compose 的 `spring()` 同理，是 Compose 动画默认插值语义。窗口动画侧同样有物理语义：PIP 进入/resize 用 spring，recents 手势 settle 用速度外推。

## Compose 动画

| 层 | API | 说明 |
|---|---|---|
| 状态级 | `animate*AsState`、`AnimatedContent`、`Crossfade` | 每帧改 state → recomposition |
| 值级 | `Animatable.animateTo`、`rememberInfiniteTransition` | 挂起式逐帧，时钟 `withFrameNanos`（Choreographer） |
| 布局级 | `Modifier.layout`/`animateContentSize` | 动画触发每帧 layout |
| 绘制级 | `Modifier.graphicsLayer { }` | lambda 里读动画 state，只在 graphics 相位生效 |

Compose 的坑在**相位**：`animate*AsState` 每帧走 composition；若只是平移/缩放，把动画 state 的读取下沉到 `Modifier.graphicsLayer` 的 lambda 里（graphics 相位），可跳过重组与 layout，每帧成本接近 View 的 RenderNode 属性动画。这与 View 体系「动 transform 不动 layout」是同一条原则在 Compose 分阶段渲染下的翻译。

## View 动画（tween）与 Drawable 动画

`view/animation/Animation`（TranslateAnimation 等）：只影响 **draw 阶段的变换矩阵**，不改 measure/layout 结果——**点击热区不跟着图走**，这是老 API 的根本缺陷。应用侧它基本被属性动画取代，但它没有死：**窗口动画的 XML（`@anim/…`，`R.style.WindowAnimation`、`ActivityRecord` 的 enter/exit style）解析出来就是这套 `Animation` 对象**，由 WMS / Shell 的 `SurfaceAnimationRunner` 等价物在系统侧逐帧映射到 SurfaceControl 几何。所以「tween 动画」在现代系统里的主要宿主是 system_server 和 Shell。

## 布局 / 内容过渡：Transition 框架

`android.transition`（`TransitionManager.beginDelayedTransition` + `ChangeBounds/ChangeTransform/Fade/…`）的做法是：一次布局变化的前后各截一份快照（捕获 view 属性），再对有差异的属性跑属性动画。`ChangeBounds` 动的是 **layout 参数本身**，每帧 relayout，是最贵的一类，层级深时就是帧预算杀手。Fragment 转场、`MotionLayout`（约束插值，也逐帧触发 layout/requestLayout）都属于这一族——功能强、成本高，长列表/深层级里慎用。

## 跨 Activity 内容转场（共享元素）

`ActivityOptions.makeSceneTransitionAnimation` + `android:windowActivityTransitions`：这是**唯一需要两个应用进程协作**的应用内转场。老的 `ActivityTransitionCoordinator`（`app/` + `wm/ActivityTransitionController`）在旧窗口上抓共享元素的快照（ghost view），等新窗口进来之后，把两边坐标对齐，再淡入切换。WMS 在这里只做两件事：按住旧窗口别拆、传递共享元素坐标；动画本身仍在两边的应用进程里跑。A12 之后，窗口级的移动并入了 Transitions，**共享元素这套应用侧机制原样保留**——窗口在动、内容也在动，两层叠在一起，是最容易掉帧的组合场景。

## 列表：RecyclerView

- `ItemAnimator`（默认 `DefaultItemAnimator`）：add/remove/move/change 四类 diff 动画，动的是**子 View 的 translation/alpha**（便宜）；predictive 动画要求 `LayoutManager.supportsPredictiveItemAnimations()`（LinearLayoutManager 支持），删除时新位置先算好再收尾。
- 滚动/fling：`OverScroller` 物理积分，时间源是输入 + Choreographer，应用的是 scroll 偏移（内容整体平移，不需子项重排）。
- RV 的掉帧典型不在动画本身，而在动画帧里触发的 `onBindViewHolder` + 图片解码——动画只是把主线程余量吃光的放大器。

## 应用内动画常见坑（速查）

| 症状 | 根因 | 检查 |
|---|---|---|
| 动画整体每帧掉 8–16ms | `onAnimationUpdate` 里重活/每帧建对象 | Perfetto UI 线程切片 |
| 平移卡但小圆点流畅 | 动了 layout 属性而非 translation | 检查 setter |
| 转 `View.setLayerType` 后更卡 | 软件层/滥用的离屏合成 | 用 `withLayer()` 精确区间 |
| 后台回来动画不恢复 | animator 被 onStop 场景 cancel 未恢复，或 callback 泄漏 | LeakCanary + 状态机 |
| Compose 动画掉帧 | 每帧 recomposition | Layout Inspector 的 phases 计数 |

# 窗口动画：WMS 侧的老链路（仍在用）

窗口动画，就是对某个 `WindowContainer`（activity / task / window）镜像出来的 **SurfaceControl** 逐帧发几何事务。A12 之前这套活全部在 system_server 里干：

| 组件 | 位置 | 职责 |
|---|---|---|
| `WindowAnimator` | `wm/` | 遍历所有 `WindowState` 的动画状态机，驱动点 |
| `SurfaceAnimator` | `wm/` | 每个 `WindowContainer` 的动画代理，抽象出「谁来跑」 |
| `LocalAnimationAdapter` + `SurfaceAnimationRunner` | `wm/` | **核心本地执行**：XML/代码算好关键帧，在 WMS 的动画线程（"android.anim"）逐帧发 `SurfaceControl.Transaction` |
| `AppTransition` / `AppTransitionController` | `wm/` | 应用切换的编排：收集切换意图、决定时机（等首帧/超时）、`goodToGo` 放行 |
| `ActivityRecord` 的 enter/exit | `wm/` | 读 `windowAnimationStyle`、`overridePendingTransition`（A14 后 `overrideActivityTransition`） |

老链路今天还有岗位：输入法窗口、普通 Dialog/Toast 的窗口进出场、一些 SystemUI 自己的窗口动画——**凡是不进 Task 组织体系的窗口动画，仍由 `SurfaceAnimationRunner` 这套跑**。Task/Activity 级的转场则整体迁往下一节的体系。

::: {.callout .warn}
老链路的结构性问题（Transitions 的动机）：动画跑在 system_server 单点；XML 关键帧表达不了跨进程协同（launcher 想接手）；起点不同步（新窗口首帧未到就开始播，闪白/闪黑）。理解这些才理解新体系为什么长成那样。
:::

## leash：窗口动画的通用脚手架

无论新旧体系，动画都不直接动原容器：WMS 先创建一个**临时父 layer（leash）**，把被动画的子 reparent 到 leash 下，之后只动 leash 的 transform/alpha/位置，转场结束把子 reparent 回原处、拆 leash。

好处：动画不改层级结构（WMS 的树保持不动）、多个子（一组 task、一对分屏窗口）可以作为一个整体动、leash 可以移交给别的进程（Shell / Launcher）去动而不放权层级。**「谁拿到 leash，谁就在做这段动画」**——这是读所有转场代码的钥匙。

:::: {.diagram caption="Transition 期间的 layer 树：leash 临时接管，动画只动 leash"}
```mermaid
flowchart TB
  subgraph TREE["转场期间的 Surface 层级（示意）"]
    ROOT["DisplayArea / Task 层级<br/>（WMS 容器树，保持不动）"]
    LEASH["动画 leash<br/>（临时 parent）"]
    WA["旧 Activity 的窗口 surface<br/>（退出中）"]
    WB["新 Activity 的窗口 surface<br/>（进入中）"]
    ROOT --> LEASH
    LEASH --> WA
    LEASH --> WB
  end
  CORE["system_server<br/>TransitionController：建 leash、定起终点、reparent"] -->|"一次性几何"| LEASH
  PLAYER["Shell / Launcher 转场 handler<br/>持有 leash，逐帧发事务"] -->|"transform / alpha / bounds"| LEASH
  APPA["被动画的应用进程"] -.->|"只管继续出帧<br/>不知情"| WA
```
::::

# 应用启动动画

## 三种启动，动画各不同

| 类型 | 进程 | 动画构成 |
|---|---|---|
| 冷启动 | 无，需 zygote fork | splash（starting window）→ OPEN 转场 → 首帧交接 |
| 温启动 | 在，activity 重建 | 同上，但 splash 时间短，常见快照 |
| 热启动 | 都在，仅 TO_FRONT | 一般是最近任务快照 + TO_FRONT 转场，无 splash |

splash 存在的唯一理由：**从点击到应用首帧之间那几百毫秒不能让用户看到上一个画面/壁纸/黑屏**。它是 WMS 建窗口、**SystemUI（Shell）代画内容**的一个假窗口（`TYPE_APPLICATION_STARTING`）。

## 冷启动全链路

:::: {.diagram caption="冷启动：splash 由 SystemUI 代画，首帧到达后与副本无缝交接"}
```mermaid
sequenceDiagram
  autonumber
  participant L as "Launcher"
  participant A as "system_server<br/>ATMS + WMS core"
  participant Z as "zygote"
  participant S as "Shell（SystemUI）"
  participant P as "App 进程"
  participant F as "SurfaceFlinger"

  L->>A: startActivity + ActivityOptions
  A->>A: Task 归宿决策、startingWindow 类型决策
  A->>S: addStartingWindow（shell 的 IStartingWindow）
  S->>F: splash 上屏（背景色 + 图标动画）
  A->>Z: startProcess（冷启动独有）
  Z-->>P: fork，ActivityThread.main
  A->>P: LaunchActivityItem 事务
  P->>A: relayoutWindow（setView / ViewRootImpl）
  P->>F: 首帧 buffer（BLAST 事务）
  A-->>S: 首帧上报，可以撤 splash
  A->>P: 传递 splash 副本参数（icon / 位置 / 时机）
  P->>P: 首帧之上再画一份相同 splash（SplashScreenView 副本）
  S-->>F: 撤 splash 窗口（同一个 latch 周期）
  P->>P: 副本淡出（App 自己的退出动画）
  A->>A: OPEN 转场收尾，快照记录
```
::::

关键设计点：

**starting window 的三种内容**（`wm/StartingSurfaceController` 调度，实现在 `shell/startingsurface/`）：

| 类型 | 内容 | 画的人 |
|---|---|---|
| snapshot | 上次退到后台时的截屏（`wm/TaskSnapshotController` 产出） | Shell 的 `TaskSnapshotWindow` |
| splash | 主题里的 `windowSplashScreenBackground` + 图标动画（默认 ≤1s）+ branding | Shell 的 `SplashScreenStartWindowImpl` |
| 兜底 | 纯色 / 无内容 | 同上 |

**为什么 SystemUI 画而不是应用画**：应用进程还没活。splash 窗口的 surface 由 WMS 创建，Shell 通过 binder 拿到后往里渲染——「窗口在 system_server，内容在 SystemUI，归属在应用」的三方结构。

**无缝交接（A12+ splash copy 机制）**：直接拆 splash 会闪一帧——app 首帧可能还没合成上去，或者内容和 splash 对不上。做法是：首帧就绪后，系统把 splash 的视觉参数（icon 位置、背景色）传给应用，**应用在自己的首帧上面叠一份一模一样的 `SplashScreenView`**；系统在同一个合成周期里撤掉真 splash，屏幕像素不变。随后应用调 `SplashScreen.setOnExitAnimationListener`，拿到 `SplashScreenViewProvider`，自导一段退出动画（比如 icon 缩到 toolbar），做完调 `remove()`。`SplashScreen.setKeepOnScreenCondition(true)` 还能把 splash 延长到数据就绪——splash 的生命周期由应用部分可控。

**启动转场**：icon 位置的窗口移动动画（launcher 接管的 RemoteTransition 或 shell 默认 handler）和 splash 并行跑。应用首帧来晚时，`AppTransition` 有超时强放行，避免系统级死等。

## 各阶段屏幕像素归属

| 阶段 | 屏幕上是谁 | 谁在画/动 |
|---|---|---|
| 点击瞬间 | Launcher（可能已有 icon 按压反馈） | Launcher |
| splash 出现 | splash 窗口盖住 Launcher 目标区 | SystemUI（Shell） |
| fork→首帧 | 仍是 splash（icon 动画在跑） | SystemUI |
| 首帧 latch | app 首帧 + 副本 splash 叠加 | App（两份都是它画的） |
| 交接后 | app 内容 + 副本淡出中 | App 全责 |

`am start -W` 的 TotalTime 大致就是「splash 出现→app 首帧」这段的 wall time，它衡量的是系统编排，不是动画流畅度。

# Transitions 转场体系（A12+）

## 角色

| 角色 | 进程 | 类 | 职责 |
|---|---|---|---|
| 收集与编排 | system_server | `wm/TransitionController`、`wm/Transition` | 监听容器变化，圈参与者，建 leash，管理同步与生命周期 |
| 同步 | system_server | `wm/BLASTSyncEngine` | 保证转场起点的原子性（见同步专题） |
| 播放器 | SystemUI（Shell） | `shell/transitions/Transitions`（实现 `ITransitionPlayer`） | 收到 ready 通知后选 handler 跑动画 |
| Handler | SystemUI | `shell/transitions/` 下默认 + 各 feature 包（PIP、splitscreen、desktop、显示形态变化…） | 真正逐帧发事务的人 |
| 远端 handler | Launcher 或任意进程 | `android.window.RemoteTransition` | 转场动画整体外包（launcher 最常用） |
| 信息载体 | — | `android.window.TransitionInfo` | 变化类型、leash、起终点几何，跨进程快照 |

## 生命周期

:::: {.diagram caption="Transition 生命周期：收集→同步→移交 shell 播放→收尾事务合并"}
```mermaid
sequenceDiagram
  autonumber
  participant E as "事件源<br/>（Binder IPC / 窗口操作）"
  participant C as "core<br/>TransitionController"
  participant B as "core<br/>BLASTSyncEngine"
  participant S as "Shell<br/>Transitions + handler"
  participant F as "SurfaceFlinger"

  E->>C: 窗口/Task 层级将变化
  C->>B: startSyncSet：冻结起点
  B->>F: 等所有参与者下一帧就绪
  C->>C: 圈参与者、建 leash、repaint 起点几何
  C-->>S: onTransitionReady(info, finishTx, finishCallback)
  S->>S: 匹配 handler（类型/过滤）
  S->>F: 逐帧事务动 leash
  S->>S: 动画完成（或超时）
  S->>F: finishTx 合并终点几何
  S-->>C: finish 回调
  C->>F: 拆 leash、reparent 回原层级、应用最终态
```
::::

补充点：

- **变化类型**（`WindowManager.TRANSIT_*`）：OPEN / CLOSE、TO_FRONT / TO_BACK（前后台切换一对）、REMAP（换 Display/DisplayArea，折叠和外接屏）、REORDER、CHANGE（几何/尺寸变化）等。一个转场里通常同时含多个 change——「B 进 + A 出」就是两条 change，共一个 leash 组。
- **Handler 匹配**：shell 的 `Transitions` 按 handler 注册优先级和类型过滤挑人。没人接的时候走默认 handler（fade/scale 这类通用动画），或者走 **Legacy handler**——它转手把 core 侧算好的老 XML 关键帧动画播掉，这就是「旧动画资源在新体系里继续生效」的那座桥。
- **RemoteTransition**：Launcher 向系统注册（比如 `ActivityOptions.setRemoteTransition`，或平台注册），把整段转场的值产生外包给 launcher。好处是：从最近任务点卡片回应用时，launcher 能让卡片位置和最终窗口位置连续起来。动画期间 launcher 拿着 leash 直接发事务，权限和 shell handler 同构。
- **超时兜底**：shell handler 卡死时 core 有超时强收尾，防孤儿 leash。

## 新旧并存的实际分工

| 动画 | 走哪套 |
|---|---|
| Activity/Task 打开、关闭、前后台 | Transitions（A12+ 全量） |
| 最近任务↔应用（launcher 参与） | Transitions + RemoteTransition |
| PIP 进入/退出、分屏、桌面窗口、折叠/换屏 | Transitions + shell feature handler |
| 输入法窗口、Dialog 进出场、Toast | 老 `LocalAnimationAdapter`（core 动画线程） |
| 共享元素内容动画 | 应用侧 `ActivityTransitionCoordinator`（新旧无关） |

# 前后台混合场景

## 场景 → 机制总表

| 场景 | 触发 | 值产生 | 动画载体 | 收尾 |
|---|---|---|---|---|
| 点击图标冷启动 | Launcher→ATMS | Shell 默认 handler 或 launcher RemoteTransition + SystemUI splash | 转场 leash + splash 窗口 | 首帧交接，转场 finish |
| 最近任务点卡片 | Launcher→ATMS | Launcher（RemoteTransition） | task leash + 快照 | TO_FRONT |
| 上滑回桌面（手势） | 手势检测 | **Launcher（IRecentsAnimationRunner）** | 全屏 task leash（非 Transitions） | finish-to-home |
| 快速切换（横滑） | 同上 | Launcher | 相邻 task leash | settle 到目标 app |
| 按钮切 PIP | 应用/API | Shell `shell/pip/`（spring 物理） | pinned task leash | 分窗模式变更 |
| 上滑中途进 PIP | 手势 | recents 动画转接 → shell pip | 同一 leash 换手 | 模式变更 |
| 分屏长按拖图标 | Launcher | Shell `shell/splitscreen/` + 拖拽回调 | 分屏 leash + 分隔线 | 分屏成立/取消 |
| 分屏拖分隔线 resize | 用户拖拽 | Shell divider 逐帧 | 两侧 task bounds | 松手 settle（spring） |
| 返回（传统） | back 键 | Shell 默认（CLOSE） | leash | finish |
| 返回（预测式） | back 手势 | **system 进度驱动 + Shell 系统动画** | 当前后台层 + 目标预览 | commit→CLOSE / cancel 回弹 |
| 旋转 | 传感器 | core（fixed rotation 预热） | 窗口 surface 预变换 | 单事务切换 |
| 折叠/展开、内外屏 | 显示变化 | Shell 显示形态 handler（REMAP） | DisplayArea 级 leash | remap 完成 |
| 输入法弹出 | 焦点变化 | **应用（inset 动画）+ WMS leash** | IME surface + 应用 inset | 同步到达 |
| 弹 Dialog | 应用 | core 动画线程（老链路） | dialog window surface | 无转场参与 |

总表里的规律：**用户身体越靠近谁，值产生就在谁那**——手指拖着的（recents、PIP、分屏线）在 Launcher/Shell；按一下就完的（点卡片、点图标）在系统默认 handler；内容自洽的（dialog、ime）各有专链。

## 上滑手势与 Recents Animation

recents 手势**不走 Transitions**，它是独立体系（`wm/RecentsAnimationController` + `IRecentsAnimationRunner`）。原因：手势动画要「跟手、可逆、可改判终点」，而转场体系是一次性收尾的模型，装不下这些要求。

:::: {.diagram caption="上滑手势状态机：可逆、可改判，最终三种结局"}
```mermaid
stateDiagram-v2
  [*] --> idle
  idle --> starting: 手势越过阈值
  starting --> driving: core 建全屏 leash<br/>runner 拿到 targets
  driving --> driving: 每帧按手指位算 transform<br/>（launcher 侧 choreographer）
  driving --> settleHome: 上滑到底松手
  driving --> cancel: 松手回底部
  driving --> toPip: 上滑停住且应用支持
  driving --> quickSwitch: 横滑换目标
  settleHome --> done: TO_BACK 收尾<br/>home 一直在底下画
  cancel --> done: leash 复位拆掉
  toPip --> done: 转交 shell pip handler
  quickSwitch --> done: settle 到相邻 task
  done --> [*]
```
::::

要点：

- `RecentsAnimationController` 在 core：它截获当前 task（加上 home、ime 等）的 leash 和几何快照，包装成 `RecentsAnimationTargets` 递给 launcher 的 `IRecentsAnimationRunner`。此后 core 退居二线，只等 `finishRecentsAnimation`。
- **跟手的值在 Launcher 产生**：launcher 用自己的 Choreographer + 速度物理（fling 外推）每帧算 leash transform 直发 SF，所以上滑掉帧要查 Launcher/SystemUI，不是查被最小化的应用。
- home 不需要动画进场——recents 期间 home 一直活着垫底（这也是「壁纸不闪」的原因），应用侧做的是 minimize（缩到侧边/缩小）。
- 结局四选一：settle home、cancel（回应用）、转 PIP（`PipTaskOrganizer` 接手同一 leash 继续动，无需二次起播）、quick-switch settle。
- 最近任务页本身（卡片瀑布、live tile）是 launcher 的应用内动画，与上述窗口层动画叠乘——**live tile 是真正的窗口在实时动**，不是录屏。

## PIP

进入 PIP 有三条路：应用主动调 `enterPictureInPictureMode`（模式变更走 Transitions 的 PIP 类型）、离开应用时 auto-enter（A12+ `setAutoEnterEnabled`，省掉中间帧）、recents 手势转接。三条路的执行者都是 shell `shell/pip/`：

- `PipTaskOrganizer`：接收 pinned 模式变更，管理 pip 生命周期；
- `PipAnimationController`：进入/resize 动画（timed 与 spring 两种实现），动的是 pinned task leash 的 bounds/缩放；
- 手势 resize / 拖动：`PipResizeInputConsumer` 截获触摸，值来自手指，逐帧改 bounds；
- 退出回全屏：反向 transition（spring 拉回）。

PIP 下应用的动画照常：应用进程可见、vsync 照发、Compose/animator 照跑——**前后台不是二值开关，是可见性 + inset + 尺寸的连续状态**，这正是「混合场景」的典型。

## 分屏、多窗、桌面窗口

- 进入：走 Transitions 对应类型 + `shell/splitscreen/` handler。launcher 的拖入（长按 icon 甩到边缘）本质是在拖拽回调里连续发 `WindowContainerTransaction`。
- resize 拖拽：分隔线（divider）跟手，逐帧改两侧 bounds，松手后 spring settle。跟手期应用会连续收到 `onMultiWindowModeChanged` 和尺寸变更，**这一场景掉帧的主因是应用每帧 relayout**——系统侧动画很便宜，贵的在应用侧的 measure/layout。
- 桌面窗口（A15+ `shell/desktop/`）的拖动/边缘 resize 同构：手势驱动 + 单 window 的几何事务。

## 旋转与折叠

- **fixed rotation（A13 起主链路）**：旋转不再「先转再重排」闪一下。core 先冻结显示，**让所有窗口在旧朝向下先按新尺寸重排**（配合同步集），然后一个事务把所有 surface 一起预变换到新朝向。用户最后看到的直接就是新朝向、内容已适配。核心逻辑在 `wm/DisplayContent` / `wm/DisplayRotation` 一族。
- **折叠/展开、内外屏切换**：容器跨 Display/DisplayArea 移动，走 REMAP 转场，shell 的显示形态 handler 负责搬家动画（展开时常见应用列表从半屏展开到全屏的包裹动画）。
- 与前后台叠加的场景（比如展开瞬间前台恰好是 video/PIP）由 handler 按类型组合处理——这是 REMAP + PIP 两类 change 共存在一个 Transition 里的例子。

## 预测性返回（Predictive Back）

- 应用侧：`OnBackInvokedDispatcher`（A13+）取代 KeyEvent BACK；`OnBackInvokedCallback#onBackProgressed` 按手势进度收到回调——**应用可以在手势完成前渲染退出预览**（`android:enableOnBackInvokedCallback`）。
- 系统侧：core 的 `wm/PredictiveBackController` 拦截手势进度；手势未松手期间，后台目标已可见/当前层缩小退让（跨 activity 的系统动画由 shell 执行，视觉上是「当前 activity 缩小露出底下那个」）。
- 松手：commit → 正常 CLOSE 转场（此时预览已经就位，几乎无动画距离）；cancel → 回弹动画回原状。
- 本质是**把「返回动画」的时间轴从「松手后」提前到「拖动中」**——动画值产生者是手势进度，运行者是 shell，应用只是被告知进度并可选择自绘。
- rollout 注意：A16 起对 gesture nav 默认开启，target SDK 门槛逐版本演进（具体门槛见未验证项）。

## 输入法 inset 动画：窗口动画与应用内动画的接缝

IME 弹出是「窗口动画 + 应用内容动画」必须同拍的教科书案例：

1. WMS 决定显示 IME，给 IME 窗口建 leash（`wm/ImeInsetsSourceProvider`），并把**动画执行权移交给应用**——应用侧 `view/InsetsController` 拿到 leash；
2. 应用在专用线程（`view/InsetsAnimationThread`）上逐帧改 IME surface 的 alpha/y——**应用进程在动别人（IME）的窗口**；
3. 同一帧里，应用按 `WindowInsetsAnimationCompat` 的进度推进自己布局的 inset 动画（编辑框随键盘上浮），保证**内容位移和键盘位移同拍、不撕裂**；
4. 结束后交还 leash。

应用不参与时（不声明 inset 动画控制），退回 WMS 本地动画 + 内容瞬移——「键盘弹上来内容跳一下」这个老观感就是从这来的。同类接缝还有导航条/状态栏 inset。

## 后台进程的动画行为

- Choreographer 的 vsync 分发以**窗口可见性**为准：surface 被完全遮挡后 SF 不再合成，应用仍可能收到回调（见渲染文档），动画空转;
- `onStop` 后 ViewRootImpl 停止 traversal，但 animator 状态机活着，回到前台续跑——所以「后台动画回来跳帧」多半是回来第一帧冷路径（GC/缓存失效），而非动画被冻结；
- PIP/多窗口里「后台 task」实际是**可见的**：vsync、动画、合成都全速运行，只是 bounds 小——这是「前后台混合」里最贵的常态（视频 PIP 即如此）。

# 同步机制专题：转场为什么不闪一帧

窗口动画的问题从来不是「动」，而是**起点和终点的原子性**：

- 起点不原子：新窗口第一帧没 latch 就开始播进入动画 → 闪黑/白一帧；
- 终点不原子：动画收尾事务与应用最新一帧竞速 → 结束瞬间跳变。

解法是**同步集（sync set）**，两处使用：

:::: {.diagram caption="同步集：起点冻结与终点合并，两端各一次"}
```mermaid
flowchart TB
  subgraph START["转场开始（起点同步）"]
    A1["core: BLASTSyncEngine.startSyncSet"]
    A2["参与者：每个窗口的下一帧 buffer<br/>（ViewRootImpl 侧 SurfaceSyncGroup）"]
    A3["全部就绪 → 一个事务原子应用<br/>→ leash + 起点几何一起生效"]
    A1 --> A2 --> A3
  end
  subgraph END["转场结束（终点同步）"]
    B1["shell handler 播完，提交 finishTx"]
    B2["core 合并：拆 leash + reparent<br/>+ 最终几何"]
    B3["单事务发 SF，与应用最后一帧<br/>同 latch 周期生效"]
    B1 --> B2 --> B3
  end
```
::::

- `wm/BLASTSyncEngine`：core 侧的同步编排器，`ViewRootImpl` 用 `android.view.SurfaceSyncGroup` 把「我的下一帧」注册进去；集合满足后回调，**起点所有像素在同一合成周期生效**。转场、resize、starting window 撤除都靠它。
- Splash 交接（前文副本机制）是同一思想的应用级版本：两个内容一致的画面在同一周期换手。
- 帧级对齐：动画值帧与内容帧可能差 ±1–2 个 vsync（shell 发的事务走 vsync-sf latch，应用帧走完整管线）——视觉表现为「窗口动起来了、内容还停在旧位置」，这是**结构性的**，同步集消除的是起点/终点跳变，不是逐帧内容滞后。彻底消除需要 `Transaction.setFrameTimeline`（把动画事务对齐到指定 deadline 的 latch）之类的帧时间线手段。
- 代价：同步 = 等最慢参与者。慢应用会拖住整个转场起点，所以 core 对 sync 也有超时强放行——**卡转场的问题经常被这个超时掩盖**：看到的是「动画照跑了」，其实是系统放弃了原子性。

# 排查与工具

## 工具表

| 工具 | 看什么 | 备注 |
|---|---|---|
| Perfetto frame timeline | 帧的预期/实际 deadline、掉帧归类（app / SF / HWC） | 动画掉帧首选 |
| Perfetto `surfaceflinger.transactions` / `layers` track | 谁在哪个时刻发了什么事务、layer 几何逐帧变化 | 窗口动画归因首选 |
| WinScope（WM trace + SF 事务轨迹回放） | 转场全过程的层级/事务动画 | `adb shell cmd window tracing start`（SF 侧见未验证项） |
| `dumpsys window transitions` | 最近转场记录、类型、参与者、handler | A12+ |
| `dumpsys window animator` | 当前进行中的窗口动画状态 | 老链路 |
| `dumpsys gfxinfo <pkg> framestats` | 应用内动画帧耗时 | 粗粒度 |
| `am start -W` | 启动编排时间（非流畅度） | |
| `dumpsys activity recents-animation`? | recents 会话状态 | 名称未验证 |

## 排查决策树

:::: {.diagram caption="动画掉帧/跳变的归因路径"}
```mermaid
flowchart TB
  Q{"症状定性"}
  Q -->|"应用内动画不平滑"| A1{"动画改的是什么？"}
  A1 -->|"layout 属性 / ChangeBounds"| A2["每帧 relayout 成本<br/>Perfetto 看 traversal 切片"]
  A1 -->|"translation / alpha"| A3["UI 线程每帧回调超时<br/>或后台进程被限频"]
  A1 -->|"Compose"| A4["检查是否每帧 recomposition<br/>下沉到 graphicsLayer"]
  Q -->|"窗口 / 转场不平滑"| B1{"值产生在哪个进程？"}
  B1 -->|"跟手动画（recents / PIP / divider）"| B2["查 SystemUI / Launcher<br/>动画线程 + 输入线程"]
  B1 -->|"非跟手（默认 handler）"| B3["WinScope 看事务间隔<br/>是否有 sync 等待/超时"]
  Q -->|"起点或终点闪一下"| C1["同步集问题：<br/>被超时放行 / 应用首帧晚<br/>frame timeline 定位慢参与者"]
  Q -->|"动画整体慢动作感"| D1["刷新率切换中<br/>查 frame timeline 帧长突变"]
```
::::

# 关键类速查表

| 类/包 | 位置 | 一句话 |
|---|---|---|
| `Choreographer` / `AnimationHandler` | `view/` / `anim/` | 应用动画的时钟与回调入口 |
| `ValueAnimator` / `ObjectAnimator` / `TimeInterpolator` | `anim/` | 值的产生与插值 |
| `RenderNode` 属性动画路径 | `view/` + `hwui/` | translation/alpha 类属性的廉价动画 |
| `android.transition` + `ActivityTransitionCoordinator` | `app/`/`transition` | 内容过渡与共享元素 |
| `InsetsController` / `InsetsAnimationThread` | `view/` | 应用代跑 IME 窗口动画 |
| `SurfaceSyncGroup` | `view/` | 应用侧「我的下一帧」注册同步集 |
| `WindowAnimator` / `SurfaceAnimator` / `LocalAnimationAdapter` | `wm/` | 老窗口动画执行链（仍在用） |
| `AppTransition` / `AppTransitionController` | `wm/` | 老切换编排 |
| `TransitionController` / `Transition` / `BLASTSyncEngine` | `wm/` | 转场编排 + 起点原子性 |
| `StartingSurfaceController` | `wm/` | starting window 调度 |
| `TaskSnapshotController` | `wm/` | 后台快照（温启动/最近任务素材） |
| `RecentsAnimationController` | `wm/` | 手势前台后台专用通道 |
| `PredictiveBackController` | `wm/` | 预测返回的进度分发 |
| `ITransitionPlayer` / `Transitions` / 各 handler | `shell/transitions/` | 转场播放器与具体动画 |
| `startingsurface/`（splash、快照窗口） | `shell/` | SystemUI 代画的启动画面 |
| `pip/`（organizer、animation controller） | `shell/` | PIP 全链路 |
| `splitscreen/` / `desktop/` | `shell/` | 分屏与桌面窗口 handler |
| `android.window.TransitionInfo` / `RemoteTransition` | `window/` | 转场跨进程数据与外包协议 |

# 🧱 第一性原理拆解：Android 动画机制

前面各节是「系统已经长成什么样」的整理；这一节倒过来，把机制拆回基本事实，看它**为什么只能是这个样子**。

## 一句话定义

> 动画 = 在离散的显示节拍上，把某个视觉属性从上一个值推进到下一个值。Android 动画机制的全部复杂度，不是来自「怎么动」，而是来自三个分工问题：**谁算值、值作用在什么载体上、多个进程怎么对齐节拍**。

## 它解决什么问题？

在动画机制存在之前（假设的裸系统：有进程、有 surface、有合成器），你也能做动画——每帧自己睡 16ms 重画全屏——但代价是：

- 值产生和绘制挤在同一个进程的同一帧预算里，动一下 100KB 的自绘内容就要整帧重画；
- 窗口移动要通知归属进程，而那个进程可能正在启动、被冻结、或者干脆没活过；
- 两个进程各按各的时钟出帧，切画面瞬间一个先到一步，屏幕上闪一帧错位。

也就是说：**节拍是全局的，像素和权力是分散的**——动画机制本质是在这个矛盾上打的补丁集合。

## 基本事实

1. **屏幕按固定节拍取像，人眼把 ≥24 张/秒的离散图感知为连续运动**：动画不需要「中间过程真实存在」，只需要每个节拍有一张正确的图。
2. **屏幕像素只有三个来源**：应用画的内容（buffer）、系统对 surface 施加的几何（transform / alpha / 位置）、SF 对多层的合成结果。
3. **几何变换不需要重新生成像素**：GPU 采样同一张纹理即可平移、缩放、旋转它——「动一张画」和「重画一张画」成本差一个数量级。
4. **窗口归属进程不决定窗口出现在屏幕哪里**：位置、层级、可见性是 system_server 树上的决定，像素合成在 SF——应用只投稿件，不排版面。
5. **进程会慢、会死、会还没出生，但屏幕节拍不能停**：任何依赖「某个特定进程及时响应」的动画方案都是不可靠的。

## 从零重建

从事实 1+2 出发：动画要做的只是「每个节拍给 SF 一张正确的图」。那最便宜的做法是什么？事实 3 说，**能不重画就不重画**——于是有了第一条分水岭：动几何（便宜，动 surface 属性）vs 动内容（贵，重新出帧）。应用内动画选边：`translation/alpha` 走 RenderNode 属性（事实 3），`ChangeBounds` 走 relayout（违背事实 3，所以贵）。这一步有别的选择吗？有——所有动画都重画，那就是软件渲染时代，被 GPU 时代淘汰。

接着事实 4：既然位置从来不是应用决定的，那**移动一个窗口根本不需要通知它的归属进程**——system_server 或任何拿到 surface 控制权的人直接发几何事务就行。推论：窗口动画的执行者可以是任何「拿得到 leash 的进程」。这是整个转场体系权力的物理基础。为什么 A12 前全在 system_server？因为当时没人想清楚 leash 该外借给谁；为什么 A12 后 Shell / Launcher 能接管？不是能力变化，是**协议**变化（TransitionInfo + leash 移交）。

事实 5 逼出 starting window：启动动画的时间窗口恰好横跨「进程还没出生 → 第一帧已好」，这段真空期必须有人**代画**——只能是不依赖目标进程的第三方（SystemUI）。而交接那一刻（真身顶替替身）要无缝，就得让两张图内容一致地同周期换手——splash 副本机制是事实 1（离散取像）的直接推论：只要两张图在换手的那个节拍像素一致，用户就感知不到换手。

最后多进程节拍对齐：事实 1 说取像是离散的，转场起点的「多个窗口各自新状态」要么同拍生效、要么被逐个取像——后者就是闪帧。所以需要同步集（BLASTSyncEngine / SurfaceSyncGroup）：**把「就绪」从单点概念变成集合概念**。备选方案是全局帧锁（所有进程硬对齐），代价是所有动画被最慢进程拖死；A12 选的是按次组装的临时集合 + 超时强放行——放弃完美原子性换可用性。

推导链收口：**三层模型（值/载体/节拍）不是设计出来的分类，是五个基本事实各自逼出的结果**。

# 🎓 费曼讲解：Android 动画机制

## 生活类比

> 想象一场**电视直播的木偶剧**：电视台每 1/60 秒对着舞台拍一张照片播出去（vsync 节拍）；摄像师把台上所有东西拍进同一张照片（SurfaceFlinger 合成）；每个木偶背后有一个画家，赶在每次快门前给木偶换好新姿势（应用进程出帧）；舞台工作人员负责搬桌子、拉幕布、调灯光（system_server / Shell 的几何事务）。
>
> 观众看到木偶「动起来」，其实是画家每张换一点姿势——而木偶**从舞台左边飘到右边**，是工作人员整张桌子在搬：画家对此毫不知情，他还在专心画下一个姿势。

::: {.callout .warn}
**类比失效的地方**：直播里观众不能真的伸手拖桌子（真实系统里 recents / PIP 手势恰恰是「观众拖桌子」，而且是电视外的人——Launcher——在替观众搬）；快门之间没有「取像排队、赶不上下一班」的概念（真实系统里有 latch / deadline）；木偶剧没有「画家还没到岗」的第三方代画（starting window）。
:::

## 通俗解释

为什么「平移一个按钮」很便宜？把按钮想成画在一张透明胶片上的小人——移动胶片不用重画小人，只是把胶片贴到桌面的另一个位置。`translationX` 动的是胶片位置，`margin` 动的是重新排版桌面（周围所有东西都得跟着挪）——这就是「动画改什么」比「动画多长」更影响流畅度的原因。

为什么你切到别的应用，那个应用被「搬走」时它自己毫不知情？因为它只负责往摄像机投稿件，从来不管自己在画面里的位置。搬桌子的人在电视台后台（system_server）或者特邀搬运工（Shell / Launcher）。所以转场掉帧时去查应用进程，多半查错了门——去查搬运工（SystemUI / Launcher）的调度。

为什么点开一个应用，先是「假画面」？因为画家（应用进程）还在路上——化妆间都没进（进程刚 fork）。剧组不能让镜头空着，就先举一张和第一幕一模一样的大照片（splash）顶在台上。等画家画完第一幕，把照片换成真身，**在换的那一拍两张内容一模一样**，观众察觉不到——这也是为什么你偶尔会看到「闪一下」：多半是照片和第一幕没对上，或者换手没卡在同一拍（同步被超时放行了）。

为什么转场开始和结束的瞬间最容易闪？想象快门是连续的，任何「一半部门改好了、另一半还没」的时刻都会被拍下来。同步机制就是导演喊「各就位」——所有人报「好了」才开机。但有个丑话说在前：**如果有个画家特别慢，导演等不及就先开机**（超时强放行）——你看到的某些「偶尔闪」，正是导演放弃了等待。

## 🔴 难点标记

1. **「窗口在动，应用却不知道」**——难接受是因为直觉认为窗口属于应用。破法：把「窗口」拆成两半——像素（应用投稿件）和位置（后台排版面），直觉里那个「窗口」其实是后一半，它从来就不归应用管。
2. **「同步了还是有 1–2 帧滞后」**——同步解决的是**起点/终点不跳变**，不是**逐帧内容跟随**。窗口几何在 vsync-sf 直接 latch，内容要跑完整条应用管线，两条路长度天生不等——所以「窗口动起来了、内容还停在原地半拍」是结构性的，不是 bug（见「同步机制专题」）。

# 🤔 苏格拉底提问：Android 动画机制

下面的问题不要求背答案，先自己推一遍，再看参考思路。

## 基础检验

**Q1 [概念澄清/L1]**：「应用内动画」和「窗口动画」的分界到底是什么——动画代码写在哪、被改的属性属于谁、还是值产生进程是谁？用三个例子测试你的定义。

<details>
<summary>💡 参考思路</summary>

可靠的是后两个的组合：**看值作用的载体属于谁的管辖，以及值在哪个进程产生**。测试：IME 弹出时，动画代码在应用里跑（`InsetsController`）、动的却是 IME 的窗口 surface——按「代码写在哪」分类它是应用动画，按载体它是窗口动画；这正是为什么它被本文放进「混合场景」。共享元素转场代码在两个应用进程里，动的也是各自 View，但窗口的「按住不拆」归 WMS——两层叠加。所以单一维度都会漏：**载体定成本，进程定归属，两者一起定排查入口**。

</details>

**Q2 [假设探查/L2]**：一个常见预设是「动画卡 = 应用 UI 线程超时」。这个前提在哪些场景系统性不成立？

<details>
<summary>💡 参考思路</summary>

值产生不在应用进程的所有场景：转场（Shell / Launcher 出值）、recents 手势（Launcher 出值）、PIP 进入（Shell spring）、分屏拖线（Shell divider）。此时应用 UI 线程即使完全空闲，动画照样掉帧——掉帧点在 SystemUI / Launcher 的动画线程或输入线程。反过来，应用出值的场景（item animator、Compose 动画）里这个前提才成立。推论：**排查第一步不是抓 trace，是先给动画定类**（对应「排查决策树」第一个分叉）。

</details>

## 进阶追问

**Q3 [因果追问/L3]**：如果系统里彻底去掉同步集（BLASTSyncEngine / SurfaceSyncGroup），用户具体会在什么时刻、看到什么？

<details>
<summary>💡 参考思路</summary>

两类时刻：**转场起点**——新窗口第一帧未 latch 而进入动画已开始，快门拍到「空 window 或旧几何」，表现是转场第一拍闪黑/白/壁纸；**splash 换手**——真身首帧和替身撤除不在同一 latch 周期，表现是启动末尾闪一下。**逐帧内容滞后不会变**——那本来就不是同步集管的（两条管线长度差）。另外会失去的是「resize 时的原子重排」（窗口新尺寸和内容新布局分两拍生效，一拍错位画面）。注意一个反向推论：今天你仍偶尔看到这些闪帧，说明**超时强放行已经生效**——同步集在但被放弃了等待。

</details>

**Q4 [边界测试/L4]**：上滑手势为什么没有并入 Transitions？如果强行把 recents 手势做成一个普通 Transition，会在哪几个环节崩坏？

<details>
<summary>💡 参考思路</summary>

三个环节：**可逆性**——手势随时可能 cancel 回应用，Transition 的模型是「开始即奔向终点」，回弹需要重新起一个反向转场，期间两套 leash 接管会有缝；**值产生**——Transition 的动画在 onTransitionReady 之后才开始，而跟手动画的值来自手指，必须在 ready 之前就已在驱动（预建全屏 leash + snapshot 的 `RecentsAnimationTargets` 就是为此）；**改判终点**——一个手势可能终局 home / 回应用 / PIP / 相邻 task 四选一，且松手前不决定，Transition 的类型在收集期就定死。反过来这解释了为什么 PIP 转接能丝滑：**leash 换手不换帧**，`RecentsAnimationController` 直接把在动的 leash 交给 shell pip handler，不需要二次起播。

</details>

**Q5 [关联迁移/L5]**：预测返回、recents 手势、IME inset 动画都是「动画值来自手势进度」。对比三者的值产生者和值执行者，谁能把动画**交到应用手里**？这个能力的前提是什么？

<details>
<summary>💡 参考思路</summary>

| | 值产生 | 值执行 | 应用能接手吗 |
|---|---|---|---|
| recents 手势 | 手指 → Launcher | Launcher 动 leash | 不能，应用只是被动最小化 |
| 预测返回 | 手势进度 → system 分发 | Shell 系统动画 + 应用可自绘预览 | **部分**：进度回调给应用（`OnBackInvokedCallback`），应用可选择渲染预览 |
| IME inset | 焦点事件 | **应用**（`InsetsController` 拿 leash 代跑） | **完全**：应用既动 IME 的窗口又动自己的布局 |

前提是**系统的进度可见 + surface 控制权可移交**：IME 场景两者都给（leash 外借 + inset 进度回调），所以才有「内容与键盘同拍」的可能性；recents 两者都不给，应用全程无感。预测返回是折中态——只给进度不给 leash。判断一个混合场景的应用可参与度，就看这两样给了什么。

</details>

## 思想实验 🧪

假设把 vsync-app 和 vsync-sf 的相位**完全锁死为同一时刻**（应用出帧与 SF 取像同拍），转场会更顺还是更卡？先自己推三步再往下看。

<details>
<summary>💡 参考思路</summary>

更卡。锁死后应用必须在「快门前」完成 measure→draw→queue buffer 的全链路，而这链路（UI 线程 + RenderThread + 跨进程事务）本来就吃不完一个完整周期——现状的错开相位正是给这条链路留出的流水线槽。锁死等于把流水线退化为逐帧串行：每个节拍要么丢帧要么被迫降频。错开的代价是**结构性滞后 1–2 帧**（难点标记 2），收益是吞吐。这也是为什么「彻底消除窗口动画与内容的半拍错位」在物理上没有免费方案——`setFrameTimeline` 类手段是把滞后**变成可声明的**（选哪个 deadline），而不是消灭它。

</details>

## 终极问题 🏆

**Q6 [反向论证/L6]**：有人说：「Transitions 把动画从 system_server 挪到 Shell 是过度设计——动画最终都是发几何事务给 SF，那不如全部下沉到 SurfaceFlinger 里做：core 报状态变化，SF 自己插值播放，一个进程搞定，还天然同拍。」你怎么反驳，或部分认同？

<details>
<summary>💡 参考思路</summary>

先承认它对的部分：SF 下沉确实天然解决「值与合成同拍」（难点标记 2 消失），且少一次跨进程。但三个结构性反驳：

1. **SF 不认识语义**。转场是语义事件（哪个 task 对应哪个 launcher 图标、PIP 该 morph 到哪个矩形、back 的目标是谁）——SF 只见 layer。值计算需要语义坐标（图标位、布局感知），下沉就得把语义搬进 SF，破坏「SF 不认识窗口」的分层（渲染文档的分工表正是刻意的边界）。
2. **下沉没有终点**。recents 手势跟手需要 launcher 的速度物理与预测，back 预览需要应用自绘，splash 需要主题语义——都下沉等于 SF 变成第二个 shell，而它同时还是合成器：**实时性与非实时任务抢同一个进程**，掉帧的反而是合成。
3. **A12 的挪动方向本来就不是「换进程」，是「立协议」**：leash + TransitionInfo 把「谁动窗口」从权力问题变成接口问题，Shell / Launcher / 应用都能按需接手。SF 方案是把这个开放协议重新焊死在一个进程里。

收口：同拍问题的正解是帧时间线（把 deadline 声明给 SF），而不是把大脑搬进合成器。

</details>

# 未验证项

以下内容为机制层面的把握 + 名称/参数级的不确定，引用前需查证：

- shell 侧具体 handler 类名（`DefaultTransitionHandler`、`LegacyTransitionHandler`、`MixedTransitionHandler`、显示形态变化的 `DisplayChangeTransitionHandler`）与注册优先级机制；
- 预测返回在 shell/SystemUI 侧的具体执行类与各版本默认开启门槛（target SDK 线）；
- fixed rotation 的具体类名（`SeamlessRotator` 所在包）与预变换事务细节；
- recents 手势的输入检测归属（SystemUI navbar gestural 包 vs shell gesture 包，A13 后有迁移）；
- `dumpsys activity recents-animation`、SF 事务 trace 的准确开关命令（WinScope 面板一键开关最稳）；
- 动画期间 power boost 的公开接口（A15+ 方向正确，接口名未查证）；
- `RemoteTransition` 公开 API 的引入版本（平台内部用远早于 public API）；
- `SurfaceSyncGroup` 的公开 SDK 版本；
- hwui 是否仍存在 RenderThread 直接驱动的动画上下文（`hwui/animation/`，历史上服务 RenderNodeAnimator）。

# 变更记录

| 日期 | 版本 | 说明 |
|---|---|---|
| 2026-11-06 | v0.1 | 初稿：三层模型、时钟基座、应用内动画、启动与 splash 交接、Transitions、前后台混合场景、同步专题、排查路径 |
| 2026-11-06 | v0.2 | 补学习视角：第一性原理拆解（五个基本事实重建三层模型）、费曼讲解（木偶剧类比与难点标记）、苏格拉底提问（L1–L6 + 思想实验） |
| 2026-11-27 | v0.3 | 可读性修订：拆写正文流程与结论段的长句、补全主语，事实与结构不变 |
