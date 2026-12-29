import Foundation
import Synchronization
import XCTest

@testable import LidKeepFeature
@testable import LidKeepSystem

/// A missing callback must fail the test instead of leaving the suite suspended.
struct LockTestSignal: Sendable {
    private let event = AsyncStream.makeStream(of: Bool.self, bufferingPolicy: .bufferingOldest(1))

    func signal() {
        event.continuation.yield(true)
        event.continuation.finish()
    }

    func wait(timeout: Duration = .seconds(6), file: StaticString = #filePath, line: UInt = #line) async {
        let deadline = Task {
            try await Task.sleep(for: timeout)
            event.continuation.finish()
        }
        defer { deadline.cancel() }
        var events = event.stream.makeAsyncIterator()
        let received = await events.next()
        XCTAssertEqual(received, true, "Missing fault-injection checkpoint", file: file, line: line)
    }
}

final class TestLidDesktop: LidLockDesktop {
    struct State {
        var closed: Bool? = false
        var console = ConsoleLock.unlocked
        var display = DisplayPower.awake
        var confirmLock = true
        var confirmSleep = true
        var idleSucceeds = true
        var locks = 0
        var onLock: (@Sendable (Int) -> Void)?
        var onLidRead: (@Sendable () -> Void)?
        var onConsoleRead: (@Sendable () -> Void)?
        var idleRequests = 0
        var displayReads = 0
        var lidReads = 0
        var waits = 0
    }

    let available: Bool
    let onDisplayRead: @Sendable () -> Void
    let data = Mutex(State())
    var state: State { data.withLock { $0 } }
    init(available: Bool = true, onDisplayRead: @escaping @Sendable () -> Void = {}) {
        self.available = available
        self.onDisplayRead = onDisplayRead
    }

    func lidClosed() -> Bool? {
        state.onLidRead?()
        return data.withLock {
            $0.lidReads += 1
            return $0.closed
        }
    }
    func console() -> ConsoleLock {
        state.onConsoleRead?()
        return state.console
    }
    func lock() {
        data.withLock {
            $0.locks += 1
            if $0.confirmLock { $0.console = .locked }
            $0.onLock?($0.locks)
        }
    }
    func displays(since close: TimeInterval) -> DisplayPower {
        onDisplayRead()
        return data.withLock {
            $0.displayReads += 1
            return $0.display
        }
    }
    func idleDisplays() -> Bool {
        data.withLock {
            $0.idleRequests += 1
            if $0.confirmSleep { $0.display = .asleep }
            return $0.idleSucceeds
        }
    }
}

@MainActor
final class LidLockTests: XCTestCase {
    func testSleepNoticeNeverOverridesAnAwakeOutput() {
        XCTAssertEqual(DisplayPower.resolve(builtInAwake: false, otherAwake: true, sleptSinceClose: true), .unknown)
        XCTAssertEqual(DisplayPower.resolve(builtInAwake: true, otherAwake: false, sleptSinceClose: true), .awake)
        XCTAssertEqual(DisplayPower.resolve(builtInAwake: false, otherAwake: true, sleptSinceClose: false), .awake)
        XCTAssertEqual(DisplayPower.resolve(builtInAwake: false, otherAwake: false, sleptSinceClose: false), .asleep)
    }

    func testClamshellMessageCarriesTwoIndependentBits() {
        for bits in UInt(0)..<16 {
            XCTAssertEqual(PowerChangeObserver.clamshellClosed(bits: bits), !bits.isMultiple(of: 2))
        }
    }

    func testLockObservationsMustNotConflict() {
        for flag in [false, true] {
            let value: ConsoleLock = flag ? .locked : .unlocked
            XCTAssertEqual(NativeLidLock.lockState(session: flag, console: flag), value)
            XCTAssertEqual(NativeLidLock.lockState(session: flag, console: nil), value)
            XCTAssertEqual(NativeLidLock.lockState(session: nil, console: flag), value)
            XCTAssertEqual(NativeLidLock.lockState(session: flag, console: !flag), .unknown)
        }
        XCTAssertEqual(NativeLidLock.lockState(session: nil, console: nil), .unknown)
    }

    func testOneLockPerPhysicalCloseAcrossRefreshesPowerChangesAndReconnects() async {
        let desktop = TestLidDesktop()
        let controller = LidLockController(desktop: desktop, wait: { _ in })
        controller.synchronize(session: "a", reportedClosed: false)
        desktop.data.withLock { $0.closed = true }
        controller.lidChanged(closed: true)
        await controller.pending?.value
        XCTAssertNil(controller.pending)
        let reads = desktop.state.lidReads
        desktop.data.withLock { $0.console = .unlocked }
        for _ in 0..<10_000 {
            controller.lidChanged(closed: true)
            controller.synchronize(session: "a", reportedClosed: true)
        }
        XCTAssertEqual(desktop.state.lidReads, reads)
        controller.disconnect()
        controller.synchronize(session: "a", reportedClosed: true)
        controller.synchronize(session: "a", reportedClosed: false)  // stale open snapshot
        controller.lidChanged(closed: true)
        XCTAssertNil(controller.pending)
        XCTAssertEqual(desktop.state.locks, 1)
        XCTAssertEqual(desktop.state.idleRequests, 1)
        controller.lidChanged(closed: false)
        controller.lidChanged(closed: true)
        await controller.pending?.value
        XCTAssertEqual(desktop.state.locks, 2)
        XCTAssertEqual(desktop.state.idleRequests, 1)
    }

    func testUnarmedOrUnavailableNeverLocksAndStaleSnapshotCannotInventAClose() async {
        for allowed in [true, false] {
            let desktop = TestLidDesktop(available: allowed)
            let controller = LidLockController(desktop: desktop, wait: { _ in })
            controller.lidChanged(closed: true)
            XCTAssertNil(controller.pending)
            controller.synchronize(session: "a", reportedClosed: true)
            await controller.pending?.value
            XCTAssertNil(controller.pending)
            XCTAssertEqual(desktop.state.locks, 0)
            desktop.data.withLock { $0.closed = true }
            controller.synchronize(session: "a", reportedClosed: true)
            await controller.pending?.value
            XCTAssertEqual(desktop.state.locks, allowed ? 1 : 0)
        }
    }

    func testFastReopenStillLocksButNeverBlanksAnOpenScreen() async {
        let desktop = TestLidDesktop()
        let controller = LidLockController(desktop: desktop, wait: { _ in })
        controller.synchronize(session: "a", reportedClosed: false)
        controller.lidChanged(closed: true)
        controller.lidChanged(closed: false)
        await controller.pending?.value
        XCTAssertEqual(desktop.state.locks, 1)
        XCTAssertEqual(desktop.state.idleRequests, 0)
    }

    func testEntireCloseDuringOutageRequiresSameSessionAndNeverBlanksOnReturn() async {
        for next in ["a", "b"] {
            let desktop = TestLidDesktop()
            let controller = LidLockController(desktop: desktop, wait: { _ in })
            controller.synchronize(session: "a", reportedClosed: false)
            controller.disconnect()
            controller.lidChanged(closed: true)
            controller.lidChanged(closed: false)
            XCTAssertNil(controller.pending)
            controller.synchronize(session: next, reportedClosed: false)
            await controller.pending?.value
            XCTAssertEqual(desktop.state.locks, next == "a" ? 1 : 0)
            XCTAssertEqual(desktop.state.idleRequests, 0)
        }
    }

    func testACEligibilityDoesNotRelockAnExternalUser() async {
        let desktop = TestLidDesktop()
        desktop.data.withLock { $0.closed = true }
        let controller = LidLockController(desktop: desktop, wait: { _ in })
        controller.synchronize(session: "s", reportedClosed: true)
        await controller.pending?.value
        desktop.data.withLock { $0.console = .unlocked }
        controller.synchronize(session: "s", applied: false, reportedClosed: true)
        controller.synchronize(session: "s", reportedClosed: true)
        await controller.pending?.value
        XCTAssertEqual(desktop.state.locks, 1)
        XCTAssertEqual(desktop.state.idleRequests, 1)
    }

    func testBlockedDisplayQueryCannotBlockRevocationOrBlankAfterDisconnect() async {
        let entered = AsyncStream.makeStream(of: Bool.self)
        let deadline = Task {
            try await Task.sleep(for: .seconds(5))
            entered.continuation.finish()
        }
        defer { deadline.cancel() }
        let resume = DispatchSemaphore(value: 0)
        let desktop = TestLidDesktop {
            entered.continuation.yield(Thread.isMainThread)
            XCTAssertEqual(resume.wait(timeout: .now() + 5), .success)
        }
        let controller = LidLockController(desktop: desktop, wait: { _ in })
        desktop.data.withLock { $0.closed = true }
        controller.synchronize(session: "a", reportedClosed: true)
        let pending = controller.pending
        var stream = entered.stream.makeAsyncIterator()
        let main = await stream.next()
        XCTAssertEqual(main, false)
        controller.disconnect()
        XCTAssertNil(controller.pending)
        resume.signal()
        await pending?.value
        XCTAssertEqual(desktop.state.locks, 1)
        XCTAssertEqual(desktop.state.idleRequests, 0)
    }

    func testReconnectResumesConfirmationWithoutReissuingLock() async {
        for succeeded in [true, false] {
            let desktop = TestLidDesktop()
            desktop.data.withLock {
                $0.closed = true
                $0.confirmLock = succeeded
            }
            let submitted = LockTestSignal()
            let controller = LidLockController(desktop: desktop) { _ in
                let first = desktop.data.withLock {
                    $0.waits += 1
                    return $0.waits == 1
                }
                if first {
                    submitted.signal()
                    try await Task.sleep(for: .seconds(5))
                }
            }
            var results: [LidLockResult] = []
            controller.onResult = { _, result in results.append(result) }
            controller.synchronize(session: "a", reportedClosed: true)
            let old = controller.pending
            await submitted.wait()
            controller.disconnect()
            controller.synchronize(session: "a", reportedClosed: true)
            await old?.value
            await controller.pending?.value
            XCTAssertEqual(desktop.state.locks, 1)
            XCTAssertEqual(results, [succeeded ? .asleep : .unconfirmed])
            XCTAssertEqual(desktop.state.idleRequests, succeeded ? 1 : 0)
        }
    }

    func testStuckPreviousDisplayCannotDelayTheNextLock() async {
        let progress = AsyncStream.makeStream(of: Int.self)
        let resume = DispatchSemaphore(value: 0)
        let blocked = Mutex(false)
        let desktop = TestLidDesktop {
            let first = blocked.withLock {
                let first = !$0
                $0 = true
                return first
            }
            if first {
                progress.continuation.yield(1)
                _ = resume.wait(timeout: .now() + 7)
            }
        }
        desktop.data.withLock {
            $0.closed = true
            $0.onLock = { if $0 == 2 { progress.continuation.yield(2) } }
        }
        let controller = LidLockController(desktop: desktop, wait: { _ in })
        let timeout = Task {
            try await Task.sleep(for: .seconds(3))
            progress.continuation.finish()
        }
        defer { timeout.cancel() }
        controller.synchronize(session: "a", reportedClosed: true)
        let first = controller.pending
        var events = progress.stream.makeAsyncIterator()
        let entered = await events.next()
        XCTAssertEqual(entered, 1)
        controller.lidChanged(closed: false)
        desktop.data.withLock { $0.console = .unlocked }
        controller.lidChanged(closed: true)
        let second = await events.next()
        XCTAssertEqual(second, 2)
        desktop.data.withLock { $0.closed = false }
        controller.lidChanged(closed: false)
        resume.signal()
        await first?.value
        await controller.pending?.value
        XCTAssertEqual(desktop.state.locks, 2)
        XCTAssertEqual(desktop.state.idleRequests, 0)
    }

    func testLockAndRevocationDoNotNeedTheMainRunLoop() {
        let requested = DispatchSemaphore(value: 0)
        let revoked = DispatchSemaphore(value: 0)
        let desktop = TestLidDesktop()
        desktop.data.withLock {
            $0.confirmLock = false
            $0.onLock = { _ in requested.signal() }
        }
        let controller = LidLockController(desktop: desktop, lockBudget: 0.35)
        controller.synchronize(session: "a", reportedClosed: false) { id in
            if id == "a" { revoked.signal() }
        }
        desktop.data.withLock { $0.closed = true }
        DispatchQueue.global().async { controller.lidChanged(closed: true) }
        // Deliberately keep the main actor occupied through the entire deadline.
        XCTAssertEqual(requested.wait(timeout: .now() + 2), .success)
        XCTAssertEqual(revoked.wait(timeout: .now() + 2), .success)
        XCTAssertEqual(desktop.state.locks, 1)
        XCTAssertEqual(desktop.state.idleRequests, 0)
    }

    func testBlockedLidOrOwnerReadExpiresIndependentlyAndCannotLockAfterTimeout() async {
        for blockSensor in [true, false] {
            let resume = DispatchSemaphore(value: 0)
            let desktop = TestLidDesktop()
            let block: @Sendable () -> Void = { _ = resume.wait(timeout: .now() + 4) }
            desktop.data.withLock {
                $0.closed = true
                if blockSensor { $0.onLidRead = block } else { $0.onConsoleRead = block }
            }
            let controller = LidLockController(desktop: desktop, lockBudget: 0.2)
            var results: [LidLockResult] = []
            let completed = LockTestSignal()
            let revoked = LockTestSignal()
            controller.onResult = { _, result in
                results.append(result)
                completed.signal()
            }
            controller.synchronize(session: "s", reportedClosed: true) { id in
                XCTAssertEqual(id, "s")
                revoked.signal()
            }
            let pending = controller.pending
            await revoked.wait(timeout: .seconds(2))
            await completed.wait()
            XCTAssertNil(controller.pending)
            resume.signal()
            await pending?.value
            XCTAssertEqual(results, [.unconfirmed])
            XCTAssertEqual(desktop.state.locks, 0)
            XCTAssertEqual(desktop.state.idleRequests, 0)
        }
    }

    func testPhysicalCloseSupersedesStalledInitialProbe() async {
        let entered = LockTestSignal()
        let locked = LockTestSignal()
        let resume = DispatchSemaphore(value: 0)
        let desktop = TestLidDesktop()
        desktop.data.withLock {
            $0.onLidRead = {
                entered.signal()
                _ = resume.wait(timeout: .now() + 4)
            }
            $0.onLock = { _ in locked.signal() }
        }
        let controller = LidLockController(desktop: desktop, wait: { _ in })
        controller.synchronize(session: "a", reportedClosed: false)
        let probe = controller.pending
        await entered.wait()
        desktop.data.withLock { $0.onLidRead = nil }
        controller.lidChanged(closed: true)
        controller.lidChanged(closed: false)
        await locked.wait(timeout: .seconds(2))
        resume.signal()
        await probe?.value
        await controller.pending?.value
        XCTAssertEqual(desktop.state.locks, 1)
        XCTAssertEqual(desktop.state.idleRequests, 0)
    }

    func testOutageOrUnplugCannotEraseDeadlineAfterSubmittingLock() async {
        for unplug in [true, false] {
            let desktop = TestLidDesktop()
            let submitted = LockTestSignal()
            let finished = LockTestSignal()
            desktop.data.withLock {
                $0.closed = true
                $0.confirmLock = false
                $0.onLock = { _ in submitted.signal() }
            }
            let controller = LidLockController(desktop: desktop, lockBudget: 0.5) { _ in
                try await Task.sleep(for: .seconds(10))
            }
            var results: [LidLockResult] = []
            controller.onResult = { id, result in
                XCTAssertEqual(id, "s")
                results.append(result)
                finished.signal()
            }
            controller.synchronize(session: "s", reportedClosed: true)
            await submitted.wait()
            if unplug {
                controller.synchronize(session: "s", applied: false, reportedClosed: true)
            } else {
                controller.disconnect()
            }
            await finished.wait()
            controller.synchronize(session: "s", reportedClosed: true)
            await controller.pending?.value
            XCTAssertEqual(results, [.unconfirmed])
            XCTAssertEqual(desktop.state.locks, 1)
        }
    }

    func testReconnectAfterIdleRequestObservesOnly() async {
        let desktop = TestLidDesktop()
        desktop.data.withLock { $0.closed = true }
        let issued = LockTestSignal()
        let controller = LidLockController(desktop: desktop) { _ in
            if desktop.state.idleRequests == 1 {
                issued.signal()
                try await Task.sleep(for: .seconds(10))
            }
        }
        var results: [LidLockResult] = []
        controller.onResult = { _, result in
            results.append(result)
            issued.signal()
        }
        controller.synchronize(session: "s", reportedClosed: true)
        await issued.wait()
        controller.disconnect()
        controller.synchronize(session: "s", reportedClosed: true)
        await controller.pending?.value
        XCTAssertEqual(desktop.state.locks, 1)
        XCTAssertEqual(desktop.state.idleRequests, 1)
        XCTAssertEqual(results, [.asleep])
    }

    func testReconnectCanRecoverACloseCancelledBeforeDispatch() async {
        let desktop = TestLidDesktop()
        let controller = LidLockController(desktop: desktop, wait: { _ in })
        desktop.data.withLock { $0.closed = true }
        controller.synchronize(session: "a", reportedClosed: true)
        let old = controller.pending
        controller.disconnect()
        controller.synchronize(session: "a", reportedClosed: true)
        await old?.value
        await controller.pending?.value
        XCTAssertEqual(desktop.state.locks, 1)
        XCTAssertEqual(desktop.state.idleRequests, 1)
    }

    func testEndingSessionCancelsQueuedWork() async {
        let desktop = TestLidDesktop()
        // Hold the worker before submission. MainActor ordering cannot delay it.
        let entered = LockTestSignal()
        let release = DispatchSemaphore(value: 0)
        desktop.data.withLock {
            $0.onConsoleRead = {
                entered.signal()
                _ = release.wait(timeout: .now() + 5)
            }
        }
        let controller = LidLockController(desktop: desktop, wait: { _ in })
        controller.synchronize(session: "a", reportedClosed: false)
        controller.lidChanged(closed: true)
        let job = controller.pending
        await entered.wait()
        controller.synchronize(session: nil, reportedClosed: nil)
        release.signal()
        await job?.value
        XCTAssertEqual(desktop.state.locks, 0)
        XCTAssertEqual(desktop.state.idleRequests, 0)
    }

    private func exercise(
        _ expected: LidLockResult, locks: Int = 1, requests: Int = 0, maxWaits: Int = 5,
        prepare: (inout TestLidDesktop.State) -> Void = { _ in },
        advance: @escaping @Sendable (inout TestLidDesktop.State) -> Void = { _ in }
    ) async {
        let desktop = TestLidDesktop()
        desktop.data.withLock {
            $0.closed = true
            prepare(&$0)
        }
        let controller = LidLockController(desktop: desktop) { _ in
            desktop.data.withLock {
                $0.waits += 1
                advance(&$0)
            }
        }
        var results: [LidLockResult] = []
        controller.onResult = { _, result in results.append(result) }
        controller.synchronize(session: "a", reportedClosed: true)
        await controller.pending?.value
        XCTAssertEqual(results, [expected])
        XCTAssertEqual(desktop.state.locks, locks)
        XCTAssertEqual(desktop.state.idleRequests, requests)
        XCTAssertLessThanOrEqual(desktop.state.waits, maxWaits)
        XCTAssertNil(controller.pending)
    }

    func testMissingOwnershipIsRetriedBeforeSubmittingAndNeverAssumed() async {
        await exercise(.unconfirmed, locks: 0) { $0.console = .unavailable }
        await exercise(
            .asleep, requests: 1, prepare: { $0.console = .unavailable },
            advance: { if $0.waits == 1 { $0.console = .unlocked } })
        await exercise(
            .sessionChanged, locks: 0, prepare: { $0.console = .unavailable },
            advance: { $0.console = .notOwner })
        await exercise(
            .asleep, requests: 1, maxWaits: 8, prepare: { $0.console = .unavailable },
            advance: { if $0.waits == 5 { $0.console = .unlocked } })
    }

    func testAlreadyLockedOrSleepingNeedsNoRedundantRequest() async {
        await exercise(.asleep, locks: 0) {
            $0.console = .locked
            $0.display = .asleep
        }
        await exercise(.asleep, locks: 0, requests: 1) { $0.console = .locked }
        await exercise(.asleep) { $0.display = .asleep }
        await exercise(
            .asleep, requests: 1, prepare: { $0.confirmLock = false },
            advance: { if $0.waits == 3 { $0.console = .locked } })
    }

    func testLateLockStillVerifiesDisplayAfterTheOnlyIdleRequest() async {
        for confirmed in [true, false] {
            await exercise(
                confirmed ? .asleep : .displayAwake, requests: 1, maxWaits: 9,
                prepare: {
                    $0.confirmLock = false
                    $0.confirmSleep = confirmed
                },
                advance: { if $0.waits == 5 { $0.console = .locked } })
        }
    }

    func testDoNotBlankAfterUnlockOpenUnknownLidOrUserSwitch() async {
        await exercise(.sessionChanged, locks: 0) { $0.console = .notOwner }
        await exercise(.sessionChanged, advance: { $0.console = .notOwner })
        await exercise(.unlocked, advance: { if $0.waits == 2 { $0.console = .unlocked } })
        await exercise(.opened, advance: { if $0.waits == 2 { $0.closed = false } })
        await exercise(.displayAwake, advance: { $0.closed = nil })
    }

    func testUnconfirmedLockOrDisplayIsVisibleAndBounded() async {
        await exercise(.unconfirmed) { $0.confirmLock = false }
        await exercise(.unconfirmed) {
            $0.console = .unknown
            $0.confirmLock = false
        }
        await exercise(.displayFailed, requests: 1) { $0.idleSucceeds = false }
        await exercise(.displayAwake, requests: 1) { $0.confirmSleep = false }
        await exercise(.displayUnknown, requests: 1) {
            $0.display = .unknown
            $0.confirmSleep = false
        }
        XCTAssertNotNil(LidLockResult.unconfirmed.warning)
        XCTAssertNotNil(LidLockResult.displayAwake.warning)
        XCTAssertNil(LidLockResult.asleep.warning)
    }
}
