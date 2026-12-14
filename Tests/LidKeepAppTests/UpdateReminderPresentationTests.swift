// SPDX-FileCopyrightText: 2026 LidKeep contributors
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import SwiftUI
import XCTest

@testable import LidKeepFeature

@MainActor
final class UpdateReminderPresentationTests: XCTestCase {
    private let version = "0.32.4"

    func testCardIsCenteredAboveTheDockWorkArea() {
        let screen = NSRect(x: 0, y: 80, width: 1440, height: 800)
        let frame = UpdateReminderPresentation.frame(size: fittingSize(), screen: screen)
        let card = frame.insetBy(dx: UpdateReminderLayout.shadowInset, dy: UpdateReminderLayout.shadowInset)
        XCTAssertEqual(frame.midX, screen.midX)
        XCTAssertEqual(card.minY, screen.minY + 48)
        let versionText = Text("LidKeep \(version)").font(.system(size: 13)).fixedSize()
        let versionWidth = NSHostingView(rootView: versionText).fittingSize.width
        XCTAssertEqual(card.width, 20 + 38 + 12 + versionWidth + 34, accuracy: 1)
        XCTAssertEqual(card.height, 126, accuracy: 2)
        XCTAssertTrue(screen.contains(frame))
    }

    func testCardUsesTheSecondaryDisplaysOwnWorkArea() {
        let screen = NSRect(x: -1440, y: 100, width: 1380, height: 900)
        let frame = UpdateReminderPresentation.frame(size: fittingSize(), screen: screen)
        let card = frame.insetBy(dx: UpdateReminderLayout.shadowInset, dy: UpdateReminderLayout.shadowInset)
        XCTAssertEqual(frame.midX, screen.midX)
        XCTAssertEqual(card.minY, 148)
        XCTAssertTrue(screen.contains(frame))
    }

    func testRestartButtonIsCenteredOnTheCard() throws {
        let host = NSHostingView(rootView: makeView())
        host.setFrameSize(host.fittingSize)
        host.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let scale = CGFloat(bitmap.pixelsHigh) / host.bounds.height
        let buttonCenterFromBottom = UpdateReminderLayout.shadowInset + 20 + 14
        let y = bitmap.pixelsHigh - Int(buttonCenterFromBottom * scale)
        let inset = Int((UpdateReminderLayout.shadowInset + 8) * scale)
        let surface = try XCTUnwrap(bitmap.colorAt(x: inset, y: y)?.usingColorSpace(.sRGB))
        let capsule = (inset..<(bitmap.pixelsWide - inset)).filter { x in
            guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { return false }
            return color.redComponent > surface.redComponent + 0.04
        }
        let first = try XCTUnwrap(capsule.first)
        let last = try XCTUnwrap(capsule.last)
        XCTAssertEqual(CGFloat(last - first + 1) / scale, 64, accuracy: 1)
        let buttonCenter = CGFloat(first + last + 1) / (2 * scale)
        let cardCenter = CGFloat(bitmap.pixelsWide) / (2 * scale)
        XCTAssertEqual(buttonCenter, cardCenter, accuracy: 1)
    }

    private func fittingSize() -> NSSize {
        NSHostingView(rootView: makeView()).fittingSize
    }

    private func makeView() -> UpdateReminderView {
        _ = NSApplication.shared
        return UpdateReminderView(
            card: .init(version: version, build: "test"),
            input: UpdateReminderInput(),
            onOpen: {}, onDismiss: {})
    }
}
