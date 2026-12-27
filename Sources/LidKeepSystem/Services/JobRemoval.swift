import Darwin
import Foundation
import LidKeepCore
import ServiceManagement

extension ManagedServices {
    /// Only the sealed Recovery client may request removal of the installer-owned files.
    package static func removeInstallation(
        matching installation: InstallationObserver, restoringWith controller: RecoveryController
    ) throws {
        guard geteuid() == 0 else { throw ServiceError("只有安装的后台服务可以清理服务注册。") }
        try JobRemoval().removeInstallation(
            whileCurrent: { installation.matchesInstallation },
            confirmRestored: { try ServiceActor.sync { try controller.retire() } })
    }

    package static func unregisterEmbeddedJobs(restoringWith controller: RecoveryController) throws {
        let confirm = { try ServiceActor.sync { try controller.retire() } }
        try JobRemoval().unregisterEmbedded(confirmRestored: confirm) { job in
            let service = SMAppService.daemon(plistName: "\(job.identifier).plist")
            guard service.status != .notRegistered && service.status != .notFound else { return false }
            do {
                try service.unregister()
                return true
            } catch {
                // A moved development bundle can lose its registration before its job exits.
                return false
            }
        }
    }

    struct JobRemoval {
        var query: (Job) throws -> Int32 = { try launchctlStatus(["print", $0.target]) }
        var bootOut: (Job) throws -> Int32 = { try launchctlStatus(["bootout", $0.target]) }
        var now: () -> ContinuousClock.Instant = { .now }
        var pause: () -> Void = { Thread.sleep(forTimeInterval: 0.2) }
        var definition: (Job) -> Definition = { $0.definition }
        var remove: (Job) throws -> Void = { job in
            guard unlink(job.url.path) == 0 || errno == ENOENT else {
                throw ServiceError("未能移除后台服务文件。")
            }
        }

        // Definitions identify the files. A registration can start an idle worker,
        // and a process can outlive its registration. Observe each separately.
        func route(for action: Maintenance, running: ([Job]) -> Bool? = ManagedServices.running) throws
            -> MaintenanceRoute
        {
            let engine = definition(.engine)
            let recovery = definition(.recovery)
            guard engine != .unexpected && recovery != .unexpected else {
                throw ServiceError("后台服务定义已改变，请重新安装 LidKeep。")
            }
            let writer = try registered(.engine)
            let protector = try registered(.recovery)
            let files = installation(engine: engine, recovery: recovery)
            let busy = ServiceError("后台服务正在恢复系统休眠，请稍后重试。")

            if writer && protector && files == .installed {
                if action == .uninstall { return .engine }
                guard let active = running(Job.allCases) else { throw busy }
                return active ? .engine : .local
            }
            // A retry may find only Recovery after bootstrap or during removal.
            // Never wake a missing writer, or mistake a surviving writer for idle.
            if !writer && protector && (recovery == .owned || files == .absent) {
                guard running([.engine]) == false else { throw busy }
                return action == .uninstall ? .recovery : .local
            }
            guard running(Job.allCases) == false else { throw busy }
            if action == .uninstall && (files != .absent || writer || protector) {
                throw ServiceError("后台服务安装不完整，请重新安装 LidKeep。")
            }
            return .local
        }

        private func registered(_ job: Job) throws -> Bool {
            // A stalled read can be repeated once. Never replay a command that changes launchd.
            let status: Int32
            do {
                status = try query(job)
            } catch is LaunchctlTimeout {
                status = try query(job)
            }
            switch status {
            case 0: return true
            case 113: return false
            default: throw ServiceError("无法确认后台服务状态。")
            }
        }

        // launchctl may acknowledge the request before the worker exits, or
        // another remover may win. Only an observation of absence is proof.
        private func awaitEngineExit() throws {
            let deadline = now() + .seconds(ManagedServices.exitTimeout)
            while try registered(.engine) {
                guard now() < deadline else { throw ServiceError("后台服务尚未退出。") }
                pause()
            }
        }

        // This is Recovery. Waiting for ourselves would block shutdown.
        private func retireSelf() throws {
            if try bootOut(.recovery) != 0, try registered(.recovery) {
                throw ServiceError("后台服务尚未退出。")
            }
        }

        func unregisterEmbedded(confirmRestored: () throws -> Void, _ unregister: (Job) -> Bool) throws {
            if !unregister(.engine) { _ = try bootOut(.engine) }
            try awaitEngineExit()
            try confirmRestored()
            if !unregister(.recovery) { try retireSelf() }
        }

        func removeInstallation(whileCurrent current: () -> Bool, confirmRestored: () throws -> Void) throws {
            func requireCurrent() throws {
                guard current() else { throw CancellationError() }
            }
            func requireEngineGone() throws {
                guard try !registered(.engine) else { throw ServiceError("后台服务已重新载入。") }
            }
            func verifyPair() throws {
                try requireCurrent()
                guard !Job.allCases.contains(where: { definition($0) == .unexpected }) else {
                    throw ServiceError("后台服务定义已改变，未删除不属于当前安装的文件。")
                }
            }

            try verifyPair()
            guard try registered(.recovery) else { throw CancellationError() }
            if try registered(.engine) {
                try requireCurrent()
                _ = try bootOut(.engine)
                try awaitEngineExit()
            }

            // Keep the observer alive across the wait and retries. A new bundle
            // can carry byte-identical job files without inheriting this consent.
            try requireCurrent()
            // With the writer gone, the same controller must settle any late journal.
            try confirmRestored()
            try requireEngineGone()
            try verifyPair()
            for job in Job.allCases {
                try requireCurrent()
                switch definition(job) {
                case .absent: continue
                case .owned: try remove(job)
                case .unexpected: throw ServiceError("后台服务定义已改变。")
                }
            }
            try requireEngineGone()
            try requireCurrent()
            try retireSelf()
        }
    }
}
