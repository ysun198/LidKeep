import LidKeepCore
import Synchronization
import XCTest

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
    func testPowerObserverCoalescesBurstsAndReleasesNativeRegistrations() throws {
        let queue = DispatchQueue(label: "test.power-observer")
        func cycle() throws {
            let callbacks = Mutex(0)
            weak var released: PowerChangeObserver?
            try autoreleasepool {
                let observer = try PowerChangeObserver(queue: queue) { callbacks.withLock { $0 += 1 } }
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
            timer.wake(at: start + 10)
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
