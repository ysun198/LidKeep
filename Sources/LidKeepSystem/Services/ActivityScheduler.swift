import Foundation
import LidKeepCore

/// Dispatch can deliver a timer early, or queue an event before its deadline
/// changes. The stored deadline is authoritative, and is consumed exactly once.
@ServiceActor
final class ServiceDeadline {
    private let source = DispatchSource.makeTimerSource(flags: .strict, queue: ServiceActor.queue)
    private let action: @ServiceActor () -> Void
    private(set) var due: DispatchTime?
    private(set) var deliveryDelay: TimeInterval = 0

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
        deliveryDelay = Double(now.uptimeNanoseconds - due.uptimeNanoseconds) / 1e9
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
    package var deliveryDelay: TimeInterval { deadline.deliveryDelay }
    private var sampling: DispatchSourceTimer?
    private var active = false

    public init(sample: @escaping @ServiceActor () -> Void, check: @escaping @ServiceActor () -> Void) {
        self.sample = sample
        deadline = ServiceDeadline(action: check)
    }

    public func update(active: Bool, checkAfter: TimeInterval?, measuredFrom anchor: DispatchTime = .now()) {
        if self.active != active {
            self.active = active
            sampling?.cancel()
            sampling = nil
            if active {
                sampling = repeating(Configuration.powerSanityInterval, leeway: 3, handler: sample)
            }
        }
        guard let delay = checkAfter, delay.isFinite else {
            deadline.schedule(at: nil)
            return
        }
        // Descheduling between sampling the clocks and arming the timer
        // consumes the budget instead of shifting the deadline.
        let next = anchor + max(0.01, delay)
        // Repeated events must not postpone an already due check by the
        // minimum 10 ms on every turn. A check recomputes the next deadline.
        if let due = deadline.due, due <= next { return }
        deadline.schedule(at: next)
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
