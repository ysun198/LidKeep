// SPDX-FileCopyrightText: 2026 LidKeep contributors
// SPDX-License-Identifier: GPL-3.0-only

import Foundation

/// Owns background work for the App's service connections. User commands and
/// shutdown never queue behind a read. A lost attachment retires existing work
/// immediately, even if a transport callback will only arrive at its deadline.
@MainActor
final class ServiceMaintenance {
    private final class Request {
        var repeatRequested = false
    }

    private var read: Request?
    private var report: Request?

    var isReading: Bool { read != nil }

    func refresh(checkRegistration: Bool, perform: (Bool) async -> Void) async {
        if let read {
            if checkRegistration { read.repeatRequested = true }
            return
        }
        let current = Request()
        read = current
        await perform(checkRegistration)
        while read === current, current.repeatRequested {
            current.repeatRequested = false
            await perform(true)
        }
        if read === current { read = nil }
    }

    /// Each delivery samples the current desktop. A burst before dispatch needs
    /// one sample. A change while waiting for acknowledgement needs one more.
    func desktopChanged(perform: @escaping @MainActor () async -> Void) {
        if let report {
            report.repeatRequested = true
            return
        }
        let current = Request()
        report = current
        Task { [weak self] in
            while self?.report === current {
                current.repeatRequested = false
                await perform()
                if !current.repeatRequested { break }
            }
            if self?.report === current { self?.report = nil }
        }
    }

    // One finite budget for a whole outage, including repeated disconnects.
    // A command or reserved restart may defer the next attempt, never spend it.
    private enum Recovery {
        case idle
        case pending(next: Int)
        case scheduled(Task<Void, Never>)
    }

    private var recovery = Recovery.idle
    var reconnecting: Bool {
        if case .idle = recovery { return false }
        return true
    }

    func disconnected() {
        read = nil
        report = nil
        if case .idle = recovery { recovery = .pending(next: 0) }
    }

    func retire() {
        read = nil
        report = nil
        resetRetry()
    }

    func resetRetry() {
        if case .scheduled(let task) = recovery { task.cancel() }
        recovery = .idle
    }

    enum Attempt { case performed, deferred }

    func resume(
        wait: @escaping (Duration) async throws -> Void,
        attempt: @escaping @MainActor () async -> Attempt, exhausted: @escaping @MainActor () -> Void
    ) {
        guard case .pending(let next) = recovery else { return }
        recovery = .scheduled(
            Task { [weak self] in
                let delays: [Duration] = [.milliseconds(200), .seconds(1), .seconds(2), .seconds(4), .seconds(8)]
                for index in next..<delays.count {
                    do { try await wait(delays[index]) } catch { break }
                    guard !Task.isCancelled else { return }
                    let result = await attempt()
                    guard !Task.isCancelled else { return }
                    if case .deferred = result {
                        self?.recovery = .pending(next: index)
                        return
                    }
                }
                guard !Task.isCancelled else { return }
                self?.recovery = .idle
                exhausted()
            })
    }
}
