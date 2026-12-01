---
title: "13 - Android 窗口与图层 reparent：嵌入、动画、覆盖层与任务迁移"
date: "2026-11-27"
summary: "reparent 就是把已有对象从一个父节点换到另一个父节点；Android 里要先分清换的是 View 树、WMS 逻辑容器树还是 SurfaceFlinger 图层树。本文对照 SCVH、TaskView、动画、IME、拖拽、镜像、分屏、跨屏、PiP 与 Activity Embedding，讲清换父前后的关系、效果、输入、同步和资源边界。"
status: "评审中"
version: "v1.1"
author: "我"
---

**Transition 系列总入口**：[从应用启动到动画收尾的全链路导航](../android-transition-end-to-end-guide.html)。
本篇负责层级换接与归位阶段：区分 WMS 逻辑 reparent 和图层 reparent，理解动画 leash、临时 root 与恢复。

::: {.callout .info}
**源码基线**：Android 16。TaskView 小节分别解释标准实现的现代 Shell-Transitions 与非 Transitions 分支，车机 ROM 差异单列，不混写调用链。普通 app 示例对照正式 SDK 36 public API；源码中的 public、隐藏／Test API 与已进入 SDK 的接口不是同一概念。示例未在实机编译运行，视觉与输入问题仍应按具体产品验证。

**路径缩写**：`view/` = `frameworks/base/core/java/android/view/`；`window/` = `frameworks/base/core/java/android/window/`；`wm/` = `frameworks/base/services/core/java/com/android/server/wm/`；`shell/` = `frameworks/base/libs/WindowManager/Shell/src/com/android/wm/shell/`；`gui/` = `frameworks/native/libs/gui/`；`sf/` = `frameworks/native/services/surfaceflinger/`。定位使用 Java `类.方法` 与 C++ `类::方法`，不依赖行号。
:::

# 🧱 第一性原理拆解：reparent

## 一句话定义

> reparent 是把已有对象从一个父节点换到另一个父节点。Android 中要先分清：换的是 **Java View 的父、Task／Activity 的逻辑父，还是合成图层的父**。图层换父改变内容如何进入显示树，不自动迁移 Activity、进程或输入焦点。

## 它解决什么问题？

运行中的内容常常需要换一个显示位置或组织方式：跨进程 View 嵌入、完整 Task 嵌入、整组窗口动画、进入分屏、迁到另一个 Display、让阴影脱离源窗口裁剪等。

不重挂接的话，可能只能重建内容、复制图片，或者分别改每个子层。重建会增加布局／绘制与状态恢复成本；静态图片会丢失实时交互；逐层变换又容易出现不同步。重挂现有子树则可以保留已有的内容生产者，同时改变显示或调度组织。

**reparent 操作本身不复制 buffer，但这不代表整个场景从不新建图层。**动画可能创建 leash；拖拽会先创建并绘制 shadow；放大镜会先取得 mirror——它们都是随后才把相应节点挂到目标父层。

## 基本事实（First Principles）

1. **内容与组织分离**：buffer 的生产链路和图层父边是不同状态；换父本身不要求重建已有 ViewRoot、Activity 或 buffer producer。
2. **坐标相对父层**：子层局部位置不变，换父后屏幕位置仍可能变化；父变换、裁剪、隐藏和 alpha 也影响子树。
3. **逻辑树和显示树不同**：WMS 管理 Task／Activity／Window 的归属和配置，SurfaceFlinger 管理显示组织；动画可以只临时改显示树。
4. **可见、交互、存活不同**：图层挂上不等于宿主输入、焦点、可访问性与资源所有权都已经协调。
5. **提交、应用、呈现不同**：跨线程／进程的事务需要排队和同步；apply 返回不是屏幕 present，也不是与 WCT／焦点更新组成分布式原子操作。

## 从零重建

按这些事实推导：

1. 若想复用已有内容，就给它一个可跨进程传递的控制句柄：SurfaceControl。
2. 若要整组变换，就在内容前加入 container／leash，而不是逐个改所有子层。
3. 若父层和位置必须协调，就用 Transaction 记录 reparent、position、crop 等状态，再按同步边界提交。
4. 若要改变任务、Activity 或 Display 归属，则需要 WMS／WCT 同时更新逻辑层级、配置与焦点；不能拿一笔图层事务代替。
5. 若要退出或替换，则分别撤下显示子树、释放控制引用、销毁内容生产者；动画结束还要恢复当前应有的父层及几何。

::: {.callout .ok}
**判断一个 reparent 场景，先回答五问：子节点是什么、旧父是谁、新父是谁、哪些状态没有自动改变、何时恢复或清理。**不能只搜索到一行 reparent 就把整个机制解释完。
:::

# 🎓 费曼讲解：换展柜，不等于搬整个部门

## 生活类比

想象一块实时更新的电子展板：

- **图层 reparent**像把展板从一个展柜挂进另一个展柜。展板继续更新，但位置、可见范围和展柜的移动会影响它。
- **Task 逻辑 reparent**像把一个部门调到另一层楼：还要更新归属、地址、权限和工作安排。
- **输入关联**像联系电话：展板搬过去，不代表电话自动转接给新接待台。
- **动画 leash**像临时搬运框：先把一组展板装进框，移动框即可；结束后必须正确卸回。

::: {.callout .warn}
**类比局限**：图层不一定有像素，container／leash 可以只是组织节点；Android 还有异步事务、相对 Z-order 和输入关联。不是每一次 reparent 都搬一个普通窗口，也不保证创建了新 layer。
:::

## 通俗解释

SCVH 把独立 ViewRoot 的显示子树交给宿主；TaskView 把整个 Task 的图层挂入槽位；SurfaceAnimator 给真实内容插一个动画父层。它们用的都是换父，但换的对象、输入和生命周期并不相同。

只考虑平移时：旧父在 `(100,50)`，子局部位置 `(20,10)`，屏幕位置就是 `(120,60)`。换到 `(400,200)` 的新父后，如果不改局部位置，屏幕位置就变成 `(420,210)`。若要保持屏幕位置不变，新的局部位置应是 `(-280,-140)`。

有缩放／旋转时要使用变换矩阵；有裁剪时，仅补偿位置也不保证内容完整可见。普通几何关系为 `M_screen = M_parent × M_local`，不能认为 reparent 会自动保存原屏幕坐标。

## 🔴 难点标记

1. **同一个窗口涉及多棵树**：挂到宿主 SurfaceView，不意味着应用的 Java View 或 Activity 也成为宿主子对象。
2. **leash 是用途，不保证新建一层**：SurfaceAnimator 常创建包装层，Task organizer／Transition 的 leash 也可能只是已有 Task/container 的控制引用。
3. **能显示不等于能交互**：SF 会根据图层层级更新几何，但输入通道、宿主 token、焦点和宿主触摸区域还有独立协议。
4. **detach 不等于销毁**：reparent(null)、release、宿主 Surface 销毁、Task remove 和内容 ViewRoot teardown 要分开。

# 🏗️ 架构设计：三棵树与场景分工

## 组成与职责

| 组件 | 职责 | 关键符号 |
|---|---|---|
| View／ViewGroup | Java 布局与事件树，不是每个 View 都有独立 SurfaceControl | 这里用于区分逻辑，不把图层 reparent 解释成 addView |
| SurfaceControl／Transaction | 客户端控制引用和显示状态事务 | `SurfaceControl.Transaction.reparent`、`apply`、`SurfaceControl.release` |
| SCVH | 独立 windowless ViewRoot 及内容导出 | `SurfaceControlViewHost.setView`、`getSurfacePackage`、`release` |
| WindowlessWindowManager | embedded window 的 Surface 树和输入 session | `getParentSurface`、`addToDisplay`、`updateInputChannel`、`remove` |
| SurfaceView | 提供 container／BLAST 父层，接入 package | `setChildSurfacePackage`、`reparentSurfacePackage`、`clearChildSurfacePackage` |
| TaskView 控制器 | 在宿主槽位中组织完整 Task 画面与可见性 | `TaskViewTaskController.surfaceCreated`、`prepareOpen`、`prepareHideAnimation` |
| TaskViewTransitions | 用 start／finish Transaction 和 WCT 协调接入 | `prepareOpenAnimation`、`updateBounds`、`setTaskViewVisible` |
| WMS 容器／WCT | 真正改变 Task／Activity 的逻辑父与配置 | `WindowOrganizerController.applyHierarchyOp`、`WindowContainer.reparent`、`Task.reparent` |
| SurfaceAnimator／Transition | 动画 leash、转场临时 root 和归位 | `createAnimationLeash`、`removeLeash`；`Transition.buildFinishTransaction` |
| SF 前端 | 合并请求态、重建父边、生成合成及输入相关快照 | `LayerLifecycleManager.applyTransactions`、`LayerHierarchyBuilder.update`、`LayerSnapshotBuilder.update` |

## SCVH 与 TaskView 的实际父层对照

以下省略部分辅助层，表示两种宿主槽位方案：

::: {.diagram caption="SCVH 挂到 BLAST 层；TaskView 挂到外层 container，不是同一条父边"}
```mermaid
flowchart TB
    H["宿主窗口的显示子树"]
    subgraph SCVH["SCVH 方案：嵌入独立 ViewRoot"]
        A["SurfaceView 外层 container<br/>mSurfaceControl"] --> B["SurfaceView BLAST 层<br/>mBlastSurfaceControl"]
        B --> C["SurfacePackage 的 root"]
        C --> D["windowless window leash<br/>及 embedded BLAST 内容"]
    end
    subgraph TASKVIEW["TaskView 方案：嵌入整个 Task"]
        E["SurfaceView 外层 container<br/>getSurfaceControl 返回值"] --> F["SurfaceView 自身 BLAST 层"]
        E --> G["Task container / leash<br/>不保证新建包装层"]
        G --> I["Task 的 Activity / Window 子树"]
    end
    H --> A
    H --> E
```
:::

**SCVH 的 root 是独立子树的 root，不等于显示根层。**SurfacePackage 不是 View 对象，不是 Activity，也不是像素副本；它携带的是 SurfaceControl 引用、embedded 输入 token、可访问性连接与远端 SCVH 接口。

## 关键设计决策

| 决策 | 替代方案 | 为什么采用 | 代价／边界 |
|---|---|---|---|
| 复用已有显示子树 | 重建 View／Activity、复制静态图片 | 保留内容状态与实时更新 | 仍需协调几何、输入、所有权 |
| 用 container／leash 控制整组内容 | 每个子层分别改位置、alpha | 简化统一动画与排序 | 需要正确恢复父层、位置和 layer |
| 逻辑迁移与临时动画分工 | 把所有变更都等同于裸 reparent | 动画可独立组织，最终按 WMS 应有层级归位 | 开始与结束父层可能不同，不可盲用缓存 |
| Transaction 成组更新显示状态 | 每个 setter 单独提交 | 避免父层与几何分开生效 | 不等于 present，也不包办 WCT／焦点 Binder 协议 |
| 完整嵌入 API 处理配套 | 拿 package root 裸 reparent | 建立宿主、输入与 accessibility 关联 | SDK、组织器和内容所有权各有范围 |
| 把引用与显示生命周期分开 | release 即同步销毁一切 | 支持跨进程、多引用与临时 detach | 最后 handle、父边、在途资源都需考虑 |

# ⚙️ 实现流程：建立、生效与退出

## 流程 1：Transaction 怎样改变 SF 图层树

::: {.diagram caption="客户端记录父层变更，SF 合并请求态再派生层级与快照"}
```mermaid
sequenceDiagram
    participant C as SurfaceControl.Transaction
    participant N as JNI / SurfaceComposerClient
    participant S as SurfaceFlinger
    participant L as LayerLifecycleManager
    participant H as Hierarchy / Snapshot Builder
    C->>N: reparent：记录 eReparent 与新父
    Note over C,N: 此时不是屏幕已经换父
    C->>N: apply 提交事务
    N->>S: setTransactionState
    S->>S: 父对象解析为 parentId<br/>事务进入队列
    S->>L: updateLayerSnapshots<br/>applyTransactions / merge
    L->>H: update：拆旧父边、挂新父边
    H->>H: 派生几何、显隐、alpha<br/>及合成/输入相关快照
    Note over S,H: 后续仍需合成与显示呈现<br/>不自动迁移 Task 或输入焦点
```
:::

| 步骤 | 方法／调用点 | 做了什么 |
|---|---|---|
| 1 | `SurfaceControl.Transaction.reparent` | 检查本地对象未 release，记录操作；不改变 Java View 的父 |
| 2 | `nativeReparent` → `SurfaceComposerClient::Transaction::reparent` | 转为 native 控制对象，把新父写入 layer state |
| 3 | `layer_state_t::updateParentLayer` | 设置 eReparent 和父控制引用，不复制 buffer／重连 producer |
| 4 | `SurfaceComposerClient::Transaction::apply` → `SurfaceFlinger::setTransactionState` | 经 Binder 提交，解析 parentId 并入队 |
| 5 | `SurfaceFlinger::updateLayerSnapshots` → `LayerLifecycleManager::applyTransactions` → `RequestedLayerState::merge` | 可应用的事务合并到 requested state，更新父关系 |
| 6 | `LayerHierarchyBuilder::update/doUpdate/attachToParent` → `LayerSnapshotBuilder::update` | 重建层级并按新父派生状态，不是旧资料中的 Layer.reparent 主链 |

`layer_state_t::updateParentLayer` 原样摘录：

```cpp
void layer_state_t::updateParentLayer(const sp<SurfaceControl>& newParent) {
    what |= layer_state_t::eReparent;
    mNotDefCmpState.parentSurfaceControlForChild =
            newParent ? newParent->getParentingLayer() : nullptr;
}
```

`LayerSnapshotBuilder.updateLayerBounds` 组合父变换与局部变换；`updateSnapshot` 继承父的隐藏状态，并把父子 alpha 相乘。普通层级还会受父范围裁剪；车机 ROM 可能有特殊的裁剪扩展，不应推广成所有实现的规则。

reparent 本身不写 position、matrix 或 crop。换父后，不变的局部 transform 会产生不同的屏幕几何 `[推断，基于上述变换组合]`。relative-Z 另有一套排序关系，不能用一个全局 Z 数字解释全部遮挡。

## 流程 2：SCVH 创建、嵌入、替换与销毁

### 建立：独立 ViewRoot 的 root 挂到宿主 BLAST 层

::: {.diagram caption="SCVH 显示挂接与宿主关联分工；清包不自动销毁内容 ViewRoot"}
```mermaid
sequenceDiagram
    participant P as 内容提供者 / SCVH
    participant V as 宿主 SurfaceView
    participant W as WWM / WMS 输入关联
    P->>P: 创建 container + windowless ViewRoot
    P->>P: setView / getSurfacePackage
    P->>V: setChildSurfacePackage
    V->>V: 先链接 accessibility<br/>root reparent 到 mBlastSurfaceControl<br/>show + 宿主 draw 同步事务
    V->>P: dispatchScvhAttachedToHost
    P->>W: 必要时更新 host token / input channel
    V->>V: 已聚焦时请求 embedded focus
    Note over P,V: 不迁移 Activity、进程或 Java View 父
    V->>V: clearChildSurfacePackage<br/>detach root + release 包引用
    P->>P: release 内容 host<br/>ViewRoot / 渲染 / 输入 teardown
```
:::

| 步骤 | 方法／调用点 | 做了什么 |
|---|---|---|
| 1 | `SurfaceControlViewHost` 构造 | 建 SCVH root container、WindowlessWindowManager、独立 ViewRootImpl |
| 2 | `SurfaceControlViewHost.setView` → `ViewRootImpl.setView` → `WindowlessWindowManager.addToDisplay` | 创建 embedded window leash 与 BLAST 内容，申请输入通道 |
| 3 | `SurfaceControlViewHost.getSurfacePackage` | 导出 root 引用、InputTransferToken、可访问性和远端接口 |
| 4 | `SurfaceView.setChildSurfacePackage` → `reparentSurfacePackage` → `applyTransactionOnVriDraw` | 包 root 挂到 mBlastSurfaceControl，按宿主 draw 边界应用事务 |
| 5 | `SurfaceView.dispatchScvhAttachedToHost` → `ISurfaceControlViewHostImpl.onDispatchAttachedToWindow` | 通知当前宿主 token；需要时经 WWM/WMS updateInputChannel 重新关联 |
| 6 | `SurfaceView.requestEmbeddedFocus` | 已聚焦的宿主按条件通过 grantEmbeddedWindowFocus 请求焦点；不是 reparent 的自动副作用 |

SCVH 内部创建原样摘录：

```java
        mSurfaceControl = new SurfaceControl.Builder()
                .setContainerLayer()
                .setName("SurfaceControlViewHost")
                .setCallsite("SurfaceControlViewHost[" + callsite + "]")
                .build();
        mOwnsSurfaceControl = true;
        mWm = new WindowlessWindowManager(context.getResources().getConfiguration(),
                mSurfaceControl, hostToken);

        mViewRoot = new ViewRootImpl(context, display, mWm, new WindowlessWindowLayout());
```

真正换父层的 `SurfaceView.reparentSurfacePackage` 原样摘录：

```java
    private void reparentSurfacePackage(SurfaceControl.Transaction t,
            SurfaceControlViewHost.SurfacePackage p) {
        final SurfaceControl sc = p.getSurfaceControl();
        if (sc == null || !sc.isValid()) {
            return;
        }
        initEmbeddedHierarchyForAccessibility(p);
        t.reparent(sc, mBlastSurfaceControl).show(sc);
    }
```

### 撤下与销毁：谁清理哪一层

| 事件 | 方法／调用点 | 边界 |
|---|---|---|
| 设置时父层尚未创建 | `SurfaceView.setChildSurfacePackage` | 保存 package，父层创建时再挂；不要求只能在 surfaceCreated 调用 |
| 替换已接入内容 | `SurfaceView.setChildSurfacePackage` | 对应分支在同一事务撤下旧 root、释放旧包引用、接入新包；内容提供者仍负责旧 host |
| 宿主 Surface 暂时销毁 | `SurfaceView.releaseSurfaces(false)` | 可保留 package，Surface 重建后由 performSurfaceTransaction 再重挂 |
| 显式清包 | `SurfaceView.clearChildSurfacePackage` | detach root、清宿主关联并释放包引用；不调用 SCVH.release |
| 宿主 View detach | `SurfaceView.onDetachedFromWindow` → `releaseSurfaces(true)` | release 并清空 package，不自动销毁独立 SCVH |
| 内容提供者销毁 | `SurfaceControlViewHost.release` → `ViewRootImpl.die/doDie` → `WindowlessWindowManager.remove` | 清 ViewRoot、渲染、输入、embedded State 与 surface/leash |
| 包引用释放 | `SurfacePackage.release` | 只释放本包控制引用，不等于销毁 SCVH |

`getSurfacePackage()` 的包交给 SurfaceView 后，由接收方管理该包引用，交付者不要再 release。`getChildSurfacePackage()` 返回的是借用的原对象，读取者也不要 release 或直接重复交付。

包的 copy constructor 只创建独立的引用生命周期，仍指向同一个 root，不会复制 ViewRoot、子树或像素；同一物理 root 不能同时拥有两个父层。跨进程传包时，发送方的引用是否释放还要看 AIDL 返回值与 callback 参数规则，不能认为所有 Binder 发送都会自动 release。

SCVH root 控制引用的释放有所有权与特性开关条件；外部 WWM 构造的 host 不拥有外部根，不应把 host.release 简化成无条件 release 所有 root 引用。示例只使用普通公开构造器。

### 输入与可访问性为什么不能省略

WWM 经真实 session 的 `grantInputChannel` 建 embedded 输入；setChildSurfacePackage 还会通知内容侧更新 host token，并按需更新输入记录。WMS 会关联宿主的 WindowState／ActivityRecord，**但这不是 ActivityRecord 的逻辑迁移**。

`initEmbeddedHierarchyForAccessibility` 和 embedded matrix 更新负责链接可访问性。直接拿 `pkg.getSurfaceControl()` 裸 reparent，只完成了显示父边，不等价于完整的 setChildSurfacePackage。也不要把其他 Android 版本的 SCVH 焦点/BACK 接口拼进这条路径。

## 流程 3：TaskView 接入整个 Task 的图层

### Task leash 是什么

Organizer 的 `TaskOrganizerCallbacks.prepareLeash` 对已有的 Task SurfaceControl 建控制引用；`ShellTaskOrganizer.onTaskAppeared` 按 listener／launch cookie 等路由。现代开场还使用 `TransitionInfo.Change.getLeash()`，它的 Task 目标通常是既有的 Task container；变量名叫 leash，并不保证新建了动画包装层。

`TaskView.surfaceCreated` 会把 `getSurfaceControl()` 交给 controller。SurfaceView 的这个返回值是 **mSurfaceControl 外层 container**，不是 SCVH 接入用的 mBlastSurfaceControl。

### 现代与非 Transitions 分支

::: {.diagram caption="TaskView 标准实现：现代转场接入与直接接入分开，隐藏不是删除 Task"}
```mermaid
flowchart TB
    A["宿主 Surface 准备 + Task 信息"] --> B{"使用 Shell Transitions？"}
    B -->|"是"| C["prepareOpenAnimation<br/>controller.prepareOpen"]
    C --> D["updateBounds：start / finish<br/>均接入外层 container"]
    D --> E["Surface 销毁：请求 visible=false<br/>TO_BACK 转场"]
    E --> F["prepareHideAnimation<br/>finish 中 reparent(null)"]
    F --> G["Surface 再建：TO_FRONT<br/>重新走开场接入"]
    B -->|"否"| H["onTaskAppeared / surfaceCreated<br/>直接 reparent + show + apply"]
    H --> I["surfaceDestroyed 直接 detach<br/>再更新 WCT hidden"]
    I --> J["Surface 再建：直接重新接入"]
    G -.-> K["Task 仍可存在<br/>removeTask 是另一个操作"]
    J -.-> K
```
:::

| 阶段 | 标准非 Transitions 分支 | 标准 Shell-Transitions 分支 |
|---|---|---|
| 分支选择 | `TaskViewTaskController.onTaskAppeared` | `TaskViewTransitions.isUsingShellTransitions` 检查 Transitions 注册 |
| Surface 就绪 | `TaskViewTaskController.surfaceCreated` 保存 container，已有 Task 可直接重挂 | 同方法保存 container，并通过 TaskViewController 请求可见 |
| Task 出现 | `onTaskAppeared` 保存 taskInfo/token/leash，再按 Surface 状态接入或隐藏 | `onTaskAppeared` 只保存 pending info，其他交给 enter transition |
| 开场接入 | 直接 reparent/show/apply | `TaskViewTransitions.startAnimation/prepareOpenAnimation` → `TaskViewTaskController.prepareOpen` → `updateBounds` |
| 配置与几何 | `TaskView.onLocationChanged/surfaceChanged`、`TaskViewController.setTaskBounds`，WCT 与 SyncTransactionQueue 协调 | `updateBounds` 结合 start/finish Transaction 与 `WCT.setBounds` |
| Surface 销毁 | `surfaceDestroyed` 直接 reparent(null)，再 updateTaskVisibility | 请求 setTaskViewVisible(false)，由 `prepareHideAnimation` 在 finish Transaction detach |
| Surface 重建 | 直接接到新 container，再更新可见性 | 请求 TO_FRONT，重新经开场流程接入 |
| Task 结束 | `onTaskVanished`、resetTaskInfo 等清理 | 受控关闭有 prepareCloseAnimation，vanished 仍是非受控关闭兜底 |

标准现代 `TaskViewTransitions.updateBounds` 原样摘录：

```java
        final SurfaceControl tvSurface = taskView.getSurfaceControl();
        // Surface is ready, so just reparent the task to this surface control
        startTransaction.reparent(leash, tvSurface)
                .show(leash);
        // Also reparent on finishTransaction since the finishTransaction will reparent back
        // to its "original" parent by default.
        if (finishTransaction != null) {
            finishTransaction.reparent(leash, tvSurface)
                    .setPosition(leash, 0, 0)
                    .setWindowCrop(leash, boundsOnScreen.width(), boundsOnScreen.height());
        }
```

**必须处理 finish 事务**：转场默认的归位动作可能把 Task 接回其他父层，所以最终也要把它接到 TaskView container。这个标准片段的 start 事务只做 reparent/show，本地 position/crop 放在 finish 里；不要把 unfold 或厂商路径中的所有 setter 都拼进 start。

标准非 Transitions `onTaskAppeared` 原样摘录：

```java
        if (mSurfaceCreated) {
            // Surface is ready, so just reparent the task to this surface control
            mTransaction.reparent(mTaskLeash, mSurfaceControl)
                    .show(mTaskLeash)
                    .apply();
        } else {
            // The surface has already been destroyed before the task has appeared,
            // so go ahead and hide the task entirely
            updateTaskVisibility();
        }
```

车机 ROM 可能有各种改动：删除非 Transitions 分支、改变 Surface 重建时是否立即接入、增加 position 设置或「是否随 Surface 隐藏」的开关。上表只是标准路径；排查具体产品时必须读对应的 controller，不能假定 legacy 分支仍存在，也不能假定两个分支都在运行。

### 可见性、输入与所有权

- `Transaction.reparent(leash,null)`：显示子树 detach，不是 Task 移回默认 Display。
- `WCT.setHidden`：WM 请求可见性，不是图层换父。
- `WCT.removeTask`／`TaskView.removeTask`：结束 Task，不是简单隐藏；view.release 主要撤监听和控制记录，不能当成同一 API。
- `TaskView.onComputeInternalInsets` 从宿主 touchableRegion 减去 TaskView 区域，再合并 obscured region。它是在宿主输入区域留洞，不是 Java 把 MotionEvent 转发到另一 Activity 的 View 树。
- Task、Activity、Window 与配置仍由 ATMS/WMS 管理，应用仍有自己的 ViewRoot 和输入通道。图层接入不要求同时 `WCT.reparent`，Task 可仍留在原 TaskDisplayArea。

## 流程 4：动画 leash 建立、使用与恢复

::: {.diagram caption="普通 WindowContainer 动画：插入 leash，结束恢复当前应有父层"}
```mermaid
flowchart LR
    subgraph BEFORE["动画前"]
        P1["正常父 surface"] --> S1["真实内容 surface"]
    end
    subgraph DURING["动画中"]
        P2["动画 leash parent"] --> L["leash：位置 / crop / alpha"]
        L --> S2["真实内容 surface<br/>局部位置归零"]
    end
    subgraph AFTER["动画结束"]
        P3["当前逻辑父对应的 surface"] --> S3["真实内容 surface<br/>恢复位置与 layer"]
        X["leash 清理"]
    end
    S1 -.->|"createAnimationLeash"| L
    S2 -.->|"removeLeash"| S3
    L -.-> X
```
:::

| 步骤 | 方法／调用点 | 原理 |
|---|---|---|
| 建立控制父层 | `SurfaceAnimator.createAnimationLeash` | 用 getAnimationLeashParent 建 effect leash，设置 crop、位置、alpha，再挂内容 |
| 转移几何职责 | `WindowContainer.onAnimationLeashCreated` | 真实 surface 位置归零，位移交给 leash，避免父子位置叠加 |
| 使用 | `SurfaceAnimator` 与所选 AnimationAdapter | 动画控制 leash；不因此改变 WindowContainer 逻辑父 |
| 恢复 | `SurfaceAnimator.removeLeash` | 取得 animatable 当前 getParentSurfaceControl；对象有效且未被新 leash 替代时挂回 |
| 收尾 | `WindowContainer.onAnimationLeashLost` | 重新分配 layer、更新真实 surface 位置，清理临时 leash |

`createAnimationLeash` 原样摘录：

```java
        final SurfaceControl leash = builder.build();
        t.setWindowCrop(leash, width, height);
        t.setPosition(leash, x, y);
        t.show(leash);
        t.setAlpha(leash, hidden ? 0 : 1);

        t.reparent(surface, leash);
        return leash;
    }
```

普通 WindowContainer 的动画父通常就是它的正常父 surface，但其他 Animatable 可以提供不同父层。恢复时取的是当前逻辑父，不是永久缓存的旧 parent；如果动画期间发生了合法的逻辑迁移，结束时的父层可以和开始时不同。

## 流程 5：WCT 的逻辑 reparent 怎样关联显示层级

| 步骤 | 方法／调用点 | 做了什么 |
|---|---|---|
| 记录逻辑操作 | `WindowContainerTransaction.reparent` | 记录 HierarchyOp，而非立即向 SF 发送图层换父 |
| 服务端校验与执行 | `WindowOrganizerController.applyTransaction/applyHierarchyOp` → `sanitizeAndApplyHierarchyOpForTask` | 校验并按目标 Task／TaskDisplayArea 选择迁移 |
| 更新逻辑父 | `Task.reparent` → `WindowContainer.reparent` | 移除旧父边、加入新父，必要时更新 Display、布局和 sync |
| 关联图层调整 | `Task.onParentChanged` → `WindowContainer.onParentChanged/reparentSurfaceControl` | 同步更新 surface 父，但有 animator/organizer 的职责例外 |
| 配套 | 相应 task／display／transition 调用方 | 处理 windowing mode、bounds、焦点、可见性与结束归位 |

`WindowContainer.reparentSurfaceControl` 原样摘录：

```java
    protected void reparentSurfaceControl(Transaction t, SurfaceControl newParent) {
        // Don't reparent active leashes since the animator won't know about the change.
        if (mSurfaceAnimator.hasLeash()) return;
        t.reparent(getSurfaceControl(), newParent);
    }
```

organized 且 always-on-top 的 Task 也可能由 organizer 管理 Surface。正确的理解是“逻辑迁移会关联显示层级调整，由相应控制方兑现”，而不是“任何逻辑父改变都立即裸 reparent 当前 Task Surface”。

## 生命周期、线程与性能

| 操作 | 作用与边界 |
|---|---|
| 创建时 Builder.setParent | 为新 layer 指定初始父；不是移动已有 layer |
| reparent(child,parent) | 记录已有 layer 的父边变更；布局和生命周期不是同一个操作 |
| 显式 reparent(child,null) | 事务生效后脱离显示树，句柄仍在时可保留离屏状态并重新挂回 |
| 创建时无父、root-capable | 由创建权限／参数决定能否成为显示根，不等于显式 reparent(null) |
| SurfaceControl.release | 释放本地引用，不保证服务端 layer 立刻销毁或内容当场下屏 |
| Transaction.remove | 隐藏 API：记录 reparent(null)，并立即 release 此 Java 控制对象 |
| SurfacePackage.release | 释放此包引用，不自动销毁内容 SCVH |
| 宿主 Surface 销毁 | SCVH 可保包重挂、TaskView 可隐藏；不等于应用 Task 删除 |

`RequestedLayerState.merge` 原样摘录：

```cpp
    if (clientState.what & layer_state_t::eReparent) {
        changes |= RequestedLayerState::Changes::Parent;
        parentId = resolvedComposerState.parentId;
        mNotDefCmpState.parentSurfaceControlForChild = nullptr;
        // Once a layer has be reparented, it cannot be placed at the root. It sounds odd
        // but thats the existing logic and until we make this behavior more explicit, we need
        // to maintain this logic.
        canBeRoot = false;
    }
```

这段代码解释了**显式 reparent(null) 为什么不把内容提升为显示 root**：此时对象无父，且 canBeRoot 已被清除，层级构建会把它放到 offscreen root。不要把所有 parent=null 的对象都说成同一种状态。

隐藏 `Transaction.remove` 原样实现：

```java
        public Transaction remove(@NonNull SurfaceControl sc) {
            reparent(sc, null);
            sc.release();
            return this;
        }
```

本地对象在 remove 构造期间就被 release 了，而显示树的 detach 还要等事务生效；之后不能再把这个 Java 对象当有效控制对象用。服务端 canBeDestroyed 的条件是 `!handleAlive && parentId == UNASSIGNED_LAYER_ID`；其他引用、父关系和在途资源仍会影响真正的回收。

SCVH 和宿主 View 的生命周期在各自的 ViewRoot／UI 线程上管理；TaskView 的视图事件、Shell executor 与 transition 边界需要协调；WMS 在自己的窗口同步体系中调度；SF 在事务、层级派生与合成周期应用状态。不能跨这些边界把“提交”解释成“所有状态已经同时完成”。

事务提交、层级／快照更新都有成本；新的裁剪、变换、遮挡可能改变合成策略 `[推断，具体需测量]`。不复制 buffer 不等于不绘制、不合成，也不等于零 GPU 成本。

::: {.callout .warn}
**不要把没有报错当作拓扑合法。**本地有效性检查不等于完整服务端验证；自挂父、失效父引用、父子循环与 relative-Z 环的处理也不完全相同。不要构造父子环。层级测试的 ParentBecomesTheChild 展示父挂到后代后整组失去根可达性，不是“所有非法 reparent 都统一抛异常或返回 BAD_VALUE”。
:::

# 🛠️ 应用与适用场景：分别是什么效果

## 场景总览

| 场景 | 移动的节点／父关系 | 效果与不自动改变项 | 真实调用方 |
|---|---|---|---|
| SCVH 嵌入 View | package root → SurfaceView BLAST | 独立实时 ViewRoot 显示进槽位，不迁移 Activity／进程 | `SurfaceView.reparentSurfacePackage`；`InlineSuggestionRenderService.handleRenderSuggestion`、`InlineContentView.onAttachedToWindow` |
| TaskView | Task container/leash → SurfaceView container | 整个 Task 画面承载到槽位，不必改变 Task 逻辑父 | `TaskViewTransitions.updateBounds`、`TaskViewTaskController.onTaskAppeared`（标准非 Transitions） |
| WMS 动画 leash | 内容 → leash；结束回当前父 | 整组变换，不是改 Task 归属 | `SurfaceAnimator.createAnimationLeash/removeLeash` |
| Shell Transition root | 独立 change leash → 对应显示的临时 root | 统一动画层级与排序，结束按逻辑目标归位 | `Transitions.setupAnimHierarchy`、`Transition.buildFinishTransaction` |
| IME 选父 | IME container → 目标 app 或策略父层 | 全屏共同变换／避开非全屏裁剪与放大；输入目标不是同一概念 | `DisplayContent.updateImeParent/computeImeParent` |
| 拖拽阴影 | drag surface → display overlay | 阴影脱离源窗口裁剪，原 View/窗口/Task 不迁移 | `DragDropController.performDrag`、`DisplayContent.reparentToOverlay` |
| 放大镜镜像 | mirror surface → 放大器 SurfaceView container | 镜像取样与缩放，原窗口不迁移 | `WindowMagnificationController.createMirror` |
| 已运行 Task 进分屏 | Task 逻辑父 → stage root Task | 进入分屏并继承 stage 配置 | `StageCoordinator.prepareActiveSplit`、`StageTaskListener.addTask` |
| Root Task 跨 Display | 原 TDA → 目标显示 TDA | 整个 Task 子树、Display 与配置/焦点迁移 | `RootWindowContainer.moveRootTaskToDisplay`、`Task.reparent` |
| 进入 PiP | 有条件 Task／Activity 换父 | 按任务结构与 PINNED 模式协作，不是每次都有 reparent | `RootWindowContainer.moveActivityToPinnedRootTaskInner` |
| Activity Embedding | 同 Task 的 Activity → 目标 TaskFragment | 局部 Activity 组织，不是任意跨 Task/跨屏操作 | `WindowOrganizerController.applyTaskFragmentOperation`、`ActivityRecord.reparent` |

## 场景细化：显示树操作

### SCVH 的真实使用者：输入法内联建议

`InlineSuggestionRenderService.handleRenderSuggestion` 创建 SCVH 并导出 SurfacePackage；`InlineContentView.onAttachedToWindow` 获取这个包，交给内部的 SurfaceView，后者设置 Z-order-on-top。内容提供方的 `InlineSuggestionUiImpl.releaseSurfaceControlViewHost` 负责销毁 host。

这是“独立渲染的建议 UI 嵌入输入法槽位”，不是把提供方的 Activity 放进 IME。包、内容 host 与宿主 SurfaceView 仍按前述所有权规则管理。

### Shell Transition 临时 root

1. `Transition.calculateTransitionRoots` 为参与显示创建临时 root，按共同祖先与参考层组织；它不是 SF 的显示根。
2. `Transitions.setupAnimHierarchy` 处理相应的 independent change；没有 change parent 的参与者直接挂到对应 root，并按 root offset 补偿起始位置和动画 layer。
3. `Transition.buildFinishTransaction` 取 `getOrigParentSurface` 对应的**当前逻辑结束父**，恢复父、layer、alpha、变换等；`Transitions.onFinish` 协调 finish 事务的应用与资源释放。

如果转场同时包含合法的逻辑迁移，结束父可以不同于开始父。SurfaceAnimator leash、Task container 和 Transition root 不是同一种对象，不能都当成同一个待删除的临时像素层。

### IME：跟随应用或挂回显示策略父

| 关键方法 | 行为 |
|---|---|
| `DisplayContent.shouldImeAttachedToApp` | organizer 未接管、无 magnification spec、app 控制 IME、layering target 属于 Activity、全屏且匹配 DisplayArea bounds等条件下可附到 app |
| `DisplayContent.canComputeImeParent` | 相关 layering/input target 尚未对齐时可能暂缓；overlay／Activity Embedding 有例外 |
| `DisplayContent.computeImeParent` | 返回目标 Activity surface，或 IME container 的 DisplayAreaPolicy 父 surface |
| `DisplayContent.updateImeParent` | 新父可用且需改变时 reparent，并重设 IME relative layer |

非全屏／letterbox 时，IME 可能超出 app 边界，不应被 app 裁剪；放大场景则挂到显示策略侧，避免 IME 跟着 app 一起放大。正常的回退父是 IME container 的策略父，不要一律写成 DisplayContent 根 surface。

**compute 返回 null 是暂缓，不是要求执行 reparent(ime,null)**。layering target 决定图层组织，input target 决定输入目标，不能只看输入焦点就猜父层。organizer 接管后，有它自己的管理边界。

### 拖拽阴影与放大镜的对比

- `View.startDragAndDrop` 创建独立的 drag surface 并绘制 shadow；`DragDropController.performDrag` 把它挂到 `DisplayContent.getOverlayLayer`，按显示坐标移动。`DragState.closeLocked` 通常会移除阴影；若允许向源或 drop target 转交，则有延迟／超时条件。
- `WindowMagnificationController.createMirror` 取得镜像 surface 后挂到放大器 SurfaceView 的 container，用 setGeometry 做取样和缩放；`deleteWindowMagnification` 清理镜像。原显示窗口仍在原来的树中。

镜像／抓屏有独立的权限与内容安全边界：`WindowManagerService.mirrorDisplay` 会检查 READ_FRAME_BUFFER。公开的 reparent API 不授予镜像或任意窗口的控制权。

## 场景细化：逻辑容器迁移

### 分屏

`StageCoordinator.prepareActiveSplit` → `StageTaskListener.addTask`：先清掉 child 的覆盖 bounds／windowing mode，让它继承 stage 的配置，再把现有 Task 的逻辑父改为 stage root Task。

原样摘录：

```java
    void addTask(ActivityManager.RunningTaskInfo task, WindowContainerTransaction wct) {
        ProtoLog.d(WM_SHELL_SPLIT_SCREEN, "addTask: task=%d", task.taskId);
        // Clear overridden bounds and windowing mode to make sure the child task can inherit
        // windowing mode and bounds from split root.
        wct.setWindowingMode(task.token, WINDOWING_MODE_UNDEFINED)
                .setBounds(task.token, null);

        wct.reparent(task.token, mRootTaskInfo.token, true /* onTop*/);
    }
```

退出分屏走 `prepareExitSplitScreen` 与 stage 的 removeAllTasks／deactivate 等，用 reparentTasks 把任务重新组织到外部父层，不是删除应用 Task。显示动画由对应的 transition 配合完成。

### Root Task 跨 Display

`RootWindowContainer.moveRootTaskToDisplay` → `moveRootTaskToTaskDisplayArea` → `Task.reparent(TaskDisplayArea, boolean)`：把 Task 从原显示的 TDA 换到目标显示的 TDA，移动的是整个 Task 子树。

它还涉及 canBeLaunchedOnDisplay 校验、WindowContainer.onDisplayChanged、两屏 layout／sync、配置与焦点恢复；不只是把图层接到另一个父 surface。要恢复的话，需要另一笔合法的逻辑迁移。

核心动作原样摘录：

```java
        rootTask.reparent(taskDisplayArea, onTop);

        // Resume focusable root task after reparenting to another display area.
        rootTask.resumeNextFocusAfterReparent();
```

### PiP：不是一律搬整个 Task

`RootWindowContainer.moveActivityToPinnedRootTaskInner` 根据结构处理：

- 单 Activity 且 Task 嵌套时，可能把 Task reparent 到当前 TaskDisplayArea；如果已经是 TDA 的直接子任务，就不必逻辑换父。
- 多 Activity 时，可能创建 PiP Task，只把目标 Activity 从原 Task／TaskFragment reparent 进去，其他 Activity 保留在原处。
- 还要处理 ready／layout defer、PINNED 模式与原父记录；退出时 `Task.setWindowingModeInner` 的相应路径可以把 Activity 挂回原 Task。

所以 PiP 的效果由模式、bounds、逻辑迁移和动画协作完成，不是“调用 reparent 就变画中画”。

### Activity Embedding：同 Task 的 Activity 换 TaskFragment

`WCT.reparentActivityToTaskFragment` → `WindowOrganizerController.applyTaskFragmentOperation` 的相关 operation → `ActivityRecord.reparent`。

这条链路会校验 Activity token、目标和可嵌入权限，并要求目标与 Activity 同属一个 Task；然后收集旧父、目标及 Activity 的 transition change。失败时回报 organizer。这个受限能力不是全局 Task 管理权，也不是跨屏 API。

## API 速查

| API／机制 | 用途 | 范围与注意点 |
|---|---|---|
| `SurfaceControl.Transaction.reparent/apply` | 图层父边与事务提交 | reparent 是 public SDK API；须持有有效控制对象，不因此获得其他窗口句柄 |
| `SurfaceControl.release` | 释放本地控制引用 | 不保证同步服务端销毁 |
| `Transaction.remove` | detach 加本地 release | 隐藏 API，不作普通 app 示例 |
| `SurfaceControlViewHost(Context,Display,InputTransferToken)` | 公开 SCVH 构造器 | token 从已 attach 的 root surface control 获取，不在 app 中 new 隐藏构造器 |
| `View.getRootSurfaceControl` → `AttachedSurfaceControl.getInputTransferToken` | 获取宿主输入 token | 需已 attach 且具有输入通道；没有直接 public SurfaceView.getInputTransferToken |
| SCVH `setView(View,int,int)`／`relayout(int,int)` | 设置或更新内容尺寸 | 正式 SDK 36 public；不要误用隐藏 WMP 重载或未收录的 flagged LayoutParams |
| `SurfaceView.setChildSurfacePackage/clearChildSurfacePackage` | 接入或清理 package | 接收方接管包引用；clear 不自动 host.release |
| `SurfaceView.getHostToken` | 旧 IBinder token API | public 但已 deprecated；推荐新 token 路径 |
| `TaskView` | 整 Task 嵌入 | WM Shell 库，不是普通 SDK widget |
| `WindowContainerTransaction.reparent` | 逻辑 Task 迁移 | 隐藏／Test API 与 organizer／系统权限边界，public 声明不代表普通 SDK 可调用 |
| 原始 TaskFragment organizer 操作 | 受限 Activity 嵌入组织 | 与公开 Activity Embedding 封装、全局任务管理权分开 |

## 典型用法

### 示例一：普通 Activity 的 SCVH 槽位

`compileSdk/minSdk 36`，置于 onCreate，常规 imports 略。这个示例选择“Surface 销毁时销毁 host、重建时创建新 host”，不是框架保留旧 package 自动重挂的策略。交给 SurfaceView 的包不由交付者另行 release。

```java
SurfaceView sv = new SurfaceView(this);
sv.setZOrderOnTop(true);
sv.setFocusableInTouchMode(true);
sv.getHolder().addCallback(new SurfaceHolder.Callback() {
    private SurfaceControlViewHost host;
    @Override public void surfaceCreated(SurfaceHolder holder) {
        Rect r = holder.getSurfaceFrame();
        host = new SurfaceControlViewHost(sv.getContext(), sv.getDisplay(),
                sv.getRootSurfaceControl().getInputTransferToken());
        Button content = new Button(sv.getContext());
        content.setText("SCVH embedded view");
        content.setOnClickListener(v -> content.setText("Clicked"));
        host.setView(content, r.width(), r.height());
        sv.setChildSurfacePackage(host.getSurfacePackage());
        sv.requestFocus();
    }
    @Override public void surfaceChanged(SurfaceHolder h, int f, int w, int height) {
        if (host != null) host.relayout(w, height);
    }
    @Override public void surfaceDestroyed(SurfaceHolder h) {
        sv.clearChildSurfacePackage();
        if (host != null) { host.release(); host = null; }
    }
});
setContentView(sv);
```

这里没有直接 `new InputTransferToken`，也没有把 `getChildSurfacePackage()` 的借用对象 release。普通 Activity 的 Surface 回调里 root 已经 attach；如果换成其他时机或无输入通道的宿主，就要处理 root/token 不可用的边界。

### 示例二：已经合法持有的图层换父

置于持有合法 SurfaceControl 的控制类中；child/parent 是借用参数，由其所有者管理生命周期。这不是获取任意 app 窗口控制权的办法，也不替代 setChildSurfacePackage 的完整嵌入协议。

```java
static void moveOwnedLayer(SurfaceControl child, SurfaceControl parent,
        float localX, float localY) {
    try (SurfaceControl.Transaction t = new SurfaceControl.Transaction()) {
        t.reparent(child, parent)
                .setPosition(child, localX, localY)
                .show(child)
                .apply();
    }
}
```

localX/localY 是相对新父的坐标；想保持屏幕几何时需要计算补偿，并核对矩阵／crop／alpha／排序。恢复父和释放资源仍由所有者另行协调，不应在借用的 helper 里随意 release 参数。

::: {.callout .warn}
**源码 public 不等于普通 app SDK 能力。**SCVH 与图层 API 的公开入口、TaskView Shell 库、WCT 任务组织器、镜像权限各有边界。示例 API 已核对正式 SDK 36，未做实机编译／交互验证；产品窗口、flag 与输入策略仍需设备验证。
:::

## 不适用场景与替代方案

| 需求 | 为什么不能只靠图层 reparent | 替代方式 |
|---|---|---|
| 普通应用任意嵌入其他 app Activity | 不会获得 Task／窗口组织权或更新生命周期 | 有权限的 TaskView／系统嵌入方案；应用内嵌入按公开能力选择 |
| 迁移 Java View 布局 | 图层不是 Java View 父节点，普通 View 也未必有独立 layer | Java ViewGroup 层级及布局协议 |
| 真正 Task 跨屏／分屏／PiP | 模式、配置、Display、焦点未更新 | WMS／WCT 对应逻辑迁移和 transition |
| 两个宿主同时显示同一 package 内容 | 包副本仍指同一个物理 root，只能有一个物理父 | 独立 SCVH 内容实例，或有权限的镜像并另设计交互 |
| 修复 embedded 输入／BACK | 显示父改变不等于输入宿主与焦点路由改变 | 完整 SCVH 宿主协议、输入／焦点／BACK 专项核对 |
| 保存静态预览 | 为静态图片保持完整活动层级未必合适 | 正规 snapshot／截图流程，遵守内容安全规则 |
| 仅隐藏内容 | detach 或销毁可能改变资源状态，不是所有隐藏需求都要换父 | 按所有者协议选择 show/hide、alpha 或 WCT requested visibility |

## 常见坑与排查

| 现象 | 回溯细节 | 排查方向 |
|---|---|---|
| 换父后移位或裁掉 | 局部 transform 未补偿，新父 crop 不同 | 同时查新旧父几何、子局部位置、bounds/crop |
| child.show 但仍看不到 | 祖先隐藏／alpha、离屏 root、遮挡或事务未生效 | 查完整父链和合成／present，不能只看 child 状态 |
| 图层消失但没统一异常 | 失效控制引用、无父、非法父子环或 relative-Z 关系 | 核对 handle 与拓扑，不能把没抛异常当合法 |
| SCVH 可见但不能点击／走焦 | 裸 reparent 未完成宿主关联，或输入 token／焦点不匹配 | grant/update input channel、embedded focus、host token、Z-order与宿主状态 |
| TaskView 点击变成宿主响应 | 宿主 touchableRegion／obscured region、bounds 配置有误 | onComputeInternalInsets、WCT bounds、输入窗口与焦点 |
| 动画结束跳回错误父层 | finish 默认恢复父未修正，或盲用旧 parent | TaskView finish 重挂、WMS 当前父与位置/layer恢复 |
| Surface 销毁后任务还在 | detach/hidden 与 removeTask 是不同语义 | 查任务管理状态，不把宿主 Surface 当 Activity 生命周期 |
| 立即 release 交付包后异常 | 接收方已经接管包引用 | 不重复释放；内容提供者只按协议 release host |
| release 后画面还在 | 父关系／其他控制引用保持 layer 存活 | 本地引用、显示可达性、服务端 canBeDestroyed 分开 |
| IME 突然被裁／放大 | 错把非全屏或 magnified app 当 IME parent | shouldImeAttachedToApp、canComputeImeParent 与策略父 |

建议按顺序检查：**对象身份 → 逻辑父和图层父 → 几何/可见 → 事务/finish → 输入关联 → 所有权与销毁**。Winscope／SurfaceFlinger 层级和 WMS task/window 信息应关联到具体对象、显示和采样时刻；单个 layer 存在或 apply 返回，都不是 present 的证据。

# 🤔 苏格拉底提问：检验是否真的分清了树

## 基础检验

**Q1 [概念澄清/L1]**：TaskView 里的 Activity 是否成为宿主 ViewGroup 的子 View？

<details>
<summary>💡 参考思路</summary>

不是。Task 的图层进入宿主 SurfaceView container，应用仍有自己的 ViewRoot、Activity 与输入通道。`TaskViewTransitions.updateBounds` 操作 leash 和 WCT bounds，没有把应用 Java View 加进宿主 ViewGroup。

</details>

**Q2 [假设探查/L2]**：复制 SurfacePackage，能让内容同时有两个显示父层吗？

<details>
<summary>💡 参考思路</summary>

不能。包副本只增加独立控制引用，仍指向同一个 root。最后的有效父边改变显示归属，不会复制内容树。要两个独立 host，或合法镜像；镜像也不自动提供独立输入与内容实例。

</details>

## 进阶追问

**Q3 [因果追问/L3]**：如果省略动画结束时从 leash 挂回真实内容，会怎样？

<details>
<summary>💡 参考思路</summary>

内容可能继续受旧父变换或裁剪；leash 脱离显示树后，子树也可能不可见。`SurfaceAnimator.removeLeash` 取当前 getParentSurfaceControl 恢复，`WindowContainer.onAnimationLeashLost` 还处理位置与 layer。只删包装层而不先正确归位，不能算完成动画清理。

</details>

**Q4 [边界测试/L4]**：为什么 release 后画面可能还在，但继续使用同一 Java SurfaceControl 会出错？

<details>
<summary>💡 参考思路</summary>

release 释放本地引用，使这个对象不能继续作为有效控制句柄；服务端仍可能由父边或其他 handle 保持存活。显式 detach、最后 handle 消失和服务端销毁不是一个事件。`Transaction.remove` 在记录 reparent(null) 后立即 release，显示变化还等事务应用。

</details>

**Q5 [关联迁移/L5]**：把 surface 挂到另一显示的父层，就完成 Activity 跨屏了吗？

<details>
<summary>💡 参考思路</summary>

没有完整更新逻辑 Display 归属、配置、启动合法性和焦点。标准跨屏 root Task 路径是 `RootWindowContainer.moveRootTaskToDisplay` 与 `Task.reparent`，还会处理布局、sync与恢复焦点。仅换图层父不能代替这一协议。

</details>

## 思想实验 🧪

宿主 A、B 分别接入同一 SCVH root 的包引用。B 再次换父后，A 仍保存包；此时 A 销毁 Surface，但没有通知内容提供者销毁 host。请分别判断 A 的包对象、root 的当前父、内容 ViewRoot、输入宿主是否仍然有效。若把 A 的“清包”改成直接 host.release，又会怎样？

<details>
<summary>💡 参考思路</summary>

保存包引用不等于拥有当前父边。root 挂在哪取决于有效的图层事务；输入宿主还要按 attach/update 协议核对。不能从 A 的包对象存在，推断它仍在显示和接收输入。A 清包只影响自己的引用和挂接协议，不自动等价于销毁 host；直接 host.release 会 teardown 共享的内容生产者，使 B 也不能继续依赖这套 ViewRoot。这个实验是在揭示单 root 多宿主的所有权冲突，不是推荐的产品用法；具体竞态要按调用顺序验证。

</details>

## 终极问题 🏆

**Q6 [反向论证/L6]**：有人说“reparent 不复制 buffer，所以永远免费；既然图层都搬好了，WMS 不需要参与”。怎样反驳？

<details>
<summary>💡 参考思路</summary>

不复制 buffer 只描述这个操作不重建内容，不代表事务、层级快照、输入相关几何和合成策略没有代价。不同裁剪／变换／遮挡可能改变 GPU/HWC 工作，需测量。更重要的是显示树不能替代 Task/Activity 的逻辑父、Display 配置、权限与焦点；分屏、跨屏、PiP、TaskFragment 场景都由对应 WMS/WCT 协议协作。合法方案复用内容，但不会省掉必要的逻辑、输入和生命周期管理。

</details>

# 🗺️ 知识地图

## 一句话总结

> reparent 回答“已有内容挂在哪棵树”，完整工程场景还必须回答“谁调度、谁接收输入、谁拥有资源、何时归位与销毁”。

## 核心要点（记住这 3 点就够了）

1. **先分树**：Java View、WMS 逻辑容器、SF 图层不是同一棵树；WCT 与 SurfaceControl.Transaction 也不是同一事务。
2. **再分场景**：SCVH 内 BLAST、TaskView 外 container、动画 leash、IME 策略父、overlay、镜像、真正 Task 迁移，父对象与效果各不相同。
3. **最后查配套**：几何、可见性、输入、finish 事务、控制引用与内容生命周期必须一起验证。

## 延伸学习

- [Layer 概念](09_Android_Layer_概念.html)：身份、requested state、层级、snapshot、buffer 与销毁；本篇强调换父及使用场景。
- [Task 管理](07_Android_WMS_Task_管理机制.html)：任务逻辑结构、可见性和焦点，不等于单纯 SF 父边。
- [Transition 三视角](11_Android_Transition_应用_Shell_WMS_三视角.html)：临时动画 root、finish 与当前逻辑结束父。
- [起始窗机制](12_Android_起始窗_StartingWindow_机制.html)：原窗、副本、两类 leash 与事务边界。
- [SCVH 焦点与 BACK 专项](../surface-control-view-host.html)：该篇按 Android 17 编写，与本篇 Android 16 的 API／调用链不可直接混用。
- [ViewGroupOverlay](01_Android_ViewGroupOverlay.html)：Java View 绘制/覆盖机制，不要仅因“父关系变化”就当作同一种窗口 reparent。
- **实践建议**：先观察同一内容换父前后的层级与位置，再分别触发隐藏、detach、release；TaskView实验按启用分支观察 start/finish 事务，跨屏实验同时检查 Task Display 与输入焦点，不只看画面。

# 源码路径参考

| 主题 | 标准相对路径／关键符号 |
|---|---|
| Java 事务／引用 | `view/SurfaceControl.java`：Transaction.reparent/apply/remove、release |
| JNI | `frameworks/base/core/jni/android_view_SurfaceControl.cpp`：nativeReparent |
| GUI 请求态 | `gui/SurfaceComposerClient.cpp`、`LayerState.cpp`：Transaction::reparent/apply、layer_state_t::updateParentLayer |
| SF 应用／层级 | `sf/SurfaceFlinger.cpp`；`sf/FrontEnd/LayerLifecycleManager.cpp`、`sf/FrontEnd/RequestedLayerState.cpp`、`sf/FrontEnd/LayerHierarchy.cpp`、`sf/FrontEnd/LayerSnapshotBuilder.cpp`；LayerHierarchyBuilder 实现在 LayerHierarchy.cpp |
| SCVH／宿主 | `view/SurfaceControlViewHost.java`、`SurfaceView.java`、`WindowlessWindowManager.java`、`ViewRootImpl.java` |
| Embedded 输入 | `wm/WindowManagerService.java`：grantInputChannel、updateInputChannel；宿主 embedded focus 协议 |
| 内联建议 | `frameworks/base/core/java/android/service/autofill/InlineSuggestionRenderService.java`；`frameworks/base/core/java/android/widget/inline/InlineContentView.java` |
| TaskView 标准实现 | `shell/taskview/TaskView.java`、`TaskViewTaskController.java`、`TaskViewController.java`、`TaskViewTransitions.java` |
| WCT／逻辑 Task | `window/WindowContainerTransaction.java`；`wm/WindowOrganizerController.java`、`WindowContainer.java`、`Task.java`、`ActivityRecord.java` |
| 分屏 | `shell/splitscreen/StageCoordinator.java`、`StageTaskListener.java` |
| 跨屏／PiP | `wm/RootWindowContainer.java`：moveRootTaskToDisplay、moveRootTaskToTaskDisplayArea、moveActivityToPinnedRootTaskInner |
| WMS 动画 | `wm/SurfaceAnimator.java`、`WindowContainer.java` |
| Shell 转场 | `wm/Transition.java`；`shell/transition/Transitions.java` |
| IME | `wm/DisplayContent.java`：updateImeParent、computeImeParent、shouldImeAttachedToApp、canComputeImeParent |
| 拖拽 | `view/View.java`；`wm/DragDropController.java`、`DragState.java`、`DisplayContent.java` |
| 放大镜 | `frameworks/base/packages/SystemUI/src/com/android/systemui/accessibility/WindowMagnificationController.java`：createMirror、deleteWindowMagnification |

## 变更记录

| 日期 | 版本 | 说明 |
|---|---|---|
| 2026-11-17 | v1.0 | 初稿：区分三棵树；核对 SCVH/TaskView 精确父层、标准与车机边界、SF 前端与引用生命周期；覆盖动画、IME、拖拽、镜像、分屏、跨屏、PiP与TaskFragment；补API示例、输入/同步/所有权排障和苏格拉底问答 |
| 2026-11-27 | v1.1 | 文字可读性整理：长句拆短、电报体补主语；事实、结构与源码摘录不变 |
