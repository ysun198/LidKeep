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
    enum Phase { case checkingLid, ready, submitted, locked, idleRequested, finished }
    let session: String
    let start = ContinuousTime.now()
    let lockDeadline: TimeInterval
    let displayDeadline: TimeInterval
    private let state: Mutex<Phase>
    var phase: Phase { state.withLock { $0 } }
    var verified: Bool { state.withLock { $0 == .locked || $0 == .idleRequested } }

    init(session: String, lockBudget: TimeInterval, confirmed: Bool) {
        state = Mutex(confirmed ? .ready : .checkingLid)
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
            case (.checkingLid, .ready), (.ready, .submitted), (.ready, .locked), (.submitted, .locked),
                (.locked, .idleRequested):
                $0 = next
            default: throw CancellationError()
            }
        }
    }

    func finish() { state.withLock { $0 = .finished } }
}

/// A snapshot can prompt a physical check but cannot by itself cause a lock.
/// A slow check must not occupy either the AppKit/XPC caller or the lock worker.
private actor LidSensor {
    private nonisolated let queue = DispatchSerialQueue(label: Configuration.appID + ".lid", qos: .userInitiated)
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    func read(_ desktop: any LidLockDesktop) throws -> Bool? {
        try Task.checkCancellation()
        return desktop.lidClosed()
    }
}

/// The display lane can stall in WindowServer without delaying a subsequent lock.
private actor SessionLocker {
    private nonisolated let queue = DispatchSerialQueue(label: Configuration.appID + ".lock", qos: .userInitiated)
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    static let backoff = [80, 170, 350, 700, 1200]
    func locked(_ desktop: any LidLockDesktop) -> Bool { desktop.console() == .locked }

    func secure(_ close: LidClose, desktop: any LidLockDesktop, wait: LidWait) async throws -> LidLockResult? {
        if close.verified { return nil }
        var checks = Self.backoff.makeIterator()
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
                    checks = Self.backoff.makeIterator()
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

/// Event intake, the native workers and the deadline all run without the UI.
/// Only state transitions occur under this lock. Results go back to AppKit.
final class LidLockController: Sendable {
    typealias Revoke = @Sendable (String) -> Void
    // MainActor establishes the authorized link while the UI is ready.
    // A power transition can then arm or disarm the same stream directly
    // from XPC, even while AppKit is not processing events.
    private struct Subscription {
        let engine: ServiceChannel.Link
        let recovery: ServiceChannel.Link?
        let instance: String
        var revision: UInt64
    }

    private enum Access: Equatable {
        case off
        case waiting(String)
        case running(String)

        init(_ generation: String?, applied: Bool) {
            guard let generation else {
                self = .off
                return
            }
            self = applied ? .running(generation) : .waiting(generation)
        }

        var generation: String? {
            switch self {
            case .off: nil
            case .waiting(let id), .running(let id): id
            }
        }
    }

    private struct State {
        var subscription: Subscription?
        var revocation: LidRevocation?
        var access = Access.off
        var revoke: Revoke?
        var disconnected = false
        var closed: Bool?
        var close: LidClose?
        var deadline: Task<Void, Error>?
        var pending: Task<Void, Never>?

        mutating func suspend() {
            pending?.cancel()
            pending = nil
        }

        mutating func discard() {
            close?.finish()
            close = nil
            suspend()
            deadline?.cancel()
            deadline = nil
        }
    }
    private let state = Mutex(State())
    private let desktop: any LidLockDesktop
    private let sensor = LidSensor()
    private let locker = SessionLocker()
    private let display = DisplayIdle()
    private let wait: LidWait
    private let lockBudget: TimeInterval
    let available: Bool
    @MainActor var onResult: ((String, LidLockResult) -> Void)?
    var pending: Task<Void, Never>? { state.withLock { $0.pending } }

    init(
        desktop: any LidLockDesktop, lockBudget: TimeInterval = Configuration.lockConfirmationTimeout,
        wait: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.desktop = desktop
        available = desktop.available
        self.wait = wait
        self.lockBudget = lockBudget
    }

    deinit { state.withLock { $0.discard() } }

    /// Require a fresh console observation for this challenge. Never
    /// reuse a previous close, request a second lock or wait on AppKit.
    func confirmLock(on link: UUID, session: String, before deadline: TimeInterval) async -> Bool {
        guard deadline <= ContinuousTime.now() + Configuration.lockConfirmationTimeout else { return false }
        func ownsSession() -> Bool {
            state.withLock {
                $0.subscription?.engine.id == link && $0.access == .running(session) && !$0.disconnected
            }
        }
        var delays = SessionLocker.backoff.makeIterator()
        while ContinuousTime.now() < deadline {
            if ownsSession(), await locker.locked(desktop) {
                return ContinuousTime.now() < deadline && ownsSession()
            }
            guard let delay = delays.next() else { break }
            do { try await wait(.milliseconds(delay)) } catch { break }
        }
        return false
    }

    func disconnect() {
        state.withLock {
            $0.subscription = nil
            $0.disconnected = true
            $0.suspend()
        }
    }

    @MainActor func bind(_ snapshot: EngineSnapshot, engine: ServiceChannel.Link, recovery: ServiceChannel.Link?) {
        guard let order = snapshot.monitoring else { return }
        let subscription = Subscription(
            engine: engine, recovery: recovery, instance: order.instance, revision: order.revision)
        receive(snapshot, on: engine.id, binding: subscription)
    }

    func receive(_ snapshot: EngineSnapshot, on id: UUID) { receive(snapshot, on: id, binding: nil) }

    private func receive(_ snapshot: EngineSnapshot, on id: UUID, binding: Subscription?) {
        guard let order = snapshot.monitoring else { return }
        let access = Access(snapshot.sessionGeneration, applied: snapshot.runningGeneration != nil)
        update(access, reportedClosed: snapshot.power.lidClosed) { state in
            guard var stream = binding ?? state.subscription, stream.engine.id == id, stream.instance == order.instance
            else { return false }
            if let current = state.subscription, current.engine.id == id {
                guard current.instance == order.instance, order.revision >= current.revision else { return false }
                if order.revision == current.revision, stream.recovery?.id == current.recovery?.id { return false }
            }
            stream.revision = order.revision
            state.subscription = stream
            state.revocation = LidRevocation.bind(
                state.revocation, generation: access.generation, engine: stream.engine, recovery: stream.recovery)
            state.revoke = { [revocation = state.revocation] in revocation?.stop($0) }
            return true
        }
    }

    @discardableResult
    func stop(_ generation: String) -> Task<EngineSnapshot, Error>? {
        state.withLock { $0.revocation }?.stop(generation)
    }

    @MainActor func synchronize(
        session: String?, applied: Bool = true, reportedClosed: Bool?, revoke: Revoke? = nil
    ) {
        update(Access(session, applied: applied), reportedClosed: reportedClosed) { state in
            state.subscription = nil
            state.revocation?.retire()
            state.revocation = nil
            state.revoke = revoke
            return true
        }
    }

    /// A revision orders snapshots, never physical edges. Only changing the
    /// generation or receiving another physical close can retire a submission.
    private func update(
        _ access: Access, reportedClosed: Bool?, authorize: (inout State) -> Bool
    ) {
        state.withLock { s in
            guard authorize(&s) else { return }
            if s.access.generation != access.generation {
                s.discard()
                s.closed = nil
            }
            s.access = access
            s.disconnected = false
            guard case .running = access else {
                s.suspend()
                return
            }
            // The physical signal may have arrived while waiting for AC.
            // Start its budget immediately. Only missing evidence needs I/O.
            resume(&s, checkLid: s.closed == nil || reportedClosed == true)
        }
    }

    func lidChanged(closed: Bool) {
        state.withLock { s in
            guard s.access != .off else { return }
            if s.close?.phase == .checkingLid || (closed && s.closed != true) { s.discard() }
            s.closed = closed
            if closed {
                resume(&s)
            } else if let close = s.close, close.verified {
                conclude(close, .opened, in: &s)
            }
        }
    }

    private func resume(_ s: inout State, checkLid: Bool = false) {
        guard case .running(let session) = s.access, s.pending == nil, available else { return }
        if s.close == nil, s.closed == true || checkLid {
            let attempt = LidClose(session: session, lockBudget: lockBudget, confirmed: s.closed == true)
            s.close = attempt
            s.deadline = watch(attempt)
        }
        guard !s.disconnected, let close = s.close, close.phase != .finished else { return }
        s.pending = Task.detached(priority: .userInitiated) { [weak self, sensor, locker, display, desktop, wait] in
            let result: LidLockResult
            do {
                if close.phase == .checkingLid {
                    let closed = try await sensor.read(desktop)
                    guard try self?.confirm(closed, for: close) == true else { return }
                }
                if let failure = try await locker.secure(close, desktop: desktop, wait: wait) {
                    result = failure
                } else if self?.state.withLock({ $0.closed }) != true {
                    result = .opened
                } else {
                    try Task.checkCancellation()
                    result = try await display.settle(close, desktop: desktop, wait: wait)
                }
            } catch {
                result = close.verified ? .displayUnknown : .unconfirmed
            }
            await self?.finish(close, result)
        }
    }

    private func confirm(_ closed: Bool?, for attempt: LidClose) throws -> Bool {
        try state.withLock { s in
            guard s.close === attempt else { return false }
            try Task.checkCancellation()
            guard let closed else { throw CancellationError() }
            s.closed = closed
            guard closed else {
                s.discard()
                return false
            }
            try attempt.advance(to: .ready)
            return true
        }
    }

    private func watch(_ close: LidClose) -> Task<Void, Error> {
        Task.detached(priority: .userInitiated) { [weak self] in
            for end in [close.lockDeadline, close.displayDeadline] {
                let remaining = end - ContinuousTime.now()
                if remaining > 0 { try await Task.sleep(for: .seconds(remaining), clock: .continuous) }
                try Task.checkCancellation()
                switch close.phase {
                case .checkingLid, .ready, .submitted: await self?.finish(close, .unconfirmed)
                case .locked, .idleRequested:
                    if end == close.lockDeadline { continue }
                    await self?.finish(close, .displayUnknown)
                case .finished: break
                }
                return
            }
        }
    }

    private func finish(_ attempt: LidClose, _ result: LidLockResult) async {
        let delivery = state.withLock { s -> Task<Void, Never>? in
            guard !Task.isCancelled, s.close === attempt, attempt.phase != .finished else { return nil }
            conclude(attempt, result, in: &s)
            return s.pending
        }
        await delivery?.value
    }

    private func conclude(_ attempt: LidClose, _ result: LidLockResult, in s: inout State) {
        attempt.finish()
        s.suspend()
        s.deadline?.cancel()
        s.deadline = nil
        s.pending = Task.detached(priority: .userInitiated) { [weak self, revoke = s.revoke] in
            if result.requiresPause { revoke?(attempt.session) }
            let elapsed = Int((ContinuousTime.now() - attempt.start) * 1000)
            if result.warning != nil {
                lockLog.error("close result=\(result.rawValue, privacy: .public) elapsedMs=\(elapsed)")
            } else {
                lockLog.info("close result=\(result.rawValue, privacy: .public) elapsedMs=\(elapsed)")
            }
            await self?.deliver(attempt, result)
        }
    }

    @MainActor private func deliver(_ attempt: LidClose, _ result: LidLockResult) {
        let current = state.withLock { s in
            guard s.close === attempt else { return false }
            s.pending = nil
            return true
        }
        if current { onResult?(attempt.session, result) }
    }
}
