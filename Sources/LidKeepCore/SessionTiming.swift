// SPDX-FileCopyrightText: 2026 LidKeep contributors
// SPDX-License-Identifier: GPL-3.0-only

import Foundation

/// A live contract is either unlimited or contains one validated countdown.
public enum SessionTiming: Codable, Equatable, Sendable {
    case unlimited
    case countdown(Countdown)

    public struct Countdown: Codable, Equatable, Sendable {
        public let minutes: Int
        public let startedAt: TimeInterval
        public var deadline: TimeInterval { startedAt + Double(minutes * 60) }

        public init?(minutes: Int, startedAt: TimeInterval) {
            guard KeepPolicy.validTimedMinutes(minutes), startedAt.isFinite, startedAt >= 0,
                startedAt + Double(minutes * 60) > startedAt
            else { return nil }
            self.minutes = minutes
            self.startedAt = startedAt
        }

        public init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            let minutes = try values.decode(Int.self, forKey: .minutes)
            let start = try values.decode(TimeInterval.self, forKey: .startedAt)
            guard let valid = Self(minutes: minutes, startedAt: start) else {
                throw DecodingError.dataCorruptedError(
                    forKey: .startedAt, in: values, debugDescription: "Invalid session countdown")
            }
            self = valid
        }
    }

    public init?(minutes: Int, startingAt now: TimeInterval) {
        if minutes == 0 {
            self = .unlimited
        } else if let timer = Countdown(minutes: minutes, startedAt: now) {
            self = .countdown(timer)
        } else {
            return nil
        }
    }

    public var minutes: Int {
        if case .countdown(let timer) = self { return timer.minutes }
        return 0
    }
    public var deadline: TimeInterval? {
        if case .countdown(let timer) = self { return timer.deadline }
        return nil
    }
    public var mode: KeepMode { self == .unlimited ? .automatic : .timed }

    public static func remainingSeconds(until deadline: TimeInterval?, at now: TimeInterval) -> Int? {
        guard let deadline else { return nil }
        guard deadline.isFinite, now.isFinite else { return 0 }
        let limit = Double(Configuration.maximumTimedMinutes * 60)
        return Int(min(limit, max(0, deadline - now)).rounded(.up))
    }
}
