// SPDX-License-Identifier: GPL-3.0-only

import LidKeepCore
import XCTest

@testable import LidKeepEngineService
@testable import LidKeepRecoveryService
@testable import LidKeepSystem

/// Exercise the production runtime constructors without a launchd listener,
/// production journal, or a power override.
final class ServiceStartupTests: XCTestCase {
    func testDiagnosticReadsCannotSettleQueuedPowerOrAdvanceARevision() throws {
        try ServiceActor.sync {
            let h = try Harness()
            let engine = try EngineRuntime(store: h.store, team: Configuration.signingTeamID)
            XCTAssertNil(engine.diagnosticSnapshot())
            engine.changed()
            let first = try XCTUnwrap(engine.diagnosticSnapshot()?.monitoring)
            let at = ContinuousTime.now()
            XCTAssertTrue(engine.power.signals.receive(at: at))
            try h.recoveryStore.withLock {
                for _ in 0..<32 {
                    let sample = try XCTUnwrap(engine.diagnosticSnapshot())
                    XCTAssertTrue(sample.isIdle)
                    XCTAssertEqual(sample.monitoring, first)
                    XCTAssertEqual(engine.power.observationDeadline, at + Configuration.powerObservationTimeout)
                }
            }
            XCTAssertNotNil(engine.power.signals.take())
            XCTAssertNil(try h.owned())
        }
    }

    func testBusyTransactionDuringEngineRestartSurfacesTheOriginalError() throws {
        try ServiceActor.sync {
            let h = try Harness()
            let team = Configuration.signingTeamID
            try h.recoveryStore.withLock {
                XCTAssertThrowsError(try EngineRuntime(store: h.store, team: team)) { error in
                    XCTAssertEqual(error as? StoreLockError, .busy)
                }
            }
            let engine = try EngineRuntime(store: h.store, team: team)
            XCTAssertFalse(engine.controller.hasWork)
            XCTAssertNil(try h.owned())
        }
    }

    func testFailedStartupCanUnwindRepeatedlyAndRecoveryCanReconcile() throws {
        try ServiceActor.sync {
            let h = try Harness()
            let team = Configuration.signingTeamID
            let recovery = RecoveryRuntime(store: h.recoveryStore, bootID: "boot-A", team: team)
            try h.store.withLock {
                for _ in 0..<32 {
                    XCTAssertThrowsError(try EngineRuntime(store: h.store, team: team)) { error in
                        XCTAssertEqual(error as? StoreLockError, .busy)
                    }
                }
                recovery.start()
                XCTAssertFalse(recovery.controller.canAuthorize)
            }
            // A stale timer after the lock is released must not run the scheduled retry early.
            for _ in 0..<1_000 { recovery.checkDeadline() }
            XCTAssertFalse(recovery.controller.canAuthorize)
            recovery.scheduleSynchronization(after: 0)
            recovery.checkDeadline()
            XCTAssertTrue(recovery.controller.canAuthorize)
            XCTAssertNil(recovery.controller.activeLease)
            XCTAssertNil(try h.owned())
        }
    }
}
