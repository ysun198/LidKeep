import AppKit
import LidKeepSystem

enum SleepController: Hashable {
    case application(String)
    case service(String)

    var name: String {
        switch self {
        case .application(let name), .service(let name): name
        }
    }
}

enum SleepConflict: Equatable {
    case controllers([SleepController])
    case externalSetting, lowBattery, thermal
    case retry

    static func assess(desktop: Self?, ownsSleepSetting: Bool = false, sleepDisabled: @autoclosure () -> Bool?) -> Self?
    {
        if let desktop { return desktop }
        guard !ownsSleepSetting else { return nil }
        switch sleepDisabled() {
        case true?: return .externalSetting
        case false?: return nil
        case nil: return .retry
        }
    }

    var names: [String] {
        guard case .controllers(let controllers) = self else { return [] }
        return controllers.map(\.name)
    }

    var action: String {
        switch self {
        case .retry: return "请稍后重试。"
        case .externalSetting: return "请先恢复系统休眠。"
        case .lowBattery: return "请接上电源后再开启。"
        case .thermal: return "请等 Mac 降温后再开启。"
        case .controllers(let controllers):
            guard !controllers.isEmpty else { return Self.retry.action }
            var apps: [String] = []
            var services: [String] = []
            for controller in controllers {
                switch controller {
                case .application(let name): apps.append(name)
                case .service(let name): services.append(name)
                }
            }
            let steps = [Self.phrase("退出", apps), Self.phrase("停用", services)].compactMap { $0 }
            return "请先\(steps.joined(separator: "，并"))。"
        }
    }

    private static func displayName(_ name: String) -> String {
        name.count > 32 ? String(name.prefix(31)) + "…" : name
    }

    private static func phrase(_ verb: String, _ names: [String]) -> String? {
        guard !names.isEmpty else { return nil }
        let listed = names.prefix(3).map(displayName).joined(separator: "、")
        return "\(verb) \(listed)" + (names.count > 3 ? " 等应用" : "")
    }
}

enum DesktopCompatibility {
    // These programs can change a switch set by somebody else even with no current IOPM assertion.
    // The corresponding upstream code and observed versions are recorded in ARCHITECTURE.md.
    static let recurringApplications = ["com.netease.uuremote": "UU 远程", "com.aboudjem.Sleepless": "Sleepless"]
    private static let daemonLabel = "com.macminimode.daemon"
    private static let daemonPath = "/Library/PrivilegedHelperTools/macmini-moded"

    static func observesLaunch(of identifier: String) -> Bool {
        recurringApplications[identifier] != nil || identifier == "com.macminimode.menubar"
    }

    static func recurringWriters(runningIDs: Set<String>, daemonRunning: Bool) -> [SleepController] {
        var result = runningIDs.compactMap { recurringApplications[$0] }.sorted().map(SleepController.application)
        if daemonRunning { result.append(.service("Mac mini Mode")) }
        return result
    }

    /// A known writer can veto immediately, even while an earlier daemon
    /// inspection is blocked. A grant needs both observations to be clear.
    private static let daemonReader = DispatchQueue(label: "LidKeep.desktop-writer", qos: .userInitiated)

    @MainActor static func allowsControl(
        appRunning: () -> Bool = {
            recurringApplications.keys.contains { id in
                NSRunningApplication.runningApplications(withBundleIdentifier: id).contains { !$0.isTerminated }
            }
        },
        daemonRunning: @escaping @Sendable () -> Bool = { macMiniModeDaemonRunning() }
    ) async -> Bool {
        guard !appRunning() else { return false }
        let running = await withCheckedContinuation { result in
            daemonReader.async { result.resume(returning: daemonRunning()) }
        }
        return !running && !appRunning()
    }

    static func recurringWriters(in apps: [NSRunningApplication] = NSWorkspace.shared.runningApplications)
        -> [SleepController]
    {
        let runningIDs = Set(apps.lazy.filter { !$0.isTerminated }.compactMap(\.bundleIdentifier))
        return recurringWriters(runningIDs: runningIDs, daemonRunning: macMiniModeDaemonRunning())
    }

    // Explicit start and diagnostics can also name the current powerd owners.
    // Snapshot applications before reading powerd so a replacement process reusing a PID is not named.
    static func conflict(
        in apps: [NSRunningApplication] = NSWorkspace.shared.runningApplications,
        assertions: LidSleepAssertions = .current()
    ) -> SleepConflict? {
        return conflict(writers: recurringWriters(in: apps), assertions: assertions) { pid in
            guard let app = apps.first(where: { $0.processIdentifier == pid }), !app.isTerminated,
                app.activationPolicy != .prohibited, let url = app.bundleURL, url.pathExtension == "app",
                !url.path.hasPrefix("/System/Library/"), let name = app.localizedName
            else { return nil }
            return (app.bundleIdentifier, name)
        }
    }

    static func conflict(
        writers: [SleepController], assertions: LidSleepAssertions,
        application: (pid_t) -> (identifier: String?, name: String)?
    ) -> SleepConflict? {
        switch assertions {
        case .unavailable: return writers.isEmpty ? .retry : .controllers(writers)
        case .observed(let owners):
            let names = owners.compactMap { pid -> String? in
                guard let app = application(pid) else { return nil }
                if let id = app.identifier, let known = recurringApplications[id] { return known }
                let name = app.name.components(
                    separatedBy: CharacterSet.whitespacesAndNewlines.union(.controlCharacters)
                )
                .filter { !$0.isEmpty }.joined(separator: " ")
                return name.isEmpty ? nil : name
            }
            let additional = Set(names).subtracting(writers.map(\.name)).sorted()
            let controllers = writers + additional.map(SleepController.application)
            if !controllers.isEmpty { return .controllers(controllers) }
            return owners.isEmpty ? nil : .retry
        }
    }

    private static func macMiniModeDaemonRunning() -> Bool {
        let definition = URL(fileURLWithPath: "/Library/LaunchDaemons/\(daemonLabel).plist")
        guard let data = try? Data(contentsOf: definition),
            let job = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
            runsMacMiniModeController(job)
        else { return false }
        return SystemIdentity.containsProcess(at: [daemonPath], accepting: SystemIdentity.isSystemDaemon) == true
    }

    static func runsMacMiniModeController(_ job: [String: Any]) -> Bool {
        guard job["Label"] as? String == daemonLabel, job["ProgramArguments"] as? [String] == [daemonPath]
        else { return false }
        return job["Program"] == nil || job["Program"] as? String == daemonPath
    }
}
