# 安装与分发

本地开发使用 `dist/LidKeep.app`，原生 PKG 固定安装到 `/Applications/LidKeep.app`。目标为 macOS 15+、arm64。安装器负责一次管理员授权、文件安装和两项同团队服务的启用，交互安装在确认顶栏 App、后台版本和正常休眠状态就绪后完成。

首次安装直接交付已签名、公证的 PKG。安装器首页展示 [LidKeep 使用与安全须知](../packaging/resources/Welcome.html)，图标取自包内 App。点击「继续」进入启动盘的标准安装确认，再由系统请求管理员授权。日常更新由 LidKeep 自行下载和验签。后台服务定义有变更时，需要能识别旧定义的新版 PKG 和独立的迁移验证。

安装器用 `domains` 限定本地系统安装，`volume-check` 校验启动盘与最低系统版本。两段安装脚本进入时也会核对目标宗卷，避免操作其他系统。摘要显示「LidKeep 已安装。」欢迎页与 Finder 中的 PKG 文件使用同一款叠光图标。发行流程在公证装订后写入 Finder 图标并核对 PKG 摘要。[Apple 安装目标定义](https://developer.apple.com/library/archive/documentation/DeveloperTools/Reference/DistributionDefinitionRef/Chapters/Distribution_XML_Ref.html)

安装器会以 root 身份写入文件，普通用户需要能打开 App。制作 PKG 和更新 ZIP 时，暂存目录和可执行文件使用 0755，普通文件使用 0644，保留符号链接。发布前解包检查权限，即使构建进程使用 `umask 077` 也适用。

## 本地安装包

```sh
./script/build_and_run.sh --build
python3 -B packaging/build_pkg.py
```

`--build` 在提交固定 App 前结束旧进程，开发机已有 PKG 安装时还会同步更新已安装的 App。`build_pkg.py` 封装现有签名 App，生成 `dist/LidKeep.pkg` 和同名构建回执。可用 `--app` 和 `--output` 指定隔离的输入和输出。本地测试包不能写入 `dist/releases` 与 `dist/update-feed`，包括经符号链接指向这两个目录的路径。打包后展开实际产物，核对安装脚本、文件内容、符号链接目标与可执行权限，并重新验证包内 App 的签名。

每项 root 服务定义用固定签名团队、角色标识及绝对程序路径约束启动目标。脚本与构建工具共用签名规则。[构建器](../packaging/build_pkg.py)将同一对原件写入安装内容和 [pkgbuild 的脚本目录](https://keith.github.io/xcode-man-pages/pkgbuild.1.html)。展开成品时两处都要和源码一致。[共用检查](../packaging/scripts/verify-jobs)逐个核对普通文件、root 属主、组与其他用户均不可写、无符号链接以及全部字节。两份都检查完才操作任一服务。

- `preinstall` 校验原有 App 的签名、产品标识和团队，并核对已有的服务文件。允许缺失，以便首次安装或补齐中断的安装。发现任何未识别的文件会在停止旧服务前退出。随后请旧版本确认休眠恢复。同团队的开发版也能参与收尾。Finder 移除 App 后，通过 root、父进程和完整启动路径判断有无工作进程。两项注册均能确认状态且没有恢复义务时，先移除 Engine，再移除 Recovery。每一项只提交一次 `bootout`，随后等待注册消失，以 0.2 秒为间隔重查。查询异常或等待用尽即停止。移除 Recovery 前重新核对文件、Engine 未重新注册且没有新的恢复义务，结束前再检查两项注册、文件和义务。命令返回值不能证明进程已完成收尾。[卸载时的确认责任](ARCHITECTURE.md#谁确认卸载完成)
- 旧安装的恢复记录仍在、服务却没有运行时，先让原 Recovery 处理。要求旧 App 签名有效、安装器管理标志为真、Recovery 定义与原件相符、程序满足本团队 Recovery 的 Developer ID 要求。已登记的作业用 [launchctl kickstart](https://manp.gs/mac/1/launchctl) 启动，不传 `-k`。明确未登记时才加载已核验的原定义。安装器不为修复残缺安装重建 Engine，也不自行更改休眠开关或删除记录。两项都登记且有工作进程时，走正常的旧 App 停止流程。没有原安装或可信 Recovery 时，未结记录继续阻止替换。
- 服务退出和恢复记录消失各有 20 秒等待时间。首次观察到仍在等待时才启动相对计时器。查询和调度延迟都消耗这段时间，已经发出的查询仍需返回。等待结束后复核文件、注册及记录。恢复超时、身份改变或无法查询时停止交接，已经加载的 Recovery 仍可继续恢复。实际总耗时包含命令执行和系统调度。重跑 PKG 从当前状态重新判断，不能跳过安装前步骤直接重放安装后脚本。
- 中断重试时，[当前 App 的停止入口](ARCHITECTURE.md#中断后重试需要联系谁)不会要求已经注销的 Engine 回答。若磁盘上仍是旧版，第一次停止可能连接失败。仅在 Engine 已注销、Recovery 仍登记且没有未结记录时，才观察旧进程是否从运行变成全部退出。在 2 秒内每隔 0.2 秒检查一次。观察到退出后重新核对签名、定义、记录和 Engine 状态，最多再请求一次。旧 App 必须明确确认，失败时保留原安装。此分支只服务于可从旧停止入口直接升级的版本，停止支持这些来源后可移除。
- `postinstall` 和 `preinstall` 回答不同的问题。旧 App 参与正常收尾时核对产品和团队。主动唤起旧保护服务还须满足上面的安装身份要求。新版本必须是这份 PKG 打包时的签名 App。[打包工具](../packaging/build_pkg.py)从最终签名的 arm64 App 提取唯一的 [CDHash](https://developer.apple.com/documentation/technotes/tn3126-inside-code-signing-hashes)，加到安装后的 [Developer ID 签名要求](https://developer.apple.com/documentation/technotes/tn3127-inside-code-signing-requirements)中。相同版本和构建号不足以通过。这个要求只在本次安装时使用，不影响之后由 Sparkle 安装下一版。
- [安装后脚本](../packaging/scripts/postinstall)在交接 App 所有权之前核对 App、两份服务文件和旧注册是否已移除。加载 Recovery 后，等未结记录消失，再核对签名、文件、保护服务已登记、Engine 尚未登记和没有新义务，才能加载 Engine。随后核对整个安装内容、两项注册和恢复记录。命令行安装和无人登录时到此结束。交互安装先以控制台用户身份在后台启动 App。确认同路径的 GUI 已完成启动、后台版本匹配、保护服务健康、会话空闲且休眠已恢复后，再用普通打开请求让同一进程显示设置。这样用户操作开关不会抢在空闲检查前面。就绪检查共用 30 秒期限，单次状态请求最多 8 秒，不能越过总期限。任一步失败都不报告成功。脚本没有自动回滚文件，也不会为消除错误而直接删除 Recovery。重试从安装前检查开始，仍须原服务正常收尾。[中断与重试验收](ACCEPTANCE.md#安装完成的判断)
- 发行检查从 arm64 Mach-O 载入命令读取三项产品程序及五项 Sparkle 程序的目标平台与最低版本。任一程序要求的系统高于 App 声明时停止打包。最低版本上的实际启动仍需另测。

## 发行保护

App、Engine 和 Recovery 启动时由 macOS 校验当前进程的签名。发行版要求同一个 [LidKeep 团队 ID](../Sources/LidKeepCore/Configuration.swift)、各自的签名标识和 Apple 签发的 Developer ID Application 证书。团队内续签证书可以沿用此身份。后台 XPC 与 PKG 服务定义使用同一团队，继续校验角色和调用方身份。[Apple 签名要求](https://developer.apple.com/documentation/technotes/tn3127-inside-code-signing-requirements/)

打包和检查更新归档时逐项校验 App、两项后台程序及 Sparkle 内嵌代码的签名、Hardened Runtime 和权限。发行代码目前无需额外 entitlement。调试授权只在本机 Debug 构建中使用。[Apple Hardened Runtime](https://developer.apple.com/documentation/xcode/configuring-the-hardened-runtime) · [Apple 公证排查](https://developer.apple.com/documentation/security/resolving-common-notarization-issues)

构建将 Sparkle 复制到 App 后，在签名前从该副本移除头文件、模块描述和相应的符号链接。编译使用 SwiftPM 下载的完整框架，App 使用其中的动态库、更新助手及运行资源。发行校验拒绝携带这些编译目录的框架。[Apple 嵌入框架说明](https://developer.apple.com/library/archive/documentation/Xcode/Conceptual/RN-Xcode-Archive/Chapters/xc6_release_notes.html) · [Clang 模块描述](https://clang.llvm.org/docs/Modules.html#module-maps)

三个第一方 Release 程序签名前移除调试与链接不再需要的符号。对应 dSYM 按 Mach-O UUID 存在本机 `dist/debug-symbols/`，供崩溃报告还原。交付文件只从签名 App 组装。Swift 和 Objective-C 运行所需的元数据继续随包交付。[Apple 符号文件说明](https://developer.apple.com/documentation/xcode/building-your-app-to-include-debugging-information)

## 对应源码与品牌

官方图标由维护者在本机单独提供，构建路径为 `marketing/icon-dieguang/LidKeep-Dieguang.icns`，此目录不进 Git。官方签名构建会核对该文件，社区构建不依赖它。见[品牌说明](../BRANDING.md)。

每个正式构建对应一个 Git 提交。打包时核对提交中的文件、内容和执行权限，把完整提交号写入 `dist/releases/*.build.json` 的 `source_commit`。在[源码仓库](https://github.com/ysun198/LidKeep)给这个提交创建 `installer-<版本>-<构建号>` 标签。GitHub 会在 Release 的 Assets 下提供 **Source code (zip)** 和 **Source code (tar.gz)**，无需另传源码附件。

发布说明在安装包旁提供[源码 ZIP 地址](../script/source_notice.py)及下列依赖的上游源码链接。只要二进制仍可下载，就保留对应的源码入口。详见 [GPL 第 6 条](https://www.gnu.org/licenses/gpl-3.0.html#section6)。

- [KeyboardShortcuts 3.1.0](https://github.com/sindresorhus/KeyboardShortcuts/tree/772133d9dbe800fdac0473226822994c5c162c58) 的源码提交由 [Package.resolved](../Package.resolved) 锁定。
- [Sparkle 2.10.1](https://github.com/sparkle-project/Sparkle/tree/ab7d71291238df6e0492143b120c9b696a35f603) 以预编译框架交付。[Package.swift](../Package.swift) 锁定了下载地址和校验值。

首次构建由 SwiftPM 获取依赖。升级时同步核对上游提交、[第三方声明](../Resources/ThirdPartyNotices.txt)和[版本测试](../Tests/PackagingTests/test_open_source.py)。自动更新发布前会核对远端标签指向的提交，匿名下载 GitHub 生成的 ZIP，逐项比较文件路径、内容和执行权限。任何差异都会在写入更新仓库前中止发布。

## 发行机配置

钥匙串需要同一 Apple Developer 团队的 Developer ID Application 和 Developer ID Installer 签名身份。App 与后台程序使用前者，PKG 使用后者。已有的证书可与对应私钥一并导入发行机。签发本机 Developer ID Installer 由团队账户持有人完成。可用身份通过 `security find-identity -v` 核对。[Apple Developer ID 证书](https://developer.apple.com/help/account/certificates/create-developer-id-certificates/)

下方的 `LidKeep-Notary` 是本机钥匙串配置名示例。首次配置的发行机需要有团队公证权限的 Apple 帐户。下面的命令会在终端安全提示中读取 App 专用密码，再存入钥匙串。

```sh
xcrun notarytool store-credentials LidKeep-Notary --apple-id '<Apple 帐户>' --team-id '<开发团队 ID>'
export LIDKEEP_NOTARY_PROFILE=LidKeep-Notary
xcrun notarytool history --keychain-profile "$LIDKEEP_NOTARY_PROFILE"
```

[Apple 公证工作流](https://developer.apple.com/documentation/security/customizing-the-notarization-workflow) · [创建 App 专用密码](https://support.apple.com/102654)

## 发布新版本

在已配置签名、公证和 GitHub 写权限的发行机上，基于公开的 `main` 提交好代码，保持工作区干净。版本号必填，更新说明可省略。

```sh
./script/release.py 0.34.3 "本次更新说明" --dry-run
./script/release.py 0.34.3 "本次更新说明"
```

第一条只预览。第二条会正式发布，**包括 App 自动更新**。示例版本号须换成尚未使用的新版本。默认公证配置为 `LidKeep-Notary`，可通过 `LIDKEEP_NOTARY_PROFILE` 指定。实机检查可能短暂改变休眠设置，请保持开盖、暂停合盖运行并接电。

1. 递增构建号，提交版本和双语下载链接。发布说明从 `Package.resolved` 读取源码依赖，从 SwiftPM 二进制目标与[已核对的提交](../script/release.py)取得 Sparkle 源码链接。
2. 按[改动范围](MAINTENANCE.md#测试与证据)检查。验收、签名、公证通过后，首次安装包和唯一一份更新 ZIP 存放在 `dist/releases/`，签名清单在 `dist/update-feed/appcast.xml`。
3. 给本次提交打标签并核对 GitHub 源码包。安装包和校验文件都能匿名下载且摘要相符后，再推送 `main`。发布自动更新前重新核对标签和工作区，同一次发布只下载一次源码包。
4. 验签线上清单并排除降级、同号异包。确认 ZIP 可下载后再更新清单。上传使用本机已签名的原文，重试同一条目时复用线上原文。
5. 公网验证通过后清理旧 ZIP 和安装发行页，保留源码标签、提交历史、草稿、预发布及含其他附件的发行页。按 UUID 保留最新版的三份 dSYM。缺失或不匹配时不删除符号。清理后可能无法还原旧版独有的崩溃地址。

`LIDKEEP_RELEASE_PUBLISHED` 表示首装和自动更新均已上线。`LIDKEEP_CLEANUP_PENDING` 表示仍有旧文件未清理，已上线的版本继续有效。保留原提交、版本号和说明重试，不要递增版本号。

旧二进制文件的直链会失效。长期分享请使用[最新版下载页](https://github.com/ysun198/LidKeep/releases/latest)。调整最低系统要求或服务频道前，先确认旧用户的升级路径。

网络中断后用相同版本号和说明重跑。保留原提交和 `dist/releases/`，脚本会核对已有回执、草稿和附件，遇到不同内容就停止。公证提交未收到回执时，先按[中断说明](#中断后继续)核实。

### 分步排查

日常发版无需逐条执行。单独检查下载链接时可运行 `python3 -B script/sync_release_links.py`，它按 [Info.plist](../Resources/Info.plist) 更新本地文档。

| 命令 | 输入与效果 |
| --- | --- |
| `./script/check.sh` | 检查当前源码、测试、格式和封装 |
| `python3 -B script/validate_runtime.py --faults` | 在本机生成对应构建的实机运行及恢复验收回执 |
| `packaging/package_distribution.sh package` | 通过发行预检后，用可信时间戳签名 App 和内嵌程序，生成公证输入 |
| `packaging/package_distribution.sh notarize <发行 PKG 路径>` | 先公证并装订 App，从同一 App 生成更新 ZIP 和首装 PKG。签名、公证并装订 PKG 后，在本机暂存签名清单与更新 ZIP。按摘要和提交 ID 续接中断的请求 |
| `packaging/package_distribution.sh appcast` | 从正式 ZIP 生成签名清单并原子替换本机 XML |
| `packaging/package_distribution.sh publish` | 独立核对 Git 标签、源码包和本机签名，发布自动更新并清理旧 ZIP。不会发布首装包 |

执行公证前导出 `LIDKEEP_NOTARY_PROFILE=LidKeep-Notary`。成品在 `dist/releases/`。首装使用通过公证的 `.pkg`。GitHub 更新发布使用同一构建的 `.zip` 和签名清单。[Apple 代码签名](https://developer.apple.com/documentation/xcode/creating-distribution-signed-code-for-the-mac/) · [Apple 公证](https://developer.apple.com/documentation/security/notarizing-macos-software-before-distribution)

## GitHub 更新源

发行版绑定 `ysun198/lidkeep-update-feed` 的签名 `appcast.xml`。App 启动时从签名包读取 HTTPS 更新地址和安装服务的频道，并将该地址交给 Sparkle。更新 ZIP 托管在同仓库的 GitHub Release。App 用 HTTPS 匿名读取这两个文件。更新仓库仅供自动更新使用。源码仓库独立维护，发布源码无需改动更新源或上传首装 PKG。

两项 LaunchDaemon 的原始字节决定更新频道。按 Engine、Recovery 顺序拼接各自的 SHA-256 二进制摘要，再对结果求 SHA-256，以小写十六进制加 `managed-` 前缀。App 只在固定安装位置且两项文件均匹配时启用这个频道。软件检查要求 Debug 和 Release 编译出的频道都与打包程序一致。

构建时和 App 启动时都要求 32 字节 Ed25519 公钥、签名清单和解包前验签。[Sparkle 配置](https://sparkle-project.org/documentation/)。Sparkle 周期检查并在后台下载、验签。合盖运行停止且桌面空闲后，LidKeep 提示重启更新。Sparkle 也可在用户主动退出 App 时安装已经准备好的更新。服务定义变化或安装位置需要管理员权限时，通过 PKG 升级。[Sparkle 发布格式](https://sparkle-project.org/documentation/publishing/) · [Sparkle 安装回调](https://sparkle-project.org/documentation/api-reference/Protocols/SPUUpdaterDelegate.html)

手动更新按检查、下载、验证、准备、安装显示进度和失败阶段。Sparkle 的安装错误可能封装了验签错误，优先使用原始错误码。诊断信息仅记录阶段、错误域和代码。重试由用户发起，仍走完整验签流程。

频道必须来自通过验签的清单。Sparkle 2.10.1 默认允许在长时间验签失败后通过兼容模式恢复更新。LidKeep 将 `SUSignedFeedFailureExpirationInterval` 固定为整数 0，禁止过期后继续使用这份清单。代价是遗失签名密钥时，需要另行提供经验证的 PKG 升级。验签内容包含更新频道，错误的频道可能让 App 和安装器保留的服务定义不兼容。[Sparkle 配置](https://sparkle-project.org/documentation/customization/) · [2.10.1 验签实现](https://github.com/sparkle-project/Sparkle/blob/2.10.1/Sparkle/SUAppcastDriver.m#L121-L157)

## 发行文件与回执

构建号只用于定位文件。同号的其他构建不能复用既有验收记录。[发行候选校验](../packaging/release_candidate.py)核对当前构建的源码、工具链、所有质量输入、三个原始可执行文件和当前服务频道。重新签名后的二进制摘要另存，用于比较首次安装和更新包。发布前还要逐项比对本机签名清单的首项及当前 ZIP，任何一项不符都会在访问 GitHub 前终止。

生成 PKG 和更新 ZIP 时共用一份装订后的 App。向 Apple 提交 PKG 前、生成更新清单及发布前，[同一个检查](../packaging/release_candidate.py)会重新展开最终签名 PKG 和更新 ZIP。逐项核对 App 内所有普通文件的摘要、执行位、符号链接目标，另核对两个守护进程定义、前后两段安装脚本及组件数量。包内 App 和 ZIP 解出的 App 均须通过签名检查。这个检查覆盖内容一致性，安装器执行时的权限和系统行为需要单独实测。

### 中断后继续

- [本地提交](../packaging/release_files.py)分两批。第一批是 App 公证输入，第二批是更新 ZIP 和签名 PKG。每批在同一文件系统准备好文件、校验值和候选记录，再将整个目录移入 `.<构建文件名>.pending`。通过硬链接逐个放到原有路径，最后写入 `.build.json`。文件名可见不代表整批就绪。
- 进程在提交中退出时，重新执行原来的 `package` 或 `notarize` 命令。程序先核对当前输入、原始记录、文件内容与已建立的硬链接，再补齐缺项。第二批还要确认第一批的公证回执。遇到同名异物、记录不符或内容变化时保留现场。已经记录的安装包丢失后，应按摘要恢复原件或更换构建号。
- 本机更新源的清单和 ZIP 在同一目录生成。第一次提交要求目的路径空缺，后续通过 macOS 的目录交换同时切换新旧路径。文件系统不支持时保留原目录并停止。[Apple 对目录交换与排他创建的定义](https://github.com/apple-oss-distributions/xnu/blob/main/bsd/man/man2/rename.2#L129-L146)
- 这些检查针对本地进程退出。未验证突然断电后的磁盘持久性。远端公证只有在本机保存了提交 ID 后才可按 ID 续接。若提交途中断线且没有回执，应先核实 Apple 端的提交历史，以免重复提交。

[公证续接](../packaging/notarization.py)按发行记录中的原始摘要确认提交对象。回执中的公证输入必须匹配。仅接受原始文件，或该回执确认通过并已记录的装订后 PKG。若原子替换安装包后还没写完校验文件就中断，可根据同一回执从原校验值恢复。单独替换校验文件不能授权另一份包。发行目录及本地回执应由可信的构建环境保管。

`dist/releases/` 保存当前发行的 PKG、App ZIP、更新 ZIP 及各自的摘要与公证记录。清理中断后可用同一命令重试。脚本按构建记录识别旧产物，保留待提交目录和未完成的构建。各版本按[验收说明](ACCEPTANCE.md)单独核对。
