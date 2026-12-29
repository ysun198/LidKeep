// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import LidKeepCore
import LidKeepSystem

@ServiceActor
package final class EngineHost: ServiceHost {
    package nonisolated static let identifier = Configuration.engineID

    let runtime: EngineRuntime
    let listener: VerifiedListener
    let notifications: PowerChangeObserver
    private let pressure: DispatchSourceMemoryPressure

    package init() throws {
        SessionGuardian.runIfRequested()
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
            queue: ServiceActor.queue, sleepGate: runtime.sleepGate, signals: runtime.power.signals,
            action: { change in ServiceActor.assumeIsolated { runtime.synchronizePower(change) } },
            reset: { ServiceActor.assumeIsolated { runtime.resetForPowerTransition() } })
        // All fallible setup precedes native event delivery. A failed start
        // must never release an inactive dispatch source.
        pressure = DispatchSource.makeMemoryPressureSource(
            eventMask: [.normal, .warning, .critical], queue: ServiceActor.queue)
        pressure.setEventHandler { [weak self] in
            ServiceActor.assumeIsolated {
                guard let self else { return }
                self.runtime.memoryPressureChanged(self.pressure.data)
            }
        }
        pressure.activate()
        runtime.power.refresh()
        listener.start()
        runtime.changed()
    }

    package func shutDown() throws { try runtime.controller.retire() }

    deinit { pressure.cancel() }
}
