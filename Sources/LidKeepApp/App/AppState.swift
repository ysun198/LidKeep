import AppKit
import Foundation
import LidKeepCore
import LidKeepSystem

@MainActor
final class AppState: ObservableObject {
    static let shared = AppState(
        registration: ServiceRegistration(), client: EngineClient(),
        powerSource: SystemPower(), defaults: UserDefaults.standard,
        desktopConflict: { DesktopCompatibility.conflict() }
    )

    private enum Work { case registration, command }
    private enum Admission {
        case available
        case working(Work, Task<Void, Never>)
        case restartReserved
        case exiting
    }

    @Published private var observations = EngineObservations() {
        didSet { synchronizeLidLock() }
    }
    @Published private var localPower: PowerSample
    @Published private var admission: Admission = .available
    @Published private(set) var message: String?
    @Published private(set) var loginEnabled = false
    @Published private(set) var lockOnClose: Bool
    @Published private(set) var lidLockResult: LidLockResult?
    @Published private(set) var lidLockUnavailable: String?
    private var lidLock: LidLockController?
    private var safetyStop: Task<Void, Never>?
    private static let lockPreference = "lockOnClose"
    @Published private(set) var options: RunOptions
    @Published private(set) var interruptions: InterruptionHistory
    private let registration: any ServiceRegistering
    private let client: any EngineServing
    private let powerSource: ApplicationPowerSource
    private let defaults: any PreferenceStore
    private let desktopConflict: @MainActor () -> SleepConflict?
    private let wait: (Duration) async throws -> Void
    private var actionRevision: UInt64 = 0
    private var timer: Timer?
    private var activity: NSObjectProtocol?
    private let maintenance = ServiceMaintenance()
    private var started = false
    private var diagnosticError: String?

    var phase: EngineObservations.Phase { observations.phase }
    var snapshot: EngineSnapshot? { observations.snapshot }
    var actionTask: Task<Void, Never>? {
        if let safetyStop { return safetyStop }
        if case .working(_, let task) = admission { return task }
        return nil
    }
    var isBusy: Bool { !available }
    private var stopping: Bool {
        if case .exiting = admission { return true }
        return false
    }

    init(
        registration: any ServiceRegistering, client: any EngineServing,
        powerSource: ApplicationPowerSource, defaults: any PreferenceStore,
        desktopConflict: @escaping @MainActor () -> SleepConflict?,
        wait: @escaping (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.registration = registration
        self.client = client
        self.powerSource = powerSource
        self.defaults = defaults
        self.desktopConflict = desktopConflict
        self.wait = wait
        // Login starts the menu-bar app, never a previous power-control session.
        localPower = powerSource.sample()
        lockOnClose = defaults.object(forKey: Self.lockPreference) as? Bool ?? true
        options = RunOptions(defaults: defaults)
        interruptions =
            defaults.data(forKey: InterruptionHistory.preferenceKey)
            .flatMap { try? JSONDecoder().decode(InterruptionHistory.self, from: $0) } ?? InterruptionHistory()
        client.lockOnClose = lockOnClose
        client.onSnapshot = { [weak self] value in
            guard let self, !self.stopping else { return }
            if self.accept(value, via: .push) { self.scheduleHeartbeat() }
        }
        let disconnected: () -> Void = { [weak self] in
            guard let self, !self.stopping else { return }
            self.connectionLost()
        }
        client.onDisconnect = disconnected
        registration.onDisconnect = { [weak self] in
            // Replies from Engine cannot establish readiness after the independent App attachment is lost.
            self?.client.invalidate()
            disconnected()
        }
    }

    private var session: SessionPresentation? { snapshot.map(SessionPresentation.init) }
    var keepingAwake: Bool { session?.keepsAwake == true }
    var enabled: Bool { session.map { $0 != .off } ?? false }
    var menuStatusDetail: String? { session == .waitingForAC ? session?.title : nil }
    var menuActionTitle: String {
        if session == .transitioning { return statusTitle }
        return enabled ? "关闭合盖运行" : "开启合盖运行"
    }
    var lidIsOpen: Bool { powerSource.sample().lidClosed == false }
    var onConflict: ((SleepConflict) -> Void)?
    var onSessionStarted: (() -> Void)?
    var onLidLockWarning: ((String) -> Void)?

    var lidLockWarning: String? {
        guard lockOnClose else { return nil }
        return lidLockUnavailable ?? lidLockResult?.warning
    }

    func attachLidLock(_ controller: LidLockController?) {
        lidLock?.onResult = nil
        lidLock?.synchronize(session: nil, reportedClosed: nil)
        lidLock = controller
        client.onConfirmLock = { [weak controller] link, session, deadline in
            await controller?.confirmLock(on: link, session: session, before: deadline) == true
        }
        client.onControl = { [weak controller] link, snapshot in controller?.receive(snapshot, on: link) }
        if controller == nil {
            lidLockUnavailable = "无法监听合盖，请重新打开 LidKeep"
        } else if controller?.available == false {
            lidLockUnavailable = "系统不支持自动锁屏，可在「通用」中关闭此功能"
        } else {
            lidLockUnavailable = nil
        }
        controller?.onResult = { [weak self] generation, result in
            guard let self, lockOnClose, !stopping,
                snapshot?.sessionGeneration == generation || phase == .connecting
            else { return }
            lidLockResult = result
            if result.requiresPause { stopUnprotectedSession(generation) }
            if let warning = result.warning { onLidLockWarning?(warning) }
        }
        synchronizeLidLock()
    }

    func setLockOnClose(_ enabled: Bool) {
        guard enabled != lockOnClose else { return }
        lockOnClose = enabled
        client.lockOnClose = enabled
        defaults.set(enabled, forKey: Self.lockPreference)
        lidLockResult = nil
        synchronizeLidLock()
    }

    private func synchronizeLidLock() {
        let enabled = lockOnClose && !stopping && safetyStop == nil
        if enabled && phase == .connecting {
            lidLock?.disconnect()
            return
        }
        if enabled, let snapshot, let engine = client.safetyLink {
            lidLock?.bind(snapshot, engine: engine, recovery: registration.safetyLink)
        } else {
            lidLock?.synchronize(
                session: enabled ? snapshot?.sessionGeneration : nil, applied: snapshot?.runningGeneration != nil,
                reportedClosed: snapshot?.power.lidClosed)
        }
        if enabled, keepingAwake, lidLockUnavailable != nil, let generation = snapshot?.sessionGeneration {
            stopUnprotectedSession(generation)
        }
    }

    /// Security revocation must not queue behind a settings edit or depend on notification access.
    /// A targeted pause cannot touch a replacement session. If the live owner cannot confirm
    /// restoration, withdraw its GUI attachment so independent Recovery can revoke the lease.
    private func stopUnprotectedSession(_ generation: String) {
        guard safetyStop == nil else { return }
        actionRevision &+= 1
        let revision = actionRevision
        let inFlight = lidLock?.stop(generation)
        safetyStop = Task { [weak self] in
            guard let self else { return }
            defer {
                safetyStop = nil
                synchronizeLidLock()
                scheduleHeartbeat()
                resumeReconnect()
            }
            @MainActor func stillResponsible() -> Bool {
                guard !stopping else { return false }
                if let current = snapshot?.sessionGeneration { return current == generation }
                return phase == .connecting || snapshot?.ownsSleepSetting == true
            }
            guard stillResponsible() else { return }
            if phase == .ready {
                do {
                    let restored: EngineSnapshot
                    if let inFlight {
                        restored = try await inFlight.value
                    } else {
                        restored = try await client.send(LidRevocation.pause(generation))
                    }
                    guard stillResponsible() else { return }
                    if revision == actionRevision, accept(restored), snapshot?.isIdle == true {
                        return
                    }
                } catch {
                    diagnosticError = error.localizedDescription
                }
            }
            guard stillResponsible() else { return }
            diagnosticError = "锁屏未确认，暂停未获确认，已撤销后台许可并请求独立恢复。"
            client.invalidate()
            registration.detachApplication()
            connectionLost()
        }
    }

    private func conflictBeforeStart() -> SleepConflict? {
        SleepConflict.assess(desktop: desktopConflict(), sleepDisabled: powerSource.readSleepDisabled())
    }

    /// Recovery can refuse an attempt before the desktop sees a cause. Only name a remedy backed by current evidence.
    private func conflictAfterDenial(_ value: EngineSnapshot) -> SleepConflict {
        if value.reason == .end(.lowBattery) { return .lowBattery }
        if value.reason == .end(.thermal) { return .thermal }
        return SleepConflict.assess(
            desktop: desktopConflict(), ownsSleepSetting: value.ownsSleepSetting,
            sleepDisabled: value.power.sleepDisabled)
            ?? .retry
    }

    func desktopApplicationsChanged() {
        guard started, phase != .reopen, !stopping else { return }
        maintenance.desktopChanged { [weak self] in
            guard let self else { return }
            do { try await self.registration.syncDesktopAdmission() } catch {
                self.diagnosticError = error.localizedDescription
            }
        }
    }

    var statusTitle: String {
        switch phase {
        case .unregistered: return "暂时不可用"
        case .approval: return "需要系统授权"
        case .connecting: return "正在准备…"
        case .ready: return session?.title ?? "正在准备…"
        case .reopen: return "请从“应用程序”重新打开 LidKeep"
        }
    }
    var power: PowerSample { snapshot?.power ?? localPower }
    var powerText: String {
        guard power.onAC || power.batteryPercent != nil else { return "电源状态未知" }
        let percent = power.batteryPercent.map { " · \($0)%" } ?? ""
        return (power.onAC ? "已连接充电器" : "未连接充电器") + percent
    }

    func start() {
        guard !started, available else { return }
        started = true
        prepare()
    }

    private var available: Bool {
        guard case .available = admission, safetyStop == nil else { return false }
        return phase != .reopen
    }

    private func connectionLost() {
        actionRevision &+= 1
        observations.disconnect()
        scheduleHeartbeat()
        guard started, phase != .reopen else {
            maintenance.retire()
            return
        }
        maintenance.disconnected()
        resumeReconnect()
    }

    private func resumeReconnect() {
        guard available, !maintenance.isReading else { return }
        maintenance.resume(wait: wait) { [weak self] in
            guard let self, self.available, !self.maintenance.isReading else { return .deferred }
            let services = self.registration.state()
            if !services.needsApproval && !services.canConnect {
                self.beginRegistration()
                await self.actionTask?.value
            } else {
                await self.refresh()
            }
            return .performed
        } exhausted: { [weak self] in
            guard let self, self.phase == .connecting else { return }
            self.observations.unavailable(needsApproval: false)
        }
    }

    private func scheduleHeartbeat(reset: Bool = false) {
        guard started, !stopping, enabled else {
            timer?.invalidate()
            timer = nil
            if let activity {
                ProcessInfo.processInfo.endActivity(activity)
                self.activity = nil
            }
            return
        }
        if activity == nil {
            // An explicit running session needs bounded main-loop heartbeats.
            // Allow system idle sleep; only prevent App Nap from delaying those.
            activity = ProcessInfo.processInfo.beginActivity(
                options: .userInitiatedAllowingIdleSystemSleep,
                reason: "LidKeep 合盖运行保护")
        }
        if let timer {
            if reset { timer.fireDate = Date(timeIntervalSinceNow: Configuration.heartbeatInterval) }
            return
        }
        let heartbeat = Timer(timeInterval: Configuration.heartbeatInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.refresh(checkRegistration: false) }
        }
        heartbeat.tolerance = 0.4
        timer = heartbeat
        RunLoop.main.add(heartbeat, forMode: .common)
    }

    @discardableResult
    private func accept(_ incoming: EngineSnapshot, via source: EngineObservations.Source = .reply) -> Bool {
        let wasPaused = snapshot?.mode == .paused
        let previousGeneration = snapshot?.sessionGeneration
        let value: EngineSnapshot
        let (outcome, preference) = observations.receive(incoming, via: source, keeping: options)
        if let preference { save(preference) }
        switch outcome {
        case .replaced:
            client.invalidate()
            connectionLost()
            return false
        case .ignored: return false
        case .duplicate: return true
        case .accepted(let latest): value = latest
        }
        let startsSession = wasPaused && value.mode != .paused
        updateInterruptions { $0.observe(value) }
        if localPower != value.power { localPower = value.power }
        if let generation = value.sessionGeneration,
            wasPaused || (previousGeneration != nil && previousGeneration != generation)
        {
            lidLockResult = nil
        }
        // fault-point: desktop.applied
        if startsSession { onSessionStarted?() }
        return true
    }

    func markInterruptionNotified(_ generation: String) {
        updateInterruptions { $0.markNotified(generation) }
    }

    private func updateInterruptions(_ operation: (inout InterruptionHistory) -> Void) {
        var history = interruptions
        operation(&history)
        guard history != interruptions else { return }
        if let data = try? JSONEncoder().encode(history) {
            defaults.set(data, forKey: InterruptionHistory.preferenceKey)
        }
        interruptions = history
    }

    func refresh(checkRegistration: Bool = true) async {
        guard available, checkRegistration || enabled else { return }
        await maintenance.refresh(checkRegistration: checkRegistration) { check in
            guard self.available else { return }
            await self.refreshOnce(checkRegistration: check)
        }
        scheduleHeartbeat()
        resumeReconnect()
    }

    private func refreshOnce(checkRegistration: Bool) async {
        let revision = actionRevision
        // A live XPC connection proves service availability. Re-read registration
        // on explicit refresh/reconnect, not on every owner heartbeat.
        if checkRegistration {
            let services = registration.state()
            if loginEnabled != services.loginEnabled { loginEnabled = services.loginEnabled }
            if !services.canConnect {
                if !services.installed { localPower = powerSource.sample() }
                if phase == .approval && !services.needsApproval {
                    prepare()
                    return
                }
                if !services.needsApproval, maintenance.reconnecting { return }
                maintenance.retire()
                observations.unavailable(needsApproval: services.needsApproval)
                client.invalidate()
                return
            }
        }
        if phase != .ready && phase != .connecting { observations.disconnect() }
        do {
            // Recheck recurring writers on explicit refresh and active heartbeats.
            // Recovery owns live assertion checks. Idle has no timer.
            try await registration.syncDesktopAdmission()
            guard revision == actionRevision, available else { return }
            let updated = try await client.send(enabled ? .heartbeat : .status)
            guard revision == actionRevision, available else { return }
            accept(updated)
            guard phase == .ready else { return }
            scheduleHeartbeat(reset: true)
            maintenance.resetRetry()
        } catch {
            guard revision == actionRevision, available else { return }
            diagnosticError = error.localizedDescription
            connectionLost()
        }
    }

    func prepare() {
        guard available else { return }
        message = nil
        maintenance.retire()
        beginRegistration()
    }

    private func beginRegistration() {
        runAction(.registration) { _ in
            self.observations.disconnect()
            try await self.registration.register()
        }
    }
    func openApproval() {
        guard available, phase == .approval else { return }
        registration.openApproval()
    }

    @discardableResult
    func setEnabled(_ enabled: Bool, inlineFeedback: Bool = false) -> Bool {
        guard canAcceptCommands else { return false }
        guard enabled != self.enabled else { return true }
        if enabled, lockOnClose, let warning = lidLockUnavailable {
            onLidLockWarning?(warning)
            return false
        }
        return apply(enabled ? .start : .pause, inlineFeedback: inlineFeedback)
    }

    /// Identifies one continuous opportunity to act. Repeated status samples do not change it.
    /// A new target, a lost connection or an intervening user action ends the interaction.
    struct Interaction: Equatable {
        fileprivate let revision: UInt64
        fileprivate let continuity: UInt64
    }

    var interaction: Interaction? {
        guard available, observations.target != nil else { return nil }
        return Interaction(revision: actionRevision, continuity: observations.continuity)
    }

    func accepts(_ origin: Interaction?) -> Bool {
        guard let origin else { return false }
        return origin == interaction
    }

    func prepareToggle() -> (@MainActor () -> Bool)? {
        guard let origin = interaction else { return nil }
        return { [weak self] in self?.toggle(from: origin) ?? false }
    }

    @discardableResult
    func toggle(from origin: Interaction) -> Bool {
        guard let current = interaction, current.revision == origin.revision else { return false }
        // A key-up after the session ended consumes the old press without beeping or starting again.
        guard current == origin else { return true }
        return setEnabled(!enabled)
    }

    var canAcceptCommands: Bool { interaction != nil }

    var isIdleForUpdate: Bool { canAcceptCommands && session == .off }

    func reserveUpdateRestart() -> Bool {
        guard isIdleForUpdate, lidIsOpen else { return false }
        actionRevision &+= 1
        admission = .restartReserved
        return true
    }

    func releaseUpdateRestart() {
        guard case .restartReserved = admission else { return }
        admission = .available
        resumeReconnect()
    }

    func selectAutoClose(_ choice: AutoClose) {
        // Explicitly selecting the same duration restarts a running timer.
        let timer = RunOptions.Countdown(choice, preferredMinutes: options.countdownMinutes)
        edit(.countdown(timer), restart: choice != .never)
    }

    func setCountdownEnabled(_ enabled: Bool) {
        guard enabled != options.countdownEnabled else { return }
        configureCountdown(minutes: options.countdownMinutes, enabled: enabled)
    }

    func configureCountdown(minutes: Int, enabled: Bool) {
        guard let choice = AutoClose(rawValue: minutes), choice != .never else { return }
        edit(.countdown(.init(enabled ? choice : .never, preferredMinutes: minutes)))
    }

    func selectBattery(_ choice: BatteryBehavior) {
        edit(.battery(.init(allowsBattery: choice == .keepRunning, stopPercent: options.batteryStop)))
    }

    func selectBatteryStopPercent(_ percent: Int) {
        guard options.allowsBattery, let threshold = BatteryStopPercent(rawValue: percent) else { return }
        edit(.battery(.init(allowsBattery: true, stopPercent: threshold)))
    }

    private func edit(_ edit: RunOptions.Edit, restart: Bool = false) {
        let selected = edit.applying(to: options)
        guard canAcceptCommands, restart || selected != options else { return }
        if !enabled || (!restart && selected.sessionOptions == options.sessionOptions) {
            save(selected, userInitiated: true)
        } else {
            apply(.edit(edit))
        }
    }

    private enum Action: Equatable {
        case start, pause
        case edit(RunOptions.Edit)

        func command(for options: RunOptions) -> EngineCommand {
            switch self {
            case .start: .start(options.sessionOptions)
            case .pause: .pause
            case .edit(let choice): choice.command
            }
        }
    }

    // Start the request budget before desktop preflight. A command can be
    // dispatched only while the observation behind the gesture is continuous.
    @discardableResult
    private func apply(_ action: Action, inlineFeedback: Bool = false) -> Bool {
        func report(_ conflict: SleepConflict) {
            if inlineFeedback { message = conflict.action } else { onConflict?(conflict) }
        }
        let command = action.command(for: options)
        guard canAcceptCommands, let target = observations.target,
            let request = try? EngineRequest(command, target: target, issuedAt: ContinuousTime.now())
        else { return false }
        let continuity = observations.continuity
        let opening = action == .start
        if opening, let conflict = conflictBeforeStart() {
            report(conflict)
            desktopApplicationsChanged()
            return false
        }
        runAction { revision in
            @MainActor func canDispatch() -> Bool {
                revision == self.actionRevision && self.observations.continuity == continuity && !self.stopping
            }
            guard canDispatch() else { return }
            if opening {
                try await self.registration.syncDesktopAdmission()
                guard canDispatch() else { return }
                if let conflict = self.conflictBeforeStart() {
                    report(conflict)
                    return
                }
            }
            let updated: EngineSnapshot
            do { updated = try await self.client.send(request) } catch {
                if opening, canDispatch() {
                    if let notice = self.conflictBeforeStart() {
                        report(notice)
                        return
                    }
                    // A different signed desktop or the independent root-side check can observe the conflict first.
                    if let status = try? await self.client.send(.status),
                        revision == self.actionRevision, self.phase == .ready, !self.stopping,
                        self.accept(status), !self.enabled, status.recoveryHealthy, status.desktopAllowsControl == false
                    {
                        report(self.conflictAfterDenial(status))
                        return
                    }
                }
                throw error
            }
            guard revision == self.actionRevision, self.phase == .ready, !self.stopping else { return }
            let source: EngineObservations.Source =
                if case .edit(let edit) = action { .edit(edit, target: request.target) } else { .reply }
            guard self.accept(updated, via: source) else { return }
            if opening, !self.enabled {
                self.diagnosticError = updated.lastError ?? updated.reason.rawValue
                report(self.conflictAfterDenial(updated))
                return
            }
            self.scheduleHeartbeat(reset: true)
            if let error = self.snapshot?.lastError {
                self.diagnosticError = error
                self.message = "操作未完成，请稍后重试。"
            }
        }
        return true
    }

    private func save(_ options: RunOptions, userInitiated: Bool = false) {
        guard self.options != options else { return }
        if userInitiated { actionRevision &+= 1 }
        self.options = options
        options.persist(in: defaults)
    }

    func setLoginEnabled(_ enabled: Bool) {
        runAction { _ in
            try self.registration.setLoginEnabled(enabled)
            self.loginEnabled = self.registration.state().loginEnabled
        }
    }

    func installationUnavailable() {
        guard phase != .reopen else { return }
        observations.retire()
        actionRevision &+= 1
        maintenance.retire()
        if case .working(.registration, let task) = admission { task.cancel() }
        scheduleHeartbeat()
    }

    private func reserveExit(uninstalling: Bool = false) -> Admission? {
        let previous = admission
        switch previous {
        case .exiting: return nil
        case .restartReserved where uninstalling: return nil
        default: break
        }
        admission = .exiting
        synchronizeLidLock()
        maintenance.retire()
        actionRevision &+= 1
        scheduleHeartbeat()
        return previous
    }

    private func finishOutstandingWork(_ previous: Admission) async {
        // Finish an already accepted command before sending pause.
        if case .working(let kind, let task) = previous {
            if kind == .registration { task.cancel() }
            await task.value
        }
    }

    private func resumeAfterFailedExit() {
        admission = .available
        // Reattach automatically without clearing the reason we stayed open.
        if started && available { beginRegistration() }
    }

    func beginUninstall(whileInstalled matches: @escaping @MainActor () -> Bool) -> Task<Void, Error>? {
        // A confirmation belongs to this installation. A filesystem event may still be queued.
        func current() -> Bool { phase != .reopen && matches() }
        guard current(), let previous = reserveExit(uninstalling: true) else { return nil }
        return Task {
            await finishOutstandingWork(previous)
            do {
                guard current() else { throw CancellationError() }
                let route = try await registration.prepareForMaintenance(.uninstall)
                guard current() else { throw CancellationError() }
                if route == .local {
                    // A previous attempt finished removing both jobs but left the App.
                    try ServiceRemovalConfirmation.requireRestored(powerSource)
                } else {
                    // Recovery seals admission and restores power on this same attachment.
                    try await registration.removeInstallation()
                }
                client.invalidate()
                if current() { try? registration.setLoginEnabled(false) }
            } catch {
                if !current() { installationUnavailable() }
                resumeAfterFailedExit()
                throw error
            }
        }
    }

    func beginQuit() -> Task<Bool, Never>? {
        guard let previous = reserveExit() else { return nil }
        return Task {
            await finishOutstandingWork(previous)
            // A copy rejected at launch must not contact another installation's workers.
            if !started && phase == .reopen { return true }
            return await restoreBeforeQuit()
        }
    }

    private func restoreBeforeQuit() async -> Bool {
        let services = registration.state()
        var acknowledgement: EngineSnapshot?
        if services.installed {
            do {
                let restored = try await client.send(.shutdown)
                if !restored.ownsSleepSetting { acknowledgement = restored }
            } catch { diagnosticError = error.localizedDescription }
        }
        client.invalidate()
        // Relinquish GUI lifetime before waiting. Independent Recovery must
        // also retire a session held by an auxiliary Engine connection.
        registration.detachApplication()
        do {
            if services.hasServices {
                if let acknowledgement {
                    localPower = try ServiceRemovalConfirmation.requireRestored(
                        powerSource, acknowledgement: acknowledgement)
                } else {
                    guard await waitForRestoration() else { throw ServiceError("尚未确认恢复电脑的休眠设置，请稍后重试。") }
                }
                try await registration.unregister()
            }
        } catch {
            diagnosticError = error.localizedDescription
            message = "暂时无法退出，请稍后重试。"
            resumeAfterFailedExit()
            return false
        }
        return true
    }

    private func waitForRestoration() async -> Bool {
        message = "正在等待电脑恢复原来的休眠设置。"
        for _ in 0..<28 {
            do {
                localPower = try ServiceRemovalConfirmation.requireRestored(powerSource)
                return true
            } catch { diagnosticError = error.localizedDescription }
            do { try await wait(.seconds(1)) } catch { return false }
        }
        return false
    }

    func copyDiagnostics(update: String?) -> Bool {
        let build = Configuration.buildNumber ?? "未知"
        var lines = [
            "LidKeep \(Configuration.version)（\(build)）",
            "macOS：\(ProcessInfo.processInfo.operatingSystemVersionString)",
            "复制时间：\(Date.now.formatted(.iso8601))",
            "状态：\(statusTitle)", "供电：\(powerText)",
            "系统禁止休眠：\(power.sleepDisabled.map(String.init) ?? "未知")",
        ]
        if let snapshot {
            lines += [
                "模式：\(snapshot.mode.rawValue)", "拥有设置：\(snapshot.ownsSleepSetting)",
                "全局禁眠已确认：\(snapshot.keepAwakeApplied)",
                "保护服务：\(snapshot.recoveryHealthy)", "后台版本：\(snapshot.version)",
            ]
            if let age = snapshot.recoveryHeartbeatAge { lines.append("保护心跳：\(String(format: "%.2f", age)) 秒前") }
            if let minutes = snapshot.autoCloseMinutes {
                lines.append("实际自动关闭：\(minutes == 0 ? "不自动关闭" : "\(minutes) 分钟")")
            }
            if let stop = snapshot.lastStop {
                if let observed = stop.observedReason { lines.append("恢复时观察到：\(observed.rawValue)") }
                lines += [
                    "最近关闭：\(stop.timestamp.formatted()) · \(stop.reason.rawValue) · \(stop.origin)",
                    "关闭时：充电器 \(stop.power.onAC)，电量 \(stop.power.batteryPercent.map(String.init) ?? "未知")%，热压力 \(stop.power.thermal.rawValue)",
                ]
            }
        }
        lines += [
            "自动关闭：\(options.autoClose.title)", "停止电量：≤ \(options.batteryStopPercent)%",
            "未连接充电器时：\(options.battery.title)",
        ]
        if enabled, let allowed = snapshot?.desktopAllowsControl {
            lines.append("桌面许可：\(allowed)")
        } else if !enabled, let conflict = desktopConflict() {
            lines.append("合盖控制：\(conflict.names.isEmpty ? conflict.action : conflict.names.joined(separator: "、"))")
        }
        if let update { lines.append(update) }
        lines.append(StatusMenuController.shared.diagnosticText)
        lines.append(GlobalShortcutController.shared.diagnosticText)
        lines.append("合盖时锁屏：\(lockOnClose ? "开" : "关")")
        if let lidLockUnavailable { lines.append(lidLockUnavailable) }
        if let lidLockResult { lines.append("最近合盖锁屏与熄屏：\(lidLockResult.rawValue)") }
        if let diagnosticError { lines.append("本次运行最近错误：\(diagnosticError)") }
        if let message { lines.append("说明：\(message)") }
        NSPasteboard.general.clearContents()
        return NSPasteboard.general.setString(lines.joined(separator: "\n"), forType: .string)
    }

    private func runAction(_ kind: Work = .command, _ action: @escaping (UInt64) async throws -> Void) {
        guard available else { return }
        actionRevision &+= 1
        let revision = actionRevision
        if kind == .command { message = nil }
        let task = Task {
            do {
                if revision == actionRevision, !stopping { try await action(revision) }
            } catch {
                diagnosticError = error.localizedDescription
                if revision == actionRevision && !stopping {
                    // Registration already has a bounded wait for system approval.
                    if kind == .registration { maintenance.resetRetry() }
                    message = "操作未完成，请稍后重试。"
                }
            }
            guard case .working = admission else { return }
            admission = .available
            scheduleHeartbeat()
            if revision != actionRevision, maintenance.reconnecting {
                resumeReconnect()
            } else {
                await refresh()
            }
        }
        admission = .working(kind, task)
    }
}
