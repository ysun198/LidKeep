import AppKit
import Combine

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
    private var icon: StatusIconAnimator?
    private var accessibleStatus = ""
    private var lastInterruptionCandidate: String?

    private override init() {
        super.init()
        item.menu = controls.menu
        item.autosaveName = "LidKeep"
        item.isVisible = true
        item.behavior = .terminationOnRemoval
        item.button?.setAccessibilityLabel("LidKeep")
        item.button?.setAccessibilityIdentifier("LidKeepMenuBarButton")
        icon = StatusIconAnimator(
            render: { [weak self] image in self?.item.button?.image = image },
            refreshRate: { [weak self] in
                self?.item.button?.window?.screen?.maximumFramesPerSecond ?? NSScreen.main?.maximumFramesPerSecond ?? 60
            })
    }
    func start() {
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
        icon?.update(keepingAwake: state.keepingAwake)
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
    func restoreVisibility() { item.isVisible = true }
    func refreshUpdateReminder() {
        updateReminder.update(updater.readyUpdate?.desktopCard) { [weak self] in
            guard let self else { return false }
            return state.isIdleForUpdate && !controls.isTracking && !NSApp.isActive
                && NSApp.modalWindow == nil && state.lidIsOpen && UpdateReminderPresentation.desktopAvailable
        }
    }
}
