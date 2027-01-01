import Foundation
import LidKeepCore
import Synchronization

@ServiceActor
public final class VerifiedListener: NSObject, NSXPCListenerDelegate {
    public struct Peer: Sendable {
        public let sessionID: String
        public let uid: UInt32
        public let pid: Int32
    }
    public typealias Factory = @ServiceActor (Peer, @escaping @ServiceActor @Sendable (Bool) -> Void) -> AnyObject
    private let interface: NSXPCInterface
    private let factory: Factory
    private let ended: @ServiceActor (String) -> Void
    private let consoleOnly: Bool
    private let requiredUID: UInt32?
    private final class PeerLifetime: Sendable {
        let connected = Atomic(true)
    }
    private struct Connection {
        let peer: NSXPCConnection
        let lifetime: PeerLifetime
    }
    private var connections: [String: Connection] = [:]
    private var observers: [String: Bool] = [:]
    private let events: NSXPCInterface?
    private let listener: NSXPCListener

    public init(
        serviceName: String, acceptedIdentifier: String, team: String,
        interface: NSXPCInterface, events: NSXPCInterface? = nil, consoleOnly: Bool = true, requiredUID: UInt32? = nil,
        ended: @escaping @ServiceActor (String) -> Void = { _ in }, factory: @escaping Factory
    ) throws {
        self.interface = interface
        self.events = events
        self.factory = factory
        self.ended = ended
        self.consoleOnly = consoleOnly
        self.requiredUID = requiredUID
        listener = NSXPCListener(machServiceName: serviceName)
        super.init()
        // The OS rejects an untrusted peer before invoking our delegate or decoding commands.
        let requirement = try SystemIdentity.requirement(identifier: acceptedIdentifier, team: team)
        listener.setConnectionCodeSigningRequirement(requirement)
        listener.delegate = self
    }

    public func start() { listener.activate() }

    public func isConnected(_ session: String) -> Bool {
        connections[session]?.lifetime.connected.load(ordering: .acquiring) == true
    }

    private func observe(_ session: String, lockOnClose: Bool) {
        if isConnected(session) { observers[session] = lockOnClose }
    }

    package func requiresLock(_ session: String) -> Bool { observers[session] == true }

    package func ownerEvents(_ session: String) -> EngineEventsProtocol? {
        guard isConnected(session), requiresLock(session) else { return nil }
        return connections[session]?.peer.remoteObjectProxyWithErrorHandler({ @Sendable _ in }) as? EngineEventsProtocol
    }

    package func publish(_ data: Data, consoleUID: UInt32?) {
        let targets = observers.keys.compactMap { isConnected($0) ? connections[$0]?.peer : nil }
        for target in targets where !consoleOnly || target.effectiveUserIdentifier == consoleUID {
            (target.remoteObjectProxyWithErrorHandler({ @Sendable _ in }) as? EngineEventsProtocol)?.updated(data)
        }
    }

    /// A stream is private to the authenticated Engine connection that armed it.
    package func recoveryEvents(for session: String) -> RecoveryEventsProtocol? {
        guard isConnected(session) else { return nil }
        return connections[session]?.peer.remoteObjectProxyWithErrorHandler({ @Sendable _ in })
            as? RecoveryEventsProtocol
    }

    public nonisolated func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection)
        -> Bool
    {
        // Query the console on the listener's callback queue. Commands still
        // verify their own caller at use, including changes after acceptance.
        let uid = connection.effectiveUserIdentifier
        guard requiredUID == nil || uid == requiredUID else { return false }
        guard !consoleOnly || (uid != 0 && uid == SystemIdentity.consoleUID()) else { return false }
        // Foundation lends this not-yet-activated connection to its delegate.
        // Complete the transfer synchronously; the native callback never uses
        // it afterwards. Keep this SDK ownership bridge local to acceptance.
        nonisolated(unsafe) let incoming = connection
        return ServiceActor.sync { accept(incoming, uid: uid) }
    }

    private func accept(_ connection: NSXPCConnection, uid: UInt32) -> Bool {
        let session = UUID().uuidString
        let lifetime = PeerLifetime()
        connection.exportedInterface = interface
        connection.exportedObject = factory(
            Peer(sessionID: session, uid: uid, pid: connection.processIdentifier),
            { [weak self] in self?.observe(session, lockOnClose: $0) })
        connection.remoteObjectInterface = events
        connection.invalidationHandler = { @Sendable [weak self] in
            guard lifetime.connected.exchange(false, ordering: .acquiringAndReleasing), let self else { return }
            ServiceActor.enqueue {
                self.connections.removeValue(forKey: session)
                self.observers.removeValue(forKey: session)
                self.ended(session)
            }
        }
        connections[session] = Connection(peer: connection, lifetime: lifetime)
        connection.activate()
        return true
    }
}
