# 更新轻提醒

## LidKeep 卡片尺寸

卡片使用固定深灰色 `#1E1E21`。图标与两行文字组成信息组。重启在信息组下方，沿整张卡片横向居中。关闭按钮锚定卡片右上角。所有长度用 pt，发丝线用物理像素。

| 部位 | 尺寸及依据 |
| --- | --- |
| 文字 | 标题 14 pt、medium、`#ECECEC`。版本号 13 pt、regular、`#C3C3C7`。两行排版间隔 4 pt，实际字迹相隔约 8.5 pt。 [Apple 排版](https://developer.apple.com/design/human-interface-guidelines/typography) |
| 图标 | 使用同包的 Finder 图标 `AppIcon.icns`。原图含透明边，可见底座占每边 80%，按 `38 ÷ 0.8 = 47.5` pt 绘制，得到 38×38 pt 底座。右缘距文字 12 pt，垂直对齐两行文字的整体。 [Apple 光学对齐](https://developer.apple.com/design/human-interface-guidelines/icons) |
| 重启 | 胶囊高 28 pt，半径 14 pt。原生大号按钮在本机测得 28 pt 高。按钮使用 13 pt 字号，文字两侧至少各 12 pt。宽度按短按钮宽高比 2.25 向上取至 4 pt 档，`28 × 2.25 = 63`，得到 64 pt。以 195 pt 宽的卡片为例，两侧各留 `(195 − 64) ÷ 2 = 65.5` pt。 [Apple 控件尺寸](https://developer.apple.com/design/human-interface-guidelines/accessibility) · [Spectrum 按钮比例](https://spectrum.adobe.com/web/rsp/components/button) · [Apple 胶囊](https://developer.apple.com/documentation/swiftui/capsule) |
| 关闭 | 28×28 pt 点击区内的叉为 12 pt。20 pt 圆底从点击区每边内收 4 pt。焦点线为 2 pt，外径 22 pt，每边内收 `(28 − 22) ÷ 2 = 3` pt。关闭按钮与 20 pt 的卡片圆角同心，点击区距上沿、右沿各 `20 − 28 ÷ 2 = 6` pt。 [Apple 同心圆角](https://developer.apple.com/documentation/swiftui/concentricrectangle) |
| 留白 | 左、上、下各 20 pt，右侧为 `6 pt 边距 + 28 pt 点击区 = 34 pt`。两行、图文、信息组到按钮分别用 4、12、20 pt，字迹到重启胶囊实测 21.5 pt。实拍中焦点圈距上、右边缘各 9 pt，距版本字迹横向 4 pt。 [Apple 布局](https://developer.apple.com/design/human-interface-guidelines/layout) · [Fluent 2 间距](https://fluent2.microsoft.design/layout) |
| 边线和阴影 | 卡片和重启胶囊的边线为一个物理像素。卡片阴影为黑色 25%，半径 12 pt、向下 8 pt。整枚图标阴影为黑色 52%，半径 3 pt、向下 2 pt。 [Apple 像素长度](https://developer.apple.com/documentation/swiftui/environmentvalues/pixellength) |

卡片按内容取尺寸。以 `LidKeep 0.32.4` 为例，信息组宽 `38 + 12 + 91 = 141` pt，高 38 pt，由图标确定。卡片宽 `20 + 141 + 34 = 195` pt，高 `20 + 38 + 20 + 28 + 20 = 126` pt。非激活 NSPanel 使用四周各 40 pt 的透明画布接住阴影，在鼠标所在屏幕的 `visibleFrame` 水平居中。计算窗口位置时扣除这层画布，卡片底边距可用区域底边 48 pt。

## 交互

| 状态 | 重启 | 关闭 |
| --- | --- | --- |
| 默认 | `#424245` 实心胶囊，白色文字 | `#9A9A9A` 的叉，透明底 |
| 悬停 | 底色 `#4D4D51` | 亮色叉、`#37373A` 圆底 |
| 按下 | 底色 `#37373A` | 亮色叉、`#2F2F32` 圆底 |
| 键盘焦点 | 胶囊内侧 2 pt `#658AFF` 描边 | 悬停圆底与同心的 2 pt `#658AFF` 描边 |

卡片通过鼠标首击响应按钮。局部跟踪区域在 App 非活动时也接收进入和离开事件。点按卡片空白处后，可按 Tab 在两个按钮之间切换焦点，空格激活焦点按钮。鼠标按下或窗口失去键盘焦点时收起描边。关闭的无障碍名称为「稍后重启」。验收在实际 App 内逐态检查，结合实拍核对信息组与重启的间隔、角落圆底及焦点圈的留白。

## 更新流程

Sparkle 自动检查、下载、验签，并准备替换完整签名的 App 包。「更新已就绪」卡片在 `willInstallUpdateOnQuit` 回调后才有内容。普通退出也会应用已准备的更新。由于 ZIP 替换需要写入安装位置，受限账户可以由管理员运行已公证的 PKG 更新。[Sparkle 回调契约](https://sparkle-project.org/documentation/api-reference/Protocols/SPUUpdaterDelegate.html) · [Sparkle 安装包权限](https://sparkle-project.org/documentation/package-updates/)

卡片出现前要求服务已就绪、合盖运行确实关闭、开盖亮屏、LidKeep 不在前台、菜单关闭且没有模态窗口，并且至少连续 8 秒没有键盘或鼠标输入。任一条件失效时收起或延后。同一次等待中的状态通知不重置计时。卡片显示后由用户关闭或操作。

点击重启时核对当前构建及会话状态，并暂停接收新的合盖运行命令。App 原有退出流程确认系统休眠恢复，Sparkle 随后替换并重开 App。若退出被取消，重新满足展示条件时卡片可以再次出现，顶栏和关于页也能重试。

关闭卡片后，已准备的更新仍可从顶栏重启。Sparkle 更新周期结束时清理卡片状态。新构建可再次提醒。

## 验证范围

单元回归覆盖会话占用、关闭去重、新构建替换、取消退出后重试，以及主屏幕和负坐标副屏的底部定位。检查方法与实机范围见[验收](../ACCEPTANCE.md)。
