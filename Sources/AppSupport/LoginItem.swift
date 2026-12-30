import AppKit
import ServiceManagement

private let log = makeLog(category: "login item")

/// "Open at Login" for the app bundle this code runs in, through macOS's own
/// login items, so it also shows (and can be turned off) in System Settings >
/// General > Login Items. Nothing is registered unless the user asks, or the
/// app calls enableByDefault().
@MainActor
public enum LoginItem {
    public static var isEnabled: Bool { SMAppService.mainApp.status == .enabled }

    private static let defaultAppliedKey = "LoginItemEnabledByDefault"

    /// Turns the setting on once, the first time the app runs from an
    /// Applications folder; after that it is the user's. Elsewhere (a mounted
    /// disk image, or the random read-only copy macOS runs a downloaded app
    /// from) the login item would point at a path that goes away, so it waits.
    public static func enableByDefault() {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: defaultAppliedKey) else { return }
        let applications = FileManager.default.urls(for: .applicationDirectory, in: [.localDomainMask, .userDomainMask])
        let bundle = Bundle.main.bundleURL.standardizedFileURL.path
        guard applications.contains(where: { bundle.hasPrefix($0.standardizedFileURL.path + "/") }) else {
            log("not enabled by default yet: \(bundle) is not in an Applications folder")
            return
        }
        do {
            if SMAppService.mainApp.status != .enabled { try SMAppService.mainApp.register() }
            log("enabled by default")
        } catch {
            log("could not enable by default: \(error)")
        }
        defaults.set(true, forKey: defaultAppliedKey)
    }

    /// A menu item that shows and flips the setting.
    public static func menuItem() -> NSMenuItem {
        let item = NSMenuItem(title: String(localized: "Open at Login"), action: #selector(Target.toggle), keyEquivalent: "")
        item.target = Target.shared
        item.state = isEnabled ? .on : .off
        return item
    }

    @MainActor private final class Target: NSObject {
        static let shared = Target()

        @objc func toggle() {
            let service = SMAppService.mainApp
            do {
                if service.status == .enabled {
                    try service.unregister()
                } else {
                    try service.register()
                }
            } catch {
                log("could not change: \(error)")
            }
            if service.status == .requiresApproval {
                SMAppService.openSystemSettingsLoginItems()
            }
        }
    }
}

/// "Retarget Receiver 1.0": which build is running, for the log.
public func appVersionLine() -> String {
    let name = Bundle.main.infoDictionary?["CFBundleName"] as? String ?? ProcessInfo.processInfo.processName
    return "\(name) \(appVersion ?? "dev")"
}

/// This app's version, e.g. "1.2"; nil when not run as a bundled app.
public var appVersion: String? { Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String }
