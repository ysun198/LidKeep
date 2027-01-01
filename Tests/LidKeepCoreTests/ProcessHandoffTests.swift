import Darwin
import LidKeepCore
import XCTest

@testable import LidKeepSystem

/// Exercise real process exit and file locks without any production service,
/// hardware writes, crash reports or test switches in a shipped executable.
final class ProcessHandoffTests: XCTestCase {
    private enum Stage: String, CaseIterable {
        case reserved, intent, applied, confirmed, returning, restored, lidSleepPending, settled, receipted
        case returnWithoutNewFiles, settlementWithoutNewFiles
        case blockedPublication, partialPublication, interruptedEdit
        case returnBeforeRetry, settlementBeforeRetry, settlementBeforeRetryWithExternalOwner

        var blocksDirectory: Bool {
            self == .returnWithoutNewFiles || self == .settlementWithoutNewFiles || limitsPublication
                || exitsBeforeRetry
        }
        var limitsPublication: Bool { self == .blockedPublication || self == .partialPublication }
        var exitsBeforeRetry: Bool {
            self == .returnBeforeRetry || self == .settlementBeforeRetry
                || self == .settlementBeforeRetryWithExternalOwner
        }
        var settled: Bool {
            self == .settled || self == .settlementWithoutNewFiles || limitsPublication
                || self == .settlementBeforeRetry || self == .settlementBeforeRetryWithExternalOwner
        }
    }

    private static let exitCode: Int32 = 73

    func testRecoveryAfterAbruptWriterExit() throws {
        var environment = ProcessInfo.processInfo.environment
        if let stageName = environment["LIDKEEP_TEST_EXIT"] {
            let stage = try XCTUnwrap(Stage(rawValue: stageName))
            let id = try XCTUnwrap(UUID(uuidString: environment["LIDKEEP_TEST_FOLDER"] ?? ""))
            try ServiceActor.sync { try Self.exitWriter(stage, id: id) }
            XCTFail("The writer never reached its exit point")
            return
        }
        // Reuse the actual XCTest runner so an instrumented child starts
        // under the same sanitizer as its parent.
        let runner = try XCTUnwrap(SystemIdentity.executableURL(pid: getpid()))
        guard runner.lastPathComponent == "xctest" else { return XCTFail("Expected the XCTest runner") }
        let bundle = Bundle(for: Self.self)
        // A reused bundle may still contain multiple sanitizer libraries. Preload
        // the runtime actually used by this process before XCTest opens the bundle.
        for symbol in ["__asan_init", "__tsan_init"] {
            guard let address = dlsym(UnsafeMutableRawPointer(bitPattern: -2), symbol) else { continue }
            var image = Dl_info()
            guard dladdr(address, &image) != 0, let path = image.dli_fname else {
                return XCTFail("Cannot locate the active sanitizer runtime")
            }
            environment["DYLD_INSERT_LIBRARIES"] = String(cString: path)
            break
        }
        for stage in Stage.allCases {
            let limits = stage.exitsBeforeRetry ? [0, 16, 47, 48, 79, 80] : [0]
            for limit in limits {
                environment["LIDKEEP_TEST_LIMIT"] = String(limit)
                let id = UUID()
                let directory = Harness.directory(for: id)
                defer { try? FileManager.default.removeItem(at: directory) }
                let writer = Process()
                writer.executableURL = runner
                writer.arguments = [
                    "-XCTest", "LidKeepCoreTests.ProcessHandoffTests/testRecoveryAfterAbruptWriterExit",
                    bundle.bundlePath,
                ]
                writer.environment = environment.merging([
                    "LIDKEEP_TEST_EXIT": stage.rawValue, "LIDKEEP_TEST_FOLDER": id.uuidString,
                ]) { _, value in value }
                writer.standardOutput = FileHandle.nullDevice
                try writer.run()
                writer.waitUntilExit()
                guard writer.terminationReason == .exit, writer.terminationStatus == Self.exitCode else {
                    return XCTFail("Writer missed \(stage.rawValue), exit status \(writer.terminationStatus)")
                }
                try ServiceActor.sync { try Self.checkRecovery(stage, directory: directory) }
            }
        }
    }

    @ServiceActor
    private static func exitWriter(_ stage: Stage, id: UUID) throws {
        let h = try Harness(folderID: id)
        h.guardians.onReady = { if stage == .reserved { _exit(exitCode) } }
        h.power.afterIntent = { if stage == .intent { _exit(exitCode) } }
        h.power.afterMutation = { value in
            if stage == (value ? .applied : .restored) { _exit(exitCode) }
        }
        h.power.beforeSleepRequest = {
            if stage == .lidSleepPending || stage == .returnWithoutNewFiles { _exit(exitCode) }
        }
        h.guardians.onDisarm = { if stage == .receipted { _exit(exitCode) } }
        try h.enable()
        if stage == .confirmed { _exit(exitCode) }
        if stage == .returning {
            let duty = try XCTUnwrap(h.store.switchDuty())
            h.power.afterMutation = { [weak power = h.power] _ in power?.value.sleepDisabled = true }
            do { _ = try h.engine.pause(sessionID: nil, now: 101) } catch is SleepRestoration.Pending {
                guard case .returning(.ended, _) = h.recoveryStore.progress(for: duty) else { return }
                _exit(exitCode)
            }
            return
        }
        if stage == .interruptedEdit {
            try interruptEdit(h)
            return
        }
        // Make creation and rename fail while existing files stay writable.
        if stage.blocksDirectory {
            guard chmod(h.folder.path, 0o500) == 0 else { return }
        }
        if stage.exitsBeforeRetry {
            // No retry, graceful cleanup or widening of the file limit. The
            // next reader has only what was shared during the first attempt.
            let duty = try XCTUnwrap(h.store.switchDuty())
            let limit = try XCTUnwrap(ProcessInfo.processInfo.environment["LIDKEEP_TEST_LIMIT"].flatMap(rlim_t.init))
            var restricted = rlimit()
            guard getrlimit(RLIMIT_FSIZE, &restricted) == 0 else { return }
            restricted.rlim_cur = limit
            signal(SIGXFSZ, SIG_IGN)
            guard setrlimit(RLIMIT_FSIZE, &restricted) == 0 else { return }
            h.power.failSleepRequest = !stage.settled
            let watchdog = SleepRestoration(store: h.recoveryStore, power: h.power, bootID: "boot-A")
            let result = Result { try watchdog.restorePower(for: duty) }
            if case .success = result {
                guard stage.settled else { _exit(77) }
            } else if stage.settled {
                _exit(78)
            }
            guard h.power.sleepRequests == 1, h.power.mutations == [true, false] else { return }
            _exit(exitCode)
        }
        if stage.limitsPublication {
            // Explicitly deny changes to the journal as well as new files.
            guard chmod(h.folder.appendingPathComponent("owned-switch").path, 0o400) == 0 else { return }
            try interruptPublication(h, limit: stage == .blockedPublication ? 0 : 79)
            return
        }
        if stage.settled {
            let duty = try XCTUnwrap(h.store.switchDuty())
            try SleepRestoration(store: h.recoveryStore, power: h.power, bootID: "boot-A").restorePower(for: duty)
            guard h.power.sleepRequests == 1, !h.power.lidOverride else { return }
            _exit(exitCode)
        }
        _ = try h.engine.pause(sessionID: "app-A", now: 101)
    }

    /// An existing slot can still read as 16 bytes after a short overwrite.
    /// Only this disposable process changes its file size limit.
    @ServiceActor
    private static func interruptEdit(_ h: Harness) throws {
        var proposal = try XCTUnwrap(h.engine.activeLease)
        proposal.battery = BatteryPolicy(allowsBattery: true)
        let request = try h.admission(for: proposal, at: 101)
        let id = try XCTUnwrap(request.editID)
        var stale = id.uuid
        stale.0 ^= 1  // Every nonempty prefix would complete the proposed ID.
        try h.store.withLock { try h.store.commitEdit(UUID(uuid: stale)) }
        guard try h.recovery.authorize(request, now: 101, consoleUID: h.uid) else { return }

        var original = rlimit()
        guard getrlimit(RLIMIT_FSIZE, &original) == 0 else { return }
        signal(SIGXFSZ, SIG_IGN)
        for length in 0..<MemoryLayout<uuid_t>.size {
            var limit = original
            limit.rlim_cur = rlim_t(length)
            let result = try h.store.withLock {
                guard setrlimit(RLIMIT_FSIZE, &limit) == 0 else { _exit(74) }
                defer { if setrlimit(RLIMIT_FSIZE, &original) != 0 { _exit(74) } }
                return Result { try h.store.commitEdit(id) }
            }
            guard case .failure = result, !h.recoveryStore.committedEdit(id) else { _exit(75) }
        }
        guard (try? h.recovery.receiveHeartbeat(proposal, now: 101, consoleUID: h.uid)) == nil else { _exit(76) }
        _exit(exitCode)
    }

    // Only this disposable XCTest child changes its file size limit. Both
    // directory writes and a full control-file receipt must fail initially.
    @ServiceActor
    private static func interruptPublication(_ h: Harness, limit: rlim_t) throws {
        let duty = try XCTUnwrap(h.store.switchDuty())
        let watchdog = SleepRestoration(store: h.recoveryStore, power: h.power, bootID: "boot-A")
        var original = rlimit()
        guard getrlimit(RLIMIT_FSIZE, &original) == 0 else { return }
        var restricted = original
        restricted.rlim_cur = limit
        signal(SIGXFSZ, SIG_IGN)
        var retries = 0
        var returns = 0
        h.power.afterMutation = { if !$0 { returns += 1 } }
        guard setrlimit(RLIMIT_FSIZE, &restricted) == 0 else { return }
        SessionGuardian.restoreUntilConfirmed(
            watchdog, duty: duty,
            retry: {
                retries += 1
                guard retries == 1, setrlimit(RLIMIT_FSIZE, &original) == 0,
                    h.recoveryStore.powerSettled(for: duty), !h.store.powerSettled(for: duty),
                    h.power.sleepRequests == 1
                else { _exit(74) }
            })
        guard retries == 1, returns == 1, h.power.sleepRequests == 1, h.store.powerSettled(for: duty) else { return }
        _exit(exitCode)
    }

    @ServiceActor
    private static func checkRecovery(_ stage: Stage, directory: URL) throws {
        if stage.blocksDirectory { XCTAssertEqual(chmod(directory.path, 0o700), 0) }
        let store = try RootStore(directory: directory, owner: getuid())
        // The writer can exit inside the sleep decision with no defer handlers.
        try store.withLidDecision {}
        let power = FakePower()
        // Another app may own the switch before our write intent or after our receipt.
        let returned = stage == .lidSleepPending || stage == .returnWithoutNewFiles || stage == .returnBeforeRetry
        let settled = stage.settled
        let external =
            stage == .reserved || returned || stage == .receipted || stage == .settlementBeforeRetryWithExternalOwner
        let applied = stage == .applied || stage == .confirmed || stage == .interruptedEdit
        power.lidOverride = external || applied
        power.value.sleepDisabled = power.lidOverride
        var writes = 0
        power.afterMutation = { _ in writes += 1 }
        let journal = try store.switchJournal()
        if stage == .confirmed { XCTAssertEqual(journal?.stage, .applied) }
        XCTAssertEqual(journal != nil, stage != .receipted)
        if let journal {
            XCTAssertEqual(journal.stage == .reserved, stage == .reserved)
            XCTAssertEqual(journal.stage == .switchReturned, returned || settled)
            XCTAssertEqual(store.powerSettled(for: journal.duty), settled)
        }
        let recovery = RecoveryController(
            store: store, power: power, bootID: "boot-A", continuousClock: nil,
            stopWriter: { writer in XCTAssertNil(try SystemIdentity.executableURL(identity: writer)) })
        try recovery.start()
        try recovery.sweep(now: 102, consoleUID: getuid())
        XCTAssertNil(recovery.activeLease)
        XCTAssertNil(try store.ownership())
        XCTAssertEqual(power.sleepRequests, external || settled ? 0 : 1)
        XCTAssertEqual(power.lidOverride, external)
        XCTAssertEqual(power.mutations, applied ? [false] : [])
        if stage == .returning { XCTAssertEqual(writes, 0) }
    }
}
