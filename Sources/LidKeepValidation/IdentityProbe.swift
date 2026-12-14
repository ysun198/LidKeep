// SPDX-FileCopyrightText: 2026 LidKeep contributors
// SPDX-License-Identifier: GPL-3.0-only

import Darwin
import Foundation
import LidKeepCore
import LidKeepSystem
import Synchronization

// Exercises the production listener's OS signature gate in a disposable user launch agent.
// This executable is never included in the shipped App.
@objc protocol ValidationProtocol {
    func ping(withReply reply: @escaping @Sendable (String) -> Void)
}

final class PingSession: NSObject, ValidationProtocol {
    func ping(withReply reply: @escaping @Sendable (String) -> Void) { reply("authenticated") }
}

enum IdentityProbe {
    static func run(_ arguments: [String]) {
        guard arguments.count == 4, ["--server", "--accepted", "--denied", "--health-denied"].contains(arguments[0])
        else {
            fputs(
                "Usage: LidKeepValidation --server|--accepted|--denied|--health-denied SERVICE TEAM PEER_ID\n", stderr)
            exit(2)
        }
        do {
            let service = arguments[1]
            let team = arguments[2]
            let peer = arguments[3]
            if arguments[0] == "--server" {
                let listener = try ServiceActor.sync {
                    let listener = try VerifiedListener(
                        serviceName: service, acceptedIdentifier: peer, team: team,
                        interface: NSXPCInterface(with: ValidationProtocol.self),
                        consoleOnly: false
                    ) { _, _ in PingSession() }
                    listener.start()
                    return listener
                }
                withExtendedLifetime(listener) { dispatchMain() }
            } else {
                let expectedAccepted = arguments[0] == "--accepted"
                let healthProbe = arguments[0] == "--health-denied"
                let connection = NSXPCConnection(machServiceName: service, options: healthProbe ? .privileged : [])
                if healthProbe {
                    connection.remoteObjectInterface = NSXPCInterface(with: RecoveryHealthProtocol.self)
                } else {
                    connection.remoteObjectInterface = NSXPCInterface(with: ValidationProtocol.self)
                }
                connection.setCodeSigningRequirement(try SystemIdentity.requirement(identifier: peer, team: team))
                let finished = Mutex(false)
                let finish: @Sendable (Bool, String) -> Void = { accepted, detail in
                    let first = finished.withLock { value in
                        guard !value else { return false }
                        value = true
                        return true
                    }
                    if first {
                        print("\(accepted == expectedAccepted ? "PASS" : "FAIL"): \(detail)")
                        fflush(stdout)
                        exit(accepted == expectedAccepted ? 0 : 1)
                    }
                }
                connection.invalidationHandler = { @Sendable in finish(false, "connection rejected") }
                connection.activate()
                let proxy = connection.remoteObjectProxyWithErrorHandler({ @Sendable _ in
                    finish(false, "identity/UID gate rejected the client")
                })
                if healthProbe {
                    guard let health = proxy as? RecoveryHealthProtocol else {
                        throw ServiceError("Cannot create health proxy")
                    }
                    health.probe(
                        lease: nil, requestedAt: ContinuousTime.now(),
                        revokedGeneration: nil, revokedReason: nil
                    ) { _, _, _, _, _ in finish(true, "health probe unexpectedly accepted a user process") }
                } else {
                    guard let ping = proxy as? ValidationProtocol else {
                        throw ServiceError("Cannot create validation proxy")
                    }
                    ping.ping { value in finish(value == "authenticated", "authenticated ping reply") }
                }
                DispatchQueue.global().asyncAfter(deadline: .now() + 8) {
                    fputs("FAIL: no reply or explicit rejection before timeout\n", stderr)
                    exit(1)
                }
                withExtendedLifetime(connection) { dispatchMain() }
            }
        } catch {
            fputs("\(error.localizedDescription)\n", stderr)
            exit(1)
        }

    }
}
