// SPDX-FileCopyrightText: 2026 LidKeep contributors
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import LidKeepSystem

extension LidKeepUpdater {
    static let shared = LidKeepUpdater(
        source: installedSource(
            info: Bundle.main.infoDictionary ?? [:], channel: ManagedServices().archiveUpdateChannel),
        reserveRestart: { AppState.shared.reserveUpdateRestart() },
        releaseRestart: { AppState.shared.releaseUpdateRestart() })

    // Only the managed installation can update in place. Its job definitions
    // select the compatible channel, and the signed bundle fixes the feed.
    static func installedSource(info: [String: Any], channel: String?) -> Source? {
        func enabled(_ key: String) -> Bool {
            guard let value = info[key] as? NSNumber else { return false }
            return CFGetTypeID(value) == CFBooleanGetTypeID() && value.boolValue
        }

        guard let channel, !channel.isEmpty,
            let feed = info["SUFeedURL"] as? String, !feed.contains(where: { $0.isWhitespace }),
            let url = URL(string: feed), url.scheme == "https", let host = url.host, !host.isEmpty,
            url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
            url.path.hasSuffix("/appcast.xml"),
            let key = info["SUPublicEDKey"] as? String, Data(base64Encoded: key)?.count == 32,
            enabled("SURequireSignedFeed"), enabled("SUVerifyUpdateBeforeExtraction"),
            let expiration = info["SUSignedFeedFailureExpirationInterval"] as? NSNumber,
            CFGetTypeID(expiration) == CFNumberGetTypeID(), !CFNumberIsFloatType(expiration), expiration == 0
        else { return nil }
        return Source(url: url, channel: channel)
    }
}
