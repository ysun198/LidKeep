import Foundation
import LidKeepCore
import OSLog
import Synchronization

/// Confined to the engine's work queue. Liveness travels over signed XPC.
/// One health probe and, during preparation, one bounded authorization request.
@ServiceActor
public final class RecoveryHealthClient {
    private let queue = ServiceActor.queue
    private let makeConnection: @Sendable () -> NSXPCConnection
    private let logger = Logger(subsystem: Configuration.appID, category: "recovery-health")
    private struct Transport {
        var connection: NSXPCConnection?
        var lifetime: ConnectionLifetime?
    }
    private final class ConnectionLifetime: Sendable {
        let connected = Atomic(true)
    }
    private let transport = Mutex(Transport())
    private struct Probe: Sendable {
        let id = UUID()
        let issuedAt = ContinuousTime.now()
        let sentAt = ProcessInfo.processInfo.systemUptime
        let renewal: RecoveryRenewal?
        let expedited: Bool

        var gap: TimeInterval {
            renewal.map { sentAt - $0.previousUptime } ?? 0
        }

        var lateness: TimeInterval { max(0, gap - LeaseRules.probeInterval(expedited: expedited)) }

        var remaining: TimeInterval {
            if let renewal { return renewal.expiresAt - ProcessInfo.processInfo.systemUptime }
            return issuedAt + Configuration.recoveryRequestTimeout - ContinuousTime.now()
        }
    }
    private var pending: Probe?
    private lazy var probeTimeout = ServiceDeadline { [weak self] in self?.checkTimeout() }
    private let encoder = JSONEncoder()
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
    package var didUpdate: (@ServiceActor (EngineLease?) -> Void)?
    public private(set) var pulse: RecoveryPulse?
    public private(set) var requestCount: UInt64 = 0
    package private(set) var diagnostics = RenewalDiagnostics()
    private var cadence = RenewalCadence()
    private var expedited: Bool { pulse.map { cadence.expedited(at: $0.uptime) } ?? false }

    package func memoryPressureChanged(_ event: DispatchSource.MemoryPressureEvent) {
        guard diagnostics.pressure != event.rawValue else { return }
        diagnostics.pressure = event.rawValue
        cadence.memoryConstrained = !event.intersection([.warning, .critical]).isEmpty
        logger.notice(
            "Memory pressure mask=\(event.rawValue, privacy: .public) pending=\(self.pending != nil) renewals=\(self.diagnostics.count, privacy: .public)"
        )
    }
    public var isConnected: Bool { transport.withLock { $0.lifetime?.connected.load(ordering: .acquiring) == true } }

    public convenience init(team: String) throws {
        let requirement = try SystemIdentity.requirement(identifier: Configuration.recoveryID, team: team)
        self.init {
            let connection = NSXPCConnection(machServiceName: Configuration.recoveryID, options: .privileged)
            connection.setCodeSigningRequirement(requirement)
            return connection
        }
    }

    // Tests use an anonymous listener. The public entry point always pins the signed worker.
    init(makeConnection: @escaping @Sendable () -> NSXPCConnection) {
        self.makeConnection = makeConnection
    }

    package func checkReadiness(_ completion: @escaping @ServiceActor (Bool) -> Void) {
        completions.append(completion)
        poll(nil)
    }

    package func renew(_ lease: EngineLease) {
        guard pending == nil else { return }
        guard isConnected, let renewal = RecoveryRenewal(lease: lease, proof: pulse) else {
            invalidate("missing-proof")
            return
        }
        poll(renewal)
    }

    /// A new start needs a fresh no-lease barrier after prior revocations.
    /// A request already in flight may predate the pause, so do not coalesce it.
    func prepareForStart(
        while isCurrent: @escaping @ServiceActor () -> Bool,
        _ completion: @escaping @ServiceActor (Bool) -> Void
    ) {
        if pending != nil {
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
        guard pending == nil else { return nil }
        return LeaseRules.nextRecoveryProbeDelay(
            pulse: pulse, lastAttempt: lastAttempt, now: now, expedited: expedited)
    }

    private func poll(_ renewal: RecoveryRenewal?) {
        guard pending == nil else { return }
        let payload: Data?
        do { payload = try renewal.map(encoder.encode) } catch {
            invalidate("encoding")
            return
        }
        let probe = Probe(renewal: renewal, expedited: renewal != nil && expedited)
        if let renewal, !renewal.isOpen(at: probe.sentAt, instanceID: renewal.instanceID) {
            invalidate("expired-before-send")
            return
        }
        lastAttempt = probe.sentAt
        pending = probe
        requestCount &+= 1
        probeTimeout.schedule(at: .now() + max(0, min(Configuration.recoveryRequestTimeout, probe.remaining)))
        let revoked = revokedSession
        let sent = withConnection(creating: renewal == nil) { connection in
            guard
                let proxy = connection.remoteObjectProxyWithErrorHandler({ @Sendable [weak self] _ in
                    ServiceActor.enqueue { [weak self] in if self?.pending?.id == probe.id { self?.invalidate("rpc") } }
                }) as? RecoveryHealthProtocol
            else { return false }
            proxy.probe(
                lease: payload,
                requestedAt: probe.issuedAt, revokedGeneration: revoked?.generation,
                revokedReason: revoked?.reason.rawValue
            ) { [weak self] bootID, generation, reason, instanceID, allowed in
                let received = ContinuousTime.now()
                ServiceActor.enqueue { [weak self] in
                    self?.receive(
                        probe, received: received, bootID: bootID, instanceID: instanceID,
                        generation: generation, reason: reason, allowed: allowed)
                }
            }
            return true
        }
        if !sent { invalidate("transport") }
    }

    /// The two-second timer is diagnostic only for a live renewal. Leave the
    /// same RPC in flight. Neither waiting nor reading status extends a proof.
    private func checkTimeout() {
        guard let pending else { return }
        let remaining = pending.remaining
        if remaining > 0 {
            probeTimeout.schedule(at: .now() + remaining)
            if pending.renewal != nil {
                logger.notice("Renewal pending, remaining seconds: \(remaining, privacy: .public)")
            }
            return
        }
        rejectExpired(pending)
    }

    private func rejectExpired(_ probe: Probe) {
        let age = ContinuousTime.now() - probe.issuedAt
        logger.error("Health deadline reached, renewal: \(probe.renewal != nil), age seconds: \(age, privacy: .public)")
        invalidate("expired")
    }

    private func clearProbe() {
        probeTimeout.schedule(at: nil)
        pending = nil
    }

    private func receive(
        _ probe: Probe, received: TimeInterval, bootID: String, instanceID: String,
        generation: String?, reason: String?, allowed: Bool
    ) {
        guard pending?.id == probe.id else { return }
        let dequeued = ContinuousTime.now()
        let revocation: SessionRevocation?
        do {
            revocation = try SessionRevocation.decode(generation: generation, reason: reason)
        } catch {
            invalidate("invalid-revocation")
            return
        }
        guard isConnected, !instanceID.isEmpty else {
            invalidate("disconnected")
            return
        }
        if let renewal = probe.renewal {
            guard renewal.instanceID == instanceID, pulse?.instanceID == instanceID,
                bootID == renewal.lease.bootID || (bootID.isEmpty && generation == renewal.lease.generation)
            else {
                invalidate(bootID.isEmpty ? "peer-rejected" : "peer-replaced")
                return
            }
        }
        // Compare with the *old* proof before replacing it. A queued timer,
        // a late send or the watchdog's teardown margin cannot reopen it.
        guard probe.remaining > 0 else {
            rejectExpired(probe)
            return
        }
        if !bootID.isEmpty {
            pulse = RecoveryPulse(
                bootID: bootID, uptime: probe.sentAt, desktopAllowsControl: allowed,
                revocation: revocation, instanceID: instanceID)
        } else if let revocation, var previous = pulse, previous.instanceID == instanceID {
            previous.revocation = revocation
            previous.desktopAllowsControl = allowed
            pulse = previous
        }
        clearProbe()
        // Feed latency back before either callback can schedule the next check.
        // Include the Engine identity lane and the wait on the control queue.
        let elapsed = received - probe.issuedAt
        let queued = dequeued - received
        let valid = !bootID.isEmpty && allowed && (generation == nil || generation != probe.renewal?.lease.generation)
        if valid {
            cadence.observe(
                at: ProcessInfo.processInfo.systemUptime, lateness: probe.lateness, roundTrip: elapsed + queued)
        }
        finish(!bootID.isEmpty)
        didUpdate?(probe.renewal?.lease)
        let processing = ContinuousTime.now() - dequeued
        let remaining = probe.remaining
        if probe.renewal != nil, valid {
            diagnostics.count &+= 1
            diagnostics.expeditedCount = (diagnostics.expeditedCount ?? 0) &+ (probe.expedited ? 1 : 0)
            diagnostics.maxSendLateness = max(diagnostics.maxSendLateness ?? 0, probe.lateness)
            diagnostics.maxSendGap = max(diagnostics.maxSendGap, probe.gap)
            diagnostics.maxRoundTrip = max(diagnostics.maxRoundTrip, elapsed)
            diagnostics.maxQueueDelay = max(diagnostics.maxQueueDelay, queued)
            diagnostics.maxProcessing = max(diagnostics.maxProcessing, processing)
            diagnostics.minHeadroom = min(diagnostics.minHeadroom, remaining)
        }
        if max(elapsed + queued + processing, probe.lateness) >= RenewalCadence.slow || !valid {
            logger.notice(
                "Health result sent=\(probe.issuedAt, privacy: .public) gap=\(probe.gap, privacy: .public) late=\(probe.lateness, privacy: .public) expedited=\(probe.expedited) roundTrip=\(elapsed, privacy: .public) queue=\(queued, privacy: .public) apply=\(processing, privacy: .public) headroom=\(remaining, privacy: .public) allowed=\(allowed) pressure=\(self.diagnostics.pressure, privacy: .public)"
            )
        }
    }

    func arm(_ admission: RecoveryAdmission, reply: @escaping EngineController.AuthorizationReply) {
        let failure = ServiceError("保护服务未确认接管，未开启合盖运行。")
        let now = ContinuousTime.now()
        guard admission.deadline.isOpen(at: now), let payload = try? encoder.encode(admission) else {
            reply(.failure(failure))
            return
        }
        cancelArm()
        // A new authorization supersedes the old contract's asynchronous
        // reads. Keep its original expiry armed in Engine and the watchdog.
        // Failure to arm terminates the edit and restores sleep.
        if pending?.renewal != nil { clearProbe() }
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
                    guard let previous = self.pulse, previous.instanceID == instanceID, previous.desktopAllowsControl,
                        previous.revocation?.generation != admission.lease.generation,
                        LeaseRules.recoveryAlive(
                            previous, bootID: admission.lease.bootID, now: ProcessInfo.processInfo.systemUptime)
                    else {
                        self.finishArm(id, with: .failure(failure))
                        return
                    }
                    // A slow cold start or admission is already a latency
                    // sample for the first active cycle.
                    self.cadence.observe(
                        at: ProcessInfo.processInfo.systemUptime,
                        lateness: sentAt - previous.uptime - LeaseRules.probeInterval(expedited: false),
                        roundTrip: ContinuousTime.now() - now)
                    self.pulse = RecoveryPulse(
                        bootID: admission.lease.bootID, uptime: max(sentAt, previous.uptime),
                        desktopAllowsControl: previous.desktopAllowsControl,
                        revocation: previous.revocation,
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
        clearProbe()
        lastAttempt = nil
        finish(false)
    }

    func revoke(_ generation: String, reason: StopReason) {
        if pendingArm?.generation == generation { cancelArm() }
        if pending?.renewal?.lease.generation == generation { clearProbe() }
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
                let connection = makeConnection()
                connection.remoteObjectInterface = NSXPCInterface(with: RecoveryHealthProtocol.self)
                let lifetime = ConnectionLifetime()
                connection.invalidationHandler = { @Sendable [weak self] in
                    guard lifetime.connected.exchange(false, ordering: .acquiringAndReleasing) else { return }
                    ServiceActor.enqueue { [weak self] in
                        guard let self, self.transport.withLock({ $0.lifetime === lifetime }) else { return }
                        self.invalidate("interrupted")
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

    private func invalidate(_ cause: String) {
        let now = ProcessInfo.processInfo.systemUptime
        let age = pulse.map { now - $0.uptime } ?? -1
        let issued = pending?.issuedAt ?? -1
        let remaining = pending?.remaining ?? -1
        let late = pending?.lateness ?? -1
        logger.error(
            "Health invalidated cause=\(cause, privacy: .public) sent=\(issued, privacy: .public) late=\(late, privacy: .public) proofAge=\(age, privacy: .public) headroom=\(remaining, privacy: .public) pressure=\(self.diagnostics.pressure, privacy: .public)"
        )
        // A proof belongs to exactly one authenticated transport.
        pulse = nil
        transport.withLock { state in
            state.connection?.invalidate()
            state = Transport()
        }
        clearProbe()
        if let arm = pendingArm {
            finishArm(arm.id, with: .failure(ServiceError("保护服务连接已结束。")))
        }
        finish(false)
        didUpdate?(nil)
    }

    deinit {
        transport.withLock { $0.connection?.invalidate() }
    }
}
