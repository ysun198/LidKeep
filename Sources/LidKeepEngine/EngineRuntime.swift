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
    private let identity = ServiceReadLane("engine-identity")
    private let heartbeats = ServiceReadLane("owner-read", limit: 2)
    private let observations = ServiceReadLane("status-read", limit: 8)
    private struct Observation: Sendable {
        let matches: Bool
        let sample: PowerSample?
        let sampledAt: TimeInterval
        let applied: Bool?
        let current: Bool
    }

    private let pressure = DispatchSource.makeMemoryPressureSource(
        eventMask: [.normal, .warning, .critical], queue: ServiceActor.queue)
    weak var listener: VerifiedListener?
    var installation: InstallationObserver?
    private let instance = UUID().uuidString
    private let encoder = JSONEncoder()
    private var published: EngineSnapshot?
    private var revision: UInt64 = 0
    private var observedRecoveryInstanceID: String?
    private let logger = Logger(subsystem: Configuration.appID, category: "monitoring")
    private lazy var scheduler = ActivityScheduler(
        sample: { [weak self] in self?.synchronizePower() },
        check: { [weak self] in self?.checkDeadline() })

    init(store: RootStore, team: String) throws {
        self.store = store
        power = PowerSnapshotCache()
        health = try RecoveryHealthClient(team: team)
        bootID = try SystemIdentity.bootID()
        try controller.start()
        pressure.setEventHandler { [weak self] in
            ServiceActor.assumeIsolated {
                guard let self else { return }
                self.health.memoryPressureChanged(self.pressure.data)
                if self.controller.hasWork { self.reschedule() }
            }
        }
        pressure.activate()
        controller.didFinishPreparation = { [weak self] in self?.changed() }
        health.didUpdate = { [weak self] verified in
            guard let self else { return }
            if self.observedRecoveryInstanceID != self.health.pulse?.instanceID {
                self.observedRecoveryInstanceID = self.health.pulse?.instanceID
                if self.observedRecoveryInstanceID != nil { self.power.refresh() }
            }
            guard let active = self.controller.activeLease else {
                self.reschedule()
                return
            }
            // Only the exact authenticated reply carries the independently
            // checked owner. A transport loss needs full reconciliation.
            guard let verified, verified.authorizes(active) else {
                self.reconcilePolicy()
                return
            }
            do {
                if try self.controller.advanceLiveness(
                    now: ProcessInfo.processInfo.systemUptime, consoleUID: verified.ownerUID)
                {
                    self.changed()
                } else {
                    self.reschedule()
                }
            } catch {
                self.logger.error("Health reconciliation: \(error.localizedDescription, privacy: .public)")
                self.changed()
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
        let lane = heartbeat ? heartbeats : observations
        let submitted = lane.submit(
            { [store] in
                let matches = read.matches(store)
                let source = SystemPower()
                let sampledAt = ContinuousTime.now()
                let sample = heartbeat ? nil : source.sample()
                let applied = heartbeat ? source.readSleepDisabled() : sample?.sleepDisabled
                let current = installation.matchesInstallation && SystemIdentity.consoleUID() == uid
                return Observation(
                    matches: matches, sample: sample, sampledAt: sampledAt, applied: applied, current: current)
            },
            complete: { [weak self] result in
                guard let self, result.current, self.isAttached(session),
                    self.sleepGate.admits(issuedAt: request.issuedAt), request.isOpen(at: ContinuousTime.now())
                else {
                    reply(nil, "操作未完成，请稍后重试。")
                    return
                }
                do {
                    self.power.observedControl()
                    if let full = result.sample { self.power.accept(full, sampledAt: result.sampledAt) }
                    var sample = self.power.cached
                    if heartbeat { sample.sleepDisabled = result.applied }
                    let now = ProcessInfo.processInfo.systemUptime
                    if result.matches,
                        let snapshot = try self.controller.finishActiveRead(
                            read, heartbeatFrom: heartbeat ? session : nil, consoleUID: uid, sample: sample,
                            lastStop: self.published?.lastStop, now: now)
                    {
                        reply(try self.response(to: .success(snapshot)), nil)
                    } else {
                        // A replaced session must never inherit the old heartbeat.
                        if heartbeat { self.power.refresh() }
                        try self.controller.tick(now: now, consoleUID: SystemIdentity.consoleUID())
                        reply(try self.response(to: .success(self.controller.status(now: now))), nil)
                    }
                } catch {
                    self.reschedule()
                    reply(nil, error.localizedDescription)
                }
            })
        if !submitted { reply(nil, "当前状态查询繁忙，请稍后重试。") }
        return true
    }

    func synchronizePower() {
        installation?.check()
        guard controller.hasWork else { return }
        power.refresh()
        reconcilePolicy()
    }

    func resetForPowerTransition() {
        guard controller.hasWork else { return }
        power.refresh()
        do {
            _ = try controller.pause(sessionID: nil, now: ProcessInfo.processInfo.systemUptime, reason: .systemSleep)
        } catch { logger.error("Power transition cleanup: \(error.localizedDescription, privacy: .public)") }
        changed()
    }

    func retire() {
        do { try controller.retire() } catch {
            logger.error(
                "Installation changed; restoration remains pending: \(error.localizedDescription, privacy: .public)")
        }
        changed()
    }

    private func reconcilePolicy() {
        do {
            try controller.tick(now: ProcessInfo.processInfo.systemUptime, consoleUID: SystemIdentity.consoleUID())
        } catch { logger.error("Control: \(error.localizedDescription, privacy: .public)") }
        changed()
    }

    func prepareForStatus(_ completion: @escaping @ServiceActor (Bool) -> Void) {
        if controller.needsStatusProbe(now: ProcessInfo.processInfo.systemUptime) {
            health.checkReadiness(completion)
        } else {
            completion(true)
        }
    }

    private func checkDeadline() {
        let now = ProcessInfo.processInfo.systemUptime
        guard controller.activeLease != nil else {
            reconcilePolicy()
            return
        }
        if let delay = controller.nextCheckDelay(now: now, continuousNow: ContinuousTime.now()), delay <= 0 {
            let age = health.pulse.map { now - $0.uptime } ?? -1
            logger.notice(
                "Policy deadline overdue=\(-delay, privacy: .public) verifyingIdentity=\(self.identity.busy) proofAge=\(age, privacy: .public) pressure=\(self.health.diagnostics.pressure, privacy: .public)"
            )
            reconcilePolicy()
            return
        }
        guard let expected = controller.renewableLease, let installation, !identity.busy,
            let delay = health.nextPollDelay(now: now), delay <= 0
        else {
            reschedule()
            return
        }
        let proof = health.pulse?.uptime
        _ = identity.submit(
            {
                installation.matchesInstallation ? SystemIdentity.consoleUID() : nil
            },
            complete: { [weak self] uid in
                guard let self else { return }
                guard let current = self.controller.renewableLease, expected.authorizes(current),
                    self.health.pulse?.uptime == proof
                else {
                    self.reschedule()
                    return
                }
                do {
                    if try self.controller.advanceLiveness(now: ProcessInfo.processInfo.systemUptime, consoleUID: uid) {
                        self.changed()
                        return
                    }
                    if let lease = self.controller.renewableLease { self.health.renew(lease) }
                    self.reschedule()
                } catch {
                    self.logger.error("Liveness: \(error.localizedDescription, privacy: .public)")
                    self.changed()
                }
            })
        // The independent hard deadline stays armed even if the read never returns.
        reschedule()
    }

    private func record(_ snapshot: EngineSnapshot) throws -> Data {
        var snapshot = snapshot
        revision &+= 1
        snapshot.monitoring = MonitoringDiagnostics(
            instance: instance, active: controller.activeLease != nil,
            powerReads: power.readCount, ownershipWrites: store.ownershipWriteCount,
            guardianRequests: health.requestCount, revision: revision, controlReads: power.controlReadCount)

        snapshot.monitoring?.renewals = health.diagnostics
        let data = try encoder.encode(snapshot)
        if !snapshot.hasSameContent(as: published) {
            published = snapshot
            listener?.publish(data)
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
            changed()
            throw error
        }
    }

    func reschedule() {
        let anchor = DispatchTime.now()
        let now = ProcessInfo.processInfo.systemUptime
        let active = controller.activeLease != nil
        let delays = [
            controller.nextCheckDelay(now: now, continuousNow: ContinuousTime.now()),
            controller.renewableLease != nil && !identity.busy ? health.nextPollDelay(now: now) : nil,
        ].compactMap { $0 }
        scheduler.update(active: active, checkAfter: delays.min(), measuredFrom: anchor)
        if !controller.hasWork { health.quiesce() }
    }

    func changed() {
        reschedule()
        if let snapshot = try? controller.status(now: ProcessInfo.processInfo.systemUptime) {
            _ = try? record(snapshot)
        }
    }

    deinit { pressure.cancel() }
}
