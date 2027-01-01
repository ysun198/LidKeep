import Darwin
import LidKeepCore
import XCTest

@testable import LidKeepSystem

extension PowerSnapshotCache {
    @discardableResult
    func accept(_ value: PowerSample, sampledAt: TimeInterval) -> Bool {
        accept(PowerObservation(started: sampledAt, sample: value, consoleUID: getuid(), control: .unsettled))
    }
}

extension EngineController {
    @ServiceActor
    func execute(
        _ command: EngineCommand, sessionID: String, uid: UInt32, now: TimeInterval, consoleUID: UInt32?,
        observed: EngineRequest.Target? = nil
    ) throws -> EngineSnapshot {
        var result: Result<EngineSnapshot, Error>?
        let target: EngineRequest.Target =
            switch command {
            case .status, .heartbeat, .pause: observed ?? .current
            case .start, .setDuration, .updatePolicy: try XCTUnwrap(observed ?? controlTarget)
            }
        execute(
            try EngineRequest(command, target: target, issuedAt: controlTime(fallback: now)),
            sessionID: sessionID, uid: uid, now: now,
            consoleUID: { consoleUID }, isCurrent: { true }, reply: { result = $0 })
        return try XCTUnwrap(result, "This fixture must use immediate handshakes").get()
    }
}

final class FakePower: KeepAwakeApplying {
    var observationDeadline: TimeInterval = .infinity
    var queuedClose: TimeInterval?
    var value = PowerSample(onAC: true, batteryPercent: 80)
    var lidOverride = false
    var mutations: [Bool] = []
    var failDisable = false
    var failEnableAfterApplying = false
    var sleepRequests = 0
    var failSleepRequest = false
    var beforeSleepRequest: (@ServiceActor () -> Void)?
    func sample() -> PowerSample { value }
    var onControlRead: (@ServiceActor () -> Void)?
    func readSleepDisabled() -> Bool? {
        onControlRead?()
        return value.sleepDisabled
    }
    var beforeEnable: (@ServiceActor () throws -> Void)?
    var afterIntent: (@ServiceActor () -> Void)?
    var afterMutation: (@ServiceActor (Bool) -> Void)?
    var onRefresh: (@ServiceActor () -> Void)?
    func refreshSample() -> PowerSample {
        onRefresh?()
        return sample()
    }
    var onObserve: (@ServiceActor (TimeInterval, @escaping @ServiceActor @Sendable (Bool?) -> Void) -> Void)?
    func observeSleepSetting(after delay: TimeInterval, _ reply: @escaping @ServiceActor @Sendable (Bool?) -> Void) {
        if let onObserve { onObserve(delay, reply) } else { reply(value.sleepDisabled) }
    }
    func enableKeepAwake(beforeWrite: () throws -> Void) throws {
        try beforeEnable?()
        try beforeWrite()
        afterIntent?()
        try set(true)
    }
    func restoreSleep() throws { try set(false) }
    private func set(_ disabled: Bool) throws {
        if disabled || lidOverride != disabled { mutations.append(disabled) }
        if !disabled && failDisable { throw ServiceError("simulated restoration failure") }
        lidOverride = disabled
        value.sleepDisabled = disabled
        afterMutation?(disabled)
        if disabled && failEnableAfterApplying { throw ServiceError("simulated confirmation failure") }
    }
    var permitsControl: (AwakeInterval?) -> Bool = { _ in true }
    func allowsControl(since interval: AwakeInterval?) -> Bool { permitsControl(interval) }
    var beforePreparation: (() throws -> Void)?
    var onRecheck: () throws -> Bool = { true }
    var onClose: () -> Void = {}

    func prepareLidSleep() throws -> PreparedLidSleep? {
        try beforePreparation?()
        return PreparedLidSleep(recheck: onRecheck, submit: submitSleep, close: onClose)
    }

    private func submitSleep() throws {
        beforeSleepRequest?()
        sleepRequests += 1
        if failSleepRequest { throw ServiceError("simulated lid sleep failure") }
    }
}

final class FakeSessionGuard: SessionGuarding {
    var isRunning = true
    var failRenew = false
    var beforeRenew: (@ServiceActor (SessionProtection.Deadlines) -> Void)?
    var failDisarm = false
    var beforeReady: (@ServiceActor () throws -> Void)?
    var deliverReady: (@ServiceActor (@escaping @ServiceActor @Sendable (Result<Void, Error>) -> Void) -> Void)?
    private(set) var renewals: [SessionProtection.Deadlines] = []
    var lastGrant: SessionProtection.Deadlines? { renewals.last }
    func confirmReady(_ completion: @escaping @ServiceActor @Sendable (Result<Void, Error>) -> Void) {
        if let deliverReady { deliverReady(completion) } else { completion(Result { try beforeReady?() }) }
    }
    func renew(_ deadlines: SessionProtection.Deadlines, request: TimeInterval?) throws {
        if failRenew { throw ServiceError("simulated guardian renewal failure") }
        beforeRenew?(deadlines)
        renewals.append(deadlines)
    }
    var beforeDisarm: (@ServiceActor () throws -> Void)?
    func disarm() throws {
        if failDisarm { throw ServiceError("simulated guardian acknowledgement failure") }
        try beforeDisarm?()
        isRunning = false
    }
}

@ServiceActor
final class TestRecoveryHealth {
    var pulse: RecoveryPulse?
    var connected = true
    var awaitReadiness: ((@escaping @ServiceActor (Bool) -> Void) -> Void)?
    var beforeArm: (() -> Void)?
    var deliverArm: ((RecoveryAdmission, @escaping EngineController.AuthorizationReply) -> Void)?

    /// Countdown tests advance continuous time independently of awake uptime.
    /// Simulate ongoing power coverage without changing the identity proof.
    func confirmPower(at time: TimeInterval) throws {
        var current = try XCTUnwrap(pulse)
        current.power = PowerWindow(deadline: time + Configuration.powerObservationTimeout)
        pulse = current
    }
}

@ServiceActor
final class GuardFactory {
    var created: [FakeSessionGuard] = []
    var onReady: (@ServiceActor () throws -> Void)?
    var onDisarm: (@ServiceActor () throws -> Void)?
    var deliverReady: (@ServiceActor (@escaping @ServiceActor @Sendable (Result<Void, Error>) -> Void) -> Void)?
    func make() -> FakeSessionGuard {
        let guardian = FakeSessionGuard()
        guardian.beforeReady = onReady
        guardian.beforeDisarm = onDisarm
        guardian.deliverReady = deliverReady
        created.append(guardian)
        return guardian
    }
}

/// Engine and Recovery read their own telemetry and share one simulated kernel switch.
@ServiceActor
final class IndependentPowerView: SleepRestoring {
    var reading = PowerSample(onAC: true, batteryPercent: 80)
    private let switchIO: FakePower
    init(_ switchIO: FakePower) { self.switchIO = switchIO }
    func sample() -> PowerSample {
        var reading = reading
        reading.sleepDisabled = switchIO.readSleepDisabled()
        return reading
    }
    func readSleepDisabled() -> Bool? { switchIO.readSleepDisabled() }
    func restoreSleep() throws { try switchIO.restoreSleep() }
    func allowsControl(since interval: AwakeInterval?) -> Bool { switchIO.allowsControl(since: interval) }
    func prepareLidSleep() throws -> PreparedLidSleep? { try switchIO.prepareLidSleep() }
}

@ServiceActor
final class Harness {
    let folder: URL
    let store: RootStore
    let recoveryStore: RootStore
    let power = FakePower()
    let health = TestRecoveryHealth()
    let guardians = GuardFactory()
    let clock: (() -> TimeInterval)?
    let continuousClock: (() -> TimeInterval)?
    let engine: EngineController
    let recovery: RecoveryController
    let recoveryPower: IndependentPowerView?
    let uid = UInt32(getuid())
    // Deferred callbacks may outlive the submission. The identity provider
    // needs only the simulated UID and must never own the test environment.
    var consoleUser: @ServiceActor () -> UInt32? { { [uid] in uid } }

    init(
        clock: (() -> TimeInterval)? = nil, continuousClock: (() -> TimeInterval)? = nil,
        folderID: UUID = UUID(),
        independentRecoveryPower: Bool = false,
        clientIsCurrent: @escaping (String, UInt32) -> Bool = { _, _ in true },
        powerAllowsControl: @escaping () -> Bool = { true },
        stopWriter: @escaping (ProcessIdentity) throws -> Void = StalledEngineRecovery.stopWriter
    ) throws {
        self.clock = clock
        self.continuousClock = continuousClock
        power.permitsControl = { _ in powerAllowsControl() }
        folder = Self.directory(for: folderID)
        store = try RootStore(directory: folder, owner: getuid())
        recoveryPower = independentRecoveryPower ? IndependentPowerView(power) : nil
        let health = self.health
        // Workers share disk and locks, never a process-local fallback or diagnostics cache.
        recoveryStore = try RootStore(directory: folder, owner: getuid())
        recovery = RecoveryController(
            store: recoveryStore, power: recoveryPower ?? power, bootID: "boot-A", clock: clock,
            continuousClock: continuousClock, stopWriter: stopWriter)
        let recovery = self.recovery
        let uid = self.uid
        let guardians = self.guardians
        engine = EngineController(
            store: store, power: power, bootID: "boot-A", clock: clock,
            continuousClock: continuousClock, clientIsCurrent: clientIsCurrent, clientIsAttached: { _, _ in true },
            recoveryPulse: { health.pulse },
            recoveryConnected: { health.connected },
            prepareStart: { _, reply in
                if let wait = health.awaitReadiness { wait(reply) } else { reply(true) }
            },
            revokeRecovery: { recovery.revoke($0, reason: $1) },
            armRecovery: { admission, reply in
                if let deliverArm = health.deliverArm {
                    deliverArm(admission, reply)
                    return
                }
                health.beforeArm?()
                reply(
                    Result {
                        try recovery.authorize(admission, now: clock?() ?? admission.lease.enginePulse, consoleUID: uid)
                    })
            },
            makeSessionGuardian: { _ in guardians.make() })
        try recovery.start()
        try engine.start()
        try pulse(100)
    }
    deinit { try? FileManager.default.removeItem(at: folder) }

    nonisolated static func directory(for id: UUID) -> URL {
        let root =
            ProcessInfo.processInfo.environment["LIDKEEP_TEST_ROOT"].map {
                URL(fileURLWithPath: $0, isDirectory: true)
            } ?? FileManager.default.temporaryDirectory
        return root.appendingPathComponent("LidKeep-test-\(id.uuidString)")
    }
    func pulse(_ time: Double) throws {
        if let active = engine.renewableLease {
            try? recovery.receiveHeartbeat(active, now: clock?() ?? time, consoleUID: uid)
        }
        try recovery.sweep(now: time, consoleUID: uid)
        health.pulse = RecoveryPulse(
            bootID: "boot-A", uptime: clock?() ?? time, desktopAllowsControl: true,
            revocation: recovery.revocation,
            instanceID: recovery.instanceID,
            powerDeadline: (continuousClock?() ?? clock?() ?? time) + Configuration.powerObservationTimeout)
    }
    @discardableResult func enable(_ mode: KeepMode = .automatic, at time: Double = 100, minutes: Int = 30) throws
        -> EngineSnapshot
    {
        try engine.execute(
            .start(
                SessionOptions(
                    autoCloseMinutes: try XCTUnwrap(AutoClose(rawValue: mode == .timed ? minutes : 0)),
                    battery: BatteryPolicy(allowsBattery: mode == .timed, stopPercent: .minimum))),
            sessionID: "app-A", uid: uid, now: time, consoleUID: uid)
    }
    func owned() throws -> String? { try store.withLock { try store.ownership() } }

    func admission(for lease: EngineLease, at now: TimeInterval) throws -> RecoveryAdmission {
        let journal = try store.switchJournal()
        let deadline = ControlDeadline(startingAt: continuousClock?() ?? clock?() ?? now)
        return RecoveryAdmission(
            lease: lease, activationID: journal?.duty.activationID,
            deadline: journal?.stage == .reserved ? journal?.deadline ?? deadline : deadline,
            editing: recovery.activeLease?.authorizes(lease) == false)
    }

    func arm(_ lease: EngineLease, at now: TimeInterval) throws {
        _ = try recovery.authorize(admission(for: lease, at: now), now: now, consoleUID: uid)
    }
}
