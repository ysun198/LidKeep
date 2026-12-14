// SPDX-FileCopyrightText: 2026 LidKeep contributors
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import CryptoKit
import Sparkle

/// Runs in disposable test bundles only. No production feed, credentials or services.
@main
@MainActor
final class FeedProbe: NSObject, SPUUpdaterDelegate {
    private var status: SPUAppcastSigningValidationStatus?
    private var version: String?
    private var result: Int?

    static func main() throws {
        guard let mode = CommandLine.arguments.dropFirst().first else { return }
        if mode == "sign" {
            let key = try Curve25519.Signing.PrivateKey(
                rawRepresentation: FileHandle.standardInput.readDataToEndOfFile())
            let data = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[2]))
            print(key.publicKey.rawRepresentation.base64EncodedString())
            print(try key.signature(for: data).base64EncodedString())
            return
        }
        guard let id = Bundle.main.bundleIdentifier, id.hasPrefix("local.lidkeepcheck."),
            let address = Bundle.main.infoDictionary?["SUFeedURL"] as? String,
            let url = URL(string: address), url.host == "127.0.0.1"
        else { exit(2) }
        NSApplication.shared.setActivationPolicy(.prohibited)
        // Exercise a signing failure older than Sparkle's default grace period.
        let defaults = UserDefaults.standard
        defer {
            defaults.removePersistentDomain(forName: id)
            defaults.synchronize()
        }
        defaults.set(Date(timeIntervalSinceNow: -50 * 86400), forKey: "SUInitialFailedFeedSigningValidationDate")
        if mode == "install" {
            guard Bundle.main.infoDictionary?["CFBundleVersion"] as? String == "1" else { exit(3) }
            let updater = LidKeepUpdater(
                source: .init(url: url, channel: "fixture"), reserveRestart: { false }, releaseRestart: {})
            updater.start()
            updater.checkForUpdates()
            guard updater.isConfigured else { exit(4) }
            let deadline = Date(timeIntervalSinceNow: 20)
            while updater.isChecking && Date() < deadline {
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
            }
            if let update = updater.readyUpdate {
                guard updater.checkStatus == nil else { exit(5) }
                print("ready", update.display.build)
            } else if !updater.isChecking, let status = updater.checkStatus {
                print(status)
            } else {
                exit(6)
            }
            // Normal exit lets Sparkle finish the pending swap independently.
            return
        }
        let probe = FeedProbe()
        let updater = SPUUpdater(
            hostBundle: .main, applicationBundle: .main,
            userDriver: SPUStandardUserDriver(hostBundle: .main, delegate: nil), delegate: probe)
        try updater.start()
        updater.checkForUpdateInformation()
        let deadline = Date(timeIntervalSinceNow: 8)
        while probe.result == nil && Date() < deadline {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        }
        print(probe.result ?? -1, probe.status?.rawValue ?? -1, probe.version ?? "none")
    }

    func allowedChannels(for updater: SPUUpdater) -> Set<String> { [CommandLine.arguments[1]] }

    func updater(_ updater: SPUUpdater, didFinishLoading appcast: SUAppcast) {
        status = appcast.signingValidationStatus
    }

    func updater(_ updater: SPUUpdater, didFindValidUpdate item: SUAppcastItem) {
        version = item.versionString
    }

    func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: Error?) {
        result = (error as NSError?)?.code ?? 0
    }
}
