# LidKeep

[简体中文](README.md) · **English**

LidKeep is a macOS menu bar app that keeps your MacBook awake when you close the lid. It works on battery power, even without an external display.

You’ll need a MacBook with Apple silicon running macOS 15 or later. No sign-in is required. LidKeep starts with the keep-awake feature turned off, both after installation and at login.

## Using LidKeep

The app’s interface is in Simplified Chinese. The labels below match what you’ll see on your Mac.

1. **Install the app.** Open the signed and notarized `.pkg` installer and follow the prompts.
2. **Keep your Mac awake.** Click the menu bar icon and choose **开启合盖运行** (Keep awake with lid closed). Choose **关闭合盖运行** to turn it off. You can also set a system-wide keyboard shortcut in **设置…** (Settings).
3. **Set an optional timer.** By default, there’s no time limit. Choose **倒计时** (Timer) for 15, 30, or 60 minutes, or enter a value from 1 to 1,440 minutes in Settings. The menu shows the time remaining and updates every second. Choosing a new duration restarts the timer when the background service accepts the change. Changing battery settings leaves the timer running on its original schedule.
4. **Choose what happens on battery power.** By default, LidKeep stays active when you unplug your Mac and stops when the battery reaches 20%. Change the threshold under **停止电量** (Battery cutoff). To let your Mac sleep when unplugged, choose **使用电池时** (On battery) → **合盖后休眠** (Sleep with lid closed). If your Mac stays awake, plugging it back in lets the same session continue.

A session ends when your Mac sleeps, the timer expires, thermal pressure gets too high, or the battery reaches your chosen threshold while unplugged.

**Keep your MacBook well ventilated with the lid closed.** Avoid putting it in a bag while it’s running demanding tasks.

### Conflicts and interruptions

When you turn LidKeep on from the menu or with the shortcut, it checks the system sleep setting and looks for other apps controlling sleep when the lid closes. If there’s a conflict, a macOS notification tells you which apps to quit. If banners are unavailable, LidKeep opens its menu and shows the same message. Once you’ve resolved the conflict, turn LidKeep on again.

You can keep playing media, downloading files, and using apps that only prevent idle sleep.

The first time you start a session, LidKeep asks for permission to send notifications. If a session ends unexpectedly, you may receive a notification when you open the lid. The menu also shows **合盖运行意外中断** (Session interrupted) until you successfully start another session.

### Settings and updates

Open LidKeep again from Finder or choose **设置…** (Settings). Under **关于** (About), you can see the version, find the license and source code, check for updates, and copy diagnostics.

Official builds download and verify updates in the background. When an update is ready, LidKeep waits until your session has ended and your Mac is idle before showing **更新已就绪** (Update ready). Click **重启** (Restart) to restart LidKeep and apply the update.

## Repository layout

| Path | Contents |
| --- | --- |
| [Sources](Sources) | Menu bar app, session contracts, macOS integration, two background services, and a standalone validation client |
| [Tests](Tests) | Regression tests for policies, controllers, the finite-state model, the UI, and packaging |
| [Resources](Resources) | App version and metadata, service definitions, and third-party notices |
| [script](script) | Build, signing, and local validation tools |
| [packaging](packaging) | PKG creation, installer scripts, notarization, and the update feed |
| `.build/` | SwiftPM dependencies and build caches that can be regenerated |
| `dist/` | Local builds and validation records, including release artifacts in `releases/`, staged updates in `update-feed/`, and previous results in `history/` |

## Development

Use a Mac with Apple silicon, Xcode with Swift 6.2 or later, and Python 3.9 or later. SwiftPM fetches the pinned dependencies on the first build. Start by running the local checks from a clean checkout.

```sh
./script/check.sh
```

These checks require no official signing certificates or running LidKeep services. They leave system sleep settings unchanged.

You can also run the policy tests and app state tests separately.

```sh
xcrun swift test --filter PolicyTests
xcrun swift test --filter AppStateTests
```

Session tests use test doubles. Update tests create two temporarily signed apps with random identifiers in the system temporary directory. Sparkle downloads the update over a local loopback connection and replaces the test app when it quits. The tests leave the production feed and your installed copy of LidKeep untouched.

### Build a community version

To sign a development build with your own Apple development team, replace the example team ID below with yours.

```sh
python3 -B script/build_community.py --team ABCDE12345
```

The script creates `dist/LidKeep Community.app` without installing or launching it. Community builds use a separate app identity and the system default icon. They don’t receive official updates. See the [community build guide](docs/MAINTENANCE.md#社区构建), [contribution guide](CONTRIBUTING.md), and [security reporting instructions](SECURITY.md) (in Chinese).

**Use `./script/build_and_run.sh` only on a development Mac configured for official signing.** It quits the running instance and replaces `dist/LidKeep.app`. If you installed the PKG, it also replaces the copy used by the system services. The signing identity, service paths, recovery journal, and update feed identify a single installation. Independent distributions need their own app and service identifiers, state directory, signing identity, and update feed to keep permissions and state separate.

## License and source code

LidKeep’s original code, tests, build and installation scripts, documentation, and menu bar artwork are licensed under the [GNU General Public License, version 3 only](LICENSE) (`GPL-3.0-only`). See [NOTICE](NOTICE) for copyright and warranty information. You may use, modify, and commercially distribute the software. When distributing it, retain the license notices, provide the corresponding source as required by the GPL, and identify your changes and their dates.

The LidKeep name and official app icon are covered separately by the [brand guidelines](BRANDING.md). The official icon and signing credentials are excluded from the source archive. See [third-party notices](Resources/ThirdPartyNotices.txt) for the KeyboardShortcuts and Sparkle licenses.

In official open-source builds, open **关于** (About) and click **GPL-3.0-only** next to **许可与源码** (License and source). Finder will show `SOURCE.txt`, which contains the source URL for that exact build.

Further documentation is available in Chinese on [architecture](docs/ARCHITECTURE.md), [automated checks and hardware testing](docs/ACCEPTANCE.md), [development and maintenance](docs/MAINTENANCE.md), and [packaging, notarization, and installation](docs/DISTRIBUTION.md).
