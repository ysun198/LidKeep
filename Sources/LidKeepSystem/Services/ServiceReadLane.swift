import Foundation
import LidKeepCore
import OSLog

/// Only immutable inputs and read results cross this boundary. Requests cannot
/// hold a transaction lock, publish state or renew a lease on the worker.
@ServiceActor
package final class ServiceReadLane {
    private let queue: DispatchQueue
    private let limit: Int
    private let name: String
    private let logger = Logger(subsystem: Configuration.appID, category: "service-reads")
    private var pending = 0
    // fault-point: reader.fields

    package init(_ name: String, limit: Int = 1) {
        self.name = name
        self.limit = limit
        queue = DispatchQueue(label: Configuration.appID + "." + name, qos: .userInitiated)
    }

    package var busy: Bool { pending >= limit }

    package struct Timing: Sendable {
        let dispatch: TimeInterval
        let elapsed: TimeInterval
        let cpu: TimeInterval
        let queue: TimeInterval
        var total: TimeInterval { dispatch + elapsed + queue }
    }

    /// Never fall back to a synchronous read when this lane is saturated.
    package func submit<Value: Sendable>(
        _ read: @escaping @Sendable () -> Value,
        request: TimeInterval? = nil,
        complete: @escaping @ServiceActor @Sendable (Value) -> Void
    ) -> Bool {
        submitTimed(read, request: request) { value, _ in complete(value) }
    }

    @discardableResult
    package func submitTimed<Value: Sendable>(
        _ read: @escaping @Sendable () -> Value, request: TimeInterval? = nil,
        complete: @escaping @ServiceActor @Sendable (Value, Timing) -> Void
    ) -> Bool {
        guard !busy else { return false }
        pending += 1
        // fault-point: reader.admitted
        let issued = ContinuousTime.now()
        queue.async { [self] in
            let began = ContinuousTime.now()
            let startedCPU = ContinuousTime.threadCPU()
            // fault-point: reader.acquire
            let value = read()
            let cpu = ContinuousTime.threadCPU() - startedCPU
            let returned = ContinuousTime.now()
            ServiceActor.enqueue { [self] in
                pending -= 1
                let accepted = ContinuousTime.now()
                complete(
                    value,
                    Timing(dispatch: began - issued, elapsed: returned - began, cpu: cpu, queue: accepted - returned))
                if accepted - issued >= RenewalCadence.slow {
                    logger.notice(
                        "Slow read lane=\(self.name, privacy: .public) sent=\(request ?? 0, privacy: .public) dispatch=\(began - issued, privacy: .public) elapsed=\(returned - began, privacy: .public) cpu=\(cpu, privacy: .public) queue=\(accepted - returned, privacy: .public)"
                    )
                }
            }
        }
        return true
    }
}

/// A pair has one slot. Both reads start in the same actor turn, neither
/// worker waits for the other, and the actor consumes their results once.
@ServiceActor
package final class ServiceReadPair<Left: Sendable, Right: Sendable> {
    private let left: ServiceReadLane
    private let right: ServiceReadLane
    private var leftResult: (Left, ServiceReadLane.Timing)?
    private var rightResult: (Right, ServiceReadLane.Timing)?

    package init(_ left: String, _ right: String) {
        self.left = ServiceReadLane(left)
        self.right = ServiceReadLane(right)
    }

    package var busy: Bool { left.busy || right.busy }

    @discardableResult
    package func submit(
        _ a: @escaping @Sendable () -> Left, _ b: @escaping @Sendable () -> Right,
        request: TimeInterval? = nil,
        complete: @escaping @ServiceActor @Sendable (Left, Right, ServiceReadLane.Timing) -> Void
    ) -> Bool {
        guard !busy else { return false }
        let join: @ServiceActor @Sendable () -> Void = { [self] in
            guard let (a, leftTiming) = leftResult, let (b, rightTiming) = rightResult else { return }
            leftResult = nil
            rightResult = nil
            complete(a, b, leftTiming.total >= rightTiming.total ? leftTiming : rightTiming)
        }
        left.submitTimed(a, request: request) { [self] value, timing in
            leftResult = (value, timing)
            join()
        }
        right.submitTimed(b, request: request) { [self] value, timing in
            rightResult = (value, timing)
            join()
        }
        return true
    }
}
