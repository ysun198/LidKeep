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
        power.onObservation = { [weak self] event in
            guard let self, controller.activeLease != nil else { return }
            if controller.needsReconciliation(for: event, now: ProcessInfo.processInfo.systemUptime) {
                synchronize()
            } else {
                observeActiveAccess(for: event.consoleUID)
                changed()
            }
        }
    }

    func refreshPower() { power.refresh() }

    func permitsHealthRequest(issuedAt: TimeInterval, renewal: RecoveryRenewal? = nil) -> Bool {
        guard observesPower, applications.retirement == nil, sleepGate.admits(issuedAt: issuedAt) else { return false }
        let timeout = renewal == nil ? Configuration.recoveryRequestTimeout : Configuration.recoveryTimeout
        guard LeaseRules.isFresh(issuedAt, now: ContinuousTime.now(), timeout: timeout) else { return false }
        return renewal?.isOpen(at: ProcessInfo.processInfo.systemUptime, instanceID: controller.instanceID) ?? true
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

    private var currentConsole: UInt32? {
        installation?.matchesInstallation == true ? SystemIdentity.consoleUID() : nil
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
            console: { installation.matchesInstallation ? SystemIdentity.consoleUID() : nil },
            complete: complete)
    }

    func checkControlAccess(_ identity: RecoveryAccessReader.Snapshot) -> ApplicationLifetime.Access {
        let desktop = desktopAccess(for: identity.console)
        let hadLease = controller.activeLease != nil
        let access = controller.checkControlAccess(desktop, assertions: identity.assertions)
        if hadLease, controller.activeLease == nil { scheduleSynchronization(after: 0) }
        return access
    }

    private func checkDesktop(_ desktop: ApplicationLifetime.Access) {
        if controller.checkDesktopAccess(desktop) != .available { scheduleSynchronization(after: 0) }
    }

    private func observeActiveAccess(for console: UInt32?) {
        guard controller.activeLease != nil else { return }
        checkDesktop(desktopAccess(for: console))
        guard let expected = controller.activeLease else { return }
        accessReader.observe { [weak self] reason in
            guard let self, self.controller.activeLease?.authorizes(expected) == true else { return }
            self.controller.revoke(expected.generation, reason: reason)
            self.scheduleSynchronization(after: 0)
        }
    }

    func applicationDisconnected(_ session: String) {
        switch applications.disconnect(session) {
        case .none: break
        case .lastApplication: scheduleOrphanRetirement(after: 0.5)
        case .uninstall: retire(removingInstallation: true)
        }
        if controller.activeLease != nil { observeActiveAccess(for: currentConsole) }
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
        installation?.requestCheck()
        guard controller.activeLease != nil else { return }
        power.requestUpdate(change)
    }

    /// Explicit revocations, startup and transitions bypass the timer.
    func synchronize() {
        guard applications.retirement != nil || controller.needsRetry || nextDelay() != nil else { return }
        reconcileAt = nil
        do {
            if applications.retirement != nil {
                try controller.retire()
            } else {
                let console = SystemIdentity.consoleUID()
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

    private func nextDelay() -> TimeInterval? {
        let now = ProcessInfo.processInfo.systemUptime
        let safety = controller.nextCheckDelay(now: now, continuousNow: ContinuousTime.now())
        return [safety, reconcileAt.map { $0 - now }].compactMap { $0 }.min()
    }

    /// A renewal can supersede a queued wake. Only an actually due deadline
    /// may enter the journal transaction from the timer.
    func checkDeadline() {
        if let delay = nextDelay(), delay <= 0 { synchronize() } else { changed() }
    }

    func changed() {
        let anchor = DispatchTime.now()
        if controller.needsRetry {
            let retry = ProcessInfo.processInfo.systemUptime + Configuration.recoveryRetryInterval
            reconcileAt = min(reconcileAt ?? .infinity, retry)
        }
        scheduler.update(active: controller.activeLease != nil, checkAfter: nextDelay(), measuredFrom: anchor)
    }

    private func handle(_ error: Error) {
        reconcileAt = min(
            reconcileAt ?? .infinity,
            ProcessInfo.processInfo.systemUptime + Configuration.recoveryRetryInterval)
        logger.error("Recovery will retry: \(error.localizedDescription, privacy: .public)")
    }
}
