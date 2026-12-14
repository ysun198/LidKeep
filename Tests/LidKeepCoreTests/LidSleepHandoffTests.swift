// SPDX-FileCopyrightText: 2026 LidKeep contributors
// SPDX-License-Identifier: GPL-3.0-only

import Darwin
import LidKeepCore
import XCTest

@testable import LidKeepSystem

final class LidSleepHandoffTests: XCTestCase {
    func testNeitherSleepNorWakeMayStartAnotherSleep() throws {
        try ServiceActor.sync {
            for engineFirst in [false, true] {
                for wake in [false, true] {
                    let gate = PowerChangeObserver.SleepGate()
                    let h = try Harness(powerAllowsControl: { gate.allowsControl }, stopWriter: { _ in })
                    try h.enable()
                    h.power.value.lidClosed = true
                    h.power.beforePreparation = { XCTFail("A transition must veto even opening the connection") }
                    gate.suspend()
                    if wake { gate.suspend() }
                    if engineFirst {
                        _ = try h.engine.pause(sessionID: nil, now: 101, reason: .systemSleep)
                    } else {
                        try h.recovery.restoreOwnedSetting(reason: .systemSleep)
                    }
                    XCTAssertNil(try h.owned())
                    XCTAssertEqual(h.power.sleepRequests, 0)
                    XCTAssertEqual(h.power.mutations, [true, false])
                }
            }
        }
    }

    func testNewBootReturnsTheSettingButDoesNotReplaySleepEvenWithALegacyJournal() throws {
        try ServiceActor.sync {
            for didReturn in [false, true] {
                for legacy in [false, true] {
                    let h = try Harness(stopWriter: { _ in })
                    try h.enable()
                    let duty = try XCTUnwrap(h.store.switchDuty())
                    XCTAssertNotNil(try h.store.switchJournal()?.awakeInterval)
                    if didReturn {
                        h.power.failSleepRequest = true
                        XCTAssertThrowsError(try h.engine.pause(sessionID: nil, now: 101))
                        h.power.failSleepRequest = false
                        XCTAssertTrue(h.store.switchReturned(for: duty))
                    }
                    if legacy {
                        let url = h.folder.appendingPathComponent("owned-switch")
                        var values = try XCTUnwrap(
                            JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
                        values.removeValue(forKey: "awakeInterval")
                        try JSONSerialization.data(withJSONObject: values).write(to: url)
                        XCTAssertNil(try h.store.switchJournal()?.awakeInterval)
                        XCTAssertEqual(try h.store.switchJournal()?.bootID, "boot-A")
                    }
                    let requests = h.power.sleepRequests
                    let next = RecoveryController(
                        store: try RootStore(directory: h.folder, owner: getuid()),
                        power: h.power, bootID: "boot-B", continuousClock: nil, stopWriter: { _ in })
                    try next.start()
                    XCTAssertNil(try h.owned())
                    XCTAssertEqual(try h.store.completed(duty), .ended)
                    XCTAssertEqual(h.power.mutations, [true, false])
                    XCTAssertEqual(h.power.sleepRequests, requests)
                }
            }
        }
    }

    func testRelaunchedServiceAndWatchdogUseThePersistedIntervalAfterTheGateReopens() throws {
        try ServiceActor.sync {
            for watchdog in [false, true] {
                for alreadyReturned in [false, true] {
                    let h = try Harness()
                    try h.enable()
                    let duty = try XCTUnwrap(h.store.switchDuty())
                    if alreadyReturned {
                        h.power.failSleepRequest = true
                        XCTAssertThrowsError(try h.engine.pause(sessionID: nil, now: 101))
                        h.power.failSleepRequest = false
                    }
                    // Persist a deterministic upper bound. The current clock
                    // pair below proves at least one further tick asleep.
                    let file = h.folder.appendingPathComponent("owned-switch")
                    var record = try XCTUnwrap(
                        JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
                    record["awakeInterval"] = ["sleepTicksUpperBound": 9]
                    try JSONSerialization.data(withJSONObject: record).write(to: file)
                    let requests = h.power.sleepRequests
                    let fresh = try RootStore(directory: h.folder, owner: getuid())
                    let cache = PowerSnapshotCache(h.power)
                    let wake = cache.sleepGate.suspend()
                    cache.sleepGate.resume(after: wake)
                    var reads = 0
                    h.power.permitsControl = { interval in
                        guard let interval else { return true }
                        reads += 1
                        XCTAssertEqual(interval.sleepTicksUpperBound, 9)
                        return !interval.hasEnded(continuous: { 110 }, uptime: { 100 })
                    }
                    XCTAssertTrue(cache.allowsControl)
                    let recovery = SleepRestoration(store: fresh, power: cache, bootID: "boot-A")
                    if watchdog {
                        try recovery.restorePower(for: duty)
                        XCTAssertTrue(fresh.powerSettled(for: duty))
                        XCTAssertNil(try fresh.completed(duty))
                    }
                    try fresh.withLock { try recovery.finish(duty) }
                    XCTAssertGreaterThan(reads, 0)
                    XCTAssertEqual(h.power.sleepRequests, requests)
                    XCTAssertEqual(h.power.mutations, [true, false])
                    XCTAssertEqual(try fresh.completed(duty), .ended)
                }
            }
        }
    }

    func testDamagedJournalAloneCanOnlyRequireReturningTheSetting() throws {
        try ServiceActor.sync {
            let h = try Harness()
            try h.enable()
            try Data("{".utf8).write(to: h.folder.appendingPathComponent("owned-switch"))
            let fresh = try RootStore(directory: h.folder, owner: getuid())
            try fresh.withLock {
                try SleepRestoration(store: fresh, power: h.power, bootID: "boot-A").finish()
            }
            XCTAssertNil(try h.owned())
            XCTAssertEqual(h.power.mutations, [true, false])
            XCTAssertEqual(h.power.sleepRequests, 0)
        }
    }

    func testClockBoundsToleratePreemptionAndRejectOnlyProvenSleep() throws {
        XCTAssertNil(AwakeInterval.capture(uptime: { 10 }, continuous: { 9 }))
        for startGap: UInt64 in 0...8 {
            let value = try XCTUnwrap(AwakeInterval.capture(uptime: { 20 }, continuous: { 30 + startGap }))
            let stored = try JSONDecoder().decode(AwakeInterval.self, from: JSONEncoder().encode(value))
            for endGap: UInt64 in 0...8 {
                for slept: UInt64 in 0...17 {
                    let ended = stored.hasEnded(continuous: { 210 + slept }, uptime: { 200 + endGap })
                    XCTAssertEqual(ended, slept > startGap + endGap)
                }
            }
            XCTAssertFalse(stored.hasEnded(continuous: { 0 }, uptime: { .max }))
        }
    }

    func testPowerNotificationWhileOpeningOrRecheckingCancelsSubmissionAndClosesExactlyOnce() throws {
        try ServiceActor.sync {
            for whenOpening in [false, true] {
                let h = try Harness()
                try h.enable()
                let cache = PowerSnapshotCache(h.power)
                let gate = cache.sleepGate
                var checks = 0
                var closes = 0
                h.power.beforePreparation = { if whenOpening { gate.suspend() } }
                h.power.onRecheck = {
                    checks += 1
                    gate.suspend()
                    return true
                }
                h.power.onClose = { closes += 1 }
                try h.store.withLock {
                    try SleepRestoration(store: h.store, power: cache, bootID: "boot-A").finish()
                }
                XCTAssertEqual(checks, whenOpening ? 0 : 1)
                XCTAssertEqual(closes, 1)
                XCTAssertNil(try h.owned())
                XCTAssertEqual(h.power.sleepRequests, 0)
                XCTAssertEqual(h.power.mutations, [true, false])
            }
        }
    }

    func testASecondRestorerCanFinishDuringConnectionEvenWhenTheFirstOpenFails() throws {
        try ServiceActor.sync {
            for transactionFirst in [false, true] {
                for failed in [false, true] {
                    let h = try Harness()
                    try h.enable()
                    let duty = try XCTUnwrap(h.store.switchDuty())
                    let locked: @ServiceActor () throws -> Void = {
                        try h.store.withLock {
                            try SleepRestoration(store: h.store, power: h.power, bootID: "boot-A").finish(duty)
                        }
                    }
                    let watchdog: @ServiceActor () throws -> Void = {
                        try SleepRestoration(store: h.recoveryStore, power: h.power, bootID: "boot-A").restorePower(
                            for: duty)
                    }
                    var opens = 0
                    var closes = 0
                    h.power.beforePreparation = {
                        opens += 1
                        guard opens == 1 else { return }
                        try (transactionFirst ? watchdog : locked)()
                        if failed { throw ServiceError("connection unavailable") }
                    }
                    h.power.onClose = { closes += 1 }
                    try (transactionFirst ? locked : watchdog)()
                    h.power.beforePreparation = nil
                    XCTAssertEqual(opens, 2)
                    XCTAssertEqual(closes, failed ? 1 : 2)
                    XCTAssertEqual(h.power.mutations, [true, false])
                    XCTAssertEqual(h.power.sleepRequests, 1)
                    XCTAssertEqual(try h.store.completed(duty), .ended)
                    XCTAssertNil(try h.owned())
                }
            }
        }
    }

    func testConnectionCloseIsOutsideTheDecisionLockOnSuccessFailureAndContention() throws {
        try ServiceActor.sync {
            for busy in [false, true] {
                for failed in [false, true] {
                    let h = try Harness()
                    try h.enable()
                    let store = h.store
                    let observer = h.recoveryStore
                    let power = h.power
                    let duty = try XCTUnwrap(store.switchDuty())
                    let restore: @ServiceActor () throws -> Void = {
                        try store.withLock {
                            try SleepRestoration(store: store, power: power, bootID: "boot-A").finish(duty)
                        }
                    }
                    power.failSleepRequest = failed
                    var closes = 0
                    power.onClose = {
                        closes += 1
                        if !busy {
                            do { try observer.withLidDecision {} } catch {
                                XCTFail("Connection disposal still owns the decision lock")
                            }
                        }
                    }
                    if busy {
                        try observer.withLidDecision { XCTAssertThrowsError(try restore()) }
                    } else if failed {
                        XCTAssertThrowsError(try restore())
                    } else {
                        try restore()
                    }
                    XCTAssertEqual(closes, 1)
                    XCTAssertEqual(power.sleepRequests, busy ? 0 : 1)
                    XCTAssertEqual(power.mutations, [true, false])
                    XCTAssertEqual(try store.completed(duty), failed || busy ? nil : .ended)
                }
            }
        }
    }

    func testFailedPreparationWithoutAReplacementKeepsOnlyTheUnfinishedRequest() throws {
        try ServiceActor.sync {
            let h = try Harness()
            try h.enable()
            let duty = try XCTUnwrap(h.store.switchDuty())
            h.power.beforePreparation = { throw ServiceError("connection unavailable") }
            XCTAssertThrowsError(try h.engine.pause(sessionID: nil, now: 101))
            XCTAssertTrue(h.store.switchReturned(for: duty))
            XCTAssertFalse(h.recoveryStore.powerSettled(for: duty))
            XCTAssertEqual(h.power.sleepRequests, 0)
            h.power.beforePreparation = nil
            try h.engine.tick(now: 102, consoleUID: h.uid)
            XCTAssertEqual(h.power.sleepRequests, 1)
            XCTAssertEqual(h.power.mutations, [true, false])
            XCTAssertEqual(try h.store.completed(duty), .ended)
        }
    }
}
