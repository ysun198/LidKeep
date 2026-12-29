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
    private let identity = ServiceReadPair<UInt32?, Bool>("engine-identity", "engine-installation")
    private let pressure = ServiceReadLane("pressure-hint")
    private let heartbeats = ServiceReadLane("owner-read", limit: 2)
    private let observations = ServiceReadLane("status-read", limit: 8)
    weak var listener: VerifiedListener?
    var installation: InstallationObserver?
    private let instance = UUID().uuidString
    private let encoder = JSONEncoder()
    private var published: EngineSnapshot?
    private var revision: UInt64 = 0
    private let logger = Logger(subsystem: Configuration.appID, category: "monitoring")
    private lazy var scheduler = ActivityScheduler(
        sample: { [weak self] in self?.synchronizePower() },
        check: { [weak self] in self?.checkDeadline() })

    init(store: RootStore, team: String) throws {
        self.store = store
        power = PowerSnapshotCache(store: store)
        health = try RecoveryHealthClient(team: team)
        bootID = try SystemIdentity.bootID()
        try controller.start()
        power.onObservation = { [weak self] event in
            do { _ = try self?.consume(event) } catch {
                self?.logger.error("Power event: \(error.localizedDescription, privacy: .public)")
            }
        }
        controller.didFinishPreparation = { [weak self] outcome in
            // Publish the transaction's own snapshot instead of locking and reading it again.
            _ = try? self?.response(to: outcome)
        }
        health.didUpdate = { [weak self] verified, sent in
            guard let self else { return false }
            guard let active = self.controller.activeLease else {
                self.reschedule()
                return false
            }
            // Only the exact authenticated reply carries the independently
            // checked owner. A transport loss needs full reconciliation.
            guard let verified, verified.authorizes(active) else {
                self.reconcilePolicy()
                return false
            }
            do {
                let renewing = self.controller.renewableLease != nil
                if try self.controller.advanceLiveness(
                    now: ProcessInfo.processInfo.systemUptime, consoleUID: verified.ownerUID, request: sent)
                {
                    self.changed()
                    return false
                }
                self.reschedule()
                return renewing
            } catch {
                self.logger.error("Health reconciliation: \(error.localizedDescription, privacy: .public)")
                self.changed()
                return false
            }
        }
    }

    func memoryPressureChanged(_ event: DispatchSource.MemoryPressureEvent) {
        health.memoryPressureChanged(event)
        if controller.hasWork { reschedule() }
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
                    read.matches(store), applied, installation.matchesInstallation && SystemIdentity.consoleUID() == uid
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
        installation?.requestCheck()
        guard controller.hasWork else { return }
        if let opened = change?.openedAt, sleepGate.admits(issuedAt: opened) {
            health.lidOpened(at: opened)
            reschedule()
        }
        power.requestUpdate(change)
    }

    func resetForPowerTransition() {
        guard controller.hasWork else { return }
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

    /// Admission and idle status need telemetry. They may wait for a reader,
    /// but a targeted pause and all renewals bypass both lanes. The caller
    /// revalidates the connection, sleep interval, command target and expiry.
    func prepare(_ request: EngineRequest, completion: @escaping @ServiceActor @Sendable (Bool) -> Void) {
        switch request.command {
        case .pause, .heartbeat, .start: completion(true)
        case .status:
            power.preflight(on: observations) { [weak self] ready in
                guard ready, let self else { return completion(false) }
                self.prepareForStatus(completion)
            }
        case .setDuration, .updatePolicy:
            power.preflight(completion: completion)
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
        // fault-point: engine.renewing
        health.renew(expected, at: now, timerDelay: scheduler.deliveryDelay) { request, finish in
            identity.submit(
                { SystemIdentity.consoleUID() }, { installation.matchesInstallation }, request: request,
                complete: { [weak self] uid, installed, timing in
                    finish(installed && uid == expected.ownerUID, timing)
                    // An edit may have retired the request while the lane drained.
                    self?.reschedule()
                })
        }
        // Sample only alongside a live attempt. Neither a missing callback
        // nor a blocked kernel read participates in the authorization join.
        _ = pressure.submit(Self.pressureHint) { [weak self] level in
            guard let self, let current = self.controller.renewableLease, expected.authorizes(current) else { return }
            self.health.samplePressure(level, at: now)
            self.reschedule()
        }
        // The independent hard deadline stays armed even if the read never returns.
        reschedule()
    }

    /// XNU exposes the dispatch pressure mask on supported kernels. This
    /// optional hint can only move the next probe earlier.
    private nonisolated static func pressureHint() -> UInt? {
        var level: UInt32 = 0
        var size = MemoryLayout.size(ofValue: level)
        guard sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &size, nil, 0) == 0,
            size == MemoryLayout.size(ofValue: level)
        else { return nil }
        // fault-point: pressure.sample
        return UInt(level)
    }

    private func record(
        _ snapshot: EngineSnapshot, consoleUID: @autoclosure () -> UInt32? = SystemIdentity.consoleUID()
    ) throws -> Data {
        var snapshot = snapshot
        revision &+= 1
        snapshot.monitoring = MonitoringDiagnostics(
            instance: instance, active: controller.activeLease != nil,
            powerReads: power.readCount, ownershipWrites: store.ownershipWriteCount,
            guardianRequests: health.requestCount, revision: revision, controlReads: power.controlReadCount)

        snapshot.monitoring?.renewals = health.diagnostics
        snapshot.monitoring?.powerEvents = power.diagnostics
        // fault-point: engine.publishing
        let data = try encoder.encode(snapshot)
        if !snapshot.hasSameContent(as: published) {
            published = snapshot
            listener?.publish(data, consoleUID: consoleUID())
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
}
