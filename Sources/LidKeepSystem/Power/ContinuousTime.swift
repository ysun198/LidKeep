import Darwin
import Foundation

/// Elapsed time since boot, including system sleep. Unaffected by wall-clock changes.
/// Heartbeat freshness still uses awake uptime; user-selected durations use this clock.
public enum ContinuousTime {
    /// Subtract on the same native thread, without an intervening suspension.
    static func threadCPU() -> TimeInterval {
        Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)) / 1_000_000_000
    }

    public static func now() -> TimeInterval {
        Double(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1_000_000_000
    }
}

/// An activation may restore a persisted setting across wake, but must not
/// ask macOS to sleep again on behalf of the previous awake interval.
struct AwakeInterval: Codable, Equatable {
    let sleepTicksUpperBound: UInt64

    // Bracket the two reads in opposite orders. Preemption can only widen
    // the bounds. It must never count as evidence that the system slept.
    static func capture(
        uptime: () -> UInt64 = mach_absolute_time, continuous: () -> UInt64 = mach_continuous_time
    ) -> Self? {
        let before = uptime()
        let after = continuous()
        guard after >= before else { return nil }
        return Self(sleepTicksUpperBound: after - before)
    }

    func hasEnded(
        continuous: () -> UInt64 = mach_continuous_time, uptime: () -> UInt64 = mach_absolute_time
    ) -> Bool {
        let before = continuous()
        let after = uptime()
        return before > after && before - after > sleepTicksUpperBound
    }
}
