// SPDX-FileCopyrightText: 2026 LidKeep contributors
// SPDX-License-Identifier: GPL-3.0-only

import Foundation

/// Volatile permission for one active session. Disk never renews this duty.
public struct SessionProtection: Codable, Sendable {
    public let generation: String
    public let activationID: UUID
    public let bootID: String
    public let engine: ProcessIdentity
    public let readyBy: TimeInterval
    public let expiresAt: TimeInterval

    public init(
        lease: EngineLease, activationID: UUID, awakeNow: TimeInterval, continuousNow: TimeInterval,
        activationDeadline: ControlDeadline? = nil
    ) {
        generation = lease.generation
        self.activationID = activationID
        bootID = lease.bootID
        engine = lease.engine
        // The bootstrap span only covers arming. Engine renews with a signed
        // Recovery deadline before the switch can be enabled.
        expiresAt = Self.expiry(
            lease: lease, awakeNow: awakeNow, continuousNow: continuousNow,
            recoveryDeadline: awakeNow + Configuration.engineTimeout)
        readyBy = min(
            continuousNow + Configuration.recoveryRequestTimeout, expiresAt,
            activationDeadline?.expiresAt ?? .infinity)
    }

    public static func renewedDeadline(_ proposed: TimeInterval, replacing current: TimeInterval, at now: TimeInterval)
        -> TimeInterval?
    {
        guard now.isFinite, now >= 0, current.isFinite, now < current, proposed.isFinite,
            proposed > now, proposed <= now + Configuration.engineTimeout + 0.5
        else { return nil }
        return min(proposed, now + Configuration.engineTimeout)
    }

    public static func expiry(
        lease: EngineLease, awakeNow: TimeInterval, continuousNow: TimeInterval, recoveryDeadline: TimeInterval
    ) -> TimeInterval {
        min(
            continuousNow + Configuration.engineTimeout,
            continuousNow + lease.clientPulse + Configuration.clientTimeout - awakeNow,
            continuousNow + recoveryDeadline - awakeNow + Configuration.sessionStopGrace,
            lease.timing.deadline.map { $0 + Configuration.sessionStopGrace } ?? .infinity)
    }
}
