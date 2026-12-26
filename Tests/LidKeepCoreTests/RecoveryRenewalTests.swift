import Darwin
import LidKeepCore
import XCTest

@testable import LidKeepSystem

private func testLease(at now: TimeInterval) -> EngineLease {
    EngineLease(
        bootID: "boot-A", sessionID: "app-A", ownerUID: getuid(),
        engine: ProcessIdentity(pid: getpid(), auditToken: Data()), now: now,
        battery: BatteryPolicy(allowsBattery: true))
}

/// Exercise the real XPC proxy and timers without registering a service or touching power.
private final class HealthPeer: NSObject, NSXPCListenerDelegate, RecoveryHealthProtocol, Sendable {
    let delay: TimeInterval
    let instance: String

    init(delay: TimeInterval, instance: String = "A") {
        self.delay = delay
        self.instance = instance
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        connection.exportedObject = self
        connection.exportedInterface = NSXPCInterface(with: RecoveryHealthProtocol.self)
        connection.resume()
        return true
    }

    func probe(
        lease: Data?, requestedAt: TimeInterval, revokedGeneration: String?, revokedReason: String?,
        withReply reply: @escaping @Sendable (String, String?, String?, String, Bool) -> Void
    ) {
        guard let lease else {
            reply("boot-A", nil, nil, "A", true)
            return
        }
        let renewal = try? JSONDecoder().decode(RecoveryRenewal.self, from: lease)
        XCTAssertEqual(renewal?.instanceID, "A")
        DispatchQueue.global().asyncAfter(deadline: .now() + delay) { [instance] in
            reply("boot-A", nil, nil, instance, true)
        }
    }

    func arm(
        _ admission: Data, requestedAt: TimeInterval,
        withReply reply: @escaping @Sendable (Bool, Bool, String) -> Void
    ) {
        reply(false, false, instance)
    }

    func revoke(_ generation: String, reason: String, withReply reply: @escaping @Sendable (Bool) -> Void) {
        reply(true)
    }
}

final class RecoveryRenewalTests: XCTestCase {
    private func withClient(_ peer: HealthPeer, run: (RecoveryHealthClient) throws -> Void) rethrows {
        let listener = NSXPCListener.anonymous()
        listener.delegate = peer
        listener.resume()
        defer {
            listener.invalidate()
            withExtendedLifetime(peer) {}
        }
        let endpoint = listener.endpoint
        let ready = expectation(description: "Readiness")
        let client = ServiceActor.sync {
            let health = RecoveryHealthClient { NSXPCConnection(listenerEndpoint: endpoint) }
            health.checkReadiness { ok in
                XCTAssertTrue(ok)
                ready.fulfill()
            }
            return health
        }
        wait(for: [ready], timeout: 3)
        defer { ServiceActor.sync { client.didUpdate = nil } }
        try run(client)
    }

    func testSlowXPCReplyUsesOriginalSendTimeAndOneRequest() throws {
        let peer = HealthPeer(delay: 2.4)
        try withClient(peer) { client in
            let due = expectation(description: "Renewal due")
            DispatchQueue.global().asyncAfter(deadline: .now() + 2) { due.fulfill() }
            wait(for: [due], timeout: 3)
            let received = expectation(description: "Renewed before expiry")
            let first = try ServiceActor.sync {
                let first = try XCTUnwrap(client.pulse?.uptime)
                let sent = ProcessInfo.processInfo.systemUptime
                XCTAssertEqual(client.nextPollDelay(now: sent), 0)
                client.didUpdate = { _ in received.fulfill() }
                let lease = testLease(at: sent)
                for _ in 0..<1_000 { client.renew(lease) }
                XCTAssertNil(client.nextPollDelay(now: sent))
                XCTAssertEqual(client.requestCount, 2)
                return first
            }
            wait(for: [received], timeout: 4)
            try ServiceActor.sync {
                let sent = try XCTUnwrap(client.pulse?.uptime)
                let now = ProcessInfo.processInfo.systemUptime
                XCTAssertTrue(client.isConnected)
                XCTAssertGreaterThanOrEqual(sent - first, 2)
                XCTAssertGreaterThanOrEqual(now - sent, 2)
                XCTAssertEqual(client.nextPollDelay(now: now), 0)
                XCTAssertEqual(client.requestCount, 2)
            }
        }
    }

    func testQueuedXPCReplyCannotBeatAnExpiredTimer() throws {
        let peer = HealthPeer(delay: 0.02)
        try withClient(peer) { client in
            let rejected = expectation(description: "Expired while reply was queued")
            let anchor = try ServiceActor.sync { try XCTUnwrap(client.pulse?.uptime) }
            let uptime = { ProcessInfo.processInfo.systemUptime }
            Thread.sleep(forTimeInterval: max(0, anchor + 3.6 - uptime()))
            ServiceActor.sync {
                client.didUpdate = { _ in rejected.fulfill() }
                client.renew(testLease(at: uptime()))
                XCTAssertEqual(client.requestCount, 2)
                // A prompt reply reaches the XPC handler while Engine is
                // occupied. Neither the timer nor the reply can run yet.
                Thread.sleep(forTimeInterval: max(0, anchor + 5.1 - uptime()))
            }
            wait(for: [rejected], timeout: 2)
            ServiceActor.sync {
                XCTAssertNil(client.pulse)
                XCTAssertFalse(client.isConnected)
            }
        }
    }

    func testReadinessStillExpiresAfterTwoSecondsEvenWithAFreshProof() {
        let peer = HealthPeer(delay: 0)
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

    func testPressureAdvancesOnlyTheNextSendAndKeepsOneProbe() throws {
        let peer = HealthPeer(delay: 0.1)
        try withClient(peer) { client in
            let acknowledged = expectation(description: "Renewal reply")
            try ServiceActor.sync {
                let pulse = try XCTUnwrap(client.pulse)
                for event in [DispatchSource.MemoryPressureEvent.warning, .critical, .normal] {
                    client.memoryPressureChanged(event)
                    XCTAssertEqual(client.nextPollDelay(now: pulse.uptime), event == .normal ? 2 : 1)
                    XCTAssertEqual(client.pulse?.uptime, pulse.uptime)
                    XCTAssertFalse(LeaseRules.recoveryAlive(client.pulse, bootID: "boot-A", now: pulse.uptime + 5))
                }
                client.didUpdate = { contract in
                    XCTAssertEqual(contract?.ownerUID, getuid())
                    acknowledged.fulfill()
                }
                let lease = testLease(at: ProcessInfo.processInfo.systemUptime)
                client.renew(lease)
                for _ in 0..<32 {
                    client.memoryPressureChanged(.critical)
                    XCTAssertNil(client.nextPollDelay(now: pulse.uptime + 1))
                    client.renew(lease)
                }
                XCTAssertEqual(client.requestCount, 2)
            }
            wait(for: [acknowledged], timeout: 2)
            ServiceActor.sync {
                XCTAssertEqual(client.diagnostics.count, 1)
                XCTAssertGreaterThanOrEqual(client.diagnostics.maxRoundTrip, 0.09)
                XCTAssertGreaterThan(client.diagnostics.minHeadroom, 0)
            }
        }
    }

    func testSlowCycleAdvancesOnlySchedulingUntilAFullyHealthyWindow() {
        let pulse = RecoveryPulse(bootID: "boot-A", uptime: 100, desktopAllowsControl: true, instanceID: "A")
        for (late, cost) in [(0.25, 0.01), (0.01, 0.25), (0.96, 0.28)] {
            var cadence = RenewalCadence()
            cadence.observe(at: 99, lateness: 0.249, roundTrip: 0.249)
            XCTAssertFalse(cadence.expedited(at: 100))
            cadence.observe(at: 100, lateness: late, roundTrip: cost)
            cadence.memoryConstrained = true
            cadence.memoryConstrained = false
            XCTAssertTrue(cadence.expedited(at: 104.999))
            XCTAssertFalse(cadence.expedited(at: 105))
            let early = cadence.expedited(at: pulse.uptime)
            XCTAssertEqual(
                LeaseRules.nextRecoveryProbeDelay(pulse: pulse, lastAttempt: 100, now: 100, expedited: early), 1)
            XCTAssertEqual(
                LeaseRules.nextRecoveryProbeDelay(pulse: pulse, lastAttempt: 101, now: 101, expedited: early), 1)
            XCTAssertFalse(LeaseRules.recoveryAlive(pulse, bootID: "boot-A", now: 105))
        }
    }

    func testSlowPeerChangesNextScheduleBeforeTheCallbackWithoutPressureSignals() throws {
        let peer = HealthPeer(delay: 0.35)
        try withClient(peer) { client in
            let replied = expectation(description: "Slow reply, then accelerated renewal")
            replied.expectedFulfillmentCount = 2
            try ServiceActor.sync {
                let first = try XCTUnwrap(client.pulse)
                XCTAssertEqual(client.nextPollDelay(now: first.uptime), 2)
                client.didUpdate = { _ in
                    guard let current = client.pulse else { return XCTFail("Lost proof") }
                    XCTAssertEqual(client.nextPollDelay(now: current.uptime), 1)
                    XCTAssertEqual(client.diagnostics.pressure, 0)
                    if client.requestCount == 2 { client.renew(testLease(at: ProcessInfo.processInfo.systemUptime)) }
                    replied.fulfill()
                }
                client.renew(testLease(at: ProcessInfo.processInfo.systemUptime))
            }
            wait(for: [replied], timeout: 3)
            ServiceActor.sync {
                XCTAssertEqual(client.diagnostics.count, 2)
                XCTAssertEqual(client.diagnostics.expeditedCount, 1)
            }
        }
    }

    func testReplacedXPCPeerCannotRenew() {
        let peer = HealthPeer(delay: 0, instance: "replacement")
        withClient(peer) { client in
            let rejected = expectation(description: "Rejected replacement")
            ServiceActor.sync {
                client.didUpdate = { _ in rejected.fulfill() }
                client.renew(testLease(at: ProcessInfo.processInfo.systemUptime))
            }
            wait(for: [rejected], timeout: 2)
            ServiceActor.sync {
                XCTAssertNil(client.pulse)
                XCTAssertFalse(client.isConnected)
            }
        }
    }

    func testQueuedRenewalHasExactlyFiveSecondsIncludingSchedulingDelay() throws {
        let pulse = RecoveryPulse(bootID: "boot-A", uptime: 100, desktopAllowsControl: true, instanceID: "A")
        let guardWindow = SessionProtection.Deadlines(renewBefore: 105, restoreBy: 105.25)
        let next = SessionProtection.Deadlines(renewBefore: 107, restoreBy: 107.25)
        for send in 200...510 {
            let lease = testLease(at: 100 + Double(send) / 100)
            let renewal = try XCTUnwrap(RecoveryRenewal(lease: lease, proof: pulse))
            for arrival in send...530 {
                let received = 100 + Double(arrival) / 100
                let expected = arrival < 500
                XCTAssertEqual(renewal.isOpen(at: received, instanceID: "A"), expected)
                XCTAssertEqual(guardWindow.accepting(next, at: received) != nil, expected)
                XCTAssertEqual(LeaseRules.recoveryAlive(pulse, bootID: "boot-A", now: received), expected)
            }
        }
        let request = try XCTUnwrap(RecoveryRenewal(lease: testLease(at: 102), proof: pulse))
        XCTAssertFalse(request.isOpen(at: 104, instanceID: "B"))
        XCTAssertFalse(request.isOpen(at: 101, instanceID: "A"))
        XCTAssertFalse(request.isOpen(at: .nan, instanceID: "A"))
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
                let request = try XCTUnwrap(RecoveryRenewal(lease: lease, proof: h.health.pulse))
                let sent = now
                now += latency
                XCTAssertEqual(try XCTUnwrap(guardian.renewals.last), previous + 5.25, accuracy: 0.00001)
                try h.recovery.receiveHeartbeat(lease, now: now, consoleUID: h.uid) {
                    request.isOpen(at: now, instanceID: h.recovery.instanceID)
                }
                h.health.pulse = RecoveryPulse(
                    bootID: "boot-A", uptime: sent, desktopAllowsControl: true, instanceID: h.recovery.instanceID)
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
            let renewal = try XCTUnwrap(RecoveryRenewal(lease: lease, proof: h.health.pulse))
            XCTAssertThrowsError(
                try h.recovery.receiveHeartbeat(lease, now: now, consoleUID: h.uid) {
                    now = 105.1
                    return renewal.isOpen(at: now, instanceID: h.recovery.instanceID)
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
                    bootID: previous.bootID, uptime: 102, desktopAllowsControl: true, instanceID: previous.instanceID)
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
                lease: lease, activationID: UUID(), awakeNow: 100, continuousNow: 1_000,
                activationDeadline: .init(startingAt: 1_000, within: request), recoveryDeadline: proof)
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
            XCTAssertEqual(message.count, 17)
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
