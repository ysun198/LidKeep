import Darwin
import Foundation
import LidKeepCore
import Synchronization

/// Watches this process's installation, not the disk or other applications.
/// Rename/unlink notifications survive removal of the pathname; no polling is used.
public final class InstallationObserver: Sendable {
    private struct Entry: Sendable {
        let path: String
        let file: FileHandle
        let executable: Bool
        private var opened = stat()

        init(_ path: String, executable: Bool) throws {
            let fd = open(path, O_EVTONLY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { throw ServiceError("无法监测 LidKeep 的安装状态。") }
            self.path = path
            self.executable = executable
            file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            guard fstat(fd, &opened) == 0 else { throw ServiceError("无法确认 LidKeep 安装状态。") }
        }

        func matches() -> Bool {
            var info = stat()
            guard lstat(path, &info) == 0, info.st_dev == opened.st_dev, info.st_ino == opened.st_ino else {
                return false
            }
            let a = info.st_mtimespec
            let b = opened.st_mtimespec
            return !executable || (a.tv_sec == b.tv_sec && a.tv_nsec == b.tv_nsec)
        }
    }
    private let identities: [Entry]
    private let sources: [DispatchSourceFileSystemObject]
    private let valid = Atomic(true)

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
        try requireUsableLocation(bundleURL())
    }

    private static func requireUsableLocation(_ bundle: URL) throws {
        let parts = bundle.pathComponents
        guard !parts.contains(".Trash"), !parts.contains(".Trashes"), !parts.contains("AppTranslocation"),
            try bundle.resourceValues(forKeys: [.volumeIsReadOnlyKey]).volumeIsReadOnly != true
        else {
            throw ServiceError("请先把 LidKeep 移到“应用程序”，再打开。")
        }
    }

    public static func bundleURL() throws -> URL { try currentURLs().bundle }

    public convenience init(stateDirectory: URL? = nil, changed: @escaping @Sendable () -> Void) throws {
        let urls = try Self.currentURLs()
        try Self.requireUsableLocation(urls.bundle)
        try self.init(
            bundle: urls.bundle, executable: urls.executable, stateDirectory: stateDirectory, changed: changed)
    }

    /// Moving an ancestor does not rename its children. Open the entire path
    /// before creating any sources so a failed open only releases file handles.
    init(
        bundle: URL, executable: URL, stateDirectory: URL?, queue: DispatchQueue = .global(qos: .userInitiated),
        changed: @escaping @Sendable () -> Void
    ) throws {
        let roots = [bundle, executable, stateDirectory].compactMap { $0 }
        var paths = Set<String>()
        for var url in roots {
            while url.path != "/" && paths.insert(url.path).inserted { url.deleteLastPathComponent() }
        }
        let entries = try paths.map { try Entry($0, executable: $0 == executable.path) }
        identities = entries.filter { entry in roots.contains { $0.path == entry.path } }
        sources = entries.map { entry in
            var mask: DispatchSource.FileSystemEvent = [.delete, .rename, .revoke]
            if entry.executable { mask.formUnion([.write, .extend]) }
            let source = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: entry.file.fileDescriptor, eventMask: mask, queue: queue)
            source.setCancelHandler { try? entry.file.close() }
            return source
        }
        let invalidate: @Sendable () -> Void = { [weak self] in
            if self?.valid.exchange(false, ordering: .acquiringAndReleasing) == true { changed() }
        }
        for (entry, source) in zip(entries, sources) {
            // Detect changes between open and asynchronous kernel registration.
            source.setRegistrationHandler { if !entry.matches() { invalidate() } }
            source.setEventHandler(handler: invalidate)
            source.activate()
        }
    }

    package var isValid: Bool { valid.load(ordering: .acquiring) }
    public var matchesInstallation: Bool { identities.allSatisfy { $0.matches() } && isValid }

    deinit { for source in sources { source.cancel() } }
}
