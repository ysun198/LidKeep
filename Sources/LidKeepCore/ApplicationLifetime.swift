// SPDX-FileCopyrightText: 2026 LidKeep contributors
// SPDX-License-Identifier: GPL-3.0-only

/// Recovery admits work only while an authenticated App for the console user is attached.
/// Accepting an uninstall seals admission until that client disconnects and restoration finishes.
public struct ApplicationLifetime: Sendable {
    public enum Retirement: Sendable { case endWorkers, removeInstallation }
    public enum Disconnect { case none, lastApplication, uninstall }
    public enum Access { case absent, blocked, available }
    private struct Client: Equatable, Sendable {
        let uid: UInt32
        let allowsControl: Bool
        let revision: UInt64
    }
    private enum State {
        case accepting([String: Client])
        case uninstalling(owner: String)
        case retiring(Retirement)
    }
    private var state: State = .accepting([:])
    public init() {}

    public var orphaned: Bool {
        if case .accepting(let clients) = state { return clients.isEmpty }
        return false
    }
    public var retirement: Retirement? {
        if case .retiring(let reason) = state { return reason }
        return nil
    }
    public func access(for consoleUID: UInt32?, connected: (String) -> Bool = { _ in true }) -> Access {
        guard case .accepting(let clients) = state, let consoleUID else { return .absent }
        let current = clients.filter { $0.value.uid == consoleUID && connected($0.key) }.values
        guard !current.isEmpty else { return .absent }
        return current.allSatisfy(\.allowsControl) ? .available : .blocked
    }

    public mutating func attach(_ id: String, uid: UInt32, consoleUID: UInt32?, allowsControl: Bool, revision: UInt64)
        -> Bool
    {
        guard case .accepting(var clients) = state, uid == consoleUID else { return false }
        let report = Client(uid: uid, allowsControl: allowsControl, revision: revision)
        if let previous = clients[id], revision <= previous.revision { return previous == report }
        clients[id] = report
        state = .accepting(clients)
        return true
    }

    public mutating func disconnect(_ id: String) -> Disconnect {
        switch state {
        case .accepting(var clients):
            guard clients.removeValue(forKey: id) != nil else { return .none }
            state = .accepting(clients)
            return clients.isEmpty ? .lastApplication : .none
        case .uninstalling(let owner) where owner == id: return .uninstall
        default: return .none
        }
    }

    public mutating func requestRemoval(from id: String, consoleUID: UInt32?) -> Bool {
        guard case .accepting(let clients) = state, let consoleUID, clients.count == 1, clients[id]?.uid == consoleUID
        else { return false }
        state = .uninstalling(owner: id)
        return true
    }

    public mutating func retire(_ reason: Retirement) {
        guard retirement == nil else { return }
        if case .uninstalling = state { state = .retiring(.removeInstallation) } else { state = .retiring(reason) }
    }
}
