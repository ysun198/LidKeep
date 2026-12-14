// SPDX-FileCopyrightText: 2026 LidKeep contributors
// SPDX-License-Identifier: GPL-3.0-only

import Foundation

/// These values keep the integer wire format. Invalid raw values cannot enter
/// a command, a signed lease, a recovery admission or a snapshot.
public struct AutoClose: RawRepresentable, Hashable, Codable, Sendable {
    public let rawValue: Int
    public static let never = AutoClose(rawValue: 0)!

    public init?(rawValue: Int) {
        guard rawValue == 0 || KeepPolicy.validTimedMinutes(rawValue) else { return nil }
        self.rawValue = rawValue
    }
}

public struct BatteryStopPercent: RawRepresentable, Hashable, Codable, Sendable {
    public let rawValue: Int
    public static let minimum = BatteryStopPercent(rawValue: Configuration.batteryCutoff)!

    public init?(rawValue: Int) {
        guard KeepPolicy.batteryStopPercentRange.contains(rawValue) else { return nil }
        self.rawValue = rawValue
    }
}

public struct BatteryPolicy: Codable, Equatable, Sendable {
    public let allowsBattery: Bool
    public let stopPercent: BatteryStopPercent

    public init(allowsBattery: Bool, stopPercent: BatteryStopPercent = .minimum) {
        self.allowsBattery = allowsBattery
        self.stopPercent = stopPercent
    }
}

public struct SessionOptions: Codable, Equatable, Sendable {
    public let autoCloseMinutes: AutoClose
    public let battery: BatteryPolicy

    public init(autoCloseMinutes: AutoClose, battery: BatteryPolicy) {
        self.autoCloseMinutes = autoCloseMinutes
        self.battery = battery
    }
}

/// Only start may create a session. Policy and duration edits require an
/// existing, still-valid session and cannot be converted into a start by flags.
public enum EngineCommand: Codable, Equatable, Sendable {
    case start(SessionOptions)
    case updatePolicy(BatteryPolicy)
    case setDuration(minutes: AutoClose)
    case heartbeat, pause, status

    public var changesSession: Bool {
        switch self {
        case .start, .updatePolicy, .setDuration, .pause: return true
        case .heartbeat, .status: return false
        }
    }
}

/// One sleep-inclusive, boot-local deadline from the user action to the privileged write.
public struct ControlDeadline: Codable, Equatable, Sendable {
    public let expiresAt: TimeInterval

    public init(startingAt now: TimeInterval, within seconds: TimeInterval = Configuration.engineRequestTimeout) {
        expiresAt = now + seconds
    }

    public func isOpen(at now: TimeInterval) -> Bool {
        now.isFinite && now >= 0 && expiresAt.isFinite && now < expiresAt
            && expiresAt <= now + Configuration.engineRequestTimeout
    }
}

public struct EngineRequest: Codable, Sendable {
    /// A user gesture addresses one idle period or one session. Only observation
    /// and an explicit shutdown can operate without a prior observation.
    public enum Target: Codable, Equatable, Sendable {
        case idle(UUID)
        case session(String)
        case current
    }

    public let target: Target
    public let command: EngineCommand
    public let issuedAt: TimeInterval
    public let deadline: ControlDeadline

    /// Keep the v6 wire format, but validate the pair at both construction boundaries.
    /// A well-formed target can still be stale. Only the service can decide that.
    public struct InvalidTarget: Error {}

    public init(
        _ command: EngineCommand, target: Target, issuedAt: TimeInterval,
        within seconds: TimeInterval = Configuration.engineRequestTimeout
    ) throws {
        try self.init(
            command, target: target, issuedAt: issuedAt, deadline: .init(startingAt: issuedAt, within: seconds))
    }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            fields.decode(EngineCommand.self, forKey: .command), target: fields.decode(Target.self, forKey: .target),
            issuedAt: fields.decode(TimeInterval.self, forKey: .issuedAt),
            deadline: fields.decode(ControlDeadline.self, forKey: .deadline))
    }

    private init(_ command: EngineCommand, target: Target, issuedAt: TimeInterval, deadline: ControlDeadline) throws {
        switch (command, target) {
        case (.start, .idle), (.status, .current), (.heartbeat, .current), (.pause, .current): break
        case (.pause, .session(let id)), (.updatePolicy, .session(let id)), (.setDuration, .session(let id)):
            guard EngineLease.validGeneration(id) else { throw InvalidTarget() }
        default: throw InvalidTarget()
        }
        self.target = target
        self.command = command
        self.issuedAt = issuedAt
        self.deadline = deadline
    }

    public func applies(to observed: Target?) -> Bool {
        target == .current || target == observed
    }

    public func isOpen(at now: TimeInterval) -> Bool {
        issuedAt >= 0 && issuedAt <= now && deadline.isOpen(at: now)
            && deadline.expiresAt <= issuedAt + Configuration.engineRequestTimeout
    }
}

/// The signed Recovery RPC admits a particular contract and, when present, its exact journal entry.
public struct RecoveryAdmission: Codable, Sendable {
    // A peer that treats approval as commit must reject even the first arm.
    // Give the required lease a distinct wire key in both directions. Adding
    // only an optional edit ID would be silently ignored by a legacy peer.
    private enum CodingKeys: String, CodingKey {
        case lease = "proposedLease"
        case activationID, deadline, editID
    }

    public let lease: EngineLease
    public let activationID: UUID?
    public let deadline: ControlDeadline
    // An edit keeps both the session and the activation. Neither ID can
    // distinguish this approval from an earlier change to the same settings.
    package let editID: UUID?

    public init(lease: EngineLease, activationID: UUID?, deadline: ControlDeadline, editing: Bool = false) {
        self.lease = lease
        self.activationID = activationID
        self.deadline = deadline
        editID = editing ? UUID() : nil
    }
}
