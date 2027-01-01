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
    private func installationFixture() throws -> URL {
        let folder = Harness.directory(for: UUID())
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        // /var and /tmp are symlinks. The workers receive a physical path from proc_pidpath.
        let path = try XCTUnwrap(realpath(folder.path, nil))
        defer { free(path) }
        return URL(fileURLWithFileSystemRepresentation: path, isDirectory: true, relativeTo: nil)
    }

    func testInstallationChangesRetireOnceEvenWhenTheOriginalLeafSurvives() throws {
        let fm = FileManager.default
        let root = try installationFixture()
        defer { try? fm.removeItem(at: root) }
        enum Mutation: CaseIterable { case write, replace, remove, bundle, parent, stateParent }
        for mutation in Mutation.allCases {
            let folder = root.appendingPathComponent(String(describing: mutation))
            let bundle = folder.appendingPathComponent("Apps/Fixture.app")
            let executable = bundle.appendingPathComponent("Contents/MacOS/worker")
            let state = folder.appendingPathComponent("Library/State")
            try fm.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.createDirectory(at: state, withIntermediateDirectories: true)
            try Data([1]).write(to: executable)
            let changed = expectation(description: "Invalidated \(mutation)")
            changed.assertForOverFulfill = true
            let queue = DispatchQueue(label: "test.installation")
            let monitor = try InstallationObserver(
                bundle: bundle, executable: executable, stateDirectory: state,
                queue: queue
            ) { changed.fulfill() }
            try Data([1]).write(to: state.appendingPathComponent("journal"), options: .atomic)
            try Data([2]).write(to: folder.appendingPathComponent("sibling"))
            queue.sync {}
            XCTAssertTrue(monitor.isValid)
            XCTAssertTrue(monitor.matchesInstallation)
            switch mutation {
            case .write: try Data([3]).write(to: executable)
            case .replace: try Data([3]).write(to: executable, options: .atomic)
            case .remove: try fm.removeItem(at: state)
            case .bundle: try fm.moveItem(at: bundle, to: folder.appendingPathComponent("moved"))
            case .parent:
                try fm.moveItem(at: bundle.deletingLastPathComponent(), to: folder.appendingPathComponent("moved"))
            case .stateParent:
                try fm.moveItem(at: state.deletingLastPathComponent(), to: folder.appendingPathComponent("moved"))
            }
            wait(for: [changed], timeout: 3)
            XCTAssertFalse(monitor.isValid)
            XCTAssertFalse(monitor.matchesInstallation)
            try fm.removeItem(at: folder)
            queue.sync {}
        }
    }

    func testMissingOrLinkedInstallationNeverStartsObserving() throws {
        let fm = FileManager.default
        let folder = try installationFixture()
        defer { try? fm.removeItem(at: folder) }
        let exe = folder.appendingPathComponent("worker")
        for linked in [false, true] {
            if linked { try fm.createSymbolicLink(at: exe, withDestinationURL: folder) }
            XCTAssertThrowsError(
                try InstallationObserver(
                    bundle: folder, executable: exe, stateDirectory: nil,
                    queue: .global()
                ) { XCTFail("Never armed") })
        }
    }

    func testOnlyAdmissionReadsInstallationAndVetoOvertakesBlockedChecks() {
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
                            return 501
                        },
                        installed: {
                            XCTAssertEqual(kind, .admission)
                            block()
                            return true
                        }
                    ) { result in
                        XCTAssertEqual(result, .verified(501))
                        joined.signal()
                    })
                return reader
            }
            for _ in 0..<(kind == .admission ? 3 : 2) { XCTAssertEqual(entered.wait(timeout: .now() + 3), .success) }
            ServiceActor.sync {
                reader.observe { reason in
                    XCTAssertEqual(reason, .conflictingTool)
                    veto.signal()
                }
            }
            XCTAssertEqual(veto.wait(timeout: .now() + 3), .success)
            release.signal()
            if kind == .admission { release.signal() }
            ServiceActor.sync {
                XCTAssertFalse(
                    reader.verify(kind, console: { 501 }, installed: { true }) { _ in XCTFail("Overlapping proof") })
            }
            XCTAssertEqual(joined.wait(timeout: .now()), .timedOut)
            release.signal()
            XCTAssertEqual(joined.wait(timeout: .now() + 3), .success)
        }
    }

    func testSteadyHourChecksConsoleAndConflictsWithoutReopeningTheInstallation() {
        let installations = Atomic<Int>(0)
        let console = Atomic<Int>(0)
        let claims = Atomic<Int>(0)
        let reader = ServiceActor.sync {
            RecoveryAccessReader { _ in
                _ = claims.wrappingAdd(1, ordering: .relaxed)
                return .observed([])
            }
        }
        let completed = DispatchSemaphore(value: 0)
        for cycle in 0...1800 {
            let submitted = ServiceActor.sync {
                reader.verify(
                    cycle == 0 ? .admission : .renewal,
                    console: {
                        _ = console.wrappingAdd(1, ordering: .relaxed)
                        return 501
                    },
                    installed: {
                        _ = installations.wrappingAdd(1, ordering: .relaxed)
                        return true
                    }
                ) { result in
                    XCTAssertEqual(result, .verified(501))
                    completed.signal()
                }
            }
            guard submitted, completed.wait(timeout: .now() + 3) == .success else {
                return XCTFail("Inspection did not complete")
            }
        }
        XCTAssertEqual(installations.load(ordering: .relaxed), 1)
        XCTAssertEqual(console.load(ordering: .relaxed), 1801)
        XCTAssertEqual(claims.load(ordering: .relaxed), 1801)
    }

    func testEachRefusalFinishesWhileAnUnrelatedReadIsStillBlocked() {
        enum Refusal: CaseIterable { case missingUser, otherUser, blocked, removed, unavailable, conflict }
        for request in [RecoveryAccessReader.Request.renewal, .admission] {
            for refusal in Refusal.allCases {
                let entered = DispatchSemaphore(value: 0)
                let resume = DispatchSemaphore(value: 0)
                let refused = expectation(description: "\(request) \(refusal)")
                refused.assertForOverFulfill = true
                let hold: @Sendable () -> Void = {
                    entered.signal()
                    XCTAssertEqual(resume.wait(timeout: .now() + 8), .success)
                }
                let reader = ServiceActor.sync {
                    let reader = RecoveryAccessReader { _ in
                        switch refusal {
                        case .removed, .missingUser, .otherUser, .blocked:
                            hold()
                            return .observed([])
                        case .unavailable: return .unavailable
                        case .conflict: return .observed([42])
                        }
                    }
                    XCTAssertTrue(
                        reader.verify(
                            request,
                            console: {
                                if refusal == .unavailable || refusal == .conflict { hold() }
                                return refusal == .missingUser ? nil : 501
                            },
                            installed: { refusal != .removed },
                            desktop: { _ in
                                if refusal == .otherUser || (request == .renewal && refusal == .removed) {
                                    return .absent
                                }
                                return refusal == .blocked ? .blocked : .available
                            }
                        ) { result in
                            switch refusal {
                            case .missingUser, .otherUser, .removed: XCTAssertEqual(result, .desktopUnavailable)
                            case .blocked: XCTAssertEqual(result, .desktopBlocked)
                            case .unavailable: XCTAssertEqual(result, .refused(.unavailable))
                            case .conflict: XCTAssertEqual(result, .refused(.observed([42])))
                            }
                            refused.fulfill()
                        })
                    return reader
                }
                XCTAssertEqual(entered.wait(timeout: .now() + 3), .success)
                wait(for: [refused], timeout: 2)
                resume.signal()
                withExtendedLifetime(reader) {}
            }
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
                reader.verify(.renewal, console: { 501 }, installed: { true }) { old in
                    XCTAssertNil(old, "A superseded read must not veto the replacement")
                    retired.signal()
                })
            return reader
        }
        XCTAssertEqual(blocked.wait(timeout: .now() + 10), .success)
        ServiceActor.sync {
            XCTAssertTrue(
                reader.verify(.admission, console: { 501 }, installed: { true }) { admission in
                    XCTAssertNotNil(admission)
                    XCTAssertFalse(
                        reader.verify(.renewal, console: { 501 }, installed: { true }) { _ in
                            XCTFail("A read alone cannot replace a grant")
                        })
                    reader.didAuthorize()
                    let submitted = reader.verify(.renewal, console: { 501 }, installed: { true }) { result in
                        XCTAssertEqual(result, .verified(501))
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
                reader.verify(.renewal, console: { 501 }, installed: { true }) { result in
                    XCTAssertEqual(result, .verified(501))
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
                    reader.verify(kind, issuedAt: 1, console: { nil }, installed: { true }) { result in
                        XCTAssertEqual(result, .desktopUnavailable)
                        done.signal()
                    })
                XCTAssertFalse(
                    reader.verify(kind, console: { 501 }, installed: { true }) { _ in XCTFail("Duplicate proof") })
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
                let observer = try PowerChangeObserver(queue: queue, monitorConsole: true) { _ in
                    callbacks.withLock { $0 += 1 }
                }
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

    func testCoalescedLidEdgesRetainTheFirstEventAndOnlyAGenuineClose() throws {
        let signals = PowerChangeObserver.Signals()
        XCTAssertTrue(signals.receive(at: 97, closed: false))
        XCTAssertNil(signals.take()?.closedAt)
        XCTAssertTrue(signals.receive(at: 100, closed: true))
        XCTAssertFalse(signals.receive(at: 101, closed: false))
        for _ in 0..<10_000 { XCTAssertFalse(signals.receive(at: 104, closed: false)) }
        XCTAssertEqual(signals.deadline, 105)
        let change = try XCTUnwrap(signals.take())
        XCTAssertEqual(change.first, 100)
        XCTAssertEqual(change.closedAt, 100)
        XCTAssertTrue(signals.receive(at: 105, closed: true))
        XCTAssertEqual(signals.take()?.closedAt, 105)
        XCTAssertTrue(signals.receive(at: 105.1, closed: true))
        XCTAssertNil(signals.take()?.closedAt)
        XCTAssertNil(signals.take())
        XCTAssertTrue(signals.receive(at: 106, closed: false))
        XCTAssertNil(signals.take()?.closedAt)
    }

    func testPowerExpiryIncludesDelayBeforeActorAndCannotBeClearedByAnOvertakingRead() {
        ServiceActor.sync {
            let cache = PowerSnapshotCache(FakePower()) {
                XCTFail("Expired event cannot start a fresh budget")
                return PowerSample(onAC: true)
            }
            var vetoes = 0
            let now = ContinuousTime.now()
            cache.onObservation = { _ in XCTFail("An expiry cannot supply an observation") }
            cache.onExpiration = {
                XCTAssertEqual(cache.observationDeadline, now, accuracy: 0.00001)
                XCTAssertNil(cache.cached.lidClosed)
                vetoes += 1
            }
            defer { cache.onExpiration = nil }
            XCTAssertTrue(cache.signals.receive(at: now - 5))
            XCTAssertFalse(cache.signals.receive(at: now))
            XCTAssertEqual(cache.observationDeadline, now, accuracy: 0.00001)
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
            cache.onExpiration = { reconciled += 1 }
            cache.requestUpdate()
            cache.checkDemand(now: ContinuousTime.now() + Configuration.powerObservationTimeout)
            XCTAssertNil(cache.cached.lidClosed)
            XCTAssertEqual(reconciled, 1)
            cache.checkDemand(now: ContinuousTime.now() + 10)
            XCTAssertEqual(reconciled, 1)
        }
    }

    func testTrafficAndTimerConsumeTheSameInspectionWithoutPostponingSafety() {
        let due = DispatchSemaphore(value: 0)
        let scheduler = ServiceActor.sync {
            let scheduler = ActivityScheduler(sample: {}, check: { due.signal() })
            XCTAssertFalse(scheduler.update(active: true, checkAfter: 2, inspectionAfter: 1))
            XCTAssertTrue(scheduler.update(active: true, checkAfter: 0.05, inspectionAfter: 0))
            for _ in 0..<5_000 {
                XCTAssertFalse(scheduler.update(active: true, checkAfter: 5, inspectionAfter: nil))
            }
            return scheduler
        }
        XCTAssertEqual(due.wait(timeout: .now() + 2), .success)
        ServiceActor.sync {
            XCTAssertFalse(scheduler.update(active: true, checkAfter: 0, inspectionAfter: -1))
            XCTAssertFalse(scheduler.update(active: false, checkAfter: nil, inspectionAfter: -1))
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
        ServiceActor.sync { XCTAssertFalse(scheduler.update(active: false, checkAfter: nil)) }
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
        ServiceActor.sync { XCTAssertFalse(scheduler.update(active: false, checkAfter: nil)) }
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
