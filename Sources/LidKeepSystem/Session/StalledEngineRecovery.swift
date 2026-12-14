// SPDX-FileCopyrightText: 2026 LidKeep contributors
// SPDX-License-Identifier: GPL-3.0-only

import Darwin
import Foundation
import LidKeepCore

/// Terminate only the fixed-path, same-Team Engine instance authorized by the caller.
enum StalledEngineRecovery {
    /// Stop only the signed process that could still write the owned global flag.
    static func stopWriter(_ identity: ProcessIdentity) throws {
        try stopWriter(identity, team: Configuration.signingTeamID)
    }

    static func stopWriter(_ identity: ProcessIdentity, team: String) throws {
        guard SystemIdentity.isWellFormed(identity), let writer = try SystemIdentity.executableURL(identity: identity)
        else { return }
        guard geteuid() == 0, identity.pid != getpid(),
            let ownExecutable = SystemIdentity.executableURL(pid: getpid()),
            writer.resolvingSymlinksInPath()
                == ownExecutable.deletingLastPathComponent()
                .appendingPathComponent("LidKeepEngine").resolvingSymlinksInPath(),
            try SystemIdentity.matchesRunningCode(
                identity: identity, identifier: Configuration.engineID,
                team: team)
        else {
            // Identity inspection can race an exit. Only a departed incarnation counts as already fenced.
            if try SystemIdentity.executableURL(identity: identity) != nil {
                throw ServiceError("尚未确认原控制进程已停止，保护服务会继续尝试。")
            }
            return
        }
        try SystemIdentity.signal(identity, SIGSTOP)
        try SystemIdentity.signal(identity, SIGKILL)
    }
}
