// SPDX-FileCopyrightText: 2026 LidKeep contributors
// SPDX-License-Identifier: GPL-3.0-only

import LidKeepCore
import XCTest

@testable import LidKeepSystem

/// The oracle is a product invariant: after a terminal event, every subsequent
/// non-start event must keep permission absent and must never write true again.
final class EventSequenceTests: XCTestCase {
    private enum Terminal: CaseIterable {
        case pause, thermal, lowBattery, engineLost, recoveryLost, systemSleep, unknownControl, journalLoss
        case externalOverride, consoleChanged
    }

    private enum PowerEvent: CaseIterable {
        case close, open, unplug, plug, batteryAtLimit, batteryHealthy, readingUnavailable, hot, cool

        func apply(to sample: inout PowerSample) {
            switch self {
            case .close: sample.lidClosed = true
            case .open: sample.lidClosed = false
            case .unplug: sample.onAC = false
            case .plug: sample.onAC = true
            case .batteryAtLimit: sample.batteryPercent = 20
            case .batteryHealthy: sample.batteryPercent = 80
            case .readingUnavailable: sample.batteryPercent = nil
            case .hot: sample.thermal = .serious
            case .cool: sample.thermal = .nominal
            }
        }
    }

    func testPowerEventSequencesPreserveLiveSessionsAndNeverRestartEndedOnes() throws {
        try ServiceActor.sync {
            let events = PowerEvent.allCases
            let sequences = events.flatMap { first in
                events.flatMap { second in events.map { [first, second, $0] } }
            }
            var checked = 0
            for minutes in [0, 15] {
                for allowBattery in [true, false] {
                    for recoveryFirst in [true, false] {
                        for sequence in sequences {
                            try Self.verifyPowerSequence(
                                sequence, minutes: minutes, allowBattery: allowBattery, recoveryFirst: recoveryFirst)
                            checked += 1
                        }
                    }
                }
            }
            XCTAssertEqual(checked, 5_832)
        }
    }

    @ServiceActor private static func verifyPowerSequence(
        _ events: [PowerEvent], minutes: Int, allowBattery: Bool, recoveryFirst: Bool
    ) throws {
        let h = try Harness()
        let options = SessionOptions(
            autoCloseMinutes: try XCTUnwrap(AutoClose(rawValue: minutes)),
            battery: BatteryPolicy(allowsBattery: allowBattery))
        _ = try h.engine.execute(.start(options), sessionID: "app-A", uid: h.uid, now: 100, consoleUID: h.uid)
        let initial = try XCTUnwrap(h.engine.activeLease)
        var remainsLive = true
        var wasHoldingSwitch = true
        var acquisitions = 1
        let scenario = "\(events), minutes=\(minutes), battery=\(allowBattery), recoveryFirst=\(recoveryFirst)"
        for (index, event) in events.enumerated() {
            event.apply(to: &h.power.value)
            let sample = h.power.value
            let usableBattery = sample.batteryPercent.map { !allowBattery || $0 > 20 } ?? false
            remainsLive = remainsLive && sample.thermal != .serious && (sample.onAC || usableBattery)
            let shouldHoldSwitch = remainsLive && (sample.onAC || allowBattery)
            if shouldHoldSwitch && !wasHoldingSwitch { acquisitions += 1 }
            wasHoldingSwitch = shouldHoldSwitch
            let now = 101.0 + Double(index)
            if recoveryFirst { try h.recovery.sweep(now: now, consoleUID: h.uid) }
            try h.engine.tick(now: now, consoleUID: h.uid)
            try h.pulse(now)
            let expectedGeneration = remainsLive ? initial.generation : nil
            XCTAssertEqual(h.engine.activeLease?.generation, expectedGeneration, scenario)
            XCTAssertEqual(h.recovery.activeLease?.generation, expectedGeneration, scenario)
            XCTAssertEqual(h.engine.activeLease?.timing.deadline, remainsLive ? initial.timing.deadline : nil, scenario)
            XCTAssertEqual(h.power.lidOverride, shouldHoldSwitch, scenario)
            XCTAssertEqual(try h.owned(), shouldHoldSwitch ? initial.generation : nil, scenario)
            XCTAssertEqual(h.power.mutations.filter { $0 }.count, acquisitions, scenario)
        }
    }

    func testReplugAfterIndependentACReleaseBeforeHealthReplyKeepsTheSameCountdown() throws {
        try ServiceActor.sync {
            let h = try Harness()
            let options = SessionOptions(
                autoCloseMinutes: AutoClose(rawValue: 15)!, battery: BatteryPolicy(allowsBattery: false))
            _ = try h.engine.execute(.start(options), sessionID: "app-A", uid: h.uid, now: 100, consoleUID: h.uid)
            let started = try XCTUnwrap(h.engine.activeLease)
            h.power.value.onAC = false
            XCTAssertEqual(try h.recovery.sweep(now: 101, consoleUID: h.uid), .waitForAC)
            XCTAssertFalse(h.power.lidOverride)
            h.power.value.onAC = true
            try h.engine.tick(now: 102, consoleUID: h.uid)
            XCTAssertEqual(h.engine.activeLease?.generation, started.generation)
            XCTAssertEqual(h.engine.activeLease?.timing.deadline, started.timing.deadline)
            XCTAssertTrue(h.power.lidOverride)
        }
    }

    func testSeeingIndependentRestorationDoesNotClearAnExternalSwitchOrLoseTheStopReason() throws {
        try ServiceActor.sync {
            let h = try Harness()
            try h.enable(.timed)
            h.power.value.onAC = false
            h.power.value.batteryPercent = 20
            XCTAssertEqual(try h.recovery.sweep(now: 101, consoleUID: h.uid), .end(.lowBattery))
            h.power.value.onAC = true
            h.power.value.sleepDisabled = true
            h.power.lidOverride = true
            let mutations = h.power.mutations
            try h.engine.tick(now: 102, consoleUID: h.uid)
            XCTAssertEqual(h.power.mutations, mutations)
            XCTAssertTrue(h.power.lidOverride)
            XCTAssertNil(h.engine.activeLease)
            XCTAssertEqual(try h.engine.status(now: 102).lastStop?.reason, .lowBattery)
        }
    }

    func testRefusedEnableLeavesTheExternalSwitchAndCancelsOnlyTheReservation() throws {
        try ServiceActor.sync {
            let h = try Harness()
            h.power.beforeEnable = {
                h.power.value.sleepDisabled = true
                h.power.lidOverride = true
                throw ServiceError("The switch changed before LidKeep could write.")
            }
            defer { h.power.beforeEnable = nil }
            XCTAssertThrowsError(try h.enable(.timed))
            try h.recovery.sweep(now: 101, consoleUID: h.uid)
            XCTAssertNil(h.engine.activeLease)
            XCTAssertNil(h.recovery.activeLease)
            XCTAssertNil(try h.owned())
            XCTAssertFalse(try XCTUnwrap(h.guardians.created.last).isRunning)
            XCTAssertEqual(h.store.ownershipWriteCount, 1)
            XCTAssertTrue(h.power.lidOverride)
            XCTAssertTrue(h.power.mutations.isEmpty)
            XCTAssertEqual(h.power.sleepRequests, 0)
        }
    }

    func testUnconfirmedWatchdogClosesAfterTheReservationIsSettledAndCanRetry() throws {
        try ServiceActor.sync {
            let h = try Harness()
            let store = h.store
            let power = h.power
            var reservation: RootStore.SwitchDuty?
            h.guardians.onReady = {
                reservation = try XCTUnwrap(store.switchDuty())
                power.value.sleepDisabled = true
                power.lidOverride = true
                throw ServiceError("Watchdog did not confirm readiness.")
            }
            h.guardians.onDisarm = {
                XCTAssertEqual(try store.completed(XCTUnwrap(reservation)), .ended)
            }

            XCTAssertThrowsError(try h.enable(.timed))
            XCTAssertNil(h.engine.activeLease)
            XCTAssertNil(try h.owned())
            XCTAssertFalse(try XCTUnwrap(h.guardians.created.last).isRunning)
            XCTAssertEqual(store.ownershipWriteCount, 1)
            XCTAssertTrue(power.lidOverride)
            XCTAssertTrue(power.mutations.isEmpty)

            h.guardians.onReady = nil
            h.guardians.onDisarm = nil
            power.value.sleepDisabled = false
            power.lidOverride = false
            try h.pulse(101)
            let retried = try h.enable(.timed, at: 101)
            XCTAssertTrue(retried.keepAwakeApplied)
            XCTAssertEqual(store.ownershipWriteCount, 3)
        }
    }

    func testSupplyChangeDuringArmingParksTheSessionWithoutApplyingTheSwitch() throws {
        try ServiceActor.sync {
            let h = try Harness()
            h.health.beforeArm = { h.power.value.onAC = false }
            defer { h.health.beforeArm = nil }
            let parked = try h.enable()
            XCTAssertEqual(parked.mode, .automatic)
            XCTAssertEqual(parked.reason, .waitForAC)
            XCTAssertFalse(parked.ownsSleepSetting)
            XCTAssertFalse(parked.keepAwakeApplied)
            XCTAssertTrue(h.power.mutations.isEmpty)
            XCTAssertEqual(h.recovery.activeLease?.generation, h.engine.activeLease?.generation)
        }
    }

    func testRestartedRecoveryCannotReauthorizeAnExistingWaitingSession() throws {
        try ServiceActor.sync {
            let h = try Harness()
            h.power.value.onAC = false
            let waiting = try h.enable()
            XCTAssertEqual(waiting.reason, .waitForAC)
            h.health.pulse = RecoveryPulse(
                bootID: try XCTUnwrap(h.health.pulse?.bootID), uptime: 101,
                desktopAllowsControl: true, instanceID: "new recovery")
            h.power.value.onAC = true
            try h.engine.tick(now: 101, consoleUID: h.uid)
            XCTAssertNil(h.engine.activeLease)
            XCTAssertNil(try h.owned())
            XCTAssertTrue(h.power.mutations.isEmpty)
        }
    }

    func testDelayedMessagesAcrossGenerationsAndHistoryRotation() throws {
        try ServiceActor.sync {
            let h = try Harness()
            h.power.value.onAC = false
            var history: [EngineLease] = []
            // Waiting contracts have no journal. Replays must still fail after more than eight stops.
            for generation in 0..<512 {
                try h.pulse(100)
                try h.enable()
                let active = try XCTUnwrap(h.engine.activeLease)
                XCTAssertTrue(h.recovery.activeLease?.authorizes(active) == true)
                if let old = history.first {
                    h.recovery.revoke(old.generation, reason: .clientLost)
                    XCTAssertThrowsError(try h.recovery.receiveHeartbeat(old, now: 100, consoleUID: h.uid))
                    XCTAssertThrowsError(
                        try h.arm(old, at: 100))
                    XCTAssertEqual(h.recovery.activeLease?.generation, active.generation)
                }
                history.append(active)
                _ = try h.engine.pause(sessionID: "app-A", now: 100)
                try h.pulse(100)
                if generation > 8 {
                    let late = history[generation - 9]
                    XCTAssertThrowsError(
                        try h.arm(late, at: 100))
                    XCTAssertNil(h.recovery.activeLease)
                }
            }
            XCTAssertTrue(h.power.mutations.isEmpty)
            XCTAssertNil(try h.owned())
        }
    }

    func testTerminalEventsCannotResurrectAcrossCommandInterleavings() throws {
        try ServiceActor.sync {
            var traces = 0
            // All three-command prefixes, each terminal event, and both observer orders.
            for prefix in 0..<64 {
                for terminal in Terminal.allCases {
                    for recoveryFirst in [false, true] {
                        let h = try Harness()
                        let previous = try XCTUnwrap(h.enable(.timed).control.target)
                        var now = 100.0
                        var consoleUID = h.uid
                        for step in [prefix / 16, (prefix / 4) % 4, prefix % 4] {
                            now += 0.1
                            let command: EngineCommand
                            switch step {
                            case 0: command = .heartbeat
                            case 1:
                                command = .updatePolicy(
                                    BatteryPolicy(allowsBattery: true, stopPercent: BatteryStopPercent(rawValue: 35)!))
                            case 2: command = .setDuration(minutes: AutoClose(rawValue: 60)!)
                            default: command = .setDuration(minutes: .never)
                            }
                            _ = try h.engine.execute(
                                command, sessionID: "app-A", uid: h.uid, now: now, consoleUID: h.uid)
                            try h.pulse(now)
                            XCTAssertTrue(h.power.lidOverride)
                            XCTAssertEqual(h.store.ownershipWriteCount, 2)
                            XCTAssertEqual(h.guardians.created.count, 1)
                        }
                        now += 0.1
                        switch terminal {
                        case .pause: _ = try h.engine.pause(sessionID: "app-A", now: now)
                        case .thermal: h.power.value.thermal = .critical
                        case .lowBattery:
                            h.power.value.onAC = false
                            h.power.value.batteryPercent = 20
                        case .engineLost: now += Configuration.engineTimeout
                        case .recoveryLost: h.health.pulse = nil
                        case .systemSleep: _ = try h.engine.pause(sessionID: nil, now: now, reason: .systemSleep)
                        case .unknownControl: h.power.value.sleepDisabled = nil
                        case .journalLoss: try h.store.releaseOwnership()
                        case .externalOverride: h.power.value.sleepDisabled = false
                        case .consoleChanged: consoleUID &+= 1
                        }
                        if recoveryFirst { try h.recovery.sweep(now: now, consoleUID: consoleUID) }
                        try h.engine.tick(now: now, consoleUID: consoleUID)
                        try h.pulse(now)
                        try h.engine.tick(now: now, consoleUID: h.uid)
                        XCTAssertNil(h.engine.activeLease)
                        XCTAssertNil(h.recovery.activeLease)
                        XCTAssertFalse(h.power.lidOverride)
                        let enableCount = h.power.mutations.filter { $0 }.count
                        h.power.value.onAC = true
                        h.power.value.batteryPercent = 100
                        h.power.value.thermal = .nominal
                        for command in [
                            EngineCommand.heartbeat, .status, .setDuration(minutes: AutoClose(rawValue: 60)!),
                            .updatePolicy(BatteryPolicy(allowsBattery: true)), .pause,
                        ] {
                            now += 0.1
                            if command.changesSession {
                                XCTAssertThrowsError(
                                    try h.engine.execute(
                                        command, sessionID: "app-A", uid: h.uid, now: now, consoleUID: h.uid,
                                        observed: previous)
                                ) { error in
                                    XCTAssertEqual(error.localizedDescription, "操作已过期，请重试。")
                                }
                            } else {
                                _ = try h.engine.execute(
                                    command, sessionID: "app-A", uid: h.uid, now: now, consoleUID: h.uid)
                            }
                            try h.pulse(now)
                            XCTAssertNil(h.engine.activeLease)
                            XCTAssertNil(h.recovery.activeLease)
                            XCTAssertNil(try h.owned())
                            XCTAssertFalse(h.power.lidOverride)
                            XCTAssertEqual(h.power.mutations.filter { $0 }.count, enableCount)
                            XCTAssertTrue(h.guardians.created.allSatisfy { !$0.isRunning })
                        }
                        traces += 1
                    }
                }
            }
            XCTAssertEqual(traces, 1_280)
        }
    }
}
