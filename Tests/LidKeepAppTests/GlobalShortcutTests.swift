// SPDX-FileCopyrightText: 2026 LidKeep contributors
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import KeyboardShortcuts
import XCTest

@testable import LidKeepFeature

@MainActor
final class GlobalShortcutTests: XCTestCase {
    func testNativeRegistrationAndMenuTrackingHonorOnePressAndCancellation() throws {
        let app = NSApplication.shared
        let shortcut = KeyboardShortcuts.Shortcut(.f19, modifiers: [.command, .control, .option, .shift])
        // Supply the binding only in this XCTest process. Never edit the user's shortcut.
        let defaults = UserDefaults.standard
        let domain = UserDefaults.argumentDomain
        let previous = defaults.volatileDomain(forName: domain)
        var arguments = previous
        arguments["KeyboardShortcuts_toggleKeepRunning"] = String(
            decoding: try JSONEncoder().encode(shortcut), as: UTF8.self)
        defaults.setVolatileDomain(arguments, forName: domain)
        defer { defaults.setVolatileDomain(previous, forName: domain) }
        XCTAssertEqual(KeyboardShortcuts.getShortcut(for: .toggleKeepRunning), shortcut)
        var prepared = 0
        var toggles = 0
        var dismissed = 0
        let controller = GlobalShortcutController(
            prepareToggle: {
                prepared += 1
                return {
                    toggles += 1
                    return true
                }
            }, finishMenuTracking: { dismissed += 1 })
        defer { controller.stop() }
        for _ in 0..<32 {
            controller.start()
            XCTAssertNil(controller.registrationIssue)
            XCTAssertTrue(KeyboardShortcuts.isEnabled(for: .toggleKeepRunning))
            controller.suspend()
            XCTAssertFalse(KeyboardShortcuts.isEnabled(for: .toggleKeepRunning))
            controller.resume()
            XCTAssertTrue(KeyboardShortcuts.isEnabled(for: .toggleKeepRunning))
            controller.stop()
            XCTAssertFalse(KeyboardShortcuts.isEnabled(for: .toggleKeepRunning))
        }
        controller.start()
        let menu = NSMenu()
        NotificationCenter.default.post(name: NSMenu.didBeginTrackingNotification, object: menu)
        defer { NotificationCenter.default.post(name: NSMenu.didEndTrackingNotification, object: menu) }
        // AppKit dispatches these only to this process's menu monitor.
        func key(_ type: NSEvent.EventType, repeatKey: Bool = false) throws {
            let event = try XCTUnwrap(
                NSEvent.keyEvent(
                    with: type, location: .zero, modifierFlags: shortcut.modifiers, timestamp: 1, windowNumber: 0,
                    context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: repeatKey,
                    keyCode: UInt16(shortcut.carbonKeyCode)))
            app.sendEvent(event)
        }
        try key(.keyDown)
        try key(.keyDown, repeatKey: true)
        try key(.keyDown)
        XCTAssertEqual(prepared, 1)
        XCTAssertEqual(toggles, 0)
        try key(.keyUp)
        XCTAssertEqual(toggles, 1)
        for cancellation in [
            NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification,
            NSWorkspace.sessionDidResignActiveNotification,
        ] {
            try key(.keyDown)
            NSWorkspace.shared.notificationCenter.post(name: cancellation, object: nil)
            try key(.keyUp)
        }
        XCTAssertEqual(prepared, 4)
        XCTAssertEqual(toggles, 1)
        XCTAssertEqual(dismissed, 1)
    }
}
