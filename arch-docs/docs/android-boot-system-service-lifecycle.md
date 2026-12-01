---
title: "Android 开机与关键系统服务启动：init、AMS/PMS/IMS/WMS 与生命周期"
date: "2026-11-27"
summary: "从 PID 1 的 init、rc 事件、Zygote 一路讲到 SystemServer，沿 ATMS/AMS、Power、DMS、PMS、IMS/WMS 的创建、发布、回接和 ready，按实际源码解释顺序与依赖；分清原生进程、Java 服务对象、用户服务和异步完成，而不只是列一张服务表。"
status: "评审中"
version: "v1.2"
author: "我"
---

::: {.callout .info}
**源码基线：Android 16。**定位使用真实类/方法和标准源码相对路径，不依赖行号。AMS = ActivityManagerService，ATMS = ActivityTaskManagerService，PMS = PackageManagerService，WMS = WindowManagerService，IMS = InputManagerService，DMS = DisplayManagerService。电源服务写全名 PowerManagerService；输入法管理写 IMMS = InputMethodManagerService，避免把两个“输入服务”混为一谈。

讨论所核实现的普通完整设备启动；服务顺序以实际调用点为准，不要把其他版本/ROM 教材里的顺序直接套进来。未执行实机开机、故障注入或编译测试；recovery、charger、板级挂载、所有 HAL readiness 与用户类型策略不作统一保证。厂商树/车机 ROM 可以补充 rc、服务和 SystemUI 时序。
:::

# 阅读目标与边界

先读下方两条叙事主线：PID 1 的init到SystemServer，以及ATMS/AMS/PMS/IMS/WMS的实际装配顺序。后半部分职责表、phase和用户回调用于查阅，不用它们代替执行过程。

前置阅读：[应用启动全流程](study/04_Android_应用启动全流程.html)、[PMS 安装与 OTA](android-pms-install-ota-app-data.html)。本文解释这些组件在开机中的前置/回接关系，不重写 Activity、首帧、安装或数据迁移全链。

不展开 bootloader/内核、不列全部服务、不提供设备重启操作；Watchdog、权限和显示/用户详链转到专篇。

# 主线一：PID 1 的 init 怎样把系统拉起来

## 1. 你说的 initd，在 Android 标准启动链中是 init

Android 的这个监督进程名为 **init**，正常情况下是 PID 1。它不是 system_server 中的一个 Java 服务，也不是安装应用的 installd。init 管独立进程，installd 是由 init 启动的原生安装服务，Java Installer 是连接 installd 的客户端，PMS 则是 system_server 内的包管理对象。几个名字相近，但对象、进程和职责都不同。

本文从内核交给用户态 init 的位置开始，不展开 bootloader 和内核如何选择入口。正常 ramdisk 路径使用根目录 `/init` 的 first-stage 静态程序：`system/core/init/first_stage_main.cpp` 的 main 直接进入 FirstStageMain。后面的 `system/core/init/main.cpp` 还有多模式分派，不能把它当成这一路第一阶段程序唯一的入口。

## 2. FirstStageMain 先造基础环境，不是先读 init.rc

早期程序还不能假定 `/dev`、进程信息和设备节点都已经存在。FirstStageMain 先准备 `/dev` 的 tmpfs、devpts、proc、sysfs、selinuxfs及必要节点，让日志、随机设备、内核信息和后续安全策略加载有可用接口。

此时挂载 selinuxfs 只是建立起内核接口，**不等于已经加载了 SELinux policy**。接着 first-stage mount 根据 fstab/设备树准备块设备和必要逻辑分区，执行带 first-stage 条件的挂载。system 等早期依赖这时可能已经可访问——不能说“直到 rc 的 fs 事件才第一次挂载 system”；但也不能说所有分区、所有用户加密数据都在这一步准备好了。

定位：`FirstStageMain`、`CreateFirstStageMount`、`DoCreateDevices`、`DoFirstStageMount`。具体fstab与板级额外动作以产品为准。

## 3. SELinux setup 与 second stage 是两次 exec，PID 仍是 1

第一阶段接下来执行 `/system/bin/init selinux_setup`。main 按参数分派进入 SetupSelinux：加载策略、设定 enforcement、恢复 init 可执行文件标签，并准备下一次 exec 的执行 context，再执行 `/system/bin/init second_stage`。

这里用exec替换同一进程的程序映像，**不是fork三份init**。first stage、SELinux setup、second stage是同一PID 1先后执行的代码阶段。区分这一点，才能解释它为何最后仍作为所有这些独立服务的监督者和子进程回收者。

## 4. SecondStageMain 建属性、signal/epoll，再解析脚本

第二阶段先做 PropertyInit：建立属性区和属性上下文，导入启动属性；补完额外的文件系统和标签基础之后，建立 epoll 与子进程回收机制，再启动属性服务的工作线程。SIGCHLD 的屏蔽/处理安排在线程创建之前，这样后来的线程才能继承正确的状态。

然后 LoadBootScripts 解析通用及各分区的 init 配置。**解析和执行是两步**：service 段把程序、uid、socket、class 等声明收进 ServiceList；on 段把条件和命令收进 ActionManager。读到某个 service 声明，并不意味着当场就启动它。

真正调用 start 才会经 Service::Start 启动进程，class_start 才对相应 class 执行启动动作。调用返回时通常只是父进程已发起/管理了启动；`init.svc.<name>=running` 也不证明该 daemon 里的业务初始化已经结束。

## 5. early-init、init、late-init 是事件队列，不是逐行执行整份 rc

最初的事件由 SecondStageMain 排进队列。early-init 启动 ueventd，随后的 coldboot 等待保证依赖设备节点的动作不会抢跑；init 事件里已显式 start servicemanager。正常启动接着进入 late-init；charger 等模式走独立路径。

servicemanager在自己的进程里取得Binder context-manager身份并进入处理循环，登记`servicemanager.ready`。它是名字目录，不是所有系统能力的ready总开关；后续客户端拿到服务引用后直接调用目标服务，不由它逐次转发。

late-init排入的普通主线是：early-fs、fs、post-fs、late-fs、post-fs-data，随后load-bpf-programs、bpf-progs-loaded、zygote-start、firmware_mounts_complete、early-boot、boot。trigger只是把下一事件加入队列。某些挂载动作由设备rc/fstab补充，不能据通用脚本猜每个分区的实际挂载点。

post-fs-data 也不只是 mkdir。它还参与数据/密钥目录、持久属性、APEX 激活、classpath 派生和 ART 准备；**这些系统启动准备不等于所有用户的 CE 已经解锁**。

## 6. init 不会运行完脚本就退出

PID 1 在启动之后持续做三件事：有条件地推进 action 命令、处理 epoll 通知、监督/回收独立服务。

ActionManager::ExecuteOneCommand 每次只推进一条命令。遇到 wait_for_prop 或等待 rc exec 服务时，普通命令可以暂缓，但事件通知和 SIGCHLD 仍要处理。退出的子进程经 ReapAnyOutstandingChildren 等路径回收，Service::Reap 和 HandleProcessActions 按 disabled、oneshot、restart 规则安排后续动作；ctl.start 这类控制消息也在同一套事件体系里处理。

所以init既是启动组织者，也是常驻监管者。普通rc事件、进程是否存活、daemon是否业务ready不能合并成一个状态。

## 7. zygote-start 前还有 ART 准备门槛

这份通用脚本在post-fs-data中等待相关odsign准备，到zygote-start又明确等待验证属性：

```rc
on zygote-start
    wait_for_prop odsign.verification.done 1
    start statsd
    start zygote
    start zygote_secondary
```

这是`system/core/rootdir/init.rc`原文。它等的是Zygote启动前的准备条件，不是等待Zygote或SystemServer已经ready。

SurfaceFlinger 是另一个由 init rc 组织的 native 进程；通用配置把它放进 core/animation 类，相应 class 启动时会拉起它。它不是 WMS 内部新建出来的“渲染进程”。这些 native 进程与 Zygote/SystemServer 是并行初始化的，不能只看 start 命令的顺序去推断业务完成的顺序。后面的 DMS phase100 会等待真正的默认显示结果，那才是 PMS 相关显示前置的汇合点。

## 8. init 启动的是 app_process64，Java 才进入 ZygoteInit

以init.zygote64.rc为例，service可执行文件是app_process64，参数包含`--zygote --start-system-server --socket-name=zygote`。init准备socket和FD继承环境，fork出服务子进程；子侧配置身份/context后exec可执行程序。

app_main.cpp解析参数，经AndroidRuntime::start启动VM和JNI并调用ZygoteInit.main。这时仍在Zygote进程，不是已经进入system_server。

普通 zygote64 配置先做 preload 和相关 GC，再初始化 native state、构造 ZygoteServer 并 listen。init 先前创建/bind 了 socket，Java 这时取得继承的 FD 并 listen，父 Zygote 稍后才进入 accept 循环——这三个时点是分开的。

## 9. forkSystemServer 把父监听者和子初始化者分开

ZygoteInit.forkSystemServer 先构造 system_server 专用的身份和入口参数，再经 Zygote.forkSystemServer 与 native fork 创建新子进程。子进程继承预加载好的 VM，完成 UID/GIDs、capabilities、SELinux 及运行时的专门化；这些身份调整不会波及父 Zygote。

子分支关闭/清理继承来的监听能力后，进入 handleSystemServerProcess；这个方法内部会设置 umask 和进程名，准备 SYSTEMSERVERCLASSPATH 与 classloader，再继续 zygoteInit 入口。普通的无 wrapper 路径就继续在 fork 出来的 VM 里执行，不会重新 exec 一套 VM。

ZygoteInit.main的原文分支清楚表明父与子分离：

```java
            if (startSystemServer) {
                Runnable r = forkSystemServer(abiList, zygoteSocketName, zygoteServer);

                // {@code r == null} in the parent (zygote) process, and {@code r != null} in the
                // child (system_server) process.
                if (r != null) {
                    r.run();
                    return;
                }
            }

            Log.i(TAG, "Accepting command socket connections");
```

父得到null，继续runSelectLoop接创建请求；子得到Runnable，r.run进入SystemServer。**父Zygote不等子SystemServer全部服务ready后才接请求。**

## 10. SystemServer.main 在子进程继承的主线程上执行

正常入口为handleSystemServerProcess → ZygoteInit.zygoteInit → RuntimeInit.commonInit/nativeZygoteInit/applicationInit → findStaticMain → MethodAndArgsCaller.run → SystemServer.main → new SystemServer().run。

它不经过 RuntimeInit.main。nativeZygoteInit 回调 AppRuntime::onZygoteInit，建立子进程的 Binder 线程池——之后服务一发布就可能收到 IPC；SystemServer.run 则在当前主线程准备主 Looper、System Context、SystemServiceManager 和初始化线程池，开始组织 Java 服务。

这条链发生在system_server的新PID中，不是init线程、父Zygote监听线程，也不是为每个AMS/PMS/WMS单独fork一个进程。

::: {.diagram caption="PID 1分阶段exec；父Zygote监听与子SystemServer初始化从fork后并行"}
```mermaid
sequenceDiagram
    participant I as PID 1 / init
    participant Z as 主Zygote / app_process
    participant S as system_server子进程
    I->>I: FirstStageMain：基础环境/必要挂载
    I->>I: exec selinux_setup<br/>再exec second_stage，PID仍为1
    I->>I: 属性/epoll/SIGCHLD、解析rc与action队列
    I->>I: on init启动servicemanager<br/>文件系统/ART准备与zygote-start门槛
    I->>Z: service启动app_process64<br/>--zygote --start-system-server
    Z->>Z: preload/GC/native state<br/>ZygoteServer取得继承socket并listen
    Z->>S: fork + 身份/运行时专门化
    Note over Z,S: 父不等子所有服务完成
    Z->>Z: runSelectLoop接受后续创建请求
    S->>S: 关闭监听职责、classloader<br/>RuntimeInit与Binder线程池入口
    S->>S: SystemServer.main / run<br/>主Looper、Context、SSM
    Note over I,S: native daemon与Java服务初始化可交错<br/>业务ready必须看具体结果屏障
```
:::

# 主线二：AMS、PMS、IMS、WMS 的实际启动次序与依赖

## 1. 先有 SystemServer 的运行基础，不是先有四个独立服务进程

SystemServer.run 先把主 Looper、系统 Context、SystemServiceManager 和初始化线程池这些运行基础建好。SSM 的 startService 通常用反射构造一个 Java 对象，登记之后调用 onStart；它不是给每个对象 fork 一个 Linux 进程。

ATMS、AMS、PMS、IMS、WMS 都在 system_server 里，但各自可能有 ServiceThread、Handler、Binder 回调和 native 处理线程。主线程上的源码调用顺序只是“组织顺序”，不代表这些工作线程都已完成任务。下面按已核实现保留关键先后，省略不影响这条主线的其他服务。

## 2. Bootstrap先建Installer与权限后端，再建ATMS和AMS

Installer 经 SSM 创建，onStart 去连接 native 的 installd。它是 Java 客户端，native installd 进程由 init 管理；连接还不存在时可以先安排重试，具体的远程调用再等连接就绪。不能把 Installer 的 onStart 返回当成所有安装/数据能力已经完成。

AccessCheckingService 也在 ATMS/AMS 之前启动，建立 PermissionService 和 AppOps 检查的本地实现；但此刻还没有完成全部包、用户和权限状态的加载，也还不是后面的 PermissionManagerService Binder façade 已全部发布。

然后 SystemServer 先启动 ATMS 的 Lifecycle。其构造创建 ActivityTaskManagerService，onStart 发布 activity_task，并建立 ActivityTaskManagerInternal。这一步先把 Activity/Task 的管理对象和入口建起来，完整关联随后由 AMS/WMS 补进来。

## 3. AMS接收的是同一个ATMS对象，不再new另一个

SystemServer 把刚取出的 ATMS 传给 AMS 的 Lifecycle.startService。AMS 构造时保存这个对象，并调用它的 initialize，注入 IntentFirewall、PendingIntentController、ProcessStateController 以及相应 Looper 等内部设施。随后 SystemServer 继续给 AMS 注入 SSM 和 Installer，并保存 ATMS 的 global lock。

原文连续片段：

```java
        ActivityTaskManagerService atm = mSystemServiceManager.startService(
                ActivityTaskManagerService.Lifecycle.class).getService();
        mActivityManagerService = ActivityManagerService.Lifecycle.startService(
                mSystemServiceManager, atm);
        mActivityManagerService.setSystemServiceManager(mSystemServiceManager);
        mActivityManagerService.setInstaller(installer);
        mWindowManagerGlobalLock = atm.getGlobalLock();
```

这不是“AMS 启动完后再独立找一个 ATMS”。后面 WMS 拿到的也是这同一个 ATMS 和同一把锁，任务与窗口的关系才不会变成两个互不相干的管理世界。

AMS 构造时会启动自己的服务和进程启动工作线程；Lifecycle.onStart 调用 AMS.start，发布 BatteryStats、AppOps、ProcessStats 和 ActivityManagerInternal 等；**正式的 activity Binder 此刻还没有发布**。不要把 AMS 对象创建、AMS.start、AMS.setSystemProcess 当成同一个步骤。

## 4. 为什么Power早发布，DMS之后还要phase100

DataLoader/Incremental 等安装支撑先在 PMS 之前建立；PowerManagerService 随后早启动，发布 power 和 PowerManagerInternal。AMS.initPowerManagement 把电源能力接进 AMS/ATMS 与相关统计；Power 完整的显示电源依赖要等到 phase 500 才补齐。

Lights 之后启动 DMS。DMS.onStart 把 adapter 注册等工作交给 DisplayThread，同时发布 display 和 DisplayManagerInternal。接口发布只意味着“可以发现这个服务了”，还不能证明默认逻辑显示已经存在。

SystemServer 紧接着推进 phase 100。DMS.onBootPhase 等待默认逻辑显示和 VirtualDisplayAdapter，失败可以超时抛错。**这个 100 不是人为排的一个序号，而是 PMS 需要真实的显示指标**：PMS 构造时会获取默认显示的 metrics，所以必须赶在 PMS.main 之前等到这个结果。它并不要求 WMS 已创建、所有窗口已 layout 或用户 UI 已绘制。

## 5. PMS.main之前、内部、之后是三个不同层次

phase 100 返回后，SystemServer 构造并启动 DomainVerificationService，把同一个对象与 Installer 一起传入 PMS.main。PMS 由工厂方法直接创建，不走 PMS Lifecycle。

PMS 内部先建立 PackageManagerInternal、PackageManagerLocal 等接口，再通过 Injector 懒取得 UserManagerService。这时 new 出来的 UMS 接收的是正在构造中的同一个 PMS、由 Installer 派生的 UserDataPreparer 和锁；它读取用户信息、缓存实例并发布 UserManagerInternal。

然后继续建立ComponentResolver、PermissionManagerService接口和Settings等。PermissionManagerService.create发布permissionmgr/permission_checker，其实际权限实现来自前面AccessCheckingService的本地接口。由此可见：

- 权限后端先启动，不等于权限Binder façade在PMS之前独立完成。
- UserManager对象先在PMS构造中存在，不等于SystemServer已经执行后面的UserManagerService.LifeCycle。
- 内部接口先提供给构造依赖，不等于对外package Binder已完成扫描与注册。

PMS 构造还会读取/扫描包和用户设置，具体安装/OTA/data 过程见 PMS 专篇。本章只关注顺序：PMS 构造完成后，在 main 内部发布 package 和 package_native，然后 main 返回；接着 SystemServer 登记 UMS 的 LifeCycle，其 onStart 复用已有的 UMS 并发布 user，不再创建第二份 UMS。

## 6. PMS返回后，AMS.setSystemProcess才把既有系统进程正式登记

SystemServer 此后调用 AMS.setSystemProcess。它发布 activity 等端点，向 PMS 查询 android 系统包的 ApplicationInfo，补上系统 Application 的信息，并为当前 system_server PID 建立 persistent ProcessRecord、关联 IApplicationThread、加入 PID/LRU/OOM 管理。

**这一步不是 fork system_server**：这个进程早在 Zygote 分支就产生了，此刻正在执行代码的就是它。这一步是趁包管理可用之后，把现有的系统进程登记进 AMS 自己的进程台账，补齐包信息和正式的对外入口。

所以“AMS 在 PMS 前”和“activity 发布在 PMS 后”两个说法都成立，说的是不同事件。如果只画 AMS→PMS 两个名字，就会丢掉最重要的初始化依赖。

## 7. Bootstrap尾的Sensor异步准备，在WMS前用phase200汇合

SensorService 需要包、AppOps 和权限基础，所以放到 Bootstrap 尾部才启动。构造时把 native 启动提交给 SystemServerInitThreadPool，onStart 发布内部入口；提交的任务这时可能还在后台跑。

后面的 phase 200 会等待这个 Future，之后 SystemServer 才创建需要传感器基础的 WMS。这和等默认显示的 phase 100 一样，都是明确的结果屏障，而不是拿固定 sleep 去猜硬件速度。

Bootstrap关键阅读索引如下，省略中间其他服务，不表示相邻调用或所有异步任务已完成：

```text
Installer → AccessCheckingService
→ ATMS.Lifecycle：创建ATMS、发布activity_task/internal
→ AMS.Lifecycle：接入同一ATMS、建立内部设施
→ PowerManagerService → AMS.initPowerManagement
→ Lights → DMS.onStart
→ phase100：等待默认显示和VirtualDisplayAdapter
→ DomainVerificationService → PMS.main
  （PMS内部创建/取得UMS、Permission façade及Settings）
→ UserManagerService.LifeCycle：复用UMS、发布user
→ AMS.setSystemProcess：发布activity、登记既有system_server
→ SensorService：提交后台启动
```

## 8. IMS先通过Lifecycle创建和发布，尚未执行native start

进入 startOtherServices 之后，SystemServer 用 SSM.startService(InputManagerService.Lifecycle.class).getService 取得 IMS，而不是旧教程里那种直接 new 的外层调用。

Lifecycle构造中new IMS；IMS构造准备Handler、native对象和控制器，发布InputManagerInternal。Lifecycle.onStart发布input Binder。它的原文没有调用start：

```java
        private final InputManagerService mService;

        public Lifecycle(@NonNull Context context) {
            super(context);
            mService = new InputManagerService(context);
        }

        @Override
        public void onStart() {
            publishBinderService(Context.INPUT_SERVICE, mService,
                    /* allowIsolated= */ false, DUMP_FLAG_PRIORITY_CRITICAL);
        }
```

接着 SystemServer 发 phase 200 等待 Sensor，然后才调用 WMS.main。此时 IMS 对象已经可以注入 WMS，但真正会产生硬件输入回调的 native 输入子系统，还要等后面的显式 IMS.start。

## 9. WMS拿到IMS、同一个ATMS和同一个global lock

WMS.main 在 DisplayThread 上同步执行对象构造，SystemServer 的调用线程等这个构造返回；它不是去启动一个 WMS 应用进程。参数包括已有的 IMS、PhoneWindowManager，以及 AMS 持有的同一个 ATMS。

WMS 构造保存 IMS/ATMS，使用 ATMS 的 global lock，创建 RootWindowContainer，并提供 WindowManagerInternal、policy 等内部接口。工厂方法还为 system_server 内的 WindowManagerGlobal 设置 WMS 引用，最后 SystemServer 发布 window Binder。

但 WMS 刚存在，不等于 AMS/ATMS 已经全部接上它。下一步 AMS.setWindowManager 保存 WMS 和内部接口，再调用 ATMS.setWindowManager，让任务监督、RootWindowContainer、锁任务、生命周期和窗口组织等完成关联。**对象创建和互相回接不是同一个动作。**

## 10. 真正打断IMS/WMS依赖环的顺序

接下来严格按已核调用点走：

```text
发布window → AMS.setWindowManager(wm)
→ wm.onInitReady()
→ IMS.setWindowManagerCallbacks(wm.getInputManagerCallback())
→ IMS.start()
→ DMS.windowManagerAndInputReady()
```

wm.onInitReady先执行policy初始化，initPolicy在UiThread同步调用PhoneWindowManager等窗口策略init；它要求AMS等实体已建立并关联WMS。**此步骤在IMS.start之前**，不是“先让输入线程跑起来，后补策略”。

然后把WMS的InputManagerCallback回填IMS，IMS.start才执行mNative.start，JNI/native InputManager启动输入处理。构造native对象与启动它是两个事件；input Binder也早已发布。

最后DMS.windowManagerAndInputReady取得WMS/IMS及AM/ATM内部接口，通知逻辑显示映射器窗口管理可用并调度traversal。**DMS这个二阶段回接在IMS.start之后**。

这就是循环依赖的解决办法：先建立可持有依赖的对象/接口，随后显式注入反向关联，初始化policy，再启动会发回调的子系统；DMS推迟读取这些内部能力。把所有构造函数移到后台线程不能替代这个设计，先后错误也不能用“反正最终会ready”掩盖。

## 11. IMMS在另一条职责线上，之后才wm.displayReady

输入硬件IMS和输入法IMMS不是一个服务。IMS接设备/事件；IMMS管理输入法用户状态、绑定会话和软件键盘；真正的InputMethodService又属于输入法应用进程，不由SSM直接创建一个键盘App。

在相应工厂模式/设备配置允许时，SystemServer选择标准InputMethodManagerService.Lifecycle或设备特定类。标准Lifecycle准备输入法工作/I/O线程和管理对象，取得WMS/AMS/PMS/IMS/UMS内部能力；onStart发布input_method及本地接口，并注册IME requested listener。

Accessibility启动段之后调用wm.displayReady，处理显示强制属性、animator/displayReady状态和配置。它不等于onInitReady，也不等于后面的systemReady，更不证明所有窗口已画完。完整frame/Insets/IME业务见窗口专篇。

::: {.diagram caption="核心Java对象按依赖装配：PMS前等显示，WMS回接后才显式启动输入"}
```mermaid
sequenceDiagram
    participant S as SystemServer / SSM
    participant T as ATMS
    participant A as AMS
    participant D as DMS
    participant P as PMS
    participant I as IMS / InputManagerService
    participant W as WMS
    S->>T: Lifecycle创建/发布activity_task
    S->>A: Lifecycle.startService(ssm, 同一个ATMS)
    A->>T: initialize并补内部设施
    S->>S: Power早发布；AMS.initPowerManagement
    S->>D: onStart发布接口 / adapter异步准备
    S->>D: phase100等待默认显示结果
    S->>P: main：UMS/Permission/Settings与包扫描
    P-->>S: 发布package/package_native并返回
    S->>S: UMS Lifecycle复用对象、发布user
    S->>A: setSystemProcess<br/>发布activity、登记既有系统PID
    S->>I: Lifecycle创建对象、发布input<br/>尚未native start
    S->>S: phase200等待Sensor后台启动
    S->>W: main(IMS, policy, 同一个ATMS)<br/>DisplayThread同步构造
    S->>A: 发布window后setWindowManager
    A->>T: setWindowManager / 任务窗口关联
    S->>W: onInitReady：UiThread policy init
    S->>I: 回填WMS callbacks，再start native输入
    S->>D: windowManagerAndInputReady<br/>后续显示traversal
    Note over S,W: 此后仍有IMMS、displayReady和systemReady<br/>不是所有对象在这里同时完成
```
:::

## 12. systemReady也不是一个统一时点：直接调用与phase分开

锁设置先执行自己的systemReady，再发phase480，并按配置做初始用户准备。之后发phase500，SSM对当时服务列表同步派发，Power在此完成自己的显示电源关联等初始化。

phase500返回后，SystemServer还继续调用wm.systemReady，更新系统Context配置，启动PermissionPolicyService，然后调用PMS.systemReady和DMS.systemReady(safeMode)。PMS内部再推进UMS、安装服务和权限onSystemReady等工作；DMS此时才推进自己的系统ready与后续显示策略。

所以“已发500”不等于“所有名叫systemReady的方法都已执行完”。WMS的onInitReady、displayReady、systemReady三个方法分别回答策略初始化、显示准备、系统后期策略可用，不应只按名称合并。

设备特定服务之后发phase520，再进入AMS.systemReady。AMS先preSystemReady、关联ATMS/UserController/AppOps/ProcessList等，设置系统和进程就绪状态，才运行SystemServer传入的goingCallback。

## 13. AMS的goingCallback、Home、SystemUI与phase1000要分清

goingCallback里先发phase550。IMS Lifecycle此时给自己的Handler发MSG_SYSTEM_READY，Handler稍后systemRunning；标准IMMS则在phase回调直接systemRunning，并可能等待用户输入法初始化。phase返回不代表两者异步工作都已结束。

callback还处理WebView准备、汽车CarServiceHelper、PMS.waitForAppDataPrepared等；在放行phase600前等待相关WebView结果。**这是应用可运行前的明确依赖汇合，不是“调用AMS.systemReady就立刻启动所有App”。**

callback返回后，AMS.systemReady本身还没返回：它继续用户starting、Direct-Boot-aware persistent应用、booting状态及活动恢复。在当前用户为system且非HSUM等条件下才请求Home；车机headless用户准备可以走其他启动/切换路线，不能写成所有系统无条件先启动user0桌面。请求启动Home也不等于Home首帧已可见。

**当前核对的车机实现把SystemUI请求放在整个AMS.systemReady返回之后**，不是goingCallback中间。SystemServer先通知LockSettingsInternal.onThirdPartyAppsStarted，再startSystemUi，随后结束startOtherServices。原文尾部位置如下：

```java
        }, t);

        t.traceBegin("LockSettingsThirdPartyAppsStarted");
        LockSettingsInternal lockSettingsInternal =
            LocalServices.getService(LockSettingsInternal.class);
        if (lockSettingsInternal != null) {
            lockSettingsInternal.onThirdPartyAppsStarted();
        }
        t.traceEnd();

        t.traceBegin("StartSystemUI");
        try {
            startSystemUi(context, windowManagerF);
        } catch (Throwable e) {
```

这是原文局部，不是完整可编译方法。startSystemUi从包管理内部接口取SystemUI组件，以system用户发起Service启动，再通知WMS policy；不是同步等SystemUI进程/窗口完成。其他版本/ROM可能把这段放到别处，应按startOtherServices实际源码，不套固定的“550→SystemUI→600→Home”。

run随后进入startApexServices，启动尾部分类中的服务并封闭列表；不是说所有APEX能力只在这时第一次使用。phase1000则来自后续AMS.finishBooting，并非startApexServices的尾调用：boot animation未完成时可延后，WMS显示使能通知再继续。成功路径派发1000并收束受管理初始化线程池，再设全局属性和用户完成链；仍不是全部用户已解锁或所有广播/业务异步任务完成。

## 14. 怎么用这条主线读源码和日志

先找具体事件，不要只搜索类名：对象new、Lifecycle.onStart、Binder发布、对端set方法、显式start、具体ready/phase、最后消费请求。上面AMS与IMS各有多个事件，正是“表里写一个启动点”会遗漏的关键。

例如看到window已注册但输入不工作，应继续核wm.onInitReady、callbacks回接和IMS.start，不直接归为硬件；看到PMS卡启动，应先区分phase100默认显示等待、native安装客户端连接和包扫描，不把它们混成“PMS进程慢”。

记录应带线程与等待对象。DisplayThread上的WMS构造、UiThread上的policy init、SystemServer的同步phase与服务自有Handler会交错；主线程顺序、后台任务结束、Binder可调用、屏幕呈现不能用一条无条件时间线替代。下面保留的生命周期表与用户回调用于查契约，前面两条主线才是实际执行过程的入口。

# 第一性原理拆解

## 一句话定义

> Android 开机是在必要的文件系统、安全环境和进程基础上逐步建立能力：init 管独立进程，SystemServer 组织服务对象，boot phase 宣告特定依赖边界，每用户运行与解锁另走生命周期。

## 痛点与替代代价

开机不是“依次执行几个程序”，也不能把源码中每个 startService 当作一次进程创建。显示、包管理、电源和 Activity 管理相互依赖，服务经常先建立对象/接口，再补齐对端或等待结果。

例如 PMS 启动前需要默认显示的真实结果，但不需要完整 WMS 已经管理所有窗口；AMS 可以先建立内部服务，等 PMS 返回后才把已有 system_server 进程登记并发布正式 activity 端点；WMS 构造需要 IMS 对象，而 IMS 的窗口策略 callback 又要 WMS 提供，只能通过“先构造、再回接、最后启动输入处理”的次序打断循环。

如果只让所有组件并行或固定 sleep，既不能保证结果依赖，也可能制造锁或阶段等待环。相反，把所有异步工作完成后才发布入口又会拖长开机。因此系统使用明确的对象依赖、回接、Future 和 phase，而不是一个全局 ready 布尔量。

## 五个基本事实

1. **进程与对象不同**：一个进程中能有多个对象，对象名不是进程名。
2. **入口存在不等于工作完成**：登记电话不意味着资料已备齐。
3. **消费者需要具体结果**：“初始化已提交”不能代替结果已建立。
4. **设备与用户状态分开**：设备已运行，用户仍可锁定或尚未启动。
5. **故障有范围**：对象抛异常、daemon 退出、系统进程死亡不是同一事件。

## 从零重建

先准备必要设备与分区，让后续程序可执行；再建立安全身份与属性基础，不能运行后补安全边界。独立进程需要声明、触发和回收，于是由 init 监督。紧密协作能力集中到 system_server，直接接口降低协作成本，但扩大故障影响面。接口发布与依赖补齐拆开，用 phase、Future 或回调推进具体条件。最后，按 userId 单独管理用户状态，让设备级对象跨用户复用。

::: {.callout .ok}
**ready 必须带宾语：哪个接口、哪项依赖、哪个用户、哪个完成条件？**一个事件不能证明它没有覆盖的工作。
:::

# 费曼讲解：场馆开门与个人资料柜

## 生活类比

init 像物业，准备基础设施并启动独立值班团队；servicemanager 像登记电话的总机；Zygote 像预备好的人员模板，派生出新的 system_server 团队。SystemServer 安排团队内部岗位，SSM 保存接收生命周期通知的对象。boot phase 像“现在可以依赖某类设施”的通知；用户解锁像个人资料柜开放，不是场馆再次开门。

::: {.callout .warn}
**类比局限**：真实系统有并行线程、锁、Binder、地址空间与访问控制。总机不转发每次业务调用；phase 不自动检查全部工作，服务也不都是独立进程。
:::

## 通俗解释与难点

“屏幕服务登记了”回答有没有入口；“默认显示建立了”回答 PMS 所需显示基础是否存在；“允许第三方代码运行”是另一层依赖；“用户已解锁”则是目标用户的数据条件。早期接口不是天然不能调用，但必须安全处理当时允许的请求。

难点有三组：init `service`、SystemService、应用 Service 不是同一对象；真正 system_server 进程先产生，`SystemServer.main()` 后创建 Java 组织者；`systemReady()`、phase、全局属性和每用户广播不是统一协议。后台线程只是改变执行位置，不会自动消除依赖环。

# 架构设计

## 组成与职责

| 组件 | 职责 | 真实符号 |
|---|---|---|
| init first / SELinux / second stage | 基础准备、安全身份、属性和事件循环 | `FirstStageMain()`、`SetupSelinux()`、`SecondStageMain()` |
| rc action 与队列 | 匹配条件并执行命令 | `Action.CheckEvent()`、`ActionManager.ExecuteOneCommand()` |
| init service | 独立进程启动与回收 | `Service.Start()`、`RunService()`、`Reap()` |
| native servicemanager | Binder 名字登记、查询与死亡清理 | native `ServiceManager.addService/getService/binderDied()` |
| Zygote | 创建 system_server 并建立入口 | `ZygoteInit.forkSystemServer()` |
| SystemServer | 组织设备级服务 | `SystemServer.main()`、`run()` |
| SystemServiceManager（SSM） | 创建/登记对象，分发 phase/user | `startService()`、`startBootPhase()`、`onUser()` |
| SystemService | system_server 内部生命周期协议 | `onStart()`、`onBootPhase()`、用户回调 |
| Java ServiceManager | 框架侧 Binder 发布/查询入口 | `android.os.ServiceManager.addService/getService()` |
| LocalServices | 同进程类键接口表 | `LocalServices.addService/getService()` |
| Context / Manager facade | 调用方类型化 API 与封装 | `ContextImpl.getSystemService()`、`SystemServiceRegistry.getSystemService()` |
| UserController | 每用户运行、解锁、切换 | `handleMessage()`、`finishUserUnlocking()`、`finishUserUnlocked()` |

::: {.diagram caption="进程监督、对象生命周期和调用入口分层；总机不转发每次业务请求"}
```mermaid
flowchart TB
    I["init：PID 1"] -->|启动和监督进程| SM["native servicemanager"]
    I -->|启动进程| Z["zygote"]
    Z -->|fork| SS["system_server 进程"]
    SS --> O["SystemServer Java对象"]
    O --> M["SystemServiceManager"]
    M -->|onStart / phase / user| S["SystemService对象"]
    S -->|publishBinderService| SM
    S -->|publishLocalService| L["LocalServices：同进程表"]
    C["Context / Manager"] -->|查询端点| SM
    C -->|业务调用| S
    S -->|获取直接接口| L
```
:::

图中服务是受 SSM 管理的例子，不表示全部服务都继承 SystemService。PMS 有直接创建、发布和调用 ready 的路径。rc service 是进程声明，Binder 名字是端点登记，应用 `android.app.Service` 是应用组件；三者不能套用 SSM 对象生命周期。

## 设计取舍

| 决策 | 备选方案 | 收益 | 代价/边界 |
|---|---|---|---|
| init 监督进程 | 各程序自管恢复 | 统一触发、回收、restart | rc 与联动动作影响系统 |
| 多服务同住 system_server | 全部独立进程 | 内部直接协作，减少 IPC | 锁、线程和进程故障可跨服务影响 |
| 先发布、分阶段准备 | 全部结束才发布 | 支持早期消费者 | 早期请求必须安全处理 |
| phase 与用户事件分开 | 单一全局 ready | 表达多用户与不同依赖 | 服务维护状态组合 |
| APEX 类别最后启动 | 平台后续启动依赖动态模块 | 控制独立更新的依赖稳定性 | 晚服务不能假定收到历史 phase |

# 实现流程

## 流程一：init → Zygote → 真正 system_server

::: {.diagram caption="普通完整启动主线；init事件与Java boot phase不是同一组阶段"}
```mermaid
sequenceDiagram
    participant I as init
    participant SM as servicemanager
    participant Z as Zygote
    participant SS as system_server
    participant M as SystemServiceManager
    I->>I: FirstStageMain → SetupSelinux<br/>→ SecondStageMain
    I->>I: LoadBootScripts；执行rc action
    I->>SM: start servicemanager
    I->>I: late-init → fs / post-fs-data<br/>→ zygote-start
    I->>Z: start zygote；--start-system-server
    Z->>SS: Zygote.forkSystemServer
    SS->>SS: RuntimeInit入口 → SystemServer.main
    SS->>M: bootstrap服务；phase 100
    SS->>M: core服务
    SS->>M: other；phase 200 / 480 / 500 / 520
    SS->>M: AMS.systemReady回调；phase 550 / 600
    SS->>M: startApexServices；封闭新增列表
    Note over SS,M: 后续AMS.finishBooting<br/>派发phase 1000
```
:::

| 步骤 | 真实调用点 | 意义 |
|---|---|---|
| 1 | first_stage_main.cpp的`main()` → `FirstStageMain()` | 普通ramdisk静态入口；基础挂载、必要设备及早期分区，不保证所有用户存储可用 |
| 2 | `FirstStageMain()` → `SetupSelinux()` → `SecondStageMain()` | 普通主线以 exec 推进，保持 PID；不是三个常驻 init 进程 |
| 3 | `SecondStageMain()`、`LoadBootScripts()` | 建属性/回收机制，解析 rc，排入 early-init、init、late-init 等 |
| 4 | `Action.CheckEvent()`、`ActionManager.ExecuteOneCommand()` | 匹配条件后执行命令；事件入队不等于业务 ready |
| 5 | `Service.Start()`、`RunService()` | fork/clone，设置进程属性并执行程序 |
| 6 | servicemanager `main()` | 建立 Binder context manager 与 Looper |
| 7 | app_process `main()` → `ZygoteInit.main()` | 创建运行时，主 Zygote 处理启动 system_server 参数 |
| 8 | `ZygoteInit.forkSystemServer()` → `Zygote.forkSystemServer()` | 专用参数创建并 native 专门化 system_server |
| 9 | `handleSystemServerProcess()` → `zygoteInit()` | 子进程关闭 Zygote 监听 socket，准备类加载与运行时入口 |
| 10 | `RuntimeInit.applicationInit()`、`findStaticMain()`、`MethodAndArgsCaller.run()` | 找到并执行 `SystemServer.main()` |
| 11 | `SystemServer.main()`、`run()` | 创建 Java 对象，准备主 Looper、System Context、SSM 与 init 线程池 |
| 12 | `AMS.systemReady()`、`finishBooting()` | 第三方代码边界与后续设备开机完成分别推进 |

### init 阶段、action 与 native 进程

`FirstStageMain()` 做基础准备和普通启动的早期挂载，exec 带 `selinux_setup` 参数的 init；`SetupSelinux()` 准备策略和执行上下文，再 exec `second_stage`。`SecondStageMain()` 建立属性、signal/epoll 回收和属性服务，并调用 `LoadBootScripts()`。默认加载系统和各分区 init 配置；启动属性和特殊模式可改变选择。

rc 的 `service` 声明程序、uid、socket 等；`on ...` 声明条件及命令。`start` 启动一个 service，`class_start` 启动类内相应 service；类不是自动依赖图，start 返回不证明 daemon 完成初始化。

当前 `late-init` 排入 early-fs、fs、post-fs、late-fs、post-fs-data，以及后续 BPF、zygote-start、early-boot、boot 等。`trigger` 是排队，不是“整条启动瞬间完成”。`zygote-start` 等待 `odsign.verification.done`，再启动 statsd、zygote、zygote_secondary。板级 rc 可增加条件；post-fs-data 已发生也不代表所有用户 CE 解锁。

### event 与 property trigger

`Action.CheckEvent(EventTrigger)` 比较事件并检查属性条件；`CheckEvent(PropertyChange)` 要求该 action 没有 event trigger，再检查属性。故 `on boot && property:x=y` 在 boot 事件时检查 x；不能认为 boot 之后 x 变为 y 一定重放该 action。纯属性 action 可由变化触发，second stage 还安排基于当前值的属性检查。

`wait_for_prop` 是显式等待；`ctl.start/stop/restart` 是进程控制消息，不是普通持久属性的同义词。启动触发、进程存活、业务 ready 是三个不同问题。

### servicemanager 与真正 system_server

native servicemanager 由 init 启动。其 `main()` 建 Binder context manager、manager 对象和 Looper；`servicemanager.ready` 是它自身状态，不是业务服务总 ready。native `ServiceManager.addService()` 检查发布资格并登记端点、关注死亡，`binderDied()` 删除对应项。客户端发现端点后直接调用，不经总机逐次转发。

`init.zygote64.rc` 的 app_process 参数包含 `--zygote --start-system-server`。Zygote 专用参数指定 system UID/GID、名字和入口类；native fork/专门化后，子进程才进入 `SystemServer.main()`，执行 `new SystemServer().run()`。进程、SystemServer 对象、SSM 和服务对象不是同一东西。

安全只点到边界：`SpecializeCommon()` 使用真实 system-server 标志，seapp 规则匹配 `system_server_startup`，post-fork system-server hooks 后切到 `system_server`。名字或 system UID 不能替代安全身份链，完整规则见[权限与安全架构](android-permission-security-architecture.html)。

### 四类服务的当前真实顺序

`SystemServer.run()` 原文连续摘录：

```java
            startBootstrapServices(t);
            startCoreServices(t);
            startOtherServices(t);
            startApexServices(t);
```

| 类别 | 已核角色 | 不是 |
|---|---|---|
| bootstrap | Power 早发布，AMS 建电源关联；DMS 经 phase 100 建显示前置，再创建 PMS；后续启动 SensorService | 所有能力已完全 ready |
| core | 电池、使用统计等基础服务，仍有依赖/能力条件 | 无依赖并行名单 |
| other | WMS 等创建、多个 phase、具体 ready 调用、AMS ready 回调 | 只创建对象的名单 |
| APEX | 元数据声明的服务按类名/可选 jar 启动，最后封闭列表 | 全部 APEX 挂载/激活/native 进程都发生于此 |

`startApexServices()` 取 `ApexManager.getApexSystemServices()`，调用 `startService()` 或 `startServiceFromJar()`，最后 `sealStartedServices()`。源码说明最后启动可降低独立模块更新的稳定性问题和平台到模块的后续启动依赖；不意味着其他类别从未使用 APEX 代码。

## boot phase 的范围

| 常量 | 契约与真实使用 |
|---|---|
| `100 PHASE_WAIT_FOR_DEFAULT_DISPLAY` | DMS 等默认逻辑显示及 VirtualDisplayAdapter；PMS 创建前推进 |
| `200 PHASE_WAIT_FOR_SENSOR_SERVICE` | SensorService 等异步 native 启动 Future；WMS 创建前推进 |
| `480 PHASE_LOCK_SETTINGS_READY` | 可获取锁设置，不等于用户解锁 |
| `500 PHASE_SYSTEM_SERVICES_READY` | 核心服务调用边界；Power 在此执行自身 `systemReady()` |
| `520 PHASE_DEVICE_SPECIFIC_SERVICES_READY` | 设备专属服务调用边界 |
| `550 PHASE_ACTIVITY_MANAGER_READY` | 可以广播 Intent |
| `600 PHASE_THIRD_PARTY_APPS_CAN_START` | 可启动/绑定第三方代码，应用可调用服务 Binder |
| `1000 PHASE_BOOT_COMPLETED` | 后续设备级完成边界，不等于全部用户/后台工作完成 |

SSM 要求 phase 严格递增，保存当前值并顺序调用当时列表的 `onBootPhase()`；不是百分比，也不动态分析依赖。`startService()` 只登记和 `onStart()`，**无历史补发**。当前正常链中 550/600 在 other 的 AMS ready 回调内推进，APEX 类别随后启动，晚服务不能假定收到此前 500/600。

phase 500 也不是全部 `systemReady()` 的统一完成证明：Power 在该回调里调用自身 ready；SystemServer 发出 500 后仍直接调用 PMS 的 `systemReady()` 和 DMS 的 `systemReady(safeMode)`。必须核真实调用点。

## 流程二：创建 → 发布 → 阶段生效 → 消费

::: {.diagram caption="Power早期发布与phase 500初始化分开；Binder和LocalServices两条链"}
```mermaid
sequenceDiagram
    participant SS as SystemServer
    participant M as SystemServiceManager
    participant P as PowerManagerService
    participant SM as servicemanager
    participant L as LocalServices
    participant D as DisplayManagerService
    participant C as Context / PowerManager
    SS->>M: startService(PowerManagerService.class)
    M->>P: Context构造器 → onStart
    P->>SM: publishBinderService("power", ...)
    P->>L: publishLocalService(PowerManagerInternal, ...)
    SS->>D: 后续启动；发布DisplayManagerInternal
    SS->>M: startBootPhase(500)
    M->>P: onBootPhase(500) → systemReady
    P->>L: getLocalService(DisplayManagerInternal)
    P->>D: LocalService.initPowerManagement
    C->>C: ContextImpl → SystemServiceRegistry
    C->>SM: 查找power等端点
    C->>P: IPowerManager业务调用
```
:::

facade 查询画在 500 后仅展示消费链，不限制所有早期消费者。

| 环节 | 真实符号 | 行为 |
|---|---|---|
| 创建 | `SSM.startService(Class)` | 检查继承，反射调用 public Context 构造器 |
| 登记/启动 | `startService(SystemService)` | 按类名避免重复启动，保存对象并直接 `onStart()` |
| Binder 发布 | `PowerManagerService.onStart()`、`SystemService.publishBinderService()` | 经 Java ServiceManager 登记到 native 名字服务 |
| 本地接口 | `publishLocalService()`、`LocalServices.addService()` | 类键到直接对象，不是跨进程目录 |
| 推进/生效 | `SSM.startBootPhase()`、`PowerManagerService.onBootPhase()`、`systemReady()` | phase 500 取得后续内部依赖，初始化显示电源协作 |
| 内部消费 | `DMS.LocalService.initPowerManagement()` | 提供同进程显示电源入口 |
| facade | `ContextImpl.getSystemService()`、Registry 的 Power fetcher | 查询 power/thermal Binder，构造 PowerManager |
| 业务读取 | `PowerManager.isInteractive()` | 查询交互状态，不是全部开机完成检测 |

`PowerManagerService.onStart()` 原文如下；Watchdog 注册仅保留真实代码，不展开其算法：

```java
    public void onStart() {
        publishBinderService(Context.POWER_SERVICE, mBinderService, /* allowIsolated= */ false,
                DUMP_FLAG_PRIORITY_CRITICAL);
        publishLocalService(PowerManagerInternal.class, mLocalService);

        Watchdog.getInstance().addMonitor(this);
        Watchdog.getInstance().addThread(mHandler);
    }
```

SystemServer 明确把 Power 放早：其他服务需要它，native daemon 可等端点注册，因此必须立即安全处理允许的早期请求，包括权限验证。随后 `AMS.initPowerManagement()` 取得 PowerManagerInternal；phase 500 才补 DisplayManagerInternal 等依赖并初始化显示电源。不是“发布前全部完成”，也不是“500 前全部方法禁用”。

### 原文：phase 只分发当前列表

`SSM.startBootPhase()` 的连续片段（不是完整方法）：

```java
            final int serviceLen = mServices.size();
            for (int i = 0; i < serviceLen; i++) {
                final SystemService service = mServices.get(i);
                long time = SystemClock.elapsedRealtime();
                t.traceBegin("OnBootPhase_" + phase + "_" + service.getClass().getName());
                try {
                    service.onBootPhase(mCurrentPhase);
```

| 机制 | 回答的问题 | 不负责 |
|---|---|---|
| Binder 发布 | 允许的调用方能否找到端点 | 业务数据、硬件和用户 CE 总完成 |
| LocalServices | 同进程怎样取得直接接口 | 跨进程寻址、业务线程安全 |
| Context facade | 怎样获得类型化 API | 创建服务、全局 ready 检测 |
| phase/Future/状态/回调 | 某项依赖是否满足 | 未覆盖的其他条件 |

LocalServices 只同步保护映射，重复注册同类会报错；返回后方法线程安全归实现，不是热替换容器。Context facade 可能有缓存/额外依赖：Power 查询 power 和 thermal；显示底层 `DisplayManagerGlobal.getInstance()` 查询 display。发现权限、调用权限和方法 ready 也分别检查。

### 两个真实反例

**PMS 不强制走 SSM。**`SystemServer.startBootstrapServices()` 调用 `PMS.main()`，PMS 创建对象并发布 `IPackageManagerImpl` 到 `"package"`、native 接口到 `"package_native"`，另有 PackageManagerInternal 本地接口；之后 SystemServer 直接调用其 ready。目录名不是继承或生命周期证据。

**DMS 发布不等于显示已建立。**`onStart()` 加载配置、给 DisplayThread 提交 adapter 注册，然后发布接口；`onBootPhase(100)` 才等默认逻辑显示和 VirtualDisplayAdapter，超时抛异常。PMS 前置靠真实结果等待，不靠名字存在。

## 流程三：每用户启动、解锁和切换

::: {.diagram caption="CE条件驱动unlock链；switching是独立事件，不是固定unlock后继"}
```mermaid
sequenceDiagram
    participant U as UserController
    participant F as FgThread
    participant M as SystemServiceManager
    participant S as 支持目标用户的服务
    participant D as DisplayManagerService
    U->>M: USER_START_MSG → onUserStarting
    M->>S: onUserStarting(TargetUser)
    U->>U: 检查CE已解锁及用户状态
    U->>F: onBeforeUnlockUser<br/>推进RUNNING_UNLOCKING
    F->>U: USER_UNLOCK_MSG
    U->>M: onUserUnlocking(userId)
    M->>S: onUserUnlocking(TargetUser)
    U->>U: finishUserUnlocked<br/>推进RUNNING_UNLOCKED
    U->>M: 后续USER_UNLOCKED_MSG → onUserUnlocked
    M->>D: onUserUnlocked → scheduleTopologiesReload
    Note over U,D: 另一路USER_CURRENT_MSG<br/>→ onUserSwitching(from,to)
```
:::

| 环节 | 真实调用点 | 边界 |
|---|---|---|
| starting | `UserController.handleMessage()`、`Injector.onUserStarting()`、`SSM.onUserStarting()` | 为支持的运行用户准备状态，不表示前台/CE 可用 |
| unlocking 前置 | `finishUserUnlocking()` | 先检查 CE 已解锁、有效用户及当前状态 |
| 数据/状态 | `FgThread.getHandler()`、`UserManagerService.onBeforeUnlockUser()` | 磁盘准备后推进 RUNNING_UNLOCKING |
| unlocking 分发 | `handleMessage()` → `SSM.onUserUnlocking()` | CE 已可用，状态还在 unlocking |
| unlocked | `finishUserUnlocked()`、`finishUserUnlockedCompleted()`；后续消息 → `SSM.onUserUnlocked()` | 状态与后续工作推进，不证明自建异步任务结束 |
| switching | `handleMessage()` → `SSM.onUserSwitching()` | USER_CURRENT_MSG 表示前台用户变化 |
| 服务落实 | `DMS.onUserUnlocked/onUserSwitching()`、`scheduleTopologiesReload()` | 用户显示策略变化，拓扑重载可继续排 BackgroundThread |

SSM 解锁分发原文：

```java
                    case USER_UNLOCKING:
                        service.onUserUnlocking(curUser);
                        break;
                    case USER_UNLOCKED:
                        service.onUserUnlocked(curUser);
                        break;
```

`SystemService.onUserUnlocking()` 契约明确：CE 已可用，分发中为 RUNNING_UNLOCKING，完成后才推进 RUNNING_UNLOCKED。实现应分清“unlocking 或 unlocked”与“必须已经 unlocked”。SSM 用 `isUserSupported()` 筛选；switching 时 from/to 任一受支持即可通知。starting 不表示前台，switching 不表示解锁；stopping/stopped 用于每用户清理，不必销毁设备级对象。

### 三种 boot completed

| 事件 | 生产位置 | 范围 |
|---|---|---|
| `PHASE_BOOT_COMPLETED` | `AMS.finishBooting()` → SSM phase 1000 | 设备级服务通知 |
| `sys.boot_completed=1` | 同一方法后续设置全局属性 | init/property 消费者看到的设备状态 |
| 每用户 locked/boot-completed 广播 | UserController 用户路径 | Direct Boot 与该用户解锁后的相应通知，不代表其他用户 |

`AMS.finishBooting()` 检查 boot animation 完成，不满足时请求稍后继续；派发 phase 1000 后再设置全局属性并进入 UserController 处理。`ACTION_BOOT_COMPLETED` 的相应用户路径还涉及解锁条件，不能由全局属性推导每用户 CE。广播已送达也不表示接收者后台业务完成。

::: {.callout .danger}
**发现服务 ≠ 业务 ready；设备 boot completed ≠ 所有用户 unlocked；回调返回 ≠ 自建任务全部完成。**
:::

## 生命周期、线程与性能

| 操作 | 实际线程/寿命 | 含义 |
|---|---|---|
| init action | 主循环执行命令，属性/进程通知唤醒 | daemon 启动不等于其业务完成 |
| SystemServer/SSM 启动与 phase | 调用线程直接调用，正常主要在启动主线程；最后进入 Looper.loop | 慢回调阻塞后续，不代表业务都在主线程 |
| DMS / Power | DMS 用 DisplayThread；Power 有自有 ServiceThread/Handler，另有 Binder 线程 | 生命周期、异步工作和 IPC 并发分开 |
| 用户回调 | UserController Handler 用 AMS ServiceThread Looper；磁盘准备在 FgThread | 不是统一 system_server 主线程 |
| 用户并行分发 | 非低内存设备的非 system 用户，部分 other 类别 starting 可进线程池；completed-event 另有池路径 | unlocking/unlocked/switching 不采用同样并行策略 |
| SystemService 对象 | 通常跟随 system_server，SSM 保存引用 | 无应用 Service 式通用 onDestroy；用户停止不必销毁对象 |

SSM 的慢调用警告是性能信号，不是统一超时杀对象规则。`SensorService` 构造时提交 native 启动到 init 池，onStart 发布本地接口，phase 200 等 Future；DMS phase 100 等 DisplayThread 结果。并行启动与消费前汇合可以同时存在。

SystemServer 提前初始化 ART 入口的注释指出：跨 dex 类链接与 GC 互斥，PMS 大量分配可触发 GC，时序有性能原因。实际收益需 trace，不宣称固定耗时或百分比。

**phase 1000 对 init 池确有额外保证**：SSM 完成该阶段回调后调用 `SystemServerInitThreadPool.shutdown()`，关闭并受限等待，未终止可抛错。不能说它完全不等待异步初始化；也不能扩大到全部服务自建 Handler、Executor、网络和广播任务。DMS 用户拓扑重载是独立后台队列的真实例子。

## 异常恢复：进程 restart 与对象失败不同

| 故障单位 | 已核行为 | 不能推出 |
|---|---|---|
| init 非 oneshot 退出 | `Service.Reap()`、`HandleProcessActions()` 按 disabled/reset、周期等安排 restart | 全部立即无限重启 |
| init oneshot 退出 | 通常进入 disabled，不自动重启；显式控制另有规则 | 永远不能再次启动 |
| 构造/onStart/phase 异常 | SSM 包装或传播；onStart 前可能已登记对象 | 自动只重启对象、撤销全部副作用 |
| 用户回调普通 Exception | `SSM.onUser()` 记录失败并继续分发 | 已修复业务一致性；所有 Throwable 都被处理 |
| 业务 Binder 异常 | 看 IPC 与实现处理边界 | 任意异常必杀 system_server |
| system_server 死亡 | Zygote 专用 PID 分支杀 Zygote，init 再建 Zygote/system_server | 等价 app 重建或必然内核冷重启 |
| 普通 app 死亡 | 不进入上述 system_server PID 专用联动分支 | 组件恢复规则能套到系统对象 |

可重启的 init service 在 Reap 后进入 restarting、执行 onrestart，主循环按周期安排 Start；周期还有崩溃限速，不能概括成退出后固定等几秒。zygote、servicemanager rc 有联动/critical 规则，独立进程死亡也可能扩大影响。

Zygote JNI `SigChldHandler()` 比较死亡 PID 与 `gSystemServerPid`，匹配则 `kill(getpid(), SIGKILL)`，由 init 的 zygote 策略重建。重复崩溃、critical 条件和设备动作另有边界；不承诺所有设备只运行时重建，也不推导全部 app 清理策略。详见[进程、内存、ANR 与 Watchdog](android-process-memory-anr-watchdog.html)和[AMS 组件与恢复](android-ams-components-recovery.html)。

# 应用与适用场景

## API 速查

| API | 用途 | 注意点 |
|---|---|---|
| `SSM.startService()` | 创建/登记内部对象 | 非应用 SDK，不是启动进程 |
| `SystemService.onStart()` | 建入口与早期能力 | 安全处理允许的早期请求 |
| `publishBinderService()` | 注册 IPC 端点 | 发现、权限和 ready 分开 |
| `publishLocalService()` | 注册内部接口 | 不自动线程安全 |
| `startBootPhase/onBootPhase()` | 推进依赖边界 | 递增，无历史补发 |
| 用户回调 | 每用户状态准备/清理 | 不等同设备重启 |
| `Context.getSystemService()` | 获取 facade | 不创建服务、不证明全部完成 |

## SDK 消费示例

说明性 Java 片段，持有合法 `context` 并引入相应 SDK 类型；不是源码摘录或完整应用，未编译运行：

```java
PowerManager power = context.getSystemService(PowerManager.class);
DisplayManager displays = context.getSystemService(DisplayManager.class);
Display defaultDisplay = displays == null
        ? null : displays.getDisplay(Display.DEFAULT_DISPLAY);
boolean interactive = power != null && power.isInteractive();
```

只查询当前显示/交互状态。interactive 不能代替用户解锁或全部后台工作完成；查询也不能代替需要权限的控制操作。

## 新 SystemService 示例：非普通 SDK

**framework/system_server 集成教学示例，不是 AOSP 原文。**完整类只演示本地发布与阶段分离，未编译运行；不以空 Binder 冒充业务协议。AIDL、权限、每用户数据与补偿需另设计。

```java
import android.content.Context;
import com.android.server.SystemService;

public final class ExampleSystemService extends SystemService {
    public static final class State {
        public volatile boolean coreReady;
    }
    private final State state = new State();
    public ExampleSystemService(Context context) {
        super(context);
    }
    @Override public void onStart() {
        publishLocalService(State.class, state);
    }
    @Override public void onBootPhase(int phase) {
        if (phase == PHASE_SYSTEM_SERVICES_READY) {
            state.coreReady = true;
        }
    }
}
```

须在合适启动位置由 SSM 登记；若 500 后才启动，不会因历史 phase 自动置 true。字段仅作教学阶段记录，不是全系统 ready；真实系统应定义稳定接口而非开放可写状态。新增对象也不会自动获得 SDK facade 或安全策略。

## 真实场景、替代与坑

| 场景 | 真实调用方 | 角色 |
|---|---|---|
| 电源早期依赖 | `SystemServer.startBootstrapServices()`、`AMS.initPowerManagement()` | 先发布再补协作 |
| PMS 的显示前置 | `DMS.onBootPhase(100)`、`SystemServer.startBootstrapServices()` | 等显示结果才创建 PMS |
| 显示电源协作 | `PowerManagerService.systemReady()` → `DMS.LocalService.initPowerManagement()` | 内部直接接口 |
| WMS 传感器前置 | `SensorService.onBootPhase(200)`、`SystemServer.startOtherServices()` | 异步启动、消费前汇合 |
| 用户显示配置 | `DMS.onUserUnlocked/onUserSwitching()` | 设备对象存续，用户策略变化 |

| 不适用场景 | 原因 | 替代 |
|---|---|---|
| 应用业务组件 | 生命周期/权限范围不同 | 应用 Service、绑定或后台任务机制 |
| 原生 daemon 监督 | SSM 不回收独立进程 | rc service 与真实 readiness 协议 |
| 等具体异步结果 | phase 不知道任意业务任务 | Future、回调、明确状态协议 |
| 每用户 CE | 设备完成不是用户解锁 | 目标用户状态和回调 |
| 热插拔/网络/HAL 重连 | 不会重播全局 boot phase | 对应状态、死亡通知和重连 |

| 坑 | 源码依据/排查方向 |
|---|---|
| 找到 Binder 就认为 ready | 检查发布位置、接口早期契约、权限和结果条件 |
| 按目录推断 PMS 生命周期 | 回到 PMS.main 直接创建/发布 |
| 晚服务漏 500 | startService 无补发，检查集成时序 |
| 切换后数据串用户 | 检查 userId、from/to 和过期异步结果 |
| 开机挂默认显示 | 找显示生产者线程、等待条件和锁，不加固定 sleep |
| boot completed 后仍有任务 | 区分受管理 init 池与自建队列 |
| “服务崩溃”导致重建 | 确认对象异常、传播边界或整个进程死亡 |

排查先建最小链：生产者启动 → 发布 → 消费条件 → 等待线程 → 故障单位。日志只证明实际记录的边界，不能代替未记录状态。

# 苏格拉底提问

**Q1〔L1 概念澄清〕：init service、SystemService、应用 Service 分别是谁？**

<details>
<summary>参考思路</summary>

分别是进程声明/监督单位、system_server 生命周期对象和应用组件。由 init、SSM/实现、AMS/应用端推进，不能共享启动、销毁和 restart 结论。

</details>

**Q2〔L2 假设探查〕：拿到 PowerManager 是否说明 Power 全部完成？500 前又是否全部不能调用？**

<details>
<summary>参考思路</summary>

都不是。onStart 先发布，500 才补依赖；facade 不证明初始化。同时早期 Power 必须安全处理允许的 Binder 请求，应按具体方法契约判断。

</details>

**Q3〔L3 因果追问〕：去掉 phase 100 等待，保留 DMS 发布，为什么不是等价优化？**

<details>
<summary>参考思路</summary>

DMS.onStart 提交 adapter 注册后发布；onBootPhase(100) 等默认逻辑显示/VirtualDisplayAdapter；SystemServer 此后才 PMS.main。删除等待消除了消费者的结果保证。[推断]可能产生时序错误，但具体表现和概率需实验核实。

</details>

**Q4〔L4 边界测试〕：1000 后启动另一用户，是否已经解锁？**

<details>
<summary>参考思路</summary>

没有保证。该用户仍需 starting、CE 检查、unlocking、unlocked。某用户 BOOT_COMPLETED 也不能证明其他用户或接收者后台业务完成。

</details>

**Q5〔L5 关联迁移〕：LocalServices 与 Context facade 都返回对象，为何不是同一种发现/恢复机制？**

<details>
<summary>参考思路</summary>

前者返回同进程内部接口；后者是可持有 Binder proxy 的 API 封装。二者不自动启动/恢复服务，注册表同步也不保护业务状态，端点重发现不等于状态补偿。

</details>

## 思想实验：后台线程的依赖环

甲在 phase 500 post 任务，该任务等乙的 phase 600；甲又阻塞等任务完成。扩大线程池能解决吗？

<details>
<summary>参考思路</summary>

题设中不能。SSM 同步派发 500，甲不返回就不能正常推进 600。换线程不消除逻辑依赖环；应调整阶段或采用可返回的异步状态，并定义消费者可用条件。

</details>

**Q6〔L6 反向论证〕：怎样反驳“系统服务都是 init 进程，restart 就恢复；BOOT_COMPLETED 证明全部完成”？**

<details>
<summary>参考思路</summary>

Power/DMS 是同进程对象，PMS 直接创建发布，Binder 名字是端点；init restart 不是对象重启。SSM 没有统一回滚/重启协议，system_server 死亡触发 Zygote 专用联动。phase 1000、全局属性、用户广播范围不同；init 池有等待，但自建队列和稍后用户仍可继续。依据是源码边界，而非泛称系统复杂。

</details>

# 知识地图

> 开机是一系列有范围的能力承诺：进程先建立，对象再组织，接口按条件发布，依赖按 phase 推进，用户状态另走生命周期。

记住三点：分清进程/对象/端点/内部接口/facade；ready 带接口、依赖和用户；恢复先确定故障单位和监督者。

延伸：[应用启动](study/04_Android_应用启动全流程.html)、[PMS 与 OTA](android-pms-install-ota-app-data.html)、[Binder 并发](android-binder-ipc-concurrency.html)、[AMS 恢复](android-ams-components-recovery.html)、[ANR 与 Watchdog](android-process-memory-anr-watchdog.html)、[权限安全](android-permission-security-architecture.html)、[窗口/Insets/IME](android-window-layout-insets-ime.html)、[显示/用户/occupant](android-display-user-occupant-architecture.html)。系列专篇交叉链接用于继续深挖；本文在同一架构文件中更新启动叙事主线。

实践只选一个服务，做“构造 → 发布 → phase → 用户通知 → 消费者 → 失败边界”证据表，再比较 Power 与 PMS。本文未核 bootloader、全部服务/HAL readiness、板级配置和实机性能，不扩成普遍保证。

# 源码路径参考

均为标准相对路径，按符号定位，不依赖行号。

| 相对路径 | 定位内容 |
|---|---|
| `system/core/init/first_stage_main.cpp`、`system/core/init/Android.bp` | 普通ramdisk first-stage静态入口/构建 |
| `system/core/init/main.cpp` | selinux_setup/second_stage等模式分派 |
| `system/core/init/first_stage_init.cpp` | FirstStageMain |
| `system/core/init/selinux.cpp` | SetupSelinux |
| `system/core/init/init.cpp` | SecondStageMain、LoadBootScripts、HandleProcessActions |
| `system/core/init/action.cpp` | Action.CheckEvent |
| `system/core/init/action_manager.cpp` | 入队与 ExecuteOneCommand |
| `system/core/init/service.cpp` | Service.Start/RunService/Reap |
| `system/core/init/property_service.cpp` | 属性与控制消息 |
| `system/core/init/README.md` | oneshot、restart 周期语义 |
| `system/core/rootdir/init.rc` | action 与启动事件 |
| `system/core/rootdir/init.zygote64.rc` | Zygote 声明与联动 |
| `frameworks/native/cmds/servicemanager/main.cpp` | Binder context manager |
| `frameworks/native/cmds/servicemanager/ServiceManager.cpp` | addService/getService/binderDied |
| `frameworks/native/cmds/servicemanager/servicemanager.rc` | init 声明与联动 |
| `frameworks/base/cmds/app_process/app_main.cpp` | app_process、AppRuntime.onZygoteInit |
| `frameworks/base/core/java/com/android/internal/os/ZygoteInit.java` | forkSystemServer 与子进程入口 |
| `frameworks/base/core/java/com/android/internal/os/RuntimeInit.java` | applicationInit/findStaticMain |
| `frameworks/base/core/jni/com_android_internal_os_Zygote.cpp` | SpecializeCommon、SigChldHandler |
| `system/sepolicy/private/seapp_contexts` | system_server_startup 匹配 |
| `system/sepolicy/private/system_server_startup.te` | 启动 domain 边界 |
| `frameworks/base/services/java/com/android/server/SystemServer.java` | 四类启动、phase 和 ready |
| `frameworks/base/services/core/java/com/android/server/SystemService.java` | 生命周期契约 |
| `frameworks/base/services/core/java/com/android/server/SystemServiceManager.java` | 创建、phase/user 分发 |
| `frameworks/base/services/core/java/com/android/server/SystemServerInitThreadPool.java` | 受管理异步启动与 shutdown |
| `frameworks/base/core/java/com/android/server/LocalServices.java` | 同进程接口表，不在 services/core |
| `frameworks/base/core/java/android/app/SystemServiceRegistry.java` | facade 构建 |
| `frameworks/base/core/java/android/app/ContextImpl.java` | getSystemService |
| `frameworks/base/core/java/android/os/ServiceManager.java` | Java 发布/发现入口 |
| `frameworks/base/services/core/java/com/android/server/power/PowerManagerService.java` | 双发布与 phase 500 |
| `frameworks/base/services/core/java/com/android/server/display/DisplayManagerService.java` | 默认显示等待和用户回调 |
| `frameworks/base/services/core/java/com/android/server/pm/PackageManagerService.java` | main 直接创建/发布/ready |
| `frameworks/base/services/core/java/com/android/server/sensors/SensorService.java` | phase 200 Future 汇合 |
| `frameworks/base/services/core/java/com/android/server/am/ActivityManagerService.java` | Lifecycle/start/setSystemProcess/setWindowManager、systemReady/finishBooting |
| `frameworks/base/services/core/java/com/android/server/wm/ActivityTaskManagerService.java` | Lifecycle/start/initialize、getGlobalLock/setWindowManager |
| `frameworks/base/services/core/java/com/android/server/wm/WindowManagerService.java` | main/initPolicy/onInitReady/displayReady/systemReady/onSystemUiStarted |
| `frameworks/base/services/core/java/com/android/server/input/InputManagerService.java` | Lifecycle.onStart、setWindowManagerCallbacks/start/systemRunning |
| `frameworks/base/services/core/java/com/android/server/inputmethod/InputMethodManagerService.java` | Lifecycle/onStart/systemRunning、IME requested listener |
| `frameworks/base/services/core/java/com/android/server/pm/UserManagerService.java` | PMS Injector创建与LifeCycle发布user |
| `frameworks/base/services/core/java/com/android/server/pm/Installer.java` | Java客户端onStart/connect/checkBeforeRemote，不是native进程 |
| `frameworks/base/services/permission/java/com/android/server/permission/access/AccessCheckingService.kt` | 前置权限与AppOps本地后端，不等于PMS内Permission façade |
| `frameworks/base/services/core/java/com/android/server/am/UserController.java` | 用户状态与回调调用方 |

# 变更记录

| 版本 | 日期 | 变更 |
|---|---|---|
| v1.0 | 2026-11-17 | 建立 Android 16 开机、发布/phase/user 闭环，核对 Power/DMS/PMS 角色及恢复边界；仅新增本文，未编译、实机测试或发布。 |
| v1.1 | 2026-11-18 | 按实际源码增加前置叙事主章：PID1 init两次exec/rc队列/属性与回收/Zygote父子分支；逐步解释ATMS/AMS、Power/DMS/phase100/PMS及内部UMS/Permission、AMS正式发布、IMS Lifecycle/WMS回接和native start、IMMS/ready与SystemUI具体位置，补2图和原文片段；修正first-stage入口，保留生命周期表作后置参考。 |
