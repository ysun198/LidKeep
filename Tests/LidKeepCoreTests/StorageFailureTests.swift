import Darwin
import LidKeepCore
import XCTest

@testable import LidKeepSystem

final class StorageFailureTests: XCTestCase {
    @ServiceActor private static func withoutDirectoryWrites(_ h: Harness, _ body: () throws -> Void) rethrows {
        XCTAssertEqual(chmod(h.folder.path, 0o500), 0)
        defer { XCTAssertEqual(chmod(h.folder.path, 0o700), 0) }
        try body()
    }

    func testPauseRestoresDespiteWriteFailureAndNeverResumesOnLateHeartbeat() throws {
        try ServiceActor.sync {
            let h = try Harness()
            try h.enable()
            try Self.withoutDirectoryWrites(h) {
                XCTAssertThrowsError(try h.engine.pause(sessionID: "app-A", now: 101))
                XCTAssertEqual(h.power.lidOverride, false)
                XCTAssertNotNil(try? h.owned(), "Retain the cleanup obligation when removal fails")
                XCTAssertThrowsError(try h.engine.heartbeat(sessionID: "app-A", now: 102, consoleUID: h.uid))
                XCTAssertEqual(h.power.lidOverride, false)
            }
            try h.pulse(103)
            let late = try h.engine.heartbeat(sessionID: "app-A", now: 103, consoleUID: h.uid)
            XCTAssertEqual(late.mode, .paused)
            XCTAssertFalse(late.ownsSleepSetting)
            XCTAssertNil(h.engine.activeLease)
            XCTAssertEqual(h.power.mutations.filter { $0 }, [true])
        }
    }

    func testFailedJournalRenameSharesTheLidDecisionWithoutReleasingTheJournal() throws {
        try ServiceActor.sync {
            let h = try Harness()
            try h.enable()
            let duty = try XCTUnwrap(h.store.switchDuty())
            try Self.withoutDirectoryWrites(h) {
                XCTAssertThrowsError(try h.engine.pause(sessionID: nil, now: 101))
                XCTAssertTrue(h.store.powerSettled(for: duty))
                XCTAssertTrue(h.recoveryStore.powerSettled(for: duty))
                XCTAssertNil(try h.recoveryStore.completed(duty))
                XCTAssertEqual(h.power.sleepRequests, 1)
            }
            try h.engine.tick(now: 102, consoleUID: h.uid)
            XCTAssertEqual(h.power.sleepRequests, 1)
            XCTAssertEqual(try h.store.completed(duty), .ended)
        }
    }

    func testUnwritableDirectorySharesTheReturnButKeepsTheUnfinishedDecision() throws {
        try ServiceActor.sync {
            let h = try Harness()
            try h.enable()
            let duty = try XCTUnwrap(h.store.switchDuty())
            var restores = 0
            h.power.afterMutation = { if !$0 { restores += 1 } }
            h.power.failSleepRequest = true
            try Self.withoutDirectoryWrites(h) {
                XCTAssertThrowsError(try h.engine.pause(sessionID: "app-A", now: 101))
                XCTAssertTrue(h.store.switchReturned(for: duty))
                XCTAssertTrue(h.recoveryStore.switchReturned(for: duty))
                XCTAssertFalse(h.recoveryStore.powerSettled(for: duty))
                XCTAssertGreaterThan(h.power.sleepRequests, 0)
                XCTAssertEqual(restores, 1)
            }
            h.power.failSleepRequest = false
            h.power.value.sleepDisabled = true
            h.power.lidOverride = true
            try h.engine.tick(now: 102, consoleUID: h.uid)
            try h.pulse(103)
            XCTAssertTrue(h.power.lidOverride)
            XCTAssertEqual(restores, 1)
            XCTAssertEqual(try h.recoveryStore.completed(duty), .ended)
        }
    }

    func testReadyWatchdogSharesProgressEvenIfReopeningTheControlFileWouldFail() throws {
        try ServiceActor.sync {
            for settled in [false, true] {
                let h = try Harness()
                try h.enable()
                let duty = try XCTUnwrap(h.store.switchDuty())
                let lock = h.folder.appendingPathComponent("state.lock")
                let watchdog = SleepRestoration(store: h.store, power: h.power, bootID: "boot-A")
                h.power.failSleepRequest = !settled
                try Self.withoutDirectoryWrites(h) {
                    let journal = h.folder.appendingPathComponent("owned-switch")
                    XCTAssertEqual(chmod(journal.path, 0o400), 0)
                    defer { XCTAssertEqual(chmod(journal.path, 0o600), 0) }
                    XCTAssertEqual(chmod(lock.path, 0o400), 0)
                    defer { XCTAssertEqual(chmod(lock.path, 0o600), 0) }
                    if settled {
                        try watchdog.restorePower(for: duty)
                    } else {
                        XCTAssertThrowsError(try watchdog.restorePower(for: duty))
                    }
                    XCTAssertTrue(h.store.switchReturned(for: duty))
                    XCTAssertEqual(h.store.powerSettled(for: duty), settled)
                    XCTAssertTrue(h.recoveryStore.switchReturned(for: duty))
                    XCTAssertEqual(h.recoveryStore.powerSettled(for: duty), settled)
                }
                let attempts = h.power.sleepRequests
                h.power.failSleepRequest = false
                h.power.lidOverride = !settled
                h.power.value.sleepDisabled = !settled
                let fresh = try RootStore(directory: h.folder, owner: getuid())
                try fresh.withLock {
                    try SleepRestoration(store: fresh, power: h.power, bootID: "boot-A").finish(duty)
                }
                XCTAssertEqual(h.power.lidOverride, !settled)
                XCTAssertEqual(h.power.sleepRequests, attempts)
                XCTAssertEqual(try h.store.completed(duty), .ended)
            }
        }
    }

    func testProgressSurvivesLossOfAllSameBootEvidenceAndFollowsRetirement() throws {
        try ServiceActor.sync {
            for settled in [false, true] {
                let h = try Harness()
                try h.enable()
                let duty = try XCTUnwrap(h.store.switchDuty())
                let watchdog = SleepRestoration(store: h.recoveryStore, power: h.power, bootID: "boot-A")
                h.power.failSleepRequest = !settled
                try Self.withoutDirectoryWrites(h) {
                    if settled {
                        try watchdog.restorePower(for: duty)
                    } else {
                        XCTAssertThrowsError(try watchdog.restorePower(for: duty))
                    }
                }
                let lock = h.folder.appendingPathComponent("state.lock")
                try FileManager.default.removeItem(at: lock)
                let fresh = try RootStore(directory: h.folder, owner: getuid())
                XCTAssertTrue(try Data(contentsOf: lock).isEmpty)
                XCTAssertEqual(try fresh.switchJournal()?.stage, .switchReturned)
                XCTAssertEqual(fresh.powerSettled(for: duty), settled)
                h.power.lidOverride = true
                h.power.value.sleepDisabled = true
                try fresh.withLock {
                    try SleepRestoration(store: fresh, power: h.power, bootID: "boot-B").finish(duty)
                }
                XCTAssertTrue(h.power.lidOverride)
                XCTAssertEqual(h.power.mutations, [true, false])
                XCTAssertEqual(h.power.sleepRequests, 1)
                XCTAssertEqual(try fresh.completed(duty), .ended)
                XCTAssertTrue(fresh.switchReturned(for: duty))
                XCTAssertEqual(fresh.powerSettled(for: duty), settled)
                fresh.discardSupersededReceipts()
                XCTAssertFalse(fresh.switchReturned(for: duty))
                XCTAssertFalse(fresh.powerSettled(for: duty))
            }
        }
    }

    func testReentryCannotUnlockTheOuterTransactionAndReplacementCannotSplitTheLock() throws {
        try ServiceActor.sync {
            let h = try Harness()
            let edit = UUID()
            try h.store.withLock {
                XCTAssertThrowsError(try h.store.withLock(timeout: 0) { XCTFail("reentered") })
                XCTAssertThrowsError(try h.recoveryStore.withLock(timeout: 0) { XCTFail("outer lock lost") })
                try h.store.commitEdit(edit)
            }
            XCTAssertThrowsError(try h.store.commitEdit(UUID()))
            XCTAssertThrowsError(try h.store.withLock { throw ServiceError("unwind") })
            try h.recoveryStore.withLock { XCTAssertTrue(h.recoveryStore.committedEdit(edit)) }

            let path = h.folder.appendingPathComponent("state.lock")
            try FileManager.default.moveItem(at: path, to: h.folder.appendingPathComponent("previous"))
            let replacement = try RootStore(directory: h.folder, owner: getuid())
            try replacement.withLock {
                XCTAssertFalse(replacement.committedEdit(edit))
                XCTAssertThrowsError(try h.store.withLock { XCTFail("used a detached control file") })
                XCTAssertThrowsError(try h.recoveryStore.withLock { XCTFail("used a detached control file") })
            }
        }
    }

    func testSharedHandoffNeverCreatesAnEditOrLetsALateReturnReopenALidDecision() throws {
        try ServiceActor.sync {
            let h = try Harness()
            try h.enable()
            let duty = try XCTUnwrap(h.store.switchDuty())
            let edit = UUID()
            let zero = try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000000"))
            let next = try RootStore(directory: h.folder, owner: getuid())
            try Self.withoutDirectoryWrites(h) {
                let journal = h.folder.appendingPathComponent("owned-switch")
                XCTAssertEqual(chmod(journal.path, 0o400), 0)
                defer { XCTAssertEqual(chmod(journal.path, 0o600), 0) }
                try h.store.withLock {
                    // The independent writer must not need the transaction lock.
                    try h.recoveryStore.sharePowerSettlement(for: duty)
                    XCTAssertTrue(h.store.powerSettled(for: duty))
                    XCTAssertTrue(next.switchReturned(for: duty))
                    XCTAssertFalse(next.committedEdit(zero))
                    try h.store.commitEdit(edit)
                    h.store.recordSwitchReturn(duty)
                }
                XCTAssertTrue(next.committedEdit(edit))
                XCTAssertTrue(next.powerSettled(for: duty))
                XCTAssertNil(try next.completed(duty))
                let otherGeneration = RootStore.SwitchDuty(generation: "another", activationID: duty.activationID)
                let otherID = RootStore.SwitchDuty(generation: duty.generation, activationID: UUID())
                for other in [otherGeneration, otherID] {
                    XCTAssertFalse(next.switchReturned(for: other))
                    XCTAssertFalse(next.powerSettled(for: other))
                }
            }
            try next.withLock { try SleepRestoration(store: next, power: h.power, bootID: "boot-A").finish(duty) }
            XCTAssertEqual(h.power.sleepRequests, 0)
            XCTAssertEqual(try next.completed(duty), .ended)
        }
    }

    func testOnlyCompleteMatchingControlFileSlotsProveProgress() throws {
        try ServiceActor.sync {
            let h = try Harness()
            try h.enable()
            let duty = try XCTUnwrap(h.store.switchDuty())
            let edit = UUID()
            try h.store.withLock { try h.store.commitEdit(edit) }
            try Self.withoutDirectoryWrites(h) {
                let journal = h.folder.appendingPathComponent("owned-switch")
                XCTAssertEqual(chmod(journal.path, 0o400), 0)
                defer { XCTAssertEqual(chmod(journal.path, 0o600), 0) }
                h.store.recordSwitchReturn(duty)
                try h.store.sharePowerSettlement(for: duty)
            }
            let file = h.folder.appendingPathComponent("state.lock")
            let full = try Data(contentsOf: file)
            let reader = h.recoveryStore
            XCTAssertEqual(full.count, 153)
            for end in 0...full.count {
                try full.prefix(end).write(to: file)
                XCTAssertEqual(reader.committedEdit(edit), end >= 16)
                XCTAssertEqual(reader.switchReturned(for: duty), end >= 48)
                XCTAssertEqual(reader.powerSettled(for: duty), end >= 80)
                XCTAssertEqual(reader.progress(for: duty), end == full.count ? .applied : .writePending)
            }
            // Moving a valid digest to the other field cannot change its meaning.
            try (full.prefix(16) + full[48..<80] + full[16..<48]).write(to: file)
            XCTAssertFalse(reader.switchReturned(for: duty))
            XCTAssertFalse(reader.powerSettled(for: duty))
            XCTAssertEqual(try reader.switchJournal()?.stage, .writePending)
        }
    }

    func testUnusableHistoryCannotChangePowerOrPreventCommands() throws {
        try ServiceActor.sync {
            for recoveryFirst in [false, true] {
                let h = try Harness()
                let log = h.folder.appendingPathComponent("last-stop.json")
                try FileManager.default.createDirectory(at: log, withIntermediateDirectories: false)
                XCTAssertEqual(try h.engine.status(now: 100).mode, .paused)
                XCTAssertTrue(try h.enable().keepAwakeApplied)
                XCTAssertTrue(try h.engine.status(now: 100).keepAwakeApplied)
                if recoveryFirst {
                    try h.recovery.restoreOwnedSetting(reason: .thermal)
                    try h.engine.tick(now: 101, consoleUID: h.uid)
                } else {
                    _ = try h.engine.pause(sessionID: "app-A", now: 101)
                }
                try h.pulse(102)
                XCTAssertTrue(h.recovery.canAuthorize)
                XCTAssertFalse(h.engine.hasWork)
                XCTAssertNil(h.recovery.nextCheckDelay(now: 102, continuousNow: 102))
                XCTAssertNil(h.engine.nextCheckDelay(now: 102, continuousNow: 102))
                XCTAssertNil(try h.owned())
                XCTAssertTrue(try h.enable(at: 102).keepAwakeApplied)
                XCTAssertEqual(h.power.mutations, [true, false, true])
            }
        }
    }

    func testFailedHistoryDoesNotRetryPowerOrOverwriteLaterSessions() throws {
        try ServiceActor.sync {
            for recoveryFirst in [false, true] {
                let h = try Harness()
                try h.enable()
                let log = h.folder.appendingPathComponent("last-stop.json")
                try FileManager.default.createDirectory(at: log, withIntermediateDirectories: false)
                if recoveryFirst {
                    try h.recovery.restoreOwnedSetting()
                } else {
                    let paused = try h.engine.pause(sessionID: "app-A", now: 101)
                    XCTAssertNil(paused.lastError)
                    XCTAssertEqual(paused.lastStop?.reason, .paused)
                    XCTAssertFalse(try XCTUnwrap(h.guardians.created.last).isRunning)
                }
                XCTAssertFalse(h.power.lidOverride)
                XCTAssertNil(try h.owned())
                let requests = h.power.sleepRequests
                try FileManager.default.removeItem(at: log)
                // An unrelated tool acquires the switch after the completed restoration.
                h.power.lidOverride = true
                h.power.value.sleepDisabled = true
                if recoveryFirst {
                    try h.recovery.sweep(now: 102, consoleUID: h.uid)
                } else {
                    try h.engine.tick(now: 102, consoleUID: h.uid)
                }
                XCTAssertEqual(h.power.sleepRequests, requests)
                XCTAssertTrue(h.power.lidOverride)
                let recorder = recoveryFirst ? h.recoveryStore : h.store
                let other = recoveryFirst ? h.store : h.recoveryStore
                XCTAssertEqual(recorder.lastStop()?.reason, .paused)
                XCTAssertNil(other.lastStop())
                XCTAssertFalse(FileManager.default.fileExists(atPath: log.path))
                h.power.lidOverride = false
                h.power.value.sleepDisabled = false
                try h.engine.tick(now: 102, consoleUID: h.uid)
                try h.pulse(103)
                let next = try h.enable(at: 103)
                _ = try h.engine.pause(sessionID: "app-A", now: 104)
                let reopened = try RootStore(directory: h.folder, owner: getuid())
                XCTAssertEqual(reopened.lastStop()?.generation, next.sessionGeneration)
            }
        }
    }

    func testThermalShutdownRestoresEvenWhenRevocationCannotBeSaved() throws {
        try ServiceActor.sync {
            let h = try Harness()
            try h.enable()
            h.power.value.thermal = .serious
            try Self.withoutDirectoryWrites(h) {
                XCTAssertThrowsError(try h.engine.tick(now: 101, consoleUID: h.uid))
                XCTAssertEqual(h.power.lidOverride, false)
                XCTAssertFalse(h.power.lidOverride)
            }
            h.power.value.thermal = .nominal
            try h.pulse(102)
            XCTAssertEqual(try h.engine.heartbeat(sessionID: "app-A", now: 102, consoleUID: h.uid).mode, .paused)
            XCTAssertEqual(h.power.mutations.filter { $0 }, [true])
        }
    }

    func testWatchdogRestoresWithUnwritableDirectoryAndRevokesAfterRecovery() throws {
        try ServiceActor.sync {
            let h = try Harness()
            try h.enable()
            try Self.withoutDirectoryWrites(h) {
                XCTAssertThrowsError(try h.recovery.sweep(now: 121, consoleUID: h.uid))
                XCTAssertEqual(h.power.lidOverride, false)
                XCTAssertThrowsError(try h.recovery.sweep(now: 122, consoleUID: h.uid))
                XCTAssertEqual(h.power.lidOverride, false)
            }
            XCTAssertEqual(try h.recovery.sweep(now: 123, consoleUID: h.uid), .end(.engineLost))
            XCTAssertNil(try h.owned())
            XCTAssertEqual(try h.engine.heartbeat(sessionID: "app-A", now: 123, consoleUID: h.uid).mode, .paused)
        }
    }

    func testActiveHeartbeatsDoNotWriteAndThermalStopStillRestoresOnWriteFailure() throws {
        try ServiceActor.sync {
            let h = try Harness()
            try h.enable()
            let before = try Data(contentsOf: h.folder.appendingPathComponent("owned-switch"))
            let writes = h.store.ownershipWriteCount
            try Self.withoutDirectoryWrites(h) {
                for time in 101...105 {
                    try h.pulse(Double(time))
                    XCTAssertTrue(
                        try h.engine.heartbeat(sessionID: "app-A", now: Double(time), consoleUID: h.uid)
                            .ownsSleepSetting)
                }
                XCTAssertEqual(h.store.ownershipWriteCount, writes)
                XCTAssertEqual(try Data(contentsOf: h.folder.appendingPathComponent("owned-switch")), before)
                h.power.value.thermal = .serious
                XCTAssertThrowsError(try h.engine.tick(now: 106, consoleUID: h.uid))
                XCTAssertEqual(h.power.lidOverride, false)
            }
            try h.engine.tick(now: 107, consoleUID: h.uid)
            XCTAssertEqual(try h.engine.status(now: 107).mode, .paused)
            XCTAssertEqual(h.power.mutations.filter { $0 }, [true])
        }
    }

    func testFailedOwnershipWriteNeverChangesGlobalSetting() throws {
        try ServiceActor.sync {
            let h = try Harness()
            try Self.withoutDirectoryWrites(h) {
                XCTAssertThrowsError(try h.enable())
                XCTAssertTrue(h.power.mutations.isEmpty)
            }
            XCTAssertEqual(try h.engine.status(now: 101).mode, .paused)
            XCTAssertNil(try h.owned())
        }
    }

    func testPowerAndStorageFailuresRetainOwnershipUntilRetry() throws {
        try ServiceActor.sync {
            let h = try Harness()
            try h.enable()
            h.power.failDisable = true
            try Self.withoutDirectoryWrites(h) {
                XCTAssertThrowsError(try h.engine.pause(sessionID: "app-A", now: 101))
                XCTAssertEqual(h.power.lidOverride, true)
                XCTAssertNotNil(try? h.owned())
            }
            h.power.failDisable = false
            try h.engine.tick(now: 102, consoleUID: h.uid)
            XCTAssertEqual(h.power.lidOverride, false)
            XCTAssertNil(try h.owned())
        }
    }

    func testIdleWatchdogDoesNotWriteHealthFiles() throws {
        try ServiceActor.sync {
            let h = try Harness()
            let before = try FileManager.default.contentsOfDirectory(atPath: h.folder.path).sorted()
            let lockURL = h.folder.appendingPathComponent("state.lock")
            let modified = try lockURL.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            for time in 101...120 { XCTAssertNil(try h.recovery.sweep(now: Double(time), consoleUID: h.uid)) }
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: h.folder.path).sorted(), before)
            XCTAssertEqual(
                try lockURL.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate, modified)
            XCTAssertFalse(before.contains("recovery.json"))
        }
    }

    func testOptionEditWithRestartCannotReviveEndedSession() throws {
        try ServiceActor.sync {
            let h = try Harness()
            try h.enable(.timed, minutes: 1)
            for time in 101...159 {
                try h.pulse(Double(time))
                _ = try h.engine.heartbeat(sessionID: "app-A", now: Double(time), consoleUID: h.uid)
            }
            try h.pulse(160)
            let lateEdit = try h.engine.execute(
                .setDuration(minutes: AutoClose(rawValue: 30)!), sessionID: "app-A", uid: h.uid, now: 160,
                consoleUID: h.uid)
            XCTAssertEqual(lateEdit.mode, .paused)
            XCTAssertEqual(lateEdit.reason, .end(.timerExpired))
            XCTAssertEqual(h.power.mutations.filter { $0 }, [true])
        }
    }

    func testRecoveryExitRestoresWhenJournalReadIsRejected() throws {
        try ServiceActor.sync {
            let h = try Harness()
            try h.enable()
            let external = h.folder.appendingPathComponent("external")
            try Data("unchanged".utf8).write(to: external)
            let lease = h.folder.appendingPathComponent("owned-switch")
            try FileManager.default.removeItem(at: lease)
            XCTAssertEqual(symlink(external.path, lease.path), 0)
            XCTAssertThrowsError(try h.recovery.restoreOwnedSetting())
            XCTAssertEqual(h.power.lidOverride, false)
            XCTAssertThrowsError(try h.owned())  // Keep the unresolved journal obligation.
            try FileManager.default.removeItem(at: lease)
            try h.recovery.restoreOwnedSetting()
            XCTAssertNil(try h.owned())
            XCTAssertEqual(try String(contentsOf: external, encoding: .utf8), "unchanged")
        }
    }

    func testWatchdogWriteFailureCannotRearmBeforeNextHealthReply() throws {
        try ServiceActor.sync {
            let h = try Harness()
            try h.enable()
            h.power.value.thermal = .serious
            try Self.withoutDirectoryWrites(h) {
                XCTAssertThrowsError(try h.recovery.sweep(now: 101, consoleUID: h.uid))
                XCTAssertEqual(h.power.lidOverride, false)
            }
            h.power.value.thermal = .nominal
            // Recovery has shared the return but could not save its stop reason.
            // The stale health reply still looks active and fresh.
            XCTAssertNil(h.health.pulse?.revocation?.generation)
            let late = try h.engine.heartbeat(sessionID: "app-A", now: 102, consoleUID: h.uid)
            XCTAssertEqual(late.mode, .paused)
            XCTAssertFalse(h.power.lidOverride)
            XCTAssertEqual(h.power.mutations.filter { $0 }, [true])
            try h.pulse(102)
            try h.engine.tick(now: 102, consoleUID: h.uid)
            // Do not attribute our own handoff to an external application.
            XCTAssertEqual(try h.engine.status(now: 102).reason, .end(.waiting))
            XCTAssertNil(try h.owned())
        }
    }

    func testWatchdogRevocationSurvivesCombinedPowerAndStorageFailure() throws {
        try ServiceActor.sync {
            let h = try Harness()
            try h.enable()
            let generation = try XCTUnwrap(h.engine.activeLease?.generation)
            h.power.value.thermal = .serious
            h.power.failDisable = true
            try Self.withoutDirectoryWrites(h) {
                XCTAssertThrowsError(try h.recovery.sweep(now: 101, consoleUID: h.uid))
                XCTAssertEqual(h.power.lidOverride, true)
            }
            XCTAssertEqual(h.recovery.revocation?.generation, generation)
            h.power.value.thermal = .nominal
            h.power.failDisable = false
            h.health.pulse = RecoveryPulse(
                bootID: "boot-A", uptime: 102, desktopAllowsControl: true,
                revocation: h.recovery.revocation, powerDeadline: 107)
            let late = try h.engine.heartbeat(sessionID: "app-A", now: 102, consoleUID: h.uid)
            XCTAssertEqual(late.mode, .paused)
            XCTAssertEqual(h.power.lidOverride, false)
            XCTAssertEqual(h.power.mutations.filter { $0 }, [true])
            // A new arm cannot replace the outstanding recovery duty. Finish
            // that duty, then require another explicit request for a new session.
            XCTAssertThrowsError(try h.enable(at: 102))
            try h.pulse(102)
            let explicit = try h.enable(at: 102)
            XCTAssertEqual(explicit.mode, .automatic)
            XCTAssertNotEqual(h.engine.activeLease?.generation, generation)
            XCTAssertTrue(explicit.ownsSleepSetting)
        }
    }
}
