import Darwin
import LidKeepCore
import XCTest

@testable import LidKeepSystem

@ServiceActor
private final class SettingState {
    var preference = false
    var applied: Bool? = false
    var reflectWrites = false
    var failRestoreWrite = false
    var failFallback = false
    var writes: [Bool] = []
    var fallbacks = 0

    func writePreference(_ disabled: Bool) throws {
        if !disabled && failRestoreWrite { throw ServiceError("write failed") }
        writes.append(disabled)
        preference = disabled
        if reflectWrites { applied = disabled }
    }
}

private final class DelayedPreferencePower: KeepAwakeApplying {
    let io = SettingState()
    let setting: GlobalSleepSetting

    init() {
        let io = self.io
        setting = GlobalSleepSetting(
            restorePreference: { try io.writePreference(false) },
            fallbackRestore: {
                io.fallbacks += 1
                if io.failFallback { throw ServiceError("fallback failed") }
                io.preference = false
                if io.reflectWrites { io.applied = false }
            })
    }

    func sample() -> PowerSample { PowerSample(onAC: true, batteryPercent: 80, sleepDisabled: io.applied) }
    func readSleepDisabled() -> Bool? { io.applied }
    var observation: (@ServiceActor @Sendable (Bool?) -> Void)?
    func observeSleepSetting(after delay: TimeInterval, _ reply: @escaping @ServiceActor @Sendable (Bool?) -> Void) {
        observation = reply
    }
    func enableKeepAwake(beforeWrite: () throws -> Void) throws {
        try beforeWrite()
        try io.writePreference(true)
    }
    func restoreSleep() throws { try setting.restore() }
    func prepareLidSleep() throws -> PreparedLidSleep? { nil }
}

private final class RecordingGuardian: SessionGuarding {
    var isRunning = true
    func confirmReady(_ completion: @escaping @ServiceActor @Sendable (Result<Void, Error>) -> Void) {
        completion(.success(()))
    }
    func renew(_ deadlines: SessionProtection.Deadlines, request: TimeInterval?) throws {}
    func disarm() throws { isRunning = false }
}

final class LidSleepRequestTests: XCTestCase {
    private enum Event {
        case read, connect, checkOwners, sleep, close, retry
    }

    /// Only the recording adapter can receive a synthetic authorization.
    private static func run(
        _ first: NSDictionary?, _ second: NSDictionary?, connection: UInt32 = 71, result: Int32 = 0,
        owners: LidSleepAssertions = .observed([])
    ) -> [Event] {
        var events: [Event] = []
        var current = first
        let request = LidSleepRequest(
            snapshot: {
                events.append(.read)
                return current
            },
            connect: {
                events.append(.connect)
                return connection
            },
            close: {
                XCTAssertEqual($0, connection)
                events.append(.close)
                return 0
            },
            assertions: {
                events.append(.checkOwners)
                current = second
                return owners
            },
            submit: {
                XCTAssertEqual($0, connection)
                events.append(.sleep)
                return result
            })
        do { try request.prepare()?.perform(whileCurrent: { true }) } catch { events.append(.retry) }
        return events
    }

    private static var eligible: NSDictionary {
        ["SleepDisabled": false, "AppleClamshellState": true, "AppleClamshellCausesSleep": true]
    }

    func testARequestNeedsTwoCompleteObservationsAndOneLiveConnection() {
        enum Decision { case veto, retry, request }
        let flags: [Bool?] = [false, true, nil]
        var rows: [(NSDictionary?, Decision)] = [(nil, .retry)]
        for disabled in flags {
            for closed in flags {
                for policy in flags {
                    let values = [
                        "SleepDisabled": disabled, "AppleClamshellState": closed, "AppleClamshellCausesSleep": policy,
                    ].compactMapValues { $0 }
                    let decision: Decision
                    switch (disabled, closed, policy) {
                    case (true, _, _), (false, false, _), (false, true, false): decision = .veto
                    case (false, true, true): decision = .request
                    default: decision = .retry
                    }
                    rows.append((values as NSDictionary, decision))
                }
            }
        }

        var requests = 0
        for (first, initial) in rows {
            for (second, final) in rows {
                let actual = Self.run(first, second)
                let expected: [Event]
                switch (initial, final) {
                case (.veto, _): expected = [.read]
                case (.retry, _): expected = [.read, .retry]
                case (.request, .veto): expected = [.read, .connect, .checkOwners, .read, .close]
                case (.request, .retry): expected = [.read, .connect, .checkOwners, .read, .close, .retry]
                case (.request, .request): expected = [.read, .connect, .checkOwners, .read, .sleep, .close]
                }
                XCTAssertEqual(actual, expected)
                if actual.contains(.sleep) { requests += 1 }
            }
        }
        XCTAssertEqual(rows.count * rows.count, 784)
        XCTAssertEqual(requests, 1)
    }

    func testRegistryNumbersStringsAndNullCannotStandInForBooleans() {
        for key in ["SleepDisabled", "AppleClamshellState", "AppleClamshellCausesSleep"] {
            for value in [NSNumber(value: 0), NSNumber(value: 1), "true", NSNull()] as [Any] {
                let invalid = NSMutableDictionary(dictionary: Self.eligible)
                invalid[key] = value
                XCTAssertEqual(Self.run(invalid, Self.eligible), [.read, .retry])
                XCTAssertEqual(
                    Self.run(Self.eligible, invalid), [.read, .connect, .checkOwners, .read, .close, .retry])
            }
        }
    }

    func testAConnectionIsClosedExactlyOnceEvenWhenSubmissionFails() {
        XCTAssertEqual(Self.run(Self.eligible, Self.eligible, connection: 0), [.read, .connect, .retry])
        XCTAssertEqual(
            Self.run(Self.eligible, Self.eligible, result: -1),
            [.read, .connect, .checkOwners, .read, .sleep, .close, .retry])
    }

    func testAnotherOwnersClaimVetoesSleepAndAnUnreadableTableRequiresRetry() {
        XCTAssertEqual(
            Self.run(Self.eligible, Self.eligible, owners: .observed([77])),
            [.read, .connect, .checkOwners, .close])
        XCTAssertEqual(
            Self.run(Self.eligible, Self.eligible, owners: .unavailable),
            [.read, .connect, .checkOwners, .close, .retry])
    }

    func testBothRestorersRespectTheCurrentOwnerEvenWithStaleLidProperties() throws {
        try ServiceActor.sync {
            for kind in ["UserIsActive", "DisplayWake", "PreventSystemSleep"] {
                for engineFirst in [false, true] {
                    for stillActive in [false, true] {
                        let h = try Harness()
                        h.power.value.lidClosed = true
                        try h.enable()
                        let claim = LidSleepAssertions.inspect([77: [["AssertType": kind, "AppliesOnLidClose": true]]])
                        XCTAssertEqual(h.recovery.checkControlAccess(.available, assertions: claim), .blocked)
                        let current: LidSleepAssertions = stillActive ? claim : .observed([])
                        var events: [Event] = []
                        h.power.beforeSleepRequest = {
                            events.append(contentsOf: Self.run(Self.eligible, Self.eligible, owners: current))
                        }
                        if engineFirst { _ = try h.engine.pause(sessionID: nil, now: 101) }
                        _ = try h.recovery.sweep(now: 101, consoleUID: h.uid)
                        try h.engine.tick(now: 101.25, consoleUID: h.uid)
                        XCTAssertNil(try h.owned())
                        XCTAssertEqual(h.power.mutations, [true, false])
                        XCTAssertEqual(events.filter { $0 == .close }.count, 1)
                        XCTAssertEqual(events.filter { $0 == .sleep }.count, stillActive ? 0 : 1)
                    }
                }
            }
        }
    }
}

final class GlobalSleepSettingTests: XCTestCase {
    func testRestorationCancelsPreferenceBeforeRegistryHasAppliedIt() throws {
        try ServiceActor.sync {
            let power = DelayedPreferencePower()
            try power.enableKeepAwake(beforeWrite: {})
            XCTAssertTrue(power.io.preference)
            XCTAssertEqual(power.io.applied, false)
            try power.setting.restore()
            XCTAssertEqual(power.io.writes, [true, false])
            power.io.applied = power.io.preference  // Simulated late powerd notification.
            XCTAssertEqual(power.io.applied, false)
            XCTAssertEqual(power.io.fallbacks, 0)
        }
    }

    func testFallbackCancelsPreferenceEvenWhenRegistryAlreadyReportsFalse() throws {
        try ServiceActor.sync {
            let power = DelayedPreferencePower()
            power.io.preference = true
            power.io.failRestoreWrite = true
            try power.setting.restore()
            XCTAssertEqual(power.io.fallbacks, 1)
            XCTAssertFalse(power.io.preference)
        }
    }

    func testUnknownOrUnchangedRegistryCannotAcknowledgeRestoration() throws {
        try ServiceActor.sync {
            for applied in [true, nil] as [Bool?] {
                let power = DelayedPreferencePower()
                power.io.preference = true
                power.io.applied = applied
                let h = try Harness()
                try h.enable()
                let duty = try XCTUnwrap(h.store.switchDuty())
                for store in [h.store, h.recoveryStore, h.store] {
                    let restoration = SleepRestoration(store: store, power: power, bootID: "boot-A")
                    XCTAssertThrowsError(try store.withLock { try restoration.finish(duty) }) {
                        XCTAssertTrue($0 is SleepRestoration.Pending)
                    }
                    XCTAssertEqual(try store.switchDuty(), duty)
                    XCTAssertFalse(store.switchReturned(for: duty))
                }
                power.io.applied = false
                let restoration = SleepRestoration(store: h.store, power: power, bootID: "boot-A")
                try h.store.withLock { try restoration.finish(duty) }
                XCTAssertNil(try h.owned())
                XCTAssertEqual(power.io.writes, [false])
                XCTAssertEqual(power.io.fallbacks, 0)
            }
        }
    }

    func testPendingEnableCannotOutliveEngineAndRecoveryCleanup() throws {
        try ServiceActor.sync {
            let folder = Harness.directory(for: UUID())
            defer { try? FileManager.default.removeItem(at: folder) }
            let store = try RootStore(directory: folder, owner: getuid())
            let power = DelayedPreferencePower()
            let uid = UInt32(getuid())
            let recovery = RecoveryController(store: store, power: power, bootID: "boot", continuousClock: nil)
            try recovery.start()
            let pulse = RecoveryPulse(
                bootID: "boot", uptime: 100, desktopAllowsControl: true, instanceID: recovery.instanceID,
                powerDeadline: 105)
            let guardian = RecordingGuardian()
            let engine = EngineController(
                store: store, power: power, bootID: "boot", continuousClock: nil,
                clientIsCurrent: { _, _ in true }, recoveryPulse: { pulse },
                revokeRecovery: { recovery.revoke($0, reason: $1) },
                armRecovery: { admission, reply in
                    reply(Result { try recovery.authorize(admission, now: 100, consoleUID: uid) })
                },
                makeSessionGuardian: { _ in guardian })
            try engine.start()
            let options = SessionOptions(autoCloseMinutes: .never, battery: BatteryPolicy(allowsBattery: true))
            let request = try EngineRequest(.start(options), target: XCTUnwrap(engine.controlTarget), issuedAt: 100)
            engine.execute(
                request, sessionID: "app", uid: uid, now: 100, consoleUID: { uid }, isCurrent: { true },
                reply: { if case .success(let status) = $0 { XCTAssertFalse(status.keepAwakeApplied) } })
            let late = try XCTUnwrap(power.observation)
            XCTAssertNil(try recovery.sweep(now: 100.25, consoleUID: uid))
            XCTAssertTrue(power.io.preference)
            _ = try engine.pause(sessionID: nil, now: 100.3)
            late(true)
            _ = try recovery.sweep(now: 100.3, consoleUID: uid)
            XCTAssertEqual(power.io.writes, [true, false])
            XCTAssertNil(try store.ownership())
            XCTAssertFalse(engine.hasWork)
            XCTAssertFalse(guardian.isRunning)
            XCTAssertNil(recovery.nextCheckDelay(now: 100.3, continuousNow: 100.3))
            power.io.applied = power.io.preference
            XCTAssertEqual(power.io.applied, false)
        }
    }
}

/// The clocks, kernel view and callback queue are independently controlled.
/// Both services open their own real journal lock. No host preference is touched.
@ServiceActor
private final class SettingProbe {
    let h: Harness
    private final class Clock { var time = 100.0 }
    private let clock = Clock()
    private var next: (@ServiceActor @Sendable (Bool?) -> Void)?
    private(set) var replies: [Result<EngineSnapshot, Error>] = []
    private(set) var delays: [TimeInterval] = []
    var now: TimeInterval { clock.time }

    init(within: TimeInterval = Configuration.engineRequestTimeout) throws {
        let clock = clock
        h = try Harness(clock: { clock.time }, continuousClock: { clock.time })
        h.power.afterMutation = { [weak power = h.power] value in
            if value { power?.value.sleepDisabled = false }
        }
        h.power.onObserve = { [weak self] delay, reply in
            guard let self else { return }
            XCTAssertNil(self.next)
            self.delays.append(delay)
            self.next = reply
        }
        let command = EngineCommand.start(
            SessionOptions(autoCloseMinutes: .never, battery: BatteryPolicy(allowsBattery: false)))
        let request = try EngineRequest(
            command, target: XCTUnwrap(h.engine.controlTarget), issuedAt: now, within: within)
        h.engine.execute(
            request, sessionID: "app-A", uid: h.uid, now: now, consoleUID: h.consoleUser,
            isCurrent: { true }, reply: { [weak self] in self?.replies.append($0) })
        XCTAssertNotNil(next)
        XCTAssertNil(h.engine.renewableLease)
        XCTAssertTrue(replies.isEmpty)
    }

    func takeRead() throws -> @ServiceActor @Sendable (Bool?) -> Void {
        defer { next = nil }
        return try XCTUnwrap(next)
    }

    func advance(to time: TimeInterval) { clock.time = time }

    func deliver(_ value: Bool?, after elapsed: TimeInterval) throws {
        clock.time = 100 + elapsed
        h.power.value.sleepDisabled = value
        try takeRead()(value)
    }
}

final class SettingTransactionTests: XCTestCase {
    func testActivationUsesTheOriginalGrantAcrossSchedulingAndRegistryDelays() throws {
        try ServiceActor.sync {
            for delay in [0.04, 0.196, 0.199, 0.2, 0.201, 0.23, 0.273, 0.82, 1.17, 4.999, 5, 5.001] {
                let probe = try SettingProbe()
                let h = probe.h
                let duty = try XCTUnwrap(h.store.switchDuty())
                let guardian = try XCTUnwrap(h.guardians.created.first)
                try probe.deliver(false, after: 0.005)
                try probe.deliver(nil, after: 0.02)
                XCTAssertEqual(h.store.observeSwitch(), .unsettled)
                XCTAssertEqual(h.store.progress(for: duty), .writePending)
                XCTAssertFalse(try h.engine.status(now: probe.now).keepAwakeApplied)
                XCTAssertEqual(guardian.renewals.count, 1)
                XCTAssertEqual(guardian.lastGrant?.renewBefore, 105)
                XCTAssertEqual(h.power.mutations, [true])
                XCTAssertNil(try h.recovery.sweep(now: probe.now, consoleUID: h.uid))
                XCTAssertEqual(try h.owned(), duty.generation)
                XCTAssertEqual(probe.delays.count, 3)
                XCTAssertGreaterThan(probe.delays[2], probe.delays[1])
                try probe.deliver(true, after: delay)
                XCTAssertEqual(probe.replies.count, 1)
                let applied = (try? probe.replies.first?.get().keepAwakeApplied) == true
                XCTAssertEqual(applied, delay < 5, "delay \(delay)")
                XCTAssertEqual(h.power.mutations, applied ? [true] : [true, false])
                XCTAssertEqual(guardian.isRunning, applied)
                XCTAssertEqual(h.store.progress(for: duty) == .applied, applied)
                if applied {
                    XCTAssertNil(try h.recovery.sweep(now: probe.now, consoleUID: h.uid))
                    XCTAssertEqual(h.store.observeSwitch(), .owned(duty))
                    _ = try h.engine.pause(sessionID: nil, now: probe.now)
                }
                XCTAssertNil(try h.owned())
                XCTAssertEqual(probe.delays.count, 3)
            }
        }
    }

    func testLaterEvidenceCannotExtendTheWriterOrCommandDeadline() throws {
        try ServiceActor.sync {
            for (duration, delay) in [(0.25, 0.249), (0.25, 0.25), (0.25, 0.251), (8, 5), (8, 5.2)] {
                let probe = try SettingProbe(within: duration)
                let h = probe.h
                try h.health.confirmPower(at: 101)
                let due = try XCTUnwrap(h.engine.nextCheckDelay(now: 100, continuousNow: 100))
                XCTAssertEqual(due, min(duration, 5))
                try probe.deliver(true, after: delay)
                XCTAssertEqual(probe.replies.count, 1)
                XCTAssertEqual(h.power.mutations, delay < due ? [true] : [true, false])
                if delay < due { _ = try h.engine.pause(sessionID: nil, now: probe.now) }
                XCTAssertNil(try h.owned())
            }
        }
    }

    func testBusyLockAfterPositiveReadCannotAcknowledgeAnUncommittedActivation() throws {
        try ServiceActor.sync {
            let probe = try SettingProbe(within: 0.1)
            let h = probe.h
            let duty = try XCTUnwrap(h.store.switchDuty())
            try h.recoveryStore.withLock {
                try probe.deliver(true, after: 0.099)
                XCTAssertEqual(probe.replies.count, 1)
                XCTAssertThrowsError(try probe.replies[0].get())
                XCTAssertNil(h.engine.renewableLease)
                XCTAssertEqual(h.store.progress(for: duty), .writePending)
                XCTAssertTrue(h.store.evidence(for: duty).requiresWriterFence)
            }
            probe.advance(to: 101)
            try h.recovery.sweep(now: 101, consoleUID: h.uid)
            try h.engine.tick(now: 101, consoleUID: h.uid)
            XCTAssertEqual(h.power.mutations, [true, false])
            XCTAssertNil(try h.owned())
            XCTAssertEqual(probe.replies.count, 1)
        }
    }

    func testStalledReadDoesNotOwnTheLockAndCannotReviveAReplacedSession() throws {
        try ServiceActor.sync {
            for deadline in [true, false] {
                let probe = try SettingProbe(within: 0.5)
                let h = probe.h
                let late = try probe.takeRead()
                try h.recoveryStore.withLock(timeout: 0) {}
                probe.advance(to: 100.5)
                if deadline {
                    XCTAssertEqual(h.engine.deadlineStop(now: 100.5, continuousNow: 100.5), .systemStateUnknown)
                    XCTAssertEqual(try h.recovery.sweep(now: 100.5, consoleUID: h.uid), .end(.systemStateUnknown))
                }
                _ = try h.engine.pause(sessionID: nil, now: 100.5)
                h.power.onObserve = nil
                h.power.afterMutation = nil
                probe.advance(to: 101)
                try h.pulse(101)
                let replacement = try h.enable(at: 101)
                late(true)
                late(false)
                XCTAssertEqual(h.engine.activeLease?.generation, replacement.sessionGeneration)
                XCTAssertEqual(h.power.mutations, [true, false, true])
                _ = try h.engine.pause(sessionID: nil, now: 101)
            }
        }
    }

    func testCurrentThreatsBeatPositiveReadAndTheIntentCannotAdmitAnEdit() throws {
        enum Event: CaseIterable { case heat, battery, unplug, unknownLid, lostGuardian, lostRecovery, conflict }
        try ServiceActor.sync {
            for event in Event.allCases {
                let probe = try SettingProbe()
                let h = probe.h
                let lease = try XCTUnwrap(h.engine.activeLease)
                let duty = try XCTUnwrap(h.store.switchDuty())
                let admission = RecoveryAdmission(
                    lease: lease, activationID: duty.activationID, deadline: .init(startingAt: 100), editing: true)
                XCTAssertThrowsError(try h.recovery.authorize(admission, now: 100, consoleUID: h.uid))
                switch event {
                case .heat: h.power.value.thermal = .serious
                case .battery:
                    h.power.value.onAC = false
                    h.power.value.batteryPercent = 10
                case .unplug: h.power.value.onAC = false
                case .unknownLid: h.power.value.lidClosed = nil
                case .lostGuardian: h.guardians.created.first?.isRunning = false
                case .lostRecovery: h.health.connected = false
                case .conflict: _ = h.recovery.checkControlAccess(.available, assertions: .observed([777]))
                }
                if event == .conflict { _ = try h.recovery.sweep(now: 100, consoleUID: h.uid) }
                try probe.deliver(true, after: 0.273)
                XCTAssertEqual(probe.replies.count, 1, "\(event)")
                XCTAssertEqual(h.power.mutations, [true, false], "\(event)")
                XCTAssertFalse(try h.engine.status(now: probe.now).keepAwakeApplied, "\(event)")
                XCTAssertNil(try h.owned())
            }
        }
    }

    func testClosingDuringConfirmationCannotMoveTheLockOrWatchdogLimit() throws {
        try ServiceActor.sync {
            for elapsed in [0.75, 3.249, 3.25] {
                let probe = try SettingProbe()
                let h = probe.h
                h.engine.lockOnClose = { $0 == "app-A" }
                h.power.value.lidClosed = true
                probe.advance(to: 100.25)
                XCTAssertNil(try h.engine.requireLock(closedAt: probe.now))
                let original = try XCTUnwrap(h.engine.lockChallenge)
                XCTAssertEqual(original.deadline, 103.25)
                XCTAssertEqual(h.guardians.created.first?.lastGrant?.renewBefore, original.deadline)
                try h.health.confirmPower(at: 101)
                try h.engine.refreshPowerLimit()
                XCTAssertEqual(h.guardians.created.first?.lastGrant?.renewBefore, original.deadline)
                try probe.deliver(true, after: elapsed)
                if elapsed < 3.25 {
                    XCTAssertEqual(h.engine.lockChallenge, original)
                    XCTAssertTrue(try XCTUnwrap(probe.replies.first).get().keepAwakeApplied)
                    _ = try h.engine.pause(sessionID: nil, now: probe.now)
                } else {
                    XCTAssertEqual(h.store.lastStop()?.reason, .lockUnconfirmed)
                }
                XCTAssertEqual(h.power.mutations, [true, false])
                XCTAssertNil(try h.owned())
            }
        }
    }

    func testTerminalReturnCannotBeReinterpretedAsAnUnplug() throws {
        try ServiceActor.sync {
            for release in RootStore.Release.allCases {
                for engineFirst in [true, false] {
                    let h = try Harness()
                    let initial = try h.enable()
                    let duty = try XCTUnwrap(h.store.switchDuty())
                    let handback = SleepRestoration(store: h.recoveryStore, power: h.power, bootID: "boot-A")
                    var writes = 0
                    h.power.afterMutation = { [weak power = h.power] value in
                        if !value {
                            power?.value.sleepDisabled = true
                            writes += 1
                        }
                    }
                    XCTAssertThrowsError(try h.recoveryStore.withLock { try handback.finish(duty, release: release) })
                    h.power.value.onAC = false
                    h.power.value.sleepDisabled = false
                    if engineFirst { try h.engine.tick(now: 101, consoleUID: h.uid) }
                    _ = try h.recovery.sweep(now: 101, consoleUID: h.uid)
                    try h.engine.tick(now: 101, consoleUID: h.uid)
                    XCTAssertEqual(try h.store.completed(duty), release)
                    XCTAssertEqual(writes, 1)
                    h.power.value.onAC = true
                    try h.pulse(102)
                    try h.engine.tick(now: 102, consoleUID: h.uid)
                    let waiting = release == .waitingForAC
                    XCTAssertEqual(h.engine.activeLease?.generation, waiting ? initial.sessionGeneration : nil)
                    XCTAssertEqual(h.power.mutations, waiting ? [true, false, true] : [true, false])
                    h.power.afterMutation = nil
                    _ = try h.engine.pause(sessionID: nil, now: 103)
                }
            }
        }
    }

    func testReturnRetryRequiresAnAffirmativeMismatchAfterTheRetryWindow() throws {
        try ServiceActor.sync {
            let h = try Harness()
            try h.enable()
            let duty = try XCTUnwrap(h.store.switchDuty())
            var time = 100.0
            let handback = SleepRestoration(store: h.store, power: h.power, bootID: "boot-A", clock: { time })
            var writes = 0
            h.power.afterMutation = { [weak power = h.power] _ in
                writes += 1
                if writes == 1 { power?.value.sleepDisabled = true }
            }
            for elapsed in [0, 0.199, 0.201, 0.273, 1.999, 2] {
                time = 100 + elapsed
                if elapsed == 2 { h.power.value.sleepDisabled = nil }
                XCTAssertThrowsError(try h.store.withLock { try handback.finish(duty) }) {
                    XCTAssertTrue($0 is SleepRestoration.Pending)
                }
                XCTAssertEqual(writes, 1)
                XCTAssertEqual(try h.recoveryStore.switchJournal()?.stage, .returning(.ended, at: 100))
            }
            h.power.value.sleepDisabled = true
            try h.store.withLock { try handback.finish(duty) }
            XCTAssertEqual(writes, 2)
            XCTAssertEqual(try h.store.completed(duty), .ended)
        }
    }

    func testPauseReplyRequiresActualHandbackAndOneDisarm() throws {
        let done = expectation(description: "settled reply")
        try ServiceActor.sync {
            let h = try Harness()
            try h.enable()
            h.power.afterMutation = { [weak power = h.power] _ in power?.value.sleepDisabled = true }
            var disarms = 0
            h.guardians.created.first?.beforeDisarm = { disarms += 1 }
            var replies = 0
            h.engine.execute(
                try EngineRequest(.pause, target: .current, issuedAt: 101),
                sessionID: "app-A", uid: h.uid, now: 101, consoleUID: h.consoleUser, isCurrent: { true }
            ) { result in
                replies += 1
                XCTAssertEqual(replies, 1)
                XCTAssertEqual(disarms, 1)
                XCTAssertEqual(try? result.get().isIdle, true)
                XCTAssertEqual(try? result.get().power.sleepDisabled, false)
                XCTAssertNil(try? result.get().lastError)
                done.fulfill()
            }
            XCTAssertEqual(replies, 0)
            XCTAssertEqual(disarms, 0)
            XCTAssertNotNil(try h.owned())
            XCTAssertNil(h.engine.renewableLease)
            XCTAssertEqual(h.engine.nextCheckDelay(now: 101, continuousNow: 101), 0.005)
            h.power.value.sleepDisabled = false
            try h.engine.tick(now: 101.3, consoleUID: h.uid)
            XCTAssertFalse(h.engine.hasWork)
            XCTAssertNil(try h.owned())
        }
        wait(for: [done], timeout: 5)
    }

    func testPendingReturnCanOutliveTheRequestButNeverReplyTwice() throws {
        let done = expectation(description: "expired pause")
        let probe = try ServiceActor.sync {
            let probe = try SettingProbe()
            let h = probe.h
            try probe.deliver(true, after: 0.26)
            h.power.afterMutation = { [weak power = h.power] _ in power?.value.sleepDisabled = true }
            h.engine.execute(
                try EngineRequest(.pause, target: .current, issuedAt: probe.now, within: 0.5),
                sessionID: "app-A", uid: h.uid, now: probe.now, consoleUID: h.consoleUser, isCurrent: { true }
            ) { result in
                if case .success = result { XCTFail("Unconfirmed handback reported success") }
                done.fulfill()
            }
            probe.advance(to: 101)
            XCTAssertThrowsError(try h.engine.tick(now: 101, consoleUID: h.uid))
            XCTAssertNotNil(try h.owned())
            XCTAssertNil(h.engine.renewableLease)
            return probe
        }
        wait(for: [done], timeout: 5)
        try ServiceActor.sync {
            let h = probe.h
            h.power.value.sleepDisabled = false
            try h.engine.tick(now: probe.now, consoleUID: h.uid)
            XCTAssertFalse(h.engine.hasWork)
            XCTAssertNil(try h.owned())
            XCTAssertEqual(h.power.mutations, [true, false])
        }
        ServiceActor.sync {}
    }

    func testUnplugWhileConfirmingWaitsForBothTheWithdrawalAndTheGuardian() throws {
        let done = expectation(description: "waiting disarm")
        let probe = try ServiceActor.sync {
            let probe = try SettingProbe()
            let h = probe.h
            h.power.value.onAC = false
            h.power.afterMutation = { [weak power = h.power] _ in power?.value.sleepDisabled = true }
            h.guardians.created.first?.beforeDisarm = { done.fulfill() }
            try probe.deliver(true, after: 0.273)
            XCTAssertTrue(probe.replies.isEmpty)
            XCTAssertNotNil(try h.owned())
            h.power.value.sleepDisabled = false
            return probe
        }
        wait(for: [done], timeout: 5)
        try ServiceActor.sync {
            let h = probe.h
            XCTAssertEqual(probe.replies.count, 1)
            let waiting = try XCTUnwrap(probe.replies.first).get()
            XCTAssertFalse(waiting.keepAwakeApplied)
            XCTAssertNotNil(waiting.sessionGeneration)
            XCTAssertNil(try h.owned())
            XCTAssertEqual(h.power.mutations, [true, false])
            _ = try h.engine.pause(sessionID: nil, now: probe.now)
        }
    }

    func testLostConfirmationCannotAuthorizeAnAutomaticRestartOnAC() throws {
        try ServiceActor.sync {
            let h = try Harness()
            _ = try h.enable()
            _ = try h.recovery.sweep(now: 100.1, consoleUID: h.uid)
            let file = try FileHandle(forWritingTo: h.folder.appendingPathComponent("state.lock"))
            try file.truncate(atOffset: 112)
            try file.close()
            h.power.value.onAC = false
            _ = try h.recovery.sweep(now: 101, consoleUID: h.uid)
            h.power.value.onAC = true
            try h.engine.tick(now: 102, consoleUID: h.uid)
            XCTAssertNil(h.engine.activeLease)
            XCTAssertNil(try h.owned())
            XCTAssertEqual(h.power.mutations, [true, false])
        }
    }

    func testReturnAndActivationReceiptsBindEveryByteToTheExactDuty() throws {
        try ServiceActor.sync {
            let h = try Harness()
            try h.enable()
            let duty = try XCTUnwrap(h.store.switchDuty())
            let wrong = RootStore.SwitchDuty(generation: "unrelated", activationID: duty.activationID)
            let file = h.folder.appendingPathComponent("state.lock")
            let slot = try Data(contentsOf: file)
            XCTAssertTrue(h.store.noteReturnSubmission(duty, release: .waitingForAC, at: 123))
            let pending = try Data(contentsOf: file)
            XCTAssertEqual(slot.count, pending.count)
            XCTAssertEqual(h.recoveryStore.progress(for: wrong), .writePending)
            XCTAssertEqual(h.recoveryStore.progress(for: duty), .returning(.waitingForAC, at: 123))
            for i in 112..<pending.count {
                var corrupt = pending
                corrupt[i] ^= 1
                try corrupt.write(to: file)
                XCTAssertEqual(h.recoveryStore.progress(for: duty), .writePending)
                XCTAssertEqual(h.recoveryStore.observeSwitch(), .unsettled)
            }
            try slot.write(to: file)
            XCTAssertEqual(h.recoveryStore.progress(for: wrong), .writePending)
            XCTAssertEqual(h.recoveryStore.progress(for: duty), .applied)
            _ = try h.engine.pause(sessionID: nil, now: 101)
        }
    }

    func testWatchdogCanFinishDuringFirstReturnReadWithoutFencingOrRewriting() throws {
        try ServiceActor.sync {
            let h = try Harness()
            try h.enable()
            let duty = try XCTUnwrap(h.store.switchDuty())
            let peer = h.recoveryStore
            XCTAssertTrue(peer.evidence(for: duty).requiresWriterFence)
            let watchdog = SleepRestoration(store: peer, power: h.power, bootID: "boot-A")
            var returns = 0
            h.power.afterMutation = { if !$0 { returns += 1 } }
            var assisted = false
            h.power.onControlRead = {
                guard h.power.value.sleepDisabled == false else { return }
                h.power.onControlRead = nil
                let evidence = peer.evidence(for: duty)
                XCTAssertFalse(evidence.requiresWriterFence)
                XCTAssertTrue(evidence.requiresRestoration)
                XCTAssertFalse(peer.switchReturned(for: duty))
                do { try watchdog.restorePower(for: duty) } catch { XCTFail("\(error)") }
                assisted = peer.powerSettled(for: duty)
            }
            _ = try h.engine.pause(sessionID: nil, now: 101)
            XCTAssertTrue(assisted)
            XCTAssertEqual(returns, 1)
            XCTAssertEqual(h.power.sleepRequests, 1)
            XCTAssertFalse(peer.evidence(for: duty).requiresWriterFence)
            XCTAssertFalse(peer.evidence(for: duty).requiresRestoration)
            XCTAssertFalse(h.engine.hasWork)
        }
    }

    func testAnUnobservedReturnDoesNotReleaseTheJournalOrRepeatAnAcceptedWrite() throws {
        try ServiceActor.sync {
            for held in [true, nil] as [Bool?] {
                let h = try Harness()
                try h.enable()
                let duty = try XCTUnwrap(h.store.switchDuty())
                var returns = 0
                h.power.afterMutation = { [weak power = h.power] value in
                    if !value {
                        returns += 1
                        power?.value.sleepDisabled = held
                    }
                }
                XCTAssertThrowsError(try h.engine.pause(sessionID: nil, now: 101)) {
                    XCTAssertTrue($0 is SleepRestoration.Pending)
                }
                XCTAssertFalse(h.store.switchReturned(for: duty))
                XCTAssertEqual(try h.store.switchDuty(), duty)
                XCTAssertEqual(h.recoveryStore.observeSwitch(), .unsettled)
                XCTAssertNil(h.engine.renewableLease)
                XCTAssertThrowsError(try h.recovery.sweep(now: 101, consoleUID: h.uid))
                XCTAssertEqual(returns, 1)
                XCTAssertEqual(h.power.sleepRequests, 0)
                h.power.value.sleepDisabled = false
                _ = try h.recovery.sweep(now: 101, consoleUID: h.uid)
                try h.engine.tick(now: 101, consoleUID: h.uid)
                XCTAssertEqual(returns, 1)
                XCTAssertFalse(h.engine.hasWork)
                XCTAssertNil(try h.owned())
                XCTAssertEqual(h.power.sleepRequests, 1)
            }
        }
    }
}
