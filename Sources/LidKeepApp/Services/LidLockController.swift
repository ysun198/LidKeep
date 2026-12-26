import Dispatch
import Foundation
import LidKeepCore
import LidKeepSystem
import OSLog
import Synchronization

private let lockLog = Logger(subsystem: Configuration.appID, category: "LidLock")

enum LidLockResult: String, Sendable {
    case asleep, opened, unlocked, unconfirmed, displayUnknown, displayAwake, displayFailed, sessionChanged

    var requiresPause: Bool { self == .unconfirmed || self == .sessionChanged }

    var warning: String? {
        switch self {
        case .unconfirmed, .sessionChanged: "锁屏未确认，已请求停止合盖运行。请按 ⌃⌘Q 锁屏"
        case .displayFailed, .displayAwake, .displayUnknown: "已锁屏，未能确认所有显示器熄灭"
        case .asleep, .opened, .unlocked: nil
        }
    }
}

/// A physical close outlives individual XPC attachments. Only a new close starts a new budget.
/// The mutex protects transitions only. No OS call, wait or callback holds it.
private final class LidClose: Sendable {
    enum Phase { case ready, submitted, locked, idleRequested, finished }
    let session: String
    let start = ContinuousTime.now()
    let lockDeadline: TimeInterval
    let displayDeadline: TimeInterval
    private let state = Mutex(Phase.ready)
    var phase: Phase { state.withLock { $0 } }
    var verified: Bool { state.withLock { $0 == .locked || $0 == .idleRequested } }

    init(session: String, lockBudget: TimeInterval) {
        self.session = session
        lockDeadline = start + lockBudget
        displayDeadline = lockDeadline + 2
    }

    /// Cancellation before this boundary leaves the operation available for a reconnect.
    /// Once issued, both native requests are observation-only, including across reconnects.
    func advance(to next: Phase) throws {
        try state.withLock {
            try Task.checkCancellation()
            switch ($0, next) {
            case (.ready, .submitted), (.ready, .locked), (.submitted, .locked), (.locked, .idleRequested):
                $0 = next
            default: throw CancellationError()
            }
        }
    }

    func finish() { state.withLock { $0 = .finished } }
}

/// The display lane can stall in WindowServer without delaying a subsequent lock.
private actor SessionLocker {
    private nonisolated let queue = DispatchSerialQueue(label: Configuration.appID + ".lock", qos: .userInitiated)
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    func secure(_ close: LidClose, desktop: any LidLockDesktop, wait: LidWait) async throws -> LidLockResult? {
        if close.verified { return nil }
        let backoff = [80, 170, 350, 700, 1200]
        var checks = backoff.makeIterator()
        while true {
            try Task.checkCancellation()
            guard ContinuousTime.now() < close.lockDeadline else { return .unconfirmed }
            let console = desktop.console()
            try Task.checkCancellation()
            guard ContinuousTime.now() < close.lockDeadline else { return .unconfirmed }
            switch console {
            case .notOwner: return .sessionChanged
            case .unavailable: break
            case .locked:
                try close.advance(to: .locked)
                lockLog.info("Observed lock after \(Int((ContinuousTime.now() - close.start) * 1000)) ms")
                return nil
            case .unknown, .unlocked:
                if close.phase == .ready {
                    try close.advance(to: .submitted)
                    lockLog.info("Requesting native session lock")
                    desktop.lock()
                    // A late ownership reading still needs a post-request observation.
                    // Restart the short intervals once, never the absolute deadline.
                    checks = backoff.makeIterator()
                }
            }
            guard let delay = checks.next() else { return .unconfirmed }
            try await wait(.milliseconds(delay))
        }
    }
}

private actor DisplayIdle {
    private nonisolated let queue = DispatchSerialQueue(label: Configuration.appID + ".display", qos: .utility)
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    func settle(_ close: LidClose, desktop: any LidLockDesktop, wait: LidWait) async throws -> LidLockResult {
        var result = LidLockResult.displayUnknown
        let checks = [0, 170, 350, 700, 1200]
        for (step, delay) in checks.enumerated() {
            if delay > 0 { try await wait(.milliseconds(delay)) }
            try Task.checkCancellation()
            guard ContinuousTime.now() < close.displayDeadline else { break }
            switch desktop.console() {
            case .unlocked: return .unlocked
            case .notOwner: return .displayUnknown
            case .unknown, .unavailable: continue
            case .locked: break
            }
            guard desktop.lidClosed() != false else { return .opened }
            switch desktop.displays(since: close.start) {
            case .asleep: return .asleep
            case .unknown: result = .displayUnknown
            case .awake: result = .displayAwake
            }

            // The first check gives loginwindow a chance to blank the displays. The last
            // check is observation only. Never diagnose failure from a pre-request sample.
            try Task.checkCancellation()
            if close.phase == .locked, step > 0, step < checks.count - 1,
                desktop.console() == .locked, desktop.lidClosed() == true,
                ContinuousTime.now() < close.displayDeadline
            {
                try close.advance(to: .idleRequested)
                lockLog.info("Requesting display idle")
                guard desktop.idleDisplays() else { return .displayFailed }
                result = .displayUnknown
            }
        }
        return result
    }
}

private typealias LidWait = @Sendable (Duration) async throws -> Void

@MainActor
final class LidLockController {
    private let desktop: any LidLockDesktop
    private let locker = SessionLocker()
    private let display = DisplayIdle()
    private let wait: LidWait
    private let lockBudget: TimeInterval
    private var session: String?
    private var disconnected = false
    private var closed = false
    private var close: LidClose?
    private var deadline: Task<Void, Error>?
    private(set) var pending: Task<Void, Never>?
    var onResult: ((String, LidLockResult) -> Void)?
    var available: Bool { desktop.available }

    init(
        desktop: any LidLockDesktop, lockBudget: TimeInterval = 3,
        wait: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.desktop = desktop
        self.wait = wait
        self.lockBudget = lockBudget
    }

    deinit {
        deadline?.cancel()
        pending?.cancel()
    }

    /// Retain the last protected generation and any physical edges during an outage.
    /// There is no authority to issue a request again until a live snapshot arrives.
    func disconnect() {
        disconnected = true
        pending?.cancel()
        pending = nil
    }

    /// A snapshot can straddle an edge. Use it only to prompt a live read.
    func synchronize(session next: String?, reportedClosed: Bool?) {
        let changed = disconnected || session != next
        disconnected = false
        if changed {
            session = next
            pending?.cancel()
            pending = nil
        }
        guard let next, available else {
            // Waiting for AC can temporarily disarm an otherwise unchanged session.
            // Do not replay a completed close when it becomes eligible again.
            discard(rememberVerified: true)
            return
        }
        if let close, close.session != next { discard() }
        if changed || reportedClosed != closed, let current = desktop.lidClosed() {
            lidChanged(closed: current)
        }
        if changed { resume() }
    }

    func lidChanged(closed: Bool) {
        if closed && !self.closed { discard() }
        self.closed = closed
        if closed {
            resume()
        } else if let close, close.verified {
            finish(close, .opened)
        }
    }

    private func discard(rememberVerified: Bool = false) {
        if let close {
            let retain = rememberVerified && (close.verified || close.phase == .finished)
            close.finish()
            if !retain { self.close = nil }
        }
        pending?.cancel()
        pending = nil
        deadline?.cancel()
        deadline = nil
    }

    private func resume() {
        guard let session, pending == nil, available else { return }
        if close == nil, closed {
            let attempt = LidClose(session: session, lockBudget: lockBudget)
            close = attempt
            watch(attempt)
        }
        guard !disconnected, let close, close.phase != .finished else { return }
        pending = Task(priority: .userInitiated) { [weak self, locker, display, desktop, wait] in
            do {
                if let failure = try await locker.secure(close, desktop: desktop, wait: wait) {
                    try Task.checkCancellation()
                    self?.finish(close, failure)
                    return
                }
                try Task.checkCancellation()
                guard self?.closed == true else {
                    self?.finish(close, .opened)
                    return
                }
                let result = try await display.settle(close, desktop: desktop, wait: wait)
                try Task.checkCancellation()
                self?.finish(close, result)
            } catch {
                guard !Task.isCancelled else { return }
                self?.finish(close, close.verified ? .displayUnknown : .unconfirmed)
            }
        }
    }

    private func watch(_ close: LidClose) {
        deadline = Task { [weak self] in
            for end in [close.lockDeadline, close.displayDeadline] {
                let remaining = end - ContinuousTime.now()
                if remaining > 0 { try await Task.sleep(for: .seconds(remaining), clock: .continuous) }
                try Task.checkCancellation()
                switch close.phase {
                case .ready, .submitted: self?.finish(close, .unconfirmed)
                case .locked, .idleRequested:
                    if end == close.lockDeadline { continue }
                    self?.finish(close, .displayUnknown)
                case .finished: break
                }
                return
            }
        }
    }

    private func finish(_ attempt: LidClose, _ result: LidLockResult) {
        guard close === attempt, attempt.phase != .finished else { return }
        attempt.finish()
        pending?.cancel()
        pending = nil
        deadline?.cancel()
        deadline = nil
        let elapsed = Int((ContinuousTime.now() - attempt.start) * 1000)
        if result.warning != nil {
            lockLog.error("close result=\(result.rawValue, privacy: .public) elapsedMs=\(elapsed)")
        } else {
            lockLog.info("close result=\(result.rawValue, privacy: .public) elapsedMs=\(elapsed)")
        }
        onResult?(attempt.session, result)
    }
}
