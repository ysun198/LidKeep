import Darwin
import LidKeepCore
import LidKeepSystem
import XCTest

final class PolicyTests: XCTestCase {
    func testRequestsAcceptOnlyMeaningfulTargetsAtConstructionAndOnTheWire() throws {
        struct Wire: Encodable {
            let command: EngineCommand
            let target: EngineRequest.Target
            let issuedAt: TimeInterval = 100
            let deadline = ControlDeadline(startingAt: 100, within: 1)
        }
        let idle = EngineRequest.Target.idle(UUID())
        let session = EngineRequest.Target.session("original")
        let longest = EngineRequest.Target.session(String(repeating: "s", count: 100))
        let battery = BatteryPolicy(allowsBattery: true)
        let commands: [(EngineCommand, [EngineRequest.Target])] = [
            (.start(.init(autoCloseMinutes: .never, battery: battery)), [idle]),
            (.setDuration(minutes: .never), [session, longest]),
            (.updatePolicy(battery), [session, longest]),
            (.pause, [session, longest, .current]), (.status, [.current]), (.heartbeat, [.current]),
        ]
        let targets: [EngineRequest.Target] = [
            idle, session, .current, longest, .session(""), .session(String(repeating: "s", count: 101)),
        ]
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        for (command, allowed) in commands {
            for target in targets {
                let data = try encoder.encode(Wire(command: command, target: target))
                func build() throws -> EngineRequest {
                    try EngineRequest(command, target: target, issuedAt: 100, within: 1)
                }
                func decode() throws -> EngineRequest { try JSONDecoder().decode(EngineRequest.self, from: data) }
                if allowed.contains(target) {
                    XCTAssertEqual(try encoder.encode(build()), data)
                    let decoded = try decode()
                    XCTAssertEqual(try encoder.encode(decoded), data)
                    XCTAssertTrue(decoded.applies(to: target))
                    XCTAssertEqual(decoded.applies(to: nil), target == .current)
                    XCTAssertEqual(decoded.applies(to: .session("replacement")), target == .current)
                    XCTAssertTrue(decoded.isOpen(at: 100))
                    XCTAssertFalse(decoded.isOpen(at: 101))
                } else {
                    XCTAssertThrowsError(try build()) { XCTAssertTrue($0 is EngineRequest.InvalidTarget) }
                    XCTAssertThrowsError(try decode()) { XCTAssertTrue($0 is EngineRequest.InvalidTarget) }
                }
            }
        }
    }

    func testOnlyTerminalDecisionsCanBeStoredOrRevokeASession() throws {
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        for cause in StopReason.allCases {
            let data = try encoder.encode(cause.rawValue)
            XCTAssertEqual(try encoder.encode(KeepDecision.end(cause)), data)
            XCTAssertEqual(try decoder.decode(KeepDecision.self, from: data), .end(cause))
            XCTAssertEqual(
                try SessionRevocation.decode(generation: "A", reason: cause.rawValue),
                SessionRevocation(generation: "A", reason: cause))
        }
        for value in [KeepDecision.run, .waitForAC] {
            let encoded = try encoder.encode(value)
            XCTAssertEqual(try decoder.decode(String.self, from: encoded), value == .run ? "awake" : "battery")
            XCTAssertEqual(try decoder.decode(KeepDecision.self, from: encoded), value)
            XCTAssertNil(value.stopReason)
            XCTAssertThrowsError(try decoder.decode(StopReason.self, from: encoded))
        }
        XCTAssertNil(try SessionRevocation.decode(generation: nil, reason: nil))
        let generations: [String?] = ["A", "", String(repeating: "X", count: 101), nil]
        for generation in generations {
            for reason: String? in ["awake", "battery", "unknown", nil, "thermal"] {
                if generation == nil && reason == nil || generation == "A" && reason == "thermal" { continue }
                XCTAssertThrowsError(try SessionRevocation.decode(generation: generation, reason: reason))
            }
        }
    }

    func testSessionFactsAreIndivisibleAndDiagnosticFieldsCannotOverrideThem() throws {
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        let session = EngineSnapshot.Session(
            generation: "A", timing: try XCTUnwrap(SessionTiming(minutes: 15, startingAt: 100)),
            battery: BatteryPolicy(allowsBattery: true, stopPercent: BatteryStopPercent(rawValue: 37)!), applied: true)
        let active = EngineSnapshot(
            control: .running(session: session), observedAt: 120, reason: .run,
            power: PowerSample(onAC: true, sleepDisabled: true),
            ownsSleepSetting: true, recoveryHealthy: true)
        let data = try encoder.encode(active)
        XCTAssertEqual(try decoder.decode(EngineSnapshot.self, from: data), active)
        var wire = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let control = try XCTUnwrap(wire["control"] as? [String: [String: Any]])
        let fields = try XCTUnwrap(control["running"]?["session"] as? [String: Any])
        for key in ["generation", "battery", "timing", "applied"] {
            wire["control"] = ["running": ["session": fields.filter { $0.key != key }]]
            let incomplete = try JSONSerialization.data(withJSONObject: wire)
            XCTAssertThrowsError(try decoder.decode(EngineSnapshot.self, from: incomplete))
        }
        var report = try XCTUnwrap(JSONSerialization.jsonObject(with: encoder.encode(active.report)) as? [String: Any])
        for key in [
            "mode", "remainingSeconds", "autoCloseMinutes", "countdownDeadline", "batteryStopPercent",
            "sessionGeneration", "allowsBattery", "keepAwakeApplied",
        ] {
            XCTAssertNil(wire[key])
            XCTAssertNotNil(report[key])
        }
        XCTAssertEqual(report["remainingSeconds"] as? Int, 880)
        XCTAssertEqual(report["countdownDeadline"] as? Double, 1_000)
        XCTAssertEqual(report["batteryStopPercent"] as? Int, 37)
        report["mode"] = "paused"
        report["sessionGeneration"] = "B"
        report["autoCloseMinutes"] = 45
        report["remainingSeconds"] = -1
        let decorated = try JSONSerialization.data(withJSONObject: report)
        XCTAssertEqual(try decoder.decode(EngineSnapshot.self, from: decorated), active)
        report.removeValue(forKey: "control")
        XCTAssertThrowsError(
            try decoder.decode(EngineSnapshot.self, from: JSONSerialization.data(withJSONObject: report)))
        report["control"] = ["transitioning": [String: Any]()]
        let stopped = try decoder.decode(EngineSnapshot.self, from: JSONSerialization.data(withJSONObject: report))
        XCTAssertEqual(stopped.mode, .paused)
        XCTAssertNil(stopped.autoCloseMinutes)
        XCTAssertNil(stopped.remainingSeconds)
        XCTAssertFalse(stopped.keepAwakeApplied)
        XCTAssertTrue(stopped.ownsSleepSetting)
    }

    func testPublicationIgnoresOnlyElapsedTimeAndDiagnostics() throws {
        func reading(_ time: Double, _ start: Double = 100, _ generation: String = "A") throws -> EngineSnapshot {
            let session = EngineSnapshot.Session(
                generation: generation, timing: try XCTUnwrap(SessionTiming(minutes: 1, startingAt: start)),
                battery: BatteryPolicy(allowsBattery: true), applied: true)
            return EngineSnapshot(
                control: .running(session: session), observedAt: time, reason: .run,
                power: PowerSample(onAC: true, sleepDisabled: true),
                ownsSleepSetting: true, recoveryHealthy: true)
        }
        let first = try reading(110)
        var later = try reading(120)
        later.recoveryHeartbeatAge = 0.9
        later.monitoring = MonitoringDiagnostics(
            instance: "E", active: true, powerReads: 10, ownershipWrites: 2, guardianRequests: 1, revision: 2)
        XCTAssertNotEqual(first.remainingSeconds, later.remainingSeconds)
        XCTAssertTrue(later.hasSameContent(as: first))
        XCTAssertFalse(later.hasSameContent(as: nil))
        XCTAssertFalse(try reading(120, 101).hasSameContent(as: later))
        XCTAssertFalse(try reading(120, 100, "B").hasSameContent(as: later))
        later.power.sleepDisabled = false
        XCTAssertFalse(later.keepAwakeApplied)
        XCTAssertFalse(later.hasSameContent(as: first))
    }

    func testRunAndWaitingRequireEverySafetyConditionAtTheirBoundary() throws {
        let batteryReadings: [Int?] = [nil, -1, 0, 19, 20, 21, 99, 100, 101]
        let lids: [Bool?] = [false, true, nil]
        let thermalStates: [ThermalPressure] = [.nominal, .fair, .serious, .critical]
        // Explicit start/end pairs are independent of the production timer arithmetic.
        let contracts: [(Int, Double, Double?)] = [
            (0, 0, nil), (1, 0, 60), (1, 10, 70), (60, 10, 3_610), (1_440, 10, 86_410),
        ]
        let clocks: [Double] = [
            -1, .nan, -.infinity, .infinity, 0, 10.nextDown, 10,
            60.nextDown, 60, 60.nextUp, 70.nextDown, 70, 70.nextUp,
            3_610.nextDown, 3_610, 86_410.nextDown, 86_410, 86_410.nextUp,
        ]
        let flags = [false, true]
        let health = flags.flatMap { client in flags.map { (client, $0) } }
        let policies = flags.flatMap { allow in (20...99).map { (allow, $0) } }
        let samples = flags.flatMap { onAC in
            batteryReadings.flatMap { battery in
                lids.flatMap { lid in
                    thermalStates.map { PowerSample(onAC: onAC, batteryPercent: battery, lidClosed: lid, thermal: $0) }
                }
            }
        }
        var examined = 0
        for (minutes, start, end) in contracts {
            let timing = try XCTUnwrap(SessionTiming(minutes: minutes, startingAt: start))
            for now in clocks {
                for (client, recovery) in health {
                    for (allowBattery, threshold) in policies {
                        let policy = BatteryPolicy(
                            allowsBattery: allowBattery,
                            stopPercent: try XCTUnwrap(BatteryStopPercent(rawValue: threshold)))
                        for sample in samples {
                            let result = KeepPolicy.evaluate(
                                timing: timing, battery: policy,
                                sample: sample, now: now, clientAlive: client, recoveryAlive: recovery)
                            let safe =
                                client && recovery
                                && now.isFinite && now >= 0 && sample.lidClosed != nil
                                && (sample.thermal == .nominal || sample.thermal == .fair)
                                && now >= start && now < (end ?? .infinity)
                            let battery = sample.batteryPercent ?? -1
                            let validBattery = (0...100).contains(battery)
                            let mayRun = safe && (sample.onAC || (allowBattery && validBattery && battery > threshold))
                            let mayWait = safe && !sample.onAC && !allowBattery && validBattery
                            guard (result == .run) == mayRun, (result == .waitForAC) == mayWait else {
                                XCTFail(
                                    "Unexpected \(result) for \(sample), \(policy), \(timing), now \(now), health \(client)/\(recovery)"
                                )
                                return
                            }
                            examined += 1
                        }
                    }
                }
            }
        }
        XCTAssertEqual(examined, 12_441_600)
        print("POLICY_MATRIX cases=\(examined)")
    }

    func testWatchdogCanOnlyRenewAnUnexpiredContractAtReceipt() {
        let now = 10.0
        let limit = now + Configuration.powerObservationTimeout
        func window(_ until: Double) -> SessionProtection.Deadlines {
            .init(renewBefore: until, restoreBy: until)
        }
        for expired in [now.nextDown, now, .nan, .infinity] {
            XCTAssertNil(window(expired).accepting(window(limit), at: now))
        }
        let current = window(now.nextUp)
        for invalid in [now, limit.nextUp, limit + 0.51, .infinity, .nan] {
            XCTAssertNil(current.accepting(window(invalid), at: now))
        }
        XCTAssertEqual(current.accepting(window(limit), at: now), window(limit))
        XCTAssertEqual(window(limit).validated(at: now), window(limit))
        XCTAssertNil(window(limit.nextUp).validated(at: now))
        XCTAssertNil(window(now + Configuration.recoveryTimeout).validated(at: now))
        XCTAssertEqual(window(limit).accepting(window(now + 1), at: now), window(now + 1))
    }

    func testTimedShutdownDoesNotImplicitlyAllowBatteryUse() throws {
        let timed = try XCTUnwrap(SessionTiming(minutes: 1, startingAt: 10))
        let battery = PowerSample(onAC: false, batteryPercent: 80)
        let acOnly = BatteryPolicy(allowsBattery: false)
        for timing in [SessionTiming.unlimited, timed] {
            XCTAssertEqual(
                KeepPolicy.evaluate(
                    timing: timing, battery: acOnly, sample: battery, now: 10,
                    clientAlive: true, recoveryAlive: true), .waitForAC)
            XCTAssertEqual(
                KeepPolicy.evaluate(
                    timing: timing, battery: acOnly, sample: PowerSample(onAC: true), now: 10,
                    clientAlive: true, recoveryAlive: true), .run)
        }
        for now in [10.nextDown, 70, 70.nextUp] {
            XCTAssertEqual(
                KeepPolicy.evaluate(
                    timing: timed, battery: acOnly, sample: battery, now: now,
                    clientAlive: true, recoveryAlive: true), .end(.timerExpired))
        }
    }

    func testLowBatteryUnknownBatteryAndThermalPressureEndTimedSession() throws {
        let timed = try XCTUnwrap(SessionTiming(minutes: 1, startingAt: 0))
        for timing in [SessionTiming.unlimited, timed] {
            func decision(_ sample: PowerSample, threshold: Int = 20) -> KeepDecision {
                KeepPolicy.evaluate(
                    timing: timing,
                    battery: BatteryPolicy(allowsBattery: true, stopPercent: BatteryStopPercent(rawValue: threshold)!),
                    sample: sample, now: 10, clientAlive: true, recoveryAlive: true)
            }
            XCTAssertEqual(decision(PowerSample(onAC: false)), .end(.powerUnavailable))
            for threshold in KeepPolicy.batteryStopPercentRange {
                for percent in [0, threshold - 1, threshold] {
                    XCTAssertEqual(
                        decision(PowerSample(onAC: false, batteryPercent: percent), threshold: threshold),
                        .end(.lowBattery))
                }
                XCTAssertEqual(
                    decision(PowerSample(onAC: false, batteryPercent: threshold + 1), threshold: threshold), .run)
                XCTAssertEqual(decision(PowerSample(onAC: true, batteryPercent: 0), threshold: threshold), .run)
            }
            for thermal in [ThermalPressure.serious, .critical] {
                XCTAssertEqual(decision(PowerSample(onAC: true, thermal: thermal)), .end(.thermal))
            }
        }
    }

    func testCountdownRejectsUnrepresentableIntervalsBeforePolicyEvaluation() throws {
        for start in [-1.0, .greatestFiniteMagnitude, .infinity, -.infinity, .nan] {
            XCTAssertNil(SessionTiming(minutes: 1, startingAt: start))
        }
        XCTAssertNil(SessionTiming(minutes: Int.max, startingAt: 0))
        let timer = try XCTUnwrap(SessionTiming(minutes: 60, startingAt: 0))
        let data = try JSONEncoder().encode(timer)
        XCTAssertEqual(try JSONDecoder().decode(SessionTiming.self, from: data), timer)
    }

    func testRawCommandValuesAreValidatedBeforeTheyCanBecomeSessionState() throws {
        let decoder = JSONDecoder()
        let encoder = JSONEncoder()
        for value in [Int.min, -1, 1_441, Int.max] {
            XCTAssertNil(AutoClose(rawValue: value))
            let edit = #"{"setDuration":{"minutes":\#(value)}}"#
            XCTAssertThrowsError(try decoder.decode(EngineCommand.self, from: Data(edit.utf8)))
        }
        for minutes in 0...1_440 {
            let raw = Data(String(minutes).utf8)
            let duration = try decoder.decode(AutoClose.self, from: raw)
            XCTAssertEqual(duration.rawValue, minutes)
            XCTAssertEqual(try encoder.encode(duration), raw)
        }
        for percent in [Int.min, -1, 0, 1, 10, 19, 100, 101, Int.max] {
            XCTAssertNil(BatteryStopPercent(rawValue: percent))
            let policy = #"{"allowsBattery":true,"stopPercent":\#(percent)}"#
            let start = #"{"start":{"_0":{"autoCloseMinutes":0,"battery":\#(policy)}}}"#
            let edit = #"{"updatePolicy":{"_0":\#(policy)}}"#
            for command in [start, edit] {
                XCTAssertThrowsError(try decoder.decode(EngineCommand.self, from: Data(command.utf8)))
            }
        }
        for percent in 20...99 {
            let raw = Data(String(percent).utf8)
            XCTAssertEqual(try encoder.encode(decoder.decode(BatteryStopPercent.self, from: raw)), raw)
        }
    }

    func testExistingWireMessagesDecodeAndInvalidThresholdNeverReachesRecovery() throws {
        let decoder = JSONDecoder()
        let json = #"{"start":{"_0":{"autoCloseMinutes":60,"battery":{"allowsBattery":true,"stopPercent":35}}}}"#
        let command = try decoder.decode(EngineCommand.self, from: Data(json.utf8))
        guard case .start(let options) = command else { return XCTFail("Expected a start") }
        XCTAssertEqual(options.autoCloseMinutes.rawValue, 60)
        XCTAssertEqual(options.battery.stopPercent.rawValue, 35)
        let deadline = ControlDeadline(startingAt: 100)
        let lease = EngineLease(
            bootID: "boot-A", sessionID: "app-A", ownerUID: 501, engine: try SystemIdentity.currentProcess(),
            now: 100, battery: options.battery)
        let request = RecoveryAdmission(lease: lease, activationID: UUID(), deadline: deadline)
        let data = try JSONEncoder().encode(request)
        XCTAssertEqual(try decoder.decode(RecoveryAdmission.self, from: data).lease, lease)
        let text = String(decoding: data, as: UTF8.self)
        let invalid = text.replacingOccurrences(of: #""stopPercent":35"#, with: #""stopPercent":19"#)
        XCTAssertNotEqual(invalid, text)
        XCTAssertThrowsError(try decoder.decode(RecoveryAdmission.self, from: Data(invalid.utf8)))
    }

    func testRecoveryCannotSilentlyDowngradeEditApprovalToCommit() throws {
        // The former internal RPC made approval immediately effective.
        struct LegacyAdmission: Codable {
            let lease: EngineLease
            let activationID: UUID?
            let deadline: ControlDeadline
        }
        let lease = EngineLease(
            bootID: "boot", sessionID: "connection", ownerUID: 501, engine: try SystemIdentity.currentProcess(),
            now: 100, battery: .init(allowsBattery: true))
        let deadline = ControlDeadline(startingAt: 100)
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        for activation in [nil, UUID()] {
            let legacy = LegacyAdmission(lease: lease, activationID: activation, deadline: deadline)
            let oldData = try encoder.encode(legacy)
            XCTAssertThrowsError(try decoder.decode(RecoveryAdmission.self, from: oldData))
            for editing in [true, false] {
                let request = RecoveryAdmission(
                    lease: lease, activationID: activation, deadline: deadline, editing: editing)
                let data = try encoder.encode(request)
                XCTAssertThrowsError(try decoder.decode(LegacyAdmission.self, from: data))
                let accepted = try decoder.decode(RecoveryAdmission.self, from: data)
                XCTAssertEqual(accepted.lease, lease)
                XCTAssertEqual(accepted.activationID, activation)
                XCTAssertEqual(accepted.editID != nil, editing)
            }
        }
    }

    func testRecoveryCanOnlyReceiveAGenerationMintedInTheEngineFormat() throws {
        let lease = EngineLease(
            bootID: "boot", sessionID: "connection", ownerUID: 501, engine: try SystemIdentity.currentProcess(),
            now: 100, battery: .init(allowsBattery: true))
        let admission = RecoveryAdmission(lease: lease, activationID: nil, deadline: .init(startingAt: 100))
        let data = try JSONEncoder().encode(admission)
        let text = String(decoding: data, as: UTF8.self)
        XCTAssertTrue(text.contains(#""generation":"\#(lease.generation)""#))
        XCTAssertEqual(try JSONDecoder().decode(RecoveryAdmission.self, from: data).lease, lease)
        for invalid in ["", "not-a-uuid", String(repeating: "x", count: 101)] {
            let changed = text.replacingOccurrences(of: lease.generation, with: invalid)
            XCTAssertThrowsError(try JSONDecoder().decode(RecoveryAdmission.self, from: Data(changed.utf8)))
        }
    }

    func testDeadlineAndDurationAreBounded() throws {
        try ServiceActor.sync {
            XCTAssertFalse(KeepPolicy.validTimedMinutes(0))
            XCTAssertTrue(KeepPolicy.validTimedMinutes(1))
            XCTAssertTrue(KeepPolicy.validTimedMinutes(60))
            XCTAssertTrue(KeepPolicy.validTimedMinutes(90))
            XCTAssertTrue(KeepPolicy.validTimedMinutes(Configuration.maximumTimedMinutes))
            XCTAssertFalse(KeepPolicy.validTimedMinutes(Configuration.maximumTimedMinutes + 1))
            XCTAssertFalse(KeepPolicy.validTimedMinutes(Int.max))
            var lease = EngineLease(
                bootID: "boot", sessionID: "app", ownerUID: 1, engine: ProcessIdentity(pid: 2, auditToken: Data()),
                now: 100, timing: try XCTUnwrap(SessionTiming(minutes: 1, startingAt: 945)),
                battery: BatteryPolicy(allowsBattery: true))
            XCTAssertEqual(
                SessionProtection.Deadlines(lease: lease, awakeNow: 100, continuousNow: 1_000, recoveryDeadline: 107)
                    .restoreBy,
                1_005.25)
            // A newer Engine tick cannot extend an older signed Recovery proof.
            XCTAssertEqual(
                SessionProtection.Deadlines(lease: lease, awakeNow: 100, continuousNow: 1_000, recoveryDeadline: 103)
                    .restoreBy,
                1_003.25)
            lease.clientPulse = 85
            // Grace at the user deadline never extends the client health deadline.
            XCTAssertEqual(
                SessionProtection.Deadlines(lease: lease, awakeNow: 100, continuousNow: 1_000, recoveryDeadline: 107)
                    .restoreBy,
                1_005)
        }
    }

    func testMonotonicLeaseChecksRejectClockAndBootAnomalies() {
        XCTAssertTrue(LeaseRules.isFresh(10, now: 29.9, timeout: 20))
        for pulse in [10, -1, 30.0.nextUp, 30.5, 100, .nan, .infinity] {
            XCTAssertFalse(LeaseRules.isFresh(pulse, now: 30, timeout: 20))
        }
        XCTAssertFalse(
            LeaseRules.recoveryAlive(
                RecoveryPulse(bootID: "old", uptime: 10, desktopAllowsControl: true, powerDeadline: 15), bootID: "new",
                now: 10, continuousNow: 10))
    }
}
