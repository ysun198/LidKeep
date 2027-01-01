import Foundation
import LidKeepCore

/// Anyone responsible for this activation may return its power setting. Only
/// the transaction owner can release the journal or decide to wait for AC.
@ServiceActor
package struct SleepRestoration {
    let store: RootStore
    let power: any SleepRestoring
    let bootID: String
    var clock: () -> TimeInterval = ContinuousTime.now

    /// One bounded observation per transaction. The caller schedules the
    /// next pass after unlocking. A pending return never releases the journal.
    package struct Pending: LocalizedError {
        let duty: RootStore.SwitchDuty
        package let delay: TimeInterval
        package var errorDescription: String? { "正在恢复休眠。" }
    }

    private func returnSwitch(
        _ duty: RootStore.SwitchDuty, stage: RootStore.SwitchJournal.Stage, release: RootStore.Release
    ) throws -> Bool? {
        if stage == .switchReturned || store.switchReturned(for: duty) { return power.readSleepDisabled() }

        // Even a false reading cannot withdraw a submitted preference. Once
        // withdrawn, observe before attempting any further write.
        if case .returning(let previous, let submitted) = stage {
            let observed = power.readSleepDisabled()
            let age = clock() - submitted
            if previous == .waitingForAC && release == .ended {
                _ = store.noteReturnSubmission(duty, release: .ended, at: submitted)
            }
            if observed == false {
                store.recordSwitchReturn(duty)
                return false
            }
            if age >= 0, age < Configuration.recoveryRetryInterval {
                throw Pending(duty: duty, delay: GlobalSleepSetting.retryDelay(age: age))
            }
            if observed == nil { throw Pending(duty: duty, delay: Configuration.recoveryRetryInterval) }
        }

        try power.restoreSleep()
        // Publish the irreversible submission before the first potentially
        // blocking read. Neither a submission nor a lone false is a receipt.
        let shared = store.noteReturnSubmission(duty, release: release, at: clock())
        // fault-point: setting.return-submitted
        guard power.readSleepDisabled() == false else {
            let delay = shared ? GlobalSleepSetting.retryDelay(age: 0) : Configuration.recoveryRetryInterval
            throw Pending(duty: duty, delay: delay)
        }
        store.recordSwitchReturn(duty)
        return false
    }

    func restorePower(for duty: RootStore.SwitchDuty) throws {
        try reconcile(duty: duty, release: nil)
    }

    func finish(_ duty: RootStore.SwitchDuty? = nil, release: RootStore.Release = .ended) throws {
        try reconcile(duty: duty, release: release)
    }

    private func reconcile(duty: RootStore.SwitchDuty?, release: RootStore.Release?) throws {
        let evidence = store.evidence(for: duty)
        func releaseJournal() throws -> Bool {
            guard let release else { return false }
            if let failure = evidence.failure { throw failure }
            guard let marker = evidence.journal, duty == nil || duty == marker.duty else { return false }
            if let id = marker.duty.activationID {
                try store.completeOwnership(release, activationID: id)
            } else {
                try store.releaseOwnership()
            }
            return true
        }

        guard evidence.requiresRestoration, let obligation = duty ?? evidence.journal?.duty else {
            _ = try releaseJournal()
            return
        }

        // The watchdog must be able to return the switch even if another
        // worker stalls. A false reading alone cannot cancel a pending write.
        let original = evidence.journal.flatMap { $0.duty == obligation ? $0 : nil }
        // A live participant can outlast a missing journal. At least guard
        // its own recovery call across a sleep in that case or on old formats.
        let interval = original?.awakeInterval ?? AwakeInterval.capture()
        let stage = original?.stage ?? store.progress(for: obligation)
        let disabled = try returnSwitch(obligation, stage: stage, release: release ?? .ended)

        // Handing back a persistent setting is mandatory across boots. An
        // explicit sleep request only belongs to the original awake interval.
        func isCurrent() -> Bool {
            guard power.allowsControl(since: interval) else { return false }
            if let origin = original?.bootID { return origin == bootID }
            // An unreadable marker alone can require a reset, never an
            // unconditional sleep. A live participant knows its activation.
            return obligation.activationID != nil
        }

        // Opening IOKit must not strand the watchdog behind this worker.
        let prepared = Result<PreparedLidSleep?, Error> {
            guard disabled == false, isCurrent(), !store.powerSettled(for: obligation) else { return nil }
            return try power.prepareLidSleep()
        }
        try store.withLidDecision {
            // A concurrent completion wins even over our connection error.
            if release == nil, (try? store.completed(obligation)) != nil { return }
            let decided = store.powerSettled(for: obligation)
            if !decided {
                guard disabled != nil else { throw ServiceError("暂时无法确认休眠设置。") }
                switch prepared {
                case .failure(let error): if isCurrent() { throw error }
                case .success(let request): try request?.perform(whileCurrent: isCurrent)
                }
            }

            // Retirement itself proves completion. Otherwise the next
            // worker needs a shared receipt, even if retirement failed.
            let retirement = Result { try releaseJournal() }
            if case .success(true) = retirement { return }
            try store.sharePowerSettlement(for: obligation)
            _ = try retirement.get()
        }
    }
}
