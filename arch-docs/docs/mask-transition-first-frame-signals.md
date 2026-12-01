---
title: "遮罩转场中的应用首帧判断：信号清单、实现过程与适用边界"
date: "2026-11-27"
status: "评审中"
version: "v1.5"
author: "我"
summary: "完整展开遮罩覆盖、WCT/SSG 同步、事务回执、硬件 fence、独立内容帧、厂商封装和一次性揭幕门，说明每个信号由谁产生、能证明什么、如何处理超时取消及迟到事务。"
---

**Transition 系列总入口**：[从应用启动到动画收尾的全链路导航](android-transition-end-to-end-guide.html)。
本篇负责首帧证据与揭幕阶段，与启动、窗口和 Shell 动画流程在具体节点相接。

::: {.callout .info}
**源码基线：Android 16。** AOSP 基础机制与车机 SystemUI 封装分别说明。源码定位用类名和方法名、标准相对路径，不用机器路径或固定行号。

本轮补核 WCT/SSG/Transition 的重要条件，以及 TransactionStats/SyncFence。厂商封装的记录只作为源码核对线索；运行安装版本、实际 flag、覆盖像素、设备 present fence 支持、历史闪线根因仍需实机证据。

本文建议的 generation、reason、frameId 是业务协议设计，不代表 Android 回调自动提供这些字段。
:::

<span id="遮罩转场为什么需要首帧信号"></span>

# 从一次遮罩转场说起

假设地图从小窗口切到大窗口，期间要改变窗口 bounds、父层和可见性。系统先盖遮罩，让用户看不到拉伸或暂时空白，再等新内容准备好，把遮罩淡出。

这件事不是「只等一张图片」那么简单，至少有三项独立工作：遮罩自己要有可用内容、能保护目标区域；窗口/图层变化要按协议提交；地图生产者要把新布局或场景状态放进真正的一帧。一个名字叫 ready 的回调，可能只回答其中一项。

## 四拍与各自的依赖

1. **遮罩升起**：准备好遮罩的内容和显示属性，建立覆盖保护，或证明同步关系可用。
2. **遮罩下变更**：执行 reparent、resize、可见性变化。注意时序：WCT 的逻辑改变可能已经发生，Surface 状态却还在等同步。
3. **目标达到要求**：确认本轮的目标状态和它对应的那一帧，而不只是「某个组结束了」。
4. **一次性揭幕**：移除或淡出遮罩。若产品要求物理呈现验收，还要另看揭幕后的暴露帧。

固定 delay 只知道过了多久，不知道对面画了什么。负载高时它会早揭幕，露出旧内容、黑区或中间态；内容早到时，又无谓地多盖一拍。遮罩本身也可能没有 buffer，或者圆角、crop、alpha、层序上留下漏光；迟到的旧回调还可能把下一轮的遮罩揭掉。

因此本篇的目标是建立**带身份和保证层级的控制协议**，不是选更大的延时。

<span id="先定义首帧到哪一层才算就绪"></span>

# 第一性原理：先明确“首帧”是哪一种完成

## 一句话定义

> 首帧门是在某一轮操作中，对指定对象、指定目标状态和指定保证层级收集证据，再决定能否推进揭幕。

四个基本事实：请求发出不等于内容画好；内容交付不等于消费者采用；采用/提交不等于目标可见；超时完成可能只是释放了控制流。所以需要对象身份、阶段、帧关联和结束原因，不能只存一个 firstFrameReady 布尔值。

<span id="内容正确与显示呈现是两条轴"></span>

## 首帧不是一条等级阶梯

| 观察层 | 已发生事实 | 尚未证明 |
|---|---|---|
| 请求发出 | resize/show/redraw/业务切换请求已发送 | 生产者已画出目标内容 |
| 生产者交帧 | buffer 已成功排队，写入完成受 acquire fence 约束 | 宿主采用、显示呈现 |
| 同步完成 | 本组按参与者、父组、consumer、skip/timeout 条件完成 | 所有参与者都有新 buffer、根组已 apply |
| transaction committed | SF 已采用更新，ready to be presented | present 完成、目标像素可见、buffer 已释放 |
| API presentation 回执 | completed API 按契约报告 transaction presented | 硬件 fence 已 signal、指定层贡献了可见像素 |
| 硬件 fence 满足 | 有效 present fence 达到要求 | 被遮挡目标可见、所有显示完成、业务内容正确 |
| 业务内容匹配 | 生产者确认目标状态已进入对应帧 | 宿主采样并显示、连续帧健康 |

业务版本和显示呈现是两条独立的轴：v2 可以已经排队，但宿主仍在采样 v1；屏幕可以刚 present 一帧，但那帧不是目标内容。所以不能把两个来源不明的 true 直接相与。

| 内容身份 | 显示证据 | 结论 |
|---|---|---|
| 未匹配 | 没有 | 本轮尚未证实 |
| 已匹配 | 没有 | 目标内容在已确认阶段准备好，显示未证明 |
| 未匹配 | 有 presentation/fence | 呈现发生，目标版本未证明 |
| 已匹配 | 同帧、同输出，可见性关系成立 | 可按约定确认目标呈现，不是全部像素质量验收 |

## 一个类比：幕布与换景

幕布已挂好，相当于有遮罩对象；舞台人员报“布景搬完”，相当于逻辑/同步阶段；灯光系统报一次演出输出，相当于呈现回执。还需要知道本轮换的是哪套布景，幕布是否覆盖所有需要保护的位置。

::: {.callout .warn}
**类比局限**：系统可以同帧锁步，不必每次先等遮罩物理显示再做窗口改变。不同线程和输出的完成不共用一个时钟，buffer、事务、窗口和业务轮次也不是同一个编号。
:::

# 覆盖门：遮罩有帧，不等于盖住目标

帧门确认「内容或事务到了某个阶段」，覆盖门确认「需要保护的区域不会露出中间状态」，这是两回事。遮罩已有 buffer、alpha=1、矩形 bounds、圆角，或拿到一次 presentation——任何单项都不充分。

| 覆盖条件 | 需要检查 | 常见误判 |
|---|---|---|
| 对象有效 | 当前遮罩、Surface/host/缓存属于本实例 | 缺对象时立即 completion 被当成功 |
| 区域与坐标 | 保护区域、目标中间几何、crop/transform 到显示坐标的映射 | host 宽高等于实际覆盖面积 |
| 层序与可见性 | 遮罩在目标之上，show/hidden 状态正确 | 发出 show 就已经可见 |
| 最终透明度 | plane、父层、内容 alpha 及相关合成策略 | 只看一个 View.alpha |
| 边缘与内容 | 圆角、洞、crop、变换没有留下未保护区域 | 静态截图边缘透明仍算全遮 |
| 提交顺序 | 覆盖属性和内容按协议提交，目标变更不会先露出 | 子 SSG completion 或 apply 返回即全遮 |

OPAQUE 只是采样/合成的提示，不是覆盖率检测器，也抵消不了 plane-alpha。模糊/半透明遮罩可能本来就透底。安全变更如果依赖帧同步，就应该说明同步关系，而不是声称遮罩完全不透明。

## 两条安全路线

**先覆盖，再变更**：先确认有效遮罩的内容和覆盖属性已按协议进入显示管线，再做有副作用的窗口操作。若产品需要物理覆盖确认，就观察遮罩的可见帧——观察之后仍要验证区域和属性。

**同帧锁步**：把遮罩内容/show、几何变化和必要的目标帧纳入已确认的同步链，按有序提交共同生效。它不要求一律先等遮罩物理 present 再发 WCT，但不能只让两个独立事务各自分别 apply。

遮罩保护的是视觉中间态，不是 WM 的逻辑屏障。Task、焦点、生命周期与配置照样可以推进；输入和业务交接如果也要受控，需要另签协议。

<span id="信号清单"></span>

# 架构与信号清单

| 编号 | 信号 | 产生者与作用 | 不能证明 |
|---|---|---|---|
| S1 | WCT applySyncTransaction → onTransactionReady | WM 同步结果交给调用方 | 独立内容有新帧、SF 已 commit |
| S2 | SurfaceSyncGroup.addSyncCompleteCallback | 本组 completion，强度受父组/consumer/注册时机影响 | 顶层全链 apply、目标 buffer 到达或 present |
| S3 | committed/completed、present fence | 提交阶段、API presentation 和可选硬件同步 | 目标层可见、目标版本匹配、遮罩覆盖 |
| S4 | TextureView Updated、业务帧回执 | 纹理更新与额外内容协议 | 每次 Updated 都消费新 producer buffer |
| S5 | BBQ waiting for available buffer | 同步 acquire 分支拿不到 buffer | producer dequeue 阻塞、全区间零帧或闪线根因 |
| S6 | registerFrameCommitCallback | 普通 View 硬件渲染提交阶段 | SF transaction commit/present、本轮必产新 buffer |

这些接口分属五块地盘：WM 控制、Surface 同步、buffer 生产、显示输出、业务状态。它们可以组合使用，但不能凭方法名互相替代。

<span id="s1wm-blast-同步"></span>

# S1：WM 服务端 BLAST 同步的完整过程

## WCT 逻辑操作先于 ready

入口可以走 `ShellTaskOrganizer.applySyncTransaction`；它回交的 `WindowContainerTransactionCallback.onTransactionReady(id,t)` 会提供一个 SurfaceControl.Transaction。这里要分清：WCT 改的是 WindowContainer 的逻辑状态；回交的 t 是同步汇集起来的 Surface 状态。

1. 同步组真正启动；排队中的调用要先等启动完成。
2. 对有效容器登记 sync/collect，把要观察的变化保存下来。
3. 执行 WCT 的属性与层级操作。
4. `applyTransaction(wct,syncId,...)` 之后 setSyncReady，开始等成员绘制和依赖。
5. 组以正常、skip 或 timeout 的方式完成，把汇集的 Surface 事务交回来。
6. 调用方按所有权协议 apply 或有序转交，之后才有 compositor 回执。

所以不能说「ready 之后 apply，逻辑 WCT 才开始执行」。排队也意味着：逻辑改变未必在 API 返回前执行，但仍先于对应的 ready。需要遮罩时，应在操作前建立保护或证明锁步；不能先发有副作用的 WCT，再去等遮罩 callback，还以为窗口尚未改变。

| 步骤 | 方法 | 本步建立什么 |
|---|---|---|
| 1 | `WindowOrganizerController.applySyncTransaction` | 同步请求和 callback 关联 |
| 2 | `WindowOrganizerController.applyTransaction` | 成员登记与 WCT 逻辑操作 |
| 3 | `BLASTSyncEngine.setReady`、`SyncGroup.tryFinish` | ready、依赖、成员绘制检查 |
| 4 | `BLASTSyncEngine.SyncGroup.finishNow` | 汇集 Surface 事务，登记 commit 等待 |
| 5 | `WindowOrganizerController.onTransactionReady` | 回交结果，失败分支兜底提交 |
| 6 | `SurfaceControl.Transaction.apply` | 提交动作，不是显示完成 |

## 正常同步也不等于所有首帧交齐

`SyncGroup.tryFinish` 的正常完成条件是：ready、依赖为空、根成员 isSyncFinished。finishDrawing 的 seqId 负责把客户端的绘制结果对应到 WM 的轮次；此外还需要客户端遵守协议和相应临界段。

- 不可见请求或 LayoutParams.alpha=0 的窗口可以不阻塞同步，注意这不能和独立的 SurfaceControl.alpha 混为一谈。
- 已绘制的窗口想快速完成，条件是配置已报告、绘制状态合格、且没有欠 redraw/buffer seqId——不是「画过一次」就跳过。
- 可见、完成且覆盖父级的子容器，可能让更低的子树不再被等待；wallpaper 等另有特例。
- 空 WCT、无有效参与者、skip、timeout 也能 ready，但这不证明新业务帧。
- SurfaceView 是否加入 buffer-sync，要本轮 relayout、redraw 与 WM sync 条件同时满足；不是它恰好位于窗口内部就会自动被等待。

## 两段 WM 超时

Organizer 同步组的默认收集期限用 `WindowState.BLAST_TIMEOUT_DURATION`，即 5000ms，从组实际启动时起算，不含前置排队。`startSyncSet` 可以传不同的期限；Shell Transition 的 CHANGE 用 2000ms，其他常规类型 5000ms——注意这不是把 WCT 的默认改成了 2 秒。

commit watchdog 独立用 5000ms：它在 finishNow 注册 committed listener 之后、调用 ready callback 之前安装；起算点不是调用方的 t.apply，也不被收集 timeout 覆盖。它兜底的是「交付之后等提交」这一段。当前车机代码还可能在这段补焦点/输入重评估，应把它和基础机制区分开；另外，兜底触发的 onCommitted 不等于真的观察到了成功的 commit。

收集 timeout 到点可以强制 finishNow，而 callback 没有统一的 timeout reason；调用方得自己查未完成项和日志，不能把 ready 当正常成功。

## “观察型 WCT”仍可能有副作用

`setHidden(false)` 可能解除 Organizer 的强制隐藏，从而改变可见性、生命周期或绘制条件。即使属性上是 no-op，入了组仍可能被要求 redraw——但这不强制独立的地图/视频生产者产生指定的业务版本。

此前对厂商观察型 WCT 入口的记录是：不写 bounds、不显式 reparent child leash，但后续仍会恢复根 leash 的 show/alpha/scale/position/crop，并显示 child。所以它是 best-effort 门，不是零副作用的观察器。

<span id="s2surfacesyncgroup"></span>

# S2：SurfaceSyncGroup 的父组、consumer 和迟到结果

## 从本组加入到父组汇合

SSG 支持 AttachedSurfaceControl、SurfaceView 协作，也支持远端 SCVH 的 SurfacePackage。远端要靠同步接口和 Binder/WMS 的父组连接进来；它不会按任意包名/taskId 自动观察所有应用。

本组 ready 且 pending callbacks 清空时，汇集的事务交给 consumer。默认的顶层 consumer 会 apply，然后分派 completion；内部 consumer 却可以只是转交。接到父组之后，本地子组的旧 consumer 和父 callback 之间是包装关系——子组 completion 不能证明整个父链已经收齐并 apply。

| 路径 | 顺序与最低结论 |
|---|---|
| 默认顶层组 | consumer apply 后分派预注册 completion；证明提交动作，不证明 commit |
| 自定义内部 consumer | accept 后 completion；accept 可只转交，不保证 apply |
| 本地子组 | 旧 consumer 可先执行，再把真实事务交父组；没有父组先 apply 保证 |
| WMS 参与的跨进程组 | 还等父组 completion 通知；仍非 present |
| 完成后补注册 callback | mFinished 时立即交 executor，是回放状态，不重新等下一帧 |

本地子组转交包装的原样片段：

```java
                    lastCallback.accept(null);

                    try {
                        transactionReadyCallback.onTransactionReady(transaction);
                    } catch (RemoteException e) {
                        transaction.apply();
                    }
```

分派的先后，不保证各 executor 上 callback 实际运行的先后。关键是：依赖关系不能被 callback 的到达顺序替代。

## add 返回值、空组和线程

参与者要在 markSyncReady 之前正确加入。`add=false` 应视为等待未确认，但它不保证 runnable 没执行过，也不保证远端链零副作用。`add` 返回 true 同样不能当作「每个远端对象都绝对协作」的证据：部分分支对返回值的检查有限，仍要靠诊断与超时信息。

空组、纯属性组可以立即完成。callback 在调用方传入的 executor 上执行，不统一等于 UI 或 Binder 线程；多个 listener 的运行次序同样没有保证。要先把门身份和 listener 状态初始化好，再 markReady，防止立即回调命中未初始化的对象。

## SSG 超时与迟到事务

本基线的期限是 `1000 × Build.HW_TIMEOUT_MULTIPLIER ms`，默认倍率为 1。它在「建立待回调参与者 / 接入父组」这类路径上安装，而不是在构造或 markReady 时统一起算。内部路径可以关闭或重设；设备上的实际值要另行核对。

timeout 会清掉 pending 并 markReady，之后组仍可能完成；这不代表首帧成功，也没有统一的成功/超时标志。组完成之后，`addTransaction` 会直接 apply，失去原组原子汇合的语义，而且不会再发 completion。

本轮核对的原样代码：

```java
    public void addTransaction(@NonNull Transaction transaction) {
        synchronized (mLock) {
            // If the caller tries to add a transaction to a completed SSG, just apply the
            // transaction immediately since there's nothing to wait on.
            if (mFinished) {
                Log.w(TAG, "Adding transaction to a completed SurfaceSyncGroup(" + mName + "). "
                        + " Applying immediately");
                transaction.apply();
            } else {
                mTransaction.merge(transaction);
            }
        }
    }
```

也不能笼统认为框架会把超时后的旧事务全部丢掉；长期扣留携带 buffer 的事务，会影响 latch/release，所以需要有原操作管线的收尾契约。

<span id="s3事务回执与-present-fence"></span>

# S3：committed、completed 与硬件 fence

## 三种边界分别发生什么

`apply()` 只是提交状态；在它后面紧跟一个普通 Java Runnable，并不会让它变成 SF 回执。committed listener 表示更新已应用、可待呈现；completed 的公开契约是 transaction presented——它不是普通的 apply 返回值。

如果业务还要求有效的硬件 present fence 已 signal，那要另外检查 fence。stats 的分派路径不保证在 callback 之前等 fence，所以既不能宣称它必然 pending，也不能宣称必然已 signal。反过来，若产品只要求 API presentation 回执，也不必无条件加一个阻塞的 await。

committed/completed 监听是一次性的；executor 和 listener 的顺序各有各的边界。不要用 callback 实际运行的时间，反推所有底层阶段的精确先后。

## API 与 flag 可用性

本轮源码中，completed 注册的参数是 `Executor` 与 `Consumer<TransactionStats>`——不要仿造一个不存在的同名 Java listener interface。TransactionStats 的 getter 和 completed 注册都受 `FLAG_SDK_DESIRED_PRESENT_TIME` 影响：运行时 `sdkDesiredPresentTime()==false` 只记录警告并返回，不安装 native callback。

因此要分别检查：编译 SDK、接口权限、运行 flag、设备 fence 能力。committed 在本基线没有同一个 flag，所以不能把 S3 的所有接口统称为系统私有。本文也不把未核实的 SDK stubs 最低 API 和实际 flag 值写成保证。

## fence 的有效性与时间

- NonNull 不保证有效，设备可能没有可用的 present fence。fence 无效/出错只表示缺少更强的硬件证据：不会自动判那个更强的门成功，也不否定 API completion 契约。
- `getSignalTime()` 是 CLOCK_MONOTONIC 纳秒。-1 表示 INVALID，Long.MAX_VALUE 表示 PENDING——不能把哨兵值当呈现时刻。
- 已 signal 就不必重复等；pending 则用有限期限去等。不要只看 await 的 boolean：文档和零 native pointer 分支对无效 fence 的处理边界不同。
- `getLatchTimeNanos` 是 latch/排队呈现阶段的时间，不是显示完成。

## 在 callback 内取得自己拥有的 fence

`TransactionStats.getPresentFence` 返回一个独立的 wrapper/native 引用，由调用者负责 close，不是借用内部那个 Java fence：

```java
        public @NonNull SyncFence getPresentFence() {
            return new SyncFence(mSyncFence);
        }
```

copy 构造靠 native 引用保活，并不等于在这里显式 dup FD。正确姿势是在 listener 内取得副本，再交给异步线程等待；不要保存 stats 之后到另一个线程去取 fence。正常 callback 返回后，框架的 `andThen(TransactionStats::close)` 会关闭 stats 的内部资源；但这不是 try/finally，listener 抛异常或 executor 拒绝任务时，不在正常清理的保证范围内。

await 是阻塞等待；负期限或 awaitForever 可以无限等，实现里还持有内部锁。不要在 UI、Shell 动画、关键回调这类线程上等；也不要以为另一个线程 close 了，就能取消同一对象上正在进行的等待。有限等待、过期过滤、等待线程 finally 清理，这样更容易建立所有权。

### 教学示例：将自有副本交给等待线程

以下是已确认接口/运行能力可用时的使用示例，不是生产级揭幕控制器。onSignal 只报告 fence 时间，不能命名为「目标内容已可见」。waiter 的生命周期应由组件管理。

```java
static void observeFence(SurfaceControl.Transaction t, Executor callbackExecutor,
        Executor waiter, Consumer<Long> onSignal) {
    t.addTransactionCompletedListener(callbackExecutor, stats -> {
        SyncFence fence = stats.getPresentFence();
        try {
            waiter.execute(() -> {
                try (SyncFence owned = fence) {
                    if (!owned.isValid()) return;
                    owned.await(Duration.ofMillis(200));
                    long time = owned.getSignalTime();
                    if (time >= 0 && time != Long.MAX_VALUE) onSignal.accept(time);
                } catch (RuntimeException error) {
                    Log.w("FrameEvidence", "Fence observation failed", error);
                }
            });
        } catch (RuntimeException rejected) {
            fence.close();
            Log.w("FrameEvidence", "Wait task rejected", rejected);
        }
    });
}
```

使用类型来自 SurfaceControl、SyncFence、Executor、Consumer、Duration、Log；SDK/API/flag 可用性需先确认。200ms 是示例观察预算，不是平台首帧默认值。注册 listener 也不会自动 apply t，原事务仍由拥有者提交。

## Core 的 presented helper 可能是兜底

本轮核对了 `Transition.waitForPresentFence`：它最多等 1 秒。finally 里先调用 onPresented，再检查 PENDING 并记录 timeout，最后 close。所以这个 Runnable 不是「严格成功呈现才放行」的门。

原样局部片段：

```java
            fence.await(TRANSACTION_PRESENTED_TIMEOUT);
        } finally {
            if (Trace.isTagEnabled(TRACE_TAG_WINDOW_MANAGER)) {
                Trace.endSection();
            }

            onPresented.run();

            final long signalTime = fence.getSignalTime();
            if (signalTime == SIGNAL_TIME_PENDING) {
                Slog.e(TAG, "Timeout occurred when waiting for the transaction "
                        + "to be presented");
            }
            fence.close();
        }
```

同理，Shell 的 finish observer 在 `fullFinish.apply()` 之前就发通知，不能当成 finishT 已提交。StartingWindow 的 RemoveStartingObserver 监听 startT 的 committed；而 finish/aborted 会直接把匹配记录标为 applied 后重试移除——此外还有 removalInfo 与 uncertain trackers 的条件。所以「起始窗被移除」不证明 target 已物理呈现。

## presentation 不等于指定层可见

TransactionStats 不提供逐层的可见区域、覆盖率或「全部显示完成」的集合。被不透明遮罩盖住的 target，即使相关事务已有 presentation/fence，也可能没贡献任何可见像素；crop、祖先 alpha、其他遮挡和输出映射都还要另行关联。

因此不能在完全遮挡期间，先等「目标已可见」来当揭幕条件。揭幕后的验证应放在暴露帧产生之后，把那一帧、输出、内容与可见性关系关联起来做。

# S4：独立内容帧与业务回执

生产者交帧、宿主采用、presentation、硬件 fence、业务状态——这五件事需要分别命名，不能混叫。

自己管理 SurfaceTexture 时，onFrameAvailable 只说明有可消费的内容，不说明宿主显示了它。TextureView 自己管理内部的 FrameAvailable listener——不要去覆盖它；要用就用既有 SurfaceTextureListener 的 onSurfaceTextureUpdated。

Updated 来自 applyUpdate；初始化、尺寸/可见性变化、getBitmap 等也会触发它，所以不保证每次都消费一个新的 producer buffer。SurfaceTexture 可以跳帧；getTimestamp 是最近一次 updateTexImage 图像的时间信息，不是请求 ID，不是待消费帧，也不是通用的 actual-present 时刻。

SurfaceView 的 surfaceCreated/surfaceChanged 只是生命周期/几何通知。Callback2 的 drawingFinished 应由 owner 在实际重绘完成的那个点调用，而不是收到请求就立即确认。

要求 v2 时，要先由 producer 证明 v2 已进入某一帧，再关联出宿主实际采用的是哪一帧。「摄像机过渡完成」日志、Updated、时间戳增加，都不能单独建立这条映射。

# S5：等待 buffer 的诊断含义

`waiting for available buffer` 这条日志来自 `BLASTBufferQueue.onFrameAvailable` 的 sync transaction 分支：`acquireNextBufferLocked(mSyncTransaction)` 返回 NO_BUFFER_AVAILABLE 之后，就在条件变量上等。

它定位的是 BBQ 消费者侧同步 acquire 的等待，不是 producer.dequeueBuffer 的阻塞日志。无可用帧、acquired 上限、acquire 失败都可能相关。日志重复次数不等于等待时长，更不能单独推出「全区间零帧」「遮罩没画」或闪线根因。

# S6：普通 View 的观察点

OnPreDraw 在 measure/layout 之后、即将绘制的时候；OnDrawListener 在绘制开始处。它们适合安排观察，但不证明 buffer/present。registerFrameCommitCallback 是一次性的硬件渲染提交回调：软件渲染不适用，它也不是 SF 的 transaction commit。

VRI 的对应路径没有把 didProduceBuffer=false 的情况全部排除在应用回调之外，所以不能独立保证本轮有新 buffer。onResume、焦点/布局通知、reportFullyDrawn 属于生命周期、状态或应用自报，都不是遮罩目标版本的首帧。

<span id="四时机信号选择"></span>

# 按载体与时机选信号

| 载体 | 入口 | 必须配合 | 不充分的判断 |
|---|---|---|---|
| 普通 View | 平台 S1、应用 S6 | 本轮配置/绘制与业务状态 | onResume/PreDraw/FrameCommit 就等新帧 present |
| SurfaceView | 条件性 S1 buffer-sync、协作 SSG | owner redraw 和实际业务帧 | surfaceChanged/no-buffer 完成等新版本 buffer |
| TextureView | 既有 Updated、宿主同步 | producer 状态与宿主采用关联 | 抢 listener 或用 View 尺寸代输入 buffer |
| SCVH/SurfacePackage | 建立远端 SSG 参与链 | 实际协作/redraw/异常信息 | add 或拿到包就等于新内容 |
| 纯色/静态遮罩 | 固定 host、已验证缓存与属性 | 当前实例、内容和覆盖一致 | 缓存有效标记等于 frame/fence 验证 |

普通应用不能对任意别人的 Task 建首帧门。「平台、权限、SDK 和 flag 允不允许」与「实际观察到的内容有多强」是两类问题。

| 时机 | 判断 | 建议条件 | 超时/缺失处理 |
|---|---|---|---|
| T1 升遮罩 | 当前内容与覆盖属性可用？ | 参与/缓存证据、覆盖关系、提交顺序；必要时物理遮罩帧 | 缺对象或只释放 callback 不算成功 |
| T2 遮罩下变更 | 逻辑与内容正确配对？ | 操作前保护或已证明锁步，合法处理 ready t | 排队、sync timeout、commit watchdog 分记 |
| T3 揭幕 | 目标达到 requiredLevel？ | 同步作用范围、内容/采用帧、当前门身份 | UNKNOWN/TIMEOUT 不升级内容成功 |
| T4 遮罩动画 | 能减少逐帧 resize？ | 固定 host、属性帧，动态内容继续绘制 | 初帧门不代替连续帧健康 |

<span id="超时清单"></span>

# 超时清单：分别看起算点

| 机制 | 本基线值 | 起算与覆盖边界 | 不能证明 |
|---|---|---|---|
| Organizer 同步收集 | 5000ms | 实际启动，不含排队，可覆收集期限 | ready 有新帧 |
| Shell 收集 | CHANGE 2000ms，其余常规 5000ms | 对应调用方选择 | 动画时长 |
| BLAST commit watchdog | 5000ms | 注册 commit 后、交 ready 前，不从 t.apply 起算 | 已观察真实成功 commit |
| SSG transaction-ready | 1000 × HW_TIMEOUT_MULTIPLIER ms | 建等待/父链路径安装，可内部关闭/重设 | 所有成员有新帧 |
| 厂商产品门 | 部分 caller 500ms | caller 自己 postDelayed | 放行/淡出等首帧成功 |
| 厂商 bounds 动画 | 部分时长 500ms | 动画参数 | 内容已就绪 |

这些时钟彼此独立，不能简单相加当成转场总时长。deadline 到期时要记录它自身的原因，不冒充平台 timeout，也不冒充正常的内容成功。

<span id="揭幕控制与揭幕后验收不要循环等待被遮住目标可见"></span>

# 主流程：先建门，再改变窗口，再揭幕

## 连续解释每一步在等待谁

**第一步建身份。** 控制器先创建 ticket，定下 business generation、phase、gate 实例、mask/target epoch、目标几何/内容版本和 deadline。这样即使空组立即 completion，也能判断它属于哪一轮。

**第二步安排观察与保护。** 先把 listener、参与链和覆盖条件建好，再发起有副作用的动作。记住：遮罩拥有 buffer 不等于有效全遮；固定缓存也必须属于当前实例。

**第三步做窗口操作。** WCT 的逻辑先变，draw/sync 的结果后面才交。回交的 t 由拥有者负责提交/转交/收尾。此时业务门可能超时，但 WCT 不会因为门过期就自动回滚。

**第四步汇合目标证据。** WM 组完成提供同步证据，producer 回执提供内容身份。若无法关联宿主实际采样的那一帧，就保留 best-effort/UNKNOWN，不要编造 frameId。

**第五步一次性揭幕。** 先记录门已结束，再调用对外动作，防止重入。这个动作可以淡出遮罩并产生暴露帧；需要物理验收时再建立对应的观察——而不是反过来等被全遮的目标先可见。

::: {.diagram caption="揭幕控制门与揭幕后呈现验收分别验证"}
```mermaid
flowchart TB
  A[初始化当前ticket<br/>登记观测与deadline] --> B[准备遮罩内容<br/>覆盖属性与提交协议]
  B --> C{覆盖或同帧锁步<br/>条件明确？}
  C -->|否| W[等待已登记遮罩条件]
  W --> E{超时或取消？}
  E -->|否| W
  E -->|是| X[保持 / 取消 / 显式降级<br/>记录真实原因]
  C -->|是| D[执行目标窗口变化<br/>合法处理同步事务]
  D --> F[等本轮目标内容<br/>与同步证据]
  F --> G{身份与目标匹配<br/>达到requiredLevel？}
  G -->|否| H{超时 / 失效 / 不可用？}
  H -->|否| F
  H -->|是| X
  G -->|是| I[一次性揭幕 / 淡出]
  I --> J{要求揭幕后<br/>呈现验收？}
  J -->|否| K[记录控制保证<br/>不额外宣称物理呈现]
  J -->|是| L[观察暴露帧回执 / fence<br/>关联输出与可见性]
  L --> M{达到验收约定？}
  M -->|是| N[记录验收完成]
  M -->|否或不可用| O[记录未确认 / 降级]
```
:::

::: {.diagram caption="先登记当前门，WM同步与业务内容分别汇合"}
```mermaid
sequenceDiagram
    participant C as 遮罩门控制器
    participant W as WM / Surface同步
    participant P as 内容生产者 / 宿主
    C->>C: 初始化ticket、参与者、deadline
    C->>W: 按协议准备遮罩<br/>内容 / show / crop / alpha
    W-->>C: 相关callback / 缓存证据
    C->>C: 检查覆盖与顺序
    par WM操作与同步
        C->>W: 本轮WCT
        W->>W: 启动组，先逻辑改变再等同步
        W-->>P: 配置 / redraw（需要时）
        P-->>W: 实际绘制完成回执
        W-->>C: ready(id,t)，也可能skip/timeout
        C->>W: 原管线提交 / 转交 / 收尾
    and 内容协议（需要时）
        C->>P: 请求目标版本
        P-->>C: 与实际帧关联的状态回执
    end
    C->>C: 当前ticket满足requiredLevel<br/>仅一次推进
    C->>W: 淡出，产生暴露帧
    opt 需要呈现验收且能力可用
        W-->>C: completed / 自有present fence
        C->>C: 按期限、输出、可见性验收
    end
```
:::

注意：这是组合职责图，不是同一个 API 的固定调用栈。业务版本回执是额外协作，不是普通控件 callback 的默认字段。

# 厂商封装：completion 通常释放后续控制流

厂商封装常把 apply 包成带 completion 的入口。这类 callback 通常只回答「该 SSG 路径完成了什么」：不保证远端成功加入，不保证新 buffer，也不保证物理显示。固定属性动画仍可能每轮新建 group/transaction，不能说整场完全不再分配 SSG。

无参 completion 通常不带 reason。要更强保证时，应补上身份、参与结果、缓存来源、提交结果和结束原因——而不只是给 Runnable 换个名字。

# 失效场景：逐项找到断在哪一步

## SurfaceView buffer-sync 与 redraw completion

本轮的相关条件要求同时考虑 redraw、relayout、WM 请求同步。原样片段：

```java
                final boolean redrawNeeded = sizeChanged || creating || hintChanged
                        || (mVisible && !mDrawFinished) || alphaChanged || relativeZChanged;
                boolean shouldSyncBuffer = redrawNeeded && viewRoot.wasRelayoutRequested()
                        && viewRoot.isInWMSRequestedSync();
```

buffer 分支在通知 owner redraw 之前就加入 VRI sync，等 BBQ 收集事务；BBQ 已毁时也可以用 null 继续。no-buffer 分支主要等 redraw callback；它是否关联 VRI 另有条件，且不验证指定的那个新 buffer。

Callback2 默认在同步的 surfaceRedrawNeeded 之后回调 drawingFinished；异步的 owner 应在实际完成点再回报。局部的 waitForTransaction latch 没有 timeout、但可中断；外层 SSG/WM 可能先因 timeout 完成，而外层 watchdog 不会自动修复局部等待。

地图/视频/GL/Vulkan 这类自驱内容，仍需要业务版本与帧的关联；窗口几何的 sync 代替不了。

## TextureView：宿主同步与输入帧身份

宿主采样的是外部的 SurfaceTexture。宿主的 S1 同步有效，但它强迫不了 producer 恰好交出本次场景切换的新帧。

- 内部的 FrameAvailable listener 不能覆盖；替换不是追加。
- onSurfaceTextureSizeChanged 给的是 View 尺寸，不验证输入 buffer。
- setDefaultBufferSize 只是默认值，producer 可以覆盖；实际生效要看生产者申请的 buffer 及生命周期。
- GL producer 要按 SurfaceTexture 文档协调 EGLSurface 重建等要求；宿主观察方不能直接去破坏它的内部资源。
- getTimestamp 不是请求 ID，也不能默认跨实例/跨来源比较。
- Updated 加上 producer 说 v2 已交帧，仍不证明宿主采样的是 v2；无法建立映射就明确标 best-effort。

输入尺寸、viewport、View 尺寸、SF transform 可以各不相同；合法的降分辨率渲染不应一律判失败。应验证本轮要求的映射，而不是强制所有宽高相等。

## 不可见与透明短路

`WindowState.isSyncFinished` 的原样片段：

```java
if (!isVisibleRequested() || isFullyTransparent()) {
    // Don't wait for invisible windows. However, we don't alter the state in case the
    // window becomes visible while the sync group is still active.
    return true;
}
```

这段代码只表示窗口不阻塞本组，不代表有新 buffer 或业务完成。isFullyTransparent 看的是 LayoutParams.alpha，不等于任意的 SurfaceControl alpha。若要揭幕的对象被跳过了，应检查本轮的可见性、配置/绘制序号与目标。

## reparent 与同步组变更

`WindowContainer.finishSync` 用 isDifferentSyncGroup 防止操作错误的组。onSyncReparent 覆盖移出时的 finish/cancel、移入时的 prepare、孤儿/pending 事务的收尾。只看到某个 return，不能推断 callback 丢了，也不能推断 SF 一定保留旧父。

排查时对齐 syncId、Surface/target、parent 的改变与 ready/apply/commit，查清：现在谁在等待、几何和 buffer 进了哪笔事务、是否 skip/timeout。「旧父透出」这类像素级结论还要靠 trace/录屏。

## 静态遮罩与连续帧健康

若证据表明开销确实来自逐帧 resize，可以固定 host、只动画属性。但缓存/尺寸优化不是所有问题的答案。

- 固定边界/减少重配置，不等于队列只分配一个 buffer。
- 只改 position/scale/crop/alpha 的帧，不会因为这一帧属性就要求新的 View buffer；动态内容照常绘制。
- 缓存要关联实例和已确认的内容，不能只依赖 completion 里置的那个 true。
- View alpha 与 surface alpha 按实际模式协调，避免重复透明度。

waiting 日志和 bounds 动画在时间上交叠，只支持「值得进一步调查」，不是「全区间零帧」的证据。

<span id="一次性门与迟到事务"></span>

# 一次性门、取消与迟到事务

## 必须保留的身份映射

| 字段 | 作用 | 不能替代 |
|---|---|---|
| businessGeneration/phase/gateInstanceId | 业务轮次、阶段、同阶段重试门 | 不能自动等于 Shell token，同 generation 不足以区分重试 |
| maskEpoch/targetEpoch | Surface/host 实例 | 同尺寸不保证同对象 |
| expectedGeometry/contentVersion | 目标状态 | 不是当前测量或已发 resize |
| requiredLevel/observedLevel | 要求与已得证据 | 不由 callback 名字提高等级 |
| WCT syncId/SSG/Shell token | 管线操作映射 | 不同编号域不能互换 |
| frameId/namespace | producer/consumer/output 帧关联 | 不自动等于 timestamp/frameNumber/vsyncId |
| endReason/deadlineSource | 正常、缓存、timeout、cancel 等 | 不把所有结束统称首帧成功 |

一个 generation 可以对应多笔 WCT、SSG、Shell 场次——所以需要的是映射，不是等号。

## 结束原因与 UI 策略

| 原因 | 允许声明 | UI 行为 |
|---|---|---|
| MATCHED | 当前身份目标达到约定 level | 一次性推进，不加更强承诺 |
| CACHE_VALIDATED | 同实例缓存达到当前状态 | 可复用，不记录新帧到达 |
| SYNC_ONLY | 仅对应同步/释放条件 | 要求业务内容时不升级成功 |
| TIMEOUT/UNKNOWN | 未按期拿到所需证据 | 保持、取消、风险降级 |
| UNAVAILABLE | 缺对象/接口/flag/参与链 | 不把没安装 listener 判 renderer 零帧 |
| FAILED | 已确认操作/提交失败 | 独立恢复/清理 |
| CANCELLED | 本业务门不再推进 | 系统操作仍需收尾 |
| STALE | 回执不属于当前门 | 不揭下一轮，不等于回滚 |

这些是建议的设计，不是平台自动提供的字段。平台 skip/timeout 没有统一返回原因时，保留 UNKNOWN；产品自己的 deadline 倒是能准确记录。

保持遮罩不等于复活一个已结束的门。重试要创建新的 gateInstance：即使 generation/phase/Surface/版本都没变，新实例也能拒绝旧 attempt 的回调。另外，取消发生在 WCT 逻辑执行之后，还需要明确的恢复/补偿——单独移除遮罩不是回滚。

### 教学示例：只管业务门的一次性结果

该例不处理 WCT/Surface 事务所有权，也不提供显示证据；所有 accept/expire 调用要在指定 owner 线程串行执行。

```java
final class RevealAttempt {
    final long generation;
    final long attempt;
    private boolean ended;
    private final Runnable reveal;
    RevealAttempt(long generation, long attempt, Runnable reveal) {
        this.generation = generation;
        this.attempt = attempt;
        this.reveal = reveal;
    }
    boolean accept(long generation, long attempt, boolean matched) {
        if (ended || this.generation != generation || this.attempt != attempt) return false;
        if (!matched) return false;
        ended = true;
        reveal.run();
        return true;
    }
    void expire() { ended = true; }
}
```

注意顺序：先置 ended 再做外部 reveal，防止重入。timeout 策略和新门的创建由上层负责；matched 要由真实证据产生，不能随手把任意 completion 当 true。

## 旧 UI 回调拒绝，与旧事务收尾分开

旧 generation 的回调可以不再推动 UI，但它携带的系统事务不能盲丢，也不能无条件 apply 到新场景。

这里有两项责任。第一项是让原操作合法结束：拥有权、序号、顺序、转交、恢复、清理——WCT 已经改了逻辑，cancel 不会自动撤销；SSG 超时后迟到的 t 仍可以 apply。第二项是当前门要不要接受这个结果：校验 ticket、实例、目标状态和 ended。

WOC 的特定失败兜底原样片段：

```java
        try {
            callback.onTransactionReady(syncId, t);
        } catch (RemoteException e) {
            Slog.e(TAG, "Failed to notify transaction (" + syncId + ") ready", e);
            // If there's an exception when trying to send the mergedTransaction to the client, we
            // should immediately apply it here so the transactions aren't lost.
            t.apply();
        }

        mTransactionCallbacksByPendingSyncId.remove(syncId);
```

这段代码只证明「ready 发送失败时的兜底」，不是「任何旧事务都可以盲 apply」。旧 seqId 丢的是对应 buffer，不等于整笔几何/其他状态都取消。复用同一个 Surface 的连续轮次，还需要串行、排干/协调旧操作，或者切换实例。generation 过滤只防旧 UI，拦不住所有旧 Surface 操作生效。

::: {.diagram caption="迟到事务收尾与当前UI推进分别处理"}
```mermaid
sequenceDiagram
    participant C as 门控制器
    participant W as 旧同步管线
    participant P as 内容生产者
    C->>C: G1 deadline到期<br/>记录TIMEOUT并选策略
    C->>C: 建G2新ticket / Surface身份
    W-->>C: G1迟到ready / completion<br/>可能携带Surface事务
    C->>W: 原管线按拥有权和顺序收尾<br/>不盲丢、不盲apply到G2
    C->>C: G1不匹配G2，不推进或重复揭幕
    P-->>C: G1旧业务帧回执
    C->>C: 拒收过期业务结果<br/>源侧资源另按契约清理
    Note over C,W: 业务cancel / timeout不自动<br/>撤销WCT或SSG迟到事务
```
:::

# 业务首帧确认：状态真的进入哪帧

| 字段 | 来源与作用 |
|---|---|
| generation/phase/gateInstanceId | 业务轮次和门上下文，可由注册上下文关联，不补造平台字段 |
| surfaceEpoch | 重建/重新连接实例 |
| windowBounds/bufferSize/contentViewport | 各自拥有者给出，说明映射关系 |
| contentVersion/sceneState | producer 实际采用的版本，不是仅更新参数 |
| frameId/namespace/stage | 指明交帧、采用、presentation 或硬件阶段 |
| output/visibilityScope | 显示验收的输出和范围 |
| reason/evidenceSource | 正常、缓存、timeout、cancel、失败、不存在、未知 |

producer 应在目标状态真的进入对应帧之后再回报，不是收到 resize、更新摄像机或开始 draw 就报成功。宿主采样的那帧还要另行关联——不能由 producer 交帧加一次纹理更新自动划等号。

建立不了映射时，窗口同步、Updated、缓存仍有实用价值——但只声明它们的最低保证，不要补造帧 ID。

# 排障：最小记录与三组误判

至少记录这些：generation/phase、mask/target epoch、expected/observed、required/observedLevel、WCT/SSG/Shell 映射、frame 编号域、ready/apply/commit/presentation/fence、deadline 来源和结束原因。

| 观察组合 | 正确结论 | 下一步 |
|---|---|---|
| 产品 500ms 到期，WM 后 ready | 产品门已结束，系统后来完成 | 收旧操作、过滤旧 UI，查正常/skip/timeout |
| Updated 和 v2 producer 回执，无采样映射 | 有两项证据，不能证明同一帧 | 建桥或降级声明 |
| 封装 completion 置缓存有效，但遮罩缺覆盖 | 封装释放控制流，标志不证明 frame/coverage | 查实例、add/relayout、内容和属性 |
| completed 注册后没回调 | 可能 flag 没装、接口不可用、范围不符 | 查能力/警告，再查提交，有限等待 |

注意这些是分析示意，不是现场日志，也不是已证实的根因。

# 自测：六个问题和思想实验

## Q1 · L1：首帧 ready 到底指哪一层？

<details>
<summary>参考思路</summary>

先写对象、轮次、目标和 level。WM ready、SSG completion、应用 commit、API presentation、硬件 fence、业务版本并不等价。缺任一身份映射，就可能把上一轮或另一个对象的结果当成当前证据。

</details>

## Q2 · L2：遮罩有 buffer 且 alpha=1 就全遮吗？

<details>
<summary>参考思路</summary>

还要看祖先/plane/内容 alpha、区域坐标、crop/圆角、层序、输出和提交顺序。OPAQUE 不是覆盖率检测器，缺对象时 completion 也能跑。完整覆盖需独立条件。

</details>

## Q3 · L3：去掉 attempt 身份，只按 generation 过滤会怎样？

<details>
<summary>参考思路</summary>

同 generation 同 phase 的一次重试可能复用 Surface 和目标，旧 callback 就能误入新门。建立新 gateInstance，先初始化观察再触发，结束前标 ended。UI 过滤仍不替代原 WCT/Surface 操作收尾。

</details>

## Q4 · L4：completed 已回调但 fence 无效，还能说什么？

<details>
<summary>参考思路</summary>

API presentation 契约与额外硬件证据分开。无效 fence 表示更强门缺证据，不自动变成硬件成功，也不自动否定 API 回执。根据 requiredLevel 明确降级，不能用 await boolean或哨兵时间填成功。

</details>

## Q5 · L5：TextureView Updated 加 producer v2 回执为什么仍不够？

<details>
<summary>参考思路</summary>

SurfaceTexture 可跳帧，Updated 可因其他更新进入，producer v2 已排队不代表宿主刚采样那帧。需要状态/帧映射和宿主采用阶段；普通 View 尺寸与输入 buffer 尺寸也不等价。

</details>

## 思想实验：目标被全遮时等 targetVisible

<details>
<summary>参考推演</summary>

若要求目标已经贡献可见像素才揭幕，而遮罩又完全阻挡目标，这个条件可能永远无法满足。改成先等待约定内容/同步条件控制揭幕，再对暴露帧做 presentation 与可见性验收。timeout 是未确认，不伪装为目标已显示。

</details>

## Q6 · L6：如何反驳“所有 completion 都可以直接淡出”？

<details>
<summary>完整推理</summary>

SSG 空组/超时会完成，子 consumer 可以只转交；厂商缺对象仍 Runnable；Core waitForPresentFence finally 超时也 onPresented；StartingWindow finish 兜底解除等待；observer finish 还先于 finishT apply。先确定具体回调契约，再写其证明范围。低强度回调可按产品风险策略推进，但必须标 SYNC_ONLY/TIMEOUT/UNKNOWN，不宣称业务内容或物理呈现成功。

</details>

<span id="实践清单"></span>

# 知识地图与实践清单

> 正确的首帧门要说明等谁、哪轮、什么目标、哪层保证；内容、覆盖、同步、呈现和取消各有独立责任。

1. 请求/交帧/采用/commit/presentation/fence 是不同完成点。
2. 控制揭幕与揭幕后验收分开，不循环等待被遮目标先可见。
3. 一次性门和迟到过滤不替代系统事务收尾，缓存、skip、timeout、cancel、finally 回调不是正常首帧的别名。

- [ ] 当前遮罩实例、内容与覆盖独立验证。
- [ ] WCT 之前有保护或确证锁步，逻辑先于 ready。
- [ ] SSG 检查参与、父组/consumer、add 结果、timeout。
- [ ] 独立新内容需要业务/采用帧映射。
- [ ] fence 在 listener 内取自有副本、有限等待并 close。
- [ ] 所有门先初始化，有 deadline/取消，结束仅一次。
- [ ] 旧 UI 拒绝与旧事务合法收尾分别执行。
- [ ] 静态遮罩减少 resize，动态内容继续绘制。
- [ ] 未确认显式保持/取消/降级，记录真实来源。

# 源码路径与相关阅读

| 主题 | 标准相对路径 |
|---|---|
| WM 同步 | `frameworks/base/services/core/java/com/android/server/wm/BLASTSyncEngine.java`、WindowState.java、WindowContainer.java、WindowOrganizerController.java、BLASTSync.md |
| SSG | `frameworks/base/core/java/android/window/SurfaceSyncGroup.java` |
| 事务/fence | `frameworks/base/core/java/android/view/SurfaceControl.java`、`frameworks/base/core/java/android/hardware/SyncFence.java` |
| native 回执 | `frameworks/native/libs/gui/SurfaceComposerClient.cpp`、ITransactionCompletedListener.cpp |
| 独立内容 | `frameworks/base/core/java/android/view/SurfaceView.java`、SurfaceHolder.java、TextureView.java；`frameworks/base/graphics/java/android/graphics/SurfaceTexture.java` |
| View 观察 | `frameworks/base/core/java/android/view/ViewTreeObserver.java`、ViewRootImpl.java；`frameworks/base/core/java/android/app/Activity.java` |
| BBQ | `frameworks/native/libs/gui/BLASTBufferQueue.cpp` |

- [Transition 三视角](study/11_Android_Transition_应用_Shell_WMS_三视角.html)：Core/Shell/生命周期不同边界。
- [Shell merge](android-shell-transition-merge.html)：收集合入与动画 merge。
- [RenderThread](study/08_RenderThread_一帧渲染.html)：提交、GPU、present、release。
- [Layer](study/09_Android_Layer_概念.html)：存在、可达、可见、释放和销毁。
- [窗口映射](study/10_Android_窗口对象映射_ViewRootImpl_WindowState.html)：token/seq 与窗口。
- [SCVH](surface-control-view-host.html)：远端内容协作与版本边界。

# 变更记录

| 日期 | 版本 | 说明 |
|---|---|---|
| 2026-11-12 | v1.0 | 信号、四时机及失效场景初稿 |
| 2026-11-12 | v1.1 | 区分同步、commit、present 与业务；补版本关联 |
| 2026-11-16 | v1.2 | SSG/迟到事务、fence/覆盖、厂商兜底详细核对 |
| 2026-11-23 | v1.3 | 曾压缩为摘要 |
| 2026-11-24 | v1.4 | 恢复完整六类信号、覆盖/帧协议、五类失效、厂商封装、超时/取消/迟到事务；补当前 Stats/SyncFence 所有权、两个教学例子与控制/验收叙事。 |
| 2026-11-27 | v1.5 | 可读性修订：拆写正文电报体长句、补全主语与动词，事实、表格、代码与锚点不变。 |
