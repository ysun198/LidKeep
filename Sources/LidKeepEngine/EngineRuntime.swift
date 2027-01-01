import Foundation
import LidKeepCore
import LidKeepSystem
import OSLog

@ServiceActor
final class EngineRuntime {
    let store: RootStore
    let power: PowerSnapshotCache
    private let health: RecoveryHealthClient
    nonisolated var sleepGate: PowerChangeObserver.SleepGate { power.sleepGate }
    lazy var controller = EngineController(
        store: store, power: power, bootID: bootID, health: health,
        clientIsCurrent: { [weak self] session, uid in self?.isCurrentClient(session, uid: uid) == true },
        clientIsAttached: { [weak self] session, _ in self?.isAttached(session) == true })
    private let bootID: String
    private let heartbeats = ServiceReadLane("owner-read", limit: 2)
    private let observations = ServiceReadLane("status-read", limit: 8)
    weak var listener: VerifiedListener?
    var installation: InstallationObserver?
    private let instance = UUID().uuidString
    private let encoder = JSONEncoder()
    // fault-point: engine.opening-state
    private var published: EngineSnapshot?
    private var revision: UInt64 = 0
    private let logger = Logger(subsystem: Configuration.appID, category: "monitoring")
    private lazy var scheduler = ActivityScheduler(
        sample: { [weak self] in self?.synchronizePower() },
        check: { [weak self] in self?.checkDeadline() })

    init(store: RootStore, team: String) throws {
        self.store = store
        power = PowerSnapshotCache(store: store)
        health = try RecoveryHealthClient(team: team, power: power)
        bootID = try SystemIdentity.bootID()
        controller.lockOnClose = { [weak self] owner in self?.listener?.requiresLock(owner) == true }
        try controller.start()
        power.onExpiration = { [weak self] in self?.checkDeadline() }
        power.onObservation = { [weak self] event in
            do { _ = try self?.consume(event) } catch {
                self?.logger.error("Power event: \(error.localizedDescription, privacy: .public)")
            }
        }
        controller.didChangeDeadline = { [weak self] in self?.reschedule() }
        controller.didFinishPreparation = { [weak self] outcome in
            // Publish the transaction's own snapshot instead of locking and reading it again.
            _ = try? self?.response(to: outcome)
        }
        health.scheduleInspection = { [weak self] in self?.reschedule() }
        health.didUpdate = { [weak self] verified, sent in
            guard let self else { return false }
            guard let active = self.controller.activeLease else {
                self.reschedule()
                return false
            }
            let stop = self.health.pulse?.revocation
            if verified == nil || stop?.generation == active.generation {
                self.stop(stop?.reason ?? .recoveryLost)
                return false
            }
            guard let verified, verified.isSameSession(as: active) else { return false }
            do {
                let renewing = self.controller.renewableLease != nil
                guard let sent else {
                    try self.controller.refreshPowerLimit()
                    return renewing
                }
                if try self.controller.advanceLiveness(
                    now: ProcessInfo.processInfo.systemUptime, consoleUID: verified.ownerUID, request: sent)
                {
                    self.changed()
                    return false
                }
                return renewing
            } catch {
                self.logger.error("Health reconciliation: \(error.localizedDescription, privacy: .public)")
                self.changed()
                return false
            }
        }
    }

    func isCurrentClient(_ session: String, uid: UInt32) -> Bool {
        uid == SystemIdentity.consoleUID()
            && listener?.isConnected(session) == true
            && installation?.matchesInstallation == true
    }

    func isAttached(_ session: String) -> Bool {
        listener?.isConnected(session) == true && installation?.isValid == true
    }

    /// Heartbeats and CLI readers cannot queue in front of identity checks.
    /// A slow read has no authority of its own. Recheck the request and
    /// activation, and route any discrepancy through the locked state machine.
    func observe(
        _ request: EngineRequest, session: String, uid: UInt32, received: TimeInterval,
        reply: @escaping @Sendable (Data?, String?) -> Void
    ) -> Bool {
        let heartbeat = request.command == .heartbeat
        guard heartbeat || request.command == .status,
            let read = controller.beginActiveRead(now: received), let installation
        else { return false }
        guard request.isOpen(at: ContinuousTime.now()), isAttached(session) else {
            reply(nil, "操作未完成，请稍后重试。")
            return true
        }
        let current: @ServiceActor @Sendable () -> Bool = { [weak self] in
            guard let self, self.isAttached(session), self.sleepGate.admits(issuedAt: request.issuedAt),
                request.isOpen(at: ContinuousTime.now())
            else {
                reply(nil, "操作未完成，请稍后重试。")
                return false
            }
            return true
        }
        let submitted: Bool
        if heartbeat {
            let inspect: @Sendable () -> (Bool, Bool?, Bool) = { [store] in
                let applied = SystemPower().readSleepDisabled()
                return (
                    read.matches(store), applied, SystemIdentity.consoleUID() == uid
                )
            }
            submitted = heartbeats.submit(inspect) { [weak self] matches, applied, authorized in
                guard current(), let self else { return }
                guard authorized else { return reply(nil, "当前用户会话已改变。") }
                defer { self.reschedule() }
                do {
                    self.power.observedControl()
                    var sample = self.power.cached
                    sample.sleepDisabled = applied
                    let now = ProcessInfo.processInfo.systemUptime
                    if matches,
                        let value = try self.controller.finishActiveRead(
                            read, heartbeatFrom: session, consoleUID: uid, sample: sample,
                            lastStop: self.published?.lastStop,
                            now: now)
                    {
                        reply(try self.record(value, consoleUID: uid), nil)
                    } else if self.controller.isCurrent(read) {
                        // A real discrepancy requires one authoritative transaction.
                        self.synchronizePower()
                        let value = try self.controller.reconciledStatus(now: now, consoleUID: uid)
                        reply(try self.record(value, consoleUID: uid), nil)
                    } else {
                        reply(nil, "运行状态已改变，请重试。")
                    }
                } catch { reply(nil, error.localizedDescription) }
            }
        } else {
            let inspect: @Sendable () -> (PowerObservation, Bool) = { [read = power.prepareRead()] in
                (read(), installation.matchesInstallation)
            }
            submitted = observations.submit(inspect) { [weak self] event, installed in
                guard current(), let self else { return }
                guard installed, event.consoleUID == uid else { return reply(nil, "当前用户会话已改变。") }
                do {
                    self.power.observedControl()
                    var data: Data?
                    try self.power.accept(event) { data = try self.consume($0) }
                    if let data { return reply(data, nil) }
                    guard let newer = self.power.newerObservation(than: event.started), newer.consoleUID == uid,
                        let value = try self.controller.supersedingStatus(
                            for: read, observation: newer, lastStop: self.published?.lastStop,
                            now: ProcessInfo.processInfo.systemUptime)
                    else { return reply(nil, "运行状态已改变，请重试。") }
                    reply(try self.record(value, consoleUID: uid), nil)
                } catch { reply(nil, error.localizedDescription) }
            }
        }
        if !submitted { reply(nil, "当前状态查询繁忙，请稍后重试。") }
        return true
    }

    private func consume(_ event: PowerObservation) throws -> Data? {
        defer { reschedule() }
        guard
            let value = try controller.observePower(
                event, now: ProcessInfo.processInfo.systemUptime, lastStop: published?.lastStop)
        else { return nil }
        return try record(value, consoleUID: event.consoleUID ?? SystemIdentity.consoleUID())
    }

    func synchronizePower(_ change: PowerChangeObserver.Change? = nil) {
        guard controller.hasWork else { return }
        power.requestUpdate(change)
        if let closed = change?.closedAt { requireLock(closedAt: closed) }
        // fault-point: engine.opening-handled
    }

    func disableLock(for owner: String) {
        do {
            try controller.disableLock(for: owner, at: ContinuousTime.now())
            reschedule()
        } catch { changed() }
    }

    /// The owner alone can answer. Loss of the reply leaves the shorter
    /// deadline in both the control loop and the independent guardian.
    private func requireLock(closedAt: TimeInterval) {
        guard let active = controller.activeLease, controller.lockOnClose(active.sessionID) else { return }
        do {
            if let challenge = try controller.requireLock(closedAt: closedAt) {
                reschedule()
                requestConfirmation(challenge)
            } else if controller.activeLease == nil {
                changed()
            } else {
                reschedule()
            }
        } catch { changed() }
    }

    private func requestConfirmation(_ challenge: EngineController.LockChallenge) {
        guard let owner = controller.activeLease?.sessionID else { return }
        listener?.ownerEvents(owner)?.confirmLock(challenge.generation, before: challenge.deadline) {
            [weak self] locked in
            guard locked else { return }
            ServiceActor.enqueue {
                guard let self, self.isAttached(owner) else { return }
                do {
                    try self.controller.confirmLock(challenge, at: ContinuousTime.now())
                    self.reschedule()
                } catch { self.changed() }
            }
        }
    }

    func resetForPowerTransition() {
        stop(.systemSleep)
    }

    private func stop(_ reason: StopReason, lockTimeout: TimeInterval = 2) {
        guard controller.hasWork else { return }
        do {
            let value = try controller.stop(
                now: ProcessInfo.processInfo.systemUptime, reason: reason, lockTimeout: lockTimeout)
            _ = try response(to: .success(value))
        } catch {
            if !(error is SleepRestoration.Pending) {
                logger.error("Restoration: \(error.localizedDescription, privacy: .public)")
            }
            changed()
        }
    }

    func retire() {
        do { try controller.retire() } catch {
            logger.error(
                "Installation changed; restoration remains pending: \(error.localizedDescription, privacy: .public)")
        }
        changed()
    }

    /// Preflight is an observation, never authority to commit. Bind an edit
    /// to the contract and activation that were visible before the read.
    enum Preflight {
        case ready
        case edit(PowerObservation)

        var observation: PowerObservation? {
            if case .edit(let event) = self { return event }
            return nil
        }
    }

    func prepare(_ request: EngineRequest, completion: @escaping @ServiceActor @Sendable (Preflight?) -> Void) {
        switch request.command {
        case .pause, .heartbeat, .start: completion(.ready)
        case .status:
            power.preflight(on: observations) { [weak self] ready in
                guard ready != nil, let self else { return completion(nil) }
                self.prepareForStatus { completion($0 ? .ready : nil) }
            }
        case .setDuration, .updatePolicy:
            guard let installation else { return completion(nil) }
            let prior = controller.beginActiveRead(now: ProcessInfo.processInfo.systemUptime)
            let installed: @Sendable () -> Bool = { installation.matchesInstallation }
            power.preflight(verify: installed) { [weak self] event in
                guard let self, let event, prior.map(self.controller.isCurrent) != false else { return completion(nil) }
                completion(.edit(event))
            }
        }
    }

    private func prepareForStatus(_ completion: @escaping @ServiceActor (Bool) -> Void) {
        if controller.needsStatusProbe(now: ProcessInfo.processInfo.systemUptime) {
            health.checkReadiness(completion)
        } else {
            completion(true)
        }
    }

    private func checkDeadline() {
        let now = ProcessInfo.processInfo.systemUptime
        if let reason = controller.deadlineStop(now: now, continuousNow: ContinuousTime.now()) {
            let age = health.pulse.map { now - $0.uptime } ?? -1
            logger.notice(
                "Policy deadline cause=\(reason.rawValue, privacy: .public) proofAge=\(age, privacy: .public)"
            )
            stop(reason, lockTimeout: 0)
        } else if controller.activeLease == nil && controller.hasWork {
            // Opening timeout or restoration retry. Neither can activate a session.
            do { try controller.tick(now: now, consoleUID: nil) } catch {
                if !(error is SleepRestoration.Pending) {
                    logger.error("Control: \(error.localizedDescription, privacy: .public)")
                }
            }
            changed()
        } else {
            reschedule()
        }
    }

    /// No status read, publication, revision increment or lease reconciliation.
    func diagnosticSnapshot() -> EngineSnapshot? {
        guard var snapshot = published, snapshot.sessionGeneration == controller.activeLease?.generation,
            snapshot.isIdle == !controller.hasWork
        else { return nil }
        snapshot.monitoring = diagnostics()
        return snapshot
    }

    private func diagnostics() -> MonitoringDiagnostics {
        var metrics = MonitoringDiagnostics(
            instance: instance, active: controller.activeLease != nil,
            powerReads: power.readCount, ownershipWrites: store.ownershipWriteCount,
            guardianRequests: health.requestCount, revision: revision, controlReads: power.controlReadCount)

        metrics.renewals = health.diagnostics
        metrics.powerEvents = power.diagnostics
        return metrics
    }

    private func record(
        _ snapshot: EngineSnapshot, consoleUID: @autoclosure () -> UInt32? = SystemIdentity.consoleUID()
    ) throws -> Data {
        var snapshot = snapshot
        revision &+= 1
        snapshot.monitoring = diagnostics()
        // fault-point: engine.publishing
        let data = try encoder.encode(snapshot)
        if !snapshot.hasSameContent(as: published) {
            let activating =
                snapshot.runningGeneration != nil && published?.runningGeneration != snapshot.runningGeneration
            published = snapshot
            listener?.publish(data, consoleUID: consoleUID())
            if activating, let check = controller.lockChallenge { requestConfirmation(check) }
        }
        return data
    }

    /// The reply and any resulting push describe the same observation and share its revision.
    func response(to result: Result<EngineSnapshot, Error>) throws -> Data {
        switch result {
        case .success(let snapshot):
            reschedule()
            return try record(snapshot)
        case .failure(let error):
            // A refused command must not immediately retry a contended
            // journal just to publish the unchanged active session.
            if controller.renewableLease == nil { changed() } else { reschedule() }
            throw error
        }
    }

    func reschedule() {
        let anchor = DispatchTime.now()
        let now = ProcessInfo.processInfo.systemUptime
        let continuous = ContinuousTime.now()
        let active = controller.renewableLease
        var inspection = active == nil ? nil : health.nextCheckDelay(now: now)
        if let active, let due = inspection, due <= 0,
            (controller.nextCheckDelay(now: now, continuousNow: continuous) ?? .infinity) > 0
        {
            health.checkIn(active, installed: installation?.isValid == true)
            inspection = health.nextCheckDelay(now: now)
        }
        let refresh = health.reconcilePower(awake: now, continuous: continuous)
        var stop = controller.nextCheckDelay(now: now, continuousNow: continuous)
        if let inspection { stop = min(stop ?? .infinity, inspection) }
        scheduler.update(
            active: controller.activeLease != nil, checkAfter: stop, refreshAfter: refresh, measuredFrom: anchor)
        if !controller.hasWork { health.quiesce() }
    }

    func changed() {
        reschedule()
        if let snapshot = try? controller.status(now: ProcessInfo.processInfo.systemUptime) {
            _ = try? record(snapshot)
        }
    }
}
