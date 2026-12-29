import Darwin
import Foundation
import LidKeepCore
import LidKeepSystem
import Synchronization

/// Development executable only; never embedded in LidKeep.app or run as root.
enum RuntimeProbe {
    private final class Client {
        let connection: NSXPCConnection
        private var lastTarget: EngineRequest.Target?
        init() throws {
            connection = NSXPCConnection(machServiceName: Configuration.engineID, options: .privileged)
            connection.setCodeSigningRequirement(
                try SystemIdentity.requirement(identifier: Configuration.engineID))
            connection.remoteObjectInterface = NSXPCInterface(with: EngineProtocol.self)
            connection.activate()
        }
        func send(
            _ command: EngineCommand, observed: EngineRequest.Target? = nil,
            within seconds: TimeInterval = Configuration.engineRequestTimeout,
            afterDispatch: () throws -> Void = {}
        ) throws -> EngineSnapshot {
            let result = Mutex<Result<EngineSnapshot, Error>?>(nil)
            let ready = DispatchSemaphore(value: 0)
            let finish: @Sendable (Result<EngineSnapshot, Error>) -> Void = { incoming in
                let first = result.withLock { value in
                    guard value == nil else { return false }
                    value = incoming
                    return true
                }
                if first { ready.signal() }
            }
            guard
                let proxy = connection.remoteObjectProxyWithErrorHandler({ @Sendable error in
                    finish(.failure(error))
                }) as? EngineProtocol
            else { throw ServiceError("Cannot create the runtime validation proxy") }
            let target: EngineRequest.Target
            if let observed {
                target = observed
            } else {
                switch command {
                case .start, .setDuration, .updatePolicy:
                    guard let lastTarget else { throw ServiceError("No settled control target") }
                    target = lastTarget
                case .heartbeat, .status, .pause: target = .current
                }
            }
            let request = try EngineRequest(command, target: target, issuedAt: ContinuousTime.now(), within: seconds)
            proxy.request(try JSONEncoder().encode(request)) { data, message in
                if let message {
                    finish(.failure(ServiceError(message)))
                    return
                }
                guard let data else {
                    finish(.failure(ServiceError("Empty runtime reply")))
                    return
                }
                do { finish(.success(try JSONDecoder().decode(EngineSnapshot.self, from: data))) } catch {
                    finish(.failure(error))
                }
            }
            try afterDispatch()
            guard ready.wait(timeout: .now() + 10) == .success else { throw ServiceError("Runtime request timed out") }
            let snapshot = try result.withLock { try $0!.get() }
            lastTarget = snapshot.control.target
            return snapshot
        }
        deinit { connection.invalidate() }
    }

    private static func emit(_ object: [String: Any]) throws {
        print(
            String(decoding: try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self))
        fflush(stdout)
    }
    private static func encoded(_ value: EngineSnapshot) throws -> Any {
        try JSONSerialization.jsonObject(with: JSONEncoder().encode(value.report))
    }

    static func run(_ arguments: [String]) throws {
        guard let mode = arguments.first else { throw ServiceError("Expected a runtime probe mode") }
        if mode == "power" {
            try emit(["sleepDisabled": SystemPower().readSleepDisabled() as Any? ?? NSNull()])
            return
        }
        if mode == "metrics" {
            var records: [[String: Any]] = []
            for arg in arguments.dropFirst() {
                guard let pid = Int32(arg), pid > 1 else { throw ServiceError("Invalid metrics PID") }
                var usage = rusage_info_v4()
                let result = withUnsafeMutablePointer(to: &usage) { pointer in
                    pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                        proc_pid_rusage(pid, RUSAGE_INFO_V4, $0)
                    }
                }
                var record: [String: Any] = ["pid": pid, "available": result == 0]
                if result == 0 {
                    record["cpu_ns"] = usage.ri_user_time + usage.ri_system_time
                    record["idle_wakeups"] = usage.ri_pkg_idle_wkups
                    record["interrupt_wakeups"] = usage.ri_interrupt_wkups
                    record["physical_footprint"] = usage.ri_phys_footprint
                } else {
                    record["error"] = errno
                }
                records.append(record)
            }
            try emit(["processes": records])
            return
        }
        let client = try Client()
        if mode == "observe" {
            // One authenticated connection. Never issue a heartbeat or take ownership.
            while let line = readLine() {
                guard line == "status" else { throw ServiceError("Expected status") }
                let sent = ContinuousTime.now()
                let value = try client.send(.status)
                try emit(["sent": sent, "received": ContinuousTime.now(), "snapshot": try encoded(value)])
            }
            return
        }
        if mode == "status" || mode == "heartbeat" {
            let snapshot = try client.send(mode == "status" ? .status : .heartbeat)
            try emit(["ok": true, "snapshot": try encoded(snapshot)])
            return
        }
        // An idle heartbeat reads the target without granting control. In
        // particular, the no-GUI probe must attempt a real start, even when
        // Recovery would refuse an initial status request.
        let initialIdle = try client.send(.heartbeat)
        guard initialIdle.isIdle else { throw ServiceError("Probe requires a settled idle period") }
        if mode == "readiness" {
            let began = ContinuousTime.now()
            var started: EngineSnapshot?
            var failure: String?
            do {
                started = try client.send(
                    .start(SessionOptions(autoCloseMinutes: .never, battery: BatteryPolicy(allowsBattery: true))))
            } catch { failure = error.localizedDescription }
            let seconds = ContinuousTime.now() - began
            let flag = SystemPower().readSleepDisabled()
            let closed = try client.send(started == nil ? .status : .pause)
            try emit([
                "start_acknowledged": started?.keepAwakeApplied == true,
                "error": failure as Any? ?? NSNull(), "reply_seconds": seconds,
                "flag_at_reply": flag as Any? ?? NSNull(),
                "paused": closed.isIdle && closed.power.sleepDisabled == false,
                "journal_writes": closed.monitoring?.ownershipWrites as Any? ?? NSNull(),
            ])
            return
        }
        if ["activation-pause", "activation-disconnect", "activation-expire", "activation-foreign"].contains(mode) {
            try verifyActivationInterleaving(mode, client: client)
            return
        }
        if mode == "cycles" {
            try verifyCycles(client, idle: initialIdle)
            return
        }
        if [
            "power-stall", "power-expiry", "power-queue-expiry", "control-stall", "power-veto", "watchdog-delivery",
            "parallel-checks", "conflict-during-proof", "desktop-stall",
            "parallel-proofs", "local-expiry", "pressure-stall",
        ]
        .contains(mode) {
            let opened = try client.send(
                .start(SessionOptions(autoCloseMinutes: .never, battery: BatteryPolicy(allowsBattery: true))))
            let began = ContinuousTime.now()
            var off: TimeInterval?
            var reappeared = false
            let power = SystemPower()
            while ContinuousTime.now() - began < 7.3 {
                guard let flag = power.readSleepDisabled() else { throw ServiceError("Unknown power setting") }
                if !flag && off == nil { off = ContinuousTime.now() - began }
                if flag && off != nil { reappeared = true }
                Thread.sleep(forTimeInterval: 0.05)
            }
            let checked = try client.send(.heartbeat)
            let elapsed = ContinuousTime.now() - began
            let final = checked.isIdle ? checked : try client.send(.pause)
            guard let before = opened.monitoring, let after = checked.monitoring, let stats = after.renewals,
                let events = after.powerEvents
            else { throw ServiceError("Missing power metrics") }
            let initial = before.renewals?.count ?? 0
            guard stats.count >= initial else { throw ServiceError("Engine restarted") }
            let count = stats.count - initial
            let observed = [
                "sameEngine": before.instance == after.instance && before.ownershipWrites == after.ownershipWrites,
                "sameActivation": checked.sessionGeneration == opened.sessionGeneration && checked.keepAwakeApplied,
                "renewalsContinued": count >= 2 && stats.maxSendGap < Configuration.recoveryTimeout,
                "confirmedIndependently": events.confirmations > 0 && events.expirations == 0,
                "sameSessionStopped": checked.isIdle && checked.lastStop?.generation == opened.sessionGeneration,
                "conflictVeto": checked.lastStop?.reason == .conflictingTool,
                "thermalVeto": checked.lastStop?.reason == .thermal && checked.lastStop?.power.thermal == .critical,
                "noExpiry": events.expirations == 0,
                "proofExpired": checked.lastStop?.reason == .recoveryLost && count == 0,
                "sampleAdvanced": stats.pressure == 0
                    && stats.sampledPressure == DispatchSource.MemoryPressureEvent.critical.rawValue
                    && (stats.expeditedCount ?? 0) >= 2,
                "unknownPower": checked.lastStop?.reason == .systemStateUnknown && events.expirations == 1,
                "lateReadDiscarded": off != nil && !reappeared && checked.power.sleepDisabled == false,
            ]
            try emit([
                "observed": observed, "start_acknowledged": opened.keepAwakeApplied,
                "seconds_from_request": elapsed, "renewals": count, "headroom": stats.minHeadroom,
                "began": began, "first_off": off as Any? ?? NSNull(), "read_seconds": events.longestRead,
                "queue_delay": events.maxQueueDelay ?? 0, "generation": opened.sessionGeneration ?? "",
                "sleep_restored": final.isIdle && power.readSleepDisabled() == false,
            ])
            return
        }
        if ["observation-stall", "renewal-latency", "opening-spike"].contains(mode) {
            let start = try client.send(
                .start(SessionOptions(autoCloseMinutes: .never, battery: BatteryPolicy(allowsBattery: true))))
            let began = ContinuousTime.now()
            if mode != "observation-stall" { Thread.sleep(forTimeInterval: 7.5) }
            let check = try client.send(.heartbeat)
            let elapsed = ContinuousTime.now() - began
            let closed = try client.send(.pause)
            guard let before = start.monitoring, let after = check.monitoring, let stats = after.renewals else {
                throw ServiceError("Missing renewal metrics")
            }
            let expedited = Int(stats.expeditedCount ?? 0) - Int(before.renewals?.expeditedCount ?? 0)
            let observed = [
                "sameEngine": before.instance == after.instance,
                "sameActivation": start.sessionGeneration == check.sessionGeneration
                    && check.keepAwakeApplied && before.ownershipWrites == after.ownershipWrites,
                "readerDelayed": elapsed >= 6.8 && elapsed < Configuration.engineRequestTimeout,
                "expedited": expedited > 0,
                "firstExpedited": stats.firstExpedited == true && before.renewals?.count == 0,
                "renewalsContinued": stats.count >= (before.renewals?.count ?? 0) + 2 && stats.maxRoundTrip >= 2,
                "withinDeadline": stats.minHeadroom > 0 && stats.maxSendGap < Configuration.recoveryTimeout,
            ]
            try emit([
                "observed": observed, "start_acknowledged": start.keepAwakeApplied,
                "seconds_from_request": elapsed, "renewals": stats.count, "headroom": stats.minHeadroom,
                "expedited": expedited, "lateness": stats.maxSendLateness ?? 0,
                "local_check": stats.maxLocalCheck ?? 0, "preparation": stats.maxPreparation ?? 0,
                "verification": stats.maxVerification ?? 0,
                "round_trip": stats.maxRoundTrip, "generation": start.sessionGeneration ?? "",
                "sleep_restored": closed.isIdle && SystemPower().readSleepDisabled() == false,
            ])
            return
        }
        if mode == "edit-before-commit" {
            // Only the instrumented Recovery sees a single 21% battery sample
            // between approval and delivery. The power setting itself is real.
            let cutoff = BatteryStopPercent(rawValue: 21)!
            let options = SessionOptions(
                autoCloseMinutes: .never, battery: BatteryPolicy(allowsBattery: true, stopPercent: cutoff))
            let began = ContinuousTime.now()
            let start = try client.send(.start(options))
            guard let generation = start.sessionGeneration, start.keepAwakeApplied,
                start.session?.battery == options.battery, SystemPower().readSleepDisabled() == true
            else { throw ServiceError("The initial battery policy was not active") }
            let edited = try? client.send(.updatePolicy(.init(allowsBattery: true)))
            let final = try client.send(.status)
            let stop = final.lastStop
            let observed = [
                "sameSessionStopped": stop?.generation == generation,
                "recoveryAppliedOldLimit": stop?.origin == "recovery" && stop?.reason == .lowBattery,
                "batterySample": stop?.power.onAC == false && stop?.power.batteryPercent == cutoff.rawValue,
                "noRelaxation": edited?.session == nil && final.isIdle,
                "sameEngine": final.monitoring?.instance != nil
                    && final.monitoring?.instance == start.monitoring?.instance,
            ]
            try emit([
                "observed": observed, "start_acknowledged": true, "seconds_from_request": ContinuousTime.now() - began,
                "sleep_restored": final.power.sleepDisabled == false && SystemPower().readSleepDisabled() == false,
            ])
            return
        }
        if mode == "hold" || mode == "pause-fault" {
            let requested = ContinuousTime.now()
            do {
                let snapshot = try client.send(
                    .start(
                        SessionOptions(
                            autoCloseMinutes: .never,
                            battery: BatteryPolicy(allowsBattery: true))))
                try emit(["ok": true, "requested": requested, "snapshot": try encoded(snapshot)])
            } catch { try emit(["ok": false, "error": error.localizedDescription]) }
            if mode == "pause-fault" {
                Thread.sleep(forTimeInterval: 0.2)
                let paused = try? client.send(.pause)
                try emit([
                    "pause_acknowledged": paused?.isIdle == true
                        && paused?.power.sleepDisabled == false
                ])
            }
            withExtendedLifetime(client) {
                var previous: Bool?
                for _ in 0..<180 {
                    let value = SystemPower().readSleepDisabled()
                    if value != previous {
                        try? emit(["power": value as Any? ?? NSNull(), "at": ContinuousTime.now()])
                        previous = value
                    }
                    Thread.sleep(forTimeInterval: 0.1)
                }
            }
            return
        }
        guard mode == "flow" else { throw ServiceError("Unknown runtime probe mode") }
        let initial = BatteryPolicy(allowsBattery: true)
        let opened = try client.send(.start(SessionOptions(autoCloseMinutes: .never, battery: initial)))
        guard let first = opened.session, let service = opened.monitoring, opened.committedEdit == nil,
            opened.keepAwakeApplied, first.timing == .unlimited, first.battery == initial
        else {
            throw ServiceError("Runtime start did not confirm the requested session")
        }
        // On battery, change only the threshold so every step must retain control.
        let percent = min(35, max(20, (opened.power.batteryPercent ?? 36) - 1))
        guard let threshold = BatteryStopPercent(rawValue: percent) else {
            throw ServiceError("Invalid probe threshold")
        }
        let alternate = BatteryPolicy(allowsBattery: !opened.power.onAC, stopPercent: threshold)
        let commands: [(String, EngineCommand, Int, BatteryPolicy)] = [
            ("duration", .setDuration(minutes: AutoClose(rawValue: 60)!), 60, initial),
            ("battery", .updatePolicy(alternate), 60, alternate),
            ("duration-off", .setDuration(minutes: .never), 0, alternate),
            ("restore-policy", .updatePolicy(initial), 0, initial),
            ("heartbeat", .heartbeat, 0, initial),
        ]
        var timings: [String: [Double]] = [:]
        var revision = service.revision
        var previous = first.timing
        var receipts = Set<UUID>()
        var lastEdit: UUID?
        do {
            for _ in 0..<20 {
                for (label, command, minutes, battery) in commands {
                    let begin = ContinuousTime.now()
                    let snapshot = try client.send(command)
                    let end = ContinuousTime.now()
                    guard let current = snapshot.session, let monitor = snapshot.monitoring,
                        monitor.instance == service.instance, monitor.revision > revision,
                        monitor.ownershipWrites == service.ownershipWrites, current.generation == first.generation,
                        snapshot.keepAwakeApplied, current.battery == battery, current.timing.minutes == minutes
                    else { throw ServiceError("The signed reply did not confirm the expected session after " + label) }
                    if command.changesSession {
                        guard let id = snapshot.committedEdit, receipts.insert(id).inserted else {
                            throw ServiceError("Missing or repeated edit receipt")
                        }
                        lastEdit = id
                    } else if snapshot.committedEdit != lastEdit {
                        throw ServiceError("A heartbeat changed the edit receipt")
                    }
                    if case .setDuration = command {
                        if case .countdown(let timer) = current.timing, !(begin...end).contains(timer.startedAt) {
                            throw ServiceError("The countdown started outside this request")
                        }
                    } else if current.timing != previous {
                        throw ServiceError("A non-duration edit changed the session deadline")
                    }
                    revision = monitor.revision
                    previous = current.timing
                    timings[label, default: []].append((end - begin) * 1_000)
                }
            }
        } catch {
            _ = try? client.send(.pause)
            throw error
        }
        let closed = try client.send(.pause)
        guard closed.isIdle, closed.power.sleepDisabled == false, closed.committedEdit == lastEdit else {
            throw ServiceError("Runtime pause was not acknowledged")
        }
        try emit([
            "ok": true, "opened": try encoded(opened), "closed": try encoded(closed), "latency_ms": timings,
            "battery_edit_allows_battery": alternate.allowsBattery,
            "battery_edit_stop_percent": alternate.stopPercent.rawValue,
        ])
    }

    private static func verifyCycles(_ client: Client, idle initial: EngineSnapshot) throws {
        let start = EngineCommand.start(SessionOptions(autoCloseMinutes: .never, battery: .init(allowsBattery: true)))
        var rejected: [String: Int] = [:]
        func requireRejection(_ name: String, _ command: EngineCommand, _ target: EngineRequest.Target) throws {
            do {
                _ = try client.send(command, observed: target)
                throw ServiceError("A stale " + name + " reached a newer control target")
            } catch let error as ServiceError where error.localizedDescription == "操作已过期，请重试。" {
                rejected[name, default: 0] += 1
            }
        }

        var generations = Set<String>()
        var idle = initial
        var previous: EngineRequest.Target?
        for _ in 0..<10 {
            guard let before = idle.control.target else { throw ServiceError("Missing idle identity") }
            let opened = try client.send(start, observed: before)
            guard opened.keepAwakeApplied, opened.committedEdit == nil, let identity = opened.sessionGeneration,
                generations.insert(identity).inserted, let current = opened.control.target
            else { throw ServiceError("An immediate restart did not create a fresh active session") }
            if let previous {
                try requireRejection("pause", .pause, previous)
                try requireRejection("duration", .setDuration(minutes: AutoClose(rawValue: 30)!), previous)
                try requireRejection("policy", .updatePolicy(.init(allowsBattery: false)), previous)
                let after = try client.send(.heartbeat)
                guard after.session == opened.session, after.keepAwakeApplied,
                    after.monitoring?.ownershipWrites == opened.monitoring?.ownershipWrites
                else { throw ServiceError("A stale command disturbed the active session") }
            }
            previous = current
            idle = try client.send(.pause, observed: current)
            guard idle.isIdle, idle.control.target != before, idle.power.sleepDisabled == false else {
                throw ServiceError("A rapid pause was not acknowledged")
            }
            try requireRejection("start", start, before)
            let after = try client.send(.heartbeat)
            guard after.isIdle, after.control == idle.control, after.power.sleepDisabled == false,
                after.monitoring?.instance == initial.monitoring?.instance,
                after.monitoring?.ownershipWrites == idle.monitoring?.ownershipWrites
            else { throw ServiceError("A stale start disturbed the next idle period") }
        }
        try emit(["ok": true, "cycles": generations.count, "stale_rejections": rejected])
    }

    private static func verifyActivationInterleaving(_ mode: String, client: Client) throws {
        let baseline = try client.send(.status)
        guard let initialWrites = baseline.monitoring?.ownershipWrites else {
            throw ServiceError("Engine did not report journal activity")
        }
        let sampledWrite = Mutex(false)
        let sample = DispatchSource.makeTimerSource(queue: .global(qos: .userInitiated))
        sample.setEventHandler {
            if SystemPower().readSleepDisabled() == true { sampledWrite.withLock { $0 = true } }
        }
        sample.schedule(deadline: .now(), repeating: .milliseconds(5))
        sample.resume()
        defer { sample.cancel() }

        let now = ContinuousTime.now()
        let command = EngineCommand.start(
            SessionOptions(autoCloseMinutes: .never, battery: BatteryPolicy(allowsBattery: true)))
        var observedReservation = false
        var pauseSeconds: Double?
        var foreignRejections = 0
        let opened = try? client.send(command, within: mode == "activation-expire" ? 0.75 : 8) {
            guard mode != "activation-expire" else { return }
            let until = now + 1
            while ContinuousTime.now() < until {
                let snapshot = try client.send(.status)
                if snapshot.monitoring?.ownershipWrites == initialWrites + 1 && !snapshot.ownsSleepSetting {
                    observedReservation = true
                    break
                }
                Thread.sleep(forTimeInterval: 0.01)
            }
            guard observedReservation else { throw ServiceError("No pending reservation to cancel") }
            switch mode {
            case "activation-pause":
                let beforePause = ContinuousTime.now()
                let stopped = try client.send(.pause)
                guard stopped.isIdle else {
                    throw ServiceError("Pause did not settle the reservation")
                }
                pauseSeconds = ContinuousTime.now() - beforePause
            case "activation-foreign":
                let other = try Client()
                guard let idle = baseline.control.target else { throw ServiceError("Missing initial idle target") }
                let requests: [(EngineCommand, EngineRequest.Target)] = [
                    (.pause, .current), (.setDuration(minutes: AutoClose(rawValue: 30)!), .session(UUID().uuidString)),
                    (command, idle),
                ]
                for (competing, target) in requests {
                    do {
                        _ = try other.send(competing, observed: target)
                        throw ServiceError("A second client changed an admitted operation")
                    } catch let error as ServiceError
                        where error.localizedDescription == "另一个 LidKeep 正在运行，请先关闭它。"
                    {
                        foreignRejections += 1
                    }
                }
            default:
                client.connection.invalidate()
            }
        }
        let flagAtReply = SystemPower().readSleepDisabled()
        if mode == "activation-foreign", opened?.keepAwakeApplied == true {
            _ = try client.send(.pause)
        } else {
            // Let the deliberately delayed receipt reach Engine, including after disconnect.
            Thread.sleep(forTimeInterval: 1.4)
        }
        let final = try Client().send(.status)
        try emit([
            "pending_reservation": observedReservation, "start_acknowledged": opened?.keepAwakeApplied == true,
            "power_write_seen": opened?.power.sleepDisabled == true
                || sampledWrite.withLock { $0 } || final.power.sleepDisabled != false,
            "flag_at_reply": flagAtReply as Any? ?? NSNull(),
            "paused": final.isIdle && final.power.sleepDisabled == false,
            "pause_seconds": pauseSeconds as Any? ?? NSNull(),
            "foreign_rejections": foreignRejections,
            "journal_writes": (final.monitoring?.ownershipWrites ?? 0) - initialWrites,
            "engine_survived": final.monitoring?.instance == baseline.monitoring?.instance,
        ])
    }
}
