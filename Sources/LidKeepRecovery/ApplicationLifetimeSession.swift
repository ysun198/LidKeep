// SPDX-FileCopyrightText: 2026 LidKeep contributors
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import LidKeepCore
import LidKeepSystem

/// The listener has already authenticated the App's code signature and user.
final class ApplicationLifetimeSession: NSObject, ApplicationLifetimeProtocol, Sendable {
    private let id: String
    private let uid: UInt32
    private let runtime: RecoveryRuntime
    init(id: String, uid: UInt32, runtime: RecoveryRuntime) {
        self.id = id
        self.uid = uid
        self.runtime = runtime
    }

    func attach(allowsControl: Bool, revision: UInt64, withReply reply: @escaping @Sendable (Bool) -> Void) {
        ServiceActor.enqueue {
            // Invalidation can overtake a queued attach. A dead connection
            // must never leave behind an owner that can no longer disconnect.
            guard self.runtime.applicationListener?.isConnected(self.id) == true else {
                reply(false)
                return
            }
            reply(
                self.runtime.attachApplication(self.id, uid: self.uid, allowsControl: allowsControl, revision: revision)
            )
        }
    }

    func removeInstallation(withReply reply: @escaping @Sendable (Bool) -> Void) {
        ServiceActor.enqueue {
            reply(
                self.runtime.applicationListener?.isConnected(self.id) == true
                    && self.runtime.requestRemoval(from: self.id))
        }
    }
}
