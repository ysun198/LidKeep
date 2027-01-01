import Darwin
import LidKeepCore
import Synchronization
import XCTest

@testable import LidKeepRecoveryService
@testable import LidKeepSystem

private func testLease(at now: TimeInterval) -> EngineLease {
    EngineLease(
        bootID: "boot-A", sessionID: "app-A", ownerUID: getuid(),
        engine: ProcessIdentity(pid: getpid(), auditToken: Data()), now: now,
        battery: BatteryPolicy(allowsBattery: true))
}

/// Real bidirectional NSXPC. No mach service registration and no power writes.
private final class HealthPeer: NSObject, NSXPCListenerDelegate, RecoveryHealthProtocol, Sendable {
    @ServiceActor private var connection: NSXPCConnection?
    private let stream = Mutex("")
    let progressArrived = DispatchSemaphore(value: 0)
    let instance: String
    var id: String { stream.withLock { $0 } }

    init(instance: String = "A") { self.instance = instance }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        connection.exportedObject = self
        connection.exportedInterface = NSXPCInterface(with: RecoveryHealthProtocol.self)
        connection.remoteObjectInterface = NSXPCInterface(with: RecoveryEventsProtocol.self)
        // Foundation lends the connection to the listener delegate. As in
        // VerifiedListener, transfer it once, before activating it.
        nonisolated(unsafe) let accepted = connection
        return ServiceActor.sync {
            self.connection = accepted
            accepted.activate()
            return true
        }
    }

    @ServiceActor func disconnect() {
        connection?.invalidate()
        connection = nil
    }

    func readiness(
        requestedAt: TimeInterval, revokedGeneration: String?, revokedReason: String?,
        withReply reply: @escaping @Sendable (String, String?, String?, String, Bool) -> Void
    ) {
        reply("boot-A", nil, nil, "A", true)
    }

    func admit(
        _ admission: Data, stream: String, requestedAt: TimeInterval,
        withReply reply: @escaping @Sendable (AdmissionOutcome, String, TimeInterval, Bool) -> Void
    ) {
        self.stream.withLock { $0 = stream }
        reply(.allowed, instance, requestedAt + Configuration.powerObservationTimeout, false)
    }

    func progress(_ stream: String, engine: TimeInterval, client: TimeInterval) {
        if id == stream { progressArrived.signal() }
    }

    func emit(
        _ id: String, started: TimeInterval?, stop: StopReason? = nil, through: TimeInterval? = nil,
        published: TimeInterval? = nil, powerPending: Bool = false
    ) {
        ServiceActor.sync {
            let peer = connection?.remoteObjectProxy as? RecoveryEventsProtocol
            XCTAssertNotNil(peer)
            peer?.evidence(
                id, started: started.map(NSNumber.init(value:)),
                completed: published ?? ProcessInfo.processInfo.systemUptime,
                powerDeadline: through ?? ContinuousTime.now() + Configuration.powerObservationTimeout,
                powerPending: powerPending, revoked: stop?.rawValue)
        }
    }

    func revoke(_ generation: String, reason: String, withReply reply: @escaping @Sendable (Bool) -> Void) {
        reply(true)
    }
}

final class RecoveryRenewalTests: XCTestCase {
    private func withClient(
        _ peer: HealthPeer, observation: @escaping @ServiceActor () -> TimeInterval = { .infinity },
        run: (RecoveryHealthClient) throws -> Void
    ) rethrows {
        let listener = NSXPCListener.anonymous()
        listener.delegate = peer
        listener.resume()
        defer {
            ServiceActor.sync { peer.disconnect() }
            listener.invalidate()
            withExtendedLifetime(peer) {}
        }
        let endpoint = listener.endpoint
        let ready = expectation(description: "Readiness")
        let client = ServiceActor.sync {
            let health = RecoveryHealthClient(observationDeadline: observation) {
                NSXPCConnection(listenerEndpoint: endpoint)
            }
            health.checkReadiness { ok in
                XCTAssertTrue(ok)
                ready.fulfill()
            }
            return health
        }
        wait(for: [ready], timeout: 3)
        defer {
            ServiceActor.sync {
                client.didUpdate = nil
                client.scheduleInspection = nil
            }
        }
        try run(client)
    }

    private func arm(_ client: RecoveryHealthClient, _ lease: EngineLease, accepted: Bool = true) {
        let complete = expectation(description: "Arm response")
        ServiceActor.sync {
            client.arm(
                RecoveryAdmission(lease: lease, activationID: nil, deadline: .init(startingAt: ContinuousTime.now()))
            ) { result in
                XCTAssertEqual((try? result.get()) == true, accepted)
                complete.fulfill()
            }
        }
        wait(for: [complete], timeout: 3)
    }

    func testSignedChannelShapeUsesIndependentProgressAndRejectsOldArms() throws {
        let peer = HealthPeer()
        try withClient(peer) { client in
            let lease = testLease(at: ProcessInfo.processInfo.systemUptime)
            arm(client, lease)
            let old = peer.id
            arm(client, lease)
            XCTAssertNotEqual(old, peer.id)
            let applied = expectation(description: "Only the live stream advances")
            let initial = try ServiceActor.sync { try XCTUnwrap(client.pulse?.uptime) }
            ServiceActor.sync {
                client.didUpdate = { active, _ in
                    XCTAssertEqual(active?.generation, lease.generation)
                    applied.fulfill()
                    return true
                }
                client.checkIn(lease, installed: true)
            }
            XCTAssertEqual(peer.progressArrived.wait(timeout: .now() + 2), .success)
            XCTAssertEqual(ServiceActor.sync { client.pulse?.uptime }, initial)
            let started = ProcessInfo.processInfo.systemUptime
            peer.emit(old, started: started, stop: .thermal)
            peer.emit(old, started: started)
            peer.emit(peer.id, started: started)
            wait(for: [applied], timeout: 2)
            ServiceActor.sync {
                XCTAssertEqual(client.diagnostics.count, 1)
                XCTAssertEqual(client.requestCount, 3)
                XCTAssertNil(client.pulse?.revocation)
                XCTAssertGreaterThan(client.pulse?.uptime ?? 0, initial)
                XCTAssertLessThanOrEqual(client.pulse?.uptime ?? 0, started)
                client.didUpdate = nil
            }
            arm(client, lease)
            ServiceActor.sync { XCTAssertEqual(client.diagnostics.count, 1) }
            arm(client, testLease(at: ProcessInfo.processInfo.systemUptime))
            ServiceActor.sync { XCTAssertEqual(client.diagnostics, RenewalDiagnostics()) }
        }
    }

    func testExpiredLocalNotificationOvertakesSilentPeerEvenOnReceive() {
        let peer = HealthPeer()
        let deadline = ContinuousTime.now() - 1
        withClient(
            peer, observation: { deadline },
            run: { client in
                arm(client, testLease(at: ProcessInfo.processInfo.systemUptime))
                let stopped = expectation(description: "Local notification expired first")
                ServiceActor.sync {
                    client.didUpdate = { _, _ in
                        XCTAssertEqual(client.pulse?.revocation?.reason, .systemStateUnknown)
                        stopped.fulfill()
                        return false
                    }
                }
                peer.emit(peer.id, started: nil, through: ContinuousTime.now() - 0.2)
                wait(for: [stopped], timeout: 2)
            })
    }

    func testFirstExpiredLimitHasOneCauseAcrossBothClocksAndServices() {
        let offsets = [-1.0, 0, 1]
        for verification in offsets {
            for remote in offsets {
                for local in offsets + [.infinity] {
                    for pending in [false, true] {
                        let window = PowerWindow(deadline: 805 + remote, pending: pending)
                        let pulse = RecoveryPulse(
                            bootID: "A", uptime: 99 + verification, desktopAllowsControl: true,
                            powerDeadline: window.deadline, powerPending: pending)
                        let source = RecoveryRuntime.Publisher(
                            id: "stream", session: "owner", lease: testLease(at: 99), verified: pulse.uptime,
                            power: window)
                        let first = min(verification, remote, local)
                        let unknown = local == first || (pending && remote == first)
                        let expected: StopReason? = first > 0 ? nil : (unknown ? .systemStateUnknown : .recoveryLost)
                        XCTAssertEqual(source.expiration(awake: 105, continuous: 805, pending: 805 + local), expected)
                        XCTAssertEqual(
                            LeaseRules.recoveryFailure(
                                pulse, bootID: "A", now: 105, continuousNow: 805, observation: 805 + local), expected)
                    }
                }
            }
        }
    }

    func testDeadlineVetoCannotBeReplacedByLateSuccessOnTheSameTransport() {
        for pending in [false, true] {
            let peer = HealthPeer()
            withClient(peer) { client in
                let lease = testLease(at: ProcessInfo.processInfo.systemUptime)
                arm(client, lease)
                let stopped = expectation(description: "Deadline")
                let expected: StopReason = pending ? .systemStateUnknown : .recoveryLost
                ServiceActor.sync {
                    client.didUpdate = { active, _ in
                        XCTAssertEqual(active?.generation, lease.generation)
                        XCTAssertEqual(client.pulse?.revocation?.reason, expected)
                        stopped.fulfill()
                        return false
                    }
                }
                peer.emit(peer.id, started: nil, through: ContinuousTime.now() - 0.1, powerPending: pending)
                peer.emit(peer.id, started: ProcessInfo.processInfo.systemUptime)
                wait(for: [stopped], timeout: 2)
                ServiceActor.sync {
                    XCTAssertTrue(client.isConnected)
                    XCTAssertNil(client.nextCheckDelay(now: 0))
                    XCTAssertEqual(client.diagnostics.count, 0)
                    XCTAssertEqual(client.pulse?.revocation?.reason, expected)
                }
            }
        }
    }

    func testDeadlineTimerUsesRemoteEvidenceWithoutTreatingSilenceAsAnObservation() throws {
        try ServiceActor.sync {
            for pending in [false, true] {
                var now = 100.0
                let h = try Harness(clock: { now }, continuousClock: { now + 700 })
                _ = try h.enable()
                h.health.pulse?.power = PowerWindow(deadline: 805, pending: pending)
                now = 104.99
                XCTAssertNil(h.engine.deadlineStop(now: now, continuousNow: now + 700))
                now = 105
                XCTAssertEqual(
                    h.engine.deadlineStop(now: now, continuousNow: now + 700),
                    pending ? .systemStateUnknown : .recoveryLost)
            }
        }
    }

    func testPowerFramesAreOrderedCannotRenewIdentityAndRejectExpiredAuthority() throws {
        let peer = HealthPeer()
        try withClient(peer) { client in
            arm(client, testLease(at: ProcessInfo.processInfo.systemUptime))
            let old = try ServiceActor.sync { try XCTUnwrap(client.pulse) }
            let shorter = old.power.deadline - 1
            let shortened = expectation(description: "Power deadline was tightened")
            let stopped = expectation(description: "Invalid timeline is terminal")
            ServiceActor.sync {
                client.scheduleInspection = {
                    let now = ContinuousTime.now()
                    XCTAssertNil(client.reconcilePower(awake: ProcessInfo.processInfo.systemUptime, continuous: now))
                }
                client.didUpdate = { contract, issued in
                    if contract != nil {
                        XCTAssertNil(issued)
                        XCTAssertEqual(client.pulse?.power.deadline, shorter)
                        XCTAssertEqual(client.pulse?.uptime, old.uptime)
                        shortened.fulfill()
                        return true
                    }
                    XCTAssertNil(client.pulse)
                    stopped.fulfill()
                    return false
                }
            }
            let sent = ProcessInfo.processInfo.systemUptime
            peer.emit(peer.id, started: nil, through: shorter, published: sent)
            wait(for: [shortened], timeout: 2)
            let id = peer.id
            peer.emit(id, started: nil, through: old.power.deadline, published: sent.nextDown)
            peer.emit(id, started: nil, through: .nan)
            wait(for: [stopped], timeout: 2)
            ServiceActor.sync { XCTAssertEqual(client.diagnostics.count, 0) }
        }
    }

    func testLocalProgressHasNoReaderAndCannotExtendThePeerProof() throws {
        let peer = HealthPeer()
        try withClient(peer) { client in
            let lease = testLease(at: ProcessInfo.processInfo.systemUptime)
            arm(client, lease)
            try ServiceActor.sync {
                let initial = try XCTUnwrap(client.pulse)
                for _ in 0..<1000 { client.checkIn(lease, installed: true) }
                XCTAssertEqual(client.pulse?.uptime, initial.uptime)
                XCTAssertEqual(client.pulse?.power.deadline, initial.power.deadline)
                XCTAssertEqual(client.diagnostics.count, 0)
            }
            XCTAssertEqual(peer.progressArrived.wait(timeout: .now() + 2), .success)
        }
    }

    func testTimerToWatchdogDuringOverlappingChecks() throws {
        enum Load: CaseIterable { case normal, overlapping, serial }
        for load in Load.allCases {
            let peer = HealthPeer()
            try withClient(peer) { client in
                let lease = testLease(at: ProcessInfo.processInfo.systemUptime)
                arm(client, lease)
                let channel = Pipe()
                let initial = try ServiceActor.sync { try XCTUnwrap(client.pulse) }
                let target = load == .serial ? 2 : 1
                let timer = ServiceActor.sync {
                    var active = lease
                    var attempts = 0
                    var written = 0
                    let timer = ActivityScheduler(sample: {}) { client.scheduleInspection?() }
                    @ServiceActor func write(_ issued: TimeInterval?) {
                        guard let pulse = client.pulse else { return XCTFail("Missing proof") }
                        let awake = ProcessInfo.processInfo.systemUptime
                        if issued != nil { active.enginePulse = awake }
                        let deadlines = SessionProtection.Deadlines(
                            lease: active, awakeNow: awake,
                            continuousNow: ContinuousTime.now(),
                            recoveryDeadline: pulse.uptime + Configuration.recoveryTimeout,
                            policyLimit: pulse.power.deadline)
                        let frame = SessionGuardian.renewalMessage(deadlines, request: issued)
                        do {
                            try channel.fileHandleForWriting.write(contentsOf: frame)
                            if issued != nil { written += 1 }
                            if written == target {
                                try channel.fileHandleForWriting.write(
                                    contentsOf: Data([SessionGuardian.Message.disarm.rawValue]))
                            }
                        } catch { XCTFail("Watchdog pipe failed \(error)") }
                    }
                    client.scheduleInspection = {
                        guard written < target else { return }
                        let anchor = DispatchTime.now()
                        let now = ProcessInfo.processInfo.systemUptime
                        let elapsed = ContinuousTime.now()
                        let late = load == .overlapping && attempts == 0 ? 1.1 : 0
                        if let due = client.nextCheckDelay(now: now), due + late <= 0 {
                            attempts += 1
                            client.checkIn(lease, installed: true)
                        }
                        let refresh = client.reconcilePower(awake: now, continuous: elapsed)
                        let due = client.nextCheckDelay(now: now).map { $0 + (attempts == 0 ? late : 0) }
                        let remaining = client.pulse.map { $0.power.deadline - elapsed }
                        timer.update(
                            active: true, checkAfter: [due, remaining].compactMap { $0 }.min(),
                            refreshAfter: refresh, measuredFrom: anchor)
                    }
                    client.didUpdate = { active, issued in
                        guard active != nil else { return false }
                        write(issued)
                        return true
                    }
                    client.scheduleInspection?()
                    return timer
                }
                defer {
                    ServiceActor.sync {
                        timer.update(active: false, checkAfter: nil)
                        client.scheduleInspection = nil
                        client.quiesce()
                    }
                }
                let id = peer.id
                let worker = DispatchQueue(label: "two-slow-reads", qos: .userInitiated)
                let delay = initial.uptime + Configuration.verificationInterval - ProcessInfo.processInfo.systemUptime
                worker.asyncAfter(deadline: .now() + max(0, delay)) {
                    for _ in 0..<target {
                        let issued = ProcessInfo.processInfo.systemUptime
                        if load != .normal { Thread.sleep(forTimeInterval: 2.1) }
                        peer.emit(id, started: issued)
                    }
                }
                if load != .normal {
                    let delay =
                        initial.power.deadline - Configuration.powerObservationTimeout / 2 - ContinuousTime.now()
                    DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + max(0, delay)) {
                        peer.emit(id, started: nil)
                    }
                }
                var window = SessionProtection.Deadlines(
                    renewBefore: initial.power.deadline,
                    restoreBy: initial.power.deadline + Configuration.sessionStopGrace)
                let receipt = try SessionGuardian.waitForDisarm(
                    from: channel.fileHandleForReading.fileDescriptor, deadlines: &window
                ) { true }
                ServiceActor.sync {
                    let floor = load == .normal ? 2.5 : 1.5
                    XCTAssertEqual(receipt.count, UInt64(target + (load == .normal ? 0 : 1)))
                    XCTAssertEqual(client.diagnostics.count, UInt64(target))
                    XCTAssertGreaterThanOrEqual(receipt.minimum, floor)
                    XCTAssertGreaterThanOrEqual(client.diagnostics.minHeadroom, floor)
                    if load == .overlapping {
                        XCTAssertGreaterThanOrEqual(client.diagnostics.maxTimerDelay, 1.1)
                    }
                    if load == .serial {
                        XCTAssertLessThanOrEqual(receipt.minimum, 1.80001)
                        XCTAssertGreaterThanOrEqual(client.diagnostics.maxRecoveryCheck, 2.1)
                    }
                    print(
                        "Live timer load=\(load) engine=\(client.diagnostics.minHeadroom) watchdog=\(receipt.minimum) delivery=\(receipt.longestDelivery)"
                    )
                }
            }
        }
    }

    func testRevocationWhileLocalProgressIsMissingCannotBeUndone() {
        let peer = HealthPeer()
        withClient(peer) { client in
            let lease = testLease(at: ProcessInfo.processInfo.systemUptime)
            arm(client, lease)
            let stopped = expectation(description: "Immediate veto")
            ServiceActor.sync {
                client.didUpdate = { _, _ in
                    XCTAssertEqual(client.pulse?.revocation?.reason, .conflictingTool)
                    stopped.fulfill()
                    return false
                }
            }
            let now = ProcessInfo.processInfo.systemUptime
            peer.emit(peer.id, started: now)
            peer.emit(peer.id, started: now, stop: .conflictingTool)
            peer.emit(peer.id, started: now)
            wait(for: [stopped], timeout: 2)
            ServiceActor.sync { client.checkIn(lease, installed: true) }
            ServiceActor.sync {
                XCTAssertEqual(client.diagnostics.count, 0)
                XCTAssertNil(client.nextCheckDelay(now: now))
            }
        }
    }

    func testLocalDenialAndDisconnectBothEndPermissionWithoutAPeerReply() {
        for deny in [true, false] {
            let peer = HealthPeer()
            withClient(peer) { client in
                let lease = testLease(at: ProcessInfo.processInfo.systemUptime)
                arm(client, lease)
                let stopped = expectation(description: "Link invalidated")
                ServiceActor.sync {
                    client.didUpdate = { active, _ in
                        XCTAssertNil(active)
                        stopped.fulfill()
                        return false
                    }
                    if deny {
                        client.checkIn(lease, installed: false)
                    } else {
                        peer.disconnect()
                    }
                }
                wait(for: [stopped], timeout: 2)
                ServiceActor.sync {
                    XCTAssertNil(client.pulse)
                    XCTAssertFalse(client.isConnected)
                }
            }
        }
    }

    func testReplacementPeerCannotStartStream() {
        let peer = HealthPeer(instance: "B")
        withClient(peer) { client in
            arm(client, testLease(at: ProcessInfo.processInfo.systemUptime), accepted: false)
            XCTAssertNil(ServiceActor.sync { client.nextCheckDelay(now: 0) })
        }
    }

    func testReadinessStillExpiresAfterTwoSecondsEvenWithAFreshProof() {
        let peer = HealthPeer()
        withClient(peer) { client in
            let expired = expectation(description: "Expired readiness")
            ServiceActor.sync {
                client.checkReadiness { success in
                    XCTAssertFalse(success)
                    expired.fulfill()
                }
                Thread.sleep(forTimeInterval: 2.1)
            }
            wait(for: [expired], timeout: 2)
            ServiceActor.sync {
                XCTAssertNil(client.pulse)
                XCTAssertFalse(client.isConnected)
            }
        }
    }

    func testProgressCannotChangeTheContractOrMoveTheInspectionDeadline() {
        let lease = testLease(at: 100)
        var source = RecoveryRuntime.Publisher(
            id: "current", session: "link", lease: lease, verified: 100, power: .init(deadline: 105))
        for (id, link, engine, client, now) in [
            ("old", "link", 102.0, 101.0, 102.0), ("current", "old", 102, 101, 102),
            ("current", "link", 105, 102, 103), ("current", "link", 102, 103, 103),
            ("current", "link", 102, 101, 106), ("current", "link", 102, .nan, 102),
        ] {
            source.observe(id, session: link, engine: engine, client: client, now: now)
            XCTAssertEqual(source.lease.enginePulse, 100)
        }
        source.observe("current", session: "link", engine: 102, client: 101, now: 103)
        source.observe("current", session: "link", engine: 101, client: 100, now: 104)
        XCTAssertEqual(source.lease.enginePulse, 102)
        XCTAssertEqual(source.lease.clientPulse, 101)
        XCTAssertTrue(lease.authorizes(source.lease))
        XCTAssertEqual(source.due, 100 + Configuration.verificationInterval)
        source.phase = .reading
        XCTAssertEqual(source.due, 106)
    }

    func testEditApprovalKeepsTheSessionStreamAndCannotRenewTheProof() {
        let peer = HealthPeer()
        withClient(peer) { client in
            let lease = testLease(at: ProcessInfo.processInfo.systemUptime)
            arm(client, lease)
            let stream = peer.id
            let complete = expectation(description: "Edit approval")
            ServiceActor.sync {
                var proposed = lease
                proposed.battery = .init(allowsBattery: false)
                let before = client.pulse
                let due = client.nextCheckDelay(now: 0)
                client.arm(
                    RecoveryAdmission(
                        lease: proposed, activationID: nil, deadline: .init(startingAt: ContinuousTime.now()),
                        editing: true)
                ) { result in
                    XCTAssertEqual(try? result.get(), true)
                    XCTAssertEqual(client.pulse?.uptime, before?.uptime)
                    XCTAssertEqual(client.pulse?.power, before?.power)
                    XCTAssertEqual(client.nextCheckDelay(now: 0), due)
                    complete.fulfill()
                }
                XCTAssertEqual(client.nextCheckDelay(now: 0), due)
                client.checkIn(lease, installed: true)
            }
            wait(for: [complete], timeout: 3)
            XCTAssertEqual(stream, peer.id)
            XCTAssertEqual(peer.progressArrived.wait(timeout: .now() + 2), .success)
        }
    }

    func testFrozenAppCannotOutliveLockDeadlineEvenWithHealthyServices() throws {
        try ServiceActor.sync {
            for outcome in ["frozen", "late", "wrongOwner", "ack", "disabled"] {
                var now = 100.0
                let h = try Harness(clock: { now }, continuousClock: { now })
                try h.enable()
                h.power.value.lidClosed = true
                let guardProcess = try XCTUnwrap(h.guardians.created.first)
                let old = try XCTUnwrap(h.engine.requireLock(closedAt: now))
                now = 100.7
                let current = try XCTUnwrap(h.engine.requireLock(closedAt: now))
                try h.engine.confirmLock(old, at: now)
                XCTAssertEqual(current.deadline, 103)
                now = 102
                try h.pulse(now)
                XCTAssertFalse(try h.engine.advanceLiveness(now: now, consoleUID: h.uid))
                XCTAssertEqual(guardProcess.lastGrant?.restoreBy, 103.25)
                XCTAssertEqual(h.engine.nextCheckDelay(now: now, continuousNow: now), 1)
                switch outcome {
                case "wrongOwner": try h.engine.disableLock(for: "app-B", at: now)
                case "disabled": try h.engine.disableLock(for: "app-A", at: now)
                case "ack": try h.engine.confirmLock(current, at: now)
                case "late": try h.engine.confirmLock(current, at: 103)
                default: break
                }
                now = 103
                try h.engine.tick(now: now, consoleUID: h.uid)
                if outcome == "ack" || outcome == "disabled" {
                    XCTAssertNotNil(h.engine.activeLease)
                    XCTAssertEqual(guardProcess.lastGrant?.restoreBy, 107.25)
                } else {
                    XCTAssertNil(h.engine.activeLease)
                    XCTAssertEqual(h.power.mutations, [true, false])
                    XCTAssertEqual(h.store.lastStop()?.reason, .lockUnconfirmed)
                    try h.engine.confirmLock(current, at: now)
                    XCTAssertFalse(guardProcess.isRunning)
                }
            }
        }
    }

    func testCloseBeforeActivationIsProtectedOnStartAndAfterWaitingForPower() throws {
        try ServiceActor.sync {
            for waiting in [true, false] {
                var now = 100.0
                let h = try Harness(clock: { now }, continuousClock: { now })
                h.engine.lockOnClose = { $0 == "app-A" }
                h.power.value.onAC = !waiting
                h.power.value.lidClosed = true
                let generation = try h.enable().sessionGeneration
                if waiting {
                    XCTAssertNil(h.engine.lockChallenge)
                    XCTAssertFalse(h.power.lidOverride)
                    now += 1
                    h.power.value.onAC = true
                    try h.pulse(now)
                    try h.engine.tick(now: now, consoleUID: h.uid)
                }
                let check = try XCTUnwrap(h.engine.lockChallenge)
                XCTAssertEqual(check.generation, generation)
                XCTAssertEqual(check.deadline, now + 3)
                XCTAssertEqual(h.guardians.created.last?.lastGrant?.restoreBy, now + 3.25)
                now += 3
                try h.engine.tick(now: now, consoleUID: h.uid)
                XCTAssertNil(h.engine.activeLease)
                XCTAssertNil(h.engine.lockChallenge)
                XCTAssertEqual(h.store.lastStop()?.reason, .lockUnconfirmed)
                XCTAssertEqual(h.power.mutations, [true, false])
            }
        }
    }

    func testCloseAlreadyExpiredInTheQueueStopsWithoutAnotherGrant() throws {
        try ServiceActor.sync {
            var now = 100.0
            let h = try Harness(clock: { now }, continuousClock: { now })
            try h.enable()
            let watcher = try XCTUnwrap(h.guardians.created.first)
            let before = watcher.renewals
            now += 3
            XCTAssertNil(try h.engine.requireLock(closedAt: 100))
            XCTAssertEqual(h.store.lastStop()?.reason, .lockUnconfirmed)
            XCTAssertEqual(watcher.renewals, before)
            XCTAssertFalse(watcher.isRunning)
        }
    }

    func testObservationRestrictsBothWatchdogDeadlinesAndClearingCannotMintTime() throws {
        try ServiceActor.sync {
            var now = 100.0
            let h = try Harness(clock: { now }, continuousClock: { now + 700 })
            _ = try h.enable()
            let guardTask = try XCTUnwrap(h.guardians.created.first)
            h.power.observationDeadline = 805.0
            now = 103.5
            h.health.pulse?.uptime = 103.3
            h.health.pulse?.power = PowerWindow(deadline: 808.3)
            XCTAssertFalse(try h.engine.advanceLiveness(now: now, consoleUID: h.uid))
            XCTAssertEqual(guardTask.lastGrant?.renewBefore, 805)
            XCTAssertEqual(guardTask.lastGrant?.restoreBy, 805.25)
            XCTAssertEqual(h.engine.nextCheckDelay(now: now, continuousNow: 803.5), 1.5)
            let proof = h.health.pulse?.uptime
            now = 104.9
            h.power.observationDeadline = .infinity
            let event = PowerObservation(
                started: 804, sample: h.power.value, consoleUID: h.uid, control: h.store.observeSwitch())
            _ = try h.engine.observePower(event, now: now, lastStop: nil)
            XCTAssertEqual(h.health.pulse?.uptime, proof)
            XCTAssertEqual(try XCTUnwrap(guardTask.lastGrant?.renewBefore), 808.3, accuracy: 0.00001)
            XCTAssertEqual(h.engine.activeLease?.enginePulse, 103.5)
            let count = guardTask.renewals.count
            _ = try h.engine.observePower(event, now: now, lastStop: nil)
            XCTAssertEqual(guardTask.renewals.count, count)
            h.power.observationDeadline = 805
            now = 105
            XCTAssertTrue(try h.engine.advanceLiveness(now: now, consoleUID: h.uid))
            XCTAssertEqual(guardTask.renewals.count, count)
            XCTAssertNil(h.engine.activeLease)
            XCTAssertEqual(h.power.mutations, [true, false])
        }
    }

    func testQueuedCloseAndBothPreEditHeartbeatsBoundTheGuard() throws {
        try ServiceActor.sync {
            var now = 100.0
            let h = try Harness(clock: { now }, continuousClock: { now + 500 })
            h.engine.lockOnClose = { _ in true }
            _ = try h.enable()
            let guardTask = try XCTUnwrap(h.guardians.created.first)
            now = 102
            h.power.queuedClose = 601
            h.power.observationDeadline = 605
            h.health.pulse?.uptime = now
            XCTAssertFalse(try h.engine.advanceLiveness(now: now, consoleUID: h.uid))
            XCTAssertEqual(guardTask.lastGrant?.renewBefore, 604)
            h.power.queuedClose = nil
            let check = try XCTUnwrap(h.engine.requireLock(closedAt: 601))
            XCTAssertEqual(guardTask.lastGrant?.renewBefore, 604)
            try h.engine.confirmLock(check, at: 602)
            XCTAssertEqual(guardTask.lastGrant?.renewBefore, 605)
            _ = try h.engine.pause(sessionID: nil, now: now)
        }
        let updated = testLease(at: 100)
        for client in [true, false] {
            var previous = updated
            if client { previous.clientPulse = 81 } else { previous.enginePulse = 93 }
            let window = SessionProtection.Deadlines(
                lease: updated, previous: previous, awakeNow: 100, continuousNow: 600, recoveryDeadline: 105)
            XCTAssertEqual(window.renewBefore, 601)
            XCTAssertEqual(window.restoreBy, 601)
            XCTAssertEqual(LeaseRules.nextCheckDelay(for: updated, previous: previous, now: 100, continuousNow: 600), 1)
        }
    }

    func testHardDeadlineNeedsNoFurtherIdentityOrSwitchRead() throws {
        try ServiceActor.sync {
            let h = try Harness()
            _ = try h.enable()
            h.power.onControlRead = { XCTFail("A deadline cannot wait for a system call") }
            XCTAssertNil(h.engine.deadlineStop(now: 105.0.nextDown, continuousNow: 105.0.nextDown))
            XCTAssertEqual(h.engine.deadlineStop(now: 105, continuousNow: 105), .recoveryLost)
            h.power.observationDeadline = 604
            // A long sleep exhausted the original peer window at 105, before the local event.
            XCTAssertEqual(h.engine.deadlineStop(now: 104, continuousNow: 604), .recoveryLost)
            // With both continuous deadlines in the same awake interval, the local veto wins.
            h.health.pulse?.power = PowerWindow(deadline: 605)
            XCTAssertEqual(h.engine.deadlineStop(now: 104, continuousNow: 604), .systemStateUnknown)
            h.power.onControlRead = nil
            _ = try h.engine.pause(sessionID: nil, now: 105)
        }
    }

    func testRemoteObservationAndInspectionHaveIndependentDeadlines() throws {
        var source = RecoveryRuntime.Publisher(
            id: "A", session: "owner", lease: testLease(at: 100), verified: 100, power: .init(deadline: 505))
        // Only Recovery saw this event. Its original grant already expires
        // before 500.1 + 5, even if it freezes without sending another byte.
        let pending = 505.1
        XCTAssertLessThan(source.power.deadline, pending)
        source.verified = 102
        let first = try XCTUnwrap(source.publication(awake: 102, continuous: 502, powerDeadline: pending))
        XCTAssertEqual(first.verified, 102)
        XCTAssertEqual(first.power, .init(deadline: pending, pending: true))
        source.verified = 104
        let second = try XCTUnwrap(source.publication(awake: 104, continuous: 504, powerDeadline: pending))
        XCTAssertEqual(second.verified, 104)
        XCTAssertEqual(second.power.deadline, pending)
        XCTAssertEqual(source.expires, 110)
        XCTAssertNil(source.powerCheck(awake: 104, continuous: 504, pending: pending))
        var late = source
        XCTAssertNil(late.publication(awake: 105.1, continuous: pending, powerDeadline: .infinity))
        let clear = try XCTUnwrap(source.publication(awake: 105, continuous: 505, powerDeadline: .infinity))
        XCTAssertNil(clear.verified)
        XCTAssertEqual(clear.power, .init(deadline: 510))
        XCTAssertEqual(source.expires, 110)
        XCTAssertNil(source.publication(awake: 105, continuous: 505, powerDeadline: .infinity))
    }

    func testSteadyHourPublishesOnlyTheScheduledChecks() throws {
        var source = RecoveryRuntime.Publisher(
            id: "A", session: "owner", lease: testLease(at: 0), verified: 0, power: .init(deadline: 5))
        var count = 0
        while source.due <= 3600 {
            let due = source.due
            let completed = due + (count.isMultiple(of: 2) ? 0.49 : 0)
            for now in [due, completed] {
                XCTAssertNil(source.publication(awake: now, continuous: now, powerDeadline: .infinity))
            }
            source.verified = due
            let update = try XCTUnwrap(
                source.publication(awake: completed, continuous: completed, powerDeadline: .infinity))
            XCTAssertEqual(update.verified, due)
            XCTAssertEqual(update.power.deadline, completed + 5)
            count += 1
        }
        XCTAssertEqual(count, 1_800)
    }

    func testPowerOnlyCannotReviveOrAdvanceIdentityWhileBlocked() throws {
        var source = RecoveryRuntime.Publisher(
            id: "A", session: "owner", lease: testLease(at: 100), verified: 100, power: .init(deadline: 805))
        source.phase = .reading
        XCTAssertEqual(source.powerCheck(awake: 102, continuous: 802, pending: .infinity), 0.5)
        XCTAssertNil(source.publication(awake: 102.5, continuous: 802.5.nextDown, powerDeadline: .infinity))
        let update = try XCTUnwrap(source.publication(awake: 102.5, continuous: 802.5, powerDeadline: .infinity))
        XCTAssertNil(update.verified)
        XCTAssertEqual(update.power.deadline, 807.5)
        XCTAssertEqual(source.expires, 106)
        XCTAssertNil(source.powerCheck(awake: 103, continuous: 803, pending: .infinity))
        source.verified = 104
        XCTAssertNil(source.publication(awake: 106, continuous: 806, powerDeadline: .infinity))
    }

    func testNoGrantOutlivesAnUnforwardedEventOrAnUnconfirmedLock() throws {
        try ServiceActor.sync {
            for remote in [false, true] {
                for offset in [0.001, 1.0, 2.001, 2.999] {
                    var now = 100.0
                    let h = try Harness(clock: { now }, continuousClock: { now + 700 })
                    _ = try h.enable()
                    let guardTask = try XCTUnwrap(h.guardians.created.first)
                    let event = 800 + offset
                    let limit = event + Configuration.powerObservationTimeout
                    XCTAssertLessThan(try XCTUnwrap(guardTask.lastGrant).renewBefore, limit)
                    if !remote { h.power.observationDeadline = limit }
                    for tick in [102.0, 104.0] {
                        now = tick
                        h.health.pulse?.uptime = tick
                        h.health.pulse?.power = PowerWindow(deadline: min(tick + 705, remote ? limit : .infinity))
                        XCTAssertFalse(try h.engine.advanceLiveness(now: now, consoleUID: h.uid))
                        XCTAssertLessThanOrEqual(try XCTUnwrap(guardTask.lastGrant).renewBefore, limit)
                    }
                    XCTAssertEqual(guardTask.lastGrant?.renewBefore, limit)
                    let heartbeat = h.engine.activeLease?.enginePulse
                    let check = try XCTUnwrap(h.engine.requireLock(closedAt: 804))
                    h.health.pulse?.power = PowerWindow(deadline: 809)
                    try h.engine.refreshPowerLimit()
                    XCTAssertEqual(guardTask.lastGrant?.renewBefore, min(807, remote ? 809 : limit))
                    XCTAssertEqual(h.engine.activeLease?.enginePulse, heartbeat)
                    XCTAssertEqual(check.deadline, 807)
                    _ = try h.engine.pause(sessionID: nil, now: now)
                }
            }
        }
    }

    /// Two necessary parallel reads per inspection, three consecutive inspections.
    /// Ticks in sixtieths of a second keep the historical 5/3 period exact.
    /// The event loops and transport remain responsive in this particular grid.
    func testThreeCyclesOfReadPressureAgainstFiveSecondReference() {
        let durations = [0, 15, 60, 102, 126, 156, 180, 210]
        let lease = testLease(at: 0)
        var oldOnly = 0
        var newOnly = 0
        var both = 0
        for index in 0..<262_144 {
            var code = index
            var oldStart = 0
            var oldEnd = 0
            var oldLive = true
            var newEnd = 0.0
            var peer = RecoveryRuntime.Publisher(
                id: "arm", session: "owner", lease: lease, verified: 0, power: .init(deadline: 5))
            var newLive = true
            for _ in 0..<3 {
                let delay = max(durations[code & 7], durations[(code >> 3) & 7])
                code >>= 6
                let oldDue = oldStart + 300
                oldStart = max(oldEnd, (oldStart / 100 + 1) * 100)
                oldEnd = oldStart + delay
                oldLive = oldLive && oldEnd < oldDue
                if !newLive { continue }
                let issued = max(newEnd, peer.due)
                let delivered = issued + Double(delay) / 60
                if let refresh = peer.powerCheck(awake: newEnd, continuous: newEnd, pending: .infinity) {
                    let check = newEnd + max(0, refresh)
                    if check < delivered {
                        _ = peer.publication(awake: check, continuous: check, powerDeadline: .infinity)
                    }
                }
                peer.verified = issued
                newLive =
                    peer.publication(awake: delivered, continuous: delivered, powerDeadline: .infinity)?.verified
                    == issued
                newEnd = delivered
            }
            if oldLive && newLive { both += 1 }
            if oldLive && !newLive { oldOnly += 1 }
            if !oldLive && newLive { newOnly += 1 }
        }
        print("Three-round comparison cases=262144 both=\(both) lost=\(oldOnly) gained=\(newOnly)")
        XCTAssertEqual(both + oldOnly, 64_738)
        XCTAssertEqual(oldOnly, 0)
        XCTAssertGreaterThan(newOnly, 0)
    }

    func testDeadlinesDoNotDriftAndMissedTicksDoNotBuildBacklog() {
        for interval in [5.0 / 3, Configuration.verificationInterval] {
            for origin in [0, 123.456, 1_234_567.89] {
                let schedule = VerificationSchedule(armedAt: origin, interval: interval)
                for index in 1...30_000 {
                    let tick = origin + Double(index) * interval
                    let next = origin + Double(index + 1) * interval
                    XCTAssertEqual(schedule.next(after: tick.nextDown), tick)
                    XCTAssertEqual(schedule.next(after: tick), next)
                    XCTAssertEqual(schedule.next(after: tick + 0.39), next)
                }
            }
        }
    }

    /// Delay the local worker independently of Engine's timer. The first
    /// 15,625 cases also replay the prior six-dimensional grid exactly.
    func testIndependentWakeAndEarlyProgressDominateTheRequestDrivenBaseline() {
        let limit = 5.0
        func grant(_ time: Double) -> SessionProtection.Deadlines {
            .init(renewBefore: time + limit, restoreBy: time + limit + Configuration.sessionStopGrace)
        }
        let lease = testLease(at: 0)
        var reference = Set<Int>()
        for interval in [2.0, 5.0 / 3] {
            var lost = 0
            var coupledLosses = 0
            var liveCases = Set<Int>()
            var withoutProgress = 0
            var rescued = 0
            for index in 0..<78_125 {
                var code = index
                func delay() -> Double {
                    defer { code /= 5 }
                    return [0.0, 0.25, 1, 2, 3][code % 5]
                }
                let engine = delay()
                let local = delay()
                let link = delay()
                let timer = delay()
                let remote = delay()
                let queue = delay()
                let dispatch = delay()
                let localEnd = engine + dispatch + local
                let baseline = 2 + max(localEnd, engine + link + remote) + queue < limit
                let independent = interval + max(localEnd, timer + remote) + queue < limit
                if dispatch == 0 && baseline && !independent { withoutProgress += 1 }
                let coupled = interval + max(localEnd, min(timer, engine + dispatch + link) + remote) + queue < limit
                if baseline && !coupled { coupledLosses += 1 }
                var peer = RecoveryRuntime.Publisher(
                    id: "active", session: "owner", lease: lease, verified: 0, interval: interval,
                    power: .init(deadline: 5))
                let start = interval + engine
                let progress = start + link
                peer.observe("active", session: "owner", engine: start, client: 0, now: progress)
                let wake = peer.lease.enginePulse == start && peer.due <= progress ? progress : .infinity
                let check = min(peer.due + timer, wake)
                let end = max(start + dispatch + local, check + remote)
                var proof = SafetyEvidence(armedAt: 0, interval: interval, lifetime: limit)
                _ = proof.record(.engine, started: start, now: start + dispatch + local)
                _ = proof.record(.recovery, started: check, now: end)
                let live = proof.confirmed > 0 && grant(0).accepting(grant(proof.confirmed), at: end + queue) != nil
                if baseline && !live { lost += 1 }
                if !baseline && live { rescued += 1 }
                if live { liveCases.insert(index) }
            }
            if interval == 2 { reference = liveCases }
            XCTAssertFalse(reference.isEmpty)
            XCTAssertTrue(reference.isSubset(of: liveCases))
            XCTAssertEqual(coupledLosses, interval == 2 ? 338 : 99)
            XCTAssertEqual(withoutProgress, interval == 2 ? 568 : 269)
            XCTAssertEqual(lost, 0)
            XCTAssertGreaterThan(rescued, 0)
            print(
                "Wake grid interval=\(interval) cases=78125 coupledLost=\(coupledLosses) withoutProgressLost=\(withoutProgress) lost=\(lost) gained=\(rescued) accepted=\(liveCases.count)"
            )
        }
    }

    func testPhaseSkewDoesNotDoubleWatchdogTraffic() {
        for interval in [5.0 / 3, Configuration.verificationInterval] {
            for first in SafetyEvidence.Source.allCases {
                let second: SafetyEvidence.Source = first == .engine ? .recovery : .engine
                var proof = SafetyEvidence(armedAt: 0, interval: interval)
                var updates = 0
                for tick in 1...360 {
                    let start = Double(tick) * interval
                    for (source, skew) in [(first, 0), (second, 0.005)] {
                        let old = proof.confirmed
                        XCTAssertTrue(proof.record(source, started: start + skew, now: start + skew + 0.01))
                        if proof.confirmed > old { updates += 1 }
                        XCTAssertLessThanOrEqual(proof.confirmed, min(proof.engine, proof.recovery))
                        XCTAssertLessThan(
                            min(proof.engine, proof.recovery) - proof.confirmed, Configuration.schedulingResolution)
                    }
                }
                XCTAssertEqual(updates, 360)
            }
        }
    }

    func testConsecutiveLostObservationsNeverMoveTheOldDeadline() {
        for source in SafetyEvidence.Source.allCases {
            let other: SafetyEvidence.Source = source == .engine ? .recovery : .engine
            for losses in 0...2 {
                var state = SafetyEvidence(armedAt: 0)
                for round in 1...3 {
                    let started = Double(round) * Configuration.verificationInterval
                    _ = state.record(source, started: started, now: started + 0.1)
                    if round > losses {
                        _ = state.record(other, started: started, now: started + 0.2)
                    }
                }
                if losses == 2 {
                    XCTAssertEqual(state.expiresAt, 6)
                    XCTAssertFalse(state.record(other, started: 4, now: 6.01))
                } else {
                    XCTAssertGreaterThan(state.confirmed, 4)
                }
            }
        }
    }

    // The same channel cannot run two reads concurrently. Its first
    // inspection remains anchored at dispatch while the second one runs.
    func testSerialReadsSpendTheOldBudgetAtBothCadences() {
        for (lifetime, interval) in [(5.0, 5.0 / 3), (6.0, 2.0)] {
            let start = 100 + interval
            let deadline = start + lifetime
            for duration in [2.1, 2.4995, 2.5, 2.5005, 2.9995, 3, 3.0005] {
                let second = start + duration
                let completed = start + 2 * duration
                var proof = SafetyEvidence(armedAt: 100, interval: interval, lifetime: lifetime)
                XCTAssertTrue(proof.record(.engine, started: start, now: start))
                XCTAssertTrue(proof.record(.recovery, started: start, now: second))
                XCTAssertEqual(proof.expiresAt, deadline)
                XCTAssertTrue(proof.record(.engine, started: second, now: second))
                XCTAssertEqual(proof.record(.recovery, started: second, now: completed), duration * 2 < lifetime)
                let previous = SessionProtection.Deadlines(renewBefore: deadline, restoreBy: deadline + 0.25)
                let next = SessionProtection.Deadlines(
                    renewBefore: second + lifetime, restoreBy: second + lifetime + 0.25)
                XCTAssertEqual(previous.accepting(next, at: completed) != nil, duration * 2 < lifetime)
                XCTAssertNil(previous.accepting(next, at: deadline))
                if duration == 2.1 { XCTAssertEqual(deadline - completed, lifetime - 4.2, accuracy: 1e-9) }
            }
        }
    }

    func testBothOrdersRespectIndependentHardCutoffs() {
        for cutoff in [105.0, 106.0] {
            let pulse = RecoveryPulse(
                bootID: "boot-A", uptime: 100, desktopAllowsControl: true, instanceID: "A", powerDeadline: cutoff)
            let old = SessionProtection.Deadlines(renewBefore: cutoff, restoreBy: cutoff + 0.25)
            let next = SessionProtection.Deadlines(renewBefore: 107, restoreBy: 107.25)
            for first in SafetyEvidence.Source.allCases {
                for send in 200...610 {
                    for arrival in send...630 {
                        let received = 100 + Double(arrival) / 100
                        var state = SafetyEvidence(armedAt: 100)
                        XCTAssertTrue(state.record(first, started: 102, now: 102))
                        XCTAssertEqual(state.confirmed, 100)
                        let other: SafetyEvidence.Source = first == .engine ? .recovery : .engine
                        let accepted = state.record(other, started: 100 + Double(send) / 100, now: received)
                        XCTAssertEqual(accepted, received < 106)
                        XCTAssertEqual(old.accepting(next, at: received) != nil, received < cutoff)
                        XCTAssertEqual(
                            LeaseRules.recoveryAlive(pulse, bootID: "boot-A", now: received, continuousNow: received),
                            received < cutoff)
                    }
                }
            }
        }
    }

    func testNoProgressFromReplaysFutureReadingsOrOnlyOneSide() {
        for source in SafetyEvidence.Source.allCases {
            var state = SafetyEvidence(armedAt: 100)
            for offset in 1...599 {
                let now = 100 + Double(offset) / 100
                XCTAssertTrue(state.record(source, started: now, now: now))
                for invalid in [now, now.nextUp, 99, 100, .infinity, .nan] {
                    XCTAssertFalse(state.record(source, started: invalid, now: now))
                }
                XCTAssertEqual(state.expiresAt, 106)
            }
            XCTAssertFalse(state.record(.engine, started: 106, now: 106))
            XCTAssertFalse(state.record(.recovery, started: 106, now: 106.01))
            XCTAssertFalse(state.record(.engine, started: 103, now: .nan))
        }
    }

    /// Discrete-event simulation. Exercise the real grant, independent
    /// Recovery contract, owner heartbeat, journal and guardian decisions.
    /// Delays represent CPU scheduling, page faults and storage stalls. No
    /// claim about actual hardware speed or physical sleep follows from them.
    func testTwelveVirtualHoursOfMixedPressureAcrossIndependentClocks() throws {
        try simulateMixedLoad(serialStalls: false)
    }

    func testTwelveVirtualHoursIncludingSerialStallsInsideAnOSRead() throws {
        try simulateMixedLoad(serialStalls: true)
    }

    func testSameTwelveHourPressureTraceAtBothVerificationIntervals() throws {
        for serial in [false, true] {
            let baseline = try simulateMixedLoad(serialStalls: serial, cadence: 5.0 / 3, lifetime: 5)
            let control = try simulateMixedLoad(serialStalls: serial, cadence: 2, lifetime: 5)
            let candidate = try simulateMixedLoad(serialStalls: serial, cadence: Configuration.verificationInterval)
            XCTAssertEqual(baseline, serial ? 0.86333333333 : 1.37333333333, accuracy: 0.00001)
            XCTAssertEqual(control, serial ? 0.53 : 1.04, accuracy: 0.00001)
            XCTAssertGreaterThan(candidate, baseline)
            XCTAssertGreaterThanOrEqual(candidate, 1.5)
        }
    }

    // Parallel lanes overlap filesystem and console delays. Also replay
    // the original harsher trace with both stalls inside a single call.
    @discardableResult
    private func simulateMixedLoad(
        serialStalls: Bool, cadence: TimeInterval? = nil, lifetime: TimeInterval = Configuration.recoveryTimeout
    ) throws -> Double {
        struct Completion {
            let source: SafetyEvidence.Source
            let began: Double
            let delivered: Double
            var publishing = false
            var checkPower = false
            var sent: Double?
        }
        var events: [Completion] = []
        let start = 100.0
        let finish = start + 12 * 3600
        let interval = cadence ?? Configuration.verificationInterval
        let schedule = VerificationSchedule(armedAt: start, interval: interval)
        var low = lifetime
        let legacy = lifetime == 5
        for source in SafetyEvidence.Source.allCases {
            var issued = start
            var available = start
            var cycle = 0
            while issued < finish {
                cycle += 1
                // Preserve the old independent trace verbatim. For the A/B
                // replay, inject identical wall-time bursts, not one per N polls.
                let previous = available
                let due = cadence == nil ? issued + interval : schedule.next(after: issued)
                let slot = cadence == nil ? cycle : Int((due - start) / 2)
                let burst = slot % 41 < 4
                let cpu = burst ? 0.39 : Double((slot * 19) % 11) / 1000
                let paging = burst ? (source == .engine ? 1.17 : 1.33) : Double((slot * 7) % 31) / 1000
                let storage = burst ? 0.51 : 0.018
                if cadence != nil && available >= due {
                    issued = available
                } else {
                    issued = max(available, due) + cpu
                }
                available = issued + (serialStalls ? paging + storage : max(paging, storage))
                let queue = source == .engine ? 0.01 : (burst ? 0.24 : 0.04)
                if source == .recovery {
                    // The same CPU and transport delays apply to a power-only
                    // publication. No event after a faster read supersedes it.
                    let refresh = previous + Configuration.powerObservationTimeout / 2 + cpu
                    if !legacy && refresh < available {
                        events.append(
                            Completion(
                                source: source, began: refresh, delivered: refresh, publishing: true, checkPower: true))
                        events.append(
                            Completion(
                                source: source, began: refresh, delivered: refresh + queue, checkPower: true,
                                sent: refresh))
                    }
                    events.append(Completion(source: source, began: issued, delivered: available, publishing: true))
                }
                events.append(Completion(source: source, began: issued, delivered: available + queue, sent: available))
                if cadence != nil && source == .engine { available += queue }
            }
        }
        events.sort { $0.delivered < $1.delivered }
        try ServiceActor.sync {
            var now = start
            let h = try Harness(clock: { now }, continuousClock: { now }, stopWriter: { _ in XCTFail() })
            let session = try h.enable()
            let writes = h.store.ownershipWriteCount
            let guardian = try XCTUnwrap(h.guardians.created.first)
            var proof = SafetyEvidence(armedAt: start, interval: interval, lifetime: lifetime)
            var peer = RecoveryRuntime.Publisher(
                id: "grant", session: "owner", lease: try XCTUnwrap(h.recovery.activeLease), verified: start,
                interval: interval, power: .init(deadline: start + 5))
            var nextHeartbeat = now + Configuration.heartbeatInterval
            var applied = 0
            var changes = 0
            var stale = 0
            var checkpoints = 0
            var extensions = 0
            var sentPower = Set<TimeInterval>()
            var latest = start
            for event in events {
                now = event.delivered
                let prior = try XCTUnwrap(guardian.lastGrant)
                let remaining = prior.renewBefore - now
                let first = guardian.renewals.count
                // One turn can both shorten the deadline for a lock and release it.
                // Walk the grants in order, including those without a new proof.
                defer {
                    var previous = prior
                    for grant in guardian.renewals.dropFirst(first) {
                        XCTAssertNotNil(previous.accepting(grant, at: now))
                        if grant.renewBefore > previous.renewBefore {
                            low = min(low, previous.renewBefore - now)
                            extensions += 1
                        }
                        previous = grant
                    }
                }
                guard remaining > 0, now < proof.expiresAt else { return XCTFail("Expired at \(now)") }
                if event.checkPower {
                    if event.publishing {
                        if let update = peer.publication(awake: now, continuous: now, powerDeadline: .infinity) {
                            XCTAssertNil(update.verified)
                            XCTAssertEqual(update.power.deadline, now + 5)
                            sentPower.insert(now)
                        }
                    } else if sentPower.remove(event.began) != nil, event.began > latest {
                        latest = event.began
                        let due = LeaseRules.powerRefreshDelay(
                            through: try XCTUnwrap(h.health.pulse?.power.deadline), candidate: latest + 5, now: now,
                            proofRemaining: proof.expiresAt - now)
                        if (due ?? .infinity) <= 0 {
                            h.health.pulse?.power = PowerWindow(deadline: latest + 5)
                            try h.engine.refreshPowerLimit()
                            XCTAssertLessThanOrEqual(try XCTUnwrap(guardian.lastGrant).renewBefore, proof.expiresAt)
                            checkpoints += 1
                        }
                    }
                    continue
                }
                if now >= nextHeartbeat {
                    let read = try XCTUnwrap(h.engine.beginActiveRead(now: now))
                    let snapshot = try h.engine.finishActiveRead(
                        read, heartbeatFrom: "app-A", consoleUID: h.uid, sample: h.power.value,
                        lastStop: nil, now: now)
                    XCTAssertEqual(snapshot?.sessionGeneration, session.sessionGeneration)
                    nextHeartbeat = now + Configuration.heartbeatInterval
                }
                let hour = Int((now - start) / 3600)
                let closed = (now - start).truncatingRemainder(dividingBy: 3600) < 3540
                if h.power.value.lidClosed != closed {
                    h.power.value.lidClosed = closed
                    if closed {
                        let check = try XCTUnwrap(h.engine.requireLock(closedAt: now))
                        try h.engine.confirmLock(check, at: now)
                        changes += 1
                    }
                }
                h.power.value.thermal = hour.isMultiple(of: 2) ? .nominal : .fair
                let old = proof.confirmed
                if event.source == .engine {
                    let active = try XCTUnwrap(h.engine.renewableLease)
                    peer.observe(
                        "grant", session: "owner", engine: event.began,
                        client: min(event.began, active.clientPulse), now: now)
                } else if event.publishing {
                    guard now < peer.expires, now < peer.power.deadline else {
                        return XCTFail("Independent check expired")
                    }
                    try h.recovery.receiveHeartbeat(peer.lease, now: now, consoleUID: h.uid)
                    peer.verified = event.began
                    XCTAssertEqual(
                        peer.publication(awake: now, continuous: now, powerDeadline: .infinity)?.verified, event.began)
                    continue
                }
                if event.source == .recovery {
                    let sent = try XCTUnwrap(event.sent)
                    if sent <= latest {
                        stale += 1
                        continue
                    }
                    latest = sent
                }
                // A fast completion can overtake a queued delivery. Compare
                // against each source's own high-water mark, not elapsed time.
                let previous = event.source == .engine ? proof.engine : proof.recovery
                let accepted = proof.record(event.source, started: event.began, now: now)
                if event.began <= previous {
                    guard !accepted, proof.confirmed == old else { return XCTFail("Stale evidence advanced") }
                    stale += 1
                    continue
                }
                guard accepted else { return XCTFail("Rejected fresh evidence \(event) at \(now)") }
                if proof.confirmed > old {
                    h.health.pulse?.uptime = proof.confirmed
                    // Replay the original cutoff exactly. The candidate can
                    // use only a notification window actually sent by Recovery.
                    h.health.pulse?.power = PowerWindow(deadline: (legacy ? proof.confirmed : latest) + 5)
                    guard try !h.engine.advanceLiveness(now: now, consoleUID: h.uid) else {
                        return XCTFail("Lost session")
                    }
                    applied += 1
                }
            }
            XCTAssertGreaterThanOrEqual(now, finish)
            XCTAssertGreaterThan(applied, 20_000)
            if serialStalls && cadence == nil { XCTAssertGreaterThan(stale, 0) }
            XCTAssertTrue(sentPower.isEmpty)
            if !legacy {
                XCTAssertGreaterThan(checkpoints, 0)
                XCTAssertGreaterThan(extensions, applied)
                XCTAssertGreaterThanOrEqual(low, 1.5)
                if cadence != nil {
                    // Same stalls as the previous 6 s / 2 s implementation. Its
                    // 527 checkpoints had a minimum margin of only 1.370 s.
                    XCTAssertLessThanOrEqual(checkpoints, 527)
                    XCTAssertGreaterThanOrEqual(low, serialStalls ? 1.52 : 1.86)
                }
            }
            XCTAssertGreaterThanOrEqual(changes, 12)
            XCTAssertEqual(h.engine.activeLease?.generation, session.sessionGeneration)
            XCTAssertEqual(h.recovery.activeLease?.generation, session.sessionGeneration)
            XCTAssertEqual(h.store.ownershipWriteCount, writes)
            XCTAssertEqual(h.guardians.created.count, 1)
            XCTAssertTrue(guardian.isRunning)
            XCTAssertEqual(h.power.mutations, [true])
            print(
                "Virtual mixed load extensions=\(extensions) lifetime=\(lifetime) checkpoints=\(checkpoints) cadence=\(cadence.map { String($0) } ?? "prior") serial=\(serialStalls) seconds=\(now - start) events=\(events.count) stale=\(stale) advances=\(applied) closes=\(changes) minMargin=\(low)"
            )
            _ = try h.engine.pause(sessionID: "app-A", now: now)
            XCTAssertEqual(h.power.mutations, [true, false])
            XCTAssertNil(try h.owned())
        }
        return low
    }

    func testClosedLidSurvivesSustainedJitterWithoutReapplyingTheSwitch() throws {
        try ServiceActor.sync {
            var now = 100.0
            let h = try Harness(clock: { now }, continuousClock: { now }, stopWriter: { _ in XCTFail() })
            h.power.value = PowerSample(onAC: true, batteryPercent: 80, lidClosed: true, thermal: .fair)
            let session = try h.enable()
            let writes = h.store.ownershipWriteCount
            let guardian = try XCTUnwrap(h.guardians.created.first)
            // Alternate long replies, delayed sends and fast catch-up. Two
            // consecutive replies must always fit inside the old proof.
            let jitter = [(2.0, 2.6), (2.0, 0.3), (3.6, 1.3), (2.0, 0.05)]
            for index in 0..<2_000 {
                let (delay, latency) = jitter[index % jitter.count]
                let previous = try XCTUnwrap(h.health.pulse?.uptime)
                now = max(now, previous + delay)
                if index.isMultiple(of: 2) {
                    _ = try h.engine.heartbeat(sessionID: "app-A", now: now, consoleUID: h.uid)
                }
                XCTAssertFalse(try h.engine.advanceLiveness(now: now, consoleUID: h.uid))
                let lease = try XCTUnwrap(h.engine.renewableLease)
                let expires = previous + Configuration.recoveryTimeout
                let sent = now
                now += latency
                XCTAssertEqual(try XCTUnwrap(guardian.lastGrant?.restoreBy), previous + 5.25, accuracy: 0.00001)
                try h.recovery.receiveHeartbeat(lease, now: now, consoleUID: h.uid) {
                    now < expires
                }
                h.health.pulse = RecoveryPulse(
                    bootID: "boot-A", uptime: sent, desktopAllowsControl: true, instanceID: h.recovery.instanceID,
                    powerDeadline: sent + 5)
                XCTAssertFalse(try h.engine.advanceLiveness(now: now, consoleUID: h.uid))
            }
            XCTAssertGreaterThan(now - 100, 3_600)
            XCTAssertEqual(h.engine.activeLease?.generation, session.sessionGeneration)
            XCTAssertEqual(h.recovery.activeLease?.generation, session.sessionGeneration)
            XCTAssertEqual(h.store.ownershipWriteCount, writes)
            XCTAssertEqual(h.guardians.created.count, 1)
            XCTAssertEqual(h.power.mutations, [true])
            XCTAssertEqual(h.power.sleepRequests, 0)
            XCTAssertTrue(guardian.isRunning)
        }
    }

    func testStalledCommitAndLateReplyCannotReviveExpiredProof() throws {
        try ServiceActor.sync {
            var now = 100.0
            let h = try Harness(clock: { now }, continuousClock: { now })
            h.power.value.lidClosed = true
            try h.enable()
            let previous = h.recovery.activeLease
            now = 103.6
            try h.engine.advanceLiveness(now: now, consoleUID: h.uid)
            let lease = try XCTUnwrap(h.engine.renewableLease)
            let original = try XCTUnwrap(h.health.pulse)
            XCTAssertThrowsError(
                try h.recovery.receiveHeartbeat(lease, now: now, consoleUID: h.uid) {
                    now = 105.1
                    return LeaseRules.recoveryAlive(original, bootID: "boot-A", now: now, continuousNow: now)
                })
            XCTAssertEqual(previous, h.recovery.activeLease)
            XCTAssertTrue(try h.engine.advanceLiveness(now: now, consoleUID: h.uid))
            XCTAssertEqual(h.store.lastStop()?.reason, .recoveryLost)
            XCTAssertNil(h.engine.activeLease)
            XCTAssertThrowsError(try h.recovery.receiveHeartbeat(lease, now: now, consoleUID: h.uid))
            XCTAssertEqual(h.power.mutations, [true, false])
            XCTAssertEqual(h.power.sleepRequests, 1)
        }
    }

    func testSafetyEventsPreemptAnOutstandingRenewalAndLateSuccess() throws {
        try ServiceActor.sync {
            let events: [(StopReason, @ServiceActor (Harness) -> Void)] = [
                (.thermal, { $0.power.value.thermal = .serious }),
                (.thermal, { $0.power.value.thermal = .critical }),
                (
                    .lowBattery,
                    {
                        $0.power.value.onAC = false
                        $0.power.value.batteryPercent = Configuration.batteryCutoff
                    }
                ),
                (
                    .powerUnavailable,
                    {
                        $0.power.value.onAC = false
                        $0.power.value.batteryPercent = nil
                    }
                ),
                (.systemStateUnknown, { $0.power.value.lidClosed = nil }),
                (.conflictingTool, { $0.health.pulse?.desktopAllowsControl = false }),
                (.recoveryLost, { $0.health.connected = false }),
                (.systemSleep, { $0.power.permitsControl = { _ in false } }),
            ]
            for (reason, event) in events {
                var now = 100.0
                let h = try Harness(clock: { now }, continuousClock: { now })
                h.power.value.lidClosed = true
                try h.enable(.timed)
                now = 102
                try h.engine.advanceLiveness(now: now, consoleUID: h.uid)
                let lease = try XCTUnwrap(h.engine.renewableLease)
                let previous = try XCTUnwrap(h.health.pulse)
                now = 104.2
                event(h)
                XCTAssertTrue(try h.engine.advanceLiveness(now: now, consoleUID: h.uid))
                XCTAssertEqual(h.store.lastStop()?.reason, reason)
                XCTAssertNil(h.engine.activeLease)
                XCTAssertNil(try h.owned())
                now = 104.6
                h.health.connected = true
                h.health.pulse = RecoveryPulse(
                    bootID: previous.bootID, uptime: 102, desktopAllowsControl: true, instanceID: previous.instanceID,
                    powerDeadline: 107)
                try h.engine.advanceLiveness(now: now, consoleUID: h.uid)
                XCTAssertThrowsError(try h.recovery.receiveHeartbeat(lease, now: now, consoleUID: h.uid))
                XCTAssertNil(h.engine.activeLease)
                XCTAssertEqual(h.power.mutations, [true, false])
                XCTAssertFalse(try XCTUnwrap(h.guardians.created.first).isRunning)
            }
        }
    }

    func testWatchdogReturnDoesNotHideTheWritersLossOfRecovery() throws {
        try ServiceActor.sync {
            for sameGeneration in [true, false] {
                let h = try Harness()
                try h.enable()
                let duty = try XCTUnwrap(h.store.switchDuty())
                let guardian = try RootStore(directory: h.folder, owner: getuid())
                let edit = UUID()
                try h.store.withLock { try h.store.commitEdit(edit) }
                h.store.noteRecoveryLoss(sameGeneration ? duty.generation : UUID().uuidString)
                XCTAssertTrue(h.recoveryStore.committedEdit(edit))
                XCTAssertFalse(h.recoveryStore.switchReturned(for: duty))
                XCTAssertFalse(h.recoveryStore.powerSettled(for: duty))
                XCTAssertNil(h.recoveryStore.lastStop())
                h.power.onControlRead = {
                    h.power.onControlRead = nil
                    do {
                        try SleepRestoration(store: guardian, power: h.power, bootID: "boot-A").restorePower(for: duty)
                    } catch { XCTFail("Watchdog restoration failed: \(error)") }
                }
                try h.recovery.sweep(now: 101, consoleUID: h.uid)
                XCTAssertEqual(h.store.lastStop()?.reason, sameGeneration ? .recoveryLost : .externalSetting)
                XCTAssertEqual(h.recovery.revocation?.reason, .externalSetting)
                XCTAssertEqual(h.power.mutations, [true, false])
                XCTAssertNil(try h.owned())
            }
        }
    }

    func testRestartRecordsTheInitiatingLossAcrossProcessesWithoutOverwritingSafetyStops() throws {
        try ServiceActor.sync {
            let h = try Harness()
            for origin in ["engine", "recovery"] {
                for reason in StopReason.allCases {
                    for sameSession in [true, false] {
                        let id = UUID().uuidString
                        h.store.noteRecoveryLoss(sameSession ? id : UUID().uuidString)
                        let stop = SessionStop(generation: id, reason: reason, origin: origin, power: h.power.value)
                        try h.recoveryStore.withLock { h.recoveryStore.recordStop(stop) }
                        let recorded = try XCTUnwrap(h.store.lastStop())
                        let consequence = [StopReason.engineLost, .waiting, .externalSetting].contains(reason)
                        XCTAssertEqual(recorded.reason, sameSession && consequence ? .recoveryLost : reason)
                        XCTAssertEqual(recorded.origin, origin)
                        XCTAssertEqual(recorded.generation, id)
                    }
                }
            }
        }
    }

    func testWatchdogTakeoverExplainsOnlySecondarySymptomsForItsOwnGeneration() throws {
        try ServiceActor.sync {
            let h = try Harness()
            for reason in StopReason.allCases {
                for matched in [false, true] {
                    for writerReportedLoss in [false, true] {
                        let id = UUID().uuidString
                        if writerReportedLoss { h.store.noteRecoveryLoss(id) }
                        h.store.noteWatchdogTakeover(matched ? id : UUID().uuidString)
                        let stop = SessionStop(generation: id, reason: reason, origin: "recovery", power: h.power.value)
                        try h.recoveryStore.withLock { h.recoveryStore.recordStop(stop) }
                        let recorded = try XCTUnwrap(h.store.lastStop())
                        let symptom = [StopReason.engineLost, .externalSetting, .waiting].contains(reason)
                        let cause: StopReason = writerReportedLoss ? .recoveryLost : matched ? .engineLost : reason
                        let expected = symptom ? cause : reason
                        XCTAssertEqual(recorded.reason, expected)
                        XCTAssertEqual(recorded.observedReason, expected == reason ? nil : reason)
                        XCTAssertEqual(recorded.origin, "recovery")
                    }
                }
            }
        }
    }

    func testEarlierTimerAndClientExpiryClipWatchdogGrace() throws {
        var lease = testLease(at: 100)
        lease.timing = try XCTUnwrap(SessionTiming(minutes: 1, startingAt: 942))
        func deadlines() -> SessionProtection.Deadlines {
            .init(lease: lease, awakeNow: 100, continuousNow: 1_000, recoveryDeadline: 105)
        }
        XCTAssertEqual(deadlines(), .init(renewBefore: 1_002, restoreBy: 1_002.25))
        lease.clientPulse = 82.125
        XCTAssertEqual(deadlines(), .init(renewBefore: 1_002, restoreBy: 1_002.125))
        lease.clientPulse = 81
        XCTAssertEqual(deadlines(), .init(renewBefore: 1_001, restoreBy: 1_001))
        for invalid in [1_000.9, 1_001.251, .infinity, .nan] {
            let window = SessionProtection.Deadlines(renewBefore: 1_001, restoreBy: invalid)
            XCTAssertNil(window.validated(at: 1_000))
        }
    }

    func testColdLaunchCannotSpendBindingTimeOrGrantMoreProofTime() {
        var lease = testLease(at: 100)
        func permit(request: Double = 8, proof: Double = 105) -> SessionProtection {
            SessionProtection(
                lease: lease, activationID: UUID(), activationDeadline: .init(startingAt: 1_000, within: request),
                deadlines: .init(lease: lease, awakeNow: 100, continuousNow: 1_000, recoveryDeadline: proof))
        }
        let start = permit()
        XCTAssertEqual(start.bindingDeadline(at: 1_002.5), 1_004.5)
        XCTAssertEqual(start.bindingDeadline(at: 1_004), 1_005)
        XCTAssertNil(start.bindingDeadline(at: 1_005))
        XCTAssertNil(start.bindingDeadline(at: .nan))
        XCTAssertEqual(permit(proof: 120).deadlines.renewBefore, 1_005)
        XCTAssertEqual(permit(proof: 102).bindingDeadline(at: 1_001), 1_002)
        XCTAssertNil(permit(proof: 102).bindingDeadline(at: 1_002))
        XCTAssertEqual(permit(request: 1.5).bindingDeadline(at: 1_001), 1_001.5)
        XCTAssertNil(permit(request: 1.5).bindingDeadline(at: 1_001.5))
        lease.clientPulse = 81
        XCTAssertEqual(permit().bindingDeadline(at: 1_000), 1_001)
        XCTAssertNil(permit().bindingDeadline(at: 1_001))
    }

    func testGuardianBindingFrameRejectsTruncationCorruptionAndLateDelivery() throws {
        let now = ContinuousTime.now()
        func read(_ deadline: Double, bytes: Int = 8, limit: Double = 4) throws -> Double {
            let pipe = Pipe()
            let data = withUnsafeBytes(of: deadline.bitPattern.littleEndian) { Data($0.prefix(bytes)) }
            try pipe.fileHandleForWriting.write(contentsOf: data)
            try pipe.fileHandleForWriting.close()
            return try SessionGuardian.readBindingDeadline(
                from: pipe.fileHandleForReading.fileDescriptor, before: now + limit)
        }
        XCTAssertEqual(try read(now + 1), now + 1)
        for length in 0..<8 { XCTAssertThrowsError(try read(now + 1, bytes: length)) }
        for invalid in [now, now - 1, now + 3.9, .infinity, .nan] { XCTAssertThrowsError(try read(invalid)) }
        XCTAssertThrowsError(try read(now + 1, limit: 0.5))
    }

    func testGuardianMeasuresReceiptAtConsumptionAndIgnoresMetadataForPermission() throws {
        try ServiceActor.sync {
            typealias Deadlines = SessionProtection.Deadlines
            for expired in [false, true] {
                let channel = Pipe()
                let now = ContinuousTime.now()
                let until = expired ? now : now + 3
                var old = Deadlines(renewBefore: until, restoreBy: until + 0.25)
                let next = Deadlines(renewBefore: now + 4, restoreBy: now + 4.25)
                let frame = SessionGuardian.renewalMessage(next, request: now + 500, submitted: now - 0.6)
                try channel.fileHandleForWriting.write(
                    contentsOf: frame + Data([SessionGuardian.Message.disarm.rawValue]))
                let receipts = try SessionGuardian.waitForDisarm(
                    from: channel.fileHandleForReading.fileDescriptor, deadlines: &old
                ) { true }
                XCTAssertEqual(receipts.count, expired ? 0 : 1)
                XCTAssertEqual(old.renewBefore, expired ? until : next.renewBefore)
                if !expired {
                    XCTAssertLessThanOrEqual(receipts.minimum, 3)
                    XCTAssertGreaterThanOrEqual(receipts.longestDelivery, 0.6)
                }
            }
        }
    }

    func testReceiptFollowsDeadlineAdvancesEvenWithoutAnIdentityTimestamp() throws {
        let channel = Pipe()
        let now = ContinuousTime.now()
        var current = SessionProtection.Deadlines(renewBefore: now + 1, restoreBy: now + 1.25)
        let frames = ServiceActor.sync {
            @ServiceActor func frame(_ seconds: Double, proof: Bool) -> Data {
                SessionGuardian.renewalMessage(
                    .init(renewBefore: now + seconds, restoreBy: now + seconds + 0.25),
                    request: proof ? now : nil, submitted: now)
            }
            return frame(3, proof: false) + frame(4, proof: true) + frame(4, proof: true)
                + frame(2, proof: true) + Data([SessionGuardian.Message.disarm.rawValue])
        }
        try channel.fileHandleForWriting.write(contentsOf: frames)
        let stats = try SessionGuardian.waitForDisarm(
            from: channel.fileHandleForReading.fileDescriptor,
            deadlines: &current
        ) { true }
        XCTAssertEqual(stats.count, 2)
        XCTAssertGreaterThan(stats.minimum, 0)
        XCTAssertLessThanOrEqual(stats.minimum, 1)
        XCTAssertEqual(current.renewBefore, now + 2)
    }

    func testGuardianPipeCarriesTwoDeadlinesAndRejectsTruncation() throws {
        try ServiceActor.sync {
            typealias Deadlines = SessionProtection.Deadlines
            @ServiceActor func read(_ data: Data, during current: Deadlines, restored: Bool = true) throws -> Deadlines
            {
                let pipe = Pipe()
                try pipe.fileHandleForWriting.write(contentsOf: data)
                try pipe.fileHandleForWriting.close()
                let reader = pipe.fileHandleForReading
                defer { try? reader.close() }
                var deadlines = current
                try SessionGuardian.waitForDisarm(from: reader.fileDescriptor, deadlines: &deadlines) { restored }
                return deadlines
            }
            let now = ContinuousTime.now()
            let current = Deadlines(renewBefore: now + 2, restoreBy: now + 2.25)
            let next = Deadlines(renewBefore: now + 5, restoreBy: now + 5.25)
            let disarm = Data([SessionGuardian.Message.disarm.rawValue])
            let message = SessionGuardian.renewalMessage(next)
            XCTAssertEqual(message.count, 33)
            XCTAssertEqual(try read(message + disarm, during: current), next)
            let excessive = SessionGuardian.renewalMessage(.init(renewBefore: now + 7, restoreBy: now + 7.25))
            XCTAssertThrowsError(try read(excessive + disarm, during: current))
            XCTAssertThrowsError(try read(message + disarm, during: current, restored: false))
            XCTAssertThrowsError(try read(Data([255]) + disarm, during: current))
            for length in 0...message.count {
                XCTAssertThrowsError(try read(message.prefix(length), during: current))
            }
            let atExpiry = ContinuousTime.now()
            let grace = Deadlines(renewBefore: atExpiry, restoreBy: atExpiry + 0.25)
            XCTAssertEqual(try read(message + disarm, during: grace), grace)
            XCTAssertThrowsError(try read(disarm, during: Deadlines(renewBefore: now, restoreBy: now)))
        }
    }
}
