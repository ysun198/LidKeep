import CryptoKit
import Darwin
import Foundation
import LidKeepCore
import OSLog

/// All production callers use the fixed root-owned directory. An alternate owner/path is only
/// injected by tests; neither is accepted from XPC or production helper command-line arguments.
@ServiceActor
public final class RootStore {
    public let directory: URL
    // Pin the validated directory for the lifetime of this writer. A replacement
    // at the same path cannot supply a different journal or receive our receipts.
    private let directoryFD: Int32
    private let owner: uid_t
    private let transactionLock: URL
    // Each participant opens its own descriptor before control can be
    // granted. The watchdog must not depend on another open during recovery.
    private let controlFD: Int32
    private var inTransaction = false
    private let activationLock: URL
    private let encoder = JSONEncoder()

    public private(set) var ownershipWriteCount: UInt64 = 0
    private enum WriteStage: String, Codable { case reserved, writePending }
    private struct RecoveryRecord: Codable {
        let generation: String
        let bootID: String
        let engine: ProcessIdentity
        // Earlier builds only recorded the session. They cannot prove completion.
        let activationID: UUID?
        var writeStage: WriteStage?
        let deadline: ControlDeadline?
        let awakeInterval: AwakeInterval?

        var duty: SwitchDuty { SwitchDuty(generation: generation, activationID: activationID) }
    }
    struct SwitchDuty: Codable, Equatable {
        let generation: String
        let activationID: UUID?
    }
    struct SwitchJournal {
        enum Stage: Equatable {
            case reserved, writePending, applied
            case returning(Release, at: TimeInterval)
            case switchReturned

            var ownsSetting: Bool {
                switch self {
                case .reserved, .switchReturned: false
                case .writePending, .applied, .returning: true
                }
            }

            /// An outstanding handback is irreversible. Only an explicit AC
            /// release may retain the session. A newer veto always wins.
            func resolving(_ policy: KeepDecision, disabled: Bool?) -> KeepDecision {
                guard !policy.endsSession else { return policy }
                switch self {
                case .reserved, .writePending: return policy
                case .applied: return policy.checkingOverride(disabled)
                case .returning(.waitingForAC, _): return .waitForAC
                case .returning(.ended, _), .switchReturned: return .end(.waiting)
                }
            }
        }
        let duty: SwitchDuty
        let stage: Stage
        let deadline: ControlDeadline?
        let awakeInterval: AwakeInterval?
        let bootID: String?
        let writer: ProcessIdentity?
    }
    enum Release: String, CaseIterable {
        case waitingForAC = "waiting-switch"
        case ended = "restored-switch"

        func receipt(for id: UUID) -> String { rawValue + "-" + id.uuidString }
    }
    enum SwitchEvidence {
        case absent
        case reserved(SwitchJournal)
        case possibleWrite(SwitchJournal)
        case handingBack(SwitchJournal)
        case completed(Release)
        case unknown(SwitchJournal?, Error?)

        /// A submitted withdrawal cannot enable again, even if the system
        /// observation and the lid decision are both outstanding.
        var requiresWriterFence: Bool {
            switch self {
            case .completed, .handingBack: false
            case .reserved, .possibleWrite, .unknown, .absent: true
            }
        }

        var requiresRestoration: Bool {
            switch self {
            case .possibleWrite, .handingBack, .unknown: true
            case .absent, .reserved, .completed: false
            }
        }

        var journal: SwitchJournal? {
            switch self {
            case .reserved(let record), .possibleWrite(let record), .handingBack(let record): record
            case .unknown(let record, _): record
            case .absent, .completed: nil
            }
        }

        var failure: Error? {
            if case .unknown(_, let failure) = self { return failure }
            return nil
        }
    }
    var directoryWasRemoved: Bool {
        var info = stat()
        return lstat(directory.path, &info) != 0 && errno == ENOENT
    }

    public convenience init() throws {
        let run = URL(fileURLWithPath: "/private/var/run", isDirectory: true)
        try self.init(
            directory: URL(fileURLWithPath: Configuration.stateDirectory), owner: 0,
            transactionLock: run.appendingPathComponent(Configuration.appID + ".state.lock"),
            activationLock: run.appendingPathComponent(Configuration.appID + ".activation.lock"))
    }

    convenience init(directory: URL, owner: uid_t, lockDirectory: URL? = nil) throws {
        let locks = lockDirectory ?? directory
        try self.init(
            directory: directory, owner: owner,
            transactionLock: locks.appendingPathComponent("state.lock"),
            activationLock: locks.appendingPathComponent("activation.lock"))
    }

    private init(directory: URL, owner: uid_t, transactionLock: URL, activationLock: URL) throws {
        self.directory = directory
        self.owner = owner
        self.transactionLock = transactionLock
        self.activationLock = activationLock
        if mkdir(directory.path, 0o700) != 0 && errno != EEXIST { throw ServiceError("无法创建状态目录。") }
        let fd = open(directory.path, O_DIRECTORY | O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        var info = stat()
        guard fd >= 0, fstat(fd, &info) == 0, info.st_uid == owner, info.st_mode & 0o077 == 0 else {
            if fd >= 0 { close(fd) }
            throw ServiceError("状态目录的所有者或权限不安全，已拒绝控制系统。")
        }
        let control = Self.openLock(transactionLock)
        guard control >= 0 else {
            close(fd)
            throw ServiceError("无法打开控制记录。")
        }
        directoryFD = fd
        controlFD = control
        try validate(control)
    }

    deinit {
        close(controlFD)
        close(directoryFD)
    }

    private static func openLock(_ location: URL) -> Int32 {
        open(location.path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0o600)
    }

    private nonisolated var isCurrentDirectory: Bool { matches(directoryFD, directory) }

    private nonisolated func matches(_ fd: Int32, _ location: URL) -> Bool {
        var opened = stat()
        var current = stat()
        return fstat(fd, &opened) == 0 && lstat(location.path, &current) == 0
            && opened.st_dev == current.st_dev && opened.st_ino == current.st_ino
            && opened.st_uid == owner && opened.st_mode & 0o077 == 0
    }

    func withLock<T>(timeout: TimeInterval = 2, _ operation: () throws -> T) throws -> T {
        // flock is per open file description and cannot detect reentry.
        guard !inTransaction else { throw StoreLockError.busy }
        let started = ContinuousTime.now()
        var acquired: TimeInterval?
        defer {
            let finished = ContinuousTime.now()
            if finished - started >= Configuration.slowOperation {
                let locked = acquired ?? finished
                log.notice(
                    "Slow transaction wait=\(locked - started, privacy: .public) hold=\(finished - locked, privacy: .public)"
                )
            }
        }
        try acquire(controlFD, timeout: timeout)
        acquired = ContinuousTime.now()
        defer {
            inTransaction = false
            _ = flock(controlFD, LOCK_UN)
        }
        guard matches(controlFD, transactionLock) else { throw ServiceError("控制记录已改变。") }
        inTransaction = true
        return try operation()
    }

    /// The independent watchdog cannot wait for the transaction owner.
    /// Serialize only the final lid decision on the pinned directory.
    func withLidDecision(_ operation: () throws -> Void) throws {
        guard flock(directoryFD, LOCK_EX | LOCK_NB) == 0 else {
            throw ServiceError("正在确认合盖休眠。")
        }
        defer { _ = flock(directoryFD, LOCK_UN) }
        try operation()
    }

    /// One volatile commit slot in the existing control lock. Only an approved
    /// in-memory proposal can consume it. Neither service replays it on startup.
    func commitEdit(_ id: UUID) throws {
        guard inTransaction else { throw ServiceError("修改需要持有控制锁。") }
        let committed = withUnsafeBytes(of: id.uuid) { bytes in
            // Recovery can read while the writer holds the lock. A short write
            // must never inherit a matching suffix from the previous edit.
            let last = bytes.count - 1
            var pending = ~bytes[last]
            guard pwrite(controlFD, &pending, 1, off_t(last)) == 1 else { return false }
            return pwrite(controlFD, bytes.baseAddress, bytes.count, 0) == bytes.count
        }
        guard committed else { throw failure("确认设置变更") }
    }

    func committedEdit(_ id: UUID) -> Bool {
        // An unused edit slot before a power receipt reads as zeroes.
        var bytes = id.uuid
        guard uuid_is_null(&bytes) == 0 else { return false }
        let count = withUnsafeMutableBytes(of: &bytes) { pread(controlFD, $0.baseAddress, $0.count, 0) }
        return count == MemoryLayout<uuid_t>.size && UUID(uuid: bytes) == id
    }

    /// One volatile slot after the legacy receipts. A partial, stale or
    /// missing value leaves the full durable write obligation in force.
    /// No progress value can discharge it or grant a new session.
    private enum Progress: UInt8 {
        case applied = 1
        case waiting, ended

        static let offset = StopEvidence.watchdog.offset + off_t(MemoryLayout<uuid_t>.size)
        static let size = 1 + MemoryLayout<TimeInterval>.size + SHA256.Digest.byteCount

        func receipt(for duty: SwitchDuty, at time: TimeInterval) -> Data {
            var data = Data([rawValue])
            withUnsafeBytes(of: time) { data.append(contentsOf: $0) }
            var digest = SHA256()
            digest.update(data: data)
            digest.update(data: Data(duty.generation.utf8))
            if let id = duty.activationID { withUnsafeBytes(of: id.uuid) { digest.update(bufferPointer: $0) } }
            data.append(contentsOf: digest.finalize())
            return data
        }
    }

    private func recordProgress(_ progress: Progress, for duty: SwitchDuty, at time: TimeInterval) -> Bool {
        guard duty.activationID != nil else { return false }
        let receipt = progress.receipt(for: duty, at: time)
        return receipt.withUnsafeBytes { pwrite(controlFD, $0.baseAddress, $0.count, Progress.offset) == $0.count }
    }

    func confirmActivation(_ duty: SwitchDuty) throws {
        guard inTransaction, recordProgress(.applied, for: duty, at: 0) else { throw failure("确认休眠设置") }
    }

    func noteReturnSubmission(_ duty: SwitchDuty, release: Release, at now: TimeInterval) -> Bool {
        recordProgress(release == .waitingForAC ? .waiting : .ended, for: duty, at: now)
    }

    nonisolated func progress(for duty: SwitchDuty) -> SwitchJournal.Stage {
        guard duty.activationID != nil else { return .writePending }
        var bytes = Data(count: Progress.size)
        let count = bytes.withUnsafeMutableBytes { pread(controlFD, $0.baseAddress, $0.count, Progress.offset) }
        guard count == bytes.count, let progress = Progress(rawValue: bytes[0]) else { return .writePending }
        let time = bytes.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 1, as: TimeInterval.self) }
        guard time.isFinite, time >= 0, progress.receipt(for: duty, at: time) == bytes else { return .writePending }
        switch progress {
        case .applied: return .applied
        case .waiting: return .returning(.waitingForAC, at: time)
        case .ended: return .returning(.ended, at: time)
        }
    }

    /// The watchdog keeps this descriptor until its last possible restoration write.
    func lockActivation(timeout: TimeInterval = 0) throws -> Int32 {
        let fd = Self.openLock(activationLock)
        guard fd >= 0 else { throw failure("打开状态锁") }
        do {
            try acquire(fd, timeout: timeout)
            return fd
        } catch {
            close(fd)
            throw error
        }
    }

    private func acquire(_ fd: Int32, timeout: TimeInterval) throws {
        try validate(fd)
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK || errno == EINTR else { throw failure("锁定状态") }
            guard ProcessInfo.processInfo.systemUptime < deadline else { throw StoreLockError.busy }
            Thread.sleep(forTimeInterval: 0.01)
        }
    }

    /// The journal records a recovery duty and its progress, never permission to run.
    func recoveryWriter(bootID: String) throws -> ProcessIdentity? {
        let journal = try switchJournal()
        return journal?.bootID == bootID ? journal?.writer : nil
    }
    // An unavailable diagnostic file must never become a control fault or a
    // reason to keep the services alive. Retain at most one unsaved cause.
    private var volatileStop: SessionStop?
    private let log = Logger(subsystem: Configuration.appID, category: "stop-history")

    private func diskStop() throws -> SessionStop? { try decode("last-stop.json") }

    // Independent observations may arrive after a different process has
    // started the restore. These slots have no bearing on power or permission.
    private enum StopEvidence: Int {
        case recoveryLoss, watchdog
        var offset: off_t {
            PowerFact.settled.offset + off_t(SHA256.Digest.byteCount + rawValue * MemoryLayout<uuid_t>.size)
        }
    }

    func noteRecoveryLoss(_ generation: String) { note(.recoveryLoss, generation) }
    func noteWatchdogTakeover(_ generation: String) { note(.watchdog, generation) }

    private func note(_ evidence: StopEvidence, _ generation: String) {
        guard let id = UUID(uuidString: generation) else { return }
        _ = withUnsafeBytes(of: id.uuid) { pwrite(controlFD, $0.baseAddress, $0.count, evidence.offset) }
    }

    private func diagnosticStop(_ stop: SessionStop) -> SessionStop {
        switch stop.reason {
        case .engineLost, .externalSetting, .waiting: break
        default: return stop
        }
        guard let id = UUID(uuidString: stop.generation) else { return stop }
        func recorded(_ evidence: StopEvidence) -> Bool {
            var bytes = id.uuid
            let count = withUnsafeMutableBytes(of: &bytes) {
                pread(controlFD, $0.baseAddress, $0.count, evidence.offset)
            }
            return count == MemoryLayout<uuid_t>.size && UUID(uuid: bytes) == id
        }
        // A writer that already revoked Recovery takes precedence over a
        // later watchdog fence. Neither can supersede a battery or heat veto.
        var diagnostic = stop
        if recorded(.recoveryLoss) {
            diagnostic.reason = .recoveryLost
        } else if recorded(.watchdog) {
            diagnostic.reason = .engineLost
        }
        if diagnostic.reason != stop.reason { diagnostic.observedReason = stop.reason }
        return diagnostic
    }

    func lastStop() -> SessionStop? {
        volatileStop ?? (try? diskStop())
    }

    func stopReason(for generation: String) -> StopReason? {
        if let saved = try? diskStop(), saved.generation == generation { return saved.reason }
        return volatileStop?.generation == generation ? volatileStop?.reason : nil
    }

    // Called under the same transaction lock, after attempting restoration.
    // No background retries: a delayed flush could overwrite a newer session.
    func recordStop(_ stop: SessionStop) {
        let first = volatileStop.flatMap { $0.generation == stop.generation ? $0 : nil } ?? diagnosticStop(stop)
        do {
            if try diskStop()?.generation != stop.generation {
                try write(encoder.encode(first), name: "last-stop.json")
            }
            volatileStop = nil
        } catch {
            if volatileStop?.generation != stop.generation {
                log.error("Stop history unavailable: \(error.localizedDescription, privacy: .public)")
            }
            volatileStop = first
        }
    }

    func ownership() throws -> String? {
        try switchDuty()?.generation
    }

    func switchDuty() throws -> SwitchDuty? {
        try switchJournal()?.duty
    }

    func switchJournal() throws -> SwitchJournal? {
        try readJournal(local: unsaved)
    }

    /// Optimistic observation of an already committed activation. The caller
    /// compares the exact duty again on ServiceActor. Only the locked API may
    /// authorize a transition or settle any evidence. Readers never use flock
    /// on the writer's open file description or access its mutable receipts.
    enum SwitchObservation: Sendable, Equatable {
        case clear
        case owned(SwitchDuty)
        case unsettled

        func confirms(_ duty: SwitchDuty?) -> Bool {
            self == (duty.map(Self.owned) ?? .clear)
        }
    }

    nonisolated func observeSwitch() -> SwitchObservation {
        guard matches(controlFD, transactionLock), isCurrentDirectory else { return .unsettled }
        do {
            guard let journal = try readJournal(local: [:]) else { return .clear }
            return journal.stage == .applied ? .owned(journal.duty) : .unsettled
        } catch { return .unsettled }
    }

    private nonisolated func readJournal(local: [PowerFact: SwitchDuty]) throws -> SwitchJournal? {
        try withFile("owned-switch") { fd in
            let bytes = try readBytes(fd)
            // A corrupt journal is a restoration duty, never a live permission.
            let record = try? JSONDecoder().decode(RecoveryRecord.self, from: bytes)
            let duty = record?.duty ?? SwitchDuty(generation: "invalid-marker", activationID: nil)
            let stage: SwitchJournal.Stage
            if record?.writeStage == .reserved {
                stage = .reserved
            } else {
                let returned = PowerFact.allCases.contains {
                    local[$0] == duty || recordedOnDisk($0, for: duty, journal: fd)
                }
                stage = returned ? .switchReturned : progress(for: duty)
            }
            return SwitchJournal(
                duty: duty, stage: stage, deadline: record?.deadline,
                awakeInterval: record?.awakeInterval, bootID: record?.bootID, writer: record?.engine)
        }
    }

    // The first 16 bytes hold the edit ID. Two independent digest slots
    // follow, so a delayed switch return cannot erase the lid decision.
    // Neither digest is an authority to start or release an activation.
    private enum PowerFact: String, CaseIterable {
        case returned, settled

        var attribute: String { Configuration.appID + ".power." + rawValue }
        var prefix: String { self == .returned ? "returned-switch-" : "settled-power-" }
        var offset: off_t {
            off_t(MemoryLayout<uuid_t>.size + (self == .returned ? 0 : SHA256.Digest.byteCount))
        }

        func proof(for duty: SwitchDuty, id: UUID) -> Data {
            Data(SHA256.hash(data: Data((prefix + id.uuidString + duty.generation).utf8)))
        }
    }

    private var unsaved: [PowerFact: SwitchDuty] = [:]

    func powerSettled(for duty: SwitchDuty) -> Bool { confirmed(.settled, for: duty) }
    func switchReturned(for duty: SwitchDuty) -> Bool {
        confirmed(.returned, for: duty) || confirmed(.settled, for: duty)
    }
    func recordSwitchReturn(_ duty: SwitchDuty) { record(.returned, for: duty) }

    // A worker without the transaction lock cannot retire the journal.
    // It must leave evidence for its successor before exiting.
    func sharePowerSettlement(for duty: SwitchDuty) throws {
        guard duty.activationID != nil else { return }
        if confirmed(.settled, for: duty, includingLocal: false) { return }
        guard record(.settled, for: duty) else { throw ServiceError("正在完成休眠恢复。") }
    }

    private func confirmed(
        _ fact: PowerFact, for duty: SwitchDuty, includingLocal: Bool = true
    ) -> Bool {
        guard duty.activationID != nil else { return false }
        if includingLocal, unsaved[fact] == duty { return true }
        return recordedOnDisk(fact, for: duty, journal: nil)
    }

    private nonisolated func recordedOnDisk(_ fact: PowerFact, for duty: SwitchDuty, journal: Int32?) -> Bool {
        guard let id = duty.activationID else { return false }
        let proof = fact.proof(for: duty, id: id)
        var bytes = Data(count: proof.count)
        func recorded(_ fd: Int32) -> Bool {
            let count = bytes.withUnsafeMutableBytes {
                fgetxattr(fd, fact.attribute, $0.baseAddress, $0.count, 0, 0)
            }
            return count == proof.count && bytes == proof
        }
        if let journal {
            if recorded(journal) { return true }
        } else {
            if (try? withFile("owned-switch", recorded)) == true { return true }
            // A peer can retire the journal after our first observation.
            // A cancelled reservation has no such attributes.
            for release in Release.allCases {
                if (try? withFile(release.receipt(for: id), recorded)) == true { return true }
            }
        }
        let count = bytes.withUnsafeMutableBytes { pread(controlFD, $0.baseAddress, $0.count, fact.offset) }
        if count == proof.count && bytes == proof { return true }
        // Earlier builds used separate JSON files.
        let receipt: [String: SwitchDuty]? = try? decode(fact.prefix + id.uuidString)
        return receipt == [fact.rawValue: duty]
    }

    @discardableResult
    private func record(_ fact: PowerFact, for duty: SwitchDuty) -> Bool {
        guard let id = duty.activationID else { return false }
        let proof = fact.proof(for: duty, id: id)
        do {
            // Never reopen by path between validating the activation and
            // marking it. The two independent facts travel with its inode.
            let saved = try withFile("owned-switch") { fd in
                let record = try JSONDecoder().decode(RecoveryRecord.self, from: readBytes(fd))
                guard record.duty == duty, record.writeStage != .reserved else { return false }
                let updated = proof.withUnsafeBytes {
                    fsetxattr(fd, fact.attribute, $0.baseAddress, $0.count, 0, 0)
                }
                guard updated == 0, fsync(fd) == 0 else { throw failure("确认恢复进度") }
                return isCurrentDirectory && matches(fd, directory.appendingPathComponent("owned-switch"))
            }
            guard saved == true else { throw ServiceError("恢复记录已改变。") }
            unsaved[fact] = nil
            // fault-point: store.receipt
            return true
        } catch {
            // Keep local evidence even if sharing it also fails. This is
            // a same-boot handoff, not a substitute for a durable receipt.
            let firstFailure = unsaved[fact] != duty
            unsaved[fact] = duty
            let shared = proof.withUnsafeBytes {
                pwrite(controlFD, $0.baseAddress, $0.count, fact.offset) == $0.count
            }
            if firstFailure {
                log.error(
                    "Power receipt unavailable, shared: \(shared): \(error.localizedDescription, privacy: .public)")
            }
            return shared
        }
    }

    @discardableResult
    func claim(_ lease: EngineLease, deadline: ControlDeadline? = nil) throws -> UUID {
        guard lease.engine == (try SystemIdentity.currentProcess()) else {
            throw ServiceError("恢复标记必须属于当前控制进程。")
        }
        guard try read("owned-switch") == nil else {
            throw ServiceError("上次运行尚未完成恢复，请稍后重试。")
        }
        let activationID = UUID()
        try write(
            encoder.encode(
                RecoveryRecord(
                    generation: lease.generation, bootID: lease.bootID, engine: lease.engine,
                    activationID: activationID, writeStage: .reserved, deadline: deadline, awakeInterval: .capture())),
            name: "owned-switch")
        ownershipWriteCount &+= 1
        return activationID
    }

    /// Call under the transaction lock immediately before submitting the operating system write.
    func beginWrite(_ duty: SwitchDuty) throws {
        guard var record: RecoveryRecord = try decode("owned-switch"),
            record.duty == duty, record.writeStage == .reserved
        else { throw ServiceError("休眠接管记录已失效。") }
        record.writeStage = .writePending
        try write(encoder.encode(record), name: "owned-switch", prepare: prepareProgress)
        // fault-point: store.write-durable
        ownershipWriteCount &+= 1
    }

    /// A known activation needs an exact record or an exact completion receipt.
    /// For an unlocked reader, read the receipt after the journal so a rename
    /// between the reads can settle the duty.
    func evidence(for duty: SwitchDuty? = nil) -> SwitchEvidence {
        var journal: SwitchJournal?
        var failure: Error?
        do { journal = try switchJournal() } catch { failure = error }
        if let duty {
            do {
                if let release = try completed(duty) { return .completed(release) }
            } catch {
                // An exact live journal is conclusive even if an unrelated
                // receipt cannot be read.
                if journal?.duty != duty { failure = failure ?? error }
            }
            guard journal?.duty == duty else { return .unknown(journal, failure) }
        }
        if let journal {
            guard journal.writer != nil else { return .unknown(journal, nil) }
            switch journal.stage {
            case .reserved: return .reserved(journal)
            case .writePending, .applied: return .possibleWrite(journal)
            case .returning, .switchReturned: return .handingBack(journal)
            }
        }
        return failure == nil ? .absent : .unknown(nil, failure)
    }
    func releaseOwnership() throws {
        try remove("owned-switch")
    }

    /// Commit cancellation of a reservation or completion of all power restoration.
    /// The receipt can discharge this activation, never authorize a write.
    func completeOwnership(_ release: Release, activationID: UUID) throws {
        guard
            renameat(directoryFD, "owned-switch", directoryFD, release.receipt(for: activationID)) == 0
        else { throw failure("确认休眠恢复") }
        try syncDirectory()
    }

    func completed(_ duty: SwitchDuty) throws -> Release? {
        guard let id = duty.activationID else { return nil }
        var readFailure: Error?
        // The two fixed names were used by older installed builds.
        for release in Release.allCases {
            for name in [release.receipt(for: id), release.rawValue] {
                do {
                    let record: RecoveryRecord? = try decode(name)
                    if record?.duty == duty { return release }
                } catch { readFailure = readFailure ?? error }
            }
        }
        if let readFailure { throw readFailure }
        return nil
    }

    /// The confirmed new guardian holds the activation lock. The last
    /// successful Recovery admission also replaces its prior observation.
    /// Cancelled reservations by themselves prove neither handoff.
    func discardSupersededReceipts() {
        guard isCurrentDirectory,
            let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path)
        else { return }
        let prefixes = Release.allCases.map { $0.rawValue + "-" } + PowerFact.allCases.map(\.prefix)
        for name in names {
            let exact = prefixes.contains { prefix in
                name.hasPrefix(prefix) && UUID(uuidString: String(name.dropFirst(prefix.count))) != nil
            }
            if exact || Release(rawValue: name) != nil { _ = unlinkat(directoryFD, name, 0) }
        }
    }

    private nonisolated func decode<T: Decodable>(_ name: String) throws -> T? {
        guard let data = try read(name) else { return nil }
        // Invalid metadata is never permission to run.
        return try? JSONDecoder().decode(T.self, from: data)
    }

    private nonisolated func read(_ name: String) throws -> Data? {
        try withFile(name, readBytes)
    }

    private nonisolated func withFile<T>(_ name: String, _ body: (Int32) throws -> T) throws -> T? {
        let fd = openat(directoryFD, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        if fd < 0 {
            if errno == ENOENT { return nil }
            throw failure("读取 \(name)")
        }
        defer { close(fd) }
        try validate(fd)
        return try body(fd)
    }

    private nonisolated func readBytes(_ fd: Int32) throws -> Data {
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_size >= 0, info.st_size <= 65536 else {
            throw ServiceError("状态文件大小异常。")
        }
        var data = Data(count: Int(info.st_size))
        try data.withUnsafeMutableBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let count = Darwin.read(fd, buffer.baseAddress!.advanced(by: offset), buffer.count - offset)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { throw failure("读取状态") }
                offset += count
            }
        }
        return data
    }

    private func prepareProgress(_ fd: Int32) throws {
        // Verify the storage contract before exposing a write intent.
        // Zeroes are not evidence of either operation.
        let empty = Data(count: SHA256.Digest.byteCount)
        for fact in PowerFact.allCases {
            let result = empty.withUnsafeBytes {
                fsetxattr(fd, fact.attribute, $0.baseAddress, $0.count, 0, XATTR_CREATE)
            }
            guard result == 0 else { throw failure("准备恢复记录") }
        }
    }

    private func write(_ data: Data, name: String, prepare: (Int32) throws -> Void = { _ in }) throws {
        guard isCurrentDirectory else { throw ServiceError("状态目录已改变。") }
        let temporary = ".\(UUID().uuidString).tmp"
        let fd = openat(directoryFD, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw failure("创建状态文件") }
        defer {
            close(fd)
            unlinkat(directoryFD, temporary, 0)
        }
        try data.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let count = Darwin.write(fd, buffer.baseAddress!.advanced(by: offset), buffer.count - offset)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { throw failure("写入状态") }
                offset += count
            }
        }
        try prepare(fd)
        guard fsync(fd) == 0, renameat(directoryFD, temporary, directoryFD, name) == 0 else {
            throw failure("保存状态")
        }
        try syncDirectory()
        guard isCurrentDirectory else { throw ServiceError("状态目录已改变。") }
    }

    private func remove(_ name: String) throws {
        if unlinkat(directoryFD, name, 0) == 0 {
            try syncDirectory()
        } else if errno != ENOENT {
            throw failure("清理状态")
        }
    }

    private func syncDirectory() throws {
        guard fsync(directoryFD) == 0 else { throw failure("同步状态目录") }
    }

    private nonisolated func validate(_ fd: Int32) throws {
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
            info.st_uid == owner, info.st_mode & 0o077 == 0, info.st_nlink == 1
        else {
            throw ServiceError("状态文件的所有者、类型或权限不安全。")
        }
    }
    private nonisolated func failure(_ action: String) -> ServiceError {
        ServiceError("\(action)失败（\(errno)）。")
    }
}

package enum StoreLockError: LocalizedError {
    case busy
    package var errorDescription: String? { "后台状态锁超时，保护服务将检查失联的控制服务。" }
}
