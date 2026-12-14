// SPDX-FileCopyrightText: 2026 LidKeep contributors
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import IOKit.pwr_mgt
import LidKeepCore
import XCTest

@testable import LidKeepSystem

final class LidSleepAssertionsTests: XCTestCase {
    func testOnlyActiveLidModifiersOnEffectiveAssertionClassesBlock() {
        let kinds = [
            "UserIsActive", "DisplayWake", "PreventSystemSleep", "PreventUserIdleSystemSleep",
            "PreventUserIdleDisplaySleep", "BackgroundTask", "NetworkClientActive", "new-type",
        ]
        let flags: [Any?] = [true, false, nil, NSNumber(value: Int32(1)), "true"]
        let levels: [Int?] = [Int(kIOPMAssertionLevelOn), 0, 1, nil]
        for (index, kind) in kinds.enumerated() {
            for (flagIndex, flag) in flags.enumerated() {
                for level in levels {
                    var entry: [String: Any] = [
                        "AssertType": kind, "ProcessingHotPlug": true, "AssertName": "Lid closed",
                    ]
                    entry["AssertLevel"] = level
                    entry["AppliesOnLidClose"] = flag
                    for suspended in [true, false, nil] as [Bool?] {
                        entry["AssertionIsStateSuspended"] = suspended
                        let expected = index < 3 && flagIndex == 0 && level != 0 && suspended != true
                        XCTAssertEqual(LidSleepAssertions.inspect([77: [entry]]), .observed(expected ? [77] : []))
                    }
                }
            }
        }
    }

    func testPowerdEffectiveTypeTakesPrecedenceOverRequestedType() {
        var row: [String: Any] = [
            "AssertType": "UserIsActive", "AssertionTrueType": "PreventUserIdleSystemSleep",
            "AssertLevel": kIOPMAssertionLevelOn, "AppliesOnLidClose": true,
        ]
        XCTAssertEqual(LidSleepAssertions.inspect([12: [row]]), .observed([]))
        row["AssertType"] = "DeprecatedAlias"
        row["AssertionTrueType"] = "UserIsActive"
        XCTAssertEqual(LidSleepAssertions.inspect([12: [row]]), .observed([12]))
    }

    func testChargingWakeExemptsOnlyTheApplePowerChimeRequest() {
        let chime: [String: Any] = [
            "AssertType": "DisplayWake", "AssertName": "com.apple.chimeOnAttach", "AppliesOnLidClose": true,
        ]
        let isSystemChime: (pid_t) -> Bool = { $0 == 77 }
        XCTAssertEqual(LidSleepAssertions.inspect([77: [chime]], isPowerChime: isSystemChime), .observed([]))
        XCTAssertEqual(LidSleepAssertions.inspect([88: [chime]], isPowerChime: isSystemChime), .observed([88]))
        var otherRequest = chime
        otherRequest["AssertName"] = "Other wake request"
        XCTAssertEqual(
            LidSleepAssertions.inspect([77: [chime, otherRequest]], isPowerChime: isSystemChime), .observed([77]))
        otherRequest = chime
        otherRequest["AssertType"] = "PreventSystemSleep"
        XCTAssertEqual(
            LidSleepAssertions.inspect([77: [chime, otherRequest]], isPowerChime: isSystemChime), .observed([77]))
    }

    func testStartingOnBatteryCanAcquireOnACDuringTheChargingChime() throws {
        try ServiceActor.sync {
            let h = try Harness()
            h.power.value.onAC = false
            let waiting = try h.enable()
            XCTAssertEqual(waiting.reason, .waitForAC)
            XCTAssertFalse(waiting.ownsSleepSetting)
            let generation = try XCTUnwrap(h.engine.activeLease?.generation)

            let chime: [String: Any] = [
                "AssertType": "DisplayWake", "AssertName": "com.apple.chimeOnAttach", "AppliesOnLidClose": true,
            ]
            let recovery = h.recovery
            h.health.beforeArm = {
                XCTAssertEqual(
                    recovery.checkControlAccess(.available) {
                        LidSleepAssertions.inspect([77: [chime]], isPowerChime: { $0 == 77 })
                    }, .available)
            }
            h.power.value.onAC = true
            try h.engine.tick(now: 101, consoleUID: h.uid)
            XCTAssertEqual(h.engine.activeLease?.generation, generation)
            XCTAssertTrue(try h.engine.status(now: 101).keepAwakeApplied)
            XCTAssertEqual(h.power.mutations, [true])
        }
    }

    func testIndependentRecoveryVetoRevokesOneGenerationAndNeverReopensWhenTheOwnerLeaves() throws {
        try ServiceActor.sync {
            for (claim, reason) in [
                (LidSleepAssertions.observed([41]), StopReason.conflictingTool), (.unavailable, .systemStateUnknown),
            ] {
                let h = try Harness()
                XCTAssertEqual(
                    h.recovery.checkControlAccess(.absent) {
                        XCTFail()
                        return claim
                    }, .absent)
                XCTAssertEqual(
                    h.recovery.checkControlAccess(.blocked) {
                        XCTFail()
                        return claim
                    }, .blocked)
                XCTAssertEqual(h.recovery.checkControlAccess(.available) { claim }, .blocked)
                XCTAssertTrue(h.power.mutations.isEmpty)
                try h.enable()
                let original = try XCTUnwrap(h.recovery.activeLease)
                XCTAssertEqual(h.recovery.checkControlAccess(.available) { claim }, .blocked)
                XCTAssertNil(h.recovery.activeLease)
                XCTAssertEqual(h.recovery.revocation?.generation, original.generation)
                XCTAssertEqual(h.recovery.revocation?.reason, reason)
                try h.pulse(101)
                try h.engine.tick(now: 101, consoleUID: h.uid)
                XCTAssertNil(try h.owned())
                XCTAssertEqual(h.recovery.checkControlAccess(.available) { .observed([]) }, .available)
                XCTAssertThrowsError(
                    try h.arm(original, at: 101))
                XCTAssertNil(h.engine.activeLease)
                XCTAssertEqual(h.power.mutations.filter { $0 }, [true])
            }
        }
    }

    func testOwnershipComesFromTheOperatingSystemGroupAndCoalescesAssertions() {
        let entry: [String: Any] = [
            "AssertType": "UserIsActive", "AssertLevel": kIOPMAssertionLevelOn, "AppliesOnLidClose": true,
            "AssertPID": 222, "AssertionOnBehalfOfPID": 333, "AssertName": "Unrelated application",
        ]
        let owners = LidSleepAssertions.inspect([77: [entry, entry], 88: [entry], 99: []])
        XCTAssertEqual(owners, .observed([77, 88]))
        XCTAssertEqual(owners.stopReason, .conflictingTool)
        XCTAssertEqual(LidSleepAssertions.inspect([NSNumber(value: Int64.max): [entry]]), .unavailable)
        XCTAssertNil(LidSleepAssertions.inspect([:]).stopReason)
        XCTAssertEqual(LidSleepAssertions.unavailable.stopReason, .systemStateUnknown)
    }
}
