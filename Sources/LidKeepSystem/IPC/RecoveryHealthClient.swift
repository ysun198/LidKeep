import Foundation
import LidKeepCore
import OSLog
import Synchronization

/// Reverse traffic is accepted only on the pinned connection and current arm.
private final class EvidenceReceiver: NSObject, RecoveryEventsProtocol, Sendable {
    // fault-point: engine.receiver-fields
    private let deliver: @Sendable (String, Double?, Double, Double, PowerWindow, String?) -> Void

    init(_ client: RecoveryHealthClient) {
        deliver = { [weak client] stream, started, completed, received, through, revoked in
            ServiceActor.enqueue { [weak client] in
                client?.receive(
                    stream, started: started, completed: completed, received: received, power: through,
                    revoked: revoked)
            }
        }
    }

    func evidence(
        _ stream: String, started: NSNumber?, completed: TimeInterval, powerDeadline: TimeInterval, powerPending: Bool,
        revoked: String?
    ) {
        // fault-point: engine.receiving
        let received = ProcessInfo.processInfo.systemUptime
        deliver(
            stream, started?.doubleValue, completed, received,
            PowerWindow(deadline: powerDeadline, pending: powerPending), revoked)
    }
}

/// The proposal has no commit. The peer can still protect the old contract.
struct AdmissionUnavailable: LocalizedError {
    var errorDescription: String? { "设置未修改，请重试。" }
}

/// Admission uses a bounded handshake. During operation the two services
/// publish their own progress independently, without a request/reply cycle.
@ServiceActor
public final class RecoveryHealthClient {
    private let queue = ServiceActor.queue
    private let observationDeadline: @ServiceActor () -> TimeInterval
    private let makeConnection: @Sendable () -> NSXPCConnection
    private let logger = Logger(subsystem: Configuration.appID, category: "recovery-health")
    // Only the service actor creates or replaces a connection. The
    // invalidation handler can veto it immediately, even with a busy actor.
    private final class Transport {
        let connection: NSXPCConnection
        let lifetime = ConnectionLifetime()
        init(_ connection: NSXPCConnection) { self.connection = connection }
        deinit { connection.invalidate() }
    }
    private final class ConnectionLifetime: Sendable {
        let connected = Atomic(true)
    }
    private var transport: Transport?
    private let sendingProgress = DispatchGroup()
    private struct Stream {
        let id: String
        let contract: EngineLease
        let peer: any RecoveryHealthProtocol
        var evidence: SafetyEvidence
        var published: TimeInterval
        var power: PowerWindow
    }
    // fault-point: engine.stream-fields
    private var stream: Stream?
    private var readiness: UUID?
    private lazy var timeout = ServiceDeadline { [weak self] in self?.invalidate("readiness-timeout") }
    private var completions: [@ServiceActor (Bool) -> Void] = []
    private struct Arm {
        let id: UUID
        let generation: String
        let editing: Bool
        let timeout: DispatchWorkItem
        let reply: EngineController.AuthorizationReply
    }
    private var pendingArm: Arm?
    private var replacingStream: Bool { pendingArm?.editing == false }
    private var revokedSession: SessionRevocation?
    /// Returns whether the current Engine actually applied this proof.
    package var didUpdate: (@ServiceActor (EngineLease?, TimeInterval?) -> Bool)?
    package var scheduleInspection: (@ServiceActor @Sendable () -> Void)?
    public private(set) var pulse: RecoveryPulse?
    public private(set) var requestCount: UInt64 = 0
    package private(set) var diagnostics = RenewalDiagnostics()
    public var isConnected: Bool { transport?.lifetime.connected.load(ordering: .acquiring) == true }

    package convenience init(team: String, power: PowerSnapshotCache) throws {
        let requirement = try SystemIdentity.requirement(identifier: Configuration.recoveryID, team: team)
        self.init(
            observationDeadline: { power.observationDeadline },
            makeConnection: {
                let connection = NSXPCConnection(machServiceName: Configuration.recoveryID, options: .privileged)
                connection.setCodeSigningRequirement(requirement)
                return connection
            })
    }

    // Tests use an anonymous listener. Production always pins the signed worker.
    init(
        observationDeadline: @escaping @ServiceActor () -> TimeInterval = { .infinity },
        makeConnection: @escaping @Sendable () -> NSXPCConnection
    ) {
        self.observationDeadline = observationDeadline
        self.makeConnection = makeConnection
    }

    package func checkReadiness(_ completion: @escaping @ServiceActor (Bool) -> Void) {
        completions.append(completion)
        guard readiness == nil else { return }
        let id = UUID()
        readiness = id
        let sent = ProcessInfo.processInfo.systemUptime
        let start = ContinuousTime.now()
        timeout.schedule(at: .now() + Configuration.recoveryRequestTimeout)
        requestCount &+= 1
        let revoked = revokedSession
        let sentRequest = withConnection { connection in
            guard
                let proxy = connection.remoteObjectProxyWithErrorHandler({ @Sendable [weak self] _ in
                    ServiceActor.enqueue { if self?.readiness == id { self?.invalidate("readiness") } }
                }) as? RecoveryHealthProtocol
            else { return false }
            proxy.readiness(
                requestedAt: start, revokedGeneration: revoked?.generation, revokedReason: revoked?.reason.rawValue
            ) { [weak self] boot, generation, reason, instance, allowed in
                ServiceActor.enqueue {
                    guard let self, self.readiness == id else { return }
                    guard self.isConnected, !instance.isEmpty,
                        LeaseRules.isFresh(
                            start, now: ContinuousTime.now(), timeout: Configuration.recoveryRequestTimeout)
                    else { return self.invalidate("readiness-expired") }
                    do {
                        let stop = try SessionRevocation.decode(generation: generation, reason: reason)
                        self.pulse =
                            boot.isEmpty
                            ? nil
                            : RecoveryPulse(
                                bootID: boot, uptime: sent, desktopAllowsControl: allowed, revocation: stop,
                                instanceID: instance, powerDeadline: start + Configuration.powerObservationTimeout)
                        self.finish(!boot.isEmpty)
                    } catch { self.invalidate("invalid-revocation") }
                }
            }
            return true
        }
        if !sentRequest { invalidate("transport") }
    }

    /// A new start needs a fresh no-lease barrier after prior revocations.
    /// A request already in flight may predate the pause, so do not coalesce it.
    func prepareForStart(
        while isCurrent: @escaping @ServiceActor () -> Bool,
        _ completion: @escaping @ServiceActor (Bool) -> Void
    ) {
        if readiness != nil {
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

    package func nextCheckDelay(now: TimeInterval) -> TimeInterval? {
        guard let stream, !replacingStream else { return nil }
        // fault-point: engine.next-check
        return stream.evidence.nextInspection - now
    }

    /// Coalesce a longer power window with the next proof. A shorter limit
    /// applies immediately. Neither operation is a new identity observation.
    package func reconcilePower(awake: TimeInterval, continuous: TimeInterval) -> TimeInterval? {
        guard let stream, let pulse, !replacingStream,
            let delay = LeaseRules.powerRefreshDelay(
                through: pulse.power.deadline, candidate: stream.power.deadline, now: continuous,
                proofRemaining: stream.evidence.expiresAt - awake)
        else { return nil }
        guard delay <= 0 else { return delay }
        let remaining = min(pulse.power.deadline - continuous, stream.evidence.expiresAt - awake)
        guard live(stream, awake: awake, continuous: continuous) else { return nil }
        self.pulse?.power = stream.power
        if didUpdate?(stream.contract, nil) == true, stream.power.deadline > pulse.power.deadline {
            diagnostics.minHeadroom = min(diagnostics.minHeadroom, remaining)
        }
        return nil
    }

    /// File changes revoke the installation independently. A tick witnesses
    /// this actor's progress without putting a filesystem read on its path.
    package func checkIn(_ lease: EngineLease, installed: Bool) {
        guard let current = stream, current.contract.isSameSession(as: lease), !replacingStream else { return }
        guard installed else { return invalidate("local-identity") }
        let start = ProcessInfo.processInfo.systemUptime
        guard live(current, awake: start, continuous: ContinuousTime.now()) else { return }
        diagnostics.maxTimerDelay = max(diagnostics.maxTimerDelay, start - current.evidence.nextInspection)
        let id = current.id
        // Only the actor submits. If the previous one-way message is still
        // in flight, rely on the peer's own timer instead of queuing ticks.
        if sendingProgress.wait(timeout: .now()) == .success {
            DispatchQueue.global(qos: .userInitiated).async(group: sendingProgress) { [peer = current.peer] in
                // fault-point: engine.progress
                peer.progress(id, engine: start, client: lease.clientPulse)
            }
        }
        // fault-point: engine.verified
        accept(.engine, started: start)
    }

    fileprivate func receive(
        _ id: String, started: TimeInterval?, completed: TimeInterval, received: TimeInterval,
        power: PowerWindow, revoked: String?
    ) {
        guard let current = stream, current.id == id else { return }
        if let revoked {
            guard let reason = StopReason(rawValue: revoked) else { return invalidate("invalid-veto") }
            return stop(current, reason: reason)
        }
        guard !replacingStream, current.published < completed, completed <= received else { return }
        let elapsed = ContinuousTime.now()
        guard power.deadline <= elapsed + Configuration.powerObservationTimeout
        else { return invalidate("invalid-power") }
        guard live(current, awake: ProcessInfo.processInfo.systemUptime, continuous: elapsed, incoming: power)
        else { return }
        if let started {
            guard started > current.evidence.recovery, started <= completed else { return }
            // fault-point: engine.evidence
            diagnostics.maxRecoveryGap = max(diagnostics.maxRecoveryGap, started - current.evidence.recovery)
            diagnostics.maxRecoveryCheck = max(diagnostics.maxRecoveryCheck, completed - started)
        }
        stream?.published = completed
        stream?.power = power
        if pulse?.power.deadline == power.deadline { pulse?.power = power }
        diagnostics.maxDelivery = max(diagnostics.maxDelivery, received - completed)
        diagnostics.maxQueueDelay = max(diagnostics.maxQueueDelay, ProcessInfo.processInfo.systemUptime - received)
        if let started { accept(.recovery, started: started) }
        scheduleInspection?()
    }

    private func stop(_ current: Stream, reason: StopReason) {
        pulse?.revocation = SessionRevocation(generation: current.contract.generation, reason: reason)
        stream = nil
        _ = didUpdate?(current.contract, ContinuousTime.now())
    }

    /// A newly delivered window may constrain the current grant, never revive it.
    private func live(
        _ current: Stream, awake: TimeInterval, continuous: TimeInterval, incoming: PowerWindow? = nil
    ) -> Bool {
        guard let pulse else { return false }
        let previous = pulse.power.limited(by: current.power)
        let limit = incoming.map { previous.limited(by: $0) } ?? previous
        guard
            let reason = limit.expiration(
                verification: current.evidence.expiresAt, awake: awake, continuous: continuous,
                observation: observationDeadline())
        else { return true }
        stop(current, reason: reason)
        return false
    }

    private func accept(_ source: SafetyEvidence.Source, started: TimeInterval) {
        guard var current = stream, var proof = pulse, isConnected else { return }
        let previous = current.evidence.confirmed
        let now = ProcessInfo.processInfo.systemUptime
        let continuous = ContinuousTime.now()
        let margin = min(current.evidence.expiresAt - now, proof.power.deadline - continuous)
        guard live(current, awake: now, continuous: continuous) else { return }
        guard current.evidence.record(source, started: started, now: now) else { return }
        stream = current
        let confirmed = current.evidence.confirmed
        guard confirmed > previous else { return }
        proof.uptime = confirmed
        proof.power = current.power
        pulse = proof
        // The guardian independently rejects late frames against its own prior deadline.
        let issued = continuous - (now - confirmed)
        guard didUpdate?(current.contract, issued) == true else { return }
        diagnostics.count &+= 1
        // fault-point: engine.advanced
        diagnostics.maxProofGap = max(diagnostics.maxProofGap, confirmed - previous)
        diagnostics.minHeadroom = min(diagnostics.minHeadroom, margin)
        diagnostics.maxProcessing = max(diagnostics.maxProcessing, ProcessInfo.processInfo.systemUptime - now)
        if margin < 1 || now - confirmed >= Configuration.slowOperation {
            logger.notice(
                "Safety evidence local=\(current.evidence.engine, privacy: .public) recovery=\(current.evidence.recovery, privacy: .public) accepted=\(now, privacy: .public) headroom=\(margin, privacy: .public)"
            )
        }
    }

    func arm(_ admission: RecoveryAdmission, reply: @escaping EngineController.AuthorizationReply) {
        let failure = ServiceError("保护服务未确认本次操作。")
        // Both peers charge encoding and delivery to the same authorization.
        let now = ContinuousTime.now()
        let sentAt = ProcessInfo.processInfo.systemUptime
        guard admission.deadline.isOpen(at: now), let payload = try? JSONEncoder().encode(admission) else {
            reply(.failure(failure))
            return
        }
        cancelArm()
        let id = UUID()
        let editing = admission.editID != nil
        let streamID: String
        if editing {
            guard let stream, stream.contract.isSameSession(as: admission.lease) else {
                return reply(.failure(failure))
            }
            streamID = stream.id
        } else {
            streamID = id.uuidString
        }
        // fault-point: engine.armed
        let due = min(admission.deadline.expiresAt, now + Configuration.recoveryRequestTimeout)
        let reject: @ServiceActor @Sendable (String, Error) -> Void = { [weak self] cause, error in
            guard let self, self.pendingArm?.id == id else { return }
            self.logger.error("Admission failed request=\(now, privacy: .public) cause=\(cause, privacy: .public)")
            self.finishArm(id, with: .failure(error))
        }
        let timeout = DispatchWorkItem { ServiceActor.assumeIsolated { reject("timeout", AdmissionUnavailable()) } }
        pendingArm = Arm(
            id: id, generation: admission.lease.generation, editing: editing, timeout: timeout, reply: reply)
        requestCount &+= 1
        queue.asyncAfter(deadline: .now() + max(0, due - ContinuousTime.now()), execute: timeout)
        let sent = withConnection { connection in
            guard
                let proxy = connection.remoteObjectProxyWithErrorHandler({ @Sendable [weak self] _ in
                    ServiceActor.enqueue {
                        guard let self else { return }
                        if self.stream?.id == id.uuidString { return self.invalidate("progress") }
                        reject("transport", failure)
                    }
                }) as? RecoveryHealthProtocol
            else {
                return false
            }
            proxy.admit(payload, stream: streamID, requestedAt: now) {
                [weak self] outcome, instanceID, powerDeadline, powerPending in
                ServiceActor.enqueue {
                    guard let self, self.pendingArm?.id == id else { return }
                    let elapsed = ContinuousTime.now()
                    guard self.isConnected, self.pulse?.instanceID == instanceID, outcome != .rejected else {
                        return reject("refused", failure)
                    }
                    guard outcome != .unavailable, elapsed < due else {
                        return reject("unavailable", AdmissionUnavailable())
                    }
                    guard elapsed < powerDeadline, powerDeadline <= now + Configuration.powerObservationTimeout else {
                        return reject("invalid-reply", failure)
                    }
                    // A delayed reply must not replace newer evidence or
                    // create authorization on a replaced Recovery instance.
                    guard let previous = self.pulse, previous.desktopAllowsControl,
                        previous.revocation?.generation != admission.lease.generation,
                        LeaseRules.recoveryAlive(
                            previous, bootID: admission.lease.bootID, now: ProcessInfo.processInfo.systemUptime,
                            continuousNow: elapsed)
                    else {
                        return reject("prior-proof", failure)
                    }
                    if editing {
                        guard self.stream?.id == streamID else { return reject("stream", failure) }
                        // Approval is not proof of progress. Keep both clocks,
                        // the stream and the original verification schedule.
                        return self.finishArm(id, with: .success(outcome == .allowed))
                    }
                    if self.stream?.contract.generation != admission.lease.generation {
                        self.diagnostics = RenewalDiagnostics()
                    }
                    self.stream = Stream(
                        id: id.uuidString, contract: admission.lease, peer: proxy,
                        evidence: SafetyEvidence(armedAt: sentAt), published: sentAt,
                        power: PowerWindow(deadline: powerDeadline, pending: powerPending))
                    self.pulse = RecoveryPulse(
                        bootID: admission.lease.bootID, uptime: sentAt, desktopAllowsControl: true,
                        revocation: previous.revocation, instanceID: instanceID, powerDeadline: powerDeadline,
                        powerPending: powerPending)
                    self.finishArm(id, with: .success(outcome == .allowed))
                }
            }
            return true
        }
        if !sent { reject("disconnected", failure) }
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
        stream = nil
    }

    func revoke(_ generation: String, reason: StopReason) {
        if pendingArm?.generation == generation { cancelArm() }
        if stream?.contract.generation == generation { stream = nil }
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

    private func withConnection(
        creating: Bool = true, _ operation: (NSXPCConnection) -> Bool
    ) -> Bool {
        if transport == nil, creating {
            let connection = makeConnection()
            connection.remoteObjectInterface = NSXPCInterface(with: RecoveryHealthProtocol.self)
            connection.exportedInterface = NSXPCInterface(with: RecoveryEventsProtocol.self)
            connection.exportedObject = EvidenceReceiver(self)
            let link = Transport(connection)
            transport = link
            connection.invalidationHandler = { @Sendable [weak self, lifetime = link.lifetime] in
                guard lifetime.connected.exchange(false, ordering: .acquiringAndReleasing) else { return }
                ServiceActor.enqueue { [weak self] in
                    guard let self, self.transport?.lifetime === lifetime else { return }
                    self.invalidate("interrupted")
                }
            }
            connection.interruptionHandler = connection.invalidationHandler
            connection.activate()
        }
        guard let transport, isConnected else { return false }
        return operation(transport.connection)
    }

    private func finish(_ success: Bool) {
        timeout.schedule(at: nil)
        readiness = nil
        let callbacks = completions
        completions.removeAll()
        for callback in callbacks { callback(success) }
    }

    private func invalidate(_ cause: String) {
        let now = ProcessInfo.processInfo.systemUptime
        let age = pulse.map { now - $0.uptime } ?? -1
        let local = stream.map { now - $0.evidence.engine } ?? -1
        let remote = stream.map { now - $0.evidence.recovery } ?? -1
        logger.error(
            "Health invalidated cause=\(cause, privacy: .public) proofAge=\(age, privacy: .public) localAge=\(local, privacy: .public) recoveryAge=\(remote, privacy: .public)"
        )
        // A proof belongs to exactly one authenticated transport.
        pulse = nil
        transport = nil
        stream = nil
        if let arm = pendingArm {
            finishArm(arm.id, with: .failure(ServiceError("保护服务连接已结束。")))
        }
        finish(false)
        _ = didUpdate?(nil, ContinuousTime.now())
    }
}
