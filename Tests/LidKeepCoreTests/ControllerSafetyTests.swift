import Darwin
import LidKeepCore
import XCTest

@testable import LidKeepSystem

final class ControllerSafetyTests: XCTestCase {
    func testEditIdentitySurvivesRestorationOnlyUntilTheNextOpening() throws {
        try ServiceActor.sync {
            let h = try Harness()
            XCTAssertNil(try h.enable(.timed).committedEdit)
            @ServiceActor func edit() throws -> UUID {
                let snapshot = try h.engine.execute(
                    .setDuration(minutes: AutoClose(rawValue: 75)!),
                    sessionID: "app-A", uid: h.uid, now: 101, consoleUID: h.uid)
                return try XCTUnwrap(snapshot.committedEdit)
            }
            let first = try edit()
            let second = try edit()
            XCTAssertNotEqual(first, second)
            h.power.failDisable = true
            XCTAssertThrowsError(try h.engine.pause(sessionID: "app-A", now: 102))
            let restoring = try h.engine.status(now: 102)
            XCTAssertEqual(restoring.control, .transitioning)
            XCTAssertEqual(restoring.committedEdit, second)
            h.power.failDisable = false
            _ = try h.engine.pause(sessionID: "app-A", now: 102)
            try FileManager.default.removeItem(at: h.folder.appendingPathComponent("last-stop.json"))
            let idle = try h.engine.status(now: 102)
            XCTAssertTrue(idle.isIdle)
            XCTAssertNil(idle.lastStop)
            XCTAssertEqual(idle.committedEdit, second)

            try h.pulse(103)
            h.health.awaitReadiness = { reply in reply(false) }
            XCTAssertThrowsError(try h.enable(at: 103))
            XCTAssertNil(try h.engine.status(now: 103).committedEdit)
            h.health.awaitReadiness = nil
            XCTAssertNil(try h.enable(at: 104).committedEdit)
            XCTAssertNil(try h.engine.pause(sessionID: "app-A", now: 104).committedEdit)
        }
    }

    func testRepeatedStartCannotReplaceTheSessionItJustExpired() throws {
        try ServiceActor.sync {
            var elapsed = 1_000.0
            let h = try Harness(continuousClock: { elapsed })
            let idle = try XCTUnwrap(h.engine.controlTarget)
            try h.enable(.timed, minutes: 1)
            let original = try XCTUnwrap(h.engine.activeLease)
            @ServiceActor func replay() throws {
                let options = SessionOptions(
                    autoCloseMinutes: AutoClose(rawValue: 60)!, battery: BatteryPolicy(allowsBattery: true))
                _ = try h.engine.execute(
                    .start(options), sessionID: "app-A", uid: h.uid, now: 101, consoleUID: h.uid, observed: idle)
            }
            XCTAssertThrowsError(try replay())
            XCTAssertEqual(h.engine.activeLease?.timing, original.timing)
            elapsed += 60
            try h.health.confirmPower(at: elapsed)
            XCTAssertThrowsError(try replay())
            try h.engine.tick(now: 101, consoleUID: h.uid)
            XCTAssertThrowsError(try replay())
            XCTAssertTrue(try h.engine.status(now: 101).isIdle)
            XCTAssertNil(h.engine.activeLease)
            XCTAssertNil(try h.owned())
            XCTAssertEqual(h.power.mutations, [true, false])
            XCTAssertEqual(h.store.lastStop()?.reason, .timerExpired)
            // An explicit start from idle is a new session.
            try h.pulse(102)
            try h.enable(.timed, at: 102, minutes: 60)
            XCTAssertNotEqual(h.engine.activeLease?.generation, original.generation)
            XCTAssertEqual(h.engine.activeLease?.timing.minutes, 60)
        }
    }

    func testHealthCallbackCannotRenewAtUserDeadlineOrAfterDisconnect() throws {
        try ServiceActor.sync {
            for onAC in [true, false] {
                for disconnect in [true, false] {
                    var elapsed = 1_000.0
                    let h = try Harness(continuousClock: { elapsed })
                    h.power.value.onAC = onAC
                    let start = EngineCommand.start(
                        .init(autoCloseMinutes: AutoClose(rawValue: 1)!, battery: .init(allowsBattery: false)))
                    _ = try h.engine.execute(start, sessionID: "app-A", uid: h.uid, now: 100, consoleUID: h.uid)
                    let guardian = h.guardians.created.last
                    let issued = guardian?.renewals
                    // Recovery's last proof and both uptime heartbeats are still fresh.
                    elapsed = disconnect ? 1_001 : 1_060
                    try h.health.confirmPower(at: elapsed)
                    h.health.connected = !disconnect
                    XCTAssertTrue(try h.engine.advanceLiveness(now: 101, consoleUID: h.uid))
                    XCTAssertNil(h.engine.activeLease)
                    XCTAssertEqual(guardian?.renewals, issued)
                    XCTAssertEqual(h.store.lastStop()?.reason, disconnect ? .recoveryLost : .timerExpired)
                    XCTAssertEqual(h.power.mutations, onAC ? [true, false] : [])
                    XCTAssertNil(try h.owned())
                }
            }
        }
    }

    func testIdleReadersRefreshAtRenewalAndCheckTheProofAgainAfterIO() throws {
        try ServiceActor.sync {
            var now = 100.0
            let h = try Harness(clock: { now })
            let renewal = now + Configuration.verificationInterval
            let expiry = now + Configuration.powerObservationTimeout
            for allows in [true, false] {
                now = 100
                try h.pulse(now)
                h.health.pulse?.desktopAllowsControl = allows
                XCTAssertFalse(h.engine.needsStatusProbe(now: renewal.nextDown))
                for at in [renewal, expiry.nextDown, expiry, expiry.nextUp] {
                    XCTAssertTrue(h.engine.needsStatusProbe(now: at))
                }
                // The renewal boundary is not a shorter authorization deadline.
                now = expiry.nextDown
                XCTAssertEqual(try h.engine.status(now: now).desktopAllowsControl, allows)
                h.power.onControlRead = { now = expiry }
                let result = try h.engine.status(now: now)
                XCTAssertFalse(result.recoveryHealthy)
                XCTAssertNil(result.desktopAllowsControl)
                XCTAssertEqual(result.recoveryHeartbeatAge, Configuration.powerObservationTimeout)
                h.power.onControlRead = nil
            }
            now = 100
            h.health.connected = false
            XCTAssertTrue(h.engine.needsStatusProbe(now: now))
            h.health.connected = true
            h.health.pulse = RecoveryPulse(
                bootID: "old", uptime: now, desktopAllowsControl: true, powerDeadline: now + 5)
            XCTAssertTrue(h.engine.needsStatusProbe(now: now))
            XCTAssertTrue(h.power.mutations.isEmpty)
            XCTAssertEqual(h.store.ownershipWriteCount, 0)
        }
    }

    func testStatusCannotSubstituteAnIdleProbeForASessionHeartbeat() throws {
        try ServiceActor.sync {
            for onAC in [true, false] {
                let h = try Harness()
                h.power.value.onAC = onAC
                let session = try h.enable()
                let expiry = 100 + Configuration.powerObservationTimeout
                for at in [102, expiry.nextDown, expiry] {
                    XCTAssertFalse(h.engine.needsStatusProbe(now: at))
                    XCTAssertEqual(h.engine.renewableLease?.generation, session.sessionGeneration)
                    let result = try h.engine.execute(
                        .status, sessionID: "reader", uid: h.uid, now: at, consoleUID: h.uid)
                    XCTAssertEqual(result.isIdle, at == expiry)
                }
                XCTAssertEqual(h.store.lastStop()?.reason, .recoveryLost)
                XCTAssertNil(h.engine.renewableLease)
                XCTAssertTrue(h.engine.needsStatusProbe(now: expiry))
                XCTAssertEqual(h.power.mutations, onAC ? [true, false] : [])
            }
        }
    }

    func testOnlyCurrentRecoveryEvidenceCanReportAConflict() throws {
        try ServiceActor.sync {
            for age in [0.0, Configuration.recoveryTimeout] {
                for sameInstance in [true, false] {
                    let h = try Harness()
                    try h.enable()
                    h.health.pulse = RecoveryPulse(
                        bootID: "boot-A", uptime: 100, desktopAllowsControl: false,
                        instanceID: sameInstance ? h.recovery.instanceID : "replacement", powerDeadline: 105)
                    let status = try h.engine.execute(
                        .status, sessionID: "reader", uid: h.uid, now: 100 + age, consoleUID: h.uid)
                    XCTAssertTrue(status.isIdle)
                    XCTAssertEqual(status.reason, .end(age == 0 && sameInstance ? .conflictingTool : .recoveryLost))
                    XCTAssertEqual(status.desktopAllowsControl, age == 0 ? false : nil)
                    XCTAssertEqual(h.power.mutations, [true, false])
                }
            }
        }
    }

    func testObservedDesktopConflictRejectsBeforeJournalGuardianOrPowerWrite() throws {
        try ServiceActor.sync {
            let h = try Harness()
            try h.pulse(100)
            h.health.pulse?.desktopAllowsControl = false
            XCTAssertThrowsError(
                try h.engine.execute(
                    .start(SessionOptions(autoCloseMinutes: .never, battery: .init(allowsBattery: true))),
                    sessionID: "app-A", uid: h.uid, now: 100, consoleUID: h.uid))
            XCTAssertEqual(h.store.ownershipWriteCount, 0)
            XCTAssertTrue(h.guardians.created.isEmpty)
            XCTAssertTrue(h.power.mutations.isEmpty)
            XCTAssertNil(h.engine.activeLease)
        }
    }

    func testOnlyStartCanCreateSessionFromIdle() throws {
        try ServiceActor.sync {
            let h = try Harness()
            for command in [
                EngineCommand.setDuration(minutes: AutoClose(rawValue: 60)!),
                .updatePolicy(BatteryPolicy(allowsBattery: true, stopPercent: BatteryStopPercent(rawValue: 35)!)),
            ] {
                XCTAssertThrowsError(
                    try h.engine.execute(command, sessionID: "app-A", uid: h.uid, now: 100, consoleUID: h.uid)
                ) { error in
                    XCTAssertTrue(error is EngineRequest.InvalidTarget)
                }
                XCTAssertTrue(try h.engine.status(now: 100).isIdle)
                XCTAssertNil(h.engine.activeLease)
                XCTAssertNil(try h.owned())
            }
            XCTAssertTrue(h.power.mutations.isEmpty)
            try h.enable()
            XCTAssertTrue(h.power.lidOverride)
        }
    }

    func testUserTimerIncludesSleepAndReplugCannotExtendIt() throws {
        try ServiceActor.sync {
            var awake: TimeInterval = 100
            var continuous: TimeInterval = 10_000
            let h = try Harness(clock: { awake }, continuousClock: { continuous })
            let enabled = try h.engine.execute(
                .start(
                    SessionOptions(
                        autoCloseMinutes: AutoClose(rawValue: 60)!,
                        battery: BatteryPolicy(allowsBattery: false, stopPercent: .minimum))),
                sessionID: "app-A", uid: h.uid, now: awake, consoleUID: h.uid)
            XCTAssertEqual(enabled.remainingSeconds, 3_600)
            XCTAssertEqual(enabled.countdownDeadline, 13_600)
            XCTAssertEqual(h.engine.activeLease?.timing.deadline, 13_600)
            h.power.value.onAC = false
            awake += 1
            continuous += 1
            XCTAssertEqual(try h.recovery.sweep(now: awake, consoleUID: h.uid), .waitForAC)

            // An elapsed-time gap still counts when the awake heartbeat gap is small.
            awake += 1
            continuous += 780
            h.power.value.onAC = true
            try h.pulse(awake)
            let resumed = try h.engine.heartbeat(sessionID: "app-A", now: awake, consoleUID: h.uid)
            XCTAssertEqual(resumed.remainingSeconds, 2_819)
            XCTAssertEqual(resumed.countdownDeadline, enabled.countdownDeadline)
            XCTAssertTrue(resumed.ownsSleepSetting)

            h.power.value.onAC = false
            awake += 1
            continuous += 1
            XCTAssertEqual(try h.recovery.sweep(now: awake, consoleUID: h.uid), .waitForAC)
            awake += 1
            continuous += 3_600
            h.power.value.onAC = true
            try h.pulse(awake)
            let expired = try h.engine.heartbeat(sessionID: "app-A", now: awake, consoleUID: h.uid)
            XCTAssertEqual(expired.reason, .end(.timerExpired))
            XCTAssertEqual(expired.mode, .paused)
            XCTAssertNil(expired.remainingSeconds)
            XCTAssertNil(expired.countdownDeadline)
            XCTAssertNil(try h.owned())
            XCTAssertEqual(h.power.lidOverride, false)
            XCTAssertEqual(h.power.mutations, [true, false, true, false])
        }
    }

    func testAStoppedEditCanReturnAnIdleSnapshotWithoutAnError() throws {
        try ServiceActor.sync {
            for onAC in [true, false] {
                let h = try Harness()
                h.power.value.onAC = onAC
                let previous = try h.enable()
                h.health.connected = false
                let stopped = try h.engine.execute(
                    .updatePolicy(.init(allowsBattery: true)), sessionID: "app-A", uid: h.uid, now: 101,
                    consoleUID: h.uid)
                XCTAssertTrue(stopped.isIdle)
                XCTAssertNil(stopped.lastError)
                XCTAssertEqual(stopped.reason, .end(.recoveryLost))
                XCTAssertEqual(stopped.lastStop?.generation, previous.sessionGeneration)
                XCTAssertEqual(h.power.mutations, onAC ? [true, false] : [])
            }
        }
    }

    func testIndependentRecoveryExpiresUsingContinuousTimeEvenWithFreshHeartbeats() throws {
        try ServiceActor.sync {
            var awake: TimeInterval = 100
            var continuous: TimeInterval = 5_000
            let h = try Harness(clock: { awake }, continuousClock: { continuous })
            try h.enable(.timed, minutes: 1)
            awake += 1
            continuous += 60
            XCTAssertEqual(try h.recovery.sweep(now: awake, consoleUID: h.uid), .end(.timerExpired))
            XCTAssertNil(try h.owned())
            XCTAssertEqual(h.power.lidOverride, false)
            let late = try h.engine.heartbeat(sessionID: "app-A", now: awake, consoleUID: h.uid)
            XCTAssertEqual(late.reason, .end(.timerExpired))
            XCTAssertFalse(late.ownsSleepSetting)
            XCTAssertEqual(h.power.mutations, [true, false])
        }
    }

    func testPowerOptionEditAfterSleepingPastDeadlineCannotStartAnotherHour() throws {
        try ServiceActor.sync {
            var awake: TimeInterval = 100
            var continuous: TimeInterval = 8_000
            let h = try Harness(clock: { awake }, continuousClock: { continuous })
            _ = try h.engine.execute(
                .start(
                    SessionOptions(
                        autoCloseMinutes: AutoClose(rawValue: 1)!,
                        battery: BatteryPolicy(allowsBattery: false, stopPercent: .minimum))),
                sessionID: "app-A", uid: h.uid, now: awake, consoleUID: h.uid)
            h.power.value.onAC = false
            awake += 1
            continuous += 1
            XCTAssertEqual(try h.recovery.sweep(now: awake, consoleUID: h.uid), .waitForAC)
            awake += 1
            continuous += 3_600
            h.power.value.onAC = true
            try h.pulse(awake)
            let edited = try h.engine.execute(
                .updatePolicy(BatteryPolicy(allowsBattery: false, stopPercent: .minimum)),
                sessionID: "app-A", uid: h.uid, now: 100, consoleUID: h.uid)
            XCTAssertEqual(edited.mode, .paused)
            XCTAssertEqual(edited.reason, .end(.timerExpired))
            XCTAssertEqual(h.power.mutations, [true, false])
        }
    }

    func testAutomaticWaitingUsesAwakeLivenessWithoutAUserDeadline() throws {
        try ServiceActor.sync {
            var awake: TimeInterval = 100
            var continuous: TimeInterval = 5_000
            let h = try Harness(clock: { awake }, continuousClock: { continuous })
            try h.enable()
            h.power.value.onAC = false
            awake += 1
            continuous += 1
            XCTAssertEqual(try h.recovery.sweep(now: awake, consoleUID: h.uid), .waitForAC)
            awake += 1
            continuous += 10_000
            h.power.value.onAC = true
            try h.pulse(awake)
            let resumed = try h.engine.heartbeat(sessionID: "app-A", now: awake, consoleUID: h.uid)
            XCTAssertEqual(resumed.reason, .run)
            XCTAssertTrue(resumed.recoveryHealthy)
            XCTAssertTrue(resumed.ownsSleepSetting)
            XCTAssertNil(resumed.remainingSeconds)
        }
    }

    func testTimedContractCannotDecodeAsUnlimitedWhenFieldsAreMissing() throws {
        let lease = EngineLease(
            bootID: "boot-A", sessionID: "app-A", ownerUID: 1, engine: ProcessIdentity(pid: 2, auditToken: Data()),
            now: 100, timing: try XCTUnwrap(SessionTiming(minutes: 10, startingAt: 100)),
            battery: BatteryPolicy(allowsBattery: true))
        let original = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(lease)) as? [String: Any])
        for invalid: Any? in [
            nil, [:], ["countdown": [:]], ["countdown": ["_0": ["minutes": 10]]],
            ["countdown": ["_0": ["startedAt": 100, "minutes": 0]]],
        ] {
            var json = original
            json["timing"] = invalid
            XCTAssertThrowsError(
                try JSONDecoder().decode(EngineLease.self, from: JSONSerialization.data(withJSONObject: json)))
        }
    }

    func testEditingDurationRestartsFromCurrentContinuousTime() throws {
        try ServiceActor.sync {
            var awake: TimeInterval = 100
            var continuous: TimeInterval = 5_000
            let h = try Harness(clock: { awake }, continuousClock: { continuous })
            try h.enable(.timed, minutes: 1)
            awake += 1
            continuous += 30
            try h.pulse(awake)
            let edited = try h.engine.execute(
                .setDuration(minutes: AutoClose(rawValue: 15)!), sessionID: "app-A", uid: h.uid, now: 99,
                consoleUID: h.uid)
            XCTAssertEqual(edited.remainingSeconds, 900)
            XCTAssertEqual(edited.countdownDeadline, 5_930)
            XCTAssertEqual(h.engine.activeLease?.timing.deadline, 5_930)
            awake += 1
            continuous += 20
            try h.pulse(awake)
            let powerEdited = try h.engine.execute(
                .updatePolicy(BatteryPolicy(allowsBattery: false, stopPercent: .minimum)),
                sessionID: "app-A", uid: h.uid, now: 99, consoleUID: h.uid)
            XCTAssertEqual(powerEdited.remainingSeconds, 880)
            XCTAssertEqual(powerEdited.countdownDeadline, edited.countdownDeadline)
            XCTAssertEqual(h.engine.activeLease?.timing.deadline, 5_930)
        }
    }

    func testNoAutoCloseHasNoBatteryDeadlineAcrossPowerChanges() throws {
        try ServiceActor.sync {
            var continuous: TimeInterval = 100
            let h = try Harness(continuousClock: { continuous })
            let enabled = try h.engine.execute(
                .start(
                    SessionOptions(
                        autoCloseMinutes: .never,
                        battery: BatteryPolicy(allowsBattery: true, stopPercent: .minimum))),
                sessionID: "app-A", uid: h.uid, now: 100, consoleUID: h.uid)
            XCTAssertNil(enabled.remainingSeconds)
            XCTAssertEqual(enabled.autoCloseMinutes, 0)
            h.power.value.onAC = false
            h.power.value.batteryPercent = 21
            continuous = 101
            try h.pulse(101)
            try h.engine.tick(now: 101, consoleUID: h.uid)
            XCTAssertNil(h.engine.activeLease?.timing.deadline)
            // Two hours on the continuous clock cannot invent an automatic cutoff.
            continuous += 7_200
            try h.pulse(102)
            let stillRunning = try h.engine.heartbeat(sessionID: "app-A", now: 102, consoleUID: h.uid)
            XCTAssertEqual(stillRunning.reason, .run)
            XCTAssertTrue(stillRunning.ownsSleepSetting)
            XCTAssertNil(stillRunning.remainingSeconds)

            h.power.value.onAC = true
            try h.pulse(103)
            try h.engine.tick(now: 103, consoleUID: h.uid)
            XCTAssertNil(h.engine.activeLease?.timing.deadline)
            XCTAssertEqual(try h.engine.status(now: 103).mode, .automatic)
        }
    }

    func testTimedACOnlyRestoresOnUnplugAndDoesNotRearmAfterDeadline() throws {
        try ServiceActor.sync {
            let h = try Harness()
            _ = try h.engine.execute(
                .start(
                    SessionOptions(
                        autoCloseMinutes: AutoClose(rawValue: 1)!,
                        battery: BatteryPolicy(allowsBattery: false, stopPercent: .minimum))),
                sessionID: "app-A", uid: h.uid, now: 100, consoleUID: h.uid)
            let generation = try h.owned()
            h.power.value.onAC = false
            XCTAssertEqual(try h.recovery.sweep(now: 101, consoleUID: h.uid), .waitForAC)
            XCTAssertEqual(h.power.lidOverride, false)
            XCTAssertEqual(h.engine.activeLease?.generation, generation)
            // Reconnecting within the timer resumes; unplugging again does not reset the deadline.
            h.power.value.onAC = true
            try h.pulse(102)
            XCTAssertTrue(try h.engine.heartbeat(sessionID: "app-A", now: 102, consoleUID: h.uid).ownsSleepSetting)
            h.power.value.onAC = false
            for time in 103...159 {
                try h.pulse(Double(time))
                _ = try h.engine.heartbeat(sessionID: "app-A", now: Double(time), consoleUID: h.uid)
            }
            try h.pulse(160)
            let expired = try h.engine.heartbeat(sessionID: "app-A", now: 160, consoleUID: h.uid)
            XCTAssertEqual(expired.reason, .end(.timerExpired))
            XCTAssertEqual(expired.mode, .paused)
            h.power.value.onAC = true
            try h.pulse(161)
            XCTAssertFalse(try h.engine.heartbeat(sessionID: "app-A", now: 161, consoleUID: h.uid).ownsSleepSetting)
            XCTAssertEqual(h.power.lidOverride, false)
        }
    }

    func testBatteryPreferenceChangePreservesDeadlineAndOwnedGeneration() throws {
        try ServiceActor.sync {
            let h = try Harness()
            try h.enable(.timed, minutes: 1)
            let generation = try h.owned()
            try h.pulse(105)
            let updated = try h.engine.execute(
                .updatePolicy(BatteryPolicy(allowsBattery: false, stopPercent: BatteryStopPercent(rawValue: 35)!)),
                sessionID: "app-A", uid: h.uid,
                now: 105, consoleUID: h.uid)
            XCTAssertEqual(updated.remainingSeconds, 55)
            XCTAssertEqual(updated.session?.battery.allowsBattery, false)
            XCTAssertEqual(updated.session?.battery.stopPercent.rawValue, 35)
            let live = try XCTUnwrap(h.engine.activeLease)
            var changedThreshold = live
            changedThreshold.battery = BatteryPolicy(allowsBattery: live.battery.allowsBattery, stopPercent: .minimum)
            XCTAssertFalse(live.authorizes(changedThreshold))
            XCTAssertEqual(try h.owned(), generation)
            h.power.value.onAC = false
            XCTAssertEqual(try h.recovery.sweep(now: 106, consoleUID: h.uid), .waitForAC)
            XCTAssertEqual(h.power.lidOverride, false)
            XCTAssertEqual(h.engine.activeLease?.timing.deadline, 160)
        }
    }

    func testPowerPreferenceEditCannotReviveAnExpiredSession() throws {
        try ServiceActor.sync {
            let h = try Harness()
            try h.enable(.timed, minutes: 1)
            for time in 101...159 {
                try h.pulse(Double(time))
                _ = try h.engine.heartbeat(sessionID: "app-A", now: Double(time), consoleUID: h.uid)
            }
            try h.pulse(160)
            let updated = try h.engine.execute(
                .updatePolicy(BatteryPolicy(allowsBattery: false, stopPercent: .minimum)),
                sessionID: "app-A", uid: h.uid, now: 160, consoleUID: h.uid)
            XCTAssertEqual(updated.mode, .paused)
            XCTAssertEqual(updated.reason, .end(.timerExpired))
            XCTAssertEqual(h.power.mutations, [true, false])
            XCTAssertNil(h.engine.activeLease)
        }
    }

    func testRecoveryRecordNeverRestoresRunningPermission() throws {
        try ServiceActor.sync {
            let h = try Harness()
            try h.store.withLock {
                _ = try h.store.claim(
                    EngineLease(
                        bootID: "boot-A", sessionID: "app-A",
                        ownerUID: h.uid, engine: try SystemIdentity.currentProcess(), now: 100,
                        battery: BatteryPolicy(allowsBattery: false)))
            }
            let journal = h.folder.appendingPathComponent("owned-switch")
            let data = try Data(contentsOf: journal)
            var record = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual(
                Set(record.keys), ["generation", "bootID", "engine", "activationID", "writeStage", "awakeInterval"])
            let interval = try XCTUnwrap(record.removeValue(forKey: "awakeInterval") as? [String: Any])
            XCTAssertEqual(Set(interval.keys), ["sleepTicksUpperBound"])
            XCTAssertNotNil(interval["sleepTicksUpperBound"] as? UInt64)
            // Recover the previous on-disk format during an upgrade as well.
            record.removeValue(forKey: "activationID")
            record.removeValue(forKey: "writeStage")
            try JSONSerialization.data(withJSONObject: record).write(to: journal)
            XCTAssertEqual(try h.store.recoveryWriter(bootID: "boot-A"), try SystemIdentity.currentProcess())
            XCTAssertNil(try h.store.recoveryWriter(bootID: "boot-B"))
            h.power.lidOverride = true
            h.power.value.sleepDisabled = true
            try h.engine.start()
            XCTAssertEqual(h.power.mutations, [false])
            XCTAssertNil(h.engine.activeLease)
            XCTAssertNil(try h.owned())
        }
    }

    func testOwnerReadUsesUpProofEvenWhileWaitingForAC() throws {
        try ServiceActor.sync {
            for plugged in [false, true] {
                for delay in [4.999, 5.0, 5.349] {
                    var now = 100.0
                    var afterRead = now
                    let h = try Harness(
                        clock: { now }, continuousClock: { now },
                        clientIsCurrent: { _, _ in
                            now = afterRead
                            return true
                        })
                    h.power.value.onAC = plugged
                    _ = try h.enable()
                    afterRead += delay
                    XCTAssertNoThrow(try h.engine.tick(now: now, consoleUID: h.uid))
                    XCTAssertEqual(now, afterRead)
                    let result = try h.engine.status(now: now)
                    XCTAssertEqual(result.isIdle, delay >= 5)
                    if delay >= 5 { XCTAssertEqual(result.lastStop?.reason, .recoveryLost) }
                    XCTAssertEqual(h.power.mutations, plugged ? (delay >= 5 ? [true, false] : [true]) : [])
                }
            }
        }
    }

    func testControlReadsCannotCarryTheOldDeadlineIntoAHeartbeatOrEdit() throws {
        enum Entry: CaseIterable { case tick, heartbeat, beforeEdit, proposedEdit }
        try ServiceActor.sync {
            for plugged in [false, true] {
                for entry in Entry.allCases {
                    var awake: TimeInterval = 100
                    var elapsed: TimeInterval = 100
                    let h = try Harness(clock: { awake }, continuousClock: { elapsed })
                    h.power.value.onAC = plugged
                    let options = SessionOptions(
                        autoCloseMinutes: AutoClose(rawValue: 1)!, battery: .init(allowsBattery: false))
                    let initial = try h.engine.execute(
                        .start(options), sessionID: "app-A", uid: h.uid, now: awake, consoleUID: h.uid)
                    let deadline = try XCTUnwrap(initial.countdownDeadline)
                    elapsed = deadline - 0.125
                    try h.health.confirmPower(at: elapsed)
                    h.power.onControlRead = { [unowned h] in
                        // Cross the boundary either on entry or in the second
                        // check after the proposed unlimited timer was built.
                        if entry == .proposedEdit, h.engine.activeLease?.timing != .unlimited { return }
                        elapsed = deadline
                        awake = 100.125
                    }
                    h.health.beforeArm = { XCTFail("Expired session reached approval") }
                    let reply: EngineSnapshot
                    switch entry {
                    case .tick:
                        try h.engine.tick(now: awake, consoleUID: h.uid)
                        reply = try h.engine.status(now: awake)
                    case .heartbeat:
                        reply = try h.engine.heartbeat(sessionID: "app-A", now: awake, consoleUID: h.uid)
                    case .beforeEdit, .proposedEdit:
                        reply = try h.engine.execute(
                            .setDuration(minutes: .never), sessionID: "app-A", uid: h.uid, now: awake, consoleUID: h.uid
                        )
                    }
                    XCTAssertEqual(elapsed, deadline)
                    XCTAssertTrue(reply.isIdle)
                    XCTAssertEqual(reply.lastStop?.reason, .timerExpired)
                    XCTAssertNil(reply.remainingSeconds)
                    XCTAssertFalse(h.engine.hasWork)
                    XCTAssertEqual(h.power.mutations, plugged ? [true, false] : [])
                    XCTAssertNil(try h.owned())
                }
            }
        }
    }

    func testProductionClockIsReadInsideLockInsteadOfUsingQueuedTimestamp() throws {
        try ServiceActor.sync {
            var current: TimeInterval = 100
            let h = try Harness(clock: { current })
            // A callback timestamp predates the recovery pulse by a second. It must not classify
            // that pulse as future-dated when the real clock has advanced while waiting for the lock.
            XCTAssertTrue(try h.enable(at: 99).ownsSleepSetting)
            current = 104
            try h.pulse(103)
            XCTAssertEqual(h.health.pulse?.uptime, 104)
            let healthy = try h.engine.heartbeat(sessionID: "app-A", now: 103, consoleUID: h.uid)
            XCTAssertTrue(healthy.recoveryHealthy)
            XCTAssertEqual(healthy.reason, .run)
            // A queued timer also cannot make an expired client appear fresh.
            current = 125
            XCTAssertEqual(try h.recovery.sweep(now: 105, consoleUID: h.uid), .end(.engineLost))
            XCTAssertEqual(h.power.lidOverride, false)
        }
    }

    func testAutomaticRestoresOnUnplugAndRearmsOnPlug() throws {
        try ServiceActor.sync {
            let h = try Harness()
            XCTAssertTrue(try h.enable().ownsSleepSetting)
            h.power.value.onAC = false
            XCTAssertEqual(try h.recovery.sweep(now: 101, consoleUID: h.uid), .waitForAC)
            XCTAssertEqual(h.power.lidOverride, false)
            XCTAssertNotNil(h.engine.activeLease)
            try h.engine.tick(now: 101, consoleUID: h.uid)
            h.power.value.onAC = true
            try h.pulse(102)
            try h.engine.tick(now: 102, consoleUID: h.uid)
            XCTAssertEqual(h.power.lidOverride, true)
            XCTAssertEqual(try h.owned(), h.engine.activeLease?.generation)
        }
    }

    func testModeChangesPreserveOwnedGeneration() throws {
        try ServiceActor.sync {
            let h = try Harness()
            try h.enable()
            let generation = try h.owned()
            let changed = try h.engine.execute(
                .setDuration(minutes: AutoClose(rawValue: 30)!), sessionID: "app-A", uid: h.uid, now: 101,
                consoleUID: h.uid)
            XCTAssertEqual(changed.autoCloseMinutes, 30)
            XCTAssertEqual(try h.owned(), generation)
            XCTAssertEqual(h.engine.activeLease?.generation, generation)
            XCTAssertNil(try h.recovery.sweep(now: 101, consoleUID: h.uid))
            XCTAssertEqual(h.power.lidOverride, true)
        }
    }

    func testHungEngineIsRecoveredAndCannotResurrect() throws {
        try ServiceActor.sync {
            let h = try Harness()
            try h.enable()
            XCTAssertEqual(try h.recovery.sweep(now: 108, consoleUID: h.uid), .end(.engineLost))
            XCTAssertNil(try h.owned())
            let lateReply = try h.engine.heartbeat(sessionID: "app-A", now: 109, consoleUID: h.uid)
            XCTAssertEqual(lateReply.mode, .paused)
            XCTAssertEqual(lateReply.reason, .end(.engineLost))
            XCTAssertEqual(h.power.lidOverride, false)
            XCTAssertEqual(h.power.mutations, [true, false])
        }
    }

    func testLateEngineCallbackCannotRenewBeforeWatchdogRuns() throws {
        try ServiceActor.sync {
            let h = try Harness()
            try h.enable()
            let reply = try h.engine.heartbeat(sessionID: "app-A", now: 108, consoleUID: h.uid)
            XCTAssertEqual(reply.reason, .end(.engineLost))
            XCTAssertEqual(reply.mode, .paused)
            XCTAssertEqual(h.power.lidOverride, false)
        }
    }

    func testLateClientHeartbeatCannotRenewExpiredSession() throws {
        try ServiceActor.sync {
            let h = try Harness()
            try h.enable()
            for time in 101...119 {
                try h.pulse(Double(time))
                try h.engine.tick(now: Double(time), consoleUID: h.uid)
            }
            try h.pulse(120)
            let reply = try h.engine.heartbeat(sessionID: "app-A", now: 120, consoleUID: h.uid)
            XCTAssertEqual(reply.reason, .end(.clientLost))
            XCTAssertEqual(reply.mode, .paused)
            XCTAssertEqual(h.power.lidOverride, false)
        }
    }

    func testMissingRecoveryPreventsEnableAndLossRevokes() throws {
        try ServiceActor.sync {
            let h = try Harness()
            XCTAssertThrowsError(try h.enable(at: 105))
            XCTAssertTrue(h.power.mutations.isEmpty)
            try h.pulse(105)
            try h.enable(at: 105)
            try h.engine.tick(now: 110, consoleUID: h.uid)
            XCTAssertEqual(try h.engine.status(now: 110).reason, .end(.recoveryLost))
            XCTAssertEqual(h.power.lidOverride, false)
        }
    }

    func testBatteryCutoffDoesNotAutomaticallyRearm() throws {
        try ServiceActor.sync {
            for mode in [KeepMode.automatic, .timed] {
                for threshold in [20, 35] {
                    for engineStopsFirst in [false, true] {
                        let h = try Harness()
                        h.power.value.onAC = false
                        let configured = try h.engine.execute(
                            .start(
                                SessionOptions(
                                    autoCloseMinutes: mode == .timed ? AutoClose(rawValue: 90)! : .never,
                                    battery: BatteryPolicy(
                                        allowsBattery: true, stopPercent: BatteryStopPercent(rawValue: threshold)!))),
                            sessionID: "app-A", uid: h.uid, now: 100, consoleUID: h.uid)
                        XCTAssertEqual(configured.session?.battery.stopPercent.rawValue, threshold)
                        XCTAssertEqual(configured.autoCloseMinutes, mode == .timed ? 90 : 0)
                        h.power.value.batteryPercent = threshold
                        if engineStopsFirst {
                            try h.engine.tick(now: 101, consoleUID: h.uid)
                            XCTAssertEqual(try h.engine.status(now: 101).reason, .end(.lowBattery))
                        } else {
                            XCTAssertEqual(try h.recovery.sweep(now: 101, consoleUID: h.uid), .end(.lowBattery))
                        }
                        XCTAssertFalse(h.power.lidOverride)
                        h.power.value.onAC = true
                        try h.pulse(102)
                        XCTAssertEqual(
                            try h.engine.heartbeat(sessionID: "app-A", now: 102, consoleUID: h.uid).reason,
                            .end(.lowBattery))
                        XCTAssertFalse(h.power.lidOverride)
                    }
                }
            }
        }
    }

    func testExplicitPauseAndDisconnectRestore() throws {
        try ServiceActor.sync {
            let h = try Harness()
            try h.enable()
            let paused = try h.engine.pause(sessionID: "app-A", now: 101)
            XCTAssertFalse(paused.ownsSleepSetting)
            XCTAssertEqual(h.power.lidOverride, false)
            try h.pulse(102)
            try h.enable(at: 102)
            XCTAssertTrue(h.engine.disconnect(sessionID: "app-A"))
            XCTAssertNil(try h.owned())
            XCTAssertEqual(h.power.lidOverride, false)
        }
    }

    func testOtherUsersAndSessionsCannotControlActiveMode() throws {
        try ServiceActor.sync {
            let h = try Harness()
            XCTAssertThrowsError(
                try h.engine.execute(
                    .start(
                        SessionOptions(
                            autoCloseMinutes: .never,
                            battery: BatteryPolicy(allowsBattery: false, stopPercent: .minimum))),
                    sessionID: "other", uid: h.uid + 1, now: 100, consoleUID: h.uid))
            try h.enable()
            XCTAssertThrowsError(
                try h.engine.execute(
                    .setDuration(minutes: AutoClose(rawValue: 30)!), sessionID: "app-B", uid: h.uid, now: 101,
                    consoleUID: h.uid)
            ) { error in
                XCTAssertEqual(error.localizedDescription, "另一个 LidKeep 正在运行，请先关闭它。")
            }
            XCTAssertThrowsError(try h.engine.pause(sessionID: "app-B", now: 101))
            XCTAssertFalse(h.engine.disconnect(sessionID: "app-B"))
            XCTAssertEqual(h.power.lidOverride, true)
            XCTAssertEqual(try h.recovery.sweep(now: 102, consoleUID: h.uid + 1), .end(.clientLost))
            XCTAssertEqual(h.power.lidOverride, false)
        }
    }

    func testDoesNotModifyUnownedExternalSettingOrUnknownState() throws {
        try ServiceActor.sync {
            for state in [true, nil] as [Bool?] {
                let h = try Harness()
                h.power.value.sleepDisabled = state
                XCTAssertThrowsError(try h.enable())
                try h.pulse(101)
                _ = try h.engine.pause(sessionID: nil, now: 101)
                XCTAssertTrue(h.power.mutations.isEmpty)
                XCTAssertEqual(h.power.value.sleepDisabled, state)
            }
        }
    }

    func testExternalOverrideEndsSessionWithoutASecondEnable() throws {
        try ServiceActor.sync {
            for recoveryFirst in [false, true] {
                let h = try Harness()
                try h.enable()
                h.power.value.lidClosed = true
                h.power.value.sleepDisabled = false
                if recoveryFirst {
                    XCTAssertEqual(try h.recovery.sweep(now: 101, consoleUID: h.uid), .end(.externalSetting))
                }
                try h.engine.tick(now: 101, consoleUID: h.uid)
                try h.pulse(102)
                XCTAssertEqual(h.store.lastStop()?.reason, .externalSetting)
                XCTAssertNil(h.engine.activeLease)
                XCTAssertNil(h.recovery.activeLease)
                XCTAssertNil(try h.owned())
                XCTAssertFalse(h.power.lidOverride)
                XCTAssertEqual(h.power.mutations.filter { $0 }, [true])
            }
        }
    }

    func testPartialEnableFailureRollsBack() throws {
        try ServiceActor.sync {
            let h = try Harness()
            h.power.failEnableAfterApplying = true
            XCTAssertThrowsError(try h.enable())
            XCTAssertEqual(h.power.lidOverride, false)
            XCTAssertNil(try h.owned())
            XCTAssertEqual(h.power.mutations, [true, false])
        }
    }

    func testFailedRestoreRetainsMarkerUntilIndependentRetrySucceeds() throws {
        try ServiceActor.sync {
            let h = try Harness()
            try h.enable()
            h.power.failDisable = true
            XCTAssertThrowsError(try h.engine.pause(sessionID: "app-A", now: 101))
            XCTAssertNotNil(try h.owned())
            XCTAssertNil(h.engine.activeLease)  // Permission is gone; recovery identity remains durable.
            XCTAssertEqual(try h.store.recoveryWriter(bootID: "boot-A")?.pid, getpid())
            XCTAssertThrowsError(try h.pulse(102))
            XCTAssertNotNil(try h.owned())
            h.power.failDisable = false
            XCTAssertEqual(try h.recovery.sweep(now: 103, consoleUID: h.uid), .end(.paused))
            XCTAssertNil(try h.owned())
            XCTAssertEqual(h.power.lidOverride, false)
        }
    }

    func testCorruptRecoveryRecordAndRebootRecoverOwnedSetting() throws {
        try ServiceActor.sync {
            let h = try Harness()
            try h.enable()
            try Data("truncated".utf8).write(to: h.folder.appendingPathComponent("owned-switch"))
            XCTAssertEqual(try h.recovery.sweep(now: 101, consoleUID: h.uid), .end(.clientLost))
            XCTAssertEqual(h.power.lidOverride, false)
            // Deliver Recovery's stop before starting the fresh session used
            // to exercise the reboot path.
            try h.engine.tick(now: 101, consoleUID: h.uid)
            XCTAssertNil(h.engine.activeLease)
            try h.pulse(101)
            XCTAssertTrue(try h.enable(at: 101).keepAwakeApplied)
            XCTAssertNotNil(try h.owned())
            let newBoot = RecoveryController(store: h.store, power: h.power, bootID: "boot-B", continuousClock: nil)
            try newBoot.start()
            XCTAssertEqual(h.store.lastStop()?.reason, .recoveryLost)
            XCTAssertNil(try h.owned())
            XCTAssertEqual(h.power.lidOverride, false)
        }
    }

    func testEngineRestartRestoresBeforeAcceptingRequests() throws {
        try ServiceActor.sync {
            let h = try Harness()
            try h.enable()
            @ServiceActor func makeRestartedEngine() -> EngineController {
                EngineController(
                    store: h.store, power: h.power, bootID: "boot-A", continuousClock: nil,
                    clientIsCurrent: { _, _ in true }, recoveryPulse: { h.health.pulse },
                    revokeRecovery: { h.recovery.revoke($0, reason: $1) },
                    armRecovery: { admission, reply in
                        reply(
                            Result {
                                try h.recovery.authorize(admission, now: admission.lease.enginePulse, consoleUID: h.uid)
                            })
                    },
                    makeSessionGuardian: { _ in FakeSessionGuard() })
            }
            let restarted = makeRestartedEngine()
            try restarted.start()
            XCTAssertEqual(try restarted.status(now: 101).reason, .end(.engineLost))
            XCTAssertNil(try h.owned())
            XCTAssertEqual(h.power.lidOverride, false)
            let previous = h.store.lastStop()
            XCTAssertEqual(previous?.reason, .engineLost)
            let later = makeRestartedEngine()
            try later.start()
            let idle = try later.status(now: 102)
            XCTAssertEqual(idle.reason, .end(.paused))
            XCTAssertEqual(idle.lastStop?.generation, previous?.generation)
            XCTAssertEqual(idle.lastStop?.reason, .engineLost)
            XCTAssertFalse(idle.ownsSleepSetting)
        }
    }
}
