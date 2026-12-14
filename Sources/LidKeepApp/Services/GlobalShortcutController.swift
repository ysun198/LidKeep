// SPDX-FileCopyrightText: 2026 LidKeep contributors
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import Carbon.HIToolbox
import Combine
import KeyboardShortcuts
import LidKeepCore
import OSLog

extension KeyboardShortcuts.Name {
    // No initial shortcut: never take a combination without the user's choice.
    static let toggleKeepRunning = Self("toggleKeepRunning")
}

/// One global command; power state and all policy remain owned by AppState.
@MainActor
final class GlobalShortcutController: ObservableObject {
    static let shared = GlobalShortcutController(
        prepareToggle: { AppState.shared.prepareToggle() },
        finishMenuTracking: { StatusMenuController.shared.finishMenuTracking() })
    @Published private(set) var registrationIssue: String?
    private var started = false
    private var suspended = false
    private var heldShortcut: KeyboardShortcuts.Shortcut?
    private var pendingToggle: (@MainActor () -> Bool)?
    private let prepareToggle: @MainActor () -> (@MainActor () -> Bool)?
    private let finishMenuTracking: @MainActor () -> Void
    private var observers: [(NotificationCenter, NSObjectProtocol)] = []
    private let logger = Logger(subsystem: Configuration.appID, category: "KeyboardShortcut")

    var diagnosticText: String {
        let shortcut = KeyboardShortcuts.getShortcut(for: .toggleKeepRunning).map(String.init(describing:)) ?? "未设置"
        let active = KeyboardShortcuts.isEnabled(for: .toggleKeepRunning)
        return "全局快捷键：\(shortcut) · \(active ? "已注册" : "未启用")"
    }

    init(
        prepareToggle: @escaping @MainActor () -> (@MainActor () -> Bool)?,
        finishMenuTracking: @escaping @MainActor () -> Void = {}
    ) {
        self.prepareToggle = prepareToggle
        self.finishMenuTracking = finishMenuTracking
    }

    func start() {
        guard !started else { return }
        started = true
        suspended = false
        if let stored = KeyboardShortcuts.getShortcut(for: .toggleKeepRunning), !Self.representable(stored) {
            KeyboardShortcuts.setShortcut(nil, for: .toggleKeepRunning)
        }
        // Install handlers while disabled, then check the persisted binding
        // before acquiring it. System shortcut preferences may have changed.
        KeyboardShortcuts.disable(.toggleKeepRunning)
        // Synchronous delivery is deliberate: a press received while busy is
        // rejected at that time, not buffered until a later session can start.
        KeyboardShortcuts.onKeyDown(for: .toggleKeepRunning) { [weak self] in
            guard let self, !self.suspended, self.heldShortcut == nil else { return }
            self.heldShortcut = KeyboardShortcuts.getShortcut(for: .toggleKeepRunning)
            self.pendingToggle = self.prepareToggle()
        }
        KeyboardShortcuts.onKeyUp(for: .toggleKeepRunning) { [weak self] in
            guard let self else { return }
            let held = self.heldShortcut
            let toggle = self.pendingToggle
            self.cancelPress()
            guard !self.suspended, let held,
                held == KeyboardShortcuts.getShortcut(for: .toggleKeepRunning)
            else { return }
            if toggle?() == true {
                // End this App's menu tracking so MainActor power commands run
                // immediately, rather than after an unrelated later dismissal.
                self.finishMenuTracking()
            } else {
                self.logger.notice("Toggle ignored while control is unavailable or busy.")
                NSSound.beep()
            }
        }
        observe(.default, NSApplication.didBecomeActiveNotification) { controller, _ in controller.retryRegistration() }
        observe(.default, NSMenu.didEndTrackingNotification) { controller, _ in
            // The package restores Carbon registrations after menu tracking.
            DispatchQueue.main.async { [weak controller] in controller?.refreshRegistrationStatus() }
        }
        observe(.default, NSWindow.didUpdateNotification) { controller, window in
            guard controller.heldShortcut != nil, let window else { return }
            if Self.isRecording(in: window) { controller.cancelPress() }
        }
        observe(
            DistributedNotificationCenter.default(),
            Notification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String)
        ) { controller, _ in
            controller.cancelPress()
        }
        let workspace = NSWorkspace.shared.notificationCenter
        for notification in [
            NSWorkspace.willSleepNotification, NSWorkspace.sessionDidResignActiveNotification,
            NSWorkspace.screensDidSleepNotification,
        ] {
            observe(workspace, notification) { controller, _ in controller.cancelPress() }
        }
        for notification in [NSWorkspace.didWakeNotification, NSWorkspace.sessionDidBecomeActiveNotification] {
            observe(workspace, notification) { controller, _ in
                controller.cancelPress()
                controller.retryRegistration()
            }
        }
        retryRegistration()
    }

    func suspend() {
        suspended = true
        cancelPress()
        KeyboardShortcuts.disable(.toggleKeepRunning)
    }

    func resume() {
        suspended = false
        retryRegistration()
    }

    func shortcutChanged() {
        cancelPress()
        // The native recorder resumes its registration after its onChange.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.started, !self.suspended else { return }
            // A successful recording has already passed validation. Also
            // recover a name disabled because its old binding was occupied.
            KeyboardShortcuts.enable(.toggleKeepRunning)
            self.refreshRegistrationStatus()
        }
    }

    func retryRegistration() {
        guard started, !suspended else { return }
        // Closed/hidden settings windows may retain a field editor. Only the
        // currently key window can be recording an actual user gesture.
        if let window = NSApp.keyWindow, Self.isRecording(in: window) { return }
        cancelPress()
        KeyboardShortcuts.disable(.toggleKeepRunning)
        if let shortcut = KeyboardShortcuts.getShortcut(for: .toggleKeepRunning) {
            if shortcut.isTakenBySystem {
                registrationIssue = "该快捷键已被系统使用，请重新录制。"
                return
            }
            if case .disallow(let reason) = Self.validate(shortcut) {
                registrationIssue = reason
                return
            }
        }
        KeyboardShortcuts.enable(.toggleKeepRunning)
        refreshRegistrationStatus()
    }

    private func refreshRegistrationStatus() {
        let assigned = KeyboardShortcuts.getShortcut(for: .toggleKeepRunning) != nil
        registrationIssue =
            assigned && !suspended && !KeyboardShortcuts.isEnabled(for: .toggleKeepRunning)
            ? "快捷键未能启用，请重新录制，或重试。" : nil
    }

    /// The recorder temporarily unregisters this App's shortcut while focused,
    /// so a short, immediately released registration checks API acceptance.
    /// This is not an ownership query: macOS permits registrations across
    /// processes, and other apps' shortcuts cannot be fully enumerated.
    static func validate(_ shortcut: KeyboardShortcuts.Shortcut) -> KeyboardShortcuts.ValidationResult {
        guard representable(shortcut) else { return .disallow(reason: "该按键组合不受支持，请重新录制。") }
        var reference: EventHotKeyRef?
        let status = RegisterEventHotKey(
            UInt32(shortcut.carbonKeyCode), UInt32(shortcut.carbonModifiers),
            EventHotKeyID(signature: 0x4C4B_5650, id: 1), GetEventDispatcherTarget(), 0, &reference)
        if let reference { UnregisterEventHotKey(reference) }
        if status == noErr { return .allow }
        if status == OSStatus(eventHotKeyExistsErr) {
            return .disallow(reason: "该组合键无法启用，请换一个。")
        }
        return .disallow(reason: "系统无法注册该快捷键，请换一个组合。")
    }

    private static func representable(_ shortcut: KeyboardShortcuts.Shortcut) -> Bool {
        (0...Int(UInt16.max)).contains(shortcut.carbonKeyCode)
            && (0...Int(UInt32.max)).contains(shortcut.carbonModifiers)
    }

    private func cancelPress() {
        heldShortcut = nil
        pendingToggle = nil
    }

    private static func isRecording(in window: NSWindow) -> Bool {
        guard let responder = window.firstResponder, let content = window.contentView else { return false }
        func containsFocusedRecorder(_ view: NSView) -> Bool {
            if let recorder = view as? KeyboardShortcuts.RecorderCocoa,
                responder === recorder || recorder.currentEditor() === responder
            {
                return true
            }
            return view.subviews.contains(where: containsFocusedRecorder)
        }
        return containsFocusedRecorder(content)
    }

    func stop() {
        suspend()
        KeyboardShortcuts.removeHandler(for: .toggleKeepRunning)
        for (center, token) in observers { center.removeObserver(token) }
        observers = []
        started = false
    }

    private func observe(
        _ center: NotificationCenter, _ name: Notification.Name,
        action: @escaping @MainActor (GlobalShortcutController, NSWindow?) -> Void
    ) {
        let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
            let window = note.object as? NSWindow
            MainActor.assumeIsolated { if let self { action(self, window) } }
        }
        observers.append((center, token))
    }
}
