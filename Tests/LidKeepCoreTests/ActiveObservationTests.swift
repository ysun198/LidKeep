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
