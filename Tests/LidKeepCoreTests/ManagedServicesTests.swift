import Foundation
import LidKeepCore
import XCTest

@testable import LidKeepSystem

final class ManagedServicesTests: XCTestCase {
    func testEveryPairOfDefinitionsHasOneInstallationState() {
        let owned = ManagedServices.Definition.owned
        let definitions: [ManagedServices.Definition] = [.absent, owned, .unexpected]
        for engine in definitions {
            for recovery in definitions {
                let actual = ManagedServices.installation(engine: engine, recovery: recovery)
                XCTAssertEqual(actual == .installed, engine == owned && recovery == owned)
                XCTAssertEqual(actual == .absent, engine == .absent && recovery == .absent)
            }
        }
    }

    func testAnyCurrentDesktopConflictVetoesPowerButKeepsTheApplicationAttached() {
        var life = ApplicationLifetime()
        XCTAssertTrue(life.attach("first", uid: 501, consoleUID: 501, allowsControl: true, revision: 1))
        XCTAssertEqual(life.access(for: 501), .available)
        XCTAssertTrue(life.attach("observer", uid: 501, consoleUID: 501, allowsControl: false, revision: 2))
        XCTAssertEqual(life.access(for: 501), .blocked)
        XCTAssertFalse(life.attach("observer", uid: 501, consoleUID: 501, allowsControl: true, revision: 1))
        XCTAssertFalse(life.attach("observer", uid: 501, consoleUID: 501, allowsControl: true, revision: 2))
        XCTAssertEqual(life.access(for: 501), .blocked)
        XCTAssertTrue(life.attach("observer", uid: 501, consoleUID: 501, allowsControl: true, revision: 3))
        XCTAssertEqual(life.access(for: 501), .available)
        XCTAssertEqual(life.access(for: 502), .absent)
    }

    func testLifetimeUserSwitchAndIrrevocableRemovalAdmission() {
        var life = ApplicationLifetime()
        XCTAssertFalse(life.attach("A", uid: 501, consoleUID: nil, allowsControl: true, revision: 1))
        XCTAssertTrue(life.attach("A", uid: 501, consoleUID: 501, allowsControl: true, revision: 1))
        XCTAssertEqual(life.access(for: 502), .absent)
        XCTAssertFalse(life.requestRemoval(from: "A", consoleUID: 502))
        XCTAssertTrue(life.attach("B", uid: 502, consoleUID: 502, allowsControl: true, revision: 1))
        XCTAssertFalse(life.requestRemoval(from: "B", consoleUID: 502))
        XCTAssertEqual(life.disconnect("A"), .none)
        XCTAssertTrue(life.requestRemoval(from: "B", consoleUID: 502))
        XCTAssertEqual(life.access(for: 502), .absent)
        XCTAssertFalse(life.attach("C", uid: 502, consoleUID: 502, allowsControl: true, revision: 1))
        XCTAssertEqual(life.disconnect("A"), .none)
        XCTAssertEqual(life.disconnect("B"), .uninstall)
        life.retire(.endWorkers)
        XCTAssertEqual(life.retirement, .removeInstallation)
        XCTAssertFalse(life.attach("B", uid: 502, consoleUID: 502, allowsControl: true, revision: 1))
    }

    func testInstalledFilesMustEqualTheByteContractCompiledIntoEachWorker() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("job")
        for job in ManagedServices.Job.allCases {
            let source = root.appendingPathComponent("Resources/LaunchDaemons/\(job.url.lastPathComponent)")
            var contents = try Data(contentsOf: source)
            XCTAssertEqual(contents, job.payload)
            try contents.write(to: file)
            XCTAssertEqual(job.inspect(file, owner: getuid()), .owned)
            for other in ManagedServices.Job.allCases where job != other {
                XCTAssertEqual(other.inspect(file, owner: getuid()), .unexpected)
            }
            for index in contents.indices {
                contents[index] ^= 1
                try contents.write(to: file)
                XCTAssertEqual(job.inspect(file, owner: getuid()), .unexpected, "\(job) byte \(index)")
                contents[index] ^= 1
            }
        }
        print("MANAGED_CHANNEL \(ManagedServices.packageChannel)")
    }

    func testOnlyAbsentAndVerifiedRegularFilesAreRemovable() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("job")
        let link = directory.appendingPathComponent("link")
        let job = ManagedServices.Job.engine
        XCTAssertEqual(job.inspect(file, owner: getuid()), .absent)
        XCTAssertEqual(job.inspect(directory, owner: getuid()), .unexpected)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        XCTAssertEqual(job.inspect(link, owner: getuid()), .unexpected)
        try job.payload.write(to: file)
        XCTAssertEqual(job.inspect(link, owner: getuid()), .unexpected)
        XCTAssertEqual(job.inspect(file, owner: getuid() + 1), .unexpected)
        for mode: mode_t in [0o664, 0o646] {
            XCTAssertEqual(chmod(file.path, mode), 0)
            XCTAssertEqual(job.inspect(file, owner: getuid()), .unexpected)
        }
        XCTAssertEqual(chmod(file.path, 0o644), 0)
        try (job.payload + Data([10])).write(to: file)
        XCTAssertEqual(job.inspect(file, owner: getuid()), .unexpected)
        try FileManager.default.removeItem(at: file)
        XCTAssertEqual(mkfifo(file.path, 0o600), 0)
        XCTAssertEqual(job.inspect(file, owner: getuid()), .unexpected)
    }
}

final class JobRemovalTests: XCTestCase {
    private typealias Job = ManagedServices.Job
    private typealias Definition = ManagedServices.Definition

    private final class Fixture {
        var jobs: [Job: Int32] = [.engine: 0, .recovery: 0]
        var files: [Job: Definition] = [.engine: .owned, .recovery: .owned]
        var actions: [String] = []
        var current = true
        var ticks = 0
        var onTick: (Fixture) -> Void = { $0.jobs[.engine] = 113 }
        var result: Int32 = 0
        let start = ContinuousClock.now

        var removal: ManagedServices.JobRemoval {
            ManagedServices.JobRemoval(
                query: { self.jobs[$0]! },
                bootOut: {
                    self.actions.append("stop \($0)")
                    return self.result
                },
                now: { self.start + .milliseconds(self.ticks * 200) },
                pause: {
                    self.ticks += 1
                    self.onTick(self)
                },
                definition: { self.files[$0]! },
                remove: {
                    XCTAssertEqual(self.jobs[.engine], 113)
                    XCTAssertEqual(self.files[$0], .owned)
                    self.files[$0] = .absent
                    self.actions.append("unlink \($0)")
                })
        }

        func run() throws { try removal.removeInstallation(whileCurrent: { self.current }, confirmRestored: {}) }
    }

    func testOnlyTimedOutReadsCanBeRepeatedOnce() throws {
        for result in [Int32(113), 0, 5, nil] {
            var observer = Fixture().removal
            var reads = 0
            observer.query = { job in
                guard job == .engine else { return 0 }
                reads += 1
                guard reads > 1, let result else { throw ManagedServices.LaunchctlTimeout() }
                return result
            }
            let route = try? observer.route(for: .uninstall) { _ in false }
            XCTAssertEqual(reads, 2)
            XCTAssertEqual(route, result == 113 ? .recovery : (result == 0 ? .engine : nil))
        }
        var removal = Fixture().removal
        var reads = 0
        removal.query = { _ in
            reads += 1
            return 5
        }
        XCTAssertThrowsError(try removal.route(for: .stop))
        XCTAssertEqual(reads, 1)
    }

    func testTimedOutBootoutCannotBeReplayedOrAuthorizeDeletion() {
        let f = Fixture()
        var removal = f.removal
        removal.bootOut = { job in
            f.actions.append("stop \(job)")
            throw ManagedServices.LaunchctlTimeout()
        }
        XCTAssertThrowsError(try removal.removeInstallation(whileCurrent: { true }, confirmRestored: {}))
        XCTAssertEqual(f.actions, ["stop engine"])
        XCTAssertEqual(f.files, [.engine: .owned, .recovery: .owned])
    }

    func testOnlyObservedAbsenceOfBothJobsConfirmsRemoval() {
        let fixture = Fixture()
        fixture.files = [.engine: .absent, .recovery: .absent]
        let statuses: [Int32] = [0, 1, 5, 113, 255]
        for engine in statuses {
            for recovery in statuses {
                fixture.jobs = [.engine: engine, .recovery: recovery]
                for running: Bool? in [true, false, nil] {
                    let route = try? fixture.removal.route(for: .uninstall) { _ in running }
                    XCTAssertEqual(route == .local, engine == 113 && recovery == 113 && running == false)
                }
            }
        }
    }

    func testRetryWithOnlyRecoveryNeverRequiresEngineOrSkipsRemovalConsent() throws {
        let f = Fixture()
        f.jobs[.engine] = 113
        for engine: Definition in [.owned, .absent] {
            f.files[.engine] = engine
            for action: ManagedServices.Maintenance in [.stop, .uninstall] {
                let route = try f.removal.route(for: action) { jobs in
                    XCTAssertEqual(jobs, [.engine])
                    return false
                }
                XCTAssertEqual(route, action == .stop ? .local : .recovery)
                XCTAssertThrowsError(try f.removal.route(for: action) { _ in true })
                XCTAssertThrowsError(try f.removal.route(for: action) { _ in nil })
            }
        }
        // A crash after the second unlink still leaves a registered Recovery.
        f.files[.recovery] = .absent
        XCTAssertEqual(try f.removal.route(for: .uninstall) { _ in false }, .recovery)
        XCTAssertTrue(f.actions.isEmpty)
    }

    func testMaintenanceRejectsUnknownEvidenceBeforeContactingWorkers() throws {
        for job in Job.allCases {
            for action: ManagedServices.Maintenance in [.stop, .uninstall] {
                let f = Fixture()
                f.jobs[job] = 5
                XCTAssertThrowsError(try f.removal.route(for: action) { _ in false })
                f.jobs[job] = 113
                f.files[job] = .unexpected
                XCTAssertThrowsError(try f.removal.route(for: action) { _ in false })
                var unavailable = f.removal
                unavailable.definition = { _ in .owned }
                unavailable.query = { _ in throw CancellationError() }
                XCTAssertThrowsError(try unavailable.route(for: action) { _ in false })
                XCTAssertTrue(f.actions.isEmpty)
            }
        }
    }

    func testStoppingIdleJobsAndRemovingThemRequireDifferentEvidence() throws {
        let f = Fixture()
        XCTAssertEqual(try f.removal.route(for: .stop) { _ in false }, .local)
        XCTAssertEqual(try f.removal.route(for: .stop) { _ in true }, .engine)
        XCTAssertThrowsError(try f.removal.route(for: .stop) { _ in nil })
        XCTAssertEqual(try f.removal.route(for: .uninstall) { _ in false }, .engine)
        f.jobs[.recovery] = 113
        XCTAssertThrowsError(try f.removal.route(for: .stop) { _ in true })
        XCTAssertThrowsError(try f.removal.route(for: .uninstall) { _ in false })
        f.jobs[.engine] = 113
        XCTAssertEqual(try f.removal.route(for: .stop) { _ in false }, .local)
        XCTAssertThrowsError(try f.removal.route(for: .uninstall) { _ in false })
        XCTAssertTrue(f.actions.isEmpty)
    }

    func testEngineExitIsAnObservationIndependentOfCommandSuccess() {
        for result: Int32 in [0, 5] {
            for status: Int32 in [0, 5, 113] {
                for delay in [1, 2, 99, 100, 101] {
                    let f = Fixture()
                    f.result = result
                    f.onTick = { if $0.ticks == delay { $0.jobs[.engine] = status } }
                    if status == 113 && delay <= 100 {
                        // Recovery can only request its own exit. An external observer must confirm it.
                        if result == 0 { XCTAssertNoThrow(try f.run()) } else { XCTAssertThrowsError(try f.run()) }
                        XCTAssertEqual(f.actions, ["stop engine", "unlink engine", "unlink recovery", "stop recovery"])
                        XCTAssertEqual(try f.removal.route(for: .uninstall) { _ in false }, .recovery)
                    } else {
                        XCTAssertThrowsError(try f.run())
                        XCTAssertEqual(f.actions, ["stop engine"])
                    }
                    XCTAssertEqual(f.ticks, status == 0 ? 100 : min(delay, 100))
                }
            }
        }
    }

    func testRemovalRetainsTheOriginalInstallationAndBothDefinitionsThroughTheWait() {
        for before in [true, false] {
            for replacement: Job? in [nil, .engine, .recovery] {
                let f = Fixture()
                let replace: (Fixture) -> Void = {
                    if let replacement { $0.files[replacement] = .unexpected } else { $0.current = false }
                }
                if before {
                    replace(f)
                } else {
                    f.onTick = {
                        $0.jobs[.engine] = 113
                        replace($0)
                    }
                }
                XCTAssertThrowsError(try f.run())
                XCTAssertThrowsError(try f.run())
                XCTAssertEqual(f.actions, before ? [] : ["stop engine"])
            }
        }
    }

    func testLateJournalRequiresRestorationAfterEngineExitBeforeDeletingAnything() throws {
        try ServiceActor.sync {
            let h = try Harness()
            try h.recovery.retire()
            let f = Fixture()
            let lease = EngineLease(
                bootID: "boot-A", sessionID: "app-A", ownerUID: h.uid, engine: try SystemIdentity.currentProcess(),
                now: 100, battery: .init(allowsBattery: true))
            let id = try h.store.claim(lease)
            try h.store.beginWrite(.init(generation: lease.generation, activationID: id))
            h.power.value.sleepDisabled = true
            h.power.failDisable = true
            let confirm = { @ServiceActor in
                XCTAssertEqual(f.jobs[.engine], 113)
                XCTAssertEqual(f.actions, ["stop engine"])
                try h.recovery.retire()
            }
            XCTAssertThrowsError(try f.removal.removeInstallation(whileCurrent: { true }, confirmRestored: confirm))
            XCTAssertEqual(f.actions, ["stop engine"])
            XCTAssertNotNil(try h.store.switchDuty())
            h.power.failDisable = false
            try f.removal.removeInstallation(whileCurrent: { true }, confirmRestored: confirm)
            XCTAssertNil(try h.store.switchDuty())
            XCTAssertEqual(h.power.value.sleepDisabled, false)
            XCTAssertEqual(f.actions, ["stop engine", "unlink engine", "unlink recovery", "stop recovery"])
        }
    }

    func testPartialRemovalCanResumeButNeverConsumesAReplacement() {
        let states: [Definition] = [.absent, .owned, .unexpected]
        for engine in states {
            for recovery in states {
                let f = Fixture()
                f.jobs[.engine] = 113
                f.files = [.engine: engine, .recovery: recovery]
                if engine == .unexpected || recovery == .unexpected {
                    XCTAssertThrowsError(try f.run())
                    XCTAssertTrue(f.actions.isEmpty)
                } else {
                    XCTAssertNoThrow(try f.run())
                    let unlinks = Job.allCases.filter { ($0 == .engine ? engine : recovery) == .owned }
                    XCTAssertEqual(f.actions, unlinks.map { "unlink \($0)" } + ["stop recovery"])
                }
            }
        }
    }

    func testReplacementDuringFinalRestorationCannotInheritRemovalConsent() {
        for replacement in ["app", "engine", "file"] {
            let f = Fixture()
            let confirm = {
                switch replacement {
                case "app": f.current = false
                case "engine": f.jobs[.engine] = 0
                default: f.files[.recovery] = .unexpected
                }
            }
            XCTAssertThrowsError(
                try f.removal.removeInstallation(whileCurrent: { f.current }, confirmRestored: confirm))
            XCTAssertEqual(f.actions, ["stop engine"])
        }
    }

    func testUncertainRegistrationAndReloadBlockRecoveryRemoval() {
        for job in Job.allCases {
            let f = Fixture()
            f.jobs[job] = 5
            XCTAssertThrowsError(try f.run())
            XCTAssertTrue(f.actions.isEmpty)
        }
        let f = Fixture()
        var action = f.removal
        let unlink = action.remove
        action.remove = { job in
            try unlink(job)
            if job == .recovery { f.jobs[.engine] = 0 }
        }
        XCTAssertThrowsError(try action.removeInstallation(whileCurrent: { true }, confirmRestored: {}))
        XCTAssertFalse(f.actions.contains("stop recovery"))
    }

    func testBothDevelopmentUnregisterPathsWaitForEngineWithoutDeletingPackageFiles() {
        for fallback in [true, false] {
            for status: Int32 in [5, 113] {
                let f = Fixture()
                f.onTick = { $0.jobs[.engine] = status }
                var unregister: [Job] = []
                func run() throws {
                    let confirm = { XCTAssertEqual(f.jobs[.engine], 113) }
                    try f.removal.unregisterEmbedded(confirmRestored: confirm) {
                        unregister.append($0)
                        return !fallback
                    }
                }
                if status == 113 { XCTAssertNoThrow(try run()) } else { XCTAssertThrowsError(try run()) }
                XCTAssertEqual(unregister, status == 113 ? [.engine, .recovery] : [.engine])
                XCTAssertEqual(f.actions, fallback ? unregister.map { "stop \($0)" } : [])
            }
        }
    }
}
