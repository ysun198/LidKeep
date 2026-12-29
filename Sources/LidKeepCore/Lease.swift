import Foundation

public struct EngineLease: Codable, Equatable, Sendable {
    // A new lease always mints its own UUID. Contract edits preserve it by value.
    // XPC and the recovery journal still use the original string representation.
    private let generationID: UUID
    public var generation: String { generationID.uuidString }

    private enum CodingKeys: String, CodingKey {
        case generationID = "generation"
        case issuedAt, bootID, sessionID, ownerUID, engine, enginePulse, clientPulse, timing, battery
    }

    /// A boot-scoped ordering shared by successive Engine process instances.
    public let issuedAt: UInt64
    public let bootID: String
    public let sessionID: String
    public let ownerUID: UInt32
    public let engine: ProcessIdentity
    public var enginePulse: TimeInterval
    public var clientPulse: TimeInterval
    public var timing: SessionTiming
    public var battery: BatteryPolicy

    public init(
        bootID: String, sessionID: String,
        ownerUID: UInt32, engine: ProcessIdentity, now: TimeInterval,
        timing: SessionTiming = .unlimited, battery: BatteryPolicy
    ) {
        generationID = UUID()
        self.issuedAt = DispatchTime.now().uptimeNanoseconds
        self.bootID = bootID
        self.sessionID = sessionID
        self.ownerUID = ownerUID
        self.engine = engine
        self.enginePulse = now
        self.clientPulse = now
        self.timing = timing
        self.battery = battery
    }

    /// Bounded text for observations and revocations, including historical identifiers.
    public static func validGeneration(_ value: String) -> Bool {
        !value.isEmpty && value.count <= 100
    }

    public func isSameSession(as other: EngineLease) -> Bool {
        generationID == other.generationID && issuedAt == other.issuedAt && bootID == other.bootID
            && sessionID == other.sessionID
            && ownerUID == other.ownerUID && engine == other.engine
    }

    /// Compare signed in-memory contracts; disk never authorizes active policy.
    public func authorizes(_ live: EngineLease) -> Bool {
        isSameSession(as: live) && timing == live.timing && battery == live.battery
    }
}

public struct SessionRevocation: Equatable, Sendable {
    public let generation: String
    public let reason: StopReason

    public init(generation: String, reason: StopReason) {
        self.generation = generation
        self.reason = reason
    }

    /// XPC transports two optional strings. They must describe one complete
    /// revocation or both be absent. Partial evidence is not a healthy pulse.
    public static func decode(generation: String?, reason: String?) throws -> Self? {
        if generation == nil && reason == nil { return nil }
        guard let generation, EngineLease.validGeneration(generation),
            let reason, let stop = StopReason(rawValue: reason)
        else {
            throw CocoaError(.coderInvalidValue)
        }
        return Self(generation: generation, reason: stop)
    }
}

public struct RecoveryPulse: Sendable {
    public let bootID: String
    public let uptime: TimeInterval
    public var revocation: SessionRevocation?
    public let instanceID: String?
    public var desktopAllowsControl: Bool
    public init(
        bootID: String, uptime: TimeInterval, desktopAllowsControl: Bool, revocation: SessionRevocation? = nil,
        instanceID: String? = nil
    ) {
        self.bootID = bootID
        self.uptime = uptime
        self.desktopAllowsControl = desktopAllowsControl
        self.revocation = revocation
        self.instanceID = instanceID
    }
}

/// A renewal spends the previous proof's remaining lifetime. Both peers use
/// the same boot's uptime, including when a queue runs its timer late.
package struct RecoveryRenewal: Codable, Sendable {
    package let lease: EngineLease
    package let instanceID: String
    package let previousUptime: TimeInterval

    package init?(lease: EngineLease, proof: RecoveryPulse?) {
        guard let proof, proof.bootID == lease.bootID, let id = proof.instanceID, !id.isEmpty,
            proof.desktopAllowsControl, proof.revocation?.generation != lease.generation
        else { return nil }
        self.lease = lease
        instanceID = id
        previousUptime = proof.uptime
    }

    package var expiresAt: TimeInterval { previousUptime + Configuration.recoveryTimeout }

    package func isOpen(at now: TimeInterval, instanceID: String) -> Bool {
        self.instanceID == instanceID && !instanceID.isEmpty
            && previousUptime >= 0 && previousUptime <= lease.enginePulse && lease.enginePulse <= now
            && now.isFinite && now < expiresAt
    }
}

/// Only chooses when to start work. It has no access to the proof or its expiry.
/// Keep a full proof window of faster checks after a slow cycle, even when
/// the OS did not deliver a memory pressure notification to this daemon.
package struct RenewalCadence {
    package static let slow: TimeInterval = 0.25
    private var earlyUntil: TimeInterval = 0

    package init() {}

    package func expedited(at anchor: TimeInterval) -> Bool {
        anchor < earlyUntil
    }

    package mutating func expedite(from now: TimeInterval) {
        earlyUntil = max(earlyUntil, now + Configuration.recoveryTimeout)
    }

    package mutating func observe(at now: TimeInterval, lateness: TimeInterval, roundTrip: TimeInterval) {
        if max(lateness, roundTrip) >= Self.slow { expedite(from: now) }
    }
}

public enum LeaseRules {
    package static func probeInterval(expedited: Bool) -> TimeInterval {
        let reserve = Configuration.recoverySchedulingMargin * (expedited ? 2 : 1)
        return Configuration.recoveryTimeout - Configuration.recoveryRequestTimeout - reserve
    }

    public static func nextRecoveryProbeDelay(
        pulse: RecoveryPulse?, lastAttempt: TimeInterval?,
        now: TimeInterval, expedited: Bool = false
    ) -> TimeInterval {
        // Spend less time idle under pressure. The retry floor and the
        // authority of the previous proof do not depend on this hint.
        let renewal = pulse.map { $0.uptime + probeInterval(expedited: expedited) } ?? now
        // Failed connections must not cause an immediate retry loop.
        let retry = lastAttempt.map { $0 + Configuration.recoverySchedulingMargin } ?? now
        return max(0, max(renewal, retry) - now)
    }

    public static func isFresh(_ pulse: TimeInterval, now: TimeInterval, timeout: TimeInterval) -> Bool {
        // Both endpoints read the same kernel clock. A future sample cannot
        // be a completed observation and must never add time to the grant.
        pulse >= 0 && pulse <= now && now.isFinite && now - pulse < timeout
    }

    public static func recoveryAlive(_ pulse: RecoveryPulse?, bootID: String, now: TimeInterval) -> Bool {
        guard let pulse, pulse.bootID == bootID else { return false }
        return isFresh(pulse.uptime, now: now, timeout: Configuration.recoveryTimeout)
    }

    /// Both workers must wake for the first limit in either contract.
    /// Compare remaining durations, never raw values from different clocks.
    public static func nextCheckDelay(
        for lease: EngineLease, previous: EngineLease? = nil, now: TimeInterval, continuousNow: TimeInterval
    ) -> TimeInterval {
        func delay(_ contract: EngineLease) -> TimeInterval {
            min(
                contract.clientPulse + Configuration.clientTimeout - now,
                contract.enginePulse + Configuration.engineTimeout - now,
                (contract.timing.deadline ?? .infinity) - continuousNow)
        }
        return min(delay(lease), previous.map(delay) ?? .infinity)
    }

    /// Until the edit commits, check both contracts with exactly one observation.
    package static func decision(
        for lease: EngineLease, previous: EngineLease?, retainingOverride: Bool,
        bootID: String, now: TimeInterval, continuousNow: TimeInterval,
        ownerUID: UInt32?, sample: PowerSample, recoveryAlive: Bool = true
    ) -> KeepDecision {
        func evaluate(_ contract: EngineLease) -> KeepDecision {
            decision(
                for: contract, bootID: bootID, now: now, continuousNow: continuousNow,
                ownerUID: ownerUID, sample: sample, recoveryAlive: recoveryAlive)
        }
        return evaluate(lease).respecting(previous.map(evaluate), retainingOverride: retainingOverride)
    }

    /// Both services judge the same contract, using their own clocks, power sample and console user.
    public static func decision(
        for lease: EngineLease, bootID: String, now: TimeInterval, continuousNow: TimeInterval,
        ownerUID: UInt32?, sample: PowerSample, recoveryAlive: Bool = true
    ) -> KeepDecision {
        guard lease.bootID == bootID, isFresh(lease.enginePulse, now: now, timeout: Configuration.engineTimeout)
        else { return .end(.engineLost) }
        return KeepPolicy.evaluate(
            timing: lease.timing, battery: lease.battery, sample: sample, now: continuousNow,
            clientAlive: ownerUID == lease.ownerUID
                && isFresh(lease.clientPulse, now: now, timeout: Configuration.clientTimeout),
            recoveryAlive: recoveryAlive)
    }
}
