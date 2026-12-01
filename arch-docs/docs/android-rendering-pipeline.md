---
title: "Android 渲染实现：三级 buffer、窗口管理分工、SurfaceFlinger 与 VSYNC"
date: 2026-11-27
status: 评审中
version: v1.4
author: 我
summary: "基于 AOSP Android 17 源码，自底向上拆开一帧的一生：buffer 在几个进程之间怎么流转、「三级」里的「三」由谁算出来、VSYNC 怎么把应用和 SF 两条流水线对齐、WMS / Shell / SystemUI 各管哪一段、SurfaceFlinger 一帧内部做了什么"
---

**Transition 系列总入口**：[从应用启动到动画收尾的全链路导航](android-transition-end-to-end-guide.html)。
本篇为 Android 17 的渲染全景延伸；总入口以 Android 16 普通 Transition 为主线，具体 API 与实现需区分版本。

:::: {.callout .info}
**源码基线**：Android 17。

**路径缩写**

| 缩写 | 实际路径 |
|---|---|
| `view/` | `frameworks/base/core/java/android/view/` |
| `window/` | `frameworks/base/core/java/android/window/` |
| `wm/` | `frameworks/base/services/core/java/com/android/server/wm/` |
| `shell/` | `frameworks/base/libs/WindowManager/Shell/src/com/android/wm/shell/` |
| `hwui/` | `frameworks/base/libs/hwui/` |
| `gui/` | `frameworks/native/libs/gui/` |
| `sf/` | `frameworks/native/services/surfaceflinger/` |
| `sched/` | `frameworks/native/services/surfaceflinger/Scheduler/` |
| `ce/` | `frameworks/native/services/surfaceflinger/CompositionEngine/src/` |

文中 `文件:行号` 均对应这份源码。少数行号来自 `grep` 定位、函数体未逐行核对的，统一列在文末「未验证项」。
::::

# 背景与目标

一个「界面卡了」的问题，可能卡在五个完全不同的地方：应用主线程来不及画、RenderThread 等不到空 buffer、SurfaceFlinger 合成超时、HWC 把图层退回 GPU 合成、或者窗口动画和应用出帧没对齐。想判断是哪一个，必须先清楚这条链路上**谁持有什么、谁在等谁**。

本文回答四个问题：

1. 一帧的 buffer 在几个进程之间怎么流转，**「三级 buffer」里的「三」是哪来的**；
2. VSYNC 从硬件中断到 `Choreographer#doFrame` 经过了什么，**应用和 SF 的两条流水线怎么错开**；
3. SurfaceFlinger 一帧内部的阶段划分、HWC 与 GPU 合成怎么选、fence 怎么回传；
4. WMS、SystemUI、WMShell、SurfaceFlinger **各自管哪一段**，边界切在哪个 IPC 接口上。

非目标：HWUI 内部的 RenderNode/DisplayList 录制与 Skia 绘制细节、输入分发、Vulkan 驱动细节。

# 系统上下文

四个进程、一条数据流（buffer）和一条控制流（SurfaceControl.Transaction）。

::: {.diagram caption="参与渲染的进程与模块"}
```mermaid
flowchart LR
  subgraph APP["应用进程"]
    UI["UI 线程<br/>Choreographer / ViewRootImpl"]
    RT["RenderThread<br/>HWUI + Skia"]
    BBQ["BLASTBufferQueue<br/>producer + consumer 都在本进程"]
    UI --> RT --> BBQ
  end
  subgraph SS["system_server"]
    WMS["WindowManagerService<br/>WindowContainer 容器树"]
  end
  subgraph SYSUI["SystemUI 进程"]
    SHELL["WMShell<br/>Transitions / 分屏 / PIP"]
    SUIW["SystemUI 自己的窗口<br/>shade / nav bar"]
  end
  subgraph SFP["surfaceflinger 进程"]
    TH["TransactionHandler<br/>事务队列 + 就绪判定"]
    FE["新前端<br/>LayerLifecycleManager / SnapshotBuilder"]
    CE["CompositionEngine"]
    TH --> FE --> CE
  end
  HWC["HWC / 显示控制器"]

  BBQ -->|"setBuffer 事务"| TH
  WMS -->|"层级 / 几何事务"| TH
  SHELL -->|"动画事务"| TH
  SUIW -->|"自己的 buffer"| TH
  CE --> HWC
  HWC -->|"硬件 VSYNC"| SFP
  SFP -->|"EventThread VSYNC"| UI
  SFP -->|"release fence"| BBQ
```
:::

| 角色 | 进程 | 职责 | 绝不做 |
|---|---|---|---|
| HWUI / RenderThread | 应用 | 产生像素，`queueBuffer` 出帧 | 不知道自己在屏幕哪里 |
| BLASTBufferQueue | 应用 | buffer 池与节流；把 buffer 包成事务发给 SF | 不参与合成 |
| WMS | system_server | 维护与窗口层级同构的 **SurfaceControl 容器树**，发层级 / 几何 / 可见性命令 | 不画像素、不跑窗口动画 |
| WMShell | SystemUI | 拿 leash 跑窗口过渡 / 分屏 / PIP 动画，直接向 SF 提事务 | 不改层级结构（只能动 WMS 给的 leash） |
| SurfaceFlinger | surfaceflinger | 事务排序与就绪、快照、latch buffer、合成、present、回报 fence | 不认识「窗口」「Activity」 |
| HWC | 驱动 | 硬件图层合成、产生 VSYNC 与 present fence | — |

**一句话分工**：应用管像素，WMS 管树和序，Shell 管动效，SF 管合成与时序，HWC 管上屏和节拍。

# buffer 管线与「三级 buffer」

## 现代路径：BufferQueue 两端都在应用进程

Android 17 的窗口渲染全部走 BLAST（`setBLASTLayer`）：

- `ViewRootImpl.updateBlastSurfaceIfNeeded()`（`view/ViewRootImpl.java:3065-3092`）为每个窗口 `new BLASTBufferQueue(mTag, true)`，用 `update(mSurfaceControl, w, h, format)` 把它绑到窗口的 SurfaceControl 上，再 `mSurface.transferFrom(createSurfaceWithHandle())` 把 producer 端交给 HWUI。
- native 侧 `BLASTBufferQueue::createBufferQueue()`（`gui/BLASTBufferQueue.cpp:1352-1375`）在**应用进程内部**建一条 BufferQueue，两端都不出这个进程：producer 被 `android.view.Surface` 包成 `ANativeWindow`（`gui/Surface.cpp:124-137`）交给 RenderThread 去画；consumer 是 `BLASTBufferItemConsumer`，**同样留在应用进程**。
- SF 不再是 BufferQueue 的消费端。buffer 只通过 `Transaction::setBuffer` 进入 SF（`gui/BLASTBufferQueue.cpp:667-668`）。SF 侧 `BufferLayer` / `acquireBuffer` / `updateTexImage` 这些老接口在 17 已经不存在，latch 入口只剩 `Layer::latchBufferImpl`（`sf/Layer.cpp:1506`）。

这件事很关键：**「生产者等 buffer」这个阻塞现在发生在应用进程内部**，不跨进程；而「SF 还握着几个 buffer」要靠 release 通道回传。

## slot 与状态机

slot 池上限 `NUM_BUFFER_SLOTS = 64`（`frameworks/native/libs/ui/include/ui/BufferQueueDefs.h:25`）。每个 slot 的状态不是枚举，而是三个计数 + 一个 shared 标志（`frameworks/native/include/gui/BufferSlot.h:44-52` 的原文表）：

| 状态 | mDequeueCount | mQueueCount | mAcquireCount | 含义 |
|---|---|---|---|---|
| FREE | 0 | 0 | 0 | 在池子里，谁都没拿 |
| DEQUEUED | 1 | 0 | 0 | 生产者正在往里画 |
| QUEUED | 0 | 1 | 0 | 画完排队，等消费者取 |
| ACQUIRED | 0 | 0 | 1 | 消费者（BBQ→SF）持有 |
| SHARED | any | any | any | 共享 buffer 模式 |

::: {.diagram caption="一个 slot 的生命周期与状态转移代码位置"}
```mermaid
stateDiagram-v2
    [*] --> FREE
    FREE --> DEQUEUED: "dequeueBuffer<br/>BufferQueueProducer.cpp:591"
    DEQUEUED --> QUEUED: "queueBuffer<br/>BufferQueueProducer.cpp:1083"
    DEQUEUED --> FREE: "cancelBuffer<br/>BufferQueueProducer.cpp:1329"
    QUEUED --> ACQUIRED: "acquireBuffer<br/>BufferQueueConsumer.cpp:298-301"
    QUEUED --> FREE: "新帧替换旧帧 freeQueued<br/>BufferQueueProducer.cpp:1161-1172"
    ACQUIRED --> FREE: "releaseBuffer<br/>BufferQueueConsumer.cpp:562"
```
:::

buffer 回池后唤醒阻塞的 dequeue：`BufferQueueCore::notifyBufferReleased()`（`gui/BufferQueueCore.cpp:392-394`）；BLAST 路径把这层通知换成了 eventfd 中断（见下文）。

**Android 17 变化**：64 不再是硬上限。`getTotalSlotCountLocked()`（`gui/BufferQueueCore.cpp:234-236`）现在返回 `mAllowExtendedSlotCount ? mMaxBufferCount : 64`，扩展的入口是 `extendSlotCountLocked()`（`:270-286`）。而且默认就是开着的：`ConsumerBase` 构造时对所有消费者调 `allowUnlimitedSlots(true)`（`gui/ConsumerBase.cpp:116-119`）；`Surface` 构造时再把 producer 的 slot 配置镜像到本地（`gui/Surface.cpp:173-189`）。

## 「三」是算出来的，不是写死的

总 buffer 数公式在 `gui/BufferQueueCore.cpp:260-267`：

```cpp
// BufferQueueCore::getMaxBufferCountLocked()
int maxBufferCount = mMaxAcquiredBufferCount + mMaxDequeuedBufferCount +
        ((mAsyncMode || mDequeueBufferCannotBlock) ? 1 : 0);
maxBufferCount = std::min(mMaxBufferCount, maxBufferCount);
```

即 **生产者能同时持有的（dequeued）+ 消费者能同时持有的（acquired）**，两端各自设定：

| 数 | 谁设 | 典型值 | 代码位置 |
|---|---|---|---|
| `mMaxAcquiredBufferCount` | **SurfaceFlinger 算、BBQ 查询** | 2（60/90/120Hz 常见） | `gui/BLASTBufferQueue.cpp:207-208` |
| `mMaxDequeuedBufferCount` | **HWUI** 按 `min_undequeued + 2` 设 | 2 | `hwui/renderthread/CanvasContext.cpp:213-214` |
| async / cannotBlock 的 +1 | BufferQueue 自身策略 | 0（窗口路径阻塞型） | `gui/BufferQueueCore.cpp:238-245` |

SF 侧的计算是整篇文档里最值得记住的一段（`sf/SurfaceFlinger.cpp:9312-9320`）：

```cpp
int SurfaceFlinger::calculateMaxAcquiredBufferCount(Fps refreshRate,
                                                    std::chrono::nanoseconds presentLatency) {
    int64_t pipelineDepth = presentLatency.count() / refreshRate.getPeriodNsecs();
    if (presentLatency.count() % refreshRate.getPeriodNsecs()) {
        pipelineDepth++;
    }
    const int64_t maxAcquiredBuffers =
            std::min(pipelineDepth - 1, maxAcquiredBuffersOpt.value_or(pipelineDepth - 1));
    return std::max(minAcquiredBuffers, maxAcquiredBuffers);
}
```

而 `presentLatency` 正是 VSYNC 那一节的两个 workDuration 之和（`sf/SurfaceFlinger.cpp:9354-9358`）：

```cpp
int SurfaceFlinger::getMaxAcquiredBufferCountForRefreshRate(Fps refreshRate) const {
    const auto vsyncConfig = mScheduler->getVsyncConfigsForRefreshRate(refreshRate).late;
    const auto presentLatency = vsyncConfig.appWorkDuration + vsyncConfig.sfWorkDuration;
    return calculateMaxAcquiredBufferCount(refreshRate, presentLatency);
}
```

:::: {.callout .ok}
**结论**：buffer 的级数 = ⌈（应用预算 + SF 预算）/ VSYNC 周期⌉ 这个「流水线深度」减一，再加上生产者侧的 dequeued 上限。

默认偏移、60Hz 下实测（`dumpsys SurfaceFlinger --vsync`，见下节「实测对照」）：`appWorkDuration = 16.67ms`（一个周期）、`sfWorkDuration = 15.67ms`（周期 − 1ms）⇒ `presentLatency = 32.34ms` ⇒ `pipelineDepth = ⌈32.34/16.67⌉ = 2` ⇒ `maxAcquired = pipelineDepth − 1 = 1`。
生产者侧 HWUI 设 `min_undequeued(=1) + 2 = 3` 个 buffer，换算成 `maxDequeued = 2`。**1 个 acquired + 2 个 dequeued = 3**，这就是「三级 buffer」；BBQ 的 extra-acquire 豁免允许瞬时再多握一个（`gui/BufferQueueConsumer.cpp:104-115`）。
预算变大（early 偏移、厂商改 `debug.sf.*.duration`）或刷新率升高到两个周期装不下这段时延时，深度升到 3，就变成四级。
**源码里没有任何常量叫 3。**
::::

其他与数量相关的细节：

- BBQ 默认 `mProducer->setMaxDequeuedBufferCount(2)`（`gui/BLASTBufferQueue.cpp:223`，注释说「安全默认值，多数生产者会覆盖」），HWUI 随后按 `min_undequeued_buffers + 2` 覆盖（`hwui/renderthread/CanvasContext.cpp:202-215`，`setupPipelineSurface` 在 `:332-338` 调用）。
- 允许多握一个：`BLASTBufferQueue::createBufferQueue` 调 `setAllowExtraAcquire(true)`（`gui/BLASTBufferQueue.cpp:1370`），`acquireBuffer` 的上限检查据此放宽到 `mMaxAcquiredBufferCount + 1`（`gui/BufferQueueConsumer.cpp:104-115`）——让消费者先拿新 buffer 再还旧 buffer。
- BBQ 自己还有道软闸：`mNumAcquired >= mMaxAcquiredBuffers + 2` 就不再 acquire（`gui/BLASTBufferQueue.cpp:578-581`）。
- 上限钳制 `MAX_MAX_ACQUIRED_BUFFERS = NUM_BUFFER_SLOTS - 2 = 62`（`frameworks/native/include/gui/BufferQueueCore.h:75`）。
- 刷新率切换瞬间会临时多握：`numPendingBuffersToHold = max(0, mMaxAcquiredBuffers - mCurrentMaxAcquiredBufferCount)`（`gui/BLASTBufferQueue.cpp:507-508`），防止降帧率时闪烁。

### 为什么生产者侧非得是 2：CPU/GPU 不能等 SF

把一帧摊到时间轴上看就清楚了。`maxDequeued = 2` 的直接效果是**把队列总量从 2 抬到 3**（`maxBufferCount = maxAcquired + maxDequeued`），于是「生产者手上一块 + 队列里一块 + SF 手上一块」能同时存在；生产者不必等 SF 还 buffer 就能开下一帧。

```
       Vsync N                  Vsync N+1                Vsync N+2
          │                        │                        │
 app      │                        │                        │
   CPU ───┤[录第 N 帧指令]          │[录第 N+1 帧指令]        │
   GPU    └─【Buffer 1】[==== 渲染第 N 帧（慢）====]──> queue │
          │                        └─【Buffer 2】[== 渲染 N+1 ==]──> queue
          │                        ▲
          │          此刻管线里三块都在用：Buffer 1 已 queue（GPU 可能
          │          还在写，由 fence 代表）、Buffer 2 被 CPU 录制中、
          │          另一块在 SF 手上。总量 < 3 就必须等 release
          │                        │                        │
 SF       │                        │[latch N + 合成]         │[latch N+1 + 合成]
   acquired                        └─【Buffer 1】被 SF 持有    └─【Buffer 2】被 SF 持有
          │                        │                        │
 屏幕     │                        │                        │ 第 N 帧上屏
          │                        │                        │
 合计     1 块在录(DEQUEUED) + 1 块排队(QUEUED，GPU 可能仍在写) + 1 块在 SF(ACQUIRED) = 3
```

三块的角色在任意时刻是轮换的，不存在「第 3 块专门干什么」：

| 时刻 | Buffer 1 | Buffer 2 | Buffer 3 |
|---|---|---|---|
| t0 | app 正在画（DEQUEUED） | 已 queue，等 SF（QUEUED） | SF 正在合成（ACQUIRED） |
| t1（SF present 完，release 回来） | app 画完，queue 出去（QUEUED） | SF 合成（ACQUIRED） | 回池（FREE）→ 被 app dequeue |

如果只给 2 块：SF 一旦握住一块，app 就只剩一块，CPU 录完指令要等 GPU 画完、GPU 画完要等 SF 还回来——**任意一环抖动直接变成掉帧**。给 3 块，GPU 的抖动被「多出来的那一块」吸收掉，代价是多一块显存和多一帧延迟。这就是「三级缓存」真正买到的东西：**用延迟换抗抖动**。

### 定格一瞬间：三块 buffer 各在谁手里

把上面那张时间轴在某个瞬间切一刀，三块 buffer 的「归属 / 状态 / 名额 / 谁在动它的像素 / 被哪条 VSYNC 驱动」是五件独立的事：

| 这块内存 | 在哪个进程 | slot 状态 | 占谁的名额 | 此刻谁在操作像素 | 时间上听谁的 | 代码位置 |
|---|---|---|---|---|---|---|
| **Buffer A**<br/>（正在录第 N+2 帧） | App | `DEQUEUED` | `maxDequeued` | **CPU**：UI 线程 measure/layout/draw 录 DisplayList，RenderThread 翻译成 GL/VK 指令 | `VSYNC-app`，预算 `appWorkDuration` | `gui/BufferQueueProducer.cpp:591` |
| **Buffer B**<br/>（第 N+1 帧，像素没写完） | App（已入队，SF 还没取） | `QUEUED` | 总量里的一块（已不占 dequeued） | **GPU** 异步写，进度由 acquire fence 代表 | 不听任何 VSYNC：`queueBuffer` 不等 GPU | fence 存 slot `:1082`；Vulkan 显式传 semaphore fd `hwui/renderthread/VulkanSurface.cpp:518-520` |
| **Buffer C**<br/>（第 N 帧，正在合成/上屏） | SF | `ACQUIRED` | `maxAcquired` | **SF 主线程 (CPU)** 写 HWC 命令；**HWC / 显示控制器**扫出；只有 client composition 才回到 GPU | `VSYNC-sf`，预算 `sfWorkDuration` | `gui/BLASTBufferQueue.cpp:596-599`、`sf/Layer.cpp:1506`、`ce/OutputLayer.cpp:1072` |

:::: {.callout .warn}
**两处容易画错的地方**：

1. **「GPU 正在渲染的那块还占着 dequeued 名额」只在 `queueBuffer` 之前成立。** HWUI 的 `swapBuffers` 正常**不等 GPU**——`EglManager::swapBuffers`（`hwui/renderthread/EglManager.cpp:621-629`）只有在调试开关 `Properties::waitForGpuCompletion` 打开时才调 `fence()` 阻塞等待（`:648-651`）；默认直接 `eglSwapBuffersWithDamageKHR`。`queueBuffer` **必须**带一个 acquire fence，传 NULL 直接报错（`gui/BufferQueueProducer.cpp:988-1003`），fence 存进 slot（`:1082`）。
   ⇒ **slot 状态跑在像素前面**：QUEUED、甚至 ACQUIRED 的时候，GPU 可能还在往里写。谁来兜？SF 的事务就绪过滤（`sf/SurfaceFlinger.cpp:5357-5475`）和 `Layer::latchBufferImpl` 的 `fenceHasSignaled()`（`sf/Layer.cpp:1518-1523`）会把帧推到下一帧；真到了 HWC，fence 直接交给硬件去等（`ce/OutputLayer.cpp:1072`）。
2. **名额是「总量」，状态在三块之间漂移。** `maxBufferCount = maxAcquired + maxDequeued (+1 async)`（`gui/BufferQueueCore.cpp:260-267`）是一个总数，没有哪块被钉死在某个状态。`maxDequeued` 从 1 抬到 2 的真实效果是**把总量从 2 抬到 3**，于是「生产者手上一块 + 队列里一块 + SF 手上一块」能同时存在；若总量只有 2，生产者必须等 SF release 才能开下一帧——那就是双缓冲。
::::

四个执行者、三次交接、谁在等谁：

```
   ┌─ App 进程 ─────────────────────────────────────────┐
   │ UI 线程 (CPU)      RenderThread (CPU)      GPU     │
   │  measure/layout  ─> 翻译 GL/VK 指令  ─> 异步画像素  │
   │  听 VSYNC-app        dequeueBuffer         (不听表) │
   │                      queueBuffer + fence           │
   └───────────────────────────┬────────────────────────┘
                               │ ①出帧：buffer + fence 进 BufferQueue
                               ▼
                     BLASTBufferQueue（仍在 App 进程）
                               │ ②acquire 后包成 setBuffer 事务 → binder
                               ▼
   ┌─ SF 进程 ──────────────────────────────────────────┐
   │ SF 主线程 (CPU)：就绪判定 → latch → 写 HWC 命令      │
   │ 听 VSYNC-sf                                        │
   │ GPU 只在 HWC 退层时参与（client composition）        │
   └───────────────────────────┬────────────────────────┘
                               │ ③present：HWC / 显示控制器扫出
                               ▼
                      屏幕（第 N 帧可见）
          present fence ──> 回去校准 VSYNC 模型
          release fence ──> 回去把 slot 变 FREE
```

| 等待关系 | 谁在等 | 等什么 | 机制 |
|---|---|---|---|
| CPU 等空 buffer | RenderThread | slot 回 FREE | `dequeueBuffer` 阻塞（`gui/BufferQueueProducer.cpp:438`），BLAST 下是可中断 epoll（`gui/BLASTBufferQueue.cpp:1307-1342`） |
| SF 等 GPU | SF 主线程 | acquire fence signal | 事务延后（`sf/SurfaceFlinger.cpp:5357-5475`）、latch 前再查（`sf/Layer.cpp:1518-1523`） |
| HWC 等 GPU | 显示硬件 | acquire fence signal | fence 随 buffer 写进 HWC（`ce/OutputLayer.cpp:1072`），由硬件等，**不占 CPU** |
| App 等 SF 还 buffer | RenderThread | release fence + 新名额 | `BufferReleaseChannel`（`sf/Layer.cpp:711-739`） |
| VSYNC 模型等硬件 | `VSyncPredictor` | present fence | `sched/VSyncReactor.cpp:55-88` |

**串起来看**：CPU 和 GPU 之间靠 **buffer 块数**解耦（多一块就多一层缓冲），App 和 SF 之间靠 **VSYNC 偏移 + fence**解耦（偏移决定谁几时开工，fence 决定像素到底写完没有）。两套解耦机制共用同一个 `presentLatency`：它既是 app 的提前唤醒量，也是算 buffer 级数的输入。**改任何一个，另一个一定跟着动。**

## 三个别混的「大小」

「三级缓存」、「BufferQueue 多大」、「一块 buffer 多大」是三件完全不同的事，混着说必然得出错误结论：

| 概念 | 是什么 | 谁决定 | 参考取值 |
|---|---|---|---|
| **级数**（triple buffering） | 同一时刻在管线里周转的 buffer **块数** | `maxDequeued`（HWUI）+ `maxAcquired`（SF 按流水线深度算） | 2 + 1 = **3** |
| **BufferQueue 容量** | slot **槽位**数组长度，上限而非实际分配量 | `NUM_BUFFER_SLOTS = 64`（`libs/ui/include/ui/BufferQueueDefs.h:25`），17 起可经 `extendSlotCountLocked` 扩展（`gui/BufferQueueCore.cpp:270-286`）；实际可用上限是 `getMaxBufferCountLocked()`（`:260-267`） | 槽位 64，实际参与周转 3 |
| **单块 buffer 字节数** | 一块 `GraphicBuffer` 占的显存 | 宽高来自 `mSurfaceSize`、格式来自 `mWindowAttributes.format`，经 `BLASTBufferQueue::update` 下发（`view/ViewRootImpl.java:3083-3084` → `gui/BLASTBufferQueue.cpp:273/280/313`）；gralloc 分配时返回 **stride** | 见下 |

:::: {.callout .info}
**slot ≠ 内存**。64 个 slot 只是数组长度；真正 `createGraphicBuffer` 发生在 `dequeueBuffer` 里某个 slot 被标成 `BUFFER_NEEDS_REALLOCATION`（`gui/BufferQueueProducer.cpp:626/672`）之后。所以「队列容量 64」不代表占 64 块显存，稳态下只有 3 块。
::::

单块大小的链路：

- 格式：BBQ 默认 `PIXEL_FORMAT_RGBA_8888`（`gui/BLASTBufferQueue.cpp:232`），`update()` 发现格式变了才改消费端默认格式（`:278-280`）。窗口侧「永远 32 位」是写死的注释（`view/ViewRootImpl.java:4005-4007`：*windows are now always 32 bits by default*）。
- 尺寸：`update()` 把 `mRequestedSize` 写成消费端默认 buffer 尺寸（`:313`），BufferQueue 自己的默认值只是 1×1（`gui/BufferQueueCore.cpp:115-116`）。
- 真实分配：`GraphicBuffer::initWithSize`（`libs/ui/GraphicBuffer.cpp:246`）→ gralloc，**返回的 `stride` 可能大于 width**（对齐要求）。所以字节数是 `stride × height × bytesPerPixel`，不是 `width × height × 4`。
- 尺寸或格式一变，老 buffer 在下次 dequeue 时被判定需要重分配（`BUFFER_NEEDS_REALLOCATION`）——这就是窗口尺寸动画期间显存会抖、`dequeueBuffer` 偶尔变慢的原因。

算例（实测的模拟器窗口 1408×792、RGBA_8888，假设 stride 对齐后仍为 1408）：单块 ≈ 1408 × 792 × 4 B ≈ **4.26 MiB**，三块 ≈ **12.8 MiB**——这是**每个有自己 BBQ 的 surface**的开销，所以一个 Activity 里多挂几个 SurfaceView 很快就是几十 MB。（纯算术推导，未读 gralloc 实际 stride。）

## 一帧出去、一帧回来

::: {.diagram caption="BLAST 路径下一帧的出帧与 release 回传"}
```mermaid
sequenceDiagram
  autonumber
  participant RT as RenderThread
  participant P as BufferQueueProducer
  participant C as BLASTBufferItemConsumer
  participant BBQ as BLASTBufferQueue
  participant SF as SurfaceFlinger
  RT->>P: dequeueBuffer<br/>BQP.cpp:462
  Note over P: 无空 slot 时阻塞<br/>BQP.cpp:372-373 / 438
  RT->>RT: Skia 绘制 + eglSwapBuffers
  RT->>P: queueBuffer<br/>BQP.cpp:976
  P->>C: onFrameAvailable<br/>BQP.cpp:1269-1273
  C->>BBQ: onFrameAvailable<br/>BBQ.cpp:779-867
  BBQ->>C: acquireBuffer<br/>BBQ.cpp:596-599
  BBQ->>SF: Transaction.setBuffer + apply<br/>BBQ.cpp:667-668
  SF->>SF: 就绪判定 → latch → 合成 → present
  SF-->>BBQ: writeReleaseFence<br/>Layer.cpp:738-739
  BBQ->>C: releaseBuffer<br/>BBQ.cpp:540-549
  Note over P: slot 回 FREE，dequeue 醒
```
:::

**Android 17 变化**：老版本 `onFrameAvailable → processNextBufferLocked → acquireNextBufferLocked` 的中间层已删除，现在直连 `acquireNextBufferLocked`（`gui/BLASTBufferQueue.cpp:864`）。

release 走两条路，新路是 **BufferReleaseChannel**（`gui/BufferReleaseChannel.cpp`）：

1. BBQ 先用一条独立的 oneWay 事务，把 channel 端点交给 SF：调的是 `setBufferReleaseChannel(mSurfaceControl, mBufferReleaseProducer)`（`gui/BLASTBufferQueue.cpp:1453-1461`；SF 侧接在 `sf/SurfaceFlinger.cpp:6065-6066` → `sf/Layer.cpp:1631-1633`）。
2. SF 释放 buffer 时，`Layer::callReleaseBufferCallback`（`sf/Layer.cpp:711-739`）把 release fence **和当前刷新率下的 `currentMaxAcquiredBufferCount`** 一起写进这条 channel（`:722-723`、`:738-739`）。
3. 应用侧由 `BufferReleaseReader`（epoll + eventfd，`gui/BLASTBufferQueue.cpp:1477-1570`）读 channel，读到后回调 `releaseBufferCallbackLocked`（`:490-538`），更新 `mCurrentMaxAcquiredBufferCount`，并把 slot 还回池子。

连「dequeue 等空 buffer」这件事也被 channel 化了：`BBQBufferQueueProducer::waitForBufferRelease` 覆写（`gui/BLASTBufferQueue.cpp:1307-1342`）改用 `readBlocking`，取代了原来的条件变量；`BBQBufferQueueCore::notifyBufferReleased` 则用 eventfd 打断等待（`:1243`）。这样 buffer 因为非 release 的原因变 free 时，也能立刻把阻塞中的 dequeue 唤醒。

## 应用被 buffer 饿死：阻塞点与 Android 17 的积压恢复

阻塞点在 `BufferQueueProducer::dequeueBuffer`（`gui/BufferQueueProducer.cpp:352-446`）：

- 数量卡点：命中 `mBufferHasBeenQueued && dequeuedCount >= mMaxDequeuedBufferCount`（`:372-373`）就拿不到新 slot；
- async / cannotBlock 模式不等，直接返回 `WOULD_BLOCK`（`:434-437`）；
- 阻塞型则调 `waitForBufferRelease(lock, mDequeueTimeout)` 原地等（`:438`）。等多久由超时值决定：BBQ 先设 `INT64_MAX`（`gui/BLASTBufferQueue.cpp:200`，理由是适配层就在本进程），HWUI 再覆盖成 4 秒（`hwui/renderthread/CanvasContext.cpp:241`）。

新帧能否顶掉排队中的旧帧由 `mIsDroppable` 决定（`gui/BufferQueueProducer.cpp:1108-1116`）：async 模式、或消费者是 SF 且允许丢，就替换队尾（`:1161-1172`）。窗口路径不丢帧，所以生产太快只会堵在 dequeue——这就是 **buffer stuffing（积压）**。

:::: {.callout .warn}
积压的后果是**延迟而不是掉帧**：应用每帧都按时画完，但画的是三帧之后才上屏的内容，用户感觉「跟手性变差」。Android 17 为此新增了一条反馈回路（设计文档 `gui/BufferStuffing.md`）：
::::

```
RenderThread 阻塞在 dequeueBuffer
  → BBQBufferQueueProducer::waitForBufferRelease 记录阻塞时长   BBQ.cpp:1307-1342
  → getWaitForBufferReleaseCallback 回调                      BBQ.cpp:1337-1338 / 1448-1451
  → ViewRootImpl 注册的 mChoreographer::onWaitForBufferRelease  ViewRootImpl.java:2164-2165
  → Choreographer.onWaitForBufferRelease（> 半个 frameInterval 才算积压）  Choreographer.java:290-294
  → updateBufferStuffingState 决定 DELAY_FRAME / OFFSET / NONE  Choreographer.java:989-1072
  → doFrame 里 DELAY_FRAME 分支直接 return，主动空过一帧        Choreographer.java:1086-1101
```

空过一帧让 SF 把积压的 buffer 消费掉，之后流水线恢复到正常深度。只对**窗口根 BBQ** 做（media / camera 这类故意多排 buffer 的生产者不参与）。

**基础恢复不受 flag 控制**：`updateBufferStuffingState` 的 `else` 分支（`view/Choreographer.java:1022-1036`）只要检测到积压，就无条件延后一帧。两个 flag 只负责调策略：`bufferStuffingMultiRecovery`（`:996`）允许同一段动画里反复恢复，`bufferStuffingRecoveryThreshold`（`:1010`）给恢复延迟设上限。cp2a 下这两个 flag 都没有值文件（= DISABLED），所以**量产配置里只有「首次检测到积压时延一帧」这一次机会**。

老的 HWUI 侧跳帧逻辑 `CanvasContext::isSwapChainStuffed()`（`hwui/renderthread/CanvasContext.cpp:466-503`）已经找不到调用点，只剩诊断价值。

## SurfaceView 为什么是另一条管线

`SurfaceView` 自己建一整套层 + BBQ，与窗口根 BBQ 平行（`view/SurfaceView.java:1819-1871`）：容器层、BLAST 层（`.setBLASTLayer()` `:1838`）、Background 层，然后 `new BLASTBufferQueue(name, false /* updateDestinationFrame */)`（`:1868`）。

差异在于：它不设 `setApplyToken`；`updateDestinationFrame=false`，也就是尺寸由自己管；**不参与 buffer stuffing 恢复**；buffer 数用 BBQ 默认值，没有 HWUI 的 `setBufferCount` 干预。这解释了一个常见现象：视频 / 相机 / 游戏 SurfaceView 的出帧节奏与宿主窗口 UI 完全独立，两者只在 SF 合成时才「相遇」。

# VSYNC：一个硬件中断如何变成两条流水线

## 全链路

::: {.diagram caption="硬件 VSYNC 到 doFrame"}
```mermaid
flowchart TB
  HW["HWC vsync 中断"] --> A["SurfaceFlinger::onComposerHalVsync<br/>SurfaceFlinger.cpp:2535"]
  A --> B["Scheduler::addResyncSample<br/>→ VsyncSchedule::addResyncSample:155"]
  B --> C["VSyncReactor::addHwVsyncTimestamp<br/>VSyncReactor.cpp:155-175"]
  C --> D["VSyncPredictor::addVsyncTimestamp<br/>线性回归 slope/intercept"]
  PF["present fence 回填<br/>VSyncReactor.cpp:55-88"] --> D
  D --> E["VSyncDispatchTimerQueue<br/>按 workDuration 提前唤醒"]
  E --> F["MessageQueue 'sf' 回调<br/>MessageQueue.cpp:59"]
  E --> G["EventThread 'app' 回调<br/>EventThread.cpp:472"]
  F --> H["Scheduler::onFrameSignal<br/>commit + composite"]
  G --> I["BitTube socket → JNI"]
  I --> J["Choreographer.doFrame<br/>Choreographer.java:1074"]
  J --> K["ViewRootImpl.performTraversals"]
```
:::

| 环节 | 做什么 | 位置 |
|---|---|---|
| 硬件入口 | HWC 回调带时间戳进来，顺手通知 modulator 刷新率切换完成 | `sf/SurfaceFlinger.cpp:2535-2557` |
| 建模 | 用历史时间戳做线性回归，预测下一个 vsync | 回归推导注释 `sched/VSyncPredictor.cpp:200-221`，计算 `:266-267`，写入模型 `:279`，取值 `:287` |
| 校准 | present fence 反过来纠正模型；不被接受就要求更多样本 | `sched/VSyncReactor.cpp:55-88` |
| 分发 | 每个客户一个定时器 entry，按 `workDuration + readyDuration` 提前唤醒；实测有 `sf` / `app` / `appSf` 三个 entry | `sched/VSyncDispatchTimerQueue.cpp:289/296/334` |
| 偏移 | Early / EarlyGpu / Late 三组预算切换 | `sched/VsyncModulator.cpp:153` |
| 到应用 | EventThread 注册自己的 registration（`:321`）、`schedule`（`:596`）、分发（`:769`）→ BitTube → JNI → Choreographer | `sched/EventThread.cpp:472/530/769` |

## 预测：20 个样本的线性回归

`VsyncSchedule::createTracker`（`sched/VsyncSchedule.cpp:114-134`）：

```cpp
size_t historySize = 20;
size_t minSamples = 6;
const bool isVrr = modePtr->getVrrConfig().has_value();
const bool hasPresentFences = features.test(Feature::kPresentFences);
if (FlagManager::getInstance().use_last_vsync_predict() && isVrr && hasPresentFences) {
    historySize = 1;
    minSamples = 1;
}
```

- 默认 20 样本 / 最少 6 个才预测，离群点丢弃 20%（`kDiscardOutlierPercent`，`:130`）；绝对下限 3 个样本（`sched/VSyncPredictor.h:131`）。
- **Android 17 新增** `use_last_vsync_predict`（R/W flag，`sf/surfaceflinger_flags_new.aconfig`）：VRR 且有 present fence 的屏改成单样本模式——可变刷新率下历史样本本身没有统一周期，回归反而是噪声。
- 分发器的容差：同一次唤醒合并窗口 `kGroupDispatchWithin = 500us`，吸附到同一 vsync 的窗口 `kSnapToSameVsyncWithin = 3ms`（`sched/VsyncSchedule.cpp:140-141`）。

## 为什么应用和 SF 要错开：workDuration 而不是 phase offset

旧模型用「相位偏移」（app 比 vsync 早 X ns 唤醒），现在用「工作预算」（app 需要 Y ns 才能画完，所以提前 Y 唤醒）。`WorkDuration` 构造（`sched/VsyncConfiguration.cpp:354-361`）读 sysprop，`-1` 表示默认：

| sysprop | 默认 | 含义 |
|---|---|---|
| `debug.sf.late.app.duration` | -1 → 一个 vsync 周期 | 应用一帧的预算 |
| `debug.sf.late.sf.duration` | -1 → 周期 - 1ms | SF 合成一帧的预算 |
| `debug.sf.early.*` / `debug.sf.earlyGl.*` | 回落到 late | 早唤醒 / GPU 合成时的预算 |
| `debug.sf.hwc.min.duration` | 0 | 留给 HWC 的最小时间 |

`validateSysprops()`（`sched/VsyncConfiguration.cpp:245-263`）直接 `LOG_ALWAYS_FATAL_IF` 禁掉老的 phase-offset sysprop：**老 `PhaseOffsets` 类还在，但已不是默认路径**。

### WorkDuration 到底怎么变成唤醒时刻

这一套只有三个量：`workDuration`（我需要多久干完）、`readyDuration`（干完之后还要留多久给下游）、`lastVsync`（上次对准的 vsync）。定时器的算法就一行（`sched/VSyncDispatchTimerQueue.cpp:93-99`，最终钳制在 `:112`）：

```cpp
auto nextVsyncTime = tracker.nextAnticipatedVSyncTimeFrom(
        std::max(timing.lastVsync, now + timing.workDuration + timing.readyDuration), ...);
auto nextWakeupTime = nextVsyncTime - timing.workDuration - timing.readyDuration;
...
nextWakeupTime = std::max(now, nextVsyncTime - timing.workDuration - timing.readyDuration);
auto const nextReadyTime = nextVsyncTime - timing.readyDuration;      // :114
```

读法：**先问模型「我最早能赶上哪一个 vsync」，再往回倒算唤醒时刻。** 两类客户代入不同的值：

| 客户 | workDuration | readyDuration | 唤醒时刻 | 它对准的「vsync」语义 |
|---|---|---|---|---|
| `sf`（MessageQueue） | `sfWorkDuration` | 0（`sched/MessageQueue.cpp:140`） | 目标 vsync − sf 预算 | 这一帧要**上屏**的那个 vsync |
| `app`（EventThread） | `appWorkDuration` | `sfWorkDuration`（`sched/Scheduler.cpp:802-805`） | 目标 vsync − app 预算 − sf 预算 | 这一帧**上屏**的 vsync，而不是「下一个 vsync」 |

所以 app 的 `readyDuration` 就是「交给 SF 之后还要留给 SF 的时间」。实测 `app: workDuration 16.67ms readyDuration 15.67ms` 正是这个含义：应用在上屏前 32.34ms 被唤醒 —— 正好是 `presentLatency`，也正好是算 buffer 级数用的那个量。**同一个数，一边决定唤醒时刻，一边决定管线深度。**

两条防重复派发的修正（`sched/VSyncDispatchTimerQueue.cpp:132-157` `adjustVsyncIfNeeded`）：

- `alreadyDispatchedForVsync`：这个 vsync 已经派过了（落在 `mLastDispatchTime ± mMinVsyncDistance` 内）→ 顺延到下一个；
- `nextVsyncTooClose`：距上次派发不足一个周期 → 强制推到 `lastDispatchTime + currentPeriod`。

这就是 `mMinVsyncDistance = 3ms`（`kSnapToSameVsyncWithin`）的作用点：**把抖动吸附回同一个 vsync，而不是让一帧被派两次。**

### duration → offset：为什么预算超过一个周期要「再提前一个 vsync」

`WorkDuration::constructOffsets`（`sched/VsyncConfiguration.cpp:289-353`）每个刷新率算一份并缓存（`:55`），换算函数在 `:279-286`：

```cpp
nsecs_t sfDurationToOffset(sfDuration, vsyncDuration) {
    return vsyncDuration - sfDuration.count() % vsyncDuration;          // :280
}
nsecs_t appDurationToOffset(appDuration, sfDuration, vsyncDuration) {
    return vsyncDuration - (appDuration + sfDuration).count() % vsyncDuration;   // :285
}
```

注意两点：

1. **取模**。预算大于一个周期时，offset 只保留「周期内的那一截」，剩下的整数倍周期靠「提前若干个 vsync 唤醒」消化；`sfDuration >= vsyncDuration` 时 `sfOffset` 还要再减一个周期（`constructOffsets` 里的三元分支）。这正是流水线变深的机制——**预算越长，唤醒越早，在管线里同时存在的帧越多，需要的 buffer 越多。**
2. **`-1` 是「跟着周期缩放」**（`:291-297`）：`sfDuration = 周期 − 1ms`、`appDuration = 周期`。厂商如果把 sysprop 写成**绝对纳秒值**，刷新率一升高，预算相对周期就变长 → 深度自动变深 → buffer 变多。

三组预算由 `VsyncModulator::getNextVsyncConfigType()` 选择（`sched/VsyncModulator.cpp:153-164`）：

```cpp
if (!mEarlyWakeupRequests.empty() || mTransactionSchedule == Schedule::EarlyEnd ||
    mEarlyTransactionFrames > 0 || mRefreshRateChangePending) {
    return VsyncConfigType::Early;
} else if (mEarlyGpuFrames > 0) {
    return VsyncConfigType::EarlyGpu;
} else {
    return VsyncConfigType::Late;
}
```

触发预算切换的点：事务带 early-wakeup 标志、正在切换刷新率（`sf/SurfaceFlinger.cpp:1438` / `:2555`）、上一帧用了 GPU 合成（`:3565`）。切换之后至少维持 2 帧（`sched/VsyncModulator.h:60-61`）。窗口动画启动时 Shell 会请求 early wakeup，就是为了让 SF 在同一帧里既处理层级变化、又做合成。

一条时间线（默认预算、60Hz）：

```
         vsync N                vsync N+1              vsync N+2
            │                      │                      │
app  ───────┤ 画第 N 帧            │                      │
            │  (appWorkDuration)   │                      │
            └──> queueBuffer ──────┤                      │
                                   │ SF latch + 合成      │
                                   │  (sfWorkDuration)    │
                                   └──> HWC present ──────┤ 第 N 帧上屏
```

应用在 vsync N 被唤醒画的帧，到 vsync N+2 才上屏；流水线深度 2 ⇒ `maxAcquired = pipelineDepth - 1 = 1`。**这就是 buffer 数和 VSYNC 偏移是同一件事的两面。**

### 120Hz 下几级缓存：两种结果，取决于谁写了 sysprop

算法只有三步：**算预算 → 除周期取上整 → 减一**。

```
presentLatency = appWorkDuration + sfWorkDuration        SurfaceFlinger.cpp:9356
pipelineDepth  = ⌈presentLatency / vsyncPeriod⌉          :9314-9317
maxAcquired    = clamp(pipelineDepth − 1)                :9318-9320
总块数         = maxAcquired + maxDequeued(HWUI = 2)
```

**情形 A：sysprop 用默认 `-1`（AOSP 原样）** —— 预算随周期缩放，120Hz 周期 8.33ms：

```
appWorkDuration = 8.33ms（= 1 个周期）
sfWorkDuration  = 8.33 − 1 = 7.33ms（= 周期 − 1ms）
presentLatency  = 15.66ms
pipelineDepth   = ⌈15.66 / 8.33⌉ = 2
maxAcquired     = 2 − 1 = 1
总块数          = 1 + 2 = 3        ← 仍然是三级
```

```
   Vsync N      N+1      N+2          （120Hz，每格 8.33ms）
      │          │         │
 app  ├─8.33ms──>│         │          app 在上屏前 15.66ms 被唤醒
 SF   │          ├─7.33ms─>│          SF 在上屏前 7.33ms 被唤醒
 屏幕 │          │         │ 第 N 帧上屏
      └─ 管线里同时存在 2 帧 → 1 块给 SF、2 块给 app ─┘
```

**情形 B：厂商把预算写成绝对值**（车机上很常见，例如沿用 60Hz 的 `debug.sf.late.app.duration=16600000`、`debug.sf.late.sf.duration=15600000`）：

```
presentLatency = 16.6 + 15.6 = 32.2ms
pipelineDepth  = ⌈32.2 / 8.33⌉ = 4
maxAcquired    = 3           （若未被 ro.surface_flinger.max_acquired_buffers 压低）
总块数         = 3 + 2 = 5   ← 五级，显存 ×5/3，端到端延迟 ~4 个周期
```

:::: {.callout .warn}
**所以「120Hz 要几级」没有唯一答案**：AOSP 默认配置下 60Hz 和 120Hz 都是 3 块（因为预算按周期缩放）；一旦预算是绝对时间，刷新率翻倍就等于流水线翻深。排查高刷机型显存/延迟异常，第一件事就是 `dumpsys SurfaceFlinger --vsync` 看三个 duration 是否随刷新率变化。
::::

两个上下界 sysprop（`sf/SurfaceFlinger.cpp:435-436`、初始化 `:504-506`）：

| sysprop | 变量 | 默认 | 作用 |
|---|---|---|---|
| `ro.surface_flinger.min_acquired_buffers` | `minAcquiredBuffers` | 1 | 下界，`max()` 兜底（`:9320`） |
| `ro.surface_flinger.max_acquired_buffers` | `maxAcquiredBuffersOpt` | 无（不限） | 上界，`min()` 封顶（`:9319`）——情形 B 的省显存开关 |

另外注意取值时机：BBQ 初始化时查的是**该屏支持的最高刷新率**对应的值（`sf/SurfaceFlinger.cpp:9323-9334`），运行时每次 release 再按**当前刷新率**回传（`:9338-9352`）。所以一台 60/120 双模机，**窗口起手就按 120Hz 的深度分配 buffer**，降到 60Hz 只是减少「允许握住」的数量，不会立刻释放显存。

## 实测对照

在一台 Android 16 车机模拟器（`sdk_car_arm64`，`BP4A.251205.006`，60Hz）上 `adb shell dumpsys SurfaceFlinger --vsync` 的真实输出，用来对账上面每一个常量：

```
VSyncTracker:
	mDisplayModePtr={id=0, hwcId=0, resolution=1408x792, vsyncRate=60.00 Hz, ..., vrrConfig=N/A}
	Refresh Rate Map:
		For ideal period 16.67ms: period = 16.67ms, intercept = 0
VsyncDispatch:
	mTimerSlack: 0.50ms mMinVsyncDistance: 3.00ms
	Callbacks:
		sf:    workDuration: 15.67ms readyDuration:  0.00ms
		app:   workDuration: 16.67ms readyDuration: 15.67ms
		appSf: workDuration: 16.67ms readyDuration: 15.67ms
VsyncController:
	mInternalIgnoreFences=0 mExternalIgnoreFences=1
	mMoreSamplesNeeded=1 mPeriodConfirmationInProgress=0
```

逐条对账：

| 实测值 | 对应源码 |
|---|---|
| `mTimerSlack = 0.50ms` | `kGroupDispatchWithin = 500us`（`sched/VsyncSchedule.cpp:140`） |
| `mMinVsyncDistance = 3.00ms` | `kSnapToSameVsyncWithin = 3ms`（`:141`） |
| `sf.workDuration = 15.67ms` | `debug.sf.late.sf.duration = -1` → 周期 − 1ms（`sched/VsyncConfiguration.cpp:355`） |
| `app.workDuration = 16.67ms` | `debug.sf.late.app.duration = -1` → 一个周期（`:356`） |
| `app.readyDuration = 15.67ms` | `Scheduler::setVsyncConfig` 把 `sfWorkDuration` 当作 app 的 readyDuration（`sched/Scheduler.cpp:802-805`） |
| `presentLatency = 16.67 + 15.67 = 32.34ms` → 深度 2 → `maxAcquired = 1` | `sf/SurfaceFlinger.cpp:9354-9358` + `:9312-9320` |
| `mExternalIgnoreFences=1` | 模拟器设了 `debug.sf.vsync_reactor_ignore_present_fences=true`，present fence 校准通道被关掉（`sched/VSyncReactor.cpp:96-99`） |
| `intercept = 0` + `vrrConfig=N/A` | 固定刷新率、无抖动，回归退化成理想周期（`sched/VSyncPredictor.cpp:266-279`） |

:::: {.callout .warn}
这台是 **Android 16 车机模拟器**，不是 A17 目标机：数值用来验证模型，不能当作目标机的基线。模拟器还关掉了 present fence 校准，`VSyncReactor` 一直 `mMoreSamplesNeeded=1`，真机上这一项应为 0。
::::

## 发到应用：一次 vsync 带 7 条时间线

`EventThread::dispatchEvent`（`sched/EventThread.cpp:769`）给每个连接发事件，`generateFrameTimeline`（`:712`）一次生成 7 条候选时间线（`kFrameTimelinesCapacity = 7`，`gui/include/gui/VsyncEventData.h:32`）。生成循环在 `:717-742`：`multiplier` 从 `-kFrameTimelinesCapacity + 1`（= −6）起步，每条时间线 `deadline = preferredDeadline + multiplier * frameInterval`，`multiplier == 0` 的那条就是 `preferredFrameTimelineIndex`：

```cpp
struct FrameTimeline {
    int64_t vsyncId;
    nsecs_t deadlineTimestamp;
    nsecs_t expectedPresentationTime;
};
```

应用于是知道：这一帧的 ID、deadline、预期上屏时间，以及「如果我来不及、延后一两个 vsync 会是什么时间」。`Choreographer.doFrame` 把 `preferredFrameTimeline().vsyncId` 写进 `mFrameInfo`（`view/Choreographer.java:1185`），最终通过 `SurfaceControl.Transaction#setFrameTimelineVsync`（`view/SurfaceControl.java:5664-5670`）随事务回到 SF——SF 用它把「应用这一帧」和「SF 这一帧」在 FrameTimeline / jank 统计里串起来。

## Choreographer：一帧里的五个阶段

::: {.diagram caption="应用侧一帧的调度"}
```mermaid
sequenceDiagram
  autonumber
  participant V as ViewRootImpl
  participant CH as Choreographer
  participant DER as DisplayEventReceiver
  participant ET as EventThread
  V->>CH: postVsyncCallback<br/>CALLBACK_TRAVERSAL
  CH->>DER: scheduleVsync<br/>Choreographer.java:1287-1293
  DER->>ET: 请求下一次 vsync
  ET-->>DER: VSYNC + VsyncEventData
  DER->>CH: onVsync → sendMessageAtTime<br/>Choreographer.java:1593-1641
  CH->>CH: doFrame<br/>Choreographer.java:1074
  Note over CH: INPUT → ANIMATION → INSETS_ANIMATION<br/>→ TRAVERSAL → COMMIT<br/>Choreographer.java:1201-1211
  CH->>V: TraversalCallback.onVsync<br/>ViewRootImpl.java:11447-11449
  V->>V: performTraversals：measure / layout / draw
```
:::

- 回调顺序固定（`view/Choreographer.java:1201-1211`）：输入先于动画、动画先于布局绘制、COMMIT 收尾。
- 抖动检测（`:1125-1143`）：`jitterNanos = startNanos - frameTimeNanos`，超过一个 frameInterval 就算跳帧，跳 ≥ 30 帧（`debug.choreographer.skipwarning`）才打那句著名的 `Skipped N frames!`。
- `ViewRootImpl.scheduleTraversals()`（`view/ViewRootImpl.java:3306-3334`）先下 sync barrier 再 `postVsyncCallback`，保证 traversal 不被普通消息插队。
- **Android 17 变化**：traversal 用 `postVsyncCallback(CALLBACK_TRAVERSAL, mTraversalCallback)` 替代老的 `postCallback(Runnable)`，回调能直接拿到 `FrameData`（含帧率投票接口）。

## 帧率投票

应用不再只能在「60 还是 90」里二选一：`ViewRootImpl` 可以按内容变化投「类别」票或「具体帧率」票，两个入口是 `votePreferredFrameRateCategory`（`view/ViewRootImpl.java:14401`）和 `votePreferredFrameRate`（`:14503`）；触摸时会提升到 `FRAME_RATE_CATEGORY_HIGH_HINT`（`:14245-14261`）。投票最终经 `setFrameRateCategory` / `setFrameRate` 落到应用自己的 SurfaceControl 上（`:14278-14279`、`:14343`）。SF 侧由 `RefreshRateSelector` 汇总所有层的投票来选模式。

Android 17 新增 `Surface#setFrameRate(FrameRateParams)`（`view/Surface.java:1229`，flag `arr_setframerate_api`），可以表达「期望区间 + 源帧率」而不只是一个数，为 ARR（自适应刷新率）面板服务。

# SurfaceFlinger：一帧内部

## 阶段流水

::: {.diagram caption="SF 一帧的阶段"}
```mermaid
flowchart TB
  TX["App / WMS / Shell<br/>Transaction::apply"] -->|binder| ST["setTransactionState<br/>SurfaceFlinger.cpp:5579"]
  ST --> Q["TransactionHandler::queueTransaction<br/>无锁队列，按 applyToken 分桶"]
  Q --> FLAG["setTransactionFlags<br/>eTransactionFlushNeeded"]
  VS["VSYNC 'sf' 回调"] --> OFS["Scheduler::onFrameSignal<br/>Scheduler.cpp:411"]
  FLAG -.唤醒.-> OFS
  OFS --> CM["commit<br/>SurfaceFlinger.cpp:2996"]
  CM --> ULS["updateLayerSnapshots<br/>:2771"]
  ULS --> F1["flushTransactions<br/>就绪过滤"]
  F1 --> F2["LayerLifecycleManager<br/>合并 RequestedLayerState"]
  F2 --> F3["LayerHierarchyBuilder<br/>重建遍历树"]
  F3 --> F4["LayerSnapshotBuilder<br/>产出扁平快照"]
  F4 --> L["latchBufferImpl<br/>:2953"]
  L --> CP["composite<br/>:3330"]
  CP --> CE["CompositionEngine::present<br/>CompositionEngine.cpp:131"]
  CE --> OUT["Output::present<br/>Output.cpp:450"]
  OUT --> HWC["HWC validate / present"]
  HWC --> POST["onCompositionPresented<br/>:3775"]
  POST --> CB["回调 + release fence + FrameTimeline"]
```
:::

`Scheduler::onFrameSignal`（`sched/Scheduler.cpp:411-510`）把一帧切成两半，这是 Android 17 的 `ICompositor` 契约：

```cpp
const bool mustComposite = compositor.commit(pacesetterPtr->displayId, targets);  // :470
if (!mustComposite) { ... return {}; }
auto compositeResults = compositor.composite(pacesetterId, targeters);            // :501
```

**Android 17 变化**：`Scheduler` 直接继承 `impl::MessageQueue`（`sched/Scheduler.h:81`），老的 `INVALIDATE` / `REFRESH` 双消息模型消失，只剩单一 frame 信号 + `FrameTargeter` 决定本帧目标 vsync 与期望上屏时间。多屏时选一个 `pacesetter` 屏驱动整帧。

## 事务：排序与「这帧能不能用」

应用侧 `SurfaceComposerClient::Transaction::apply()`（`gui/SurfaceComposerClient.cpp:1150-1230`）：

- 事务按 `applyToken` 分队列，每个 token 一条 FIFO 队列（默认每进程 / 每生产者一个 token，`:1205-1207`）。**队列之间没有隐式的先后顺序**；要跨进程对齐顺序，只能靠 barrier（WAIT / SIGNAL token + 过期时间）。
- **`eSynchronous` 标志在 17 已删除**（`gui/include/gui/ISurfaceComposer.h:103-106` 只剩 `eEarlyWakeupStart` / `eEarlyWakeupEnd` / `eOneWay`）。`apply(synchronous=true)` 改成注册 `SyncCallback` 等 onTransactionCommitted（`:1152-1160`、`:1225-1228`）。

SF 这边是在 binder 线程把事务收下来的（`sf/SurfaceFlinger.cpp:5579-5771`）。收下来先组装成 `QueuedTransactionState`，里面带着 `frameTimelineInfo`、`desiredPresentTime`、barrier 信息和 `applyToken`；然后放进无锁队列（`:5734`），置起 `eTransactionFlushNeeded` 标志（`:5753`），唤醒主线程去 flush。如果事务带 early-wakeup，就顺手把刷新率直接切到最高（`:5736-5752`）。

主线程 flush 时逐条过滤（`TransactionHandler::flushPendingTransactionQueues`，`sf/FrontEnd/TransactionHandler.cpp:196-227`），`TransactionReadiness` 四态（`TransactionHandler.h:50-59`）：

| 判定 | 条件 | 代码 |
|---|---|---|
| `NotReady` | acquire fence 未 signal；或该层已有 pending buffer（backpressure，防应用无限超前） | `sf/SurfaceFlinger.cpp:5357-5475` |
| `NotReadyUnsignaled` | fence 未 signal 但满足 latch-unsignaled 策略；队列里只剩它时才破例应用 | `sf/FrontEnd/TransactionHandler.cpp:118-139` |
| `NotReadyBarrier` | barrier 的 SIGNAL 还没来、也没过期 | `sf/SurfaceFlinger.cpp:5459-5477` |
| `Ready` | `desiredPresentTime` 已到（或过期 1s 以上强行放过）、vsyncId 有效、不算「来得太早」 | `sf/SurfaceFlinger.cpp:5317-5355` |

:::: {.callout .info}
backpressure 与 buffer stuffing 是同一枚硬币：SF 这里拒收超前的帧（保持最多一帧 pending），应用那边就堵在 dequeue，于是 Choreographer 收到积压信号主动空过一帧。两端合起来才构成闭环限流。
::::

## 新前端：请求状态 / 层级树 / 快照 三层

`updateLayerSnapshots`（`sf/SurfaceFlinger.cpp:2771-2996`）的顺序本身就是前端架构：

1. `collectTransactions`（`:2782`）：把无锁队列搬进按 token 分桶的 pending 队列；
2. `addLayers` / `updateDisplayMirrors`（`:2804-2805`）：本帧新建层、镜像；
3. `flushTransactions`（`:2807`）：就绪过滤，产出可应用事务；
4. `LayerLifecycleManager::applyTransactions`（`:2824`，实现 `sf/FrontEnd/LayerLifecycleManager.cpp:253-367`）：增量合并进服务端 `RequestedLayerState`——**这是权威状态**；
5. `LayerHierarchyBuilder::update`（`:2834`）：重建遍历树（镜像 = 同一节点多个父）；
6. `LayerSnapshotBuilder::update`（`:2883`）：`tryFastUpdate`（只有 buffer 变化的快路径，`sf/FrontEnd/LayerSnapshotBuilder.cpp:387`）或全量 `updateSnapshots`（`:430`，裁剪 + Z 排序），产出扁平 `LayerSnapshot` 列表；
7. `commitChanges`（`:2989`）。

老 `Layer` 并没有消失。它保留了 buffer latch 与 callback 两项职责，通过 `mLegacyLayers` 按 `sequence` 和快照配上对（`:2827`）；合成时 `addLayerSnapshotsToCompositionArgs`（`:9560`）返回 `pair<Layer*, LayerFE*>`——**快照喂合成，老 Layer 执行 latch 和回调**。

**Android 17 新增** flag `frontend_caching_v0`：开启后 `MergeableHierarchyManager` 可跨 hierarchy 复用快照（`sf/SurfaceFlinger.cpp:9608`、`:9623`）。

## latch：buffer 正式「成为当前帧」

commit 收尾处逐层 latch（`sf/SurfaceFlinger.cpp:2948-2958`）：

```cpp
it->second->latchBufferImpl(unused, latchTime, expectedPresentTimeNs, bgColorOnly);  // :2953
newDataLatched = true;

frontend::LayerSnapshot* snapshot = mLayerSnapshotBuilder.getSnapshot(it->second->sequence);
gui::GameMode gameMode = (snapshot) ? snapshot->gameMode : gui::GameMode::Unsupported;
mLayersWithQueuedFrames.emplace(it->second, gameMode);
```

`Layer::latchBufferImpl`（`sf/Layer.cpp:1506-1563`）按顺序做四件事：先查 acquire fence 是否 signal（`:1518-1523`，没好就保持上一帧）；然后记录 latch 时间与 callback handle；再用 `gatherBufferInfo` 把几何 / 纹理填进快照；最后重算可见区域。buffer 本身不是 latch 时才进来的——它早在 `Layer::setBuffer`（`:921-1001`）就随事务写进了 `mDrawingState`。

## HWC 还是 GPU

`Output::present`（`ce/Output.cpp:494-513`）的阶段顺序值得整段记住：

```cpp
updateCompositionState();
planComposition();
writeCompositionState(refreshArgs);
setColorTransform(refreshArgs);
beginFrame();

if (outputState.usesDeviceComposition) {
    status_t status = prepareFrame();
    if (status & PRESENT_ERROR) { return; }
} else if (outputState.strategyPrediction != nullptr) {
    prepareFrameAsync();
}

devOptRepaintFlash(refreshArgs); // for testing
finishFrame(std::move(result));
presentFrameAndReleaseLayers();
```

| 阶段 | 做什么 |
|---|---|
| `writeCompositionState` | 每层 `OutputLayer::writeStateToHWC`（`ce/OutputLayer.cpp:662`）把几何、裁剪、blend、composition type（`:1080`）、`setBuffer` + acquire fence（`:1072`）写进 HWC 命令流 |
| `planComposition` / `renderCachedSets` | Planner（layer caching）把长期不动的层预渲染成缓存纹理（`ce/Output.cpp:910-919`、`:1801-1805`） |
| `prepareFrame` | `Display::chooseCompositionStrategy`（`ce/Display.cpp:248`）→ `HWComposer::getDeviceCompositionChanges`（`sf/DisplayHardware/HWComposer.cpp:537`）：优先 `presentOrValidateDisplay`（skip-validate，`:584`），否则 `validateDisplay`（`:600`）；HWC 退回的层改成 CLIENT，由 GPU 画进 client target（`HWComposer::setClientTarget`，`:525`） |
| `prepareFrameAsync` | **Android 17 新增**：不走设备合成时，把 HWC validate 丢到 `HwcAsyncWorker` 后台线程做策略预测，主线程同时开始 GPU 合成；预测一致就直接送出，不一致才回退（`ce/Output.cpp:1225-1309`） |
| `finishFrame` | GPU 合成路径：`composeSurfaces` → `RenderEngine::drawLayers`（`ce/Output.cpp:1471-1474`）→ `SkiaRenderEngine::drawLayersInternal`（`frameworks/native/libs/renderengine/skia/SkiaRenderEngine.cpp:885`） |
| `presentFrameAndReleaseLayers` | `HWComposer::presentAndGetReleaseFences`（`:658-694`）→ HWC `presentDisplay`；收 present fence 与每层 release fence，经 `LayerFE::setReleaseFence`（`sf/LayerFE.cpp:438`）交付 |

**Android 17 变化**：`RenderEngine::create` 只产出线程化实现（`frameworks/native/libs/renderengine/RenderEngine.cpp:65-70`），GPU 合成固定在独立线程。

## present 之后：fence、回调、jank

`onCompositionPresented`（`sf/SurfaceFlinger.cpp:3775-4036`，老版本叫 `postComposition`）：

1. 汇总每屏的 GPU done fence / present fence（`:3788-3829`）；
2. `mFrameTimeline->setSfPresent(...)`（`:3832`）——**在发客户端回调之前**，保证回调里的 jank 分类数据已就绪；
3. `CompositorTiming` 分发给监听者（`:3839-3863`）；
4. 逐层 `Layer::onCompositionPresented` + `releasePendingBuffer`（`sf/Layer.cpp:814-843`）把 release fence 绑进 callback 和 BufferReleaseChannel；
5. `mTransactionCallbackInvoker.sendCallbacks()`（`:3979-3980`）；
6. `mScheduler->addPresentFence`（`:3991`）——**回到 VSYNC 那一节的模型校准**。

`TransactionCallbackInvoker::sendCallbacks`（`sf/TransactionCallbackInvoker.cpp:158-290`）在 flag `fence_handling` 下不在主线程等 merged fence，把合并挪到后台线程（`:246-289`）。另外 commit 阶段就会发一次「只等提交」的回调（`sf/SurfaceFlinger.cpp:3158-3166`），对应 `Transaction#addTransactionCommittedCallback`。

# 窗口管理：WMS / Shell / SystemUI 怎么分

## 层级树：每个 WindowContainer 一个容器 surface

::: {.diagram caption="WMS 容器树与 SurfaceControl 的对应"}
```mermaid
flowchart TB
  RWC["RootWindowContainer<br/>没有 surface"] --> DC["DisplayContent<br/>主 surface + setLayerStack"]
  DC --> WM1["WindowedMagnification"]
  DC --> OV["Overlay 层组<br/>Display / Input / A11y"]
  WM1 --> HDC["HideDisplayCutout → OneHanded<br/>→ FullscreenMagnification"]
  HDC --> LEAF["DisplayArea.Tokens<br/>Leaf:min:max 按 layer 区间"]
  LEAF --> TDA["TaskDisplayArea"]
  TDA --> TASK["Task"]
  TASK --> AR["ActivityRecord"]
  AR --> WS["WindowState<br/>容器 surface"]
  WS --> APPSC["应用自建 buffer SurfaceControl<br/>被 reparent 到这里"]
  LEAF --> IME["ImeContainer"]
```
:::

- 树形在 `wm/DisplayAreaPolicyBuilder.java:124-136` 的 javadoc 里写得最清楚；feature 按 `maxWindowLayerCount` 展开成 `Leaf:min:max`（`:526-586`、`:1035-1038`）。
- 窗口类型 → layer 数值：`frameworks/base/services/core/policy/WindowManagerPolicy.java:523-633`（STATUS_BAR=15、NOTIFICATION_SHADE=17、NAVIGATION_BAR=24、NAVIGATION_BAR_PANEL=25、INPUT_METHOD=13、APPLICATION_OVERLAY=11、POINTER=35…），常量 `APPLICATION_LAYER=2`、`TYPE_LAYER_MULTIPLIER=10000`（`view/WindowManagerPolicyConstants.java:192`、`:220`）。
- surface 的父子关系靠两个递归建立：`WindowContainer.makeSurface`（`wm/WindowContainer.java:2565-2567`）向上问父节点；父节点用 `makeChildSurface`（`:2574-2579`）`.setParent(mSurfaceControl)` 把孩子挂上。真正挂树的时机是 `onParentChanged` → `createSurfaceControl`（`:686`、`:700-704`）。
- Z 序由 `assignLayer` / `assignChildLayers`（`:2616`、`:2700-2703`）写进 sync transaction，且受 `mTransitionController.canAssignLayers` 门控——**过渡播放期间禁止改层**。
- `DisplayContent` 的 surface 直接 `setLayerStack` 绑到 SF 的 display，并建一组 overlay 容器层（`wm/DisplayContent.java:1686-1697`）：Display Overlays / Input Overlays / Accessibility Overlays，层号分别 `MAX_VALUE`、`MAX_VALUE-1`、`MAX_VALUE-2`。
- `RootWindowContainer` **没有** surface。

## Android 17 的所有权变更：use_client_surface

老版本：WMS 建窗口 surface，再把句柄拷回应用。Android 17（flag `use_client_surface`，**量产渠道 cp2a 为 ENABLED / READ_ONLY**，即编译期固定开启）反过来：

```
ViewRootImpl.performTraversals            view/ViewRootImpl.java:4241
→ relayoutWindow                          :10191
→ updateSurfaceControl                    :10108-10133
→ createSurfaceControl                    :10083  （NOT_ADD_TO_ROOT + setBLASTLayer）
→ binder Session.relayout2                wm/Session.java:301-307
→ WMS.relayoutWindow                      wm/WindowManagerService.java:2548
→ WindowState.setClientSurface            wm/WindowState.java:3412-3447
   mWinAnimator.mSurfaceControl = ...; getPendingTransaction().reparent(surface, mSurfaceControl);  // :3431-3433
```

应用自建的 buffer 层带 `NOT_ADD_TO_ROOT`（不自动挂父），由 WMS reparent 到 `WindowState` 的容器 surface 之下。服务端老路径已判死刑：`WindowStateAnimator.createSurfaceLocked()` 在 flag 开启时直接 `Slog.e("No longer create client surfaces on the server side")` 返回 null（`wm/WindowStateAnimator.java:287-291`）。`WindowSurfaceController.java` **已从 wm 目录删除**，逻辑并入 `WindowStateAnimator`。

:::: {.callout .ok}
**像素层归应用，容器层归 WMS**。这让「谁能改这一层」变得清晰：应用只能往自己的层塞 buffer，位置 / 层级 / 可见性永远由 WMS 说话。
::::

## 同帧：BLASTSyncEngine + SurfaceSyncGroup

窗口变大的同一帧里必须同时生效两件事：WMS 改几何、应用交一张新尺寸的 buffer。否则就是一帧的黑边或拉伸。

- 服务端由 `BLASTSyncEngine`（`wm/BLASTSyncEngine.java`）负责：`startSyncSet`（`:498-509`）开一组，`addToSyncSet` 把参与者加进来，`setReady`（`:559-560`）标记就绪；等所有参与者都 draw 完，它把各家的层级事务合并成一个，回调 `mListener.onTransactionReady(mSyncId, merged)`（`:290-292`）。
- 应用侧由 `SurfaceSyncGroup`（`window/SurfaceSyncGroup.java`）承担。`ViewRootImpl` 手里有两个：一个是 WMS 请求的 `mWmsRequestSyncGroup`（`view/ViewRootImpl.java:5014-5032`，完成后经 `finishDrawing` 回传 `:5844-5848`）；另一个是自己的 `mActiveSurfaceSyncGroup`（`:1175-1184`，在 `performDraw` 时用 `:4903`）。

两者合起来保证：**层级操作和 buffer 落在 SF 的同一个 transaction 里原子生效。**

## Shell：leash 与 Transition

Shell 代码跑在 **SystemUI 进程**（`packages/SystemUI/src/com/android/systemui/wmshell/WMShell.java:89-99`），通过 `IWindowOrganizerController`（`window/IWindowOrganizerController.aidl`：`applyTransaction:40`、`applySyncTransaction:51`、`startNewTransition:60`、`finishTransition:74`、`registerTransitionPlayer:92`）和 WMS 对话。

它能动的只有 WMS 交给它的 **leash**，两种：

1. **task leash**：`TaskOrganizerController.prepareLeash`（`wm/TaskOrganizerController.java:121-123`）用 `new SurfaceControl(task.getSurfaceControl(), reason)` 造出来——它只是**同一个层的句柄副本，不是新层**。注册时它随 `TaskAppearedInfo` 发回给 Shell（`:537-565`），Shell 侧的接入口是 `ShellTaskOrganizer.onTaskAppeared`（`shell/ShellTaskOrganizer.java:984-991`）。
2. **动画 leash**：`SurfaceAnimator.createAnimationLeash`（`wm/SurfaceAnimator.java:182-189`、`:403-407`）新建一个容器层，把要做动画的对象 reparent 进去；从这以后，`setLayer` 会优先打到 leash 上（`:246-257`）。

::: {.diagram caption="打开一个应用：WMS 收集、Shell 播放、事务回流"}
```mermaid
sequenceDiagram
  autonumber
  participant WMS as WMS / TransitionController
  participant SE as BLASTSyncEngine
  participant SH as Shell Transitions
  participant H as DefaultTransitionHandler
  participant SF as SurfaceFlinger
  WMS->>WMS: createTransition<br/>TransitionController.java:408-420
  WMS->>SE: startCollecting<br/>Transition.java:861-872
  WMS->>SH: requestStartTransition<br/>TransitionController.java:1060
  WMS->>SE: collect 参与者<br/>Transition.java:903
  SE-->>WMS: onTransactionReady 合并事务<br/>Transition.java:2034 / 2097
  WMS->>SH: onTransitionReady + info<br/>+ startT / finishT<br/>Transition.java:2260-2261
  SH->>H: startAnimation<br/>Transitions.java:1068-1069
  H->>SF: startTransaction.apply<br/>DefaultTransitionHandler.java:676
  loop 每帧
    H->>SF: 驱动 leash 的事务
  end
  H-->>SH: onTransitionFinished<br/>:713
  SH->>SF: fullFinish.apply<br/>Transitions.java:1303-1305
  SH->>WMS: finishTransition<br/>Transitions.java:1306
  WMS->>WMS: 参与者 reparent 回原层级<br/>Transition.java:1317-1331
```
:::

要点：

- 动画帧**不经过 WMS**。Shell（或 RemoteTransition 下的应用进程，`shell/transition/RemoteTransitionHandler.java:215`）直接向 SF 提事务，只有开始 / 结束的状态同步走 binder。
- 过渡期间 WMS 不许改层（`canAssignLayers`），避免和 Shell 的动画抢同一层的 Z 序。
- **Android 17 变化**：`AppTransition.java` **已删除**，`overridePendingAppTransitionRemote` 等成了 no-op stub（`wm/WindowManagerService.java:3613-3622`，TODO b/365884835）；旧 `AppTransitionListener` 由 `TransitionController.registerLegacyListener` 桥接（`wm/TransitionController.java:296`、`:1642-1644`）。flag `fallback_transition_player`（cp2a ENABLED / READ_ONLY）让没有 Shell 注册时 WMS 用内置 `LocalTransitionPlayer` 兜底（`:2186-2190`）。**Shell Transitions 是唯一的窗口过渡框架。**

## SystemUI 自己的窗口：没有特权，只有高层号

| 组件 | 窗口类型（layer） | 位置 |
|---|---|---|
| 通知栏 + 状态栏 | `TYPE_NOTIFICATION_SHADE`（17） | `packages/SystemUI/.../shade/NotificationShadeWindowControllerImpl.java:302-316`；状态栏视图挂在 shade 窗口里，**没有独立 TYPE_STATUS_BAR 窗口** |
| 导航栏 | `TYPE_NAVIGATION_BAR`（24） | `packages/SystemUI/.../navigationbar/NavigationBar.java:720-723`、`:1837-1841` |
| 屏幕装饰（挖孔 / 圆角 / 隐私点） | `TYPE_NAVIGATION_BAR_PANEL`（25） | `packages/SystemUI/.../ScreenDecorations.java:949-972` |

它们都走 `WindowManager.addView` + `ViewRootImpl` + BLAST，和普通应用窗口**同一条管线**。SystemUI 的「额外渲染权」完全来自它同时宿主 Shell（拿 leash）——`ScreenDecorations` 里 grep 不到任何 `SurfaceControl` 直接操作。

# 四条线怎么合成一条

把前面四节串起来，一帧的因果链：

1. **HWC vsync** → `VSyncPredictor` 建模 → `VSyncDispatchTimerQueue` 按 `appWorkDuration` 提前唤醒应用、按 `sfWorkDuration` 提前唤醒 SF；
2. 应用 `doFrame`：动画 → 布局 → 绘制 → RenderThread `queueBuffer`；没有空 buffer 就堵在 dequeue；
3. BBQ `acquireBuffer` 后把 buffer 包成事务 + 应用的 `vsyncId` 发给 SF；
4. SF 在自己的 vsync 上 flush 事务（fence 未 signal / 超前的会被推到下一帧）→ latch → 快照 → HWC 或 GPU 合成 → present；
5. present fence 回到 `VSyncReactor` 校准模型；release fence 经 BufferReleaseChannel 回到 BBQ，顺带告诉它「当前刷新率下你该握几个 buffer」；
6. 窗口结构变化（打开、旋转、分屏）时，WMS 把层级事务和应用的下一帧 buffer 锁进同一个 transaction；动画帧由 Shell 直接提交。
7. 流水线深度（= buffer 级数）由第 1 步的两个预算决定；积压由第 2 步的阻塞时长反馈给 Choreographer 主动空帧。

**所以「三级 buffer / 窗口分工 / SurfaceFlinger / VSYNC」不是四个话题，而是同一个闭环的四个切面：VSYNC 定预算，预算定 buffer 数，buffer 数定延迟，延迟超标由 backpressure 和空帧拉回来。**

# Android 17 变化清单

| # | 变化 | 证据 |
|---|---|---|
| 1 | `use_client_surface`：应用自建窗口 buffer SurfaceControl，WMS 只 reparent | `view/ViewRootImpl.java:10083`、`wm/WindowState.java:3431-3433`、`wm/WindowStateAnimator.java:287-291` |
| 2 | `WindowSurfaceController.java` 删除，并入 `WindowStateAnimator` | 目录中已不存在 |
| 3 | `AppTransition.java` 删除；Shell Transitions 成唯一过渡路径，`fallback_transition_player` 兜底 | `wm/WindowManagerService.java:3613-3622`、`wm/TransitionController.java:2186-2190` |
| 4 | BBQ 的 `mMaxAcquiredBuffers` 改为向 SF 运行时查询（原先硬编码 2） | `gui/BLASTBufferQueue.cpp:207-208`、`sf/SurfaceFlinger.cpp:9322-9336` |
| 5 | BufferReleaseChannel：release fence + `currentMaxAcquiredBufferCount` 走独立通道；dequeue 等待改为可中断 epoll | `gui/BLASTBufferQueue.cpp:1307-1342`、`sf/Layer.cpp:711-739` |
| 6 | buffer stuffing 恢复：RenderThread 阻塞时长反馈 Choreographer，主动空帧 | `gui/BufferStuffing.md`、`view/Choreographer.java:989-1072` |
| 7 | slot 池可扩展，64 变成「未启用扩展时的默认」 | `gui/BufferQueueCore.cpp:234-236`、`:270-286` |
| 8 | `processNextBufferLocked` 删除，`onFrameAvailable` 直连 `acquireNextBufferLocked` | `gui/BLASTBufferQueue.cpp:864` |
| 9 | SF 侧 `BufferLayer` / `updateTexImage` / `acquireBuffer` 消失，buffer 只经事务进入 | `sf/Layer.cpp:1506` |
| 10 | `eSynchronous` 事务标志删除，同步语义改为 committed 回调 | `gui/include/gui/ISurfaceComposer.h:103-106` |
| 11 | `Scheduler` 继承 `MessageQueue`，`INVALIDATE/REFRESH` 消失，单一 `onFrameSignal` + `FrameTargeter` | `sched/Scheduler.h:81`、`sched/Scheduler.cpp:411` |
| 12 | `postComposition` 更名 `onCompositionPresented` 并吸收 fence 汇总 | `sf/SurfaceFlinger.cpp:3775` |
| 13 | 合成策略预测：非设备合成时 HWC validate 放后台线程，与 GPU 合成并行 | `ce/Output.cpp:1225-1309` |
| 14 | `use_last_vsync_predict`：VRR + present fence 的屏用单样本预测 | `sched/VsyncSchedule.cpp:116-124` |
| 15 | `Surface#setFrameRate(FrameRateParams)`：区间 + 源帧率投票（flag `arr_setframerate_api`） | `view/Surface.java:1229` |
| 16 | `frontend_caching_v0` + `MergeableHierarchyManager`：快照跨 hierarchy 复用 | `sf/SurfaceFlinger.cpp:9608` |
| 17 | `offload_gpu_composition`：GPU 虚拟显示合成整体离负载到后台 CompositionEngine | `sf/SurfaceFlinger.cpp:3304-3330` |
| 18 | RenderEngine 只有线程化实现 | `frameworks/native/libs/renderengine/RenderEngine.cpp:65-70` |

## 这些 flag 在 release config 里到底开没开

aconfig 的规则：**某个 channel 下没有 `<flag>_flag_values.textproto` 就取默认值 `DISABLED`**（`build/make/tools/aconfig/aconfig/src/commands.rs:74`，`DEFAULT_FLAG_STATE`）。所以必须按渠道查，不能只看 trunk。参考渠道（`build/release/aconfig/`）实际取值：

| flag | cp2a（量产渠道） | trunk_staging | 影响 |
|---|---|---|---|
| `use_client_surface` | **ENABLED / READ_ONLY** | ENABLED / READ_WRITE | 窗口 buffer 层归应用；编译期固定，无法运行时关 |
| `fallback_transition_player` | **ENABLED / READ_ONLY** | ENABLED / READ_WRITE | 无 Shell 时 WMS 内置 player 兜底 |
| `offload_gpu_composition` | **ENABLED / READ_ONLY** | ENABLED / READ_ONLY | GPU 虚拟显示合成离负载 |
| `use_last_vsync_predict` | 无值 → DISABLED | ENABLED / READ_WRITE | 量产机仍用 20 样本回归，不走单样本模式 |
| `buffer_stuffing_multi_recovery` | 无值 → DISABLED | ENABLED / READ_WRITE | 量产机一段动画只恢复一次积压 |
| `buffer_stuffing_recovery_threshold` | 无值 → DISABLED | ENABLED / READ_WRITE | 无恢复延迟上限判定 |
| `frontend_caching_v0` | 无值 → DISABLED | 无值 → DISABLED | 快照跨 hierarchy 复用未启用 |
| `fence_handling` | 无值 → DISABLED | 无值 → DISABLED | release fence 合并仍在主线程 |
| `arr_setframerate_api` | 无值 → DISABLED（声明为 `is_fixed_read_only`） | 同左 | 新 `setFrameRate(FrameRateParams)` API 未放开 |
| `unify_shell_binders` | 无值 → DISABLED | 无值 → DISABLED | 声明在 `window/flags/windowing_frontend.aconfig:344`，尚未启用 |

:::: {.callout .danger}
**对排查的影响**：在 cp2a 量产包上，`frontend_caching_v0` / `fence_handling` 这两条「17 新增优化」实际是关闭的，trace 里不会出现对应行为；而 `use_client_surface` 是 READ_ONLY 开启，**`dumpsys window` 里窗口 surface 的归属一定按新路径解读**（buffer 层在应用、容器层在 WMS）。
::::

# 排查命令

```bash
# 1. 图层树、每层 composition type（DEVICE / CLIENT）、buffer 与 fence 状态
adb shell dumpsys SurfaceFlinger

# 2. VSYNC 模型与偏移：VsyncConfiguration 的四个 duration、VSyncPredictor 的周期/斜率
adb shell dumpsys SurfaceFlinger --vsync
adb shell dumpsys SurfaceFlinger --timestats

# 3. 应用侧帧耗时直方图、跳帧数、dequeue/queue 阻塞时长
adb shell dumpsys gfxinfo <pkg> framestats

# 4. 窗口层级与 SurfaceControl 归属（看 WindowState 和它的容器层）
adb shell dumpsys window windows
adb shell dumpsys window displayareas

# 5. 过渡动画是谁在播（Shell transitions 的活跃 transition 与 handler）
adb shell dumpsys activity service SystemUIService WMShell

# 6. 真正定位掉帧必须抓 trace：SF 的 commit/composite、app 的 doFrame、BBQ 的 dequeue 阻塞
adb shell perfetto -o /data/misc/perfetto-traces/t.pftrace -t 10s \
  sched freq idle am wm gfx view binder_driver hal

# 7. buffer 数量：BLAST 路径下队列在应用进程，SF 的 dumpsys 看不到 BBQ 的计数
#    只能看 SF 侧 acquired 的层（下行）或抓 perfetto 看 BBQ/dequeueBuffer 轨道
adb shell dumpsys SurfaceFlinger | grep -i "mMaxAcquiredBufferCount\|mMaxDequeuedBufferCount"
```

# 关键设计决策

| 编号 | 决策 | 备选方案 | 理由 |
|---|---|---|---|
| D1 | buffer 数由「流水线深度」算，而不是常量 | 固定 2 或 3 | 刷新率、工作预算、VRR 都会变；固定值在 120Hz 上会不够、在 60Hz 上浪费内存 |
| D2 | BufferQueue 两端都放在应用进程（BLAST） | 跨进程 BufferQueue（老路径） | 出帧变成「本进程 acquire + 一次事务」，buffer 和层级属性能原子提交；代价是应用自己要管节流 |
| D3 | 用 workDuration 取代 phase offset | 继续相位偏移 | 偏移在可变刷新率下没有意义；预算可直接换算成偏移，还能反推 buffer 数 |
| D4 | 像素层归应用、容器层归 WMS（`use_client_surface`） | WMS 建 surface 再回传 | 省一次跨进程创建；所有权边界与「谁能改什么」对齐 |
| D5 | 窗口动画放 Shell 进程，层级仍归 WMS | 全部放 system_server | 动画是高频 UI 工作，放进 system_server 会被系统服务抖动拖累；Shell 只拿 leash，拿不到层级结构 |
| D6 | 过渡期用 BLASTSyncEngine 合并事务 | 各自 apply | 否则窗口尺寸变化与新 buffer 不同帧，必然出现一帧错位 |
| D7 | 积压用「主动空一帧」恢复 | 丢弃队列中的旧帧 | 窗口帧不可丢（语义上每帧都是最新状态）；空一帧只损失一次更新，就能把延迟降回去 |

# 风险与待办

:::: {.callout .warn}
- 文中多条路径受 aconfig flag 控制。**量产渠道（cp2a）与 trunk_staging 取值不同**，取值见上节「这些 flag 在 release config 里到底开没开」；厂商自有渠道还可能再覆盖，落设备前查 `build/release/aconfig/<channel>/`。
- `sfWorkDuration` / `appWorkDuration` 若被厂商 sysprop 改过，buffer 级数和端到端延迟会一起变；调这两个值等于同时调内存占用与跟手性。
::::

:::: {.callout .ok}
**已核实**（v1.1 补）：

- `VSyncPredictor` 回归：推导注释 `sched/VSyncPredictor.cpp:200-221`（`kScalingFactor = 1000` 在 `:221`），实际计算 `:266-267`，写入 `mRateMap` `:279`，预测时取用 `:287`。
- FrameTimeline multiplier 范围：`sched/EventThread.cpp:717-742`，`-kFrameTimelinesCapacity + 1`（−6）到 +6，`multiplier == 0` 为 preferred。
- `DEFAULT_MAX_ACQUIRED_BUFFERS`：全 `frameworks/native` grep 无命中，**常量已删除**，改为向 SF 查询。
- `unify_shell_binders`：声明在 `frameworks/base/core/java/android/window/flags/windowing_frontend.aconfig:344`，**任何渠道都没有值文件 → DISABLED**。
- `VirtualDisplaySurface`：`onFirstRef:92`、`prepareSurfacesLocked:120`、`beginFrame:161`、`prepareFrame:198`、`advanceFrame:239`、`onFrameCommitted:306`、`resizeBuffers:387`。
::::

:::: {.callout .danger}
**仍未验证**：`RecentsAnimation` / `PendingRemoteAnimationRegistry` / `SurfaceAnimationRunner` 的去留计划（文件还在，但跨进程过渡已统一走 Shell Transitions）；`VirtualDisplaySurface` 各函数体内部逻辑未逐行读；`AidlComposerHal` 的 validate / present HAL 命令细节。
::::

- [x] 确认 release config 里 flag 取值（cp2a / trunk_staging 对照表已补）
- [x] 核对 `appWorkDuration` / `sfWorkDuration` 与流水线深度 —— 已在 Android 16 车机模拟器上取样对账（见「实测对照」）
- [ ] 在 **A17 目标车机**上复测：`dumpsys SurfaceFlinger --vsync` 的三个 duration、`mExternalIgnoreFences` 是否为 0、以及 perfetto 里 BBQ `dequeueBuffer` 的阻塞分布

# 变更记录

| 日期 | 版本 | 说明 |
|---|---|---|
| 2026-10-14 | v1.0 | 初稿，基于 AOSP Android 17 源码取证 |
| 2026-10-14 | v1.1 | 核实全部「未验证项」；修正「三级 buffer」推导（1 acquired + 2 dequeued，实测对账）；补 cp2a / trunk_staging flag 取值表与 aconfig 默认规则；修正 buffer stuffing 的 flag 作用范围；分发客户改为实测的 `sf` / `app` / `appSf` |
| 2026-10-14 | v1.2 | 补 WorkDuration 机制（唤醒时刻公式、app 的 readyDuration 语义、duration→offset 取模与跨周期、`adjustVsyncIfNeeded`）；区分「级数 / 队列容量 / 单块字节数」三种大小并给算例；补 120Hz 两种配置下的级数推导与时间轴图；补生产者侧 `maxDequeued = 2` 的管线图 |
| 2026-10-14 | v1.3 | 新增「定格一瞬间：三块 buffer 各在谁手里」：归属 / 状态 / 名额 / 操作像素的硬件 / 驱动它的 VSYNC 五维对照表，四执行者交接图与「谁在等谁」表；澄清 `queueBuffer` 不等 GPU（slot 状态跑在像素前面，靠 acquire fence 兜）与「名额是总量」两处常见误画 |
| 2026-11-27 | v1.4 | 行文改写：把电报式叙述段拆成完整短句、补主语和动词；全部事实、代码引用、数字与结构保持不变 |
