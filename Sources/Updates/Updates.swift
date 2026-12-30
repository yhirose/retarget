// Updates through Sparkle, under one rule for both apps: Sparkle never shows
// a window the user did not ask for, and nothing is installed unless the user
// chooses it. The daily check that finds an update only changes the menu item
// to "Update to x.y…"; choosing it brings up Sparkle's window. A window of its
// own would take the focus while keys from the other Mac are being typed (the
// sender) or hide behind the stream (the receiver).
//
// Info.plist (scripts/build-apps.sh) holds the rest: SUFeedURL, SUPublicEDKey,
// SUEnableAutomaticChecks YES (no prompt), SUAutomaticallyUpdate NO and
// SUAllowsAutomaticUpdates NO (Sparkle's window offers no "install
// automatically" checkbox that would break the rule).

import AppKit
import Sparkle

@MainActor
public final class Updates: NSObject {
    private var controller: SPUStandardUpdaterController?

    /// The version a scheduled check found, waiting for the user to choose
    /// "Update to x.y…"; nil when none is waiting. While one waits, Sparkle
    /// makes no further scheduled checks.
    public private(set) var pending: String? {
        didSet { if pending != oldValue { changed() } }
    }

    /// Called when `pending` changes.
    public var changed: () -> Void = {}

    /// Called when an update session ends without installing, when none of
    /// Sparkle's windows is left on screen.
    public var sessionEnded: () -> Void = {}

    /// Starts the updater, unless this is not a bundled app with a feed (for
    /// instance `swift run`): then `isAvailable` is false and nothing happens.
    public override init() {
        super.init()
        guard Bundle.main.bundleURL.pathExtension == "app",
              Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") != nil else { return }
        controller = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: self, userDriverDelegate: self)
    }

    public var isAvailable: Bool { controller != nil }

    /// "Check for Updates…", or "Update to x.y…" while an update waits.
    public var menuTitle: String { pending.map { String(localized: "Update to \($0)…") } ?? String(localized: "Check for Updates…") }

    /// The item titled `menuTitle`. Make a new one each time the menu is built.
    public func menuItem() -> NSMenuItem {
        let item = NSMenuItem(title: menuTitle, action: #selector(checkForUpdates), keyEquivalent: "")
        item.target = self
        return item
    }

    /// Brings up the waiting update, or checks now and shows the result.
    @objc public func checkForUpdates() {
        controller?.checkForUpdates(nil)
    }

    /// Checks now the way the daily check does: no window, and an update
    /// found turns the menu item into "Update to x.y…". Does nothing while a
    /// check or a waiting update is in progress.
    public func checkInBackground() {
        controller?.updater.checkForUpdatesInBackground()
    }
}

extension Updates: SPUUpdaterDelegate {
    // Every session ends here, whichever way the user closed Sparkle's window
    // (measured: none is left on screen by then); installing relaunches instead.
    nonisolated public func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: (any Error)?) {
        MainActor.assumeIsolated { sessionEnded() }
    }
}

extension Updates: SPUStandardUserDriverDelegate {
    nonisolated public var supportsGentleScheduledUpdateReminders: Bool { true }

    /// Never: the menu item offers the update instead.
    nonisolated public func standardUserDriverShouldHandleShowingScheduledUpdate(_ update: SUAppcastItem, andInImmediateFocus immediateFocus: Bool) -> Bool {
        false
    }

    nonisolated public func standardUserDriverWillHandleShowingUpdate(_ handleShowingUpdate: Bool, forUpdate update: SUAppcastItem, state: SPUUserUpdateState) {
        guard !handleShowingUpdate else { return }
        let version = update.displayVersionString
        MainActor.assumeIsolated { pending = version }
    }

    nonisolated public func standardUserDriverWillFinishUpdateSession() {
        MainActor.assumeIsolated { pending = nil }
    }
}
