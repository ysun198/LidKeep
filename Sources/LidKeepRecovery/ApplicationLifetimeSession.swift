import Foundation
import LidKeepCore
import LidKeepSystem

/// The listener has already authenticated the App's code signature and user.
final class ApplicationLifetimeSession: NSObject, ApplicationLifetimeProtocol, Sendable {
    private let id: String
    private let uid: UInt32
    private let runtime: RecoveryRuntime
    private let installation: InstallationObserver?
    @ServiceActor init(id: String, uid: UInt32, runtime: RecoveryRuntime) {
        installation = runtime.installation
        self.id = id
        self.uid = uid
        self.runtime = runtime
    }

    func attach(allowsControl: Bool, revision: UInt64, withReply reply: @escaping @Sendable (Bool) -> Void) {
        // This native XPC callback is independent of the proof queue.
        let console = installation?.matchesInstallation == true ? SystemIdentity.consoleUID() : nil
        ServiceActor.enqueue {
            // Invalidation can overtake a queued attach. A dead connection
            // must never leave behind an owner that can no longer disconnect.
            guard self.runtime.applicationListener?.isConnected(self.id) == true else {
                reply(false)
                return
            }
            reply(
                self.runtime.attachApplication(
                    self.id, uid: self.uid, console: console, allowsControl: allowsControl, revision: revision)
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
