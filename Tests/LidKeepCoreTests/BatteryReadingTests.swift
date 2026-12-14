// SPDX-FileCopyrightText: 2026 LidKeep contributors
// SPDX-License-Identifier: GPL-3.0-only

import IOKit.ps
import XCTest

@testable import LidKeepSystem

final class BatteryReadingTests: XCTestCase {
    private let record: [String: Any] = [
        kIOPSTypeKey: kIOPSInternalBatteryType, kIOPSIsPresentKey: true,
        kIOPSPowerSourceStateKey: kIOPSACPowerValue, kIOPSCurrentCapacityKey: 80, kIOPSMaxCapacityKey: 100,
    ]

    func testSupplyAndPercentageAlwaysBelongToOneSnapshot() throws {
        var battery = record
        // A reading just below 21% must still stop a session at a 20% cutoff.
        for units in [100, 1_000, 5_047] {
            battery[kIOPSMaxCapacityKey] = units
            for current in 0...units {
                battery[kIOPSCurrentCapacityKey] = current
                for state in [kIOPSACPowerValue, kIOPSBatteryPowerValue] {
                    battery[kIOPSPowerSourceStateKey] = state
                    let value = try XCTUnwrap(BatteryReading([battery]))
                    XCTAssertEqual(value.onAC, state == kIOPSACPowerValue)
                    XCTAssertEqual(value.percent, Int(Double(current * 100) / Double(units)))
                }
            }
        }
    }

    func testMissingAndCorruptFieldsCannotBeInterpretedAsExternalPower() {
        XCTAssertNil(BatteryReading([]))
        for key in record.keys {
            var missing = record
            missing.removeValue(forKey: key)
            XCTAssertNil(BatteryReading([missing]))
        }
        let invalid: [String: [Any]] = [
            kIOPSTypeKey: [kIOPSUPSType], kIOPSIsPresentKey: [false, 1],
            kIOPSCurrentCapacityKey: [-1, 101, 20.8, "30", true],
            kIOPSMaxCapacityKey: [0, -1, 79, Int.max, false],
            kIOPSPowerSourceStateKey: [kIOPSOffLineValue, "unknown"],
        ]
        for (key, values) in invalid {
            for value in values {
                var broken = record
                broken[key] = value
                XCTAssertNil(BatteryReading([broken]), "\(key) \(value)")
            }
        }
    }

    func testSourceOrderAndVacantSlotsDoNotChooseTheWinningReading() {
        var unplugged = record
        unplugged[kIOPSPowerSourceStateKey] = kIOPSBatteryPowerValue
        var ups = unplugged
        ups[kIOPSTypeKey] = kIOPSUPSType
        for other in [ups, unplugged] {
            XCTAssertNil(BatteryReading([record, other]))
            XCTAssertNil(BatteryReading([other, record]))
        }
        var absent = record
        absent[kIOPSIsPresentKey] = false
        XCTAssertEqual(BatteryReading([absent, unplugged]), BatteryReading([unplugged]))
        XCTAssertEqual(BatteryReading([unplugged, absent]), BatteryReading([unplugged]))
    }
}
