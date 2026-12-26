import Foundation

/// Volatile permission for one active session. Disk never renews this duty.
public struct SessionProtection: Codable, Sendable {
    public let generation: String
    public let activationID: UUID
    public let bootID: String
    public let engine: ProcessIdentity
    package let startupDeadline: TimeInterval
    package let deadlines: Deadlines

    package init(
        lease: EngineLease, activationID: UUID, awakeNow: TimeInterval, continuousNow: TimeInterval,
        activationDeadline: ControlDeadline, recoveryDeadline: TimeInterval
    ) {
        generation = lease.generation
        self.activationID = activationID
        bootID = lease.bootID
        engine = lease.engine
        // Even before arming, the child cannot outlive the existing proof.
        deadlines = Deadlines(
            lease: lease, awakeNow: awakeNow, continuousNow: continuousNow,
            recoveryDeadline: min(recoveryDeadline, awakeNow + Configuration.recoveryTimeout))
        startupDeadline = min(deadlines.renewBefore, activationDeadline.expiresAt)
    }

    /// No activation lock or authority during cold launch and code validation.
    /// Both endpoints cap the subsequent reservation check at this absolute time.
    package func bindingDeadline(at now: TimeInterval) -> TimeInterval? {
        guard now.isFinite, now >= 0, startupDeadline > now,
            startupDeadline <= deadlines.renewBefore, deadlines.renewBefore <= now + Configuration.recoveryTimeout
        else { return nil }
        return min(startupDeadline, now + Configuration.watchdogBindingTimeout)
    }

    /// The watchdog can wait for an orderly handoff after expiry, but may
    /// never accept another renewal in that interval. Engine and client
    /// failure limits have no grace, even if another deadline is close.
    package struct Deadlines: Codable, Equatable, Sendable {
        package let renewBefore: TimeInterval
        package let restoreBy: TimeInterval

        package init(renewBefore: TimeInterval, restoreBy: TimeInterval) {
            self.renewBefore = renewBefore
            self.restoreBy = restoreBy
        }

        package init(
            lease: EngineLease, awakeNow: TimeInterval, continuousNow: TimeInterval, recoveryDeadline: TimeInterval
        ) {
            let failure =
                continuousNow
                + min(
                    Configuration.engineTimeout, lease.clientPulse + Configuration.clientTimeout - awakeNow)
            let policy = min(
                continuousNow + (recoveryDeadline - awakeNow), lease.timing.deadline ?? .infinity)
            renewBefore = min(failure, policy)
            restoreBy = min(failure, policy + Configuration.sessionStopGrace)
        }

        package func validated(at now: TimeInterval) -> Self? {
            guard now.isFinite, now >= 0, renewBefore.isFinite, restoreBy.isFinite,
                now < renewBefore, renewBefore <= restoreBy,
                restoreBy <= renewBefore + Configuration.sessionStopGrace,
                restoreBy <= now + Configuration.engineTimeout + 0.5
            else { return nil }
            let limit = now + Configuration.engineTimeout
            return Self(renewBefore: min(renewBefore, limit), restoreBy: min(restoreBy, limit))
        }

        package func accepting(_ next: Self, at now: TimeInterval) -> Self? {
            // Neither the binding handshake nor the restoration margin extends a proof.
            guard renewBefore.isFinite, now < renewBefore,
                next.renewBefore <= now + Configuration.recoveryTimeout
            else { return nil }
            return next.validated(at: now)
        }
    }
}
