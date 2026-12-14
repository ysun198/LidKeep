// SPDX-FileCopyrightText: 2026 LidKeep contributors
// SPDX-License-Identifier: GPL-3.0-only

import LidKeepCore
import XCTest

@testable import LidKeepSystem

/// A finite protocol model, not a model of macOS. One generation, three
/// processes, delayed registry application and arbitrary process interleavings.
/// Native preference commits are atomic; scheduling/storage/API recovery are
/// explicit assumptions. Existing controller tests cover policy and rearming.
private struct ProtocolModel: Hashable {
    enum Phase: Hashable { case idle, preparing, claimed, guarded, armed, writeReady, persisted, active, cleared }
    enum Writer: Hashable { case running, stopped, dead }
    enum Journal: Hashable { case reserved, writePending, lidSleepPending }
    enum Mutation: CaseIterable {
        case none, missingGuardian, missingAck, skipFence, forgetPreference, revive
        case restoreReservation, skipWriteIntent, ignoreCancellation, publishAfterCancellation
        case rewriteAfterHandoff, forgetLidRequest
    }
    var phase: Phase = .idle
    var writer: Writer = .running
    var recoveryRunning = true
    var guardianRunning = false
    var started = false
    var permit = false
    var revoked = false
    var journal: Journal?
    var guardianReady = false
    var acknowledged = false
    var authorizationProof = false
    var pendingWrite = false
    var preference = false
    var applied = false
    var needsRestore = false
    var restoreSubmitted = false
    var sleepResolved = false
    var unauthorizedWrite = false
    var cancellationArrived = false
    var externalSetting = false
    var clearedExternalSetting = false

    var record: Bool { journal != nil }
    var lateWriter: Bool { writer != .dead && permit && pendingWrite }
    var restorer: Bool { writer == .running || recoveryRunning || guardianRunning }
    var violation: String? {
        if phase == .active && cancellationArrived { return "a cancelled activation cannot become visible" }
        if unauthorizedWrite { return "enable requires all protection acknowledgements" }
        if (preference || applied) && journal != .writePending { return "power obligation requires a write intent" }
        if clearedExternalSetting { return "cannot undo another App's override before ownership or after handoff" }
        if !record && restoreSubmitted && !sleepResolved { return "handoff alone cannot discharge lid sleep" }
        if permit && revoked { return "revoked permission cannot return" }
        if !record && lateWriter { return "discharge requires a fenced or revoked writer" }
        return nil
    }
    var recoveryRank: Int {
        (permit ? 64 : 0) + (preference ? 32 : 0) + (!restoreSubmitted ? 16 : 0) + (applied ? 8 : 0)
            + (journal == .writePending ? 4 : 0) + (!sleepResolved ? 4 : 0)
            + (record ? 2 : 0) + (guardianReady || phase == .cleared ? 1 : 0)
    }
    var recovered: Bool { !record && !preference && !applied && !guardianReady && !permit }

    func successors(_ mutation: Mutation) -> [(String, Self)] {
        var result: [(String, Self)] = []
        func step(_ name: String, _ enabled: Bool, _ edit: (inout Self) -> Void) {
            guard enabled else { return }
            var next = self
            edit(&next)
            if next != self { result.append((name, next)) }
        }
        step("explicit start", !started && writer == .running) {
            $0.started = true
            $0.permit = true
            $0.phase = .preparing
        }
        step("fsync journal", phase == .preparing && permit && writer == .running) {
            $0.journal = .reserved
            $0.phase = .claimed
        }
        step("guardian ready", phase == .claimed && permit && writer == .running) {
            $0.guardianReady = true
            $0.guardianRunning = true
            $0.phase = .guarded
        }
        step(
            "recovery ack",
            (phase == .guarded || (mutation == .missingGuardian && phase == .claimed)) && permit && writer == .running
                && recoveryRunning
        ) {
            $0.acknowledged = true
            $0.phase = .armed
        }
        let guardProof = guardianReady && guardianRunning
        let canAuthorize =
            phase == .armed || (mutation == .missingGuardian && phase == .claimed)
            || (mutation == .missingAck && phase == .guarded)
        step(
            "authorize write",
            canAuthorize && permit && writer == .running && record && !externalSetting
                && (guardProof || mutation == .missingGuardian) && (acknowledged || mutation == .missingAck)
        ) {
            $0.authorizationProof = guardProof && acknowledged && record && permit
            if mutation != .skipWriteIntent { $0.journal = .writePending }
            $0.phase = .writeReady
            $0.pendingWrite = true
        }
        step(
            "caller deadline or cancellation arrives",
            !cancellationArrived && [.preparing, .claimed, .guarded, .armed, .writeReady, .persisted].contains(phase)
        ) {
            $0.cancellationArrived = true
            $0.needsRestore = true
        }
        step(
            "persist true",
            phase == .writeReady && writer == .running && permit
                && (!cancellationArrived || mutation == .ignoreCancellation)
        ) {
            $0.pendingWrite = false
            $0.preference = true
            $0.phase = .persisted
            $0.unauthorizedWrite = !authorizationProof || $0.cancellationArrived
        }
        step("registry applies preference", applied != preference) { $0.applied = preference }
        step(
            "confirm enable",
            phase == .persisted && applied && writer == .running && permit
                && (!cancellationArrived || mutation == .publishAfterCancellation)
        ) { $0.phase = .active }
        step("another App wins before write", journal == .reserved && !pendingWrite && !externalSetting) {
            $0.externalSetting = true
            $0.needsRestore = true
        }
        step("terminal event", started && !needsRestore) { $0.needsRestore = true }
        step(
            "engine revokes",
            needsRestore && permit && writer == .running
                && (phase != .writeReady || cancellationArrived)
        ) {
            $0.permit = false
            $0.revoked = true
        }
        step("engine stalls", record && writer == .running) { $0.writer = .stopped }
        step("engine resumes", writer == .stopped) { $0.writer = .running }
        step("engine exits", record && writer != .dead) {
            $0.writer = .dead
            $0.permit = false
            $0.revoked = true
            $0.needsRestore = true
        }
        step("engine restarts without permission", writer == .dead) {
            $0.writer = .running
            $0.permit = false
            $0.revoked = true
        }
        step("recovery stalls", started && recoveryRunning) { $0.recoveryRunning = false }
        step("recovery resumes", !recoveryRunning) { $0.recoveryRunning = true }
        step("guardian exits", guardianRunning) { $0.guardianRunning = false }
        step("fence exact writer", needsRestore && record && permit && (recoveryRunning || guardianRunning)) {
            $0.writer = .dead
            $0.permit = false
            $0.revoked = true
        }
        let possibleWrite =
            journal == .writePending || mutation == .restoreReservation
            || (mutation == .rewriteAfterHandoff && journal == .lidSleepPending)
        step(
            "submit restore", needsRestore && record && possibleWrite && restorer && (!permit || mutation == .skipFence)
        ) {
            $0.preference = false
            $0.restoreSubmitted = true
            if $0.externalSetting { $0.clearedExternalSetting = true }
        }
        step("record handoff", journal == .writePending && restoreSubmitted && !preference && !applied && restorer) {
            $0.journal = .lidSleepPending
        }
        // preference/applied track our write only. The independent override
        // can appear while the sleep request is outstanding.
        let handedOff = journal == .lidSleepPending
        step("another App takes over", handedOff && !sleepResolved && !externalSetting) {
            $0.externalSetting = true
        }
        step("acknowledge lid sleep", handedOff && !externalSetting && !sleepResolved && restorer) {
            $0.sleepResolved = true
        }
        step("defer to external override", handedOff && externalSetting && !sleepResolved && restorer) {
            $0.sleepResolved = true
        }
        let confirmed = handedOff && (sleepResolved || mutation == .forgetLidRequest)
        step(
            "release journal",
            record && needsRestore && restorer
                && (((confirmed || journal == .reserved) && (!permit || mutation == .skipFence && confirmed))
                    || (mutation == .forgetPreference && !applied && !permit))
        ) {
            $0.journal = nil
            $0.phase = .cleared
        }
        step("guardian disarms", phase == .cleared && !preference && !applied) {
            $0.guardianReady = false
            $0.guardianRunning = false
            $0.phase = .idle
        }
        step("late heartbeat", mutation == .revive && revoked && !permit) { $0.permit = true }
        return result
    }

    /// Construct a legal, terminating recovery schedule once an independent
    /// restorer can run and native operations succeed. This is a reachability
    /// check under quiescent failures, not a proof of arbitrary OS scheduling.
    func recoveryPath() -> [Self]? {
        guard needsRestore && record && (recoveryRunning || guardianRunning) else { return nil }
        var path = [self]
        func take(_ action: String) {
            if let next = path.last!.successors(.none).first(where: { $0.0 == action })?.1 { path.append(next) }
        }
        take("fence exact writer")
        take("submit restore")
        take("registry applies preference")
        take("record handoff")
        take("acknowledge lid sleep")
        take("defer to external override")
        take("release journal")
        take("guardian disarms")
        return path
    }
}

final class ProtocolModelTests: XCTestCase {
    private func explore(_ mutation: ProtocolModel.Mutation) -> (
        states: Int, transitions: Int, counterexample: [String]?
    ) {
        var queue = [(ProtocolModel(), [String]())]
        var seen: Set<ProtocolModel> = [ProtocolModel()]
        var cursor = 0
        var transitions = 0
        while cursor < queue.count {
            let (state, trace) = queue[cursor]
            cursor += 1
            for (name, next) in state.successors(mutation) {
                transitions += 1
                if let violation = next.violation { return (seen.count, transitions, trace + [name, violation]) }
                if seen.insert(next).inserted { queue.append((next, trace + [name])) }
            }
            XCTAssertLessThan(seen.count, 100_000, "The bounded model unexpectedly grew")
            if seen.count >= 100_000 { break }
        }
        return (seen.count, transitions, nil)
    }

    func testFiniteInterleavingsPreserveSafety() {
        let result = explore(.none)
        XCTAssertNil(result.counterexample, result.counterexample?.joined(separator: " → ") ?? "")
        XCTAssertGreaterThan(result.states, 100)
        print("PROTOCOL_MODEL states=\(result.states) transitions=\(result.transitions) safety=passed")
    }

    func testMissingProtectionsHaveCounterexamples() {
        for mutation in ProtocolModel.Mutation.allCases where mutation != .none {
            let result = explore(mutation)
            XCTAssertNotNil(result.counterexample, "Mutation \(mutation) escaped the specification")
            print("PROTOCOL_MUTATION \(mutation): \(result.counterexample?.joined(separator: " → ") ?? "missing")")
        }
    }

    func testRecoveryHasADecreasingRankUnderItsAvailabilityAssumptions() {
        var queue = [ProtocolModel()]
        var seen = Set(queue)
        var cursor = 0
        var paths = 0
        while cursor < queue.count {
            let state = queue[cursor]
            cursor += 1
            if let path = state.recoveryPath() {
                for (before, after) in zip(path, path.dropFirst()) where before != after {
                    XCTAssertLessThan(after.recoveryRank, before.recoveryRank)
                    XCTAssertNil(after.violation)
                }
                XCTAssertTrue(path.last!.recovered)
                paths += 1
            }
            for (_, next) in state.successors(.none) where seen.insert(next).inserted { queue.append(next) }
        }
        XCTAssertGreaterThan(paths, 100)
        print("PROTOCOL_MODEL recovery_paths=\(paths) ranking=passed")
    }

    func testImplementationHonorsTheSameWriteAndDischargePreconditions() throws {
        try ServiceActor.sync {
            let h = try Harness()
            var enables = 0
            var disarms = 0
            var returns = 0
            h.power.beforeEnable = { [unowned h] in
                let lease = try XCTUnwrap(h.engine.activeLease)
                XCTAssertEqual(try h.store.ownership(), lease.generation)
                XCTAssertTrue(h.guardians.created.last?.isRunning == true)
                XCTAssertTrue(h.recovery.activeLease?.authorizes(lease) == true)
                enables += 1
            }
            h.power.beforeSleepRequest = { [unowned h] in
                XCTAssertEqual(try? h.recoveryStore.switchJournal()?.stage, .switchReturned)
                XCTAssertFalse(h.power.lidOverride)
                returns += 1
            }
            h.guardians.onDisarm = { [unowned h] in
                XCTAssertEqual(h.power.readSleepDisabled(), false)
                XCTAssertNil(try h.store.ownership())
                disarms += 1
            }
            for index in 0..<12 {
                try h.pulse(100)
                try h.enable(index.isMultiple(of: 2) ? .automatic : .timed)
                _ = try h.engine.execute(
                    .setDuration(minutes: AutoClose(rawValue: 60)!), sessionID: "app-A", uid: h.uid, now: 100,
                    consoleUID: h.uid)
                _ = try h.engine.pause(sessionID: "app-A", now: 100)
                try h.recovery.sweep(now: 100, consoleUID: h.uid)
            }
            XCTAssertEqual(enables, 12)
            XCTAssertEqual(returns, 12)
            XCTAssertEqual(disarms, 12)
        }
    }
}
