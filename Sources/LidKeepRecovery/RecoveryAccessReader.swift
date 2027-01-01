// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import LidKeepCore
import LidKeepSystem

/// Each scheduled check takes fresh samples. An event can only report a veto.
@ServiceActor
final class RecoveryAccessReader {
    enum Request { case admission, renewal }
    enum Snapshot: Sendable, Equatable {
        case verified(UInt32)
        case desktopUnavailable, desktopBlocked
        case refused(LidSleepAssertions)

        var console: UInt32? {
            if case .verified(let uid) = self { return uid }
            return nil
        }
    }

    /// A group owns one outstanding read per lane. A negative result
    /// consumes its reply immediately. The other lanes drain in place.
    @ServiceActor
    private final class Group {
        let owner: ServiceReadLane
        private var installation: ServiceReadLane?
        let assertions: ServiceReadLane
        var busy: Bool { owner.busy || installation?.busy == true || assertions.busy }
        private var reply: (@ServiceActor (Snapshot) -> Void)?
        private var uid: UInt32?

        init(_ name: String, claims: String) {
            owner = ServiceReadLane(name + "-identity")
            assertions = ServiceReadLane(claims)
        }

        func read(
            at issued: TimeInterval?, console: @escaping @Sendable () -> UInt32?,
            installed: (@Sendable () -> Bool)?, claims: @escaping @Sendable () -> LidSleepAssertions,
            desktop: @escaping @ServiceActor @Sendable (UInt32) -> ApplicationLifetime.Access,
            complete: @escaping @ServiceActor (Snapshot) -> Void
        ) {
            reply = complete
            uid = nil
            owner.submit(console, request: issued) { [self] value in
                guard let value else { return finish(.desktopUnavailable) }
                switch desktop(value) {
                case .absent: return finish(.desktopUnavailable)
                case .blocked: return finish(.desktopBlocked)
                case .available: uid = value
                }
                join()
            }
            if let installed {
                let lane = installation ?? ServiceReadLane("recovery-admission-installation")
                installation = lane
                lane.submit(installed, request: issued) { [self] valid in
                    if valid { join() } else { finish(.desktopUnavailable) }
                }
            }
            assertions.submit(claims, request: issued) { [self] value in
                if value.stopReason == nil { join() } else { finish(.refused(value)) }
            }
        }

        private func join() {
            if !busy, let uid { finish(.verified(uid)) }
        }

        private func finish(_ result: Snapshot) {
            let complete = reply
            reply = nil
            complete?(result)
        }
    }

    private let admission = Group("recovery-admission", claims: "admission-claims")
    private let renewal = Group("recovery", claims: "renewal-claims")
    private var currentRenewal: Group?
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
        installed: @escaping @Sendable () -> Bool,
        desktop: @escaping @ServiceActor @Sendable (UInt32) -> ApplicationLifetime.Access = { _ in .available },
        complete: @escaping @ServiceActor @Sendable (Snapshot?) -> Void
    ) -> Bool {
        // Reuse the now idle admission lane if the old renewal is still
        // draining. Never queue work or create a new worker on a handoff.
        if request == .renewal && currentRenewal != nil { return false }
        let lane = request == .renewal && !renewal.busy ? renewal : admission
        guard !lane.busy else { return false }
        if request == .renewal { currentRenewal = lane }
        lane.read(
            at: issuedAt, console: console, installed: request == .admission ? installed : nil,
            claims: { [readAssertions] in
                // fault-point: access.scheduled
                return readAssertions(issuedAt)
            }, desktop: desktop,
            complete: { [self] result in
                if request == .renewal {
                    guard currentRenewal === lane else { return complete(nil) }
                    currentRenewal = nil
                }
                complete(result)
            })
        return true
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
