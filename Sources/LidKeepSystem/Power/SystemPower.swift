import Darwin
import Foundation
import IOKit
import IOKit.ps
import IOKit.pwr_mgt
import LidKeepCore

@ServiceActor
protocol SleepRestoring: AnyObject {
    var observationDeadline: TimeInterval { get }
    var queuedClose: TimeInterval? { get }
    func sample() -> PowerSample
    func readSleepDisabled() -> Bool?
    func restoreSleep() throws
    func allowsControl(since interval: AwakeInterval?) -> Bool
    func prepareLidSleep() throws -> PreparedLidSleep?
    func refreshSample() -> PowerSample
}

/// Only Engine receives this capability. Recovery dependencies expose the
/// narrower SleepRestoring interface, which cannot express an enabling write.
@ServiceActor
protocol KeepAwakeApplying: SleepRestoring {
    /// Invoke beforeWrite exactly once after preflight, before any enabling system write.
    func enableKeepAwake(beforeWrite: () throws -> Void) throws
    func observeSleepSetting(after delay: TimeInterval, _ reply: @escaping @ServiceActor @Sendable (Bool?) -> Void)
}

extension SleepRestoring {
    var observationDeadline: TimeInterval { .infinity }
    var queuedClose: TimeInterval? { nil }
    var allowsControl: Bool { allowsControl(since: nil) }
    func allowsControl(since interval: AwakeInterval?) -> Bool { interval?.hasEnded() != true }
    func refreshSample() -> PowerSample { sample() }
    public func sampleWithCurrentSleepSetting() -> PowerSample {
        var value = sample()
        value.sleepDisabled = readSleepDisabled()
        return value
    }
}

/// The App can verify cleanup. It cannot initiate a second, unjournaled
/// sleep on a lost reply or infer ownership from a disabled flag alone.
public protocol ApplicationPowerSource: AnyObject {
    func sample() -> PowerSample
    func readSleepDisabled() -> Bool?
}

/// Both fields come from the *same* internal battery record. The aggregate
/// IOPSGetProvidingPowerSourceType can return AC even when its query fails.
struct BatteryReading: Equatable {
    let onAC: Bool
    let percent: Int

    static func current() -> Self? {
        guard let snapshot = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
            let sources = IOPSCopyPowerSourcesList(snapshot)?.takeRetainedValue() as? [CFTypeRef]
        else { return nil }
        var records: [[String: Any]] = []
        for source in sources {
            guard
                let record = IOPSGetPowerSourceDescription(snapshot, source)?.takeUnretainedValue() as? [String: Any]
            else { return nil }
            records.append(record)
        }
        return Self(records)
    }

    init?(_ records: [[String: Any]]) {
        var internalBattery: [String: Any]?
        for record in records {
            let kind = record[kIOPSTypeKey] as? String
            if kind == kIOPSUPSType, record[kIOPSPowerSourceStateKey] as? String == kIOPSBatteryPowerValue {
                return nil  // A discharging UPS is not unlimited external power.
            }
            guard kind == kIOPSInternalBatteryType else { continue }
            guard let present = record[kIOPSIsPresentKey] as? NSNumber, CFGetTypeID(present) == CFBooleanGetTypeID()
            else { return nil }
            guard present.boolValue else { continue }
            guard internalBattery == nil else { return nil }
            internalBattery = record
        }
        guard let battery = internalBattery,
            let state = battery[kIOPSPowerSourceStateKey] as? String,
            state == kIOPSACPowerValue || state == kIOPSBatteryPowerValue,
            let current = Self.capacity(battery[kIOPSCurrentCapacityKey]),
            let maximum = Self.capacity(battery[kIOPSMaxCapacityKey]),
            maximum > 0, (0...maximum).contains(current)
        else { return nil }
        onAC = state == kIOPSACPowerValue
        percent = current * 100 / maximum
    }

    private static func capacity(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFNumberGetTypeID(),
            let capacity = Int32(exactly: number)
        else { return nil }
        return Int(capacity)
    }
}

/// Own the connection from preflight to submission. Dropping a superseded
/// decision or losing the nonblocking lock also closes the connection.
struct PreparedLidSleep: ~Copyable {
    private let recheck: () throws -> Bool
    private let submit: () throws -> Void
    private let close: () -> Void

    init(recheck: @escaping () throws -> Bool, submit: @escaping () throws -> Void, close: @escaping () -> Void) {
        self.recheck = recheck
        self.submit = submit
        self.close = close
    }

    func perform(whileCurrent current: () -> Bool) throws {
        guard current(), try recheck(), current() else { return }
        try submit()
    }

    deinit { close() }
}

/// A sleep request is unconditional once sent. Opening the connection can
/// block, so both observations must allow it, especially the one after open.
struct LidSleepRequest {
    let snapshot: () -> NSDictionary?
    let connect: () -> io_connect_t
    let close: (io_connect_t) -> kern_return_t
    let assertions: () -> LidSleepAssertions
    let submit: (io_connect_t) -> IOReturn

    func prepare() throws -> PreparedLidSleep? {
        guard try isRequired() else { return nil }
        let connection = connect()
        guard connection != 0 else { throw ServiceError("无法请求合盖休眠，保护服务会继续尝试。") }
        // Query powerd only after opening the connection. A fresh registry
        // snapshot and the awake-interval check still precede the actual call.
        return PreparedLidSleep(
            recheck: {
                guard case .observed(let owners) = assertions() else {
                    throw ServiceError("暂时无法确认其他应用的合盖请求。")
                }
                guard owners.isEmpty else { return false }
                return try isRequired()
            },
            submit: {
                let result = submit(connection)
                guard result == kIOReturnSuccess else {
                    throw ServiceError("合盖休眠请求失败（\(result)），保护服务会继续尝试。")
                }
            },
            close: { _ = close(connection) })
    }

    private func isRequired() throws -> Bool {
        // One registry table per decision. Never assemble an affirmative
        // answer from a closed lid and a policy read at different times.
        let values = snapshot()
        guard let disabled = registryFlag(values?["SleepDisabled"]) else {
            throw ServiceError("暂时无法确认休眠设置。")
        }
        // This duty starts after handoff. A new override now owns the decision.
        if disabled { return false }
        guard let closed = registryFlag(values?["AppleClamshellState"]) else {
            throw ServiceError("无法确认合盖状态，保护服务会继续尝试恢复。")
        }
        guard closed else { return false }
        guard let allowed = registryFlag(values?["AppleClamshellCausesSleep"]) else {
            throw ServiceError("无法确认合盖策略，保护服务会继续尝试恢复。")
        }
        return allowed
    }
}

private func registryFlag(_ value: Any?) -> Bool? {
    guard let flag = value as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID() else { return nil }
    return flag.boolValue
}

public final class SystemPower: ApplicationPowerSource {
    private typealias SettingWriter = @convention(c) (CFString, CFTypeRef) -> IOReturn
    @ServiceActor private lazy var sleepSetting = GlobalSleepSetting(
        restorePreference: { try Self.writeGlobalSleepPreference(false, using: Self.settingWriter()) },
        fallbackRestore: { try Self.runPMSet(["-a", "disablesleep", "0"]) })

    public init() {}

    public func sample() -> PowerSample {
        let battery = BatteryReading.current()
        let pressure = ThermalPressure(rawValue: ProcessInfo.processInfo.thermalState.rawValue) ?? .critical
        return PowerSample(
            onAC: battery?.onAC ?? false, batteryPercent: battery?.percent,
            lidClosed: Self.lidClosed(),
            sleepDisabled: Self.flag("SleepDisabled"), thermal: pressure)
    }

    public func readSleepDisabled() -> Bool? { Self.flag("SleepDisabled") }

    /// A display-only action must check the lid again without sampling the battery or thermal system.
    package static func lidClosed() -> Bool? { flag("AppleClamshellState") }

    private static func withRoot<T>(_ read: (io_service_t) -> T?) -> T? {
        let root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard root != 0 else { return nil }
        defer { IOObjectRelease(root) }
        return read(root)
    }

    private static func flag(_ key: String) -> Bool? {
        withRoot { root in
            let value = IORegistryEntryCreateCFProperty(root, key as CFString, kCFAllocatorDefault, 0)
            return registryFlag(value?.takeRetainedValue())
        }
    }

    private static func rootProperties() -> NSDictionary? {
        withRoot { root in
            var table: Unmanaged<CFMutableDictionary>?
            guard IORegistryEntryCreateCFProperties(root, &table, kCFAllocatorDefault, 0) == kIOReturnSuccess
            else { return nil }
            return table?.takeRetainedValue() as NSDictionary?
        }
    }

    @ServiceActor func restoreSleep() throws { try sleepSetting.restore() }

    @ServiceActor func enableKeepAwake(beforeWrite: () throws -> Void) throws {
        let writer = try Self.settingWriter()
        guard readSleepDisabled() == false, Self.flag("AppleClamshellState") != nil else {
            throw ServiceError("无法确认休眠设置，未开启合盖运行。")
        }
        try beforeWrite()
        try Self.writeGlobalSleepPreference(true, using: writer)
        // fault-point: setting.submitted
    }

    @ServiceActor private lazy var settingReader = ServiceReadLane("sleep-setting")

    @ServiceActor func observeSleepSetting(
        after delay: TimeInterval, _ reply: @escaping @ServiceActor @Sendable (Bool?) -> Void
    ) {
        ServiceActor.queue.asyncAfter(deadline: .now() + delay) { [settingReader] in
            ServiceActor.assumeIsolated {
                if !settingReader.submit({ Self.flag("SleepDisabled") }, complete: reply) { reply(nil) }
            }
        }
    }

    private static func settingWriter() throws -> SettingWriter {
        guard geteuid() == 0,
            let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "IOPMSetSystemPowerSetting")
        else {
            throw ServiceError("此系统无法使用后台休眠控制。")
        }
        return unsafeBitCast(symbol, to: SettingWriter.self)
    }

    private static func writeGlobalSleepPreference(_ enabled: Bool, using writer: SettingWriter) throws {
        let result = writer("SleepDisabled" as CFString, enabled ? kCFBooleanTrue : kCFBooleanFalse)
        guard result == kIOReturnSuccess else { throw ServiceError("休眠设置失败（\(result)）。") }
    }

    func prepareLidSleep() throws -> PreparedLidSleep? {
        // Restoration already checked the switch. An open lid can only veto.
        // A retiring daemon must finish any remaining request synchronously.
        guard Self.flag("AppleClamshellState") != false else { return nil }
        return try LidSleepRequest(
            snapshot: Self.rootProperties,
            connect: { IOPMFindPowerManagement(mach_port_t(MACH_PORT_NULL)) },
            close: IOServiceClose, assertions: LidSleepAssertions.current, submit: IOPMSleepSystem
        ).prepare()
    }

    private static func runPMSet(_ arguments: [String]) throws {
        guard geteuid() == 0 else { throw ServiceError("休眠控制需要系统批准的后台服务。") }
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
        task.arguments = arguments
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        try task.run()
        let end = ProcessInfo.processInfo.systemUptime + 2
        while task.isRunning && ProcessInfo.processInfo.systemUptime < end { Thread.sleep(forTimeInterval: 0.02) }
        if task.isRunning {
            task.terminate()
            Thread.sleep(forTimeInterval: 0.05)
            if task.isRunning { kill(task.processIdentifier, SIGKILL) }
            throw ServiceError("pmset 响应超时。")
        }
        guard task.terminationStatus == 0 else { throw ServiceError("pmset 返回错误 \(task.terminationStatus)。") }
    }
}

// Native reads have no mutable cache. The same adapter serves the narrow App
// interface and the actor-isolated privileged power interface.
extension SystemPower: KeepAwakeApplying {}
