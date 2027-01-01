import LidKeepCore
import XCTest

@testable import LidKeepSystem

final class ActivationInterleavingTests: XCTestCase {
    private static let acOnly = EngineCommand.start(
        SessionOptions(autoCloseMinutes: AutoClose(rawValue: 10)!, battery: BatteryPolicy(allowsBattery: false)))

    func testMutationsCannotCrossAnUnobservedRoundTripToIdleOnTheSameConnection() throws {
        try ServiceActor.sync {
            let h = try Harness()
            let idle = try XCTUnwrap(h.engine.status(now: 100).control.target)
            func delayed(_ command: EngineCommand, _ target: EngineRequest.Target) throws -> EngineRequest {
                let data = try JSONEncoder().encode(EngineRequest(command, target: target, issuedAt: 100))
                var oldWire = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
                oldWire.removeValue(forKey: "target")
                XCTAssertThrowsError(
                    try JSONDecoder().decode(EngineRequest.self, from: JSONSerialization.data(withJSONObject: oldWire)))
                return try JSONDecoder().decode(EngineRequest.self, from: data)
            }
            @ServiceActor func reject(_ request: EngineRequest) throws {
                var result: Result<EngineSnapshot, Error>?
                XCTAssertTrue(request.isOpen(at: 102))
                h.engine.execute(
                    request, sessionID: "app-A", uid: h.uid, now: 102,
                    consoleUID: h.consoleUser, isCurrent: { true }, reply: { result = $0 })
                let answer = try XCTUnwrap(result)
                XCTAssertThrowsError(try answer.get())
            }
            let start = try delayed(Self.acOnly, idle)
            let first = try h.enable()
            let original = try XCTUnwrap(first.control.target)
            let edits: [EngineCommand] = [
                .pause, .setDuration(minutes: .never), .updatePolicy(.init(allowsBattery: true)),
            ]
            let oldMutations = try edits.map { try delayed($0, original) }
            let paused = try h.engine.pause(sessionID: "app-A", now: 101)
            XCTAssertNotEqual(paused.control.target, idle)
            try h.pulse(102)
            try reject(start)
            XCTAssertThrowsError(try delayed(Self.acOnly, .current))
            XCTAssertEqual(h.power.mutations, [true, false])
            let second = try h.enable(.timed, at: 102, minutes: 30)
            let writes = h.store.ownershipWriteCount
            for request in oldMutations { try reject(request) }
            for edit in edits.dropFirst() { XCTAssertThrowsError(try delayed(edit, .current)) }
            XCTAssertNotEqual(original, second.control.target)
            XCTAssertEqual(try h.engine.status(now: 102).session, second.session)
            XCTAssertEqual(h.store.ownershipWriteCount, writes)
            XCTAssertEqual(h.power.mutations, [true, false, true])
        }
    }

    func testOtherClientsCannotInvalidateAStartWaitingForReadiness() throws {
        try ServiceActor.sync {
            let h = try Harness()
            var readiness: (@ServiceActor (Bool) -> Void)?
            var result: Result<EngineSnapshot, Error>?
            h.health.awaitReadiness = { readiness = $0 }
            let idle = try XCTUnwrap(h.engine.controlTarget)
            h.engine.execute(
                try EngineRequest(Self.acOnly, target: XCTUnwrap(h.engine.controlTarget), issuedAt: 100),
                sessionID: "app-A", uid: h.uid, now: 100, consoleUID: h.consoleUser, isCurrent: { true },
                reply: { result = $0 })
            let previous = EngineRequest.Target.session(UUID().uuidString)
            let attempts: [(EngineCommand, EngineRequest.Target)] = [
                (.pause, .current), (Self.acOnly, idle), (.setDuration(minutes: AutoClose(rawValue: 30)!), previous),
                (.updatePolicy(.init(allowsBattery: true)), previous),
            ]
            for (command, target) in attempts {
                XCTAssertThrowsError(
                    try h.engine.execute(
                        command, sessionID: "app-B", uid: h.uid, now: 100, consoleUID: h.uid, observed: target)
                ) { error in
                    XCTAssertEqual(error.localizedDescription, "另一个 LidKeep 正在运行，请先关闭它。")
                }
            }
            XCTAssertFalse(h.engine.disconnect(sessionID: "app-B"))
            XCTAssertFalse(h.engine.needsStatusProbe(now: 103))
            XCTAssertNil(h.engine.renewableLease)
            XCTAssertEqual(try h.engine.status(now: 100).mode, .paused)
            XCTAssertNil(try h.owned())
            try XCTUnwrap(readiness)(true)
            XCTAssertTrue(try XCTUnwrap(result).get().keepAwakeApplied)
            XCTAssertEqual(h.engine.activeLease?.sessionID, "app-A")
            XCTAssertEqual(h.power.mutations, [true])
        }
    }

    func testCancelledReadinessCannotApplyAnOldStartOrConsumeANewOne() throws {
        enum Stop: String, CaseIterable { case pause, disconnect, sleep, deadline }
        try ServiceActor.sync {
            for stop in Stop.allCases {
                let gate = PowerChangeObserver.SleepGate()
                var now: TimeInterval = 100
                let h = try Harness(
                    clock: { now }, continuousClock: { now }, powerAllowsControl: { gate.allowsControl })
                var confirmations: [@ServiceActor (Bool) -> Void] = []
                h.health.awaitReadiness = { confirmations.append($0) }
                @ServiceActor func submit(_ owner: String) throws {
                    let request = try EngineRequest(
                        Self.acOnly, target: XCTUnwrap(h.engine.controlTarget), issuedAt: now)
                    h.engine.execute(
                        request,
                        sessionID: owner, uid: h.uid, now: now, consoleUID: h.consoleUser,
                        isCurrent: { gate.admits(issuedAt: request.issuedAt) }, reply: { _ in })
                }
                try submit("app-A")
                switch stop {
                case .pause: _ = try h.engine.pause(sessionID: "app-A", now: now)
                case .disconnect: XCTAssertTrue(h.engine.disconnect(sessionID: "app-A"))
                case .sleep:
                    gate.suspend()
                    try h.engine.tick(now: now, consoleUID: h.uid)
                    now += 1
                    gate.resume(after: gate.suspend(), now: now)
                case .deadline:
                    now += Configuration.engineRequestTimeout
                    try h.engine.tick(now: now, consoleUID: h.uid)
                    try h.pulse(now)
                }
                try submit("app-B")
                XCTAssertEqual(confirmations.count, 2, stop.rawValue)
                try XCTUnwrap(confirmations.first)(true)
                XCTAssertNil(h.engine.activeLease)
                XCTAssertTrue(h.power.mutations.isEmpty)
                try XCTUnwrap(confirmations.last)(true)
                XCTAssertEqual(h.engine.activeLease?.sessionID, "app-B")
                XCTAssertEqual(h.power.mutations, [true])
            }
        }
    }

    func testWakeCleanupCannotReopenTheGateForAnEarlierRequestOrALaterSleep() throws {
        try ServiceActor.sync {
            let gate = PowerChangeObserver.SleepGate()
            let h = try Harness(powerAllowsControl: { gate.allowsControl })
            try h.enable()
            let watch = try XCTUnwrap(h.guardians.created.last)
            let previousRenewals = watch.renewals
            gate.suspend()
            let wake = gate.suspend()
            XCTAssertFalse(gate.admits(issuedAt: 100))
            XCTAssertFalse(gate.allowsControl)
            XCTAssertTrue(try h.engine.advanceLiveness(now: 101, consoleUID: h.uid))
            XCTAssertEqual(watch.renewals, previousRenewals)
            XCTAssertEqual(try h.engine.status(now: 101).lastStop?.reason, .systemSleep)
            gate.suspend()
            gate.resume(after: wake, now: 102)
            XCTAssertFalse(gate.allowsControl)
            gate.resume(after: gate.suspend(), now: 103)
            XCTAssertFalse(gate.admits(issuedAt: 102))
            XCTAssertTrue(gate.admits(issuedAt: 103))
            XCTAssertEqual(h.power.mutations, [true, false])
        }
    }

    func testRequestDispatchedBeforeSleepCannotStartAfterWake() throws {
        try ServiceActor.sync {
            let gate = PowerChangeObserver.SleepGate()
            var now: TimeInterval = 100
            let h = try Harness(
                clock: { now }, continuousClock: { now }, powerAllowsControl: { gate.allowsControl })
            let request = try EngineRequest(Self.acOnly, target: XCTUnwrap(h.engine.controlTarget), issuedAt: now)
            gate.suspend()
            now += 2
            gate.resume(after: gate.suspend(), now: now)
            try h.pulse(now)

            // Delivery occurs only after wake cleanup. The original request is still within budget.
            @ServiceActor func deliver(_ request: EngineRequest) throws -> EngineSnapshot {
                let decoded = try JSONDecoder().decode(EngineRequest.self, from: JSONEncoder().encode(request))
                var result: Result<EngineSnapshot, Error>?
                h.engine.execute(
                    decoded, sessionID: "app-A", uid: h.uid, now: now, consoleUID: h.consoleUser,
                    isCurrent: { gate.admits(issuedAt: decoded.issuedAt) }, reply: { result = $0 })
                return try XCTUnwrap(result).get()
            }
            XCTAssertTrue(request.isOpen(at: now))
            XCTAssertThrowsError(try deliver(request))
            XCTAssertNil(h.engine.activeLease)
            XCTAssertNil(try h.owned())
            XCTAssertTrue(h.power.mutations.isEmpty)
            XCTAssertTrue(
                try deliver(EngineRequest(Self.acOnly, target: XCTUnwrap(h.engine.controlTarget), issuedAt: now))
                    .keepAwakeApplied)
            XCTAssertThrowsError(
                try deliver(
                    EngineRequest(.pause, target: XCTUnwrap(h.engine.controlTarget), issuedAt: request.issuedAt)))
            XCTAssertEqual(h.power.mutations, [true])
        }
    }

    func testNativeConfirmationCannotPublishARevokedActivation() throws {
        enum Change: CaseIterable { case suspended, deadline, heat, unplugged, clientGone, lidUnknown }
        try ServiceActor.sync {
            for change in Change.allCases {
                var open = true
                var current = true
                var elapsed = 100.0
                let h = try Harness(continuousClock: { elapsed }, powerAllowsControl: { open })
                let power = h.power
                power.afterMutation = { [unowned power] wrote in
                    guard wrote else { return }
                    switch change {
                    case .suspended: open = false
                    case .deadline: elapsed += Configuration.engineRequestTimeout
                    case .heat: power.value.thermal = .serious
                    case .unplugged: power.value.onAC = false
                    case .clientGone: current = false
                    case .lidUnknown: power.value.lidClosed = nil
                    }
                }
                var replies: [Result<EngineSnapshot, Error>] = []
                h.engine.execute(
                    try EngineRequest(Self.acOnly, target: XCTUnwrap(h.engine.controlTarget), issuedAt: 100),
                    sessionID: "app-A", uid: h.uid, now: 100, consoleUID: h.consoleUser,
                    isCurrent: { current }, reply: { replies.append($0) })
                XCTAssertEqual(replies.count, 1)
                if case .success(let snapshot) = replies.first {
                    XCTAssertFalse(snapshot.keepAwakeApplied, "\(change)")
                }
                XCTAssertEqual(h.power.mutations, [true, false], "\(change)")
                XCTAssertNil(try h.owned())
                XCTAssertFalse(try XCTUnwrap(h.guardians.created.first).isRunning)
                let status = try h.engine.status(now: 100)
                if change == .unplugged {
                    XCTAssertEqual(status.reason, .waitForAC)
                    XCTAssertEqual(status.countdownDeadline, 700)
                } else {
                    XCTAssertEqual(status.mode, .paused)
                }
            }
        }
    }

    func testSeparatePowerObservationsMustBothAllowTheWrite() throws {
        try ServiceActor.sync {
            let samples = [
                PowerSample(onAC: true, batteryPercent: 80),
                PowerSample(onAC: false, batteryPercent: 80),
                PowerSample(onAC: false, batteryPercent: 20),
                PowerSample(onAC: false),
                PowerSample(onAC: true, batteryPercent: 80, thermal: .serious),
                PowerSample(onAC: true, batteryPercent: 80, lidClosed: nil),
            ]
            for allowsBattery in [false, true] {
                for engineSample in samples {
                    for recoverySample in samples {
                        let h = try Harness(independentRecoveryPower: true)
                        let recoveryPower = try XCTUnwrap(h.recoveryPower)
                        var answer: (@ServiceActor () -> Void)?
                        h.health.deliverArm = { [unowned h] admission, reply in
                            answer = { [unowned h] in
                                reply(Result { try h.recovery.authorize(admission, now: 100, consoleUID: h.uid) })
                            }
                        }
                        let command = EngineCommand.start(
                            SessionOptions(
                                autoCloseMinutes: AutoClose(rawValue: 10)!,
                                battery: BatteryPolicy(allowsBattery: allowsBattery)))
                        var completed = false
                        h.engine.execute(
                            try EngineRequest(command, target: XCTUnwrap(h.engine.controlTarget), issuedAt: 100),
                            sessionID: "app-A", uid: h.uid, now: 100, consoleUID: h.consoleUser, isCurrent: { true },
                            reply: { _ in completed = true })
                        XCTAssertFalse(completed)
                        XCTAssertNil(
                            try h.recovery.sweep(now: 100, consoleUID: h.uid),
                            "Recovery can inspect a provisional reservation while the opener awaits its reply")
                        h.power.value = engineSample
                        recoveryPower.reading = recoverySample
                        try XCTUnwrap(answer)()
                        XCTAssertTrue(completed)
                        // Independent oracle over the samples above, not a second call to production policy.
                        func permitsWrite(_ sample: PowerSample) -> Bool {
                            sample.lidClosed != nil && sample.thermal == .nominal
                                && (sample.onAC || (allowsBattery && (sample.batteryPercent ?? 0) > 20))
                        }
                        let expected = permitsWrite(engineSample) && permitsWrite(recoverySample)
                        XCTAssertEqual(h.power.mutations, expected ? [true] : [])
                        XCTAssertEqual(h.power.readSleepDisabled(), expected)
                        _ = try h.engine.pause(sessionID: nil, now: 100)
                        XCTAssertNil(try h.owned())
                    }
                }
            }
        }
    }

    func testRecoveryCanDischargeAReservationBeforeItsEarlierReplyArrives() throws {
        try ServiceActor.sync {
            for onAC in [false, true] {
                let h = try Harness(independentRecoveryPower: true)
                let independent = try XCTUnwrap(h.recoveryPower)
                var answer: (@ServiceActor () -> Void)?
                h.health.deliverArm = { [unowned h] admission, reply in
                    let approval = Result { try h.recovery.authorize(admission, now: 100, consoleUID: h.uid) }
                    answer = { reply(approval) }
                }
                var result: Result<EngineSnapshot, Error>?
                h.engine.execute(
                    try EngineRequest(Self.acOnly, target: XCTUnwrap(h.engine.controlTarget), issuedAt: 100),
                    sessionID: "app-A", uid: h.uid, now: 100, consoleUID: h.consoleUser, isCurrent: { true },
                    reply: { result = $0 })
                let original = try XCTUnwrap(h.engine.activeLease)
                independent.reading.onAC = onAC
                independent.reading.thermal = onAC ? .critical : .nominal
                XCTAssertEqual(try h.recovery.sweep(now: 101, consoleUID: h.uid), onAC ? .end(.thermal) : .waitForAC)
                try XCTUnwrap(answer)()
                XCTAssertFalse(try XCTUnwrap(result).get().keepAwakeApplied)
                XCTAssertNil(try h.owned())
                XCTAssertTrue(h.power.mutations.isEmpty)
                h.health.deliverArm = nil
                independent.reading = h.power.value
                try h.pulse(102)
                try h.engine.tick(now: 102, consoleUID: h.uid)
                if onAC {
                    XCTAssertNil(h.engine.activeLease)
                    XCTAssertEqual(try h.engine.status(now: 102).lastStop?.reason, .thermal)
                    XCTAssertTrue(h.power.mutations.isEmpty)
                } else {
                    XCTAssertEqual(h.engine.activeLease?.generation, original.generation)
                    XCTAssertEqual(h.engine.activeLease?.timing, original.timing)
                    XCTAssertEqual(h.power.mutations, [true])
                }
            }
        }
    }

    func testEachHandshakeCanAdvanceOnlyItsOwnPhaseOnce() throws {
        try ServiceActor.sync {
            let h = try Harness()
            var signal: (@ServiceActor @Sendable (Result<Void, Error>) -> Void)?
            h.guardians.deliverReady = { signal = $0 }
            var arms = 0
            var authorize: (@ServiceActor () -> Void)?
            h.health.deliverArm = { [unowned h] admission, reply in
                arms += 1
                authorize = { [unowned h] in
                    reply(Result { try h.recovery.authorize(admission, now: 100, consoleUID: h.uid) })
                    reply(.failure(ServiceError("late response")))
                }
            }
            var replies: [Result<EngineSnapshot, Error>] = []
            h.engine.execute(
                try EngineRequest(Self.acOnly, target: XCTUnwrap(h.engine.controlTarget), issuedAt: 100),
                sessionID: "app-A", uid: h.uid, now: 100,
                consoleUID: h.consoleUser, isCurrent: { true }, reply: { replies.append($0) })
            let ready = try XCTUnwrap(signal)
            ready(.success(()))
            ready(.success(()))
            ready(.failure(ServiceError("late readiness")))
            XCTAssertEqual(arms, 1)
            XCTAssertTrue(replies.isEmpty)
            XCTAssertTrue(h.power.mutations.isEmpty)
            try XCTUnwrap(authorize)()
            XCTAssertEqual(replies.count, 1)
            XCTAssertTrue(try XCTUnwrap(replies.first).get().keepAwakeApplied)
            XCTAssertEqual(h.power.mutations, [true])
        }
    }

    func testCancellationWhileTheGuardianIsPendingCannotReachRecoveryOrPower() throws {
        try ServiceActor.sync {
            for stop in [StopReason.paused, .clientLost, .systemSleep] {
                let h = try Harness(independentRecoveryPower: true)
                var guardianReady: (@ServiceActor @Sendable (Result<Void, Error>) -> Void)?
                h.guardians.deliverReady = { guardianReady = $0 }
                h.health.beforeArm = { XCTFail("An invalidated attempt reached Recovery") }
                h.engine.execute(
                    try EngineRequest(Self.acOnly, target: XCTUnwrap(h.engine.controlTarget), issuedAt: 100),
                    sessionID: "app-A", uid: h.uid, now: 100, consoleUID: h.consoleUser, isCurrent: { true },
                    reply: { _ in })
                let writer = try XCTUnwrap(h.store.switchDuty())
                if stop == .clientLost {
                    h.engine.disconnect(sessionID: "app-A")
                } else {
                    _ = try h.engine.pause(sessionID: nil, now: 100, reason: stop)
                }
                try XCTUnwrap(guardianReady)(.success(()))
                XCTAssertEqual(try h.store.completed(writer), .ended)
                XCTAssertNil(h.engine.activeLease)
                XCTAssertNil(h.recovery.activeLease)
                XCTAssertTrue(h.power.mutations.isEmpty)
                XCTAssertEqual(try h.engine.status(now: 100).lastStop?.reason, stop)
            }
        }
    }

    func testCompetingEditDoesNotStopTheSessionOrReplaceTheAdmittedEdit() throws {
        try ServiceActor.sync {
            let h = try Harness()
            let original = try h.enable(.timed)
            var finishArm: (@ServiceActor () -> Void)?
            var firstReply: Result<EngineSnapshot, Error>?
            h.health.deliverArm = { [recovery = h.recovery, uid = h.uid] admission, reply in
                finishArm = {
                    reply(Result { try recovery.authorize(admission, now: 101, consoleUID: uid) })
                }
            }
            h.engine.execute(
                try EngineRequest(
                    .setDuration(minutes: AutoClose(rawValue: 60)!), target: XCTUnwrap(h.engine.controlTarget),
                    issuedAt: 101),
                sessionID: "app-A", uid: h.uid, now: 101, consoleUID: h.consoleUser, isCurrent: { true },
                reply: { firstReply = $0 })
            XCTAssertEqual(try h.engine.status(now: 101).autoCloseMinutes, original.autoCloseMinutes)
            XCTAssertThrowsError(
                try h.engine.execute(
                    .updatePolicy(BatteryPolicy(allowsBattery: false)),
                    sessionID: "app-A", uid: h.uid, now: 101, consoleUID: h.uid))
            XCTAssertTrue(h.power.lidOverride)
            try XCTUnwrap(finishArm)()
            XCTAssertEqual(try XCTUnwrap(firstReply).get().autoCloseMinutes, 60)
            XCTAssertEqual(h.engine.activeLease?.generation, original.sessionGeneration)
            XCTAssertEqual(h.power.mutations, [true])
        }
    }

    func testFirstBatteryObservationDuringCommitEndsExistingOverride() throws {
        try ServiceActor.sync {
            for batteryAtRecovery in [false, true] {
                for batteryAtEngine in [false, true] {
                    let h = try Harness(independentRecoveryPower: true)
                    let sensor = try XCTUnwrap(h.recoveryPower)
                    let initial = try h.enable()
                    let first = try XCTUnwrap(h.guardians.created.first)
                    let label = "recovery=\(batteryAtRecovery) engine=\(batteryAtEngine)"
                    sensor.reading.onAC = !batteryAtRecovery
                    h.power.onRefresh = { [weak h] in h?.power.value.onAC = !batteryAtEngine }
                    let edited = try h.engine.execute(
                        .updatePolicy(BatteryPolicy(allowsBattery: true)), sessionID: "app-A",
                        uid: h.uid, now: 101, consoleUID: h.uid)
                    let maintain = !batteryAtRecovery && !batteryAtEngine
                    XCTAssertEqual(edited.sessionGeneration, initial.sessionGeneration, label)
                    XCTAssertEqual(edited.session?.battery.allowsBattery, true, label)
                    XCTAssertEqual(edited.keepAwakeApplied, maintain, label)
                    XCTAssertEqual(first.isRunning, maintain, label)
                    XCTAssertEqual(h.power.mutations, maintain ? [true] : [true, false], label)
                    try h.engine.tick(now: 101, consoleUID: h.uid)
                    XCTAssertTrue(h.power.lidOverride, label)
                    XCTAssertEqual(h.guardians.created.count, maintain ? 1 : 2, label)
                    _ = try h.engine.pause(sessionID: "app-A", now: 101)
                }
            }
        }
    }

    func testRecoveryReleasesAnAppliedOverrideWithoutWaitingForEngineToReceiveApproval() throws {
        enum Outcome: CaseIterable { case waiting, failedRestore, failedSleep }
        try ServiceActor.sync {
            for outcome in Outcome.allCases {
                let h = try Harness(independentRecoveryPower: true)
                let sensor = try XCTUnwrap(h.recoveryPower)
                let old = try h.enable()
                let duty = try XCTUnwrap(h.store.switchDuty())
                sensor.reading.onAC = false
                h.power.failDisable = outcome == .failedRestore
                h.power.failSleepRequest = outcome == .failedSleep
                var response: Result<Bool, Error>?
                var deliver: EngineController.AuthorizationReply?
                var replies: [Result<EngineSnapshot, Error>] = []
                h.health.deliverArm = { [unowned h] admission, reply in
                    response = Result { try h.recovery.authorize(admission, now: 101, consoleUID: h.uid) }
                    deliver = reply
                }
                h.engine.execute(
                    try EngineRequest(
                        .updatePolicy(.init(allowsBattery: true)), target: XCTUnwrap(old.control.target), issuedAt: 101),
                    sessionID: "app-A", uid: h.uid, now: 101, consoleUID: h.consoleUser,
                    isCurrent: { true }, reply: { replies.append($0) })
                h.health.deliverArm = nil
                let authorization = try XCTUnwrap(response)
                XCTAssertTrue(replies.isEmpty)
                XCTAssertEqual(try h.engine.status(now: 101).session?.battery.allowsBattery, false)
                if outcome == .waiting {
                    XCTAssertFalse(try authorization.get())
                    XCTAssertEqual(try h.store.completed(duty), .waitingForAC)
                    XCTAssertEqual(h.power.mutations, [true, false])
                    XCTAssertEqual(h.recovery.activeLease?.battery.allowsBattery, false)
                } else {
                    XCTAssertThrowsError(try authorization.get())
                    XCTAssertNil(h.recovery.activeLease)
                    XCTAssertEqual(try h.store.switchDuty(), duty)
                    h.power.failDisable = false
                    h.power.failSleepRequest = false
                }
                // Even after reconnecting, Recovery cannot re-enable the old
                // override. A delayed or repeated positive reply cannot do it either.
                sensor.reading.onAC = true
                try h.recovery.sweep(now: 101, consoleUID: h.uid)
                XCTAssertFalse(h.power.lidOverride)
                XCTAssertNil(try h.owned())
                if outcome != .waiting { XCTAssertEqual(try h.store.completed(duty), .ended) }
                let finish = try XCTUnwrap(deliver)
                finish(authorization)
                finish(.success(true))
                XCTAssertEqual(replies.count, 1)
                if outcome == .waiting {
                    XCTAssertEqual(try replies[0].get().session?.battery.allowsBattery, true)
                    XCTAssertEqual(h.recovery.activeLease?.battery.allowsBattery, true)
                } else {
                    XCTAssertThrowsError(try replies[0].get())
                    XCTAssertNil(h.engine.activeLease)
                }
                XCTAssertFalse(h.power.lidOverride)
                XCTAssertFalse(try XCTUnwrap(h.guardians.created.first).isRunning)
                XCTAssertEqual(h.power.mutations.filter { $0 }.count, 1)
            }
        }
    }

    func testAnEditCannotHideAnObservedLossOfTheOwnedControl() throws {
        try ServiceActor.sync {
            for control: Bool? in [false, nil] {
                let h = try Harness(independentRecoveryPower: true)
                let old = try h.enable()
                let cause: StopReason = control == nil ? .systemStateUnknown : .externalSetting
                // Only Recovery sees the loss. Returning to true can never
                // establish that this is still the same activation.
                h.health.beforeArm = { [weak h] in h?.power.value.sleepDisabled = control }
                h.power.onRefresh = { [weak h] in h?.power.value.sleepDisabled = true }
                XCTAssertThrowsError(
                    try h.engine.execute(
                        .setDuration(minutes: AutoClose(rawValue: 30)!), sessionID: "app-A",
                        uid: h.uid, now: 101, consoleUID: h.uid))
                XCTAssertNil(h.recovery.activeLease)
                XCTAssertNil(h.engine.activeLease)
                XCTAssertEqual(h.recovery.revocation?.generation, old.sessionGeneration)
                XCTAssertEqual(h.recovery.revocation?.reason, cause)
                XCTAssertEqual(h.store.lastStop()?.reason, cause)
                XCTAssertEqual(h.power.mutations, [true, false])
                XCTAssertNil(try h.owned())
            }
        }
    }

    func testUnpluggingCannotConvertALostOverrideIntoAnAutomaticRestart() throws {
        enum Observer: CaseIterable { case engine, recovery, editAtEngine, editAtRecovery }
        try ServiceActor.sync {
            for observer in Observer.allCases {
                for control: Bool? in [false, nil] {
                    let h = try Harness(independentRecoveryPower: true)
                    let sensor = try XCTUnwrap(h.recoveryPower)
                    try h.enable()
                    let cause: StopReason = control == nil ? .systemStateUnknown : .externalSetting
                    let lose: @ServiceActor () -> Void = { [power = h.power] in
                        power.value.onAC = false
                        sensor.reading.onAC = false
                        power.value.sleepDisabled = control
                    }
                    switch observer {
                    case .engine:
                        lose()
                        try h.engine.tick(now: 101, consoleUID: h.uid)
                    case .recovery:
                        lose()
                        try h.recovery.sweep(now: 101, consoleUID: h.uid)
                    case .editAtEngine, .editAtRecovery:
                        if observer == .editAtEngine { h.power.onRefresh = lose }
                        if observer == .editAtRecovery { h.health.beforeArm = lose }
                        let edit = Result {
                            try h.engine.execute(
                                .setDuration(minutes: AutoClose(rawValue: 30)!), sessionID: "app-A",
                                uid: h.uid, now: 101, consoleUID: h.uid)
                        }
                        if observer == .editAtEngine {
                            XCTAssertEqual(try edit.get().lastStop?.reason, cause)
                        } else {
                            XCTAssertThrowsError(try edit.get())
                        }
                        h.power.onRefresh = nil
                        h.health.beforeArm = nil
                    }
                    h.power.value.onAC = true
                    sensor.reading.onAC = true
                    try h.pulse(102)
                    try h.engine.tick(now: 102, consoleUID: h.uid)
                    XCTAssertNil(h.engine.activeLease, "\(observer)")
                    XCTAssertNil(h.recovery.activeLease, "\(observer)")
                    XCTAssertEqual(h.store.lastStop()?.reason, cause, "\(observer)")
                    XCTAssertEqual(h.power.mutations, [true, false], "\(observer)")
                    XCTAssertNil(try h.owned(), "\(observer)")
                }
            }
        }
    }

    func testRecoveryEnforcesOldPowerLimitsAfterApprovalUntilEngineCommits() throws {
        try ServiceActor.sync {
            for acOnly in [true, false] {
                let h = try Harness(independentRecoveryPower: true)
                let sensor = try XCTUnwrap(h.recoveryPower)
                let original = BatteryPolicy(allowsBattery: !acOnly, stopPercent: BatteryStopPercent(rawValue: 50)!)
                let initial = try h.engine.execute(
                    .start(.init(autoCloseMinutes: .never, battery: original)),
                    sessionID: "app-A", uid: h.uid, now: 100, consoleUID: h.uid)
                var finish: (@ServiceActor () -> Void)?
                h.health.deliverArm = { [unowned h] admission, reply in
                    let decision = Result { try h.recovery.authorize(admission, now: 101, consoleUID: h.uid) }
                    XCTAssertEqual(try? decision.get(), true)
                    finish = { reply(decision) }
                }
                var answers: [Result<EngineSnapshot, Error>] = []
                h.engine.execute(
                    try EngineRequest(
                        .updatePolicy(.init(allowsBattery: true)),
                        target: XCTUnwrap(initial.control.target), issuedAt: 101),
                    sessionID: "app-A", uid: h.uid, now: 101, consoleUID: h.consoleUser,
                    isCurrent: { true }, reply: { answers.append($0) })
                h.health.deliverArm = nil
                XCTAssertTrue(answers.isEmpty)
                XCTAssertEqual(try h.engine.status(now: 101).session?.battery, original)
                XCTAssertNil(try h.engine.status(now: 101).committedEdit)
                // Only Recovery sees the transient unplug. Its approval is still in transit.
                sensor.reading.onAC = false
                sensor.reading.batteryPercent = 50
                let expected: KeepDecision = acOnly ? .waitForAC : .end(.lowBattery)
                XCTAssertEqual(try h.recovery.sweep(now: 101.25, consoleUID: h.uid), expected)
                XCTAssertNil(try h.owned())
                XCTAssertEqual(h.power.mutations, [true, false])
                sensor.reading.onAC = true
                try XCTUnwrap(finish)()
                XCTAssertEqual(answers.count, 1)
                XCTAssertEqual(h.power.mutations, [true, false])
                let result = try XCTUnwrap(answers.first).get()
                XCTAssertFalse(result.keepAwakeApplied)
                XCTAssertEqual(result.committedEdit != nil, acOnly)
                if acOnly {
                    XCTAssertEqual(result.sessionGeneration, initial.sessionGeneration)
                    XCTAssertEqual(result.session?.battery.allowsBattery, true)
                } else {
                    XCTAssertNil(result.session)
                    XCTAssertEqual(result.lastStop?.reason, .lowBattery)
                }
                try h.engine.tick(now: 102, consoleUID: h.uid)
                XCTAssertEqual(h.guardians.created.count, acOnly ? 2 : 1)
                XCTAssertEqual(h.power.mutations, acOnly ? [true, false, true] : [true, false])
            }
        }
    }

    func testRecoveryKeepsOriginalExpiryWhileApprovedExtensionIsInFlight() throws {
        try ServiceActor.sync {
            var elapsed: TimeInterval = 100
            let h = try Harness(continuousClock: { elapsed })
            let initial = try h.enable(.timed, minutes: 1)
            elapsed = 159.75
            try h.health.confirmPower(at: elapsed)
            var finish: (@ServiceActor () -> Void)?
            h.health.deliverArm = { [unowned h] admission, reply in
                let decision = Result { try h.recovery.authorize(admission, now: 101, consoleUID: h.uid) }
                XCTAssertEqual(try? decision.get(), true)
                finish = { reply(decision) }
            }
            var replies = 0
            h.engine.execute(
                try EngineRequest(
                    .setDuration(minutes: .never), target: XCTUnwrap(initial.control.target), issuedAt: elapsed),
                sessionID: "app-A", uid: h.uid, now: 101, consoleUID: h.consoleUser, isCurrent: { true },
                reply: { _ in replies += 1 })
            XCTAssertEqual(replies, 0)
            XCTAssertEqual(h.recovery.nextCheckDelay(now: 101, continuousNow: elapsed), 0.25)
            elapsed = 160
            XCTAssertEqual(try h.recovery.sweep(now: 101.25, consoleUID: h.uid), .end(.timerExpired))
            XCTAssertEqual(h.power.mutations, [true, false])
            try XCTUnwrap(finish)()
            XCTAssertEqual(replies, 1)
            XCTAssertNil(h.engine.activeLease)
            XCTAssertNil(h.recovery.activeLease)
            XCTAssertEqual(h.store.lastStop()?.reason, .timerExpired)
        }
    }

    func testCommittedExtensionRetiresTheOldTimerBeforeAnyHeartbeat() throws {
        try ServiceActor.sync {
            for waiting in [true, false] {
                var elapsed: TimeInterval = 100
                let h = try Harness(continuousClock: { elapsed })
                h.power.value.onAC = !waiting
                let options = SessionOptions(
                    autoCloseMinutes: AutoClose(rawValue: 1)!, battery: .init(allowsBattery: false))
                let initial = try h.engine.execute(
                    .start(options), sessionID: "app-A", uid: h.uid, now: 100, consoleUID: h.uid)
                elapsed = 159.99
                try h.health.confirmPower(at: elapsed)
                let changed = try h.engine.execute(
                    .setDuration(minutes: .never), sessionID: "app-A", uid: h.uid, now: 101, consoleUID: h.uid)
                XCTAssertEqual(changed.autoCloseMinutes, 0)
                XCTAssertEqual(changed.sessionGeneration, initial.sessionGeneration)
                elapsed = 160
                XCTAssertNil(try h.recovery.sweep(now: 101.01, consoleUID: h.uid))
                XCTAssertEqual(h.recovery.activeLease?.timing, .unlimited)
                XCTAssertEqual(h.recovery.activeLease?.generation, initial.sessionGeneration)
                XCTAssertEqual(h.power.mutations, waiting ? [] : [true])
                try h.engine.tick(now: 101.01, consoleUID: h.uid)
                XCTAssertEqual(h.engine.activeLease?.generation, initial.sessionGeneration)
                _ = try h.engine.pause(sessionID: nil, now: 102)
            }
        }
    }

    func testAnEditCannotKeepOrReinstateAnOverrideAfterUnplugging() throws {
        enum Event: CaseIterable { case power, heartbeat, health }
        @ServiceActor func verify(
            _ edit: EngineCommand, previous: Bool, proposed: Bool, approved: Bool,
            recoveryFirst: Bool, event: Event, reconnect: Bool
        ) throws {
            let h = try Harness()
            let initial = try h.enable(previous ? .timed : .automatic, minutes: 10)
            let guardian = try XCTUnwrap(h.guardians.created.first)
            var authorize: (@ServiceActor () throws -> Bool)?
            var complete: EngineController.AuthorizationReply?
            var replies: [Result<EngineSnapshot, Error>] = []
            h.health.deliverArm = { [recovery = h.recovery, uid = h.uid] admission, reply in
                authorize = { try recovery.authorize(admission, now: 101, consoleUID: uid) }
                complete = reply
            }
            h.engine.execute(
                try EngineRequest(edit, target: XCTUnwrap(h.engine.controlTarget), issuedAt: 101),
                sessionID: "app-A", uid: h.uid, now: 101, consoleUID: h.consoleUser,
                isCurrent: { true }, reply: { replies.append($0) })
            h.health.deliverArm = nil
            let admit = try XCTUnwrap(authorize)
            let early = approved ? try admit() : nil
            h.power.value.onAC = false
            if recoveryFirst { try h.recovery.sweep(now: 101, consoleUID: h.uid) }
            switch event {
            case .power: try h.engine.tick(now: 101, consoleUID: h.uid)
            case .heartbeat: _ = try h.engine.heartbeat(sessionID: "app-A", now: 101, consoleUID: h.uid)
            case .health: try h.engine.advanceLiveness(now: 101, consoleUID: h.uid)
            }
            let hold = previous && proposed
            let pending = try h.engine.status(now: 101)
            XCTAssertEqual(pending.sessionGeneration, initial.sessionGeneration)
            XCTAssertNil(pending.committedEdit)
            XCTAssertEqual(pending.session?.battery.allowsBattery, previous)
            XCTAssertEqual(pending.autoCloseMinutes, initial.autoCloseMinutes)
            XCTAssertEqual(pending.reason, hold ? .run : .waitForAC)
            XCTAssertEqual(pending.keepAwakeApplied, hold)
            XCTAssertEqual(guardian.isRunning, hold)
            XCTAssertEqual(try h.owned(), hold ? initial.sessionGeneration : nil)
            XCTAssertTrue(replies.isEmpty)
            h.power.value.onAC = reconnect
            try h.recovery.sweep(now: 101, consoleUID: h.uid)
            let mayWrite = try early ?? admit()
            XCTAssertEqual(mayWrite, approved || hold)
            let finish = try XCTUnwrap(complete)
            finish(.success(mayWrite))
            finish(.success(true))
            XCTAssertEqual(replies.count, 1)
            let committed = try XCTUnwrap(replies.first).get()
            XCTAssertEqual(committed.session?.battery.allowsBattery, proposed)
            XCTAssertEqual(committed.sessionGeneration, initial.sessionGeneration)
            if case .setDuration = edit { XCTAssertEqual(committed.autoCloseMinutes, 30) }
            XCTAssertEqual(h.power.mutations, hold ? [true] : [true, false])
            // Any new override needs a fresh journal and guardian.
            try h.engine.tick(now: 101, consoleUID: h.uid)
            let resume = reconnect || proposed
            XCTAssertEqual(h.power.lidOverride, resume)
            XCTAssertEqual(h.guardians.created.count, !hold && resume ? 2 : 1)
            let id = try XCTUnwrap(committed.committedEdit)
            XCTAssertTrue(h.recoveryStore.committedEdit(id))
            XCTAssertEqual(try h.engine.status(now: 101).committedEdit, id)
            let paused = try h.engine.pause(sessionID: nil, now: 101)
            XCTAssertEqual(paused.committedEdit, id)
            XCTAssertNil(try h.owned())
        }
        try ServiceActor.sync {
            let duration = AutoClose(rawValue: 30)!
            var cases = 0
            for previous in [false, true] {
                let edits: [(EngineCommand, Bool)] = [
                    (.setDuration(minutes: duration), previous),
                    (.updatePolicy(.init(allowsBattery: false)), false),
                    (.updatePolicy(.init(allowsBattery: true)), true),
                ]
                for (edit, proposed) in edits {
                    for approved in [false, true] {
                        for recoveryFirst in [false, true] {
                            for event in Event.allCases {
                                for reconnect in [false, true] {
                                    try verify(
                                        edit, previous: previous, proposed: proposed, approved: approved,
                                        recoveryFirst: recoveryFirst, event: event, reconnect: reconnect)
                                    cases += 1
                                }
                            }
                        }
                    }
                }
            }
            XCTAssertEqual(cases, 144)
        }
    }

    func testWithdrawnEditCannotOutlivePauseOrRestorationFailure() throws {
        enum Outcome: CaseIterable { case pause, failedRestore, criticalBattery }
        for outcome in Outcome.allCases {
            let cancelled = expectation(description: "Edit cancelled after \(outcome)")
            cancelled.assertForOverFulfill = true
            try ServiceActor.sync {
                let h = try Harness()
                try h.enable()
                var finish: EngineController.AuthorizationReply?
                h.health.deliverArm = { _, reply in finish = reply }
                h.engine.execute(
                    try EngineRequest(
                        .updatePolicy(.init(allowsBattery: true)), target: XCTUnwrap(h.engine.controlTarget),
                        issuedAt: 101),
                    sessionID: "app-A", uid: h.uid, now: 101, consoleUID: h.consoleUser,
                    isCurrent: { true },
                    reply: { result in
                        if case .success = result { XCTFail("Cancelled edit succeeded") }
                        cancelled.fulfill()
                    })
                h.power.value.onAC = false
                switch outcome {
                case .pause:
                    try h.engine.tick(now: 101, consoleUID: h.uid)
                    _ = try h.engine.pause(sessionID: "app-A", now: 101)
                case .failedRestore:
                    h.power.failDisable = true
                    XCTAssertThrowsError(try h.engine.tick(now: 101, consoleUID: h.uid))
                    XCTAssertNotNil(try h.owned())
                    h.power.failDisable = false
                    try h.recovery.sweep(now: 101, consoleUID: h.uid)
                case .criticalBattery:
                    h.power.value.batteryPercent = 10
                    try h.engine.tick(now: 101, consoleUID: h.uid)
                    XCTAssertEqual(try h.engine.status(now: 101).lastStop?.reason, .lowBattery)
                }
                h.power.value.onAC = true
                try XCTUnwrap(finish)(.success(true))
                XCTAssertNil(h.engine.activeLease)
                XCTAssertNil(try h.owned())
                XCTAssertFalse(h.power.lidOverride)
                XCTAssertEqual(h.power.mutations.filter { $0 }.count, 1)
            }
            // Cancellation replies are queued outside the transaction lock.
            wait(for: [cancelled], timeout: 1)
        }
    }

    func testEditingCannotMoveThePreviousClientDeadlineWhileRecoveryIsPending() throws {
        try ServiceActor.sync {
            for command in [EngineCommand.setDuration(minutes: .never), .updatePolicy(.init(allowsBattery: false))] {
                var awake: TimeInterval = 100
                let h = try Harness(clock: { awake }, continuousClock: { awake + 300 })
                let original = try h.enable(.timed)
                let expiry = awake + Configuration.clientTimeout
                // Keep both services healthy, but do not renew the App's contract.
                for time in stride(from: awake + 1, through: expiry - 1, by: 1) {
                    awake = time
                    try h.pulse(awake)
                    _ = try h.engine.advanceLiveness(now: awake, consoleUID: h.uid)
                }
                h.health.deliverArm = { _, _ in }
                h.engine.execute(
                    try EngineRequest(command, target: XCTUnwrap(h.engine.controlTarget), issuedAt: awake + 300),
                    sessionID: "app-A", uid: h.uid, now: awake, consoleUID: h.consoleUser,
                    isCurrent: { true }, reply: { _ in })
                XCTAssertTrue(h.engine.isPreparing)
                XCTAssertFalse(h.engine.needsStatusProbe(now: awake + 3))
                XCTAssertEqual(h.engine.renewableLease?.clientPulse, expiry - Configuration.clientTimeout)
                XCTAssertEqual(try h.engine.status(now: awake).control, original.control)
                for offset in [1.0, 0.25, 0.0] {
                    awake = expiry - offset
                    XCTAssertEqual(h.engine.nextCheckDelay(now: awake, continuousNow: awake + 300), offset)
                }
                try h.engine.tick(now: awake, consoleUID: h.uid)
                XCTAssertEqual(try h.engine.status(now: awake).lastStop?.reason, .clientLost)
                XCTAssertEqual(h.power.mutations, [true, false])
            }
        }
    }

    func testPendingTimerEditCannotRenewTheOldGuardianPastItsDeadline() throws {
        try ServiceActor.sync {
            var awake: TimeInterval = 100
            var elapsed: TimeInterval = 100
            let h = try Harness(clock: { awake }, continuousClock: { elapsed }, independentRecoveryPower: true)
            try h.enable(.timed, minutes: 1)
            let guardProcess = try XCTUnwrap(h.guardians.created.last)
            for time in stride(from: 102, through: 156, by: 2) {
                awake = Double(time)
                elapsed = awake
                try h.pulse(awake)
                _ = try h.engine.heartbeat(sessionID: "app-A", now: awake, consoleUID: h.uid)
            }
            var lateAdmission: (@ServiceActor () -> Void)?
            h.health.deliverArm = { [unowned h] admission, reply in
                lateAdmission = { [unowned h] in
                    reply(Result { try h.recovery.authorize(admission, now: awake, consoleUID: h.uid) })
                }
            }
            h.engine.execute(
                try EngineRequest(
                    .setDuration(minutes: AutoClose(rawValue: 60)!), target: XCTUnwrap(h.engine.controlTarget),
                    issuedAt: elapsed),
                sessionID: "app-A", uid: h.uid, now: awake, consoleUID: h.consoleUser, isCurrent: { true },
                reply: { _ in })
            let lastRenewal = try XCTUnwrap(guardProcess.lastGrant?.restoreBy)
            XCTAssertLessThanOrEqual(lastRenewal, 160 + Configuration.sessionStopGrace)
            XCTAssertNotNil(lateAdmission)
            elapsed = 159.5
            _ = try h.engine.advanceLiveness(now: awake, consoleUID: h.uid)
            XCTAssertEqual(guardProcess.lastGrant?.restoreBy, lastRenewal)
            elapsed = 160
            XCTAssertTrue(try h.engine.advanceLiveness(now: awake, consoleUID: h.uid))
            try XCTUnwrap(lateAdmission)()
            XCTAssertEqual(try h.engine.status(now: awake).lastStop?.reason, .timerExpired)
            XCTAssertEqual(h.power.mutations, [true, false])
        }
    }

    func testLastOwnerCheckMustStillSpendTheOriginalGrant() throws {
        try ServiceActor.sync {
            for delay in [4.999, 5.0, 5.349, 8.0] {
                var now = 100.0
                let h = try Harness(clock: { now }, continuousClock: { now })
                let store = h.store
                let command = EngineCommand.start(
                    SessionOptions(autoCloseMinutes: .never, battery: BatteryPolicy(allowsBattery: false)))
                let request = try EngineRequest(command, target: XCTUnwrap(h.engine.controlTarget), issuedAt: now)
                var replies = 0
                h.engine.execute(
                    request, sessionID: "app-A", uid: h.uid, now: now, consoleUID: h.consoleUser,
                    isCurrent: {
                        if case .possibleWrite = store.evidence() { now = 100 + delay }
                        return true
                    }, reply: { _ in replies += 1 })
                XCTAssertEqual(replies, 1)
                XCTAssertEqual(now, 100 + delay)
                XCTAssertEqual(h.power.mutations, delay < 5 ? [true] : [], "delay=\(delay)")
                XCTAssertEqual(try h.owned() != nil, delay < 5)
                XCTAssertEqual(h.power.sleepRequests, 0)
            }
        }
    }

    func testKnownUnsubmittedIntentDoesNotClearAnExternalWrite() throws {
        try ServiceActor.sync {
            let h = try Harness()
            let store = h.store
            let power = h.power
            var enteredFinalCheck = false
            power.onRefresh = {
                if case .possibleWrite = store.evidence() {
                    enteredFinalCheck = true
                    power.value.sleepDisabled = true
                    power.lidOverride = true
                }
            }
            defer { power.onRefresh = nil }
            _ = try? h.enable(.timed)
            XCTAssertTrue(enteredFinalCheck)
            XCTAssertNil(try h.owned())
            XCTAssertTrue(power.lidOverride)
            XCTAssertTrue(power.mutations.isEmpty)
            XCTAssertEqual(power.sleepRequests, 0)
        }
    }

    func testPreviousTimerCanExpireAfterJournalingAnEditedWaitingSession() throws {
        try ServiceActor.sync {
            var elapsed: TimeInterval = 100
            let h = try Harness(continuousClock: { elapsed }, independentRecoveryPower: true)
            let recoveryPower = try XCTUnwrap(h.recoveryPower)
            h.power.value.onAC = false
            recoveryPower.reading.onAC = false
            let initial = try h.engine.execute(
                .start(
                    SessionOptions(
                        autoCloseMinutes: AutoClose(rawValue: 1)!, battery: BatteryPolicy(allowsBattery: false))),
                sessionID: "app-A", uid: h.uid, now: 100, consoleUID: h.uid)
            XCTAssertEqual(initial.reason, .waitForAC)

            elapsed = 159.99
            try h.health.confirmPower(at: elapsed)
            h.power.value.onAC = true
            recoveryPower.reading.onAC = true
            let store = h.store
            h.power.onRefresh = {
                if case .possibleWrite = store.evidence() { elapsed = 160 }
            }
            let result = try h.engine.execute(
                .setDuration(minutes: AutoClose(rawValue: 60)!), sessionID: "app-A", uid: h.uid, now: 100,
                consoleUID: h.uid)
            XCTAssertEqual(elapsed, 160)
            XCTAssertEqual(result.mode, .paused)
            XCTAssertEqual(result.reason, .end(.timerExpired))
            XCTAssertEqual(store.ownershipWriteCount, 2)
            XCTAssertNil(try h.owned())
            XCTAssertTrue(h.power.mutations.isEmpty)
            XCTAssertEqual(h.power.sleepRequests, 0)
        }
    }
}
