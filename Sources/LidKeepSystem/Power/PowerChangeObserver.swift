import Foundation
import IOKit
import IOKit.ps
import IOKit.pwr_mgt
import LidKeepCore
import Synchronization
import SystemConfiguration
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
        var console: SCDynamicStore?
        var notificationTokens: [Int32] = []
        var thermalObserver: NSObjectProtocol?
        var powerPort: IONotificationPortRef?
        var rootPort: io_connect_t = 0
        var notifier: io_object_t = 0
        var clamshellNotifier: io_object_t = 0
    }

    /// Capture the first unresolved event before entering the service queue.
    /// A burst must not push back the first physical close or restart its budget.
    package struct Change: Sendable {
        var first: TimeInterval
        package var closedAt: TimeInterval?
    }

    package final class Signals: Sendable {
        private struct State {
            var pending: Change?
            var closed = false
        }
        private let state = Mutex(State())
        package init() {}

        package func receive(at now: TimeInterval, closed: Bool? = nil) -> Bool {
            state.withLock {
                let enqueue = $0.pending == nil
                if now < ($0.pending?.first ?? .infinity) {
                    $0.pending = Change(first: now, closedAt: $0.pending?.closedAt)
                }
                if let closed {
                    if !$0.closed && closed && $0.pending?.closedAt == nil { $0.pending?.closedAt = now }
                    $0.closed = closed
                }
                return enqueue
            }
        }

        package func take() -> Change? {
            state.withLock { state in
                defer { state.pending = nil }
                return state.pending
            }
        }

        var deadline: TimeInterval {
            state.withLock { ($0.pending?.first ?? .infinity) + Configuration.powerObservationTimeout }
        }

        var queuedClose: TimeInterval? { state.withLock { $0.pending?.closedAt } }
    }
    // IOKit owns an opaque pointer, never the observer. Retain this weak
    // target until the callback queue has drained after deregistration.
    private final class Target: Sendable {
        private struct Reference: Sendable { weak var observer: PowerChangeObserver? }
        private let reference = Mutex(Reference())
        var observer: PowerChangeObserver? {
            get { reference.withLock { $0.observer } }
            set { reference.withLock { $0.observer = newValue } }
        }
    }
    private let target = Target()
    private let notifications = DispatchQueue(label: "LidKeep.power-notifications", qos: .userInitiated)
    private let registrations = Mutex(Registrations())
    private let queue: DispatchQueue
    private let sleepGate: SleepGate
    private let signals: Signals
    private let action: @Sendable (Change) -> Void
    private let reset: @Sendable () -> Void
    private let lidChanged: (@Sendable (Bool) -> Void)?

    package init(
        queue: DispatchQueue, sleepGate: SleepGate = SleepGate(), signals: Signals = Signals(),
        monitorConsole: Bool = false, action: @escaping @Sendable (Change) -> Void,
        reset: @escaping @Sendable () -> Void = {},
        lidChanged: (@Sendable (Bool) -> Void)? = nil
    ) throws {
        self.queue = queue
        self.sleepGate = sleepGate
        self.signals = signals
        self.action = action
        self.reset = reset
        self.lidChanged = lidChanged
        target.observer = self
        try registrations.withLock { state in
            if monitorConsole {
                var context = SCDynamicStoreContext(
                    version: 0, info: Unmanaged.passUnretained(target).toOpaque(),
                    retain: nil, release: nil, copyDescription: nil)
                let key = SCDynamicStoreKeyCreateConsoleUser(nil)
                guard
                    let store = SCDynamicStoreCreate(
                        nil, Configuration.engineID as CFString,
                        { _, _, info in
                            guard let info else { return }
                            Unmanaged<Target>.fromOpaque(info).takeUnretainedValue().observer?.changed()
                        }, &context),
                    SCDynamicStoreSetNotificationKeys(store, [key] as CFArray, nil),
                    SCDynamicStoreSetDispatchQueue(store, notifications)
                else { throw ServiceError("无法接收用户切换通知。") }
                state.console = store
            }
            // Foundation requires accessing this property before registering.
            _ = ProcessInfo.processInfo.thermalState
            // IOPowerSources.h documents this notify key for both remaining
            // charge and supply changes. Own and cancel each registration directly.
            for name in [kIOPSNotifyTimeRemaining, "com.apple.system.powermanagement.prefschange"] {
                var token: Int32 = -1
                let status = notify_register_dispatch(name, &token, notifications) { [weak self] _ in self?.changed() }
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
                Unmanaged.passUnretained(target).toOpaque(), &powerPort,
                { context, _, message, argument in
                    guard let context else { return }
                    guard let observer = Unmanaged<Target>.fromOpaque(context).takeUnretainedValue().observer else {
                        return
                    }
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
                            observer.changed()
                        }
                    default: break
                    }
                }, &notifier)
            state.rootPort = rootPort
            state.powerPort = powerPort
            state.notifier = notifier
            guard rootPort != 0, let powerPort else {
                throw ServiceError("无法接收系统唤醒通知，未开启合盖运行。")
            }
            let root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
            guard root != 0 else { throw ServiceError("无法接收合盖状态变化。") }
            defer { IOObjectRelease(root) }
            // kIOPMMessageClamshellStateChange = iokit_family_msg(PM, 0x100).
            var clamshellNotifier: io_object_t = 0
            let interestResult = IOServiceAddInterestNotification(
                powerPort, root, kIOGeneralInterest,
                { context, _, message, argument in
                    guard message == 0xe003_4100, let context else { return }
                    guard let observer = Unmanaged<Target>.fromOpaque(context).takeUnretainedValue().observer else {
                        return
                    }
                    // Physical edges must reach the lock coordinator before coalescing.
                    let now = ContinuousTime.now()
                    let closed = PowerChangeObserver.clamshellClosed(bits: UInt(bitPattern: argument))
                    observer.lidChanged?(closed)
                    observer.changed(at: now, closed: closed)
                }, Unmanaged.passUnretained(target).toOpaque(), &clamshellNotifier)
            state.clamshellNotifier = clamshellNotifier
            guard interestResult == kIOReturnSuccess else {
                throw ServiceError("无法接收合盖状态变化。")
            }
            // Do not deliver the sleep gate on the possibly blocked service or UI queue.
            IONotificationPortSetDispatchQueue(powerPort, notifications)
        }
    }

    static func clamshellClosed(bits: UInt) -> Bool { bits & 1 != 0 }

    private func changed(at now: TimeInterval = ContinuousTime.now(), closed: Bool? = nil) {
        guard signals.receive(at: now, closed: closed) else { return }
        queue.async { [weak self] in
            guard let self, let change = self.signals.take() else { return }
            self.action(change)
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
        if let console = state.console { SCDynamicStoreSetDispatchQueue(console, nil) }
        for token in state.notificationTokens { notify_cancel(token) }
        if let observer = state.thermalObserver { NotificationCenter.default.removeObserver(observer) }
        if state.notifier != 0 { IODeregisterForSystemPower(&state.notifier) }
        if state.clamshellNotifier != 0 { IOObjectRelease(state.clamshellNotifier) }
        if state.rootPort != 0 { IOServiceClose(state.rootPort) }
        if let port = state.powerPort {
            IONotificationPortSetDispatchQueue(port, nil)
            IONotificationPortDestroy(port)
        }
        notifications.async { [target] in withExtendedLifetime(target) {} }
    }
}
