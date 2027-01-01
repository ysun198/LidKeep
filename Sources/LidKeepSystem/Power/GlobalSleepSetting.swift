import Foundation

/// Submission and the kernel observation are different operations. A delayed
/// observation is never a reason to issue a second command through pmset.
@ServiceActor
struct GlobalSleepSetting {
    let restorePreference: () throws -> Void
    let fallbackRestore: () throws -> Void

    func restore() throws {
        do { try restorePreference() } catch { try fallbackRestore() }
    }

    /// Only while an actual change is outstanding. The caller owns the
    /// absolute deadline and the transaction, including cancellation.
    static func retryDelay(age: TimeInterval) -> TimeInterval {
        return min(0.1, max(0.005, age))
    }
}
