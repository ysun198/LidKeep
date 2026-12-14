// SPDX-FileCopyrightText: 2026 LidKeep contributors
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import SwiftUI

/// Reports clicks in the hosting window that land outside the attached SwiftUI field.
/// SwiftUI remains the owner of focus; this view only observes the AppKit event boundary.
struct OutsideClickFocusMonitor: NSViewRepresentable {
    let onOutsideClick: () -> Void

    func makeNSView(context: Context) -> OutsideClickMonitorView {
        let view = OutsideClickMonitorView()
        view.onOutsideClick = onOutsideClick
        return view
    }

    func updateNSView(_ nsView: OutsideClickMonitorView, context: Context) {
        nsView.onOutsideClick = onOutsideClick
    }

    static func dismantleNSView(_ nsView: OutsideClickMonitorView, coordinator: ()) {
        nsView.stopMonitoring()
    }
}

final class OutsideClickMonitorView: NSView {
    var onOutsideClick: (() -> Void)?
    private var eventMonitor: Any?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        startMonitoring()
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        stopMonitoring()
        super.viewWillMove(toWindow: newWindow)
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func stopMonitoring() {
        guard let eventMonitor else { return }
        NSEvent.removeMonitor(eventMonitor)
        self.eventMonitor = nil
    }

    private func startMonitoring() {
        guard eventMonitor == nil, window != nil else { return }
        eventMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
            guard let self, let window = self.window, event.window === window else { return event }
            let point = self.convert(event.locationInWindow, from: nil)
            guard !self.bounds.contains(point) else { return event }
            self.onOutsideClick?()
            return event
        }
    }
}
