import LidKeepCore
import Synchronization
import XCTest

@testable import LidKeepFeature
@testable import LidKeepSystem

private final class PausePeer: NSObject, NSXPCListenerDelegate, EngineProtocol, Sendable {
    let requests = Mutex<[EngineRequest]>([])
    let received = DispatchSemaphore(value: 0)
    let respond = DispatchSemaphore(value: 0)
    let lost = DispatchSemaphore(value: 0)
    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        connection.exportedInterface = NSXPCInterface(with: EngineProtocol.self)
        connection.exportedObject = self
        connection.invalidationHandler = { [lost] in lost.signal() }
        connection.resume()
        return true
    }
    func observe(lockOnClose: Bool) {}
    func diagnostics(withReply reply: @escaping @Sendable (Data?, String?) -> Void) { reply(nil, nil) }

    func request(_ data: Data, withReply reply: @escaping @Sendable (Data?, String?) -> Void) {
        guard let request = try? JSONDecoder().decode(EngineRequest.self, from: data) else {
            return reply(nil, "Invalid request")
        }
        requests.withLock { $0.append(request) }
        received.signal()
        _ = respond.wait(timeout: .now() + 4)
        reply(nil, "Rejected")
    }
}

@MainActor
final class XPCReplyTests: XCTestCase {
    private func lidSnapshot(
        _ id: String, _ applied: Bool, _ revision: UInt64, closed: Bool = false, instance: String = "engine"
    ) -> EngineSnapshot {
        let active = EngineSnapshot.Session(
            generation: id, timing: .unlimited, battery: BatteryPolicy(allowsBattery: false), applied: applied)
        var result = EngineSnapshot(
            control: .running(session: active), observedAt: 100, reason: applied ? .run : .waitForAC,
            power: PowerSample(onAC: applied, lidClosed: closed, sleepDisabled: applied), ownsSleepSetting: applied,
            recoveryHealthy: true)
        result.monitoring = MonitoringDiagnostics(
            instance: instance, active: true, powerReads: 1, ownershipWrites: 1, guardianRequests: 1,
            revision: revision)
        return result
    }

    func testLockProofRequiresTheBoundConnectionLiveGenerationAndRealLock() async {
        let listener = NSXPCListener.anonymous()
        let link = ServiceChannel.Link(connection: NSXPCConnection(listenerEndpoint: listener.endpoint))
        defer {
            link.invalidate()
            listener.invalidate()
        }
        let desktop = TestLidDesktop()
        let controller = LidLockController(desktop: desktop, wait: { _ in })
        let id = UUID().uuidString
        let deadline = ContinuousTime.now() + Configuration.lockConfirmationTimeout
        controller.bind(lidSnapshot(id, true, 1), engine: link, recovery: nil)
        let unlocked = await controller.confirmLock(on: link.id, session: id, before: deadline)
        XCTAssertFalse(unlocked)
        desktop.data.withLock { $0.console = .locked }
        let valid = await controller.confirmLock(on: link.id, session: id, before: deadline)
        XCTAssertTrue(valid)
        desktop.data.withLock { $0.console = .unlocked }
        let reused = await controller.confirmLock(on: link.id, session: id, before: deadline)
        XCTAssertFalse(reused)
        desktop.data.withLock { $0.console = .locked }
        for (owner, generation, time) in [(UUID(), id, deadline), (link.id, "old", deadline), (link.id, id, 0)] {
            let stale = await controller.confirmLock(on: owner, session: generation, before: time)
            XCTAssertFalse(stale)
        }
        controller.disconnect()
        let detached = await controller.confirmLock(on: link.id, session: id, before: deadline)
        XCTAssertFalse(detached)
        XCTAssertEqual(desktop.state.locks, 0)
        XCTAssertEqual(desktop.state.idleRequests, 0)
    }

    func testKnownCloseArmsBeforeLidIOAndSurvivesPushOrFastReopen() async {
        for reopen in [false, true] {
            let listener = NSXPCListener.anonymous()
            let link = ServiceChannel.Link(connection: NSXPCConnection(listenerEndpoint: listener.endpoint))
            defer {
                link.invalidate()
                listener.invalidate()
            }
            let id = UUID().uuidString
            let desktop = TestLidDesktop()
            let locked = LockTestSignal()
            let release = DispatchSemaphore(value: 0)
            let controller = LidLockController(desktop: desktop, lockBudget: 0.5, wait: { _ in })
            controller.bind(lidSnapshot(id, false, 1), engine: link, recovery: nil)
            desktop.data.withLock {
                $0.closed = true
                $0.onLidRead = { _ = release.wait(timeout: .now() + 3) }
                $0.onLock = { _ in locked.signal() }
            }
            controller.lidChanged(closed: true)
            let applied = lidSnapshot(id, true, 2, closed: true)
            let done = LockTestSignal()
            DispatchQueue.global().async {
                controller.receive(applied, on: link.id)
                done.signal()
            }
            await locked.wait(timeout: .seconds(1))
            controller.bind(lidSnapshot(id, true, 3, closed: true), engine: link, recovery: nil)
            if reopen { controller.lidChanged(closed: false) }
            desktop.data.withLock { $0.onLidRead = nil }
            release.signal()
            await done.wait()
            await controller.pending?.value
            XCTAssertEqual(desktop.state.locks, 1)
            if reopen { XCTAssertEqual(desktop.state.idleRequests, 0) }
        }
    }

    func testPowerFlapAfterSubmissionDoesNotCreateAnotherLock() async {
        let listener = NSXPCListener.anonymous()
        let link = ServiceChannel.Link(connection: NSXPCConnection(listenerEndpoint: listener.endpoint))
        defer {
            link.invalidate()
            listener.invalidate()
        }
        let id = UUID().uuidString
        let desktop = TestLidDesktop()
        let submitted = LockTestSignal()
        desktop.data.withLock {
            $0.closed = true
            $0.confirmLock = false
        }
        let controller = LidLockController(desktop: desktop) { _ in
            if desktop.data.withLock({
                $0.waits += 1
                return $0.waits == 1
            }) {
                submitted.signal()
                try await Task.sleep(for: .seconds(6))
            }
        }
        controller.bind(lidSnapshot(id, true, 1, closed: true), engine: link, recovery: nil)
        await submitted.wait()
        controller.receive(lidSnapshot(id, false, 2, closed: true), on: link.id)
        desktop.data.withLock { $0.confirmLock = true }
        controller.receive(lidSnapshot(id, true, 3, closed: true), on: link.id)
        await controller.pending?.value
        XCTAssertEqual(desktop.state.locks, 1)
    }

    func testLidRevocationReachesXPCAndWithdrawsWhileMainThreadIsBlocked() throws {
        let peer = PausePeer()
        let listener = NSXPCListener.anonymous()
        listener.delegate = peer
        listener.resume()
        let channel = ServiceChannel()
        defer {
            channel.invalidate()
            listener.invalidate()
        }
        let link = ServiceChannel.Link(connection: NSXPCConnection(listenerEndpoint: listener.endpoint))
        link.connection.remoteObjectInterface = NSXPCInterface(with: EngineProtocol.self)
        channel.activate(link)
        let id = UUID().uuidString
        let desktop = TestLidDesktop()
        desktop.data.withLock { $0.confirmLock = false }
        let controller = LidLockController(desktop: desktop, lockBudget: 0.2)
        let waiting = lidSnapshot(id, false, 1)
        let applied = lidSnapshot(id, true, 2)
        let foreign = lidSnapshot(id, false, 3, instance: "other")
        controller.bind(waiting, engine: link, recovery: nil)
        DispatchQueue.global().async {
            controller.receive(applied, on: link.id)
            controller.receive(waiting, on: link.id)
            controller.receive(foreign, on: link.id)
            controller.receive(waiting, on: UUID())
            desktop.data.withLock { $0.closed = true }
            controller.lidChanged(closed: true)
        }
        XCTAssertEqual(peer.received.wait(timeout: .now() + 3), .success)
        XCTAssertNil(controller.stop("unrelated"))
        for _ in 0..<100 { controller.stop(id) }
        peer.respond.signal()
        XCTAssertEqual(peer.lost.wait(timeout: .now() + 3), .success)
        let requests = peer.requests.withLock { $0 }
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(requests.first?.command, .pause)
        XCTAssertEqual(requests.first?.target, .session(id))
    }

    func testDelayedFailureCannotWithdrawANewerSessionOnTheSameLink() async throws {
        let peer = PausePeer()
        let listener = NSXPCListener.anonymous()
        listener.delegate = peer
        listener.resume()
        let channel = ServiceChannel()
        defer {
            channel.invalidate()
            listener.invalidate()
        }
        let link = ServiceChannel.Link(connection: NSXPCConnection(listenerEndpoint: listener.endpoint))
        link.connection.remoteObjectInterface = NSXPCInterface(with: EngineProtocol.self)
        channel.activate(link)
        let old = LidRevocation("old", engine: link, recovery: nil)
        let task = try XCTUnwrap(old.stop("old"))
        XCTAssertEqual(peer.received.wait(timeout: .now() + 2), .success)
        let new = try XCTUnwrap(LidRevocation.bind(old, generation: "new", engine: link, recovery: nil))
        XCTAssertNil(old.stop("old"))
        peer.respond.signal()
        _ = await task.result
        peer.respond.signal()
        let next = try XCTUnwrap(new.stop("new"))
        XCTAssertEqual(peer.received.wait(timeout: .now() + 2), .success)
        _ = await next.result
        XCTAssertEqual(peer.requests.withLock { $0.map(\.target) }, [.session("old"), .session("new")])
    }

    func testOnlyTheCurrentAttachmentCanConfirmOrAnnounceADisconnect() throws {
        let listener = NSXPCListener.anonymous()
        let channel = ServiceChannel()
        var lost = 0
        channel.onDisconnect = { lost += 1 }
        func link() -> ServiceChannel.Link {
            ServiceChannel.Link(connection: NSXPCConnection(listenerEndpoint: listener.endpoint))
        }
        defer {
            channel.invalidate()
            listener.invalidate()
        }
        listener.resume()
        for _ in 0..<64 {
            let old = link()
            channel.activate(old, awaitingAdmission: true)
            XCTAssertNil(channel.ready)
            let next = link()
            channel.activate(next, awaitingAdmission: true)
            XCTAssertThrowsError(try channel.confirm(old.id))
            channel.disconnect(old.id)
            XCTAssertNil(channel.ready)
            try channel.confirm(next.id)
            XCTAssertEqual(channel.ready?.id, next.id)
            channel.disconnect(old.id)
            XCTAssertEqual(channel.ready?.id, next.id)
            let before = lost
            channel.disconnect(next.id)
            channel.disconnect(next.id)
            XCTAssertNil(channel.current)
            XCTAssertEqual(lost, before + 1)
            let retiring = link()
            channel.activate(retiring)
            channel.invalidate()
            channel.disconnect(retiring.id)
            XCTAssertEqual(lost, before + 1)
        }
        XCTAssertEqual(lost, 64)
    }

    func testRepliesAndPushesRequireServiceIdentityAndARevision() throws {
        var snapshot = EngineSnapshot(
            control: .idle(id: UUID()), observedAt: 0, reason: .end(.paused), power: PowerSample(onAC: true),
            ownsSleepSetting: false, recoveryHealthy: true)
        func decode() throws -> EngineSnapshot {
            try EngineSnapshot.decodeObservation(JSONEncoder().encode(snapshot))
        }
        XCTAssertThrowsError(try decode())
        snapshot.monitoring = MonitoringDiagnostics(
            instance: "", active: false, powerReads: 0,
            ownershipWrites: 0, guardianRequests: 0, revision: 1)
        XCTAssertThrowsError(try decode())
        snapshot.monitoring?.instance = "E"
        snapshot.monitoring?.revision = 0
        XCTAssertThrowsError(try decode())
        snapshot.monitoring?.revision = 1
        XCTAssertEqual(try decode(), snapshot)
        snapshot.protocolVersion -= 1
        XCTAssertThrowsError(try decode())
    }

    func testAVisibleSessionMustAlsoBeAddressableByTheApp() throws {
        for size in [0, 1, 100, 101] {
            let session = EngineSnapshot.Session(
                generation: String(repeating: "x", count: size), timing: .unlimited,
                battery: .init(allowsBattery: true), applied: true)
            var snapshot = EngineSnapshot(
                control: .running(session: session), observedAt: 1, reason: .run, power: PowerSample(onAC: true),
                ownsSleepSetting: true, recoveryHealthy: true)
            snapshot.monitoring = MonitoringDiagnostics(
                instance: "E", active: true, powerReads: 1, ownershipWrites: 1, guardianRequests: 1, revision: 1)
            let data = try JSONEncoder().encode(snapshot)
            if (1...100).contains(size) {
                let received = try EngineSnapshot.decodeObservation(data)
                _ = try EngineRequest(.pause, target: XCTUnwrap(received.control.target), issuedAt: 100)
            } else {
                XCTAssertThrowsError(try EngineSnapshot.decodeObservation(data))
            }
        }
    }

    func testBuildAndProtocolMustMatchEvenWhenTheMarketingVersionIsUnchanged() throws {
        var snapshot = EngineSnapshot(
            control: .idle(id: UUID()), observedAt: 0, reason: .end(.paused), power: PowerSample(onAC: true),
            ownsSleepSetting: false, recoveryHealthy: true)
        XCTAssertTrue(snapshot.isCompatible)
        snapshot.buildNumber = "other-build"
        let reply = try JSONDecoder().decode(EngineSnapshot.self, from: JSONEncoder().encode(snapshot))
        XCTAssertFalse(reply.isCompatible)
        snapshot.buildNumber = Configuration.buildNumber
        snapshot.protocolVersion += 1
        XCTAssertFalse(snapshot.isCompatible)
    }

    func testExpiredReplyIsRejectedEvenBeforeTimeoutCallbackRuns() async {
        do {
            let _: Int = try await withCheckedThrowingContinuation { continuation in
                let once = XPCReply(continuation, expiresAt: ContinuousTime.now())
                once.finish(.success(42))
            }
            XCTFail("An expired acknowledgement must not overwrite current state")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("超时"))
        }
    }

    func testConcurrentSuccessAndFailureCompleteExactlyOnce() async throws {
        for _ in 0..<32 {
            let value: Int = try await withCheckedThrowingContinuation { continuation in
                let once = XPCReply(continuation, timeout: 2)
                DispatchQueue.concurrentPerform(iterations: 256) { index in
                    once.finish(.success(index))
                    once.finish(.failure(ServiceError("late transport failure")))
                }
            }
            XCTAssertTrue((0..<256).contains(value))
        }
    }

    func testOnlyLostStartOrPauseRepliesRequireDetachingTheOwner() {
        let timeout = ReplyTimeout()
        XCTAssertFalse(timeout.requiresDisconnect(for: .status))
        XCTAssertFalse(timeout.requiresDisconnect(for: .heartbeat))
        XCTAssertTrue(timeout.requiresDisconnect(for: .pause))
        XCTAssertFalse(timeout.requiresDisconnect(for: .setDuration(minutes: .never)))
        XCTAssertFalse(timeout.requiresDisconnect(for: .updatePolicy(BatteryPolicy(allowsBattery: true))))
        XCTAssertTrue(
            timeout.requiresDisconnect(
                for: .start(
                    SessionOptions(autoCloseMinutes: .never, battery: BatteryPolicy(allowsBattery: false)))))
    }

    func testTimeoutIgnoresLateReplyAndFailure() async {
        let saved = Mutex<XPCReply<Int>?>(nil)
        do {
            let _: Int = try await withCheckedThrowingContinuation { continuation in
                saved.withLock { $0 = XPCReply(continuation, timeout: 0.01) }
            }
            XCTFail("Timeout must reject the request")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("超时"))
        }
        saved.withLock { reply in
            reply?.finish(.success(42))
            reply?.finish(.failure(ServiceError("late failure")))
            reply = nil
        }
    }

    func testRecoveryReplyAfterAppTimeoutCannotEnablePower() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let delayed = Mutex<EngineController.AuthorizationReply?>(nil)
        // Freeze the service at admission until the real App reply times out.
        // Slow fixture setup must not turn this into an expired-before-send test.
        let issued: TimeInterval = 100
        let serviceTime = Mutex(issued)
        let uid = UInt32(getuid())
        let (engine, power) = try ServiceActor.sync {
            let store = try RootStore(directory: folder, owner: uid)
            let power = StartPower()
            let engine = EngineController(
                store: store, power: power, bootID: "test",
                clock: { serviceTime.withLock { $0 } }, continuousClock: { serviceTime.withLock { $0 } },
                clientIsCurrent: { _, _ in true },
                recoveryPulse: {
                    RecoveryPulse(
                        bootID: "test", uptime: issued, desktopAllowsControl: true, powerDeadline: issued + 5)
                }, revokeRecovery: { _, _ in },
                armRecovery: { _, reply in delayed.withLock { $0 = reply } },
                makeSessionGuardian: { _ in StartGuardian() })
            try engine.start()
            return (engine, power)
        }
        let command = EngineCommand.start(
            SessionOptions(autoCloseMinutes: .never, battery: BatteryPolicy(allowsBattery: true)))
        let request = try EngineRequest(
            command, target: XCTUnwrap(ServiceActor.sync { engine.controlTarget }), issuedAt: issued,
            within: 0.25)
        do {
            let _: EngineSnapshot = try await withCheckedThrowingContinuation { continuation in
                let reply = XPCReply(continuation, timeout: request.deadline.expiresAt - issued)
                ServiceActor.sync {
                    engine.execute(
                        request, sessionID: "app", uid: uid,
                        now: issued, consoleUID: { uid }, isCurrent: { true },
                        reply: reply.finish)
                }
            }
            XCTFail("The App should have timed out")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("超时"))
        }
        let authorization = try XCTUnwrap(delayed.withLock { $0 })
        serviceTime.withLock { $0 = request.deadline.expiresAt }
        let writes = ServiceActor.sync {
            // The permit arrives before the server hears the App disconnect.
            authorization(.success(true))
            engine.disconnect(sessionID: "app")
            return power.enableWrites
        }
        XCTAssertEqual(writes, 0, "A request that has already timed out must never enable power")
    }
}

@ServiceActor
private final class StartPower: KeepAwakeApplying {
    var enableWrites = 0
    private var disabled = false
    func sample() -> PowerSample { PowerSample(onAC: true, batteryPercent: 80, sleepDisabled: disabled) }
    func readSleepDisabled() -> Bool? { disabled }
    func observeSleepSetting(after delay: TimeInterval, _ reply: @escaping @ServiceActor @Sendable (Bool?) -> Void) {
        reply(readSleepDisabled())
    }
    func enableKeepAwake(beforeWrite: () throws -> Void) throws {
        try beforeWrite()
        enableWrites += 1
        disabled = true
    }
    func restoreSleep() throws { disabled = false }
    func prepareLidSleep() throws -> PreparedLidSleep? { nil }
}

@ServiceActor
private final class StartGuardian: SessionGuarding {
    var isRunning: Bool { true }
    func confirmReady(_ completion: @escaping @ServiceActor @Sendable (Result<Void, Error>) -> Void) {
        completion(.success(()))
    }
    func renew(_ deadlines: SessionProtection.Deadlines, request: TimeInterval?) throws {}
    func disarm() throws {}
}
