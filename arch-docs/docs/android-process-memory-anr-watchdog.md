---
title: "Android 进程优先级与稳定性：OOM、LMKD、冻结、ANR 与 Watchdog"
date: "2026-11-27"
summary: "从组件和依赖的变化一路追到优先级怎么算出来；再往后各管一段：LMKD 管内存压力下的回收，Binder/cgroup 冻结和页面整理管后台的持有成本，ANR 分源取证，Watchdog 盯系统关键线程。状态、执行、内存和故障处置各有边界，本文分别讲清。"
status: "评审中"
version: "v1.3"
author: "我"
---

::: {.callout .info}
**源码基线：Android 16。** 同版本不同修订、产品配置与厂商树可能有差异。定位使用类名与方法名，不用固定行号。

`am/` = `frameworks/base/services/core/java/com/android/server/am/`；`wm/` = 同层 `com/android/server/wm/`。本文区分静态代码事实与设备运行配置，不把默认 flag、阈值和 profile 当作所有设备的实际值。内核 Binder/reclaim 全部细节和 native crash 恢复不是本文的完整覆盖范围。

本轮把此前被压缩掉的实现链、代码、诊断示例和问答都恢复了回来，并补了跨阶段的连续场景解释。建议的读法：先走完两条主流程，再按需查冻结、ANR 和 Watchdog 三个专节。
:::

<span id="先解决五类困惑"></span>

# 阅读目标与范围

本文解决五类问题：后台进程为什么没有立刻被杀，同 adj 的两个进程为什么表现不同，Java 堆不大为什么仍被 low-memory kill，没有 CPU 是冻结还是阻塞，dump 已经产生为什么却没有终止进程或重启。

输入 ANR 的输入派发部分见[输入事件全链路](study/05_Android_输入事件分发全链路.html)；跨进程等待见[Binder IPC 与并发](android-binder-ipc-concurrency.html)；system_server 建立与恢复见[开机和系统服务生命周期](android-boot-system-service-lifecycle.html)；组件执行与恢复见[AMS 组件与恢复](android-ams-components-recovery.html)。

# 第一性原理：为什么必须分开管理

## 一句话定义

> Android 先根据组件状态与进程依赖计算重要性、动态能力和 CPU 策略，再由压力回收、冻结、应用 ANR、系统 Watchdog 各自处理不同问题。

“OOM”至少有三个语境：Java 分配失败抛 `OutOfMemoryError`；OOM adjustment 表示进程保留重要性；内核最终 OOM 在极端压力下选择牺牲对象。`OomAdjuster` 是重要性计算与应用机制，不是应用 GC 或 Java 堆溢出监控器。

## 五个基本事实

1. **活着不等于工作**：被冻结或阻塞的进程仍可占内存。
2. **被依赖也有价值**：没有界面的后端可能正在服务可见应用。
3. **内存口径不同**：分配量、驻留量、共享分摊量回答不同问题。
4. **不响应未必缺内存**：锁、IPC、I/O、调度与回收都能造成延迟。
5. **观察不等于处置**：超时确认、取证、终止是不同阶段；取证期间现场可能已经变化。

## 从零重建

先看两个极端为什么都不行：应用一退后台就退出，用户返回时要重新启动，损失返回速度；全部保留着不杀，大家又要争抢资源。如果只按进程自己有没有 UI 来排序，会把可见应用依赖的服务或 provider 误算成低价值后台。所以计算分两步：第一步从进程自身的组件状态算，第二步把 client → host 依赖传播进去。连接或组件状态一旦变化就必须重算，不能把某一次提升永久保留下来。

单个分数也表达不了全部策略。比如某个进程需要动态能力，但不一定需要 top CPU 组；另一个进程重要性接近，却因为依赖或 CPU-time 能力不能冻结。所以输出拆成四份：procstate、adj、capability、sched group。

正常时把进程留在缓存里，靠缓存上限、冻结和页面整理把持有成本降下来。等到有压力了，再结合 stall、swap、reclaim 和候选策略决定回收谁。在这之外，系统还独立检查两件事：应用的工作有没有超过期限、系统关键工作是否还在推进。资源策略只能改善执行条件，它替业务解不了锁，也补不上一个永远不会来的 Binder reply。

# 费曼讲解：空间有限的共享工作室

正在接待访客的团队最重要；没有接待桌、但为前台提供材料的后端也重要；只留工具等下次使用的团队可以缓存。

procstate 像“团队在做什么”；adj 像“腾出它的空间会影响多大”；capability 像“当前条件下能办理哪些事项”；sched group 像“工作台使用政策”。冻结让待命团队停工但工具仍在；页面整理把冷工具移到更慢的储存区；LMKD 在空间压力下选择腾出资源。ANR 是工单未按期限完成，Watchdog 是关键调度岗位不能继续推进。

::: {.callout .warn}
**类比局限**：依赖是有传播约束的有向图，不是朋友关系自动保活。共享页不能按工具箱简单相加。冻结需要 Binder/cgroup 协调；LMKD 也不是永远搬走最近使用表的最后一项。
:::

几个容易混的点：两个进程“同 adj”，不代表它们的四维策略完全相同；Java capability 不是 Linux capability；后台 compaction 既不是 ART 移动 Java 对象，也不是内核的物理页 compaction。

# 架构设计：谁负责哪种状态

| 组件 | 责任与关键数据 |
|---|---|
| `ProcessStateController` | 状态提交与更新入口；Activity 状态可异步推送 |
| `ProcessRecord` / `UidRecord` | 进程实例、当前/已应用策略和 UID 聚合 |
| `OomAdjusterImpl` / `OomAdjuster` | 具体初值/传播算法及共用应用、UID、冻结政策 |
| `ProcessList` / LMKD | LRU 与 adj 协议桥；daemon 判断压力、候选和终止 |
| `CachedAppOptimizer` / `ProcessCachedOptimizerRecord` | pending、frozen、整理状态，Binder 协调与节流 |
| `AppProfiler` / `ActivityThread` | 采样、UI 隐藏提示、应用主线程 callback |
| `AnrHelper` / `ProcessErrorStateRecord` / `StackTracesDumpHelper` | 去重队列、错误处置、带预算的 Java/native 取证 |
| `Watchdog` / `HandlerChecker` | 系统关键 Handler/Monitor 活性与自身进程处置 |

::: {.diagram caption="状态与依赖产生策略，压力和期限由不同执行者响应"}
```mermaid
flowchart TB
    C["组件状态 + client → host依赖"] --> P["ProcessStateController<br/>提交与触发更新"]
    P --> O["OomAdjusterImpl + OomAdjuster<br/>初值 → 传播 → 应用"]
    O --> A["adj → ProcessList → LMKD"]
    O --> S["procstate + UID capability<br/>框架策略 / 通知"]
    O --> G["sched group<br/>CPU资源政策"]
    O --> F["冻结资格<br/>CachedAppOptimizer"]
    M["PSI / memevents / vmstats<br/>watermark / swap / thrashing"] --> L["LMKD压力判断与选择"]
    A --> L --> K["进程终止与退出记录<br/>不是主线程GC"]
    F --> R["Binder + cgroup<br/>冻结 / 条件性页面整理"]
    T["输入 / 组件期限"] --> N["AnrHelper → 错误状态<br/>取证与处置分支"]
    H["系统关键Handler / Monitor"] --> W["Watchdog<br/>系统活性检查"]
```
:::

## 先核构造，再判断默认算法

先看本基线的构造链：`ActivityManagerService` → `ProcessStateController.Builder.build` → `ProcessStateController` 构造 → 直接 `new OomAdjusterImpl`。AMS 拿到实例后通过 `getOomAdjuster` 保存。

`OomAdjusterImpl` 继承自 `OomAdjuster`：具体的遍历和政策放在子类 Impl，共用的应用、UID、冻结逻辑放在父类。所以看到调用栈落到父类方法，不能据此断定用的是旧算法。

原样构造片段：

```java
        mOomAdjuster = new OomAdjusterImpl(ams, processList, activeUids, handlerThread,
                mGlobalState, oomAdjInjector, callback);
```

注意这个构造点不存在 Modern/旧实现的选择分支。内部的批处理、连接优化和冻结 flags 都不是构造选择器；更换代码修订时，应先检查构造，再去比较算法。

<span id="四个维度两个旁轴"></span>

## 四个维度与两个旁轴

| 维度 | 含义 | 应该另外检查什么 |
|---|---|---|
| procstate | `ActivityManager.PROCESS_STATE_*` 当前重要性类别 | 不等于 adj、CPU nice 或 ANR deadline |
| adj | `ProcessList.*_ADJ` 保留重要性，登记并写 `oom_score_adj` | 当前内存和压力另算，不是必杀判决 |
| process/UID capability | `PROCESS_CAPABILITY_*` 动态 mask，UID 按位聚合 | 不是 permission grant 或 Linux 能力 |
| sched group | `SCHED_GROUP_*` 映射资源组和线程政策 | 实际调度延迟、大核/小核需设备证据 |
| 冻结 | policy、pendingFreeze、isFrozen 是资格、排队、实际状态 | cached 不等于已冻，已冻不等于死亡 |
| 内存 | heap、RSS、PSS、swap 观察不同对象 | 单个数值不能解释全部压力与退出 |

`OomAdjuster.updateAppUidRecLSP` 做的是 UID 级聚合：把同 UID 各进程的 procstate 聚合成其中更重要的类别，capability 按位 OR，再合并 FGS 等信息。同一个 UID 下可以同时存在可见 PID 和 cached PID；但 UID mask 并不会把每个 PID 的 adj、CPU 组和冻结状态统一掉。

## 状态和依赖怎样影响优先级

| 输入 | 作用与边界 |
|---|---|
| Activity | `computeOomAdjLSP` 识别 top，`OomAdjWindowCalculator` 汇入其他 Activity 状态；top、visible、resumed 分开 |
| FGS | 自身没有更重要用途时，按类型提升可感知 adj/FGS 状态；short FGS 另有能力与过期政策 |
| service/provider | `computeServiceHostOomAdjLSP` / `computeProviderHostOomAdjLSP` 按 client 与连接条件传播 |
| cached/empty | 无更重要用途时，由 LRU、状态和组安排返回价值；empty 不等于零内存 |

术语先对齐：client 是使用方，host 是提供方。`BIND_INCLUDE_CAPABILITIES` 只控制能力传递的一部分，它不代表全部 adj、CPU、防冻结规则，更不会把动态能力永久写进权限数据库。

## 关键取舍

| 决策 | 替代方案的不足 | 代价 |
|---|---|---|
| 多维输出 | 单等级混淆生存、能力和 CPU | 同时看多字段 |
| 依赖与局部更新 | 只看自身误杀 host，次次全量昂贵 | 环、可达集、LRU/UID 全局处理 |
| 保留 cached 并限数量/年龄 | 退后台即退出损失返回速度 | 保留不是承诺 |
| 压力反馈 | 字节阈值描述不了 stall/swap | 多原因、多配置 |
| Binder 协调冻结与整理节流 | 直接停或反复整理有竞态 | 重试、异常、swap/refault |
| 分源 ANR 与关键 Watchdog | 单一计时或只看 PID 不懂完成义务 | 取证延迟、控制器与覆盖范围 |

<span id="优先级怎样算出来"></span>

# 主流程一：组件变化怎样变成实际策略

## 先跟一个可见客户端与无界面后端

用一个例子走完整条链：可见应用 A 使用进程 B 的服务，A 的 Activity 状态和服务连接共同影响 B。如果只看“B 没有界面”，会误把它降到 cached；反过来，如果把某次提升永久保留，A 返回后台或解绑之后 B 又无法正确降级。正确的过程是：先提交状态，再计算自身，然后传播依赖，安排 cached 梯度，最后分别应用各路输出。

`ProcessStateController` 先把暂存事件提交掉。变化源可能是 Activity、FGS 或连接，并不要求每次都由同一个 Activity 方法触发。提交之后才运行相应的目标更新或批量 OOM 更新，这样才避免出现“字段改了一半就按旧连接算完”的解释。

`OomAdjusterImpl.computeOomAdjLSP` 先为进程建立自身初值，`computeConnectionsLSP` 再沿 client → host 方向有条件地传播。传播可能让没有 UI 的 B 得到更重要的状态，也可能影响它的能力、CPU 或防冻结资格。这些输出各有各的条件，不能笼统合并成一个“保活等级”。

传播结束并不等于 LMKD 已经收到值。`applyOomAdjLSP` 会比较当前值和已应用值，再经 `ProcessList.setOomAdj/batchSetOomAdj` 发登记；CPU 组的工作另外走 Handler；UID 汇总再单独更新；冻结资格这边可能安排 pending、取消 pending 或解冻。所以 dump 里看到 cur/set 有差异时，要回到这些边界上找原因，不要直接判算法错误。

A 停止可见或解除连接后，还要重新计算一遍。如果 B 没有其他更重要的用途，就可以进入 cached/empty 相关政策；它也可能仍被另一个 client 或组件保护着。`applyLruAdjust` 和 `updateAndTrimProcessLSP` 负责处理数量、年龄等条件，但不保证“没有内存压力就永远保留”。

::: {.diagram caption="状态提交、依赖传播和实际应用分开进行"}
```mermaid
sequenceDiagram
    participant C as 状态源
    participant P as ProcessStateController
    participant O as OomAdjusterImpl
    participant B as OomAdjuster共用层
    participant L as ProcessList / LMKD
    C->>P: Activity / FGS / 连接变化
    P->>P: commitStagedEvents
    P->>O: updateOomAdjLocked<br/>partial 或 fullUpdateLSP
    O->>O: computeOomAdjLSP<br/>计算自身初值
    O->>O: computeConnectionsLSP<br/>有条件传播至host
    O->>B: applyLruAdjust
    O->>B: postUpdateOomAdjInnerLSP
    B->>L: setOomAdj / batchSetOomAdj
    B->>B: 调度组入Handler<br/>procstate / capability与UID更新
    B->>B: 冻结资格回调<br/>安排、取消或解冻
```
:::

| 步骤 | 方法 | 工作与后续依赖 |
|---|---|---|
| 1 | `ProcessStateController.runUpdate/commitStagedEvents` | 提交暂存状态，目标、全量和 batch 入口可不同 |
| 2 | `OomAdjusterImpl.performUpdateOomAdjLSP/computeOomAdjLSP` | 维护序列/top，计算自身四维初值 |
| 3 | `OomAdjusterImpl.computeConnectionsLSP` | procstate 与 adj 双遍，经 host 方法有条件传播 |
| 4 | `OomAdjuster.applyLruAdjust/updateAndTrimProcessLSP` | LRU/connection group 安排 adj，数量/empty 年龄另处理 |
| 5 | `OomAdjuster.applyOomAdjLSP`、`ProcessList.setOomAdj/batchSetOomAdj` | cur/set 比较，单发或批发；CPU 工作另入 Handler |
| 6 | `OomAdjuster.updateUidsLSP`、`ActivityManagerService.OomAdjusterCallback.onProcessFreezabilityChanged` | UID 聚合及启用 freezer 后的安排/取消/解冻 |

`OomAdjusterImpl.computeConnectionsLSP` 第一遍的原样片段：

```java
        ProcessRecord proc = mProcessRecordProcStateNodes.poll();
        while (proc != null) {
            mTmpOomAdjusterArgs.mApp = proc;
            mComputeConnectionsConsumer.accept(mTmpOomAdjusterArgs);
            proc = mProcessRecordProcStateNodes.poll();
        }
```

在这第一遍之后还有 adj 节点的第二遍。局部更新会收集可达进程，必要时重做 LRU/UID，整个过程不能简化成“每个进程做一次自身赋值”。

<span id="从优先级到-lmkd-终止"></span>

# 主流程二：登记、压力判断与终止

这条链由 AMS/ProcessStateController/OOM 计算，经 ProcessList 送往 LMKD，不是 PMS 按 APK 大小杀应用。

## 登记优先级不是立即杀进程

`ProcessList` 把 PID、UID、adj 发给 LMKD；LMKD 的 `cmd_procprio/apply_proc_prio` 校验范围、进程类型和 leader，写 adj 并登记候选。登记只是建立了以后选择对象的依据，不能仅凭登记日志就推出“正在发生 low-memory kill”。另外，连接状态还会影响命令是否送达；写入的“set”也不是一次内核读回的证据。

## 压力输入不是 Java 堆百分比

LMKD 先尝试建立 PSI 监控，再结合 memevents 或回退 vmstats 获得辅助信息。PSI 表示资源压力下工作无法推进的时间；memory 的 some 和 full 含义不同。watermark、swap、thrashing、critical stall、direct reclaim 时间和 pending kill 共同参与判断。

某次事件只说明系统应该重新评估一遍。条件不足或已经有 pending kill 时，本轮可以不再终止进程；具体门槛取决于属性、配置和当时的统计，不要把未知设备的参数写成版本固值。

## 选中候选还要再次检查

`find_and_kill_process` 在满足下限的 adj 桶中由高向低扫描。同桶内怎么选、到可感知范围的 heaviest 分支、无效记录和 hook 都会改变结果。`kill_one_process` 如果发现内存已经在别处释放，可以跳过本次 kill。

真正需要终止时，由 Reaper 的 PID/pidfd 路径和退出等待推进。之后的统计、回报和 `AppExitInfoTracker` 关联退出记录各归各做。信号 9 本身不等于 LMKD；退出记录要和压力原因放在一起看。

还有一处命名容易混淆：LMKD 的 `NOT_RESPONDING` 是它的内存压力选择原因，不等于 AMS 已经认定了一份应用 ANR。kill 日志里估计的 RSS 回收量也不是“已经完成释放”的即时读数；终止请求、确认死亡和全局压力缓解要分别关联。

::: {.diagram caption="优先级登记与压力选择分离，选中也不等于必杀"}
```mermaid
flowchart TB
    P["ProcessList<br/>PROCPRIO / 批量PROCS_PRIO"] --> R["apply_proc_prio<br/>校验、写adj、登记"]
    E["PSI事件与轮询<br/>memevents / vmstats"] --> D["__mp_event_psi<br/>watermark / swap / thrashing / stall"]
    D --> Q{"pending kill或条件不足？"}
    Q -->|是| N["本轮不终止"]
    Q -->|否| V["reason + min_score_adj"]
    R --> C["find_and_kill_process<br/>adj桶与桶内选择"]
    V --> C --> K["kill_one_process<br/>核候选有效性"]
    K --> H{"hook已释放内存？"}
    H -->|是| N
    H -->|否| S["Reaper::kill<br/>终止与退出等待"]
    S --> B["统计 / 回报 / 退出记录<br/>继续评估压力"]
```
:::

| 步骤 | 方法 | 事实与边界 |
|---|---|---|
| 1 | `ProcessList.setOomAdj/batchSetOomAdj/writeLmkd` | PID/UID/adj 协议，连接影响送达 |
| 2 | `lmkd.cpp::cmd_procprio/apply_proc_prio` | 校验、写 adj、登记候选 |
| 3 | `lmkd.cpp::init_psi_monitors/init_memevent` | PSI 注册必须成功，memevents 可回退 vmstats |
| 4 | `lmkd.cpp::__mp_event_psi/memevent_listener_notification` | 事件/轮询产生 reason 与候选下限，核 pending 条件 |
| 5 | `lmkd.cpp::find_and_kill_process/kill_one_process` | adj 桶、桶内选择、有效性及 hook |
| 6 | `Reaper::kill`、`AppExitInfoTracker.scheduleNoteLmkdProcKilled` | 终止等待及退出记录关联 |

`lmkd.cpp::kill_one_process` 的原样片段：

```cpp
    if (result > 0) {
      /*
       * Memory was freed elsewhere; no need to kill. Note: intentionally do not
       * pid_remove(pid) since it was not killed.
       */
      ALOGI("Skipping kill; %ld kB freed elsewhere.", result * page_k);
      return result;
    }
```

critical stall 有降低候选下限的分支，因此可感知/前台并不是无条件免退出。但反过来，critical 事件也不保证立刻杀掉当前 top。“最大 adj 必死”这个说法只保留了扫描方向，漏掉了其余政策和验证。

::: {.callout .danger}
LMKD 不替主线程 GC。进程终止会结束所有线程和地址空间；活进程内识别不可达 Java 对象是另一种执行边界。被杀对象也不一定是压力的主要制造者。
:::

# 冻结、解冻与页面整理

## 资格、排队、已冻是三个阶段

`OomAdjuster.getFreezePolicy` 分两种情况：CPU-time 政策启用时，有 CPU_TIME 或隐式 CPU-time 能力的进程不冻，其余可以得到资格；未启用时先看 shouldNotFreeze，再看 cached adj 范围。所以“只有 cached 能冻”覆盖不了所有政策。

拿到资格也不等于马上冻结，还要满足 freezer 启用、功能支持、pending、override、sticky 等条件。`freezeAppAsyncInternalLSP` 只是安排一条延迟消息，并可以条件性请求 BACKGROUND trim。它并没有当场把进程变成 frozen；消息执行前如果重要性或依赖变了，pending 会被取消。

延迟消息真正执行时，`FreezeHandler.freezeProcess` 会重新校验一遍：先协调 Binder，再修改进程 profile。遇到 outstanding 事务、竞态或错误时有重试/终止分支，不能统称为“全部自动解冻”。解冻路径则是先取消 pending、检查 Binder 状态，先把 Binder 解开再解进程。

::: {.diagram caption="冻结资格、排队、实际执行与异常处置"}
```mermaid
stateDiagram-v2
    [*] --> Runnable
    Runnable --> Pending: policy允许且启用 / freezeAppAsyncLSP
    Pending --> Runnable: 重要性或依赖变化 / 取消pending
    Pending --> Frozen: freezeProcess复核 / 先Binder后进程
    Pending --> Retry: outstanding事务 / 特定重试政策
    Retry --> Pending: 重新安排
    Frozen --> Runnable: unfreezeAppLSP / 先解Binder后进程
    Frozen --> Frozen: 符合资格才整理页面
    Frozen --> Terminated: 特定异常或其他退出
    Retry --> Terminated: 特定重复失败分支
    Runnable --> Terminated: 其他退出
    Terminated --> [*]
```
:::

| 步骤 | 方法 | 工作 |
|---|---|---|
| 1 | `OomAdjuster.getFreezePolicy/updateAppFreezeStateLSP` | 算资格和回调，不直接写 cgroup |
| 2 | `CachedAppOptimizer.freezeAppAsyncInternalLSP` | pending/sticky 检查、延迟消息、条件性 trim |
| 3 | `CachedAppOptimizer.FreezeHandler.freezeProcess`、`Process.setProcessFrozen` | 复核，Binder 与进程 profile 协调，检查竞态 |
| 4 | `CachedAppOptimizer.unfreezeAppInternalLSP` | 取消 pending、核 Binder 状态、按顺序解冻 |
| 5 | `CachedAppOptimizer.FreezeHandler.handleBinderFreezerFailure` | outstanding 重试，特定重复失败可终止 |
| 6 | `CachedAppOptimizer.onProcessFrozen/compactApp` | 功能和资格成立才请求整理，执行前另节流 |
| 7 | `CachedAppOptimizer.onOomAdjustChanged/onCleanupApplicationRecordLocked` | 提升取消整理，退出清旧实例 |

## Binder 与 cgroup 各自负责什么

`unfreezeAppInternalLSP` 会先检查冻结期间有没有同步事务标志。查询失败、解 Binder 失败等情况有 FREEZER 异常终止分支。服务/provider 依赖会影响防冻结或 CPU 能力；允许冻结的特定绑定还可以跟踪 ongoing call。这里没有逐条核对内核 ioctl，所以不承诺覆盖所有同步/oneway 缓冲和错误码。

冻结的错误处理也不该简化成一条箭头：Binder 冻结返回非零时，当前失败处理分支会直接返回；如果抛出的是 RuntimeException，则安排异步终止，而源码仍可能继续尝试冻结后面的进程。所以“Binder 出错就同步停止整个流程”不是本基线的统一保证。排查时要分别记录三样东西：异常、排队中的终止、实际 cgroup 状态。

标准配置在 `system/core/libprocessgroup/profiles/` 下：cgroups.json 定义控制器，task_profiles.json 的 Frozen/Unfrozen 把 FreezerState 写成 1/0，映射到 cgroup.freeze。`TaskProfiles::Load` 加载多层配置，所以默认文件不等于设备上的合并结果。另外，CPU/cpuset 和 freezer 是两个不同的控制维度。

## compaction 为什么不是 GC

后台 compaction 是一种页面整理/回收提示。JNI 层按 VMA 使用 MADV_COLD/MADV_PAGEOUT，经 process_madvise 等方式执行，也有 memcg 入口。匿名页 pageout 可能走配置的压缩 swap，但不是每一页都必进 zram。

它不识别 Java 对象的可达性。RSS 下降时对象可能还活着，进程返回前台时 refault 还有成本。FULL 请求也可能被节流或取消，没有固定收益。冻结主要是暂停 CPU，它本身不保证 RSS 降低。

<span id="anr各期限分别成立"></span>

# ANR：分源确认期限，再汇入取证

## 六类入口不能用一个 timeout 代替

| 类型 | 方法入口 | 对象与边界 |
|---|---|---|
| input | `AnrController` → `ActivityManagerService.inputDispatchingTimedOut` → `AnrHelper.appNotResponding` | 输入侧确认期限后关联责任进程 |
| service 执行 | `ActiveServices.scheduleServiceTimeoutLocked/serviceTimeout` | executingStart、执行集合、前后台条件；debug/死亡/无执行项可丢弃或重排 |
| FGS 启动提升 | `ActiveServices.serviceForegroundTimeout/serviceForegroundTimeoutANR` | 未按期进入前台，不同于执行、short 或长期 FGS 期限 |
| broadcast 交付 | `BroadcastQueueImpl.deliveryTimeoutLocked/finishReceiverActiveLocked` | 活动 receiver 的完成期限，goAsync 仍需 finish |
| provider 请求 | `ContentProviderClient.setDetectNotResponding` → `ContentProviderHelper.appNotRespondingViaProvider` | System API、受权限限制，不是普通应用默认监控 |
| provider 启动发布 | AMS MainHandler → `ContentProviderHelper.processContentProviderPublishTimedOutLocked` | 清 launching 关系、移除并记录 INITIALIZATION_FAILURE，不硬归 provider ANR |

本基线实际使用的广播类是 `BroadcastQueueImpl`。`BroadcastAnrTimer` 有自己的配置和扩展语义，不要把历史上的 10/60 秒写成所有 Android 16 的固值。定时消息到达后还要再检查条件，service 尤其要重新确认执行记录。

## 连续过程：期限到达后发生什么

以 service 执行为例：系统先登记执行义务和起点，发出组件调度，再安排期限检查。主线程迟迟不完成时，timeout 方法会检查执行项是否还在、进程是否还活着、前后台条件有没有变化。所以一次过期消息并不自动等于一份有效 ANR。

确认有效后，系统创建相应的 TimeoutRecord，交给 `AnrHelper`。`AnrHelper` 先去掉零 PID 和重复记录，再安排早期 dump，尽量把“问题发生时”的现场保存下来。注意早期 dump 和后续完整处置不在同一时刻：全量取证拖得越晚，越可能看到已经恢复之后的 idle 栈。

consumer 串行地取出记录并检查进程实例。进程可能已经死了或重启过，不能把旧 PID 的超时处理到当前的新进程上。通过校验后才进入 `ProcessErrorStateRecord.appNotResponding`，往后 debug、关机、死亡、controller、silent、UI、等待和终止各个分支分别决定。

| 步骤 | 方法 | 关键事实 |
|---|---|---|
| 1 | `AnrHelper.appNotResponding` | 各源 TimeoutRecord 汇入，去零/重复 PID，排队并早期 dump |
| 2 | `StackTracesDumpHelper.dumpStackTracesTempFile` | 尽早保存现场 |
| 3 | `AnrHelper.AnrConsumerThread.run` | 串行、核 PID，过晚可缩减 dump 范围 |
| 4 | `ProcessErrorStateRecord.appNotResponding` | debug/关机/死亡检查，CPU/DropBox 等信息 |
| 5 | `StackTracesDumpHelper.dumpStackTraces/dumpJavaTracesTombstoned` | 带预算取证，Java 失败或太小时可回退 native |
| 6 | `WindowProcessController.appNotResponding`、`ProcessErrorStateRecord.appNotResponding` | controller、silent、UI、等待、终止分支 |

consumer 的原样 PID 校验：

```java
                final int currentPid = r.mApp.mPid;
                if (currentPid != r.mPid) {
                    // The process may have restarted or died.
                    Slog.i(TAG, "Skip ANR with mismatched pid=" + r.mPid + ", current pid="
                            + currentPid);
                    continue;
                }
```

onlyDumpSelf 缩减 PID 集合，不代表只看主线程。

**本轮已核实的车机扩展**：当前 `AnrHelper` 的 `isOpenAnr` 初始为 false，构造时安排了一个 150000ms 的 timer，到时之后才开启；关闭期间 ANR 入口会直接返回。这是当前产品代码的门控，不是所有 Android 16 的通用规则。计时起点就在那个构造/安排位置；也不能凭这个静态延时推导实际设备恰好在开机后第 150 秒开放所有诊断。

<span id="watchdog系统关键线程检查"></span>

# Watchdog：为什么它不等于应用 ANR

Watchdog 检查的是注册进来的系统关键 Handler/Monitor，不会遍历所有应用主线程。HandlerChecker 把检查投到目标 Handler 队列前部，由目标线程执行 Monitor，返回后标记完成。没有 Monitor 且目标正在 polling 的，可以直接视为不阻塞；已有检查在途时不重复开始；暂停和自定义期限另有分支。

检查分阶段：完成、等待、pre-watchdog、overdue。pre 阶段的取证不是致命判决；到了 overdue 之后还要经过 controller、debugger、allowRestart 等判断。常规的致命对象是 system_server 自己；终止之后怎么恢复属于开机生命周期的范围，不自动等于当次整机 reboot。

::: {.diagram caption="应用期限与系统活性检查并列，取证与最终处置分开"}
```mermaid
flowchart TB
    A["应用输入 / 组件期限"] --> N["AnrHelper<br/>去重 + 早期dump + 队列"]
    N --> P["错误状态 / trace"] --> Q{"处置条件"}
    Q --> U["等待 / UI / 恢复"]
    Q --> K["符合分支终止应用"]
    W["系统Handler / Monitor检查"] --> C["HandlerChecker<br/>投递、执行、等完成"]
    C --> S{"完成 / waiting / pre / overdue"}
    S --> R["完成或继续等"]
    S --> D["pre-watchdog取证"]
    S --> O["overdue取证<br/>controller / debugger / allowRestart"]
    O --> E["不终止 / 继续等"]
    O --> X["符合条件终止system_server<br/>恢复属于系统生命周期"]
```
:::

| 步骤 | 方法 | 事实 |
|---|---|---|
| 1 | `Watchdog.addThread/addMonitor` | 注册，不覆盖全部线程 |
| 2 | `Watchdog.HandlerChecker.scheduleCheckLocked/run` | 投递，由目标执行并完成 |
| 3 | `Watchdog.BinderThreadMonitor.monitor` | 等系统 Binder 线程可用 |
| 4 | `Watchdog.HandlerChecker.getCompletionStateLocked`、`Watchdog.logWatchdog` | 分阶段并取证 |
| 5 | `Watchdog.run` | controller/debugger/allowRestart 判断，致命对象是自身 |

当前的阶段名是 `WAITED_UNTIL_PRE_WATCHDOG`。本轮核对的 pre 阈值是各自 checker 的 `mWaitMaxMillis / 4`；达到完整期限才算 overdue。不能套用历史的 `WAITED_HALF`，也不能把各 checker 当成相同的秒数。另外，timeout 消息或检查执行本身也受调度影响，不是精确的墙上时钟判决。

# 生命周期、线程与性能

| 层/线程 | 生命周期与协作 | 开销和陷阱 |
|---|---|---|
| AMS/PSC/OOM | system_server，AMS/proc 锁、异步状态提交 | 图扇出、全量计算、长占锁；四维不是瞬间全部生效 |
| process-group Handler | 专用线程处理组变更 | 入队/set 与实际执行有差距 |
| LMKD/reaper | socket、epoll、终止等待 | 统计验证、持续压力多轮选择 |
| CachedAppOptimizer | 状态随 PID 实例，退出清理 | Binder、RSS、swap、refault、过期任务 |
| 应用主线程 | trim 按 Choreographer COMMIT 或 Handler 调度 | 主线程阻塞会晚到，不能靠同步 I/O 救急 |
| ANR consumer/executor | 串行记录与早期 dump | 队列延迟、预算、现场漂移 |
| Watchdog/目标 Handler | 检查线程安排，目标执行 | 未运行和 Monitor 未返回不同，低 CPU 也可能池耗尽 |

读 Perfetto 时要区分 running、runnable 排队、futex/Binder/I/O 等待和冻结这几种状态。再记三句边界：提升 CPU 组不会解除业务死锁，GC 不会自动产生远端 reply，LMKD 不会解协议环。

<span id="api普通应用只管理自己"></span>

# 应用实践：先分清内存与退出口径

| 口径 | 含义与观察 | 边界 |
|---|---|---|
| Java heap | ART 对象区域，已用/提交/允许增长不同 | 不等于 RSS，largeHeap 不免 LMKD |
| native heap | allocator 分配，`Debug.getNativeHeapAllocatedSize` | 不含全部映射/图形驻留 |
| RSS | 当前驻留页 | 多 PID 相加重复共享页，下降不保证释放对象 |
| PSS | 共享驻留分摊，`Debug.getPss` | 共享者变化可改变 PSS |
| swap/SwapPss | 页移出普通驻留 RAM 的占用 | RSS 降、swap 升不代表数据消失 |
| 进程终止 | 所有线程和地址空间结束 | 不保证 onDestroy/trim/末次保存 |

Java OOME 可以发生在全局仍有空间时，LMKD 也能在 Java 堆远未达上限时终止。采样 PSS 可能陈旧，不能当作 kill 时精确账单。

## API 速查

| API | 用途与边界 |
|---|---|
| `ComponentCallbacks2.onTrimMemory` | 本身未废弃，UI_HIDDEN/BACKGROUND 保留；不是可靠退出预告 |
| 旧 running/moderate/complete level | 自 API 34 不通知并 Deprecated；onLowMemory API 34 起不调用 |
| `Debug.getMemoryInfo/getPss/getNativeHeapAllocatedSize` | 自进程不同口径，采样不放热路径 |
| `ActivityManager.getMemoryInfo/getMyMemoryState` | 摘要/公开状态，不是四维实时内核读回 |
| `ActivityManager.getHistoricalProcessExitReasons` | 自身环形历史，跨 UID 需授权 |
| `ApplicationExitInfo.getTraceInputStream` | 可 null/覆盖，恢复 ANR 后可随别因退出返回 |

旧 level 废弃不代表整个 trim 机制失效，也不承诺 BACKGROUND 一定送达；ActivityThread 还可以按 flag/前台状态跳过背景 trim。缓存上限、资源所有权和业务持久化才是主机制，trim 只是补充提示。

## 示例一：只释放可重建缓存

Application 需在 Manifest 配置。容量是教学预算，不是系统阈值；示例不显式 GC、不操作其他应用。

```java
import android.app.Application;
import android.content.ComponentCallbacks2;
import android.util.LruCache;

public final class MemoryAwareApp extends Application {
    private final LruCache<String, byte[]> cache = new LruCache<>(32) {
        @Override protected int sizeOf(String key, byte[] value) {
            return Math.max(1, (value.length + 1023) / 1024);
        }
    };
    @Override public void onTrimMemory(int level) {
        super.onTrimMemory(level);
        if (level >= ComponentCallbacks2.TRIM_MEMORY_BACKGROUND) {
            cache.evictAll();
        } else if (level >= ComponentCallbacks2.TRIM_MEMORY_UI_HIDDEN) {
            cache.trimToSize(8);
        }
    }
}
```

size 以 KiB 计，生产预算按内容确定。回调只做小而确定的清理，不全量读库、join 或同步 IPC。重要数据在业务提交时保存，只有可重建内容可丢弃。

## 示例二：下一次启动读取自身退出原因

API 30 以上，在后台执行器执行，不阻塞首帧。

```java
import android.app.ActivityManager;
import android.app.ApplicationExitInfo;
import android.content.Context;
import android.util.Log;

public final class ExitEvidence {
    public static void logRecent(Context context) {
        ActivityManager am = context.getSystemService(ActivityManager.class);
        for (ApplicationExitInfo e :
                am.getHistoricalProcessExitReasons(null, 0, 8)) {
            Log.i("ExitEvidence", "pid=" + e.getPid()
                    + " reason=" + e.getReason()
                    + " time=" + e.getTimestamp());
        }
    }
}
```

先分 LOW_MEMORY、ANR、CRASH_NATIVE、FREEZER、INITIALIZATION_FAILURE，再关联 PID/时间/日志。存在 ANR trace 不保证最终因 ANR 死亡；trace 读取需处理 I/O、null 和格式差异。

<span id="常见坑"></span>

## 真实调用方、替代方案与常见坑

| 场景 | 已核真实调用方 |
|---|---|
| FGS 状态重算 | `ActivityManagerService.updateProcessForegroundLocked` → `ProcessStateController.setHasForegroundServices` |
| 前台依赖保护 | `OomAdjusterImpl.computeConnectionsLSP` 调 host 计算 |
| UI/后台提示 | `AppProfiler.trimMemoryUiHiddenIfNecessaryLSP`、`CachedAppOptimizer.freezeAppAsyncInternalLSP` |
| 应用清理回调 | `ActivityThread.handleTrimMemory/collectComponentCallbacks` |
| 系统池诊断 | `Watchdog.BinderThreadMonitor.monitor` |

| 错用/现象 | 原因与回查 |
|---|---|
| FGS 万能保活 | 类型/期限/用户语义仍成立，使用可恢复、受调度工作 |
| 改 adj/CPU 修死锁 | 不解协议环，缩锁、异步、deadline、取消/重连 |
| 等 trim 才保存 | 回调可能晚到或直接退出，业务提交时持久化 |
| RSS 高只做 GC | 先拆非 Java、共享、图形与增长趋势 |
| cached 无压力退出 | 查数量/年龄清理与 subreason |
| 冻结 RSS 不降 | 暂停不等于整理，核节流/swap/refault |
| 普通应用检测并杀 provider | System API 受限，改异步等待边界 |
| idle/native 栈误判 ANR | 查早期栈、deadline、reason，可能已恢复或取证回退 |
| Watchdog dump 后仍在 | 查 pre/overdue 与 controller/debugger/allowRestart |

## 只读诊断

不执行 kill、改 adj、强制冻结或压力实验。权限和字段因设备而异，缺权限记缺证据，不改系统补证据。

```sh
adb shell ps -A -o USER,PID,PPID,RSS,NAME
adb shell dumpsys activity processes
adb shell dumpsys activity services <package>
adb shell dumpsys activity broadcasts
adb shell dumpsys activity providers
adb shell dumpsys meminfo <package>
adb shell dumpsys activity lastanr
adb logcat -d -v threadtime
```

ps 字段不支持时退回 ps -A。只读 dump 也有成本，不要高频持续做全量采集。用已有的或已获准的 trace，关联 start/exit、running/runnable、reply、futex/I/O、page fault/reclaim/OOM/freezer 这些维度；先确认数据源是启用的——“图上没有”不能证明机制没发生。

最小证据：优先级看组件/连接/cur-set/source；内存看同 PID 分类趋势；LMKD 看 reason/候选/压力/退出；冻结看 pending-frozen/解冻；ANR 看类型/deadline/早晚栈/远端；Watchdog 看 checker/阶段/最终分支。不同时间快照不能拼成一个瞬间。

## Native crash 与 tombstone

先分清两件事：native crash 是信号/异常现场，ANR 是工作超期。两者的取证设施可以共享，但触发不同。CRASH_NATIVE 的 ApplicationExitInfo 可以返回 tombstone protobuf；ANR 恢复后的 trace 可以随别因退出返回，也可能被环形记录覆盖。本文不展开 debuggerd/tombstoned 的完整信号处理和厂商恢复，也不能由一段 native 栈推出全链。

<span id="苏格拉底提问"></span>

# 六个问题与思想实验

## Q1 · L1：为什么不只记 adj？

<details>
<summary>参考思路</summary>

因为框架类别、保留重要性、动态能力和 CPU 策略是四种不同的输出。`applyOomAdjLSP` 负责应用，`updateUidsLSP` 负责聚合；同 adj 不保证同能力或同冻结资格。要看 cur/set、UID 汇总和实际执行时间，不能把一个分数当成全系统状态。

</details>

## Q2 · L2：trim 保证退出前保存吗？

<details>
<summary>参考思路</summary>

不保证。旧 level 不通知；主线程 callback 可能晚到；冻结和 LMKD 都不会等业务确认。正确做法是提交时持久化；trim 只用来清可重建缓存，不能当事务提交或退出握手。

</details>

## Q3 · L3：去掉 client → host 传播会怎样？

<details>
<summary>参考思路</summary>

可见的 A 保住了，无界面的 B 却被误算成缓存，整个可见体验可能就断了。`computeConnectionsLSP` 经 host 方法传播状态、adj、能力或防冻结；但全部无条件传播又会过度保护，所以 flags 和关系变化后的重算同样必要。

</details>

## Q4 · L4：RSS/PSS 下降证明泄漏修复吗？

<details>
<summary>参考思路</summary>

不能。pageout 可以保留活对象；共享者变化会改变 PSS；重启也会带来低值。要看同 PID 的业务循环、分类增长和资源所有权，同时观察 swap/refault。一条下降曲线不是对象生命周期的证据。

</details>

## Q5 · L5：Binder 栈怎样接到并发分析？

<details>
<summary>参考思路</summary>

先把应用 deadline 和系统 checker 分开，再依次追锁、同步调用、远端排队、reply 依赖和池可用性。栈只表示等待的地点，不自动给出根因；要结合调度/IPC 时间线。提升 CPU 组解不了协议环。

</details>

## 思想实验

后台 A、B 同 adj、RSS 接近。A 有重要依赖/CPU-time 能力并等待 reply，B 空闲。此时出现压力，系统 checker 进入 pre。能推出同冻结、B 先杀、A 已 ANR、设备必重启吗？

<details>
<summary>参考推演</summary>

不能。先核 getFreezePolicy 的分支和实际资格/pending；LMKD 要看 reason、候选和 hook，不按 idle 普遍排序；等待要越过具体 deadline 才构成相应的 ANR；pre 不是致命判决，后面还要另核 controller/debugger/allowRestart。要补的证据是同一时间轴上的 PID、四维、依赖、freeze、reason、TimeoutRecord 与 checker。

</details>

## Q6 · L6：如何反驳三个口号，又保留有效规律？

“最大 adj 必杀，GC 治 ANR，dump 就重启”。

<details>
<summary>完整推理</summary>

先承认三个口号各有一半道理：高 adj 桶常先被扫描、GC 清的是不可达对象、Watchdog 可以致命处理。然后补上条件：压力 reason、下限、桶内选择、有效性、pending/hook 都要先成立；AMS 数量终止和 freezer 异常是另外的链路。GC 完成不了 IPC/解锁，LMKD 也不经主线程 GC。ANR 要先分源确认，再取证和处置；Watchdog 分 pre/overdue 与保护分支，致命对象常为 system_server，不是每次都直接 reboot。用主体、触发、执行边界和时间去检验局部规律，不推广成万能口号。

</details>

# 知识地图

> 优先级给策略，压力决定回收需求，冻结管后台执行，ANR/Watchdog 分查应用期限与系统活性；用同一 PID 实例和时间轴串证据。

1. 四维分开：procstate、adj、capability、CPU；cached、pending、frozen 也不同。
2. 保留、整理、退出分开：heap/RSS/PSS 口径及 GC/pageout/kill 边界不同。
3. 期限、取证、处置分开：各 ANR 入口独立，系统 checker 另管；trace 不自动证明最终 reason 或重启。

延伸方向包括 Binder 并发、组件恢复、窗口/输入、权限/AppOps、ART/native/内核回收。实践时只读地观察“前台 → 后台 → 返回”这一个循环，标出 adj、冻结、解冻、refault 与首帧；对真实事故，先填好类型/PID/时间/reason/证据，再推根因。

# 源码路径参考

| 标准目录 | 文件与用途 |
|---|---|
| `am/` | ActivityManagerService.java、ProcessStateController.java、OomAdjusterImpl.java、OomAdjuster.java、ProcessList.java |
| `am/psc/` | ProcessRecordInternal.java：内部策略字段与节点 |
| `am/` | ProcessCachedOptimizerRecord.java、CachedAppOptimizer.java、AppProfiler.java |
| `am/` | ActiveServices.java、BroadcastQueueImpl.java、ContentProviderHelper.java、AnrHelper.java、ProcessErrorStateRecord.java、StackTracesDumpHelper.java |
| `frameworks/base/services/core/java/com/android/server/` | Watchdog.java |
| `wm/` | AnrController.java、WindowProcessController.java |
| `frameworks/base/services/core/jni/` | com_android_server_am_CachedAppOptimizer.cpp |
| `frameworks/base/core/java/android/app/` | ActivityThread.java、ActivityManager.java、ApplicationExitInfo.java |
| `frameworks/base/core/java/android/content/` | ComponentCallbacks2.java、ComponentCallbacks.java、ContentProviderClient.java |
| `frameworks/base/core/java/android/os/`、`frameworks/base/core/jni/` | Process.java、Debug.java、android_util_Process.cpp |
| `system/core/libprocessgroup/` | profiles/cgroups.json、profiles/task_profiles.json、task_profiles.cpp、setup/cgroup_map_write.cpp |
| `system/memory/lmkd/` | lmkd.cpp、reaper.cpp、reaper.h |

<span id="变更记录"></span>

# 版本与变更

| 版本 | 日期 | 内容 |
|---|---|---|
| v1.0 | 2026-11-17 | 详细实现：两主链、五图、冻结、ANR、Watchdog、应用示例和只读诊断 |
| v1.1 | 2026-11-23 | 曾压缩为摘要版本 |
| v1.2 | 2026-11-24 | 恢复完整机制、调用链、异常与示例，增加状态传播、压力选择和取证的连续叙事；不以摘要替代推理。 |
| v1.3 | 2026-11-27 | 叙述改写：长句拆短、补主语和动词；类名/方法名/路径/图表/代码块与全部事实不变。 |
