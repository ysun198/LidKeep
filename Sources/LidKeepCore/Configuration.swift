import Foundation

public enum Configuration {
    // Every shipped executable lives in the same App bundle, including the launchd workers.
    public static let version =
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        ?? "开发构建"
    public static let buildNumber = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
    public static let protocolVersion = 6
    public static let appID = "com.ysun.lidkeep"
    public static let signingTeamID = "FU7NG39K5N"
    public static let engineID = appID + ".engine"
    public static let recoveryID = appID + ".recovery"
    public static let installedAppPath = "/Applications/LidKeep.app"
    public static let heartbeatInterval: TimeInterval = 4
    public static let engineRequestTimeout: TimeInterval = 8
    public static let recoveryRequestTimeout: TimeInterval = 2
    package static let watchdogBindingTimeout: TimeInterval = 2
    // Admission is bounded independently. An active probe becomes slow at
    // two seconds but cannot outlive the last confirmed five-second proof.
    public static let recoverySchedulingMargin: TimeInterval = 1
    public static let powerSanityInterval: TimeInterval = 30
    public static let recoveryRetryInterval: TimeInterval = 2
    public static let clientTimeout: TimeInterval = 20
    public static let engineTimeout: TimeInterval = 8
    // Engine and Recovery handle the deadline first. The watchdog allows a
    // short dispatch margin for orderly restoration before fencing Engine.
    public static let sessionStopGrace: TimeInterval = 0.25
    public static let recoveryTimeout: TimeInterval = 5
    public static let maximumTimedMinutes = 24 * 60
    public static let batteryCutoff = 20
    public static let stateDirectory = "/Library/Application Support/LidKeep"
}

public enum KeepMode: String, Codable, CaseIterable, Sendable {
    case paused, automatic, timed
}

public enum ThermalPressure: Int, Codable, Sendable {
    case nominal = 0
    case fair, serious, critical
}

public enum StopReason: String, CaseIterable, Codable, Sendable {
    case paused, lowBattery, powerUnavailable, thermal, timerExpired
    case clientLost, engineLost, recoveryLost, conflictingTool, externalSetting, waiting, systemStateUnknown,
        systemSleep
}
