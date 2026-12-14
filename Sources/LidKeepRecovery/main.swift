// SPDX-FileCopyrightText: 2026 LidKeep contributors
// SPDX-License-Identifier: GPL-3.0-only

import Darwin
import Foundation
import LidKeepCore
import LidKeepSystem
import OSLog

@ServiceActor
private final class RecoveryHost {
    let runtime: RecoveryRuntime
    let listener: VerifiedListener
    let applicationListener: VerifiedListener
    let notifications: PowerChangeObserver?
    var signals: [DispatchSourceSignal] = []
    private let logger = Logger(subsystem: Configuration.appID, category: "recovery")

    init() throws {
        let team = Configuration.signingTeamID
        let store = try RootStore()
        runtime = RecoveryRuntime(store: store, bootID: try SystemIdentity.bootID(), team: team)
        let runtime = runtime
        runtime.start()
        runtime.installation = try InstallationObserver(queue: ServiceActor.queue, stateDirectory: store.directory) {
            [weak runtime] in
            ServiceActor.enqueue { [weak runtime] in
                runtime?.installationChanged()
            }
        }
        do {
            notifications = try PowerChangeObserver(
                queue: ServiceActor.queue, sleepGate: runtime.sleepGate,
                action: { ServiceActor.assumeIsolated { runtime.synchronize() } },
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
            consoleOnly: false, requiredUID: 0
        ) { peer, _ in RecoveryHealthSession(enginePID: peer.pid, runtime: runtime) }
        applicationListener = try VerifiedListener(
            serviceName: Configuration.recoveryID + ".application",
            acceptedIdentifier: Configuration.appID, team: team,
            interface: NSXPCInterface(with: ApplicationLifetimeProtocol.self),
            ended: { runtime.applicationDisconnected($0) },
            factory: { peer, _ in ApplicationLifetimeSession(id: peer.sessionID, uid: peer.uid, runtime: runtime) })
        runtime.applicationListener = applicationListener
        listener.start()
        applicationListener.start()
        for sig in [SIGTERM, SIGINT] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: ServiceActor.queue)
            source.setEventHandler {
                ServiceActor.assumeIsolated {
                    runtime.shutDown()
                    exit(0)
                }
            }
            source.resume()
            signals.append(source)
        }
        logger.notice("Independent recovery ready; actor isolation and no idle polling.")
    }
}

let logger = Logger(subsystem: Configuration.appID, category: "recovery")
guard geteuid() == 0 else {
    fputs("LidKeepRecovery must be started as an installed root service.\n", stderr)
    exit(1)
}
do {
    try SystemIdentity.requirePublisher(identifier: Configuration.recoveryID)
    let host = try ServiceActor.sync { try RecoveryHost() }
    withExtendedLifetime(host) { CFRunLoopRun() }
} catch {
    logger.error("Recovery refused startup: \(error.localizedDescription, privacy: .public)")
    exit(1)
}
