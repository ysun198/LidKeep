import Darwin
import LidKeepCore
import XCTest

@testable import LidKeepSystem

final class SecureStateTests: XCTestCase {
    func testOnlyACompleteEditIDCanRetireAnExistingContractAndNeverCreateOne() throws {
        try ServiceActor.sync {
            let h = try Harness()
            let id = UUID()
            let url = h.folder.appendingPathComponent("state.lock")
            try h.store.withLock { try h.store.commitEdit(id) }
            let slot = try Data(contentsOf: url)
            XCTAssertEqual(slot, withUnsafeBytes(of: id.uuid) { Data($0) })
            XCTAssertEqual(try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile, true)
            XCTAssertTrue(h.recoveryStore.committedEdit(id))
            for size in 0..<slot.count {
                try slot.prefix(size).write(to: url)
                XCTAssertFalse(h.recoveryStore.committedEdit(id))
            }
            try h.store.withLock { try h.store.commitEdit(id) }
            let reopened = try RootStore(directory: h.folder, owner: getuid())
            let fresh = RecoveryController(store: reopened, power: h.power, bootID: "boot-A", continuousClock: nil)
            try fresh.start()
            XCTAssertTrue(reopened.committedEdit(id))
            XCTAssertNil(fresh.activeLease)
            XCTAssertNil(fresh.nextCheckDelay(now: 100, continuousNow: 100))
            XCTAssertTrue(h.power.mutations.isEmpty)
        }
    }

    func testOnlyAnExactPowerReturnAcknowledgementCanNarrowRecovery() throws {
        try ServiceActor.sync {
            let h = try Harness()
            try h.enable()
            let duty = try XCTUnwrap(h.store.switchDuty())
            let id = try XCTUnwrap(duty.activationID)
            let url = h.folder.appendingPathComponent("returned-switch-" + id.uuidString)
            let journal = try Data(contentsOf: h.folder.appendingPathComponent("owned-switch"))
            let wrongGeneration = RootStore.SwitchDuty(generation: "old", activationID: id)
            let encoder = JSONEncoder()
            try encoder.encode(["returned": wrongGeneration]).write(to: url)
            XCTAssertEqual(chmod(url.path, 0o600), 0)
            XCTAssertFalse(h.recoveryStore.switchReturned(for: duty))
            let wrongID = RootStore.SwitchDuty(generation: duty.generation, activationID: UUID())
            let other = h.folder.appendingPathComponent(
                "returned-switch-" + (try XCTUnwrap(wrongID.activationID)).uuidString)
            try encoder.encode(["returned": wrongID]).write(to: other)
            XCTAssertEqual(chmod(other.path, 0o600), 0)
            XCTAssertTrue(h.recoveryStore.switchReturned(for: wrongID))
            for data in [journal, Data("{}".utf8), Data("truncated".utf8)] {
                try data.write(to: url)
                XCTAssertFalse(h.recoveryStore.switchReturned(for: duty))
                XCTAssertEqual(try h.recoveryStore.switchJournal()?.stage, .writePending)
            }
            try FileManager.default.removeItem(at: url)
            XCTAssertFalse(h.recoveryStore.switchReturned(for: duty))
            try h.recovery.restoreOwnedSetting()
            XCTAssertFalse(h.power.lidOverride)
            XCTAssertEqual(try h.store.completed(duty), .ended)
            XCTAssertTrue(h.store.switchReturned(for: duty))
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
            XCTAssertFalse(h.store.powerSettled(for: duty), "The ordinary release needs no fallback receipt")
            try h.engine.tick(now: 101, consoleUID: h.uid)
            try h.pulse(102)
            try h.enable(at: 102)
            XCTAssertFalse(h.store.switchReturned(for: duty))
            XCTAssertFalse(h.store.switchReturned(for: wrongID))
            XCTAssertEqual(try h.store.switchJournal()?.stage, .writePending)
        }
    }

    func testLegacyReceiptsMustMatchTheFactGenerationAndActivation() throws {
        try ServiceActor.sync {
            let h = try Harness()
            try h.enable()
            let duty = try XCTUnwrap(h.store.switchDuty())
            let id = try XCTUnwrap(duty.activationID)
            let path = h.folder.appendingPathComponent("settled-power-" + id.uuidString)
            let encoder = JSONEncoder()
            let valid = try encoder.encode(["settled": duty])
            let wrongID = RootStore.SwitchDuty(generation: duty.generation, activationID: UUID())
            let wrongGeneration = RootStore.SwitchDuty(generation: "other", activationID: id)
            for invalid in [
                try encoder.encode(["settled": wrongID]), try encoder.encode(["settled": wrongGeneration]),
                try encoder.encode(["returned": duty]), Data(valid.dropLast()), Data("{}".utf8),
            ] {
                try invalid.write(to: path)
                XCTAssertEqual(chmod(path.path, 0o600), 0)
                XCTAssertFalse(h.recoveryStore.powerSettled(for: duty))
            }
            try valid.write(to: path)
            XCTAssertTrue(h.recoveryStore.powerSettled(for: duty))
            XCTAssertTrue(h.recoveryStore.switchReturned(for: duty))
            XCTAssertNil(try h.recoveryStore.completed(duty))
        }
    }

    func testJournalProgressIsBoundToTheFactAndExactActivation() throws {
        try ServiceActor.sync {
            let h = try Harness()
            try h.enable()
            let duty = try XCTUnwrap(h.store.switchDuty())
            let journal = h.folder.appendingPathComponent("owned-switch")
            let fd = open(journal.path, O_RDONLY)
            guard fd >= 0 else { return XCTFail("Missing journal") }
            defer { close(fd) }
            func read(_ name: String) -> Data {
                var data = Data(count: 32)
                let count = data.withUnsafeMutableBytes { fgetxattr(fd, name, $0.baseAddress, $0.count, 0, 0) }
                XCTAssertEqual(count, data.count)
                return data
            }
            let settled = Configuration.appID + ".power.settled"
            let returned = Configuration.appID + ".power.returned"
            XCTAssertEqual(read(settled), Data(count: 32))
            XCTAssertEqual(read(returned), Data(count: 32))
            h.store.recordSwitchReturn(duty)
            XCTAssertTrue(h.recoveryStore.switchReturned(for: duty))
            XCTAssertFalse(h.recoveryStore.powerSettled(for: duty))
            try h.store.sharePowerSettlement(for: duty)
            let valid = read(settled)
            XCTAssertNotEqual(valid, read(returned))
            for invalid in [read(returned), valid.dropLast(), valid + Data([0]), Data(count: 32)] {
                let result = invalid.withUnsafeBytes { fsetxattr(fd, settled, $0.baseAddress, $0.count, 0, 0) }
                XCTAssertEqual(result, 0)
                XCTAssertFalse(h.recoveryStore.powerSettled(for: duty))
            }
            try h.store.sharePowerSettlement(for: duty)
            for other in [
                RootStore.SwitchDuty(generation: "other", activationID: duty.activationID),
                RootStore.SwitchDuty(generation: duty.generation, activationID: UUID()),
            ] {
                XCTAssertFalse(h.recoveryStore.powerSettled(for: other))
                try h.store.sharePowerSettlement(for: other)
                XCTAssertEqual(read(settled), valid, "A stale writer cannot overwrite this journal")
            }
            XCTAssertTrue(h.recoveryStore.powerSettled(for: duty))
            XCTAssertNil(try h.recoveryStore.completed(duty))
        }
    }

    func testWatchdogCanFinishPowerButOnlyTheLockOwnerReleasesTheJournal() throws {
        try ServiceActor.sync {
            for next in 0...2 {
                let h = try Harness()
                try h.enable()
                let duty = try XCTUnwrap(h.store.switchDuty())
                let watchdog = try RootStore(directory: h.folder, owner: getuid())
                try h.store.withLock {
                    let fd = try watchdog.lockActivation()
                    defer { close(fd) }
                    SessionGuardian.restoreUntilConfirmed(
                        SleepRestoration(store: watchdog, power: h.power, bootID: "boot-A"), duty: duty)
                    XCTAssertEqual(h.power.sleepRequests, 1)
                    XCTAssertNil(try h.store.completed(duty))
                    XCTAssertEqual(try h.store.switchDuty(), duty)
                }
                // A different lid state now belongs to a later event. Do not
                // request sleep a second time, even after losing process memory.
                h.power.value.lidClosed = true
                switch next {
                case 0: _ = try h.engine.pause(sessionID: nil, now: 101)
                case 1: try h.recovery.sweep(now: 101, consoleUID: h.uid)
                default:
                    let fresh = try RootStore(directory: h.folder, owner: getuid())
                    try fresh.withLock { try SleepRestoration(store: fresh, power: h.power, bootID: "boot-A").finish() }
                }
                try h.engine.tick(now: 102, consoleUID: h.uid)
                XCTAssertEqual(h.power.sleepRequests, 1)
                XCTAssertEqual(h.power.mutations, [true, false])
                XCTAssertEqual(try h.store.completed(duty), .ended)
                XCTAssertNil(try h.owned())
                try h.pulse(103)
                try h.enable(at: 103)
                XCTAssertFalse(h.store.powerSettled(for: duty))
            }
        }
    }

    func testConcurrentRestorersDecideSleepOnceEvenAcrossAControlRead() throws {
        try ServiceActor.sync {
            for transactionFirst in [false, true] {
                for duringRequest in [false, true] {
                    let h = try Harness()
                    try h.enable()
                    let duty = try XCTUnwrap(h.store.switchDuty())
                    let independent = try RootStore(directory: h.folder, owner: getuid())
                    let fd = try independent.lockActivation()
                    defer { close(fd) }
                    let locked: @ServiceActor () throws -> Void = {
                        try h.store.withLock {
                            try SleepRestoration(store: h.store, power: h.power, bootID: "boot-A").finish(duty)
                        }
                    }
                    let watchdog: @ServiceActor () throws -> Void = {
                        try SleepRestoration(store: independent, power: h.power, bootID: "boot-A").restorePower(
                            for: duty)
                    }
                    let other = transactionFirst ? watchdog : locked
                    var visits = 0
                    let interrupt: @ServiceActor () -> Void = {
                        visits += 1
                        h.power.onControlRead = nil
                        h.power.beforeSleepRequest = nil
                        do {
                            try other()
                            if duringRequest { XCTFail("Another restorer entered the sleep decision") }
                        } catch {
                            if !duringRequest { XCTFail("A reader blocked recovery: \(error)") }
                        }
                    }
                    if duringRequest {
                        h.power.beforeSleepRequest = interrupt
                    } else {
                        h.power.onControlRead = interrupt
                    }
                    try (transactionFirst ? locked : watchdog)()
                    try other()
                    XCTAssertEqual(visits, 1)
                    XCTAssertEqual(h.power.sleepRequests, 1)
                    XCTAssertEqual(h.power.mutations, [true, false])
                    XCTAssertEqual(try h.store.completed(duty), .ended)
                    XCTAssertNil(try h.owned())
                }
            }
        }
    }

    func testBusyLidDecisionCannotKeepTheGlobalOverrideEnabled() throws {
        try ServiceActor.sync {
            let h = try Harness()
            try h.enable()
            let duty = try XCTUnwrap(h.store.switchDuty())
            try h.store.withLidDecision {
                XCTAssertThrowsError(
                    try SleepRestoration(store: h.recoveryStore, power: h.power, bootID: "boot-A").restorePower(
                        for: duty))
                XCTAssertFalse(h.power.lidOverride)
                XCTAssertEqual(h.power.sleepRequests, 0)
                XCTAssertTrue(h.store.switchReturned(for: duty))
                XCTAssertFalse(h.store.powerSettled(for: duty))
                XCTAssertNil(try h.store.completed(duty))
            }
            try h.store.withLock { try SleepRestoration(store: h.store, power: h.power, bootID: "boot-A").finish() }
            XCTAssertEqual(h.power.sleepRequests, 1)
            XCTAssertEqual(try h.store.completed(duty), .ended)
        }
    }

    func testWatchdogRechecksReceiptsOnEveryRetryEvenWithoutTheTransactionLock() throws {
        try ServiceActor.sync {
            let h = try Harness()
            try h.enable()
            let duty = try XCTUnwrap(h.store.switchDuty())
            let watchdog = try RootStore(directory: h.folder, owner: getuid())
            let activation = try watchdog.lockActivation()
            defer { close(activation) }
            try h.store.withLock {
                var restores = 0
                h.power.afterMutation = { if !$0 { restores += 1 } }
                h.power.failSleepRequest = true
                SessionGuardian.restoreUntilConfirmed(
                    SleepRestoration(store: watchdog, power: h.power, bootID: "boot-A"), duty: duty,
                    retry: {
                        h.power.failSleepRequest = false
                        h.power.lidOverride = true
                        h.power.value.sleepDisabled = true
                    })
                XCTAssertTrue(h.power.lidOverride)
                XCTAssertEqual(restores, 1)
                XCTAssertEqual(h.power.sleepRequests, 1)
                XCTAssertEqual(try h.store.switchJournal()?.stage, .switchReturned)
                XCTAssertNil(try h.store.completed(duty))
            }
            try h.recovery.sweep(now: 101, consoleUID: h.uid)
            try h.engine.tick(now: 101, consoleUID: h.uid)
            XCTAssertEqual(try h.store.completed(duty), .ended)
            XCTAssertTrue(h.power.lidOverride)
            XCTAssertEqual(h.power.sleepRequests, 1)
        }
    }

    func testReplacementDirectoryCannotAuthorizeOrAbsorbAnOldWritersReceipt() throws {
        try ServiceActor.sync {
            let h = try Harness()
            let original = h.folder.appendingPathComponent("journal")
            let store = try RootStore(directory: original, owner: getuid(), lockDirectory: h.folder)
            let lease = EngineLease(
                bootID: "boot-A", sessionID: "app-A", ownerUID: h.uid,
                engine: try SystemIdentity.currentProcess(), now: 100,
                battery: BatteryPolicy(allowsBattery: true))
            let first = RootStore.SwitchDuty(generation: lease.generation, activationID: try store.claim(lease))
            try FileManager.default.moveItem(at: original, to: h.folder.appendingPathComponent("previous"))
            let replacement = try RootStore(directory: original, owner: getuid(), lockDirectory: h.folder)
            XCTAssertThrowsError(try store.claim(lease))
            let second = RootStore.SwitchDuty(generation: lease.generation, activationID: try replacement.claim(lease))
            XCTAssertEqual(try store.switchDuty(), first)
            XCTAssertThrowsError(try store.beginWrite(first))
            try SleepRestoration(store: store, power: h.power, bootID: "boot-A").finish(first)
            XCTAssertEqual(try store.completed(first), .ended)
            XCTAssertNil(try replacement.completed(first))
            XCTAssertEqual(try replacement.switchDuty(), second)
            XCTAssertTrue(h.power.mutations.isEmpty)
            XCTAssertThrowsError(try store.claim(lease))
        }
    }

    func testLostReceiptDoesNotSettleADifferentActivation() throws {
        try ServiceActor.sync {
            let h = try Harness()
            try h.enable()
            let previous = try XCTUnwrap(h.store.switchDuty())
            try h.store.releaseOwnership()
            let next = try h.store.claim(XCTUnwrap(h.engine.activeLease))
            try SleepRestoration(store: h.store, power: h.power, bootID: "boot-A").finish(previous)
            XCTAssertFalse(h.power.lidOverride)
            XCTAssertEqual(try h.store.switchDuty()?.activationID, next)
        }
    }

    func testCancellationReceiptsCannotOverwriteACompletedActivation() throws {
        try ServiceActor.sync {
            var stopped: [ProcessIdentity] = []
            let h = try Harness(stopWriter: { stopped.append($0) })
            try h.enable()
            let lease = try XCTUnwrap(h.engine.activeLease)
            let completed = try XCTUnwrap(h.store.switchDuty())
            _ = try h.engine.pause(sessionID: "app-A", now: 100)
            try h.store.withLock {
                // No new watcher or Recovery admission has superseded the old witnesses.
                for _ in 0..<32 {
                    let id = try h.store.claim(lease)
                    let reservation = RootStore.SwitchDuty(generation: lease.generation, activationID: id)
                    try SleepRestoration(store: h.store, power: h.power, bootID: "boot-A").finish(reservation)
                }
                XCTAssertEqual(try h.store.completed(completed), .ended)
                XCTAssertThrowsError(try h.recovery.restoreOwnedSetting(reason: .systemSleep))
                XCTAssertTrue(stopped.isEmpty)
            }
            try h.pulse(101)
            try h.enable(at: 101)
            XCTAssertNil(try h.store.completed(completed), "A new write has replaced all earlier witnesses")
            XCTAssertEqual(h.power.mutations, [true, false, true])
        }
    }

    func testLegacyFixedNameReceiptsDischargeOnlyTheExactActivation() throws {
        try ServiceActor.sync {
            let h = try Harness()
            try h.enable()
            let duty = try XCTUnwrap(h.store.switchDuty())
            let id = try XCTUnwrap(duty.activationID)
            _ = try h.engine.pause(sessionID: "app-A", now: 100)
            let release = RootStore.Release.ended
            try FileManager.default.moveItem(
                at: h.folder.appendingPathComponent(release.receipt(for: id)),
                to: h.folder.appendingPathComponent(release.rawValue))
            XCTAssertFalse(h.store.evidence(for: duty).requiresRestoration)
            XCTAssertTrue(
                h.store.evidence(for: RootStore.SwitchDuty(generation: duty.generation, activationID: UUID()))
                    .requiresRestoration)
        }
    }

    func testOnlyAnUntouchedMatchingReservationSkipsRecovery() throws {
        try ServiceActor.sync {
            let h = try Harness()
            let lease = EngineLease(
                bootID: "boot-A", sessionID: "app-A", ownerUID: h.uid,
                engine: try SystemIdentity.currentProcess(), now: 100,
                battery: BatteryPolicy(allowsBattery: true))
            let first = RootStore.SwitchDuty(generation: lease.generation, activationID: try h.store.claim(lease))
            XCTAssertFalse(h.store.evidence(for: first).requiresRestoration)
            XCTAssertThrowsError(
                try h.store.beginWrite(RootStore.SwitchDuty(generation: first.generation, activationID: UUID())))
            try h.store.beginWrite(first)
            XCTAssertTrue(h.store.evidence(for: first).requiresRestoration)
            XCTAssertThrowsError(try h.store.beginWrite(first))
            try h.store.releaseOwnership()
            XCTAssertTrue(h.store.evidence(for: first).requiresRestoration)
            let next = RootStore.SwitchDuty(generation: lease.generation, activationID: try h.store.claim(lease))
            XCTAssertTrue(h.store.evidence(for: first).requiresRestoration)
            XCTAssertFalse(h.store.evidence(for: next).requiresRestoration)
        }
    }

    func testRecoveryRestartDiscardsAnUntouchedReservationPreservingExternalSleepSetting() throws {
        try ServiceActor.sync {
            let h = try Harness()
            let lease = EngineLease(
                bootID: "boot-A", sessionID: "app-A", ownerUID: h.uid,
                engine: try SystemIdentity.currentProcess(), now: 100,
                battery: BatteryPolicy(allowsBattery: true))
            let id = try h.store.claim(lease)
            let duty = RootStore.SwitchDuty(generation: lease.generation, activationID: id)
            h.power.lidOverride = true
            h.power.value.sleepDisabled = true
            var stopped: [ProcessIdentity] = []
            let restarted = RecoveryController(
                store: h.store, power: h.power, bootID: "boot-A", continuousClock: nil,
                stopWriter: { stopped.append($0) })
            try restarted.start()
            XCTAssertEqual(stopped, [lease.engine])
            XCTAssertNil(try h.owned())
            XCTAssertEqual(try h.store.completed(duty), .ended)
            XCTAssertTrue(h.power.lidOverride)
            XCTAssertTrue(h.power.mutations.isEmpty)
            XCTAssertEqual(h.power.sleepRequests, 0)
        }
    }

    func testWatchdogExcludesAReplacementWriterEvenWithLostJournalAndStalledTransaction() throws {
        try ServiceActor.sync {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("LidKeep-locks-\(UUID())")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(at: root) }
            let journal = root.appendingPathComponent("journal")
            let original = try RootStore(directory: journal, owner: getuid(), lockDirectory: root)
            let power = FakePower()
            try power.enableKeepAwake(beforeWrite: {})
            try original.withLock {
                let activation = try original.lockActivation()
                defer { close(activation) }
                try FileManager.default.removeItem(at: journal)
                let replacement = try RootStore(directory: journal, owner: getuid(), lockDirectory: root)
                XCTAssertThrowsError(try replacement.withLock(timeout: 0) {}) { error in
                    XCTAssertTrue(error is StoreLockError)
                }
                XCTAssertThrowsError(try replacement.lockActivation()) { error in
                    XCTAssertTrue(error is StoreLockError)
                }

                power.failSleepRequest = true
                var failures = 0
                SessionGuardian.restoreUntilConfirmed(
                    SleepRestoration(store: original, power: power, bootID: "boot-A"),
                    duty: RootStore.SwitchDuty(generation: "lost", activationID: UUID()),
                    retry: {
                        do {
                            let unexpected = try replacement.lockActivation()
                            close(unexpected)
                            XCTFail("A new writer acquired the gate during restoration")
                        } catch {
                            XCTAssertTrue(error is StoreLockError)
                        }
                        power.failSleepRequest = false
                    }, firstFailure: { _ in failures += 1 })
                XCTAssertEqual(failures, 1)
                XCTAssertFalse(power.lidOverride)
                XCTAssertEqual(power.sleepRequests, 2)
            }

            let replacement = try RootStore(directory: journal, owner: getuid(), lockDirectory: root)
            try replacement.withLock {
                let activation = try replacement.lockActivation()
                close(activation)
            }
        }
    }

    func testContentionHasBoundedWaitRatherThanHangingRecovery() throws {
        try ServiceActor.sync {
            let h = try Harness()
            try h.store.withLock {
                let started = ProcessInfo.processInfo.systemUptime
                // The same instance rejects reentry immediately. A second open
                // file description exercises the actual cross-worker wait.
                XCTAssertThrowsError(try h.recoveryStore.withLock(timeout: 0.05) {}) { error in
                    XCTAssertTrue(error is StoreLockError)
                }
                let elapsed = ProcessInfo.processInfo.systemUptime - started
                XCTAssertGreaterThanOrEqual(elapsed, 0.05)
                XCTAssertLessThan(elapsed, 0.5)
            }
            try h.recoveryStore.withLock {}
        }
    }

    func testSymlinkAndHardLinkFilesAreRejected() throws {
        try ServiceActor.sync {
            let h = try Harness()
            let external = h.folder.appendingPathComponent("external")
            try Data("not a lease".utf8).write(to: external)
            chmod(external.path, 0o600)
            let lease = h.folder.appendingPathComponent("owned-switch")
            XCTAssertEqual(symlink(external.path, lease.path), 0)
            XCTAssertThrowsError(try h.owned())
            try FileManager.default.removeItem(at: lease)
            XCTAssertEqual(link(external.path, lease.path), 0)
            XCTAssertThrowsError(try h.owned())
        }
    }

    func testPublicDirectoryOrWrongOwnerIsRejected() throws {
        try ServiceActor.sync {
            let h = try Harness()
            chmod(h.folder.path, 0o755)
            XCTAssertThrowsError(try RootStore(directory: h.folder, owner: getuid()))
            chmod(h.folder.path, 0o700)
            XCTAssertThrowsError(try RootStore(directory: h.folder, owner: getuid() + 1))
        }
    }

    func testSignatureRuleRejectsInputInjection() throws {
        XCTAssertThrowsError(try SystemIdentity.requirement(identifier: "com.example\n"))
        XCTAssertThrowsError(try SystemIdentity.requirement(identifier: "com.example", team: "1234567890\n"))
        XCTAssertThrowsError(try SystemIdentity.requirement(identifier: "id\" or true", team: "1234567890"))
        XCTAssertThrowsError(try SystemIdentity.requirement(identifier: Configuration.appID, team: "any"))
        XCTAssertTrue(
            try SystemIdentity.requirement(identifier: Configuration.appID, team: "1234567890").contains(
                "anchor apple generic"))
    }

    func testPeerRequirementsMatchTheBuildsPublisherPolicy() throws {
        for role in [Configuration.appID, Configuration.engineID, Configuration.recoveryID] {
            let rule = try SystemIdentity.requirement(identifier: role)
            XCTAssertTrue(rule.contains(Configuration.signingTeamID))
            XCTAssertTrue(rule.contains("identifier \"\(role)\""))
            #if !DEBUG
                XCTAssertTrue(rule.contains("1.2.840.113635.100.6.2.6"))
                XCTAssertTrue(rule.contains("1.2.840.113635.100.6.1.13"))
            #endif
        }
    }
}
