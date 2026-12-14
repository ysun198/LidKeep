// SPDX-FileCopyrightText: 2026 LidKeep contributors
// SPDX-License-Identifier: GPL-3.0-only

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
        case nil: runApplication()
        default: usage()
        }
    }

    @MainActor private static func runApplication() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }

    private static func usage() -> Never {
        fputs(
            "Usage: LidKeep [--status|--stop-services|--uninstall-services|--verify-installation]\n",
            stderr)
        exit(2)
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
                    var ready = false
                    for _ in 0..<60 {
                        let gui = NSRunningApplication.runningApplications(withBundleIdentifier: Configuration.appID)
                            .contains {
                                $0.processIdentifier != ProcessInfo.processInfo.processIdentifier
                                    && $0.bundleURL == Bundle.main.bundleURL && !$0.isTerminated
                            }
                        if gui, let snapshot = try? await client.send(.status), snapshot.recoveryHealthy,
                            snapshot.isIdle,
                            snapshot.lastError == nil,
                            (try? ServiceRemovalConfirmation.requireRestored(SystemPower(), acknowledgement: snapshot))
                                != nil
                        {
                            ready = true
                            break
                        }
                        try await Task.sleep(for: .milliseconds(250))
                    }
                    guard ready else { throw ServiceError("LidKeep 尚未准备就绪，请重新打开或重试安装。") }
                    print("LidKeep is ready in the menu bar.")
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
