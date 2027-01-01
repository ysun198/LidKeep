import Darwin
import LidKeepCore
import XCTest

@testable import LidKeepSystem

final class RecoveryStateTests: XCTestCase {
    func testOnlyTheCurrentEditCanRetireItsPredecessor() throws {
        try ServiceActor.sync {
            let h = try Harness()
            try h.enable()
            let active = try XCTUnwrap(h.engine.activeLease)
            var proposal = active
            proposal.battery = BatteryPolicy(allowsBattery: true)
            let request = try h.admission(for: proposal, at: 101)
            let edit = try XCTUnwrap(request.editID)
            let sameSettings = try h.admission(for: proposal, at: 101)
            let different = try XCTUnwrap(sameSettings.editID)
            XCTAssertNotEqual(edit, different)
            let roundTrip = try JSONDecoder().decode(RecoveryAdmission.self, from: JSONEncoder().encode(request))
            XCTAssertEqual(roundTrip.editID, edit)
            let unmarked = RecoveryAdmission(
                lease: proposal, activationID: request.activationID, deadline: request.deadline)
            XCTAssertThrowsError(try h.recovery.authorize(unmarked, now: 101, consoleUID: h.uid))
            XCTAssertThrowsError(try h.store.commitEdit(edit))
            try h.store.withLock { try h.store.commitEdit(different) }
            XCTAssertThrowsError(try h.recovery.authorize(sameSettings, now: 101, consoleUID: h.uid))
            XCTAssertTrue(try h.recovery.authorize(roundTrip, now: 101, consoleUID: h.uid))
            XCTAssertThrowsError(try h.recovery.receiveHeartbeat(proposal, now: 101, consoleUID: h.uid))
            try h.recovery.receiveHeartbeat(active, now: 101, consoleUID: h.uid)
            XCTAssertEqual(h.recovery.activeLease, active)
            XCTAssertThrowsError(try h.recovery.authorize(request, now: 101, consoleUID: h.uid))
            try h.store.withLock { try h.store.commitEdit(edit) }
            try h.recovery.receiveHeartbeat(proposal, now: 101, consoleUID: h.uid)
            XCTAssertThrowsError(try h.recovery.authorize(request, now: 101, consoleUID: h.uid))
            h.power.value.onAC = false
            XCTAssertNil(try h.recovery.sweep(now: 101, consoleUID: h.uid))
            XCTAssertEqual(h.power.mutations, [true])
            _ = try h.engine.pause(sessionID: nil, now: 102)
        }
    }

    func testProgressCrossingCommitCanOnlyAdvanceTheCommittedPolicy() throws {
        try ServiceActor.sync {
            let h = try Harness()
            try h.enable(.timed, minutes: 1)
            var oldStream = try XCTUnwrap(h.engine.activeLease)
            var proposal = oldStream
            proposal.timing = .unlimited
            let request = try h.admission(for: proposal, at: 101)
            XCTAssertTrue(try h.recovery.authorize(request, now: 101, consoleUID: h.uid))
            oldStream.enginePulse = 102
            try h.recovery.receiveProgress(oldStream, now: 102, consoleUID: h.uid) { true }
            XCTAssertEqual(h.recovery.activeLease, oldStream)
            try h.store.withLock { try h.store.commitEdit(XCTUnwrap(request.editID)) }
            oldStream.enginePulse = 103
            try h.recovery.receiveProgress(oldStream, now: 103, consoleUID: h.uid) { true }
            XCTAssertEqual(h.recovery.activeLease?.timing, .unlimited)
            XCTAssertEqual(h.recovery.activeLease?.enginePulse, 103)
            _ = try h.engine.pause(sessionID: nil, now: 103)
        }
    }

    func testCommittedEditAndUnconfirmedEditStayDistinctEvenWhenTheLockIsBusy() throws {
        try ServiceActor.sync {
            enum Publication { case beforeRead, duringRead, absent }
            for phase in [Publication.beforeRead, .duringRead, .absent] {
                let committed = phase != .absent
                var stopped: [Int32] = []
                var elapsed: TimeInterval = 100
                let h = try Harness(
                    continuousClock: { elapsed }, stopWriter: { stopped.append($0.pid) })
                try h.enable(.timed, minutes: 1)
                var proposal = try XCTUnwrap(h.engine.activeLease)
                proposal.timing = .unlimited
                elapsed = 159.75
                let request = try h.admission(for: proposal, at: 101)
                XCTAssertTrue(try h.recovery.authorize(request, now: 101, consoleUID: h.uid))
                let edit = try XCTUnwrap(request.editID)
                try h.store.withLock {
                    if phase == .beforeRead { try h.store.commitEdit(edit) }
                    h.power.onControlRead = { [unowned h] in
                        h.power.onControlRead = nil
                        if phase == .duringRead {
                            do { try h.store.commitEdit(edit) } catch { XCTFail(String(describing: error)) }
                        }
                        elapsed = 160
                    }
                    XCTAssertThrowsError(try h.recovery.sweep(now: 101.25, consoleUID: h.uid))
                }
                XCTAssertNil(h.power.onControlRead)
                XCTAssertEqual(stopped, committed ? [] : [proposal.engine.pid])
                XCTAssertEqual(
                    try h.recovery.sweep(now: 101.25, consoleUID: h.uid), committed ? nil : .end(.timerExpired))
                XCTAssertEqual(h.power.lidOverride, committed)
                _ = try h.engine.pause(sessionID: nil, now: 102)
            }
        }
    }

    func testWaitingSessionCanAdmitBatteryEditAcrossIndependentInspections() throws {
        try ServiceActor.sync {
            let h = try Harness(independentRecoveryPower: true)
            let sensor = try XCTUnwrap(h.recoveryPower)
            h.power.value.onAC = false
            sensor.reading.onAC = false
            let initial = try h.enable()
            XCTAssertEqual(initial.reason, .waitForAC)
            var inspections = 0
            h.guardians.onReady = { [unowned h] in
                let marker = try XCTUnwrap(h.store.switchDuty())
                for _ in 0..<3 {
                    inspections += 1
                    XCTAssertNil(try h.recovery.sweep(now: 101, consoleUID: h.uid))
                    XCTAssertEqual(try h.store.switchDuty(), marker)
                    XCTAssertEqual(h.recovery.activeLease?.battery.allowsBattery, false)
                    XCTAssertTrue(h.power.mutations.isEmpty)
                }
            }
            let updated = try h.engine.execute(
                .updatePolicy(.init(allowsBattery: true)), sessionID: "app-A", uid: h.uid, now: 101,
                consoleUID: h.uid)
            XCTAssertEqual(inspections, 3)
            XCTAssertEqual(updated.sessionGeneration, initial.sessionGeneration)
            XCTAssertTrue(updated.keepAwakeApplied)
            XCTAssertEqual(h.recovery.activeLease?.battery.allowsBattery, true)
            XCTAssertEqual(h.power.mutations, [true])
            _ = try h.engine.pause(sessionID: nil, now: 102)
            XCTAssertEqual(h.power.mutations, [true, false])
        }
    }

    func testObservedReservationSchedulesItsOwnDeadlineBeforeAndAfterApproval() throws {
        try ServiceActor.sync {
            for approved in [false, true] {
                var elapsed: TimeInterval = 400
                let h = try Harness(continuousClock: { elapsed })
                let lease = EngineLease(
                    bootID: "boot-A", sessionID: "app-A", ownerUID: h.uid, engine: try SystemIdentity.currentProcess(),
                    now: 100, battery: .init(allowsBattery: true))
                let deadline = ControlDeadline(startingAt: elapsed, within: 0.75)
                try h.store.claim(lease, deadline: deadline)
                if approved { try h.arm(lease, at: 100) }
                for offset in [0.0, 0.25, 0.5] {
                    elapsed = 400 + offset
                    XCTAssertNil(try h.recovery.sweep(now: 100 + offset, consoleUID: h.uid))
                    XCTAssertEqual(
                        h.recovery.nextCheckDelay(now: 100 + offset, continuousNow: elapsed), 0.75 - offset)
                    XCTAssertEqual(try h.owned(), lease.generation)
                    XCTAssertEqual(h.recovery.activeLease != nil, approved)
                }
                elapsed = 400.75
                XCTAssertEqual(h.recovery.nextCheckDelay(now: 100.75, continuousNow: elapsed), 0)
                XCTAssertEqual(try h.recovery.sweep(now: 100.75, consoleUID: h.uid), .end(.engineLost))
                XCTAssertNil(try h.owned())
                XCTAssertNil(h.recovery.nextCheckDelay(now: 100.75, continuousNow: elapsed))
                XCTAssertTrue(h.power.mutations.isEmpty)
                XCTAssertEqual(h.power.sleepRequests, 0)
            }
        }
    }

    func testUnrelatedCleanupCannotPostponeAWaitingSessionsLeaseDeadline() throws {
        try ServiceActor.sync {
            let h = try Harness()
            h.power.value.onAC = false
            try h.enable()
            let expiry = 100 + Configuration.engineTimeout
            h.recovery.revoke("prior-session", reason: .paused)
            XCTAssertEqual(h.recovery.nextCheckDelay(now: expiry - 0.125, continuousNow: expiry - 0.125), 0.125)
            try h.recovery.sweep(now: expiry, consoleUID: h.uid)
            XCTAssertEqual(h.recovery.revocation?.reason, .engineLost)
            XCTAssertNil(h.recovery.nextCheckDelay(now: expiry, continuousNow: expiry))
            XCTAssertTrue(h.power.mutations.isEmpty)
        }
    }

    func testWaitingPolicyDoesNotMaskATerminalDecisionDuringAnEdit() throws {
        try ServiceActor.sync {
            for cause in [StopReason.timerExpired, .thermal, .clientLost, .paused] {
                var elapsed: TimeInterval = 100
                let h = try Harness(continuousClock: { elapsed }, independentRecoveryPower: true)
                let sensor = try XCTUnwrap(h.recoveryPower)
                h.power.value.onAC = false
                sensor.reading.onAC = false
                let options = SessionOptions(
                    autoCloseMinutes: AutoClose(rawValue: 1)!, battery: .init(allowsBattery: false))
                let initial = try h.engine.execute(
                    .start(options), sessionID: "app-A", uid: h.uid, now: 100, consoleUID: h.uid)
                let generation = try XCTUnwrap(initial.sessionGeneration)
                elapsed = 159
                try h.health.confirmPower(at: elapsed)
                var inspected = false
                h.guardians.onReady = { [unowned h] in
                    XCTAssertNil(try h.recovery.sweep(now: 101, consoleUID: h.uid))
                    XCTAssertEqual(h.recovery.nextCheckDelay(now: 101, continuousNow: elapsed), 1)
                    if cause == .timerExpired { elapsed = 160 }
                    if cause == .thermal { sensor.reading.thermal = .serious }
                    if cause == .paused { h.recovery.revoke(generation, reason: cause) }
                    let user = cause == .clientLost ? nil : h.uid
                    XCTAssertEqual(try h.recovery.sweep(now: 101, consoleUID: user), .end(cause))
                    inspected = true
                }
                XCTAssertThrowsError(
                    try h.engine.execute(
                        .updatePolicy(.init(allowsBattery: true)), sessionID: "app-A", uid: h.uid, now: 101,
                        consoleUID: h.uid))
                XCTAssertTrue(inspected)
                XCTAssertNil(h.recovery.activeLease)
                XCTAssertEqual(h.recovery.revocation?.reason, cause)
                XCTAssertEqual(h.store.lastStop()?.reason, cause)
                XCTAssertTrue(h.power.mutations.isEmpty)
                XCTAssertNil(try h.owned())
            }
        }
    }

    func testReservationDeadlineStopsGoverningAfterTheWriteStarts() throws {
        try ServiceActor.sync {
            let h = try Harness()
            let options = SessionOptions(autoCloseMinutes: .never, battery: .init(allowsBattery: true))
            let request = try EngineRequest(
                .start(options), target: XCTUnwrap(h.engine.controlTarget), issuedAt: 100, within: 0.75)
            var reply: Result<EngineSnapshot, Error>?
            h.engine.execute(
                request, sessionID: "app-A", uid: h.uid, now: 100,
                consoleUID: h.consoleUser, isCurrent: { true }, reply: { reply = $0 })
            let active = try XCTUnwrap(reply).get()
            XCTAssertTrue(active.keepAwakeApplied)
            // A durable write intent is conclusive even while its writer holds
            // the transaction lock. An expired reservation must not spin a timer.
            try h.store.withLock {
                XCTAssertThrowsError(try h.recovery.sweep(now: 101, consoleUID: h.uid))
                XCTAssertEqual(h.recovery.nextCheckDelay(now: 101, continuousNow: 101), Configuration.engineTimeout - 1)
            }
            XCTAssertNil(try h.recovery.sweep(now: 101, consoleUID: h.uid))
            XCTAssertEqual(h.recovery.activeLease?.generation, active.sessionGeneration)
            XCTAssertEqual(h.recovery.nextCheckDelay(now: 101, continuousNow: 101), Configuration.engineTimeout - 1)
            XCTAssertEqual(h.power.mutations, [true])
            _ = try h.engine.pause(sessionID: nil, now: 101)
        }
    }

    func testAProposedReservationDoesNotClaimAnExternalSettingWhenItDisappears() throws {
        try ServiceActor.sync {
            let h = try Harness()
            let lease = EngineLease(
                bootID: "boot-A", sessionID: "app-A", ownerUID: h.uid, engine: try SystemIdentity.currentProcess(),
                now: 100, battery: .init(allowsBattery: true))
            try h.store.claim(lease, deadline: .init(startingAt: 100))
            XCTAssertNil(try h.recovery.sweep(now: 100, consoleUID: h.uid))
            try h.store.releaseOwnership()
            h.power.value.sleepDisabled = true
            h.power.lidOverride = true
            XCTAssertNil(try h.recovery.sweep(now: 101, consoleUID: h.uid))
            XCTAssertNil(h.recovery.nextCheckDelay(now: 101, continuousNow: 101))
            XCTAssertTrue(h.power.mutations.isEmpty)
            XCTAssertTrue(h.power.lidOverride)
            XCTAssertEqual(h.power.sleepRequests, 0)
        }
    }

    func testRecoveryUsesTimeAfterTheControlReadForBothWaitingAndAppliedLeases() throws {
        try ServiceActor.sync {
            for pluggedIn in [true, false] {
                var now: TimeInterval = 100
                let h = try Harness(clock: { now }, continuousClock: { now + 400 })
                h.power.value.onAC = pluggedIn
                try h.enable()
                h.power.onControlRead = { now = 100 + Configuration.engineTimeout }
                try h.recovery.sweep(now: now, consoleUID: h.uid)
                XCTAssertNil(h.recovery.activeLease)
                XCTAssertEqual(h.recovery.revocation?.reason, .engineLost)
                XCTAssertNil(try h.owned())
                XCTAssertEqual(h.power.mutations, pluggedIn ? [true, false] : [])
            }
        }
    }

    func testFutureCountdownCannotIncreaseTheAuthorizedDuration() throws {
        try ServiceActor.sync {
            let h = try Harness()
            try h.enable(.timed, minutes: 1)
            var future = try XCTUnwrap(h.engine.activeLease)
            future.timing = try XCTUnwrap(SessionTiming(minutes: 1, startingAt: 102))
            XCTAssertThrowsError(try h.arm(future, at: 101))
            XCTAssertNil(h.recovery.activeLease)
            try h.recovery.sweep(now: 101, consoleUID: h.uid)
            XCTAssertEqual(h.power.mutations, [true, false])
            XCTAssertNil(try h.owned())
        }
    }

    func testSettledActivationCanOnlyFinishAnEditOfTheStillLiveSession() throws {
        try ServiceActor.sync {
            let h = try Harness()
            try h.enable()
            let lease = try XCTUnwrap(h.engine.activeLease)
            let original = try h.admission(for: lease, at: 101)
            let id = try XCTUnwrap(original.activationID)
            h.power.value.onAC = false
            try h.engine.tick(now: 101, consoleUID: h.uid)
            try h.recovery.sweep(now: 101, consoleUID: h.uid)
            XCTAssertNil(try h.owned())
            h.power.value.onAC = true
            let unrelated = RecoveryAdmission(lease: lease, activationID: UUID(), deadline: original.deadline)
            XCTAssertThrowsError(try h.recovery.authorize(unrelated, now: 101, consoleUID: h.uid))
            let other = EngineLease(
                bootID: lease.bootID, sessionID: lease.sessionID, ownerUID: h.uid,
                engine: lease.engine, now: 101, battery: lease.battery)
            let replacement = RecoveryAdmission(lease: other, activationID: id, deadline: original.deadline)
            XCTAssertThrowsError(try h.recovery.authorize(replacement, now: 101, consoleUID: h.uid))
            XCTAssertFalse(try h.recovery.authorize(original, now: 101, consoleUID: h.uid))
            // A later edit cannot reuse the settled proof. The previous
            // acknowledgement only committed a waiting contract.
            XCTAssertThrowsError(try h.recovery.authorize(original, now: 101, consoleUID: h.uid))
            let abandoned = try h.store.withLock {
                let reservation = try h.store.claim(lease, deadline: original.deadline)
                try h.store.completeOwnership(.waitingForAC, activationID: reservation)
                return RecoveryAdmission(lease: lease, activationID: reservation, deadline: original.deadline)
            }
            XCTAssertThrowsError(try h.recovery.authorize(abandoned, now: 101, consoleUID: h.uid))
            h.recovery.revoke(lease.generation, reason: .paused)
            XCTAssertThrowsError(try h.recovery.authorize(original, now: 101, consoleUID: h.uid))
            XCTAssertNil(h.recovery.activeLease)
            let fresh = RecoveryController(store: h.store, power: h.power, bootID: lease.bootID, continuousClock: nil)
            try fresh.start()
            XCTAssertThrowsError(try fresh.authorize(original, now: 101, consoleUID: h.uid))
            XCTAssertNil(fresh.activeLease)
            XCTAssertEqual(h.power.mutations, [true, false])
        }
    }

    func testACReturningDuringWaitingAdmissionCannotGrantAnUnjournaledWrite() throws {
        try ServiceActor.sync {
            let h = try Harness()
            h.power.value.onAC = false
            try h.enable()
            let waiting = try XCTUnwrap(h.engine.activeLease)
            let admission = try h.admission(for: waiting, at: 101)
            XCTAssertNil(admission.activationID)
            h.power.value.onAC = true
            XCTAssertFalse(try h.recovery.authorize(admission, now: 101, consoleUID: h.uid))
            XCTAssertEqual(h.recovery.activeLease?.generation, waiting.generation)
            XCTAssertNil(try h.owned())
            try h.engine.tick(now: 101, consoleUID: h.uid)
            XCTAssertEqual(try h.owned(), waiting.generation)
            XCTAssertEqual(h.power.mutations, [true])
        }
    }

    func testLosingTheDesktopRevokesAnExistingSessionBeforeItCanReattach() throws {
        try ServiceActor.sync {
            for waitingForPower in [false, true] {
                let h = try Harness()
                var desktop = ApplicationLifetime()
                XCTAssertTrue(desktop.attach("app", uid: h.uid, consoleUID: h.uid, allowsControl: true, revision: 1))
                if waitingForPower {
                    h.power.value.onAC = false
                    h.power.value.batteryPercent = 80
                }
                try h.enable()
                let old = try XCTUnwrap(h.recovery.activeLease)

                let lostAccess = desktop.access(for: h.uid, connected: { $0 != "app" })
                XCTAssertEqual(h.recovery.checkDesktopAccess(lostAccess), .absent)
                XCTAssertNil(h.recovery.activeLease)
                XCTAssertEqual(h.recovery.revocation?.generation, old.generation)
                XCTAssertEqual(h.recovery.revocation?.reason, .clientLost)

                XCTAssertTrue(desktop.attach("new", uid: h.uid, consoleUID: h.uid, allowsControl: true, revision: 1))
                XCTAssertEqual(desktop.disconnect("app"), .none)
                XCTAssertEqual(
                    h.recovery.checkControlAccess(desktop.access(for: h.uid), assertions: .observed([])),
                    .available)
                XCTAssertThrowsError(try h.recovery.receiveHeartbeat(old, now: 101, consoleUID: h.uid))
                XCTAssertThrowsError(try h.arm(old, at: 101))
                try h.recovery.sweep(now: 101, consoleUID: h.uid)
                XCTAssertFalse(h.power.lidOverride)
                XCTAssertNil(try h.owned())
                if !waitingForPower {
                    XCTAssertEqual(h.store.lastStop()?.reason, .clientLost)
                    XCTAssertEqual(h.power.mutations, [true, false])
                }
            }
        }
    }

    func testBusyRecoveryDoesNotFenceAWriterAfterItsActivationWasSettled() throws {
        try ServiceActor.sync {
            var stopped: [ProcessIdentity] = []
            let h = try Harness(stopWriter: { stopped.append($0) })
            try h.enable()
            _ = try h.engine.pause(sessionID: "app-A", now: 101)
            XCTAssertNil(try h.owned())
            XCTAssertFalse(h.power.lidOverride)

            try h.store.withLock {
                XCTAssertThrowsError(try h.recovery.restoreOwnedSetting(reason: .systemSleep))
                XCTAssertTrue(stopped.isEmpty)
                // Another program can gain control once the original release completes.
                h.power.value.sleepDisabled = true
                h.power.lidOverride = true
                XCTAssertThrowsError(try h.recovery.sweep(now: 102, consoleUID: h.uid))
                XCTAssertTrue(stopped.isEmpty)
            }
            try h.recovery.sweep(now: 103, consoleUID: h.uid)
            XCTAssertTrue(h.power.lidOverride)
            XCTAssertEqual(h.power.mutations, [true, false])
        }
    }

    func testStartupRejectsArmAndFencesPreviousWriterBeforeRecovery() throws {
        try ServiceActor.sync {
            let h = try Harness()
            try h.enable()
            let old = try XCTUnwrap(h.engine.activeLease)
            var stopped: [Int32] = []
            let restarted = RecoveryController(
                store: h.store, power: h.power, bootID: "boot-A",
                continuousClock: nil, stopWriter: { stopped.append($0.pid) })
            XCTAssertThrowsError(try restarted.authorize(h.admission(for: old, at: 100), now: 100, consoleUID: h.uid))
            XCTAssertEqual(h.power.mutations, [true])
            try restarted.start()
            XCTAssertEqual(stopped, [old.engine.pid])
            XCTAssertFalse(h.power.lidOverride)
            XCTAssertNil(try h.owned())
            XCTAssertNil(restarted.activeLease)
            XCTAssertEqual(h.store.lastStop()?.reason, .recoveryLost)
            XCTAssertNil(restarted.nextCheckDelay(now: 100, continuousNow: 100))
        }
    }

    func testEditCannotRelaxAnAlreadyTerminalContractAtRecovery() throws {
        try ServiceActor.sync {
            for reason in [StopReason.timerExpired, .lowBattery] {
                for arming in [false, true] {
                    var continuous: TimeInterval = 100
                    let h = try Harness(continuousClock: { continuous })
                    _ = try h.engine.execute(
                        .start(
                            SessionOptions(
                                autoCloseMinutes: AutoClose(rawValue: 1)!,
                                battery: BatteryPolicy(
                                    allowsBattery: true, stopPercent: BatteryStopPercent(rawValue: 50)!))),
                        sessionID: "app-A", uid: h.uid, now: 100, consoleUID: h.uid)
                    var edited = try XCTUnwrap(h.recovery.activeLease)
                    if reason == .timerExpired {
                        continuous = 160
                    } else {
                        h.power.value.onAC = false
                        h.power.value.batteryPercent = 50
                    }
                    edited.timing = .unlimited
                    edited.battery = BatteryPolicy(allowsBattery: true, stopPercent: BatteryStopPercent(rawValue: 20)!)
                    edited.clientPulse = 101
                    edited.enginePulse = 101
                    XCTAssertThrowsError(
                        try {
                            if arming {
                                try h.arm(edited, at: 101)
                            } else {
                                try h.recovery.receiveHeartbeat(edited, now: 101, consoleUID: h.uid)
                            }
                        }())
                    XCTAssertEqual(h.recovery.revocation?.reason, reason)
                    XCTAssertEqual(try h.recovery.sweep(now: 101, consoleUID: h.uid), .end(reason))
                    XCTAssertNil(h.recovery.activeLease)
                    XCTAssertEqual(h.power.mutations, [true, false])
                }
            }
        }
    }

    func testStartupFenceFailureCannotBeSkippedByScheduledRetry() throws {
        try ServiceActor.sync {
            let h = try Harness()
            try h.enable()
            var attempts = 0
            let restarted = RecoveryController(
                store: h.store, power: h.power, bootID: "boot-A", continuousClock: nil,
                stopWriter: { _ in
                    attempts += 1
                    if attempts < 3 { throw ServiceError("simulated fence failure") }
                })
            XCTAssertThrowsError(try restarted.start())
            XCTAssertThrowsError(try restarted.sweep(now: 102, consoleUID: h.uid))
            XCTAssertFalse(restarted.canAuthorize)
            XCTAssertTrue(h.power.lidOverride)
            XCTAssertNotNil(try h.owned())
            XCTAssertEqual(try restarted.sweep(now: 104, consoleUID: h.uid), .end(.recoveryLost))
            XCTAssertTrue(restarted.canAuthorize)
            XCTAssertEqual(attempts, 3)
            XCTAssertEqual(h.power.mutations, [true, false])
        }
    }

    func testSleepAndRetirementDuringUnfinishedStartupCannotSkipTheWriterFence() throws {
        try ServiceActor.sync {
            let h = try Harness()
            try h.enable(.timed)
            var releaseFence = false
            let restarted = RecoveryController(
                store: h.store, power: h.power, bootID: "boot-A", clock: { 102 }, continuousClock: { 102 },
                stopWriter: { _ in if !releaseFence { throw ServiceError("unavailable") } })
            XCTAssertThrowsError(try restarted.start())
            XCTAssertThrowsError(try restarted.restoreOwnedSetting(reason: .systemSleep))
            XCTAssertThrowsError(try restarted.retire())
            XCTAssertThrowsError(try restarted.sweep(now: 102, consoleUID: h.uid))
            XCTAssertEqual(h.power.mutations, [true])
            XCTAssertNotNil(try h.owned())
            releaseFence = true
            try restarted.retire()
            XCTAssertFalse(restarted.canAuthorize)
            XCTAssertEqual(h.power.mutations, [true, false])
            XCTAssertNil(try h.owned())
        }
    }

    func testRevokedGenerationCannotReturnAfterHistoryTrimmingOrRestoration() throws {
        try ServiceActor.sync {
            let h = try Harness()
            try h.enable()
            let old = try XCTUnwrap(h.engine.activeLease)
            h.recovery.revoke(old.generation, reason: .thermal)
            for index in 0..<12 { h.recovery.revoke("unrelated-\(index)", reason: .paused) }
            XCTAssertEqual(h.recovery.revocation?.generation, old.generation)
            XCTAssertEqual(h.recovery.revocation?.reason, .thermal)
            XCTAssertThrowsError(try h.arm(old, at: 100))
            try h.recovery.sweep(now: 100, consoleUID: h.uid)
            XCTAssertEqual(h.store.lastStop()?.reason, .thermal)
            XCTAssertFalse(h.power.lidOverride)
            for index in 12..<24 { h.recovery.revoke("unrelated-\(index)", reason: .paused) }
            try h.recovery.sweep(now: 100, consoleUID: h.uid)
            try h.store.claim(old)
            XCTAssertThrowsError(try h.arm(old, at: 100))
            XCTAssertNil(h.recovery.activeLease)
            try h.store.releaseOwnership()
            let fresh = EngineLease(
                bootID: old.bootID, sessionID: old.sessionID, ownerUID: old.ownerUID,
                engine: old.engine, now: 100, battery: old.battery)
            try h.store.claim(fresh, deadline: ControlDeadline(startingAt: 100))
            try h.arm(fresh, at: 100)
            XCTAssertEqual(h.recovery.activeLease?.generation, fresh.generation)
            XCTAssertEqual(h.power.mutations, [true, false])
        }
    }

    func testRearmingMayEditPolicyButCannotReplaceSessionIdentity() throws {
        try ServiceActor.sync {
            let h = try Harness()
            try h.enable()
            let original = try XCTUnwrap(h.recovery.activeLease)
            let encoded = try XCTUnwrap(
                JSONSerialization.jsonObject(with: JSONEncoder().encode(original)) as? [String: Any])
            for (field, value): (String, Any) in [
                ("ownerUID", original.ownerUID + 1), ("sessionID", "another-client"),
                ("bootID", "another-boot"), ("generation", UUID().uuidString),
            ] {
                var changed = encoded
                changed[field] = value
                let incoming = try JSONDecoder().decode(
                    EngineLease.self, from: JSONSerialization.data(withJSONObject: changed))
                XCTAssertThrowsError(
                    try h.arm(incoming, at: 100))
                XCTAssertEqual(h.recovery.activeLease, original)
            }
            var edited = original
            edited.timing = try XCTUnwrap(SessionTiming(minutes: 60, startingAt: 100))
            edited.battery = BatteryPolicy(allowsBattery: true)
            let request = try h.admission(for: edited, at: 100)
            _ = try h.recovery.authorize(request, now: 100, consoleUID: h.uid)
            XCTAssertEqual(h.recovery.activeLease, original)
            try h.store.withLock { try h.store.commitEdit(XCTUnwrap(request.editID)) }
            XCTAssertEqual(h.recovery.activeLease, edited)
        }
    }

    func testMissingJournalDoesNotReplaceFirstStopReasonDuringRetry() throws {
        try ServiceActor.sync {
            let h = try Harness()
            try h.enable()
            let generation = try XCTUnwrap(h.engine.activeLease?.generation)
            h.power.value.thermal = .serious
            h.power.failDisable = true
            XCTAssertEqual(chmod(h.folder.path, 0o500), 0)
            defer { chmod(h.folder.path, 0o700) }
            XCTAssertThrowsError(try h.recovery.sweep(now: 101, consoleUID: h.uid))
            XCTAssertEqual(chmod(h.folder.path, 0o700), 0)
            h.power.failDisable = false
            h.power.value.thermal = .nominal
            // Another participant has finished power and journal cleanup. Our
            // remaining first-cause diagnostic must survive that observation.
            try h.power.restoreSleep()
            try h.store.releaseOwnership()
            try h.recovery.sweep(now: 102, consoleUID: h.uid)
            let stop = try XCTUnwrap(h.store.lastStop())
            XCTAssertEqual(stop.generation, generation)
            XCTAssertEqual(stop.reason, .thermal)
            XCTAssertNil(h.recovery.activeLease)
            XCTAssertNil(h.recovery.nextCheckDelay(now: 102, continuousNow: 102))
        }
    }

    func testExpiredWriterHoldingLockIsFencedBeforeRestoration() throws {
        try ServiceActor.sync {
            for expiresDuringRead in [false, true] {
                var now: TimeInterval = 100
                var fd: Int32 = -1
                var stopped: [Int32] = []
                let h = try Harness(
                    clock: { now },
                    stopWriter: { pid in
                        stopped.append(pid.pid)
                        XCTAssertEqual(flock(fd, LOCK_UN), 0)
                    })
                try h.enable()
                fd = open(h.folder.appendingPathComponent("state.lock").path, O_RDWR | O_CLOEXEC)
                XCTAssertGreaterThanOrEqual(fd, 0)
                defer { close(fd) }
                XCTAssertEqual(flock(fd, LOCK_EX | LOCK_NB), 0)
                if expiresDuringRead {
                    h.power.onControlRead = { now = 100 + Configuration.engineTimeout }
                } else {
                    now = 109
                }
                let reason = try h.recovery.sweep(now: now, consoleUID: h.uid)
                XCTAssertEqual(reason, .end(.engineLost))
                XCTAssertEqual(stopped, [getpid()])
                XCTAssertFalse(h.power.lidOverride)
                XCTAssertNil(try h.owned())
            }
        }
    }

    func testBusyHandbackOnlyLosesItsWriterAtHeartbeatExpiry() throws {
        try ServiceActor.sync {
            for confirmed in [false, true] {
                var now = 100.0
                var stopped = [Int32]()
                var fd: Int32 = -1
                let h = try Harness(
                    clock: { now },
                    stopWriter: { writer in
                        stopped.append(writer.pid)
                        XCTAssertEqual(flock(fd, LOCK_UN), 0)
                    })
                try h.enable()
                let lease = try XCTUnwrap(h.engine.activeLease)
                let duty = try XCTUnwrap(h.store.switchDuty())
                h.recovery.revoke(lease.generation, reason: .paused)
                fd = open(h.folder.appendingPathComponent("state.lock").path, O_RDWR | O_CLOEXEC)
                defer { close(fd) }
                XCTAssertEqual(flock(fd, LOCK_EX | LOCK_NB), 0)
                try h.power.restoreSleep()
                XCTAssertTrue(h.store.noteReturnSubmission(duty, release: .ended, at: now))
                if confirmed { h.store.recordSwitchReturn(duty) }
                now = lease.enginePulse + Configuration.engineTimeout - 0.01
                XCTAssertThrowsError(try h.recovery.sweep(now: now, consoleUID: h.uid))
                XCTAssertThrowsError(try h.recovery.restoreOwnedSetting(reason: .systemSleep))
                XCTAssertTrue(stopped.isEmpty)
                now = lease.enginePulse + Configuration.engineTimeout
                try h.recovery.sweep(now: now, consoleUID: h.uid)
                XCTAssertEqual(stopped, [lease.engine.pid])
                XCTAssertNil(try h.owned())
                XCTAssertEqual(h.power.mutations, [true, false])
                XCTAssertEqual(h.power.sleepRequests, 1)
            }
        }
    }

    func testPausedFalseCleanupDoesNotFenceHealthyWriter() throws {
        try ServiceActor.sync {
            var stopped: [Int32] = []
            let h = try Harness(stopWriter: { stopped.append($0.pid) })
            try h.enable()
            _ = try h.engine.pause(sessionID: "app-A", now: 101)
            let fd = open(h.folder.appendingPathComponent("state.lock").path, O_RDWR | O_CLOEXEC)
            XCTAssertGreaterThanOrEqual(fd, 0)
            defer { close(fd) }
            XCTAssertEqual(flock(fd, LOCK_EX | LOCK_NB), 0)
            XCTAssertThrowsError(try h.recovery.sweep(now: 101, consoleUID: h.uid))
            XCTAssertTrue(stopped.isEmpty)
            XCTAssertEqual(flock(fd, LOCK_UN), 0)
            try h.recovery.sweep(now: 101, consoleUID: h.uid)
            XCTAssertNil(h.recovery.nextCheckDelay(now: 101, continuousNow: 101))
        }
    }

    func testFailedLidSleepDoesNotReacquireTheSwitchOnRetry() throws {
        try ServiceActor.sync {
            for recoveryFirst in [true, false] {
                for external in [true, false] {
                    let h = try Harness()
                    try h.enable()
                    var restores = 0
                    h.power.afterMutation = { if !$0 { restores += 1 } }
                    h.power.failSleepRequest = true
                    if recoveryFirst {
                        XCTAssertThrowsError(try h.recovery.restoreOwnedSetting(reason: .paused))
                    } else {
                        XCTAssertThrowsError(try h.engine.pause(sessionID: "app-A", now: 101))
                    }
                    XCTAssertNotNil(try h.owned())
                    XCTAssertFalse(h.power.lidOverride)
                    let attempts = h.power.sleepRequests
                    XCTAssertGreaterThan(attempts, 0)
                    h.power.failSleepRequest = false
                    h.power.lidOverride = external
                    h.power.value.sleepDisabled = external
                    if recoveryFirst {
                        try h.engine.tick(now: 102, consoleUID: h.uid)
                    } else {
                        try h.recovery.sweep(now: 102, consoleUID: h.uid)
                    }
                    try h.pulse(103)
                    try h.engine.tick(now: 103, consoleUID: h.uid)
                    XCTAssertNil(try h.owned())
                    XCTAssertEqual(restores, 1)
                    XCTAssertEqual(h.power.lidOverride, external)
                    XCTAssertEqual(h.power.sleepRequests, attempts + (external ? 0 : 1))
                    XCTAssertFalse(h.engine.hasWork)
                }
            }
        }
    }

    func testRestartWithOnlyLidSleepPendingCannotUndoAnExternalOverride() throws {
        try ServiceActor.sync {
            let h = try Harness()
            try h.enable()
            h.power.failSleepRequest = true
            XCTAssertThrowsError(try h.engine.pause(sessionID: "app-A", now: 101))
            let attempts = h.power.sleepRequests
            h.power.lidOverride = true
            h.power.value.sleepDisabled = true
            h.power.failSleepRequest = false
            let disk = try RootStore(directory: h.folder, owner: getuid())
            let replacement = RecoveryController(
                store: disk, power: h.power, bootID: "boot-B", continuousClock: nil)
            try replacement.start()
            try replacement.sweep(now: 102, consoleUID: h.uid)
            XCTAssertNil(try h.owned())
            XCTAssertTrue(h.power.lidOverride)
            XCTAssertEqual(h.power.sleepRequests, attempts)
        }
    }

    func testFailedLidSleepRequestRetainsBothRecoveryAndEngineDuties() throws {
        try ServiceActor.sync {
            let h = try Harness()
            try h.enable()
            let guardian = try XCTUnwrap(h.guardians.created.last)
            h.power.failSleepRequest = true
            XCTAssertThrowsError(try h.engine.pause(sessionID: "app-A", now: 101))
            XCTAssertFalse(h.power.lidOverride)
            XCTAssertNotNil(try h.owned())
            XCTAssertTrue(guardian.isRunning)
            XCTAssertTrue(h.engine.hasWork)
            let pending = try h.engine.status(now: 101)
            XCTAssertFalse(pending.isIdle)
            XCTAssertFalse(pending.ownsSleepSetting)
            XCTAssertFalse(pending.keepAwakeApplied)
            XCTAssertEqual(try h.recoveryStore.switchJournal()?.stage, .switchReturned)
            XCTAssertThrowsError(try h.recovery.sweep(now: 101, consoleUID: h.uid))
            XCTAssertTrue(h.recovery.needsRetry)
            h.power.failSleepRequest = false
            h.power.value.sleepDisabled = nil
            XCTAssertThrowsError(try h.recovery.sweep(now: 102, consoleUID: h.uid))
            XCTAssertNil(h.power.value.sleepDisabled)
            XCTAssertNotNil(try h.owned())
            h.power.value.sleepDisabled = false
            try h.recovery.sweep(now: 102, consoleUID: h.uid)
            try h.engine.tick(now: 102, consoleUID: h.uid)
            XCTAssertNil(try h.owned())
            XCTAssertFalse(guardian.isRunning)
            XCTAssertFalse(h.engine.hasWork)
        }
    }

    func testPauseRevokesPermissionEvenWhenTheRestorationLockIsBusy() throws {
        try ServiceActor.sync {
            let h = try Harness()
            try h.enable()
            try h.store.withLock {
                XCTAssertThrowsError(try h.engine.pause(sessionID: "app-A", now: 101))
                XCTAssertNil(h.engine.activeLease)
                XCTAssertNil(h.recovery.activeLease)
                XCTAssertTrue(h.engine.hasWork)
            }
            try h.engine.tick(now: 102, consoleUID: h.uid)
            XCTAssertEqual(h.power.mutations, [true, false])
            XCTAssertNil(try h.owned())
        }
    }

    func testGuardianDisarmFailureRetainsDutyAndBlocksNewSession() throws {
        try ServiceActor.sync {
            let h = try Harness()
            let idle = try XCTUnwrap(h.engine.controlTarget)
            try h.enable()
            let guardian = try XCTUnwrap(h.guardians.created.last)
            guardian.failDisarm = true
            XCTAssertThrowsError(try h.engine.pause(sessionID: "app-A", now: 101))
            XCTAssertFalse(h.power.lidOverride)
            XCTAssertTrue(guardian.isRunning)
            XCTAssertNil(h.engine.activeLease)
            XCTAssertTrue(h.engine.hasWork)
            XCTAssertNil(h.engine.controlTarget)
            let options = SessionOptions(autoCloseMinutes: .never, battery: .init(allowsBattery: true))
            XCTAssertThrowsError(
                try h.engine.execute(
                    .start(options), sessionID: "app-A", uid: h.uid, now: 101, consoleUID: h.uid, observed: idle)
            ) { error in
                XCTAssertEqual(error.localizedDescription, "操作已过期，请重试。")
            }
            guardian.failDisarm = false
            try h.engine.tick(now: 102, consoleUID: h.uid)
            XCTAssertFalse(guardian.isRunning)
            XCTAssertFalse(h.engine.hasWork)
            XCTAssertEqual(h.power.mutations.filter { $0 }, [true])
        }
    }

    func testEngineRestorationFailureDoesNotRelabelTheTerminalCause() throws {
        try ServiceActor.sync {
            let h = try Harness()
            try h.enable()
            h.power.value.thermal = .serious
            h.power.failDisable = true
            XCTAssertThrowsError(try h.engine.tick(now: 101, consoleUID: h.uid))
            let pending = try h.engine.status(now: 101)
            XCTAssertEqual(pending.reason, .end(.thermal))
            XCTAssertEqual(pending.lastStop?.reason, .thermal)
            h.power.value.thermal = .nominal
            h.power.failDisable = false
            try h.engine.tick(now: 102, consoleUID: h.uid)
            let restored = try h.engine.status(now: 102)
            XCTAssertEqual(restored.reason, .end(.thermal))
            XCTAssertEqual(restored.lastStop?.reason, .thermal)
            XCTAssertFalse(h.power.lidOverride)
            XCTAssertNil(h.engine.activeLease)
        }
    }

    func testGuardianRenewalFailureRevokesPermissionAndRestoresPower() throws {
        try ServiceActor.sync {
            let h = try Harness()
            try h.enable()
            let guardian = try XCTUnwrap(h.guardians.created.last)
            guardian.failRenew = true
            XCTAssertThrowsError(try h.engine.advanceLiveness(now: 101, consoleUID: h.uid))
            XCTAssertNil(h.engine.activeLease)
            XCTAssertFalse(h.power.lidOverride)
            XCTAssertFalse(guardian.isRunning)
            XCTAssertNil(try h.owned())
        }
    }
}
