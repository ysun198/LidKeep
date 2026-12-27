import CryptoKit
import Darwin
import Foundation
import LidKeepCore

/// The package owns these two launchd definitions; the App only connects to them.
public struct ManagedServices: Sendable {
    public static let infoKey = "LidKeepInstallerManagedServices"
    public static var usesInstaller: Bool {
        guard let url = try? InstallationObserver.bundleURL(), let bundle = Bundle(url: url) else { return false }
        return bundle.object(forInfoDictionaryKey: infoKey) as? Bool == true
    }

    enum Job: String, CaseIterable {
        case engine, recovery

        var identifier: String { Configuration.appID + "." + rawValue }
        var target: String { "system/" + identifier }

        var url: URL {
            URL(fileURLWithPath: "/Library/LaunchDaemons/\(identifier).plist")
        }

        // Recovery must still recognize our files after Finder removes the App.
        // Keep the exact PKG payload in the signed executable, independent of the bundle on disk.
        var payload: Data {
            switch self {
            case .engine: Data(PackageResources.com_ysun_lidkeep_engine_plist)
            case .recovery: Data(PackageResources.com_ysun_lidkeep_recovery_plist)
            }
        }

        var definition: Definition { inspect(url, owner: 0) }

        func inspect(_ file: URL, owner: uid_t) -> Definition {
            let fd = open(file.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
            guard fd >= 0 else { return errno == ENOENT ? .absent : .unexpected }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            var info = stat()
            let expected = payload
            guard fstat(fd, &info) == 0, info.st_uid == owner,
                info.st_mode & S_IFMT == S_IFREG, info.st_mode & 0o022 == 0,
                info.st_size == expected.count,
                let data = try? handle.read(upToCount: expected.count + 1), data == expected
            else { return .unexpected }
            return .owned
        }
    }

    enum Definition: Equatable { case absent, owned, unexpected }
    public enum Installation { case absent, incomplete, installed }

    public init() {}

    static func installation(engine: Definition, recovery: Definition) -> Installation {
        switch (engine, recovery) {
        case (.owned, .owned): .installed
        case (.absent, .absent): .absent
        default: .incomplete
        }
    }

    public var installation: Installation {
        Self.installation(engine: Job.engine.definition, recovery: Job.recovery.definition)
    }

    /// Only a release with the same two root job definitions can replace the App alone.
    public var archiveUpdateChannel: String? {
        guard Self.usesInstaller, (try? InstallationObserver.bundleURL())?.path == Configuration.installedAppPath,
            installation == .installed
        else { return nil }
        return Self.packageChannel
    }

    static let packageChannel: String = {
        let pair = Data(SHA256.hash(data: Job.engine.payload)) + Data(SHA256.hash(data: Job.recovery.payload))
        return "managed-" + SHA256.hash(data: pair).map { String(format: "%02x", $0) }.joined()
    }()

    static func running(_ jobs: [Job]) -> Bool? {
        let directory = URL(fileURLWithPath: Configuration.installedAppPath).appendingPathComponent("Contents/MacOS")
        return SystemIdentity.containsProcess(
            at: Set(
                jobs.map {
                    directory.appendingPathComponent($0 == .engine ? "LidKeepEngine" : "LidKeepRecovery").path
                }))
    }

    package enum Maintenance: Sendable { case stop, uninstall }
    package enum MaintenanceRoute: Sendable { case local, recovery, engine }

    @concurrent package func route(for action: Maintenance) async throws -> MaintenanceRoute {
        try JobRemoval().route(for: action)
    }

    // The App is the outside observer. Recovery cannot wait for its own exit.
    @concurrent public func waitForRemoval() async throws {
        let deadline = ContinuousClock.now + .seconds(2 * Self.exitTimeout + 2)
        repeat {
            if (try? JobRemoval().route(for: .uninstall)) == .local { return }
            try await Task.sleep(for: .milliseconds(200))
        } while ContinuousClock.now < deadline
        throw ServiceError("后台服务尚未完成卸载，请稍后重试。")
    }

    // Both signed jobs have ExitTimeOut = 20. Do not wait indefinitely on --wait.
    static let exitTimeout = 20

    package static func resumeRecovery() throws {
        try launchctlStatus(["kill", "SIGCONT", Job.recovery.target])
    }

    package static func stopEngine() throws {
        try launchctlStatus(["kill", "SIGTERM", Job.engine.target])
    }

    struct LaunchctlTimeout: LocalizedError {
        var errorDescription: String? { "后台服务操作超时。" }
    }

    @discardableResult static func launchctlStatus(_ arguments: [String]) throws -> Int32 {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        task.arguments = arguments
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        try task.run()
        let deadline = ContinuousClock.now + .seconds(2)
        while task.isRunning && ContinuousClock.now < deadline { Thread.sleep(forTimeInterval: 0.01) }
        if task.isRunning {
            task.terminate()
            throw LaunchctlTimeout()
        }
        guard task.terminationReason == .exit else { throw ServiceError("无法确认后台服务状态。") }
        return task.terminationStatus
    }
}
