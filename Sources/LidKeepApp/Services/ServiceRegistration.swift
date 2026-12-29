import Foundation
import LidKeepCore
import LidKeepSystem
import ServiceManagement

@MainActor
protocol ServiceRegistering: AnyObject {
    var safetyLink: ServiceChannel.Link? { get }
    var onDisconnect: (() -> Void)? { get set }
    func state() -> ServiceRegistration.State
    func register() async throws
    func prepareForMaintenance(_ action: ManagedServices.Maintenance) async throws -> ManagedServices.MaintenanceRoute
    func detachApplication()
    func syncDesktopAdmission() async throws
    func unregister() async throws
    func removeInstallation() async throws
    func setLoginEnabled(_ enabled: Bool) throws
    func openApproval()
}

/// Only an acknowledged report on this exact link can be elided. Clear
/// the acknowledgement before awaiting a change, including a veto.
struct DesktopAdmission {
    private var acknowledged: (link: UUID, allowed: Bool)?
    private(set) var revision: UInt64 = 0

    mutating func begin(link: UUID, allowed: Bool) -> UInt64? {
        if acknowledged?.link == link && acknowledged?.allowed == allowed { return nil }
        acknowledged = nil
        revision &+= 1
        return revision
    }

    mutating func confirm(_ revision: UInt64, link: UUID, allowed: Bool) {
        guard self.revision == revision else { return }
        acknowledged = (link, allowed)
    }
}

@MainActor
final class ServiceRegistration: ServiceRegistering {
    private let channel = ServiceChannel()
    var safetyLink: ServiceChannel.Link? { channel.ready }
    var onDisconnect: (() -> Void)? {
        get { channel.onDisconnect }
        set { channel.onDisconnect = newValue }
    }
    private let installerManaged = ManagedServices.usesInstaller
    private var applicationReady: Bool { channel.ready != nil }
    private var desktop = DesktopAdmission()
    struct State {
        let installed: Bool
        let needsApproval: Bool
        let hasServices: Bool
        let loginEnabled: Bool
        let applicationAttached: Bool
        var canConnect: Bool { installed && applicationAttached }
    }
    private lazy var engine = SMAppService.daemon(plistName: "\(Configuration.engineID).plist")
    private lazy var recovery = SMAppService.daemon(plistName: "\(Configuration.recoveryID).plist")

    func state() -> State {
        if installerManaged {
            let installation = ManagedServices().installation
            return State(
                installed: installation == .installed, needsApproval: false, hasServices: installation != .absent,
                loginEnabled: SMAppService.mainApp.status == .enabled, applicationAttached: applicationReady)
        }
        // Read each OS status once per refresh instead of during every SwiftUI body evaluation.
        let statuses = [engine.status, recovery.status]
        return State(
            installed: statuses.allSatisfy { $0 == .enabled },
            needsApproval: statuses.contains(.requiresApproval),
            hasServices: statuses.contains { $0 == .enabled || $0 == .requiresApproval },
            loginEnabled: SMAppService.mainApp.status == .enabled, applicationAttached: applicationReady)
    }

    func register() async throws {
        try InstallationObserver.requireUsableLocation()
        if installerManaged, ManagedServices().installation != .installed {
            throw ServiceError("后台服务安装不完整，请重新安装 LidKeep。")
        }
        // SMAppService can return before its background registration settles. Preserve the
        // user's installation intent, attempt both jobs, then observe/retry boundedly.
        // Engine still refuses to enable SleepDisabled until Recovery has a fresh pulse.
        var lastError: Error?
        let deadline = ProcessInfo.processInfo.systemUptime + 20
        for attempt in 0..<20 {
            try Task.checkCancellation()
            guard ProcessInfo.processInfo.systemUptime < deadline else { break }
            if !installerManaged && attempt % 5 == 0 {
                for service in [recovery, engine] {
                    let status = service.status
                    // Pending consent can outlive a removed launchd job or a moved app.
                    // Re-establish registration before waiting for the user to approve it.
                    if attempt == 0 || status != .enabled {
                        do { try service.register() } catch { lastError = error }
                    }
                }
            }
            let current = state()
            if installerManaged || recovery.status == .enabled {
                do {
                    try await attachApplication(
                        timeout: min(3, max(0.01, deadline - ProcessInfo.processInfo.systemUptime)))
                } catch { lastError = error }
            }
            if current.installed && applicationReady { return }
            if current.needsApproval {
                return
            }
            try await Task.sleep(
                nanoseconds: UInt64(min(1, max(0, deadline - ProcessInfo.processInfo.systemUptime)) * 1_000_000_000))
        }
        throw lastError
            ?? ServiceError(
                installerManaged
                    ? "后台服务尚未就绪，请重新打开或重新安装 LidKeep。"
                    : "后台注册尚未完成。请检查系统设置中的后台活动后重试。")
    }

    func prepareForMaintenance(_ action: ManagedServices.Maintenance) async throws -> ManagedServices.MaintenanceRoute {
        guard installerManaged else { throw ServiceError("请从已安装的 LidKeep 执行此操作。") }
        let managed = ManagedServices()
        let route = try await managed.route(for: action)
        switch route {
        case .local: return .local
        case .engine: try await register()
        case .recovery:
            // Only explicit removal can attach to an incomplete installation.
            try InstallationObserver.requireUsableLocation()
            try await attachApplication(timeout: 3)
        }
        guard try await managed.route(for: action) == route, applicationReady else { throw CancellationError() }
        return route
    }

    private func attachApplication(timeout: TimeInterval) async throws {
        if applicationReady { return }
        let connection = NSXPCConnection(
            machServiceName: Configuration.recoveryID + ".application", options: .privileged)
        connection.setCodeSigningRequirement(
            try SystemIdentity.requirement(identifier: Configuration.recoveryID))
        connection.remoteObjectInterface = NSXPCInterface(with: ApplicationLifetimeProtocol.self)
        let link = ServiceChannel.Link(connection: connection)
        channel.activate(link, awaitingAdmission: true)
        do {
            try await reportDesktop(on: link, timeout: timeout)
            try channel.confirm(link.id)
        } catch {
            if channel.current?.id == link.id { channel.invalidate() }
            throw error
        }
    }

    func syncDesktopAdmission() async throws {
        guard let link = channel.current else {
            throw ServiceError("后台服务尚未连接。")
        }
        do {
            try await reportDesktop(on: link, timeout: 3)
        } catch {
            // An unacknowledged restriction cannot leave a stale grant attached.
            channel.disconnect(link.id)
            throw error
        }
    }

    private func reportDesktop(on link: ServiceChannel.Link, timeout: TimeInterval) async throws {
        let connection = link.connection
        let before = desktop.revision
        let allowsControl = await DesktopCompatibility.allowsControl()
        guard channel.current?.id == link.id else { throw CancellationError() }
        // A veto that overtook the read can only be cleared by a fresh scan.
        if allowsControl && before != desktop.revision { return }
        guard let revision = desktop.begin(link: link.id, allowed: allowsControl) else { return }
        let accepted: Bool = try await withCheckedThrowingContinuation { continuation in
            let once = XPCReply<Bool>(continuation, timeout: timeout)
            guard
                let proxy = connection.remoteObjectProxyWithErrorHandler({ @Sendable error in
                    once.finish(.failure(error))
                }) as? ApplicationLifetimeProtocol
            else {
                once.finish(.failure(ServiceError("无法准备 LidKeep。")))
                return
            }
            proxy.attach(allowsControl: allowsControl, revision: revision) { once.finish(.success($0)) }
        }
        guard channel.current?.id == link.id else { throw CancellationError() }
        guard desktop.revision == revision else { return }
        guard accepted else { throw ServiceError("LidKeep 正在完成清理，请稍候。") }
        desktop.confirm(revision, link: link.id, allowed: allowsControl)
    }

    func unregister() async throws {
        if installerManaged {
            detachApplication()
            // Restoration was confirmed by the caller. Another authenticated
            // client may still hold an on-demand Mach service connection.
            return
        }
        // The caller has verified current power state, even after a lost Engine reply.
        // The user's login preference is separate from this run's daemon lifetime.
        for service in [engine, recovery] {
            guard service.status != .notRegistered && service.status != .notFound else { continue }
            do {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    service.unregister { @Sendable error in
                        if let error { continuation.resume(throwing: error) } else { continuation.resume() }
                    }
                }
            } catch {
                // Independent crash/removal cleanup can finish this same job.
                guard service.status == .notRegistered || service.status == .notFound else { throw error }
            }
        }
        detachApplication()
    }

    func removeInstallation() async throws {
        guard installerManaged, let connection = channel.ready?.connection else {
            throw ServiceError("后台服务尚未连接，无法卸载。")
        }
        let accepted: Bool?
        do {
            accepted = try await withCheckedThrowingContinuation { continuation in
                let once = XPCReply<Bool>(continuation, timeout: 5)
                guard
                    let proxy = connection.remoteObjectProxyWithErrorHandler({ @Sendable error in
                        once.finish(.failure(error))
                    }) as? ApplicationLifetimeProtocol
                else {
                    once.finish(.failure(ServiceError("无法连接后台服务。")))
                    return
                }
                proxy.removeInstallation { once.finish(.success($0)) }
            }
        } catch {
            // A lost reply does not tell us whether Recovery sealed this attachment.
            // Release the client in both cases and let the same external proof decide.
            accepted = nil
        }
        guard accepted != false else { throw ServiceError("请先退出其他 LidKeep 实例。") }
        if channel.ready?.connection === connection { detachApplication() }
        try await ManagedServices().waitForRemoval()
    }

    func detachApplication() { channel.invalidate() }

    func setLoginEnabled(_ enabled: Bool) throws {
        if enabled {
            try InstallationObserver.requireUsableLocation()
            try SMAppService.mainApp.register()
        } else {
            try SMAppService.mainApp.unregister()
        }
    }

    func openApproval() { SMAppService.openSystemSettingsLoginItems() }

}
