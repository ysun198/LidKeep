// SPDX-FileCopyrightText: 2026 LidKeep contributors
// SPDX-License-Identifier: GPL-3.0-only

import LidKeepCore

/// One projection drives the main action, icon, menu detail, accessibility and diagnostics.
enum SessionPresentation: Equatable {
    case off, transitioning, waitingForAC
    case running(remainingSeconds: Int?)

    init(_ snapshot: EngineSnapshot) {
        switch snapshot.control {
        case .idle: self = snapshot.isIdle ? .off : .transitioning
        case .transitioning: self = .transitioning
        case .running(let session):
            // A read-only snapshot can cross the timer deadline before
            // Engine publishes the outcome of the stop transaction.
            guard snapshot.remainingSeconds != 0 else {
                self = .transitioning
                return
            }
            switch snapshot.reason {
            case .waitForAC where !snapshot.power.onAC && !session.battery.allowsBattery:
                self = .waitingForAC
            case .run where snapshot.keepAwakeApplied: self = .running(remainingSeconds: snapshot.remainingSeconds)
            default: self = .transitioning
            }
        }
    }

    var keepsAwake: Bool {
        if case .running = self { return true }
        return false
    }

    var title: String {
        switch self {
        case .off: return "已关闭"
        case .transitioning: return "正在切换…"
        case .waitingForAC: return "连接充电器后生效"
        case .running(nil): return "已开启"
        case .running(let seconds?):
            let time = seconds >= 60 ? "\(seconds / 60 + (seconds % 60 == 0 ? 0 : 1)) 分钟" : "\(max(0, seconds)) 秒"
            return "已开启 · 剩余 \(time)"
        }
    }
}
