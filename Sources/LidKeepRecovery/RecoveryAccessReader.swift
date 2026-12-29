// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import LidKeepCore
import LidKeepSystem

/// A proof always samples after its request. An event can only report a veto.
/// Neither path keeps a positive answer for a later request.
@ServiceActor
final class RecoveryAccessReader {
    enum Request { case admission, renewal }
    struct Snapshot: Sendable {
        let console: UInt32?
        let assertions: LidSleepAssertions
    }

    private typealias Checks = ServiceReadPair<UInt32?, LidSleepAssertions>
    private let admission = Checks("recovery-admission", "admission-claims")
    private let renewal = Checks("recovery-identity", "renewal-claims")
    private var currentRenewal: Checks?
    private let events = ServiceReadLane("recovery-events")
    private let readAssertions: @Sendable (TimeInterval?) -> LidSleepAssertions
    private var pendingVeto: (@ServiceActor @Sendable (StopReason) -> Void)?

    init(
        readAssertions: @escaping @Sendable (TimeInterval?) -> LidSleepAssertions = {
            LidSleepAssertions.current(request: $0)
        }
    ) {
        self.readAssertions = readAssertions
    }

    /// Only a successful arm can displace a renewal. A blocked system call
    /// may still return, but its answer no longer belongs to a live request.
    func didAuthorize() { currentRenewal = nil }

    func verify(
        _ request: Request, issuedAt: TimeInterval? = nil, console: @escaping @Sendable () -> UInt32?,
        complete: @escaping @ServiceActor @Sendable (Snapshot?) -> Void
    ) -> Bool {
        // Reuse the now idle admission lane if the old renewal is still
        // draining. Never queue work or create a new worker on a handoff.
        if request == .renewal && currentRenewal != nil { return false }
        let lane = request == .renewal && !renewal.busy ? renewal : admission
        guard !lane.busy else { return false }
        if request == .renewal { currentRenewal = lane }
        return lane.submit(
            console, { [readAssertions] in readAssertions(issuedAt) }, request: issuedAt,
            complete: { [self] console, assertions, _ in
                if request == .renewal {
                    guard currentRenewal === lane else { return complete(nil) }
                    currentRenewal = nil
                }
                complete(Snapshot(console: console, assertions: assertions))
            })
    }

    /// A veto must be able to overtake a blocked proof. Coalesce one actor
    /// turn and keep at most one trailing sample during an event read.
    func observe(veto: @escaping @ServiceActor @Sendable (StopReason) -> Void) {
        let enqueue = pendingVeto == nil && !events.busy
        pendingVeto = veto
        if enqueue { ServiceActor.enqueue { self.drainEvents() } }
    }

    private func drainEvents() {
        guard let veto = pendingVeto else { return }
        pendingVeto = nil
        _ = events.submit(
            { [readAssertions] in readAssertions(nil) },
            complete: { [self] assertions in
                if let reason = assertions.stopReason { veto(reason) }
                drainEvents()
            })
    }
}
