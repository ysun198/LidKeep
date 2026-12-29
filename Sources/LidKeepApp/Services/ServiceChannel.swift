import Foundation
import LidKeepCore
import LidKeepSystem

/// One lifetime for the XPC object and its identity. Only the current link
/// may announce a loss. Explicit retirement never requests a reconnect.
@MainActor
final class ServiceChannel {
    /// Foundation does not annotate NSXPCConnection as Sendable. Configuration,
    /// activation and replacement stay on MainActor. The only cross-queue
    /// operations on an already active link are sending an RPC and invalidation.
    struct Link: @unchecked Sendable {
        let id = UUID()
        private let peer: NSXPCConnection

        @MainActor init(connection: NSXPCConnection) { peer = connection }
        @MainActor var connection: NSXPCConnection { peer }
        func invalidate() { peer.invalidate() }

        func request(_ request: EngineRequest) async throws -> EngineSnapshot {
            try await withCheckedThrowingContinuation { continuation in
                let once = XPCReply(continuation, expiresAt: request.deadline.expiresAt)
                guard
                    let proxy = peer.remoteObjectProxyWithErrorHandler({ @Sendable error in
                        once.finish(.failure(error))
                    }) as? EngineProtocol
                else {
                    once.finish(.failure(ServiceError("无法访问后台服务。")))
                    return
                }
                do {
                    try proxy.request(JSONEncoder().encode(request)) { @Sendable data, message in
                        once.finish(
                            Result {
                                if let message { throw EngineRequestError(message: message) }
                                guard let data else { throw ServiceError("后台返回了空状态。") }
                                return try EngineSnapshot.decodeObservation(data)
                            })
                    }
                } catch { once.finish(.failure(error)) }
            }
        }
    }

    private enum State {
        case attaching(Link)
        case ready(Link)
    }
    private var state: State?
    var onDisconnect: (() -> Void)?

    var current: Link? {
        switch state {
        case .attaching(let link), .ready(let link): link
        case nil: nil
        }
    }

    var ready: Link? {
        if case .ready(let link) = state { return link }
        return nil
    }

    func activate(_ link: Link, awaitingAdmission: Bool = false) {
        invalidate()
        let lost: @Sendable () -> Void = { [weak self, id = link.id] in
            Task { @MainActor in self?.disconnect(id) }
        }
        link.connection.interruptionHandler = lost
        link.connection.invalidationHandler = lost
        state = awaitingAdmission ? .attaching(link) : .ready(link)
        link.connection.activate()
    }

    func confirm(_ id: UUID) throws {
        guard case .attaching(let link) = state, link.id == id else { throw CancellationError() }
        state = .ready(link)
    }

    func disconnect(_ id: UUID) {
        guard current?.id == id else { return }
        invalidate()
        onDisconnect?()
    }

    func invalidate() {
        let previous = current
        state = nil
        previous?.connection.invalidate()
    }
}
