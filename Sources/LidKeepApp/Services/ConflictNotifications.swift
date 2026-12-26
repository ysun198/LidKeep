import Foundation
import LidKeepCore
import OSLog
import UserNotifications

private let logger = Logger(subsystem: Configuration.appID, category: "ConflictNotifications")

struct ConflictNotificationAccess {
    let authorization: UNAuthorizationStatus
    let alertsEnabled: Bool
}

@MainActor
protocol ConflictNotificationCenter {
    func deliveryAccess() async -> ConflictNotificationAccess
    func requestAlerts() async throws -> Bool
    func deliver(_ request: UNNotificationRequest) async throws
    func remove(_ identifier: String)
}

extension UNUserNotificationCenter: ConflictNotificationCenter {
    @MainActor func deliveryAccess() async -> ConflictNotificationAccess {
        let settings = await notificationSettings()
        return ConflictNotificationAccess(
            authorization: settings.authorizationStatus,
            alertsEnabled: settings.alertSetting == .enabled && settings.alertStyle != .none)
    }

    @MainActor func requestAlerts() async throws -> Bool { try await requestAuthorization(options: [.alert]) }

    @MainActor func deliver(_ request: UNNotificationRequest) async throws { try await add(request) }

    @MainActor func remove(_ identifier: String) {
        removePendingNotificationRequests(withIdentifiers: [identifier])
        removeDeliveredNotifications(withIdentifiers: [identifier])
    }
}

@MainActor
final class ConflictNotifications: NSObject, UNUserNotificationCenterDelegate {
    private static let startConflictIdentifier = "lidkeep.start-conflict"
    // UserNotifications requires a bundle identity, which a bare SwiftPM executable lacks.
    static let shared = Bundle.main.bundleIdentifier.map { _ in
        ConflictNotifications(center: UNUserNotificationCenter.current())
    }

    private let center: any ConflictNotificationCenter
    private var authorization: Task<Bool, Never>?
    private var delivery: (generation: String, task: Task<Void, Never>)?

    init(center: any ConflictNotificationCenter) { self.center = center }

    static func installDelegate() {
        if let shared { UNUserNotificationCenter.current().delegate = shared }
    }

    @discardableResult
    func sessionDidStart() -> Task<Void, Never> {
        center.remove(Self.startConflictIdentifier)
        return Task { await requestPermissionIfNeeded() }
    }

    /// An explicit start attempt needs an on-screen answer. A quiet delivery alone is insufficient.
    func presentStartConflict(_ conflict: SleepConflict) async -> Bool {
        let access = await center.deliveryAccess()
        guard !Task.isCancelled, access.authorization == .authorized, access.alertsEnabled else { return false }
        do {
            try await deliver(title: conflict.action, identifier: Self.startConflictIdentifier)
            return true
        } catch {
            logger.error("Could not deliver start conflict: \(error.localizedDescription)")
            return false
        }
    }

    func presentLidLockWarning(_ message: String) async {
        guard await canNotify() else { return }
        do {
            try await deliver(title: message, identifier: "lidkeep.lid-lock")
        } catch {
            logger.error("Could not deliver lid lock warning: \(error.localizedDescription)")
        }
    }

    @discardableResult
    func present(
        _ record: InterruptionRecord, when visible: @escaping @MainActor () -> Bool,
        didPresent: @escaping @MainActor () -> Void
    ) -> Task<Void, Never>? {
        guard visible(), delivery?.generation != record.generation else { return nil }
        delivery?.task.cancel()
        let task = Task {
            defer {
                if delivery?.generation == record.generation { delivery = nil }
            }
            guard await canNotify(), !Task.isCancelled, visible() else { return }
            do {
                try await deliver(
                    title: InterruptionRecord.title, identifier: "lidkeep.interruption.\(record.generation)")
                didPresent()
            } catch {
                logger.error("Could not deliver session interruption: \(error.localizedDescription)")
            }
        }
        delivery = (record.generation, task)
        return task
    }

    private func deliver(title: String, identifier: String) async throws {
        let content = UNMutableNotificationContent()
        content.title = title
        try await center.deliver(UNNotificationRequest(identifier: identifier, content: content, trigger: nil))
    }

    private func canNotify() async -> Bool {
        if let authorization { return await authorization.value }
        let status = await center.deliveryAccess().authorization
        return status == .authorized || status == .provisional
    }

    private func requestPermissionIfNeeded() async {
        if let authorization {
            _ = await authorization.value
            return
        }
        let task = Task {
            switch await center.deliveryAccess().authorization {
            case .authorized, .provisional: return true
            case .notDetermined:
                do {
                    return try await center.requestAlerts()
                } catch {
                    logger.error("Could not request notification permission: \(error.localizedDescription)")
                    return false
                }
            default: return false
            }
        }
        authorization = task
        defer { authorization = nil }
        _ = await task.value
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .list]
    }
}
