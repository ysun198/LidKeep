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

    package init(_ name: String, limit: Int = 1) {
        self.name = name
        self.limit = limit
        queue = DispatchQueue(label: Configuration.appID + "." + name, qos: .userInitiated)
    }

    package var busy: Bool { pending >= limit }

    /// Never fall back to a synchronous read when this lane is saturated.
    package func submit<Value: Sendable>(
        _ read: @escaping @Sendable () -> Value,
        complete: @escaping @ServiceActor @Sendable (Value) -> Void
    ) -> Bool {
        guard !busy else { return false }
        pending += 1
        let issued = ContinuousTime.now()
        queue.async { [self] in
            let began = ContinuousTime.now()
            let value = read()
            let returned = ContinuousTime.now()
            ServiceActor.enqueue { [self] in
                pending -= 1
                let accepted = ContinuousTime.now()
                complete(value)
                if accepted - issued >= 0.25 {
                    logger.notice(
                        "Slow read lane=\(self.name, privacy: .public) dispatch=\(began - issued, privacy: .public) io=\(returned - began, privacy: .public) queue=\(accepted - returned, privacy: .public)"
                    )
                }
            }
        }
        return true
    }
}
