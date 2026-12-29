import Darwin
import Foundation
import LidKeepCore
import Synchronization

/// Watches this process's installation, not the disk or other applications.
/// Rename/unlink notifications survive removal of the pathname; no polling is used.
public final class InstallationObserver: Sendable {
    private struct State {
        var sources: [DispatchSourceFileSystemObject] = []
        var identities: [(path: String, device: dev_t, inode: ino_t)] = []
        var isValid = true
    }
    private let state = Mutex(State())
    private let changed: @Sendable () -> Void

    private static func currentURLs() throws -> (bundle: URL, executable: URL) {
        guard let executable = SystemIdentity.executableURL(pid: getpid()) else {
            throw ServiceError("无法确认 LidKeep 的安装位置。")
        }
        let bundle = executable.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        guard bundle.pathExtension == "app", Bundle(url: bundle)?.bundleIdentifier == Configuration.appID else {
            throw ServiceError("请从完整的 LidKeep App 启动。")
        }
        return (bundle, executable)
    }

    public static func requireUsableLocation() throws {
        let urls = try currentURLs()
        let parts = urls.bundle.pathComponents
        guard !parts.contains(".Trash"), !parts.contains(".Trashes"), !parts.contains("AppTranslocation"),
            try urls.bundle.resourceValues(forKeys: [.volumeIsReadOnlyKey]).volumeIsReadOnly != true
        else {
            throw ServiceError("请先把 LidKeep 移到“应用程序”，再打开。")
        }
    }

    public static func bundleURL() throws -> URL { try currentURLs().bundle }

    public init(
        queue: DispatchQueue, stateDirectory: URL? = nil,
        changed: @escaping @Sendable () -> Void
    ) throws {
        let urls = try Self.currentURLs()
        try Self.requireUsableLocation()
        self.changed = changed
        do {
            var watched = [
                (urls.bundle, DispatchSource.FileSystemEvent([.delete, .rename, .revoke])),
                (urls.executable, DispatchSource.FileSystemEvent([.delete, .rename, .revoke, .write, .extend])),
            ]
            if let stateDirectory { watched.append((stateDirectory, [.delete, .rename, .revoke])) }
            for (url, mask) in watched {
                let fd = open(url.path, O_EVTONLY | O_NOFOLLOW | O_CLOEXEC)
                guard fd >= 0 else { throw ServiceError("无法监测 LidKeep 的安装状态。") }
                var info = stat()
                guard fstat(fd, &info) == 0 else {
                    close(fd)
                    throw ServiceError("无法确认 LidKeep 安装状态。")
                }
                state.withLock { $0.identities.append((url.path, info.st_dev, info.st_ino)) }
                let source = DispatchSource.makeFileSystemObjectSource(
                    fileDescriptor: fd, eventMask: mask, queue: queue)
                source.setEventHandler { [weak self] in self?.invalidate() }
                source.setCancelHandler { close(fd) }
                state.withLock { $0.sources.append(source) }
                source.resume()
            }
            check()
        } catch {
            state.withLock { for source in $0.sources { source.cancel() } }
            throw error
        }
    }

    /// A queued read may outlive the first removal notification.
    package var isValid: Bool { state.withLock { $0.isValid } }

    /// Also usable before a deferred command commits, without invoking the
    /// retirement callback recursively while the control lock is held.
    public var matchesInstallation: Bool {
        let identities = state.withLock { $0.isValid ? $0.identities : nil }
        guard let identities else { return false }
        return identities.allSatisfy { item in
            var info = stat()
            return lstat(item.path, &info) == 0 && info.st_dev == item.device && info.st_ino == item.inode
        }
    }

    /// Explicit actions and the existing sanity check also detect an ancestor move.
    public func check() {
        if !matchesInstallation { invalidate() }
    }

    /// Registration and commit still verify the installation synchronously.
    /// Periodic maintenance must not serialize health replies behind lstat.
    @ServiceActor private lazy var checks = ServiceReadLane("installation")

    @ServiceActor package func requestCheck() {
        _ = checks.submit({ [weak self] in self?.check() }, complete: { _ in })
    }

    private func invalidate() {
        let changedOnce = state.withLock { state in
            guard state.isValid else { return false }
            state.isValid = false
            for source in state.sources { source.cancel() }
            return true
        }
        if changedOnce { changed() }
    }

    deinit { state.withLock { for source in $0.sources { source.cancel() } } }
}
