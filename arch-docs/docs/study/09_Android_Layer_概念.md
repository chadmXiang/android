---
title: "09 - Android 的 Layer：和 WindowState、Surface、Buffer 什么关系"
date: "2026-11-27"
summary: "Android 16 的 Layer 机制详解：统一 Layer 与五种前端表示，WindowState/SurfaceControl/Surface/Buffer 各自的边界，Layer 的创建与销毁、可变的窗口层级、buffer 的双落点、多输出合成、relative Z 与事务屏障，最后覆盖效果类 API 与资源排障。"
status: "评审中"
version: "v1.4"
author: "我"
---

**Transition 系列总入口**：[从应用启动到动画收尾的全链路导航](../android-transition-end-to-end-guide.html)。本篇负责合成场景身份、层级和buffer生命周期；内容生产见 [08 RenderThread](08_RenderThread_一帧渲染.html)，圆角继承见 [06 圆角](06_Android_setCornerRadius_圆角实现链路.html)。

::: {.callout .info}
**源码基线：Android 16。** 路径用标准相对形式，Java用`类.方法`、C++用`类::方法`定位。老资料的BufferQueueLayer/BufferStateLayer/ContainerLayer等类族不再是当前主架构；当前采用统一Layer并由类型flags、内容和请求状态派生行为。车机私有Flattened/mirrorGroup等逻辑单独标注，不泛化成原生AOSP保证。
:::

# 先讲清楚五样东西分别是什么

Layer是SurfaceFlinger合成场景中的**稳定身份与状态节点**，可有buffer，也可只有颜色、效果或组织关系。buffer每帧换，Layer身份不必换；SurfaceControl是客户端操作该身份的句柄门面，Surface是生产buffer的接口，WindowState则是WMS的窗口管理节点。

<span id="概念对照表全文最核心的一张表"></span>

## 六列表：不是同一对象的五个别名

| 概念 | 所在位置 | 本体/所有者 | 是否自身就是像素 | 生命周期 | 映射边界 |
|---|---|---|---|---|---|
| WindowState | system_server | WMS窗口账本/WindowContainer节点 | 否 | 窗口创建、relayout、移除 | 有surface阶段才对应特定SC；祖先/内容/子Surface不是固定一对一 |
| SurfaceControl | app/WMS/Shell等客户端 | native control、Binder handle、layerId | 否 | 本地引用可复制和release | 多个客户端副本可指同一身份；某些native lazy路径另有BBQ子层 |
| Surface | 生产者侧 | ANativeWindow/IGraphicBufferProducer门面 | 否，提供生产口 | 可disconnect/transfer/recreate | 不等于Layer；Java对象不变也可换内部producer |
| Layer | SF | 统一场景/资源收尾对象及前端状态 | 可选内容槽，不等于一张buffer | 句柄与父关系决定场景身份销毁条件 | 请求/层级/快照/FE/output有多种表示 |
| GraphicBuffer / BufferData | 生产者与消费者共享 | 像素存储及帧/同步元数据 | GraphicBuffer有像素；BufferData是描述 | dequeue→生产→queue→消费→release→复用 | 多帧/多Layer/多输出可共享存储，fence约束安全访问 |

SurfaceControl里可以缓存Surface/BBQ等门面，并不使SurfaceControl本身变成像素。相同名称的Layer也不能代替身份判断；真正关联要用handle/layerId/frameNumber及相应generation，而不是window title。

# 为什么需要 Layer 这层抽象

假如 SF 只接收 buffer 地址、没有稳定的场景节点，那每次换像素都得重新描述一遍窗口位置、z、父子、输入/安全和效果。Task 整组淡出会变成「逐窗口改所有 buffer」的临时规则；纯容器会没有可以挂属性的对象；镜像也很难在不复制像素的情况下复用内容和几何。

| 缺少Layer的直接设计 | 问题 | 当前分离方式 |
|---|---|---|
| 一buffer就是一窗口 | 换帧会丢稳定身份和策略 | Layer身份稳定，buffer只是可选内容 |
| 所有位置写进像素 | 整组动画要重生产每个窗口 | 父容器继承transform/alpha/crop |
| 不画像素就不建节点 | Task/Activity/leash组织无处放 | container可以无自身内容 |
| 每输出复制全部内容 | 投屏/镜像带宽和内存膨胀 | Requested state复用，按path/output派生实例 |
| 释放客户端对象立刻删像素 | 在途消费者可能仍读buffer | 身份销毁与资源引用/fence收尾分开 |

根本矛盾是：**生产者本地异步产内容，合成器全局决定内容的身份、几何、次序与显示策略。** Layer是跨生产者的身份，不只是buffer的包装。

## 六个基本事实

1. **当前有统一Layer，本体仍存在。** 前端重构没有把Layer类完全删掉；它继续负责buffer latch、回调、帧统计和资源收尾。
2. **五种表示不是五份像素。** handle、requested、hierarchy、snapshot和Layer本体各有职责，FE/output还承接路径和输出差异。
3. **内容可选。** container不贡献自身像素；color/blur/shadow/sideband等也不必有普通GraphicBuffer。
4. **z依赖层级和relative图。** 一个整数不等于跨场景绝对排序；负/非负z决定与父的局部关系，再被全局遍历展开。
5. **存在、可见、释放、销毁分开。** hide不删身份，release只减少引用，无句柄且无实际父才满足前端销毁条件。
6. **事务原子不等于present完成。** setter写what/字段，apply排队；ready/commit/合成/display/资源release各有阶段。

## 从零重建：一个身份，多种视角

第一步，给场景节点创建唯一身份和 Binder handle，客户端就有了稳定的「遥控器」。第二步，把客户端请求保留成 RequestedLayerState——不能让每次 setter 直接改合成器正在读的最终状态。第三步，由父子/relative/mirror 关系构造遍历图；第四步，从图和请求派生出扁平快照，合成器就不必在每个输出上临时沿树重新解释所有属性。

第五步，保留 Layer 本体来处理 buffer 和帧资源：前端请求适合做几何推导，但代替不了「旧 buffer 何时释放」「统计回调给谁」这些事。第六步，给每个遍历 path 建 LayerFE，再给每个 display output 建 OutputLayer，把镜像路径和输出能力隔离开。最后，用 Changes/what 减少无变化时的工作，并保留事务 ready/屏障机制——不要把效率优化当成可以跳过同步契约的理由。

# 费曼讲解：美术馆里的画框和照片

WindowState像物业的展位登记表；SurfaceControl像遥控画框的控制器；Surface像印制照片的出纸口；Layer像固定在展厅的画框；buffer是每次换进去的照片。控制器可以复制给不同管理员，扔掉自己那只不代表墙上的画框立即消失。画框也可以只组织一组小画框，本身没有照片。

镜像像同一张照片的另一种展示路径：不是再冲印一张像素拷贝，而是复用内容、派生另一套位置/裁剪/输出状态。CLIENT合成又像把多个画框画成一张展厅底图，这时多个Layer在HWC侧可能汇入同一个client target。

::: {.callout .warn}
**类比局限**：LayerHierarchy是含relative/mirror的图，不是墙上严格单父树；场景身份销毁和GPU/显示对旧buffer的引用可能在不同时间结束。五个化身是数据分工，FE/output是派生实例，不是每个框内五张照片。
:::

## 三个难点

- **遥控器释放不等于画框摘下**：有其他handle引用或实际父关联时，Layer可继续存在。
- **无buffer不等于无效果**：颜色/模糊/阴影和sideband通路不以普通buffer作为唯一输入。
- **同一身份不等于单一屏幕实体**：mirror path和多个output可产生多个快照/输出实例，反过来多个CLIENT层又可合成一个target。

<span id="五个化身的流水线"></span>

# 五个化身的流水线：Layer并未被前端取代

| 化身 | 保存什么 | 创建/更新者 | 谁消费 | 不能与谁混同 |
|---|---|---|---|---|
| LayerHandle | Binder引用、layerId及关联Layer | SF创建，引用销毁回调 | 客户端SC/事务解析 | 不含buffer，不是Requested state |
| RequestedLayerState | 客户端请求属性、externalTexture/bufferData、变化位 | LayerLifecycleManager合并事务 | Hierarchy/SnapshotBuilder | 不是最终屏幕坐标/可见区 |
| LayerHierarchy | parent/relative/mirror边与TraversalPath | HierarchyBuilder | 遍历和继承/排序 | 不是复制五份Layer对象的树 |
| LayerSnapshot | 派生几何、alpha、内容、圆角、input、全局顺序等 | SnapshotBuilder | LayerFE/CompositionEngine/RenderEngine | 不是可直接当客户端请求修改的状态 |
| Layer本体 | drawing/buffer info、帧统计、release/回调、FE集合 | SF/Layer方法 | latch和合成/回程收尾 | 不再是所有几何解释唯一来源，也未消失 |

`LayerFE` 按 TraversalPath 接收 snapshot；`OutputLayer` 按 output 承接 HWC slot、display frame、visible region、composition type 这些状态。所以五个化身讲的是身份/请求/拓扑/派生/资源本体；FE 和 output 是合成接口的视角，不应硬塞成五个实体之间的一对一链。

::: {.diagram caption="五化身与FE/output：请求派生合成，Layer本体并行维护资源"}
```mermaid
flowchart TB
  C[客户端SurfaceControl / Transaction] --> H[LayerHandle<br/>身份与Binder引用]
  C --> T[TransactionHandler<br/>token队列 / ready / barrier]
  T --> R[RequestedLayerState<br/>LayerLifecycleManager]
  R --> G[LayerHierarchyBuilder<br/>parent / relative / mirror图]
  G --> S[LayerSnapshotBuilder<br/>每TraversalPath派生快照]
  T --> L[统一Layer本体<br/>drawing state / latch / stats / release]
  H --> L
  S --> F[LayerFE<br/>mSnapshot接收move]
  L -->|按path缓存FE与资源回程| F
  F --> O[OutputLayer<br/>每output可见区与HWC状态]
  D[Display / Output能力与策略] --> O
  O --> E[RenderEngine CLIENT / HWC DEVICE与present]
```
:::

# 架构组成：十三个协作组件

| 编号 | 组件 | 职责 | 关键数据/入口 |
|---|---|---|---|
| 1 | WMS `WindowContainer`体系 | Task/Activity/窗口等组织与动画挂点 | children、SurfaceControl、SurfaceAnimator/leash |
| 2 | `WindowState` / Animator | 窗口可见性、surface创建/绘制状态 | relayout、finishDrawing、组织/内容SC |
| 3 | Java `SurfaceControl` / Builder/Transaction | 平台创建和属性事务门面 | nativeObject、Builder flags、setters/apply |
| 4 | native SurfaceComposerClient/SurfaceControl | Binder创建、handle/layerId、lazySurface | createSurface、getLayerStateHandle/getHandle/getParentingLayer |
| 5 | `Surface` / `BLASTBufferQueue` | buffer生产口与客户端事务翻译 | BufferItem、setBuffer、frame identity、release |
| 6 | `LayerHandle` | 句柄身份和最后引用销毁通知 | destructor→onHandleDestroyed |
| 7 | `TransactionHandler` | 事务按token排队、ready/屏障/时序 | QueuedTransactionState、NotReady、barrier TTL |
| 8 | Requested state / LifecycleManager | 请求合并、引用图和销毁判定 | merge、changes、handleAlive、parentId |
| 9 | Hierarchy / HierarchyBuilder | parent/relative/mirror遍历图与排序 | TraversalPath、Attached/Detached/Relative/Mirror |
| 10 | Snapshot / SnapshotBuilder | 从请求和父状态派生合成/input属性 | update、tryFastUpdate、globalZ、roundedCorner |
| 11 | 统一 `Layer` | buffer/state、latch、统计和旧资源收尾 | setBuffer、gatherBufferInfo、latchBufferImpl、mBufferInfo |
| 12 | `LayerFE` | 路径合成接口和LayerSettings | mSnapshot、prepareClientComposition |
| 13 | CompositionEngine Output/OutputLayer | 每输出可见区、HWC buffer slot/策略与client target | writeStateToHWC、CLIENT/DEVICE、RenderEngine/HWC |

## 类型flags：四case同一Layer类，不等于四套旧子类

SF 创建 Layer 时仍然识别 `eFXSurfaceMask` 下的四种类型。其中 BufferQueue、BufferState、Container 三个 case 先加 `eNoColorFill`，再 fallthrough 到 Effect 的创建逻辑，最终由 Factory 创建统一的 Layer。这些名称只是保留了兼容语义，不能证明 SF 内部还在为每个窗口建旧式 BufferQueueLayer 消费队列。

| type flag | 初始用途 | 默认填色行为 | 当前本体 |
|---|---|---|---|
| eFXSurfaceBufferQueue | 兼容buffer内容类型 | 加eNoColorFill | 统一Layer |
| eFXSurfaceBufferState | 事务提交buffer内容 | 加eNoColorFill | 统一Layer |
| eFXSurfaceContainer | 组织子层 | 加eNoColorFill | 统一Layer |
| eFXSurfaceEffect | 颜色/效果 | 允许相应颜色/效果状态 | 统一Layer |

原文节选：

```cpp
switch (args.flags & ISurfaceComposerClient::eFXSurfaceMask) {
    case ISurfaceComposerClient::eFXSurfaceBufferQueue:
    case ISurfaceComposerClient::eFXSurfaceContainer:
    case ISurfaceComposerClient::eFXSurfaceBufferState:
        args.flags |= ISurfaceComposerClient::eNoColorFill;
        [[fallthrough]];
    case ISurfaceComposerClient::eFXSurfaceEffect: {
        result = createLayer(args, &outResult.handle, &layer);
```

摘录只到共享的创建入口为止；后续的错误处理、pending buffer counter 和 addClientLayer 另有逻辑。`DefaultFactory.createLayer` 当前返回 `sp<Layer>::make(args)`，不是按 type 建四个不同子类。

hidden、opaque、secure、cursor 这些 flags 也会影响请求/合成策略，不能和 type mask 混为一谈。secure 和 protected 也不是一回事：前者涉及捕获/显示策略，后者来自 buffer usage 和受保护内容能力，见圆角保护分支。

<span id="流程-1layer-的创建与销毁"></span>

# 流程 1：layer的创建与销毁

## 创建：一次返回身份，下一次commit进入场景

客户端先有 parent SC 和创建配置；Builder/build 进入 native client 的 createSurface。SF 解析 LayerCreationArgs，按 type flags 走统一创建：建出 Layer 本体并拿到一次性 handle；addClientLayer 把这个 Layer 和它的 RequestedLayerState 放进待处理集合。返回结果带 handle、layerId 和 transform hint，客户端把它们封装成 SurfaceControl。

要记住：build 成功只是拿到了可操作的身份，不代表 SF 已经在哪个输出上显示了像素。下一轮 updateLayerSnapshots 才把新请求加进 lifecycle/hierarchy/snapshot；纯 container 可能永远不画自身内容，buffer 层则还要等生产者提交第一帧。

| 步骤 | 方法/对象 | 创建或改变什么 | 排序依赖/尚未保证 |
|---|---|---|---|
| 1 | `SurfaceControl.Builder.build` | 类型/parent/name等传到native | parent合法、权限与flags先检查 |
| 2 | `SurfaceComposerClient.createSurface` | binder请求LayerCreationArgs | 不直接创建客户端像素队列的所有变体 |
| 3 | `SurfaceFlinger.createLayer` | type四case进入统一Layer | 默认颜色和flags先确定 |
| 4 | `Layer.getHandle` | 建LayerHandle并标记handleAlive | 仅允许创建一次handle，不是每次客户端访问都new |
| 5 | `addClientLayer` | 新Layer与Requested state入队 | 场景更新后再加入可遍历路径 |
| 6 | CreateSurfaceResult→SC | handle/layerId/transform hint返回 | 有身份不等于有buffer/可见 |
| 7 | `updateLayerSnapshots` | Lifecycle→Hierarchy→Snapshot | 依parent/root权限和可达关系决定入屏 |
| 8 | buffer/effect提交与合成 | 产生实际内容 | GPU/present仍异步 |

## 四种销毁情形：release与remove不要互相替代

| 情形 | handleAlive/parent | 前端结论 | 常见表现 |
|---|---|---|---|
| A：release一个本地副本，其他副本还在 | handle仍活 | 不销毁 | 画面可以继续显示 |
| B：最后handle没了，但实际父仍挂着 | handle死、parent有效 | 暂不满足canBeDestroyed | 层可继续存在/可达，需后续解链 |
| C：仍有handle，reparent(null)摘离 | handle活、parent未分配 | 存在但通常offscreen | 客户端可再挂到合法新父 |
| D：最后handle没了且无实际父 | handle死、parent未分配 | 允许销毁，清parent/relative/mirror链接 | 前端/本体删除；资源引用/fence继续各自收尾 |

`Transaction.remove` 在平台语义上做的是场景移除/摘离；`SurfaceControl.release` 丢的是本地引用。两者不是一个概念。另外，普通 `reparent(null)` 之后 `canBeRoot` 可能已被清掉，这一层不会自动变成可显示的根；新建可根的层还要受创建权限/参数限制。

原文判定：

```cpp
bool RequestedLayerState::canBeDestroyed() const {
    return !handleAlive && parentId == UNASSIGNED_LAYER_ID;
}
```

注意这里检查的是**实际 parentId**。relativeParent、mirror link 不算这个条件里的保活父。父层销毁时会 unlink 关联，实际子层的 parent 被清掉之后，再检查它自己的 handle：没有 handle 的子层可以被递归加进销毁集合；有 handle 的子层则身份还在，只是不再沿旧父路径显示。

::: {.diagram caption="创建与销毁：build返回身份，handle与父关系共同决定销毁"}
```mermaid
sequenceDiagram
  participant C as 客户端SC
  participant F as SurfaceFlinger
  participant L as Layer + Handle
  participant R as Lifecycle / Hierarchy / Snapshot
  C->>F: Builder→createSurface(parent,flags)
  F->>L: 统一createLayer + getHandle
  F->>R: addClientLayer / 新Requested state入队
  F-->>C: handle + layerId + transformHint
  F->>R: 下一commit更新层级/快照
  Note over C,R: 有身份不等于有内容/可见/present
  C->>C: release或进程死亡
  L->>F: 最后handle析构→onHandleDestroyed
  F->>R: handleAlive=false
  alt 实际parent仍存在
    R->>R: 保留层，等待后续解链
  else 无实际parent
    R->>R: 标Destroyed，解parent/relative/mirror
    F->>L: 移除本体/相关快照
    Note over L,R: 在途buffer按引用与release fence收尾
  end
```
:::

## 存在、可达、可见、下屏、释放和销毁

| 状态/操作 | 场景身份 | 输出像素 | buffer资源 | 要等谁 |
|---|---|---|---|---|
| 创建但没第一帧 | 已有 | 可无内容 | 未必已分配内容buffer | 生产者第一帧和同步 |
| hide | 仍存在，关系保留 | 隐藏 | 不必立即释放全部buffer | 后续状态与消费收尾 |
| alpha=0 | 仍存在 | 通常透明不可见 | 可能仍持内容 | 不等于销毁 |
| 完全遮挡/visible region空 | 可达且存在 | 本输出不贡献像素 | 可保留内容用于再显示 | output可见性计算 |
| offscreen/unreachable | handle可能仍活 | 无该onscreen路径 | 有引用资源可保留 | reparent/销毁/引用收尾 |
| remove/reparent(null) | 身份不一定删 | 摘离通常下屏 | 旧buffer可能在途 | commit+present/release |
| release SC副本 | 降本地引用 | 未必改变显示 | 不能无视其他引用 | 最后handle与实际父关系 |
| canBeDestroyed | 允许前端身份销毁 | 不再有正常场景路径 | 外部texture/fence可能仍持旧资源 | 资源最后引用与消费者release |
| release fence signal | 不决定Layer身份 | 不证明曾可见 | 相应buffer可安全复用 | 正确buffer身份/同步fd |

**「下屏之后 dump 里还能看到」不自动等于泄漏。** 应该查 handle、实际父、offscreen 路径、在途事务和资源引用，再看它是不是长期不收敛。反过来，新身份长时间累计，也不能只用「在等 fence」来搪塞；身份和像素资源要分开口径看。

<span id="流程-2一个窗口的-layer-栈"></span>

<span id="流程-2一个-app-窗口的-layer-栈wms-层级的常见映射"></span>

# 流程 2：一个窗口的layer栈为什么没有固定层数

## 六个计数原则

1. **WMS祖先共享**：DisplayArea、Task、Activity等有组织SC，但不能给每个子窗口重复算一份私有祖先。
2. **窗口阶段不同**：WindowState可以尚未建surface或已销毁内容；组织SC与内容BLAST的创建时机不是一个固定初始化包。
3. **组织层与内容层用途不同**：WMS/Shell常在组织/leash上动画，appBBQ把buffer送内容SC，不能只按名字把两者当同一个。
4. **可选子树改变数量**：VRI bounds、SurfaceView container+BLAST+background、嵌入Surface、效果层都按实际用途创建。
5. **leash和镜像临时改变关系/实例**：动画leash可插入父链，mirror按TraversalPath增加快照/FE，不等于复制原身份/像素。
6. **output是另一计数口径**：一个FE可对应多个OutputLayer；HWC还可能把多个CLIENT层合成一个client target，不能把output实例数叫窗口Layer数。

::: {.diagram caption="可变窗口层级：共享祖先、组织/内容、可选SurfaceView与leash"}
```mermaid
flowchart TB
  D[DisplayContent / DisplayArea共享祖先] --> T[TaskDisplayArea / Task / TaskFragment<br/>实际嵌套由配置决定]
  D --> X[其他应用 / IME / overlay分支]
  T --> A[ActivityRecord组织层]
  A --> W[WindowState组织SC]
  W --> C[窗口内容BLAST SC<br/>VRI BBQ直接提交]
  C --> B[可选VRI bounds layer]
  B --> SV[SurfaceView container]
  SV --> SB[SurfaceView BLAST内容]
  SV --> BG[SurfaceView背景color]
  C --> EMB[可选嵌入Surface / 效果子树]
  LE[动画或转场leash<br/>临时插入/重挂] -.-> W
  C -.-> M[镜像path<br/>独立快照/FE但复用请求内容]
```
:::

这是一张组织关系示意，不承诺每个窗口都按这张图拥有所有节点。不同display policy、嵌入/TaskFragment和系统UI层次会变化。即使常见有组织层和内容层，也不应写成「每窗口固定两层/最少N层」。

## native lazy BBQ与VRI direct BBQ：同叫SurfaceControl却不是一条创建路径

native `SurfaceControl.getSurface` 在没有 mSurfaceData 时会调 `generateSurfaceLocked`。这个方法先创建一个 `[BBQ] name` 子 SC，再创建 BBQ 绑定到这个子层，最后返回 BBQ 的生产 Surface。这是 native 兼容门面为了给原控制身份补一个生产口而追加的子层。

VRI 的 `updateBlastSurfaceIfNeeded` 走的是另一条路：直接创建 BBQ，update WMS 交付的现有 mSurfaceControl，再 `createSurfaceWithHandle` 并 transfer 到 mSurface。SurfaceView 也有自己显式的 container/BLAST/background 构造。所以不能从 native lazy 路径推出「每个 Java 窗口都自动多一个 `[BBQ]` 子层」。

| 路径 | 首先已有谁 | 谁创建buffer目标层 | BBQ绑定谁 | 能否推广为所有窗口 |
|---|---|---|---|---|
| native SC.getSurface lazy | 原SC控制身份 | generateSurfaceLocked追加mBbqChild | `[BBQ]`子层 | 不能 |
| VRI direct | WMS返回的内容SC | WMS窗口内容生命周期 | 现有mSurfaceControl | 不能推自动额外子层 |
| SurfaceView | 宿主VRI与bounds | SV显式container/BLAST/background | mBlastSurfaceControl | 不等于普通View都建三层 |
| 显式Transaction.setBuffer | 合法内容SC/GraphicBuffer | 调用方早已建SC | 没有必需客户端BQ | SC不是「必带BQ」的同义词 |

native lazy构造的原文节选：

```cpp
mBbqChild = mClient->createSurface(String8::format("[BBQ] %s", mName.c_str()), 0, 0, mFormat,
                                   flags, mHandle, {}, &ignore);
mBbq = sp<BLASTBufferQueue>::make("[BBQ] " + mName, /* updateDestinationFrame */ true);
mBbq->update(mBbqChild, mWidth, mHeight, mFormat);
```

## reparent时两个accessor为何不能混

native SC 的 `getLayerStateHandle()` 返回原来的 mHandle，TransactionState 用它索引「本次要修改哪个控制身份」。`getParentingLayer()` 在 lazyBBQ 子层存在时可以返回 mBbqChild，回答的是「别人新挂到这个 SC 下面时，实际挂到哪个对象」。`getHandle()` 则在 mBbqChild 存在时返回内容子层的 handle，供某些内容/回调接口使用。

| accessor | 回答的问题 | lazyBBQ存在时 |
|---|---|---|
| getLayerStateHandle | 事务状态的身份key是谁 | 原mHandle |
| getParentingLayer | 新子层应接到哪个实际parent对象 | mBbqChild |
| getHandle | 某些内容/句柄接口使用的有效handle | 可转到mBbqChild的handle |

`layer_state_t.updateParentLayer`原文：

```cpp
void layer_state_t::updateParentLayer(const sp<SurfaceControl>& newParent) {
    what |= layer_state_t::eReparent;
    mNotDefCmpState.parentSurfaceControlForChild =
            newParent ? newParent->getParentingLayer() : nullptr;
}
```

所以一次 `reparent(sc, newParent)` 要同时回答两件事：被操作者的原控制身份是谁、新父实际挂到哪一层。两者不同不代表随机重挂或者两个 window 混了，而是 native 兼容门面的明确语义。对没有 mBbqChild 的 VRI direct 路径，不应凭空套用这层差异。

<span id="流程-3buffer-进入-layer"></span>

<span id="流程-3buffer-进入-layer内容槽的双落点"></span>

# 流程 3：buffer进入Layer——双落点与真实执行序

## 同一个ExternalTexture，两套职责，没有两份像素

BBQ 把 BufferItem 转成 Transaction.setBuffer；事务经 binder 排队，ready 之后进入 SF 主线程。本轮 `updateLayerSnapshots` 先让 LayerLifecycleManager.applyTransactions 合并请求，此时 RequestedLayerState 持有 externalTexture/bufferData；接着更新 Hierarchy 和 Snapshot。随后，同一批事务由 `applyTransactionsLocked` 处理 Layer 本体的 setBuffer，再 latch/gather 到 mBufferInfo。

这两个落点分别是**前端请求/合成推导**和**本体buffer/统计/release收尾**。它们共享同一个 ExternalTexture/GraphicBuffer 引用：没有重新 copy 像素，不是两个独立的 BQ consumer，也不是「本体 setBuffer 永远先于前端 merge」。

| 步骤 | 当前执行入口 | 改什么 | 为什么按这个顺序 |
|---|---|---|---|
| 1 | BBQ acquireNextBufferLocked | BufferItem→BufferData/setBuffer事务 | 把生产buffer和状态先组成完整请求 |
| 2 | TransactionHandler ready flush | 解析/选择可提交事务与ExternalTexture | 先满足token/时序/acquire/屏障条件 |
| 3 | LifecycleManager.applyTransactions | RequestedLayerState.merge，externalTexture/bufferData等 | 前端先看到新请求，才能派生本帧几何 |
| 4 | HierarchyBuilder.update | parent/relative/mirror图更新 | 新父/排序必须先于快照继承 |
| 5 | SnapshotBuilder.update | merge并推导geometry/alpha/crop/radii/outputfilter等 | 基于请求+路径形成合成状态 |
| 6 | applyTransactionsLocked / Layer.setBuffer | drawing buffer、previousBuffer、acquireFence、frameNumber | 维护buffer资源和回调；可利用已派生反馈如corner radii |
| 7 | Layer.latchBufferImpl / gatherBufferInfo | 选当前消费buffer并写mBufferInfo，记录旧release identity | 统计/消费资源与前端结果对应 |
| 8 | addLayerSnapshotsToCompositionArgs | 按path取得FE，move snapshot到mSnapshot | 合成接口拿稳定派生状态 |
| 9 | OutputLayer/RenderEngine/HWC | 可见区/slot/CLIENT或DEVICE，present | 最终显示能力在每输出决定 |
| 10 | stats/release回程 | 当前帧统计、旧buffer释放 | 资源不能靠setBuffer时立即回收 |

::: {.diagram caption="buffer双落点的真实顺序：前端派生在前，本体latch与回收在后"}
```mermaid
sequenceDiagram
  participant B as 客户端BBQ
  participant T as SF TransactionHandler
  participant R as Requested / Lifecycle
  participant S as Hierarchy / Snapshot
  participant L as 统一Layer
  participant O as LayerFE / OutputLayer
  B->>T: setBuffer + fence + frameNumber + geometry
  T->>T: token / ready / barrier检查
  T->>R: applyTransactions→merge
  R->>R: externalTexture / bufferData更新
  R->>S: hierarchy update→snapshot update
  T->>L: applyTransactionsLocked→setBuffer
  L->>L: drawing state / previous / fence / frame
  L->>L: latchBufferImpl→gatherBufferInfo
  S->>O: snapshot按path move到FE
  O->>O: 每output状态 / HWC slot / CLIENT
  O-->>L: 合成与release信息收尾
  L-->>B: stats / 旧buffer release fence
  Note over R,L: 共享ExternalTexture/GraphicBuffer，不是两份像素
```
:::

## 本体setBuffer与gatherBufferInfo：为什么留previous

Layer.setBuffer 把新的 external texture 移进 drawing state，把旧的 drawing buffer 保留成 previous，同时记录 producer/frame 和 acquire 同步。后续 gatherBufferInfo 把当前 drawing state 转到 mBufferInfo，并保存上一个消费 buffer 的 release callback 身份和端点。

原文节选：

```cpp
mDrawingState.releaseBufferListener = bufferData.releaseBufferListener;
mDrawingState.previousBuffer = std::move(mDrawingState.buffer);
mDrawingState.buffer = std::move(buffer);
mDrawingState.acquireFence = bufferData.flags.test(BufferData::BufferDataChange::fenceChanged)
        ? bufferData.acquireFence
        : Fence::NO_FENCE;
```

保留旧状态是为了向正确的生产者回收正确的 buffer，不是让每个 Layer 永久留两份像素副本。一个 buffer 可能被重复提交，也可能仍被多个输出消费；判断 release 必须结合 ID/frame/producer 和同步信息，不能只因为新 buffer 到了就释放旧 GraphicBuffer。

## 快照移给FE，不是直接把requested送HWC

`Layer.getCompositionEngineLayerFE(path)` 按 TraversalPath 查缓存，不存在才新建 FE。`SurfaceFlinger.addLayerSnapshotsToCompositionArgs` 过滤出有效绘制/输出路径后，把 unique_ptr 的 snapshot 移交给 FE。OutputLayer 基于 FE 和当前 output 的能力形成输出相关状态，再写给 HWC/RenderEngine。

同一个 Layer 可以有多个 mirror path，所以 FE 不一定只有一个。一个 FE 又可以在多个输出上创建 OutputLayer；而 HWC 的 slot/visible region/display frame 是每输出的值，不能放进全局 requested 当成各显示共用。

# 流程 4：多输出合成与旧buffer回收

## 一身份可以多路径、多输出，但不是多份像素

LayerHierarchy 用图来表示 mirror，重复利用同一个 RequestedLayerState。不同 TraversalPath 可以有不同的父变换、crop、可见性和输出过滤；SnapshotBuilder 为它们分别派生快照。Layer 按 path 取得 FE，每个显示 Output 再针对 FE 生成 OutputLayer。buffer 引用可以相同，输出几何和 HWC 能力却可以不同。

::: {.diagram caption="同一内容多路径、多output：请求共享，快照和输出状态分离"}
```mermaid
flowchart TB
  B[一份GraphicBuffer / ExternalTexture] --> R[一个RequestedLayerState身份]
  R --> P1[原始TraversalPath snapshot]
  R --> P2[镜像TraversalPath snapshot]
  P1 --> F1[LayerFE原路径]
  P2 --> F2[LayerFE镜像路径]
  F1 --> O1[主屏OutputLayer<br/>可见区 / HWC slot / type]
  F1 --> O2[另一输出OutputLayer<br/>独立frame / 能力]
  F2 --> O3[投屏或分区OutputLayer]
  O1 --> D1[DEVICE或CLIENT]
  O2 --> D2[DEVICE或CLIENT]
  O3 --> D3[CLIENT target或设备合成]
  D1 --> REL[合成/消费结果汇总<br/>旧buffer release fence]
  D2 --> REL
  D3 --> REL
  REL --> Q[生产者BQ安全复用]
```
:::

这张图只展示可能的关系，不表示每个 FE 都会无条件出现在全部 display 上。output filter/layerStack、secure/protected 策略和可见性都会筛选路径。多个 CLIENT 层可以画进同一个 client target；所以 HWC 层数、snapshot 数、Layer 身份数、GraphicBuffer 数是各不相同的数。

| 计数口径 | 一个对象能变成几个 | 不能推导什么 |
|---|---|---|
| Layer身份 | 稳定源身份与新增mirror控制身份 | 不等于像素复制次数 |
| Requested state | 同源内容按关系共享 | 不等于每output一份客户端请求 |
| snapshot/path | mirror/父路径可派生多个 | 不等于都上屏 |
| LayerFE | 按TraversalPath缓存 | 不等于每WindowState永远一个 |
| OutputLayer | 每output针对FE的实例 | 不等于独立buffer分配 |
| HWC layer/client target | 设备层或多CLIENT汇总 | 不等于应用Layer数量 |
| GraphicBuffer | 内容可被多处引用 | 不能只按Layer数估像素内存 |

## CLIENT与DEVICE边界

OutputLayer 把 geometry、buffer slot/fence、blend、dataspace、composition type 等送给 HWC；某些内容/效果会强制 CLIENT，HWC validate 还可以调整支持的类型。RenderEngine 负责 CLIENT 层的 GPU 合成，最终的 client target 仍由 HWC present。注意：CLIENT 不是软件 Canvas，DEVICE 也不代表 app 没用 GPU 生产。

圆角是典型例子。`OutputLayer.isClientCompositionForced` 检查 forceClientComposition 以及非 peek-through 的 hasRoundedCorners。当前 hasRoundedCorners 还能根据「非空 clientDrawn 等于 requested」保持为真，所以应用自画圆角后把 radii 清零，只是免掉 SF 重复画圆角，并不保证得到 DEVICE。这条边界加上「每个 OutputLayer 能力不同」，共同解释了为什么同一内容在不同输出可以有不同合成结果。

## 回收：新buffer进入，不是旧buffer立即自由

生产者的 acquire fence 说明新 buffer 写完后可读；合成器/显示消费者的 release fence 说明指定的旧 buffer 不再被访问。Layer 保留 previous 的 release callback ID 和 endpoint，把资源收尾送到对应的 BBQ/生产者。多个输出读同一个 buffer 时，必须等相关消费者都结束，不能拿主屏的完成时刻当全局可复用时刻。

| 阶段/同步 | 所属buffer | 表示什么 | 不表示什么 |
|---|---|---|---|
| setBuffer | 新buffer | 新内容请求进状态 | 旧buffer不再被读 |
| acquire fence | 新buffer | 生产GPU完成，消费可读 | 已present |
| latch | 当前帧内容 | 本轮接受/选择该内容 | 每个输出都显示 |
| displaypresent | 输出合成帧 | 显示阶段完成/时间反馈 | 所有内容buffer都可复用 |
| release callback ID | 指定旧buffer/frame | 告诉生产者是哪一项回收 | 当前新buffer的完成通知 |
| release fence | 旧buffer | 消费者结束后可安全复用 | 它曾经可见 |
| 最后texture引用 | 任意buffer资源 | 引用管理可释放包装/存储 | Layer身份的销毁条件 |

被 drop/replace、隐藏后不再使用的 buffer 也必须走回收。BBQ 还可能为了控制 EGL 延迟暂留部分已 release 的项。不能用「屏幕上没看见」解释为什么无需 release，也不能把 transactionCompleted 统一当成「释放当前 buffer」。完整客户端回程见 [08 RenderThread](08_RenderThread_一帧渲染.html)。

# z的三级含义与relative环

## WMS管理序、Layer局部z、快照globalZ

| 层次 | 数据/入口 | 作用域 | 易错点 |
|---|---|---|---|
| WMS组织序 | WindowContainer子序、assignChildLayers等 | WMS管理的Task/窗口关系 | 不是所有app/媒体私有SC的唯一排序真源 |
| Requested局部z/relative关系 | Transaction.setLayer/setRelativeLayer、z、relativeParentId | 兄弟/与父相对的局部遍历顺序 | 数值大不等于跨祖先永远置顶 |
| Snapshot全局展开序 | hierarchy遍历后globalZ | 本次可遍历path/合成列表 | 派生结果，不是业务应直接写入的属性 |

通常负 z 的子层画在父自身内容之前，非负 z 画在父之后；兄弟之间再按局部 z 和稳定顺序组织。一个 Task 子窗口的 z=100000 并不会天然越过另一个 Task 的整个祖先链——这正是层级组织的意义。要跨层级，得用正确的 relative 或 reparent/leash 设计，不能用一个巨大整数代替关系。

## relative Z改变排序关系，不等于普通reparent

`setRelativeLayer(sc, relativeTo, z)` 建立独立的 relativeParentId/isRelativeOf 关系。实际 parentId 仍然表达身份挂接和相关继承；relative 边主要服务于排序/可达这类图解释，不应直接当成「新父」去处理所有坐标和生命周期。几何要按实际父和 snapshot 路径核实，不能只根据 relativeTo 猜 transform。

| 操作/变化 | 当前请求变化 | 注意 |
|---|---|---|
| setRelativeLayer | 写相对关系和z，记录RelativeParent变化 | 相对目标失效或成环会影响排序 |
| setLayer绝对局部z | 可清已有relative关系 | 不是一直同时叠加两种排序 |
| reparent到null | 普通父摘离，相关旧relative状态可清 | handle仍活时不一定销毁 |
| reparent后parent等于relative parent | 提供关系变化提示 | 不意味着创建一份新像素 |
| 相对目标销毁 | 解relative link | 实际父保活条件独立 |

LayerHierarchy 检测到 relative 遍历成环时，会通过 `LayerLifecycleManager.fixRelativeZLoop` 修正无效的根关系。A 相对 B、B 再相对 A，不是合法的「互相置顶」请求；如果随后看到排序回退，应先查环，而不是靠每帧重复 setRelativeLayer 去维持错误拓扑。

## mirror、detached与当前厂商拓扑扩展

基础图的 Attached、Detached、Relative、Mirror、Detached_Mirror 用来区分实际挂接、排序挂接和镜像路径。mirror 重用 Requested state；TraversalPath 用源 id 和 mirror root path 区分实例，不会克隆一份会逐渐失去同步的请求。

当前车机代码里还存在 **Flattened**（z-order-only 子关系）和 **mirrorGroup** 路径分组逻辑。它们是本次已核实的厂商树扩展。本篇只想说明：拓扑已经不能再用「严格单父树」概括。不要把这些字段当成所有 Android 16 平台的共通 API，也不要由此推断任何历史 CL 的合入。

# Transaction.what属性六组

Transaction 的 setter 通常先拿到该 SC 的 layer_state_t，设置 what 位并写字段。merge 只应用有变化的项，apply 把这一批状态送给 SF；RequestedLayerState 再把细粒度的 what 转成 Content/Buffer/Geometry/Hierarchy/VisibleRegion 这些 Changes，决定快照要传播到哪些孩子/路径。

| 组 | 常见属性/what | 主要下游 | 易错理解 |
|---|---|---|---|
| 1. 身份与拓扑 | reparent、layerStack、layer/relative layer、mirror关系 | Lifecycle/Hierarchy/globalZ/outputfilter | 数值z不代替父关系；mirror不是像素copy |
| 2. 几何 | position、matrix、crop、destination、buffer transform、display inverse | Snapshot bounds、source/display frame、继承 | 本地坐标与屏幕坐标不能混 |
| 3. 内容与生产 | buffer、frameNumber、acquireFence、producer disconnect、sideband | externalTexture、本体latch/release | setBuffer不等于present，SC不必有BQ |
| 4. 颜色与混合 | alpha、color、background color、opaque、dataspace、color transform、HDR | opacity/visible region/blend/颜色处理 | opaque hint不替生产透明清屏 |
| 5. 效果 | cornerRadii/clientDrawn、shadow、background blur、blur regions | rounded/shadow/blur与CLIENT策略 | radii零不保证DEVICE；无普通buffer可有效果 |
| 6. 输入、权限和调度 | input/window info、secure/trusted、frame rate/category、desired present/frame timeline | input snapshot、capture策略、调度/统计 | 圆角不自动改touchable region；vote不强制Hz |

这是职责分组，不是完整的常量枚举表。车机 effectBuffer 等私有扩展还可以增加内容/效果字段，必须标注厂商范围。可见性、几何、input 这类变化常常需要传播到子快照；不要把「本层 setter 只改一个字段」误解成「SF 只更新一个对象」。

## 六种看似相似的变化，其实走不同路径

- alpha改变不重生产buffer，却可能改变子树有效alpha和混合/遮挡。
- position/matrix改变不复制像素，却要求旧/新可见区域损坏和snapshot几何更新。
- crop改变限制Layer范围，不自动生成圆角曲线或修改输入region。
- corner radius改变几何和自画匹配，可能引发CLIENT及反馈闭环。
- setBuffer主要是内容变化，但buffer尺寸/usage/dataspace变化还能影响几何/保护/不透明性。
- secure/帧率等策略改变不必有新像素，却影响capture/输出或调度。

# 无普通buffer的七种用例

`hasSomethingToDraw`检查的不是只有externalTexture，还包括sideband、shadow、background blur、blur regions和有效color。纯container可以没有自身内容，效果层则可让场景有视觉贡献。

| 用例 | 是否要普通buffer | 具体作用 | 限制/代价 |
|---|---|---|---|
| 1. 容器/Task/leash | 不要 | 组织子层，统一transform/alpha/crop | 自身不画，仍有状态/层级成本 |
| 2. 纯色背景层 | 不要 | color填色 | 要有效bounds和visible/alpha |
| 3. dim/scrim | 不要 | 颜色+alpha形成遮罩 | 增加混合/可见性工作，不能拿来代替内容buffer |
| 4. 阴影效果 | 不要求普通内容buffer作为唯一条件 | shadow相关几何/效果 | 有效几何与渲染支持仍是前提 |
| 5. 背景模糊 | 不要求自身内容buffer | 对下面场景做模糊 | 依赖后方内容与RenderEngine/开关，可能CLIENT |
| 6. 分区blurRegions | 不要求普通内容buffer | 区域化模糊请求 | 区域几何/采样和性能边界 |
| 7. sideband外部通路 | 没有普通GraphicBuffer提交 | 设备/外部流提供实际内容 | 「无普通buffer」不等于没有像素或资源 |

边框也可用多个窄color layer组合，但会增加节点，不存在「每个Layer天然有通用border字段」的推导。background color的派生效果层与业务显式color layer也要按实际创建口径区分。

原文说明内容判定：

```cpp
bool RequestedLayerState::hasSomethingToDraw() const {
    return externalTexture != nullptr || sidebandStream != nullptr || shadowRadius > 0.f ||
            backgroundBlurRadius > 0 || blurRegions.size() > 0 ||
            (color.r >= 0.0_hf && color.g >= 0.0_hf && color.b >= 0.0_hf);
}
```

它表达「有可绘内容/效果的条件」，不保证本输出最终有可见像素。父hidden、alpha0、bounds空、outputfilter不匹配、保护策略或遮挡都可使输出贡献为空。

# 事务ready、屏障与TTL

## token顺序和跨token依赖

TransactionHandler 按 apply token 维护 pending 队列；ready 检查可能受 desired present、buffer/acquire、屏障等条件影响。同一个 token 的队头还没 ready 时，后面的相关状态不能随意越过它；不同 token 可以各自推进，但要保证跨队列的顺序，就得有显式依赖。

BBQ 在同一个 VRI 的队列重建时保持稳定 apply token，为的是避免旧新队列用不同 token 无序提交。buffer frame barrier 用 producer/frame 身份等待前置 buffer；当前还支持 TransactionBarrier 的 WAIT/SIGNAL token。这两种 barrier 都不等于 GPU fence，也不能拿它们证明 displaypresent。

| 同步机制 | 等什么 | 解决哪类顺序 | 不是哪种等待 |
|---|---|---|---|
| 同apply token FIFO | 前方事务可提交 | 一个生产/控制序列的提交序 | GPU完成 |
| buffer frame barrier | 相应producer前置frame | 跨提交路径的buffer依赖 | Layer父子层级 |
| TransactionBarrier WAIT/SIGNAL | 特定barrier token signal | 跨apply token事务会合 | HWC present fence |
| acquire fence | 新buffer生产完成 | 消费像素安全 | 所有事务前后顺序 |
| release fence | 旧buffer消费结束 | 生产者安全复用 | 当前Layer身份销毁 |

## TTL是屏障过期，不是Layer寿命

当前 TransactionHandler 的 barrier TTL 默认 **5 秒**，并有 setter 可以调整。flush 会清理过期的 signal tokens；WAIT 事务按 postTime 算，超过 TTL 时可以被视为 ready，避免永远堵住队列。这是错误/等待的恢复语义，不是每帧预算，更不是「Layer 隐藏 5 秒就自动删除」。

如果一帧在等 barrier，而另一个 token 稍后 signal，flush 会重新评估依赖队列——不能只线性扫一遍就永久留下等待项。遇到 5 秒级的停顿，要检查哪个 token/transaction 在等谁、signal 是否过期或丢失，而不是说「GPU 卡住了」。

**Layer 的身份没有这里的固定 TTL。** 它的前端销毁条件仍然是 handle 已死且实际 parent 未分配。镜像 snapshot 的 unreachable 清理、FrameInfo ring 过期、GPU 缓存回收、TransactionBarrier TTL 是四个不同机制，不能统一解释成「资源超时删除」。

# tryFastUpdate、线程、性能与泄漏

## 内容快路径为什么重要

SnapshotBuilder.tryFastUpdate先看全局Changes：没有变化、无force/display change可直接复用。只有Content/Buffer等无需子层传播的变化时，更新对应requested的snapshot后可以快返回。Hierarchy、Geometry、visibility等需要走子图传播的变化则不能简单走同一路。

原文节选：

```cpp
if ((args.layerLifecycleManager.getGlobalChanges().get() &
     ~(RequestedLayerState::Changes::Content | RequestedLayerState::Changes::Buffer).get()) !=
    0) {
    // We have changes that require us to walk the hierarchy and update child layers.
    // No fast path for you.
    return false;
}
return true;
```

这不等于「buffer 更新永远不改变几何」——buffer 尺寸/usage 等可以产生额外的 Changes；也不等于「有 GPU 像素就不能走快路径」。快的是前端状态传播；GPU 画不画，仍由输出/dirty 决定。

镜像路径失去可达性时，可以删除对应的 clone snapshot；源 Layer 销毁也会删除相关快照。但普通 offscreen 身份还可能因为 handle 存活而留在管理集合里，所以不能凭「快照暂时不输出」就断定 Layer 泄漏或已销毁。

## 线程分工和创建/更新成本

| 阶段 | 所在位置 | 主要工作/代价 | 同步约束 |
|---|---|---|---|
| Builder/Transaction setter | 客户端调用线程 | 构造请求、写what/字段 | 合法SC/权限；多线程共享Transaction需正确管理 |
| binder入站/create | SF binder路径 | 解析身份、创建和排队 | 不把最终场景遍历放每个setter里 |
| commit与前端更新 | SF主线程 | Lifecycle/Hierarchy/Snapshot、buffer状态/latch | 稳定本轮请求与排序 |
| CompositionEngine输出 | 合成线程/输出阶段 | 可见区、HWC状态、CLIENT target | display能力、fence和快照稳定 |
| 统计/释放回程 | SF与客户端listener/BBQ | frame/SC身份匹配、旧buffer回收 | 不允许旧generation污染新目标 |
| 生产GPU | app RT或其他生产者 | GraphicBuffer写入 | acquire fence保护消费者 |
| 显示消费 | HWC/显示链路 | DEVICE/CLIENT target读取和present | release fence保护下一次生产 |

每新增一个 Layer，都要付出身份、请求、拓扑、快照和输出状态的管理成本；有 buffer 的还加上像素存储、队列和 fence；CLIENT 效果再加合成带宽。纯 container 虽然没有整屏像素，也不能当成完全免费；反过来，也不能用整屏 RGBA 尺寸乘上所有容器数量来估内存。

## 泄漏排查：分四个账本

| 账本 | 可疑症状 | 应看证据 | 不能只看 |
|---|---|---|---|
| 身份/handle | 每次打开生成新layerId，关闭后长期累计 | 客户端副本、Binder引用、handleAlive、实际parent | Layer名称数量 |
| 拓扑/path | mirror/leash遗留、relative环 | parent/relative/mirror链接、offscreen、TraversalPath | 单一树截图 |
| 事务/回调 | 队列长期不drain、等待barrier | apply token、frame barrier、WAIT/SIGNAL、TTL、callback持引用 | GPU占用率 |
| 像素/资源 | buffer/texture内存持续增、dequeue阻塞 | submitted/acquired、release fence、多output引用 | canBeDestroyed一个布尔值 |

销毁时，应把场景移除事务、客户端 release、生产 Surface disconnect、BBQ/监听清理、在途 buffer 的 release 当成一条收尾链来走。这里只规定判断方法，并不要求业务去随意强制 destroy 仍由 WMS/Shell 持有的 SC；错误释放会造成更难定位的句柄失效和转场黑帧。

## 性能边界与两种常见错误优化

第一种错误优化：给每个普通 View 建独立 SC，以为这样可以全走 overlay。它带来的是跨进程状态、多个队列和输出决策的成本，而且 HWC plane 数量有限。多数 View 仍应由 HWUI 合进一个窗口 buffer；独立 Surface 留给需要独立生产/嵌入/系统级组织的场景。

第二种：为了避免 CLIENT，把圆角/blur 字段随意清零。这可能破坏视觉和协商契约，而 hasRoundedCorners 或其他强制条件仍会让这层走 CLIENT。正确的做法是测量真实的输出策略和 client target 带宽，在明确需求和硬件能力下调整，不把一个状态值当万能性能开关。

# API与两个完整用法

## API速查

| API | 作用 | 注意点 |
|---|---|---|
| Builder.setContainerLayer | 创建组织层 | 无自身内容不代表无成本 |
| Builder.setColorLayer/setEffectLayer | 创建填色/效果语义层 | 有效bounds、alpha和显示关系仍必要 |
| Builder.setBLASTLayer | 创建事务buffer内容目标 | 不是自动把所有生产队列放SF |
| Transaction.setBuffer | 提交GraphicBuffer/fence/元数据 | 平台/native内容路径，不保证present |
| Transaction.setPosition/setMatrix/setCrop | 几何请求 | 本地/屏幕坐标、父变换和旧新damage |
| Transaction.setLayer/setRelativeLayer | 局部/相对排序 | 避免相对环，不用大z跨祖先 |
| Transaction.reparent | 改实际父关系 | native两个accessor语义、null后可offscreen |
| Transaction.show/hide/setAlpha | 可见/混合状态 | 不等于创建/销毁或立即资源回收 |
| Transaction.setCornerRadius | 圆角几何 | 四参flag、继承和CLIENT边界见06 |
| Transaction.setColor/setBackgroundBlurRadius | 无普通buffer效果 | 支持/开关和合成代价 |
| SurfaceControl.mirrorSurface | 建镜像控制关系 | 平台隐藏API，源身份/权限/输出策略需有效 |
| Transaction.remove | 场景移除请求 | 不代替所有客户端引用release |
| SurfaceControl.release | 放本地引用 | 不等于一调用就下屏/释放所有像素 |
| ScreenCapture相关capture | 当前捕获通路 | 不再依赖旧SurfaceControl.screenshot；权限/secure策略独立 |

## 用法一：无buffer的color scrim

以下为平台/系统代码示例，parent来自调用方合法拥有的场景：

```java
SurfaceControl createScrim(SurfaceControl parent, int width, int height) {
    SurfaceControl scrim = new SurfaceControl.Builder()
            .setName("PanelScrim")
            .setParent(parent)
            .setColorLayer()
            .build();
    try (SurfaceControl.Transaction tx = new SurfaceControl.Transaction()) {
        tx.setWindowCrop(scrim, width, height);
        tx.setColor(scrim, new float[]{0f, 0f, 0f});
        tx.setAlpha(scrim, 0.35f);
        tx.setLayer(scrim, 1);
        tx.show(scrim);
        tx.apply();
    }
    return scrim;
}
```

它没有生产整屏 GraphicBuffer，视觉由 color/alpha 和 bounds 形成。z=1 只在这个 parent 的范围内生效，不保证盖住系统里其他 Task/overlay；要和具体 layer 做相对排序，得建立正确的 relative 关系并避免成环。apply 返回也仍然不是 present 通知。

清理示例：

```java
void removeOwnedLayer(SurfaceControl layer) {
    if (layer == null) return;
    try (SurfaceControl.Transaction tx = new SurfaceControl.Transaction()) {
        tx.remove(layer).apply();
    }
    layer.release();
}
```

这里只清调用方拥有的层。其他副本或在途事务可能仍持引用，资源fence也不因本地release立即消失。

## 用法二：镜像到合法新父，不复制像素

```java
SurfaceControl attachMirror(SurfaceControl source, SurfaceControl targetParent) {
    SurfaceControl mirror = SurfaceControl.mirrorSurface(source);
    try (SurfaceControl.Transaction tx = new SurfaceControl.Transaction()) {
        tx.reparent(mirror, targetParent);
        tx.setPosition(mirror, 40f, 20f);
        tx.setMatrix(mirror, 0.5f, 0f, 0f, 0.5f);
        tx.setLayer(mirror, 2);
        tx.show(mirror);
        tx.apply();
    }
    return mirror;
}
```

这是平台隐藏 API 的示例。targetParent 和 source 必须处在合法的显示/权限/生命周期范围内。source 更新后，镜像靠共享请求内容和新的 snapshot 变化来跟着变，而不是业务每帧复制 buffer。镜像也不会给源身份自动增加普通 parent 的保活条件；source 的句柄/实际父关系销毁时，关联会被清理，不能把 mirror link 当成永久持有源的万能引用。

镜像的边界还受 layerStack、output filter、secure/protected/capture 策略影响；show 只是请求可见，不能保证任意安全内容可以跨输出。移除镜像时，可以按调用方所有权用前面的清理函数，不能顺手 release 并非自己拥有的源 SC。

# 适用场景与替代方案

| 场景 | 为什么适合 | 真实框架对象/入口 |
|---|---|---|
| Task/Activity整组动画 | 父SC/leash统一变换，内容buffer不重做 | WindowContainer/SurfaceAnimator |
| 普通窗口内容与WM组织分离 | app产buffer，WM管层级/可见性 | WindowState/VRI/BBQ |
| SurfaceView独立内容 | 媒体等生产者不进宿主HWUI画布 | SurfaceView.createBlastSurfaceControls |
| dim/blur系统效果 | 无普通buffer也可表达场景效果 | SC effect/color事务、Requested hasSomethingToDraw |
| mirror/投屏/分区 | 内容共享，路径/output几何分离 | SurfaceControl.mirrorSurface、Hierarchy TraversalPath |
| 系统兼容/PiP圆角 | 全局几何跟随事务和祖先 | AppCompatRoundedCorners、PipSurfaceTransactionHelper |

| 不适用目标 | 为什么 | 替代 |
|---|---|---|
| 大量普通按钮各自独立Layer | 节点/队列/输出成本超出收益 | View/Compose→HWUI窗口buffer |
| 修改View布局/输入语义 | SC只改场景几何/策略，不跑View语义 | View布局和WindowInfo inputregion |
| 导出已修改像素文件 | Layer效果不原地改输入buffer | 离屏RenderEngine/HWUI或内容生产编码链 |
| 保证overlay | type/radius不是硬件能力承诺 | 查OutputLayer/HWC validate与平台限制 |
| 判断应用窗口生死 | Layer身份和WindowState生命周期不同 | WMS/AMS窗口/Activity账本联合分析 |
| 任意业务线程直接抢WMS SC | 所有权/同步/转场易破坏 | 由合法WM/Shell/嵌入协议控制 |

<span id="常见坑"></span>

# 常见坑与排查

| 现象 | 常见错误解释 | 正确检查 |
|---|---|---|
| 大量空Layer | 每个都漏了一张整屏buffer | container/effect/sideband、类型与hasSomethingToDraw |
| release后还显示 | release API没生效 | 其他handle、实际parent、场景remove是否提交 |
| reparent(null)后找不到屏幕位置 | 自动成根/销毁 | canBeRoot、offscreen、handle是否活 |
| type名字BufferQueue | SF内部仍有旧BQ Layer子类 | 当前统一Layer、客户端BBQ和lazy/direct路径 |
| 同window出现多层 | 固定两层被多建了 | 共享祖先、bounds/SV/leash/mirror/输出口径 |
| setRelativeLayer后顺序回退 | SF随机排序 | 相对环/目标销毁/随后setLayer清关系 |
| buffer进入两处 | copy两份像素 | shared ExternalTexture和前端/资源职责 |
| 当前新buffer到来dequeue还阻塞 | setBuffer应释放旧buffer | 多output消费者、release fence、BBQacquired额度 |
| radii=0仍CLIENT | HWC异常 | 自画hasRoundedCorners/其他强制条件/validate |
| 透明角不对 | SC opaque=false应自动清屏 | Canvas opaque生产通道、damage与outline见06 |
| mirror不显示 | 没复制像素 | parent/outputfilter/source生命周期/权限和visible |
| 等了5秒才更新 | GPU必卡5秒 | TransactionBarrier TTL、token signal/ready |
| allDrawn但内容未见 | WMS应已present | buffer/fence/输出可见性与真实present |
| Layer销毁但内存没立即降 | 身份删除失败 | 外部texture引用、callback、GPU/显示fence |
| 截图旧API找不到 | 当前平台不能截图 | ScreenCapture通路与权限/secure策略 |

## 一条不跳阶段的排障路线

先用 WindowState 和 SC 身份确认是哪个组织/内容/镜像节点；查创建 flags 和真实 parent；查 Transaction.what、apply token 和 ready/barrier；查 Requested 变化与 Hierarchy 路径；查 Snapshot 的几何/alpha/opaque/radii/outputfilter；查 Layer 的 drawing state/mBufferInfo 和 frame/acquire；再查每个 OutputLayer 的可见区/type/HWC buffer；最后查 present/release 与客户端引用。每次换 SC/Surface/BBQ 都要重新核身份，不要用相同名字把旧帧新帧拼在一起。

# 苏格拉底提问

## 基础检验

**Q1 [L1]：Surface、SurfaceControl和Layer分别是什么？一个SC必须有buffer队列吗？**

<details>
<summary>参考思路</summary>

Surface是生产buffer的ANativeWindow门面，SC是客户端场景控制身份，Layer是SF身份/状态节点。container/color/effect或显式setBuffer路径不必有自己的BQ。nativeSC.getSurface可lazy创建BBQ子层，但VRI direct绑定现有SC，不能把一种门面路径推广为所有SC。

</details>

**Q2 [L2]：一个WindowState就是一个Layer，release后立刻下屏，成立吗？**

<details>
<summary>参考思路</summary>

都不成立。WindowState有不同surface阶段，祖先/组织/内容/SV/leash按用途变化，没有固定N层。release只减少本地引用，其他副本和实际parent可让身份继续存在；前端销毁条件是无handle且无实际parent，资源还需fence收尾。下屏是场景可见性/移除请求，不等本地变量生命周期。

</details>

## 进阶追问

**Q3 [L3]：删掉容器层，或删掉Layer本体，只保留snapshot可不可以？**

<details>
<summary>参考思路</summary>

删容器会丢整组变换/裁剪/leash挂点的表达，逐窗口重写增加协调成本；不是说同层alpha和setBuffer必冲突，它们本可合并，但组关系有独立价值。只留snapshot又会丢buffer前后状态、release callback身份、统计与资源收尾，前端派生合成不替代这些职责。替代设计必须重新实现，不是删除类就消除问题。

</details>

**Q4 [L4]：Layer没有buffer还能看见吗？有buffer又为何看不见？**

<details>
<summary>参考思路</summary>

color、dim、blur、shadow或sideband可没有普通buffer而有效果；纯container只组织子层。有buffer时parenthidden、alpha0、bounds空、outputfilter不匹配、遮挡或同步/fence未ready都可能无可见像素。hasSomethingToDraw、isVisible、输出visibleRegion和present是不同层判断。

</details>

**Q5 [L5]：View树和LayerHierarchy像在哪里，又不能互相替代在哪里？**

<details>
<summary>参考思路</summary>

都表达层级传播，但View树管布局、输入和录制语义，多数View汇入一张窗口buffer；Layer图管跨生产者的合成身份、parent/relative/mirror和output。LayerHierarchy是图，镜像按TraversalPath派生；View outline也不能直接裁独立Surface。两者通过VRI/SurfaceView连接，不是一棵树的Java/C++两个副本。

</details>

## 思想实验：Home旋转时身份、buffer和父关系各变不变

假设Home横竖切换或显示旋转。不要先回答「必须重建所有Layer」。分别问：WindowState/内容SC是否保留？只改transform hint/crop/matrix还是Surface producer也换？是否加转场leash或冻结旧内容？新大小buffer何时draw/finishDrawing？旧buffer被哪些output消费？mirror路径是否需要重算？

<details>
<summary>参考推演</summary>

若只是几何/transform改变，身份可不变、buffer可复用，Snapshot需更新几何/排序/可见区。若producer或内容SC重建，VRI/BBQ和统计generation要更换，新bufferAge历史失效。转场leash可能临时改变父关系但不能等同于复制像素；WMSallDrawn/同步会合先确保内容ready，显示present和旧release随后完成。Home名字相同不证明同SC，Layer数量暂增也不直接证明泄漏，应等收尾并核handle/parent/fence。

</details>

**Q6 [L6]：有人说「Layer就是buffer包装，直接交buffer给合成器更简单」。怎么反证？**

<details>
<summary>完整推理</summary>

先用无buffercontainer反例，稳定组织身份不是buffer能表达；再用每帧buffer更换但窗口策略不变，身份需要独立；第三用镜像和多output，一个输入内容可派生不同几何/合成状态；第四用release，像素资源消费时长与场景handle/parent寿命不同。直接buffer协议可以另行设计，但要附带所有这些稳定身份、拓扑、策略、派生和回收信息，最终仍在重建Layer的职责。

</details>

# 知识地图

> Layer是合成场景身份：SC提交请求，前端按拓扑派生快照，本体处理buffer与回程，FE/output把路径和显示能力分开。

1. **五样对象和五化身分清**：没有五份像素，统一Layer仍保留资源职责。
2. **层数和可见性分口径**：WindowState/SC/path/output/buffer不是固定一对一，无buffer也能有效果。
3. **生命周期和同步不混**：handle+实际parent决定身份销毁，barrier决定提交依赖，release fence决定像素复用。

延伸阅读：[08 RenderThread](08_RenderThread_一帧渲染.html)看生产、FrameInfo和双回程；[06 圆角](06_Android_setCornerRadius_圆角实现链路.html)看父子/自画/opaque；[WMS Task](07_Android_WMS_Task_管理机制.html)看组织层；[窗口对象映射](10_Android_窗口对象映射_ViewRootImpl_WindowState.html)和[reparent](13_Android_窗口与图层_reparent_场景与原理.html)看客户端门面与场景关系；[Transition总链路](../android-transition-end-to-end-guide.html)看leash和收尾。

# 源码路径参考

| 标准相对路径 | 关键符号/职责 |
|---|---|
| `frameworks/base/core/java/android/view/SurfaceControl.java` | Builder types、Transaction几何/效果/拓扑、mirrorSurface、release |
| `frameworks/base/core/java/android/view/ViewRootImpl.java` | direct BBQ、Surface transfer、draw同步和统计绑定 |
| `frameworks/base/core/java/android/view/SurfaceView.java` | container/BLAST/background显式子树 |
| `frameworks/base/services/core/java/com/android/server/wm/WindowContainer.java` | WMS组织与子层分配 |
| `frameworks/base/services/core/java/com/android/server/wm/WindowState.java` | 窗口surface/绘制/同步状态 |
| `frameworks/base/services/core/java/com/android/server/wm/WindowStateAnimator.java` | window内容surface管理 |
| `frameworks/base/services/core/java/com/android/server/wm/SurfaceAnimator.java` | leash/动画父关系 |
| `frameworks/native/libs/gui/SurfaceComposerClient.cpp` | createSurface、Transaction.setBuffer/reparent/apply |
| `frameworks/native/libs/gui/SurfaceControl.cpp` | lazy generateSurfaceLocked、三种handle/parenting accessor |
| `frameworks/native/libs/gui/Surface.cpp` | ANativeWindow/producer、queue和timestamp |
| `frameworks/native/libs/gui/BLASTBufferQueue.cpp` | 客户端buffer→事务、stats与release |
| `frameworks/native/libs/gui/TransactionState.cpp` | getLayerState使用getLayerStateHandle |
| `frameworks/native/libs/gui/LayerState.cpp` | what/merge、updateParentLayer、barrier元数据 |
| `frameworks/native/libs/gui/aidl/android/gui/ISurfaceComposerClient.aidl` | 创建类型与flags |
| `frameworks/native/services/surfaceflinger/SurfaceFlinger.cpp` | createLayer、updateLayerSnapshots、buffer双落点、快照移FE |
| `frameworks/native/services/surfaceflinger/SurfaceFlingerDefaultFactory.cpp` | 当前统一Layer/FE工厂 |
| `frameworks/native/services/surfaceflinger/Layer.h` | Layer状态/bufferInfo/FE集合 |
| `frameworks/native/services/surfaceflinger/Layer.cpp` | getHandle、setBuffer、latchBufferImpl、gatherBufferInfo、release统计 |
| `frameworks/native/services/surfaceflinger/FrontEnd/LayerHandle.cpp` | handle最后引用析构通知 |
| `frameworks/native/services/surfaceflinger/FrontEnd/TransactionHandler.cpp` | token/ready、WAIT/SIGNAL与TTL |
| `frameworks/native/services/surfaceflinger/FrontEnd/TransactionHandler.h` | barrier TTL默认与设置 |
| `frameworks/native/services/surfaceflinger/FrontEnd/RequestedLayerState.cpp` | merge、canBeDestroyed、hasSomethingToDraw、Changes |
| `frameworks/native/services/surfaceflinger/FrontEnd/LayerLifecycleManager.cpp` | add/merge、handle销毁、解链、fixRelativeZLoop |
| `frameworks/native/services/surfaceflinger/FrontEnd/LayerHierarchy.h` | Variants/TraversalPath、镜像图 |
| `frameworks/native/services/surfaceflinger/FrontEnd/LayerHierarchy.cpp` | 图遍历与relative环检测 |
| `frameworks/native/services/surfaceflinger/FrontEnd/LayerHierarchyBuilder.cpp` | parent/relative/mirror图更新 |
| `frameworks/native/services/surfaceflinger/FrontEnd/LayerSnapshotBuilder.cpp` | update、tryFastUpdate、几何/可见性/圆角/快照清理 |
| `frameworks/native/services/surfaceflinger/LayerFE.cpp` | mSnapshot和prepareClientComposition |
| `frameworks/native/services/surfaceflinger/CompositionEngine/src/Output.cpp` | 每输出可见区/合成组织 |
| `frameworks/native/services/surfaceflinger/CompositionEngine/src/OutputLayer.cpp` | HWC slot/state/type、CLIENT边界 |

## 变更记录

| 日期 | 版本 | 说明 |
|---|---|---|
| 2026-11-13 | v1.1 | 对照Android16统一Layer与前端机制 |
| 2026-11-23 | v1.2 | 文字整理版 |
| 2026-11-24 | v1.3 | 恢复十三组件、五化身、创建/销毁四case、可变窗口层级、native/VRI门面区别、真实buffer双落点、多output/回收、z/what/无buffer效果、fastpath/TTL及API/问答 |

