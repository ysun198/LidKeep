// SPDX-FileCopyrightText: 2026 LidKeep contributors
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import LidKeepCore
import Synchronization

/// Confined to the engine's work queue. Liveness travels over signed XPC.
/// One health probe and, during preparation, one bounded authorization request.
@ServiceActor
public final class RecoveryHealthClient {
    private let queue = ServiceActor.queue
    private let requirement: String
    private struct Transport {
        var connection: NSXPCConnection?
        var lifetime: ConnectionLifetime?
    }
    private final class ConnectionLifetime: Sendable {
        let connected = Atomic(true)
    }
    private let transport = Mutex(Transport())
    private var requestID: UUID?
    private lazy var probeTimeout = ServiceDeadline { [weak self] in self?.invalidate() }
    private var lastAttempt: TimeInterval?
    private var completions: [@ServiceActor (Bool) -> Void] = []
    private struct Arm {
        let id: UUID
        let generation: String
        let timeout: DispatchWorkItem
        let reply: EngineController.AuthorizationReply
    }
    private var pendingArm: Arm?
    private var revokedSession: SessionRevocation?
    public var didUpdate: (@ServiceActor () -> Void)?
    public private(set) var pulse: RecoveryPulse?
    public private(set) var requestCount: UInt64 = 0
    public var isConnected: Bool { transport.withLock { $0.lifetime?.connected.load(ordering: .acquiring) == true } }

    public init(team: String) throws {
        requirement = try SystemIdentity.requirement(identifier: Configuration.recoveryID, team: team)
    }

    package func checkReadiness(_ completion: @escaping @ServiceActor (Bool) -> Void) {
        completions.append(completion)
        poll(payload: nil)
    }

    package func renew(_ lease: EngineLease) {
        // A missing payload means readiness, never a failed renewal.
        guard let payload = try? JSONEncoder().encode(lease) else {
            invalidate()
            return
        }
        poll(payload: payload)
    }

    /// A new start needs a fresh no-lease barrier after prior revocations.
    /// A request already in flight may predate the pause, so do not coalesce it.
    func prepareForStart(
        while isCurrent: @escaping @ServiceActor () -> Bool,
        _ completion: @escaping @ServiceActor (Bool) -> Void
    ) {
        if requestID != nil {
            completions.append { [weak self] success in
                guard let self, success, isCurrent() else {
                    completion(false)
                    return
                }
                self.checkReadiness(completion)
            }
        } else {
            checkReadiness(completion)
        }
    }

    public func nextPollDelay(now: TimeInterval) -> TimeInterval? {
        guard requestID == nil else { return nil }
        return LeaseRules.nextRecoveryProbeDelay(pulse: pulse, lastAttempt: lastAttempt, now: now)
    }

    private func poll(payload: Data?) {
        guard requestID == nil else { return }
        let id = UUID()
        let issuedAt = ContinuousTime.now()
        let sentAt = ProcessInfo.processInfo.systemUptime
        lastAttempt = sentAt
        requestID = id
        requestCount &+= 1
        probeTimeout.schedule(at: .now() + Configuration.recoveryRequestTimeout)
        let revoked = revokedSession
        let sent = withConnection { connection in
            guard
                let proxy = connection.remoteObjectProxyWithErrorHandler({ @Sendable [weak self] _ in
                    ServiceActor.enqueue { [weak self] in if self?.requestID == id { self?.invalidate() } }
                }) as? RecoveryHealthProtocol
            else { return false }
            proxy.probe(
                lease: payload,
                requestedAt: issuedAt, revokedGeneration: revoked?.generation,
                revokedReason: revoked?.reason.rawValue
            ) { [weak self] bootID, revokedGeneration, revokedReason, instanceID, desktopAllowsControl in
                ServiceActor.enqueue { [weak self] in
                    guard let self, self.requestID == id else { return }
                    // A delayed queue can deliver a reply before an already due timeout.
                    guard ContinuousTime.now() < issuedAt + Configuration.recoveryRequestTimeout else {
                        self.invalidate()
                        return
                    }
                    self.probeTimeout.schedule(at: nil)
                    self.requestID = nil
                    let revocation: SessionRevocation?
                    do {
                        revocation = try SessionRevocation.decode(generation: revokedGeneration, reason: revokedReason)
                    } catch {
                        self.invalidate()
                        return
                    }
                    if !bootID.isEmpty {
                        // A probe sent before arm may reply after it. The later arm
                        // acknowledgement already proves more recent progress.
                        if self.pulse?.bootID != bootID || (self.pulse?.uptime ?? -1) <= sentAt {
                            self.pulse = RecoveryPulse(
                                bootID: bootID, uptime: sentAt, desktopAllowsControl: desktopAllowsControl,
                                revocation: revocation,
                                instanceID: instanceID)
                        }
                    } else if let revocation, var previous = self.pulse,
                        previous.instanceID == instanceID, previous.uptime <= sentAt
                    {
                        // Carry revocation without extending a failed request's health.
                        previous.desktopAllowsControl = desktopAllowsControl
                        previous.revocation = revocation
                        self.pulse = previous
                    }
                    self.finish(!bootID.isEmpty)
                    self.didUpdate?()
                }
            }
            return true
        }
        if !sent { invalidate() }
    }

    func arm(_ admission: RecoveryAdmission, reply: @escaping EngineController.AuthorizationReply) {
        let failure = ServiceError("保护服务未确认接管，未开启合盖运行。")
        let now = ContinuousTime.now()
        guard admission.deadline.isOpen(at: now), let payload = try? JSONEncoder().encode(admission) else {
            reply(.failure(failure))
            return
        }
        cancelArm()
        let id = UUID()
        let sentAt = ProcessInfo.processInfo.systemUptime
        let due = min(admission.deadline.expiresAt, now + Configuration.recoveryRequestTimeout)
        let timeout = DispatchWorkItem { [weak self] in
            ServiceActor.assumeIsolated { self?.finishArm(id, with: .failure(failure)) }
        }
        pendingArm = Arm(id: id, generation: admission.lease.generation, timeout: timeout, reply: reply)
        requestCount &+= 1
        queue.asyncAfter(deadline: .now() + max(0, due - ContinuousTime.now()), execute: timeout)
        let sent = withConnection { connection in
            guard
                let proxy = connection.remoteObjectProxyWithErrorHandler({ @Sendable [weak self] _ in
                    ServiceActor.enqueue { self?.finishArm(id, with: .failure(failure)) }
                }) as? RecoveryHealthProtocol
            else {
                return false
            }
            proxy.arm(payload, requestedAt: now) { [weak self] accepted, permitsWrite, instanceID in
                ServiceActor.enqueue {
                    guard let self, self.pendingArm?.id == id else { return }
                    guard ContinuousTime.now() < due, self.isConnected, accepted else {
                        self.finishArm(id, with: .failure(failure))
                        return
                    }
                    // A delayed reply must not replace newer evidence or
                    // create authorization on a replaced Recovery instance.
                    if let previous = self.pulse,
                        previous.instanceID != instanceID
                            || previous.revocation?.generation == admission.lease.generation
                    {
                        self.finishArm(id, with: .failure(failure))
                        return
                    }
                    let newer = self.pulse.flatMap { $0.uptime > sentAt ? $0 : nil }
                    self.pulse = RecoveryPulse(
                        bootID: admission.lease.bootID, uptime: max(sentAt, self.pulse?.uptime ?? sentAt),
                        desktopAllowsControl: newer?.desktopAllowsControl ?? true,
                        revocation: self.pulse?.revocation,
                        instanceID: instanceID)
                    self.finishArm(id, with: .success(permitsWrite))
                }
            }
            return true
        }
        if !sent { finishArm(id, with: .failure(failure)) }
    }

    private func finishArm(_ id: UUID, with result: Result<Bool, Error>) {
        guard let arm = pendingArm, arm.id == id else { return }
        pendingArm = nil
        arm.timeout.cancel()
        arm.reply(result)
    }

    private func cancelArm() {
        guard let arm = pendingArm else { return }
        pendingArm = nil
        arm.timeout.cancel()
    }

    public func quiesce() {
        guard completions.isEmpty else { return }  // Keep an explicit readiness request.
        probeTimeout.schedule(at: nil)
        lastAttempt = nil
        requestID = nil
        finish(false)
    }

    func revoke(_ generation: String, reason: StopReason) {
        if pendingArm?.generation == generation { cancelArm() }
        revokedSession = SessionRevocation(generation: generation, reason: reason)
        // Recovery can only restore sleep. No acknowledgement is needed before
        // Engine restores it too; a late message cannot re-enable the setting.
        _ = withConnection(creating: false) { connection in
            guard
                let proxy = connection.remoteObjectProxyWithErrorHandler({ @Sendable _ in }) as? RecoveryHealthProtocol
            else {
                return false
            }
            proxy.revoke(generation, reason: reason.rawValue) { _ in }
            return true
        }
    }

    /// Native connection objects stay inside this lock. Only Sendable payloads,
    /// request IDs and replies cross into the service execution domain.
    private nonisolated func withConnection(
        creating: Bool = true,
        _ operation: @Sendable (NSXPCConnection) -> Bool
    ) -> Bool {
        transport.withLock { state in
            if state.connection == nil {
                guard creating else { return false }
                let connection = NSXPCConnection(machServiceName: Configuration.recoveryID, options: .privileged)
                connection.remoteObjectInterface = NSXPCInterface(with: RecoveryHealthProtocol.self)
                connection.setCodeSigningRequirement(requirement)
                let lifetime = ConnectionLifetime()
                connection.invalidationHandler = { @Sendable [weak self] in
                    guard lifetime.connected.exchange(false, ordering: .acquiringAndReleasing) else { return }
                    ServiceActor.enqueue { [weak self] in
                        guard let self, self.transport.withLock({ $0.lifetime === lifetime }) else { return }
                        self.invalidate()
                    }
                }
                connection.interruptionHandler = connection.invalidationHandler
                connection.activate()
                state.connection = connection
                state.lifetime = lifetime
            }
            guard state.lifetime?.connected.load(ordering: .acquiring) == true else { return false }
            return operation(state.connection!)
        }
    }

    private func finish(_ success: Bool) {
        let callbacks = completions
        completions.removeAll()
        for callback in callbacks { callback(success) }
    }

    private func invalidate() {
        // A proof belongs to exactly one authenticated transport.
        pulse = nil
        transport.withLock { state in
            state.connection?.invalidate()
            state = Transport()
        }
        probeTimeout.schedule(at: nil)
        requestID = nil
        if let arm = pendingArm {
            finishArm(arm.id, with: .failure(ServiceError("保护服务连接已结束。")))
        }
        finish(false)
        didUpdate?()
    }

    deinit {
        transport.withLock { $0.connection?.invalidate() }
    }
}
