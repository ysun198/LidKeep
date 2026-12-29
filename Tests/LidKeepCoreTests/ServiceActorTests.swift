import LidKeepCore
import Synchronization
import XCTest

@testable import LidKeepRecoveryService
@testable import LidKeepSystem

@ServiceActor
private final class EventRecorder {
    private(set) var values: [Int] = []
    func append(_ value: Int) {
        ServiceActor.shared.preconditionIsolated()
        values.append(value)
    }
}

@MainActor
final class ServiceActorTests: XCTestCase {
    func testProofReadsOverlapAndVetoOvertakesBothBlockedReads() {
        for kind in [RecoveryAccessReader.Request.renewal, .admission] {
            let entered = DispatchSemaphore(value: 0)
            let release = DispatchSemaphore(value: 0)
            let joined = DispatchSemaphore(value: 0)
            let veto = DispatchSemaphore(value: 0)
            let block: @Sendable () -> Void = {
                entered.signal()
                XCTAssertEqual(release.wait(timeout: .now() + 15), .success)
            }
            let reader = ServiceActor.sync {
                let reader = RecoveryAccessReader { sent in
                    guard let sent else { return .observed([47]) }
                    XCTAssertEqual(sent, 123)
                    block()
                    return .observed([])
                }
                XCTAssertTrue(
                    reader.verify(
                        kind, issuedAt: 123,
                        console: {
                            block()
                            return nil
                        }
                    ) { result in
                        XCTAssertNotNil(result)
                        XCTAssertNil(result?.console)
                        XCTAssertEqual(result?.assertions, .observed([]))
                        joined.signal()
                    })
                return reader
            }
            for _ in 0..<2 { XCTAssertEqual(entered.wait(timeout: .now() + 3), .success) }
            ServiceActor.sync {
                reader.observe { reason in
                    XCTAssertEqual(reason, .conflictingTool)
                    veto.signal()
                }
            }
            XCTAssertEqual(veto.wait(timeout: .now() + 3), .success)
            release.signal()
            ServiceActor.sync {
                XCTAssertFalse(reader.verify(kind, console: { 501 }) { _ in XCTFail("Overlapping proof") })
            }
            XCTAssertEqual(joined.wait(timeout: .now()), .timedOut)
            release.signal()
            XCTAssertEqual(joined.wait(timeout: .now() + 3), .success)
        }
    }

    func testNewAdmissionFencesTheOldReadAndLeavesRoomForItsOwnRenewal() {
        let blocked = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let retired = DispatchSemaphore(value: 0)
        let renewed = DispatchSemaphore(value: 0)
        let reads = Mutex(0)
        let reader = ServiceActor.sync {
            let reader = RecoveryAccessReader { _ in
                let first = reads.withLock {
                    $0 += 1
                    return $0 == 1
                }
                guard first else { return .observed([]) }
                blocked.signal()
                _ = release.wait(timeout: .now() + 30)
                return .observed([42])
            }
            XCTAssertTrue(
                reader.verify(.renewal, console: { 501 }) { old in
                    XCTAssertNil(old, "A superseded read must not veto the replacement")
                    retired.signal()
                })
            return reader
        }
        XCTAssertEqual(blocked.wait(timeout: .now() + 10), .success)
        ServiceActor.sync {
            XCTAssertTrue(
                reader.verify(.admission, console: { 501 }) { admission in
                    XCTAssertNotNil(admission)
                    XCTAssertFalse(
                        reader.verify(.renewal, console: { 501 }) { _ in XCTFail("A read alone cannot replace a grant")
                        })
                    reader.didAuthorize()
                    let submitted = reader.verify(.renewal, console: { 501 }) { result in
                        XCTAssertEqual(result?.assertions, .observed([]))
                        renewed.signal()
                    }
                    XCTAssertTrue(submitted, "An old read still occupies the new contract's slot")
                    if !submitted { renewed.signal() }
                })
        }
        XCTAssertEqual(renewed.wait(timeout: .now() + 10), .success)
        release.signal()
        XCTAssertEqual(retired.wait(timeout: .now() + 10), .success)
        XCTAssertEqual(reads.withLock { $0 }, 3)
    }

    func testBlockedPowerEventCannotDelayRenewalOrAuthorizeAnything() {
        let started = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let verified = DispatchSemaphore(value: 0)
        let vetoed = DispatchSemaphore(value: 0)
        let reads = Mutex(0)
        let reader = ServiceActor.sync {
            let reader = RecoveryAccessReader { _ in
                let number = reads.withLock {
                    $0 += 1
                    return $0
                }
                guard number == 1 else { return .observed([]) }
                started.signal()
                _ = release.wait(timeout: .now() + 30)
                return .unavailable
            }
            reader.observe { reason in
                XCTAssertEqual(reason, .systemStateUnknown)
                vetoed.signal()
            }
            return reader
        }
        XCTAssertEqual(started.wait(timeout: .now() + 10), .success)
        ServiceActor.sync {
            XCTAssertTrue(
                reader.verify(.renewal, console: { 501 }) { result in
                    XCTAssertEqual(result?.console, 501)
                    XCTAssertEqual(result?.assertions, .observed([]))
                    verified.signal()
                })
        }
        XCTAssertEqual(verified.wait(timeout: .now() + 10), .success)
        release.signal()
        XCTAssertEqual(vetoed.wait(timeout: .now() + 10), .success)
        XCTAssertEqual(reads.withLock { $0 }, 2)
    }

    func testPowerBurstDuringProofUsesOneFreshTrailingVeto() {
        for kind in [RecoveryAccessReader.Request.renewal, .admission] {
            let reads = Mutex(0)
            let observed = DispatchSemaphore(value: 0)
            let done = DispatchSemaphore(value: 0)
            let reader = ServiceActor.sync {
                let reader = RecoveryAccessReader { request in
                    reads.withLock { $0 += 1 }
                    return request != nil ? .observed([]) : .observed([42])
                }
                XCTAssertTrue(
                    reader.verify(kind, issuedAt: 1, console: { nil }) { result in
                        XCTAssertNotNil(result)
                        XCTAssertNil(result?.console)
                        XCTAssertNil(result?.assertions.stopReason)
                        done.signal()
                    })
                XCTAssertFalse(reader.verify(kind, console: { 501 }) { _ in XCTFail("Duplicate proof") })
                for index in 0..<10_000 {
                    reader.observe { reason in
                        XCTAssertEqual(index, 9_999)
                        XCTAssertEqual(reason, .conflictingTool)
                        observed.signal()
                    }
                }
                return reader
            }
            withExtendedLifetime(reader) {
                XCTAssertEqual(observed.wait(timeout: .now() + 10), .success)
                XCTAssertEqual(done.wait(timeout: .now() + 10), .success)
                XCTAssertEqual(reads.withLock { $0 }, 2)
            }
        }
    }

    func testPowerObserverCoalescesBurstsAndReleasesNativeRegistrations() throws {
        let queue = DispatchQueue(label: "test.power-observer")
        func cycle() throws {
            let callbacks = Mutex(0)
            weak var released: PowerChangeObserver?
            try autoreleasepool {
                let observer = try PowerChangeObserver(queue: queue) { _ in callbacks.withLock { $0 += 1 } }
                released = observer
                withExtendedLifetime(observer) {
                    queue.suspend()
                    DispatchQueue.concurrentPerform(iterations: 64) { _ in
                        // Local to this test process. No power settings or Darwin notifications are written.
                        NotificationCenter.default.post(
                            name: ProcessInfo.thermalStateDidChangeNotification, object: nil)
                    }
                    queue.resume()
                    queue.sync {}
                    XCTAssertEqual(callbacks.withLock { $0 }, 1)
                }
            }
            queue.sync {}
            XCTAssertNil(released)
        }

        for _ in 0..<8 { try cycle() }
        let warm = try portCount()
        for _ in 0..<48 { try cycle() }
        // Other framework caches can start on demand. A leaked port for each
        // observer must still stand out well above this background variation.
        XCTAssertLessThan(try portCount() - warm, 16)
    }

    private func portCount() throws -> Int {
        var names: mach_port_name_array_t?
        var types: mach_port_type_array_t?
        var count: mach_msg_type_number_t = 0
        var typeCount: mach_msg_type_number_t = 0
        guard mach_port_names(mach_task_self_, &names, &count, &types, &typeCount) == KERN_SUCCESS else {
            throw ServiceError("Cannot measure the test process's Mach ports")
        }
        func release<T>(_ pointer: UnsafeMutablePointer<T>?, _ count: mach_msg_type_number_t) {
            guard let pointer else { return }
            let bytes = vm_size_t(Int(count) * MemoryLayout<T>.stride)
            vm_deallocate(mach_task_self_, vm_address_t(UInt(bitPattern: pointer)), bytes)
        }
        release(names, count)
        release(types, typeCount)
        return Int(count)
    }

    func testCoalescedLidEdgesRetainTheFirstEventAndOnlyAGenuineOpening() throws {
        let signals = PowerChangeObserver.Signals()
        XCTAssertTrue(signals.receive(at: 97, closed: false))
        XCTAssertNil(signals.take()?.openedAt)
        XCTAssertTrue(signals.receive(at: 100, closed: true))
        XCTAssertFalse(signals.receive(at: 101, closed: false))
        for _ in 0..<10_000 { XCTAssertFalse(signals.receive(at: 104, closed: false)) }
        XCTAssertFalse(signals.expired(at: 104.999))
        XCTAssertTrue(signals.expired(at: 105))
        let change = try XCTUnwrap(signals.take())
        XCTAssertEqual(change.first, 100)
        XCTAssertEqual(change.openedAt, 101)
        XCTAssertNil(signals.take())
        XCTAssertTrue(signals.receive(at: 106, closed: false))
        XCTAssertNil(signals.take()?.openedAt)
    }

    func testPowerExpiryIncludesDelayBeforeActorAndCannotBeClearedByAnOvertakingRead() {
        ServiceActor.sync {
            let cache = PowerSnapshotCache(FakePower()) {
                XCTFail("Expired event cannot start a fresh budget")
                return PowerSample(onAC: true)
            }
            var vetoes = 0
            cache.onObservation = { event in
                XCTAssertNil(event.sample.lidClosed)
                vetoes += 1
            }
            let now = ContinuousTime.now()
            XCTAssertTrue(cache.signals.receive(at: now - 5))
            XCTAssertFalse(cache.signals.receive(at: now))
            XCTAssertNil(cache.cached.lidClosed)
            XCTAssertFalse(cache.accept(PowerSample(onAC: true), sampledAt: now))
            cache.requestUpdate(cache.signals.take())
            XCTAssertEqual(cache.diagnostics.expirations, 1)
            XCTAssertGreaterThanOrEqual(cache.diagnostics.maxQueueDelay ?? 0, 5)
            XCTAssertEqual(vetoes, 1)
            XCTAssertFalse(cache.accept(PowerSample(onAC: true), sampledAt: now))
        }
    }

    func testOverlappingPowerReadsPreserveTheFirstUncoveredEventAcrossBursts() {
        ServiceActor.sync {
            var demand = PowerDemand(since: 100)
            let first = demand.beginRead()
            XCTAssertTrue(first === demand.beginRead())
            demand.notify(at: 101.9)
            let second = demand.beginRead()
            for n in 0..<10_000 { demand.notify(at: 102.1 + Double(n) / 10_000) }
            XCTAssertEqual(demand.expires, 105)
            XCTAssertFalse(demand.settle(through: first))
            XCTAssertEqual(demand.expires, 106.9)
            XCTAssertFalse(demand.settle(through: second))
            XCTAssertEqual(demand.expires, 107.1)
            XCTAssertTrue(demand.settle(through: demand.beginRead()))
        }
    }

    func testNewDemandWhileBothReadersAreStuckUsesFirstFreedLane() {
        for first in [0, 1] {
            let entered = [DispatchSemaphore(value: 0), DispatchSemaphore(value: 0)]
            let release = [DispatchSemaphore(value: 0), DispatchSemaphore(value: 0)]
            defer { for gate in release { gate.signal() } }
            let finished = DispatchSemaphore(value: 0)
            let calls = Mutex(0)
            let cache = ServiceActor.sync {
                let cache = PowerSnapshotCache(FakePower()) {
                    let i = calls.withLock {
                        let i = $0
                        $0 += 1
                        return i
                    }
                    if i < 2 {
                        entered[i].signal()
                        _ = release[i].wait(timeout: .now() + 6)
                    }
                    return PowerSample(onAC: true, batteryPercent: 60 + i)
                }
                cache.onObservation = { if $0.sample.batteryPercent == 62 { finished.signal() } }
                cache.requestUpdate()
                return cache
            }
            XCTAssertEqual(entered[0].wait(timeout: .now() + 2), .success)
            ServiceActor.sync { cache.checkDemand(now: ContinuousTime.now() + 2.1) }
            XCTAssertEqual(entered[1].wait(timeout: .now() + 2), .success)
            ServiceActor.sync {
                XCTAssertTrue(cache.accept(PowerSample(onAC: true), sampledAt: ContinuousTime.now()))
                cache.requestUpdate()
            }
            release[first].signal()
            XCTAssertEqual(finished.wait(timeout: .now() + 1.5), .success)
            XCTAssertEqual(ServiceActor.sync { cache.cached.batteryPercent }, 62)
            XCTAssertEqual(calls.withLock { $0 }, 3)
        }
    }

    func testBlockedPowerReadDoesNotDelayTheControlDeadlineOrAccumulateNotifications() {
        let started = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let checked = DispatchSemaphore(value: 0)
        let finished = DispatchSemaphore(value: 0)
        let calls = Mutex(0)
        let cache = ServiceActor.sync {
            PowerSnapshotCache(FakePower()) {
                let n = calls.withLock {
                    $0 += 1
                    return $0
                }
                if n == 1 {
                    started.signal()
                    _ = release.wait(timeout: .now() + 6)
                }
                return PowerSample(onAC: n == 1, batteryPercent: 66)
            }
        }
        let timer = ServiceActor.sync {
            let timer = ServiceDeadline { checked.signal() }
            cache.onObservation = { if !$0.sample.onAC { finished.signal() } }
            cache.requestUpdate()
            return timer
        }
        defer { release.signal() }
        XCTAssertEqual(started.wait(timeout: .now() + 2), .success)
        ServiceActor.enqueue {
            timer.schedule(at: .now() + 0.02)
            for _ in 0..<10_000 {
                cache.requestUpdate()
            }
        }
        XCTAssertEqual(checked.wait(timeout: .now() + 2), .success)
        release.signal()
        XCTAssertEqual(finished.wait(timeout: .now() + 3), .success)
        XCTAssertEqual(calls.withLock { $0 }, 2)
    }

    func testPowerConfirmationsSettleAnUnresponsiveReaderWithoutWaitingForRenewal() {
        let started = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let finished = DispatchSemaphore(value: 0)
        let calls = Mutex(0)
        let cache = ServiceActor.sync {
            PowerSnapshotCache(FakePower()) {
                let first = calls.withLock {
                    $0 += 1
                    return $0 == 1
                }
                if first {
                    started.signal()
                    _ = release.wait(timeout: .now() + 8)
                }
                return PowerSample(onAC: first, batteryPercent: first ? 72 : 12)
            }
        }
        defer { release.signal() }
        ServiceActor.sync {
            cache.onObservation = { _ in finished.signal() }
            cache.requestUpdate()
        }
        XCTAssertEqual(started.wait(timeout: .now() + 2), .success)
        XCTAssertEqual(finished.wait(timeout: .now() + 4), .success)
        XCTAssertEqual(ServiceActor.sync { cache.cached.batteryPercent }, 12)
        XCTAssertEqual(calls.withLock { $0 }, 2)
    }

    func testNewerIndependentSampleSettlesTheEventAndStillReconcilesPolicy() {
        let started = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let veto = DispatchSemaphore(value: 0)
        let cache = ServiceActor.sync {
            PowerSnapshotCache(FakePower()) {
                started.signal()
                _ = release.wait(timeout: .now() + 4)
                return PowerSample(onAC: true, batteryPercent: 88)
            }
        }
        defer { release.signal() }
        ServiceActor.sync {
            cache.onObservation = { if $0.sample.thermal == .critical { veto.signal() } }
            cache.requestUpdate()
        }
        XCTAssertEqual(started.wait(timeout: .now() + 2), .success)
        ServiceActor.sync {
            XCTAssertTrue(cache.accept(PowerSample(onAC: true, thermal: .critical), sampledAt: ContinuousTime.now()))
            cache.checkDemand(now: ContinuousTime.now() + 6)
            XCTAssertEqual(cache.diagnostics.expirations, 0)
        }
        XCTAssertEqual(veto.wait(timeout: .now() + 2), .success)
    }

    func testAcceptedSafetyEventIsDeliveredBeforeAnotherReaderCanReplaceIt() {
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let seen = Mutex<[ThermalPressure]>([])
        ServiceActor.sync {
            let cache = PowerSnapshotCache(FakePower()) {
                _ = release.wait(timeout: .now() + 3)
                return PowerSample(onAC: true)
            }
            cache.onObservation = { event in seen.withLock { $0.append(event.sample.thermal) } }
            cache.requestUpdate()
            XCTAssertTrue(cache.accept(PowerSample(onAC: true, thermal: .critical), sampledAt: ContinuousTime.now()))
            XCTAssertTrue(cache.accept(PowerSample(onAC: true), sampledAt: ContinuousTime.now()))
        }
        ServiceActor.sync {}
        XCTAssertEqual(seen.withLock { $0 }, [.critical, .nominal])
    }

    func testPowerReadOrderExpiryAndAwakeBoundary() {
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        ServiceActor.sync {
            let cache = PowerSnapshotCache(FakePower()) {
                _ = release.wait(timeout: .now() + 6)
                return PowerSample(onAC: true, batteryPercent: 100)
            }
            let now = ContinuousTime.now()
            let ok = PowerSample(onAC: true, batteryPercent: 92, lidClosed: true)
            let low = PowerSample(onAC: false, batteryPercent: 10, lidClosed: true)
            XCTAssertFalse(cache.accept(ok, sampledAt: now - 5))
            XCTAssertTrue(cache.accept(low, sampledAt: now - 0.1))
            XCTAssertFalse(cache.accept(ok, sampledAt: now - 1))
            XCTAssertEqual(cache.cached.batteryPercent, 10)
            let transition = cache.sleepGate.suspend()
            cache.sleepGate.resume(after: transition)
            XCTAssertFalse(cache.accept(ok, sampledAt: now))
            var reconciled = 0
            cache.onObservation = { _ in reconciled += 1 }
            cache.requestUpdate()
            cache.checkDemand(now: ContinuousTime.now() + Configuration.recoveryTimeout)
            XCTAssertNil(cache.cached.lidClosed)
            XCTAssertEqual(reconciled, 1)
            cache.checkDemand(now: ContinuousTime.now() + 10)
            XCTAssertEqual(reconciled, 1)
        }
    }

    func testSchedulerChargesPreemptionToTheOriginalDeadline() {
        let fired = DispatchSemaphore(value: 0)
        let scheduler = ServiceActor.sync {
            let scheduler = ActivityScheduler(sample: {}, check: { fired.signal() })
            scheduler.update(active: true, checkAfter: 4, measuredFrom: .now() - 6)
            return scheduler
        }
        XCTAssertEqual(fired.wait(timeout: .now() + 2), .success)
        ServiceActor.sync { scheduler.update(active: false, checkAfter: nil) }
    }

    func testSchedulerCannotStarveAnOverdueCheckUnderTraffic() {
        let fired = DispatchSemaphore(value: 0)
        let scheduler = ServiceActor.sync {
            let scheduler = ActivityScheduler(sample: {}, check: { fired.signal() })
            scheduler.update(active: true, checkAfter: 0)
            for _ in 0..<5_000 { scheduler.update(active: true, checkAfter: 60) }
            return scheduler
        }
        XCTAssertEqual(fired.wait(timeout: .now() + 3), .success)
        ServiceActor.sync { scheduler.update(active: false, checkAfter: nil) }
    }

    func testLivenessUsesCachedTelemetryWhileAdmissionRefreshesPowerAndReadsBackControl() throws {
        try ServiceActor.sync {
            let source = FakePower()
            let cache = PowerSnapshotCache(source)
            source.value.onAC = false
            for _ in 0..<10_000 { XCTAssertTrue(cache.sample().onAC) }
            XCTAssertEqual(cache.readCount, 1)
            XCTAssertFalse(cache.refreshSample().onAC)
            XCTAssertEqual(cache.readCount, 2)
            XCTAssertThrowsError(try cache.enableKeepAwake { throw ServiceError("cancel") })
            XCTAssertTrue(source.mutations.isEmpty)
            try cache.enableKeepAwake {}
            XCTAssertEqual(cache.readSleepDisabled(), true)
            try cache.restoreSleep()
            try cache.prepareLidSleep()?.perform(whileCurrent: { true })
            XCTAssertEqual(cache.readSleepDisabled(), false)
            XCTAssertEqual(cache.controlReadCount, 2)
            XCTAssertEqual(source.mutations, [true, false])
            XCTAssertEqual(source.sleepRequests, 1)
        }
    }

    func testConcurrentControlTrafficCannotReopenAPausedGeneration() throws {
        let (h, target) = try ServiceActor.sync {
            let h = try Harness()
            let original = try h.enable()
            return (h, try XCTUnwrap(original.control.target))
        }
        let finished = DispatchGroup()
        DispatchQueue.concurrentPerform(iterations: 4_096) { index in
            finished.enter()
            ServiceActor.enqueue {
                defer { finished.leave() }
                do {
                    switch index {
                    case 2_048:
                        _ = try h.engine.pause(sessionID: "app-A", now: 101)
                    case _ where index.isMultiple(of: 7):
                        if h.engine.activeLease != nil {
                            XCTAssertThrowsError(try h.engine.pause(sessionID: "other", now: 101))
                        }
                    case _ where index.isMultiple(of: 5):
                        let stillActive = h.engine.activeLease != nil
                        do {
                            let result = try h.engine.execute(
                                .setDuration(minutes: AutoClose(rawValue: 30)!), sessionID: "app-A", uid: h.uid,
                                now: 101, consoleUID: h.uid, observed: target)
                            XCTAssertTrue(stillActive)
                            XCTAssertEqual(result.control.target, target)
                            XCTAssertEqual(result.autoCloseMinutes, 30)
                        } catch {
                            XCTAssertFalse(stillActive)
                            XCTAssertEqual(error.localizedDescription, "操作已过期，请重试。")
                        }
                    case _ where index.isMultiple(of: 3):
                        try h.engine.advanceLiveness(now: 101, consoleUID: h.uid)
                    case _ where index.isMultiple(of: 2):
                        _ = try h.engine.heartbeat(sessionID: "app-A", now: 101, consoleUID: h.uid)
                    default:
                        _ = try h.engine.status(now: 101)
                    }
                } catch { XCTFail("Unexpected control failure: \(error)") }
            }
        }
        XCTAssertEqual(finished.wait(timeout: .now() + 30), .success)
        try ServiceActor.sync {
            XCTAssertNil(h.engine.activeLease)
            XCTAssertNil(h.recovery.activeLease)
            XCTAssertNil(try h.owned())
            XCTAssertEqual(h.power.mutations, [true, false])
            XCTAssertEqual(h.guardians.created.count, 1)
        }
    }

    func testDeadlineSurvivesEarlyQueuedAndReplacedEvents() {
        ServiceActor.sync {
            var calls = 0
            let timer = ServiceDeadline { calls += 1 }
            let start = DispatchTime.now() + 60
            for i in 0..<10_000 {
                let due = start + .milliseconds(i)
                timer.schedule(at: due)
                timer.wake(at: due - .microseconds(1))
                XCTAssertEqual(timer.due, due)
                if i.isMultiple(of: 2) { timer.schedule(at: nil) }
                timer.wake(at: due)
                timer.wake(at: due + 1)
                XCTAssertNil(timer.due)
                XCTAssertEqual(calls, (i + 1) / 2)
            }
            timer.schedule(at: start)
            timer.schedule(at: start + 10)
            timer.wake(at: start)
            XCTAssertEqual(timer.due, start + 10)
            timer.wake(at: start + 10.375)
            XCTAssertEqual(timer.deliveryDelay, 0.375, accuracy: 1e-6)
            XCTAssertEqual(calls, 5_001)
        }
    }

    func testNativeIngressPreservesFIFO() {
        let recorder = ServiceActor.sync { EventRecorder() }
        let finished = DispatchGroup()
        for value in 0..<1024 {
            finished.enter()
            ServiceActor.enqueue {
                recorder.append(value)
                finished.leave()
            }
        }
        XCTAssertEqual(finished.wait(timeout: .now() + 3), .success)
        let values = ServiceActor.sync { recorder.values }
        XCTAssertEqual(values, Array(0..<1024))
    }

    func testSwiftTasksUseTheSameCheckedExecutor() async {
        let recorder = ServiceActor.sync { EventRecorder() }
        await withTaskGroup(of: Void.self) { group in
            for value in 0..<1024 {
                group.addTask { await recorder.append(value) }
            }
        }
        let values = await recorder.values
        XCTAssertEqual(values.count, 1024)
        XCTAssertEqual(Set(values), Set(0..<1024))
    }
}
