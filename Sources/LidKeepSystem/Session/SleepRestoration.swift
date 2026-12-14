// SPDX-FileCopyrightText: 2026 LidKeep contributors
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import LidKeepCore

/// Anyone responsible for this activation may return its power setting. Only
/// the transaction owner can release the journal or decide to wait for AC.
@ServiceActor
struct SleepRestoration {
    let store: RootStore
    let power: any SleepRestoring
    let bootID: String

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
        if original?.stage != .switchReturned && !store.switchReturned(for: obligation) {
            try power.restoreSleep()
            store.recordSwitchReturn(obligation)
        }
        let disabled = power.readSleepDisabled()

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
