import Foundation
import LidKeepCore
import LidKeepSystem
import OSLog

@ServiceActor
final class RecoveryRuntime {
    let queue = ServiceActor.queue
    let accessReader = RecoveryAccessReader()
    let power: PowerSnapshotCache
    let controller: RecoveryController
    let bootID: String
    nonisolated var sleepGate: PowerChangeObserver.SleepGate { power.sleepGate }
    var observesPower = false
    var installation: InstallationObserver?
    weak var applicationListener: VerifiedListener?
    weak var engineListener: VerifiedListener?

    /// Verification belongs to the signed session. Changing its settings
    /// neither restarts the schedule nor displaces an in-flight inspection.
    struct Publisher {
        let id: String
        let session: String
        var lease: EngineLease
        let schedule: VerificationSchedule
        var verified: TimeInterval
        private var published: TimeInterval
        private(set) var power: PowerWindow
        init(
            id: String, session: String, lease: EngineLease, verified: TimeInterval,
            interval: TimeInterval = Configuration.verificationInterval, power: PowerWindow
        ) {
            self.id = id
            self.session = session
            self.lease = lease
            self.verified = verified
            published = verified
            self.power = power
            schedule = VerificationSchedule(armedAt: verified, interval: interval)
        }
        enum Phase { case idle, reading }
        var phase: Phase = .idle

        var expires: TimeInterval { published + Configuration.recoveryTimeout }
        var due: TimeInterval { phase == .idle ? min(schedule.next(after: verified), expires) : expires }

        func expiration(awake: TimeInterval, continuous: TimeInterval, pending: TimeInterval) -> StopReason? {
            power.expiration(verification: expires, awake: awake, continuous: continuous, observation: pending)
        }

        func powerCheck(awake: TimeInterval, continuous: TimeInterval, pending: TimeInterval) -> TimeInterval? {
            LeaseRules.powerRefreshDelay(
                through: power.deadline, candidate: pending, now: continuous, proofRemaining: expires - awake)
        }

        /// Send the actual inspection start and a separate continuous deadline.
        /// Bound even a silent peer from the last time it checked its signal queue.
        mutating func publication(awake: TimeInterval, continuous: TimeInterval, powerDeadline: TimeInterval)
            -> (verified: TimeInterval?, power: PowerWindow)?
        {
            guard expiration(awake: awake, continuous: continuous, pending: powerDeadline) == nil else {
                return nil
            }
            let inspection = verified > published ? verified : nil
            guard
                inspection != nil
                    || (powerCheck(awake: awake, continuous: continuous, pending: powerDeadline) ?? .infinity) <= 0
            else { return nil }
            published = verified
            power = PowerWindow(issued: continuous, observation: powerDeadline)
            return (inspection, power)
        }

        mutating func observe(
            _ id: String, session: String, engine: TimeInterval, client: TimeInterval, now: TimeInterval
        ) {
            guard id == self.id, session == self.session, now < expires,
                engine > lease.enginePulse, client >= lease.clientPulse, client <= engine, engine <= now
            else { return }
            lease.enginePulse = engine
            lease.clientPulse = client
        }
    }
    private var publisher: Publisher?
    private let retirement = DaemonRetirement()
    private var retirementInFlight = false
    private var applications = ApplicationLifetime()
    private var orphanDeadline: DispatchWorkItem?
    private var reconcileAt: TimeInterval?
    private let logger = Logger(subsystem: Configuration.appID, category: "recovery-monitoring")
    private lazy var scheduler = ActivityScheduler(
        sample: { [weak self] in self?.observePower() },
        check: { [weak self] in self?.checkDeadline() })

    init(store: RootStore, bootID: String, team: String) {
        self.bootID = bootID
        power = PowerSnapshotCache(store: store)
        controller = RecoveryController(store: store, power: power, bootID: bootID, team: team)
        power.onExpiration = { [weak self] in self?.checkDeadline() }
        power.onObservation = { [weak self] event in
            guard let self, controller.activeLease != nil else { return }
            if controller.needsReconciliation(for: event, now: ProcessInfo.processInfo.systemUptime) {
                if controller.activeLease == nil { scheduleSynchronization(after: 0) } else { synchronize() }
            } else {
                observeActiveAccess(for: event.consoleUID)
                changed()
            }
        }
    }

    func refreshPower() { power.refresh() }

    func permitsHealthRequest(issuedAt: TimeInterval) -> Bool {
        observesPower && applications.retirement == nil && sleepGate.admits(issuedAt: issuedAt)
            && LeaseRules.isFresh(issuedAt, now: ContinuousTime.now(), timeout: Configuration.recoveryRequestTimeout)
    }

    func ownsStream(_ id: String, session: String, lease: EngineLease) -> Bool {
        guard let publisher else { return false }
        return publisher.id == id && publisher.session == session && publisher.lease.isSameSession(as: lease)
    }

    func beginEvidence(_ id: String, session: String, admission: RecoveryAdmission, issued: TimeInterval)
        -> PowerWindow
    {
        let window = PowerWindow(issued: issued, observation: power.observationDeadline)
        guard admission.editID == nil else { return window }
        accessReader.didAuthorize()
        let awake = ProcessInfo.processInfo.systemUptime
        publisher = Publisher(
            id: id, session: session, lease: admission.lease, verified: awake - (ContinuousTime.now() - issued),
            power: window)
        return window
    }

    func engineDisconnected(_ session: String) {
        guard let source = publisher, session == source.session else { return }
        controller.revoke(source.lease.generation, reason: .engineLost)
        scheduleSynchronization(after: 0)
    }

    /// Store only the newest progress. Receiving it cannot authorize a write,
    /// renew the independent inspection, or replace the approved contract.
    func observeProgress(_ id: String, session: String, engine: TimeInterval, client: TimeInterval) {
        guard let source = publisher else { return }
        let now = ProcessInfo.processInfo.systemUptime
        publisher?.observe(id, session: session, engine: engine, client: client, now: now)
        guard let current = publisher, current.lease.enginePulse > source.lease.enginePulse else { return }
        if current.due <= now { changed() }
    }

    private func inspect(_ source: Publisher, now: TimeInterval) {
        let issued = ContinuousTime.now()
        publisher?.phase = .reading
        let submitted = verify(.renewal, issuedAt: issued) { [weak self] identity in
            guard let self, let current = self.publisher, current.id == source.id else { return }
            if let reason = self.expiration(current) { return self.stopPublishing(current, reason: reason) }
            guard let identity, self.sleepGate.admits(issuedAt: issued),
                self.engineListener?.isConnected(source.session) == true,
                self.checkControlAccess(identity) == .available
            else { return self.stopPublishing(source, reason: .recoveryLost) }
            do {
                try self.controller.receiveProgress(
                    current.lease, now: ProcessInfo.processInfo.systemUptime, consoleUID: identity.console
                ) {
                    self.expiration(current) == nil && self.sleepGate.admits(issuedAt: issued)
                }
                self.publisher?.verified = now
                // fault-point: recovery.verified
                self.publisher?.phase = .idle
                self.changed()
            } catch { self.stopPublishing(current, reason: self.expiration(current) ?? .recoveryLost) }
        }
        if !submitted { stopPublishing(source, reason: .recoveryLost) }
    }

    private func expiration(_ source: Publisher) -> StopReason? {
        source.expiration(
            awake: ProcessInfo.processInfo.systemUptime, continuous: ContinuousTime.now(),
            pending: power.observationDeadline)
    }

    private func stopPublishing(_ source: Publisher, reason: StopReason) {
        guard publisher?.id == source.id else { return }
        controller.revoke(source.lease.generation, reason: reason)
        scheduleSynchronization(after: 0)
    }

    func start() {
        do { try controller.start() } catch { handle(error) }
        changed()
        // Covers an App that died halfway through registration, and orphaned
        // launchd restarts. An attached App cancels this one-shot deadline.
        scheduleOrphanRetirement(after: 30)
    }

    func attachApplication(_ session: String, uid: UInt32, console: UInt32?, allowsControl: Bool, revision: UInt64)
        -> Bool
    {
        guard installation?.isValid == true else { return false }
        // A new attachment can arrive before the old connection's queued cleanup.
        if controller.activeLease != nil, desktopAccess(for: console) == .absent { checkDesktop(.absent) }
        guard
            applications.attach(
                session, uid: uid, consoleUID: console, allowsControl: allowsControl, revision: revision)
        else { return false }
        observeActiveAccess(for: console)
        orphanDeadline?.cancel()
        orphanDeadline = nil
        return true
    }

    private func desktopAccess(for console: UInt32?) -> ApplicationLifetime.Access {
        guard installation?.isValid == true else { return .absent }
        return applications.access(for: console) { applicationListener?.isConnected($0) == true }
    }

    func verify(
        _ request: RecoveryAccessReader.Request, issuedAt: TimeInterval,
        complete: @escaping @ServiceActor @Sendable (RecoveryAccessReader.Snapshot?) -> Void
    ) -> Bool {
        guard let installation else { return false }
        // fault-point: access.verify
        return accessReader.verify(
            request, issuedAt: issuedAt,
            console: { SystemIdentity.consoleUID() }, installed: { installation.matchesInstallation },
            desktop: { [weak self] uid in
                guard let self, request == .admission || self.controller.activeLease?.ownerUID == uid else {
                    return .absent
                }
                return self.desktopAccess(for: uid)
            }, complete: complete)
    }

    func checkControlAccess(_ identity: RecoveryAccessReader.Snapshot) -> ApplicationLifetime.Access {
        let hadLease = controller.activeLease != nil
        let access: ApplicationLifetime.Access
        switch identity {
        case .verified(let uid): access = controller.checkDesktopAccess(desktopAccess(for: uid))
        case .desktopUnavailable: access = controller.checkDesktopAccess(.absent)
        case .desktopBlocked: access = controller.checkDesktopAccess(.blocked)
        case .refused(let assertions): access = controller.checkControlAccess(.available, assertions: assertions)
        }
        if hadLease, controller.activeLease == nil { scheduleSynchronization(after: 0) }
        return access
    }

    private func checkDesktop(_ desktop: ApplicationLifetime.Access) {
        if controller.checkDesktopAccess(desktop) != .available { scheduleSynchronization(after: 0) }
    }

    private func observeActiveAccess(for console: UInt32?) {
        guard controller.activeLease != nil else { return }
        checkDesktop(desktopAccess(for: console))
        guard let expected = publisher else { return }
        accessReader.observe { [weak self] reason in
            guard let self, self.publisher?.id == expected.id else { return }
            self.stopPublishing(expected, reason: reason)
        }
    }

    func applicationDisconnected(_ session: String) {
        switch applications.disconnect(session) {
        case .none: break
        case .lastApplication: scheduleOrphanRetirement(after: 0.5)
        case .uninstall: retire(removingInstallation: true)
        }
        if controller.activeLease != nil { observeActiveAccess(for: SystemIdentity.consoleUID()) }
    }

    func requestRemoval(from session: String) -> Bool {
        guard retirement.installerManaged, installation?.matchesInstallation == true,
            applications.requestRemoval(from: session, consoleUID: SystemIdentity.consoleUID())
        else { return false }
        checkDesktop(.absent)
        return true
    }

    func installationChanged() {
        // A bundle replacement revokes this worker generation. Only the installer or an
        // explicit uninstall owns the durable root job definitions.
        retire(removingInstallation: !retirement.installerManaged)
    }

    private func scheduleOrphanRetirement(after delay: TimeInterval) {
        orphanDeadline?.cancel()
        let task = DispatchWorkItem { [weak self] in
            ServiceActor.assumeIsolated {
                guard let self, self.applications.orphaned else { return }
                self.orphanDeadline = nil
                self.logger.notice("No attached App; restoring sleep and retiring service processes.")
                self.retire()
            }
        }
        orphanDeadline = task
        queue.asyncAfter(deadline: .now() + delay, execute: task)
    }

    func observePower(_ change: PowerChangeObserver.Change? = nil) {
        guard controller.activeLease != nil else { return }
        power.requestUpdate(change)
        changed()
    }

    /// Explicit revocations, startup and transitions bypass the timer.
    func synchronize() {
        guard
            applications.retirement != nil || controller.needsRetry
                || nextDelay(awake: ProcessInfo.processInfo.systemUptime, continuous: ContinuousTime.now()) != nil
        else { return }
        reconcileAt = nil
        do {
            if applications.retirement != nil {
                try controller.retire()
            } else {
                let console = controller.activeLease != nil ? SystemIdentity.consoleUID() : nil
                observeActiveAccess(for: console)
                try controller.sweep(now: ProcessInfo.processInfo.systemUptime, consoleUID: console)
            }
            if let reason = applications.retirement, let installation, !retirementInFlight {
                retirementInFlight = true
                retirement.finish(reason, installation: installation, controller: controller) { [weak self] message in
                    ServiceActor.enqueue { [weak self] in
                        guard let self else { return }
                        self.retirementInFlight = false
                        self.handle(ServiceError(message))
                        self.changed()
                    }
                }
            }
        } catch { handle(error) }
        changed()
    }

    func scheduleSynchronization(after delay: TimeInterval) {
        reconcileAt = min(reconcileAt ?? .infinity, ProcessInfo.processInfo.systemUptime + delay)
        changed()
    }

    func retire(removingInstallation: Bool = false) {
        guard applications.retirement == nil else { return }
        applications.retire(removingInstallation ? .removeInstallation : .endWorkers)
        orphanDeadline?.cancel()
        orphanDeadline = nil
        synchronize()
    }

    func resetForPowerTransition() {
        do {
            try controller.restoreOwnedSetting(reason: .systemSleep)
        } catch { handle(error) }
        changed()
    }

    func shutDown() {
        reconcileAt = nil
        observesPower = false
        // Leave room for the last bounded lock/pmset operation before launchd's
        // 20-second exit deadline.
        let deadline = ProcessInfo.processInfo.systemUptime + 10
        repeat {
            do {
                try controller.retire()
                return
            } catch {
                logger.error("Shutdown restoration: \(error.localizedDescription, privacy: .public)")
            }
            Thread.sleep(forTimeInterval: 0.1)
        } while ProcessInfo.processInfo.systemUptime < deadline
    }

    private func nextDelay(awake: TimeInterval, continuous: TimeInterval) -> TimeInterval? {
        let safety = controller.nextCheckDelay(now: awake, continuousNow: continuous)
        guard let reconcileAt else { return safety }
        return min(safety ?? .infinity, reconcileAt - awake)
    }

    /// A renewal can supersede a queued wake. Only an actually due deadline
    /// may enter the journal transaction from the timer.
    func checkDeadline() {
        let now = ProcessInfo.processInfo.systemUptime
        if let source = publisher, let reason = expiration(source) {
            return stopPublishing(source, reason: reason)
        }
        if let delay = nextDelay(awake: now, continuous: ContinuousTime.now()), delay <= 0 { return synchronize() }
        changed()
    }

    func changed() {
        let anchor = DispatchTime.now()
        if controller.needsRetry {
            let retry = ProcessInfo.processInfo.systemUptime + Configuration.recoveryRetryInterval
            reconcileAt = min(reconcileAt ?? .infinity, retry)
        }
        if let source = publisher, controller.activeLease == nil {
            publisher = nil
            let reason = controller.revocation?.reason ?? .recoveryLost
            engineListener?.recoveryEvents(for: source.session)?.evidence(
                source.id, started: nil, completed: 0, powerDeadline: 0, powerPending: false, revoked: reason.rawValue)
        }
        let now = ProcessInfo.processInfo.systemUptime
        let continuous = ContinuousTime.now()
        let pending = power.observationDeadline
        if let source = publisher, let reason = source.expiration(awake: now, continuous: continuous, pending: pending)
        {
            return stopPublishing(source, reason: reason)
        }
        let safety = nextDelay(awake: now, continuous: continuous)
        if let source = publisher, (safety ?? .infinity) > 0,
            let update = publisher?.publication(awake: now, continuous: continuous, powerDeadline: pending)
        {
            guard let peer = engineListener?.recoveryEvents(for: source.session)
            else { return stopPublishing(source, reason: .recoveryLost) }
            peer.evidence(
                source.id, started: update.verified.map(NSNumber.init(value:)), completed: now,
                powerDeadline: update.power.deadline, powerPending: update.power.pending, revoked: nil)
            // fault-point: recovery.published
        }
        let expiry = min(
            safety ?? .infinity, publisher.map { min($0.expires - now, $0.power.deadline - continuous) } ?? .infinity)
        if scheduler.update(
            active: controller.activeLease != nil, checkAfter: expiry,
            inspectionAfter: publisher.map { $0.due - now },
            refreshAfter: publisher?.powerCheck(awake: now, continuous: continuous, pending: pending),
            measuredFrom: anchor),
            let source = publisher
        {
            inspect(source, now: now)
        }
    }

    private func handle(_ error: Error) {
        if let pending = error as? SleepRestoration.Pending {
            reconcileAt = min(reconcileAt ?? .infinity, ProcessInfo.processInfo.systemUptime + pending.delay)
            return
        }
        reconcileAt = min(
            reconcileAt ?? .infinity,
            ProcessInfo.processInfo.systemUptime + Configuration.recoveryRetryInterval)
        logger.error("Recovery will retry: \(error.localizedDescription, privacy: .public)")
    }
}
