// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import LidKeepCore
import LidKeepSystem
import Synchronization

/// One revocation per protected generation. Only an already authenticated
/// connection can stop its own session. A reply cannot retire a later link.
final class LidRevocation: Sendable {
    private enum State {
        case armed
        case stopping(Task<EngineSnapshot, Error>)
        case retired
    }

    // A new generation or a new connection ends the authority of every
    // outstanding callback on the old pair. The UI owns only this binding.
    static func bind(
        _ previous: LidRevocation?, generation: String?, engine: ServiceChannel.Link?, recovery: ServiceChannel.Link?
    ) -> LidRevocation? {
        if let previous, previous.generation == generation, previous.engine.id == engine?.id,
            previous.recovery?.id == recovery?.id
        {
            return previous
        }
        previous?.retire()
        guard let generation, let engine else { return nil }
        return LidRevocation(generation, engine: engine, recovery: recovery)
    }

    private let generation: String
    private let engine: ServiceChannel.Link
    private let recovery: ServiceChannel.Link?
    private let state = Mutex(State.armed)

    init(_ generation: String, engine: ServiceChannel.Link, recovery: ServiceChannel.Link?) {
        self.generation = generation
        self.engine = engine
        self.recovery = recovery
    }

    func retire() { state.withLock { $0 = .retired } }

    static func pause(_ id: String, issuedAt: TimeInterval = ContinuousTime.now()) throws -> EngineRequest {
        try EngineRequest(
            .pause, target: .session(id), issuedAt: issuedAt, within: Configuration.recoveryRequestTimeout)
    }

    @discardableResult
    func stop(_ id: String) -> Task<EngineSnapshot, Error>? {
        guard id == generation else { return nil }
        return state.withLock { state -> Task<EngineSnapshot, Error>? in
            switch state {
            case .retired: return nil
            case .stopping(let task): return task
            case .armed:
                let issued = ContinuousTime.now()
                let task = Task.detached(priority: .userInitiated) { [self] in
                    let request = try Self.pause(id, issuedAt: issued)
                    do {
                        let reply = try await engine.request(request)
                        if !reply.isIdle { withdraw() }
                        return reply
                    } catch {
                        withdraw()
                        throw error
                    }
                }
                state = .stopping(task)
                return task
            }
        }
    }

    private func withdraw() {
        // Invalidation queues its handlers. Serialize the decision with
        // retirement so a later generation can never inherit this operation.
        state.withLock { state in
            guard case .stopping = state else { return }
            engine.invalidate()
            recovery?.invalidate()
        }
    }
}
