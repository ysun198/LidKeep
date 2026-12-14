// SPDX-FileCopyrightText: 2026 LidKeep contributors
// SPDX-License-Identifier: GPL-3.0-only

import LidKeepCore

/// Orders service observations separately from user actions. A push may win
/// the race with a reply, but cannot establish a connection on its own.
struct EngineObservations {
    enum Phase { case unregistered, approval, connecting, ready, reopen }
    enum Source {
        case push, reply
        case edit(RunOptions.Edit, target: EngineRequest.Target)
    }
    enum Outcome {
        case ignored, duplicate, replaced
        case accepted(EngineSnapshot)
    }
    private enum Connection {
        case unregistered, approval, reopen
        case connecting(latest: EngineSnapshot?)
        case ready(EngineSnapshot)

        var snapshot: EngineSnapshot? {
            if case .ready(let value) = self { return value }
            return nil
        }

        var target: EngineRequest.Target? {
            guard let snapshot, SessionPresentation(snapshot) != .transitioning else { return nil }
            return snapshot.control.target
        }
    }

    // A target can disappear and return while a shortcut is held. Count
    // boundaries, not heartbeats, countdown ticks or power-source changes.
    private(set) var continuity: UInt64 = 0
    private var connection: Connection = .connecting(latest: nil) {
        didSet {
            if oldValue.target != connection.target
                || oldValue.snapshot?.monitoring?.instance != connection.snapshot?.monitoring?.instance
            {
                continuity &+= 1
            }
        }
    }

    var snapshot: EngineSnapshot? { connection.snapshot }
    var target: EngineRequest.Target? { connection.target }
    var phase: Phase {
        switch connection {
        case .unregistered: .unregistered
        case .approval: .approval
        case .connecting: .connecting
        case .ready: .ready
        case .reopen: .reopen
        }
    }

    /// Once this copy loses its installation, only a new process can attach.
    mutating func retire() { connection = .reopen }
    mutating func disconnect() {
        guard phase != .reopen else { return }
        connection = .connecting(latest: nil)
    }
    mutating func unavailable(needsApproval: Bool) {
        guard phase != .reopen else { return }
        connection = needsApproval ? .approval : .unregistered
    }

    mutating func receive(
        _ incoming: EngineSnapshot, via source: Source, keeping options: RunOptions
    ) -> (Outcome, RunOptions?) {
        let outcome = order(incoming, via: source)
        if case .replaced = outcome { return (outcome, nil) }
        return (outcome, preferences(after: incoming, via: source, keeping: options))
    }

    private mutating func order(_ incoming: EngineSnapshot, via source: Source) -> Outcome {
        let value: EngineSnapshot
        switch connection {
        case .approval, .unregistered, .reopen: return .ignored
        case .connecting(let pending):
            if let pending, let old = pending.monitoring, let next = incoming.monitoring,
                old.instance == next.instance, next.revision < old.revision
            {
                value = pending
            } else {
                value = incoming
            }
            if case .push = source {
                connection = .connecting(latest: value)
                return .ignored
            }
        case .ready(let previous):
            // A confirmed stream belongs to one service instance. Only a
            // fresh connection can establish another revision sequence.
            if let old = previous.monitoring, let next = incoming.monitoring {
                guard old.instance == next.instance else { return .replaced }
                if next.revision < old.revision { return .ignored }
                if next.revision == old.revision { return .duplicate }
            }
            value = incoming
        }
        connection = .ready(value)
        return .accepted(value)
    }

    /// The latest observation owns the display. Only an edit reply may
    /// supply evidence for a preference missing from that observation.
    private func preferences(after incoming: EngineSnapshot, via source: Source, keeping options: RunOptions)
        -> RunOptions?
    {
        guard let current = snapshot else { return nil }
        let live = RunOptions(snapshot: current, fallback: options)
        guard case .edit(let edit, .session(let generation)) = source,
            incoming.monitoring?.instance == current.monitoring?.instance, incoming.lastError == nil
        else { return live }

        if incoming.isIdle {
            // A normal limit can win while processing an edit. Only this
            // exact idle interval may retain the choice for next time.
            guard current.isIdle, current.control == incoming.control, current.lastError == nil,
                incoming.reason == .end(.timerExpired) || incoming.reason == .end(.lowBattery)
            else { return live }
            return edit.applying(to: options)
        }

        guard incoming.sessionGeneration == generation else { return live }
        let disabled = edit.command == .setDuration(minutes: .never) && incoming.autoCloseMinutes == 0
        if let live {
            guard disabled, current.sessionGeneration == generation, !live.countdownEnabled,
                current.committedEdit == incoming.committedEdit
            else { return live }
            return edit.applying(to: live)
        }

        // Restoration may overtake a reply. Only the latest committed edit
        // can supply the missing settings. Stop history is diagnostic only.
        guard let receipt = incoming.committedEdit, current.committedEdit == receipt else { return nil }
        return RunOptions(snapshot: incoming, fallback: disabled ? edit.applying(to: options) : options)
    }
}
