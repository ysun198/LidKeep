# 开发与维护

新环境先使用 `./script/check.sh`。在配有本产品签名的开发机上，日常入口是 `script/build_and_run.sh`。默认用同团队的 Developer ID Application 身份构建 arm64 Release，固定产物为 `dist/LidKeep.app`。安装器管理服务时，启动、验证和停止都以 `/Applications/LidKeep.app` 为准。其他开发环境直接运行固定产物。项目不需要本地 Web 服务。SwiftPM 产品、包清单和两项固定依赖在 [Package.swift](../Package.swift)。

| 操作 | 入口及结果 |
| --- | --- |
| 检查代码 | `./script/check.sh` 按下方规则选择检查，`./script/check.sh --full` 强制完整运行，结果写入 `dist/quality-check.json` |
| 检查内存与线程 | 在独立解压目录分别执行 `xcrun swift test --sanitize=address -Xswiftc -warnings-as-errors` 和 `xcrun swift test --sanitize=thread -Xswiftc -warnings-as-errors`。分别运行，避免复用带检测的产物进行签名构建 |
| 编译故障变体 | `python3 -B script/validate_runtime.py --compile-faults` 在独立副本编译全部 Debug 注入点，不运行服务或写实机回执 |
| 检查签名包 | `./script/build_and_run.sh release --check-bundle` 在临时目录构建、签名并检查。Release 还会生成临时 PKG 并展开核对，不执行安装脚本，结束后清理。保留现有安装和清单 |
| 隔离 XPC | `./script/validate_xpc.sh release --isolated` 仅注册随机命名的临时用户服务，验证受信客户端、错标识和临时签名，退出后清理 |
| 构建固定 App／调试 | `./script/build_and_run.sh --build` 构建并替换固定 App，提交前结束旧进程并确认恢复，完成后停在已构建状态。`./script/build_and_run.sh --debug` 构建带调试授权的 Debug，打开 App 并附加 LLDB |
| 验证当前运行 | `./script/build_and_run.sh --verify` 查唯一精确路径 GUI、源码清单、签名、三个二进制、版本和 Recovery 健康。App 完成后台附着后才会返回就绪快照 |
| 读取后台状态 | `dist/LidKeep.app/Contents/MacOS/LidKeep --status` 输出快照、桌面兼容性和已识别的冲突应用。存在冲突时，`controlConflict` 给出操作提示，`conflictingApplication` 列出可归属应用。它可以唤起按需服务 |
| 只读压力 | `python3 -B script/validate_runtime.py --read-only` 在已暂停的签名 App 上并发读取 128 次，核对服务实例、电源状态和归属写入计数。检测到其他控制器时也能执行，不会签发主动运行回执 |
| 正常退出 | `./script/build_and_run.sh --stop` 仅请求当前构建对应路径的桌面 App 正常退出，退出流程确认系统休眠恢复 |
| 验证运行协议 | 用 `./script/build_and_run.sh --verify` 确认后台就绪。开盖、会话已暂停、无已知冲突且系统允许正常休眠时，运行 `python3 -B script/validate_runtime.py --faults`。会实际开启禁眠、暂停测试进程并更换开发构建 |
| 构建本地 PKG | `python3 -B packaging/build_pkg.py` 生成 `dist/LidKeep.pkg` 与安装包清单。发行流程见[分发说明](DISTRIBUTION.md) |

## 社区构建

常规开发用 `xcrun swift build` 和 `./script/check.sh` 即可。需要带应用包和两个内嵌后台服务的调试版时，使用自己的 Apple Development 或 Developer ID Application 证书。将命令中的示例团队 ID 换成自己的十位 ID。同一团队有多个匹配证书时，用 `LIDKEEP_SIGNING_IDENTITY` 指定证书指纹。

```sh
python3 -B script/build_community.py --team ABCDE12345
```

输出为 `dist/LidKeep Community.app`。构建过程不启动、不安装、不覆盖已有 App。再次构建前先正常退出并移走旧社区版。脚本只在临时副本里调整 [Configuration.swift](../Sources/LidKeepCore/Configuration.swift) 的四个身份常量及相应的 plist。编译时，App 和两个服务共用 `org.lidkeep.community.<小写团队 ID>` 标识前缀。恢复记录位于 `/Library/Application Support/<应用标识>`，服务授权由 macOS 的 SMAppService 管理。开发版使用系统默认图标，没有官方更新源和更新公钥。

不同版本仍会控制同一个系统休眠开关。请在单独的测试环境运行，避免同时开启其他版本或类似工具。社区构建仅供本地开发，没有公证。自行分发时，另行配置品牌、签名、安装器和更新渠道，保留对应源码以及可复现构建的团队配置。无需提供私钥。详见[品牌说明](../BRANDING.md)和[分发说明](DISTRIBUTION.md)。

## 独立源码导出

以下命令适合本地试验。正式分发使用[与安装包同一提交的源码包](DISTRIBUTION.md#对应源码与品牌)。

在 LidKeep 仓库根目录运行 `git status --short --untracked-files=all` 检查未提交的改动。用下面的命令对照 Git 跟踪的路径和源码清单。若有差异，逐项确认哪些文件属于交付范围。导出工具读取工作目录，尚未提交的修改也会进入导出包。

```sh
git ls-files | LC_ALL=C sort | diff -u script/source-files.txt -
```

导出目标路径必须未被占用。每次都解压到空目录，避免旧构建缓存复用同一时间戳的文件。归档默认采用清单内最新修改时间。跨检出复现时可将 `SOURCE_DATE_EPOCH` 设为同一提交的 Unix 秒数。

```sh
mkdir -p dist
python3 -B script/export_source.py dist/LidKeep-source.zip
```

`script/source-files.txt` 是逐项审阅的相对路径清单。新增源码、测试、脚本、模板、资源或依赖文件时同步审阅清单。工具按目录核对输入，检查常见凭据、外部路径和链接，统一归档顺序、时间、权限后输出 SHA-256。它只读取工作目录，不遍历 Git 对象。文件名和模式匹配无法证明所有内容均可公开。

首次对外提供源码前，从空目录解压、复核文件和资源授权，再在解出的 `LidKeep/` 运行 `./script/check.sh`。源码仓库、上级工作区和 App 更新仓库各自独立。开发机中的证书、私钥、凭据和构建回执留在本机。

## 本机文件整理

保留当前的 `dist/LidKeep.app`、构建清单、验收回执和最新发行产物。确认线上下载和本机安装后，清理过期安装副本、旧更新暂存目录和重复的源码包。公开版本的源码可从 Git 标签获取。

用 `xcrun dwarfdump --uuid` 对照可执行文件和调试符号。每次[完整发布](DISTRIBUTION.md)成功后，`dist/debug-symbols/` 只保留与最新版三个程序匹配的 dSYM。不同版本可能复用同一份符号，请勿按日期清理。

## 构建与服务

固定身份为 `com.ysun.lidkeep`、`.engine`、`.recovery`，签名证书须属于 LidKeep 团队。两服务共用的 root 状态目录是 `/Library/Application Support/LidKeep`。日常维护先看用户可见状态和签名快照。不能凭一个 PID 或某一刻的 false 值判定持久义务已结束。对精确可执行文件和 PID 操作，已经存在的偏好和其他软件的全局开关均需保留。

PKG 负责 `/Applications/LidKeep.app` 和 `/Library/LaunchDaemons/` 下本产品的两个 plist。正常退出只结束工作进程，注册保留供下次按需启动。显式卸载通过原有 Recovery 连接封闭新请求。Recovery 确认恢复后移除两项受验证的定义。App 等到作业与进程都结束，再次核对启动路径、包与程序的文件身份，随后移入废纸篓。用户偏好和登录启动意图独立于一次运行。仅一项服务存在或定义异常会被识别为安装不完整。

已有 PKG 的开发机通过同团队的签名、固定服务路径复用安装。Run 先准备并校验开发包和安装副本，再关闭上一版。用 [macOS 目录交换](https://github.com/apple-oss-distributions/xnu/blob/main/bsd/man/man2/rename.2#L129-L146)逐个替换已有的 App，最后提交清单。普通异常按相反顺序回退。各路径单独原子替换，进程被强制结束时仍需核对两处构建号和清单。若旧版因包含 root 所有的文件而无法清理，尝试移至废纸篓。无 PKG 的开发机使用 App 内嵌定义和 SMAppService，后台授权由 macOS 管理。系统盘安装、实际 GUI 启动和后台健康验证属于安装器流程。

[两份服务文件](../Resources/LaunchDaemons)就是 PKG 要安装的内容。SwiftPM 用 [embedInCode](https://developer.apple.com/documentation/packagedescription/resource/embedincode%28_%3A%29) 把原始字节编入程序。即使 Finder 已移走 App，Recovery 仍可独立判断哪些文件归本安装所有。开发机没有 PKG 时才从原件派生 SMAppService 版本，改用 `BundleProgram`、随加载启动与保持运行，去掉系统作业专用的启动签名约束。常规资源仍只复制 SwiftPM 当前依赖的 bundle。

**改服务定义需要迁移方案。** 调整团队、服务名或安装路径时，要同时审查服务文件与程序身份。改缩进或行尾也会改变频道。更新前先从已有签名包核对旧定义，决定允许迁移的旧版本，针对升级中断和旧服务留存添加回归，再更新[频道兼容性检查](../Tests/PackagingTests/test_pkg.py)。现有安装遇到未知文件会原样保留并停止覆盖。不要通过关闭核对强行重装。

文件摘要由构建、验收和分发共用的校验工具计算。构建停止期间可清理 `.build/`。保留 `dist/` 中的当前签名产物、回执及发行材料。

## 测试与证据

| 改动范围 | 需要的验证 |
| --- | --- |
| 首次检查，或系统、SDK、Swift 版本变化 | 完整格式检查、Debug 与 Release XCTest、隔离编译、打包测试。发行时重新验证实机 |
| 仅发布工具或打包测试 | 有同环境的完整通过记录时只运行打包测试。回执中的 `reused` 列出复用的项目 |
| 设置视图或版本号 | 重跑软件检查和实际 Release 的生命周期、XPC 验证。故障矩阵的输入和环境完全匹配时可复用 |
| 电源、锁屏、签名、安装、服务协议或未分类工具 | 完整软件检查和实机故障验证 |

[验证规则](../script/validation.py)分别记录构建、实机运行和故障注入的输入。发行候选始终核对完整提交、实际二进制与打包输入。普通发布按需调用 `validate_runtime.py --release`，手动使用 `--faults` 可强制重跑全部故障。两者都可能启动服务并更改电源设置。

软件检查逐一比较 XCTest 通过记录和[SwiftPM 从同一构建发现的用例](https://github.com/swiftlang/swift-package-manager/blob/swift-6.2-RELEASE/Sources/Commands/SwiftTestCommand.swift#L693-L723)。用 `xcrun swift test list --skip-build -c debug` 或 `-c release` 查看清单。漏跑、跳过、重复或替换方法都会使核对失败。按声明模块统计用例，合并和分离的测试包使用相同的规则。Debug 和 Release 还要有相同的有序用例标识摘要。检查无法发现两个配置均未编入的测试或遗漏的业务场景。增加不同测试框架时需要先增加对应的执行证据。

模拟测试使用独立临时目录。子进程共享本轮目录，结束后遗留日志或锁文件会让本轮失败。

- 模型与可注入时钟、电源、文件和进程身份的测试不动系统休眠设置。策略、控制器和协议模型之间通过相同开启与解除前置条件进行交叉核对。Swift 编译正对照应能通过，负对照必须由预期的调用导致失败。普通导入无法直接开关系统禁眠或增删归属记录。只有检查 actor 隔离和恢复协议的两段测试代码使用测试导入。验收回执同时核对两种配置的策略组合数与反例名称，删除关键路径后不能用其他反例凑足数量。
- 软件检查在已登录的 Mac 上运行。电源监听测试在测试进程里注册原生通知、注入局部事件并核对 Mach 端口回收。App 状态测试每个用例使用独立内存偏好，并在结束后检查测试对象已释放。快捷键测试用进程内偏好临时注册 ⌃⌥⇧⌘F19，只把菜单事件发给 XCTest，结束时注销。安装脚本测试在临时目录运行打包工具生成的脚本，用替身记录系统调用。
- 主动实机验证每轮都要核对桌面许可、Recovery 健康、开盖、正常休眠、供电与热状态。新装入的 Engine 必须报告相同版本名和构建号。故障注入使用临时副本，结束后恢复正式构建和用户偏好。
- 若桌面准入中止，先保留当次错误。保护服务没有有效证明时，脚本会附上可用的心跳年龄。服务健康时另行区分明确拒绝和未报告许可。三种情况都停止主动测试。可用 `dist/LidKeep.app/Contents/MacOS/LidKeep --status` 读取下一次观测。后续成功不能还原前一次的原因。
- `script/validate_xpc.sh release` 在临时用户服务上检查实际身份门禁，再检查正在运行的 root 健康入口，共六项。服务缺失或期间更换进程均不能通过。验收客户端、临时服务和故障代码不进入 App。
- 计时故障需要先取得运行中的会话。启动失败会记录原始错误、耗时和可用的快照，标为启动阶段失败。探针异常退出会留下对应场景和错误，停止后续测试。没有会话代次时不能把相邻日志拼到这次验收里，也不能把启动失败记成已验证的保护动作。
- 运行故障脚本在系统临时目录复制第一方输入，按 `// fault-point` 标出的事务边界定位，缺失或重复立即失败。每组只改临时副本，签名 Debug 故障包按正常服务路径运行。40 组覆盖双端核验、本地或远端单独超时、仅远端电源采样过期、收到通知但尚未转发时停摆、首条发布丢失、控制台用户与电源冲突的并行读取、事件和定期核验分别发现冲突时的抢先撤销、桌面主线程停顿、首次开盖突发延迟、通知排队、看门狗递送延迟、电源读取单路和双路阻塞、编辑提交前的电量变化、接管和恢复各边界、进程停顿与持锁、保活读取阻塞、一次调度迟到、控制队列冻结、对端证明交付延迟、连续两轮身份核验变慢、已结清后管道关闭、看门狗确认与重试、确认晚到时的暂停和断连，以及两种超时。写入意图落盘后超时，实机采样应全程未见禁眠。原生写入确认后人为延迟返回，必须采到短暂禁眠，收到回复时开关已经恢复。两组都不能确认开启，最终要核对无归属、正常休眠与原进程仍在。所有权用例让第二个签名连接在开启确认期间主动发送暂停、修改和开启。三个请求必须被拒绝，原请求随后正常完成。收尾恢复候选包、运行偏好及原有中断提示记录。
- `edit-before-commit` 用 21% 的停止电量开启，再请求改为 20%。仅在临时 Recovery 进程批准而尚未发送回复时，注入一次电池供电且电量为 21% 的采样，立刻恢复真实读取。核对原会话因原阈值被 Recovery 结束、开关恢复、App 和两个服务未替换。盖状态及系统禁眠开关仍取真实读数。该项不验证物理拔电通知。
- `after-switch-return` 只在 Engine 写妥交还回执后、请求合盖休眠前暂停它。分别核对进程已暂停、暂停期间独立读取到开关关闭、旧进程退出和新实例空闲。耗时含重启和就绪检查。全程开盖，此项没有证明实体合盖后系统已睡眠。
- Release 流程逐轮执行设置 60 分钟、更改电池策略、关闭倒计时、恢复电池策略和心跳，共 20 轮。每个回复都要验证实例与代次相同、修订推进、归属写入次数不变、设置与请求一致。新计时的起点在本次请求期间，其他操作不可重置时限。另做 10 次启停，每次开启须有不同代次。仅累加操作总数不能通过。
- 运行判定和后续读取回执共用同一组故障条件。每个进程故障须看到对应暂停、退出或看门狗退场，检查开启应答、恢复时限和连续的电源复查。慢启动、提前退出和超时按顺序核对，检查失败后的两次重试。回执用于防止错用和遗漏，具有文件写权的主体仍能修改它。
- 完整运行回执还绑定 OS 构建、Swift／SDK、三项 Release 二进制摘要和测试输入。仅当安全源码、验收工具和环境一致，纯界面改动才可复用已有的故障部分，最终 Release 的正常生命周期仍要实测。归档证据按原构建解读。[验收方法](ACCEPTANCE.md)
- 新的系统回调需明确执行队列，原生 XPC 失效／错误闭包显式 `@Sendable`。保护服务只获得恢复能力，GUI 只能读取系统休眠开关。为日志、推送去重或呈现增加的值不能参与许可决策。

## 界面与依赖

KeyboardShortcuts 管理快捷键录制、清除及系统冲突。应用级控制器持有一次注册，视图可反复打开。修改时检查按下／松开之间的状态变化、录制、输入源变化及与系统菜单的交互。保留第三方资源 bundle 和声明。

Sparkle 负责更新调度、下载、校验和安装。升级依赖后，在已安装的签名 App 用独立密钥验证后台下载、可安装回调、桌面提醒和重启。菜单和关于页共用重启动作。关于页显式检查也走后台路径。[提醒的视觉和行为约定](references/UPDATE_REMINDERS.md)

`check.sh` 的封装测试使用临时密钥、临时应用标识和只监听本机回环地址的清单。先用当前 Sparkle 检查正常签名、错误频道、版本相同和验签连续失败 50 天。随后编译实际更新控制器和测试入口，临时签名两份测试 App。在回环地址下载 ZIP，校验退出换包后签名和每个文件的摘要。错误签名及中断下载须保留原包，缺少频道时不得下载。临时密钥、偏好与缓存按随机标识清理。另检查慢下载、更新助手超时后手动重试、启动入口和静默重启。回执必须包含 [validation.py](../script/validation.py) 中的九项 Sparkle 检查。测试没有配置系统服务，也没有验证正式包的权限、Gatekeeper 或公证。单独运行时先在本目录解析 SwiftPM 依赖，再执行 `python3 -B -m unittest Tests.PackagingTests.test_sparkle`。

验收桌面提醒时，从更新就绪开始等待键鼠空闲，并核对桌面上实际显示的卡片。桌面卡片的重启动作和顶栏菜单的备用重启动作分别记录。

源码包包含 GPL 授权的顶栏 PDF。官方叠光图标在仓库外单独管理。替换资源时核对来源和授权，再验证顶栏明暗外观、静态首尾帧与减少动态效果。
