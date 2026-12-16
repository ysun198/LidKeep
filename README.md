# LidKeep 0.33.0 (194)

[安装包与校验值 / Installer and checksum](https://github.com/ysun198/LidKeep/releases/tag/installer-0.33.0-194) · [GPL-3.0-only](LICENSE) · [品牌与图标 / Branding](BRANDING.md)

本包保留了 194 的源码、安装脚本和测试。请在运行 macOS 15 或更高版本的 Apple 芯片 Mac 上使用 Swift 6.2 工具链。在解压后的 LidKeep 目录中执行以下命令。

This archive contains the code, installer scripts and tests for build 194. On an Apple silicon Mac with macOS 15 or later and the Swift 6.2 toolchain, run these commands from the extracted LidKeep directory.

~~~sh
xcrun swift build -c release
xcrun swift test -c release
~~~

SwiftPM 会自动获取 KeyboardShortcuts 源码和 Sparkle 预编译框架。以上命令无需单独管理的官方 App 图标。打包时请参阅[构建说明](docs/MAINTENANCE.md)。

SwiftPM fetches the KeyboardShortcuts source and the prebuilt Sparkle framework. The commands above work without the official app icon. See the [build notes](docs/MAINTENANCE.md) for packaging.

依赖源码 / Dependency sources · [KeyboardShortcuts 3.1.0](https://github.com/sindresorhus/KeyboardShortcuts/tree/772133d9dbe800fdac0473226822994c5c162c58) · [Sparkle 2.10.1](https://github.com/sparkle-project/Sparkle/tree/ab7d71291238df6e0492143b120c9b696a35f603)

[架构](docs/ARCHITECTURE.md) · [测试与验收](docs/ACCEPTANCE.md) · [安装与分发](docs/DISTRIBUTION.md) · [第三方声明](Resources/ThirdPartyNotices.txt)
