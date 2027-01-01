import Foundation
import LidKeepCore
import LidKeepSystem

final class EngineSession: NSObject, EngineProtocol, Sendable {
    private let id: String
    private let uid: UInt32
    @ServiceActor private var controller: EngineController { runtime.controller }
    private let runtime: EngineRuntime
    private let observeUpdates: @ServiceActor @Sendable (Bool) -> Void

    init(id: String, uid: UInt32, runtime: EngineRuntime, observe: @escaping @ServiceActor @Sendable (Bool) -> Void) {
        self.id = id
        self.uid = uid
        self.runtime = runtime
        self.observeUpdates = observe
    }

    func observe(lockOnClose: Bool) {
        ServiceActor.enqueue { [self] in
            guard runtime.isAttached(id) else { return }
            observeUpdates(lockOnClose)
            if !lockOnClose { runtime.disableLock(for: id) }
        }
    }

    func diagnostics(withReply reply: @escaping @Sendable (Data?, String?) -> Void) {
        guard uid == SystemIdentity.consoleUID() else { return reply(nil, nil) }
        ServiceActor.enqueue { [self] in
            guard runtime.isAttached(id), let snapshot = runtime.diagnosticSnapshot() else { return reply(nil, nil) }
            reply(try? JSONEncoder().encode(snapshot), nil)
        }
    }

    private func perform(
        _ request: EngineRequest, reply: @escaping @Sendable (Data?, String?) -> Void
    ) {
        let command = request.command
        let received = ProcessInfo.processInfo.systemUptime
        ServiceActor.enqueue {
            if self.runtime.observe(request, session: self.id, uid: self.uid, received: received, reply: reply) {
                return
            }
            // This fence is checked repeatedly around asynchronous work.
            // The controller separately verifies the console and installation
            // on admission and at each privileged commit boundary.
            let isCurrent: @ServiceActor @Sendable () -> Bool = {
                self.runtime.isAttached(self.id) && self.runtime.sleepGate.admits(issuedAt: request.issuedAt)
            }
            self.runtime.prepare(request) { admission in
                guard let admission, isCurrent(), request.isOpen(at: ContinuousTime.now()) else {
                    reply(nil, "操作未完成，请稍后重试。")
                    return
                }
                self.controller.execute(
                    request, sessionID: self.id, uid: self.uid, now: ProcessInfo.processInfo.systemUptime,
                    observedEdit: admission.observation, consoleUID: { SystemIdentity.consoleUID() },
                    isCurrent: isCurrent
                ) { result in
                    if command == .pause && ManagedServices.usesInstaller {
                        // A paused recovery process must be able to observe App detachment.
                        // This fixed signal only resumes restoration; it cannot enable power.
                        try? ManagedServices.resumeRecovery()
                    }
                    do { reply(try self.runtime.response(to: result), nil) } catch {
                        reply(nil, error.localizedDescription)
                    }
                }
                if command.changesSession { self.runtime.reschedule() }
            }
        }
    }

    func request(_ data: Data, withReply reply: @escaping @Sendable (Data?, String?) -> Void) {
        guard data.count <= 16_384, let request = try? JSONDecoder().decode(EngineRequest.self, from: data) else {
            reply(nil, "运行命令无效。")
            return
        }
        perform(request, reply: reply)
    }
}
