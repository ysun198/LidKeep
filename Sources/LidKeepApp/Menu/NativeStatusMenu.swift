// SPDX-FileCopyrightText: 2026 LidKeep contributors
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import Combine
import LidKeepCore
import LidKeepSystem

/// One native menu renders AppState. AppKit owns all rows and their interaction.
@MainActor
final class NativeStatusMenu: NSObject, NSMenuDelegate {
    private static let countdownMenuTitle = "倒计时"
    private static let countdownFont = NSFont.monospacedDigitSystemFont(
        ofSize: NSFont.menuFont(ofSize: 0).pointSize, weight: .regular)

    let menu = NSMenu(title: "LidKeep")
    private(set) var isTracking = false
    private let state: AppState
    private let updater: LidKeepUpdater
    private let now: () -> TimeInterval
    private let onOpen: () -> Void
    private let onClose: () -> Void
    private let openSettings: (SettingsFocus?) -> Void
    private let quit: () -> Void

    private struct Offer {
        let interaction: AppState.Interaction
        let update: LidKeepUpdater.ReadyUpdate.Display?
    }

    // A redraw after dismissal prepares the next menu. An action still in
    // flight belongs to the menu that was actually shown.
    private var rendered: Offer?
    private var lastClosed: Offer?
    private var selection: Offer? { isTracking ? rendered : lastClosed }
    private var editable: Bool { state.accepts(selection?.interaction) && NSApp.modalWindow == nil }

    private let main = NSMenuItem(title: "开启合盖运行", action: nil, keyEquivalent: "")
    private let notice = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let interruption = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let preparation = NSMenuItem(title: "重试", action: nil, keyEquivalent: "")
    private let countdown = NSMenuItem(title: NativeStatusMenu.countdownMenuTitle, action: nil, keyEquivalent: "")
    private let battery = NSMenuItem(title: "停止电量", action: nil, keyEquivalent: "")
    private let batteryBehavior = NSMenuItem(title: "使用电池时", action: nil, keyEquivalent: "")
    private let customThreshold = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let restartUpdate = NSMenuItem(title: "重启更新", action: nil, keyEquivalent: "")
    private let continueOnBattery = NSMenuItem(title: "继续运行", action: nil, keyEquivalent: "")
    private let sleepOnBattery = NSMenuItem(title: "正常休眠", action: nil, keyEquivalent: "")
    private let customDuration = NSMenuItem(title: "自定义时长…", action: nil, keyEquivalent: "")
    private var observation: AnyCancellable?
    private var countdownTimer: Timer?
    private var startConflictAction: String?
    private var durations: [NSMenuItem] = []
    private var thresholds: [NSMenuItem] = []

    init(
        state: AppState, updater: LidKeepUpdater = .shared, now: @escaping () -> TimeInterval = ContinuousTime.now,
        onOpen: @escaping () -> Void = {},
        onClose: @escaping () -> Void = {},
        openSettings: @escaping (SettingsFocus?) -> Void, quit: @escaping () -> Void
    ) {
        self.state = state
        self.updater = updater
        self.now = now
        self.onOpen = onOpen
        self.onClose = onClose
        self.openSettings = openSettings
        self.quit = quit
        super.init()
        menu.autoenablesItems = false
        menu.delegate = self
        wire(main, #selector(toggle))
        wire(notice, #selector(showSettings))
        wire(preparation, #selector(prepareService))
        wire(continueOnBattery, #selector(selectBattery(_:)))
        wire(sleepOnBattery, #selector(selectBattery(_:)))
        continueOnBattery.tag = 1
        menu.addItem(main)
        menu.addItem(notice)
        configureInterruptionRow()
        menu.addItem(interruption)
        menu.addItem(preparation)
        menu.addItem(.separator())
        menu.addItem(.sectionHeader(title: "自动停止"))
        menu.addItem(countdown)
        let times = submenu(countdown.title)
        for choice in [AutoClose.never] + AutoClose.quickTimerChoices {
            let item = makeItem(choice.title, #selector(selectDuration(_:)))
            item.tag = choice.rawValue
            durations.append(item)
            times.addItem(item)
        }
        times.addItem(.separator())
        wire(customDuration, #selector(enterDuration))
        times.addItem(customDuration)
        countdown.submenu = times
        menu.addItem(battery)
        menu.addItem(.separator())
        menu.addItem(batteryBehavior)
        let policy = submenu(batteryBehavior.title)
        policy.addItem(continueOnBattery)
        policy.addItem(sleepOnBattery)
        batteryBehavior.submenu = policy
        menu.addItem(.separator())
        wire(restartUpdate, #selector(restartToUpdate))
        menu.addItem(restartUpdate)
        menu.addItem(makeItem("设置…", #selector(showSettings), key: ","))
        menu.addItem(makeItem("退出 LidKeep", #selector(terminate), key: "q"))

        let percentages = submenu(battery.title)
        for value in RunOptions.batteryStopPresets {
            let item = makeItem("\(value)%", #selector(selectThreshold(_:)))
            item.tag = value
            thresholds.append(item)
            percentages.addItem(item)
        }
        wire(customThreshold, #selector(selectThreshold(_:)))
        percentages.addItem(customThreshold)
        percentages.addItem(.separator())
        percentages.addItem(makeItem("自定义…", #selector(enterThreshold)))
        battery.submenu = percentages
        update()
        // objectWillChange arrives before @Published stores its new value.
        observation = Publishers.Merge(state.objectWillChange, updater.objectWillChange)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.update() }
    }

    isolated deinit { countdownTimer?.invalidate() }

    private func update() {
        // AppKit can request another update while tracking a submenu. Never
        // transfer an already offered command to a different session or build.
        if !isTracking || rendered == nil {
            rendered = state.interaction.map {
                Offer(interaction: $0, update: state.isIdleForUpdate ? updater.readyUpdate?.display : nil)
            }
        }
        let canEdit = state.accepts(rendered?.interaction) && NSApp.modalWindow == nil
        renderCountdown()
        if let update = rendered?.update, canEdit, state.isIdleForUpdate, update == updater.readyUpdate?.display {
            restartUpdate.title = "重启更新至 \(update.version)"
            restartUpdate.isHidden = false
        } else {
            restartUpdate.isHidden = true
        }
        main.isHidden = state.phase != .ready
        let actionTitle = state.menuActionTitle
        if main.title != actionTitle { main.title = actionTitle }
        main.isEnabled = canEdit
        let detail = state.phase == .ready ? state.message : nil
        if startConflictAction == nil, notice.view != nil { notice.view = nil }
        let menuDetail = startConflictAction ?? detail ?? state.menuStatusDetail
        notice.title = startConflictAction == nil ? (menuDetail ?? "") : ""
        notice.isEnabled = startConflictAction == nil && detail != nil
        notice.isHidden = menuDetail == nil
        interruption.isHidden = state.interruptions.latest == nil
        preparation.isHidden = state.phase == .ready
        switch state.phase {
        case .unregistered: preparation.title = "重试"
        case .approval: preparation.title = "允许后台运行…"
        case .connecting, .reopen: preparation.title = state.statusTitle
        case .ready: break
        }
        preparation.isEnabled = !state.isBusy && state.phase != .connecting && NSApp.modalWindow == nil
        let choice = state.options.autoClose
        for parent in [countdown, battery, batteryBehavior] {
            parent.isEnabled = canEdit
            for item in parent.submenu?.items ?? [] { item.isEnabled = canEdit }
        }
        for item in durations {
            item.state = item.tag == choice.rawValue ? .on : .off
        }
        customDuration.state = choice != .never && !AutoClose.quickTimerChoices.contains(choice) ? .on : .off
        battery.isHidden = !state.options.allowsBattery
        for item in thresholds { item.state = item.tag == state.options.batteryStopPercent ? .on : .off }
        customThreshold.title = "\(state.options.batteryStopPercent)%"
        customThreshold.tag = state.options.batteryStopPercent
        customThreshold.state = .on
        customThreshold.isHidden = thresholds.contains { $0.tag == state.options.batteryStopPercent }
        continueOnBattery.state = state.options.allowsBattery ? .on : .off
        sleepOnBattery.state = state.options.allowsBattery ? .off : .on
    }

    private func renderCountdown() {
        let remaining = SessionTiming.remainingSeconds(until: state.snapshot?.countdownDeadline, at: now())
        let title = remaining.map(Self.countdownTitle(seconds:)) ?? Self.countdownMenuTitle
        if countdown.title != title {
            if remaining == nil {
                countdown.attributedTitle = nil
                countdown.title = title
            } else {
                countdown.attributedTitle = NSAttributedString(string: title, attributes: [.font: Self.countdownFont])
            }
        }
        scheduleCountdownRefresh(remaining: remaining)
    }

    private func scheduleCountdownRefresh(remaining: Int?) {
        guard isTracking, let remaining, remaining > 0 else {
            stopCountdownRefresh()
            return
        }
        guard countdownTimer == nil else { return }
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.renderCountdown() }
        }
        countdownTimer = timer
        // The menu tracks in a nested run loop. Update only the existing item's title there.
        RunLoop.main.add(timer, forMode: .eventTracking)
    }

    private func stopCountdownRefresh() {
        countdownTimer?.invalidate()
        countdownTimer = nil
    }

    private static func countdownTitle(seconds: Int) -> String {
        let pattern: Duration.TimeFormatStyle.Pattern =
            seconds < 3_600 ? .minuteSecond(padMinuteToLength: 2) : .hourMinuteSecond(padHourToLength: 2)
        return Duration.seconds(seconds).formatted(.time(pattern: pattern))
    }

    func setStartConflictAction(_ action: String?) {
        guard startConflictAction != action else { return }
        startConflictAction = action
        notice.view = action.map {
            let label = NSTextField(wrappingLabelWithString: $0)
            label.preferredMaxLayoutWidth = 240
            return Self.statusRow(label)
        }
        update()
    }

    private func configureInterruptionRow() {
        interruption.isEnabled = false
        interruption.view = Self.statusRow(NSTextField(labelWithString: InterruptionRecord.title))
    }

    private static func statusRow(_ label: NSTextField) -> NSView {
        // The custom view supplies both the text and its width. A native title would reserve an extra column.
        label.font = .menuFont(ofSize: 0)
        label.textColor = .secondaryLabelColor
        let size = label.fittingSize
        // The standard text cell draws its first glyph two points inside its frame.
        label.frame = CGRect(x: 14, y: 2, width: ceil(size.width), height: ceil(size.height))
        let row = NSView(frame: CGRect(x: 0, y: 0, width: label.frame.maxX + 16, height: label.frame.maxY))
        row.addSubview(label)
        return row
    }

    func menuNeedsUpdate(_ menu: NSMenu) { update() }
    func menuWillOpen(_ menu: NSMenu) {
        guard menu === self.menu else { return }
        isTracking = true
        scheduleCountdownRefresh(
            remaining: SessionTiming.remainingSeconds(until: state.snapshot?.countdownDeadline, at: now()))
        onOpen()
    }
    func menuDidClose(_ menu: NSMenu) {
        guard menu === self.menu else { return }
        lastClosed = rendered
        isTracking = false
        stopCountdownRefresh()
        // Don't mutate items or rebind a pending selection from a tracking callback.
        startConflictAction = nil
        onClose()
    }
    private func submenu(_ title: String) -> NSMenu {
        let child = NSMenu(title: title)
        child.autoenablesItems = false
        child.delegate = self
        return child
    }
    private func wire(_ item: NSMenuItem, _ action: Selector) {
        item.target = self
        item.action = action
    }
    private func makeItem(_ title: String, _ action: Selector, key: String = "") -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        wire(item, action)
        return item
    }
    @objc private func toggle() {
        guard editable, let interaction = selection?.interaction else { return }
        state.toggle(from: interaction)
    }
    @objc private func prepareService() { state.phase == .approval ? state.openApproval() : state.prepare() }
    @objc private func selectDuration(_ sender: NSMenuItem) {
        guard editable, let choice = AutoClose(rawValue: sender.tag) else { return }
        state.selectAutoClose(choice)
    }
    @objc private func enterDuration() {
        guard editable else { return }
        openSettings(.countdownMinutes)
    }
    @objc private func selectThreshold(_ sender: NSMenuItem) {
        guard editable else { return }
        state.selectBatteryStopPercent(sender.tag)
    }
    @objc private func selectBattery(_ sender: NSMenuItem) {
        guard editable else { return }
        state.selectBattery(sender.tag == 1 ? .keepRunning : .restoreSleep)
    }
    @objc private func enterThreshold() {
        guard editable, state.options.allowsBattery else { return }
        openSettings(.battery)
    }
    @objc private func showSettings() { openSettings(nil) }
    @objc private func restartToUpdate() {
        guard editable, let displayedUpdate = selection?.update else { return }
        updater.restart(displayedUpdate)
    }
    @objc private func terminate() { quit() }
}
