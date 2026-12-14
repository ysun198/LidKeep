// SPDX-FileCopyrightText: 2026 LidKeep contributors
// SPDX-License-Identifier: GPL-3.0-only

import Darwin
import LidKeepCore
import XCTest

@testable import LidKeepSystem

final class ProcessIdentityTests: XCTestCase {
    func testCurrentIdentityRoundTripsAndMatchesNativeProcess() throws {
        let identity = try SystemIdentity.currentProcess()
        XCTAssertEqual(identity.pid, getpid())
        XCTAssertTrue(SystemIdentity.isWellFormed(identity))
        XCTAssertEqual(try JSONDecoder().decode(ProcessIdentity.self, from: JSONEncoder().encode(identity)), identity)
        var token = try SystemIdentity.nativeToken(identity)
        XCTAssertEqual(audit_token_to_pid(token), getpid())
        XCTAssertEqual(proc_signal_with_audittoken(&token, SIGCONT), 0)
    }

    func testMalformedTokensAndMismatchedPIDsAreRejected() throws {
        let identity = try SystemIdentity.currentProcess()
        for length in [0, 1, 31, 33, 64] {
            let invalid = ProcessIdentity(pid: identity.pid, auditToken: Data(repeating: 0, count: length))
            XCTAssertFalse(SystemIdentity.isWellFormed(invalid))
            XCTAssertThrowsError(try SystemIdentity.signal(invalid, 0))
        }
        let mismatched = ProcessIdentity(pid: identity.pid + 1, auditToken: identity.auditToken)
        XCTAssertFalse(SystemIdentity.isWellFormed(mismatched))
        XCTAssertThrowsError(try SystemIdentity.signal(mismatched, 0))
    }

    func testKernelRejectsAnotherIncarnationOfTheSamePID() throws {
        let identity = try SystemIdentity.currentProcess()
        var stale = try SystemIdentity.nativeToken(identity)
        // XNU's audit token pidversion slot. Alter the incarnation while
        // retaining the real live PID. SIGCONT leaves this running test
        // process running; an obsolete token must fail the kernel lookup.
        stale.val.7 ^= 0x8000_0000
        XCTAssertEqual(proc_signal_with_audittoken(&stale, SIGCONT), ESRCH)
        XCTAssertNoThrow(try SystemIdentity.signal(identity, SIGCONT))
    }

    func testWriterFenceDistinguishesAnUnverifiedLiveProcessFromAnEndedProcess() throws {
        let identity = try SystemIdentity.currentProcess()
        XCTAssertThrowsError(try StalledEngineRecovery.stopWriter(identity, team: "FU7NG39K5N"))

        var token = try SystemIdentity.nativeToken(identity)
        token.val.7 ^= 0x8000_0000
        let ended = ProcessIdentity(pid: identity.pid, auditToken: withUnsafeBytes(of: &token) { Data($0) })
        XCTAssertNoThrow(try StalledEngineRecovery.stopWriter(ended, team: "FU7NG39K5N"))
    }

    func testRecoveryJournalCannotClaimAnotherWriter() throws {
        try ServiceActor.sync {
            let h = try Harness()
            let lease = EngineLease(
                bootID: "boot-A", sessionID: "app", ownerUID: h.uid,
                engine: ProcessIdentity(pid: 2, auditToken: Data()), now: 100,
                battery: BatteryPolicy(allowsBattery: true))
            XCTAssertThrowsError(try h.store.claim(lease))
            XCTAssertNil(try h.store.ownership())
            XCTAssertTrue(h.power.mutations.isEmpty)
        }
    }
}
