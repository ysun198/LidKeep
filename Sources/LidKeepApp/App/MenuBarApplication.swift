import AppKit
import Darwin
import LidKeepCore
import LidKeepSystem
import OSLog

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private enum ExitState { case running, quitting, uninstalling, servicesRemoved }
    private var exitState = ExitState.running
    private var terminationSignals: [DispatchSourceSignal] = []
    private var installation: InstallationObserver?
    private var legacyInstallationRemoved = false
    private var lidObserver: PowerChangeObserver?
    private let lockDesktop = NativeLidLock()
    private let inBackground: Bool

    init(inBackground: Bool) {
        self.inBackground = inBackground
        super.init()
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        ConflictNotifications.installDelegate()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let launch = ApplicationLaunch.current(notification, inBackground: inBackground)
        NSApp.setActivationPolicy(.accessory)
        let installerManaged = ManagedServices.usesInstaller
        installation = try? InstallationObserver(queue: .main) { [weak self] in
            Task { @MainActor in
                guard let self, self.installation != nil else { return }
                self.legacyInstallationRemoved = !installerManaged
                AppState.shared.installationUnavailable()
                self.requestTermination()
            }
        }
        if installation?.matchesInstallation != true {
            installation = nil
            AppState.shared.installationUnavailable()
        }
        installApplicationMenu()
        StatusMenuController.shared.start(launch: launch)
        // Leave only the menu and diagnostics on a copy that cannot be watched.
        if installation != nil { startServices() }
        if launch.opensSettings { openSettings() }
    }

    private func startServices() {
        LidKeepUpdater.shared.start()
        let workspace = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            workspace.addObserver(self, selector: #selector(runningApplicationChanged(_:)), name: name, object: nil)
        }
        for name in [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification] {
            workspace.addObserver(self, selector: #selector(screenReturned), name: name, object: nil)
        }
        workspace.addObserver(
            self, selector: #selector(screensSlept), name: NSWorkspace.screensDidSleepNotification, object: nil)
        for name in [NSWorkspace.sessionDidBecomeActiveNotification, NSWorkspace.sessionDidResignActiveNotification] {
            workspace.addObserver(self, selector: #selector(refreshUpdateReminder), name: name, object: nil)
        }
        let lidLock = LidLockController(desktop: lockDesktop)
        lidObserver = try? PowerChangeObserver(
            queue: .main,
            action: { _ in
                Task { @MainActor in
                    StatusMenuController.shared.refreshUpdateReminder()
                    StatusMenuController.shared.presentInterruption()
                }
            },
            lidChanged: { lidLock.lidChanged(closed: $0) })
        AppState.shared.attachLidLock(lidObserver == nil ? nil : lidLock)
        AppState.shared.start()
        GlobalShortcutController.shared.start()
        for value in [SIGTERM, SIGINT] {
            signal(value, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: value, queue: .main)
            source.setEventHandler { [weak self] in self?.requestTermination() }
            source.resume()
            terminationSignals.append(source)
        }
    }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard exitState == .running else { return false }
        StatusMenuController.shared.restoreVisibility()
        openSettings()
        return false
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    @objc private func screensSlept() {
        lockDesktop.displaySleepChanged(true)
        refreshUpdateReminder()
    }
    @objc private func screenReturned() {
        lockDesktop.displaySleepChanged(false)
        refreshUpdateReminder()
        Task {
            await AppState.shared.refresh()
            StatusMenuController.shared.presentInterruption()
        }
    }
    @objc private func refreshUpdateReminder() { StatusMenuController.shared.refreshUpdateReminder() }

    @objc private func runningApplicationChanged(_ event: Notification) {
        guard let app = event.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
            let id = app.bundleIdentifier, DesktopCompatibility.observesLaunch(of: id)
        else { return }
        AppState.shared.desktopApplicationsChanged()
    }
    func applicationWillTerminate(_ notification: Notification) {
        if let build = LidKeepUpdater.shared.relaunchBuild {
            ApplicationLaunch.recordRelaunch(build: build)
        }
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        lidObserver = nil
        GlobalShortcutController.shared.stop()
    }
    func applicationDidBecomeActive(_ notification: Notification) {
        guard installation != nil else { return }
        StatusMenuController.shared.refreshUpdateReminder()
        Task { await AppState.shared.refresh() }
    }
    func applicationDidResignActive(_ notification: Notification) {
        StatusMenuController.shared.refreshUpdateReminder()
    }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        switch exitState {
        case .uninstalling: return .terminateCancel
        case .servicesRemoved: return .terminateNow
        case .quitting: return .terminateLater
        case .running: break
        }
        guard let quit = AppState.shared.beginQuit() else { return .terminateCancel }
        exitState = .quitting
        GlobalShortcutController.shared.suspend()
        Task { @MainActor in
            let restored = await quit.value
            if restored && legacyInstallationRemoved {
                try? ServiceRegistration().setLoginEnabled(false)
            }
            if !restored {
                exitState = .running
                LidKeepUpdater.shared.restartCancelled()
                GlobalShortcutController.shared.resume()
                StatusMenuController.shared.restoreVisibility()
            }
            sender.reply(toApplicationShouldTerminate: restored)
        }
        return .terminateLater
    }

    private func installApplicationMenu() {
        let root = NSMenu()
        let application = NSMenuItem()
        let menu = NSMenu(title: "LidKeep")
        application.submenu = menu
        root.addItem(application)
        let settings = NSMenuItem(title: "设置…", action: #selector(openSettings), keyEquivalent: ",")
        settings.target = self
        menu.addItem(settings)
        let close = NSMenuItem(title: "关闭设置", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        menu.addItem(close)
        let showMenu = NSMenuItem(title: "显示 LidKeep 菜单", action: #selector(showStatusMenu), keyEquivalent: "m")
        showMenu.keyEquivalentModifierMask = [.command, .control]
        showMenu.target = self
        menu.addItem(showMenu)
        menu.addItem(.separator())
        if installation != nil, ManagedServices.usesInstaller,
            (try? InstallationObserver.bundleURL().path) == Configuration.installedAppPath
        {
            let uninstall = NSMenuItem(title: "卸载 LidKeep…", action: #selector(uninstallApplication), keyEquivalent: "")
            uninstall.target = self
            menu.addItem(uninstall)
            menu.addItem(.separator())
        }
        let quit = NSMenuItem(title: "退出 LidKeep", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        quit.target = NSApp
        menu.addItem(quit)
        // Native text commands also let the recorder reserve editing shortcuts
        // consistently instead of accepting a global Cmd-C/Cmd-V assignment.
        let editing = NSMenuItem(title: "编辑", action: nil, keyEquivalent: "")
        let editMenu = NSMenu(title: "编辑")
        editing.submenu = editMenu
        root.addItem(editing)
        for (title, action, key) in [
            ("撤销", Selector(("undo:")), "z"),
            ("重做", Selector(("redo:")), "Z"),
            ("剪切", #selector(NSText.cut(_:)), "x"),
            ("拷贝", #selector(NSText.copy(_:)), "c"),
            ("粘贴", #selector(NSText.paste(_:)), "v"),
            ("全选", #selector(NSText.selectAll(_:)), "a"),
        ] {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: key.lowercased())
            item.keyEquivalentModifierMask = key == "Z" ? [.command, .shift] : .command
            editMenu.addItem(item)
        }
        let windows = NSMenuItem(title: "窗口", action: nil, keyEquivalent: "")
        let windowMenu = NSMenu(title: "窗口")
        windows.submenu = windowMenu
        windowMenu.addItem(withTitle: "最小化", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenu.addItem(withTitle: "缩放", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        root.addItem(windows)
        NSApp.mainMenu = root
        NSApp.windowsMenu = windowMenu
    }

    @objc private func openSettings() { SettingsWindowPresentation.shared.show() }
    @objc private func showStatusMenu() { StatusMenuController.shared.showMenu() }

    @objc private func uninstallApplication() {
        guard exitState == .running else { return }
        let alert = NSAlert()
        alert.messageText = "卸载 LidKeep？"
        alert.informativeText = "将恢复正常系统休眠、移除后台服务，并将 App 移到废纸篓。你的设置会保留。"
        alert.addButton(withTitle: "卸载")
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn, exitState == .running,
            let installation,
            (try? InstallationObserver.bundleURL().path) == Configuration.installedAppPath,
            let uninstall = AppState.shared.beginUninstall(whileInstalled: { installation.matchesInstallation })
        else { return }
        exitState = .uninstalling
        GlobalShortcutController.shared.suspend()
        Task { @MainActor in
            do {
                try await uninstall.value
                exitState = .servicesRemoved
                let url = URL(fileURLWithPath: Configuration.installedAppPath)
                guard installation.matchesInstallation,
                    (try? InstallationObserver.bundleURL().path) == url.path
                else {
                    throw ServiceError("后台服务已移除，请手动移除安装位置已变化的 App。")
                }
                try FileManager.default.trashItem(at: url, resultingItemURL: nil)
            } catch {
                let failure = NSAlert()
                failure.messageText = "未能完成卸载"
                Logger(subsystem: Configuration.appID, category: "Uninstall")
                    .error("Uninstall failed: \(error.localizedDescription, privacy: .private)")
                failure.informativeText =
                    exitState == .servicesRemoved
                    ? "后台服务已移除。请在“应用程序”中确认 LidKeep 的位置，再将它移到废纸篓。"
                    : "请重新打开 LidKeep，再试一次。"
                failure.runModal()
            }
            if exitState == .servicesRemoved {
                requestTermination()
            } else {
                exitState = .running
                if AppState.shared.phase == .reopen {
                    requestTermination()
                } else {
                    GlobalShortcutController.shared.resume()
                }
            }
        }
    }

    private func requestTermination() {
        // terminateLater spins an AppKit run loop. Calling terminate from inside
        // a main Dispatch block would prevent the MainActor's cleanup from running.
        NSApp.perform(
            #selector(NSApplication.terminate(_:)), with: nil,
            afterDelay: 0, inModes: [.common])
    }
}
