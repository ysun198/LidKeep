// SPDX-FileCopyrightText: 2026 LidKeep contributors
// SPDX-License-Identifier: GPL-3.0-only

import Foundation

/// An OS-issued process incarnation, not just a reusable numeric PID.
/// SystemIdentity validates the native token before any privileged use.
public struct ProcessIdentity: Codable, Equatable, Sendable {
    public let pid: Int32
    public let auditToken: Data

    public init(pid: Int32, auditToken: Data) {
        self.pid = pid
        self.auditToken = auditToken
    }
}
