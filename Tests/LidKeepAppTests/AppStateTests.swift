import AppKit
import LidKeepCore
import LidKeepSystem
import XCTest

@testable import LidKeepFeature

@MainActor
private final class FakeEngine: EngineServing {
    var safetyLink: ServiceChannel.Link? { nil }
    var onConfirmLock: ConfirmLidLock?
    var lockOnClose = true
    var onControl: (@Sendable (UUID, EngineSnapshot) -> Void)?
    var onSnapshot: ((EngineSnapshot) -> Void)?
    var onDisconnect: (() -> Void)?
    var requests: [EngineRequest] = []
    var commands: [EngineCommand] = []
    var result = snapshot()
    var respond: ((EngineCommand) async throws -> EngineSnapshot)?
    var invalidations = 0
    func invalidate() { invalidations += 1 }
    func send(_ request: EngineRequest) async throws -> EngineSnapshot {
        requests.append(request)
        let command = request.command
        commands.append(command)
        if let respond { return try await respond(command) }
        return result
    }
}

@MainActor
private final class FakeRegistration: ServiceRegistering {
    var safetyLink: ServiceChannel.Link? { nil }
    var onDisconnect: (() -> Void)?
    var current = ServiceRegistration.State(
        installed: true, needsApproval: false, hasServices: true, loginEnabled: false, applicationAttached: true)
    var unregisterCount = 0
    var registerCount = 0
    var onRegister: (() -> Void)?
    var onDetach: (() -> Void)?
    var onAdmission: (() -> Void)?
    var onRemoveInstallation: (() throws -> Void)?
    func syncDesktopAdmission() async throws { onAdmission?() }
    func state() -> ServiceRegistration.State { current }
    var removalRoute = ManagedServices.MaintenanceRoute.engine
    func prepareForMaintenance(_ action: ManagedServices.Maintenance) async throws -> ManagedServices.MaintenanceRoute {
        XCTAssertEqual(action, .uninstall)
        if removalRoute != .local { try await register() }
        return removalRoute
    }
    func register() async throws {
        registerCount += 1
        onRegister?()
        current = .init(
            installed: true, needsApproval: false, hasServices: true, loginEnabled: current.loginEnabled,
            applicationAttached: true)
    }
    func unregister() async throws {
        unregisterCount += 1
        current = .init(
            installed: false, needsApproval: false, hasServices: false, loginEnabled: current.loginEnabled,
            applicationAttached: false)
    }
    func detachApplication() {
        current = .init(
            installed: current.installed, needsApproval: current.needsApproval, hasServices: current.hasServices,
            loginEnabled: current.loginEnabled, applicationAttached: false)
        onDetach?()
    }
    func removeInstallation() async throws {
        XCTAssertTrue(current.applicationAttached)
        try onRemoveInstallation?()
        detachApplication()
        try await unregister()
    }
    func setLoginEnabled(_ enabled: Bool) throws {}
    func openApproval() {}
}

private func snapshot(
    _ mode: KeepMode = .paused, reason: KeepDecision = .end(.paused), owned: Bool = false, generation: String? = nil,
    minutes: Int = 30, battery: BatteryPolicy = BatteryPolicy(allowsBattery: false), idleID: UUID = UUID(),
    committedEdit: UUID? = nil
) -> EngineSnapshot {
    let session: EngineSnapshot.Session? =
        mode == .paused
        ? nil
        : .init(
            generation: generation ?? "fixture",
            timing: SessionTiming(minutes: mode == .timed ? minutes : 0, startingAt: 100)!,
            battery: battery, applied: owned)
    return EngineSnapshot(
        control: session.map { .running(session: $0) } ?? (owned ? .transitioning : .idle(id: idleID)), observedAt: 100,
        reason: reason, power: PowerSample(onAC: reason != .waitForAC, sleepDisabled: owned),
        ownsSleepSetting: owned, recoveryHealthy: true, committedEdit: committedEdit)
}

@MainActor
final class MemoryPreferences: PreferenceStore {
    private var values: [String: Any] = [:]
    func object(forKey key: String) -> Any? { values[key] }
    func integer(forKey key: String) -> Int { values[key] as? Int ?? 0 }
    func string(forKey key: String) -> String? { values[key] as? String }
    func data(forKey key: String) -> Data? { values[key] as? Data }
    func set(_ value: Any?, forKey key: String) { values[key] = value }
}

@MainActor
private final class Fixture {
    let defaults = MemoryPreferences()
    let engine = FakeEngine()
    let registration = FakeRegistration()
    let power = FakeAppPower()
    var conflict: SleepConflict?
    lazy var state = AppState(
        registration: registration, client: engine, powerSource: power,
        defaults: defaults, desktopConflict: { [weak self] in self?.conflict },
        wait: { _ in await Task.yield() })
    init(firstLaunch: Bool = false) {
        guard !firstLaunch else { return }
        defaults.set(30, forKey: "autoCloseMinutes")
        defaults.set("restoreSleep", forKey: "batteryBehavior")
    }
    func ready(_ value: EngineSnapshot = snapshot()) async -> AppState {
        engine.result = value
        await state.refresh()
        engine.commands.removeAll()
        return state
    }
}

private final class FakeAppPower: ApplicationPowerSource {
    var value = PowerSample(onAC: true, sleepDisabled: false)
    var controlReads = 0
    var onSample: () -> Void = {}
    func sample() -> PowerSample {
        let observed = value
        onSample()
        return observed
    }
    func readSleepDisabled() -> Bool? {
        controlReads += 1
        return value.sleepDisabled
    }
}

@MainActor
final class AppStateTests: XCTestCase {
    /// Wait for an observed transition, independent of the number of scheduler
    /// turns. A missing callback must fail its test without hanging the suite.
    private func waitUntil(
        _ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        let end = ContinuousClock.now + .seconds(6)
        while !condition() {
            guard ContinuousClock.now < end else {
                XCTFail("Missing asynchronous checkpoint", file: file, line: line)
                throw CancellationError()
            }
            try await Task.sleep(for: .milliseconds(1))
        }
    }

    private func makeFixture(firstLaunch: Bool = false) -> Fixture {
        _ = NSApplication.shared  // A menu test must also work when run by itself.
        let fixture = Fixture(firstLaunch: firstLaunch)
        addTeardownBlock { [weak fixture] in
            XCTAssertNil(fixture, "A fixture is retained after its test")
        }
        return fixture
    }

    func testInstallerIncludesSlowLaunchAndStatusRepliesInOneDeadline() async throws {
        let f = makeFixture()
        var clock: TimeInterval = 100
        f.engine.respond = { _ in
            clock += 8
            throw ServiceError("slow status")
        }
        do {
            try await LidKeepApplication.verifyInstallation(
                client: f.engine, power: f.power, deadline: clock + 30, now: { clock }, sleep: { clock += $0 },
                guiRunning: { clock >= 120 })
            XCTFail("A stalled service cannot confirm readiness")
        } catch is ServiceError {}
        XCTAssertEqual(f.engine.commands, [.status, .status])
        XCTAssertEqual(f.engine.requests.map { $0.deadline.expiresAt }, [128, 130])
    }

    func testInstallationCannotAcceptStatusFromARetiredLaunch() async {
        let f = makeFixture()
        var running = true
        var clock: TimeInterval = 1
        f.engine.respond = { _ in
            running = false
            return snapshot()
        }
        do {
            try await LidKeepApplication.verifyInstallation(
                client: f.engine, power: f.power, deadline: 2, now: { clock }, sleep: { clock += $0 },
                guiRunning: { running })
            XCTFail("A healthy daemon cannot stand in for a GUI that exited")
        } catch {}
        XCTAssertEqual(f.engine.commands, [.status])
    }

    func testInstallerNeedsAnIdleRestoredSnapshotBeforeTheDeadline() async throws {
        for late in [false, true] {
            let f = makeFixture()
            var clock: TimeInterval = 0
            f.engine.respond = { _ in
                if clock == 0 { return snapshot(.automatic, reason: .run, owned: true) }
                clock += late ? 30 : 1
                return snapshot()
            }
            do {
                try await LidKeepApplication.verifyInstallation(
                    client: f.engine, power: f.power, deadline: clock + 30, now: { clock }, sleep: { clock += $0 },
                    guiRunning: { true })
                XCTAssertFalse(late)
            } catch is ServiceError { XCTAssertTrue(late) }
            XCTAssertEqual(f.engine.commands, [.status, .status])
        }
    }

    func testGeneralSwitchSharesTheConfirmedSessionWithMenuAndShortcut() async {
        let f = makeFixture()
        let state = f.state
        let settings = GeneralSettingsView(state: state, shortcuts: .shared)
        let connecting = settings.runBinding
        _ = await f.ready()
        connecting.wrappedValue = true
        XCTAssertTrue(f.engine.commands.isEmpty)
        let start = settings.runBinding
        let options = state.options
        f.engine.result = snapshot(.timed, reason: .run, owned: true)
        start.wrappedValue = true
        start.wrappedValue = true
        XCTAssertFalse(state.canAcceptCommands)
        XCTAssertFalse(start.wrappedValue)
        await state.actionTask?.value
        XCTAssertTrue(start.wrappedValue)
        XCTAssertEqual(state.menuActionTitle, "关闭合盖运行")
        XCTAssertEqual(f.engine.commands.filter(\.changesSession), [.start(options.sessionOptions)])
        let stop = settings.runBinding
        f.engine.result = snapshot(reason: .end(.timerExpired))
        f.engine.onSnapshot?(f.engine.result)
        stop.wrappedValue = false
        start.wrappedValue = true
        XCTAssertFalse(settings.runBinding.wrappedValue)
        XCTAssertEqual(f.engine.commands.filter(\.changesSession).count, 1)
        f.engine.result = snapshot(.automatic, reason: .waitForAC)
        XCTAssertEqual(state.prepareToggle()?(), true)
        await state.actionTask?.value
        XCTAssertTrue(settings.runBinding.wrappedValue)
        XCTAssertEqual(state.menuStatusDetail, "连接充电器后生效")
        XCTAssertFalse(state.keepingAwake)
        f.engine.result = snapshot()
        settings.runBinding.wrappedValue = false
        await state.actionTask?.value
        XCTAssertEqual(f.engine.commands.filter(\.changesSession).last, .pause)
        XCTAssertFalse(settings.runBinding.wrappedValue)
        XCTAssertTrue(state.lockOnClose)
    }

    func testSettingsReportsConflictInlineAndRejectsDisconnectedGesture() async {
        let f = makeFixture(firstLaunch: true)
        let state = await f.ready()
        let settings = GeneralSettingsView(state: state, shortcuts: .shared)
        let run = settings.runBinding
        state.onConflict = { _ in XCTFail("Settings should not need the menu icon.") }
        f.conflict = .controllers([.application("Night Desk")])
        run.wrappedValue = true
        XCTAssertEqual(state.message, f.conflict?.action)
        XCTAssertFalse(run.wrappedValue)
        f.conflict = nil
        f.engine.onDisconnect?()
        await state.refresh()
        run.wrappedValue = true
        XCTAssertFalse(f.engine.commands.contains(where: \.changesSession))
    }

    func testLockPreferenceDefaultsOnAndDoesNotChangePowerPolicy() async {
        for firstLaunch in [true, false] {
            let f = makeFixture(firstLaunch: firstLaunch)
            let state = await f.ready(snapshot(.automatic, reason: .run, owned: true))
            let options = state.options
            let interaction = state.interaction
            XCTAssertTrue(state.lockOnClose)
            state.setLockOnClose(false)
            XCTAssertEqual(f.defaults.object(forKey: "lockOnClose") as? Bool, false)
            XCTAssertEqual(state.interaction, interaction)
            XCTAssertEqual(state.options, options)
            XCTAssertTrue(state.keepingAwake)
            XCTAssertTrue(f.engine.commands.isEmpty)
        }
        let f = makeFixture()
        f.defaults.set(false, forKey: "lockOnClose")
        XCTAssertFalse(f.state.lockOnClose)
    }

    func testNativeLockUnavailableRequiresExplicitOptOutBeforeStarting() async {
        let f = makeFixture()
        let state = await f.ready()
        state.attachLidLock(LidLockController(desktop: TestLidDesktop(available: false)))
        var warned = false
        state.onLidLockWarning = { _ in warned = true }
        XCTAssertFalse(state.setEnabled(true))
        XCTAssertTrue(warned)
        XCTAssertNotNil(state.lidLockWarning)
        XCTAssertTrue(f.engine.commands.isEmpty)
        state.setLockOnClose(false)
        XCTAssertNil(state.lidLockWarning)
        XCTAssertTrue(state.setEnabled(true))
        await state.actionTask?.value
        XCTAssertFalse(f.engine.commands.isEmpty)
    }

    func testUnconfirmedLockRelinquishesOnlyTheAffectedSessionWithoutNotificationPermission() async {
        let f = makeFixture()
        let id = UUID().uuidString
        let state = await f.ready(snapshot(.automatic, reason: .run, owned: true, generation: id))
        let desktop = TestLidDesktop()
        desktop.data.withLock {
            $0.closed = true
            $0.confirmLock = false
        }
        f.engine.result = snapshot()
        let lock = LidLockController(desktop: desktop, wait: { _ in })
        state.attachLidLock(lock)
        await lock.pending?.value
        await state.actionTask?.value
        XCTAssertEqual(f.engine.requests.filter { $0.command == .pause }.map(\.target), [.session(id)])
        XCTAssertFalse(state.keepingAwake)
        XCTAssertNotNil(state.lidLockWarning)
    }

    func testUnsafeSessionFallsBackToRecoveryWhenPauseIsRejectedOrIneffective() async {
        for rejected in [false, true] {
            let f = makeFixture()
            let active = snapshot(.automatic, reason: .run, owned: true, generation: UUID().uuidString)
            let state = await f.ready(active)
            f.engine.respond = { command in
                XCTAssertEqual(command, .pause)
                if rejected { throw EngineRequestError(message: "拒绝") }
                return active
            }
            let desktop = TestLidDesktop()
            desktop.data.withLock {
                $0.closed = true
                $0.confirmLock = false
            }
            let lock = LidLockController(desktop: desktop, wait: { _ in })
            state.attachLidLock(lock)
            await lock.pending?.value
            await state.actionTask?.value
            XCTAssertEqual(f.engine.commands, [.pause])
            XCTAssertEqual(f.engine.invalidations, 1)
            XCTAssertFalse(f.registration.current.applicationAttached)
            XCTAssertEqual(state.phase, .connecting)
            XCTAssertNotNil(state.lidLockWarning)
        }
    }

    func testFailedOldPauseCannotDetachANewerSession() async {
        let f = makeFixture()
        let id = UUID().uuidString
        let state = await f.ready(snapshot(.automatic, reason: .run, owned: true, generation: id))
        let desktop = TestLidDesktop()
        desktop.data.withLock {
            $0.closed = true
            $0.confirmLock = false
        }
        let replacement = snapshot(.automatic, reason: .run, owned: true, generation: UUID().uuidString)
        f.engine.respond = { [weak engine = f.engine] command in
            XCTAssertEqual(command, .pause)
            desktop.data.withLock { $0.closed = false }
            engine?.onSnapshot?(replacement)
            throw ReplyTimeout()
        }
        let lock = LidLockController(desktop: desktop, wait: { _ in })
        state.attachLidLock(lock)
        await lock.pending?.value
        await state.actionTask?.value
        XCTAssertEqual(state.snapshot?.sessionGeneration, replacement.sessionGeneration)
        XCTAssertNil(state.lidLockWarning)
        XCTAssertEqual(f.engine.requests.last?.target, .session(id))
        XCTAssertEqual(f.engine.invalidations, 0)
        XCTAssertTrue(f.registration.current.applicationAttached)
        XCTAssertTrue(state.keepingAwake)
    }

    func testLockFailureWithAnOutstandingEditPrioritizesRevocation() async {
        let f = makeFixture()
        let active = snapshot(.automatic, reason: .run, owned: true)
        let state = await f.ready(active)
        let entered = LockTestSignal()
        let release = LockTestSignal()
        let paused = LockTestSignal()
        f.engine.respond = { command in
            if case .setDuration = command {
                entered.signal()
                await release.wait()
                return active
            }
            if command == .pause { paused.signal() }
            return snapshot()
        }
        state.selectAutoClose(AutoClose(rawValue: 30)!)
        let edit = state.actionTask
        await entered.wait()
        let desktop = TestLidDesktop()
        desktop.data.withLock {
            $0.closed = true
            $0.confirmLock = false
        }
        let lock = LidLockController(desktop: desktop, wait: { _ in })
        state.attachLidLock(lock)
        await lock.pending?.value
        await paused.wait()
        release.signal()
        await edit?.value
        await state.actionTask?.value
        XCTAssertTrue(f.engine.requests.contains { $0.command == .pause && $0.target == .session("fixture") })
        XCTAssertFalse(state.keepingAwake)
    }

    func testConfirmedLockWithUncertainOrFailedDisplayNeverPausesWork() async {
        for display in [DisplayPower.unknown, .awake] {
            let f = makeFixture()
            let state = await f.ready(snapshot(.automatic, reason: .run, owned: true))
            let desktop = TestLidDesktop()
            desktop.data.withLock {
                $0.closed = true
                $0.display = display
                $0.confirmSleep = false
            }
            let lock = LidLockController(desktop: desktop, wait: { _ in })
            state.attachLidLock(lock)
            await lock.pending?.value
            XCTAssertNotNil(state.lidLockWarning)
            XCTAssertTrue(state.keepingAwake)
            XCTAssertTrue(f.engine.commands.isEmpty)
            XCTAssertTrue(f.registration.current.applicationAttached)
        }
    }

    func testAttachingWithoutALockProviderRevokesAnExistingProtectedRun() async {
        let f = makeFixture()
        let state = await f.ready(snapshot(.automatic, reason: .run, owned: true))
        f.engine.result = snapshot()
        state.attachLidLock(nil)
        await state.actionTask?.value
        XCTAssertNotNil(state.lidLockWarning)
        XCTAssertEqual(f.engine.commands, [.pause])
        XCTAssertFalse(state.keepingAwake)
    }

    func testOnlyAppliedRunCanArmAndRevocationCancelsWithoutRewritingPower() async {
        let f = makeFixture()
        let state = await f.ready()
        let desktop = TestLidDesktop()
        // Hold the worker before submission. MainActor ordering cannot delay it.
        let entered = LockTestSignal()
        let release = DispatchSemaphore(value: 0)
        desktop.data.withLock {
            $0.onConsoleRead = {
                entered.signal()
                _ = release.wait(timeout: .now() + 5)
            }
        }
        let lock = LidLockController(desktop: desktop, wait: { _ in })
        state.attachLidLock(lock)
        desktop.data.withLock { $0.closed = true }
        lock.lidChanged(closed: true)
        f.engine.onSnapshot?(snapshot(.automatic, reason: .waitForAC))
        XCTAssertNil(lock.pending)
        f.engine.onSnapshot?(snapshot(.automatic, reason: .run, owned: true))
        let job = lock.pending
        XCTAssertNotNil(job)
        await entered.wait()
        f.engine.onSnapshot?(snapshot(reason: .end(.thermal)))
        release.signal()
        await job?.value
        XCTAssertNil(lock.pending)
        XCTAssertEqual(desktop.state.locks, 0)
        XCTAssertTrue(f.engine.commands.isEmpty)
    }

    func testAnExpiredObservationCannotOfferAnotherEditOrAnnounceAStop() async throws {
        for reason in [KeepDecision.run, .waitForAC] {
            let active = snapshot(.timed, reason: reason, owned: reason == .run, minutes: 1)
            let expired = EngineSnapshot(
                control: active.control, observedAt: try XCTUnwrap(active.countdownDeadline), reason: reason,
                power: active.power, ownsSleepSetting: active.ownsSleepSetting, recoveryHealthy: true)
            let f = makeFixture()
            let state = await f.ready(expired)
            XCTAssertEqual(state.menuActionTitle, "正在切换…")
            XCTAssertNil(state.menuStatusDetail)
            XCTAssertFalse(state.canAcceptCommands)
            XCTAssertFalse(state.isIdleForUpdate)
            f.engine.onSnapshot?(snapshot(reason: .end(.timerExpired)))
            XCTAssertTrue(state.isIdleForUpdate)
        }
    }

    func testChargerHintRequiresBothAnACOnlySessionAndBatteryPower() async {
        for onAC in [false, true] {
            for allowsBattery in [false, true] {
                let f = makeFixture()
                var pending = snapshot(.automatic, reason: .waitForAC, battery: .init(allowsBattery: allowsBattery))
                pending.power.onAC = onAC
                let state = await f.ready(pending)
                let needsAC = !onAC && !allowsBattery
                XCTAssertEqual(state.menuStatusDetail, needsAC ? "连接充电器后生效" : nil)
                XCTAssertEqual(state.menuActionTitle, needsAC ? "关闭合盖运行" : "正在切换…")
                XCTAssertTrue(state.enabled)
                XCTAssertFalse(state.keepingAwake)
                XCTAssertFalse(state.isIdleForUpdate)
            }
        }
    }

    func testRemovalWithoutAnAcknowledgementRequiresTwoOffReadingsRegardlessOfTheLid() {
        let values: [Bool?] = [true, false, nil]
        for lid in values {
            for initial in values {
                for final in values {
                    let power = FakeAppPower()
                    power.value.lidClosed = lid
                    power.value.sleepDisabled = initial
                    power.onSample = { [unowned power] in power.value.sleepDisabled = final }
                    let accepted = try? ServiceRemovalConfirmation.requireRestored(power)
                    XCTAssertEqual(accepted != nil, initial == false && final == false)
                    if let accepted { XCTAssertEqual(accepted.lidClosed, lid) }
                    XCTAssertEqual(power.controlReads, 1)
                }
            }
        }
    }

    func testRemovalRequiresMatchingEvidenceBeforeAcceptingAnExternalSetting() {
        let values: [Bool?] = [true, false, nil]
        for external in [false, true] {
            for owned in [false, true] {
                for reported in values {
                    var ack = snapshot(reason: .end(external ? .externalSetting : .paused), owned: owned)
                    ack.power.sleepDisabled = reported
                    for initial in values {
                        for final in values {
                            let power = FakeAppPower()
                            power.value.sleepDisabled = initial
                            power.onSample = { [unowned power] in power.value.sleepDisabled = final }
                            let accepted = try? ServiceRemovalConfirmation.requireRestored(power, acknowledgement: ack)
                            let off = initial == false && final == false
                            let other = external && reported == true && initial == true && final == true
                            XCTAssertEqual(accepted != nil, !owned && (off || other))
                        }
                    }
                }
            }
        }
    }

    func testNoVisibleSessionDuringOpeningIsNotAnIdleAcknowledgement() async throws {
        let f = makeFixture()
        let pending = EngineSnapshot(
            control: .transitioning, observedAt: 0, reason: .end(.paused),
            power: f.power.sample(), ownsSleepSetting: false, recoveryHealthy: true)
        let state = await f.ready(pending)
        XCTAssertEqual(pending.mode, .paused)
        XCTAssertFalse(pending.isIdle)
        XCTAssertFalse(state.canAcceptCommands)
        XCTAssertFalse(state.isIdleForUpdate)
        XCTAssertNil(state.prepareToggle())
        XCTAssertThrowsError(try ServiceRemovalConfirmation.requireRestored(f.power, acknowledgement: pending))
        let settled = snapshot()
        f.engine.onSnapshot?(settled)
        XCTAssertTrue(state.canAcceptCommands)
        XCTAssertTrue(state.isIdleForUpdate)
        XCTAssertNoThrow(try ServiceRemovalConfirmation.requireRestored(f.power, acknowledgement: settled))
    }

    func testGestureContinuityAcrossOrderedAndDelayedServiceEvents() async throws {
        enum Event: CaseIterable {
            case newer, older, duplicate, newService, noTarget, replacement, disconnect, changePower
        }
        let idle = UUID()
        let laterIdle = UUID()
        for active in [false, true] {
            func observed(_ event: Event, _ revision: UInt64) -> EngineSnapshot {
                var value: EngineSnapshot
                switch event {
                case .noTarget: value = snapshot(owned: true)
                case .older, .duplicate, .replacement:
                    value =
                        active
                        ? snapshot(.timed, reason: .run, owned: true, generation: "B") : snapshot(idleID: laterIdle)
                case .changePower where active:
                    value = snapshot(.timed, reason: .waitForAC, generation: "A")
                default:
                    value =
                        active ? snapshot(.timed, reason: .run, owned: true, generation: "A") : snapshot(idleID: idle)
                }
                value.monitoring = MonitoringDiagnostics(
                    instance: event == .newService ? "new" : "original", active: active,
                    powerReads: revision, ownershipWrites: 0, guardianRequests: 0, revision: revision)
                return value
            }
            let initial = observed(.newer, 10)
            for a in Event.allCases {
                for b in Event.allCases {
                    for c in Event.allCases {
                        let events = [a, b, c]
                        let f = Fixture()
                        let state = await f.ready(initial)
                        let release = state.prepareToggle()
                        var drafts = AutomaticStopEdits()
                        let start = try XCTUnwrap(state.interaction)
                        drafts.type("81", from: start)
                        drafts.beginDrag(from: start, percent: 46)
                        var revision: UInt64 = 10
                        for event in events {
                            switch event {
                            case .disconnect:
                                f.engine.onDisconnect?()
                                await state.refresh()
                            case .older: f.engine.onSnapshot?(observed(event, 1))
                            case .duplicate: f.engine.onSnapshot?(observed(event, revision))
                            default:
                                revision += 1
                                f.engine.onSnapshot?(observed(event, revision))
                            }
                        }
                        f.engine.onSnapshot?(observed(.newer, revision + 1))
                        let preserves = events.allSatisfy { [.newer, .older, .duplicate, .changePower].contains($0) }
                        XCTAssertEqual(
                            drafts.countdown(in: state), preserves ? "81" : String(state.options.countdownMinutes))
                        XCTAssertEqual(drafts.percent(in: state), preserves ? 46 : state.options.batteryStopPercent)
                        _ = release?()
                        await state.actionTask?.value
                        let sent = f.engine.requests.filter { $0.command.changesSession }
                        XCTAssertEqual(sent.count, preserves ? 1 : 0, "active=\(active), \(events)")
                        if preserves { XCTAssertEqual(sent.first?.target, initial.control.target) }
                    }
                }
            }
        }
    }

    func testRunOptionsRoundTripWithIndependentPreferences() {
        let options = RunOptions(
            autoClose: .never, battery: .restoreSleep, batteryStop: BatteryStopPercent(rawValue: 33)!,
            countdownMinutes: 49)
        let saved = MemoryPreferences()
        options.persist(in: saved)
        XCTAssertEqual(RunOptions(defaults: saved), options)
        XCTAssertEqual(RunOptions(defaults: MemoryPreferences()), RunOptions())
    }

    func testUnreadablePowerIsNotReportedAsUnplugged() {
        let f = makeFixture()
        f.power.value = PowerSample(onAC: false)
        XCTAssertEqual(f.state.powerText, "电源状态未知")
    }

    func testExplicitIdleRefreshRechecksDesktopWithoutStartingOrPolling() async {
        let f = makeFixture()
        let state = await f.ready()
        var reports = 0
        f.registration.onAdmission = { reports += 1 }
        await state.refresh(checkRegistration: false)
        XCTAssertEqual(reports, 0)
        await state.refresh()
        XCTAssertEqual(reports, 1)
        XCTAssertEqual(f.engine.commands, [.status])
        XCTAssertFalse(state.enabled)
    }

    func testMenuIconUsesBothVectorEndpointsAndDoesNotRedrawStableState() throws {
        _ = NSApplication.shared
        var pictures: [Data] = []
        for active in [false, true] {
            var frames: [NSImage] = []
            let animator = StatusIconAnimator(render: { frames.append($0) }, refreshRate: { 60 })
            for _ in 0..<1_000 { animator.update(keepingAwake: active) }
            XCTAssertEqual(frames.count, 1)
            XCTAssertFalse(StatusIconAnimator.usesFallback)
            let image = try XCTUnwrap(frames.first)
            animator.redisplay()
            XCTAssertTrue(frames.last === image)
            XCTAssertEqual(frames.count, 2)
            XCTAssertTrue(image.isTemplate)
            XCTAssertEqual(image.size, NSSize(width: 24, height: 18))
            pictures.append(try XCTUnwrap(image.tiffRepresentation))
        }
        XCTAssertNotEqual(pictures[0], pictures[1])
    }

    func testStartBudgetIncludesDesktopPreflight() async throws {
        let f = makeFixture()
        let state = await f.ready()
        var preflight: TimeInterval?
        f.registration.onAdmission = { if preflight == nil { preflight = ContinuousTime.now() } }
        XCTAssertTrue(state.setEnabled(true))
        await state.actionTask?.value
        let request = try XCTUnwrap(f.engine.requests.first { $0.command.changesSession })
        XCTAssertLessThanOrEqual(request.issuedAt, try XCTUnwrap(preflight))
        XCTAssertFalse(request.isOpen(at: request.issuedAt + Configuration.engineRequestTimeout))
    }

    func testOnlyAnExplicitDeniedStartGivesAConcreteRemedy() async {
        for (reason, expected) in [
            (StopReason.thermal, "请等 Mac 降温后再开启。"), (.lowBattery, "请接上电源后再开启。"),
            (.systemStateUnknown, "请稍后重试。"),
        ] {
            let f = makeFixture()
            let state = await f.ready()
            var notices: [String] = []
            state.onConflict = { notices.append($0.action) }
            f.engine.result = snapshot(reason: .end(reason))
            f.engine.onSnapshot?(f.engine.result)
            XCTAssertTrue(notices.isEmpty)
            XCTAssertTrue(state.prepareToggle()?() ?? false)
            await state.actionTask?.value
            XCTAssertEqual(notices, [expected])
            XCTAssertNil(state.message)
            XCTAssertFalse(state.enabled)
        }
    }

    func testUnconfirmedTransitionsHaveOneNoninteractiveMenuRow() async {
        let f = makeFixture()
        let state = await f.ready()
        let controls = NativeStatusMenu(state: state, openSettings: { _ in }, quit: {})
        for sample in [snapshot(.paused, owned: true), snapshot(.automatic, reason: .run)] {
            f.engine.onSnapshot?(sample)
            controls.menuNeedsUpdate(controls.menu)
            XCTAssertEqual(controls.menu.items.first?.title, "正在切换…")
            XCTAssertEqual(controls.menu.items.first?.isEnabled, false)
            XCTAssertNil(state.menuStatusDetail)
            XCTAssertFalse(state.prepareToggle()?() ?? false)
            XCTAssertFalse(state.reserveUpdateRestart())
        }
        f.engine.onSnapshot?(snapshot())
        XCTAssertTrue(state.canAcceptCommands)
        XCTAssertTrue(f.engine.commands.isEmpty)
    }

    @MainActor
    func testKnownConflictStopsBothStartEntrypointsAndClearsWhenAppExits() async {
        let fixture = makeFixture()
        let state = await fixture.ready()
        fixture.conflict = .controllers([.application("UU 远程")])
        let updater = LidKeepUpdater(reserveRestart: { false }, releaseRestart: {})
        let controls = NativeStatusMenu(state: state, updater: updater, openSettings: { _ in }, quit: {})
        controls.menuWillOpen(controls.menu)
        let start = controls.menu.item(withTitle: "开启合盖运行")
        XCTAssertEqual(start?.isEnabled, true)
        XCTAssertNil(controls.menu.item(withTitle: "请先退出 UU 远程"))
        var events: [SleepConflict] = []
        var started = 0
        state.onConflict = { events.append($0) }
        state.onSessionStarted = { started += 1 }
        controls.menu.performActionForItem(at: controls.menu.index(of: start!))
        XCTAssertFalse(state.prepareToggle()?() ?? false)
        XCTAssertEqual(
            events, [.controllers([.application("UU 远程")]), .controllers([.application("UU 远程")])])
        XCTAssertTrue(fixture.engine.commands.isEmpty)
        XCTAssertNil(state.actionTask)
        XCTAssertEqual(started, 0)

        fixture.conflict = nil
        controls.menuNeedsUpdate(controls.menu)
        XCTAssertEqual(start?.isEnabled, true)
        XCTAssertNil(state.message)
        fixture.engine.result = snapshot(.timed, reason: .run, owned: true)
        state.setEnabled(true)
        await state.actionTask?.value
        XCTAssertTrue(fixture.engine.commands.contains(.start(state.options.sessionOptions)))
        XCTAssertEqual(started, 1)
    }

    @MainActor
    func testUnlistedLidClaimAndFailedScanVetoBothCommandsAndRequireAnExplicitRetry() async {
        let f = makeFixture()
        let state = await f.ready()
        var notices: [SleepConflict] = []
        state.onConflict = { notices.append($0) }
        for evidence in [SleepConflict.controllers([.application("Night Desk")]), .retry] {
            f.conflict = evidence
            XCTAssertFalse(state.setEnabled(true))
            XCTAssertFalse(state.prepareToggle()?() ?? true)
            XCTAssertEqual(Array(notices.suffix(2)), [evidence, evidence])
            XCTAssertTrue(f.engine.commands.isEmpty)
        }
        f.conflict = nil
        XCTAssertTrue(f.engine.commands.isEmpty)
        XCTAssertTrue(state.setEnabled(true))
        await state.actionTask?.value
        XCTAssertTrue(f.engine.commands.contains(.start(state.options.sessionOptions)))
    }

    func testIndependentVetoAfterLocalPreflightReportsAnAnonymousConflict() async {
        let f = makeFixture()
        let state = await f.ready()
        var blocked = snapshot()
        blocked.desktopAllowsControl = false
        f.engine.respond = { command in
            if command == .status { return blocked }
            throw ServiceError("Recovery declined admission")
        }
        var notices: [SleepConflict] = []
        state.onConflict = { notices.append($0) }
        XCTAssertTrue(state.setEnabled(true))
        await state.actionTask?.value
        XCTAssertEqual(notices, [.retry])
        XCTAssertFalse(state.enabled)
        XCTAssertNil(state.message)
    }

    func testInitialRefreshOrdersPushesBeforeMakingCommandsAvailable() async throws {
        for newest in [1, 2, 3] as [UInt64] {
            let f = makeFixture()
            let state = f.state
            func observation(_ revision: UInt64) -> EngineSnapshot {
                var value = snapshot()
                value.monitoring = MonitoringDiagnostics(
                    instance: "engine", active: false, powerReads: 0, ownershipWrites: 0, guardianRequests: 0,
                    revision: revision)
                return value
            }
            f.engine.respond = { [unowned f] _ in
                f.engine.onSnapshot?(observation(newest))
                f.engine.onSnapshot?(observation(1))
                XCTAssertFalse(f.state.canAcceptCommands)
                return observation(2)
            }
            await state.refresh()
            XCTAssertEqual(state.snapshot?.monitoring?.revision, max(newest, 2))
            XCTAssertTrue(state.canAcceptCommands)
        }
    }

    func testAnOlderStartDenialCannotPresentAConflictAfterNewerEvidence() async {
        for readsStatusAfterRejection in [false, true] {
            let f = makeFixture()
            var denied = snapshot(reason: .end(.conflictingTool))
            denied.desktopAllowsControl = false
            denied.monitoring = MonitoringDiagnostics(
                instance: "engine", active: false, powerReads: 0, ownershipWrites: 0, guardianRequests: 0, revision: 1)
            var current = snapshot()
            current.desktopAllowsControl = true
            current.monitoring = denied.monitoring
            current.monitoring?.revision = 2
            let state = await f.ready()
            var notices: [SleepConflict] = []
            state.onConflict = { notices.append($0) }
            defer { f.engine.respond = nil }
            f.engine.respond = { command in
                if case .start = command {
                    f.engine.onSnapshot?(current)
                    if readsStatusAfterRejection { throw EngineRequestError(message: "Admission declined") }
                }
                return denied
            }
            XCTAssertTrue(state.setEnabled(true))
            await state.actionTask?.value
            XCTAssertEqual(state.snapshot?.desktopAllowsControl, true)
            XCTAssertTrue(notices.isEmpty, "Outdated evidence must not prompt the user to quit another app.")
        }
    }

    func testStoppedStatusKeepsDiagnosticsOutOfTheMenu() async {
        let fixture = makeFixture()
        let state = await fixture.ready()
        for reason in [StopReason.engineLost, .recoveryLost, .thermal, .lowBattery, .systemStateUnknown, .waiting] {
            fixture.engine.onSnapshot?(snapshot(reason: .end(reason)))
            XCTAssertEqual(state.statusTitle, "已关闭")
            XCTAssertNil(state.message)
        }
        fixture.engine.onSnapshot?(snapshot(reason: .end(.conflictingTool)))
        XCTAssertEqual(state.statusTitle, "已关闭")
        XCTAssertNil(state.message)
    }

    func testPreflightUsesTheLiveSwitchAndRescansBeforeTheBackendCommand() async {
        let f = makeFixture()
        let state = await f.ready()
        var events: [SleepConflict] = []
        state.onConflict = { events.append($0) }
        f.power.value.sleepDisabled = true
        XCTAssertFalse(state.setEnabled(true))
        f.power.value.sleepDisabled = nil
        XCTAssertFalse(state.setEnabled(true))
        XCTAssertEqual(events, [.externalSetting, .retry])
        f.power.value.sleepDisabled = false
        f.registration.onAdmission = { [weak f] in f?.conflict = .controllers([.application("Aster")]) }
        XCTAssertTrue(state.setEnabled(true))
        await state.actionTask?.value
        XCTAssertEqual(events.last, .controllers([.application("Aster")]))
        XCTAssertFalse(
            f.engine.commands.contains {
                if case .start = $0 { return true }
                return false
            })
    }

    func testActiveHeartbeatRecordsTheStopWithoutNamingAnAppFromALaterScan() async {
        let f = makeFixture()
        let state = await f.ready()
        f.engine.onSnapshot?(snapshot(.automatic, reason: .run, owned: true, generation: "observed"))
        f.conflict = .controllers([.service("Mac mini Mode")])
        var admissions = 0
        f.registration.onAdmission = { admissions += 1 }
        var stopped = snapshot(reason: .end(.conflictingTool))
        stopped.lastStop = SessionStop(
            generation: "observed", reason: .conflictingTool, origin: "recovery",
            power: PowerSample(onAC: true, lidClosed: true, sleepDisabled: false))
        f.engine.result = stopped
        var notices: [SleepConflict] = []
        state.onConflict = { notices.append($0) }
        await state.refresh(checkRegistration: false)
        XCTAssertEqual(admissions, 1)
        XCTAssertTrue(notices.isEmpty)
        XCTAssertEqual(state.interruptions.latest?.generation, "observed")
        XCTAssertEqual(f.engine.commands, [.heartbeat])
    }

    func testOnlyAnObservedRunProducesARecordAndTheMenuCanRevisitIt() async throws {
        let f = makeFixture()
        let state = await f.ready()
        let controls = NativeStatusMenu(state: state, openSettings: { _ in }, quit: {})
        let row = try XCTUnwrap(
            controls.menu.items.first {
                ($0.view?.subviews.first as? NSTextField)?.stringValue == InterruptionRecord.title
            })
        XCTAssertTrue(row.isHidden)
        let reason = try XCTUnwrap(KeepPolicy.lostControlReason(false))
        var stopped = snapshot(reason: .end(reason))
        stopped.lastStop = SessionStop(
            generation: "observed", reason: reason, origin: "engine",
            power: PowerSample(onAC: true, lidClosed: true, sleepDisabled: false))
        f.engine.onSnapshot?(stopped)
        XCTAssertNil(state.interruptions.latest)
        f.engine.onSnapshot?(snapshot(.automatic, reason: .run, owned: true, generation: "observed"))
        f.engine.onSnapshot?(stopped)
        XCTAssertEqual(state.interruptions.pending?.generation, "observed")
        state.markInterruptionNotified("observed")
        f.engine.onSnapshot?(stopped)
        XCTAssertNil(state.interruptions.pending)
        controls.menuNeedsUpdate(controls.menu)
        XCTAssertFalse(row.isHidden)
        let label = try XCTUnwrap(row.view?.subviews.first as? NSTextField)
        XCTAssertEqual(label.stringValue, "合盖运行意外中断")
        XCTAssertNil(state.message)
        f.engine.onSnapshot?(snapshot(.automatic, reason: .run, owned: true, generation: "resumed"))
        controls.menuNeedsUpdate(controls.menu)
        XCTAssertTrue(row.isHidden)
    }

    func testAnInterruptedGenerationCanBeRecoveredAfterAppRestart() async throws {
        let f = makeFixture()
        let state = await f.ready()
        f.engine.onSnapshot?(snapshot(.automatic, reason: .run, owned: true, generation: "seen-running"))
        XCTAssertEqual(state.interruptions.runningGeneration, "seen-running")
        let samePreferences = AppState(
            registration: f.registration, client: f.engine, powerSource: f.power,
            defaults: f.defaults,
            desktopConflict: {
                XCTFail("A historical interruption must not rescan")
                return nil
            })
        var stopped = snapshot(reason: .end(.paused))
        stopped.lastStop = SessionStop(
            generation: "seen-running", reason: .externalSetting, origin: "recovery",
            power: PowerSample(onAC: true, lidClosed: true, sleepDisabled: false))
        f.engine.result = stopped
        await samePreferences.refresh()
        let original = try XCTUnwrap(samePreferences.interruptions.pending)
        samePreferences.markInterruptionNotified(original.generation)
        f.engine.onSnapshot?(stopped)
        XCTAssertEqual(samePreferences.interruptions.latest, original)
        XCTAssertNil(samePreferences.interruptions.pending)

        for reason in [StopReason.paused, .timerExpired, .lowBattery, .thermal] {
            let generation = reason.rawValue
            f.engine.onSnapshot?(snapshot(.automatic, reason: .run, owned: true, generation: generation))
            XCTAssertNil(samePreferences.interruptions.latest)
            stopped.lastStop = SessionStop(
                generation: generation, reason: reason, origin: "engine",
                power: PowerSample(onAC: true, lidClosed: false, sleepDisabled: true))
            f.engine.onSnapshot?(stopped)
            XCTAssertNil(samePreferences.interruptions.latest)
            XCTAssertNil(samePreferences.interruptions.pending)
        }
    }

    func testSavedInterruptionIdentitySurvivesRemovingPresentationDetails() throws {
        let legacy = Data(
            """
            {"generation":"previous","stoppedAt":0,"explanation":"合盖休眠设置发生了变化。"}
            """.utf8)
        let record = try JSONDecoder().decode(InterruptionRecord.self, from: legacy)
        XCTAssertEqual(record.generation, "previous")
        let encoded = try JSONEncoder().encode(record)
        XCTAssertEqual(try JSONSerialization.jsonObject(with: encoded) as? [String: String], ["generation": "previous"])
        XCTAssertEqual(try JSONDecoder().decode(InterruptionRecord.self, from: encoded), record)
    }

    func testMacMiniModeMatchesItsSystemControllerAcrossUpdates() {
        let path = "/Library/PrivilegedHelperTools/macmini-moded"
        let definition: [String: Any] = ["Label": "com.macminimode.daemon", "ProgramArguments": [path]]
        XCTAssertTrue(DesktopCompatibility.runsMacMiniModeController(definition))
        XCTAssertTrue(
            DesktopCompatibility.runsMacMiniModeController(definition.merging(["Program": path]) { _, b in b }))
        for override: [String: Any] in [
            ["Label": "other.daemon"], ["ProgramArguments": [path, "--dry-run"]],
            ["ProgramArguments": ["/tmp/macmini-moded"]], ["Program": "/bin/true"],
        ] {
            XCTAssertFalse(DesktopCompatibility.runsMacMiniModeController(definition.merging(override) { _, b in b }))
        }
    }

    func testConflictUsesTheNativeMenuStatusRowUntilItCloses() async throws {
        let fixture = makeFixture()
        let state = await fixture.ready()
        let controls = NativeStatusMenu(state: state, openSettings: { _ in }, quit: {})
        let action = SleepConflict.controllers([.application("UU 远程"), .service("Mac mini Mode")]).action
        controls.setStartConflictAction(action)
        let notice = try XCTUnwrap(
            controls.menu.items.first { ($0.view?.subviews.first as? NSTextField)?.stringValue == action })
        XCTAssertFalse(notice.isHidden)
        XCTAssertFalse(notice.isEnabled)
        controls.menuDidClose(controls.menu)
        controls.menuNeedsUpdate(controls.menu)
        XCTAssertTrue(notice.isHidden)
        XCTAssertNil(notice.view)
    }

    func testApprovalReturnPreparesConnectionBeforeAcceptingCommands() async {
        // Consent can enable the saved jobs or leave them needing registration again.
        for installed in [false, true] {
            let f = makeFixture()
            f.registration.current = .init(
                installed: false, needsApproval: true, hasServices: true,
                loginEnabled: false, applicationAttached: false)
            await f.state.refresh()
            XCTAssertEqual(f.state.phase, .approval)
            f.registration.current = .init(
                installed: installed, needsApproval: false, hasServices: installed,
                loginEnabled: false, applicationAttached: false)
            XCTAssertFalse(f.state.canAcceptCommands)
            await f.state.refresh()
            await f.state.actionTask?.value
            XCTAssertEqual(f.registration.registerCount, 1)
            XCTAssertEqual(f.state.phase, .ready)
            XCTAssertTrue(f.state.canAcceptCommands)
            XCTAssertFalse(f.state.enabled)
            XCTAssertEqual(f.engine.commands, [.status])
        }
    }

    func testSettingDraftsCommitOnlyOnceToTheOriginalTarget() async throws {
        enum Change: CaseIterable { case heartbeat, newTarget, lostAndReturned, disconnect, login, installationLost }
        for active in [true, false] {
            for duration in [true, false] {
                for change in Change.allCases {
                    let f = makeFixture(firstLaunch: true)
                    let original =
                        active
                        ? snapshot(.automatic, reason: .run, owned: true, battery: .init(allowsBattery: true))
                        : snapshot()
                    let state = await f.ready(original)
                    let start = try XCTUnwrap(state.interaction)
                    var edits = AutomaticStopEdits()
                    if duration {
                        edits.type(" 75 ", from: start)
                        XCTAssertEqual(edits.countdown(in: state), " 75 ")
                    } else {
                        edits.beginDrag(from: start, percent: state.options.batteryStopPercent)
                        edits.changePercent(35, from: start, in: state)
                        XCTAssertEqual(edits.percent(in: state), 35)
                    }
                    XCTAssertTrue(f.engine.commands.isEmpty)
                    switch change {
                    case .heartbeat: f.engine.onSnapshot?(original)
                    case .newTarget:
                        f.engine.onSnapshot?(
                            snapshot(
                                .automatic, reason: .run, owned: true, generation: "next",
                                battery: .init(allowsBattery: true)))
                    case .lostAndReturned:
                        f.engine.onSnapshot?(snapshot(owned: true))
                        f.engine.onSnapshot?(original)
                    case .disconnect:
                        f.engine.onDisconnect?()
                        await state.refresh()
                    case .login:
                        state.setLoginEnabled(true)
                        await state.actionTask?.value
                    case .installationLost:
                        state.installationUnavailable()
                    }
                    let before = state.options
                    if change != .heartbeat {
                        XCTAssertEqual(edits.countdown(in: state), String(before.countdownMinutes))
                        XCTAssertEqual(edits.percent(in: state), before.batteryStopPercent)
                    }
                    if !duration, let next = state.interaction { edits.changePercent(45, from: next, in: state) }
                    for _ in 0..<2 {
                        edits.commitCountdown(to: state)
                        edits.finishDrag(in: state)
                        await state.actionTask?.value
                    }
                    let editsSent = f.engine.requests.filter { $0.command.changesSession }
                    if active && change == .heartbeat {
                        XCTAssertEqual(editsSent.count, 1)
                        XCTAssertEqual(editsSent.first?.target, original.control.target)
                        let expected: EngineCommand =
                            duration
                            ? .setDuration(minutes: AutoClose(rawValue: 75)!)
                            : .updatePolicy(.init(allowsBattery: true, stopPercent: BatteryStopPercent(rawValue: 45)!))
                        XCTAssertEqual(editsSent.first?.command, expected)
                    } else {
                        XCTAssertTrue(editsSent.isEmpty)
                        if change != .heartbeat {
                            XCTAssertEqual(state.options, before)
                        } else {
                            XCTAssertEqual(
                                duration ? state.options.countdownMinutes : state.options.batteryStopPercent,
                                duration ? 75 : 45)
                        }
                    }
                }
            }
        }
    }

    func testDismissedInvalidDraftsAndKeyboardAdjustments() async throws {
        let f = makeFixture(firstLaunch: true)
        let state = await f.ready()
        var edits = AutomaticStopEdits()
        let start = try XCTUnwrap(state.interaction)
        for value in ["", "  ", "-1", "0", "1.5", "1441", String(repeating: "9", count: 32)] {
            edits.type(value, from: start)
            edits.commitCountdown(to: state)
            XCTAssertEqual(edits.countdown(in: state), "60")
            XCTAssertTrue(state.accepts(start))
        }
        edits.type("17", from: start)
        edits.cancelCountdown()
        edits.commitCountdown(to: state)
        XCTAssertFalse(state.options.countdownEnabled)
        edits.changePercent(36, from: start, in: state)
        XCTAssertEqual(edits.percent(in: state), 36)
        edits.changePercent(37, from: start, in: state)
        XCTAssertEqual(edits.percent(in: state), 36)
        edits.changePercent(37, from: try XCTUnwrap(state.interaction), in: state)
        XCTAssertEqual(edits.percent(in: state), 37)
        XCTAssertTrue(f.engine.commands.isEmpty)
    }

    func testMenuAcceptsFreshSelectionsAndNeverPersistsAnExpiredChoice() async throws {
        let f = makeFixture(firstLaunch: true)
        let state = await f.ready()
        let controls = NativeStatusMenu(state: state, openSettings: { _ in }, quit: {})
        let menu = controls.menu
        let choices = try XCTUnwrap(menu.item(withTitle: "倒计时")?.submenu)
        let index = choices.indexOfItem(withTitle: "15 分钟后")
        XCTAssertGreaterThanOrEqual(index, 0)
        for replacement in [true, false] {
            controls.menuNeedsUpdate(menu)
            controls.menuWillOpen(menu)
            let current = try XCTUnwrap(state.snapshot)
            if replacement { f.engine.onSnapshot?(snapshot()) }
            f.engine.onSnapshot?(current)
            controls.menuNeedsUpdate(choices)
            controls.menuDidClose(menu)
            choices.performActionForItem(at: index)
            XCTAssertEqual(state.options.minutes, replacement ? 0 : 15)
            XCTAssertEqual(RunOptions(defaults: f.defaults), state.options)
        }
        XCTAssertTrue(f.engine.commands.isEmpty)
    }

    func testMenuSelectionCannotTransferToAnotherSessionWhileTracking() async throws {
        enum Redraw: CaseIterable { case none, duringTracking, afterClose }
        for redraw in Redraw.allCases {
            for row in ["关闭合盖运行", "15 分钟后", "正常休眠", "40%"] {
                func active(_ name: String) -> EngineSnapshot {
                    snapshot(
                        .automatic, reason: .run, owned: true, generation: name, battery: .init(allowsBattery: true))
                }
                let f = makeFixture()
                let state = await f.ready(active("A"))
                let controls = NativeStatusMenu(state: state, openSettings: { _ in }, quit: {})
                let menu = controls.menu
                controls.menuNeedsUpdate(menu)
                controls.menuWillOpen(menu)
                let parent = try XCTUnwrap(
                    ([menu] + menu.items.compactMap(\.submenu)).first { $0.item(withTitle: row) != nil })
                let index = parent.indexOfItem(withTitle: row)
                XCTAssertTrue(parent.items[index].isEnabled, row)
                let b = active("B")
                f.engine.result = b
                f.engine.onSnapshot?(b)
                if redraw == .duringTracking { controls.menuNeedsUpdate(parent) }
                controls.menuDidClose(menu)
                if redraw == .afterClose {
                    await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                        DispatchQueue.main.async { done.resume() }
                    }
                }
                parent.performActionForItem(at: index)
                await state.actionTask?.value
                XCTAssertTrue(f.engine.commands.isEmpty, "\(row) redraw=\(redraw) \(f.engine.commands)")
            }
        }
    }

    func testMenuRestartUsesOnlyTheDisplayedUpdate() async throws {
        let f = makeFixture()
        let state = await f.ready()
        let updater = LidKeepUpdater(
            reserveRestart: state.reserveUpdateRestart, releaseRestart: state.releaseUpdateRestart)
        var installed = [String]()
        updater.recordReadyUpdate(version: "1.0", build: "1") { installed.append("1") }
        let controls = NativeStatusMenu(state: state, updater: updater, openSettings: { _ in }, quit: {})
        let menu = controls.menu
        controls.menuNeedsUpdate(menu)
        controls.menuWillOpen(menu)
        let index = menu.indexOfItem(withTitle: "重启更新至 1.0")
        XCTAssertGreaterThanOrEqual(index, 0)
        updater.recordReadyUpdate(version: "1.0", build: "2") { installed.append("2") }
        controls.menuDidClose(menu)
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async { done.resume() }
        }
        menu.performActionForItem(at: index)
        XCTAssertEqual(installed, [])
        XCTAssertTrue(state.canAcceptCommands)
        controls.menuNeedsUpdate(menu)
        controls.menuWillOpen(menu)
        controls.menuDidClose(menu)
        menu.performActionForItem(at: index)
        XCTAssertEqual(installed, ["2"])
        updater.restartCancelled()
    }

    func testNativeMenuFollowsUpdateRemindersAndBatteryPolicyWithoutStartingASession() async {
        let f = makeFixture()
        let state = await f.ready()
        let updater = LidKeepUpdater(
            reserveRestart: state.reserveUpdateRestart, releaseRestart: state.releaseUpdateRestart)
        let controls = NativeStatusMenu(state: state, updater: updater, openSettings: { _ in }, quit: {})
        func titles() -> [String] { controls.menu.items.filter { !$0.isHidden }.map(\.title) }
        func renderChanges() async {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                DispatchQueue.main.async { continuation.resume() }
            }
        }
        XCTAssertFalse(titles().contains("停止电量"))
        XCTAssertFalse(titles().contains { $0.hasPrefix("重启更新") })

        state.selectBattery(.keepRunning)
        state.selectBatteryStopPercent(37)
        await renderChanges()
        XCTAssertTrue(titles().contains("停止电量"))
        state.selectBattery(.restoreSleep)
        await renderChanges()
        XCTAssertFalse(titles().contains("停止电量"))
        XCTAssertEqual(state.options.batteryStopPercent, 37)

        var installations = 0
        updater.recordReadyUpdate(version: "0.33.1", build: "164") { installations += 1 }
        if let card = updater.readyUpdate?.desktopCard { updater.dismiss(for: card) }
        await renderChanges()
        XCTAssertTrue(titles().contains("重启更新至 0.33.1"))
        XCTAssertEqual(installations, 0)
        let updateIndex = controls.menu.items.firstIndex { $0.title == "重启更新至 0.33.1" }!
        controls.menuNeedsUpdate(controls.menu)
        controls.menuWillOpen(controls.menu)
        controls.menuDidClose(controls.menu)
        controls.menu.performActionForItem(at: updateIndex)
        XCTAssertEqual(installations, 1)
        await renderChanges()
        XCTAssertFalse(titles().contains("重启更新至 0.33.1"))
        XCTAssertFalse(state.canAcceptCommands)
        updater.restartCancelled()
        XCTAssertTrue(state.canAcceptCommands)
        f.engine.onSnapshot?(snapshot(.automatic, reason: .run, owned: true))
        await renderChanges()
        XCTAssertFalse(titles().contains("重启更新至 0.33.1"))
        updater.restart(.init(version: "0.33.1", build: "164"))
        XCTAssertEqual(installations, 1)
        XCTAssertTrue(f.engine.commands.isEmpty)
    }

    func testNativeMenuCountdownFollowsTheEngineDeadlineDuringTracking() async throws {
        let fixture = makeFixture()
        let state = await fixture.ready()
        var now: TimeInterval = 100
        let controls = NativeStatusMenu(
            state: state, updater: LidKeepUpdater(reserveRestart: { false }, releaseRestart: {}),
            now: { now }, openSettings: { _ in }, quit: {})
        let row = try XCTUnwrap(controls.menu.item(withTitle: "倒计时"))
        let choices = try XCTUnwrap(row.submenu)
        let itemCount = controls.menu.items.count
        XCTAssertNil(row.view)

        let active = snapshot(.timed, reason: .run, owned: true, minutes: 60)
        fixture.engine.onSnapshot?(active)
        controls.menuNeedsUpdate(controls.menu)
        controls.menuWillOpen(controls.menu)
        defer { controls.menuDidClose(controls.menu) }
        XCTAssertEqual(row.title, "01:00:00")

        func waitForTrackingTick(showing expected: String) {
            let timeout = Date(timeIntervalSinceNow: 2)
            while row.title != expected && Date() < timeout {
                if !RunLoop.main.run(mode: .eventTracking, before: timeout) { break }
            }
            XCTAssertEqual(row.title, expected)
        }
        now += 1
        waitForTrackingTick(showing: "59:59")
        XCTAssertTrue(row.submenu === choices)
        XCTAssertTrue(row.isEnabled)
        XCTAssertEqual(controls.menu.items.count, itemCount)
        XCTAssertTrue(fixture.engine.commands.isEmpty)

        let waiting = snapshot(.timed, reason: .waitForAC, minutes: 60)
        fixture.engine.onSnapshot?(waiting)
        now = 3_699.5
        controls.menuNeedsUpdate(controls.menu)
        XCTAssertEqual(row.title, "00:01")

        fixture.engine.onSnapshot?(snapshot(reason: .end(.timerExpired)))
        controls.menuNeedsUpdate(controls.menu)
        XCTAssertEqual(row.title, "倒计时")
        XCTAssertNil(row.attributedTitle)
    }

    func testRestartRequiresAnOpenLidAndAConfirmedStoppedSession() async {
        let f = makeFixture()
        let state = await f.ready()
        for status in [
            snapshot(.automatic, reason: .waitForAC),
            snapshot(.automatic, reason: .run, owned: true),
            snapshot(.paused, owned: true),
        ] {
            f.engine.onSnapshot?(status)
            XCTAssertFalse(state.reserveUpdateRestart())
        }
        f.engine.onDisconnect?()
        XCTAssertFalse(state.reserveUpdateRestart())
        _ = await f.ready()
        f.power.value.lidClosed = true
        XCTAssertFalse(state.reserveUpdateRestart())
        f.power.value.lidClosed = nil
        XCTAssertFalse(state.reserveUpdateRestart())
        f.power.value.lidClosed = false
        XCTAssertTrue(state.reserveUpdateRestart())
        XCTAssertFalse(state.reserveUpdateRestart())
        XCTAssertFalse(state.setEnabled(true))
        state.releaseUpdateRestart()
        XCTAssertTrue(state.canAcceptCommands)
    }

    func testCountdownSubmissionEnablesPreferenceWithoutStartingSession() async {
        let f = makeFixture()
        let state = await f.ready()
        state.selectAutoClose(.never)
        state.configureCountdown(minutes: 75, enabled: true)
        XCTAssertEqual(state.options.countdownMinutes, 75)
        XCTAssertTrue(state.options.countdownEnabled)
        XCTAssertEqual(f.defaults.integer(forKey: "autoCloseMinutes"), 75)
        XCTAssertEqual(f.defaults.integer(forKey: "countdownDurationMinutes"), 75)
        XCTAssertFalse(state.enabled)
        XCTAssertTrue(f.engine.commands.isEmpty)
    }

    func testDisabledCountdownDurationSurvivesActiveUntimedHeartbeat() async {
        let f = makeFixture()
        f.defaults.set(0, forKey: "autoCloseMinutes")
        let active = snapshot(.automatic, reason: .run, owned: true)
        let state = await f.ready(active)
        state.configureCountdown(minutes: 75, enabled: false)
        XCTAssertEqual(state.options.countdownMinutes, 75)
        XCTAssertFalse(state.options.countdownEnabled)
        XCTAssertTrue(f.engine.commands.isEmpty)
        await state.refresh()
        XCTAssertEqual(f.engine.commands, [.heartbeat])
        XCTAssertEqual(state.options.countdownMinutes, 75)
        XCTAssertTrue(state.enabled)
    }

    func testDurationEditExpiringInFlightNeverSendsStart() async {
        let f = makeFixture()
        let state = await f.ready(snapshot(.timed, reason: .run, owned: true))
        f.engine.result = snapshot(reason: .end(.timerExpired))
        state.configureCountdown(minutes: 75, enabled: true)
        await state.actionTask?.value
        XCTAssertEqual(f.engine.commands.first, .setDuration(minutes: AutoClose(rawValue: 75)!))
        XCTAssertFalse(
            f.engine.commands.contains {
                if case .start = $0 { return true }
                return false
            })
        XCTAssertFalse(state.enabled)
        XCTAssertEqual(state.options.countdownMinutes, 75)
    }

    func testOnlyNormalLimitsRetainAnEditAfterTheSessionEnds() async throws {
        for reason in StopReason.allCases {
            for duration in [true, false] {
                let f = makeFixture()
                let original = snapshot(.timed, reason: .run, owned: true)
                let state = await f.ready(original)
                var stopped = snapshot(reason: .end(reason))
                stopped.lastStop = SessionStop(
                    generation: try XCTUnwrap(original.sessionGeneration), reason: reason,
                    origin: "engine", power: stopped.power)
                f.engine.result = stopped
                if duration { state.selectAutoClose(.never) } else { state.selectBattery(.keepRunning) }
                await state.actionTask?.value
                let retained = reason == .timerExpired || reason == .lowBattery
                let saved = RunOptions(defaults: f.defaults)
                XCTAssertEqual(saved, state.options)
                XCTAssertEqual(saved.minutes, duration && retained ? 0 : 30, "\(reason)")
                XCTAssertEqual(saved.allowsBattery, !duration && retained, "\(reason)")
                XCTAssertFalse(state.enabled)
                XCTAssertEqual(f.engine.commands.filter(\.changesSession).count, 1)
            }
        }
    }

    func testAnIdlePowerPushCannotEraseTheChoiceAtExpiryOrTransferItToAnotherTarget() async throws {
        enum Order: CaseIterable { case replyOnly, same, newerPower, newIdle, successor }
        for order in Order.allCases {
            let f = makeFixture()
            let state = await f.ready(snapshot(.timed, reason: .run, owned: true))
            var expired = snapshot(reason: .end(.timerExpired))
            expired.monitoring = MonitoringDiagnostics(
                instance: "engine", active: false, powerReads: 1, ownershipWrites: 1, guardianRequests: 1, revision: 2)
            var latest = expired
            switch order {
            case .replyOnly, .same: break
            case .newerPower: latest.power.onAC = false
            case .newIdle: latest = snapshot(reason: .end(.timerExpired))
            case .successor: latest = snapshot(.timed, reason: .run, owned: true, generation: "next", minutes: 90)
            }
            if order != .same && order != .replyOnly {
                latest.monitoring = expired.monitoring
                latest.monitoring?.revision = 3
            }
            defer { f.engine.respond = nil }
            f.engine.respond = { command in
                guard command.changesSession else { return latest }
                if order != .replyOnly { f.engine.onSnapshot?(latest) }
                return expired
            }
            state.configureCountdown(minutes: 75, enabled: true)
            await state.actionTask?.value
            let expected = order == .newIdle ? 30 : (order == .successor ? 90 : 75)
            XCTAssertEqual(RunOptions(defaults: f.defaults).minutes, expected, "\(order)")
            XCTAssertEqual(state.snapshot, latest)
            XCTAssertEqual(f.engine.commands.filter(\.changesSession).count, 1)
        }
    }

    func testCommittedEditAndStopGiveTheSamePreferencesInEitherDeliveryOrder() async throws {
        enum Receipt: CaseIterable { case missing, match, newer, restoring, legacy }
        for observedCommit in [false, true] {
            for receipt in Receipt.allCases {
                let f = makeFixture()
                let original = snapshot(.timed, reason: .run, owned: true)
                let state = await f.ready(original)
                let id = receipt == .legacy ? nil : UUID()
                var committed = snapshot(.timed, reason: .run, owned: true, minutes: 75, committedEdit: id)
                committed.monitoring = MonitoringDiagnostics(
                    instance: "engine", active: true, powerReads: 1, ownershipWrites: 1, guardianRequests: 1,
                    revision: 2)
                let latest = receipt == .match || receipt == .restoring
                var stopped = snapshot(
                    reason: .end(.recoveryLost), owned: receipt == .restoring,
                    committedEdit: latest ? id : (receipt == .newer ? UUID() : nil))
                if !latest {
                    // Matching stop history alone cannot identify the last edit.
                    stopped.lastStop = SessionStop(
                        generation: try XCTUnwrap(original.sessionGeneration), reason: .recoveryLost,
                        origin: "engine", power: stopped.power)
                }
                stopped.monitoring = MonitoringDiagnostics(
                    instance: "engine", active: false, powerReads: 2, ownershipWrites: 2, guardianRequests: 1,
                    revision: 3)
                defer { f.engine.respond = nil }
                f.engine.respond = { command in
                    guard command.changesSession else { return stopped }
                    if observedCommit { f.engine.onSnapshot?(committed) }
                    f.engine.onSnapshot?(stopped)
                    return committed
                }
                state.configureCountdown(minutes: 75, enabled: true)
                await state.actionTask?.value
                XCTAssertEqual(RunOptions(defaults: f.defaults).minutes, observedCommit || latest ? 75 : 30)
                XCTAssertEqual(state.snapshot, stopped)
                XCTAssertEqual(state.enabled, receipt == .restoring)
                XCTAssertFalse(state.keepingAwake)
            }
        }
    }

    func testLocalCountdownLengthFollowsTheExactEditDespiteReordering() async {
        for newEdit in [false, true] {
            for running in [false, true] {
                let f = makeFixture()
                let state = await f.ready(snapshot(.timed, reason: .run, owned: true))
                let id = UUID()
                var committed = snapshot(.automatic, reason: .run, owned: true, committedEdit: id)
                committed.monitoring = MonitoringDiagnostics(
                    instance: "engine", active: true, powerReads: 1, ownershipWrites: 1, guardianRequests: 1,
                    revision: 2)
                var latest = snapshot(
                    running ? .automatic : .paused, reason: running ? .run : .end(.paused), owned: running,
                    committedEdit: newEdit ? UUID() : id)
                latest.monitoring = committed.monitoring
                latest.monitoring?.revision = 3
                latest.monitoring?.active = running
                defer { f.engine.respond = nil }
                f.engine.respond = { command in
                    guard command.changesSession else { return latest }
                    f.engine.onSnapshot?(latest)
                    return committed
                }
                state.configureCountdown(minutes: 75, enabled: false)
                await state.actionTask?.value
                XCTAssertEqual(state.snapshot, latest)
                XCTAssertEqual(state.options.countdownEnabled, !running && newEdit)
                XCTAssertEqual(state.options.countdownMinutes, newEdit ? 30 : 75)
                XCTAssertEqual(state.options, RunOptions(defaults: f.defaults))
                XCTAssertEqual(f.engine.commands.filter(\.changesSession), [.setDuration(minutes: .never)])
            }
        }
    }

    func testDisablingCountdownKeepsOnlyTheLocalLengthAlongsideConfirmedSettings() async {
        let f = makeFixture()
        let state = await f.ready(snapshot(.timed, reason: .run, owned: true))
        f.engine.result = snapshot(.automatic, reason: .run, owned: true)
        state.configureCountdown(minutes: 75, enabled: false)
        await state.actionTask?.value
        XCTAssertEqual(f.engine.commands.filter(\.changesSession), [.setDuration(minutes: .never)])
        XCTAssertEqual(state.options.countdownMinutes, 75)
        XCTAssertFalse(state.options.countdownEnabled)
        XCTAssertEqual(state.options, RunOptions(defaults: f.defaults))
    }

    func testOffPreferencesNeverStartSession() async {
        let f = makeFixture()
        let state = await f.ready()
        let customTime = AutoClose(rawValue: 60)!
        state.selectAutoClose(customTime)
        // Threshold edits are inactive when the battery policy is normal sleep.
        state.selectBatteryStopPercent(37)
        XCTAssertEqual(state.options.batteryStopPercent, Configuration.batteryCutoff)
        state.selectBattery(.keepRunning)
        state.selectBatteryStopPercent(37)
        for invalid in [0, 1, 10, 19, 100] {
            state.selectBatteryStopPercent(invalid)
            XCTAssertEqual(state.options.batteryStopPercent, 37)
        }
        XCTAssertFalse(state.enabled)
        XCTAssertTrue(f.engine.commands.isEmpty)
        XCTAssertEqual(
            state.options,
            RunOptions(autoClose: customTime, battery: .keepRunning, batteryStop: BatteryStopPercent(rawValue: 37)!))
        XCTAssertEqual(f.defaults.integer(forKey: "autoCloseMinutes"), 60)
        XCTAssertEqual(f.defaults.integer(forKey: "batteryStopPercent"), 37)
        let awake = snapshot(.timed, reason: .run, owned: true, minutes: 60, battery: state.options.batteryPolicy)
        f.engine.result = awake
        let press = state.prepareToggle()
        XCTAssertNotNil(press)
        XCTAssertTrue(press?() == true)
        // A second gesture while this command is in flight is not queued.
        XCTAssertNil(state.prepareToggle())
        XCTAssertFalse(state.prepareToggle()?() ?? false)
        await state.actionTask?.value
        XCTAssertEqual(
            f.engine.commands.first,
            .start(
                SessionOptions(
                    autoCloseMinutes: AutoClose(rawValue: 60)!,
                    battery: BatteryPolicy(allowsBattery: true, stopPercent: BatteryStopPercent(rawValue: 37)!))))
        XCTAssertEqual(
            state.options,
            RunOptions(autoClose: customTime, battery: .keepRunning, batteryStop: BatteryStopPercent(rawValue: 37)!))
        f.engine.result = snapshot()
        XCTAssertTrue(state.prepareToggle()?() ?? false)
        await state.actionTask?.value
        XCTAssertTrue(f.engine.commands.contains(.pause))
    }

    func testReleaseCannotReuseAnOlderIdlePeriod() async {
        let active = snapshot(.timed, reason: .run, owned: true)
        for intermediate in [active, snapshot(owned: true)] {
            let f = makeFixture()
            let state = await f.ready()
            let release = state.prepareToggle()
            f.engine.onSnapshot?(intermediate)
            f.engine.onSnapshot?(snapshot())
            _ = release?()
            await state.actionTask?.value
            XCTAssertFalse(f.engine.commands.contains(where: \.changesSession))
        }
    }

    func testFailedRefreshBreaksTheGestureEvenWhenTheSameServiceReturnsIdle() async {
        let f = makeFixture()
        let state = await f.ready()
        let release = state.prepareToggle()
        f.engine.respond = { _ in throw ServiceError("connection lost") }
        await state.refresh()
        XCTAssertEqual(state.phase, .connecting)
        f.engine.respond = nil
        await state.refresh()
        _ = release?()
        await state.actionTask?.value
        XCTAssertFalse(f.engine.commands.contains(where: \.changesSession))
    }

    func testDesktopAdmissionCannotTransferAStartToANewIdlePeriod() async {
        let f = makeFixture()
        let state = await f.ready()
        f.registration.onAdmission = { [weak f] in
            f?.registration.onAdmission = nil
            f?.engine.onSnapshot?(snapshot(.automatic, reason: .run, owned: true))
            f?.engine.onSnapshot?(snapshot())
        }
        XCTAssertTrue(state.setEnabled(true))
        await state.actionTask?.value
        XCTAssertFalse(f.engine.commands.contains(where: \.changesSession))
    }

    func testQueuedPauseAndEditsCannotTargetTheNextSession() async {
        for action in 0..<3 {
            let f = makeFixture()
            let state = await f.ready(snapshot(.timed, reason: .run, owned: true, generation: "A"))
            switch action {
            case 0: XCTAssertTrue(state.setEnabled(false))
            case 1: state.selectBattery(.keepRunning)
            default: state.selectAutoClose(.never)
            }
            f.engine.result = snapshot(.timed, reason: .run, owned: true, generation: "B")
            f.engine.onSnapshot?(f.engine.result)
            await state.actionTask?.value
            XCTAssertFalse(f.engine.commands.contains(where: \.changesSession))
            XCTAssertEqual(state.snapshot?.sessionGeneration, "B")
        }
    }

    func testAKeyPressCannotPauseAReplacementSession() async {
        let f = makeFixture()
        let state = await f.ready(snapshot(.timed, reason: .run, owned: true, generation: "A"))
        let release = state.prepareToggle()
        f.engine.onSnapshot?(snapshot(.timed, reason: .run, owned: true, generation: "B"))
        _ = release?()
        await state.actionTask?.value
        XCTAssertTrue(f.engine.commands.isEmpty)
        XCTAssertEqual(state.snapshot?.sessionGeneration, "B")
    }

    func testConnectingDropsOldBufferedEvidenceOnDisconnectAndNewServiceIdentity() async {
        for disconnected in [false, true] {
            let f = makeFixture()
            var earlier = snapshot(.timed, reason: .run, owned: true, generation: "old")
            earlier.monitoring = MonitoringDiagnostics(
                instance: "old", active: true, powerReads: 1, ownershipWrites: 2, guardianRequests: 1, revision: 30)
            f.engine.onSnapshot?(earlier)
            if disconnected { f.engine.onDisconnect?() }
            var next = snapshot()
            next.monitoring = MonitoringDiagnostics(
                instance: disconnected ? "old" : "new", active: false, powerReads: 0, ownershipWrites: 0,
                guardianRequests: 0, revision: 1)
            let state = await f.ready(next)
            XCTAssertFalse(state.enabled)
            XCTAssertEqual(state.snapshot?.monitoring?.revision, 1)
        }
    }

    func testAnotherInstanceMustReconnectBeforeReplacingConfirmedSettings() async throws {
        for viaPush in [false, true] {
            let f = makeFixture()
            var current = snapshot(.timed, reason: .run, owned: true)
            current.monitoring = MonitoringDiagnostics(
                instance: "A", active: true, powerReads: 1, ownershipWrites: 1, guardianRequests: 1, revision: 56)
            let state = await f.ready(current)
            var other = snapshot(.timed, reason: .run, owned: true, generation: "B", minutes: 90)
            other.monitoring = MonitoringDiagnostics(
                instance: "B", active: true, powerReads: 1, ownershipWrites: 1, guardianRequests: 1, revision: 1)
            if viaPush {
                f.engine.onSnapshot?(other)
            } else {
                f.engine.result = other
                await state.refresh()
            }
            XCTAssertEqual(f.engine.invalidations, 1)
            XCTAssertEqual(state.phase, .connecting)
            XCTAssertNil(state.interaction)
            XCTAssertEqual(state.options.minutes, 30)
            f.engine.result = other
            await state.refresh()
            XCTAssertEqual(state.phase, .ready)
            XCTAssertEqual(state.options.minutes, 90)
            XCTAssertEqual(f.engine.commands.filter(\.changesSession), [])
        }
    }

    func testBatteryEditAfterExpiryOnlySavesPreference() async {
        let f = makeFixture()
        let state = await f.ready(snapshot(reason: .end(.timerExpired)))
        state.selectBattery(.keepRunning)
        XCTAssertFalse(state.enabled)
        XCTAssertEqual(state.options.battery, .keepRunning)
        XCTAssertTrue(f.engine.commands.isEmpty)
        // The stop can arrive between key down and key up. An intended Off
        // must stay Off, even though the current toggle state has changed.
        f.engine.onSnapshot?(snapshot(.timed, reason: .run, owned: true))
        let offGesture = state.prepareToggle()
        f.engine.onSnapshot?(snapshot(reason: .end(.timerExpired)))
        XCTAssertTrue(offGesture?() == true)
        XCTAssertTrue(f.engine.commands.isEmpty)
        f.engine.onDisconnect?()
        XCTAssertEqual(state.phase, .connecting)
        XCTAssertNil(state.prepareToggle())
        XCTAssertFalse(state.prepareToggle()?() ?? false)
        for needsApproval in [true, false] {
            f.engine.onDisconnect?()
            f.registration.current = .init(
                installed: false, needsApproval: needsApproval, hasServices: needsApproval,
                loginEnabled: false, applicationAttached: false)
            await state.refresh()
            XCTAssertEqual(state.phase, needsApproval ? .approval : .unregistered)
            XCTAssertNil(state.prepareToggle())
            XCTAssertFalse(state.prepareToggle()?() ?? false)
        }
    }

    func testBatteryEditRequiresActiveSessionWithoutRestartingDeadline() async {
        func running(_ minutes: Int, _ allowsBattery: Bool, _ threshold: Int) -> EngineSnapshot {
            snapshot(
                .timed, reason: .run, owned: true, minutes: minutes,
                battery: BatteryPolicy(
                    allowsBattery: allowsBattery, stopPercent: BatteryStopPercent(rawValue: threshold)!))
        }
        let f = makeFixture()
        let state = await f.ready(snapshot(.timed, reason: .run, owned: true))
        f.engine.result = running(30, true, 20)
        state.selectBattery(.keepRunning)
        await state.actionTask?.value
        XCTAssertEqual(
            f.engine.commands.first,
            .updatePolicy(BatteryPolicy(allowsBattery: true, stopPercent: .minimum)))
        f.engine.result = running(30, true, 35)
        state.selectBatteryStopPercent(35)
        await state.actionTask?.value
        XCTAssertTrue(
            f.engine.commands.contains(
                .updatePolicy(BatteryPolicy(allowsBattery: true, stopPercent: BatteryStopPercent(rawValue: 35)!))))
        // Native menu commands have one intent each; duration changes restart,
        // while a battery-policy change preserves the current deadline.
        f.engine.result = running(90, true, 35)
        state.selectAutoClose(AutoClose(rawValue: 90)!)
        await state.actionTask?.value
        XCTAssertTrue(f.engine.commands.contains(.setDuration(minutes: AutoClose(rawValue: 90)!)))
        f.engine.result = running(90, false, 35)
        state.selectBattery(.restoreSleep)
        await state.actionTask?.value
        XCTAssertTrue(
            f.engine.commands.contains(
                .updatePolicy(BatteryPolicy(allowsBattery: false, stopPercent: BatteryStopPercent(rawValue: 35)!))))

        f.engine.result = snapshot()
        let beforeOff = f.engine.commands.count
        state.setEnabled(false)
        await state.actionTask?.value
        XCTAssertEqual(f.engine.commands[beforeOff], .pause)
        XCTAssertFalse(f.engine.commands.dropFirst(beforeOff).contains { $0.changesSession && $0 != .pause })
        XCTAssertFalse(state.enabled)

        // Preferences are saved before the one explicit start command.
        let beforePreferences = f.engine.commands.count
        state.selectAutoClose(AutoClose(rawValue: 120)!)
        state.selectBattery(.keepRunning)
        state.selectBatteryStopPercent(33)
        XCTAssertEqual(f.engine.commands.count, beforePreferences)
        f.engine.result = running(120, true, 33)
        state.setEnabled(true)
        await state.actionTask?.value
        XCTAssertEqual(
            f.engine.commands[beforePreferences],
            .start(
                SessionOptions(
                    autoCloseMinutes: AutoClose(rawValue: 120)!,
                    battery: BatteryPolicy(allowsBattery: true, stopPercent: BatteryStopPercent(rawValue: 33)!))))
        XCTAssertEqual(
            f.engine.commands.dropFirst(beforePreferences).filter { $0.changesSession && $0 != .pause }.count, 1)

        f.engine.result = running(60, true, 33)
        let beforeDuration = f.engine.commands.count
        state.selectAutoClose(AutoClose(rawValue: 60)!)
        await state.actionTask?.value
        XCTAssertEqual(
            f.engine.commands.dropFirst(beforeDuration).filter { $0.changesSession && $0 != .pause },
            [.setDuration(minutes: AutoClose(rawValue: 60)!)])
        f.engine.result = running(60, true, 45)
        let beforeThreshold = f.engine.commands.count
        state.selectBatteryStopPercent(45)
        await state.actionTask?.value
        XCTAssertEqual(
            f.engine.commands.dropFirst(beforeThreshold).filter { $0.changesSession && $0 != .pause },
            [.updatePolicy(BatteryPolicy(allowsBattery: true, stopPercent: BatteryStopPercent(rawValue: 45)!))])
        XCTAssertEqual(state.options.minutes, 60)
        XCTAssertEqual(state.options.batteryStopPercent, 45)
        let beforeInvalid = f.engine.commands.count
        state.selectBatteryStopPercent(19)
        XCTAssertEqual(f.engine.commands.count, beforeInvalid)

    }

    func testDurationEditRequiresActiveSessionEvenWhenRestartingTimer() async {
        let f = makeFixture()
        let state = await f.ready(snapshot(.timed, reason: .run, owned: true))
        f.engine.result = snapshot(.timed, reason: .run, owned: true, minutes: 60)
        state.selectAutoClose(AutoClose(rawValue: 60)!)
        await state.actionTask?.value
        XCTAssertEqual(state.options.minutes, 60)
        XCTAssertEqual(f.engine.commands.first, .setDuration(minutes: AutoClose(rawValue: 60)!))
        // Explicitly choosing the same duration restarts an existing session,
        // while every request still requires the backend's active lease.
        let previous = f.engine.commands.count
        state.selectAutoClose(state.options.autoClose)
        await state.actionTask?.value
        XCTAssertTrue(f.engine.commands.dropFirst(previous).contains(.setDuration(minutes: AutoClose(rawValue: 60)!)))
        // Once expired, the same command only saves preference; it cannot Start.
        f.engine.result = snapshot(reason: .end(.timerExpired))
        f.engine.onSnapshot?(f.engine.result)
        let expired = f.engine.commands.count
        state.selectAutoClose(state.options.autoClose)
        await state.actionTask?.value
        XCTAssertFalse(f.engine.commands.dropFirst(expired).contains { $0.changesSession && $0 != .pause })
    }

    func testLosingAttachmentWhileACommandIsSuspendedDoesNotSpendTheReconnectAttempt() async throws {
        let f = makeFixture()
        let state = f.state
        state.start()
        await state.actionTask?.value
        var pending: CheckedContinuation<EngineSnapshot, Error>?
        f.engine.respond = { command in
            guard case .start = command else { return snapshot() }
            return try await withCheckedThrowingContinuation { pending = $0 }
        }
        XCTAssertTrue(state.setEnabled(true))
        try await waitUntil { pending != nil }
        let reply = try XCTUnwrap(pending)
        f.registration.detachApplication()
        f.registration.onDisconnect?()
        for _ in 0..<100 { await Task.yield() }
        XCTAssertFalse(state.canAcceptCommands)
        XCTAssertEqual(f.registration.registerCount, 1)
        reply.resume(returning: snapshot(.timed, reason: .run, owned: true))
        await state.actionTask?.value
        try await waitUntil { state.canAcceptCommands }
        XCTAssertEqual(f.registration.registerCount, 2)
        XCTAssertTrue(state.canAcceptCommands)
        XCTAssertFalse(state.enabled)
        XCTAssertEqual(f.engine.commands.count, 3)
        XCTAssertEqual(f.engine.commands.last, .status)
        _ = await state.beginQuit()?.value
    }

    func testCancelledRestartReconcilesAnAttachmentLostDuringReservation() async throws {
        let f = makeFixture()
        let state = f.state
        state.start()
        await state.actionTask?.value
        XCTAssertTrue(state.reserveUpdateRestart())
        f.registration.detachApplication()
        f.registration.onDisconnect?()
        for _ in 0..<100 { await Task.yield() }
        await state.refresh()
        XCTAssertFalse(state.canAcceptCommands)
        XCTAssertEqual(f.registration.registerCount, 1)
        state.releaseUpdateRestart()
        try await waitUntil { state.canAcceptCommands }
        XCTAssertEqual(f.registration.registerCount, 2)
        XCTAssertEqual(state.phase, .ready)
        XCTAssertTrue(state.canAcceptCommands)
        XCTAssertEqual(f.engine.commands, [.status, .status])
        _ = await state.beginQuit()?.value
    }

    func testAnOldReadCannotDelayOrConsumeANewConnectionsRefresh() async throws {
        let f = makeFixture()
        let state = await f.ready()
        var replies: [CheckedContinuation<EngineSnapshot, Error>] = []
        f.engine.respond = { _ in try await withCheckedThrowingContinuation { replies.append($0) } }
        let obsolete = Task { await state.refresh() }
        try await waitUntil { !replies.isEmpty }
        let old = try XCTUnwrap(replies.first)
        f.registration.detachApplication()
        f.registration.onDisconnect?()
        state.prepare()
        let current = try XCTUnwrap(state.actionTask)
        try await waitUntil { replies.count >= 2 }
        XCTAssertEqual(replies.count, 2)
        if replies.count == 2 {
            let fresh = snapshot()
            replies[1].resume(returning: fresh)
            await current.value
            XCTAssertEqual(state.snapshot?.control, fresh.control)
        }
        f.engine.respond = nil
        old.resume(returning: snapshot(.timed, reason: .run, owned: true))
        await obsolete.value
        XCTAssertFalse(state.enabled)
        XCTAssertEqual(state.phase, .ready)
        XCTAssertEqual(f.engine.commands, [.status, .status])
    }

    func testRetiredReadCannotClearItsSuccessorOrStealTheTrailingCheck() async throws {
        let work = ServiceMaintenance()
        var replies: [CheckedContinuation<Void, Never>] = []
        var checks: [Bool] = []
        let read = { @MainActor in
            await work.refresh(checkRegistration: false) { check in
                checks.append(check)
                if !check { await withCheckedContinuation { replies.append($0) } }
            }
        }
        let old = Task { await read() }
        try await waitUntil { !replies.isEmpty }
        let oldReply = try XCTUnwrap(replies.first)
        work.disconnected()
        let current = Task { await read() }
        try await waitUntil { replies.count >= 2 }
        let newReply = try XCTUnwrap(replies.dropFirst().first)
        for _ in 0..<512 {
            await work.refresh(checkRegistration: true) { _ in XCTFail("Overlapping refresh") }
        }
        oldReply.resume()
        await old.value
        XCTAssertTrue(work.isReading)
        newReply.resume()
        await current.value
        XCTAssertEqual(checks, [false, false, true])
        XCTAssertFalse(work.isReading)
    }

    func testQueuedDesktopEventsCannotOutliveAnExitReservation() async {
        let f = makeFixture()
        let state = f.state
        state.start()
        await state.actionTask?.value
        var syncs = 0
        f.registration.onAdmission = { syncs += 1 }
        for _ in 0..<64 { state.desktopApplicationsChanged() }
        let quit = state.beginQuit()
        _ = await quit?.value
        for _ in 0..<64 { await Task.yield() }
        XCTAssertEqual(syncs, 0)
        XCTAssertEqual(f.engine.commands, [.status, .pause])
    }

    func testRepeatedLossDuringAutomaticRegistrationHasOneRetryBudget() async throws {
        let f = makeFixture()
        let state = f.state
        var reports = 0
        f.registration.onAdmission = { [weak f] in
            reports += 1
            // Cap the simulated outage so a regressed implementation cannot loop forever.
            guard reports <= 10 else { return }
            f?.registration.detachApplication()
            f?.registration.onDisconnect?()
        }
        state.start()
        await state.actionTask?.value
        try await waitUntil { state.phase != .connecting }
        XCTAssertEqual(state.phase, .unregistered)
        XCTAssertEqual(reports, 6)
        XCTAssertEqual(f.registration.registerCount, 6)
        XCTAssertTrue(f.engine.commands.isEmpty)
        f.registration.onAdmission = nil
        state.prepare()
        await state.actionTask?.value
        XCTAssertTrue(state.canAcceptCommands)
        XCTAssertEqual(f.engine.commands, [.status])
        _ = await state.beginQuit()?.value
    }

    func testDesktopBurstTakesOneCurrentSampleAndOneTrailingSample() async throws {
        let work = ServiceMaintenance()
        var runs = 0
        var hold: CheckedContinuation<Void, Never>?
        let action: @MainActor () async -> Void = {
            runs += 1
            if runs == 1 { await withCheckedContinuation { hold = $0 } }
        }
        for _ in 0..<512 { work.desktopChanged(perform: action) }
        try await waitUntil { hold != nil }
        let waiting = try XCTUnwrap(hold)
        XCTAssertEqual(runs, 1)
        for _ in 0..<512 { work.desktopChanged(perform: action) }
        waiting.resume()
        try await waitUntil { runs >= 2 }
        XCTAssertEqual(runs, 2)
    }

    func testReconnectChecksTheNewAttachmentAfterAnOldRefreshFinishes() async throws {
        let f = makeFixture()
        let state = await f.ready()
        var oldReply: CheckedContinuation<EngineSnapshot, Error>?
        defer { f.engine.respond = nil }
        f.engine.respond = { _ in
            if f.engine.commands.count > 1 { return snapshot() }
            return try await withCheckedThrowingContinuation { oldReply = $0 }
        }
        let oldRefresh = Task { await state.refresh() }
        try await waitUntil { oldReply != nil }
        f.registration.detachApplication()
        f.registration.onDisconnect?()
        state.prepare()
        await state.actionTask?.value
        oldReply?.resume(returning: snapshot(.timed, reason: .run, owned: true))
        await oldRefresh.value
        XCTAssertEqual(f.engine.commands, [.status, .status])
        XCTAssertEqual(state.phase, .ready)
        XCTAssertFalse(state.enabled)
    }

    func testUnusableCopyOnlyOffersReopeningAndQuitsWithoutContactingServices() async throws {
        let f = makeFixture()
        let state = f.state
        state.installationUnavailable()
        state.start()
        state.prepare()
        state.setLoginEnabled(true)
        await state.actionTask?.value
        await state.refresh()
        let menu = NativeStatusMenu(state: state, openSettings: { _ in }, quit: {})
        let advice = "请从“应用程序”重新打开 LidKeep"
        XCTAssertEqual(state.statusTitle, advice)
        let visible = menu.menu.items.filter { !$0.isHidden }
        XCTAssertTrue(visible.contains { $0.title == advice && !$0.isEnabled })
        XCTAssertFalse(visible.contains { ["正在准备…", "重试", "开启合盖运行"].contains($0.title) })
        XCTAssertTrue(visible.contains { $0.title == "退出 LidKeep" && $0.isEnabled })
        XCTAssertFalse(state.canAcceptCommands)
        XCTAssertFalse(state.reserveUpdateRestart())
        XCTAssertNil(state.beginUninstall { true })
        XCTAssertEqual(f.registration.registerCount, 0)
        let reads = f.power.controlReads
        let quit = try XCTUnwrap(state.beginQuit())
        let success = await quit.value
        XCTAssertTrue(success)
        XCTAssertTrue(f.engine.commands.isEmpty)
        XCTAssertTrue(f.registration.current.applicationAttached)
        XCTAssertEqual(f.registration.unregisterCount, 0)
        XCTAssertEqual(f.power.controlReads, reads)
    }

    func testAReplacedAppDiscardsPushesAndStillRestoresItsExistingSession() async throws {
        let f = makeFixture()
        let state = f.state
        state.start()
        await state.actionTask?.value
        let active = snapshot(.timed, reason: .run, owned: true, minutes: 30)
        f.engine.onSnapshot?(active)
        XCTAssertTrue(state.keepingAwake)
        let calls = f.engine.commands
        let previous = state.options
        state.installationUnavailable()
        f.engine.onSnapshot?(snapshot(.timed, reason: .run, owned: true, generation: "late", minutes: 90))
        XCTAssertFalse(state.keepingAwake)
        XCTAssertNil(state.snapshot)
        XCTAssertEqual(state.options, previous)
        f.registration.onDisconnect?()
        for _ in 0..<10 { await Task.yield() }
        await state.refresh()
        XCTAssertEqual(state.statusTitle, "请从“应用程序”重新打开 LidKeep")
        XCTAssertEqual(f.engine.commands, calls)
        XCTAssertFalse(state.canAcceptCommands)
        let quit = try XCTUnwrap(state.beginQuit())
        let success = await quit.value
        XCTAssertTrue(success)
        XCTAssertEqual(f.engine.commands, calls + [.pause])
        XCTAssertEqual(f.registration.unregisterCount, 1)
    }

    func testInstallationLossRetiresPendingRepliesButWaitsForAnAcceptedCommandBeforeShutdown() async throws {
        for command in [false, true] {
            let f = makeFixture()
            let state = f.state
            state.start()
            await state.actionTask?.value
            let previous = state.options
            var pending: CheckedContinuation<EngineSnapshot, Never>?
            f.engine.respond = { _ in await withCheckedContinuation { pending = $0 } }
            let read: Task<Void, Never>?
            if command {
                XCTAssertTrue(state.setEnabled(true))
                read = nil
            } else {
                read = Task { await state.refresh() }
            }
            try await waitUntil { pending != nil }
            let reply = try XCTUnwrap(pending)
            f.engine.respond = nil
            state.installationUnavailable()
            state.installationUnavailable()
            XCTAssertNil(state.beginUninstall { true })
            let quit = try XCTUnwrap(state.beginQuit())
            if command {
                for _ in 0..<10 { await Task.yield() }
                XCTAssertFalse(f.engine.commands.contains(.pause))
            }
            reply.resume(returning: snapshot(.timed, reason: .run, owned: true, minutes: 90))
            await read?.value
            let success = await quit.value
            XCTAssertTrue(success)
            XCTAssertNil(state.snapshot)
            XCTAssertEqual(state.options, previous)
            XCTAssertEqual(f.engine.commands, [.status, command ? .start(previous.sessionOptions) : .status, .pause])
            XCTAssertEqual(f.registration.unregisterCount, 1)
        }
    }

    func testFailedQuitKeepsTheRemedyWhenTheApplicationIsAttachedAgain() async throws {
        let f = makeFixture()
        let state = f.state
        state.start()
        await state.actionTask?.value
        f.power.value.sleepDisabled = nil
        let quit = try XCTUnwrap(state.beginQuit())
        let result = await quit.value
        XCTAssertFalse(result)
        await state.actionTask?.value
        XCTAssertTrue(state.canAcceptCommands)
        XCTAssertEqual(state.message, "暂时无法退出，请稍后重试。")
        let menu = NativeStatusMenu(state: state, openSettings: { _ in }, quit: {})
        XCTAssertTrue(menu.menu.items.contains { !$0.isHidden && $0.title == "暂时无法退出，请稍后重试。" })
        f.power.value.sleepDisabled = false
        _ = await state.beginQuit()?.value
    }

    func testExitReservesAdmissionBeforeAnyAsynchronousWork() async throws {
        let f = makeFixture()
        let state = await f.ready()
        XCTAssertTrue(state.reserveUpdateRestart())
        XCTAssertNil(state.beginUninstall { true })
        let quit = try XCTUnwrap(state.beginQuit())
        XCTAssertFalse(state.setEnabled(true))
        XCTAssertNil(state.beginUninstall { true })
        XCTAssertNil(state.beginQuit())
        state.releaseUpdateRestart()
        XCTAssertFalse(state.canAcceptCommands)
        let restored = await quit.value
        XCTAssertTrue(restored)
        XCTAssertEqual(f.engine.commands, [.pause])
    }

    func testCancelledUpdateCannotReuseAShortcutGestureFromBeforeTheReservation() async {
        let f = makeFixture()
        let state = await f.ready()
        let press = state.prepareToggle()
        XCTAssertTrue(state.reserveUpdateRestart())
        state.releaseUpdateRestart()
        XCTAssertEqual(press?(), false)
        await state.actionTask?.value
        XCTAssertTrue(f.engine.commands.isEmpty)
    }

    func testLifetimeDisconnectInvalidatesAnOutstandingRefreshAndShortcut() async throws {
        let f = makeFixture()
        let awake = snapshot(.timed, reason: .run, owned: true)
        let state = await f.ready(awake)
        let press = state.prepareToggle()
        var pending: CheckedContinuation<EngineSnapshot, Error>?
        f.engine.respond = { _ in try await withCheckedThrowingContinuation { pending = $0 } }
        let refresh = Task { await state.refresh() }
        try await waitUntil { pending != nil }
        f.registration.onDisconnect?()
        pending?.resume(returning: awake)
        await refresh.value
        XCTAssertNil(state.snapshot)
        XCTAssertEqual(state.phase, .connecting)
        f.engine.respond = nil
        _ = await f.ready(awake)
        XCTAssertEqual(press?(), false)
    }

    func testDisconnectInvalidatesQueuedStartAndInFlightPreferenceCommit() async throws {
        for beforeSend in [true, false] {
            let f = makeFixture()
            let awake = snapshot(.timed, reason: .run, owned: true)
            let state = await f.ready(beforeSend ? snapshot() : awake)
            var pending: CheckedContinuation<EngineSnapshot, Error>?
            f.engine.respond = { command in
                if command == .status || command == .heartbeat { return snapshot() }
                return try await withCheckedThrowingContinuation { pending = $0 }
            }
            if beforeSend {
                XCTAssertTrue(state.setEnabled(true))
            } else {
                state.configureCountdown(minutes: 75, enabled: true)
                try await waitUntil { pending != nil }
            }
            f.registration.detachApplication()
            f.registration.onDisconnect?()
            pending?.resume(returning: awake)
            await state.actionTask?.value
            XCTAssertFalse(state.enabled)
            XCTAssertEqual(state.options.countdownMinutes, 30)
            if beforeSend { XCTAssertTrue(f.engine.commands.isEmpty) }
        }
    }

    func testFailedApplyWithPausedReplyPreservesPreviousPreferences() async {
        let f = makeFixture()
        let state = await f.ready(snapshot(.timed, reason: .run, owned: true))
        var failed = snapshot(reason: .end(.recoveryLost))
        failed.lastError = "internalDiagnostic"
        f.engine.result = failed
        state.configureCountdown(minutes: 75, enabled: true)
        await state.actionTask?.value
        XCTAssertEqual(state.options.countdownMinutes, 30)
        XCTAssertEqual(state.message, "操作未完成，请稍后重试。")
    }

    func testRetryBurstFinishesWithARetryAction() async throws {
        let f = makeFixture()
        let state = f.state
        f.engine.respond = { _ in throw ServiceError("offline") }
        state.start()
        await state.actionTask?.value
        try await waitUntil { state.phase != .connecting }
        XCTAssertEqual(state.phase, .unregistered)
        XCTAssertEqual(f.engine.commands.count, 6)
        f.engine.respond = nil
        state.prepare()
        await state.actionTask?.value
        XCTAssertEqual(state.phase, .ready)
        _ = await state.beginQuit()?.value ?? false
    }

    func testLateHeartbeatCannotOverwriteCompletedPause() async throws {
        let f = makeFixture()
        let awake = snapshot(.timed, reason: .run, owned: true)
        let state = await f.ready(awake)
        var pending: CheckedContinuation<EngineSnapshot, Error>?
        f.engine.respond = { command in
            if command == .heartbeat { return try await withCheckedThrowingContinuation { pending = $0 } }
            return snapshot()
        }
        let refresh = Task { await state.refresh() }
        try await waitUntil { pending != nil }
        let offGesture = state.prepareToggle()
        XCTAssertTrue(offGesture?() == true)
        await state.actionTask?.value
        XCTAssertFalse(state.enabled)
        pending?.resume(returning: awake)
        await refresh.value
        XCTAssertFalse(state.enabled)
        XCTAssertEqual(state.snapshot?.mode, .paused)
        XCTAssertFalse(offGesture?() == true)  // An old gesture cannot be replayed.
    }

    func testPartialQuitUsesFreshSampleAndRejectsUnknown() async {
        for current in [true, nil] as [Bool?] {
            let f = makeFixture()
            let state = await f.ready()
            f.registration.current = .init(
                installed: false, needsApproval: false, hasServices: true, loginEnabled: false,
                applicationAttached: false)
            XCTAssertEqual(state.power.sleepDisabled, false)
            f.power.value.sleepDisabled = current
            let mayQuit = await state.beginQuit()?.value ?? false
            XCTAssertFalse(mayQuit)
            XCTAssertEqual(f.registration.unregisterCount, 0)
            XCTAssertNotNil(state.message)
        }
    }

    func testAnUninstallCannotTransferToAReplacementWhileWaitingForRegistration() async throws {
        enum Loss: CaseIterable { case queued, registering, beforeNotification }
        for loss in Loss.allCases {
            let f = makeFixture()
            let state = f.state
            state.start()
            await state.actionTask?.value
            var installed = true
            f.registration.onRegister = { [weak state] in
                if loss == .registering { state?.installationUnavailable() }
                if loss == .beforeNotification { installed = false }
            }
            let removal = try XCTUnwrap(state.beginUninstall { installed })
            if loss == .queued { state.installationUnavailable() }
            do {
                try await removal.value
                XCTFail("A replaced app cannot authorize removal")
            } catch {
                XCTAssertTrue(error is CancellationError)
                XCTAssertEqual(f.registration.registerCount, loss == .queued ? 1 : 2)
                XCTAssertEqual(f.registration.unregisterCount, 0)
                XCTAssertTrue(f.registration.current.hasServices)
                XCTAssertEqual(state.phase, .reopen)
                let quit = try XCTUnwrap(state.beginQuit())
                let result = await quit.value
                XCTAssertTrue(result)
            }
        }
    }

    func testUninstallRetryAfterServiceRemovalRechecksPowerWithoutRecreatingJobs() async throws {
        for disabled: Bool? in [false, true, nil] {
            let f = makeFixture()
            let state = await f.ready()
            f.registration.removalRoute = .local
            f.registration.current = .init(
                installed: false, needsApproval: false, hasServices: false, loginEnabled: false,
                applicationAttached: false)
            f.registration.onRemoveInstallation = { XCTFail("No new removal should be sent") }
            f.power.onSample = { [weak f] in f?.power.value.sleepDisabled = disabled }
            let reads = f.power.controlReads
            let registrations = f.registration.registerCount
            let task = try XCTUnwrap(state.beginUninstall { true })
            do {
                try await task.value
                XCTAssertEqual(disabled, false)
            } catch {
                XCTAssertNotEqual(disabled, false)
                XCTAssertTrue(state.canAcceptCommands)
            }
            XCTAssertEqual(f.power.controlReads, reads + 1)
            XCTAssertEqual(f.registration.registerCount, registrations)
            XCTAssertTrue(f.engine.commands.isEmpty)
        }
    }

    func testUninstallSealsTheExistingAttachmentAndFailedAdmissionKeepsControlsAvailable() async throws {
        let f = makeFixture()
        let state = await f.ready()
        var attachments = [Bool]()
        defer { f.registration.onRemoveInstallation = nil }
        f.registration.onRemoveInstallation = {
            attachments.append(f.registration.current.applicationAttached)
            XCTAssertFalse(state.canAcceptCommands)
            throw ServiceError("Another app is attached")
        }
        do {
            try await XCTUnwrap(state.beginUninstall { true }).value
            XCTFail("Removal was declined")
        } catch {
            XCTAssertEqual(attachments, [true])
            XCTAssertTrue(state.canAcceptCommands)
            XCTAssertTrue(f.registration.current.applicationAttached)
        }

        f.registration.onRemoveInstallation = { attachments.append(f.registration.current.applicationAttached) }
        try await XCTUnwrap(state.beginUninstall { true }).value
        XCTAssertEqual(attachments, [true, true])
        XCTAssertFalse(state.canAcceptCommands)
        XCTAssertFalse(f.registration.current.hasServices)
        XCTAssertTrue(f.engine.commands.isEmpty)
    }

    func testFreshRestoreAllowsPartialServiceCleanup() async {
        let f = makeFixture()
        var cached = snapshot()
        cached.power.sleepDisabled = true
        let state = await f.ready(cached)
        f.registration.current = .init(
            installed: false, needsApproval: false, hasServices: true, loginEnabled: false, applicationAttached: false)
        XCTAssertEqual(state.power.sleepDisabled, true)
        let reads = f.power.controlReads
        let mayQuit = await state.beginQuit()?.value ?? false
        XCTAssertTrue(mayQuit)
        XCTAssertEqual(f.registration.unregisterCount, 1)
        XCTAssertEqual(f.power.controlReads, reads + 1)
    }

    func testUnownedAcknowledgementStillCannotUnregisterWhenPowerUnknown() async {
        let f = makeFixture()
        let state = await f.ready()
        f.power.value.sleepDisabled = nil
        let mayQuit = await state.beginQuit()?.value ?? false
        XCTAssertFalse(mayQuit)
        XCTAssertEqual(f.engine.commands.first, .pause)
        XCTAssertEqual(f.registration.unregisterCount, 0)
    }

    func testDisconnectedQuitWaitsForFreshRestoration() async {
        let f = makeFixture()
        let state = await f.ready(snapshot(.timed, reason: .run, owned: true))
        f.power.value.sleepDisabled = true
        f.engine.respond = { _ in throw ServiceError("connection lost") }
        defer { f.registration.onDetach = nil }
        f.registration.onDetach = {
            XCTAssertGreaterThan(f.engine.invalidations, 0)
            f.power.value.sleepDisabled = false  // Recovery only sees the GUI leave after detach.
        }
        let mayQuit = await state.beginQuit()?.value ?? false
        XCTAssertTrue(mayQuit)
        XCTAssertGreaterThan(f.engine.invalidations, 0)
        XCTAssertEqual(f.registration.unregisterCount, 1)
    }

    func testRefusedQuitReattachesApplicationLifetime() async {
        let f = makeFixture()
        let state = f.state
        state.start()
        await state.actionTask?.value
        f.power.value.sleepDisabled = nil
        f.engine.respond = { command in
            if command == .pause { throw ServiceError("connection lost") }
            return snapshot()
        }
        let mayQuit = await state.beginQuit()?.value ?? false
        XCTAssertFalse(mayQuit)
        await state.actionTask?.value
        XCTAssertEqual(f.registration.registerCount, 2)
        XCTAssertTrue(f.registration.current.applicationAttached)
        f.power.value.sleepDisabled = false
        _ = await state.beginQuit()?.value ?? false
    }

    func testUnknownQuitCannotClaimRestorationAfterXPCFailure() async {
        let f = makeFixture()
        let state = await f.ready()
        f.power.value.sleepDisabled = nil
        f.engine.respond = { _ in throw ServiceError("connection lost") }
        let mayQuit = await state.beginQuit()?.value ?? false
        XCTAssertFalse(mayQuit)
        XCTAssertNotNil(state.message)
        // Stop the refresh timer restarted by the refused quit.
        f.registration.current = .init(
            installed: false, needsApproval: false, hasServices: false, loginEnabled: false, applicationAttached: false)
        _ = await state.beginQuit()?.value ?? false
    }

    func testBatteryPolicyDoesNotReplaceNoAutoClosePreference() async {
        let f = makeFixture()
        let state = await f.ready()
        state.selectAutoClose(.never)
        state.selectBattery(.keepRunning)
        XCTAssertEqual(state.options.autoClose, .never)
        state.selectBattery(.restoreSleep)
        XCTAssertEqual(state.options.autoClose, .never)
        XCTAssertTrue(f.engine.commands.isEmpty)
    }

    func testRelaunchNeverResumesAStoredPowerControlSession() async {
        let firstInstall = makeFixture(firstLaunch: true)
        let fresh = firstInstall.state
        let initialOptions = RunOptions(
            autoClose: .never, battery: .keepRunning, batteryStop: BatteryStopPercent(rawValue: 20)!)
        XCTAssertEqual(RunOptions(), initialOptions)
        XCTAssertEqual(fresh.options, initialOptions)
        fresh.start()
        await fresh.actionTask?.value
        XCTAssertEqual(fresh.phase, .ready)
        XCTAssertFalse(fresh.enabled)
        XCTAssertEqual(firstInstall.engine.commands, [.status])
        let freshMayQuit = await fresh.beginQuit()?.value ?? false
        XCTAssertTrue(freshMayQuit)

        let f = makeFixture()
        f.defaults.set(0, forKey: "autoCloseMinutes")
        f.defaults.set(10, forKey: "batteryStopPercent")
        f.registration.current = .init(
            installed: false, needsApproval: false, hasServices: false, loginEnabled: true, applicationAttached: false)
        // The service is connected; a historical stop reason is not a live
        // connection failure and must not tell the user to wait for recovery.
        f.engine.result = snapshot(reason: .end(.clientLost))
        let state = f.state
        XCTAssertEqual(state.options.batteryStopPercent, 20)
        XCTAssertEqual(state.options.battery, .restoreSleep)
        XCTAssertNil(state.prepareToggle())
        state.start()
        await state.actionTask?.value
        XCTAssertEqual(f.registration.registerCount, 1)
        XCTAssertEqual(state.phase, .ready)
        XCTAssertFalse(state.enabled)
        XCTAssertEqual(state.statusTitle, "已关闭")
        XCTAssertNil(state.message)
        let pendingGesture = state.prepareToggle()
        f.engine.result.recoveryHealthy = false
        await state.refresh()
        XCTAssertEqual(f.engine.commands, [.status, .status])
        f.engine.result = snapshot()
        await state.refresh()
        XCTAssertEqual(f.engine.commands, [.status, .status, .status])
        XCTAssertFalse(state.enabled)
        let mayQuit = await state.beginQuit()?.value ?? false
        XCTAssertTrue(mayQuit)
        XCTAssertEqual(f.registration.unregisterCount, 1)
        XCTAssertTrue(f.registration.current.loginEnabled)
        XCTAssertFalse(pendingGesture?() == true)
        XCTAssertFalse(state.prepareToggle()?() ?? false)
    }
}
