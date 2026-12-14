// SPDX-FileCopyrightText: 2026 LidKeep contributors
// SPDX-License-Identifier: GPL-3.0-only

import Foundation

/// One lifetime for the XPC object and its identity. Only the current link
/// may announce a loss. Explicit retirement never requests a reconnect.
@MainActor
final class ServiceChannel {
    struct Link {
        let id = UUID()
        let connection: NSXPCConnection
    }

    private enum State {
        case attaching(Link)
        case ready(Link)
    }
    private var state: State?
    var onDisconnect: (() -> Void)?

    var current: Link? {
        switch state {
        case .attaching(let link), .ready(let link): link
        case nil: nil
        }
    }

    var ready: Link? {
        if case .ready(let link) = state { return link }
        return nil
    }

    func activate(_ link: Link, awaitingAdmission: Bool = false) {
        invalidate()
        let lost: @Sendable () -> Void = { [weak self, id = link.id] in
            Task { @MainActor in self?.disconnect(id) }
        }
        link.connection.interruptionHandler = lost
        link.connection.invalidationHandler = lost
        state = awaitingAdmission ? .attaching(link) : .ready(link)
        link.connection.activate()
    }

    func confirm(_ id: UUID) throws {
        guard case .attaching(let link) = state, link.id == id else { throw CancellationError() }
        state = .ready(link)
    }

    func disconnect(_ id: UUID) {
        guard current?.id == id else { return }
        invalidate()
        onDisconnect?()
    }

    func invalidate() {
        let previous = current
        state = nil
        previous?.connection.invalidate()
    }
}
