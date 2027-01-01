import Darwin
import Foundation
import LidKeepCore
import OSLog

/// Methods are confined to the engine's serial queue. Engine and Recovery
/// share a transaction lock; the watchdog also excludes new activations.
@ServiceActor
public final class EngineController {
    public typealias Reply = @ServiceActor (Result<EngineSnapshot, Error>) -> Void
    typealias AuthorizationReply = @ServiceActor @Sendable (Result<Bool, Error>) -> Void
    private let store: RootStore
    private let power: KeepAwakeApplying
    private let bootID: String
    private var restoration: SleepRestoration {
        SleepRestoration(store: store, power: power, bootID: bootID)
    }
    private let clock: (() -> TimeInterval)?
    private let continuousClock: (() -> TimeInterval)?
    private let clientIsCurrent: (String, UInt32) -> Bool
    private let clientIsAttached: (String, UInt32) -> Bool
    private let recoveryPulse: () -> RecoveryPulse?
    private let recoveryConnected: () -> Bool
    private let prepareStart: (@escaping @ServiceActor () -> Bool, @escaping @ServiceActor (Bool) -> Void) -> Void
    private let revokeRecovery: (String, StopReason) -> Void
    private let armRecovery: (RecoveryAdmission, @escaping AuthorizationReply) -> Void
    private let makeSessionGuardian: (SessionProtection) throws -> SessionGuarding
    private let logger = Logger(subsystem: Configuration.appID, category: "policy")
    private var reason: KeepDecision = .end(.paused)
    private var lastError: String?
    private var pendingStop: SessionStop?
    private var committedEdit: UUID?
    private struct Session {
        let lease: EngineLease
        let recoveryInstanceID: String?
    }
    private struct RestorationDuty {
        let switchDuty: RootStore.SwitchDuty?
        let guardian: SessionGuarding?
        var retryAfter: TimeInterval = Configuration.recoveryRetryInterval
        var completion: (deadline: ControlDeadline, reply: Reply)?
    }
    private final class Activation {
        var observationLimit: TimeInterval = .infinity
        var renewBefore: TimeInterval
        let generation: String
        let activationID: UUID
        let guardian: SessionGuarding

        init(_ permit: SessionProtection, guardian: SessionGuarding) {
            renewBefore = permit.deadlines.renewBefore
            generation = permit.generation
            activationID = permit.activationID
            self.guardian = guardian
        }

        var switchDuty: RootStore.SwitchDuty {
            .init(generation: generation, activationID: activationID)
        }

        var duty: RestorationDuty {
            RestorationDuty(switchDuty: switchDuty, guardian: guardian)
        }
    }
    private enum State {
        case idle(UUID = UUID())
        case opening(Opening)
        case waiting(Session)
        case preparing(Preparation)
        case active(Session, Activation)
        case restoring(RestorationDuty)
    }
    private var state: State = .idle()
    package struct LockChallenge: Equatable, Sendable {
        let id = UUID()
        package let generation: String
        package let deadline: TimeInterval
    }
    package var lockOnClose: @ServiceActor (String) -> Bool = { _ in false }
    package private(set) var lockChallenge: LockChallenge?
    private var acceptingSessions = true
    package var didChangeDeadline: (@ServiceActor () -> Void)?
    public var didFinishPreparation: (@ServiceActor (Result<EngineSnapshot, Error>) -> Void)?

    private struct RequestContext {
        let deadline: ControlDeadline
        let isCurrent: @ServiceActor () -> Bool
        let consoleUID: @ServiceActor () -> UInt32?
        let reply: Reply

        // Resolving a request can wait on the OS. Spend that time before
        // comparing the deadline, just as we do for the proof in decision().
        @ServiceActor func valid(at now: @autoclosure () -> TimeInterval) -> Bool {
            isCurrent() && deadline.isOpen(at: now())
        }
    }

    /// Only a user edit can replace a previously committed contract. Automatic
    /// reacquisition neither hides that contract nor owns a client reply.
    private enum Trigger {
        case automatic(deadline: ControlDeadline, consoleUID: UInt32?)
        case start(RequestContext)
        case edit(RequestContext, previous: EngineLease)

        var request: RequestContext? {
            switch self {
            case .automatic: nil
            case .start(let request), .edit(let request, _): request
            }
        }

        var previous: EngineLease? {
            if case .edit(_, let previous) = self { return previous }
            return nil
        }

        var deadline: ControlDeadline {
            switch self {
            case .automatic(let deadline, _): deadline
            case .start(let request), .edit(let request, _): request.deadline
            }
        }

        @ServiceActor func valid(at now: @autoclosure () -> TimeInterval) -> Bool {
            request?.valid(at: now()) ?? deadline.isOpen(at: now())
        }

        @ServiceActor func consoleUID() -> UInt32? {
            switch self {
            case .automatic(_, let uid): uid
            case .start(let request), .edit(let request, _): request.consoleUID()
            }
        }
    }

    private struct Opening {
        let id = UUID()
        let sessionID: String
        let context: RequestContext
    }

    // Staging yields a reservation. Only a confirmed watchdog can replace
    // that reservation with an Activation eligible for commit.
    private enum Actuation<Claim> {
        case waiting
        case acquiring(Claim)
        case applied(Activation)
    }

    @ServiceActor
    private final class Preparation {
        enum Phase {
            case staged(Actuation<SessionProtection>)
            case awaitingWatchdog(Activation)
            case awaitingRecovery(Actuation<Activation>)
            case confirming(Activation)
            case returning(RestorationDuty)
            case committing(Actuation<RestorationDuty>)

            // Finishing the handshake changes who owes the reply, not whether
            // the old policy still governs a physically applied override.
            var actuation: Actuation<RestorationDuty> {
                switch self {
                case .staged(.waiting), .awaitingRecovery(.waiting): .waiting
                case .staged(.acquiring(let permit)):
                    .acquiring(RestorationDuty(switchDuty: permit.switchDuty, guardian: nil))
                case .awaitingWatchdog(let pending), .awaitingRecovery(.acquiring(let pending)),
                    .confirming(let pending):
                    .acquiring(pending.duty)
                case .staged(.applied(let active)), .awaitingRecovery(.applied(let active)): .applied(active)
                case .returning(let duty): .acquiring(duty)
                case .committing(let actuation): actuation
                }
            }

            var duty: RestorationDuty {
                switch actuation {
                case .waiting: RestorationDuty(switchDuty: nil, guardian: nil)
                case .acquiring(let duty): duty
                case .applied(let active): active.duty
                }
            }
        }

        var session: Session
        var phase: Phase
        var submittedAt: TimeInterval?
        var observations = 0
        let admission: RecoveryAdmission
        var context: Trigger
        let requestedAt: TimeInterval
        let continuousAt: TimeInterval

        // Only an in-place proposal can be discarded without settling a
        // physical write. Starting and returning always keep their duties.
        var unchanged: State? {
            guard let old = context.previous else { return nil }
            let committed = Session(lease: old, recoveryInstanceID: session.recoveryInstanceID)
            switch phase {
            case .awaitingRecovery(.applied(let activation)): return .active(committed, activation)
            case .awaitingRecovery(.waiting): return .waiting(committed)
            default: return nil
            }
        }

        init(
            session: Session, actuation: Actuation<SessionProtection>, context: Trigger,
            requestedAt: TimeInterval, continuousAt: TimeInterval
        ) {
            self.session = session
            phase = .staged(actuation)
            admission = RecoveryAdmission(
                lease: session.lease, activationID: phase.duty.switchDuty?.activationID, deadline: context.deadline,
                editing: context.previous != nil)
            self.context = context
            self.requestedAt = requestedAt
            self.continuousAt = continuousAt
        }
    }
    private var opening: Opening? {
        if case .opening(let opening) = state { return opening }
        return nil
    }
    private var preparation: Preparation? {
        if case .preparing(let preparation) = state { return preparation }
        return nil
    }

    private var session: Session? {
        switch state {
        case .waiting(let session), .active(let session, _): return session
        case .preparing(let work): return work.session
        case .idle, .opening, .restoring: return nil
        }
    }
    private var lease: EngineLease? { session?.lease }
    private var priorLease: EngineLease? { preparation?.context.previous }
    private var owner: String? { opening?.sessionID ?? lease?.sessionID }
    private var restorationDuty: RestorationDuty {
        switch state {
        case .active(_, let activation): return activation.duty
        case .restoring(let duty): return duty
        case .preparing(let work): return work.phase.duty
        case .idle, .opening, .waiting: return RestorationDuty(switchDuty: nil, guardian: nil)
        }
    }
    private var returning: Bool {
        if case .returning = preparation?.phase { return true }
        return false
    }
    private var confirming: Activation? {
        if case .confirming(let activation) = preparation?.phase { return activation }
        return nil
    }
    private var appliedActivation: Activation? {
        if case .active(_, let activation) = state { return activation }
        if case .applied(let active) = preparation?.phase.actuation { return active }
        return nil
    }
    public var activeLease: EngineLease? { priorLease ?? lease }
    var isPreparing: Bool { preparation != nil }
    package var renewableLease: EngineLease? {
        guard let preparation else { return lease }
        return preparation.unchanged == nil ? nil : priorLease
    }
    public var hasWork: Bool {
        if case .idle = state { return false }
        return true
    }

    /// Only idle readers can ask for a new proof. During work, a lease-free
    /// probe would move the renewal deadline without renewing the contract.
    package func needsStatusProbe(now: TimeInterval) -> Bool {
        guard !hasWork else { return false }
        let proof = recoveryPulse()
        return !LeaseRules.recoveryAlive(proof, bootID: bootID, now: now, continuousNow: controlTime(fallback: now))
            || !LeaseRules.isFresh(proof?.uptime ?? -1, now: now, timeout: Configuration.verificationInterval)
    }

    private func updateLease(_ lease: EngineLease) throws {
        let updated = Session(
            lease: lease, recoveryInstanceID: session?.recoveryInstanceID ?? recoveryPulse()?.instanceID)
        switch state {
        case .idle, .waiting: state = .waiting(updated)
        case .preparing(let work):
            // Independent heartbeats can advance both copies. The proposal's
            // own timestamp must never count as an owner heartbeat.
            var proposed = work.session.lease
            if case .edit(let request, var old) = work.context {
                if lease.enginePulse > proposed.enginePulse { old.enginePulse = lease.enginePulse }
                if lease.clientPulse > proposed.clientPulse { old.clientPulse = lease.clientPulse }
                work.context = .edit(request, previous: old)
            }
            proposed.includeProgress(from: lease)
            work.session = Session(lease: proposed, recoveryInstanceID: updated.recoveryInstanceID)
        case .active(_, let activation): state = .active(updated, activation)
        case .opening, .restoring: throw ServiceError("操作未完成，请稍后重试。")
        }
    }

    /// Production entry point. No client can substitute clocks, grant its
    /// own Recovery approval or invoke the native writer through the cache.
    public convenience init(
        store: RootStore, power: PowerSnapshotCache, bootID: String, health: RecoveryHealthClient,
        clientIsCurrent: @escaping (String, UInt32) -> Bool,
        clientIsAttached: @escaping (String, UInt32) -> Bool
    ) {
        self.init(
            store: store, power: power, bootID: bootID,
            clock: { ProcessInfo.processInfo.systemUptime }, continuousClock: ContinuousTime.now,
            clientIsCurrent: clientIsCurrent, clientIsAttached: clientIsAttached,
            recoveryPulse: { health.pulse }, recoveryConnected: { health.isConnected },
            prepareStart: { current, reply in
                // Reserve the opening before yielding to the slow reader. A
                // concurrent pause can cancel it, another owner cannot steal it.
                power.preflight { ready in
                    guard ready != nil, current() else { return reply(false) }
                    health.prepareForStart(while: current, reply)
                }
            },
            revokeRecovery: { health.revoke($0, reason: $1) },
            armRecovery: { health.arm($0, reply: $1) })
    }

    // Only internal fixtures may substitute the two clocks or the handshakes.
    init(
        store: RootStore, power: KeepAwakeApplying, bootID: String,
        clock: (() -> TimeInterval)? = nil, continuousClock: (() -> TimeInterval)?,
        clientIsCurrent: @escaping (String, UInt32) -> Bool,
        clientIsAttached: ((String, UInt32) -> Bool)? = nil,
        recoveryPulse: @escaping () -> RecoveryPulse?,
        recoveryConnected: @escaping () -> Bool = { true },
        prepareStart:
            @escaping (
                @escaping @ServiceActor () -> Bool, @escaping @ServiceActor (Bool) -> Void
            ) -> Void = { _, complete in complete(true) },
        revokeRecovery: @escaping (String, StopReason) -> Void,
        armRecovery: @escaping (RecoveryAdmission, @escaping AuthorizationReply) -> Void,
        makeSessionGuardian: @escaping (SessionProtection) throws -> SessionGuarding = { try SessionGuardian($0) }
    ) {
        self.store = store
        self.power = power
        self.bootID = bootID
        self.clock = clock
        self.continuousClock = continuousClock
        self.clientIsCurrent = clientIsCurrent
        self.clientIsAttached = clientIsAttached ?? clientIsCurrent
        self.recoveryPulse = { recoveryConnected() ? recoveryPulse() : nil }
        self.recoveryConnected = recoveryConnected
        self.prepareStart = prepareStart
        self.revokeRecovery = revokeRecovery
        self.armRecovery = armRecovery
        self.makeSessionGuardian = makeSessionGuardian
    }

    public func start() throws {
        try withControlLock {
            if let duty = try store.switchDuty() {
                beginRestoration(
                    reason: store.stopReason(for: duty.generation) ?? .engineLost,
                    recovering: RestorationDuty(switchDuty: duty, guardian: nil))
                // A previous process may already have withdrawn the setting.
                // Serve only restoration until the original journal is settled.
                do { try restoreLocked() } catch is SleepRestoration.Pending { return }
            } else {
                try restoration.finish()
                state = .idle()
                // A previous session's stop remains diagnostic history, not
                // the live state of this healthy, idle engine connection.
                reason = .end(.paused)
            }
        }
    }

    package func execute(
        _ request: EngineRequest, sessionID: String, uid: UInt32, now: TimeInterval,
        observedEdit: PowerObservation? = nil,
        consoleUID: @escaping @ServiceActor () -> UInt32?,
        isCurrent: @escaping @ServiceActor () -> Bool, reply: @escaping Reply
    ) {
        let context = RequestContext(
            deadline: request.deadline, isCurrent: isCurrent, consoleUID: consoleUID, reply: reply)
        do {
            if request.command.changesSession {
                try requireOwner(sessionID)
                // Compare on the serial executor, before touching the journal or
                // beginning admission. A delayed request cannot inherit a new owner.
                guard request.applies(to: controlTarget) else {
                    throw ServiceError("操作已过期，请重试。")
                }
            }
            if let event = observedEdit {
                switch request.command {
                case .setDuration, .updatePolicy: break
                default: throw ServiceError("运行命令无效。")
                }
                guard event.consoleUID == uid, clientIsAttached(sessionID, uid),
                    event.started >= request.issuedAt,
                    LeaseRules.isFresh(
                        event.started, now: controlTime(fallback: now),
                        timeout: Configuration.powerObservationTimeout)
                else { throw ServiceError("当前用户会话已改变。") }
            } else if uid != consoleUID() || !clientIsCurrent(sessionID, uid) {
                throw ServiceError("当前用户会话已改变。")
            }
            guard isCurrent(), power.allowsControl, request.isOpen(at: controlTime(fallback: now)) else {
                throw ServiceError("操作未完成，请稍后重试。")
            }
            switch request.command {
            case .status:
                reply(.success(try reconciledStatus(now: now, consoleUID: consoleUID())))
            case .heartbeat:
                reply(.success(try heartbeat(sessionID: sessionID, now: now, consoleUID: consoleUID())))
            case .pause:
                do { reply(.success(try pause(sessionID: sessionID, now: now))) } catch let pending
                    as SleepRestoration.Pending
                {
                    afterReturn(pending, before: context.deadline, complete: reply)
                }
            case .start(let options):
                try beginOpening(options, sessionID: sessionID, uid: uid, now: now, context: context)
            case .updatePolicy(let policy):
                try submit(
                    .edit(.battery(policy)), sessionID: sessionID, now: now, context: context, observed: observedEdit)
            case .setDuration(let minutes):
                try submit(
                    .edit(.duration(minutes)), sessionID: sessionID, now: now, context: context, observed: observedEdit)
            }
        } catch { reply(.failure(error)) }
    }

    /// One outstanding response may follow the return. The service's
    /// existing retry clock drives it, independently of the caller's life.
    private func afterReturn(
        _ pending: SleepRestoration.Pending, before deadline: ControlDeadline, complete: @escaping Reply
    ) {
        guard case .restoring(var duty) = state, duty.switchDuty == pending.duty, duty.completion == nil else {
            return complete(.failure(pending))
        }
        duty.completion = (deadline, complete)
        state = .restoring(duty)
        didChangeDeadline?()
    }

    private func beginOpening(
        _ options: SessionOptions, sessionID: String, uid: UInt32, now: TimeInterval, context: RequestContext
    ) throws {
        try requireMutationOwner(sessionID)
        // The request matched this exact idle interval on this executor.
        let attempt = Opening(sessionID: sessionID, context: context)
        committedEdit = nil
        state = .opening(attempt)
        let isPending: @ServiceActor () -> Bool = { [weak self] in
            guard let self, self.opening?.id == attempt.id else { return false }
            return context.consoleUID() == uid && self.clientIsCurrent(sessionID, uid)
                && self.power.allowsControl && context.valid(at: self.continuousClock?() ?? now)
        }
        prepareStart(isPending) { [weak self] ready in
            guard let self, self.opening?.id == attempt.id else { return }
            let current = isPending()
            self.state = .idle()
            guard ready, current else {
                context.reply(.failure(ServiceError("保护服务尚未准备好，请稍后重试。")))
                return
            }
            do {
                try self.submit(.start(options, uid: uid), sessionID: sessionID, now: now, context: context)
            } catch { context.reply(.failure(error)) }
        }
    }

    private func requireOwner(_ sessionID: String) throws {
        if let owner, owner != sessionID { throw ServiceError("另一个 LidKeep 正在运行，请先关闭它。") }
    }

    private func requireMutationOwner(_ sessionID: String) throws {
        guard acceptingSessions else { throw ServiceError("安装位置已改变，请重新打开 LidKeep。") }
        try requireOwner(sessionID)
        guard opening == nil, preparation?.context.request == nil, !returning else {
            throw ServiceError("操作未完成，请稍后重试。")
        }
    }

    private enum Change {
        case start(SessionOptions, uid: UInt32)
        case edit(Edit)
        enum Edit {
            case battery(BatteryPolicy)
            case duration(AutoClose)
        }
    }

    private func submit(
        _ change: Change, sessionID: String, now: TimeInterval, context: RequestContext,
        observed: PowerObservation? = nil
    ) throws {
        let consoleUID = observed?.consoleUID ?? context.consoleUID()
        try requireMutationOwner(sessionID)
        guard power.allowsControl, context.valid(at: continuousClock?() ?? now) else {
            throw ServiceError("操作未完成，请稍后重试。")
        }
        // While a contract is renewable, a contended edit can be refused
        // without touching the existing session. Never wait behind Recovery.
        let budget = renewableLease == nil ? lockBudget(for: context.deadline, fallback: now) : 0
        let snapshot: EngineSnapshot? = try withControlLock(timeout: budget) {
            let current = context.isCurrent()
            let (now, continuousNow) = readClocks(fallback: now)
            guard current, power.allowsControl, context.deadline.isOpen(at: continuousNow) else {
                return try snapshotLocked(now: now)
            }
            // Only automatic acquisition can yield to an already admitted user edit.
            if preparation != nil {
                try releaseForWaitingLocked()
                guard !returning else { return try snapshotLocked(now: now) }
            }
            // An applied edit neither claims nor releases ownership here.
            // Evaluate the old and proposed contracts together against ONE
            // fresh observation below, before asking Recovery for approval.
            if appliedActivation == nil {
                try reconcileLocked(now: now, consoleUID: consoleUID, allowPreparation: false)
            }
            func timing(_ minutes: AutoClose) throws -> SessionTiming {
                guard let timing = SessionTiming(minutes: minutes.rawValue, startingAt: continuousNow) else {
                    throw ServiceError("无法确认计时状态。")
                }
                return timing
            }
            let trigger: Trigger
            var updated: EngineLease
            switch change {
            case .start(let options, let uid):
                trigger = .start(context)
                updated = EngineLease(
                    bootID: bootID, sessionID: sessionID, ownerUID: uid,
                    engine: try SystemIdentity.currentProcess(), now: now,
                    timing: try timing(options.autoCloseMinutes), battery: options.battery)
            case .edit(let edit):
                guard let active = lease else { return try snapshotLocked(now: now) }
                updated = active
                switch edit {
                case .battery(let policy): updated.battery = policy
                case .duration(let minutes): updated.timing = try timing(minutes)
                }
                trigger = .edit(context, previous: active)
            }
            if appliedActivation == nil {
                let proof = recoveryPulse()
                guard LeaseRules.recoveryAlive(proof, bootID: bootID, now: now, continuousNow: continuousNow) else {
                    throw ServiceError("LidKeep 尚未准备好，请稍后再开启。")
                }
                guard proof?.desktopAllowsControl == true else { throw ServiceError("请先退出其他控制休眠的 App。") }
                if try store.ownership() == nil && power.sampleWithCurrentSleepSetting().sleepDisabled != false {
                    throw ServiceError("系统休眠已被其他工具关闭，或无法确认状态。请先恢复系统休眠。")
                }
            }
            updated.clientPulse = now
            updated.enginePulse = now
            try updateLease(updated)
            lastError = nil
            if let applied = appliedActivation, let observed, observed.confirms(applied.switchDuty),
                decision(
                    for: updated, previous: trigger.previous, sample: observed.sample, now: now,
                    continuousNow: continuousNow, consoleUID: consoleUID) == .run
            {
                // This changes only the in-memory proposal. Approval, the
                // durable commit and all effects retain their own checks.
                try prepareLocked(trigger, actuation: .applied(applied), now: now, continuousNow: continuousNow)
            } else {
                try reconcileLocked(now: now, consoleUID: consoleUID, request: trigger)
            }
            return preparation == nil ? try snapshotLocked(now: now) : nil
        }
        if let snapshot { context.reply(.success(snapshot)) }
        launchPreparation()
    }

    /// A read can race a pause, an edit or even a new activation in the same
    /// session. Carry the exact contract and duty across the read, never a
    /// mutable lease reference. An observation is not a Recovery proof.
    package struct ActiveRead: Sendable {
        fileprivate let duty: RootStore.SwitchDuty?
        fileprivate let contract: EngineLease
        fileprivate let received: TimeInterval

        package func matches(_ store: RootStore) -> Bool { store.observeSwitch().confirms(duty) }
    }

    package func beginActiveRead(now: TimeInterval) -> ActiveRead? {
        guard let contract = renewableLease else { return nil }
        return ActiveRead(duty: appliedActivation?.switchDuty, contract: contract, received: now)
    }

    package func isCurrent(_ read: ActiveRead) -> Bool {
        renewableLease?.authorizes(read.contract) == true && appliedActivation?.switchDuty == read.duty
    }

    package func supersedingStatus(
        for read: ActiveRead, observation: PowerObservation, lastStop: SessionStop?, now: TimeInterval
    ) throws -> EngineSnapshot? {
        guard observation.confirms(read.duty) else { return nil }
        return try finishActiveRead(
            read, heartbeatFrom: nil, consoleUID: observation.consoleUID, sample: observation.sample,
            lastStop: lastStop, now: now)
    }

    /// Pure observation except for the authenticated owner's pulse. In
    /// particular this can never start a write, renew a watchdog, or roll
    /// back a newer heartbeat. Ambiguity requires a locked reconciliation.
    package func finishActiveRead(
        _ read: ActiveRead, heartbeatFrom owner: String?, consoleUID: UInt32?, sample: PowerSample,
        lastStop: SessionStop?, now: TimeInterval
    ) throws -> EngineSnapshot? {
        let applied = read.duty != nil
        guard isCurrent(read), var active = renewableLease, sample.sleepDisabled == applied
        else { return nil }
        let (now, elapsed) = readClocks(fallback: now)
        guard read.received <= now,
            decision(
                for: lease ?? active, previous: priorLease, sample: sample, now: now, continuousNow: elapsed,
                consoleUID: consoleUID) == (applied ? .run : .waitForAC)
        else { return nil }
        if owner == active.sessionID, read.received > active.clientPulse {
            active.clientPulse = read.received
            try updateLease(active)
        }
        return snapshot(now: now, sample: sample, owned: applied, applied: applied, stop: lastStop)
    }

    public func heartbeat(sessionID: String, now: TimeInterval, consoleUID: UInt32?) throws -> EngineSnapshot {
        try reconciledStatus(now: now, consoleUID: consoleUID, heartbeatFrom: sessionID)
    }

    package func reconciledStatus(
        now: TimeInterval, consoleUID: UInt32?, heartbeatFrom sessionID: String? = nil
    ) throws -> EngineSnapshot {
        let snapshot = try withControlLock(timeout: renewableLease == nil ? 2 : 0) {
            let now = self.clock?() ?? now
            if let sessionID, let active = lease, active.sessionID == sessionID,
                LeaseRules.isFresh(active.clientPulse, now: now, timeout: Configuration.clientTimeout),
                LeaseRules.isFresh(active.enginePulse, now: now, timeout: Configuration.engineTimeout)
            {
                var updated = active
                updated.clientPulse = now
                try updateLease(updated)
            }
            try reconcileLocked(now: now, consoleUID: consoleUID)
            return try snapshotLocked(now: now)
        }
        guard case .staged = preparation?.phase else { return snapshot }
        launchPreparation()
        return try status(now: now)
    }

    /// A stable observation needs neither the transaction lock nor another
    /// read. It cannot advance any pulse. A veto retires this lease before I/O.
    package func observePower(_ event: PowerObservation, now: TimeInterval, lastStop: SessionStop?) throws
        -> EngineSnapshot?
    {
        guard let active = lease else { return nil }
        let duty = appliedActivation?.switchDuty
        // An edit leaves the previous contract visible. A matching observation
        // must not take the transaction lock while Recovery approves the edit.
        let settled = preparation.map { duty != nil && $0.context.valid(at: controlTime(fallback: now)) } ?? true
        let (awake, elapsed) = readClocks(fallback: now)
        let policy = decision(
            for: active, previous: priorLease, sample: event.sample, now: awake, continuousNow: elapsed,
            consoleUID: event.consoleUID)
        // Only Engine knows that the write actually completed. A matching
        // journal plus a lost override vetoes the grant before any lock.
        // A reservation or concurrent AC handoff still needs reconciliation.
        let plan =
            policy.keepAwake && duty != nil && event.control.confirms(duty)
            ? policy.checkingOverride(event.sample.sleepDisabled) : policy
        if let cause = plan.stopReason {
            return try stop(now: awake, reason: cause, lockTimeout: 0)
        }

        if settled, plan.keepAwake == (duty != nil), event.confirms(duty) {
            // Only a committed contract may release its observation cap.
            if case .active(_, let activation) = state, activation.observationLimit < power.observationDeadline {
                try renewSessionProtection()
            }
            return snapshot(now: awake, sample: event.sample, owned: duty != nil, applied: duty != nil, stop: lastStop)
        }
        // Only a transition or conflicting evidence needs the locked path.
        return try reconciledStatus(now: awake, consoleUID: event.consoleUID)
    }

    /// Once submitted, a physical close limits even an unconfirmed write.
    /// The App can answer the challenge only when it sees the active session.
    package func requireLock(closedAt: TimeInterval) throws -> LockChallenge? {
        guard let active = lease, appliedActivation != nil || confirming != nil else { return nil }
        let due = min(lockChallenge?.deadline ?? .infinity, closedAt + Configuration.lockConfirmationTimeout)
        if (continuousClock?() ?? closedAt) >= due {
            _ = try pause(sessionID: nil, now: clock?() ?? active.enginePulse, reason: .lockUnconfirmed)
            return nil
        }
        let check = LockChallenge(generation: active.generation, deadline: due)
        lockChallenge = check
        try renewSessionProtection()
        return confirming == nil ? check : nil
    }

    package func confirmLock(_ check: LockChallenge, at now: TimeInterval) throws {
        guard lockChallenge == check, now < check.deadline, lease?.generation == check.generation else { return }
        lockChallenge = nil
        try renewSessionProtection()
    }

    package func disableLock(for owner: String, at now: TimeInterval) throws {
        guard let check = lockChallenge, lease?.sessionID == owner else { return }
        try confirmLock(check, at: now)
    }

    public func tick(now: TimeInterval, consoleUID: UInt32?) throws {
        try withControlLock {
            try reconcileLocked(now: now, consoleUID: consoleUID)
        }
        launchPreparation()
    }

    private func renewSessionProtection(underLock: Bool = false, request: TimeInterval? = nil) throws {
        guard let activation = appliedActivation ?? confirming, let active = lease else { return }
        do {
            try renewWatchdog(activation, for: active, now: clock?() ?? active.enginePulse, request: request)
        } catch {
            let failure = error
            logger.error("Protection lost stage=watchdog error=\(error.localizedDescription, privacy: .public)")
            let now = clock?() ?? active.enginePulse
            let cause = LeaseRules.recoveryFailure(
                recoveryPulse(), bootID: bootID, now: now, continuousNow: controlTime(fallback: now),
                observation: power.observationDeadline)
            beginRestoration(reason: cause ?? .recoveryLost)
            if underLock {
                try restoreLocked(cause: failure)
            } else {
                try withControlLock(timeout: 0) { try restoreLocked(cause: failure) }
            }
            throw failure
        }
    }

    private var lockDeadline: TimeInterval {
        let requested = lockChallenge?.deadline ?? .infinity
        guard let closed = power.queuedClose, let active = lease, lockOnClose(active.sessionID) else {
            return requested
        }
        return min(requested, closed + Configuration.lockConfirmationTimeout)
    }

    /// A power-only message cannot update either heartbeat or issue a proof.
    package func refreshPowerLimit() throws {
        try renewSessionProtection()
    }

    /// Reservation, timer and watchdog use the same two clocks and cutoff.
    private func protectionDeadlines(
        for active: EngineLease, previous: EngineLease?, proof: RecoveryPulse,
        awake: TimeInterval, elapsed: TimeInterval, observation: TimeInterval
    ) -> SessionProtection.Deadlines {
        .init(
            lease: active, previous: previous, awakeNow: awake, continuousNow: elapsed,
            recoveryDeadline: proof.uptime + Configuration.recoveryTimeout,
            policyLimit: min(observation, proof.power.deadline, lockDeadline))
    }

    private func renewWatchdog(
        _ activation: Activation, for active: EngineLease, now: TimeInterval, request: TimeInterval? = nil
    ) throws {
        // Read continuous time first. Preemption between the two samples
        // may shorten the watchdog's budget, never lengthen it.
        let elapsed = continuousClock?() ?? now
        let awake = clock?() ?? now
        let guardian = activation.guardian
        guard guardian.isRunning, let proof = recoveryPulse(), proof.desktopAllowsControl,
            LeaseRules.recoveryAlive(proof, bootID: bootID, now: awake, continuousNow: elapsed),
            proof.revocation?.generation != active.generation
        else { throw ServiceError("独立保护已结束，已恢复休眠。") }
        let observation = power.observationDeadline
        let proposal = protectionDeadlines(
            for: active, previous: priorLease, proof: proof,
            awake: awake, elapsed: elapsed, observation: observation)
        // A confirming operation can only shorten the last grant. No new
        // heartbeat, notification or slow registry read can buy more time.
        if confirming != nil, proposal.renewBefore >= activation.renewBefore { return }
        try guardian.renew(proposal, request: request)
        activation.renewBefore = proposal.renewBefore
        activation.observationLimit = proposal.renewBefore == observation ? observation : .infinity
    }

    /// Advancing the common deadline is a policy event. Use the same decision as a
    /// transaction, including the old contract during edits. The production
    /// power source serves this read from its event-driven telemetry cache.
    @discardableResult
    public func advanceLiveness(now: TimeInterval, consoleUID: UInt32?, request: TimeInterval? = nil) throws -> Bool {
        guard var active = lease else { return false }
        let sample = power.sample()
        let cancelled = preparation.map { $0.unchanged == nil && !preparationIsCurrent($0) } ?? false
        let (now, elapsed) = readClocks(fallback: now)
        let plan = decision(
            for: active, previous: priorLease, sample: sample,
            now: now, continuousNow: elapsed, consoleUID: consoleUID)
        if let reason = plan.stopReason {
            _ = try pause(sessionID: nil, now: now, reason: reason)
            return true
        }
        if cancelled || (plan == .waitForAC && (appliedActivation != nil || confirming != nil)) {
            try tick(now: now, consoleUID: consoleUID)
            return true
        }
        guard renewableLease != nil else { return false }
        active.enginePulse = now
        try updateLease(active)
        try renewSessionProtection(request: request)
        return false
    }

    /// The timer may only withdraw permission. An expired deadline never
    /// needs another console, installation or system preference read.
    package func deadlineStop(now: TimeInterval, continuousNow: TimeInterval) -> StopReason? {
        guard let active = lease,
            let remaining = nextCheckDelay(now: now, continuousNow: continuousNow), remaining <= 0
        else { return nil }
        let plan = decision(
            for: active, previous: priorLease, sample: power.sample(), now: now,
            continuousNow: continuousNow, consoleUID: active.ownerUID)
        return plan.stopReason ?? (confirming != nil ? .systemStateUnknown : .paused)
    }

    public func nextCheckDelay(now: TimeInterval, continuousNow: TimeInterval) -> TimeInterval? {
        if let opening { return opening.context.deadline.expiresAt - continuousNow }
        if case .restoring(let duty) = state { return duty.retryAfter }
        guard let active = lease else { return nil }
        guard let proof = recoveryPulse() else { return 0 }
        let grant = protectionDeadlines(
            for: active, previous: priorLease, proof: proof,
            awake: now, elapsed: continuousNow, observation: power.observationDeadline)
        // An in-place edit has its own RPC timeout. It has no right to
        // replace the session's safety deadline.
        let deadline = preparation.flatMap { $0.unchanged == nil ? $0.admission.deadline : nil }
        return min(grant.renewBefore, confirming?.renewBefore ?? .infinity, deadline?.expiresAt ?? .infinity)
            - continuousNow
    }

    public func status(now: TimeInterval) throws -> EngineSnapshot {
        try withControlLock(timeout: renewableLease == nil ? 2 : 0) { try snapshotLocked(now: now) }
    }

    public func pause(sessionID: String?, now: TimeInterval, reason: StopReason = .paused) throws -> EngineSnapshot {
        if let sessionID { try requireOwner(sessionID) }
        return try stop(now: now, reason: reason, lockTimeout: 2)
    }

    package func stop(now: TimeInterval, reason: StopReason, lockTimeout: TimeInterval) throws -> EngineSnapshot {
        beginRestoration(reason: reason)
        return try withControlLock(timeout: lockTimeout) {
            try restoreLocked()
            lastError = nil
            return try snapshotLocked(now: now)
        }
    }

    @discardableResult
    public func disconnect(sessionID: String) -> Bool {
        guard owner == sessionID else { return false }
        beginRestoration(reason: .clientLost)
        do {
            try withControlLock { try restoreLocked() }
        } catch { lastError = error.localizedDescription }
        return true
    }

    public func retire() throws {
        acceptingSessions = false
        _ = try pause(sessionID: nil, now: clock?() ?? ProcessInfo.processInfo.systemUptime)
    }

    private func withControlLock<T>(timeout: TimeInterval = 2, _ operation: () throws -> T) throws -> T {
        try store.withLock(timeout: timeout) {
            do { return try operation() } catch let pending as SleepRestoration.Pending {
                throw pending
            } catch {
                // The transaction lock survives loss of the journal directory.
                // Revoke and restore using the in-memory duty before releasing it.
                if restorationDuty.switchDuty != nil {
                    beginRestoration(reason: .waiting)
                    let duty = restorationDuty
                    do {
                        if let switchDuty = duty.switchDuty {
                            try restoration.restorePower(for: switchDuty)
                        }
                        try duty.guardian?.disarm()
                        state = .restoring(RestorationDuty(switchDuty: duty.switchDuty, guardian: nil))
                    } catch { lastError = error.localizedDescription }
                }
                throw error
            }
        }
    }

    /// Removing the lease and cancelling its pending reply require no file lock.
    private func beginRestoration(reason: StopReason, recovering duty: RestorationDuty? = nil) {
        if duty == nil, case .restoring = state { return }
        let revoked = lease
        let reply =
            opening?.context.reply
            ?? preparation.flatMap { work in
                if case .committing = work.phase { return nil }
                return work.context.request?.reply
            }
        lockChallenge = nil
        state = .restoring(duty ?? restorationDuty)
        self.reason = .end(reason)
        let generation = revoked?.generation ?? restorationDuty.switchDuty?.generation
        if let revoked, reason == .recoveryLost || reason == .clientLost || reason == .systemStateUnknown {
            let now = clock?() ?? revoked.enginePulse
            let proof = recoveryPulse()
            let age = proof.map { now - $0.uptime } ?? -1
            logger.error(
                "lease-end generation=\(revoked.generation, privacy: .public) source=engine at=\(ContinuousTime.now(), privacy: .public) cause=\(reason.rawValue, privacy: .public) connected=\(self.recoveryConnected()) proofAge=\(age, privacy: .public) clientAge=\(now - revoked.clientPulse, privacy: .public) engineAge=\(now - revoked.enginePulse, privacy: .public)"
            )
        }
        if let generation { revokeRecovery(generation, reason) }
        if let generation, pendingStop?.generation != generation {
            // Capture the decision's telemetry. A new IOKit read for history
            // must not get in the way of actually restoring sleep.
            let sample = power.sample()
            pendingStop = SessionStop(generation: generation, reason: reason, origin: "engine", power: sample)
            if let revoked {
                if reason == .recoveryLost { store.noteRecoveryLoss(generation) }
                logger.notice(
                    "Session ended: \(reason.rawValue, privacy: .public); auto-close \(revoked.timing.minutes, privacy: .public) min, AC \(sample.onAC, privacy: .public), battery \(sample.batteryPercent ?? -1, privacy: .public), thermal \(sample.thermal.rawValue, privacy: .public)"
                )
            }
        }
        if let reply {
            ServiceActor.enqueue { reply(.failure(ServiceError("操作未完成，请稍后重试。"))) }
        }
    }

    private func endSessionLocked(reason: StopReason, cause: Error? = nil) throws {
        beginRestoration(reason: reason)
        try restoreLocked(cause: cause)
    }

    private func restoreLocked(cause: Error? = nil) throws {
        let duty = restorationDuty
        defer { persistStopLocked() }
        do {
            // fault-point: engine.restoring
            try restoration.finish(duty.switchDuty)
            // From here, only the watchdog acknowledgement can remain outstanding.
            state = .restoring(RestorationDuty(switchDuty: nil, guardian: duty.guardian))
            // fault-point: engine.restored
            try duty.guardian?.disarm()
            state = .idle()
            lastError = nil
        } catch let pending as SleepRestoration.Pending {
            var waiting = duty
            waiting.retryAfter = pending.delay
            if let completion = duty.completion, let now = continuousClock?(), !completion.deadline.isOpen(at: now) {
                waiting.completion = nil
                ServiceActor.enqueue { completion.reply(.failure(pending)) }
            }
            state = .restoring(waiting)
            throw pending
        } catch {
            if let completion = duty.completion {
                if case .restoring(var remaining) = state {
                    remaining.completion = nil
                    state = .restoring(remaining)
                }
                ServiceActor.enqueue { completion.reply(.failure(error)) }
            }
            lastError = error.localizedDescription
            throw error
        }
        if let completion = duty.completion {
            let result = Result {
                if let cause { throw cause }
                if let now = continuousClock?(), !completion.deadline.isOpen(at: now) {
                    throw ServiceError("操作已过期，请重试。")
                }
                return try snapshotLocked(now: clock?() ?? ProcessInfo.processInfo.systemUptime)
            }
            ServiceActor.enqueue { completion.reply(result) }
        }
        if let cause { throw cause }
    }

    private func persistStopLocked() {
        if let pendingStop {
            store.recordStop(pendingStop)
            self.pendingStop = nil
        }
    }

    private func reconcileLocked(
        now: TimeInterval, consoleUID: UInt32?, allowPreparation: Bool = true, request: Trigger? = nil
    ) throws {
        do {
            try reconcilePolicyLocked(
                now: now, consoleUID: consoleUID, allowPreparation: allowPreparation, request: request)
        } catch {
            // Any storage/control fault ends the in-memory session and still
            // attempts restoration. Independent recovery retains the same duty.
            if lease != nil {
                try endSessionLocked(reason: .waiting, cause: error)
            } else {
                lastError = error.localizedDescription
                throw error
            }
        }
    }

    /// A fresh console / installation check may block. Complete it before
    /// sampling deadlines. Asynchronous readers bring their own verified UID.
    private func verifiedConsole(_ uid: UInt32?, for lease: EngineLease) -> UInt32? {
        clientIsCurrent(lease.sessionID, lease.ownerUID) ? uid : nil
    }

    /// No filesystem or console lookup is allowed after taking the clocks.
    private func decision(
        for active: EngineLease, previous: EngineLease?, sample: PowerSample, now: TimeInterval,
        continuousNow: TimeInterval, consoleUID: UInt32?
    ) -> KeepDecision {
        if !power.allowsControl { return .end(.systemSleep) }
        if continuousNow >= lockDeadline { return .end(.lockUnconfirmed) }
        if !clientIsAttached(active.sessionID, active.ownerUID) { return .end(.clientLost) }
        let pulse = recoveryPulse()
        if let revocation = pulse?.revocation, revocation.generation == active.generation {
            return .end(revocation.reason)
        }
        let failure = LeaseRules.recoveryFailure(
            pulse, bootID: bootID, now: now, continuousNow: continuousNow, observation: power.observationDeadline)
        if failure == .systemStateUnknown { return .end(.systemStateUnknown) }
        let healthy = failure == nil && session?.recoveryInstanceID == pulse?.instanceID
        if healthy && pulse?.desktopAllowsControl == false { return .end(.conflictingTool) }
        return LeaseRules.decision(
            for: active, previous: previous, retainingOverride: appliedActivation != nil,
            bootID: bootID, now: now, continuousNow: continuousNow,
            ownerUID: consoleUID, sample: sample, recoveryAlive: healthy)
    }

    /// A durable return outranks memory. Settle it before comparing the
    /// live policy, so a later AC event can only use a fresh reservation.
    private func settleJournal(_ journal: RootStore.SwitchJournal?, generation: String) throws -> StopReason? {
        switch journal?.stage {
        case .switchReturned, .returning(.ended, _):
            return store.stopReason(for: generation) ?? .waiting
        default: break
        }
        let marker = journal?.duty
        if marker != restorationDuty.switchDuty, let duty = restorationDuty.switchDuty,
            case .completed(let release) = store.evidence(for: duty)
        {
            switch release {
            case .waitingForAC:
                if preparation == nil || appliedActivation != nil { try releaseForWaitingLocked() }
            case .ended:
                return store.stopReason(for: generation) ?? .recoveryLost
            }
        }
        return nil
    }

    private func checked(
        _ policy: KeepDecision, for active: EngineLease, journal: RootStore.SwitchJournal?, disabled: Bool?
    ) -> KeepDecision {
        if policy.endsSession { return policy }
        if let marker = journal?.duty, marker.generation != active.generation { return .end(.clientLost) }
        if let applied = appliedActivation, preparation == nil, journal?.duty != applied.switchDuty {
            return .end(.waiting)
        }
        if let journal {
            if journal.stage == .writePending, appliedActivation != nil { return .end(.systemStateUnknown) }
            return journal.stage.resolving(policy, disabled: disabled)
        }
        if policy == .waitForAC, disabled != false {
            return .end(disabled == true ? .externalSetting : .systemStateUnknown)
        }
        return policy
    }

    private func reconcilePolicyLocked(
        now: TimeInterval, consoleUID: UInt32?, allowPreparation: Bool, request: Trigger?
    ) throws {
        if let opening {
            if !power.allowsControl || !opening.context.valid(at: controlTime(fallback: now)) {
                try endSessionLocked(reason: .paused)
            }
            return
        }
        guard var active = lease else {
            if try store.ownership() != nil || hasWork {
                try endSessionLocked(reason: reason.stopReason ?? .systemStateUnknown)
            }
            return
        }
        let sample = power.sampleWithCurrentSleepSetting()
        let journal = try store.switchJournal()
        if let stop = try settleJournal(journal, generation: active.generation) {
            return try endSessionLocked(reason: stop)
        }
        let marker = journal?.duty
        // Reads and settlement can outlast a lease. The edit first arrives
        // as a request, then lives in Preparation until its reply is settled.
        let owner = verifiedConsole(consoleUID, for: active)
        if let work = preparation, !work.context.valid(at: controlTime(fallback: now)) {
            guard let unchanged = work.unchanged else {
                try endSessionLocked(reason: .paused)
                return
            }
            state = unchanged
            if let reply = work.context.request?.reply {
                ServiceActor.enqueue { reply(.failure(AdmissionUnavailable())) }
            }
            guard let committed = lease else { return }
            active = committed
        }
        let (now, continuousNow) = readClocks(fallback: now)
        let policy = decision(
            for: active, previous: request?.previous ?? priorLease, sample: sample,
            now: now, continuousNow: continuousNow, consoleUID: owner)
        let plan = checked(policy, for: active, journal: journal, disabled: sample.sleepDisabled)
        if case .end(let cause) = plan {
            try endSessionLocked(reason: cause)
            return
        }
        if preparation != nil {
            if plan == .waitForAC, confirming != nil || appliedActivation != nil { try releaseForWaitingLocked() }
            return
        }
        active.enginePulse = now
        try updateLease(active)

        if !plan.keepAwake {
            try releaseForWaitingLocked(request: request, now: now)
            if let request, !returning {
                try prepareLocked(request, actuation: .waiting, now: now, continuousNow: continuousNow)
            }
            return
        }
        if let applied = appliedActivation {
            reason = plan
            if let request {
                try prepareLocked(request, actuation: .applied(applied), now: now, continuousNow: continuousNow)
            } else {
                try renewSessionProtection(underLock: true)
            }
            return
        }
        guard allowPreparation else { return }
        let context =
            request
            ?? .automatic(deadline: ControlDeadline(startingAt: continuousNow), consoleUID: consoleUID)
        guard marker == nil else { throw ServiceError("休眠接管记录已失效。") }
        guard sample.sleepDisabled == false else {
            try endSessionLocked(reason: sample.sleepDisabled == nil ? .systemStateUnknown : .externalSetting)
            return
        }
        guard let proof = recoveryPulse() else {
            try endSessionLocked(reason: .recoveryLost)
            return
        }
        try reserveLocked(active, proof: proof, context: context, now: now, continuousNow: continuousNow)
    }

    private func reserveLocked(
        _ active: EngineLease, proof: RecoveryPulse, context: Trigger, now: TimeInterval, continuousNow: TimeInterval
    ) throws {
        let activationID = try store.claim(active, deadline: context.deadline)
        // fault-point: engine.claimed
        // The reservation may have blocked. Translate the existing proof from
        // fresh, conservatively ordered clocks. Never mint time at launch.
        let elapsed = controlTime(fallback: now)
        let awake = clock?() ?? now
        let protection = SessionProtection(
            lease: active, activationID: activationID, activationDeadline: context.deadline,
            deadlines: protectionDeadlines(
                for: active, previous: context.previous, proof: proof,
                awake: awake, elapsed: elapsed, observation: power.observationDeadline))
        try prepareLocked(context, actuation: .acquiring(protection), now: now, continuousNow: continuousNow)
    }

    private func prepareLocked(
        _ context: Trigger, actuation: Actuation<SessionProtection>, now: TimeInterval,
        continuousNow: TimeInterval
    ) throws {
        guard let session else { return }
        guard power.allowsControl, context.valid(at: continuousClock?() ?? continuousNow) else {
            throw ServiceError("操作未完成，请稍后重试。")
        }
        state = .preparing(
            Preparation(
                session: session, actuation: actuation, context: context, requestedAt: now, continuousAt: continuousNow)
        )
    }

    private func preparationIsCurrent(_ work: Preparation) -> Bool {
        let active = work.admission.lease
        return clientIsCurrent(active.sessionID, active.ownerUID)
            && work.context.valid(at: continuousClock?() ?? work.continuousAt) && power.allowsControl
    }

    private func lockBudget(for deadline: ControlDeadline, fallback: TimeInterval) -> TimeInterval {
        min(2, max(0, deadline.expiresAt - (continuousClock?() ?? fallback)))
    }

    /// Read both clocks together at the decision point, after blocking I/O.
    private func readClocks(fallback: TimeInterval) -> (awake: TimeInterval, continuous: TimeInterval) {
        let now = clock?() ?? fallback
        return (now, controlTime(fallback: now))
    }

    func controlTime(fallback now: TimeInterval) -> TimeInterval {
        continuousClock?() ?? now
    }

    /// The actor can handle stop, disconnect, sleep and policy changes during
    /// either handshake. The only path to a power write is the later commit.
    private func launchPreparation() {
        guard let work = preparation, case .staged(let plan) = work.phase else { return }
        switch plan {
        case .waiting: requestAuthorization(work, for: .waiting)
        case .applied(let activation): requestAuthorization(work, for: .applied(activation))
        case .acquiring(let permit):
            do {
                let guardian = try makeSessionGuardian(permit)
                work.phase = .awaitingWatchdog(Activation(permit, guardian: guardian))
                guardian.confirmReady { [weak self, weak work] result in
                    guard let self, let work, self.preparation === work,
                        case .awaitingWatchdog(let activation) = work.phase
                    else { return }
                    do {
                        try result.get()
                        // fault-point: engine.guardian-ready
                        self.requestAuthorization(work, for: .acquiring(activation))
                    } catch { self.finishPreparation(work, .failure(error)) }
                }
            } catch { finishPreparation(work, .failure(error)) }
        }
    }

    private func requestAuthorization(_ work: Preparation, for target: Actuation<Activation>) {
        guard preparationIsCurrent(work) else {
            finishPreparation(work, .failure(ServiceError("操作未完成，请稍后重试。")))
            return
        }
        work.phase = .awaitingRecovery(target)
        armRecovery(work.admission) { [weak self, weak work] result in
            guard let self, let work, self.preparation === work,
                case .awaitingRecovery(let target) = work.phase
            else { return }
            self.finishPreparation(work, result.map { .approved(target, $0) })
        }
    }

    private enum Commit {
        case approved(Actuation<Activation>, Bool)
        case observed(Activation)
        case withdrawn(needsApproval: Bool)
    }

    /// No journal lock, system call or lease renewal while waiting for powerd.
    /// A cancelled preparation owns neither a reply nor a future write.
    private func observeSetting(_ work: Preparation, after delay: TimeInterval = 0) {
        power.observeSleepSetting(after: delay) { [weak self, weak work] value in
            guard let self, let work, self.preparation === work, let activation = self.confirming else { return }
            work.observations += 1
            let (now, elapsed) = self.readClocks(fallback: work.requestedAt)
            let remaining = self.nextCheckDelay(now: now, continuousNow: elapsed) ?? 0
            if value != true, remaining > 0, self.power.allowsControl, activation.guardian.isRunning,
                self.recoveryConnected(), work.context.valid(at: elapsed)
            {
                let age = elapsed - (work.submittedAt ?? elapsed)
                self.observeSetting(work, after: min(remaining, GlobalSleepSetting.retryDelay(age: age)))
                return
            }
            if value == true {
                // fault-point: setting.confirmed
                self.finishPreparation(work, .success(.observed(activation)))
            } else {
                self.finishPreparation(work, .failure(ServiceError("未能确认休眠设置。")))
            }
        }
    }

    private func finishPreparation(_ work: Preparation, _ step: Result<Commit, Error>) {
        let failureReason: StopReason = confirming == nil ? .waiting : .systemStateUnknown
        let unchanged = work.unchanged
        work.phase = .committing(work.phase.actuation)
        let outcome: Result<EngineSnapshot, Error>
        do {
            // A lost admission or a busy lock has no write to undo. Keep
            // these results outside the physical transaction's failure path.
            let approval = try step.get()
            if unchanged != nil, !work.admission.deadline.isOpen(at: controlTime(fallback: work.continuousAt)) {
                throw AdmissionUnavailable()
            }
            let budget = unchanged == nil ? lockBudget(for: work.admission.deadline, fallback: work.continuousAt) : 0
            let snapshot: EngineSnapshot? = try withControlLock(timeout: budget) {
                do {
                    try commitLocked(work, step: approval)
                    if confirming != nil || returning { return nil }
                    if case .staged = preparation?.phase { return nil }
                    if case .waiting = state { try commitEdit(work) }
                } catch {
                    if lease != nil { try endSessionLocked(reason: failureReason, cause: error) }
                    throw error
                }
                return try snapshotLocked(now: work.requestedAt)
            }
            guard let snapshot else {
                didChangeDeadline?()
                if confirming != nil { observeSetting(work) } else { launchPreparation() }
                return
            }
            outcome = .success(snapshot)
        } catch {
            if let unchanged, preparation === work, error is AdmissionUnavailable || error is StoreLockError {
                state = unchanged
                checkAfterRefusal(work)
                outcome = .failure(AdmissionUnavailable())
            } else {
                if lease != nil {
                    _ = try? stop(now: work.requestedAt, reason: failureReason, lockTimeout: 0)
                }
                lastError = error.localizedDescription
                outcome = .failure(error)
            }
        }
        if let started = work.submittedAt {
            let elapsed = controlTime(fallback: work.continuousAt) - started
            if elapsed >= Configuration.slowOperation || appliedActivation == nil {
                logger.notice(
                    "Setting confirmation generation=\(work.session.lease.generation, privacy: .public) observations=\(work.observations) elapsed=\(elapsed, privacy: .public) applied=\(self.appliedActivation != nil)"
                )
            }
        }
        if let reply = work.context.request?.reply {
            if case .failure(let pending as SleepRestoration.Pending) = outcome {
                afterReturn(pending, before: work.context.deadline) { _ in reply(.failure(ServiceError("未开启合盖运行。"))) }
            } else {
                reply(outcome)
            }
        } else {
            didFinishPreparation?(outcome)
        }
    }

    private func checkAfterRefusal(_ work: Preparation) {
        guard let active = lease else { return }
        let sample = power.sample()
        let (now, elapsed) = readClocks(fallback: work.requestedAt)
        let policy = decision(
            for: active, previous: nil, sample: sample, now: now, continuousNow: elapsed,
            consoleUID: active.ownerUID)
        let plan = appliedActivation == nil ? policy : policy.checkingOverride(sample.sleepDisabled)
        if let cause = plan.stopReason {
            _ = try? stop(now: now, reason: cause, lockTimeout: 0)
        } else if !recoveryConnected() || appliedActivation?.guardian.isRunning == false
            || elapsed >= (appliedActivation?.renewBefore ?? .infinity)
        {
            _ = try? stop(now: now, reason: .recoveryLost, lockTimeout: 0)
        } else if appliedActivation != nil, !plan.keepAwake {
            try? tick(now: now, consoleUID: active.ownerUID)
        }
    }

    private func commitEdit(_ work: Preparation) throws {
        guard let id = work.admission.editID else { return }
        try store.commitEdit(id)
        committedEdit = id
    }

    private struct PolicyChanged: Error { let decision: KeepDecision }

    private func commitLocked(_ work: Preparation, step: Commit) throws {
        guard let active = lease, let session, work.admission.lease.authorizes(active),
            preparationIsCurrent(work), recoveryConnected()
        else { throw ServiceError("操作未完成，请稍后重试。") }

        let duty = work.phase.duty.switchDuty
        let evidence = store.evidence(for: duty)
        if case .approved = step {
            // fault-point: engine.authorized
        }
        if case .completed(.ended) = evidence {
            try endSessionLocked(reason: store.stopReason(for: active.generation) ?? .waiting)
            return
        }
        if let failure = evidence.failure { throw failure }
        let locallyReleased: Bool
        if case .completed(.waitingForAC) = evidence { locallyReleased = true } else { locallyReleased = false }
        guard locallyReleased || evidence.journal?.duty == duty else {
            throw ServiceError("休眠接管记录已失效。")
        }
        let (policy, sample, checkedNow) = try evaluateCommit(work, lease: active)
        let fresh = evidence.journal?.stage.resolving(policy, disabled: sample.sleepDisabled) ?? policy
        if case .end(let cause) = fresh {
            try endSessionLocked(reason: cause)
            return
        }
        let activation: Activation
        switch step {
        case .withdrawn(let needsApproval):
            try releaseForWaitingLocked(request: needsApproval ? work.context : nil)
            if needsApproval, !returning {
                try prepareLocked(work.context, actuation: .waiting, now: checkedNow, continuousNow: work.continuousAt)
            }
            return
        case .approved(.waiting, _), .approved(_, false),
            _ where locallyReleased || fresh == .waitForAC:
            try releaseForWaitingLocked()
            return
        case .approved(.applied(let current), true):
            activation = current
        case .observed(let pending):
            guard case .possibleWrite(let journal) = evidence, journal.stage == .writePending,
                sample.sleepDisabled == true,
                pending.guardian.isRunning, controlTime(fallback: checkedNow) < pending.renewBefore
            else { throw ServiceError("未能确认休眠设置。") }
            try store.confirmActivation(pending.switchDuty)
            let elapsed = controlTime(fallback: checkedNow)
            guard elapsed < pending.renewBefore, work.admission.deadline.isOpen(at: elapsed) else {
                throw ServiceError("运行许可已失效。")
            }
            activation = pending
        case .approved(.acquiring(let pending), true):
            guard case .reserved = evidence else {
                throw ServiceError("独立保护尚未接管，未开启合盖运行。")
            }
            let duty = pending.switchDuty
            if sample.lidClosed == true, lockOnClose(active.sessionID) {
                lockChallenge = LockChallenge(
                    generation: active.generation,
                    deadline: controlTime(fallback: checkedNow) + Configuration.lockConfirmationTimeout)
            }
            try renewWatchdog(pending, for: active, now: checkedNow)
            do {
                try power.enableKeepAwake {
                    try store.beginWrite(duty)
                    // fault-point: engine.before-write
                    do {
                        try requireActivation(work, lease: active, activation: pending)
                    } catch {
                        // The hook precedes the native call. This writer can
                        // settle an intent it knows was never submitted.
                        let release: RootStore.Release =
                            (error as? PolicyChanged)?.decision == .waitForAC ? .waitingForAC : .ended
                        try store.completeOwnership(release, activationID: pending.activationID)
                        throw error
                    }
                }
                work.submittedAt = controlTime(fallback: checkedNow)
                work.phase = .confirming(pending)
            } catch let change as PolicyChanged {
                if case .end(let cause) = change.decision {
                    try endSessionLocked(reason: cause)
                } else {
                    try releaseForWaitingLocked()
                }
                return
            }
            return
        }
        // Publish first. Only then can either service or the watchdog
        // discard the limits of the old contract.
        try commitEdit(work)
        reason = .run
        state = .active(session, activation)
        // If the notification is still queued, bind the observed close now.
        // Never start a new three-second window over an outstanding one.
        if case .observed = step, lockChallenge == nil, sample.lidClosed == true, lockOnClose(active.sessionID) {
            lockChallenge = LockChallenge(
                generation: active.generation,
                deadline: min(lockDeadline, controlTime(fallback: checkedNow) + Configuration.lockConfirmationTimeout))
        }
        try renewSessionProtection(underLock: true)
        // fault-point: engine.applied
        if case .observed = step { store.discardSupersededReceipts() }
    }

    /// A sample or a durable write can outlive the original permission.
    /// All commit paths check the same contract after each blocking step.
    private func evaluateCommit(_ work: Preparation, lease: EngineLease) throws -> (
        KeepDecision, PowerSample, TimeInterval
    ) {
        let sample = power.refreshSample()
        let uid = verifiedConsole(work.context.consoleUID(), for: lease)
        let current = work.context.request?.isCurrent() ?? true
        let (now, elapsed) = readClocks(fallback: work.requestedAt)
        let plan = decision(
            for: lease, previous: work.context.previous, sample: sample,
            now: now, continuousNow: elapsed, consoleUID: uid)
        if !plan.endsSession && (!current || !work.context.deadline.isOpen(at: elapsed) || !recoveryConnected()) {
            throw ServiceError("操作未完成，请稍后重试。")
        }
        return (plan, sample, now)
    }

    private func requireActivation(
        _ work: Preparation, lease: EngineLease, activation: Activation
    ) throws {
        let (plan, sample, now) = try evaluateCommit(work, lease: lease)
        guard plan == .run else { throw PolicyChanged(decision: plan) }
        guard let disabled = sample.sleepDisabled else {
            throw PolicyChanged(decision: .end(.systemStateUnknown))
        }
        guard !disabled else {
            throw PolicyChanged(decision: .end(.externalSetting))
        }
        guard activation.guardian.isRunning, controlTime(fallback: now) < activation.renewBefore else {
            throw ServiceError("保护服务已结束。")
        }
    }

    /// Withdrawals resume only the return of this exact duty. An edit
    /// interrupted before authorization still has to go through Recovery.
    private func scheduleReturn(
        _ work: Preparation, duty: RestorationDuty, after delay: TimeInterval, needsApproval: Bool
    ) {
        work.phase = .returning(duty)
        state = .preparing(work)
        ServiceActor.queue.asyncAfter(deadline: .now() + delay) { [weak self, weak work] in
            ServiceActor.assumeIsolated {
                guard let self, let work, self.preparation === work, self.returning else { return }
                self.finishPreparation(work, .success(.withdrawn(needsApproval: needsApproval)))
            }
        }
    }

    private func releaseForWaitingLocked(request: Trigger? = nil, now: TimeInterval? = nil) throws {
        guard let session else { return }
        let duty = restorationDuty
        do { try restoration.finish(duty.switchDuty, release: .waitingForAC) } catch let pending
            as SleepRestoration.Pending
        {
            // A pending edit already has an independent approval in flight.
            // It must still obtain that reply before it can commit.
            if case .awaitingRecovery = preparation?.phase { return }
            let awake = now ?? clock?() ?? session.lease.enginePulse
            let elapsed = controlTime(fallback: awake)
            let context =
                request
                ?? .automatic(deadline: ControlDeadline(startingAt: elapsed), consoleUID: session.lease.ownerUID)
            let work =
                preparation
                ?? Preparation(
                    session: session, actuation: .waiting, context: context, requestedAt: awake, continuousAt: elapsed)
            scheduleReturn(work, duty: duty, after: pending.delay, needsApproval: request != nil)
            return
        }
        if let work = preparation, work.context.request != nil, confirming != nil {
            scheduleReturn(work, duty: duty, after: 0, needsApproval: false)
            return
        }
        try duty.guardian?.disarm()
        lockChallenge = nil
        reason = .waitForAC
        if let work = preparation, case .awaitingRecovery(.applied) = work.phase {
            // The pending reply can still commit the edit. It can never
            // reinstate this activation, even if power has already returned.
            work.phase = .awaitingRecovery(.waiting)
        } else {
            state = .waiting(session)
        }
    }

    var controlTarget: EngineRequest.Target? { visibleControl(applied: false).target }

    private func visibleControl(applied: Bool) -> EngineSnapshot.Control {
        if case .idle(let id) = state { return .idle(id: id) }
        // An edit keeps the old contract visible until commit. During an
        // initial opening or restoration there is no commandable idle period.
        let visible = preparation?.context.request == nil ? lease : priorLease
        guard let visible else { return .transitioning }
        return .running(
            session: .init(
                generation: visible.generation, timing: visible.timing, battery: visible.battery, applied: applied))
    }

    private func snapshotLocked(now: TimeInterval) throws -> EngineSnapshot {
        let sample = power.sampleWithCurrentSleepSetting()
        let journal = try store.switchJournal()
        let owned = journal?.stage.ownsSetting == true
        return snapshot(
            now: now, sample: sample, owned: owned,
            applied: journal?.stage == .applied && appliedActivation?.switchDuty == journal?.duty,
            stop: pendingStop ?? store.lastStop())
    }

    private func snapshot(now: TimeInterval, sample: PowerSample, owned: Bool, applied: Bool, stop: SessionStop?)
        -> EngineSnapshot
    {
        let control = visibleControl(applied: applied)
        let reportedReason = !owned && sample.sleepDisabled == true ? KeepDecision.end(.externalSetting) : reason
        let pulse = recoveryPulse()
        let (now, continuousNow) = readClocks(fallback: now)
        var snapshot = EngineSnapshot(
            control: control, observedAt: continuousNow, reason: reportedReason, power: sample,
            ownsSleepSetting: owned,
            recoveryHealthy: LeaseRules.recoveryAlive(pulse, bootID: bootID, now: now, continuousNow: continuousNow),
            recoveryHeartbeatAge: pulse.flatMap { $0.uptime.isFinite ? max(0, now - $0.uptime) : nil },
            lastStop: stop, lastError: lastError, committedEdit: committedEdit)
        snapshot.desktopAllowsControl = snapshot.recoveryHealthy ? pulse?.desktopAllowsControl : nil
        return snapshot
    }
}

extension SessionProtection {
    fileprivate var switchDuty: RootStore.SwitchDuty {
        RootStore.SwitchDuty(generation: generation, activationID: activationID)
    }
}
