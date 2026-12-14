// SPDX-FileCopyrightText: 2026 LidKeep contributors
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import Combine
import SwiftUI

enum SettingsFocus: Hashable {
    case navigation, countdownMinutes, battery
}

enum SettingsWindowMetrics {
    static let windowSize = NSSize(width: 740, height: 460)
    static let sidebarWidth: CGFloat = 200
    static let sidebarTopInset: CGFloat = 42
    static let detailTopInset: CGFloat = 20
}

/// Settings are created lazily by an explicit user action.
@MainActor
final class SettingsWindowPresentation: NSObject, NSWindowDelegate, ObservableObject {
    static let shared = SettingsWindowPresentation()
    @Published private(set) var focusRequest: SettingsFocus?
    private var controller: NSWindowController?

    func show(focus: SettingsFocus? = nil) {
        if NSApp.activationPolicy() != .regular {
            NSApp.setActivationPolicy(.regular)
        }
        Task { await AppState.shared.refresh() }
        let opening = controller == nil
        if controller == nil {
            focusRequest = nil
            let style: NSWindow.StyleMask = [.titled, .closable, .miniaturizable, .fullSizeContentView]
            let windowFrame = NSRect(origin: .zero, size: SettingsWindowMetrics.windowSize)
            let window = NSWindow(
                contentRect: windowFrame,
                styleMask: style,
                backing: .buffered,
                defer: false
            )
            window.title = "LidKeep 设置"
            window.titleVisibility = .hidden
            window.titlebarAppearsTransparent = true
            window.titlebarSeparatorStyle = .none
            window.toolbar = NSToolbar(identifier: "LidKeepSettings")
            window.toolbarStyle = .unified
            window.standardWindowButton(.zoomButton)?.isEnabled = false
            window.collectionBehavior.insert(.fullScreenNone)
            window.isMovable = false
            let hosting = NSHostingController(
                rootView: SettingsView(
                    state: AppState.shared,
                    presentation: self
                )
            )
            // The fixed NSWindow owns sizing; content fills its full-size view.
            hosting.sizingOptions = []
            window.contentViewController = hosting
            window.setFrame(windowFrame, display: false)
            window.isRestorable = false
            window.isReleasedWhenClosed = false
            window.tabbingMode = .disallowed
            window.center()
            if let visibleFrame = window.screen?.visibleFrame {
                // A slight optical bias: leave 55% of the spare height below the window.
                window.setFrameOrigin(
                    NSPoint(
                        x: visibleFrame.midX - window.frame.width / 2,
                        y: visibleFrame.minY + (visibleFrame.height - window.frame.height) * 0.55
                    )
                )
            }
            window.delegate = self
            controller = NSWindowController(window: window)
        }
        controller?.showWindow(nil)
        controller?.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        if let focus { focusRequest = focus } else if opening { focusRequest = .navigation }
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window === controller?.window else { return }
        // A closed Settings page must stop observing every running heartbeat.
        controller = nil
        NSApp.setActivationPolicy(.accessory)
        StatusMenuController.shared.refreshUpdateReminder()
    }
}
