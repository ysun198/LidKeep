import Foundation
import LidKeepCore

/// Reads issued between two notifications share a boundary. The next
/// notification closes it once. Only in-flight reads retain old boundaries.
@ServiceActor
struct PowerDemand {
    @ServiceActor final class Batch {
        fileprivate(set) var next: TimeInterval?
    }

    private(set) var since: TimeInterval
    private var open: Batch?
    var expires: TimeInterval { since + Configuration.recoveryTimeout }

    init(since: TimeInterval) { self.since = since }

    mutating func beginRead() -> Batch {
        if let open { return open }
        let batch = Batch()
        open = batch
        return batch
    }

    mutating func notify(at time: TimeInterval) {
        since = min(since, time)
        open?.next = time
        open = nil
    }

    /// Only an accepted sample can retire the notifications it covered.
    /// Keep the first unobserved time, even across another burst.
    mutating func settle(through batch: Batch?) -> Bool {
        guard let next = batch?.next else { return true }
        since = next
        return false
    }
}

/// One immutable read. This evidence can confirm continuity or demand a
/// transaction. It cannot authorize a write or extend a lease.
package struct PowerObservation: Sendable {
    package let started: TimeInterval
    package let sample: PowerSample
    package let consoleUID: UInt32?
    let control: RootStore.SwitchObservation
    var batch: PowerDemand.Batch?

    func confirms(_ duty: RootStore.SwitchDuty?) -> Bool {
        control.confirms(duty) && sample.sleepDisabled == (duty != nil)
    }
}

/// Only the actor publishes samples. The consumer must decide synchronously
/// before another result can replace them. A locked transaction consumes its
/// own sample directly, without calling back into the controller.
@ServiceActor
public final class PowerSnapshotCache: KeepAwakeApplying {
    package nonisolated let signals = PowerChangeObserver.Signals()
    package nonisolated let sleepGate = PowerChangeObserver.SleepGate()
    private let source: KeepAwakeApplying
    private var current: PowerSample
    // fault-point: telemetry.fields
    package private(set) var diagnostics = PowerEventDiagnostics()
    public private(set) var readCount: UInt64 = 1
    public private(set) var controlReadCount: UInt64 = 0

    // No telemetry work is ever submitted to the renewal or identity lanes.
    // A stuck call can occupy one reader. Only an overdue observation uses
    // the second one. A burst shares the first unresolved event's deadline.
    private let admissions = ServiceReadLane("command-sample")
    private let events = ServiceReadLane("power-events")
    private let confirmation = ServiceReadLane("power-confirmation")
    private lazy var alarm = ServiceDeadline { [weak self] in self?.checkDemand() }
    private nonisolated let read: @Sendable () -> PowerSample
    private nonisolated let store: RootStore?
    package var onObservation: (@ServiceActor (PowerObservation) -> Void)?
    private var pending: PowerDemand?
    private var inFlight: [TimeInterval] = []  // At most one issue time per event lane.
    private var lastSampleAt: TimeInterval = 0
    private var lastObservation: PowerObservation?

    /// A superseded query can reuse only an observation that actually won
    /// publication in this awake interval. A veto or refresh invalidates it.
    package func newerObservation(than start: TimeInterval) -> PowerObservation? {
        guard let latest = lastObservation, latest.started > start, latest.started == lastSampleAt,
            sleepGate.admits(issuedAt: latest.started), sample().lidClosed != nil,
            LeaseRules.isFresh(latest.started, now: ContinuousTime.now(), timeout: Configuration.recoveryTimeout)
        else { return nil }
        return latest
    }

    public convenience init(store: RootStore? = nil) { self.init(SystemPower(), store: store) }

    init(
        _ source: KeepAwakeApplying, store: RootStore? = nil,
        sample: @escaping @Sendable () -> PowerSample = { SystemPower().sample() }
    ) {
        self.store = store
        self.source = source
        current = source.sample()
        read = sample
    }

    /// A user command gets an independent read. A late or untrusted result
    /// cannot admit a write, even when the request itself is still open.
    package func preflight(
        on lane: ServiceReadLane? = nil, completion: @escaping @ServiceActor @Sendable (Bool) -> Void
    ) {
        let submitted = (lane ?? admissions).submit(prepareRead()) { [self] sample in
            let accepted = accept(sample)
            completion(accepted || (sample.started < lastSampleAt && cached.lidClosed != nil))
        }
        if !submitted { completion(false) }
    }

    /// A queued read is charged from submission, including dispatch delay.
    package func prepareRead() -> @Sendable () -> PowerObservation {
        let started = ContinuousTime.now()
        let batch = pending?.beginRead()
        return { [read, store] in
            let sample = read()
            // fault-point: telemetry.inspection
            return PowerObservation(
                started: started, sample: sample, consoleUID: SystemIdentity.consoleUID(),
                control: store?.observeSwitch() ?? .unsettled, batch: batch)
        }
    }

    package func requestUpdate(_ change: PowerChangeObserver.Change? = nil) {
        let now = ContinuousTime.now()
        let first = change?.first ?? now
        if let change {
            diagnostics.maxQueueDelay = max(diagnostics.maxQueueDelay ?? 0, now - change.first)
        }
        if let existing = pending {
            pending?.notify(at: first)
            if first >= existing.since, now < existing.expires { return }
        } else {
            pending = PowerDemand(since: first)
        }
        checkDemand(now: now)
    }

    private func startRead(on lane: ServiceReadLane) {
        let submitted = ContinuousTime.now()
        let accepted = lane.submit(prepareRead()) { [weak self] reading in
            guard let self else { return }
            self.inFlight.removeAll { $0 == submitted }
            self.diagnostics.longestRead = max(self.diagnostics.longestRead, ContinuousTime.now() - submitted)
            // An old read can free the only available lane for a new demand.
            guard let demand = self.pending, submitted >= demand.since, self.accept(reading) else {
                return self.checkDemand()
            }
            if lane === self.confirmation { self.diagnostics.confirmations &+= 1 }
        }
        if accepted { inFlight.append(submitted) }
    }

    private func schedule(at time: TimeInterval) {
        let base = DispatchTime.now()
        alarm.schedule(at: base + max(0, time - ContinuousTime.now()))
    }

    func checkDemand(now: TimeInterval = ContinuousTime.now()) {
        guard let pending else { return }
        if now >= pending.expires {
            diagnostics.expirations &+= 1
            current.lidClosed = nil
            lastSampleAt = now
            self.pending = nil
            alarm.schedule(at: nil)
            onObservation?(PowerObservation(started: now, sample: current, consoleUID: nil, control: .unsettled))
            return
        }
        let retry = pending.since + Configuration.recoveryRequestTimeout
        let covered = inFlight.contains { $0 >= pending.since }
        if sleepGate.allowsControl && (!covered || now >= retry) {
            let lane = events.busy ? confirmation : events
            if !lane.busy { startRead(on: lane) }
        }
        schedule(at: now < retry && inFlight.count < 2 ? retry : pending.expires)
    }

    public func refresh() {
        let start = ContinuousTime.now()
        if !storeSample(source.sample(), sampledAt: start) { current.lidClosed = nil }
    }

    @discardableResult
    func accept(_ observation: PowerObservation) -> Bool {
        accept(observation) { onObservation?($0) }
    }

    @discardableResult
    package func accept(_ observation: PowerObservation, consume: (PowerObservation) throws -> Void) rethrows -> Bool {
        guard storeSample(observation.sample, sampledAt: observation.started, batch: observation.batch) else {
            return false
        }
        lastObservation = observation
        try consume(observation)
        return true
    }

    /// Order readings by acquisition start, never by completion. An old
    /// result cannot undo a newer veto or cross an awake interval.
    private func storeSample(_ value: PowerSample, sampledAt: TimeInterval, batch: PowerDemand.Batch? = nil) -> Bool {
        let now = ContinuousTime.now()
        guard sampledAt >= lastSampleAt, sleepGate.admits(issuedAt: sampledAt), !signals.expired(at: now),
            pending.map({ now < $0.expires }) ?? true,
            LeaseRules.isFresh(sampledAt, now: now, timeout: Configuration.recoveryTimeout)
        else { return false }
        lastSampleAt = sampledAt
        current = value
        readCount &+= 1
        // fault-point: telemetry.accepted
        if let demand = pending, sampledAt >= demand.since {
            if pending?.settle(through: batch) == true {
                pending = nil
                alarm.schedule(at: nil)
            } else {
                checkDemand(now: now)
            }
        }
        return true
    }

    package func observedControl() { controlReadCount &+= 1 }
    package var cached: PowerSample { sample() }
    func sample() -> PowerSample {
        var value = current
        let now = ContinuousTime.now()
        if now >= (pending?.expires ?? .infinity) || signals.expired(at: now) { value.lidClosed = nil }
        return value
    }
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
        return sample()
    }
}
