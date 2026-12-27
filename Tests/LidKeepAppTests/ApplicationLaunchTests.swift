import AppKit
import XCTest

@testable import LidKeepFeature

@MainActor
final class ApplicationLaunchTests: XCTestCase {
    private func openEvent(_ reason: AEKeyword? = nil) -> NSAppleEventDescriptor {
        let event = NSAppleEventDescriptor(
            eventClass: AEEventClass(kCoreEventClass), eventID: AEEventID(kAEOpenApplication),
            targetDescriptor: nil, returnID: AEReturnID(kAutoGenerateReturnID),
            transactionID: AETransactionID(kAnyTransactionID))
        if let reason { event.setParam(NSAppleEventDescriptor(enumCode: reason), forKeyword: keyAEPropData) }
        return event
    }

    func testOnlyOrdinaryOpensShowSettings() {
        let cases: [(NSAppleEventDescriptor?, Bool?, Bool, Bool, ApplicationLaunch)] = [
            (openEvent(), true, false, false, .user),
            (nil, true, false, false, .user),
            (openEvent(keyAELaunchedAsLogInItem), true, false, false, .login),
            (openEvent(keyAELaunchedAsServiceItem), false, false, false, .service),
            (openEvent(), true, true, false, .background),
            (openEvent(), true, false, true, .update),
            (nil, false, false, false, .background),
            (nil, nil, false, false, .background),
        ]
        for (event, normal, quiet, restart, expected) in cases {
            let launch = ApplicationLaunch.resolve(
                event: event, isDefault: normal, inBackground: quiet, relaunched: restart)
            XCTAssertEqual(launch, expected)
            XCTAssertEqual(launch.opensSettings, expected == .user)
        }
    }

    func testRestartHandoffOnlyAppliesOnceToTheIntendedBuild() {
        let defaults = MemoryPreferences()
        for build in ["2", "1", nil] {
            ApplicationLaunch.recordRelaunch(build: "2", defaults: defaults)
            XCTAssertEqual(ApplicationLaunch.consumeRelaunch(build: build, defaults: defaults), build == "2")
            XCTAssertFalse(ApplicationLaunch.consumeRelaunch(build: "2", defaults: defaults))
        }
    }

    func testMenuBarReportsEachMissingComponentAndFallbackIcon() {
        _ = NSApplication.shared
        let button = NSButton()
        func status(_ button: NSButton?, menu: Bool = true, requested: Bool = true, fallback: Bool = false)
            -> MenuBarStatus
        {
            MenuBarStatus(button: button, menu: menu, requested: requested, fallback: fallback)
        }
        let empty = status(button)
        button.image = NSImage(systemSymbolName: "laptopcomputer", accessibilityDescription: nil)
        XCTAssertTrue(status(button).configured)
        XCTAssertTrue(status(button, fallback: true).configured)
        XCTAssertTrue(status(button, fallback: true).description.contains("系统备用图标"))
        for (snapshot, symptom) in [
            (status(nil), "按钮缺失"),
            (empty, "图标缺失"),
            (status(button, menu: false), "菜单未连接"),
            (status(button, requested: false), "未请求显示"),
        ] {
            XCTAssertFalse(snapshot.configured)
            XCTAssertTrue(snapshot.description.contains(symptom))
        }
    }
}
