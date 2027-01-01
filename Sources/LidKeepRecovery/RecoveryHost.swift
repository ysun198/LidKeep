// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import LidKeepCore
import LidKeepSystem
import OSLog

@ServiceActor
package final class RecoveryHost: ServiceHost {
    package nonisolated static let identifier = Configuration.recoveryID

    let runtime: RecoveryRuntime
    let listener: VerifiedListener
    let applicationListener: VerifiedListener
    let notifications: PowerChangeObserver?
    private let logger = Logger(subsystem: Configuration.appID, category: "recovery")

    package init() throws {
        let team = Configuration.signingTeamID
        let store = try RootStore()
        runtime = RecoveryRuntime(store: store, bootID: try SystemIdentity.bootID(), team: team)
        let runtime = runtime
        runtime.start()
        runtime.installation = try InstallationObserver(stateDirectory: store.directory) {
            [weak runtime] in
            ServiceActor.enqueue { [weak runtime] in
                runtime?.installationChanged()
            }
        }
        do {
            notifications = try PowerChangeObserver(
                queue: ServiceActor.queue, sleepGate: runtime.sleepGate, signals: runtime.power.signals,
                action: { change in ServiceActor.assumeIsolated { runtime.observePower(change) } },
                reset: { ServiceActor.assumeIsolated { runtime.resetForPowerTransition() } })
            runtime.refreshPower()
            runtime.observesPower = true
        } catch {
            notifications = nil
            logger.error(
                "Monitoring unavailable; only restoration remains enabled: \(error.localizedDescription, privacy: .public)"
            )
        }
        listener = try VerifiedListener(
            serviceName: Configuration.recoveryID,
            acceptedIdentifier: Configuration.engineID, team: team,
            interface: NSXPCInterface(with: RecoveryHealthProtocol.self),
            events: NSXPCInterface(with: RecoveryEventsProtocol.self),
            consoleOnly: false, requiredUID: 0, ended: { runtime.engineDisconnected($0) },
            factory: { peer, _ in RecoveryHealthSession(session: peer.sessionID, enginePID: peer.pid, runtime: runtime)
            })
        runtime.engineListener = listener
        applicationListener = try VerifiedListener(
            serviceName: Configuration.recoveryID + ".application",
            acceptedIdentifier: Configuration.appID, team: team,
            interface: NSXPCInterface(with: ApplicationLifetimeProtocol.self),
            ended: { runtime.applicationDisconnected($0) },
            factory: { peer, _ in ApplicationLifetimeSession(id: peer.sessionID, uid: peer.uid, runtime: runtime) })
        runtime.applicationListener = applicationListener
        listener.start()
        applicationListener.start()
    }

    package func shutDown() throws { runtime.shutDown() }
}
