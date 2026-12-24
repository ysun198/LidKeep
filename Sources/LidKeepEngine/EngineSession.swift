import Foundation
import LidKeepCore
import LidKeepSystem

final class EngineSession: NSObject, EngineProtocol, Sendable {
    private let id: String
    private let uid: UInt32
    @ServiceActor private var controller: EngineController { runtime.controller }
    private let runtime: EngineRuntime
    private let observeUpdates: @ServiceActor @Sendable () -> Void

    init(id: String, uid: UInt32, runtime: EngineRuntime, observe: @escaping @ServiceActor @Sendable () -> Void) {
        self.id = id
        self.uid = uid
        self.runtime = runtime
        self.observeUpdates = observe
    }

    @ServiceActor private var clientIsCurrent: Bool {
        runtime.isCurrentClient(id, uid: uid)
    }

    func observe() { ServiceActor.enqueue { if self.clientIsCurrent { self.observeUpdates() } } }

    private func perform(
        _ request: EngineRequest, reply: @escaping @Sendable (Data?, String?) -> Void
    ) {
        let command = request.command
        let received = ProcessInfo.processInfo.systemUptime
        ServiceActor.enqueue {
            if self.runtime.observe(request, session: self.id, uid: self.uid, received: received, reply: reply) {
                return
            }
            guard self.clientIsCurrent else {
                reply(nil, "当前用户会话已改变。")
                return
            }
            let isCurrent: @ServiceActor () -> Bool = {
                self.clientIsCurrent && self.runtime.sleepGate.admits(issuedAt: request.issuedAt)
            }
            let canRun: @ServiceActor () -> Bool = {
                isCurrent() && request.isOpen(at: ContinuousTime.now())
            }
            let run = {
                guard canRun() else {
                    reply(nil, "操作未完成，请稍后重试。")
                    return
                }
                if command != .heartbeat {
                    self.runtime.installation?.check()
                    self.runtime.power.refresh()
                }
                self.controller.execute(
                    request, sessionID: self.id, uid: self.uid, now: ProcessInfo.processInfo.systemUptime,
                    consoleUID: { SystemIdentity.consoleUID() }, isCurrent: isCurrent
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
            if command == .status {
                guard canRun() else {
                    reply(nil, "操作未完成，请稍后重试。")
                    return
                }
                self.runtime.prepareForStatus { ready in
                    if ready { run() } else { reply(nil, "保护服务尚未准备好，请稍后重试。") }
                }
            } else {
                run()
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
