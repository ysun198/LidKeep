// SPDX-FileCopyrightText: 2026 LidKeep contributors
// SPDX-License-Identifier: GPL-3.0-only

import Darwin
import Foundation
import LidKeepCore
import OSLog

@ServiceActor
protocol SessionGuarding: AnyObject {
    var isRunning: Bool { get }
    func confirmReady(_ completion: @escaping @ServiceActor @Sendable (Result<Void, Error>) -> Void)
    func renew(until: TimeInterval) throws
    /// The activation's restoration must be confirmed before cancelling this duty.
    func disarm() throws
}

/// Session-scoped pipe watchdog. No service registration, hardware polling or disk heartbeat.
@ServiceActor
public final class SessionGuardian: SessionGuarding {
    private enum Phase { case starting, ready, closed }
    private enum Message: UInt8 {
        case ready = 82
        case renew = 85
        case disarm = 68
    }
    private enum ChannelFailure: LocalizedError {
        case timeout, closed
        case unexpectedReply(UInt8)
        case systemCall(String, Int32)

        var errorDescription: String? {
            switch self {
            case .timeout: "confirmation deadline elapsed"
            case .closed: "pipe closed"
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
    private let readyBy: TimeInterval
    private var phase = Phase.starting
    var isRunning: Bool { phase == .ready && task.isRunning }

    init(_ permit: SessionProtection) throws {
        readyBy = permit.readyBy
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
            guard ContinuousTime.now() < readyBy else { throw ChannelFailure.timeout }
            try task.run()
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
        DispatchQueue.global(qos: .userInitiated).async { [self, readyBy] in
            let result = Result {
                defer { close(fd) }
                let byte = try Self.readByte(from: fd, before: readyBy)
                guard byte == Message.ready.rawValue else { throw ChannelFailure.unexpectedReply(byte) }
            }
            ServiceActor.enqueue { [self] in
                guard phase == .starting else { return }
                switch result {
                case .success:
                    phase = .ready
                    completion(.success(()))
                case .failure(let error):
                    Self.logger.error("Watchdog readiness failed: \(error.localizedDescription, privacy: .public)")
                    completion(.failure(ServiceError(Self.startUnavailable)))
                }
            }
        }
    }

    func renew(until deadline: TimeInterval) throws {
        guard isRunning, deadline.isFinite else { throw ServiceError("独立保护已结束。") }
        var bits = deadline.bitPattern.littleEndian
        var data = Data([Message.renew.rawValue])
        withUnsafeBytes(of: &bits) { data.append(contentsOf: $0) }
        let written = data.withUnsafeBytes {
            Darwin.write(commands.fileHandleForWriting.fileDescriptor, $0.baseAddress, $0.count)
        }
        guard written == data.count else { throw ServiceError("独立保护连接已结束。") }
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
        var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        while true {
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
            var byte: UInt8 = 0
            let count = read(fd, &byte, 1)
            if count < 0 && errno == EINTR { continue }
            guard count >= 0 else { throw ChannelFailure.systemCall("read", errno) }
            guard count == 1 else { throw ChannelFailure.closed }
            guard ContinuousTime.now() < deadline else { throw ChannelFailure.timeout }
            return byte
        }
    }

    deinit { try? commands.fileHandleForWriting.close() }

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
            guard permit.readyBy > now, permit.readyBy <= now + Configuration.recoveryRequestTimeout,
                permit.readyBy <= permit.expiresAt, permit.expiresAt <= now + Configuration.engineTimeout + 0.5
            else { throw ChannelFailure.timeout }
            let store = try RootStore()
            let activationLock = try store.lockActivation(timeout: max(0, permit.readyBy - ContinuousTime.now()))
            defer { close(activationLock) }
            let duty = RootStore.SwitchDuty(generation: permit.generation, activationID: permit.activationID)
            guard getppid() == parent, case .reserved = store.evidence(for: duty) else {
                throw ServiceError("watchdog reservation no longer current")
            }
            guard ContinuousTime.now() < permit.readyBy else { throw ChannelFailure.timeout }
            var ready = Message.ready.rawValue
            guard write(STDOUT_FILENO, &ready, 1) == 1 else {
                throw ChannelFailure.systemCall("write readiness", errno)
            }
            let power: any SleepRestoring = SystemPower()
            var deadline = permit.expiresAt
            while let byte = try? readByte(from: STDIN_FILENO, before: deadline), let command = Message(rawValue: byte)
            {
                if command == .disarm,
                    !store.evidence(for: duty).requiresRestoration || power.readSleepDisabled() == false
                {
                    exit(0)
                }
                guard command == .renew else { break }
                var payload: UInt64 = 0
                guard read(STDIN_FILENO, &payload, 8) == 8 else { break }
                let incoming = Double(bitPattern: UInt64(littleEndian: payload))
                guard
                    let renewed = SessionProtection.renewedDeadline(
                        incoming, replacing: deadline, at: ContinuousTime.now())
                else { break }
                deadline = renewed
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
