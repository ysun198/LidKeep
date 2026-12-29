import Darwin
import Foundation
import LidKeepCore
import LightweightCodeRequirements
import Security
import SystemConfiguration

public enum SystemIdentity {
    public static func containsProcess(at paths: Set<String>, accepting: (pid_t) -> Bool = { _ in true }) -> Bool? {
        let count = proc_listallpids(nil, 0)
        guard count > 0 else { return nil }
        var pids = [pid_t](repeating: 0, count: Int(count) + 64)
        let actual = pids.withUnsafeMutableBytes { proc_listallpids($0.baseAddress, Int32($0.count)) }
        guard actual >= 0 else { return nil }
        for pid in pids.prefix(Int(actual)) where pid > 1 {
            if let path = executablePath(read: { proc_pidpath(pid, $0, $1) }), paths.contains(path), accepting(pid) {
                return true
            }
        }
        return false
    }

    static func executableURL(pid: pid_t) -> URL? {
        executablePath { proc_pidpath(pid, $0, $1) }.map { URL(fileURLWithPath: $0) }
    }

    static func executableURL(identity: ProcessIdentity) throws -> URL? {
        var token = try nativeToken(identity)
        var failure: Int32 = 0
        let path = executablePath { buffer, size in
            let result = proc_pidpath_audittoken(&token, buffer, size)
            if result == 0 { failure = errno }
            return result
        }
        if let path { return URL(fileURLWithPath: path) }
        if failure == ESRCH { return nil }
        throw ServiceError("无法确认原控制进程的位置（\(failure)）。")
    }

    private static func executablePath(read: (UnsafeMutableRawPointer, UInt32) -> Int32) -> String? {
        // PROC_PIDPATHINFO_MAXSIZE in sys/proc_info.h.
        var bytes = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let result = bytes.withUnsafeMutableBytes { read($0.baseAddress!, UInt32($0.count)) }
        guard result > 0 else { return nil }
        return String(decoding: bytes.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    public static func isSystemDaemon(_ pid: pid_t) -> Bool {
        var info = proc_bsdshortinfo()
        let size = Int32(MemoryLayout.size(ofValue: info))
        return proc_pidinfo(pid, PROC_PIDT_SHORTBSDINFO, 0, &info, size) == size && info.pbsi_uid == 0
            && info.pbsi_ppid == 1
    }

    public static func bootID() throws -> String {
        var length = 0
        guard sysctlbyname("kern.bootsessionuuid", nil, &length, nil, 0) == 0, length > 1 else {
            throw ServiceError("无法读取启动会话，已拒绝开启常驻。")
        }
        var bytes = [CChar](repeating: 0, count: length)
        guard sysctlbyname("kern.bootsessionuuid", &bytes, &length, nil, 0) == 0 else {
            throw ServiceError("无法读取启动会话。")
        }
        return String(decoding: bytes.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    public static func consoleUID() -> UInt32? {
        var uid: uid_t = 0
        var gid: gid_t = 0
        guard let name = SCDynamicStoreCopyConsoleUser(nil, &uid, &gid),
            name as String != "loginwindow", uid != 0, uid != UInt32.max
        else { return nil }
        return uid
    }

    /// Verify the running executable before it opens IPC or touches persisted state.
    public static func requirePublisher(identifier: String) throws {
        let rule = try compileRequirement(requirementText(identifier: identifier, team: Configuration.signingTeamID))
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
            SecCodeCheckValidity(code, [], rule) == errSecSuccess
        else {
            throw ServiceError("LidKeep 签名校验失败。请重新安装。")
        }
    }

    public static func currentProcess() throws -> ProcessIdentity {
        guard let token = auditToken(of: mach_task_self_) else { throw ServiceError("无法读取控制进程身份。") }
        return ProcessIdentity(pid: getpid(), auditToken: withUnsafeBytes(of: token) { Data($0) })
    }

    private static func auditToken(of task: mach_port_t) -> audit_token_t? {
        var token = audit_token_t()
        let size = MemoryLayout<audit_token_t>.size / MemoryLayout<integer_t>.size
        var count = mach_msg_type_number_t(size)
        let result = withUnsafeMutablePointer(to: &token) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: size) {
                task_info(task, task_flavor_t(TASK_AUDIT_TOKEN), $0, &count)
            }
        }
        return result == KERN_SUCCESS && count == size ? token : nil
    }

    static func nativeToken(_ identity: ProcessIdentity) throws -> audit_token_t {
        var token = audit_token_t()
        guard identity.pid > 1, identity.auditToken.count == MemoryLayout<audit_token_t>.size else {
            throw ServiceError("控制进程身份无效。")
        }
        _ = withUnsafeMutableBytes(of: &token) { identity.auditToken.copyBytes(to: $0) }
        guard audit_token_to_pid(token) == identity.pid, audit_token_to_pidversion(token) != 0 else {
            throw ServiceError("控制进程身份与审计令牌不符。")
        }
        return token
    }

    public static func isWellFormed(_ identity: ProcessIdentity) -> Bool { (try? nativeToken(identity)) != nil }

    /// The kernel checks pidversion while resolving the process reference.
    /// A reused PID cannot redirect a validated stop/kill to another process.
    static func signal(_ identity: ProcessIdentity, _ signal: Int32) throws {
        var token = try nativeToken(identity)
        // Unlike kill(2), libproc returns an errno value directly.
        let result = proc_signal_with_audittoken(&token, signal)
        guard result == 0 || result == ESRCH else {
            throw ServiceError("无法围止控制进程（\(result)）。")
        }
    }

    public static func matchesRunningCode(
        identity: ProcessIdentity, identifier: String, team: String = Configuration.signingTeamID
    ) throws -> Bool {
        guard isWellFormed(identity) else { return false }
        return try matchesRunningCode(
            attributes: [kSecGuestAttributeAudit as String: identity.auditToken] as CFDictionary,
            requirement: requirement(identifier: identifier, team: team))
    }

    /// A PID from powerd is a lookup key, never a reusable grant. Bind this
    /// check to the kernel's current process identity without opening the app.
    static func matchesRunningCode(pid: pid_t, requirement: ProcessCodeRequirement) -> Bool {
        var name: mach_port_t = 0
        guard pid > 1, task_name_for_pid(mach_task_self_, pid, &name) == KERN_SUCCESS else { return false }
        defer { mach_port_deallocate(mach_task_self_, name) }
        guard let token = auditToken(of: name), audit_token_to_pid(token) == pid,
            audit_token_to_pidversion(token) != 0, let task = SecTaskCreateWithAuditToken(nil, token)
        else { return false }
        return (try? SecTaskValidateForRequirement(task: task, requirement: requirement)) == true
    }

    private static func matchesRunningCode(attributes: CFDictionary, requirement: String) -> Bool {
        var code: SecCode?
        guard SecCodeCopyGuestWithAttributes(nil, attributes, [], &code) == errSecSuccess, let code else {
            return false
        }
        guard let rule = try? compileRequirement(requirement) else { return false }
        return SecCodeCheckValidity(code, [], rule) == errSecSuccess
    }

    public static func requirement(identifier: String, team: String = Configuration.signingTeamID) throws -> String {
        let text = try requirementText(identifier: identifier, team: team)
        _ = try compileRequirement(text)
        return text
    }

    private static func requirementText(identifier: String, team: String) throws -> String {
        guard identifier.range(of: "^[A-Za-z0-9.]+\\z", options: .regularExpression) != nil,
            team.range(of: "^[A-Z0-9]{10}\\z", options: .regularExpression) != nil
        else {
            throw ServiceError("签名身份格式无效。")
        }
        var requirement =
            "anchor apple generic and identifier \"\(identifier)\" and certificate leaf[subject.OU] = \"\(team)\""
        #if !DEBUG
            // Developer ID Application designated requirement (Apple TN3127).
            requirement +=
                " and certificate 1[field.1.2.840.113635.100.6.2.6]"
                + " and certificate leaf[field.1.2.840.113635.100.6.1.13]"
        #endif
        return requirement
    }

    private static func compileRequirement(_ text: String) throws -> SecRequirement {
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(text as CFString, [], &requirement) == errSecSuccess, let requirement
        else {
            throw ServiceError("无法建立签名校验规则。")
        }
        return requirement
    }
}

public struct ServiceError: LocalizedError {
    private let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}
