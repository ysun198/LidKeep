import CoreGraphics
import Darwin
import Foundation
import IOKit
import LidKeepSystem
import Synchronization

enum ConsoleLock: Sendable {
    // Unknown lock state is distinct from unverified ownership.
    case locked, unlocked, unknown, unavailable, notOwner
}

enum DisplayPower: Sendable {
    case awake, asleep, unknown

    /// A non-built-in output can be a physical panel or a virtual surface.
    /// A global sleep notification cannot prove that an individual display is off.
    static func resolve(builtInAwake: Bool, otherAwake: Bool, sleptSinceClose: Bool) -> Self {
        if builtInAwake { return .awake }
        if otherAwake { return sleptSinceClose ? .unknown : .awake }
        return .asleep
    }
}

/// Only the foreground user's GUI can request a lock. The power daemons have no
/// access to these operations. Nothing here can request system sleep or unlock.
protocol LidLockDesktop: Sendable {
    var available: Bool { get }
    func lidClosed() -> Bool?
    func console() -> ConsoleLock
    func lock()
    func displays(since close: TimeInterval) -> DisplayPower
    func idleDisplays() -> Bool
}

final class NativeLidLock: LidLockDesktop {
    private let lastDisplaySleep = Mutex<TimeInterval?>(nil)

    func displaySleepChanged(_ asleep: Bool) {
        lastDisplaySleep.withLock { $0 = asleep ? ContinuousTime.now() : nil }
    }

    // Keep the system image loaded for the lifetime of its function pointer.
    // No keyboard synthesis, credentials, user scripts or accessibility grants.
    private typealias Lock = @convention(c) () -> Void
    private static let request: Lock? = {
        guard
            let image = dlopen(
                "/System/Library/PrivateFrameworks/login.framework/Versions/Current/login",
                RTLD_LOCAL | RTLD_LAZY),
            let symbol = dlsym(image, "SACLockScreenImmediate")
        else { return nil }
        return unsafeBitCast(symbol, to: Lock.self)
    }()

    var available: Bool { Self.request != nil }

    func lidClosed() -> Bool? { SystemPower.lidClosed() }

    func console() -> ConsoleLock {
        guard let uid = SystemIdentity.consoleUID() else { return .unavailable }
        guard uid == getuid() else { return .notOwner }
        guard let session = CGSessionCopyCurrentDictionary() as NSDictionary?,
            let active = session[kCGSessionOnConsoleKey as NSString] as? Bool,
            let owner = session[kCGSessionUserIDKey as NSString] as? UInt32
        else { return .unavailable }
        guard active && owner == uid else { return .notOwner }

        // These two observations can be temporarily absent, especially during a transition.
        // Being on the console, a dark panel and a successful call are not proof of a lock.
        let sessionLocked = session["CGSSessionScreenIsLocked"] as? Bool
        let root = IORegistryGetRootEntry(kIOMainPortDefault)
        guard root != 0 else { return Self.lockState(session: sessionLocked, console: nil) }
        defer { IOObjectRelease(root) }
        let locked =
            IORegistryEntryCreateCFProperty(root, "IOConsoleLocked" as CFString, nil, 0)?
            .takeRetainedValue() as? Bool
        return Self.lockState(session: sessionLocked, console: locked)
    }

    static func lockState(session: Bool?, console: Bool?) -> ConsoleLock {
        if let session, let console, session != console { return .unknown }
        switch session ?? console {
        case true?: return .locked
        case false?: return .unlocked
        case nil: return .unknown
        }
    }

    func lock() { Self.request?() }

    func displays(since close: TimeInterval) -> DisplayPower {
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &count) == .success, count > 0 else { return .unknown }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        var actual: UInt32 = 0
        guard CGGetOnlineDisplayList(count, &ids, &actual) == .success, actual == count else { return .unknown }
        var builtInAwake = false
        var otherAwake = false
        for id in ids {
            guard CGDisplayIsOnline(id) != 0 else { return .unknown }
            if CGDisplayIsAsleep(id) != 0 { continue }
            if CGDisplayIsBuiltin(id) != 0 {
                builtInAwake = true
            } else {
                otherAwake = true
            }
        }
        return .resolve(
            builtInAwake: builtInAwake, otherAwake: otherAwake,
            sleptSinceClose: lastDisplaySleep.withLock { ($0 ?? -.infinity) >= close })
    }

    func idleDisplays() -> Bool {
        // One unprivileged, display-only request. Do not rewrite idle timers, brightness or sleep policy.
        let request = Process()
        request.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
        request.arguments = ["displaysleepnow"]
        request.standardInput = FileHandle.nullDevice
        request.standardOutput = FileHandle.nullDevice
        request.standardError = FileHandle.nullDevice
        do {
            try request.run()
            return true
        } catch {
            return false
        }
    }
}
