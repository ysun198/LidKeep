// SPDX-FileCopyrightText: 2026 LidKeep contributors
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import LidKeepCore
import LidKeepSystem

/// Restoration finishes before any process or installation is retired.
struct DaemonRetirement: Sendable {
    let installerManaged = ManagedServices.usesInstaller

    func finish(
        _ reason: ApplicationLifetime.Retirement, installation: InstallationObserver, controller: RecoveryController,
        failed: @escaping @Sendable (String) -> Void
    ) {
        // launchd can deliver SIGTERM during our own bootout. Keep the service
        // actor available for shutdown, restoration and installation changes.
        DispatchQueue.global(qos: .utility).async {
            do {
                switch (installerManaged, reason) {
                case (true, .endWorkers):
                    try ManagedServices.stopEngine()
                    exit(0)
                case (true, .removeInstallation):
                    try ManagedServices.removeInstallation(matching: installation, restoringWith: controller)
                case (false, _):
                    try ManagedServices.unregisterEmbeddedJobs(restoringWith: controller)
                }
            } catch is CancellationError {
                // The old installation disappeared while this generation was retiring.
                exit(0)
            } catch { failed(error.localizedDescription) }
        }
    }
}
