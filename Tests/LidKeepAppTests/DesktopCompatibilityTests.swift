import AppKit
import LidKeepSystem
import XCTest

@testable import LidKeepFeature

@MainActor
final class DesktopCompatibilityTests: XCTestCase {
    func testWriterCanVetoWhileDaemonReadIsSuspendedAndBeforeItReturns() async {
        let release = DispatchSemaphore(value: 0)
        let (arrival, sender) = AsyncStream.makeStream(of: Void.self)
        var running = false
        let pending = Task { @MainActor in
            await DesktopCompatibility.allowsControl(
                appRunning: { running },
                daemonRunning: {
                    XCTAssertFalse(Thread.isMainThread)
                    sender.yield()
                    sender.finish()
                    return release.wait(timeout: .now() + 5) != .success
                })
        }
        for await _ in arrival { running = true }
        let allowed = await DesktopCompatibility.allowsControl(
            appRunning: { running },
            daemonRunning: {
                XCTFail("A known writer cannot wait for a daemon scan")
                return false
            })
        release.signal()
        XCTAssertFalse(allowed)
        let previous = await pending.value
        XCTAssertFalse(previous)
    }

    func testDesktopAdmissionSkipsOnlyAcknowledgedUnchangedReportsOnOneLink() throws {
        var reports = DesktopAdmission()
        let first = UUID()
        let initial = try XCTUnwrap(reports.begin(link: first, allowed: true))
        reports.confirm(initial, link: first, allowed: true)
        for _ in 0..<1_000 { XCTAssertNil(reports.begin(link: first, allowed: true)) }
        let denial = try XCTUnwrap(reports.begin(link: first, allowed: false))
        let changed = try XCTUnwrap(reports.begin(link: first, allowed: true))
        reports.confirm(denial, link: first, allowed: false)
        XCTAssertGreaterThan(changed, denial)
        let veto = try XCTUnwrap(reports.begin(link: first, allowed: false))
        reports.confirm(veto, link: first, allowed: false)
        reports.confirm(changed, link: first, allowed: true)
        XCTAssertNil(reports.begin(link: first, allowed: false))
        let second = UUID()
        XCTAssertNotNil(reports.begin(link: second, allowed: false))
        XCTAssertNotNil(reports.begin(link: second, allowed: false))
    }

    func testEvidenceFromUnlistedAppsAndUnattributableServices() {
        let owners: [pid_t: (String?, String)] = [
            21: ("example.first", "Night Desk"), 22: ("example.first", "Night Desk"),
            23: (nil, "  Second\nWindow  "), 24: ("com.netease.uuremote", "UU"),
        ]
        let result = DesktopCompatibility.conflict(
            writers: [.application("UU 远程")], assertions: .observed([21, 22, 23, 24, 25, 26])
        ) { owners[$0] }
        XCTAssertEqual(
            result,
            .controllers([
                .application("UU 远程"), .application("Night Desk"), .application("Second Window"),
            ]))
        XCTAssertEqual(result?.names, ["UU 远程", "Night Desk", "Second Window"])
        XCTAssertEqual(result?.action, "请先退出 UU 远程、Night Desk、Second Window。")
        XCTAssertNil(
            DesktopCompatibility.conflict(writers: [], assertions: .observed([])) { _ in
                XCTFail()
                return nil
            })
        let anonymous = DesktopCompatibility.conflict(writers: [], assertions: .observed([25])) { _ in nil }
        XCTAssertEqual(anonymous, .retry)
        XCTAssertEqual(anonymous?.action, "请稍后重试。")
    }

    func testRecurringWritersAndUnavailableSystemEvidence() {
        XCTAssertTrue(DesktopCompatibility.observesLaunch(of: "com.aboudjem.Sleepless"))
        XCTAssertTrue(DesktopCompatibility.observesLaunch(of: "com.macminimode.menubar"))
        let names: Set<String> = ["example.downloader", "com.aboudjem.Sleepless", "com.macminimode.menubar"]
        let writers = DesktopCompatibility.recurringWriters(runningIDs: names, daemonRunning: false)
        XCTAssertEqual(writers, [.application("Sleepless")])
        XCTAssertEqual(
            DesktopCompatibility.recurringWriters(runningIDs: [], daemonRunning: true), [.service("Mac mini Mode")])
        XCTAssertEqual(DesktopCompatibility.conflict(writers: [], assertions: .unavailable) { _ in nil }, .retry)
        XCTAssertEqual(
            DesktopCompatibility.conflict(writers: writers, assertions: .unavailable) { _ in nil },
            .controllers(writers))
    }

    func testAStartDenialHasOneAction() {
        let known = SleepConflict.controllers([.application("UU 远程")])
        XCTAssertEqual(known.action, "请先退出 UU 远程。")
        XCTAssertEqual(SleepConflict.retry.action, "请稍后重试。")
        XCTAssertEqual(SleepConflict.externalSetting.action, "请先恢复系统休眠。")
        let many = SleepConflict.controllers(["A", "B", "C", "D"].map(SleepController.application))
        XCTAssertEqual(many.names, ["A", "B", "C", "D"])
        XCTAssertEqual(many.action, "请先退出 A、B、C 等应用。")
    }

    func testLongNamesAreShortenedInTheNoticeAndKeptInDiagnostics() {
        let name = String(repeating: "很长的应用名称", count: 20)
        let conflict = SleepConflict.controllers([.application(name), .service("Mac mini Mode")])
        XCTAssertEqual(conflict.names, [name, "Mac mini Mode"])
        XCTAssertEqual(conflict.action, "请先退出 \(name.prefix(31))…，并停用 Mac mini Mode。")
    }

    func testActionMatchesWhatCanBeStopped() {
        let app = SleepController.application("Night Desk")
        let service = SleepController.service("Mac mini Mode")
        XCTAssertEqual(SleepConflict.controllers([app]).action, "请先退出 Night Desk。")
        XCTAssertEqual(SleepConflict.controllers([service]).action, "请先停用 Mac mini Mode。")
        XCTAssertEqual(SleepConflict.controllers([app, service]).action, "请先退出 Night Desk，并停用 Mac mini Mode。")
        XCTAssertEqual(SleepConflict.controllers([]).action, SleepConflict.retry.action)
    }
}
