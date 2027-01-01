import Foundation
import LidKeepCore
import OSLog

// fault-point: reader.imports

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

    /// Never fall back to a synchronous read when this lane is saturated.
    @discardableResult
    package func submit<Value: Sendable>(
        _ read: @escaping @Sendable () -> Value, request: TimeInterval? = nil,
        complete: @escaping @ServiceActor @Sendable (Value) -> Void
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
                complete(value)
                // fault-point: reader.completed
                if accepted - issued >= Configuration.slowOperation {
                    logger.notice(
                        "Slow read lane=\(self.name, privacy: .public) sent=\(request ?? 0, privacy: .public) dispatch=\(began - issued, privacy: .public) elapsed=\(returned - began, privacy: .public) cpu=\(cpu, privacy: .public) queue=\(accepted - returned, privacy: .public)"
                    )
                }
            }
        }
        return true
    }
}
