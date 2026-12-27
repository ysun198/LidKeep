import Sparkle
import XCTest

@testable import LidKeepFeature

@MainActor
final class UpdaterPresentationTests: XCTestCase {
    func testOnlyConfirmedRestartCarriesTheBuildAndCancellationClearsIt() throws {
        let sparkle = SPUUpdater(
            hostBundle: .main, applicationBundle: .main,
            userDriver: SPUStandardUserDriver(hostBundle: .main, delegate: nil), delegate: nil)
        let updater = LidKeepUpdater(reserveRestart: { true }, releaseRestart: {})
        updater.recordReadyUpdate(version: "2.0", build: "27") {}
        XCTAssertNil(updater.relaunchBuild)
        updater.restart(try XCTUnwrap(updater.readyUpdate?.display))
        XCTAssertNil(updater.relaunchBuild)
        updater.updaterWillRelaunchApplication(sparkle)
        XCTAssertEqual(updater.relaunchBuild, "27")
        updater.restartCancelled()
        XCTAssertNil(updater.relaunchBuild)
        XCTAssertNotNil(updater.readyUpdate)
    }

    func testArchiveRejectionIsDistinctFromAnUnresponsiveInstaller() {
        let stage = LidKeepUpdater.Stage.verifying
        XCTAssertEqual(stage.failedStage(for: .downloadError), .downloading)
        XCTAssertEqual(stage.failedStage(for: .signatureError), .verifying)
        XCTAssertEqual(stage.failedStage(for: .validationError), .verifying)
        XCTAssertEqual(stage.failedStage(for: .installationError), .preparing)
        XCTAssertEqual(stage.failedStage(for: .agentInvalidationError), .preparing)
        XCTAssertEqual(LidKeepUpdater.Stage.installing.failedStage(for: .installationError), .installing)
        XCTAssertEqual(stage.failedStage(for: .relaunchError), .installing)
        XCTAssertEqual(stage.failedStage(for: nil), stage)
    }

    func testFailedUpdateReleasesRestartAndOnlyRecordsErrorCodes() throws {
        var reserved = false
        let updater = LidKeepUpdater(
            reserveRestart: {
                reserved = true
                return true
            }, releaseRestart: { reserved = false })
        updater.recordReadyUpdate(version: "2", build: "2") {}
        updater.restart(try XCTUnwrap(updater.readyUpdate?.display))
        XCTAssertTrue(reserved)
        let cause = NSError(
            domain: SUSparkleErrorDomain, code: Int(SUError.validationError.rawValue),
            userInfo: [NSLocalizedDescriptionKey: "/private/archive.zip"])
        func wrapped(_ error: NSError) -> NSError {
            NSError(
                domain: SUSparkleErrorDomain, code: Int(SUError.installationError.rawValue),
                userInfo: [NSUnderlyingErrorKey: error])
        }
        updater.finishUpdateSession(error: wrapped(wrapped(cause)))
        XCTAssertFalse(reserved)
        XCTAssertNil(updater.readyUpdate)
        XCTAssertFalse(updater.isChecking)
        XCTAssertEqual(updater.checkStatus, "更新验证失败")
        XCTAssertEqual(updater.checkButtonTitle, "重试")
        let text = try XCTUnwrap(updater.diagnosticText)
        XCTAssertTrue(text.contains(String(cause.code)))
        XCTAssertFalse(text.contains("archive.zip"))
        updater.recordReadyUpdate(version: "2", build: "2") {}
        updater.finishUpdateSession(
            error: NSError(domain: SUSparkleErrorDomain, code: Int(SUError.installationCanceledError.rawValue)))
        XCTAssertNil(updater.checkStatus)
        XCTAssertEqual(updater.checkButtonTitle, "检查更新")
    }

    func testBackgroundFeedFailureIsQuietAndForeignErrorCodesCannotImpersonateSparkle() throws {
        let updater = LidKeepUpdater(reserveRestart: { true }, releaseRestart: {})
        let error = NSError(domain: "AnotherDomain", code: Int(SUError.signatureError.rawValue))
        updater.finishUpdateSession(error: error)
        XCTAssertNil(updater.checkStatus)
        XCTAssertTrue(try XCTUnwrap(updater.diagnosticText).contains("AnotherDomain"))
        updater.recordReadyUpdate(version: "2", build: "2") {}
        updater.finishUpdateSession(error: error)
        XCTAssertEqual(updater.checkStatus, "安装更新失败")
    }

    func testInstalledUpdaterRequiresManagedServicesAndTheExactSignaturePolicy() throws {
        let address = "https://example.test/appcast.xml"
        let valid: [String: Any] = [
            "SUFeedURL": address, "SUPublicEDKey": Data(repeating: 1, count: 32).base64EncodedString(),
            "SURequireSignedFeed": true, "SUVerifyUpdateBeforeExtraction": true,
            "SUSignedFeedFailureExpirationInterval": 0,
        ]
        let source = try XCTUnwrap(LidKeepUpdater.installedSource(info: valid, channel: "managed"))
        XCTAssertEqual(source.channel, "managed")
        XCTAssertEqual(source.url.absoluteString, address)
        XCTAssertNil(LidKeepUpdater.installedSource(info: valid, channel: nil))
        for key in valid.keys {
            var missing = valid
            missing.removeValue(forKey: key)
            XCTAssertNil(LidKeepUpdater.installedSource(info: missing, channel: "managed"))
        }
        let invalid: [String: [Any]] = [
            "SUFeedURL": [
                "http://example.test/appcast.xml", "https://example.test/index.html",
                "https://user@example.test/appcast.xml", address + "?query", address + "#fragment",
            ],
            "SUPublicEDKey": ["", "YWJj", "invalid key"],
            "SURequireSignedFeed": [1, false], "SUVerifyUpdateBeforeExtraction": [1, false],
            "SUSignedFeedFailureExpirationInterval": [false, 0.0, "0", 1, -1],
        ]
        for (field, values) in invalid {
            for value in values {
                var info = valid
                info[field] = value
                XCTAssertNil(LidKeepUpdater.installedSource(info: info, channel: "managed"), "\(field) = \(value)")
            }
        }
    }

    func testRestartCanBeRetriedAfterTerminationIsCancelled() throws {
        var reserved = false
        let updater = LidKeepUpdater(
            reserveRestart: {
                guard !reserved else { return false }
                reserved = true
                return true
            },
            releaseRestart: { reserved = false })
        var installations = 0
        updater.recordReadyUpdate(version: "0.33.0", build: "164") { installations += 1 }
        let card = try XCTUnwrap(updater.readyUpdate?.desktopCard)
        XCTAssertEqual(installations, 0)

        updater.restart(for: card)
        XCTAssertTrue(reserved)
        XCTAssertEqual(installations, 1)
        updater.restart(card)
        XCTAssertEqual(installations, 1)

        updater.restartCancelled()
        XCTAssertFalse(reserved)
        XCTAssertEqual(updater.readyUpdate?.desktopCard, card)
        updater.restart(card)
        XCTAssertEqual(installations, 2)
        updater.finishUpdateSession()
        XCTAssertFalse(reserved)
        XCTAssertNil(updater.readyUpdate)
    }

    func testOnlyTheCurrentPreparedBuildCanUseTheCard() throws {
        let updater = LidKeepUpdater(reserveRestart: { true }, releaseRestart: {})
        var installations = [String]()
        updater.recordReadyUpdate(version: "0.33.0", build: "164") { installations.append("164") }
        let previous = try XCTUnwrap(updater.readyUpdate?.desktopCard)
        updater.recordReadyUpdate(version: "0.33.1", build: "165") { installations.append("165") }
        updater.dismiss(for: previous)
        updater.restart(for: previous)
        XCTAssertEqual(updater.readyUpdate?.desktopCard?.build, "165")
        XCTAssertTrue(installations.isEmpty)

        updater.restart(for: try XCTUnwrap(updater.readyUpdate?.desktopCard))
        XCTAssertEqual(installations, ["165"])
    }

    func testAnInUseAppKeepsThePreparedUpdateAndDoesNotRestart() throws {
        var idle = false
        let updater = LidKeepUpdater(reserveRestart: { idle }, releaseRestart: {})
        var installations = 0
        updater.recordReadyUpdate(version: "0.33.0", build: "164") { installations += 1 }
        let card = try XCTUnwrap(updater.readyUpdate?.desktopCard)
        updater.restart(for: card)
        XCTAssertEqual(installations, 0)
        XCTAssertEqual(updater.readyUpdate?.desktopCard, card)
        idle = true
        updater.restart(for: card)
        XCTAssertEqual(installations, 1)
    }

    func testDismissalSuppressesOnlyTheCurrentPreparedBuild() throws {
        let updater = LidKeepUpdater(reserveRestart: { true }, releaseRestart: {})
        updater.recordReadyUpdate(version: "0.33.0", build: "164") {}
        updater.dismiss(for: try XCTUnwrap(updater.readyUpdate?.desktopCard))
        updater.recordReadyUpdate(version: "0.33.0", build: "164") {}
        XCTAssertNil(updater.readyUpdate?.desktopCard)
        XCTAssertEqual(updater.readyUpdate?.display.build, "164")
        updater.recordReadyUpdate(version: "0.33.1", build: "165") {}
        XCTAssertEqual(updater.readyUpdate?.desktopCard?.build, "165")
    }
}
