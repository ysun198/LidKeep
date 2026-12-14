// SPDX-FileCopyrightText: 2026 LidKeep contributors
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import LidKeepCore

/// The menu owns the session preferences. Tests use a private in-memory
/// store, so exercising persistence never creates a macOS preferences domain.
@MainActor
protocol PreferenceStore: AnyObject {
    func object(forKey key: String) -> Any?
    func integer(forKey key: String) -> Int
    func string(forKey key: String) -> String?
    func data(forKey key: String) -> Data?
    func set(_ value: Any?, forKey key: String)
}

extension UserDefaults: PreferenceStore {}

extension AutoClose {
    static let quickTimerChoices = [15, 30, 60].map { AutoClose(rawValue: $0)! }

    var durationText: String {
        guard rawValue > 0 else { return "不自动关闭" }
        return "\(rawValue) 分钟"
    }
    var title: String { self == .never ? durationText : durationText + "后" }
}
enum BatteryBehavior: String, CaseIterable {
    case restoreSleep, keepRunning
    var title: String { self == .restoreSleep ? "合盖后休眠" : "合盖后继续运行" }
}

struct RunOptions: Equatable {
    private enum PreferenceKey {
        static let duration = "autoCloseMinutes"
        static let preferredDuration = "countdownDurationMinutes"
        static let batteryBehavior = "batteryBehavior"
        static let batteryThreshold = "batteryStopPercent"
    }

    static let batteryStopPresets = [Configuration.batteryCutoff, 30, 40, 50]
    static let defaultCountdownMinutes = 60
    struct Countdown: Equatable {
        let duration: AutoClose
        let preferredMinutes: Int

        init(_ duration: AutoClose, preferredMinutes: Int?) {
            self.duration = duration
            if duration != .never {
                self.preferredMinutes = duration.rawValue
            } else if let preferredMinutes, KeepPolicy.validTimedMinutes(preferredMinutes) {
                self.preferredMinutes = preferredMinutes
            } else {
                self.preferredMinutes = RunOptions.defaultCountdownMinutes
            }
        }
    }

    private let countdown: Countdown
    let batteryPolicy: BatteryPolicy

    private init(_ countdown: Countdown, _ battery: BatteryPolicy) {
        self.countdown = countdown
        batteryPolicy = battery
    }

    init(
        autoClose: AutoClose = .never, battery: BatteryBehavior = .keepRunning,
        batteryStop: BatteryStopPercent = .minimum, countdownMinutes: Int? = nil
    ) {
        self.init(
            Countdown(autoClose, preferredMinutes: countdownMinutes),
            BatteryPolicy(allowsBattery: battery == .keepRunning, stopPercent: batteryStop))
    }

    var sessionOptions: SessionOptions { .init(autoCloseMinutes: autoClose, battery: batteryPolicy) }
    var autoClose: AutoClose { countdown.duration }
    var countdownMinutes: Int { countdown.preferredMinutes }
    var battery: BatteryBehavior { allowsBattery ? .keepRunning : .restoreSleep }
    var batteryStop: BatteryStopPercent { batteryPolicy.stopPercent }
    var batteryStopPercent: Int { batteryStop.rawValue }
    var countdownEnabled: Bool { autoClose != .never }
    var allowsBattery: Bool { batteryPolicy.allowsBattery }
    var minutes: Int { autoClose.rawValue }

    /// A menu choice has one value. Both its local effect and its wire
    /// command use that value. Disabled countdown lengths stay on the Mac.
    enum Edit: Equatable {
        case countdown(Countdown)
        case battery(BatteryPolicy)

        var command: EngineCommand {
            switch self {
            case .countdown(let timer): .setDuration(minutes: timer.duration)
            case .battery(let policy): .updatePolicy(policy)
            }
        }

        func applying(to options: RunOptions) -> RunOptions {
            switch self {
            case .countdown(let timer): RunOptions(timer, options.batteryPolicy)
            case .battery(let policy): RunOptions(options.countdown, policy)
            }
        }
    }

    @MainActor init(defaults: any PreferenceStore) {
        let initial = RunOptions()
        let savedTime = AutoClose(rawValue: defaults.integer(forKey: PreferenceKey.duration)) ?? initial.autoClose
        let preferred = defaults.object(forKey: PreferenceKey.preferredDuration) as? Int
        let percent = defaults.integer(forKey: PreferenceKey.batteryThreshold)
        self.init(
            autoClose: savedTime,
            battery: BatteryBehavior(rawValue: defaults.string(forKey: PreferenceKey.batteryBehavior) ?? "")
                ?? initial.battery,
            batteryStop: BatteryStopPercent(rawValue: percent) ?? initial.batteryStop,
            countdownMinutes: preferred)
    }

    init?(snapshot: EngineSnapshot, fallback: RunOptions) {
        guard let session = snapshot.session, let autoClose = AutoClose(rawValue: session.timing.minutes) else {
            return nil
        }
        self.init(Countdown(autoClose, preferredMinutes: fallback.countdownMinutes), session.battery)
    }

    @MainActor func persist(in defaults: any PreferenceStore) {
        defaults.set(autoClose.rawValue, forKey: PreferenceKey.duration)
        defaults.set(countdownMinutes, forKey: PreferenceKey.preferredDuration)
        defaults.set(battery.rawValue, forKey: PreferenceKey.batteryBehavior)
        defaults.set(batteryStopPercent, forKey: PreferenceKey.batteryThreshold)
    }
}
