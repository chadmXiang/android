---
title: "08 - RenderThread 一帧：录制、同步、绘制与提交"
date: "2026-11-27"
summary: "Android 16 HWUI 一帧的完整链路：UI 线程把绘图录制进 staging，RenderThread 同步成正式树后按条件双放行并推进动画与 damage，GL/Vulkan 把结果提交给客户端 BLAST，FrameInfo 共 24 槽记录全程，统计与 release 走两条回程，最后覆盖 WMS 同步和性能排障。"
status: "评审中"
version: "v1.4"
author: "我"
---

**Transition 系列总入口**：[从应用启动到动画收尾的全链路导航](../android-transition-end-to-end-guide.html)。本篇负责窗口内容生产和提交；下游见[渲染实现](../android-rendering-pipeline.html)，身份/合成图层见 [09 Layer](09_Android_Layer_概念.html)，圆角和透明清屏见 [06 圆角](06_Android_setCornerRadius_圆角实现链路.html)。

::: {.callout .info}
**源码基线：Android 16。** 正文用标准相对路径和符号定位。`hwui/`指`frameworks/base/libs/hwui/`，`gui/`指`frameworks/native/libs/gui/`。旧版本线程、GL renderer和DispSync命名不能直接套到当前Skia/AChoreographer路径。本文是详细机制重建，不宣称逐字恢复旧稿。
:::

# 一句话定义

RenderThread是**应用进程内共享的专职HWUI渲染线程**，负责把已经录制并同步的RenderNode正式状态交给Skia/GPU，画到窗口buffer，再经ANativeWindow和客户端BLAST提交。一个进程可以有多个CanvasContext/窗口共享这条线程，并不是每个View或每个Activity新建一个RenderThread。

它不负责重新运行View的measure/layout/onDraw语义。普通UI线程的`View.draw`在硬件加速录制阶段写绘图指令；RT的`CanvasContext.draw`消费已同步指令并发GPU工作。「两边都叫draw」不表示两边重复执行同一个View树。

# 为什么需要独立渲染线程

一个窗口每帧既要处理输入和布局，又要向图形驱动发命令。让UI线程承担全部工作，会把输入响应绑到驱动、纹理上传、buffer队列和下游显示的抖动上。让RT任意时刻直接读正在修改的View树，又会造成状态竞态。因此需要一个明确交接边界：UI写staging，RT同步到正式态，再尽可能让UI和RT重叠执行。

| 不采用当前设计 | 直接代价 | 当前解决方式 |
|---|---|---|
| UI每帧直接做所有GPU提交 | 输入/布局容易被驱动和dequeue拖住 | 常驻RT承担图形提交，但同步阶段仍可能遇到背压 |
| RT直接读可变View树 | layout、属性、display list更新竞态 | RenderNode staging/正式态和同步握手 |
| 每帧全量重新录制所有View | 静态内容也重复CPU工作 | display list缓存，dirty节点才重录 |
| 每窗口新建完整GPU线程/context | 线程、context和缓存资源膨胀 | 进程RT共享，CanvasContext区分目标 |
| 纯渲染属性动画都依赖UI | 主线程卡顿传导到可独立推进的动画 | RT-only帧复用正式树推进动画 |
| buffer和几何走不相关队列 | resize/转场出现新状态配旧内容 | BLAST把buffer和相关状态放到事务会合点 |

<span id="六个事实"></span>

## 七个基本事实

1. **两段两线程**：硬件加速UI录制通常不直接执行本帧GPU像素绘制；RT消费正式display list。软件Canvas/其他生产者不必走这条路径。
2. **一次握手不等于整帧完成**：`syncAndDrawFrame`返回握手状态；有条件提前放行，也有延迟放行，都不是默认displaypresent等待。
3. **staging/正式态是对象状态边界**：UI可修改待同步状态，RT同步之后才能稳定消费；不是两个窗口buffer或两份整屏像素。
4. **两条帧驱动要仲裁**：UI Choreographer与RT AChoreographer都能触发工作，RT-only延后到本帧预算约1/4处，避免无谓抢画。
5. **damage分两层历史**：树内DamageAccumulator回答本帧变哪，bufferAge历史回答这张复用buffer缺哪些旧变化。
6. **BLAST是内容到事务的桥**：producer/consumer都在客户端侧，queueBuffer不表示SF已present；BLAST把BufferItem和几何/帧身份打包提交。
7. **帧有身份与多种时间**：UI输入13槽帧信息，native完整24槽。提交、GPU完成、displaypresent和旧bufferrelease是不同里程碑。

## 从零重建：先隔离状态，再隔离等待

第一步，View 的语义留在 UI 线程，每个绘制节点缓存自己的 display list 和属性。第二步，给缓存分 staging/正式两侧，把「RT 什么时候可以读」变成一次明确的同步操作，而不是让两个线程一起锁住整个 View 树。第三步，把绘制目标放进 CanvasContext，多个窗口复用进程 RenderThread 的设备、context 和缓存。

第四步是设计条件放行：如果 mutable image 能固定（pin）在 GPU 缓存里，说明 RT 手上的输入足够稳定，就放 UI 去录下一帧；固定失败时，放行推迟到本次 RT 消费收尾，避免 UI 改输入导致 RT 读到错误状态。第五步，让 RT 能独立推进不需要 UI 重录的动画；但它必须和 UI 帧按 vsync 仲裁，否则同一个脉冲可能重复画两帧。

第六步，使用客户端 BLAST，把 buffer 和相关几何、frame timeline 及同步事务合并提交。最后，把统计回程和资源回收分开：知道本帧 GPU 何时完成，不等于知道屏幕何时 present，也不等于上一张 buffer 已经可以安全复用。

# 费曼讲解：编排台、印制台与展厅

UI线程像编辑台，把标题、位置、颜色和绘图步骤写成一份待印稿；RenderThread像印制台，拿到已确认稿后发给印刷设备；BLAST像装订员，把照片与这一页的摆放说明合成一包；SF/HWC像展厅，决定这包内容如何与其他窗口一起展出。

UI提前放行不是「照片已经挂上墙」，而是印制台已经接管这份稿，编辑台可开始下一份。RT-only动画像只改已确认稿的摆放/透明属性，不需要重新采访和编辑文字。bufferAge像拿到一张几轮前用过的底纸，必须补齐这几轮漏掉的改动，而不是只改当前的新段落。

::: {.callout .warn}
**类比局限**：RenderNode正式/staging不是两张整屏照片；GPU执行和buffer队列是异步的，仍可能让同步阶段dequeue阻塞。SF可以丢弃、替换或隐藏已提交内容，回收通知也可能对应从未可见的buffer。WAL/日志类比只能解释先记录后应用，不能把RenderNode同步说成磁盘持久化事务。
:::

## 三个理解难点

- **同名draw**：UI录制和RT绘制不是同一次像素工作，要看Canvas类型和调用线程。
- **同名fence**：`waitOnFences`里的future、RenderProxy队列屏障、buffer acquire fence、displaypresent fence都不是同一种等待。
- **同名完成**：FrameCompleted是HWUI统计定义，FrameCommitCallback是生产提交阶段，displaypresent和bufferrelease还有自己的条件。

<span id="一帧全景"></span>

<span id="一帧全景谁在哪个线程进程干什么"></span>

# 一帧全景：十九个组件

| 编号 | 组件 | 已有对象/数据 | 关键职责与交接 |
|---|---|---|---|
| 1 | Java `Choreographer` | vsync/frame timeline、五档回调队列 | 按input→animation→insets animation→traversal→commit调度UI帧 |
| 2 | `ViewRootImpl` | View树、窗口Surface/SC、BBQ、pending transaction | traversal、内容生命周期、同步/完成报告、帧率投票 |
| 3 | `ThreadedRenderer` / `HardwareRenderer` | root RenderNode、native proxy、FrameInfo | 录制根display list，设置Surface，发同步绘制请求 |
| 4 | `RenderNode` / `RecordingCanvas` | staging属性/display list与正式侧 | View绘图录制与增量缓存，不是独立SF Layer |
| 5 | HWUI JNI | native proxy、Java long数组 | 校验并拷贝13个UI帧槽，进入RenderProxy |
| 6 | `RenderProxy` | `mDrawFrameTask`、RT引用 | UI到RT命令桥，同步请求和队列屏障 |
| 7 | `RenderThread` / WorkQueue | 进程单例、Looper、GrContext | 串行处理图形工作，维护设备/context和帧callback |
| 8 | `AChoreographer` / `TimeLord` | native vsync、deadline、interval、vsyncId | RT帧驱动与单调时间过滤，延后RT-only调度 |
| 9 | `DrawFrameTask` | 帧输入、layers、callback、signal/result | postAndWait、同步树、条件双放行、draw或跳帧收尾 |
| 10 | `TreeInfo` | traversal mode、damage、动画输出、prepareTextures | 在本次树遍历中传递模式与决策 |
| 11 | `AnimationContext` / AnimatorManager | 已同步动画、时间 | 推进可独立RT动画，必要时请求UI重绘 |
| 12 | `CanvasContext` | RenderNodes、Surface、frameInfo、swap history | prepareTree、dirty、draw/swap、frame work和统计 |
| 13 | `DamageAccumulator` / LayerUpdateQueue | 变换栈、树内dirty、离屏更新 | 汇总本次dirty与离屏layer更新 |
| 14 | `SkiaPipeline` / `SkiaDisplayList` | 正式绘图命令、mutable images | pin输入、画离屏/根树、透明清屏 |
| 15 | `SkiaOpenGLPipeline` / `EglManager` | EGLSurface、FBO0、GL SkSurface | beginFrame、flushAndSubmit、EGL swap/damage |
| 16 | `SkiaVulkanPipeline` / VulkanManager/Surface | Vk图像、dequeue fence、SkSurface | 显式dequeue、finishFrame、导出sync_fd、queueBuffer |
| 17 | `ReliableSurface` / `Surface` | ANativeWindow、预取buffer、interceptor/error | buffer接口门面、reserve、失败兜底和错误上报 |
| 18 | `BLASTBufferQueue` | 客户端producer/consumer、submitted/pending状态 | BufferItem→setBuffer事务，合并几何/帧身份，统计与release回程 |
| 19 | SF/事务统计与JankTracker | Layer帧身份、SurfaceStats、FrameInfo ring | commit/latch/composite下游，回填HWUI指标，决定释放旧buffer |

::: {.diagram caption="十九组件的一帧关系：UI录制、RT消费、BLAST提交与SF回程"}
```mermaid
flowchart TB
  subgraph APP[应用进程]
    subgraph UI[UI线程]
      CH[Choreographer五档回调] --> VRI[ViewRootImpl traversal]
      VRI --> TR[ThreadedRenderer / HardwareRenderer]
      TR --> RN[RenderNode / RecordingCanvas<br/>staging属性与display list]
      RN --> JNI[JNI校验拷贝13槽]
      JNI --> RP[RenderProxy]
    end
    subgraph RT[共享RenderThread]
      RP --> DFT[DrawFrameTask<br/>postAndWait / 双放行]
      DFT --> TI[TreeInfo + AnimationContext]
      TI --> CC[CanvasContext prepareTree / draw]
      CC --> DA[DamageAccumulator / swap history]
      DA --> SK[SkiaPipeline / DisplayList]
      SK --> GL[GL Pipeline / EGL]
      SK --> VK[Vulkan Pipeline / Manager / Surface]
      AC[AChoreographer] --> TL[TimeLord] --> CC
    end
    GL --> RS[ReliableSurface / ANativeWindow]
    VK --> RS
    RS --> BBQ[BLASTBufferQueue<br/>producer + consumer]
  end
  BBQ -->|setBuffer + 状态 + frameTimeline| SF[SurfaceFlinger<br/>commit / latch / composite / present]
  SF -->|SurfaceStats| MET[CanvasContext / FrameInfo / JankTracker]
  SF -->|releaseFence与旧buffer身份| BBQ
```
:::

<span id="流程-1两条驱动入口"></span>

# 流程 1：两条驱动入口与1/4错峰仲裁

## UI驱动：先决定View语义，再交图形工作

View 失效或请求布局后，VRI 调 `scheduleTraversals` 安排一次 Choreographer traversal，并在消息队列里使用同步屏障来协调本轮 UI 工作。收到 app-vsync 后，Choreographer 依次跑 input、animation、insets animation、traversal、commit 五档回调。只有到 traversal 这一步才进入 measure/layout/draw：ThreadedRenderer 更新 root 和子 RenderNode 的 staging，然后发出 `syncAndDrawFrame`。

注意两点边界。这五档回调是 Java 框架的内部顺序，业务用公开的 `postFrameCallback` 注册回调，并不等于可以任意插进五档里的所有内部接口。同步屏障也不是把 RenderThread 阻塞到 GPU 完成；它只作用于 UI 消息队列的调度。

## RT自驱：复用正式树，但不偷看UI staging

RT 这边注册 native AChoreographer 回调，拿到 vsyncId、frameTime、deadline 和 frameInterval，交给 TimeLord 过滤出有效脉冲。脉冲有效、且当前没有待派发任务时，RenderThread 把 callback 排在 **frameTime + (deadline - frameTime)/4** 这个时刻运行。注意这个 1/4 是相对本帧可用 deadline 的预算，不是固定 4ms，也不保证每帧都精确占用刷新周期的四分之一。

callback 进入 `CanvasContext.doFrame` 和 `prepareAndDraw`，构造 `TreeInfo(MODE_RT_ONLY)`。这个模式不 push staging 的 properties/display list，而是直接用正式状态继续推进动画。如果动画要求 UI 重新录制，`requiresUiRedraw` 这类结果会把工作交回 UI，而不是在 RT 上执行 View 布局。

## 四个仲裁点

| 仲裁点 | 具体方法/条件 | 原因 | 不保证什么 |
|---|---|---|---|
| RT-only错峰 | `RenderThread.frameCallback`按deadline预算1/4延后 | 给UI同步新树留一段时间 | UI仍可能晚到，不是deadline保证 |
| UI开始准备树 | `CanvasContext.prepareTree`先removeFrameCallback | 已有UI帧时避免同Context另画旧正式树 | 不取消其他窗口Context的独立工作 |
| UI帧即将到达 | `notifyFramePending`→`pushBackFrameCallback` | 将已注册RT callback推后/移到pending集合 | UI如果随后不产帧仍需RT重试策略 |
| 同vsync已画 | `AlreadyDrawn`及swap-vsync近似比较 | 避免UI迟到后同一脉冲重复画 | 不是「只要vsyncId相同所有窗口都丢」 |

::: {.diagram caption="两条驱动错峰：同Context UI帧与RT-only帧如何仲裁"}
```mermaid
flowchart LR
  VS[app vsync<br/>frameTime / deadline] --> U[Java Choreographer<br/>input / animation / insets / traversal]
  U --> P[UI录制并post同步请求]
  VS --> N[native AChoreographer + TimeLord]
  N --> D[postAt<br/>frameTime + budget/4]
  P --> C[CanvasContext.prepareTree<br/>取消本Context RT callback]
  D --> A{UI已同步或同vsync已画?}
  A -->|是| S[推后 / remove / AlreadyDrawn]
  A -->|否| R[MODE_RT_ONLY<br/>正式树动画与draw]
  C --> F[MODE_FULL target同步<br/>当前UI帧draw]
```
:::

原文节选说明UI同步一开始取消本Context callback：

```cpp
void CanvasContext::prepareTree(TreeInfo& info, int64_t* uiFrameInfo, int64_t syncQueued,
                                RenderNode* target) {
    mRenderThread.removeFrameCallback(this);
```

这里只摘了函数开头，省略后续实现，不构造假的闭合代码。另外，别把 RT-only 模式理解成「永远没有新数据」：TextureView 等已有的纹理更新、动画时间和其它已同步资源都可以推进；只是它不能凭空消费 UI 正在写的 staging。

<span id="流程-2录制与握手"></span>

<span id="流程-2录制与交接ui-线程-rt-的握手"></span>

# 流程 2：UI录制与syncAndDrawFrame握手

## 七步：已有View树怎样变成RT可消费的正式树

| 步骤 | 入口 | 对象/字段变化 | 排序理由与未保证事项 |
|---|---|---|---|
| 1 | VRI `performDraw` / renderer draw | 已有View树进入硬件加速录制 | measure/layout语义应先完成，不保证GPU已工作 |
| 2 | `View.updateDisplayListIfDirty` / RenderNode recording | dirty节点重录RecordingCanvas命令，缓存未变节点 | 录制的是staging，不是新整屏buffer |
| 3 | `ThreadedRenderer.updateRootDisplayList` | 根节点组织content/backdrop/overlay等引用 | 根list与子list可以分别缓存 |
| 4 | `HardwareRenderer.syncAndDrawFrame` / JNI | 校验并拷贝13个UI FrameInfo槽进native任务 | UI来源槽含WorkloadTarget；不是完整24槽全由Java提供 |
| 5 | `RenderProxy.syncAndDrawFrame`→`DrawFrameTask.drawFrame` | 重置SyncResult，记录SyncQueued，queue post后signal wait | UI等待本次RT握手，可能等RT队列和同步准备 |
| 6 | `DrawFrameTask.syncFrameState` / `CanvasContext.prepareTree` | makeCurrent、TextureView更新、staging推正式、damage/动画和buffer准备 | reserveNext等可能产生同步背压，早放行不意味着从不等dequeue |
| 7 | `DrawFrameTask.run` | 拷出所有后续状态，按prepareTextures决定放行位置，再draw或跳帧收尾 | RT消费完成与GPU/显示完成仍分开 |

### staging、正式态和RenderNode缓存

| 状态 | 写/读者 | 什么时刻改变 | 和buffer关系 |
|---|---|---|---|
| staging properties | UI写；同步时RT取 | View属性改变后，MODE_FULL push | CPU绘制状态，不是像素 |
| staging display list | UI录制；同步时RT取 | dirty重录完成后，MODE_FULL push | 绘图命令和资源引用 |
| 正式properties/display list | RT消费/动画 | 同步交接后、正式动画推进 | 用来绘制当前目标buffer |
| 窗口buffer | GPU写，SF/HWC读 | dequeue→draw→queue→release | 通常循环复用多张，和staging数目无固定对应 |

`RenderNode.prepareTreeImpl` 只在 MODE_FULL 下推 staging 属性和 display list；动画可以继续对正式侧推进。CanvasContext 准备多个 root 时，只有 primary target 用 MODE_FULL，其他 root 可以用 RT_ONLY。所以不能把整个进程的所有 RenderNode 都说成「每次 UI 握手就全量重新同步」。

## JNI原文：13槽校验和拷贝

```cpp
static int android_view_ThreadedRenderer_syncAndDrawFrame(JNIEnv* env, jobject clazz,
                                                          jlong proxyPtr, jlongArray frameInfo,
                                                          jint frameInfoSize) {
    LOG_ALWAYS_FATAL_IF(frameInfoSize != UI_THREAD_FRAME_INFO_SIZE,
                        "Mismatched size expectations, given %d expected %zu", frameInfoSize,
                        UI_THREAD_FRAME_INFO_SIZE);
    RenderProxy* proxy = reinterpret_cast<RenderProxy*>(proxyPtr);
    env->GetLongArrayRegion(frameInfo, 0, frameInfoSize, proxy->frameInfo());
    return proxy->syncAndDrawFrame();
}
```

Java数组长度是13，不是24；native后续再填同步、提交和完成槽。把旧版本的字段数量照抄到JNI层，会破坏这个明确校验。

## DrawFrameTask双放行：先复制状态，才允许UI复用任务

`run` 先用 MODE_FULL 做同步，得到 `canDrawThisFrame` 和 `canUnblockUiThread` 两个结论。随后它把 context、callback 等后续要用的东西移动到局部变量，并注明 this 之后不再安全访问。原因在于：一旦提前放行，UI 可能立刻发起下一次请求并复用这个 DrawFrameTask，RT 后续就不能再假定任务字段还是本帧的数据。

`syncFrameState` 返回的 `info.prepareTextures` 不是「整个 GPU 纹理上传已完成」。它在 MODE_FULL 下起初为 true；SkiaDisplayList 会尝试把 mutable images 固定（pin）在 GPU 缓存里，固定失败就把它置为 false 并 unpin 已固定的图像，表示这一帧不能采用同样的提前放行条件。

原文节选：

```cpp
if (info.prepareTextures && !info.canvasContext.pinImages(mMutableImages)) {
    // In the event that pinning failed we prevent future pinImage calls for the
    // remainder of this tree traversal and also unpin any currently pinned images
    // to free up GPU resources.
    info.prepareTextures = false;
    info.canvasContext.unpinImages();
}
```

下面是**控制流伪代码**，不当作源码原文：

```text
run(frame):
  info = TreeInfo(MODE_FULL)
  early = syncFrameState(info)          // 返回prepareTextures
  canDraw = !info.skippedFrameReason
  copy_or_move_all_followup_state()
  if early: unblockUiThread()
  enqueue_frame_callback_work_if_any()
  if canDraw: context.draw()
  else: flush_uploads(); context.waitOnFences()
  invoke_frameCompleteCallback_if_any()
  if !early: unblockUiThread()
  if hardwareBufferTarget: flush_and_invoke_render_callback()
```

延迟放行的原文位置：

```cpp
if (CC_UNLIKELY(frameCompleteCallback)) {
    std::invoke(frameCompleteCallback);
}

if (!canUnblockUiThread) {
    unblockUiThread();
}
```

::: {.diagram caption="录制与握手：成功pin先放行，失败则RT收尾后放行"}
```mermaid
sequenceDiagram
  participant U as UI线程
  participant Q as RT WorkQueue
  participant D as DrawFrameTask.run
  participant C as CanvasContext
  U->>U: RecordingCanvas写staging
  U->>Q: syncAndDrawFrame<br/>拷13槽 + post(run)
  U->>U: signal.wait
  Q->>D: 执行
  D->>C: makeCurrent / TextureView / prepareTree
  C->>C: staging→正式树<br/>damage / animation / reserveNext
  D->>D: 拷出context与callback
  alt prepareTextures=true
    D-->>U: 提前unblock
    Note over U,D: UI可录下一帧，RT不再访问可复用任务字段
  else prepareTextures=false
    Note over U,D: UI仍等本次RT消费收尾
  end
  alt 可画
    D->>C: draw / wait frame work / swap
  else 跳帧
    D->>C: flushAndSubmit / wait frame work
  end
  D->>D: frameCompleteCallback
  opt 未提前放行
    D-->>U: 延迟unblock
  end
  Note over U,C: 不保证GPU完成或displaypresent
```
:::

## SyncResult与跳帧不是一个「绘制成功」布尔值

| 结果/原因 | 含义 | 上游通常要做什么 |
|---|---|---|
| OK | 本次同步没有需特别上报的条件 | 不代表present成功 |
| UIRedrawRequired | 动画/内容还需要UI重录 | 安排新的invalidate/绘制 |
| LostSurfaceRewardIfFound | 没有可用输出目标 | 重新检查窗口/Surface生命周期 |
| ContextIsStopped | context停止等导致不可画 | 不把它当GPU慢 |
| FrameDropped及skipped原因 | 本次未按预期生产/绘制 | 区分AlreadyDrawn、NoBuffer、NothingToDraw、停止或无目标 |

即使跳帧，前面也可能已经上传或删除过纹理，所以 DFT 不能什么都不做：它要 flush 已积累的 GPU 工作，并等本帧的 framework work 结束，避免和下一帧重叠。frame callback、commit callback、complete callback 各在不同位置执行，光看调用名称不能当显示承诺。

::: {.callout .danger}
**提前放行有两层边界**：它不是在等 GPU/present，但同步准备本身仍可能排在 RT 队列后面，包含 makeCurrent、处理纹理或 reserveNext/dequeue 这些动作。所以看到 UI 卡在 syncAndDrawFrame，不能直接下结论说「在等整帧 GPU」，也不能说「完全没有下游背压」。应该去看 SyncQueued→SyncStart、prepareTree 和 dequeue 的具体耗时。
:::

<span id="流程-3绘制与提交"></span>

<span id="流程-3canvascontext.draw脏区-pipeline-swap"></span>

# 流程 3：CanvasContext.draw九步

## 从dirty到swap的连续叙事

CanvasContext 手里持有正式 RenderNodes、输出 Surface 和 swap history。draw 先从 DamageAccumulator 取出本帧 dirty，判断这帧有没有必要生产。确实要画时，先拿到本次的 back buffer，再按尺寸、newSurface 和 bufferAge 把实际要重画的范围扩大。接下来 Skia 消费正式树，GPU 工作 flush/submit 出去；本帧的 framework 异步任务必须在 swap 前会合，帧身份也要在提交前写进 NativeWindow。

swap 返回时，CPU 能知道的只是提交/错误处理阶段结束了。CanvasContext 记录 dequeue/queue 耗时和 swap history，通知生产 callback；统计要算完成，可能还得等 SurfaceStats。displaypresent 的时间另从时间戳路径补读，旧 buffer 的 release 则走资源回程。

| 步骤 | 方法/数据 | 实際改动与顺序原因 | 还没保证什么 |
|---|---|---|---|
| 1 | `DamageAccumulator.finish` | 将树内本帧dirty投影/合并到窗口坐标 | 没处理旧buffer缺失的历史 |
| 2 | draw启用/空帧检查 | DrawingOff或NothingToDraw时flush、wait工作、通知未产buffer | 不进入swap也不能遗留callback等待 |
| 3 | `getFrame` | GL beginFrame或VK dequeueNextBuffer；可能消费已reserve buffer | 获得buffer不表示它已是最新内容 |
| 4 | `computeDirtyRect` | 新surface/尺寸/age0全画；age>1补历史；分离windowDirty/dirty | 实际dirty更大不等于屏幕damage也必须同样大 |
| 5 | pipeline draw | 离屏layer更新、root节点/backdrop/content/overlay、flush提交 | GPU仍异步执行 |
| 6 | `waitOnFences` | 等CommonPool frame-work futures，确保本帧回调/事务工作结束 | 不是displaypresent或一般GPU fence |
| 7 | native frame timeline | 写frameNumber、vsyncId、inputEventId、start等 | 给下游关联身份，不等于帧必可见 |
| 8 | pipeline swapBuffers | EGL或VK queue，处理ReliableSurface错误，更新history/耗时 | queue提交不保证SF接受/present |
| 9 | callback/metrics/hints | didProduceBuffer、stats ring、完成回填和ADPF报告 | present/release还有独立回程 |

## DamageAccumulator与bufferAge不能合并成一个概念

DamageAccumulator沿RenderNode变换栈把树内变化投影成窗口dirty。节点位置改变时，旧位置和新位置都可能损坏；重复遍历同节点可能保守扩大dirty。它回答的是「相对于上一个窗口画面，本帧哪里变了」。

buffer队列给RT的则可能不是上帧那张buffer。bufferAge表示它的内容距当前提交历史有多老；即使本帧只改右上角，拿到三轮前的buffer还必须把中间两轮左侧和底部的改动补上。这个补损使用 `CanvasContext.mSwapHistory` 保存的历史 damage，而不是重新把 View 全树标 dirty。`bufferAge` 给出需要补哪些历史帧，`mSwapHistory` 提供那些帧对应的区域，两者配合而不替代当前树内的 DamageAccumulator。

| 条件 | computeDirtyRect动作 | windowDirty与dirty |
|---|---|---|
| viewport尺寸变化 | 不信历史，整帧重画 | 全窗口 |
| 新Surface或age0 | 无有效历史，整帧重画 | 全窗口 |
| age1 | 当前buffer就是上一提交内容 | 当前dirty无需历史并集 |
| age>1且历史充足 | 合并age-1次历史damage | windowDirty仍可只表示本帧屏幕变化；dirty更大 |
| age超过历史容量 | 无法证明缺失内容，整帧重画 | 实际重画全屏；当前屏幕damage可另保留 |
| dirty和窗口无交集/空值等保守路径 | 视分支恢复整帧范围或跳空帧 | 不能用空dirty简单代表「不用做任何工作」 |

### 一个具体bufferAge例子

| 提交帧 | 屏幕新变化 | 当时windowDirty |
|---|---|---|
| F100 | 左栏标题变化 | A |
| F101 | 中部图标变化 | B |
| F102 | 底部进度变化 | C |
| F103 | 右上时间变化 | D |

F103拿到一张内容停在F100后的buffer，假设age=3，则不能只画D，还要补B、C。实际dirty为D∪C∪B；屏幕相对F102真正的新变化仍是D。把历史补损范围直接当显示损坏会放大下游工作，反过来只用D画这张旧buffer会出现旧内容回闪。

这里age是图形接口报告的缓存年龄，不是frameNumber简单相减；Surface重建、跳帧、swap错误都会影响历史有效性，不能只用UI调用计数自行推年龄。

## GL：FBO0是当前窗口back buffer，不是屏幕帧缓冲

`SkiaOpenGLPipeline.getFrame` 通过 `EglManager.beginFrame` 拿到 frame。draw 为窗口目标构造 FBO0 的 Skia backend render target，格式按目标 color type 选择。这个 FBO0 代表当前 EGLSurface 提供的 back buffer，不是 CPU 直接写显示设备的前台 buffer。离屏 HardwareBuffer、录制 SKP 这类目标走例外分支。

Skia 画完离屏 layer 和 root 树之后执行 `FlushAndSubmit`。swap 调 `EglManager.swapBuffers`，最终到 `eglSwapBuffersWithDamageKHR`；窗口的 queueBuffer 由 EGL 下面的 NativeWindow 通路完成。注意两点边界：HWUI 的 GL pipeline 不会直接调 Vulkan 的 present 接口，也不能把 flush 解释成 GPU 已经执行完。

原文节选：

```cpp
EGLint rects[4];
frame.map(screenDirty, rects);
eglSwapBuffersWithDamageKHR(mEglDisplay, frame.mSurface, rects, screenDirty.isEmpty() ? 0 : 1);
```

`Properties.waitForGpuCompletion`调试属性可在swap前增加完成等待，这属于显式调试例外，不是默认每帧glFinish语义。

## Vulkan：显式dequeue、GPU semaphore导出fd、显式queue

`SkiaVulkanPipeline.getFrame` 调 VulkanManager.dequeueNextBuffer；VulkanSurface 取得 ANativeWindowBuffer 和 dequeue fence，再把它包装成可用的 Vk/Skia 目标。finishFrame 提交 GPU 工作并导出 sync_fd。swap 把这个 fd 交给 VulkanSurface.presentCurrentBuffer，这个函数实际调的是 NativeWindow.queueBuffer。

原文节选：

```cpp
VulkanSurface::NativeBufferInfo& currentBuffer = *mCurrentBufferInfo;
// queueBuffer always closes fence, even on error
int queuedFd = (semaphoreFd != -1) ? semaphoreFd : currentBuffer.dequeue_fence.release();
int err = mNativeWindow->queueBuffer(mNativeWindow.get(), currentBuffer.buffer.get(), queuedFd);
```

变量在 DrawResult 里叫 `presentFence`，但这只是 HWUI/Vulkan 路径的局部命名：交给 queueBuffer 之后，它是**这个 buffer 的生产完成/acquire fence**，SF/HWC 读取前等它，不是显示端的 displaypresent fence。不能凭这个变量名就画成「RT 直接等 HWC present」的图；这条窗口路径也不能写成 `vkQueuePresentKHR` 直接上屏。

| GL/Vulkan差异 | GL窗口 | Vulkan窗口 |
|---|---|---|
| buffer获取入口 | EglManager.beginFrame，EGL通路 | VulkanManager.dequeueNextBuffer/NativeWindow |
| 可用性同步 | EGL/NativeWindow管理相应buffer同步 | dequeue fd导入/等待，GPU工作导出sync_fd |
| Skia提交 | FlushAndSubmit | finishFrame flush/submit/semaphore |
| queue入口 | EGL swap下面 | VulkanSurface显式queueBuffer |
| 下游 | 客户端BBQ→Transaction→SF | 相同客户端BBQ→Transaction→SF |
| 不成立的简化 | FBO0不是最终显示前台 | 名为presentFence不是displaypresent fence |

## framework future wait：哪一类工作必须先结束

CanvasContext 通过 `enqueueFrameWork` 把函数送到 CommonPool，把返回的 future 存进 mFrameFences。名字虽然叫 fence，但 `waitOnFences` 实际调的是 future.get，等的是本帧 framework 的 CPU 工作完成——例如帧回调和相关 Surface 事务工作，它们需要在 swap 前会合。

原文：

```cpp
void CanvasContext::waitOnFences() {
    if (mFrameFences.size()) {
        ATRACE_CALL();
        for (auto& fence : mFrameFences) {
            fence.get();
        }
        mFrameFences.clear();
    }
}
```

如果函数自身阻塞很久，RT draw后也会卡在这里；排障要找工作池任务，而不是按名字去找GPU fence。跳帧分支同样wait，防止下一帧覆盖本帧状态或callback还没结束。

<span id="流程-4回程与回收"></span>

<span id="流程-4提交与回程buffer-sf-release"></span>

# 流程 4：BLAST提交与统计、release双回程

## 客户端buffer队列不是SurfaceFlinger里的旧消费队列

GL 或 Vulkan 完成本次 queueBuffer 之后，客户端 BQ 通知 BLAST 有 BufferItem 可以取了。BLAST 手里已经有目标 SC、requested size、apply token、frame timeline 和 pending transaction。它 acquire 这个 item，把 buffer、acquire fence、frameNumber、dataspace、HDR、crop/transform、surface damage、desired present time 这些信息整理好，然后调用 `Transaction.setBuffer`。

接下来 BLAST 合并那些按帧等待的 pending transactions。普通提交路径按 apply token 异步 apply；同步 next transaction 这类路径，则把这份事务交给同步会合者。还有一点容易误判：调用 queueBuffer 的线程和 onFrameAvailable 在正常同步通知路径上可能连续执行，但不能由此把所有 listener/同步回调永远等同于 RenderThread，更不能把 BLAST 的 consumer 想象成放在 SF 进程里。

| 步骤 | 精确对象/入口 | 改字段或创建物 | 为什么这个阶段仍不等于present |
|---|---|---|---|
| 1 | ANativeWindow / BQ producer queueBuffer | 提交buffer和生产完成fd，分配/推进frameNumber | GPU可能尚未完成，只提供fence |
| 2 | BBQ `onFrameAvailable` | 更新frame available/同步等待状态 | pending sync或acquired额度可延后消费 |
| 3 | `acquireNextBufferLocked` | 取BufferItem，放submitted映射，记录release identity | buffer被客户端consumer持有，不是SF已显示 |
| 4 | `Transaction.setBuffer` | BufferData携带GraphicBuffer、fence、frame/producer/release回调 | setter只组装状态 |
| 5 | BBQ设置其他元数据 | crop、destination、transform、dataspace、damage、FrameTimeline | 几何和内容必须在同次会合 |
| 6 | `mergePendingTransactions` | 合并需要本frame生效的状态 | 仍可能交syncNextTransaction而非立即apply |
| 7 | Transaction apply / SF TransactionHandler | 按token排队，ready后进入commit | acquire/帧屏障/时序条件可延迟或丢弃 |
| 8 | SF commit/latch/composite/present | 请求快照、Layer buffer状态、输出合成和显示 | 分阶段执行，有显示/资源回程才知道后续结果 |

BBQ的关键原文节选：

```cpp
t->setBuffer(mSurfaceControl, buffer, fence, bufferItem.mFrameNumber, mProducerId,
             releaseBufferCallback, dequeueTime);
t->setDataspace(mSurfaceControl, static_cast<ui::Dataspace>(bufferItem.mDataSpace));
t->setHdrMetadata(mSurfaceControl, bufferItem.mHdrMetadata);
t->setSurfaceDamageRegion(mSurfaceControl, bufferItem.mSurfaceDamage);
t->addTransactionCompletedCallback(makeTransactionCallbackThunk(), nullptr);
```

「BLAST 取代旧 queueBuffer」这句话容易误导。**producer 依然 queueBuffer**，变的是 buffer 之后如何被消费、如何送给 SF：客户端 BBQ 把 buffer 翻译成事务，不再让 SF 直接持有每个窗口的旧式 BQ consumer。它把同步和背压的一部分挪到了客户端，但消不掉所有队列等待。

## 两条回程：统计告诉发生了什么，release告诉何时能复用

::: {.diagram caption="BLAST提交与双回程：统计/呈现反馈和旧buffer资源回收"}
```mermaid
sequenceDiagram
  participant R as RT / NativeWindow
  participant B as BLASTBufferQueue
  participant T as Transaction / SF队列
  participant L as Layer / SF合成
  participant H as HWC显示
  participant M as CanvasContext统计
  R->>B: queueBuffer(buffer, acquireFD)
  B->>B: acquire BufferItem + submitted identity
  B->>T: setBuffer + geometry + frameTimeline
  T->>L: ready transaction commit / latch
  T-->>B: transactionCommitted<br/>同步帧队列可继续，不等上屏
  L->>H: client/device合成后present
  L-->>B: SurfaceControlStats<br/>acquire / latch / GPU / present等
  B-->>M: stats按frameNumber + SC generation关联
  M->>M: FrameCompleted / GpuCompleted<br/>present时间另延迟读取
  H-->>L: 旧buffer不再消费的release fence
  L-->>B: release callback(旧buffer身份, fence)
  B->>B: releaseBuffer回BQ<br/>必要时暂留EGL release buffer
  B-->>R: 后续dequeue可取得可复用buffer
```
:::

| 里程碑 | 精确含义 | 不能拿来证明 |
|---|---|---|
| syncAndDrawFrame返回 | UI/RT本次握手结束 | GPU完成、SF接受、屏幕更新 |
| frame callback | RT完成同步，告知本帧frame number/result | 新buffer必已产出或已present |
| frame commit callback的didProduceBuffer | 本次swap生产结果通知 | buffer最终一定可见 |
| transactionCommitted | SF接受/应用事务的提交阶段回执 | 显示present或旧buffer可复用 |
| transactionCompleted/SurfaceStats | 后续事务/帧统计，可含latch/present/previous release | 每个输入buffer一定被显示；统计字段必须检查有效性 |
| acquire fence signal | 本buffer生产者工作结束，消费者可安全读 | 屏幕已扫描显示 |
| displaypresent fence/time | 某输出合成帧的呈现里程碑 | 所有相关buffer立即可复用 |
| release callback+fence | 指定旧buffer不再被消费者使用的同步依据 | 它曾经显示过；drop也必须release |
| future.get / RT队列fence | framework任务或队列已处理 | GPU或displaypresent |

### 回调不是同一个时间点的不同名字

BBQ 的 transactionCommitted 处理 mSyncedFrameNumbers，必要时 flush shadow queue，让同步后积压的内容继续走。transactionCallback 按匹配的 SurfaceControl 取统计：latchTime > 0 才更新相应 frame timestamps，同时可以更新 transform hint、corner radii 这类反馈。releaseBufferCallback 按 ReleaseCallbackId 找到 submitted item，最后回到 BufferItemConsumer.releaseBuffer。

EGL 客户端可能按当前最大 acquired buffer 额度暂留几个已释放项，用来控制低刷新率下的延迟。所以「收到 release 回调」和「立即回队列」不是无条件一对一。另外，某些旧 buffer 缺失的 release 通知还能通过完成统计里的 previousReleaseFence 处理 stale 项——不能简化成「每个 complete 释放当前 buffer」。

## FrameInfo完整24槽

`graphics/FrameInfo.java`提供UI部分13槽，`hwui/FrameInfo.h`提供完整24槽。以下索引从0开始；13/24是**数组长度**，不是最后一个索引。

| 槽 | 名称 | 类型/来源 | 解释 |
|---|---|---|---|
| 0 | Flags | 元数据位 | 首绘/窗口变化、RT动画等路径标记，不是时间 |
| 1 | FrameTimelineVsyncId | 身份 | 贯穿UI/RT/BLAST/SF的帧timeline关联 |
| 2 | IntendedVsync | 时间戳 | 原本目标vsync，未按UI迟到修正 |
| 3 | Vsync | 时间戳 | 用于本轮UI动画等的调整后vsync |
| 4 | InputEventId | 身份 | 触发/关联输入的ID，不是耗时 |
| 5 | HandleInputStart | 时间戳 | UI输入处理开始 |
| 6 | AnimationStart | 时间戳 | UI动画回调阶段开始 |
| 7 | PerformTraversalsStart | 时间戳 | measure/layout/traversal阶段开始 |
| 8 | DrawStart | 时间戳 | UI录制绘制阶段开始 |
| 9 | FrameDeadline | 时间戳 | 本帧需要准备完成的deadline |
| 10 | FrameStartTime | 时间戳 | 实际帧工作开始时刻 |
| 11 | FrameInterval | 时长 | 当前帧间隔预算，不能恒写16.67ms |
| 12 | WorkloadTarget | 时长目标 | 根据原deadline和intendedvsync的工作目标；UI数组最后一槽 |
| 13 | SyncQueued | 时间戳 | UI将draw task排入RT前后的同步入队标记 |
| 14 | SyncStart | 时间戳 | RT开始同步树状态 |
| 15 | IssueDrawCommandsStart | 时间戳 | RT开始本帧绘制/发指令阶段 |
| 16 | SwapBuffers | 时间戳 | 进入swap阶段的统计标记 |
| 17 | FrameCompleted | 时间戳 | HWUI完成定义，按GPU与swap完成合成回填 |
| 18 | DequeueBufferDuration | 时长 | 本帧计入的dequeue耗时，可能过滤帧前预取 |
| 19 | QueueBufferDuration | 时长 | NativeWindow最近queue阶段耗时 |
| 20 | GpuCompleted | 时间戳 | GPU统计完成时间，至少不早于command submission |
| 21 | SwapBuffersCompleted | 时间戳 | CPU swap阶段返回后的标记 |
| 22 | DisplayPresentTime | 时间戳 | 延迟从NativeWindow frame timestamps读取的present信息 |
| 23 | CommandSubmissionCompleted | 时间戳 | 命令提交结束，GL未知时可用相应fallback |

UI首段包含 flags和ID，不是13个时间戳；完整24槽也包含duration，不能把每个槽都当绝对时刻相减。Native JNI校验的是UI13槽，FrameMetrics内部timing data则与完整24槽对应。

## GPU完成与FrameCompleted：两条公式

CanvasContext 注册 SurfaceStats listener 时会捕获 SurfaceControl 的 generation。统计回来后，按 frameNumber 加 generation 去 ring 里找对应的 FrameInfo；旧 Surface 的回调不能填到新 Surface 同帧号的记录上。

`stats.acquireTimeOrFence` 可能已经是生产完成时间，也可能因为 latch 时 fence 还没 signal 而仍是一个 Fence。统计回调会在必要的时候等这个 acquire fence、读 signal time，再更新指标。注意这是**统计回调路径上的等待**，不是 RT 默认在 draw 末尾同步等所有 GPU。

原文节选：

```cpp
frameInfo->set(FrameInfoIndex::FrameCompleted) = std::max(gpuCompleteTime,
        frameInfo->get(FrameInfoIndex::SwapBuffersCompleted));
frameInfo->set(FrameInfoIndex::GpuCompleted) = std::max(
        gpuCompleteTime, frameInfo->get(FrameInfoIndex::CommandSubmissionCompleted));
```

两条公式保证统计完成不早于相关CPU提交阶段。FrameCompleted不是HWC displaypresent时间。没有预期SurfaceStats的输出路径会直接markFrameCompleted，并把GpuCompleted填成这个CPU标记；该fallback不能作为真实GPU fence测量来解释。

DisplayPresentTime另外通过`reportMetricsWithPresentTime`、`native_window_get_frame_timestamps`延迟读取较早几帧的数据。当前最后一帧可能还没补齐、时间戳可能暂不可用，不能因为ring某项零/负值就断言该帧永不上屏。

## FrameMetrics公开指标与端点

| 指标 | 端点/含义 | 排障时的解释 |
|---|---|---|
| UNKNOWN_DELAY_DURATION | IntendedVsync→HandleInputStart | UI调度/队列延迟，不只输入处理 |
| INPUT_HANDLING_DURATION | HandleInputStart→AnimationStart | 输入阶段 |
| ANIMATION_DURATION | AnimationStart→PerformTraversalsStart | UI动画阶段，不是全部RT动画 |
| LAYOUT_MEASURE_DURATION | PerformTraversalsStart→DrawStart | UI布局/测量 |
| DRAW_DURATION | DrawStart→SyncQueued | 主要UI录制成本，不是GPU像素时间 |
| SYNC_DURATION | SyncStart→IssueDrawCommandsStart | RT同步准备；不包含完整SyncQueued排队等待 |
| COMMAND_ISSUE_DURATION | IssueDrawCommandsStart→SwapBuffers | RT命令发出阶段，含相应CPU工作 |
| SWAP_BUFFERS_DURATION | SwapBuffers→SwapBuffersCompleted | CPU swap通路；不等于displaypresent延迟 |
| TOTAL_DURATION | IntendedVsync→FrameCompleted | HWUI统计总长，不是任意屏幕端到端输入延迟 |
| GPU_DURATION | CommandSubmissionCompleted→GpuCompleted | 统计GPU段；fallback/可用性需注意 |
| DEADLINE | IntendedVsync→FrameDeadline | 当前帧预算，不固定60Hz |
| FIRST_DRAW_FRAME | Flags派生布尔值 | 首绘应单独分组 |
| INTENDED_VSYNC_TIMESTAMP / VSYNC_TIMESTAMP | 相应时间戳 | 对齐调度与动画时间 |
| FRAME_TIMELINE_VSYNC_ID | timeline身份 | 当前API/flag支持时用于跨进程关联，不能假定所有版本可取 |

各metric是定义端点之间的时间差，不能把所有duration简单相加后要求等于TOTAL：RT排队、异步执行、overlap和端点含义不同。

# 与WMS和窗口生命周期的八组交互

RenderThread只是内容生产的一段，窗口能否切换显示还取决于WMS、BBQ和同步组。下面每组都从已有对象到调用、状态变化和未保证事项连续看。

| 交互 | 入口/状态 | 发生什么及排序原因 | 尚未保证 |
|---|---|---|---|
| 1. Surface/BBQ generation | VRI `updateBlastSurfaceIfNeeded`、renderer setSurfaceControl | 同SC更新队列大小/格式；SC替换则重建BBQ并transferSurface，统计generation改变 | 老回调不能填新帧；内容仍需新buffer |
| 2. resize与frame | relayout返回新SurfaceSize/transform hint，BBQ update | 目标尺寸先更新；生产者按新尺寸绘制，crop/destination随buffer关联 | WMS收到尺寸不等于app已画完新尺寸 |
| 3. finishDrawing与allDrawn | VRI `reportDrawFinished`→WindowSession→WindowState | draw完成报告携带postdraw事务/seq，WMS判断相关窗口ready/allDrawn | allDrawn不是GPU/屏幕present fence |
| 4. 同步组/转场 | BBQ syncNextTransaction、SurfaceSyncGroup/BLASTSyncEngine相关会合 | 把各窗口buffer和leash/几何状态收集后统一提交 | 超时或未产buffer需fallback，事务原子不保证视觉同步无限等待 |
| 5. 帧率投票 | View/VRI preferred rate与category→SC事务 | 根据View有效投票汇总到窗口、再给SF选择刷新率 | vote不是强制硬件立即切Hz，也不保证app能按投票速度生产 |
| 6. ADPF hints | CanvasContext HintSessionWrapper | 用WorkloadTarget设置目标，扣除部分dequeue/idle/syncdelay后报告actual work | 电源性能提示不是渲染deadline保证 |
| 7. ReliableSurface | ANativeWindow interceptor/reserveNext/error | 可预取buffer、截获错误并fallback，CanvasContext处理TIMED_OUT等 | fallback成功不表示屏幕拿到了新内容 |
| 8. SurfaceView/透明几何 | VRI pending draw事务、frame work、rootopaque/clip | 独立Surface位置与宿主帧会合；圆角自画需透明清屏与声明 | 普通outline不自动裁独立Surface，见06 |

## generation与resize：不要仅看对象变量名

VRI 的 mSurface 这个 Java 对象可以一直不变，但 `transferFrom` 会换掉它内部的 producer 和 generation。如果 BBQ 绑定的 SC 没变，VRI 就尽量只 update 大小/格式，避免不必要的 EGL 资源重建；SC 变了，则 destroy 旧 BBQ、创建新队列、设置同一个 VRI 稳定 apply token，再 transfer 新 Surface。

renderer 的 SurfaceControl generation 用来匹配 SurfaceStats；而 VRI、Surface、CanvasContext 各有自己的生命周期标记。不能把它们合成一个万能 generation，也不能只按 window title 和 frameNumber 把旧新日志拼在一起。另外 resize 可能让 bufferAge 失效、强制全重绘；queue 大小和 destination 的更新应该核对是同一帧。

## allDrawn与同步：为什么新窗口先隐藏、再会合

WMS 可以先建好 Surface/层级，然后等内容 ready。VRI 画完后报告 finishDrawing，WMS 据此更新绘制状态、同步序号和 Activity 相关的 allDrawn。Shell 转场通常还要收集 sync transaction，再决定什么时候展示窗口或给 leash 做动画。这样就不会把没有新内容的窗口裸露出来；但每个阶段只提供自己的 ready 语义。

所以「app 首次 draw 调用了」不等于「WMS 已 allDrawn」，「allDrawn」也不等于「新 buffer 已经 present」。起始窗撤掉、动画结束、真实内容首帧、释放旧 buffer，可以发生在不同时刻；具体收尾要看 Transition 主链。

## 帧率投票与ADPF：两个反馈控制面

VRI 从 View 树汇总 requested frame rate/category，经 SC 事务告诉 SF 内容偏好。SF 还要结合显示支持、其他窗口投票和策略来选刷新率；这个投票不会让业务自动多调一次 invalidate。尤其视频 24/30fps 内容可以在较高 Hz 的显示上重复呈现——同一个窗口的 RT 生产率和显示刷新率不是一个数。

ADPF 是另一回事，它是 CPU/GPU 的性能提示。CanvasContext 把 WorkloadTarget 送给 HintSessionWrapper，再用实际 duration 减去 idle/dequeue 这些等待时间，得出工作量报告。它要区分「真正计算重」和「在等下游」两种情况，还要管理 WebView/functor 相关线程的提示。不要把提升性能 hint 当成修复 buffer 队列/同步逻辑错误的手段。

# ReliableSurface、缓存与超时

## reserveNext让dequeue背压可能出现在同步阶段

CanvasContext.prepareTree 在判断本 vsync 是否已画过之后，可以调用 ReliableSurface.reserveNext 提前 dequeue 一个 buffer。之后 GL/VK 取 frame 时就能消费这个 reserve 项。所以 `DequeueBufferDuration` 和 trace 里 dequeue 出现的位置，不一定在 pipeline draw 的开头。

当前 setSurface 在 enableTimeout 条件下设置 4000ms 的 dequeue 超时。这个值是当前实现的错误恢复参数，不是应用能接受的帧预算，更不能写成「RT 每帧可以等 4 秒」。prepareTree 遇到 TIMED_OUT 会保留恢复机会；其他不可恢复错误可以放弃 Surface。swap 后的错误检查也可能安排下一个 callback，并把 history 记成 full damage。

## fallback并不保证新画面提交

ReliableSurface 会拦截 dequeue：底层失败时它可以给一个 fallback buffer，让驱动调用路径不至于一遇错误就崩。queue 这个 fallback buffer 时会被识别并处理 fd，不会把它当正常窗口内容提交，同时记录/传递错误给 CanvasContext 收尾。于是「pipeline 跑完并返回」和「正常 buffer 到达 SF」仍然不是同一件事。

| 错误/状态 | 当前处理方向 | 排障证据 |
|---|---|---|
| reserveNext已有reserved项 | 避免重复reserve/提示 | 是否上一帧没消费/清理 |
| dequeue底层错误 | interceptor fallback并记录 | 原始错误码、fallback是否被识别 |
| TIMED_OUT | 可保留Surface并重试，补full history | 下游release、acquired数、队列等待 |
| Surface失效/其他严重错误 | 放弃当前Surface并等待重建 | VRI/BBQ/SC生命周期和generation |
| empty frame | flush资源工作并通知未产buffer | callback为何未等新像素 |
| context/device lost | 错误处理与fatal路径依具体状态 | 不按普通慢帧修复 |

## 缓存分层：不要只说「GPU缓存」

| 缓存/历史 | 保存什么 | 命中收益 | 失效或压力代价 |
|---|---|---|---|
| View/RenderNode display list | 绘图命令和子节点引用 | UI少重录静态内容 | dirty/layout变化需重录 |
| 正式树属性 | RT可消费状态 | RT-only复用并推进属性动画 | 需UI语义的新内容不能凭它生成 |
| mutable image GPU pin/cache | 本帧稳定图像资源 | 满足提前UI放行条件 | pin失败延迟放行并释放pin |
| Skia纹理/资源 | 图像、glyph、shader等 | 少上传/编译 | cache压力、设备context变动 |
| HWUI离屏layer | RenderNode硬件层内容 | 部分动画复用绘制结果 | 额外目标与带宽，更新可能扩大dirty |
| EGL/VK交换链buffer | 可复用像素存储 | 避免每帧分配 | age0/newSurface全画，queue/release背压 |
| swap history | 历史window damage/时刻 | bufferAge补损 | 超出历史则全画 |
| FrameInfo/metrics ring | 近期帧身份和时间 | 异步SurfaceStats匹配 | 过期/旧generation回调无法再匹配 |

## 性能分析要按等待边界切开

- **UI慢**：input/animation/layout/draw录制重，先看View树与重录，不先归罪SF。
- **RT排队慢**：SyncQueued→SyncStart大，可能同进程另窗口/WebView工作挡住；shared RT有价值也有串行竞争。
- **同步准备慢**：pin/TextureView/正式树遍历、reserveNext，可能把背压传回UI。
- **命令段慢**：离屏layer、shader、复杂路径、frame-work future，不能只看GPU。
- **swap/dequeue慢**：看acquired额度、release、SF/HWC消费速度和队列同步，不是提高CPU必能解决。
- **GPU慢**：看真实fence/SurfaceStats、overdraw和带宽，避免用无statsfallback误测。
- **present晚**：看SF ready/latch、合成类型、显示timeline，HWUI FrameCompleted无法独自解释。

高刷新率使预算缩小，不能恒用16.67ms判断所有帧。首绘包含资源准备、窗口创建和特殊flags，应该与稳定动画分组；单一平均值还会掩盖resize、surface重建和队列超时。

# API、典型用法与适用场景

## API速查

| API | 作用 | 使用边界 |
|---|---|---|
| View `invalidate` | 使绘制内容需要更新 | 不等于立即queue新buffer |
| View `requestLayout` | 请求布局 | 不应作为纯动画每帧万能刷新，布局不变也可能无几何事务 |
| `Choreographer.postFrameCallback` | 按app-vsync安排业务帧回调 | 内部五档回调顺序不是业务任意调度接口 |
| `HardwareRenderer.syncAndDrawFrame` | 同步帧输入并请求RT绘制 | 握手结果不是GPU/present |
| `FrameRenderRequest.syncAndDraw` | 一次渲染请求包装 | HardwareBuffer/窗口等输出语义不同 |
| `FrameRenderRequest.setWaitForPresent` | 包装层追加renderer fence | 当前RenderProxy fence是RT队列空任务屏障，不是真displaypresent保证 |
| `Window.addOnFrameMetricsAvailableListener` | 接收HWUI指标 | callback对象可复用，需要快照；注意dropCount |
| `View.setRequestedFrameRate(float)` | 内容帧率偏好 | Android16相关flag/API条件；单参数，不是强制实际Hz |
| `Surface.setFrameRate` | 原生Surface生产者帧率偏好 | 与View投票不同层级，不能混签名 |
| `RenderNode` recording/属性 | 录制/设置可由renderer消费内容 | app直接使用时仍须合法渲染目标，不对应独立SF层 |
| `HardwareRenderer.fence` | 等RT队列已排工作处理 | 不是通用GPU completion或present fence |

原文证明当前RenderProxy.fence的边界：

```cpp
void RenderProxy::fence() {
    mRenderThread.queue().runSync([]() {});
}
```

## 示例一：FrameMetrics监听、快照和清理

以下为公共窗口监听示例（生命周期片段，需放在Activity并保留成员）：

```java
private final HandlerThread metricsThread = new HandlerThread("FrameMetrics");
private Window.OnFrameMetricsAvailableListener metricsListener;

void startMetrics(Window window) {
    metricsThread.start();
    Handler handler = new Handler(metricsThread.getLooper());
    metricsListener = (w, metrics, dropped) -> {
        FrameMetrics snapshot = new FrameMetrics(metrics);
        long total = snapshot.getMetric(FrameMetrics.TOTAL_DURATION);
        long draw = snapshot.getMetric(FrameMetrics.DRAW_DURATION);
        long sync = snapshot.getMetric(FrameMetrics.SYNC_DURATION);
        long gpu = snapshot.getMetric(FrameMetrics.GPU_DURATION);
        long deadline = snapshot.getMetric(FrameMetrics.DEADLINE);
        Log.d("Frames", "total=" + total + " draw=" + draw
                + " sync=" + sync + " gpu=" + gpu
                + " budget=" + deadline + " dropped=" + dropped);
    };
    window.addOnFrameMetricsAvailableListener(metricsListener, handler);
}
```

清理片段：

```java
void stopMetrics(Window window) {
    if (metricsListener != null) {
        window.removeOnFrameMetricsAvailableListener(metricsListener);
        metricsListener = null;
    }
    metricsThread.quitSafely();
}
```

示例线程只创建和启动一次；同一个 HandlerThread 退出后不能再 start，真实生命周期里要么重新建实例，要么用持续存活的执行器。监听回调里应该快照并快速记录，不要做磁盘大写入或长计算，否则会产生 dropCount。纳秒值要转成毫秒再展示；-1 和不可用值不能当真实耗时。FIRST_DRAW_FRAME、resize 和 surface generation 应该单列出来，再和 FrameTimeline/SF trace 对齐看。

### 一个指标推演，而不是伪造实测

假设某个稳定帧 DrawDuration 很小，但 SyncQueued→SyncStart 很大——不能说「View 画得慢」，应该去查同进程的 RT 队列竞争。若 SyncDuration 大且 reserveNext 长，说明同步里混着 buffer 背压。若 CPU 段短但真实 GPU 完成晚，去查 GPU 负载；若 FrameCompleted 正常而 present 晚，就转去查 SF/HWC timeline。按这个顺序查，可以避免把所有延迟都归到 TOTAL_DURATION 的一条柱子上。

## 示例二：View单参数帧率偏好

下面使用Android16对应API/flag条件下的单参数形式：

```java
// 内容持续按60fps更新时提出偏好；仍要自行安排内容更新。
animationView.setRequestedFrameRate(60f);

// 内容停止持续更新后撤回显式偏好。
animationView.setRequestedFrameRate(0f);
```

不要误写成 View 去调 Surface 的三参数签名。设置这个偏好不会自动启动 RenderThread 动画，也不保证显示会切到 60Hz；VRI 汇总、SC 事务和 SF 显示策略都还在后面。低帧率视频、多窗口不同投票和显示能力冲突，需要放在一起联合判断。

## 适用与替代

| 场景 | 当前链路为什么适合 | 真实使用者 |
|---|---|---|
| 普通硬件加速窗口 | View录制与GPU提交解耦 | VRI/ThreadedRenderer |
| 已同步属性动画 | RT-only可推进，不必重跑View布局 | CanvasContext.prepareAndDraw/AnimationContext |
| SurfaceView同步几何 | 独立内容与宿主帧状态会合 | VRI pending draw事务和SV位置监听 |
| 多窗口同进程 | 共享设备和RT缓存 | RenderThread单例+多个CanvasContext |
| 窗口resize/转场 | BLAST同步buffer与几何 | VRI BBQ/WM同步组 |

| 不适用目标 | 原因 | 替代路径 |
|---|---|---|
| 媒体解码直接生产Surface | 不需要View display list | 解码器/Surface producer，仍可使用BQ/BLAST下游 |
| CPU软件Canvas | 本篇HWUI硬件录制/RT不全适用 | 软件绘制与对应Surface通路 |
| 任意业务逻辑后台化 | RT不执行任意View语义 | Worker/业务线程，UI更新仍回主线程 |
| 证明像素已上屏 | sync返回/RT队列fence不提供此保证 | 使用有效display/frame timestamps与SF/HWC fence |
| 每个View独立合成 | RenderNode不是SF Layer | 确有独立表面需要时用SurfaceView/SC，承担对应成本 |

<span id="常见坑"></span>

# 常见坑与排查

| 现象 | 可能误判 | 正确核对 |
|---|---|---|
| 找不到issueDrawCommand/DispSync | 当前源码缺功能 | A16使用Skia RenderNodeDrawable、RenderThread/AChoreographer/TimeLord |
| UI空闲但掉帧 | UI没任务就不该jank | RT队列、GPU、dequeue、frame work与SFpresent |
| UI卡syncAndDrawFrame | 一定在等整帧GPU | 排队/prepareTree/pin/TextureView/reserveNext及双放行条件 |
| 修改View后RT-only没显示 | RT应实时读View | staging只有FULL同步，安排UI绘制 |
| 改alpha动画顺畅但改文本卡 | 所有动画同样可RT | 文本需要UI重录，属性动画可复用正式内容 |
| 回闪旧区域 | display list没更新 | 核bufferAge历史union与newSurface/尺寸失效 |
| waitOnFences很长 | 一定是GPU fence | 核CommonPool futures内的frame work |
| Vulkan变量presentFence存在 | HWUI已获displaypresent | 它是queueBuffer生产完成fd |
| FrameCompleted早于真实屏幕更新 | 统计错误 | HWUI完成与displaypresent不同定义 |
| 最后几帧GPU/present数据缺失 | 帧从未显示 | stats延迟/ring匹配/generation/可用时间戳 |
| transfer后资源重建 | Java mSurface没变就不该变 | 内部producer/generation与BBQ替换 |
| allDrawn但黑帧 | allDrawn应保证像素present | 查实际buffer、透明/遮挡、同步提交和HWC |
| 4秒timeout出现 | 帧预算有4秒 | 这是错误恢复上限，查release/背压而非UI动画时长 |
| 设置帧率没切Hz | View API失败 | VRI投票、SF策略、其他窗口和硬件支持 |
| callback didProduceBuffer=true但没看到 | callback是present通知 | 查drop/replace/hidden和acquire/present |

## 最小排障顺序

按同一条 frame timeline 身份排：先看 UI 阶段；再看 RT 入队/执行、正式树同步和 buffer 获取；再看 Skia 绘制、future、swap；再看 BBQ apply 和 SF ready/latch；最后看 present/release。遇到 SC 重建或跨窗口，加上 generation 校验。不要把不同帧、不同窗口、不同统计定义拼成一条假的「耗时链」。

# 苏格拉底提问

## 基础检验

**Q1 [L1]：View.draw与CanvasContext.draw各在哪、改了什么？**

<details>
<summary>参考思路</summary>

硬件加速窗口中，View.draw在UI录制RecordingCanvas命令，更新staging display list；CanvasContext.draw在RT消费正式RenderNode，经Skia和GL/VK向buffer发GPU工作。二者不是两次相同像素绘制，软件Canvas等例外应另分通路。

</details>

**Q2 [L2]：syncAndDrawFrame返回，至少GPU和SF有一个完成了吗？**

<details>
<summary>参考思路</summary>

不成立。prepareTextures真时同步后就放UI，RT可能尚未draw；假时等RT本次消费收尾也不等displaypresent。同步阶段可包含dequeue等待，但那不是完成承诺。GPU提交fd、SF回执、present/release分别提供各阶段信息。

</details>

## 进阶追问

**Q3 [L3]：删除提前放行，或者让RT直接读staging，会分别怎样？**

<details>
<summary>参考思路</summary>

删提前放行会降低UI和RT重叠，图形驱动/下游抖动更容易影响输入预算。直接读staging则破坏交接，UI改display list或mutable输入时RT可能读到混合状态。当前先push正式态、pin稳定输入、复制后续任务字段，再允许UI复用，是安全和并发兼顾，不是纯性能hack。

</details>

**Q4 [L4]：画完了却没上屏，可以列哪些不矛盾的情况？**

<details>
<summary>参考思路</summary>

buffer被更晚帧替换/丢弃；窗口hidden/alpha0/完全遮挡；acquire fence没完成；事务ready/同步会合延迟；fallback没有真正提交正常buffer。甚至收到release也不证明曾可见，因为从未显示的buffer也必须回收。按身份和阶段取证才能区分。

</details>

**Q5 [L5]：staging像WAL吗，BLAST只是另一份包装吗？**

<details>
<summary>参考思路</summary>

staging像先记录变更再交给执行者，可以帮助理解录制/同步，但没有磁盘持久、事务恢复和数据库隔离级别等WAL语义。BLAST不只是拷贝包装，它把buffer、几何、frame timeline和同步会合放到同一事务边界，并把BQ消费/背压局部化。两者分别解决线程输入一致性和跨生产者状态一致性，不能互替。

</details>

## 思想实验：分屏里一边UI卡死，另一边还会动吗

考虑两个分屏窗口。先分「同进程两个CanvasContext」与「不同进程两个RT」。同进程时，已同步且可RT独立推进的动画可能继续，但该进程UI需要新文本/布局的窗口不会自动更新；共享RT队列还可能让重图形工作影响另一个Context。不同进程时，UI与RT队列互相独立，但仍共享GPU、SF和显示资源，不能保证完全无干扰。

<details>
<summary>参考推演</summary>

列出依赖：窗口A是否需要UI重录？其动画是否RT-only？窗口B的RT是否同一进程？是否同一显示同步组？GPU和release背压是否共享？如果A只是UI逻辑死循环、正式树纯属性动画已提交，B不同进程仍可正常生产；如果共享RT正阻塞dequeue/future，两个Context也会被影响。SF仍能持续present旧buffer，不表示app产生新帧。这个实验说明线程解耦是局部，不是整个图形系统独立。

</details>

**Q6 [L6]：有人说「直接让UI queueBuffer，RenderThread和BLAST都能删」。如何反证？**

<details>
<summary>完整推理</summary>

首先必须有地方执行Skia/GPU并保护与UI可变输入的关系，删除RT会把工作和等待移回UI，不能消除。其次queueBuffer只提交内容，不替代窗口几何/转场状态的原子会合；BLAST把两者按frame和token组合，是同步语义的关键。最后即使删包装也仍需acquire/present/release同步、bufferAge补损和统计关联。能做替代设计，但必须重新实现这些职责，而不是因两个对象都「拿buffer」就认定冗余。

</details>

# 知识地图

> 一帧是UI录制staging、RT同步正式态并条件放行、绘制补损和提交、BLAST打包事务、SF合成显示及资源回收的连续协作。

1. **录制、交接、GPU、显示四件事**：两个draw、两个UI放行点、多个完成定义分别解释。
2. **dirty有当前变化与旧buffer补损**：windowDirty与实际dirty不能混，尺寸/newSurface/age0使历史失效。
3. **统计和回收双回程**：FrameCompleted/GpuCompleted不等displaypresent；release fence决定资源复用，drop也要回收。

延伸学习：[09 Layer](09_Android_Layer_概念.html)看buffer双落点和多输出；[06 圆角](06_Android_setCornerRadius_圆角实现链路.html)看透明clear/outline/自画协商；[窗口对象映射](10_Android_窗口对象映射_ViewRootImpl_WindowState.html)看VRI/WindowState；[Transition总入口](../android-transition-end-to-end-guide.html)看同步、finishDrawing与动画收尾。

# 源码路径参考

| 标准相对路径 | 关键符号/用途 |
|---|---|
| `frameworks/base/core/java/android/view/Choreographer.java` | 五档回调、FrameTimeline、doFrame |
| `frameworks/base/core/java/android/view/ViewRootImpl.java` | traversal、BBQ生命周期、reportDrawFinished、帧率投票 |
| `frameworks/base/core/java/android/view/ThreadedRenderer.java` | draw、updateRootDisplayList、Surface/opaque |
| `frameworks/base/graphics/java/android/graphics/HardwareRenderer.java` | syncAndDrawFrame、FrameRenderRequest、fence |
| `frameworks/base/graphics/java/android/graphics/FrameInfo.java` | UI13槽 |
| `frameworks/base/core/java/android/view/FrameMetrics.java` | 公开metric端点与完整timing data |
| `frameworks/base/graphics/java/android/graphics/RenderNode.java` | recording与属性入口 |
| `frameworks/base/libs/hwui/jni/android_graphics_HardwareRenderer.cpp` | JNI13槽校验/拷贝 |
| `frameworks/base/libs/hwui/renderthread/RenderProxy.cpp` | syncAndDrawFrame、RT队列fence |
| `frameworks/base/libs/hwui/renderthread/RenderThread.cpp` | frameCallback、postAt、callback仲裁、threadLoop |
| `frameworks/base/libs/hwui/renderthread/TimeLord.cpp` | vsync时间过滤/帧预算 |
| `frameworks/base/libs/hwui/renderthread/DrawFrameTask.cpp` | drawFrame、postAndWait、run、syncFrameState、双放行 |
| `frameworks/base/libs/hwui/TreeInfo.cpp` | MODE_FULL/RT_ONLY的prepareTextures初值 |
| `frameworks/base/libs/hwui/RenderNode.cpp` | prepareTreeImpl、staging push与正式树动画 |
| `frameworks/base/libs/hwui/pipeline/skia/SkiaDisplayList.cpp` | mutable image pin失败 |
| `frameworks/base/libs/hwui/renderthread/CanvasContext.cpp` | prepareTree、draw、computeDirtyRect、frame futures、SurfaceStats、ADPF |
| `frameworks/base/libs/hwui/DamageAccumulator.cpp` | 树内变换和dirty合并 |
| `frameworks/base/libs/hwui/pipeline/skia/SkiaPipeline.cpp` | 离屏layer/root绘制与nonopaque clear |
| `frameworks/base/libs/hwui/pipeline/skia/SkiaOpenGLPipeline.cpp` | FBO0、GL draw/flush/swap |
| `frameworks/base/libs/hwui/renderthread/EglManager.cpp` | beginFrame、EGL swap with damage |
| `frameworks/base/libs/hwui/pipeline/skia/SkiaVulkanPipeline.cpp` | VK frame/draw/swap |
| `frameworks/base/libs/hwui/renderthread/VulkanManager.cpp` | dequeueNextBuffer、finishFrame、sync_fd |
| `frameworks/base/libs/hwui/renderthread/VulkanSurface.cpp` | NativeWindow dequeue/presentCurrentBuffer/queue |
| `frameworks/base/libs/hwui/renderthread/ReliableSurface.cpp` | reserveNext、interceptor、fallback/error |
| `frameworks/base/libs/hwui/FrameInfo.h` | 完整24槽和时间标记 |
| `frameworks/native/libs/gui/Surface.cpp` | producer队列、frame timestamp |
| `frameworks/native/libs/gui/BLASTBufferQueue.cpp` | acquire/merge/apply、commit/complete/release双回程 |
| `frameworks/native/libs/gui/SurfaceComposerClient.cpp` | Transaction setBuffer、frame timeline、apply |
| `frameworks/native/services/surfaceflinger/SurfaceFlinger.cpp` | commit/latch/composition与统计 |
| `frameworks/base/services/core/java/com/android/server/wm/WindowState.java` | finishDrawing、sync seq、draw state |

## 变更记录

| 日期 | 版本 | 说明 |
|---|---|---|
| 2026-11-13 | v1.1 | 对照Android16修订 |
| 2026-11-23 | v1.2 | 文字整理版 |
| 2026-11-24 | v1.3 | 恢复十九组件、两驱动/仲裁、七步握手和九步draw、BLAST双回程、24槽与指标公式、八组WMS交互、API/例子/性能/问答；明确future/GPU/present边界 |

