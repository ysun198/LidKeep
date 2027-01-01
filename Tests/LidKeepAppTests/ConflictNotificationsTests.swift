import LidKeepCore
import UserNotifications
import XCTest

@testable import LidKeepFeature

@MainActor
private final class TestNotificationCenter: ConflictNotificationCenter {
    var status: UNAuthorizationStatus
    var alertsEnabled = true
    var rejectsDelivery = false
    var requests: [UNNotificationRequest] = []
    private(set) var removed: [String] = []
    var grantsPermission = true
    private(set) var prompts = 0

    init(_ status: UNAuthorizationStatus) { self.status = status }

    func deliveryAccess() async -> ConflictNotificationAccess {
        ConflictNotificationAccess(authorization: status, alertsEnabled: alertsEnabled)
    }

    func requestAlerts() async throws -> Bool {
        prompts += 1
        await Task.yield()
        status = grantsPermission ? .authorized : .denied
        return grantsPermission
    }

    func deliver(_ request: UNNotificationRequest) async throws {
        if rejectsDelivery { throw URLError(.cannotConnectToHost) }
        requests.append(request)
    }

    func remove(_ identifier: String) { removed.append(identifier) }
}

@MainActor
private final class TestDisplay {
    var lidIsOpen = false
}

@MainActor
final class ConflictNotificationsTests: XCTestCase {
    func testLockWarningNeverPromptsOrChangesSessionInterruptionHistory() async {
        for status in [UNAuthorizationStatus.authorized, .denied, .notDetermined] {
            let center = TestNotificationCenter(status)
            let notifications = ConflictNotifications(center: center)
            await notifications.presentLidLockWarning("未能确认锁屏")
            XCTAssertEqual(center.prompts, 0)
            XCTAssertEqual(center.requests.count, status == .authorized ? 1 : 0)
            XCTAssertTrue(center.removed.isEmpty)
        }
    }

    private func record(_ reason: StopReason = .externalSetting) throws -> InterruptionRecord {
        try XCTUnwrap(
            InterruptionRecord(
                SessionStop(
                    generation: "observed", reason: reason, origin: "engine",
                    power: PowerSample(onAC: true, lidClosed: true, sleepDisabled: false))))
    }

    func testStartConflictUsesOneSilentNativeNoticeAndClearsWhenStartSucceeds() async throws {
        let center = TestNotificationCenter(.authorized)
        let notifications = ConflictNotifications(center: center)
        let single = await notifications.presentStartConflict(.controllers([.application("UU 远程")]))
        let multiple = await notifications.presentStartConflict(
            .controllers([.application("UU 远程"), .application("Sleepless")]))
        XCTAssertTrue(single)
        XCTAssertTrue(multiple)
        XCTAssertEqual(center.requests.map(\.content.title), ["请先退出 UU 远程。", "请先退出 UU 远程、Sleepless。"])
        let identifier = try XCTUnwrap(center.requests.first?.identifier)
        for request in center.requests {
            XCTAssertEqual(request.identifier, identifier)
            XCTAssertEqual(request.content.body, "")
            XCTAssertNil(request.trigger)
            XCTAssertNil(request.content.sound)
        }
        await notifications.sessionDidStart().value
        XCTAssertEqual(center.removed, [identifier])
    }

    func testStartConflictFallsBackWhenAlertsAreUnavailable() async {
        for (status, alertsEnabled) in [
            (UNAuthorizationStatus.authorized, false), (.denied, false),
            (.notDetermined, false), (.provisional, true),
        ] {
            let center = TestNotificationCenter(status)
            center.alertsEnabled = alertsEnabled
            let submitted = await ConflictNotifications(center: center).presentStartConflict(.retry)
            XCTAssertFalse(submitted)
            XCTAssertTrue(center.requests.isEmpty)
            XCTAssertEqual(center.prompts, 0)
        }
    }

    func testStartConflictFallsBackWhenDeliveryFails() async {
        let center = TestNotificationCenter(.authorized)
        center.rejectsDelivery = true
        let submitted = await ConflictNotifications(center: center).presentStartConflict(.retry)
        XCTAssertFalse(submitted)
        XCTAssertTrue(center.requests.isEmpty)
    }

    func testCanceledStartConflictCannotSubmitANotification() async {
        let center = TestNotificationCenter(.authorized)
        let notifications = ConflictNotifications(center: center)
        let presentation = Task { await notifications.presentStartConflict(.retry) }
        presentation.cancel()
        let submitted = await presentation.value
        XCTAssertFalse(submitted)
        XCTAssertTrue(center.requests.isEmpty)
    }

    func testOpeningTheLidMakesOneNativeNotificationEligible() async throws {
        let center = TestNotificationCenter(.notDetermined)
        let notifications = ConflictNotifications(center: center)
        let stop = try record()
        let display = TestDisplay()
        var completed = 0
        XCTAssertNil(notifications.present(stop, when: { display.lidIsOpen }, didPresent: { completed += 1 }))
        XCTAssertTrue(center.requests.isEmpty)
        await notifications.sessionDidStart().value
        display.lidIsOpen = true
        let presentation = notifications.present(stop, when: { display.lidIsOpen }, didPresent: { completed += 1 })
        XCTAssertNil(notifications.present(stop, when: { display.lidIsOpen }, didPresent: { completed += 1 }))
        await presentation?.value

        XCTAssertEqual(center.prompts, 1)
        XCTAssertEqual(completed, 1)
        XCTAssertEqual(center.requests.count, 1)
        let request = try XCTUnwrap(center.requests.first)
        XCTAssertEqual(request.content.title, "合盖运行意外中断")
        XCTAssertEqual(request.content.body, "")
        XCTAssertNil(request.trigger)
        XCTAssertNil(request.content.sound)
    }

    func testDeniedAuthorizationDoesNotPromptOrConsumeTheRecord() async throws {
        let center = TestNotificationCenter(.denied)
        let notifications = ConflictNotifications(center: center)
        await notifications.present(try record(), when: { true }, didPresent: { XCTFail() })?.value
        XCTAssertEqual(center.prompts, 0)
        XCTAssertTrue(center.requests.isEmpty)
    }

    func testDecliningTheFirstPromptPreservesTheRecordForTheMenu() async throws {
        let center = TestNotificationCenter(.notDetermined)
        center.grantsPermission = false
        let notifications = ConflictNotifications(center: center)
        await notifications.sessionDidStart().value
        await notifications.present(try record(), when: { true }, didPresent: { XCTFail() })?.value
        await notifications.sessionDidStart().value
        XCTAssertEqual(center.prompts, 1)
        XCTAssertTrue(center.requests.isEmpty)
    }

    func testClosingDuringAuthorizationLeavesTheRecordPending() async throws {
        let center = TestNotificationCenter(.authorized)
        let notifications = ConflictNotifications(center: center)
        let display = TestDisplay()
        display.lidIsOpen = true
        let interruption = notifications.present(try record(), when: { display.lidIsOpen }, didPresent: { XCTFail() })
        display.lidIsOpen = false
        await interruption?.value
        XCTAssertTrue(center.requests.isEmpty)
    }

    func testDifferentInternalCausesProduceOneShortStatus() async throws {
        let center = TestNotificationCenter(.authorized)
        let notifications = ConflictNotifications(center: center)
        let reasons: [StopReason] = [
            .externalSetting, .conflictingTool, .systemStateUnknown, .lockUnconfirmed, .clientLost, .engineLost,
            .recoveryLost,
            .powerUnavailable, .waiting, .systemSleep,
        ]
        for reason in reasons {
            let stop = try record(reason)
            await notifications.present(stop, when: { true }, didPresent: {})?.value
            let request = try XCTUnwrap(center.requests.last)
            XCTAssertEqual(request.content.title, "合盖运行意外中断", reason.rawValue)
            XCTAssertEqual(request.content.body, "", reason.rawValue)
        }
        XCTAssertEqual(center.requests.count, reasons.count)
    }
}
