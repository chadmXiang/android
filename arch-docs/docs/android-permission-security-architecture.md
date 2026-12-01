---
title: "Android 权限管理架构设计与实现：Permission、应用身份、AppOps 与 SELinux"
date: "2026-11-27"
summary: "Android 权限管理不是一张权限等级表：它按每条访问路径分别验证调用身份、应用授权、操作策略和资源约束。本文把普通/system/privileged APK、签名、UID/PID/GID、运行时权限、AppOps、Binder 身份、SELinux 标签与策略分开讲清，再解释授予、检查、进程建立和代理访问的真实实现。"
status: "评审中"
version: "v1.1"
author: "我"
---

::: {.callout .info}
**源码基线**：Android 16。按该版本当前权限后端与标签选择实现核对，厂商树的界面、包级策略和进程终止例外单列，不当作通用规则。源码 public、SDK public、隐藏／Test API和系统管理权限是不同概念。

**定位约定**：Java 使用 `类.方法`，C++ 使用 `类::方法`或已注明文件的函数名，Kotlin使用对应类／方法。`pm/` = `frameworks/base/services/core/java/com/android/server/pm/`；`access/` = `frameworks/base/services/permission/java/com/android/server/permission/access/`；`wm/` = `frameworks/base/services/core/java/com/android/server/wm/`；`policy/` = `system/sepolicy/`。其他源码路径使用标准相对路径。

本轮只核对源码，未更改应用授权、文件权限、SELinux状态或设备属性。设备实际flags、加载后的合并policy、进程／目录标签及示例运行结果未验证；具体内核file/Binder hook未逐个核对，相关图只表示架构边界，不填猜测符号。
:::

# 背景、目标与非目标

**目标**：回答“应用能做什么、为什么被拒绝、检查发生在哪里、怎样按最小权限设计接口”。覆盖应用Permission、system／privileged APK、签名、UID/PID/GIDs、AppOps、Binder和SELinux。

**非目标**：不罗列全部平台权限，不给出关闭SELinux／扩大全局allow／改变UID的绕过步骤，也不把一个具体车型的策略当成所有Android实现。SELinux验证工具、完整内核hook、硬件安全和数据加密只列边界。

核心设计不是“普通app < system app < priv-app < root”的单一等级，而是**多个身份和访问控制维度共同约束实际路径**。

# 🧱 第一性原理拆解：权限架构

## 一句话定义

> Android 权限管理在确认调用者身份后，按访问路径检查应用授权、操作策略和资源访问约束。请求权限不等于获准使用；安装属性、签名、UID、Permission状态、AppOps和SELinux context不能合并成一张权限等级表。

## 它解决什么问题？

应用需要访问设备、用户数据与系统服务，但安装完成或预装不应意味着无限权限。用户授权要有意义，后台／隐私限制要及时生效；即使原生代码不走Java API，或服务代理资源访问，也需要限制实际进程。

只看文件owner，无法表达每个业务API的能力；只看Manifest，原生资源与服务进程仍可能越界；只看SELinux域，无法替代每个方法的用户同意、具体操作和前后台状态。多层机制相互补充，但并不意味着每层完全独立存储或每条API走同一流水线。

## 基本事实（First Principles）

1. **声明与结果不同**：`uses-permission`只是请求，实际授权还依赖保护级别、签名、策略、用户及状态。
2. **身份不是一个字段**：包名、证书、安装属性、Android user/appId、Linux UID/GIDs、PID及SELinux context有不同用途。
3. **能力与当次操作不同**：拥有permission bit，不代表AppOps、前后台、隐私、资源可用性等条件都通过。
4. **请求者与操作者可能不同**：应用调用服务时，底层文件、属性或HAL操作可能由服务／daemon进程执行。
5. **控制粒度不同**：业务权限、进程文件隔离、域/type操作与审计不能互相替代；状态变化和执行检查还跨多个线程／进程。

## 从零重建

1. 用UID等可信身份关联请求者，而不是相信传入的包名／UID字符串。
2. 把权限定义与请求写进Manifest，由包管理与授权策略记录状态。
3. 对用户敏感能力支持运行时授权，并对具体使用施加AppOps等操作策略。
4. 创建进程时设置UID/GIDs和SELinux身份，使原生操作也受约束。
5. 服务入口先核原始caller，再决定是否以服务身份工作；资源检查针对实际操作者。
6. 撤销、固定flags、跨用户、进程生命周期、持久化与审计分别协调，不能以一个granted或一个返回值替代全部状态。

::: {.callout .ok}
**诊断五问**：谁请求？哪种授权状态？哪条访问路径？实际谁操作资源？哪一层以什么主体/对象/动作拒绝？不要先按“系统app应该有权限”下结论。
:::

# 🎓 费曼讲解：工牌、办事许可与门锁

## 生活类比

把Android看成办公楼：UID是身份编号，PID是这次工作的编号；Permission是办事许可，AppOps是当次是否允许使用及使用记录，SELinux域是岗位可接触资源的范围。

system／privileged、平台签名像来源与组织信任：它们影响资格，但不是同一张万能工牌。应用委托系统服务办事时，服务先检查申请人；真正进资源房间的可能是服务员工，门锁检查的是该员工。

::: {.callout .warn}
**类比局限**：不同包可以共享UID；AppOps的部分runtime模式从权限状态派生，不是完全独立许可表。SELinux的user字段也不是Linux UID或Android userId。不同服务和资源走不同检查路径。
:::

## 通俗解释

“我是预装应用”只说明包管理的安装属性；“我使用平台证书”说明签名信任；“我运行在UID1000”说明Linux身份；“我在system_app域”说明MAC身份。这些事实不能相互替换。

例如应用请求录音权限，用户同意后仍可能被麦克风隐私限制；应用能找到Power服务，也不代表能调用重启；有REBOOT应用权限，也不等于应用进程可以直接写控制重启的属性。

## 🔴 难点标记

1. **名字相近但层次不同**：system APK、system UID、system_app域、system_server域不是同一种“系统身份”。
2. **privileged有三个含义**：权限保护flag、APK安装属性、priv_app域不是同一个字段。
3. **Binder是线程caller视角**：clearCallingIdentity不改变Linux UID或SELinux域，但会影响后续本地检查。
4. **授权状态与操作结果不同**：AppOps可返回静默拒绝；权限后端查询与带快捷路径的上层helper也不必完全相同。

# 🏗️ 架构设计：身份、授权、操作与资源

## 组成与职责

| 组件 | 职责 | 关键符号 |
|---|---|---|
| APK解析与扫描 | 定义／请求、签名与安装属性 | `ParsingPackageUtils.parsePermission/parseUsesPermission`、`ScanPackageUtils.applyPolicy` |
| PackageSettings | appId、系统包历史、更新与共享身份 | `Settings.registerAppIdLPw`、`AppIdSettingMap.acquireAndRegisterNewAppId` |
| SystemConfig | 系统授权配置、allowlist、GIDs和指定UID权限 | `SystemConfig` 的privapp/signature/default相关配置 |
| Permission façade | Binder查询、管理与数据检查入口 | `PermissionManagerService`、`PermissionCheckerService` |
| 现代授权后端 | 权限状态、grant/revoke和策略 | `AccessCheckingService`、`PermissionService`、`AppIdPermissionPolicy` |
| PermissionController | 用户界面和受控授权管理 | `GrantPermissionsActivity`、`GrantPermissionsViewModel`、`KotlinUtils` |
| AppOps | 操作模式、访问记录、UID状态和附加限制 | `AppOpsService`、`AppOpService`、`AppOpsUidStateTrackerImpl` |
| 进程建立 | UID/GIDs/seInfo传递与specialization | `ProcessList.startProcessLocked`、`Process.start`、`ZygoteProcess.start` |
| MAC身份选择 | signer→seinfo→进程域／数据type/range | `SELinuxMMAC.getSeInfo`、`seapp_context_lookup` |
| 服务与资源约束 | caller守卫、find/call、资源访问 | TaskOrganizer/Location/Power服务、servicemanager、init与内核DAC/SELinux |
| 状态持久化 | 系统与用户AccessState | `AccessPersistence`、Binary XML、AtomicFile |

## 信任边界与实际操作者

::: {.diagram caption="原始应用与服务执行身份分开；不同访问路径适用不同检查集合"}
```mermaid
flowchart TB
    A["应用 A：UID A / domain A"] --> B["Binder 服务入口<br/>可信 caller + 参数归属"]
    B --> C["应用授权 / 业务规则<br/>数据归属与 AppOps（适用时）"]
    C --> S["服务进程执行<br/>UID B / domain B"]
    S --> R1["服务/daemon实际资源访问<br/>以该进程身份接受约束"]
    A --> D["应用直接原生访问"]
    D --> R2["以 UID A / domain A<br/>接受资源约束"]
    R1 --> K["DAC / SELinux / 其他适用条件"]
    R2 --> K
    P["Permission flags"] --> C
    P --> O["AppOps部分runtime模式<br/>由权限状态派生"]
    O --> C
    F["签名 + 安装属性 + 配置"] --> P
```
:::

这张图不是所有 API 都必经的一条 pipeline。已拿到 Binder handle 的可以不再 find；直接文件操作不会自动经过 Java 权限服务；属性和服务发现还包含用户空间的 SELinux 检查。系统服务也不会把原应用的 Linux UID 自动带到每个底层资源操作上。

## 身份维度

| 维度 | 说明 | 不能据此推断 |
|---|---|---|
| packageName | 已安装包名称，须与可信UID等信息关联 | 客户端传入字符串就证明身份 |
| SigningDetails | 当前/历史证书与信任能力 | 平台签名就变成UID1000或拥有全部危险权限 |
| isSystem/isPrivileged | 可信扫描和系统包历史属性 | 任意Manifest声明或路径字符串可自行获得 |
| userId/appId/UID | 用户分区内的Linux安全主体 | 每个包只对应一个PID，或同UID包彼此隔离 |
| PID | 当前进程实例 | 可长期硬编码用于授权，或Binder PID永远非0 |
| GIDs/capabilities | Linux组与特权操作条件 | 一项Permission一一对应一个组／全部原生能力 |
| seinfo | SELinux选择输入 | 已是完整进程context或直接等于domain |
| SELinux context | 安全user、role、type/domain与level | 与普通/system/priv APK一一对应 |
| Permission/AppOps状态 | 用户/appId/device与操作条件等 | 一次查询成为永久访问许可 |

## 关键设计决策

| 决策 | 替代方案 | 原因 | 代价/边界 |
|---|---|---|---|
| UID隔离配合细粒度Permission | 只按安装目录分组 | 进程隔离与业务能力粒度不同 | 共享UID削弱包间隔离，需维护授权状态 |
| 用户grant配合操作检查 | grant后永久开放 | 前后台、隐私与持续操作需要动态限制 | AppOps与permission可能耦合，不能只看单表 |
| 服务入口授权配合MAC | 只依赖Java或只依赖SELinux | Java知道方法语义，MAC约束实际进程资源范围 | 检查主体、对象和时序必须对齐 |
| 显式系统allowlist | 预装/平台签名默认获得一切新权限 | 限制意外授权与更新新增能力 | 集成时需审核请求、名单和保护类型 |
| caller与服务执行身份分离 | 清身份后按自身权限决定所有请求 | 防止代理越权和错误归属 | 先校验，再按需清身份，异步显式携带可信信息 |
| 现代统一AccessState | 各权限类型零散持久化 | 用明确策略和flags维护授权 | 仍有legacy迁移与异步外部副作用 |

# 应用类型、签名与授权资格

## 普通、system、privileged与平台签名

| 形态 | isSystem | isPrivileged | 平台签名 | 实际授权含义 |
|---|---|---|---|---|
| 普通`/data/app` APK | 通常否 | 通常否 | 独立维度，可是/否 | 普通安装不自动取得signature/privileged能力 |
| 镜像分区`app` APK | 是 | 否 | 独立维度 | system不等于privileged，也不自动授全部dangerous |
| 镜像分区`priv-app` APK | 是 | 是 | 独立维度 | 可进入privileged资格判断，但仍受名单与其他条件 |
| 平台签名APK | 由扫描/历史决定 | 同左 | 是 | 是证书信任维度，不是一种安装目录 |
| updated-system-app | 是 | 按原系统包继承 | 更新签名另行校验 | 活动APK通常在`/data/app`，不能仅凭现路径判成普通新装app |
| system UID APK | 由对应包决定 | 由对应包决定 | 安装/共享资格另校验 | UID、授权状态、上层helper和SELinux域仍应分别查 |

常见预装位置包括`/system/app`、`/system/priv-app`，以及 product/system_ext/vendor 等分区的对应目录；这些是设备镜像里的位置，不是源码目录。一个 APK 实际算哪类，由扫描和 PackageSetting 历史确定，不是运行时移动一下文件就立刻变成另一类。

`InitAppsHelper` 设置 SCAN_AS_SYSTEM/SCAN_AS_PRIVILEGED；`ScanPackageUtils.applyPolicy` 分别应用这些标志；`adjustScanFlagsWithPackageSetting` 恢复更新系统包的系统、privileged 与分区状态。**这些属性不等于 UID1000。**

## protectionLevel：base与flags

| 保护类型 | 当前含义 | 常见真实例子 |
|---|---|---|
| normal | 合格请求一般走安装授权，不是运行时弹窗 | INTERNET含normal/instant属性 |
| dangerous | 运行时授权与兼容/限制规则 | CAMERA、RECORD_AUDIO |
| signature | 静态签名信任与对应附加条件 | 由具体定义方SigningDetails参与判断 |
| privileged flag | 附加flag，不是独立base | MANAGE_USERS为signature/privileged |
| signatureOrSystem | 已弃用base，解析修正为signature/privileged | 不表示所有system APK可直接获得 |

`PermissionInfo.fixProtectionLevel` 负责兼容修正。normal 也不应说成“每次重扫都无条件补授”——现代策略会处理已有的 INSTALL_REVOKED 等状态。此外还有 internal、role、installer、development、OEM、known-signer 及受限权限等分支；本文只解释主要模型，不把它们压成四个互斥等级。

Manifest 里三个角色不同：`permission` 定义能力及保护规则；`uses-permission` 请求能力；组件的`android:permission`要求调用者具备能力。声明了请求、或给服务加了要求，都不等于应用自身获得了授权。

## signature/privileged的准确顺序

当前 `AppIdPermissionPolicy.evaluatePermissionState` 对 signature/internal 的计算，先考虑适用的 privapp gate，再考虑签名与其他 protection flags 的资格。

原样摘录：

```kotlin
                    if (
                        mayGrantByPrivileged &&
                            (shouldGrantBySignature || shouldGrantByProtectionFlags)
                    ) {
                        PermissionFlags.PROTECTION_GRANTED
                    } else {
                        0
                    }
```

这只是同 appId 请求包集合协调中的一个分支，不是完整授权公式，也不是每个 permission 都走这个 gate。**不能简化成“签名相同 OR 放进 priv-app 就行”。**

`checkPrivilegedPermissionAllowlistIfNeeded`的重要条件：

1. 检查受`ro.control_privapp_permissions`策略控制；这里解释行为，不建议关闭或更改它规避授权。
2. 包恰为`android`可免此检查，不是所有平台签名APK都免检查。
3. 不属于 system 且 privileged 组合的包，或者权限定义方不在受检查集合里，免这个 gate，但仍需后续资格判断。
4. 有显式 allow/deny 时按条目判定；没有条目的 updated-system-app 有缺项例外，而**显式 deny 已经先处理掉**。
5. 普通缺项在 enforce 模式会被拒绝：启动阶段记录违规，onSystemReady 可汇总抛异常；log 模式则只告警但允许。

受检查集合包括 android 这个定义方，车机 ROM 也可以加入受配置保护的服务包。扫描哪个分区决定 privapp 集合；vendor 与 odm 有共享集合，APEX 有模块名单与兼容回退。所以不能写成毫无例外的“绝对按同文件路径”规则，也不能把另一分区的配置随意当成授权依据。

privileged 资格还要经 `shouldGrantPrivilegedOrOemPermission` 判断。vendor/odm 走**privileged 路径**获得权限时，还需要相应的 vendorPrivileged flag；这条限制不能扩大到全部 signature 路径。updated-system-app 走 privileged 路径，还要求原系统 APK 已请求过该权限、且原包有相应资格。

## 签名、证书轮换与平台signature allowlist

自定义 signature 权限会读取定义包的 SigningDetails，不要求定义方一定用平台 key；实现里还保留了平台签名信任的备用路径。不能把它描述成只比较当前证书字符串。

`shouldGrantPermissionBySignature`原样摘录：

```kotlin
        val hasCommonSigner =
            sourceSigningDetails?.hasCommonSignerWithCapability(
                packageSigningDetails,
                SigningDetails.CertCapabilities.PERMISSION,
            ) == true ||
                packageSigningDetails.hasAncestorOrSelf(platformSigningDetails) ||
                platformSigningDetails.checkCapability(
                    packageSigningDetails,
                    SigningDetails.CertCapabilities.PERMISSION,
                )
```

该版本包含`signaturePermissionAllowlistEnabled`分支；源码release配置启用，但未读取实际设备运行值。启用时：

- 先满足签名信任；XML名单不能代替证书资格。
- android定义方的签名路径增加factory-request或signature-permissions名单判断。
- 未更新的系统 APK 属于 factory 请求；updated-system-app 只有原系统 APK 已请求过的权限才有此豁免，新增请求必须 allow。
- 非系统 APK 没有 factory 豁免；缺项在 non-debuggable build 上会被拒绝，debuggable 通常告警但允许，测试可强制。
- 这个检查属于签名路径，不替代 privapp 前置 gate，也不能说所有其他 flag 路径都会统一被它拒绝。

signature 名单的查找有多集合回退，不能照搬 privapp 的分区规则。这个机制也不是 Android 16 才有的；应按具体版本/配置核对。

## dangerous、默认授予和固定状态

system／privileged／平台签名不会把 dangerous 保护 base 改成 signature，也不会自动拥有全部 dangerous 权限。`DefaultPermissionGrantPolicy` 面向合格组件、默认 handler 和预授权配置，筛选实际 requested 的 permissions，由相应用户与 policy 决定是否保护。

| 状态/边界 | 含义 |
|---|---|
| targetSDK≥23 | 参加runtime请求模型；pre-M兼容撤销通常涉及AppOps/compat，而非同一种runtime bit操作 |
| USER_SET | 记录用户决定 |
| USER_FIXED | 影响再次请求UI；不是后端永不可改的system-fixed锁 |
| SYSTEM_FIXED | 当前runtime mutator不直接改，需受控flags调整 |
| POLICY_FIXED | 普通管理操作不能覆盖；存在特定策略管理资格 |
| GRANTED_BY_DEFAULT/PREGRANT | 授予来源标记，不等于当前所有操作可用 |
| ONE_TIME | 一次性授权相关状态，仍有生命周期和撤销协调 |
| 受限权限 | restriction及豁免有独立策略，不能由priv-app位置自动豁免 |
| 后台/精度 | 后台、前台和精度有独立条件，不代表一次请求获得全部 |

权限组只是 UI/兼容上的组织方式，不是最新 SDK 下“授了组就拥有组内所有未来权限”的契约；旧 target 兼容、split permission 与新版精度/后台规则要分别看。

# UID、PID、GID与Binder身份

## 用户、应用与进程

| 概念 | 含义 |
|---|---|
| Android userId | 用户/工作资料分区编号，不是Linux UID |
| appId | UID内应用身份部分，不等于包名 |
| UID | 特定用户下的Linux安全主体 |
| PID | 当前进程实例，会死亡与复用 |
| 主GID/附加GIDs | Linux组身份，另有全局/权限/资源组来源 |
| root/system/shell | 常见固定UID0/1000/2000，不是APK分类 |

普通身份公式为`UID = userId × 100000 + appId`。user10、appId10123得到UID1010123。

`UserHandle.getUid`原样摘录：

```java
public static int getUid(@UserIdInt int userId, @AppIdInt int appId) {
    if (MU_ENABLED && appId >= 0) {
        return userId * PER_USER_RANGE + (appId % PER_USER_RANGE);
    } else {
        return appId;
    }
}
```

| 身份部分范围 | 用途/边界 |
|---|---|
| 10000–19999 | 普通应用appId分配范围 |
| 99000–99999 | 普通isolated进程临时身份 |
| 90000–98999 | app-zygote isolated子进程池，不是app zygote自身身份 |
| 20000–29999 | SDK sandbox appId；与客户端相差10000，不是客户端本人 |

这些范围都是用户分区内部的身份段，不能拿完整的多用户 UID 直接和它们比较。对应示例里 sandbox 的 UID 是 1020123。特殊进程的权限策略也不能直接套宿主 UID。

同一个包、同一个用户下的多个普通 process 通常同 UID 不同 PID；不同用户的完整 UID 不同；合格的 sharedUserId 成员可以共享 UID。**共享 UID 的成员之间，不能拿 UID 级权限当作互不信任的隔离边界**，也不表示它们的包级/AppOps 检查都相同。

sharedUserId 已 deprecated，但这不代表 Android 16 全面禁止所有新装；签名/lineage、受控 allowlist、sharedUserMaxSdkVersion 及迁移状态仍有各自的条件。只改 Manifest 拿不到系统 UID，也不能靠一个新属性就把存量数据/身份立即安全拆开。新设计应避免不必要的共享 UID。

## Permission后端与root/system快捷入口不是同一概念

当前 `PermissionService.checkUidPermission` 会先校验用户存在：有 AndroidPackage 时，查 PackageState 与 AccessState 里的 appId/user flags；没有包时，经 `isSystemUidPermissionGranted` 查 SystemConfig 的指定 UID 权限和 FULLER_PERMISSIONS 映射。`checkPermission(packageName,…)` 查的是可见 PackageState 与权限状态。

**这两个后端都没有“UID0/1000 无条件返回所有 GRANTED”的分支。**但部分更上层的 PID/UID 检查 helper 确实有 root/system 快捷路径，厂商也可能有包级 AppOps 补丁。包状态查询、UID 后端查询、服务实际守卫、数据检查是四类东西，不能合并成一个统一函数。

所以既不能写“UID1000 总拥有全部权限”，也不能反过来写“任何 UID1000 的访问都必须逐项核对 Manifest requested”。要回答这个问题，得先明确走的是哪个入口。

## Binder的caller视角

| 当前场景 | getCallingUid/getCallingPid |
|---|---|
| B处理A的远程入站事务 | A的发送进程身份 |
| 无入站事务 | B自己 |
| oneway/调用者死亡竞争 | UID仍按事务处理，PID可能0 |
| B清当前线程identity后 | 当前Binder caller视角为B |
| B同线程调用本地对象 | 可能继续沿用A的入站视角 |
| B远程调用C | C的直接caller是B，A不自动端到端转发 |

native `IPCThreadState::clearCaller`原样摘录：

```cpp
void IPCThreadState::clearCaller()
{
    mCallingPid = getpid();
    mCallingSid = nullptr;  // expensive to lookup
    mCallingUid = getuid();
}
```

它不是 setuid，也不是 SELinux 域切换。clear/restore 管理的只是当前线程 Binder caller 的 UID/PID 视角；需要恢复时用 try/finally 包住，也不要把这个 token 当跨线程的授权凭证。清了身份之后，本地的 permission 检查可能按服务自己的身份执行——这就是为什么要先检查原始 caller。

包名/UID/PID 这些参数本身不是可信 caller。`AttributionSource.enforceCallingUid/checkCallingUid` 和 `isTrusted` 的作用不同：直接 caller 核验、注册 token 信任、包归属要分别考虑；root/system 例外也不等于整条链都可信。WorkSource 同样不是授权身份。

# ⚙️ 实现流程：建立、授权、检查与资源访问

## 流程1：现代权限服务初始化与安装授权

当前主链不是旧 PermissionManagerServiceImpl 的 restorePermissionState：SystemServer 会无条件启动 AccessCheckingService；它的 onStart 把 PermissionService 注册到 LocalServices 的 PermissionManagerServiceInterface；PermissionManagerService 直接取这个接口用。真正的策略类是**AppIdPermissionPolicy**，不要按旧资料写成 UidPermissionPolicy。

::: {.diagram caption="Manifest与可信扫描进入现代AccessState；声明不是授权结果"}
```mermaid
flowchart TB
    M["Manifest：定义 / 请求"] --> P["包扫描与PackageState<br/>签名、系统/priv属性、appId"]
    P --> N["PermissionService.onPackageAdded<br/>AccessCheckingService协调"]
    C["SystemConfig / allowlists<br/>保护类型与签名资格"] --> E["AppIdPermissionPolicy<br/>evaluatePermissionState"]
    N --> E
    E --> I["INSTALL / PROTECTION flags"]
    E --> R["dangerous仍需runtime / 默认策略"]
    I --> S["AccessState / 持久化 / 通知"]
    R --> S
```
:::

| 步骤 | 源码定位 | 作用 |
|---|---|---|
| 启动后端 | `SystemServer`启动`AccessCheckingService`，`onStart`注册PermissionService | 明确实际生效实现，不因旧类仍存在就套旧流程 |
| 包通知 | `InstallPackageHelper.commitPackageSettings` → `PermissionService.onPackageAdded` | 包提交后协调权限；卷未挂载还有后续批量处理 |
| 策略评估 | `AccessCheckingService.onPackageAdded` → `AppIdPermissionPolicy.onPackageAdded/evaluatePermissionState` | 结合appId请求集合、保护类型和资格 |
| 状态持久化 | `AccessPersistence` | 维护系统/用户policy与迁移兼容 |
| 查询 | `ApplicationPackageManager.checkPermission` → `PermissionManager.checkPackageNamePermission` → `PermissionManagerService/PermissionService.checkPermission` | 包权限查询，不是旧IPackageManager直接执行旧impl |

Binder服务名为`permissionmgr`与`permission_checker`。当前状态诊断可查permissionmgr，不要把内部AccessCheckingService当成Binder名。

## 流程2：用户runtime请求、grant/revoke与结果

::: {.diagram caption="应用提出请求，PermissionController管理选择；后端验证后修改授权状态"}
```mermaid
sequenceDiagram
    participant A as Activity
    participant U as PermissionController
    participant P as PermissionManagerService / PermissionService
    participant S as AccessCheckingService / policy
    A->>U: requestPermissions<br/>指定PermissionController的请求Intent
    U->>U: 验证调用包与请求<br/>处理用户选择
    U->>P: grant / revokeRuntimePermission
    P->>P: 管理权限、用户、类型<br/>固定/受限flags校验
    P->>S: mutateState / 更新RUNTIME_GRANTED
    S->>S: 默认设备AppIdPermissionPolicy<br/>或device-aware策略
    S-->>P: 状态与相关通知
    U-->>A: 请求结果送回callback
    Note over A,S: 回调不是全部AppOps/进程/磁盘<br/>副作用已同时完成的证明
```
:::

| 步骤 | 源码定位 | 原理 |
|---|---|---|
| 创建请求 | `Activity.requestPermissions` → `PackageManager.buildRequestPermissionsIntent` | 构造请求并指定PermissionController |
| UI与目标 | `GrantPermissionsActivity.onCreate`、`GrantPermissionsViewModel` | 用可信启动关系处理目标包；界面handler可由车机ROM替换 |
| 用户选择 | `GrantPermissionsActivity.onPermissionGrantResult` → `GrantPermissionsViewModel.onPermissionGrantResultSingleState` | 处理该次授权决定 |
| 调管理接口 | `KotlinUtils.grantRuntimePermission` → `PermissionManager.grantRuntimePermissionInternal` → 服务grant | Controller管理权与普通app请求权不同 |
| 修改状态 | `PermissionService.setRuntimePermissionGranted`、`AccessCheckingService.mutateState`、`PermissionFlags.updateRuntimePermissionGranted` | 校验后更新runtime bit及对应policy |
| 撤销 | `PermissionService.revokeRuntimePermission`及同一mutator | 清runtime状态并通知；进程终止与操作状态有异步边界 |
| 返回结果 | `Activity.dispatchRequestPermissionsResult/onRequestPermissionsResult` | 应用处理空结果、取消和真实grant状态 |

runtime 管理接口要求 GRANT_RUNTIME_PERMISSIONS／REVOKE_RUNTIME_PERMISSIONS 及跨用户条件；普通应用不能自己调管理 API 给自己 grant。pre-M、development／role、固定 flags 与 restricted permission 都有单独处理。

车机 ROM 可以替换 UI handler、调整特定包的 revoke kill 或 package-level AppOps 写入；这些例外不应推广成“标准 shared UID 已获得完整包级隔离”。

`PermissionFlags.updateRuntimePermissionGranted`原样摘录：

```kotlin
    fun updateRuntimePermissionGranted(flags: Int, isGranted: Boolean): Int =
        if (isGranted) flags or RUNTIME_GRANTED else flags andInv RUNTIME_GRANTED
```

这是后端的一个位更新 helper，不是给普通应用自授权用的 API；调用它之前，PermissionService 的管理权限、类型和 flags 校验一步都不能省。

## 流程3：Permission与AppOps的数据交付检查

| 步骤 | 源码定位 | 原理 |
|---|---|---|
| 普通权限查询 | `Context.checkSelfPermission`等对应入口 | 不保证所有AppOps/资源条件通过；具体helper还有入口差别 |
| 数据检查 | `PermissionChecker.checkPermissionForDataDelivery` → `PermissionCheckerManager.checkPermission` | 声明数据交付检查，不作普通SDK示例 |
| 服务检查 | `PermissionManagerService.PermissionCheckerService.checkPermission/checkRuntimePermission/checkAppOpPermission` | 处理权限类型、AttributionSource链及op映射 |
| 操作记录 | `performOpTransaction` → AppOps note/start或proxy方法 | 一次记录与持续操作不同，持续start应配对finish |
| runtime mode派生 | `AppOpService.getUidMode/getUidModeFromPermissionState` | 部分runtime op由PermissionFlags.isAppOpGranted及前后台flags派生 |
| evaluated mode | `AppOpsUidStateTrackerImpl.evalModeInternal` | raw FOREGROUND根据UID状态/capability等求实际allowed/ignored |

**AppOps 不是 permission 之外完全独立的另一张表。**runtime mode 可以从权限状态派生；其他 op、包策略和 restrictions 仍能影响结果；也不是每个 permission 都对应一个 op。

| mode | 正确解释 |
|---|---|
| ALLOWED | 此op gate通过，不等于其他gate通过 |
| IGNORED | 静默拒绝、空结果或no-op的策略结果 |
| ERRORED | 拒绝；throwing wrapper可转异常，NoThrow返回mode |
| DEFAULT | 采用相应默认检查；PermissionChecker相关路径会回退permission，不是无条件允许 |
| FOREGROUND | 条件模式；raw结果不等于实际允许，需当前状态求值 |

preflight 不记录访问；note 记录一次，start/finish 记录持续使用。该版本 checkOp 的契约说明是：它与 note/start 做相同的安全检查但不记录——所以不应沿旧教程写“所有 checkOp 都不做安全检查”。同样，一次 check 通过也不是未来操作的永久许可。

PermissionChecker 中，缺权限或 ERRORED 可返回 HARD_DENIED，IGNORED 可返回 SOFT_DENIED；返回值本身不会自动抛异常。NoThrow 也不承诺身份/参数错误永远不抛。

## 流程4：建立应用进程的UID/GIDs与MAC身份

| 阶段 | 源码定位 | 作用 |
|---|---|---|
| appId登记 | `Settings.registerAppIdLPw` | 普通包/共享身份登记 |
| 用户UID | `PackageInfoUtils.initForUser` | 以UserHandle.getUid生成ApplicationInfo.uid |
| 启动参数 | `ProcessList.startProcessLocked/computeGidsForProcess/updateSeInfo` | 选择普通/特殊UID，取得permission/全局/资源GIDs和seInfo |
| Zygote请求 | `Process.start` → `ZygoteProcess.start/startViaZygote` | UID、主GID、groups与seinfo经socket传递 |
| fork/specialize | `ZygoteConnection.processCommand`、`SpecializeCommon`等相应路径 | 确定Linux身份与进程context，之后进入应用 |

::: {.diagram caption="签名和安装属性参与MAC身份选择，不是直接给应用system_server域"}
```mermaid
flowchart TB
    P["包/证书/安装属性"] --> M["SELinuxMMAC.getSeInfo<br/>mac_permissions规则"]
    M --> I["seinfo + privileged + 有效targetSDK<br/>partition等选择输入"]
    U["userId / appId / UID"] --> Z["ProcessList / Zygote参数"]
    I --> Z
    Z --> N["fork / specialize<br/>UID/GIDs 与 selinux_android_setcontext"]
    S["排序后的 seapp_contexts"] --> N
    N --> D["进程domain / range"]
    I --> A["AppDataHelper / installd<br/>SEAPP_TYPE与目录标签"]
    S --> A
```
:::

Android 16 有 fast fork、普通 forkAndSpecialize 和 USAP 等分支，不能画成每次都固定走某一个 Java 方法。身份操作的相对顺序是：SetGids/setgroups → setresgid → 相关准备 → setresuid → 后续准备 → selinux_android_setcontext；中间还夹着 seccomp、调度、capabilities 等约束，这并不是完整的启动列表。

`platform.xml` 把 INTERNET 映射到 inet 组（AID_INET=3003）；这只是部分 permission→GID 映射。`PermissionService.getGidsForUid` 会合并 global 和已授权 permission 的 GIDs；ProcessList 还会加上共享/cache/user 等资源组，也可以排除被进程拒绝权限的组。**最终的 setgroups 列表不等于直接读取 platform.xml 的结果。**

组只在启动时设置；权限变了，不能指望现有进程立刻获得新组。相应的 listener/重启/终止效果要按实际授权路径核对。

## 流程5：Binder服务守卫与原始数据身份

TaskOrganizer真实客户端链为ShellTaskOrganizer.registerOrganizer → TaskOrganizer.registerOrganizer → ITaskOrganizerController。

`TaskOrganizerController.registerTaskOrganizer`原样摘录：

```java
    @Override
    public ParceledListSlice<TaskAppearedInfo> registerTaskOrganizer(ITaskOrganizer organizer) {
        enforceTaskPermission("registerTaskOrganizer()");
        final int callerPid = Binder.getCallingPid();
        final int callerUid = Binder.getCallingUid();
        final int uid = Binder.getCallingUid();
        final long origId = Binder.clearCallingIdentity();
        try {
```

`ActivityTaskManagerService.enforceTaskPermission` 检查 MANAGE_ACTIVITY_TASKS，并兼容已弃用的 MANAGE_ACTIVITY_STACKS。判断授权要看真实入口；客户端的 RequiresPermission 注解不是实际安全边界。

位置普通读取路径：LocationManager.getLastKnownLocation → LocationManagerService.getLastLocation → LocationPermissions.enforceLocationPermission → LocationProviderManager.getLastLocation → SystemAppOpsHelper.noteOpNoThrow。

::: {.diagram caption="位置返回前按原数据使用者检查AppOps；清Binder身份不丢数据归属"}
```mermaid
sequenceDiagram
    participant A as LocationManager / 应用
    participant L as Location服务 / ProviderManager
    participant H as SystemAppOpsHelper
    participant O as AppOps
    A->>L: getLastLocation
    L->>L: 创建并验证CallerIdentity<br/>检查coarse/fine及用户/active条件
    L->>H: 返回数据前note操作
    H->>H: clear当前线程Binder identity
    H->>O: noteOpNoThrow<br/>仍传原UID / package / attribution
    O-->>H: 本次操作mode
    H->>H: finally restore identity
    H-->>L: 是否MODE_ALLOWED
    L-->>A: 普通路径按结果返回位置或null
```
:::

| 步骤 | 源码定位 | 作用 |
|---|---|---|
| 入口身份与权限 | `LocationManagerService.getLastLocation`、`LocationPermissions.enforceLocationPermission` | 创建CallerIdentity并检查相应位置权限 |
| 业务条件 | `LocationProviderManager.getLastLocation` | 用户、active、开关、精度等条件及受控例外 |
| 返回前op检查 | `SystemAppOpsHelper.noteOpNoThrow` | 按经验证的数据使用者记录和判断操作 |
| 保留归属 | `AppOpsManager.noteOpNoThrow` | UID/package/attribution显式传入，不用服务自身替代 |

helper原样摘录：

```java
    public boolean noteOpNoThrow(int appOp, CallerIdentity callerIdentity) {
        Preconditions.checkState(mAppOps != null);

        final long identity = Binder.clearCallingIdentity();
        try {
            return mAppOps.noteOpNoThrow(
                    appOp,
                    callerIdentity.getUid(),
                    callerIdentity.getPackageName(),
                    callerIdentity.getAttributionTag(),
                    callerIdentity.getListenerId()) == AppOpsManager.MODE_ALLOWED;
        } finally {
            Binder.restoreCallingIdentity(identity);
        }
    }
```

注意：这里清了 Binder 身份，但传下去的仍是事先保存好的数据使用者 UID/package/attribution；不是拿服务自身权限冒充应用权限。位置开关、active、用户可见性和其他规则也可能导致返回 null，AppOps 拒绝只是其中一条；受控 bypass/emergency 分支不能按普通路径概括。

SensorPrivacyService 的全局 camera/microphone restrictions 可以限制 AppOps，而不必清掉 CAMERA/RECORD_AUDIO 的 permission bit——这也是“granted 不等于可使用”的一个真实例子。

# SELinux：标签、对象与策略

## seinfo不是domain，domain也不是APK等级

`SELinuxMMAC.readInstallPolicy/getSeInfo` 读取各分区的 mac_permissions；Policy.getMatchedSeInfo 在签名匹配的前提下按包名细化；没有匹配就用 default，并附上 privileged、有效 targetSDK 和 partition。注意有效 targetSDK 可能经兼容与共享 UID 处理，不应直接当成 Manifest 里的原值。

真正的 selector 在 `external/selinux/libselinux/src/android/android_seapp.c`（parse_seinfo、seapp_context_cmp、seapp_context_lookup_internal）；不要沿旧注释把实现位置写成 android_platform.c。

排序要点：isSystemServer → isEphemeralApp是否指定 → user具体度 → seinfo是否指定 → name具体度 → isPrivApp是否指定 → 更高minTargetSdkVersion → fromRunAs → platform侧文件。固定字符串优于前缀，更长前缀优于短前缀；**不是按文件行顺序匹配**。

以下为非连续原样规则摘取，用来展示选择维度而非文件顺序：

```text
isSystemServer=true domain=system_server_startup
user=system seinfo=platform domain=system_app type=system_app_data_file
user=_app seinfo=platform domain=platform_app type=app_data_file levelFrom=user
user=_app isEphemeralApp=true domain=ephemeral_app type=app_data_file levelFrom=all
user=_app isPrivApp=true domain=priv_app type=privapp_data_file levelFrom=user
user=_app seinfo=platform isPrivApp=true name=com.android.permissioncontroller domain=permissioncontroller_app type=privapp_data_file levelFrom=all
user=_app minTargetSdkVersion=34 domain=untrusted_app type=app_data_file levelFrom=all
user=_app minTargetSdkVersion=26 domain=untrusted_app_27 type=app_data_file levelFrom=user
user=_app domain=untrusted_app_25 type=app_data_file levelFrom=user
```

通用的 platform seinfo 规则优于通用的 isPrivApp 规则，具名规则还可以再选出专用域。所以平台签名的 privileged APK 不能机械归为 priv_app，普通 system APK 也不一定在 system_app 域。

真正的 system_server 先匹配 system_server_startup；Zygote JNI 的 SpecializeCommon 在 post-fork system-server hooks 之后，再用 selinux_android_setcon 转到 system_server。普通 system UID 且 seinfo=platform 的 APK 可以是 system_app——**同 UID 不等于同 domain**。

## 进程与数据标签

进程：`selinux_android_setcontext` → `seapp_context_lookup(SEAPP_DOMAIN)` → context type/range → security_check_context → setcon。

数据：AppDataHelper.prepareAppData → Installer.Batch/createAppDataBatched → InstalldNativeService.createAppDataBatched/createAppData → restorecon_app_data_lazy → selinux_android_restorecon_pkgdir → pkgdir_selabel_lookup → seapp_context_lookup(SEAPP_TYPE) → lsetfilecon。

当前 Java 的 Installer 里没有旧资料说的 restoreconAppData wrapper，不要拼接不存在的调用链。应用数据的标签不只靠通用 file_contexts 按路径静态命名，还要走 seapp 的身份规则。

不同 UID 的应用可以共享 untrusted_app domain，但仍有 DAC owner/mode 和数据 categories 等隔离。levelFrom=all/app/user/none 决定类别来源；levelFrom=user 不能保证同一 user 下每个 app 的 categories 都不同。

MLS 对应用数据的 open、目录等有约束，也有 trusted 例外；已有 FD、Binder 通信并不都采用“categories 必须相等”这一条规则。所以不能把类别不同等同于所有访问都禁止。合法 URI/FD/服务代理又是另外几条访问路径。

## contexts、allow与neverallow

| 文件/机制 | 作用 |
|---|---|
| mac_permissions.xml | signer、受保护包名→seinfo |
| seapp_contexts | 身份/flags→进程domain、数据type/range |
| file_contexts | 路径/种类→文件对象标签 |
| service_contexts | Binder注册服务名→service-manager对象type |
| property_contexts | 属性名/前缀→安全type及值类型 |
| *.te、te_macros | types、attributes、allow、transition、构建断言 |

进程context形如user:role:type:level；这里的SELinux user不等于Linux UID或Android userId。process type通常称domain，文件/服务/属性使用对象type。

`allow` 按 source type、target type、class、permissions 等授权，属性和宏展开也参与判断；`neverallow` 是构建期防止冲突授权的断言，**不是运行时优先于 allow 的 deny 规则**。seapp 的 neverallow 同样由 checkseapp 等构建工具检查。

Enforcing 状态下 MAC 拒绝会被执行；permissive 状态通常只记录拒绝而不阻止，但它并不关闭 DAC、Java permission 或其他机制。这里只解释诊断，不建议切换状态。UID0/相关 capabilities 可能越过部分 DAC 判断，但不会自动绕过 SELinux。

## Binder find、call与Java权限各检查什么

- ServiceManager.tryGetService/tryGetBinder → Access.canFind/actionAllowedFromLookup：按服务名查service_contexts，用SELinux的service_manager/find检查。
- Binder call 检查的是服务进程的 domain，不是同一个服务名 type。
- Java 守卫再按 Binder caller 核对业务权限／参数；能到达服务不等于已获准每个方法。

Binder宏原样摘录：

```text
# binder_call(clientdomain, serverdomain)
# Allow clientdomain to perform binder IPC to serverdomain.
define(`binder_call', `
# Call the server domain and optionally transfer references to it.
allow $1 $2:binder { call transfer };
# Allow the serverdomain to transfer references to the client on the reply.
allow $2 $1:binder transfer;
# Receive and use open files from the server.
allow $1 $2:fd use;
')
```

已有或转交过来的 handle 不要求每次重新 find；宏里的 fd use 也不能直接替代所有文件/数据权限条件。

## 实例：服务重启接口与应用直接属性访问

**仅解释源码，不执行重启、写属性或给出绕过命令。**

::: {.diagram caption="服务调用与直接属性访问是两条路径；MAC主体是实际socket操作者"}
```mermaid
flowchart TB
    A["应用 A / domain A"] --> F["需要发现时：find power_service"]
    F --> B["Binder call 到 system_server"]
    B --> J["PowerManagerService.reboot<br/>核原始caller的 REBOOT / 条件 RECOVERY"]
    J --> S["服务执行重启工作<br/>进程仍是 system_server"]
    S --> P["写 sys.powerctl 的属性请求"]
    A --> D["应用直接属性请求<br/>不是服务API授权路径"]
    P --> C["init CheckPermissions / CheckMacPerms<br/>用户空间SELinux检查"]
    D --> C
    C --> T["target=powerctl_prop<br/>property_service / set"]
    S -.-> I["source取服务socket peer context"]
    D -.-> I2["source取应用socket peer context"]
```
:::

当前核心策略里 power_service 是 app_api_service，普通 app 可以 find 相应服务，也可以按 binder 策略到达 system_server；但 PowerManagerService.BinderService.reboot 会先核 REBOOT，recovery 还要 RECOVERY。

后续 PowerManagerService.lowLevelReboot 经属性请求，由 init 的 CheckPermissions/CheckMacPerms 核 socket peer context。服务发请求时主体是 system_server，应用直接发请求时主体是应用；这不是 clearCallingIdentity 把 Linux 身份变成了服务——服务进程本来就是服务身份。

标签举例：power→power_service，sys.powerctl→powerctl_prop；find 的 target 是 power_service，call 的 target 是 system_server，属性 set 的 target 是 powerctl_prop。属性这项检查是已核对过的用户空间 SELinux check，不是本篇未核实的内核 property hook。

拥有 REBOOT 不会动态给应用增加 App→powerctl_prop 的 allow。厂商可能调整局部断言／policy；豁免 neverallow 也不等于增加 allow，设备实际加载的策略与所有增量需另行验证。

# 配置、状态与生命周期

## 文件职责不能混用

| 配置/状态 | 负责什么 | 不负责什么 |
|---|---|---|
| 平台/应用AndroidManifest | 定义、请求、组件要求 | 不直接改Linux UID或TE allow |
| privapp-permissions条目 | privileged gate的allow/deny | 不替代签名/flag/后续资格 |
| signature-permissions条目 | 平台signature路径额外名单 | 不替代证书信任，不与privapp名单同规则 |
| default-permissions配置 | dangerous默认授予例外 | 不等于privileged或signature名单 |
| platform.xml | permission→GID、指定UID权限等 | 不是所有权限/进程group的完整清单 |
| mac/seapp contexts | MAC身份和数据标签选择 | 不授予CAMERA等Java授权状态 |
| file/service/property contexts、TE | 对象标签与MAC策略 | 不处理每个Java方法的用户许可 |
| access.abx | 现代权限policy持久化 | 不能作为普通文本XML直接grep解释 |

## 当前持久化

- `/data/misc/apexdata/com.android.permission/access.abx`：系统policy，如权限定义、permission trees。
- `/data/misc_de/<userId>/apexdata/com.android.permission/access.abx`：用户policy，如appId→permission flags。

AccessPersistence 使用 Binary XML、AtomicFile 和 reserve copy；只有文件缺失时才走 legacy migration。源码里还存在旧的 RuntimePermissionsPersistenceImpl/runtime-permissions.xml，但这不表示当前主后端仍以旧文件为主。

## 线程、变更与性能

PermissionController UI、Binder 服务、AccessState mutation、持久化、UID 进程终止和 AppOps 更新分布在不同执行边界上。grant/revoke 返回时，不代表所有外部副作用都已同时完成。默认设备与 device-aware 权限还对应不同 policy，不能把每个状态压成单一 package 布尔。

权限检查有缓存/IPC/锁与状态派生的成本，但缓存不应替代撤销、用户、前后台及归属的核验。持续的数据使用要正确配对 start/finish；异步工作要显式携带经过校验的 caller/attribution，不要拿跨线程的 Binder identity token 去做授权。

# 🛠️ 应用与适用场景

## 公开API与内部接口

| API/机制 | 用途 | 注意点 |
|---|---|---|
| Context.checkSelfPermission | 普通app自身权限查询 | 不是完整数据/隐私/资源检查 |
| Activity.requestPermissions/onRequestPermissionsResult | runtime请求与结果 | 先声明dangerous，处理取消/空结果 |
| Context.enforceCallingPermission | 服务caller守卫 | remote/local/self语义按接口设计，先于清身份 |
| Process.myUid/myPid | 自身Linux身份 | 不等于当前Binder caller |
| Binder.getCallingUid/getCallingPid | 入站线程caller视角 | PID可0，异步后可能是self |
| Binder.clear/restoreCallingIdentity | 临时重置caller视角 | 不变Linux UID/domain，必须正确配对 |
| AppOps check/note/start/finish | mode检查与访问记录 | 不授permission bit，MODE_DEFAULT/FOREGROUND需按契约 |
| android.content.PermissionChecker | 平台数据交付检查 | 隐藏类，不作普通SDK示例 |
| UserHandle内部UID工具 | 源码身份映射 | 多个工具为hide/System/Test范围，不推荐普通SDK直接调用 |
| grant/revokeRuntimePermission管理接口 | Controller/系统授权管理 | 不是普通app的自授权能力 |

## 示例1：普通Activity申请录音权限

Manifest 里先声明 RECORD_AUDIO。下面的成员放在 Activity 类中，在用户需要录音时调用；按公开 SDK API 编写，不实际录音。应用编译/实机运行未验证。

```java
private static final int REQ_AUDIO = 1;
private boolean audioPermissionGranted;

private void requestAudioIfNeeded() {
    audioPermissionGranted = checkSelfPermission(Manifest.permission.RECORD_AUDIO)
            == PackageManager.PERMISSION_GRANTED;
    if (!audioPermissionGranted) {
        requestPermissions(new String[]{Manifest.permission.RECORD_AUDIO}, REQ_AUDIO);
    }
}

@Override
public void onRequestPermissionsResult(int code, String[] permissions, int[] results) {
    super.onRequestPermissionsResult(code, permissions, results);
    if (code == REQ_AUDIO) {
        audioPermissionGranted = results.length > 0
                && results[0] == PackageManager.PERMISSION_GRANTED;
        // 真实音频 API 仍须通过 AppOps、前后台及隐私等检查。
    }
}
```

rationale=false 不一定意味着“不再询问”，也可能只是尚未请求过等；空结果不视为成功。后台/一次性/精度权限应按相应 API 与目标 SDK 另行处理。

## 示例2：自定义Binder入口先守卫、后按需清身份

下面是可放进自定义 Service 返回的 Binder 类里的演示，常规 imports 略。PERM 由自己的 Manifest 定义/保护，客户端需要合法授权并使用 DESC 接口 token。示例只返回经过认证的 caller UID，不操作敏感资源；真实工作里，只有确需以服务身份执行的本地调用才清身份，不应机械套在每个方法上。

```java
public final class GuardedBinder extends Binder {
    private static final String DESC = "com.example.Guarded";
    private static final String PERM = "com.example.permission.CONTROL";
    private final Context context;
    public GuardedBinder(Context context) { this.context = context; attachInterface(null, DESC); }
    @Override
    protected boolean onTransact(int code, Parcel data, Parcel reply, int flags)
            throws RemoteException {
        if (code == INTERFACE_TRANSACTION) {
            if (reply != null) reply.writeString(DESC);
            return true;
        }
        if (code != FIRST_CALL_TRANSACTION) return super.onTransact(code, data, reply, flags);
        data.enforceInterface(DESC);
        context.enforceCallingPermission(PERM, "Caller lacks CONTROL");
        final int originalUid = Binder.getCallingUid();
        final long identity = Binder.clearCallingIdentity();
        try {
            if (reply != null) { reply.writeNoException(); reply.writeInt(originalUid); }
            return true;
        } finally {
            Binder.restoreCallingIdentity(identity);
        }
    }
}
```

只验证接口 token 不等于完成权限授权；客户端也不能用自己写进 Parcel 的 uid 冒充 Binder caller。如果接口必须支持同进程 self 调用，就应有意识地设计相应守卫，不要把 remote-only enforcer 或清身份盲目套上去。通过其他路径转交 Binder 引用时，入口守卫仍有价值。

## 真实使用者与设计效果

| 场景 | 真实实现 | 设计效果 |
|---|---|---|
| 任务组织 | TaskOrganizerController.registerTaskOrganizer | 可信caller在clear前经任务管理权限守卫 |
| 位置数据 | LocationProviderManager.getLastLocation / SystemAppOpsHelper.noteOpNoThrow | 按原数据使用者授权/审计，而非服务自身 |
| 隐私开关 | SensorPrivacyService.setGlobalRestriction相关实现 | 可限制camera/microphone AppOps而不改permission bit |
| 进程隔离 | ProcessList、Zygote specialization | UID/GIDs与MAC身份绑定 |
| 数据目录 | AppDataHelper、installd、selinux_android_restorecon_pkgdir | 创建/恢复数据owner与MAC标签 |
| 服务代理 | PowerManagerService与init属性服务 | Java请求授权与实际资源主体MAC分开 |

## 相近机制与不适用方式

| 需求/做法 | 为什么不足 | 正确方向 |
|---|---|---|
| 只把APK放priv-app就期待一切权限 | 身份、请求、名单与实际grant不同 | 系统集成审核签名/扫描属性/名单/授予状态 |
| SDK能编译或反射能调用就认为获授权 | API可达性与server authorization不同 | 看实际Binder入口与业务条件 |
| 客户端check代替服务守卫 | 调用者/参数不能由客户端自证 | 服务端校验可信caller、归属和权限 |
| 只按PID或包名长期allow | PID复用、共享UID、多进程和参数可伪称 | UID关联、签名/策略与可信token |
| clear后才校验 | 本地检查可能看服务自身 | 捕获/验证原caller后再按需clear/排队 |
| 扩大全局SELinux allow解决业务权限 | 标签资源边界与Java能力不同 | 正确接口与最小主体/type/class操作设计 |
| 通过chmod替代应用授权 | 文件mode不修改Java grant/AppOps | 按访问路径处理，不破坏隔离 |
| 以URI grant当全局dangerous grant | URI是目标UID、范围、读写模式等的受控授权 | Provider/URI授予机制另查 |

组件exported、provider要求及UriGrantsManagerService.checkUriPermissionLocked都是额外访问控制。URI grant针对具体/前缀URI、模式和强度，不授任意目录访问，也不等于整体dangerous权限位。

## 常见坑与只读排障

| 现象 | 先核对 |
|---|---|
| system app没有管理权限 | isSystem/isPrivileged、requested、保护base/flags、名单、实际permission状态 |
| 平台签名priv-app仍失败 | 适用privapp gate、signature名单、factory新增请求与显式deny |
| permission granted但返回null/no-op | AppOps evaluated mode、隐私/位置开关、用户/前后台与业务条件 |
| UI不再弹框 | USER_FIXED、已有结果、rationale语义、targetSDK，不直接当SYSTEM_FIXED |
| permission查询与服务结果不一致 | 具体入口、UID/package/用户/device、root/system快捷路径和附加业务检查 |
| 原生访问被拒 | 实际操作者UID/GIDs/domain、对象type/mode、AVC与访问路径 |
| 服务代理时AVC显示system_server | 资源操作者本来是服务，不是原app身份自动延续 |
| 撤销后进程仍在 | listener/异步时序与厂商例外，不据进程存在认定未撤销 |
| 旧XML不存在 | 现代APEX access.abx与migration路径 |
| 没有AVC就认为MAC允许 | 日志可见性、审计抑制、检查层与是否真正访问资源 |

以下为只读设备诊断示例，本次未执行：

```text
adb shell dumpsys package <package>
adb shell dumpsys permissionmgr
adb shell cmd appops get <package>
adb shell ps -AZ
adb shell id
adb shell ls -ldZ /data/user/0/<package>
adb logcat -b all -d | grep 'avc: denied'
```

shell 的 id 返回的是这次 shell 命令的身份，不是目标 APK 的；目录/进程信息因权限受限读不到时，不要把“读不到”当成“不存在”。设备允许时再查 proc status 的 Uid/Gid/Groups，不要为了诊断去改变安全状态。

AVC 日志重点看 scontext、tcontext、tclass、permissions、pid/comm、path/name 和 permissive；permissive=1 不能当作“操作已被 SELinux 阻断”的证据。Java SecurityException、DAC 错误、AppOps 拒绝和 MAC 日志要分别关联；跨时间的快照也不等于一次请求的原子记录。

# 🤔 苏格拉底提问：检验边界

## 基础检验

**Q1 [概念澄清/L1]**：UID、PID、包名分别证明什么，为什么不是一一对应？

<details>
<summary>💡 参考思路</summary>

UID是特定用户下的主体，PID是可复用的进程实例，包名需要包管理关联。一个包可多process、一个appId可跨user组成不同UID、合格包也可共享UID。授权不能相信客户端传入名字或固定PID。

</details>

**Q2 [假设探查/L2]**：平台签名priv-app一定获得所有平台权限并运行于UID1000/priv_app域吗？

<details>
<summary>💡 参考思路</summary>

不是。扫描属性、证书、Linux身份、domain与permission状态不同；privapp gate和signature名单可限制，dangerous还看runtime/default/restrictions。通用platform seinfo规则也可优于priv_app规则；UID分配与MAC selector各自决定。

</details>

## 进阶追问

**Q3 [因果追问/L3]**：若把TaskOrganizer入口enforce放到clearCallingIdentity后，会有什么风险？

<details>
<summary>💡 参考思路</summary>

本地守卫可能按服务自身身份通过，而非原caller。源实现先enforce，再保存caller与clear。应先校验后清身份；异步任务显式携带已验证身份，不能在未来线程重新读取getCallingUid代表原请求者。clear也不是改变Linux UID或把A身份自动传给远程C。

</details>

**Q4 [边界测试/L4]**：权限已granted，为什么位置返回null、录音仍可能不能用？

<details>
<summary>💡 参考思路</summary>

permission状态不是全部gate。位置服务实际返回前note AppOps，其他开关/用户/active条件也影响；隐私服务可通过camera/microphone restriction限制op而不清permission位。NoThrow与HARD/SOFT结果也不表示所有拒绝统一抛异常。

</details>

**Q5 [关联迁移/L5]**：应用可find Power服务、有REBOOT许可，是否等于可直接设置sys.powerctl？

<details>
<summary>💡 参考思路</summary>

不等于。find、Binder call、Java方法许可、属性set检查不同target与主体。服务代理是system_server进程访问，应用直接访问仍是应用context；Android permission不生成TE allow，neverallow又是构建约束而非动态许可。

</details>

## 思想实验 🧪

两个包共享UID，其中一包被授予某项能力；另一包以同UID调用服务并传入前者包名。只核“包名属于UID”能否完全区分两包？再把它换成两个用户下的同一包，原授权应否直接复用？

<details>
<summary>💡 参考思路</summary>

共享UID成员不能仅靠UID级检查相互隔离，包归属、attribution和包级AppOps也需按真实实现分析，不能宣称一条包检查创造了完整隔离。同一包跨用户的完整UID与用户权限状态不同，不应拿user0结果直接套其他user。签名和用户/包策略也不是PID映射能替代。

</details>

## 终极问题 🏆

**Q6 [反向论证/L6]**：只保留UID与SELinux，能否删掉Permission/AppOps？反过来只保留应用Permission呢？

<details>
<summary>💡 参考思路</summary>

两种都不足。MAC按进程域和资源type/class约束，不知道每个Java方法的用户同意、细粒度能力与具体使用记录；应用Permission又不覆盖所有原生路径和代理进程资源范围。AppOps部分runtime状态还由Permission派生，同时有独立限制，设计需区分职责而非假定每层完全独立表。安全结果取决于访问路径的适用检查及真实主体。

</details>

# 🗺️ 知识地图

## 一句话总结

> Android权限架构分别回答“谁请求、获授什么、这次能否操作、实际哪个进程访问哪个资源”；任何安装类型、证书、UID或granted都不是单独万能答案。

## 核心要点（记住这3点）

1. **身份正交**：APK类型、签名、UID/PID/GIDs、seinfo/domain不能合并为等级。
2. **授权与使用分开**：声明、grant、AppOps、业务与资源条件不同，状态又可能耦合。
3. **原始caller与执行者分开**：Binder、本地调用、服务代理、DAC/MAC和日志要按真实主体关联。

## 延伸学习

- [Handler、AIDL与消息分发](handler-aidl-messagesender.html)：线程切换后不能依赖原Binder identity。
- [窗口/图层reparent](study/13_Android_窗口与图层_reparent_场景与原理.html)：API可调用、Task管理权限、输入和资源所有权是不同条件。
- [应用启动](study/04_Android_应用启动全流程.html)：Package身份、ProcessList、Zygote和窗口建立的生命周期。
- [Accessibility架构](android-accessibility-service.html)：服务绑定和用户启用也不是一句uses-permission。
- 深入方向：签名轮换、shared UID迁移、受限permission/device-aware policy、持续AppOps与可信AttributionSource、最小SELinux域设计。
- 实践建议：先只读比对requested/granted/flags、UID/PID/GIDs、domain、AppOps和对象标签，再决定应用合法授权、正确代理接口或最小系统策略，不先关闭约束。

# 源码路径参考

| 主题 | 标准相对路径/关键符号 |
|---|---|
| 定义/解析 | `frameworks/base/core/res/AndroidManifest.xml`；`frameworks/base/core/java/android/content/pm/PermissionInfo.java`；`frameworks/base/core/java/com/android/internal/pm/pkg/parsing/ParsingPackageUtils.java`；`frameworks/base/core/java/com/android/internal/pm/pkg/component/ParsedPermissionUtils.java` |
| 系统扫描 | `pm/InitAppsHelper.java`、`pm/ScanPackageUtils.java`、`pm/PackageSetting.java`、`pm/Settings.java`、`pm/AppIdSettingMap.java` |
| 启动后端 | `frameworks/base/services/java/com/android/server/SystemServer.java`；`access/AccessCheckingService.kt` |
| 权限服务/策略 | `frameworks/base/core/java/android/permission/PermissionManager.java`；`pm/permission/PermissionManagerService.java`；`access/permission/PermissionService.kt`、`access/permission/AppIdPermissionPolicy.kt`、`access/permission/PermissionFlags.kt` |
| 默认授予/持久化 | `pm/permission/DefaultPermissionGrantPolicy.java`；`frameworks/base/services/core/java/com/android/server/SystemConfig.java`；`frameworks/base/data/etc/platform.xml`；`access/AccessPersistence.kt` |
| runtime Controller | `packages/modules/Permission/PermissionController/src/com/android/permissioncontroller/permission/ui/GrantPermissionsActivity.java`；同模块`permission/ui/model/GrantPermissionsViewModel.kt`和`permission/utils/KotlinUtils.kt` |
| AppOps/数据检查 | `frameworks/base/core/java/android/content/PermissionChecker.java`；`frameworks/base/core/java/android/app/AppOpsManager.java`；`access/appop/AppOpService.kt`；`frameworks/base/services/core/java/com/android/server/appop/AppOpsService.java` |
| 身份 | `frameworks/base/core/java/android/os/UserHandle.java`、`frameworks/base/core/java/android/os/Process.java`、`frameworks/base/core/java/android/os/Binder.java`；`frameworks/native/libs/binder/IPCThreadState.cpp`；`frameworks/base/core/java/android/content/AttributionSource.java`；`pm/parsing/PackageInfoUtils.java` |
| 进程创建 | `frameworks/base/services/core/java/com/android/server/am/ProcessList.java`；`frameworks/base/core/java/android/os/ZygoteProcess.java`；`frameworks/base/core/java/com/android/internal/os/Zygote.java`、`frameworks/base/core/java/com/android/internal/os/ZygoteConnection.java`；`frameworks/base/core/jni/com_android_internal_os_Zygote.cpp` |
| MAC身份 | `pm/SELinuxMMAC.java`；`external/selinux/libselinux/src/android/android_seapp.c`、`external/selinux/libselinux/src/android/android_device.c` |
| 数据创建 | `pm/AppDataHelper.java`、`pm/Installer.java`；`frameworks/native/cmds/installd/InstalldNativeService.cpp` |
| MAC策略 | `policy/private/mac_permissions.xml`、`policy/private/seapp_contexts`、`policy/private/file_contexts`、`policy/private/service_contexts`、`policy/private/property_contexts`、`policy/private/mls`；`policy/public/te_macros`及相应TE |
| 服务发现/属性 | `frameworks/native/cmds/servicemanager/ServiceManager.cpp`、`frameworks/native/cmds/servicemanager/Access.cpp`；`system/core/init/property_service.cpp` |
| Task守卫 | `wm/TaskOrganizerController.java`、`wm/ActivityTaskManagerService.java` |
| 位置/隐私 | `frameworks/base/services/core/java/com/android/server/location/LocationManagerService.java`、`frameworks/base/services/core/java/com/android/server/location/provider/LocationProviderManager.java`、`frameworks/base/services/core/java/com/android/server/location/injector/SystemAppOpsHelper.java`；`frameworks/base/services/core/java/com/android/server/sensorprivacy/SensorPrivacyService.java` |
| Power示例 | `frameworks/base/core/java/android/os/PowerManager.java`；`frameworks/base/services/core/java/com/android/server/power/PowerManagerService.java`、`frameworks/base/services/core/java/com/android/server/power/ShutdownThread.java` |
| URI侧边机制 | `frameworks/base/services/core/java/com/android/server/uri/UriGrantsManagerService.java` |

## 变更记录

| 日期 | 版本 | 说明 |
|---|---|---|
| 2026-11-17 | v1.0 | 初稿：应用类型与签名/allowlist、现代Permission后端与Apex持久化、runtime/AppOps、UID/PID/GIDs与Binder、Zygote身份、SELinux选择/数据标签/资源约束、真实服务守卫、只读排障与设计取舍 |
| 2026-11-27 | v1.1 | 语句改写：拆长句、补主语，提升可读性；事实与结构不变 |
