import AppKit
import Combine
import LidKeepCore
import OSLog

/// AppKit can report that an item is configured, even when there is no room to draw it.
struct MenuBarStatus {
    let button, image, menu, requested, fallback: Bool

    @MainActor init(button: NSButton?, menu: Bool, requested: Bool, fallback: Bool) {
        self.button = button != nil
        image = button?.image?.isValid == true
        self.menu = menu
        self.requested = requested
        self.fallback = fallback
    }

    var configured: Bool { button && image && menu && requested }

    var description: String {
        let icon = image ? (fallback ? "使用系统备用图标" : "图标正常") : "图标缺失"
        return [
            button ? "按钮正常" : "按钮缺失", icon, menu ? "菜单已连接" : "菜单未连接",
            requested ? "已请求显示" : "未请求显示",
        ].joined(separator: "，")
    }
}

/// One status item owns one native menu. No alternate renderer or window shell.
@MainActor
final class StatusMenuController: NSObject {
    static let shared = StatusMenuController()
    private let item = NSStatusBar.system.statusItem(withLength: 28)
    private let state = AppState.shared
    private let updater = LidKeepUpdater.shared
    private let updateReminder = UpdateReminderPresentation(
        onOpen: { LidKeepUpdater.shared.restart(for: $0) },
        onDismiss: { LidKeepUpdater.shared.dismiss(for: $0) })
    private lazy var controls = NativeStatusMenu(
        state: state,
        onOpen: { [weak self] in
            self?.updateReminder.hide()
            Task { await self?.state.refresh() }
        },
        onClose: { [weak self] in
            self?.refreshUpdateReminder()
            self?.presentInterruption()
        },
        openSettings: { SettingsWindowPresentation.shared.show(focus: $0) },
        quit: { NSApp.terminate(nil) })
    private var observation: AnyCancellable?
    private var startConflictPresentation: Task<Void, Never>?
    private lazy var icon = StatusIconAnimator(
        render: { [weak self] image in self?.item.button?.image = image },
        refreshRate: { [weak self] in
            self?.item.button?.window?.screen?.maximumFramesPerSecond ?? NSScreen.main?.maximumFramesPerSecond ?? 60
        })
    private var accessibleStatus = ""
    private var lastInterruptionCandidate: String?
    private var startup = ""

    private override init() {
        super.init()
        item.autosaveName = "LidKeep"
        item.behavior = .terminationOnRemoval
        restoreVisibility()
    }

    func restoreVisibility() {
        if item.menu !== controls.menu { item.menu = controls.menu }
        item.isVisible = true
        guard let button = item.button else { return }
        button.setAccessibilityLabel("LidKeep")
        button.setAccessibilityIdentifier("LidKeepMenuBarButton")
        button.setAccessibilityValue(accessibleStatus)
        button.toolTip = accessibleStatus
        if button.image == nil { icon.redisplay() }
    }

    private var status: MenuBarStatus {
        MenuBarStatus(
            button: item.button, menu: item.menu === controls.menu,
            requested: item.isVisible, fallback: StatusIconAnimator.usesFallback)
    }

    var diagnosticText: String {
        "菜单栏启动：\(startup)\n菜单栏当前：\(status.description)"
    }

    func start(launch: ApplicationLaunch) {
        guard observation == nil else { return }
        state.onConflict = { [weak self] conflict in self?.presentStartConflict(conflict) }
        state.onLidLockWarning = { warning in
            Task { await ConflictNotifications.shared?.presentLidLockWarning(warning) }
        }
        state.onSessionStarted = { [weak self] in
            self?.startConflictPresentation?.cancel()
            self?.controls.setStartConflictAction(nil)
            ConflictNotifications.shared?.sessionDidStart()
        }
        observation = Publishers.Merge(state.objectWillChange, updater.objectWillChange)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.renderStatus() }
        renderStatus()
        let initial = status
        startup = "\(launch.rawValue)，\(initial.description)"
        let logger = Logger(subsystem: Configuration.appID, category: "MenuBar")
        logger.log(
            level: initial.configured && !initial.fallback ? .default : .error, "\(self.startup, privacy: .public)")
    }

    private func presentStartConflict(_ conflict: SleepConflict) {
        finishMenuTracking()
        startConflictPresentation?.cancel()
        startConflictPresentation = Task { [weak self] in
            let delivered = await ConflictNotifications.shared?.presentStartConflict(conflict) ?? false
            guard let self, !Task.isCancelled, !delivered else { return }
            controls.setStartConflictAction(conflict.action)
            showMenu()
        }
    }

    func showMenu() {
        if let modal = NSApp.modalWindow {
            modal.makeKeyAndOrderFront(nil)
            return
        }
        guard !controls.isTracking else { return }
        // AppKit's nested tracking loop must begin after the reopen event returns.
        perform(#selector(presentMenu), with: nil, afterDelay: 0, inModes: [.common])
    }
    @objc private func presentMenu() {
        guard !controls.isTracking else { return }
        NSApp.activate()
        item.button?.performClick(nil)
    }
    private func renderStatus() {
        icon.update(keepingAwake: state.keepingAwake)
        refreshUpdateReminder()
        if state.phase == .ready, let pending = state.interruptions.pending,
            pending.generation != lastInterruptionCandidate
        {
            lastInterruptionCandidate = pending.generation
            presentInterruption()
        }
        let version = state.isIdleForUpdate ? updater.readyUpdate?.display.version : nil
        let status = [state.statusTitle, version.map { "更新已就绪，LidKeep \($0)" }]
            .compactMap { $0 }.joined(separator: "，")
        if accessibleStatus != status {
            accessibleStatus = status
            item.button?.setAccessibilityValue(accessibleStatus)
            item.button?.toolTip = accessibleStatus
        }
    }

    func presentInterruption() {
        guard let record = state.interruptions.pending else { return }
        ConflictNotifications.shared?.present(record) { [weak self] in
            guard let self else { return false }
            return !controls.isTracking && state.phase == .ready
                && state.interruptions.pending?.generation == record.generation && state.lidIsOpen
                && !NSScreen.screens.isEmpty
        } didPresent: { [weak self] in
            self?.state.markInterruptionNotified(record.generation)
        }
    }
    func finishMenuTracking() { if controls.isTracking { controls.menu.cancelTracking() } }
    func refreshUpdateReminder() {
        updateReminder.update(updater.readyUpdate?.desktopCard) { [weak self] in
            guard let self else { return false }
            return state.isIdleForUpdate && !controls.isTracking && !NSApp.isActive
                && NSApp.modalWindow == nil && state.lidIsOpen && UpdateReminderPresentation.desktopAvailable
        }
    }
}
