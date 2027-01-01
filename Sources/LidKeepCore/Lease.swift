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

    /// An admission and independent progress can cross in transit. Callers
    /// verify the session first. Progress never carries a change of policy.
    package mutating func includeProgress(from other: EngineLease) {
        enginePulse = max(enginePulse, other.enginePulse)
        clientPulse = max(clientPulse, other.clientPulse)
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

/// The same absolute deadline can mean silence or an unresolved observation.
/// Provenance changes the diagnosis only. It never grants additional time.
package struct PowerWindow: Sendable, Equatable {
    package let deadline: TimeInterval
    package let pending: Bool

    package init(deadline: TimeInterval, pending: Bool = false) {
        self.deadline = deadline
        self.pending = pending
    }

    package init(issued: TimeInterval, observation: TimeInterval) {
        let limit = issued + Configuration.powerObservationTimeout
        self.init(deadline: min(limit, observation), pending: observation <= limit)
    }

    package func limited(by other: PowerWindow) -> PowerWindow {
        if other.deadline == deadline { return pending ? self : other }
        return deadline < other.deadline ? self : other
    }

    /// Compare remaining durations, never timestamps from different clocks.
    package func expiration(
        verification: TimeInterval, awake: TimeInterval, continuous: TimeInterval,
        observation: TimeInterval = .infinity
    ) -> StopReason? {
        guard deadline.isFinite, verification.isFinite, awake.isFinite, continuous.isFinite, !observation.isNaN
        else { return .recoveryLost }
        let evidence = verification - awake
        let observed = min(observation, pending ? deadline : .infinity) - continuous
        let silence = deadline - continuous
        guard evidence > 0, observed > 0, silence > 0 else {
            return observed <= min(silence, evidence) ? .systemStateUnknown : .recoveryLost
        }
        return nil
    }
}

public struct RecoveryPulse: Sendable {
    public let bootID: String
    public package(set) var uptime: TimeInterval
    /// Absolute on the continuous clock, independent of awake-time verification.
    package var power: PowerWindow
    public var revocation: SessionRevocation?
    public let instanceID: String?
    public var desktopAllowsControl: Bool
    public init(
        bootID: String, uptime: TimeInterval, desktopAllowsControl: Bool, revocation: SessionRevocation? = nil,
        instanceID: String? = nil, powerDeadline: TimeInterval, powerPending: Bool = false
    ) {
        power = PowerWindow(deadline: powerDeadline, pending: powerPending)
        self.bootID = bootID
        self.uptime = uptime
        self.desktopAllowsControl = desktopAllowsControl
        self.revocation = revocation
        self.instanceID = instanceID
    }
}

/// Fixed opportunities measured from admission. A late read consumes the
/// current opportunity. Missed ticks are never queued or replayed.
package struct VerificationSchedule: Sendable {
    let origin: TimeInterval
    let interval: TimeInterval

    package init(armedAt start: TimeInterval, interval: TimeInterval = Configuration.verificationInterval) {
        origin = start
        self.interval = interval
    }

    package func next(after time: TimeInterval) -> TimeInterval {
        // Choose by comparison with a reconstructed boundary. The quotient
        // alone can place a timestamp just before a tick on the wrong side.
        let index = max(1, ((time - origin) / interval).rounded())
        let tick = origin + index * interval
        return tick > time ? tick : origin + (index + 1) * interval
    }
}

/// Independent observations, anchored at the start of each read. The oldest
/// of the two limits the grant. Arrival, retries and wall time never add time.
package struct SafetyEvidence: Sendable {
    package enum Source: CaseIterable { case engine, recovery }
    package private(set) var engine: TimeInterval
    package private(set) var recovery: TimeInterval

    package private(set) var confirmed: TimeInterval
    private let schedule: VerificationSchedule
    private let lifetime: TimeInterval

    package init(
        armedAt start: TimeInterval, interval: TimeInterval = Configuration.verificationInterval,
        lifetime: TimeInterval = Configuration.recoveryTimeout
    ) {
        self.lifetime = lifetime
        engine = start
        recovery = start
        confirmed = start
        schedule = VerificationSchedule(armedAt: start, interval: interval)
    }

    package var nextInspection: TimeInterval { schedule.next(after: engine) }
    package var expiresAt: TimeInterval { confirmed + lifetime }

    /// The caller fences the stream on revocation, edit or disconnect.
    /// A valid observation can be newer without moving the common deadline.
    package mutating func record(_ source: Source, started: TimeInterval, now: TimeInterval) -> Bool {
        guard now.isFinite, now < expiresAt, started <= now else { return false }
        switch source {
        case .engine:
            guard started > engine else { return false }
            engine = started
        case .recovery:
            guard started > recovery else { return false }
            recovery = started
        }
        // Keep both exact samples. A positive change smaller than one
        // scheduler tick can be folded into the next grant. Never round up,
        // defer the first grant or discard a whole late observation.
        let candidate = min(engine, recovery)
        if confirmed == schedule.origin || candidate >= confirmed + Configuration.schedulingResolution {
            confirmed = candidate
        }
        return true
    }
}

public enum LeaseRules {
    /// Both ends use this rule. A shorter power limit takes effect now.
    /// Coalesce a relaxation with the next inspection unless the existing
    /// power window would close first. No read or heartbeat is implied.
    package static func powerRefreshDelay(
        through: TimeInterval, candidate: TimeInterval, now: TimeInterval, proofRemaining: TimeInterval
    ) -> TimeInterval? {
        if candidate < through { return 0 }
        let remaining = through - now
        guard through < candidate, remaining < proofRemaining else { return nil }
        // Split a five-second observation window evenly between waiting for
        // the regular proof and delivering a standalone update under load.
        return remaining - Configuration.powerObservationTimeout / 2
    }

    public static func isFresh(_ pulse: TimeInterval, now: TimeInterval, timeout: TimeInterval) -> Bool {
        // Both endpoints read the same kernel clock. A future sample cannot
        // be a completed observation and must never add time to the grant.
        pulse >= 0 && pulse <= now && now.isFinite && now - pulse < timeout
    }

    public static func recoveryAlive(
        _ pulse: RecoveryPulse?, bootID: String, now: TimeInterval, continuousNow: TimeInterval
    ) -> Bool {
        recoveryFailure(pulse, bootID: bootID, now: now, continuousNow: continuousNow) == nil
    }

    package static func recoveryFailure(
        _ pulse: RecoveryPulse?, bootID: String, now: TimeInterval, continuousNow: TimeInterval,
        observation: TimeInterval = .infinity
    ) -> StopReason? {
        guard let pulse, pulse.bootID == bootID, pulse.uptime >= 0, pulse.uptime <= now, now.isFinite
        else { return .recoveryLost }
        return pulse.power.expiration(
            verification: pulse.uptime + Configuration.recoveryTimeout, awake: now,
            continuous: continuousNow, observation: observation)
    }

    /// Both services and the guardian use the same contract limits. Failure
    /// is on awake uptime, user timing on continuous time. An edit cannot
    /// release the earlier of the two until its commit.
    package struct Limits {
        let failure: TimeInterval
        let timing: TimeInterval

        package init(_ lease: EngineLease, previous: EngineLease?) {
            failure = min(
                min(lease.enginePulse, previous?.enginePulse ?? .infinity) + Configuration.engineTimeout,
                min(lease.clientPulse, previous?.clientPulse ?? .infinity) + Configuration.clientTimeout)
            timing = min(lease.timing.deadline ?? .infinity, previous?.timing.deadline ?? .infinity)
        }
    }

    public static func nextCheckDelay(
        for lease: EngineLease, previous: EngineLease? = nil, now: TimeInterval, continuousNow: TimeInterval
    ) -> TimeInterval {
        let limits = Limits(lease, previous: previous)
        return min(limits.failure - now, limits.timing - continuousNow)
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
