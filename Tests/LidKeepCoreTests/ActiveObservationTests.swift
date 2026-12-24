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
