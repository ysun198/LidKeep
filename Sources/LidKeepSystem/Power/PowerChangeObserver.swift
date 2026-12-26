import Foundation
import IOKit
import IOKit.ps
import IOKit.pwr_mgt
import Synchronization
import notify

/// Each privileged service independently receives power, thermal, preferences
/// and wake events. Registration failure must not silently leave a live override.
public final class PowerChangeObserver: Sendable {
    /// A request belongs to the awake interval in which the sender issued it.
    public final class SleepGate: Sendable {
        private enum State {
            case awake(since: TimeInterval)
            case transitioning(UUID)
        }
        private let state = Mutex<State>(.awake(since: 0))
        public init() {}
        public var allowsControl: Bool {
            state.withLock {
                if case .awake = $0 { return true }
                return false
            }
        }

        public func admits(issuedAt: TimeInterval) -> Bool {
            state.withLock {
                if case .awake(let since) = $0 { return issuedAt >= since }
                return false
            }
        }

        @discardableResult
        func suspend() -> UUID {
            state.withLock {
                let id = UUID()
                $0 = .transitioning(id)
                return id
            }
        }

        func resume(after id: UUID, now: TimeInterval = ContinuousTime.now()) {
            state.withLock {
                if case .transitioning(let current) = $0, current == id { $0 = .awake(since: now) }
            }
        }
    }
    private struct Registrations {
        var notificationTokens: [Int32] = []
        var thermalObserver: NSObjectProtocol?
        var powerPort: IONotificationPortRef?
        var rootPort: io_connect_t = 0
        var notifier: io_object_t = 0
        var clamshellNotifier: io_object_t = 0
        var queued = false
    }
    private let registrations = Mutex(Registrations())
    private let queue: DispatchQueue
    private let sleepGate: SleepGate
    private let action: @Sendable () -> Void
    private let reset: @Sendable () -> Void
    private let lidChanged: (@MainActor @Sendable (Bool) -> Void)?

    public init(
        queue: DispatchQueue, sleepGate: SleepGate = SleepGate(), action: @escaping @Sendable () -> Void,
        reset: @escaping @Sendable () -> Void = {},
        lidChanged: (@MainActor @Sendable (Bool) -> Void)? = nil
    ) throws {
        self.queue = queue
        self.sleepGate = sleepGate
        self.action = action
        self.reset = reset
        self.lidChanged = lidChanged
        try registrations.withLock { state in
            // Foundation requires accessing this property before registering.
            _ = ProcessInfo.processInfo.thermalState
            // IOPowerSources.h documents this notify key for both remaining
            // charge and supply changes. Own and cancel each registration directly.
            for name in [kIOPSNotifyTimeRemaining, "com.apple.system.powermanagement.prefschange"] {
                var token: Int32 = -1
                let status = notify_register_dispatch(name, &token, queue) { [weak self] _ in self?.changed() }
                guard status == NOTIFY_STATUS_OK else { throw ServiceError("无法接收电源变化。") }
                state.notificationTokens.append(token)
            }
            let thermalObserver = NotificationCenter.default.addObserver(
                forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: nil
            ) { [weak self] _ in self?.changed() }
            state.thermalObserver = thermalObserver
            var powerPort: IONotificationPortRef?
            var notifier: io_object_t = 0
            let rootPort = IORegisterForSystemPower(
                Unmanaged.passUnretained(self).toOpaque(), &powerPort,
                { context, _, message, argument in
                    guard let context else { return }
                    let observer = Unmanaged<PowerChangeObserver>.fromOpaque(context).takeUnretainedValue()
                    switch message {
                    // IOMessage.h: iokit_common_msg(0x270/0x280/0x300).
                    // These function-like C macros are not imported by Swift.
                    case 0xe000_0270:
                        IOAllowPowerChange(observer.registrations.withLock { $0.rootPort }, Int(bitPattern: argument))
                    case 0xe000_0280:
                        // Do not block the main run loop or cancel forced sleep. Revoke
                        // the session on the control queue before acknowledging sleep.
                        let token = Int(bitPattern: argument)
                        let port = observer.registrations.withLock { $0.rootPort }
                        observer.sleepGate.suspend()
                        observer.queue.async {
                            observer.reset()
                            IOAllowPowerChange(port, token)
                        }
                    case 0xe000_0300:
                        let transition = observer.sleepGate.suspend()
                        observer.queue.async {
                            observer.reset()
                            observer.sleepGate.resume(after: transition)
                            observer.action()
                        }
                    default: break
                    }
                }, &notifier)
            state.rootPort = rootPort
            state.powerPort = powerPort
            state.notifier = notifier
            guard rootPort != 0, let powerPort,
                let runLoopSource = IONotificationPortGetRunLoopSource(powerPort)?.takeUnretainedValue()
            else {
                throw ServiceError("无法接收系统唤醒通知，未开启合盖运行。")
            }
            CFRunLoopAddSource(CFRunLoopGetMain(), runLoopSource, .commonModes)
            let root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
            guard root != 0 else { throw ServiceError("无法接收合盖状态变化。") }
            defer { IOObjectRelease(root) }
            // kIOPMMessageClamshellStateChange = iokit_family_msg(PM, 0x100).
            var clamshellNotifier: io_object_t = 0
            let interestResult = IOServiceAddInterestNotification(
                powerPort, root, kIOGeneralInterest,
                { context, _, message, argument in
                    guard message == 0xe003_4100, let context else { return }
                    let observer = Unmanaged<PowerChangeObserver>.fromOpaque(context).takeUnretainedValue()
                    // This port is serviced on the main run loop. Preserve each physical edge before
                    // coalescing general refreshes. Bit 1 can change without the lid moving.
                    if let deliver = observer.lidChanged {
                        let closed = PowerChangeObserver.clamshellClosed(bits: UInt(bitPattern: argument))
                        MainActor.assumeIsolated { deliver(closed) }
                    }
                    observer.changed()
                }, Unmanaged.passUnretained(self).toOpaque(), &clamshellNotifier)
            state.clamshellNotifier = clamshellNotifier
            guard interestResult == kIOReturnSuccess else {
                throw ServiceError("无法接收合盖状态变化。")
            }
        }
    }

    static func clamshellClosed(bits: UInt) -> Bool { bits & 1 != 0 }

    private func changed() {
        let shouldQueue = registrations.withLock { state in
            guard !state.queued else { return false }
            state.queued = true
            return true
        }
        guard shouldQueue else { return }
        queue.async { [weak self] in
            guard let self else { return }
            self.registrations.withLock { $0.queued = false }
            self.action()
        }
    }

    deinit {
        // Callbacks cannot retain the observer. Move all handles out of the
        // lock before deregistration; native teardown may wait for a callback.
        var state = registrations.withLock { state in
            let saved = state
            state = Registrations()
            return saved
        }
        for token in state.notificationTokens { notify_cancel(token) }
        if let observer = state.thermalObserver { NotificationCenter.default.removeObserver(observer) }
        if state.notifier != 0 { IODeregisterForSystemPower(&state.notifier) }
        if state.clamshellNotifier != 0 { IOObjectRelease(state.clamshellNotifier) }
        if state.rootPort != 0 { IOServiceClose(state.rootPort) }
        if let port = state.powerPort {
            if let source = IONotificationPortGetRunLoopSource(port)?.takeUnretainedValue() {
                CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            }
            IONotificationPortDestroy(port)
        }
    }
}
