# Using LidKeep

[Back to the README](../README.en.md) · [简体中文](GUIDE.md)

## First install

You’ll need a MacBook with Apple silicon running macOS 15 or later. The app is in Simplified Chinese. The labels below match the menus on your Mac.

1. [Download 0.33.0 (194)](https://github.com/ysun198/LidKeep/releases/download/installer-0.33.0-194/LidKeep-0.33.0-194-arm64.pkg), open the signed and notarized PKG and approve the installation. It installs LidKeep in Applications along with two background services.
2. Click the laptop icon in the menu bar and select **开启合盖运行** (Keep awake).
3. Select **关闭合盖运行** (Stop keeping awake) to let your Mac sleep normally again.

No account is required. LidKeep starts with the feature turned off after installation and at login. The first time you turn it on, LidKeep asks for permission to notify you if a session ends unexpectedly.

> Keep your MacBook well ventilated, especially during demanding tasks. Before putting it in a bag, turn off the keep-awake feature and make sure your Mac is asleep.

## Set a timer

By default there’s no time limit. Under **倒计时** (Timer), choose 15, 30 or 60 minutes, or use **自定义时长…** (Custom duration) to set any duration from 1 to 1,440 minutes.

While the timer runs, the same menu item shows the time left. Choosing another duration restarts the timer. Changing battery settings leaves it running on the original schedule. Choose **不自动关闭** (No time limit) to cancel the timer and keep the session running.

## What happens when I unplug?

Open **使用电池时** (On battery) in the menu bar.

- **继续运行** (Keep running) is the default. LidKeep stops at 20% battery. Change this under **停止电量** (Battery cutoff).
- **正常休眠** (Allow sleep) lets your Mac sleep when unplugged. If the Mac stays awake, plugging it back in lets the same session continue.

A session ends when your Mac sleeps, the timer expires, thermal pressure gets too high, or the battery reaches the cutoff while unplugged.

## Shortcuts and updates

Choose **设置…** (Settings) or open LidKeep again in Finder. Record a global shortcut under **开启／关闭快捷键** (Toggle shortcut). Under **关于** (About), you can see the version, check for updates and copy diagnostics.

Official builds download and verify updates in the background. Once your session has ended and your Mac is idle, click **重启** (Restart) in the **更新已就绪** (Update ready) prompt to restart LidKeep.

## If a session won’t start or ends unexpectedly

- **Conflicting apps.** Quit the apps listed in the notification or the menu, then try again. Downloads, media playback and apps that only prevent idle sleep can continue.
- **合盖运行意外中断** (Session interrupted). Your session has ended. You may see a notification when you open the lid. The menu message disappears the next time you successfully start a session.

If the problem persists, [open an issue](https://github.com/ysun198/LidKeep/issues) with your app and macOS versions, power source and steps to reproduce. Remove any personal information first. For security issues, follow the [reporting instructions](../SECURITY.md).

## Build from source

[0.33.0 (194)](https://github.com/ysun198/LidKeep/releases/tag/installer-0.33.0-194) predates the open-source release. In later official open-source builds, click **GPL-3.0-only** under **关于 → 许可与源码** (About → License and source) to reveal `SOURCE.txt` in Finder. It contains the source URL for that build.

For the current source, use a Mac with Apple silicon, Xcode with Swift 6.2 or later, and Python 3.9 or later. Run `./script/check.sh` from the project root. SwiftPM fetches the pinned dependencies on the first build. The checks require no official certificates or running LidKeep services and leave system sleep settings unchanged.

To build a signed community app, replace the example team ID with your own.

```sh
python3 -B script/build_community.py --team ABCDE12345
```

The script creates `dist/LidKeep Community.app` without launching or installing it. This build has its own identity, uses the system default icon and receives no official updates. The official `build_and_run.sh` script can replace an installed copy and is intended only for a configured maintainer Mac.

[Community builds](MAINTENANCE.md#社区构建) · [Contributing](../CONTRIBUTING.md) · [Architecture](ARCHITECTURE.md) · [Testing](ACCEPTANCE.md) · [Distribution](DISTRIBUTION.md) · [Copyright](../NOTICE)
