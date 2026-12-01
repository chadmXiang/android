---
title: "Android Binder IPC 架构与初始化：framework、JNI、native、驱动与并发"
date: "2026-11-27"
version: "v1.2"
status: "评审中"
author: "我"
summary: "从底层初始化讲到一次真实事务：先分清 framework Java、JNI、libbinder 与驱动各在哪一层，再串起进程/线程状态、fd/mmap、对象桥接、服务注册和业务调用；说清 Java Stub/BinderProxy 与 native JavaBBinder/BpBinder 的对应关系；并发、重入、oneway 和死亡恢复的边界也都保留。"
---

::: {.callout .info}
**源码基线：Android 16。** 已对照 Java/native Binder、ServiceManager，以及实际内核仓的 Binder 驱动和分配器，不只依据 UAPI 推测。框架用 AOSP 标准相对路径；`drivers/android/...`、`include/uapi/...` 是内核仓相对路径。定位使用真实符号，不绑定行号。
:::

本文补充 [Handler、AIDL 与 Messenger](handler-aidl-messagesender.html) 的 IPC 架构与并发部分，不重讲 AIDL 入门。默认讨论**内核 Binder IPC**；RPC/socket、NDK/Rust 后端不展开。已核内核源码不等于设备实际使用的镜像、配置和厂商 hook 已验证，边界见末尾。

# 先分清：framework、JNI、native 和 driver 分别在哪里

一次普通的 Java 跨进程 Binder 调用，不是“Java 进程先调一个 native 进程、再到系统服务”。**调用端的 Java、JNI、libbinder 都在调用进程里；服务端的 native Binder 和 Java 服务都在服务进程里；中间才跨 Binder 驱动。**这里的 native 首先是同进程的 C++ 实现层，不是另一个 daemon。

“Binder 初始化”也不是一个动作，至少要拆成六步：驱动提供设备和域；进程打开连接、映射接收空间；线程建立自己的调用/接收状态；Java 和 native 之间搭对象桥；服务对象导出、被发现；最后才是线程真正执行事务。下面先沿初始化的顺序走一遍，再把对象和一条真实调用串起来。运行之后的约束——并发、oneway 和死亡恢复——放到后面的章节讲。

# 主线一：底层 Binder 初始化到底初始化了什么

## 驱动全局注册：先有设备和域，尚无应用连接

内核的 binder_init 先建立全局的调试/日志和分配器基础，然后按配置注册设备或 Binder 文件系统。静态设备这条路径里，init_binder_device 分配 binder_device 和 binder_context，并注册 file operations；走 binderfs 创建设备时，同样会为每个设备建立独立的 context。

binder_context 以后会保存该设备域的 context-manager 根节点，但此刻还没有真实的 ServiceManager 注册上来，更没有各个应用的 binder_proc、接收 arena 或 Java 对象。所以不能写成“驱动启动时就为所有 App 把 Binder 初始化完了”。具体设备节点从哪来、binderfs 怎么挂载、和实际内核镜像如何对应，仍需设备验证。

## ProcessState是进程级libbinder状态，不是服务对象

ProcessState::self 通过 init 与 call_once 建立单例 gProcess；需要提前指定用哪个驱动时，改用 initWithDriver。在常规内核 Binder 分支上，ProcessState 持有 driver fd、接收映射、handle 代理缓存和线程池状态。之后进程里的多个 Binder 对象、多条线程，通常用的都是这同一份进程状态。

它不是每个 BBinder 一份，也不是每条 IPC 线程一份。self 构造完成也不等于线程池已经启动——mThreadPoolStarted 仍要靠显式调用 startThreadPool 才会改变。initWithDriver 不能在已有状态上随意切换到另一个设备，不要把它当成运行时切换 Binder 域的 API。

这里说“通常一份”，指的是 libbinder 单例的使用路径。驱动那边看到的是一次次独立的 open 连接：同一个 Linux 进程可以独立打开不同设备，也可以重复打开同一个设备，所以不能宣称一个进程在所有 Binder contexts 里必然只有一个 binder_proc。

## open_driver：先确认协议与配额，再建立mmap

真实函数是 ProcessState.cpp 里的 open_driver 自由函数，不是一个叫 ProcessState::openDriver 的方法。它先 open 设备，拿到带 O_RDWR/O_CLOEXEC 的 fd；随后用 BINDER_VERSION 校验协议，用 BINDER_SET_MAX_THREADS 设置普通驱动的增派配额，再尝试 oneway spam detection 配置；最后把有效的 fd 交给构造器继续处理。

open 进入驱动的 binder_open 之后，驱动会初始化当前连接的 binder_proc 以及锁、队列、凭据、优先级，绑定设备 context，执行 binder_alloc_init，最后把 binder_proc 保存到 filp.private_data。到这里，驱动就知道当前连接属于哪个地址空间、哪个设备域、谁是接收者了。

**open、协议检查、allocator 基础建立、接收映射、线程池，这是五个不同步骤。**在已核驱动中，binder_ioctl 公共入口在命令 switch 之前就会调用 binder_get_thread，所以连第一个 BINDER_VERSION ioctl 也可能顺手创建该线程的内核记录；并不是必须等到 joinThreadPool 才有 binder_thread。

ProcessState构造的原文局部：

```cpp
    String8 error;
    unique_fd opened = open_driver(driver, &error);

    if (opened.ok()) {
        // mmap the binder, providing a chunk of virtual address space to receive transactions.
        mVMStart = mmap(nullptr, BINDER_VM_SIZE, PROT_READ, MAP_PRIVATE | MAP_NORESERVE,
                        opened.get(), 0);
```

此局部不是完整可编译函数。映射失败/连接无效不应当成已经具备正常通信能力。

## mmap的是本连接接收arena，不是双方共享Java Parcel

映射长度是该实现的 BINDER_VM_SIZE，约 1MiB 减两页，权限 PROT_READ、标志 MAP_PRIVATE/MAP_NORESERVE。驱动的 binder_mmap 和 binder_alloc_mmap_handler 建立的是接收地址范围、页元数据和空闲区结构；真正的物理页要等后续事务分配时按需安装，mmap 并不会把全部载荷空间一次填满。

请求占用服务端的接收 arena，reply 占用调用端的接收 arena。发送端 native Parcel 的数据和对象偏移表，仍要由驱动复制/翻译到目标缓冲，接收者才能从自己的映射里读到。**它不是把发送端整个 Java 对象、Parcel 或地址空间共享给对方，也不是一块任意双向可写的内存。**

这个设计省掉了接收侧再经 ioctl 把全部载荷搬出来一趟，但不能由此推出“端到端零拷贝”：Java 字段的编码/解码、native Parcel 管理、内核里的载荷复制、对象和 FD 的翻译，是各自独立的成本。

## IPCThreadState是线程TLS；mIn/mOut不是上述接收映射

IPCThreadState::self 查当前线程的 TLS，查不到就构造一份线程状态。它持有进程的 ProcessState，初始化 caller 身份，并准备好 mIn/mOut 两个命令 Parcel。普通 client 的同步调用线程也需要它，但并不要求先加入服务接收线程池。

mOut 负责编排 BC_TRANSACTION 这类命令和事务描述，mIn 接收 BR_TRANSACTION/BR_REPLY 这类描述；它们是当前线程自己的命令缓冲。**而进程 mmap 出来的接收 arena 里放的，是驱动管理的实际事务载荷。**两者不能画成同一块内存。

驱动里的 binder_thread 按当前 PID 在这条 binder_proc 的线程树中查找或创建，普通 ioctl 就能建立记录。TLS、内核线程记录、Looper 身份、Linux 线程是几个不同的东西：记录存在，不等于这条线程愿意持续接收普通服务请求，也不等于它是线程池的一员。

## startThreadPool与joinThreadPool：配置配额不等于创建线程数

startThreadPool 首次被调用时启动一个 PoolThread；这个线程的 threadLoop 会取得自己线程的 IPCThreadState 并调用 joinThreadPool。join 把 BC_ENTER_LOOPER 或 BC_REGISTER_LOOPER 写入 mOut，然后持续领取驱动命令。

原文局部：

```cpp
    mProcess->checkExpectingThreadPoolStart();
    mProcess->mCurrentThreads++;
    mOut.writeInt32(isMain ? BC_ENTER_LOOPER : BC_REGISTER_LOOPER);

    mIsLooper = true;
    status_t result;
    do {
        processPendingDerefs();
        // now get the next command to be processed, waiting if necessary
        result = getAndExecuteCommand();
```

isMain 只是这条接收参与路径的参数，不能只凭名字认定它就是应用的 UI 主线程。startThreadPool 创建的初始 Linux 工作线程、驱动 BR_SPAWN_LOOPER 触发的附加线程、程序自己显式 join 进去的已有线程，三类要分开计数。默认的 15 是普通驱动的请求增派配额，不是构造器立刻启动 15 条线程，也不是进程里所有 Binder 相关线程的总数。

同步调用者没加入普通接收池，却仍可能在 waitForResponse 中执行与当前事务链关联的嵌套回调；但这不表示它要承担所有无关的进程待办。饱和与重入的细节见后文。

## Java Runtime怎样让App/system_server拥有自己的Binder能力

app_process 通过 AndroidRuntime::start 建立 VM；startReg 装上“native 线程挂接 VM”的钩子，并注册 framework 的 JNI。gRegJNI 里包含 Binder、Parcel、ServiceManagerNative 等注册入口；register_android_os_Binder 会缓存 Binder/BinderProxy 的 class、字段 ID 和方法 ID。

register_android_os_Binder 还会建立后面对象桥要用的缓存：gBinderOffsets 记录 Java Binder 类、mObject 字段 ID 和 execTransact 等方法 ID；gBinderProxyOffsets 记录 BinderProxy 类、mNativeData 字段 ID、getInstance 以及死亡回调等。Parcel.mNativePtr 由 Parcel 自己的 JNI 桥处理，不在 gBinderOffsets 里。

这些 field/method ID 让 native 能读取 Java 对象里的长字段、回调 Java 入口。**它们不是内核 handle，也不是那些字段当前保存的指针值。**从 JNI 注册缓存，到读取 Holder/ProxyNativeData，再到 driver 翻译 handle，是三个不同的层次。

**注册 JNI 入口不等于打开驱动、启动线程池，也不等于登记每个服务的 node。**Zygote 预备好的 VM/JNI 状态可以被子进程继承，但没法提前创建一份 ProcessState/driver 连接让子进程直接复用。libbinder 有 atfork 处理：继承了已有 gProcess 的子分支要关闭继承的 fd、打上 mForked 标记，verifyNotForked 会禁止继续使用；O_CLOEXEC 只管 exec 边界，替代不了这些 fork 规则。

普通 Zygote app 子路径经 handleChildProc 进入 ZygoteInit.zygoteInit；system_server 子路径经 handleSystemServerProcess 进入同一个方法。两者共同的 Binder 入口是：RuntimeInit.commonInit → **ZygoteInit.nativeZygoteInit** → native 回调 AppRuntime::onZygoteInit → ProcessState::self/startThreadPool，之后才是 RuntimeInit.applicationInit 和目标 main。注意 Java 的 native 方法归 ZygoteInit 所有，不是 RuntimeInit.nativeZygoteInit。

AppRuntime原文：

```cpp
    virtual void onZygoteInit()
    {
        sp<ProcessState> proc = ProcessState::self();
        ALOGV("App process: starting thread pool.\n");
        proc->startThreadPool();
    }
```

这一步启动的是子进程的接收线程，并不让当前启动线程直接 join；app 主线程会继续进入 ActivityThread.main 和主 Looper，system_server 主线程则进入 SystemServer.main。fast-fork/USAP 等启动入口的差异要按对应路径核对，不能拿一个 handleChildProc 概括所有进程创建。

startReg 设置的 javaCreateThreadEtc/javaThreadShell 还会让相应的 native 线程先 AttachCurrentThread，再执行线程入口。这解释了 native Binder 接收线程为什么能合法回调 Java Stub，而不必要求所有事务改投 UI 线程。

## native daemon初始化：ServiceManager不是普通线程池模型

独立 native 服务不走上面的 Java 入口。SurfaceFlinger 的 main 会显式取得 ProcessState、启动线程池，然后初始化并发布自身，主线程还有自己的 run 循环。

servicemanager 走的是另一套：initWithDriver、maxThreads=0，设置用户态 context object 并 becomeContextManager；它不 startThreadPool，而是用 Looper 注册 Binder fd，由 BinderCallback::handleEvent 经 handlePolledCommands 持续派发。所以 **max=0 不是没人处理事务**，只是换了一种执行资源模型。

context-manager 注册先用 BINDER_SET_CONTEXT_MGR_EXT，必要时回退到旧接口。驱动检查当前设备 context 的根管理节点与权限条件，然后登记 binder_context_mgr_node。client 用 getContextObject/getStrongProxyForHandle(0) 就能引导到这个根，不需要先问另一个目录“目录在哪里”。注意它只属于该 Binder 设备域，不能把所有 contexts 当成同一个根。

::: {.diagram caption="Binder初始化分作用域：JNI预备、进程连接、线程接收和目录根对象不是一次动作"}
```mermaid
sequenceDiagram
    participant R as AndroidRuntime / Zygote预备VM
    participant C as App或system_server子进程
    participant P as ProcessState / libbinder
    participant K as Binder设备 / 驱动
    participant T as IPCThreadState / 接收线程
    R->>R: 注册Binder/Parcel/JNI<br/>缓存class、field、method
    Note over R,C: fork可继承VM/JNI<br/>不能复用父的既有driver状态
    C->>P: onZygoteInit → self
    P->>K: open设备 → binder_proc/alloc
    P->>K: VERSION / MAX_THREADS等ioctl
    Note over P,K: 普通ioctl已可建立内核thread记录
    P->>K: mmap本连接接收arena
    C->>P: startThreadPool
    P->>T: 初始PoolThread取得TLS<br/>join发送ENTER_LOOPER
    T->>K: 持续领取/执行事务命令
    Note over C,T: 启动主线程继续Java main/Looper<br/>不是每个Service独立建池
```
:::

# 主线二：framework Java 与 native 对象怎样对应

## 同名IBinder与两种Proxy，不能当成一层

Java 的 android.os.IBinder 是 Java 接口，native 的 IBinder 是 C++ 接口，两者只是同名。AIDL 生成的 Java IInterface.Stub.Proxy 是**带业务协议的代理**，它的 mRemote 持有一个 Java IBinder；普通远程业务目标通常是 BinderProxy。BinderProxy 只负责通用传输，并不理解某个服务的业务字段。

native 侧同样分两层：BpInterface/BnInterface 表达接口协议角色，BpBinder/BBinder 承接通用事务。**BpInterface 并不继承 BpBinder**，而是通过基础引用关系持有底层 IBinder。不要把所有名字里带 Proxy 或 Binder 的类合成一个对象。

## 服务构造：Binder.mObject先保存Holder，不是内核handle

以 Clipboard 为例：ClipboardService.ClipboardImpl 继承 IClipboard.Stub，后者又继承 Java Binder——这是一份 system_server 里的 Java 服务对象，不是三个独立进程，也不是三个要依次调用的业务对象。

本版Binder构造调用getNativeBBinderHolder，而不是旧教程中的native init。原文两行：

```java
        mObject = getNativeBBinderHolder();
        NoImagePreloadHolder.sRegistry.registerNativeAllocation(this, mObject);
```

Java Binder.mObject 保存的是 C++ JavaBBinderHolder 的地址。这个 long 是本进程的 native 地址，不是 driver handle，不是 node 编号，也不是能交给远端解引用的 Java 地址。构造出 holder，不等于已经创建了 JavaBBinder，更不等于内核已登记服务 node。

## 导出时建立JavaBBinder：native端仍回指同一Java对象

第一次需要把 Java Binder 转成 native sp<IBinder>（例如 Parcel.writeStrongBinder 时），Parcel JNI 会调用 ibinderForJavaObject：取出 mObject 里的 Holder，再由 JavaBBinderHolder::get 创建或复用 JavaBBinder。

JavaBBinder 继承 native BBinder；它的 mObject 是原 Java Binder 的 JNI GlobalRef，Holder 里的 mBinder 是 wp<JavaBBinder>。所以**两边同名的 mObject 类型并不一样**：Java 端存的是 Holder 指针，JavaBBinder 端存的是 Java 对象的全局引用。

接着 native Parcel 把本地 Binder 记录 flatten 进去；真正送到 driver、处理这条对象记录时，才会查找或创建拥有者 node，并给接收连接建立 ref/handle。Java 对象始终留在服务进程，内核只管定位信息、引用与路由，不执行 Java 方法。

## 收到引用：BpBinder与BinderProxy都是当前接收进程的对象

服务引用被翻译到 client 之后，native 的 unflattenBinder 根据当前连接的 handle 构造或复用 BpBinder。javaObjectForIBinder 再把 native IBinder 带回 Java：

- 如果它是JavaBBinder，直接返回其保存的原Java Binder。
- 对其他native IBinder，创建/复用Java BinderProxy；**包括本地native BBinder**，不只远程BpBinder。

对应原文：

```cpp
    if (val->checkSubclass(&gBinderOffsets)) {
        // It's a JavaBBinder created by ibinderForJavaObject. Already has Java object.
        jobject object = static_cast<JavaBBinder*>(val.get())->object();
        LOG_DEATH_FREEZE("objectForBinder %p: it's our own %p!\n", val.get(), object);
        return object;
    }
```

BinderProxy.mNativeData 是本进程 BinderProxyNativeData 的地址；native data 里的 mObject 是 sp<IBinder>。普通远程目标指向 BpBinder，它的 handle 是当前 client 连接内的编号；这两处地址和 handle 都不是远端 Java 对象的地址。

最后，AIDL Stub.asInterface 可能直接返回本地实现，也可能新建一个有协议的 Proxy 持有该 BinderProxy。对象转换和接口转换要分开看：先有通用的 Binder 引用，再有业务接口的视角。

::: {.diagram caption="普通Java远程业务：各端Java/JNI/native都在本进程，只有驱动中间跨进程"}
```mermaid
flowchart TB
    subgraph CLIENT["调用进程：app"]
        J["业务Manager / AIDL接口Proxy"] -->|"mRemote"| JP["Java BinderProxy"]
        JP -.->|"mNativeData本地地址"| ND["BinderProxyNativeData<br/>mObject = sp IBinder"]
        ND --> BP["native BpBinder<br/>当前连接handle h"]
        BP --> IT["本线程IPCThreadState<br/>共用进程ProcessState fd/arena"]
    end
    subgraph KERNEL["Binder驱动"]
        REF["调用连接binder_ref<br/>desc = h"] --> NODE["目标binder_node<br/>拥有者ptr/cookie定位信息"]
    end
    subgraph SERVER["服务进程：例如system_server"]
        ST["接收线程IPCThreadState"] --> NB["JavaBBinder<br/>native BBinder / IBinder"]
        NB -.->|"mObject JNI GlobalRef"| JS["同一个Java服务对象<br/>ClipboardImpl extends Stub/Binder"]
        JS -.->|"Binder.mObject地址"| H["JavaBBinderHolder"]
        H -.->|"mBinder弱缓存"| NB
    end
    IT -->|"普通远程事务"| REF
    NODE -->|"派发到拥有者"| ST
    NB -->|"JNI execTransact / Stub解码"| JS
```
:::

图中这些实体和边各有分工：mNativeData/GlobalRef/Holder 是**进程内的对象桥**；handle/ref/node 是**驱动的路由引用**；execTransact/onTransact 是**调用的派发**。不能拿其中某一个整数或指针替代整个架构。

# 主线三：服务发现与一次业务调用怎么串起来

## 先看ServiceManager的特殊本地native包装

本版 ServiceManager.getIServiceManager 先取得 BinderInternal.getContextObject 根引用的 Java 包装，再构造 ServiceManagerProxy。不过它的 mRemote 主要保留 asBinder 兼容视角，实际方法都委托给 mServiceManager。

getNativeServiceManager JNI 经 IServiceManagerFFI 的特定入口，取本进程的 BackendUnifiedServiceManager。它继承 native BnServiceManager/BBinder；javaObjectForIBinder 把这个**本地 native 对象**包装成 Java BinderProxy，再经 IServiceManager.Stub.asInterface 变成有协议的 Java Proxy。

所以这一段 Java IServiceManager.Proxy → BinderProxy.transactNative → 本地 BBinder/BnServiceManager → BackendUnifiedServiceManager，全程在当前进程、当前线程执行：不进 driver，也不切到 servicemanager。只有 backend 缓存未命中时，才经 mTheRealServiceManager 的真实远端 proxy 去访问目录。

native 的 defaultServiceManager 返回 CppBackendShim，它同样委托同一个 backend；不是 CppBackendShim 自己创建根目录。真实的 handle 0 根引用，由 backend 初始化中的 ProcessState.getContextObject 引导取得。

::: {.diagram caption="现代ServiceManager发现链：Java到本地native包装与真正目录IPC分别画"}
```mermaid
flowchart LR
    subgraph CLIENT["调用进程"]
        J["Java ServiceManagerProxy"] --> P["Java IServiceManager.Proxy"]
        P --> JP["Java BinderProxy"]
        JP --> B["本地native BackendUnifiedServiceManager<br/>BnServiceManager / BBinder"]
        N["native defaultServiceManager<br/>CppBackendShim"] --> B
        B --> C["native缓存"]
        B --> R["mTheRealServiceManager<br/>native Proxy / BpBinder(handle0)"]
        J -.-> COMP["mRemote：handle0包装<br/>asBinder兼容，不是全部方法主路"]
    end
    R -->|"必要时真正跨进程"| K["Binder驱动 / 当前设备context根"]
    K --> S["servicemanager daemon<br/>Looper polling → 目录对象"]
```
:::

**BinderProxy 不等于一定远程**——眼前这个实际 client 包装就是反例。图中的 backend 也不能画到 servicemanager daemon 的框里。服务发现还可能命中 Java/native 缓存；拿到业务引用之后就直接调用业务目标，不再经名字目录中转。

## 普通业务调用：以Clipboard的Java调用为例

ClipboardManager 持有 Java IClipboard.Proxy，Proxy 又持有 BinderProxy。调 getPrimaryClip 时，AIDL 代理按协议写好 interface token、包名/attribution、用户/device 等字段和 code；BinderProxy 本身并不认识这些业务字段。

同一个调用线程接着进入 BinderProxy.transact/transactNative；JNI 从 Parcel.mNativePtr 取出 native Parcel*，从 BinderProxy.mNativeData 取出 native data，然后对它的 sp<IBinder> 执行 transact。只有远端 kernel-Binder 目标才会走 BpBinder → IPCThreadState → BINDER_WRITE_READ；如果 native 对象是本地 BBinder，或者接口已本地匹配，路径会直接短路。

## 命令流与数据流在驱动派发处会合

IPCThreadState 在 mOut 里写 BC_TRANSACTION 和 binder_transaction_data 描述，描述里有目标 handle、code/flags、发送端数据和对象表的地址；**它不是把整个业务 Parcel 塞进命令流**。

驱动按 ref 找到 node 和目标连接，在目标的 binder_alloc 里分配 buffer，复制 payload、翻译对象/FD，然后排进接收线程/进程的待办。BR_TRANSACTION 返回的描述指向接收者的 arena，而 cookie/ptr 定位的是拥有者自己的 native 对象。

服务线程用 Parcel::ipcSetDataReference 暂时挂接 arena 数据，恢复 caller 身份，取得目标 BBinder 并调用 doTransactBinder。到这里，初始化时的 fd、mmap、线程状态和对象桥才真正一起参与了一次业务调用。驱动不按 Java 方法名分发，更不能直接解引用调用者随手传来的远端对象地址。

## 服务线程回到JVM：不是自动转主线程

BBinder::transact 进入 JavaBBinder::onTransact，JNI 用 CallBooleanMethod 回调 Binder.execTransact/execTransactInternal。Parcel.obtain(long) 给 native 的 request/reply 对象建 Java 包装，但不拥有 native Parcel——不是凭空复制出一份独立的 Java 容器。

还是以 Clipboard 为例：虚调用进入 ClipboardImpl.onTransact，再由 super 交给生成的 IClipboard.Stub.onTransact，Stub 按 code 解出业务字段，调用同一个 ClipboardImpl.getPrimaryClip。其他 Java 服务可以有不同 override，但 AIDL 解码和业务实现同样不是 driver 认识的东西。

接收线程能回到 JVM，靠的是 Runtime 的线程挂接环境；它通常是实际的 Binder 接收线程，而不是 app 主线程。实现如果再 post 到 Handler，才会多出一层业务调度边界。同步重入场景又可能定向回原等待线程，见后文。

## reply怎么回到Java调用者

Stub/服务把结果或同步异常头写好，native 的 sendReply 经 BC_REPLY 沿原事务链回去；client 收到 BR_REPLY，把载荷挂接到 native reply Parcel。JNI 返回后，AIDL Proxy 先 readException，再按返回类型构造 ClipData 这样的 Java 结果。

错误要分两类：native/driver 的事务状态错误由 JNI 的错误映射处理；服务写进 reply 的业务异常由 Parcel.readException 读取。oneway 没有这份业务 reply。包装 native Parcel 不需要再复制整个载荷，但字段反序列化仍会创建结果对象；不能因此说所有路径都无分配、无复制。

::: {.diagram caption="一次普通Java同步业务：接口编码、JNI传输、服务解码与reply各有负责者"}
```mermaid
sequenceDiagram
    participant J as client Manager / AIDL Proxy
    participant C as client BinderProxy / JNI / libbinder
    participant K as Binder driver
    participant N as server IPCThreadState / JavaBBinder
    participant S as server Binder / AIDL Stub / 实现
    J->>J: 按业务协议写token、code、参数
    J->>C: BinderProxy.transactNative
    C->>K: BpBinder / IPCThreadState<br/>BC_TRANSACTION + 描述
    K->>K: ref定位node / 分配目标arena<br/>复制载荷、翻译引用
    K->>N: BR_TRANSACTION + arena地址/对象定位
    N->>S: BBinder → JavaBBinder JNI<br/>execTransact / Stub.onTransact
    S->>S: 解码并调用实现，写结果/异常头
    S-->>N: native reply Parcel
    N->>K: sendReply / BC_REPLY
    K-->>C: BR_REPLY，client关联reply载荷
    C-->>J: JNI返回
    J->>J: readException / 返回类型解码
    Note over J,S: 两端Java/JNI/native各在本进程<br/>不自动转UI线程，不由目录中转业务
```
:::

纯 native 服务只是把最后的 JavaBBinder/JVM 部分换成 BnInterface/BBinder 的 native 实现；协议仍要匹配，不是把 Java 方法地址发给 C++。本地 Java 接口、native 本地 BBinder、远端 BpBinder 是三条不同路径，不能只因看到 transact 就断定发生了 driver IPC。

# 第一性原理拆解：地址空间、引用和事务

## 一句话定义与痛点

> Binder 以受内核管理的对象引用定位目标，通过事务传递参数和结果，由接收进程的线程完成调用；它不是共享远程对象。

进程不能直接调用另一个进程的函数地址，也不能交出自己的 Java 指针供对方使用。只用 socket，需要另行设计寻址、编码、回复关联、回调、身份和失效检测；共享内存能搬数据，却不独自说明“调用谁、由谁执行、何时完成”。Binder 将控制面问题组织成引用和事务，但**不替业务设计锁、背压或重连协议**。

## 五个基本事实

1. **地址只在自己进程中有效**：跨进程传值要编码，传对象要换成可验证的引用。
2. **找到名字不等于每次查名字**：首次发现需要目录，得到引用后直接发请求。
3. **到达不等于完成**：等待结果、只投递通知、获得业务确认是不同语义。
4. **资源有限**：线程、接收缓冲和业务队列都可能用完，异步不创造无限资源。
5. **远端会消失**：本地仍有引用不证明远端存活，新连接不能复活旧对象。

## 从零重建

先建可发现的根目录，返回目标凭证；为各进程建立凭证到对象的映射，避免伪造对方地址。再打包操作编号、参数及对象/FD 引用，由内核翻译并安排接收者。同步请求保存“谁等谁”的事务关联，reply 回正确线程；通知不等业务 reply，但仍要释放接收资源。最后补引用寿命、死亡观察及业务恢复状态机。这说明：**线程和失效恢复不是 IPC 完成后才加的优化**。

# 费曼讲解：拿到窗口凭证，不等于立即办完

查询台相当于 ServiceManager，窗口凭证相当于 Binder 引用，申请材料相当于 Parcel，办事员相当于接收线程。拿到凭证后直接找窗口，不必每交一页材料都回查询台。

“同步办理”是等结果；“oneway 通知”是提交后不等业务结果，不是材料瞬移。柜台可能忙、材料区可能满，提交也会耗时或失败。同一个窗口按序接通知，不等于整个大厅只有一个办事员；窗口转交后台工人后，后台完成顺序另算。

::: {.callout .warn}
**类比局限：** Binder 的等待者也能执行回调。服务办理时反过来同步询问调用者，原等待线程可能立即处理询问，再继续等原结果。“调用还没返回”不意味着对象状态不会再次被访问；凭证也不是免检许可，入口仍要授权。
:::

技术上可理解为“对象化 RPC + 可回传引用 + 内核调度”，而非远程 `Handler.post`。难点是分开三层：**异步**说明等不等 reply，**并发**说明谁可同时执行，**完成**说明工作是否真正结束/持久化。本地接口优化还会将 RPC 变成普通方法调用，连线程和参数复制方式都变了。

# 架构设计：目录、能力、事务与执行者

## 组成与职责

| 组件 / 数据结构 | 真实定位与职责 | 不要混淆 |
|---|---|---|
| Java 服务发现 | `ServiceManager.getService`、`ServiceManagerProxy.checkService2` | 隐藏平台 API，不是普通 SDK 服务发现入口 |
| native client 包装 | `CppBackendShim::checkService`、`BackendUnifiedServiceManager::checkService2` | 包装/缓存不是远端目录进程 |
| 目录与根对象 | `ServiceManager::addService`、`ProcessState::getContextObject` | 服务名用于发现；handle 0 是当前 Binder 域的根引用 |
| 接口与传输对象 | `BpInterface` / `BnInterface`、`BpBinder` / `BBinder` | Bp/Bn 是接口角色，后者负责通用事务传输/派发 |
| Parcel 与线程状态 | `Parcel::flattenBinder`、`IPCThreadState::transact` | 除字节还有对象偏移和资源引用 |
| 进程接收入口 | `ProcessState::startThreadPool`、`IPCThreadState::executeCommand` | 池通常进程共享，不是某服务对象独占 |
| 驱动对象与引用 | `binder_node`、`binder_ref`、`binder_ref_data.desc` | node 对应拥有者对象，ref 属引用进程，handle 是本地编号 |
| 驱动事务与内存 | `binder_transaction()`、`binder_alloc_new_buf()` | 是 C 自由函数，不虚构 BinderDriver 类 |

::: {.diagram caption="结构关系：目录只负责发现，持有引用后直接调用目标"}
```mermaid
flowchart LR
  C["接口 Proxy / BpInterface<br/>调用进程"] --> P["BinderProxy / BpBinder<br/>当前进程 handle"]
  C -. "首次发现 / 重建" .-> U["client 服务管理包装<br/>Java / native + 缓存"]
  U --> M["ServiceManager<br/>服务名 → Binder 引用"]
  M -. "返回目标引用" .-> C
  P --> D["驱动<br/>ref(handle) → node"]
  D --> T["接收线程<br/>IPCThreadState.executeCommand"]
  T --> B["BBinder / JavaBBinder<br/>Bn / Stub → 业务实现"]
  L["本地接口匹配"] -. "当前线程直接调用" .-> B
```
:::

## handle、node、ref 与 capability

`Parcel::flattenBinder` 对本地对象写对象信息，对远端对象写 handle。驱动 `binder_translate_binder()` 将拥有者对象映射为接收进程的 ref；`binder_translate_handle()` 将已有 ref 翻译到接收进程，若接收者正是对象拥有者则还原本地表示。`Parcel::unflattenBinder` 恢复对象，或用 `ProcessState::getStrongProxyForHandle` 获取代理。

两个进程中同为 7 的 handle 不必指向同一 node；同一 node 在不同进程也不必使用相同 handle。**handle 不是全局 ID，传普通整数不等于传 Binder。** 引用有 capability-like 意义：给予可验证、可转交的目标访问能力，但不授权全部业务方法。CallerUID、ProcessUID、清身份及 SELinux 详见 [权限与身份架构](android-permission-security-architecture.html#binder的caller视角)，这里不重写安全模型。

## 关键设计取舍

| 决策 | 替代 | 收益 | 代价 / 边界 |
|---|---|---|---|
| 引用寻址 | 每次查目录 | 目录不转发业务流量，可传回调 | 服务替换后旧代理不自动换目标 |
| 同步事务与嵌套调度 | 全消息化 | 支持返回值和同步回调 | 占调用线程，等待中可重入 |
| 同 node oneway 门闩 | 通知任意并行 | 普通路径不重叠派发同对象异步事务 | 队头阻塞，不保证后台任务完成顺序 |
| 进程共享池 | 每对象一线程 | 降线程成本、按负载增派 | 慢服务可占共享资源 |
| 本地接口直调 | 同进程强制编码 | 免 IPC/复制 | 线程、同步、参数别名语义改变 |

# 实现流程：注册发现、同步事务与异步放行

## 流程一：发布并发现目标引用

::: {.diagram caption="注册与发现：Android 16 的 client 包装不能省略成旧版固定链"}
```mermaid
sequenceDiagram
  participant S as 服务拥有者
  participant W as client 服务管理包装
  participant D as Binder 驱动
  participant M as ServiceManager
  participant C as 使用者
  S->>W: addService(name, binder)
  W->>D: 根对象注册事务<br/>翻译 binder → ref
  D->>M: ServiceManager.addService
  M->>M: 检查、登记与死亡观察
  M-->>S: 注册结果
  C->>W: getService / checkService2<br/>考虑 client 缓存
  W->>M: 未命中时经驱动查真实目录
  M-->>C: 经驱动返回目标引用<br/>翻译为 C 的 handle / proxy
  Note over C,S: 后续业务直接调用 S，不经 M 中转
```
:::

| 步骤 | 真实符号 | 实际动作 |
|---|---|---|
| R1 发布 | `ClipboardService.onStart` → `SystemService.publishBinderService` → `ServiceManager.addService` | 实现留在服务进程，交给目录的是引用 |
| R2 Java 包装 | `ServiceManager.getIServiceManager`、`ServiceManagerProxy.getNativeServiceManager` | JNI 暴露 client 的 native `BackendUnifiedServiceManager`，并非所有 Java 查找都直接发 handle 0 事务 |
| R3 native 根 | `defaultServiceManager()`、`getBackendUnifiedServiceManager()`、`ProcessState::getContextObject` | native API 经 `CppBackendShim`；内核真实目录来自 handle 0 |
| R4 登记 | `BackendUnifiedServiceManager::addService` → `ServiceManager::addService` | 转交真实目录，检查并保存 `mNameToService`，观察远端 Binder 死亡 |
| R5 Java 查询 | `ServiceManager.rawGetService` → `ServiceManagerProxy.getService2` → `checkService2` | 本版本 Java getService2 转为 checkService2，提取服务元数据中的引用 |
| R6 目录查询 | `BackendUnifiedServiceManager::checkService2` → `ServiceManager::checkService2` → `tryGetService` / `tryGetBinder` | 缓存或名称表取引用并检查 find；accessor 分支另行处理 |
| R7 引用抵达 | `binder_translate_handle()`、`Parcel::unflattenBinder`、`ProcessState::getStrongProxyForHandle` | 翻译到调用者，构造/复用代理 |

R5 原文（`frameworks/base/core/java/android/os/ServiceManagerNative.java`）。

```java
    public Service getService2(String name) throws RemoteException {
        // Same as checkService (old versions of servicemanager had both methods).
        return checkService2(name);
    }
```

查找 API **不全是无限等待**：Java 的 getService 可以直接返回缓存；native 的 `CppBackendShim::getService` 有 check/retry 路径；`waitForService` 则是另一种契约。不能套用旧版“getService 固定等启动”的链路。失败也不只有“进程未启动”一种来源——find 授权、隔离限制、尚未登记都可能。

## 流程二：同步调用、服务派发与 reply

::: {.diagram caption="同步事务：等待 reply 的线程也能执行嵌套同步回调"}
```mermaid
sequenceDiagram
  participant C as 调用线程 / Proxy
  participant I as 调用方 IPCThreadState
  participant D as Binder 驱动
  participant T as 接收线程
  participant S as BBinder / Java Stub
  C->>I: Parcel → transact(handle, code)
  I->>D: BC_TRANSACTION<br/>talkWithDriver / BINDER_WRITE_READ
  D->>D: binder_transaction<br/>关联同步事务并调度
  D->>T: BR_TRANSACTION
  T->>S: executeCommand → doTransactBinder<br/>BBinder.transact → onTransact
  opt 当前链路发起同步回调
    S->>D: 新同步事务
    D->>I: 沿 transaction_stack<br/>可路由回原等待线程
    I->>C: waitForResponse 执行入站命令
    C-->>S: 回调 reply
  end
  S-->>T: 结果 / 可编码异常
  T->>D: sendReply / BC_REPLY
  D-->>I: BR_REPLY → 原调用线程
  I-->>C: 解码，原 transact 返回
```
:::

| 步骤 | 方法 / 调用点 | 做了什么 |
|---|---|---|
| S1 编码 | `GenerateProxyMethod()`；`BpMemoryHeap::assertReallyMapped` | Java 生成 Parcel/transact/readException；真实 native proxy 写 token 后发 HEAP_ID |
| S2 进入 native | `BinderProxy.transact` / `transactNative` → `android_os_BinderProxy_transact()` → `BpBinder::transact` | JNI 取 Parcel/Binder，内核远程目标进入线程级状态 |
| S3 写读 | `IPCThreadState::transact` → `writeTransactionData` → `waitForResponse` → `talkWithDriver` | 传事务描述和对象偏移；同步即使没有 reply 容器也仍等待回复 |
| S4 驱动 | `binder_ioctl_write_read()` → `binder_thread_write()` → `binder_transaction()` / `binder_proc_transaction()` | 实际 UAPI 入口，翻译引用、分配接收空间、排队唤醒 |
| S5 接收 | `IPCThreadState::joinThreadPool` → `getAndExecuteCommand` → `executeCommand` → `doTransactBinder` | BR_TRANSACTION 恢复目标并调用 BBinder；polling 入口复用命令派发 |
| S6 业务 | `BBinder::transact` → `JavaBBinder::onTransact` → `Binder.execTransact` / `execTransactInternal` → `onTransact` | 回 JVM 后 Stub 派发；native 示例直接到 `BnMemoryHeap::onTransact` |
| S7 回复 | `IPCThreadState::sendReply` → `binder_transaction()` → `IPCThreadState::waitForResponse` | BC_REPLY 按事务栈回原线程，BR_REPLY 挂接回复 Parcel，再解码 |

S3 原文（`frameworks/native/libs/binder/IPCThreadState.cpp`）。

```cpp
#if defined(BINDER_WITH_KERNEL_IPC)
        if (ioctl(mProcess->mDriverFD, BINDER_WRITE_READ, &bwr) >= 0)
            err = NO_ERROR;
        else
            err = -errno;
#else
        err = INVALID_OPERATION;
#endif
```

真实符号是 `talkWithDriver`，不能造出 `IPCThreadState::writeRead`。`binder_write_read` 交换的是命令流，事务描述再指出参数和对象表的位置。请求占服务端接收 arena，回复也占调用端接收空间，不是无限大小的“指针零拷贝”。

**传输成功不等于业务成功。** `Binder.execTransactInternal` 可以把同步异常写进 `reply.writeException`，生成的 Proxy 用 `readException` 读出；但并非所有异常都能原样传回，oneway 更没有业务回复。已有 AIDL 文档曾把 JNI 未捕获异常的日志推广成“服务端异常一律不跨进程”，应按上面的实际分支校准。

## 流程三：oneway 提交、同 node 排队和放行

::: {.diagram caption="oneway 普通路径：同 node 放行边界是事务 buffer 释放"}
```mermaid
sequenceDiagram
  participant C as 调用线程
  participant D as Binder 驱动
  participant N as node / async_todo
  participant T as 接收线程
  participant Q as 业务队列
  C->>D: A：TF_ONE_WAY
  D->>N: 置 has_async_transaction<br/>A 可派发
  D-->>C: 提交完成，不是业务确认
  C->>D: B：同 node oneway
  D->>N: B 排入 async_todo 尾部
  D->>T: BR_TRANSACTION：A
  T->>Q: 可选 post / enqueue
  T->>T: onTransact 返回<br/>释放 native 入站 Parcel
  T->>D: BC_FREE_BUFFER
  D->>N: binder_free_buf 取队头 B
  D->>T: B 可派发，不固定同一线程
  Note over T,Q: A 的后台工作可能仍未完成
```
:::

| 步骤 | 真实符号 | 保证 / 边界 |
|---|---|---|
| O1 不等业务 reply | `IPCThreadState::transact`、`waitForResponse` | oneway 等 `waitForResponse(nullptr, nullptr)`，普通完成命令结束等待 |
| O2 门闩 | `binder_proc_transaction()` | 已有异步事务则置 pending_async，后续放该 node 的 async_todo |
| O3 普通 FIFO | `binder_enqueue_work_ilocked()`、`binder_dequeue_work_head_ilocked()` | 尾部入队、头部出队；跨客户端墙钟不决定谁先入队 |
| O4 推进 | `IPCThreadState::freeBuffer` → `binder_thread_write()` → `binder_free_buf()` | BC_FREE_BUFFER 释放当前 buffer，下一条转进程待办；空队列才清门闩 |

O2 原文（`drivers/android/binder.c`）。

```c
	if (oneway) {
		BUG_ON(thread);
		if (node->has_async_transaction)
			pending_async = true;
		else
			node->has_async_transaction = true;
	}
```

**串行条件是：远程、同 node、普通异步路径，接收方正常持有入站 buffer 直到派发返回，然后释放并刷出命令。**不同对象可以并行；同一对象的同步请求不受这个异步门闩统一串行；各条 oneway 也不固定落在同一条池线程。同一发送线程连续提交通常保序，多线程/多进程之间的相对顺序则取决于驱动实际入队的先后。

入口转交给 Handler/Executor 之后，Binder 就不保证后台完成顺序了。Java 回收 Parcel 包装、native 入站 Parcel 最终归还驱动空间，这也是两个不同的层次。此外已核驱动还有冻结 + `TF_UPDATE_TXN` 替换和厂商 hook，上图并不代表所有扩展路径都无条件 FIFO。

::: {.callout .danger}
**oneway 只取消业务 reply 等待，不取消竞争。** 编码、ioctl、引用/FD 翻译、分配、调度仍耗资源；提交可能耗时或失败，接收可能积压。返回不证明执行/持久化，也不保证永不丢失。需要确认就定义 requestId 与业务确认/查询协议。
:::

# 生命周期、线程与性能

## 本地接口是另一条执行路径

Java 的 `Binder.attachInterface` / `queryLocalInterface` 与生成器的 `StubClass::MakeAsInterface` 配合：descriptor 和类型匹配时，asInterface 返回的是本地实现；native 的接口宏也一样先查本地。这时方法在**当前调用线程**执行，不经 Parcel、不经驱动；声明 oneway 也不会让本地方法变异步。参数还可能直接共享对象引用，不再有序列化隔离。

直接对本地 `Binder.transact` / `BBinder::transact` 调用也在当前线程执行 onTransact，不自动入池。必须测试同进程与跨进程两种部署，不能以“使用 AIDL”证明发生了 IPC。

## 线程池启动、大小与饱和

| 问题 | 已核符号与行为 | 工程含义 |
|---|---|---|
| 开始接收 | `AppRuntime::onZygoteInit` → `ProcessState::startThreadPool` | 普通 Java 进程不由每个 Service 再建池；native 自行准备入口 |
| 默认 15 | `DEFAULT_MAX_BINDER_THREADS`；`setThreadPoolMaxThreadCount` 下发 BINDER_SET_MAX_THREADS | 驱动请求增派配置，不是进程总共恰好 15 条 |
| 额外参与者 | startThreadPool 主动起初始线程；`IPCThreadState::joinThreadPool` 加入当前线程 | 初始、驱动增派、显式加入分开计算，参看 `getThreadPoolMaxTotalThreadCount` |
| 按需增派 | `binder_thread_read()` 发 BR_SPAWN_LOOPER，`executeCommand` 调 `ProcessState::spawnPooledThread` | 普通条件含等待者、请求数和上限，不是每次调用起线程 |
| 配置时机 | `ProcessState::setThreadPoolMaxThreadCount` 禁止启动后下调 | 启动前定配置；普通 SDK 无公开进程池调优 API |
| 配 0 的特例 | `BinderCallback::setupTo` / `handleEvent` 使用 setupPolling / handlePolledCommands | ServiceManager 用 Looper polling，且限制自身发起同步调用；不代表所有 max=0 服务都可这样工作 |

碰到饱和，先问线程到底在做什么：CPU、I/O、等锁，还是同步等下游。无关联的请求可能排队，而当前事务链的回调仍可能定向给等待线程；这不保证任意满池请求都能执行。单 node 的 oneway 门闩也不能靠加池线程突破。慢工作可以迁到**有容量/拒绝策略**的业务队列，避免只是把 Binder 堵塞换成 Executor 的无界内存积压。

## 嵌套同步回调、重入与锁顺序

`binder_transaction()` 在非 oneway 且存在事务栈时，会沿 `from_parent` 找到目标进程的原调用线程，满足条件就能定向回调。`IPCThreadState::waitForResponse` 不只接受 reply，它的 default 分支还会执行其他命令。原文（`frameworks/native/libs/binder/IPCThreadState.cpp`）：

```cpp
        default:
            err = executeCommand(cmd);
            if (err != NO_ERROR) goto finish;
            break;
```

三类风险：一是不可重入锁跨同步 IPC——回调回到同一条线程再取锁，就自锁了；二是 Java monitor 虽可重入，回调仍可能观察到未提交的中间状态；三是回调换了线程，或者 A 持 LA 调 B、B 持 LB 调 A，可能跨进程成环。嵌套路由既不替业务证明锁安全，也不保证所有回调都回原线程。

**首选规则是：业务锁内不做外部 IPC。**锁内先取快照/generation，解锁后再调用，回锁核对代次再提交；callback 列表也要先复制、再出锁执行。确实需要多锁时，定义一致的加锁顺序，不能跟着调用方向临时反转。改 oneway 只是移除了等 reply 这条边，本地直调、抢锁和满队列仍可能停滞。

## 死亡通知与重连状态机

| 阶段 | 真实符号 | 已核行为 |
|---|---|---|
| 注册观察 | `BinderProxy.linkToDeath`、`BpBinder::linkToDeath`、`IPCThreadState::requestDeathNotification` | 目标已死可注册失败；native 无接收线程会警告 |
| 内核死亡 | `binder_deferred_release()`、`binder_node_release()`、`binder_thread_read()` | 对注册观察的 ref 排死亡工作，返回 BR_DEAD_BINDER |
| 通知用户态 | `IPCThreadState::executeCommand` → `BpBinder::sendObituary` | 标代理死亡，内部锁外通知 recipients，发送 BC_DEAD_BINDER_DONE |
| 清理使用者 | `ServiceManager::binderDied`、`RemoteCallbackList.Interface.binderDied` | 删除旧目录/死回调，不自动重建会话 |
| SDK 桥接 | `LoadedApk.ServiceDispatcher.doDeath` / `doConnected` → `ServiceConnection` | 核当前实例并派发；disconnect 与 binding died 不同 |

`BpBinder::transact` 的原注释写着：`Once a binder has died, it will never come back to life.`——同名服务重启了，也要重新获得引用。死亡事件、调用失败和连接回调可能互相竞争：统一按“当前 generation 失效”处理，忽略旧代次的迟到事件。死亡回调由处理 Binder 命令的线程执行，不能默认是 UI 线程；回调里只做轻量的失效/投递，不要持业务锁同步重连。

建议的状态机是：**连接 → 注册观察 → 可用 → 失效归一化 → 单飞/退避重连 → 新 Binder 注册观察 → 恢复回调与会话**。注意这是业务侧的设计，不是 Binder 自动完成的链。`isBinderAlive` / `pingBinder` 消除不了“下一次调用前死亡”的竞态；没收到 reply 也不能证明服务没执行，非幂等重试必须靠 requestId/确认协议，避免重复提交。

## 引用、FD 与 Parcel 尺寸

强/弱引用和驱动 ref 管理的是对象寿命，不保证宿主进程永不被杀。代理、缓存、回调、死亡观察和 pending 表都可能延长资源寿命；停止使用时要解除观察/注册并丢掉引用。Java 本地的 `Binder.linkToDeath` 是 no-op，观察不了同进程对象的销毁；RemoteCallbackList 的死亡清理不取消业务任务、也不自动重注册。

FD 传递不是复制一个整数那么简单。`binder_translate_fd()` 会检查接收能力、源 FD 和转交权限，`binder_apply_fd_fixups()` 在目标端分配并 fd_install；两端的编号可以不同。`Parcel::closeFileDescriptors` 接管内核收到的 FD；真实的 `BpMemoryHeap::assertReallyMapped` 要在回复 Parcel 之外继续使用 FD 时先 dup。SDK 按 `ParcelFileDescriptor`/Parcelable 的所有权契约关闭，不能缓存短寿命 Parcel 借来的 FD。

| 成本 / 失败面 | 已核依据 | 重点 |
|---|---|---|
| 进程级接收 arena | ProcessState 的 BINDER_VM_SIZE 约 1 MiB 减两页；`binder_alloc_new_buf()` | 不是每事务独占完整 1 MiB，也非所有后端/设备固定承诺 |
| 不只 dataSize | `sanitized_size()` 对 data、offsets、extra buffers 对齐并查溢出 | 对象表、附加空间、并发在途与碎片影响分配 |
| 异步另有预算 | `binder_alloc_new_buf_locked()` 查 free_async_space / 合适空闲块 | 小 oneway 积压也可耗尽资源 |
| FAILED_TRANSACTION 非单因 | `binder_transaction()` 分配/翻译失败，`waitForResponse` 的 BR_FAILED_REPLY / BR_FROZEN_REPLY | 空间、格式、FD、进程状态都要查 |
| Java 名称有启发式 | `signalExceptionForError()` 根据 parcelSize > 200*1024 等选异常 | 200 KiB 不是驱动硬上限；小 Parcel 的 DeadObjectException 不独自证明死亡 |

大数据优先走“小控制事务 + FD/共享内存/流”，另外定义好容量、所有权和同步。拆成大量 oneway 反而可能造成长期积压。[推断] 同 node 普通串行入口的吞吐受平均入口占用时间限制；进程吞吐又受线程、锁/I/O 限制。统计时应看排队、入口、下游等待、payload 和 pending，而不只看业务 CPU 时间。

# 应用与适用场景：平台 API 与 SDK 分开

## API 速查

| API / 符号 | 用途 | 边界 |
|---|---|---|
| `IBinder.transact`、`Parcel.obtain` / `recycle` | 事务与编码 | SDK 可用但必须已有协议；通常用生成接口，不猜系统 code |
| `IBinder.FLAG_ONEWAY` | 不要求业务 reply | 本地调用不能据此推断切线程 |
| `IBinder.linkToDeath` / `unlinkToDeath` | 观察/解除远端死亡 | 处理注册、发布和调用竞态，不假定回调线程 |
| `Context.bindService` / `unbindService`、`ServiceConnection` | SDK 组件连接 | 非系统服务目录，明确组件/权限并释放绑定 |
| `RemoteCallbackList.register` / `unregister` / `kill` | 回调与死亡清理 | 检查返回与生命周期；新冻结策略不展开 |
| `ServiceManager.getService` / `addService` | 系统服务发现/注册 | 隐藏平台 API，应用用 Context manager 或绑定 |
| `defaultServiceManager()`、`ProcessState::startThreadPool` / `setThreadPoolMaxThreadCount` | native 服务与接收配置 | 平台 libbinder，不是普通 NDK 公共 API |

## 示例一：平台 native 最小接收入口

完整最小 main，使用 BBinder 内置事务，不伪造业务 AIDL。仅适用于**平台构建环境**，服务名仍须策略/启动配置；不是普通 APK/NDK 示例，本次未编译运行。

```cpp
#include <binder/Binder.h>
#include <binder/IPCThreadState.h>
#include <binder/IServiceManager.h>
#include <binder/ProcessState.h>
#include <utils/String16.h>
using namespace android;
int main() {
    auto ps = ProcessState::self();
    if (ps->setThreadPoolMaxThreadCount(4) != OK) return 1;
    ps->startThreadPool(); // 先准备接收入口
    auto endpoint = sp<BBinder>::make();
    auto sm = defaultServiceManager();
    if (sm->addService(String16("com.example.binder.ping"), endpoint) != OK)
        return 2;
    IPCThreadState::self()->joinThreadPool();
    return 0;
}
```

4 是驱动的增派配置，初始线程和 main 显式加入另计，不代表总共四条。实际业务要采用生成的 Bn、入口授权和耗时预算；线程数由测量决定，不要照抄常数。

## 示例二：普通 SDK 绑定与失效生命周期

已有工程常规导入 `android.content.*`、`android.os.IBinder`，Intent 明确目标组件。辅助类只管理连接，不调用隐藏 API。默认 start/stop 与连接回调同在主线程，工作线程可取 endpoint 快照。

```java
final class BoundEndpoint implements ServiceConnection {
    private final Context context;
    private final Intent intent;
    volatile IBinder endpoint;
    private boolean releaseNeeded;
    BoundEndpoint(Context c, Intent i) { context = c.getApplicationContext(); intent = i; }
    void start() {
        if (releaseNeeded) return;
        releaseNeeded = true;
        try {
            if (!context.bindService(intent, this, Context.BIND_AUTO_CREATE)) stop();
        } catch (SecurityException denied) { stop(); throw denied; }
    }
    void stop() {
        if (!releaseNeeded) return;
        releaseNeeded = false; endpoint = null;
        try { context.unbindService(this); }
        catch (IllegalArgumentException alreadyReleased) { }
    }
    public void onServiceConnected(ComponentName n, IBinder b) { endpoint = b; }
    public void onServiceDisconnected(ComponentName n) { endpoint = null; }
    public void onBindingDied(ComponentName n) { stop(); start(); }
    public void onNullBinding(ComponentName n) { stop(); }
}
```

releaseNeeded 记录的是“连接清理责任”，不是 bindService 的成功返回值；返回 false 或抛 SecurityException 的路径同样会调用 stop 去释放已登记的 dispatcher，stop 先清状态、再处理已释放的情况。不能因为“没有绑定成功”就推断没有连接需要清理。

disconnect 不撤销现有绑定：服务再次运行时还会收到 connected，所以不要重复 bind；binding died 必须 unbind/rebind，null binding 也要释放。本例的即时重绑只是示范几种 API 的区别，生产版要加退避、退出条件、generation 和恢复；如果用自定义 Executor 派发，状态操作要收敛到同一个队列。endpoint 非 null 仍不证明服务存活，业务调用必须处理远程失败。

## 真实使用者、替代与坑

| 场景 | 真实使用者 | 对应机制 |
|---|---|---|
| 系统服务 | `ClipboardService.onStart`、`ClipboardManager` 构造 | 发布/发现与业务调用分离 |
| 回调转 Looper | `ClipboardManager.mPrimaryClipChangedServiceListener` 的 `dispatchPrimaryClipChanged` | mHandler.post；Binder 返回不等于工作完成 |
| 多进程回调 | `ClipboardService`、`RemoteCallbackList.Interface.binderDied` | 死亡清理不等于会话恢复 |
| 控制面传 FD | `BpMemoryHeap::assertReallyMapped`、`BnMemoryHeap::onTransact` | 同步事务、FD dup/close |

| 不适用场景 | 替代 | 原因 |
|---|---|---|
| 同进程 UI 调度 | Handler / Executor | Binder 不提供延时或 UI 亲和，本地可直接执行 |
| 连续大数据 | FD + 共享内存/流 | arena 有限，细拆通知也会积压 |
| 持久可靠任务 | 持久队列/任务调度 + 确认重试 | oneway 不保证业务确认或 exactly-once |
| 多对象全局顺序 | 单业务队列 + 序号/generation | 门闩不覆盖多对象、同步和后台任务 |

| 现象 | 回溯检查 | 修正方向 |
|---|---|---|
| oneway 仍卡 | O1–O4：编码、提交、队头、async budget | 减 payload、合并状态、限制 pending |
| 池有线程但不动 | node 门闩、锁、下游同步等待 | 画等待图，不先加线程 |
| 死锁/状态倒退 | waitForResponse 重入、本地直调 | 锁外 IPC，快照与代次核验 |
| 重启后仍失败 | 已死 BpBinder、旧缓存/会话 | 重新发现，再恢复回调与会话 |
| 小 Parcel 失败 | 接收空间、FD、映射启发式、冻结 | 两端证据同查，不凭异常名定因 |
| 本地与远程表现不同 | 直调/派发、参数别名、业务队列 | 测两种部署，明确线程/顺序/完成契约 |

排查时的最小证据集：调用线程/目标引用/flags、服务入口是否退出、下游 IPC/锁、死亡时间、payload/FD/pending。没有驱动/trace 证据，就不能把“无业务日志”断言成驱动未派发；没有 reply 也不能断言业务未执行。授权拒绝与资源/并发失败要分层排查。

# 苏格拉底提问：先答，再展开

**Q1 [概念澄清 / L1]：服务名、handle、node 各做什么？两个进程的 handle 7 能直接比较吗？**

<details><summary>参考思路</summary>

名字用于发现，handle 是引用进程的 ref 编号，node 对应拥有者对象。`binder_translate_handle()` 翻译引用；整数相等不证明目标相同，传整数也不等于传 Binder。

</details>

**Q2 [假设探查 / L2]：声明 oneway 就保证本地快速返回、后台并行吗？**

<details><summary>参考思路</summary>

不。本地 asInterface 命中是当前线程直调；远程仅不等业务 reply，仍占资源。同 node 普通异步入口受门闩约束，后台任务完成另算。

</details>

**Q3 [因果追问 / L3]：去掉第一条 oneway 的入站 buffer 释放，会怎样？加线程能救吗？**

<details><summary>参考思路</summary>

`binder_proc_transaction()` 门闩让后续排入 async_todo，推进依赖 BC_FREE_BUFFER 触发 `binder_free_buf()`。不释放会阻断普通下一条放行并占空间；加线程不能代替清门闩。

</details>

**Q4 [边界测试 / L4]：满池同步等待时，为什么有的回调能执行，有的新请求却一直排队？**

<details><summary>参考思路</summary>

当前链路可由 `binder_transaction()` 沿事务栈找到原线程，`waitForResponse` 能派发入站命令；无关联请求没有这一定向关系。不保证任意满池请求执行，也不消除业务锁环。

</details>

**Q5 [关联迁移 / L5]：入口改 Handler.post 后，完成顺序和容量安全自动保证了吗？**

<details><summary>参考思路</summary>

没有。Binder 放行与 Looper 完成分离，延时/其他消息仍影响次序，并行 Executor 更可能乱序。容量、generation 与可信调用信息要显式携带；post 不将 caller 身份自动传给新线程。

</details>

**思想实验：** A 向 X 连发通知 1、2，B 同时发 3 并同步读取 X。入口交给两个工作线程：1 耗时一秒，2 一毫秒。再将 X 移到同进程。哪些顺序成立，哪些旧值不证明驱动 bug？

<details><summary>参考推演</summary>

远程普通路径中 A 通常保持 1 先于 2 入队，3 相对位置由驱动实际接收决定；入口串行不保证工作完成。同步读取不受异步门闩统一排序，可能读旧值。需“读取已包含 2”就用业务序号确认/串行队列/屏障。同进程命中本地后入口直调，oneway 不创异步派发；双工作线程的完成竞态仍存在。

</details>

**Q6 [反向论证 / L6]：如何反驳“加线程、全改 oneway、isBinderAlive 判重连就能保证无死锁、可靠且低延迟”？**

<details><summary>参考论证</summary>

线程不能突破 node 门闩/锁；oneway 仍有提交、队列、内存成本且不定义可靠完成。本地直调和嵌套重入使锁安全不能只看 flag；无界转线程只转移饱和。存活检查有竞态，死代理不会复活，新引用还须恢复会话。缺 reply 不证明未执行，非幂等重试靠协议。应按引用、等待图、资源预算、完成协议四层证明。

</details>

# 知识地图与验证边界

> Binder 是“凭引用把事务交给有限执行资源”；同步、oneway、本地直调和死亡恢复定义不同的等待与生命周期。

只记三点：**发现返回引用，调用不经目录中转；不等 reply 不等于无竞争/任意并发；等待重入与旧引用失效须由业务状态机承接。**

深入方向是实际调用 trace 和等待图；实践覆盖同/跨进程、满池、慢通知、死亡、FD 与并发大事务。本次只读核源码，未做设备实验。与 Handler 比，Binder 管跨地址空间调用而非 Looper 排程；与共享内存比，Binder 管控制与引用，不替大数据面管理同步。

| 延伸知识 | 与本文的边界 |
|---|---|
| [Handler / AIDL / Messenger](handler-aidl-messagesender.html) | 接口生成与消息投递，本文补传输/线程资源 |
| [权限与调用身份](android-permission-security-architecture.html) | 引用不等于授权，清身份不改变进程 UID |
| [启动与系统服务生命周期](android-boot-system-service-lifecycle.html) | 何时发布，注册不等于业务就绪 |
| [AMS 组件与恢复](android-ams-components-recovery.html) | 组件恢复不等于旧代理复活 |
| [进程、内存、ANR 与 Watchdog](android-process-memory-anr-watchdog.html) | IPC 等待如何占线程，需栈与等待图 |
| [窗口、Insets 与 IME](android-window-layout-insets-ime.html) / [Display、User 与 Occupant](android-display-user-occupant-architecture.html) | 控制链同样要区分线程、异步状态与恢复代次 |

# 源码路径参考

按标准相对目录归组，第二栏是该目录内的真实文件，避免重复长前缀。

| 标准相对目录 / 文件 | 已核文件与定位重点 |
|---|---|
| `frameworks/native/libs/binder/` | IPCThreadState.cpp、ProcessState.cpp、Parcel.cpp、BpBinder.cpp、Binder.cpp：事务、池、引用/FD、死亡；IMemory.cpp：真实 proxy/Bn |
| `frameworks/native/libs/binder/` | IServiceManager.cpp、BackendUnifiedServiceManager.cpp、IServiceManagerFFI.cpp：client 包装与 Java/native 汇合 |
| `frameworks/native/libs/binder/include/binder/IInterface.h` | 本地接口分支与 Bp/Bn 角色 |
| `frameworks/native/cmds/servicemanager/` | ServiceManager.cpp、main.cpp：目录登记/发现/死亡及 polling |
| `frameworks/base/core/java/android/os/` | Binder.java、BinderProxy.java、ServiceManager.java、ServiceManagerNative.java、RemoteCallbackList.java |
| `frameworks/base/core/jni/` | android_util_Binder.cpp：JNI注册缓存、JavaBBinderHolder/JavaBBinder、BinderProxyNativeData、ibinderForJavaObject/javaObjectForIBinder与事务/错误映射；android_os_ServiceManagerNative.cpp：本地native服务管理包装 |
| `frameworks/base/core/jni/android_os_Parcel.cpp`、`frameworks/base/core/java/android/os/Parcel.java` | mNativePtr、native Parcel与Java包装、write/readStrongBinder、readException |
| `frameworks/base/core/jni/AndroidRuntime.cpp`、`frameworks/base/cmds/app_process/app_main.cpp` | start/startReg/javaThreadShell、onZygoteInit/onStarted及线程池初始化 |
| `frameworks/base/core/java/com/android/internal/os/` | ZygoteInit.java、ZygoteConnection.java、RuntimeInit.java：子进程入口和applicationInit，nativeZygoteInit归属ZygoteInit |
| `frameworks/base/core/java/android/content/IClipboard.aidl` | Java/C++接口生成输入，Stub/Proxy不是手写文件 |
| `drivers/android/binderfs.c` | init_binderfs、binderfs设备与context创建 |
| `frameworks/base/core/java/android/app/LoadedApk.java`、`frameworks/base/cmds/app_process/app_main.cpp` | ServiceDispatcher 失效桥接、AppRuntime 池启动 |
| `frameworks/base/core/java/android/content/` | ClipboardManager.java、ServiceConnection.java：回调转 Handler 与 SDK 连接契约 |
| `frameworks/base/services/core/java/com/android/server/` | SystemService.java、clipboard/ClipboardService.java：真实发布与回调使用者 |
| `system/tools/aidl/generate_java_binder.cpp` | MakeAsInterface、GenerateProxyMethod；核生成分支，未展开全部产物 |
| `drivers/android/`、`include/uapi/linux/android/binder.h` | binder.c、binder_alloc.c、binder_internal.h：实际驱动、门闩、嵌套栈、死亡、分配及 UAPI |

**待确认：** 设备实际内核镜像/配置是否对应所核源码；厂商 hook 对队列、增派、分配的影响；RPC、NDK/Rust 的完整语义；冻结替换/回调策略及接口演进。已见的扩展分支只标了边界，不声称设备效果已验证。示例未编译、未实机运行；本文在原架构文件中更新初始化与跨层对象主线，系列链接用于继续阅读。

# 变更记录

| 版本 | 日期 | 变更 |
|---|---|---|
| v1.0 | 2026-11-17 | 新建 Android 16 Binder 架构与并发文档；补服务包装、实际驱动门闩、重入/锁、死亡恢复及资源错误边界，链接 Handler/权限与相关系列。 |
| v1.1 | 2026-11-18 | 新增初始化与跨层叙事主线：驱动设备/进程fd-mmap/线程TLS-Looper/对象node-ref，JNI注册与Zygote子进程线程池，Binder构造真实Holder接口、双向对象桥与普通业务reply；补4幅串联图并单列ServiceManager本地native包装例外，保留既有并发与死亡章节。 |
| v1.2 | 2026-11-27 | 可读性改写：拆短正文长句、补主语和动词，术语首次出现处顺带说明；全部事实、代码、图表、标题与结构未改动。 |
