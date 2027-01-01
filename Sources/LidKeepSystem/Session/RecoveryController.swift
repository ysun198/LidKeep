import Foundation
import LidKeepCore
import OSLog

@ServiceActor
public final class RecoveryController {
    private enum Lifecycle { case starting, ready, retiringFromStartup, retiring }

    private struct PendingEdit {
        let id: UUID
        let proposal: EngineLease
        let reservesWrite: Bool
    }

    /// Revoking permission must retain the writer witness, even when the
    /// bounded diagnostic history no longer contains its generation.
    private enum Permission {
        case absent
        case live(EngineLease, activationID: UUID?, pending: PendingEdit? = nil)
        case revoked(EngineLease, reason: StopReason)

        var live: EngineLease? {
            if case .live(let lease, _, _) = self { return lease }
            return nil
        }
        var pending: PendingEdit? {
            if case .live(_, _, let edit) = self { return edit }
            return nil
        }
        var writer: EngineLease? {
            switch self {
            case .live(let lease, _, _), .revoked(let lease, _): return lease
            case .absent: return nil
            }
        }
        var revocation: SessionRevocation? {
            if case .revoked(let lease, let reason) = self {
                return SessionRevocation(generation: lease.generation, reason: reason)
            }
            return nil
        }
        mutating func revoke(reason: StopReason) {
            if let lease = live { self = .revoked(lease, reason: reason) }
        }
    }

    private struct RestorationDuty {
        let switchDuty: RootStore.SwitchDuty
        let reason: StopReason
    }

    private struct Reservation: Equatable {
        let duty: RootStore.SwitchDuty
        let deadline: ControlDeadline

        init?(_ journal: RootStore.SwitchJournal) {
            guard journal.stage == .reserved, let deadline = journal.deadline else { return nil }
            self.duty = journal.duty
            self.deadline = deadline
        }
    }

    /// Seeing a reservation is not approving a write. Only after approval can
    /// a missing record imply an unobserved write and require restoration.
    /// `inspect` schedules one reconciliation without claiming global ownership.
    private enum Observation {
        case clear
        case inspect
        case proposed(Reservation)
        case armed(Reservation)
        case owned(RootStore.SwitchDuty)
        case restoring(RestorationDuty)

        var switchDuty: RootStore.SwitchDuty? {
            switch self {
            case .armed(let reservation): return reservation.duty
            case .owned(let duty): return duty
            case .restoring(let duty): return duty.switchDuty
            case .clear, .inspect, .proposed: return nil
            }
        }
        var deadline: ControlDeadline? {
            switch self {
            case .proposed(let reservation), .armed(let reservation): reservation.deadline
            case .clear, .inspect, .owned, .restoring: nil
            }
        }

        static func authorized(_ journal: RootStore.SwitchJournal) -> Self {
            if let reservation = Reservation(journal) { return .armed(reservation) }
            return .owned(journal.duty)
        }

        var duty: RestorationDuty? {
            if case .restoring(let duty) = self { return duty }
            return nil
        }
        var needsReconciliation: Bool {
            switch self {
            case .inspect, .restoring: return true
            case .clear, .proposed, .armed, .owned: return false
            }
        }
        var isOwned: Bool {
            if case .owned = self { return true }
            return false
        }
    }

    private let store: RootStore
    private let power: SleepRestoring
    private let bootID: String
    private var restoration: SleepRestoration {
        SleepRestoration(store: store, power: power, bootID: bootID)
    }
    private let clock: (() -> TimeInterval)?
    private let continuousClock: (() -> TimeInterval)?
    private let stopWriter: (ProcessIdentity) throws -> Void
    private var lifecycle: Lifecycle = .starting
    private var permission: Permission = .absent
    private var observation: Observation = .inspect
    private var revocations: [SessionRevocation] = []
    private let logger = Logger(subsystem: Configuration.appID, category: "recovery-policy")
    public var revocation: SessionRevocation? { permission.revocation ?? revocations.last }
    public let instanceID = UUID().uuidString
    public var activeLease: EngineLease? {
        resolveCommits()
        return permission.live
    }

    // Only a new physical write needs the proposal's authority before commit.
    // An in-place proposal is inert, even if its reply is lost.
    private var reservation: EngineLease? {
        guard let pending = permission.pending, pending.reservesWrite else { return nil }
        return pending.proposal
    }
    public var canAuthorize: Bool {
        lifecycle == .ready && !observation.needsReconciliation
    }

    public convenience init(store: RootStore, power: PowerSnapshotCache, bootID: String, team: String) {
        self.init(
            store: store, power: power, bootID: bootID,
            clock: { ProcessInfo.processInfo.systemUptime }, continuousClock: ContinuousTime.now,
            stopWriter: { try StalledEngineRecovery.stopWriter($0, team: team) })
    }

    init(
        store: RootStore, power: SleepRestoring, bootID: String,
        clock: (() -> TimeInterval)? = nil, continuousClock: (() -> TimeInterval)?,
        stopWriter: @escaping (ProcessIdentity) throws -> Void = StalledEngineRecovery.stopWriter
    ) {
        self.store = store
        self.power = power
        self.bootID = bootID
        self.clock = clock
        self.continuousClock = continuousClock
        self.stopWriter = stopWriter
    }

    /// Desktop loss is a veto in its own right and cannot wait for powerd.
    public func checkDesktopAccess(_ desktop: ApplicationLifetime.Access) -> ApplicationLifetime.Access {
        guard let lease = activeLease else { return desktop }
        switch desktop {
        case .absent: revoke(lease.generation, reason: .clientLost)
        case .blocked: revoke(lease.generation, reason: .conflictingTool)
        case .available: break
        }
        return desktop
    }

    public func checkControlAccess(
        _ desktop: ApplicationLifetime.Access, assertions: LidSleepAssertions
    ) -> ApplicationLifetime.Access {
        guard checkDesktopAccess(desktop) == .available else { return desktop }
        guard let reason = assertions.stopReason else { return .available }
        if let lease = activeLease { revoke(lease.generation, reason: reason) }
        return .blocked
    }

    /// A restarted service fences the old writer and restores its journal. It
    /// never reconstructs a live session from disk or accepts an early arm.
    public func start() throws {
        guard lifecycle == .starting else { return }
        try sweep(now: clock?() ?? ProcessInfo.processInfo.systemUptime, consoleUID: SystemIdentity.consoleUID())
    }

    /// Publishers send progress for a session. Policy comes exclusively
    /// from this controller, including when commit raced the inspection.
    package func receiveProgress(
        _ progress: EngineLease, now: TimeInterval, consoleUID: UInt32?, while isCurrent: () -> Bool
    ) throws {
        guard var active = activeLease, active.isSameSession(as: progress) else {
            throw ServiceError("运行许可与当前会话不符。")
        }
        active.includeProgress(from: progress)
        try verifyHeartbeat(active, now: now, consoleUID: consoleUID, while: isCurrent)
    }

    func receiveHeartbeat(
        _ incoming: EngineLease, now: TimeInterval, consoleUID: UInt32?, while isCurrent: () -> Bool = { true }
    ) throws {
        resolveCommits()
        try verifyHeartbeat(incoming, now: now, consoleUID: consoleUID, while: isCurrent)
    }

    private func verifyHeartbeat(
        _ incoming: EngineLease, now: TimeInterval, consoleUID: UInt32?, while isCurrent: () -> Bool
    ) throws {
        let sample = power.sample()
        let now = clock?() ?? now
        _ = try checkSession(
            incoming, now: now, continuousNow: continuousClock?() ?? now, consoleUID: consoleUID, sample: sample)
        guard case .live(let active, let id, let pending) = permission, active.authorizes(incoming), isCurrent() else {
            throw ServiceError("运行许可与当前会话不符。")
        }
        permission = .live(incoming, activationID: id, pending: pending)
        // fault-point: recovery.heartbeat
    }

    /// Verify the same entry the writer will recheck at commit. This lock is
    /// local to Recovery's inspection, and Engine is free to abort the attempt.
    public func authorize(
        _ admission: RecoveryAdmission, now: TimeInterval, consoleUID: UInt32?,
        while allowsControl: () -> Bool = { true }
    ) throws -> Bool {
        try store.withLock(timeout: 0.05) {
            resolveCommits()
            let now = clock?() ?? now
            let continuousNow = continuousClock?() ?? now
            guard admission.deadline.isOpen(at: continuousNow), allowsControl() else {
                throw ServiceError("运行许可已失效。")
            }
            var incoming = admission.lease
            if let active = permission.live, admission.editID != nil, active.isSameSession(as: incoming) {
                incoming.includeProgress(from: active)
            }
            let marker = try store.switchJournal()
            if let marker {
                guard let activationID = admission.activationID,
                    marker.duty == RootStore.SwitchDuty(generation: incoming.generation, activationID: activationID),
                    marker.bootID == bootID, marker.writer == incoming.engine,
                    marker.stage == .applied || (marker.stage == .reserved && marker.deadline == admission.deadline)
                else { throw ServiceError("保护服务尚未确认恢复标记及写入者。") }
            } else if let id = admission.activationID {
                // An unplug can settle an applied switch while an edit is
                // in flight. Only the live session may finish that edit.
                // Without a journal the answer below can never grant a write.
                let duty = RootStore.SwitchDuty(generation: incoming.generation, activationID: id)
                guard case .live(_, id, _) = permission, try store.completed(duty) == .waitingForAC else {
                    throw ServiceError("休眠接管记录已失效。")
                }
            }
            if let id = admission.editID, id == permission.pending?.id || store.committedEdit(id) {
                throw ServiceError("运行许可已失效。")
            }
            let sample = power.refreshSample()
            guard allowsControl() else { throw ServiceError("运行许可已失效。") }
            let checkedAt = clock?() ?? now
            let elapsed = continuousClock?() ?? checkedAt
            guard admission.deadline.isOpen(at: elapsed) else {
                throw ServiceError("运行许可已失效。")
            }
            let previous = try checkSession(
                incoming, now: checkedAt, continuousNow: elapsed, consoleUID: consoleUID, sample: sample)
            let pending: PendingEdit?
            let committed: EngineLease
            if let id = admission.editID {
                guard let active = permission.live, reservation == nil else {
                    throw ServiceError("运行许可已失效。")
                }
                committed = active
                pending = PendingEdit(id: id, proposal: incoming, reservesWrite: marker?.stage == .reserved)
            } else {
                // A plain re-arm may renew a waiting contract but never edit it.
                guard permission.live?.authorizes(incoming) != false else {
                    throw ServiceError("运行许可与当前会话不符。")
                }
                committed = incoming
                pending = nil
            }
            let plan = LeaseRules.decision(
                for: incoming, bootID: bootID, now: checkedAt, continuousNow: elapsed,
                ownerUID: consoleUID, sample: sample
            )
            .respecting(previous, retainingOverride: marker?.stage == .applied)
            // An edit is also an independent inspection of the old override.
            // Settle it under this lock even if the reply never reaches Engine.
            if let marker, marker.stage == .applied {
                let result: KeepDecision
                do {
                    result = try reconcileActivation(marker, decision: plan, sample: sample, at: elapsed)
                } catch is SleepRestoration.Pending where plan == .waitForAC && permission.live != nil {
                    // Only a nonterminal handback may preserve permission.
                    result = .waitForAC
                }
                switch result {
                case .run: break
                case .waitForAC:
                    permission = .live(committed, activationID: nil, pending: pending)
                    return false
                case .end: throw ServiceError("运行许可已失效。")
                }
            } else if case .end(let cause) = plan {
                revoke(incoming.generation, reason: cause)
                throw ServiceError("当前电量或热状态不适合继续运行。")
            }
            permission = .live(committed, activationID: marker?.duty.activationID, pending: pending)
            observation = marker.map(Observation.authorized) ?? .clear
            // An AC change can turn a waiting admission into a runnable policy.
            // Keep the lease, but only a journal-backed arm can authorize a write.
            return marker != nil && plan.keepAwake
        }
    }

    /// Approval allows Engine to try an edit. Only a matching commit ends
    /// the previous contract. A heartbeat cannot make that decision.
    private func resolveCommits() {
        if case .armed(let approval) = observation, store.progress(for: approval.duty) == .applied {
            observation = .owned(approval.duty)
        }
        guard case .live(let lease, let activation, let edit?) = permission,
            store.committedEdit(edit.id)
        else { return }
        var approved = edit.proposal
        approved.includeProgress(from: lease)
        permission = .live(approved, activationID: activation)
    }

    private func checkSession(
        _ incoming: EngineLease, now: TimeInterval, continuousNow: TimeInterval, consoleUID: UInt32?,
        sample: PowerSample
    ) throws -> KeepDecision? {
        guard lifecycle == .ready, observation.duty == nil,
            SystemIdentity.isWellFormed(incoming.engine), incoming.bootID == bootID,
            consoleUID == incoming.ownerUID,
            LeaseRules.isFresh(incoming.enginePulse, now: now, timeout: Configuration.engineTimeout),
            LeaseRules.isFresh(incoming.clientPulse, now: now, timeout: Configuration.clientTimeout),
            permission.writer?.generation != incoming.generation || permission.live != nil,
            !revocations.contains(where: { $0.generation == incoming.generation })
        else {
            throw ServiceError("运行许可已失效。")
        }
        if let active = permission.live {
            // An edit may relax the battery limit or extend a timer. First judge
            // the previously authorized contract at the time this request arrived.
            let previous = LeaseRules.decision(
                for: active, bootID: bootID, now: now, continuousNow: continuousNow,
                ownerUID: consoleUID, sample: sample)
            if case .end(let reason) = previous {
                revoke(active.generation, reason: reason)
                throw ServiceError("不能续期已结束的运行。")
            }
            guard active.isSameSession(as: incoming),
                incoming.enginePulse >= active.enginePulse, incoming.clientPulse >= active.clientPulse
            else { throw ServiceError("运行许可与当前会话不符。") }
            return previous
        }
        // A delayed arm for an earlier generation stays stale even after
        // the bounded stop-reason history rotates, including while waiting for AC.
        if let previous = permission.writer, incoming.issuedAt <= previous.issuedAt {
            throw ServiceError("不能重新开启旧的运行许可。")
        }
        return nil
    }

    package var needsRetry: Bool { lifecycle == .starting || observation.needsReconciliation }

    /// Only absolute safety deadlines. The runtime owns the retry clock, which
    /// must not slide forward on each successful heartbeat.
    public func nextCheckDelay(now: TimeInterval, continuousNow: TimeInterval) -> TimeInterval? {
        resolveCommits()
        let earliest = min(
            (observation.deadline?.expiresAt ?? .infinity) - continuousNow,
            permission.live.map {
                LeaseRules.nextCheckDelay(
                    for: $0, previous: reservation, now: now, continuousNow: continuousNow)
            } ?? .infinity)
        return earliest.isFinite ? earliest : nil
    }

    /// Recovery verifies its own writer and journal. An observation cannot
    /// authorize a reservation, acknowledge an edit or refresh a heartbeat.
    package func needsReconciliation(for event: PowerObservation, now: TimeInterval) -> Bool {
        guard let active = activeLease else { return observation.needsReconciliation }
        let awake = clock?() ?? now
        let plan = LeaseRules.decision(
            for: reservation ?? active, previous: reservation == nil ? nil : active,
            retainingOverride: observation.isOwned,
            bootID: bootID, now: awake, continuousNow: continuousClock?() ?? awake,
            ownerUID: event.consoleUID, sample: event.sample)
        if let cause = plan.stopReason {
            revoke(active.generation, reason: cause)
            return true
        }
        switch observation {
        case .owned(let duty): return !plan.keepAwake || !event.confirms(duty)
        case .clear: return !event.confirms(nil)
        case .proposed, .armed, .inspect, .restoring: return true
        }
    }

    @discardableResult
    public func sweep(now: TimeInterval, consoleUID: UInt32?) throws -> KeepDecision? {
        try fenceStartupWriter()
        do { return try reconcileWithLock(now: now, consoleUID: consoleUID) } catch StoreLockError.busy {
            try fenceBusyWriter(now: now) { generation in
                let check = inspect(generation, now: now, consoleUID: consoleUID)
                return check.decision != .run
                    && (check.decision != .end(.paused) || check.sample.sleepDisabled != false)
            }
            return try reconcileWithLock(now: now, consoleUID: consoleUID, timeout: 0.2)
        }
    }

    /// Both the lock holder and the fallback must evaluate the same sample
    /// against clocks read *after* the potentially blocking control read.
    private func inspect(_ generation: String, now: TimeInterval, consoleUID: UInt32?) -> (
        sample: PowerSample, elapsed: TimeInterval, decision: KeepDecision
    ) {
        let sample = power.sampleWithCurrentSleepSetting()
        // In the busy-lock path Engine may commit during the control read.
        // Decide which deadlines apply only after that read has returned.
        resolveCommits()
        let awake = clock?() ?? now
        let elapsed = continuousClock?() ?? awake
        let decision: KeepDecision
        if let reason = terminalReason(for: generation) {
            decision = .end(reason)
        } else if lifecycle == .starting {
            decision = .end(.recoveryLost)
        } else if let writer = permission.live {
            decision =
                writer.generation == generation
                ? LeaseRules.decision(
                    for: reservation ?? writer, previous: reservation == nil ? nil : writer,
                    retainingOverride: observation.isOwned,
                    bootID: bootID, now: awake, continuousNow: elapsed, ownerUID: consoleUID, sample: sample)
                : .end(.clientLost)
        } else {
            decision = .end(.engineLost)
        }
        return (sample, elapsed, decision)
    }

    private func reconcileWithLock(now: TimeInterval, consoleUID: UInt32?, timeout: TimeInterval = 0.05) throws
        -> KeepDecision?
    {
        try withControlLock(timeout: timeout) {
            guard let journal = try store.switchJournal() else {
                if let observed = observation.switchDuty {
                    if case .completed(let release) = store.evidence(for: observed) {
                        if release == .ended, permission.live?.generation == observed.generation {
                            let reason = store.stopReason(for: observed.generation) ?? .waiting
                            revoke(observed.generation, reason: reason)
                        }
                    } else {
                        try end(
                            marker: observed, reason: observation.duty?.reason ?? .waiting,
                            sample: power.sampleWithCurrentSleepSetting())
                    }
                }
                observation = .clear
                if lifecycle == .starting { lifecycle = .ready }
                if let active = permission.live,
                    let stopped = inspect(active.generation, now: now, consoleUID: consoleUID).decision.stopReason
                {
                    revoke(active.generation, reason: stopped)
                    observation = .clear
                }
                return nil
            }
            let marker = journal.duty
            let (sample, elapsed, decision) = inspect(marker.generation, now: now, consoleUID: consoleUID)
            if let reservation = Reservation(journal), journal.bootID == bootID,
                reservation.deadline.isOpen(at: elapsed), lifecycle == .ready
            {
                if case .armed(let approved) = observation, approved == reservation {
                    // Approval lets the writer finish, but a new veto still wins.
                    if decision == .run { return nil }
                } else if observation.switchDuty != marker, observation.duty == nil,
                    terminalReason(for: marker.generation) == nil, permission.live == nil || !decision.endsSession
                {
                    // A waiting lease can propose allowing battery use. An
                    // inspection cannot decide that edit before authorization.
                    observation = .proposed(reservation)
                    return nil
                }
            }
            let result = try reconcileActivation(journal, decision: decision, sample: sample, at: elapsed)
            if lifecycle == .starting { lifecycle = .ready }
            return result == .run ? nil : result
        }
    }

    /// A live reservation is handled by the caller. Once a write has begun,
    /// policy alone cannot prove that the original override is still present.
    private func reconcileActivation(
        _ journal: RootStore.SwitchJournal, decision: KeepDecision, sample: PowerSample, at elapsed: TimeInterval
    ) throws -> KeepDecision {
        let marker = journal.duty
        let result: KeepDecision
        switch journal.stage {
        case .applied, .returning:
            if observation.duty == nil { observation = .owned(marker) }
            result = journal.stage.resolving(decision, disabled: sample.sleepDisabled)
        case .writePending:
            // Only the exact live opener may wait for the registry or for AC.
            // A lost receipt cannot be turned into permission to restart.
            if case .armed(let approval) = observation, approval.duty == marker,
                approval.deadline.isOpen(at: elapsed)
            {
                result = decision
            } else {
                result = decision.endsSession ? decision : .end(.systemStateUnknown)
            }
        case .reserved:
            result = decision.keepAwake ? .end(.engineLost) : decision
        case .switchReturned:
            result = .end(terminalReason(for: marker.generation) ?? .waiting)
        }
        switch result {
        case .run: break
        case .waitForAC:
            do {
                try restoration.finish(marker, release: .waitingForAC)
                observation = .clear
            } catch let pending as SleepRestoration.Pending {
                throw pending
            } catch {
                try end(marker: marker, reason: .waiting, sample: sample)
                throw error
            }
        case .end(let reason): try end(marker: marker, reason: reason, sample: sample)
        }
        return result
    }

    private func fenceStartupWriter() throws {
        guard lifecycle == .starting || lifecycle == .retiringFromStartup else { return }
        if let writer = try store.recoveryWriter(bootID: bootID) { try stopWriter(writer) }
        if lifecycle == .retiringFromStartup { lifecycle = .retiring }
    }

    /// A power deadline can require fencing a possible writer. Once a
    /// return has been submitted, only a lost heartbeat justifies breaking
    /// the transaction. Always inspect its evidence after the control read.
    private func fenceBusyWriter(now: TimeInterval? = nil, unsafe: (String) -> Bool) throws {
        guard let writer = permission.writer, let duty = observation.switchDuty,
            duty.generation == writer.generation
        else { throw StoreLockError.busy }
        let veto = unsafe(writer.generation)
        let evidence = store.evidence(for: duty)
        if evidence.requiresWriterFence {
            guard veto else { throw StoreLockError.busy }
        } else {
            guard evidence.requiresRestoration, let current = clock?() ?? now,
                current - writer.enginePulse >= Configuration.engineTimeout
            else { throw StoreLockError.busy }
        }
        try stopWriter(writer.engine)
    }

    public func restoreOwnedSetting(reason: StopReason = .paused) throws {
        try fenceStartupWriter()
        if let active = permission.live { revoke(active.generation, reason: reason) }
        do { try withControlLock(timeout: 0.05) { try restoreOwnedSettingLocked(reason: reason) } } catch StoreLockError
            .busy
        {
            try fenceBusyWriter { _ in reason != .paused || power.readSleepDisabled() != false }
            try withControlLock(timeout: 0.2) { try restoreOwnedSettingLocked(reason: reason) }
        }
    }

    private func restoreOwnedSettingLocked(reason: StopReason) throws {
        guard let marker = try store.switchDuty() ?? observation.switchDuty else {
            try store.releaseOwnership()
            observation = .clear
            return
        }
        try end(marker: marker, reason: reason, sample: power.sampleWithCurrentSleepSetting())
    }

    public func retire() throws {
        switch lifecycle {
        case .starting: lifecycle = .retiringFromStartup
        case .ready: lifecycle = .retiring
        case .retiringFromStartup, .retiring: break
        }
        // An early shutdown cannot take the fallback restoration path before the old writer is fenced.
        try fenceStartupWriter()
        do { try restoreOwnedSetting() } catch {
            try store.withLock {
                guard store.directoryWasRemoved, power.readSleepDisabled() == false else { throw error }
                // Directory removal cannot acknowledge a failed lid sleep request.
                if let duty = observation.switchDuty {
                    try restoration.restorePower(for: duty)
                }
            }
        }
        observation = .clear
        permission = .absent
    }

    private func withControlLock<T>(timeout: TimeInterval, _ operation: () throws -> T) throws -> T {
        try store.withLock(timeout: timeout) {
            do { return try operation() } catch let pending as SleepRestoration.Pending {
                throw pending
            } catch {
                if let duty = observation.switchDuty {
                    if let active = permission.live { revoke(active.generation, reason: .waiting) }
                    try restoration.restorePower(for: duty)
                }
                throw error
            }
        }
    }

    /// No file lock: Engine can revoke while holding flock, including when
    /// storage has failed. Only a fresh, explicit arm may create permission.
    public func revoke(_ generation: String, reason: StopReason) {
        let firstReason = terminalReason(for: generation) ?? reason
        if permission.live?.generation == generation { permission.revoke(reason: firstReason) }
        if let duty = observation.switchDuty, duty.generation == generation {
            observation = .restoring(RestorationDuty(switchDuty: duty, reason: firstReason))
        } else if case .proposed(let reservation) = observation, reservation.duty.generation == generation {
            observation = .inspect
        } else if case .clear = observation, !revocations.contains(where: { $0.generation == generation }) {
            observation = .inspect
        }
        guard !revocations.contains(where: { $0.generation == generation }) else { return }
        revocations.append(SessionRevocation(generation: generation, reason: firstReason))
        if revocations.count > 8 { revocations.removeFirst() }
    }

    private func terminalReason(for generation: String) -> StopReason? {
        if let revoked = permission.revocation, revoked.generation == generation { return revoked.reason }
        if let duty = observation.duty, duty.switchDuty.generation == generation {
            return duty.reason
        }
        return revocations.first(where: { $0.generation == generation })?.reason
    }

    private func end(marker: RootStore.SwitchDuty, reason: StopReason, sample: PowerSample) throws {
        // Battery release is nonterminal; failure promotes it to a terminal
        // restoration duty. All terminal retries preserve the first reason.
        let generation = marker.generation
        let firstReason = terminalReason(for: generation) ?? reason
        permission.revoke(reason: firstReason)
        observation = .restoring(RestorationDuty(switchDuty: marker, reason: firstReason))
        revoke(generation, reason: firstReason)
        let stop = SessionStop(generation: generation, reason: firstReason, origin: "recovery", power: sample)
        defer { store.recordStop(stop) }
        logger.notice(
            "Recovery observation generation=\(generation, privacy: .public) reason=\(firstReason.rawValue, privacy: .public) AC \(sample.onAC, privacy: .public), battery \(sample.batteryPercent ?? -1, privacy: .public), thermal \(sample.thermal.rawValue, privacy: .public)"
        )
        try restoration.finish(marker)
        observation = .clear
    }
}
