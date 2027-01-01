# LidKeep 的运行合同

一次明确的用户开启，授予一个有边界的会话。只有当前控制台用户的 App 仍在、恢复服务独立同意、安全策略仍成立，Engine 才能持有系统的全局禁眠设置。结束会话会撤销这份许可。磁盘记录、旧回复、重新登录、唤醒或下一次启动都不能据此再开启。

## 合盖锁屏和显示器节能

用户会话、显示器电源和整机休眠分别处理。当前用户的菜单栏 App 在合盖运行已生效时才有锁屏权限。偏好 `lockOnClose` 默认开启，登录启动不自动开启合盖运行。App 在签名连接上订阅状态时同步偏好，监听或原生接口不可用时阻止开启受保护的会话。

[PowerChangeObserver](../Sources/LidKeepSystem/Power/PowerChangeObserver.swift) 在合并普通电源刷新前把 [IOKit 合盖消息的第 0 位](https://github.com/apple-oss-distributions/xnu/blob/main/iokit/IOKit/pwr_mgt/IOPM.h#L397-L409) 交给 App。第 1 位是合盖休眠策略，变化不代表再次合盖。服务快照只提示复查真实盖子。开盖后才允许下一次物理合盖，重复通知和电源变化不能重放请求。

IOKit 通过独立串行队列交付合盖、睡眠和唤醒消息。注销先解除原生注册，再等回调队列排空后释放弱引用。AppKit 负责展示和建立已验证的连接。连接就绪后，新的服务推送可在界面处理之前直接更新锁屏权限。只接受当前连接、同一实例和更新的修订号，适用于等待接电时突然接电并合盖。换连接后，旧推送失效。

[LidLockController](../Sources/LidKeepApp/Services/LidLockController.swift) 将一次合盖绑定到运行会话代号。等待接电时收到的物理合盖信号会保留到同一会话生效。修订号只给快照排序，不能消除合盖信号或重置锁屏进度。读取盖子、锁屏和显示器操作各用独立的串行执行器。即使传感器或显示查询阻塞，确认合盖后仍可直接提交锁屏。只在状态转换时短暂持锁，系统调用和等待都在锁外执行。空闲时没有新增的周期定时器。

| 进度 | 允许的下一步 |
| --- | --- |
| 待核对盖子 | 无物理信号时先启动截止计时，再异步核实。开盖取消核对，物理合盖直接进入待提交，旧读取失效 |
| 待提交 | 核对控制台 UID 与当前图形会话。归属未知时有限重查，确认其他用户时停止。已锁定可直接进入锁定确认后的阶段 |
| 已提交锁屏 | 仅观察锁定结果。请求返回、黑色画面或全局熄屏通知都不能证明锁定 |
| 已确认锁定 | 若仍是同一用户、仍合盖且仍锁定，才可单次请求显示器节能。快速开合仍保留锁屏意图，开盖后禁止补发熄屏 |
| 已提交熄屏 | 只观察显示器和解锁结果。非内置输出可能是外接面板或虚拟屏，状态与系统通知冲突时记为未知 |
| 结束 | 取消本次任务与定时器，忽略迟到回复。新会话不能继承旧会话的撤销请求 |

临时断连或退回等待接电时暂停执行，保留本次进度、期间的物理开合和原始截止时间。同一会话恢复运行后继续核实，不重发已提交的动作。明确暂停、退出或关闭自动锁屏会结束工作。锁屏后在外屏上解锁，不会因为重连或重新接电而被锁第二次。

[NativeLidLock](../Sources/LidKeepApp/Services/NativeLidLock.swift) 在运行时解析私有 `login.framework` 的 `SACLockScreenImmediate`，系统负责认证。会话与控制台锁定信号属于系统实现细节，信号冲突按未知处理。熄屏使用当前用户权限发出 [pmset displaysleepnow](https://github.com/apple-oss-distributions/PowerManagement/blob/main/pmset/pmset.m#L911-L935)。不改亮度、空闲计时或永久休眠策略。

**无法确认锁定时撤销许可。** 从接收合盖起，App 为锁屏确认留出最多 3 秒的预算。独立的截止任务无需等待阻塞中的系统读取。锁定失败时，[LidRevocation](../Sources/LidKeepApp/Services/LidRevocation.swift) 通过原有签名连接对原会话发送一次暂停请求，允许 2 秒响应。发送、超时与撤销均无需主线程调度。界面复用同一份结果。若同一会话无法确认停止，则断开本 App 的后台许可连接，让 Recovery 独立恢复。恢复休眠策略不等于已经锁屏或已经休眠。通知权限不参与保护决策。

**整个 App 停顿时仍有截止时间。** Engine 收到合盖边沿后，把看门狗的续期截止收紧到首次未确认合盖后的 3 秒。等待接电或启动期间已经合盖的，从实际接管时计。Engine 只向启用了保护的所属桌面连接询问锁定情况。App 在独立队列重新读取当前控制台，不重复请求锁定或熄屏。新的合盖使旧答复失效，不能推迟原截止。只有当前连接、同代会话、同一次询问且仍在期限内的确认，或所有者主动关闭该功能，才能解除这项限制。其余安全期限照常生效。

**锁定后保留工作。** 显示器核实最迟在本次合盖后的 5 秒结束，无法确认只提示用户。以上是 App 的处理预算，系统调度和原生调用可能延迟。锁屏操作不能延长后台的核验、电源或会话期限。

## 为什么选择全局设置

目标同时包含电池供电、无外屏和闭盖持续运行。决定架构成本的是开关的寿命。它是系统级持久偏好，进程退出后仍可能保持。能写入它的组件必须事先安排独立恢复。

| 路线 | 适用性与依据 |
| --- | --- |
| 公开的防空闲休眠断言 | 适合开盖后台任务。Apple 区分空闲休眠与合盖等强制休眠，KeepingYouAwake 也明确要求保持开盖。[Apple QA1340](https://developer.apple.com/library/archive/qa/qa1340/_index.html) · [KeepingYouAwake 固定版本](https://github.com/newmarcel/KeepingYouAwake/blob/2be93dd7f390b23fbca934ff3b1ac03468a80077/README.md) |
| 按进程的合盖断言 | 系统可聚合进程请求，但 `AppliesOnLidClose` 受私有授权限制。此前本机探针未获授权。[Apple 断言实现](https://github.com/apple-oss-distributions/PowerManagement/blob/d415e45501842834a280930c3eed9186544a67f0/pmconfigd/PMAssertions.c#L2358-L2365) |
| 直接更改内核的合盖控制位 | [XNU 的调用方](https://github.com/apple-oss-distributions/xnu/blob/main/iokit/Kernel/RootDomainUserClient.cpp#L501-L505)传入系统电源服务共用的标志。[内核实现](https://github.com/apple-oss-distributions/xnu/blob/main/iokit/Kernel/IOPMrootDomain.cpp#L4203-L4227)按位设置和清除，未提供属于本 App 的会话标识。直接更改该位仍要协调其他写入者，还会依赖内部接口。保留在方案比较中，产品不调用它 |
| 全局禁眠 | 系统提供设置路径，内核依据全局值参与休眠决策。公开源码解释机制，具体版本的应用和恢复仍需运行观察。[Apple pmset 实现](https://github.com/apple-oss-distributions/PowerManagement/blob/d415e45501842834a280930c3eed9186544a67f0/pmset/pmset.m#L5424-L5439) · [XNU 睡眠判断](https://github.com/apple-oss-distributions/xnu/blob/main/iokit/Kernel/IOPMrootDomain.cpp#L7095-L7115) |
| 同类产品 | MacMiniMode 的守护进程定期检查并可重设全局值。LidKeep 要求用户显式开启，并在其他程序修改控制位后退出。Amphetamine Enhancer 的独立恢复组件提供了职责拆分的先例，其公开仓库仅覆盖辅助工具。[MacMiniMode 固定源码](https://github.com/Pama-Lee/MacMiniMode/blob/da1efae7ad7afcf2dfacf6076fec97b1c1d513aa/Sources/daemon/main.swift) · [Enhancer 恢复脚本](https://github.com/x74353/Amphetamine-Enhancer/blob/20b6f4c5452bea55c7de8e57f5baa0cdd4b39d8c/Xcode%20Project/Amphetamine%20Enhancer/Scripts/amphetamine-enhancer-cdmManager.sh) |

本机 macOS 27.2 SDK 的 `IOPMLib.h` 仍说明防空闲休眠时合盖可以触发睡眠，并将 `kIOPMAssertionTypePreventSystemSleep` 标为不受支持。公开源码只说明公开版本中的实现。内部接口、某个返回值或一次开盖实测都不能保证真实合盖效果。

实现只在获取归属时写一次 true。系统没有为不同 App 排定优先级。LidKeep 要求一次会话独占控制权，能预先识别的冲突在取得归属前拒绝。运行中失去控制就撤销。将来若有可在目标硬件上使用、进程退出时操作系统会收回的公开合盖接口，应重新评估持久日志和独立恢复进程的必要性。

### 为什么保留独立恢复

普通防空闲断言不能保证电池供电时的闭盖任务。[Apple 对睡眠原因的说明](https://developer.apple.com/library/archive/qa/qa1340/_index.html)将合盖列为强制休眠。全局开关可以满足更广的使用场景，代价是必须承担进程退出后的恢复责任。[pmset 的持久化路径](https://github.com/apple-oss-distributions/PowerManagement/blob/d415e45501842834a280930c3eed9186544a67f0/pmset/pmset.m#L740-L745)先写系统偏好，再由系统传给内核。偏好写入成功与内核控制位生效可能发生在不同时间。读取到 false 并不能免除已发起写入的恢复义务。

由同一个进程写入并自救，无法处理它本身停顿或退出。独立 Recovery 能处理进程退出、会话过期与重启遗留。两服务同时停顿，或其中一个长时间占有事务锁时，需要一条不依赖两者继续执行的恢复路径。看门狗只保护一次接管，不能续建会话。它负责按时恢复电源，Recovery 负责处理交还后仍长期占锁的进程。

[系统适配层](../Sources/LidKeepSystem/Power/SystemPower.swift)在运行时查找 `IOPMSetSystemPowerSetting`。本次使用的 macOS 27.2 SDK 公开 `IOPMLib.h` 未声明这个接口。符号不可用时拒绝开启。若改为启动 `pmset` 子进程执行开启，即使终止了 Engine，子进程也可能在失去许可后才完成写入，还需要额外追踪写入身份。现有实现在 Engine 内直接提交，只有原生接口提交恢复请求失败时才调用 `pmset`。此选择依赖目标系统的实测。原生调用开始后不能原子取消，若确认时请求已经失效，必须先撤销设置或保留待恢复义务，并拒绝报告开启成功。独立程序恰好写入相同值的情况仍然无法归属。

### 冲突从哪里识别

设置开关、菜单、全局快捷键和状态查询共用同一套判断。优先使用可归属到进程的实际请求。对于 macOS 只记录开关值的路径，另识别有证据表明会干预他人会话的运行程序。

| 可观察的证据 | 决策和用户提示 |
| --- | --- |
| powerd 报告有效且显式适用于合盖的活动请求 | 用公开的 `IOPMCopyAssertionsByProcess` 读取系统按所有者 PID 分组的快照。排除已关闭或已被系统挂起的请求，再核对布尔属性 `AppliesOnLidClose` 及 powerd 在 Apple Silicon 上实际计入合盖策略的类型。按有效类型匹配，兼容只返回请求类型的记录。从仍在运行的 App 取得名称。相同应用归并，提示「请先退出 XX。」有多个可识别应用时合并名称。只有匿名请求时提示「请稍后重试。」断言描述和“代表其他 PID”字段不用于点名。[Apple 分组接口实现](https://github.com/apple-oss-distributions/IOKitUser/blob/323ead896d04424f87184d8f6ff0cce811aab106/pwr_mgt.subproj/IOPMAssertions.c#L3204-L3294) · [powerd 的合盖判定](https://github.com/apple-oss-distributions/PowerManagement/blob/d415e45501842834a280930c3eed9186544a67f0/pmconfigd/PMAssertions.c#L1389-L1431) · [断言挂起](https://github.com/apple-oss-distributions/PowerManagement/blob/d415e45501842834a280930c3eed9186544a67f0/pmconfigd/PMAssertions.c#L4549-L4572) |
| macOS 的接电提示 | 只豁免 PowerChime 的 `DisplayWake` 请求 `com.apple.chimeOnAttach`。按本次快照的拥有者取得进程审计令牌，用 [SecTaskValidateForRequirement](https://developer.apple.com/documentation/lightweightcoderequirements/sectaskvalidateforrequirement%28task%3Arequirement%3A%29) 同时核对 Apple 平台和[签名标识](https://developer.apple.com/documentation/lightweightcoderequirements/signingidentifier)。不按 PID 缓存信任。无法确认或该进程另有合盖请求时照常判定 |
| 正在运行的 UU 远程或 Sleepless | 这类程序能操作其他进程设下的全局值，可能在 LidKeep 开启以后才首次写入。桌面端按运行中的产品身份预检。UU 4.48.1（633）与 4.48.3（635）已有实机证据。Sleepless 源码显示它反复读取全局状态，并会在电池触及阈值或进入低电量模式时清除禁眠。[Sleepless 的状态同步](https://github.com/thisissyu/sleepless/blob/edc3740bc2300a0cf19aa7b62315f91a2a09060a/App.swift#L515-L520) · [电池处理](https://github.com/thisissyu/sleepless/blob/edc3740bc2300a0cf19aa7b62315f91a2a09060a/App.swift#L622-L638) |
| Mac mini Mode 的标准启动定义、参数和实际运行的 root 守护进程 | 提示「请先停用 Mac mini Mode。」其菜单的「退出」仅结束菜单进程，独立服务仍会周期性校正开关。只运行菜单或仅安装均可通过预检。[菜单退出实现](https://github.com/Pama-Lee/MacMiniMode/blob/da1efae7ad7afcf2dfacf6076fec97b1c1d513aa/Sources/menubar/main.swift#L104) · [服务定义](https://github.com/Pama-Lee/MacMiniMode/blob/da1efae7ad7afcf2dfacf6076fec97b1c1d513aa/Resources/com.macminimode.daemon.plist) |
| 无 LidKeep 归属时，系统禁眠已打开，或运行中全局值被外部清除 | 挡住开启或结束本次会话。确认全局禁眠已打开且无法归属时，提示「请先恢复系统休眠。」证据已经消失时只提示重试。未登记的工具如果还没有写入，也没有登记合盖请求，首次写入前无法提前点名。写入相同值亦可能无可见变化。[Apple 全局设置实现](https://github.com/apple-oss-distributions/PowerManagement/blob/d415e45501842834a280930c3eed9186544a67f0/pmset/pmset.m#L5424-L5439) |
| 当前断言表或系统开关无法确认 | 拒绝接管，提示稍后重试。若已经发现具体控制器，则优先显示可执行的解决动作 |

普通 `caffeinate -i`、保持显示器点亮、网络传输、没有合盖标记的 `PreventSystemSleep` 和系统显示器插拔标记均可与 LidKeep 共存。单一断言的兼容性依据系统公开的类型和有效属性判定。具有私有授权的进程可以提出真正的合盖请求，LidKeep 使用公开的只读接口查询这些记录。[Apple 的属性定义](https://github.com/apple-oss-distributions/IOKitUser/blob/323ead896d04424f87184d8f6ff0cce811aab106/pwr_mgt.subproj/IOPMLibPrivate.h#L667-L686)

每次显式开启都重新采样。App 在预检和诊断时查询原生请求以提示冲突来源，日常心跳只报告桌面上会持续改写开关的工具。Recovery 在就绪检查、接管和每次独立核验时独立查 powerd。已有进程中途增加请求也能撤销当前代次，随后释放的旧请求不能重新开启。多桌面连接取共同许可，按每条连接的递增序号屏蔽晚到的报告。健康查询和退出仍然可用。正常空闲没有扫描定时器。桌面只监听已核实控制器的启停，并复用现有活动心跳。

## 状态与所有者

| 所有者 | 状态或数据 | 它可以决定的事 |
| --- | --- | --- |
| Core 的 `EngineLease`、`SessionTiming` | 不可变的代次、签发顺序、启动标识、会话、用户和写入进程。时长只能为不限时或通过校验的倒计时 | 计算截止时间、核对身份和编辑前后合同。Engine 与 Recovery 使用同一份判定规则，各自读取时钟、电源和控制台用户 |
| `EngineController` | 空闲、等待开启确认、等待接电、准备变更、已应用、正在恢复。准备变更持有候选合同及其物理归属 | 唯一能提交系统禁眠。当前状态持有唯一命令所有者。准备阶段的快照只发布已确认合同，完成后才发布候选合同 |
| `PowerChangeObserver` | 两服务各自记录正在进行的电源切换或最近一次开放的连续时钟时间 | 两服务按发出时间检查请求是否属于本次唤醒。本地续期也等切换完成。迟到的清理回调无法开放后一次休眠 |
| RecoveryController | 生命周期为启动、就绪、启动中收到退出、退出。许可为无、有效、已撤销。有效许可记住接管标识，等待接电时可为空。只有尚未确认提交的编辑同时保留原合同及编辑标识。记录观察分为无、待核对、待授权预约、已授权预约、可能已写入和待恢复 | 独立决定许可是否还有效。首次启动、重试及启动期间收到睡眠或退出，都先阻止旧写入者，再恢复。撤销保留写入者及首个原因，旧代次不能越过有限诊断历史重新取权 |
| 会话看门狗 | 启动准备、持锁保护、正常解除或独立恢复 | 启动时校验父进程身份和本次接管后取得启用锁。准备期未确认则退出。进入保护后遇到管道关闭、期限已过或续期无效，先核对同一次接管的结束回执。已结清则退出。已提交归还则接手剩余电源工作。否则先阻止原进程继续写入，再处理恢复义务 |
| `RootStore` 与恢复证据 | 无记录、预约、可能已写入、已交还开关、已处理电源但尚未释放记录、结清或无法验证。结清可表示等待接电或会话终止 | 记录一次接管还需做什么。Engine、Recovery 和看门狗共用同一判定。任何回执都不能建立会话 |
| XPC 连接和定时调度 | 就绪与授权请求有答复期限。运行时双方独立发布进度，调度只保留最早截止时间和活动期采样 | 传输完成、定时器和重试都没有开启权限 |
| Recovery 的 App 生命周期 | 接受当前控制台客户端、唯一所有者已申请卸载、正在结束进程或移除安装 | 失去当前控制台 App 时立即撤销已有许可，随后安排恢复。退出进程的宽限期只影响收尾。卸载在原有附着上封闭新请求 |
| [ServiceChannel](../Sources/LidKeepApp/Services/ServiceChannel.swift) | 每条 XPC 通道各自只有未连接、等待确认或已就绪。连接及其标识一起更换 | 过期的确认和断连回调无权改变新连接。请求失败与系统断开只通知一次。主动关闭不触发重连。服务明确拒绝请求时保留连接 |
| [ServiceMaintenance](../Sources/LidKeepApp/Services/ServiceMaintenance.swift) | 当前读取、桌面许可上报、断线后的下一次尝试。它们只在对应的连接生命周期里有效 | 同类刷新合并。失联时让旧任务立即失效。仅在 App 允许时重连，不能重新发出用户命令 |
| [EngineObservations](../Sources/LidKeepApp/Models/EngineObservations.swift) | 服务未就绪、等待授权、连接中、持有已确认快照。连接中暂存同一实例的最新推送 | 首次回复后才可操作。每条已确认连接只认一个服务实例。按修订处理重复和晚到的结果。目标消失、改变或服务更换时废弃旧手势 |
| AppState 的命令 | 可操作、正在执行、重启预约、退出中。AppKit 单独持有系统的退出应答 | 菜单、快捷键、设置、更新与卸载共用入口。重启或退出使此前的快捷键手势失效 |
| 安装与注册 | 已安装、缺失、不完整或等待系统授权。Recovery 应用附着、launchd 和安装器各自提供状态 | 两份[安装原件](../Resources/LaunchDaemons)同时决定安装内容、允许清理的文件和更新频道。App 只在这一对文件齐全且匹配时按已安装处理。[Recovery](../Sources/LidKeepSystem/Services/ManagedServices.swift) 遇到任何未知文件会保留整组。包替换会使旧进程身份失效 |
| 偏好、快捷键、提示与更新 | 本地偏好及输入草稿，按下与松开，中断记录的待提示状态，Sparkle 下载与可安装状态，卡片展示和关闭 | 只产生用户请求或展示结果。`SessionPresentation` 提供运行状态，内部原因保留给诊断。只有 Sparkle 能确认更新已经可以安装 |
| 构建和分发 | 本地构建与验收、Apple 公证与装订、更新资产和签名清单发布 | 回执绑定对应输入和产物。GitHub 清单在对应 ZIP 可取且摘要一致后推进 |

### 接口如何限制状态

[命令中的整数](../Sources/LidKeepCore/EngineCommand.swift)分别由两个值类型约束。自动关闭只接受 0 或 1–1440 分钟，停止电量只接受 20–99。菜单输入和偏好在进入命令前转换。外来请求、恢复许可与快照的解码也必须经过同一构造器。合法值沿用协议中的整数表示。非法消息整体拒绝，避免把错误时长解释为无限期。关闭倒计时时保留的上次选择只由 App 保存。

关闭用「没有会话」表示。进入运行策略的合同一定携带 `SessionTiming` 和 `BatteryPolicy`。不限时无需截止时间，倒计时从经过校验的起点和分钟数计算唯一截止时间，生效区间为左闭右开。菜单和诊断使用的 `KeepMode` 只描述结果。策略入口只会返回继续运行、等待接电或结束。

生产入口用同一组真实时钟、系统电源与已认证的 Recovery 连接创建控制器。原始开关写入、恢复记录的创建与结清、看门狗构造及替换确认回调都留在 `LidKeepSystem` 模块内。单元测试使用 `@testable` 注入替身。编译检查同时覆盖抽象接口和具体类型，包含已经切换到服务 actor 的调用者。这是源码依赖约束。运行时身份由系统签名、进程归属和 XPC 准入另行核验。

### 快照和输出

[XPC 协议](../Sources/LidKeepCore/IPC.swift)第 10 版用 `EngineSnapshot.Control` 区分空闲、切换中和已提交会话。每次进入空闲都生成新标识。切换中没有操作目标。已提交会话同时携带代次、计时、电池策略和应用标记。编辑等待确认时仍显示原合同。系统控制位、归属与会话许可各自有真实来源。判定正在禁眠须同时满足会话已应用、仍有归属、系统开关为真。

[策略](../Sources/LidKeepCore/Policy.swift)只产生运行、等待接电、结束三种结果。只有结束携带 `StopReason`。等待接电允许原会话稍后继续，不能用作撤销原因。健康检查把代次与停止原因合成一份 `SessionRevocation`，只有两项都缺席才表示未报告撤销。接收方不会拿残缺的撤销记录续期。Recovery 使用同一套判定处理持锁核对和锁忙时的写入者检查。只有取得锁并核对记录后才能结清义务。

模式、时长、截止时间和剩余秒数都从同一份会话和采样时刻派生。`--status` 继续输出原有的扁平字段供诊断，传输解码不会从这些派生字段反推许可。App、Engine、Recovery 作为同一包更换，旧协议不能作为当前 App 的就绪依据。[EngineRuntime](../Sources/LidKeepEngine/EngineRuntime.swift) 比较快照内容时忽略采样时间、心跳年龄和计数器。状态改变时，同一份编码数据用于推送和回复。重新计时即便分钟数相同也会改变内容。

### 用户意图的有效范围

按下快捷键时看到关闭，松开时也看到关闭，中间仍可能已经运行并结束过一次。只比较开关或可选的会话代次会把两个空闲期当成同一个。每次收到的快照修订也不适合充当操作目标，因为普通心跳会使修订递增。

- App 在生成菜单动作或按键按下时记住本地操作顺序和观察是否连续。新操作、重启预约、断连、失去可操作状态或换会话使手势失效。同一会话的计时更新、等待接电和恢复供电不打断手势。
- 派发任务前确定目标和期限。任务执行时、桌面检查返回后再次核对。请求发出后，合法的结果推送可能先于回复到达。此时按服务实例和修订接收结果，不能再要求目标仍旧相同。[Apple 关于 actor 重入的说明](https://developer.apple.com/videos/play/wwdc2021/10133/)解释了为什么跨越挂起点需要重新验证状态。
- [请求](../Sources/LidKeepCore/EngineCommand.swift)在创建和解码时共用一条规则。开启须有空闲标识，编辑和手动关闭须有会话代次。查询、心跳与退出清理才可作用于当前状态。App 将退出清理单独命名为 `shutdown`，使用 `pause` 与 `current` 组合。没有操作目标的旧请求和互相矛盾的组合都无法进入服务调度。
- 请求的形状合格仍可能已过期。Engine 在串行执行器上核对调用者、期限和目标身份。过时的空闲标识不能开启下一次运行，旧代次不能编辑或结束新会话。校验到本次空闲后直接开始接管，重复开启不再兼任刷新操作。定时到期和状态刷新由已有的时钟和观察路径处理。
- [运行许可](../Sources/LidKeepCore/Lease.swift)创建时自行生成 UUID，按值编辑保留原标识。Recovery 收到许可时直接按 UUID 解码。消息中的字段仍是 `generation` 字符串。旧恢复记录仍按原始标识读取，以便处理上一版留下的恢复义务。
- 诊断输出沿用 `awake`、`battery` 等字符串和扁平字段。还没有已提交会话时，兼容字段 `mode` 可能为 `paused`。确认退出、移除服务及验证安装均使用 `isIdle`，要求真正空闲且已经交还归属。外部工具持有全局设置时仍需单独核对归属。

### 编辑结束时保留什么

用户把 30 分钟改成 75 分钟，后台刚确认就自动关闭。此时画面应显示关闭，下次选择仍应为 75 分钟。若后来又提交了 45 分钟，迟到的 75 分钟就不能再改写偏好。两次编辑属于同一会话，停止原因也可能相同。

编辑已生效的会话时，匹配当前接管标识和开关的电源通知沿用上次已提交的快照，给 Recovery 留出核验所需的事务锁。通知不能提交编辑或延长看门狗期限。撤销、供电变化和证据冲突仍立即进入安全处理。两端拒绝授权时以同一请求发出时刻关联内部日志。

[Engine](../Sources/LidKeepSystem/Session/EngineController.swift) 只在[提交成功](#两个服务何时改用新设置)后将本次编号放入快照的可选字段 `committedEdit`。它与 Recovery 观察的提交标识来自同一次写入。准备中沿用上次提交，自动接管、心跳、恢复及停止保留该值。下次提交替换它，接受新的开启请求时先清空，即使这次开启最终失败。重启不从磁盘重建。空闲快照不保存设置，编号不给调用方任何控制权限。没有增加文件、请求或用户可见状态。

[Swift 对 actor 调度的说明](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0306-actors.md)指出，串行处理不保证按等待顺序执行。[观察顺序与偏好](../Sources/LidKeepApp/Models/EngineObservations.swift)分别回答两个问题。哪个状态更新，按服务实例和修订号判断。哪些设置可以补回，按[用户选择](../Sources/LidKeepApp/Models/RunOptions.swift)、会话和提交编号判断。诊断历史不参与保存偏好。

| 收到的消息 | 菜单和下次使用的设置 |
| --- | --- |
| 当前有运行中的会话 | 以最新快照为准。关闭倒计时后，只有相应的编辑回复能补回本机记住的时长 |
| 已提交的回复晚于恢复或停止通知 | 回复中的会话要匹配原操作，两条消息还要带有相同且非空的提交编号。只补回已提交的设置，画面和操作目标保持最新 |
| 编辑回复本身已是空闲 | 正常到时或达到停止电量、没有错误且仍处在同一空闲期时，记住这次明确选择。它只供下次使用 |
| 保护失联、过热、取消或其他中断 | 沿用已确认的设置。错误文字为空也不能证明提交成功 |
| 旧服务没提供编号、已断线或被更新操作取代 | 已观察到的运行设置仍有效。缺少证明时放弃用迟到回复补写，不重发命令 |

[Apple 对 XPC 中断的说明](https://developer.apple.com/documentation/foundation/nsxpcconnection/interruptionhandler)允许下一次发送重建连接，连接对象的身份不足以证明后台进程未变。首次连接时可缓存推送，查询回复到达后只比较同一实例内的修订号。已确认的连接收到其他实例的消息时，收回操作入口并重连。[消息次序验收](ACCEPTANCE.md#编辑结果和消息次序)

### 开启、编辑和结束

1. App 在用户触发开启时记录连续时钟和 8 秒截止时间。桌面预检、主线程等待和 XPC 往返都消耗同一份时间。Engine 校验控制台用户、安装、连接和命令归属。显式开启在等待 Recovery 前就占据唯一请求位置。其他连接的开启、编辑或暂停无权改变它。截止时间随原请求穿过 XPC、接管预约和独立确认。
2. Engine 持事务锁写入有期限的接管预约，释放事务锁后等待看门狗和 Recovery。看门狗取得启用锁。Recovery 单独持事务锁核对接管标识、写入者和自己的最新电源读数。等待接电可以登记会话。即使确认期间恰好接电，没有匹配的预约也不会获得写入许可。每次尝试都有独立的阶段。新的接管先持有预约，取得看门狗后才能申请 Recovery 确认。确认返回后才进入提交。申请途中旧看门狗回复和提交后的重复确认都无权推进状态。等待接电和已有接管的编辑无需创建新看门狗。暂停、后到命令和接管失效均可在确认到来前撤销尝试。
3. Engine 核对许可和电源，记录写入意图，再核对一次，提交一次开启请求。确定未调用系统时可以结清预约。一旦调用过系统，即使控制位仍为 false 也要承担恢复责任。提交后释放事务锁，在独立读取队列观察 SleepDisabled。首次立即读，后续只在等待期间按已用时间退避，间隔在 5 到 100 毫秒之间。200 毫秒没有特殊含义。收到 true 后重新取锁，复核本次接管、读数、用户、许可和看门狗，再确认运行。命令、已授予的保护和实时安全条件中最早到期的一项决定能否提交。等待期间只能缩短保护，不能用迟到的回调续期。合盖已发生时，确认生效不能重置锁屏期限。
4. 只有空闲状态接受显式开启。旧空闲标识在进入下一阶段后立即失效。更改电池策略保留截止时间，更改时长从当前时刻重新计时。Engine 将自动接管、显式开启和编辑分开。后两者持有用户应答，只有编辑持有原许可，候选许可由它按值改出。编辑等待确认期间，界面继续显示原设置。原会话以已有证明独立续期。两服务按[同一规则](../Sources/LidKeepCore/Lease.swift)检查原许可，提交时另行检查候选设置。修改请求本身不能延长心跳、证明或倒计时。
5. 所有者关闭、断连或系统休眠先在内存撤销许可，再取事务锁恢复。预约尚未进入写入阶段时直接结清。可能写入且没有交还证明时，提交持久 false 并确认实际控制位，记下已交还开关。随后核对是否仍需请求合盖休眠。两步都完成才能原子移动记录。中断后只继续没有完成证明的步骤。

Engine 先完成电源、归属、安装和用户检查，再读取唤醒时钟和连续时钟。等待接电、申请写入、写入前后均按检查结束时的有效期判断。保护证明必须来自本次系统启动，发出时间不得晚于当前时间，两端核验满 6 秒即失效。电源观察独立计时，即使核验仍有效也必须在电源截止时停止。旧设置与候选设置用同一个时刻判断。第一次校验修改请求时原设置来自本次请求，等待确认后来自同一份保存的上下文。只读快照在读完状态后计算剩余时间，本身不触发写入。定时器已经归零但尚未确认停止时，菜单等待服务报告结果。

### 两个服务何时改用新设置

例如用户把停止电量从 50% 调到 20%。Recovery 批准后、Engine 收到回复前，只有 Recovery 观察到瞬间拔电，电量恰好是 50%。这时必须按原设置结束。如果 Engine 已经提交，之后的同一读数应当允许运行。把批准当成提交会过早解除保护，等下次心跳才解除又可能让已经取消的倒计时误停。

- Engine 对每次编辑分配独立 UUID。同一会话、同一次接管、甚至相同的新设置都可能对应多次编辑。[保护服务](../Sources/LidKeepSystem/Session/RecoveryController.swift)同一时刻只保留一个待提交提议。Engine 串行受理编辑。上次回复丢失时，下一次审批先核对旧编号，随后可替换未提交的提议。心跳只更新同一会话的进度。沿用现有接管时，提交前新旧设置必须都允许继续。等待接电时可以按新设置申请一次独立接管。两种情况下，原会话的结束条件都有效。
- [Engine](../Sources/LidKeepSystem/Session/EngineController.swift)在最终复核通过后公布编辑标识，再按新期限续期看门狗，最后回复。结果仍在等待接电也要公布。公布失败则结束会话并进入原有恢复流程。普通开启、自动接管和续期无需写入。Recovery 在下次检查、心跳或新审批时只认本次标识。提前安排的旧检查可以唤醒一次，但不能直接决定结束。
- [RootStore](../Sources/LidKeepSystem/Session/RootStore.swift)复用已有的 `state.lock`。写入者持有 [flock](https://developer.apple.com/library/archive/documentation/System/Conceptual/ManPages_iPhoneOS/man2/flock.2.html)，Recovery 在锁忙时仍可读取。只有内存中已批准的一条提议能消费该记录。审批时拒绝已经存在的编号。重启后只处理恢复义务，不从文件重建运行许可。
- **读满 16 字节也可能读到半次提交。** [Darwin 允许短写](https://github.com/apple-oss-distributions/xnu/blob/main/bsd/vfs/vfs_vnops.c#L1296-L1333)。直接覆盖 UUID 时，旧值的末尾可能碰巧与新值相同。Engine 先用 [pwrite](https://developer.apple.com/library/archive/documentation/System/Conceptual/ManPages_iPhoneOS/man2/pwrite.2.html) 在偏移 15 写入目标末字节按位取反的值，成功后再从偏移 0 写入整个编号。第一步失败不继续。第二步只写入前 0 至 15 字节时，末字节必然不匹配。固定写零对末字节为零的编号无效。[短写验收](ACCEPTANCE.md#写入失败时保护服务看见了什么)覆盖这两步之间的停顿和第二步的短写。
- 确认只占原来的 16 字节，无需新增文件、持久化同步或第三次 XPC 往返。保留原限制直到读到完整、相符的编号。此规则仅用于一次编辑的单个写入者。后面的电源回执记录已经发生的操作，多个进程可确认同一件事，不能先抹掉另一进程已写好的证明。
- 锁忙时 Recovery 仍须判断是否需要终止停滞的写入者。先读取实际控制位，再看提交记录，最后读取两个时钟。若提交恰在系统读取中完成，可以按新设置判断。无锁检查无法把外部系统、文件和进程调度合成一个原子操作。
- [内部授权消息](../Sources/LidKeepCore/EngineCommand.swift)用 `proposedLease` 提交候选合同。第 10 版把核验通道绑定到已认证会话。普通设置修改沿用同一通道。审批结果明确区分暂时无法受理、拒绝许可、等待接电和允许运行。App、Engine、Recovery 需要配套替换。持久恢复记录和用户可见状态保持兼容。

普通设置修改遇到读取队列忙、事务锁竞争或审批超时，Engine 放弃这次提议。旧会话仍须满足电源、原倒计时、锁屏、看门狗、所有者和独立保护期限。真实撤销、连接失效、控制证据损坏及已经进入系统写入的操作仍执行安全处置。

### 确认编辑时拔掉充电器

已有禁眠和保存新设置有不同的条件。例子是用户原来只允许接电运行，在开启电池运行的确认返回前拔掉了充电器。

- [IOKit 的电源通知](https://github.com/apple-oss-distributions/IOKitUser/blob/323ead896d04424f87184d8f6ff0cce811aab106/ps.subproj/IOPowerSources.h#L289-L317)驱动日常采样。审批和提交各自读取电源，不假定下一条通知会先到。Engine 进入提交时仍保留接管阶段，区分等待、申请和已生效。Recovery 在审批时核对同一接管的记录，和定期检查共用结清流程。
- 运行中的禁眠必须同时满足原设置和候选设置。如果需要等待接电，Engine 或 Recovery 先交还开关，Engine 在确认结清后解除看门狗。低电量、计时到期等结束条件优先。尚未禁眠的等待会话可以申请允许电池运行。
- 仍在等待确认的编辑保留原会话、新设置和一次回复机会。旧设置继续显示，物理状态已切换为等待。迟到的批准只能保存设置。即使已重新接电，下一次禁眠也必须重新取得接管记录、看门狗和独立确认。
- Recovery 的有效许可记住最近批准的接管标识。Engine 的进度消息只能更新原合同内的心跳时刻，两端都要独立核验。已经解除接管时，只有该标识及同一会话的等待回执同时匹配，才允许完成这次编辑，随后消耗该标识。磁盘回执不能单独给出许可。撤销、重启、其他预约和重复回复都不能再使用它。
- 菜单仅在确实没有接电且已确认设置要求接电时显示充电提示。其他等待重新接管的情况沿用「正在切换…」。

已经生效的接管由[同一套规则](../Sources/LidKeepCore/Policy.swift)判断。下表中假定用户、时限、热状态和电量均符合条件。两个服务在各自的决策点使用各自采到的值。开关归属与结清结果在事务锁内核对。锁忙时的独立检查只决定是否应阻止写入者继续。

| 当前证据 | 处理 | 接回电源 |
| --- | --- | --- |
| 原接管仍在，开关为真，两份设置均允许 | 沿用原接管 | 不重复写入 |
| 原接管仍在，开关为真，至少一份设置要求接电 | 先看到限制的服务交还开关，保存等待回执。Recovery 在回复前完成这一步 | 会话仍有效时可按已确认设置重新申请 |
| 原接管仍在，开关被清除或读数未知 | 结束会话并履行恢复责任。即使同时拔电，也不能进入等待 | 需用户重新开启 |
| 同一次接管已有等待回执 | 旧接管已结清，开关关闭是预期结果。收回旧看门狗，不能把回执当作新授权 | 需要新的接管标识和独立确认 |

对应回归见[编辑期间断电](../Tests/LidKeepCoreTests/ActivationInterleavingTests.swift)、[授权与撤销](../Tests/LidKeepCoreTests/RecoveryStateTests.swift)和[菜单投影](../Tests/LidKeepAppTests/AppStateTests.swift)。

### Recovery 如何判断一份预约

用户在等待接电时允许电池运行，Engine 会在同一会话内申请新的接管。此时旧许可仍处于等待接电。Recovery 可能在新申请到达前检查到预约。用「等待接电」直接处理这份新预约会提前将它清掉，用户的修改随即失败。[恢复控制器](../Sources/LidKeepSystem/Session/RecoveryController.swift) 按当前接管的阶段处理。

| 当前证据 | 能决定的事 | 再检查的条件 |
| --- | --- | --- |
| 只看到了待授权预约 | 保留预约到截止时间。旧许可到期、热保护、失去用户或主动撤销仍可停止。仅处于等待接电时保留旧许可。没有收到允许写入的回复，Engine 无权提交 | 预约、旧许可或恢复重试最早到期。重复检查不延长预约。仅看过这份预约又失去记录时，不能据此改动系统 |
| 已授权，写入意图尚未落盘 | 核对该次接管与已批准的许可，电源改变可以提前撤销授权。确定没有写入时只结清记录 | 同时考虑预约和已批准许可的期限。授权之后丢失记录且没有结束回执时，需要考虑可能已经写入 |
| 已有写入意图，尚未确认 | 承担恢复责任。只有相同接管、有效预约和仍允许运行的策略同时成立，Recovery 才允许等待系统生效。禁止编辑借用这份意图 | 到期、撤销或丢失写入者时恢复。不能将旧的 false 当成外部干预，也不能凭 true 建立会话 |
| 已确认生效 | 对应的 Engine 和 Recovery 继续按原许可运行，预约截止不再适用 | 控制位被清除或未知时终止。即使同时拔电也不能自动重开 |
| 已提交归还，控制位尚未确认 | 两个服务和看门狗继续同一次交还。只有明确因拔电交还时可以保留等待会话。终止优先 | 读到 false 才记录交还。已提交的请求在正常传播期间不重复写入 |
| 已交还全局开关 | 不再写开关。若没有电源处理完成的证明，值为 false 时先确认[本次休眠请求仍然有效](#归还开关后何时请求休眠)，再复查合盖状态。若已变回 true，尊重新的控制者 | 读数未知或请求失败时保留余下的义务。重试和重启均重新核对回执 |
| 同一次接管已有电源处理完成的证明 | 不再请求休眠。持事务锁的服务按原有规则释放记录 | 电源处理完毕不能恢复会话，也不能代替释放记录 |
| 当次接管有对应结束回执 | 接受「等待接电」或「会话结束」的结清结果 | 不再为这个接管写入。没有待办、许可或预约时停止轮询 |

Engine 与 Recovery 都调用 [LeaseRules](../Sources/LidKeepCore/Lease.swift) 计算同一许可的剩余时长。客户端和 Engine 心跳各自使用唤醒时间，倒计时和预约使用包含睡眠的连续时间。各自在本时钟里做差，然后取最小值。Recovery 在系统设置读取完成后才取时钟，持锁和锁忙路径共同使用同一份采样与判断。[XNU 时钟定义](https://github.com/apple-oss-distributions/xnu/blob/xnu-11215.1.10/osfmk/mach/mach_time.h#L55-L62) · [Apple 关于减少定时唤醒的说明](https://developer.apple.com/library/archive/documentation/Performance/Conceptual/power_efficiency_guidelines_osx/Timers.html)

同一启动周期的进度保存在原有控制锁文件里。一个固定长度位置记录本次生效确认或尚未完成的归还。摘要绑定会话代次、接管标识、动作和时间。截断、错位、其他接管和旧格式都无法证明完成。这个位置不能替代持久恢复记录。进程重启仍然先阻止旧写入者并接手恢复。

### 为什么交还开关和请求休眠分两步

合盖休眠请求失败时，其他应用可能已接管刚交还的开关。重放整个恢复过程会清掉对方的设置。反过来，仅凭一次 false 就省略恢复，也可能遗漏已写入却还未生效的偏好。[Apple 的偏好实现](https://github.com/apple-oss-distributions/IOKitUser/blob/323ead896d04424f87184d8f6ff0cce811aab106/pwr_mgt.subproj/IOPMEnergyPrefs.c#L1480-L1534)先同步偏好再通知，[pmset 的状态读取](https://github.com/apple-oss-distributions/PowerManagement/blob/d415e45501842834a280930c3eed9186544a67f0/pmset/pmset.m#L1107-L1117)读取这个持久偏好。LidKeep 另从 [IORegistry](../Sources/LidKeepSystem/Power/SystemPower.swift) 读取内核当时的控制位。

恢复方先提交一次持久的 false，原生提交失败才使用备用命令。提交成功就记录进度，再回读系统开关。回读仍为 true 或未知时先释放事务锁。另一个进程可以接手观察。已过原有 2 秒恢复重试间隔且仍明确为 true 时允许重新提交。读数未知时继续观察，保留休眠请求和结清义务。无法记录提交进度时按原有恢复间隔重试。系统提交和软件留证之间仍有崩溃窗口，缺失证明时优先确保安全恢复。

[恢复流程](../Sources/LidKeepSystem/Session/SleepRestoration.swift)和[存储层](../Sources/LidKeepSystem/Session/RootStore.swift)按同一次会话代次和接管标识核对三种事实。它们不能互相替代。

| 已经完成的动作 | 证明和下一步 |
| --- | --- |
| 全局开关已交还 | 在本次接管记录的 `com.ysun.lidkeep.power.returned` 属性写入证明。还须判断是否需要请求休眠 |
| 电源处理完成，但暂时不能释放记录 | 看门狗无权释放记录，或持锁者无法完成改名时，在同一记录的 `com.ysun.lidkeep.power.settled` 属性写入证明。系统接受请求、开盖取消、其他应用接手或原先的清醒时段已结束，都能结束这一步。失败或状态不明不能写入。迟到的开关回执无法覆盖这项证明 |
| 事务结清 | 只有事务锁持有者能把 `owned-switch` 原子改名为 `waiting-switch-…` 或 `restored-switch-…`。正常关闭直接走这一步，省去单独的电源完成记录。安装器仍从 `owned-switch` 判断有无待办 |

只记录开关的归还会有一个问题。看门狗可能已经决定不休眠，服务恢复后却用几秒后的盖子状态重新发出旧请求。单补一份完成记录也有问题，两个进程可以在记录出现前同时开始操作。

因此，开关的归还不等待休眠决策。[恢复方](../Sources/LidKeepSystem/Session/SleepRestoration.swift)可以并行准备电源连接，准备和关闭连接都不持有休眠决策锁。只有最后一步在已核验的状态目录上用 [非阻塞独占锁](https://developer.apple.com/library/archive/documentation/System/Conceptual/ManPages_iPhoneOS/man2/flock.2.html) 串行执行最后的判断、请求和回执写入。进入后先复查对方是否已经完成。即便自己的连接失败，对方的完成回执仍然有效。其他应用的合盖请求和最终系统属性放在锁内复核，避免在检查与提交之间再等待文件读取。看门狗只取自己已有的启用锁和这把短期锁，不反向等待事务锁。遇到竞争立即返回重试。持锁者退出后内核释放锁。若进程在复核、调用系统或写回执时暂停，主动合盖请求仍可能推迟。代价还包括竞争时可能有两份临时连接。[交接验收](ACCEPTANCE.md#两个恢复方如何交接)列出关键中断点。

系统偏好、软件休眠和磁盘回执没有跨接口的原子提交。提前写完成记录可能永久漏掉请求，所以明确处理完毕后才写。若系统已接收请求但进程在留证前退出，后来者会重新检查现场，仍符合条件时可能重复请求。[中断验收](ACCEPTANCE.md#两个恢复方如何交接)覆盖这一限制。开关交还后、第一份回执落盘前崩溃，或回执丢失又没有其他证明时，仍按可能已写入处理。磁盘写入失败还有一个独立的问题，原进程知道已处理到哪一步，接手进程也需要知道。

**记录跟随接管**　写入意图仍通过同步临时文件、原子改名和同步目录提交。[RootStore](../Sources/LidKeepSystem/Session/RootStore.swift) 在改名前用 [fsetxattr](https://developer.apple.com/library/archive/documentation/System/Conceptual/ManPages_iPhoneOS/man2/setxattr.2.html) 创建两个 32 字节的空属性。准备失败时不提交意图，也不改变系统设置。预先写入全零值用于验证可用性，不能证明系统会为后续写入保留空间。

更新进度时，在同一个文件描述符上核对文件身份、接管标识、会话代次和阶段，写入对应摘要，执行 `fsync` 并再查路径。读取日志时从同一个文件取属性。只有完整匹配的摘要有效。两个动作各写自己的属性，无需改写另一方的进度。结清时属性随文件改名，独立读者可以从结清文件复核。取消的预约没有这些证明。下一次有效接管清理旧回执时一同清理。仍可读取旧版本的 `returned-switch-…` 和 `settled-power-…`，新接管不再创建这两类文件。

**持久回执写不进去时**　原进程保留结果，并通过已有的 `state.lock` 将这一步告诉其他进程。文件在系统运行目录中，独立于状态目录。写入方不需要再取事务锁。Engine、Recovery 和看门狗在就绪前各自打开并核验文件，保留描述符到退出。这样即使恢复时无法再打开文件，原参与者仍可交接。事务只在操作期间持有 [flock](https://developer.apple.com/library/archive/documentation/System/Conceptual/ManPages_iPhoneOS/man2/flock.2.html)，拒绝同一实例重入。取得锁后再次核对原路径与文件身份，文件已被替换就不能用旧锁开始新事务。

| 范围，含起点不含终点 | 用途 | 能确认的事实 |
| --- | --- | --- |
| 0–16 字节 | [已批准的编辑](#两个服务何时改用新设置) | 仅确认已有提案的标识。未写过时读到的全零值无效 |
| 16–48 字节 | 交还开关 | 本次接管不再重复交还，仍要判断合盖休眠 |
| 48–80 字节 | 电源处理完毕 | 包含交还开关，不代替事务结清 |
| 80–96 字节 | 失联诊断 | 仅记下 Engine 因保护失联而停止的会话 UUID，不能确认任何电源操作 |
| 96–112 字节 | 看门狗接管诊断 | 隔离原写入者后，记下需要独立恢复的会话 UUID。不能据此取得或结清控制权 |

日志属性与控制文件采用相同的 [SHA-256](https://developer.apple.com/documentation/cryptokit/sha256) 摘要。输入为动作前缀、固定宽度的接管标识和会话代次的 UTF-8 字节。摘要只用于精确匹配。控制文件的读写双方用 [pread](https://developer.apple.com/library/archive/documentation/System/Conceptual/ManPages_iPhoneOS/man2/pread.2.html) 和 [pwrite](https://developer.apple.com/library/archive/documentation/System/Conceptual/ManPages_iPhoneOS/man2/pwrite.2.html) 指定位置。只有完整匹配才缩小恢复义务。迟到的开关确认不会盖掉电源处理结果。新的接管标识不同，不必先清空旧值。没有接管标识的旧记录沿用原恢复规则。

控制文件只供同一次启动的进程交接，不做持久化同步，不能用于重建会话或批准新的控制操作。若两个位置都无法写入，原进程仍在内存保留操作进度。持事务锁的服务可以通过改名结清。没有结清证明的看门狗要把电源处理结果交给其他进程才能退出。若只剩自己知道结果，就在原有重试流程中补交，期间继续占有启用锁，不重复已经完成的操作。代价是持续的写入失败可能延后下一次开启。

日志属性已提交时，即使临时控制文件消失，接手者仍可确认进度。只有控制文件成功时不能依赖它跨重启保留。如果日志和控制文件都无法写入，下一进程可能在原进程补交前重复操作。选择依据见[进度验收](ACCEPTANCE.md#写入失败后谁还记得进度)。

监测中的 `ownershipWrites` 仅统计预约和写入意图两次写入。交接回执、写入失败时的临时确认、最终改名和诊断另计。以上事实都不增加菜单状态。

`last-stop.json` 只保存最近一次停止原因。两个控制器先处理恢复，再尝试记录原因。同代次保留首个原因。诊断文件无法安全读取或写入时，当前进程只在内存保留一条。不会为此修改系统开关、拒绝查询与下一次开启，或启动后台重试。此时跨进程或重启后可能缺失原因，且不能用后来的诊断补写覆盖另一次会话。

Engine、Recovery 和看门狗共用 RootStore 的证据判定。回执按接管标识保存，仍可读取早期构建使用的固定名称回执。后续预约取消不会覆盖旧回执。新的写入完成后，Recovery 已转移观察，新看门狗已接过启用锁，Engine 才清理更早的回执。事务锁忙时，Recovery 在控制读取后核对最新进度。归还一旦提交，这次接管就不能再次开启禁眠。看门狗到期立即接手剩余电源工作，保留原停止原因。只有事务仍未结清、仍占锁且 Engine 心跳已满 8 秒，Recovery 才终止这个进程。心跳期限不延长禁眠许可，也不推迟看门狗恢复。

看门狗把冷启动与接管分开。Engine 写入预约后重读时钟，先读连续时间，再读唤醒时间。启动截止取原请求、原 Recovery 证明、客户端及用户期限的最早值。进程创建和签名检查在控制队列外进行。子进程核验父进程路径、审计令牌、签名及本次启动标识前，不持有启用锁，也不能接管。

验证通过后，子进程先发送接管截止时间。这个时间最多在 2 秒后，且不能超过原启动截止。两端使用同一连续时钟。子进程取得启用锁并核对预约后才发就绪字节。Engine 在管道读取和控制队列处理时分别检查截止时间。之后仍须获得 Recovery 独立授权，首次写入之前就要用有效证明约束看门狗。冷启动、排队和管道重试都不能重置期限。

准备失败时，Engine 先结清预约，再关闭通道。已确认解除时，Engine 发送退场信号并关闭通道。下一看门狗在自己的期限内等待启用锁。日志分列冷启动、接管、回调排队和剩余预算。读取被信号中断或只收到部分数据时仍按原截止时间等待。[Apple `poll(2)` 手册](https://developer.apple.com/library/archive/documentation/System/Conceptual/ManPages_iPhoneOS/man2/poll.2.html)

`/private/var/run` 下的 root 事务锁串行化两服务的电源操作，独立启用锁防止看门狗恢复时下一代写入。状态目录被移除或替换不会换掉这两个锁。恢复记录包含接管标识、会话代次、启动标识和 Engine 进程身份，内存中的会话许可始终独立。写入进程的存活、路径、签名和信号绑定同一个内核审计令牌。若原进程仍存活而身份校验失败，Recovery 保留恢复义务并重试。RootStore 打开并验证状态目录，将记录读取、原子改名和删除绑定到同一目录描述符。写入前后还要核对原路径的设备号、文件号、权限和所有者。原目录被替换时，旧服务不能使用新目录的回执。[Apple 进程接口](https://github.com/apple-oss-distributions/xnu/blob/xnu-11215.1.10/libsyscall/wrappers/libproc/libproc.h)

### 归还开关后何时请求休眠

恢复系统设置后，不能假定 Mac 已经进入睡眠。XNU 公开实现会[写入设置并投递事件](https://github.com/apple-oss-distributions/xnu/blob/f6217f891ac0bb64f3d375211650a4c1ff8ca1ea/iokit/Kernel/IOPMrootDomain.cpp#L2055-L2059)，[处理这个事件](https://github.com/apple-oss-distributions/xnu/blob/f6217f891ac0bb64f3d375211650a4c1ff8ca1ea/iokit/Kernel/IOPMrootDomain.cpp#L8386-L8389)时只更新禁眠状态。另一方面，[软件请求](https://github.com/apple-oss-distributions/xnu/blob/f6217f891ac0bb64f3d375211650a4c1ff8ca1ea/iokit/Kernel/IOPMrootDomain.cpp#L2867-L2895)按软件休眠处理，系统调用不会替应用复查之前的盖子读数。只交还开关可能留下尚未执行的合盖休眠，盲目请求休眠又可能中断已经重新开盖的用户。

**休眠请求何时失效**

全局设置可跨重启生效，主动休眠只属于当时那段清醒时间。两个后台服务都用自己的 [SleepGate](../Sources/LidKeepSystem/Power/PowerChangeObserver.swift) 同时约束接管和休眠请求。[系统确定要睡眠](https://developer.apple.com/library/archive/qa/qa1340/_index.html)或报告已唤醒时，先关闭准入，再排队收尾。[归还设置并答复系统](https://developer.apple.com/documentation/iokit/1557064-ioallowpowerchange)时无需再主动请求睡眠。启动标识不同的记录仍要恢复设置，但不能让另一轮启动的 Mac 睡眠。损坏的记录本身也只能要求恢复。存储不可用时，仍在处理本次接管的进程持有独立的接管标识。

看门狗没有通知回调，新启动的服务也可能错过通知。于是[接管记录](../Sources/LidKeepSystem/Session/RootStore.swift)在原有预约写入里多存一个时间差上界。使用 [XNU 的连续时钟与运行时钟](https://github.com/apple-oss-distributions/xnu/blob/f6217f891ac0bb64f3d375211650a4c1ff8ca1ea/osfmk/kern/clock.c#L1609-L1626)，前者在睡眠期间仍推进。开始时先读运行时钟再读连续时钟，得到差值上界。恢复时反过来读，得到下界。只有下界超过原上界，[这组读数](../Sources/LidKeepSystem/Power/ContinuousTime.swift)才足以说明中间睡过。两次读取间被调度出去只会放宽边界。若读数间隔盖住一次短睡眠，仍可能漏判。这项判断只用于撤销请求。旧格式缺少上界时，仍检查启动标识和实时通知，时钟只能覆盖本次恢复调用。

**发出请求前的最后检查**

合盖策略也可能滞后。[powerd](https://github.com/apple-oss-distributions/PowerManagement/blob/d415e45501842834a280930c3eed9186544a67f0/pmconfigd/PMAssertions.c#L1271-L1343)会根据外屏模式和活动请求更新合盖控制位。[XNU 更改控制位](https://github.com/apple-oss-distributions/xnu/blob/f6217f891ac0bb64f3d375211650a4c1ff8ca1ea/iokit/Kernel/IOPMrootDomain.cpp#L4541-L4568)时没有同步重发两项合盖属性的保证。若另一应用需要合盖运行，LidKeep 可能正是因此而退出。此时只看旧属性就主动休眠，会打断刚接手的应用。

[LidSleepRequest](../Sources/LidKeepSystem/Power/SystemPower.swift)先允许一次快速的开盖否决。若仍有可能需要睡眠，按以下顺序检查。

1. 用 [IORegistryEntryCreateCFProperties](https://developer.apple.com/documentation/iokit/1514310-ioregistryentrycreatecfpropertie) 读取完整属性表。仅当禁眠已关闭、盖子已合上、系统合盖策略允许睡眠时才建立电源连接。只接受布尔值。
2. 连接可能阻塞。连接成功后若清醒时段仍然有效，复用[与启用时相同的判定](../Sources/LidKeepSystem/Power/LidSleepAssertions.swift)，确认此刻没有其他应用持有适用于合盖的请求。即使它曾导致本次退出，也要以当前请求为准。
3. 再取一张完整属性表，三个条件仍同时满足且清醒时段复核通过，才调用一次 [IOPMSleepSystem](https://developer.apple.com/documentation/iokit/1557121-iopmsleepsystem)。连接由不可复制的值持有。提交失败、失去锁、请求过期或已有其他进程处理时都要释放。

| 遇到的情况 | 恢复方的处理 |
| --- | --- |
| 原请求已失效、另一程序已重新禁眠、有活动合盖请求、盖子已打开或合盖策略不要求入睡 | 到此结束，不请求休眠，不再清除开关 |
| 当前仍需判断且必要字段未知、无法查询合盖请求、连接失败或系统拒绝 | 保留休眠请求的恢复义务。重试重新判断现场条件，不能重写已交还的开关 |
| App 退出或移除服务 | [移除检查](../Sources/LidKeepSystem/Services/ServiceRemovalConfirmation.swift)只读电源。整份快照和独立复读必须一致。若收到 Engine 回复，它还须是已空闲状态。禁眠仍开启时仅接受后台刚明确识别的外部设置 |

[XNU 复制属性表时持锁](https://github.com/apple-oss-distributions/xnu/blob/f6217f891ac0bb64f3d375211650a4c1ff8ca1ea/iokit/Kernel/IORegistryEntry.cpp#L543-L558)，但[更新盖子与合盖策略是分开的写入](https://github.com/apple-oss-distributions/xnu/blob/f6217f891ac0bb64f3d375211650a4c1ff8ca1ea/iokit/Kernel/IOPMrootDomain.cpp#L4461-L4500)。单张表能避免应用自行拼接不同时刻的字段，不能把硬件变化、内核发布、用户态检查和睡眠请求合为一个原子操作。最后一次读取之后仍可能开盖。系统返回成功只表示接受该请求。以上源码用于选择实现，不能代替目标机型合盖和外屏实测。

**为什么退出时 App 不补发休眠请求**

读到全局开关为关，无法区分从未接管、正在交还和已经处理完但回复丢失。此前 App 在没有确认时还会发起一次独立请求，既不持有接管记录，也不参与跨进程的最终互斥。[现在 App 的接口](../Sources/LidKeepSystem/Power/SystemPower.swift)只有读取。GUI 和维护入口都由后台依据本次责任决定是否请求，用户无需判断哪个服务还在。若后台和看门狗全部不可用，App 仍可核实开关，不能证明系统已执行合盖睡眠，也不以一次无归属的睡眠指令代替证明。

### 电源和时间

- 供电来源和电量只取自同一张电源快照里唯一在位的内置电池。读取其供电状态和容量，用整数向下取整百分比。缺失、重复、字段无效或 UPS 正在放电时，不授予合盖运行许可。Apple 的开源实现中，汇总接口会另查活动电源，读取失败时还可能返回接电。这里不再借助这个接口推断供电。[电源字段](https://github.com/apple-oss-distributions/IOKitUser/blob/323ead896d04424f87184d8f6ff0cce811aab106/ps.subproj/IOPSKeys.h) · [汇总接口实现](https://github.com/apple-oss-distributions/IOKitUser/blob/323ead896d04424f87184d8f6ff0cce811aab106/ps.subproj/IOPowerSources.c)
- 电源和休眠偏好变化通过同一队列订阅。IOKit 的 `kIOPSNotifyTimeRemaining` 同时覆盖剩余电量估计和供电来源切换。观察者持有每个注册令牌，销毁时逐个注销。休眠确认和开合盖仍走原生电源端口。[IOKit 通知说明](https://github.com/apple-oss-distributions/IOKitUser/blob/323ead896d04424f87184d8f6ff0cce811aab106/ps.subproj/IOPowerSources.h)
- 计时器只负责唤醒检查。服务保留最早时限，提前触发时重新等待，被取消或已处理的时限不能再次提交。健康回调与事务共用同一套会话判定。只有当前连接的证明有效，编辑期间还要核对原合同。App 端按包含睡眠的时间核对回复，即使超时任务尚未被调度也会拒绝迟到结果。[Apple 定时器语义](https://developer.apple.com/documentation/dispatch/dispatchsourcetimer/schedule%28deadline%3Arepeating%3Aleeway%3A%29-24w9r)
- 用户时长、电源和合盖确认采用包含睡眠的单调连续时钟，心跳和身份核验用本次启动内的唤醒时间。两端交换绝对时刻，接收和排队不会增加预算。看门狗接收[两个绝对时限](../Sources/LidKeepCore/SessionProtection.swift)。续期截止取 Engine、客户端、双方核验、两端电源、锁屏确认和用户期限的最早值。Engine 写入前和看门狗读出后都核对旧期限，单次最多授权 5 秒。交还系统开关最多另留 250 毫秒，不能越过任何心跳期限。收尾期间只能确认退场，禁止续期。
- 原生回调先关闭控制入口，再将清理排进服务队列。唤醒清理完成时建立新的受理起点，两服务仅接收此后发出且仍有效的请求。延迟穿过休眠的启动、编辑、暂停与健康请求都无法进入新的受理周期。后台独立持有恢复权限，许可撤销不等待磁盘锁。[Apple 睡眠与唤醒回调](https://developer.apple.com/library/archive/qa/qa1340/_index.html) · [Apple 连续时钟](https://developer.apple.com/documentation/kernel/mach_continuous_time)
- App 保活间隔 4 秒，客户端心跳 20 秒失效，Engine 心跳 8 秒失效。每次保活仍检查桌面冲突。同一连接确认过的相同结果省去重复提交，冲突变化或换连接时重新确认。Recovery 独立核验原生控制权。稳定空闲依赖通知，活动期另有 30 秒遥测补查。通知、快照缓存和图标动画都不能延长许可。
- [健康连接](../Sources/LidKeepSystem/IPC/RecoveryHealthClient.swift)只在就绪和授权时等待答复，各有 2 秒期限。一次成功授权对应一个新的随机标识。Engine 到点后在控制队列核对当前合同和安装有效标记，记录本地进度。进度通知异步发送，最多一条在途。Recovery 按自己的时间表核验，通知先到且已到点时可直接开始同一次检查。单方进度没有续期权。
- 双方从授权时刻起每 2 秒核验。正常时每端每分钟计划 30 次，空闲时无核验定时器。先接收已有结果，再检查下一轮是否到点。错过多轮只补一次，沿用原来的时间表，不因阻塞提高频率。
- [共同核验](../Sources/LidKeepCore/Lease.swift)取 Engine 最近的本地进度和 Recovery 最近一次成功核验的起点中较早者，6 秒后失效。排队、读取、递送和处理都消耗这段时间。只合并不足一个调度刻度（10 毫秒）的正向增量，保留原始时间，绝不向后取整。到期后禁止续期，断连或撤销立即终止授权。编辑提交前保留原合同限制。状态查询无权更新证明。
- [Recovery](../Sources/LidKeepRecovery/RecoveryRuntime.swift)在授权或核验时一并发送电源截止时间，最晚为本次检查通知队列后 5 秒。如有未处理的通知，最晚为第一条通知到达后 5 秒。收紧立即生效。需要放宽时优先随下次核验发送。若电源期限先到且可以放宽，剩余 2.5 秒时单独确认。这个时点取电源窗口的一半，前半段等候正常核验，后半段留给调度和递送。双方复用已有定时器。单独更新只检查已登记的电源通知，不重新采样，不推进共同核验或心跳。
- [电源期限](../Sources/LidKeepCore/Lease.swift)随原有授权和核验消息携带一个标记，说明截止点是否来自尚未处理的通知。两端把不同时间基准上的期限换成剩余时长，按最早到期项判定。已知通知先到期或与失联同时到期，记为电源状态未知。仅核验或通信失效时记为保护服务失联。标记不改变期限。电源读取超时直接触发原有截止检查，避免把缺失的用户信息误判为用户退出。
- 例如第 0 秒授权，第 2 秒开始读取。读取还在等待时，第 2.5 秒可单独检查电源通知，若没有待处理通知，电源期限可推进到第 7.5 秒。此时共同核验仍在第 6 秒到期。若服务从授权后一直没有消息，第 5 秒即失效。迟到的消息不能恢复已经失效的许可。
- 取舍在于递送余量与消息数量。原先按核验间隔留 2 秒，意味着等到第 3 秒才发送。若普通核验在第 2.5 到 3 秒之间完成，提前确认可能多发一条消息。正常按时完成的核验仍合并发送。
- [Recovery 调度](../Sources/LidKeepRecovery/RecoveryRuntime.swift)单独记录恢复重试的绝对时刻，与会话、预约及编辑合同的最早期限取最小值。收到定时回调时重算剩余时间。如果续期已经推后了期限，回调只重新安排下一次检查，不访问控制台、文件或系统开关。撤销、事务冲突和退出仍可直接触发恢复。
- [电源监听](../Sources/LidKeepSystem/Power/PowerChangeObserver.swift)从原生回调首次可见时开始计时，合并通知保留最早到达时间。普通供电通知和盖子消息使用独立通知队列。控制队列若还没处理该事件，已到期的待处理通知也会让旧样本失去效力。此期限不涵盖 macOS 在回调之前的派送延迟。
- 两个服务各自使用[电源缓存](../Sources/LidKeepSystem/Power/PowerSnapshotCache.swift)。通知只登记待办，采样、状态查询、命令预检都不占用续期核验队列。每个服务最多同时执行两次事件读取。每次提交读取时记下它覆盖的通知范围。读取期间的新通知只记录首条到达时间，旧读取成功后从这条通知计算剩余期限。两个读取都忙时，任一空出便可接手尚未覆盖的通知。最早未处理的事件等满 2 秒才启动独立复核，重复通知不能推迟期限。按提交时刻比较结果，旧回复、休眠前的回复和超过预算的结果都不能覆盖新值。电源、控制台用户和接管记录随一次读取返回。每个获接纳的样本都在同一次串行回调里完成策略判断，独立查询也遵循此规则。发现终止条件时先撤销会话许可，再执行恢复。后续正常读数不能撤销这个决定。5 秒仍没有有效样本，盖子状态改为未知并停止。该门限和 Recovery 证明分别判定，任一到期均不能用另一项延长。实际授权、写入前后和恢复仍需按事务要求核对系统值。
- 运行或等待接电时，Engine 将菜单保活和状态查询分配到独立的[有容量上限的只读队列](../Sources/LidKeepSystem/Services/ServiceReadLane.swift)。满载时拒绝新增读取，控制队列仍能处理失效和撤销。读取使用固定的目录和文件描述符，只读接管记录、归还证据及系统状态，不占用事务锁。回到控制队列后复核请求时限、睡眠边界、连接、会话合同和接管标识。两项服务独立比对预期接管记录与实际开关。状态稳定时复用本次观察，不持事务锁或重读开关。查询被新样本超越时，只能复用同一唤醒周期中仍新鲜且匹配合同、用户和开关归属的新观察。落后的保活不能更新新会话。需要切换时在同一事务内生成回复，自动接管也直接发布提交时产生的快照。状态切换、归属未定和证据冲突仍须在事务内核实。只有所属连接的有效保活可以更新客户端心跳，时间取请求抵达时刻。观察不能更新保护证明、启动接管或写入开关。
- 修改倒计时或电池策略时，Engine 用独立队列读取供电、控制台、安装和接管记录，返回时比对原合同及接管标识。活跃会话遇到事务锁争用时拒绝本次编辑，旧合同的续期继续。已接管且读数一致时，用这次新观察同时判断新旧合同，提交前仍由 Recovery 核实接管记录，并在写入边界复核用户、倒计时和电源。需要实际切换、撤销或恢复时，仍走原事务。准备中的提案不能续期。
- Engine 已确认实际写入且接管标识仍一致时，发现系统开关被改回、读数未知或看门狗写入失败，先撤销内存许可，再尝试获取事务锁。锁忙只推迟归还和记录。尚未完成写入的预约、供电切换时交还中的接管记录，仍在事务内核实，避免把正常交接认作外部改写。
- Engine 订阅[控制台用户切换通知](https://developer.apple.com/documentation/systemconfiguration/scdynamicstorekeycreateconsoleuser%28_%3A%29)，通过已有观察路径重查。用户心跳、接管和写入仍核对本人。Recovery 用两个[只读队列](../Sources/LidKeepSystem/Services/ServiceReadLane.swift)并行检查控制台用户和 powerd。接管与编辑时另行并发核验安装路径，例行检查读取文件变更通知维护的有效标记。任一路明确否决便结束本次检查，尚未返回的调用自行退出。只有全部通过且连接和授权仍有效才允许发布。
- [看门狗](../Sources/LidKeepCore/SessionProtection.swift)和服务使用同一对心跳及倒计时上限，编辑提交前同时计入旧值。待处理电源通知从首次进入原生回调起限制后续授权。Engine 直接限制看门狗期限，开启锁屏时还要考虑已排队的合盖信号。Recovery 单独传递自己的电源截止时间。解除电源限制不能延长身份核验的有效期。250 毫秒的交还时间不能用来续期，也不能越过任一心跳的期限。
- [Recovery](../Sources/LidKeepRecovery/RecoveryAccessReader.swift)分别为接管和活动核验保留一个位置。只有成功接管才能替换旧授权。修改设置时，原会话继续按原计划独立核验。审批既不能取消正在进行的核验，也不能刷新证明或更改核验起点。只有读到匹配的提交编号才使用新设置。旧调用尚未返回时，新授权可以借用空出的接管位置。旧结果不再有效。
- Engine 和看门狗分别记录应用时和收帧时的余量。两者可能受不同的截止时间约束，含义与计数范围见下文诊断说明。
- 桌面许可失效立即撤销。普通电源事件的冲突检查在独立队列进行，即使所有计划读取均已阻塞，也可先行撤销。连续事件最多保留一次待查。结果只能撤销同一份合同，不能提供许可。显式接管和恢复仍须执行电源事务。必要的系统调用或调度本身耗尽预算时，按原期限停止。
- App 拒绝所有超时回复。状态或保活读取超时会清空界面中的可操作状态，同一连接可重新核对。修改设置超时保留连接，通过同一会话的有序快照核对实际结果，不重发命令。开启和暂停超时仍断开连接。通信错误、服务替换和桌面限制上报失败不沿用旧授权。
- [健康连接](../Sources/LidKeepSystem/IPC/RecoveryHealthClient.swift)分开处理就绪检查和带合同的续期。开启必须独立确认。准备变更时不能用提议中的合同续期。会话运行或等待接电时，查询只核对已有证明。否则一次空查询就可能推迟下一次心跳，而 Recovery 手中的合同并未续期。合同编码失败时终止本次连接。连接可用、服务健康与是否允许控制各有独立依据。参见 [gRPC 对连接保活与服务健康的区分](https://grpc.io/docs/guides/keepalive/)。
- 允许电池供电时，合盖后从充电器切到健康电池沿用同一会话、倒计时和系统归属。仅接电策略在拔电时交还归属，若机器保持唤醒，接回电源可在原截止时间内重新接管。使用电池且达到阈值、未知电量、未知合盖状态、热压力 serious 或 critical、实际睡眠、用户切换、期限或关键进程失联均结束会话。[Apple 电源变化接口](https://developer.apple.com/documentation/iokit/1523868-iopsnotificationcreaterunloopsou)
- 全局布尔值没有按应用的所有权。并发外部写入者、所有恢复进程同时无法推进或系统持续拒绝写入，均超出软件所能保证的范围。独立恢复的验证假设和硬件边界见[验收](ACCEPTANCE.md)。

### 更新与发行

[已安装 App](../Sources/LidKeepApp/Updates/InstalledUpdates.swift)从签名包和当前服务定义确定更新源。[更新控制器](../Sources/LidKeepApp/Updates/LidKeepUpdater.swift)只保留一个展示状态。检查中、检查结论和可安装版本互斥。可安装版本同时持有展示数据和 Sparkle 提供的安装操作，菜单、设置页和桌面提醒使用同一份数据。三个入口都要传回用户看到的版本名与构建号。两者都相符且 App 仍允许重启时，才调用当前安装操作。关闭卡片只影响本次构建的桌面展示。

[发行候选](../packaging/release_candidate.py)把源码和质量输入、当前签名构建、实机回执、首次安装包和更新 ZIP 连在一起。生成清单与发布复用同一个校验入口。签名清单只含当前版本。上传前核对线上签名、构建号和条目内容，拒绝降级或复用同一构建号发布不同内容。已有完全一致的条目时保留线上签名原文。流程与恢复边界见[分发](DISTRIBUTION.md)。

## 模块与交互

Swift 6 的 MainActor 拥有 AppKit/SwiftUI 状态。两个服务各自以 ServiceActor 串行执行，持锁事务中不挂起。XPC 使用固定角色标识、同签名团队与 UID 边界，回复、超时和断开竞争同一个一次性完成器。App 请求另查当前控制台用户，后台健康接口只接受 root Engine。App 校验 Engine 回复和推送中的版本名、构建号和协议版本。安装器管理模式和开发注册模式共用同一套会话协议。

`Sources/LidKeepCore` 定义合同和纯策略。`LidKeepSystem/Session` 管事务与恢复，`Power` 管系统观测和读写，`IPC` 管身份与通信，`Services` 管安装及调度。两个服务的可执行入口共用 [ServiceHost](../Sources/LidKeepSystem/Services/ServiceHost.swift)。各自的监听和运行逻辑由 `LidKeepEngineService` 和 `LidKeepRecoveryService` 管理，隔离测试直接构造同一份运行逻辑。Engine 在可能失败的初始化全部成功后才创建并[激活内存压力事件源](https://developer.apple.com/documentation/dispatch/dispatch_source_create)，启动中断时能保留原始错误。`LidKeepLauncher` 只启动 App，`LidKeepValidation` 只用于开发验收。

App 内按 App、Models、Menu、Settings、Services、Updates 分工。顶栏使用原生菜单和开合图标。菜单只区分关闭、切换中、等待接电和已开启。切换时保留一行不可操作的提示。低电量和过热拦下用户主动开启时各给一句建议，后台错误留在诊断里。展开时按 Engine 提供的会话截止时间逐秒刷新剩余时间。Engine 为每次观测分配修订号。命令回复和对应推送共用同一快照。首次连接时推送可以先到，App 只缓存最新一份。收到主动查询的回复后，同一服务实例选取较新修订，才开放操作并更新记录、偏好和通知。断连清空缓存，新进程的修订号独立计数。异步恢复后需重新确认先前假设，参见 [Apple 的 Swift actor 设计说明](https://developer.apple.com/videos/play/wwdc2021/10133/)。

[Swift 的 actor 重入规则](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0306-actors.md#actor-reentrancy)允许等待回复时处理其他事件。App 将命令准入与后台工作分开。

- 相同连接上的重复查询共用在途任务。期间需要显式复查注册时，当前读完后再查一次。断线即释放旧任务的位置，旧回复不能更新新状态或清除新任务。等待回复不阻挡退出。
- 桌面变化在派发时取最新状态。等待确认时如有新事件，再采一次。上报过程仍由 Recovery 按连接和序号裁决。退出时取消尚未派发的上报。
- 每段连续断线至多自动尝试五次，间隔依次为 0.2、1、2、4、8 秒。命令和重启预约结束后继续未执行的尝试。自动注册成功后还要收到状态回复，才能算恢复。注册本身达到系统等待上限或需要授权时交回用户处理。显式重试、退出和安装失效会终止前一轮。重连只读取状态，不会重放开启或编辑。

### 打开设置和登录启动

[启动判断](../Sources/LidKeepApp/App/ApplicationLaunch.swift)在 AppKit 交付启动事件时读取[登录项标志](https://developer.apple.com/documentation/coreservices/1556410-launch_apple_event_constants/keyaelaunchedasloginitem)。普通打开直接进入设置。登录项、服务、非默认启动和显式 `--background` 保持安静。再次从访达或聚焦搜索打开时，复用同一个设置窗口。窗口最小化时先还原。切换焦点不会主动打开设置。

本地构建与交互安装共用[启动交接](../Sources/LidKeepApp/App/ApplicationHandoff.swift)。旧进程退出后，系统可能仍将打开事件交给旧实例。等待 Launch Services 移除旧登记后，才向本次应用路径发一次打开请求。限制替代启动，核对返回的应用对象、路径、唯一实例和启动完成状态。交互安装在同一个 30 秒预算内继续核对服务和空闲状态，确认原实例仍在才结束交接。直接打开、登录和更新继续按原生事件分类。

桌面保活只查询持续改写开关的已知应用，并在独立队列检查后台服务文件。检查期间新出现的冲突可以先上报，较早的允许结果不能覆盖新的限制。活动会话复制诊断时取已确认的桌面许可。桌面计时器仍须得到主线程响应，不能让冻结的应用无限维持授权。

Sparkle 立即重启时也会发送普通打开请求。旧进程收到重启回调后暂存目标构建号，确认退出时才写入偏好。新进程读取一次即清除，只对匹配的构建生效。取消退出、更新失败或正常退出时安装不影响下次主动打开。

0.34.2 尚未传递重启来源。从该版本点击「重启」更新时，新进程收到的事件与主动打开相同，会显示一次设置。正常退出后在后台安装仍然安静。

[菜单栏](../Sources/LidKeepApp/Menu/StatusMenuController.swift)首次绘制后记录启动来源、按钮、图标、菜单连接和显示请求。复制诊断时同时读取当前状态。[AppKit 的显示请求](https://developer.apple.com/documentation/appkit/nsstatusitem/isvisible)不能证明菜单栏有足够空间。设置入口独立于图标，重新打开时复用原菜单并补回缺失的图标。

### 哪一份 App 还可以操作

[安装观察器](../Sources/LidKeepSystem/Services/InstallationObserver.swift)跟踪 App、可执行文件和服务状态目录。每个路径分量只登记一次[文件系统事件](https://developer.apple.com/documentation/dispatch/dispatchsource/filesystemevent)，覆盖上级目录被移动的情况。程序文件还监测内容写入。登记完成后按原路径复核，覆盖打开文件到内核登记之间的变化。变更通知在独立队列上使安装失效，随后通知服务或 App。正常写日志不会触发失效。接管、写入和卸载仍核对原路径的设备号和文件号。

启动时先确认能监视这份安装，再启用更新、快捷键和服务连接。不能确认时，菜单和设置显示「请从“应用程序”重新打开 LidKeep」。退出这份副本时没有需要交还的会话，也不联系已安装的后台。

[连接状态](../Sources/LidKeepApp/Models/EngineObservations.swift)把安装失效作为本进程的终点。普通断线允许重连，安装失效则丢弃快照、结束保活并使已有手势失效。迟到的推送、回复与断线事件都不能重建目标或改写设置。把这条规则只放在按钮上仍会漏掉后台推送。

已启动的 App 仍要完成收尾。退出会等已受理的命令返回，然后交还控制并核对恢复结果。依据 [AppKit 的退出协议](https://developer.apple.com/documentation/appkit/nsapplication/reply%28toapplicationshouldterminate%3A%29)，App 在收尾完成后答复系统。不能确认时保持打开。有效副本自动重连，成功后仍保留「暂时无法退出，请稍后重试。」

卸载还要求用户确认指向的原安装仍然有效。等待在途命令、重新连接都可能让其他事件先执行。每次等待结束后，[AppState](../Sources/LidKeepApp/App/AppState.swift)同时核对已收到的失效通知和当前磁盘身份，再决定是否继续。Recovery 另查后台自身的安装、控制台用户和唯一连接。已接收移除请求后，修改登录项和移到废纸篓仍须核对原件。文件系统与跨进程请求之间没有原子事务，不能由此保证真实升级和卸载同时发生时的所有结果。

### 中断后重试需要联系谁

[Apple 对按需服务的说明](https://developer.apple.com/library/archive/documentation/MacOSX/Conceptual/BPSystemStartup/Chapters/CreatingLaunchdJobs.html)区分已登记的通信端点与当前进程。两份文件说明安装器交付了什么，launchd 登记说明请求能送往哪里，进程表说明旧程序是否仍在运行。正常使用仍要求两份原件完整。只有收尾和卸载按[当前可用的服务](../Sources/LidKeepSystem/Services/JobRemoval.swift)选择路径。

| 现场 | 安装前请求停止 | 显式卸载 |
| --- | --- | --- |
| 文件、注册均完整，至少一个进程在运行 | 连接 Recovery，请 Engine 交还控制 | 由 Recovery 确认唯一连接并执行清理 |
| 文件、注册均完整，进程均已结束 | 直接复核电源，避免唤醒服务 | 仍须经 Recovery 授权 |
| Engine 已注销且进程消失，仅 Recovery 还登记着，保留其原件或两份文件都已删除 | 直接复核电源，安装器另查恢复记录 | 单独连接 Recovery 继续清理，不重建 Engine |
| 两份定义、两项注册和全部进程均已消失 | 直接复核电源 | 复核电源后允许处理剩余的 App |

其他不完整组合不允许宣布卸载完成。安装包可以在两项状态均可查、原件未被改动且没有进程时修复残缺安装。任何未知定义、无法确定的注册或必要进程查询都不能当成已清理。没有 Engine 回执时，两次独立读数都必须确认系统禁眠已关闭。

**安装重试多检查一次待办。** 安装器将未结清的 `owned-switch` 交给后台服务处理。两项都登记且有工作进程时，仍由旧 App 正常请求关闭。对由安装器管理的旧版，若工作进程已退出或服务注册不完整，[安装前脚本](../packaging/scripts/preinstall)先核对旧安装和 Recovery 的身份，按需恢复保护服务，等记录结清后再请求原 App 确认停止。[安装后脚本](../packaging/scripts/postinstall)同样等保护服务处理完待办，重新验证交付内容，再允许新 Engine 加载。安装器从文件、注册和义务重新判断下一步，无须更新另一份可能过期的步骤清单。两段脚本共用[作业与恢复检查](../packaging/scripts/verify-jobs)。详见[中断重试](DISTRIBUTION.md)。

[连接准备](../Sources/LidKeepApp/Services/ServiceRegistration.swift)在主线程外查询，等待连接后重新判断。中途条件改变，旧请求终止。菜单卸载不要求 Engine 应答。命令行卸载在两项均可用时会先向 Engine 请求交还，提交移除前还要核对发起请求的 App。文件检查、注册查询和服务执行之间没有系统级事务，Recovery 必须继续做下面的复核。

### 谁确认卸载完成

[Recovery](../Sources/LidKeepRecovery/RecoveryRuntime.swift)接受唯一客户端的卸载请求后封闭新准入。客户端断开，控制器先交还系统设置，再把耗时的服务查询交给后台队列。普通退出只结束进程，保留安装器管理的作业。

1. [移除流程](../Sources/LidKeepSystem/Services/JobRemoval.swift)先核对原安装和两份作业文件，再请求停止 Engine。作业仍存在时只查询，不重复提交停止指令。等待按作业的 20 秒退出时限计，单次查询限时 2 秒。只有只读的注册查询超时才可再查一次，未知返回码仍会阻止移除。超时或无法确认时保留保护，由现有恢复调度重试。
2. Engine 的注册消失后，原控制器在服务队列重新检查恢复记录。若出现新义务，先完成恢复。原安装观察器跨等待和重试保留，核对 App、可执行文件和状态目录。原件已更换时，旧进程结束，不得把卸载许可转给新副本。
3. 再查 Engine 和两份定义，只删除当前仍属于本安装的普通文件。删除部分文件后中断可以从剩余文件继续。最后再确认 Engine 没有重新注册，才请求移除 Recovery 自身。独立开发版通过 [SMAppService.unregister](https://developer.apple.com/documentation/servicemanagement/smappservice/unregister%28%29) 处理内嵌注册，不删除安装包的文件。
4. Recovery 无法等待自己退出。[App](../Sources/LidKeepApp/Services/ServiceRegistration.swift)在收到允许或丢失回执后释放原连接。只有两份定义均已消失、固定路径无残留进程、两个系统作业均已移除，才能完成后续卸载。明确拒绝立即返回。检查在主线程之外执行。

本机 `launchctl help bootout` 提醒 `--wait` 可能一直不返回。当前实现对 `launchctl print` 只使用退出状态，0 表示仍登记，113 表示找不到服务，其他结果均不能确认。113 是在本机核对的约定，仍需在支持的各系统版本实测。[退出时序与反例](ACCEPTANCE.md#服务移除的先后顺序)

### 一次操作能改变什么

菜单、快捷键和设置页都使用 [AppState 的交互标识](../Sources/LidKeepApp/App/AppState.swift)。它由本地操作修订号和[后台目标的连续性](../Sources/LidKeepApp/Models/EngineObservations.swift)共同确定。不直接比较两张快照。心跳或同一会话内的供电变化无需打断输入。目标消失再恢复、换服务、断线、其他操作抢先提交或预约过重启，都会让原输入失效。Engine 收到请求后仍要独立复核请求目标与时限。

- [原生菜单](../Sources/LidKeepApp/Menu/NativeStatusMenu.swift)在显示和跟踪期间保留原操作及更新版本。子菜单重绘不能改掉用户的目标。菜单关闭后才送达的动作读取刚关闭那份选择，下一次重绘只准备下次展示。依照 Apple 的 [menuWillOpen](https://developer.apple.com/documentation/appkit/nsmenudelegate/menuwillopen%28_%3A%29) 和 [menuDidClose](https://developer.apple.com/documentation/appkit/nsmenudelegate/menudidclose%28_%3A%29) 约定，打开与关闭回调不修改菜单项。
- [自动停止设置](../Sources/LidKeepApp/Settings/AutomaticStopSettings.swift)只保存输入中的文字和拖动中的百分比。失焦、提交、松手或离开设置页时，先取走草稿，再检查它能否交给当前会话。失效时显示已确认值。没有拖动过程的键盘与辅助功能调整直接核对当前目标。

每次开启被拦下时，App 尝试提交一条 macOS 通知。系统横幅不可用或提交失败时，顶栏菜单直接显示同一句操作指令，关闭菜单即收起。重复尝试沿用同一个通知标识，成功开启后清除这条提示。

后台保存会话停止时的时间和原因用于诊断，并通过签名快照回报运行中的会话标识。App 只为确认运行过的本用户会话生成中断记录。确认开盖后尝试发送 macOS 本地通知，系统接受请求后按会话标识去重。通知和顶栏菜单统一显示「合盖运行意外中断」。菜单保留提示至下一次成功开启。通知权限在首次成功开启后请求。

`monitoring.powerEvents` 提供本进程最慢的电源事件读取（以秒计，包含排队和已丢弃的回复）、独立复核成功数、无读数到期数。用 `lease-end` 日志按会话代号区分 Engine 停止决定和看门狗接管，时间取连续时钟。若发现开关已经恢复，先核对同代次写入者的失联记录，其次核对看门狗接管。若修正了诊断归因，`observedReason` 保留恢复进程所见的现象。过热、低电量等直接原因不由这些记录改写。

用 `--status` 的 `monitoring.renewals` 查看同一 Engine 内当前或最近一次会话的续期统计。新会话授权成功时清零，同代编辑保留统计。时间单位为秒，统计不参与授权。不同轮次的最大值不能相加。

- `count` 只计入两端共同证据推进且 Engine 已应用的次数。`maxProofGap` 是共同证据时间的最大推进间隔，`minHeadroom` 同时覆盖共同核验与单独电源放宽，按 Engine 应用前共同核验和远端电源期限的较早者计算。`maxProcessing` 计量应用耗时。
- `maxTimerDelay` 是本地进度实际发起相对计划的最大延迟。
- `maxRecoveryGap` 是 Recovery 相邻有效核验起点的最大间隔，`maxRecoveryCheck` 从有效起点计至发布。`maxDelivery` 从发布计至 Engine 收件，`maxQueueDelay` 计量收件后等待控制队列的时间。电源通知的等待时间单列在 `monitoring.powerEvents.maxQueueDelay`。

两端独立核验。用 `service-reads` 中各自的 `sent` 和分段耗时定位慢读取，用会话代次核对看门狗收件。慢事务在释放锁后报告等待和持锁时间。看门狗读完整帧后独立检查旧期限，消息中的后两个时间值仅用于诊断。首条、余量新低或明显延迟时记录 `Watchdog accepted`，正常解除后用 `Watchdog disarmed` 汇总实际延长许可的次数、最小余量与最长递送耗时。只要新截止时间晚于旧值就计入，包括单独的电源更新、锁屏确认和开启时的延长。相同、收紧或仅调整交还期限均不计。因此共同核验推进和看门狗延期须分别统计。诊断不等待确认，也不增加唤醒。进程完全失去调度或被终止时，单侧日志可能缺失。

Engine 判定保护失联时，尝试在已打开的控制文件中写一次会话标识。若看门狗先结束了 Engine，Recovery 可能只看到进程退出或开关已关闭。保存停止记录时，只有代次完全匹配且原因为 Engine 失联、开关被改或等待恢复，才将诊断归为保护失联。该信息不参与续期、撤销或电源决策。写入失败时照常恢复，诊断可能只留下后续现象。正常续期不写此记录。

排查慢调用时，先看 `service-reads` 中的派发、读取与回调排队耗时。再用 `power-claims` 区分查询 powerd 和解释返回数据的耗时，后者包含必要的进程身份检查。两者存在包含关系，不能把时间相加。

App 在主线程通过 `PreferenceStore` 读写倒计时、电池策略和中断记录。生产环境沿用原有 `UserDefaults` 的键和类型，测试只使用内存。启动时读取偏好不创建会话。

等待接电时菜单补充一行说明。显式刷新会重新检查桌面环境，空闲时没有轮询。手动复制的诊断保留供排查的系统详情。设置窗口固定 740×460 pt，侧栏 200 pt，不能移动或缩放，保留最小化。电池模式下始终显示停止电量。倒计时和电量选项在关闭时只改偏好。菜单和快捷键共用同一手势判定。快捷键须完成有效的按下与松开手势，录制、输入源变化、睡眠和退出会废弃旧手势。

设置中保留通用、自动停止、关于三页。Sparkle 在后台下载并验证 App ZIP，收到可安装回调后才允许显示「更新已就绪」。卡片在合盖运行关闭、开盖亮屏、桌面连续 8 秒无输入时出现。AppState 持有重启预约并暂停会话命令，「重启」走正常退出的休眠恢复流程。App 的本地开盖监听让后台空闲且显示器保持点亮时也会重新检查提示。[卡片尺寸与交互](references/UPDATE_REMINDERS.md)

PKG 持有固定路径的 root 作业定义。App、Engine 和 Recovery 位于同一签名 App，安装和升级整体替换该包。三个程序在入口校验固定开发者团队和各自签名标识，通过后才接触本地状态和 XPC。包元数据提供显示版本和构建号，XPC 协议版本由 Core 单独定义。签名更新清单按两项服务定义的摘要提供兼容的 ZIP。旧后台失去包身份时停止接收工作，恢复后结束进程。显式卸载与 PKG 安装负责删除或变更持久的服务注册。[分发与兼容条件](DISTRIBUTION.md)
