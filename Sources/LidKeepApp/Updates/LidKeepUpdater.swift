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

    enum Stage: String {
        case checking, downloading, verifying, preparing, installing

        var progress: String {
            switch self {
            case .checking: "正在检查…"
            case .downloading: "正在下载…"
            case .verifying: "正在验证…"
            case .preparing: "正在准备…"
            case .installing: "正在安装…"
            }
        }

        var failure: String {
            switch self {
            case .checking: "暂时无法检查更新"
            case .downloading: "更新下载失败"
            case .verifying: "更新验证失败"
            case .preparing: "未能准备更新"
            case .installing: "安装更新失败"
            }
        }

        // A helper can fail before it acknowledges the archive. Sparkle's
        // installation error alone does not mean the app was being replaced.
        func failedStage(for code: SUError?) -> Stage {
            switch code {
            case .appcastError, .appcastParseError: .checking
            case .downloadError, .temporaryDirectoryError: .downloading
            case .signatureError, .validationError, .notValidUpdateError, .downgradeError: .verifying
            case .unarchivingError, .missingInstallerToolError: .preparing
            case .installationError, .agentInvalidationError: self == .installing ? .installing : .preparing
            case .fileCopyFailure, .authenticationFailure, .relaunchError, .installationWriteNoPermissionError:
                .installing
            default: self
            }
        }
    }

    private enum State {
        case idle, latest
        case working(Stage)
        case failed(Stage)
        case ready(ReadyUpdate)
    }

    @Published private var state = State.idle
    private(set) var diagnosticText: String?
    private(set) var relaunchBuild: String?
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
        if case .working = state { return true }
        return false
    }

    var checkButtonTitle: String {
        if case .failed = state { return "重试" }
        return "检查更新"
    }

    var checkStatus: String? {
        switch state {
        case .idle, .ready: nil
        case .working(let stage): stage.progress
        case .failed(let stage): stage.failure
        case .latest: "已是最新版"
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
            recordFailure(.checking, error: error as NSError)
        }
    }

    func checkForUpdates() {
        guard let updater, readyUpdate == nil, !isChecking, !updater.sessionInProgress else { return }
        state = .working(.checking)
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
        relaunchBuild = nil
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

    private func recordFailure(_ stage: Stage, error: NSError) {
        // Keep paths, URLs and server-provided descriptions out of diagnostics.
        let code = "\(error.domain) \(error.code)"
        diagnosticText = "最近更新错误：\(stage.failure)（\(code)）"
        logger.error("Update failed stage=\(stage.rawValue, privacy: .public) error=\(code, privacy: .public)")
    }

    func finishUpdateSession(error: Error? = nil) {
        let stage: Stage
        switch state {
        case .working(let current): stage = current
        case .ready:
            restartCancelled()
            stage = .installing
        default: stage = .checking
        }
        guard let error = error as NSError? else {
            state = .idle
            return
        }
        let code = error.sparkleCode
        if code == .installationCanceledError || code == .installationAuthorizeLaterError {
            state = .idle
            return
        }
        if code == .noUpdateError, let reason = error.userInfo[SPUNoUpdateFoundReasonKey] as? NSNumber,
            let result = SPUNoUpdateFoundReason(rawValue: reason.int32Value),
            result == .onLatestVersion || result == .onNewerThanLatestVersion
        {
            state = isChecking ? .latest : .idle
            return
        }
        // The installer and its XPC bridge can each wrap the original Sparkle failure.
        var cause = error
        while cause.sparkleCode == .installationError,
            let underlying = cause.userInfo[NSUnderlyingErrorKey] as? NSError, underlying.sparkleCode != nil
        {
            cause = underlying
        }
        let failed = stage.failedStage(for: cause.sparkleCode)
        recordFailure(failed, error: cause)
        // A scheduled feed check should not change the user's About page.
        state = isChecking || readyUpdate != nil ? .failed(failed) : .idle
    }

    func updater(_ updater: SPUUpdater, willDownloadUpdate item: SUAppcastItem, with request: NSMutableURLRequest) {
        state = .working(.downloading)
    }

    func updater(_ updater: SPUUpdater, didDownloadUpdate item: SUAppcastItem) {
        state = .working(.verifying)
    }

    func updater(_ updater: SPUUpdater, didExtractUpdate item: SUAppcastItem) {
        state = .working(.preparing)
    }

    func updater(_ updater: SPUUpdater, willInstallUpdate item: SUAppcastItem) {
        // Keep the prepared handler available if macOS cancels termination.
        if readyUpdate == nil { state = .working(.installing) }
    }

    func updaterWillRelaunchApplication(_ updater: SPUUpdater) {
        relaunchBuild = readyUpdate?.display.build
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

extension NSError {
    fileprivate var sparkleCode: SUError? {
        guard domain == SUSparkleErrorDomain, let code = Int32(exactly: code) else { return nil }
        return SUError(rawValue: code)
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
