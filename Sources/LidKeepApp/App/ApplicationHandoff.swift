// SPDX-License-Identifier: GPL-3.0-only
import AppKit

#if SWIFT_PACKAGE
    import LidKeepSystem
#endif

/// Only the installer and local build tools use this entry. Finder, login
/// and Sparkle launches retain their original Apple events.
@MainActor
enum ApplicationHandoff {
    private static var instances: [NSRunningApplication] {
        guard let id = Bundle.main.bundleIdentifier else { return [] }
        return NSRunningApplication.runningApplications(withBundleIdentifier: id)
            .filter { $0.processIdentifier != getpid() && !$0.isTerminated }
    }

    static func ownsLaunch(_ app: NSRunningApplication) -> Bool {
        app.isFinishedLaunching && !app.isTerminated
            && app.bundleURL?.resolvingSymlinksInPath() == Bundle.main.bundleURL.resolvingSymlinksInPath()
            && instances == [app]
    }

    /// PID retirement and Launch Services retirement are separate events.
    /// Wait for the latter before making exactly one launch request. Keep
    /// pumping the main run loop so AppKit can deliver registration changes.
    static func run(
        background: Bool, timeout: TimeInterval = 30,
        verify: @escaping @MainActor (NSRunningApplication, TimeInterval) async throws -> Void = { _, _ in }
    ) -> Never {
        let deadline = ContinuousTime.now() + timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout) {
            fputs("LidKeep 启动超时。\n", stderr)
            exit(1)
        }
        Task { @MainActor in
            do {
                while !instances.isEmpty { try await Task.sleep(for: .milliseconds(25)) }
                let configuration = NSWorkspace.OpenConfiguration()
                configuration.allowsRunningApplicationSubstitution = false
                configuration.activates = !background
                if background { configuration.arguments = ["--background"] }
                guard ContinuousTime.now() < deadline else { throw CancellationError() }
                let app = try await NSWorkspace.shared.openApplication(
                    at: Bundle.main.bundleURL, configuration: configuration)
                while !app.isFinishedLaunching && !app.isTerminated { try await Task.sleep(for: .milliseconds(25)) }
                guard ownsLaunch(app) else { throw CocoaError(.executableLoad) }
                try await verify(app, deadline)
                guard ownsLaunch(app), ContinuousTime.now() < deadline else { throw CocoaError(.executableLoad) }
                print(app.processIdentifier)
                exit(0)
            } catch {
                fputs("\(error.localizedDescription)\n", stderr)
                exit(1)
            }
        }
        RunLoop.main.run()
        exit(1)
    }
}
