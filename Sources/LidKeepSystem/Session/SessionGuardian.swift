import Darwin
import Foundation
import LidKeepCore
import OSLog

@ServiceActor
protocol SessionGuarding: AnyObject {
    var isRunning: Bool { get }
    func confirmReady(_ completion: @escaping @ServiceActor @Sendable (Result<Void, Error>) -> Void)
    func renew(_ deadlines: SessionProtection.Deadlines) throws
    /// The activation's restoration must be confirmed before cancelling this duty.
    func disarm() throws
}

/// Session-scoped pipe watchdog. No service registration, hardware polling or disk heartbeat.
@ServiceActor
public final class SessionGuardian: SessionGuarding {
    private enum Phase { case starting, ready, closed }
    enum Message: UInt8 {
        case ready = 82
        case renew = 85
        case disarm = 68
    }
    private enum ChannelFailure: LocalizedError {
        case timeout, closed, invalidRenewal, unsafeDisarm
        case unexpectedReply(UInt8)
        case systemCall(String, Int32)

        var errorDescription: String? {
            switch self {
            case .timeout: "watchdog deadline elapsed"
            case .closed: "pipe closed"
            case .invalidRenewal: "invalid watchdog renewal"
            case .unsafeDisarm: "unconfirmed restoration"
            case .unexpectedReply(let value): "unexpected reply byte \(value)"
            case .systemCall(let operation, let code): "\(operation) failed (\(code))"
            }
        }
    }

    private static let logger = Logger(subsystem: Configuration.appID, category: "session-guardian")
    private static let startUnavailable = "保护服务尚未准备好，请稍后重试。"
    private static let maximumPermitSize = 2048
    private let task = Process()
    private let commands = Pipe()
    private let replies = Pipe()
    private let startupDeadline: TimeInterval
    private var deadlines: SessionProtection.Deadlines
    private var phase = Phase.starting
    var isRunning: Bool { phase == .ready && task.isRunning }

    init(_ permit: SessionProtection) throws {
        startupDeadline = permit.startupDeadline
        deadlines = permit.deadlines
        signal(SIGPIPE, SIG_IGN)
        task.executableURL = Bundle.main.executableURL
        task.arguments = ["--session-guardian"]
        task.standardInput = commands
        task.standardOutput = replies
        task.standardError = FileHandle.nullDevice
        do {
            for handle in [
                commands.fileHandleForReading, commands.fileHandleForWriting,
                replies.fileHandleForReading, replies.fileHandleForWriting,
            ] {
                let fd = handle.fileDescriptor
                let flags = fcntl(fd, F_GETFD)
                guard flags >= 0, fcntl(fd, F_SETFD, flags | FD_CLOEXEC) == 0 else {
                    throw ChannelFailure.systemCall("fcntl(FD_CLOEXEC)", errno)
                }
            }
            try Self.setNonblocking(commands.fileHandleForWriting.fileDescriptor)
            let data = try JSONEncoder().encode(permit)
            guard data.count <= Self.maximumPermitSize else { throw ServiceError("watchdog permit is too large") }
            // Queue the complete permit before the child can read. Once spawned,
            // its channel belongs to the caller even while readiness is pending.
            try commands.fileHandleForWriting.write(contentsOf: data)
            guard ContinuousTime.now() < startupDeadline else { throw ChannelFailure.timeout }
        } catch {
            Self.logger.error("Watchdog launch failed: \(error.localizedDescription, privacy: .public)")
            throw ServiceError(Self.startUnavailable)
        }
    }

    func confirmReady(_ completion: @escaping @ServiceActor @Sendable (Result<Void, Error>) -> Void) {
        // Own the worker's descriptor independently of cancellation on ServiceActor.
        let fd = fcntl(replies.fileHandleForReading.fileDescriptor, F_DUPFD_CLOEXEC, 0)
        guard fd >= 0 else {
            completion(.failure(ServiceError(Self.startUnavailable)))
            return
        }
        // Process.run itself can block during executable validation. The actor
        // must still accept cancellation, power events and the original expiry.
        let started = ContinuousTime.now()
        DispatchQueue.global(qos: .userInitiated).async { [self, task, startupDeadline] in
            var stage = "launch"
            var authenticated: TimeInterval?
            let result = Result {
                defer { close(fd) }
                guard ContinuousTime.now() < startupDeadline else { throw ChannelFailure.timeout }
                try task.run()
                stage = "authentication"
                let bindBy = try Self.readBindingDeadline(from: fd, before: startupDeadline)
                authenticated = ContinuousTime.now()
                stage = "binding"
                let byte = try Self.readByte(from: fd, before: bindBy)
                guard byte == Message.ready.rawValue else { throw ChannelFailure.unexpectedReply(byte) }
                return bindBy
            }
            let received = ContinuousTime.now()
            ServiceActor.enqueue { [self, stage, authenticated] in
                guard phase == .starting else { return }
                let now = ContinuousTime.now()
                let cold = (authenticated ?? received) - started
                let binding = received - (authenticated ?? received)
                do {
                    let bindBy = try result.get()
                    guard now < bindBy, task.isRunning else { throw ChannelFailure.timeout }
                } catch {
                    Self.logger.error(
                        "Watchdog readiness failed stage=\(stage, privacy: .public) cold=\(cold, privacy: .public) binding=\(binding, privacy: .public) queue=\(now - received, privacy: .public) remaining=\(startupDeadline - now, privacy: .public) error=\(error.localizedDescription, privacy: .public)"
                    )
                    completion(.failure(ServiceError(Self.startUnavailable)))
                    return
                }
                phase = .ready
                completion(.success(()))
                Self.logger.notice(
                    "Watchdog ready cold=\(cold, privacy: .public) binding=\(binding, privacy: .public) queue=\(now - received, privacy: .public) remaining=\(startupDeadline - now, privacy: .public)"
                )
            }
        }
    }

    /// The first frame is the child's absolute binding deadline, in the same
    /// little-endian format as renewals. A delayed reader cannot reset it.
    nonisolated static func readBindingDeadline(from fd: Int32, before limit: TimeInterval) throws -> TimeInterval {
        var bits: UInt64 = 0
        try withUnsafeMutableBytes(of: &bits) { try readFrame($0, from: fd, before: limit) }
        let deadline = Double(bitPattern: UInt64(littleEndian: bits))
        let now = ContinuousTime.now()
        guard deadline > now, deadline <= limit, deadline <= now + Configuration.watchdogBindingTimeout else {
            throw ChannelFailure.timeout
        }
        return deadline
    }

    func renew(_ proposal: SessionProtection.Deadlines) throws {
        let now = ContinuousTime.now()
        let running = isRunning
        guard running, let next = deadlines.accepting(proposal, at: now) else {
            Self.logger.error(
                "Watchdog renewal rejected running=\(running) oldRemaining=\(self.deadlines.renewBefore - now, privacy: .public) proposed=\(proposal.renewBefore - now, privacy: .public)"
            )
            throw ServiceError("独立保护已结束。")
        }
        let data = Self.renewalMessage(next)
        let written = data.withUnsafeBytes {
            Darwin.write(commands.fileHandleForWriting.fileDescriptor, $0.baseAddress, $0.count)
        }
        guard written == data.count else {
            let code = errno
            Self.logger.error(
                "Watchdog write failed bytes=\(written, privacy: .public) errno=\(code, privacy: .public)")
            throw ServiceError("独立保护连接已结束。")
        }
        let elapsed = ContinuousTime.now() - now
        if elapsed >= 0.25 {
            Self.logger.notice("Slow watchdog write seconds=\(elapsed, privacy: .public)")
        }
        deadlines = next
    }

    // One atomic pipe write per renewal. Disarm still needs only a byte.
    static func renewalMessage(_ deadlines: SessionProtection.Deadlines) -> Data {
        var data = Data([Message.renew.rawValue])
        for deadline in [deadlines.renewBefore, deadlines.restoreBy] {
            withUnsafeBytes(of: deadline.bitPattern.littleEndian) { data.append(contentsOf: $0) }
        }
        return data
    }

    private static func readRenewal(from fd: Int32) -> SessionProtection.Deadlines? {
        var words = (UInt64(0), UInt64(0))
        let complete = withUnsafeMutableBytes(of: &words) { bytes in
            var count: Int
            repeat { count = read(fd, bytes.baseAddress, bytes.count) } while count < 0 && errno == EINTR
            return count == bytes.count
        }
        guard complete else { return nil }
        return .init(
            renewBefore: Double(bitPattern: UInt64(littleEndian: words.0)),
            restoreBy: Double(bitPattern: UInt64(littleEndian: words.1)))
    }

    func disarm() throws {
        guard phase != .closed else { return }
        let ready = isRunning
        defer {
            phase = .closed
            try? commands.fileHandleForWriting.close()
        }
        guard ready else { return }
        var command = Message.disarm.rawValue
        guard write(commands.fileHandleForWriting.fileDescriptor, &command, 1) == 1 else {
            throw ServiceError("独立保护连接已结束。")
        }
        // The exact receipt and the activation lock cover handoff without a reply.
    }

    private static func setNonblocking(_ fd: Int32) throws {
        let flags = fcntl(fd, F_GETFL)
        guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else {
            throw ChannelFailure.systemCall("fcntl(O_NONBLOCK)", errno)
        }
    }

    private nonisolated static func readByte(from fd: Int32, before deadline: TimeInterval) throws -> UInt8 {
        var byte: UInt8 = 0
        try withUnsafeMutableBytes(of: &byte) { try readFrame($0, from: fd, before: deadline) }
        return byte
    }

    private nonisolated static func readFrame(
        _ bytes: UnsafeMutableRawBufferPointer, from fd: Int32, before deadline: TimeInterval
    ) throws {
        var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        var offset = 0
        while offset < bytes.count {
            let remaining = deadline - ContinuousTime.now()
            guard remaining > 0 else { throw ChannelFailure.timeout }
            let milliseconds = Int32(min(Double(Int32.max), ceil(remaining * 1000)))
            descriptor.revents = 0
            let result = poll(&descriptor, 1, milliseconds)
            if result < 0 && errno == EINTR { continue }
            guard result >= 0 else { throw ChannelFailure.systemCall("poll", errno) }
            guard result > 0, ContinuousTime.now() < deadline else { throw ChannelFailure.timeout }
            guard descriptor.revents & Int16(POLLIN | POLLHUP) != 0 else {
                throw ChannelFailure.systemCall("pipe events", Int32(descriptor.revents))
            }
            let count = read(fd, bytes.baseAddress?.advanced(by: offset), bytes.count - offset)
            if count < 0 && errno == EINTR { continue }
            guard count >= 0 else { throw ChannelFailure.systemCall("read", errno) }
            guard count > 0 else { throw ChannelFailure.closed }
            guard ContinuousTime.now() < deadline else { throw ChannelFailure.timeout }
            offset += count
        }
    }

    deinit { try? commands.fileHandleForWriting.close() }

    /// Only an independently confirmed disarm can return normally. The caller
    /// retains the restoration duty on timeout, malformed data or pipe closure.
    static func waitForDisarm(
        from fd: Int32, deadlines: inout SessionProtection.Deadlines, mayDisarm: () -> Bool
    ) throws {
        while true {
            let byte = try readByte(from: fd, before: deadlines.restoreBy)
            switch Message(rawValue: byte) {
            case .disarm:
                guard mayDisarm() else { throw ChannelFailure.unsafeDisarm }
                return
            case .renew:
                guard let next = readRenewal(from: fd) else { throw ChannelFailure.invalidRenewal }
                let received = ContinuousTime.now()
                // Late renewals cannot extend the window. A disarm already
                // in the pipe can still confirm cleanup during grace.
                if received >= deadlines.renewBefore {
                    let overdue = received - deadlines.renewBefore
                    logger.error("Late watchdog delivery overdue=\(overdue, privacy: .public)")
                    continue
                }
                guard let renewed = deadlines.accepting(next, at: received) else {
                    throw ChannelFailure.invalidRenewal
                }
                deadlines = renewed
            case .ready, nil: throw ChannelFailure.unexpectedReply(byte)
            }
        }
    }

    /// The writer has been fenced and the activation lock is still held. This
    /// path can restore even when the other service holds the transaction lock.
    static func restoreUntilConfirmed(
        _ restoration: SleepRestoration, duty: RootStore.SwitchDuty,
        retry: () -> Void = { Thread.sleep(forTimeInterval: Configuration.recoveryRetryInterval) },
        firstFailure: (Error) -> Void = { _ in }
    ) {
        var reportedFailure = false
        while true {
            do {
                try restoration.restorePower(for: duty)
                return
            } catch {
                if !reportedFailure {
                    firstFailure(error)
                    reportedFailure = true
                }
                retry()
            }
        }
    }

    public static func runIfRequested() {
        guard CommandLine.arguments.dropFirst().first == "--session-guardian" else { return }
        signal(SIGPIPE, SIG_IGN)
        signal(SIGTERM, SIG_IGN)
        signal(SIGINT, SIG_IGN)
        do {
            guard geteuid() == 0, CommandLine.arguments.count == 2, setsid() != -1 || getpgrp() == getpid() else {
                throw ServiceError("invalid watchdog invocation")
            }
            let parent = getppid()
            guard parent > 1, let executable = SystemIdentity.executableURL(pid: parent),
                executable.resolvingSymlinksInPath().path == Bundle.main.executableURL?.resolvingSymlinksInPath().path
            else { throw ServiceError("watchdog parent path mismatch") }
            // The parent queued the permit before spawn, so there is no separate read timeout.
            try setNonblocking(STDIN_FILENO)
            var data = [UInt8](repeating: 0, count: maximumPermitSize)
            var length: Int
            repeat { length = read(STDIN_FILENO, &data, data.count) } while length < 0 && errno == EINTR
            if length < 0 { throw ChannelFailure.systemCall("read permit", errno) }
            guard length > 0 else { throw ChannelFailure.closed }
            let permit = try JSONDecoder().decode(SessionProtection.self, from: Data(data.prefix(length)))
            guard permit.engine.pid == parent,
                try SystemIdentity.matchesRunningCode(identity: permit.engine, identifier: Configuration.engineID),
                permit.bootID == (try SystemIdentity.bootID())
            else { throw ServiceError("watchdog permit identity mismatch") }
            let now = ContinuousTime.now()
            guard let bindBy = permit.bindingDeadline(at: now),
                var deadlines = permit.deadlines.validated(at: now)
            else { throw ChannelFailure.timeout }
            let sent = withUnsafeBytes(of: bindBy.bitPattern.littleEndian) {
                write(STDOUT_FILENO, $0.baseAddress, $0.count)
            }
            guard sent == MemoryLayout<UInt64>.size else { throw ChannelFailure.closed }
            let store = try RootStore()
            let activationLock = try store.lockActivation(timeout: max(0, bindBy - ContinuousTime.now()))
            defer { close(activationLock) }
            let duty = RootStore.SwitchDuty(generation: permit.generation, activationID: permit.activationID)
            guard getppid() == parent, case .reserved = store.evidence(for: duty) else {
                throw ServiceError("watchdog reservation no longer current")
            }
            guard ContinuousTime.now() < bindBy else { throw ChannelFailure.timeout }
            var ready = Message.ready.rawValue
            guard write(STDOUT_FILENO, &ready, 1) == 1 else {
                throw ChannelFailure.systemCall("write readiness", errno)
            }
            let power: any SleepRestoring = SystemPower()
            do {
                try waitForDisarm(from: STDIN_FILENO, deadlines: &deadlines) {
                    !store.evidence(for: duty).requiresRestoration || power.readSleepDisabled() == false
                }
                exit(0)
            } catch {
                let now = ContinuousTime.now()
                logger.notice(
                    "Watchdog takeover: \(error.localizedDescription, privacy: .public) renewOverdue=\(now - deadlines.renewBefore, privacy: .public) restoreOverdue=\(now - deadlines.restoreBy, privacy: .public)"
                )
            }
            // The receipt closes this activation even if the disarm message
            // never arrives. The lock still excludes the next activation.
            if case .completed = store.evidence(for: duty) { exit(0) }
            // Fence the exact parent process instance before clearing the flag.
            // This relationship survives App rename/unlink and prevents PID reuse.
            if getppid() == parent {
                // The initial parent relationship authenticates the capability;
                // audit-token signalling keeps both signals bound to that same
                // process incarnation even if another restorer kills it first.
                while true {
                    do {
                        try SystemIdentity.signal(permit.engine, SIGSTOP)
                        try SystemIdentity.signal(permit.engine, SIGKILL)
                        break
                    } catch { Thread.sleep(forTimeInterval: Configuration.recoveryRetryInterval) }
                }
            }
            if store.evidence(for: duty).requiresRestoration {
                restoreUntilConfirmed(
                    SleepRestoration(store: store, power: power, bootID: permit.bootID), duty: duty,
                    firstFailure: { error in
                        logger.error(
                            "Independent restoration will retry: \(error.localizedDescription, privacy: .public)")
                    })
                logger.notice("Session watchdog restored global sleep.")
            }
            exit(0)
        } catch {
            logger.error("Watchdog startup failed: \(error.localizedDescription, privacy: .public)")
            exit(1)
        }
    }
}
