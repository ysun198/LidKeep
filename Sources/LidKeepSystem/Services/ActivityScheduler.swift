import Foundation
import LidKeepCore

/// Dispatch can deliver a timer early, or queue an event before its deadline
/// changes. The stored deadline is authoritative, and is consumed exactly once.
@ServiceActor
final class ServiceDeadline {
    private let source = DispatchSource.makeTimerSource(flags: .strict, queue: ServiceActor.queue)
    private let action: @ServiceActor () -> Void
    private(set) var due: DispatchTime?

    init(action: @escaping @ServiceActor () -> Void) {
        self.action = action
        source.setEventHandler { [weak self] in
            ServiceActor.assumeIsolated { self?.wake(at: .now()) }
        }
        source.activate()
    }

    func schedule(at deadline: DispatchTime?) {
        guard due != deadline else { return }
        due = deadline
        source.schedule(deadline: deadline ?? .distantFuture)
    }

    func wake(at now: DispatchTime) {
        guard let due else { return }
        guard now >= due else {
            source.schedule(deadline: due)
            return
        }
        self.due = nil
        action()
    }

    deinit { source.cancel() }
}

/// Only telemetry repeats. All other work shares one earliest-deadline source.
/// All methods and callbacks use the service actor's serial executor.
@ServiceActor
public final class ActivityScheduler {
    private let queue = ServiceActor.queue
    private let sample: @ServiceActor () -> Void
    private let deadline: ServiceDeadline
    private var sampling: DispatchSourceTimer?
    private var active = false
    private var scheduledRefresh = false

    public init(sample: @escaping @ServiceActor () -> Void, check: @escaping @ServiceActor () -> Void) {
        self.sample = sample
        deadline = ServiceDeadline(action: check)
    }

    /// Any service turn can consume a due inspection. Always arm the hard
    /// deadline before starting it, even if the reader never returns.
    @discardableResult
    package func update(
        active: Bool, checkAfter safety: TimeInterval?, inspectionAfter inspection: TimeInterval? = nil,
        refreshAfter refresh: TimeInterval? = nil, measuredFrom anchor: DispatchTime = .now()
    ) -> Bool {
        if self.active != active {
            self.active = active
            sampling?.cancel()
            sampling = nil
            if active {
                sampling = repeating(Configuration.powerSanityInterval, leeway: 3, handler: sample)
            }
        }
        let inspect = active && (inspection ?? .infinity) <= 0 && (safety ?? .infinity) > 0
        let hard = min(safety ?? .infinity, inspect ? .infinity : inspection ?? .infinity)
        let delay = min(hard, refresh ?? .infinity)
        guard delay.isFinite else {
            deadline.schedule(at: nil)
            return inspect
        }
        // Descheduling between sampling the clocks and arming the timer
        // consumes the budget instead of shifting the deadline.
        let next = anchor + max(Configuration.schedulingResolution, delay)
        // Repeated events must not postpone an already due check by the
        // minimum 10 ms on every turn. A check recomputes the next deadline.
        if inspect || next < (deadline.due ?? .distantFuture) || (scheduledRefresh && delay == hard) {
            scheduledRefresh = delay < hard
            deadline.schedule(at: next)
        }
        return inspect
    }

    private func repeating(
        _ interval: TimeInterval, leeway: TimeInterval,
        handler: @escaping @ServiceActor @Sendable () -> Void
    ) -> DispatchSourceTimer {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(
            deadline: .now() + interval, repeating: interval,
            leeway: .milliseconds(Int(leeway * 1_000)))
        timer.setEventHandler { ServiceActor.assumeIsolated(handler) }
        timer.resume()
        return timer
    }

    deinit {
        sampling?.cancel()
    }
}
