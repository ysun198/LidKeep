// SPDX-FileCopyrightText: 2026 LidKeep contributors
// SPDX-License-Identifier: GPL-3.0-only

import Foundation

public struct PowerSample: Codable, Equatable, Sendable {
    public var onAC: Bool
    public var batteryPercent: Int?
    public var lidClosed: Bool?
    public var sleepDisabled: Bool?
    public var thermal: ThermalPressure

    public init(
        onAC: Bool, batteryPercent: Int? = nil, lidClosed: Bool? = false,
        sleepDisabled: Bool? = false,
        thermal: ThermalPressure = .nominal
    ) {
        self.onAC = onAC
        self.batteryPercent = batteryPercent
        self.lidClosed = lidClosed
        self.sleepDisabled = sleepDisabled
        self.thermal = thermal
    }
}

/// Keep the diagnostic strings stable without admitting a running state
/// as a reason to terminate a session or revoke its lease.
public enum KeepDecision: Equatable, Sendable, RawRepresentable, Codable {
    case run
    case waitForAC
    case end(StopReason)

    public var keepAwake: Bool { self == .run }
    public var stopReason: StopReason? {
        if case .end(let reason) = self { return reason }
        return nil
    }
    public var endsSession: Bool { stopReason != nil }

    /// Changing a contract cannot revive an expired session. Retaining an
    /// existing override also requires both policies to allow it. A waiting
    /// session has no override and may apply under a new, independent claim.
    package func respecting(_ previous: KeepDecision?, retainingOverride: Bool) -> KeepDecision {
        if let previous, previous.endsSession { return previous }
        if retainingOverride, previous == .waitForAC, !endsSession { return .waitForAC }
        return self
    }

    /// Only for a still-owned write under the transaction lock. A loss
    /// precludes both continued use and automatic resumption after unplugging.
    package func checkingOverride(_ applied: Bool?) -> KeepDecision {
        guard !endsSession, let loss = KeepPolicy.lostControlReason(applied) else { return self }
        return .end(loss)
    }

    public var rawValue: String {
        switch self {
        case .run: "awake"
        case .waitForAC: "battery"
        case .end(let reason): reason.rawValue
        }
    }

    public init?(rawValue: String) {
        switch rawValue {
        case "awake": self = .run
        case "battery": self = .waitForAC
        default:
            guard let reason = StopReason(rawValue: rawValue) else { return nil }
            self = .end(reason)
        }
    }
}

public enum KeepPolicy {
    public static let batteryStopPercentRange = Configuration.batteryCutoff...99
    public static let timedMinutesRange = 1...Configuration.maximumTimedMinutes

    /// Only a live contract reaches policy evaluation. Paused is absence
    /// of a lease, and a countdown always carries its own validated deadline.
    public static func evaluate(
        timing: SessionTiming, battery: BatteryPolicy, sample: PowerSample, now: TimeInterval,
        clientAlive: Bool, recoveryAlive: Bool
    ) -> KeepDecision {
        guard clientAlive else { return .end(.clientLost) }
        guard recoveryAlive else { return .end(.recoveryLost) }
        guard now.isFinite, now >= 0 else { return .end(.waiting) }
        guard sample.thermal.rawValue < ThermalPressure.serious.rawValue else {
            return .end(.thermal)
        }
        guard sample.lidClosed != nil else { return .end(.systemStateUnknown) }
        if case .countdown(let timer) = timing, !(timer.startedAt..<timer.deadline).contains(now) {
            return .end(.timerExpired)
        }
        if !sample.onAC {
            guard let percent = sample.batteryPercent, (0...100).contains(percent) else {
                return .end(.powerUnavailable)
            }
            guard battery.allowsBattery else { return .waitForAC }
            guard percent > battery.stopPercent.rawValue else {
                return .end(.lowBattery)
            }
        }
        return .run
    }

    /// An applied session has exclusive use of the system switch for its duration.
    public static func lostControlReason(_ applied: Bool?) -> StopReason? {
        switch applied {
        case true?: nil
        case false?: .externalSetting
        case nil: .systemStateUnknown
        }
    }

    public static func validTimedMinutes(_ minutes: Int) -> Bool {
        timedMinutesRange.contains(minutes)
    }
}
