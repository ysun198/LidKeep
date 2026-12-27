import AppKit

/// Classify the opening Apple event while AppKit is still delivering it.
/// Later requests to reopen the running app are independent user actions.
enum ApplicationLaunch: String {
    case user = "主动打开"
    case login = "登录启动"
    case service = "系统服务"
    case update = "更新重启"
    case background = "后台启动"

    var opensSettings: Bool { self == .user }

    @MainActor static func current(_ notification: Notification, inBackground: Bool) -> Self {
        let event = NSAppleEventManager.shared().currentAppleEvent
        let isDefault = notification.userInfo?[NSApplication.launchIsDefaultUserInfoKey] as? Bool
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        return resolve(
            event: event, isDefault: isDefault, inBackground: inBackground,
            relaunched: consumeRelaunch(build: build))
    }

    static func resolve(
        event: NSAppleEventDescriptor?, isDefault: Bool?, inBackground: Bool, relaunched: Bool
    ) -> Self {
        if inBackground { return .background }
        if let event, event.eventClass == kCoreEventClass, event.eventID == kAEOpenApplication {
            switch event.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue {
            case keyAELaunchedAsLogInItem: return .login
            case keyAELaunchedAsServiceItem: return .service
            default: break
            }
        }
        if relaunched { return .update }
        return isDefault == true ? .user : .background
    }

    // Sparkle reopens the new bundle just like Finder. Pass only the target
    // build across that specific restart, never across an ordinary quit.
    private static let relaunchKey = "pendingUpdateRelaunchBuild"

    @MainActor static func recordRelaunch(build: String, defaults: any PreferenceStore = UserDefaults.standard) {
        defaults.set(build, forKey: relaunchKey)
    }

    @MainActor static func consumeRelaunch(build: String?, defaults: any PreferenceStore = UserDefaults.standard)
        -> Bool
    {
        guard let target = defaults.string(forKey: relaunchKey) else { return false }
        defaults.set(nil, forKey: relaunchKey)
        return target == build
    }
}
