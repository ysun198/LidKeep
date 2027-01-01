import Foundation

@objc public protocol EngineProtocol {
    func observe(lockOnClose: Bool)
    /// Passive diagnostics never acquire control or advance a heartbeat.
    func diagnostics(withReply reply: @escaping @Sendable (Data?, String?) -> Void)
    func request(_ command: Data, withReply reply: @escaping @Sendable (Data?, String?) -> Void)
}

@objc public protocol EngineEventsProtocol {
    func updated(_ snapshot: Data)
    func confirmLock(
        _ generation: String, before deadline: TimeInterval, withReply reply: @escaping @Sendable (Bool) -> Void)
}

/// App lifetime and removal of its two fixed services; it cannot enable power control.
@objc public protocol ApplicationLifetimeProtocol {
    func attach(allowsControl: Bool, revision: UInt64, withReply reply: @escaping @Sendable (Bool) -> Void)
    func removeInstallation(withReply reply: @escaping @Sendable (Bool) -> Void)
}

/// A busy reader or lock says nothing about the safety of a live session.
@objc public enum AdmissionOutcome: Int, Sendable {
    case rejected, unavailable, waiting, allowed
}

@objc public protocol RecoveryHealthProtocol: Sendable {
    func readiness(
        requestedAt: TimeInterval, revokedGeneration: String?, revokedReason: String?,
        withReply reply: @escaping @Sendable (String, String?, String?, String, Bool) -> Void)
    func admit(
        _ admission: Data, stream: String, requestedAt: TimeInterval,
        withReply reply: @escaping @Sendable (AdmissionOutcome, String, TimeInterval, Bool) -> Void)
    /// No reply. Neither direction waits for the other side to start its own check.
    func progress(_ stream: String, engine: TimeInterval, client: TimeInterval)
    func revoke(_ generation: String, reason: String, withReply reply: @escaping @Sendable (Bool) -> Void)
}

@objc public protocol RecoveryEventsProtocol {
    func evidence(
        _ stream: String, started: NSNumber?, completed: TimeInterval, powerDeadline: TimeInterval, powerPending: Bool,
        revoked: String?)
}

public struct EngineSnapshot: Codable, Equatable, Sendable {
    /// The wire carries one committed session, never a list of optional settings.
    /// Writer identity, authorization and pending edits stay inside the services.
    public struct Session: Codable, Equatable, Sendable {
        public let generation: String
        public let timing: SessionTiming
        public let battery: BatteryPolicy
        fileprivate let applied: Bool

        public init(generation: String, timing: SessionTiming, battery: BatteryPolicy, applied: Bool) {
            self.generation = generation
            self.timing = timing
            self.battery = battery
            self.applied = applied
        }
    }

    public var version: String = Configuration.version
    public var buildNumber: String? = Configuration.buildNumber
    public var protocolVersion: Int = Configuration.protocolVersion
    public enum Control: Codable, Equatable, Sendable {
        case idle(id: UUID)
        case running(session: Session)
        case transitioning

        public var target: EngineRequest.Target? {
            switch self {
            case .idle(let id): .idle(id)
            case .running(let session): .session(session.generation)
            case .transitioning: nil
            }
        }
    }

    public let control: Control
    /// Identifies the last edit committed in this run, even during and after
    /// restoration. Only the running control carries actual settings.
    package let committedEdit: UUID?
    public var session: Session? {
        if case .running(let session) = control { return session }
        return nil
    }
    public let reason: KeepDecision
    public var power: PowerSample
    /// Restoration can still own the switch after session permission has ended.
    public let ownsSleepSetting: Bool
    public var recoveryHealthy: Bool
    public var desktopAllowsControl: Bool?
    public var recoveryHeartbeatAge: TimeInterval?
    private var observedAt: TimeInterval
    public var lastStop: SessionStop?
    public var lastError: String?
    public var monitoring: MonitoringDiagnostics?

    public init(
        control: Control, observedAt: TimeInterval, reason: KeepDecision, power: PowerSample,
        ownsSleepSetting: Bool, recoveryHealthy: Bool, recoveryHeartbeatAge: TimeInterval? = nil,
        lastStop: SessionStop? = nil, lastError: String? = nil, committedEdit: UUID? = nil
    ) {
        self.control = control
        self.committedEdit = committedEdit
        self.observedAt = observedAt
        self.reason = reason
        self.power = power
        self.ownsSleepSetting = ownsSleepSetting
        self.recoveryHealthy = recoveryHealthy
        self.recoveryHeartbeatAge = recoveryHeartbeatAge
        self.lastStop = lastStop
        self.lastError = lastError
    }

    /// The legacy report calls both preparation and idle "paused". Only a
    /// settled idle state may acknowledge cleanup or admit a new session.
    public var isIdle: Bool {
        if case .idle = control { return !ownsSleepSetting }
        return false
    }

    public var mode: KeepMode { session?.timing.mode ?? .paused }
    public var sessionGeneration: String? { session?.generation }
    public var autoCloseMinutes: Int? { session?.timing.minutes }
    public var countdownDeadline: TimeInterval? { session?.timing.deadline }
    public var remainingSeconds: Int? { SessionTiming.remainingSeconds(until: countdownDeadline, at: observedAt) }
    public var keepAwakeApplied: Bool { session?.applied == true && ownsSleepSetting && power.sleepDisabled == true }

    /// A live override, independent of how the menu describes a transition.
    package var runningGeneration: String? {
        reason == .run && remainingSeconds != 0 && keepAwakeApplied ? sessionGeneration : nil
    }

    /// Time passing and counters alone must not generate notifications.
    public func hasSameContent(as previous: Self?) -> Bool {
        guard var previous else { return false }
        previous.observedAt = observedAt
        previous.recoveryHeartbeatAge = recoveryHeartbeatAge
        previous.monitoring = monitoring
        return self == previous
    }

    /// Preserve the flat fields of --status without accepting them as XPC inputs.
    public struct Report: Encodable {
        fileprivate let value: EngineSnapshot
        private enum CodingKeys: String, CodingKey {
            case session, mode, sessionGeneration, autoCloseMinutes, countdownDeadline, remainingSeconds
            case allowsBattery, batteryStopPercent, keepAwakeApplied
        }
        public func encode(to encoder: Encoder) throws {
            try value.encode(to: encoder)
            var fields = encoder.container(keyedBy: CodingKeys.self)
            try fields.encodeIfPresent(value.session, forKey: .session)
            try fields.encode(value.mode, forKey: .mode)
            try fields.encode(value.keepAwakeApplied, forKey: .keepAwakeApplied)
            try fields.encodeIfPresent(value.sessionGeneration, forKey: .sessionGeneration)
            try fields.encodeIfPresent(value.autoCloseMinutes, forKey: .autoCloseMinutes)
            try fields.encodeIfPresent(value.countdownDeadline, forKey: .countdownDeadline)
            try fields.encodeIfPresent(value.remainingSeconds, forKey: .remainingSeconds)
            try fields.encodeIfPresent(value.session?.battery.allowsBattery, forKey: .allowsBattery)
            try fields.encodeIfPresent(value.session?.battery.stopPercent, forKey: .batteryStopPercent)
        }
    }
    public var report: Report { Report(value: self) }
}

/// Orders observations within a service instance and carries read-only diagnostics.
public struct MonitoringDiagnostics: Codable, Equatable, Sendable {
    public var instance: String
    public var active: Bool
    public var powerReads: UInt64
    public var controlReads: UInt64?
    public var powerEvents: PowerEventDiagnostics?
    public var ownershipWrites: UInt64
    public var renewals: RenewalDiagnostics?
    public var guardianRequests: UInt64
    public var revision: UInt64
    public init(
        instance: String, active: Bool, powerReads: UInt64, ownershipWrites: UInt64, guardianRequests: UInt64,
        revision: UInt64 = 0, controlReads: UInt64? = nil
    ) {
        self.instance = instance
        self.active = active
        self.powerReads = powerReads
        self.ownershipWrites = ownershipWrites
        self.guardianRequests = guardianRequests
        self.revision = revision
        self.controlReads = controlReads
    }
}

/// Includes late responses that were discarded, never an authorization input.
public struct PowerEventDiagnostics: Codable, Equatable, Sendable {
    public var longestRead: TimeInterval = 0
    public var maxQueueDelay: TimeInterval?
    public var confirmations: UInt64 = 0
    public var expirations: UInt64 = 0
    public init() {}
}

/// Per session, retained across edits. Count measures common proof advances,
/// including those that leave a tighter, independent watchdog limit unchanged.
public struct RenewalDiagnostics: Codable, Equatable, Sendable {
    public var count: UInt64 = 0
    public var maxRecoveryCheck: TimeInterval = 0
    public var maxDelivery: TimeInterval = 0
    public var maxRecoveryGap: TimeInterval = 0
    public var maxProofGap: TimeInterval = 0
    public var maxTimerDelay: TimeInterval = 0
    public var maxQueueDelay: TimeInterval = 0
    public var maxProcessing: TimeInterval = 0
    public var minHeadroom: TimeInterval = Configuration.powerObservationTimeout

    public init() {}
}

/// One current production diagnostic, overwritten at the next session end.
public struct SessionStop: Codable, Equatable, Sendable {
    public var generation: String
    public var reason: StopReason
    public var timestamp: Date
    public var origin: String
    public var observedReason: StopReason?
    public var power: PowerSample

    public init(generation: String, reason: StopReason, origin: String, power: PowerSample) {
        self.generation = generation
        self.reason = reason
        timestamp = Date()
        self.origin = origin
        self.power = power
    }
}
