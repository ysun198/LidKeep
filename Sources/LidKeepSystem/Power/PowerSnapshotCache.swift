import Foundation
import LidKeepCore

/// Confined to the service work queue. Only events, explicit actions and the
/// active-session sanity timer sample telemetry. Control acknowledgement is read
/// directly under the ownership lock; liveness still uses memory only.
@ServiceActor
public final class PowerSnapshotCache: KeepAwakeApplying {
    package nonisolated let sleepGate = PowerChangeObserver.SleepGate()
    private let source: KeepAwakeApplying
    private var current: PowerSample
    public private(set) var readCount: UInt64 = 1
    public private(set) var controlReadCount: UInt64 = 0

    public convenience init() { self.init(SystemPower()) }

    init(_ source: KeepAwakeApplying) {
        self.source = source
        current = source.sample()
    }
    private var lastSampleAt: TimeInterval = 0

    public func refresh() {
        let value = source.sample()
        accept(value, sampledAt: ContinuousTime.now())
    }

    /// A notification or a newer observation may have overtaken the read.
    /// In that case keep the newer sample, without repeating I/O on the actor.
    package func accept(_ value: PowerSample, sampledAt: TimeInterval) {
        guard sampledAt >= lastSampleAt else { return }
        lastSampleAt = sampledAt
        current = value
        readCount &+= 1
    }

    package func observedControl() { controlReadCount &+= 1 }
    package var cached: PowerSample { current }
    func sample() -> PowerSample { current }
    func allowsControl(since interval: AwakeInterval?) -> Bool {
        sleepGate.allowsControl && source.allowsControl(since: interval)
    }
    func readSleepDisabled() -> Bool? {
        controlReadCount &+= 1
        current.sleepDisabled = source.readSleepDisabled()
        return current.sleepDisabled
    }
    func enableKeepAwake(beforeWrite: () throws -> Void) throws {
        try source.enableKeepAwake(beforeWrite: beforeWrite)
    }
    func restoreSleep() throws { try source.restoreSleep() }
    func prepareLidSleep() throws -> PreparedLidSleep? { try source.prepareLidSleep() }
    func refreshSample() -> PowerSample {
        refresh()
        return current
    }
}
