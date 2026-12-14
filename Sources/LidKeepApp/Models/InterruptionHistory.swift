// SPDX-FileCopyrightText: 2026 LidKeep contributors
// SPDX-License-Identifier: GPL-3.0-only

import LidKeepCore

struct InterruptionRecord: Codable, Equatable {
    let generation: String

    init?(_ stop: SessionStop) {
        switch stop.reason {
        case .externalSetting, .conflictingTool, .systemStateUnknown, .clientLost, .engineLost, .recoveryLost,
            .powerUnavailable, .waiting, .systemSleep:
            generation = stop.generation
        case .paused, .lowBattery, .thermal, .timerExpired:
            return nil
        }
    }

    static let title = "合盖运行意外中断"
}

/// App-local history only accepts stops for a generation seen running in a signed snapshot.
struct InterruptionHistory: Codable, Equatable {
    static let preferenceKey = "interruptionHistory"
    private(set) var runningGeneration: String?
    private(set) var latest: InterruptionRecord?
    private var notifiedGeneration: String?

    var pending: InterruptionRecord? {
        guard let latest, latest.generation != notifiedGeneration else { return nil }
        return latest
    }

    mutating func observe(_ snapshot: EngineSnapshot) {
        if snapshot.keepAwakeApplied, let generation = snapshot.sessionGeneration {
            guard generation != runningGeneration || latest != nil else { return }
            self = InterruptionHistory(runningGeneration: generation)
        } else if let stop = snapshot.lastStop, stop.generation == runningGeneration {
            self = InterruptionHistory(latest: InterruptionRecord(stop))
        }
    }

    mutating func markNotified(_ generation: String) {
        if latest?.generation == generation { notifiedGeneration = generation }
    }
}
