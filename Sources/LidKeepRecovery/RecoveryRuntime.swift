import Foundation
import LidKeepCore
import LidKeepSystem
import OSLog

@ServiceActor
final class RecoveryRuntime {
    let queue = ServiceActor.queue
    private let renewalReads = ServiceReadLane("recovery-identity")
    private let power: PowerSnapshotCache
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
        sample: { [weak self] in self?.synchronize() },
        check: { [weak self] in self?.synchronize() })

    init(store: RootStore, bootID: String, team: String) {
        self.bootID = bootID
        power = PowerSnapshotCache()
        controller = RecoveryController(store: store, power: power, bootID: bootID, team: team)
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

    func attachApplication(_ session: String, uid: UInt32, allowsControl: Bool, revision: UInt64) -> Bool {
        // A new attachment can arrive before the old connection's queued cleanup.
        if controller.activeLease != nil, desktopAccess == .absent { _ = checkControlAccess() }
        guard installation?.matchesInstallation == true,
            applications.attach(
                session, uid: uid, consoleUID: SystemIdentity.consoleUID(), allowsControl: allowsControl,
                revision: revision)
        else { return false }
        if controller.activeLease != nil { _ = checkControlAccess() }
        orphanDeadline?.cancel()
        orphanDeadline = nil
        return true
    }

    private var desktopAccess: ApplicationLifetime.Access {
        guard installation?.matchesInstallation == true else { return .absent }
        return applications.access(for: SystemIdentity.consoleUID()) { applicationListener?.isConnected($0) == true }
    }

    /// Check native ownership at admission and renewal, including a claim from an already-running process.
    /// Revoking work still leaves health queries and ordinary shutdown available.
    func checkControlAccess() -> ApplicationLifetime.Access {
        checkControlAccess(desktopAccess, assertions: LidSleepAssertions.current)
    }

    /// Native queries may page in the assertion table, configd or the
    /// installation. Keep the revocation and expiry paths executable while
    /// they do so. No result is cached for a subsequent request.
    struct Identity: Sendable {
        let console: UInt32?
        let assertions: LidSleepAssertions
    }

    func verifyRenewal(_ complete: @escaping @ServiceActor @Sendable (Identity) -> Void) -> Bool {
        guard let installation else { return false }
        return renewalReads.submit(
            {
                let assertions = LidSleepAssertions.current()
                let uid = installation.matchesInstallation ? SystemIdentity.consoleUID() : nil
                return Identity(console: uid, assertions: assertions)
            }, complete: complete)
    }

    func checkControlAccess(_ identity: Identity) -> ApplicationLifetime.Access {
        let uid = installation?.isValid == true ? identity.console : nil
        let desktop = applications.access(for: uid) { applicationListener?.isConnected($0) == true }
        return checkControlAccess(desktop) { identity.assertions }
    }

    private func checkControlAccess(
        _ desktop: ApplicationLifetime.Access, assertions: () -> LidSleepAssertions
    ) -> ApplicationLifetime.Access {
        let hadLease = controller.activeLease != nil
        let access = controller.checkControlAccess(desktop, readAssertions: assertions)
        if hadLease, controller.activeLease == nil { scheduleSynchronization(after: 0) }
        return access
    }

    func applicationDisconnected(_ session: String) {
        switch applications.disconnect(session) {
        case .none: break
        case .lastApplication: scheduleOrphanRetirement(after: 0.5)
        case .uninstall: retire(removingInstallation: true)
        }
        if controller.activeLease != nil { _ = checkControlAccess() }
    }

    func requestRemoval(from session: String) -> Bool {
        guard retirement.installerManaged, installation?.matchesInstallation == true,
            applications.requestRemoval(from: session, consoleUID: SystemIdentity.consoleUID())
        else { return false }
        if controller.activeLease != nil { _ = checkControlAccess() }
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

    func synchronize() {
        installation?.check()
        // Idle notifications need no telemetry or state-file reconciliation.
        guard
            applications.retirement != nil || reconcileAt != nil
                || controller.nextCheckDelay(
                    now: ProcessInfo.processInfo.systemUptime, continuousNow: ContinuousTime.now()) != nil
        else { return }
        reconcileAt = nil
        refreshPower()
        do {
            if applications.retirement != nil {
                try controller.retire()
            } else {
                if controller.activeLease != nil { _ = controller.checkControlAccess(desktopAccess) }
                try controller.sweep(now: ProcessInfo.processInfo.systemUptime, consoleUID: SystemIdentity.consoleUID())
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
        refreshPower()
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
            refreshPower()
            do {
                try controller.retire()
                return
            } catch {
                logger.error("Shutdown restoration: \(error.localizedDescription, privacy: .public)")
            }
            Thread.sleep(forTimeInterval: 0.1)
        } while ProcessInfo.processInfo.systemUptime < deadline
    }

    func changed() {
        let anchor = DispatchTime.now()
        let now = ProcessInfo.processInfo.systemUptime
        let safetyDelay = controller.nextCheckDelay(now: now, continuousNow: ContinuousTime.now())
        // Lock contention may request a later retry, but cannot postpone the
        // independent safety deadline that must first stop a stalled writer.
        let delay = [safetyDelay, reconcileAt.map { $0 - now }].compactMap { $0 }.min()
        scheduler.update(active: controller.activeLease != nil, checkAfter: delay, measuredFrom: anchor)
    }

    private func handle(_ error: Error) {
        reconcileAt = min(
            reconcileAt ?? .infinity,
            ProcessInfo.processInfo.systemUptime + Configuration.recoveryRetryInterval)
        logger.error("Recovery will retry: \(error.localizedDescription, privacy: .public)")
    }
}
