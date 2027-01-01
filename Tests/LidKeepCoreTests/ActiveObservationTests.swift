import Darwin
import LidKeepCore
import XCTest

@testable import LidKeepSystem

final class ActiveObservationTests: XCTestCase {
    func testReadsDoNotBlockControlOrQueueUnboundedWork() {
        let entered = DispatchSemaphore(value: 0)
        let resume = DispatchSemaphore(value: 0)
        let done = expectation(description: "Recovered observation")
        let lane = ServiceActor.sync { ServiceReadLane("blocked-reader") }
        ServiceActor.sync {
            XCTAssertTrue(
                lane.submit({
                    entered.signal()
                    return resume.wait(timeout: .now() + 3) == .success
                }) { ok in
                    XCTAssertTrue(ok)
                    XCTAssertFalse(lane.busy)
                    done.fulfill()
                })
        }
        XCTAssertEqual(entered.wait(timeout: .now() + 2), .success)
        ServiceActor.sync {
            XCTAssertTrue(lane.busy)
            for _ in 0..<1_000 {
                XCTAssertFalse(lane.submit({ true }) { _ in XCTFail("Unexpected second read") })
            }
            resume.signal()
        }
        wait(for: [done], timeout: 2)
    }

    func testContendedEditYieldsWithoutHoldingUpAnExistingProof() throws {
        try ServiceActor.sync {
            let h = try Harness()
            try h.enable()
            try h.pulse(101)
            let before = try XCTUnwrap(h.engine.renewableLease)
            let guardTask = try XCTUnwrap(h.guardians.created.first)
            let count = guardTask.renewals.count
            let request = try EngineRequest(
                .setDuration(minutes: .never),
                target: .session(before.generation), issuedAt: 101)
            let event = PowerObservation(
                started: 101, sample: h.power.value, consoleUID: h.uid,
                control: h.store.observeSwitch())
            // Independent open file descriptions, as in the two daemons.
            try h.recoveryStore.withLock {
                let started = ContinuousTime.now()
                var rejected = false
                h.engine.execute(
                    request, sessionID: "app-A", uid: h.uid, now: 101, observedEdit: event,
                    consoleUID: {
                        XCTFail("Repeated user lookup")
                        return nil
                    }, isCurrent: { true }
                ) {
                    if case .failure(StoreLockError.busy) = $0 { rejected = true }
                }
                XCTAssertTrue(rejected)
                XCTAssertFalse(try h.engine.advanceLiveness(now: 101, consoleUID: h.uid, request: 101))
                XCTAssertLessThan(ContinuousTime.now() - started, 0.5)
                XCTAssertEqual(h.engine.renewableLease?.timing, before.timing)
                XCTAssertEqual(guardTask.renewals.count, count + 1)
                XCTAssertEqual(h.power.mutations, [true])
            }
            _ = try h.engine.pause(sessionID: nil, now: 102)
        }
    }

    func testRefusedEditKeepsTheSameOwnerGuardAndDeadline() throws {
        try ServiceActor.sync {
            for change in [EngineCommand.setDuration(minutes: .never), .updatePolicy(.init(allowsBattery: false))] {
                let h = try Harness()
                let old = try h.enable(.timed, minutes: 1)
                let guardian = try XCTUnwrap(h.guardians.created.first)
                h.health.deliverArm = { [unowned h] admission, reply in
                    let refusal = Result {
                        try h.store.withLock {
                            try h.recovery.authorize(admission, now: 101, consoleUID: h.uid)
                        }
                    }
                    guard case .failure(StoreLockError.busy) = refusal else { return XCTFail("Expected contention") }
                    reply(refusal)
                }
                XCTAssertThrowsError(
                    try h.engine.execute(change, sessionID: "app-A", uid: h.uid, now: 101, consoleUID: h.uid))
                let after = try h.engine.status(now: 101)
                XCTAssertEqual(after.control, old.control)
                XCTAssertNil(after.committedEdit)
                XCTAssertNil(after.lastStop)
                XCTAssertTrue(guardian.isRunning)
                XCTAssertEqual(h.power.mutations, [true])
                h.health.deliverArm = nil
                try h.pulse(102)
                _ = try h.engine.advanceLiveness(now: 102, consoleUID: h.uid)
                let accepted = try h.engine.execute(
                    change, sessionID: "app-A", uid: h.uid, now: 102, consoleUID: h.uid)
                XCTAssertNotNil(accepted.committedEdit)
                XCTAssertEqual(accepted.sessionGeneration, old.sessionGeneration)
                XCTAssertEqual(h.guardians.created.count, 1)
                XCTAssertEqual(h.power.mutations, [true])
                _ = try h.engine.pause(sessionID: nil, now: 103)
            }
        }
    }

    func testDroppedApprovalCannotChangeTheContractOrBlockAnotherEdit() throws {
        try ServiceActor.sync {
            for applied in [false, true] {
                let h = try Harness()
                h.power.value.onAC = applied
                let old = try h.enable()
                var late: (@ServiceActor () -> Void)?
                var approvedID: UUID?
                h.health.deliverArm = { [unowned h] admission, reply in
                    approvedID = admission.editID
                    let result = Result { try h.recovery.authorize(admission, now: 101, consoleUID: h.uid) }
                    XCTAssertEqual(try? result.get(), applied)
                    XCTAssertEqual(h.engine.renewableLease?.timing, old.session?.timing)
                    XCTAssertEqual(h.recovery.activeLease?.timing, old.session?.timing)
                    late = { reply(result) }
                    reply(.failure(AdmissionUnavailable()))
                }
                let minutes = try XCTUnwrap(AutoClose(rawValue: 30))
                XCTAssertThrowsError(
                    try h.engine.execute(
                        .setDuration(minutes: minutes), sessionID: "app-A", uid: h.uid, now: 101, consoleUID: h.uid))
                h.health.deliverArm = nil
                try h.pulse(102)
                _ = try h.engine.advanceLiveness(now: 102, consoleUID: h.uid)
                XCTAssertEqual(try h.engine.status(now: 102).control, old.control)
                XCTAssertFalse(h.store.committedEdit(try XCTUnwrap(approvedID)))
                let next = try h.engine.execute(
                    .setDuration(minutes: minutes), sessionID: "app-A", uid: h.uid, now: 103, consoleUID: h.uid)
                try XCTUnwrap(late)()
                XCTAssertNotNil(next.committedEdit)
                XCTAssertNotEqual(next.committedEdit, approvedID)
                XCTAssertEqual(next.sessionGeneration, old.sessionGeneration)
                XCTAssertEqual(h.recovery.activeLease?.timing, next.session?.timing)
                XCTAssertEqual(h.power.mutations, applied ? [true] : [])
                _ = try h.engine.pause(sessionID: nil, now: 103)
            }
        }
    }

    func testBusyCommitAndLateApprovalCannotExtendTheOldGuard() throws {
        try ServiceActor.sync {
            for contended in [true, false] {
                var elapsed = 100.0
                let h = try Harness(continuousClock: { elapsed })
                let old = try h.enable(.timed, minutes: 1)
                let guardian = try XCTUnwrap(h.guardians.created.first)
                let limit = try XCTUnwrap(old.countdownDeadline)
                elapsed = limit - 1
                try h.health.confirmPower(at: elapsed)
                try h.engine.refreshPowerLimit()
                XCTAssertEqual(guardian.lastGrant?.renewBefore, limit)
                var extensions = 0
                h.health.deliverArm = { [unowned h] admission, reply in
                    let result = Result { try h.recovery.authorize(admission, now: 101, consoleUID: h.uid) }
                    guardian.beforeRenew = { [unowned h] grant in
                        if grant.renewBefore > limit {
                            extensions += 1
                            XCTAssertEqual(admission.editID.map(h.recoveryStore.committedEdit), true)
                        }
                    }
                    if contended {
                        do { try h.recoveryStore.withLock { reply(result) } } catch {
                            XCTFail(String(describing: error))
                        }
                    } else {
                        reply(result)
                    }
                }
                let answer = Result {
                    try h.engine.execute(
                        .setDuration(minutes: .never), sessionID: "app-A", uid: h.uid, now: 101, consoleUID: h.uid)
                }
                if contended {
                    XCTAssertThrowsError(try answer.get())
                    XCTAssertEqual(try h.engine.status(now: 101).control, old.control)
                } else {
                    XCTAssertNotNil(try answer.get().committedEdit)
                }
                XCTAssertEqual(extensions, contended ? 0 : 1)
                XCTAssertEqual(h.power.mutations, [true])
                _ = try h.engine.pause(sessionID: nil, now: 102)
            }
        }
    }

    func testEditTimeoutCannotHideAnIndependentStop() throws {
        try ServiceActor.sync {
            for cause: StopReason in [.timerExpired, .thermal, .recoveryLost, .externalSetting, .lockUnconfirmed] {
                var time = 100.0
                let h = try Harness(continuousClock: { time })
                let old = try h.enable(.timed, minutes: 1)
                let deadline = try XCTUnwrap(old.countdownDeadline)
                time = deadline - 4
                try h.health.confirmPower(at: time)
                try h.engine.refreshPowerLimit()
                if cause == .lockUnconfirmed { _ = try h.engine.requireLock(closedAt: time) }
                h.health.deliverArm = { [unowned h] _, reply in
                    switch cause {
                    case .timerExpired: time = deadline
                    case .thermal: h.power.value.thermal = .serious
                    case .recoveryLost: h.health.connected = false
                    case .externalSetting: h.power.value.sleepDisabled = false
                    case .lockUnconfirmed: time += Configuration.lockConfirmationTimeout
                    default: XCTFail()
                    }
                    reply(.failure(AdmissionUnavailable()))
                }
                XCTAssertThrowsError(
                    try h.engine.execute(
                        .setDuration(minutes: .never), sessionID: "app-A", uid: h.uid, now: 101, consoleUID: h.uid))
                XCTAssertNil(h.engine.activeLease, cause.rawValue)
                XCTAssertEqual(h.store.lastStop()?.reason, cause)
                XCTAssertFalse(h.power.lidOverride)
            }
        }
    }

    func testMatchingPowerEventCannotContendWithApprovalOfAnEdit() throws {
        try ServiceActor.sync {
            let h = try Harness()
            let old = try h.enable(.timed, minutes: 1)
            let guardian = try XCTUnwrap(h.guardians.created.first)
            let count = guardian.renewals.count
            let event = PowerObservation(
                started: 101, sample: h.power.value, consoleUID: h.uid, control: h.store.observeSwitch())
            h.health.deliverArm = { [unowned h] admission, reply in
                // Deliver the other process's authorization at the first blocking
                // control read, or immediately after a purely local observation.
                let approve = { @ServiceActor in
                    Result { try h.recovery.authorize(admission, now: 101, consoleUID: h.uid) }
                }
                var answer: Result<Bool, Error>?
                h.power.onControlRead = {
                    h.power.onControlRead = nil
                    answer = approve()
                }
                let snapshot = Result { try h.engine.observePower(event, now: 101, lastStop: nil) }
                h.power.onControlRead = nil
                XCTAssertNil(answer, "A matching event must not repeat the system read")
                XCTAssertEqual(try? snapshot.get()?.control, old.control)
                XCTAssertEqual(guardian.renewals.count, count)
                reply(answer ?? approve())
            }
            let result = try h.engine.execute(
                .setDuration(minutes: .never), sessionID: "app-A", uid: h.uid, now: 101, consoleUID: h.uid)
            XCTAssertEqual(result.session?.timing, .unlimited)
            XCTAssertNotNil(result.committedEdit)
            XCTAssertEqual(h.power.mutations, [true])
        }
    }

    func testBusyJournalNeverDefersAVetoOrRevivesAFailedWatchdog() throws {
        try ServiceActor.sync {
            for reason: StopReason in [.externalSetting, .systemStateUnknown, .thermal, .recoveryLost] {
                let h = try Harness()
                try h.enable()
                try h.pulse(101)
                let guardTask = try XCTUnwrap(h.guardians.created.first)
                let count = guardTask.renewals.count
                let normal = h.power.value
                let marker = h.store.observeSwitch()
                try h.recoveryStore.withLock {
                    switch reason {
                    case .externalSetting: h.power.value.sleepDisabled = false
                    case .systemStateUnknown: h.power.value.sleepDisabled = nil
                    case .thermal: h.power.value.thermal = .serious
                    case .recoveryLost: guardTask.failRenew = true
                    default: XCTFail("Missing test condition")
                    }
                    if reason == .recoveryLost {
                        XCTAssertThrowsError(try h.engine.advanceLiveness(now: 101, consoleUID: h.uid, request: 101))
                    } else {
                        let event = PowerObservation(
                            started: ContinuousTime.now(), sample: h.power.value,
                            consoleUID: h.uid, control: marker)
                        XCTAssertThrowsError(try h.engine.observePower(event, now: 101, lastStop: nil))
                    }
                    XCTAssertNil(h.engine.activeLease)
                    XCTAssertNil(h.recovery.activeLease)
                    XCTAssertTrue(h.engine.hasWork)
                    XCTAssertEqual(h.recovery.revocation?.reason, reason)
                    h.power.value = normal
                    guardTask.failRenew = false
                    XCTAssertFalse(try h.engine.advanceLiveness(now: 102, consoleUID: h.uid, request: 102))
                    XCTAssertEqual(guardTask.renewals.count, count)
                }
                try h.engine.tick(now: 103, consoleUID: h.uid)
                XCTAssertFalse(h.engine.hasWork)
                XCTAssertEqual(h.store.lastStop()?.reason, reason)
                XCTAssertNil(try h.owned())
                XCTAssertFalse(guardTask.isRunning)
                XCTAssertEqual(h.power.mutations, [true, false])
            }
        }
    }

    func testEditObservationCanOnlyStageAFreshProposalAndNeverCommitIt() throws {
        try ServiceActor.sync {
            for scenario in ["ok", "wrong-user", "predates-request", "expired", "deadline-at-return", "conflict"] {
                var clock = 100.0
                let h = try Harness(clock: { clock }, continuousClock: { clock })
                try h.enable(.timed, minutes: 1)
                let active = try XCTUnwrap(h.engine.activeLease)
                let request = try EngineRequest(
                    .setDuration(minutes: .never),
                    target: .session(active.generation), issuedAt: 101)
                let event = PowerObservation(
                    started: scenario == "predates-request" ? 100 : 101,
                    sample: h.power.value, consoleUID: scenario == "wrong-user" ? nil : h.uid,
                    control: h.store.observeSwitch())
                clock = scenario == "expired" ? 106 : 101
                var approvals = 0
                h.health.beforeArm = { approvals += 1 }
                if scenario == "conflict" { h.power.value.sleepDisabled = false }
                if scenario == "deadline-at-return" {
                    h.health.beforeArm = {
                        approvals += 1
                        clock = 160
                    }
                }
                var result: Result<EngineSnapshot, Error>?
                h.engine.execute(
                    request, sessionID: "app-A", uid: h.uid, now: clock, observedEdit: event,
                    consoleUID: h.consoleUser, isCurrent: { true }
                ) { result = $0 }
                let reply = try XCTUnwrap(result)
                switch scenario {
                case "ok":
                    XCTAssertEqual(approvals, 1)
                    XCTAssertNotNil(try reply.get().committedEdit)
                    XCTAssertEqual(h.engine.renewableLease?.timing, .unlimited)
                case "conflict", "deadline-at-return":
                    XCTAssertNil(h.engine.renewableLease)
                    XCTAssertFalse(h.power.lidOverride)
                default:
                    XCTAssertThrowsError(try reply.get())
                    XCTAssertEqual(approvals, 0)
                    XCTAssertEqual(h.engine.activeLease?.timing, active.timing)
                }
                _ = try h.engine.pause(sessionID: nil, now: clock)
            }
        }
    }

    func testSteadyObservationsNeverTakeTheControlLockOrRefreshProofs() throws {
        try ServiceActor.sync {
            for onAC in [false, true] {
                let h = try Harness()
                h.power.value.onAC = onAC
                try h.enable()
                try h.recovery.sweep(now: 100.1, consoleUID: h.uid)
                let guardTask = h.guardians.created.first
                let renewals = guardTask?.renewals.count
                let event = PowerObservation(
                    started: ContinuousTime.now(), sample: h.power.value, consoleUID: h.uid,
                    control: h.store.observeSwitch())
                h.power.onControlRead = { XCTFail("Synchronous switch read on service queue") }
                let read = try XCTUnwrap(h.engine.beginActiveRead(now: 100.25))
                try h.store.withLock {
                    XCTAssertTrue(read.matches(h.store))
                    let pulse = try h.engine.finishActiveRead(
                        read, heartbeatFrom: "app-A", consoleUID: h.uid, sample: event.sample, lastStop: nil, now: 100.5
                    )
                    XCTAssertEqual(pulse?.keepAwakeApplied, onAC)
                    XCTAssertEqual(h.engine.activeLease?.clientPulse, 100.25)
                    for _ in 0..<1_000 {
                        let snapshot = try h.engine.observePower(event, now: 100.5, lastStop: nil)
                        XCTAssertEqual(snapshot?.keepAwakeApplied, onAC)
                        XCTAssertFalse(h.recovery.needsReconciliation(for: event, now: 100.5))
                    }
                }
                XCTAssertEqual(guardTask?.renewals.count, renewals)
                XCTAssertEqual(h.engine.activeLease?.enginePulse, 100)
                XCTAssertEqual(h.power.mutations, onAC ? [true] : [])
            }
        }
    }

    func testSupersededStatusReusesOnlyANewerMatchingObservationWithoutTakingTheLock() throws {
        try ServiceActor.sync {
            let h = try Harness()
            try h.enable()
            let cache = PowerSnapshotCache(h.power)
            let start = ContinuousTime.now()
            let read = try XCTUnwrap(h.engine.beginActiveRead(now: 100.1))
            let event = PowerObservation(
                started: ContinuousTime.now(), sample: h.power.value, consoleUID: h.uid,
                control: h.store.observeSwitch())
            XCTAssertTrue(cache.accept(event))
            XCTAssertNil(cache.newerObservation(than: event.started))
            let winner = try XCTUnwrap(cache.newerObservation(than: start))
            try h.store.withLock {
                h.power.onControlRead = { XCTFail("Superseded status performed synchronous I/O") }
                for _ in 0..<128 {
                    let status = try h.engine.supersedingStatus(for: read, observation: winner, lastStop: nil, now: 101)
                    XCTAssertTrue(status?.keepAwakeApplied == true)
                }
                h.power.onControlRead = nil
            }
            XCTAssertEqual(h.engine.activeLease?.clientPulse, 100)
            XCTAssertEqual(h.engine.activeLease?.enginePulse, 100)
            XCTAssertNil(try h.engine.supersedingStatus(for: read, observation: winner, lastStop: nil, now: 105))
            _ = try h.engine.pause(sessionID: nil, now: 101)
            XCTAssertFalse(h.engine.isCurrent(read))
            XCTAssertNil(try h.engine.supersedingStatus(for: read, observation: winner, lastStop: nil, now: 101))
            cache.sleepGate.suspend()
            XCTAssertNil(cache.newerObservation(than: start))
        }
    }

    func testAcceptedVetoSurvivesNormalReadingInSameTurnOnEitherService() throws {
        let cases: [(PowerSample, StopReason)] = [
            (.init(onAC: true, sleepDisabled: true, thermal: .serious), .thermal),
            (.init(onAC: true, sleepDisabled: true, thermal: .critical), .thermal),
            (.init(onAC: false, batteryPercent: 10, sleepDisabled: true), .lowBattery),
            (.init(onAC: false, batteryPercent: nil, sleepDisabled: true), .powerUnavailable),
            (.init(onAC: true, lidClosed: nil, sleepDisabled: true), .systemStateUnknown),
            (.init(onAC: true, lidClosed: nil, sleepDisabled: true, thermal: .critical), .thermal),
        ]
        try ServiceActor.sync {
            for engine in [true, false] {
                for (unsafe, reason) in cases {
                    let h = try Harness()
                    try h.enable(.timed)
                    try h.recovery.sweep(now: 100.1, consoleUID: h.uid)
                    let cache = PowerSnapshotCache(h.power)
                    let normal = h.power.value
                    let control = h.store.observeSwitch()
                    cache.onObservation = { event in
                        let actualSwitch = h.power.value.sleepDisabled
                        h.power.value = event.sample
                        h.power.value.sleepDisabled = actualSwitch
                        do {
                            if engine {
                                _ = try h.engine.observePower(event, now: 101, lastStop: nil)
                            } else if h.recovery.needsReconciliation(for: event, now: 101) {
                                try h.recovery.sweep(now: 101, consoleUID: h.uid)
                            }
                        } catch { XCTFail(String(describing: error)) }
                    }
                    for sample in [unsafe, normal] {
                        XCTAssertTrue(
                            cache.accept(
                                PowerObservation(
                                    started: ContinuousTime.now(), sample: sample, consoleUID: h.uid, control: control))
                        )
                    }
                    XCTAssertEqual(h.power.mutations, [true, false])
                    XCTAssertEqual(h.power.value.sleepDisabled, false)
                    XCTAssertFalse(h.power.lidOverride)
                    XCTAssertEqual(h.recovery.revocation?.reason, reason)
                    XCTAssertNil(try h.owned())
                    if engine { XCTAssertNil(h.engine.activeLease) }
                }
            }
        }
    }

    func testPowerObservationNeverRescuesAnExpiredProofOrAnInvalidSwitch() throws {
        try ServiceActor.sync {
            for age in [4.999, 5, 5.001] {
                let h = try Harness()
                try h.enable()
                let event = PowerObservation(
                    started: ContinuousTime.now(), sample: h.power.value, consoleUID: h.uid,
                    control: h.store.observeSwitch())
                let value = try h.engine.observePower(event, now: 100 + age, lastStop: nil)
                XCTAssertEqual(value?.keepAwakeApplied, age < 5)
                if age >= 5 {
                    XCTAssertEqual(value?.reason, .end(.recoveryLost))
                    XCTAssertNil(try h.owned())
                }
            }
            let h = try Harness()
            try h.enable()
            h.power.value.sleepDisabled = false
            let event = PowerObservation(
                started: ContinuousTime.now(), sample: h.power.value, consoleUID: h.uid,
                control: h.store.observeSwitch())
            XCTAssertTrue(h.recovery.needsReconciliation(for: event, now: 101))
            XCTAssertEqual(try h.engine.observePower(event, now: 101, lastStop: nil)?.keepAwakeApplied, false)
            XCTAssertNil(try h.owned())
        }
    }

    func testInspectionCannotGrantPowerOrRefreshAnotherOwner() throws {
        try ServiceActor.sync {
            let h = try Harness()
            try h.enable()
            let guardTask = try XCTUnwrap(h.guardians.created.first)
            let count = guardTask.renewals.count
            let early = try XCTUnwrap(h.engine.beginActiveRead(now: 101))
            let late = try XCTUnwrap(h.engine.beginActiveRead(now: 102))
            // Only advisory reads are possible while the other worker holds the lock.
            try h.recoveryStore.withLock {
                XCTAssertTrue(early.matches(h.store))
                for owner in [nil, "foreign", "app-A"] as [String?] {
                    let result = try h.engine.finishActiveRead(
                        late, heartbeatFrom: owner, consoleUID: h.uid, sample: h.power.value, lastStop: nil, now: 103)
                    XCTAssertEqual(result?.keepAwakeApplied, true)
                    XCTAssertEqual(h.engine.activeLease?.clientPulse, owner == "app-A" ? 102 : 100)
                }
                _ = try h.engine.finishActiveRead(
                    early, heartbeatFrom: "app-A", consoleUID: h.uid, sample: h.power.value, lastStop: nil, now: 104)
                XCTAssertEqual(h.engine.activeLease?.clientPulse, 102)
            }
            XCTAssertEqual(h.engine.activeLease?.enginePulse, 100)
            XCTAssertEqual(guardTask.renewals.count, count)
            XCTAssertEqual(h.power.mutations, [true])
        }
    }

    func testStaleReadCannotReviveAnExpiredOrReplacedActivation() throws {
        try ServiceActor.sync {
            let h = try Harness()
            try h.enable()
            let read = try XCTUnwrap(h.engine.beginActiveRead(now: 101))
            let sample = h.power.value
            let expired = try h.engine.finishActiveRead(
                read, heartbeatFrom: "app-A", consoleUID: h.uid, sample: sample, lastStop: nil, now: 105)
            XCTAssertNil(expired)
            XCTAssertEqual(h.engine.activeLease?.clientPulse, 100)
            _ = try h.engine.pause(sessionID: "app-A", now: 105)
            try h.pulse(106)
            try h.enable(at: 106)
            XCTAssertFalse(read.matches(h.store))
            let replaced = try h.engine.finishActiveRead(
                read, heartbeatFrom: "app-A", consoleUID: h.uid, sample: sample, lastStop: nil, now: 107)
            XCTAssertNil(replaced)
            XCTAssertEqual(h.engine.activeLease?.clientPulse, 106)
        }
    }

    func testDenialOrUnsafeTelemetryAlwaysRequiresReconciliation() throws {
        try ServiceActor.sync {
            let h = try Harness()
            try h.enable()
            let read = try XCTUnwrap(h.engine.beginActiveRead(now: 102))
            for hazard in 0..<9 {
                var sample = h.power.value
                var uid: UInt32? = h.uid
                h.health.connected = true
                switch hazard {
                case 0: sample.sleepDisabled = nil
                case 1: sample.sleepDisabled = false
                case 2: sample.lidClosed = nil
                case 3: sample.thermal = .serious
                case 4: sample.thermal = .critical
                case 5: sample.onAC = false
                case 6: uid = nil
                case 7: h.health.connected = false
                default: h.health.pulse?.desktopAllowsControl = false
                }
                XCTAssertNil(
                    try h.engine.finishActiveRead(
                        read, heartbeatFrom: "app-A", consoleUID: uid, sample: sample, lastStop: nil, now: 103))
                XCTAssertEqual(h.engine.activeLease?.clientPulse, 100)
            }
        }
    }

    func testDelayedReadingCannotUndoANewerPowerEvent() {
        ServiceActor.sync {
            let power = FakePower()
            let cache = PowerSnapshotCache(power)
            let stale = power.value
            power.value.thermal = .critical
            cache.refresh()
            let count = cache.readCount
            cache.accept(stale, sampledAt: 0)
            XCTAssertEqual(cache.cached.thermal, .critical)
            XCTAssertEqual(cache.readCount, count)
        }
    }

    func testSharedReturnEvidenceInvalidatesOptimisticRead() throws {
        try ServiceActor.sync {
            let h = try Harness()
            try h.enable()
            let read = try XCTUnwrap(h.engine.beginActiveRead(now: 101))
            XCTAssertTrue(read.matches(h.store))
            let duty = try XCTUnwrap(h.recoveryStore.switchDuty())
            h.recoveryStore.recordSwitchReturn(duty)
            XCTAssertFalse(read.matches(h.store))
        }
    }
}
