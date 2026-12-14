// SPDX-FileCopyrightText: 2026 LidKeep contributors
// SPDX-License-Identifier: GPL-3.0-only

import Foundation

/// The persisted preference and its asynchronously applied registry value are
/// distinct. An owned restoration must cancel the preference even while the
/// registry still reports false.
@ServiceActor
final class GlobalSleepSetting {
    private let readApplied: () -> Bool?
    private let restorePreference: () throws -> Void
    private let fallbackRestore: () throws -> Void
    private let clock: () -> TimeInterval
    private let wait: (TimeInterval) -> Void

    init(
        readApplied: @escaping () -> Bool?, restorePreference: @escaping () throws -> Void,
        fallbackRestore: @escaping () throws -> Void,
        clock: @escaping () -> TimeInterval = ContinuousTime.now,
        wait: @escaping (TimeInterval) -> Void = Thread.sleep(forTimeInterval:)
    ) {
        self.readApplied = readApplied
        self.restorePreference = restorePreference
        self.fallbackRestore = fallbackRestore
        self.clock = clock
        self.wait = wait
    }

    func apply(_ submit: () throws -> Void) throws {
        try submit()
        try confirm(true, timeout: 0.2)
    }

    /// Only callers holding an owned restoration duty may invoke this operation.
    func restore() throws {
        do {
            try restorePreference()
            try confirm(false, timeout: 0.2)
        } catch {
            try fallbackRestore()
            try confirm(false, timeout: 1.5, interval: 0.025)
        }
    }

    private func confirm(_ disabled: Bool, timeout: TimeInterval, interval: TimeInterval = 0.005) throws {
        let deadline = clock() + timeout
        repeat {
            if readApplied() == disabled { return }
            wait(interval)
        } while clock() < deadline
        throw ServiceError("系统尚未确认休眠设置，保护服务会继续尝试恢复。")
    }
}
