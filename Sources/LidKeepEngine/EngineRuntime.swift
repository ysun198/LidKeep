// SPDX-FileCopyrightText: 2026 LidKeep contributors
// SPDX-License-Identifier: GPL-3.0-only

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
        clientIsCurrent: { [weak self] session, uid in self?.isCurrentClient(session, uid: uid) == true })
    private let bootID: String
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
        controller.didFinishPreparation = { [weak self] in self?.changed() }
        health.didUpdate = { [weak self] in
            guard let self else { return }
            if self.observedRecoveryInstanceID != self.health.pulse?.instanceID {
                self.observedRecoveryInstanceID = self.health.pulse?.instanceID
                self.power.refresh()
            }
            do {
                if try self.controller.advanceLiveness(
                    now: ProcessInfo.processInfo.systemUptime, consoleUID: SystemIdentity.consoleUID())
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
            reconcilePolicy()
            return
        }
        guard controller.renewableLease != nil, let delay = health.nextPollDelay(now: now), delay <= 0 else {
            reschedule()
            return
        }
        var transition = false
        do {
            transition = try controller.advanceLiveness(
                now: ProcessInfo.processInfo.systemUptime, consoleUID: SystemIdentity.consoleUID())
        } catch {
            transition = true
            logger.error("Liveness: \(error.localizedDescription, privacy: .public)")
        }
        if let lease = controller.renewableLease { health.renew(lease) }
        if transition { changed() } else { reschedule() }
    }

    private func record(_ snapshot: EngineSnapshot) throws -> Data {
        var snapshot = snapshot
        revision &+= 1
        snapshot.monitoring = MonitoringDiagnostics(
            instance: instance, active: controller.activeLease != nil,
            powerReads: power.readCount, ownershipWrites: store.ownershipWriteCount,
            guardianRequests: health.requestCount, revision: revision, controlReads: power.controlReadCount)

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
        let now = ProcessInfo.processInfo.systemUptime
        let active = controller.activeLease != nil
        let delays = [
            controller.nextCheckDelay(now: now, continuousNow: ContinuousTime.now()),
            controller.renewableLease != nil ? health.nextPollDelay(now: now) : nil,
        ].compactMap { $0 }
        scheduler.update(active: active, checkAfter: delays.min())
        if !controller.hasWork { health.quiesce() }
    }

    func changed() {
        reschedule()
        if let snapshot = try? controller.status(now: ProcessInfo.processInfo.systemUptime) {
            _ = try? record(snapshot)
        }
    }
}
