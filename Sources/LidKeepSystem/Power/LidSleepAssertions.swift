// SPDX-FileCopyrightText: 2026 LidKeep contributors
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import IOKit.pwr_mgt
import LidKeepCore

/// powerd enumerates active assertions by their owning PID. The global SleepDisabled preference has no such owner.
public enum LidSleepAssertions: Equatable, Sendable {
    case observed(Set<pid_t>)
    case unavailable

    public static func current() -> Self {
        var result: Unmanaged<CFDictionary>?
        guard IOPMCopyAssertionsByProcess(&result) == kIOReturnSuccess else { return .unavailable }
        // IOKit returns success and a null dictionary for an empty assertion table.
        guard let table = result?.takeRetainedValue() else { return .observed([]) }
        guard let entries = table as? [NSNumber: [[String: Any]]] else { return .unavailable }
        return inspect(entries)
    }

    static func inspect(
        _ entries: [NSNumber: [[String: Any]]],
        isPowerChime: (pid_t) -> Bool = LidSleepAssertions.isSystemPowerChime
    ) -> Self {
        var owners: Set<pid_t> = []
        for (pid, assertions) in entries {
            for assertion in assertions {
                guard let type = activeLidAssertionType(assertion) else { continue }
                guard let owner = pid_t(exactly: pid) else { return .unavailable }
                // Connecting AC briefly wakes the display for the system's charging chime.
                if type == "DisplayWake", assertion[kIOPMAssertionNameKey] as? String == "com.apple.chimeOnAttach",
                    isPowerChime(owner)
                {
                    continue
                }
                owners.insert(owner)
                break
            }
        }
        return .observed(owners)
    }

    private static func isSystemPowerChime(_ pid: pid_t) -> Bool {
        SystemIdentity.matchesRunningCode(pid: pid, requirement: #"identifier "com.apple.PowerChime" and anchor apple"#)
    }

    private static func activeLidAssertionType(_ assertion: [String: Any]) -> String? {
        // These are the three assertion classes powerd counts for clamshell policy on Apple silicon.
        // Ordinary idle/display assertions and WindowServer's transient ProcessingHotPlug flag are independent.
        let effectiveType = assertion["AssertionTrueType"] ?? assertion[kIOPMAssertionTypeKey]
        // powerd defaults an omitted level to on. It can also list suspended requests whose level is still on.
        let level = assertion[kIOPMAssertionLevelKey] as? NSNumber
        guard let type = effectiveType as? String,
            ["UserIsActive", "DisplayWake", "PreventSystemSleep"].contains(type),
            level != NSNumber(value: kIOPMAssertionLevelOff),
            isTrue(assertion["AppliesOnLidClose"]), !isTrue(assertion["AssertionIsStateSuspended"])
        else { return nil }
        return type
    }

    private static func isTrue(_ value: Any?) -> Bool {
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return false }
        return number.boolValue
    }

    public var stopReason: StopReason? {
        switch self {
        case .unavailable: .systemStateUnknown
        case .observed(let owners): owners.isEmpty ? nil : .conflictingTool
        }
    }
}
