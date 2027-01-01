import Foundation
import IOKit.pwr_mgt
import LidKeepCore
import LightweightCodeRequirements
import OSLog

/// powerd enumerates active assertions by their owning PID. The global SleepDisabled preference has no such owner.
public enum LidSleepAssertions: Equatable, Sendable {
    case observed(Set<pid_t>)
    case unavailable

    public static func current() -> Self { current(request: nil) }

    package static func current(request: TimeInterval?) -> Self {
        let start = ContinuousTime.now()
        let cpu = ContinuousTime.threadCPU()
        // fault-point: access.claims
        var result: Unmanaged<CFDictionary>?
        let status = IOPMCopyAssertionsByProcess(&result)
        let fetched = ContinuousTime.now()
        let copyCPU = ContinuousTime.threadCPU() - cpu
        var metrics = Inspection()
        defer {
            let end = ContinuousTime.now()
            if end - start >= Configuration.slowOperation {
                let inspectCPU = ContinuousTime.threadCPU() - cpu - copyCPU
                let logger = Logger(subsystem: Configuration.appID, category: "power-claims")
                logger.notice(
                    "Slow assertion snapshot sent=\(request ?? 0, privacy: .public) fetch=\(fetched - start, privacy: .public) fetchCPU=\(copyCPU, privacy: .public) inspect=\(end - fetched, privacy: .public) inspectCPU=\(inspectCPU, privacy: .public) rows=\(metrics.rows) candidates=\(metrics.candidates) chime=\(metrics.chime) status=\(status)"
                )
            }
        }
        guard status == kIOReturnSuccess else { return .unavailable }
        // IOKit returns success and a null dictionary for an empty assertion table.
        guard let table = result?.takeRetainedValue() else { return .observed([]) }
        return inspect(table as NSDictionary, metrics: &metrics, isPowerChime: isSystemPowerChime)
    }

    private struct Inspection {
        var rows = 0
        var candidates = 0
        var chime: TimeInterval = 0
    }

    static func inspect(
        _ entries: NSDictionary,
        isPowerChime: (pid_t) -> Bool = LidSleepAssertions.isSystemPowerChime
    ) -> Self {
        var metrics = Inspection()
        return inspect(entries, metrics: &metrics, isPowerChime: isPowerChime)
    }

    /// Visit the native table in place. The system owns the grouping by PID.
    /// Don't bridge arbitrary descriptions or other unrelated values into Swift.
    private static func inspect(
        _ entries: NSDictionary, metrics: inout Inspection, isPowerChime: (pid_t) -> Bool
    ) -> Self {
        var owners: Set<pid_t> = []
        for key in entries.keyEnumerator() {
            guard let pid = key as? NSNumber, let assertions = entries[key] as? NSArray else { return .unavailable }
            for entry in assertions {
                guard let row = entry as? NSDictionary, row.keyEnumerator().allSatisfy({ $0 is NSString }) else {
                    return .unavailable
                }
                metrics.rows += 1
                guard isTrue(row["AppliesOnLidClose"]), let type = activeLidAssertionType(row) else { continue }
                metrics.candidates += 1
                guard let owner = pid_t(exactly: pid) else { return .unavailable }
                if type == "DisplayWake", row[kIOPMAssertionNameKey] as? String == "com.apple.chimeOnAttach" {
                    let start = ContinuousTime.now()
                    let exempt = isPowerChime(owner)
                    metrics.chime += ContinuousTime.now() - start
                    if exempt { continue }
                }
                owners.insert(owner)
            }
        }
        return .observed(owners)
    }

    private static let chimeRequirement = try? ProcessCodeRequirement.allOf {
        ValidationCategory(.platform)
        SigningIdentifier("com.apple.PowerChime")
    }

    private static func isSystemPowerChime(_ pid: pid_t) -> Bool {
        guard let chimeRequirement else { return false }
        return SystemIdentity.matchesRunningCode(pid: pid, requirement: chimeRequirement)
    }

    private static func activeLidAssertionType(_ assertion: NSDictionary) -> String? {
        // These are the three assertion classes powerd counts for clamshell policy on Apple silicon.
        // Ordinary idle/display assertions and WindowServer's transient ProcessingHotPlug flag are independent.
        let effectiveType = assertion["AssertionTrueType"] ?? assertion[kIOPMAssertionTypeKey]
        // powerd defaults an omitted level to on. It can also list suspended requests whose level is still on.
        let level = assertion[kIOPMAssertionLevelKey] as? NSNumber
        guard let type = effectiveType as? String,
            ["UserIsActive", "DisplayWake", "PreventSystemSleep"].contains(type),
            level != NSNumber(value: kIOPMAssertionLevelOff),
            !isTrue(assertion["AssertionIsStateSuspended"])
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
