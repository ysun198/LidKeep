// SPDX-FileCopyrightText: 2026 LidKeep contributors
// SPDX-License-Identifier: GPL-3.0-only

import Combine
import Foundation
import OSLog
import Sparkle

@MainActor
final class LidKeepUpdater: NSObject, ObservableObject, SPUUpdaterDelegate {
    struct Source {
        let url: URL
        let channel: String
    }

    struct ReadyUpdate {
        struct Display: Equatable {
            let version: String
            let build: String
        }

        let display: Display
        var isDismissed: Bool
        fileprivate let install: () -> Void

        var desktopCard: Display? { isDismissed ? nil : display }
    }

    private enum State {
        case idle, checking, latest, unavailable
        case ready(ReadyUpdate)
    }

    @Published private var state = State.idle
    private let source: Source?
    private let reserveRestart: () -> Bool
    private let releaseRestart: () -> Void
    private var updater: SPUUpdater?
    private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "LidKeep", category: "Updater")

    init(source: Source? = nil, reserveRestart: @escaping () -> Bool, releaseRestart: @escaping () -> Void) {
        self.source = source
        self.reserveRestart = reserveRestart
        self.releaseRestart = releaseRestart
    }

    var isConfigured: Bool { updater != nil }

    var readyUpdate: ReadyUpdate? {
        if case .ready(let update) = state { return update }
        return nil
    }

    var isChecking: Bool {
        if case .checking = state { return true }
        return false
    }

    var checkStatus: String? {
        switch state {
        case .idle, .ready: nil
        case .checking: "正在检查…"
        case .latest: "已是最新版"
        case .unavailable: "暂时无法检查更新"
        }
    }

    func start() {
        guard updater == nil, source != nil else { return }
        let updater = SPUUpdater(
            hostBundle: .main, applicationBundle: .main,
            userDriver: LidKeepUpdateUserDriver(hostBundle: .main, delegate: nil), delegate: self)
        do {
            try updater.start()
            self.updater = updater
        } catch {
            logger.error("Unable to start updater: \(error.localizedDescription, privacy: .public)")
        }
    }

    func checkForUpdates() {
        guard let updater, readyUpdate == nil, !isChecking, !updater.sessionInProgress else { return }
        state = .checking
        updater.checkForUpdatesInBackground()
    }

    func restart(for card: ReadyUpdate.Display) {
        guard readyUpdate?.desktopCard == card else { return }
        restart(card)
    }

    func restart(_ displayed: ReadyUpdate.Display) {
        guard let update = readyUpdate, update.display == displayed, reserveRestart() else { return }
        update.install()
    }

    func restartCancelled() {
        releaseRestart()
    }

    func recordReadyUpdate(version: String, build: String, install: @escaping () -> Void) {
        let isDismissed = readyUpdate?.display.build == build && readyUpdate?.isDismissed == true
        state = .ready(
            ReadyUpdate(
                display: .init(version: version, build: build), isDismissed: isDismissed, install: install))
    }

    func dismiss(for card: ReadyUpdate.Display) {
        guard var update = readyUpdate, update.desktopCard == card else { return }
        update.isDismissed = true
        state = .ready(update)
    }

    func finishUpdateSession(error: Error? = nil) {
        if readyUpdate != nil { restartCancelled() }
        guard isChecking else {
            state = .idle
            return
        }
        let reason = (error as NSError?)?.userInfo[SPUNoUpdateFoundReasonKey] as? NSNumber
        switch reason.flatMap({ SPUNoUpdateFoundReason(rawValue: $0.int32Value) }) {
        case .onLatestVersion, .onNewerThanLatestVersion: state = .latest
        default: state = .unavailable
        }
    }

    func feedURLString(for updater: SPUUpdater) -> String? {
        source?.url.absoluteString
    }

    func allowedChannels(for updater: SPUUpdater) -> Set<String> {
        source.map { [$0.channel] } ?? []
    }

    func updater(_ updater: SPUUpdater, shouldProceedWithUpdate item: SUAppcastItem, updateCheck: SPUUpdateCheck) throws
    {
        // Sparkle also considers untagged entries. Require the installed services' channel.
        guard let source, item.channel == source.channel, item.installationType == "application",
            !item.isInformationOnlyUpdate
        else { throw CocoaError(.featureUnsupported) }
    }

    func updater(
        _ updater: SPUUpdater, willInstallUpdateOnQuit item: SUAppcastItem,
        immediateInstallationBlock immediateInstallHandler: @escaping () -> Void
    ) -> Bool {
        recordReadyUpdate(
            version: item.displayVersionString, build: item.versionString, install: immediateInstallHandler)
        return true
    }

    func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: Error?) {
        finishUpdateSession(error: error)
    }
}

/// Only Sparkle's verified, prepared update callback drives the LidKeep card.
@MainActor
private final class LidKeepUpdateUserDriver: SPUStandardUserDriver {
    override func showUpdateFound(
        with appcastItem: SUAppcastItem, state: SPUUserUpdateState, reply: @escaping (SPUUserUpdateChoice) -> Void
    ) {
        // If the system requires authorization, download alone is not an installable update.
        // Leave it for the signed installer instead of starting an interactive update cycle.
        reply(.dismiss)
    }
}
