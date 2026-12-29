// SPDX-License-Identifier: GPL-3.0-only

import Darwin
import Foundation
import LidKeepCore
import OSLog

/// launchd owns the process. Only a fully initialized service can receive
/// termination signals on its control queue.
@ServiceActor
package protocol ServiceHost: AnyObject, Sendable {
    nonisolated static var identifier: String { get }
    init() throws
    func shutDown() throws
}

extension ServiceHost {
    package nonisolated static func run() {
        let logger = Logger(subsystem: Configuration.appID, category: identifier)
        guard geteuid() == 0 else {
            logger.error("Service must be started by launchd as root.")
            exit(1)
        }
        do {
            try SystemIdentity.requirePublisher(identifier: identifier)
            let host = try ServiceActor.sync { try Self() }
            let signals = [SIGTERM, SIGINT].map { number in
                signal(number, SIG_IGN)
                let source = DispatchSource.makeSignalSource(signal: number, queue: ServiceActor.queue)
                source.setEventHandler {
                    ServiceActor.assumeIsolated {
                        do { try host.shutDown() } catch {
                            logger.error("Exit restoration: \(error.localizedDescription, privacy: .public)")
                        }
                        exit(0)
                    }
                }
                source.activate()
                return source
            }
            logger.notice("Service ready.")
            withExtendedLifetime((host, signals)) { CFRunLoopRun() }
        } catch {
            logger.error("Service refused startup: \(error.localizedDescription, privacy: .public)")
            exit(1)
        }
    }
}
