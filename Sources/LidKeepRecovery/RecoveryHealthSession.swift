import Foundation
import LidKeepCore
import LidKeepSystem
import OSLog

final class RecoveryHealthSession: NSObject, RecoveryHealthProtocol, Sendable {
    private let runtime: RecoveryRuntime
    private let enginePID: Int32
    @ServiceActor private var controller: RecoveryController { runtime.controller }
    init(enginePID: Int32, runtime: RecoveryRuntime) {
        self.enginePID = enginePID
        self.runtime = runtime
    }
    private func decodeRenewal(_ data: Data) throws -> RecoveryRenewal {
        guard data.count <= 16_384 else { throw ServiceError("运行许可无效。") }
        let renewal = try JSONDecoder().decode(RecoveryRenewal.self, from: data)
        guard matchesWriter(renewal.lease) else {
            throw ServiceError("运行许可与连接进程不符。")
        }
        return renewal
    }

    private func matchesWriter(_ lease: EngineLease) -> Bool {
        lease.engine.pid == enginePID && SystemIdentity.isWellFormed(lease.engine)
    }

    func arm(
        _ data: Data, requestedAt: TimeInterval, withReply reply: @escaping @Sendable (Bool, Bool, String) -> Void
    ) {
        ServiceActor.enqueue { [self] in
            guard data.count <= 16_384, runtime.permitsHealthRequest(issuedAt: requestedAt),
                let admission = try? JSONDecoder().decode(RecoveryAdmission.self, from: data),
                matchesWriter(admission.lease)
            else { return reply(false, false, controller.instanceID) }
            let submitted = runtime.verify(.admission, issuedAt: requestedAt) { [self] identity in
                guard let identity, runtime.permitsHealthRequest(issuedAt: requestedAt),
                    runtime.checkControlAccess(identity) == .available
                else { return reply(false, false, controller.instanceID) }
                do {
                    let permitsWrite = try controller.authorize(
                        admission, now: ProcessInfo.processInfo.systemUptime, consoleUID: identity.console,
                        while: { self.runtime.permitsHealthRequest(issuedAt: requestedAt) })
                    runtime.accessReader.didAuthorize()
                    guard runtime.permitsHealthRequest(issuedAt: requestedAt) else {
                        throw ServiceError("运行许可已失效。")
                    }
                    runtime.changed()  // Arm the deadline before acknowledging.
                    // fault-point: recovery.before-reply
                    reply(true, permitsWrite, self.controller.instanceID)
                    // fault-point: recovery.approved
                    runtime.scheduleSynchronization(after: 0.2)
                } catch {
                    runtime.changed()
                    reply(false, false, controller.instanceID)
                    runtime.scheduleSynchronization(after: 0.1)
                }
            }
            if !submitted { reply(false, false, controller.instanceID) }
        }
    }

    private let logger = Logger(subsystem: Configuration.appID, category: "recovery-probe")

    func probe(
        lease data: Data?, requestedAt: TimeInterval,
        revokedGeneration: String?, revokedReason: String?,
        withReply reply: @escaping @Sendable (String, String?, String?, String, Bool) -> Void
    ) {
        let received = ContinuousTime.now()
        ServiceActor.enqueue { [self] in
            let dequeued = ContinuousTime.now()
            let finish: @ServiceActor @Sendable (String, Bool, Bool) -> Void = { [self] stage, accepted, allowed in
                runtime.changed()
                let revoked = controller.revocation
                reply(
                    accepted ? runtime.bootID : "", revoked?.generation, revoked?.reason.rawValue,
                    controller.instanceID, allowed)
                // fault-point: recovery.replied
                let completed = ContinuousTime.now()
                if !accepted || !allowed || completed - requestedAt >= RenewalCadence.slow {
                    logger.notice(
                        "Probe stage=\(stage, privacy: .public) sent=\(requestedAt, privacy: .public) inbound=\(received - requestedAt, privacy: .public) queue=\(dequeued - received, privacy: .public) verify=\(completed - dequeued, privacy: .public) allowed=\(allowed)"
                    )
                }
            }
            do {
                let renewal = try data.map(decodeRenewal)
                let isCurrent: @ServiceActor @Sendable () -> Bool = { [self] in
                    runtime.permitsHealthRequest(issuedAt: requestedAt, renewal: renewal)
                }
                guard isCurrent() else { return finish("admission-expired", false, false) }
                if let revocation = try SessionRevocation.decode(generation: revokedGeneration, reason: revokedReason) {
                    controller.revoke(revocation.generation, reason: revocation.reason)
                }
                let submittedAt = ContinuousTime.now()
                let submitted = runtime.verify(renewal == nil ? .admission : .renewal, issuedAt: requestedAt) {
                    [self] identity in
                    let ready = ContinuousTime.now()
                    if ready - dequeued >= RenewalCadence.slow {
                        logger.notice(
                            "Access sent=\(requestedAt, privacy: .public) decode=\(submittedAt - dequeued, privacy: .public) checks=\(ready - submittedAt, privacy: .public)"
                        )
                    }
                    guard let identity else { return finish("superseded", false, false) }
                    guard isCurrent() else { return finish("identity-expired", false, false) }
                    guard let renewal else {
                        let access = runtime.checkControlAccess(identity)
                        guard access != .absent else { return finish("no-desktop", false, false) }
                        runtime.synchronize()
                        guard controller.canAuthorize, isCurrent() else { return finish("not-ready", false, false) }
                        return finish("readiness", true, access == .available)
                    }
                    // A paused or edited contract can overtake the read. Do
                    // not apply its old assertion sample to the replacement.
                    guard controller.activeLease?.authorizes(renewal.lease) == true else {
                        return finish("superseded", false, false)
                    }
                    let access = runtime.checkControlAccess(identity)
                    guard access != .absent else { return finish("desktop-lost", false, false) }
                    if access == .available {
                        do {
                            try controller.receiveHeartbeat(
                                renewal.lease, now: ProcessInfo.processInfo.systemUptime,
                                consoleUID: identity.console, while: isCurrent)
                        } catch {
                            return finish("contract-rejected", false, false)
                        }
                    }
                    guard isCurrent() else { return finish("commit-expired", false, false) }
                    finish("renewal", true, access == .available)
                }
                if !submitted { finish("identity-busy", false, false) }
            } catch { finish("malformed", false, false) }
        }
    }

    func revoke(_ generation: String, reason: String, withReply reply: @escaping @Sendable (Bool) -> Void) {
        ServiceActor.enqueue {
            guard let revocation = try? SessionRevocation.decode(generation: generation, reason: reason) else {
                reply(false)
                return
            }
            self.controller.revoke(revocation.generation, reason: revocation.reason)
            self.runtime.changed()
            reply(true)
        }
    }
}
