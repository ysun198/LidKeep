// SPDX-FileCopyrightText: 2026 LidKeep contributors
// SPDX-License-Identifier: GPL-3.0-only

import Dispatch
import Foundation
import LidKeepCore

/// One checked execution domain per helper process. Native callbacks enter in
/// FIFO order; power transactions never yield while holding the journal lock.
@globalActor
public actor ServiceActor {
    public static let shared = ServiceActor()
    private nonisolated static let executor = ServiceExecutor()
    public nonisolated var unownedExecutor: UnownedSerialExecutor { Self.executor.asUnownedSerialExecutor() }
    public nonisolated static var queue: DispatchQueue { executor.queue }

    /// The native callback bridge follows Swift's MainActor.assumeIsolated
    /// implementation: check the executor before erasing the closure annotation.
    /// Closure erasure is confined to this checked bridge. VerifiedListener
    /// separately documents its borrowed native connection's ownership handoff.
    public nonisolated static func assumeIsolated<Value: Sendable>(
        _ operation: @ServiceActor () throws -> Value
    ) rethrows -> Value {
        shared.preconditionIsolated()
        return try withoutActuallyEscaping(operation) {
            try unsafeBitCast($0, to: (() throws -> Value).self)()
        }
    }

    public nonisolated static func sync<Value: Sendable>(
        _ operation: @ServiceActor () throws -> Value
    ) rethrows -> Value {
        dispatchPrecondition(condition: .notOnQueue(queue))
        return try queue.sync { try assumeIsolated(operation) }
    }

    public nonisolated static func enqueue(_ operation: @escaping @ServiceActor @Sendable () -> Void) {
        queue.async { assumeIsolated(operation) }
    }
}

private final class ServiceExecutor: SerialExecutor {
    let queue = DispatchQueue(label: Configuration.appID + ".service.control")

    func enqueue(_ job: consuming ExecutorJob) {
        let job = UnownedJob(job)
        let executor = asUnownedSerialExecutor()
        queue.async { job.runSynchronously(on: executor) }
    }

    func checkIsolated() { dispatchPrecondition(condition: .onQueue(queue)) }
}
