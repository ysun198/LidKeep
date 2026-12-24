import Foundation
import LidKeepCore
import LidKeepSystem
import OSLog
import Synchronization

/// An authenticated service rejection leaves the transport and its live session intact.
struct EngineRequestError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// A missing reply is ambiguous for a mutation. A late observation has
/// no authority and may be discarded without detaching a healthy owner.
struct ReplyTimeout: LocalizedError {
    var errorDescription: String? { "后台服务响应超时，请稍后重试。" }
    func requiresDisconnect(for command: EngineCommand) -> Bool { command.changesSession }
}

final class XPCReply<Value: Sendable>: Sendable {
    private struct State {
        var continuation: CheckedContinuation<Value, Error>?
        var timeout: Task<Void, Never>?
    }
    private let state: Mutex<State>
    private let expiresAt: TimeInterval

    convenience init(
        _ continuation: CheckedContinuation<Value, Error>,
        timeout interval: TimeInterval = Configuration.engineRequestTimeout
    ) {
        self.init(continuation, expiresAt: ContinuousTime.now() + interval)
    }

    init(_ continuation: CheckedContinuation<Value, Error>, expiresAt: TimeInterval) {
        self.expiresAt = expiresAt
        state = Mutex(State(continuation: continuation))
        state.withLock { state in
            state.timeout = Task {
                // Use sleep-inclusive time even if the callback queue stalls.
                while !Task.isCancelled {
                    let remaining = expiresAt - ContinuousTime.now()
                    guard remaining > 0 else {
                        finish(.failure(Self.timedOut))
                        return
                    }
                    do { try await Task.sleep(for: .seconds(remaining), clock: .continuous) } catch { return }
                }
            }
        }
    }

    private static var timedOut: ReplyTimeout { ReplyTimeout() }

    func finish(_ result: Result<Value, Error>) {
        let (saved, timer) = state.withLock { state in
            let result = (state.continuation, state.timeout)
            state.continuation = nil
            state.timeout = nil
            return result
        }
        timer?.cancel()
        // A late success must not win a race with a pending timeout callback.
        saved?.resume(with: ContinuousTime.now() < expiresAt ? result : .failure(Self.timedOut))
    }
}

@MainActor
protocol EngineServing: AnyObject {
    var onSnapshot: ((EngineSnapshot) -> Void)? { get set }
    var onDisconnect: (() -> Void)? { get set }
    func send(_ request: EngineRequest) async throws -> EngineSnapshot
    func invalidate()
}

/// Only observations and lifecycle cleanup can bypass a user gesture's target.
enum ServiceAction { case status, heartbeat, shutdown }

extension EngineServing {
    func send(_ action: ServiceAction) async throws -> EngineSnapshot {
        let command: EngineCommand =
            switch action {
            case .status: .status
            case .heartbeat: .heartbeat
            case .shutdown: .pause
            }
        return try await send(EngineRequest(command, target: .current, issuedAt: ContinuousTime.now()))
    }
}

private final class EngineEvents: NSObject, EngineEventsProtocol, Sendable {
    let receive: @Sendable (Data) -> Void
    init(receive: @escaping @Sendable (Data) -> Void) { self.receive = receive }
    func updated(_ snapshot: Data) { receive(snapshot) }
}

extension EngineSnapshot {
    /// Direct replies and pushes must carry the same ordering evidence.
    static func decodeObservation(_ data: Data) throws -> Self {
        let value = try JSONDecoder().decode(Self.self, from: data)
        guard value.isCompatible, let order = value.monitoring, !order.instance.isEmpty, order.revision > 0,
            value.sessionGeneration.map(EngineLease.validGeneration) != false
        else {
            throw ServiceError("无法确认后台状态，请重新打开 LidKeep。")
        }
        return value
    }

    var isCompatible: Bool {
        version == Configuration.version && buildNumber == Configuration.buildNumber
            && protocolVersion == Configuration.protocolVersion
    }
}

@MainActor
final class EngineClient: EngineServing {
    private let channel = ServiceChannel()
    private let logger = Logger(subsystem: Configuration.appID, category: "app-transport")
    var onSnapshot: ((EngineSnapshot) -> Void)?
    var onDisconnect: (() -> Void)? {
        get { channel.onDisconnect }
        set { channel.onDisconnect = newValue }
    }

    func invalidate() { channel.invalidate() }

    // Foundation's concrete proxy and lifecycle blocks lack Sendable metadata.
    // Explicit callback attributes prevent inheriting MainActor before XPC
    // invokes the block on its private queue; only Sendable values hop back.
    func send(_ request: EngineRequest) async throws -> EngineSnapshot {
        guard request.isOpen(at: ContinuousTime.now()) else {
            throw EngineRequestError(message: "操作已过期，请重试。")
        }
        let link = try channel.ready ?? connect()
        let connection = link.connection
        let id = link.id
        do {
            let snapshot: EngineSnapshot = try await withCheckedThrowingContinuation { continuation in
                let once = XPCReply(continuation, expiresAt: request.deadline.expiresAt)
                guard
                    let proxy = connection.remoteObjectProxyWithErrorHandler({ @Sendable error in
                        once.finish(.failure(error))
                    })
                        as? EngineProtocol
                else {
                    once.finish(.failure(ServiceError("无法访问后台服务。")))
                    return
                }
                let reply: @Sendable (Data?, String?) -> Void = { data, message in
                    if let message {
                        once.finish(.failure(EngineRequestError(message: message)))
                        return
                    }
                    guard let data else {
                        once.finish(.failure(ServiceError("后台返回了空状态。")))
                        return
                    }
                    do { once.finish(.success(try EngineSnapshot.decodeObservation(data))) } catch {
                        once.finish(.failure(error))
                    }
                }
                do {
                    proxy.request(try JSONEncoder().encode(request), withReply: reply)
                } catch {
                    once.finish(.failure(error))
                }
            }
            // A decoded reply can wait for MainActor while the connection is
            // replaced. It must not overwrite the new service's current state.
            guard channel.ready?.id == id else {
                throw ServiceError("后台连接已改变，请重试。")
            }
            return snapshot
        } catch {
            // A late failure from an old request must not tear down a connection
            // that a newer user action has already established.
            if let timeout = error as? ReplyTimeout {
                let detach = timeout.requiresDisconnect(for: request.command)
                let age = ContinuousTime.now() - request.issuedAt
                logger.error(
                    "Engine reply expired heartbeat=\(request.command == .heartbeat) detach=\(detach) age=\(age, privacy: .public)"
                )
                if detach { channel.disconnect(id) }
            } else if !(error is EngineRequestError) {
                logger.error("Engine transport failure code=\((error as NSError).code, privacy: .public)")
                channel.disconnect(id)
            }
            throw error
        }
    }

    private func connect() throws -> ServiceChannel.Link {
        let connection = NSXPCConnection(machServiceName: Configuration.engineID, options: .privileged)
        connection.setCodeSigningRequirement(try SystemIdentity.requirement(identifier: Configuration.engineID))
        connection.remoteObjectInterface = NSXPCInterface(with: EngineProtocol.self)
        connection.exportedInterface = NSXPCInterface(with: EngineEventsProtocol.self)
        let link = ServiceChannel.Link(connection: connection)
        let id = link.id
        connection.exportedObject = EngineEvents { [weak self] data in
            Task { @MainActor in
                guard let self, self.channel.ready?.id == id else { return }
                guard let value = try? EngineSnapshot.decodeObservation(data) else {
                    self.channel.disconnect(id)
                    return
                }
                self.onSnapshot?(value)
            }
        }
        channel.activate(link)
        let lost: @Sendable (Error) -> Void = { [weak self] _ in
            Task { @MainActor in self?.channel.disconnect(id) }
        }
        guard let proxy = connection.remoteObjectProxyWithErrorHandler(lost) as? EngineProtocol else {
            channel.disconnect(id)
            throw ServiceError("无法访问后台服务。")
        }
        proxy.observe()
        return link
    }
}
