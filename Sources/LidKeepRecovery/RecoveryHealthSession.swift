import Foundation
import LidKeepCore
import LidKeepSystem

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
        try validateWriter(renewal.lease)
        return renewal
    }

    private func validateWriter(_ lease: EngineLease) throws {
        guard lease.engine.pid == enginePID, SystemIdentity.isWellFormed(lease.engine) else {
            throw ServiceError("运行许可与连接进程不符。")
        }
    }

    func arm(
        _ data: Data, requestedAt: TimeInterval, withReply reply: @escaping @Sendable (Bool, Bool, String) -> Void
    ) {
        ServiceActor.enqueue {
            do {
                let now = ProcessInfo.processInfo.systemUptime
                guard self.runtime.permitsHealthRequest(issuedAt: requestedAt),
                    data.count <= 16_384, self.runtime.checkControlAccess() == .available
                else {
                    reply(false, false, self.controller.instanceID)
                    return
                }
                let admission = try JSONDecoder().decode(RecoveryAdmission.self, from: data)
                try self.validateWriter(admission.lease)
                let permitsWrite = try self.controller.authorize(
                    admission, now: now, consoleUID: SystemIdentity.consoleUID(),
                    while: { self.runtime.permitsHealthRequest(issuedAt: requestedAt) })
                guard self.runtime.permitsHealthRequest(issuedAt: requestedAt) else {
                    throw ServiceError("运行许可已失效。")
                }
                self.runtime.changed()  // Arm the deadline before acknowledging.
                reply(true, permitsWrite, self.controller.instanceID)
                // Validate the applied state once Engine has released its lock.
                self.runtime.scheduleSynchronization(after: 0.2)
            } catch {
                self.runtime.changed()
                reply(false, false, self.controller.instanceID)
                self.runtime.scheduleSynchronization(after: 0.1)
            }
        }
    }

    func probe(
        lease data: Data?, requestedAt: TimeInterval,
        revokedGeneration: String?, revokedReason: String?,
        withReply reply: @escaping @Sendable (String, String?, String?, String, Bool) -> Void
    ) {
        ServiceActor.enqueue {
            do {
                let now = ProcessInfo.processInfo.systemUptime
                let renewal = try data.map(self.decodeRenewal)
                let isCurrent = { @ServiceActor in
                    self.runtime.permitsHealthRequest(issuedAt: requestedAt, renewal: renewal)
                }
                guard isCurrent() else {
                    throw ServiceError("过期或不可用的健康请求。")
                }
                let access = self.runtime.checkControlAccess()
                guard access != .absent else { throw ServiceError("过期或不可用的健康请求。") }
                if let revocation = try SessionRevocation.decode(generation: revokedGeneration, reason: revokedReason) {
                    self.controller.revoke(revocation.generation, reason: revocation.reason)
                }
                if let renewal {
                    if access == .available {
                        try self.controller.receiveHeartbeat(
                            renewal.lease, now: now, consoleUID: SystemIdentity.consoleUID(), while: isCurrent)
                    }
                } else {
                    // Engine requests this before taking the control lock for
                    // a new start. Finish any prior generation before replying.
                    self.runtime.synchronize()
                    guard self.controller.canAuthorize else { throw ServiceError("保护服务正在恢复。") }
                }
                guard isCurrent() else {
                    throw ServiceError("过期或不可用的健康请求。")
                }
                self.runtime.changed()
                reply(
                    self.runtime.bootID, self.controller.revocation?.generation,
                    self.controller.revocation?.reason.rawValue,
                    self.controller.instanceID, access == .available)
            } catch {
                self.runtime.changed()
                reply(
                    "", self.controller.revocation?.generation, self.controller.revocation?.reason.rawValue,
                    self.controller.instanceID, false)
            }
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
