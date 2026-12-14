# 参与 LidKeep

欢迎提交问题、文档更正和代码改进。涉及合盖运行的设计变更，请先说明用户遇到的情境、预期结果，以及失败后系统如何恢复正常休眠。

## 本地开发

1. 在 Apple Silicon Mac 上使用 macOS 15 或更高版本、Swift 6.2 或更新版本的 Xcode 工具链以及 Python 3.9+。
2. 运行 `./script/check.sh`。首次运行时 SwiftPM 获取锁定的依赖。一般贡献无需开发者证书或管理员权限。
3. 单独运行策略和应用测试可用 `xcrun swift test --filter PolicyTests` 和 `xcrun swift test --filter AppStateTests`。需要独立签名的 App 时，参考[社区构建](docs/MAINTENANCE.md#社区构建)。
4. 新增源码文件时标注 `SPDX-License-Identifier: GPL-3.0-only`，并同步更新[源码清单](script/source-files.txt)。用 `git diff --check` 和 `./script/check.sh` 复查。说明哪些是模拟测试、哪些是实机观察、哪些还没有验证。

维护者的实机故障注入会替换已安装 App、重启后台服务并修改系统休眠设置。普通贡献无需运行这些命令。

## 提交改动

- 让每个改动围绕一个问题。行为改变时补充能复现原问题的测试，必要时同步更新对应文档。
- 反馈问题时提供 LidKeep 版本与构建号、macOS 版本、供电方式、外屏状态、操作步骤和脱敏后的实际结果。敏感问题请按[安全反馈说明](SECURITY.md)处理。
- 只提交有权提供的内容。向本项目提交并拟纳入项目的原创贡献，按 [GPL-3.0-only](LICENSE) 授权，贡献者保留自己的版权。第三方代码或资产需写明来源和许可，保留上游声明。
- 请勿提交证书、私钥、个人日志、签名包或官方品牌素材。请遵守[品牌说明](BRANDING.md)。
