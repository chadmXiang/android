---
title: "Android PMS 安装与 OTA：应用代码、包状态和数据的处理架构"
date: "2026-11-27"
summary: "PMS 安装时先验证再切换应用代码，同时更新包状态、协调数据准备；系统 OTA 则是先更新镜像，下次开机再由 PMS 扫描调和 factory APK、data 里的更新包和旧设置。本文把代码、包身份/用户状态、DE/CE 业务数据、ART 产物分开讲，解释新装、更新、OTA、卸载更新和回滚各自会保留或清理哪些东西。"
status: "评审中"
version: "v1.1"
author: "我"
---

::: {.callout .info}
**源码基线**：Android 16。文中链路按当前 PMS 安装、开机扫描、installd、RollbackManager 与 ART 实现核对过。厂商 OTA 脚本、实际 payload/wipe 策略、设备 FBE/用户状态、checkpoint 与 Pre-reboot Dexopt 开关都未实测，所以不对所有设备做无条件保证。

**定位约定**：`pm/` = `frameworks/base/services/core/java/com/android/server/pm/`；`rollback/` = `frameworks/base/services/core/java/com/android/server/rollback/`。其他路径用标准源码相对路径。定位靠类/方法，不依赖行号。文件中的`/data`、`/system`等表示Android设备存储布局，不是源码位置。

本轮未运行实际安装、卸载、OTA、回滚或清数据。API示例未在Android实机编译运行。本文主要讨论内部DE/CE数据；外部应用专属目录、共享媒体、厂家特殊迁移/备份有独立策略，不给出一律保留或删除的承诺。
:::

# 背景、目标与非目标

**目标**：解释PMS安装和OTA后“哪个版本生效、哪份包身份/用户状态被采用、哪些数据保留/清理、何时需要迁移或恢复”。覆盖普通APK新装/替换、system/data仲裁、用户加密存储、卸载系统更新、staged/rollback与ART边界。

**非目标**：不把PMS当成OTA镜像写入器、SQLite迁移器或任意业务数据强事务；不提供擦除设备、修改UID或绕过签名的操作步骤。APEX/checkpoint作为边界说明，不展开全部更新引擎与硬件实现。

# 🧱 第一性原理拆解：安装、升级与数据

## 一句话定义

> PMS安装验证和切换应用代码、更新包状态并协调数据准备；系统OTA先更新系统镜像，下次启动再由PMS调和新预装APK、原data更新包和旧设置。保留数据文件不代表新旧代码都能理解其格式，业务schema迁移属于应用或明确的恢复机制。

## 它解决什么问题？

更新要同时做到两件事：一边复用合法的身份和用户数据，一边挡住错误签名/UID 去继承旧数据；还要防止半写入的代码被进程使用，并照顾多用户、CE 锁定、进程和优化产物各自的生命周期。

如果更新等于完整卸载重装，用户数据和状态容易丢；如果仅覆盖文件，旧进程可能继续使用不完整代码，签名/版本/身份也无法可靠验证；如果假定系统槽回退会恢复所有data，旧应用又可能读到已升级的数据库。

## 基本事实（First Principles）

1. **代码与业务数据分开**：APK、资源和native库不是每用户数据库/偏好文件。
2. **同包名不是完整身份**：签名、shared UID/appId、历史设置和用户状态影响更新资格与数据归属。
3. **用户与存储不同步**：installed、enabled、DE可用、CE解锁/prepared是不同状态。
4. **系统OTA与APK Session不同**：镜像写入后开机扫描，不是每个system APK都走普通安装会话。
5. **版本回退不等于数据回退**：PMS、系统snapshot、定向Rollback与应用schema各有范围。

## 从零重建

1. 用Session暂存并验证代码，避免直接覆盖运行中的APK。
2. 构造候选包状态、校验签名/身份/版本，再切换代码路径与注册状态。
3. 根据实际的目标用户、存储准备情况和数据 owner 来准备目录；身份稳定的更新尽量复用原有数据。
4. OTA 开机时把新系统镜像、data APK 和旧台账（Settings 里保存的包记录）放在一起调和，选出 active 代码，并保留或重建相应状态。
5. 失败恢复和清理必须有明确的范围；不能把业务数据描述成任何失败都能原子回滚。
6. 有回退要求时，要预先设计代码和数据的兼容、受控快照或迁移；ART 缓存重建代替不了它。

::: {.callout .ok}
**先分对象、再分路径、最后看结果。**保留APK、保留PackageSetting、保留业务目录、恢复旧数据、迁移schema、重建ART产物不是同一个动作。
:::

# 🎓 费曼讲解：换设备、改台账与迁档案

## 生活类比

APK像设备程序，PMS状态像资产台账，记录设备身份、版本和哪些用户可用；DE/CE像不同用户的档案柜，CE要等用户解锁。ART产物像可重建的执行索引，不是档案本身。

OTA像整栋系统楼改装。开机时资产管理员比较“新出厂程序”和“用户后来装的更新版”，不意味着档案也自动恢复成出厂内容。退回旧程序后，旧程序能否读新档案格式，又是另一项设计。

::: {.callout .warn}
**类比局限**：代码、设置、目录、用户授权、进程和编译产物由多个组件处理；同一包还可有多个用户，数据可能锁定。不是一次覆盖所有状态的全盘原子提交。
:::

## 通俗解释

安装新APK时，系统先收集文件和验证，准备新包及目录，切换包注册状态；应用运行后才可能打开DB并做schema迁移。你看到“安装成功”，不能直接理解成“新代码已启动并成功升级数据库”。

OTA后系统APK可能比data更新版新，也可能相同或更旧；PMS用具体规则选择。卸载系统更新又是另一条路径，可能为了降级安全清数据。只看“最后都用了factory APK”，无法推断两条路径的数据结果一致。

## 🔴 难点标记

1. **stage与staged重名**：普通暂存文件不等于安排重启安装。
2. **方法名不代表时序**：prepareAppDataPostCommitLIF可在真实commit前被调用。
3. **KEEP_DATA不等于全状态不变**：缓存、profiles、installed/enabled和权限等另有处理。
4. **保文件不等于兼容**：旧SQLite helper可能拒绝更高DB版本，不会默认DROP数据。
5. **OTA回退与应用回滚不同**：系统slot、Virtual A/B、文件系统checkpoint与RollbackManager各有范围。

# 🏗️ 架构设计：四类状态与责任边界

## 组成与职责

| 组件 | 主要职责 | 关键定位 |
|---|---|---|
| PackageInstaller/Session | API、文件写入、owner、seal、验证与结果 | PackageInstallerService、PackageInstallerSession |
| InstallingSession/PMS | 安装工作线程、准备/扫描/协调/提交 | InstallingSession.installStage/start、InstallPackageHelper |
| Settings/PackageSetting | 包身份、代码路径、active/factory及用户状态 | Settings.readLPw/writeLPr、PackageSetting |
| 启动扫描 | 系统/data代码仲裁、factory恢复与清理 | InitAppsHelper、scanPackageForInitLI |
| AppDataHelper/Installer | 选择数据用户与flags、转发目录准备/清理 | prepareAppData、clear/destroyAppData |
| installd | 文件目录、owner、标签与inode、快照恢复 | InstalldNativeService |
| 用户存储 | 用户serial、DE/CE准备与解锁 | UserDataPreparer、UserManagerService |
| OTA/快照引擎 | 系统目标分区写入/激活 | UpdateAttempterAndroid、SnapshotManager |
| staged/Rollback | 重启安装、定向代码与数据回退 | StagingManager、RollbackManagerServiceImpl、AppDataRollbackHelper |
| ART | 执行产物有效性与dexopt | DexOptHelper、ArtManagerLocal、artd |
| 应用SQLite | 业务schema与格式兼容 | SQLiteOpenHelper.getDatabaseLocked/onUpgrade/onDowngrade |

## 状态分层

::: {.diagram caption="代码、包状态、每用户数据和ART产物分开管理；应用负责业务schema"}
```mermaid
flowchart TB
    O["系统OTA写目标镜像"] --> C["system / data APK代码"]
    I["PackageInstaller会话"] --> C
    C --> P["PMS扫描/安装与Settings<br/>active/factory、appId、用户状态"]
    P --> D["AppDataHelper / installd<br/>按user和DE/CE flags处理目录"]
    D --> U["应用业务数据 / DB / 偏好文件"]
    P --> A["ART：profiles与编译产物"]
    U --> S["应用打开DB后<br/>自行schema迁移/兼容"]
    R["受控Rollback机制"] -.-> C
    R -.-> U
    A -.-> B["可按规则清理/重建<br/>不等于业务数据恢复"]
```
:::

| 类型 | 设备布局示例 | 边界 |
|---|---|---|
| APK/资源/native库 | 系统镜像目录、`/data/app/...` | 替换代码不等于删除私人数据 |
| 全局包状态 | `/data/system/packages.xml`、packages.list等 | appId、路径、签名、版本、来源；不是业务DB |
| 用户包状态 | `/data/system/users/<userId>/package-restrictions.xml` | installed/enabled/hidden、组件状态、CE/DE inode等 |
| 内部DE | `/data/user_de/<userId>/<package>/` | 用户未解锁也可按条件准备 |
| 内部CE | `/data/user/<userId>/<package>/` | 受解锁/prepared约束；user0历史布局另有兼容 |
| cache/code_cache | 相应数据目录子目录 | 专门清理，不等于清数据库 |
| ART执行/优化状态 | profiles、OAT/ODEX/VDEX/ART等 | 路径与生命周期由ART规则控制 |
| 应用SQLite | 所选Context数据目录的databases | 应用定义DB版本，与APK versionCode不同 |
| 外部应用目录/共享媒体 | 独立存储、FUSE和媒体策略 | 不作统一保留/删除结论 |

## 关键设计决策

| 决策 | 替代方案 | 原因 | 代价/边界 |
|---|---|---|---|
| 暂存、验证、候选状态后提交 | 直接覆盖运行中APK | 控制半写入和身份风险 | 需要session、freezer和补偿清理 |
| 合法更新复用身份/数据 | 完整卸载再新装 | 保留用户资产 | 必须校验签名、shared UID和版本 |
| 代码/状态/数据分工 | 假定一次全盘强事务 | 多用户与加密存储不同时可用 | 文件/目录副作用不能无限原子回退 |
| factory与data更新版共存记录 | OTA无条件采用factory | 兼容用户已安装更新 | 要维护disabled factory及签名/用户例外 |
| 业务数据慎处理，产物可重建 | 失败就清所有数据 | 避免无谓丢失 | 应用必须设计schema与回退 |
| 定向数据快照/策略 | 所有更新自动快照全userdata | 控制对象与成本 | 需要启用、资格、用户与CE条件 |

# ⚙️ 实现流程：普通APK安装

## 流程1：Session创建、写入、seal与验证

| 阶段 | 方法/调用点 | 原理 |
|---|---|---|
| 服务接入 | SystemServer.startBootstrapServices → PackageManagerService.main | 建立PMS与安装服务/线程，不全在SystemServer主线程 |
| 创建 | PackageInstaller.createSession → PackageInstallerService.createSessionInternal | owner、用户/跨用户、限制、flags和存储位置 |
| 打开 | openSessionInternal → PackageInstallerSession.open | 访问权；首次prepareStageDir |
| 写入 | Session.openWrite → OutputStream.write → Session.fsync | 收集APK文件，写入流必须关闭 |
| 提交 | Session.commit → PackageInstallerSession.commit/markAsSealed/sealLocked | 变不可修改并检查prepared/传输等状态 |
| 验证与确认 | handleStreamValidateAndCommit/handleInstall/resumeVerify/verifyNonStaged | 包、用户操作、开发者验证及版本等条件 |
| PMS调度 | createInstallingSession → InstallingSession.installStage/start | 转PMS Handler执行安装 |

普通的 stageDir 只是暂存文件的地方（例如普通内部暂存目录）；`OriginInfo.fromStagedFile` 同样不代表“安排了重启后安装”。真正的另一种“重启后安装”语义是 `SessionParams.isStaged`。不能只看 staged 这个单词就下推断。

Session 的 mCommitted 只表示会话已进入提交处理、不能再修改，不等于应用安装成功。用户操作门可以发出 PENDING_USER_ACTION 并让流程停在这里。至于能不能跳过用户操作，由管理权限、来源/更新所有者、targetSDK 和设备策略决定，SessionParams 绕不过这些条件。

## 流程2：Prepare/Scan/Reconcile与真实提交顺序

::: {.diagram caption="新代码rename和数据/dexopt准备可在commit前；后处理才通知最终结果"}
```mermaid
sequenceDiagram
    participant C as 安装调用方
    participant S as PackageInstallerSession
    participant P as InstallingSession / PMS Handler
    participant H as InstallPackageHelper
    participant D as 数据 / ART / Settings
    C->>S: 写入、fsync、关闭流后commit
    S->>S: seal、校验、用户操作门<br/>验证与原生库处理
    S->>P: installNonStaged / installStage
    P->>H: installPackagesTraced
    H->>H: Prepare → Scan → Reconcile
    H->>H: renameAndUpdatePaths
    H->>D: prepPerformDexoptIfNeeded<br/>准备应用数据、按需代码缓存/dexopt
    H->>H: freezer与commitInstallPackages<br/>提交包注册状态
    H->>D: Settings / postinstall<br/>备份恢复、广播、旧资源清理
    S-->>C: 最终状态通知（普通安装）
    Note over C,D: 返回/commit不等于业务DB已迁移<br/>也不是所有跨文件副作用掉电强事务
```
:::

| 阶段 | 当前源码方法 | 职责 |
|---|---|---|
| Prepare | prepareInstallPackages → preparePackage | 解析和新装/替换关系、签名/共享身份等初步门 |
| Scan | scanInstallPackages → scanPackageTraced/scanPackageNew → ScanPackageUtils.scanPackageOnly | 生成候选ScanResult/PackageSetting；新包试分配appId |
| Reconcile | reconcileInstallPackages → ReconcilePackageUtils.reconcilePackages | 当前/同批包签名、共享库、替换资格 |
| Rename/准备 | renameAndUpdatePaths/doRenameLI → prepPerformDexoptIfNeeded | 新最终代码路径、数据/配置与按需dexopt |
| Commit | doPostDexopt → commitInstallPackages/commitPackagesLocked | freezer、旧包注册移除、新结果与安装状态提交 |
| 后处理 | executePostCommitStepsLIF/doPostInstall/restoreAndPostInstall → PackageHandler.handlePackagePostInstall | 恢复、广播、资源清理与观察者结果 |

`prepPerformDexoptIfNeeded`原样摘录：

```java
            try (PackageManagerTracedLock installLock = mPm.mInstallLock.acquireLock()) {
                final int[] newUsers = getNewUsers(request, allUsers);
                // Hardcode previousAppId to 0 to disable any data migration (http://b/221088088)
                mAppDataHelper.prepareAppDataPostCommitLIF(ps, 0, newUsers);
                if (request.isClearCodeCache()) {
                    mAppDataHelper.clearAppDataLIF(ps.getPkg(), UserHandle.USER_ALL,
                            FLAG_STORAGE_DE | FLAG_STORAGE_CE | FLAG_STORAGE_EXTERNAL
                                    | Installer.FLAG_CLEAR_CODE_CACHE_ONLY);
                }
            } catch (PackageManagerException e) {
                request.setError(e.error, e.getMessage());
```

这是原文局部，不是完整可编译方法。注意：**这个数据准备方法名字里带 PostCommit（prepareAppDataPostCommitLIF），但在这个实际调用点，它位于后续 commit 之前**。不能拿旧图“所有数据准备均在提交后”来套。

新 APK 是从暂存目录 rename 到新路径，不是直接逐字节覆盖旧 APK。提交包注册之前，默认会创建 freezer 并请求终止旧进程；如果带 DONT_KILL，走的是另一种 freezer/延迟清理资源的路径，也不保证无条件同步等所有进程退出。

旧 APK 的物理文件通常在 postinstall 阶段处理，DONT_KILL 时可以延迟；这又是另一件事，和提交时从注册表移除旧包不同。

## 正常新装/更新与失败边界

- 新包可以创建 PackageSetting，并调用 optimisticallyRegisterAppId 乐观分配 appId；如果失败，会按 createdAppId 撤销本次的新分配。
- 合法的同名更新通常复制已有的 PackageSetting，复用 appId 和数据基础；但包名相同不等于可以随意换签名或换 sharedUserId。
- 普通更新要先过签名/lineage/capability 等资格检查；版本校验除了 longVersionCode，还检查同版本的 base/split revision。允许不允许降级，受 flags 以及调用方/构建策略的限制。
- 保留数据（KEEP_DATA）卸载后 Setting 还在；重装时同样必须验证历史签名和版本，不会当成没有历史的新包。

普通非system替换的原样片段：

```java
            if (installRequest.isInstallReplace() && !installRequest.isInstallSystem()) {
                final boolean killApp = (installRequest.getScanFlags() & SCAN_DONT_KILL_APP) == 0;
                final int deleteFlags = PackageManager.DELETE_KEEP_DATA
                        | (killApp ? 0 : PackageManager.DELETE_DONT_KILL_APP);
                deletePackageAction = DeletePackageHelper.mayDeletePackageLocked(
                        installRequest.getRemovedInfo(),
                        installRequest.getOriginalPackageSetting(),
                        installRequest.getDisabledPackageSetting(),
                        deleteFlags, null /* all users */);
```

这里的 KEEP 保留的是身份和用户数据的基础，不表示每个用户字段都原样保持。对更新的目标用户会设 installed=true，enabled 也可能按策略被重置；请求持久保留 enabled 的分支另有处理。

| 失败时段 | 边界 |
|---|---|
| Session/权限/签名/版本/早期扫描校验 | 不进入正常新包注册提交，但暂存和提取等副作用可能已有 |
| rename/预提交数据或dexopt | 包设置可能未提交，新路径/目录/缓存可能已改变 |
| commit | 尽量提前排除可预测错误，不保证任意I/O均恢复全部旧状态 |
| postinstall | 包可能已被另操作改变，仍可返回PACKAGE_CHANGED等结果 |
| 应用启动/DB迁移 | 属于安装后的应用执行，不由STATUS_SUCCESS证明 |

# 数据准备、清理与多用户

## 流程3：按用户和DE/CE条件准备数据

::: {.diagram caption="数据准备按user/storage flags执行；owner失败恢复不是通用业务迁移"}
```mermaid
flowchart TB
    P["本次PackageSetting / 目标用户"] --> A{"允许app storage？"}
    A -->|"否"| X["跳过数据准备"]
    A -->|"是"| U{"用户/CE状态"}
    U -->|"CE unlocked 且 prepared"| B["flags=DE + CE"]
    U -->|"否则用户运行"| D["flags=DE"]
    U -->|"用户未运行"| X
    B --> I["Installer batch → installd<br/>新建/严格owner检查/标签与inode"]
    D --> I
    I -->|"成功"| S["写回该用户CE/DE inode状态"]
    I -->|"准备失败"| R["按本次user/volume完整flags销毁<br/>再重试创建，不保证成功"]
```
:::

| 步骤 | 方法/调用点 | 原理 |
|---|---|---|
| 范围与条件 | AppDataHelper.prepareAppDataPostCommitLIF/shouldHaveAppStorage | 目标用户、用户运行/CEprepared，以及NO_APP_DATA_STORAGE等 |
| 参数 | AppDataHelper.prepareAppData → Installer.Batch.createAppData | volume、package、user、flags、appId、seinfo和targetSDK |
| native | Installer.createAppDataBatched → InstalldNativeService.createAppData/createAppDataLocked/createAppDataDirs | UID/GID、目录、缓存与标签 |
| 结果 | AppDataHelper.prepareAppData结果回调 | 保存CE/DE inode或按范围销毁并重试 |
| 后续用户 | UserManagerService.onBeforeStartUser/onBeforeUnlockUser | 先准备用户DE/CE存储，再协调包数据 |

这个流程既可能从安装的预提交调用点进入，也可能从启动/解锁路径进入，不会因为方法名带 PostCommit 就一定位于所有 commit 之后。prepareAppDataAfterInstallLIF 只选择 installed 的用户；appId 非法或带 NO_APP_DATA_STORAGE 等情况可以不准备。

具体条件是：CE 解锁且 prepared 时，DE+CE 一起准备；否则运行中的用户只准备 DE，未运行的用户可以跳过。FBE 下早期启动的 system user 主要 reconcile DE，CE 要等解锁条件；非 FBE 的 flags 不一样。

## 当前UID迁移不是自动chown

`Installer.createAppData`原样摘录：

```java
    public @NonNull CreateAppDataResult createAppData(@NonNull CreateAppDataArgs args)
            throws InstallerException {
        if (!checkBeforeRemote()) {
            return buildPlaceholderCreateAppDataResult();
        }
        // Hardcode previousAppId to 0 to disable any data migration (http://b/221088088)
        args.previousAppId = 0;
        try {
            return mInstalld.createAppData(args);
        } catch (Exception e) {
            throw InstallerException.from(e);
        }
    }
```

单次和批量入口都强制 previousAppId=0。所以不要依据 AppDataHelper 的旧注释宣称“当前会自动把旧 UID 的所有业务数据 chown 给新 UID”。

native 侧算出 previousUid=-1，于是跳过那条有条件的 chown。已有目录走 prepare_app_dir → fs_prepare_dir_strict → fs_prepare_path_impl(allow_fixup=0) 检查 UID 与 GID：owner 不匹配就拒绝，不会直接改 owner；如果只是 mode 不同而 owner 相同，这条严格准备路径只告警，不强制 chmod。新目录则按要求创建 mode/owner，标签处理另有条件。

准备失败后的恢复会用**本次完整 flags** 先销毁包数据再重试：请求的是 DE 就只清 DE，请求的是 DE|CE 就可能两个都清，哪怕实际只有一个目录先报了 owner 错误。清理范围是用户、卷和 storage flags，不是全设备，也不是默认清 external。重试不保证成功。

所以，OTA 身份/appId 变更的仲裁分支只清代码，并不代表最终还能安全继承旧 UID 的数据；要结合该用户是否 installed、是否运行/解锁、是否实际执行过 prepare，以及 owner 检查的结果一起判断。

## 标签、inode与用户serial

新建目录可以递归 restorecon；已有目录则先检查顶层标签和中断状态，确有需要再递归，不是每次都把业务数据树整个遍历一遍。seinfo 来自当前 PackageSetting 及其用户部分；权限/签名/targetSDK/分区变了，标签策略也可能跟着变。

CE/DE 顶层目录的 inode 会保存进用户状态，cache/code_cache 还用相应的 xattr；删除 CE 目录时可以按 inode 定位，并有路径回退。**但 inode 不是数据库完整性校验，也不是用户密钥校验**。

UserDataPreparer 按用户 serial 检查：复用同一个 userId 不能继承旧用户的存储。准备失败时，新用户可以按范围清理后重试；已有用户不会因为一次准备失败就自动销毁全部数据。这和包目录 owner 失败的恢复是两回事。

## clear、destroy、KEEP与孤儿数据

| 操作 | 作用 |
|---|---|
| 普通replace KEEP | 保留包身份/数据基础，再准备新包目录，不是默认reset |
| KEEP_DATA卸载 | 不destroy私人目录，保留Setting基础；profiles等可另处理 |
| KEEP + ARCHIVE | 业务数据可保留，cache/code_cache有明确清理 |
| 普通卸载非KEEP | 按指定用户范围destroy包目录；global身份还看其他用户/共享关联 |
| clearApplicationUserData | 清包内容而不移除APK，还涉及runtime permission/keystore等重置 |
| cache-only/code-cache-only | 选择对应子目录，不是业务DB迁移或全量清数据 |
| reconcileAppsData | 校验pkg/volume/installed或dataExists/app-storage合法性，失败才清对应范围 |

PackageUserState.dataExists 由 CE/DE inode 等状态判断。KEEP 卸载留下的“未安装但有数据”的包，不能就此自动判成孤儿。FBE 用户还锁定着却要求 reconcile CE 时会被阻止，避免密钥没就绪就误清数据。

`StorageEventHelper.reconcileApps` 清理的是没有 Settings 代码引用的 data APK 路径，并会跳过安装暂存名；它不做私人数据的 schema 迁移。代码孤儿、包数据孤儿、用户存储错误这三类问题不要混为一谈。

用户保存的 fingerprint 变化可以触发 migrateAppsData，但 `AppDataHelper.maybeMigrateAppDataLIF` 的实际迁移有严格限定：只针对 system app、非 FBE，以及带 `APPLY_DEFAULT_TO_DEVICE_PROTECTED_STORAGE` 等条件的情况，调整的是默认 CE/DE 目录的目标位置。它不是通用 UID 迁移，也不认识 SQLite schema；不能只看到 migrate 这个方法名，就说 OTA 会自动升级所有业务数据库。

# OTA启动扫描与factory/data仲裁

## 流程4：识别系统变化并调和包

先看启动时怎么判断“系统变没变”。PackageManagerService 先调 Settings.readLPw 读旧台账，读不到就按 firstBoot 处理；再用 getInternalVersion 取得旧的 VersionInfo，拿 PackagePartitions.getFingerprint 的结果和保存的 fingerprint 比较，得出 mIsUpgrade。这个 fingerprint 是各 package partitions 及系统 fingerprint 的 digest，不只是 SDK 增加，也不是单独的 Build.FINGERPRINT。首次设置可以初始化成当前版本，所以 firstBoot 不必然 mIsUpgrade=true；系统回退时也不能按“upgrade 这个名字”推定版本只会上升。

::: {.diagram caption="OTA不逐个调用APK安装Session；重启PMS扫描新镜像和原data代码后仲裁"}
```mermaid
flowchart TB
    O["OTA引擎更新目标系统分区"] --> B["启动Settings读取<br/>分区fingerprint / existing包快照"]
    B --> S["InitAppsHelper.initSystemApps<br/>扫描新factory"]
    S --> D["initNonSystemApps<br/>扫描原data APK"]
    D --> F["fixSystemPackages<br/>消失factory / missing data恢复等"]
    F --> P["active + disabled factory<br/>身份和per-user状态"]
    P --> U["启动/解锁数据协调"]
    P --> A["按需要的ART处理"]
```
:::

| 阶段 | 方法 | 作用 |
|---|---|---|
| 读历史 | Settings.readLPw/getInternalVersion | 包身份、用户状态与版本记录 |
| 系统变化 | PackagePartitions.getFingerprint、PMS构造mIsUpgrade | 比较保存的分区digest，保存pre-existing包名集合 |
| 系统扫描 | InitAppsHelper.initSystemApps/scanSystemDirs | 按新镜像路径赋扫描来源和系统/privileged属性 |
| 数据扫描 | InitAppsHelper.initNonSystemApps | 原data更新包与普通包 |
| 仲裁/恢复 | InstallPackageHelper.scanPackageForInitLI、InitAppsHelper.fixSystemPackages | active/factory与代码有效性 |
| 用户审核 | UserSystemPackageInstaller.installAllowlistedSystemPackages | 区分真正新增包、用户类型和历史原因 |

## 正常updated-system版本矩阵

前提：已有factory v10、active data update v20，包可扫描且shared UID/appId未改变。S为active PackageSetting，D为disabled-system factory，U为原用户状态。

| 新镜像factory | active代码 | data代码 | 私有数据 | Setting变化 |
|---|---|---|---|---|
| v15 | data v20 | 保留 | 正常身份/准备下保留 | S=data20，D刷新为factory15，U保留 |
| v20 | data v20 | 保留 | 同上 | S=data20，D刷新为factory20，U保留 |
| v30 | factory v30 | cleanUpResources删除 | 仲裁分支不删除 | enableSystemPackage移除D，S=factory30；同appId保留U |

**比较是严格大于，不是大于等于，也不是按文件mtime或versionName决定。**v15/v20不激活factory，也会更新D；之后恢复factory使用新镜像版本。

`scanPackageForInitLI`关键原样片段：

```java
final boolean newPkgVersionGreater = pkgAlreadyExists
        && parsedPackage.getLongVersionCode() > pkgSetting.getVersionCode();
final boolean newSharedUserSetting = pkgAlreadyExists
        && (initialScanRequest.mOldSharedUserSetting
        != initialScanRequest.mSharedUserSetting);
final boolean isSystemPkgBetter = scanSystemPartition && isSystemPkgUpdated
        && newPkgChangedPaths && (newPkgVersionGreater || newSharedUserSetting);
```

shared UID 变化可以绕过单纯的版本高低比较；这时会新建扫描 setting/appId，上面表格里“保留 U”或“安全继承数据”的结论就不能套用了。该胜出分支用 cleanUpResources 清代码，不是调用通用卸载函数去销毁用户数据。

## 新增/消失/扫描失败场景

| 场景 | 处理与边界 |
|---|---|
| 新system同名普通data、签名/lineage不兼容 | 前置deletePackageLIF flags0清旧app数据/设置，再扫描system；不是任意同名继承 |
| 同上兼容且factory大于data | 清data代码、保数据基础、启用system，身份变化另看 |
| 同上兼容且factory不大于data | 保存factory并隐藏其active，data扫描成updated-system |
| 原system消失且无data更新/factory副本 | 清包数据和Setting/appId关联 |
| factory消失但有可扫描data更新 | 移除D、data重扫为普通app，撤system/privileged来源；正常同身份不主动清数据 |
| factory消失且data也缺失/失败 | 最终Setting无live package，清数据/Setting |
| factory在，better data未出现/失败 | checkExistingBetterPackages启用factory重扫；该函数不按factory较低直接清业务数据 |
| active Setting意外丢失但D仍在 | 修不一致D后重建，不能保证旧身份/用户状态继承 |
| 路径在但旧包名不在 | disabledPkg.getPkg为空也可判factory消失；文件存在不等旧package存在 |

无效 data 解析/扫描的代码清理，和上表里那些私人数据动作是不同步骤。不要因为最后恢复了 factory，就自动套用“卸载系统更新”的清数据规则。

## 签名/分区/身份变更

新增 system 包碰上已有普通 data 包时，前置资格看两件事：新签名对旧签名具备 INSTALLED_DATA 能力，或者旧签名对新签名具备 ROLLBACK 能力。不兼容时有明确的清旧数据路径。

系统目录扫描还有一条“签名变化也保 data”的特殊信任路径；ReconcilePackageUtils 的 isSystemPackage 判断依据是**PARSE_IS_SYSTEM_DIR**（是不是从系统目录扫描来的），不是包的 isSystem 布尔值。data 版 updated-system 不会因此享受目录扫描的宽容；shared UID 本次 boot 的一致性也仍有检查。这条特殊路径不能推广给普通安装者，变成“任意换签也保数据”。

严格预装签名检查配置还会重新采集当前 factory 的签名，用来校验 data 包；updated-package 并不持久化全部 factory 签名，“未知 disabled SigningDetails”和“强制重采”的规则也有区别，所以不能说每个预装包每次 boot 都执行完全相同的强检查。

分区/privileged 移动按新镜像的扫描来源更新；data 版继续胜出时，继承的是本次 factory 刷新后的来源，不是永久保持上次 OTA 的属性。权限、seinfo 和 ABI 规则也要重新协调，保数据不等于授权/标签永远不变。

## 哪些用户installed/enabled？

| 路径 | 用户状态 |
|---|---|
| 既有system正常OTA、稳定shared UID/appId | 复制或复用setting，installed/enabled/组件overrides保留 |
| 普通Session更新 | 目标用户installed设true，enabled可按请求策略重置 |
| 普通data被新增system同名吸收 | 特定非system→system/路径变/无D转换会令所有现有用户installed=true、清卸载原因；enabled仍复制，即使factory较旧最终隐藏也可能发生 |
| 真正新preload | 初始默认installed，再由用户类型allowlist、hiddenUntilInstalled和配置模式调整 |
| OTA用户类型审核 | 改为未安装主要针对firstBoot或真正新增包；恢复原未安装还看USER_TYPE卸载原因 |
| shared UID变化导致新Setting | 不保证旧用户状态继承 |

扫描前已经存在的普通 data 同名包记录在 mExistingPackages 里，它不是 OTA 真正新增的包；不能用“新用户类型名单会把它卸掉”来解释所有转换。**包扫描、默认状态、用户类型审核是三件事，不是一次面向所有用户的 PackageInstaller session。**

# 卸载系统更新与数据回退

## 恢复factory不是同一条OTA仲裁路径

`DeletePackageHelper.deleteInstalledSystemPackage`原样摘录：

```java
if (disabledPs.getVersionCode() < deletedPs.getVersionCode()
        || disabledPs.getAppId() != deletedPs.getAppId()) {
    // Delete data for downgrades, or when the system app changed appId
    flags &= ~PackageManager.DELETE_KEEP_DATA;
} else {
    // Preserve data by setting flag
    flags |= PackageManager.DELETE_KEEP_DATA;
}
try (PackageManagerTracedLock installLock = mPm.mInstallLock.acquireLock()) {
    deleteInstalledPackageLIF(deletedPs, USER_ALL, true, flags, allUserHandles,
            outInfo, writeSettings);
}
```

| factory与update关系 | 数据结果 |
|---|---|
| factory低于update | 强制去KEEP，清私人数据，即使调用者想KEEP |
| factory不低且appId相同 | 强制KEEP，保私人数据基础 |
| appId改变 | 强制去KEEP，不论版本 |

所以 factory10/update20、或 OTA 后 factory15/update20，卸载更新都会清数据；只有 factory20/update20 且 appId 相同才保。**不能把“OTA factory30 替换 data20 时保数据”推成“所有回 factory 的操作都保数据”。**

恢复走 restoreDisabledSystemPackageLIF/installPackageFromSystemLIF；正常删除路径会保存 installed 用户集合和 enabled 状态，恢复后按用户传播/还原，不会因为清了私人数据就让所有用户自动启用。

## Package/Settings持久化不是一个全盘事务

packages.xml 保存的是 active 包、代码、版本、appId/shared UID、签名/来源和 VersionInfo；factory 副本以 updated-package 的形式记在 disabled-system map 里，不是用户把 app 设成 enabled=false。

用户侧的 package-restrictions 保存用户状态和数据 inode。写全局 Settings 和写用户 restrictions 的执行/后台边界不同；Settings.writeLPr 碰到 IOException 时，可能只是记录 failWrite、当前变化在重启时丢失，不保证统一转换成安装失败的结果。Session 的 sealed 记录和包 Settings 的写入也是两个独立机制。

所以 STATUS_SUCCESS 不能等价于“跨所有文件、业务数据与断电状态的强原子事务”。正常设计仍应让可预测的错误尽量提前发现，并依靠合法状态恢复；不能宣称任何失败都能恢复所有旧用户数据。

# OTA、staged、Rollback与ART的边界

## 系统OTA与A/B、Virtual A/B

UpdateAttempterAndroid::ApplyPayload 设置 source/target slot，经 DynamicPartitionControlAndroid::PreparePartitionsForUpdate 处理目标分区，执行 payload 与 postinstall；完成后设置 active boot slot。写这些系统分区是更新引擎的事，PMS 不负责。

Virtual A/B 的 snapshot/COW 只针对 payload 的目标系统分区，用不用还看设备/payload 的能力。COW 放在 data 上，不代表所有 userdata 都被快照了。正常非 wipe 的 OTA 通常保留 userdata；powerwash_required、恢复出厂和厂商脚本是明确的例外，具体策略未实测。

SnapshotManager目标范围的原样摘录：

```cpp
    for (auto* target_partition : ListPartitionsWithSuffix(target_metadata, target_suffix)) {
        cow_creator->target_partition = target_partition;
        cow_creator->update = nullptr;
        auto iter = partition_map.find(target_partition->name());
        if (iter != partition_map.end()) {
            cow_creator->update = iter->second;
        } else {
            LOG(INFO) << target_partition->name()
                      << " isn't included in the payload, skipping the cow creation.";
            continue;
        }
```

这是原文局部，不是全函数。系统 slot 回退不能保证应用 DB 同步回退；旧系统/旧 PMS 重新选择代码之后，仍可能面对新 schema 的数据库。

## staged/APEX与checkpoint

- stageDir/OriginInfo.mStaged：只是文件已暂存，不是重启后安装。
- SessionParams.isStaged：安排下次重启后安装；setInstallAsApex 与 isStaged 也不完全等价，因为存在 rebootless APEX。
- PackageSessionVerifier/ApexManager/StagingManager 三者协调 ready、重启激活和 session 恢复。
- restoreSessions 的 isDeviceUpgrading 分支会让 fingerprint 变化后的旧 staged sessions 失败；不能把系统 OTA 当成继续同一个普通 staged 安装。
- 支持 checkpoint 时，endVerification 可以 startCheckpoint；失败时 abortCheckpoint/abortChanges 可能涉及 userdata 回退。**注意这是条件性机制：不是 Virtual A/B 的系统分区 snapshot，也不保证每次 OTA 都备份全部业务数据**。

## 流程5：定向代码回滚与数据策略

::: {.diagram caption="系统槽回退、staged checkpoint与应用Rollback数据策略不能混成一份全盘备份"}
```mermaid
flowchart TB
    U["更新 / 回退需求"] --> O["系统OTA slot / Virtual A-B<br/>目标系统分区"]
    U --> S["PackageInstaller staged<br/>支持时文件系统checkpoint"]
    U --> R["启用并合格的RollbackManager"]
    R --> C["备份旧代码<br/>commit回装旧代码session"]
    R --> D{"APK data policy"}
    D -->|"RESTORE"| B["按包/user/CE-DE备份<br/>回滚时恢复"]
    D -->|"WIPE"| W["不备份<br/>回滚清目标应用数据"]
    D -->|"RETAIN"| K["不备份<br/>旧代码面对当前数据"]
    B --> L["CE锁定时pending backup/restore<br/>解锁后按条件兑现"]
    O -.-> N["不保证业务DB同版本回退"]
    S -.-> N
    K -.-> N
```
:::

| 步骤 | 方法/调用点 | 边界 |
|---|---|---|
| 启用 | RollbackManagerServiceImpl.enableRollbackForPackageSession | ENABLE_ROLLBACK、安装者资格、目标包/模块、已有版本等 |
| 代码备份 | Rollback.enableForPackage → RollbackStore.backupPackageCodePath | 备份旧代码，不等于数据备份 |
| 数据快照 | snapshotAndRestoreUserData → Rollback.snapshotUserData → AppDataRollbackHelper | ENABLING/RESTORE等条件，按包/user/flags |
| 数据恢复 | restoreUserDataForPackageIfInProgress → Installer/installd或APEX路径 | 按策略恢复、清或保；CE可能pending |
| 代码回装 | Rollback.commit | downgrade multi-package session，原staged则回滚也staged |

APK策略原样片段：

```java
                switch (packageRollbackInfo.getRollbackDataPolicy()) {
                    case PackageManager.ROLLBACK_DATA_POLICY_WIPE:
                        mInstaller.clearAppData(null, packageRollbackInfo.getPackageName(),
                                userId, flags, 0);
                        break;
                    case PackageManager.ROLLBACK_DATA_POLICY_RESTORE:

                        mInstaller.restoreAppDataSnapshot(packageRollbackInfo.getPackageName(),
                                appId, seInfo, userId, rollbackId, flags);
                        break;
                    default:
                        break;
                }
```

Rollback 不是对所有安装默认开启；管理者资格、模块/allowlist、状态等都有门槛。APK 快照是对选定包/user 的目录操作，不理解业务 schema。CE 锁定时先记录 pending，解锁时再阻塞兑现；如果从备份到恢复一直没解锁且 CE 未变，有取消 pending 备份或跳过恢复的分支。

APEX 不照搬 APK 的 native 链路：部分 CE 操作经 ApexManager；rebootless APEX 只支持 RETAIN；当前 APEX 的 CE WIPE 还有未完整实现的边界。不能把 APK 的策略矩阵无条件套到所有 APEX 上。

## ART执行产物

当前启动/OTA链经PMS.updatePackagesIfNeeded → DexOptHelper.performPackageDexOptUpgradeIfNeeded → ArtManagerLocal.onBoot → dexoptPackages → ART DexoptHelper/Dexopter → artd。

firstBoot、BOOT_AFTER_OTA、BCP APEX 变化等会触发不同的理由和包选择；一个包是否进入集合、是否真的需要 dexopt 都还有条件。OatFileAssistant::GivenOatFileStatus 检查 dex/BCP/boot-image/APEX 版本/class-loader context 等；APK 自己没改，也可能因为依赖变化而失效。

所以既不能说每次 OTA 都全量重编译所有包，也不能把旧的 Installer.dexopt 写成本版本主链。PreRebootDexoptJob 提供条件性的预重启优化，具体外部调度与设备开关未全面核验。

profiles、OAT/ODEX/VDEX/ART image是执行/优化状态；合并、清理、重建不是业务DB快照或迁移。

# 🛠️ 应用、API与数据兼容

## API范围和结果

| API/状态 | 含义 |
|---|---|
| PackageInstaller.create/openSession | 普通SDK会话入口，仍校验身份/用户/策略 |
| Session.openWrite + 流write/fsync | 公共写入方式；Session.write(PFD)不是SDK36公开接口 |
| Session.commit(IntentSender) | 提交异步处理，先关闭全部写入流 |
| STATUS_PENDING_USER_ACTION | 后续用户交互，不是最终成功/失败 |
| 普通STATUS_SUCCESS | 普通非staged最终结果，不证明应用DB运行成功 |
| staged接收/ready/applied | 不代表commit回调时新代码已激活 |
| REQUEST_INSTALL_PACKAGES | 来源安装能力/用户流程，不等于静默安装 |
| INSTALL_PACKAGES/更新管理资格 | 独立管理路径与限制，不因自设params自动获得 |

正常商店想免用户操作更新，还受更新所有者、来源/self 关系、目标 SDK、限流和策略的约束；而且应始终能处理用户确认的情况。targetSDK≥35 时，commit 的 IntentSender 不能来自 immutable PendingIntent，推荐用显式接收组件的 mutable PendingIntent。

## 示例1：提交单APK，不执行实际安装

示例用 SDK36 公共 API，常规 imports 略；应在工作线程调用。InputStream 由调用方关闭，statusReceiver 用合规的显式接收端构造。返回的 id 只是 Session ID，要读回调里的 EXTRA_STATUS 才能判断结果。split APK 应分别写入同一个 Session；知道长度时宜传正确长度。

```java
static int submitApk(Context context, InputStream apk,
        IntentSender statusReceiver) throws IOException {
    PackageInstaller pi = context.getPackageManager().getPackageInstaller();
    PackageInstaller.SessionParams params = new PackageInstaller.SessionParams(
            PackageInstaller.SessionParams.MODE_FULL_INSTALL);
    int id = pi.createSession(params);
    try (PackageInstaller.Session session = pi.openSession(id)) {
        try (OutputStream out = session.openWrite("base.apk", 0, -1)) {
            byte[] buffer = new byte[64 * 1024];
            int count;
            while ((count = apk.read(buffer)) != -1) {
                out.write(buffer, 0, count);
            }
            session.fsync(out);
        }
        session.commit(statusReceiver);
        return id;
    } catch (IOException | RuntimeException e) {
        try { pi.abandonSession(id); }
        catch (RuntimeException cleanup) { e.addSuppressed(cleanup); }
        throw e;
    }
}
```

收到 PENDING_USER_ACTION 后，读取 Intent.EXTRA_INTENT 按前台/用户流程继续，不要伪装成静默成功。staged session 还要看 ready/applied，不能沿用普通安装的成功语义。

## 流程6：业务数据库由应用打开时迁移

::: {.diagram caption="SQLite数据库版本与APK版本不同；默认降级拒绝打开，不自动清表"}
```mermaid
flowchart TB
    A["应用getWritable/ReadableDatabase"] --> B["getDatabaseLocked / onConfigure"]
    B --> C{"DB version与helper目标"}
    C -->|"0"| N["onCreate：完整当前schema"]
    C -->|"旧版较低"| U["onUpgrade：应用迁移"]
    C -->|"已有版本较高"| D["onDowngrade<br/>默认抛SQLiteException"]
    C -->|"相同"| O["正常打开"]
    N --> T["事务成功才setVersion/提交"]
    U --> T
    T --> O
    D -.-> E["需应用预先设计兼容/恢复<br/>PMS保文件不等于能读取"]
```
:::

| 步骤 | 方法 | 原理 |
|---|---|---|
| 打开 | SQLiteOpenHelper.getWritableDatabase/getReadableDatabase/getDatabaseLocked | 实际运行时打开，不在PMS安装步骤里 |
| 配置 | onConfigure | 应用配置连接 |
| 版本差异 | onCreate/onUpgrade/onDowngrade | 比较db.getVersion与helper目标版本，不看APK versionCode |
| 提交 | getDatabaseLocked中的事务/setVersion | 迁移成功才提交新DB版本；异常回滚 |

默认onDowngrade原样：

```java
    public void onDowngrade(SQLiteDatabase db, int oldVersion, int newVersion) {
        throw new SQLiteException("Can't downgrade database from version " +
                oldVersion + " to " + newVersion);
    }
```

普通 public 构造器不会默认删除旧 DB；内部 minimum-supported-version 等特殊分支不能当成默认行为。只读连接也完成不了必要的迁移。

## 示例2：应用v1→v2数据库迁移

v1 只有 _id/body，v2 加了 tag；onCreate 直接建完整的 v2 表结构，onUpgrade 只迁移旧数据。子类继承默认的拒绝降级行为，不 DROP 表。示例未运行，不代表业务迁移设计已测试。

```java
import android.content.Context;
import android.database.sqlite.SQLiteDatabase;
import android.database.sqlite.SQLiteOpenHelper;

public final class NotesDb extends SQLiteOpenHelper {
    public NotesDb(Context context) { super(context, "notes.db", null, 2); }

    @Override public void onCreate(SQLiteDatabase db) {
        db.execSQL("CREATE TABLE notes (_id INTEGER PRIMARY KEY, body TEXT NOT NULL,"
                + " tag TEXT NOT NULL DEFAULT '')");
    }

    @Override public void onUpgrade(SQLiteDatabase db, int oldVersion, int newVersion) {
        if (oldVersion < 2) {
            db.execSQL("ALTER TABLE notes ADD COLUMN tag TEXT NOT NULL DEFAULT ''");
        }
    }
}
```

使用时通过 getWritableDatabase 打开，并在 finally 里关闭 helper。即使加的列与旧 SQL 兼容，旧 helper 也可能因为数据库版本更高而拒绝打开；有回退需求时，应预先设计兼容读、受控的降级迁移，或正确的数据恢复。

## 真实使用场景与替代方案

| 场景 | 真实使用者 | 不能替代什么 |
|---|---|---|
| 新装/更新APK | PackageInstallerSession、InstallingSession、InstallPackageHelper | 业务DB成功运行 |
| OTA选active版本 | InitAppsHelper、scanPackageForInitLI | 普通Session所有规则或全数据恢复 |
| 用户启动/解锁 | UserManagerService、UserDataPreparer、AppDataHelper | 任意锁定CE遍历/删除 |
| 系统更新卸载 | DeletePackageHelper.deleteInstalledSystemPackage | OTA高版本factory替data的规则 |
| 定向代码/数据回滚 | Rollback、AppDataRollbackHelper | 每次系统OTA的全userdata快照 |
| 产物重建 | ArtManagerLocal、artd | 私有DB迁移/备份 |

不要以清全部数据代替兼容设计，不以全局chown代替身份合法迁移，不以APK文件存在或单个返回码代替安装状态，也不以ART编译成功代替业务数据恢复。

## 常见坑与只读排障

| 现象 | 核对方向 |
|---|---|
| OTA后仍用旧data更新版 | factory/data longVersionCode、严格>、disabled setting与签名/身份 |
| 卸载system更新后数据丢 | factory是否较低或appId变化，deleteInstalledSystemPackage去KEEP规则 |
| OTA系统同名新增后用户状态变化 | 非system→system转换与pre-existing包/用户类型审核 |
| data保留但APP打不开 | active代码、DB版本/schema、权限/标签和业务兼容 |
| 目录突然重建 | createAppData owner/restorecon等准备失败、完整storage flags恢复，不先猜SQLite |
| 锁定用户没有CE准备 | 用户running/unlocked/prepared条件，不把不可读当丢失 |
| KEEP未安装包被说成孤儿 | Setting/dataExists/inode与storage合法性 |
| Session commit后未生效 | sealed/mCommitted/用户操作/staged/最终结果不同 |
| 安装失败仍有副作用 | rename/数据/缓存在提交前可发生，失败不全盘强事务 |
| OTA后编译耗时 | boot reason、依赖有效性、选包/必要性与预重启开关 |

只读设备示例，本次未执行：

```text
adb shell pm path <package>
adb shell dumpsys package <package>
adb shell cmd package list packages -u
adb shell dumpsys rollback
adb shell getprop ro.boot.slot_suffix
adb shell ls -ldZ /data/user_de/0/<package>
```

排查时应把这些信息关联起来看：active 路径与 longVersionCode、factory 记录、appId/shared UID、签名、每用户 installed/enabled/inode、实际 flags/CE 状态、Session 及 rollback 状态。ART 和 Session 命令以设备上 cmd package 的帮助为准；部分目录需要授权调试权限，不要为了诊断去清数据或改 owner。slot 属性不适用时可能为空，不能单凭它推定 OTA 失败。

# 🤔 苏格拉底提问：检验处理边界

## 基础检验

**Q1 [概念澄清/L1]**：APK版本、PMS包状态版本、SQLite版本与ART有效性是一回事吗？

<details>
<summary>💡 参考思路</summary>

不是。代码仲裁/降级校验看APK longVersion/revision等；PMS记录包身份和用户；SQLite看应用helper定义的DB版本；ART按执行依赖和产物类型判断。一个成功不证明其他成功。

</details>

**Q2 [假设探查/L2]**：factory与data版本相等，OTA一定选factory并保所有用户状态吗？

<details>
<summary>💡 参考思路</summary>

正常已有updated-system、身份稳定的分支用严格大于，相等仍data胜且D刷新；身份变化、新增system碰普通data与普通Session更新有不同规则，不能外推所有用户字段都保。

</details>

## 进阶追问

**Q3 [因果追问/L3]**：若省略签名/身份校验，只凭同包名就复用旧数据会怎样？

<details>
<summary>💡 参考思路</summary>

可能把私人数据交给不可信代码/错误UID。普通Session、系统目录扫描特例、新system碰普通data前置门不同；native目录owner检查也不是完整包授权，失败恢复还可能清数据。不能用全局chown解决包身份错误。

</details>

**Q4 [边界测试/L4]**：用户CE锁定或包已KEEP卸载，可把查不到/未installed目录当孤儿删除吗？

<details>
<summary>💡 参考思路</summary>

不能。CE prepared/unlocked是前提；KEEP包可以dataExists且有inode。assertPackageStorageValid还有包/卷/storage条件；锁定CE错误reconcile有阻止误清保护，不是一次全用户清扫。

</details>

**Q5 [关联迁移/L5]**：OTA factory30替data20与卸载data20回factory10为何数据不同？

<details>
<summary>💡 参考思路</summary>

前者版本仲裁分支clean代码资源，不调用private data destroy；后者按factory降级/appId条件强制去KEEP。看到最后都用factory，不能推断执行同一种清理规则。

</details>

## 思想实验 🧪

应用在新系统将DB1迁到2，随后系统槽回退。旧系统可能重新选择factory或仍有data更新版。代码能启用且所有DB文件还在，是否一定启动成功？若回滚策略是RETAIN、RESTORE或WIPE，分别意味着什么？

<details>
<summary>💡 参考思路</summary>

先判断active代码、身份与设置，再判断DB版本。旧helper默认拒绝更高DB版本；槽snapshot不保证备份业务DB。RETAIN让旧代码面对当前格式，RESTORE需提前合格快照及CE兑现，WIPE清目标数据且需应用容忍重建；三者不能合并为“保数据回退”。

</details>

## 终极问题 🏆

**Q6 [反向论证/L6]**：只要OTA保data且安装有commit，是否无需兼容与失败恢复设计？

<details>
<summary>💡 参考思路</summary>

不是。预提交已经有目录/缓存副作用，Settings/用户文件/恢复/应用执行不是一笔全盘事务；owner、用户锁定、显式wipe、特殊清理与DB格式均有边界。成功安装、保留字节、恢复历史数据、schema迁移和ART重建是不同结果，需要可验证的兼容、备份与范围明确的恢复策略。

</details>

# 🗺️ 知识地图

## 一句话总结

> 安装与OTA分析先确定哪个代码版本和身份/用户状态生效，再确定哪些数据范围被保留、清理、恢复或迁移；“保留data”不是万能兼容保证。

## 核心要点（记住这3点）

1. **分对象**：APK、PMS状态、DE/CE业务数据、ART产物。
2. **分路径**：普通安装、OTA扫描、卸载更新、staged/checkpoint、slot回退与RollbackManager。
3. **分结果**：保留、清除、恢复、schema迁移、缓存重建不能互换。

## 延伸学习

- [权限管理架构](android-permission-security-architecture.html)：身份、签名、系统属性、allowlist与MAC标签，数据保留不保证授权状态不变。
- [应用启动全流程](study/04_Android_应用启动全流程.html)：安装完成到真实进程/Activity/DB运行仍有生命周期。
- 深入方向：安装并发与异常恢复、shared UID迁移、存储user serial/inode、staged/APEX状态、数据库前后向兼容与定向回滚测试。
- 实践建议：在授权测试环境分别观测factory/data相等、较高、移除、用户锁定、回退；只读关联代码/状态/dataflags/DB版本后再设计安全操作，不先清全数据。

# 源码路径参考

| 主题 | 标准相对路径/关键定位 |
|---|---|
| API/Session | `frameworks/base/core/java/android/content/pm/PackageInstaller.java`；`pm/PackageInstallerService.java`、`pm/PackageInstallerSession.java` |
| 安装阶段 | `pm/InstallingSession.java`、`pm/InstallPackageHelper.java`、`pm/ScanPackageUtils.java`、`pm/ReconcilePackageUtils.java`、`pm/PackageHandler.java`、`pm/PackageFreezer.java` |
| 校验 | `pm/PackageSessionVerifier.java`、`pm/VerifyingSession.java`、`pm/PackageManagerServiceUtils.java` |
| 设置/用户 | `pm/Settings.java`、`pm/PackageSetting.java`、`pm/pkg/PackageStateInternal.java`、`pm/pkg/PackageUserStateImpl.java`、`pm/UserSystemPackageInstaller.java` |
| 启动/仲裁 | `pm/PackageManagerService.java`、`pm/InitAppsHelper.java`；`frameworks/base/core/java/android/content/pm/PackagePartitions.java` |
| 删除/代码清理 | `pm/DeletePackageHelper.java`、`pm/RemovePackageHelper.java`、`pm/StorageEventHelper.java` |
| 数据范围/创建 | `pm/AppDataHelper.java`、`pm/Installer.java`、`pm/UserManagerService.java`、`pm/UserDataPreparer.java` |
| native目录/快照 | `frameworks/native/cmds/installd/InstalldNativeService.cpp`、`frameworks/native/cmds/installd/utils.cpp`；`system/core/libcutils/fs.cpp` |
| OTA目标 | `system/update_engine/aosp/update_attempter_android.cc`、`system/update_engine/aosp/dynamic_partition_control_android.cc`、`system/update_engine/payload_consumer/postinstall_runner_action.cc`；`system/core/fs_mgr/libsnapshot/snapshot.cpp` |
| staged/回滚 | `pm/StagingManager.java`；`rollback/RollbackManagerServiceImpl.java`、`rollback/Rollback.java`、`rollback/AppDataRollbackHelper.java`、`rollback/RollbackStore.java` |
| ART入口 | `pm/DexOptHelper.java`；`art/libartservice/service/java/com/android/server/art/ArtManagerLocal.java`、`art/libartservice/service/java/com/android/server/art/Dexopter.java`、`art/libartservice/service/java/com/android/server/art/PreRebootDexoptJob.java` |
| ART有效性/路径 | `art/runtime/oat/oat_file_assistant.cc`、`art/artd/path_utils.cc` |
| SQLite应用schema | `frameworks/base/core/java/android/database/sqlite/SQLiteOpenHelper.java` |

## 变更记录

| 日期 | 版本 | 说明 |
|---|---|---|
| 2026-11-17 | v1.0 | 初稿：安装真实阶段与预提交数据/dexopt、四类状态、严格factory/data仲裁、签名/身份/用户例外、DE/CE严格准备与范围恢复、卸载系统更新、staged/checkpoint/Rollback及ART、应用SQLite兼容、SDK示例与只读排障 |
| 2026-11-27 | v1.1 | 语句改写：拆长句、补主语，提升可读性；事实与结构不变 |
