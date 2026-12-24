import LidKeepCore
import Synchronization
import XCTest

@testable import LidKeepFeature
@testable import LidKeepSystem

@MainActor
final class XPCReplyTests: XCTestCase {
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

    func testOnlyLostMutationRepliesRequireDetachingTheOwner() {
        let timeout = ReplyTimeout()
        XCTAssertFalse(timeout.requiresDisconnect(for: .status))
        XCTAssertFalse(timeout.requiresDisconnect(for: .heartbeat))
        XCTAssertTrue(timeout.requiresDisconnect(for: .pause))
        XCTAssertTrue(timeout.requiresDisconnect(for: .setDuration(minutes: .never)))
        XCTAssertTrue(timeout.requiresDisconnect(for: .updatePolicy(BatteryPolicy(allowsBattery: true))))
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
        let uid = UInt32(getuid())
        let (engine, power) = try ServiceActor.sync {
            let store = try RootStore(directory: folder, owner: uid)
            let power = StartPower()
            let engine = EngineController(
                store: store, power: power, bootID: "test",
                clock: { ProcessInfo.processInfo.systemUptime }, continuousClock: ContinuousTime.now,
                clientIsCurrent: { _, _ in true },
                recoveryPulse: {
                    RecoveryPulse(
                        bootID: "test", uptime: ProcessInfo.processInfo.systemUptime, desktopAllowsControl: true)
                }, revokeRecovery: { _, _ in },
                armRecovery: { _, reply in delayed.withLock { $0 = reply } },
                makeSessionGuardian: { _ in StartGuardian() })
            try engine.start()
            return (engine, power)
        }
        let command = EngineCommand.start(
            SessionOptions(autoCloseMinutes: .never, battery: BatteryPolicy(allowsBattery: true)))
        let request = try EngineRequest(
            command, target: XCTUnwrap(ServiceActor.sync { engine.controlTarget }), issuedAt: ContinuousTime.now(),
            within: 0.25)
        do {
            let _: EngineSnapshot = try await withCheckedThrowingContinuation { continuation in
                let reply = XPCReply(continuation, timeout: request.deadline.expiresAt - ContinuousTime.now())
                ServiceActor.enqueue {
                    engine.execute(
                        request, sessionID: "app", uid: uid,
                        now: ProcessInfo.processInfo.systemUptime, consoleUID: { uid }, isCurrent: { true },
                        reply: reply.finish)
                }
            }
            XCTFail("The App should have timed out")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("超时"))
        }
        let authorization = try XCTUnwrap(delayed.withLock { $0 })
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
    func renew(_ deadlines: SessionProtection.Deadlines) throws {}
    func disarm() throws {}
}
