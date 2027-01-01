import Foundation
import LidKeepCore
import LidKeepSystem
import OSLog

final class RecoveryHealthSession: NSObject, RecoveryHealthProtocol, Sendable {
    private static let log = Logger(subsystem: Configuration.appID, category: "recovery-health")
    private let runtime: RecoveryRuntime
    private let session: String
    private let enginePID: Int32
    @ServiceActor private var controller: RecoveryController { runtime.controller }
    init(session: String, enginePID: Int32, runtime: RecoveryRuntime) {
        self.session = session
        self.enginePID = enginePID
        self.runtime = runtime
    }

    private func matchesWriter(_ lease: EngineLease) -> Bool {
        lease.engine.pid == enginePID && SystemIdentity.isWellFormed(lease.engine)
    }

    func admit(
        _ data: Data, stream: String, requestedAt: TimeInterval,
        withReply reply: @escaping @Sendable (AdmissionOutcome, String, TimeInterval, Bool) -> Void
    ) {
        ServiceActor.enqueue { [self] in
            @ServiceActor func reject(_ reason: String, as outcome: AdmissionOutcome = .rejected) {
                Self.log.error(
                    "Admission refused request=\(requestedAt, privacy: .public) reason=\(reason, privacy: .public)"
                )
                reply(outcome, self.controller.instanceID, 0, false)
            }
            guard data.count <= 16_384, UUID(uuidString: stream) != nil,
                runtime.permitsHealthRequest(issuedAt: requestedAt),
                let admission = try? JSONDecoder().decode(RecoveryAdmission.self, from: data),
                matchesWriter(admission.lease),
                admission.editID == nil || runtime.ownsStream(stream, session: session, lease: admission.lease)
            else { return reject("request") }
            let submitted = runtime.verify(.admission, issuedAt: requestedAt) { [self] identity in
                guard let identity, runtime.checkControlAccess(identity) == .available else { return reject("access") }
                guard runtime.permitsHealthRequest(issuedAt: requestedAt) else {
                    return reject("expired", as: .unavailable)
                }
                do {
                    let permitsWrite = try controller.authorize(
                        admission, now: ProcessInfo.processInfo.systemUptime, consoleUID: identity.console,
                        while: { self.runtime.permitsHealthRequest(issuedAt: requestedAt) })
                    guard runtime.engineListener?.isConnected(session) == true else {
                        controller.revoke(admission.lease.generation, reason: .engineLost)
                        throw ServiceError("运行许可已失效。")
                    }
                    guard runtime.permitsHealthRequest(issuedAt: requestedAt) else {
                        if admission.editID == nil {
                            controller.revoke(admission.lease.generation, reason: .engineLost)
                        }
                        runtime.changed()
                        return reject("expired", as: .unavailable)
                    }
                    let window = runtime.beginEvidence(
                        stream, session: session, admission: admission, issued: requestedAt)
                    runtime.changed()  // Arm the deadline before acknowledging.
                    // fault-point: recovery.before-reply
                    reply(
                        permitsWrite ? .allowed : .waiting, self.controller.instanceID, window.deadline, window.pending)
                    // fault-point: recovery.approved
                } catch StoreLockError.busy {
                    reject("lock-busy", as: .unavailable)
                } catch {
                    runtime.changed()
                    reject(error.localizedDescription)
                    runtime.scheduleSynchronization(after: 0.1)
                }
            }
            if !submitted { reject("reader-busy", as: .unavailable) }
        }
    }

    func progress(_ stream: String, engine: TimeInterval, client: TimeInterval) {
        ServiceActor.enqueue { [self] in
            runtime.observeProgress(stream, session: session, engine: engine, client: client)
        }
    }

    func readiness(
        requestedAt: TimeInterval, revokedGeneration: String?, revokedReason: String?,
        withReply reply: @escaping @Sendable (String, String?, String?, String, Bool) -> Void
    ) {
        ServiceActor.enqueue { [self] in
            let finish: @ServiceActor @Sendable (Bool, Bool) -> Void = { [self] ready, allowed in
                runtime.changed()
                let revoked = controller.revocation
                reply(
                    ready ? runtime.bootID : "", revoked?.generation, revoked?.reason.rawValue,
                    controller.instanceID, allowed)
            }
            guard runtime.permitsHealthRequest(issuedAt: requestedAt) else { return finish(false, false) }
            do {
                if let revocation = try SessionRevocation.decode(generation: revokedGeneration, reason: revokedReason) {
                    controller.revoke(revocation.generation, reason: revocation.reason)
                }
            } catch { return finish(false, false) }
            let submitted = runtime.verify(.admission, issuedAt: requestedAt) { [self] identity in
                guard let identity, runtime.permitsHealthRequest(issuedAt: requestedAt) else {
                    return finish(false, false)
                }
                let access = runtime.checkControlAccess(identity)
                guard access != .absent else { return finish(false, false) }
                runtime.synchronize()
                finish(
                    controller.canAuthorize && runtime.permitsHealthRequest(issuedAt: requestedAt), access == .available
                )
            }
            if !submitted { finish(false, false) }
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
