// SPDX-FileCopyrightText: 2026 LidKeep contributors
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import Carbon.HIToolbox
import CoreGraphics
import Observation
import SwiftUI

/// A quiet update card shown after the user has left the app's interface.
@MainActor
final class UpdateReminderPresentation {
    private static let idleSeconds: TimeInterval = 8
    // Core Graphics defines kCGAnyInputEventType as the all-bits-set raw value.
    private static let anyInputEvent = CGEventType(rawValue: UInt32.max)!
    private let onOpen: (LidKeepUpdater.ReadyUpdate.Display) -> Void
    private let onDismiss: (LidKeepUpdater.ReadyUpdate.Display) -> Void
    private var window: NSPanel?
    private var currentCard: LidKeepUpdater.ReadyUpdate.Display?
    private var pendingPresentation: Task<Void, Never>?

    init(
        onOpen: @escaping (LidKeepUpdater.ReadyUpdate.Display) -> Void,
        onDismiss: @escaping (LidKeepUpdater.ReadyUpdate.Display) -> Void
    ) {
        self.onOpen = onOpen
        self.onDismiss = onDismiss
    }

    deinit { pendingPresentation?.cancel() }

    func update(_ card: LidKeepUpdater.ReadyUpdate.Display?, canPresent: @escaping () -> Bool) {
        guard let card, canPresent() else {
            hide()
            return
        }
        // State refreshes must not restart the delay or recreate a visible card.
        guard currentCard != card else { return }
        hide()
        currentCard = card
        pendingPresentation = Task { @MainActor [weak self] in
            var delay = Self.idleSeconds
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                guard !Task.isCancelled, let self, self.currentCard == card else { return }
                guard canPresent() else {
                    self.hide()
                    return
                }
                // Recheck HID idle at presentation, including input delivered during the delay.
                let idle = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: Self.anyInputEvent)
                if idle >= Self.idleSeconds {
                    self.pendingPresentation = nil
                    self.show(card)
                    return
                }
                delay = max(0.5, Self.idleSeconds - idle)
            }
        }
    }

    func hide() {
        pendingPresentation?.cancel()
        pendingPresentation = nil
        window?.close()
        window = nil
        currentCard = nil
    }

    static var desktopAvailable: Bool {
        guard let session = CGSessionCopyCurrentDictionary() as NSDictionary?,
            session[kCGSessionOnConsoleKey as NSString] as? Bool == true
        else { return false }
        return !awakeScreens.isEmpty
    }

    private static var awakeScreens: [NSScreen] {
        NSScreen.screens.filter { screen in
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
                return false
            }
            return CGDisplayIsAsleep(number.uint32Value) == 0
        }
    }

    private func show(_ card: LidKeepUpdater.ReadyUpdate.Display) {
        let pointer = NSEvent.mouseLocation
        let awakeScreens = Self.awakeScreens
        guard let screen = awakeScreens.first(where: { NSMouseInRect(pointer, $0.frame, false) }) ?? awakeScreens.first
        else {
            currentCard = nil
            return
        }
        let input = UpdateReminderInput()
        let hosting = UpdateReminderHostingView(
            rootView: UpdateReminderView(
                card: card,
                input: input,
                onOpen: { [weak self] in
                    guard let self, self.currentCard == card else { return }
                    self.onOpen(card)
                },
                onDismiss: { [weak self] in
                    guard let self, self.currentCard == card else { return }
                    self.hide()
                    self.onDismiss(card)
                }))
        let panel = UpdateReminderPanel(
            contentRect: Self.frame(size: hosting.fittingSize, screen: screen.visibleFrame),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.input = input
        panel.title = "LidKeep 软件更新"
        panel.contentView = hosting
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.hidesOnDeactivate = false
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        panel.isReleasedWhenClosed = false
        panel.isRestorable = false
        panel.isExcludedFromWindowsMenu = true
        panel.animationBehavior = .utilityWindow
        window = panel
        panel.orderFrontRegardless()
    }

    static func frame(size: NSSize, screen: NSRect) -> NSRect {
        NSRect(
            x: screen.midX - size.width / 2,
            y: screen.minY + UpdateReminderLayout.screenBottomInset - UpdateReminderLayout.shadowInset,
            width: size.width, height: size.height)
    }
}

@MainActor @Observable
final class UpdateReminderInput {
    fileprivate(set) var showsKeyboardFocus = false
}

private final class UpdateReminderHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

private final class UpdateReminderPanel: NSPanel {
    var input: UpdateReminderInput?
    override var canBecomeKey: Bool { true }

    override func resignKey() {
        input?.showsKeyboardFocus = false
        super.resignKey()
    }

    override func sendEvent(_ event: NSEvent) {
        switch event.type {
        case .keyDown where event.keyCode == UInt16(kVK_Tab):
            input?.showsKeyboardFocus = true
        case .leftMouseDown:
            input?.showsKeyboardFocus = false
        default:
            break
        }
        super.sendEvent(event)
    }
}
