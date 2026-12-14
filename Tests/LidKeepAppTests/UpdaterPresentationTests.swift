// SPDX-FileCopyrightText: 2026 LidKeep contributors
// SPDX-License-Identifier: GPL-3.0-only

import XCTest

@testable import LidKeepFeature

@MainActor
final class UpdaterPresentationTests: XCTestCase {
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
