// SPDX-FileCopyrightText: 2026 LidKeep contributors
// SPDX-License-Identifier: GPL-3.0-only

import Darwin
import Foundation
import LidKeepCore
import LidKeepSystem
import OSLog

@ServiceActor
private final class EngineHost {
    let runtime: EngineRuntime
    let listener: VerifiedListener
    let notifications: PowerChangeObserver
    var signals: [DispatchSourceSignal] = []
    private let logger = Logger(subsystem: Configuration.appID, category: "engine")

    init() throws {
        let store = try RootStore()
        let team = Configuration.signingTeamID
        runtime = try EngineRuntime(store: store, team: team)
        let runtime = runtime
        runtime.installation = try InstallationObserver(queue: ServiceActor.queue, stateDirectory: store.directory) {
            [weak runtime] in ServiceActor.enqueue { [weak runtime] in runtime?.retire() }
        }
        listener = try VerifiedListener(
            serviceName: Configuration.engineID,
            acceptedIdentifier: Configuration.appID, team: team,
            interface: NSXPCInterface(with: EngineProtocol.self),
            events: NSXPCInterface(with: EngineEventsProtocol.self),
            ended: { id in
                if runtime.controller.disconnect(sessionID: id) { runtime.changed() }
            },
            factory: { peer, observe in
                EngineSession(id: peer.sessionID, uid: peer.uid, runtime: runtime, observe: observe)
            })
        runtime.listener = listener
        notifications = try PowerChangeObserver(
            queue: ServiceActor.queue, sleepGate: runtime.sleepGate,
            action: { ServiceActor.assumeIsolated { runtime.synchronizePower() } },
            reset: { ServiceActor.assumeIsolated { runtime.resetForPowerTransition() } })
        runtime.power.refresh()
        listener.start()
        runtime.changed()
        for sig in [SIGTERM, SIGINT] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: ServiceActor.queue)
            source.setEventHandler { [logger] in
                ServiceActor.assumeIsolated {
                    do { try runtime.controller.retire() } catch {
                        logger.error(
                            "Exit recovery will retry independently: \(error.localizedDescription, privacy: .public)")
                    }
                    exit(0)
                }
            }
            source.resume()
            signals.append(source)
        }
        logger.notice("Engine ready; actor-isolated event monitoring and session watchdogs.")
    }
}

let logger = Logger(subsystem: Configuration.appID, category: "engine")
guard geteuid() == 0 else {
    fputs("LidKeepEngine must be started as an installed root service.\n", stderr)
    exit(1)
}
do {
    try SystemIdentity.requirePublisher(identifier: Configuration.engineID)
    let host = try ServiceActor.sync {
        SessionGuardian.runIfRequested()
        return try EngineHost()
    }
    withExtendedLifetime(host) { CFRunLoopRun() }
} catch {
    logger.error("Engine refused startup: \(error.localizedDescription, privacy: .public)")
    exit(1)
}
