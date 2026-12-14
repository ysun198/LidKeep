// SPDX-FileCopyrightText: 2026 LidKeep contributors
// SPDX-License-Identifier: GPL-3.0-only

import Darwin
import LidKeepCore
import XCTest

@testable import LidKeepSystem

@ServiceActor
private final class SettingState {
    var now: TimeInterval = 100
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
            readApplied: { io.applied },
            restorePreference: { try io.writePreference(false) },
            fallbackRestore: {
                io.fallbacks += 1
                if io.failFallback { throw ServiceError("fallback failed") }
                io.preference = false
                if io.reflectWrites { io.applied = false }
            }, clock: { io.now }, wait: { io.now += $0 })
    }

    func sample() -> PowerSample { PowerSample(onAC: true, batteryPercent: 80, sleepDisabled: io.applied) }
    func readSleepDisabled() -> Bool? { io.applied }
    func enableKeepAwake(beforeWrite: () throws -> Void) throws {
        try setting.apply {
            try beforeWrite()
            try io.writePreference(true)
        }
    }
    func restoreSleep() throws { try setting.restore() }
    func prepareLidSleep() throws -> PreparedLidSleep? { nil }
}

private final class RecordingGuardian: SessionGuarding {
    var isRunning = true
    func confirmReady(_ completion: @escaping @ServiceActor @Sendable (Result<Void, Error>) -> Void) {
        completion(.success(()))
    }
    func renew(until: TimeInterval) throws {}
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
                        XCTAssertEqual(h.recovery.checkControlAccess(.available) { claim }, .blocked)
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
            XCTAssertThrowsError(try power.enableKeepAwake(beforeWrite: {}))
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
                XCTAssertThrowsError(try power.setting.restore())
                XCTAssertEqual(power.io.fallbacks, 1)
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
                bootID: "boot", uptime: 100, desktopAllowsControl: true, instanceID: recovery.instanceID)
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
            XCTAssertThrowsError(
                try engine.execute(.start(options), sessionID: "app", uid: uid, now: 100, consoleUID: uid))
            try engine.tick(now: 100.3, consoleUID: uid)
            _ = try recovery.sweep(now: 100.3, consoleUID: uid)
            XCTAssertNil(try store.ownership())
            XCTAssertFalse(engine.hasWork)
            XCTAssertFalse(guardian.isRunning)
            XCTAssertNil(recovery.nextCheckDelay(now: 100.3, continuousNow: 100.3))
            power.io.applied = power.io.preference
            XCTAssertEqual(power.io.applied, false)
        }
    }
}
