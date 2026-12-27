import AppKit
import Foundation
import LidKeepCore
import LidKeepSystem

private struct StatusReport: Encodable {
    let snapshot: EngineSnapshot
    let conflict: SleepConflict?

    enum CodingKeys: String, CodingKey { case canStartWithCurrentApplications, conflictingApplication, controlConflict }

    func encode(to encoder: Encoder) throws {
        try snapshot.report.encode(to: encoder)
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(conflict == nil, forKey: .canStartWithCurrentApplications)
        // An active session's own global flag is expected. The remaining evidence also applies while active.
        let reason = SleepConflict.assess(
            desktop: conflict, ownsSleepSetting: snapshot.ownsSleepSetting, sleepDisabled: snapshot.power.sleepDisabled)
        try values.encodeIfPresent(reason?.action, forKey: .controlConflict)
        if let names = conflict?.names, !names.isEmpty {
            try values.encode(names.joined(separator: "、"), forKey: .conflictingApplication)
        }
    }
}

/// The signed App's narrow maintenance entry lets Run safely unregister an old build.
/// It exposes no command execution, configuration, paths or PIDs to the privileged helper.
public enum LidKeepApplication {
    @MainActor public static func run() {
        do {
            try SystemIdentity.requirePublisher(identifier: Configuration.appID)
        } catch {
            fputs("\(error.localizedDescription)\n", stderr)
            exit(1)
        }
        let arguments = Array(CommandLine.arguments.dropFirst())
        guard arguments.count <= 1 else { usage() }
        switch arguments.first {
        case "--status", "--stop-services", "--uninstall-services",
            "--verify-installation":
            runMaintenanceCommand(arguments[0])
        case nil: runApplication(inBackground: false)
        case "--background": runApplication(inBackground: true)
        default: usage()
        }
    }

    @MainActor private static func runApplication(inBackground: Bool) {
        let app = NSApplication.shared
        let delegate = AppDelegate(inBackground: inBackground)
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }

    private static func usage() -> Never {
        fputs(
            "Usage: LidKeep [--background|--status|--stop-services|--uninstall-services|--verify-installation]\n",
            stderr)
        exit(2)
    }

    // Allow the 20 s registration window and a final status round trip.
    // An unresponsive service must not get a new full timeout for each poll.
    @MainActor static func verifyInstallation(
        client: EngineServing, power: ApplicationPowerSource,
        now: () -> TimeInterval = ContinuousTime.now,
        sleep: (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) },
        guiRunning: () -> Bool
    ) async throws {
        let deadline = now() + 30
        while now() < deadline {
            try Task.checkCancellation()
            if guiRunning() {
                let issued = now()
                guard issued < deadline else { break }
                let request = try EngineRequest(
                    .status, target: .current, issuedAt: issued,
                    within: min(Configuration.engineRequestTimeout, deadline - issued))
                if let snapshot = try? await client.send(request), snapshot.recoveryHealthy,
                    snapshot.isIdle, snapshot.lastError == nil,
                    (try? ServiceRemovalConfirmation.requireRestored(power, acknowledgement: snapshot)) != nil,
                    now() < deadline
                {
                    return
                }
            }
            let remaining = deadline - now()
            guard remaining > 0 else { break }
            try await sleep(min(0.25, remaining))
        }
        throw ServiceError("LidKeep 尚未准备就绪，请重新打开或重试安装。")
    }

    @MainActor private static func runMaintenanceCommand(_ argument: String) {
        Task { @MainActor in
            do {
                let registration = ServiceRegistration()
                let services = registration.state()
                let client = EngineClient()
                if argument == "--verify-installation" {
                    guard services.installed else {
                        throw ServiceError("后台服务安装不完整，请重新安装 LidKeep。")
                    }
                    try await verifyInstallation(client: client, power: SystemPower()) {
                        NSRunningApplication.runningApplications(withBundleIdentifier: Configuration.appID).contains {
                            $0.processIdentifier != ProcessInfo.processInfo.processIdentifier
                                && $0.bundleURL == Bundle.main.bundleURL && $0.isFinishedLaunching && !$0.isTerminated
                        }
                    }
                    print("LidKeep is ready.")
                } else if argument == "--status" {
                    if services.installed {
                        let status = try await client.send(.status)
                        let encoder = JSONEncoder()
                        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                        let report = StatusReport(snapshot: status, conflict: DesktopCompatibility.conflict())
                        print(String(decoding: try encoder.encode(report), as: UTF8.self))
                    } else {
                        print(
                            "Services registered: \(services.hasServices), approval pending: \(services.needsApproval)")
                    }
                } else {
                    let uninstall = argument == "--uninstall-services"
                    let installation = uninstall ? try InstallationObserver(queue: .main, changed: {}) : nil
                    let route: ManagedServices.MaintenanceRoute
                    if ManagedServices.usesInstaller {
                        route = try await registration.prepareForMaintenance(uninstall ? .uninstall : .stop)
                    } else {
                        route = services.installed ? .engine : .local
                    }
                    let acknowledgement = route == .engine ? try await client.send(.shutdown) : nil
                    try ServiceRemovalConfirmation.requireRestored(SystemPower(), acknowledgement: acknowledgement)
                    if let installation {
                        guard installation.matchesInstallation else { throw CancellationError() }
                    }
                    if uninstall && route != .local {
                        try await registration.removeInstallation()
                    } else {
                        try await registration.unregister()
                    }
                    print("LidKeep background services stopped; sleep is restored.")
                }
                client.invalidate()
                fflush(stdout)
                exit(0)
            } catch {
                fputs("\(error.localizedDescription)\n", stderr)
                exit(1)
            }
        }
        dispatchMain()
    }
}
